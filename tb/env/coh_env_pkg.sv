// coh_env_pkg: UVM environment for coherent_top (two caches, snoop bus, memory).
//   bus_item / bus_monitor  one item per completed bus transaction (bus_probe_if)
//   coh_scoreboard          one global data check for both CPUs, plus the
//                           WriteBack data check on the memory channel; keeps
//                           logs of bus and memory traffic for directed tests
//   coh_coverage            bus transactions: command x peer outcome, cache x command
//   coh_env                 one cpu_agent per cache, memory monitor, bus monitor,
//                           scoreboard, coverage and the memory model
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

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      cpu0_imp = new("cpu0_imp", this);
      cpu1_imp = new("cpu1_imp", this);
      mem_imp  = new("mem_imp", this);
      bus_imp  = new("bus_imp", this);
      model    = new();
    endfunction

    function void write_cpu0(cpu_item t); check_cpu(0, t); endfunction
    function void write_cpu1(cpu_item t); check_cpu(1, t); endfunction

    local function void check_cpu(int unsigned c, cpu_item t);
      n_resp[c]++;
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
      if (t.cmd == BUS_WB) begin
        line_t exp = model.line_value(t.addr);
        n_wb_checks++;
        if (t.wdata !== exp)
          `uvm_error("WB_DATA", $sformatf("WriteBack 0x%0h data\n  got      %h\n  expected %h", t.addr, t.wdata, exp))
      end
    endfunction

    function void write_bus(bus_item t);
      bus_log.push_back(t);
      n_bus[t.cmd]++;
      if (t.snp_dirty) n_peer_dirty++;
    endfunction

    function void clear_logs();
      bus_log.delete();
      mem_log.delete();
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

  class coh_env extends uvm_env;
    `uvm_component_utils(coh_env)

    l1_env_cfg     cfg;
    cpu_agent      cpu[N_CACHES];
    line_monitor   mem_mon;
    bus_monitor    bus_mon;
    coh_scoreboard sb;
    coh_coverage   cov;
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
  endclass

endpackage
