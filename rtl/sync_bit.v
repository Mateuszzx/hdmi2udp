// -----------------------------------------------------------------------------
// sync_bit: multi-flop synchronizer for a single, slowly-changing level signal.
// Use for: async resets/flags/toggles crossing into `clk`. NOT for buses.
// -----------------------------------------------------------------------------
`default_nettype none
module sync_bit #(
    parameter integer STAGES = 2,
    parameter         INIT   = 1'b0
) (
    input  wire clk,
    input  wire d,      // asynchronous input
    output wire q       // synchronized to clk
);
    (* ASYNC_REG = "TRUE" *) reg [STAGES-1:0] sr = {STAGES{INIT}};

    always @(posedge clk)
        sr <= {sr[STAGES-2:0], d};

    assign q = sr[STAGES-1];
endmodule
`default_nettype wire
