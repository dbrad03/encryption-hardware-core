# timing_bd.tcl
#Stand-alone script to reload the implemented block design checkpoint
# and regenerate timing, utilization, power, and DRC reports.
#
# Run with:
#   cd vivado && vivado -mode batch -source timing_bd.tcl

puts "=========================================================="
puts " Reloading implemented design to regenerate reports..."
puts "=========================================================="

# 1. Open the implemented system project
open_project ./system/system.xpr
open_run impl_1

set rpt "./reports_bd"
file mkdir $rpt

# 2. Generate focused reports
puts "[*] Generating timing summary report..."
report_timing_summary  -max_paths 20 -file $rpt/post_route_timing_summary.rpt

puts "[*] Generating hierarchical utilization report..."
report_utilization     -hierarchical -file $rpt/post_route_utilization.rpt

puts "[*] Generating power report..."
report_power                          -file $rpt/post_route_power.rpt

puts "[*] Generating DRC report..."
report_drc                            -file $rpt/post_route_drc.rpt

puts "[*] Generating worst setup path details..."
report_timing -setup -nworst 1 -max_paths 30 -input_pins -file $rpt/post_route_worst_setup.rpt

# 3. Read and calculate achieved Fmax
set paths [get_timing_paths -delay_type max -nworst 1 -max_paths 1]
if {[llength $paths] > 0} {
    set wns   [get_property SLACK [lindex $paths 0]]
    # Retrieve clock period dynamically from the timing path
    set clk_obj [get_clocks -of_objects $paths]
    set period_ns [get_property PERIOD $clk_obj]
    set achieved [expr {1000.0 / ($period_ns - $wns)}]
    set met [expr {$wns >= 0 ? "yes" : "no"}]

    set sf [open $rpt/summary.txt w]
    puts $sf "part=xc7z020clg400-1 top=system_wrapper period_ns=$period_ns wns_ns=$wns fmax_mhz=[format %.1f $achieved] timing_met=$met"
    close $sf

    puts "=========================================================="
    puts " Reports regenerated successfully in $rpt"
    puts "   setup WNS = $wns ns"
    puts "   achieved Fmax = [format %.1f $achieved] MHz"
    puts "   Timing Met = $met"
    puts "=========================================================="
} else {
    puts "ERROR: No timing paths found. Check if constraints are correctly defined."
}

close_project
