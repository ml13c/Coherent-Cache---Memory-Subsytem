// tb_coh: UVM top for coherent_top (two caches, snoop bus). Clock, reset, one
// cpu_if per cache, the memory line_if, the DUT and the assertion/probe binds.
// The test is chosen with +UVM_TESTNAME (coh_test).
// The only hierarchical references into the RTL are the probe interface handles
// passed to the configuration database and the SWMR bind's storage connections.

`include "uvm_macros.svh"

module tb_coh;
  import uvm_pkg::*;
  import cache_pkg::*;
  import coh_test_pkg::*;  // registers the tests with the factory

  localparam realtime CLK_PERIOD = 10ns;

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #(CLK_PERIOD / 2) clk = ~clk;

  cpu_if  cif0 (.clk, .rst);
  cpu_if  cif1 (.clk, .rst);
  line_if lif  (.clk, .rst);
  perf_if pif  (.clk, .rst);

  logic [N_CACHES-1:0] t_req_valid, t_req_ready, t_req_we, t_resp_valid;
  addr_t               t_req_addr   [N_CACHES];
  word_t               t_req_wdata  [N_CACHES];
  strb_t               t_req_strb   [N_CACHES];
  word_t               t_resp_rdata [N_CACHES];

  // cpu_if -> array ports. Two explicit blocks: interface instances cannot be
  // indexed by a genvar in an assign without an interface array.
  assign t_req_valid[0] = cif0.req_valid;  assign t_req_valid[1] = cif1.req_valid;
  assign t_req_we[0]    = cif0.req_we;     assign t_req_we[1]    = cif1.req_we;
  assign t_req_addr[0]  = cif0.req_addr;   assign t_req_addr[1]  = cif1.req_addr;
  assign t_req_wdata[0] = cif0.req_wdata;  assign t_req_wdata[1] = cif1.req_wdata;
  assign t_req_strb[0]  = cif0.req_strb;   assign t_req_strb[1]  = cif1.req_strb;
  assign cif0.req_ready   = t_req_ready[0];  assign cif1.req_ready  = t_req_ready[1];
  assign cif0.resp_valid  = t_resp_valid[0]; assign cif1.resp_valid = t_resp_valid[1];
  assign cif0.resp_rdata  = t_resp_rdata[0]; assign cif1.resp_rdata = t_resp_rdata[1];

  coherent_top dut (
    .clk, .rst,
    .cpu_req_valid (t_req_valid),  .cpu_req_ready (t_req_ready), .cpu_req_we  (t_req_we),
    .cpu_req_addr  (t_req_addr),   .cpu_req_wdata (t_req_wdata), .cpu_req_strb(t_req_strb),
    .cpu_resp_valid(t_resp_valid), .cpu_resp_rdata(t_resp_rdata),
    .mem_req_valid  (lif.req_valid),  .mem_req_ready  (lif.req_ready),
    .mem_req_cmd    (lif.req_cmd),    .mem_req_addr   (lif.req_addr),
    .mem_req_wdata  (lif.req_wdata),
    .mem_resp_valid (lif.resp_valid), .mem_resp_ready (lif.resp_ready),
    .mem_resp_rdata (lif.resp_rdata), .mem_resp_shared(lif.resp_shared),
    .perf_clear     (pif.clear),      .perf_cnt       (pif.cnt)
  );

  // ---------------------------------------------------------------------------
  // Assertions and probes, attached without touching the RTL
  // ---------------------------------------------------------------------------
  // Each cache's line channel to the bus, and its CPU port
  bind l1_cache line_channel_sva #(.NAME("l1.bus")) u_mem_sva (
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

  bind tag_array tag_state_sva #(.NAME("l1.tags"), .SINGLE(0)) u_state_sva (
    .clk, .rst, .wr_en, .wr_index, .wr_way, .wr_state, .wr_tag_en, .wr_tag_index, .wr_tag_way, .wr_tag,
    .old_tag(tags[wr_tag_index][wr_tag_way]), .old_state(states[wr_tag_index][wr_tag_way]),
    .tags, .states, .lru
  );

  bind cache_ctrl lookup_sva #(.NAME("l1.ctrl")) u_lookup_sva (
    .clk, .rst, .cpu_req_valid, .way_hit
  );

  bind cache_ctrl snoop_sva #(.NAME("l1.ctrl")) u_snoop_sva (
    .clk, .rst, .snoop_valid, .snoop_cmd, .bus_gnt,
    .in_txn(mem_req_valid || mem_resp_ready), .gnt_hs, .hit, .hit_state, .req_we_q
  );

  // The bus: memory channel, arbitration and snoop rules
  bind snoop_bus line_channel_sva #(.NAME("bus.mem")) u_mem_sva (
    .clk, .rst,
    .req_valid (mem_req_valid),  .req_ready (mem_req_ready),  .req_cmd   (mem_req_cmd),
    .req_addr  (mem_req_addr),   .req_wdata (mem_req_wdata),
    .resp_valid(mem_resp_valid), .resp_ready(mem_resp_ready), .resp_rdata(mem_resp_rdata),
    .resp_shared(mem_resp_shared)
  );

  bind snoop_bus bus_sva #(.NAME("bus")) u_bus_sva (
    .clk, .rst, .bus_req, .bus_gnt, .c_req_valid, .c_resp_valid, .c_resp_ready,
    .snoop_valid, .snoop_resp_valid, .mem_req_valid, .mem_req_cmd
  );

  // SWMR across both caches
  bind coherent_top swmr_sva #(.NAME("coh")) u_swmr_sva (
    .clk, .rst,
    .tags0(g_cache[0].u_l1.u_tags.tags), .states0(g_cache[0].u_l1.u_tags.states),
    .tags1(g_cache[1].u_l1.u_tags.tags), .states1(g_cache[1].u_l1.u_tags.states)
  );

  // Probes: way per CPU response, coherence events per cache, line states per cache,
  // completed bus transactions
  bind cache_ctrl probe_if     u_probe  (.clk, .way_q);
  bind cache_ctrl coh_probe_if u_cprobe (
    .clk, .rst, .req_hs, .cpu_req_we, .hit, .cpu_hit, .hit_state, .snoop_valid, .snoop_cmd,
    .gnt_hs, .upgrade, .victim_dirty, .victim_way, .way_q, .tag_rd_state,
    .fill_hs, .upgr_done, .wb_done, .tag_wr_state
  );
  bind tag_array  tag_probe_if u_tprobe (.tags, .states);
  bind snoop_bus  bus_probe_if u_bprobe (
    .clk, .done(c_resp_valid[owner_q] && c_resp_ready[owner_q]),
    .owner(owner_q), .cmd(cmd_q), .addr(addr_q), .snp_hit(snp_hit_q), .snp_dirty(snp_dirty_q),
    .busy(state_q != B_IDLE)
  );

  initial begin
    uvm_config_db #(virtual cpu_if)::set(null, "uvm_test_top.env.cpu0.*", "cpu_vif", cif0);
    uvm_config_db #(virtual cpu_if)::set(null, "uvm_test_top.env.cpu1.*", "cpu_vif", cif1);
    uvm_config_db #(virtual probe_if)::set(null, "uvm_test_top.env.cpu0.*", "probe_vif",
                                           dut.g_cache[0].u_l1.u_ctrl.u_probe);
    uvm_config_db #(virtual probe_if)::set(null, "uvm_test_top.env.cpu1.*", "probe_vif",
                                           dut.g_cache[1].u_l1.u_ctrl.u_probe);
    uvm_config_db #(virtual tag_probe_if)::set(null, "uvm_test_top", "tag_vif0",
                                               dut.g_cache[0].u_l1.u_tags.u_tprobe);
    uvm_config_db #(virtual tag_probe_if)::set(null, "uvm_test_top", "tag_vif1",
                                               dut.g_cache[1].u_l1.u_tags.u_tprobe);
    uvm_config_db #(virtual coh_probe_if)::set(null, "uvm_test_top.env.scov", "coh_probe_vif0",
                                               dut.g_cache[0].u_l1.u_ctrl.u_cprobe);
    uvm_config_db #(virtual coh_probe_if)::set(null, "uvm_test_top.env.scov", "coh_probe_vif1",
                                               dut.g_cache[1].u_l1.u_ctrl.u_cprobe);
    uvm_config_db #(virtual bus_probe_if)::set(null, "uvm_test_top.env.*", "bus_vif", dut.u_bus.u_bprobe);
    uvm_config_db #(virtual line_if)::set(null, "uvm_test_top.*", "line_vif", lif);
    uvm_config_db #(virtual perf_if)::set(null, "uvm_test_top*", "perf_vif", pif);
    run_test();
  end

  // Reset for 5 cycles. RESET: marks where warnings stop being tolerated.
  initial begin
    repeat (5) @(posedge clk);
    rst <= 1'b0;
    $display("RESET: released at %0d ns", $time);
  end

endmodule
