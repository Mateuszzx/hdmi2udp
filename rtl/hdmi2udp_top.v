// -----------------------------------------------------------------------------
// hdmi2udp_top: HDMI IN -> live MJPEG over gigabit Ethernet (UDP), with timing / link / encoder diagnostics on LEDs and the
// 7-segment display.
// Board: Numato Mimas A7 (xc7a50tfgg484-1), V2.0/V3.x (RTL8211E) revision.
//
//   HDMI IN -> dvi2rgb -> [DIP 5: colour bars] -> video_to_axis -> rgb_to_yuyv
//           -> [DDR_MODE 2: framebuf, 4:2:0 frames in DDR3]
//           -> ENCODER "MJPEG": mjpegZero
//              ENCODER "H264":  h264_path (2 x hardh264, top/bottom slice,
//                               chunks with a small header, see h264_merge.v)
//                               and mjpegZero on the video directly (as v1.0);
//                               DIP 8 picks which one is sent
//           -> jpeg_packetizer -> udp_mjpeg_streamer
//           -> rgmii_tx -> RTL8211E (1000 Mb/s)
// (HDMI OUT is not used: it was only a bring-up aid. Leaving rgb2dvi out frees
// the PLL of clock region X1Y0, which the DDR3 MIG will need.)
//
// LEDs (LD0..LD7)
//   0  sys heartbeat, 1 Hz (clk_sys from MMCM)  -> clocks/bitstream alive
//   1  MMCM locked
//   2  dvi2rgb pLocked (TMDS clock recovered)
//   3  pixel-clock heartbeat, 1 Hz at 74.25 MHz -> rate tells you the pixel clock
//   4  sticky: VSync seen since reset
//   5  valid video (>= 2 complete frames, still arriving)
//   6  timing == 1280x720 (1650x750 total) - the encoder runs only then
//   7  HPD driven to the source
//
// DIP switches, numbered as printed on the board (DIP n = sw[n-1], ON = 1)
//   DIP 1-3  7-segment setting 0..7 (DIP 3 = MSB, see hdmi_monitor.v)
//   DIP 4    raw mode: show values even without valid frames;
//            on the diagnostics page: strict symbol counts / encoder counters
//   DIP 5    the live JPEG stream shows internal 720p colour
//            bars instead of the input (clocked by the recovered PixelClk,
//            so a source must be present)
//   DIP 6    7-segment diagnostics page (TMDS link + MJPEG path)
//   DIP 7    Ethernet source: OFF = live HDMI picture, ON = test ROM
//   DIP 8    ENCODER "H264": OFF = H.264, ON = MJPEG (taken over at a frame
//            start; H.264 restarts with an IDR picture)
//            ENCODER "MJPEG": test-ROM frame rate OFF = 60 fps, ON = 100 fps
// Reset button: resets everything and pulses HPD low for HPD_LOW_CYC, which
//               makes the source re-read the EDID.
//
// Ethernet: UDP broadcast 192.168.1.128:5000 -> 255.255.255.255:5000, raw JPEG
//           bytes per datagram (<= 1400). Receive with scripts/mjpeg_udp_rx.py.
//           Live: one JPEG (quality ENC_QUALITY, 4:2:2) per 1280x720 input
//           frame. Test ROM: rtl/mem/test_mjpeg*.mem (scripts/make_test_mjpeg.py),
//           each picture ETH_FRAME_REP times.
//
// Third-party sources (fetched by scripts/setup.sh, not in git):
//   ip/vivado-library/ip/dvi2rgb/src  (Digilent; dvi2rgb.vhd,
//     TMDS_Decoder.vhd, TMDS_Clocking.vhd replaced by the patched copies in
//     rtl/vendor/ - same entity names, extra debug ports / MMCM bandwidth)
//   ip/mjpegZero/rtl  (Apache-2.0 + Commons Clause: non-commercial only)
// -----------------------------------------------------------------------------
`default_nettype none
module hdmi2udp_top #(
    parameter [0:0]   BTN_ACTIVE_LOW = 1'b0,          // Numato docs: S3 active-high
    parameter [0:0]   DIP_ACTIVE_LOW = 1'b1,          // Mimas A7: switch ON reads 0
    parameter [0:0]   REVERSE_DIGITS = 1'b1,          // Mimas A7: seg_en[0] = left digit
    // EDID served over DDC. Read by VHDL textio at elaboration: in a Vivado
    // project pass an ABSOLUTE path (scripts/add_sources.tcl does this).
    parameter         EDID_FILE      = "dgl_720p_cea.data",
    // MJPEG test sequence (read with $readmemh: absolute paths in Vivado)
    parameter         ETH_MEM_FILE   = "test_mjpeg.mem",
    parameter         ETH_IDX_FILE   = "test_mjpeg_idx.mem",
    parameter integer ETH_N_FRAMES   = 4,                   // 640x360 test JPEGs (make_test_mjpeg.py)
    parameter integer ETH_ROM_DEPTH  = 32768,               // 32 KB = 8 block RAMs
    parameter integer ETH_FRAME_CYC  = 125_000_000 / 60,    // 60 fps
    parameter integer ETH_FRAME_REP  = 15,                  // 15 x 4 pictures = 1 s loop
    parameter integer ETH_ALT_CYC    = 125_000_000 / 100,   // DIP 8 ON: 100 fps (test ROM; MJPEG builds)
    parameter integer ETH_ALT_REP    = 25,                  // still a 1 s loop
    parameter integer ENC_W          = 1280,                // live JPEG frame size
    parameter integer ENC_H          = 720,                 //  (= input resolution)
    parameter integer ENC_QUALITY    = 90,                  // JPEG quality 1..100
    // Ethernet addressing. Default: broadcast to everyone on the link. For a
    // shared switch set ETH_DST_MAC/IP to the PC (scripts/build.tcl reads
    // HDMI2UDP_DST_MAC / HDMI2UDP_DST_IP from the environment).
    parameter [47:0]  ETH_SRC_MAC    = 48'h02_00_00_00_00_01,  // locally administered
    parameter [31:0]  ETH_SRC_IP     = {8'd192, 8'd168, 8'd1, 8'd128},
    parameter [47:0]  ETH_DST_MAC    = 48'hFF_FF_FF_FF_FF_FF,
    parameter [31:0]  ETH_DST_IP     = {8'd255, 8'd255, 8'd255, 8'd255},
    parameter [15:0]  ETH_PORT       = 16'd5000,              // UDP source and destination
    parameter [15:0]  ETH_TLM_PORT   = 16'd5010,              // telemetry destination port
    parameter integer TLM_PERIOD_CYC = 125_000_000 / 2,     // telemetry: 2 records/s
    parameter integer ETH_RST_CYC    = 125_000_000 / 50,    // PHY reset low 20 ms
    parameter integer ETH_WAIT_CYC   = 125_000_000 / 10,    // then 100 ms before data
    // TMDS clock-recovery MMCM bandwidth: "HIGH" tracks source jitter better
    // (fewer bit errors with the Pi 5), "OPTIMIZED" = Digilent default
    parameter         RX_MMCM_BW     = "HIGH",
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
    parameter integer EXP_V_TOTAL    = 750,
    // DDR3 (MIG). USE_DDR3 = 0 leaves the controller out (tb_top: no DDR3
    // model). DDR_MODE: 0 = calibrate only, 1 = endless memory test,
    // 2 = frame buffer in the live path (video -> DDR3 -> encoder).
    // Results / counters go into the telemetry.
    parameter [0:0]   USE_DDR3       = 1'b1,
    parameter integer DDR_MODE       = 2,
    // Live encoder: "H264" (needs the frame buffer: USE_DDR3 = 1, DDR_MODE = 2;
    // otherwise MJPEG is used) or "MJPEG".
    parameter         ENCODER        = "H264",
    parameter integer H264_QP        = 22,        // 0..29 (hardh264: chroma uses the luma QP)
    parameter integer H264_SPLIT     = 22,        // macroblock rows of the top slice (of 45)
    parameter integer H264_GOP       = 60         // pictures per IDR (1 = I pictures only)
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

    // Gigabit Ethernet (RTL8211E, RGMII) - transmit only
    output wire       eth_txc,
    output wire [3:0] eth_txd,
    output wire       eth_tx_ctl,
    output wire       eth_rst_n,

    // DDR3 (MT41J128M16, x16, bank 34; pins in rtl/ddr3/ddr3_mig.prj)
    inout  wire [15:0] ddr3_dq,
    inout  wire [1:0]  ddr3_dqs_p,
    inout  wire [1:0]  ddr3_dqs_n,
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire        ddr3_ras_n,
    output wire        ddr3_cas_n,
    output wire        ddr3_we_n,
    output wire        ddr3_reset_n,
    output wire [0:0]  ddr3_ck_p,
    output wire [0:0]  ddr3_ck_n,
    output wire [0:0]  ddr3_cke,
    output wire [0:0]  ddr3_cs_n,
    output wire [1:0]  ddr3_dm,
    output wire [0:0]  ddr3_odt
);
    // ======================= clocks & resets ================================
    wire clk200, clk_sys, clk125, clk125_txc, clk50, mmcm_locked;
    wire [7:0] sw = DIP_ACTIVE_LOW ? ~dip_sw : dip_sw;   // 1 = switch ON

    clk_gen u_clk_gen (
        .clk100_in(clk100), .rst(1'b0),
        .clk200(clk200), .clk_sys(clk_sys), .clk50(clk50),
        .clk125(clk125), .clk125_txc(clk125_txc),                   // TXC: +90 deg
        .locked(mmcm_locked)
    );

    wire btn     = BTN_ACTIVE_LOW ? ~btn_rst : btn_rst;
    wire arst    = btn | ~mmcm_locked;
    wire rst_sys, rst_200, rst_125, rst_50;

    reset_sync u_rst_sys (.clk(clk_sys), .arst(arst), .rst(rst_sys));
    reset_sync u_rst_200 (.clk(clk200),  .arst(arst), .rst(rst_200));
    reset_sync u_rst_125 (.clk(clk125),  .arst(arst), .rst(rst_125));
    reset_sync u_rst_50  (.clk(clk50),   .arst(arst), .rst(rst_50));

    // ======================= HDMI receiver ==================================
    // (add (* mark_debug = "true" *) to these or to pix_meas for an ILA)
    wire [23:0] vid_pData;              // {R, B, G} - Digilent's order!
    wire        vid_pVDE;
    wire        vid_pHSync;
    wire        vid_pVSync;
    wire        PixelClk;
    wire        pLocked;
    wire        sda_i, sda_o, sda_t, scl_i, scl_o, scl_t;
    wire [29:0] tmds_sym;               // raw symbols {ch2,ch1,ch0}, BUFR domain
    wire [2:0]  tmds_vld, align_err;
    wire [14:0] eye_size;

    dvi2rgb #(
        .kEmulateDDC    (1'b1),
        .kRstActiveHigh (1'b1),
        .kAddBUFG       (1'b1),
        .kClkRange      (2),                    // 60..120 MHz pixel clock
        .kEdidFileName  (EDID_FILE),
        .kDebug         (1'b0),                 // no internal ILAs
        .kMmcmBandwidth (RX_MMCM_BW),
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
        .pSymDbg    (tmds_sym),
        .pSymVldDbg (tmds_vld),
        .pEyeSizeDbg(eye_size),
        .pAlignErrDbg(align_err),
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

    // ======================= test pattern (DIP 5) ============================
    wire        pat_sel;
    wire        pat_de, pat_hs, pat_vs;
    wire [23:0] pat_rgb;                // {R,G,B}
    sync_bit u_sync_pat (.clk(PixelClk), .d(sw[4]), .q(pat_sel));

    video_timing_gen u_pattern (        // defaults = CEA 1280x720p60
        .clk(PixelClk), .rst(rst_pix),
        .de(pat_de), .hs(pat_hs), .vs(pat_vs), .x_o(), .y_o(), .rgb(pat_rgb)
    );

    reg  [23:0] out_data = 24'd0;
    reg         out_de = 1'b0;
    always @(posedge PixelClk) begin
        if (pat_sel) begin
            out_data <= {pat_rgb[23:16], pat_rgb[7:0], pat_rgb[15:8]};  // -> {R,B,G}
            out_de   <= pat_de;
        end else begin
            out_data <= vid_pData;
            out_de   <= vid_pVDE;
        end
    end

    // ======================= measurement & display ==========================
    wire [3:0] sel;                     // [2:0] display select, [3] raw mode
    wire       page;                    // diagnostics page
    genvar gi;
    generate for (gi = 0; gi < 4; gi = gi + 1) begin : g_sw_sync
        sync_bit u_sync (.clk(clk_sys), .d(sw[gi]), .q(sel[gi]));
    end endgenerate
    sync_bit u_sync_page (.clk(clk_sys), .d(sw[5]), .q(page));

    wire st_locked, st_present, st_saw_vsync, st_timing_ok;
    wire [49:0] enc_diag_sys;           // MJPEG path diagnostics (see enc_diag.v)
    wire [229:0] pix_meas;              // raw measurements (ILA only)
    wire [247:0] mon_tlm_sys;           // status for telemetry (clk_sys)

    hdmi_monitor #(
        .SYS_HZ(SYS_HZ), .FPS_GATE_CYC(FPS_GATE_CYC), .PCLK_GATE_CYC(PCLK_GATE_CYC),
        .DISP_UPD_CYC(DISP_UPD_CYC), .STALE_CYC(STALE_CYC), .REFRESH_CYC(REFRESH_CYC),
        .PIX_TIMEOUT_CYC(PIX_TIMEOUT_CYC),
        .EXP_H_ACTIVE(EXP_H_ACTIVE), .EXP_V_ACTIVE(EXP_V_ACTIVE),
        .EXP_H_TOTAL(EXP_H_TOTAL),   .EXP_V_TOTAL(EXP_V_TOTAL),
        .REVERSE_DIGITS(REVERSE_DIGITS)
    ) u_monitor (
        .sys_clk(clk_sys), .sys_rst(rst_sys), .sel(sel[2:0]), .page(page), .show_raw(sel[3]), .pix_locked(pLocked),
        .seg(seg), .seg_en(seg_en),
        .st_locked(st_locked), .st_present(st_present),
        .st_saw_vsync(st_saw_vsync), .st_timing_ok(st_timing_ok),
        .pix_clk(PixelClk), .pix_rst(rst_pix),
        .vid_de(vid_pVDE), .vid_hs(vid_pHSync), .vid_vs(vid_pVSync),
        .tmds_sym(tmds_sym), .tmds_vld(tmds_vld),
        .eye_size(eye_size), .align_err(align_err),
        .enc_diag(enc_diag_sys),
        .pix_meas(pix_meas), .tlm(mon_tlm_sys)
    );

    // ======================= Ethernet: MJPEG over UDP =======================
    // PHY reset (straps are re-sampled on release), then a pause, then data.
    localparam integer ER_W = $clog2(ETH_RST_CYC + ETH_WAIT_CYC + 1);
    reg [ER_W-1:0] eth_cnt  = {ER_W{1'b0}};
    reg            phy_rst_n = 1'b0;
    reg            eth_go    = 1'b0;
    always @(posedge clk125) begin
        if (rst_125) begin
            eth_cnt   <= {ER_W{1'b0}};
            phy_rst_n <= 1'b0;
            eth_go    <= 1'b0;
        end else begin
            if (eth_cnt != ETH_RST_CYC + ETH_WAIT_CYC) eth_cnt <= eth_cnt + 1'b1;
            phy_rst_n <= (eth_cnt >= ETH_RST_CYC);
            eth_go    <= (eth_cnt == ETH_RST_CYC + ETH_WAIT_CYC);
        end
    end
    assign eth_rst_n = phy_rst_n;

    wire        eth_100fps, eth_rom, dip8;
    sync_bit u_sync_fps (.clk(clk125), .d(sw[7]), .q(dip8));
    sync_bit u_sync_src (.clk(clk125), .d(sw[6]), .q(eth_rom));
    wire        eth_live = !eth_rom;

    // ---- live path: input or colour bars -> JPEG -> packets (125 MHz) ----
    // admit frames only with a valid 1280x720 input or the internal pattern
    wire        enc_gate = pat_sel | st_timing_ok;      // async, synced inside
    wire [23:0] v_tdata;
    wire        v_tvalid, v_tready, v_tlast, v_tuser, v_ovf;
    video_to_axis #(.IMG_W(ENC_W), .IMG_H(ENC_H), .GAP_CYC(4000)) u_v2a (
        .pix_clk(PixelClk), .pix_rst(rst_pix), .enable(enc_gate),
        .de(out_de), .rgb({out_data[23:16], out_data[7:0], out_data[15:8]}),  // {R,B,G}->{R,G,B}
        .overflow(v_ovf),
        .axis_clk(clk125), .axis_rst(rst_125),
        .m_tdata(v_tdata), .m_tvalid(v_tvalid), .m_tready(v_tready),
        .m_tlast(v_tlast), .m_tuser(v_tuser)
    );

    // encoder input: the video directly, or (frame buffer) YUYV from DDR3,
    // driven in the DDR3 section below
    localparam [0:0] FB   = USE_DDR3 && DDR_MODE == 2;
    localparam [0:0] H264 = FB && ENCODER == "H264";
    assign eth_100fps = H264 ? 1'b0 : dip8;     // H.264 builds: DIP 8 = encoder
    wire [23:0] e_tdata;
    wire        e_tvalid, e_tready, e_tlast, e_tuser;
    // encoder output for the packetizer: JPEG bytes (jm_*) or H.264 chunks,
    // one per datagram (jh_*, from h264_path in the DDR3 section)
    wire [7:0]  j_tdata, jm_tdata, jh_tdata;
    wire        j_tvalid, j_tlast, jm_tvalid, jm_tlast, jh_tvalid, jh_tlast;
    wire [15:0] h264_frames;            // H.264 pictures sent (clk125)
    wire        h264_ovf;               // H.264 output FIFO overflow (clk125, sticky)
    // MJPEG: from the frame buffer (MJPEG-only DDR3 build) or the video itself
    mjpeg_encoder #(.IMG_W(ENC_W), .IMG_H(ENC_H), .QUALITY(ENC_QUALITY), .YUYV_IN(FB && !H264)) u_enc (
        .clk(clk125), .rst(rst_125),
        .s_tdata(e_tdata), .s_tvalid(e_tvalid), .s_tready(e_tready),
        .s_tlast(e_tlast), .s_tuser(e_tuser),
        .m_tdata(jm_tdata), .m_tvalid(jm_tvalid), .m_tlast(jm_tlast),
        .enabled()
    );
    // ---- H.264 builds: DIP 8 picks the encoder (clk125)
    // MJPEG input: switched at a frame start (the tuser beat decides).
    // Packetizer input: switched only while neither encoder is inside a unit
    // (a JPEG, an H.264 chunk), so no packet mixes the two.
    wire want_mj = H264 && dip8;
    reg  mj_in = 1'b0, out_mj = !H264, mid_m = 1'b0, mid_h = 1'b0;
    wire mj_gate = (v_tvalid && v_tuser) ? want_mj : mj_in;
    always @(posedge clk125) begin
        if (rst_125) begin
            mj_in <= 1'b0; out_mj <= !H264; mid_m <= 1'b0; mid_h <= 1'b0;
        end else begin
            if (v_tvalid && v_tuser) mj_in <= want_mj;
            if (jm_tvalid) mid_m <= !jm_tlast;
            if (jh_tvalid) mid_h <= !jh_tlast;
            if (H264 && !mid_m && !mid_h && !(jm_tvalid && !jm_tlast) && !(jh_tvalid && !jh_tlast))
                out_mj <= want_mj;
        end
    end
    assign j_tdata  = out_mj ? jm_tdata  : jh_tdata;
    assign j_tvalid = out_mj ? jm_tvalid : jh_tvalid;
    assign j_tlast  = out_mj ? jm_tlast  : jh_tlast;
    // H.264 runs only while selected (clk_sys; synchronised from the pin itself)
    wire h264_en;
    sync_bit u_sync_h264en (.clk(clk_sys), .d(!(H264 && sw[7])), .q(h264_en));
    generate if (!H264) begin : g_no_h264
        assign h264_frames = 16'd0;
        assign h264_ovf    = 1'b0;
        assign jh_tdata = 8'd0;  assign jh_tvalid = 1'b0;  assign jh_tlast = 1'b0;
    end endgenerate

    wire        pk_valid, pk_last, pk_pop, pb_pop, p_ovf, pk_ovf;
    wire [10:0] pk_len;
    wire [7:0]  pb_data;
    wire [15:0] pkt_level;
    jpeg_packetizer #(.MAX_PAYLOAD(1400), .BYTE_AW(15)) u_pkt (
        .clk(clk125), .rst(rst_125 | eth_rom),           // flushed while the ROM plays
        .s_tdata(j_tdata), .s_tvalid(j_tvalid), .s_tlast(j_tlast),
        .pk_valid(pk_valid), .pk_len(pk_len), .pk_last(pk_last), .pk_pop(pk_pop),
        .pb_data(pb_data), .pb_pop(pb_pop), .overflow(pk_ovf), .level(pkt_level)
    );
    assign p_ovf = pk_ovf | h264_ovf;   // telemetry/7-seg "packet buffer overflow"

    wire         tlm_req, tlm_ack;
    wire [639:0] tlm_data;
    wire [15:0]  frames_sent;
    wire [7:0]  gmii_txd;
    wire        gmii_tx_en;
    udp_mjpeg_streamer #(
        .MEM_FILE(ETH_MEM_FILE), .IDX_FILE(ETH_IDX_FILE),
        .N_FRAMES(ETH_N_FRAMES), .ROM_DEPTH(ETH_ROM_DEPTH),
        .FRAME_PERIOD_CYC(ETH_FRAME_CYC), .FRAME_REPEAT(ETH_FRAME_REP),
        .ALT_PERIOD_CYC(ETH_ALT_CYC), .ALT_REPEAT(ETH_ALT_REP),
        .SRC_MAC(ETH_SRC_MAC), .DST_MAC(ETH_DST_MAC),
        .SRC_IP(ETH_SRC_IP), .DST_IP(ETH_DST_IP),
        .SRC_PORT(ETH_PORT), .DST_PORT(ETH_PORT), .TLM_PORT(ETH_TLM_PORT),
        .TLM_BYTES(80)
    ) u_streamer (
        .clk(clk125), .rst(rst_125), .enable(eth_go), .alt_rate(eth_100fps),
        .live(eth_live),
        .pk_valid(pk_valid), .pk_len(pk_len), .pk_last(pk_last), .pk_pop(pk_pop),
        .pb_data(pb_data), .pb_pop(pb_pop),
        .txd(gmii_txd), .tx_en(gmii_tx_en), .frames_sent(frames_sent),
        .tlm_req(tlm_req), .tlm_data(tlm_data), .tlm_ack(tlm_ack)
    );

    // ---- MJPEG path health counters -> 7-segment (DIP 6 + DIP 4, settings 3-7)
    wire [15:0] d_brk_enc, d_brk_pkt;
    wire [7:0]  d_fps_enc, d_peak_kb;
    wire        d_v_ovf;
    // H.264: fps from the pictures sent; no JPEG marker checks
    reg  [15:0] h264_frames_d = 16'd0;
    always @(posedge clk125) h264_frames_d <= h264_frames;
    enc_diag #(.CLK_HZ(125_000_000), .LEVEL_W(16)) u_enc_diag (
        .clk(clk125), .rst(rst_125), .jpeg(out_mj),
        .enc_data(j_tdata), .enc_valid(j_tvalid),
        .pkt_data(pb_data), .pkt_pop(pb_pop), .pkt_level(pkt_level),
        .v_ovf_async(v_ovf), .p_ovf(p_ovf), .frame_tick(h264_frames != h264_frames_d),
        .brk_enc(d_brk_enc), .brk_pkt(d_brk_pkt), .fps_enc(d_fps_enc), .peak_kb(d_peak_kb),
        .v_ovf(d_v_ovf)
    );
    cdc_bus_handshake #(.W(50)) u_cdc_enc (
        .src_clk(clk125), .src_rst(rst_125),
        .src_data({p_ovf, d_v_ovf, d_peak_kb, d_fps_enc, d_brk_pkt, d_brk_enc}),
        .dst_clk(clk_sys), .dst_rst(rst_sys),
        .dst_data(enc_diag_sys), .dst_valid()
    );

    // ---- telemetry: the same values as the display, as UDP packets
    wire [247:0] mon_tlm;
    cdc_bus_handshake #(.W(248)) u_cdc_tlm (
        .src_clk(clk_sys), .src_rst(rst_sys), .src_data(mon_tlm_sys),
        .dst_clk(clk125),  .dst_rst(rst_125), .dst_data(mon_tlm), .dst_valid()
    );
    wire [7:0] sw125;
    genvar gd;
    generate for (gd = 0; gd < 8; gd = gd + 1) begin : g_sw125
        sync_bit u_sync (.clk(clk125), .d(sw[gd]), .q(sw125[gd]));
    end endgenerate
    wire [11:0] temp_code;
    die_temp u_die_temp (.clk(clk125), .rst(rst_125), .code(temp_code));

    // ======================= DDR3 ===========================================
    // MIG 7-series (build/ip/ddr3_mig from rtl/ddr3/ddr3_mig.prj): 400 MHz
    // DDR3-800, 4:1 -> ui_clk 100 MHz, 128-bit native port. sys_clk_i and the
    // IDELAYCTRL reference both come from clk200. XADC is ours (die_temp), so
    // the MIG gets the temperature through device_temp_i.
    // ddr_status (clk125) = {calibrated, phase, passes, errors, pass_cyc};
    // frame buffer: phase = 3, passes = frames written, errors = words lost,
    // pass_cyc = frames read.
    wire [82:0] ddr_status;
    generate if (USE_DDR3) begin : g_ddr3
        wire         ui_clk, ui_rst, calib_done;
        wire [27:0]  app_addr;
        wire [2:0]   app_cmd;
        wire         app_en, app_wdf_wren, app_wdf_end, app_rdy, app_wdf_rdy;
        wire [127:0] app_wdf_data, app_rd_data;
        wire [15:0]  app_wdf_mask;
        wire         app_rd_data_valid, app_rd_data_end;
        wire [11:0]  temp_ui;
        cdc_bus_handshake #(.W(12)) u_cdc_temp (
            .src_clk(clk125), .src_rst(rst_125), .src_data(temp_code),
            .dst_clk(ui_clk), .dst_rst(1'b0), .dst_data(temp_ui), .dst_valid()
        );
        ddr3_mig u_mig (
            .ddr3_dq(ddr3_dq), .ddr3_dqs_p(ddr3_dqs_p), .ddr3_dqs_n(ddr3_dqs_n),
            .ddr3_addr(ddr3_addr), .ddr3_ba(ddr3_ba), .ddr3_ras_n(ddr3_ras_n),
            .ddr3_cas_n(ddr3_cas_n), .ddr3_we_n(ddr3_we_n), .ddr3_reset_n(ddr3_reset_n),
            .ddr3_ck_p(ddr3_ck_p), .ddr3_ck_n(ddr3_ck_n), .ddr3_cke(ddr3_cke),
            .ddr3_cs_n(ddr3_cs_n), .ddr3_dm(ddr3_dm), .ddr3_odt(ddr3_odt),
            .sys_clk_i(clk200), .sys_rst(arst),
            .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
            .app_wdf_data(app_wdf_data), .app_wdf_end(app_wdf_end), .app_wdf_mask(app_wdf_mask),
            .app_wdf_wren(app_wdf_wren), .app_rd_data(app_rd_data),
            .app_rd_data_end(app_rd_data_end), .app_rd_data_valid(app_rd_data_valid),
            .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
            .app_sr_req(1'b0), .app_ref_req(1'b0), .app_zq_req(1'b0),
            .app_sr_active(), .app_ref_ack(), .app_zq_ack(),
            .ui_clk(ui_clk), .ui_clk_sync_rst(ui_rst), .init_calib_complete(calib_done),
            .device_temp_i(temp_ui), .device_temp()
        );
        if (DDR_MODE == 2) begin : g_fb
            wire [15:0] yuyv;
            wire        yuyv_valid, yuyv_last, yuyv_user;
            // H.264 builds: the video also feeds MJPEG, which may hold it
            // (v_tready); the CSC itself is always ready
            wire csc_ready;
            rgb_to_yuyv u_fb_csc (
                .clk(clk125), .rst(rst_125),
                .s_tdata(v_tdata), .s_tvalid(H264 ? v_tvalid && v_tready : v_tvalid), .s_tready(csc_ready),
                .s_tlast(v_tlast), .s_tuser(v_tuser),
                .m_tdata(yuyv), .m_tvalid(yuyv_valid), .m_tready(1'b1),
                .m_tlast(yuyv_last), .m_tuser(yuyv_user)
            );
            wire [15:0] fb_frames_w, fb_frames_r;
            wire [15:0] fb_frames_p;              // H.264: P pictures encoded (clk125)
            wire [31:0] fb_dropped;
            // read side: clk125 for the raster reader (MJPEG), clk_sys = the
            // encoders' CLK2 for H.264
            wire         rclk = H264 ? clk_sys : clk125;
            wire         rrst = H264 ? rst_sys : rst_125;
            wire [1:0]   done_buf, rd_buf;
            wire         done_toggle, q_valid, r_valid, r_pop;
            wire [23:0]  q_addr;
            wire [127:0] r_data;
            wire [151:0] rw_data;                 // H.264 reference pictures
            wire         rw_valid, rw_full;
            framebuf #(.IMG_W(ENC_W), .IMG_H(ENC_H)) u_fb (
                .clk(clk125), .rst(rst_125),
                .s_tdata(yuyv), .s_tvalid(yuyv_valid), .s_tuser(yuyv_user), .s_tlast(yuyv_last),
                .frames_w(fb_frames_w), .dropped(fb_dropped),
                .rclk(rclk), .rrst(rrst),
                .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
                .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
                .rw_data(rw_data), .rw_valid(rw_valid), .rw_full(rw_full),
                .ui_clk(ui_clk), .ui_rst(ui_rst), .calib_done(calib_done),
                .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
                .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
                .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
                .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid)
            );
            if (H264) begin : g_h264
                wire [15:0] h264_p_sys;
                // SPS (1280x720, Baseline, level 4.0) + PPS + start code, from
                // scripts/h264_eval.py: sps(1280, 720) + PPS + 00 00 00 01
                // PPS: deblocking_filter_control_present_flag = 1 (slices turn it off)
                h264_path #(.IMG_W(ENC_W), .IMG_H(ENC_H), .SPLIT(H264_SPLIT), .QP(H264_QP),
                            .GOP(H264_GOP), .PREFIX0_LEN(25),
                            .PREFIX0(200'h0000000167420028da014016e40000000168ce3c8000000001)) u_h264 (
                    .clk2(clk_sys), .rst2(rst_sys), .clk(clk50), .rst1(rst_50),
                    .clk125(clk125), .rst125(rst_125),
                    .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
                    .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
                    .rw_data(rw_data), .rw_valid(rw_valid), .rw_full(rw_full),
                    .enable(h264_en),
                    .m_tdata(jh_tdata), .m_tvalid(jh_tvalid), .m_tlast(jh_tlast),
                    .frames_enc(), .frames_p(h264_p_sys), .skips(), .ref_overflow(),
                    .frames_out(h264_frames), .out_overflow(h264_ovf)
                );
                assign fb_frames_r = h264_frames;       // pictures encoded and sent
                cdc_bus_handshake #(.W(16)) u_cdc_pframes (
                    .src_clk(clk_sys), .src_rst(rst_sys), .src_data(h264_p_sys),
                    .dst_clk(clk125), .dst_rst(rst_125), .dst_data(fb_frames_p), .dst_valid()
                );
                // MJPEG straight from the video, while selected
                assign e_tdata = v_tdata;  assign e_tvalid = v_tvalid && mj_gate;
                assign e_tlast = v_tlast;  assign e_tuser  = v_tuser;
                assign v_tready = mj_gate ? e_tready : 1'b1;
            end else begin : g_raster
                assign v_tready = csc_ready;
                assign rw_data = 152'd0;  assign rw_valid = 1'b0;
                assign fb_frames_p = 16'd0;
                fb_reader #(.IMG_W(ENC_W), .IMG_H(ENC_H)) u_rd (
                    .clk(clk125), .rst(rst_125),
                    .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
                    .q_addr(q_addr), .q_valid(q_valid),
                    .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
                    .m_tdata(e_tdata[15:0]), .m_tvalid(e_tvalid), .m_tready(e_tready),
                    .m_tlast(e_tlast), .m_tuser(e_tuser), .frames(fb_frames_r)
                );
                assign e_tdata[23:16] = 8'd0;
            end
            wire calib125;
            sync_bit u_sync_cal (.clk(clk125), .d(calib_done), .q(calib125));
            assign ddr_status = {calib125, 2'd3, fb_frames_w, fb_dropped, fb_frames_p, fb_frames_r};
        end else begin : g_memtest
            assign e_tdata = v_tdata;  assign e_tvalid = v_tvalid;  assign v_tready = e_tready;
            assign e_tlast = v_tlast;  assign e_tuser  = v_tuser;
            wire [15:0] passes;
            wire [31:0] errors, pass_cyc;
            wire [1:0]  phase;
            ddr3_memtest u_memtest (
                .clk(ui_clk), .rst(ui_rst), .calib_done(calib_done && DDR_MODE == 1),
                .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
                .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
                .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
                .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid),
                .passes(passes), .errors(errors), .pass_cyc(pass_cyc), .phase(phase)
            );
            reg calib_ui = 1'b0;
            always @(posedge ui_clk) calib_ui <= calib_done;
            cdc_bus_handshake #(.W(83)) u_cdc_ddr (
                .src_clk(ui_clk), .src_rst(ui_rst),
                .src_data({calib_ui, phase, passes, errors, pass_cyc}),
                .dst_clk(clk125), .dst_rst(rst_125), .dst_data(ddr_status), .dst_valid()
            );
        end
    end else begin : g_no_ddr3
        assign ddr_status = 83'd0;
        assign e_tdata = v_tdata;  assign e_tvalid = v_tvalid;  assign v_tready = e_tready;
        assign e_tlast = v_tlast;  assign e_tuser  = v_tuser;
    end endgenerate
    telemetry #(.PERIOD_CYC(TLM_PERIOD_CYC)) u_telemetry (
        .clk(clk125), .rst(rst_125), .mon(mon_tlm),
        .enc_diag({p_ovf, d_v_ovf, d_peak_kb, d_fps_enc, d_brk_pkt, d_brk_enc}),
        .dip(sw125), .temp_code(temp_code), .frames_sent(frames_sent), .ddr(ddr_status),
        .req(tlm_req), .data(tlm_data), .ack(tlm_ack)
    );

    rgmii_tx u_rgmii_tx (
        .clk(clk125), .clk_txc(clk125_txc), .txd(gmii_txd), .tx_en(gmii_tx_en),
        .rgmii_txc(eth_txc), .rgmii_txd(eth_txd), .rgmii_tx_ctl(eth_tx_ctl)
    );

    // ======================= LEDs ===========================================
    wire hb_sys, hb_pix;
    heartbeat #(.HALF_PERIOD(SYS_HB_HALF)) u_hb_sys (.clk(clk_sys),  .rst(rst_sys), .out(hb_sys));
    heartbeat #(.HALF_PERIOD(PIX_HB_HALF)) u_hb_pix (.clk(PixelClk), .rst(rst_pix), .out(hb_pix));

    assign led = {hpd, st_timing_ok, st_present, st_saw_vsync,
                  hb_pix, st_locked, mmcm_locked, hb_sys};
endmodule
`default_nettype wire
