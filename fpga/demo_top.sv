// demo_top: the board demo without board specifics (no pins, no primitives).
// After reset it runs the three sharing modes in order, each from a cold start:
//
//   CLEAR      system reset (caches, counters, generators) + memory zeroed
//   CLEAR_WAIT wait for the memory sweep
//   RELEASE    system reset drops (it is registered: one cycle late)
//   START      start pulse to both traffic generators; the counters run
//   RUN        wait until both are done, then snapshot all counters
//   PRINT      UART line for this mode, then the next mode or FINISH
//
// Afterwards sel_mode / sel_idx pick the counter shown on the 7-segment display.
// LEDs: [2:0] mode m passed, [5:3] mode m failed, [6] all modes done.

module demo_top
  import cache_pkg::*;
  import demo_pkg::*;
#(
  parameter int unsigned N_ITER      = 100,  // load/store pairs per CPU per mode
  parameter int unsigned MEM_LINES   = 64,
  parameter int unsigned MEM_LATENCY = 8,
  parameter int unsigned BAUD_DIV    = 694,  // 80 MHz / 115200
  parameter int unsigned REFRESH_W   = 14
) (
  input  logic              clk,
  input  logic              rst,
  input  logic [MODE_W-1:0] sel_mode,
  input  logic [SEL_W-1:0]  sel_idx,
  output logic [6:0]        led,
  output logic [6:0]        seg_n,
  output logic              dp_n,
  output logic [7:0]        an_n,
  output logic              uart_tx
);

  typedef enum logic [2:0] {
    Q_CLEAR, Q_CLEAR_WAIT, Q_RELEASE, Q_START, Q_RUN, Q_PRINT, Q_PRINT_WAIT, Q_FINISH
  } seq_state_e;

  seq_state_e          state_q;
  mode_e               mode_q;
  logic                sys_rst_q;
  logic [N_MODES-1:0]  done_q, ok_q;
  perf_t               snap [N_MODES][N_PERF];

  // ---------------------------------------------------------------------------
  // System under test: two traffic generators, coherent_top, memory
  // ---------------------------------------------------------------------------
  logic [N_CACHES-1:0] req_valid, req_ready, req_we, resp_valid, gen_done, gen_ok;
  addr_t               req_addr   [N_CACHES];
  word_t               req_wdata  [N_CACHES];
  strb_t               req_strb   [N_CACHES];
  word_t               resp_rdata [N_CACHES];
  logic                gen_start;

  logic                mem_req_valid, mem_req_ready, mem_resp_valid, mem_resp_ready, mem_resp_shared;
  bus_cmd_e            mem_req_cmd;
  line_addr_t          mem_req_addr;
  line_t               mem_req_wdata, mem_resp_rdata;
  logic                mem_clear, mem_busy;
  perf_t               perf_cnt [N_PERF];

  for (genvar c = 0; c < N_CACHES; c++) begin : g_gen
    traffic_gen #(.ID(c), .N_ITER(N_ITER)) u_gen (
      .clk, .rst(sys_rst_q), .start(gen_start), .mode(mode_q),
      .req_valid(req_valid[c]), .req_ready(req_ready[c]), .req_we(req_we[c]),
      .req_addr(req_addr[c]), .req_wdata(req_wdata[c]), .req_strb(req_strb[c]),
      .resp_valid(resp_valid[c]), .resp_rdata(resp_rdata[c]),
      .done(gen_done[c]), .ok(gen_ok[c])
    );
  end

  // DONT_TOUCH keeps the hierarchy boundary. The generators use 4 constant
  // addresses; without it, synthesis propagates them into the caches and deletes
  // the tag storage of every other set (103 flops per cache instead of ~3,100),
  // so the bitstream would carry, and time, a trimmed cache instead of the
  // verified design.
  (* DONT_TOUCH = "TRUE" *)
  coherent_top u_coh (
    .clk, .rst(sys_rst_q),
    .cpu_req_valid(req_valid), .cpu_req_ready(req_ready), .cpu_req_we(req_we),
    .cpu_req_addr(req_addr), .cpu_req_wdata(req_wdata), .cpu_req_strb(req_strb),
    .cpu_resp_valid(resp_valid), .cpu_resp_rdata(resp_rdata),
    .mem_req_valid, .mem_req_ready, .mem_req_cmd, .mem_req_addr, .mem_req_wdata,
    .mem_resp_valid, .mem_resp_ready, .mem_resp_rdata, .mem_resp_shared,
    .perf_clear(1'b0), .perf_cnt
  );

  bram_mem #(.LINES(MEM_LINES), .LATENCY(MEM_LATENCY)) u_mem (
    .clk, .rst, .clear(mem_clear), .busy(mem_busy),
    .req_valid(mem_req_valid), .req_ready(mem_req_ready), .req_cmd(mem_req_cmd),
    .req_addr(mem_req_addr), .req_wdata(mem_req_wdata),
    .resp_valid(mem_resp_valid), .resp_ready(mem_resp_ready),
    .resp_rdata(mem_resp_rdata), .resp_shared(mem_resp_shared)
  );

  // ---------------------------------------------------------------------------
  // Sequencer
  // ---------------------------------------------------------------------------
  logic rep_start, rep_busy;

  assign mem_clear = (state_q == Q_CLEAR);
  assign gen_start = (state_q == Q_START);
  assign rep_start = (state_q == Q_PRINT);

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q   <= Q_CLEAR;
      mode_q    <= M_PRIVATE;
      sys_rst_q <= 1'b1;
      done_q    <= '0;
      ok_q      <= '0;
    end else begin
      sys_rst_q <= (state_q == Q_CLEAR) || (state_q == Q_CLEAR_WAIT);
      unique case (state_q)
        Q_CLEAR:      state_q <= Q_CLEAR_WAIT;
        Q_CLEAR_WAIT: if (!mem_busy) state_q <= Q_RELEASE;
        Q_RELEASE:    state_q <= Q_START;
        Q_START:      state_q <= Q_RUN;
        Q_RUN:        if (&gen_done) begin
          done_q[mode_q] <= 1'b1;
          ok_q[mode_q]   <= &gen_ok;
          state_q        <= Q_PRINT;
        end
        Q_PRINT:      state_q <= Q_PRINT_WAIT;
        Q_PRINT_WAIT: if (!rep_busy) begin
          if (mode_q == M_TRUE) state_q <= Q_FINISH;
          else begin
            mode_q  <= mode_e'(mode_q + 1'b1);
            state_q <= Q_CLEAR;
          end
        end
        Q_FINISH:     state_q <= Q_FINISH;
        default:      state_q <= Q_CLEAR;
      endcase
    end
  end

  // Counter snapshot, the cycle both generators are done (no reset needed: done_q
  // marks which entries are valid).
  always_ff @(posedge clk) begin
    if (state_q == Q_RUN && &gen_done) snap[mode_q] <= perf_cnt;
  end

  // ---------------------------------------------------------------------------
  // Outputs: UART report, 7-segment display, LEDs
  // ---------------------------------------------------------------------------
  uart_report #(.CLK_DIV(BAUD_DIV)) u_report (
    .clk, .rst, .start(rep_start), .mode(mode_q), .ok(ok_q[mode_q]),
    .vals(snap[mode_q]), .busy(rep_busy), .tx(uart_tx)
  );

  logic  disp_valid;
  perf_t disp_value;

  assign disp_valid = (int'(sel_mode) < N_MODES) && (int'(sel_idx) < N_PERF) && done_q[sel_mode];
  assign disp_value = disp_valid ? snap[sel_mode][sel_idx] : '0;

  seg7_display #(.REFRESH_W(REFRESH_W)) u_seg (
    .clk, .rst, .value(disp_value), .seg_n, .dp_n, .an_n
  );

  assign led[2:0] = done_q & ok_q;
  assign led[5:3] = done_q & ~ok_q;
  assign led[6]   = (state_q == Q_FINISH);

endmodule
