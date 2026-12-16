// -----------------------------------------------------------------------------
// clk_gen: 100 MHz board clock -> 200 MHz (dvi2rgb RefClk / IDELAYCTRL)
//                               -> 100 MHz (system / measurement / display)
// Plain MMCME2_BASE instead of a Clocking Wizard IP so the project stays
// re-creatable from sources only. VCO = 100 MHz * 10 = 1000 MHz.
//
// Placement note: clk100 (H4), the HDMI RX clock (K4) and the HDMI TX pins are
// all in bank 35 / clock region X1Y1, which has only ONE MMCM and ONE PLL.
// dvi2rgb needs that MMCM and rgb2dvi that PLL (BUFIO/BUFR must share the region
// with the TMDS IOs). So this MMCM is fed through a BUFG and may live in any
// other region - without it the placer fails with [Place 30-575].
// -----------------------------------------------------------------------------
`default_nettype none
module clk_gen (
    input  wire clk100_in,   // from pin H4 (IBUF inferred)
    input  wire rst,         // active-high MMCM reset (tie 0 normally)
    output wire clk200,
    output wire clk_sys,     // 100 MHz, deskewed vs. nothing - just clean
    output wire clk125,      // 125 MHz, RGMII TX data clock (gigabit Ethernet)
    // RGMII TXC source: txc_sel = 0 -> 125 MHz shifted 90 deg (2 ns: for a PHY
    // WITHOUT internal TX delay), 1 -> 0 deg (PHY adds its own 2 ns delay).
    // BUFGMUX_CTRL switches glitch-free, so txc_sel may be asynchronous.
    input  wire txc_sel,
    output wire clk125_txc,
    output wire locked
);
    wire clkfb;
    wire clk100_bufg;

    BUFG u_bufg_in (.I(clk100_in), .O(clk100_bufg));
    wire clk200_unbuf, clk_sys_unbuf, clk125_unbuf, clk125_90_unbuf;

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
        .CLKOUT4  (), .CLKOUT5 (), .CLKOUT6(),
        .LOCKED   (locked),
        .PWRDWN   (1'b0),
        .RST      (rst)
    );

    BUFG u_bufg_200 (.I(clk200_unbuf),  .O(clk200));
    BUFG u_bufg_sys (.I(clk_sys_unbuf), .O(clk_sys));
    BUFG u_bufg_125 (.I(clk125_unbuf),  .O(clk125));
    BUFGMUX_CTRL u_bufg_txc (.I0(clk125_90_unbuf), .I1(clk125_unbuf), .S(txc_sel), .O(clk125_txc));
endmodule
`default_nettype wire
