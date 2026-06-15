#!/usr/bin/env bash
# run.sh — run the scripted OOC synthesis + implementation flow.
#
#   ./run.sh                       # default part xc7z020clg400-1 (Zybo Z7-20)
#   XPART=xc7z010clg400-1 ./run.sh # override the target part
#
# Requires `vivado` on PATH (tested with Vivado 2025.1). Reports land in
# vivado/reports/; logs (vivado.log/.jou) and checkpoints (*.dcp) are gitignored.
set -euo pipefail
cd "$(dirname "$0")"

export XPART="${XPART:-xc7z020clg400-1}"

vivado -mode batch -source build.tcl -log vivado.log -journal vivado.jou -notrace
