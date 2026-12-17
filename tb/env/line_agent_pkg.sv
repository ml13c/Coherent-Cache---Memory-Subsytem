// line_agent_pkg: passive monitor for one line channel (line_if). It publishes
// every accepted request with the number of cycles it waited for req_ready.
// The responder is the memory model (mem_pkg), not a UVM driver.

`include "uvm_macros.svh"

package line_agent_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;

  class line_item extends uvm_sequence_item;
    bus_cmd_e    cmd;
    line_addr_t  addr;
    line_t       wdata;
    int unsigned stall_cycles;  // cycles with valid && !ready before acceptance

    `uvm_object_utils(line_item)

    function new(string name = "line_item");
      super.new(name);
    endfunction

    function string convert2string();
      return $sformatf("%s 0x%0h", cmd.name(), addr);
    endfunction
  endclass

  class line_monitor extends uvm_monitor;
    `uvm_component_utils(line_monitor)

    uvm_analysis_port #(line_item) ap;

    virtual line_if vif;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual line_if)::get(this, "", "line_vif", vif))
        `uvm_fatal("NOVIF", "line_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      int unsigned stall = 0;
      forever begin
        @(vif.mon_cb);
        if (vif.mon_cb.rst) begin
          stall = 0;
          continue;
        end
        if (vif.mon_cb.req_valid) begin
          if (vif.mon_cb.req_ready) begin
            line_item t = line_item::type_id::create("t");
            t.cmd          = vif.mon_cb.req_cmd;
            t.addr         = vif.mon_cb.req_addr;
            t.wdata        = vif.mon_cb.req_wdata;
            t.stall_cycles = stall;
            ap.write(t);
            stall = 0;
          end else begin
            stall++;
          end
        end
      end
    endtask
  endclass

endpackage
