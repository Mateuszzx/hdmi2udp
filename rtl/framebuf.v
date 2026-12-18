// -----------------------------------------------------------------------------
// framebuf: triple-buffered 4:2:0 frame store in DDR3.
//   YUYV in (clk, no backpressure) -> fb_writer -> async FIFO -> ddr_port (ui_clk)
//   ddr_port -> async FIFO -> fb_reader -> YUYV out (clk, with backpressure)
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
    // YUYV out
    output wire [15:0]  m_tdata,
    output wire         m_tvalid,
    input  wire         m_tready,
    output wire         m_tlast,
    output wire         m_tuser,
    // status (clk)
    output wire [15:0]  frames_w,
    output wire [15:0]  frames_r,
    output wire [31:0]  dropped,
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
    wire [1:0]   rd_buf, done_buf;
    wire         done_toggle;

    // ---- writer
    wire [151:0] w_data, w_dout;
    wire         w_valid, w_full, w_dvalid, w_pop;
    fb_writer #(.IMG_W(IMG_W), .IMG_H(IMG_H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2)) u_wr (
        .clk(clk), .rst(rst),
        .s_tdata(s_tdata), .s_tvalid(s_tvalid), .s_tuser(s_tuser), .s_tlast(s_tlast),
        .w_data(w_data), .w_valid(w_valid), .w_full(w_full),
        .rd_buf(rd_buf), .done_buf(done_buf), .done_toggle(done_toggle),
        .frames(frames_w), .dropped(dropped)
    );
    async_fifo #(.W(152), .AW(9)) u_afifo_w (
        .wclk(clk), .wrst(rst), .din(w_data), .wr_en(w_valid), .full(w_full),
        .rclk(ui_clk), .rrst(ui_rst), .dout(w_dout), .dout_valid(w_dvalid), .rd_en(w_pop)
    );

    // ---- reader
    wire [23:0]  q_addr, q_dout;
    wire         q_valid, q_dvalid, q_pop;
    wire [127:0] r_din, r_dout;
    wire         r_wr, r_dvalid, r_pop;
    fb_reader #(.IMG_W(IMG_W), .IMG_H(IMG_H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2),
                .MAX_OUT(448)) u_rd (
        .clk(clk), .rst(rst),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid),
        .r_data(r_dout), .r_valid(r_dvalid), .r_pop(r_pop),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tready(m_tready),
        .m_tlast(m_tlast), .m_tuser(m_tuser), .frames(frames_r)
    );
    async_fifo #(.W(24), .AW(9)) u_afifo_q (
        .wclk(clk), .wrst(rst), .din(q_addr), .wr_en(q_valid), .full(),
        .rclk(ui_clk), .rrst(ui_rst), .dout(q_dout), .dout_valid(q_dvalid), .rd_en(q_pop)
    );
    async_fifo #(.W(128), .AW(9)) u_afifo_r (
        .wclk(ui_clk), .wrst(ui_rst), .din(r_din), .wr_en(r_wr), .full(),
        .rclk(clk), .rrst(rst), .dout(r_dout), .dout_valid(r_dvalid), .rd_en(r_pop)
    );

    // ---- MIG side
    ddr_port u_port (
        .clk(ui_clk), .rst(ui_rst), .calib_done(calib_done),
        .w_dout(w_dout), .w_valid(w_dvalid), .w_pop(w_pop),
        .q_dout(q_dout), .q_valid(q_dvalid), .q_pop(q_pop),
        .r_din(r_din), .r_wr(r_wr),
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
        .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
        .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid)
    );
endmodule
`default_nettype wire
