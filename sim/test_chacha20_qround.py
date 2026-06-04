"""
Tests for chacha20_qround.sv — RFC 8439 §2.1 quarter-round.

Coverage:
  - RFC 8439 §2.1.1 known vector
  - All-zero inputs (boundary)
  - 50 random inputs verified against Python reference
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.triggers import Timer

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ref_impl import qr as qr_ref

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent


async def drive_and_check(dut, a, b, c, d):
    """Drive inputs, wait for combinational propagation, check outputs."""
    dut.a_in.value = a
    dut.b_in.value = b
    dut.c_in.value = c
    dut.d_in.value = d
    await Timer(10, unit="ns")

    ea, eb, ec, ed = qr_ref(a, b, c, d)
    assert int(dut.a_out.value) == ea, \
        f"a: got {int(dut.a_out.value):#010x}, want {ea:#010x}"
    assert int(dut.b_out.value) == eb, \
        f"b: got {int(dut.b_out.value):#010x}, want {eb:#010x}"
    assert int(dut.c_out.value) == ec, \
        f"c: got {int(dut.c_out.value):#010x}, want {ec:#010x}"
    assert int(dut.d_out.value) == ed, \
        f"d: got {int(dut.d_out.value):#010x}, want {ed:#010x}"


@cocotb.test()
async def test_rfc_vector(dut):
    """RFC 8439 §2.1.1 — known quarter-round test vector."""
    await drive_and_check(dut,
        a=0x11111111,
        b=0x01020304,
        c=0x9b8d6f43,
        d=0x01234567,
    )
    # Expected: a=0xea2a92f4, b=0xcb1cf8ce, c=0x4581472e, d=0x5881c4bb
    dut._log.info("RFC vector OK")


@cocotb.test()
async def test_all_zero(dut):
    """All-zero inputs — should produce all-zero outputs (QR is zero-fixed-point)."""
    await drive_and_check(dut, 0, 0, 0, 0)
    dut._log.info("All-zero OK")


@cocotb.test()
async def test_random(dut):
    """50 random inputs verified against Python reference."""
    rng = random.Random(0xC0FFEE)
    for i in range(50):
        a, b, c, d = (rng.getrandbits(32) for _ in range(4))
        await drive_and_check(dut, a, b, c, d)
    dut._log.info("50 random vectors OK")


def qround_runner():
    sim = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "chacha20_qround.sv"]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="chacha20_qround",
        always=True,
        build_args=["-Wall"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="chacha20_qround",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    qround_runner()
