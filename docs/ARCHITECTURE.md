# Architecture

This document describes each RTL module, its interface, and the reasoning behind
its timing and area decisions. Read it top-to-bottom and the modules build on
one another from the innermost primitive (the quarter-round) out to the
constant-time tag comparator.

**Target device:** Xilinx Zynq-7020 (Artix-7 fabric), `clk_fast` = 150 MHz
(6.67 ns period). All timing numbers below are estimates for that device.

**Conventions used everywhere:**

- **Endianness:** all byte vectors are little-endian. "Byte 0 at `[7:0]`" means
  the first byte of the logical value occupies the least-significant bits.
- **Handshake (block modules):** assert `start` for one cycle with inputs
  stable; `done` pulses high for one cycle when the output is valid.
- **Handshake (stream modules):** standard AXI4-Stream —
  `tvalid`/`tready`/`tdata`/`tkeep`/`tlast`, 128-bit beats. A transfer happens on
  any rising edge where `tvalid && tready`.
- `` `default_nettype none `` is set in every file (and restored to `wire` at
  the end) to catch undeclared-signal typos at compile time. Input ports are
  therefore declared `input wire` (explicit net type), which Vivado requires
  under this directive; outputs stay `logic` (variable kind).

---

## 1. `chacha20_qround` — quarter-round primitive

**RFC 8439 §2.1.** Purely combinational, zero latency.

The ChaCha20 quarter-round is the ARX (add-rotate-xor) core of the cipher. It
takes four 32-bit words `(a, b, c, d)` and applies four steps:

```
a += b;  d ^= a;  d <<<= 16
c += d;  b ^= c;  b <<<= 12
a += b;  d ^= a;  d <<<= 8
c += d;  b ^= c;  b <<<= 7
```

**Design note — free rotations.** Each `<<<` is a fixed-amount circular rotate,
implemented as a bit-slice reordering (e.g. `d <<< 16` is `{d[15:0], d[31:16]}`).
On an FPGA these are pure routing — **zero LUTs**. The only logic the
quarter-round costs is the two 32-bit adders and two 32-bit XORs.

---

## 2. `chacha20_core` — iterative block function

**RFC 8439 §2.1–2.3.** Parameterizable, 82-cycle latency.

Computes the full 20-round ChaCha20 permutation over a 512-bit (16-word) state.
This is the area-oriented iterative core and is also reused by `hchacha20`.

### Why it is pipelined the way it is

A quarter-round is four sequential ARX steps. Two ARX steps in one cycle was
still too slow on the Artix-7 fabric, so the current core registers after **each
single ARX step** (`add → xor → fixed rotate`). The fixed rotate is just wiring;
the critical logic per cycle is one 32-bit add plus XOR.

Each cycle applies one ARX step to all four column or diagonal groups in
parallel:

```
1 double-round = 8 ARX-step phases = 8 cycles
10 double-rounds                   = 80 cycles
+ 1 cycle load + 1 cycle output    = 82 cycles
```

This core closes the 150 MHz target, but its single-instance throughput is low.
The integrated AEAD therefore uses `chacha20_keystream_pipe`, which keeps
multiple blocks in flight.

### The `FINAL_ADD` parameter

```systemverilog
chacha20_core #(.FINAL_ADD(1'b1)) // ChaCha20: add initial state back in
chacha20_core #(.FINAL_ADD(1'b0)) // HChaCha20: omit the final addition
```

ChaCha20 finishes by adding the original input state to the permuted state
(making the permutation non-invertible). HChaCha20 omits this step. A single
parameter lets both `chacha20_keystream` and `hchacha20` reuse one core.

### FSM

`IDLE → RUNNING (80 ARX steps) → OUTPUT → IDLE`. The `OUTPUT` state performs
the optional word-wise final addition and pulses `done`.

---

## 3. `hchacha20` — nonce extension

**XChaCha §2.2.** 82-cycle latency. Thin wrapper over `chacha20_core` with
`FINAL_ADD = 0`.

XChaCha20's 192-bit nonce is too large for ChaCha20's 96-bit nonce field.
HChaCha20 bridges the gap: it derives a per-message 256-bit *subkey* from the
key and the **first 16 bytes** of the nonce. The remaining 8 nonce bytes are
later used as part of the 96-bit ChaCha20 nonce in the keystream stage.

Differences from plain ChaCha20:

1. State words 12–15 are all nonce (there is no counter slot).
2. The permutation output is **not** added back to the initial state
   (`FINAL_ADD = 0`).
3. The output subkey is `{words[12:15], words[0:3]}` — 256 bits taken from the
   first and last rows of the final state.

Initial state layout:

```
[ 0: 3]  constants "expand 32-byte k"
[ 4:11]  key bytes 0–31  (eight LE 32-bit words)
[12:15]  nonce bytes 0–15 (four LE 32-bit words)
```

---

## 4. ChaCha20 keystream generators

There are two keystream modules in the repo:

- `chacha20_keystream`: a simple, tested iterative wrapper around
  `chacha20_core`. It is useful as a reference implementation and area-oriented
  alternative.
- `chacha20_keystream_pipe`: the integrated high-throughput engine used by the
  AEAD top.

### `chacha20_keystream_pipe`

The high-throughput engine is a partial-unroll/interleaved ring:

- `U=8` ARX-step stages, one double-round per full ring traversal.
- Eight independent blocks circulate so all ARX datapaths stay busy.
- A block completes after 10 double-rounds and is final-added, then emitted into
  a small 512-bit FIFO.
- The streamer drains each 512-bit block as four 128-bit AXI4-Stream beats.

The result is roughly one 64-byte block every 10 cycles, or about **960 MB/s at
150 MHz** before startup effects. The same raw `block_out`/`block_valid` path is
used for the block-0 Poly1305 key derivation.

**Timing note:** the final closure pass added a `max_fanout` attribute to the
`fb_final` final-add result so Vivado duplicates the high-fanout path to the FIFO
and `block_out`. This did not change latency or behavior.

**`nonce96` packing for XChaCha20:** word 13 = `0x00000000`, words 14-15 =
nonce bytes 16-23. Combined with the HChaCha20 subkey, this realizes the
XChaCha20 construction on a standard ChaCha20 state.

---

## 5. `poly1305_mac` — independent-lane authenticator

**RFC 8439 §2.5.** AXI4-Stream message input, high-throughput lane structure.

The serial Poly1305 recurrence is:

```
h = 0
for each 16-byte block b:
    h = (h + b_padded) * r   mod (2^130 - 5)
tag = (h + s) mod 2^128
```

The implemented MAC breaks that recurrence into **20 independent lanes** using
powers of `r`. Blocks are assigned round-robin to lanes, each lane updates with
`A[lane] = A[lane] * r^L + block`, and the lanes are recombined at end of
message. With `L=20`, the shared `poly1305_modmul` can accept one block per
cycle in the steady state.

### `poly1305_modmul`

The modular multiplier uses a 10 × 10 schoolbook array of 13-bit sub-limbs,
mapping to **100 DSP48E1** multipliers. The clean 10 × 13-bit split preserves the
130-bit modulus boundary, which keeps the `2^130 == 5 (mod p)` fold simple.

The addend input is delayed to align with the fold stage. Final timing closure
keeps that delay line in regular registers rather than SRLs, avoiding an
unhelpful routed SRL endpoint on the previous worst path.

### Precompute and throughput

At message start the MAC precomputes the powers of `r` needed by the lane update
and recombination schedule. That one-time cost is why the 16 KiB throughput test
reports lower overall throughput than steady-state throughput. Once filled, the
MAC keeps pace with the high-throughput ChaCha stream.

---

## 6. `xor_stage` — ciphertext XOR

**Zero latency** (combinational datapath), ~100 LUTs.

XORs the keystream and plaintext AXI4-Stream inputs to produce ciphertext. Two
subtleties make this more than a bare XOR gate:

1. **Byte masking past the message end.** Bytes beyond the final beat's `tkeep`
   are forced to zero rather than emitting raw keystream — this avoids leaking
   keystream material past the message boundary. The output `tkeep`/`tlast`
   come from the **plaintext** input; the keystream always carries
   `tkeep = 0xFFFF`.

2. **The DRAIN state.** `chacha20_keystream` always emits complete 512-bit
   blocks (4 beats), but plaintext may end mid-block. When plaintext `tlast`
   arrives before keystream beat 3, `xor_stage` enters **DRAIN** and silently
   consumes the leftover keystream beats up to the block boundary, then returns
   to `PASS` ready for the next operation. Without this, the keystream and
   plaintext streams would desynchronize across messages.

The `PASS`-state handshake is the standard AXI4-Stream *join*: each input is
`tready` only when its peer is `tvalid` and the downstream is `tready`. (Per
AXI4-Stream §2.3 rule A3.2, `tready` is permitted to depend on the opposite
channel's `tvalid` here.)

---

## 7. `tag_compare` — constant-time tag check

**1-cycle latency,** ~3 LUTs + 2 FFs.

Compares the computed Poly1305 tag against the received tag. Security-critical
detail: the comparison must be **constant-time** — its timing must not depend on
*where* (or whether) the tags differ, or an attacker could mount a timing oracle
attack to forge tags byte by byte.

The module XOR-reduces all 128 bits in parallel with no data-dependent
branching, so the result is available in fixed time regardless of the inputs. A
`/* synthesis keep */` attribute prevents the synthesis tool from replacing the
explicit XOR/OR tree with an equality comparator that might short-circuit and
leak timing.

One cycle after `tag_valid` pulses, both `match` and `done` pulse for one cycle.
`match` is only meaningful when `done = 1`.

---

## 8. `xchacha20_poly1305` — top-level AEAD core

**RFC 8439 §2.8 seal/open over XChaCha20, with AAD.** Wires the seven primitives
into one authenticated-encryption engine driven by a control FSM. Encrypt and
decrypt share one datapath, selected by a `mode` bit. Bulk data flows over
AXI4-Stream; key/nonce/lengths/tag are parallel ports.

### Control FSM

```
IDLE    → latch key/nonce/aad_len/msg_len/mode/tag_received on start
SUBKEY  → subkey = HChaCha20(key, nonce[127:0])
POLYKEY → keystream pass 1 (counter 0, 1 block); r = block[127:0] clamped
          (RFC 8439 §2.5.1), s = block[255:128]; hold r,s stable for the message
FEED_AAD→ stream AAD beats into Poly1305 (last beat zero-padded, tkeep 0xFFFF)
FEED_PAY→ keystream pass 2 (counter 1) → xor_stage; tee each payload beat to the
          output stream and Poly1305 (see below)
FEED_LEN→ one synthesized beat {le64(aad_len), le64(msg_len)}, Poly1305 tlast=1
TAGWAIT → encrypt: latch computed tag.  decrypt: drive tag_compare
VERIFY  → decrypt: latch the constant-time match into auth_ok / auth_valid
FINISH  → pulse done
```

Because `poly1305_mac` uses precomputed powers of `r`, the core holds the
clamped `r` and `s` registers stable for the whole message. One
`chacha20_keystream_pipe` instance serves both passes: pass-1 beats are
discarded (only `block_out` is sampled), pass-2 beats feed `xor_stage`.

### MAC framing — every Poly1305 block is a full 16-byte block

In AEAD mode the MAC input is `AAD ‖ pad16(AAD) ‖ ct ‖ pad16(ct) ‖ le64(len AAD)
‖ le64(len ct)`. The core synthesizes this so that **every** beat handed to
`poly1305_mac` is a zero-padded *full* 16-byte block with `tkeep = 0xFFFF`, and
asserts Poly1305 `tlast` only on the length block. Partial final AAD/payload
beats are zero-padded by masking the tail (the byte count comes from
`aad_len`/`msg_len`), so the partial-block / `2^(8N)` path inside `poly1305_mac`
is never exercised here. Edge cases handled explicitly: `aad_len = 0` (skip
FEED_AAD), `msg_len = 0` (skip FEED_PAY), and both zero (MAC over the length
block alone).

### The MAC-framing tee (the hard part)

During `FEED_PAY` each ciphertext beat must reach **two** consumers — the output
stream (DMA) and `poly1305_mac` — and may advance only when *both* have accepted
it. The core holds `xor_stage`'s `m_axis_ct_tready` low (which freezes its
combinational inputs, keeping the ciphertext beat stable) until per-beat
`out_taken` / `mac_taken` flags both set, then pulses ready for exactly one cycle
to consume one keystream + one plaintext beat. In the current high-throughput
design, the interleaved ChaCha stream is the practical steady-state limiter;
Poly1305 has enough lane-level parallelism to keep up once its precompute is
amortized.

On **decrypt** the input *is* the ciphertext: it is teed to `xor_stage` (to
recover plaintext for the output) **and**, tail-masked, to `poly1305_mac` (RFC
8439 authenticates the ciphertext, not the plaintext). Plaintext is released to
the output as it is produced — *before* authentication completes — so the host
must check `auth_ok` before trusting it (a documented contract, see
[`REGISTER_MAP.md`](REGISTER_MAP.md)).

### Stream contract

The input stream carries the AAD segment then the payload segment, each
beat-aligned — a beat never mixes AAD and payload bytes (they arrive as separate
DMA descriptors). The output carries ciphertext (encrypt) or plaintext (decrypt),
one beat per payload beat, with real `tkeep`/`tlast` on the final beat.

---

## 9. `xchacha20_poly1305_axil` — AXI4-Lite control wrapper

**Pure register file + standard AXI4-Lite slave.** A Zynq PS-side host programs
key/nonce/lengths/mode/tag, pulses `CTRL.start`, polls `STATUS`, and reads the
computed tag. Bulk data never crosses AXI-Lite — the wrapper passes the core's
`s_axis`/`m_axis` straight through to an AXI DMA in the block design. All
clamping and framing stay in the core, keeping this module a thin bridge.

The full register layout, byte ordering, the `TAG` dual-role (host-written
received tag on decrypt / hardware-written computed tag on encrypt), and the
host operating sequence are specified in [`REGISTER_MAP.md`](REGISTER_MAP.md).

See [`IMPLEMENTATION.md`](IMPLEMENTATION.md) for OOC and full-system timing
results, and [`validation/BOARD_VALIDATION_2026-06-25.md`](validation/BOARD_VALIDATION_2026-06-25.md)
for board evidence.
