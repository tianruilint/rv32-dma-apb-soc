// Bus-level functional coverage, fed by the monitor's analysis port.
class timer_coverage extends uvm_subscriber #(apb_seq_item);
    `uvm_component_utils(timer_coverage)

    bit [31:0]   base;

    typedef enum {R_CTRL, R_PERIOD, R_COUNT, R_STATUS, R_INVALID} reg_e;
    reg_e reg_sel;

    // Values are passed in through sample() (no references to class
    // members inside the covergroup), which keeps it portable.
    covergroup cg_bus with function sample(reg_e r, bit wr, bit err,
                                           int unsigned waits, bit [3:0] strb,
                                           bit [31:0] wdata);
        option.per_instance = 1;
        // Every coverpoint has explicit bins: automatic bins depend on the
        // tool's auto_bin_max and inflate the denominator.
        cp_reg:   coverpoint r {
            bins ctrl = {R_CTRL}; bins period = {R_PERIOD}; bins count = {R_COUNT};
            bins status = {R_STATUS}; bins invalid = {R_INVALID};
        }
        cp_dir:   coverpoint wr { bins rd = {0}; bins wr = {1}; }
        cp_err:   coverpoint err { bins okay = {0}; bins slverr = {1}; }
        // Wait states are a DUT build parameter (WAITS), so one build can only
        // ever see one value; they are covered by building WAITS=0 and 2 and
        // by the c_wait_state cover property in apb_if, not here.
        reg_x_dir: cross cp_reg, cp_dir;
        cp_period_strb: coverpoint strb iff (wr && r == R_PERIOD) {
            bins all        = {4'hF};
            bins none       = {4'h0};
            bins byte0_only = {4'h1};
            bins partial    = {[4'h2:4'hE]};
        }
        cp_ctrl_mode: coverpoint wdata[2:0] iff (wr && r == R_CTRL && strb[0]) { bins mode[] = {[0:7]}; }
        cp_ctrl_nostrb: coverpoint strb[0] iff (wr && r == R_CTRL) { bins ignored = {0}; }
        cp_w1c: coverpoint wdata[0] iff (wr && r == R_STATUS && strb[0]) { bins keep = {0}; bins clear = {1}; }
    endgroup

    function new(string name, uvm_component parent);
        super.new(name, parent);
        cg_bus = new();
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(bit [31:0])::get(this, "", "base", base))
            `uvm_fatal("NOBASE", "timer base address not set")
    endfunction

    function void write(apb_seq_item t);
        case (t.addr - base)
            32'h0:   reg_sel = R_CTRL;
            32'h4:   reg_sel = R_PERIOD;
            32'h8:   reg_sel = R_COUNT;
            32'hC:   reg_sel = R_STATUS;
            default: reg_sel = R_INVALID;
        endcase
        cg_bus.sample(reg_sel, t.write, t.slverr, t.wait_cycles, t.strb, t.wdata);
    endfunction

    function void report_phase(uvm_phase phase);
        // Per-bin hit counts are in coverage.dat (verilator_coverage).
        `uvm_info("COV", $sformatf("bus_cov=%.1f%%", cg_bus.get_inst_coverage()), UVM_NONE)
    endfunction
endclass
