"""
Tests for hchacha20.sv — XCHACHA §2.2 subkey derivation.

Coverage:
  - XCHACHA §2.2 known vector
  - Random key/nonce pairs verified against Python reference (20 pairs)
  - Back-to-back calls without reset
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset, wait_done, bytes_to_sv_int
from ref_impl import hchacha20_to_sv_int

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10


async def run_hchacha20(dut, key: bytes, nonce16: bytes) -> int:
    """Run one HChaCha20 derivation. Returns subkey as a 256-bit int."""
    dut.key.value          = bytes_to_sv_int(key)
    dut.nonce_first16.value = bytes_to_sv_int(nonce16)
    dut.start.value        = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    await wait_done(dut.clk, dut.done, timeout_cycles=120)
    return int(dut.subkey.value)


@cocotb.test()
async def test_xchacha_vector(dut):
    """XCHACHA draft §2.2 — official HChaCha20 test vector."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    key     = bytes(range(32))
    nonce16 = bytes.fromhex("000000090000004a0000000031415927")

    got  = await run_hchacha20(dut, key, nonce16)
    want = hchacha20_to_sv_int(key, nonce16)

    # Expected subkey words (XCHACHA §2.2):
    # 82413b42 27b27bfe d30e4250 8a877d73 a0f9e4d5 8a74a853 c12ec413 26d3ecdc
    assert got == want, (
        f"XCHACHA vector mismatch\n"
        f"  got:  {got:#066x}\n"
        f"  want: {want:#066x}"
    )
    dut._log.info("XCHACHA vector OK")


@cocotb.test()
async def test_random_pairs(dut):
    """20 random (key, nonce) pairs verified against Python reference."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    rng = random.Random(0xDEADBEEF)
    for i in range(20):
        key     = rng.randbytes(32)
        nonce16 = rng.randbytes(16)
        got  = await run_hchacha20(dut, key, nonce16)
        want = hchacha20_to_sv_int(key, nonce16)
        assert got == want, (
            f"Random pair {i} mismatch\n"
            f"  key={key.hex()}  nonce={nonce16.hex()}\n"
            f"  got:  {got:#066x}\n"
            f"  want: {want:#066x}"
        )
        await RisingEdge(dut.clk)

    dut._log.info("20 random pairs OK")


@cocotb.test()
async def test_back_to_back(dut):
    """Two consecutive calls without reset — FSM must return to IDLE cleanly."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    key      = bytes(range(32))
    nonce_a  = bytes.fromhex("000000090000004a0000000031415927")
    nonce_b  = bytes.fromhex("ffffffffffffffffffffffffffffffff")

    for nonce in [nonce_a, nonce_b]:
        got  = await run_hchacha20(dut, key, nonce)
        want = hchacha20_to_sv_int(key, nonce)
        assert got == want, \
            f"back-to-back mismatch (nonce={nonce.hex()}): {got:#066x} != {want:#066x}"
        await RisingEdge(dut.clk)   # immediately start next

    dut._log.info("Back-to-back OK")


def hchacha20_runner():
    sim = os.getenv("SIM", "icarus")
    sources = [
        proj_path / "hdl" / "chacha20_core.sv",
        proj_path / "hdl" / "hchacha20.sv",
    ]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="hchacha20",
        always=True,
        build_args=["-Wall"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="hchacha20",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    hchacha20_runner()
