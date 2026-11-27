# 3×3 Convolution Accelerator — Specification

Implemented and verified on 2026-11-11. Sections 1–7 specify the block;
section 8 lists what is tested, section 9 gives the measured results.

## 1. Purpose

Add one data-path block to the SoC: a memory-to-memory int8 3×3 convolution
engine. The CPU programs it through APB registers; the engine reads the input
image from RAM and writes the result back through its own crossbar port.

What it adds to the project that is not there today:

- a pipelined arithmetic data path (multipliers, adder tree, rounding,
  saturation), where the existing blocks are bus and control logic;
- a measured hardware-vs-software number (same convolution in C on the RV32IM
  core);
- a second APB slave, so the APB side becomes a real multi-slave bus;
- a block small enough to place and route, which the SoC has no results for.

It is called a convolution accelerator. It is not an NPU: one layer type,
one channel, no scheduler, no activation other than ReLU.

## 2. Function

Input: `H` rows × `W` columns of signed 8-bit pixels, row-major, at `SRC`.
Output: `H` × `W` signed 8-bit pixels at `DST` ("same" size, zero padding).

For every output pixel `(y, x)`:

```
acc = BIAS + Σ(i=0..2) Σ(j=0..2)  K[3*i+j] * in(y+i-1, x+j-1)   // in() = 0 outside the image
r   = SHIFT == 0 ? acc : (acc + (1 << (SHIFT-1))) >>> SHIFT      // round half up, arithmetic shift
out = clamp(r, -128, 127)
if (RELU_EN && out < 0) out = 0
```

This is cross-correlation (no kernel flip), the convention used by CNN
frameworks.

Bit widths: pixel and weight are signed 8-bit, each product signed 16-bit,
the sum of nine products fits signed 19-bit, `BIAS` is signed 16-bit, so
`acc` is carried as signed 20-bit and cannot overflow.

Limits:

| Parameter | Legal values |
| --- | --- |
| `W` | 16, 32, 48, 64 (a whole number of 128-bit beats per row) |
| `H` | 1 – 64 |
| `SHIFT` | 0 – 15 |
| `SRC`, `DST` | 16-byte aligned, `W*H` bytes inside the first 1 MiB, non-overlapping |

## 3. Where it sits in the SoC

The 4×4 crossbar has no free target port, but initiator port 3 is idle and
the APB bridge fronts only the timer. So:

| Item | Today | With the accelerator |
| --- | --- | --- |
| Crossbar initiator 3 (ID mask `0x40`) | tied idle, `MST3_ROUTES = 4'b0000` | accelerator memory port, `MST3_ROUTES = 4'b0001` (RAM only) |
| Crossbar target 3 window | `0x0010_0080–0x0010_00BF` | `0x0010_0080–0x0010_00FF` |
| APB side | timer wired straight to the bridge | new `p2_apb_mux`: timer at `0x80–0x8F`, accelerator at `0xC0–0xFF`, anything else PSLVERR |
| `ext_irq` | `dma_irq \| timer_irq` | `dma_irq \| timer_irq \| conv_irq` |

`0x0010_0000–0x0010_00FF` is already in the CPU's uncached IO map
(`UNCACHED_MAP` in `p2_soc_top.sv`), so no CPU-side change is needed.
Image buffers go in the existing uncached RAM window
`0x000C_0000–0x000C_1FFF`, as the DMA buffers do. That window is 8 KiB, so
the system test uses a 64×32 image in and out; larger images are covered in
the unit testbench.

New files:

| File | Content |
| --- | --- |
| `rtl/soc/p2_apb_mux.sv` | 1-to-2 APB decoder, default PSLVERR |
| `rtl/soc/p2_conv_accel.sv` | APB registers, job FSM, memory master, row buffers |
| `rtl/soc/p2_conv_datapath.sv` | window select, multipliers, adder tree, round/saturate/ReLU |

Changed files: `p2_soc_top.sv`, `p2_upstream_axil_fabric.sv` (two
parameters), the firmware Makefile, `Makefile`, `scripts/run_soc.sh` and
`scripts/record_verification.py`. `p2_soc_top` gains a `CONV_LANES`
parameter (default 4) and no new port.

## 4. Registers

APB, base `0x0010_00C0`, 32-bit, byte strobes honoured.

| Offset | Name | Access | Fields |
| --- | --- | --- | --- |
| 0x00 | CTRL | RW | [0] START (write-1 pulse, reads 0), [1] IRQ_EN, [2] RELU_EN |
| 0x04 | STATUS | RW1C | [0] BUSY (RO), [1] DONE, [2] ERROR, [3] IRQ_PENDING, [4] START_REJECT |
| 0x08 | SRC | RW | input address |
| 0x0C | DST | RW | output address |
| 0x10 | DIM | RW | [7:0] W, [15:8] H |
| 0x14 | KERNEL0 | RW | K[0], K[1], K[2], K[3] in bytes 0–3 |
| 0x18 | KERNEL1 | RW | K[4], K[5], K[6], K[7] in bytes 0–3 |
| 0x1C | KERNEL2 | RW | [7:0] K[8], [19:16] SHIFT |
| 0x20 | BIAS | RW | [15:0] signed bias |
| 0x24 | CYCLES | RO | clock cycles the last job was BUSY |
| 0x28–0x3C | — | — | PSLVERR |

Rules, kept the same as the DMA so firmware and tests follow one pattern:

- Writes to SRC, DST, DIM, KERNELx, BIAS while BUSY are rejected with PSLVERR.
- START with a legal configuration clears all sticky bits and sets BUSY.
- START with an illegal configuration sets ERROR and IRQ_PENDING and returns
  PSLVERR.
- START while BUSY returns PSLVERR, sets START_REJECT, and leaves the running
  job, IRQ_EN and RELU_EN alone.
- A CTRL write without START while BUSY may change IRQ_EN. If it would also
  change RELU_EN it returns PSLVERR and changes nothing, because RELU_EN
  belongs to the running job.
- `irq = IRQ_EN & IRQ_PENDING`; IRQ_PENDING is recorded while masked.
- A hardware event wins over a same-cycle W1C.
- Reads of reserved bits return 0. A write to CYCLES returns PSLVERR.
- A read that returns PSLVERR (reserved offset, unaligned address) returns
  zero data. PREADY is always 1.

## 5. Micro-architecture

```
 APB ──► registers ──► job FSM ──┬─► AR/R ──► next-row buffer
                                 │               │ rotate
                                 │        prev / cur / next  (3 × 64 bytes)
                                 │               │
                                 │        window select (LANES pixels per cycle)
                                 │               │
                                 │   S1: 9 × LANES multipliers  → products
                                 │   S2: adder tree + bias      → acc (20-bit)
                                 │   S3: round, shift, clamp, ReLU
                                 │               │
                                 └─► AW/W/B ◄── output beat (16 bytes)
```

### 5.1 Row schedule

Three row buffers of `W_MAX = 64` bytes: `prev`, `cur`, `next`.

1. Fetch row 0 into `next` (`W/16` beats). Rotate: `prev = 0`, `cur = row 0`.
2. For `y = 0 … H-1`:
   - if `y+1 < H`, fetch row `y+1` into `next`; otherwise `next = 0`;
   - compute output row `y` from the three buffers and write it,
     one 16-byte beat at a time;
   - rotate: `prev = cur`, `cur = next`; `y = y + 1`.
3. DONE.

Zero padding needs no special case in the data path: top and bottom come
from a zeroed buffer, left and right from reading index `-1` and `W` as 0.

Rows are contiguous and a whole number of beats long, so the read and write
addresses are two pointers that advance by 16 per beat.

| State | Meaning |
| --- | --- |
| `ST_IDLE` | no job |
| `ST_RD_ADDR`, `ST_RD_RESP` | one beat of the row being fetched: AR, then R into `next` |
| `ST_ROW_READY` | a whole row is in `next`; after row 0 this is where the first rotate happens |
| `ST_LOAD` | copy one beat and its two neighbours from each buffer into the strips |
| `ST_COMPUTE` | feed the data path for `16/LANES` clocks and collect the output beat |
| `ST_WR_SEND`, `ST_WR_RESP` | AW and W accepted independently, then B; decide what comes next |

### 5.2 Data path and the `LANES` parameter

`LANES` output pixels are computed per clock (`LANES` ∈ {1, 2, 4, 8, 16},
default 4). One output beat therefore takes `16 / LANES` cycles through a
3-stage pipeline, and the block contains `9 × LANES` 8×8 signed multipliers.

For each beat, `ST_LOAD` copies the 16 pixels and their left and right
neighbour from each row buffer into an 18-byte "strip" (zero where the
neighbour is outside the row). Lane `l` reads strip bytes `l`, `l+1`, `l+2`
of the three strips, and the strips shift right by `LANES` bytes per clock.
The multipliers are therefore fed from fixed register bits, with no
64-to-1 multiplexer in front of them.

Each bus beat costs several cycles through the pipelined crossbar, so past
some `LANES` value the bus, not the arithmetic, limits throughput. Finding
that point (cycles per job against cell area for each `LANES`) is one of the
planned results in section 9.

### 5.3 Memory master

Single-beat AR → R and AW+W → B with ID `0x40`, the same handshake pattern
as `p2_dma.sv` (AW and W tracked independently, `wstrb = 16'hFFFF`).
A non-OKAY response or a returned ID mismatch ends the job with ERROR and
IRQ_PENDING. Rows already written stay written; the output is then invalid.

### 5.4 Reset

Reset cancels the job and clears all registers. As for the DMA, the tests
reset the whole bus domain together.

## 6. Firmware

- `conv3x3_sw()`: plain C implementing section 2 exactly, compiled with the
  project's existing flags.
- `firmware/soc/conv_main.c`: fill a 64×32 image with a fixed pattern, run
  the software version on ordinary cached arrays, run the accelerator into
  the uncached window, compare every byte, print `P2_CONV_PASS` /
  `P2_CONV_FAIL`. Two jobs: bias −300 / shift 4 / ReLU off, and bias 1000 /
  shift 2 / ReLU on (which saturates).
- A 1024-byte DMA copy is started just before the first accelerator job, so
  that the CPU, the DMA and the accelerator share the RAM port.
- A second image with IRQ_EN set, completing in the shared ISR.

Timing: the testbench counts clock cycles between values the firmware writes
to the GPIO output register (1 → 2 around the software run, 2 → 3 around the
accelerator run of job 0, which includes its nine register writes and the
status polling). This does not depend on which counter CSRs the CPU
implements. The accelerator's own CYCLES register is reported next to it.

## 7. Golden model

`scripts/conv_model.py`, pure Python, no dependencies. It is the single
reference for section 2:

- generates random and corner-case jobs (image, kernel, bias, shift, ReLU)
  and the expected output as hex files for the unit testbench;
- provides the expected output for the firmware pattern, so the C version is
  itself checked rather than trusted.

## 8. Verification

Four layers, each with a different job.

| Layer | What it is | What it is for |
| --- | --- | --- |
| Reference model | `scripts/conv_model.py`, with a self-test of hand-computed values | the only definition of the arithmetic |
| Directed unit test | `tb/soc_conv_tb.sv`, `tb/soc_apb_mux_test.sv` | exact rules, timing collisions, bus errors, reset |
| UVM | `dv/uvm/conv_accel`, reusing the timer's APB agent | random register traffic and random jobs against an independent model |
| System | `tb/soc_conv_system_test.sv` with `firmware/soc/conv_main.c` | the block inside the SoC, driven by the CPU, sharing the bus |

### Unit testbench

Ten groups, run for every `LANES` value (1, 2, 4, 8, 16) with three seeds:
15 runs, 140 jobs each.

| Group | Cases |
| --- | --- |
| Registers | reset values, read/write, byte strobes, reserved bits, read-only CYCLES, reserved and unaligned offsets, zero data on error reads |
| Vectors, no stalls | 35 corner jobs and 24 random jobs from the model |
| Vectors, stalls | the same 59 jobs with random stalls on all five channels and three AW/W acceptance orders |
| Illegal configuration | 15 cases, one field at a time; 5 legal boundary cases (adjacent regions, ending exactly at 1 MiB, 64×64) |
| Busy rules | every configuration register, START, RELU_EN change and IRQ_EN change while a job runs |
| Bus errors | SLVERR, DECERR and EXOKAY on the first, a middle and the last beat of reads and writes; wrong RID and BID; a narrow job after an aborted wide one |
| Reset | during R, compute, AW/W and B; registers, bus and interrupt checked, then a clean job |
| Interrupt | pending while masked, unmask, W1C, illegal START with the interrupt enabled |
| W1C collision | the W1C write swept across the completion edge: before, on the same edge, after |
| Performance | one 64×32 job without stalls, reported as `CONV_PERF` |

The corner jobs include the largest positive and negative accumulator
values, the four values on either side of the clamp limits, rounding of
±0.5 and ±1.5, one kernel tap at a time (which catches a mirrored or
transposed kernel), and an all-ones kernel on an all-ones image for every
edge and corner of the padding.

The existing protocol monitor (`soc_protocol_checker`) watches the memory
port in every run.

### Mutation check

`scripts/conv_mutants.py` builds 27 copies of the RTL, each with one line
broken, and requires the unit testbench to fail on every one.

The first run of this check left one mutant alive: removing the line that
forced the right-hand neighbour to zero on the last beat of a row changed
nothing. The line was redundant, because a row buffer is cleared before a
row is fetched into it and a fetch only writes the first `W` bytes. The line
was removed, and the invariant it depended on got its own test (a narrow job
after a wide job aborted mid-row) and two mutants that break it.

### UVM

Three tests × five seeds × `LANES` 4 and 16. The scoreboard checks every
transfer, every interrupt edge and every output pixel against a model
written from this specification. Details:
[dv/uvm/conv_accel/README.md](../dv/uvm/conv_accel/README.md).

The first run of the random register test found a defect: a read of an
unaligned address returned PSLVERR together with the register's contents,
while a read of a reserved offset returned PSLVERR with zero. The directed
test had only checked the data of reserved-offset reads. Error reads now
always return zero, and the directed test checks both.

### System

Seven scenarios: no stalls, three seeds of random RAM stalls, reset while the
accelerator is writing, and the interrupt-driven image with and without
stalls. The testbench checks, without relying on the firmware's own
comparison:

- all 2048 output bytes of both jobs against the model's files, and the
  input image;
- 256 accelerator read beats and 256 write beats, none outside the output
  image;
- the DMA copy that runs at the same time (64 beats, all 256 words);
- that accelerator, DMA and CPU beats on the RAM port did interleave;
- that no accelerator register access returned PSLVERR, and that the two APB
  selects were never active together;
- the UART text, the interrupt counts and `mcause`.

The nine existing system scenarios still pass with the accelerator
connected and idle.

## 9. Results

### Software against the accelerator

64×32 image, `LANES = 4`, no added bus delay, measured between the GPIO
markers by the testbench:

| | Clocks | |
| --- | ---: | --- |
| C on the CPU (`conv3x3_sw`, cached arrays) | 608,966 | 297 per pixel |
| Accelerator, end to end (nine register writes, START, polling) | 3,137 | 194× |
| Accelerator, job only (CYCLES register) | 2,861 | 213× |

With random RAM stalls (seeds 1, 7, 23) the end-to-end accelerator time is 4,711, 4,736, 4,687 clocks. A 1024-byte DMA copy runs during the job in every scenario.

Read this number with its conditions. The software is plain C compiled with
`-O2`, with the padding test inside the inner loop, on a core that this
project patched to serialise memory instructions. It takes about 300 clocks
per pixel. The ratio therefore says as much about this CPU as about the
accelerator, and it is not a claim about RISC-V software in general.

### `LANES`: area, timing and clocks per job

OpenROAD-flow-scripts on Nangate45, from RTL to a routed layout, `p2_conv_accel`
standalone, 2.0 ns clock. Clocks per job are from the unit testbench with a
one-cycle memory, so they show the block itself and not the SoC's crossbar.

| LANES | Multipliers | Std-cell area (µm²) | Cells | WNS at 2.0 ns | Hold WS | Route DRC | Power | LEC | Clocks per 64×32 job | Job time at 2.0 ns |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| 1 | 9 | 30,235 | 18,212 | +0.042 ns (met) | +0.015 ns | 0 | 15.6 mW | equivalent | 3,488 | 6.98 µs |
| 2 | 18 | 36,046 | 20,751 | +0.011 ns (met) | +0.012 ns | 0 | 16.6 mW | equivalent | 2,464 | 4.93 µs |
| 4 | 36 | 48,481 | 26,753 | +0.040 ns (met) | +0.013 ns | 0 | 19.0 mW | equivalent | 1,952 | 3.90 µs |
| 8 | 72 | 72,796 | 38,010 | +0.061 ns (met) | +0.022 ns | 0 | 23.9 mW | equivalent | 1,696 | 3.39 µs |
| 16 | 144 | 123,236 | 62,338 | +0.036 ns (met) | +0.021 ns | 0 | 33.6 mW | equivalent | 1,568 | 3.14 µs |

- Area grows almost linearly with the multipliers; clocks per job do not
  fall in proportion. From `LANES = 4` to 16 the area is 2.5 times larger and
  the job is 20 % shorter. From 1 to 4 the area is 1.6 times larger and the
  job is 44 % shorter.
- The reason is the bus. Per 16-pixel beat the engine spends `16/LANES`
  clocks computing, and a fixed number of clocks loading the strips, draining
  the pipeline, and reading and writing memory one beat at a time. At
  `LANES = 4` the fixed part is already the larger one.
- In the SoC the same job takes longer than in the unit test (the crossbar
  pipeline adds latency to every beat, and the DMA and CPU share the RAM
  port), which moves the balance further towards the bus.
- `LANES = 4` is the SoC default for that reason. A larger gain would have
  to come from the bus side (bursts, or overlapping the write of one beat
  with the computation of the next), not from more multipliers.
- No clock faster than 2.0 ns was tried. The table shows that 500 MHz closes
  for every `LANES`, not the maximum frequency.

### A timing path found by the layout, and its fix

The first layout run missed 2.0 ns by 0.54–0.76 ns in every configuration:

| LANES | WNS at 2.0 ns | Std-cell area (µm²) |
| ---: | ---: | ---: |
| 1 | -0.536 ns | 31,801 |
| 2 | -0.581 ns | 40,173 |
| 4 | -0.577 ns | 50,231 |
| 8 | -0.761 ns | 73,675 |
| 16 | -0.764 ns | 122,893 |

The worst path was the same in all five, and it was not in the arithmetic.
It started at the `DIM` register and ended at the `PSLVERR` output: `W × H`,
two 33-bit additions for the region ends, four comparisons for range and
overlap, then the error decode. That is the "is this configuration legal"
check, evaluated combinationally in the cycle a START is written.

The check only reads registers that change on an APB write, and every APB
transfer has a setup cycle before its access cycle. So the result is now
registered (`cfg_valid_q`): it is always one cycle old, and always already
up to date when the next transfer can be evaluated. No behaviour changes;
the unit, UVM and system tests are unchanged and pass, including
back-to-back transfers from the UVM driver.

After the change all five configurations meet 2.0 ns (table above). The worst
path is now the register-to-register path into `cfg_valid_q`. Layout files and
the saved first run: [pnr/README.md](../pnr/README.md).

## 10. Limits

- One channel, one kernel size, stride 1, zero padding only.
- Widths are multiples of 16 up to 64; images are at most 64×64.
- Bus beats and computation do not overlap, and there are no bursts.
- The kernel lives in registers, so it is reloaded by software per job.
- The layout results are for the block alone, single corner (typical), on an
  educational library. The SoC as a whole is still simulation only.
- The UVM model is not cycle accurate; cycle-exact behaviour is covered by
  the directed test.

## 11. Reproducing

```bash
make conv-units                 # model self-test, APB decoder, 15 unit runs
make conv-mutants               # 27 mutants
make soc-system                 # 9 existing + 7 accelerator system scenarios
UVM_HOME=... make conv-uvm      # needs a UVM source tree and z3 or cvc5
# layout: see pnr/README.md
```
