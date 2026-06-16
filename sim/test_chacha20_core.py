"""
Tests for chacha20_core.sv — RFC 8439 §2.3 block function, FINAL_ADD=1.

Coverage:
  - RFC 8439 Appendix A.1 known vector (key=00..1f, counter=1, nonce=rfc)
  - All-zero key/nonce/counter (boundary, verified against Python reference)
  - Back-to-back: two blocks without an intervening reset
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils   import reset, wait_done, build_chacha20_init_state
from ref_impl   import chacha20_block_to_sv_int

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10   # 100 MHz in sim; synthesis target is 150 MHz


async def run_block(dut, init_state_int: int) -> int:
    """Drive one block computation. Returns out_state as an int."""
    dut.init_state.value = init_state_int
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    await wait_done(dut.clk, dut.done, timeout_cycles=120)
    return int(dut.out_state.value)


@cocotb.test()
async def test_rfc_vector(dut):
    """RFC 8439 Appendix A.1 — key=00..1f, counter=1, 12-byte nonce."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    key   = bytes(range(32))
    nonce = bytes.fromhex("000000090000004a00000000")
    init  = build_chacha20_init_state(key, counter=1, nonce12_bytes=nonce)

    got  = await run_block(dut, init)
    want = chacha20_block_to_sv_int(key, counter=1, nonce12=nonce)

    assert got == want, (
        f"RFC vector mismatch\n"
        f"  got:  {got:#0130x}\n"
        f"  want: {want:#0130x}"
    )
    dut._log.info("RFC vector OK")


@cocotb.test()
async def test_all_zero(dut):
    """All-zero key, nonce, counter=0 — boundary check vs Python reference."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    key   = b'\x00' * 32
    nonce = b'\x00' * 12
    init  = build_chacha20_init_state(key, counter=0, nonce12_bytes=nonce)

    got  = await run_block(dut, init)
    want = chacha20_block_to_sv_int(key, counter=0, nonce12=nonce)

    assert got == want, f"all-zero mismatch: got {got:#0130x}, want {want:#0130x}"
    dut._log.info("All-zero OK")


@cocotb.test()
async def test_back_to_back(dut):
    """Two consecutive blocks without reset — verifies FSM returns to IDLE cleanly."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value = 0
    await reset(dut.clk, dut.rst_n)

    key   = bytes(range(32))
    nonce = bytes.fromhex("000000090000004a00000000")

    for counter in [1, 2]:
        init = build_chacha20_init_state(key, counter=counter, nonce12_bytes=nonce)
        got  = await run_block(dut, init)
        want = chacha20_block_to_sv_int(key, counter=counter, nonce12=nonce)
        assert got == want, \
            f"counter={counter} mismatch: got {got:#0130x}, want {want:#0130x}"
        # Start next block on the very next rising edge (no extra idle cycles)
        await RisingEdge(dut.clk)

    dut._log.info("Back-to-back OK")


def core_runner():
    sim = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "chacha20_core.sv"]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="chacha20_core",
        always=True,
        build_args=["-Wall"],
        parameters={"FINAL_ADD": 1},
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="chacha20_core",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    core_runner()
