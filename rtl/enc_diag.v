// -----------------------------------------------------------------------------
// enc_diag: health counters for the live MJPEG path (clk125 domain), shown on
// the 7-segment diagnostics page (hdmi_monitor.v, DIP 6 + DIP 4, settings 3-7).
//
//   brk_enc  frames whose EOI never came, at the encoder output: a new SOI
//            (FF D8) arrived while the previous frame was still open.
//   brk_pkt  the same check on the bytes the streamer actually sends
//            (packet buffer output).
//            brk_enc > 0            -> the encoder itself emits broken frames
//            brk_enc = 0, brk_pkt>0 -> bytes are lost in the packet path
//   fps_enc  frames (EOI) per second at the encoder output
//   peak_kb  highest packet-buffer fill since reset, in KB (rounded up)
//   v_ovf / p_ovf: sticky overflow flags of video_to_axis / jpeg_packetizer
// All counters are cumulative since reset (fps_enc: last full second) and
// saturate at 0xFFFF / 0xFF.
// jpeg = 0 (H.264 stream; JPEG parameter 0 forces it): no marker checks
// (brk_* stay 0), fps_enc counts frame_tick pulses instead of EOI markers.
// -----------------------------------------------------------------------------
`default_nettype none
module enc_diag #(
    parameter integer CLK_HZ  = 125_000_000,
    parameter integer LEVEL_W = 16,          // packet-buffer level width (bytes)
    parameter [0:0]   JPEG    = 1'b1
) (
    input  wire               clk,
    input  wire               rst,
    input  wire               jpeg,          // the stream is MJPEG now (else H.264)
    // encoder output (no backpressure)
    input  wire [7:0]         enc_data,
    input  wire               enc_valid,
    // packet buffer output
    input  wire [7:0]         pkt_data,
    input  wire               pkt_pop,
    input  wire [LEVEL_W-1:0] pkt_level,
    // overflow flags (v_ovf may be from another clock: synchronised here)
    input  wire               v_ovf_async,
    input  wire               p_ovf,
    input  wire               frame_tick,    // JPEG = 0: one pulse per encoded frame
    output reg  [15:0]        brk_enc = 16'd0,
    output reg  [15:0]        brk_pkt = 16'd0,
    output reg  [7:0]         fps_enc = 8'd0,
    output reg  [7:0]         peak_kb = 8'd0,
    output wire               v_ovf
);
    (* ASYNC_REG = "TRUE" *) reg [1:0] v_sync = 2'b00;
    always @(posedge clk) v_sync <= {v_sync[0], v_ovf_async};
    assign v_ovf = v_sync[1];

    // ---- JPEG marker checkers ------------------------------------------------
    reg e_ff = 1'b0, e_open = 1'b0;
    reg k_ff = 1'b0, k_open = 1'b0;
    wire jp    = JPEG && jpeg;
    wire e_soi = jp && enc_valid && e_ff && enc_data == 8'hD8;
    wire e_eoi = jp ? (enc_valid && e_ff && enc_data == 8'hD9) : frame_tick;
    wire k_soi = jp && pkt_pop && k_ff && pkt_data == 8'hD8;
    wire k_eoi = jp && pkt_pop && k_ff && pkt_data == 8'hD9;

    // ---- per-second frame counter -------------------------------------------
    localparam integer SW = $clog2(CLK_HZ);
    reg [SW-1:0] sec = {SW{1'b0}};
    reg [7:0]    fcnt = 8'd0;

    // ---- peak level in KB (rounded up) ---------------------------------------
    wire [LEVEL_W:0] lvl_kb_w = ({1'b0, pkt_level} + 11'd1023) >> 10;
    wire [7:0]       lvl_kb   = (lvl_kb_w > 255) ? 8'd255 : lvl_kb_w[7:0];

    always @(posedge clk) begin
        if (rst) begin
            e_ff <= 1'b0; e_open <= 1'b0; k_ff <= 1'b0; k_open <= 1'b0;
            brk_enc <= 16'd0; brk_pkt <= 16'd0; fps_enc <= 8'd0; peak_kb <= 8'd0;
            sec <= {SW{1'b0}}; fcnt <= 8'd0;
        end else begin
            if (enc_valid) e_ff <= (enc_data == 8'hFF);
            if (pkt_pop)   k_ff <= (pkt_data == 8'hFF);

            if (e_soi) begin
                if (e_open && brk_enc != 16'hFFFF) brk_enc <= brk_enc + 1'b1;
                e_open <= 1'b1;
            end else if (e_eoi) e_open <= 1'b0;

            if (k_soi) begin
                if (k_open && brk_pkt != 16'hFFFF) brk_pkt <= brk_pkt + 1'b1;
                k_open <= 1'b1;
            end else if (k_eoi) k_open <= 1'b0;

            if (sec == CLK_HZ - 1) begin
                sec     <= {SW{1'b0}};
                fps_enc <= fcnt + (e_eoi ? 8'd1 : 8'd0);
                fcnt    <= 8'd0;
            end else begin
                sec <= sec + 1'b1;
                if (e_eoi && fcnt != 8'hFF) fcnt <= fcnt + 1'b1;
            end

            if (lvl_kb > peak_kb) peak_kb <= lvl_kb;
        end
    end
endmodule
`default_nettype wire
