// -----------------------------------------------------------------------------
// jpeg_chain_top: cocotb wrapper for the live encoder path, as in hdmi2udp_top:
//   DE-framed video (pix_clk) -> video_to_axis -> mjpeg_encoder (clk, 125 MHz)
//   (rgb_to_yuyv + mjpegZero) -> JPEG bytes
// -----------------------------------------------------------------------------
`default_nettype none
module jpeg_chain_top #(
    parameter integer IMG_W   = 128,
    parameter integer IMG_H   = 16,
    parameter integer GAP_CYC = 200,
    parameter integer QUALITY = 90
) (
    input  wire        pix_clk,
    input  wire        pix_rst,
    input  wire        enable,
    input  wire        de,
    input  wire [23:0] rgb,          // {R, G, B}
    input  wire        clk,
    input  wire        rst,
    output wire [7:0]  j_tdata,
    output wire        j_tvalid,
    output wire        j_tlast,
    output wire        v_ovf,
    output wire        enabled
);
    wire [23:0] v_tdata;
    wire        v_tvalid, v_tready, v_tlast, v_tuser;
    video_to_axis #(.IMG_W(IMG_W), .IMG_H(IMG_H), .GAP_CYC(GAP_CYC)) u_v2a (
        .pix_clk(pix_clk), .pix_rst(pix_rst), .enable(enable),
        .de(de), .rgb(rgb), .overflow(v_ovf),
        .axis_clk(clk), .axis_rst(rst),
        .m_tdata(v_tdata), .m_tvalid(v_tvalid), .m_tready(v_tready),
        .m_tlast(v_tlast), .m_tuser(v_tuser)
    );
    mjpeg_encoder #(.IMG_W(IMG_W), .IMG_H(IMG_H), .QUALITY(QUALITY)) u_enc (
        .clk(clk), .rst(rst),
        .s_tdata(v_tdata), .s_tvalid(v_tvalid), .s_tready(v_tready),
        .s_tlast(v_tlast), .s_tuser(v_tuser),
        .m_tdata(j_tdata), .m_tvalid(j_tvalid), .m_tlast(j_tlast),
        .enabled(enabled)
    );
endmodule
`default_nettype wire
