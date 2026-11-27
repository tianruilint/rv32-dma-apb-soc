#!/usr/bin/env bash
# Sanity check of the testbench itself: inject known bugs into copies of the
# timer RTL (see mutants.py) and require that the UVM tests FAIL on every
# mutant. The real RTL is never modified.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${OUT:-$ROOT/build/uvm_timer_vl}"
MD="$OUT/mutants"
names=$(python3 "$HERE/mutants.py" "$ROOT/rtl/p2_apb_timer.sv" "$MD") || exit 1

summary="$MD/summary.txt"; : > "$summary"
killed=0; survived=0
for name in $names; do
    RTL="$MD/$name.sv" TAG="mut_$name" OUT="$OUT" bash "$HERE/build_verilator.sh" \
        > "$MD/$name.build.log" 2>&1 \
        || { echo "ERROR    $name: build failed" | tee -a "$summary"; survived=$((survived+1)); continue; }
    caught=""
    for t in timer_smoke_test timer_oneshot_test timer_race_test timer_error_test timer_random_test; do
        log="$MD/${name}_$t.log"
        timeout 600 "$OUT/obj_mut_$name/sim" +UVM_TESTNAME=$t +verilator+seed+1 +UVM_NO_RELNOTES > "$log" 2>&1
        if ! grep -q 'TEST PASSED' "$log"; then
            first=$(grep -m1 -oE '\[(SB_[A-Z]+|SEQ)\].*' "$log" | cut -c1-120)
            caught="$t: $first"; break
        fi
    done
    if [ -n "$caught" ]; then
        killed=$((killed+1)); echo "KILLED   $name <- $caught" | tee -a "$summary"
    else
        survived=$((survived+1)); echo "SURVIVED $name" | tee -a "$summary"
    fi
    rm -rf "$OUT/obj_mut_$name"   # ~1 GB each
done
echo "mutants killed $killed, survived $survived" | tee -a "$summary"
[ "$survived" -eq 0 ]
