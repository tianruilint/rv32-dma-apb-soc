// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// Memory-to-memory int8 3x3 convolution with zero padding.
// Function, register map and schedule: docs/CONV_ACCEL_SPEC.md.
//
// Control is a 32-bit APB slave (PREADY is always 1). Data moves over a
// single-beat 128-bit memory master with the same AR->R / AW+W->B pattern as
// p2_dma.sv, so one beat carries 16 pixels.
//
// Three 64-byte row buffers hold rows y-1, y and y+1. A row is fetched into
// next_q, output row y is computed and written beat by beat, then the buffers
// rotate. Rows outside the image are a zeroed buffer.
module p2_conv_accel #(
    parameter logic [31:0] BASE_ADDR = 32'h0010_00C0,
    parameter int          LANES     = 4      // 1, 2, 4, 8 or 16 pixels per clock
)(
    input  wire          clk,
    input  wire          rst,
    // APB slave
    input  wire [31:0]   paddr,
    input  wire          psel,
    input  wire          penable,
    input  wire          pwrite,
    input  wire [31:0]   pwdata,
    input  wire [3:0]    pstrb,
    output wire          pready,
    output logic [31:0]  prdata,
    output wire          pslverr,
    // Memory master
    output wire          m_arvalid,
    input  wire          m_arready,
    output wire [31:0]   m_araddr,
    output wire [2:0]    m_arprot,
    output wire [7:0]    m_arid,
    input  wire          m_rvalid,
    output wire          m_rready,
    input  wire [127:0]  m_rdata,
    input  wire [1:0]    m_rresp,
    input  wire [7:0]    m_rid,
    output wire          m_awvalid,
    input  wire          m_awready,
    output wire [31:0]   m_awaddr,
    output wire [2:0]    m_awprot,
    output wire [7:0]    m_awid,
    output wire          m_wvalid,
    input  wire          m_wready,
    output wire [127:0]  m_wdata,
    output wire [15:0]   m_wstrb,
    input  wire          m_bvalid,
    output wire          m_bready,
    input  wire [1:0]    m_bresp,
    input  wire [7:0]    m_bid,
    output wire          irq
);
    localparam logic [1:0] RESP_OKAY = 2'b00;
    localparam logic [7:0] CONV_ID   = 8'h40;
    localparam int         STEPS     = 16 / LANES;   // clocks per 16-pixel beat

    localparam logic [3:0] REG_CTRL    = 4'd0;
    localparam logic [3:0] REG_STATUS  = 4'd1;
    localparam logic [3:0] REG_SRC     = 4'd2;
    localparam logic [3:0] REG_DST     = 4'd3;
    localparam logic [3:0] REG_DIM     = 4'd4;
    localparam logic [3:0] REG_KERNEL0 = 4'd5;
    localparam logic [3:0] REG_KERNEL1 = 4'd6;
    localparam logic [3:0] REG_KERNEL2 = 4'd7;
    localparam logic [3:0] REG_BIAS    = 4'd8;
    localparam logic [3:0] REG_CYCLES  = 4'd9;

    typedef enum logic [2:0] {
        ST_IDLE,
        ST_RD_ADDR,     // AR for one beat of the row being fetched
        ST_RD_RESP,     // R into next_q
        ST_ROW_READY,   // a whole row is in next_q
        ST_LOAD,        // copy one beat (plus its two neighbours) into the strips
        ST_COMPUTE,     // feed the data path, collect the output beat
        ST_WR_SEND,     // AW and W, accepted independently
        ST_WR_RESP      // B
    } state_t;

    // ------------------------------------------------------------ registers
    state_t        state_q;
    logic [31:0]   src_q, dst_q, cycles_q;
    logic [7:0]    w_q, h_q;
    logic [71:0]   kernel_q;
    logic [15:0]   bias_q;
    logic [3:0]    shift_q;
    logic          irq_en_q, relu_q;
    logic          busy_q, done_q, error_q, irq_pending_q, start_reject_q;

    logic [31:0]   rd_ptr_q, wr_ptr_q;
    logic [7:0]    row_q;            // output row being produced
    logic [1:0]    beat_q;           // beat inside the row
    logic          prime_q;          // row 0 is being fetched
    logic [511:0]  prev_q, cur_q, next_q;
    logic [143:0]  strip_p_q, strip_c_q, strip_n_q;
    logic [4:0]    step_q, out_cnt_q;
    logic [127:0]  wbeat_q;
    logic          aw_seen_q, w_seen_q;

    // ----------------------------------------------------------- APB decode
    wire        in_window = paddr[31:6] == BASE_ADDR[31:6];
    wire        aligned   = paddr[1:0] == 2'b00;
    wire [3:0]  offset    = paddr[5:2];
    wire        transfer  = psel && penable;
    wire        wr        = transfer && pwrite && in_window && aligned;

    // A legal job: W in {16,32,48,64}, H in 1..64, both regions 16-byte
    // aligned, inside the first 1 MiB and not overlapping.
    wire        w_ok      = w_q[3:0] == 4'd0 && w_q != 8'd0 && w_q <= 8'd64;
    wire        h_ok      = h_q != 8'd0 && h_q <= 8'd64;
    wire [15:0] size      = {8'd0, w_q} * {8'd0, h_q};
    wire [32:0] src_end   = {1'b0, src_q} + {17'd0, size};
    wire [32:0] dst_end   = {1'b0, dst_q} + {17'd0, size};
    wire        cfg_valid_d = w_ok && h_ok &&
                            src_q[3:0] == 4'd0 && dst_q[3:0] == 4'd0 &&
                            src_end <= 33'h0_0010_0000 &&
                            dst_end <= 33'h0_0010_0000 &&
                            (src_end <= {1'b0, dst_q} || dst_end <= {1'b0, src_q});

    // The check above is a multiply, two 33-bit adds and four compares. It is
    // registered so that it is not in the path to PSLVERR. The registers it
    // reads change only on an APB write, and the next APB transfer has a
    // setup cycle before its access cycle, so cfg_valid_q is always up to
    // date when a START is evaluated.
    logic cfg_valid_q;

    logic wr_err, rd_err;
    always_comb begin
        wr_err = 1'b0;
        if (!in_window || !aligned) wr_err = 1'b1;
        else begin
            case (offset)
                REG_CTRL: if (pstrb[0]) begin
                    // START needs an idle engine and a legal configuration.
                    // RELU_EN belongs to the running job and cannot change.
                    if (pwdata[0])   wr_err = busy_q || !cfg_valid_q;
                    else if (busy_q) wr_err = pwdata[2] != relu_q;
                end
                REG_STATUS: wr_err = 1'b0;
                REG_SRC, REG_DST, REG_DIM, REG_KERNEL0, REG_KERNEL1,
                REG_KERNEL2, REG_BIAS: wr_err = busy_q;
                default: wr_err = 1'b1;       // CYCLES is read-only
            endcase
        end
        rd_err = !in_window || !aligned || offset > REG_CYCLES;
    end

    assign pready  = 1'b1;
    assign pslverr = transfer && (pwrite ? wr_err : rd_err);
    assign irq     = irq_en_q && irq_pending_q;

    always_comb begin
        prdata = 32'd0;
        // A read that ends in PSLVERR returns zero.
        if (psel && !pwrite && in_window && aligned) begin
            case (offset)
                REG_CTRL:    prdata = {29'd0, relu_q, irq_en_q, 1'b0};
                REG_STATUS:  prdata = {27'd0, start_reject_q, irq_pending_q,
                                       error_q, done_q, busy_q};
                REG_SRC:     prdata = src_q;
                REG_DST:     prdata = dst_q;
                REG_DIM:     prdata = {16'd0, h_q, w_q};
                REG_KERNEL0: prdata = kernel_q[31:0];
                REG_KERNEL1: prdata = kernel_q[63:32];
                REG_KERNEL2: prdata = {12'd0, shift_q, 8'd0, kernel_q[71:64]};
                REG_BIAS:    prdata = {16'd0, bias_q};
                REG_CYCLES:  prdata = cycles_q;
                default:     prdata = 32'd0;
            endcase
        end
    end

    function automatic logic [31:0] merge_word(
        input logic [31:0] old_word,
        input logic [31:0] new_word,
        input logic [3:0]  byte_en
    );
        merge_word = old_word;
        for (int i = 0; i < 4; i++) begin
            if (byte_en[i]) merge_word[i*8 +: 8] = new_word[i*8 +: 8];
        end
    endfunction

    // ------------------------------------------------------------ data path
    // A strip is one beat with its left and right neighbour:
    //   [7:0] column 16*beat-1, [135:8] the 16 pixels, [143:136] column 16*beat+16.
    // Columns outside the row are zero: the left one explicitly, the right one
    // because a row buffer is cleared before a row is fetched into it and a
    // fetch only writes the first W bytes. Lane l reads bytes l, l+1, l+2, and
    // the strips shift right by LANES bytes per clock.
    wire [1:0]   last_beat = w_q[5:4] - 2'd1;      // W/16 - 1 (W = 64 wraps to 3)
    wire         beat_last = beat_q == last_beat;

    function automatic logic [143:0] strip_of(
        input logic [511:0] row,
        input logic [1:0]   beat
    );
        logic [7:0]   left, right;
        logic [127:0] body;
        case (beat)
            2'd0: begin left = 8'd0;          body = row[127:0];   right = row[135:128]; end
            2'd1: begin left = row[127:120];  body = row[255:128]; right = row[263:256]; end
            2'd2: begin left = row[255:248];  body = row[383:256]; right = row[391:384]; end
            default: begin left = row[383:376]; body = row[511:384]; right = 8'd0; end
        endcase
        strip_of = {right, body, left};
    endfunction

    wire              dp_in_valid = state_q == ST_COMPUTE && step_q < 5'(STEPS);
    wire              dp_out_valid;
    wire [LANES*8-1:0] dp_out;
    wire [LANES*72-1:0] dp_win;

    for (genvar lane = 0; lane < LANES; lane++) begin : g_window
        for (genvar col = 0; col < 3; col++) begin : g_col
            assign dp_win[(9*lane + 0 + col)*8 +: 8] = strip_p_q[(lane + col)*8 +: 8];
            assign dp_win[(9*lane + 3 + col)*8 +: 8] = strip_c_q[(lane + col)*8 +: 8];
            assign dp_win[(9*lane + 6 + col)*8 +: 8] = strip_n_q[(lane + col)*8 +: 8];
        end
    end

    p2_conv_datapath #(.LANES(LANES)) datapath (
        .clk(clk), .rst(rst),
        .in_valid(dp_in_valid), .win(dp_win),
        .kernel(kernel_q), .bias(bias_q), .shift(shift_q), .relu(relu_q),
        .out_valid(dp_out_valid), .out(dp_out)
    );

    // Results arrive lowest column first and are shifted in from the top, so
    // after STEPS results the first one sits in byte 0.
    logic [127:0] wbeat_next;
    if (LANES == 16) begin : g_wbeat_full
        assign wbeat_next = dp_out;
    end else begin : g_wbeat_shift
        assign wbeat_next = {dp_out, wbeat_q[127:LANES*8]};
    end

    // -------------------------------------------------------- memory master
    assign m_arvalid = !rst && state_q == ST_RD_ADDR;
    assign m_araddr  = rd_ptr_q;
    assign m_arprot  = 3'b000;
    assign m_arid    = CONV_ID;
    assign m_rready  = !rst && state_q == ST_RD_RESP;
    assign m_awvalid = !rst && state_q == ST_WR_SEND && !aw_seen_q;
    assign m_awaddr  = wr_ptr_q;
    assign m_awprot  = 3'b000;
    assign m_awid    = CONV_ID;
    assign m_wvalid  = !rst && state_q == ST_WR_SEND && !w_seen_q;
    assign m_wdata   = wbeat_q;
    assign m_wstrb   = 16'hffff;
    assign m_bready  = !rst && state_q == ST_WR_RESP;

    wire aw_done = aw_seen_q || (m_awvalid && m_awready);
    wire w_done  = w_seen_q  || (m_wvalid && m_wready);

    always_ff @(posedge clk) begin
        if (rst) begin
            state_q <= ST_IDLE;
            cfg_valid_q <= 1'b0;
            src_q <= 32'd0;
            dst_q <= 32'd0;
            cycles_q <= 32'd0;
            w_q <= 8'd0;
            h_q <= 8'd0;
            kernel_q <= 72'd0;
            bias_q <= 16'd0;
            shift_q <= 4'd0;
            irq_en_q <= 1'b0;
            relu_q <= 1'b0;
            busy_q <= 1'b0;
            done_q <= 1'b0;
            error_q <= 1'b0;
            irq_pending_q <= 1'b0;
            start_reject_q <= 1'b0;
            rd_ptr_q <= 32'd0;
            wr_ptr_q <= 32'd0;
            row_q <= 8'd0;
            beat_q <= 2'd0;
            prime_q <= 1'b0;
            prev_q <= 512'd0;
            cur_q <= 512'd0;
            next_q <= 512'd0;
            strip_p_q <= 144'd0;
            strip_c_q <= 144'd0;
            strip_n_q <= 144'd0;
            step_q <= 5'd0;
            out_cnt_q <= 5'd0;
            wbeat_q <= 128'd0;
            aw_seen_q <= 1'b0;
            w_seen_q <= 1'b0;
        end else begin
            if (busy_q) cycles_q <= cycles_q + 32'd1;
            cfg_valid_q <= cfg_valid_d;

            // ---- APB writes. The job FSM below is written later in this
            // block, so a hardware event wins over a same-cycle W1C.
            if (wr) begin
                case (offset)
                    REG_CTRL: if (pstrb[0]) begin
                        if (pwdata[0]) begin
                            if (busy_q) begin
                                start_reject_q <= 1'b1;
                            end else begin
                                irq_en_q <= pwdata[1];
                                relu_q <= pwdata[2];
                                start_reject_q <= 1'b0;
                                done_q <= 1'b0;
                                if (cfg_valid_q) begin
                                    busy_q <= 1'b1;
                                    error_q <= 1'b0;
                                    irq_pending_q <= 1'b0;
                                    cycles_q <= 32'd0;
                                    rd_ptr_q <= src_q;
                                    wr_ptr_q <= dst_q;
                                    row_q <= 8'd0;
                                    beat_q <= 2'd0;
                                    prime_q <= 1'b1;
                                    prev_q <= 512'd0;
                                    cur_q <= 512'd0;
                                    next_q <= 512'd0;
                                    state_q <= ST_RD_ADDR;
                                end else begin
                                    error_q <= 1'b1;
                                    irq_pending_q <= 1'b1;
                                end
                            end
                        end else if (!busy_q) begin
                            irq_en_q <= pwdata[1];
                            relu_q <= pwdata[2];
                        end else if (pwdata[2] == relu_q) begin
                            irq_en_q <= pwdata[1];
                        end
                    end
                    REG_STATUS: if (pstrb[0]) begin
                        if (pwdata[1]) done_q <= 1'b0;
                        if (pwdata[2]) error_q <= 1'b0;
                        if (pwdata[3]) irq_pending_q <= 1'b0;
                        if (pwdata[4]) start_reject_q <= 1'b0;
                    end
                    REG_SRC: if (!busy_q) src_q <= merge_word(src_q, pwdata, pstrb);
                    REG_DST: if (!busy_q) dst_q <= merge_word(dst_q, pwdata, pstrb);
                    REG_DIM: if (!busy_q) begin
                        if (pstrb[0]) w_q <= pwdata[7:0];
                        if (pstrb[1]) h_q <= pwdata[15:8];
                    end
                    REG_KERNEL0: if (!busy_q)
                        kernel_q[31:0] <= merge_word(kernel_q[31:0], pwdata, pstrb);
                    REG_KERNEL1: if (!busy_q)
                        kernel_q[63:32] <= merge_word(kernel_q[63:32], pwdata, pstrb);
                    REG_KERNEL2: if (!busy_q) begin
                        if (pstrb[0]) kernel_q[71:64] <= pwdata[7:0];
                        if (pstrb[2]) shift_q <= pwdata[19:16];
                    end
                    REG_BIAS: if (!busy_q) begin
                        if (pstrb[0]) bias_q[7:0] <= pwdata[7:0];
                        if (pstrb[1]) bias_q[15:8] <= pwdata[15:8];
                    end
                    default: ;
                endcase
            end

            // ---- job FSM
            case (state_q)
                ST_IDLE: ;

                ST_RD_ADDR: if (m_arready) state_q <= ST_RD_RESP;

                ST_RD_RESP: if (m_rvalid) begin
                    if (m_rresp != RESP_OKAY || m_rid != CONV_ID) begin
                        state_q <= ST_IDLE;
                        busy_q <= 1'b0;
                        error_q <= 1'b1;
                        irq_pending_q <= 1'b1;
                    end else begin
                        case (beat_q)
                            2'd0: next_q[127:0]   <= m_rdata;
                            2'd1: next_q[255:128] <= m_rdata;
                            2'd2: next_q[383:256] <= m_rdata;
                            default: next_q[511:384] <= m_rdata;
                        endcase
                        rd_ptr_q <= rd_ptr_q + 32'd16;
                        if (beat_last) begin
                            beat_q <= 2'd0;
                            state_q <= ST_ROW_READY;
                        end else begin
                            beat_q <= beat_q + 2'd1;
                            state_q <= ST_RD_ADDR;
                        end
                    end
                end

                ST_ROW_READY: begin
                    if (prime_q) begin
                        // Row 0 becomes the centre row; the row above it is zero.
                        prime_q <= 1'b0;
                        cur_q <= next_q;
                        next_q <= 512'd0;
                        state_q <= (h_q > 8'd1) ? ST_RD_ADDR : ST_LOAD;
                    end else begin
                        state_q <= ST_LOAD;
                    end
                end

                ST_LOAD: begin
                    strip_p_q <= strip_of(prev_q, beat_q);
                    strip_c_q <= strip_of(cur_q, beat_q);
                    strip_n_q <= strip_of(next_q, beat_q);
                    step_q <= 5'd0;
                    out_cnt_q <= 5'd0;
                    state_q <= ST_COMPUTE;
                end

                ST_COMPUTE: begin
                    if (dp_in_valid) begin
                        strip_p_q <= strip_p_q >> (8*LANES);
                        strip_c_q <= strip_c_q >> (8*LANES);
                        strip_n_q <= strip_n_q >> (8*LANES);
                        step_q <= step_q + 5'd1;
                    end
                    if (dp_out_valid) begin
                        wbeat_q <= wbeat_next;
                        out_cnt_q <= out_cnt_q + 5'd1;
                        if (out_cnt_q == 5'(STEPS - 1)) begin
                            aw_seen_q <= 1'b0;
                            w_seen_q <= 1'b0;
                            state_q <= ST_WR_SEND;
                        end
                    end
                end

                ST_WR_SEND: begin
                    if (m_awvalid && m_awready) aw_seen_q <= 1'b1;
                    if (m_wvalid && m_wready)   w_seen_q <= 1'b1;
                    if (aw_done && w_done) state_q <= ST_WR_RESP;
                end

                ST_WR_RESP: if (m_bvalid) begin
                    if (m_bresp != RESP_OKAY || m_bid != CONV_ID) begin
                        state_q <= ST_IDLE;
                        busy_q <= 1'b0;
                        error_q <= 1'b1;
                        irq_pending_q <= 1'b1;
                    end else begin
                        wr_ptr_q <= wr_ptr_q + 32'd16;
                        if (!beat_last) begin
                            beat_q <= beat_q + 2'd1;
                            state_q <= ST_LOAD;
                        end else if (row_q + 8'd1 == h_q) begin
                            state_q <= ST_IDLE;
                            busy_q <= 1'b0;
                            done_q <= 1'b1;
                            irq_pending_q <= 1'b1;
                        end else begin
                            // Next output row: slide the three-row window down.
                            prev_q <= cur_q;
                            cur_q <= next_q;
                            next_q <= 512'd0;
                            row_q <= row_q + 8'd1;
                            beat_q <= 2'd0;
                            // The new centre row is row_q+1; fetch row_q+2 if
                            // it exists, otherwise the row below is zero.
                            state_q <= (row_q + 8'd2 < h_q) ? ST_RD_ADDR : ST_LOAD;
                        end
                    end
                end

                default: state_q <= ST_IDLE;
            endcase
        end
    end
endmodule

`default_nettype wire
