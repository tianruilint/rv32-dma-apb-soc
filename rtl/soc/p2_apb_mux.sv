// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// One APB requester to two completers. PADDR, PENABLE, PWRITE, PWDATA and
// PSTRB fan out unchanged outside this module; only PSEL is decoded here and
// the three response signals are selected. An address that belongs to neither
// completer finishes in one access cycle with PSLVERR.
module p2_apb_mux #(
    parameter logic [31:0] S0_BASE = 32'h0010_0080,
    parameter logic [31:0] S0_SIZE = 32'h10,
    parameter logic [31:0] S1_BASE = 32'h0010_00C0,
    parameter logic [31:0] S1_SIZE = 32'h40
)(
    input  wire [31:0]  paddr,
    input  wire         psel,
    input  wire         penable,
    output wire         pready,
    output wire [31:0]  prdata,
    output wire         pslverr,

    output wire         psel0,
    input  wire         pready0,
    input  wire [31:0]  prdata0,
    input  wire         pslverr0,

    output wire         psel1,
    input  wire         pready1,
    input  wire [31:0]  prdata1,
    input  wire         pslverr1
);
    wire hit0 = paddr >= S0_BASE && paddr - S0_BASE < S0_SIZE;
    wire hit1 = paddr >= S1_BASE && paddr - S1_BASE < S1_SIZE;

    assign psel0 = psel && hit0;
    assign psel1 = psel && hit1;

    assign pready  = hit0 ? pready0  : hit1 ? pready1  : 1'b1;
    assign prdata  = hit0 ? prdata0  : hit1 ? prdata1  : 32'd0;
    assign pslverr = hit0 ? pslverr0 : hit1 ? pslverr1 : (psel && penable);
endmodule

`default_nettype wire
