# Verification

Last full run: 2026-11-16, in a Linux checkout, `bash scripts/run_release.sh`
(which runs `make verify`), exit code 0. The source files, patches and raw
outputs are tied together by hashes in
[verification-manifest.json](../reports/p2_soc/verification-manifest.json).
The run manifest records its UTC generation time and exact source/output
hashes.

## What is run

| Set | Result | Evidence |
| --- | --- | --- |
| DMA / bridge directed tests | pass | [final-verify.log](../reports/p2_soc/final-verify.log) |
| IP stress (timer, DMA, bridge × 3 seeds) | pass | [IP audit](IP_BUG_AUDIT.md), `reports/p2_soc/ip-*-seed-*.log` |
| System scenarios | 9/9: baseline, 5 delay seeds, reset during DMA, 2 interrupt scenarios | [summary.json](../reports/p2_soc/system-stress/summary.json) |
| Convolution accelerator unit tests | model self-test, APB decoder test, 15/15 runs (5 `LANES` × 3 seeds, 10 groups, 140 jobs each) | `reports/p2_soc/conv-unit-lanes*-seed*.log`, `apb-mux-test.log` |
| Convolution accelerator system scenarios | 7/7: baseline, 3 delay seeds, reset during a job, 2 interrupt scenarios | [summary.json](../reports/p2_soc/conv-system/summary.json) |
| Crossbar wiring test | pass | `reports/p2_soc/upstream-xbar-test.log` |
| Upstream bug red/green tests | each original fails for the expected reason; each patched version passes | [UPSTREAM_REGRESSION.md](UPSTREAM_REGRESSION.md) |
| CPU load/store faults | 39 unit checks + 60 full-CPU cases | [logs](../reports/upstream_regression/memfy-fault/20261116T033930Z/) |
| IRQ vs. memory fault | 2 expected failures on the old control logic; 48 cases pass after the fix | [results.json](../reports/upstream_regression/irq-fault/20261116T033941Z/results.json) |
| Upstream suites with patches | WBA 11+11, RV32I 39, RV32M 8, REPL/CoreMark 2, crossbar 32/128-bit 9+9 | [summary.json](../reports/upstream_regression/20261116T034513Z/summary.json) |
| Crossbar test-model checks | original monitor fails as expected; fixed 32/128-bit pass; 3 broken interfaces rejected | [results.json](../reports/upstream_regression/crossbar-bfm/20261116T041715Z/results.json) |
| Protocol checker self-tests | 14/14 expected outcomes: 5 accepted flows and 9 required rejections | [results.json](../reports/p2_soc/protocol-checker/20261116T033518486419Z/results.json) |
| Lint gate | every Verilator diagnostic matched to a reviewed waiver; 0 functional warnings | [WARNING_AUDIT.md](WARNING_AUDIT.md) |

Each regression run writes a new UTC-stamped folder; only the latest
complete run is kept in the repository. Red (original-source) and green
(patched) results are both inside that run.

## What the system test checks

- 256-byte DMA copy: all 64 source/destination words and the guard words,
  DMA reads/writes = 16/16, and CPU RAM traffic while the DMA is busy.
- UART output decoded from the TX pin, independently of the testbench.
- The interrupt image: each interrupt source is serviced once, IRQ deasserts, and `MRET`
  returns to the main program.
- A protocol checker on 8 bus interfaces: VALID and payload stay stable until
  READY. Responses are checked against accepted requests, including AW/W
  pairing; a response without an eligible outstanding request is rejected.
- 5 seeds of random READY / response delays on the RAM and peripheral
  ports, and a reset in the middle of a DMA transfer.

In the recorded waveforms the 256-byte copy (first DMA AR to last DMA B)
takes 226 cycles with no extra delay and 408 cycles with seed 7. These are
latency figures for this workload, not a throughput benchmark.

The checker has an explicit `check_drained` task for endpoints where
stimulus has stopped and all requests should have completed. Its self-tests
exercise that boundary. The SoC CPU still fetches at test termination, so
the final counters are not an assertion that every interface is drained
or a general proof of eventual responses.

## Convolution accelerator

Specification, test list and results:
[CONV_ACCEL_SPEC.md](CONV_ACCEL_SPEC.md), sections 8 and 9. In short:

- `scripts/conv_model.py` is the reference. The unit testbench, the UVM
  scoreboard's arithmetic and the system testbench are each checked against
  it or against an independent implementation of the same specification;
  none of them trusts the firmware's own comparison.
- The unit testbench covers arithmetic corners, padding on every edge,
  illegal configurations one field at a time, the busy rules, error
  responses on any beat, reset in four phases, and a W1C write swept across
  the completion edge.
- The system test runs the CPU, the DMA and the accelerator on the RAM port
  at the same time and checks that their beats interleaved.

Two checks are outside `make verify` because they need more time or tools:

| Check | Result | How |
| --- | --- | --- |
| Mutation | 27/27 one-line RTL mutants make the unit testbench fail | `make conv-mutants`, `reports/p2_soc/conv-mutants.json` |
| UVM | 30/30: 3 tests × 5 seeds × `LANES` 4 and 16 | `make conv-uvm`, [dv/uvm/conv_accel](../dv/uvm/conv_accel/README.md) |

The standalone crossbar wiring test gained the accelerator's routes: its
port reaches RAM and is refused at every peripheral, and the CPU reaches the
accelerator's register window.

## The IRQ/fault fix

A test with real firmware raises an external interrupt near a load/store
that receives SLVERR/DECERR. Two failures appeared on the old control logic:

- A store fault was already queued, yet the interrupt was taken first
  (`mcause=0x8000000b`, `mepc=0x24`). The correct first trap is the store
  access fault (`mcause=7`, `mepc=0x20`, `mtval=0x00100020`).
- Between popping the exception FIFO and committing the MSTATUS write there
  was a one-cycle window in which the pending IRQ could re-enter and
  overwrite the trap state.

The fix extends `friscv_control_retirement.patch`: a queued older fault is
taken first, and no async trap is taken while the MSTATUS write is
committing. The IRQ stays pending and is delivered after the fault
handler's `MRET`.

The regression has 48 cases: pipeline 0/1 × load/store × SLVERR/DECERR ×
direct/vector `mtvec` × IRQ arriving 0/3/6 cycles early. Each case checks:
- `mcause`, `mepc` and `mtval` of the first trap
- no early retirement of younger instructions
- that the fault handler and then the IRQ handler each run once
- that the main program resumes

## Reproduce

```bash
git submodule update --init --recursive
bash scripts/run_release.sh
python3 scripts/record_verification.py --check   # re-check hashes only, no simulation
```

Any unexpected failure stops the run. Red tests must fail with their specific
expected message; an unrelated failure counts as an error.

## Not covered

- No error injection into the DMA during system tests (it is covered at unit
  level).
- No firmware recovery after a RAM error.
- Other crossbar configurations (full AXI, CDC).
- Formal proof, FPGA, and synthesis/timing of the SoC. The convolution
  accelerator alone has a routed layout ([pnr/README.md](../pnr/README.md)).
- Error responses to the accelerator inside the SoC (covered at unit level).
