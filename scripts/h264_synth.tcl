# -----------------------------------------------------------------------------
# Out-of-context synthesis + place & route of hardh264's h264topskeleton
# (intra encoder: prediction, transform loop, CAVLC, byte packer) for the
# Mimas A7 part, to read its size and how fast CLK/CLK2 can run.
#
#   cd build && ~/Xilinx/2026.2/Vivado/bin/vivado -mode batch -nojournal \
#       -log h264_synth.log -source ../scripts/h264_synth.tcl [-tclargs <CLK2 ns>]
#
# CLK2 is constrained to the given period (default 5.0 ns = 200 MHz, on
# purpose too fast), CLK to twice that; Fmax = 1 / (period - WNS).
# Results in build/h264_synth/.
# -----------------------------------------------------------------------------
set root [file normalize [file join [file dirname [info script]] ..]]
set src  [file join $root ip hardh264 src]
set out  [file join $root build h264_synth]
file mkdir $out
set p2 [expr {[llength $argv] > 0 ? [lindex $argv 0] : 5.0}]

foreach f {misc h264components h264intra4x4 h264intra8x8cc h264coretransform h264dctransform
           h264quantise h264dequantise h264invtransform h264recon h264buffer h264cavlc
           h264header h264tobytes h264topskeleton} {
    read_vhdl [file join $src $f.vhd]
}
synth_design -top h264topskeleton -part xc7a50tfgg484-1 -mode out_of_context \
    -generic IMGWIDTH=1280 -generic IMGHEIGHT=720 -generic IWBITS=9

create_clock -name clk2 -period $p2 [get_ports CLK2]
create_clock -name clk  -period [expr {2 * $p2}] [get_ports CLK]
report_utilization -file [file join $out utilization_synth.rpt]

opt_design
place_design
phys_opt_design
route_design
report_utilization -file [file join $out utilization.rpt]
report_utilization -hierarchical -file [file join $out utilization_hier.rpt]
report_timing_summary -max_paths 10 -file [file join $out timing_summary.rpt]
report_timing -max_paths 20 -sort_by group -file [file join $out timing_paths.rpt]

foreach c {clk2 clk} {
    set path [get_timing_paths -max_paths 1 -group $c -setup]
    set wns  [get_property SLACK $path]
    set per  [get_property PERIOD [get_clocks $c]]
    puts [format "H264 %-4s period %.2f ns  WNS %.3f ns  Fmax %.1f MHz  (%s -> %s)" $c $per $wns \
          [expr {1000.0 / ($per - $wns)}] [get_property STARTPOINT_PIN $path] [get_property ENDPOINT_PIN $path]]
}
