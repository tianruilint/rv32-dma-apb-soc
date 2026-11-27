// Base test: builds the env, publishes the base address, runs one sequence
// and prints the verdict line the regression script looks for.
class conv_base_test extends uvm_test;
    `uvm_component_utils(conv_base_test)

    conv_env   env;
    bit [31:0] base = 32'h0010_00C0;   // same address as in the SoC map

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        uvm_config_db#(bit [31:0])::set(this, "*", "base", base);
        env = conv_env::type_id::create("env", this);
    endfunction

    virtual function conv_base_seq make_seq();
        return conv_reg_seq::type_id::create("seq");
    endfunction

    task run_phase(uvm_phase phase);
        conv_base_seq seq = make_seq();
        phase.raise_objection(this);
        seq.start(env.agent.sqr);
        #200ns;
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

class conv_reg_test extends conv_base_test;
    `uvm_component_utils(conv_reg_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
endclass

class conv_job_test extends conv_base_test;
    `uvm_component_utils(conv_job_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function conv_base_seq make_seq();
        return conv_job_seq::type_id::create("seq");
    endfunction
endclass

class conv_random_test extends conv_base_test;
    `uvm_component_utils(conv_random_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function conv_base_seq make_seq();
        return conv_all_seq::type_id::create("seq");
    endfunction
endclass
