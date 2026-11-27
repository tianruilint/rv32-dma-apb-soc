# UVM testbench: APB timer

A UVM 1800.2 block-level environment for `rtl/p2_apb_timer.sv`. The APB
agent is generic. Only the model, scoreboard, coverage and sequences know
about the timer.

```
tb_top ── apb_if (SVA protocol checks + cover properties)
  │           │
  │      p2_apb_timer (DUT, WAITS = 0 or 2 PREADY wait states)
  │
  └─ uvm_test_top (timer_*_test)
       └─ env
            ├─ agent (apb_pkg, reusable)
            │    ├─ sqr ──► drv ──► pins
            │    └─ mon ──► item_ap (completed transfers)
            │               irq_ap  (IRQ pin changes)
            ├─ sb   timer_model + cycle-aligned checks + event covergroup
            └─ cov  bus covergroup
```

| File | Role |
|---|---|
| `apb_if.sv` | Signals, clocking blocks, 6 APB assertions, 3 cover properties |
| `apb_seq_item.svh` | One transfer (request fields + response fields), `irq_event` |
| `apb_driver.svh` | SETUP, then ACCESS until PREADY. Back-to-back transfers are allowed |
| `apb_monitor.svh` | Counts clock edges since reset and stamps each observation with the edge |
| `apb_agent.svh` | Active (sqr+drv+mon) or passive (mon only) |
| `timer_model.svh` | Reference model written from the register spec, one `step()` per edge |
| `timer_scoreboard.svh` | Advances the model to each stamp; checks PRDATA, PSLVERR, every IRQ edge |
| `timer_coverage.svh` | Register × direction, errors, strobes, CTRL modes, W1C |
| `timer_seqs.svh` | smoke, one-shot, periodic, race, error, random, all |
| `timer_tests.svh` | One test per sequence; prints `TEST PASSED/FAILED` |
| `mutants.py`, `run_mutants.sh` | Inject 5 known bugs into RTL copies; every one must fail |

## What is checked

* **Every read.** CTRL, PERIOD, COUNT and STATUS are checked against the
  model on every read, including COUNT while the timer is counting down.
* **Every PSLVERR.** Writes to COUNT, unmapped or misaligned addresses must
  return an error. Valid accesses must not.
* **Every IRQ edge, to the exact cycle.** Edges the model predicts but the
  pin never shows are reported in `check_phase`.
* **Same-edge races.** A W1C on the expiry edge must lose (PENDING stays
  set). A CTRL/PERIOD write on the expiry edge must win, and that expiry is
  dropped. `timer_race_test` sets up both cases on purpose, and the
  scoreboard counts how often each one happened.
* **APB protocol** through SVA in `apb_if`: SETUP is followed by ACCESS,
  signals are held stable during wait states, PSLVERR appears only on the
  completing cycle.

## Running

The flow uses Verilator 5.050 (`--timing`, UVM 2020.3.1 sources, z3 as the
constraint solver). The free Questa Starter licence cannot run it, because
it lacks the `svverification` feature that `randomize`/`covergroup` need.

```bash
export UVM_HOME=/path/to/uvm-1800.2-2020.3.1/src
export PATH=/path/with/z3:$PATH
SEEDS=5 bash dv/uvm/apb_timer/run_regression.sh   # 6 tests x 5 seeds x WAITS {0,2}
bash dv/uvm/apb_timer/run_mutants.sh              # every mutant must be killed
```

Making the environment work on Verilator meant changing three things in it:

* Driver outputs are NBAs on the clock edge, not clocking-block drives.
  When one transfer ends and the next begins on the same edge, PSEL is
  written twice, and only NBA order is defined.
* Covergroups use `with function sample(...)` and explicit bins. Verilator
  ignores coverpoints that refer to class members, and its automatic bins
  for a 32-bit enum made the denominator far too large.
* Sequences randomize only the free fields and then assign the fixed ones.

## Results

Verilator 5.050, 2026-11-10:

* **60/60 runs pass** (6 tests × 5 seeds × WAITS {0, 2}) with zero
  scoreboard mismatches and no assertion failures.
* `timer_random_test` reaches **100 % bus coverage and 100 % event
  coverage** on every seed. One run makes about 1,750 transfers over 8–12k
  cycles, with 190–230 error responses. In those runs, 66–112 W1C writes
  landed on an expiry edge and 39–80 configuration writes suppressed an
  expiry.
* **5/5 mutants killed:**

| Mutant | Bug injected | Caught by |
|---|---|---|
| `w1c_beats_expiry` | W1C on the expiry edge clears the new event | `timer_race_test`, IRQ edge 7 cycles late |
| `cfg_no_suppress` | CTRL/PERIOD write no longer replaces that edge's countdown | `timer_race_test`, unexpected IRQ |
| `count_writable` | COUNT write accepted without PSLVERR | `timer_error_test`, PSLVERR mismatch |
| `strb_ignored` | PERIOD ignores byte strobes | `timer_error_test`, PERIOD read-back |
| `oneshot_no_stop` | one-shot mode keeps EN set after expiry | `timer_oneshot_test`, CTRL read-back |
