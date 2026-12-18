// tb_top: UVM top for one l1_cache. Clock, reset, interfaces, the DUT and the
// assertion binds; the test is chosen with +UVM_TESTNAME (l1_test).
// The only hierarchical reference into the RTL is the probe interface handle
// passed to the configuration database below.

`include "uvm_macros.svh"

module tb_top;
  import uvm_pkg::*;
  import cache_pkg::*;
  import l1_test_pkg::*;  // registers the tests with the factory

  localparam realtime CLK_PERIOD = 10ns;

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #(CLK_PERIOD / 2) clk = ~clk;

  cpu_if  cif (.clk, .rst);
  line_if lif (.clk, .rst);

  // One cache alone: the memory is its only partner. The grant follows the
  // request in the same cycle and there are no snoops.
  logic bus_req;

  l1_cache dut (
    .clk, .rst,
    .cpu_req_valid  (cif.req_valid),  .cpu_req_ready  (cif.req_ready),
    .cpu_req_we     (cif.req_we),     .cpu_req_addr   (cif.req_addr),
    .cpu_req_wdata  (cif.req_wdata),  .cpu_req_strb   (cif.req_strb),
    .cpu_resp_valid (cif.resp_valid), .cpu_resp_rdata (cif.resp_rdata),
    .bus_req, .bus_gnt(bus_req),
    .snoop_valid(1'b0), .snoop_cmd(BUS_RD), .snoop_addr('0),
    .snoop_resp_valid(), .snoop_hit(), .snoop_dirty(), .snoop_rdata(),
    .mem_req_valid  (lif.req_valid),  .mem_req_ready  (lif.req_ready),
    .mem_req_cmd    (lif.req_cmd),    .mem_req_addr   (lif.req_addr),
    .mem_req_wdata  (lif.req_wdata),
    .mem_resp_valid (lif.resp_valid), .mem_resp_ready (lif.resp_ready),
    .mem_resp_rdata (lif.resp_rdata), .mem_resp_shared(lif.resp_shared)
  );

  // ---------------------------------------------------------------------------
  // Assertions and probe, attached without touching the RTL
  // ---------------------------------------------------------------------------
  bind l1_cache line_channel_sva #(.NAME("l1.mem")) u_mem_sva (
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

  bind tag_array tag_state_sva #(.NAME("l1.tags"), .SINGLE(1)) u_state_sva (
    .clk, .rst, .wr_en, .wr_index, .wr_way, .wr_state, .wr_tag_en, .wr_tag_index, .wr_tag_way, .wr_tag,
    .old_tag(tags[wr_tag_index][wr_tag_way]), .old_state(states[wr_tag_index][wr_tag_way]),
    .tags, .states, .lru
  );

  bind cache_ctrl lookup_sva #(.NAME("l1.ctrl")) u_lookup_sva (
    .clk, .rst, .cpu_req_valid, .way_hit
  );

  bind cache_ctrl probe_if u_probe (.clk, .way_q);

  initial begin
    uvm_config_db #(virtual cpu_if)::set(null, "uvm_test_top.*", "cpu_vif", cif);
    uvm_config_db #(virtual line_if)::set(null, "uvm_test_top.*", "line_vif", lif);
    uvm_config_db #(virtual probe_if)::set(null, "uvm_test_top.*", "probe_vif", dut.u_ctrl.u_probe);
    run_test();
  end

  // Reset for 5 cycles. RESET: marks where warnings stop being tolerated: before
  // the first reset edge the FSM state is X and cache_ctrl's unique case warns.
  initial begin
    repeat (5) @(posedge clk);
    rst <= 1'b0;
    $display("RESET: released at %0d ns", $time);
  end

endmodule
