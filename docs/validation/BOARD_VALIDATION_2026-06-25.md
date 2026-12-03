# Zybo Z7-20 Board Validation — 2026-06-25

## Environment

- Board: Digilent Zybo Z7-20, `xc7z020clg400-1`
- Vivado: 2025.1
- OS: PynqLinux 3.0, Linux 5.15.19-xilinx-v2022.1
- PYNQ: 3.0.1
- Fabric clock: 150 MHz
- DMA topology: MM2S through PS HP0; S2MM through PS HP1
- Bitstream SHA-256:
  `687de2a7ecd7f2840c1fa473de10bcfcd8ff3b1266b10a1c4efb576f30c2d3ac`
- HWH SHA-256:
  `b1ece7a32ffd60f8eb22b514cbbeb927ef5d26ada33cce2fa3dc4689b9089836`

## Implementation

- Full `system_wrapper` post-route timing at 150 MHz: met
- Setup WNS: `+0.107 ns`
- Setup TNS: `0 ns`
- Hold WHS: `+0.039 ns`
- Utilization: 22,688 LUT, 31,460 FF, 100 DSP48E1, 4 RAMB36, 2 RAMB18
- Vectorless total on-chip power estimate: 2.047 W

The implementation reports are archived under
`vivado/reports_bd/150MHz/`.

## Functional Validation

The board test passed encrypt, decrypt, and tampered-tag rejection for:

- Empty payload and empty AAD
- 16-byte payload
- 64-byte payload
- 35-byte payload with 10-byte AAD
- 1024-byte payload with 64-byte AAD

Outputs were checked against `sim/ref_impl.py`. No board reset was required
between operations.

## Throughput

The benchmark reads the clock from the deployed HWH. Times include register
programming, host copies, DMA setup and completion, core execution, status
polling, and tag access.

| Buffer policy | Mode | Payload | AAD | Average | Payload throughput |
|---|---|---:|---:|---:|---:|
| Reused | Encrypt | 16 KiB | 0 | 1.941 ms | 8.44 MB/s |
| Reused | Decrypt | 16 KiB | 0 | 1.906 ms | 8.60 MB/s |
| Reused | Encrypt | 1 MiB | 0 | 13.809 ms | 75.93 MB/s |
| Reused | Decrypt | 1 MiB | 0 | 13.964 ms | 75.09 MB/s |
| Per-call allocation | Encrypt | 1 MiB | 0 | 26.670 ms | 39.32 MB/s |
| Per-call allocation | Decrypt | 1 MiB | 0 | 24.703 ms | 42.45 MB/s |

Persistent buffers reduce fixed operation latency from roughly 4.7 ms to
1.9 ms and nearly double measured 1 MiB encrypt throughput. The complete data
is in `throughput_results_150mhz.csv`.

The cycle-model throughput is not a direct hardware measurement. At 150 MHz it
predicts approximately 959 MB/s for a 1 MiB payload, while measured end-to-end
throughput is approximately 76 MB/s. The nearly unchanged 100-to-150 MHz board
result shows that the present limit is outside the crypto datapath.

## Timing-Closure History

The initial full-system 150 MHz implementation did not close:

- WNS: `-0.514 ns`
- TNS: `-21.252 ns`
- Failing endpoints: 249
- Reported Fmax estimate: 139.3 MHz

The worst path was the AXI DMA S2MM byte-count logic. The final build reduced
the DMA BTT width from 26 to 21 bits, which still supports transfers up to
2 MiB minus one byte, and selected Vivado's `Performance_Explore`
implementation strategy. The final route closed at `WNS=+0.107 ns` without
false-path or multicycle exceptions.

The known-good 100 MHz board overlay was retained on the board as
`crypto_100MHz.bit` / `crypto_100MHz.hwh`.
