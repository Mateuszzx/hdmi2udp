// -----------------------------------------------------------------------------
// hdmi_monitor: everything between dvi2rgb's video outputs and the board's
// LEDs / 7-segment display. Vendor-IP-free so it can be simulated on its own.
//
//   pixel domain : timing_meter (counts on PixelClk)
//   CDC          : cdc_bus_handshake  pix -> sys  (one 230-bit snapshot)
//   sys domain   : measurement gates (1 s, 100 us), staleness watchdog,
//                  display select / BCD / 7-seg mux, status flags
//
// Display (sel = DIP 1-3, DIP 3 = MSB; see hdmi2udp_top.v):
//   0 fps        1 h_active   2 v_active   3 h_total
//   4 v_total    5 pixel clock in MHz ("74.25")
//   6 h_sync     7 link errors per second (lines with a wrong DE width;
//                  0 = clean TMDS input, > 0 = bit errors on HDMI IN)
//   "----" = no pixel clock lock / no valid frames / value > 9999.
//
// Diagnostics page (page = 1, DIP 6), shown whenever the clock is locked:
//   0 link errors/s, channel 0 (blue + syncs)  - real bit errors, see
//   1 link errors/s, channel 1 (green)           tmds_link_diag.v
//   2 link errors/s, channel 2 (red)
//     with show_raw = 1: strict DVI encoder-rule violations/s instead
//     (high here but ~0 above = the source's encoder deviates, link is fine)
//   3/4/5 IDELAY eye width in taps (78 ps), channel 0/1/2
//         (one bit = 1347 ps = ~17 taps at 742.5 Mb/s; bigger = more margin)
//   6 alignment error flags "r g b" (1 = PhaseAlign gave up on that channel)
//   7 TMDS clock lock losses since reset
//   with show_raw = 1, settings 3-7 show the live MJPEG path (enc_diag.v):
//   3 overflow flags "v p" (video FIFO, packet buffer; 1 = overflowed)
//   4 frames without EOI at the encoder output, since reset
//   5 frames without EOI in the bytes sent to Ethernet, since reset
//   6 JPEG frames per second at the encoder output
//   7 peak packet-buffer fill since reset, KB (buffer = 32 KB)
//   show_raw = 1: display the latest measurements even without valid frames
//                 (debug: e.g. the source sends HDMI data islands).
// -----------------------------------------------------------------------------
`default_nettype none
module hdmi_monitor #(
    parameter integer SYS_HZ          = 100_000_000,
    parameter integer FPS_GATE_CYC    = SYS_HZ,           // 1 s window
    parameter integer PCLK_GATE_CYC   = SYS_HZ / 10_000,  // 100 us -> 10 kHz units
    parameter integer DISP_UPD_CYC    = SYS_HZ / 4,       // display latch rate 4 Hz
    parameter integer STALE_CYC       = SYS_HZ / 100,     // 10 ms without CDC update
    parameter integer REFRESH_CYC     = SYS_HZ / 1000,    // 7-seg: 1 kHz per digit
    parameter integer PIX_TIMEOUT_CYC = 8_000_000,        // pixel clocks w/o VSync
    parameter integer EXP_H_ACTIVE    = 1280,
    parameter integer EXP_V_ACTIVE    = 720,
    parameter integer EXP_H_TOTAL     = 1650,
    parameter integer EXP_V_TOTAL     = 750,
    parameter [0:0]   SEG_ACTIVE_LOW  = 1'b1,
    parameter [0:0]   EN_ACTIVE_LOW   = 1'b1,
    parameter [0:0]   REVERSE_DIGITS  = 1'b0
) (
    // system domain
    input  wire        sys_clk,
    input  wire        sys_rst,
    input  wire [2:0]  sel,            // display select (synchronous to sys_clk)
    input  wire        page,           // 0: video timing, 1: link diagnostics
    input  wire        show_raw,       // 1: show values even if frames aren't valid
    input  wire        pix_locked,     // async, e.g. dvi2rgb pLocked
    output wire [7:0]  seg,
    output wire [3:0]  seg_en,
    output reg         st_locked    = 1'b0,
    output reg         st_present   = 1'b0,
    output reg         st_saw_vsync = 1'b0,
    output reg         st_timing_ok = 1'b0,

    // pixel domain
    input  wire        pix_clk,
    input  wire        pix_rst,
    input  wire        vid_de,
    input  wire        vid_hs,
    input  wire        vid_vs,
    input  wire [29:0] tmds_sym,       // dvi2rgb raw symbols {ch2,ch1,ch0} (BUFR domain)
    input  wire [2:0]  tmds_vld,
    input  wire [14:0] eye_size,       // {ch2,ch1,ch0}, 5 bits each (quasi-static)
    input  wire [2:0]  align_err,
    // MJPEG path diagnostics, already in the system domain
    input  wire [49:0] enc_diag,       // {p_ovf, v_ovf, peak_kb, fps_enc, brk_pkt, brk_enc}
    output wire [229:0] pix_meas,      // raw measurements for ILA (see layout below)
    output reg  [247:0] tlm = 248'd0   // sys_clk, for telemetry.v (layout there)
);
    // ======================= sys: measurement gates =========================
    localparam integer GF_W = $clog2(FPS_GATE_CYC);
    localparam integer GP_W = $clog2(PCLK_GATE_CYC);

    reg [GF_W-1:0] gf_cnt = {GF_W{1'b0}};
    reg [GP_W-1:0] gp_cnt = {GP_W{1'b0}};
    reg            gate_fps_tgl  = 1'b0;
    reg            gate_pclk_tgl = 1'b0;

    always @(posedge sys_clk) begin
        if (sys_rst) begin
            gf_cnt <= {GF_W{1'b0}};
            gp_cnt <= {GP_W{1'b0}};
        end else begin
            if (gf_cnt == FPS_GATE_CYC - 1) begin
                gf_cnt       <= {GF_W{1'b0}};
                gate_fps_tgl <= ~gate_fps_tgl;
            end else begin
                gf_cnt <= gf_cnt + 1'b1;
            end
            if (gp_cnt == PCLK_GATE_CYC - 1) begin
                gp_cnt        <= {GP_W{1'b0}};
                gate_pclk_tgl <= ~gate_pclk_tgl;
            end else begin
                gp_cnt <= gp_cnt + 1'b1;
            end
        end
    end

    // ======================= pix: timing meter ==============================
    wire [11:0] h_active, h_total, h_sync, v_active, v_total, v_sync;
    wire [7:0]  fps;
    wire [15:0] pclk_cnt;
    wire [15:0] err_cnt;
    wire        hs_pol, vs_pol, present, saw_vsync, frame_tick;

    timing_meter #(
        .W(12), .FPS_W(8), .PCLK_W(16), .TIMEOUT_CYC(PIX_TIMEOUT_CYC)
    ) u_meter (
        .clk(pix_clk), .rst(pix_rst),
        .de(vid_de), .hs(vid_hs), .vs(vid_vs),
        .gate_fps_tgl(gate_fps_tgl), .gate_pclk_tgl(gate_pclk_tgl),
        .h_active(h_active), .h_total(h_total), .h_sync(h_sync),
        .v_active(v_active), .v_total(v_total), .v_sync(v_sync),
        .hs_pol(hs_pol), .vs_pol(vs_pol),
        .fps(fps), .pclk_cnt(pclk_cnt), .err_cnt(err_cnt),
        .present(present), .saw_vsync(saw_vsync), .frame_tick(frame_tick)
    );

    // per-channel invalid-symbol counters (same 1 s window as fps)
    wire [47:0] link_err, strict_err;
    tmds_link_diag #(.CNT_W(16)) u_diag (
        .clk(pix_clk), .rst(pix_rst), .sym_in(tmds_sym), .vld_in(tmds_vld),
        .gate_tgl(gate_fps_tgl), .link_cnt(link_err), .strict_cnt(strict_err)
    );
    reg [14:0] eye_q = 15'd0;
    reg [2:0]  aerr_q = 3'd0;
    always @(posedge pix_clk) begin
        eye_q  <= eye_size;
        aerr_q <= align_err;
    end

    // Snapshot layout (also exported for the ILA):
    //  [229:182] strict encoder-rule violations/s {ch2,ch1,ch0}, 16 bits each
    //  [181:179] align_err {ch2,ch1,ch0}   [178:164] eye size {ch2,ch1,ch0}
    //  [163:116] link errors/s {ch2,ch1,ch0}, 16 bits each
    //  [115:100] err_cnt
    //  [99] present [98] saw_vsync [97] hs_pol [96] vs_pol
    //  [95:88] fps  [87:72] pclk_cnt
    //  [71:60] h_active [59:48] h_total [47:36] h_sync
    //  [35:24] v_active [23:12] v_total [11:0]  v_sync
    assign pix_meas = {strict_err, aerr_q, eye_q, link_err, err_cnt, present, saw_vsync, hs_pol, vs_pol, fps, pclk_cnt,
                       h_active, h_total, h_sync, v_active, v_total, v_sync};

    // ======================= CDC pix -> sys =================================
    wire [229:0] m;
    wire        m_valid;

    cdc_bus_handshake #(.W(230)) u_cdc (
        .src_clk(pix_clk), .src_rst(pix_rst), .src_data(pix_meas),
        .dst_clk(sys_clk), .dst_rst(sys_rst), .dst_data(m), .dst_valid(m_valid)
    );

    wire locked_s;
    sync_bit #(.STAGES(2)) u_sync_lock (.clk(sys_clk), .d(pix_locked), .q(locked_s));

    // staleness watchdog: pixel clock stopped -> no more handshakes
    localparam integer ST_W = $clog2(STALE_CYC + 1);
    reg [ST_W-1:0] stale_cnt = {ST_W{1'b0}};
    wire           stale     = (stale_cnt == STALE_CYC);

    always @(posedge sys_clk) begin
        if (sys_rst || m_valid)
            stale_cnt <= {ST_W{1'b0}};
        else if (!stale)
            stale_cnt <= stale_cnt + 1'b1;
    end

    wire [15:0] m_str2      = m[229:214];
    wire [15:0] m_str1      = m[213:198];
    wire [15:0] m_str0      = m[197:182];
    wire [2:0]  m_aerr      = m[181:179];
    wire [4:0]  m_eye2      = m[178:174];
    wire [4:0]  m_eye1      = m[173:169];
    wire [4:0]  m_eye0      = m[168:164];
    wire [15:0] m_sym2      = m[163:148];
    wire [15:0] m_sym1      = m[147:132];
    wire [15:0] m_sym0      = m[131:116];
    wire [15:0] m_err       = m[115:100];
    wire        m_present   = m[99];
    wire        m_saw_vsync = m[98];
    wire [7:0]  m_fps       = m[95:88];
    wire [15:0] m_pclk      = m[87:72];
    wire [11:0] m_h_active  = m[71:60];
    wire [11:0] m_h_total   = m[59:48];
    wire [11:0] m_h_sync    = m[47:36];
    wire [11:0] m_v_active  = m[35:24];
    wire [11:0] m_v_total   = m[23:12];
    wire [11:0] m_v_sync    = m[11:0];

    wire video_ok = locked_s && !stale && m_present;

    // TMDS clock lock losses since reset (sys domain)
    reg        locked_d  = 1'b0;
    reg [15:0] lock_loss = 16'd0;
    always @(posedge sys_clk) begin
        locked_d <= locked_s;
        if (sys_rst)
            lock_loss <= 16'd0;
        else if (locked_d && !locked_s && lock_loss != 16'hFFFF)
            lock_loss <= lock_loss + 1'b1;
    end
    function [15:0] sat9999(input [15:0] v);
        sat9999 = (v > 16'd9999) ? 16'd9999 : v;
    endfunction

    always @(posedge sys_clk) begin
        if (sys_rst) begin
            st_locked    <= 1'b0;
            st_present   <= 1'b0;
            st_saw_vsync <= 1'b0;
            st_timing_ok <= 1'b0;
        end else begin
            st_locked    <= locked_s;
            st_present   <= video_ok;
            st_saw_vsync <= st_saw_vsync | (locked_s && !stale && m_saw_vsync);
            st_timing_ok <= video_ok &&
                            m_h_active == EXP_H_ACTIVE && m_v_active == EXP_V_ACTIVE &&
                            m_h_total  == EXP_H_TOTAL  && m_v_total  == EXP_V_TOTAL;
        end
    end

    // telemetry: without a running pixel clock the last snapshot is stale -> 0
    wire meas_ok = locked_s && !stale;
    always @(posedge sys_clk)
        tlm <= {meas_ok, video_ok, st_saw_vsync, st_timing_ok,
                meas_ok & m[97], meas_ok & m[96], lock_loss,
                {226{meas_ok}} & {m[229:116], m_err, m_fps, m_pclk, m[71:0]}};

    // ======================= display =======================================
    reg [15:0] val_sel;
    reg        val_ok;
    always @* begin
        val_ok = video_ok || (show_raw && locked_s && !stale);
        if (page) begin
            val_ok = locked_s && !stale;
            case (sel)
                3'd0: val_sel = sat9999(show_raw ? m_str0 : m_sym0);
                3'd1: val_sel = sat9999(show_raw ? m_str1 : m_sym1);
                3'd2: val_sel = sat9999(show_raw ? m_str2 : m_sym2);
                3'd3: val_sel = {11'd0, m_eye0};
                3'd4: val_sel = {11'd0, m_eye1};
                3'd5: val_sel = {11'd0, m_eye2};
                3'd6: val_sel = m_aerr[2] * 16'd100 + m_aerr[1] * 16'd10 + m_aerr[0];
                default: begin val_sel = sat9999(lock_loss); val_ok = 1'b1; end
            endcase
            if (show_raw) begin            // MJPEG path diagnostics (enc_diag.v)
                case (sel)
                    3'd3: val_sel = enc_diag[48] * 16'd10 + enc_diag[49];
                    3'd4: val_sel = sat9999(enc_diag[15:0]);
                    3'd5: val_sel = sat9999(enc_diag[31:16]);
                    3'd6: val_sel = {8'd0, enc_diag[39:32]};
                    3'd7: val_sel = {8'd0, enc_diag[47:40]};
                    default: ;
                endcase
                if (sel >= 3'd3) val_ok = 1'b1;
            end
        end else
        case (sel)
            3'd0: val_sel = {8'd0, m_fps};
            3'd1: val_sel = {4'd0, m_h_active};
            3'd2: val_sel = {4'd0, m_v_active};
            3'd3: val_sel = {4'd0, m_h_total};
            3'd4: val_sel = {4'd0, m_v_total};
            3'd5: begin val_sel = m_pclk; val_ok = locked_s && !stale; end
            3'd6: val_sel = {4'd0, m_h_sync};
            default: val_sel = sat9999(m_err);
        endcase
    end

    // latch at a human-readable rate (a jittering last digit is unreadable),
    // but react immediately to select changes and loss of signal
    localparam integer DU_W = $clog2(DISP_UPD_CYC);
    reg [DU_W-1:0] du_cnt   = {DU_W{1'b0}};
    reg [15:0]     disp_val = 16'd0;
    reg            disp_ok  = 1'b0;
    reg [4:0]      disp_sel = 5'd0;   // {show_raw, page, sel}

    always @(posedge sys_clk) begin
        if (sys_rst) begin
            du_cnt  <= {DU_W{1'b0}};
            disp_ok <= 1'b0;
        end else if (du_cnt == DISP_UPD_CYC - 1 || {show_raw, page, sel} != disp_sel || (disp_ok && !val_ok)) begin
            du_cnt   <= {DU_W{1'b0}};
            disp_val <= val_sel;
            disp_ok  <= val_ok;
            disp_sel <= {show_raw, page, sel};
        end else begin
            du_cnt <= du_cnt + 1'b1;
        end
    end

    wire [15:0] bcd;
    wire        bcd_ovf;
    bin2bcd u_bcd (.bin(disp_val[13:0]), .bcd(bcd), .ovf(bcd_ovf));

    wire show_dash = !disp_ok || bcd_ovf || (disp_val[15:14] != 2'b00);
    wire is_mhz    = (disp_sel[3:0] == 4'd5);

    // leading-zero blanking (pixel clock keeps "0.xx" format)
    wire       z3 = (bcd[15:12] == 4'd0);
    wire       z2 = z3 && (bcd[11:8] == 4'd0);
    wire       z1 = z2 && (bcd[7:4]  == 4'd0);
    wire [3:0] blank = show_dash ? 4'b0000 :
                       is_mhz    ? {z3, 3'b000} : {z3, z2, z1, 1'b0};

    seven_seg_mux #(
        .REFRESH_CYC(REFRESH_CYC), .SEG_ACTIVE_LOW(SEG_ACTIVE_LOW),
        .EN_ACTIVE_LOW(EN_ACTIVE_LOW), .REVERSE_DIGITS(REVERSE_DIGITS)
    ) u_7seg (
        .clk(sys_clk), .rst(sys_rst),
        .digits(bcd),
        .blank(blank),
        .dash({4{show_dash}}),
        .dp((is_mhz && !show_dash) ? 4'b0100 : 4'b0000),
        .seg(seg), .en(seg_en)
    );
endmodule
`default_nettype wire
