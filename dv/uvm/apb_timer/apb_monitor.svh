// Passive observer: counts clock edges since reset, reports every completed
// transfer on item_ap and every IRQ pin change on irq_ap. It never drives
// anything, so the same monitor also works on a bus driven by someone else.
class apb_monitor extends uvm_monitor;
    `uvm_component_utils(apb_monitor)

    virtual apb_if vif;
    uvm_analysis_port #(apb_seq_item) item_ap;
    uvm_analysis_port #(irq_event)    irq_ap;

    longint unsigned cycle;        // edges since the first edge out of reset
    int unsigned     n_transfers;

    function new(string name, uvm_component parent);
        super.new(name, parent);
        item_ap = new("item_ap", this);
        irq_ap  = new("irq_ap", this);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual apb_if)::get(this, "", "vif", vif))
            `uvm_fatal("NOVIF", "apb_monitor: no virtual interface in config_db")
    endfunction

    task run_phase(uvm_phase phase);
        bit          last_irq = 1'b0;
        bit          in_reset = 1'b1;
        int unsigned waits    = 0;
        forever begin
            @(vif.mon_cb);
            if (vif.mon_cb.rst !== 1'b0) begin
                in_reset = 1'b1;
                continue;
            end
            if (in_reset) begin
                // Cycle 0 is the first edge that sees reset released; the
                // DUT registers hold their reset values at this point.
                in_reset = 1'b0;
                cycle    = 0;
                last_irq = 1'b0;
                waits    = 0;
            end else begin
                cycle++;
            end

            if (vif.mon_cb.irq !== last_irq) begin
                irq_event e = irq_event::type_id::create("irq");
                e.value = vif.mon_cb.irq;
                e.cycle = cycle;
                irq_ap.write(e);
                last_irq = vif.mon_cb.irq;
            end

            if (vif.mon_cb.psel && vif.mon_cb.penable) begin
                if (vif.mon_cb.pready) begin
                    apb_seq_item t = apb_seq_item::type_id::create("mon_item");
                    t.addr        = vif.mon_cb.paddr;
                    t.write       = vif.mon_cb.pwrite;
                    t.wdata       = vif.mon_cb.pwdata;
                    t.strb        = vif.mon_cb.pstrb;
                    t.rdata       = vif.mon_cb.prdata;
                    t.slverr      = vif.mon_cb.pslverr;
                    t.wait_cycles = waits;
                    t.cycle       = cycle;
                    waits = 0;
                    n_transfers++;
                    item_ap.write(t);
                end else begin
                    waits++;
                end
            end
        end
    endtask
endclass
