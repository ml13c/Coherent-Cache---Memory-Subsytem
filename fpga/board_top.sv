// board_top: Nexys A7-100T top level for the demo. Only board specifics live here:
//   - clock: MMCM, 100 MHz oscillator -> 80 MHz system clock. The full system
//     closes timing at 86 MHz (docs/architecture.md, Synthesis); 80 MHz leaves
//     margin. VCO = 100 MHz x 8 = 800 MHz (range 600-1200 MHz), / 10 = 80 MHz.
//   - reset: CPU_RESETN (active-low button) or MMCM not locked. Both are
//     asynchronous to the 80 MHz clock, so they pass a 2-flop synchronizer and
//     become the design's synchronous, active-high rst. The two flops power up
//     as 1 (INIT value from the declaration), so the design starts in reset.
//   - switches: 2-flop synchronizers (slow, asynchronous inputs).
// Pressing CPU_RESET reruns the whole demo.
//
// Switches: SW[1:0] mode shown (0 private, 1 false, 2 true sharing),
//           SW[6:2] counter shown (cache_pkg PERF_* order).
// LEDs:     LED[2:0] mode passed, LED[5:3] mode failed, LED[6] demo done,
//           LED[7] MMCM locked.

module board_top
  import cache_pkg::*;
  import demo_pkg::*;
#(
  parameter int unsigned N_ITER      = 100,
  parameter int unsigned MEM_LATENCY = 8,
  parameter int unsigned BAUD_DIV    = 694,  // 80 MHz / 115200 baud
  parameter int unsigned REFRESH_W   = 14    // 205 us per display digit at 80 MHz
) (
  input  logic                     CLK100MHZ,
  input  logic                     CPU_RESETN,
  input  logic [MODE_W+SEL_W-1:0]  SW,
  output logic [7:0]               LED,
  output logic [6:0]               SEG,          // CA..CG, active low
  output logic                     DP,
  output logic [7:0]               AN,
  output logic                     UART_RXD_OUT  // FPGA -> USB-UART bridge
);

  // ---------------------------------------------------------------------------
  // Clock: MMCM + global buffers
  // ---------------------------------------------------------------------------
  logic clk, clk_mmcm, clkfb, clkfb_buf, locked;

  MMCME2_BASE #(
    .BANDWIDTH          ("OPTIMIZED"),
    .CLKIN1_PERIOD      (10.0),   // 100 MHz
    .DIVCLK_DIVIDE      (1),
    .CLKFBOUT_MULT_F    (8.0),    // VCO 800 MHz
    .CLKFBOUT_PHASE     (0.0),
    .CLKOUT0_DIVIDE_F   (10.0),   // 80 MHz
    .CLKOUT0_DUTY_CYCLE (0.5),
    .CLKOUT0_PHASE      (0.0),
    .STARTUP_WAIT       ("FALSE")
  ) u_mmcm (
    .CLKIN1   (CLK100MHZ),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKFBOUTB(),
    .CLKOUT0  (clk_mmcm),
    .CLKOUT0B (),
    .CLKOUT1  (), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
    .CLKOUT4  (), .CLKOUT5 (), .CLKOUT6(),
    .LOCKED   (locked),
    .PWRDWN   (1'b0),
    .RST      (1'b0)
  );

  BUFG u_bufg_fb  (.I(clkfb),    .O(clkfb_buf));
  BUFG u_bufg_clk (.I(clk_mmcm), .O(clk));

  // ---------------------------------------------------------------------------
  // Reset and switch synchronizers
  // ---------------------------------------------------------------------------
  (* ASYNC_REG = "TRUE" *) logic rst_meta = 1'b1;
  (* ASYNC_REG = "TRUE" *) logic rst_sync = 1'b1;
  (* ASYNC_REG = "TRUE" *) logic [MODE_W+SEL_W-1:0] sw_meta, sw_sync;

  always_ff @(posedge clk) begin
    rst_meta <= !CPU_RESETN || !locked;
    rst_sync <= rst_meta;
    sw_meta  <= SW;
    sw_sync  <= sw_meta;
  end

  // ---------------------------------------------------------------------------
  // Demo
  // ---------------------------------------------------------------------------
  demo_top #(
    .N_ITER(N_ITER), .MEM_LATENCY(MEM_LATENCY), .BAUD_DIV(BAUD_DIV), .REFRESH_W(REFRESH_W)
  ) u_demo (
    .clk, .rst(rst_sync),
    .sel_mode(sw_sync[MODE_W-1:0]), .sel_idx(sw_sync[MODE_W +: SEL_W]),
    .led(LED[6:0]), .seg_n(SEG), .dp_n(DP), .an_n(AN), .uart_tx(UART_RXD_OUT)
  );

  assign LED[7] = locked;

endmodule
