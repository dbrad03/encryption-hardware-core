# Implementation results

Out-of-context (OOC) synthesis + implementation of the full design
(`xchacha20_poly1305_axil`, which includes the AEAD core and all primitives),
produced by the scripted flow in [`../vivado/`](../vivado/).

- **Tool:** Vivado 2025.1
- **Target:** Digilent Zybo Z7-20 — Zynq-7020, `xc7z020clg400-1`
- **Constraint:** single `clk_fast` at 150 MHz (6.667 ns), OOC (no I/O buffers)
- **Reproduce:** `cd vivado && ./run.sh` (reports land in `vivado/reports/`)

## Headline

| Metric | Result |
|---|---|
| Timing @ 150 MHz | **NOT met** — setup WNS = **−19.4 ns** |
| Worst path | 26.0 ns, inside `poly1305_mac` (multi-limb modular reduction) |
| Max achievable Fmax | **≈ 38 MHz** (1000 / 26.0 ns) |
| Total On-Chip Power | ≈ **0.52 W** (0.41 W dynamic + 0.11 W static; *vectorless estimate*) |

The cipher datapath is functionally correct (41/41 RTL tests) and the **ChaCha20
core meets the 150 MHz half-round timing it was designed for** — it does not
appear in the worst paths. The current design is limited entirely by Poly1305
(see [Critical path](#critical-path)). Closing 150 MHz is a pipelining task on
that one block, tracked in [`ROADMAP.md`](ROADMAP.md).

## Utilization (post-route)

Device totals for `xc7z020`: 53,200 LUT · 106,400 FF · 220 DSP48E1 · 140 BRAM36.

| Resource | Used | Device % |
|---|---:|---:|
| Slice LUTs | 8,131 | 15.3 % |
| Slice registers (FF) | 6,059 | 5.7 % |
| DSP48E1 | 84 | 38.2 % |
| Block RAM | 0 | 0 % |

### Per-module breakdown

| Instance | Module | LUTs | FFs | DSPs |
|---|---|---:|---:|---:|
| `u_core` | `xchacha20_poly1305` (AEAD core) | 8,024 | 5,372 | 84 |
| ` u_hchacha` | `hchacha20` (+ ChaCha core) | 2,064 | 778 | 0 |
| ` u_ks` | `chacha20_keystream` (+ ChaCha core) | 3,018 | 1,971 | 0 |
| ` u_poly` | `poly1305_mac` | 2,505 | 1,252 | 84 |
| ` u_tc` | `tag_compare` | 143 | 2 | 0 |
| `(top glue)` | `xchacha20_poly1305_axil` | 108 | 687 | 0 |

Notes:
- Two full ChaCha20 cores are instantiated (one in `hchacha20`, one in
  `chacha20_keystream`); together they account for most of the LUTs.
- All 84 DSP48E1 are in `poly1305_mac` — the schoolbook `h·r` limb multiplies
  *did* map to DSPs, so the timing problem is **not** missing DSPs (see below).
- `xor_stage` is folded into the core glue (combinational, negligible area).

## Critical path

The worst path is entirely within `poly1305_mac`:

```
Source:      u_core/u_poly/last_latch_reg / h-accumulator
Destination: u_core/u_poly/h_reg[4][23]
Data Path Delay: 26.03 ns   (logic 16.5 ns, route 9.5 ns)
Logic Levels:    80   (CARRY4 = 69, + a few LUTs)
```

Sixty-nine cascaded `CARRY4` blocks is a ~276-bit ripple: the Poly1305
accumulator performs its **cross-limb carry-normalize and the `2^130 ≡ 5` fold
in a single clock cycle**. That long carry chain — not the DSP multiply — is the
26 ns path. Icarus simulation never caught it because it does not model gate/route
delay; only synthesis surfaces it.

**Fix (follow-on, not done here):** pipeline the reduction — propagate the limb
carries / `×5` fold across multiple cycles (or use a carry-save accumulator), so
no single cycle contains the full cross-limb ripple. This trades a few cycles of
latency per block for a large Fmax gain and is the next optimization.

## Secondary note — reset recovery path

The second-worst path (−7.2 ns) is a *recovery* check on `s_axi_aresetn` reaching
a ChaCha core's async clear, and is **99 % routing**. This is largely an OOC
artifact: with no clock/reset buffering inserted (no `BUFG`), a high-fanout async
reset routes poorly. In a real Zynq design the PS-driven reset is synchronized and
buffered; this path is expected to improve substantially after the full
block-design integration and is not a design-logic limiter.

## Caveats

- **Power is vectorless** (Vivado default switching activity, *Medium*
  confidence) — indicative, not measured. A SAIF-driven figure from post-synth
  simulation is a future refinement.
- **OOC**: no physical pins/IOSTANDARDs and nominal I/O delays; the meaningful
  number is the worst register-to-register (intra-clock) path, which is the
  Poly1305 path above.
