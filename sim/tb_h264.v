// -----------------------------------------------------------------------------
// tb_h264: the H.264 path (h264_path: h264_feed, two hardh264 encoders,
// h264_out, h264_merge) on 128x80 pictures (8 x 5 macroblocks: slices of 2
// and 3 rows), clk2 100 MHz, clk 50 MHz (aligned), clk125. With WIDE defined
// (H264_WIDE=1): 1280x64, to measure the time per macroblock at 720p width.
//
// The frame buffer's read side is modelled: two pictures preloaded in the
// DDR3 layout (scripts/h264_check.py gen -> fb_mem.hex), word requests
// answered in order after 10..41 cycles, with gaps. Buffer 0 is published,
// encoded, then buffer 1.
// Checks here: both pictures encoded, two slices each, no FIFO overflow,
// encode time per macroblock. The chunks go to h264_chunks.txt; sim.sh then
// runs h264_check.py check (reassemble, decode with ffmpeg, PSNR).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_h264;
`ifdef WIDE   // H264_WIDE=1 scripts/sim.sh tb_h264: full 720p width, 4 rows (timing)
    localparam integer W = 1280, H = 64, LINE_LOG2 = 11, BUF_LOG2 = 18, SPLIT = 2;
    localparam integer PLEN = 24;
    localparam [255:0] PRE = 192'h0000000167420028da0140990000000168ce388000000001;
`else
    localparam integer W = 128, H = 80, LINE_LOG2 = 7, BUF_LOG2 = 15, SPLIT = 2;
    localparam integer PLEN = 24;
    localparam [255:0] PRE = 192'h0000000167420028da082e400000000168ce388000000001;
`endif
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
    wire [15:0]  frames_enc, frames_out;

    h264_path #(.IMG_W(W), .IMG_H(H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2),
                .SPLIT(SPLIT), .QP(22), .PREFIX0_LEN(PLEN), .PREFIX0(PRE)) dut (
        .clk2(clk2), .rst2(rst), .clk(clk), .rst1(rst), .clk125(clk125), .rst125(rst),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tlast(m_tlast),
        .frames_enc(frames_enc), .frames_out(frames_out), .out_overflow(out_ovf)
    );

    // ---------------- read-side model (clk2)
    reg [127:0] mem [0:(4 << (BUF_LOG2 - 4)) - 1];
    initial $readmemh("fb_mem.hex", mem);
    reg [23:0] qa [0:1023];
    integer    qt [0:1023];
    integer    q_wr = 0, q_rd = 0, now = 0, seed = 3, reqs = 0, bad_addr = 0;
    always @(posedge clk2) begin
        now <= now + 1;
        if (q_valid) begin
            if (q_addr >= (2 << (BUF_LOG2 - 4))) bad_addr = bad_addr + 1;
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

    integer f, t0, t1, worst = 0;
    initial begin
        repeat (20) @(posedge clk2);
        rst = 0;
        repeat (20) @(posedge clk2);
        for (f = 0; f < 2; f = f + 1) begin
            done_buf    <= f;
            done_toggle <= ~done_toggle;
            wait (dut.u_feed.busy);
            t0 = now;
            wait (!dut.u_feed.busy);
            t1 = now;
            $display("  picture %0d: %0d clk2 cycles = %0d clk per macroblock of the bigger slice",
                     f, t1 - t0, (t1 - t0) / 2 / ((H / 16 - SPLIT) * (W / 16)));
            if (t1 - t0 > worst) worst = t1 - t0;
            check(rd_buf == f, "feed read the published buffer");
        end
        repeat (5000) @(posedge clk125);              // let the merger drain
        $fclose(fo);
        $display("  %0d words requested, %0d chunks, %0d pictures encoded, %0d sent",
                 reqs, nchunks, frames_enc, frames_out);
        check(frames_enc == 2 && frames_out == 2, "two pictures encoded and sent");
        check(reqs == 2 * MBS * 24, "48 words per pair of macroblocks requested");
        check(bad_addr == 0, "addresses inside the picture, in-flight limit kept");
        check(!out_ovf, "no output FIFO overflow");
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
        $display("  feed: gen %0d issued %0d/%0d reqs %0d q_rd %0d q_wr %0d rq_n %0d",
            dut.u_feed.gen, dut.u_feed.issued[0], dut.u_feed.issued[1], reqs, q_rd, q_wr, dut.u_feed.rq_n);
        $finish;
    end
endmodule
`default_nettype wire
