# Senior RTL Portfolio Review

Review date: June 16, 2026
Scope: current working tree, including the uncommitted timing-closure RTL changes
and refreshed Vivado reports.

## Findings

1. **Public documentation was stale before this pass.** Older docs claimed
   41/41 tests, ~81 MHz, and 150 MHz not met. That was the largest
   portfolio-readiness issue because the current artifacts are stronger than the
   old public claims.
2. **The design is RTL-simulation verified, not board verified.** It is safe to
   claim cocotb RTL verification and OOC Vivado timing closure. It is not safe to
   claim Zybo hardware bring-up, measured board throughput, DMA integration, or
   host-driver validation yet.
3. **Timing evidence is credible for pre-board status.** The current Vivado 2025.1
   OOC reports for `xc7z020clg400-1` meet 150 MHz with `WNS=+0.096 ns` and
   reported Fmax `~152.2 MHz`.
4. **Throughput evidence is simulation-derived.** The 16 KiB top-level encrypt
   test passes against the Python model and reports `overall ~862 MB/s;
   steady-state ~976 MB/s @ 150 MHz`. This is a strong cycle-efficiency result,
   but board/DMA overhead remains unmeasured.
5. **Residual timing margin is real but modest.** `+0.096 ns` is enough for the
   current OOC run. Full block-design integration should be treated as a new
   timing closure point, not assumed identical.

## Verification And Artifacts

- **RTL tests:** full cocotb regression passes, `54/54`.
- **Known-answer vectors:** RFC 8439 primitives and draft-irtf-cfrg-xchacha-03
  §A.3 end-to-end XChaCha20-Poly1305 vector are covered.
- **Crypto behavior:** tests cover encrypt/decrypt round trips, authentication
  failure from tag and ciphertext tampering, AAD-only, empty-AAD, partial final
  blocks, random messages, and backpressure.
- **Interfaces:** AXI-Lite wrapper is functionally tested with register readback,
  encrypt, decrypt, and bad-tag flows. AXI protocol compliance is not formally
  proven.
- **Implementation:** Vivado OOC synth/place/route passes, reports timing met,
  and produces utilization, power, DRC, and worst-path reports.
- **Power:** vectorless estimate only; no SAIF or board measurement.

## Portfolio Verdict

This is portfolio-ready as a serious RTL project if framed accurately:

> Implemented and verified a high-throughput XChaCha20-Poly1305 AEAD accelerator
> in SystemVerilog for Zynq-7020. Built cocotb verification against independent
> Python/RFC reference models, closed Vivado OOC timing at 150 MHz on
> `xc7z020clg400-1`, and demonstrated ~976 MB/s steady-state payload throughput
> in RTL simulation.

Safe resume bullets:

- Designed a SystemVerilog XChaCha20-Poly1305 AEAD accelerator with AXI4-Stream
  data and AXI4-Lite control interfaces.
- Verified 54 cocotb tests covering RFC/XChaCha vectors, encrypt/decrypt,
  authentication failures, AAD/partial-block handling, and backpressure.
- Closed Vivado 2025.1 OOC timing at 150 MHz for the Zybo Z7-20 target
  (`WNS=+0.096 ns`, Fmax `~152.2 MHz`).
- Demonstrated `~976 MB/s` steady-state payload throughput in RTL simulation.

Avoid these claims until hardware work is complete:

- "Runs on Zybo Z7-20."
- "Measured 1 GB/s on hardware."
- "DMA/driver validated."
- "Power measured."
- "Formally verified AXI or constant-time behavior."

## Recommended Next Steps

1. Commit the timing-closure RTL and documentation together so reports and public
   claims match the source.
2. Build the Zybo block design: PS7, AXI DMA, packaged AEAD IP, clocks, resets,
   address map, bitstream, and `.xsa`.
3. Write the minimal host driver/test harness against `REGISTER_MAP.md`.
4. Measure board throughput and power; then update the portfolio claim from
   simulation/OOC to hardware-backed evidence.
5. Optional polish: formal AXI checks, formal `tag_compare` constant-time proof,
   and SAIF-driven power.
