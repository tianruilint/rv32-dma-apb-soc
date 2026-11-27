// Turns apb_seq_items into pin activity: optional idle cycles, one SETUP
// cycle, then ACCESS until PREADY. The read data and PSLVERR are written
// back into the same item so the sequence can use them (e.g. polling).
//
// Outputs are driven with nonblocking assignments right after a clock
// edge. When one transfer ends and the next starts on the same edge, PSEL
// is written twice in the same time step; NBAs keep program order, so the
// last write (the new SETUP) wins. Inputs are read through drv_cb, i.e. the
// values sampled at that edge.
class apb_driver extends uvm_driver #(apb_seq_item);
    `uvm_component_utils(apb_driver)

    virtual apb_if vif;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual apb_if)::get(this, "", "vif", vif))
            `uvm_fatal("NOVIF", "apb_driver: no virtual interface in config_db")
    endfunction

    task run_phase(uvm_phase phase);
        idle();
        @(vif.drv_cb);
        while (vif.rst !== 1'b0) @(vif.drv_cb);
        forever begin
            seq_item_port.get_next_item(req);
            drive(req);
            seq_item_port.item_done();
        end
    endtask

    task idle();
        vif.psel    <= 1'b0;
        vif.penable <= 1'b0;
        vif.pwrite  <= 1'b0;
        vif.paddr   <= '0;
        vif.pwdata  <= '0;
        vif.pstrb   <= '0;
    endtask

    task drive(apb_seq_item t);
        repeat (t.delay) @(vif.drv_cb);
        // SETUP
        vif.paddr   <= t.addr;
        vif.pwrite  <= t.write;
        vif.pwdata  <= t.write ? t.wdata : 32'h0;
        vif.pstrb   <= t.write ? t.strb  : 4'h0;
        vif.psel    <= 1'b1;
        vif.penable <= 1'b0;
        @(vif.drv_cb);
        // ACCESS
        vif.penable <= 1'b1;
        @(vif.drv_cb);
        t.wait_cycles = 0;
        while (vif.drv_cb.pready !== 1'b1) begin
            t.wait_cycles++;
            @(vif.drv_cb);
        end
        t.rdata  = vif.drv_cb.prdata;
        t.slverr = vif.drv_cb.pslverr;
        // Back to IDLE. A following item with delay=0 overrides this with a
        // new SETUP on the same edge (back-to-back transfers).
        vif.psel    <= 1'b0;
        vif.penable <= 1'b0;
        `uvm_info("DRV", t.convert2string(), UVM_HIGH)
    endtask
endclass
