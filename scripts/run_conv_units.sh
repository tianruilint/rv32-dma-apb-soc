#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
# Unit tests of the convolution accelerator: model self-test, lint, then the
# full unit testbench for every LANES value and three seeds.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p reports/p2_soc build/conv_vectors

python3 scripts/conv_model.py selftest > reports/p2_soc/conv-model-selftest.log
python3 scripts/check_sim_log.py reports/p2_soc/conv-model-selftest.log CONV_MODEL_SELFTEST_PASS

rtl=(rtl/soc/p2_conv_datapath.sv rtl/soc/p2_conv_accel.sv)

# APB decoder with the timer and the accelerator behind it.
verilator --lint-only -Wall --top-module p2_apb_mux rtl/soc/p2_apb_mux.sv \
  > reports/p2_soc/apb-mux-lint.log 2>&1
verilator --binary --timing --assert -Wall -Wno-UNUSEDSIGNAL \
  -Wno-PROCASSINIT -Wno-BLKSEQ -Wno-DECLFILENAME -j 4 \
  --top-module soc_apb_mux_test --Mdir build/apb_mux \
  rtl/soc/p2_apb_mux.sv rtl/p2_apb_timer.sv "${rtl[@]}" tb/soc_apb_mux_test.sv \
  > reports/p2_soc/apb-mux-build.log 2>&1
timeout 60 build/apb_mux/Vsoc_apb_mux_test > reports/p2_soc/apb-mux-test.log 2>&1
python3 scripts/check_sim_log.py reports/p2_soc/apb-mux-test.log SOC_APB_MUX_PASS
lanes_list=${CONV_LANES:-"1 2 4 8 16"}
seeds=${CONV_SEEDS:-"1 20260925 314159265"}

for lanes in $lanes_list; do
  verilator --lint-only -Wall -GLANES="$lanes" --top-module p2_conv_accel "${rtl[@]}" \
    > "reports/p2_soc/conv-lint-lanes$lanes.log" 2>&1
  if grep -q '%Warning\|%Error' "reports/p2_soc/conv-lint-lanes$lanes.log"; then
    echo "CONV_LINT_FAIL lanes=$lanes"; exit 1
  fi
  verilator --binary --timing --assert -Wall -Wno-UNUSEDSIGNAL \
    -Wno-PROCASSINIT -Wno-BLKSEQ -j 4 -GLANES="$lanes" \
    --top-module soc_conv_tb --Mdir "build/conv_unit_lanes$lanes" \
    rtl/soc/p2_axil_if.sv "${rtl[@]}" tb/soc_protocol_checker.sv tb/soc_conv_tb.sv \
    > "reports/p2_soc/conv-build-lanes$lanes.log" 2>&1
  for seed in $seeds; do
    python3 scripts/conv_model.py vectors --seed "$seed" --random 24 \
      --out "build/conv_vectors/seed$seed.txt" > /dev/null
    log="reports/p2_soc/conv-unit-lanes$lanes-seed$seed.log"
    timeout 600 "build/conv_unit_lanes$lanes/Vsoc_conv_tb" \
      +VECTORS="build/conv_vectors/seed$seed.txt" +SEED="$seed" > "$log" 2>&1
    python3 scripts/check_sim_log.py "$log" "PASS soc_conv_tb 10 groups lanes=$lanes"
  done
done
grep -h CONV_PERF reports/p2_soc/conv-unit-lanes*-seed1.log
echo "CONV_UNITS_PASS lanes=($lanes_list) seeds=($seeds)"
