# build.tcl — scripted out-of-context synthesis + implementation for the
# XChaCha20-Poly1305 AEAD. Reproducible from the command line; no GUI, no project.
#
#   cd vivado && vivado -mode batch -source build.tcl
#   XPART=xc7z020clg400-1 vivado -mode batch -source build.tcl   (override part)
#
# Target default: Digilent Zybo Z7-20 (Zynq-7020, xc7z020clg400-1).
# Top: xchacha20_poly1305_axil — pulls in the entire hierarchy (core + primitives).

set part [expr {[info exists ::env(XPART)] ? $::env(XPART) : "xc7z020clg400-1"}]
set top  xchacha20_poly1305_axil

set here [file normalize [file dirname [info script]]]
set root [file normalize $here/..]
set rpt  $here/reports
file mkdir $rpt

puts "=========================================================="
puts " XChaCha20-Poly1305 OOC build"
puts "   part = $part"
puts "   top  = $top"
puts "=========================================================="

# ---------------------------------------------------------------------------
# Read sources + constraints
# ---------------------------------------------------------------------------
read_verilog -sv [glob $root/hdl/*.sv]
read_xdc $root/xdc/xchacha20_poly1305.xdc

# ---------------------------------------------------------------------------
# Synthesis (out-of-context: no I/O buffers inserted)
# ---------------------------------------------------------------------------
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt
write_checkpoint -force $here/post_synth.dcp
report_utilization -hierarchical -file $rpt/post_synth_utilization.rpt
report_timing_summary -file $rpt/post_synth_timing.rpt

# ---------------------------------------------------------------------------
# Implementation
# ---------------------------------------------------------------------------
opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force $here/post_route.dcp

# ---------------------------------------------------------------------------
# Reports (committed artifacts)
# ---------------------------------------------------------------------------
report_utilization     -hierarchical -file $rpt/post_route_utilization.rpt
report_timing_summary  -max_paths 20 -file $rpt/post_route_timing.rpt
report_power                          -file $rpt/post_route_power.rpt
report_drc                            -file $rpt/post_route_drc.rpt
# Wider worst-path list for attributing the failing setup endpoints by module.
report_timing -setup -nworst 1 -max_paths 30 -input_pins \
    -file $rpt/post_route_worst_setup.rpt

# ---------------------------------------------------------------------------
# Headline numbers to stdout
# ---------------------------------------------------------------------------
set paths [get_timing_paths -delay_type max -nworst 1 -max_paths 1]
set wns   [get_property SLACK [lindex $paths 0]]
set period 6.667
set achieved [expr {1000.0 / ($period - $wns)}]
puts "=========================================================="
puts " RESULT  (150 MHz target, ${period} ns period)"
puts "   setup WNS   = $wns ns"
if {$wns >= 0} {
    puts "   TIMING MET — closes at 150 MHz"
} else {
    puts "   TIMING NOT MET — max achievable Fmax ≈ [format %.1f $achieved] MHz"
}
puts "   reports in: $rpt"
puts "=========================================================="

# Machine-readable one-line summary (consumed by CI / scripts).
set met [expr {$wns >= 0 ? "yes" : "no"}]
set sf [open $rpt/summary.txt w]
puts $sf "part=$part top=$top period_ns=$period wns_ns=$wns fmax_mhz=[format %.1f $achieved] timing_met=$met"
close $sf
