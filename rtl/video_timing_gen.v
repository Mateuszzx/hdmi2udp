// -----------------------------------------------------------------------------
// video_timing_gen: synthesizable raster/sync generator + 8 colour bars.
//
// Defaults = CEA-861 1280x720p60 (74.25 MHz): 1650 x 750 total, +HS, +VS.
//
// Line layout (x):  [ active | front porch | sync | back porch ]
// Frame layout (y): [ active | front porch | sync | back porch ]
// As in CEA-861 progressive modes, the VSync leading and trailing edges are
// aligned with the HSync leading edge (not with the start of the line).
//
// Uses:
//   * simulation stimulus for timing_meter / hdmi_monitor testbenches
//   * the DIP 5 colour-bar test pattern in hdmi2udp_top.
//
// Outputs are registered (1 clock after x/y). `rgb` is true RGB order
// {R,G,B}; note dvi2rgb (and rgb2dvi in the TB) use {R,B,G} channel order on vid_pData.
// -----------------------------------------------------------------------------
`default_nettype none
module video_timing_gen #(
    parameter integer H_ACTIVE = 1280,
    parameter integer H_FP     = 110,
    parameter integer H_SYNC   = 40,
    parameter integer H_BP     = 220,
    parameter integer V_ACTIVE = 720,
    parameter integer V_FP     = 5,
    parameter integer V_SYNC   = 5,
    parameter integer V_BP     = 20,
    parameter [0:0]   H_POL    = 1'b1,   // 1 = positive (active-high) sync
    parameter [0:0]   V_POL    = 1'b1
) (
    input  wire        clk,
    input  wire        rst,
    output reg         de  = 1'b0,
    output reg         hs  = 1'b0,
    output reg         vs  = 1'b0,
    output reg  [11:0] x_o = 12'd0,      // pixel position of the current output
    output reg  [11:0] y_o = 12'd0,
    output reg  [23:0] rgb = 24'd0       // {R,G,B}
);
    localparam integer H_TOTAL  = H_ACTIVE + H_FP + H_SYNC + H_BP;
    localparam integer V_TOTAL  = V_ACTIVE + V_FP + V_SYNC + V_BP;
    localparam integer HS_START = H_ACTIVE + H_FP;
    localparam integer HS_END   = HS_START + H_SYNC;
    localparam integer VS_START = V_ACTIVE + V_FP;
    localparam integer VS_END   = VS_START + V_SYNC;
    localparam integer BAR_W    = (H_ACTIVE >= 8) ? H_ACTIVE / 8 : 1;

    reg [11:0] x = 12'd0;
    reg [11:0] y = 12'd0;
    reg [11:0] bar_cnt = 12'd0;
    reg [2:0]  bar     = 3'd0;

    // raster counters
    always @(posedge clk) begin
        if (rst) begin
            x <= 12'd0;
            y <= 12'd0;
        end else if (x == H_TOTAL - 1) begin
            x <= 12'd0;
            y <= (y == V_TOTAL - 1) ? 12'd0 : y + 1'b1;
        end else begin
            x <= x + 1'b1;
        end
    end

    // colour bar index (avoids a divider)
    always @(posedge clk) begin
        if (rst || x == H_TOTAL - 1) begin
            bar_cnt <= 12'd0;
            bar     <= 3'd0;
        end else if (bar_cnt == BAR_W - 1) begin
            bar_cnt <= 12'd0;
            bar     <= (bar == 3'd7) ? 3'd7 : bar + 1'b1;
        end else begin
            bar_cnt <= bar_cnt + 1'b1;
        end
    end

    // VSync is evaluated against the line that "owns" the current HSync
    // leading edge: before HS_START we are still in the previous sync line.
    wire [11:0] y_prev   = (y == 0) ? V_TOTAL - 1 : y - 1'b1;
    wire [11:0] y_vs     = (x >= HS_START) ? y : y_prev;
    wire        vs_act   = (y_vs >= VS_START) && (y_vs < VS_END);
    wire        hs_act   = (x >= HS_START) && (x < HS_END);
    wire        de_n     = (x < H_ACTIVE) && (y < V_ACTIVE);

    // White, Yellow, Cyan, Green, Magenta, Red, Blue, Black (SMPTE-ish order)
    function [23:0] bar_colour(input [2:0] b);
        case (b)
            3'd0: bar_colour = 24'hFFFFFF;
            3'd1: bar_colour = 24'hFFFF00;
            3'd2: bar_colour = 24'h00FFFF;
            3'd3: bar_colour = 24'h00FF00;
            3'd4: bar_colour = 24'hFF00FF;
            3'd5: bar_colour = 24'hFF0000;
            3'd6: bar_colour = 24'h0000FF;
            default: bar_colour = 24'h000000;
        endcase
    endfunction

    always @(posedge clk) begin
        if (rst) begin
            de  <= 1'b0;
            hs  <= ~H_POL;
            vs  <= ~V_POL;
            rgb <= 24'd0;
        end else begin
            de  <= de_n;
            hs  <= hs_act ? H_POL : ~H_POL;
            vs  <= vs_act ? V_POL : ~V_POL;
            rgb <= de_n ? bar_colour(bar) : 24'd0;
            x_o <= x;
            y_o <= y;
        end
    end
endmodule
`default_nettype wire
