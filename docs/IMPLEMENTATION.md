# Implementation results

Out-of-context (OOC) synthesis + implementation of the full design
(`xchacha20_poly1305_axil`, which includes the AEAD core and all primitives),
produced by the scripted flow in [`../vivado/`](../vivado/).

- **Tool:** Vivado 2025.1
- **Target:** Digilent Zybo Z7-20 — Zynq-7020, `xc7z020clg400-1`
- **Constraint:** single `clk_fast` at 150 MHz (6.667 ns), OOC (no I/O buffers),
  asynchronous reset false-pathed (see [Measurement notes](#measurement-notes))
- **Reproduce:** `cd vivado && ./run.sh` (reports land in `vivado/reports/`)

## Headline (high-throughput AEAD)

| Metric | Result |
|---|---|
| **Sustained throughput** | **~976 MB/s** steady-state (≈ 1 GB/s) @ 150 MHz — proven in simulation (`test_throughput`, 16 KB encrypt) |
| Timing @ 150 MHz | **NOT met** — **Fmax ≈ 145–147 MHz** after the bounded RTL closure pass (commit `597d320`; was 141 MHz) |
| Limiting path | route-dominated congestion into the 100-DSP Poly1305 modmul (operand broadcast); a distributed wall, placement-noisy. See [TIMING_CLOSURE.md](TIMING_CLOSURE.md) for options to reach 150 |
| Utilization | ~14–19k LUT · ~26k FF · 100 DSP48E1 (45%) |

The design hits its **~1 GB/s throughput goal** in cycle-efficiency: two parallel
engines — an **independent-lane rᴺ Poly1305** (L=20, ~1 block/cycle) and an
**interleaved/partial-unroll ChaCha20 keystream** (U=8 ring, ~1 block/10 cyc ≈
960 MB/s) — keep the 128-bit datapath fed, vs ~116 MB/s for a single iterative
core. At the closed 141 MHz that is ~918 MB/s on silicon.

> **Note:** the detailed *Critical paths*, *History*, and per-region tables below
> predate the high-throughput rebuild (they describe the ~81 MHz single-engine
> design) and are retained for history. The current limiter is **congestion**
> around the modmul (100 DSPs + 20 lanes + the ring), not a single slow stage;
> closing 150 MHz needs operand-mux pipelining and/or floorplanning. The one-time
> ~340-cycle Poly1305 power-precompute is the only per-message overhead (amortizes
> on large messages; overall on 16 KB ≈ 868 MB/s, → ~976 as length grows).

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
