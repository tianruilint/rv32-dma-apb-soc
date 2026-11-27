// SPDX-License-Identifier: CERN-OHL-S-2.0
// Convolution-accelerator verification components. The APB agent is the one
// written for the timer (dv/uvm/apb_timer/apb_pkg.sv), used here unchanged.
package conv_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import apb_pkg::*;

    `include "conv_ram.svh"
    `include "conv_model.svh"
    `include "conv_scoreboard.svh"
    `include "conv_coverage.svh"
    `include "conv_env.svh"
    `include "conv_seqs.svh"
    `include "conv_tests.svh"
endpackage
