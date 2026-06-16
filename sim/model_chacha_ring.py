"""
Cycle-accurate model of the interleaved ChaCha keystream ring (Increment B),
de-risking the control before RTL.  The ARX-step math is the SAME apply_step as
the verified chacha20_core; this model focuses on the RING CONTROL — fill, the
feedback loop (stage 7 -> stage 0), per-block round-count, in-order emission, and
drain for arbitrary num_blocks.

Ring: U=8 unrolled apply_step stages (one double-round); B(=U) blocks circulate.
Each cycle every populated stage advances one ARX step (PR[s-1] -> PR[s] applies
phase s-1); the block leaving PR[U-1] gets phase U-1 applied and then either loops
back to PR[0] (round_count+1) or, after 10 double-rounds, is emitted (ChaCha
final-add) and a fresh block (next counter) injected.

Verified: emitted keystream blocks == chacha20_block(counter) for each counter,
in order, exactly num_blocks of them, for num_blocks 1..40.
"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from ref_impl import rotl32, chacha20_block

MASK = 0xFFFFFFFF
U = 8                      # unrolled stages = one double-round
NDR = 10                   # double-rounds


def arx_step(a, b, c, d, st):
    """One ARX step on a 4-word group (matches chacha20_core.arx_step)."""
    if st == 0:
        a = (a + b) & MASK; d = rotl32(d ^ a, 16)
    elif st == 1:
        c = (c + d) & MASK; b = rotl32(b ^ c, 12)
    elif st == 2:
        a = (a + b) & MASK; d = rotl32(d ^ a, 8)
    else:
        c = (c + d) & MASK; b = rotl32(b ^ c, 7)
    return a, b, c, d


COL  = [(0, 4, 8, 12), (1, 5, 9, 13), (2, 6, 10, 14), (3, 7, 11, 15)]
DIAG = [(0, 5, 10, 15), (1, 6, 11, 12), (2, 7, 8, 13), (3, 4, 9, 14)]


def apply_step(w, phase):
    """Apply one ARX step (phase 0..7) to all four groups (matches RTL)."""
    w = list(w)
    st = phase & 3
    groups = COL if phase < 4 else DIAG
    for (ia, ib, ic, id_) in groups:
        a, b, c, d = arx_step(w[ia], w[ib], w[ic], w[id_], st)
        w[ia], w[ib], w[ic], w[id_] = a, b, c, d
    return w


def init_state(key, counter, nonce12):
    const = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
    k = [int.from_bytes(key[i:i+4], "little") for i in range(0, 32, 4)]
    n = [int.from_bytes(nonce12[i:i+4], "little") for i in range(0, 12, 4)]
    return const + k + [counter & MASK] + n


def run_ring(key, nonce12, start_ctr, num_blocks):
    """Simulate the ring; return (emitted_blocks_in_order, n_cycles)."""
    # Each slot: dict(state, init, ctr, rc) or None (bubble).
    PR = [None] * U
    emitted = []
    next_ctr = start_ctr
    injected = 0
    cycles = 0

    def fresh():
        nonlocal next_ctr, injected
        st = init_state(key, next_ctr, nonce12)
        slot = {"state": list(st), "init": list(st), "ctr": next_ctr, "rc": 0}
        next_ctr += 1
        injected += 1
        return slot

    # Run until all blocks emitted (and ring drained).
    while len(emitted) < num_blocks:
        cycles += 1
        new = [None] * U

        # advance PR[0..U-2] -> PR[1..U-1], applying phase = source index
        for s in range(U - 1):
            if PR[s] is not None:
                slot = PR[s]
                slot = dict(slot)
                slot["state"] = apply_step(slot["state"], s)
                new[s + 1] = slot

        # feedback from PR[U-1] (apply phase U-1), loop or emit
        inject_fresh = False
        if PR[U - 1] is not None:
            slot = dict(PR[U - 1])
            slot["state"] = apply_step(slot["state"], U - 1)
            if slot["rc"] == NDR - 1:
                # done: final-add and emit
                out = [(slot["state"][i] + slot["init"][i]) & MASK for i in range(16)]
                emitted.append((slot["ctr"], out))
                inject_fresh = True
            else:
                slot["rc"] += 1
                new[0] = slot          # loop back
        else:
            inject_fresh = True        # bubble / fill -> try to inject

        if inject_fresh and injected < num_blocks:
            new[0] = fresh()

        PR = new
        if cycles > 200 + num_blocks * 90:
            raise RuntimeError("ring did not drain")

    return emitted, cycles


def main():
    key = bytes(range(32))
    nonce12 = bytes(range(12))
    ok = True
    for nb in list(range(1, 40)) + [64, 100]:
        emitted, cyc = run_ring(key, nonce12, start_ctr=1, num_blocks=nb)
        if len(emitted) != nb:
            print(f"nb={nb}: emitted {len(emitted)} != {nb}"); ok = False; continue
        for i, (ctr, blk) in enumerate(emitted):
            exp_ctr = 1 + i
            if ctr != exp_ctr:
                print(f"nb={nb}: block {i} ctr {ctr} != {exp_ctr} (out of order)"); ok = False; break
            exp = chacha20_block(key, exp_ctr, nonce12)
            if blk != exp:
                print(f"nb={nb}: block ctr={ctr} mismatch"); ok = False; break
        else:
            cpb = cyc / nb
            print(f"nb={nb:3d}: OK  cycles={cyc:5d}  ~{cpb:5.1f} cyc/block")
    print("ALL OK" if ok else "FAILURES")


if __name__ == "__main__":
    main()
