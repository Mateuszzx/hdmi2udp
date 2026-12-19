// -----------------------------------------------------------------------------
// fb_reader (testbench component, used by tb_framebuf; not in the FPGA build -
// there h264_feed reads the frame buffer): reads complete frames (layout: see fb_writer.v) back from DDR3
// and outputs them as a raster YUYV 4:2:2 stream ({C, Y}, Cb on even pixels,
// Cr on odd), tuser on the first pixel, tlast at each line end. 4:2:0 chroma
// is repeated on both lines of a pair.
//
// Each new frame published by fb_writer (done_toggle) is read once; while it
// is read, rd_buf keeps the writer away from it. Frames that complete while
// the reader is busy are skipped, except the newest.
//
// Per 32 pixels the reader requests 4 words: Y (px 0-15), Y (px 16-31),
// Cb (16 values), Cr (16 values). Read requests go to ddr_port through an
// async FIFO, the data comes back in order through another one. At most
// MAX_OUT words are outstanding (requested, not yet consumed), so neither
// FIFO can overflow if both are deeper than MAX_OUT plus a few words.
// -----------------------------------------------------------------------------
`default_nettype none
module fb_reader #(
    parameter integer IMG_W     = 1280,
    parameter integer IMG_H     = 720,
    parameter integer LINE_LOG2 = 11,
    parameter integer BUF_LOG2  = 22,
    parameter integer MAX_OUT   = 448
) (
    input  wire         clk,
    input  wire         rst,
    // from fb_writer (same clock)
    input  wire [1:0]   done_buf,
    input  wire         done_toggle,
    output reg  [1:0]   rd_buf = 2'd3,
    // read requests (word address) -> async FIFO
    output reg  [23:0]  q_addr = 24'd0,
    output reg          q_valid = 1'b0,
    // read data <- async FIFO (first word fall-through)
    input  wire [127:0] r_data,
    input  wire         r_valid,
    output wire         r_pop,
    // YUYV out
    output wire [15:0]  m_tdata,
    output wire         m_tvalid,
    input  wire         m_tready,
    output wire         m_tlast,
    output wire         m_tuser,
    output reg  [15:0]  frames = 16'd0      // frames read (wraps)
);
    localparam integer G  = IMG_W / 32;                        // groups per line
    localparam integer GW = $clog2(G + 1);
    localparam integer YW = $clog2(IMG_H);
    localparam integer LW = LINE_LOG2 - 4;
    localparam [23:0]  CH_BASE_W = 24'd1 << (BUF_LOG2 - 5);
    localparam [23:0]  CR_OFF_W  = 24'd1 << (LINE_LOG2 - 5);
    localparam integer OW = $clog2(MAX_OUT + 2);

    // ---------------- frame start
    reg  seen = 1'b0, req_busy = 1'b0, out_busy = 1'b0;
    wire start = !req_busy && !out_busy && (done_toggle != seen) && done_buf != 2'd3;

    // ---------------- request generator
    reg  [YW-1:0] ry = 0;
    reg  [GW-1:0] rg = 0;
    reg  [1:0]    rk = 2'd0;
    reg  [OW-1:0] outst = 0;                 // requested - consumed
    wire          req = req_busy && (outst < MAX_OUT);

    wire [23:0] bbase = {{(24-2-(BUF_LOG2-4)){1'b0}}, rd_buf, {(BUF_LOG2-4){1'b0}}};
    wire [23:0] ya = bbase + ({{(24-YW){1'b0}}, ry} << LW)
                           + {{(24-GW-1){1'b0}}, rg, rk[0]};
    wire [23:0] ca = bbase + CH_BASE_W + ({{(24-YW){1'b0}}, ry >> 1} << LW)
                           + {{(24-GW){1'b0}}, rg} + (rk[0] ? CR_OFF_W : 24'd0);

    always @(posedge clk) begin
        q_valid <= 1'b0;
        if (rst) begin
            seen <= 1'b0; req_busy <= 1'b0; rd_buf <= 2'd3;
            ry <= 0; rg <= 0; rk <= 2'd0;
        end else if (start) begin
            seen     <= done_toggle;
            rd_buf   <= done_buf;
            req_busy <= 1'b1;
            ry <= 0; rg <= 0; rk <= 2'd0;
        end else if (req) begin
            q_addr  <= rk[1] ? ca : ya;
            q_valid <= 1'b1;
            rk      <= rk + 1'b1;
            if (rk == 2'd3) begin
                if (rg == G - 1) begin
                    rg <= 0;
                    if (ry == IMG_H - 1) req_busy <= 1'b0;
                    else                 ry <= ry + 1'b1;
                end else
                    rg <= rg + 1'b1;
            end
        end
    end

    // ---------------- 4-word staging, then 32 pixels out
    reg  [127:0] s0 = 0, s1 = 0, s2 = 0, s3 = 0;    // Y0, Y1, Cb, Cr
    reg  [2:0]   sn = 3'd0;
    reg  [127:0] c0 = 0, c1 = 0, c2 = 0, c3 = 0;
    reg          cv = 1'b0;
    reg  [4:0]   px = 5'd0;
    reg  [GW-1:0] og = 0;
    reg  [YW-1:0] oy = 0;

    wire fire     = cv && m_tready;
    wire cur_done = fire && px == 5'd31;
    wire load     = sn == 3'd4 && (!cv || cur_done);
    wire [2:0] slot = load ? 3'd0 : sn;
    assign r_pop  = r_valid && (sn != 3'd4 || load);

    always @(posedge clk) begin
        if (rst) begin
            outst <= 0;
        end else begin
            outst <= outst + (req ? 1'b1 : 1'b0) - (r_pop ? 1'b1 : 1'b0);
        end
        if (rst) begin
            sn <= 3'd0; cv <= 1'b0; px <= 5'd0; og <= 0; oy <= 0;
            out_busy <= 1'b0; frames <= 16'd0;
        end else begin
            if (start) out_busy <= 1'b1;
            if (r_pop) begin
                case (slot)
                    3'd0: s0 <= r_data;
                    3'd1: s1 <= r_data;
                    3'd2: s2 <= r_data;
                    default: s3 <= r_data;
                endcase
                sn <= slot + 1'b1;
            end else if (load)
                sn <= 3'd0;
            if (load) begin
                c0 <= s0; c1 <= s1; c2 <= s2; c3 <= s3;
                cv <= 1'b1;
            end else if (cur_done)
                cv <= 1'b0;
            if (fire) px <= px + 1'b1;
            if (cur_done) begin
                if (og == G - 1) begin
                    og <= 0;
                    if (oy == IMG_H - 1) begin
                        oy       <= 0;
                        out_busy <= 1'b0;
                        frames   <= frames + 1'b1;
                    end else
                        oy <= oy + 1'b1;
                end else
                    og <= og + 1'b1;
            end
        end
    end

    wire [127:0] yw = px[4] ? c1 : c0;
    wire [127:0] cw = px[0] ? c3 : c2;
    wire [7:0]   yb = yw[{px[3:0], 3'b000} +: 8];
    wire [7:0]   cb = cw[{px[4:1], 3'b000} +: 8];
    assign m_tdata  = {cb, yb};
    assign m_tvalid = cv;
    assign m_tuser  = cv && px == 5'd0 && og == 0 && oy == 0;
    assign m_tlast  = cv && px == 5'd31 && og == G - 1;
endmodule
`default_nettype wire
