## =============================================================================
## Mimas A7 (V2.0/V3.x, RTL8211E) - hdmi2udp: HDMI IN/OUT, gigabit Ethernet TX
## Top: hdmi2udp_top. Pins taken from Numato's MimasA7.xdc (V3.0); port names
## shortened. Re-check against the schematic of YOUR revision.
## =============================================================================
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]

## ---------------- clock / reset ----------------
set_property -dict {PACKAGE_PIN H4 IOSTANDARD LVCMOS33} [get_ports clk100]
create_clock -period 10.000 -name clk100 [get_ports clk100]
set_property -dict {PACKAGE_PIN M2 IOSTANDARD LVCMOS33} [get_ports btn_rst]

## ---------------- LEDs ----------------
set_property -dict {PACKAGE_PIN K17 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN J17 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN L14 IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN L15 IOSTANDARD LVCMOS33} [get_ports {led[3]}]
set_property -dict {PACKAGE_PIN L16 IOSTANDARD LVCMOS33} [get_ports {led[4]}]
set_property -dict {PACKAGE_PIN K16 IOSTANDARD LVCMOS33} [get_ports {led[5]}]
set_property -dict {PACKAGE_PIN M15 IOSTANDARD LVCMOS33} [get_ports {led[6]}]
set_property -dict {PACKAGE_PIN M16 IOSTANDARD LVCMOS33} [get_ports {led[7]}]

## ---------------- DIP switches ----------------
set_property -dict {PACKAGE_PIN B21 IOSTANDARD LVCMOS33} [get_ports {dip_sw[0]}]
set_property -dict {PACKAGE_PIN A21 IOSTANDARD LVCMOS33} [get_ports {dip_sw[1]}]
set_property -dict {PACKAGE_PIN E22 IOSTANDARD LVCMOS33} [get_ports {dip_sw[2]}]
set_property -dict {PACKAGE_PIN D22 IOSTANDARD LVCMOS33} [get_ports {dip_sw[3]}]
set_property -dict {PACKAGE_PIN E21 IOSTANDARD LVCMOS33} [get_ports {dip_sw[4]}]
set_property -dict {PACKAGE_PIN D21 IOSTANDARD LVCMOS33} [get_ports {dip_sw[5]}]
set_property -dict {PACKAGE_PIN G21 IOSTANDARD LVCMOS33} [get_ports {dip_sw[6]}]
set_property -dict {PACKAGE_PIN G22 IOSTANDARD LVCMOS33} [get_ports {dip_sw[7]}]

## ---------------- 7-segment ----------------
set_property -dict {PACKAGE_PIN N3 IOSTANDARD LVCMOS33} [get_ports {seg_en[0]}]
set_property -dict {PACKAGE_PIN R1 IOSTANDARD LVCMOS33} [get_ports {seg_en[1]}]
set_property -dict {PACKAGE_PIN P1 IOSTANDARD LVCMOS33} [get_ports {seg_en[2]}]
set_property -dict {PACKAGE_PIN L4 IOSTANDARD LVCMOS33} [get_ports {seg_en[3]}]
## seg[7:0] = {a,b,c,d,e,f,g,dp}, active-low. Pin order taken from Numato's
## working MimasA7_TopModule example (their generic MimasA7.xdc lists these
## pins in a different order that does NOT match the segment letters).
set_property -dict {PACKAGE_PIN M3 IOSTANDARD LVCMOS33} [get_ports {seg[7]}]
set_property -dict {PACKAGE_PIN M5 IOSTANDARD LVCMOS33} [get_ports {seg[6]}]
set_property -dict {PACKAGE_PIN L6 IOSTANDARD LVCMOS33} [get_ports {seg[5]}]
set_property -dict {PACKAGE_PIN M6 IOSTANDARD LVCMOS33} [get_ports {seg[4]}]
set_property -dict {PACKAGE_PIN P5 IOSTANDARD LVCMOS33} [get_ports {seg[3]}]
set_property -dict {PACKAGE_PIN N4 IOSTANDARD LVCMOS33} [get_ports {seg[2]}]
set_property -dict {PACKAGE_PIN P4 IOSTANDARD LVCMOS33} [get_ports {seg[1]}]
set_property -dict {PACKAGE_PIN L5 IOSTANDARD LVCMOS33} [get_ports {seg[0]}]

## ---------------- HDMI IN (sink) ----------------
set_property -dict {PACKAGE_PIN K4 IOSTANDARD TMDS_33} [get_ports hdmi_rx_clk_p]
set_property -dict {PACKAGE_PIN J4 IOSTANDARD TMDS_33} [get_ports hdmi_rx_clk_n]
set_property -dict {PACKAGE_PIN K1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[0]}]
set_property -dict {PACKAGE_PIN J1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[0]}]
set_property -dict {PACKAGE_PIN M1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[1]}]
set_property -dict {PACKAGE_PIN L1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[1]}]
set_property -dict {PACKAGE_PIN P2 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[2]}]
set_property -dict {PACKAGE_PIN N2 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[2]}]
set_property -dict {PACKAGE_PIN J2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_scl]
set_property -dict {PACKAGE_PIN H2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_sda]
set_property -dict {PACKAGE_PIN G2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_hpd]
## 74.25 MHz (720p). Keep consistent with dvi2rgb kClkRange = 2.
create_clock -period 13.468 -name tmds_rx_clk [get_ports hdmi_rx_clk_p]

# ---- Gigabit Ethernet, RTL8211E RGMII (bank 14, 3.3 V) - transmit side only ----
set_property -dict {PACKAGE_PIN U20 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports eth_txc]
set_property -dict {PACKAGE_PIN V18 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports {eth_txd[0]}]
set_property -dict {PACKAGE_PIN U18 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports {eth_txd[1]}]
set_property -dict {PACKAGE_PIN V17 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports {eth_txd[2]}]
set_property -dict {PACKAGE_PIN U17 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports {eth_txd[3]}]
set_property -dict {PACKAGE_PIN T20 IOSTANDARD LVCMOS33 SLEW FAST} [get_ports eth_tx_ctl]
set_property -dict {PACKAGE_PIN R14 IOSTANDARD LVCMOS33}           [get_ports eth_rst_n]
# The TX clock/data phase is set by the MMCM (+90 deg on TXC) and
# the ODDRs in the IOBs, not by the router; no output-delay analysis needed.
set_false_path -to [get_ports {eth_txc eth_txd[*] eth_tx_ctl eth_rst_n}]
# Unused pins float instead of the default weak pull-down: the RTL8211E's RX
# pins double as configuration straps sampled when we release its reset.
set_property BITSTREAM.CONFIG.UNUSEDPIN Pullnone [current_design]

## ---------------- timing exceptions ----------------
## Board clock (+ MMCM 200/100 MHz) and recovered pixel clock (+ everything
## derived from it inside dvi2rgb) are unrelated. All crossings go
## through sync_bit / reset_sync / cdc_bus_handshake or Digilent's SyncAsync.
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks clk100] \
    -group [get_clocks -include_generated_clocks tmds_rx_clk]

## clk125, clk_sys and the DDR3 ui_clk (MIG MMCM, fed by clk200) all derive
## from clk100, so they are timed as related (2 ns between edges). Every
## crossing between them uses a cdc_bus_handshake instance named u_cdc_*
## (u_cdc_enc: MJPEG diagnostics, u_cdc_tlm: telemetry snapshot, u_cdc_ddr:
## DDR3 test status, u_cdc_temp: die temperature for the MIG). The data is
## held stable and req/ack are double-synchronised, so only the wire delay
## matters.
set_max_delay -datapath_only 8.0 \
    -from [get_cells -hier -filter {NAME =~ *u_cdc_*/hold_reg*}] \
    -to   [get_cells -hier -filter {NAME =~ *u_cdc_*/dst_data_reg*}]
set_max_delay -datapath_only 8.0 \
    -from [get_cells -hier -filter {NAME =~ *u_cdc_*/req_reg}] \
    -to   [get_cells -hier -filter {NAME =~ *u_cdc_*/u_req_sync/sr_reg[0]}]
set_max_delay -datapath_only 8.0 \
    -from [get_cells -hier -filter {NAME =~ *u_cdc_*/ack_reg}] \
    -to   [get_cells -hier -filter {NAME =~ *u_cdc_*/u_ack_sync/sr_reg[0]}]

## DDR3 frame buffer (framebuf): async_fifo instances u_afifo_* between clk125
## and ui_clk. Gray-coded pointers through two flip-flops; the memories are
## block RAMs (no timing path from one port's clock to the other's). The
## MIG's calibration flag reaches clk125 through sync_bit u_sync_cal.
set_max_delay -datapath_only 8.0 \
    -from [get_cells -hier -filter {NAME =~ *u_afifo_*/wgray_reg*}] \
    -to   [get_cells -hier -filter {NAME =~ *u_afifo_*/wgray_r1_reg*}]
set_max_delay -datapath_only 8.0 \
    -from [get_cells -hier -filter {NAME =~ *u_afifo_*/rgray_reg*}] \
    -to   [get_cells -hier -filter {NAME =~ *u_afifo_*/rgray_w1_reg*}]
set_max_delay -datapath_only 8.0 \
    -from [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *u_mig/ui_clk}]] \
    -to   [get_cells -hier -filter {NAME =~ *u_sync_cal/sr_reg[0]}]

## H.264 path (h264_path): the encoders run on clk50 (CLK) + clk_sys (CLK2),
## same MMCM, edges aligned - timed as synchronous. Their output (tobytes and
## h264_out on clk_sys) reaches clk125 through async_fifo u_afifo_o* (covered
## above); the output-overflow flag through sync_bit u_sync_oovf.
set_max_delay -datapath_only 8.0 \
    -from [get_clocks -of_objects [get_pins u_clk_gen/u_bufg_sys/O]] \
    -to   [get_cells -hier -filter {NAME =~ *u_sync_oovf/sr_reg[0]}]

## Clock regions: the HDMI RX (bank 35, X1Y1) needs that region's MMCM for
## dvi2rgb; the DDR3 (bank 34, X1Y0) needs that region's MMCM and PLL for the
## MIG. clk_gen's MMCM is fed through a BUFG, so it goes to the left half.
set_property LOC MMCME2_ADV_X0Y1 [get_cells u_clk_gen/u_mmcm]

## Human-speed I/O
set_false_path -from [get_ports {btn_rst dip_sw[*]}]
set_false_path -to   [get_ports {led[*] seg[*] seg_en[*] hdmi_rx_hpd}]
