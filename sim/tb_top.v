// -----------------------------------------------------------------------------
// tb_top: full-chain simulation of hdmi2udp_top with the real Digilent cores
// and Xilinx UNISIM primitives (MMCM, IDELAY, ISERDES, OSERDES).
//
//   video_timing_gen --> rgb2dvi (TB, "Raspberry Pi") ==TMDS==> hdmi2udp_top
//        (74.25 MHz)                                      dvi2rgb -> monitor
//                                                         rgb2dvi -> HDMI OUT
//
// Raster: 64x32 active, 200 px HBLANK (dvi2rgb needs >= 128 consecutive
// control tokens per line to align), 264x62 total -> 3.6 us lines.
// scripts/sim.sh shortens dvi2rgb's 50 ms blank-search timeout for this TB.
//
// Checks:
//   * pLocked, LED "valid video", LED "timing OK"
//   * every received pixel equals the transmitted colour bar (DVI {R,B,G})
//   * measured pixel clock (74.25 MHz) via the CDC snapshot
//   * HDMI OUT is driven (TMDS clock toggling)
//   * telemetry record: measured values and die temperature (sim.sh: 45 C)
// -----------------------------------------------------------------------------
`timescale 1ps/1ps
`default_nettype none
module tb_top;
    localparam integer HA = 64,  HFP = 20,  HS = 40, HBP = 140;  // 264 total
    localparam integer VA = 32,  VFP = 5,   VS = 5,  VBP = 20;   // 62 total
    localparam integer BAR_W = HA / 8;

    // ---------------- clocks ----------------
    reg clk100 = 0, pclk = 0;
    always #5000 clk100 = ~clk100;      // 100 MHz board clock
    always #6734 pclk   = ~pclk;        // 74.25 MHz source pixel clock

    // ---------------- source ("Raspberry Pi") ----------------
    reg         src_rst = 1;
    wire        de, hs, vs;
    wire [23:0] rgb;                    // {R,G,B}
    video_timing_gen #(
        .H_ACTIVE(HA), .H_FP(HFP), .H_SYNC(HS), .H_BP(HBP),
        .V_ACTIVE(VA), .V_FP(VFP), .V_SYNC(VS), .V_BP(VBP)
    ) u_gen (.clk(pclk), .rst(src_rst), .de(de), .hs(hs), .vs(vs),
             .x_o(), .y_o(), .rgb(rgb));

    wire       tx_clk_p, tx_clk_n;
    wire [2:0] tx_p, tx_n;
    rgb2dvi #(
        .kGenerateSerialClk(1'b1), .kClkPrimitive("PLL"), .kClkRange(2),
        .kRstActiveHigh(1'b1)
    ) u_src_tx (
        .TMDS_Clk_p(tx_clk_p), .TMDS_Clk_n(tx_clk_n),
        .TMDS_Data_p(tx_p), .TMDS_Data_n(tx_n),
        .aRst(src_rst), .aRst_n(~src_rst),
        .vid_pData({rgb[23:16], rgb[7:0], rgb[15:8]}),   // DVI order {R,B,G}
        .vid_pVDE(de), .vid_pHSync(hs), .vid_pVSync(vs),
        .PixelClk(pclk), .SerialClk(1'b0)
    );

    // ---------------- DUT ----------------
    reg        btn = 1;
    reg  [7:0] dip = ~8'd5;             // ON = 0 on the board: setting 5, no pattern
    wire [7:0] led, seg;
    wire [3:0] seg_en;
    wire       scl, sda, hpd;
    wire       out_clk_p, out_clk_n;
    wire [2:0] out_p, out_n;
    pullup (scl);
    pullup (sda);

    hdmi2udp_top #(
        .HPD_LOW_CYC(1000), .SYS_HB_HALF(1000), .PIX_HB_HALF(1000),
        .FPS_GATE_CYC(100_000), .PCLK_GATE_CYC(10_000), .DISP_UPD_CYC(5_000),
        .STALE_CYC(2_000), .REFRESH_CYC(20), .PIX_TIMEOUT_CYC(200_000),
        .EXP_H_ACTIVE(HA), .EXP_V_ACTIVE(VA),
        .EXP_H_TOTAL(HA+HFP+HS+HBP), .EXP_V_TOTAL(VA+VFP+VS+VBP),
        .ENC_W(HA), .ENC_H(VA), .ETH_RST_CYC(100), .ETH_WAIT_CYC(100),
        .TLM_PERIOD_CYC(12_500)                          // 0.1 ms
    ) u_top (
        .clk100(clk100), .btn_rst(btn), .dip_sw(dip),
        .led(led), .seg(seg), .seg_en(seg_en),
        .hdmi_rx_clk_p(tx_clk_p), .hdmi_rx_clk_n(tx_clk_n),
        .hdmi_rx_p(tx_p), .hdmi_rx_n(tx_n),
        .hdmi_rx_scl(scl), .hdmi_rx_sda(sda), .hdmi_rx_hpd(hpd),
        .hdmi_tx_clk_p(out_clk_p), .hdmi_tx_clk_n(out_clk_n),
        .hdmi_tx_p(out_p), .hdmi_tx_n(out_n),
        .eth_txc(), .eth_txd(), .eth_tx_ctl(), .eth_rst_n()
    );

    // ---------------- pixel checker (DUT receive side) ----------------
    integer errors = 0, px_checked = 0, px_bad = 0, lines_checked = 0;
    integer xpos = 0;
    reg     check_en = 0;
    reg     de_q = 0;

    function [23:0] bar_dvi(input integer x);   // expected {R,B,G}
        reg [23:0] c;
        begin
            case (x / BAR_W)
                0: c = 24'hFFFFFF; 1: c = 24'hFFFF00; 2: c = 24'h00FFFF;
                3: c = 24'h00FF00; 4: c = 24'hFF00FF; 5: c = 24'hFF0000;
                6: c = 24'h0000FF; default: c = 24'h000000;
            endcase
            bar_dvi = {c[23:16], c[7:0], c[15:8]};
        end
    endfunction

    always @(posedge u_top.PixelClk) begin
        de_q <= u_top.vid_pVDE;
        if (u_top.vid_pVDE) begin
            if (check_en) begin
                px_checked = px_checked + 1;
                if (u_top.vid_pData !== bar_dvi(xpos)) begin
                    px_bad = px_bad + 1;
                    if (px_bad <= 5)
                        $display("ERROR pixel x=%0d got %h exp %h", xpos,
                                 u_top.vid_pData, bar_dvi(xpos));
                end
            end
            xpos = xpos + 1;
        end else begin
            if (de_q && check_en) begin
                lines_checked = lines_checked + 1;
                if (xpos != HA) begin
                    px_bad = px_bad + 1;
                    $display("ERROR line length %0d", xpos);
                end
            end
            xpos = 0;
        end
    end

    // per-channel TMDS symbol checker (patched dvi2rgb debug ports): a clean
    // simulated link must give 0 invalid symbols on every channel
    integer sym_seen = 0, sym_bad = 0;
    always @(posedge u_top.PixelClk) if (check_en) begin
        if (u_top.u_monitor.u_diag.vld_q == 3'b111) sym_seen = sym_seen + 1;
        if (u_top.u_monitor.u_diag.link_bad_q   != 3'b000 ||
            u_top.u_monitor.u_diag.strict_bad_q != 3'b000) sym_bad = sym_bad + 1;
    end

    // HDMI OUT activity
    integer out_clk_edges = 0;
    always @(posedge out_clk_p) out_clk_edges = out_clk_edges + 1;

    task expect_true(input cond, input [8*32-1:0] what);
        begin
            if (cond !== 1'b1) begin
                errors = errors + 1;
                $display("ERROR  %0s", what);
            end else
                $display("  ok   %0s", what);
        end
    endtask

    // progress report every 0.5 ms of simulated time
    always begin
        #(5.0e8);
        $display("   [%0t us] pLocked=%b ch_rdy=%b led=%b", $time / 1_000_000,
                 u_top.pLocked, u_top.u_dvi2rgb.pRdy, led);
    end

    integer pclk_meas;
    reg [511:0] tlm_rec;
    initial begin
        $display("-- reset");
        #200_000;            // 200 ns
        btn = 0;
        #1_000_000;          // 1 us
        src_rst = 0;
        $display("-- waiting for dvi2rgb lock + alignment (this is the slow part)");
        wait (u_top.pLocked === 1'b1);
        $display("   pLocked at %0t ns", $time / 1000);
        expect_true(led[1], "LED1 MMCM locked");

        wait (led[5] === 1'b1);
        $display("   valid video at %0t ns", $time / 1000);
        // let the CDC snapshot / status flags settle
        #300_000_000;        // 0.3 ms: > 2 pixel-clock gate windows
        expect_true(led[2], "LED2 pLocked");
        expect_true(led[4], "LED4 saw VSync");
        expect_true(led[5], "LED5 valid video");
        expect_true(led[6], "LED6 timing OK (64x32 / 264x62)");
        expect_true(led[7], "LED7 HPD high");

        pclk_meas = u_top.u_monitor.m_pclk;
        $display("   measured pixel clock = %0d x 10 kHz", pclk_meas);
        expect_true(pclk_meas >= 7423 && pclk_meas <= 7427, "pixel clock 74.25 MHz");

        $display("-- pixel data check over 2 frames");
        @(posedge u_top.vid_pVSync);
        check_en = 1;
        @(posedge u_top.vid_pVSync);
        @(posedge u_top.vid_pVSync);
        check_en = 0;
        $display("   %0d lines, %0d pixels checked, %0d bad", lines_checked, px_checked, px_bad);
        expect_true(px_bad == 0 && lines_checked == 2 * VA, "received pixels == colour bars");
        $display("   %0d aligned symbol slots, %0d with an invalid symbol", sym_seen, sym_bad);
        expect_true(sym_seen > 1000 && sym_bad == 0, "0 invalid TMDS symbols (all channels)");
        $display("   live MJPEG: %0d JPEG frames sent over Ethernet, encoder enabled=%b, overflow v=%b p=%b",
                 u_top.u_streamer.frames_sent, u_top.u_enc.enabled, u_top.v_ovf, u_top.p_ovf);
        expect_true(u_top.u_streamer.frames_sent >= 1 && !u_top.v_ovf && !u_top.p_ovf,
                    "live JPEG frames sent, no overflow");
        // telemetry record, byte n = tlm_rec[511-8n -: 8] (rtl/telemetry.v)
        wait (u_top.temp_code != 0);
        repeat (3) @(posedge u_top.tlm_ack);
        tlm_rec = u_top.tlm_data;
        $display("   telemetry #%0d: flags %b, %0dx%0d, pclk %0d, temp code %0d",
                 tlm_rec[415:384], tlm_rec[471:464], tlm_rec[319:304], tlm_rec[271:256],
                 tlm_rec[335:320], tlm_rec[351:336]);
        expect_true(tlm_rec[511:480] == "H2UT" && tlm_rec[467:464] == 4'b1111,
                    "telemetry: locked, video, timing OK");
        expect_true(tlm_rec[319:304] == HA && tlm_rec[271:256] == VA, "telemetry: active size");
        expect_true(tlm_rec[335:320] >= 7423 && tlm_rec[335:320] <= 7427, "telemetry: pixel clock");
        expect_true(tlm_rec[351:336] >= 2582 && tlm_rec[351:336] <= 2590, "telemetry: 45 C");
        expect_true(out_clk_edges > 1000, "HDMI OUT TMDS clock running");

        if (errors == 0) $display("TEST PASSED: tb_top");
        else             $display("TEST FAILED: tb_top, %0d errors", errors);
        $finish;
    end

    initial begin
        #(1.0e11);           // 100 ms simulated
        $display("TEST FAILED: tb_top timeout (pLocked=%b led=%b)", u_top.pLocked, led);
        $finish;
    end
endmodule
`default_nettype wire
