// -----------------------------------------------------------------------------
// bin2bcd: combinational double-dabble, 14-bit binary -> 4 BCD digits.
// `ovf` is set when bin > 9999 (bcd output then = bin mod 10000).
// Small enough to be purely combinational at 100 MHz (feeds a slow display).
// -----------------------------------------------------------------------------
`default_nettype none
module bin2bcd (
    input  wire [13:0] bin,
    output reg  [15:0] bcd,   // {thousands, hundreds, tens, ones}
    output wire        ovf
);
    integer i;
    reg [29:0] sh;   // [29:14] = 4 BCD digits (+ spare), [13:0] = binary

    always @* begin
        sh = {16'd0, bin};
        for (i = 0; i < 14; i = i + 1) begin
            if (sh[17:14] >= 5) sh[17:14] = sh[17:14] + 4'd3;
            if (sh[21:18] >= 5) sh[21:18] = sh[21:18] + 4'd3;
            if (sh[25:22] >= 5) sh[25:22] = sh[25:22] + 4'd3;
            if (sh[29:26] >= 5) sh[29:26] = sh[29:26] + 4'd3;
            sh = sh << 1;
        end
        bcd = sh[29:14];
    end

    assign ovf = (bin > 14'd9999);
endmodule
`default_nettype wire
