// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// Static top: clock, reset, DUT, the APB interface and a memory responder
// for the accelerator's master port. Everything else is UVM.
module conv_tb_top;
    import uvm_pkg::*;
    import conv_pkg::*;

    parameter int LANES = 4;

    bit clk = 0;
    always #5 clk = ~clk;

    apb_if bus (clk);

    logic         m_arvalid, m_arready, m_rvalid, m_rready;
    logic         m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid, m_bready;
    logic [31:0]  m_araddr, m_awaddr;
    logic [2:0]   m_arprot, m_awprot;
    logic [7:0]   m_arid, m_awid, m_rid, m_bid;
    logic [127:0] m_rdata, m_wdata;
    logic [15:0]  m_wstrb;
    logic [1:0]   m_rresp, m_bresp;

    p2_conv_accel #(.BASE_ADDR(32'h0010_00C0), .LANES(LANES)) dut (
        .clk(clk), .rst(bus.rst),
        .paddr(bus.paddr), .psel(bus.psel), .penable(bus.penable),
        .pwrite(bus.pwrite), .pwdata(bus.pwdata), .pstrb(bus.pstrb),
        .pready(bus.pready), .prdata(bus.prdata), .pslverr(bus.pslverr),
        .m_arvalid(m_arvalid), .m_arready(m_arready), .m_araddr(m_araddr),
        .m_arprot(m_arprot), .m_arid(m_arid),
        .m_rvalid(m_rvalid), .m_rready(m_rready), .m_rdata(m_rdata),
        .m_rresp(m_rresp), .m_rid(m_rid),
        .m_awvalid(m_awvalid), .m_awready(m_awready), .m_awaddr(m_awaddr),
        .m_awprot(m_awprot), .m_awid(m_awid),
        .m_wvalid(m_wvalid), .m_wready(m_wready), .m_wdata(m_wdata), .m_wstrb(m_wstrb),
        .m_bvalid(m_bvalid), .m_bready(m_bready), .m_bresp(m_bresp), .m_bid(m_bid),
        .irq(bus.irq)
    );

    // Memory responder backed by conv_ram, with random stalls on every
    // request channel. Always answers OKAY; error responses are covered by
    // tb/soc_conv_tb.sv.
    logic        aw_seen, w_seen;
    logic [31:0] awaddr_q;
    logic [127:0] wdata_q;
    logic [2:0]  stall;
    assign m_arready = !bus.rst && !m_rvalid && !stall[0];
    assign m_awready = !bus.rst && !aw_seen && !m_bvalid && !stall[1];
    assign m_wready  = !bus.rst && !w_seen && !m_bvalid && !stall[2];
    assign m_rresp = 2'b00;
    assign m_bresp = 2'b00;

    always @(posedge clk) begin
        stall <= 3'($urandom) & 3'($urandom);
        if (bus.rst) begin
            m_rvalid <= 1'b0; m_bvalid <= 1'b0; aw_seen <= 1'b0; w_seen <= 1'b0;
        end else begin
            if (m_arvalid && m_arready) begin
                m_rdata <= conv_ram::read_beat(m_araddr);
                m_rid <= m_arid;
                m_rvalid <= 1'b1;
            end
            if (m_rvalid && m_rready) m_rvalid <= 1'b0;
            if (m_awvalid && m_awready) begin
                aw_seen <= 1'b1; awaddr_q <= m_awaddr; m_bid <= m_awid;
            end
            if (m_wvalid && m_wready) begin
                w_seen <= 1'b1; wdata_q <= m_wdata;
            end
            if (aw_seen && w_seen) begin
                conv_ram::write_beat(awaddr_q, wdata_q);
                aw_seen <= 1'b0; w_seen <= 1'b0; m_bvalid <= 1'b1;
            end
            if (m_bvalid && m_bready) m_bvalid <= 1'b0;
        end
    end

    initial begin
        bus.rst = 1'b1;
        repeat (5) @(posedge clk);
        bus.rst <= 1'b0;
    end

    initial begin
        uvm_config_db#(virtual apb_if)::set(null, "uvm_test_top.env.agent.*", "vif", bus);
        $display("conv_tb_top: LANES=%0d", LANES);
        run_test("conv_reg_test");
    end
endmodule

`default_nettype wire
