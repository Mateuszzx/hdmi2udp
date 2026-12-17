// -----------------------------------------------------------------------------
// die_temp: FPGA die temperature from the XADC (default mode: it converts the
// on-chip sensors continuously with 16x averaging; this only reads register 0).
//   degrees C = code * 503.975 / 4096 - 273.15
// ADC clock = clk / 8 (must be 1..26 MHz: 15.6 MHz at 125 MHz).
// -----------------------------------------------------------------------------
`default_nettype none
module die_temp (
    input  wire        clk,
    input  wire        rst,
    output reg  [11:0] code = 12'd0       // 0 until the first reading
);
    wire [15:0] do_bus;
    wire        drdy;
    reg  [15:0] cnt = 16'd0;
    reg         den = 1'b0;

    always @(posedge clk) begin
        cnt <= rst ? 16'd0 : cnt + 1'b1;
        den <= !rst && (&cnt);            // one read every 65536 clocks
        if (rst)       code <= 12'd0;
        else if (drdy) code <= do_bus[15:4];
    end

    XADC #(
        .INIT_40(16'h1000),               // average 16 samples
        .INIT_41(16'h0000),               // default mode: on-chip sensors
        .INIT_42(16'h0800)                // ADCCLK = DCLK / 8
    ) u_xadc (
        .DCLK(clk), .RESET(rst), .DADDR(7'h00), .DEN(den), .DWE(1'b0), .DI(16'd0),
        .DO(do_bus), .DRDY(drdy),
        .CONVST(1'b0), .CONVSTCLK(1'b0), .VP(1'b0), .VN(1'b0),
        .VAUXP(16'd0), .VAUXN(16'd0),
        .ALM(), .OT(), .BUSY(), .CHANNEL(), .EOC(), .EOS(),
        .JTAGBUSY(), .JTAGLOCKED(), .JTAGMODIFIED(), .MUXADDR()
    );
endmodule
`default_nettype wire
