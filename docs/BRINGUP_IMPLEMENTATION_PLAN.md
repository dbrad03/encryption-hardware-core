# Bring-up Implementation Record

This document records the Zybo Z7-20 bring-up work that was added to the repo.
The goal was to produce reproducible board artifacts and full-system
timing/throughput numbers without weakening the OOC datapath evidence.

## Added Files

| Area | File(s) | Purpose |
|---|---|---|
| Block design | `vivado/build_bd.tcl` | Generate the PS7 + AXI DMA + AEAD block design from source |
| Block design runner | `vivado/run_bd.sh` | Batch entry point for the full-system Vivado build |
| IP packaging | integrated proc in `build_bd.tcl` | Package `xchacha20_poly1305_axil` with AXI-Lite and AXI4-Stream interfaces |
| Full-system reports | `vivado/reports_bd/` | Timing, utilization, DRC, power, and summary for `system_wrapper` |
| Timing helper | `vivado/timing_bd.tcl` | Regenerate focused post-route timing reports and machine-readable summary |
| Board software | `sw/xchacha_bringup.py` | Minimal PYNQ/Linux first-light driver |
| Board software | `sw/xchacha_driver.py` | Reusable register/DMA helper used by tests and measurements |
| Measurement script | `sw/measure_throughput.py` | Payload sweep, CSV output, and correctness checks |
| Validation output | `docs/validation/` | Board bring-up artifact, timing summary, throughput summary, power notes |

## Phase 1: Vivado Block Diagram

`vivado/build_bd.tcl` creates a project-backed block design separate from the
existing OOC `vivado/build.tcl`, so OOC datapath timing and full-system overlay
timing remain easy to reproduce independently.

Required block design:

- `processing_system7_0`
  - Apply Zybo Z7-20 board preset.
  - Enable one GP master port for AXI-Lite control.
  - Enable HP0 and HP1 slave ports for DMA access to DDR.
  - Configure `FCLK_CLK0` from `FCLK_MHZ`; validated at 100 MHz and 150 MHz.
- `proc_sys_reset_0`
  - Driven by `FCLK_CLK0` and PS reset.
  - Supplies synchronized active-low resets to AXI and the AEAD core.
- `axi_dma_0`
  - Simple DMA mode first; scatter-gather can be deferred.
  - MM2S stream connects to AEAD input.
  - S2MM stream connects to AEAD output.
  - 128-bit AXI4-Stream data path.
  - MM2S memory-mapped path automated through PS HP0.
  - S2MM memory-mapped path automated through PS HP1.
  - BTT width reduced to 21 bits for 150 MHz timing closure while retaining
    support for up to 2 MiB - 1 byte transfers.
- `xchacha20_poly1305_axil_0`
  - Packaged RTL core.
  - AXI-Lite slave connected to PS GP master.
  - AXI-Stream input/output connected to DMA.
- AXI interconnect or SmartConnect
  - One path for AXI-Lite register access.
  - One path for DMA memory access to PS DDR.

Acceptance criteria met:

- Batch script creates the block design from a clean checkout.
- Bitstream generation completes.
- `.bit`, `.hwh`, and `.xsa` export locations are documented.
- Full-system reports are emitted under `vivado/reports_bd/`.

## Phase 2: Core IP Packaging

The existing top for board integration is `xchacha20_poly1305_axil`.

The package metadata should expose:

- AXI4-Lite slave:
  - `s_axi_aclk`
  - `s_axi_aresetn`
  - `s_axi_aw*`, `s_axi_w*`, `s_axi_b*`, `s_axi_ar*`, `s_axi_r*`
  - 32-bit data, 8-bit local address
- AXI4-Stream slave:
  - 128-bit `s_axis_tdata`
  - 16-bit `s_axis_tkeep`
  - `s_axis_tvalid`, `s_axis_tready`, `s_axis_tlast`
- AXI4-Stream master:
  - 128-bit `m_axis_tdata`
  - 16-bit `m_axis_tkeep`
  - `m_axis_tvalid`, `m_axis_tready`, `m_axis_tlast`

Important integration check:

- Confirm Vivado infers or accepts the AXI4-Stream interfaces with `tkeep`.
- Confirm AXI DMA can generate and consume `tkeep`/`tlast` in the selected mode.
- Confirm the wrapper address range maps cleanly even though the RTL only decodes
  local offsets `0x00..0x5C`.

## Phase 3: Board Driver

The board driver is Python because that was fastest for PYNQ first-light and
measurement. The register layout follows `docs/REGISTER_MAP.md`.

`sw/xchacha_driver.py` should provide:

- `XChaChaRegs`
  - Typed offsets for `CTRL`, `STATUS`, `KEY`, `NONCE`, lengths, and `TAG`.
  - Little-endian word packing helpers.
  - `write_key()`, `write_nonce()`, `write_lengths()`, `write_tag()`,
    `read_tag()`, `start_encrypt()`, `start_decrypt()`, `wait_done()`.
- `XChaChaDma`
  - Buffer allocation for input and output.
  - Input packing as `[AAD bytes][payload bytes]`.
  - Separate handling for encrypt and decrypt.
  - Cache flush/invalidate if required by the PYNQ buffer API.
- `seal()` and `open()`
  - Compare all outputs against `sim/ref_impl.py`-generated vectors during
    bring-up.
  - On decrypt, discard plaintext unless `auth_ok=1`.

`sw/xchacha_bringup.py` should run:

1. Overlay load.
2. IP/address discovery printout.
3. One known-answer encrypt.
4. One known-answer decrypt.
5. One bad-tag decrypt.
6. Optional ILA trigger marker if debug probes are present.

Acceptance criteria met:

- Known-answer encrypt produces matching ciphertext and tag.
- Known-answer decrypt returns matching plaintext and `auth_ok=1`.
- Bad-tag decrypt returns `auth_ok=0`.
- Script prints enough address-map and status information to diagnose first-light
  failures.

## Phase 4: Full-system Timing Script

Add `vivado/timing_bd.tcl` for report regeneration after implementation. It
should operate on the implemented `system_wrapper` design/checkpoint created by
`build_bd.tcl`.

Required outputs:

- `vivado/reports_bd/post_route_timing_summary.rpt`
- `vivado/reports_bd/post_route_worst_setup.rpt`
- `vivado/reports_bd/post_route_utilization.rpt`
- `vivado/reports_bd/post_route_power.rpt`
- `vivado/reports_bd/post_route_drc.rpt`
- `vivado/reports_bd/summary.txt`

`summary.txt` should include:

```text
part=xc7z020clg400-1 top=system_wrapper fclk_mhz=<freq> period_ns=<period> wns_ns=<wns> whs_ns=<whs> timing_met=<yes/no>
```

Acceptance criteria met:

- Reports clearly distinguish full-system timing from current OOC timing.
- A failed 150 MHz route still emits reports for path triage.
- Worst paths are attributable by hierarchy so we can tell whether failures are
  in AEAD, DMA, width conversion, interconnect, or reset/clocking logic.

## Phase 5: Throughput Measurement

`sw/measure_throughput.py` measures both reused-buffer and per-call allocation
profiles after first-light passes.

Payload sweep:

- 16 bytes
- 64 bytes
- 1 KiB
- 16 KiB
- 1 MiB

For each case, record:

- mode: encrypt/decrypt
- AAD bytes
- payload bytes
- fabric clock
- DMA transfer time if separately measurable
- total operation time
- payload MB/s
- correctness result

Output:

- Human-readable console table.
- CSV files under `docs/validation/throughput_results_100mhz.csv` and
  `docs/validation/throughput_results_150mhz.csv`.
- Markdown summary in
  `docs/validation/BOARD_VALIDATION_2026-06-25.md`.

## Completion Summary

1. 100 MHz first-light build closed timing and passed board functional tests.
2. 150 MHz baseline full-system build initially missed timing at `WNS=-0.514 ns`.
3. Vivado-automated HP0/HP1 DMA integration fixed the earlier DMA halt/crash.
4. Reducing DMA BTT width to 21 bits and using `Performance_Explore` closed the
   final 150 MHz overlay at `WNS=+0.107 ns`.
5. Board validation passed encrypt/decrypt/tampered-tag cases.
6. Throughput measurement showed ~0.96 GB/s modeled core throughput but only
   ~75-76 MB/s measured board end-to-end throughput, indicating the current
   limit is in the host/PYNQ/DMA path rather than the crypto datapath.
