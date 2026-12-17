// snoop_sva: controller rules that involve the bus, bound into cache_ctrl.
// in_txn is high while this cache's own transaction is on the line channel (REQ
// or WAIT); the bind computes it from mem_req_valid and mem_resp_ready.

module snoop_sva
  import cache_pkg::*;
#(
  parameter string NAME = "ctrl"
) (
  input logic     clk,
  input logic     rst,
  input logic     snoop_valid,
  input bus_cmd_e snoop_cmd,
  input logic     bus_gnt,
  input logic     in_txn,
  input logic     gnt_hs,
  input logic     hit,
  input mesi_e    hit_state,
  input logic     req_we_q
);

  // Atomic bus: a cache is never snooped while it owns the bus.
  a_snoop_not_owner: assert property (@(posedge clk) disable iff (rst)
    snoop_valid |-> !bus_gnt && !in_txn)
    else $error("%s: [a_snoop_not_owner] snoop while this cache owns the bus", NAME);

  // WriteBacks are not snooped.
  a_snoop_cmd: assert property (@(posedge clk) disable iff (rst)
    snoop_valid |-> snoop_cmd != BUS_WB)
    else $error("%s: [a_snoop_cmd] WriteBack snooped", NAME);

  // At the grant the requested line can be present only for a store to S (an
  // upgrade): a load miss or store miss cannot gain the line while waiting.
  a_grant_hit_is_upgrade: assert property (@(posedge clk) disable iff (rst)
    gnt_hs && hit |-> req_we_q && hit_state == MESI_S)
    else $error("%s: [a_grant_hit_is_upgrade] line present at grant in state %s, we=%b",
                NAME, hit_state.name(), req_we_q);

endmodule
