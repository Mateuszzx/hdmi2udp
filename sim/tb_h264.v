// -----------------------------------------------------------------------------
// tb_h264: the H.264 path (h264_path: h264_feed, two hardh264 encoders with
// reference writers, h264_out, h264_merge) on 128x80 pictures (8 x 5
// macroblocks: slices of 2 and 3 rows), clk2 100 MHz, clk 50 MHz (aligned),
// clk125. With WIDE defined (H264_WIDE=1): 1280x64, to measure the time per
// macroblock at 720p width.
//
// The frame buffer's DDR3 side is modelled: input pictures preloaded in the
// DDR3 layout (scripts/h264_check.py gen -> fb_mem.hex), read requests
// answered in order after 10..41 cycles, with gaps; reference writes stored,
// with the write FIFO now and then full.
// Pictures: buffers 0, 1, 2, 2, 2, 2 (WIDE: 0, 2) with GOP 8: an IDR, then P
// pictures (a local change, a shifted picture, repeats of it: P_Skip once the
// stray levels have settled). After each picture its
// reconstruction (from the reference buffer it was written to) goes to
// rec<n>.txt.
// Checks here: all pictures encoded (and which are P), words requested,
// addresses, in-flight limit, reference writes, no overflow, time per
// macroblock (WIDE). The chunks go to h264_chunks.txt; sim.sh then runs
// h264_check.py check (reassemble, decode with ffmpeg, compare with the
// source and, bit for bit, with the reconstruction).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_h264;
`ifdef WIDE   // H264_WIDE=1 scripts/sim.sh tb_h264: full 720p width, 4 rows (timing)
    localparam integer W = 1280, H = 64, LINE_LOG2 = 11, BUF_LOG2 = 18, SPLIT = 2;
    localparam integer PLEN = 24;
    localparam [255:0] PRE = 192'h0000000167420028da0140990000000168ce3c8000000001;
    localparam integer NPIC = 2;
    function integer pic_buf(input integer n); pic_buf = n == 0 ? 0 : 2; endfunction   // IDR, shifted P
`else
    localparam integer W = 128, H = 80, LINE_LOG2 = 7, BUF_LOG2 = 15, SPLIT = 2;
    localparam integer PLEN = 24;
    localparam [255:0] PRE = 192'h0000000167420028da082e400000000168ce3c8000000001;
    localparam integer NPIC = 6;
    function integer pic_buf(input integer n); pic_buf = n < 3 ? n : 2; endfunction    // 0, 1, 2, 2, 2, 2
`endif
    localparam integer GOP = 8;
    localparam integer MBS = (W / 16) * (H / 16);

    reg clk2 = 0, clk = 0, clk125 = 0, rst = 1;
    // clk2 and clk edges in the same time step, both blocking (no delta skew)
    initial forever begin #5 clk2 = 1; clk = 1; #5 clk2 = 0; #5 clk2 = 1; #5 clk2 = 0; clk = 0; end
    always #4 clk125 = ~clk125;

    reg  [1:0]   done_buf = 2'd3;
    reg          done_toggle = 1'b0;
    wire [1:0]   rd_buf;
    wire [23:0]  q_addr;
    wire         q_valid, r_pop, m_tvalid, m_tlast, out_ovf;
    reg  [127:0] r_data = 0;
    reg          r_valid = 0;
    wire [7:0]   m_tdata;
    wire [15:0]  frames_enc, frames_out, frames_p;
    wire [31:0]  skips;
    wire [151:0] rw_data;
    wire         rw_valid, ref_ovf;
    reg          rw_full = 1'b0;
    h264_path #(.IMG_W(W), .IMG_H(H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2),
                .SPLIT(SPLIT), .QP(22), .GOP(GOP), .PREFIX0_LEN(PLEN), .PREFIX0(PRE)) dut (
        .clk2(clk2), .rst2(rst), .clk(clk), .rst1(rst), .clk125(clk125), .rst125(rst),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
        .rw_data(rw_data), .rw_valid(rw_valid), .rw_full(rw_full), .enable(1'b1),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tlast(m_tlast),
        .frames_enc(frames_enc), .frames_p(frames_p), .skips(skips), .ref_overflow(ref_ovf),
        .frames_out(frames_out), .out_overflow(out_ovf)
    );

    // ---------------- DDR3 model (clk2): reads in order, reference writes
    // buffers: 0..2 input pictures, 4 and 5 reference pictures
    reg [127:0] mem [0:(8 << (BUF_LOG2 - 4)) - 1];
    initial $readmemh("fb_mem.hex", mem);
    reg [23:0] qa [0:1023];
    integer    qt [0:1023];
    integer    q_wr = 0, q_rd = 0, now = 0, seed = 3, reqs = 0, bad_addr = 0, writes = 0;
    wire [2:0] q_buf = q_addr >> (BUF_LOG2 - 4);
    wire [2:0] w_buf = rw_data[151:128] >> (BUF_LOG2 - 4);
    always @(posedge clk2) begin
        now <= now + 1;
        rw_full <= ($random(seed) & 15) == 0;            // write FIFO full now and then
        if (rw_valid) begin
            if (rw_full) bad_addr = bad_addr + 100;      // write while full
            if (w_buf != 3'd4 && w_buf != 3'd5) bad_addr = bad_addr + 1;
            mem[rw_data[151:128]] <= rw_data[127:0];
            writes = writes + 1;
        end
        if (q_valid) begin
            if (q_buf == 3'd3 || q_buf > 3'd5) bad_addr = bad_addr + 1;
            qa[q_wr & 1023] = q_addr;
            qt[q_wr & 1023] = now + 10 + ($random(seed) & 31);
            q_wr = q_wr + 1;
            reqs = reqs + 1;
        end
        if (r_valid && r_pop) r_valid <= 1'b0;
        if ((!r_valid || r_pop) && q_rd != q_wr && qt[q_rd & 1023] <= now && ($random(seed) & 3) != 0) begin
            r_data  <= mem[qa[q_rd & 1023]];
            r_valid <= 1'b1;
            q_rd = q_rd + 1;
        end
        if (q_wr - q_rd > 448) bad_addr = bad_addr + 1000;    // in-flight limit
    end

    // ---------------- capture chunks (clk125)
    integer fo, nchunks = 0;
    initial fo = $fopen("h264_chunks.txt", "w");
    always @(posedge clk125) if (m_tvalid) begin
        $fwrite(fo, "%02x", m_tdata);
        if (m_tlast) begin
            $fwrite(fo, "\n");
            nchunks = nchunks + 1;
        end
    end

    integer errors_tb = 0;
    task check(input ok, input [8*60-1:0] what);
        if (ok) $display("  ok   %0s", what);
        else begin $display("  FAIL %0s", what); errors_tb = errors_tb + 1; end
    endtask

    // reconstruction of the last picture (reference buffer b) -> rec<n>.txt
    task dump_rec(input integer n, input integer b);
        integer fr, y, k;
        reg [23:0] a;
        reg [8*16-1:0] fname;
        begin
            $sformat(fname, "rec%0d.txt", n);
            fr = $fopen(fname, "w");
            for (y = 0; y < H; y = y + 1)                   // luma lines
                for (k = 0; k < W / 16; k = k + 1) begin
                    a = (b << (BUF_LOG2 - 4)) + (y << (LINE_LOG2 - 4)) + k;
                    $fwrite(fr, "%0x %032x\n", a, mem[a]);
                end
            for (y = 0; y < H / 2; y = y + 1)               // Cb, Cr lines
                for (k = 0; k < W / 32; k = k + 1) begin
                    a = (b << (BUF_LOG2 - 4)) + (1 << (BUF_LOG2 - 5)) + (y << (LINE_LOG2 - 4)) + k;
                    $fwrite(fr, "%0x %032x\n", a, mem[a]);
                    a = a + (1 << (LINE_LOG2 - 5));
                    $fwrite(fr, "%0x %032x\n", a, mem[a]);
                end
            $fclose(fr);
        end
    endtask
    // ---- profile of encoder 1's sequencer (the bigger slice), per picture
    integer pr_starve = 0, pr_ynr = 0, pr_wx = 0, pr_ystrobe = 0, pr_fetch = 0, pr_c = 0;
    integer pr_tb = 0, pr_xb = 0, pr_ct = 0, pr_mbreq = 0, pr_ovf = 0;
    always @(posedge clk2) if (dut.u_feed.g_seq[1].u_seq.busy) begin
        if (!dut.g_enc[1].dbg[0]) pr_tb = pr_tb + 1;      // tobytes not ready
        if (!dut.g_enc[1].dbg[1]) pr_xb = pr_xb + 1;      // buffer full
        if (!dut.g_enc[1].dbg[2]) pr_ct = pr_ct + 1;      // coretransform busy
        if ( dut.g_enc[1].dbg[3]) pr_mbreq = pr_mbreq + 1;
        if ( dut.g_enc[1].dbg[5]) pr_ovf = pr_ovf + 1;
        case (dut.u_feed.g_seq[1].u_seq.st)
            4'd2: if (dut.u_feed.g_seq[1].u_seq.l_fin) ;
                  else if (!dut.u_feed.g_seq[1].u_seq.y_ready) pr_ynr = pr_ynr + 1;
                  else if (dut.u_feed.g_seq[1].u_seq.lblk >= dut.u_feed.g_seq[1].u_seq.arrived) pr_starve = pr_starve + 1;
            4'd5: pr_fetch = pr_fetch + 1;
            4'd6: if (!dut.u_feed.g_seq[1].u_seq.chroma) pr_ystrobe = pr_ystrobe + 1; else pr_c = pr_c + 1;
            4'd7: pr_wx = pr_wx + 1;
            default: ;
        endcase
    end
    integer f, t0, t1, worst = 0, rb, n_p = 0;
    initial begin
        repeat (20) @(posedge clk2);
        rst = 0;
        repeat (20) @(posedge clk2);
        for (f = 0; f < NPIC; f = f + 1) begin
            done_buf    <= pic_buf(f);
            done_toggle <= ~done_toggle;
            wait (dut.u_feed.busy);
            t0 = now;
            @(posedge clk2); @(posedge clk2);
            rb = dut.u_feed.rec_buf;
            if (dut.u_feed.p_cur) n_p = n_p + 1;
            wait (!dut.u_feed.busy);
            t1 = now;
            wait (!dut.ref_busy);
            repeat (10) @(posedge clk2);
            dump_rec(f, rb);
            $display("  picture %0d (%s, reconstruction in buffer %0d): %0d clk2 cycles = %0d clk per macroblock of the bigger slice%s",
                     f, dut.u_feed.p_cur ? "P" : "I", rb, t1 - t0,
                     (t1 - t0) / 2 / ((H / 16 - SPLIT) * (W / 16)), "");
            $display("    seq1 clk2 cycles: S_L y_ready low %0d, S_L data missing %0d, fetch %0d, luma strobes %0d, chroma strobes %0d, row-end wait %0d",
                     pr_ynr, pr_starve, pr_fetch, pr_ystrobe, pr_c, pr_wx);
            $display("    core1 clk2 cycles: tobytes not ready %0d, buffer full %0d, coretransform busy %0d, MBREQ waiting %0d, merger overflow %0d",
                     pr_tb, pr_xb, pr_ct, pr_mbreq, pr_ovf);
            pr_ynr = 0; pr_starve = 0; pr_fetch = 0; pr_ystrobe = 0; pr_c = 0; pr_wx = 0;
            pr_tb = 0; pr_xb = 0; pr_ct = 0; pr_mbreq = 0; pr_ovf = 0;
            if (dut.u_feed.p_cur)
                $display("    P_Skip macroblocks: top slice %0d, bottom slice %0d (of %0d)",
                         skips[15:0], skips[31:16], MBS);
            if (t1 - t0 > worst) worst = t1 - t0;
            check(rd_buf == pic_buf(f), "feed read the published buffer");
        end
        repeat (5000) @(posedge clk125);              // let the merger drain
        $fclose(fo);
        $display("  %0d words requested, %0d reference words written, %0d chunks, %0d pictures encoded (%0d P), %0d sent",
                 reqs, writes, nchunks, frames_enc, frames_p, frames_out);
        check(frames_enc == NPIC && frames_out == NPIC, "all pictures encoded and sent");
        check(frames_p == NPIC - 1 && n_p == NPIC - 1, "the first is an IDR picture, the rest P");
        check(reqs == MBS * 24 + (NPIC - 1) * MBS * 48,
              "48 words per pair of macroblocks requested, 96 in P pictures");
        check(writes == NPIC * MBS * 24, "reconstruction written: 48 words per pair of macroblocks");
        check(bad_addr == 0, "addresses inside the buffers, in-flight limit kept, no write when full");
        check(!out_ovf && !ref_ovf, "no output FIFO / reference writer overflow");
        // per-macroblock budget at 720p60: 16.67 ms / (23 x 80) at 50 MHz = 452 clk
`ifdef WIDE
        check(worst / 2 / ((H / 16 - SPLIT) * (W / 16)) < 452, "under the 720p60 budget per macroblock");
`endif
        if (errors_tb == 0) $display("TEST PASSED: tb_h264 (stream checked by h264_check.py)");
        else                $display("TEST FAILED: tb_h264, %0d errors", errors_tb);
        $finish;
    end
    initial begin
        #20_000_000;
        $display("TEST FAILED: tb_h264, timeout (feed busy %0d, frames %0d)", dut.u_feed.busy, frames_enc);
        $display("  seq0: st %0d lrow %0d lmb %0d lb %0d lblk %0d l_fin %0d | cbst %0d cblk %0d cmbs %0d c_fin %0d | arrived %0d | yr %0d cr %0d xd %0d",
            dut.u_feed.g_seq[0].u_seq.st, dut.u_feed.g_seq[0].u_seq.lrow, dut.u_feed.g_seq[0].u_seq.lmb,
            dut.u_feed.g_seq[0].u_seq.lb, dut.u_feed.g_seq[0].u_seq.lblk, dut.u_feed.g_seq[0].u_seq.l_fin,
            dut.u_feed.g_seq[0].u_seq.cbst, dut.u_feed.g_seq[0].u_seq.cblk, dut.u_feed.g_seq[0].u_seq.cmbs,
            dut.u_feed.g_seq[0].u_seq.c_fin, dut.u_feed.g_seq[0].u_seq.arrived,
            dut.u_feed.g_seq[0].u_seq.y_ready, dut.u_feed.g_seq[0].u_seq.c_ready, dut.u_feed.g_seq[0].u_seq.xdone);
        $display("  seq1: st %0d lrow %0d lmb %0d lb %0d lblk %0d l_fin %0d | cbst %0d cblk %0d cmbs %0d c_fin %0d | arrived %0d | yr %0d cr %0d xd %0d",
            dut.u_feed.g_seq[1].u_seq.st, dut.u_feed.g_seq[1].u_seq.lrow, dut.u_feed.g_seq[1].u_seq.lmb,
            dut.u_feed.g_seq[1].u_seq.lb, dut.u_feed.g_seq[1].u_seq.lblk, dut.u_feed.g_seq[1].u_seq.l_fin,
            dut.u_feed.g_seq[1].u_seq.cbst, dut.u_feed.g_seq[1].u_seq.cblk, dut.u_feed.g_seq[1].u_seq.cmbs,
            dut.u_feed.g_seq[1].u_seq.c_fin, dut.u_feed.g_seq[1].u_seq.arrived,
            dut.u_feed.g_seq[1].u_seq.y_ready, dut.u_feed.g_seq[1].u_seq.c_ready, dut.u_feed.g_seq[1].u_seq.xdone);
        $display("  feed: gen %0d issued %0d/%0d reqs %0d q_rd %0d q_wr %0d rq_n %0d p %0d ref_busy %0d",
            dut.u_feed.gen, dut.u_feed.issued[0], dut.u_feed.issued[1], reqs, q_rd, q_wr, dut.u_feed.rq_n,
            dut.u_feed.p_cur, dut.ref_busy);
        $finish;
    end
endmodule
`default_nettype wire
