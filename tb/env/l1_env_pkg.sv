// l1_env_pkg: verification environment for one l1_cache.
//   l1_env_cfg     run configuration (stimulus mix, memory timing)
//   l1_result      one checked request: the observed item, the model's
//                  prediction and the memory requests it caused (for coverage)
//   l1_scoreboard  wraps model_pkg::cache_model; per request it checks load data,
//                  hit latency, the exact memory traffic and the way (probe)
//   l1_coverage    functional coverage of checked requests
//   l1_env         CPU agent, line monitor, memory model, scoreboard, coverage

`include "uvm_macros.svh"

package l1_env_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;
  import mem_pkg::*;
  import model_pkg::*;
  import cpu_agent_pkg::*;
  import line_agent_pkg::*;

  class l1_env_cfg extends uvm_object;
    int unsigned n_req         = 3000;  // random requests after the directed phase
    int unsigned store_pct     = 40;
    int unsigned min_lat       = 1;
    int unsigned max_lat       = 10;
    int unsigned req_ready_pct = 70;

    `uvm_object_utils(l1_env_cfg)

    function new(string name = "l1_env_cfg");
      super.new(name);
    endfunction

    // if, not void'(): xsim warns when a system function's result is discarded.
    function void from_plusargs();
      if ($value$plusargs("N_REQ=%d",         n_req))         `uvm_info("CFG", "N_REQ from plusarg", UVM_LOW)
      if ($value$plusargs("STORE_PCT=%d",     store_pct))     `uvm_info("CFG", "STORE_PCT from plusarg", UVM_LOW)
      if ($value$plusargs("MIN_LAT=%d",       min_lat))       `uvm_info("CFG", "MIN_LAT from plusarg", UVM_LOW)
      if ($value$plusargs("MAX_LAT=%d",       max_lat))       `uvm_info("CFG", "MAX_LAT from plusarg", UVM_LOW)
      if ($value$plusargs("REQ_READY_PCT=%d", req_ready_pct)) `uvm_info("CFG", "REQ_READY_PCT from plusarg", UVM_LOW)
    endfunction

    function string convert2string();
      return $sformatf("WAYS=%0d n_req=%0d store_pct=%0d lat=[%0d,%0d] mem req_ready=%0d%%",
                       WAYS, n_req, store_pct, min_lat, max_lat, req_ready_pct);
    endfunction
  endclass

  // How a request was served.
  typedef enum {HIT, MISS_COLD, MISS_CLEAN, MISS_DIRTY} outcome_e;

  class l1_result extends uvm_object;
    cpu_item  item;
    access_t  pred;
    outcome_e outcome;
    line_item reqs[$];      // memory requests this request caused
    bit       prev_hit;     // previous request's outcome, for back-to-back coverage
    logic     prev_we;

    `uvm_object_utils(l1_result)

    function new(string name = "l1_result");
      super.new(name);
    endfunction
  endclass

  `uvm_analysis_imp_decl(_cpu)
  `uvm_analysis_imp_decl(_mem)

  class l1_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(l1_scoreboard)

    uvm_analysis_imp_cpu #(cpu_item,  l1_scoreboard) cpu_imp;
    uvm_analysis_imp_mem #(line_item, l1_scoreboard) mem_imp;
    uvm_analysis_port    #(l1_result)                result_ap;

    cache_model model;
    access_t    log[$];      // every prediction, in order (directed tests check it)
    line_item   seen[$];     // memory requests since the last CPU response
    bit         prev_hit;
    logic       prev_we;

    // Whole run
    int unsigned n_resp, tot_fill, tot_wb;
    // Current phase (cleared by clear_phase)
    int unsigned n_ld_hit, n_ld_miss, n_st_hit, n_st_miss;
    int unsigned n_cold, n_clean_evict, n_wb_ld, n_wb_st, n_b2b, n_wb_stall;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      cpu_imp   = new("cpu_imp", this);
      mem_imp   = new("mem_imp", this);
      result_ap = new("result_ap", this);
      model     = new();
    endfunction

    function void write_mem(line_item t);
      seen.push_back(t);
      if (t.cmd == BUS_WB) n_wb_stall += t.stall_cycles;
    endfunction

    local function string fmt_reqs(line_item q[$]);
      string s = "";
      foreach (q[i]) s = {s, (i != 0) ? ", " : "", q[i].convert2string()};
      return (q.size() == 0) ? "none" : s;
    endfunction

    // Called once per CPU response, in order. A miss's memory requests all
    // complete at least two edges before its response, and the next request's
    // start at least one edge after it, so seen[] holds exactly this request's.
    function void write_cpu(cpu_item t);
      l1_result r = l1_result::type_id::create("r");
      access_t  p = model.access(t.addr, t.we);
      line_item exp_reqs[$];
      string    what = t.convert2string();

      // Values: a load returns the architectural value (every earlier store).
      if (!t.we) begin
        word_t exp = model.load_value(t.addr);
        if (t.rdata !== exp)
          `uvm_error("DATA", $sformatf("%s: got 0x%08h, expected 0x%08h", what, t.rdata, exp))
      end else begin
        model.store(t.addr, t.wdata, t.strb);
      end

      if (p.hit && t.resp_cycle - t.accept_cycle != 1)
        `uvm_error("LATENCY", $sformatf("%s: hit answered after %0d cycles, expected 1",
                                        what, t.resp_cycle - t.accept_cycle))

      // White-box: the way the controller used.
      if (t.way !== p.way)
        `uvm_error("WAY", $sformatf("%s: %s way %0d, expected way %0d (LRU was %0d)", what,
                                    p.hit ? "hit in" : "filled", t.way, p.way, p.lru))

      // Traffic: exactly the predicted requests, in order.
      if (p.wb) begin
        line_item e = line_item::type_id::create("e");
        e.cmd = BUS_WB; e.addr = p.evict_addr; e.wdata = p.wb_data;
        exp_reqs.push_back(e);
      end
      if (p.fill) begin
        line_item e = line_item::type_id::create("e");
        e.cmd = p.fill_cmd; e.addr = p.fill_addr;
        exp_reqs.push_back(e);
      end
      if (seen.size() != exp_reqs.size()) begin
        `uvm_error("TRAFFIC", $sformatf("%s: expected memory requests [%s], saw [%s]",
                                        what, fmt_reqs(exp_reqs), fmt_reqs(seen)))
      end else begin
        foreach (exp_reqs[i]) begin
          if (seen[i].cmd != exp_reqs[i].cmd || seen[i].addr != exp_reqs[i].addr)
            `uvm_error("TRAFFIC", $sformatf("%s: expected memory requests [%s], saw [%s]",
                                            what, fmt_reqs(exp_reqs), fmt_reqs(seen)))
          else if (seen[i].cmd == BUS_WB && seen[i].wdata !== exp_reqs[i].wdata)
            `uvm_error("WB_DATA", $sformatf("%s: WriteBack of line 0x%0h has data 0x%064h, expected 0x%064h",
                                            what, seen[i].addr, seen[i].wdata, exp_reqs[i].wdata))
        end
      end

      // Statistics
      n_resp++;
      if (t.b2b) n_b2b++;
      if (p.hit) begin
        if (t.we) n_st_hit++; else n_ld_hit++;
      end else begin
        if (t.we) n_st_miss++; else n_ld_miss++;
        tot_fill++;
        if      (!p.evict) n_cold++;
        else if (!p.wb)    n_clean_evict++;
        else if (t.we)     n_wb_st++;
        else               n_wb_ld++;
        if (p.wb) tot_wb++;
      end

      // Publish for coverage
      r.item     = t;
      r.pred     = p;
      r.outcome  = p.hit ? HIT : !p.evict ? MISS_COLD : !p.wb ? MISS_CLEAN : MISS_DIRTY;
      r.reqs     = seen;
      r.prev_hit = prev_hit;
      r.prev_we  = prev_we;
      result_ap.write(r);

      log.push_back(p);
      seen.delete();
      prev_hit = p.hit;
      prev_we  = t.we;
    endfunction

    function void clear_phase();
      n_ld_hit = 0; n_ld_miss = 0; n_st_hit = 0; n_st_miss = 0;
      n_cold = 0; n_clean_evict = 0; n_wb_ld = 0; n_wb_st = 0; n_b2b = 0; n_wb_stall = 0;
    endfunction

    function void print_stats(string phase);
      $display("STATS %s: loads=%0d (hit %0d) stores=%0d (hit %0d) cold=%0d clean_evict=%0d dirty_evict=%0d (load %0d, store %0d) back_to_back=%0d wb_stall_cycles=%0d",
               phase, n_ld_hit + n_ld_miss, n_ld_hit, n_st_hit + n_st_miss, n_st_hit,
               n_cold, n_clean_evict, n_wb_ld + n_wb_st, n_wb_ld, n_wb_st, n_b2b, n_wb_stall);
    endfunction

    function void check_phase(uvm_phase phase);
      if (seen.size() != 0)
        `uvm_error("TRAFFIC", $sformatf("memory requests after the last response: [%s]", fmt_reqs(seen)))
    endfunction
  endclass

  class l1_coverage extends uvm_subscriber #(l1_result);
    `uvm_component_utils(l1_coverage)

    // Request type x outcome: hit, cold miss, clean victim, dirty victim.
    covergroup cg_access with function sample(logic we, outcome_e outcome);
      cp_we:      coverpoint we      { bins load = {0}; bins store = {1}; }
      cp_outcome: coverpoint outcome;
      x_access:   cross cp_we, cp_outcome;
    endgroup

    // Every non-zero strobe pattern, grouped by kind. Zero is illegal (a_strb_nonzero).
    covergroup cg_strb with function sample(strb_t s);
      coverpoint s {
        bins full           = {4'b1111};
        bins one_byte[]     = {4'b0001, 4'b0010, 4'b0100, 4'b1000};
        bins two_contig[]   = {4'b0011, 4'b0110, 4'b1100};
        bins three_contig[] = {4'b0111, 4'b1110};
        bins non_contig[]   = {4'b0101, 4'b1010, 4'b1001, 4'b1011, 4'b1101};
        illegal_bins zero   = {4'b0000};
      }
    endgroup

    // Back-to-back: a request accepted in the response cycle of a load/store
    // hit/miss. Sampled only for back-to-back requests.
    covergroup cg_b2b with function sample(logic prev_we, bit prev_hit, logic we);
      cp_prev_we:  coverpoint prev_we  { bins load = {0}; bins store = {1}; }
      cp_prev_hit: coverpoint prev_hit { bins miss = {0}; bins hit = {1}; }
      cp_we:       coverpoint we       { bins load = {0}; bins store = {1}; }
      x_b2b:       cross cp_prev_we, cp_prev_hit, cp_we;
    endgroup

    // Memory requests, and whether each waited for req_ready (backpressure).
    // The cache never sends BusUpgr without a peer.
    covergroup cg_mem with function sample(bus_cmd_e cmd, bit stalled);
      cp_cmd:     coverpoint cmd { bins rd = {BUS_RD}; bins rdx = {BUS_RDX}; bins wb = {BUS_WB};
                                   illegal_bins upgr = {BUS_UPGR}; }
      cp_stalled: coverpoint stalled { bins no = {0}; bins yes = {1}; }
      x_mem:      cross cp_cmd, cp_stalled;
    endgroup

    // Victim way x clean/dirty x the access that evicted it.
    covergroup cg_victim with function sample(way_t way, logic dirty, logic we);
      cp_way:   coverpoint way   { bins w[] = {[0:WAYS-1]}; }
      cp_dirty: coverpoint dirty { bins clean = {0}; bins dirty = {1}; }
      cp_we:    coverpoint we    { bins load = {0}; bins store = {1}; }
      x_victim: cross cp_way, cp_dirty, cp_we;
    endgroup

    // Hit way x the set's LRU bit before the hit.
    covergroup cg_lru_hit with function sample(way_t way, way_t lru);
      cp_way: coverpoint way { bins w[] = {[0:WAYS-1]}; }
      cp_lru: coverpoint lru { bins l[] = {[0:WAYS-1]}; }
      x_hit:  cross cp_way, cp_lru;
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_access  = new();
      cg_strb    = new();
      cg_b2b     = new();
      cg_mem     = new();
      cg_victim  = new();
      cg_lru_hit = new();
    endfunction

    function void write(l1_result t);
      cg_access.sample(t.item.we, t.outcome);
      if (t.item.we)    cg_strb.sample(t.item.strb);
      if (t.item.b2b)   cg_b2b.sample(t.prev_we, t.prev_hit, t.item.we);
      foreach (t.reqs[i]) cg_mem.sample(t.reqs[i].cmd, t.reqs[i].stall_cycles != 0);
      if (t.pred.evict) cg_victim.sample(t.pred.way, t.pred.wb, t.item.we);
      if (t.pred.hit)   cg_lru_hit.sample(t.pred.way, t.pred.lru);
    endfunction

    function void report_phase(uvm_phase phase);
      $display("STATS coverage: access=%0.1f%% strobe=%0.1f%% back_to_back=%0.1f%% mem=%0.1f%% victim=%0.1f%% (way %0.1f%%, dirty %0.1f%%) hit_lru=%0.1f%%",
               cg_access.x_access.get_coverage(), cg_strb.get_coverage(), cg_b2b.x_b2b.get_coverage(),
               cg_mem.x_mem.get_coverage(), cg_victim.x_victim.get_coverage(),
               cg_victim.cp_way.get_coverage(), cg_victim.cp_dirty.get_coverage(),
               cg_lru_hit.x_hit.get_coverage());
    endfunction
  endclass

  class l1_env extends uvm_env;
    `uvm_component_utils(l1_env)

    l1_env_cfg    cfg;
    cpu_agent     cpu;
    line_monitor  mem_mon;
    l1_scoreboard sb;
    l1_coverage   cov;
    mem_model     mem;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      virtual line_if lvif;
      if (!uvm_config_db #(l1_env_cfg)::get(this, "", "cfg", cfg))
        `uvm_fatal("NOCFG", "cfg not set")
      if (!uvm_config_db #(virtual line_if)::get(this, "", "line_vif", lvif))
        `uvm_fatal("NOVIF", "line_vif not set")
      cpu     = cpu_agent::type_id::create("cpu", this);
      mem_mon = line_monitor::type_id::create("mem_mon", this);
      sb      = l1_scoreboard::type_id::create("sb", this);
      cov     = l1_coverage::type_id::create("cov", this);
      mem     = new(lvif);
      mem.min_lat       = cfg.min_lat;
      mem.max_lat       = cfg.max_lat;
      mem.req_ready_pct = cfg.req_ready_pct;
    endfunction

    function void connect_phase(uvm_phase phase);
      cpu.mon.ap.connect(sb.cpu_imp);
      mem_mon.ap.connect(sb.mem_imp);
      sb.result_ap.connect(cov.analysis_export);
    endfunction

    task run_phase(uvm_phase phase);
      fork mem.run(); join_none
    endtask
  endclass

endpackage
