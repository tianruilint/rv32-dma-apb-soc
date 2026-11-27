# Physical implementation of the convolution accelerator

`p2_conv_accel` alone (registers, job FSM, row buffers and data path; no SoC
around it) is taken from RTL to a routed layout with
[OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts)
on Nangate45: Yosys synthesis, floorplan (40 % core utilisation), placement,
clock-tree synthesis, global and detailed routing, fill, and a final
logic-equivalence check of the routed netlist against synthesis. One run per
`LANES` value, all with the same 2.0 ns constraints
(`nangate45/constraint_2p0ns.sdc`: 0.1 ns setup uncertainty, 0.5 ns input and
output delay, 5 fF output load).

## Files

| Path | Contents |
| --- | --- |
| `pnr/nangate45/config.mk` | ORFS design config; `FLOW_VARIANT=lanes<N>` selects `LANES` |
| `pnr/nangate45/constraint_2p0ns.sdc` | constraints |
| `pnr/collect.sh` | copies the result files out of an ORFS `flow/` directory |
| `pnr/summarize.py` | rebuilds the tables below from `reports/pnr/` |
| `reports/pnr/lanes<N>/` | final metrics, final SDC, route-DRC count, LEC result and the final timing report |
| `reports/pnr/pre_cfg_fix/` | the first run, before the RTL change described below |

## Reproducing

Tools used: ORFS `cca3a7179`, OpenROAD `26Q4-518-gbc739caf43`, Yosys `0.68+`
(`a5af9d690`), built locally on WSL Ubuntu 24.04.

```bash
cd OpenROAD-flow-scripts && source env.sh && cd flow
CFG=<path-to-this-repo>/pnr/nangate45/config.mk
for n in 1 2 4 8 16; do make DESIGN_CONFIG=$CFG FLOW_VARIANT=lanes$n; done
bash <path-to-this-repo>/pnr/collect.sh "$PWD"
python3 <path-to-this-repo>/pnr/summarize.py
```

Run `make ... clean_all` for a variant first when the RTL has changed.

## Result at 2.0 ns (500 MHz)

| LANES | Multipliers | Std-cell area (µm²) | Cells | WNS at 2.0 ns | Hold WS | Route DRC | Power | LEC | Clocks per 64×32 job | Job time at 2.0 ns |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| 1 | 9 | 30,235 | 18,212 | +0.042 ns (met) | +0.015 ns | 0 | 15.6 mW | equivalent | 3,488 | 6.98 µs |
| 2 | 18 | 36,046 | 20,751 | +0.011 ns (met) | +0.012 ns | 0 | 16.6 mW | equivalent | 2,464 | 4.93 µs |
| 4 | 36 | 48,481 | 26,753 | +0.040 ns (met) | +0.013 ns | 0 | 19.0 mW | equivalent | 1,952 | 3.90 µs |
| 8 | 72 | 72,796 | 38,010 | +0.061 ns (met) | +0.022 ns | 0 | 23.9 mW | equivalent | 1,696 | 3.39 µs |
| 16 | 144 | 123,236 | 62,338 | +0.036 ns (met) | +0.021 ns | 0 | 33.6 mW | equivalent | 1,568 | 3.14 µs |

Clocks per job come from the unit testbench with a one-cycle memory model
(`CONV_PERF` in `reports/p2_soc/conv-unit-lanes<N>-seed1.log`). No clock
faster than 2.0 ns was tried, so this table says that 500 MHz closes for
every `LANES`, not what the maximum frequency is.

Going from `LANES = 4` to 16 costs 2.5 times the area for a job that is 20 %
shorter. Each 16-pixel beat has a fixed cost (load the strips, drain the
three-stage pipeline, one memory read and one memory write) that does not
shrink with more multipliers, and at `LANES = 4` that fixed part is already
larger than the `16/LANES` clocks of arithmetic. The SoC uses 4.

## The first run, and the path it found

The first run missed 2.0 ns in every configuration:

| LANES | WNS at 2.0 ns | Std-cell area (µm²) |
| ---: | ---: | ---: |
| 1 | −0.536 ns | 31,801 |
| 2 | −0.581 ns | 40,173 |
| 4 | −0.577 ns | 50,231 |
| 8 | −0.761 ns | 73,675 |
| 16 | −0.764 ns | 122,893 |

The worst path was the same in all five and it was not in the multipliers or
the adder tree. It ran from the `DIM` register to the `PSLVERR` output:
`W × H`, two 33-bit additions for the ends of the source and destination
regions, four comparisons for range and overlap, and then the error decode.
That is the check "is this configuration legal", which was evaluated
combinationally in the same cycle a START is written
(`reports/pnr/pre_cfg_fix/lanes4/6_finish.rpt`).

The inputs of that check are registers that change only on an APB write, and
an APB transfer always has a setup cycle before its access cycle. The result
is therefore now registered (`cfg_valid_q` in `p2_conv_accel.sv`). It is one
cycle old, and it is always already correct when the next transfer is
evaluated, so no behaviour changes and no test had to change. After the
change all five configurations meet 2.0 ns, and the worst path is the
register-to-register path into `cfg_valid_q` itself.

## Limits

- One corner (typical), one clock, an educational library. No IR-drop, no
  signal-integrity or multi-corner analysis.
- The block alone. Its ports see ideal 0.5 ns input and output delays, not the
  crossbar and the APB bridge.
- The row buffers are flip-flops (1,536 of them), not a memory macro.
