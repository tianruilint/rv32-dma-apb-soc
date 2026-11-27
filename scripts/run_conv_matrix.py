#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
"""Run the convolution-accelerator firmware on the SoC under bus delay, reset and IRQ scenarios."""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "reports/p2_soc/conv-system"
# name, RAM stall seed, reset during the job, interrupt-driven firmware
SCENARIOS = [("baseline", 0, False, False), ("seed1", 1, False, False),
             ("seed7", 7, False, False), ("seed23", 23, False, False),
             ("reset_during_conv", 7, True, False),
             ("irq_baseline", 0, False, True), ("irq_seed7", 7, False, True)]
FIELDS = ("cycles", "lanes", "sw_cycles", "hw_cycles", "accel_cycles", "accel_cycles_job1")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    results = []
    for name, seed, restart, irq in SCENARIOS:
        firmware = "p2_conv_irq_demo" if irq else "p2_conv_demo"
        command = [str(ROOT / "build/p2_conv_soc_obj/Vsoc_conv_system_test"),
                   f"+PROGRAM_HEX=build/p2_soc_fw/{firmware}.mem",
                   f"+RAM_STALL_SEED={seed}",
                   "+CONV_INPUT=build/conv_vectors/conv_input.mem",
                   "+CONV_EXPECT0=build/conv_vectors/conv_expected0.mem",
                   "+CONV_EXPECT1=build/conv_vectors/conv_expected1.mem"]
        if irq:
            command.append("+IRQ_MODE")
        if restart:
            command.append("+RESET_DURING_CONV")
        log = OUT / f"{name}.log"
        with log.open("w") as stream:
            try:
                code = subprocess.run(command, cwd=ROOT, stdout=stream,
                                      stderr=subprocess.STDOUT, timeout=900).returncode
            except subprocess.TimeoutExpired:
                code = 124
                stream.write("SYSTEM_RUNNER_TIMEOUT 900 seconds\n")
        content = log.read_text(errors="replace")
        marker = next((line for line in content.splitlines()
                       if line.startswith("SOC_CONV_PASS")), "")
        errors = re.findall(r"%Fatal|%Error|FATAL:|Assertion failed|SYSTEM_RUNNER_TIMEOUT", content)
        passed = (code == 0 and not errors and bool(marker) and
                  (not restart or "SOC_RESET_DURING_CONV" in content) and
                  (not irq or "SOC_CONV_IRQ_PASS" in content))
        row = {"name": name, "seed": seed, "reset_during_conv": restart, "irq_mode": irq,
               "exit_code": code, "passed": passed, "log": str(log.relative_to(ROOT)),
               "error_markers": len(errors)}
        for field in FIELDS:
            found = re.search(rf"\b{field}=(\d+)", marker)
            if found:
                row[field] = int(found.group(1))
        results.append(row)
        print(f"CONV_SCENARIO {name} {'PASS' if passed else 'FAIL'} exit={code}", flush=True)
    (OUT / "summary.json").write_text(json.dumps(results, indent=2) + "\n")
    if not all(item["passed"] for item in results):
        return 1
    base = results[0]
    print(f"CONV_SPEEDUP lanes={base['lanes']} sw_cycles={base['sw_cycles']} "
          f"hw_cycles={base['hw_cycles']} accel_cycles={base['accel_cycles']} "
          f"end_to_end={base['sw_cycles'] / base['hw_cycles']:.1f}x "
          f"job_only={base['sw_cycles'] / base['accel_cycles']:.1f}x", flush=True)
    print(f"CONV_MATRIX_PASS {len(results)}/{len(results)}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
