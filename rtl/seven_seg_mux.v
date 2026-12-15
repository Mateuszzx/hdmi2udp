// -----------------------------------------------------------------------------
// seven_seg_mux: 4-digit multiplexed 7-segment driver.
//
// Digit 3 is the left-most, digit 0 the right-most.
// Per digit: 4-bit hex value, blank, dash ('-'), decimal point.
// seg[7:0] = {a, b, c, d, e, f, g, dp}  -- Mimas A7 wiring, taken from Numato's
//            MimasA7SevenSegmentDisplay.vhd ("0" = 8'b00000010: only g off,
//            "1" = 8'b10011110: bits 6,5 = b,c on). seg[0] is the decimal point.
//
// Mimas A7 display is common-anode driven through transistors: segments and
// digit enables are expected to be active-low -> defaults below. If the display
// shows inverted/mirrored digits, flip SEG_ACTIVE_LOW / EN_ACTIVE_LOW /
// REVERSE_DIGITS instead of touching the logic.
// -----------------------------------------------------------------------------
`default_nettype none
module seven_seg_mux #(
    parameter integer REFRESH_CYC    = 100_000,   // per digit (100 MHz -> 1 kHz)
    parameter [0:0]   SEG_ACTIVE_LOW = 1'b1,
    parameter [0:0]   EN_ACTIVE_LOW  = 1'b1,
    parameter [0:0]   REVERSE_DIGITS = 1'b0       // 1: en[0] = left-most digit
) (
    input  wire        clk,
    input  wire        rst,
    input  wire [15:0] digits,   // {d3, d2, d1, d0} hex
    input  wire [3:0]  blank,
    input  wire [3:0]  dash,
    input  wire [3:0]  dp,
    output reg  [7:0]  seg = 8'h00,
    output reg  [3:0]  en  = 4'h0
);
    localparam integer CW = (REFRESH_CYC > 1) ? $clog2(REFRESH_CYC) : 1;

    reg [CW-1:0] cnt = {CW{1'b0}};
    reg [1:0]    idx = 2'd0;

    always @(posedge clk) begin
        if (rst) begin
            cnt <= {CW{1'b0}};
            idx <= 2'd0;
        end else if (cnt == REFRESH_CYC - 1) begin
            cnt <= {CW{1'b0}};
            idx <= idx + 1'b1;
        end else begin
            cnt <= cnt + 1'b1;
        end
    end

    // gfedcba, active-high
    function [6:0] hex7(input [3:0] h);
        case (h)
            4'h0: hex7 = 7'b0111111;
            4'h1: hex7 = 7'b0000110;
            4'h2: hex7 = 7'b1011011;
            4'h3: hex7 = 7'b1001111;
            4'h4: hex7 = 7'b1100110;
            4'h5: hex7 = 7'b1101101;
            4'h6: hex7 = 7'b1111101;
            4'h7: hex7 = 7'b0000111;
            4'h8: hex7 = 7'b1111111;
            4'h9: hex7 = 7'b1101111;
            4'hA: hex7 = 7'b1110111;
            4'hB: hex7 = 7'b1111100;
            4'hC: hex7 = 7'b0111001;
            4'hD: hex7 = 7'b1011110;
            4'hE: hex7 = 7'b1111001;
            default: hex7 = 7'b1110001; // F
        endcase
    endfunction

    wire [3:0] val = digits[idx*4 +: 4];
    wire [6:0] gfedcba = blank[idx] ? 7'b0000000 :
                         dash[idx]  ? 7'b1000000 : hex7(val);
    // board order {a,b,c,d,e,f,g,dp}, active-high here
    wire [7:0] seg_hi  = {gfedcba[0], gfedcba[1], gfedcba[2], gfedcba[3],
                          gfedcba[4], gfedcba[5], gfedcba[6], dp[idx] & ~blank[idx]};
    wire [1:0] pos     = REVERSE_DIGITS ? (2'd3 - idx) : idx;
    wire [3:0] en_hi   = 4'b0001 << pos;

    always @(posedge clk) begin
        seg <= SEG_ACTIVE_LOW ? ~seg_hi : seg_hi;
        en  <= rst ? (EN_ACTIVE_LOW ? 4'hF : 4'h0)
                   : (EN_ACTIVE_LOW ? ~en_hi : en_hi);
    end
endmodule
`default_nettype wire
