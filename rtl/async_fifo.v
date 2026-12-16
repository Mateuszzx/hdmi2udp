// -----------------------------------------------------------------------------
// async_fifo: dual-clock FIFO, Gray-coded pointers, first-word-fall-through
// read side (dout/dout_valid present the head; rd_en pops it).
// The memory is written in wclk and read with a registered read in rclk, so
// it maps to block RAM (or LUTRAM when small).
// -----------------------------------------------------------------------------
`default_nettype none
module async_fifo #(
    parameter integer W  = 8,
    parameter integer AW = 9                 // depth = 2**AW
) (
    input  wire         wclk,
    input  wire         wrst,
    input  wire [W-1:0] din,
    input  wire         wr_en,
    output wire         full,

    input  wire         rclk,
    input  wire         rrst,
    output reg  [W-1:0] dout = {W{1'b0}},
    output reg          dout_valid = 1'b0,
    input  wire         rd_en
);
    reg [W-1:0] mem [0:(1<<AW)-1];

    function [AW:0] bin2gray(input [AW:0] b);
        bin2gray = b ^ (b >> 1);
    endfunction

    reg [AW:0] wbin = 0, wgray = 0;          // write pointer (wclk)
    reg [AW:0] rbin = 0, rgray = 0;          // read pointer (rclk)

    // ---------------- write side
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rgray_w1 = 0, rgray_w2 = 0;
    wire [AW:0] wbin_n = wbin + 1'b1;
    assign full = (wgray == {~rgray_w2[AW:AW-1], rgray_w2[AW-2:0]});

    always @(posedge wclk) begin
        rgray_w1 <= rgray;
        rgray_w2 <= rgray_w1;
        if (wrst) begin
            wbin  <= 0;
            wgray <= 0;
        end else if (wr_en && !full) begin
            wbin  <= wbin_n;
            wgray <= bin2gray(wbin_n);
        end
    end
    always @(posedge wclk)
        if (wr_en && !full) mem[wbin[AW-1:0]] <= din;

    // ---------------- read side (FWFT)
    (* ASYNC_REG = "TRUE" *) reg [AW:0] wgray_r1 = 0, wgray_r2 = 0;
    wire [AW:0] rbin_n  = rbin + 1'b1;
    wire        empty   = (rgray == wgray_r2);
    wire        consume = rd_en && dout_valid;
    wire        fetch   = !rrst && !empty && (!dout_valid || consume);

    always @(posedge rclk) begin
        wgray_r1 <= wgray;
        wgray_r2 <= wgray_r1;
        if (rrst) begin
            rbin       <= 0;
            rgray      <= 0;
            dout_valid <= 1'b0;
        end else if (fetch) begin
            rbin       <= rbin_n;
            rgray      <= bin2gray(rbin_n);
            dout_valid <= 1'b1;
        end else if (consume) begin
            dout_valid <= 1'b0;
        end
    end
    always @(posedge rclk)
        if (fetch) dout <= mem[rbin[AW-1:0]];
endmodule
`default_nettype wire
