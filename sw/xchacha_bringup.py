#!/usr/bin/env python3
# xchacha_bringup.py
# Zybo Z7-20 Board Bring-up and First-Light Verification Script
#
# Loads the generated block design overlay, verifies AXI and DMA interfaces,
# and runs known-answer/random functional regression tests compared against the
# Python reference implementation.
#
# Usage:
#   sudo python3 sw/xchacha_bringup.py

import os
import sys
import secrets

# Add the sim directory to sys.path to import the reference implementation
sys.path.append(os.path.join(os.path.dirname(__file__), '../sim'))
import ref_impl

from xchacha_driver import XChaChaDriver

try:
    from pynq import Overlay
except ImportError:
    print("This script must run on the Zybo Z7-20 board with a PYNQ image.")
    sys.exit(1)

BITSTREAM_PATH = os.path.join(os.path.dirname(__file__), '../deploy/system.bit')

def run_functional_checks():
    print(f"[*] Loading overlay: {BITSTREAM_PATH}")
    if not os.path.exists(BITSTREAM_PATH):
        print(f"[!] Error: Bitstream not found at {BITSTREAM_PATH}. Make sure build_bd.tcl completed successfully.")
        sys.exit(1)
        
    ol = Overlay(BITSTREAM_PATH)
    print("[*] Overlay loaded successfully.")
    
    # Base address matches the default SmartConnect mapping
    # (Typically 0x40000000 in Vivado Zynq projects for GP0 M00_AXI)
    driver = XChaChaDriver(ol, base_addr=0x40000000)
    print("[*] Driver initialized and AXI DMA bound.")
    
    print("\n--- Running Functional Verification Loops ---")
    
    # We will test 5 different cases of payload and AAD sizes:
    test_cases = [
        # (plaintext_len, aad_len)
        (0, 0),       # Edge case: completely empty
        (16, 0),      # Exactly 1 stream beat (no AAD)
        (64, 0),      # Exactly 1 ChaCha block (no AAD)
        (35, 10),     # Misaligned payload and AAD
        (1024, 64),   # Larger packet
    ]
    
    for idx, (p_len, a_len) in enumerate(test_cases):
        print(f"\n[Case {idx + 1}] Testing payload={p_len} B, AAD={a_len} B...")
        
        # 1. Generate random keys and inputs
        key = secrets.token_bytes(32)
        nonce = secrets.token_bytes(24)
        plaintext = secrets.token_bytes(p_len)
        aad = secrets.token_bytes(a_len)
        
        # 2. Get Golden Reference results
        ref_ct, ref_tag = ref_impl.xchacha20_poly1305_encrypt(key, nonce, aad, plaintext)
        
        # 3. Run Hardware Encrypt (seal)
        print("  - Running hardware encrypt (seal)...")
        hw_ct, hw_tag = driver.seal(key, nonce, plaintext, aad)
        
        # Check ciphertext and tag matching
        if hw_ct != ref_ct:
            print(f"  [FAIL] Ciphertext mismatch! Expected {ref_ct.hex()}, got {hw_ct.hex()}")
            sys.exit(1)
        if hw_tag != ref_tag:
            print(f"  [FAIL] Tag mismatch! Expected {ref_tag.hex()}, got {hw_tag.hex()}")
            sys.exit(1)
        print("  [PASS] Hardware Encrypt output matches Python reference model.")

        # 4. Run Hardware Decrypt (open)
        print("  - Running hardware decrypt (open)...")
        hw_pt = driver.open(key, nonce, hw_ct, hw_tag, aad)
        
        if hw_pt != plaintext:
            print(f"  [FAIL] Plaintext mismatch! Expected {plaintext.hex()}, got {hw_pt.hex()}")
            sys.exit(1)
        print("  [PASS] Hardware Decrypt output matches original plaintext (auth_ok=1).")

        # 5. Run Negative Verification Test (Tamper with tag)
        print("  - Running negative validation (tampered tag)...")
        tampered_tag = bytearray(hw_tag)
        tampered_tag[0] ^= 0x01 # flip a single bit
        tampered_tag = bytes(tampered_tag)
        
        try:
            driver.open(key, nonce, hw_ct, tampered_tag, aad)
            print("  [FAIL] Core accepted tampered tag!")
            sys.exit(1)
        except ValueError as e:
            print(f"  [PASS] Core correctly rejected tampered tag (got expected error: {e})")

    print("\n==========================================================")
    print(" ALL FIRST-LIGHT FUNCTIONAL VERIFICATION TESTS PASSED!")
    print("==========================================================")

if __name__ == "__main__":
    try:
        run_functional_checks()
    except Exception as e:
        print(f"\n[!] Caught exception: {e}")
        try:
            print("\n--- AXI DMA Register Map ---")
            ol = Overlay(BITSTREAM_PATH)
            print(ol.axi_dma_0.register_map)
        except Exception as reg_err:
            print(f"Could not dump DMA registers: {reg_err}")
        raise e
