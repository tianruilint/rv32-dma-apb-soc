// Register-level functional coverage, fed by the APB monitor.
class conv_coverage extends uvm_subscriber #(apb_seq_item);
    `uvm_component_utils(conv_coverage)

    bit [31:0] base;

    typedef enum {C_CTRL, C_STATUS, C_SRC, C_DST, C_DIM, C_KERNEL0, C_KERNEL1,
                  C_KERNEL2, C_BIAS, C_CYCLES, C_RESERVED, C_UNALIGNED, C_OUTSIDE} reg_e;

    covergroup cg_bus with function sample(reg_e r, bit wr, bit err, bit [3:0] strb,
                                           bit [31:0] wdata);
        option.per_instance = 1;
        cp_reg: coverpoint r {
            bins ctrl = {C_CTRL}; bins status = {C_STATUS}; bins src = {C_SRC};
            bins dst = {C_DST}; bins dim = {C_DIM}; bins kernel0 = {C_KERNEL0};
            bins kernel1 = {C_KERNEL1}; bins kernel2 = {C_KERNEL2}; bins bias = {C_BIAS};
            bins cycles = {C_CYCLES}; bins reserved = {C_RESERVED};
            bins unaligned = {C_UNALIGNED}; bins outside = {C_OUTSIDE};
        }
        cp_dir: coverpoint wr { bins rd = {0}; bins wr = {1}; }
        cp_err: coverpoint err { bins okay = {0}; bins slverr = {1}; }
        reg_x_dir: cross cp_reg, cp_dir;
        cp_strb: coverpoint strb iff (wr && r == C_SRC) {
            bins all = {4'hF}; bins none = {4'h0};
            bins single[] = {4'h1, 4'h2, 4'h4, 4'h8};
            bins mixed = {[4'h3:4'h7], [4'h9:4'hE]};
        }
        cp_dim_strb: coverpoint strb[1:0] iff (wr && r == C_DIM) { bins sel[] = {[0:3]}; }
        cp_ctrl_nostrb: coverpoint strb[0] iff (wr && r == C_CTRL) { bins ignored = {0}; bins used = {1}; }
        cp_w1c: coverpoint wdata[4:1] iff (wr && r == C_STATUS && strb[0]) {
            bins none = {0}; bins done = {4'b0001}; bins error = {4'b0010};
            bins irq = {4'b0100}; bins reject = {4'b1000}; bins several = default;
        }
    endgroup

    function new(string name, uvm_component parent);
        super.new(name, parent);
        cg_bus = new();
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(bit [31:0])::get(this, "", "base", base))
            `uvm_fatal("NOBASE", "accelerator base address not set")
    endfunction

    function void write(apb_seq_item t);
        reg_e r;
        bit [31:0] off = t.addr - base;
        if (t.addr < base || off >= 32'h40) r = C_OUTSIDE;
        else if (off[1:0] != 0) r = C_UNALIGNED;
        else if (off > 32'h24) r = C_RESERVED;
        else r = reg_e'(off >> 2);
        cg_bus.sample(r, t.write, t.slverr, t.strb, t.wdata);
    endfunction

    function void report_phase(uvm_phase phase);
        `uvm_info("COV", $sformatf("bus_cov=%.1f%%", cg_bus.get_inst_coverage()), UVM_NONE)
    endfunction
endclass
