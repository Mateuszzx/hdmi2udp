// -----------------------------------------------------------------------------
// tmds_link_diag: per-channel TMDS link error counters.
//
// Two error classes per channel, counted per gate window (saturating):
//
//  link (encoder-independent, = real bit errors):
//    Majority vote over the 3 (bonded) channels decides blanking vs. data.
//    - blanking: the channel must carry a control token; on channels 1/2 it
//      must be CTL token 0 (DVI: CTL0..3 = 0). A single bit error in a token
//      is ALWAYS detected (no token is 1 bit away from a legal symbol that
//      would pass), so with ~25 % blanking at 720p this is a clean per-pair
//      bit-error measurement.
//    - data: the channel must not carry a control token.
//    Bit errors that turn one data symbol into another are invisible here.
//
//  strict (DVI 1.0 encoder rules, see tmds_symbol_check):
//    symbols a spec-exact encoder never emits. Real transmitters may choose
//    the XOR/XNOR mode or the balanced-word inversion differently; a decoder
//    doesn't care, so a high count here with a low "link" count means the
//    source's encoder deviates, NOT that the link is bad.
//
// sym_in/vld_in come from dvi2rgb's patched debug ports (internal BUFR pixel
// clock) and are re-registered here on the BUFG PixelClk like ResyncToBUFG.
// Channel 0 = blue (+HSync/VSync), 1 = green, 2 = red.
// -----------------------------------------------------------------------------
`default_nettype none
module tmds_link_diag #(
    parameter integer CNT_W = 16
) (
    input  wire               clk,
    input  wire               rst,
    input  wire [29:0]        sym_in,     // {ch2, ch1, ch0}
    input  wire [2:0]         vld_in,
    input  wire               gate_tgl,
    output reg  [3*CNT_W-1:0] link_cnt   = {3*CNT_W{1'b0}},   // {ch2, ch1, ch0}
    output reg  [3*CNT_W-1:0] strict_cnt = {3*CNT_W{1'b0}}    // {ch2, ch1, ch0}
);
    localparam [9:0] TKN0 = 10'b1101010100;

    reg [29:0] sym_q = 30'd0;
    reg [2:0]  vld_q = 3'd0;
    always @(posedge clk) begin
        sym_q <= sym_in;
        vld_q <= vld_in;
    end

    wire [2:0] ok, ctl;
    genvar ch;
    generate for (ch = 0; ch < 3; ch = ch + 1) begin : g_chk
        tmds_symbol_check u_chk (.sym(sym_q[10*ch +: 10]), .valid(ok[ch]), .is_ctl(ctl[ch]));
    end endgenerate

    wire maj_ctl = (ctl[0] & ctl[1]) | (ctl[0] & ctl[2]) | (ctl[1] & ctl[2]);
    wire [2:0] link_bad_now = maj_ctl ?
        ~ctl | {sym_q[29:20] != TKN0, sym_q[19:10] != TKN0, 1'b0} : ctl;

    reg [2:0] link_bad_q = 3'd0, strict_bad_q = 3'd0;
    always @(posedge clk) begin
        link_bad_q   <= (vld_q == 3'b111) ? link_bad_now : 3'b000;
        strict_bad_q <= vld_q & ~ok;
    end

    wire gate_s;
    reg  gate_d = 1'b0;
    sync_bit #(.STAGES(2)) u_sync_gate (.clk(clk), .d(gate_tgl), .q(gate_s));
    wire win_end = gate_s ^ gate_d;
    always @(posedge clk) gate_d <= gate_s;

    // acc[0..2] = link ch0..2, acc[3..5] = strict ch0..2
    wire [5:0]      bad = {strict_bad_q, link_bad_q};
    reg [CNT_W-1:0] acc [0:5];
    integer k;
    initial for (k = 0; k < 6; k = k + 1) acc[k] = {CNT_W{1'b0}};

    always @(posedge clk) begin
        for (k = 0; k < 6; k = k + 1) begin
            if (rst)
                acc[k] <= {CNT_W{1'b0}};
            else if (win_end)
                acc[k] <= {{(CNT_W-1){1'b0}}, bad[k]};
            else if (bad[k] && acc[k] != {CNT_W{1'b1}})
                acc[k] <= acc[k] + 1'b1;
        end
        for (k = 0; k < 3; k = k + 1) begin
            if (rst) begin
                link_cnt[k*CNT_W +: CNT_W]   <= {CNT_W{1'b0}};
                strict_cnt[k*CNT_W +: CNT_W] <= {CNT_W{1'b0}};
            end else if (win_end) begin
                link_cnt[k*CNT_W +: CNT_W]   <= acc[k];
                strict_cnt[k*CNT_W +: CNT_W] <= acc[k+3];
            end
        end
    end
endmodule
`default_nettype wire
