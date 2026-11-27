// Base test: builds the env, publishes the base address, runs the sequence
// chosen by the derived class, and prints a one-line PASS/FAIL verdict
// that the regression script greps for.
class timer_base_test extends uvm_test;
    `uvm_component_utils(timer_base_test)

    timer_env  env;
    bit [31:0] base = 32'h0010_0080;   // same address as in the SoC map

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        uvm_config_db#(bit [31:0])::set(this, "*", "base", base);
        env = timer_env::type_id::create("env", this);
    endfunction

    function void end_of_elaboration_phase(uvm_phase phase);
        if (uvm_report_enabled(UVM_HIGH)) uvm_top.print_topology();
    endfunction

    virtual function timer_base_seq make_seq();
        return timer_smoke_seq::type_id::create("seq");
    endfunction

    task run_phase(uvm_phase phase);
        timer_base_seq seq = make_seq();
        phase.raise_objection(this);
        seq.start(env.agent.sqr);
        // let in-flight expiries reach the IRQ pin before stopping
        #500ns;
        phase.drop_objection(this);
    endtask

    function void report_phase(uvm_phase phase);
        uvm_report_server rs = uvm_report_server::get_server();
        int errs = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
        if (errs == 0 && env.agent.mon.n_transfers > 0)
            `uvm_info("RESULT", $sformatf("TEST PASSED (%s)", get_type_name()), UVM_NONE)
        else
            `uvm_info("RESULT", $sformatf("TEST FAILED (%s) errors=%0d", get_type_name(), errs), UVM_NONE)
    endfunction
endclass

class timer_smoke_test extends timer_base_test;
    `uvm_component_utils(timer_smoke_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
endclass

class timer_oneshot_test extends timer_base_test;
    `uvm_component_utils(timer_oneshot_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function timer_base_seq make_seq();
        return timer_oneshot_seq::type_id::create("seq");
    endfunction
endclass

class timer_periodic_test extends timer_base_test;
    `uvm_component_utils(timer_periodic_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function timer_base_seq make_seq();
        return timer_periodic_seq::type_id::create("seq");
    endfunction
endclass

class timer_race_test extends timer_base_test;
    `uvm_component_utils(timer_race_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function timer_base_seq make_seq();
        return timer_race_seq::type_id::create("seq");
    endfunction
endclass

class timer_error_test extends timer_base_test;
    `uvm_component_utils(timer_error_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function timer_base_seq make_seq();
        return timer_error_seq::type_id::create("seq");
    endfunction
endclass

class timer_random_test extends timer_base_test;
    `uvm_component_utils(timer_random_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function timer_base_seq make_seq();
        return timer_all_seq::type_id::create("seq");
    endfunction
endclass
