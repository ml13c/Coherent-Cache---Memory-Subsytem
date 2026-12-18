// l1_cache: one L1 data cache. Wires the controller to its two storage arrays.
// Verified on its own against the memory model (bus_gnt tied to bus_req, no
// snoops) and inside coherent_top behind snoop_bus.

module l1_cache
  import cache_pkg::*;
(
  input  logic       clk,
  input  logic       rst,

  // CPU port
  input  logic       cpu_req_valid,
  output logic       cpu_req_ready,
  input  logic       cpu_req_we,
  input  addr_t      cpu_req_addr,
  input  word_t      cpu_req_wdata,
  input  strb_t      cpu_req_strb,
  output logic       cpu_resp_valid,
  output word_t      cpu_resp_rdata,

  // Bus arbitration
  output logic       bus_req,
  input  logic       bus_gnt,

  // Snoop port
  input  logic       snoop_valid,
  input  bus_cmd_e   snoop_cmd,
  input  line_addr_t snoop_addr,
  output logic       snoop_resp_valid,
  output logic       snoop_hit,
  output logic       snoop_dirty,
  output line_t      snoop_rdata,

  // Line channel to memory or the bus (master)
  output logic       mem_req_valid,
  input  logic       mem_req_ready,
  output bus_cmd_e   mem_req_cmd,
  output line_addr_t mem_req_addr,
  output line_t      mem_req_wdata,
  input  logic       mem_resp_valid,
  output logic       mem_resp_ready,
  input  line_t      mem_resp_rdata,
  input  logic       mem_resp_shared
);

  index_t                tag_rd_index;
  tag_t                  tag_rd_tag   [WAYS];
  mesi_e                 tag_rd_state [WAYS];
  logic                  tag_wr_en;
  index_t                tag_wr_index;
  way_t                  tag_wr_way;
  mesi_e                 tag_wr_state;
  logic                  tag_wr_tag_en;
  index_t                tag_wr_tag_index;
  way_t                  tag_wr_tag_way;
  tag_t                  tag_wr_tag;
  way_t                  tag_rd_lru;
  logic                  lru_wr_en;
  index_t                lru_wr_index;
  way_t                  lru_wr_data;

  logic                  data_en;
  index_t                data_addr;
  line_strb_t            data_we    [WAYS];
  line_t                 data_wdata;
  line_t                 data_rdata [WAYS];
  logic                  data_b_en;
  index_t                data_b_addr;
  line_t                 data_b_rdata [WAYS];

  tag_array u_tags (
    .clk, .rst,
    .rd_index (tag_rd_index), .rd_tag  (tag_rd_tag), .rd_state(tag_rd_state),
    .wr_en    (tag_wr_en),     .wr_index    (tag_wr_index),     .wr_way    (tag_wr_way),
    .wr_state (tag_wr_state),
    .wr_tag_en(tag_wr_tag_en), .wr_tag_index(tag_wr_tag_index), .wr_tag_way(tag_wr_tag_way),
    .wr_tag   (tag_wr_tag),
    .rd_lru   (tag_rd_lru),
    .lru_wr_en(lru_wr_en),    .lru_wr_index(lru_wr_index), .lru_wr_data(lru_wr_data)
  );

  data_array u_data (
    .clk,
    .en  (data_en),   .addr  (data_addr),   .we(data_we), .wdata(data_wdata), .rdata(data_rdata),
    .b_en(data_b_en), .b_addr(data_b_addr), .b_rdata(data_b_rdata)
  );

  cache_ctrl u_ctrl (.*);

endmodule
