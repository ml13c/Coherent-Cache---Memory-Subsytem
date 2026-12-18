// perf_if: coherent_top's performance counter port. The test pulses clear through
// drv_cb; coh_perf_monitor samples rst, clear and the counters through mon_cb.

interface perf_if
  import cache_pkg::*;
(
  input logic clk,
  input logic rst
);

  logic  clear = 1'b0;
  perf_t cnt [N_PERF];

  clocking drv_cb @(posedge clk);
    output clear;
  endclocking

  clocking mon_cb @(posedge clk);
    input rst, clear, cnt;
  endclocking

endinterface
