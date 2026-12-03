# AXI-Lite Register Map — XChaCha20-Poly1305

The [`xchacha20_poly1305_axil`](../hdl/xchacha20_poly1305_axil.sv) wrapper exposes
a 32-bit AXI4-Lite slave for host control. It is a pure register file: it
collects key/nonce/lengths/mode/tag, pulses the core, and reports status. All
cryptographic work — HChaCha20 subkey derivation, Poly1305 `r` clamping, RFC 8439
§2.8 MAC framing, constant-time tag compare — happens inside the core.

**Bulk data does not pass through these registers.** Plaintext and ciphertext
move over the AXI4-Stream ports (`s_axis` in, `m_axis` out), which the wrapper
passes straight through to the core and on to an AXI DMA engine in the Vivado
block design. Only control plane traffic uses AXI-Lite.

## Register map

All registers are 32-bit, little-endian, at word-aligned byte offsets from the
slave base address.

| Offset | Name | Access | Description |
|--------|------|:------:|-------------|
| `0x00` | `CTRL`    | W   | bit0 `start` (self-clearing pulse), bit1 `mode` (0 = encrypt, 1 = decrypt) |
| `0x04` | `STATUS`  | R   | bit0 `done`, bit1 `busy`, bit2 `auth_ok`, bit3 `auth_valid` |
| `0x08` | `KEY0`    | W   | 256-bit key, word 0 (key bytes 0–3) |
| `0x0C` | `KEY1`    | W   | key bytes 4–7 |
| `0x10` | `KEY2`    | W   | key bytes 8–11 |
| `0x14` | `KEY3`    | W   | key bytes 12–15 |
| `0x18` | `KEY4`    | W   | key bytes 16–19 |
| `0x1C` | `KEY5`    | W   | key bytes 20–23 |
| `0x20` | `KEY6`    | W   | key bytes 24–27 |
| `0x24` | `KEY7`    | W   | key bytes 28–31 |
| `0x28` | `NONCE0`  | W   | 192-bit nonce, word 0 (nonce bytes 0–3) |
| `0x2C` | `NONCE1`  | W   | nonce bytes 4–7 |
| `0x30` | `NONCE2`  | W   | nonce bytes 8–11 |
| `0x34` | `NONCE3`  | W   | nonce bytes 12–15 |
| `0x38` | `NONCE4`  | W   | nonce bytes 16–19 |
| `0x3C` | `NONCE5`  | W   | nonce bytes 20–23 |
| `0x40` | `AAD_LEN` | R/W | associated-data length in bytes |
| `0x44` | `MSG_LEN` | R/W | payload (plaintext/ciphertext) length in bytes |
| `0x50` | `TAG0`    | R/W | 128-bit tag, word 0 (tag bytes 0–3) |
| `0x54` | `TAG1`    | R/W | tag bytes 4–7 |
| `0x58` | `TAG2`    | R/W | tag bytes 8–11 |
| `0x5C` | `TAG3`    | R/W | tag bytes 12–15 |

### Byte ordering

Every multi-word field is little-endian across both bytes and words: word 0 holds
the lowest-addressed bytes. A key stored in memory as `k[0], k[1], … k[31]` is
programmed as `KEY0 = le32(k[0..3])`, `KEY1 = le32(k[4..7])`, and so on. The same
convention applies to the nonce and tag. This matches the byte-0-at-`[7:0]`
packing used throughout the RTL and the `int.from_bytes(..., 'little')` packing
in the testbench.

### STATUS bits

| Bit | Name | Meaning |
|----:|------|---------|
| 0 | `done`       | Sticky: set when an operation completes, cleared when the next `start` is issued. |
| 1 | `busy`       | High while an operation is in flight. |
| 2 | `auth_ok`    | Decrypt only: the received tag matched the computed tag. |
| 3 | `auth_valid` | Decrypt only: `auth_ok` is meaningful (a verify has completed). |

On **encrypt**, `auth_ok` / `auth_valid` are not meaningful; read the computed
tag from `TAG0..3`. On **decrypt**, the wrapper still latches the core's computed
tag into `TAG0..3` on completion (useful for debugging a mismatch).

## TAG register dual role

`TAG0..3` are read/write and serve both directions:

- **Decrypt:** the host *writes* the received tag here *before* asserting
  `start`. The core latches it at `start` and feeds it to the constant-time
  comparator.
- **Encrypt (and decrypt debug):** on completion the hardware *overwrites*
  `TAG0..3` with the core's computed tag, which the host *reads* after `done`.

## Operating sequence (host / driver contract)

### Encrypt (seal)

1. Program `KEY0..7`, `NONCE0..5`, `AAD_LEN`, `MSG_LEN`.
2. Set up the DMA: MM2S descriptor for `[AAD bytes][plaintext bytes]`, S2MM
   descriptor sized for the ciphertext (`MSG_LEN` bytes).
3. Write `CTRL = 0x1` (`start = 1`, `mode = 0`).
4. Poll `STATUS` until `done = 1` (or wait on a DMA/interrupt completion).
5. Read the ciphertext from the S2MM buffer and the tag from `TAG0..3`.

### Decrypt (open)

1. Program `KEY0..7`, `NONCE0..5`, `AAD_LEN`, `MSG_LEN`, and the received tag in
   `TAG0..3`.
2. Set up the DMA: MM2S descriptor for `[AAD bytes][ciphertext bytes]`, S2MM
   descriptor sized for the plaintext.
3. Write `CTRL = 0x3` (`start = 1`, `mode = 1`).
4. Poll `STATUS` until `done = 1`.
5. Check `auth_ok`. **Only trust the recovered plaintext if `auth_ok = 1`.**

### Stream framing contract

The input stream carries the AAD segment immediately followed by the payload
segment, and **each segment is beat-aligned** — a single 128-bit beat never mixes
AAD and payload bytes. In practice this means AAD and payload are separate DMA
descriptors. The final beat of each segment may be partial; the core derives the
valid byte count from `AAD_LEN` / `MSG_LEN` and zero-pads internally for the MAC.

On decrypt the plaintext is streamed out as it is produced, **before**
authentication finishes. The host must not act on the plaintext until it has
confirmed `auth_ok = 1`.

## Host drivers

The current board-validated host path is the Python/PYNQ driver in
[`../sw/xchacha_driver.py`](../sw/xchacha_driver.py). It programs these AXI-Lite
registers, moves AAD/payload data through AXI DMA, reuses DMA buffers for
measurement, and enforces the decrypt rule that plaintext is not trusted unless
`auth_ok = 1`.

A lower-overhead Rust or C userspace driver remains a possible optimization. It
would mirror the [science-eye Rust pattern](../README.md): `mmap` the AXI-Lite
register block, expose `seal()` / `open()` methods over typed register
accessors, and move bulk data through AXI DMA via `/dev/dma` or a UIO mapping.
This document is the register contract that such a driver would target.
