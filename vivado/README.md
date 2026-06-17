# Vivado — scripted OOC build

Reproducible, project-less **out-of-context (OOC)** synthesis + implementation of
the XChaCha20-Poly1305 AEAD. Produces real area, timing, and (estimated) power
numbers for the target device without any GUI or checked-in project.

**Target:** Digilent Zybo Z7-20 — Zynq-7020, `xc7z020clg400-1`.
**Tool:** Vivado 2025.1.
**Top:** `xchacha20_poly1305_axil` (pulls in the whole hierarchy: AEAD core + all
primitives).

## Run it

```bash
cd vivado
./run.sh                          # default part: xc7z020clg400-1 (Zybo Z7-20)
XPART=xc7z010clg400-1 ./run.sh    # override the target part
```

`run.sh` just invokes `vivado -mode batch -source build.tcl`. The flow reads
`hdl/*.sv` and `xdc/xchacha20_poly1305.xdc`, synthesizes OOC (no I/O buffers),
runs `opt → place → phys_opt → route`, and writes the reports below. The headline
setup WNS / Fmax is also printed to stdout at the end.

Current checked-in result for `xc7z020clg400-1`:

```text
WNS = +0.096 ns
Fmax ~= 152.2 MHz
timing_met = yes
```

## Outputs

`vivado/reports/` (committed as portfolio artifacts):

| Report | Contents |
|---|---|
| `post_route_utilization.rpt` | LUT / FF / DSP / BRAM usage, hierarchical (per-module) |
| `post_route_timing.rpt`      | Setup/hold timing summary; worst paths; WNS |
| `post_route_power.rpt`       | Power estimate (see caveat) |
| `post_route_drc.rpt`         | Design-rule checks |
| `post_synth_*.rpt`           | Same, post-synthesis (pre-place/route) |
| `summary.txt`                | Machine-readable part/top/period/WNS/Fmax/timing-met line |

Not committed (gitignored): `vivado.log`, `vivado.jou`, `*.dcp` checkpoints,
`.Xil/`.

## Caveats

- **Power is vectorless** — Vivado estimates switching activity with default
  toggle rates, so the figure is indicative, not measured. A SAIF-driven number
  (from post-synth simulation) is a future refinement.
- **OOC** means no physical pins / IOSTANDARDs and no real interface delays; the
  meaningful result is the worst register-to-register path (intra-clock). The
  `xdc` I/O delays are nominal placeholders. Pin/board constraints belong to the
  later block-design bring-up.

## Next step (not in this flow)

Full Zybo Z7-20 bring-up: install the Digilent board files, package the core as an
AXI IP, build a PS7 + AXI-DMA block design, generate a bitstream + `.xsa`, and
validate on hardware. See [`../docs/ROADMAP.md`](../docs/ROADMAP.md).
