"""
Tests for tag_compare.sv — constant-time 128-bit tag comparator.

Coverage:
  test_match               — identical tags; match=1, done pulses once
  test_mismatch_single_bit — tags differ by bit 0; match=0
  test_mismatch_all_bits   — tags are bitwise complements; match=0
  test_back_to_back        — two consecutive compares without reset
"""
import os
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.tag_computed.value = 0
    dut.tag_received.value = 0
    dut.tag_valid.value    = 0
    await reset(dut.clk, dut.rst_n)


async def compare(dut, computed: int, received: int):
    """
    Drive a single comparison and return match.

    always_ff: done <= tag_valid; match <= tag_valid & equal
    The NBA settles at ReadOnly of the SAME rising edge where tag_valid is
    captured, so done/match are readable there — not one cycle later.
    """
    await FallingEdge(dut.clk)
    dut.tag_computed.value = computed
    dut.tag_received.value = received
    dut.tag_valid.value    = 1

    await RisingEdge(dut.clk)   # always_ff captures tag_valid=1, NBAs done←1
    await ReadOnly()              # NBAs have settled: done=1, match=equal

    done  = bool(dut.done.value)
    match = bool(dut.match.value)

    await FallingEdge(dut.clk)
    dut.tag_valid.value = 0

    assert done, "done did not pulse on tag_valid cycle"
    return match


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_match(dut):
    """Identical tags — match=1, done pulses once."""
    await setup(dut)

    tag = 0xa8061dc1305136c6c22b8baf0c0127a9
    result = await compare(dut, tag, tag)

    assert result, "identical tags should match"

    # tag_valid already deasserted (in compare's FallingEdge). Confirm done=0 next cycle.
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert not dut.done.value,  "done should deassert after one cycle"
    assert not dut.match.value, "match should deassert after one cycle"

    dut._log.info("match OK")


@cocotb.test()
async def test_mismatch_single_bit(dut):
    """Tags differ by exactly one bit — match=0."""
    await setup(dut)

    tag_a = 0xa8061dc1305136c6c22b8baf0c0127a9
    tag_b = tag_a ^ 1   # flip bit 0

    result = await compare(dut, tag_a, tag_b)

    assert not result, "single-bit difference should not match"
    dut._log.info("mismatch single bit OK")


@cocotb.test()
async def test_mismatch_all_bits(dut):
    """Bitwise complements — match=0."""
    await setup(dut)

    tag_a = 0xdeadbeefcafebabe0102030405060708
    tag_b = tag_a ^ ((1 << 128) - 1)   # flip all bits

    result = await compare(dut, tag_a, tag_b)

    assert not result, "bitwise complement should not match"
    dut._log.info("mismatch all bits OK")


@cocotb.test()
async def test_back_to_back(dut):
    """Two consecutive comparisons without reset — results are independent."""
    await setup(dut)

    tag = 0x0102030405060708090a0b0c0d0e0f10

    # First comparison: match
    r0 = await compare(dut, tag, tag)
    assert r0, "first comparison (match) failed"

    # compare() already deasserted tag_valid at FallingEdge; done is 0 at next posedge.
    # Second comparison: mismatch (no extra gap needed)
    r1 = await compare(dut, tag, tag ^ 0xFF)
    assert not r1, "second comparison (mismatch) failed"

    dut._log.info("back-to-back OK")


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

def tag_compare_runner():
    sim     = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "tag_compare.sv"]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="tag_compare",
        always=True,
        build_args=["-Wall"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="tag_compare",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    tag_compare_runner()
