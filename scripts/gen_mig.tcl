# -----------------------------------------------------------------------------
# DDR3 controller (Xilinx MIG 7-series) from rtl/ddr3/ddr3_mig.prj.
# Sourced by build.tcl and add_sources.tcl; defines
#
#   hdmi2udp_mig <root> [synth]   -> path of ddr3_mig.xci
#
# The IP is generated into build/ip/ddr3_mig (not in git) and re-generated only
# when the .prj is newer than the .xci. With "synth" it is also synthesized
# out of context (non-project flow).
# -----------------------------------------------------------------------------
proc hdmi2udp_mig {root {synth ""}} {
    set prj [file join $root rtl ddr3 ddr3_mig.prj]
    set dir [file join $root build ip]
    set xci [file join $dir ddr3_mig ddr3_mig.xci]
    file mkdir $dir
    if {[llength [get_ips -quiet ddr3_mig]] == 0} {
        if {[file exists $xci] && [file mtime $xci] >= [file mtime $prj]} {
            read_ip $xci
        } else {
            file delete -force [file join $dir ddr3_mig]
            create_ip -name mig_7series -vendor xilinx.com -library ip -module_name ddr3_mig -dir $dir
            # MIG reads the .prj from the IP directory
            file copy -force $prj [file join $dir ddr3_mig ddr3_mig.prj]
            set_property CONFIG.XML_INPUT_FILE ddr3_mig.prj [get_ips ddr3_mig]
        }
    }
    set ip [get_ips ddr3_mig]
    generate_target all $ip
    if {$synth eq "synth"} {
        set_property GENERATE_SYNTH_CHECKPOINT true [get_files $xci]
        synth_ip $ip
    }
    return $xci
}
