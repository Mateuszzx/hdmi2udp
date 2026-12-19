// -----------------------------------------------------------------------------
// h264_out: one hardh264 encoder's byte output (tobytes: CLK2 domain, no backpressure)
// -> entries {end, byte} for an async FIFO towards h264_merge.
//
// At the start of each slice (NEWSLICE rising) PREFIX_LEN bytes of PREFIX go
// out first: the Annex-B start code, and for the top slice also SPS + PPS
// (each with its start code), so every frame can be decoded on its own.
// PREFIX lists the bytes in stream order, first byte most significant
// (32'h00000001 = 00 00 00 01). The encoder's first byte comes hundreds of
// CLK cycles after NEWSLICE, long after the prefix.
// After the slice's last byte (tobytes_DONE) one entry with end = 1 marks the
// end of the slice (its byte is 0 and not part of the stream).
// An entry that finds the FIFO full is dropped and flagged (sticky).
// -----------------------------------------------------------------------------
`default_nettype none
module h264_out #(
    parameter integer PREFIX_LEN = 4,                    // 1..32 bytes
    parameter [255:0] PREFIX     = 256'h00000001
) (
    input  wire       clk,              // encoder CLK2 (tobytes' clock)
    input  wire       rst,
    input  wire       newslice,         // encoder NEWSLICE (held >= 2 CLK cycles)
    input  wire [7:0] enc_byte,
    input  wire       enc_strobe,
    input  wire       enc_done,         // tobytes_DONE (one cycle)
    output reg  [8:0] f_din = 9'd0,     // {end, byte}
    output reg        f_wr = 1'b0,
    input  wire       f_full,
    output reg        overflow = 1'b0
);
    reg        ns_d = 1'b0, pre = 1'b0, end_pend = 1'b0;
    reg  [5:0] pi = 6'd0;
    wire [7:0] pbyte = PREFIX[8*(PREFIX_LEN-1-pi) +: 8];

    always @(posedge clk) begin
        ns_d <= newslice;
        f_wr <= 1'b0;
        if (rst) begin
            pre <= 1'b0; pi <= 6'd0; end_pend <= 1'b0; overflow <= 1'b0;
        end else begin
            if (f_wr && f_full) overflow <= 1'b1;
            if (newslice && !ns_d) begin
                pre <= 1'b1;
                pi  <= 6'd0;
            end
            if (enc_strobe) begin
                f_din <= {1'b0, enc_byte};
                f_wr  <= 1'b1;
                if (enc_done) end_pend <= 1'b1;
            end else if (enc_done || end_pend) begin
                f_din    <= 9'h100;
                f_wr     <= 1'b1;
                end_pend <= 1'b0;
            end else if (pre) begin
                f_din <= {1'b0, pbyte};
                f_wr  <= 1'b1;
                pi    <= pi + 1'b1;
                if (pi == PREFIX_LEN - 1) pre <= 1'b0;
            end
        end
    end
endmodule
`default_nettype wire
