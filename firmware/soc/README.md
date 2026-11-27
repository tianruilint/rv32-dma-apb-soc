# SoC DMA demonstration firmware

Build from the repository root with `make -C firmware/soc`. The freestanding
RV32IM_Zicsr program starts at byte address `0x00010000`; the linker puts its
stack top at `0x00080000`. The build outputs ELF, disassembly, binary, map and
`p2_dma_demo.mem` under ignored `build/p2_soc_fw/`.

The `.mem` file is for a 128-bit-wide `$readmemh` RAM indexed by byte address
shifted right four. It starts with `@00001000` (byte address `0x00010000`) and
has one 32-digit hex word per line. Within each word, the least significant
hex byte is the lowest addressed byte. `bin_to_mem128.py` checks a full
roundtrip against the linked binary after writing the file.

The program first programs and polls the APB timer through the AXI-Lite-to-APB bridge,
checking PERIOD, expiration, COUNT and W1C STATUS. It then fills 64 distinct
source words at `0x000C0000`, zeros 64
destination words at `0x000C1000`, initializes four guard words, and starts
the DMA for 256 bytes. It polls with a 20,000-read limit, checks every source
and destination word plus all guards, and sends `P2_DMA_PASS\n` or
`P2_DMA_FAIL\n` through the upstream UART TX register. It writes
`0x600D600D` on success or `0xBAD00000 | reason` on failure to the uncached
terminal word at `0x000C1F00`, then loops forever. The UART divider is four,
which the pinned upstream TX FSM interprets as five core clocks per bit; the
SoC must drive UART CTS high for transmission.

This build confirms the firmware image and instruction encoding. It does not
prove execution, the uncached buffer map, DMA behavior, or UART output; those
need the integrated SoC simulation.

`conv_main.c` builds `p2_conv_demo.mem` and `p2_conv_irq_demo.mem` for the
convolution accelerator. The program fills a 64×32 image, runs the 3×3
convolution in C on ordinary cached arrays (`conv3x3_sw`), runs the same job
on the accelerator into the uncached window, and compares all 2048 bytes. It
does this for two jobs (different bias and shift, ReLU off and on). A
1024-byte DMA copy is started just before the first accelerator job so that
the CPU, the DMA and the accelerator use the RAM port at the same time. The
GPIO output register is written with 1, 2, 3 around the software and
accelerator runs of the first job; the testbench counts clocks between them.
The interrupt image services the accelerator and DMA interrupts in one ISR.
It prints `P2_CONV_PASS` or `P2_CONV_FAIL` on the UART.

The build also produces `p2_irq_demo.mem` with `P2_INTERRUPT_DEMO` enabled.
That image installs a machine-mode trap handler, enables the external interrupt,
services the APB timer and DMA sources, checks `mcause=0x8000000b`, acknowledges
the sources, and returns with `MRET`. The integrated IRQ scenarios independently
check one service of each source, deasserted IRQ, copied data, guards, and UART.
