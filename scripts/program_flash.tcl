# -----------------------------------------------------------------------------
# program_flash.tcl: write a bitstream into the Mimas A7 configuration flash
# (Micron N25Q128A, 16 MB, quad SPI) so the FPGA loads it at every power-up.
#
#   vivado -mode batch -nojournal -nolog -source scripts/program_flash.tcl \
#          -tclargs [bitfile] [mcs-only]
#
#   bitfile   default: build/hdmi2udp_top.bit
#   mcs-only  only create the .mcs flash image, don't touch the hardware
#
# Programming goes over JTAG (e.g. the Platform Cable USB II): Vivado first
# loads a small helper design into the FPGA, then erases, programs and verifies
# the flash, then reboots the FPGA from flash. Takes ~1-2 minutes.
# Close the target in a running Vivado Hardware Manager first.
# The bitstream must be built with SPI_BUSWIDTH 4 / CONFIG_VOLTAGE 3.3
# (constraints/mimas_a7_m1.xdc does that).
# -----------------------------------------------------------------------------
set root   [file normalize [file join [file dirname [info script]] ..]]
set bit    [file join $root build hdmi2udp_top.bit]
set only   0
foreach a $argv {
    if {$a eq "mcs-only"} { set only 1 } else { set bit [file normalize $a] }
}
if {![file exists $bit]} { puts "ERROR: bitstream $bit not found"; exit 1 }

# N25Q128A is listed under Micron's newer MT25QL name in Vivado 2026.2
set flash_part "mt25ql128-spi-x1_x2_x4"
set mcs [file rootname $bit].mcs
set prm [file rootname $bit].prm

puts "FLASH: bitstream $bit ([clock format [file mtime $bit] -format {%Y-%m-%d %H:%M}])"
write_cfgmem -force -format mcs -size 16 -interface SPIx4 \
    -loadbit "up 0x00000000 $bit" -file $mcs
puts "FLASH: image $mcs"
if {$only} { puts "FLASH: mcs-only, hardware not touched"; exit 0 }

open_hw_manager
connect_hw_server -url localhost:3121
set tgt [lindex [get_hw_targets] 0]
if {$tgt eq ""} { puts "ERROR: no JTAG target (cable)"; exit 1 }
current_hw_target $tgt
open_hw_target
set dev [lindex [get_hw_devices xc7a50t*] 0]
if {$dev eq ""} { puts "ERROR: no xc7a50t on the JTAG chain"; exit 1 }
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev

create_hw_cfgmem -hw_device $dev [lindex [get_cfgmem_parts $flash_part] 0]
set cm [get_property PROGRAM.HW_CFGMEM $dev]
set_property PROGRAM.ADDRESS_RANGE  {use_file} $cm
set_property PROGRAM.FILES          [list $mcs] $cm
set_property PROGRAM.PRM_FILE       {}        $cm
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cm
set_property PROGRAM.BLANK_CHECK    0 $cm
set_property PROGRAM.ERASE          1 $cm
set_property PROGRAM.CFG_PROGRAM    1 $cm
set_property PROGRAM.VERIFY         1 $cm
set_property PROGRAM.CHECKSUM       0 $cm

# helper design that gives JTAG access to the flash
if {![string equal [get_property PROGRAM.HW_CFGMEM_TYPE $dev] \
        [get_property MEM_TYPE [get_property CFGMEM_PART $cm]]]} {
    create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
    program_hw_devices $dev
    refresh_hw_device $dev
}
program_hw_cfgmem -hw_cfgmem $cm
puts "FLASH: programmed and verified"

boot_hw_device $dev                  ;# reload the FPGA from flash now
puts "FLASH: FPGA rebooted from flash - DONE"
close_hw_target
exit 0
