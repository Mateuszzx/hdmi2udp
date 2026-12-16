// -----------------------------------------------------------------------------
// rgmii_tx: GMII byte stream (125 MHz) -> RGMII DDR pins (1000 Mb/s).
//   rising edge of TXC : TXD = data[3:0], TX_CTL = TX_EN
//   falling edge of TXC: TXD = data[7:4], TX_CTL = TX_EN xor TX_ER (= TX_EN)
// Data/control leave ODDRs clocked by clk (0 deg). TXC is forwarded by an ODDR
// clocked by clk_txc (90 deg shifted, or 0 deg if the PHY adds the delay, see
// clk_gen), so the PHY samples in the middle of each half bit.
// -----------------------------------------------------------------------------
`default_nettype none
module rgmii_tx (
    input  wire       clk,       // 125 MHz, data
    input  wire       clk_txc,   // 125 MHz, forwarded clock source
    input  wire [7:0] txd,
    input  wire       tx_en,
    output wire       rgmii_txc,
    output wire [3:0] rgmii_txd,
    output wire       rgmii_tx_ctl
);
    genvar i;
    generate for (i = 0; i < 4; i = i + 1) begin : g_d
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_oddr (
            .Q(rgmii_txd[i]), .C(clk), .CE(1'b1),
            .D1(txd[i]), .D2(txd[i+4]), .R(1'b0), .S(1'b0));
    end endgenerate

    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_oddr_ctl (
        .Q(rgmii_tx_ctl), .C(clk), .CE(1'b1),
        .D1(tx_en), .D2(tx_en), .R(1'b0), .S(1'b0));

    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_oddr_clk (
        .Q(rgmii_txc), .C(clk_txc), .CE(1'b1),
        .D1(1'b1), .D2(1'b0), .R(1'b0), .S(1'b0));
endmodule
`default_nettype wire
