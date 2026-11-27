// agent -> (scoreboard, coverage). The monitor's two analysis ports fan out
// to every subscriber connected to them.
class timer_env extends uvm_env;
    `uvm_component_utils(timer_env)

    apb_agent        agent;
    timer_scoreboard sb;
    timer_coverage   cov;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        agent = apb_agent::type_id::create("agent", this);
        sb    = timer_scoreboard::type_id::create("sb", this);
        cov   = timer_coverage::type_id::create("cov", this);
    endfunction

    function void connect_phase(uvm_phase phase);
        agent.mon.item_ap.connect(sb.apb_imp);
        agent.mon.irq_ap.connect(sb.irq_imp);
        agent.mon.item_ap.connect(cov.analysis_export);
        sb.mon = agent.mon;
    endfunction
endclass
