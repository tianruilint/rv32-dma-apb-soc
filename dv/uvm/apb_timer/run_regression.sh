#!/usr/bin/env bash
# Regression for the APB timer UVM testbench (Verilator).
#   SEEDS   number of seeds per test (default 5)
#   WAITS   list of timer wait-state settings to build (default "0 2")
#   NOBUILD=1 reuses existing binaries
# Exits non-zero if any run fails. Summary: $OUT/summary.txt
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${OUT:-$ROOT/build/uvm_timer_vl}"
SEEDS="${SEEDS:-5}"
WAITS_LIST="${WAITS:-0 2}"
TESTS="timer_smoke_test timer_oneshot_test timer_periodic_test timer_race_test timer_error_test timer_random_test"

mkdir -p "$OUT/logs"
if [ "${NOBUILD:-0}" != 1 ]; then
    for w in $WAITS_LIST; do
        WAITS=$w OUT="$OUT" bash "$HERE/build_verilator.sh" > "$OUT/build_w$w.log" 2>&1 \
            || { echo "build WAITS=$w failed, see $OUT/build_w$w.log"; exit 1; }
    done
fi

pass=0; fail=0
summary="$OUT/summary.txt"; : > "$summary"
for w in $WAITS_LIST; do
    for t in $TESTS; do
        for s in $(seq 1 "$SEEDS"); do
            log="$OUT/logs/${t}_w${w}_s${s}.log"
            timeout 600 "$OUT/obj_w$w/sim" +UVM_TESTNAME="$t" +verilator+seed+"$s" \
                +UVM_NO_RELNOTES > "$log" 2>&1
            sb=$(grep -o 'cycles=.*' "$log" | head -1)
            cov=$(grep -o 'bus_cov=[0-9.]*%' "$log" | head -1)
            if grep -q 'TEST PASSED' "$log" && ! grep -qE 'UVM_(ERROR|FATAL) @|%Error' "$log"; then
                verdict=PASS; pass=$((pass+1))
            else
                verdict=FAIL; fail=$((fail+1))
            fi
            printf '%-4s %-22s waits=%s seed=%-3s %s %s\n' "$verdict" "$t" "$w" "$s" "$sb" "$cov" | tee -a "$summary"
        done
    done
done
echo "passed $pass, failed $fail" | tee -a "$summary"
[ "$fail" -eq 0 ]
