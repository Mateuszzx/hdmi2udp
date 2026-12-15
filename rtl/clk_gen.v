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
    output wire locked
);
    wire clkfb;
    wire clk100_bufg;

    BUFG u_bufg_in (.I(clk100_in), .O(clk100_bufg));
    wire clk200_unbuf, clk_sys_unbuf;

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
        .CLKOUT2  (), .CLKOUT2B(),
        .CLKOUT3  (), .CLKOUT3B(),
        .CLKOUT4  (), .CLKOUT5 (), .CLKOUT6(),
        .LOCKED   (locked),
        .PWRDWN   (1'b0),
        .RST      (rst)
    );

    BUFG u_bufg_200 (.I(clk200_unbuf),  .O(clk200));
    BUFG u_bufg_sys (.I(clk_sys_unbuf), .O(clk_sys));
endmodule
`default_nettype wire
