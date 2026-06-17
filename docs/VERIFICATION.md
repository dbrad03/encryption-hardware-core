# Verification

Every module is verified with [cocotb](https://www.cocotb.org/) 2.0 driving an
[Icarus Verilog](https://steveicarus.github.io/iverilog/) 13.0 simulation. Each
test file is a self-contained runner: it builds its module, runs its tests, and
emits an FST waveform to `sim/sim_build/<module>.fst`.

**Current status: 54 / 54 tests passing.**

---

## Methodology

- **Independent golden model.** [`sim/ref_impl.py`](../sim/ref_impl.py) is a
  from-scratch Python implementation of ChaCha20 and Poly1305. DUT outputs are
  compared against it rather than against the RTL's own logic, so a bug in the
  RTL cannot "agree with itself."
- **Standard test vectors.** Where the RFCs publish known-answer tests
  (RFC 8439 Appendix A, the XChaCha draft), the DUT is checked directly against
  the published bytes.
- **Adversarial cases, not just happy paths.** Tests deliberately exercise
  AXI4-Stream backpressure, partial final blocks, multi-block accumulation, and
  back-to-back operations without an intervening reset (to catch FSMs that don't
  cleanly return to IDLE).
- **Deterministic handshake.** Stream tests use a 4-step handshake
  (ReadOnly poll → FallingEdge write → RisingEdge → FallingEdge deassert) to
  avoid race conditions between the testbench and the DUT in cocotb's scheduler.
- **Shared helpers.** [`sim/tb_utils.py`](../sim/tb_utils.py) holds the reset
  routine and common handshake utilities.

---

## Test inventory

### `chacha20_qround` — 3 tests
| Test | What it checks |
|---|---|
| `test_rfc_vector` | RFC 8439 §2.1.1 quarter-round known-answer vector |
| `test_all_zero` | All-zero input (degenerate ARX behavior) |
| `test_back_to_back` | Combinational module driven on consecutive cycles |

### `chacha20_core` — 3 tests
| Test | What it checks |
|---|---|
| `test_rfc_vector` | RFC 8439 §2.3.2 full-block known-answer vector |
| `test_all_zero` | All-zero state through 20 rounds |
| `test_random` | Random states vs. Python reference |

### `hchacha20` — 3 tests
| Test | What it checks |
|---|---|
| `test_xchacha_vector` | XChaCha draft HChaCha20 known-answer vector |
| `test_random_pairs` | Random (key, nonce) pairs vs. reference |
| `test_back_to_back` | Two derivations without reset |

### `chacha20_keystream` — 5 tests
| Test | What it checks |
|---|---|
| `test_single_block_poly_key` | Pass-1 raw `block_out` (Poly1305 key) path |
| `test_two_blocks_no_backpressure` | 2-block stream, downstream always ready |
| `test_four_blocks_no_backpressure` | 4-block stream |
| `test_mid_block_backpressure` | `tready` deasserted mid-block |
| `test_inter_block_backpressure` | `tready` deasserted between blocks |

### `chacha20_keystream_pipe` — 6 tests
| Test | What it checks |
|---|---|
| `test_single_block_poly_key` | Raw block-0 Poly1305-key path plus streamed beats |
| `test_two_blocks` | 2-block stream |
| `test_four_blocks` | 4-block stream |
| `test_twenty_blocks` | Ring fill, steady state, and drain over a longer run |
| `test_mid_block_backpressure` | Output backpressure during a block |
| `test_long_stall_fifo_fill` | Long downstream stall while the internal FIFO fills |

### `poly1305_mac` — 7 tests
| Test | What it checks |
|---|---|
| `test_rfc_vector` | RFC 8439 Appendix A.5 known-answer tag |
| `test_multi_block` | 3 full blocks, multi-block accumulation |
| `test_partial_last_block` | 17-byte message (1 full + 1 partial block) |
| `test_back_to_back` | Two MACs without reset; FSM returns to IDLE |
| `test_backpressure` | 10 idle cycles between beats; tag must match no-gap result |
| `test_many_groups` | More lane groups than the simplest cases |
| `test_tail_lengths` | Multiple final-block byte counts |

### `poly1305_modmul` — 4 tests
| Test | What it checks |
|---|---|
| `test_stream_ii1` | Initiation interval 1 streaming multiply |
| `test_with_addend` | Addend path used by the MAC recombination |
| `test_with_gaps` | Valid gaps through the pipeline |
| `test_edge_values` | Edge cases including large/carry-heavy operands |

### `xor_stage` — 5 tests
| Test | What it checks |
|---|---|
| `test_single_beat_aligned` | One full 128-bit beat |
| `test_partial_last_block` | Short final beat, byte-masked output |
| `test_multi_block_aligned` | Multi-beat aligned stream |
| `test_ct_backpressure` | Downstream (ciphertext) backpressure |
| `test_ks_stall` | Keystream-side stall + DRAIN behavior |

### `tag_compare` — 4 tests
| Test | What it checks |
|---|---|
| `test_match` | Equal tags → `match = 1` |
| `test_mismatch_single_bit` | One-bit difference → `match = 0` |
| `test_mismatch_all_bits` | Fully inverted tag → `match = 0` |
| `test_back_to_back` | Consecutive compares without reset |

### `xchacha20_poly1305` — 10 tests (top-level AEAD core)
| Test | What it checks |
|---|---|
| `test_xchacha_vector` | draft-irtf-cfrg-xchacha-03 §A.3 known answer, end-to-end |
| `test_encrypt_roundtrip_random` | Random key/nonce/aad/msg vs. `ref_impl`, several sizes |
| `test_decrypt_roundtrip` | Encrypt then decrypt → plaintext, `auth_ok = 1` |
| `test_auth_fail_tag` | Flipped received-tag bit → `auth_ok = 0` |
| `test_auth_fail_ct` | Flipped ciphertext bit → `auth_ok = 0` |
| `test_aad_only_and_empty_msg` | `msg_len = 0`, non-empty AAD |
| `test_empty_aad` | `aad_len = 0`, non-empty payload |
| `test_partial_final_blocks` | Non-16-multiple AAD (13 B) and payload (37 B) padding |
| `test_output_backpressure` | `m_axis` stalled mid-message; output + tag still correct |
| `test_throughput` | 16 KiB encrypt, correct ct/tag, ~976 MB/s steady-state at 150 MHz |

### `xchacha20_poly1305_axil` — 4 tests (AXI-Lite wrapper)
| Test | What it checks |
|---|---|
| `test_register_readback` | AAD_LEN / MSG_LEN / TAG write then read back |
| `test_encrypt_via_regs` | Full encrypt driven through the register interface vs. `ref_impl` |
| `test_decrypt_via_regs` | Full decrypt; `STATUS.auth_ok` set, plaintext recovered |
| `test_decrypt_bad_tag` | Wrong received tag → `STATUS.auth_ok = 0` |

The top-level tests reuse the AEAD construction in `ref_impl.py`
(`xchacha20_poly1305_encrypt` / `_decrypt`), itself checked against the published
draft-irtf-cfrg-xchacha-03 §A.3 vector.

---

## Running

```bash
PATH=$PWD/.venv/bin:$PATH ./scripts/run_tests.sh

# a single module
cd sim && python test_poly1305.py
```

Each runner prints a cocotb summary table (`TESTS=n PASS=n FAIL=0`) and leaves a
waveform at `sim/sim_build/<module>.fst`, viewable in GTKWave:

```bash
gtkwave sim/sim_build/poly1305_mac.fst
```

---

## Not yet covered

- **Post-synthesis / gate-level simulation** — current tests are RTL-only.
- **AXI4-Lite protocol compliance** — the wrapper is exercised functionally by a
  simple master BFM, not against a formal AXI protocol checker.
- **Formal constant-time check** of `tag_compare` (currently argued
  structurally, not formally proven).
