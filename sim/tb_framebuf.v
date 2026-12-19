// -----------------------------------------------------------------------------
// tb_framebuf: framebuf (fb_writer + async FIFOs + ddr_port) + fb_reader with a
// behavioural MIG native-port model (as in tb_ddr3_memtest: random app_rdy /
// app_wdf_rdy, in-order reads after 10..41 cycles), 64x32 frames,
// clk 125 MHz, ui_clk 100 MHz.
//
// Input: YUYV frames with gaps inside and between lines; frame 3 is cut short
// by an early tuser. Output: random m_tready; held off while frames 4-6
// arrive, so the reader sits on one buffer and frames must be skipped.
// Checks:
//   * every output frame is a complete input frame (tuser / tlast in place),
//     frames come out in order, the cut frame never appears, frames are
//     skipped while the output is held off, the newest comes out last
//   * Y exact; C = rounded average of the line pair (4:2:0, repeated)
//   * native-interface protocol, no dropped words, frame counters
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_framebuf;
    localparam integer W = 64, H = 32, LINE_LOG2 = 7, BUF_LOG2 = 13;
    localparam integer WORDS = 3 << (BUF_LOG2 - 4);
    localparam integer NF = 8;                        // frames sent
    localparam integer CUT = 3;                       // this one is cut short

    reg clk = 0, ui_clk = 0, rst = 1, ui_rst = 1, calib = 0;
    always #4 clk = ~clk;
    always #5 ui_clk = ~ui_clk;

    reg  [15:0] s_tdata = 0;
    reg         s_tvalid = 0, s_tuser = 0, s_tlast = 0;
    wire [15:0] m_tdata;
    wire        m_tvalid, m_tlast, m_tuser;
    reg         m_tready = 0;
    wire [15:0] frames_w, frames_r;
    wire [31:0] dropped;

    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en, app_wdf_wren, app_wdf_end;
    wire [127:0] app_wdf_data;
    wire [15:0]  app_wdf_mask;
    reg          app_rdy = 0, app_wdf_rdy = 0;
    reg  [127:0] app_rd_data = 0;
    reg          app_rd_data_valid = 0;

    wire [1:0]   done_buf, rd_buf;
    wire         done_toggle, q_valid, r_valid, r_pop;
    wire [23:0]  q_addr;
    wire [127:0] r_data;
    framebuf #(.IMG_W(W), .IMG_H(H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2)) dut (
        .clk(clk), .rst(rst),
        .s_tdata(s_tdata), .s_tvalid(s_tvalid), .s_tuser(s_tuser), .s_tlast(s_tlast),
        .frames_w(frames_w), .dropped(dropped),
        .rclk(clk), .rrst(rst),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid), .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
        .rw_data(152'd0), .rw_valid(1'b0), .rw_full(),
        .ui_clk(ui_clk), .ui_rst(ui_rst), .calib_done(calib),
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
        .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
        .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid)
    );
    fb_reader #(.IMG_W(W), .IMG_H(H), .LINE_LOG2(LINE_LOG2), .BUF_LOG2(BUF_LOG2)) u_rd (
        .clk(clk), .rst(rst),
        .done_buf(done_buf), .done_toggle(done_toggle), .rd_buf(rd_buf),
        .q_addr(q_addr), .q_valid(q_valid),
        .r_data(r_data), .r_valid(r_valid), .r_pop(r_pop),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tready(m_tready),
        .m_tlast(m_tlast), .m_tuser(m_tuser), .frames(frames_r)
    );

    // ---------------- picture
    function [7:0] ypix(input integer x, input integer y, input integer f);
        ypix = (x + 3 * y + 17 * f) & 255;
    endfunction
    function [7:0] cpix(input integer x, input integer y, input integer f);
        cpix = (x * 7 + y * 13 + f * 29 + 5 + ((x * y) >> 3)) & 255;
    endfunction
    function [7:0] cexp(input integer x, input integer y, input integer f);
        cexp = (cpix(x, y & ~1, f) + cpix(x, y | 1, f) + 1) >> 1;
    endfunction

    // ---------------- MIG model
    reg [127:0] mem [0:WORDS-1];
    integer writes = 0, reads = 0, proto_err = 0;
    reg [127:0] q_data [0:1023];
    integer     q_time [0:1023];
    integer     q_wr = 0, q_rd = 0, now = 0, seed = 11;
    reg [127:0] d_data [0:15];
    integer     d_wr = 0, d_rd = 0;

    always @(posedge ui_clk) begin
        now <= now + 1;
        app_rdy     <= ($random(seed) & 7) != 0;
        app_wdf_rdy <= ($random(seed) & 3) != 0;
        app_rd_data_valid <= 1'b0;
        if (app_wdf_wren && app_wdf_rdy) begin
            if (!app_wdf_end || app_wdf_mask != 0) proto_err = proto_err + 1;
            d_data[d_wr & 15] = app_wdf_data;
            d_wr = d_wr + 1;
        end
        if (app_en && app_rdy) begin
            if (app_addr[2:0] != 3'b000 || app_addr >= (WORDS << 3)) proto_err = proto_err + 1;
            if (app_cmd == 3'd0) begin
                if (d_rd == d_wr) proto_err = proto_err + 1;
                else begin
                    mem[app_addr >> 3] = d_data[d_rd & 15];
                    d_rd = d_rd + 1;
                    writes = writes + 1;
                end
            end else if (app_cmd == 3'd1) begin
                q_data[q_wr & 1023] = mem[app_addr >> 3];
                q_time[q_wr & 1023] = now + 10 + ($random(seed) & 31);
                q_wr = q_wr + 1;
            end else proto_err = proto_err + 1;
        end
        if (q_rd != q_wr && q_time[q_rd & 1023] <= now && ($random(seed) & 3) != 0) begin
            app_rd_data       <= q_data[q_rd & 1023];
            app_rd_data_valid <= 1'b1;
            q_rd = q_rd + 1;
            reads = reads + 1;
        end
    end

    // ---------------- source
    integer sseed = 3;
    task send_frame(input integer f, input integer lines);
        integer x, y;
        begin
            for (y = 0; y < lines; y = y + 1) begin
                for (x = 0; x < W; x = x + 1) begin
                    while (($random(sseed) & 3) == 0) begin   // gaps inside a line
                        s_tvalid <= 1'b0;
                        @(posedge clk);
                    end
                    s_tdata  <= {cpix(x, y, f), ypix(x, y, f)};
                    s_tvalid <= 1'b1;
                    s_tuser  <= (x == 0 && y == 0);
                    s_tlast  <= (x == W - 1);
                    @(posedge clk);
                end
                s_tvalid <= 1'b0; s_tuser <= 1'b0; s_tlast <= 1'b0;
                repeat (20) @(posedge clk);                   // line blanking
            end
        end
    endtask

    // ---------------- sink
    integer oseed = 5, ox = 0, oy = 0, of = -1, last_f = -1, nout = 0, perr = 0, ferr = 0;
    reg stall = 0;
    always @(posedge clk) m_tready <= !stall && ($random(oseed) & 3) != 0;
    always @(posedge clk) if (m_tvalid && m_tready) begin
        if (m_tuser) begin
            if (ox != 0 || oy != 0) ferr = ferr + 1;          // previous frame incomplete
            of = (m_tdata[7:0] / 17);
            ox = 0; oy = 0;
        end else if (of < 0) ferr = ferr + 1;
        if (of >= 0) begin
            if (m_tdata[7:0] != ypix(ox, oy, of) || m_tdata[15:8] != cexp(ox, oy, of)) begin
                if (perr < 5) $display("  pixel (%0d,%0d) frame %0d: got %h, expected %h%h",
                                       ox, oy, of, m_tdata, cexp(ox, oy, of), ypix(ox, oy, of));
                perr = perr + 1;
            end
            if (m_tlast != (ox == W - 1)) ferr = ferr + 1;
            if (ox == W - 1) begin
                ox = 0;
                if (oy == H - 1) begin
                    oy = 0;
                    $display("  frame %0d out", of);
                    if (of <= last_f || of == CUT) ferr = ferr + 1;
                    last_f = of; nout = nout + 1;
                end else oy = oy + 1;
            end else ox = ox + 1;
        end
    end

    integer errors_tb = 0;
    task check(input ok, input [8*56-1:0] what);
        if (ok) $display("  ok   %0s", what);
        else begin $display("  FAIL %0s", what); errors_tb = errors_tb + 1; end
    endtask

    integer f;
    initial begin
        repeat (10) @(posedge clk);
        rst = 0; ui_rst = 0;
        repeat (20) @(posedge ui_clk);
        calib = 1;
        repeat (20) @(posedge clk);
        for (f = 0; f < NF; f = f + 1) begin
            if (f == 4) stall = 1;
            send_frame(f, f == CUT ? H / 2 : H);
            if (f == 6) stall = 0;
            repeat (200) @(posedge clk);                       // vertical blanking
        end
        repeat (20000) @(posedge clk);
        $display("  written %0d, read %0d frames; %0d frames checked; %0d words written, %0d read",
                 frames_w, frames_r, nout, writes, reads);
        check(perr == 0, "pixels: Y exact, C = 4:2:0 average");
        check(ferr == 0, "frames complete, in order, cut frame skipped");
        check(frames_w == NF - 1, "every complete frame written");
        check(nout == frames_r && nout < NF - 1 && last_f == NF - 1, "frames skipped while held off, newest last");
        check(dropped == 0, "no dropped words");
        check(proto_err == 0 && d_wr == d_rd, "native-interface protocol");
        check(writes == (NF - 1) * (H * W / 16 + H / 2 * W / 16) + (H / 2) * W / 16 + (H / 4) * W / 16,
              "word count (Y + 4:2:0 chroma)");
        if (errors_tb == 0) $display("TEST PASSED: tb_framebuf");
        else                $display("TEST FAILED: tb_framebuf, %0d errors", errors_tb);
        $finish;
    end
    initial begin
        #20_000_000;
        $display("TEST FAILED: tb_framebuf, timeout");
        $finish;
    end
endmodule
`default_nettype wire
