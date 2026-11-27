#!/usr/bin/env bash
# Build the APB timer UVM testbench with Verilator (>= 5.04x, --timing).
# Needs: UVM_HOME pointing at an IEEE 1800.2 UVM source tree, and an SMT
# solver (z3 or cvc5) on PATH for constrained randomization.
#   WAITS  timer PREADY wait states (default 0)
#   RTL    timer RTL file (default rtl/p2_apb_timer.sv; mutants use this)
#   TAG    output directory suffix (default w$WAITS)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${OUT:-$ROOT/build/uvm_timer_vl}"
WAITS="${WAITS:-0}"
RTL="${RTL:-$ROOT/rtl/p2_apb_timer.sv}"
TAG="${TAG:-w$WAITS}"
: "${UVM_HOME:?set UVM_HOME to the UVM src directory}"

mkdir -p "$OUT"
verilator --binary --timing -j 0 \
    -Wno-fatal -Wno-lint -Wno-style -Wno-SYMRSVDWORD -Wno-CONSTRAINTIGN \
    --assert --coverage-user \
    +define+UVM_NO_DPI +define+UVM_REPORT_DISABLE_FILE_LINE \
    +incdir+"$UVM_HOME" +incdir+"$HERE" \
    -GWAITS="$WAITS" \
    --top-module tb_top --Mdir "$OUT/obj_$TAG" -o sim \
    "$UVM_HOME/uvm_pkg.sv" \
    "$RTL" \
    "$HERE/apb_if.sv" "$HERE/apb_pkg.sv" "$HERE/timer_pkg.sv" "$HERE/tb_top.sv"
echo "built $OUT/obj_$TAG/sim"
