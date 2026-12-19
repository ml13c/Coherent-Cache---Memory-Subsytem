// uart_tx: 8N1 serial transmitter. One start bit (0), 8 data bits LSB first,
// one stop bit (1); the line idles high. CLK_DIV clock cycles per bit
// (80 MHz / 115200 baud = 694).
//
// Byte input is a valid/ready handshake: a byte is taken when valid && ready, and
// ready is high only while the line is idle.

module uart_tx #(
  parameter int unsigned CLK_DIV = 694
) (
  input  logic       clk,
  input  logic       rst,
  input  logic       valid,
  output logic       ready,
  input  logic [7:0] data,
  output logic       tx
);

  localparam int unsigned FRAME_BITS = 10;  // start + 8 data + stop
  localparam int unsigned DIV_W      = $clog2(CLK_DIV);
  localparam int unsigned BIT_W      = $clog2(FRAME_BITS + 1);

  logic [FRAME_BITS-1:0] shift_q;   // bit 0 is on the line
  logic [BIT_W-1:0]      bits_q;    // bits left in the frame, 0 = idle
  logic [DIV_W-1:0]      div_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      shift_q <= '1;
      bits_q  <= '0;
      div_q   <= '0;
    end else if (bits_q == '0) begin
      if (valid) begin
        shift_q <= {1'b1, data, 1'b0};
        bits_q  <= BIT_W'(FRAME_BITS);
        div_q   <= '0;
      end
    end else if (div_q == DIV_W'(CLK_DIV - 1)) begin
      shift_q <= {1'b1, shift_q[FRAME_BITS-1:1]};
      bits_q  <= bits_q - 1'b1;
      div_q   <= '0;
    end else begin
      div_q   <= div_q + 1'b1;
    end
  end

  assign ready = (bits_q == '0);
  assign tx    = shift_q[0];

  if (CLK_DIV < 2) begin : g_bad_div
    $error("uart_tx: CLK_DIV must be >= 2");
  end

endmodule
