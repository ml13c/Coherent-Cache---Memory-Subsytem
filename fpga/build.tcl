# build.tcl: non-project build of the board demo for the Nexys A7-100T, from
# sources to bitstream, with a timing and utilization summary.
#
# Usage (from the repo root):
#   mkdir -p fpga/out && cd fpga/out && vivado -mode batch -source ../build.tcl
# Output: fpga/out/ (ignored by git): board_top.bit, routed.dcp, reports,
# summary.txt. Running from fpga/out/ keeps Vivado's side files there too.
#
# Sources: every rtl/ and fpga/ line of sim/files.f (the same files the
# simulation compiles), constraints from fpga/nexys_a7.xdc. CACHE_WAYS = 2.

set repo [file normalize [file join [file dirname [info script]] ..]]
set part xc7a100tcsg324-1
set out  [file join $repo fpga out]
set bit  [file join $out board_top.bit]
file mkdir $out
file delete -force $bit   ;# never leave a bitstream from an earlier build

set fh [open [file join $repo sim files.f] r]
foreach line [split [read $fh] "\n"] {
  set line [string trim $line]
  if {[string match "rtl/*" $line] || [string match "fpga/*" $line]} {
    read_verilog -sv [list [file join $repo $line]]
  }
}
close $fh
read_xdc [list [file join $repo fpga nexys_a7.xdc]]

synth_design -top board_top -part $part -verilog_define CACHE_WAYS=2
report_utilization    -file [file join $out synth_utilization.rpt]
# Timing-driven implementation. The full system has about 0.9 ns of margin at
# 12.5 ns out of context; in context the snoop inputs come from the bus FSM, not
# from an ideal 1 ns input delay, which takes most of it.
opt_design
place_design    -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design    -directive AggressiveExplore
if {[get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] < 0} {
  phys_opt_design -directive AggressiveExplore   ;# post-route
}
write_checkpoint -force [file join $out routed.dcp]

report_clocks             -file [file join $out clocks.rpt]
report_utilization        -file [file join $out utilization.rpt]
report_utilization -hierarchical -file [file join $out utilization_hier.rpt]
report_timing_summary     -file [file join $out timing_summary.rpt]
report_timing -max_paths 10 -nworst 1 -sort_by group -input_pins -file [file join $out timing_paths.rpt]
report_drc                -file [file join $out drc.rpt]
report_methodology        -file [file join $out methodology.rpt]

# Summary: the numbers that go into the docs.
set wns  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
set cp   [get_timing_paths -max_paths 1 -nworst 1 -setup]
set clk  [get_clocks -of_objects [get_pins u_bufg_clk/O]]
set per  [get_property PERIOD $clk]
set util [report_utilization -return_string]
proc util_count {util name} {
  if {[regexp "\\|\\s*$name\\s*\\|\\s*(\[0-9.\]+)" $util -> n]} { return $n }
  return "?"
}
set fh [open [file join $out summary.txt] w]
puts $fh "top=board_top part=$part clk=[get_property NAME $clk] period=${per}ns ([format %.1f [expr {1000.0 / $per}]] MHz)"
puts $fh "WNS=${wns}ns WHS=${whs}ns timing=[expr {$wns >= 0 && $whs >= 0 ? "MET" : "FAILED"}]"
puts $fh "LUT=[util_count $util {Slice LUTs}] FF=[util_count $util {Slice Registers}] BRAM_tiles=[util_count $util {Block RAM Tile}]"
puts $fh "critical: [get_property STARTPOINT_PIN $cp] -> [get_property ENDPOINT_PIN $cp] slack=[get_property SLACK $cp] levels=[get_property LOGIC_LEVELS $cp]"
close $fh

if {$wns >= 0 && $whs >= 0} {
  write_bitstream -force $bit
} else {
  puts "build.tcl: timing not met, no bitstream"
}
puts [read [open [file join $out summary.txt] r]]
