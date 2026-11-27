# Same style as the RV32I core constraints: 0.1 ns setup uncertainty,
# 0.5 ns input and output delay, 5 fF output load. Clock period 2.0 ns.
create_clock -name clk -period 2.0 [get_ports clk]
set_clock_uncertainty -setup 0.10 [get_clocks clk]
set io_in [get_ports {rst paddr* psel penable pwrite pwdata* pstrb* m_arready m_rvalid m_rdata* m_rresp* m_rid* m_awready m_wready m_bvalid m_bresp* m_bid*}]
set_input_delay -clock clk -max 0.50 $io_in
set_input_delay -clock clk -min 0.00 $io_in
set_input_transition 0.05 $io_in
set_output_delay -clock clk -max 0.50 [all_outputs]
set_output_delay -clock clk -min 0.00 [all_outputs]
set_load 5.0 [all_outputs]
