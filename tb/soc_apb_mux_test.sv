// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// p2_apb_mux with its two real completers, as wired in p2_soc_top: the timer
// (built with two wait states here) and the convolution accelerator.
module soc_apb_mux_test;
    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic rst = 1'b1;

    logic [31:0] paddr = '0, pwdata = '0;
    logic [3:0]  pstrb = '0;
    logic        psel = 1'b0, penable = 1'b0, pwrite = 1'b0;
    wire         pready, pslverr;
    wire [31:0]  prdata;
    wire         timer_psel, timer_pready, timer_pslverr, timer_irq;
    wire         conv_psel, conv_pready, conv_pslverr, conv_irq;
    wire [31:0]  timer_prdata, conv_prdata;

    p2_apb_mux mux (
        .paddr(paddr), .psel(psel), .penable(penable),
        .pready(pready), .prdata(prdata), .pslverr(pslverr),
        .psel0(timer_psel), .pready0(timer_pready),
        .prdata0(timer_prdata), .pslverr0(timer_pslverr),
        .psel1(conv_psel), .pready1(conv_pready),
        .prdata1(conv_prdata), .pslverr1(conv_pslverr)
    );

    p2_apb_timer #(.BASE_ADDR(32'h0010_0080), .WAIT_CYCLES(2)) timer (
        .clk(clk), .rst(rst), .paddr(paddr), .psel(timer_psel), .penable(penable),
        .pwrite(pwrite), .pwdata(pwdata), .pstrb(pstrb),
        .pready(timer_pready), .prdata(timer_prdata), .pslverr(timer_pslverr),
        .irq(timer_irq)
    );

    // Memory port idle: no job is started in this test.
    /* verilator lint_off PINCONNECTEMPTY */
    p2_conv_accel conv (
        .clk(clk), .rst(rst), .paddr(paddr), .psel(conv_psel), .penable(penable),
        .pwrite(pwrite), .pwdata(pwdata), .pstrb(pstrb),
        .pready(conv_pready), .prdata(conv_prdata), .pslverr(conv_pslverr),
        .m_arvalid(), .m_arready(1'b0), .m_araddr(), .m_arprot(), .m_arid(),
        .m_rvalid(1'b0), .m_rready(), .m_rdata(128'd0), .m_rresp(2'b00), .m_rid(8'd0),
        .m_awvalid(), .m_awready(1'b0), .m_awaddr(), .m_awprot(), .m_awid(),
        .m_wvalid(), .m_wready(1'b0), .m_wdata(), .m_wstrb(),
        .m_bvalid(1'b0), .m_bready(), .m_bresp(2'b00), .m_bid(8'd0),
        .irq(conv_irq)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    int timer_sel = 0, conv_sel = 0, none_sel = 0, max_waits = 0;

    always @(posedge clk) begin
        if (timer_psel && conv_psel) $fatal(1, "both completers selected");
        if (!psel && (timer_psel || conv_psel)) $fatal(1, "select without PSEL");
        if (psel && penable && pready) begin
            if (timer_psel) timer_sel++;
            else if (conv_psel) conv_sel++;
            else none_sel++;
        end
    end

    task automatic access(input bit write, input logic [31:0] addr, input logic [31:0] wdata,
                          output logic [31:0] rdata, output bit err, output int waits);
        @(negedge clk);
        paddr = addr; pwdata = wdata; pstrb = write ? 4'hf : 4'h0;
        pwrite = write; psel = 1; penable = 0;
        @(negedge clk);
        penable = 1;
        waits = 0;
        forever begin
            #4;
            if (pready) break;
            if (pslverr) $fatal(1, "PSLVERR during a wait state");
            waits++;
            if (waits > 10) $fatal(1, "PREADY never came at %08x", addr);
            @(negedge clk);
        end
        rdata = prdata;
        err = pslverr;
        if (waits > max_waits) max_waits = waits;
        @(negedge clk);
        psel = 0; penable = 0; pwrite = 0;
    endtask

    task automatic expect_access(input bit write, input logic [31:0] addr,
                                 input logic [31:0] wdata, input logic [31:0] exp_rdata,
                                 input bit exp_err, input int exp_waits, input string what);
        logic [31:0] rdata;
        bit err;
        int waits;
        access(write, addr, wdata, rdata, err, waits);
        if (err !== exp_err || waits != exp_waits || (!write && rdata !== exp_rdata))
            $fatal(1, "%s: addr=%08x rdata=%08x err=%0d waits=%0d, expected %08x/%0d/%0d",
                   what, addr, rdata, err, waits, exp_rdata, exp_err, exp_waits);
    endtask

    initial begin
        repeat (4) @(negedge clk);
        rst = 0;
        // Each completer keeps its own data and its own PREADY timing.
        expect_access(1, 32'h0010_0084, 32'h0000_1234, 0, 0, 2, "timer PERIOD write");
        expect_access(1, 32'h0010_00c8, 32'hcafe_f000, 0, 0, 0, "accelerator SRC write");
        expect_access(0, 32'h0010_0084, 0, 32'h0000_1234, 0, 2, "timer PERIOD read");
        expect_access(0, 32'h0010_00c8, 0, 32'hcafe_f000, 0, 0, "accelerator SRC read");
        // Each completer's own PSLVERR passes through.
        expect_access(1, 32'h0010_0088, 32'h1, 0, 1, 2, "timer COUNT is read-only");
        expect_access(1, 32'h0010_00e4, 32'h1, 0, 1, 0, "accelerator CYCLES is read-only");
        expect_access(0, 32'h0010_00fc, 0, 0, 1, 0, "accelerator reserved offset");
        // Addresses that belong to nobody: one-cycle PSLVERR, zero data.
        for (int addr = 32'h0010_0090; addr < 32'h0010_00c0; addr += 4) begin
            expect_access(0, addr, 0, 0, 1, 0, "hole read");
            expect_access(1, addr, 32'hffff_ffff, 0, 1, 0, "hole write");
        end
        expect_access(0, 32'h0010_007c, 0, 0, 1, 0, "below the timer");
        expect_access(0, 32'h0010_0100, 0, 0, 1, 0, "above the accelerator");
        // The rejected writes changed nothing.
        expect_access(0, 32'h0010_0084, 0, 32'h0000_1234, 0, 2, "timer PERIOD kept");
        expect_access(0, 32'h0010_00c8, 0, 32'hcafe_f000, 0, 0, "accelerator SRC kept");
        if (timer_irq || conv_irq) $fatal(1, "unexpected interrupt");
        if (timer_sel != 4 || conv_sel != 5 || none_sel != 26 || max_waits != 2)
            $fatal(1, "select counts timer=%0d conv=%0d none=%0d waits=%0d",
                   timer_sel, conv_sel, none_sel, max_waits);
        $display("SOC_APB_MUX_PASS timer=%0d accelerator=%0d unmapped=%0d max_waits=%0d",
                 timer_sel, conv_sel, none_sel, max_waits);
        $finish;
    end
endmodule

`default_nettype wire
