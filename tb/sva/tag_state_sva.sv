// tag_state_sva: line-state and LRU rules, bound into tag_array.
// Write-port checks: old_tag/old_state are the entry the tag port overwrites.
// Every state change goes through the state port (reset only clears to I), so
// checking writes covers every transition.
// Whole-array checks: tags/states/lru are the storage itself, checked every cycle
// in every set.
// SINGLE = 1 (one cache, no snoops) adds two rules that only hold without a peer.

module tag_state_sva
  import cache_pkg::*;
#(
  parameter string NAME   = "tags",
  parameter bit    SINGLE = 1
) (
  input logic   clk,
  input logic   rst,
  input logic   wr_en,
  input index_t wr_index,
  input way_t   wr_way,
  input mesi_e  wr_state,
  input logic   wr_tag_en,
  input index_t wr_tag_index,
  input way_t   wr_tag_way,
  input tag_t   wr_tag,
  input tag_t   old_tag,
  input mesi_e  old_state,
  input tag_t   tags   [SETS][WAYS],
  input mesi_e  states [SETS][WAYS],
  input way_t   lru    [SETS]
);

  // A dirty line may change state (store hit M -> M, WriteBack done M -> I, snoop
  // M -> S/I) but is never replaced by another line: only a fill writes a tag, and
  // a fill must never land on an M line (its WriteBack sets it to I first).
  a_no_dirty_overwrite: assert property (@(posedge clk) disable iff (rst)
    wr_tag_en |-> old_state != MESI_M)
    else $error("%s: [a_no_dirty_overwrite] set %0d way %0d: M line tag 0x%0h overwritten by tag 0x%0h without WriteBack",
                NAME, wr_tag_index, wr_tag_way, old_tag, wr_tag);

  // A new tag always comes with the state of the new line, at the same set and way
  // (the two ports exist only for timing).
  a_tag_with_state: assert property (@(posedge clk) disable iff (rst)
    wr_tag_en |-> wr_en && wr_index == wr_tag_index && wr_way == wr_tag_way)
    else $error("%s: [a_tag_with_state] tag write to set %0d way %0d without a state write there (state port: en %0b set %0d way %0d)",
                NAME, wr_tag_index, wr_tag_way, wr_en, wr_index, wr_way);

  // One cache: memory ties resp_shared to 0, so no line can be S.
  if (SINGLE) begin : g_single_s
    a_no_s_single: assert property (@(posedge clk) disable iff (rst)
      wr_en |-> wr_state != MESI_S)
      else $error("%s: [a_no_s_single] set %0d way %0d written to S in single-cache mode", NAME, wr_index, wr_way);
  end

  // Per-set flags, computed from the storage and then sampled by the assertions.
  // (Calling a function on the arrays inside the property would read them after
  // the clock edge while the rest of the property reads them before it.)
  logic dup_tag    [SETS];  // two valid ways hold the same tag
  logic any_inv    [SETS];  // some way is invalid
  logic lru_bad    [SETS];  // a way is invalid but LRU points at a valid way

  always_comb begin
    for (int unsigned s = 0; s < SETS; s++) begin
      any_inv[s] = 1'b0;
      dup_tag[s] = 1'b0;
      for (int unsigned a = 0; a < WAYS; a++) begin
        if (!is_valid(states[s][a])) any_inv[s] = 1'b1;
        for (int unsigned b = a + 1; b < WAYS; b++)
          if (is_valid(states[s][a]) && is_valid(states[s][b]) && tags[s][a] == tags[s][b])
            dup_tag[s] = 1'b1;
      end
      lru_bad[s] = any_inv[s] && is_valid(states[s][lru[s]]);
    end
  end

  for (genvar s = 0; s < SETS; s++) begin : g_set
    // Two valid copies of one line: a lookup could hit both ways, and a store
    // would update only one of them.
    a_no_dup_tag: assert property (@(posedge clk) disable iff (rst)
      !dup_tag[s])
      else $error("%s: [a_no_dup_tag] set %0d holds one tag in more than one valid way", NAME, s);

    // One cache: lines become invalid only by WriteBack of the LRU victim, so an
    // invalid way is always the LRU way. With a peer, a snoop can invalidate the
    // MRU way; first-invalid victim selection (cache_ctrl) then keeps the LRU line.
    if (SINGLE) begin : g_single_lru
      a_lru_on_invalid: assert property (@(posedge clk) disable iff (rst)
        !lru_bad[s])
        else $error("%s: [a_lru_on_invalid] set %0d has an invalid way but LRU points at valid way %0d",
                    NAME, s, $sampled(lru[s]));
    end
  end

endmodule
