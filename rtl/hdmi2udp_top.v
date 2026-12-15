// -----------------------------------------------------------------------------
// hdmi2udp_top - Milestone 1: HDMI IN -> dvi2rgb -> rgb2dvi -> HDMI OUT,
//                plus timing measurement on LEDs / 7-segment / ILA.
// Board: Numato Mimas A7 (xc7a50tfgg484-1), V2.0/V3.x (RTL8211E) revision.
//
// LEDs
//   0  sys heartbeat, 1 Hz (clk_sys from MMCM)  -> clocks/bitstream alive
//   1  MMCM locked
//   2  dvi2rgb pLocked (TMDS clock recovered)
//   3  pixel-clock heartbeat, 1 Hz at 74.25 MHz -> rate tells you the pixel clock
//   4  sticky: VSync seen since reset
//   5  valid video (>= 2 complete frames, still arriving)
//   6  timing == 1280x720 (1650x750 total)
//   7  HPD driven to the source
// DIP SW[2:0]: 7-segment select (see hdmi_monitor.v)
// DIP SW[3]  : raw mode - show measurements even when frames aren't valid
// Reset button: resets everything and pulses HPD low for HPD_LOW_CYC, which
//               makes the Pi re-read the EDID.
//
// Requires (as plain RTL, see §3 option B of the getting-started doc):
//   ip/vivado-library/ip/dvi2rgb/src/*.vhd  (+ dgl_720p_cea.data, dvi2rgb.xdc)
//   ip/vivado-library/ip/rgb2dvi/src/*.vhd  (+ rgb2dvi.xdc)
// -----------------------------------------------------------------------------
`default_nettype none
module hdmi2udp_top #(
    parameter [0:0]   BTN_ACTIVE_LOW = 1'b0,          // Numato docs: S3 active-high
    // EDID served over DDC. Read by VHDL textio at elaboration: in a Vivado
    // project pass an ABSOLUTE path (scripts/add_sources.tcl does this).
    parameter         EDID_FILE      = "dgl_720p_cea.data",
    parameter integer SYS_HZ         = 100_000_000,
    parameter integer HPD_LOW_CYC    = SYS_HZ / 2,    // 500 ms HPD low after reset
    parameter integer SYS_HB_HALF    = SYS_HZ / 2,    // 1 Hz
    parameter integer PIX_HB_HALF    = 37_125_000,    // 1 Hz at 74.25 MHz
    // measurement / display (override only to speed up simulation)
    parameter integer FPS_GATE_CYC   = SYS_HZ,
    parameter integer PCLK_GATE_CYC  = SYS_HZ / 10_000,
    parameter integer DISP_UPD_CYC   = SYS_HZ / 4,
    parameter integer STALE_CYC      = SYS_HZ / 100,
    parameter integer REFRESH_CYC    = SYS_HZ / 1000,
    parameter integer PIX_TIMEOUT_CYC= 8_000_000,
    parameter integer EXP_H_ACTIVE   = 1280,
    parameter integer EXP_V_ACTIVE   = 720,
    parameter integer EXP_H_TOTAL    = 1650,
    parameter integer EXP_V_TOTAL    = 750
) (
    input  wire       clk100,
    input  wire       btn_rst,
    input  wire [7:0] dip_sw,
    output wire [7:0] led,
    output wire [7:0] seg,        // {a,b,c,d,e,f,g,dp}, active-low
    output wire [3:0] seg_en,

    // HDMI IN (sink)
    input  wire       hdmi_rx_clk_p,
    input  wire       hdmi_rx_clk_n,
    input  wire [2:0] hdmi_rx_p,
    input  wire [2:0] hdmi_rx_n,
    inout  wire       hdmi_rx_scl,
    inout  wire       hdmi_rx_sda,
    output wire       hdmi_rx_hpd,

    // HDMI OUT (source)
    output wire       hdmi_tx_clk_p,
    output wire       hdmi_tx_clk_n,
    output wire [2:0] hdmi_tx_p,
    output wire [2:0] hdmi_tx_n
);
    // ======================= clocks & resets ================================
    wire clk200, clk_sys, mmcm_locked;

    clk_gen u_clk_gen (
        .clk100_in(clk100), .rst(1'b0),
        .clk200(clk200), .clk_sys(clk_sys), .locked(mmcm_locked)
    );

    wire btn     = BTN_ACTIVE_LOW ? ~btn_rst : btn_rst;
    wire arst    = btn | ~mmcm_locked;
    wire rst_sys, rst_200;

    reset_sync u_rst_sys (.clk(clk_sys), .arst(arst), .rst(rst_sys));
    reset_sync u_rst_200 (.clk(clk200),  .arst(arst), .rst(rst_200));

    // ======================= HDMI receiver ==================================
    (* mark_debug = "true" *) wire [23:0] vid_pData;   // {R, B, G} !
    (* mark_debug = "true" *) wire        vid_pVDE;
    (* mark_debug = "true" *) wire        vid_pHSync;
    (* mark_debug = "true" *) wire        vid_pVSync;
    wire        PixelClk;
    wire        pLocked;
    wire        sda_i, sda_o, sda_t, scl_i, scl_o, scl_t;

    dvi2rgb #(
        .kEmulateDDC    (1'b1),
        .kRstActiveHigh (1'b1),
        .kAddBUFG       (1'b1),
        .kClkRange      (2),                    // 60..120 MHz pixel clock
        .kEdidFileName  (EDID_FILE),
        .kDebug         (1'b0),                 // no internal ILAs
        .kIDLY_TapValuePs(78),
        .kIDLY_TapWidth (5)
    ) u_dvi2rgb (
        .TMDS_Clk_p (hdmi_rx_clk_p),
        .TMDS_Clk_n (hdmi_rx_clk_n),
        .TMDS_Data_p(hdmi_rx_p),
        .TMDS_Data_n(hdmi_rx_n),
        .RefClk     (clk200),
        .aRst       (rst_200),
        .aRst_n     (~rst_200),
        .vid_pData  (vid_pData),
        .vid_pVDE   (vid_pVDE),
        .vid_pHSync (vid_pHSync),
        .vid_pVSync (vid_pVSync),
        .PixelClk   (PixelClk),
        .SerialClk  (),
        .aPixelClkLckd(),
        .pLocked    (pLocked),
        .SDA_I(sda_i), .SDA_O(sda_o), .SDA_T(sda_t),
        .SCL_I(scl_i), .SCL_O(scl_o), .SCL_T(scl_t),
        .pRst       (1'b0),
        .pRst_n     (1'b1)
    );

    IOBUF u_iobuf_sda (.IO(hdmi_rx_sda), .I(sda_o), .T(sda_t), .O(sda_i));
    IOBUF u_iobuf_scl (.IO(hdmi_rx_scl), .I(scl_o), .T(scl_t), .O(scl_i));

    // Hot-plug: low during reset and HPD_LOW_CYC after it, then high.
    localparam integer HPD_W = $clog2(HPD_LOW_CYC + 1);
    reg [HPD_W-1:0] hpd_cnt = {HPD_W{1'b0}};
    reg             hpd     = 1'b0;
    always @(posedge clk_sys) begin
        if (rst_sys) begin
            hpd_cnt <= {HPD_W{1'b0}};
            hpd     <= 1'b0;
        end else if (hpd_cnt == HPD_LOW_CYC) begin
            hpd <= 1'b1;
        end else begin
            hpd_cnt <= hpd_cnt + 1'b1;
        end
    end
    assign hdmi_rx_hpd = hpd;

    // pixel-domain reset follows pLocked
    wire rst_pix;
    reset_sync u_rst_pix (.clk(PixelClk), .arst(~pLocked), .rst(rst_pix));

    // ======================= HDMI transmitter (loopback) ====================
    rgb2dvi #(
        .kGenerateSerialClk(1'b1),
        .kClkPrimitive     ("PLL"),    // VCO = 74.25 MHz * (2+1)*5 = 1114 MHz
        .kClkRange         (2),
        .kRstActiveHigh    (1'b1),
        .kD0Swap(1'b0), .kD1Swap(1'b0), .kD2Swap(1'b0), .kClkSwap(1'b0)
    ) u_rgb2dvi (
        .TMDS_Clk_p (hdmi_tx_clk_p),
        .TMDS_Clk_n (hdmi_tx_clk_n),
        .TMDS_Data_p(hdmi_tx_p),
        .TMDS_Data_n(hdmi_tx_n),
        .aRst       (~pLocked),
        .aRst_n     (pLocked),
        .vid_pData  (vid_pData),
        .vid_pVDE   (vid_pVDE),
        .vid_pHSync (vid_pHSync),
        .vid_pVSync (vid_pVSync),
        .PixelClk   (PixelClk),
        .SerialClk  (1'b0)
    );

    // ======================= measurement & display ==========================
    wire [3:0] sel;                     // [2:0] display select, [3] raw mode
    genvar gi;
    generate for (gi = 0; gi < 4; gi = gi + 1) begin : g_sw_sync
        sync_bit u_sync (.clk(clk_sys), .d(dip_sw[gi]), .q(sel[gi]));
    end endgenerate

    wire st_locked, st_present, st_saw_vsync, st_timing_ok;
    (* mark_debug = "true" *) wire [115:0] pix_meas;

    hdmi_monitor #(
        .SYS_HZ(SYS_HZ), .FPS_GATE_CYC(FPS_GATE_CYC), .PCLK_GATE_CYC(PCLK_GATE_CYC),
        .DISP_UPD_CYC(DISP_UPD_CYC), .STALE_CYC(STALE_CYC), .REFRESH_CYC(REFRESH_CYC),
        .PIX_TIMEOUT_CYC(PIX_TIMEOUT_CYC),
        .EXP_H_ACTIVE(EXP_H_ACTIVE), .EXP_V_ACTIVE(EXP_V_ACTIVE),
        .EXP_H_TOTAL(EXP_H_TOTAL),   .EXP_V_TOTAL(EXP_V_TOTAL)
    ) u_monitor (
        .sys_clk(clk_sys), .sys_rst(rst_sys), .sel(sel[2:0]), .show_raw(sel[3]), .pix_locked(pLocked),
        .seg(seg), .seg_en(seg_en),
        .st_locked(st_locked), .st_present(st_present),
        .st_saw_vsync(st_saw_vsync), .st_timing_ok(st_timing_ok),
        .pix_clk(PixelClk), .pix_rst(rst_pix),
        .vid_de(vid_pVDE), .vid_hs(vid_pHSync), .vid_vs(vid_pVSync),
        .pix_meas(pix_meas)
    );

    // ======================= LEDs ===========================================
    wire hb_sys, hb_pix;
    heartbeat #(.HALF_PERIOD(SYS_HB_HALF)) u_hb_sys (.clk(clk_sys),  .rst(rst_sys), .out(hb_sys));
    heartbeat #(.HALF_PERIOD(PIX_HB_HALF)) u_hb_pix (.clk(PixelClk), .rst(rst_pix), .out(hb_pix));

    assign led = {hpd, st_timing_ok, st_present, st_saw_vsync,
                  hb_pix, st_locked, mmcm_locked, hb_sys};
endmodule
`default_nettype wire
