// Transaction-level reference model of p2_apb_timer, written from the
// register description in the README, not copied from the RTL.
//
// The model advances one clock edge per call to step(). Between edges it
// holds the register values the DUT should hold, so a read observed at
// edge k is compared against the state before step(k).
class timer_model;
    bit [31:0] base;

    // architectural state
    bit        enable, periodic, irq_en, pending;
    bit [31:0] period, count;

    // what happened on the last step (used for coverage and debug)
    bit ev_expire, ev_clear, ev_collision, ev_suppressed, ev_reload;
    bit ev_period_live, ev_start, ev_stop;

    function new(bit [31:0] base);
        this.base = base;
        reset();
    endfunction

    function void reset();
        {enable, periodic, irq_en, pending} = '0;
        period = 0;
        count  = 0;
    endfunction

    function bit running();
        return enable && period != 0 && count != 0;
    endfunction

    function bit irq();
        return pending && irq_en;
    endfunction

    // ---- register map ----
    function bit is_valid(bit [31:0] addr, bit write);
        case (addr - base)
            32'h0, 32'h4, 32'hC: return 1'b1;
            32'h8:               return !write;   // COUNT is read-only
            default:             return 1'b0;
        endcase
    endfunction

    function bit [31:0] read(bit [31:0] addr);
        case (addr - base)
            32'h0:   return {29'd0, irq_en, periodic, enable};
            32'h4:   return period;
            32'h8:   return count;
            32'hC:   return {30'd0, running(), pending};
            default: return 32'h0;
        endcase
    endfunction

    // ---- one clock edge; t == null means no APB transfer on this edge ----
    function void step(apb_seq_item t);
        bit        wr_ctrl, wr_period, clear;
        bit [31:0] new_period;
        bit        n_enable, n_periodic, n_irq_en;
        bit [31:0] n_period, n_count;

        wr_ctrl   = t != null && t.write && t.addr == base       && t.strb[0];
        wr_period = t != null && t.write && t.addr == base + 4   && t.strb != 0;
        clear     = t != null && t.write && t.addr == base + 12  && t.strb[0] && t.wdata[0];

        new_period = period;
        if (wr_period)
            for (int b = 0; b < 4; b++)
                if (t.strb[b]) new_period[8*b +: 8] = t.wdata[8*b +: 8];

        {ev_expire, ev_clear, ev_collision, ev_suppressed, ev_reload} = '0;
        {ev_period_live, ev_start, ev_stop} = '0;

        n_enable = enable;  n_periodic = periodic;  n_irq_en = irq_en;
        n_period = period;  n_count    = count;

        // 1. Countdown. A configuration write on the same edge replaces it.
        if (running()) begin
            if (wr_ctrl || wr_period) begin
                ev_suppressed = (count == 1);
            end else if (count == 1) begin
                ev_expire = 1'b1;
                if (periodic) begin
                    n_count   = period;
                    ev_reload = 1'b1;
                end else begin
                    n_enable  = 1'b0;
                    n_count   = 0;
                end
            end else begin
                n_count = count - 1;
            end
        end

        // 2. CTRL write: enabling from disabled loads COUNT from PERIOD,
        //    disabling clears COUNT, rewriting while enabled keeps COUNT.
        if (wr_ctrl) begin
            n_enable   = t.wdata[0];
            n_periodic = t.wdata[1];
            n_irq_en   = t.wdata[2];
            if (!t.wdata[0]) begin
                n_count = 0;
                ev_stop = enable;
            end else if (!enable) begin
                n_count  = period;
                ev_start = 1'b1;
            end
        end

        // 3. PERIOD write (byte strobes): restarts COUNT if enabled.
        if (wr_period) begin
            n_period = new_period;
            if (enable) begin
                n_count        = new_period;
                ev_period_live = 1'b1;
            end
        end

        // 4. STATUS.PENDING is sticky; an expiry beats a same-edge W1C.
        ev_clear     = clear && pending;
        ev_collision = clear && ev_expire;
        pending      = (pending && !clear) || ev_expire;

        enable = n_enable;  periodic = n_periodic;  irq_en = n_irq_en;
        period = n_period;  count    = n_count;
    endfunction
endclass
