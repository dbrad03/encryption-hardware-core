"""
Tests for hdl/xchacha20_poly1305_axil.sv — the AXI4-Lite control wrapper.

Drives the register interface with a small AXI-Lite master BFM: programs
key/nonce/lengths/tag, pulses CTRL.start, polls STATUS, and reads the TAG
registers — confirming one encrypt and one decrypt round-trip through the
register interface (data over AXI4-Stream), plus basic register read-back.

Coverage:
  test_register_readback  — AAD_LEN / MSG_LEN / TAG write then read
  test_encrypt_via_regs   — full encrypt through the register interface vs ref
  test_decrypt_via_regs   — full decrypt; STATUS.auth_ok set, plaintext recovered
  test_decrypt_bad_tag    — wrong received tag → STATUS.auth_ok = 0
"""
import os
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ReadOnly, ClockCycles

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset
import ref_impl as ref

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10

# Register offsets (see docs/REGISTER_MAP.md)
A_CTRL, A_STATUS = 0x00, 0x04
A_KEY0, A_NONCE0 = 0x08, 0x28
A_AAD_LEN, A_MSG_LEN = 0x40, 0x44
A_TAG0 = 0x50


def le32(b: bytes) -> int:
    return int.from_bytes(b, 'little')


# ---------------------------------------------------------------------------
# AXI4-Lite master BFM
# ---------------------------------------------------------------------------

async def axil_write(dut, addr: int, data: int):
    clk = dut.s_axi_aclk
    await FallingEdge(clk)
    dut.s_axi_awaddr.value  = addr
    dut.s_axi_awvalid.value = 1
    dut.s_axi_wdata.value   = data
    dut.s_axi_wstrb.value   = 0xF
    dut.s_axi_wvalid.value  = 1
    dut.s_axi_bready.value  = 1
    while True:
        await RisingEdge(clk)
        await ReadOnly()
        if dut.s_axi_awready.value and dut.s_axi_wready.value:
            break
    await FallingEdge(clk)
    dut.s_axi_awvalid.value = 0
    dut.s_axi_wvalid.value  = 0
    while True:
        await ReadOnly()
        if dut.s_axi_bvalid.value:
            break
        await RisingEdge(clk)
    await FallingEdge(clk)
    dut.s_axi_bready.value = 0


async def axil_read(dut, addr: int) -> int:
    clk = dut.s_axi_aclk
    await FallingEdge(clk)
    dut.s_axi_araddr.value  = addr
    dut.s_axi_arvalid.value = 1
    dut.s_axi_rready.value  = 1
    while True:
        await RisingEdge(clk)
        await ReadOnly()
        if dut.s_axi_arready.value:
            break
    await FallingEdge(clk)
    dut.s_axi_arvalid.value = 0
    while True:
        await ReadOnly()
        if dut.s_axi_rvalid.value:
            break
        await RisingEdge(clk)
    data = int(dut.s_axi_rdata.value)
    await FallingEdge(clk)
    dut.s_axi_rready.value = 0
    return data


# ---------------------------------------------------------------------------
# AXI4-Stream data path
# ---------------------------------------------------------------------------

def beats_of(data: bytes) -> list:
    return [int.from_bytes(data[i:i+16].ljust(16, b'\x00'), 'little')
            for i in range(0, len(data), 16)]


async def feed_input(dut, aad: bytes, payload: bytes):
    clk = dut.s_axi_aclk
    for d in beats_of(aad) + beats_of(payload):
        await FallingEdge(clk)
        dut.s_axis_tdata.value  = d
        dut.s_axis_tkeep.value  = 0xFFFF
        dut.s_axis_tlast.value  = 0
        dut.s_axis_tvalid.value = 1
        await ReadOnly()
        if not dut.s_axis_tready.value:
            await RisingEdge(dut.s_axis_tready)
        await RisingEdge(clk)
    await FallingEdge(clk)
    dut.s_axis_tvalid.value = 0


async def capture_output(dut, store: list, stop):
    clk = dut.s_axi_aclk
    while not stop['done']:
        await RisingEdge(clk)
        await FallingEdge(clk)
        await ReadOnly()
        if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
            store.append(int(dut.m_axis_tdata.value))


def out_bytes(beats: list, n: int) -> bytes:
    return b''.join(d.to_bytes(16, 'little') for d in beats)[:n]


# ---------------------------------------------------------------------------
# Setup + driver
# ---------------------------------------------------------------------------

async def setup(dut):
    cocotb.start_soon(Clock(dut.s_axi_aclk, CLK_PERIOD_NS, unit="ns").start())
    for sig in ['s_axi_awaddr', 's_axi_awvalid', 's_axi_wdata', 's_axi_wstrb',
                's_axi_wvalid', 's_axi_bready', 's_axi_araddr', 's_axi_arvalid',
                's_axi_rready', 's_axis_tdata', 's_axis_tkeep', 's_axis_tvalid',
                's_axis_tlast']:
        getattr(dut, sig).value = 0
    dut.m_axis_tready.value = 1
    await reset(dut.s_axi_aclk, dut.s_axi_aresetn)


async def program(dut, key, nonce, aad_len, msg_len, tag_rx=None):
    for i in range(8):
        await axil_write(dut, A_KEY0 + 4*i, le32(key[4*i:4*i+4]))
    for i in range(6):
        await axil_write(dut, A_NONCE0 + 4*i, le32(nonce[4*i:4*i+4]))
    await axil_write(dut, A_AAD_LEN, aad_len)
    await axil_write(dut, A_MSG_LEN, msg_len)
    if tag_rx is not None:
        for i in range(4):
            await axil_write(dut, A_TAG0 + 4*i, le32(tag_rx[4*i:4*i+4]))


async def run_via_regs(dut, key, nonce, aad, payload, mode, tag_rx=None,
                       timeout=20000):
    await program(dut, key, nonce, len(aad), len(payload), tag_rx)

    stop = {'done': False}
    captured = []
    cocotb.start_soon(capture_output(dut, captured, stop))
    feeder = cocotb.start_soon(feed_input(dut, aad, payload))

    await axil_write(dut, A_CTRL, (mode << 1) | 1)

    status = 0
    for _ in range(timeout):
        status = await axil_read(dut, A_STATUS)
        if status & 0x1:        # done
            break
    else:
        raise AssertionError("STATUS.done never set")

    tag_words = [await axil_read(dut, A_TAG0 + 4*i) for i in range(4)]
    tag = sum(w << (32*i) for i, w in enumerate(tag_words))
    auth_ok    = (status >> 2) & 1
    auth_valid = (status >> 3) & 1

    stop['done'] = True
    await ClockCycles(dut.s_axi_aclk, 2)
    feeder.kill()
    return out_bytes(captured, len(payload)), tag, auth_ok, auth_valid


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_register_readback(dut):
    """Write then read AAD_LEN / MSG_LEN / TAG registers."""
    await setup(dut)
    await axil_write(dut, A_AAD_LEN, 0x1234)
    await axil_write(dut, A_MSG_LEN, 0xABCD)
    assert await axil_read(dut, A_AAD_LEN) == 0x1234
    assert await axil_read(dut, A_MSG_LEN) == 0xABCD
    for i in range(4):
        await axil_write(dut, A_TAG0 + 4*i, 0x11111111 * (i + 1))
    for i in range(4):
        assert await axil_read(dut, A_TAG0 + 4*i) == (0x11111111 * (i + 1))
    dut._log.info("register read-back OK")


@cocotb.test()
async def test_encrypt_via_regs(dut):
    """Full encrypt driven through AXI-Lite; ct + tag match the reference."""
    await setup(dut)
    key   = bytes(range(0x80, 0xa0))
    nonce = bytes(range(0x40, 0x58))
    aad   = bytes([0x50, 0x51, 0x52, 0x53, 0xc0, 0xc1, 0xc2, 0xc3])
    pt    = b"AXI-Lite driven XChaCha20-Poly1305 seal test payload."
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    ct, tag, _, _ = await run_via_regs(dut, key, nonce, aad, pt, mode=0)
    assert ct == ct_exp, f"ct mismatch\n got {ct.hex()}\n exp {ct_exp.hex()}"
    assert tag == int.from_bytes(tag_exp, 'little'), "tag mismatch"
    dut._log.info("encrypt via regs OK")


@cocotb.test()
async def test_decrypt_via_regs(dut):
    """Full decrypt driven through AXI-Lite; auth_ok set and plaintext recovered."""
    await setup(dut)
    key   = bytes(range(32))
    nonce = bytes(range(100, 124))
    aad   = b"axil-hdr"
    pt    = bytes((i * 7 + 1) % 256 for i in range(50))
    ct, tag = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    out, _, auth_ok, auth_valid = await run_via_regs(
        dut, key, nonce, aad, ct, mode=1, tag_rx=tag)
    assert auth_valid == 1, "auth_valid not set"
    assert auth_ok == 1, "auth_ok should be 1"
    assert out == pt, f"plaintext mismatch\n got {out.hex()}\n exp {pt.hex()}"
    dut._log.info("decrypt via regs OK")


@cocotb.test()
async def test_decrypt_bad_tag(dut):
    """Wrong received tag → STATUS.auth_ok = 0."""
    await setup(dut)
    key   = bytes(range(5, 37))
    nonce = bytes(range(24))
    aad   = b""
    pt    = b"tamper me via the register interface"
    ct, tag = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)
    bad = bytes([tag[0] ^ 0xFF]) + tag[1:]

    _, _, auth_ok, auth_valid = await run_via_regs(
        dut, key, nonce, aad, ct, mode=1, tag_rx=bad)
    assert auth_valid == 1
    assert auth_ok == 0, "auth_ok must be 0 for bad tag"
    dut._log.info("decrypt bad tag OK")


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

def runner():
    sim = os.getenv("SIM", "icarus")
    hdl = proj_path / "hdl"
    sources = [
        hdl / "chacha20_qround.sv",
        hdl / "chacha20_core.sv",
        hdl / "hchacha20.sv",
        hdl / "chacha20_keystream.sv",
        hdl / "chacha20_keystream_pipe.sv",
        hdl / "poly1305_modmul.sv",
        hdl / "poly1305_mac.sv",
        hdl / "xor_stage.sv",
        hdl / "axis_skid.sv",
        hdl / "tag_compare.sv",
        hdl / "xchacha20_poly1305.sv",
        hdl / "xchacha20_poly1305_axil.sv",
    ]
    from cocotb_tools.runner import get_runner
    r = get_runner(sim)
    r.build(
        sources=sources,
        hdl_toplevel="xchacha20_poly1305_axil",
        always=True,
        build_args=["-Wall", "-g2012"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    r.test(
        hdl_toplevel="xchacha20_poly1305_axil",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    runner()
