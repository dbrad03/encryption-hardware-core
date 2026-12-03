# Zybo Z7-20 Board Bring-up Runbook

This is the reproducible bring-up path for the board-demonstrated Zybo Z7-20
overlay. The initial bring-up is complete; this file now documents how to
rebuild, redeploy, and revalidate it.

## Current Board Status

- RTL and cocotb regression are complete for the AEAD datapath and AXI-Lite
  wrapper: `54/54` tests passing.
- Vivado OOC implementation targets `xc7z020clg400-1` and meets 150 MHz with
  `WNS=+0.096 ns`.
- The full PS7 + AXI DMA + AEAD block design meets 150 MHz with `WNS=+0.107 ns`.
- The deployed 150 MHz overlay passes encrypt, decrypt, AAD/partial-block,
  empty-input, and tampered-tag tests on Zybo Z7-20.
- Board-measured end-to-end throughput with reused PYNQ DMA buffers is about
  75-76 MB/s for 1 MiB payloads.

The detailed validation record is
[`validation/BOARD_VALIDATION_2026-06-25.md`](validation/BOARD_VALIDATION_2026-06-25.md).

## Hardware / Software Setup

- Zybo Z7-20 (`xc7z020clg400-1`)
- MicroSD with a Zybo-compatible Linux/PYNQ image
- Data-capable micro-USB cable for UART/JTAG
- Ethernet connection to the host laptop
- Vivado 2025.1 on the development machine
- Digilent board files installed in Vivado

Science Eye bring-up lessons that apply here:

- Use a data micro-USB cable. A charge-only cable can power the board without
  exposing the FTDI UART/JTAG devices.
- On typical Zybo setups, `ttyUSB1` is the serial console and `ttyUSB0` is JTAG.
- Use the board power switch for clean power cycles.
- If using PYNQ, run board-side scripts with the PYNQ virtualenv interpreter and
  root login environment when required by XRT/PYNQ.

## Vivado Block Design

The hardware system is intentionally small:

1. Processing System 7 with board preset.
2. One fabric clock for the AEAD/DMA path. The final validated build uses
   150 MHz; 100 MHz remains useful as a conservative debug build.
3. Processor System Reset driven by the PS FCLK reset.
4. AXI Interconnect or SmartConnect for GP master access to AXI-Lite slaves.
5. AXI DMA:
   - MM2S stream into `xchacha20_poly1305_axil.s_axis_*`.
   - S2MM stream from `xchacha20_poly1305_axil.m_axis_*`.
   - Data width configured for 128-bit streams.
   - DMA MM2S memory-mapped path automated to PS HP0.
   - DMA S2MM memory-mapped path automated to PS HP1.
   - BTT width set to 21 bits, supporting up to 2 MiB - 1 byte transfers.
6. Packaged `xchacha20_poly1305_axil` IP.
7. Optional ILA on first bring-up:
   - `core_start`, `core_busy`, `core_done`
   - `s_axis_tvalid/tready/tlast/tkeep`
   - `m_axis_tvalid/tready/tlast/tkeep`
   - AXI DMA completion/error signals

This design has no required PL I/O pins. The only physical constraints should be
the board/PS infrastructure and generated clock/reset constraints from the block
design.

## Build and First-light Sequence

1. Regenerate RTL regression:

   ```bash
   ./scripts/run_tests.sh
   ```

2. Re-run OOC timing before packaging the IP:

   ```bash
   cd vivado
   ./run.sh
   ```

3. Build the PS7 + AXI DMA + AEAD block design:

   ```bash
   cd vivado
   FCLK_MHZ=150 ./run_bd.sh
   ```

   The current 150 MHz build emits `deploy/system_150MHz.bit`,
   `deploy/system_150MHz.hwh`, `vivado/system_wrapper_150MHz.xsa`, and report
   files under `vivado/reports_bd/150MHz/`.

4. If first-light debugging is needed, build the conservative 100 MHz overlay:

   ```bash
   cd vivado
   FCLK_MHZ=100 ./run_bd.sh
   ```

5. Copy the selected `.bit`, `.hwh`, and software files to the board as
   `crypto.bit`, `crypto.hwh`, and the Python scripts under
   `/home/xilinx/xchacha_accel/`.
6. Boot the Zybo Linux/PYNQ image and confirm board access:

   ```bash
   dmesg | grep -i ttyUSB
   screen /dev/ttyUSB1 115200
   ```

7. Load the bitstream and verify that the expected IP blocks and address map are
   visible.
8. Run one known-answer encryption:
   - Program `KEY`, `NONCE`, `AAD_LEN`, and `MSG_LEN`.
   - DMA `[AAD][plaintext]` into MM2S.
   - Start encrypt mode with `CTRL=0x1`.
   - Wait for DMA completion and `STATUS.done`.
   - Compare ciphertext and `TAG0..3` against the Python reference.
9. Run one known-answer decrypt:
    - Program the same key/nonce/lengths and received tag.
    - DMA `[AAD][ciphertext]` into MM2S.
    - Start decrypt mode with `CTRL=0x3`.
    - Wait for completion.
    - Require `STATUS.auth_ok=1` before trusting plaintext.
10. Run a negative decrypt test with a one-bit tag error and confirm
    `auth_ok=0`.

The current bring-up script automates those functional cases:

```bash
cd /home/xilinx/xchacha_accel
/usr/local/share/pynq-venv/bin/python3 xchacha_bringup.py
```

## Timing Targets To Capture

Capture both implementation and board-visible timing evidence:

- Full block-design post-route timing summary at 100 MHz first-light frequency.
- Full block-design post-route timing summary at the intended 150 MHz target.
- Worst setup, hold, pulse-width, DRC, utilization, and power reports.
- Compare full-system WNS against the current OOC WNS. If the full system misses
  150 MHz, inspect whether the failing paths are inside the AEAD core, DMA/width
  converters, clock/reset infrastructure, or AXI interconnect.

Do not mix OOC timing and full-system timing. Quote `+0.096 ns` for the OOC
AEAD wrapper and `+0.107 ns` for the routed `system_wrapper` overlay.

## Hardware Measurement Targets

For report/documentation updates, collect:

- Payload size, AAD size, mode, and test vector source.
- Fabric clock frequency.
- DMA transfer time and total operation time.
- Effective payload throughput in MB/s.
- Encrypt tag correctness.
- Decrypt `auth_ok` and plaintext correctness.
- Board power method. If using Vivado vectorless power, label it as an estimate;
  if measuring the board rail, record the instrument and measurement point.

Suggested payload sweep:

| Payload | Purpose |
|---:|---|
| 0 B | Empty-message control path |
| 16 B | One beat |
| 64 B | One ChaCha block |
| 1 KiB | Short packet |
| 16 KiB | Match current simulation throughput test |
| 1 MiB | DMA steady-state measurement |

## Claim Boundary

Use these exact scopes:

> RTL simulation passes, and Vivado OOC place-and-route meets 150 MHz for the
> AEAD core on the Zybo Z7-20 target part.

> The routed PS7 + AXI DMA + AEAD block design meets 150 MHz post-route on Zybo
> Z7-20 with `WNS=+0.107 ns`.

> The 150 MHz overlay loads and passes encrypt/decrypt/tampered-tag functional
> tests on a Zybo Z7-20.

> The RTL datapath model is about 0.96-0.98 GB/s at 150 MHz, but measured
> end-to-end board throughput through Python/PYNQ/DMA is about 75-76 MB/s for
> 1 MiB payloads.
