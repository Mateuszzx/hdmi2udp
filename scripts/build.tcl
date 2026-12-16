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

# third-party IP and generated ROM images are not in git: scripts/setup.sh
foreach f [list [file join $digi dvi2rgb src dvi2rgb.vhd] \
                [file join $root ip mjpegZero rtl mjpegzero_enc_top.v] \
                [file join $root rtl mem test_mjpeg.mem]] {
    if {![file exists $f]} {
        puts "ERROR: missing $f - run scripts/setup.sh first"
        exit 1
    }
}

set_part xc7a50tfgg484-1

read_verilog [glob [file join $root rtl *.v]]
# mjpegZero JPEG encoder (ip/mjpegZero, Apache-2.0 + Commons Clause)
set mjz [file join $root ip mjpegZero rtl]
foreach f {bram_sdp input_buffer dct_1d dct_2d quantizer huffman_encoder bitstream_packer
           jfif_writer axi4_lite_regs rgb_to_ycbcr mjpegzero_enc_top} {
    read_verilog [file join $mjz $f.v]
}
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
set mem [file join $root rtl mem test_mjpeg.mem]
set idx [file join $root rtl mem test_mjpeg_idx.mem]
synth_design -top hdmi2udp_top -generic "EDID_FILE=\"$edid\"" \
    -generic "ETH_MEM_FILE=\"$mem\"" -generic "ETH_IDX_FILE=\"$idx\""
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
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {$wns < 0 || $whs < 0} {
    # never overwrite the last good hdmi2udp_top.bit with a failing design
    write_bitstream -force [file join $out hdmi2udp_top_TIMING_FAILED.bit]
    puts "BUILD FAILED: TIMING  WNS=$wns  WHS=$whs  (see timing_summary.rpt)"
    exit 1
}
write_bitstream -force [file join $out hdmi2udp_top.bit]
puts "BUILD DONE  WNS=$wns  WHS=$whs  -> [file join $out hdmi2udp_top.bit]"
