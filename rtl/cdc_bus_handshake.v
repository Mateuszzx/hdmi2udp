// -----------------------------------------------------------------------------
// cdc_bus_handshake: moves a multi-bit snapshot from src_clk to dst_clk using a
// 4-phase-free (toggle) req/ack handshake. Safe for any clock ratio, any
// update rate: the source samples `src_data` only when the previous transfer
// has been acknowledged, and holds it stable until the next ack.
//
// Latency ~ 2-3 dst cycles + 2-3 src cycles per transfer; transfers run back to
// back continuously, so dst_data tracks src_data with a short delay.
//
// Timing: `hold` -> `dst_data` is a CDC path that is stable for >= 2 dst cycles
// when captured. Cover it with set_clock_groups -asynchronous (or
// set_max_delay -datapath_only) between the two clocks.
// -----------------------------------------------------------------------------
`default_nettype none
module cdc_bus_handshake #(
    parameter integer W = 8
) (
    input  wire         src_clk,
    input  wire         src_rst,
    input  wire [W-1:0] src_data,

    input  wire         dst_clk,
    input  wire         dst_rst,
    output reg  [W-1:0] dst_data  = {W{1'b0}},
    output reg          dst_valid = 1'b0      // 1-cycle pulse on each update
);
    // ---------------- source side ----------------
    reg         req  = 1'b0;
    reg [W-1:0] hold = {W{1'b0}};
    reg         ack  = 1'b0;
    wire        ack_s;

    sync_bit #(.STAGES(2)) u_ack_sync (.clk(src_clk), .d(ack), .q(ack_s));

    always @(posedge src_clk) begin
        if (src_rst) begin
            req <= 1'b0;
        end else if (req == ack_s) begin   // idle: previous transfer acked
            hold <= src_data;
            req  <= ~req;
        end
    end

    // ---------------- destination side ----------------
    wire req_s;
    sync_bit #(.STAGES(2)) u_req_sync (.clk(dst_clk), .d(req), .q(req_s));

    always @(posedge dst_clk) begin
        dst_valid <= 1'b0;
        if (dst_rst) begin
            ack <= 1'b0;
        end else if (req_s != ack) begin
            dst_data  <= hold;
            ack       <= req_s;
            dst_valid <= 1'b1;
        end
    end
endmodule
`default_nettype wire
