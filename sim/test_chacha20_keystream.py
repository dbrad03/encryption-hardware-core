"""
Tests for chacha20_keystream.sv — AXI4-Stream keystream generator.

Cartesian product coverage:
  num_blocks × start_ctr × backpressure

  (1,  0, none)  — Poly1305 key-derivation path; verify block_valid pulse and
                   block_out contents in addition to stream beats
  (2,  1, none)  — encryption path, two blocks, verify tlast on beat 3 of block 2
  (4,  1, none)  — multi-block correctness
  (2,  1, mid)   — tready drops during block 1; output must be identical to no-BP case
  (2,  1, inter) — tready drops between blocks 1 and 2; same correctness check
"""
import os
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset, wait_done, bytes_to_sv_int, AXISMonitor, AXISDriver
from ref_impl import chacha20_keystream_bytes

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10

# RFC 8439 §2.4.2 test parameters — used as subkey directly (no HChaCha20 here)
KEY    = bytes(range(32))
NONCE  = bytes.fromhex("000000090000004a00000000")   # RFC 8439 §2.3.2 nonce
# nonce96 port: word13=0x09000000, word14=0x4a000000, word15=0x00000000
NONCE96 = bytes_to_sv_int(NONCE)


def keystream_beats(key: bytes, start_ctr: int, n_blocks: int) -> list:
    """Return expected keystream as a list of 128-bit integers (one per beat)."""
    raw = chacha20_keystream_bytes(key, start_ctr, NONCE, n_blocks)
    beats = []
    for i in range(0, len(raw), 16):
        chunk = raw[i:i+16]
        beats.append(int.from_bytes(chunk, 'little'))
    return beats


async def setup(dut):
    """Start clock, drive defaults, release reset."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value      = 0
    dut.subkey.value     = bytes_to_sv_int(KEY)
    dut.nonce96.value    = NONCE96
    dut.start_ctr.value  = 0
    dut.num_blocks.value = 1
    dut.m_axis_tready.value = 1
    await reset(dut.clk, dut.rst_n)


async def collect_beats(dut, n_beats: int, timeout: int = 2000) -> list:
    """
    Collect n_beats AXI4-Stream beats by watching valid+ready handshakes.
    Returns list of (data_int, last_bit) tuples.
    """
    beats = []
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
            beats.append((
                int(dut.m_axis_tdata.value),
                int(dut.m_axis_tlast.value),
            ))
            if len(beats) == n_beats:
                return beats
    raise AssertionError(f"Only collected {len(beats)}/{n_beats} beats before timeout")


async def start_engine(dut, start_ctr: int, num_blocks: int):
    dut.start_ctr.value  = start_ctr
    dut.num_blocks.value = num_blocks
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0


def check_beats(beats, expected_beats, num_blocks):
    """Verify beat data and tlast placement."""
    assert len(beats) == len(expected_beats), \
        f"beat count: got {len(beats)}, want {len(expected_beats)}"
    for i, ((got_data, got_last), exp_data) in enumerate(zip(beats, expected_beats)):
        assert got_data == exp_data, \
            f"beat {i}: data got {got_data:#034x}, want {exp_data:#034x}"
        expected_last = int(i == len(expected_beats) - 1)
        assert got_last == expected_last, \
            f"beat {i}: tlast got {got_last}, want {expected_last}"


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_single_block_poly_key(dut):
    """(num_blocks=1, ctr=0, no backpressure) — Poly1305 key-derivation path."""
    await setup(dut)
    await start_engine(dut, start_ctr=0, num_blocks=1)

    # Start beat collection concurrently so we don't miss beats that
    # coincide with the block_valid pulse on the same clock cycle.
    beat_collector = cocotb.start_soon(collect_beats(dut, n_beats=4))

    # block_valid should pulse exactly once before/during streaming
    block_valid_seen = False
    for _ in range(120):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.block_valid.value == 1:
            block_valid_seen = True
            got_block = int(dut.block_out.value)
            break
    assert block_valid_seen, "block_valid never pulsed"

    # Verify block_out matches the expected counter=0 block
    from ref_impl import chacha20_block_to_sv_int
    want_block = chacha20_block_to_sv_int(KEY, counter=0, nonce12=NONCE)
    assert got_block == want_block, \
        f"block_out mismatch: {got_block:#0130x} != {want_block:#0130x}"

    beats = await beat_collector
    expected = keystream_beats(KEY, start_ctr=0, n_blocks=1)
    check_beats(beats, expected, num_blocks=1)
    dut._log.info("single-block poly-key path OK")


@cocotb.test()
async def test_two_blocks_no_backpressure(dut):
    """(num_blocks=2, ctr=1, no backpressure) — encryption path, check tlast."""
    await setup(dut)
    await start_engine(dut, start_ctr=1, num_blocks=2)

    beats    = await collect_beats(dut, n_beats=8)
    expected = keystream_beats(KEY, start_ctr=1, n_blocks=2)
    check_beats(beats, expected, num_blocks=2)
    dut._log.info("two-block no-backpressure OK")


@cocotb.test()
async def test_four_blocks_no_backpressure(dut):
    """(num_blocks=4, ctr=1, no backpressure) — multi-block correctness."""
    await setup(dut)
    await start_engine(dut, start_ctr=1, num_blocks=4)

    beats    = await collect_beats(dut, n_beats=16)
    expected = keystream_beats(KEY, start_ctr=1, n_blocks=4)
    check_beats(beats, expected, num_blocks=4)
    dut._log.info("four-block no-backpressure OK")


@cocotb.test()
async def test_mid_block_backpressure(dut):
    """(num_blocks=2, ctr=1, mid-block stall) — tready drops during block 1."""
    await setup(dut)

    # Coroutine that drops tready for 5 cycles after seeing the first beat
    async def inject_stall():
        # Wait for first valid beat
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if dut.m_axis_tvalid.value:
                break
        # Hold tready low for 5 cycles mid-block.
        # Restore at a falling edge so the DUT sees tready=1 at the NEXT
        # rising edge — avoids a ReadOnly race where collect_beats samples
        # tready=1 before the beat counter has advanced.
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 0
        await ClockCycles(dut.clk, 5)
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 1

    cocotb.start_soon(inject_stall())
    await start_engine(dut, start_ctr=1, num_blocks=2)

    beats    = await collect_beats(dut, n_beats=8, timeout=3000)
    expected = keystream_beats(KEY, start_ctr=1, n_blocks=2)
    check_beats(beats, expected, num_blocks=2)
    dut._log.info("mid-block backpressure OK")


@cocotb.test()
async def test_inter_block_backpressure(dut):
    """(num_blocks=2, ctr=1, between-block stall) — tready drops after beat 3."""
    await setup(dut)

    # Coroutine that drops tready after the 4th beat (last beat of block 1)
    async def inject_stall():
        seen = 0
        while seen < 4:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
                seen += 1
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 0
        await ClockCycles(dut.clk, 10)
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 1

    cocotb.start_soon(inject_stall())
    await start_engine(dut, start_ctr=1, num_blocks=2)

    beats    = await collect_beats(dut, n_beats=8, timeout=3000)
    expected = keystream_beats(KEY, start_ctr=1, n_blocks=2)
    check_beats(beats, expected, num_blocks=2)
    dut._log.info("inter-block backpressure OK")


def keystream_runner():
    sim = os.getenv("SIM", "icarus")
    sources = [
        proj_path / "hdl" / "chacha20_core.sv",
        proj_path / "hdl" / "chacha20_keystream.sv",
    ]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="chacha20_keystream",
        always=True,
        build_args=["-Wall"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="chacha20_keystream",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    keystream_runner()
