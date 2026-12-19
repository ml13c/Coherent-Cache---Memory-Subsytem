# Source list, compile order, paths relative to the repo root.
# sim/run.sh reads this; lines starting with # are ignored.

# RTL
rtl/cache_pkg.sv
rtl/tag_array.sv
rtl/data_array.sv
rtl/cache_ctrl.sv
rtl/l1_cache.sv
rtl/snoop_bus.sv
rtl/perf_counters.sv
rtl/coherent_top.sv

# Board demo (fpga/): synthesizable, built by fpga/build.tcl, simulated by tb_board
fpga/demo_pkg.sv
fpga/traffic_gen.sv
fpga/bram_mem.sv
fpga/uart_tx.sv
fpga/uart_report.sv
fpga/seg7_display.sv
fpga/demo_top.sv
fpga/board_top.sv

# Testbench infrastructure
tb/env/line_if.sv
tb/env/cpu_if.sv
tb/env/probe_if.sv
tb/env/tag_probe_if.sv
tb/env/bus_probe_if.sv
tb/env/coh_probe_if.sv
tb/env/perf_if.sv
tb/sva/handshake_sva.sv
tb/sva/line_channel_sva.sv
tb/sva/cpu_port_sva.sv
tb/sva/tag_state_sva.sv
tb/sva/lookup_sva.sv
tb/sva/snoop_sva.sv
tb/sva/bus_sva.sv
tb/sva/swmr_sva.sv
tb/mem/mem_pkg.sv
tb/model/model_pkg.sv

# UVM environment
tb/env/cpu_agent_pkg.sv
tb/env/line_agent_pkg.sv
tb/env/l1_env_pkg.sv
tb/env/coh_env_pkg.sv
tb/tests/l1_seq_pkg.sv
tb/tests/l1_test_pkg.sv
tb/tests/coh_test_pkg.sv

# Test tops
tb/tests/tb_cache_pkg.sv
tb/tests/tb_mem_model.sv
tb/tests/tb_top.sv
tb/tests/tb_coh.sv
tb/tests/tb_board.sv
