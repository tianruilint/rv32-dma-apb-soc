// The timer's APB agent, reused unchanged, feeding this block's scoreboard
// and coverage.
class conv_env extends uvm_env;
    `uvm_component_utils(conv_env)

    apb_agent       agent;
    conv_scoreboard sb;
    conv_coverage   cov;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        agent = apb_agent::type_id::create("agent", this);
        sb    = conv_scoreboard::type_id::create("sb", this);
        cov   = conv_coverage::type_id::create("cov", this);
    endfunction

    function void connect_phase(uvm_phase phase);
        agent.mon.item_ap.connect(sb.apb_imp);
        agent.mon.irq_ap.connect(sb.irq_imp);
        agent.mon.item_ap.connect(cov.analysis_export);
    endfunction
endclass
