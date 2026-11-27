// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// Static top: clock, reset, DUT, interface. Everything else is UVM.
// WAITS sets the timer's PREADY wait states (override with vsim -gWAITS=2).
module tb_top;
    import uvm_pkg::*;
    import timer_pkg::*;

    parameter int WAITS = 0;

    bit clk = 0;
    always #5 clk = ~clk;

    apb_if bus (clk);

    p2_apb_timer #(.BASE_ADDR(32'h0010_0080), .WAIT_CYCLES(WAITS)) dut (
        .clk    (clk),
        .rst    (bus.rst),
        .paddr  (bus.paddr),
        .psel   (bus.psel),
        .penable(bus.penable),
        .pwrite (bus.pwrite),
        .pwdata (bus.pwdata),
        .pstrb  (bus.pstrb),
        .pready (bus.pready),
        .prdata (bus.prdata),
        .pslverr(bus.pslverr),
        .irq    (bus.irq)
    );

    initial begin
        bus.rst = 1'b1;
        repeat (5) @(posedge clk);
        bus.rst <= 1'b0;
    end

    initial begin
        uvm_config_db#(virtual apb_if)::set(null, "uvm_test_top.env.agent.*", "vif", bus);
        $display("tb_top: WAITS=%0d", WAITS);
        run_test("timer_smoke_test");
    end
endmodule

`default_nettype wire
