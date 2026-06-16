#!/usr/bin/env bash
# Run the full cocotb regression and exit non-zero if any test fails or errors.
#
# Local use:  source .venv/bin/activate && ./scripts/run_tests.sh
# CI use:     cocotb installed system-wide; iverilog on PATH.
#
# Each runner prints a "TESTS=n PASS=n FAIL=n SKIP=n" summary; a missing summary
# means the build/elaboration failed, which we treat as a failure.
set -uo pipefail
cd "$(dirname "$0")/../sim"

tests=(
    test_chacha20_qround
    test_chacha20_core
    test_hchacha20
    test_chacha20_keystream
    test_chacha20_keystream_pipe
    test_poly1305
    test_poly1305_modmul
    test_xor_stage
    test_tag_compare
    test_xchacha20_poly1305
    test_xchacha20_poly1305_axil
)

rc=0
echo "=== cocotb regression (SIM=${SIM:-icarus}) ==="
for t in "${tests[@]}"; do
    out=$(python "$t.py" 2>&1) || true
    summary=$(grep -oE "TESTS=[0-9]+ PASS=[0-9]+ FAIL=[0-9]+ SKIP=[0-9]+" <<<"$out" | tail -1)
    if [[ -z "$summary" ]]; then
        echo "FAIL  $t  (no results — build/elaboration error)"
        tail -n 30 <<<"$out"
        rc=1
        continue
    fi
    fails=$(grep -oE "FAIL=[0-9]+" <<<"$summary" | grep -oE "[0-9]+")
    if [[ "$fails" == "0" ]]; then
        echo "ok    $t  ($summary)"
    else
        echo "FAIL  $t  ($summary)"
        rc=1
    fi
done

echo "=== regression $([[ $rc -eq 0 ]] && echo PASSED || echo FAILED) ==="
exit $rc
