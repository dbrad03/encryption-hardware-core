# Timing closure: reaching 150 MHz — options (no decision yet)

## Where we are

After the bounded RTL closure pass (commit `597d320`) the integrated AEAD closes
**~145–147 MHz** (OOC, placement-noisy), ≈ **950 MB/s** — the ~1 GB/s throughput
goal is met. All identifiable *logic* limiters were fixed:

- operand mux no longer gated by `s_axis_tvalid` (was the worst path),
- RECOMB/POW operands pre-selected (20-way mux off the modmul-input path),
- lane-accumulator clear spread one lane/cycle (was an input-driven 2600-FF net),
- keystream control counters use equality compares (killed an 8×CARRY4 chain).

**The residual limiter is route-dominated congestion into the Poly1305 modmul.**
The modmul is a 10×10 schoolbook array of 13×13 sub-products = **100 single-DSP
multiplies**; each of the ~20 operand sub-limbs fabric-broadcasts to ~10 spread
DSPs. There is no longer a single fixable path — it is a distributed wall of
modmul-feeding paths at ≈ −0.1…−0.24 ns that shuffles with placement. Closing the
last ~3% to 150 MHz means attacking that broadcast (or the OOC pessimism).

This document records the candidate approaches and their trade-offs. **No option is
chosen here.**

## Options

### 1. DSP Pblock floorplan (compact the 100 DSPs)
- **Mechanism:** an XDC `create_pblock` + `resize_pblock` constraining the modmul's
  100 DSP48E1s (and ideally their operand registers) into a tight, contiguous
  region so operand nets route short.
- **Effort:** low (~30 min of constraints, re-synth). **No RTL change, no
  re-verification.**
- **Risk:** low. Vivado/device-specific (won't port unchanged to other parts), and
  can backfire if the region is too tight (placement pressure).
- **Expected gain:** unknown until tried, but it **directly tests the congestion
  hypothesis** — if compacting reaches 150, we confirm it was routing and we're done
  cheaply; if it barely moves, the broadcast is intrinsic and the heavier rewrites
  won't help much either.

### 2. DSP48E1 cascade rewrite (ACIN/BCIN)
- **Mechanism:** rewrite the modmul from *inferred* multipliers to **explicitly
  instantiated `DSP48E1` primitives** in a generate loop, wiring `ACIN/ACOUT` (or
  `BCIN/BCOUT`) so a shared operand flows DSP-to-DSP down a column via dedicated
  cascade wires instead of a fabric broadcast, plus relative placement (RLOC) to
  force column adjacency.
- **Effort:** high (100-primitive rewrite + placement).
- **Risk:** high — re-prove bit-exact (the 4 modmul tests + edges); DSP48E1 is
  7-series-only (less portable); cascade *inference* is unreliable so instantiation
  is mandatory.
- **Expected gain:** modest/uncertain — a cascade is a 1-D chain, so it removes
  **only one** operand's broadcast; the orthogonal operand (`b` if you cascade `a`)
  still distributes. Roughly *halves* the broadcast → maybe +3–5 MHz.

### 3. Explicit operand-register replication + placement
- **Mechanism:** in RTL, duplicate the operand feed registers per DSP cluster (e.g.
  one `al0`/`bl0` copy per column band) and let each copy drive only its nearby
  DSPs — a *controlled* version of `max_fanout`. The naive `(* max_fanout = 8 *)`
  attempt **failed** (−3.7 ns) because it broke the DSP `AREG/BREG` input-register
  packing; this must keep the per-DSP input registers absorbed and replicate the
  *fabric staging* register feeding them, with LOC/region hints.
- **Effort:** medium (RTL replication + placement hints; iterate on the split).
- **Risk:** medium — easy to re-break AREG packing (as `max_fanout` did); needs
  careful synth-attribute/structure work; re-verify (math unchanged).
- **Expected gain:** uncertain — same fundamental limit as cascade (the operand must
  still reach all its DSPs), but gives the router freedom to place copies near
  clusters. Could match the Pblock without device-specific constraints.

### 4. Fewer multiplies (Karatsuba or wider-limb + PCIN accumulation)
- **Mechanism:** cut the 100-DSP count so there is simply less to broadcast.
  (a) **Karatsuba** on the limb products trades multiplies for fabric adds (fewer
  DSPs, more adders — risks new fabric carry paths, the thing we've been avoiding).
  (b) **Wider limbs + PCIN**: use ≤25×18-bit limbs and the DSP `PCIN/PCOUT` cascade
  to accumulate partial products *inside* the DSP column (the standard Xilinx
  wide-multiplier pattern) — fewer DSPs, cascade-based routing. **But** the limb
  width is coupled to the mod-reduction: 13-bit×10 was chosen because 10·13 = 130
  exactly, keeping the `2^130 ≡ 5` fold a clean ×5; other widths make the fold
  messy. So this is a modmul **and** wrapper redesign.
- **Effort:** high. **Risk:** high (re-derive + re-verify the reduction). **Gain:**
  potentially the largest (attacks DSP count and routing together) but the most work.

### 5. In-system input registering / accept the OOC pessimism
- **Mechanism:** ~40% of the worst paths in earlier builds were OOC artifacts —
  input ports with the generic 2 ns `set_input_delay` routing into combinational
  logic. In a real system `s_axis_*`/control come from registered AXI/PS logic, so
  those paths are shorter than OOC assumes. Either register the AXI inputs at the
  AEAD boundary (real RTL, +1 cycle latency) or constrain the inputs realistically.
- **Effort:** low–medium. **Risk:** low. **Gain:** removes the input-artifact tier;
  reframes the *reported* OOC number toward the true internal Fmax. Does **not**
  touch the modmul broadcast (the current dominant limiter), so on its own it is
  partial.

## Comparison

| Option | Effort | Risk | RTL change | Re-verify | Expected gain |
|---|---|---|---|---|---|
| 1. DSP Pblock | low | low | none | no | unknown — *tests the hypothesis* |
| 2. DSP cascade | high | high | major | yes | modest (~half the broadcast) |
| 3. Operand replication | medium | medium | moderate | yes | uncertain |
| 4. Fewer multiplies | high | high | major (+wrapper) | yes | potentially largest |
| 5. Input registering | low–med | low | minor | partial | reframes OOC, partial |

## Notes for whoever picks this up

- The throughput goal is **already met**; this is a clock-rate polish, not a
  functional gap. At ~146 MHz the design is ~950 MB/s.
- Options 1 and 3 are non-destructive experiments that *inform* whether 2 or 4 are
  worth it — cheap evidence before expensive rewrites.
- Any modmul change must stay bit-exact against `sim/test_poly1305_modmul.py`
  (stream/gaps/edge incl. double-overflow and the `add_in` addend path) and pass the
  full 54-test regression.
