// Sequences never check anything themselves; the scoreboard checks every
// transfer and every output pixel. They read STATUS only to know when a job
// has finished.
class conv_base_seq extends uvm_sequence #(apb_seq_item);
    `uvm_object_utils(conv_base_seq)
    bit [31:0] base;

    function new(string name = "conv_base_seq");
        super.new(name);
    endfunction

    task pre_body();
        if (!uvm_config_db#(bit [31:0])::get(null, get_full_name(), "base", base))
            `uvm_fatal("NOBASE", "accelerator base address not set")
    endtask

    task wr_abs(bit [31:0] addr, bit [31:0] data, bit [3:0] strb = 4'hF, int delay = -1);
        apb_seq_item t = apb_seq_item::type_id::create("wr");
        start_item(t);
        if (!t.randomize() with { write == 1; }) `uvm_fatal("RAND", "wr randomize failed")
        t.addr  = addr;
        t.wdata = data;
        t.strb  = strb;
        if (delay >= 0) t.delay = delay;
        finish_item(t);
    endtask

    task rd_abs(bit [31:0] addr, output bit [31:0] data, input int delay = -1);
        apb_seq_item t = apb_seq_item::type_id::create("rd");
        start_item(t);
        if (!t.randomize() with { write == 0; }) `uvm_fatal("RAND", "rd randomize failed")
        t.addr = addr;
        if (delay >= 0) t.delay = delay;
        finish_item(t);
        data = t.rdata;
    endtask

    task wr(bit [31:0] off, bit [31:0] data, bit [3:0] strb = 4'hF, int delay = -1);
        wr_abs(base + off, data, strb, delay);
    endtask

    task rd(bit [31:0] off, output bit [31:0] data, input int delay = -1);
        rd_abs(base + off, data, delay);
    endtask

    task wait_done();
        bit [31:0] s;
        repeat (20000) begin
            rd(R_STATUS, s);
            if (!s[0]) return;
        end
        `uvm_error("SEQ", "job did not finish")
    endtask
endclass

// Registers only: reset values, random reads and writes with random byte
// strobes while idle, reserved, unaligned and out-of-window addresses, W1C,
// and START with an illegal configuration. No job is ever started.
class conv_reg_seq extends conv_base_seq;
    `uvm_object_utils(conv_reg_seq)
    function new(string name = "conv_reg_seq"); super.new(name); endfunction

    task body();
        bit [31:0] data;
        for (int off = 0; off < 16; off++) rd(32'(off * 4), data);
        repeat (400) begin
            bit [31:0] off = 32'($urandom_range(0, 15) * 4);
            bit [3:0]  strb;
            int unsigned kind = $urandom_range(0, 19);
            if (kind == 0) off += 32'($urandom_range(1, 3));           // unaligned
            case ($urandom_range(0, 5))
                0: strb = 4'h0;
                1: strb = 4'(1 << $urandom_range(0, 3));
                2: strb = 4'($urandom);
                default: strb = 4'hF;
            endcase
            if (kind == 1) begin
                // Outside the 64-byte window, on either side.
                if ($urandom_range(0, 1)) wr_abs(base + 32'h40 + off, $urandom, strb);
                else rd_abs(base - 32'h40 + off, data);
            end else if ($urandom_range(0, 1)) begin
                data = $urandom;
                if (off == R_CTRL) data[0] = 1'b0;                      // never START here
                wr(off, data, strb);
            end else begin
                rd(off, data);
            end
        end
        // START with W = 0: refused, ERROR and IRQ_PENDING set, nothing runs.
        wr(R_DIM, 32'h0000_0400);
        wr(R_CTRL, 32'h3);
        rd(R_STATUS, data);
        // W1C one bit at a time, then everything.
        wr(R_STATUS, ST_ERROR);
        rd(R_STATUS, data);
        wr(R_STATUS, ST_IRQ);
        rd(R_STATUS, data);
        wr(R_STATUS, ST_DONE);
        wr(R_STATUS, ST_REJECT);
        wr(R_STATUS, 32'h0);
        wr(R_STATUS, 32'h1E);
        wr(R_CTRL, 32'h0);
        for (int off = 0; off < 10; off++) rd(32'(off * 4), data);
    endtask
endclass

// Random jobs through the front door. The image is placed in conv_ram by
// back door; the scoreboard checks the result when the job completes.
class conv_job_seq extends conv_base_seq;
    `uvm_object_utils(conv_job_seq)
    int unsigned n_jobs = 12;
    function new(string name = "conv_job_seq"); super.new(name); endfunction

    task body();
        bit [31:0] data;
        for (int unsigned job = 0; job < n_jobs; job++) begin
            bit [7:0]  w = 8'($urandom_range(1, 4) * 16);
            bit [7:0]  h;
            bit [31:0] src = 32'h0004_0000 + 32'($urandom_range(0, 255) * 16);
            bit [31:0] dst = 32'h0008_0000 + 32'($urandom_range(0, 255) * 16);
            bit [3:0]  shift;
            bit        relu = 1'($urandom), irq_en = 1'($urandom);
            int        size;
            // The first jobs pin the corner values so coverage does not
            // depend on the seed.
            case (job)
                0: begin h = 1;  shift = 0;  end
                1: begin h = 2;  shift = 15; end
                2: begin h = 20; shift = 4;  end
                default: begin h = 8'($urandom_range(3, 8)); shift = 4'($urandom); end
            endcase
            if (job < 4) w = 8'((job + 1) * 16);
            size = int'(w) * int'(h);
            for (int i = -16; i < size + 16; i++) begin
                conv_ram::set(dst + 32'(i), 8'ha5);
                if (i >= 0 && i < size) conv_ram::set(src + 32'(i), 8'($urandom));
            end
            wr(R_SRC, src);
            wr(R_DST, dst);
            wr(R_DIM, {16'd0, h, w});
            wr(R_KERNEL0, $urandom);
            wr(R_KERNEL1, $urandom);
            wr(R_KERNEL2, {12'd0, shift, 8'd0, 8'($urandom)});
            wr(R_BIAS, {16'd0, 16'($urandom)});
            wr(R_CTRL, {29'd0, relu, irq_en, 1'b1});
            // Only for jobs long enough that they are certainly still
            // running: everything the engine must refuse while busy.
            if (h >= 3) begin
                case (job % 5)
                    0: wr(R_SRC, 32'h0, 4'hF, 0);
                    1: wr(R_DST, 32'h0, 4'hF, 0);
                    2: wr(R_DIM, 32'h0, 4'hF, 0);
                    3: wr(R_KERNEL0 + 32'($urandom_range(0, 2) * 4), 32'h0, 4'hF, 0);
                    default: wr(R_BIAS, 32'h0, 4'hF, 0);
                endcase
                wr(R_CTRL, {29'd0, relu, irq_en, 1'b1}, 4'hF, 0);       // START while busy
                wr(R_CTRL, {29'd0, ~relu, irq_en, 1'b0}, 4'hF, 0);      // RELU_EN change
                wr(R_CTRL, {29'd0, relu, irq_en, 1'b0}, 4'hF, 0);       // harmless rewrite
                wr(R_STATUS, ST_REJECT, 4'hF, 0);
            end
            wait_done();
            rd(R_CYCLES, data);
            rd(R_STATUS, data);
            wr(R_STATUS, 32'h1E);
            rd(R_STATUS, data);
        end
    endtask
endclass

class conv_all_seq extends conv_base_seq;
    `uvm_object_utils(conv_all_seq)
    function new(string name = "conv_all_seq"); super.new(name); endfunction

    task body();
        conv_reg_seq reg_seq = conv_reg_seq::type_id::create("reg_seq");
        conv_job_seq job_seq = conv_job_seq::type_id::create("job_seq");
        reg_seq.start(m_sequencer, this);
        job_seq.start(m_sequencer, this);
        reg_seq.start(m_sequencer, this);
    endtask
endclass
