# -----------------------------------------------------------------------------
# create_project.tcl: create the Vivado project hdmi2udp.xpr from the sources
# (the .xpr is not kept in git; it holds machine-specific absolute paths).
#
#   vivado -mode batch -nojournal -nolog -source scripts/create_project.tcl
#   vivado -mode batch -source scripts/create_project.tcl -tclargs <dir>   # elsewhere
#
# Then open <dir>/hdmi2udp.xpr in the Vivado GUI. Refuses to overwrite an
# existing project. Needs scripts/setup.sh to have run once.
# For a bitstream without the GUI, scripts/build.tcl is simpler.
# -----------------------------------------------------------------------------
set root [file normalize [file join [file dirname [info script]] ..]]
set dir  [expr {[llength $argv] > 0 ? [file normalize [lindex $argv 0]] : $root}]

if {[file exists [file join $dir hdmi2udp.xpr]]} {
    puts "ERROR: [file join $dir hdmi2udp.xpr] already exists - open it, or delete it first"
    exit 1
}
create_project hdmi2udp $dir -part xc7a50tfgg484-1
set_property target_language Verilog [current_project]
source [file join $root scripts add_sources.tcl]
close_project
puts "hdmi2udp: created [file join $dir hdmi2udp.xpr]"
