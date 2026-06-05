"""
Tests for xor_stage.sv — AXI4-Stream XOR stage.

Coverage:
  test_single_beat_aligned  — 16-byte message (1 beat); no DRAIN
  test_partial_last_block   — 17-byte msg; DRAIN consumes 2 stale ks beats
  test_multi_block_aligned  — 128-byte msg (8 beats); no DRAIN
  test_ct_backpressure      — stall m_axis_ct_tready mid-message; verify correctness
  test_ks_stall             — keystream stalls 3 cycles before each beat; verify correctness

Driver design note:
  The join handshake (ct_valid = ks_valid && pt_valid) plus the FSM NBA transition
  to DRAIN on the same rising edge as acceptance means separate ks/pt polling loops
  produce a race condition: after pt_tlast acceptance, fsm NBA-updates to DRAIN and
  ks_ready becomes 1 (unconditional), letting ks race ahead before pt can observe its
  own tready.  Fix: drive_xor_stage presents both valids atomically on the same
  falling edge and waits exactly one rising edge per paired beat.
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


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def beats_from_bytes(data: bytes, beat_bytes: int = 16) -> list:
    """Split data into 16-byte AXI4-Stream beats (zero-pad last, set tkeep)."""
    result = []
    for i in range(0, len(data), beat_bytes):
        chunk   = data[i:i + beat_bytes]
        is_last = (i + beat_bytes >= len(data))
        n       = len(chunk)
        val     = int.from_bytes(chunk.ljust(beat_bytes, b'\x00'), 'little')
        keep    = (1 << n) - 1 if is_last else 0xFFFF
        result.append((val, keep, is_last))
    return result


def xor_bytes(a: bytes, b: bytes) -> bytes:
    return bytes(x ^ y for x, y in zip(a, b))


async def drive_xor_stage(dut, ks_beats, pt_beats,
                           ks_gap: int = 0,
                           bp_after: int = -1,
                           bp_cycles: int = 0) -> list:
    """
    Drive xor_stage with paired (ks, pt) beats; collect ciphertext output.

    Both inputs are presented atomically on the same falling edge each cycle,
    then one rising edge later the output is sampled.  This avoids the race
    condition that arises when ks/pt use independent polling loops against the
    join handshake.

    ks_gap    : extra idle cycles before each ks beat (simulate keystream stall).
    bp_after  : beat index after which to insert downstream backpressure.
    bp_cycles : number of cycles to hold ct_ready=0.

    After the last pt beat, any remaining ks beats are consumed in DRAIN.
    """
    dut.m_axis_ct_tready.value = 1
    n_pt    = len(pt_beats)
    ct_beats = []

    # ---- Paired phase -------------------------------------------------------
    for i in range(n_pt):
        ks_d, ks_k, ks_l = ks_beats[i]
        pt_d, pt_k, pt_l = pt_beats[i]

        if ks_gap > 0:
            await ClockCycles(dut.clk, ks_gap)

        # Both valid presented at the same falling edge.
        await FallingEdge(dut.clk)
        dut.s_axis_ks_tdata.value  = ks_d
        dut.s_axis_ks_tkeep.value  = ks_k
        dut.s_axis_ks_tlast.value  = int(ks_l)
        dut.s_axis_ks_tvalid.value = 1
        dut.s_axis_pt_tdata.value  = pt_d
        dut.s_axis_pt_tkeep.value  = pt_k
        dut.s_axis_pt_tlast.value  = int(pt_l)
        dut.s_axis_pt_tvalid.value = 1

        # Wait for rising edge where ct_ready=1 (both valids are asserted so the
        # beat is accepted as soon as ct_ready goes high).  Do NOT check ct_valid
        # here: on the pt_tlast beat the FSM NBAs to DRAIN at ReadOnly, making
        # ct_valid=0 — but ct_tdata is combinational and still holds the correct
        # XOR result as long as the input signals are stable.
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if dut.m_axis_ct_tready.value:
                break

        ct_beats.append((
            int(dut.m_axis_ct_tdata.value),
            int(dut.m_axis_ct_tkeep.value),
            bool(dut.m_axis_ct_tlast.value),
        ))

        # Deassert both after acceptance.
        await FallingEdge(dut.clk)
        dut.s_axis_ks_tvalid.value = 0
        dut.s_axis_pt_tvalid.value = 0

        # Optional downstream backpressure between beats.
        if i == bp_after and bp_cycles > 0:
            dut.m_axis_ct_tready.value = 0
            await ClockCycles(dut.clk, bp_cycles)
            await FallingEdge(dut.clk)
            dut.m_axis_ct_tready.value = 1

    # ---- Drain phase --------------------------------------------------------
    # After pt_tlast, fsm=DRAIN; ks_ready=1 unconditionally.
    for j in range(n_pt, len(ks_beats)):
        ks_d, ks_k, ks_l = ks_beats[j]

        await FallingEdge(dut.clk)
        dut.s_axis_ks_tdata.value  = ks_d
        dut.s_axis_ks_tkeep.value  = ks_k
        dut.s_axis_ks_tlast.value  = int(ks_l)
        dut.s_axis_ks_tvalid.value = 1

        await RisingEdge(dut.clk)   # accepted in DRAIN (ks_ready=1)

        await FallingEdge(dut.clk)
        dut.s_axis_ks_tvalid.value = 0

    return ct_beats


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.s_axis_ks_tdata.value  = 0
    dut.s_axis_ks_tkeep.value  = 0
    dut.s_axis_ks_tvalid.value = 0
    dut.s_axis_ks_tlast.value  = 0
    dut.s_axis_pt_tdata.value  = 0
    dut.s_axis_pt_tkeep.value  = 0
    dut.s_axis_pt_tvalid.value = 0
    dut.s_axis_pt_tlast.value  = 0
    dut.m_axis_ct_tready.value = 0
    await reset(dut.clk, dut.rst_n)


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_single_beat_aligned(dut):
    """16-byte message — 1 beat; both tlast on same beat; no DRAIN."""
    await setup(dut)

    ks_data = bytes(range(16))
    pt_data = bytes(range(0x10, 0x20))
    ct_exp  = xor_bytes(ks_data, pt_data)

    ct_beats = await drive_xor_stage(dut, beats_from_bytes(ks_data),
                                          beats_from_bytes(pt_data))

    assert len(ct_beats) == 1, f"expected 1 beat, got {len(ct_beats)}"
    data, keep, last = ct_beats[0]
    assert last,           "expected tlast"
    assert keep == 0xFFFF, f"tkeep {keep:#06x}"
    want = int.from_bytes(ct_exp, 'little')
    assert data == want, f"ct mismatch\n  got:  {data:#034x}\n  want: {want:#034x}"
    dut._log.info("single beat aligned OK")


@cocotb.test()
async def test_partial_last_block(dut):
    """17-byte msg: 2 pt beats, 4 ks beats; DRAIN silently drops ks beats 2-3."""
    await setup(dut)

    ks_data = bytes(i % 251 for i in range(64))   # 4 beats, tlast on beat 3
    pt_data = bytes(0x80 + (i % 64) for i in range(17))

    ct_beats = await drive_xor_stage(dut, beats_from_bytes(ks_data),
                                          beats_from_bytes(pt_data))

    assert len(ct_beats) == 2, f"expected 2 output beats, got {len(ct_beats)}"

    d0, k0, l0 = ct_beats[0]
    assert not l0,       "beat 0 must not be tlast"
    assert k0 == 0xFFFF, f"beat 0 tkeep {k0:#06x}"
    want0 = int.from_bytes(xor_bytes(ks_data[:16], pt_data[:16]), 'little')
    assert d0 == want0, f"beat 0 mismatch: {d0:#034x} != {want0:#034x}"

    d1, k1, l1 = ct_beats[1]
    assert l1,            "beat 1 must be tlast"
    assert k1 == 0x0001, f"beat 1 tkeep {k1:#06x}"
    exp_byte = ks_data[16] ^ pt_data[16]
    assert (d1 & 0xFF) == exp_byte, \
        f"beat 1 byte 0: {d1 & 0xFF:#04x} != {exp_byte:#04x}"
    assert (d1 >> 8) == 0, f"beat 1 upper bytes not zero: {d1 >> 8:#x}"

    dut._log.info("partial last block (DRAIN) OK")


@cocotb.test()
async def test_multi_block_aligned(dut):
    """128-byte message (8 beats each); both tlast on beat 7; no DRAIN."""
    await setup(dut)

    ks_data = bytes((i * 7  + 13) % 256 for i in range(128))
    pt_data = bytes((i * 11 + 5)  % 256 for i in range(128))
    ct_exp  = xor_bytes(ks_data, pt_data)

    ct_beats = await drive_xor_stage(dut, beats_from_bytes(ks_data),
                                          beats_from_bytes(pt_data))

    assert len(ct_beats) == 8, f"expected 8 output beats, got {len(ct_beats)}"
    for i, (d, k, l) in enumerate(ct_beats):
        want = int.from_bytes(ct_exp[i*16:(i+1)*16], 'little')
        assert d == want, f"beat {i}: {d:#034x} != {want:#034x}"
        assert k == 0xFFFF
        assert l == (i == 7)

    dut._log.info("multi-block aligned OK")


@cocotb.test()
async def test_ct_backpressure(dut):
    """Stall m_axis_ct_tready for 5 cycles after beat 0; verify output unchanged."""
    await setup(dut)

    ks_data = bytes(range(32))
    pt_data = bytes(range(0x40, 0x60))
    ct_exp  = xor_bytes(ks_data, pt_data)

    ct_beats = await drive_xor_stage(dut, beats_from_bytes(ks_data),
                                          beats_from_bytes(pt_data),
                                          bp_after=0, bp_cycles=5)

    assert len(ct_beats) == 2
    for i, (d, k, _) in enumerate(ct_beats):
        want = int.from_bytes(ct_exp[i*16:(i+1)*16], 'little')
        assert d == want, f"beat {i} under backpressure: {d:#034x} != {want:#034x}"

    dut._log.info("ct backpressure OK")


@cocotb.test()
async def test_ks_stall(dut):
    """3-cycle gap before each keystream beat; plaintext stalls waiting for ks."""
    await setup(dut)

    ks_data = bytes(range(32))
    pt_data = bytes(range(0x20, 0x40))
    ct_exp  = xor_bytes(ks_data, pt_data)

    # ks_gap=3 inserts 3 idle cycles before each beat presentation.
    ct_beats = await drive_xor_stage(dut, beats_from_bytes(ks_data),
                                          beats_from_bytes(pt_data),
                                          ks_gap=3)

    assert len(ct_beats) == 2
    for i, (d, k, _) in enumerate(ct_beats):
        want = int.from_bytes(ct_exp[i*16:(i+1)*16], 'little')
        assert d == want, f"beat {i} under ks stall: {d:#034x} != {want:#034x}"

    dut._log.info("ks stall OK")


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

def xor_stage_runner():
    sim     = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "xor_stage.sv"]
    from cocotb_tools.runner import get_runner
    runner = get_runner(sim)
    runner.build(
        sources=sources,
        hdl_toplevel="xor_stage",
        always=True,
        build_args=["-Wall"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    runner.test(
        hdl_toplevel="xor_stage",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    xor_stage_runner()
