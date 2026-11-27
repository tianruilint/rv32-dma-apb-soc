"""Write mutated copies of the timer RTL (literal one-line substitutions).

usage: python3 mutants.py <rtl.sv> <out_dir>   -> prints one mutant name per line
Each mutant is a bug a reviewer could plausibly miss; the UVM regression
must fail on every one of them.
"""
import pathlib, sys

MUTANTS = {
    # a W1C on the expiry edge wipes the new event (spec: expiry wins)
    "w1c_beats_expiry": (
        "pending_next = (pending_reg && !clear_pending) || event_now;",
        "pending_next = (pending_reg || event_now) && !clear_pending;"),
    # a CTRL/PERIOD write no longer replaces that edge's countdown
    "cfg_no_suppress": (
        "if (!config_write && enable_reg && period_reg != 0 && count_reg != 0) begin",
        "if (enable_reg && period_reg != 0 && count_reg != 0) begin"),
    # COUNT accepts writes silently instead of PSLVERR
    "count_writable": (
        "assign valid_write = paddr == BASE_ADDR ||",
        "assign valid_write = paddr == BASE_ADDR+32'd8 || paddr == BASE_ADDR ||"),
    # PERIOD ignores byte strobes
    "strb_ignored": (
        "if (pstrb[i]) period_merged[8*i +: 8] = pwdata[8*i +: 8];",
        "period_merged[8*i +: 8] = pwdata[8*i +: 8];"),
    # one-shot keeps running after expiry
    "oneshot_no_stop": (
        "                enable_next = 1'b0;\n",
        ""),
}

src = pathlib.Path(sys.argv[1]).read_text()
out = pathlib.Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
for name, (old, new) in MUTANTS.items():
    if src.count(old) != 1:
        sys.exit(f"mutant {name}: pattern found {src.count(old)} times")
    (out / f"{name}.sv").write_text(src.replace(old, new))
    print(name)
