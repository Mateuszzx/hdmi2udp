// -----------------------------------------------------------------------------
// h264_path: DDR3 frame buffer (read side) -> two hardh264 encoders (top and
// bottom slice of each picture) -> chunks for UDP (h264_merge).
//
//   h264_feed (clk2) -> h264_enc_core x2 (clk + clk2) -> h264_out x2 (clk)
//   -> async FIFOs u_afifo_o* -> h264_merge (clk125) -> packetizer
//
// clk2 = 2 x clk, phase-aligned (hardh264's CLK2 / CLK: same MMCM). Each
// encoder needs about 425 clk cycles per macroblock, so at 50 MHz the bigger
// slice of 720p (23 rows x 80) takes 15.6 ms of the 16.7 ms frame time.
// PREFIX0 (SPS, PPS, start code) goes before the top slice, a start code
// before the bottom one: see h264_out.v. hardh264 codes chroma with the luma
// QP, which is only right below QP 30.
//
// P frames (h264_feed: GOP): each encoder's reconstruction goes back to DDR3
// through an h264_refwr; the two share the reference write FIFO (rw_*,
// clk2) by priority (each offers a word at most every third cycle). The PPS
// in PREFIX0 must have deblocking_filter_control_present_flag = 1 (68 ce 3c
// 80): every slice turns the deblocking filter off, as the encoders'
// reconstruction is not deblocked.
// -----------------------------------------------------------------------------
`default_nettype none
module h264_path #(
    parameter integer IMG_W       = 1280,
    parameter integer IMG_H       = 720,
    parameter integer LINE_LOG2   = 11,
    parameter integer BUF_LOG2    = 22,
    parameter integer SPLIT       = 22,          // macroblock rows of the top slice
    parameter integer QP          = 22,          // 0..29
    parameter integer GOP         = 60,          // pictures per IDR
    parameter integer REF_BUF     = 4,           // reference buffers REF_BUF, REF_BUF+1
    parameter integer PREFIX0_LEN = 25,
    parameter [255:0] PREFIX0     = 200'h0000000167420028da014016e40000000168ce3c8000000001
) (
    input  wire         clk2,
    input  wire         rst2,
    input  wire         clk,
    input  wire         rst1,
    input  wire         clk125,
    input  wire         rst125,
    // framebuf read side (clk2)
    input  wire [1:0]   done_buf,
    input  wire         done_toggle,
    output wire [1:0]   rd_buf,
    output wire [23:0]  q_addr,
    output wire         q_valid,
    input  wire [127:0] r_data,
    input  wire         r_valid,
    output wire         r_pop,
    input  wire         enable,          // clk2: start new pictures (else idle;
                                         //   the next one after a pause is an IDR)
    // framebuf reference writes (clk2)
    output wire [151:0] rw_data,
    output wire         rw_valid,
    input  wire         rw_full,
    // chunks (clk125)
    output wire [7:0]   m_tdata,
    output wire         m_tvalid,
    output wire         m_tlast,
    // status
    output wire [15:0]  frames_enc,      // clk2
    output wire [15:0]  frames_p,        // clk2, P pictures among them
    output wire [31:0]  skips,           // clk2, P_Skip macroblocks of the last P picture
                                         //   {bottom slice, top slice}
    output wire         ref_overflow,    // clk2, sticky
    output wire [15:0]  frames_out,      // clk125
    output wire         out_overflow     // clk125, sticky
);
    wire [1:0]  newslice, newline, y_strobe, y_ready, c_strobe, c_ready, xdone, align, tdone;
    wire [1:0]  pslice;
    wire [63:0] y_data, c_data, y_ref, c_ref;
    wire        ref_start, ref_busy;
    wire [2:0]  rec_buf;
    wire [151:0] w_d [0:1];
    wire [1:0]  w_v, w_r, w_busy, w_ovf;

    h264_feed #(.IMG_W(IMG_W), .IMG_H(IMG_H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2),
                .SPLIT(SPLIT), .GOP(GOP), .REF_BUF(REF_BUF)) u_feed (
        .clk(clk2), .rst(rst2),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
        .newslice(newslice), .newline(newline),
        .y_data(y_data), .y_ref(y_ref), .y_strobe(y_strobe), .y_ready(y_ready),
        .c_data(c_data), .c_ref(c_ref), .c_strobe(c_strobe), .c_ready(c_ready),
        .xdone(xdone), .align(align), .tdone(tdone), .pslice(pslice),
        .ref_start(ref_start), .rec_buf(rec_buf), .ref_busy(ref_busy), .enable(enable),
        .frames(frames_enc), .pframes(frames_p), .busy()
    );
    assign ref_busy     = |w_busy;
    assign ref_overflow = |w_ovf;
    // reference write FIFO: writer 0 first (each offers a word every 3+ cycles)
    assign rw_valid = (w_v[0] || w_v[1]) && !rw_full;
    assign rw_data  = w_v[0] ? w_d[0] : w_d[1];
    assign w_r[0]   = !rw_full;
    assign w_r[1]   = !rw_full && !w_v[0];

    wire [8:0] o_din [0:1];
    wire       o_wr [0:1];
    wire       o_full [0:1];
    wire [8:0] o_dout [0:1];
    wire       o_valid [0:1];
    wire       o_pop [0:1];
    wire       o_ovf [0:1];

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : g_enc
        wire [7:0]  tb_byte;
        wire        tb_strobe, rec_s, rec_cs;
        wire [7:0]  dbg;                 // simulation profile (tb_h264)
        wire [31:0] rec_d;
        h264_enc_core #(.IMGWIDTH(IMG_W), .IWBITS(9),
                        .FIRSTMB(g == 0 ? 0 : SPLIT * (IMG_W / 16))) u_core (
            .CLK(clk), .CLK2(clk2),
            .NEWSLICE(newslice[g]), .NEWLINE(newline[g]), .QP(QP[5:0]),
            .xbuffer_DONE(xdone[g]),
            .intra4x4_READYI(y_ready[g]), .intra4x4_STROBEI(y_strobe[g]),
            .intra4x4_DATAI(y_data[32*g +: 32]),
            .intra8x8cc_readyi(c_ready[g]), .intra8x8cc_strobei(c_strobe[g]),
            .intra8x8cc_datai(c_data[32*g +: 32]),
            .tobytes_BYTE(tb_byte), .tobytes_STROBE(tb_strobe), .tobytes_DONE(tdone[g]),
            .ALIGN(align[g]),
            .PSLICE(pslice[g]),
            .intra4x4_REFI(y_ref[32*g +: 32]), .intra8x8cc_refi(c_ref[32*g +: 32]),
            .REC_STROBE(rec_s), .REC_CSTROBE(rec_cs), .REC_DATA(rec_d),
            .SKIPS(skips[16*g +: 16]), .DBG(dbg)
        );
        h264_refwr #(.MBW(IMG_W / 16), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2),
                     .FIRST_ROW(g == 0 ? 0 : SPLIT)) u_refwr (
            .clk(clk2), .rst(rst2), .start(ref_start), .rec_buf(rec_buf),
            .rec_strobe(rec_s), .rec_cstrobe(rec_cs), .rec_data(rec_d),
            .w_data(w_d[g]), .w_valid(w_v[g]), .w_ready(w_r[g]),
            .busy(w_busy[g]), .overflow(w_ovf[g])
        );
        // tobytes runs on CLK2 (see h264_enc_core), so does h264_out
        h264_out #(.PREFIX_LEN(g == 0 ? PREFIX0_LEN : 4),
                   .PREFIX(g == 0 ? PREFIX0 : 256'h00000001)) u_out (
            .clk(clk2), .rst(rst2), .newslice(newslice[g]),
            .enc_byte(tb_byte), .enc_strobe(tb_strobe), .enc_done(tdone[g]),
            .f_din(o_din[g]), .f_wr(o_wr[g]), .f_full(o_full[g]), .overflow(o_ovf[g])
        );
        async_fifo #(.W(9), .AW(9)) u_afifo_o (
            .wclk(clk2), .wrst(rst2), .din(o_din[g]), .wr_en(o_wr[g]), .full(o_full[g]),
            .rclk(clk125), .rrst(rst125), .dout(o_dout[g]), .dout_valid(o_valid[g]),
            .rd_en(o_pop[g])
        );
    end endgenerate

    wire m_ovf;
    h264_merge u_merge (
        .clk(clk125), .rst(rst125),
        .s0_data(o_dout[0]), .s0_valid(o_valid[0]), .s0_pop(o_pop[0]),
        .s1_data(o_dout[1]), .s1_valid(o_valid[1]), .s1_pop(o_pop[1]),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tlast(m_tlast),
        .frames(frames_out), .overflow(m_ovf)
    );
    // encoder-side drops (clk2) folded in through a synchroniser
    wire o_ovf125;
    sync_bit u_sync_oovf (.clk(clk125), .d(o_ovf[0] | o_ovf[1]), .q(o_ovf125));
    assign out_overflow = m_ovf | o_ovf125;
endmodule
`default_nettype wire
