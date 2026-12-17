// probe_if: white-box view of controller state that the black-box checks cannot
// see. Bound into cache_ctrl by tb_top; components read it through a virtual
// interface, so no UVM component holds a hierarchical path into the RTL.

interface probe_if
  import cache_pkg::*;
(
  input logic clk,
  input way_t way_q   // hit way on a hit, victim/fill way on a miss
);

  // Sampled before the edge, like every other monitor clocking block. A monitor
  // waiting on cpu_if.mon_cb reads mon_cb.way_q here and gets the value from
  // before the response edge, even when the next request is accepted on it.
  clocking mon_cb @(posedge clk);
    input way_q;
  endclocking

endinterface
