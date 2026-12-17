// tag_probe_if: white-box read of one cache's line states, bound into tag_array
// by tb_coh. Directed coherence tests check the state of a line in each cache
// after every step through line_state(); no component holds a hierarchical path.

interface tag_probe_if
  import cache_pkg::*;
(
  input tag_t  tags   [SETS][WAYS],
  input mesi_e states [SETS][WAYS]
);

  // State of line la in this cache: I if no valid way holds it.
  function automatic mesi_e line_state(line_addr_t la);
    index_t i = line_index(la);
    for (int unsigned w = 0; w < WAYS; w++)
      if (is_valid(states[i][w]) && tags[i][w] == line_tag(la)) return states[i][w];
    return MESI_I;
  endfunction

endinterface
