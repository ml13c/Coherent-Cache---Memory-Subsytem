// l1_seq_pkg: CPU sequences for one L1.
//   l1_conflict_seq  directed, set 2: two lines A and CONFLICT. Direct-mapped this
//                    is a conflict test (loads, store hit on E, clean and dirty
//                    evictions, store miss merging a partial strobe); at 2 ways
//                    both lines fit and everything after two cold misses hits.
//   l1_lru_seq       directed, set 5: three lines T0, T1, T2. The victim must be
//                    the least recently used line, store hits count as uses, LRU
//                    is set (not flipped); dirty victims of a load and a store.
//   l1_rand_seq      constrained random: STORE_PCT% stores with random non-zero
//                    strobes; addresses from five modes; about half back-to-back.

`include "uvm_macros.svh"

package l1_seq_pkg;
  import uvm_pkg::*;
  import cache_pkg::*;
  import cpu_agent_pkg::*;

  class l1_base_seq extends uvm_sequence #(cpu_item);
    `uvm_object_utils(l1_base_seq)

    function new(string name = "l1_base_seq");
      super.new(name);
    endfunction

    // One request with a fixed address and type. wait_resp = 0 lets the next
    // request follow back-to-back.
    protected task send(addr_t a, logic w, word_t d, strb_t s, bit wr);
      cpu_item t = cpu_item::type_id::create("t");
      start_item(t);
      if (!t.randomize() with { addr == local::a; we == local::w; wait_resp == local::wr;
                                local::w -> (wdata == local::d && strb == local::s); })
        `uvm_fatal("RAND", "cpu_item randomize failed")
      finish_item(t);
    endtask

    protected task load(addr_t a, bit wr = 1);
      send(a, 1'b0, '0, '0, wr);
    endtask

    protected task store(addr_t a, word_t d, strb_t s, bit wr = 1);
      send(a, 1'b1, d, s, wr);
    endtask
  endclass

  class l1_conflict_seq extends l1_base_seq;
    `uvm_object_utils(l1_conflict_seq)

    localparam addr_t A        = 32'h0000_1040;          // set 2
    localparam addr_t CONFLICT = A + SETS * LINE_BYTES;  // same set, next tag

    function new(string name = "l1_conflict_seq");
      super.new(name);
    endfunction

    task body();
      // Loads. A (cold), A, A+4 (hits), CONFLICT, A (conflict misses at 1 way),
      // then A+8, A+12, A+28 back-to-back (hits).
      load(A);
      load(A);
      load(A + 4);
      load(CONFLICT);
      load(A);
      load(A + 8, 0);
      load(A + 12, 0);
      load(A + 28);
      // Stores (comments: 1-way behavior)
      store(A + 4, 32'hA1B2_C3D4, 4'b1111, 0);      // hit on E: A becomes M
      load(A + 4);                                  // back-to-back hit sees the store
      load(CONFLICT);                               // dirty victim A: WriteBack A, BusRd
      store(A + 16, 32'h1122_3344, 4'b0101);        // clean victim: BusRdX, merge 2 bytes
      load(A + 16);                                 // hit: merged bytes
      load(A + 4);                                  // the store survived WriteBack + refetch
      store(CONFLICT + 8, 32'h5566_7788, 4'b1000);  // dirty victim A: WriteBack A, BusRdX
      load(A);                                      // dirty victim CONFLICT: WriteBack, BusRd
      load(A + 16);                                 // merged bytes after a second round trip
    endtask
  endclass

  class l1_lru_seq extends l1_base_seq;
    `uvm_object_utils(l1_lru_seq)

    localparam addr_t T0 = 32'h0000_00A0;  // set 5, unused by l1_conflict_seq
    localparam addr_t T1 = T0 + 1 * SETS * LINE_BYTES;
    localparam addr_t T2 = T0 + 2 * SETS * LINE_BYTES;

    function new(string name = "l1_lru_seq");
      super.new(name);
    endfunction

    // Comments give the 2-way behavior: way, and the LRU bit after the access.
    task body();
      load(T0);                               // cold, first invalid way 0; LRU 1
      load(T1);                               // cold, first invalid way 1; LRU 0
      load(T0);                               // hit 0; LRU 1
      load(T2);                               // evicts T1 (LRU), not T0; way 1, LRU 0
      load(T0);                               // hit 0; LRU 1
      load(T1);                               // evicts T2; way 1, LRU 0
      store(T1 + 4, 32'hC0DE_0001, 4'b1111);  // store hit 1: T1 M; LRU 0
      store(T0 + 8, 32'hC0DE_0002, 4'b0011);  // store hit 0: T0 M; LRU 1 (a store is a use)
      load(T0);                               // hit 0; LRU 1 (set to other, not flipped)
      load(T2);                               // dirty victim T1: WriteBack, BusRd; way 1, LRU 0
      store(T1, 32'hC0DE_0003, 4'b1001);      // dirty victim T0: WriteBack, BusRdX + merge; way 0
      load(T1 + 4);                           // hit: the first store survived its WriteBack
      load(T0 + 8);                           // clean victim T2; T0's store came back from memory
    endtask
  endclass

  class l1_rand_seq extends l1_base_seq;
    `uvm_object_utils(l1_rand_seq)

    localparam int unsigned N_HOT      = 4;
    localparam int unsigned N_LRU_SETS = 2;  // LRU mode: sets ...
    localparam int unsigned N_LRU_TAGS = 3;  // ... each cycling over WAYS+1 lines

    int unsigned n_req     = 3000;
    int unsigned store_pct = 40;

    local addr_t  hot[N_HOT];
    local index_t lru_set[N_LRU_SETS];
    local tag_t   lru_tag[N_LRU_TAGS];

    function new(string name = "l1_rand_seq");
      super.new(name);
    endfunction

    local function addr_t aligned(addr_t a);
      return {a[ADDR_W-1:BYTE_OFF_W], {BYTE_OFF_W{1'b0}}};
    endfunction

    // Next address. Modes: LRU sets (3 lines per set: hits and misses both depend
    // on the LRU choice), hot lines (hits), same index as the previous address
    // with a new tag (conflict misses), sequential, uniform.
    local function addr_t next_addr(addr_t prev);
      int unsigned mode = $urandom_range(99);
      tag_t        t;

      if (mode < 20) begin
        return aligned({lru_tag[$urandom_range(N_LRU_TAGS - 1)],
                        lru_set[$urandom_range(N_LRU_SETS - 1)], OFFSET_W'($urandom())});
      end else if (mode < 45) begin
        return aligned(hot[$urandom_range(N_HOT - 1)] | addr_t'($urandom_range(LINE_BYTES - 1)));
      end else if (mode < 60) begin
        // Half the time flip exactly one tag bit: a tag compare that ignores any
        // single bit only fails when two tags differ in just that bit. Otherwise a
        // nonzero offset guarantees a different tag without a retry loop.
        if ($urandom_range(1)) t = get_tag(prev) ^ (tag_t'(1) << $urandom_range(TAG_W - 1));
        else                   t = get_tag(prev) + tag_t'($urandom_range((1 << TAG_W) - 1, 1));
        return aligned({t, get_index(prev), OFFSET_W'($urandom())});
      end else if (mode < 80) begin
        return prev + WORD_BYTES;
      end else begin
        return aligned($urandom());
      end
    endfunction

    task body();
      addr_t a;

      foreach (hot[i]) hot[i] = {get_line_addr(addr_t'($urandom())), OFFSET_W'(0)};
      foreach (lru_set[i]) lru_set[i] = index_t'($urandom());
      lru_tag[0] = tag_t'($urandom());
      for (int unsigned i = 1; i < N_LRU_TAGS; i++) lru_tag[i] = lru_tag[0] + tag_t'(i);  // distinct

      a = aligned($urandom());
      for (int unsigned n = 0; n < n_req; n++) begin
        cpu_item t = cpu_item::type_id::create("t");
        logic    w;
        a = next_addr(a);
        w = ($urandom_range(99) < store_pct);
        start_item(t);
        // Data, strobe (non-zero for stores) and wait_resp are random.
        if (!t.randomize() with { addr == local::a; we == local::w; })
          `uvm_fatal("RAND", "cpu_item randomize failed")
        finish_item(t);
      end
    endtask
  endclass

endpackage
