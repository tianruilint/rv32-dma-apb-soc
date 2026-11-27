# RV32 DMA/APB SoC

A simulation SoC that runs bare-metal C on the open-source
[FRISCV](https://github.com/dpretet/friscv) RV32IM core. I added a DMA engine,
an AXI-Lite-to-APB bridge, an APB timer, a 3×3 convolution accelerator, the
SoC top level and address map, firmware, and the verification environment. While stress-testing the system
I also found and patched several bugs in the third-party CPU and cache.

![Architecture](reports/evidence/architecture.png)

## What runs

1. Firmware fills a 256-byte source buffer, programs the APB timer, and starts
   the DMA.
2. While the DMA copies, the CPU keeps reading RAM over the same crossbar.
3. The CPU checks all 64 destination words plus the guard words on both
   sides, then prints `P2_DMA_PASS` over the UART.
4. A second program runs a signed 8-bit 3×3 convolution over a 64×32 image
   twice: in C on the CPU, and on the accelerator, which reads the image from
   RAM and writes the result back through its own bus port. The CPU compares
   the two results byte by byte and prints `P2_CONV_PASS`.
5. Interrupt builds of both programs enable machine external interrupts. Timer and DMA
   interrupts are handled by a shared C ISR, which check `mcause`, clear the source and
   return through `MRET`.

## Who wrote what

| Part | Source |
| --- | --- |
| RV32IM CPU, I/D caches, UART/GPIO | [dpretet/friscv](https://github.com/dpretet/friscv) (MIT), pinned submodule `5bf6d1d` |
| AXI-Lite crossbar (arbitration, routing, DECERR) | [dpretet/axi-crossbar](https://github.com/dpretet/axi-crossbar) (MIT), pinned `7738a38` |
| SoC top, address/ID map, crossbar wrapper | this project: `rtl/soc/p2_soc_top.sv`, `p2_upstream_axil_fabric.sv` |
| DMA engine | this project: `rtl/soc/p2_dma.sv` |
| AXI-Lite → APB bridge | this project: `rtl/soc/p2_axil_apb_bridge.sv` |
| APB timer | this project: `rtl/p2_apb_timer.sv` |
| Convolution accelerator, APB decoder | this project: `rtl/soc/p2_conv_accel.sv`, `p2_conv_datapath.sv`, `p2_apb_mux.sv` |
| Firmware, testbenches, protocol checker, scripts | this project: `firmware/`, `tb/`, `scripts/` |
| Fixes to FRISCV / crossbar test models | this project: `tb/upstream_friscv/*.patch`, applied to a build copy only |

The submodule is never edited. `scripts/prepare_upstream.py` copies it into
`build/` and applies the patches in a fixed order.

## The IP blocks

**DMA.** Copies 16–4096 bytes between 16-byte-aligned, non-overlapping RAM
regions using 128-bit single-beat reads and writes. Registers: SRC, DST, LEN,
CTRL (START, IRQ_EN) and STATUS (BUSY, plus sticky W1C DONE / ERROR /
IRQ_PENDING / START_REJECT). A START while busy returns SLVERR. A bus error
ends the job with ERROR set. A hardware event wins over a same-cycle W1C.

**AXI-Lite → APB bridge.** Accepts AW and W in either order, selects one
32-bit lane of the 128-bit bus by `addr[3:2]`, rejects strobes outside that
lane before touching APB, holds the APB transfer through PREADY wait states,
forwards PSLVERR, and holds the AXI response under backpressure.

**APB timer.** CTRL, PERIOD, read-only COUNT and W1C STATUS. Periodic and
one-shot modes, byte strobes, interrupt mask. A new expiry wins over a
same-cycle W1C.

**Convolution accelerator.** Memory-to-memory int8 3×3 convolution with zero
padding, bias, rounding shift, saturation and optional ReLU, for images up to
64×64. Registers on APB behind the bridge; image data over a crossbar port,
16 pixels per 128-bit beat. Three row buffers slide down the image; a
three-stage data path computes `LANES` pixels per clock (1 to 16, 4 in the
SoC). Register rules are the DMA's: busy-time writes and illegal
configurations are refused with an error, and a hardware event wins over a
same-cycle W1C.

Details and the memory map: [docs/DESIGN.md](docs/DESIGN.md). Accelerator
specification and results: [docs/CONV_ACCEL_SPEC.md](docs/CONV_ACCEL_SPEC.md).

## Convolution accelerator results

Measured in simulation and in a routed Nangate45 layout of the block alone.

| | |
| --- | --- |
| 64×32 convolution in C on the CPU | 608,966 clocks |
| Same job on the accelerator, including programming its registers | 3,137 clocks (194×) |
| Layout, `LANES = 4` | 48,481 µm² standard cells, 2.0 ns clock met, 0 route DRC, LEC equivalent |
| `LANES` 4 → 16 | 2.5× the area, job 20 % shorter |

The ratio depends on the baseline: plain `-O2` C on a core whose memory
instructions this project serialised, about 300 clocks per pixel. It is not
a general statement about RISC-V software.

Three things this block turned up:

- **A timing path that was not in the arithmetic.** The first layout missed
  2.0 ns in all five `LANES` configurations, and the worst path was the
  configuration check (`W × H`, two 33-bit adds, range and overlap compares)
  on its way to PSLVERR. Registering that result, which APB timing makes
  safe, closed 2.0 ns everywhere. [pnr/README.md](pnr/README.md)
- **A defect found by random UVM traffic.** An unaligned read returned an
  error together with the register's contents; the directed test had only
  checked reserved offsets.
- **A redundant line found by mutation.** One of the one-line RTL mutants
  survived, because the line it removed could never matter. The line went,
  and the invariant behind it got its own test.

## Bugs found in the third-party RTL

Each fix is a separate patch with a test that fails on the original source
and passes after the patch. Summary:

| Area | Bug | Fix |
| --- | --- | --- |
| IO subsystem | AW and W in the same cycle → write happens but no B response | one-line state fix |
| D-cache | write hit reports success before the real B response and updates the line first; SLVERR/DECERR lost | every write waits for B, line updated only on OKAY |
| D-cache | AWREADY gated by tag availability but WREADY not → deadlock under B backpressure; AWPROT dropped | paired AW/W handshake; PROT queued with address |
| I-cache / fetch | bus error on fetch executed as an instruction and cached | error propagated as instruction access fault, no cache fill |
| Load/store unit | RRESP/BRESP ignored; failed load writes the register | precise load/store access faults with the right `mepc`/`mtval` |
| Control | younger JAL/EBREAK/FENCE.I retire before an older faulting load/store | wait for outstanding memory ops before redirecting |
| Control | enabled interrupt preempts an older queued memory fault; one-cycle re-entry window on MSTATUS write | older synchronous fault first; IRQ stays pending and is taken after `MRET` |
| Control | `mcause` uses an interrupt code for a synchronous trap while `mstatus.MIE`=0 | interrupt cause selected only when the interrupt is taken |

### Reported upstream

On 2026-11-07 I re-ran these tests against FRISCV master (`6919b1f`).
All of the bugs above are still present there, so I reported them to
[dpretet/friscv](https://github.com/dpretet/friscv):

| Bug | Upstream | Status |
| --- | --- | --- |
| IO subsystem: no B for same-cycle AW/W | issue [#5](https://github.com/dpretet/friscv/issues/5) | **fixed** by my PR [#11](https://github.com/dpretet/friscv/pull/11), merged |
| D-cache drops AWPROT | issue [#7](https://github.com/dpretet/friscv/issues/7) | **fixed** by my PR [#12](https://github.com/dpretet/friscv/pull/12), merged |
| `mcause` ignores `mstatus.MIE` | issue [#10](https://github.com/dpretet/friscv/issues/10) | **fixed** by the maintainer in [`772db87`](https://github.com/dpretet/friscv/commit/772db8744449e93d) |
| D-cache updates the line before B | issue [#6](https://github.com/dpretet/friscv/issues/6) | open |
| Load/store bus errors ignored, precise faults | issue [#8](https://github.com/dpretet/friscv/issues/8) | open; maintainer asked for a memfy-only fix |
| Fetch bus errors executed and cached | issue [#9](https://github.com/dpretet/friscv/issues/9) | open |
| D-cache AW/W handshake deadlock | comment on the maintainer's [#4](https://github.com/dpretet/friscv/issues/4) | open |

Status as of 2026-11-08. Upstream has restructured the D-cache, memfy and
control since `5bf6d1d`, so the remaining patches would need porting to
master; the pinned build here still uses the patches above.

Write-ups: [IP audit](docs/IP_BUG_AUDIT.md),
[upstream regression and fault fixes](docs/UPSTREAM_REGRESSION.md),
[warning audit](docs/WARNING_AUDIT.md).

## Verification

Latest complete release regression and regenerated evidence: **2026-11-16**.
The [verification manifest](reports/p2_soc/verification-manifest.json) binds
the exact source files, patches and raw results.

- Unit/stress tests for the DMA, bridge and timer against independent
  reference models, with random wait states, backpressure, reset and error
  injection (3 seeds).
- A UVM environment for the APB timer ([dv/uvm/apb_timer](dv/uvm/apb_timer/README.md)):
  a reusable APB agent, a cycle-aligned scoreboard that checks every read,
  PSLVERR and IRQ edge, and functional coverage. 60/60 runs pass on
  Verilator with 100 % bus and event coverage, and all 5 injected RTL bugs
  are caught.
- 9 firmware-driven system scenarios on Verilator: baseline, 5 random-delay
  seeds, reset during DMA, and 2 interrupt scenarios.
- Convolution accelerator: a Python reference model; a 10-group unit test
  run for 5 `LANES` values × 3 seeds (140 jobs each); 27/27 one-line RTL
  mutants caught; a UVM environment that reuses the timer's APB agent
  (30/30 runs, every transfer and every output pixel checked); 7 system
  scenarios with the CPU, the DMA and the accelerator sharing the RAM port.
- A protocol checker on 8 bus interfaces: payload and VALID must stay stable
  until READY.
- CPU fault regressions: 60 load/store-fault cases with younger instructions
  in flight, and 48 interrupt-vs-fault collision cases.
- The pinned upstream FRISCV ISA/CoreMark/crossbar suites, re-run with the
  patches applied.

Results and how to read them: [docs/VERIFICATION.md](docs/VERIFICATION.md).
Waveforms and UART decode: [reports/evidence](reports/evidence/README.md).

## Running it

WSL Ubuntu 24.04 with Git, GNU Make, Python 3, Verilator 5.050, Icarus
Verilog 12.0 and a RISC-V GCC 13.2 toolchain.

```bash
git clone --recurse-submodules https://github.com/tianruilint/rv32-dma-apb-soc.git
cd rv32-dma-apb-soc
make soc-system                  # the 9 + 7 system scenarios
make conv-units                  # accelerator unit tests
bash scripts/run_release.sh      # everything (make verify), stops on first failure
```

## Limits

- The 128-bit bus is the upstream AXI-Lite-style single-beat extension with
  an ID sideband. It is not standard 32/64-bit AXI4-Lite, and there are no bursts.
- RAM is a 1 MiB behavioural model. The DMA buffers are in an uncached region,
  with no cache coherence.
- To keep faults precise, the patched CPU serialises memory instructions.
- The SoC is simulation only: no FPGA, synthesis or timing results for it.
  The convolution accelerator alone has a routed layout
  ([pnr/README.md](pnr/README.md)).
- The accelerator handles one channel, 3×3, stride 1, widths in multiples of
  16; its kernel is held in registers.

## License

New RTL is CERN-OHL-S-2.0 (see `LICENSE`). Upstream code keeps its MIT notices.
