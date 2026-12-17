// tb_l1: test of one l1_cache against the reference model (model_pkg).
//
// Directed phase:
//   Set of A, two lines A and CONFLICT. Direct-mapped this is a conflict test:
//   loads (cold miss, hits, conflict miss, re-miss, back-to-back hits), a store
//   hit on E with a back-to-back load, dirty and clean evictions, a store miss
//   merging a partial strobe into the fill, reloads of every written word.
//   At 2 ways both lines fit, so after the two cold misses everything hits.
//   Set of X, three lines T0, T1, T2 (LRU sequence): the victim must be the least
//   recently used line, where store hits count as uses; dirty victims of a load
//   and of a store miss.
//   The hit, WriteBack and way patterns are checked against fixed lists per WAYS,
//   which validates the reference model itself.
// Random phase: STORE_PCT% stores with random non-zero strobes, addresses from
// five modes (hot lines, same-index conflict, LRU sets of 3 lines, sequential,
// uniform), about half issued back-to-back.
//
// Checks per request:
//   - a load returns the architectural value (every earlier store applied)
//   - a hit responds exactly 1 cycle after acceptance
//   - memory traffic is exactly the predicted list: a WriteBack of the victim
//     (address and data) if it was dirty, then BusRd/BusRdX of the line; nothing
//     on a hit. A missing or an extra request both fail.
//   - white-box: the way the controller used (hit way, or victim/fill way) is the
//     model's way. Read with $sampled, i.e. its value before the response edge.
// Protocol and line-state assertions are bound into l1_cache and tag_array.
// Plusargs: +N_REQ= +STORE_PCT= +MIN_LAT= +MAX_LAT= +REQ_READY_PCT=

module tb_l1;
  import cache_pkg::*;
  import mem_pkg::*;
  import model_pkg::*;

  localparam realtime     CLK_PERIOD = 10ns;
  localparam int unsigned TIMEOUT    = 1000;  // cycles waiting on one handshake = hang
  localparam int unsigned N_HOT      = 4;
  localparam int unsigned N_LRU_SETS = 2;     // LRU address mode: sets ...
  localparam int unsigned N_LRU_TAGS = 3;     // ... each cycling over WAYS+1 lines

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #(CLK_PERIOD / 2) clk = ~clk;

  cpu_if  cif (.clk, .rst);
  line_if lif (.clk, .rst);

  l1_cache dut (
    .clk, .rst,
    .cpu_req_valid  (cif.req_valid),  .cpu_req_ready  (cif.req_ready),
    .cpu_req_we     (cif.req_we),     .cpu_req_addr   (cif.req_addr),
    .cpu_req_wdata  (cif.req_wdata),  .cpu_req_strb   (cif.req_strb),
    .cpu_resp_valid (cif.resp_valid), .cpu_resp_rdata (cif.resp_rdata),
    .mem_req_valid  (lif.req_valid),  .mem_req_ready  (lif.req_ready),
    .mem_req_cmd    (lif.req_cmd),    .mem_req_addr   (lif.req_addr),
    .mem_req_wdata  (lif.req_wdata),
    .mem_resp_valid (lif.resp_valid), .mem_resp_ready (lif.resp_ready),
    .mem_resp_rdata (lif.resp_rdata), .mem_resp_shared(lif.resp_shared)
  );

  bind l1_cache line_channel_sva #(.NAME("l1.mem")) u_mem_sva (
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

  bind tag_array tag_state_sva #(.NAME("l1.tags")) u_state_sva (
    .clk, .rst, .wr_en, .wr_index, .wr_way, .wr_tag, .wr_state,
    .old_tag(tags[wr_index][wr_way]), .old_state(states[wr_index][wr_way]),
    .tags, .states, .lru
  );

  bind cache_ctrl lookup_sva #(.NAME("l1.ctrl")) u_lookup_sva (
    .clk, .rst, .cpu_req_valid, .way_hit
  );

  mem_model   mem;
  cache_model model;

  typedef struct {
    addr_t           addr;
    logic            we;
    longint unsigned cycle;
    access_t         pred;
  } pending_t;

  typedef struct {
    bus_cmd_e   cmd;
    line_addr_t addr;
    line_t      wdata;
  } mem_req_t;

  pending_t        pending[$];   // accepted, not yet answered (at most one)
  mem_req_t        seen[$];      // memory requests since the last CPU response
  logic            hit_log[$];   // predicted hit per access, in order
  logic            wb_log[$];    // predicted WriteBack per access, in order
  way_t            way_log[$];   // predicted way per access, in order
  longint unsigned cycle;
  int unsigned     n_req     = 3000;
  int unsigned     store_pct = 40;
  int unsigned     errors;
  int unsigned     dirty_after_directed;  // dirty lines the directed phase leaves behind

  // Whole run
  int unsigned n_issued, n_resp, tot_fill, tot_wb;
  // Current phase (cleared after the directed phase)
  int unsigned n_ld_hit, n_ld_miss, n_st_hit, n_st_miss;
  int unsigned n_cold, n_clean_evict, n_wb_ld, n_wb_st, n_b2b, n_wb_stall;

  // Every non-zero strobe pattern, grouped by kind. Zero is illegal (a_strb_nonzero).
  covergroup strb_cg with function sample(strb_t s);
    coverpoint s {
      bins full           = {4'b1111};
      bins one_byte[]     = {4'b0001, 4'b0010, 4'b0100, 4'b1000};
      bins two_contig[]   = {4'b0011, 4'b0110, 4'b1100};
      bins three_contig[] = {4'b0111, 4'b1110};
      bins non_contig[]   = {4'b0101, 4'b1010, 4'b1001, 4'b1011, 4'b1101};
      illegal_bins zero   = {4'b0000};
    }
  endgroup
  strb_cg strb_cov = new();

  // Victim way x clean/dirty x the access that evicted it. Sampled at every
  // miss that replaces a valid line.
  covergroup victim_cg with function sample(way_t way, logic dirty, logic we);
    cp_way:   coverpoint way   { bins w[] = {[0:WAYS-1]}; }
    cp_dirty: coverpoint dirty { bins clean = {0}; bins dirty = {1}; }
    cp_we:    coverpoint we    { bins load = {0};  bins store = {1}; }
    x_victim: cross cp_way, cp_dirty, cp_we;
  endgroup
  victim_cg victim_cov = new();

  // Hit way x the set's LRU bit before the hit: hits on the LRU way and on the
  // MRU way, in each way.
  covergroup lru_hit_cg with function sample(way_t way, way_t lru);
    cp_way: coverpoint way { bins w[] = {[0:WAYS-1]}; }
    cp_lru: coverpoint lru { bins l[] = {[0:WAYS-1]}; }
    x_hit:  cross cp_way, cp_lru;
  endgroup
  lru_hit_cg lru_hit_cov = new();

  // ---------------------------------------------------------------------------
  // Monitors. Memory requests and CPU responses are watched by separate
  // processes; this is race-free because a miss's memory handshakes are always at
  // least 2 edges before its CPU response, so they never share an edge.
  // ---------------------------------------------------------------------------
  initial begin : mem_monitor
    forever begin
      @(lif.mon_cb);
      if (lif.mon_cb.rst) continue;
      if (lif.mon_cb.req_valid && lif.mon_cb.req_ready)
        seen.push_back('{lif.mon_cb.req_cmd, lif.mon_cb.req_addr, lif.mon_cb.req_wdata});
      if (lif.mon_cb.req_valid && !lif.mon_cb.req_ready && lif.mon_cb.req_cmd == BUS_WB)
        n_wb_stall++;
    end
  end

  initial begin : cpu_monitor
    forever begin
      @(cif.mon_cb);
      cycle++;
      if (cif.mon_cb.rst) continue;

      // A response belongs to an earlier request, so handle it before an accept.
      if (cif.mon_cb.resp_valid) check_response(cif.mon_cb.resp_rdata);

      if (cif.mon_cb.req_valid && cif.mon_cb.req_ready) begin
        pending_t p;
        if (cif.mon_cb.resp_valid) n_b2b++;
        p.addr  = cif.mon_cb.req_addr;
        p.we    = cif.mon_cb.req_we;
        p.cycle = cycle;
        p.pred  = model.access(p.addr, p.we);
        if (p.pred.hit)   lru_hit_cov.sample(p.pred.way, p.pred.lru);
        if (p.pred.evict) victim_cov.sample(p.pred.way, p.pred.wb, p.we);
        if (p.we) begin
          model.store(p.addr, cif.mon_cb.req_wdata, cif.mon_cb.req_strb);
          strb_cov.sample(cif.mon_cb.req_strb);
        end
        hit_log.push_back(p.pred.hit);
        wb_log.push_back(p.pred.wb);
        way_log.push_back(p.pred.way);
        pending.push_back(p);
      end
    end
  end

  function automatic void fail(string msg);
    errors++;
    $error("%s", msg);
  endfunction

  function automatic string fmt_reqs(mem_req_t q[$]);
    string s = "";
    foreach (q[i]) s = {s, (i != 0) ? ", " : "", $sformatf("%s 0x%0h", q[i].cmd.name(), q[i].addr)};
    return (q.size() == 0) ? "none" : s;
  endfunction

  function automatic void check_response(word_t rdata);
    pending_t p;
    word_t    exp;
    mem_req_t exp_reqs[$];
    string    what;

    if (pending.size() == 0) begin
      fail("CPU response with no accepted request");
      return;
    end
    p    = pending.pop_front();
    what = $sformatf("%s 0x%08h", p.we ? "Store" : "Load", p.addr);
    n_resp++;

    if (!p.we) begin
      exp = model.load_value(p.addr);
      if (rdata !== exp)
        fail($sformatf("%s: got 0x%08h, expected 0x%08h", what, rdata, exp));
    end

    if (p.pred.hit && cycle - p.cycle != 1)
      fail($sformatf("%s: hit answered after %0d cycles, expected 1", what, cycle - p.cycle));

    // White-box way check: way_q holds the request's way until the next accept,
    // which can be this same edge, so read its value from before the edge.
    // Stage 4: the monitor reads this through a probe interface instead.
    if ($sampled(dut.u_ctrl.way_q) !== p.pred.way)
      fail($sformatf("%s: %s way %0d, expected way %0d (LRU was %0d)", what,
                     p.pred.hit ? "hit in" : "filled", $sampled(dut.u_ctrl.way_q),
                     p.pred.way, p.pred.lru));

    // Traffic: exactly the predicted requests, in order.
    if (p.pred.wb)   exp_reqs.push_back('{BUS_WB, p.pred.evict_addr, p.pred.wb_data});
    if (p.pred.fill) exp_reqs.push_back('{p.pred.fill_cmd, p.pred.fill_addr, '0});
    if (seen.size() != exp_reqs.size()) begin
      fail($sformatf("%s: expected memory requests [%s], saw [%s]",
                     what, fmt_reqs(exp_reqs), fmt_reqs(seen)));
    end else begin
      foreach (exp_reqs[i]) begin
        if (seen[i].cmd != exp_reqs[i].cmd || seen[i].addr != exp_reqs[i].addr)
          fail($sformatf("%s: expected memory requests [%s], saw [%s]",
                         what, fmt_reqs(exp_reqs), fmt_reqs(seen)));
        else if (seen[i].cmd == BUS_WB && seen[i].wdata !== exp_reqs[i].wdata)
          fail($sformatf("%s: WriteBack of line 0x%0h has data 0x%064h, expected 0x%064h",
                         what, seen[i].addr, seen[i].wdata, exp_reqs[i].wdata));
      end
    end
    seen.delete();

    if (p.pred.hit) begin
      if (p.we) n_st_hit++; else n_ld_hit++;
    end else begin
      if (p.we) n_st_miss++; else n_ld_miss++;
      tot_fill++;
      if      (!p.pred.evict) n_cold++;
      else if (!p.pred.wb)    n_clean_evict++;
      else if (p.we)          n_wb_st++;
      else                    n_wb_ld++;
      if (p.pred.wb) tot_wb++;
    end
  endfunction

  // ---------------------------------------------------------------------------
  // Driver
  // ---------------------------------------------------------------------------
  // Present one request and hold it until accepted. If wait_resp is 0, return at
  // acceptance so the next request can follow back-to-back.
  task automatic issue(addr_t a, bit we, word_t wdata, strb_t strb, bit wait_resp);
    int unsigned waited = 0;

    n_issued++;
    cif.drv_cb.req_valid <= 1'b1;
    cif.drv_cb.req_we    <= we;
    cif.drv_cb.req_addr  <= a;
    cif.drv_cb.req_wdata <= we ? wdata : '0;
    cif.drv_cb.req_strb  <= we ? strb  : '0;
    do begin
      @(cif.drv_cb);
      if (++waited > TIMEOUT) $fatal(1, "Request 0x%08h not accepted within %0d cycles", a, TIMEOUT);
    end while (!cif.drv_cb.req_ready);
    cif.drv_cb.req_valid <= 1'b0;

    if (wait_resp) begin
      waited = 0;
      do begin
        @(cif.drv_cb);
        if (++waited > TIMEOUT) $fatal(1, "Request 0x%08h not answered within %0d cycles", a, TIMEOUT);
      end while (!cif.drv_cb.resp_valid);
      repeat ($urandom_range(2)) @(cif.drv_cb);
    end
  endtask

  task automatic load(addr_t a, bit wait_resp = 1);
    issue(a, 1'b0, '0, '0, wait_resp);
  endtask

  task automatic store(addr_t a, word_t d, strb_t s, bit wait_resp = 1);
    issue(a, 1'b1, d, s, wait_resp);
  endtask

  task automatic drain();
    int unsigned waited = 0;
    while (pending.size() != 0) begin
      @(cif.drv_cb);
      if (++waited > TIMEOUT) $fatal(1, "Outstanding request never answered");
    end
  endtask

  function automatic addr_t aligned(addr_t a);
    return {a[ADDR_W-1:BYTE_OFF_W], {BYTE_OFF_W{1'b0}}};
  endfunction

  addr_t hot[N_HOT];
  index_t lru_set[N_LRU_SETS];
  tag_t   lru_tag[N_LRU_TAGS];

  // Next random address. Modes: hot lines (hits), same index as the previous
  // address with a new tag (conflict misses), LRU sets (3 lines competing for
  // one set: hits and misses both depend on the LRU choice), sequential, uniform.
  function automatic addr_t next_addr(addr_t prev);
    int unsigned mode = $urandom_range(99);
    tag_t        t;

    if (mode < 20) begin
      return aligned({lru_tag[$urandom_range(N_LRU_TAGS - 1)],
                      lru_set[$urandom_range(N_LRU_SETS - 1)], OFFSET_W'($urandom())});
    end else if (mode < 45) begin
      return aligned(hot[$urandom_range(N_HOT - 1)] | addr_t'($urandom_range(LINE_BYTES - 1)));
    end else if (mode < 60) begin
      // Half the time flip exactly one tag bit: a tag compare that ignores any
      // single bit only fails when two tags differ in just that bit. Otherwise a
      // nonzero offset guarantees a different tag without a retry loop
      // (and avoids an xsim bug with single-statement do-while, docs/bugs.md #2).
      if ($urandom_range(1)) t = get_tag(prev) ^ (tag_t'(1) << $urandom_range(TAG_W - 1));
      else                   t = get_tag(prev) + tag_t'($urandom_range((1 << TAG_W) - 1, 1));
      return aligned({t, get_index(prev), OFFSET_W'($urandom())});
    end else if (mode < 80) begin
      return prev + WORD_BYTES;
    end else begin
      return aligned($urandom());
    end
  endfunction

  task automatic require(bit cond, string what);
    if (!cond) fail($sformatf("Not reached: %s", what));
  endtask

  function automatic void clear_phase_stats();
    n_ld_hit = 0; n_ld_miss = 0; n_st_hit = 0; n_st_miss = 0;
    n_cold = 0; n_clean_evict = 0; n_wb_ld = 0; n_wb_st = 0; n_b2b = 0; n_wb_stall = 0;
  endfunction

  function automatic void print_stats(string phase);
    $display("STATS %s: loads=%0d (hit %0d) stores=%0d (hit %0d) cold=%0d clean_evict=%0d dirty_evict=%0d (load %0d, store %0d) back_to_back=%0d wb_stall_cycles=%0d",
             phase, n_ld_hit + n_ld_miss, n_ld_hit, n_st_hit + n_st_miss, n_st_hit,
             n_cold, n_clean_evict, n_wb_ld + n_wb_st, n_wb_ld, n_wb_st, n_b2b, n_wb_stall);
  endfunction

  // ---------------------------------------------------------------------------
  // Test
  // ---------------------------------------------------------------------------
  localparam addr_t A        = 32'h0000_1040;            // set 2
  localparam addr_t CONFLICT = A + SETS * LINE_BYTES;    // same set, next tag
  localparam addr_t T0       = 32'h0000_00A0;            // set 5, unused above
  localparam addr_t T1       = T0 + 1 * SETS * LINE_BYTES;
  localparam addr_t T2       = T0 + 2 * SETS * LINE_BYTES;

  // Expected per directed access, one list per WAYS.
  //                       A/CONFLICT loads          A/CONFLICT stores                   LRU sequence (T0, T1, T2)
  logic exp_hits_w1[] = '{0, 1, 1, 0, 0, 1, 1, 1,   1, 1, 0, 0, 1, 1, 0, 0, 1,   0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1, 0};
  logic exp_wbs_w1[]  = '{0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 1, 0, 0, 0, 1, 1, 0,   0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1};
  logic exp_hits_w2[] = '{0, 1, 1, 0, 1, 1, 1, 1,   1, 1, 1, 1, 1, 1, 1, 1, 1,   0, 0, 1, 0, 1, 0, 1, 1, 1, 0, 0, 1, 0};
  logic exp_wbs_w2[]  = '{0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0};
  int   exp_ways_w2[] = '{0, 0, 0, 1, 0, 0, 0, 0,   0, 0, 1, 0, 0, 0, 1, 0, 0,   0, 1, 0, 1, 0, 1, 1, 0, 0, 1, 0, 0, 1};

  initial begin
    addr_t a;
    bit    we;
    logic  exp_hits[];
    logic  exp_wbs[];
    int    exp_ways[];

    mem   = new(lif);
    model = new();
    // if, not void'(): xsim warns when a system function's result is discarded.
    if ($value$plusargs("N_REQ=%d",         n_req))             $display("PLUSARG: N_REQ");
    if ($value$plusargs("STORE_PCT=%d",     store_pct))         $display("PLUSARG: STORE_PCT");
    if ($value$plusargs("MIN_LAT=%d",       mem.min_lat))       $display("PLUSARG: MIN_LAT");
    if ($value$plusargs("MAX_LAT=%d",       mem.max_lat))       $display("PLUSARG: MAX_LAT");
    if ($value$plusargs("REQ_READY_PCT=%d", mem.req_ready_pct)) $display("PLUSARG: REQ_READY_PCT");
    $display("CONFIG: WAYS=%0d n_req=%0d store_pct=%0d lat=[%0d,%0d] mem req_ready=%0d%%",
             WAYS, n_req, store_pct, mem.min_lat, mem.max_lat, mem.req_ready_pct);

    cif.req_valid = 1'b0;
    fork mem.run(); join_none

    // RESET: marks where warnings stop being tolerated. Before the first reset edge
    // the FSM state is X, so cache_ctrl's unique case warns; sim/run.sh fails on any
    // warning printed after this line.
    repeat (5) @(cif.drv_cb);
    rst <= 1'b0;
    $display("RESET: released at %0d ns", $time);
    @(cif.drv_cb);

    // Directed phase: loads. A (cold), A, A+4 (hits), CONFLICT, A (conflict misses),
    // then A+8, A+12, A+28 back-to-back (hits). A ends in E.
    load(A);
    load(A);
    load(A + 4);
    load(CONFLICT);
    load(A);
    load(A + 8, 0);
    load(A + 12, 0);
    load(A + 28);

    // Directed phase: stores.
    store(A + 4, 32'hA1B2_C3D4, 4'b1111, 0);  // hit on E: A becomes M
    load(A + 4);                              // back-to-back hit sees the store
    load(CONFLICT);                           // dirty victim A: WriteBack A, BusRd
    store(A + 16, 32'h1122_3344, 4'b0101);    // clean victim: no WriteBack; BusRdX, merge 2 bytes
    load(A + 16);                             // hit: merged bytes
    load(A + 4);                              // hit: the store survived WriteBack + refetch
    store(CONFLICT + 8, 32'h5566_7788, 4'b1000);  // dirty victim A: WriteBack A, BusRdX
    load(A);                                  // dirty victim CONFLICT: WriteBack, BusRd
    load(A + 16);                             // hit: merged bytes after a second round trip

    // Directed phase: LRU sequence on set 5. Comments give the 2-way behavior
    // (way, and the LRU bit after the access).
    load(T0);                                 // cold, first invalid way 0; LRU 1
    load(T1);                                 // cold, first invalid way 1; LRU 0
    load(T0);                                 // hit 0; LRU 1
    load(T2);                                 // evicts T1 (LRU), not T0; way 1, LRU 0
    load(T0);                                 // hit 0; LRU 1
    load(T1);                                 // evicts T2; way 1, LRU 0
    store(T1 + 4, 32'hC0DE_0001, 4'b1111);    // store hit 1: T1 M; LRU 0
    store(T0 + 8, 32'hC0DE_0002, 4'b0011);    // store hit 0: T0 M; LRU 1 (a store is a use)
    load(T0);                                 // hit 0; LRU 1 (set to other, not flipped)
    load(T2);                                 // dirty victim T1: WriteBack, BusRd; way 1, LRU 0
    store(T1, 32'hC0DE_0003, 4'b1001);        // dirty victim T0: WriteBack, BusRdX + merge; way 0
    load(T1 + 4);                             // hit: the first store survived its WriteBack
    load(T0 + 8);                             // clean victim T2; T0's store came back from memory
    drain();

    if (WAYS == 1) begin
      exp_hits = exp_hits_w1;
      exp_wbs  = exp_wbs_w1;
      exp_ways = new[exp_hits_w1.size()];     // all way 0
    end else begin
      exp_hits = exp_hits_w2;
      exp_wbs  = exp_wbs_w2;
      exp_ways = exp_ways_w2;
    end
    if (hit_log.size() != exp_hits.size()) begin
      fail($sformatf("Directed: %0d accesses logged, expected %0d", hit_log.size(), exp_hits.size()));
    end else begin
      foreach (exp_hits[i]) begin
        if (hit_log[i] !== exp_hits[i])
          fail($sformatf("Directed access %0d: model predicted hit=%b, expected %b", i, hit_log[i], exp_hits[i]));
        if (wb_log[i] !== exp_wbs[i])
          fail($sformatf("Directed access %0d: model predicted WriteBack=%b, expected %b", i, wb_log[i], exp_wbs[i]));
        if (way_log[i] !== way_t'(exp_ways[i]))
          fail($sformatf("Directed access %0d: model predicted way %0d, expected %0d", i, way_log[i], exp_ways[i]));
      end
    end
    print_stats("directed");
    dirty_after_directed = model.n_dirty();
    clear_phase_stats();

    // Random phase
    foreach (hot[i]) hot[i] = {get_line_addr(addr_t'($urandom())), OFFSET_W'(0)};
    foreach (lru_set[i]) lru_set[i] = index_t'($urandom());
    lru_tag[0] = tag_t'($urandom());
    for (int unsigned i = 1; i < N_LRU_TAGS; i++) lru_tag[i] = lru_tag[0] + tag_t'(i);  // distinct
    a = aligned($urandom());
    for (int unsigned n = 0; n < n_req; n++) begin
      a  = next_addr(a);
      we = ($urandom_range(99) < store_pct);
      if (we) store(a, $urandom(), strb_t'($urandom_range((1 << STRB_W) - 1, 1)), bit'($urandom_range(1)));
      else    load(a, bit'($urandom_range(1)));
    end
    drain();

    print_stats("random");
    $display("STATS run: requests=%0d fills=%0d writebacks=%0d mem_reads=%0d mem_writes=%0d strobe_coverage=%0.1f%%",
             n_issued, tot_fill, tot_wb, mem.n_reads, mem.n_writes, strb_cov.get_coverage());
    $display("STATS coverage: victim way x dirty x op=%0.1f%% (way %0.1f%%, dirty %0.1f%%) hit way x LRU=%0.1f%%",
             victim_cov.x_victim.get_coverage(), victim_cov.cp_way.get_coverage(),
             victim_cov.cp_dirty.get_coverage(), lru_hit_cov.x_hit.get_coverage());

    // Whole run
    require(n_resp == n_issued,        "every request answered");
    require(mem.n_reads == tot_fill,   "one memory read per miss");
    require(mem.n_writes == tot_wb,    "one memory write per dirty eviction");
    // Random phase
    require(n_cold > 0,                "cold miss");
    require(n_clean_evict + n_wb_ld + n_wb_st > 0, "conflict miss");
    require(n_b2b > 0,                 "back-to-back request");
    // Whole run (coverage is not cleared after the directed phase)
    require(victim_cov.cp_way.get_coverage() == 100.0, "eviction from every way");
    require(lru_hit_cov.x_hit.get_coverage() == 100.0, "hit in every way with every LRU value");
    if (store_pct > 0)
      require(victim_cov.cp_dirty.get_coverage() == 100.0, "clean and dirty evictions");
    if (store_pct < 100) begin
      require(n_ld_hit > 0,            "load hit");
      require(n_ld_miss > 0,           "load miss");
    end
    if (store_pct > 0) begin
      require(n_st_hit > 0,            "store hit");
      require(n_st_miss > 0,           "store miss");
      require(n_wb_st > 0,             "dirty eviction by a store miss");
      require(strb_cov.get_coverage() == 100.0, "every strobe pattern");
      if (mem.req_ready_pct < 100)
        require(n_wb_stall > 0,        "WriteBack held by backpressure");
    end
    if (store_pct > 0 && store_pct < 100) begin
      require(n_wb_ld > 0,             "dirty eviction by a load miss");
      require(n_clean_evict > 0,       "clean eviction");
      require(victim_cov.x_victim.get_coverage() == 100.0, "every victim way x clean/dirty x load/store");
    end
    // Without random stores, only lines the directed phase left dirty can be
    // written back (at WAYS=2 it leaves some; at WAYS=1 none).
    if (store_pct == 0)
      require(n_wb_ld + n_wb_st <= dirty_after_directed,
              $sformatf("no WriteBack beyond the %0d dirty lines left by the directed phase",
                        dirty_after_directed));

    if (errors == 0) $display("TEST PASSED: tb_l1");
    else             $fatal(1, "TEST FAILED: tb_l1, %0d errors", errors);
    $finish;
  end

endmodule
