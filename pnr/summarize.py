#!/usr/bin/env python3
"""Print the LANES table from the saved OpenROAD-flow-scripts results.

Reads reports/pnr/lanes<N>/{6_report.json,6_final.sdc,route_drc_count.txt,
lec_result.txt}; `summarize.py pre_cfg_fix` prints the saved first run.
Cycle counts per job come from the unit-test logs
(reports/p2_soc/conv-unit-lanes<N>-seed1.log) when they are present.
"""
import json
import re
import sys
from pathlib import Path

sys.stdout.reconfigure(encoding="utf-8")
REPO = Path(__file__).resolve().parent.parent
# Optional argument: a sub-folder of reports/pnr, e.g. pre_cfg_fix.
PNR = REPO / "reports" / "pnr" / (sys.argv[1] if len(sys.argv) > 1 else "")

rows = []
for lanes in (1, 2, 4, 8, 16):
    d = PNR / f"lanes{lanes}"
    if not (d / "6_report.json").is_file():
        continue
    m = json.loads((d / "6_report.json").read_text())
    g = lambda k: m["finish__" + k]
    period = float(re.search(r"-period\s+([0-9.]+)", (d / "6_final.sdc").read_text()).group(1))
    wns = g("timing__setup__ws")
    row = {"lanes": lanes, "period": period, "wns": wns, "tns": g("timing__setup__tns"),
           "hold": g("timing__hold__ws"),
           "power_mw": g("power__total") * 1000.0,
           "area": g("design__instance__area__stdcell"),
           "cells": g("design__instance__count__stdcell"),
           "drc": int((d / "route_drc_count.txt").read_text().strip()),
           "lec": (d / "lec_result.txt").read_text().strip(), "cycles": None}
    log = REPO / f"reports/p2_soc/conv-unit-lanes{lanes}-seed1.log"
    if log.is_file():
        perf = re.search(r"CONV_PERF lanes=\d+ .* cycles=(\d+)", log.read_text(errors="replace"))
        if perf:
            row["cycles"] = int(perf.group(1))
    rows.append(row)

print("| LANES | Multipliers | Std-cell area (µm²) | Cells | WNS at 2.0 ns | Hold WS | Route DRC | Power | LEC | Clocks per 64×32 job | Job time at 2.0 ns |")
print("| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |")
for r in rows:
    lec = "equivalent" if "IDENTICAL" in r["lec"] else r["lec"]
    met = "met" if r["wns"] >= 0 else "**violated**"
    cycles = f"{r['cycles']:,}" if r["cycles"] else "-"
    # A job time is only quoted for a clock the layout actually meets.
    time = f"{r['cycles'] * r['period'] / 1000:.2f} µs" if r["cycles"] and r["wns"] >= 0 else "-"
    print(f"| {r['lanes']} | {9 * r['lanes']} | {r['area']:,.0f} | {r['cells']:,} | {r['wns']:+.3f} ns ({met}) "
          f"| {r['hold']:+.3f} ns | {r['drc']} | {r['power_mw']:.1f} mW | {lec} | {cycles} | {time} |")
