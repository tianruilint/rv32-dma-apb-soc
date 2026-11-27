# OpenROAD-flow-scripts design config: convolution accelerator on Nangate45.
# Run from the ORFS flow/ directory, one variant per LANES value:
#   make DESIGN_CONFIG=<repo>/pnr/nangate45/config.mk FLOW_VARIANT=lanes4
# FLOW_VARIANT is lanes1, lanes2, lanes4, lanes8 or lanes16.

PNR_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
REPO_DIR := $(abspath $(PNR_DIR)/../..)

export DESIGN_NAME     = p2_conv_accel
export DESIGN_NICKNAME = p2_conv_accel
export PLATFORM        = nangate45

export VERILOG_FILES = $(REPO_DIR)/rtl/soc/p2_conv_datapath.sv \
                       $(REPO_DIR)/rtl/soc/p2_conv_accel.sv

FLOW_VARIANT ?= lanes4
export VERILOG_TOP_PARAMS = LANES $(patsubst lanes%,%,$(FLOW_VARIANT))

export SDC_FILE = $(PNR_DIR)/constraint_2p0ns.sdc

export CORE_UTILIZATION = 40
export PLACE_DENSITY    = 0.60
