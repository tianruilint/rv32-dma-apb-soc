# UVM environment for the convolution accelerator

This environment reuses the APB agent written for the timer
(`dv/uvm/apb_timer/apb_if.sv`, `apb_pkg.sv`: sequence item, driver, monitor,
agent) without changing it. Only the block-specific parts are new.

```
conv_tb_top ── apb_if ── p2_conv_accel ── memory responder ── conv_ram
                 │                                              ▲
            apb_agent (reused)                                  │ back door
              ├─ sequencer ◄─ conv_reg_seq / conv_job_seq ──────┤
              ├─ driver                                         │
              └─ monitor ─► conv_scoreboard (conv_model) ───────┘
                        └─► conv_coverage
```

| File | Role |
| --- | --- |
| `conv_ram.svh` | sparse byte memory shared by the bus responder and the classes |
| `conv_model.svh` | register model and arithmetic, written from the specification |
| `conv_scoreboard.svh` | checks every transfer, every IRQ edge and every output pixel |
| `conv_coverage.svh` | register × direction, strobes, error responses, W1C patterns |
| `conv_seqs.svh` | register sequence, job sequence, combined sequence |
| `conv_tests.svh` | `conv_reg_test`, `conv_job_test`, `conv_random_test` |
| `conv_tb_top.sv` | DUT, interface, memory responder with random stalls |

## What is checked

- Read data and PSLVERR of every APB transfer, against `conv_model`.
- Every change of the interrupt pin.
- Every pixel of every completed job, recomputed by `conv_model.pixel()` from
  the input image in `conv_ram`, plus the 16 guard bytes on each side of the
  output.
- At the end of the test, that no job is still running.

The model is not cycle accurate. While a job runs it only knows "busy"; it
learns that the job has finished from the first STATUS read that shows DONE,
or from the interrupt pin when the interrupt is enabled. The sequences
therefore poll STATUS to completion before they do anything else. Exact
timing of completion against a W1C write, error responses on the memory
port and reset during a job are covered by the directed unit testbench
(`tb/soc_conv_tb.sv`), not here.

## Sequences

- `conv_reg_seq`: reset values, then 400 random reads and writes while idle
  with random byte strobes, including reserved offsets, unaligned addresses
  and addresses on both sides of the 64-byte window; then START with an
  illegal configuration and the W1C bits one at a time.
- `conv_job_seq`: 12 jobs with random size, kernel, bias, shift, ReLU and
  interrupt enable. The first four pin the corner values (H = 1 and 2,
  SHIFT = 0 and 15, every width). While a job of three or more rows is
  running, the sequence also sends a configuration write, a second START, a
  RELU_EN change, a harmless CTRL rewrite and a W1C, all of which must be
  answered as the specification says.
- `conv_all_seq`: registers, jobs, registers again.

## Running

Verilator 5.050, a UVM 1800.2 source tree and an SMT solver (z3 or cvc5):

```bash
export UVM_HOME=<uvm-1800.2-2020.3.1>/src
bash dv/uvm/conv_accel/run_regression.sh      # 3 tests × 5 seeds × LANES 4 and 16
```

## Result

30/30 runs pass (`reports/p2_soc/conv-uvm-summary.txt`).

| Test | Per run | Functional coverage per run |
| --- | --- | --- |
| `conv_reg_test` | about 440 transfers, about 200 error responses checked | bus 91.8–96.7 % |
| `conv_job_test` | 12 jobs, 2,700–3,400 pixels checked | job 94.4 % (no illegal START in this test), busy-time rules 100 % |
| `conv_random_test` | about 1,500 transfers, 12 jobs, 2,600–3,800 pixels | bus 96.7–100 %, job 100 %, busy-time rules 100 % |

The bus coverage figure is per run. Which of the byte-strobe and W1C bins a
single run misses depends on the seed.

The first run of `conv_reg_test` failed in every seed: a read of an unaligned
address returned PSLVERR together with the register's contents, where the
model, following the rule for reserved offsets, expected zero. The RTL was
changed to return zero on every error read.
