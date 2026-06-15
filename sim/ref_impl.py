"""
Pure-Python reference implementations for XChaCha20-Poly1305 verification.
All functions match RFC 8439, RFC 7539, and draft-irtf-cfrg-xchacha-03 exactly.
Used as the golden model in cocotb tests — DUT output is compared against these.
"""


def rotl32(x: int, n: int) -> int:
    return ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF


def qr(a: int, b: int, c: int, d: int):
    """RFC 8439 §2.1 quarter-round."""
    a = (a + b) & 0xFFFFFFFF; d = rotl32(d ^ a, 16)
    c = (c + d) & 0xFFFFFFFF; b = rotl32(b ^ c, 12)
    a = (a + b) & 0xFFFFFFFF; d = rotl32(d ^ a,  8)
    c = (c + d) & 0xFFFFFFFF; b = rotl32(b ^ c,  7)
    return a, b, c, d


def _double_round(state: list) -> list:
    s = list(state)
    # Column round
    s[0],s[4],s[8], s[12] = qr(s[0],s[4],s[8], s[12])
    s[1],s[5],s[9], s[13] = qr(s[1],s[5],s[9], s[13])
    s[2],s[6],s[10],s[14] = qr(s[2],s[6],s[10],s[14])
    s[3],s[7],s[11],s[15] = qr(s[3],s[7],s[11],s[15])
    # Diagonal round
    s[0],s[5],s[10],s[15] = qr(s[0],s[5],s[10],s[15])
    s[1],s[6],s[11],s[12] = qr(s[1],s[6],s[11],s[12])
    s[2],s[7],s[8], s[13] = qr(s[2],s[7],s[8], s[13])
    s[3],s[4],s[9], s[14] = qr(s[3],s[4],s[9], s[14])
    return s


def chacha20_block(key: bytes, counter: int, nonce12: bytes) -> list:
    """
    RFC 8439 §2.3 — ChaCha20 block function.
    Returns 16 output words (integers), word 0 first.
    """
    assert len(key) == 32 and len(nonce12) == 12
    CONST = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
    K = [int.from_bytes(key[i*4:(i+1)*4],    'little') for i in range(8)]
    N = [int.from_bytes(nonce12[i*4:(i+1)*4], 'little') for i in range(3)]

    init = CONST + K + [counter & 0xFFFFFFFF] + N
    work = list(init)
    for _ in range(10):
        work = _double_round(work)
    return [(work[i] + init[i]) & 0xFFFFFFFF for i in range(16)]


def chacha20_block_to_sv_int(key: bytes, counter: int, nonce12: bytes) -> int:
    """
    Same as chacha20_block but returns a single 512-bit integer
    with word 0 at the LSB — matching out_state[31:0] in the DUT.
    """
    words = chacha20_block(key, counter, nonce12)
    result = 0
    for i, w in enumerate(words):
        result |= w << (i * 32)
    return result


def chacha20_keystream_bytes(key: bytes, counter: int, nonce12: bytes,
                              n_blocks: int) -> bytes:
    """Return n_blocks × 64 bytes of ChaCha20 keystream starting at counter."""
    out = bytearray()
    for i in range(n_blocks):
        for w in chacha20_block(key, counter + i, nonce12):
            out += w.to_bytes(4, 'little')
    return bytes(out)


def hchacha20(key: bytes, nonce16: bytes) -> list:
    """
    XCHACHA §2.2 — HChaCha20 subkey derivation.
    Returns 8 output words (word 0 first): words [0:3] then [12:15]
    from the post-round state (no final addition).
    """
    assert len(key) == 32 and len(nonce16) == 16
    CONST = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
    K = [int.from_bytes(key[i*4:(i+1)*4],     'little') for i in range(8)]
    N = [int.from_bytes(nonce16[i*4:(i+1)*4], 'little') for i in range(4)]

    work = CONST + K + N     # words 12-15 are nonce, no counter slot
    for _ in range(10):
        work = _double_round(work)
    return work[0:4] + work[12:16]   # 8 words → 256-bit subkey


def hchacha20_to_sv_int(key: bytes, nonce16: bytes) -> int:
    """HChaCha20 result as a 256-bit integer, word 0 at LSB."""
    words = hchacha20(key, nonce16)
    result = 0
    for i, w in enumerate(words):
        result |= w << (i * 32)
    return result


# ---------------------------------------------------------------------------
# Poly1305 — RFC 7539 §2.5
# ---------------------------------------------------------------------------

_P = (1 << 130) - 5   # 2^130 - 5


def poly1305_clamp(r_bytes: bytes) -> bytes:
    """Apply RFC 7539 §2.5.1 clamp mask to 16-byte r."""
    assert len(r_bytes) == 16
    r = bytearray(r_bytes)
    # Clear top 4 bits of bytes 3, 7, 11, 15
    for i in (3, 7, 11, 15):
        r[i] &= 0x0F
    # Clear top 2 bits of bytes 4, 8, 12
    for i in (4, 8, 12):
        r[i] &= 0xFC
    return bytes(r)


def poly1305_mac(msg: bytes, key32: bytes) -> bytes:
    """
    RFC 7539 §2.5 Poly1305 MAC.
    key32: 32-byte Poly1305 key (first 32 bytes of ChaCha20 block at counter=0).
    Returns 16-byte authentication tag.
    """
    assert len(key32) == 32
    r = int.from_bytes(poly1305_clamp(key32[:16]), 'little')
    s = int.from_bytes(key32[16:], 'little')
    h = 0
    for i in range(0, len(msg), 16):
        block = msg[i:i + 16]
        n = int.from_bytes(block, 'little') + (1 << (8 * len(block)))
        h = (h + n) * r % _P
    h = (h + s) & ((1 << 128) - 1)
    return h.to_bytes(16, 'little')


def poly1305_tag_from_sv(msg: bytes, r_int: int, s_int: int) -> int:
    """
    Poly1305 MAC with pre-clamped r and s given as 128-bit integers
    (word 0 at LSB, matching the DUT's port packing).
    Returns the 128-bit tag as an integer (word 0 at LSB).
    """
    h = 0
    for i in range(0, len(msg), 16):
        block = msg[i:i + 16]
        n = int.from_bytes(block, 'little') + (1 << (8 * len(block)))
        h = (h + n) * r_int % _P
    return (h + s_int) & ((1 << 128) - 1)


# ---------------------------------------------------------------------------
# XChaCha20-Poly1305 AEAD — RFC 8439 §2.8 framing over the XChaCha20 cipher
# (draft-irtf-cfrg-xchacha-03 §2.3). This is the golden model for the
# top-level hdl/xchacha20_poly1305.sv core: it mirrors the exact MAC framing
# the hardware synthesizes — every Poly1305 block is a zero-padded full
# 16-byte block, so the partial-block path in poly1305_mac is never used here.
# ---------------------------------------------------------------------------


def pad16(b: bytes) -> bytes:
    """RFC 8439 §2.8 — zero-padding to the next 16-byte boundary."""
    rem = len(b) % 16
    return b'\x00' * (16 - rem) if rem else b''


def _xchacha20_subkey_nonce(key: bytes, nonce24: bytes):
    """
    XChaCha20 setup: derive the HChaCha20 subkey and the 12-byte ChaCha20
    nonce. The ChaCha20 nonce is 4 zero bytes followed by nonce[16:24]
    (draft-irtf-cfrg-xchacha-03 §2.3).
    """
    assert len(key) == 32 and len(nonce24) == 24
    subkey_words = hchacha20(key, nonce24[:16])
    subkey = b''.join(w.to_bytes(4, 'little') for w in subkey_words)
    chacha_nonce = b'\x00\x00\x00\x00' + nonce24[16:24]
    return subkey, chacha_nonce


def xchacha20_poly1305_mac_data(aad: bytes, ciphertext: bytes) -> bytes:
    """
    RFC 8439 §2.8 MAC input:
        AAD | pad16(AAD) | ciphertext | pad16(ciphertext) |
        le64(len(AAD)) | le64(len(ciphertext))
    """
    return (aad + pad16(aad) + ciphertext + pad16(ciphertext)
            + len(aad).to_bytes(8, 'little')
            + len(ciphertext).to_bytes(8, 'little'))


def xchacha20_poly1305_encrypt(key: bytes, nonce24: bytes, aad: bytes,
                               plaintext: bytes):
    """
    XChaCha20-Poly1305 seal. Returns (ciphertext, tag) with a 16-byte tag.
    """
    subkey, chacha_nonce = _xchacha20_subkey_nonce(key, nonce24)
    # Poly1305 one-time key = first 32 bytes of the counter-0 keystream block.
    poly_key = chacha20_keystream_bytes(subkey, 0, chacha_nonce, 1)[:32]
    # Payload keystream starts at counter 1.
    n_blocks = (len(plaintext) + 63) // 64
    keystream = chacha20_keystream_bytes(subkey, 1, chacha_nonce, n_blocks)
    ciphertext = bytes(p ^ k for p, k in zip(plaintext, keystream))
    tag = poly1305_mac(xchacha20_poly1305_mac_data(aad, ciphertext), poly_key)
    return ciphertext, tag


def xchacha20_poly1305_decrypt(key: bytes, nonce24: bytes, aad: bytes,
                               ciphertext: bytes, tag: bytes):
    """
    XChaCha20-Poly1305 open. Verifies the tag (constant-time-agnostic here)
    and returns the plaintext on success, or None on authentication failure.
    """
    subkey, chacha_nonce = _xchacha20_subkey_nonce(key, nonce24)
    poly_key = chacha20_keystream_bytes(subkey, 0, chacha_nonce, 1)[:32]
    expected = poly1305_mac(xchacha20_poly1305_mac_data(aad, ciphertext),
                            poly_key)
    if expected != tag:
        return None
    n_blocks = (len(ciphertext) + 63) // 64
    keystream = chacha20_keystream_bytes(subkey, 1, chacha_nonce, n_blocks)
    return bytes(c ^ k for c, k in zip(ciphertext, keystream))
