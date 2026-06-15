"""
Tests for poly1305_mac.sv — RFC 7539 §2.5 Poly1305 authenticator.

Coverage:
  test_rfc_vector          — RFC 7539 Appendix A.5 known-answer test
  test_multi_block         — 3-block message, compared against ref_impl
  test_partial_last_block  — 17-byte message (1 full + 1 partial block)
  test_back_to_back        — two MACs without reset; FSM must return to IDLE
  test_backpressure        — gap between beats (tvalid=0 for 10 cycles);
                             output must match the no-gap result
"""
import os
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset
from ref_impl import poly1305_clamp, poly1305_tag_from_sv

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10

# RFC 7539 Appendix A.5 test vector
RFC_KEY = bytes.fromhex(
    "85d6be7857556d337f4452fe42d506a8"
    "0103808afb0db2fd4abff6af4149f51b"
)
RFC_MSG = b"Cryptographic Forum Research Group"
RFC_TAG = bytes.fromhex("a8061dc1305136c6c22b8baf0c0127a9")

RFC_R = int.from_bytes(poly1305_clamp(RFC_KEY[:16]), 'little')
RFC_S = int.from_bytes(RFC_KEY[16:], 'little')


def tkeep_for_len(n: int) -> int:
    """AXI4-Stream tkeep for n valid bytes (contiguous LSB-first mask)."""
    assert 1 <= n <= 16
    return (1 << n) - 1


async def drive_poly1305(dut, r_int: int, s_int: int, msg: bytes,
                          extra_gap_cycles: int = 0,
                          timeout: int = 5000) -> int:
    """
    Feed r, s, and the AXI4-Stream message into the DUT one beat at a time.

    Deterministic 4-step handshake per beat (avoids ReadOnly write races):
      1. Poll at ReadOnly until tready=1   (DUT stable in IDLE, tvalid=0)
      2. Write beat signals at FallingEdge  (safe active region)
      3. Await exactly one RisingEdge       (handshake occurs at this posedge)
      4. Deassert tvalid at FallingEdge     (safe active region)

    extra_gap_cycles: insert this many idle cycles between beats (step 1 runs
    for at least that many extra cycles so the gap is visible to the DUT).

    Returns the 128-bit tag as an integer (reads tag at ReadOnly after tag_valid).
    """
    beats = []
    for i in range(0, len(msg), 16):
        chunk   = msg[i:i + 16]
        is_last = (i + 16 >= len(msg))
        data    = int.from_bytes(chunk.ljust(16, b'\x00'), 'little')
        keep    = tkeep_for_len(len(chunk)) if is_last else 0xFFFF
        beats.append((data, keep, is_last))

    for idx, (data, keep, is_last) in enumerate(beats):
        # Optional inter-beat gap before polling for tready
        if idx > 0 and extra_gap_cycles > 0:
            await ClockCycles(dut.clk, extra_gap_cycles)

        # Step 1: poll at ReadOnly until the DUT asserts tready (= IDLE state).
        # tvalid is 0 here so the DUT stays in IDLE.
        for _ in range(timeout):
            await RisingEdge(dut.clk)
            await ReadOnly()
            if dut.s_axis_tready.value:
                break
        else:
            raise AssertionError(f"tready never asserted for beat {idx}")

        # Step 2: present the beat at the next falling edge.
        # Falling edge = active region between rising edges, safe to write.
        await FallingEdge(dut.clk)
        dut.r.value             = r_int   # latch key inputs on first beat too
        dut.s.value             = s_int
        dut.s_axis_tdata.value  = data
        dut.s_axis_tkeep.value  = keep
        dut.s_axis_tlast.value  = int(is_last)
        dut.s_axis_tvalid.value = 1

        # Step 3: one rising edge — the DUT (in IDLE, tready=1) sees tvalid=1
        # and accepts the beat; tready NBAs to 0 at the end of this timestep.
        await RisingEdge(dut.clk)

        # Step 4: deassert tvalid at the next falling edge.
        await FallingEdge(dut.clk)
        dut.s_axis_tvalid.value = 0

    # Collect tag at ReadOnly after tag_valid pulses
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.tag_valid.value:
            return int(dut.tag.value)
    raise AssertionError("tag_valid never pulsed")


async def setup(dut):
    """Start clock, drive safe defaults, release reset."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.r.value             = 0
    dut.s.value             = 0
    dut.s_axis_tdata.value  = 0
    dut.s_axis_tkeep.value  = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value  = 0
    await reset(dut.clk, dut.rst_n)


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_rfc_vector(dut):
    """RFC 7539 Appendix A.5 — 34-byte message, known-answer tag."""
    await setup(dut)
    tag_int = await drive_poly1305(dut, RFC_R, RFC_S, RFC_MSG)
    want    = int.from_bytes(RFC_TAG, 'little')
    assert tag_int == want, (
        f"RFC A.5 tag mismatch\n"
        f"  got:  {tag_int:#034x}\n"
        f"  want: {want:#034x}"
    )
    dut._log.info("RFC A.5 vector OK")


@cocotb.test()
async def test_multi_block(dut):
    """Three full 16-byte blocks — multi-block correctness."""
    await setup(dut)
    msg     = bytes(range(48))
    tag_int = await drive_poly1305(dut, RFC_R, RFC_S, msg)
    want    = poly1305_tag_from_sv(msg, RFC_R, RFC_S)
    assert tag_int == want, (
        f"Multi-block mismatch\n"
        f"  got:  {tag_int:#034x}\n"
        f"  want: {want:#034x}"
    )
    dut._log.info("3-block message OK")


@cocotb.test()
async def test_partial_last_block(dut):
    """17-byte message: one full block + one 1-byte partial block."""
    await setup(dut)
    msg     = bytes(range(17))
    tag_int = await drive_poly1305(dut, RFC_R, RFC_S, msg)
    want    = poly1305_tag_from_sv(msg, RFC_R, RFC_S)
    assert tag_int == want, (
        f"Partial-block mismatch\n"
        f"  got:  {tag_int:#034x}\n"
        f"  want: {want:#034x}"
    )
    dut._log.info("partial last block OK")


@cocotb.test()
async def test_back_to_back(dut):
    """Two consecutive MACs without reset — FSM must return to IDLE cleanly."""
    await setup(dut)
    msgs = [RFC_MSG, bytes(range(32))]
    for i, msg in enumerate(msgs):
        tag_int = await drive_poly1305(dut, RFC_R, RFC_S, msg)
        want    = poly1305_tag_from_sv(msg, RFC_R, RFC_S)
        assert tag_int == want, (
            f"Back-to-back MAC {i} mismatch\n"
            f"  got:  {tag_int:#034x}\n"
            f"  want: {want:#034x}"
        )
        await RisingEdge(dut.clk)   # advance past ReadOnly before next MAC
    dut._log.info("back-to-back OK")


@cocotb.test()
async def test_backpressure(dut):
    """
    10 idle cycles between beats (tvalid=0 gap) — the DUT must wait in IDLE
    and produce the same tag as the no-gap case.
    """
    await setup(dut)
    msg     = bytes(range(32))   # 2 blocks
    want    = poly1305_tag_from_sv(msg, RFC_R, RFC_S)
    tag_int = await drive_poly1305(dut, RFC_R, RFC_S, msg, extra_gap_cycles=10)
    assert tag_int == want, (
        f"Backpressure tag mismatch\n"
        f"  got:  {tag_int:#034x}\n"
        f"  want: {want:#034x}"
    )
    dut._log.info("backpressure OK")


@cocotb.test()
async def test_many_groups(dut):
    """Long messages spanning many rᴺ groups (group size N=4)."""
    import random
    await setup(dut)
    rng = random.Random(0x9999)
    for nblocks in (5, 8, 9, 12, 13, 20, 31):
        key = bytes(rng.randrange(256) for _ in range(16))
        r   = int.from_bytes(poly1305_clamp(key), 'little')
        s   = rng.randrange(1 << 128)
        msg = bytes(rng.randrange(256) for _ in range(16 * nblocks))
        got = await drive_poly1305(dut, r, s, msg, timeout=20000)
        exp = poly1305_tag_from_sv(msg, r, s)
        assert got == exp, f"nblocks={nblocks}: {got:#034x} != {exp:#034x}"
    dut._log.info("many groups OK")


@cocotb.test()
async def test_tail_lengths(dut):
    """Every final-group size g=1..N, including across multiple groups and with
    a partial final block."""
    import random
    await setup(dut)
    rng = random.Random(0x5151)
    # block counts 1..8 exercise tail g = 1,2,3,4,1,2,3,4
    for nblocks in (1, 2, 3, 4, 5, 6, 7, 8):
        key = bytes(rng.randrange(256) for _ in range(16))
        r   = int.from_bytes(poly1305_clamp(key), 'little')
        s   = rng.randrange(1 << 128)
        msg = bytes(rng.randrange(256) for _ in range(16 * nblocks))
        got = await drive_poly1305(dut, r, s, msg, timeout=20000)
        exp = poly1305_tag_from_sv(msg, r, s)
        assert got == exp, f"nblocks={nblocks}: {got:#034x} != {exp:#034x}"
    # partial final block spanning >1 group (tail block is partial)
    for total in (16 * 5 + 7, 16 * 8 + 1, 16 * 6 + 15):
        key = bytes(rng.randrange(256) for _ in range(16))
        r   = int.from_bytes(poly1305_clamp(key), 'little')
        s   = rng.randrange(1 << 128)
        msg = bytes(rng.randrange(256) for _ in range(total))
        got = await drive_poly1305(dut, r, s, msg, timeout=20000)
        exp = poly1305_tag_from_sv(msg, r, s)
        assert got == exp, f"total={total}: {got:#034x} != {exp:#034x}"
    dut._log.info("tail lengths OK")


def poly1305_runner():
    sim     = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "poly1305_modmul.sv",
               proj_path / "hdl" / "poly1305_mac.sv"]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="poly1305_mac",
        always=True,
        build_args=["-Wall", "-g2012"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="poly1305_mac",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    poly1305_runner()
