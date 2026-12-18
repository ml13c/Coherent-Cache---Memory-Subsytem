// bus_probe_if: one completed bus transaction per done pulse, bound into
// snoop_bus by tb_coh. done is the owner's response handshake; the other inputs
// are snoop_bus registers that hold the transaction until then. busy is high
// while the bus is not idle (for the bus-busy performance counter check).

interface bus_probe_if
  import cache_pkg::*;
(
  input logic       clk,
  input logic       done,
  input cache_id_t  owner,
  input bus_cmd_e   cmd,
  input line_addr_t addr,
  input logic       snp_hit,    // peer held the line (0 for WriteBack: not snooped)
  input logic       snp_dirty,  // peer held it in M and supplied the data
  input logic       busy
);

  clocking mon_cb @(posedge clk);
    input done, owner, cmd, addr, snp_hit, snp_dirty, busy;
  endclocking

endinterface
