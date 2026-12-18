// -----------------------------------------------------------------------------
// clk_gen: 100 MHz board clock -> 200 MHz (dvi2rgb RefClk / IDELAYCTRL)
//                               -> 100 MHz (system / measurement / display)
//                               -> 125 MHz (Ethernet data) + 125 MHz +90 deg
//                                  (RGMII TXC, see below)
//                               -> 50 MHz (hardh264 CLK; its CLK2 is clk_sys:
//                                  same MMCM, rising edges aligned)
// Plain MMCME2_BASE instead of a Clocking Wizard IP so the project stays
// re-creatable from sources only. VCO = 100 MHz * 10 = 1000 MHz.
//
// Placement note: clk100 (H4) and the HDMI RX clock (K4) are in bank 35 /
// clock region X1Y1, which has only ONE MMCM and ONE PLL. dvi2rgb needs that
// MMCM (BUFIO/BUFR must share the region with the TMDS IOs). So this MMCM is
// fed through a BUFG and may live in any other region - without it the placer
// fails with [Place 30-575]. The DDR3 (bank 34, region X1Y0) needs that
// region's MMCM and PLL for the MIG, so the XDC LOCs this MMCM to X0Y1.
// -----------------------------------------------------------------------------
`default_nettype none
module clk_gen (
    input  wire clk100_in,   // from pin H4 (IBUF inferred)
    input  wire rst,         // active-high MMCM reset (tie 0 normally)
    output wire clk200,
    output wire clk_sys,
    output wire clk50,       // H.264 encoders' CLK (clk_sys = their CLK2)     // 100 MHz, deskewed vs. nothing - just clean
    output wire clk125,      // 125 MHz, RGMII TX data clock (gigabit Ethernet)
    // RGMII TXC source: 125 MHz shifted +90 deg (= 2 ns). The Mimas A7's
    // RTL8211E has no internal TX delay, so the FPGA provides it (verified on
    // the board: 90 deg works, 0 deg loses every frame).
    output wire clk125_txc,
    output wire locked
);
    wire clkfb;
    wire clk100_bufg;

    BUFG u_bufg_in (.I(clk100_in), .O(clk100_bufg));
    wire clk200_unbuf, clk_sys_unbuf, clk125_unbuf, clk125_90_unbuf, clk50_unbuf;

    MMCME2_BASE #(
        .BANDWIDTH         ("OPTIMIZED"),
        .CLKIN1_PERIOD     (10.000),
        .DIVCLK_DIVIDE     (1),
        .CLKFBOUT_MULT_F   (10.000),   // VCO 1000 MHz
        .CLKFBOUT_PHASE    (0.0),
        .CLKOUT0_DIVIDE_F  (5.000),    // 200 MHz
        .CLKOUT0_DUTY_CYCLE(0.5),
        .CLKOUT0_PHASE     (0.0),
        .CLKOUT1_DIVIDE    (10),       // 100 MHz
        .CLKOUT1_DUTY_CYCLE(0.5),
        .CLKOUT1_PHASE     (0.0),
        .CLKOUT2_DIVIDE    (8),        // 125 MHz
        .CLKOUT2_DUTY_CYCLE(0.5),
        .CLKOUT2_PHASE     (0.0),
        .CLKOUT3_DIVIDE    (8),        // 125 MHz, +90 deg = +2 ns
        .CLKOUT3_DUTY_CYCLE(0.5),
        .CLKOUT3_PHASE     (90.0),
        .CLKOUT4_DIVIDE    (20),       // 50 MHz
        .CLKOUT4_DUTY_CYCLE(0.5),
        .CLKOUT4_PHASE     (0.0),
        .REF_JITTER1       (0.010),
        .STARTUP_WAIT      ("FALSE")
    ) u_mmcm (
        .CLKIN1   (clk100_bufg),
        .CLKFBIN  (clkfb),
        .CLKFBOUT (clkfb),
        .CLKFBOUTB(),
        .CLKOUT0  (clk200_unbuf),
        .CLKOUT0B (),
        .CLKOUT1  (clk_sys_unbuf),
        .CLKOUT1B (),
        .CLKOUT2  (clk125_unbuf), .CLKOUT2B(),
        .CLKOUT3  (clk125_90_unbuf), .CLKOUT3B(),
        .CLKOUT4  (clk50_unbuf), .CLKOUT5 (), .CLKOUT6(),
        .LOCKED   (locked),
        .PWRDWN   (1'b0),
        .RST      (rst)
    );

    BUFG u_bufg_200 (.I(clk200_unbuf),  .O(clk200));
    BUFG u_bufg_sys (.I(clk_sys_unbuf), .O(clk_sys));
    BUFG u_bufg_50  (.I(clk50_unbuf),   .O(clk50));
    BUFG u_bufg_125 (.I(clk125_unbuf),  .O(clk125));
    BUFG u_bufg_txc (.I(clk125_90_unbuf), .O(clk125_txc));
endmodule
`default_nettype wire
