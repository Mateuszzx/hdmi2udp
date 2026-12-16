// -----------------------------------------------------------------------------
// video_to_axis: DE-framed video (pixel clock) -> AXI4-Stream video for the
// JPEG encoder (axis clock), through an async FIFO.
//
// A frame starts at the first DE after a DE-free gap of >= GAP_CYC pixel
// clocks (vertical blanking; independent of sync polarity). Frames are only
// admitted while `enable` is high at that moment. Exactly IMG_W x IMG_H
// pixels are forwarded per frame: tuser on the first pixel, tlast on pixel
// IMG_W-1 of every line (extra pixels/lines are ignored).
// The encoder must on average be faster than the video (it is: see
// mjpeg_encoder.v); `overflow` (sticky, pixel domain) says it was not.
// -----------------------------------------------------------------------------
`default_nettype none
module video_to_axis #(
    parameter integer IMG_W   = 1280,
    parameter integer IMG_H   = 720,
    parameter integer GAP_CYC = 4000,        // > H blanking, < V blanking
    parameter integer FIFO_AW = 9
) (
    // pixel domain
    input  wire        pix_clk,
    input  wire        pix_rst,
    input  wire        enable,               // asynchronous
    input  wire        de,
    input  wire [23:0] rgb,                  // {R, G, B}
    output reg         overflow = 1'b0,
    // AXI4-Stream (axis_clk)
    input  wire        axis_clk,
    input  wire        axis_rst,
    output wire [23:0] m_tdata,              // {R, G, B}
    output wire        m_tvalid,
    input  wire        m_tready,
    output wire        m_tlast,
    output wire        m_tuser
);
    wire en_s;
    sync_bit u_sync_en (.clk(pix_clk), .d(enable), .q(en_s));

    localparam integer GW = $clog2(GAP_CYC + 1);
    reg [GW-1:0] gap = {GW{1'b0}};
    reg [11:0]   x = 12'd0, y = 12'd0;
    reg          in_frame = 1'b0, de_q = 1'b0;

    wire frame_start = de && !de_q && (gap == GAP_CYC);
    wire take        = de && (in_frame || (frame_start && en_s)) &&
                       x < IMG_W && (frame_start || y < IMG_H);
    wire sof         = frame_start;            // first pixel of the frame
    wire eol         = (x == IMG_W - 1);
    wire full;

    always @(posedge pix_clk) begin
        de_q <= de;
        if (pix_rst) begin
            gap <= 0; x <= 0; y <= 0; in_frame <= 1'b0; overflow <= 1'b0;
        end else begin
            if (de)                      gap <= 0;
            else if (gap != GAP_CYC)     gap <= gap + 1'b1;

            if (frame_start) begin
                in_frame <= en_s;
                y        <= 0;
            end
            if (take) begin
                x <= x + 1'b1;
                if (full) overflow <= 1'b1;
            end
            if (!de && de_q) begin                   // end of a DE line
                x <= 0;
                if (in_frame) begin
                    if (y == IMG_H - 1) in_frame <= 1'b0;
                    y <= y + 1'b1;
                end
            end
        end
    end

    wire [25:0] q;
    wire        q_valid;
    async_fifo #(.W(26), .AW(FIFO_AW)) u_fifo (
        .wclk(pix_clk), .wrst(pix_rst), .din({sof, eol, rgb}), .wr_en(take), .full(full),
        .rclk(axis_clk), .rrst(axis_rst), .dout(q), .dout_valid(q_valid), .rd_en(m_tready)
    );
    assign m_tdata  = q[23:0];
    assign m_tlast  = q[24];
    assign m_tuser  = q[25];
    assign m_tvalid = q_valid;
endmodule
`default_nettype wire
