# Timing Closure Record

This document records how the current Zybo Z7-20 OOC build reached the 150 MHz
target. It replaces the older option list that existed while the design was still
missing timing.

## Final Result

Current Vivado 2025.1 post-route summary for `xc7z020clg400-1`:

```text
period_ns=6.667
wns_ns=0.096
fmax_mhz=152.2
timing_met=yes
```

The design is timing-closed for the 150 MHz OOC target. The safe claim is:

> RTL simulation passes, and Vivado OOC place-and-route meets 150 MHz for the
> Zybo Z7-20 target part.

Do not claim board-validated frequency until the PS/DMA block design and bitstream
are tested on hardware.

## What Closed Timing

The final closure pass was intentionally small and avoided datapath redesign:

1. **Poly1305 addend delay line**
   - Change: `(* shreg_extract = "no" *)` on `poly1305_modmul.add_dl`.
   - Reason: the previous worst path terminated at an inferred SRL for `add_dl`.
     Mapping the delay line to regular registers gave placement more freedom.
   - Result: the original Poly1305 `add_dl` path moved out of the failing set.

2. **ChaCha final-add fanout**
   - Change: `(* max_fanout = 4 *)` on `chacha20_keystream_pipe.fb_final`.
   - Reason: after the Poly1305 fix, the remaining miss was the known
     `st_r[7] -> final_add -> fifo/block_out` fanout path. The final-add result
     drove all FIFO entries plus `block_out`.
   - Result: Vivado replicated/reshaped the final-add fanout and final route met
     timing with `+0.096 ns` WNS.

No latency, interface, register-map, or functional behavior was changed.

## What Did Not Become The Final Fix

- **DSP-only Pblock floorplanning:** investigated and not kept. It was too coarse
  for the actual route behavior and was not the clean final path.
- **Large ChaCha emit-register/skid redesign:** considered as a robust fallback
  because it would explicitly break the final-add-to-FIFO path. It was not needed
  once the fanout hint closed timing.
- **Major Poly1305 modmul rewrite:** not needed for 150 MHz. The current 100-DSP
  structure remains inferred and portable within the existing Vivado flow.

## Current Residual Risk

The final margin is useful but not huge: `+0.096 ns`. This is enough for the
current OOC run, but timing can move with seed, constraints, or full-system
integration. If the board-level design misses timing later, use this order:

1. Preserve the two small RTL attributes above.
2. Re-run full implementation in the block design with real PS/DMA placement.
3. If the ChaCha emit path reappears, add an explicit one-entry registered emit
   stage for `fb_final`/`block_valid`.
4. If Poly1305 operand-to-DSP routing reappears, consider localized register
   replication or a narrow Pblock around `u_poly/u_modmul`, but only with fresh
   post-route evidence.

## Verification Required After Timing Changes

Any future RTL timing change must pass:

```bash
PATH=$PWD/.venv/bin:$PATH ./scripts/run_tests.sh
cd vivado && ./run.sh
```

Expected current results:

- Cocotb regression: `54/54` passing.
- Vivado summary: `timing_met=yes`, `wns_ns=0.096`, `fmax_mhz=152.2`.
