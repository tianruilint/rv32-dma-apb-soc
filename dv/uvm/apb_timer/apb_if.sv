// SPDX-License-Identifier: CERN-OHL-S-2.0
`timescale 1ns / 1ps
`default_nettype none

// APB4 signal bundle shared by the UVM driver, the monitor and the DUT.
// The clocking blocks fix the sampling point: both driver and monitor read
// the values present just before the rising edge.
interface apb_if (input wire logic clk);
    logic        rst;
    logic [31:0] paddr;
    logic        psel;
    logic        penable;
    logic        pwrite;
    logic [31:0] pwdata;
    logic [3:0]  pstrb;
    logic        pready;
    logic [31:0] prdata;
    logic        pslverr;
    logic        irq;

    clocking drv_cb @(posedge clk);
        default input #1step;
        input pready, prdata, pslverr;
    endclocking

    clocking mon_cb @(posedge clk);
        default input #1step;
        input rst, paddr, psel, penable, pwrite, pwdata, pstrb,
              pready, prdata, pslverr, irq;
    endclocking

    // ---- APB protocol assertions (AMBA APB spec, chapter 3) ----
    // A transfer starts with one SETUP cycle (PSEL=1, PENABLE=0) and always
    // moves to ACCESS on the next edge.
    a_setup_to_access: assert property (@(posedge clk) disable iff (rst)
        psel && !penable |=> psel && penable)
        else $error("APB: SETUP not followed by ACCESS");

    // PENABLE is only legal while the slave is selected.
    a_enable_needs_sel: assert property (@(posedge clk) disable iff (rst)
        penable |-> psel)
        else $error("APB: PENABLE without PSEL");

    // While the slave stretches ACCESS, the master must hold everything.
    a_stable_in_wait: assert property (@(posedge clk) disable iff (rst)
        psel && penable && !pready |=> psel && penable &&
            $stable(paddr) && $stable(pwrite) && $stable(pwdata) && $stable(pstrb))
        else $error("APB: master changed signals during a wait state");

    // ACCESS lasts only until PREADY; then PENABLE must drop.
    a_enable_drops: assert property (@(posedge clk) disable iff (rst)
        psel && penable && pready |=> !penable)
        else $error("APB: PENABLE held after a completed transfer");

    // PSLVERR is only meaningful in the last ACCESS cycle.
    a_slverr_qualified: assert property (@(posedge clk) disable iff (rst)
        pslverr |-> psel && penable && pready)
        else $error("APB: PSLVERR outside a completing transfer");

    // No X on control signals after reset.
    a_no_x_ctrl: assert property (@(posedge clk) disable iff (rst)
        !$isunknown({psel, penable}) && (!psel || !$isunknown({paddr, pwrite})))
        else $error("APB: X on control signals");

    // Cover points: prove the interesting bus situations really happened.
    c_wait_state:   cover property (@(posedge clk) disable iff (rst) psel && penable && !pready);
    c_back_to_back: cover property (@(posedge clk) disable iff (rst)
        psel && penable && pready ##1 psel && !penable);
    c_error_resp:   cover property (@(posedge clk) disable iff (rst) pslverr);
endinterface

`default_nettype wire
