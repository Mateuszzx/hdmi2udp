// -----------------------------------------------------------------------------
// tb_tmds_link_diag
//  1. tmds_symbol_check, exhaustively: the set of valid symbols is built
//     FORWARD with a reference DVI 1.0 encoder (every byte, both disparity
//     signs) plus the 4 control tokens, and compared with the checker for
//     all 1024 symbols.
//  2. A running encoder (random data + blanking, real disparity tracking)
//     feeds tmds_link_diag: 0 errors expected in both classes.
//  3. A "deviant" encoder (random XOR/XNOR mode and inversion: decodes fine,
//     breaks the strict DVI rules): link errors must stay 0, strict > 0.
//  4. Single-bit flips on one channel at a time: link errors on that channel
//     only (every flip that hits blanking is caught).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_tmds_link_diag;
    integer errors = 0;

    // ---------------- reference encoder ------------------------------------
    function [3:0] n1(input [7:0] v);
        integer i; begin n1 = 0; for (i = 0; i < 8; i = i + 1) n1 = n1 + v[i]; end
    endfunction
    function [8:0] enc_qm(input [7:0] d);
        integer i; reg xnr; begin
            xnr = (n1(d) > 4) || (n1(d) == 4 && d[0] == 1'b0);
            enc_qm[0] = d[0];
            for (i = 1; i < 8; i = i + 1)
                enc_qm[i] = xnr ? ~(enc_qm[i-1] ^ d[i]) : (enc_qm[i-1] ^ d[i]);
            enc_qm[8] = ~xnr;
        end
    endfunction
    // one encoder step; cnt = running disparity (in/out)
    task enc_step(input [7:0] d, input integer cnt_in, output [9:0] q, output integer cnt_out);
        reg [8:0] qm; integer o, z; begin
            qm = enc_qm(d); o = n1(qm[7:0]); z = 8 - o;
            if (cnt_in == 0 || o == 4) begin
                q = {~qm[8], qm[8], qm[8] ? qm[7:0] : ~qm[7:0]};
                cnt_out = qm[8] ? cnt_in + (o - z) : cnt_in + (z - o);
            end else if ((cnt_in > 0 && o > z) || (cnt_in < 0 && z > o)) begin
                q = {1'b1, qm[8], ~qm[7:0]};
                cnt_out = cnt_in + 2*qm[8] + (z - o);
            end else begin
                q = {1'b0, qm[8], qm[7:0]};
                cnt_out = cnt_in - 2*(~qm[8] & 1'b1) + (o - z);
            end
        end
    endtask

    // ---------------- 1. exhaustive checker test ----------------------------
    reg  [9:0] csym;
    wire       cvalid, cctl;
    tmds_symbol_check u_chk (.sym(csym), .valid(cvalid), .is_ctl(cctl));

    reg        legal [0:1023];
    integer    i, d, c, cnt_o, nlegal, cmp_err;
    reg [9:0]  q;

    // ---------------- 2. counters ------------------------------------------
    reg clk = 0;
    always #6.734 clk = ~clk;                      // 74.25 MHz
    reg rst = 1, gate = 0, inject_en = 0, deviant = 0;
    reg [1:0] inj_ch = 0;
    reg [29:0] sym = 0;
    wire [47:0] link_cnt, strict_cnt;
    tmds_link_diag u_diag (.clk(clk), .rst(rst), .sym_in(sym), .vld_in(3'b111),
                           .gate_tgl(gate), .link_cnt(link_cnt), .strict_cnt(strict_cnt));

    // decodable but non-spec encoding: random mode and random inversion
    function [9:0] enc_deviant(input [7:0] d, input [1:0] rnd);
        integer i; reg [8:0] qm; begin
            qm[0] = d[0];
            for (i = 1; i < 8; i = i + 1)
                qm[i] = rnd[0] ? (qm[i-1] ^ d[i]) : ~(qm[i-1] ^ d[i]);
            qm[8] = rnd[0];
            enc_deviant = {rnd[1], qm[8], rnd[1] ? ~qm[7:0] : qm[7:0]};
            if (enc_deviant == 10'b1101010100 || enc_deviant == 10'b0010101011 ||
                enc_deviant == 10'b0101010100 || enc_deviant == 10'b1010101011)
                enc_deviant = {~rnd[1], qm[8], rnd[1] ? qm[7:0] : ~qm[7:0]};
        end
    endfunction

    // free-running source: 3 channels, 100 data / 30 blanking per "line"
    integer disp [0:2];
    integer pos = 0, inj_div = 0, k;
    reg [9:0] s3 [0:2];
    initial for (k = 0; k < 3; k = k + 1) disp[k] = 0;
    always @(posedge clk) begin
        pos <= (pos == 129) ? 0 : pos + 1;
        for (k = 0; k < 3; k = k + 1) begin
            if (pos < 100) begin
                if (deviant) s3[k] = enc_deviant($random, $random);
                else         enc_step($random, disp[k], s3[k], disp[k]);
            end else begin
                s3[k] = (k == 0) ? 10'b0010101011 : 10'b1101010100;   // ch0: HSync token
                disp[k] = 0;
            end
        end
        inj_div <= (inj_div == 499) ? 0 : inj_div + 1;
        // flip one bit (rotating position) every 500 clocks on the chosen channel;
        // a flip can also turn a valid symbol into another valid one, so only a
        // non-zero, "close to" count is expected on that channel, 0 on others
        if (inject_en && inj_div == 0)
            s3[inj_ch] = s3[inj_ch] ^ (10'b1 << (pos % 10));
        sym <= {s3[2], s3[1], s3[0]};
    end

    reg [47:0] r, rs;
    task window(output [47:0] res);   // one counting window of 20000 clocks
        begin
            repeat (20_000) @(posedge clk);
            gate = ~gate;
            repeat (10) @(posedge clk);
            res = link_cnt;
            rs  = strict_cnt;
        end
    endtask

    integer ch;
    initial begin
        // ---- 1
        for (i = 0; i < 1024; i = i + 1) legal[i] = 1'b0;
        legal[10'b1101010100] = 1; legal[10'b0010101011] = 1;
        legal[10'b0101010100] = 1; legal[10'b1010101011] = 1;
        for (d = 0; d < 256; d = d + 1)
            for (c = -1; c <= 1; c = c + 1) begin
                enc_step(d[7:0], c * 2, q, cnt_o);
                legal[q] = 1'b1;
            end
        nlegal = 0; cmp_err = 0;
        for (i = 0; i < 1024; i = i + 1) begin
            csym = i; #1;
            nlegal = nlegal + legal[i];
            if (cvalid !== legal[i]) begin
                cmp_err = cmp_err + 1;
                if (cmp_err <= 5) $display("ERROR  symbol %b: checker %b, encoder %b", csym, cvalid, legal[i]);
            end
        end
        errors = errors + cmp_err;
        $display("  %s exhaustive: %0d legal symbols, %0d mismatches",
                 cmp_err ? "ERROR" : "ok   ", nlegal, cmp_err);

        // ---- 2
        repeat (20) @(posedge clk); rst = 0;
        window(r); window(r);
        if (r !== 48'd0 || rs !== 48'd0) begin errors = errors + 1; $display("ERROR  clean link: link %0d %0d %0d strict %0d %0d %0d", r[47:32], r[31:16], r[15:0], rs[47:32], rs[31:16], rs[15:0]); end
        else $display("  ok    clean link (random data, real disparity): link 0 0 0, strict 0 0 0");

        deviant = 1;
        window(r); window(r);
        deviant = 0;
        if (r !== 48'd0 || rs[15:0] < 1000 || rs[31:16] < 1000 || rs[47:32] < 1000) begin
            errors = errors + 1;
            $display("ERROR  deviant encoder: link %0d %0d %0d strict %0d %0d %0d", r[47:32], r[31:16], r[15:0], rs[47:32], rs[31:16], rs[15:0]);
        end else
            $display("  ok    deviant encoder: link 0 0 0, strict %0d %0d %0d", rs[47:32], rs[31:16], rs[15:0]);
        window(r); window(r);
        for (ch = 0; ch < 3; ch = ch + 1) begin
            inj_ch = ch; inject_en = 1;
            window(r); window(r);
            inject_en = 0;
            // 40 flips per window, ~23 % of them in blanking (always caught);
            // flips inside data mostly give another data symbol (invisible).
            // Expect a clear non-zero count on that channel, 0 on the others.
            if (r[16*ch +: 16] < 4 || r[16*ch +: 16] > 41 || (r & ~(48'hFFFF << (16*ch))) !== 48'd0) begin
                errors = errors + 1;
                $display("ERROR  flips on ch%0d: counts ch2/1/0 = %0d %0d %0d", ch, r[47:32], r[31:16], r[15:0]);
            end else
                $display("  ok    40 bit flips on ch%0d -> counts ch2/1/0 = %0d %0d %0d", ch, r[47:32], r[31:16], r[15:0]);
        end
        window(r); window(r);
        if (r !== 48'd0) begin errors = errors + 1; $display("ERROR  after injection: not back to 0"); end
        else $display("  ok    back to 0 0 0");
        rst = 1; @(posedge clk); @(posedge clk);
        if (link_cnt !== 48'd0 || strict_cnt !== 48'd0) begin errors = errors + 1; $display("ERROR  reset"); end

        if (errors == 0) $display("TEST PASSED: tb_tmds_link_diag");
        else             $display("TEST FAILED: tb_tmds_link_diag, %0d errors", errors);
        $finish;
    end
endmodule
`default_nettype wire
