"""
Shared cocotb testbench utilities for xchacha20-poly1305.

AXISMonitor and AXISDriver are adapted from FPGA-GGX-Sampler / qkd_bb84_phase
axis_tb_utils.py.  The only change from the originals: tstrb → tkeep, matching
this project's AXI4-Stream port names.

Modules without AXI4-Stream (qround, core, hchacha20): use reset() and wait_done().
Modules with AXI4-Stream (keystream, top-level): use AXISDriver and AXISMonitor.
"""

import cocotb
from cocotb.clock import Clock
from cocotb.queue import Queue
from cocotb.triggers import ClockCycles, RisingEdge, FallingEdge, ReadOnly


# ---------------------------------------------------------------------------
# Minimal bus accessor (replaces cocotb_bus.bus.Bus)
# ---------------------------------------------------------------------------

class _Bus:
    """Maps signal names to DUT attributes using a {prefix}_{signal} scheme."""

    def __init__(self, dut, prefix, signals):
        self._map = {}
        for sig in signals:
            attr = f"{prefix}_{sig}" if prefix else sig
            self._map[sig] = getattr(dut, attr)

    def __getattr__(self, name):
        try:
            return self._map[name]
        except KeyError:
            raise AttributeError(name)


# ---------------------------------------------------------------------------
# AXI4-Stream monitor — adapted from GGX / QKD axis_tb_utils.py
# ---------------------------------------------------------------------------

class AXISMonitor:
    """
    Monitors AXI4-Stream handshakes and records tdata on every valid+ready beat.
    Instantiate with name='m' to watch m_axis_tdata, m_axis_tvalid, etc.
    Call start() once inside a cocotb test to launch the background coroutine.
    """
    transactions = 0

    def __init__(self, dut, name, clk, callback=None):
        self.bus = _Bus(dut, name, ['axis_tvalid', 'axis_tready', 'axis_tlast',
                                    'axis_tdata', 'axis_tkeep'])
        self.clock = clk
        self.callback = callback
        self.transactions = 0
        self.values = []

    def start(self):
        cocotb.start_soon(self._monitor_recv())

    def _recv(self, data):
        self.transactions += 1
        self.values.append(data)
        if self.callback:
            self.callback(data)

    async def _monitor_recv(self):
        rising_edge  = RisingEdge(self.clock)
        falling_edge = FallingEdge(self.clock)
        read_only    = ReadOnly()
        while True:
            await rising_edge
            await falling_edge
            await read_only
            if self.bus.axis_tvalid.value and self.bus.axis_tready.value:
                self._recv(self.bus.axis_tdata.value)


# ---------------------------------------------------------------------------
# AXI4-Stream driver — adapted from GGX / QKD axis_tb_utils.py
# ---------------------------------------------------------------------------

class AXISDriver:
    """
    Drives AXI4-Stream as either Master ('M') or Slave ('S').
    Call start() once inside a cocotb test to launch the background coroutine.

    Master transaction types:
        {"type": "write_single", "contents": {"data": <int>, "last": <0|1>}}
        {"type": "write_burst",  "contents": {"data": [<int>, ...]}}
        {"type": "pause",        "duration": <int>}   # deassert tvalid N cycles

    Slave transaction types:
        {"type": "read_single"}
        {"type": "read_burst",   "duration": <int>}
        {"type": "ready_high",   "duration": <int>}
        {"type": "pause",        "duration": <int>}   # deassert tready N cycles
    """

    def __init__(self, dut, name, clk, role="M"):
        self.bus = _Bus(dut, name, ['axis_tvalid', 'axis_tready', 'axis_tlast',
                                    'axis_tdata', 'axis_tkeep'])
        self.clock = clk
        self.role = role
        self._queue = Queue()

        if role == 'M':
            self.bus.axis_tdata.value  = 0
            self.bus.axis_tkeep.value  = 0
            self.bus.axis_tlast.value  = 0
            self.bus.axis_tvalid.value = 0
        elif role == 'S':
            self.bus.axis_tready.value = 0
        else:
            raise ValueError("role must be 'M' or 'S'")

    def start(self):
        cocotb.start_soon(self._run())

    def append(self, transaction):
        self._queue.put_nowait(transaction)

    async def _run(self):
        while True:
            value = await self._queue.get()
            await self._driver_send(value)

    async def _driver_send(self, value, sync=True):
        rising_edge  = RisingEdge(self.clock)
        falling_edge = FallingEdge(self.clock)
        read_only    = ReadOnly()

        if self.role == 'M':
            if value["type"] == "write_single":
                await falling_edge
                self.bus.axis_tdata.value  = value["contents"]["data"]
                self.bus.axis_tkeep.value  = value["contents"].get("keep", 0xFFFF)
                self.bus.axis_tlast.value  = value["contents"]["last"]
                self.bus.axis_tvalid.value = 1
                await read_only
                if not self.bus.axis_tready.value:
                    await RisingEdge(self.bus.axis_tready)
                await rising_edge

            elif value["type"] == "write_burst":
                data = value["contents"]["data"]
                keep = value["contents"].get("keep", [0xFFFF] * len(data))
                for i, (d, k) in enumerate(zip(data, keep)):
                    await falling_edge
                    self.bus.axis_tdata.value  = int(d)
                    self.bus.axis_tkeep.value  = int(k)
                    self.bus.axis_tlast.value  = int(i == len(data) - 1)
                    self.bus.axis_tvalid.value = 1
                    if not self.bus.axis_tready.value:
                        await RisingEdge(self.bus.axis_tready)
                    await rising_edge
                self.bus.axis_tvalid.value = 0
                self.bus.axis_tlast.value  = 0

            elif value["type"] == "pause":
                await falling_edge
                self.bus.axis_tvalid.value = 0
                await ClockCycles(self.clock, value.get("duration", 1))

        elif self.role == 'S':
            if value["type"] == "pause":
                await falling_edge
                self.bus.axis_tready.value = 0
                await ClockCycles(self.clock, value.get("duration", 1))

            elif value["type"] == "read_single":
                await falling_edge
                self.bus.axis_tready.value = 1
                await read_only
                if not self.bus.axis_tvalid.value:
                    await RisingEdge(self.bus.axis_tvalid)
                await rising_edge
                self.bus.axis_tready.value = 0

            elif value["type"] == "read_burst":
                for _ in range(value.get("duration", 1)):
                    await falling_edge
                    self.bus.axis_tready.value = 1
                    await read_only
                    if not self.bus.axis_tvalid.value:
                        await RisingEdge(self.bus.axis_tvalid)
                    await rising_edge
                self.bus.axis_tready.value = 0

            elif value["type"] == "ready_high":
                await falling_edge
                self.bus.axis_tready.value = 1
                await ClockCycles(self.clock, value.get("duration", 1))
                self.bus.axis_tready.value = 0


# ---------------------------------------------------------------------------
# Clock / reset helpers
# ---------------------------------------------------------------------------

async def reset(clk, rst, cycles_held: int = 5, polarity: int = 0):
    """
    Assert reset for cycles_held clock cycles then release.
    polarity=0: active-low reset (rst_n style).
    polarity=1: active-high reset.
    """
    rst.value = polarity
    await ClockCycles(clk, cycles_held)
    rst.value = not polarity
    await RisingEdge(clk)


async def wait_done(clk, done_signal, timeout_cycles: int = 300):
    """
    Spin until done_signal pulses high.  Raises if timeout_cycles elapses first.
    """
    for _ in range(timeout_cycles):
        await RisingEdge(clk)
        await ReadOnly()
        if done_signal.value == 1:
            return
    raise AssertionError(f"done never asserted within {timeout_cycles} cycles")


# ---------------------------------------------------------------------------
# ChaCha20 state packing helpers
# ---------------------------------------------------------------------------

def build_chacha20_init_state(key_bytes: bytes, counter: int,
                               nonce12_bytes: bytes) -> int:
    """
    Pack a 512-bit ChaCha20 initial state [RFC8439 §2.3].
    Returns a Python int with word 0 at the LSB (init_state[31:0]).
    """
    assert len(key_bytes) == 32,     f"key must be 32 bytes, got {len(key_bytes)}"
    assert len(nonce12_bytes) == 12, f"nonce must be 12 bytes, got {len(nonce12_bytes)}"

    CONSTANTS   = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
    key_words   = [int.from_bytes(key_bytes[i*4:(i+1)*4],    'little') for i in range(8)]
    nonce_words = [int.from_bytes(nonce12_bytes[i*4:(i+1)*4], 'little') for i in range(3)]

    words  = CONSTANTS + key_words + [counter & 0xFFFFFFFF] + nonce_words
    result = 0
    for i, w in enumerate(words):
        result |= (w & 0xFFFFFFFF) << (i * 32)
    return result


def bytes_to_sv_int(b: bytes) -> int:
    """Byte string → integer with byte 0 at LSB (matches SV [7:0] = byte 0)."""
    return int.from_bytes(b, 'little')


def sv_int_to_bytes(n: int, length: int) -> bytes:
    """Little-endian-packed SV integer → byte string."""
    return n.to_bytes(length, 'little')
