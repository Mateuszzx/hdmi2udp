// SPDX-License-Identifier: Apache-2.0
// Commons Clause v1.0 applies - commercial use requires written permission. Contact: hello@bard0.com
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// Derived from mjpegZero rtl/rgb_to_ycbcr.v (same arithmetic, constants and
// YUYV packing). MODIFIED for hdmi2udp: re-pipelined into 4 stages (separate
// multiply and sum stages) and renamed; output is bit-identical to the
// original (checked by sim/tb_rgb_to_yuyv.v).
// -----------------------------------------------------------------------------
// rgb_to_yuyv: RGB -> YUYV (4:2:2) AXI4-Stream converter for mjpegZero's
// native YUYV input. Same arithmetic, bit for bit, as mjpegZero's
// rgb_to_ycbcr.v (JFIF full-range BT.601, 2^16 fixed point, chroma of the
// even pixel = Cb, odd pixel = Cr, SOF pixel forced even) but pipelined for
// 125 MHz on a -1 Artix-7: the original does three 17x9 multiplies and their
// sum in one cycle (-0.87 ns at 125 MHz).
//   stage 1: register RGB    stage 2: 9 products    stage 3: sums
//   stage 4: shift, clamp, YUYV packing
// Flow control as in the original: every stage advances while the output
// is accepted or empty (s_tready = m_tready || !m_tvalid).
// -----------------------------------------------------------------------------
`default_nettype none
module rgb_to_yuyv (
    input  wire        clk,
    input  wire        rst,
    input  wire [23:0] s_tdata,      // {R, G, B}
    input  wire        s_tvalid,
    output wire        s_tready,
    input  wire        s_tlast,
    input  wire        s_tuser,
    output reg  [15:0] m_tdata = 16'd0,   // {Cb or Cr, Y}
    output reg         m_tvalid = 1'b0,
    input  wire        m_tready,
    output reg         m_tlast = 1'b0,
    output reg         m_tuser = 1'b0
);
    wire adv = m_tready || !m_tvalid;
    assign s_tready = adv;

    // stage 1
    reg [7:0] r1 = 0, g1 = 0, b1 = 0;
    reg       v1 = 0, l1 = 0, u1 = 0;
    // stage 2: products (unsigned magnitudes, signs applied in stage 3)
    reg [24:0] yr = 0, yg = 0, yb = 0, cbr = 0, cbg = 0, cbb = 0, crr = 0, crg = 0, crb = 0;
    reg        v2 = 0, l2 = 0, u2 = 0;
    // stage 3: sums
    reg signed [25:0] ys = 0, cbs = 0, crs = 0;
    reg        v3 = 0, l3 = 0, u3 = 0;
    reg        odd = 1'b0;
    // stage 4 combinational: shift, offset, clamp
    wire signed [9:0] yv  = ys[25:16];
    wire signed [9:0] cbv = cbs[25:16] + 10'sd128;
    wire signed [9:0] crv = crs[25:16] + 10'sd128;
    wire [7:0] y8  = (yv  < 0) ? 8'd0 : (yv  > 255) ? 8'd255 : yv[7:0];
    wire [7:0] cb8 = (cbv < 0) ? 8'd0 : (cbv > 255) ? 8'd255 : cbv[7:0];
    wire [7:0] cr8 = (crv < 0) ? 8'd0 : (crv > 255) ? 8'd255 : crv[7:0];

    always @(posedge clk) begin
        if (rst) begin
            v1 <= 0; v2 <= 0; v3 <= 0; m_tvalid <= 0; odd <= 0;
            l1 <= 0; u1 <= 0; l2 <= 0; u2 <= 0; l3 <= 0; u3 <= 0;
            m_tlast <= 0; m_tuser <= 0;
        end else if (adv) begin
            // 1
            v1 <= s_tvalid; l1 <= s_tlast; u1 <= s_tuser;
            r1 <= s_tdata[23:16]; g1 <= s_tdata[15:8]; b1 <= s_tdata[7:0];
            // 2
            v2 <= v1; l2 <= l1; u2 <= u1;
            yr  <= 17'd19595 * r1;  yg  <= 17'd38470 * g1;  yb  <= 17'd7471  * b1;
            cbr <= 17'd11056 * r1;  cbg <= 17'd21712 * g1;  cbb <= 17'd32768 * b1;
            crr <= 17'd32768 * r1;  crg <= 17'd27440 * g1;  crb <= 17'd5328  * b1;
            // 3 (same constant +32768 rounding term as the original)
            v3 <= v2; l3 <= l2; u3 <= u2;
            ys  <= $signed({1'b0, yr})  + $signed({1'b0, yg})  + $signed({1'b0, yb})  + 26'sd32768;
            cbs <= -$signed({1'b0, cbr}) - $signed({1'b0, cbg}) + $signed({1'b0, cbb}) + 26'sd32768;
            crs <= $signed({1'b0, crr}) - $signed({1'b0, crg}) - $signed({1'b0, crb}) + 26'sd32768;
            // 4
            m_tvalid <= v3; m_tlast <= l3; m_tuser <= u3;
            if (v3) begin
                if (u3 || !odd) begin m_tdata <= {cb8, y8}; odd <= 1'b1; end
                else            begin m_tdata <= {cr8, y8}; odd <= 1'b0; end
            end
        end
    end

endmodule
`default_nettype wire
