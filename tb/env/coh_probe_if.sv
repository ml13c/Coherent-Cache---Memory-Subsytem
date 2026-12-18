// coh_probe_if: white-box coherence events from one cache controller, for
// transition and race coverage. Bound into cache_ctrl by tb_coh. Every event is
// registered at the clock edge that ends its cycle, so a monitor reading mon_cb
// at the next edge sees each one exactly once.
//
//   cpu_ev    an access completed: from-state, operation, to-state of its line.
//             A hit completes in its accept cycle; a miss when its fill writes
//             the line (from I), an upgrade when it completes (from S).
//   snp_ev    a snoop: command and the state the line was in (I on a miss)
//   evict_ev  a valid line left the cache to make room: M by its WriteBack, S or
//             E silently when the fill overwrites it
//   race_*    decided at the first bus grant of a miss, against what the lookup
//             saw when the request was accepted:
//               race_upgr  a store to S lost its line to a snoop: BusRdX, not BusUpgr
//               race_wb    the dirty victim was snooped (M -> S or I): no WriteBack;
//                          race_wb_state is the victim's state at the grant
//
// Only whole signals and whole arrays are connected (bugs.md #5).

interface coh_probe_if
  import cache_pkg::*;
(
  input logic     clk,
  input logic     rst,
  input logic     req_hs,
  input logic     cpu_req_we,
  input logic     hit,
  input logic     cpu_hit,
  input mesi_e    hit_state,
  input logic     snoop_valid,
  input bus_cmd_e snoop_cmd,
  input logic     gnt_hs,
  input logic     upgrade,
  input logic     victim_dirty,
  input way_t     victim_way,
  input way_t     way_q,
  input mesi_e    tag_rd_state [WAYS],
  input logic     fill_hs,
  input logic     upgr_done,
  input logic     wb_done,
  input mesi_e    tag_wr_state
);

  logic     cpu_ev,   cpu_we;
  mesi_e    cpu_from, cpu_to;
  logic     snp_ev;
  bus_cmd_e snp_cmd;
  mesi_e    snp_state;
  logic     evict_ev;
  mesi_e    evict_state;
  logic     race_upgr, race_wb;
  mesi_e    race_wb_state;

  // The miss in progress, as seen at accept
  logic     pend_q;      // accepted, first grant not seen yet
  logic     pend_we_q;
  logic     acc_upgr_q;  // store to S
  logic     acc_wb_q;    // victim dirty
  way_t     acc_vway_q;

  always_ff @(posedge clk) begin
    cpu_ev    <= 1'b0;
    snp_ev    <= 1'b0;
    evict_ev  <= 1'b0;
    race_upgr <= 1'b0;
    race_wb   <= 1'b0;
    if (rst) begin
      pend_q <= 1'b0;
    end else begin
      if (snoop_valid) begin
        snp_ev    <= 1'b1;
        snp_cmd   <= snoop_cmd;
        snp_state <= hit ? hit_state : MESI_I;
      end

      if (req_hs && cpu_hit) begin
        cpu_ev   <= 1'b1;
        cpu_we   <= cpu_req_we;
        cpu_from <= hit_state;
        cpu_to   <= cpu_req_we ? MESI_M : hit_state;
      end else if (req_hs) begin
        pend_q     <= 1'b1;
        pend_we_q  <= cpu_req_we;
        acc_upgr_q <= hit;  // a miss that hits is a store to S
        acc_wb_q   <= !hit && victim_dirty;
        acc_vway_q <= victim_way;
      end

      if (gnt_hs && pend_q) begin
        pend_q        <= 1'b0;
        race_upgr     <= acc_upgr_q && !upgrade;
        race_wb       <= acc_wb_q && !victim_dirty;
        race_wb_state <= tag_rd_state[acc_vway_q];
      end

      if (fill_hs) begin
        cpu_ev   <= 1'b1;
        cpu_we   <= pend_we_q;
        cpu_from <= MESI_I;
        cpu_to   <= tag_wr_state;
        if (is_valid(tag_rd_state[way_q])) begin
          evict_ev    <= 1'b1;
          evict_state <= tag_rd_state[way_q];
        end
      end
      if (upgr_done) begin
        cpu_ev   <= 1'b1;
        cpu_we   <= 1'b1;
        cpu_from <= MESI_S;
        cpu_to   <= MESI_M;
      end
      if (wb_done) begin
        evict_ev    <= 1'b1;
        evict_state <= MESI_M;
      end
    end
  end

  clocking mon_cb @(posedge clk);
    input cpu_ev, cpu_we, cpu_from, cpu_to, snp_ev, snp_cmd, snp_state,
          evict_ev, evict_state, race_upgr, race_wb, race_wb_state;
  endclocking

endinterface
