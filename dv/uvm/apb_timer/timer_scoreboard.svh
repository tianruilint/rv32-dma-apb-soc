// Cycle-aligned scoreboard.
//
// The monitor stamps every observation with the clock edge it was seen at.
// The scoreboard advances the reference model edge by edge up to that
// stamp, then compares:
//   * read data and PSLVERR of every completed transfer,
//   * every change of the IRQ pin (value and exact cycle).
// IRQ changes the model predicts but the monitor never reports are caught
// in check_phase.
`uvm_analysis_imp_decl(_apb)
`uvm_analysis_imp_decl(_irq)

class timer_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(timer_scoreboard)

    uvm_analysis_imp_apb #(apb_seq_item, timer_scoreboard) apb_imp;
    uvm_analysis_imp_irq #(irq_event,    timer_scoreboard) irq_imp;

    apb_monitor  mon;          // only used to read the final cycle count
    timer_model  model;
    bit [31:0]   base;

    longint unsigned model_cycle;      // edge the model state belongs to
    bit              model_irq_prev;
    longint unsigned exp_irq_cycle[$]; // predicted IRQ pin changes
    bit              exp_irq_value[$];

    int unsigned n_reads, n_writes, n_errors_checked, n_irq_edges, n_mismatch;
    int unsigned n_expire, n_collision, n_suppressed;

    // Functional coverage of internal scenarios the model can see.
    covergroup cg_events with function sample(bit oneshot, bit periodic, bit collision,
                                              bit suppressed, bit period_live, bit en_start,
                                              bit en_stop, bit cleared, bit masked);
        option.per_instance = 1;
        cp_expire_oneshot:  coverpoint oneshot     { bins hit = {1}; }
        cp_expire_periodic: coverpoint periodic    { bins hit = {1}; }
        cp_w1c_vs_expiry:   coverpoint collision   { bins hit = {1}; }
        cp_cfg_vs_expiry:   coverpoint suppressed  { bins hit = {1}; }
        cp_period_live:     coverpoint period_live { bins hit = {1}; }
        cp_start:           coverpoint en_start    { bins hit = {1}; }
        cp_stop_running:    coverpoint en_stop     { bins hit = {1}; }
        cp_clear_pending:   coverpoint cleared     { bins hit = {1}; }
        cp_expire_masked:   coverpoint masked      { bins hit = {1}; }
    endgroup

    function new(string name, uvm_component parent);
        super.new(name, parent);
        apb_imp   = new("apb_imp", this);
        irq_imp   = new("irq_imp", this);
        cg_events = new();
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(bit [31:0])::get(this, "", "base", base))
            `uvm_fatal("NOBASE", "timer base address not set")
        model = new(base);
    endfunction

    // Move the model forward to edge `cyc` (no transfers in between).
    function void advance_to(longint unsigned cyc);
        while (model_cycle < cyc) begin
            step_model(null);
        end
    endfunction

    function void step_model(apb_seq_item t);
        model.step(t);
        model_cycle++;
        if (model.ev_expire)     n_expire++;
        if (model.ev_collision)  n_collision++;
        if (model.ev_suppressed) n_suppressed++;
        cg_events.sample(model.ev_expire && !model.ev_reload, model.ev_reload,
                         model.ev_collision, model.ev_suppressed, model.ev_period_live,
                         model.ev_start, model.ev_stop, model.ev_clear,
                         model.ev_expire && !model.irq_en);
        if (model.irq() != model_irq_prev) begin
            exp_irq_cycle.push_back(model_cycle);
            exp_irq_value.push_back(model.irq());
            model_irq_prev = model.irq();
        end
    endfunction

    // ---- transfer observed at edge t.cycle ----
    function void write_apb(apb_seq_item t);
        bit        exp_err;
        bit [31:0] exp_data;
        advance_to(t.cycle);

        exp_err = !model.is_valid(t.addr, t.write);
        if (t.slverr !== exp_err) begin
            n_mismatch++;
            `uvm_error("SB_ERR", $sformatf("PSLVERR exp=%0b got: %s", exp_err, t.convert2string()))
        end
        if (exp_err) n_errors_checked++;

        if (!t.write) begin
            n_reads++;
            exp_data = model.read(t.addr);
            if (t.rdata !== exp_data) begin
                n_mismatch++;
                `uvm_error("SB_RDATA", $sformatf("exp=%08h got: %s", exp_data, t.convert2string()))
            end
        end else begin
            n_writes++;
        end

        step_model(t);  // the transfer takes effect on this same edge
    endfunction

    // ---- IRQ pin change observed at edge e.cycle ----
    function void write_irq(irq_event e);
        advance_to(e.cycle);
        n_irq_edges++;
        if (exp_irq_cycle.size() == 0) begin
            n_mismatch++;
            `uvm_error("SB_IRQ", $sformatf("unexpected IRQ->%0b at cycle %0d", e.value, e.cycle))
            return;
        end
        if (exp_irq_cycle[0] != e.cycle || exp_irq_value[0] != e.value) begin
            n_mismatch++;
            `uvm_error("SB_IRQ", $sformatf("IRQ->%0b at cycle %0d, model expected ->%0b at cycle %0d",
                       e.value, e.cycle, exp_irq_value[0], exp_irq_cycle[0]))
        end
        void'(exp_irq_cycle.pop_front());
        void'(exp_irq_value.pop_front());
    endfunction

    function void check_phase(uvm_phase phase);
        advance_to(mon.cycle);
        if (exp_irq_cycle.size() != 0) begin
            n_mismatch++;
            `uvm_error("SB_IRQ", $sformatf("%0d predicted IRQ change(s) never seen, first ->%0b at cycle %0d",
                       exp_irq_cycle.size(), exp_irq_value[0], exp_irq_cycle[0]))
        end
    endfunction

    function void report_phase(uvm_phase phase);
        `uvm_info("SB", $sformatf(
            "cycles=%0d reads=%0d writes=%0d slverr=%0d irq_edges=%0d expiries=%0d w1c_collisions=%0d cfg_suppressed=%0d mismatches=%0d event_cov=%.1f%%",
            model_cycle, n_reads, n_writes, n_errors_checked, n_irq_edges, n_expire,
            n_collision, n_suppressed, n_mismatch, cg_events.get_inst_coverage()), UVM_NONE)
    endfunction
endclass
