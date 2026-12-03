# xchacha_driver.py
# PYNQ Userspace Driver for the XChaCha20-Poly1305 AEAD Core
#
# Exposes seal() and open() methods over AXI-Lite register writes and AXI DMA.

import numpy as np

try:
    from pynq import MMIO, allocate
except ImportError:
    # Dummy import handling for non-board testing/linting
    pass

class XChaChaDriver:
    # Register offsets (from docs/REGISTER_MAP.md)
    OFF_CTRL     = 0x00
    OFF_STATUS   = 0x04
    OFF_KEY      = 0x08   # KEY0..KEY7 (32 bytes)
    OFF_NONCE    = 0x28   # NONCE0..NONCE5 (24 bytes)
    OFF_AAD_LEN  = 0x40
    OFF_MSG_LEN  = 0x44
    OFF_TAG      = 0x50   # TAG0..TAG3 (16 bytes)

    # CTRL register bits
    CTRL_START   = 0x1
    CTRL_DEC     = 0x2    # 0 = Encrypt (seal), 1 = Decrypt (open)

    # STATUS register bits
    STAT_DONE        = 0x1
    STAT_BUSY        = 0x2
    STAT_AUTH_OK     = 0x4
    STAT_AUTH_VALID  = 0x8

    def __init__(
        self,
        overlay,
        base_addr=0x40000000,
        span=0x10000,
        max_payload=1 << 20,
        max_aad=4096,
        reuse_buffers=True,
    ):
        """
        Initialize the driver.
        overlay: The loaded pynq.Overlay instance.
        base_addr: Base physical address of the xchacha20_poly1305_axil core.
        span: Address range of the control registers.
        """
        self.ol = overlay
        self.mmio = MMIO(base_addr, span)
        self.max_payload = max_payload
        self.max_aad = max_aad
        self.reuse_buffers = reuse_buffers
        self._in_buf = None
        self._out_buf = None
        
        # Resolve AXI DMA
        try:
            self.dma = overlay.axi_dma_0
        except AttributeError:
            raise RuntimeError("axi_dma_0 not found in overlay. Make sure build_bd.tcl completed successfully.")

    @staticmethod
    def _pad16(length):
        return ((length + 15) // 16) * 16

    def _check_lengths(self, aad_len, msg_len):
        if aad_len > self.max_aad:
            raise ValueError(
                f"AAD length {aad_len} exceeds configured maximum {self.max_aad}"
            )
        if msg_len > self.max_payload:
            raise ValueError(
                f"Payload length {msg_len} exceeds configured maximum "
                f"{self.max_payload}"
            )

    def _ensure_reusable_buffers(self, need_input, need_output):
        if need_input and self._in_buf is None:
            input_capacity = self._pad16(self.max_aad) + self._pad16(
                self.max_payload
            )
            self._in_buf = allocate(shape=(input_capacity,), dtype=np.uint8)
        if need_output and self._out_buf is None:
            self._out_buf = allocate(
                shape=(self._pad16(self.max_payload),), dtype=np.uint8
            )

    def _acquire_buffers(self, total_in_len, msg_pad_len):
        if self.reuse_buffers:
            self._ensure_reusable_buffers(
                need_input=total_in_len > 0,
                need_output=msg_pad_len > 0,
            )
            return self._in_buf, self._out_buf, False

        in_buf = (
            allocate(shape=(total_in_len,), dtype=np.uint8)
            if total_in_len > 0
            else None
        )
        out_buf = (
            allocate(shape=(msg_pad_len,), dtype=np.uint8)
            if msg_pad_len > 0
            else None
        )
        return in_buf, out_buf, True

    @staticmethod
    def _release_buffers(in_buf, out_buf, owned):
        if not owned:
            return
        if in_buf is not None:
            in_buf.close()
        if out_buf is not None:
            out_buf.close()

    def close(self):
        """Release persistent DMA buffers owned by this driver."""
        if self._in_buf is not None:
            self._in_buf.close()
            self._in_buf = None
        if self._out_buf is not None:
            self._out_buf.close()
            self._out_buf = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        self.close()

    def _write_regs_le(self, offset, data_bytes):
        """Write a byte array to consecutive 32-bit registers in little-endian format."""
        num_words = len(data_bytes) // 4
        for i in range(num_words):
            word = int.from_bytes(data_bytes[i*4:(i+1)*4], byteorder='little')
            self.mmio.write(offset + i*4, word)

    def _read_regs_le(self, offset, length_bytes):
        """Read consecutive 32-bit registers into a little-endian byte array."""
        num_words = length_bytes // 4
        data = bytearray(length_bytes)
        for i in range(num_words):
            word = self.mmio.read(offset + i*4)
            data[i*4:(i+1)*4] = word.to_bytes(4, byteorder='little')
        return bytes(data)

    def seal(self, key, nonce, plaintext, aad=b""):
        """
        Encrypt and authenticate a message.
        key: 32 bytes (256-bit)
        nonce: 24 bytes (192-bit)
        plaintext: bytes/bytearray
        aad: associated data bytes/bytearray (optional)
        
        Returns: (ciphertext, tag)
        """
        assert len(key) == 32, "Key must be exactly 32 bytes"
        assert len(nonce) == 24, "Nonce must be exactly 24 bytes"

        aad_len = len(aad)
        msg_len = len(plaintext)
        self._check_lengths(aad_len, msg_len)

        # 1. Program registers
        self._write_regs_le(self.OFF_KEY, key)
        self._write_regs_le(self.OFF_NONCE, nonce)
        self.mmio.write(self.OFF_AAD_LEN, aad_len)
        self.mmio.write(self.OFF_MSG_LEN, msg_len)

        # 2. Build the concatenated input buffer
        # Both AAD and payload segments must be 128-bit (16-byte) beat-aligned.
        aad_pad_len = self._pad16(aad_len)
        msg_pad_len = self._pad16(msg_len)
        total_in_len = aad_pad_len + msg_pad_len

        in_buf, out_buf, owned = self._acquire_buffers(
            total_in_len, msg_pad_len
        )

        if total_in_len > 0:
            in_buf[0:aad_len] = np.frombuffer(aad, dtype=np.uint8)
            if aad_pad_len > aad_len:
                in_buf[aad_len:aad_pad_len] = 0
            in_buf[aad_pad_len:aad_pad_len + msg_len] = np.frombuffer(plaintext, dtype=np.uint8)
            if msg_pad_len > msg_len:
                in_buf[aad_pad_len + msg_len:total_in_len] = 0

        # 3. Setup DMA and start the core
        # Start S2MM channel to receive ciphertext
        if msg_len > 0:
            self.dma.recvchannel.transfer(out_buf, nbytes=msg_pad_len)
            
        # Write CTRL: mode = 0 (encrypt), start = 1
        self.mmio.write(self.OFF_CTRL, self.CTRL_START)

        # Start MM2S channel to stream AAD + plaintext
        if total_in_len > 0:
            self.dma.sendchannel.transfer(in_buf, nbytes=total_in_len)

        # 4. Wait for completions
        if total_in_len > 0:
            self.dma.sendchannel.wait()
        if msg_len > 0:
            self.dma.recvchannel.wait()

        # Poll status until done is asserted
        while not (self.mmio.read(self.OFF_STATUS) & self.STAT_DONE):
            pass

        # 5. Extract output and tag
        ciphertext = bytes(out_buf[0:msg_len]) if msg_len > 0 else b""
        tag = self._read_regs_le(self.OFF_TAG, 16)

        self._release_buffers(in_buf, out_buf, owned)

        return ciphertext, tag

    def open(self, key, nonce, ciphertext, tag, aad=b""):
        """
        Decrypt and authenticate a ciphertext.
        key: 32 bytes (256-bit)
        nonce: 24 bytes (192-bit)
        ciphertext: bytes/bytearray
        tag: 16 bytes (128-bit)
        aad: associated data bytes/bytearray (optional)
        
        Returns: plaintext if authentication succeeds, else raises ValueError.
        """
        assert len(key) == 32, "Key must be exactly 32 bytes"
        assert len(nonce) == 24, "Nonce must be exactly 24 bytes"
        assert len(tag) == 16, "Tag must be exactly 16 bytes"

        aad_len = len(aad)
        msg_len = len(ciphertext)
        self._check_lengths(aad_len, msg_len)

        # 1. Program registers (including received tag to verify)
        self._write_regs_le(self.OFF_KEY, key)
        self._write_regs_le(self.OFF_NONCE, nonce)
        self._write_regs_le(self.OFF_TAG, tag)
        self.mmio.write(self.OFF_AAD_LEN, aad_len)
        self.mmio.write(self.OFF_MSG_LEN, msg_len)

        # 2. Build the concatenated input buffer
        aad_pad_len = self._pad16(aad_len)
        msg_pad_len = self._pad16(msg_len)
        total_in_len = aad_pad_len + msg_pad_len

        in_buf, out_buf, owned = self._acquire_buffers(
            total_in_len, msg_pad_len
        )

        if total_in_len > 0:
            in_buf[0:aad_len] = np.frombuffer(aad, dtype=np.uint8)
            if aad_pad_len > aad_len:
                in_buf[aad_len:aad_pad_len] = 0
            in_buf[aad_pad_len:aad_pad_len + msg_len] = np.frombuffer(ciphertext, dtype=np.uint8)
            if msg_pad_len > msg_len:
                in_buf[aad_pad_len + msg_len:total_in_len] = 0

        # 3. Setup DMA and start the core in decrypt mode
        if msg_len > 0:
            self.dma.recvchannel.transfer(out_buf, nbytes=msg_pad_len)
            
        # Write CTRL: mode = 1 (decrypt), start = 1
        self.mmio.write(self.OFF_CTRL, self.CTRL_START | self.CTRL_DEC)

        if total_in_len > 0:
            self.dma.sendchannel.transfer(in_buf, nbytes=total_in_len)

        # 4. Wait for completions
        if total_in_len > 0:
            self.dma.sendchannel.wait()
        if msg_len > 0:
            self.dma.recvchannel.wait()

        while not (self.mmio.read(self.OFF_STATUS) & self.STAT_DONE):
            pass

        # 5. Check authentication result
        status = self.mmio.read(self.OFF_STATUS)
        auth_valid = bool(status & self.STAT_AUTH_VALID)
        auth_ok = bool(status & self.STAT_AUTH_OK)

        if not (auth_valid and auth_ok):
            self._release_buffers(in_buf, out_buf, owned)
            raise ValueError("AEAD Authentication Failed: Tag mismatch!")

        # 6. Extract plaintext
        plaintext = bytes(out_buf[0:msg_len]) if msg_len > 0 else b""

        self._release_buffers(in_buf, out_buf, owned)

        return plaintext
