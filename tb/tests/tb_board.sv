// tb_board: simulation of the Nexys A7 board top (fpga/board_top.sv), MMCM
// primitive included (unisims). The board's outputs are read the way a person
// would: the UART line is decoded (8N1) and the 7-segment display is decoded per
// anode. Checks:
//   - the MMCM locks and the design leaves reset
//   - three report lines arrive, in order P, F, T, in the exact format, every
//     framing bit correct; each value equals the counter snapshot
//   - self-check status: ok for P and F, -- for T
//   - counter sanity: each CPU made N_ITER + 1 loads and N_ITER stores
//   - the demo shows false sharing: private = 2 bus transactions and no
//     invalidations; false and true sharing >= N_ITER transactions and slower
//   - the display shows the selected counter; LEDs show pass and done
//   - every protocol, coherence and SWMR assertion of tb_coh, bound here too
// Plusargs: none. The board parameters are overridden for simulation speed only
// (baud divider, display refresh); the demo itself runs as on the board.

module tb_board;
  import cache_pkg::*;
  import demo_pkg::*;

  localparam realtime     CLK_PERIOD = 10ns;  // board oscillator, 100 MHz
  localparam int unsigned N_ITER     = 100;
  localparam int unsigned BAUD_DIV   = 16;    // board: 694 (115200 baud)
  localparam int unsigned REFRESH_W  = 3;     // board: 14
  localparam int unsigned LINE_CHARS = 4 + N_PERF * 9 + 2;
  localparam int unsigned DIGITS     = 8;
  localparam int unsigned TIMEOUT_US = 5000;

  logic                    clk100 = 1'b0;
  logic                    resetn = 1'b0;
  logic [MODE_W+SEL_W-1:0] sw     = '0;
  logic [7:0]              led, an;
  logic [6:0]              seg;
  logic                    dp, tx;

  always #(CLK_PERIOD / 2) clk100 = ~clk100;

  board_top #(.N_ITER(N_ITER), .BAUD_DIV(BAUD_DIV), .REFRESH_W(REFRESH_W)) dut (
    .CLK100MHZ(clk100), .CPU_RESETN(resetn), .SW(sw),
    .LED(led), .SEG(seg), .DP(dp), .AN(an), .UART_RXD_OUT(tx)
  );

  // The design's 80 MHz clock and reset, for the clocking block and messages.
  wire logic clk = dut.clk;
  wire logic rst = dut.rst_sync;

  clocking cb @(posedge clk);
    input tx, an, seg, dp, led, rst;
  endclocking

  // ---------------------------------------------------------------------------
  // Assertions, as in tb_coh
  // ---------------------------------------------------------------------------
  bind l1_cache line_channel_sva #(.NAME("l1.bus")) u_mem_sva (
    .clk, .rst,
    .req_valid (mem_req_valid),  .req_ready (mem_req_ready),  .req_cmd   (mem_req_cmd),
    .req_addr  (mem_req_addr),   .req_wdata (mem_req_wdata),
    .resp_valid(mem_resp_valid), .resp_ready(mem_resp_ready), .resp_rdata(mem_resp_rdata),
    .resp_shared(mem_resp_shared)
  );

  bind l1_cache cpu_port_sva #(.NAME("l1.cpu")) u_cpu_sva (
    .clk, .rst,
    .req_valid(cpu_req_valid), .req_ready(cpu_req_ready), .req_we(cpu_req_we),
    .req_addr (cpu_req_addr),  .req_wdata(cpu_req_wdata), .req_strb(cpu_req_strb),
    .resp_valid(cpu_resp_valid)
  );

  bind tag_array tag_state_sva #(.NAME("l1.tags"), .SINGLE(0)) u_state_sva (
    .clk, .rst, .wr_en, .wr_index, .wr_way, .wr_state, .wr_tag_en, .wr_tag_index, .wr_tag_way, .wr_tag,
    .old_tag(tags[wr_tag_index][wr_tag_way]), .old_state(states[wr_tag_index][wr_tag_way]),
    .tags, .states, .lru
  );

  bind cache_ctrl lookup_sva #(.NAME("l1.ctrl")) u_lookup_sva (
    .clk, .rst, .cpu_req_valid, .way_hit
  );

  bind cache_ctrl snoop_sva #(.NAME("l1.ctrl")) u_snoop_sva (
    .clk, .rst, .snoop_valid, .snoop_cmd, .bus_gnt,
    .in_txn(mem_req_valid || mem_resp_ready), .gnt_hs, .hit, .hit_state, .req_we_q
  );

  // Memory side of the bus: checks bram_mem's responses too
  bind snoop_bus line_channel_sva #(.NAME("bus.mem")) u_mem_sva (
    .clk, .rst,
    .req_valid (mem_req_valid),  .req_ready (mem_req_ready),  .req_cmd   (mem_req_cmd),
    .req_addr  (mem_req_addr),   .req_wdata (mem_req_wdata),
    .resp_valid(mem_resp_valid), .resp_ready(mem_resp_ready), .resp_rdata(mem_resp_rdata),
    .resp_shared(mem_resp_shared)
  );

  bind snoop_bus bus_sva #(.NAME("bus")) u_bus_sva (
    .clk, .rst, .bus_req, .bus_gnt, .c_req_valid, .c_resp_valid, .c_resp_ready,
    .snoop_valid, .snoop_resp_valid, .mem_req_valid, .mem_req_cmd
  );

  bind coherent_top swmr_sva #(.NAME("coh")) u_swmr_sva (
    .clk, .rst,
    .tags0(g_cache[0].u_l1.u_tags.tags), .states0(g_cache[0].u_l1.u_tags.states),
    .tags1(g_cache[1].u_l1.u_tags.tags), .states1(g_cache[1].u_l1.u_tags.states)
  );

  // ---------------------------------------------------------------------------
  // Checking helpers
  // ---------------------------------------------------------------------------
  int unsigned errors;
  string       lines[$];

  // cat: which check failed (UART, COUNT, DEMO, DISPLAY, LED), read by mutate.sh
  function automatic void err(string cat, string msg);
    errors++;
    $error("[%s] %s", cat, msg);
  endfunction

  function automatic perf_t snap(int unsigned m, int unsigned i);
    return dut.u_demo.snap[m][i];
  endfunction

  function automatic int unsigned bus_txns(int unsigned m);
    int unsigned n = 0;
    for (int unsigned c = 0; c < N_CACHES; c++)
      n += snap(m, perf_cache_idx(c, PERF_FILL)) + snap(m, perf_cache_idx(c, PERF_UPGR))
         + snap(m, perf_cache_idx(c, PERF_WB));
    return n;
  endfunction

  function automatic int unsigned invals(int unsigned m);
    int unsigned n = 0;
    for (int unsigned c = 0; c < N_CACHES; c++) n += snap(m, perf_cache_idx(c, PERF_INVAL));
    return n;
  endfunction

  // Segment pattern (active high, g..a) back to a hex digit; -1 if not a digit.
  function automatic int seg_to_hex(logic [6:0] s);
    logic [6:0] pat [16] = '{7'h3F, 7'h06, 7'h5B, 7'h4F, 7'h66, 7'h6D, 7'h7D, 7'h07,
                             7'h7F, 7'h6F, 7'h77, 7'h7C, 7'h39, 7'h5E, 7'h79, 7'h71};
    for (int d = 0; d < 16; d++) if (pat[d] == s) return d;
    return -1;
  endfunction

  // ---------------------------------------------------------------------------
  // UART receiver: 8N1, sampled in the middle of each bit
  // ---------------------------------------------------------------------------
  initial begin : uart_rx
    static string cur = "";
    static logic [7:0] ch;
    forever begin
      @(cb);
      if (cb.rst || cb.tx !== 1'b0) continue;
      repeat (BAUD_DIV / 2) @(cb);                 // middle of the start bit
      if (cb.tx !== 1'b0) begin err("UART", "UART: start bit glitch"); continue; end
      for (int b = 0; b < 8; b++) begin
        repeat (BAUD_DIV) @(cb);
        ch[b] = cb.tx;
      end
      repeat (BAUD_DIV) @(cb);
      if (cb.tx !== 1'b1) err("UART", $sformatf("UART: framing error after 0x%02h", ch));
      cur = {cur, string'(ch)};
      if (ch == CH_LF) begin
        lines.push_back(cur);
        cur = "";
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Report line checks
  // ---------------------------------------------------------------------------
  task automatic check_line(int unsigned m, string line);
    mode_e mode = mode_e'(m);
    string st   = (mode == M_TRUE) ? "--" : "ok";
    if (line.len() != LINE_CHARS) begin
      err("UART", $sformatf("UART line %0d: %0d characters, expected %0d: \"%s\"", m, line.len(), LINE_CHARS, line));
      return;
    end
    if (line[0] != mode_char(mode) || line[1] != " " || line.substr(2, 3) != st)
      err("UART", $sformatf("UART line %0d: header \"%s\", expected \"%s %s\"", m, line.substr(0, 3),
                    string'(mode_char(mode)), st));
    for (int unsigned i = 0; i < N_PERF; i++) begin
      int unsigned p   = 4 + 9 * i;
      string       hex = line.substr(p + 1, p + 8);
      if (line[p] != " ") err("UART", $sformatf("UART line %0d: no space before counter %0d", m, i));
      if (perf_t'(hex.atohex()) !== snap(m, i))
        err("UART", $sformatf("UART line %0d counter %0d: \"%s\", snapshot %08h", m, i, hex, snap(m, i)));
    end
    if (line.substr(LINE_CHARS - 2, LINE_CHARS - 1) != {string'(CH_CR), string'(CH_LF)})
      err("UART", $sformatf("UART line %0d: does not end in CR LF", m));
  endtask

  task automatic check_counts(int unsigned m);
    for (int unsigned c = 0; c < N_CACHES; c++) begin
      if (snap(m, perf_cache_idx(c, PERF_LOAD)) != N_ITER + 1)
        err("COUNT", $sformatf("mode %0d: cache %0d made %0d loads, expected %0d", m, c,
                      snap(m, perf_cache_idx(c, PERF_LOAD)), N_ITER + 1));
      if (snap(m, perf_cache_idx(c, PERF_STORE)) != N_ITER)
        err("COUNT", $sformatf("mode %0d: cache %0d made %0d stores, expected %0d", m, c,
                      snap(m, perf_cache_idx(c, PERF_STORE)), N_ITER));
    end
  endtask

  // ---------------------------------------------------------------------------
  // 7-segment check: select a counter, wait for the synchronizers and one full
  // refresh, then read every digit while its anode is low.
  // ---------------------------------------------------------------------------
  task automatic check_display(int unsigned m, int unsigned i);
    localparam int unsigned REFRESH = DIGITS << REFRESH_W;
    int          dig [DIGITS];
    perf_t       got, exp;
    sw = {SEL_W'(i), MODE_W'(m)};
    repeat (REFRESH + 8) @(cb);
    foreach (dig[d]) dig[d] = -1;
    repeat (REFRESH) begin
      @(cb);
      if (cb.dp !== 1'b1) err("DISPLAY", "display: decimal point lit");
      if ($countones(~cb.an) != 1) begin err("DISPLAY", $sformatf("display: anodes %08b", cb.an)); continue; end
      for (int d = 0; d < DIGITS; d++) if (!cb.an[d]) dig[d] = seg_to_hex(~cb.seg);
    end
    got = '0;
    for (int d = 0; d < DIGITS; d++) begin
      if (dig[d] < 0) err("DISPLAY", $sformatf("display: digit %0d unreadable", d));
      got[d * 4 +: 4] = 4'(dig[d]);
    end
    exp = (m < N_MODES && i < N_PERF) ? snap(m, i) : '0;
    if (got !== exp) err("DISPLAY", $sformatf("display mode %0d counter %0d: %08h, expected %08h", m, i, got, exp));
    else $display("DISPLAY mode %0d counter %2d: %08h", m, i, got);
  endtask

  // ---------------------------------------------------------------------------
  // Main
  // ---------------------------------------------------------------------------
  initial begin : main
    #(10 * CLK_PERIOD) resetn = 1'b1;               // release the CPU_RESET button
    wait (dut.locked === 1'b1);
    $display("MMCM locked at %0t", $time);
    @(cb iff !cb.rst);
    $display("RESET: released at %0t", $time);

    while (!cb.led[6] || lines.size() < N_MODES) @(cb);
    $display("All modes done at %0t, %0d UART lines", $time, lines.size());

    for (int unsigned m = 0; m < N_MODES; m++) begin
      $write("UART: %s", lines[m]);
      check_line(m, lines[m]);
      check_counts(m);
    end

    // The demo result
    $display("BOARD DEMO: %0d load + store pairs per CPU, both CPUs at once", N_ITER);
    $display("  mode     cycles  bus txns  inval  mem rd  mem wr");
    for (int unsigned m = 0; m < N_MODES; m++)
      $display("  %s  %7d  %8d  %5d  %6d  %6d", string'(mode_char(mode_e'(m))),
               snap(m, perf_sys_idx(PERF_CYCLES)), bus_txns(m), invals(m),
               snap(m, perf_sys_idx(PERF_MEM_RD)), snap(m, perf_sys_idx(PERF_MEM_WR)));
    if (bus_txns(M_PRIVATE) != N_CACHES || invals(M_PRIVATE) != 0)
      err("DEMO", $sformatf("private: %0d bus transactions, %0d invalidations; expected %0d and 0",
                    bus_txns(M_PRIVATE), invals(M_PRIVATE), N_CACHES));
    for (int unsigned m = M_FALSE; m <= M_TRUE; m++) begin
      if (bus_txns(m) < N_ITER)
        err("DEMO", $sformatf("mode %0d: only %0d bus transactions", m, bus_txns(m)));
      if (snap(m, perf_sys_idx(PERF_CYCLES)) <= snap(M_PRIVATE, perf_sys_idx(PERF_CYCLES)))
        err("DEMO", $sformatf("mode %0d: not slower than private", m));
    end

    // Display: one counter per mode, and an unused selection (shows 0)
    check_display(M_PRIVATE, perf_sys_idx(PERF_CYCLES));
    check_display(M_FALSE,   perf_cache_idx(0, PERF_INVAL));
    check_display(M_TRUE,    perf_cache_idx(1, PERF_FILL));
    check_display(N_MODES,   0);

    if (cb.led !== 8'b1100_0111) err("LED", $sformatf("LEDs %08b, expected 11000111", cb.led));

    if (errors == 0) $display("TEST PASSED: tb_board");
    else             $display("TEST FAILED: tb_board, %0d errors", errors);
    $finish;
  end

  initial begin : watchdog
    #(TIMEOUT_US * 1us);
    $fatal(1, "tb_board: timeout after %0d us (%0d UART lines)", TIMEOUT_US, lines.size());
  end

endmodule
