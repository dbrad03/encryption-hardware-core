#!/usr/bin/env python3
# measure_throughput.py
# Zybo Z7-20 Throughput and Driver/Bus Overhead Measurement Script
#
# Runs a sweep of payload and AAD sizes, performs encrypt and decrypt runs
# on the hardware, and measures real execution time compared against the
# theoretical cycle-accurate hardware limit to calculate driver and bus overhead.
#
# Usage:
#   sudo python3 sw/measure_throughput.py

import os
import sys
import time
import csv
import math
import secrets
import argparse
import xml.etree.ElementTree as ET

try:
    from pynq import Overlay
except ImportError:
    Overlay = None

try:
    from xchacha_driver import XChaChaDriver
except ImportError:
    from .xchacha_driver import XChaChaDriver

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def default_bitstream_path():
    board_path = os.path.join(SCRIPT_DIR, "crypto.bit")
    if os.path.exists(board_path):
        return board_path
    return os.path.abspath(os.path.join(SCRIPT_DIR, "../deploy/system.bit"))


def detect_clock_hz(bitstream_path):
    """Read FCLK0 frequency from the HWH paired with the bitstream."""
    hwh_path = os.path.splitext(bitstream_path)[0] + ".hwh"
    if not os.path.exists(hwh_path):
        raise FileNotFoundError(f"Matching HWH not found: {hwh_path}")

    root = ET.parse(hwh_path).getroot()
    for port in root.iter("PORT"):
        if port.get("NAME") == "FCLK_CLK0" and port.get("CLKFREQUENCY"):
            return int(port.get("CLKFREQUENCY"))

    raise RuntimeError(f"FCLK_CLK0 frequency not found in {hwh_path}")

def calculate_hw_cycles(aad_len, msg_len):
    """
    Calculate the exact theoretical hardware clock cycles for the AEAD core.
    Formula based on docs/ARCHITECTURE.md:
      1. HChaCha20 subkey derivation: 82 cycles
      2. Poly1305 key generation (keystream block 0): 82 cycles
      3. Poly1305 lane powers precompute: 20 cycles
      4. AAD stream feeding: ceil(aad_len/16) * 1 cycle
      5. Payload stream feeding (keystream pipe): ceil(msg_len/64) * 10 cycles
      6. AAD/payload length block feeding: 1 cycle
      7. Tag comparison/latch and FSM finish: 5 cycles
      
      Total Cycles = 190 + ceil(aad_len/16) + ceil(msg_len/64) * 10
    """
    c_hchacha = 82
    c_polykey = 82
    c_polypre = 20
    c_aad = math.ceil(aad_len / 16.0)
    c_payload = math.ceil(msg_len / 64.0) * 10
    c_len = 1
    c_finish = 5
    
    return c_hchacha + c_polykey + c_polypre + c_aad + c_payload + c_len + c_finish

def benchmark_driver(driver, profile, scenarios, clock_hz):
    results = []

    for msg_len, aad_len, iterations in scenarios:
        key = secrets.token_bytes(32)
        nonce = secrets.token_bytes(24)
        plaintext = secrets.token_bytes(msg_len)
        aad = secrets.token_bytes(aad_len)

        hw_cycles = calculate_hw_cycles(aad_len, msg_len)
        hw_time = hw_cycles / clock_hz
        hw_mbps = msg_len / hw_time / 1_000_000 if msg_len else 0.0

        driver.seal(key, nonce, plaintext, aad)
        t_start = time.perf_counter()
        for _ in range(iterations):
            ct, tag = driver.seal(key, nonce, plaintext, aad)
        avg_enc_time = (time.perf_counter() - t_start) / iterations

        driver.open(key, nonce, ct, tag, aad)
        t_start = time.perf_counter()
        for _ in range(iterations):
            driver.open(key, nonce, ct, tag, aad)
        avg_dec_time = (time.perf_counter() - t_start) / iterations

        for mode, avg_time in (
            ("Encrypt", avg_enc_time),
            ("Decrypt", avg_dec_time),
        ):
            measured_mbps = msg_len / avg_time / 1_000_000 if msg_len else 0.0
            overhead = (
                (avg_time - hw_time) / avg_time * 100 if avg_time else 0.0
            )
            print(
                f"{profile:<9} | {mode:<8} | {msg_len:<9} | {aad_len:<5} | "
                f"{avg_time * 1000:<8.3f}ms | {measured_mbps:<9.2f} | "
                f"{hw_cycles:<9} | {hw_mbps:<8.2f} | {overhead:<14.1f}%"
            )
            results.append(
                {
                    "Profile": profile,
                    "Mode": mode,
                    "Clock_Hz": clock_hz,
                    "Payload_Bytes": msg_len,
                    "AAD_Bytes": aad_len,
                    "Iterations": iterations,
                    "Avg_Time_Sec": avg_time,
                    "Measured_MBps": measured_mbps,
                    "HW_Cycles": hw_cycles,
                    "Modeled_HW_MBps": hw_mbps,
                    "Overhead_Percent": overhead,
                }
            )

    return results


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bitstream", default=default_bitstream_path())
    parser.add_argument("--clock-mhz", type=float)
    parser.add_argument(
        "--csv",
        default=os.path.join(SCRIPT_DIR, "results", "throughput_results.csv"),
    )
    parser.add_argument(
        "--skip-allocation-baseline",
        action="store_true",
        help="Only benchmark the persistent-buffer driver",
    )
    return parser.parse_args()


def run_benchmarks():
    args = parse_args()
    if Overlay is None:
        print("This script must run on the Zybo Z7-20 board with a PYNQ image.")
        sys.exit(1)
    bitstream_path = os.path.abspath(args.bitstream)
    csv_output_path = os.path.abspath(args.csv)

    print(f"[*] Loading overlay: {bitstream_path}")
    if not os.path.exists(bitstream_path):
        print(f"[!] Error: Bitstream not found at {bitstream_path}.")
        sys.exit(1)

    clock_hz = (
        int(args.clock_mhz * 1_000_000)
        if args.clock_mhz is not None
        else detect_clock_hz(bitstream_path)
    )
    ol = Overlay(bitstream_path)
    print("[*] Driver and DMA initialized.")
    print(f"[*] Fabric clock: {clock_hz / 1_000_000:.3f} MHz")

    # Sweep scenarios: (payload_len, aad_len, iterations)
    scenarios = [
        # (msg_len, aad_len, iterations)
        (16, 0, 100),        # 1 beat
        (64, 0, 100),        # 1 ChaCha block
        (1024, 0, 50),       # 1 KiB
        (16384, 0, 20),      # 16 KiB (matches sim benchmark)
        (1048576, 0, 5),     # 1 MiB (steady-state test)
        (16384, 64, 20),     # 16 KiB with 64 B AAD
    ]

    print("\n=========================================================================================")
    print(
        " Running Encrypt & Decrypt Throughput Sweeps "
        f"(Fabric Clock = {clock_hz / 1_000_000:.3f} MHz)"
    )
    print("=========================================================================================")
    print(
        f"{'Profile':<9} | {'Mode':<8} | {'Payload':<9} | {'AAD':<5} | "
        f"{'Avg Time':<10} | {'Meas. MB/s':<11} | {'HW Cycles':<9} | "
        f"{'Model MB/s':<10} | {'Host Overhead':<16}"
    )
    print("-" * 111)

    results = []
    reused_driver = XChaChaDriver(
        ol, base_addr=0x40000000, max_payload=1 << 20, max_aad=4096
    )
    try:
        results.extend(
            benchmark_driver(
                reused_driver, "Reused", scenarios, clock_hz
            )
        )
    finally:
        reused_driver.close()

    if not args.skip_allocation_baseline:
        baseline_driver = XChaChaDriver(
            ol,
            base_addr=0x40000000,
            max_payload=1 << 20,
            max_aad=4096,
            reuse_buffers=False,
        )
        try:
            results.extend(
                benchmark_driver(
                    baseline_driver, "Per-call", scenarios, clock_hz
                )
            )
        finally:
            baseline_driver.close()

    print("=========================================================================================\n")

    os.makedirs(os.path.dirname(csv_output_path), exist_ok=True)
    with open(csv_output_path, mode="w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(results[0].keys()))
        writer.writeheader()
        writer.writerows(results)

    print(f"[*] Results successfully saved to {csv_output_path}")

if __name__ == "__main__":
    run_benchmarks()
