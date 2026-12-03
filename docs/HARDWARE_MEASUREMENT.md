# Hardware Measurement Record and Checklist

Use this file as the current measurement summary and as the checklist for future
Zybo Z7-20 measurement updates.

## Artifact Table

Fill this table for each measured build.

| Item | Value |
|---|---|
| Date | 2026-06-25 |
| Board | Zybo Z7-20 |
| Device | `xc7z020clg400-1` |
| Vivado version | 2025.1 |
| Linux/PYNQ image | PynqLinux 3.0, PYNQ 3.0.1 |
| Fabric clock | 150 MHz |
| Bitstream / overlay | `deploy/system_150MHz.bit`, `deploy/system_150MHz.hwh` |
| Host driver commit | Working tree; reusable-buffer driver in `sw/xchacha_driver.py` |
| Test vector source | `sim/ref_impl.py` / known-answer vector / random seed |

## Implementation Reports

Required files to archive from the full block design:

- `post_route_timing_summary.rpt`
- `post_route_worst_setup.rpt`
- `post_route_utilization.rpt`
- `post_route_power.rpt`
- `post_route_drc.rpt`
- `.bit`
- `.hwh` or `.xsa`, depending on host flow

Record these headline values:

| Metric | Value |
|---|---:|
| Target period | 6.667 ns |
| Setup WNS | +0.107 ns |
| Setup TNS | 0 ns |
| Hold WHS | +0.039 ns |
| LUT | 22,688 |
| FF | 31,460 |
| DSP | 100 |
| BRAM | 4 RAMB36 + 2 RAMB18 |
| Vivado estimated power | 2.047 W vectorless |

## Functional Tests

Run these before collecting throughput:

| Test | Expected |
|---|---|
| Encrypt known-answer vector | Ciphertext and tag match Python reference |
| Decrypt known-answer vector | Plaintext matches and `auth_ok=1` |
| Decrypt bad tag | `auth_ok=0`; plaintext buffer is discarded |
| Empty AAD | Correct tag and payload |
| Empty payload | Correct tag and no output bytes |
| Partial final beat | Correct `tkeep`, ciphertext/plaintext, and tag |
| Back-to-back operations | No reset required between operations |

## Throughput Measurement

Measure both DMA-only and full operation time if the host flow can separate them.
The full operation time should include register programming, DMA setup/start,
hardware execution, DMA completion, status polling, and tag readback.

| Mode | AAD bytes | Payload bytes | Clock | Time | Payload MB/s | Result |
|---|---:|---:|---:|---:|---:|---|
| Encrypt | 0 | 16 | 150 MHz | 1.854 ms | 0.009 | Pass |
| Encrypt | 0 | 64 | 150 MHz | 1.837 ms | 0.035 | Pass |
| Encrypt | 0 | 1024 | 150 MHz | 1.825 ms | 0.561 | Pass |
| Encrypt | 0 | 16384 | 150 MHz | 1.941 ms | 8.44 | Pass |
| Encrypt | 0 | 1048576 | 150 MHz | 13.809 ms | 75.93 | Pass |
| Decrypt | 0 | 16384 | 150 MHz | 1.906 ms | 8.60 | Pass |
| Decrypt | 64 | 16384 | 150 MHz | 1.903 ms | 8.61 | Pass |

Throughput formula:

```text
payload_MBps = payload_bytes / elapsed_seconds / 1_000_000
```

For comparison, the RTL simulation / cycle-model result is about `976 MB/s`
steady-state payload throughput and about `862 MB/s` overall on the 16 KiB
encrypt test at 150 MHz. That is the core/datapath result, not a board
measurement. The board result includes DMA and host overhead and currently
measures about 75-76 MB/s for 1 MiB payloads with reused buffers.

## Power Measurement

Separate the evidence types:

- Vivado vectorless power: useful estimate, not board-measured power.
- SAIF-driven Vivado power: better switching estimate, still not rail-measured.
- Board current measurement: strongest evidence; record rail, instrument,
  sample interval, idle current, active current, and workload.

For any measured board power number, capture:

| Condition | Current | Voltage | Power |
|---|---:|---:|---:|
| Linux idle, PL unloaded | TBD | TBD | TBD |
| Bitstream loaded, idle | TBD | TBD | TBD |
| Encrypt 1 MiB loop | TBD | TBD | TBD |
| Decrypt 1 MiB loop | TBD | TBD | TBD |

## Documentation Update Rules

- Quote OOC timing as OOC timing only.
- Quote full-system timing only when it comes from the routed block design.
- Quote throughput only with payload size, clock frequency, and measurement
  scope.
- Quote power only with evidence type: vectorless, SAIF-driven, or measured.
- Keep failed bring-up issues in the notes if they affected the final procedure;
  those details make the board evidence more credible and repeatable.
