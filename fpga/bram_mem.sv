// bram_mem: on-chip memory on the line channel, for the board demo. It replaces
// the testbench memory model: one request at a time, a fixed latency, one beat
// per line, AXI handshake rules (docs/architecture.md, Line Channel).
//
//   BusRd / BusRdX  read the line, respond with it
//   WriteBack       write the line, respond (no data)
//   BusUpgr         never reaches memory (the bus answers it)
//   resp_shared     always 0: memory holds no copies
//
// `clear` zeroes every line, one per cycle (busy meanwhile, no request accepted),
// so every demo run starts from the same memory and simulation never reads X.
//
// Timing: request accepted (cycle 0) -> RAM read/write (cycle 0, registered) ->
// response valid at cycle LATENCY, held until resp_ready. Every output comes from
// a flop or the RAM output register.

module bram_mem
  import cache_pkg::*;
#(
  parameter int unsigned LINES   = 64,  // power of two; the line address wraps
  parameter int unsigned LATENCY = 8    // cycles from acceptance to response, >= 2
) (
  input  logic       clk,
  input  logic       rst,
  input  logic       clear,     // pulse: zero the whole memory
  output logic       busy,      // clearing

  input  logic       req_valid,
  output logic       req_ready,
  input  bus_cmd_e   req_cmd,
  input  line_addr_t req_addr,
  input  line_t      req_wdata,
  output logic       resp_valid,
  input  logic       resp_ready,
  output line_t      resp_rdata,
  output logic       resp_shared
);

  localparam int unsigned IDX_W = $clog2(LINES);
  localparam int unsigned LAT_W = $clog2(LATENCY + 1);

  typedef enum logic [1:0] {MEM_CLEAR, MEM_IDLE, MEM_WAIT, MEM_RESP} mem_state_e;

  mem_state_e        state_q;
  logic [IDX_W-1:0]  clr_idx_q;
  logic [LAT_W-1:0]  lat_q;
  line_t             ram [LINES];
  line_t             ram_q;      // RAM read register
  line_t             rdata_q;

  logic              req_hs, ram_we, ram_rd;
  logic [IDX_W-1:0]  ram_idx;
  line_t             ram_wdata;

  assign req_hs = req_valid && req_ready;

  // One RAM port: the clear sweep or the accepted request.
  always_comb begin
    ram_we    = 1'b0;
    ram_rd    = 1'b0;
    ram_idx   = req_addr[IDX_W-1:0];
    ram_wdata = req_wdata;
    if (state_q == MEM_CLEAR) begin
      ram_we    = 1'b1;
      ram_idx   = clr_idx_q;
      ram_wdata = '0;
    end else if (req_hs) begin
      ram_we    = (req_cmd == BUS_WB);
      ram_rd    = (req_cmd != BUS_WB);
    end
  end

  always_ff @(posedge clk) begin
    if (ram_we) ram[ram_idx] <= ram_wdata;
    if (ram_rd) ram_q        <= ram[ram_idx];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q   <= MEM_CLEAR;
      clr_idx_q <= '0;
      lat_q     <= '0;
      rdata_q   <= '0;
    end else begin
      unique case (state_q)
        MEM_CLEAR: begin
          clr_idx_q <= clr_idx_q + 1'b1;
          if (clr_idx_q == IDX_W'(LINES - 1)) state_q <= MEM_IDLE;
        end
        MEM_IDLE: begin
          if (clear) begin
            clr_idx_q <= '0;
            state_q   <= MEM_CLEAR;
          end else if (req_hs) begin
            lat_q   <= LAT_W'(1);
            state_q <= MEM_WAIT;
          end
        end
        MEM_WAIT: begin
          lat_q <= lat_q + 1'b1;
          if (lat_q == LAT_W'(1)) rdata_q <= ram_q;  // RAM output valid one cycle after the read
          if (lat_q == LAT_W'(LATENCY - 1)) state_q <= MEM_RESP;
        end
        MEM_RESP: if (resp_ready) state_q <= MEM_IDLE;
        default:  state_q <= MEM_IDLE;
      endcase
    end
  end

  assign busy        = (state_q == MEM_CLEAR);
  assign req_ready   = (state_q == MEM_IDLE) && !clear;
  assign resp_valid  = (state_q == MEM_RESP);
  assign resp_rdata  = rdata_q;
  assign resp_shared = 1'b0;

  // Synthesis-time parameter checks
  if (LATENCY < 2) begin : g_bad_latency
    $error("bram_mem: LATENCY must be >= 2 (RAM read register + response register)");
  end
  if ((1 << IDX_W) != LINES) begin : g_bad_lines
    $error("bram_mem: LINES must be a power of two");
  end

endmodule
