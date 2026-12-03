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
  reported Fmax `~152.2 MHz`, timing met at 150 MHz for the OOC core.
- [x] **Zybo board bring-up.** The automated PS7 + AXI DMA design uses HP0 for
  MM2S and HP1 for S2MM.
- [x] **Full-system 150 MHz timing closure.** Reducing the unused DMA BTT width
  to 21 bits and using `Performance_Explore` produced `WNS=+0.107 ns`,
  `TNS=0`, and clean hold timing.
- [x] **Hardware functional validation.** Encrypt, decrypt, AAD, partial blocks,
  empty inputs, and tampered-tag rejection pass against the Python reference.
- [x] **Host driver and throughput sweep.** Persistent DMA buffers reduce fixed
  operation latency and measure about 75 MB/s end-to-end for 1 MiB payloads at
  150 MHz.

## Current Performance

- **Core/datapath throughput:** `~976 MB/s` steady-state payload throughput at
  150 MHz from RTL simulation; `~862 MB/s` overall for the 16 KiB throughput
  test including startup/precompute overhead.
- **Board end-to-end throughput:** about `75-76 MB/s` for 1 MiB payloads at
  150 MHz with reused PYNQ DMA buffers.
- **OOC AEAD area:** 19,201 LUT, 26,913 FF, 100 DSP48E1, 0 BRAM.
- **Full-system area:** 22,688 LUT, 31,460 FF, 100 DSP48E1, 4 RAMB36, 2 RAMB18.
- **Power:** 0.684 W OOC vectorless estimate; 2.047 W full-system vectorless
  estimate.

The ~1 GB/s number is not a board measurement. Board evidence and end-to-end
throughput are recorded in
[`validation/BOARD_VALIDATION_2026-06-25.md`](validation/BOARD_VALIDATION_2026-06-25.md).

## Remaining Work

### 1. Driver/Software Optimization

Reduce the remaining approximately 1.9 ms fixed Python/PYNQ overhead, add
batching where the API permits it, and separate DMA-only timing from total
operation timing.

### 2. Hardware Measurement

Measure board rail power and replace the vectorless estimate with stronger
activity-driven or physical evidence.

### 3. Stretch Verification

- Gate-level or post-synthesis simulation.
- Formal AXI4-Lite/AXI4-Stream protocol checks.
- Formal constant-time proof for `tag_compare`.
- SAIF-driven power estimate to replace vectorless activity.

## Suggested Order

1. DMA-only and batched host measurements.
2. Board power measurement.
3. Portfolio polish with the archived board evidence.
