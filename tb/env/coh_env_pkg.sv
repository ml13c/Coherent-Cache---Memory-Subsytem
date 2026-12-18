// coh_env_pkg: UVM environment for coherent_top (two caches, snoop bus, memory).
//   bus_item / bus_monitor  one item per completed bus transaction (bus_probe_if)
//   coh_scoreboard          one global data check for both CPUs, plus the
//                           WriteBack data check on the memory channel; keeps
//                           logs of bus and memory traffic for directed tests
//   coh_coverage            bus transactions: command x peer outcome, cache x command
//   coh_state_cov           per-cache MESI events from coh_probe_if: CPU transitions
//                           (checked legal), snoop command x state, evictions, races;
//                           keeps a race log for directed tests
//   coh_perf_monitor        samples the performance counters every cycle and models
//                           the cycle counter (rst and clear reset it)
//   coh_env                 one cpu_agent per cache, memory monitor, bus monitor,
//                           scoreboard, both coverage components, the performance
//                           monitor and the memory model. check_perf() compares
//                           every counter with the testbench's own count.
//
// Performance counter check. The scoreboard counts each event from the monitors:
// loads and stores from the CPU monitors, wait cycles as response cycle - accept
// cycle - 1 per access (a hit waits 0), fills, upgrades, WriteBacks, invalidations
// and supplied lines from the bus monitor, memory reads and writes from the line
// monitor. The bus monitor counts busy cycles. check_perf() runs only while
// everything is idle, so an event can never straddle a clear or a check.
//
// Global data check. Every access has a commit cycle: a hit commits in its accept
// cycle, a miss or upgrade in the cycle its fill or upgrade writes the line. Both
// are exactly one cycle before the CPU response, so processing responses in the
// order they arrive processes accesses in commit order. Loads must return the
// architectural value (all earlier stores from either CPU, byte by byte); stores
// update it. Two responses in the same cycle commute: SWMR forbids a store and
// another access to the same line committing in the same cycle.

`include "uvm_macros.svh"

package coh_env_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;
  import mem_pkg::*;
  import model_pkg::*;
  import cpu_agent_pkg::*;
  import line_agent_pkg::*;
  import l1_env_pkg::l1_env_cfg;

  class bus_item extends uvm_sequence_item;
    cache_id_t  src;
    bus_cmd_e   cmd;
    line_addr_t addr;
    bit         snp_hit;
    bit         snp_dirty;

    `uvm_object_utils(bus_item)

    function new(string name = "bus_item");
      super.new(name);
    endfunction

    function string convert2string();
      return $sformatf("C%0d %s 0x%0h%s", src, cmd.name(), addr,
                       cmd == BUS_WB ? "" : $sformatf(" peer hit=%0b dirty=%0b", snp_hit, snp_dirty));
    endfunction
  endclass

  class bus_monitor extends uvm_monitor;
    `uvm_component_utils(bus_monitor)

    uvm_analysis_port #(bus_item) ap;
    virtual bus_probe_if vif;
    perf_t               n_busy = '0;  // busy cycles since the last clear_busy()

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual bus_probe_if)::get(this, "", "bus_vif", vif))
        `uvm_fatal("NOVIF", "bus_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      forever begin
        @(vif.mon_cb);
        if (vif.mon_cb.busy === 1'b1) n_busy++;
        if (vif.mon_cb.done === 1'b1) begin
          bus_item t = bus_item::type_id::create("t");
          t.src       = vif.mon_cb.owner;
          t.cmd       = vif.mon_cb.cmd;
          t.addr      = vif.mon_cb.addr;
          t.snp_hit   = vif.mon_cb.snp_hit;
          t.snp_dirty = vif.mon_cb.snp_dirty;
          ap.write(t);
        end
      end
    endtask

    function void clear_busy();
      n_busy = '0;
    endfunction
  endclass

  `uvm_analysis_imp_decl(_cpu0)
  `uvm_analysis_imp_decl(_cpu1)
  `uvm_analysis_imp_decl(_mem)
  `uvm_analysis_imp_decl(_bus)

  class coh_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(coh_scoreboard)

    uvm_analysis_imp_cpu0 #(cpu_item,  coh_scoreboard) cpu0_imp;
    uvm_analysis_imp_cpu1 #(cpu_item,  coh_scoreboard) cpu1_imp;
    uvm_analysis_imp_mem  #(line_item, coh_scoreboard) mem_imp;
    uvm_analysis_imp_bus  #(bus_item,  coh_scoreboard) bus_imp;

    cache_model model;  // only its architectural memory (load_value/store/line_value)

    // Traffic logs since the last clear_logs(), for directed tests
    bus_item  bus_log[$];
    line_item mem_log[$];

    // Statistics
    int unsigned n_resp   [N_CACHES];
    int unsigned n_loads  [N_CACHES];
    int unsigned n_stores [N_CACHES];
    int unsigned n_bus    [bus_cmd_e];
    int unsigned n_mem    [bus_cmd_e];
    int unsigned n_peer_dirty;  // transactions served by the peer's M line
    int unsigned n_data_checks;
    int unsigned n_wb_checks;

    // Expected performance counters (cycles and bus busy are counted elsewhere)
    perf_t exp_perf [N_PERF];

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      cpu0_imp = new("cpu0_imp", this);
      cpu1_imp = new("cpu1_imp", this);
      mem_imp  = new("mem_imp", this);
      bus_imp  = new("bus_imp", this);
      model    = new();
      clear_perf();
    endfunction

    function void write_cpu0(cpu_item t); check_cpu(0, t); endfunction
    function void write_cpu1(cpu_item t); check_cpu(1, t); endfunction

    local function void check_cpu(int unsigned c, cpu_item t);
      n_resp[c]++;
      exp_perf[perf_cache_idx(c, t.we ? PERF_STORE : PERF_LOAD)]++;
      exp_perf[perf_cache_idx(c, PERF_WAIT)] += perf_t'(t.resp_cycle - t.accept_cycle - 1);
      if (t.we) begin
        n_stores[c]++;
        model.store(t.addr, t.wdata, t.strb);
      end else begin
        word_t exp = model.load_value(t.addr);
        n_loads[c]++;
        n_data_checks++;
        if (t.rdata !== exp)
          `uvm_error("DATA", $sformatf("CPU%0d %s returned 0x%08h, expected 0x%08h (accepted cycle %0d, answered %0d)",
                                       c, t.convert2string(), t.rdata, exp, t.accept_cycle, t.resp_cycle))
      end
    endfunction

    // A WriteBack (from an evicting cache, or from the bus after a BusRd hit a
    // Modified peer) must carry the line's architectural value.
    function void write_mem(line_item t);
      mem_log.push_back(t);
      n_mem[t.cmd]++;
      exp_perf[perf_sys_idx(t.cmd == BUS_WB ? PERF_MEM_WR : PERF_MEM_RD)]++;
      if (t.cmd == BUS_WB) begin
        line_t exp = model.line_value(t.addr);
        n_wb_checks++;
        if (t.wdata !== exp)
          `uvm_error("WB_DATA", $sformatf("WriteBack 0x%0h data\n  got      %h\n  expected %h", t.addr, t.wdata, exp))
      end
    endfunction

    function void write_bus(bus_item t);
      int unsigned peer = N_CACHES - 1 - t.src;
      bus_log.push_back(t);
      n_bus[t.cmd]++;
      if (t.snp_dirty) n_peer_dirty++;
      unique case (t.cmd)
        BUS_RD, BUS_RDX: exp_perf[perf_cache_idx(t.src, PERF_FILL)]++;
        BUS_UPGR:        exp_perf[perf_cache_idx(t.src, PERF_UPGR)]++;
        BUS_WB:          exp_perf[perf_cache_idx(t.src, PERF_WB)]++;
      endcase
      if (t.cmd != BUS_RD && t.cmd != BUS_WB && t.snp_hit) exp_perf[perf_cache_idx(peer, PERF_INVAL)]++;
      if (t.snp_dirty) exp_perf[perf_cache_idx(peer, PERF_SUPPLY)]++;
    endfunction

    function void clear_logs();
      bus_log.delete();
      mem_log.delete();
    endfunction

    function void clear_perf();
      foreach (exp_perf[i]) exp_perf[i] = '0;
    endfunction

    function void print_stats();
      $display("STATS cpu: C0 loads=%0d stores=%0d, C1 loads=%0d stores=%0d, data checks=%0d",
               n_loads[0], n_stores[0], n_loads[1], n_stores[1], n_data_checks);
      $display("STATS bus: BusRd=%0d BusRdX=%0d BusUpgr=%0d WriteBack=%0d, served by M peer=%0d",
               cnt(n_bus, BUS_RD), cnt(n_bus, BUS_RDX), cnt(n_bus, BUS_UPGR), cnt(n_bus, BUS_WB), n_peer_dirty);
      $display("STATS mem: reads=%0d writebacks=%0d (all checked: %0d)",
               cnt(n_mem, BUS_RD) + cnt(n_mem, BUS_RDX), cnt(n_mem, BUS_WB), n_wb_checks);
    endfunction

    local function int unsigned cnt(int unsigned a[bus_cmd_e], bus_cmd_e c);
      return a.exists(c) ? a[c] : 0;
    endfunction
  endclass

  // What the peer had when the transaction snooped it.
  typedef enum {PEER_MISS, PEER_CLEAN, PEER_DIRTY} peer_e;

  class coh_coverage extends uvm_subscriber #(bus_item);
    `uvm_component_utils(coh_coverage)

    covergroup cg_bus with function sample(cache_id_t src, bus_cmd_e cmd, peer_e peer);
      cp_src:  coverpoint src;
      cp_cmd:  coverpoint cmd;
      cp_peer: coverpoint peer;
      // Every command from every cache
      x_src_cmd: cross cp_src, cp_cmd;
      // Every snooped command with every peer outcome. A WriteBack is not snooped;
      // a BusUpgr requester holds S, so the peer cannot be M.
      x_cmd_peer: cross cp_cmd, cp_peer {
        ignore_bins wb      = binsof(cp_cmd) intersect {BUS_WB};
        ignore_bins upgr_m  = binsof(cp_cmd) intersect {BUS_UPGR} && binsof(cp_peer) intersect {PEER_DIRTY};
      }
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_bus = new();
    endfunction

    function void write(bus_item t);
      peer_e p = t.snp_dirty ? PEER_DIRTY : t.snp_hit ? PEER_CLEAN : PEER_MISS;
      cg_bus.sample(t.src, t.cmd, p);
    endfunction

    function void report_phase(uvm_phase phase);
      $display("STATS coverage: bus=%.1f%% (cache x cmd %.1f%%, cmd x peer %.1f%%)",
               cg_bus.get_coverage(), cg_bus.x_src_cmd.get_coverage(), cg_bus.x_cmd_peer.get_coverage());
    endfunction
  endclass

  // CPU transitions, named. Loads hit in S/E/M and keep the state; a load miss
  // fills E or S. Stores end in M: from I (BusRdX), S (BusUpgr), E (silent), M.
  typedef enum {LD_I_E, LD_I_S, LD_S, LD_E, LD_M, ST_I_M, ST_S_M, ST_E_M, ST_M} cpu_tr_e;
  typedef enum {RACE_UPGR, RACE_WB_TO_S, RACE_WB_TO_I} race_e;

  typedef struct {
    cache_id_t c;
    race_e     kind;
  } race_ev_t;

  class coh_state_cov extends uvm_component;
    `uvm_component_utils(coh_state_cov)

    virtual coh_probe_if vif[N_CACHES];

    race_ev_t    race_log[$];        // since the last clear_logs(), for directed tests
    int unsigned n_race[race_e];
    int unsigned n_cpu_ev, n_snp_ev, n_evict_ev;

    covergroup cg_cpu with function sample(cache_id_t c, cpu_tr_e tr);
      cp_cache: coverpoint c;
      cp_tr:    coverpoint tr;
      x_cache_tr: cross cp_cache, cp_tr;
    endgroup

    // A BusUpgr requester holds S, so the snooped line cannot be E or M.
    covergroup cg_snoop with function sample(cache_id_t c, bus_cmd_e cmd, mesi_e st);
      cp_cache: coverpoint c;
      cp_cmd:   coverpoint cmd { bins rd = {BUS_RD}; bins rdx = {BUS_RDX}; bins upgr = {BUS_UPGR}; }
      cp_state: coverpoint st;
      x_cache_cmd_state: cross cp_cache, cp_cmd, cp_state {
        ignore_bins upgr_owner = binsof(cp_cmd.upgr) && binsof(cp_state) intersect {MESI_E, MESI_M};
      }
    endgroup

    covergroup cg_evict with function sample(cache_id_t c, mesi_e st);
      cp_cache: coverpoint c;
      cp_state: coverpoint st { bins s = {MESI_S}; bins e = {MESI_E}; bins m = {MESI_M}; }
      x_cache_state: cross cp_cache, cp_state;
    endgroup

    covergroup cg_race with function sample(cache_id_t c, race_e kind);
      cp_cache: coverpoint c;
      cp_kind:  coverpoint kind;
      x_cache_kind: cross cp_cache, cp_kind;
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_cpu   = new();
      cg_snoop = new();
      cg_evict = new();
      cg_race  = new();
    endfunction

    function void build_phase(uvm_phase phase);
      foreach (vif[i])
        if (!uvm_config_db #(virtual coh_probe_if)::get(this, "", $sformatf("coh_probe_vif%0d", i), vif[i]))
          `uvm_fatal("NOVIF", $sformatf("coh_probe_vif%0d not set", i))
    endfunction

    // One process per cache: each waits on its own interface's clocking block.
    task run_phase(uvm_phase phase);
      for (int i = 0; i < N_CACHES; i++)
        fork
          automatic int c = i;
          watch(cache_id_t'(c));
        join_none
    endtask

    local task watch(cache_id_t c);
      virtual coh_probe_if v = vif[c];
      forever begin
        @(v.mon_cb);
        if (v.mon_cb.cpu_ev === 1'b1) on_cpu(c, v.mon_cb.cpu_we, v.mon_cb.cpu_from, v.mon_cb.cpu_to);
        if (v.mon_cb.snp_ev === 1'b1) begin
          n_snp_ev++;
          cg_snoop.sample(c, v.mon_cb.snp_cmd, v.mon_cb.snp_state);
        end
        if (v.mon_cb.evict_ev === 1'b1) begin
          n_evict_ev++;
          cg_evict.sample(c, v.mon_cb.evict_state);
        end
        if (v.mon_cb.race_upgr === 1'b1) on_race(c, RACE_UPGR);
        if (v.mon_cb.race_wb === 1'b1)
          on_race(c, v.mon_cb.race_wb_state == MESI_S ? RACE_WB_TO_S : RACE_WB_TO_I);
      end
    endtask

    local function void on_cpu(cache_id_t c, logic we, mesi_e from, mesi_e to);
      cpu_tr_e tr;
      bit      ok = 1'b1;
      n_cpu_ev++;
      if (!we)
        unique case ({from, to})
          {MESI_I, MESI_E}: tr = LD_I_E;
          {MESI_I, MESI_S}: tr = LD_I_S;
          {MESI_S, MESI_S}: tr = LD_S;
          {MESI_E, MESI_E}: tr = LD_E;
          {MESI_M, MESI_M}: tr = LD_M;
          default:          ok = 1'b0;
        endcase
      else if (to != MESI_M) ok = 1'b0;
      else
        unique case (from)
          MESI_I: tr = ST_I_M;
          MESI_S: tr = ST_S_M;
          MESI_E: tr = ST_E_M;
          MESI_M: tr = ST_M;
        endcase
      if (!ok)
        `uvm_error("TRANS", $sformatf("cache %0d: illegal %s transition %s -> %s",
                                      c, we ? "store" : "load", from.name(), to.name()))
      else cg_cpu.sample(c, tr);
    endfunction

    local function void on_race(cache_id_t c, race_e kind);
      race_log.push_back('{c, kind});
      n_race[kind]++;
      cg_race.sample(c, kind);
    endfunction

    function void clear_logs();
      race_log.delete();
    endfunction

    function void report_phase(uvm_phase phase);
      $display("STATS coverage: cpu transitions=%.1f%% snoops=%.1f%% evictions=%.1f%% races=%.1f%%",
               cg_cpu.x_cache_tr.get_coverage(), cg_snoop.x_cache_cmd_state.get_coverage(),
               cg_evict.x_cache_state.get_coverage(), cg_race.x_cache_kind.get_coverage());
      $display("STATS events: cpu=%0d snoop=%0d evict=%0d, races: upgrade lost=%0d, WB skipped to S=%0d, to I=%0d",
               n_cpu_ev, n_snp_ev, n_evict_ev, cnt(RACE_UPGR), cnt(RACE_WB_TO_S), cnt(RACE_WB_TO_I));
    endfunction

    local function int unsigned cnt(race_e k);
      return n_race.exists(k) ? n_race[k] : 0;
    endfunction
  endclass

  class coh_perf_monitor extends uvm_component;
    `uvm_component_utils(coh_perf_monitor)

    virtual perf_if vif;
    perf_t          cnt [N_PERF];  // counters as sampled at the last edge
    perf_t          exp_cycles;    // the cycle counter's value at the last edge
    local perf_t    cycles = '0;   // model: value after the last edge

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db #(virtual perf_if)::get(this, "", "perf_vif", vif))
        `uvm_fatal("NOVIF", "perf_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      forever begin
        @(vif.mon_cb);
        cnt        = vif.mon_cb.cnt;
        exp_cycles = cycles;
        if (vif.mon_cb.rst === 1'b1 || vif.mon_cb.clear === 1'b1) cycles = '0;
        else                                                      cycles++;
      end
    endtask
  endclass

  class coh_env extends uvm_env;
    `uvm_component_utils(coh_env)

    l1_env_cfg     cfg;
    cpu_agent      cpu[N_CACHES];
    line_monitor   mem_mon;
    bus_monitor    bus_mon;
    coh_scoreboard sb;
    coh_coverage   cov;
    coh_state_cov  scov;
    coh_perf_monitor pmon;
    mem_model      mem;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      virtual line_if lvif;
      if (!uvm_config_db #(l1_env_cfg)::get(this, "", "cfg", cfg))
        `uvm_fatal("NOCFG", "cfg not set")
      if (!uvm_config_db #(virtual line_if)::get(this, "", "line_vif", lvif))
        `uvm_fatal("NOVIF", "line_vif not set")
      foreach (cpu[i]) cpu[i] = cpu_agent::type_id::create($sformatf("cpu%0d", i), this);
      mem_mon = line_monitor::type_id::create("mem_mon", this);
      bus_mon = bus_monitor::type_id::create("bus_mon", this);
      sb      = coh_scoreboard::type_id::create("sb", this);
      cov     = coh_coverage::type_id::create("cov", this);
      scov    = coh_state_cov::type_id::create("scov", this);
      pmon    = coh_perf_monitor::type_id::create("pmon", this);
      mem     = new(lvif);
      mem.min_lat       = cfg.min_lat;
      mem.max_lat       = cfg.max_lat;
      mem.req_ready_pct = cfg.req_ready_pct;
    endfunction

    function void connect_phase(uvm_phase phase);
      cpu[0].mon.ap.connect(sb.cpu0_imp);
      cpu[1].mon.ap.connect(sb.cpu1_imp);
      mem_mon.ap.connect(sb.mem_imp);
      bus_mon.ap.connect(sb.bus_imp);
      bus_mon.ap.connect(cov.analysis_export);
    endfunction

    task run_phase(uvm_phase phase);
      fork mem.run(); join_none
    endtask

    // Start counting from zero: call in the cycle the DUT's counters are cleared,
    // with everything idle.
    function void clear_perf();
      sb.clear_perf();
      bus_mon.clear_busy();
    endfunction

    // Compare every counter with the testbench's count. Call only while idle, at
    // least one cycle after the last event. Returns the DUT's counters.
    function void check_perf(string what, output perf_t got [N_PERF]);
      perf_t exp [N_PERF] = sb.exp_perf;
      int unsigned n_bad;
      exp[perf_sys_idx(PERF_CYCLES)]   = pmon.exp_cycles;
      exp[perf_sys_idx(PERF_BUS_BUSY)] = bus_mon.n_busy;
      got = pmon.cnt;
      foreach (exp[i])
        if (got[i] !== exp[i]) begin
          n_bad++;
          `uvm_error("PERF", $sformatf("%s: counter %s is %0d, expected %0d", what, perf_name(i), got[i], exp[i]))
        end
      $display("PERF %s: %0d counters checked, %0d mismatches", what, N_PERF, n_bad);
    endfunction
  endclass

  function automatic string perf_name(int unsigned i);
    string k[N_PERF_CACHE] = '{"load", "store", "fill", "upgrade", "writeback", "inval", "supply", "wait"};
    string g[N_PERF_SYS]   = '{"cycles", "bus_busy", "mem_rd", "mem_wr"};
    if (i < N_CACHES * N_PERF_CACHE) return $sformatf("C%0d.%s", i / N_PERF_CACHE, k[i % N_PERF_CACHE]);
    return g[i - N_CACHES * N_PERF_CACHE];
  endfunction

endpackage
