// cpu_agent_pkg: UVM agent for one CPU port (cpu_if).
//   cpu_item     one request and, once completed by the monitor, its response
//   cpu_driver   presents a request, holds it until accepted, optionally waits
//                for the response (wait_resp = 0 gives back-to-back requests)
//   cpu_monitor  publishes one completed cpu_item per response, with the cycles
//                of acceptance and response and the way read from probe_if
// The agent is always active. Stage 6 instantiates one per CPU.

`include "uvm_macros.svh"

package cpu_agent_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;

  class cpu_item extends uvm_sequence_item;
    rand logic  we;
    rand addr_t addr;
    rand word_t wdata;
    rand strb_t strb;
    rand bit    wait_resp;   // driver waits for the response before the next item

    // Filled in by the monitor
    word_t           rdata;
    longint unsigned accept_cycle;
    longint unsigned resp_cycle;
    way_t            way;    // controller's way for this request (probe_if)
    bit              b2b;    // accepted in the previous request's response cycle

    constraint c_aligned { addr[BYTE_OFF_W-1:0] == '0; }
    // A store writes at least one byte (a_strb_nonzero); a load carries no data.
    constraint c_payload { we -> strb != '0;
                           !we -> (strb == '0 && wdata == '0); }

    `uvm_object_utils(cpu_item)

    function new(string name = "cpu_item");
      super.new(name);
    endfunction

    function string convert2string();
      return we ? $sformatf("Store 0x%08h data 0x%08h strb %b", addr, wdata, strb)
                : $sformatf("Load 0x%08h", addr);
    endfunction
  endclass

  typedef uvm_sequencer #(cpu_item) cpu_sequencer;

  class cpu_driver extends uvm_driver #(cpu_item);
    `uvm_component_utils(cpu_driver)

    localparam int unsigned TIMEOUT = 1000;  // cycles on one handshake = hang

    virtual cpu_if vif;
    int unsigned   n_driven;  // requests accepted by the DUT

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db #(virtual cpu_if)::get(this, "", "cpu_vif", vif))
        `uvm_fatal("NOVIF", "cpu_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      vif.req_valid = 1'b0;
      do begin
        @(vif.drv_cb);
      end while (vif.drv_cb.rst);
      forever begin
        seq_item_port.get_next_item(req);
        drive(req);
        seq_item_port.item_done();
      end
    endtask

    // Present one request and hold it until accepted. With wait_resp = 0, return
    // at acceptance so the next request can follow back-to-back.
    local task drive(cpu_item t);
      int unsigned waited = 0;

      vif.drv_cb.req_valid <= 1'b1;
      vif.drv_cb.req_we    <= t.we;
      vif.drv_cb.req_addr  <= t.addr;
      vif.drv_cb.req_wdata <= t.wdata;
      vif.drv_cb.req_strb  <= t.strb;
      do begin
        @(vif.drv_cb);
        if (++waited > TIMEOUT) `uvm_fatal("HANG", {t.convert2string(), ": not accepted"})
      end while (!vif.drv_cb.req_ready);
      vif.drv_cb.req_valid <= 1'b0;
      n_driven++;

      if (t.wait_resp) begin
        waited = 0;
        do begin
          @(vif.drv_cb);
          if (++waited > TIMEOUT) `uvm_fatal("HANG", {t.convert2string(), ": not answered"})
        end while (!vif.drv_cb.resp_valid);
        repeat ($urandom_range(2)) @(vif.drv_cb);
      end
    endtask
  endclass

  class cpu_monitor extends uvm_monitor;
    `uvm_component_utils(cpu_monitor)

    uvm_analysis_port #(cpu_item) ap;

    virtual cpu_if   vif;
    virtual probe_if pvif;
    longint unsigned cycle;
    cpu_item         pending[$];  // accepted, not yet answered (at most one)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual cpu_if)::get(this, "", "cpu_vif", vif))
        `uvm_fatal("NOVIF", "cpu_vif not set")
      if (!uvm_config_db #(virtual probe_if)::get(this, "", "probe_vif", pvif))
        `uvm_fatal("NOVIF", "probe_vif not set")
    endfunction

    task run_phase(uvm_phase phase);
      forever begin
        @(vif.mon_cb);
        cycle++;
        if (vif.mon_cb.rst) continue;

        // A response belongs to an earlier request, so handle it before an accept.
        if (vif.mon_cb.resp_valid) begin
          if (pending.size() == 0) begin
            `uvm_error("PROTOCOL", "CPU response with no accepted request")
          end else begin
            cpu_item t = pending.pop_front();
            t.rdata      = vif.mon_cb.resp_rdata;
            t.resp_cycle = cycle;
            t.way        = pvif.mon_cb.way_q;
            ap.write(t);
          end
        end

        if (vif.mon_cb.req_valid && vif.mon_cb.req_ready) begin
          cpu_item t = cpu_item::type_id::create("t");
          t.we           = vif.mon_cb.req_we;
          t.addr         = vif.mon_cb.req_addr;
          t.wdata        = vif.mon_cb.req_wdata;
          t.strb         = vif.mon_cb.req_strb;
          t.accept_cycle = cycle;
          t.b2b          = vif.mon_cb.resp_valid;
          pending.push_back(t);
        end
      end
    endtask

    // Block until every accepted request has been answered.
    task wait_idle(int unsigned timeout = 1000);
      int unsigned waited = 0;
      while (pending.size() != 0) begin
        @(vif.mon_cb);
        if (++waited > timeout) `uvm_fatal("HANG", "outstanding request never answered")
      end
    endtask
  endclass

  class cpu_agent extends uvm_agent;
    `uvm_component_utils(cpu_agent)

    cpu_sequencer sqr;
    cpu_driver    drv;
    cpu_monitor   mon;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      sqr = cpu_sequencer::type_id::create("sqr", this);
      drv = cpu_driver::type_id::create("drv", this);
      mon = cpu_monitor::type_id::create("mon", this);
    endfunction

    function void connect_phase(uvm_phase phase);
      drv.seq_item_port.connect(sqr.seq_item_export);
    endfunction
  endclass

endpackage
