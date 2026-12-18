// perf_counters: one PERF_W-bit counter per event bit. Observation only: the
// events are defined by the instantiating module, and removing this block changes
// nothing else in the design.
//
// Each cycle a counter adds 1 if its event bit is high. clear sets every counter
// to 0 at the end of the cycle and wins over an event in the same cycle. Counters
// wrap at 2^PERF_W.

module perf_counters
  import cache_pkg::*;
#(
  parameter int unsigned N = 1
) (
  input  logic         clk,
  input  logic         rst,
  input  logic         clear,
  input  logic [N-1:0] ev,
  output perf_t        cnt [N]
);

  always_ff @(posedge clk) begin
    for (int unsigned i = 0; i < N; i++) begin
      if (rst || clear) cnt[i] <= '0;
      else if (ev[i])   cnt[i] <= cnt[i] + perf_t'(1);
    end
  end

endmodule
