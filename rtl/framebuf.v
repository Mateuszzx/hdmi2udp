// -----------------------------------------------------------------------------
// framebuf: triple-buffered 4:2:0 frame store in DDR3 (layout: fb_writer.v).
//   YUYV in (clk, no backpressure) -> fb_writer -> async FIFO -> ddr_port (ui_clk)
//   read side (rclk): word addresses in -> ddr_port -> data back in order.
// The reader itself sits outside, on the rclk side: h264_feed (macroblocks,
// H.264; in tb_framebuf the raster sim/fb_reader.v). It must keep at most 448 words
// in flight (requested, data not yet popped): the FIFOs are 512 deep and the
// data FIFO is never checked for space.
// Frame bookkeeping crosses with cdc_bus_handshake (u_cdc_fb*): the newest
// complete buffer (done_buf + done_toggle) to rclk, the buffer the reader is
// on (rd_buf) back to clk. A late rd_buf is harmless: the writer also avoids
// done_buf, and the reader only ever starts on done_buf.
// rw_*: a second write stream on the rclk side, {word address, data} like the
// writer's (the H.264 encoders' reference pictures); ddr_port takes it when
// the input writer has nothing waiting. rw_valid must not be set while
// rw_full.
// The async FIFOs are named u_afifo_* (constraints/mimas_a7_m1.xdc bounds
// their Gray-pointer crossings).
// -----------------------------------------------------------------------------
`default_nettype none
module framebuf #(
    parameter integer IMG_W     = 1280,
    parameter integer IMG_H     = 720,
    parameter integer LINE_LOG2 = 11,
    parameter integer BUF_LOG2  = 22
) (
    input  wire         clk,
    input  wire         rst,
    // YUYV in
    input  wire [15:0]  s_tdata,
    input  wire         s_tvalid,
    input  wire         s_tuser,
    input  wire         s_tlast,
    // status (clk)
    output wire [15:0]  frames_w,
    output wire [31:0]  dropped,
    // read side (rclk)
    input  wire         rclk,
    input  wire         rrst,
    output wire [1:0]   done_buf,
    output wire         done_toggle,
    input  wire [1:0]   rd_buf,
    input  wire [23:0]  q_addr,
    input  wire         q_valid,
    output wire [127:0] r_data,
    output wire         r_valid,
    input  wire         r_pop,
    input  wire [151:0] rw_data,
    input  wire         rw_valid,
    output wire         rw_full,
    // MIG user interface
    input  wire         ui_clk,
    input  wire         ui_rst,
    input  wire         calib_done,
    output wire [27:0]  app_addr,
    output wire [2:0]   app_cmd,
    output wire         app_en,
    output wire [127:0] app_wdf_data,
    output wire         app_wdf_wren,
    output wire         app_wdf_end,
    output wire [15:0]  app_wdf_mask,
    input  wire         app_rdy,
    input  wire         app_wdf_rdy,
    input  wire [127:0] app_rd_data,
    input  wire         app_rd_data_valid
);
    wire [1:0]   rd_buf_w, done_buf_w;
    wire         done_toggle_w;

    // ---- writer
    wire [151:0] w_data, w_dout;
    wire         w_valid, w_full, w_dvalid, w_pop;
    fb_writer #(.IMG_W(IMG_W), .IMG_H(IMG_H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2)) u_wr (
        .clk(clk), .rst(rst),
        .s_tdata(s_tdata), .s_tvalid(s_tvalid), .s_tuser(s_tuser), .s_tlast(s_tlast),
        .w_data(w_data), .w_valid(w_valid), .w_full(w_full),
        .rd_buf(rd_buf_w), .done_buf(done_buf_w), .done_toggle(done_toggle_w),
        .frames(frames_w), .dropped(dropped)
    );
    async_fifo #(.W(152), .AW(9)) u_afifo_w (
        .wclk(clk), .wrst(rst), .din(w_data), .wr_en(w_valid), .full(w_full),
        .rclk(ui_clk), .rrst(ui_rst), .dout(w_dout), .dout_valid(w_dvalid), .rd_en(w_pop)
    );

    // ---- frame bookkeeping between clk and rclk
    cdc_bus_handshake #(.W(3)) u_cdc_fbdone (
        .src_clk(clk), .src_rst(rst), .src_data({done_toggle_w, done_buf_w}),
        .dst_clk(rclk), .dst_rst(rrst), .dst_data({done_toggle, done_buf}), .dst_valid()
    );
    cdc_bus_handshake #(.W(2)) u_cdc_fbrd (
        .src_clk(rclk), .src_rst(rrst), .src_data(rd_buf),
        .dst_clk(clk), .dst_rst(rst), .dst_data(rd_buf_w), .dst_valid()
    );

    // ---- second write stream (rclk)
    wire [151:0] w2_dout;
    wire         w2_dvalid, w2_pop;
    async_fifo #(.W(152), .AW(6)) u_afifo_rw (
        .wclk(rclk), .wrst(rrst), .din(rw_data), .wr_en(rw_valid), .full(rw_full),
        .rclk(ui_clk), .rrst(ui_rst), .dout(w2_dout), .dout_valid(w2_dvalid), .rd_en(w2_pop)
    );
    // ---- read requests and data
    wire [23:0]  q_dout;
    wire         q_dvalid, q_pop;
    wire [127:0] r_din;
    wire         r_wr;
    async_fifo #(.W(24), .AW(9)) u_afifo_q (
        .wclk(rclk), .wrst(rrst), .din(q_addr), .wr_en(q_valid), .full(),
        .rclk(ui_clk), .rrst(ui_rst), .dout(q_dout), .dout_valid(q_dvalid), .rd_en(q_pop)
    );
    async_fifo #(.W(128), .AW(9)) u_afifo_r (
        .wclk(ui_clk), .wrst(ui_rst), .din(r_din), .wr_en(r_wr), .full(),
        .rclk(rclk), .rrst(rrst), .dout(r_data), .dout_valid(r_valid), .rd_en(r_pop)
    );

    // ---- MIG side
    ddr_port u_port (
        .clk(ui_clk), .rst(ui_rst), .calib_done(calib_done),
        .w_dout(w_dout), .w_valid(w_dvalid), .w_pop(w_pop),
        .w2_dout(w2_dout), .w2_valid(w2_dvalid), .w2_pop(w2_pop),
        .q_dout(q_dout), .q_valid(q_dvalid), .q_pop(q_pop),
        .r_din(r_din), .r_wr(r_wr),
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
        .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
        .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid)
    );
endmodule
`default_nettype wire
