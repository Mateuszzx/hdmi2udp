// -----------------------------------------------------------------------------
// jpeg_packetizer: JPEG byte stream (AXI4-Stream, no backpressure) -> byte
// FIFO + packet descriptor FIFO for udp_mjpeg_streamer's live source.
//
// A packet is committed after MAX_PAYLOAD bytes or at the end of a JPEG frame
// (tlast), so a descriptor only becomes visible once all its bytes are in
// the byte FIFO and the streamer can send it without stalling.
// Descriptor = {last_of_frame, length[10:0]}.
// If the byte FIFO fills (Ethernet slower than the encoder for too long),
// bytes are dropped (the frame gets corrupted, the receiver resyncs on the
// next JPEG start marker) and `overflow` is set (sticky).
// -----------------------------------------------------------------------------
`default_nettype none
module jpeg_packetizer #(
    parameter integer MAX_PAYLOAD = 1400,
    parameter integer BYTE_AW     = 15       // byte FIFO 32 KB
) (
    input  wire        clk,
    input  wire        rst,
    input  wire [7:0]  s_tdata,
    input  wire        s_tvalid,
    input  wire        s_tlast,
    // descriptors
    output wire        pk_valid,
    output wire [10:0] pk_len,
    output wire        pk_last,
    input  wire        pk_pop,
    // payload bytes (FWFT)
    output wire [7:0]  pb_data,
    input  wire        pb_pop,
    output reg         overflow = 1'b0,
    output reg  [BYTE_AW:0] level = {(BYTE_AW+1){1'b0}}   // bytes buffered (diagnostics)
);
    wire       bfull, dfull;
    wire       wr  = s_tvalid && !bfull;
    reg [10:0] cnt = 11'd0;                   // bytes in the open packet
    wire [10:0] cnt_n  = cnt + (wr ? 11'd1 : 11'd0);
    wire        commit = s_tvalid && (s_tlast || cnt_n == MAX_PAYLOAD) && cnt_n != 0;

    always @(posedge clk) begin
        if (rst) begin
            cnt <= 0; overflow <= 1'b0; level <= {(BYTE_AW+1){1'b0}};
        end else begin
            level <= level + (wr ? 1'b1 : 1'b0) - (pb_pop ? 1'b1 : 1'b0);
            cnt <= commit ? 11'd0 : cnt_n;
            if ((s_tvalid && bfull) || (commit && dfull)) overflow <= 1'b1;
        end
    end

    wire       pb_valid;
    sync_fifo #(.W(8), .AW(BYTE_AW)) u_bytes (
        .clk(clk), .rst(rst), .din(s_tdata), .wr_en(wr), .full(bfull),
        .dout(pb_data), .dout_valid(pb_valid), .rd_en(pb_pop)
    );

    wire [11:0] d;
    sync_fifo #(.W(12), .AW(6)) u_desc (
        .clk(clk), .rst(rst), .din({s_tlast, cnt_n}), .wr_en(commit), .full(dfull),
        .dout(d), .dout_valid(pk_valid), .rd_en(pk_pop)
    );
    assign pk_len  = d[10:0];
    assign pk_last = d[11];
endmodule
`default_nettype wire
