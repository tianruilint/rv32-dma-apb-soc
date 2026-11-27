// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// Arithmetic of the 3x3 convolution accelerator: LANES output pixels per
// clock through three register stages.
//
//   S1  nine signed 8x8 products per lane
//   S2  sum of the nine products plus the bias (signed 20-bit, cannot overflow:
//       9 * 128 * 128 + 32767 < 2^19)
//   S3  round half up, arithmetic shift, clamp to int8, optional ReLU
//
// win holds, for lane l and tap t = 3*row + col, the pixel at bits
// [(9*l + t)*8 +: 8]. Tap t is multiplied by kernel[t*8 +: 8].
// kernel, bias, shift and relu must be stable while data is in the pipeline.
module p2_conv_datapath #(
    parameter int LANES = 4
)(
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    in_valid,
    input  wire [LANES*72-1:0]     win,
    input  wire [71:0]             kernel,
    input  wire [15:0]             bias,      // signed 16-bit
    input  wire [3:0]              shift,
    input  wire                    relu,
    output wire                    out_valid,
    output wire [LANES*8-1:0]      out
);
    logic [2:0] valid_q;
    assign out_valid = valid_q[2];

    always_ff @(posedge clk) begin
        if (rst) valid_q <= 3'b000;
        else     valid_q <= {valid_q[1:0], in_valid};
    end

    // Rounding constant 2^(shift-1), or 0 when shift is 0.
    wire signed [20:0] round_const =
        (shift == 4'd0) ? 21'sd0 : $signed(21'd1 << (shift - 4'd1));

    for (genvar lane = 0; lane < LANES; lane++) begin : g_lane
        logic [9*16-1:0]    prod_q;   // nine signed 16-bit products
        logic signed [19:0] acc_q;
        logic signed [7:0]  out_q;

        logic signed [19:0] sum;
        logic signed [20:0] rounded;
        logic signed [20:0] shifted;
        logic signed [7:0]  clamped;

        always_comb begin
            sum = 20'($signed(bias));
            for (int tap = 0; tap < 9; tap++)
                sum = sum + 20'($signed(prod_q[tap*16 +: 16]));

            rounded = 21'(acc_q) + round_const;
            shifted = rounded >>> shift;
            if (shifted > 21'sd127)       clamped = 8'sd127;
            else if (shifted < -21'sd128) clamped = -8'sd128;
            else                          clamped = shifted[7:0];
            if (relu && clamped[7]) clamped = 8'sd0;
        end

        // The data registers carry no reset: valid_q qualifies them.
        always_ff @(posedge clk) begin
            for (int tap = 0; tap < 9; tap++) begin
                prod_q[tap*16 +: 16] <= $signed(win[(9*lane + tap)*8 +: 8]) *
                                        $signed(kernel[tap*8 +: 8]);
            end
            acc_q <= sum;
            out_q <= clamped;
        end

        assign out[lane*8 +: 8] = out_q;
    end
endmodule

`default_nettype wire
