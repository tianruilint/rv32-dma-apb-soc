#!/usr/bin/env bash
# Copy the files summarize.py reads from an ORFS run into reports/pnr/.
#   bash pnr/collect.sh ~/OpenROAD-flow-scripts/flow
set -euo pipefail
FLOW=${1:?path to ORFS flow/ directory}
REPO=$(cd "$(dirname "$0")/.." && pwd)
NAME=nangate45/p2_conv_accel
for lanes in 1 2 4 8 16; do
    v=lanes$lanes
    [ -f "$FLOW/logs/$NAME/$v/6_report.json" ] || { echo "skip $v (not finished)"; continue; }
    out=$REPO/reports/pnr/$v
    mkdir -p "$out"
    cp "$FLOW/logs/$NAME/$v/6_report.json" "$out/"
    cp "$FLOW/results/$NAME/$v/6_final.sdc" "$out/"
    wc -l < "$FLOW/reports/$NAME/$v/5_route_drc.rpt" | tr -d ' ' > "$out/route_drc_count.txt"
    tail -n 1 "$FLOW/logs/$NAME/$v/6_final_lec_check.log" | sed 's/.*\] //' > "$out/lec_result.txt"
    cp "$FLOW/reports/$NAME/$v/6_finish.rpt" "$out/"
    echo "collected $v"
done
