// Checks every APB transfer (read data and PSLVERR) and every IRQ pin change
// against conv_model, and every output pixel of every finished job against
// the model's arithmetic.
`uvm_analysis_imp_decl(_apb)
`uvm_analysis_imp_decl(_irq)

class conv_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(conv_scoreboard)

    uvm_analysis_imp_apb #(apb_seq_item, conv_scoreboard) apb_imp;
    uvm_analysis_imp_irq #(irq_event,    conv_scoreboard) irq_imp;

    conv_model model;
    bit [31:0] base;
    int unsigned n_reads, n_writes, n_errors_checked, n_jobs, n_pixels, n_irq_edges;

    // Job-level functional coverage, sampled when a START is written.
    covergroup cg_start with function sample(start_e outcome, bit [7:0] w, bit [7:0] h,
                                             bit [3:0] shift, bit relu, bit irq_en);
        option.per_instance = 1;
        cp_outcome: coverpoint outcome {
            bins legal = {START_LEGAL}; bins illegal = {START_ILLEGAL};
            bins rejected = {START_REJECTED};
        }
        cp_width: coverpoint w iff (outcome == START_LEGAL) {
            bins w16 = {16}; bins w32 = {32}; bins w48 = {48}; bins w64 = {64};
        }
        cp_height: coverpoint h iff (outcome == START_LEGAL) {
            bins one = {1}; bins two = {2}; bins few = {[3:8]}; bins many = {[9:64]};
        }
        cp_shift: coverpoint shift iff (outcome == START_LEGAL) {
            bins none = {0}; bins mid = {[1:14]}; bins max = {15};
        }
        cp_relu: coverpoint relu iff (outcome == START_LEGAL) { bins off = {0}; bins on = {1}; }
        cp_irq:  coverpoint irq_en iff (outcome == START_LEGAL) { bins masked = {0}; bins enabled = {1}; }
    endgroup

    // Writes that arrive while a job is running.
    covergroup cg_busy with function sample(bit [31:0] off, bit err);
        option.per_instance = 1;
        cp_cfg_rejected: coverpoint off iff (err) {
            bins src = {R_SRC}; bins dst = {R_DST}; bins dim = {R_DIM};
            bins kernel = {R_KERNEL0, R_KERNEL1, R_KERNEL2}; bins bias = {R_BIAS};
        }
        cp_ctrl_while_busy: coverpoint err iff (off == R_CTRL) { bins accepted = {0}; bins refused = {1}; }
        cp_w1c_while_busy: coverpoint off iff (!err) { bins status = {R_STATUS}; }
    endgroup

    function new(string name, uvm_component parent);
        super.new(name, parent);
        apb_imp = new("apb_imp", this);
        irq_imp = new("irq_imp", this);
        cg_start = new();
        cg_busy = new();
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(bit [31:0])::get(this, "", "base", base))
            `uvm_fatal("NOBASE", "accelerator base address not set")
        model = new(base);
    endfunction

    // Called once per job, at the moment the DUT is first seen to be done.
    function void finish_job();
        int unsigned bad = 0;
        model.complete();
        n_jobs++;
        for (int y = 0; y < int'(model.h); y++) begin
            for (int x = 0; x < int'(model.w); x++) begin
                bit [31:0] addr = model.dst + 32'(y * int'(model.w) + x);
                bit [7:0] expected = model.pixel(y, x);
                n_pixels++;
                if (conv_ram::get(addr) !== expected) begin
                    bad++;
                    if (bad <= 4)
                        `uvm_error("SB", $sformatf("pixel (%0d,%0d) = %02h, expected %02h",
                                                   y, x, conv_ram::get(addr), expected))
                end
            end
        end
        // The accelerator must not write outside its output image.
        for (int i = 1; i <= 16; i++) begin
            if (conv_ram::get(model.dst - 32'(i)) !== 8'ha5 ||
                conv_ram::get(model.dst + 32'(int'(model.w) * int'(model.h) + i - 1)) !== 8'ha5)
                `uvm_error("SB", "guard byte next to the output image changed")
        end
        `uvm_info("SB", $sformatf("job %0d done: %0dx%0d shift=%0d relu=%0b bad=%0d",
                                  n_jobs, model.w, model.h, model.shift, model.relu, bad), UVM_MEDIUM)
    endfunction

    function void write_apb(apb_seq_item t);
        bit [31:0] off = t.addr - base;
        bit exp_err;
        if (t.write) begin
            bit was_busy = model.busy;
            n_writes++;
            exp_err = model.write(t.addr, t.wdata, t.strb);
            if (t.slverr !== exp_err)
                `uvm_error("SB", $sformatf("PSLVERR=%0b, expected %0b: %s", t.slverr, exp_err,
                                           t.convert2string()))
            if (exp_err) n_errors_checked++;
            if (model.last_start != START_NONE)
                cg_start.sample(model.last_start, model.w, model.h, model.shift,
                                model.relu, model.irq_en);
            if (was_busy && model.in_window(t.addr) && t.addr[1:0] == 0)
                cg_busy.sample(off, exp_err);
            return;
        end
        n_reads++;
        exp_err = model.read_error(t.addr);
        if (t.slverr !== exp_err)
            `uvm_error("SB", $sformatf("PSLVERR=%0b, expected %0b: %s", t.slverr, exp_err,
                                       t.convert2string()))
        if (exp_err) begin
            n_errors_checked++;
            if (t.rdata !== 32'd0) `uvm_error("SB", "non-zero data on an error read")
            return;
        end
        if (off == R_STATUS && model.busy) begin
            // Either still running, or this is the read that reveals DONE.
            if (t.rdata === ((model.status() & ~ST_BUSY) | ST_DONE | ST_IRQ)) finish_job();
            else if (t.rdata !== model.status())
                `uvm_error("SB", $sformatf("STATUS=%08h while busy, model %08h",
                                           t.rdata, model.status()))
        end else if (off == R_CYCLES) begin
            if (!model.busy && model.ran != (t.rdata != 0))
                `uvm_error("SB", $sformatf("CYCLES=%0d, job has run: %0b", t.rdata, model.ran))
        end else if (t.rdata !== model.read_value(off)) begin
            `uvm_error("SB", $sformatf("read %08h = %08h, expected %08h", t.addr, t.rdata,
                                       model.read_value(off)))
        end
    endfunction

    function void write_irq(irq_event e);
        n_irq_edges++;
        // A rising interrupt during a job is the completion itself.
        if (e.value && model.busy && model.irq_en) finish_job();
        if (e.value !== (model.irq_en && model.irq_pending))
            `uvm_error("SB", $sformatf("irq=%0b at cycle %0d, model irq_en=%0b pending=%0b",
                                       e.value, e.cycle, model.irq_en, model.irq_pending))
    endfunction

    function void check_phase(uvm_phase phase);
        if (model.busy) `uvm_error("SB", "a job was still running when the test ended")
    endfunction

    function void report_phase(uvm_phase phase);
        `uvm_info("SB", $sformatf("reads=%0d writes=%0d error_responses=%0d jobs=%0d pixels=%0d irq_edges=%0d start_cov=%.1f%% busy_cov=%.1f%%",
                                  n_reads, n_writes, n_errors_checked, n_jobs, n_pixels, n_irq_edges,
                                  cg_start.get_inst_coverage(), cg_busy.get_inst_coverage()), UVM_NONE)
    endfunction
endclass
