# Implementation results

Out-of-context (OOC) synthesis + implementation of the full design
(`xchacha20_poly1305_axil`, which includes the AEAD core and all primitives),
produced by the scripted flow in [`../vivado/`](../vivado/).

- **Tool:** Vivado 2025.1
- **Target:** Digilent Zybo Z7-20 — Zynq-7020, `xc7z020clg400-1`
- **Constraint:** single `clk_fast` at 150 MHz (6.667 ns), OOC (no I/O buffers),
  asynchronous reset false-pathed (see [Measurement notes](#measurement-notes))
- **Reproduce:** `cd vivado && ./run.sh` (reports land in `vivado/reports/`)

## Headline

| Metric | Result |
|---|---|
| Timing @ 150 MHz | **NOT met** — setup WNS = **−5.68 ns** |
| Max achievable Fmax | **≈ 81 MHz** (was ~38 MHz before the Poly1305 pipelining) |
| Limiting path | Poly1305 26×29 limb multiply (two cascaded DSP48E1) |
| Total On-Chip Power | ≈ **0.36 W** (0.25 dynamic + 0.11 static; *vectorless estimate*) |

This reflects a **Poly1305 pipelining pass** (see [History](#history)): the
single-cycle modular reduction and the multiply-accumulate were spread across
cycles, lifting Fmax from ~38 MHz to ~81 MHz with all 41 RTL tests still passing.
Closing 150 MHz fully is **not** achievable by Poly1305 work alone — the ChaCha20
core is the next wall at ~90 MHz (see [Critical paths](#critical-paths-the-real-ceiling)).

## Utilization (post-route)

Device totals for `xc7z020`: 53,200 LUT · 106,400 FF · 220 DSP48E1 · 140 BRAM36.

| Resource | Used | Device % |
|---|---:|---:|
| Slice LUTs | 8,445 | 15.9 % |
| Slice registers (FF) | 6,792 | 6.4 % |
| DSP48E1 | 100 | 45.5 % |
| Block RAM | 0 | 0 % |

The Poly1305 pipelining added registers (FF 6,059 → 6,792) and DSPs (84 → 100,
the registered-multiply restructure). All DSPs remain in `poly1305_mac`.

## Critical paths (the real ceiling)

After cleaning the measurement and pipelining Poly1305, the failing setup paths
are layered. The worst path per region (from the routed checkpoint):

| Region | Worst slack @150 MHz | ~Fmax | What it is |
|---|---:|---:|---|
| `poly1305_mac` | −5.68 ns | ~81 MHz | `rl/h → pm_reg`: the 26×29 limb multiply = **2 cascaded DSP48E1 + fabric combine** (12.3 ns), combinational into the product register |
| `chacha20_core` | −4.30 ns | ~90 MHz | `cur → cur`: one **half-round** (two chained 32-bit ARX adds) ≈ 11 ns |
| output stream | −3.76 ns | — | `m_axis_tdata` paths under the nominal 2 ns `set_output_delay` — a constraint/integration artifact, not core logic |

**Honest correction:** an earlier note claimed the ChaCha20 core "meets 150 MHz."
It does not — its half-round ARX path is ~11 ns (~90 MHz). The half-round
registering chosen in `chacha20_core` is *better* than a full quarter-round, but
still short of 150 MHz on this −1 part.

### What it would take to reach 150 MHz

Both of the real limiters need deeper, structural work (beyond the contained,
bit-identical pipelining done this pass):

1. **Poly1305 multiply (→ past ~90 MHz):** the 26-bit limbs force a 26×29
   multiply that needs two DSP48E1 (the device multiplier is 25×18). Either
   narrow the limbs (e.g. ~8 × 17-bit limbs so each product fits one DSP with its
   internal pipeline register) or explicitly pipeline the two-DSP multiply.
2. **ChaCha20 core (→ past ~90 MHz):** register *every* ARX step (quarter of a
   quarter-round) instead of every half quarter-round — roughly doubles the
   round cycle count for a higher Fmax.

Both are redesigns of verified modules and were deliberately left for a separate
decision (this pass was scoped to Poly1305 + measurement cleanup, then reassess).

## Measurement notes

- **Async reset false-pathed.** Every flop uses `negedge rst_n`. In OOC the
  un-synchronized, huge-fanout reset is unbuffered and routed terribly, which
  previously polluted the report with ~2,000 meaningless recovery violations
  (a whole `async_default` path group). The XDC now does
  `set_false_path -from [get_ports s_axi_aresetn]`; on real hardware the PS drives
  a synchronized reset (Processor System Reset block), so this is the correct
  model and the recovery group is gone.
- **Power is vectorless** (Vivado default switching activity, *Medium*
  confidence) — indicative, not measured. A SAIF-driven figure from post-synth
  simulation is a future refinement.
- **OOC**: no physical pins/IOSTANDARDs; the `m_axis`/`s_axis` I/O delays are
  nominal placeholders, so the output-path slack above is not a real logic limit.

## History

| Pass | WNS @150 MHz | Fmax | Change |
|---|---:|---:|---|
| Initial | −19.4 ns | ~38 MHz | first OOC implementation |
| Poly1305 pipelining | −5.68 ns | ~81 MHz | per-limb sequential carry (LOAD/REDUCE) + registered multiply (ABSORB); reset false-pathed; 41/41 tests pass |
