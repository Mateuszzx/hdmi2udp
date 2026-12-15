# -----------------------------------------------------------------------------
# Non-project batch build: sources -> bitstream, independent of hdmi2udp.xpr.
#   vivado -mode batch -source scripts/build.tcl                 # full build
#   vivado -mode batch -source scripts/build.tcl -tclargs synth  # stop after synth
# Outputs in build/: hdmi2udp_top.bit, *.dcp, timing/utilization/CDC reports.
# -----------------------------------------------------------------------------
set stage [expr {[llength $argv] > 0 ? [lindex $argv 0] : "all"}]
set root  [file normalize [file join [file dirname [info script]] ..]]
set digi  [file join $root ip vivado-library ip]
set out   [file join $root build]
file mkdir $out

set_part xc7a50tfgg484-1

read_verilog [glob [file join $root rtl *.v]]
foreach f {DVI_Constants SyncAsync SyncAsyncReset SyncBase GlitchFilter ResyncToBUFG
           TWI_SlaveCtl EEPROM_8b InputSERDES PhaseAlign ChannelBond} {
    read_vhdl [file join $digi dvi2rgb src $f.vhd]
}
# patched copies (extra debug ports for the link diagnostics), same entity names
read_vhdl [list [file join $root rtl vendor TMDS_Decoder.vhd] [file join $root rtl vendor TMDS_Clocking.vhd] \
                [file join $root rtl vendor dvi2rgb.vhd]]
foreach f {ClockGen TMDS_Encoder OutputSERDES rgb2dvi} {
    read_vhdl [file join $digi rgb2dvi src $f.vhd]
}

read_xdc [file join $root constraints mimas_a7_m1.xdc]
read_xdc -ref dvi2rgb [file join $digi dvi2rgb src dvi2rgb.xdc]
read_xdc -ref rgb2dvi [file join $digi rgb2dvi src rgb2dvi.xdc]

set edid [file join $digi dvi2rgb src dgl_720p_cea.data]
synth_design -top hdmi2udp_top -generic "EDID_FILE=\"$edid\""
write_checkpoint -force [file join $out post_synth.dcp]
report_utilization -file [file join $out utilization_synth.rpt]
if {$stage eq "synth"} { puts "Stopped after synthesis."; return }

opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force [file join $out post_route.dcp]
report_timing_summary -max_paths 20 -file [file join $out timing_summary.rpt]
report_cdc -details -file [file join $out cdc.rpt]
report_utilization -file [file join $out utilization.rpt]
report_drc -file [file join $out drc.rpt]
write_bitstream -force [file join $out hdmi2udp_top.bit]

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "BUILD DONE  WNS=$wns  WHS=$whs  -> [file join $out hdmi2udp_top.bit]"
