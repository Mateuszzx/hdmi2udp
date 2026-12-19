# -----------------------------------------------------------------------------
# Add all hdmi2udp sources to the already-open Vivado project (hdmi2udp.xpr):
# own RTL, patched Digilent files (rtl/vendor), Digilent dvi2rgb,
# mjpegZero, constraints, and the EDID / test-ROM file paths as generics.
# Needs scripts/setup.sh to have run once (ip/ and rtl/mem/ are not in git).
# In the Vivado Tcl console:   source <repo>/scripts/add_sources.tcl
# Safe to re-run (skips files that are already in the project).
# -----------------------------------------------------------------------------
set root [file normalize [file join [file dirname [info script]] ..]]
set digi [file join $root ip vivado-library ip]

proc add_if_missing {fileset files} {
    set new {}
    foreach f $files {
        if {[llength [get_files -quiet -of_objects [get_filesets $fileset] $f]] == 0} {
            lappend new $f
        }
    }
    if {[llength $new] > 0} { add_files -norecurse -fileset $fileset $new }
}

# ---- clean-up of things a GUI "add directory" pulls in ----
# Digilent's internal debug ILAs (unused: kDebug = false)
foreach f [get_files -quiet {*ila_pixclk.xci *ila_refclk.xci}] { remove_files $f }
# HDMI OUT was dropped: remove rgb2dvi sources/constraints from older projects
foreach f [get_files -quiet {*/rgb2dvi/src/*}] { remove_files $f }

# the original Digilent dvi2rgb.vhd / TMDS_Decoder.vhd / TMDS_Clocking.vhd would clash with the
# patched copies in rtl/vendor/ (same entity names)
foreach n {dvi2rgb TMDS_Decoder TMDS_Clocking} {
    foreach f [get_files -quiet -of_objects [get_filesets sources_1] */dvi2rgb/src/$n.vhd] {
        remove_files $f
    }
}

# ---- design sources ----
add_if_missing sources_1 [glob [file join $root rtl *.v]]
# mjpegZero JPEG encoder (ip/mjpegZero, Apache-2.0 + Commons Clause)
set mjz [file join $root ip mjpegZero rtl]
set mjz_files {}
foreach f {bram_sdp input_buffer dct_1d dct_2d quantizer huffman_encoder bitstream_packer
           jfif_writer axi4_lite_regs rgb_to_ycbcr mjpegzero_enc_top} {
    lappend mjz_files [file join $mjz $f.v]
}
add_if_missing sources_1 $mjz_files
# hardh264 H.264 encoder (ip/hardh264, BSD) + our patched copies and additions
# (rtl/vendor/hardh264: inter predictors, P buffer/headers, slice header, top level)
set h264 [file join $root ip hardh264 src]
set h264_files {}
foreach f {misc h264components h264coretransform h264dctransform
           h264dequantise h264invtransform h264recon h264cavlc h264tobytes} {
    lappend h264_files [file join $h264 $f.vhd]
}
foreach f {h264intra4x4_p h264intra8x8cc_p h264quantise_p h264buffer_p h264_pmbhead h264header_slice
           h264_enc_core} {
    lappend h264_files [file join $root rtl vendor hardh264 $f.vhd]
}
add_if_missing sources_1 $h264_files

set vhd {}
foreach f {DVI_Constants SyncAsync SyncAsyncReset SyncBase GlitchFilter ResyncToBUFG
           TWI_SlaveCtl EEPROM_8b InputSERDES PhaseAlign ChannelBond} {
    lappend vhd [file join $digi dvi2rgb src $f.vhd]
}
# patched copies (extra debug ports for the link diagnostics), same entity names
lappend vhd [file join $root rtl vendor TMDS_Decoder.vhd] [file join $root rtl vendor TMDS_Clocking.vhd] \
            [file join $root rtl vendor dvi2rgb.vhd]
add_if_missing sources_1 $vhd

set_property top hdmi2udp_top [get_filesets sources_1]
# EDID file: absolute path, because synthesis runs inside .runs/synth_1
set edid [file join $digi dvi2rgb src dgl_720p_cea.data]
set mem [file join $root rtl mem test_mjpeg.mem]
set idx [file join $root rtl mem test_mjpeg_idx.mem]
# Ethernet addressing from .env (see .env.example). Re-source this script after
# editing .env, then Reset Synthesis Run.
source [file join $root scripts eth_config.tcl]
set_property generic [join [concat [list "EDID_FILE=\"$edid\"" "ETH_MEM_FILE=\"$mem\"" \
    "ETH_IDX_FILE=\"$idx\""] [hdmi2udp_eth_generics $root]] " "] [get_filesets sources_1]

# DDR3 controller (Xilinx MIG from rtl/ddr3/ddr3_mig.prj, generated into build/ip)
source [file join $root scripts gen_mig.tcl]
hdmi2udp_mig $root

# ---- constraints ----
add_if_missing constrs_1 [list [file join $root constraints mimas_a7_m1.xdc] \
                               [file join $digi dvi2rgb src dvi2rgb.xdc]]
set_property SCOPED_TO_REF dvi2rgb [get_files dvi2rgb.xdc]
set_property target_constrs_file [get_files mimas_a7_m1.xdc] [get_filesets constrs_1]
# Numato's full board XDC (older projects imported it) uses different port
# names and is replaced by constraints/mimas_a7_m1.xdc: drop it if present
foreach f [get_files -quiet -of_objects [get_filesets constrs_1] *MimasA7.xdc] {
    remove_files $f
}

# ---- simulation sources ----
add_if_missing sim_1 [glob [file join $root sim *.v]]
set_property top tb_hdmi_monitor [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]

puts "hdmi2udp: sources added. Top = hdmi2udp_top, sim top = tb_hdmi_monitor."
