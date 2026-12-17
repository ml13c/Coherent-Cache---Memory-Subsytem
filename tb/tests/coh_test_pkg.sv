// coh_test_pkg: tests for coherent_top.
//   coh_base_test  builds the environment, runs run_seqs(), waits for both CPUs,
//                  prints statistics and TEST PASSED / TEST FAILED.
//   coh_dir_test   directed coherence scenarios. Each step is one access on one
//                  CPU, run alone (the previous one has finished). After each step
//                  the test compares, exactly and in order: the bus transactions
//                  (owner, command, line, peer hit/dirty), the memory commands, and
//                  the state of the named lines in both caches. Every load is also
//                  checked by the scoreboard's global data model.
// Plusargs: +UVM_TESTNAME= +MIN_LAT= +MAX_LAT= +REQ_READY_PCT=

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

  class coh_base_test extends uvm_test;
    `uvm_component_utils(coh_base_test)

    l1_env_cfg            cfg;
    coh_env               env;
    virtual tag_probe_if  tvif[N_CACHES];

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

    function void report_phase(uvm_phase phase);
      uvm_report_server rs = uvm_report_server::get_server();
      int unsigned n_err = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);

      env.sb.print_stats();
      if (n_err == 0) $display("TEST PASSED: %s", get_type_name());
      else            $display("TEST FAILED: %s, %0d UVM errors", get_type_name(), n_err);
    endfunction
  endclass

  class coh_dir_test extends coh_base_test;
    `uvm_component_utils(coh_dir_test)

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
    local string      scen;
    local int unsigned n_step, n_scen, n_steps_total;

    localparam mesi_e I = MESI_I, S = MESI_S, E = MESI_E, M = MESI_M;
    localparam bit    LD = 1'b0,  ST = 1'b1;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    // Address of word w of line n (tag n + 1) in set s.
    local function addr_t line(int unsigned s, int unsigned n, int unsigned w = 0);
      return {tag_t'(n + 1), index_t'(s), word_off_t'(w), {BYTE_OFF_W{1'b0}}};
    endfunction

    local function void begin_scenario(string name);
      scen   = name;
      n_step = 0;
      n_scen++;
    endfunction

    // One access on CPU c, run to completion, then compare what was expected.
    local task op(int unsigned c, bit we, addr_t a, word_t d = '0, strb_t s = '1);
      coh_op_seq seq = coh_op_seq::type_id::create("op");
      seq.we    = we;
      seq.addr  = a;
      seq.wdata = d;
      seq.strb  = we ? s : '0;
      env.sb.clear_logs();
      seq.start(env.cpu[c].sqr);
      wait_cycles(3);
      n_step++;
      n_steps_total++;
      check_step($sformatf("%s, step %0d (CPU%0d %s 0x%08h)", scen, n_step, c, we ? "store" : "load", a));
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

      exp_bus.delete();
      exp_mem.delete();
      exp_state.delete();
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
    // Scenarios. MSI (Stage 6): every load miss fills in S. Each scenario uses
    // its own set, so lines left behind by earlier scenarios never interfere.
    // -------------------------------------------------------------------------
    task run_seqs();
      addr_t a, b, c;

      begin_scenario("cold load");
      a = line(1, 0);
      bus(0, BUS_RD, a); mem(BUS_RD, a); state(a, S, I);       op(0, LD, a);
                                         state(a, S, I);       op(0, LD, a + 4);   // hit

      begin_scenario("shared read");
      a = line(2, 0);
      bus(0, BUS_RD, a);       mem(BUS_RD, a); state(a, S, I); op(0, LD, a);
      bus(1, BUS_RD, a, 1, 0); mem(BUS_RD, a); state(a, S, S); op(1, LD, a + 8);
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
      bus(0, BUS_RD, a);         mem(BUS_RD, a); state(a, S, I); op(0, LD, a);
      bus(1, BUS_RD, a, 1, 0);   mem(BUS_RD, a); state(a, S, S); op(1, LD, a);
      bus(0, BUS_UPGR, a, 1, 0);                 state(a, M, I); op(0, ST, a + 28, 32'h5555_AAAA);  // no memory access
      bus(1, BUS_RD, a, 1, 1);   mem(BUS_WB, a); state(a, S, S); op(1, LD, a + 28);
      bus(1, BUS_UPGR, a, 1, 0);                 state(a, I, M); op(1, ST, a + 28, 32'h0000_00EE, 4'b0001);
                                                 state(a, I, M); op(1, LD, a + 28);  // hit

      begin_scenario("upgrade without a sharer");
      a = line(7, 0);
      bus(0, BUS_RD, a);         mem(BUS_RD, a); state(a, S, I); op(0, LD, a);
      bus(0, BUS_UPGR, a, 0, 0);                 state(a, M, I); op(0, ST, a, 32'h7777_0007);

      begin_scenario("sharer invalidated by BusRdX");
      a = line(8, 0);
      bus(0, BUS_RD, a);        mem(BUS_RD, a);  state(a, S, I); op(0, LD, a);
      bus(1, BUS_RDX, a, 1, 0); mem(BUS_RDX, a); state(a, I, M); op(1, ST, a + 4, 32'h8888_0008);
      bus(0, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  state(a, S, S); op(0, LD, a + 4);

      for (int unsigned o = 0; o < N_CACHES; o++) begin
        cache_id_t p = cache_id_t'(1 - o);  // the other CPU
        begin_scenario($sformatf("dirty eviction through the bus, CPU%0d", o));
        a = line(9 + 4 * o, 0); b = line(9 + 4 * o, 1); c = line(9 + 4 * o, 2);  // sets 9 and 13
        bus(o, BUS_RDX, a); mem(BUS_RDX, a); state(a, o ? I : M, o ? M : I); op(o, ST, a + 8, 32'h9999_0009 + o);
        if (WAYS == 1) begin
          bus(o, BUS_WB, a); mem(BUS_WB, a); bus(o, BUS_RD, b); mem(BUS_RD, b);
          state(a, I, I); state(b, o ? I : S, o ? S : I); op(o, LD, b);
        end else begin
          bus(o, BUS_RD, b); mem(BUS_RD, b); state(a, o ? I : M, o ? M : I); op(o, LD, b);
          bus(o, BUS_WB, a); mem(BUS_WB, a); bus(o, BUS_RD, c); mem(BUS_RD, c);
          state(a, I, I); state(c, o ? I : S, o ? S : I); op(o, LD, c);  // victim = LRU = a
        end
        bus(p, BUS_RD, a); mem(BUS_RD, a); state(a, o ? S : I, o ? I : S); op(p, LD, a + 8);  // memory has the written-back value
      end

      begin_scenario("clean eviction is silent");
      a = line(10, 0); b = line(10, 1); c = line(10, 2);
      bus(0, BUS_RD, a); mem(BUS_RD, a); state(a, S, I); op(0, LD, a);
      if (WAYS == 1) begin
        bus(0, BUS_RD, b); mem(BUS_RD, b); state(a, I, I); state(b, S, I); op(0, LD, b);
      end else begin
        bus(0, BUS_RD, b); mem(BUS_RD, b); state(b, S, I); op(0, LD, b);
        bus(0, BUS_RD, c); mem(BUS_RD, c); state(a, I, I); state(c, S, I); op(0, LD, c);
      end

      if (WAYS == 2) begin
        begin_scenario("snoop invalidates the MRU way: first-invalid victim");
        a = line(11, 0); b = line(11, 1); c = line(11, 2);
        bus(0, BUS_RD, a);        mem(BUS_RD, a);  state(a, S, I); op(0, LD, a);   // way 0
        bus(0, BUS_RD, b);        mem(BUS_RD, b);  state(b, S, I); op(0, LD, b);   // way 1, LRU -> way 0
        bus(1, BUS_RDX, b, 1, 0); mem(BUS_RDX, b); state(b, I, M); op(1, ST, b, 32'hBBBB_000B);
        bus(0, BUS_RD, c);        mem(BUS_RD, c);  state(a, S, I); state(c, S, I); op(0, LD, c);  // fills way 1, keeps a
                                                   state(a, S, I); op(0, LD, a);   // hit
      end

      begin_scenario("both CPUs, same line, different words");
      a = line(12, 0);
      bus(0, BUS_RDX, a);       mem(BUS_RDX, a); state(a, M, I); op(0, ST, a,      32'h0C0C_0000);
      bus(1, BUS_RDX, a, 1, 1);                  state(a, I, M); op(1, ST, a + 4,  32'h1C1C_0001);
      bus(0, BUS_RDX, a, 1, 1);                  state(a, M, I); op(0, ST, a + 8,  32'h0C0C_0002);
      bus(1, BUS_RD, a, 1, 1);  mem(BUS_WB, a);  state(a, S, S); op(1, LD, a);
                                                 state(a, S, S); op(1, LD, a + 4);
                                                 state(a, S, S); op(1, LD, a + 8);

      $display("DIRECTED: %0d scenarios, %0d steps", n_scen, n_steps_total);
    endtask
  endclass

endpackage
