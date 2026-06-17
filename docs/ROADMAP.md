# Roadmap

What is done, what remains, and the order to do it in.

## Done

- [x] **Cipher primitives and datapath modules.** ChaCha20, HChaCha20,
  high-throughput keystream generation, Poly1305, XOR, tag compare, and AEAD
  integration are implemented in SystemVerilog.
- [x] **Encrypt/decrypt AEAD core.** `hdl/xchacha20_poly1305.sv` supports AAD,
  partial final blocks, authentication failure reporting, and output
  backpressure.
- [x] **AXI-Lite wrapper.** `hdl/xchacha20_poly1305_axil.sv` exposes the register
  contract in [`REGISTER_MAP.md`](REGISTER_MAP.md). Bulk data remains on
  AXI4-Stream.
- [x] **RTL verification.** Full cocotb regression is **54/54 passing**, including
  RFC/XChaCha vectors, random round trips, decrypt failures, AAD/empty/partial
  cases, AXI-Stream backpressure, AXI-Lite register access, and a 16 KiB
  throughput test.
- [x] **Scripted Vivado OOC flow.** `vivado/run.sh` targets the Zybo Z7-20 part
  (`xc7z020clg400-1`) and emits committed timing, utilization, power, and DRC
  reports.
- [x] **150 MHz timing closure.** Current post-route result is `WNS=+0.096 ns`,
  reported Fmax `~152.2 MHz`, timing met at 150 MHz.

## Current Pre-Board Performance

- **Throughput:** `~976 MB/s` steady-state payload throughput at 150 MHz from RTL
  simulation; `~862 MB/s` overall for the 16 KiB throughput test including
  startup/precompute overhead.
- **Area:** 19,201 LUT, 26,913 FF, 100 DSP48E1, 0 BRAM.
- **Power:** 0.684 W vectorless Vivado estimate, medium confidence.

These are not board-measured numbers. They are RTL simulation and OOC
implementation artifacts.

## Remaining Work

### 1. Full Zybo Z7-20 Bring-Up

Install Digilent board files, package the core as AXI IP, build a PS7 + AXI-DMA
+ AEAD block design, generate bitstream and `.xsa`, and validate encrypt/decrypt
on hardware.

### 2. Host Driver

Build a userspace driver against [`REGISTER_MAP.md`](REGISTER_MAP.md): program
AXI-Lite registers, move AAD/payload through AXI DMA, expose `seal()` / `open()`,
and enforce the decrypt rule that plaintext is not trusted until `auth_ok = 1`.

### 3. Hardware Measurement

Measure board throughput and power with the real DMA/driver path. Compare against
the current pre-board expectation:

- Steady-state datapath target: ~976 MB/s at 150 MHz.
- 16 KiB operation target: ~862 MB/s before driver/DMA overhead.

### 4. Stretch Verification

- Gate-level or post-synthesis simulation.
- Formal AXI4-Lite/AXI4-Stream protocol checks.
- Formal constant-time proof for `tag_compare`.
- SAIF-driven power estimate to replace vectorless activity.

## Suggested Order

1. Board block design and bitstream.
2. Minimal host/DMA validation.
3. Hardware throughput and power measurement.
4. Portfolio polish with board evidence and demo artifacts.
