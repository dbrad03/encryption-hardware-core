# Implementation Results

Out-of-context (OOC) synthesis and implementation of the full
`xchacha20_poly1305_axil` design, produced by the scripted flow in
[`../vivado/`](../vivado/).

- **Tool:** Vivado 2025.1
- **Target:** Digilent Zybo Z7-20, Zynq-7020, `xc7z020clg400-1`
- **Constraint:** single `clk_fast` at 150 MHz (6.667 ns), OOC, no I/O buffers
- **Reproduce:** `cd vivado && ./run.sh`

## Headline

| Metric | Result |
|---|---:|
| Timing @ 150 MHz | **Met** |
| Setup WNS | **+0.096 ns** |
| Reported Fmax | **~152.2 MHz** |
| Steady-state payload throughput @150 MHz | **~976 MB/s** |
| 16 KiB simulated overall throughput @150 MHz | **~862 MB/s** |
| Total on-chip power | **0.684 W** vectorless estimate |

The throughput number comes from `test_throughput` in
`sim/test_xchacha20_poly1305.py`: a 16 KiB encrypt test passes against the Python
reference and reports `overall ~862 MB/s; steady-state ~976 MB/s @ 150 MHz`.
The steady-state number is the best pre-board estimate for the datapath. The
overall number includes one-time message startup, ChaCha ring fill, and Poly1305
precompute overhead.

Do not describe these as board-measured results yet. The current evidence is RTL
simulation plus Vivado OOC place-and-route.

## Utilization

Device totals for `xc7z020`: 53,200 LUT, 106,400 FF, 220 DSP48E1, 140 RAMB36.

| Resource | Used | Device % |
|---|---:|---:|
| Slice LUTs | 19,201 | 36.1% |
| Slice registers | 26,913 | 25.3% |
| DSP48E1 | 100 | 45.5% |
| Block RAM | 0 | 0% |

Hierarchical area is dominated by:

- `poly1305_mac`: 12,558 LUT, 14,499 FF, 100 DSP48E1.
- `poly1305_modmul`: 9,019 LUT, 8,155 FF, 100 DSP48E1.
- `chacha20_keystream_pipe`: 4,408 LUT, 9,275 FF.

## Timing Closure State

The current post-route report meets all user timing constraints:

```text
WNS = +0.096 ns
TNS = 0.000 ns
WHS = +0.037 ns
```

The previous post-route miss was closed with two small RTL/synthesis-structure
changes:

- `poly1305_modmul`: prevent `add_dl` from being inferred as SRLs, giving the
  router more freedom on the Poly1305 addend-alignment path.
- `chacha20_keystream_pipe`: apply `(* max_fanout = 4 *)` to `fb_final`, causing
  Vivado to duplicate the ChaCha final-add fanout instead of routing one
  combinational result to all FIFO entries and `block_out`.

The current worst setup path is route-heavy but positive: Poly1305 lane operand
selection into a DSP input with `+0.096 ns` slack. It is not a failing path and no
longer points at the ChaCha emit boundary.

## Measurement Notes

- **OOC limitation:** no physical pins, board-level clocks, real DMA, or PS
  integration are modeled here. Board bring-up can change achievable timing and
  measured throughput.
- **Reset modeling:** the asynchronous external reset is false-pathed in the OOC
  XDC. In the intended Zynq system, reset should come from a synchronized PS reset
  block.
- **Power:** Vivado vectorless, medium confidence. Treat `0.684 W` as an estimate,
  not a measurement.
- **Throughput:** simulation assumes a full-rate source/sink except where tests
  deliberately apply backpressure. The 16 KiB test is useful evidence for cycle
  efficiency, not a replacement for DMA/driver measurement.

## History

| Pass | WNS @150 MHz | Fmax | Notes |
|---|---:|---:|---|
| Early single-engine design | negative | ~38-81 MHz | Poly1305 carry and multiply paths dominated |
| High-throughput rebuild | negative | ~141-147 MHz | Independent-lane Poly1305 + interleaved ChaCha reached ~1 GB/s cycle efficiency |
| Final small closure pass | **+0.096 ns** | **~152.2 MHz** | SRL disable on `add_dl` and fanout replication on ChaCha `fb_final` |
