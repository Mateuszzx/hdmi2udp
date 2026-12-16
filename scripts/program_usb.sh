#!/usr/bin/env bash
# Program the Mimas A7 over its own USB port with OpenOCD (no Vivado, no
# external JTAG cable). Needs: sudo apt install openocd
#
#   scripts/program_usb.sh detect                 # read the FPGA's JTAG ID only
#   scripts/program_usb.sh sram  [file.bit]       # load now, lost at power-off
#   scripts/program_usb.sh flash [file.bit]       # write the boot flash + verify, then boot it
#   scripts/program_usb.sh probe                  # identify the flash chip, write nothing
#                                                 #   (replaces the running design until reload)
# Default file: build/hdmi2udp_top.bit. JTAG_KHZ=<n> overrides the 30 MHz clock.
#
# The board config (FTDI channel B, 2a19:1009) comes with OpenOCD. Flash access
# uses a JTAG-to-SPI proxy design, ip/bscan_spi/ (scripts/setup.sh). Use a solid
# supply (DC jack): Numato warns that programming on USB power alone may fail.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-}"
BIT="${2:-$ROOT/build/hdmi2udp_top.bit}"
PROXY="$ROOT/ip/bscan_spi/bscan_spi_xc7a50t.bit"

die() { echo "ERROR: $*" >&2; exit 1; }
ocd() { openocd -f board/numato_mimas_a7.cfg ${JTAG_KHZ:+-c "adapter speed $JTAG_KHZ"} -c "$1"; }

# FPGA status register: bit 14 = DONE, bit 0 = bitstream CRC error
check_done() {
    local out st
    out="$(ocd "init; echo [capture {virtex2 read_stat 0}]; shutdown" 2>&1)" || { echo "$out" >&2; die "cannot read the FPGA status"; }
    st="$(grep -oiE 'status register: 0x[0-9a-f]+' <<<"$out" | grep -oiE '0x[0-9a-f]+$' || true)"
    [ -n "$st" ] || { echo "$out" >&2; die "no FPGA status in the OpenOCD output"; }
    (( (st >> 14) & 1 )) && (( !(st & 1) )) || die "FPGA did not start (status $st)"
    echo "== FPGA running (DONE, status $st)"
}

case "$MODE" in detect|sram|flash|probe) ;; *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;; esac
command -v openocd >/dev/null || die "openocd not found (sudo apt install openocd)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if [ "$MODE" = sram ] || [ "$MODE" = flash ]; then
    [ -f "$BIT" ] || die "$BIT not found"
    # also checks the part; fixed temp names keep spaces out of the Tcl commands
    python3 -I "$ROOT/scripts/bit2bin.py" "$BIT" "$TMP/design.bin"
    cp "$BIT" "$TMP/design.bit"
fi
if [ "$MODE" = flash ] || [ "$MODE" = probe ]; then
    [ -f "$PROXY" ] || die "$PROXY missing: run scripts/setup.sh"
    cp "$PROXY" "$TMP/proxy.bit"
fi

case "$MODE" in
    detect) ocd "init; scan_chain; shutdown" ;;
    sram)   ocd "init; pld load 0 $TMP/design.bit; shutdown"; check_done ;;
    probe)  ocd "init; jtagspi_init 0 $TMP/proxy.bit; flash info 0; shutdown" ;;
    flash)  ocd "init; jtagspi_init 0 $TMP/proxy.bit; jtagspi_program $TMP/design.bin 0; xc7_program xc7.tap; shutdown"
            sleep 2; check_done ;;
esac
echo "== $MODE done"
