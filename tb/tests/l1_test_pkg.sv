// l1_test_pkg: tests for one L1.
//   l1_base_test  builds the environment from plusargs, runs run_seqs(), waits
//                 for the last response, checks that the run reached what it
//                 claims (check_phase) and prints TEST PASSED / TEST FAILED.
//   l1_test       directed sequences (checked against fixed per-WAYS lists, which
//                 validates the reference model itself), then N_REQ random
//                 requests. N_REQ=0 runs the directed part only.
// Plusargs: +UVM_TESTNAME= +N_REQ= +STORE_PCT= +MIN_LAT= +MAX_LAT= +REQ_READY_PCT=

`include "uvm_macros.svh"

package l1_test_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;
  import model_pkg::*;
  import l1_env_pkg::*;
  import l1_seq_pkg::*;

  class l1_base_test extends uvm_test;
    `uvm_component_utils(l1_base_test)

    l1_env_cfg   cfg;
    l1_env       env;
    bit          random_ran;            // the random phase ran: its requirements apply
    int unsigned dirty_after_directed;  // dirty lines left before the random phase

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      cfg = l1_env_cfg::type_id::create("cfg");
      cfg.from_plusargs();
      uvm_config_db #(l1_env_cfg)::set(this, "env", "cfg", cfg);
      env = l1_env::type_id::create("env", this);
    endfunction

    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      $display("CONFIG: %s", cfg.convert2string());
      run_seqs();
      env.cpu.mon.wait_idle();
      phase.drop_objection(this);
    endtask

    virtual task run_seqs();
    endtask

    protected function void require(bit cond, string what);
      if (!cond) `uvm_error("REACHED", {"Not reached: ", what})
    endfunction

    function void check_phase(uvm_phase phase);
      l1_scoreboard sb  = env.sb;
      l1_coverage   cov = env.cov;

      // Whole run
      require(sb.n_resp == env.cpu.drv.n_driven, "every request answered");
      require(env.mem.n_reads == sb.tot_fill,    "one memory read per miss");
      require(env.mem.n_writes == sb.tot_wb,     "one memory write per dirty eviction");
      require(cov.cg_victim.cp_way.get_coverage() == 100.0, "eviction from every way");
      require(cov.cg_lru_hit.x_hit.get_coverage() == 100.0, "hit in every way with every LRU value");
      if (!random_ran) return;

      // Random phase (statistics cleared after the directed phase)
      require(sb.n_cold > 0,                               "cold miss");
      require(sb.n_clean_evict + sb.n_wb_ld + sb.n_wb_st > 0, "eviction miss");
      require(sb.n_b2b > 0,                                "back-to-back request");
      if (cfg.store_pct < 100) begin
        require(sb.n_ld_hit > 0,                           "load hit");
        require(sb.n_ld_miss > 0,                          "load miss");
      end
      if (cfg.store_pct > 0) begin
        require(sb.n_st_hit > 0,                           "store hit");
        require(sb.n_st_miss > 0,                          "store miss");
        require(sb.n_wb_st > 0,                            "dirty eviction by a store miss");
        require(cov.cg_strb.get_coverage() == 100.0,       "every strobe pattern");
        require(cov.cg_victim.cp_dirty.get_coverage() == 100.0, "clean and dirty evictions");
        if (cfg.req_ready_pct < 100)
          require(sb.n_wb_stall > 0,                       "WriteBack held by backpressure");
      end
      if (cfg.store_pct > 0 && cfg.store_pct < 100) begin
        require(sb.n_wb_ld > 0,                            "dirty eviction by a load miss");
        require(sb.n_clean_evict > 0,                      "clean eviction");
        require(cov.cg_access.x_access.get_coverage() == 100.0, "every request type x outcome");
        require(cov.cg_victim.x_victim.get_coverage() == 100.0, "every victim way x clean/dirty x load/store");
        require(cov.cg_b2b.x_b2b.get_coverage() == 100.0,       "back-to-back after every load/store hit/miss");
        if (cfg.req_ready_pct < 100)
          require(cov.cg_mem.x_mem.get_coverage() == 100.0,     "every memory command with and without backpressure");
      end
      // Without random stores, only lines the directed phase left dirty can be
      // written back (at WAYS=2 it leaves some; at WAYS=1 none).
      if (cfg.store_pct == 0)
        require(sb.n_wb_ld + sb.n_wb_st <= dirty_after_directed,
                $sformatf("no WriteBack beyond the %0d dirty lines left by the directed phase",
                          dirty_after_directed));
    endfunction

    function void report_phase(uvm_phase phase);
      uvm_report_server rs = uvm_report_server::get_server();
      int unsigned n_err = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);

      if (random_ran) env.sb.print_stats("random");
      $display("STATS run: requests=%0d fills=%0d writebacks=%0d mem_reads=%0d mem_writes=%0d",
               env.sb.n_resp, env.sb.tot_fill, env.sb.tot_wb, env.mem.n_reads, env.mem.n_writes);
      if (n_err == 0) $display("TEST PASSED: %s", get_type_name());
      else            $display("TEST FAILED: %s, %0d UVM errors", get_type_name(), n_err);
    endfunction
  endclass

  class l1_test extends l1_base_test;
    `uvm_component_utils(l1_test)

    // Expected per directed access, one list per WAYS.
    //                     l1_conflict_seq: loads     stores                              l1_lru_seq
    local logic exp_hits_w1[] = '{0, 1, 1, 0, 0, 1, 1, 1,   1, 1, 0, 0, 1, 1, 0, 0, 1,   0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1, 0};
    local logic exp_wbs_w1[]  = '{0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 1, 0, 0, 0, 1, 1, 0,   0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1};
    local logic exp_hits_w2[] = '{0, 1, 1, 0, 1, 1, 1, 1,   1, 1, 1, 1, 1, 1, 1, 1, 1,   0, 0, 1, 0, 1, 0, 1, 1, 1, 0, 0, 1, 0};
    local logic exp_wbs_w2[]  = '{0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 0, 0, 0, 0, 0, 0, 0,   0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0};
    local int   exp_ways_w2[] = '{0, 0, 0, 1, 0, 0, 0, 0,   0, 0, 1, 0, 0, 0, 1, 0, 0,   0, 1, 0, 1, 0, 1, 1, 0, 0, 1, 0, 0, 1};

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_seqs();
      l1_conflict_seq conflict = l1_conflict_seq::type_id::create("conflict");
      l1_lru_seq      lru      = l1_lru_seq::type_id::create("lru");

      conflict.start(env.cpu.sqr);
      lru.start(env.cpu.sqr);
      env.cpu.mon.wait_idle();
      check_directed();
      env.sb.print_stats("directed");
      dirty_after_directed = env.sb.model.n_dirty();
      env.sb.clear_phase();

      if (cfg.n_req > 0) begin
        l1_rand_seq rnd = l1_rand_seq::type_id::create("rnd");
        rnd.n_req     = cfg.n_req;
        rnd.store_pct = cfg.store_pct;
        rnd.start(env.cpu.sqr);
        random_ran = 1'b1;
      end
    endtask

    // The model's predictions for the directed sequences against hand-derived lists.
    local function void check_directed();
      logic exp_hits[];
      logic exp_wbs[];
      int   exp_ways[];

      if (WAYS == 1) begin
        exp_hits = exp_hits_w1;
        exp_wbs  = exp_wbs_w1;
        exp_ways = new[exp_hits_w1.size()];  // all way 0
      end else begin
        exp_hits = exp_hits_w2;
        exp_wbs  = exp_wbs_w2;
        exp_ways = exp_ways_w2;
      end
      if (env.sb.log.size() != exp_hits.size()) begin
        `uvm_error("DIRECTED", $sformatf("%0d accesses logged, expected %0d", env.sb.log.size(), exp_hits.size()))
        return;
      end
      foreach (exp_hits[i]) begin
        access_t p = env.sb.log[i];
        if (p.hit !== exp_hits[i])
          `uvm_error("DIRECTED", $sformatf("access %0d: model predicted hit=%b, expected %b", i, p.hit, exp_hits[i]))
        if (p.wb !== exp_wbs[i])
          `uvm_error("DIRECTED", $sformatf("access %0d: model predicted WriteBack=%b, expected %b", i, p.wb, exp_wbs[i]))
        if (p.way !== way_t'(exp_ways[i]))
          `uvm_error("DIRECTED", $sformatf("access %0d: model predicted way %0d, expected %0d", i, p.way, exp_ways[i]))
      end
    endfunction
  endclass

endpackage
