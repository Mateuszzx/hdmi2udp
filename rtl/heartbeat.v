// -----------------------------------------------------------------------------
// heartbeat: square wave toggling every HALF_PERIOD clock cycles.
// e.g. clk = 74.25 MHz, HALF_PERIOD = 37_125_000 -> exactly 1 Hz blink.
// -----------------------------------------------------------------------------
`default_nettype none
module heartbeat #(
    parameter integer HALF_PERIOD = 50_000_000
) (
    input  wire clk,
    input  wire rst,
    output reg  out = 1'b0
);
    localparam integer W = (HALF_PERIOD > 1) ? $clog2(HALF_PERIOD) : 1;
    reg [W-1:0] cnt = {W{1'b0}};

    always @(posedge clk) begin
        if (rst) begin
            cnt <= {W{1'b0}};
            out <= 1'b0;
        end else if (cnt == HALF_PERIOD - 1) begin
            cnt <= {W{1'b0}};
            out <= ~out;
        end else begin
            cnt <= cnt + 1'b1;
        end
    end
endmodule
`default_nettype wire
