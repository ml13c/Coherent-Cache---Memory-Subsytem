// uart_report: prints one mode's counters as one ASCII line, through uart_tx:
//
//   <mode> <status> <cnt 0> <cnt 1> ... <cnt N_PERF-1>\r\n
//
//   mode    P (private), F (false sharing), T (true sharing)
//   status  ok / ER: the traffic generators' self-check; -- in true sharing,
//           where it is not checked (lost updates are legal)
//   cnt i   8 hex digits, counter i in cache_pkg order (PERF_*)
//
// Example: "F ok 00000065 00000064 ..."  (186 characters with CR LF)
// `vals`, `mode` and `ok` must hold stable while busy.

module uart_report
  import cache_pkg::*;
  import demo_pkg::*;
#(
  parameter int unsigned CLK_DIV = 694
) (
  input  logic  clk,
  input  logic  rst,
  input  logic  start,           // pulse: print one line
  input  mode_e mode,
  input  logic  ok,
  input  perf_t vals [N_PERF],
  output logic  busy,
  output logic  tx
);

  localparam int unsigned NIBBLES = PERF_W / 4;           // hex digits per counter
  localparam int unsigned HEAD    = 4;                    // "<mode> <st><st>"
  localparam int unsigned IDX_W   = $clog2(N_PERF);
  localparam int unsigned NIB_W   = $clog2(NIBBLES);
  localparam int unsigned HEAD_W  = $clog2(HEAD);

  typedef enum logic [2:0] {R_IDLE, R_HEAD, R_SEP, R_HEX, R_CR, R_LF} rep_state_e;

  rep_state_e         state_q;
  logic [HEAD_W-1:0]  head_q;   // character within the header
  logic [IDX_W-1:0]   idx_q;    // counter being printed
  logic [NIB_W-1:0]   nib_q;    // hex digit, most significant first

  logic               tx_valid, tx_ready, tx_hs;
  logic [7:0]         tx_data;
  logic [7:0]         st_char [2];
  perf_t              val;

  assign tx_hs = tx_valid && tx_ready;
  assign val   = vals[idx_q];

  // Status characters
  always_comb begin
    if (mode == M_TRUE) begin st_char[0] = "-"; st_char[1] = "-"; end
    else if (ok)        begin st_char[0] = "o"; st_char[1] = "k"; end
    else                begin st_char[0] = "E"; st_char[1] = "R"; end
  end

  // The character for the current position
  always_comb begin
    tx_data = CH_SPACE;
    unique case (state_q)
      R_HEAD: unique case (head_q)
        HEAD_W'(0): tx_data = mode_char(mode);
        HEAD_W'(1): tx_data = CH_SPACE;
        HEAD_W'(2): tx_data = st_char[0];
        default:    tx_data = st_char[1];
      endcase
      R_HEX:  tx_data = hex_char(val[(NIBBLES - 1 - nib_q) * 4 +: 4]);
      R_CR:   tx_data = CH_CR;
      R_LF:   tx_data = CH_LF;
      default: tx_data = CH_SPACE;  // R_SEP (R_IDLE sends nothing)
    endcase
  end

  assign tx_valid = (state_q != R_IDLE);

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q <= R_IDLE;
      head_q  <= '0;
      idx_q   <= '0;
      nib_q   <= '0;
    end else begin
      unique case (state_q)
        R_IDLE: if (start) begin
          state_q <= R_HEAD;
          head_q  <= '0;
          idx_q   <= '0;
        end
        R_HEAD: if (tx_hs) begin
          head_q <= head_q + 1'b1;
          if (head_q == HEAD_W'(HEAD - 1)) state_q <= R_SEP;
        end
        R_SEP:  if (tx_hs) begin
          nib_q   <= '0;
          state_q <= R_HEX;
        end
        R_HEX:  if (tx_hs) begin
          nib_q <= nib_q + 1'b1;
          if (nib_q == NIB_W'(NIBBLES - 1)) begin
            idx_q   <= idx_q + 1'b1;
            state_q <= (idx_q == IDX_W'(N_PERF - 1)) ? R_CR : R_SEP;
          end
        end
        R_CR:   if (tx_hs) state_q <= R_LF;
        R_LF:   if (tx_hs) state_q <= R_IDLE;
        default: state_q <= R_IDLE;
      endcase
    end
  end

  assign busy = (state_q != R_IDLE);

  uart_tx #(.CLK_DIV(CLK_DIV)) u_tx (
    .clk, .rst, .valid(tx_valid), .ready(tx_ready), .data(tx_data), .tx
  );

endmodule
