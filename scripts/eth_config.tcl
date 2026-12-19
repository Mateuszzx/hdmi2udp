# Ethernet addressing for hdmi2udp_top, from <repo>/.env (see .env.example).
# An environment variable with the same name overrides the .env value.
#
#   source scripts/eth_config.tcl
#   set g [hdmi2udp_eth_generics $root]   ;# list of NAME=VALUE generics
#
# Returns an empty list for the defaults (broadcast from 192.168.1.128:5000).

proc hdmi2udp_read_env {path} {
    set d [dict create]
    if {![file exists $path]} { return $d }
    set fh [open $path r]
    foreach line [split [read $fh] "\n"] {
        set line [string trim $line]
        if {$line eq "" || [string index $line 0] eq "#"} { continue }
        set eq [string first = $line]
        if {$eq < 0} { continue }
        set k [string trim [string range $line 0 [expr {$eq - 1}]]]
        set v [string trim [string range $line [expr {$eq + 1}] end]]
        if {[regexp {^"(.*)"$} $v -> u] || [regexp {^'(.*)'$} $v -> u]} { set v $u }
        dict set d $k $v
    }
    close $fh
    return $d
}

proc hdmi2udp_ip_hex {ip} {
    set o [split $ip .]
    if {[llength $o] != 4} { error "bad IPv4 address: $ip" }
    foreach b $o {
        if {![string is integer -strict $b] || $b < 0 || $b > 255} { error "bad IPv4 address: $ip" }
    }
    return [format "32'h%02X%02X%02X%02X" {*}$o]
}

proc hdmi2udp_mac_hex {mac} {
    set m [string map {: "" - ""} $mac]
    if {![regexp {^[0-9A-Fa-f]{12}$} $m]} { error "bad MAC address: $mac" }
    return "48'h[string toupper $m]"
}

proc hdmi2udp_eth_generics {root} {
    set cfg [hdmi2udp_read_env [file join $root .env]]
    foreach k {HDMI2UDP_SRC_IP HDMI2UDP_PORT HDMI2UDP_TELEMETRY_PORT HDMI2UDP_DST_IP HDMI2UDP_DST_MAC HDMI2UDP_PC_IFACE} {
        if {[info exists ::env($k)]} { dict set cfg $k [string trim $::env($k)] }
        if {![dict exists $cfg $k]} { dict set cfg $k "" }
    }
    set g {}
    set mac [dict get $cfg HDMI2UDP_DST_MAC]
    if {$mac eq "auto"} {
        set ifc [dict get $cfg HDMI2UDP_PC_IFACE]
        set f "/sys/class/net/$ifc/address"
        if {$ifc eq "" || ![file readable $f]} { error "HDMI2UDP_DST_MAC=auto: cannot read $f" }
        set fh [open $f r]; set mac [string trim [read $fh]]; close $fh
    }
    set ip [dict get $cfg HDMI2UDP_DST_IP]
    if {($mac eq "") != ($ip eq "")} {
        error "set HDMI2UDP_DST_MAC and HDMI2UDP_DST_IP together (unicast needs both, broadcast neither)"
    }
    if {$mac ne ""} {
        lappend g "ETH_DST_MAC=[hdmi2udp_mac_hex $mac]" "ETH_DST_IP=[hdmi2udp_ip_hex $ip]"
    }
    set v [dict get $cfg HDMI2UDP_SRC_IP]
    if {$v ne ""} { lappend g "ETH_SRC_IP=[hdmi2udp_ip_hex $v]" }
    foreach {k param default} {HDMI2UDP_PORT ETH_PORT 5000 HDMI2UDP_TELEMETRY_PORT ETH_TLM_PORT 5010} {
        set v [dict get $cfg $k]
        if {$v eq ""} { set v $default }
        if {![string is integer -strict $v] || $v < 1 || $v > 65535} { error "bad UDP port in $k: $v" }
        if {[info exists seen($v)]} { error "HDMI2UDP_PORT and HDMI2UDP_TELEMETRY_PORT must differ" }
        set seen($v) 1
        lappend g "$param=16'd$v"
    }
    puts "hdmi2udp Ethernet: [expr {$mac eq "" ? "broadcast" : "unicast to $ip ($mac)"}],\
 generics: [expr {[llength $g] ? $g : "defaults"}]"
    return $g
}
