"""
Tests for chacha20_keystream_pipe.sv — interleaved (partial-unroll) keystream.

Same interface/contract as chacha20_keystream.sv, so the coverage mirrors it:
  (1,0,none) Poly-key path (block_valid + block_out); (2,1)/(4,1) multi-block;
  mid-block and inter-block backpressure.  Adds:
  (20,1)  ring fill→steady→drain over many blocks
  (8,1, long stall) FIFO fills → ring must stall losslessly
"""
import os
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset, bytes_to_sv_int
from ref_impl import chacha20_keystream_bytes, chacha20_block_to_sv_int

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10
KEY     = bytes(range(32))
NONCE   = bytes.fromhex("000000090000004a00000000")
NONCE96 = bytes_to_sv_int(NONCE)


def keystream_beats(key, start_ctr, n_blocks):
    raw = chacha20_keystream_bytes(key, start_ctr, NONCE, n_blocks)
    return [int.from_bytes(raw[i:i+16], 'little') for i in range(0, len(raw), 16)]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value         = 0
    dut.subkey.value        = bytes_to_sv_int(KEY)
    dut.nonce96.value       = NONCE96
    dut.start_ctr.value     = 0
    dut.num_blocks.value    = 1
    dut.m_axis_tready.value = 1
    await reset(dut.clk, dut.rst_n)


async def collect_beats(dut, n_beats, timeout=8000):
    beats = []
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
            beats.append((int(dut.m_axis_tdata.value), int(dut.m_axis_tlast.value)))
            if len(beats) == n_beats:
                return beats
    raise AssertionError(f"Only collected {len(beats)}/{n_beats} beats before timeout")


async def start_engine(dut, start_ctr, num_blocks):
    dut.start_ctr.value  = start_ctr
    dut.num_blocks.value = num_blocks
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0


def check_beats(beats, expected):
    assert len(beats) == len(expected), \
        f"beat count: got {len(beats)}, want {len(expected)}"
    for i, ((got, got_last), exp) in enumerate(zip(beats, expected)):
        assert got == exp, f"beat {i}: data got {got:#034x}, want {exp:#034x}"
        exp_last = int(i == len(expected) - 1)
        assert got_last == exp_last, f"beat {i}: tlast got {got_last}, want {exp_last}"


@cocotb.test()
async def test_single_block_poly_key(dut):
    """(1, ctr=0) Poly1305 key path — block_valid pulse + block_out + 4 beats."""
    await setup(dut)
    await start_engine(dut, start_ctr=0, num_blocks=1)
    beat_collector = cocotb.start_soon(collect_beats(dut, n_beats=4))

    got_block = None
    for _ in range(200):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.block_valid.value == 1:
            got_block = int(dut.block_out.value)
            break
    assert got_block is not None, "block_valid never pulsed"
    want = chacha20_block_to_sv_int(KEY, counter=0, nonce12=NONCE)
    assert got_block == want, f"block_out mismatch: {got_block:#0130x} != {want:#0130x}"

    check_beats(await beat_collector, keystream_beats(KEY, 0, 1))
    dut._log.info("single-block poly-key path OK")


@cocotb.test()
async def test_two_blocks(dut):
    await setup(dut)
    await start_engine(dut, start_ctr=1, num_blocks=2)
    check_beats(await collect_beats(dut, 8), keystream_beats(KEY, 1, 2))
    dut._log.info("two-block OK")


@cocotb.test()
async def test_four_blocks(dut):
    await setup(dut)
    await start_engine(dut, start_ctr=1, num_blocks=4)
    check_beats(await collect_beats(dut, 16), keystream_beats(KEY, 1, 4))
    dut._log.info("four-block OK")


@cocotb.test()
async def test_twenty_blocks(dut):
    """Ring fill → steady-state → drain across many blocks."""
    await setup(dut)
    await start_engine(dut, start_ctr=1, num_blocks=20)
    check_beats(await collect_beats(dut, 80), keystream_beats(KEY, 1, 20))
    dut._log.info("twenty-block OK")


@cocotb.test()
async def test_mid_block_backpressure(dut):
    await setup(dut)

    async def inject_stall():
        while True:
            await RisingEdge(dut.clk); await ReadOnly()
            if dut.m_axis_tvalid.value:
                break
        await FallingEdge(dut.clk); dut.m_axis_tready.value = 0
        await ClockCycles(dut.clk, 5)
        await FallingEdge(dut.clk); dut.m_axis_tready.value = 1

    cocotb.start_soon(inject_stall())
    await start_engine(dut, start_ctr=1, num_blocks=2)
    check_beats(await collect_beats(dut, 8), keystream_beats(KEY, 1, 2))
    dut._log.info("mid-block backpressure OK")


@cocotb.test()
async def test_long_stall_fifo_fill(dut):
    """Long downstream stall fills the FIFO → ring stalls; output stays correct."""
    await setup(dut)

    async def inject_stall():
        # after the first beat, hold tready low long enough that the ring
        # outruns the FIFO and must stall
        while True:
            await RisingEdge(dut.clk); await ReadOnly()
            if dut.m_axis_tvalid.value:
                break
        await FallingEdge(dut.clk); dut.m_axis_tready.value = 0
        await ClockCycles(dut.clk, 120)
        await FallingEdge(dut.clk); dut.m_axis_tready.value = 1

    cocotb.start_soon(inject_stall())
    await start_engine(dut, start_ctr=1, num_blocks=8)
    check_beats(await collect_beats(dut, 32, timeout=12000), keystream_beats(KEY, 1, 8))
    dut._log.info("long-stall FIFO-fill OK")


def runner():
    sim = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "chacha20_keystream_pipe.sv"]
    from cocotb_tools.runner import get_runner
    r = get_runner(sim)
    r.build(sources=sources, hdl_toplevel="chacha20_keystream_pipe", always=True,
            build_args=["-Wall", "-g2012"], timescale=("1ns", "1ps"), waves=True)
    r.test(hdl_toplevel="chacha20_keystream_pipe", test_module=test_file, waves=True)


if __name__ == "__main__":
    runner()
