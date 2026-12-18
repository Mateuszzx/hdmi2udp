// -----------------------------------------------------------------------------
// fb_writer: YUYV 4:2:2 video (rgb_to_yuyv output) -> planar 4:2:0 frames in
// DDR3, as 128-bit words with their word address (to ddr_port through an
// async FIFO).
//
// Frame buffer layout (byte addresses; one buffer = 2^BUF_LOG2 bytes):
//   Y  line y     buf*2^BUF_LOG2 + (y << LINE_LOG2)                 IMG_W bytes
//   Cb line cy    buf*2^BUF_LOG2 + CH_BASE + (cy << LINE_LOG2)        IMG_W/2 bytes
//   Cr line cy    ... + 2^(LINE_LOG2-1)                               IMG_W/2 bytes
//   CH_BASE = 2^(BUF_LOG2-1), cy = y/2. In a 16-byte word, pixel k is byte k
//   (bits 8k+7:8k). Word address = byte address / 16.
// Defaults (1280x720): 2 KB lines, 4 MB buffers at 0, 4 MB, 8 MB.
// Chroma = rounded average of the two lines of a pair (4:2:2 -> 4:2:0).
// Needs IMG_W a multiple of 32 and IMG_H even.
//
// Frames: a frame starts with tuser and goes into a buffer that is neither
// the last complete one (done_buf) nor the one the reader is on (rd_buf).
// After its last word, done_buf / done_toggle publish it. Frames cut short
// (a new tuser before the end) are never published.
// The input is never stalled: the DDR3 is far faster than the video. A word
// that finds the FIFO full is dropped and counted (dropped).
// -----------------------------------------------------------------------------
`default_nettype none
module fb_writer #(
    parameter integer IMG_W     = 1280,
    parameter integer IMG_H     = 720,
    parameter integer LINE_LOG2 = 11,
    parameter integer BUF_LOG2  = 22
) (
    input  wire         clk,
    input  wire         rst,
    // YUYV in (no backpressure)
    input  wire [15:0]  s_tdata,            // {Cb (even pixel) / Cr (odd pixel), Y}
    input  wire         s_tvalid,
    input  wire         s_tuser,
    input  wire         s_tlast,
    // words out
    output reg  [151:0] w_data = 152'd0,    // {word_addr[23:0], data[127:0]}
    output reg          w_valid = 1'b0,
    input  wire         w_full,
    // frame bookkeeping
    input  wire [1:0]   rd_buf,             // buffer the reader is on
    output reg  [1:0]   done_buf = 2'd3,    // last complete frame (3 = none yet)
    output reg          done_toggle = 1'b0, // toggles when a frame completes
    output reg  [15:0]  frames = 16'd0,     // frames written (wraps)
    output reg  [31:0]  dropped = 32'd0     // words lost to a full FIFO
);
    localparam integer XW = $clog2(IMG_W);
    localparam integer YW = $clog2(IMG_H);
    localparam integer LW = LINE_LOG2 - 4;                     // words per line, log2
    localparam [23:0]  CH_BASE_W = 24'd1 << (BUF_LOG2 - 5);    // chroma plane, words
    localparam [23:0]  CR_OFF_W  = 24'd1 << (LINE_LOG2 - 5);   // Cr after Cb, words

    // ---------------- stage A: position, buffer choice, chroma line read
    reg  [XW-1:0] x = 0;
    reg  [YW-1:0] y = 0;
    reg           in_frame = 1'b0;
    reg  [1:0]    wbuf = 2'd0;

    function [1:0] pick(input [1:0] a, input [1:0] b);     // not a, not b
        pick = (a != 2'd0 && b != 2'd0) ? 2'd0 :
               (a != 2'd1 && b != 2'd1) ? 2'd1 : 2'd2;
    endfunction

    wire          sof  = s_tvalid && s_tuser;
    wire          take = s_tvalid && (in_frame || sof);
    wire [1:0]    cbuf = sof ? pick(done_buf, rd_buf) : wbuf;
    wire [XW-1:0] cx   = sof ? {XW{1'b0}} : x;
    wire [YW-1:0] cy   = sof ? {YW{1'b0}} : y;
    wire          eol  = (cx == IMG_W - 1) || s_tlast;
    wire          eof  = eol && (cy == IMG_H - 1);

    reg  [7:0]    cmem [0:IMG_W-1];        // chroma of the even line, per pixel
    reg  [7:0]    c_even = 8'd0;

    reg           a_v = 1'b0, a_last = 1'b0;
    reg  [15:0]   a_d = 16'd0;
    reg  [XW-1:0] a_x = 0;
    reg  [YW-1:0] a_y = 0;
    reg  [1:0]    a_buf = 2'd0;

    always @(posedge clk) begin
        c_even <= cmem[cx];
        a_v    <= take && !rst;
        a_last <= take && eof;
        a_d    <= s_tdata;
        a_x    <= cx;
        a_y    <= cy;
        a_buf  <= cbuf;
        if (rst) begin
            x <= 0; y <= 0; in_frame <= 1'b0; wbuf <= 2'd0;
        end else if (take) begin
            wbuf     <= cbuf;
            in_frame <= !eof;
            x        <= eol ? {XW{1'b0}} : cx + 1'b1;
            y        <= eof ? {YW{1'b0}} : eol ? cy + 1'b1 : cy;
        end
    end

    // ---------------- stage B: packing and word output
    reg  [119:0] ysh = 120'd0, cbsh = 120'd0, crsh = 120'd0;
    reg  [151:0] cr_word = 152'd0;
    reg          cr_pend = 1'b0, fin = 1'b0;
    reg  [1:0]   fin_buf = 2'd0;

    wire [8:0]  csum  = {1'b0, c_even} + {1'b0, a_d[15:8]} + 9'd1;
    wire [7:0]  cavg  = csum[8:1];
    wire [23:0] bbase = {{(24-2-(BUF_LOG2-4)){1'b0}}, a_buf, {(BUF_LOG2-4){1'b0}}};
    wire [23:0] yaddr = bbase + ({{(24-YW){1'b0}}, a_y} << LW)
                              + ({{(24-XW){1'b0}}, a_x} >> 4);
    wire [23:0] caddr = bbase + CH_BASE_W + ({{(24-YW){1'b0}}, a_y >> 1} << LW)
                              + ({{(24-XW){1'b0}}, a_x} >> 5);

    always @(posedge clk) begin
        if (a_v && !a_y[0]) cmem[a_x] <= a_d[15:8];
        if (rst) begin
            w_valid <= 1'b0; cr_pend <= 1'b0; fin <= 1'b0;
            done_buf <= 2'd3; frames <= 16'd0; dropped <= 32'd0;
        end else begin
            w_valid <= 1'b0;
            if (w_valid && w_full) dropped <= dropped + 1'b1;

            // Cr word, one cycle late (its pixel also completes a Y word);
            // the next pixel (x % 32 == 0) completes nothing
            if (cr_pend) begin
                w_data  <= cr_word;
                w_valid <= 1'b1;
                cr_pend <= 1'b0;
                if (fin) begin
                    fin         <= 1'b0;
                    done_buf    <= fin_buf;
                    done_toggle <= ~done_toggle;
                    frames      <= frames + 1'b1;
                end
            end

            if (a_v) begin
                ysh <= {a_d[7:0], ysh[119:8]};
                if (a_x[3:0] == 4'd15) begin
                    w_data  <= {yaddr, a_d[7:0], ysh};
                    w_valid <= 1'b1;
                end
                if (a_y[0]) begin
                    if (!a_x[0]) begin                      // Cb
                        cbsh <= {cavg, cbsh[119:8]};
                        if (a_x[4:0] == 5'd30) begin
                            w_data  <= {caddr, cavg, cbsh};
                            w_valid <= 1'b1;
                        end
                    end else begin                          // Cr
                        crsh <= {cavg, crsh[119:8]};
                        if (a_x[4:0] == 5'd31) begin
                            cr_word <= {caddr + CR_OFF_W, cavg, crsh};
                            cr_pend <= 1'b1;
                        end
                    end
                end
                if (a_last) begin
                    fin     <= 1'b1;
                    fin_buf <= a_buf;
                end
            end
        end
    end
endmodule
`default_nettype wire
