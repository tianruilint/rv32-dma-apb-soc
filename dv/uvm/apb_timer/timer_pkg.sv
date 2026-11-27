// SPDX-License-Identifier: CERN-OHL-S-2.0
// Timer-specific verification components built on top of apb_pkg.
package timer_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import apb_pkg::*;

    `include "timer_model.svh"
    `include "timer_scoreboard.svh"
    `include "timer_coverage.svh"
    `include "timer_env.svh"
    `include "timer_seqs.svh"
    `include "timer_tests.svh"
endpackage
