// coh_test_pkg: sequences and tests for coherent_top.
//   coh_addr_pool    addresses shared by both CPUs' random sequences
//   coh_rand_seq     random accesses for one CPU from the pool
//   coh_stress_vseq  virtual sequence: one coh_rand_seq per CPU, running at once
//   coh_base_test    builds the environment, runs run_seqs(), waits for both CPUs,
//                    prints statistics and TEST PASSED / TEST FAILED.
//   coh_loop_seq     one CPU: N_ITER times, load a word then store it
//   coh_test         directed scenarios, then N_REQ random requests per CPU
//                    (N_REQ=0: directed only). The performance counters are
//                    checked after each phase.
//   coh_perf_test    false-sharing demo: both CPUs run coh_loop_seq on private
//                    lines, on two words of one line (false sharing) and on one
//                    word (true sharing); counters checked and compared per mode.
//
// Directed scenarios. Each step is one access on one
//                  CPU, run alone (the previous one has finished). After each step
//                  the test compares, exactly and in order: the bus transactions
//                  (owner, command, line, peer hit/dirty), the memory commands, and
//                  the state of the named lines in both caches, and the races seen
//                  by coh_probe_if. Every load is also checked by the scoreboard's
//                  global data model. Race steps run two accesses, the second on
//                  the other CPU one cycle later, so it is accepted (and has made
//                  its decision) before the first one's snoop reaches it.
// Plusargs: +UVM_TESTNAME= +N_REQ= +STORE_PCT= +N_ITER= +MIN_LAT= +MAX_LAT= +REQ_READY_PCT=

`include "uvm_macros.svh"

package coh_test_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;
  import cpu_agent_pkg::*;
  import line_agent_pkg::*;
  import l1_env_pkg::l1_env_cfg;
  import l1_seq_pkg::l1_base_seq;
  import coh_env_pkg::*;

  // One access, waiting for its response.
  class coh_op_seq extends l1_base_seq;
    `uvm_object_utils(coh_op_seq)

    logic  we;
    addr_t addr;
    word_t wdata;
    strb_t strb;

    function new(string name = "coh_op_seq");
      super.new(name);
    endfunction

    task body();
      send(addr, we, wdata, strb, 1'b1);
    endtask
  endclass

  // Addresses for the random phase, drawn once and shared by both CPUs.
  class coh_addr_pool extends uvm_object;
    `uvm_object_utils(coh_addr_pool)

    localparam int unsigned N_HOT  = 4;         // true sharing: both CPUs, any word
    localparam int unsigned N_CONF = WAYS + 2;  // one set, more lines than ways
    localparam int unsigned N_PRIV = 8;         // per CPU, never touched by the peer

    line_addr_t hot[N_HOT];
    line_addr_t fs_line;                        // false sharing: CPU c uses words 4c..4c+3
    line_addr_t conf[N_CONF];
    line_addr_t priv[N_CACHES][N_PRIV];

    function new(string name = "coh_addr_pool");
      super.new(name);
    endfunction

    // Distinct lines: tags from one random base, a different tag for each use.
    function void draw();
      tag_t   t = tag_t'($urandom());
      index_t cset = index_t'($urandom());
      int unsigned k = 0;
      foreach (hot[i])  hot[i]  = make_line_addr(t + tag_t'(k++), index_t'($urandom()));
      fs_line = make_line_addr(t + tag_t'(k++), index_t'($urandom()));
      foreach (conf[i]) conf[i] = make_line_addr(t + tag_t'(k++), cset);
      foreach (priv[c, i]) priv[c][i] = make_line_addr(t + tag_t'(k++), index_t'($urandom()));
    endfunction
  endclass

  // Random accesses for CPU c. Modes: hot shared lines (35%), the false-sharing
  // line (15%), the conflict set (20%: evictions, dirty victims, races), private
  // lines (15%), uniform (15%). Strobes, data and back-to-back issue are random.
  class coh_rand_seq extends l1_base_seq;
    `uvm_object_utils(coh_rand_seq)

    coh_addr_pool pool;
    cache_id_t    c;
    int unsigned  n_req     = 3000;
    int unsigned  store_pct = 40;

    function new(string name = "coh_rand_seq");
      super.new(name);
    endfunction

    local function addr_t word_addr(line_addr_t la, int unsigned w);
      return {la, word_off_t'(w), {BYTE_OFF_W{1'b0}}};
    endfunction

    local function addr_t next_addr();
      int unsigned mode = $urandom_range(99);
      if (mode < 35) return word_addr(pool.hot[$urandom_range(pool.N_HOT - 1)], $urandom());
      if (mode < 50) return word_addr(pool.fs_line, 4 * c + $urandom_range(3));
      if (mode < 70) return word_addr(pool.conf[$urandom_range(pool.N_CONF - 1)], $urandom());
      if (mode < 85) return word_addr(pool.priv[c][$urandom_range(pool.N_PRIV - 1)], $urandom());
      return {$urandom() >> BYTE_OFF_W, {BYTE_OFF_W{1'b0}}};
    endfunction

    task body();
      for (int unsigned n = 0; n < n_req; n++) begin
        cpu_item t = cpu_item::type_id::create("t");
        addr_t   a = next_addr();
        logic    w = ($urandom_range(99) < store_pct);
        start_item(t);
        if (!t.randomize() with { addr == local::a; we == local::w; })
          `uvm_fatal("RAND", "cpu_item randomize failed")
        finish_item(t);
      end
    endtask
  endclass

  // One CPU: N_ITER times, load a word and store it (a counter update).
  class coh_loop_seq extends l1_base_seq;
    `uvm_object_utils(coh_loop_seq)

    addr_t       addr;
    int unsigned n_iter = 100;
    cache_id_t   c;

    function new(string name = "coh_loop_seq");
      super.new(name);
    endfunction

    task body();
      for (int unsigned i = 0; i < n_iter; i++) begin
        load(addr);
        store(addr, {8'(c), 24'(i)}, '1);
      end
    endtask
  endclass

  // Both CPUs at once, on one shared address pool.
  class coh_stress_vseq extends uvm_sequence;
    `uvm_object_utils(coh_stress_vseq)

    cpu_sequencer sqr[N_CACHES];
    int unsigned n_req     = 3000;
    int unsigned store_pct = 40;

    function new(string name = "coh_stress_vseq");
      super.new(name);
    endfunction

    task body();
      coh_addr_pool pool = coh_addr_pool::type_id::create("pool");
      coh_rand_seq  seq[N_CACHES];
      pool.draw();
      foreach (seq[i]) begin
        seq[i] = coh_rand_seq::type_id::create($sformatf("rand%0d", i));
        seq[i].pool      = pool;
        seq[i].c         = cache_id_t'(i);
        seq[i].n_req     = n_req;
        seq[i].store_pct = store_pct;
      end
      for (int i = 0; i < N_CACHES; i++)
        fork
          automatic int k = i;
          seq[k].start(sqr[k]);
        join_none
      wait fork;
    endtask
  endclass

  class coh_base_test extends uvm_test;
    `uvm_component_utils(coh_base_test)

    l1_env_cfg            cfg;
    coh_env               env;
    virtual tag_probe_if  tvif[N_CACHES];
    virtual perf_if       pvif;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      cfg = l1_env_cfg::type_id::create("cfg");
      cfg.from_plusargs();
      uvm_config_db #(l1_env_cfg)::set(this, "env", "cfg", cfg);
      env = coh_env::type_id::create("env", this);
      foreach (tvif[i])
        if (!uvm_config_db #(virtual tag_probe_if)::get(this, "", $sformatf("tag_vif%0d", i), tvif[i]))
          `uvm_fatal("NOVIF", $sformatf("tag_vif%0d not set", i))
      if (!uvm_config_db #(virtual perf_if)::get(this, "", "perf_vif", pvif))
        `uvm_fatal("NOVIF", "perf_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      $display("CONFIG: WAYS=%0d mem lat=[%0d,%0d] req_ready=%0d%%",
               WAYS, cfg.min_lat, cfg.max_lat, cfg.req_ready_pct);
      run_seqs();
      foreach (env.cpu[i]) env.cpu[i].mon.wait_idle();
      phase.drop_objection(this);
    endtask

    virtual task run_seqs();
    endtask

    // Wait n cycles on CPU 0's monitor clocking block (one clocking block per process).
    protected task wait_cycles(int unsigned n);
      repeat (n) @(env.cpu[0].mon.vif.mon_cb);
    endtask

    // Address of word w of line n (tag n + 1) in set s.
    protected function addr_t line(int unsigned s, int unsigned n, int unsigned w = 0);
      return {tag_t'(n + 1), index_t'(s), word_off_t'(w), {BYTE_OFF_W{1'b0}}};
    endfunction

    // Clear the DUT's counters (one cycle of perf_clear) and the testbench's
    // counts. Call only while everything is idle.
    protected task perf_clear();
      fork
        begin  // own process: it waits on perf_if's clocking block
          @(pvif.drv_cb);
          pvif.drv_cb.clear <= 1'b1;
          @(pvif.drv_cb);
          pvif.drv_cb.clear <= 1'b0;
        end
      join
      env.clear_perf();
    endtask

    // Wait for both CPUs and the bus to finish, then check every counter.
    protected task perf_check(string what, output perf_t got [N_PERF]);
      foreach (env.cpu[i]) env.cpu[i].mon.wait_idle();
      wait_cycles(4);
      env.check_perf(what, got);
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server rs = uvm_report_server::get_server();
      int unsigned n_err = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);

      env.sb.print_stats();
      if (n_err == 0) $display("TEST PASSED: %s", get_type_name());
      else            $display("TEST FAILED: %s, %0d UVM errors", get_type_name(), n_err);
    endfunction
  endclass

  class coh_test extends coh_base_test;
    `uvm_component_utils(coh_test)

    typedef struct {
      cache_id_t  src;
      bus_cmd_e   cmd;
      line_addr_t addr;
      bit         hit;
      bit         dirty;
    } exp_bus_t;

    typedef struct {
      bus_cmd_e   cmd;
      line_addr_t addr;
    } exp_mem_t;

    typedef struct {
      addr_t addr;
      mesi_e st[N_CACHES];
    } exp_state_t;

    local exp_bus_t   exp_bus[$];
    local exp_mem_t   exp_mem[$];
    local exp_state_t exp_state[$];
    local race_ev_t   exp_race[$];
    local string      scen;
    local int unsigned n_step, n_scen, n_steps_total;

    localparam mesi_e I = MESI_I, S = MESI_S, E = MESI_E, M = MESI_M;
    localparam bit    LD = 1'b0,  ST = 1'b1;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    local function void begin_scenario(string name);
      scen   = name;
      n_step = 0;
      n_scen++;
    endfunction

    local function coh_op_seq make_op(bit we, addr_t a, word_t d, strb_t s = '1);
      coh_op_seq seq = coh_op_seq::type_id::create("op");
      seq.we    = we;
      seq.addr  = a;
      seq.wdata = d;
      seq.strb  = we ? s : '0;
      return seq;
    endfunction

    local function void clear_logs();
      env.sb.clear_logs();
      env.scov.clear_logs();
    endfunction

    local function void end_step(string what);
      n_step++;
      n_steps_total++;
      check_step($sformatf("%s, step %0d (%s)", scen, n_step, what));
    endfunction

    local function string op_name(int unsigned c, bit we, addr_t a);
      return $sformatf("CPU%0d %s 0x%08h", c, we ? "store" : "load", a);
    endfunction

    // One access on CPU c, run to completion, then compare what was expected.
    local task op(int unsigned c, bit we, addr_t a, word_t d = '0, strb_t s = '1);
      coh_op_seq seq = make_op(we, a, d, s);
      clear_logs();
      seq.start(env.cpu[c].sqr);
      wait_cycles(3);
      end_step(op_name(c, we, a));
    endtask

    // Two accesses: CPU c first, the other CPU one cycle later. Both run to completion.
    local task pair(int unsigned c, bit we1, addr_t a1, word_t d1, bit we2, addr_t a2, word_t d2 = '0);
      coh_op_seq s1 = make_op(we1, a1, d1);
      coh_op_seq s2 = make_op(we2, a2, d2);
      clear_logs();
      fork
        s1.start(env.cpu[c].sqr);
        begin
          wait_cycles(1);
          s2.start(env.cpu[1 - c].sqr);
        end
      join
      wait_cycles(3);
      end_step({op_name(c, we1, a1), ", then ", op_name(1 - c, we2, a2)});
    endtask

    local function void bus(cache_id_t src, bus_cmd_e cmd, addr_t a, bit hit = 0, bit dirty = 0);
      exp_bus.push_back('{src, cmd, get_line_addr(a), hit, dirty});
    endfunction

    local function void mem(bus_cmd_e cmd, addr_t a);
      exp_mem.push_back('{cmd, get_line_addr(a)});
    endfunction

    local function void state(addr_t a, mesi_e s0, mesi_e s1);
      exp_state.push_back('{a, '{s0, s1}});
    endfunction

    // State s in cache c, I in the other one.
    local function void only(addr_t a, int unsigned c, mesi_e s);
      state(a, c == 0 ? s : I, c == 1 ? s : I);
    endfunction

    local function void race(int unsigned c, race_e kind);
      exp_race.push_back('{cache_id_t'(c), kind});
    endfunction

    local function void check_step(string what);
      bit ok = 1'b1;
      if (env.sb.bus_log.size() != exp_bus.size()) ok = 1'b0;
      else foreach (exp_bus[i]) begin
        bus_item t = env.sb.bus_log[i];
        if (t.src != exp_bus[i].src || t.cmd != exp_bus[i].cmd || t.addr != exp_bus[i].addr ||
            (t.cmd != BUS_WB && (t.snp_hit != exp_bus[i].hit || t.snp_dirty != exp_bus[i].dirty)))
          ok = 1'b0;
      end
      if (!ok) `uvm_error("BUS", {what, ": bus transactions\n", bus_got(), bus_exp()})

      ok = 1'b1;
      if (env.sb.mem_log.size() != exp_mem.size()) ok = 1'b0;
      else foreach (exp_mem[i])
        if (env.sb.mem_log[i].cmd != exp_mem[i].cmd || env.sb.mem_log[i].addr != exp_mem[i].addr) ok = 1'b0;
      if (!ok) `uvm_error("MEM", {what, ": memory commands\n", mem_got(), mem_exp()})

      foreach (exp_state[i])
        for (int unsigned c = 0; c < N_CACHES; c++) begin
          mesi_e got = tvif[c].line_state(get_line_addr(exp_state[i].addr));
          if (got != exp_state[i].st[c])
            `uvm_error("STATE", $sformatf("%s: line 0x%0h in cache %0d is %s, expected %s", what,
                                          get_line_addr(exp_state[i].addr), c, got.name(), exp_state[i].st[c].name()))
        end

      ok = (env.scov.race_log.size() == exp_race.size());
      if (ok) foreach (exp_race[i])
        if (env.scov.race_log[i] != exp_race[i]) ok = 1'b0;
      if (!ok) begin
        string g = "  got:\n", e = "  expected:\n";
        foreach (env.scov.race_log[i])
          g = {g, $sformatf("    cache %0d %s\n", env.scov.race_log[i].c, env.scov.race_log[i].kind.name())};
        foreach (exp_race[i]) e = {e, $sformatf("    cache %0d %s\n", exp_race[i].c, exp_race[i].kind.name())};
        `uvm_error("RACE", {what, ": races\n", g, e})
      end

      exp_bus.delete();
      exp_mem.delete();
      exp_state.delete();
      exp_race.delete();
    endfunction

    local function string bus_got();
      string s = "  got:\n";
      foreach (env.sb.bus_log[i]) s = {s, "    ", env.sb.bus_log[i].convert2string(), "\n"};
      return s;
    endfunction

    local function string bus_exp();
      string s = "  expected:\n";
      foreach (exp_bus[i])
        s = {s, $sformatf("    C%0d %s 0x%0h peer hit=%0b dirty=%0b\n", exp_bus[i].src,
                          exp_bus[i].cmd.name(), exp_bus[i].addr, exp_bus[i].hit, exp_bus[i].dirty)};
      return s;
    endfunction

    local function string mem_got();
      string s = "  got:\n";
      foreach (env.sb.mem_log[i]) s = {s, "    ", env.sb.mem_log[i].convert2string(), "\n"};
      return s;
    endfunction

    local function string mem_exp();
      string s = "  expected:\n";
      foreach (exp_mem[i]) s = {s, $sformatf("    %s 0x%0h\n", exp_mem[i].cmd.name(), exp_mem[i].addr)};
      return s;
    endfunction

    // -------------------------------------------------------------------------
    // Scenarios. MESI: a load miss fills E when the peer does not hold the line,
    // S when it does. Each scenario uses its own set, so lines left behind by
    // earlier scenarios never interfere.
    // -------------------------------------------------------------------------
    task run_seqs();
      perf_t cnt [N_PERF];
      directed();
      perf_check("directed (from reset)", cnt);
      if (cfg.n_req > 0) begin
        coh_stress_vseq v = coh_stress_vseq::type_id::create("stress");
        foreach (v.sqr[i]) v.sqr[i] = env.cpu[i].sqr;
        v.n_req     = cfg.n_req;
        v.store_pct = cfg.store_pct;
        perf_clear();
        $display("RANDOM: %0d requests per CPU, %0d%% stores", cfg.n_req, cfg.store_pct);
        v.start(null);
        perf_check("random (after clear)", cnt);
      end
    endtask

    local task directed();
      addr_t a, b, c;

      begin_scenario("cold load");
      a = line(1, 0);
      bus(0, BUS_RD, a); mem(BUS_RD, a); state(a, E, I);       op(0, LD, a);       // nobody else: E
                                         state(a, E, I);       op(0, LD, a + 4);   // hit

      begin_scenario("shared read");
      a = line(2, 0);
      bus(0, BUS_RD, a);       mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
      bus(1, BUS_RD, a, 1, 0); mem(BUS_RD, a); state(a, S, S); op(1, LD, a + 8);   // E peer -> S, both S
                                               state(a, S, S); op(0, LD, a + 8);   // hit
                                               state(a, S, S); op(1, LD, a);       // hit

      begin_scenario("store miss, no sharer");
      a = line(3, 0);
      bus(0, BUS_RDX, a); mem(BUS_RDX, a); state(a, M, I); op(0, ST, a + 4, 32'hA0A0_0003, 4'b1111);
                                           state(a, M, I); op(0, ST, a + 4, 32'h0000_BB00, 4'b0010);  // hit
                                           state(a, M, I); op(0, LD, a + 4);                          // hit

      begin_scenario("read from a Modified peer");
      a = line(4, 0);
      bus(0, BUS_RDX, a);      mem(BUS_RDX, a); state(a, M, I); op(0, ST, a + 12, 32'hC0DE_0004);
      bus(1, BUS_RD, a, 1, 1); mem(BUS_WB, a);  state(a, S, S); op(1, LD, a + 12);  // peer supplies, memory updated
                                                state(a, S, S); op(0, LD, a + 12);  // hit
                                                state(a, S, S); op(1, LD, a + 16);  // hit, untouched word

      begin_scenario("write to a Modified peer's line");
      a = line(5, 0);
      bus(0, BUS_RDX, a);       mem(BUS_RDX, a); state(a, M, I); op(0, ST, a + 20, 32'h1111_2222);
      bus(1, BUS_RDX, a, 1, 1);                  state(a, I, M); op(1, ST, a + 20, 32'h0000_3300, 4'b0010); // merge into peer's line
      bus(0, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  state(a, S, S); op(0, LD, a + 20);

      begin_scenario("upgrade with a sharer");
      a = line(6, 0);
      bus(0, BUS_RD, a);         mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
      bus(1, BUS_RD, a, 1, 0);   mem(BUS_RD, a); state(a, S, S); op(1, LD, a);
      bus(0, BUS_UPGR, a, 1, 0);                 state(a, M, I); op(0, ST, a + 28, 32'h5555_AAAA);  // no memory access
      bus(1, BUS_RD, a, 1, 1);   mem(BUS_WB, a); state(a, S, S); op(1, LD, a + 28);
      bus(1, BUS_UPGR, a, 1, 0);                 state(a, I, M); op(1, ST, a + 28, 32'h0000_00EE, 4'b0001);
                                                 state(a, I, M); op(1, LD, a + 28);  // hit

      begin_scenario("upgrade without a sharer");    // the sharer left by a silent clean eviction
      a = line(7, 0); b = line(7, 1); c = line(7, 2);
      bus(0, BUS_RD, a);         mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
      bus(1, BUS_RD, a, 1, 0);   mem(BUS_RD, a); state(a, S, S); op(1, LD, a);
      if (WAYS == 1) begin
        bus(1, BUS_RD, b);       mem(BUS_RD, b); state(a, S, I); op(1, LD, b);   // a evicted, CPU0 not told
      end else begin
        bus(1, BUS_RD, b);       mem(BUS_RD, b); state(b, I, E); op(1, LD, b);
        bus(1, BUS_RD, c);       mem(BUS_RD, c); state(a, S, I); op(1, LD, c);   // victim = LRU = a
      end
      bus(0, BUS_UPGR, a, 0, 0);                 state(a, M, I); op(0, ST, a, 32'h7777_0007);

      begin_scenario("silent E to M");
      a = line(14, 0);
      bus(0, BUS_RD, a);         mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
                                                 state(a, M, I); op(0, ST, a + 4, 32'hE0E0_000E);  // no bus
      bus(1, BUS_RD, a, 1, 1);   mem(BUS_WB, a); state(a, S, S); op(1, LD, a + 4);

      begin_scenario("sharer invalidated by BusRdX");
      a = line(8, 0);
      bus(0, BUS_RD, a);        mem(BUS_RD, a);  state(a, E, I); op(0, LD, a);
      bus(1, BUS_RDX, a, 1, 0); mem(BUS_RDX, a); state(a, I, M); op(1, ST, a + 4, 32'h8888_0008);  // E peer -> I
      bus(0, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  state(a, S, S); op(0, LD, a + 4);

      for (int unsigned o = 0; o < N_CACHES; o++) begin
        cache_id_t p = cache_id_t'(1 - o);  // the other CPU
        begin_scenario($sformatf("dirty eviction through the bus, CPU%0d", o));
        a = line(9 + 4 * o, 0); b = line(9 + 4 * o, 1); c = line(9 + 4 * o, 2);  // sets 9 and 13
        bus(o, BUS_RDX, a); mem(BUS_RDX, a); state(a, o ? I : M, o ? M : I); op(o, ST, a + 8, 32'h9999_0009 + o);
        if (WAYS == 1) begin
          bus(o, BUS_WB, a); mem(BUS_WB, a); bus(o, BUS_RD, b); mem(BUS_RD, b);
          state(a, I, I); state(b, o ? I : E, o ? E : I); op(o, LD, b);
        end else begin
          bus(o, BUS_RD, b); mem(BUS_RD, b); state(a, o ? I : M, o ? M : I); op(o, LD, b);
          bus(o, BUS_WB, a); mem(BUS_WB, a); bus(o, BUS_RD, c); mem(BUS_RD, c);
          state(a, I, I); state(c, o ? I : E, o ? E : I); op(o, LD, c);  // victim = LRU = a
        end
        bus(p, BUS_RD, a); mem(BUS_RD, a); state(a, o ? E : I, o ? I : E); op(p, LD, a + 8);  // memory has the written-back value
      end

      begin_scenario("clean eviction is silent");
      a = line(10, 0); b = line(10, 1); c = line(10, 2);
      bus(0, BUS_RD, a); mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
      if (WAYS == 1) begin
        bus(0, BUS_RD, b); mem(BUS_RD, b); state(a, I, I); state(b, E, I); op(0, LD, b);
      end else begin
        bus(0, BUS_RD, b); mem(BUS_RD, b); state(b, E, I); op(0, LD, b);
        bus(0, BUS_RD, c); mem(BUS_RD, c); state(a, I, I); state(c, E, I); op(0, LD, c);
      end

      if (WAYS == 2) begin
        begin_scenario("snoop invalidates the MRU way: first-invalid victim");
        a = line(11, 0); b = line(11, 1); c = line(11, 2);
        bus(0, BUS_RD, a);        mem(BUS_RD, a);  state(a, E, I); op(0, LD, a);   // way 0
        bus(0, BUS_RD, b);        mem(BUS_RD, b);  state(b, E, I); op(0, LD, b);   // way 1, LRU -> way 0
        bus(1, BUS_RDX, b, 1, 0); mem(BUS_RDX, b); state(b, I, M); op(1, ST, b, 32'hBBBB_000B);
        bus(0, BUS_RD, c);        mem(BUS_RD, c);  state(a, E, I); state(c, E, I); op(0, LD, c);  // fills way 1, keeps a
                                                   state(a, E, I); op(0, LD, a);   // hit
      end

      begin_scenario("both CPUs, same line, different words");
      a = line(12, 0);
      bus(0, BUS_RDX, a);       mem(BUS_RDX, a); state(a, M, I); op(0, ST, a,      32'h0C0C_0000);
      bus(1, BUS_RDX, a, 1, 1);                  state(a, I, M); op(1, ST, a + 4,  32'h1C1C_0001);
      bus(0, BUS_RDX, a, 1, 1);                  state(a, M, I); op(0, ST, a + 8,  32'h0C0C_0002);
      bus(1, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  state(a, S, S); op(1, LD, a);
                                                 state(a, S, S); op(1, LD, a + 4);
                                                 state(a, S, S); op(1, LD, a + 8);

      // Race 1: both hold S and both store. The winner upgrades; the loser was
      // accepted as a store to S, but at its grant the line is gone: BusRdX, and
      // the winner's M copy supplies the data.
      for (int unsigned w = 0; w < N_CACHES; w++) begin
        int unsigned l = 1 - w;
        begin_scenario($sformatf("race: upgrade lost, CPU%0d wins", w));
        a = line(15 + w, 0);
        bus(0, BUS_RD, a);       mem(BUS_RD, a); state(a, E, I); op(0, LD, a);
        bus(1, BUS_RD, a, 1, 0); mem(BUS_RD, a); state(a, S, S); op(1, LD, a);
        bus(w, BUS_UPGR, a, 1, 0); bus(l, BUS_RDX, a, 1, 1); race(l, RACE_UPGR); only(a, l, M);
        pair(w, ST, a + 4, 32'hA1A1_0000 + w, ST, a + 8, 32'hB2B2_0000 + w);
        bus(w, BUS_RD, a, 1, 1); mem(BUS_WB, a); state(a, S, S); op(w, LD, a + 4);  // winner's store kept
                                                 state(a, S, S); op(w, LD, a + 8);  // loser's store on top
      end

      // Race 2: cache o misses with a dirty victim x; before o's grant the peer
      // takes x (BusRd: o's x -> S, memory updated; BusRdX: o's x -> I). At the
      // grant the victim is clean, so o skips the WriteBack and just fills.
      for (int unsigned o = 0; o < N_CACHES; o++)
        for (int unsigned v = 0; v < 2; v++) begin
          int unsigned p = 1 - o;
          bit          pwe = v[0];
          begin_scenario($sformatf("race: dirty victim snooped by a %s, CPU%0d evicting", pwe ? "BusRdX" : "BusRd", o));
          a = line(17 + 2 * o + v, 0); b = line(17 + 2 * o + v, 1); c = line(17 + 2 * o + v, 2);
          bus(o, BUS_RDX, a); mem(BUS_RDX, a); only(a, o, M); op(o, ST, a + 12, 32'hD1D1_0000 + 2 * o + v);
          if (WAYS == 2) begin
            bus(o, BUS_RD, b); mem(BUS_RD, b); only(b, o, E); op(o, LD, b);  // a is now LRU
          end
          if (pwe) begin
            bus(p, BUS_RDX, a, 1, 1);                  race(o, RACE_WB_TO_I); only(a, p, M);
          end else begin
            bus(p, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  race(o, RACE_WB_TO_S); only(a, p, S);
          end
          bus(o, BUS_RD, c); mem(BUS_RD, c); only(c, o, E);
          pair(p, pwe, a + 12, 32'h0000_EE00, LD, c);
          if (pwe) begin
            bus(o, BUS_RD, a, 1, 1); mem(BUS_WB, a); state(a, S, S); op(o, LD, a + 12);
          end
        end

      $display("DIRECTED: %0d scenarios, %0d steps", n_scen, n_steps_total);
    endtask
  endclass

  // False-sharing demo. Both CPUs run the same loop (load a word, store it,
  // N_ITER times) at the same time, in three modes on fresh lines:
  //   private        each CPU's word in its own line (no sharing)
  //   false sharing  two different words of one line
  //   true sharing   the same word
  // Each mode starts from cleared counters; every counter is checked against the
  // testbench's count. The test then requires what the demo claims: private
  // lines need only the two cold misses, and false sharing costs as much bus
  // traffic as true sharing, far more than private lines.
  class coh_perf_test extends coh_base_test;
    `uvm_component_utils(coh_perf_test)

    typedef enum {PRIVATE, FALSE_SHARING, TRUE_SHARING} mode_e;

    int unsigned n_iter = 100;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if ($value$plusargs("N_ITER=%d", n_iter)) `uvm_info("CFG", "N_ITER from plusarg", UVM_LOW)
    endfunction

    local task run_mode(mode_e m, output perf_t cnt [N_PERF]);
      coh_loop_seq seq[N_CACHES];
      foreach (seq[c]) begin
        seq[c] = coh_loop_seq::type_id::create($sformatf("loop%0d", c));
        seq[c].c      = cache_id_t'(c);
        seq[c].n_iter = n_iter;
        unique case (m)
          PRIVATE:       seq[c].addr = line(40 + c, 0);     // own set, own line
          FALSE_SHARING: seq[c].addr = line(42, 0, c);      // one line, word c
          TRUE_SHARING:  seq[c].addr = line(43, 0);         // one word
        endcase
      end
      perf_clear();
      for (int i = 0; i < N_CACHES; i++)
        fork
          automatic int k = i;
          seq[k].start(env.cpu[k].sqr);
        join_none
      wait fork;
      perf_check(m.name(), cnt);
    endtask

    local function int unsigned sum(perf_t cnt [N_PERF], int unsigned k);
      int unsigned t = 0;
      for (int unsigned c = 0; c < N_CACHES; c++) t += cnt[perf_cache_idx(c, k)];
      return t;
    endfunction

    local function int unsigned bus_txns(perf_t cnt [N_PERF]);
      return sum(cnt, PERF_FILL) + sum(cnt, PERF_UPGR) + sum(cnt, PERF_WB);
    endfunction

    task run_seqs();
      perf_t cnt [3][N_PERF];
      mode_e m;

      $display("PERF DEMO: %0d iterations of load + store per CPU, both CPUs at once", n_iter);
      for (int i = 0; i < 3; i++) begin
        m = mode_e'(i);
        run_mode(m, cnt[i]);
      end

      $display("PERF DEMO: %-14s %8s %8s %8s %8s %8s %8s %8s %8s",
               "mode", "cycles", "bus txn", "fills", "upgr", "inval", "supply", "mem", "wait");
      for (int i = 0; i < 3; i++) begin
        m = mode_e'(i);
        $display("PERF DEMO: %-14s %8d %8d %8d %8d %8d %8d %8d %8d", m.name(),
                 cnt[i][perf_sys_idx(PERF_CYCLES)], bus_txns(cnt[i]), sum(cnt[i], PERF_FILL),
                 sum(cnt[i], PERF_UPGR), sum(cnt[i], PERF_INVAL), sum(cnt[i], PERF_SUPPLY),
                 cnt[i][perf_sys_idx(PERF_MEM_RD)] + cnt[i][perf_sys_idx(PERF_MEM_WR)],
                 sum(cnt[i], PERF_WAIT));
      end

      // What the demo claims
      if (bus_txns(cnt[PRIVATE]) != N_CACHES || sum(cnt[PRIVATE], PERF_INVAL) != 0)
        `uvm_error("DEMO", $sformatf("private lines: %0d bus transactions, %0d invalidations; expected %0d cold misses only",
                                     bus_txns(cnt[PRIVATE]), sum(cnt[PRIVATE], PERF_INVAL), N_CACHES))
      if (bus_txns(cnt[FALSE_SHARING]) < n_iter)
        `uvm_error("DEMO", $sformatf("false sharing: only %0d bus transactions for %0d iterations",
                                     bus_txns(cnt[FALSE_SHARING]), n_iter))
      if (cnt[FALSE_SHARING][perf_sys_idx(PERF_CYCLES)] <= cnt[PRIVATE][perf_sys_idx(PERF_CYCLES)])
        `uvm_error("DEMO", "false sharing was not slower than private lines")
      $display("PERF DEMO: false sharing / private: %.1fx cycles, %0d vs %0d bus transactions; true sharing: %0d",
               real'(cnt[FALSE_SHARING][perf_sys_idx(PERF_CYCLES)]) / real'(cnt[PRIVATE][perf_sys_idx(PERF_CYCLES)]),
               bus_txns(cnt[FALSE_SHARING]), bus_txns(cnt[PRIVATE]), bus_txns(cnt[TRUE_SHARING]));
    endtask
  endclass

endpackage
