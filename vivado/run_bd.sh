#!/usr/bin/env bash
# run_bd.sh — run the Vivado block design, synthesis, and implementation flow.
#
#   ./run_bd.sh                       # default part xc7z020clg400-1 (Zybo Z7-20), clock 150 MHz
#   FCLK_MHZ=100 ./run_bd.sh          # run at 100 MHz clock
#   XPART=xc7z010clg400-1 ./run_bd.sh # override the target part
#
# Requires `vivado` on PATH (tested with Vivado 2025.1). Reports land in
# vivado/reports_bd/; logs (vivado_bd.log/.jou) and checkpoints are gitignored.
set -euo pipefail
cd "$(dirname "$0")"

export XPART="${XPART:-xc7z020clg400-1}"
export FCLK_MHZ="${FCLK_MHZ:-150.000000}"

echo "=========================================================="
echo " Launching Vivado Block Design implementation"
echo "   Target Part:  $XPART"
echo "   Target Clock: $FCLK_MHZ MHz"
echo "=========================================================="

vivado -mode batch -source build_bd.tcl -log vivado_bd.log -journal vivado_bd.jou -notrace
