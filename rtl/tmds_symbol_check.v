// -----------------------------------------------------------------------------
// tmds_symbol_check: is a 10-bit TMDS symbol one a DVI 1.0 encoder can emit?
// (combinational)
//
// Valid symbols are the 4 control tokens plus the data symbols:
//   q_m  = sym[9] ? ~sym[7:0] : sym[7:0],  q_m[8] = sym[8]
//   D    = decode(q_m)                              (as the receiver does)
//   the encoder picks XNOR (q_m[8] = 0) iff N1(D) > 4 or (N1(D) == 4 and D[0] == 0)
//     -> sym[8] must match that choice
//   if q_m[7:0] is balanced (four 1s) the encoder never chooses the inversion
//   freely: sym[9] = ~q_m[8]
//   (unbalanced q_m: both inversions are legal, depending on running disparity)
// A bit error usually produces an invalid symbol, so the invalid-symbol rate
// is a direct, picture-independent measure of the per-channel bit error rate
// (a lower bound: some errors turn one valid symbol into another).
// -----------------------------------------------------------------------------
`default_nettype none
module tmds_symbol_check (
    input  wire [9:0] sym,
    output wire       valid,
    output wire       is_ctl      // one of the 4 control tokens
);
    assign is_ctl = (sym == 10'b1101010100) || (sym == 10'b0010101011) ||
                    (sym == 10'b0101010100) || (sym == 10'b1010101011);

    wire [7:0] qm = sym[9] ? ~sym[7:0] : sym[7:0];
    reg  [7:0] d;
    integer i;
    always @* begin
        d[0] = qm[0];
        for (i = 1; i < 8; i = i + 1)
            d[i] = sym[8] ? (qm[i] ^ qm[i-1]) : ~(qm[i] ^ qm[i-1]);
    end

    wire [3:0] n1_d  = d[0] + d[1] + d[2] + d[3] + d[4] + d[5] + d[6] + d[7];
    wire [3:0] n1_qm = qm[0] + qm[1] + qm[2] + qm[3] + qm[4] + qm[5] + qm[6] + qm[7];
    wire       xnor_mode = (n1_d > 4'd4) || (n1_d == 4'd4 && !d[0]);
    wire       mode_ok   = (sym[8] == !xnor_mode);
    wire       inv_ok    = (n1_qm != 4'd4) || (sym[9] == !sym[8]);

    assign valid = is_ctl || (mode_ok && inv_ok);
endmodule
`default_nettype wire
