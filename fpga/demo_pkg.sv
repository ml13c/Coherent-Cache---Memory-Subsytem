// demo_pkg: constants and helpers for the board demo (fpga/).
// The demo runs the false-sharing experiment of coh_perf_test in hardware: both
// traffic generators run the same load/store loop at once, in three modes.

package demo_pkg;
  import cache_pkg::*;

  // Sharing modes, run in this order after every reset.
  typedef enum logic [1:0] {
    M_PRIVATE = 2'd0,  // each CPU has its own line
    M_FALSE   = 2'd1,  // different words of one line
    M_TRUE    = 2'd2   // the same word
  } mode_e;
  localparam int unsigned N_MODES = 3;
  localparam int unsigned MODE_W  = 2;
  localparam int unsigned SEL_W   = $clog2(N_PERF);  // switches that pick the displayed counter

  // Demo lines (line address = byte address / LINE_BYTES). Different sets, so the
  // modes never evict each other's lines; every line fits the 64-line memory.
  localparam int unsigned LINE_PRIVATE = 40;  // + CPU id: 40, 41
  localparam int unsigned LINE_FALSE   = 42;  // word = CPU id
  localparam int unsigned LINE_TRUE    = 43;  // word 0

  // Byte address of CPU `id`'s word in mode `m`.
  function automatic addr_t demo_addr(mode_e m, int unsigned id);
    int unsigned line, word;
    unique case (m)
      M_PRIVATE: begin line = LINE_PRIVATE + id; word = 0;  end
      M_FALSE:   begin line = LINE_FALSE;        word = id; end
      default:   begin line = LINE_TRUE;         word = 0;  end
    endcase
    return addr_t'(line * LINE_BYTES + word * WORD_BYTES);
  endfunction

  // ASCII
  localparam logic [7:0] CH_SPACE = 8'h20;
  localparam logic [7:0] CH_CR    = 8'h0D;
  localparam logic [7:0] CH_LF    = 8'h0A;

  // Mode letter for the UART report: P, F, T.
  function automatic logic [7:0] mode_char(mode_e m);
    unique case (m)
      M_PRIVATE: return "P";
      M_FALSE:   return "F";
      default:   return "T";
    endcase
  endfunction

  // One hex digit as ASCII: 0-9, A-F.
  function automatic logic [7:0] hex_char(logic [3:0] n);
    return (n < 4'd10) ? 8'("0") + 8'(n) : 8'("A") + 8'(n) - 8'd10;
  endfunction

endpackage
