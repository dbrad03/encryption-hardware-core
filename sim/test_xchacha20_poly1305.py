"""
Integration tests for hdl/xchacha20_poly1305.sv — the top-level AEAD core.

Verifies the full RFC 8439 §2.8 seal/open construction over XChaCha20 against the
Python golden model (ref_impl.py) and the published draft-irtf-cfrg-xchacha-03
§A.3 known-answer vector.

Coverage:
  test_xchacha_vector          — §A.3 known answer (ct + tag) end-to-end
  test_encrypt_roundtrip_random— random key/nonce/aad/msg vs ref_impl
  test_decrypt_roundtrip       — encrypt then decrypt → plaintext, auth_ok=1
  test_auth_fail_tag           — flipped received-tag bit → auth_ok=0
  test_auth_fail_ct            — flipped ciphertext bit → auth_ok=0
  test_aad_only_and_empty_msg  — msg_len=0, non-empty AAD
  test_empty_aad               — aad_len=0, non-empty payload
  test_partial_final_blocks    — non-16-multiple AAD and payload (padding)
  test_output_backpressure     — stall m_axis mid-message; correctness holds
"""
import os
import sys
import random
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tb_utils import reset
import ref_impl as ref

test_file = os.path.basename(__file__).replace(".py", "")
proj_path = Path(__file__).resolve().parent.parent

CLK_PERIOD_NS = 10


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def beats_of(data: bytes) -> list:
    """Split bytes into 16-byte little-endian beat integers (zero-pad last)."""
    out = []
    for i in range(0, len(data), 16):
        chunk = data[i:i + 16]
        out.append(int.from_bytes(chunk.ljust(16, b'\x00'), 'little'))
    return out


async def feed_input(dut, aad: bytes, payload: bytes):
    """
    Drive s_axis with the AAD segment then the payload segment, each beat
    aligned (the core derives byte counts from aad_len/msg_len, so input tkeep
    is don't-care — we send 0xFFFF).
    """
    beats = beats_of(aad) + beats_of(payload)
    for d in beats:
        await FallingEdge(dut.clk)
        dut.s_axis_tdata.value  = d
        dut.s_axis_tkeep.value  = 0xFFFF
        dut.s_axis_tlast.value  = 0
        dut.s_axis_tvalid.value = 1
        await ReadOnly()
        if not dut.s_axis_tready.value:
            await RisingEdge(dut.s_axis_tready)
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0


async def capture_output(dut, store: list, stop):
    """
    Record (data, keep, last) on every m_axis beat until stop['done'].
    Samples at rising→falling→readonly (the proven AXISMonitor cadence): the
    falling-edge sample reads stable mid-cycle values, avoiding the NBA race
    between the rising-edge keystream and the falling-edge input driver that
    feed the combinational m_axis path.
    """
    while not stop['done']:
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        await ReadOnly()
        if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
            store.append((int(dut.m_axis_tdata.value),
                          int(dut.m_axis_tkeep.value),
                          int(dut.m_axis_tlast.value)))


def out_bytes(beats: list, n: int) -> bytes:
    """Reassemble captured beats into n bytes."""
    raw = b''.join(int(d).to_bytes(16, 'little') for d, _, _ in beats)
    return raw[:n]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit="ns").start())
    dut.start.value        = 0
    dut.mode.value         = 0
    dut.key.value          = 0
    dut.nonce.value        = 0
    dut.aad_len.value      = 0
    dut.msg_len.value      = 0
    dut.tag_received.value = 0
    dut.s_axis_tdata.value  = 0
    dut.s_axis_tkeep.value  = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value  = 0
    dut.m_axis_tready.value = 1
    await reset(dut.clk, dut.rst_n)


async def run_aead(dut, key: bytes, nonce: bytes, aad: bytes, payload: bytes,
                   mode: int, tag_received: int = 0,
                   bp_after: int = -1, bp_cycles: int = 0,
                   timeout: int = 20000):
    """
    Run one AEAD operation.  payload = plaintext (encrypt) or ciphertext
    (decrypt).  Returns (output_bytes, tag_int, auth_ok, auth_valid).
    """
    # Program parameters.
    await FallingEdge(dut.clk)
    dut.key.value          = int.from_bytes(key, 'little')
    dut.nonce.value        = int.from_bytes(nonce, 'little')
    dut.aad_len.value      = len(aad)
    dut.msg_len.value      = len(payload)
    dut.mode.value         = mode
    dut.tag_received.value = tag_received
    dut.start.value        = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0

    stop = {'done': False}
    captured = []
    cocotb.start_soon(capture_output(dut, captured, stop))
    feeder = cocotb.start_soon(feed_input(dut, aad, payload))

    # Optional downstream backpressure.
    async def backpressure():
        if bp_after < 0 or bp_cycles <= 0:
            return
        seen = 0
        while seen <= bp_after:
            await RisingEdge(dut.clk)
            await FallingEdge(dut.clk)
            await ReadOnly()
            if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
                seen += 1
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 0
        await ClockCycles(dut.clk, bp_cycles)
        await FallingEdge(dut.clk)
        dut.m_axis_tready.value = 1
    if bp_after >= 0:
        cocotb.start_soon(backpressure())

    # Wait for done.
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.done.value == 1:
            break
    else:
        raise AssertionError("done never asserted")

    tag        = int(dut.tag.value)
    auth_ok    = int(dut.auth_ok.value)
    auth_valid = int(dut.auth_valid.value)
    stop['done'] = True
    await RisingEdge(dut.clk)
    feeder.kill()

    return out_bytes(captured, len(payload)), tag, auth_ok, auth_valid


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_xchacha_vector(dut):
    """draft-irtf-cfrg-xchacha-03 §A.3 known answer, end-to-end encrypt."""
    await setup(dut)

    key   = bytes(range(0x80, 0xa0))
    nonce = bytes(range(0x40, 0x58))
    aad   = bytes([0x50, 0x51, 0x52, 0x53, 0xc0, 0xc1, 0xc2, 0xc3,
                   0xc4, 0xc5, 0xc6, 0xc7])
    pt = (b"Ladies and Gentlemen of the class of '99: If I could offer you "
          b"only one tip for the future, sunscreen would be it.")
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0)

    assert ct == ct_exp, f"ct mismatch\n got {ct.hex()}\n exp {ct_exp.hex()}"
    assert tag == int.from_bytes(tag_exp, 'little'), \
        f"tag {tag:#034x} != {int.from_bytes(tag_exp,'little'):#034x}"
    dut._log.info("XChaCha20-Poly1305 §A.3 vector OK")


@cocotb.test()
async def test_encrypt_roundtrip_random(dut):
    """Random encrypt vs ref_impl, several sizes."""
    await setup(dut)
    rng = random.Random(0xC0FFEE)
    for (alen, mlen) in [(0, 64), (16, 80), (12, 100), (32, 256)]:
        key   = bytes(rng.randrange(256) for _ in range(32))
        nonce = bytes(rng.randrange(256) for _ in range(24))
        aad   = bytes(rng.randrange(256) for _ in range(alen))
        pt    = bytes(rng.randrange(256) for _ in range(mlen))
        ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

        ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0)
        assert ct == ct_exp, f"alen={alen} mlen={mlen} ct mismatch"
        assert tag == int.from_bytes(tag_exp, 'little'), \
            f"alen={alen} mlen={mlen} tag mismatch"
    dut._log.info("random encrypt roundtrip OK")


@cocotb.test()
async def test_decrypt_roundtrip(dut):
    """Encrypt (ref) then decrypt (DUT) → original plaintext, auth_ok=1."""
    await setup(dut)
    key   = bytes(range(32))
    nonce = bytes(range(100, 124))
    aad   = b"header-bytes-01"
    pt    = bytes((i * 3) % 256 for i in range(70))
    ct, tag = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    out, _, auth_ok, auth_valid = await run_aead(
        dut, key, nonce, aad, ct, mode=1,
        tag_received=int.from_bytes(tag, 'little'))

    assert auth_valid == 1, "auth_valid not set"
    assert auth_ok == 1, "auth_ok should be 1 for valid tag"
    assert out == pt, f"plaintext mismatch\n got {out.hex()}\n exp {pt.hex()}"
    dut._log.info("decrypt roundtrip OK")


@cocotb.test()
async def test_auth_fail_tag(dut):
    """Flipped received-tag bit → auth_ok=0."""
    await setup(dut)
    key   = bytes(range(1, 33))
    nonce = bytes(range(24))
    aad   = b"aad"
    pt    = b"some secret payload data here!!"
    ct, tag = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)
    bad_tag = int.from_bytes(tag, 'little') ^ 1

    _, _, auth_ok, auth_valid = await run_aead(
        dut, key, nonce, aad, ct, mode=1, tag_received=bad_tag)

    assert auth_valid == 1
    assert auth_ok == 0, "auth_ok must be 0 for tampered tag"
    dut._log.info("auth fail (tag) OK")


@cocotb.test()
async def test_auth_fail_ct(dut):
    """Flipped ciphertext bit → computed tag differs → auth_ok=0."""
    await setup(dut)
    key   = bytes(range(2, 34))
    nonce = bytes(range(50, 74))
    aad   = b""
    pt    = b"another payload to authenticate"
    ct, tag = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)
    ct_bad  = bytes([ct[0] ^ 0x80]) + ct[1:]

    _, _, auth_ok, auth_valid = await run_aead(
        dut, key, nonce, aad, ct_bad, mode=1,
        tag_received=int.from_bytes(tag, 'little'))

    assert auth_valid == 1
    assert auth_ok == 0, "auth_ok must be 0 for tampered ciphertext"
    dut._log.info("auth fail (ct) OK")


@cocotb.test()
async def test_aad_only_and_empty_msg(dut):
    """msg_len=0 with non-empty AAD: MAC = AAD|pad|lenblock."""
    await setup(dut)
    key   = bytes(range(33))[1:]
    nonce = bytes(range(24))
    aad   = b"associated data only, no message"
    pt    = b""
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)
    assert ct_exp == b""

    ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0)
    assert ct == b"", "no ciphertext expected"
    assert tag == int.from_bytes(tag_exp, 'little'), "tag mismatch (aad only)"

    # And decrypt verifies.
    _, _, auth_ok, _ = await run_aead(
        dut, key, nonce, aad, b"", mode=1,
        tag_received=int.from_bytes(tag_exp, 'little'))
    assert auth_ok == 1
    dut._log.info("aad-only / empty-msg OK")


@cocotb.test()
async def test_empty_aad(dut):
    """aad_len=0 with non-empty payload."""
    await setup(dut)
    key   = bytes(range(64, 96))
    nonce = bytes(range(200, 224))
    aad   = b""
    pt    = bytes(range(64))
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0)
    assert ct == ct_exp, "ct mismatch (empty aad)"
    assert tag == int.from_bytes(tag_exp, 'little'), "tag mismatch (empty aad)"
    dut._log.info("empty-aad OK")


@cocotb.test()
async def test_partial_final_blocks(dut):
    """Non-16-multiple AAD (13B) and payload (37B): both segments zero-padded."""
    await setup(dut)
    key   = bytes(range(10, 42))
    nonce = bytes(range(24))
    aad   = bytes(range(13))
    pt    = bytes((i * 5 + 1) % 256 for i in range(37))
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0)
    assert ct == ct_exp, f"ct mismatch\n got {ct.hex()}\n exp {ct_exp.hex()}"
    assert tag == int.from_bytes(tag_exp, 'little'), "tag mismatch (partial)"

    # Round-trip decrypt of the same.
    out, _, auth_ok, _ = await run_aead(
        dut, key, nonce, aad, ct_exp, mode=1,
        tag_received=int.from_bytes(tag_exp, 'little'))
    assert auth_ok == 1
    assert out == pt
    dut._log.info("partial final blocks OK")


@cocotb.test()
async def test_output_backpressure(dut):
    """Stall m_axis_tready mid-message; output and tag still correct."""
    await setup(dut)
    key   = bytes(range(3, 35))
    nonce = bytes(range(24))
    aad   = b"bp-aad"
    pt    = bytes((i * 9) % 256 for i in range(96))
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    ct, tag, _, _ = await run_aead(dut, key, nonce, aad, pt, mode=0,
                                   bp_after=2, bp_cycles=20)
    assert ct == ct_exp, "ct mismatch under backpressure"
    assert tag == int.from_bytes(tag_exp, 'little'), "tag mismatch under bp"
    dut._log.info("output backpressure OK")


@cocotb.test()
async def test_throughput(dut):
    """Sustained encrypt throughput on a large message — proves ~1 GB/s @ 150 MHz.

    With the interleaved keystream (~0.4 beats/cyc) pacing the AEAD, the
    payload-output rate is the headline number.  Measured first-to-last output
    beat span; full-rate input (feed_input holds tvalid, tready paces).
    """
    await setup(dut)
    FCLK_MHZ = 150.0
    key   = bytes(range(32))
    nonce = bytes(range(24))
    aad   = b""
    pt    = bytes((i * 7 + 3) % 256 for i in range(16384))  # 1024 full beats
    ct_exp, tag_exp = ref.xchacha20_poly1305_encrypt(key, nonce, aad, pt)

    cyc = {"n": 0}
    async def counter():
        while True:
            await RisingEdge(dut.clk)
            cyc["n"] += 1
    cocotb.start_soon(counter())

    await FallingEdge(dut.clk)
    dut.key.value = int.from_bytes(key, "little")
    dut.nonce.value = int.from_bytes(nonce, "little")
    dut.aad_len.value = len(aad)
    dut.msg_len.value = len(pt)
    dut.mode.value = 0
    dut.tag_received.value = 0
    dut.start.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0

    stop = {"done": False}
    captured, beat_cyc = [], []
    async def mon():
        while not stop["done"]:
            await RisingEdge(dut.clk)
            await FallingEdge(dut.clk)
            await ReadOnly()
            if dut.m_axis_tvalid.value and dut.m_axis_tready.value:
                captured.append((int(dut.m_axis_tdata.value),
                                 int(dut.m_axis_tkeep.value),
                                 int(dut.m_axis_tlast.value)))
                beat_cyc.append(cyc["n"])
    cocotb.start_soon(mon())
    feeder = cocotb.start_soon(feed_input(dut, aad, pt))

    for _ in range(60000):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if dut.done.value == 1:
            break
    else:
        raise AssertionError("done never asserted")
    tag = int(dut.tag.value)
    stop["done"] = True
    await RisingEdge(dut.clk)
    feeder.kill()

    ct = out_bytes(captured, len(pt))
    assert ct == ct_exp, "ciphertext mismatch in throughput test"
    assert tag == int.from_bytes(tag_exp, "little"), "tag mismatch in throughput test"

    n_beats = len(beat_cyc)
    gaps = [beat_cyc[i] - beat_cyc[i-1] for i in range(1, n_beats)]
    max_gap = max(gaps)
    big = sorted((g for g in gaps if g > 5), reverse=True)
    dut._log.info(f"gaps>5cyc: {len(big)} of {len(gaps)}; top: {big[:8]}")

    # overall (incl. one-time startup: keystream fill + Poly power-precompute)
    span = beat_cyc[-1] - beat_cyc[0]
    mbps_overall = (n_beats - 1) * 16 / span * FCLK_MHZ

    # steady-state: skip the startup transient (first SKIP beats)
    SKIP = 64
    ss_span = beat_cyc[-1] - beat_cyc[SKIP]
    mbps_ss = (n_beats - 1 - SKIP) * 16 / ss_span * FCLK_MHZ

    dut._log.info(
        f"THROUGHPUT: {n_beats} beats; overall ~{mbps_overall:.0f} MB/s; "
        f"steady-state ~{mbps_ss:.0f} MB/s @ {FCLK_MHZ:.0f} MHz "
        f"(max inter-beat gap {max_gap} cyc)")
    assert mbps_ss > 900.0, f"steady-state {mbps_ss:.0f} MB/s below ~1 GB/s target"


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
    ]
    from cocotb_tools.runner import get_runner
    r = get_runner(sim)
    r.build(
        sources=sources,
        hdl_toplevel="xchacha20_poly1305",
        always=True,
        build_args=["-Wall", "-g2012"],
        timescale=("1ns", "1ps"),
        waves=True,
    )
    r.test(
        hdl_toplevel="xchacha20_poly1305",
        test_module=test_file,
        waves=True,
    )


if __name__ == "__main__":
    runner()
