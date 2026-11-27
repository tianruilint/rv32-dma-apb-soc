// Reference model of the accelerator's registers and arithmetic, written
// from docs/CONV_ACCEL_SPEC.md and independent of the RTL.
//
// It is not cycle accurate. While a job runs the model only knows "busy";
// it learns that the job finished from the first STATUS read that says so
// (see conv_scoreboard). Sequences therefore poll STATUS to completion
// before touching anything else.
localparam bit [31:0] R_CTRL = 32'h00, R_STATUS = 32'h04, R_SRC = 32'h08, R_DST = 32'h0C,
                      R_DIM = 32'h10, R_KERNEL0 = 32'h14, R_KERNEL1 = 32'h18,
                      R_KERNEL2 = 32'h1C, R_BIAS = 32'h20, R_CYCLES = 32'h24;
localparam bit [31:0] ST_BUSY = 32'h1, ST_DONE = 32'h2, ST_ERROR = 32'h4,
                      ST_IRQ = 32'h8, ST_REJECT = 32'h10;

typedef enum {START_NONE, START_LEGAL, START_ILLEGAL, START_REJECTED} start_e;

class conv_model;
    bit [31:0] base;
    bit [31:0] src, dst;
    bit [7:0]  w, h;
    bit [7:0]  k [9];
    bit [3:0]  shift;
    bit [15:0] bias;
    bit        irq_en, relu;
    bit        busy, done, error, irq_pending, reject;
    bit        ran;                 // a job has completed since reset
    start_e    last_start;

    function new(bit [31:0] base);
        this.base = base;
    endfunction

    function bit cfg_valid();
        bit [32:0] size, src_end, dst_end;
        if (w != 16 && w != 32 && w != 48 && w != 64) return 0;
        if (h == 0 || h > 64) return 0;
        if (src[3:0] != 0 || dst[3:0] != 0) return 0;
        size = w * h;
        src_end = src + size;
        dst_end = dst + size;
        if (src_end > 33'h10_0000 || dst_end > 33'h10_0000) return 0;
        return src_end <= dst || dst_end <= src;
    endfunction

    function bit [31:0] status();
        return {27'd0, reject, irq_pending, error, done, busy};
    endfunction

    function bit in_window(bit [31:0] addr);
        return addr >= base && addr < base + 32'h40;
    endfunction

    // Value a read returns; STATUS and CYCLES of a running or finished job
    // are checked separately by the scoreboard.
    function bit [31:0] read_value(bit [31:0] off);
        case (off)
            R_CTRL:    return {29'd0, relu, irq_en, 1'b0};
            R_STATUS:  return status();
            R_SRC:     return src;
            R_DST:     return dst;
            R_DIM:     return {16'd0, h, w};
            R_KERNEL0: return {k[3], k[2], k[1], k[0]};
            R_KERNEL1: return {k[7], k[6], k[5], k[4]};
            R_KERNEL2: return {12'd0, shift, 8'd0, k[8]};
            R_BIAS:    return {16'd0, bias};
            default:   return 32'd0;
        endcase
    endfunction

    function bit read_error(bit [31:0] addr);
        return !in_window(addr) || addr[1:0] != 0 || (addr - base) > R_CYCLES;
    endfunction

    // Applies a write and returns the expected PSLVERR.
    function bit write(bit [31:0] addr, bit [31:0] data, bit [3:0] strb);
        bit [31:0] off = addr - base;
        last_start = START_NONE;
        if (!in_window(addr) || addr[1:0] != 0) return 1;
        case (off)
            R_CTRL: begin
                if (!strb[0]) return 0;
                if (data[0]) begin
                    if (busy) begin
                        reject = 1;
                        last_start = START_REJECTED;
                        return 1;
                    end
                    irq_en = data[1];
                    relu = data[2];
                    reject = 0;
                    done = 0;
                    if (cfg_valid()) begin
                        busy = 1;
                        error = 0;
                        irq_pending = 0;
                        last_start = START_LEGAL;
                        return 0;
                    end
                    error = 1;
                    irq_pending = 1;
                    last_start = START_ILLEGAL;
                    return 1;
                end
                if (!busy) begin
                    irq_en = data[1];
                    relu = data[2];
                    return 0;
                end
                if (data[2] != relu) return 1;
                irq_en = data[1];
                return 0;
            end
            R_STATUS: begin
                if (strb[0]) begin
                    if (data[1]) done = 0;
                    if (data[2]) error = 0;
                    if (data[3]) irq_pending = 0;
                    if (data[4]) reject = 0;
                end
                return 0;
            end
            R_SRC: begin
                if (busy) return 1;
                for (int i = 0; i < 4; i++) if (strb[i]) src[i*8 +: 8] = data[i*8 +: 8];
                return 0;
            end
            R_DST: begin
                if (busy) return 1;
                for (int i = 0; i < 4; i++) if (strb[i]) dst[i*8 +: 8] = data[i*8 +: 8];
                return 0;
            end
            R_DIM: begin
                if (busy) return 1;
                if (strb[0]) w = data[7:0];
                if (strb[1]) h = data[15:8];
                return 0;
            end
            R_KERNEL0: begin
                if (busy) return 1;
                for (int i = 0; i < 4; i++) if (strb[i]) k[i] = data[i*8 +: 8];
                return 0;
            end
            R_KERNEL1: begin
                if (busy) return 1;
                for (int i = 0; i < 4; i++) if (strb[i]) k[4 + i] = data[i*8 +: 8];
                return 0;
            end
            R_KERNEL2: begin
                if (busy) return 1;
                if (strb[0]) k[8] = data[7:0];
                if (strb[2]) shift = data[19:16];
                return 0;
            end
            R_BIAS: begin
                if (busy) return 1;
                if (strb[0]) bias[7:0] = data[7:0];
                if (strb[1]) bias[15:8] = data[15:8];
                return 0;
            end
            default: return 1;
        endcase
    endfunction

    // The job the DUT is running has finished.
    function void complete();
        busy = 0;
        done = 1;
        irq_pending = 1;
        ran = 1;
    endfunction

    // Expected output pixel (y, x) for the current configuration, reading
    // the input image from conv_ram.
    function bit [7:0] pixel(int y, int x);
        int acc = $signed(bias);
        for (int i = 0; i < 3; i++) begin
            for (int j = 0; j < 3; j++) begin
                int yy = y + i - 1;
                int xx = x + j - 1;
                if (yy >= 0 && yy < int'(h) && xx >= 0 && xx < int'(w))
                    acc += $signed(k[3*i + j]) *
                           $signed(conv_ram::get(src + 32'(yy * int'(w) + xx)));
            end
        end
        if (shift != 0) acc = (acc + (1 << (shift - 1))) >>> shift;
        if (acc > 127) acc = 127;
        if (acc < -128) acc = -128;
        if (relu && acc < 0) acc = 0;
        return acc[7:0];
    endfunction
endclass
