// swmr_sva: single writer, multiple readers, across both caches. Bound into
// coherent_top; the bind connects each cache's tag and state storage.
// Both caches have the same geometry, so a line can only be in the same set in
// each, and the check compares set s of one cache with set s of the other.

module swmr_sva
  import cache_pkg::*;
#(
  parameter string NAME = "coh"
) (
  input logic  clk,
  input logic  rst,
  input tag_t  tags0   [SETS][WAYS],
  input mesi_e states0 [SETS][WAYS],
  input tag_t  tags1   [SETS][WAYS],
  input mesi_e states1 [SETS][WAYS]
);

  // Per-set flag, computed here and sampled by the assertion (bugs.md #3).
  // A line held in M or E by one cache must be I in the other.
  logic swmr_bad [SETS];

  function automatic logic owned(mesi_e s);
    return s == MESI_M || s == MESI_E;
  endfunction

  always_comb begin
    for (int unsigned s = 0; s < SETS; s++) begin
      swmr_bad[s] = 1'b0;
      for (int unsigned a = 0; a < WAYS; a++)
        for (int unsigned b = 0; b < WAYS; b++)
          if (is_valid(states0[s][a]) && is_valid(states1[s][b]) && tags0[s][a] == tags1[s][b] &&
              (owned(states0[s][a]) || owned(states1[s][b])))
            swmr_bad[s] = 1'b1;
    end
  end

  for (genvar s = 0; s < SETS; s++) begin : g_set
    a_swmr: assert property (@(posedge clk) disable iff (rst)
      !swmr_bad[s])
      else $error("%s: [a_swmr] set %0d: a line is M/E in one cache and valid in the other", NAME, s);
  end

endmodule
