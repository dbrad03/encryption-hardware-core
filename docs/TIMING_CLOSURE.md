# Timing Closure Record

This document records how both timed implementations reached the 150 MHz target:

- OOC AEAD core/wrapper: `xchacha20_poly1305_axil`
- Full board overlay: `system_wrapper` with PS7, AXI DMA, interconnect, and AEAD

## Final Result

Current Vivado 2025.1 post-route summaries for `xc7z020clg400-1`:

```text
OOC AEAD:
part=xc7z020clg400-1 top=xchacha20_poly1305_axil period_ns=6.667 wns_ns=0.096 fmax_mhz=152.2 timing_met=yes

Full PS7/DMA system:
part=xc7z020clg400-1 top=system_wrapper period_ns=6.666666666666667 wns_ns=0.107 fmax_mhz=152.4 timing_met=yes
```

The safe timing claim is:

> RTL simulation passes, Vivado OOC place-and-route meets 150 MHz for the AEAD
> core, and the routed PS7 + AXI DMA board overlay also meets 150 MHz on the
> Zybo Z7-20 target part.

Board validation for the 150 MHz overlay is recorded in
[`validation/BOARD_VALIDATION_2026-06-25.md`](validation/BOARD_VALIDATION_2026-06-25.md).

## What Closed OOC Timing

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

## What Closed Full-System Timing

The initial automated PS7 + AXI DMA block design was functionally correct but
missed 150 MHz:

```text
part=xc7z020clg400-1 top=system_wrapper period_ns=6.666666666666667 wns_ns=-0.514 fmax_mhz=139.3 timing_met=no
```

The worst setup paths were in the AXI DMA S2MM byte-count logic, not in the AEAD
datapath. The final full-system route closed after two implementation-scope
changes:

1. **Reduce AXI DMA BTT width from 26 to 21 bits.**
   - Reason: the project benchmarks use up to 1 MiB payloads; 21 bits still
     supports transfers up to 2 MiB - 1 byte.
   - Effect: removes unnecessary carry/compare width from DMA transfer-length
     logic.

2. **Use Vivado `Performance_Explore` for implementation.**
   - Reason: the remaining margin was routing-sensitive in a full Zynq design.
   - Effect: final route closed setup and hold at 150 MHz.

No timing exceptions were added to hide the miss.

## What Did Not Become The Final Fix

- **DSP-only Pblock floorplanning:** investigated and not kept. It was too coarse
  for the actual route behavior and was not the clean final path.
- **Large ChaCha emit-register/skid redesign:** considered as a robust fallback
  because it would explicitly break the final-add-to-FIFO path. It was not needed
  once the fanout hint closed timing.
- **Major Poly1305 modmul rewrite:** not needed for 150 MHz. The current 100-DSP
  structure remains inferred and portable within the existing Vivado flow.

## Current Residual Risk

The final margins are useful but not huge: `+0.096 ns` OOC and `+0.107 ns`
full-system. These are enough for the current runs, but timing can move with
seed, constraints, Vivado version, or block-design changes. If a future
full-system design misses timing, use this order:

1. Preserve the two small RTL attributes above.
2. Preserve the 21-bit DMA BTT width unless larger DMA transactions are required.
3. Re-run full implementation in the block design with real PS/DMA placement.
4. If the ChaCha emit path reappears, add an explicit one-entry registered emit
   stage for `fb_final`/`block_valid`.
5. If Poly1305 operand-to-DSP routing reappears, consider localized register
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
- Full-system 150 MHz summary: `timing_met=yes`, `wns_ns=0.107`,
  `fmax_mhz=152.4`.
