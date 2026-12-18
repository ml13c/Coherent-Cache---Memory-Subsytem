# synth_ooc.tcl: out-of-context synthesis and implementation of one RTL top on
# the Nexys A7-100T part, with a timing and utilization summary.
#
# Usage (from the repo root):
#   vivado -mode batch -source syn/synth_ooc.tcl -tclargs [top] [period_ns] [ways] [effort]
#   defaults: top = l1_cache, period = 10.0 (100 MHz), ways = 2 (sets CACHE_WAYS),
#   effort = default (Vivado's default directives) or explore (timing-driven
#   directives at every step plus a post-route phys_opt; same RTL, longer run)
# Output: syn/out/<top>_w<ways>[_explore]/ (ignored by git): reports, checkpoint,
# summary.txt. Run it from syn/out/ so Vivado's side files land there too.
#
# Sources: every rtl/ line of sim/files.f, so synthesis and simulation always see
# the same files. Constraints (out of context, so there are no pins):
#   - clk: the given period
#   - every other input arrives 1.0 ns after the edge, every output is needed
#     1.0 ns before it: the neighbouring blocks (CPU, memory, bus) are assumed to
#     be registered, with 1 ns for their clock-to-out/setup and routing. Without
#     this, paths that start at the CPU port (address -> tag compare -> RAM write
#     enable) would not be timed at all.

set repo   [file normalize [file join [file dirname [info script]] ..]]
set top    [expr {[llength $argv] > 0 ? [lindex $argv 0] : "l1_cache"}]
set period [expr {[llength $argv] > 1 ? [lindex $argv 1] : 10.0}]
set part   xc7a100tcsg324-1
set ways   [expr {[llength $argv] > 2 ? [lindex $argv 2] : 2}]
set effort [expr {[llength $argv] > 3 ? [lindex $argv 3] : "default"}]
set io_dly 1.0
set out    [file join $repo syn out ${top}_w$ways[expr {$effort eq "explore" ? "_explore" : ""}]]
file mkdir $out

set fh [open [file join $repo sim files.f] r]
foreach line [split [read $fh] "\n"] {
  set line [string trim $line]
  if {[string match "rtl/*" $line]} { read_verilog -sv [list [file join $repo $line]] }
}
close $fh

set xdc [file join $out ooc.xdc]
set fh [open $xdc w]
puts $fh "create_clock -name clk -period $period \[get_ports clk\]"
puts $fh "set_input_delay  -clock clk $io_dly \[get_ports -filter {DIRECTION == IN && NAME != clk}\]"
puts $fh "set_output_delay -clock clk $io_dly \[get_ports -filter {DIRECTION == OUT}\]"
close $fh
read_xdc -mode out_of_context [list $xdc]

if {$effort eq "explore"} {
  synth_design -top $top -part $part -mode out_of_context -verilog_define CACHE_WAYS=$ways \
               -directive PerformanceOptimized
} else {
  synth_design -top $top -part $part -mode out_of_context -verilog_define CACHE_WAYS=$ways
}
report_utilization        -file [file join $out synth_utilization.rpt]
report_timing_summary     -file [file join $out synth_timing.rpt]

if {$effort eq "explore"} {
  opt_design      -directive Explore
  place_design    -directive ExtraTimingOpt
  phys_opt_design -directive AggressiveExplore
  route_design    -directive AggressiveExplore
  phys_opt_design -directive AggressiveExplore
} else {
  opt_design
  place_design
  phys_opt_design
  route_design
}
write_checkpoint -force   [file join $out routed.dcp]
report_utilization        -file [file join $out utilization.rpt]
report_utilization -hierarchical -file [file join $out utilization_hier.rpt]
report_ram_utilization    -file [file join $out ram.rpt]
report_timing_summary     -file [file join $out timing_summary.rpt]
report_timing -max_paths 10 -nworst 1 -sort_by group -input_pins -file [file join $out timing_paths.rpt]
report_timing -max_paths 5 -from [all_registers] -to [all_registers] -input_pins -file [file join $out timing_reg2reg.rpt]

# Summary: the numbers that go into the docs.
set wns  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
set fmax [format %.1f [expr {1000.0 / ($period - $wns)}]]
set cp   [get_timing_paths -max_paths 1 -nworst 1 -setup]
set r2r  [get_timing_paths -max_paths 1 -nworst 1 -setup -from [all_registers] -to [all_registers]]
# Used count of one row of the utilization report, e.g. "Slice LUTs".
set util [report_utilization -return_string]
proc util_row {util row} {
  if {[regexp "\\|\\s*$row\\s*\\|\\s*(\[0-9.\]+)" $util -> n]} { return $n }
  return ?
}

set fh [open [file join $out summary.txt] w]
puts $fh "top=$top ways=$ways part=$part period=${period}ns io_delay=${io_dly}ns effort=$effort"
puts $fh "WNS=${wns}ns WHS=${whs}ns Fmax_estimate=${fmax}MHz"
puts $fh "LUT=[util_row $util {Slice LUTs}] LUTRAM=[util_row $util {LUT as Memory}] FF=[util_row $util {Slice Registers}] BRAM_tiles=[util_row $util {Block RAM Tile}] F7=[util_row $util {F7 Muxes}] F8=[util_row $util {F8 Muxes}]"
puts $fh "critical: [get_property STARTPOINT_PIN $cp] -> [get_property ENDPOINT_PIN $cp] slack=[get_property SLACK $cp] levels=[get_property LOGIC_LEVELS $cp] datapath=[get_property DATAPATH_DELAY $cp]"
puts $fh "reg2reg:  [get_property STARTPOINT_PIN $r2r] -> [get_property ENDPOINT_PIN $r2r] slack=[get_property SLACK $r2r] levels=[get_property LOGIC_LEVELS $r2r] datapath=[get_property DATAPATH_DELAY $r2r]"
close $fh
set fh [open [file join $out summary.txt] r]
puts [read $fh]
close $fh
