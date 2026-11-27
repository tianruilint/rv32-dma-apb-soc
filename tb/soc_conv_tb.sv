// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// Unit test for p2_conv_accel. Expected images come from
// scripts/conv_model.py (+VECTORS=file); nothing here recomputes the
// convolution. The memory model below can stall every channel, reorder AW/W
// acceptance and inject error responses.
module soc_conv_tb #(
    parameter int LANES = 4
);
    localparam logic [31:0] BASE = 32'h0010_00C0;
    localparam logic [31:0] CTRL = BASE + 32'h00, STATUS = BASE + 32'h04,
                            SRC = BASE + 32'h08, DST = BASE + 32'h0C,
                            DIM = BASE + 32'h10, KERNEL0 = BASE + 32'h14,
                            KERNEL1 = BASE + 32'h18, KERNEL2 = BASE + 32'h1C,
                            BIAS = BASE + 32'h20, CYCLES = BASE + 32'h24;
    localparam logic [31:0] ST_BUSY = 32'h1, ST_DONE = 32'h2, ST_ERROR = 32'h4,
                            ST_IRQ = 32'h8, ST_REJECT = 32'h10;
    localparam logic [7:0]  GUARD = 8'ha5;
    // Encodings of state_t in p2_conv_accel (declaration order).
    localparam logic [2:0]  S_RD_RESP = 3'd2, S_COMPUTE = 3'd5,
                            S_WR_SEND = 3'd6, S_WR_RESP = 3'd7;

    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic rst = 1'b1;

    logic [31:0] paddr = '0, pwdata = '0;
    logic [3:0]  pstrb = '0;
    logic        psel = 1'b0, penable = 1'b0, pwrite = 1'b0;
    wire         pready, pslverr, irq;
    wire  [31:0] prdata;
    p2_axil_if mem_bus();

    p2_conv_accel #(.BASE_ADDR(BASE), .LANES(LANES)) dut (
        .clk(clk), .rst(rst),
        .paddr(paddr), .psel(psel), .penable(penable), .pwrite(pwrite),
        .pwdata(pwdata), .pstrb(pstrb), .pready(pready), .prdata(prdata),
        .pslverr(pslverr),
        .m_arvalid(mem_bus.arvalid), .m_arready(mem_bus.arready),
        .m_araddr(mem_bus.araddr), .m_arprot(mem_bus.arprot), .m_arid(mem_bus.arid),
        .m_rvalid(mem_bus.rvalid), .m_rready(mem_bus.rready),
        .m_rdata(mem_bus.rdata), .m_rresp(mem_bus.rresp), .m_rid(mem_bus.rid),
        .m_awvalid(mem_bus.awvalid), .m_awready(mem_bus.awready),
        .m_awaddr(mem_bus.awaddr), .m_awprot(mem_bus.awprot), .m_awid(mem_bus.awid),
        .m_wvalid(mem_bus.wvalid), .m_wready(mem_bus.wready),
        .m_wdata(mem_bus.wdata), .m_wstrb(mem_bus.wstrb),
        .m_bvalid(mem_bus.bvalid), .m_bready(mem_bus.bready),
        .m_bresp(mem_bus.bresp), .m_bid(mem_bus.bid),
        .irq(irq)
    );

    // The protocol monitor rejects a response whose ID was never requested,
    // which is exactly what the wrong-ID tests inject. It therefore watches a
    // copy of the bus that carries the uncorrupted response IDs.
    p2_axil_if chk_bus();
    assign chk_bus.awvalid = mem_bus.awvalid;  assign chk_bus.awready = mem_bus.awready;
    assign chk_bus.awaddr  = mem_bus.awaddr;   assign chk_bus.awprot  = mem_bus.awprot;
    assign chk_bus.awid    = mem_bus.awid;
    assign chk_bus.wvalid  = mem_bus.wvalid;   assign chk_bus.wready  = mem_bus.wready;
    assign chk_bus.wdata   = mem_bus.wdata;    assign chk_bus.wstrb   = mem_bus.wstrb;
    assign chk_bus.bvalid  = mem_bus.bvalid;   assign chk_bus.bready  = mem_bus.bready;
    assign chk_bus.bresp   = mem_bus.bresp;    assign chk_bus.bid     = wr_id;
    assign chk_bus.arvalid = mem_bus.arvalid;  assign chk_bus.arready = mem_bus.arready;
    assign chk_bus.araddr  = mem_bus.araddr;   assign chk_bus.arprot  = mem_bus.arprot;
    assign chk_bus.arid    = mem_bus.arid;
    assign chk_bus.rvalid  = mem_bus.rvalid;   assign chk_bus.rready  = mem_bus.rready;
    assign chk_bus.rdata   = mem_bus.rdata;    assign chk_bus.rresp   = mem_bus.rresp;
    assign chk_bus.rid     = rd_id;
    soc_protocol_checker #(.NAME("conv_mem")) mem_check (
        .clk(clk), .rst(rst), .bus(chk_bus)
    );

    // ------------------------------------------------------------ memory model
    logic [127:0] ram [0:65535];
    logic [31:0]  rng = 32'h1234abcd;
    bit           stall = 0;
    int           wr_order = 0;        // 1: W only after AW, 2: AW only after W
    int           rd_count = 0, wr_count = 0;
    int           inject_rd_at = -1, inject_wr_at = -1;
    bit           inject_badid = 0;
    logic [1:0]   inject_resp = 2'b10;

    bit           rd_pending = 0, rd_valid = 0;
    int           rd_wait = 0;
    logic [127:0] rd_data = '0;
    logic [1:0]   rd_resp = '0;
    logic [7:0]   rd_id = '0;
    bit           rd_flip = 0, wr_flip = 0;   // corrupt the returned ID
    bit           aw_seen = 0, w_seen = 0, wr_pending = 0, wr_valid = 0;
    int           wr_wait = 0;
    logic [31:0]  wr_addr = '0;
    logic [127:0] wr_data = '0;
    logic [15:0]  wr_strb = '0;
    logic [1:0]   wr_resp = '0;
    logic [7:0]   wr_id = '0;

    assign mem_bus.arready = !rst && !rd_pending && !rd_valid && (!stall || rng[0]);
    assign mem_bus.rvalid  = rd_valid;
    assign mem_bus.rdata   = rd_data;
    assign mem_bus.rresp   = rd_resp;
    assign mem_bus.rid     = rd_id ^ {7'd0, rd_flip};
    assign mem_bus.awready = !rst && !aw_seen && !wr_pending && !wr_valid &&
                             (!stall || rng[3]) && (wr_order != 2 || w_seen);
    assign mem_bus.wready  = !rst && !w_seen && !wr_pending && !wr_valid &&
                             (!stall || rng[7]) && (wr_order != 1 || aw_seen);
    assign mem_bus.bvalid  = wr_valid;
    assign mem_bus.bresp   = wr_resp;
    assign mem_bus.bid     = wr_id ^ {7'd0, wr_flip};

    int aw_first = 0, w_first = 0, same_cycle_aww = 0;

    always @(posedge clk) begin
        rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
        if (rst) begin
            rd_pending <= 0; rd_valid <= 0; aw_seen <= 0; w_seen <= 0;
            wr_pending <= 0; wr_valid <= 0;
        end else begin
            // Read channel
            if (mem_bus.arvalid && mem_bus.arready) begin
                if (mem_bus.araddr[31:20] != 0 || mem_bus.araddr[3:0] != 0 ||
                    mem_bus.arid != 8'h40 || mem_bus.arprot != 3'b000)
                    $fatal(1, "bad AR addr=%08x id=%02x", mem_bus.araddr, mem_bus.arid);
                rd_pending <= 1;
                rd_wait <= stall ? int'(rng[10:8]) : 0;
                rd_data <= ram[mem_bus.araddr[19:4]];
                rd_resp <= 2'b00;
                rd_id <= mem_bus.arid;
                rd_flip <= 0;
                if (rd_count == inject_rd_at) begin
                    if (inject_badid) rd_flip <= 1;
                    else rd_resp <= inject_resp;
                end
                rd_count <= rd_count + 1;
            end else if (rd_pending) begin
                if (rd_wait == 0) begin rd_pending <= 0; rd_valid <= 1; end
                else rd_wait <= rd_wait - 1;
            end
            if (mem_bus.rvalid && mem_bus.rready) rd_valid <= 0;

            // Write channel
            if (mem_bus.awvalid && mem_bus.awready) begin
                if (mem_bus.awaddr[31:20] != 0 || mem_bus.awaddr[3:0] != 0 ||
                    mem_bus.awid != 8'h40 || mem_bus.awprot != 3'b000)
                    $fatal(1, "bad AW addr=%08x id=%02x", mem_bus.awaddr, mem_bus.awid);
                aw_seen <= 1;
                wr_addr <= mem_bus.awaddr;
                wr_id <= mem_bus.awid;
                if (!(mem_bus.wvalid && mem_bus.wready) && !w_seen) aw_first++;
            end
            if (mem_bus.wvalid && mem_bus.wready) begin
                if (mem_bus.wstrb != 16'hffff) $fatal(1, "bad WSTRB %04x", mem_bus.wstrb);
                w_seen <= 1;
                wr_data <= mem_bus.wdata;
                wr_strb <= mem_bus.wstrb;
                if (!(mem_bus.awvalid && mem_bus.awready) && !aw_seen) w_first++;
                if (mem_bus.awvalid && mem_bus.awready) same_cycle_aww++;
            end
            if (aw_seen && w_seen) begin
                aw_seen <= 0;
                w_seen <= 0;
                wr_pending <= 1;
                wr_wait <= stall ? int'(rng[14:12]) : 0;
                wr_resp <= 2'b00;
                wr_flip <= 0;
                if (wr_count == inject_wr_at) begin
                    if (inject_badid) wr_flip <= 1;
                    else wr_resp <= inject_resp;
                end else begin
                    ram[wr_addr[19:4]] <= wr_data;
                end
                wr_count <= wr_count + 1;
            end else if (wr_pending) begin
                if (wr_wait == 0) begin wr_pending <= 0; wr_valid <= 1; end
                else wr_wait <= wr_wait - 1;
            end
            if (mem_bus.bvalid && mem_bus.bready) wr_valid <= 0;
        end
    end

    // -------------------------------------------------------------- APB driver
    // Completion of the running job at the access edge, sampled before it.
    wire completing = dut.busy_q && dut.state_q == S_WR_RESP &&
                      mem_bus.bvalid && dut.beat_last &&
                      dut.row_q + 8'd1 == dut.h_q;
    bit last_collision, last_done_before;

    task automatic apb_write(input logic [31:0] addr, input logic [31:0] data,
                             input logic [3:0] strb, output bit err);
        @(negedge clk);
        paddr = addr; pwdata = data; pstrb = strb; pwrite = 1; psel = 1; penable = 0;
        @(negedge clk);
        penable = 1;
        #4;
        if (!pready) $fatal(1, "PREADY low");
        err = pslverr;
        last_collision = completing;
        last_done_before = dut.done_q;
        @(negedge clk);
        psel = 0; penable = 0; pwrite = 0; pstrb = 0;
    endtask

    task automatic apb_read(input logic [31:0] addr, output logic [31:0] data,
                            output bit err);
        @(negedge clk);
        paddr = addr; pwrite = 0; psel = 1; penable = 0;
        @(negedge clk);
        penable = 1;
        #4;
        data = prdata;
        err = pslverr;
        @(negedge clk);
        psel = 0; penable = 0;
    endtask

    task automatic wr(input logic [31:0] addr, input logic [31:0] data);
        bit err;
        apb_write(addr, data, 4'hf, err);
        if (err) $fatal(1, "unexpected PSLVERR writing %08x <= %08x", addr, data);
    endtask

    task automatic wr_expect_err(input logic [31:0] addr, input logic [31:0] data,
                                 input string what);
        bit err;
        apb_write(addr, data, 4'hf, err);
        if (!err) $fatal(1, "missing PSLVERR: %s", what);
    endtask

    task automatic expect_reg(input logic [31:0] addr, input logic [31:0] value,
                              input string what);
        logic [31:0] data;
        bit err;
        apb_read(addr, data, err);
        if (err || data !== value)
            $fatal(1, "%s: read %08x = %08x err=%0d, expected %08x",
                   what, addr, data, err, value);
    endtask

    // ------------------------------------------------------------- job helpers
    int          vec_w, vec_h, vec_relu, vec_shift, vec_bias;
    int          vec_k [9];
    logic [7:0]  vec_img [4096];
    logic [7:0]  vec_exp [4096];
    int          busy_edges = 0;
    int          jobs_checked = 0;

    always @(posedge clk) if (dut.busy_q) busy_edges <= busy_edges + 1;

    function automatic logic [7:0] ram_byte(input logic [31:0] addr);
        return ram[addr[19:4]][addr[3:0]*8 +: 8];
    endfunction

    task automatic set_ram_byte(input logic [31:0] addr, input logic [7:0] value);
        ram[addr[19:4]][addr[3:0]*8 +: 8] = value;
    endtask

    task automatic place_job(input logic [31:0] src, input logic [31:0] dst);
        int size = vec_w * vec_h;
        for (int i = -16; i < size + 16; i++) begin
            if (dst + i < 32'h0010_0000) set_ram_byte(dst + i, GUARD);
        end
        for (int i = -16; i < size + 16; i++) begin
            if (src + i < 32'h0010_0000)
                set_ram_byte(src + i, (i >= 0 && i < size) ? vec_img[i] : GUARD);
        end
    endtask

    task automatic program_job(input logic [31:0] src, input logic [31:0] dst);
        wr(STATUS, ST_DONE | ST_ERROR | ST_IRQ | ST_REJECT);
        wr(SRC, src);
        wr(DST, dst);
        wr(DIM, {16'd0, 8'(vec_h), 8'(vec_w)});
        wr(KERNEL0, {8'(vec_k[3]), 8'(vec_k[2]), 8'(vec_k[1]), 8'(vec_k[0])});
        wr(KERNEL1, {8'(vec_k[7]), 8'(vec_k[6]), 8'(vec_k[5]), 8'(vec_k[4])});
        wr(KERNEL2, {12'd0, 4'(vec_shift), 8'd0, 8'(vec_k[8])});
        wr(BIAS, {16'd0, 16'(vec_bias)});
    endtask

    task automatic wait_idle(input int limit, input string what);
        int waited = 0;
        while (dut.busy_q) begin
            @(negedge clk);
            waited++;
            if (waited > limit) $fatal(1, "timeout waiting for idle: %s", what);
        end
    endtask

    task automatic check_output(input logic [31:0] src, input logic [31:0] dst,
                                input string what);
        int size = vec_w * vec_h;
        for (int i = 0; i < size; i++) begin
            if (ram_byte(dst + i) !== vec_exp[i])
                $fatal(1, "%s: pixel %0d (row %0d col %0d) = %02x, expected %02x",
                       what, i, i / vec_w, i % vec_w, ram_byte(dst + i), vec_exp[i]);
            if (ram_byte(src + i) !== vec_img[i])
                $fatal(1, "%s: source byte %0d changed", what, i);
        end
        // Guard bytes around DST, except where the source image sits there.
        for (int i = 1; i <= 16; i++) begin
            logic [31:0] below = dst - 32'(i);
            logic [31:0] above = dst + 32'(size + i - 1);
            if (!(below >= src && below < src + 32'(size)) &&
                ram_byte(below) !== GUARD) $fatal(1, "%s: wrote below DST", what);
            if (above < 32'h0010_0000 &&
                !(above >= src && above < src + 32'(size)) &&
                ram_byte(above) !== GUARD) $fatal(1, "%s: wrote above DST", what);
        end
    endtask

    // Full job: program, start, wait, check data, status, counters.
    task automatic run_job(input logic [31:0] src, input logic [31:0] dst,
                           input string what);
        int size = vec_w * vec_h;
        int rd_before, wr_before;
        logic [31:0] cycles;
        bit err;
        place_job(src, dst);
        program_job(src, dst);
        rd_before = rd_count;
        wr_before = wr_count;
        busy_edges = 0;
        wr(CTRL, {29'd0, 1'(vec_relu), 2'b01});
        wait_idle(400_000, what);
        expect_reg(STATUS, ST_DONE | ST_IRQ, {what, " status"});
        check_output(src, dst, what);
        if (rd_count - rd_before != size / 16 || wr_count - wr_before != size / 16)
            $fatal(1, "%s: beats R/W=%0d/%0d, expected %0d", what,
                   rd_count - rd_before, wr_count - wr_before, size / 16);
        apb_read(CYCLES, cycles, err);
        if (err || int'(cycles) != busy_edges)
            $fatal(1, "%s: CYCLES=%0d, busy for %0d clocks", what, cycles, busy_edges);
        jobs_checked++;
    endtask

    int vec_fd;
    int vec_total;

    task automatic read_job();
        int got;
        got = $fscanf(vec_fd, "%d %d %d %d %d", vec_w, vec_h, vec_relu, vec_shift, vec_bias);
        if (got != 5) $fatal(1, "vector header");
        for (int i = 0; i < 9; i++) if ($fscanf(vec_fd, "%d", vec_k[i]) != 1) $fatal(1, "vector kernel");
        for (int i = 0; i < vec_w * vec_h; i++)
            if ($fscanf(vec_fd, "%h", vec_img[i]) != 1) $fatal(1, "vector image");
        for (int i = 0; i < vec_w * vec_h; i++)
            if ($fscanf(vec_fd, "%h", vec_exp[i]) != 1) $fatal(1, "vector expected");
    endtask

    // A small fixed job used by the directed tests (identity kernel).
    task automatic small_job(input int w, input int h);
        vec_w = w; vec_h = h; vec_relu = 0; vec_shift = 0; vec_bias = 0;
        for (int i = 0; i < 9; i++) vec_k[i] = (i == 4) ? 1 : 0;
        for (int i = 0; i < w * h; i++) begin
            vec_img[i] = 8'(i * 7 + 3);
            vec_exp[i] = vec_img[i];
        end
    endtask

    // Kernel with only tap 5 set: every output is the pixel to its right, and
    // the last column is the zero padding. Simple enough to state here
    // without the model, and sensitive to anything left in a row buffer.
    task automatic right_tap_job(input int w, input int h);
        vec_w = w; vec_h = h; vec_relu = 0; vec_shift = 0; vec_bias = 0;
        for (int i = 0; i < 9; i++) vec_k[i] = (i == 5) ? 1 : 0;
        for (int i = 0; i < w * h; i++) vec_img[i] = 8'(i * 11 + 1);
        for (int i = 0; i < w * h; i++)
            vec_exp[i] = (i % w == w - 1) ? 8'd0 : vec_img[i + 1];
    endtask

    task automatic reset_dut();
        @(negedge clk);
        rst = 1;
        repeat (3) @(negedge clk);
        rst = 0;
        inject_rd_at = -1;
        inject_wr_at = -1;
        inject_badid = 0;
    endtask

    // ------------------------------------------------------------------ tests
    localparam logic [31:0] A = 32'h0004_0000, B = 32'h0008_0000;

    task automatic test_registers();
        logic [31:0] data;
        bit err;
        for (int off = 0; off < 10; off++)
            expect_reg(BASE + 32'(off * 4), 32'd0, "reset value");
        wr(SRC, 32'hdead_bee0);      expect_reg(SRC, 32'hdead_bee0, "SRC");
        wr(DST, 32'h1234_5670);      expect_reg(DST, 32'h1234_5670, "DST");
        wr(DIM, 32'hffff_ffff);      expect_reg(DIM, 32'h0000_ffff, "DIM reserved bits");
        wr(KERNEL0, 32'h8001_7fff);  expect_reg(KERNEL0, 32'h8001_7fff, "KERNEL0");
        wr(KERNEL1, 32'h0102_0304);  expect_reg(KERNEL1, 32'h0102_0304, "KERNEL1");
        wr(KERNEL2, 32'hffff_ffff);  expect_reg(KERNEL2, 32'h000f_00ff, "KERNEL2 reserved bits");
        wr(BIAS, 32'hffff_8001);     expect_reg(BIAS, 32'h0000_8001, "BIAS reserved bits");
        wr(CTRL, 32'hffff_fffe);     expect_reg(CTRL, 32'h0000_0006, "CTRL: START reads 0");
        wr(CTRL, 32'h0);             expect_reg(CTRL, 32'h0, "CTRL clear");
        // Byte strobes
        wr(SRC, 32'h0);
        apb_write(SRC, 32'haabb_ccdd, 4'b0101, err);
        expect_reg(SRC, 32'h00bb_00dd, "SRC strobes 0101");
        apb_write(SRC, 32'h1122_3344, 4'b1010, err);
        expect_reg(SRC, 32'h11bb_33dd, "SRC strobes 1010");
        wr(DIM, 32'h0);
        apb_write(DIM, 32'h0000_2010, 4'b0010, err);
        expect_reg(DIM, 32'h0000_2000, "DIM strobe H only");
        wr(KERNEL2, 32'h0);
        apb_write(KERNEL2, 32'h0005_0077, 4'b0100, err);
        expect_reg(KERNEL2, 32'h0005_0000, "KERNEL2 strobe SHIFT only");
        wr(CTRL, 32'h2);
        apb_write(CTRL, 32'h0000_0004, 4'b1110, err);
        expect_reg(CTRL, 32'h2, "CTRL without byte 0 strobe");
        wr(CTRL, 32'h0);
        // Errors
        wr_expect_err(CYCLES, 32'h1, "write to read-only CYCLES");
        for (int off = 10; off < 16; off++) begin
            wr_expect_err(BASE + 32'(off * 4), 32'h1, "write to reserved offset");
            apb_read(BASE + 32'(off * 4), data, err);
            if (!err || data !== 32'd0) $fatal(1, "read of reserved offset %0d", off);
        end
        wr_expect_err(SRC + 32'd1, 32'h1, "unaligned write");
        apb_read(SRC + 32'd2, data, err);
        if (!err || data !== 32'd0) $fatal(1, "unaligned read: err=%0d data=%08x", err, data);
        apb_read(32'h0010_0088, data, err);
        if (!err || data !== 32'd0) $fatal(1, "read outside the window");
        wr_expect_err(32'h0010_0088, 32'h1, "write outside the window");
        expect_reg(SRC, 32'h11bb_33dd, "SRC unchanged by rejected writes");
        // W1C only clears the written bits; BUSY is read-only.
        wr(STATUS, 32'hffff_ffff);
        expect_reg(STATUS, 32'h0, "STATUS idle");
        $display("GROUP registers PASS");
    endtask

    task automatic test_vectors(input bit with_stall, input string label);
        string path;
        int limit;
        if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "+VECTORS missing");
        vec_fd = $fopen(path, "r");
        if (vec_fd == 0) $fatal(1, "cannot open %s", path);
        if ($fscanf(vec_fd, "%d", vec_total) != 1) $fatal(1, "vector count");
        limit = vec_total;
        stall = with_stall;
        for (int j = 0; j < limit; j++) begin
            logic [31:0] src, dst;
            read_job();
            src = A + {20'd0, rng[11:4], 4'd0};
            dst = B + {20'd0, rng[23:16], 4'd0};
            if (j % 2 == 1) begin logic [31:0] t; t = src; src = dst; dst = t; end
            wr_order = with_stall ? j % 3 : 0;
            run_job(src, dst, $sformatf("%s job %0d (%0dx%0d)", label, j, vec_w, vec_h));
        end
        $fclose(vec_fd);
        stall = 0;
        wr_order = 0;
        $display("GROUP vectors_%s PASS jobs=%0d", label, limit);
    endtask

    task automatic expect_illegal(input logic [31:0] src, input logic [31:0] dst,
                                  input logic [31:0] dim, input string what);
        int rd_before = rd_count;
        wr(STATUS, 32'h1e);
        wr(SRC, src); wr(DST, dst); wr(DIM, dim);
        wr_expect_err(CTRL, 32'h1, what);
        expect_reg(STATUS, ST_ERROR | ST_IRQ, {what, " status"});
        repeat (4) @(negedge clk);
        if (dut.busy_q || rd_count != rd_before) $fatal(1, "%s started a job", what);
    endtask

    task automatic test_illegal_config();
        logic [31:0] ok = 32'h0000_0310;         // 16 x 3
        expect_illegal(A, B, 32'h0000_0300, "W = 0");
        expect_illegal(A, B, 32'h0000_0308, "W = 8");
        expect_illegal(A, B, 32'h0000_0311, "W = 17");
        expect_illegal(A, B, 32'h0000_0350, "W = 80");
        expect_illegal(A, B, 32'h0000_0010, "H = 0");
        expect_illegal(A, B, 32'h0000_4110, "H = 65");
        expect_illegal(A + 32'd4, B, ok, "SRC unaligned");
        expect_illegal(A, B + 32'd8, ok, "DST unaligned");
        expect_illegal(32'h000f_ffe0, B, ok, "SRC runs past 1 MiB");
        expect_illegal(A, 32'h000f_ffe0, ok, "DST runs past 1 MiB");
        expect_illegal(32'h0010_0000, B, ok, "SRC outside RAM");
        expect_illegal(32'hffff_fff0, B, ok, "SRC wraps");
        expect_illegal(A, A, ok, "SRC == DST");
        expect_illegal(A, A + 32'd16, ok, "DST inside SRC");
        expect_illegal(A + 32'd32, A, ok, "SRC inside DST");
        // Boundary cases that are legal.
        small_job(16, 3);
        run_job(A, A + 32'd48, "DST directly after SRC");
        run_job(A + 32'd48, A, "SRC directly after DST");
        run_job(A, 32'h000f_ffd0, "DST ends at 1 MiB");
        run_job(32'h000f_ffd0, A, "SRC ends at 1 MiB");
        small_job(64, 64);
        run_job(A, B, "largest job");
        $display("GROUP illegal_config PASS");
    endtask

    task automatic test_busy_rules();
        logic [31:0] data;
        bit err;
        small_job(64, 8);
        place_job(A, B);
        program_job(A, B);
        stall = 1;
        wr(CTRL, 32'h1);
        if (!dut.busy_q) $fatal(1, "job did not start");
        expect_reg(STATUS, ST_BUSY, "STATUS while busy");
        wr_expect_err(SRC, 32'h0, "SRC write while busy");
        wr_expect_err(DST, 32'h0, "DST write while busy");
        wr_expect_err(DIM, 32'h0, "DIM write while busy");
        wr_expect_err(KERNEL0, 32'h0, "KERNEL0 write while busy");
        wr_expect_err(KERNEL1, 32'h0, "KERNEL1 write while busy");
        wr_expect_err(KERNEL2, 32'h0, "KERNEL2 write while busy");
        wr_expect_err(BIAS, 32'h0, "BIAS write while busy");
        wr_expect_err(CTRL, 32'h4, "RELU_EN change while busy");
        expect_reg(CTRL, 32'h0, "CTRL after rejected RELU change");
        wr(CTRL, 32'h2);                         // IRQ_EN may change while busy
        expect_reg(CTRL, 32'h2, "IRQ_EN set while busy");
        wr_expect_err(CTRL, 32'h1, "START while busy");
        expect_reg(CTRL, 32'h2, "rejected START keeps IRQ_EN");
        apb_read(STATUS, data, err);
        if (data !== (ST_BUSY | ST_REJECT)) $fatal(1, "START_REJECT missing: %08x", data);
        wr(STATUS, ST_REJECT);
        expect_reg(SRC, A, "SRC kept");
        expect_reg(DIM, 32'h0000_0840, "DIM kept");
        wait_idle(400_000, "busy rules");
        stall = 0;
        expect_reg(STATUS, ST_DONE | ST_IRQ, "STATUS after busy-rule job");
        check_output(A, B, "busy rules job");
        if (!irq) $fatal(1, "irq low after IRQ_EN was set during the job");
        wr(STATUS, ST_IRQ);
        if (irq) $fatal(1, "irq still high after W1C");
        wr(CTRL, 32'h0);
        $display("GROUP busy_rules PASS");
    endtask

    task automatic expect_bus_error(input int rd_at, input int wr_at, input bit badid,
                                    input logic [1:0] resp, input string what);
        small_job(32, 4);
        place_job(A, B);
        program_job(A, B);
        inject_rd_at = rd_at < 0 ? -1 : rd_count + rd_at;
        inject_wr_at = wr_at < 0 ? -1 : wr_count + wr_at;
        inject_badid = badid;
        inject_resp = resp;
        wr(CTRL, 32'h1);
        wait_idle(100_000, what);
        expect_reg(STATUS, ST_ERROR | ST_IRQ, {what, " status"});
        if (irq) $fatal(1, "%s: irq raised while masked", what);
        inject_rd_at = -1;
        inject_wr_at = -1;
        inject_badid = 0;
        // The engine must be reusable straight after an error.
        run_job(A, B, {what, " recovery"});
    endtask

    task automatic test_bus_errors();
        expect_bus_error(0, -1, 0, 2'b10, "SLVERR on first read");
        expect_bus_error(3, -1, 0, 2'b11, "DECERR on a middle read");
        expect_bus_error(7, -1, 0, 2'b10, "SLVERR on last read");
        expect_bus_error(-1, 0, 0, 2'b10, "SLVERR on first write");
        expect_bus_error(-1, 4, 0, 2'b11, "DECERR on a middle write");
        expect_bus_error(-1, 7, 0, 2'b10, "SLVERR on last write");
        expect_bus_error(2, -1, 1, 2'b00, "wrong RID");
        expect_bus_error(-1, 5, 1, 2'b00, "wrong BID");
        expect_bus_error(1, -1, 0, 2'b01, "EXOKAY on read");
        // A wide job aborted in the middle of fetching a row leaves data in
        // the row buffers. A narrower job afterwards must not see it as its
        // right-hand neighbour.
        small_job(64, 4);
        place_job(A, B);
        program_job(A, B);
        inject_rd_at = rd_count + 6;
        wr(CTRL, 32'h1);
        wait_idle(100_000, "aborted wide job");
        expect_reg(STATUS, ST_ERROR | ST_IRQ, "aborted wide job status");
        inject_rd_at = -1;
        right_tap_job(16, 3);
        run_job(A, B, "narrow job after an aborted wide job");
        right_tap_job(48, 2);
        run_job(A, B, "right-neighbour job 48x2");
        $display("GROUP bus_errors PASS");
    endtask

    task automatic test_reset_mid_job();
        int phase_hits = 0;
        for (int phase = 0; phase < 4; phase++) begin
            small_job(48, 6);
            place_job(A, B);
            program_job(A, B);
            stall = 1;
            wr(CTRL, 32'h3);
            repeat (40 + phase * 17) @(negedge clk);
            case (phase)
                0: while (dut.state_q != S_RD_RESP) @(negedge clk);
                1: while (dut.state_q != S_COMPUTE) @(negedge clk);
                2: while (dut.state_q != S_WR_SEND) @(negedge clk);
                default: while (dut.state_q != S_WR_RESP) @(negedge clk);
            endcase
            if (!dut.busy_q) $fatal(1, "job ended before the reset point");
            phase_hits++;
            stall = 0;
            reset_dut();
            if (irq) $fatal(1, "irq after reset");
            for (int off = 0; off < 10; off++)
                expect_reg(BASE + 32'(off * 4), 32'd0, "register after reset");
            repeat (20) @(negedge clk);
            if (mem_bus.arvalid || mem_bus.awvalid || mem_bus.wvalid)
                $fatal(1, "bus activity after reset");
            small_job(48, 6);
            run_job(A, B, $sformatf("job after reset phase %0d", phase));
        end
        if (phase_hits != 4) $fatal(1, "reset phases");
        $display("GROUP reset_mid_job PASS");
    endtask

    task automatic test_irq();
        small_job(16, 2);
        place_job(A, B);
        program_job(A, B);
        wr(CTRL, 32'h1);                          // masked
        wait_idle(10_000, "irq masked job");
        if (irq) $fatal(1, "irq raised while masked");
        expect_reg(STATUS, ST_DONE | ST_IRQ, "pending recorded while masked");
        wr(CTRL, 32'h2);
        @(negedge clk);
        if (!irq) $fatal(1, "irq low after unmasking a pending event");
        wr(STATUS, ST_DONE);
        if (!irq) $fatal(1, "clearing DONE must not clear the interrupt");
        wr(STATUS, ST_IRQ);
        if (irq) $fatal(1, "irq high after W1C");
        expect_reg(STATUS, 32'h0, "all sticky bits cleared");
        // A new START clears the stale sticky bits itself.
        wr(CTRL, 32'h3);
        wait_idle(10_000, "irq enabled job");
        if (!irq) $fatal(1, "irq low after enabled job");
        wr(DIM, 32'h0);
        wr_expect_err(CTRL, 32'h3, "illegal START with IRQ enabled");
        expect_reg(STATUS, ST_ERROR | ST_IRQ, "illegal START replaces DONE with ERROR");
        if (!irq) $fatal(1, "irq low after configuration error");
        wr(STATUS, 32'h1e);
        wr(CTRL, 32'h0);
        $display("GROUP irq PASS");
    endtask

    // W1C of DONE/IRQ_PENDING swept across the completion edge.
    task automatic test_w1c_collision();
        int collisions = 0, n_before = 0, n_after = 0;
        int total;
        logic [31:0] cycles;
        bit err;
        small_job(16, 1);
        run_job(A, B, "collision calibration");
        apb_read(CYCLES, cycles, err);
        total = int'(cycles);
        for (int delay = total - 6; delay <= total + 2; delay++) begin
            logic [31:0] status;
            place_job(A, B);
            program_job(A, B);
            wr(CTRL, 32'h1);
            repeat (delay) @(negedge clk);
            apb_write(STATUS, ST_DONE | ST_IRQ, 4'hf, err);
            if (err) $fatal(1, "W1C returned PSLVERR");
            wait_idle(10_000, "collision job");
            repeat (2) @(negedge clk);
            apb_read(STATUS, status, err);
            if (last_collision) begin
                collisions++;
                if (status !== (ST_DONE | ST_IRQ))
                    $fatal(1, "W1C beat a same-cycle completion: STATUS=%08x", status);
            end else if (last_done_before) begin
                n_after++;
                if (status !== 32'h0) $fatal(1, "W1C after completion left %08x", status);
            end else begin
                n_before++;
                if (status !== (ST_DONE | ST_IRQ))
                    $fatal(1, "W1C before completion lost the event: %08x", status);
            end
        end
        if (collisions == 0 || n_before == 0 || n_after == 0)
            $fatal(1, "collision sweep missed a case: before=%0d same=%0d after=%0d",
                   n_before, collisions, n_after);
        $display("GROUP w1c_collision PASS before=%0d same_cycle=%0d after=%0d",
                 n_before, collisions, n_after);
    endtask

    task automatic test_performance();
        logic [31:0] cycles;
        bit err;
        small_job(64, 32);
        run_job(A, B, "performance job");
        apb_read(CYCLES, cycles, err);
        $display("CONV_PERF lanes=%0d w=64 h=32 pixels=2048 cycles=%0d", LANES, cycles);
    endtask

    initial begin
        int seed;
        if ($value$plusargs("SEED=%d", seed)) rng = 32'(seed) ^ 32'h5eed_1234;
        if (rng == 0) rng = 32'h1;
        for (int i = 0; i < 65536; i++) ram[i] = '0;
        repeat (4) @(negedge clk);
        rst = 0;
        test_registers();
        test_vectors(0, "nostall");
        test_vectors(1, "stall");
        test_illegal_config();
        test_busy_rules();
        test_bus_errors();
        test_reset_mid_job();
        test_irq();
        test_w1c_collision();
        test_performance();
        if (aw_first == 0 || w_first == 0 || same_cycle_aww == 0)
            $fatal(1, "write-order coverage: AW first=%0d W first=%0d together=%0d",
                   aw_first, w_first, same_cycle_aww);
        $display("PASS soc_conv_tb 10 groups lanes=%0d jobs=%0d aw_first=%0d w_first=%0d together=%0d",
                 LANES, jobs_checked, aw_first, w_first, same_cycle_aww);
        $finish;
    end

    initial begin
        #2_000_000_000;
        $fatal(1, "global timeout");
    end
endmodule

`default_nettype wire
