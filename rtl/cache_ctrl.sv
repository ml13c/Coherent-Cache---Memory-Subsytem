// cache_ctrl: lookup, hit/miss, bus transactions, snoop response and CPU
// response. All cache policy lives here; tag_array and data_array are storage only.
//
// Hit: accept and compare tags in cycle 0, respond in cycle 1. A load hits in
//   S, E or M and muxes the data RAM output in cycle 1. A store hits only in E or
//   M: it writes its bytes and sets M at the end of cycle 0. A store to S needs
//   the bus (BusUpgr) and takes the miss path.
// Miss: IDLE -> ARB -> REQ -> WAIT. ARB holds bus_req. When bus_gnt arrives the
//   controller re-reads the set and chooses the command from the state at that
//   moment (the race rule, docs/architecture.md#races):
//     line still present (a store to S)  -> BusUpgr
//     else victim (first invalid, else LRU) is M -> WriteBack, then back to ARB
//     else                               -> BusRd (load) or BusRdX (store)
//   REQ sends the command until accepted; WAIT waits for the response. A fill
//   writes the whole line once, with a store's bytes merged in; an upgrade writes
//   the store's bytes. The CPU response follows in the next cycle.
// Snoop: snoop_valid takes the tag read port for one cycle (the CPU waits:
//   cpu_req_ready is low). The state changes at the end of that cycle (BusRd: any
//   -> S, BusRdX/BusUpgr: any -> I) and the response follows one cycle later,
//   with line data read on data array port B. Snoops come only while another
//   cache owns the bus, so they never meet this cache's REQ or WAIT.
//
// WriteBack data is the data RAM's port A output register. The lookup read in
// cycle 0 leaves the request's set there, and port A is enabled only by an
// accepted CPU request, a fill or an upgrade, so nothing changes it while a
// WriteBack is pending. Snoops read port B. No line buffer is needed.
// mem_req_valid and bus_req come straight from the state flop, so they cannot
// depend on ready or grant.
//
// Replacement: the victim is the first invalid way, else the set's LRU way. The
// LRU bit is set to the other way (not flipped) on every CPU hit at the end of the
// accept cycle, and on every fill or upgrade. WriteBacks and snoops do not touch it.

module cache_ctrl
  import cache_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst,

  // CPU port
  input  logic                  cpu_req_valid,
  output logic                  cpu_req_ready,
  input  logic                  cpu_req_we,
  input  addr_t                 cpu_req_addr,
  input  word_t                 cpu_req_wdata,
  input  strb_t                 cpu_req_strb,
  output logic                  cpu_resp_valid,
  output word_t                 cpu_resp_rdata,

  // Bus arbitration
  output logic                  bus_req,
  input  logic                  bus_gnt,

  // Snoop port
  input  logic                  snoop_valid,
  input  bus_cmd_e              snoop_cmd,
  input  line_addr_t            snoop_addr,
  output logic                  snoop_resp_valid,
  output logic                  snoop_hit,
  output logic                  snoop_dirty,
  output line_t                 snoop_rdata,

  // Tag array
  output index_t                tag_rd_index,
  input  tag_t                  tag_rd_tag   [WAYS],
  input  mesi_e                 tag_rd_state [WAYS],
  input  way_t                  tag_rd_lru,
  output logic                  tag_wr_en,
  output index_t                tag_wr_index,
  output way_t                  tag_wr_way,
  output mesi_e                 tag_wr_state,
  output logic                  tag_wr_tag_en,
  output index_t                tag_wr_tag_index,
  output way_t                  tag_wr_tag_way,
  output tag_t                  tag_wr_tag,
  output logic                  lru_wr_en,
  output index_t                lru_wr_index,
  output way_t                  lru_wr_data,

  // Data array
  output logic                  data_en,
  output index_t                data_addr,
  output line_strb_t            data_we    [WAYS],
  output line_t                 data_wdata,
  input  line_t                 data_rdata [WAYS],
  output logic                  data_b_en,
  output index_t                data_b_addr,
  input  line_t                 data_b_rdata [WAYS],

  // Line channel to memory or the bus (master)
  output logic                  mem_req_valid,
  input  logic                  mem_req_ready,
  output bus_cmd_e              mem_req_cmd,
  output line_addr_t            mem_req_addr,
  output line_t                 mem_req_wdata,
  input  logic                  mem_resp_valid,
  output logic                  mem_resp_ready,
  input  line_t                 mem_resp_rdata,
  input  logic                  mem_resp_shared
);

  typedef enum logic [1:0] {
    IDLE,  // accept and look up a request, or serve a snoop
    ARB,   // bus_req high, waiting for bus_gnt; the command is chosen at the grant
    REQ,   // line channel request valid, waiting for ready
    WAIT   // waiting for the response
  } state_e;

  state_e state_q, state_d;

  // Request registers (datapath: no reset)
  addr_t    req_addr_q;
  logic     req_we_q;
  word_t    req_wdata_q;
  strb_t    req_strb_q;
  way_t     way_q;             // hit way on a hit; victim/fill/upgrade way from the grant on
  tag_t     victim_tag_q;      // WriteBack address; the tag read port moves on
  bus_cmd_e cmd_q;             // command chosen at the grant
  logic     resp_from_fill_q;  // response word comes from fill_word_q, not the data RAM
  word_t    fill_word_q;
  logic     snoop_hit_q;
  logic     snoop_dirty_q;
  way_t     snoop_way_q;

  // Control registers
  logic     resp_valid_q;
  logic     snoop_resp_valid_q;

  // Lookup (one tag read port: snoop, else CPU request in IDLE, else held request)
  index_t           lk_index;
  tag_t             lk_tag;
  logic [WAYS-1:0]  way_hit;
  logic             hit;
  way_t             hit_way;
  mesi_e            hit_state;
  way_t             victim_way;
  logic             victim_dirty;

  // Events
  logic             req_hs;      // CPU request accepted
  logic             cpu_hit;     // accepted request completes without the bus
  logic             store_hit;
  logic             gnt_hs;      // grant seen in ARB: choose the command
  logic             upgrade;     // at the grant: the line is still here (S), store to it
  logic             resp_hs;
  logic             wb_done;
  logic             fill_hs;
  logic             upgr_done;

  function automatic bus_cmd_e fill_cmd(logic we);
    return we ? BUS_RDX : BUS_RD;
  endfunction

  // The way that was not just used: 1 - w at 2 ways, always 0 at 1 way.
  function automatic way_t other_way(way_t w);
    return way_t'(WAYS - 1) - w;
  endfunction

  // ---------------------------------------------------------------------------
  // Lookup
  // ---------------------------------------------------------------------------
  always_comb begin
    if (snoop_valid) begin
      lk_index = line_index(snoop_addr);
      lk_tag   = line_tag(snoop_addr);
    end else if (state_q == IDLE) begin
      lk_index = get_index(cpu_req_addr);
      lk_tag   = get_tag(cpu_req_addr);
    end else begin
      lk_index = get_index(req_addr_q);
      lk_tag   = get_tag(req_addr_q);
    end
  end
  assign tag_rd_index = lk_index;

  always_comb begin
    way_hit = '0;
    for (int unsigned w = 0; w < WAYS; w++)
      way_hit[w] = is_valid(tag_rd_state[w]) && (tag_rd_tag[w] == lk_tag);
  end

  assign hit = |way_hit;

  always_comb begin
    hit_way = '0;
    for (int unsigned w = 0; w < WAYS; w++)
      if (way_hit[w]) hit_way = way_t'(w);
  end
  assign hit_state = tag_rd_state[hit_way];

  // First invalid way (lowest index), else LRU. A snoop can invalidate the MRU
  // way; first-invalid then keeps the LRU line, which is still in use.
  always_comb begin
    victim_way = tag_rd_lru;
    for (int w = WAYS - 1; w >= 0; w--)
      if (!is_valid(tag_rd_state[w])) victim_way = way_t'(w);
  end
  assign victim_dirty = is_dirty(tag_rd_state[victim_way]);

  // ---------------------------------------------------------------------------
  // Events
  // ---------------------------------------------------------------------------
  assign cpu_req_ready = (state_q == IDLE) && !snoop_valid;  // a snoop wins the lookup
  assign req_hs        = cpu_req_valid && cpu_req_ready;
  assign cpu_hit       = hit && !(cpu_req_we && hit_state == MESI_S);
  assign store_hit     = req_hs && cpu_hit && cpu_req_we;

  assign gnt_hs        = (state_q == ARB) && bus_gnt;
  assign upgrade       = hit && req_we_q;

  // Every transaction ends with a response in WAIT; cmd_q tells them apart.
  assign resp_hs       = mem_resp_valid && mem_resp_ready;
  assign wb_done       = resp_hs && (cmd_q == BUS_WB);
  assign upgr_done     = resp_hs && (cmd_q == BUS_UPGR);
  assign fill_hs       = resp_hs && (cmd_q == BUS_RD || cmd_q == BUS_RDX);

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  always_comb begin
    state_d = state_q;
    unique case (state_q)
      IDLE: if (req_hs && !cpu_hit)        state_d = ARB;
      ARB:  if (bus_gnt)                   state_d = REQ;
      REQ:  if (mem_req_ready)             state_d = WAIT;
      WAIT: if (wb_done)                   state_d = ARB;   // victim written back: ask again for the fill
            else if (fill_hs || upgr_done) state_d = IDLE;
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q            <= IDLE;
      resp_valid_q       <= 1'b0;
      snoop_resp_valid_q <= 1'b0;
    end else begin
      state_q            <= state_d;
      resp_valid_q       <= (req_hs && cpu_hit) || fill_hs || upgr_done;
      snoop_resp_valid_q <= snoop_valid;
    end
  end

  always_ff @(posedge clk) begin
    if (req_hs) begin
      req_addr_q  <= cpu_req_addr;
      req_we_q    <= cpu_req_we;
      req_wdata_q <= cpu_req_wdata;
      req_strb_q  <= cpu_req_strb;
      way_q       <= hit_way;  // a miss replaces it at the grant
    end
    if (gnt_hs) begin
      way_q        <= upgrade ? hit_way : victim_way;
      victim_tag_q <= tag_rd_tag[victim_way];
      cmd_q        <= upgrade      ? BUS_UPGR :
                      victim_dirty ? BUS_WB   : fill_cmd(req_we_q);
    end
    if (fill_hs) fill_word_q <= get_word(mem_resp_rdata, get_word_off(req_addr_q));
    resp_from_fill_q <= fill_hs;
    if (snoop_valid) begin
      snoop_hit_q   <= hit;
      snoop_dirty_q <= hit && is_dirty(hit_state);
      snoop_way_q   <= hit_way;
    end
  end

  // ---------------------------------------------------------------------------
  // Bus request, line channel request (REQ) and response (WAIT)
  // ---------------------------------------------------------------------------
  assign bus_req        = (state_q == ARB);
  assign mem_req_valid  = (state_q == REQ);
  assign mem_req_cmd    = cmd_q;
  assign mem_req_addr   = (cmd_q == BUS_WB) ? make_line_addr(victim_tag_q, get_index(req_addr_q))
                                            : get_line_addr(req_addr_q);
  assign mem_req_wdata  = data_rdata[way_q];  // used only by WriteBack; held by the RAM
  assign mem_resp_ready = (state_q == WAIT);

  // ---------------------------------------------------------------------------
  // Snoop response (cycle after snoop_valid)
  // ---------------------------------------------------------------------------
  assign snoop_resp_valid = snoop_resp_valid_q;
  assign snoop_hit        = snoop_hit_q;
  assign snoop_dirty      = snoop_dirty_q;
  assign snoop_rdata      = data_b_rdata[snoop_way_q];

  // ---------------------------------------------------------------------------
  // Arrays
  //   data port A: lookup read and store-hit write in IDLE; fill or upgrade write in WAIT
  //   data port B: snoop read
  //   state: snoop -> S/I, store hit -> M, WriteBack done -> victim I,
  //          fill -> E/S (load) or M (store), upgrade -> M
  //   tag:   fill only
  // ---------------------------------------------------------------------------
  assign data_en    = req_hs || fill_hs || upgr_done;  // never in ARB/REQ: the WriteBack line stays
  assign data_addr  = (state_q == IDLE) ? get_index(cpu_req_addr) : get_index(req_addr_q);
  assign data_wdata = (state_q == IDLE)    ? {WORDS_PER_LINE{cpu_req_wdata}} :
                      (cmd_q == BUS_UPGR)  ? {WORDS_PER_LINE{req_wdata_q}}   :
                      merge_line(mem_resp_rdata, req_wdata_q,
                                 req_we_q ? line_strb(get_word_off(req_addr_q), req_strb_q) : '0);

  always_comb begin
    for (int unsigned w = 0; w < WAYS; w++) data_we[w] = '0;
    if (store_hit) data_we[hit_way] = line_strb(get_word_off(cpu_req_addr), cpu_req_strb);
    if (fill_hs)   data_we[way_q]   = '1;
    if (upgr_done) data_we[way_q]   = line_strb(get_word_off(req_addr_q), req_strb_q);
  end

  assign data_b_en   = snoop_valid;
  assign data_b_addr = line_index(snoop_addr);

  // Tag port: only a fill writes a tag, and everything it uses is registered,
  // so the tag flops' enables never wait for the tag compare.
  assign tag_wr_tag_en    = fill_hs;
  assign tag_wr_tag_index = get_index(req_addr_q);
  assign tag_wr_tag_way   = way_q;
  assign tag_wr_tag       = get_tag(req_addr_q);

  // State port. Its set is always the lookup set: a snoop's, a store hit's (the
  // CPU request in IDLE) or the held request's (WAIT), so the index never waits
  // for the compare either. A snoop excludes the CPU events (no accept during a
  // snoop, no own transaction while another cache owns the bus), and only one of
  // the response events can happen per cycle.
  assign tag_wr_index = lk_index;

  always_comb begin
    tag_wr_en     = 1'b0;
    tag_wr_way    = way_q;
    tag_wr_state  = MESI_I;
    if (snoop_valid) begin
      tag_wr_en    = hit;
      tag_wr_way   = hit_way;
      tag_wr_state = (snoop_cmd == BUS_RD) ? MESI_S : MESI_I;
    end else if (store_hit) begin
      tag_wr_en    = 1'b1;
      tag_wr_way   = hit_way;
      tag_wr_state = MESI_M;
    end else if (wb_done) begin
      tag_wr_en    = 1'b1;
      tag_wr_state = MESI_I;
    end else if (fill_hs) begin
      tag_wr_en     = 1'b1;
      tag_wr_state  = req_we_q ? MESI_M : (mem_resp_shared ? MESI_S : MESI_E);
    end else if (upgr_done) begin
      tag_wr_en    = 1'b1;
      tag_wr_state = MESI_M;
    end
  end

  // LRU: the way just used becomes MRU, so the other way is next to go.
  // A hit (IDLE) and a fill or upgrade (WAIT) never happen in the same cycle.
  // The set is the lookup set, as for the state port.
  assign lru_wr_index = lk_index;

  always_comb begin
    lru_wr_en    = 1'b0;
    lru_wr_data  = other_way(way_q);
    if (req_hs && cpu_hit) begin
      lru_wr_en    = 1'b1;
      lru_wr_data  = other_way(hit_way);
    end else if (fill_hs || upgr_done) begin
      lru_wr_en    = 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // CPU response (cycle after a hit, fill or upgrade). Store responses carry no data.
  // ---------------------------------------------------------------------------
  assign cpu_resp_valid = resp_valid_q;
  assign cpu_resp_rdata = resp_from_fill_q ? fill_word_q
                                           : get_word(data_rdata[way_q], get_word_off(req_addr_q));

endmodule
