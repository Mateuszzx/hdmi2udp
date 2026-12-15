// -----------------------------------------------------------------------------
// reset_sync: asynchronous assert, synchronous de-assert reset bridge.
// Output `rst` is active-high and synchronous to `clk` on release.
// -----------------------------------------------------------------------------
`default_nettype none
module reset_sync #(
    parameter integer STAGES = 3
) (
    input  wire clk,
    input  wire arst,   // asynchronous, active-high
    output wire rst     // active-high, released synchronously
);
    (* ASYNC_REG = "TRUE" *) reg [STAGES-1:0] sr = {STAGES{1'b1}};

    always @(posedge clk or posedge arst)
        if (arst) sr <= {STAGES{1'b1}};
        else      sr <= {sr[STAGES-2:0], 1'b0};

    assign rst = sr[STAGES-1];
endmodule
`default_nettype wire
