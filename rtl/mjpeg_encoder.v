// -----------------------------------------------------------------------------
// mjpeg_encoder: mjpegZero (ip/mjpegZero, Apache-2.0 + Commons Clause:
// non-commercial use only without the author's permission) in fixed-quality
// "lite" mode with its native YUYV input, fed by rgb_to_yuyv (a pipelined,
// bit-identical copy of mjpegZero's own RGB converter, which does not meet
// 125 MHz on a -1 Artix-7), plus a one-shot AXI4-Lite write that sets
// CTRL.enable after reset (the core resets disabled).
//
// Throughput: 1 8x8 block per 64 clocks. 720p 4:2:2 = 320 blocks per 8-line
// MCU row = 20480 clocks; at 125 MHz that is 164 us against 178 us of video
// per 8 lines at 720p60, so the encoder keeps up (double-buffered rows).
// Output: one complete JFIF file (SOI..EOI) per frame, tlast on EOI, no
// backpressure.
// -----------------------------------------------------------------------------
`default_nettype none
module mjpeg_encoder #(
    parameter integer IMG_W   = 1280,
    parameter integer IMG_H   = 720,
    parameter integer QUALITY = 90,
    parameter [0:0]   YUYV_IN = 1'b0      // 1: s_tdata[15:0] is already YUYV {C, Y}
) (
    input  wire        clk,
    input  wire        rst,
    input  wire [23:0] s_tdata,      // {R, G, B}, or {8'd0, C, Y} with YUYV_IN
    input  wire        s_tvalid,
    output wire        s_tready,
    input  wire        s_tlast,
    input  wire        s_tuser,
    output wire [7:0]  m_tdata,
    output wire        m_tvalid,
    output wire        m_tlast,
    output reg         enabled = 1'b0
);
    // ---- one AXI4-Lite write: CTRL (0x00) = 1 (enable)
    reg  awvalid = 1'b0, wvalid = 1'b0, bready = 1'b0, started = 1'b0;
    wire awready, wready, bvalid;
    always @(posedge clk) begin
        if (rst) begin
            awvalid <= 1'b0; wvalid <= 1'b0; bready <= 1'b0;
            started <= 1'b0; enabled <= 1'b0;
        end else begin
            if (!started) begin
                started <= 1'b1;
                awvalid <= 1'b1;
                wvalid  <= 1'b1;
                bready  <= 1'b1;
            end
            if (awvalid && awready) awvalid <= 1'b0;
            if (wvalid  && wready)  wvalid  <= 1'b0;
            if (bready  && bvalid) begin
                bready  <= 1'b0;
                enabled <= 1'b1;
            end
        end
    end

    wire [15:0] y_tdata;
    wire        y_tvalid, y_tready, y_tlast, y_tuser;
    generate if (YUYV_IN) begin : g_yuyv
        assign y_tdata  = s_tdata[15:0];
        assign y_tvalid = s_tvalid;
        assign s_tready = y_tready;
        assign y_tlast  = s_tlast;
        assign y_tuser  = s_tuser;
    end else begin : g_csc
        rgb_to_yuyv u_csc (
            .clk(clk), .rst(rst),
            .s_tdata(s_tdata), .s_tvalid(s_tvalid), .s_tready(s_tready),
            .s_tlast(s_tlast), .s_tuser(s_tuser),
            .m_tdata(y_tdata), .m_tvalid(y_tvalid), .m_tready(y_tready),
            .m_tlast(y_tlast), .m_tuser(y_tuser)
        );
    end endgenerate

    mjpegzero_enc_top #(
        .LITE_MODE   (1),
        .LITE_QUALITY(QUALITY),
        .IMG_WIDTH   (IMG_W),
        .IMG_HEIGHT  (IMG_H),
        .RGB_INPUT   (0)
    ) u_core (
        .clk(clk), .rst_n(!rst),
        .s_axis_vid_tdata(y_tdata), .s_axis_vid_tvalid(y_tvalid),
        .s_axis_vid_tready(y_tready), .s_axis_vid_tlast(y_tlast),
        .s_axis_vid_tuser(y_tuser),
        .m_axis_jpg_tvalid(m_tvalid), .m_axis_jpg_tdata(m_tdata),
        .m_axis_jpg_tlast(m_tlast),
        .s_axi_awaddr(5'd0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(32'd1), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid),
        .s_axi_wready(wready), .s_axi_bresp(), .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_araddr(5'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b0)
    );
endmodule
`default_nettype wire
