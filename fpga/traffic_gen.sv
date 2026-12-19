// traffic_gen: a synthesizable CPU for the board demo. On start it runs
//   N_ITER times: load its word, store the value + 1 (a counter update)
// then loads the word once more and checks it.
//
// Self-check: in M_PRIVATE and M_FALSE this CPU is the only writer of its word, so
// after N_ITER updates on a zeroed memory the word must read N_ITER. In M_TRUE the
// other CPU updates the same word, and load + store is not atomic: lost updates
// are legal, so the value is not checked (ok stays 1).
//
// CPU port rules (docs/architecture.md): valid and the payload come from state
// flops only, so they never depend on ready and hold stable until accepted. The
// response has no ready; the next request goes out the cycle after it.

module traffic_gen
  import cache_pkg::*;
  import demo_pkg::*;
#(
  parameter int unsigned ID     = 0,    // CPU id: picks the word or line
  parameter int unsigned N_ITER = 100   // load/store pairs per run
) (
  input  logic  clk,
  input  logic  rst,
  input  logic  start,       // pulse: run once in `mode`
  input  mode_e mode,        // held stable for the whole run

  output logic  req_valid,
  input  logic  req_ready,
  output logic  req_we,
  output addr_t req_addr,
  output word_t req_wdata,
  output strb_t req_strb,
  input  logic  resp_valid,
  input  word_t resp_rdata,

  output logic  done,        // run finished (stays high until the next start)
  output logic  ok           // self-check result, valid with done
);

  typedef enum logic [2:0] {
    G_IDLE, G_LOAD, G_LOAD_WAIT, G_STORE, G_STORE_WAIT, G_CHECK, G_CHECK_WAIT, G_DONE
  } gen_state_e;

  localparam int unsigned ITER_W = $clog2(N_ITER + 1);

  gen_state_e         state_q;
  logic [ITER_W-1:0]  iter_q;
  word_t              data_q;
  logic               ok_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q <= G_IDLE;
      iter_q  <= '0;
      data_q  <= '0;
      ok_q    <= 1'b0;
    end else begin
      unique case (state_q)
        G_IDLE, G_DONE: if (start) begin
          state_q <= G_LOAD;
          iter_q  <= '0;
          ok_q    <= 1'b0;
        end
        G_LOAD:       if (req_ready) state_q <= G_LOAD_WAIT;
        G_LOAD_WAIT:  if (resp_valid) begin
          data_q  <= resp_rdata;
          state_q <= G_STORE;
        end
        G_STORE:      if (req_ready) state_q <= G_STORE_WAIT;
        G_STORE_WAIT: if (resp_valid) begin
          iter_q  <= iter_q + 1'b1;
          state_q <= (iter_q == ITER_W'(N_ITER - 1)) ? G_CHECK : G_LOAD;
        end
        G_CHECK:      if (req_ready) state_q <= G_CHECK_WAIT;
        G_CHECK_WAIT: if (resp_valid) begin
          ok_q    <= (mode == M_TRUE) || (resp_rdata == word_t'(N_ITER));
          state_q <= G_DONE;
        end
        default:      state_q <= G_IDLE;
      endcase
    end
  end

  assign req_valid = (state_q == G_LOAD) || (state_q == G_STORE) || (state_q == G_CHECK);
  assign req_we    = (state_q == G_STORE);
  assign req_addr  = demo_addr(mode, ID);
  assign req_wdata = data_q + 1'b1;
  assign req_strb  = '1;
  assign done      = (state_q == G_DONE);
  assign ok        = ok_q;

endmodule
