# XChaCha20-Poly1305 AEAD — FPGA Implementation

A hardware implementation of the **XChaCha20-Poly1305** authenticated encryption
cipher (AEAD), written in SystemVerilog and verified with a cocotb / Icarus
Verilog testbench. Targets the Digilent Zybo Z7-20 (Zynq-7020,
`xc7z020clg400-1`); the ChaCha20 datapath is designed for 150 MHz.

XChaCha20-Poly1305 is the extended-nonce variant of the IETF ChaCha20-Poly1305
construction (RFC 8439), as used in libsodium and WireGuard. The 192-bit nonce
removes the need for a stateful counter to avoid nonce reuse, making it well
suited to high-throughput, line-rate encryption.

> **Status:** The full AEAD is implemented and verified end-to-end in RTL
> simulation — primitives, the top-level encrypt/decrypt core (with AAD), and the
> AXI-Lite control wrapper (**41/41 tests passing**), including the published
> draft-irtf-cfrg-xchacha-03 §A.3 known-answer vector. It also synthesizes and
> implements cleanly through Vivado 2025.1 for the Zybo Z7-20. First
> implementation surfaced a real finding: the design currently closes only
> **≈ 38 MHz** — Poly1305's single-cycle modular reduction is the bottleneck, and
> pipelining it is the next optimization. See
> [`docs/IMPLEMENTATION.md`](docs/IMPLEMENTATION.md), [Project
> Status](#project-status), and [`docs/ROADMAP.md`](docs/ROADMAP.md).

---

## What this implements

```
                    192-bit nonce            256-bit key
                         │                        │
                ┌────────┴────────┐               │
                │  nonce[0:15]    │               │
                ▼                 ▼               ▼
          ┌───────────────────────────────────────────┐
          │            HChaCha20 (hchacha20)           │   nonce extension
          │   key + nonce[0:15]  ──►  256-bit subkey   │
          └───────────────────────────────────────────┘
                                │ subkey
                ┌───────────────┴───────────────┐
                ▼                                ▼
   nonce[16:23] + counter            ┌────────────────────┐
                │                     │  block 0 keystream │  ► Poly1305 key
                ▼                     │  (counter = 0)     │    (r, s)
   ┌─────────────────────────┐       └────────────────────┘
   │  ChaCha20 keystream      │
   │  (chacha20_keystream     │   counter ≥ 1
   │   over chacha20_core)    │ ───────────────► keystream beats
   └─────────────────────────┘                        │
                                                       ▼
                  plaintext ──►  ┌─────────────┐  ciphertext ──►  output
                                 │  xor_stage  │ ──────┐
                                 └─────────────┘       │
                                                       ▼
                                         ┌──────────────────────┐
                                         │   Poly1305 MAC        │  ► 128-bit tag
                                         │   (poly1305_mac)      │
                                         └──────────────────────┘
                                                       │
                          received tag ──►  ┌──────────────────┐
                                            │  tag_compare     │ ► match / done
                                            │  (constant-time) │
                                            └──────────────────┘
```

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for a module-by-module
breakdown and the design rationale behind each timing/area decision.

---

## Project status

| Module | File | Role | Tests | Status |
|---|---|---|:--:|:--:|
| ChaCha20 quarter-round | [`hdl/chacha20_qround.sv`](hdl/chacha20_qround.sv) | Combinational ARX primitive | 3 | ✅ |
| ChaCha20 core | [`hdl/chacha20_core.sv`](hdl/chacha20_core.sv) | Iterative 20-round block function | 3 | ✅ |
| HChaCha20 | [`hdl/hchacha20.sv`](hdl/hchacha20.sv) | Nonce extension / subkey derivation | 3 | ✅ |
| ChaCha20 keystream | [`hdl/chacha20_keystream.sv`](hdl/chacha20_keystream.sv) | Counter-mode AXI4-Stream keystream | 5 | ✅ |
| Poly1305 MAC | [`hdl/poly1305_mac.sv`](hdl/poly1305_mac.sv) | One-time authenticator (5×26-bit limbs) | 5 | ✅ |
| XOR stage | [`hdl/xor_stage.sv`](hdl/xor_stage.sv) | Byte-masked keystream/plaintext XOR | 5 | ✅ |
| Tag compare | [`hdl/tag_compare.sv`](hdl/tag_compare.sv) | Constant-time 128-bit tag check | 4 | ✅ |
| **Top-level AEAD** | [`hdl/xchacha20_poly1305.sv`](hdl/xchacha20_poly1305.sv) | Integration + control FSM + MAC framing | 9 | ✅ |
| AXI-Lite register file | [`hdl/xchacha20_poly1305_axil.sv`](hdl/xchacha20_poly1305_axil.sv) | Host control / status interface | 4 | ✅ |
| FPGA constraints | [`xdc/`](xdc/xchacha20_poly1305.xdc) | 150 MHz `clk_fast` timing | — | ✅ |
| Vivado flow | [`vivado/`](vivado/) | Scripted OOC synth + impl + reports | — | ✅ |

**41/41 unit + integration tests passing** across all nine modules. The full
AEAD — encrypt and decrypt with associated data — is verified end-to-end against
an independent Python model and the published XChaCha20-Poly1305 known-answer
vector.

### Implementation (Vivado 2025.1, OOC, `xc7z020clg400-1`)

| | Result |
|---|---|
| Area | 8,131 LUT (15%) · 6,059 FF (6%) · 84 DSP (38%) · 0 BRAM |
| Timing @ 150 MHz | **not met** — Fmax ≈ **38 MHz** |
| Bottleneck | `poly1305_mac` single-cycle modular reduction (~26 ns, 69 cascaded CARRY4) |
| Power | ≈ 0.52 W (vectorless estimate) |

This is an honest first-pass result: the ChaCha20 datapath meets its 150 MHz
half-round timing, but Poly1305's reduction is not yet pipelined for it. Full
numbers, the critical-path analysis, and the fix plan are in
[`docs/IMPLEMENTATION.md`](docs/IMPLEMENTATION.md). What remains: pipeline the
Poly1305 reduction, the full Zybo PS+DMA block design / bitstream, and a host
driver against the [register map](docs/REGISTER_MAP.md).

---

## Design highlights

- **Pipelined ChaCha20 core at 150 MHz.** A full quarter-round does not close
  timing in one cycle on Artix-7, so the core registers state every *half*
  quarter-round (two ARX steps). One double-round = 4 cycles; 10 double-rounds +
  load + output = **42 cycles per 64-byte block** (~228 MB/s).
- **Rotations are free.** All four ChaCha20 rotation amounts are implemented as
  wire reorderings, consuming zero LUTs.
- **Poly1305 in 5 × 26-bit limbs.** Each partial product fits in 52 bits and at
  most five accumulate per column (< 2^55), so the schoolbook multiply stays
  inside 64-bit accumulators (mapped to 84 DSP48E1). Per-block latency is **8
  cycles**. *Caveat:* the cross-limb carry-normalize + `2^130≡5` fold is
  currently done in one cycle — a ~26 ns ripple that is the design's timing
  bottleneck (see [implementation results](docs/IMPLEMENTATION.md)); pipelining
  it is the next optimization.
- **Constant-time tag comparison.** A parallel XOR-reduce evaluates all 128 bits
  with no data-dependent branching; a `synthesis keep` attribute stops the tool
  from substituting a timing-variable equality primitive.
- **AXI4-Stream throughout.** The datapath uses 128-bit AXI4-Stream beats with
  `tkeep`/`tlast`, including a correct stream-join with backpressure in
  `xor_stage` and a DRAIN state to consume keystream past a short final block.

---

## Repository layout

```
xchacha20-poly1305/
├── hdl/                  SystemVerilog RTL (9 modules, all verified)
│   ├── xchacha20_poly1305.sv       top-level AEAD core (FSM + MAC framing)
│   └── xchacha20_poly1305_axil.sv  AXI-Lite control wrapper
├── sim/                  cocotb 2.0 testbenches + Python reference model
│   ├── ref_impl.py       Golden reference (ChaCha20 / Poly1305 / AEAD in Python)
│   ├── tb_utils.py       Shared testbench helpers (reset, handshake)
│   └── test_*.py         One self-contained runner per module
├── xdc/                  150 MHz clk_fast timing constraints
├── vivado/               Scripted OOC synth+impl flow (build.tcl, run.sh, reports/)
└── docs/                 Detailed documentation
    ├── ARCHITECTURE.md   Per-module design + rationale
    ├── VERIFICATION.md   Test inventory and methodology
    ├── REGISTER_MAP.md   AXI-Lite register map + host driver contract
    ├── IMPLEMENTATION.md Synthesis results: area / timing / power
    └── ROADMAP.md        Remaining work
```

---

## Building and running the tests

**Prerequisites:** Python 3.13, [Icarus Verilog](https://steveicarus.github.io/iverilog/)
13.0+, and a virtualenv with cocotb 2.0.

```bash
# one-time setup
python -m venv .venv
source .venv/bin/activate
pip install cocotb

# run the whole suite (each test file is its own runner)
source .venv/bin/activate
cd sim
for t in test_chacha20_qround test_chacha20_core test_hchacha20 \
         test_chacha20_keystream test_poly1305 test_xor_stage test_tag_compare \
         test_xchacha20_poly1305 test_xchacha20_poly1305_axil; do
    python "$t.py"
done
```

Each runner builds its module with Icarus, runs the cocotb tests, and writes an
FST waveform to `sim/sim_build/<module>.fst` for inspection in GTKWave.

---

## Verification approach

Every module is checked against an independent Python reference
([`sim/ref_impl.py`](sim/ref_impl.py)) and, where they exist, the official
RFC 8439 / XChaCha known-answer test vectors. Tests cover not just the happy
path but AXI4-Stream backpressure, partial final blocks, back-to-back operations
without reset, and (for the MAC) multi-block accumulation. See
[`docs/VERIFICATION.md`](docs/VERIFICATION.md) for the full inventory.

---

## References

- [RFC 8439](https://datatracker.ietf.org/doc/html/rfc8439) — ChaCha20 and Poly1305 for IETF Protocols
- [draft-irtf-cfrg-xchacha](https://datatracker.ietf.org/doc/html/draft-irtf-cfrg-xchacha-03) — XChaCha20 extended-nonce construction
- D. J. Bernstein, [*ChaCha, a variant of Salsa20*](https://cr.yp.to/chacha.html)
