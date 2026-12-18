// cache_pkg: geometry, derived widths, types and address helpers shared by
// every cache module and the testbench. All sizes in the design come from here.

`ifndef CACHE_WAYS
  `define CACHE_WAYS 2  // 1 or 2 (LRU is 1 bit per set). Override: xvlog -d CACHE_WAYS=n
`endif

package cache_pkg;

  // ---------------------------------------------------------------------------
  // Geometry: the only hand-set sizes. All must be powers of two.
  // ---------------------------------------------------------------------------
  localparam int unsigned ADDR_W     = 32;           // byte address width
  localparam int unsigned WORD_W     = 32;           // CPU data width
  localparam int unsigned LINE_BYTES = 32;           // bytes per cache line
  localparam int unsigned SETS       = 64;           // sets per cache
  localparam int unsigned WAYS       = `CACHE_WAYS;  // ways per set
  localparam int unsigned N_CACHES   = 2;            // caches on the snoop bus

  // ---------------------------------------------------------------------------
  // Derived widths
  // ---------------------------------------------------------------------------
  localparam int unsigned WORD_BYTES     = WORD_W / 8;                    // 4
  localparam int unsigned STRB_W         = WORD_BYTES;                    // 4 byte enables per word
  localparam int unsigned LINE_W         = LINE_BYTES * 8;                // 256
  localparam int unsigned WORDS_PER_LINE = LINE_BYTES / WORD_BYTES;       // 8

  localparam int unsigned BYTE_OFF_W     = $clog2(WORD_BYTES);            // 2: byte within word
  localparam int unsigned WORD_OFF_W     = $clog2(WORDS_PER_LINE);        // 3: word within line
  localparam int unsigned OFFSET_W       = $clog2(LINE_BYTES);            // 5: byte within line
  localparam int unsigned INDEX_W        = $clog2(SETS);                  // 6
  localparam int unsigned TAG_W          = ADDR_W - INDEX_W - OFFSET_W;   // 21
  localparam int unsigned LINE_ADDR_W    = ADDR_W - OFFSET_W;             // 27 = TAG_W + INDEX_W

  // $clog2(1) = 0 would give a zero-width type; a 1-way cache keeps a 1-bit way index tied to 0.
  localparam int unsigned WAY_W          = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int unsigned CACHE_ID_W     = $clog2(N_CACHES);              // 1

  // ---------------------------------------------------------------------------
  // Types
  // ---------------------------------------------------------------------------
  typedef logic [ADDR_W-1:0]      addr_t;
  typedef logic [TAG_W-1:0]       tag_t;
  typedef logic [INDEX_W-1:0]     index_t;
  typedef logic [WORD_OFF_W-1:0]  word_off_t;
  typedef logic [LINE_ADDR_W-1:0] line_addr_t;
  typedef logic [WAY_W-1:0]       way_t;
  typedef logic [WORD_W-1:0]      word_t;
  typedef logic [STRB_W-1:0]      strb_t;
  typedef logic [LINE_W-1:0]      line_t;
  typedef logic [LINE_BYTES-1:0]  line_strb_t;  // one write enable per byte of a line
  typedef logic [CACHE_ID_W-1:0]  cache_id_t;   // which cache owns the bus

  // Line state. I = 00 so the reset value means invalid.
  typedef enum logic [1:0] {
    MESI_I = 2'b00,
    MESI_S = 2'b01,
    MESI_E = 2'b10,
    MESI_M = 2'b11
  } mesi_e;

  // Line channel / bus command. Four commands fill 2 bits: no illegal encodings.
  typedef enum logic [1:0] {
    BUS_RD   = 2'd0,  // read, shared copy allowed
    BUS_RDX  = 2'd1,  // read for ownership: peers invalidate
    BUS_UPGR = 2'd2,  // S -> M, no data: peers invalidate
    BUS_WB   = 2'd3   // write a dirty line back to memory
  } bus_cmd_e;

  // ---------------------------------------------------------------------------
  // Address helpers
  //   addr = | tag [31:11] | index [10:5] | word [4:2] | byte [1:0] |
  //   line address = {tag, index} = addr[31:5]
  // ---------------------------------------------------------------------------
  function automatic tag_t get_tag(addr_t a);
    return a[ADDR_W-1 -: TAG_W];
  endfunction

  function automatic index_t get_index(addr_t a);
    return a[OFFSET_W +: INDEX_W];
  endfunction

  function automatic word_off_t get_word_off(addr_t a);
    return a[BYTE_OFF_W +: WORD_OFF_W];
  endfunction

  function automatic line_addr_t get_line_addr(addr_t a);
    return a[ADDR_W-1 -: LINE_ADDR_W];
  endfunction

  // Rebuild a line address from a stored tag and its set, e.g. for a victim writeback.
  function automatic line_addr_t make_line_addr(tag_t t, index_t i);
    return {t, i};
  endfunction

  // Tag and set of a line address (snoops carry line addresses).
  function automatic tag_t line_tag(line_addr_t la);
    return la[LINE_ADDR_W-1 -: TAG_W];
  endfunction

  function automatic index_t line_index(line_addr_t la);
    return la[INDEX_W-1:0];
  endfunction

  // ---------------------------------------------------------------------------
  // Data helpers
  // ---------------------------------------------------------------------------
  function automatic word_t get_word(line_t l, word_off_t w);
    return l[w*WORD_W +: WORD_W];
  endfunction

  // A word's byte strobe moved to its position in the line: word w owns line
  // bytes [w*WORD_BYTES +: WORD_BYTES].
  function automatic line_strb_t line_strb(word_off_t w, strb_t s);
    return line_strb_t'(s) << (w * WORD_BYTES);
  endfunction

  // Line l with the bytes enabled in be replaced by store word d. d is repeated
  // across the line, so byte b of the repeated copy is the byte that belongs there.
  // Works on a local copy: assigning to the argument itself makes synthesis warn
  // that the input has an internal driver (Synth 8-6104).
  function automatic line_t merge_line(line_t l, word_t d, line_strb_t be);
    line_t rep = {WORDS_PER_LINE{d}};
    line_t r   = l;
    for (int unsigned b = 0; b < LINE_BYTES; b++)
      if (be[b]) r[b*8 +: 8] = rep[b*8 +: 8];
    return r;
  endfunction

  // ---------------------------------------------------------------------------
  // State helpers
  // ---------------------------------------------------------------------------
  function automatic logic is_valid(mesi_e s);
    return s != MESI_I;
  endfunction

  function automatic logic is_dirty(mesi_e s);
    return s == MESI_M;
  endfunction

  // ---------------------------------------------------------------------------
  // Performance counters (coherent_top). Counter c * N_PERF_CACHE + k is event k
  // of cache c; the system counters follow the per-cache ones.
  // ---------------------------------------------------------------------------
  localparam int unsigned PERF_W = 32;  // wraps after 2^32 events (43 s at 100 MHz)
  typedef logic [PERF_W-1:0] perf_t;

  localparam int unsigned PERF_LOAD     = 0;  // load accepted
  localparam int unsigned PERF_STORE    = 1;  // store accepted
  localparam int unsigned PERF_FILL     = 2;  // BusRd or BusRdX issued (a miss)
  localparam int unsigned PERF_UPGR     = 3;  // BusUpgr issued (store to S)
  localparam int unsigned PERF_WB       = 4;  // WriteBack issued (dirty eviction)
  localparam int unsigned PERF_INVAL    = 5;  // valid line invalidated by a BusRdX/BusUpgr snoop
  localparam int unsigned PERF_SUPPLY   = 6;  // snoop hit an M line: this cache supplied the data
  localparam int unsigned PERF_WAIT     = 7;  // cycle with bus_req or bus_gnt: the CPU is blocked on the bus
  localparam int unsigned N_PERF_CACHE  = 8;

  localparam int unsigned PERF_CYCLES   = 0;  // every cycle
  localparam int unsigned PERF_BUS_BUSY = 1;  // bus not idle
  localparam int unsigned PERF_MEM_RD   = 2;  // memory read issued
  localparam int unsigned PERF_MEM_WR   = 3;  // memory write (WriteBack) issued
  localparam int unsigned N_PERF_SYS    = 4;

  localparam int unsigned N_PERF        = N_CACHES * N_PERF_CACHE + N_PERF_SYS;

  function automatic int unsigned perf_cache_idx(int unsigned c, int unsigned k);
    return c * N_PERF_CACHE + k;
  endfunction

  function automatic int unsigned perf_sys_idx(int unsigned k);
    return N_CACHES * N_PERF_CACHE + k;
  endfunction

endpackage
