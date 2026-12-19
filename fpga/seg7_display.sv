// seg7_display: shows a 32-bit value as 8 hex digits on the Nexys A7's 8-digit
// common-anode display. The digits share one set of segment lines, so they are
// lit one at a time: digit d for 2^REFRESH_W cycles, then the next. At 80 MHz,
// REFRESH_W = 14 gives 205 us per digit, 610 Hz for the whole display (no flicker).
// Anodes and segments are active low and come from flops (no glitches on the pins).

module seg7_display #(
  parameter int unsigned REFRESH_W = 14
) (
  input  logic        clk,
  input  logic        rst,
  input  logic [31:0] value,
  output logic [6:0]  seg_n,   // a..g = bit 0..6 (CA..CG)
  output logic        dp_n,
  output logic [7:0]  an_n     // digit 0 = rightmost = value[3:0]
);

  localparam int unsigned DIGITS  = 8;
  localparam int unsigned DIGIT_W = $clog2(DIGITS);

  logic [REFRESH_W+DIGIT_W-1:0] cnt_q;
  logic [DIGIT_W-1:0]           digit;
  logic [3:0]                   nibble;
  logic [6:0]                   seg;    // active high, bit 6..0 = g..a

  assign digit  = cnt_q[REFRESH_W +: DIGIT_W];
  assign nibble = value[digit * 4 +: 4];

  always_comb begin
    unique case (nibble)
      4'h0: seg = 7'h3F;  4'h1: seg = 7'h06;  4'h2: seg = 7'h5B;  4'h3: seg = 7'h4F;
      4'h4: seg = 7'h66;  4'h5: seg = 7'h6D;  4'h6: seg = 7'h7D;  4'h7: seg = 7'h07;
      4'h8: seg = 7'h7F;  4'h9: seg = 7'h6F;  4'hA: seg = 7'h77;  4'hB: seg = 7'h7C;
      4'hC: seg = 7'h39;  4'hD: seg = 7'h5E;  4'hE: seg = 7'h79;  default: seg = 7'h71;  // F
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      cnt_q <= '0;
      seg_n <= '1;
      an_n  <= '1;
    end else begin
      cnt_q <= cnt_q + 1'b1;
      seg_n <= ~seg;
      an_n  <= ~(DIGITS'(1) << digit);
    end
  end

  assign dp_n = 1'b1;

endmodule
