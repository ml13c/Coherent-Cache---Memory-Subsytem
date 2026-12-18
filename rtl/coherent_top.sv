// coherent_top: two L1 caches behind the atomic snooping bus, plus performance
// counters. CPU ports are arrays indexed by cache; the memory port is the bus's
// line channel master. Everything here is synthesizable; the CPUs and memory are
// outside.
//
// The counter events are defined here, from signals that already cross the
// cache/bus boundary (cache_pkg lists them), so no cache or bus logic changes.

module coherent_top
  import cache_pkg::*;
(
  input  logic                clk,
  input  logic                rst,

  // CPU ports, one per cache
  input  logic [N_CACHES-1:0] cpu_req_valid,
  output logic [N_CACHES-1:0] cpu_req_ready,
  input  logic [N_CACHES-1:0] cpu_req_we,
  input  addr_t               cpu_req_addr  [N_CACHES],
  input  word_t               cpu_req_wdata [N_CACHES],
  input  strb_t               cpu_req_strb  [N_CACHES],
  output logic [N_CACHES-1:0] cpu_resp_valid,
  output word_t               cpu_resp_rdata [N_CACHES],

  // Line channel to memory (master)
  output logic                mem_req_valid,
  input  logic                mem_req_ready,
  output bus_cmd_e            mem_req_cmd,
  output line_addr_t          mem_req_addr,
  output line_t               mem_req_wdata,
  input  logic                mem_resp_valid,
  output logic                mem_resp_ready,
  input  line_t               mem_resp_rdata,
  input  logic                mem_resp_shared,

  // Performance counters (cache_pkg: PERF_*). clear zeroes them all.
  input  logic                perf_clear,
  output perf_t               perf_cnt [N_PERF]
);

  localparam int unsigned PERF_SYS_BASE = N_CACHES * N_PERF_CACHE;
  wire logic [N_PERF-1:0] perf_ev;

  logic [N_CACHES-1:0] bus_req, bus_gnt;
  logic [N_CACHES-1:0] c_req_valid, c_req_ready, c_resp_valid, c_resp_ready;
  bus_cmd_e            c_req_cmd   [N_CACHES];
  line_addr_t          c_req_addr  [N_CACHES];
  line_t               c_req_wdata [N_CACHES];
  line_t               c_resp_rdata;
  logic                c_resp_shared;

  logic [N_CACHES-1:0] snoop_valid, snoop_resp_valid, snoop_hit, snoop_dirty;
  bus_cmd_e            snoop_cmd;
  line_addr_t          snoop_addr;
  line_t               snoop_rdata [N_CACHES];

  // Each cache's ports connect to nets local to its generate block, not to array
  // elements. Functionally the same; it works around an xsim 2025.2 bug where a
  // concurrent assertion that samples a port connected to an array element or a
  // bit-select of a vector reads the wrong value (docs/bugs.md #5).
  for (genvar i = 0; i < N_CACHES; i++) begin : g_cache
    logic       req_valid, req_ready, req_we, resp_valid;
    addr_t      req_addr;
    word_t      req_wdata, resp_rdata;
    strb_t      req_strb;
    logic       breq, bgnt;
    logic       snp_valid, snp_resp_valid, snp_hit, snp_dirty;
    line_t      snp_rdata;
    logic       lreq_valid, lreq_ready, lresp_valid, lresp_ready;
    bus_cmd_e   lreq_cmd;
    line_addr_t lreq_addr;
    line_t      lreq_wdata;

    assign req_valid           = cpu_req_valid[i];
    assign req_we              = cpu_req_we[i];
    assign req_addr            = cpu_req_addr[i];
    assign req_wdata           = cpu_req_wdata[i];
    assign req_strb            = cpu_req_strb[i];
    assign cpu_req_ready[i]    = req_ready;
    assign cpu_resp_valid[i]   = resp_valid;
    assign cpu_resp_rdata[i]   = resp_rdata;

    assign bus_req[i]          = breq;
    assign bgnt                = bus_gnt[i];
    assign snp_valid           = snoop_valid[i];
    assign snoop_resp_valid[i] = snp_resp_valid;
    assign snoop_hit[i]        = snp_hit;
    assign snoop_dirty[i]      = snp_dirty;
    assign snoop_rdata[i]      = snp_rdata;

    assign c_req_valid[i]      = lreq_valid;
    assign lreq_ready          = c_req_ready[i];
    assign c_req_cmd[i]        = lreq_cmd;
    assign c_req_addr[i]       = lreq_addr;
    assign c_req_wdata[i]      = lreq_wdata;
    assign lresp_valid         = c_resp_valid[i];
    assign c_resp_ready[i]     = lresp_ready;

    // Performance events of this cache
    localparam int unsigned P = i * N_PERF_CACHE;
    assign perf_ev[P + PERF_LOAD]   = req_valid && req_ready && !req_we;
    assign perf_ev[P + PERF_STORE]  = req_valid && req_ready && req_we;
    assign perf_ev[P + PERF_FILL]   = lreq_valid && lreq_ready && (lreq_cmd == BUS_RD || lreq_cmd == BUS_RDX);
    assign perf_ev[P + PERF_UPGR]   = lreq_valid && lreq_ready && (lreq_cmd == BUS_UPGR);
    assign perf_ev[P + PERF_WB]     = lreq_valid && lreq_ready && (lreq_cmd == BUS_WB);
    assign perf_ev[P + PERF_INVAL]  = snp_resp_valid && snp_hit && (snoop_cmd != BUS_RD);
    assign perf_ev[P + PERF_SUPPLY] = snp_resp_valid && snp_dirty;
    assign perf_ev[P + PERF_WAIT]   = breq || bgnt;

    l1_cache u_l1 (
      .clk, .rst,
      .cpu_req_valid  (req_valid),   .cpu_req_ready (req_ready),
      .cpu_req_we     (req_we),      .cpu_req_addr  (req_addr),
      .cpu_req_wdata  (req_wdata),   .cpu_req_strb  (req_strb),
      .cpu_resp_valid (resp_valid),  .cpu_resp_rdata(resp_rdata),
      .bus_req        (breq),        .bus_gnt       (bgnt),
      .snoop_valid    (snp_valid),   .snoop_cmd     (snoop_cmd),
      .snoop_addr     (snoop_addr),  .snoop_resp_valid(snp_resp_valid),
      .snoop_hit      (snp_hit),     .snoop_dirty   (snp_dirty),
      .snoop_rdata    (snp_rdata),
      .mem_req_valid  (lreq_valid),  .mem_req_ready (lreq_ready),
      .mem_req_cmd    (lreq_cmd),    .mem_req_addr  (lreq_addr),
      .mem_req_wdata  (lreq_wdata),
      .mem_resp_valid (lresp_valid), .mem_resp_ready(lresp_ready),
      .mem_resp_rdata (c_resp_rdata), .mem_resp_shared(c_resp_shared)
    );
  end

  snoop_bus u_bus (.*);

  // System events
  assign perf_ev[PERF_SYS_BASE + PERF_CYCLES]   = 1'b1;
  assign perf_ev[PERF_SYS_BASE + PERF_BUS_BUSY] = |bus_gnt;
  assign perf_ev[PERF_SYS_BASE + PERF_MEM_RD]   = mem_req_valid && mem_req_ready && (mem_req_cmd != BUS_WB);
  assign perf_ev[PERF_SYS_BASE + PERF_MEM_WR]   = mem_req_valid && mem_req_ready && (mem_req_cmd == BUS_WB);

  perf_counters #(.N(N_PERF)) u_perf (
    .clk, .rst, .clear(perf_clear), .ev(perf_ev), .cnt(perf_cnt)
  );

endmodule
