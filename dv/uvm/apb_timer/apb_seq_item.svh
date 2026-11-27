// One APB transfer. The rand fields are what a sequence asks for; the
// fields after them are filled in by the driver (for the sequence) or the
// monitor (for the scoreboard and coverage).
class apb_seq_item extends uvm_sequence_item;
    rand bit [31:0]   addr;
    rand bit          write;
    rand bit [31:0]   wdata;
    rand bit [3:0]    strb;
    rand int unsigned delay;      // idle cycles before SETUP

    bit [31:0]        rdata;      // response
    bit               slverr;
    int unsigned      wait_cycles; // ACCESS cycles with PREADY=0
    longint unsigned  cycle;      // clock edge at which the transfer completed

    // A read never carries strobes (APB4 rule); short idle gaps by default.
    constraint c_read_strb { !write -> strb == 4'h0; }
    constraint c_delay     { delay dist {0 := 6, [1:3] := 3, [4:10] := 1}; }

    `uvm_object_utils_begin(apb_seq_item)
        `uvm_field_int(addr,   UVM_ALL_ON | UVM_HEX)
        `uvm_field_int(write,  UVM_ALL_ON)
        `uvm_field_int(wdata,  UVM_ALL_ON | UVM_HEX)
        `uvm_field_int(strb,   UVM_ALL_ON | UVM_BIN)
        `uvm_field_int(rdata,  UVM_ALL_ON | UVM_HEX | UVM_NOCOMPARE)
        `uvm_field_int(slverr, UVM_ALL_ON | UVM_NOCOMPARE)
    `uvm_object_utils_end

    function new(string name = "apb_seq_item");
        super.new(name);
    endfunction

    function string convert2string();
        return $sformatf("%s @%08h wdata=%08h strb=%b rdata=%08h err=%0b waits=%0d cyc=%0d",
                         write ? "WR" : "RD", addr, wdata, strb, rdata, slverr,
                         wait_cycles, cycle);
    endfunction
endclass

// Sent by the monitor whenever the IRQ pin changes value.
class irq_event extends uvm_object;
    bit              value;
    longint unsigned cycle;
    `uvm_object_utils(irq_event)
    function new(string name = "irq_event");
        super.new(name);
    endfunction
endclass
