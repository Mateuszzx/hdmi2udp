// -----------------------------------------------------------------------------
// sync_fifo: single-clock FIFO, first-word-fall-through read side
// (dout/dout_valid present the head; rd_en pops it), registered memory read
// so it maps to block RAM. One write and one pop per clock, back to back.
// -----------------------------------------------------------------------------
`default_nettype none
module sync_fifo #(
    parameter integer W  = 8,
    parameter integer AW = 9                 // depth = 2**AW
) (
    input  wire         clk,
    input  wire         rst,
    input  wire [W-1:0] din,
    input  wire         wr_en,
    output wire         full,
    output reg  [W-1:0] dout = {W{1'b0}},
    output reg          dout_valid = 1'b0,
    input  wire         rd_en
);
    reg [W-1:0] mem [0:(1<<AW)-1];
    reg [AW:0]  wp = 0, rp = 0;                 // extra bit tells full from empty

    assign full = (wp[AW-1:0] == rp[AW-1:0]) && (wp[AW] != rp[AW]);
    wire empty   = (wp == rp);
    wire consume = rd_en && dout_valid;
    wire fetch   = !rst && !empty && (!dout_valid || consume);

    always @(posedge clk) begin
        if (rst) begin
            wp <= 0; rp <= 0; dout_valid <= 1'b0;
        end else begin
            if (wr_en && !full) wp <= wp + 1'b1;
            if (fetch) begin
                rp         <= rp + 1'b1;
                dout_valid <= 1'b1;
            end else if (consume)
                dout_valid <= 1'b0;
        end
    end
    always @(posedge clk) begin
        if (wr_en && !full) mem[wp[AW-1:0]] <= din;
        if (fetch)          dout <= mem[rp[AW-1:0]];
    end
endmodule
`default_nettype wire
