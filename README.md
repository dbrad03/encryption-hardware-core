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
> simulation — primitives, high-throughput encrypt/decrypt core with AAD, and the
> AXI-Lite control wrapper (**54/54 tests passing**), including the published
> draft-irtf-cfrg-xchacha-03 §A.3 known-answer vector. Vivado 2025.1 OOC
> place-and-route for the AEAD core meets the 150 MHz constraint
> (`WNS=+0.096 ns`, reported Fmax ≈ **152.2 MHz**). The full PS7 + AXI DMA
> block design also meets 150 MHz post-route (`WNS=+0.107 ns`) and is
> board-validated on a Zybo Z7-20. RTL simulation / cycle modeling shows
> **~0.96-0.98 GB/s core payload throughput** at 150 MHz, while measured
> PYNQ/DMA end-to-end throughput is about **75-76 MB/s** for 1 MiB payloads.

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
   │  (chacha20_keystream_pipe│   counter ≥ 1
   │   interleaved U=8 ring)  │ ───────────────► keystream beats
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
| ChaCha20 keystream | [`hdl/chacha20_keystream.sv`](hdl/chacha20_keystream.sv) | Reference iterative AXI4-Stream keystream | 5 | ✅ |
| High-throughput ChaCha20 keystream | [`hdl/chacha20_keystream_pipe.sv`](hdl/chacha20_keystream_pipe.sv) | Interleaved U=8 keystream ring | 6 | ✅ |
| Poly1305 modmul | [`hdl/poly1305_modmul.sv`](hdl/poly1305_modmul.sv) | 100-DSP modular multiplier used by MAC lanes | 4 | ✅ |
| Poly1305 MAC | [`hdl/poly1305_mac.sv`](hdl/poly1305_mac.sv) | Independent-lane one-time authenticator | 7 | ✅ |
| XOR stage | [`hdl/xor_stage.sv`](hdl/xor_stage.sv) | Byte-masked keystream/plaintext XOR | 5 | ✅ |
| Tag compare | [`hdl/tag_compare.sv`](hdl/tag_compare.sv) | Constant-time 128-bit tag check | 4 | ✅ |
| **Top-level AEAD** | [`hdl/xchacha20_poly1305.sv`](hdl/xchacha20_poly1305.sv) | Integration + control FSM + MAC framing | 9 | ✅ |
| AXI-Lite register file | [`hdl/xchacha20_poly1305_axil.sv`](hdl/xchacha20_poly1305_axil.sv) | Host control / status interface | 4 | ✅ |
| FPGA constraints | [`xdc/`](xdc/xchacha20_poly1305.xdc) | 150 MHz `clk_fast` timing | — | ✅ |
| Vivado flow | [`vivado/`](vivado/) | Scripted OOC and PS7/DMA full-system builds | — | ✅ |
| Zybo board integration | [`vivado/build_bd.tcl`](vivado/build_bd.tcl) | PS7, AXI DMA, HP0/HP1, AEAD overlay | — | ✅ @ 150 MHz |
| PYNQ driver | [`sw/xchacha_driver.py`](sw/xchacha_driver.py) | Register control and reusable DMA buffers | — | ✅ |

**54/54 unit + integration tests passing** across all modules. The full
AEAD — encrypt and decrypt with associated data — is verified end-to-end against
an independent Python model and the published XChaCha20-Poly1305 known-answer
vector. A 16 KiB throughput test also verifies ciphertext/tag correctness while
measuring steady-state output cadence.

### Implementation and board evidence (Vivado 2025.1, `xc7z020clg400-1`)

| Scope | Result |
|---|---|
| OOC AEAD core area | 19,201 LUT (36%) · 26,913 FF (25%) · 100 DSP (45%) · 0 BRAM |
| OOC AEAD timing @ 150 MHz | **met** — WNS **+0.096 ns**, reported Fmax ≈ **152.2 MHz** |
| Full PS7/DMA system timing @ 150 MHz | **met** — WNS **+0.107 ns**, clean setup/hold |
| Core throughput model @ 150 MHz | **~976 MB/s** steady-state payload, **~862 MB/s** overall on the 16 KiB RTL test |
| Board end-to-end throughput @ 150 MHz | **~75-76 MB/s** for 1 MiB payloads with reused PYNQ DMA buffers |
| Power estimates | OOC AEAD ≈ 0.684 W vectorless; full system ≈ 2.047 W vectorless |

The ~1 GB/s figure is the RTL datapath/cycle-model throughput, not the measured
Linux/PYNQ board throughput. The board result includes Python driver overhead,
buffer copies/cache maintenance, register programming, DMA setup/completion, and
tag/status access. Full PPA numbers and timing-closure notes are in
[`docs/IMPLEMENTATION.md`](docs/IMPLEMENTATION.md) and
[`docs/TIMING_CLOSURE.md`](docs/TIMING_CLOSURE.md). Board evidence is recorded
in [`docs/validation/BOARD_VALIDATION_2026-06-25.md`](docs/validation/BOARD_VALIDATION_2026-06-25.md).

---

## Design highlights

- **High-throughput ChaCha20 stream.** The integrated datapath uses
  `chacha20_keystream_pipe`, an interleaved U=8 ring that keeps eight partial
  ChaCha blocks in flight and emits roughly one 64-byte block every 10 cycles.
  The older iterative `chacha20_keystream` remains in the repo as a tested
  reference/area-oriented implementation.
- **Rotations are free.** All four ChaCha20 rotation amounts are implemented as
  wire reorderings, consuming zero LUTs.
- **Independent-lane Poly1305.** The MAC precomputes powers of `r` and uses
  parallel lanes plus a 100-DSP modular multiplier to keep up with the high-rate
  ChaCha stream. This is the throughput path used by the integrated AEAD.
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
├── hdl/                  SystemVerilog RTL (all core modules verified)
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
    ├── TIMING_CLOSURE.md Timing-closure record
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
  `hdl/`, `xdc/`, `vivado/`. The current checked reports meet 150 MHz; future
  timing failures should be treated as regressions unless the target/constraints
  intentionally change.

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
