# build_bd.tcl
# Vivado Block Design and Bitstream Generator Script
#
# Run with:
#   cd vivado && vivado -mode batch -source build_bd.tcl
#
# Environment variables supported:
#   FCLK_MHZ: Target fabric clock frequency in MHz (defaults to 150.000000)
#   XPART: Target device part (defaults to xc7z020clg400-1)

set part [expr {[info exists ::env(XPART)] ? $::env(XPART) : "xc7z020clg400-1"}]
set freq_mhz [expr {[info exists ::env(FCLK_MHZ)] ? $::env(FCLK_MHZ) : "150.000000"}]
set freq_tag [format "%.0fMHz" $freq_mhz]

puts "=========================================================="
# Clock period in ns (used for reports)
set period_ns [expr {1000.0 / $freq_mhz}]
puts " Starting Block Design build"
set top system_wrapper
puts "   part       = $part"
puts "   clock freq = $freq_mhz MHz"
puts "   period     = [format %.3f $period_ns] ns"
puts "=========================================================="

# Create project
create_project -force system ./system -part $part

# Read all RTL sources from HDL directory
add_files ../hdl/chacha20_qround.sv
add_files ../hdl/chacha20_core.sv
add_files ../hdl/hchacha20.sv
add_files ../hdl/chacha20_keystream.sv
add_files ../hdl/chacha20_keystream_pipe.sv
add_files ../hdl/poly1305_modmul.sv
add_files ../hdl/poly1305_mac.sv
add_files ../hdl/xor_stage.sv
add_files ../hdl/tag_compare.sv
add_files ../hdl/axis_skid.sv
add_files ../hdl/xchacha20_poly1305.sv
add_files ../hdl/xchacha20_poly1305_axil.sv
add_files ../hdl/xchacha20_poly1305_axil_v.v
update_compile_order -fileset sources_1

# Create Block Design
create_bd_design "system"

# 1. Instantiate & Configure Processing System (PS7)
set ps7_vlnv [lindex [get_ipdefs -filter {NAME == processing_system7}] 0]
create_bd_cell -type ip -vlnv $ps7_vlnv processing_system7_0
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable" }  [get_bd_cells processing_system7_0]

# Enable fabric interrupts
set_property -dict [list CONFIG.PCW_USE_FABRIC_INTERRUPT {1} CONFIG.PCW_IRQ_F2P_INTR {1}] [get_bd_cells processing_system7_0]

# Enable separate High-Performance slave ports for DMA transfers to DDR.
# MM2S uses HP0 and S2MM uses HP1 so Vivado can generate independent,
# Zynq-compatible AXI interconnect and width-conversion paths.
set_property -dict [list \
  CONFIG.PCW_USE_S_AXI_HP0 {1} \
  CONFIG.PCW_USE_S_AXI_HP1 {1} \
] [get_bd_cells processing_system7_0]

# Set fabric clock frequency
set_property -dict [list CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $freq_mhz] [get_bd_cells processing_system7_0]

# 2. Instantiate custom AEAD wrapper as a Module Reference
create_bd_cell -type module -reference xchacha20_poly1305_axil_v xchacha20_poly1305_axil_0

# 3. Instantiate and Configure AXI DMA
# Simple DMA mode (no SG), with 128-bit stream and memory-mapped interfaces.
# Vivado AXI automation inserts the required 128-to-64-bit conversion at each
# Zynq HP port.
set dma_vlnv [lindex [get_ipdefs -filter {NAME == axi_dma}] 0]
create_bd_cell -type ip -vlnv $dma_vlnv axi_dma_0
# A 21-bit length supports transfers up to 2 MiB - 1 byte, including the
# 1 MiB board benchmark, while shortening the S2MM byte-count carry chains.
set_property -dict [list \
  CONFIG.c_include_sg {0} \
  CONFIG.c_sg_include_stscntrl_strm {0} \
  CONFIG.c_include_mm2s {1} \
  CONFIG.c_include_s2mm {1} \
  CONFIG.c_m_axi_mm2s_data_width {128} \
  CONFIG.c_m_axis_mm2s_tdata_width {128} \
  CONFIG.c_m_axi_s2mm_data_width {128} \
  CONFIG.c_s_axis_s2mm_tdata_width {128} \
  CONFIG.c_mm2s_burst_size {16} \
  CONFIG.c_s2mm_burst_size {16} \
  CONFIG.c_sg_length_width {21} \
] [get_bd_cells axi_dma_0]

# 4. Automate AXI-Lite control paths (GP0 Master Port)
# Connects GP0 -> Interconnect -> [Core Register File, AXI DMA Register File]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/processing_system7_0/M_AXI_GP0} Slave {/xchacha20_poly1305_axil_0/s_axi} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}}  [get_bd_intf_pins xchacha20_poly1305_axil_0/s_axi]

apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/processing_system7_0/M_AXI_GP0} Slave {/axi_dma_0/S_AXI_LITE} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}}  [get_bd_intf_pins axi_dma_0/S_AXI_LITE]

# 5. Let Vivado automate the DMA memory paths into the Zynq HP ports.
# This is the same proven connection pattern used by the Science Eye design.
# Using one HP port per direction also avoids read/write arbitration in a
# manually instantiated shared interconnect.
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/axi_dma_0/M_AXI_MM2S} Slave {/processing_system7_0/S_AXI_HP0} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} [get_bd_intf_pins processing_system7_0/S_AXI_HP0]

apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/axi_dma_0/M_AXI_S2MM} Slave {/processing_system7_0/S_AXI_HP1} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} [get_bd_intf_pins processing_system7_0/S_AXI_HP1]

# 6. Wires AXI-Stream data paths
# MM2S Stream -> Core s_axis, Core m_axis -> S2MM Stream
connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXIS_MM2S] [get_bd_intf_pins xchacha20_poly1305_axil_0/s_axis]
connect_bd_intf_net [get_bd_intf_pins xchacha20_poly1305_axil_0/m_axis] [get_bd_intf_pins axi_dma_0/S_AXIS_S2MM]

# 7. Wire interrupts from DMA to PS7 via xlconcat
create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat xlconcat_0
set_property -dict [list CONFIG.NUM_PORTS {2}] [get_bd_cells xlconcat_0]
connect_bd_net [get_bd_pins axi_dma_0/mm2s_introut] [get_bd_pins xlconcat_0/In0]
connect_bd_net [get_bd_pins axi_dma_0/s2mm_introut] [get_bd_pins xlconcat_0/In1]
connect_bd_net [get_bd_pins xlconcat_0/dout] [get_bd_pins processing_system7_0/IRQ_F2P]

# 8. Complete block design wrapper setup
set bd_file [get_files system.bd]
set wrapper_path [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper_path
set_property top system_wrapper [current_fileset]

# Assign address maps for unassigned segments
assign_bd_address

# Validate Design
validate_bd_design
save_bd_design

# 9. Synthesis & Implementation
launch_runs synth_1 -jobs 4
wait_on_run synth_1

# Check for synthesis success
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    puts "ERROR: Synthesis failed."
    exit 1
}

# Explore timing-oriented placement and routing alternatives for the dense
# 100-DSP crypto datapath and AXI DMA integration.
set_property strategy Performance_Explore [get_runs impl_1]
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

# Check for implementation success
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "ERROR: Implementation / Bitstream generation failed."
    exit 1
}

# 10. Report full-system timing and utilization summary
open_run impl_1

set rpt "../vivado/reports_bd/$freq_tag"
file mkdir $rpt

report_timing_summary  -max_paths 20 -file $rpt/post_route_timing_summary.rpt
report_utilization     -hierarchical -file $rpt/post_route_utilization.rpt
report_power                          -file $rpt/post_route_power.rpt
report_drc                            -file $rpt/post_route_drc.rpt
report_timing -setup -nworst 1 -max_paths 30 -input_pins -file $rpt/post_route_worst_setup.rpt

# Write one-line hardware summary for timing checks
set paths [get_timing_paths -delay_type max -nworst 1 -max_paths 1]
set wns   [get_property SLACK [lindex $paths 0]]
set achieved [expr {1000.0 / ($period_ns - $wns)}]
set met [expr {$wns >= 0 ? "yes" : "no"}]

set sf [open $rpt/summary.txt w]
puts $sf "part=$part top=$top period_ns=$period_ns wns_ns=$wns fmax_mhz=[format %.1f $achieved] timing_met=$met"
close $sf

puts "=========================================================="
puts " Vivado full system build completed."
puts "   setup WNS = $wns ns"
puts "   Timing Met = $met"
puts "   Summary file in $rpt/summary.txt"
puts "=========================================================="

# Export frequency-qualified artifacts so timing experiments cannot overwrite a
# known-good deployment. The generic system.bit/system.hwh aliases are updated
# only by timing-clean builds.
set xsa_path [format "system_wrapper_%s.xsa" $freq_tag]
set bit_path [format "../deploy/system_%s.bit" $freq_tag]
set hwh_path [format "../deploy/system_%s.hwh" $freq_tag]
write_hw_platform -fixed -include_bit -force -file $xsa_path
file copy -force ./system/system.gen/sources_1/bd/system/hw_handoff/system.hwh $hwh_path
file copy -force ./system/system.runs/impl_1/system_wrapper.bit $bit_path

puts "Frequency-qualified deploy artifacts written to $bit_path and $hwh_path"
if {$met eq "yes"} {
    file copy -force $hwh_path ../deploy/system.hwh
    file copy -force $bit_path ../deploy/system.bit
    puts "Timing met; generic deploy/system.bit and deploy/system.hwh updated."
} else {
    puts "Timing not met; generic deploy/system.bit and deploy/system.hwh left unchanged."
}
