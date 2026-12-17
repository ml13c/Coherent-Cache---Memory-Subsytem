// lookup_sva: tag lookup rules, bound into cache_ctrl.

module lookup_sva
  import cache_pkg::*;
#(
  parameter string NAME = "ctrl"
) (
  input logic            clk,
  input logic            rst,
  input logic            cpu_req_valid,
  input logic [WAYS-1:0] way_hit
);

  // A lookup hits at most one way. Two hits would make hit_way pick one of them
  // silently, so this is checked at the compare, not left to the data check.
  a_one_hit: assert property (@(posedge clk) disable iff (rst)
    cpu_req_valid |-> $onehot0(way_hit))
    else $error("%s: [a_one_hit] lookup hit more than one way (way_hit=%b)", NAME, way_hit);

endmodule
