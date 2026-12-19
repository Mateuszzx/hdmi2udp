# -----------------------------------------------------------------------------
# Build hdmi2udp_top: sources -> bitstream.
#
# Batch, no project (the reference flow):
#   vivado -mode batch -source scripts/build.tcl                 # full build
#   vivado -mode batch -source scripts/build.tcl -tclargs synth  # stop after synth
#   Outputs in build/: hdmi2udp_top.bit, *.dcp, timing/utilization/CDC reports.
#
# Vivado GUI / Tcl console with hdmi2udp.xpr open:  source scripts/build.tcl
#   Refreshes the project (add_sources.tcl, incl. .env), resets synth_1, runs
#   impl_1 to write_bitstream and waits (the console is busy ~15 min). If timing
#   is met the bitstream is also copied to build/hdmi2udp_top.bit.
#
# build/hdmi2udp_top.bit is only ever written by a design that met timing.
# -----------------------------------------------------------------------------
set root  [file normalize [file join [file dirname [info script]] ..]]
set digi  [file join $root ip vivado-library ip]
set out   [file join $root build]
file mkdir $out

# Stop with an error: exit code 1 in batch mode, a Tcl error in the GUI
# (exit would close Vivado).
proc build_fail {msg} {
    puts "BUILD FAILED: $msg"
    if {[info exists ::rdi::mode] && $::rdi::mode eq "batch"} { exit 1 }
    return -code error "BUILD FAILED: $msg"
}

# third-party IP and generated ROM images are not in git: scripts/setup.sh
foreach f [list [file join $digi dvi2rgb src dvi2rgb.vhd] \
                [file join $root ip mjpegZero rtl mjpegzero_enc_top.v] \
                [file join $root rtl mem test_mjpeg.mem]] {
    if {![file exists $f]} { build_fail "missing $f - run scripts/setup.sh first" }
}

# ----------------------------------------------------------- project flow
if {[llength [get_projects -quiet]] > 0} {
    puts "build.tcl: project [get_property NAME [current_project]] is open - using the project flow"
    source [file join $root scripts add_sources.tcl]
    reset_run synth_1
    launch_runs impl_1 -to_step write_bitstream -jobs 4
    puts "build.tcl: synthesis + implementation running, waiting for impl_1 ..."
    wait_on_run impl_1
    set r [get_runs impl_1]
    if {[get_property PROGRESS $r] ne "100%" || [string match -nocase "*error*" [get_property STATUS $r]]} {
        build_fail "impl_1: [get_property STATUS $r] (see the run log in [get_property DIRECTORY $r])"
    }
    set bit [file join [get_property DIRECTORY $r] hdmi2udp_top.bit]
    if {![file exists $bit]} { build_fail "no bitstream at $bit" }
    set wns [get_property STATS.WNS $r]
    set whs [get_property STATS.WHS $r]
    if {$wns < 0 || $whs < 0} {
        build_fail "TIMING  WNS=$wns  WHS=$whs  ($bit not copied to build/)"
    }
    file copy -force $bit [file join $out hdmi2udp_top.bit]
    puts "BUILD DONE  WNS=$wns  WHS=$whs  -> $bit (copied to [file join $out hdmi2udp_top.bit])"
    return
}

# ------------------------------------------------------- non-project flow
set stage [expr {[info exists argv] && [llength $argv] > 0 ? [lindex $argv 0] : "all"}]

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
# hardh264 H.264 encoder (ip/hardh264, BSD) + our patched copies and additions
# (rtl/vendor/hardh264: inter predictors, P buffer/headers, slice header, top level)
set h264 [file join $root ip hardh264 src]
foreach f {misc h264components h264coretransform h264dctransform
           h264dequantise h264invtransform h264recon h264cavlc h264tobytes} {
    read_vhdl [file join $h264 $f.vhd]
}
foreach f {h264intra4x4_p h264intra8x8cc_p h264quantise_p h264buffer_p h264_pmbhead h264header_slice
           h264_enc_core} {
    read_vhdl [file join $root rtl vendor hardh264 $f.vhd]
}

# DDR3 controller: Xilinx MIG generated from rtl/ddr3/ddr3_mig.prj into build/ip
source [file join $root scripts gen_mig.tcl]
hdmi2udp_mig $root synth

read_xdc [file join $root constraints mimas_a7_m1.xdc]
read_xdc -ref dvi2rgb [file join $digi dvi2rgb src dvi2rgb.xdc]

set edid [file join $digi dvi2rgb src dgl_720p_cea.data]
set mem [file join $root rtl mem test_mjpeg.mem]
set idx [file join $root rtl mem test_mjpeg_idx.mem]
# Ethernet addressing from .env (see .env.example); environment variables override.
source [file join $root scripts eth_config.tcl]
set eth_generics {}
foreach g [hdmi2udp_eth_generics $root] { lappend eth_generics -generic $g }
# extra top-level generics for experiments, e.g. HDMI2UDP_GENERICS="USE_DDR3=1'b0"
if {[info exists ::env(HDMI2UDP_GENERICS)]} {
    foreach g $::env(HDMI2UDP_GENERICS) { lappend eth_generics -generic $g }
    puts "hdmi2udp: extra generics $::env(HDMI2UDP_GENERICS)"
}

synth_design -top hdmi2udp_top -generic "EDID_FILE=\"$edid\"" \
    -generic "ETH_MEM_FILE=\"$mem\"" -generic "ETH_IDX_FILE=\"$idx\"" {*}$eth_generics
write_checkpoint -force [file join $out post_synth.dcp]
report_utilization -file [file join $out utilization_synth.rpt]
if {$stage eq "synth"} { puts "Stopped after synthesis."; return }

opt_design
# timing-driven settings: with both encoders (H.264 + MJPEG) the device is
# ~65 % full and mjpegZero's 125 MHz Huffman path is mostly routing delay
place_design -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
if {[get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] < 0} {
    phys_opt_design -directive AggressiveExplore      ;# post-route, only if needed
}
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
    build_fail "TIMING  WNS=$wns  WHS=$whs  (see timing_summary.rpt)"
}
write_bitstream -force [file join $out hdmi2udp_top.bit]
puts "BUILD DONE  WNS=$wns  WHS=$whs  -> [file join $out hdmi2udp_top.bit]"
