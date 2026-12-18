// tag_array: tag and line state for every set and way, and the LRU bit of every
// set. Storage only, no policy: the controller decides what to write.
// Read is combinational so the controller can compare tags and pick a victim in
// the cycle a request is accepted. State and LRU reset (to I and way 0); tags need
// no reset because the tag of an I line is never used.
// lru[s] names the way to evict next in set s. With WAYS = 1 it is always 0 and
// synthesis removes it.
// Two write ports. The state port writes one line's state (store hits, snoops,
// WriteBacks, fills, upgrades). The tag port writes one line's tag and is used
// only by fills, which write both ports in the same cycle at the same line. The
// tag port has its own index and way so that the enables of the tag flops never
// depend on the same-cycle tag compare: a store hit or snoop picks its way by
// that compare, a fill does not.

module tag_array
  import cache_pkg::*;
(
  input  logic   clk,
  input  logic   rst,

  // Read: all ways of one set, and that set's LRU bit
  input  index_t rd_index,
  output tag_t   rd_tag   [WAYS],
  output mesi_e  rd_state [WAYS],
  output way_t   rd_lru,

  // State write: one way of one set
  input  logic   wr_en,
  input  index_t wr_index,
  input  way_t   wr_way,
  input  mesi_e  wr_state,

  // Tag write: one way of one set
  input  logic   wr_tag_en,
  input  index_t wr_tag_index,
  input  way_t   wr_tag_way,
  input  tag_t   wr_tag,

  // LRU write: one set
  input  logic   lru_wr_en,
  input  index_t lru_wr_index,
  input  way_t   lru_wr_data
);

  // One LRU bit per set is exact LRU only for 2 ways. More ways need tree-PLRU.
  if (WAYS > 2) begin : g_ways_check
    $error("tag_array: WAYS must be 1 or 2 (LRU is 1 bit per set)");
  end

  tag_t  tags   [SETS][WAYS];
  mesi_e states [SETS][WAYS];
  way_t  lru    [SETS];

  always_ff @(posedge clk) begin
    if (wr_tag_en) tags[wr_tag_index][wr_tag_way] <= wr_tag;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned s = 0; s < SETS; s++)
        for (int unsigned w = 0; w < WAYS; w++)
          states[s][w] <= MESI_I;
    end else if (wr_en) begin
      states[wr_index][wr_way] <= wr_state;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned s = 0; s < SETS; s++) lru[s] <= '0;
    end else if (lru_wr_en) begin
      lru[lru_wr_index] <= lru_wr_data;
    end
  end

  always_comb begin
    for (int unsigned w = 0; w < WAYS; w++) begin
      rd_tag[w]   = tags[rd_index][w];
      rd_state[w] = states[rd_index][w];
    end
  end

  assign rd_lru = lru[rd_index];

endmodule
