// bus_sva: arbitration and snoop-port rules, bound into snoop_bus.

module bus_sva
  import cache_pkg::*;
#(
  parameter string NAME = "bus"
) (
  input logic                clk,
  input logic                rst,
  input logic [N_CACHES-1:0] bus_req,
  input logic [N_CACHES-1:0] bus_gnt,
  input logic [N_CACHES-1:0] c_req_valid,
  input logic [N_CACHES-1:0] c_resp_valid,
  input logic [N_CACHES-1:0] c_resp_ready,
  input logic [N_CACHES-1:0] snoop_valid,
  input logic [N_CACHES-1:0] snoop_resp_valid,
  input logic                mem_req_valid,
  input bus_cmd_e            mem_req_cmd
);

  // At most one cache owns the bus.
  a_gnt_onehot: assert property (@(posedge clk) disable iff (rst)
    $onehot0(bus_gnt))
    else $error("%s: [a_gnt_onehot] bus_gnt=%b", NAME, bus_gnt);

  // Memory never sees BusUpgr.
  a_no_upgr_mem: assert property (@(posedge clk) disable iff (rst)
    mem_req_valid |-> mem_req_cmd != BUS_UPGR)
    else $error("%s: [a_no_upgr_mem] BusUpgr sent to memory", NAME);

  // Round robin: if both caches were asking when a grant was decided, it goes to
  // the cache that did not get the previous one. The bus is idle for a cycle
  // between transactions, so a new grant is bus_gnt rising from all-zero.
  logic [N_CACHES-1:0] gnt_q, req_q;
  logic                seen_q;    // a grant since reset
  cache_id_t           last_q;    // cache granted last
  logic                new_gnt, rr_bad;
  cache_id_t           gnt_id;

  always_comb begin
    gnt_id = '0;
    for (int i = 0; i < N_CACHES; i++)
      if (bus_gnt[i]) gnt_id = cache_id_t'(i);
  end

  assign new_gnt = (bus_gnt != '0) && (gnt_q == '0);
  assign rr_bad  = new_gnt && seen_q && (req_q == '1) && bus_gnt[last_q];

  always_ff @(posedge clk) begin
    gnt_q <= bus_gnt;
    req_q <= bus_req;
    if (rst)          seen_q <= 1'b0;
    else if (new_gnt) seen_q <= 1'b1;
    if (new_gnt) last_q <= gnt_id;
  end

  a_round_robin: assert property (@(posedge clk) disable iff (rst)
    !rr_bad)
    else $error("%s: [a_round_robin] both caches requested, cache %0d granted twice in a row", NAME, last_q);

  for (genvar i = 0; i < N_CACHES; i++) begin : g_cache
    // A cache drives its line channel only while granted.
    a_req_granted: assert property (@(posedge clk) disable iff (rst)
      c_req_valid[i] |-> bus_gnt[i])
      else $error("%s: [a_req_granted] cache %0d request without grant", NAME, i);

    // The grant lasts until the owner's response handshake.
    a_gnt_held: assert property (@(posedge clk) disable iff (rst)
      bus_gnt[i] && !(c_resp_valid[i] && c_resp_ready[i]) |=> bus_gnt[i])
      else $error("%s: [a_gnt_held] cache %0d lost the grant before its response", NAME, i);

    // A grant is given only to a cache that asked for it.
    a_gnt_requested: assert property (@(posedge clk) disable iff (rst)
      $rose(bus_gnt[i]) |-> $past(bus_req[i]))
      else $error("%s: [a_gnt_requested] cache %0d granted without bus_req", NAME, i);

    // Snoop port: never the owner, and exactly one response, one cycle later.
    a_snoop_peer: assert property (@(posedge clk) disable iff (rst)
      snoop_valid[i] |-> !bus_gnt[i])
      else $error("%s: [a_snoop_peer] cache %0d snooped while it owns the bus", NAME, i);

    a_snoop_resp: assert property (@(posedge clk) disable iff (rst)
      snoop_resp_valid[i] == $past(snoop_valid[i]))
      else $error("%s: [a_snoop_resp] cache %0d snoop response not exactly 1 cycle after the snoop", NAME, i);
  end

endmodule
