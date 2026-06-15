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

## Remaining work

### 1. FPGA flow — `xdc/` and `vivado/`

Both directories exist but are empty.
- `xdc/`: timing constraints (150 MHz `clk_fast`), pin/IO assignments.
- `vivado/`: a scripted (Tcl) synthesis + implementation project so the build is
  reproducible from the command line. Capture utilization and timing-closure
  reports — these make strong portfolio artifacts.

### 2. Host driver — Rust userspace crate

A userspace driver targeting the [`REGISTER_MAP.md`](REGISTER_MAP.md) contract:
`mmap` the AXI-Lite register block, expose `seal()` / `open()`, and move bulk
data through the AXI DMA. Mirrors the science-eye Rust host pattern.

### 3. Stretch goals

- Post-synthesis gate-level simulation.
- Throughput/area optimization pass; report MB/s and LUT/FF/DSP usage.
- Formal constant-time proof for `tag_compare`.

## Suggested order

1 (real timing/area numbers from synthesis) → 2 (host driver) → 3 (polish). The
AEAD is now proven correct as a whole in RTL simulation; everything remaining is
the physical-implementation and host-integration flow.
