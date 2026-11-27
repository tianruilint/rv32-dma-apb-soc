// Register offsets and field bits, as firmware would use them.
localparam bit [31:0] CTRL   = 32'h0;
localparam bit [31:0] PERIOD = 32'h4;
localparam bit [31:0] COUNT  = 32'h8;
localparam bit [31:0] STATUS = 32'hC;
localparam bit [31:0] CTRL_EN = 32'h1, CTRL_PERIODIC = 32'h2, CTRL_IRQ_EN = 32'h4;

// Helpers shared by all timer sequences. The sequences never check data
// themselves; the scoreboard checks every transfer. They only read values
// they need for control flow (polling STATUS).
class timer_base_seq extends uvm_sequence #(apb_seq_item);
    `uvm_object_utils(timer_base_seq)
    bit [31:0] base;

    function new(string name = "timer_base_seq");
        super.new(name);
    endfunction

    task pre_body();
        if (!uvm_config_db#(bit [31:0])::get(null, get_full_name(), "base", base))
            `uvm_fatal("NOBASE", "timer base address not set")
    endtask

    // Randomize only the free fields, then pin the ones the caller chose.
    // (Plain assignments after randomize() keep the constraint problem
    // trivial and behave the same on every simulator.)
    task wr(bit [31:0] off, bit [31:0] data, bit [3:0] strb = 4'hF, int delay = -1);
        apb_seq_item t = apb_seq_item::type_id::create("wr");
        start_item(t);
        if (!t.randomize() with { write == 1; }) `uvm_fatal("RAND", "wr randomize failed")
        t.addr  = base + off;
        t.wdata = data;
        t.strb  = strb;
        if (delay >= 0) t.delay = delay;
        finish_item(t);
    endtask

    task rd(bit [31:0] off, output bit [31:0] data, input int delay = -1);
        apb_seq_item t = apb_seq_item::type_id::create("rd");
        start_item(t);
        if (!t.randomize() with { write == 0; }) `uvm_fatal("RAND", "rd randomize failed")
        t.addr = base + off;
        if (delay >= 0) t.delay = delay;
        finish_item(t);
        data = t.rdata;
    endtask

    // Poll STATUS until PENDING; give up after max_polls reads.
    task wait_pending(int max_polls, output bit seen);
        bit [31:0] s;
        seen = 0;
        repeat (max_polls) begin
            rd(STATUS, s);
            if (s[0]) begin seen = 1; return; end
        end
    endtask
endclass

// Reset values, every register written and read back once.
class timer_smoke_seq extends timer_base_seq;
    `uvm_object_utils(timer_smoke_seq)
    function new(string name = "timer_smoke_seq"); super.new(name); endfunction
    task body();
        bit [31:0] d;
        bit [31:0] regs[4] = '{CTRL, PERIOD, COUNT, STATUS};
        foreach (regs[i]) rd(regs[i], d);
        wr(PERIOD, 32'd20);
        rd(PERIOD, d);
        wr(CTRL, CTRL_EN);
        repeat (3) rd(COUNT, d);
        rd(STATUS, d);
        wr(CTRL, 0);
        rd(COUNT, d);
    endtask
endclass

// One-shot mode: random periods, poll for expiry, W1C, check it stopped.
class timer_oneshot_seq extends timer_base_seq;
    `uvm_object_utils(timer_oneshot_seq)
    int iterations = 20;
    function new(string name = "timer_oneshot_seq"); super.new(name); endfunction
    task body();
        bit [31:0] d;
        bit seen;
        repeat (iterations) begin
            int unsigned p = $urandom_range(1, 40);
            wr(PERIOD, p);
            wr(CTRL, CTRL_EN | ($urandom_range(0, 1) ? CTRL_IRQ_EN : 0));
            wait_pending(p + 10, seen);
            if (!seen) `uvm_error("SEQ", $sformatf("one-shot period %0d never expired", p))
            rd(CTRL, d);          // EN must have cleared itself
            rd(COUNT, d);
            wr(STATUS, 1);        // W1C
            rd(STATUS, d);
            wr(STATUS, 0);        // writing 0 must not clear anything
        end
    endtask
endclass

// Periodic mode with the IRQ enabled: service several expiries like an ISR.
class timer_periodic_seq extends timer_base_seq;
    `uvm_object_utils(timer_periodic_seq)
    int iterations = 8;
    function new(string name = "timer_periodic_seq"); super.new(name); endfunction
    task body();
        bit seen;
        bit [31:0] d;
        repeat (iterations) begin
            int unsigned p = $urandom_range(2, 30);
            wr(PERIOD, p);
            wr(CTRL, CTRL_EN | CTRL_PERIODIC | CTRL_IRQ_EN);
            repeat ($urandom_range(3, 6)) begin
                wait_pending(p + 10, seen);
                if (!seen) `uvm_error("SEQ", $sformatf("periodic %0d stopped", p))
                wr(STATUS, 1);
            end
            // Change the period while running, then switch IRQ off and on.
            wr(PERIOD, $urandom_range(1, 30), 4'h1);
            wr(CTRL, CTRL_EN | CTRL_PERIODIC);
            wait_pending(40, seen);
            wr(CTRL, CTRL_EN | CTRL_PERIODIC | CTRL_IRQ_EN);
            wr(STATUS, 1);
            wr(CTRL, 0);
            rd(STATUS, d);
        end
    endtask
endclass

// Hammer the corner cases on the same clock edge as an expiry:
// W1C vs expiry (expiry must win) and CTRL/PERIOD write vs expiry
// (configuration must win and the expiry is dropped).
class timer_race_seq extends timer_base_seq;
    `uvm_object_utils(timer_race_seq)
    int iterations = 300;
    function new(string name = "timer_race_seq"); super.new(name); endfunction
    task body();
        bit [31:0] d;
        wr(PERIOD, $urandom_range(1, 4));
        wr(CTRL, CTRL_EN | CTRL_PERIODIC | CTRL_IRQ_EN);
        repeat (iterations) begin
            randcase
                6: wr(STATUS, 1, 4'hF, $urandom_range(0, 2));
                2: wr(PERIOD, $urandom_range(1, 4), 4'hF, $urandom_range(0, 2));
                1: wr(CTRL, CTRL_EN | CTRL_PERIODIC | CTRL_IRQ_EN, 4'hF, $urandom_range(0, 2));
                1: rd(STATUS, d, 0);
                1: rd(COUNT, d, 0);
            endcase
        end
        wr(CTRL, 0);
        wr(STATUS, 1);
    endtask
endclass

// Illegal accesses: COUNT write, unmapped offsets, misaligned addresses,
// partial strobes and zero strobes that must be ignored.
class timer_error_seq extends timer_base_seq;
    `uvm_object_utils(timer_error_seq)
    function new(string name = "timer_error_seq"); super.new(name); endfunction
    task body();
        bit [31:0] d;
        bit [31:0] bad[7] = '{32'h10, 32'h14, 32'h3C, 32'h1, 32'h2, 32'h6, 32'hFFFF_FFF0};
        wr(COUNT, 32'h1234);
        foreach (bad[i]) begin
            wr(bad[i], $urandom());
            rd(bad[i], d);
        end
        // strobes: CTRL ignored without byte 0, PERIOD merges bytes
        wr(PERIOD, 32'hAABB_CCDD);
        wr(PERIOD, 32'h1122_3344, 4'b0101);
        rd(PERIOD, d);
        wr(PERIOD, 32'h0, 4'b0000);
        rd(PERIOD, d);
        wr(CTRL, CTRL_EN, 4'b1110);
        rd(CTRL, d);
        wr(STATUS, 1, 4'b1110);
        // a valid read right after an error response
        wr(32'h20, 0, 4'hF, 0);
        rd(CTRL, d, 0);
    endtask
endclass

// Constrained-random traffic over the whole register map.
class timer_random_seq extends timer_base_seq;
    `uvm_object_utils(timer_random_seq)
    int n_items = 1000;
    function new(string name = "timer_random_seq"); super.new(name); endfunction
    task body();
        repeat (n_items) begin
            apb_seq_item t = apb_seq_item::type_id::create("rnd");
            bit [31:0] off;
            randcase
                3: off = CTRL;
                3: off = PERIOD;
                2: off = COUNT;
                4: off = STATUS;
                1: off = {$urandom_range(4, 15), 2'b00};
                1: off = $urandom_range(1, 15);
            endcase
            start_item(t);
            if (!t.randomize()) `uvm_fatal("RAND", "random item failed")
            t.addr = base + off;
            if (t.write) begin
                case (off)
                    PERIOD: randcase
                                1: t.wdata = 0;
                                4: t.wdata = $urandom_range(1, 3);
                                4: t.wdata = $urandom_range(4, 40);
                                1: t.wdata = $urandom();
                            endcase
                    CTRL:   if ($urandom_range(0, 9) != 0) t.wdata[31:3] = 0;
                    STATUS: t.wdata[31:1] = 0;
                    default: ;
                endcase
                if ($urandom_range(0, 9) < 8) t.strb = 4'hF;
            end
            finish_item(t);
        end
    endtask
endclass

// Runs everything above in a random order, then random traffic.
class timer_all_seq extends timer_base_seq;
    `uvm_object_utils(timer_all_seq)
    function new(string name = "timer_all_seq"); super.new(name); endfunction
    task body();
        timer_base_seq seqs[$];
        timer_smoke_seq    s0 = timer_smoke_seq::type_id::create("smoke");
        timer_oneshot_seq  s1 = timer_oneshot_seq::type_id::create("oneshot");
        timer_periodic_seq s2 = timer_periodic_seq::type_id::create("periodic");
        timer_race_seq     s3 = timer_race_seq::type_id::create("race");
        timer_error_seq    s4 = timer_error_seq::type_id::create("error");
        timer_random_seq   s5 = timer_random_seq::type_id::create("random");
        seqs = '{s0, s1, s2, s3, s4};
        seqs.shuffle();
        foreach (seqs[i]) seqs[i].start(m_sequencer, this);
        s5.start(m_sequencer, this);
    endtask
endclass
