// snoop_bus: atomic snooping bus for N_CACHES (2) caches. Round-robin arbiter,
// one coherence transaction at a time, and the only master on the memory channel.
//
// A transaction, from grant to response:
//   B_IDLE      grant the requesting cache (round robin)
//   B_GNT       wait for the owner's line channel request and capture it
//   B_SNOOP     snoop the peer (not for WriteBack: an M line has no other copy)
//   B_SNP_RESP  peer answers one cycle later: hit, dirty, line data
//   B_MEM_REQ   memory request, if one is needed:
//                 WriteBack from the owner          -> WriteBack
//                 BusRd, peer was M                 -> WriteBack of the peer's line
//                 BusRd/BusRdX, peer not M          -> read (BusRd/BusRdX)
//                 BusRdX with M peer, BusUpgr       -> none
//   B_MEM_WAIT  memory response
//   B_RESP      response to the owner; the grant ends with its handshake
// The owner holds bus_gnt from B_GNT to the B_RESP handshake, so the peer can
// never be snooped while it is itself in a transaction.
//
// Data source for the owner's response: the peer's line if it was M, else memory.
// A BusRd from an M peer updates memory, so both copies end clean in S.
// shared on the response: the peer held the line. A load fills E when nobody
// else holds it, S otherwise. (Stores fill M and ignore it.)

module snoop_bus
  import cache_pkg::*;
(
  input  logic                clk,
  input  logic                rst,

  // Arbitration, one pair per cache
  input  logic [N_CACHES-1:0] bus_req,
  output logic [N_CACHES-1:0] bus_gnt,

  // Line channel from each cache (slave)
  input  logic [N_CACHES-1:0] c_req_valid,
  output logic [N_CACHES-1:0] c_req_ready,
  input  bus_cmd_e            c_req_cmd   [N_CACHES],
  input  line_addr_t          c_req_addr  [N_CACHES],
  input  line_t               c_req_wdata [N_CACHES],
  output logic [N_CACHES-1:0] c_resp_valid,
  input  logic [N_CACHES-1:0] c_resp_ready,
  output line_t               c_resp_rdata,
  output logic                c_resp_shared,

  // Snoop port of each cache (master)
  output logic [N_CACHES-1:0] snoop_valid,
  output bus_cmd_e            snoop_cmd,
  output line_addr_t          snoop_addr,
  input  logic [N_CACHES-1:0] snoop_resp_valid,
  input  logic [N_CACHES-1:0] snoop_hit,
  input  logic [N_CACHES-1:0] snoop_dirty,
  input  line_t               snoop_rdata [N_CACHES],

  // Line channel to memory (master)
  output logic                mem_req_valid,
  input  logic                mem_req_ready,
  output bus_cmd_e            mem_req_cmd,
  output line_addr_t          mem_req_addr,
  output line_t               mem_req_wdata,
  input  logic                mem_resp_valid,
  output logic                mem_resp_ready,
  input  line_t               mem_resp_rdata,
  input  logic                mem_resp_shared  // memory drives 0; unused
);

  if (N_CACHES != 2) begin : g_n_check
    $error("snoop_bus: N_CACHES must be 2 (one peer per transaction)");
  end

  typedef enum logic [2:0] {
    B_IDLE,
    B_GNT,
    B_SNOOP,
    B_SNP_RESP,
    B_MEM_REQ,
    B_MEM_WAIT,
    B_RESP
  } bstate_e;

  bstate_e    state_q, state_d;
  cache_id_t  owner_q;     // cache holding the grant
  cache_id_t  prio_q;      // cache that wins if both request
  bus_cmd_e   cmd_q;       // owner's command
  line_addr_t addr_q;
  bus_cmd_e   mem_cmd_q;   // command sent to memory
  line_t      data_q;      // WriteBack data, peer's line or memory's line
  logic       snp_hit_q;   // peer held the line: shared on the response
  logic       snp_dirty_q; // peer held it in M and supplied it

  cache_id_t  peer;
  cache_id_t  winner;
  logic       own_req_hs;
  logic       mem_needed;
  bus_cmd_e   mem_cmd_d;

  assign peer = ~owner_q;

  // Round robin: prio_q wins a tie and passes to the other cache after each grant.
  always_comb begin
    winner = prio_q;
    if (!bus_req[prio_q]) winner = ~prio_q;
  end

  assign own_req_hs = (state_q == B_GNT) && c_req_valid[owner_q];

  // After the snoop: does memory take part, and with which command? (if/else, not
  // a case: cmd_q is datapath, X until the first transaction.)
  always_comb begin
    mem_needed = 1'b1;
    mem_cmd_d  = cmd_q;
    if (cmd_q == BUS_UPGR)
      mem_needed = 1'b0;
    else if (snoop_dirty[peer]) begin
      if (cmd_q == BUS_RD) mem_cmd_d  = BUS_WB;  // update memory with the peer's line
      else                 mem_needed = 1'b0;    // BusRdX: the peer supplies, requester ends in M
    end
  end

  always_comb begin
    state_d = state_q;
    unique case (state_q)
      B_IDLE:     if (|bus_req)                      state_d = B_GNT;
      B_GNT:      if (c_req_valid[owner_q])          state_d = (c_req_cmd[owner_q] == BUS_WB) ? B_MEM_REQ : B_SNOOP;
      B_SNOOP:                                       state_d = B_SNP_RESP;
      B_SNP_RESP:                                    state_d = mem_needed ? B_MEM_REQ : B_RESP;
      B_MEM_REQ:  if (mem_req_ready)                 state_d = B_MEM_WAIT;
      B_MEM_WAIT: if (mem_resp_valid)                state_d = B_RESP;
      B_RESP:     if (c_resp_ready[owner_q])         state_d = B_IDLE;
      default:                                       state_d = B_IDLE;
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q <= B_IDLE;
      owner_q <= '0;
      prio_q  <= '0;
    end else begin
      state_q <= state_d;
      if (state_q == B_IDLE && |bus_req) begin
        owner_q <= winner;
        prio_q  <= ~winner;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (own_req_hs) begin
      cmd_q       <= c_req_cmd[owner_q];
      addr_q      <= c_req_addr[owner_q];
      data_q      <= c_req_wdata[owner_q];
      mem_cmd_q   <= c_req_cmd[owner_q];  // WriteBack goes straight to memory
      snp_hit_q   <= 1'b0;
      snp_dirty_q <= 1'b0;
    end
    if (state_q == B_SNP_RESP) begin
      snp_hit_q   <= snoop_hit[peer];
      snp_dirty_q <= snoop_dirty[peer];
      mem_cmd_q   <= mem_cmd_d;
      if (snoop_dirty[peer]) data_q <= snoop_rdata[peer];
    end
    if (state_q == B_MEM_WAIT && mem_resp_valid && mem_cmd_q != BUS_WB)
      data_q <= mem_resp_rdata;
  end

  // ---------------------------------------------------------------------------
  // Outputs. Every valid comes from the state flop, never from a ready.
  // ---------------------------------------------------------------------------
  always_comb begin
    bus_gnt      = '0;
    c_req_ready  = '0;
    c_resp_valid = '0;
    snoop_valid  = '0;
    if (state_q != B_IDLE)   bus_gnt[owner_q]      = 1'b1;
    if (state_q == B_GNT)    c_req_ready[owner_q]  = 1'b1;
    if (state_q == B_RESP)   c_resp_valid[owner_q] = 1'b1;
    if (state_q == B_SNOOP)  snoop_valid[peer]     = 1'b1;
  end

  assign c_resp_rdata  = data_q;
  assign c_resp_shared = snp_hit_q;
  assign snoop_cmd     = cmd_q;
  assign snoop_addr    = addr_q;

  assign mem_req_valid  = (state_q == B_MEM_REQ);
  assign mem_req_cmd    = mem_cmd_q;
  assign mem_req_addr   = addr_q;
  assign mem_req_wdata  = data_q;
  assign mem_resp_ready = (state_q == B_MEM_WAIT);

endmodule
