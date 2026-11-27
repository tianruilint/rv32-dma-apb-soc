// SPDX-License-Identifier: CERN-OHL-S-2.0
// Reusable APB4 agent. Nothing in this package knows about the timer.
package apb_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"

    `include "apb_seq_item.svh"
    `include "apb_driver.svh"
    `include "apb_monitor.svh"
    `include "apb_agent.svh"
endpackage
