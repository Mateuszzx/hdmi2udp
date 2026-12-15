// -----------------------------------------------------------------------------
// timing_meter: measures the raster of a DVI/RGB video stream, in the pixel
// clock domain (connect to dvi2rgb PixelClk / vid_pVDE / vid_pHSync / vid_pVSync).
//
// Per frame (updated at each VSync leading edge):
//   h_active  pixels with DE=1 in the last active line
//   h_total   pixel clocks between two HSync leading edges
//   h_sync    HSync pulse width in pixel clocks
//   v_active  lines containing DE=1 in the last frame
//   v_total   HSync leading edges between two VSync leading edges
//   v_sync    VSync pulse width in lines
//   hs_pol / vs_pol   detected sync polarity (1 = positive / active-high)
//
// Per gate window (windows defined by toggles from a reference-clock domain):
//   fps       VSync leading edges in the last `gate_fps_tgl` window (1 s)
//   pclk_cnt  pixel clocks in the last `gate_pclk_tgl` window
//             (100 us window -> pixel clock in units of 10 kHz, 74.25 MHz = 7425)
//
// Status:
//   present    >= 2 complete frames seen and VSync seen within TIMEOUT_CYC
//   saw_vsync  sticky: at least one VSync leading edge since reset
//   frame_tick one-cycle pulse whenever the per-frame values are updated
//
// Sync polarity is detected automatically: the level HSync/VSync have at the
// start of active video (DE rising) is their inactive level. A new polarity is
// only accepted when two consecutive lines agree, so a single corrupted
// control token (= one-pixel DE glitch during a sync pulse) can't flip it.
//
// Link quality:
//   err_cnt   active lines per gate_fps window (1 s) whose DE width differs
//             from the previous line. 0 on a clean link; every TMDS bit error
//             that turns a control token into "data" adds ~2.
// -----------------------------------------------------------------------------
`default_nettype none
module timing_meter #(
    parameter integer W           = 12,          // h/v counter width (max 4095)
    parameter integer FPS_W       = 8,
    parameter integer PCLK_W      = 16,
    parameter integer ERR_W       = 16,
    parameter integer TIMEOUT_CYC = 8_000_000    // ~108 ms at 74.25 MHz
) (
    input  wire              clk,
    input  wire              rst,

    input  wire              de,
    input  wire              hs,
    input  wire              vs,

    input  wire              gate_fps_tgl,    // async (other clock domain)
    input  wire              gate_pclk_tgl,   // async (other clock domain)

    output reg  [W-1:0]      h_active  = {W{1'b0}},
    output reg  [W-1:0]      h_total   = {W{1'b0}},
    output reg  [W-1:0]      h_sync    = {W{1'b0}},
    output reg  [W-1:0]      v_active  = {W{1'b0}},
    output reg  [W-1:0]      v_total   = {W{1'b0}},
    output reg  [W-1:0]      v_sync    = {W{1'b0}},
    output reg               hs_pol    = 1'b1,
    output reg               vs_pol    = 1'b1,
    output reg  [FPS_W-1:0]  fps       = {FPS_W{1'b0}},
    output reg  [PCLK_W-1:0] pclk_cnt  = {PCLK_W{1'b0}},
    output reg  [ERR_W-1:0]  err_cnt   = {ERR_W{1'b0}},
    output reg               present   = 1'b0,
    output reg               saw_vsync = 1'b0,
    output reg               frame_tick = 1'b0
);
    localparam [W-1:0] W_MAX = {W{1'b1}};
    localparam integer TO_W  = $clog2(TIMEOUT_CYC + 1);

    // ---------------- input stage ----------------
    reg de_q = 1'b0, hs_q = 1'b0, vs_q = 1'b0;
    always @(posedge clk) begin
        de_q <= de;
        hs_q <= hs;
        vs_q <= vs;
    end

    reg  de_d = 1'b0;
    always @(posedge clk) de_d <= de_q;
    wire de_rise = de_q & ~de_d;
    wire de_fall = ~de_q & de_d;

    // inactive level = level seen at the start of active video, confirmed by
    // two consecutive lines (glitch-proof)
    reg hs_inact = 1'b0, vs_inact = 1'b0;
    reg hs_smp   = 1'b0, vs_smp   = 1'b0, smp_vld = 1'b0;
    wire pol_agree  = smp_vld && (hs_q == hs_smp) && (vs_q == vs_smp);
    // a confirmed polarity change invalidates the frame in progress
    wire pol_change = de_rise && pol_agree &&
                      ((hs_q != hs_inact) || (vs_q != vs_inact));

    always @(posedge clk) begin
        if (rst) begin
            hs_inact <= 1'b0;
            vs_inact <= 1'b0;
            smp_vld  <= 1'b0;
        end else if (de_rise) begin
            hs_smp  <= hs_q;
            vs_smp  <= vs_q;
            smp_vld <= 1'b1;
            if (pol_agree) begin
                hs_inact <= hs_q;
                vs_inact <= vs_q;
            end
        end
    end

    wire hs_a = hs_q ^ hs_inact;   // 1 while in sync pulse, polarity-free
    wire vs_a = vs_q ^ vs_inact;

    reg  hs_a_d = 1'b0, vs_a_d = 1'b0;
    always @(posedge clk) begin
        hs_a_d <= hs_a;
        vs_a_d <= vs_a;
    end

    wire hs_start = hs_a  & ~hs_a_d;
    wire hs_end   = ~hs_a &  hs_a_d;
    wire vs_start = vs_a  & ~vs_a_d;
    wire vs_end   = ~vs_a &  vs_a_d;

    // ---------------- horizontal ----------------
    reg [W-1:0] h_cnt   = {W{1'b0}};  // clocks since last HSync start
    reg [W-1:0] hsw_cnt = {W{1'b0}};  // HSync width
    reg [W-1:0] de_cnt  = {W{1'b0}};  // DE width in this line
    reg [W-1:0] h_total_cur  = {W{1'b0}};
    reg [W-1:0] h_sync_cur   = {W{1'b0}};
    reg [W-1:0] h_active_cur = {W{1'b0}};
    reg         line_err     = 1'b0;      // 1-cycle: DE width != previous line
    reg         prev_vld     = 1'b0;

    always @(posedge clk) begin
        if (rst) begin
            h_cnt    <= {W{1'b0}};
            hsw_cnt  <= {W{1'b0}};
            de_cnt   <= {W{1'b0}};
            line_err <= 1'b0;
            prev_vld <= 1'b0;
        end else begin
            // total: period of HSync leading edges
            if (hs_start) begin
                h_total_cur <= h_cnt;
                h_cnt       <= {{(W-1){1'b0}}, 1'b1};
            end else if (h_cnt != W_MAX) begin
                h_cnt <= h_cnt + 1'b1;
            end

            // sync width
            if (hs_start)
                hsw_cnt <= {{(W-1){1'b0}}, 1'b1};
            else if (hs_a && hsw_cnt != W_MAX)
                hsw_cnt <= hsw_cnt + 1'b1;
            if (hs_end)
                h_sync_cur <= hsw_cnt;

            // active width
            if (de_rise)
                de_cnt <= {{(W-1){1'b0}}, 1'b1};
            else if (de_q && de_cnt != W_MAX)
                de_cnt <= de_cnt + 1'b1;
            line_err <= 1'b0;
            if (de_fall) begin
                h_active_cur <= de_cnt;
                prev_vld     <= 1'b1;
                line_err     <= prev_vld && (de_cnt != h_active_cur);
            end
        end
    end

    // ---------------- vertical ----------------
    reg [W-1:0] line_cnt = {W{1'b0}};  // HSync starts since VSync start
    reg [W-1:0] act_cnt  = {W{1'b0}};  // DE lines since VSync start
    reg [W-1:0] vsw_cnt  = {W{1'b0}};
    reg [W-1:0] v_sync_cur = {W{1'b0}};
    reg [1:0]   frames   = 2'd0;       // saturating count of VSync starts
    reg [TO_W-1:0] to_cnt = {TO_W{1'b0}};

    always @(posedge clk) begin
        frame_tick <= 1'b0;
        if (rst) begin
            line_cnt  <= {W{1'b0}};
            act_cnt   <= {W{1'b0}};
            vsw_cnt   <= {W{1'b0}};
            frames    <= 2'd0;
            to_cnt    <= {TO_W{1'b0}};
            present   <= 1'b0;
            saw_vsync <= 1'b0;
        end else begin
            // VSync width in lines (edges are aligned to HSync start)
            if (vs_start)
                vsw_cnt <= {{(W-1){1'b0}}, hs_start};
            else if (vs_a && hs_start && vsw_cnt != W_MAX)
                vsw_cnt <= vsw_cnt + 1'b1;
            if (vs_end)
                v_sync_cur <= vsw_cnt;

            if (vs_start) begin
                // publish the frame that just ended
                v_total    <= line_cnt + hs_start;
                v_active   <= act_cnt;
                h_total    <= h_total_cur;
                h_active   <= h_active_cur;
                h_sync     <= h_sync_cur;
                v_sync     <= v_sync_cur;
                hs_pol     <= ~hs_inact;
                vs_pol     <= ~vs_inact;
                frame_tick <= 1'b1;

                line_cnt  <= {W{1'b0}};
                act_cnt   <= {W{1'b0}};
                saw_vsync <= 1'b1;
                to_cnt    <= {TO_W{1'b0}};
                if (frames != 2'd3) frames <= frames + 1'b1;
                // 1st VSync starts the 1st full frame; at the 2nd it is complete
                present   <= (frames >= 2'd1);
            end else if (pol_change) begin
                present <= 1'b0;
                frames  <= 2'd0;
            end else begin
                if (hs_start && line_cnt != W_MAX) line_cnt <= line_cnt + 1'b1;
                if (de_rise  && act_cnt  != W_MAX) act_cnt  <= act_cnt  + 1'b1;

                if (to_cnt == TIMEOUT_CYC) begin
                    present <= 1'b0;
                    frames  <= 2'd0;
                end else begin
                    to_cnt <= to_cnt + 1'b1;
                end
            end
        end
    end

    // ---------------- gated counters (fps, pixel clock) ----------------
    wire gf_s, gp_s;
    reg  gf_d = 1'b0, gp_d = 1'b0;
    sync_bit #(.STAGES(2)) u_sync_gf (.clk(clk), .d(gate_fps_tgl),  .q(gf_s));
    sync_bit #(.STAGES(2)) u_sync_gp (.clk(clk), .d(gate_pclk_tgl), .q(gp_s));

    wire gf_edge = gf_s ^ gf_d;
    wire gp_edge = gp_s ^ gp_d;

    reg [FPS_W-1:0]  fps_acc  = {FPS_W{1'b0}};
    reg [PCLK_W-1:0] pclk_acc = {PCLK_W{1'b0}};
    reg [ERR_W-1:0]  err_acc  = {ERR_W{1'b0}};

    always @(posedge clk) begin
        gf_d <= gf_s;
        gp_d <= gp_s;
        if (rst) begin
            fps_acc  <= {FPS_W{1'b0}};
            pclk_acc <= {PCLK_W{1'b0}};
            fps      <= {FPS_W{1'b0}};
            pclk_cnt <= {PCLK_W{1'b0}};
            err_acc  <= {ERR_W{1'b0}};
            err_cnt  <= {ERR_W{1'b0}};
        end else begin
            if (gf_edge) begin
                err_cnt <= err_acc;
                err_acc <= {{(ERR_W-1){1'b0}}, line_err};
            end else if (line_err && err_acc != {ERR_W{1'b1}}) begin
                err_acc <= err_acc + 1'b1;
            end

            if (gf_edge) begin
                fps     <= fps_acc;
                fps_acc <= {{(FPS_W-1){1'b0}}, vs_start};
            end else if (vs_start && fps_acc != {FPS_W{1'b1}}) begin
                fps_acc <= fps_acc + 1'b1;
            end

            if (gp_edge) begin
                pclk_cnt <= pclk_acc;
                pclk_acc <= {{(PCLK_W-1){1'b0}}, 1'b1};
            end else if (pclk_acc != {PCLK_W{1'b1}}) begin
                pclk_acc <= pclk_acc + 1'b1;
            end
        end
    end
endmodule
`default_nettype wire
