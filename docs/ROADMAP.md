# Roadmap

What is done, what remains, and the order to do it in.

## Done — verified cipher primitives

All seven datapath modules are implemented and unit-tested:

- [x] `chacha20_qround` — quarter-round primitive
- [x] `chacha20_core` — 20-round block function (parameterized for ChaCha20/HChaCha20)
- [x] `hchacha20` — nonce extension / subkey derivation
- [x] `chacha20_keystream` — counter-mode AXI4-Stream keystream
- [x] `poly1305_mac` — one-time authenticator
- [x] `xor_stage` — byte-masked ciphertext XOR with DRAIN
- [x] `tag_compare` — constant-time tag check

## Done — top-level integration

- [x] **AEAD core** — `hdl/xchacha20_poly1305.sv`. Encrypt **and** decrypt in one
  datapath (`mode` bit), full RFC 8439 §2.8 framing **with AAD**, the MAC-framing
  tee (each ciphertext beat teed to the output stream and Poly1305, paced by the
  MAC), and constant-time verify on decrypt.
- [x] **AXI-Lite wrapper** — `hdl/xchacha20_poly1305_axil.sv` + register map in
  [`REGISTER_MAP.md`](REGISTER_MAP.md). Pure register file; bulk data stays on
  AXI4-Stream.
- [x] **AEAD reference model** — `sim/ref_impl.py` extended with the
  XChaCha20-Poly1305 construction, checked against the draft-irtf-cfrg-xchacha-03
  §A.3 known-answer vector.
- [x] **Integration tests** — `sim/test_xchacha20_poly1305.py` (9) and
  `sim/test_xchacha20_poly1305_axil.py` (4): known-answer vector, random
  round-trips, tamper detection, AAD/empty/partial-block edge cases, and
  backpressure. **41/41 tests passing overall.**

## Done — scripted FPGA implementation flow

- [x] **`xdc/xchacha20_poly1305.xdc`** — 150 MHz `clk_fast` constraint (OOC).
- [x] **`vivado/`** — scripted, project-less Tcl synth+impl (`build.tcl`,
  `run.sh`) targeting the Zybo Z7-20 (`xc7z020clg400-1`), Vivado 2025.1, with
  committed utilization / timing / power / DRC reports in `vivado/reports/`.
- [x] **Numbers captured** in [`IMPLEMENTATION.md`](IMPLEMENTATION.md): 8.1k LUT /
  6.1k FF / 84 DSP, ~0.52 W (vectorless).

## Remaining work

### 1. Pipeline the Poly1305 reduction *(timing fix — next up)*

First implementation does **not** meet 150 MHz: Fmax ≈ **38 MHz**, limited by a
~26 ns single-cycle path in `poly1305_mac` (cross-limb carry-normalize + the
`2^130 ≡ 5` fold; 69 cascaded CARRY4). The ChaCha20 core meets its 150 MHz
half-round timing and is *not* the limiter. Fix: spread the carry/normalize/fold
across cycles (or use a carry-save accumulator) so no single cycle holds the full
ripple — trades a little per-block latency for a large Fmax gain. Must keep the
41/41 RTL tests green and re-run the Vivado flow to confirm closure.

### 2. Full Zybo Z7-20 bring-up *(the deferred block design — do not forget)*

With the board in hand: install the Digilent board files (`vivado-boards`),
package the core as an AXI IP, build a **PS7 + AXI-DMA + our IP** block design,
generate a bitstream + `.xsa`, and validate on real hardware (this also resolves
the OOC reset-recovery routing artifact noted in `IMPLEMENTATION.md`).

### 3. Host driver — Rust userspace crate

A userspace driver targeting the [`REGISTER_MAP.md`](REGISTER_MAP.md) contract:
`mmap` the AXI-Lite register block, expose `seal()` / `open()`, and move bulk
data through the AXI DMA. Mirrors the science-eye Rust host pattern.

### 4. Stretch goals

- SAIF-driven power (post-synth sim) to replace the vectorless estimate.
- Post-synthesis gate-level simulation.
- Formal constant-time proof for `tag_compare`.

## Suggested order

1 (pipeline Poly1305 → close 150 MHz, re-measure) → 2 (Zybo bring-up + bitstream)
→ 3 (host driver) → 4 (polish). The AEAD is proven correct in RTL sim and builds
through Vivado; the critical path to a *useful* deployment is the timing fix then
hardware bring-up.
