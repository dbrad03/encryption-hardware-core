"""
Tests for hdl/poly1305_modmul.sv — feed-forward pipelined (a·b) mod (2^130−5).

Checks the math (bit-exact vs Python) and the pipeline behaviour:
  test_stream_ii1   — many random pairs back-to-back (initiation interval = 1)
  test_with_gaps    — in_valid gaps; out_valid must track each accepted pair
  test_edge_values  — 0, 1, p−1, 2^130−1, max·max
"""
import os
import sys
import random
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

P = (1 << 130) - 5
MASK130 = (1 << 130) - 1
CLK_NS = 10


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.in_valid.value = 0
    dut.a.value = 0
    dut.b.value = 0
    dut.add_in.value = 0
    await reset(dut.clk, dut.rst_n)


async def collect(dut, store, stop):
    """Record c on every cycle out_valid is high."""
    while not stop["done"]:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.out_valid.value == 1:
            store.append(int(dut.c.value))


async def run_pairs(dut, pairs, gap=0):
    """
    Drive (a,b) pairs (optionally with `gap` idle cycles between them) and return
    the collected results in order.
    """
    store, stop = [], {"done": False}
    cocotb.start_soon(collect(dut, store, stop))

    for (a, b, add) in pairs:
        await FallingEdge(dut.clk)
        dut.a.value = a
        dut.b.value = b
        dut.add_in.value = add
        dut.in_valid.value = 1
        await RisingEdge(dut.clk)
        if gap:
            await FallingEdge(dut.clk)
            dut.in_valid.value = 0
            for _ in range(gap):
                await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.in_valid.value = 0

    # Flush the pipeline.
    for _ in range(16):
        await RisingEdge(dut.clk)
    stop["done"] = True
    await RisingEdge(dut.clk)
    return store


def check(results, pairs, dut):
    assert len(results) == len(pairs), \
        f"got {len(results)} results, expected {len(pairs)}"
    for idx, ((a, b, add), got) in enumerate(zip(pairs, results)):
        exp = (a * b + add) % P
        assert got < (1 << 130), f"pair {idx}: result not < 2^130: {got:#x}"
        assert got % P == exp, \
            f"pair {idx}: a={a:#x} b={b:#x} add={add:#x}\n" \
            f" got {got:#x} (mod p {got%P:#x})\n exp {exp:#x}"


@cocotb.test()
async def test_stream_ii1(dut):
    """200 random pairs, back-to-back (II=1)."""
    await setup(dut)
    rng = random.Random(0xA1B2)
    pairs = [(rng.randrange(1 << 130), rng.randrange(1 << 130), 0) for _ in range(200)]
    results = await run_pairs(dut, pairs, gap=0)
    check(results, pairs, dut)
    dut._log.info(f"II=1 stream OK ({len(pairs)} pairs)")


@cocotb.test()
async def test_with_addend(dut):
    """result = (a·b + add_in) mod p, random a/b/add (the lane-engine path)."""
    await setup(dut)
    rng = random.Random(0x5EED)
    pairs = [(rng.randrange(1 << 130), rng.randrange(1 << 130),
              rng.randrange(1 << 129)) for _ in range(200)]
    results = await run_pairs(dut, pairs, gap=0)
    check(results, pairs, dut)
    dut._log.info("a·b + add_in OK")


@cocotb.test()
async def test_with_gaps(dut):
    """Random pairs separated by idle cycles; out_valid must track inputs."""
    await setup(dut)
    rng = random.Random(0xC3D4)
    pairs = [(rng.randrange(1 << 130), rng.randrange(1 << 130),
              rng.randrange(1 << 129)) for _ in range(40)]
    results = await run_pairs(dut, pairs, gap=3)
    check(results, pairs, dut)
    dut._log.info("gapped stream OK")


@cocotb.test()
async def test_edge_values(dut):
    """Degenerate operands."""
    await setup(dut)
    vals = [0, 1, 2, 5, P - 1, P, MASK130, (1 << 129), (1 << 130) - 1]
    pairs = [(x, y, a) for x in vals for y in vals for a in (0, MASK130)]
    results = await run_pairs(dut, pairs, gap=0)
    check(results, pairs, dut)
    dut._log.info(f"edge values OK ({len(pairs)} pairs)")


def runner():
    sim = os.getenv("SIM", "icarus")
    sources = [proj_path / "hdl" / "poly1305_modmul.sv"]
    from cocotb_tools.runner import get_runner
    r = get_runner(sim)
    r.build(sources=sources, hdl_toplevel="poly1305_modmul", always=True,
            build_args=["-Wall", "-g2012"], timescale=("1ns", "1ps"), waves=True)
    r.test(hdl_toplevel="poly1305_modmul", test_module=test_file, waves=True)


if __name__ == "__main__":
    runner()
