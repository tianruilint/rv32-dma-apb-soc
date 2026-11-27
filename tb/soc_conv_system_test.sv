// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// End-to-end test of the convolution accelerator inside the SoC, running
// firmware/soc/conv_main.c. The expected images come from
// scripts/conv_model.py (+CONV_INPUT, +CONV_EXPECT0, +CONV_EXPECT1); the
// firmware's own comparison is not trusted on its own.
module soc_conv_system_test #(
    parameter int CONV_LANES = 4
);
    localparam logic [31:0] CONV_SRC = 32'h000c_0000;
    localparam logic [31:0] CONV_DST = 32'h000c_0800;
    localparam logic [31:0] GUARD    = 32'h000c_1000;
    localparam logic [31:0] DMA_SRC  = 32'h000c_1400;
    localparam logic [31:0] DMA_DST  = 32'h000c_1800;
    localparam int DMA_BEATS  = 64;            // 1024 bytes
    localparam logic [31:0] RESULT   = 32'h000c_1f00;
    localparam logic [31:0] IRQ_INFO = 32'h000c_1f10;
    localparam logic [31:0] PERF     = 32'h000c_1f30;
    localparam logic [31:0] PASS     = 32'h600d_600d;
    localparam int BEATS      = 128;           // 64 x 32 pixels, 16 per beat
    localparam int MAX_CYCLES = 8_000_000;

    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic rst = 1'b1;
    logic rtc = 1'b0;
    always #500 rtc = ~rtc;
    wire logic uart_tx, uart_rts, dma_irq, timer_irq;
    wire logic [31:0] gpio_out;
    wire logic [7:0] cpu_status;
    wire logic [31:0] ram_reads, ram_writes;
    p2_axil_if #(.ADDR_W(32), .DATA_W(128), .ID_W(8)) ram_bus();

    p2_soc_top #(.CONV_LANES(CONV_LANES)) dut (
        .clk(clk), .rst(rst), .rtc(rtc), .uart_rx(1'b1), .uart_cts(1'b1),
        .gpio_in(32'b0), .uart_tx(uart_tx), .uart_rts(uart_rts),
        .gpio_out(gpio_out), .cpu_status(cpu_status), .dma_irq(dma_irq),
        .timer_irq_out(timer_irq), .m_ram(ram_bus)
    );
    soc_ram_model ram (
        .clk(clk), .rst(rst), .s_axi(ram_bus),
        .read_accepts(ram_reads), .write_accepts(ram_writes)
    );

    wire conv_irq  = dut.conv_irq;
    wire conv_busy = dut.conv.busy_q;

    logic [127:0] input_mem [0:BEATS-1];
    logic [127:0] expect0   [0:BEATS-1];
    logic [127:0] expect1   [0:BEATS-1];
    initial begin
        string path;
        if (!$value$plusargs("CONV_INPUT=%s", path)) $fatal(1, "+CONV_INPUT missing");
        $readmemh(path, input_mem);
        if (!$value$plusargs("CONV_EXPECT0=%s", path)) $fatal(1, "+CONV_EXPECT0 missing");
        $readmemh(path, expect0);
        if (!$value$plusargs("CONV_EXPECT1=%s", path)) $fatal(1, "+CONV_EXPECT1 missing");
        $readmemh(path, expect1);
    end

    int cycle = 0;
    int conv_reads = 0, conv_writes = 0, dma_reads = 0, dma_writes = 0;
    int conv_beats_during_dma = 0, dma_beats_during_conv = 0;
    int cpu_ram_beats_during_conv = 0;
    int conv_reg_writes = 0, conv_reg_reads = 0;
    int mark_cycle [5];
    bit mark_seen [5];
    bit job0_checked = 0;
    bit conv_irq_seen = 0, dma_irq_seen = 0;
    bit reset_requested = 0, reset_completed = 0;
    string uart_capture = "";
    bit uart_marker_seen = 0;

    task automatic check_image(input logic [127:0] expected [0:BEATS-1], input string what);
        for (int beat = 0; beat < BEATS; beat++) begin
            if (ram.mem[(CONV_DST >> 4) + beat] !== expected[beat])
                $fatal(1, "%s: output beat %0d = %032x, expected %032x", what, beat,
                       ram.mem[(CONV_DST >> 4) + beat], expected[beat]);
            if (ram.mem[(CONV_SRC >> 4) + beat] !== input_mem[beat])
                $fatal(1, "%s: input beat %0d does not match the model", what, beat);
        end
    endtask

    // One system reset while the accelerator is writing, then a full reboot.
    initial begin : restart_test
        if ($test$plusargs("RESET_DURING_CONV")) begin
            reset_requested = 1;
            wait (conv_writes > 20 && conv_busy);
            @(negedge clk);
            rst = 1;
            $display("SOC_RESET_DURING_CONV cycle=%0d conv_writes=%0d", cycle, conv_writes);
            repeat (12) @(negedge clk);
            rst = 0;
            reset_completed = 1;
        end
    end

    always @(posedge clk) begin
        cycle <= cycle + 1;
        if (rst) begin
            conv_reads <= 0; conv_writes <= 0; dma_reads <= 0; dma_writes <= 0;
            conv_beats_during_dma <= 0; dma_beats_during_conv <= 0;
            cpu_ram_beats_during_conv <= 0;
            conv_reg_writes <= 0; conv_reg_reads <= 0;
            conv_irq_seen <= 0; dma_irq_seen <= 0;
            job0_checked <= 0;
            for (int i = 0; i < 5; i++) mark_seen[i] <= 0;
        end else begin
            if (conv_irq) conv_irq_seen <= 1;
            if (dma_irq) dma_irq_seen <= 1;
            if (gpio_out < 5 && !mark_seen[gpio_out[2:0]]) begin
                mark_seen[gpio_out[2:0]] <= 1;
                mark_cycle[gpio_out[2:0]] <= cycle;
            end
            // Job 0 is complete when the firmware raises marker 3; job 1
            // has not been programmed yet, so the output is still job 0's.
            if (gpio_out == 3 && !job0_checked) begin
                job0_checked <= 1;
                check_image(expect0, "job 0");
            end
            if (ram_bus.arvalid && ram_bus.arready) begin
                if (ram_bus.arid == 8'h40) begin
                    conv_reads <= conv_reads + 1;
                    if (dut.dma.busy_q) conv_beats_during_dma <= conv_beats_during_dma + 1;
                end
                if (ram_bus.arid == 8'h20) begin
                    dma_reads <= dma_reads + 1;
                    if (conv_busy) dma_beats_during_conv <= dma_beats_during_conv + 1;
                end
                if ((ram_bus.arid & 8'h90) != 0 && conv_busy)
                    cpu_ram_beats_during_conv <= cpu_ram_beats_during_conv + 1;
            end
            if (ram_bus.awvalid && ram_bus.awready) begin
                if (ram_bus.awid == 8'h40) begin
                    conv_writes <= conv_writes + 1;
                    if (ram_bus.awaddr < CONV_DST || ram_bus.awaddr >= CONV_DST + 32'd2048)
                        $fatal(1, "accelerator wrote outside its output: %08x", ram_bus.awaddr);
                end
                if (ram_bus.awid == 8'h20) dma_writes <= dma_writes + 1;
            end
            if (dut.conv_psel && dut.apb_penable && dut.conv_pready) begin
                if (dut.apb_pwrite) conv_reg_writes <= conv_reg_writes + 1;
                else conv_reg_reads <= conv_reg_reads + 1;
                if (dut.conv_pslverr)
                    $fatal(1, "unexpected PSLVERR from the accelerator at %08x", dut.apb_paddr);
            end
            if (dut.timer_psel && dut.conv_psel) $fatal(1, "both APB selects active");
        end
    end

    always @(posedge rst) begin
        uart_capture = "";
        uart_marker_seen = 0;
    end

    // Same UART decoder as soc_system_test: CLKDIV=4 gives 50 ns per bit.
    always @(negedge uart_tx) begin : decode_uart
        logic [7:0] ch;
        if (!rst) begin
            #25;
            if (rst) disable decode_uart;
            if (uart_tx !== 1'b0) $fatal(1, "UART start bit invalid");
            for (int bit_idx = 0; bit_idx < 8; bit_idx++) begin
                #50;
                if (rst) disable decode_uart;
                ch[bit_idx] = uart_tx;
            end
            #50;
            if (rst) disable decode_uart;
            if (uart_tx !== 1'b1) $fatal(1, "UART stop bit invalid");
            uart_capture = {uart_capture, ch};
            if (uart_capture == "P2_CONV_PASS\n") uart_marker_seen = 1;
        end
    end

    initial begin : run_test
        int cycles;
        int sw_cycles, hw_cycles, accel_cycles0, accel_cycles1;
        repeat (12) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        for (cycles = 0; cycles < MAX_CYCLES; cycles++) begin
            @(negedge clk);
            if (!rst && (!reset_requested || reset_completed) &&
                ram.mem[RESULT >> 4][31:0] == PASS && uart_marker_seen)
                break;
            if (ram.mem[RESULT >> 4][31:16] == 16'hbad0)
                $fatal(1, "firmware failure code %08x; UART=%s",
                       ram.mem[RESULT >> 4][31:0], uart_capture);
        end
        if (cycles == MAX_CYCLES)
            $fatal(1, "timeout result=%08x UART=%s conv R/W=%0d/%0d gpio=%0d",
                   ram.mem[RESULT >> 4][31:0], uart_capture, conv_reads, conv_writes, gpio_out);

        if (!job0_checked) $fatal(1, "job 0 was never checked");
        check_image(expect1, "job 1");
        if (conv_reads != 2 * BEATS || conv_writes != 2 * BEATS)
            $fatal(1, "accelerator beats R/W=%0d/%0d, expected %0d", conv_reads, conv_writes, 2 * BEATS);
        if (dma_reads != DMA_BEATS || dma_writes != DMA_BEATS)
            $fatal(1, "DMA beats R/W=%0d/%0d", dma_reads, dma_writes);
        for (int i = 0; i < 4 * DMA_BEATS; i++) begin
            logic [31:0] expected;
            expected = 32'hc001_0000 ^ (32'(i) * 32'h0102_0305);
            if (ram.mem[(DMA_SRC >> 4) + (i >> 2)][(i % 4) * 32 +: 32] !== expected ||
                ram.mem[(DMA_DST >> 4) + (i >> 2)][(i % 4) * 32 +: 32] !== expected)
                $fatal(1, "DMA copy mismatch word %0d", i);
        end
        if (ram.mem[GUARD >> 4][31:0] !== 32'hc0de_2003) $fatal(1, "guard word changed");
        if (conv_beats_during_dma == 0 || dma_beats_during_conv == 0)
            $fatal(1, "accelerator and DMA did not overlap: %0d/%0d",
                   conv_beats_during_dma, dma_beats_during_conv);
        if (cpu_ram_beats_during_conv == 0)
            $fatal(1, "no CPU RAM traffic while the accelerator was busy");
        if (conv_reg_writes < 18 || conv_reg_reads < 4)
            $fatal(1, "accelerator register traffic W/R=%0d/%0d", conv_reg_writes, conv_reg_reads);
        if (conv_irq || dma_irq) $fatal(1, "interrupt still asserted at the end");
        if ($test$plusargs("IRQ_MODE")) begin
            if (!conv_irq_seen || !dma_irq_seen ||
                ram.mem[IRQ_INFO >> 4][31:0] != 2 ||
                ram.mem[IRQ_INFO >> 4][63:32] != 1 ||
                ram.mem[IRQ_INFO >> 4][95:64] != 32'h8000_000b)
                $fatal(1, "IRQ evidence mismatch conv=%0d dma=%0d cause=%08x",
                       ram.mem[IRQ_INFO >> 4][31:0], ram.mem[IRQ_INFO >> 4][63:32],
                       ram.mem[IRQ_INFO >> 4][95:64]);
            $display("SOC_CONV_IRQ_PASS conv=2 DMA=1 mcause=8000000b IRQs cleared");
        end else if (conv_irq_seen) begin
            $fatal(1, "accelerator interrupt raised while masked");
        end
        for (int i = 1; i <= 4; i++)
            if (!mark_seen[i]) $fatal(1, "GPIO marker %0d missing", i);
        sw_cycles = mark_cycle[2] - mark_cycle[1];
        hw_cycles = mark_cycle[3] - mark_cycle[2];
        accel_cycles0 = int'(ram.mem[PERF >> 4][31:0]);
        accel_cycles1 = int'(ram.mem[PERF >> 4][63:32]);
        if (accel_cycles0 == 0 || accel_cycles0 > hw_cycles || accel_cycles1 == 0)
            $fatal(1, "CYCLES register implausible: %0d / %0d (window %0d)",
                   accel_cycles0, accel_cycles1, hw_cycles);
        $display("SOC_CONV_PASS cycles=%0d lanes=%0d sw_cycles=%0d hw_cycles=%0d accel_cycles=%0d accel_cycles_job1=%0d conv R/W=%0d/%0d DMA R/W=%0d/%0d conv beats during DMA=%0d DMA beats during conv=%0d CPU RAM beats during conv=%0d reg W/R=%0d/%0d UART=%s",
                 cycles, CONV_LANES, sw_cycles, hw_cycles, accel_cycles0, accel_cycles1,
                 conv_reads, conv_writes, dma_reads, dma_writes,
                 conv_beats_during_dma, dma_beats_during_conv, cpu_ram_beats_during_conv,
                 conv_reg_writes, conv_reg_reads, uart_capture);
        $finish;
    end
endmodule

`default_nettype wire
