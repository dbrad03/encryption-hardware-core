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
> implements through Vivado 2025.1 for the Zybo Z7-20. A Poly1305 pipelining pass
> lifted the closed frequency from ~38 MHz to **≈ 81 MHz** (all tests still
> passing); reaching 150 MHz needs deeper rework of *both* the Poly1305 multiply
> and the ChaCha20 core (~90 MHz). See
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
| Area | 8,445 LUT (16%) · 6,792 FF (6%) · 100 DSP (45%) · 0 BRAM |
| Timing @ 150 MHz | **not met** — Fmax ≈ **81 MHz** (after Poly1305 pipelining; was ~38 MHz) |
| Limiting path | Poly1305 26×29 limb multiply (two cascaded DSP48E1); ChaCha20 core next at ~90 MHz |
| Power | ≈ 0.36 W (vectorless estimate) |

A Poly1305 pipelining pass (per-limb sequential carry + registered multiply,
bit-identical, 41/41 tests still pass) lifted Fmax from ~38 to ~81 MHz. Reaching
150 MHz needs deeper, structural rework of **both** remaining limiters — the
Poly1305 limb multiply *and* the ChaCha20 core (~90 MHz) — which is a separate
decision, not yet done. Full numbers, the layered critical-path analysis, and the
options are in [`docs/IMPLEMENTATION.md`](docs/IMPLEMENTATION.md). Also remaining:
the full Zybo PS+DMA block design / bitstream and a host driver against the
[register map](docs/REGISTER_MAP.md).

---

## Design highlights

- **Pipelined ChaCha20 core.** A full quarter-round does not close timing in one
  cycle on Artix-7, so the core registers state every *half* quarter-round (two
  ARX steps). One double-round = 4 cycles; 10 double-rounds + load + output =
  **42 cycles per 64-byte block**. (Measured: the half-round path is ~11 ns,
  i.e. ~90 MHz on the −1 part — better than a full quarter-round but short of
  150 MHz; reaching 150 would need per-ARX-step registering.)
- **Rotations are free.** All four ChaCha20 rotation amounts are implemented as
  wire reorderings, consuming zero LUTs.
- **Poly1305 in 5 × 26-bit limbs.** Each partial product fits in 52 bits and at
  most five accumulate per column (< 2^55), so the schoolbook multiply stays
  inside 64-bit accumulators (DSP48E1). Carry propagation is **pipelined** — the
  block-add, the `2^130≡5` reduction, and the multiply-accumulate are each spread
  across cycles (~32 cycles/block) so no single cycle holds a long carry ripple.
  The remaining limiter is the 26×29 limb multiply (two cascaded DSPs); narrowing
  the limbs to one DSP per product is the next Poly1305 step (see
  [implementation results](docs/IMPLEMENTATION.md)).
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
pip install -r requirements.txt

# run the whole suite (exits non-zero if anything fails)
source .venv/bin/activate
./scripts/run_tests.sh
```

`scripts/run_tests.sh` runs every `sim/test_*.py` and aggregates pass/fail; each
runner builds its module with Icarus, runs the cocotb tests, and writes an FST
waveform to `sim/sim_build/<module>.fst` for inspection in GTKWave. To run one
module: `cd sim && python test_poly1305.py`.

---

## Continuous integration

Two GitHub Actions workflows ([`.github/workflows/`](.github/workflows/)):

- **`sim`** — the cocotb regression, on every push and PR. Runs on a
  GitHub-hosted runner: it builds Icarus Verilog 13.0 (cached) and runs
  `scripts/run_tests.sh`.
- **`synth`** — out-of-context Vivado synthesis + implementation. Vivado is
  proprietary and large, so this targets a **self-hosted runner** with Vivado on
  `PATH`, labelled `[self-hosted, vivado]`. It runs `vivado/run.sh`, posts the
  Fmax / utilization to the job summary, and uploads `vivado/reports/` as
  artifacts. Triggered manually (`workflow_dispatch`) or on changes to
  `hdl/`, `xdc/`, `vivado/`. Synthesis errors fail the job; timing-not-met is
  reported but non-blocking while 150 MHz closure is in progress.

To enable `synth`: on a machine with Vivado, add a self-hosted runner
(Settings → Actions → Runners) with the `vivado` label, ensure `vivado` is on its
`PATH`, then run the workflow.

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
