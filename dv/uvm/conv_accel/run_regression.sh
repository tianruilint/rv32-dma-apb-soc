#!/usr/bin/env bash
# UVM regression for the convolution accelerator (Verilator >= 5.04x).
# The APB agent is reused from dv/uvm/apb_timer.
#   UVM_HOME   IEEE 1800.2 UVM source tree (required); z3 or cvc5 on PATH
#   APB_AGENT  directory with apb_if.sv and apb_pkg.sv (default ../apb_timer)
#   SEEDS      seeds per test (default 5)
#   LANES      list of LANES builds (default "4 16")
#   NOBUILD=1  reuse existing binaries
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${OUT:-$ROOT/build/uvm_conv_vl}"
APB_AGENT="${APB_AGENT:-$HERE/../apb_timer}"
SEEDS="${SEEDS:-5}"
LANES_LIST="${LANES:-4 16}"
TESTS="conv_reg_test conv_job_test conv_random_test"
: "${UVM_HOME:?set UVM_HOME to the UVM src directory}"
[ -f "$APB_AGENT/apb_pkg.sv" ] || { echo "APB agent not found in $APB_AGENT"; exit 1; }

mkdir -p "$OUT/logs"
if [ "${NOBUILD:-0}" != 1 ]; then
    for l in $LANES_LIST; do
        verilator --binary --timing -j 0 \
            -Wno-fatal -Wno-lint -Wno-style -Wno-SYMRSVDWORD -Wno-CONSTRAINTIGN \
            --assert --coverage-user \
            +define+UVM_NO_DPI +define+UVM_REPORT_DISABLE_FILE_LINE \
            +incdir+"$UVM_HOME" +incdir+"$APB_AGENT" +incdir+"$HERE" \
            -GLANES="$l" \
            --top-module conv_tb_top --Mdir "$OUT/obj_l$l" -o sim \
            "$UVM_HOME/uvm_pkg.sv" \
            "$ROOT/rtl/soc/p2_conv_datapath.sv" "$ROOT/rtl/soc/p2_conv_accel.sv" \
            "$APB_AGENT/apb_if.sv" "$APB_AGENT/apb_pkg.sv" \
            "$HERE/conv_pkg.sv" "$HERE/conv_tb_top.sv" > "$OUT/build_l$l.log" 2>&1 \
            || { echo "build LANES=$l failed, see $OUT/build_l$l.log"; exit 1; }
    done
fi

pass=0; fail=0
summary="$OUT/summary.txt"; : > "$summary"
for l in $LANES_LIST; do
    for t in $TESTS; do
        for s in $(seq 1 "$SEEDS"); do
            log="$OUT/logs/${t}_l${l}_s${s}.log"
            # Run inside $OUT so Verilator's coverage.dat does not land in the repo.
            ( cd "$OUT" && timeout 900 "$OUT/obj_l$l/sim" +UVM_TESTNAME="$t" \
                +verilator+seed+"$s" +UVM_NO_RELNOTES ) > "$log" 2>&1
            sb=$(grep -o 'reads=.*' "$log" | head -1)
            cov=$(grep -o 'bus_cov=[0-9.]*%' "$log" | head -1)
            if grep -q 'TEST PASSED' "$log" && ! grep -qE 'UVM_(ERROR|FATAL) @|%Error' "$log"; then
                verdict=PASS; pass=$((pass+1))
            else
                verdict=FAIL; fail=$((fail+1))
            fi
            printf '%-4s %-17s lanes=%-2s seed=%-2s %s %s\n' "$verdict" "$t" "$l" "$s" "$sb" "$cov" | tee -a "$summary"
        done
    done
done
echo "passed $pass, failed $fail" | tee -a "$summary"
mkdir -p "$ROOT/reports/p2_soc" && cp "$summary" "$ROOT/reports/p2_soc/conv-uvm-summary.txt"
[ "$fail" -eq 0 ]
