#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
"""Check that the accelerator unit testbench notices deliberately broken RTL.

Each mutant is a one-line change to a copy of the RTL under build/. The unit
testbench (LANES=4, seed 1) must fail on every one of them and must pass on
the unmodified copy. Nothing in rtl/ is touched.
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/conv_mutants"
DP = "rtl/soc/p2_conv_datapath.sv"
ACC = "rtl/soc/p2_conv_accel.sv"

# name, file, original text (must occur exactly once), replacement
MUTANTS = [
    ("no_rounding", DP, "(shift == 4'd0) ? 21'sd0 : $signed(21'd1 << (shift - 4'd1))", "21'sd0"),
    ("clamp_high_126", DP, "clamped = 8'sd127;", "clamped = 8'sd126;"),
    ("clamp_low_missing", DP, "else if (shifted < -21'sd128) clamped = -8'sd128;", ""),
    ("relu_ignored", DP, "if (relu && clamped[7]) clamped = 8'sd0;", ""),
    ("kernel_mirrored", DP, "$signed(kernel[tap*8 +: 8]);", "$signed(kernel[(8-tap)*8 +: 8]);"),
    ("bias_unsigned", DP, "sum = 20'($signed(bias));", "sum = {4'd0, bias};"),
    ("logical_shift", DP, "shifted = rounded >>> shift;", "shifted = $signed($unsigned(rounded) >> shift);"),
    ("left_neighbour_lost", ACC, "2'd1: begin left = row[127:120];", "2'd1: begin left = 8'd0;"),
    ("stale_top_row_at_start", ACC,
     "prime_q <= 1'b1;\n                                    prev_q <= 512'd0;", "prime_q <= 1'b1;"),
    ("stale_fetch_buffer_at_start", ACC,
     "cur_q <= 512'd0;\n                                    next_q <= 512'd0;\n"
     "                                    state_q <= ST_RD_ADDR;",
     "cur_q <= 512'd0;\n                                    state_q <= ST_RD_ADDR;"),
    ("config_check_ignored", ACC, "cfg_valid_q <= cfg_valid_d;", "cfg_valid_q <= 1'b1;"),
    ("bottom_row_not_padded", ACC,
     "cur_q <= next_q;\n                            next_q <= 512'd0;\n                            row_q <= row_q + 8'd1;",
     "cur_q <= next_q;\n                            row_q <= row_q + 8'd1;"),
    ("fetch_one_row_too_many", ACC, "(row_q + 8'd2 < h_q) ? ST_RD_ADDR : ST_LOAD", "(row_q + 8'd2 <= h_q) ? ST_RD_ADDR : ST_LOAD"),
    ("overlap_not_checked", ACC, "(src_end <= {1'b0, dst_q} || dst_end <= {1'b0, src_q});", "1'b1;"),
    ("height_65_allowed", ACC, "h_q != 8'd0 && h_q <= 8'd64;", "h_q != 8'd0 && h_q <= 8'd65;"),
    ("src_writable_while_busy", ACC, "REG_SRC: if (!busy_q) src_q", "REG_SRC: src_q"),
    ("busy_write_no_error", ACC, "REG_KERNEL2, REG_BIAS: wr_err = busy_q;", "REG_KERNEL2, REG_BIAS: wr_err = 1'b0;"),
    ("start_reject_not_set", ACC, "start_reject_q <= 1'b1;", "start_reject_q <= 1'b0;"),
    ("relu_changes_while_busy", ACC, "else if (busy_q) wr_err = pwdata[2] != relu_q;", ""),
    ("rresp_ignored", ACC, "if (m_rresp != RESP_OKAY || m_rid != CONV_ID) begin", "if (m_rid != CONV_ID) begin"),
    ("bid_ignored", ACC, "if (m_bresp != RESP_OKAY || m_bid != CONV_ID) begin", "if (m_bresp != RESP_OKAY) begin"),
    ("irq_not_masked", ACC, "assign irq     = irq_en_q && irq_pending_q;", "assign irq     = irq_pending_q;"),
    ("cycles_free_running", ACC, "if (busy_q) cycles_q <= cycles_q + 32'd1;", "cycles_q <= cycles_q + 32'd1;"),
    ("cycles_writable", ACC, "default: wr_err = 1'b1;       // CYCLES is read-only", "default: wr_err = 1'b0;"),
    ("error_read_leaks_data", ACC, "if (psel && !pwrite && in_window && aligned) begin", "if (psel && !pwrite && in_window) begin"),
    ("w1c_beats_completion", ACC,
     "                            done_q <= 1'b1;\n                            irq_pending_q <= 1'b1;",
     "                            done_q <= !(wr && offset == REG_STATUS && pwdata[1]);\n"
     "                            irq_pending_q <= !(wr && offset == REG_STATUS && pwdata[3]);"),
    ("aw_w_not_independent", ACC, "wire w_done  = w_seen_q  || (m_wvalid && m_wready);", "wire w_done  = aw_done;"),
]


def run(name, mutation):
    work = OUT / name
    (work / "rtl/soc").mkdir(parents=True, exist_ok=True)
    for rel in (DP, ACC):
        text = (ROOT / rel).read_text()
        if mutation and mutation[0] == rel:
            if text.count(mutation[1]) != 1:
                return name, "BAD_PATTERN"
            text = text.replace(mutation[1], mutation[2])
        (work / rel).write_text(text)
    build = subprocess.run(
        ["verilator", "--binary", "--timing", "--assert", "-Wno-fatal", "-Wno-lint", "-Wno-style",
         "-j", "2", "-GLANES=4", "--top-module", "soc_conv_tb", "--Mdir", str(work / "obj"),
         str(ROOT / "rtl/soc/p2_axil_if.sv"), str(work / DP), str(work / ACC),
         str(ROOT / "tb/soc_protocol_checker.sv"), str(ROOT / "tb/soc_conv_tb.sv")],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (work / "build.log").write_text(build.stdout)
    if build.returncode != 0:
        return name, "BUILD_FAILED"
    try:
        sim = subprocess.run([str(work / "obj/Vsoc_conv_tb"), "+VECTORS=build/conv_vectors/seed1.txt",
                              "+SEED=1"], cwd=ROOT, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, timeout=600)
        output, code = sim.stdout, sim.returncode
    except subprocess.TimeoutExpired as exc:
        output, code = (exc.stdout or "") + "\nTIMEOUT\n", 124
    (work / "sim.log").write_text(output)
    passed = code == 0 and "PASS soc_conv_tb 10 groups" in output
    reason = ""
    if not passed:
        fatal = [line for line in output.splitlines() if "%Fatal" in line or "TIMEOUT" in line]
        reason = fatal[0].split("Assertion failed in ")[-1][:110] if fatal else "no PASS line"
    return name, "SURVIVED" if passed else "KILLED: " + reason


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    subprocess.run([sys.executable, "scripts/conv_model.py", "vectors", "--seed", "1", "--random", "24",
                    "--out", "build/conv_vectors/seed1.txt"], cwd=ROOT, check=True,
                   stdout=subprocess.DEVNULL)
    name, verdict = run("baseline", None)
    print(f"{name:26s} {verdict}", flush=True)
    if verdict != "SURVIVED":
        print("CONV_MUTANTS_FAIL: the unmodified RTL does not pass")
        return 1
    results = {}
    with ThreadPoolExecutor(max_workers=6) as pool:
        for name, verdict in pool.map(lambda m: run(m[0], m[1:]), MUTANTS):
            results[name] = verdict
            print(f"{name:26s} {verdict}", flush=True)
    killed = sum(v.startswith("KILLED") for v in results.values())
    (ROOT / "reports/p2_soc").mkdir(parents=True, exist_ok=True)
    (ROOT / "reports/p2_soc/conv-mutants.json").write_text(json.dumps(results, indent=2) + "\n")
    print(f"CONV_MUTANTS killed={killed}/{len(MUTANTS)}")
    return 0 if killed == len(MUTANTS) else 1


if __name__ == "__main__":
    sys.exit(main())
