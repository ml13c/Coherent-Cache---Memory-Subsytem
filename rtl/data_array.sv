// data_array: line data, one block RAM per way. Storage only, no policy.
// True dual-port RAM, registered reads (data arrives the cycle after en).
//   Port A: CPU lookups, store-hit writes, fills (one write enable per byte).
//   Port B: snoop reads only. A snoop never waits for port A, so its response
//           latency is fixed, and port A's output register keeps the line a
//           pending WriteBack reads from.
// All ways share each port's address, so one access reads every way of the set.

module data_array
  import cache_pkg::*;
(
  input  logic                  clk,

  // Port A: read/write
  input  logic                  en,
  input  index_t                addr,
  input  logic [LINE_BYTES-1:0] we    [WAYS],
  input  line_t                 wdata,
  output line_t                 rdata [WAYS],

  // Port B: read only
  input  logic                  b_en,
  input  index_t                b_addr,
  output line_t                 b_rdata [WAYS]
);

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    line_t mem [SETS];

    always_ff @(posedge clk) begin
      if (en) begin
        for (int unsigned b = 0; b < LINE_BYTES; b++)
          if (we[w][b]) mem[addr][b*8 +: 8] <= wdata[b*8 +: 8];
        rdata[w] <= mem[addr];
      end
    end

    always_ff @(posedge clk) begin
      if (b_en) b_rdata[w] <= mem[b_addr];
    end
  end

endmodule
