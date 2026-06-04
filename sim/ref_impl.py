"""
Pure-Python reference implementations for Phase 1 verification.
All functions match RFC 8439 and draft-irtf-cfrg-xchacha-03 exactly.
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
