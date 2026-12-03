# Agent Handoff — XChaCha20-Poly1305 Zybo Z7-20

## Current Status

- **RTL regression:** `54/54` cocotb tests passing.
- **OOC AEAD timing:** Vivado 2025.1 closes `xchacha20_poly1305_axil` at
  150 MHz on `xc7z020clg400-1` with `WNS=+0.096 ns`, reported Fmax
  `~152.2 MHz`.
- **Full-system timing:** the routed PS7 + AXI DMA + AEAD `system_wrapper`
  closes at 150 MHz with `WNS=+0.107 ns`, clean setup/hold, and reported Fmax
  `~152.4 MHz`.
- **Board validation:** the 150 MHz overlay loads on Zybo Z7-20 and passes
  encrypt, decrypt, AAD/partial-block, empty-input, and tampered-tag tests.
- **Throughput:** the RTL/core model is about `0.96-0.98 GB/s` at 150 MHz; the
  measured Python/PYNQ/DMA end-to-end path is about `75-76 MB/s` for 1 MiB
  payloads with reused buffers.

## Important Performance Boundary

The project did reach approximately 1 GB/s at the RTL datapath / cycle-model
level. It did **not** reach 1 GB/s as a board-measured Linux/PYNQ end-to-end
result. The measured board path includes host overhead, buffer copies/cache
maintenance, register programming, DMA setup/completion, status polling, and tag
readback.

This distinction should be preserved in any README, portfolio, or review text:

> Core/datapath model: ~0.96-0.98 GB/s at 150 MHz.
>
> Board end-to-end measurement: ~75-76 MB/s for 1 MiB payloads at 150 MHz.

## DMA Issue Resolution

The earlier `RuntimeError: DMA channel not started` failure is resolved.

Root cause:

- The board was running an old/mismatched overlay.
- The old block design had broken DMA/PS integration: missing HP clocks, bad or
  unassigned AXI address paths, and width/configuration mismatches.
- AXI DMA halted after a bus/protocol error, which PYNQ surfaced as
  `DMA channel not started`.

Final fix:

- `vivado/build_bd.tcl` now lets Vivado automate the memory-mapped DMA paths.
- AXI DMA MM2S goes through PS HP0.
- AXI DMA S2MM goes through PS HP1.
- The AEAD stream path remains 128-bit AXI4-Stream.
- The board software uses the current overlay and matching `.hwh`.

## Timing Closure Notes

OOC AEAD closure:

- `poly1305_modmul.add_dl` is kept in registers rather than inferred SRLs.
- `chacha20_keystream_pipe.fb_final` has a fanout hint so Vivado can replicate
  the final-add route.

Full-system closure:

- The first 150 MHz full-system run missed timing at `WNS=-0.514 ns`.
- The worst path was in AXI DMA S2MM byte-count logic, not the AEAD datapath.
- Reducing AXI DMA BTT width from 26 to 21 bits retained the required transfer
  size range and removed unnecessary timing pressure.
- `Performance_Explore` closed the final route at `WNS=+0.107 ns`.

## Key Artifacts

- Full-system build script: `vivado/build_bd.tcl`
- Full-system runner: `vivado/run_bd.sh`
- Timing helper: `vivado/timing_bd.tcl`
- Current 150 MHz reports: `vivado/reports_bd/150MHz/`
- Current 150 MHz overlay artifacts: `deploy/system_150MHz.bit`,
  `deploy/system_150MHz.hwh`
- Board driver: `sw/xchacha_driver.py`
- Board bring-up test: `sw/xchacha_bringup.py`
- Throughput script: `sw/measure_throughput.py`
- Board validation record:
  `docs/validation/BOARD_VALIDATION_2026-06-25.md`
- 100/150 MHz throughput CSVs:
  `docs/validation/throughput_results_100mhz.csv`,
  `docs/validation/throughput_results_150mhz.csv`

## Next Useful Work

1. Add DMA-only and register-only microbenchmarks to split the remaining
   ~1.8-1.9 ms fixed operation cost.
2. Add a batched API if the target workload can process multiple messages per
   overlay load/buffer allocation cycle.
3. Measure board rail power, or at minimum collect SAIF-driven power, before
   making strong power-efficiency claims.
4. Keep future docs explicit about scope: OOC core, full-system route,
   RTL/cycle-model throughput, and board end-to-end throughput are different
   evidence types.
