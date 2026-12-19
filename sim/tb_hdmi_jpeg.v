// -----------------------------------------------------------------------------
// tb_hdmi_jpeg: live path end to end, small frame (128x16, colour bars):
//   video_timing_gen (25 MHz pixel clock) -> video_to_axis (async FIFO)
//   -> mjpeg_encoder (mjpegZero, 125 MHz) -> jpeg_packetizer
//   -> udp_mjpeg_streamer (live) -> GMII bytes
// Every Ethernet frame is checked (preamble, IPv4 checksum, FCS) and written
// to hdmi_jpeg.pcap; scripts/check_jpeg_pcap.py then decodes the JPEGs and
// compares their colours with the bars (sim.sh runs it automatically).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_hdmi_jpeg;
    localparam integer W = 128, H = 16, N_FRAMES = 4;

    reg pclk = 0, clk = 0;
    always #20.0 pclk = ~pclk;   // 25 MHz pixel clock
    always #4.0  clk  = ~clk;    // 125 MHz
    reg prst = 1, rst = 1;

    wire        de, hs, vs;
    wire [23:0] rgb;
    video_timing_gen #(.H_ACTIVE(W), .H_FP(8), .H_SYNC(8), .H_BP(24),
                       .V_ACTIVE(H), .V_FP(2), .V_SYNC(2), .V_BP(4))
        u_gen (.clk(pclk), .rst(prst), .de(de), .hs(hs), .vs(vs), .x_o(), .y_o(), .rgb(rgb));

    wire [23:0] v_tdata; wire v_tvalid, v_tready, v_tlast, v_tuser, v_ovf;
    video_to_axis #(.IMG_W(W), .IMG_H(H), .GAP_CYC(300)) u_v2a (
        .pix_clk(pclk), .pix_rst(prst), .enable(1'b1), .de(de), .rgb(rgb), .overflow(v_ovf),
        .axis_clk(clk), .axis_rst(rst), .m_tdata(v_tdata), .m_tvalid(v_tvalid),
        .m_tready(v_tready), .m_tlast(v_tlast), .m_tuser(v_tuser));

    wire [7:0] j_tdata; wire j_tvalid, j_tlast, enc_en;
    mjpeg_encoder #(.IMG_W(W), .IMG_H(H), .QUALITY(90)) u_enc (
        .clk(clk), .rst(rst), .s_tdata(v_tdata), .s_tvalid(v_tvalid), .s_tready(v_tready),
        .s_tlast(v_tlast), .s_tuser(v_tuser), .m_tdata(j_tdata), .m_tvalid(j_tvalid),
        .m_tlast(j_tlast), .enabled(enc_en));

    wire pk_valid, pk_last, pk_pop, pb_pop, p_ovf; wire [10:0] pk_len; wire [7:0] pb_data;
    jpeg_packetizer #(.MAX_PAYLOAD(1400), .BYTE_AW(12)) u_pkt (
        .clk(clk), .rst(rst), .s_tdata(j_tdata), .s_tvalid(j_tvalid), .s_tlast(j_tlast),
        .pk_valid(pk_valid), .pk_len(pk_len), .pk_last(pk_last), .pk_pop(pk_pop),
        .pb_data(pb_data), .pb_pop(pb_pop), .overflow(p_ovf));

    wire [7:0] txd; wire tx_en; wire [15:0] frames_sent;
    udp_mjpeg_streamer #(.MEM_FILE("test_mjpeg.mem"), .IDX_FILE("test_mjpeg_idx.mem")) u_tx (
        .tlm_req(1'b0), .tlm_data(512'd0), .tlm_ack(),
        .clk(clk), .rst(rst), .enable(1'b1), .alt_rate(1'b0), .live(1'b1),
        .pk_valid(pk_valid), .pk_len(pk_len), .pk_last(pk_last), .pk_pop(pk_pop),
        .pb_data(pb_data), .pb_pop(pb_pop), .txd(txd), .tx_en(tx_en), .frames_sent(frames_sent));

    // ---------------------------------------------------------- GMII capture
    reg [7:0] pkt [0:2047];
    integer n = 0, packets = 0, errors = 0, jpeg_bytes = 0, fd;

    function [31:0] crc_bitwise(input integer len);
        integer i, b; reg [31:0] c; reg fb; begin
            c = 32'hFFFFFFFF;
            for (i = 8; i < len; i = i + 1)
                for (b = 0; b < 8; b = b + 1) begin
                    fb = c[0] ^ pkt[i][b]; c = {1'b0, c[31:1]}; if (fb) c = c ^ 32'hEDB88320;
                end
            crc_bitwise = ~c;
        end
    endfunction

    task le32(input [31:0] v); $fwrite(fd, "%c%c%c%c", v[7:0], v[15:8], v[23:16], v[31:24]); endtask

    task check_packet;
        integer i, sum; begin
            if (pkt[7] !== 8'hD5) begin errors = errors + 1; $display("ERROR SFD"); end
            sum = 0;
            for (i = 22; i < 42; i = i + 2) sum = sum + {pkt[i], pkt[i+1]};
            sum = (sum & 16'hFFFF) + (sum >> 16); sum = (sum & 16'hFFFF) + (sum >> 16);
            if (sum !== 16'hFFFF) begin errors = errors + 1; $display("ERROR IP checksum"); end
            if ({pkt[n-1], pkt[n-2], pkt[n-3], pkt[n-4]} !== crc_bitwise(n - 4)) begin
                errors = errors + 1; $display("ERROR FCS");
            end
            if ({pkt[46], pkt[47]} - 8 + 54 !== n) begin errors = errors + 1; $display("ERROR length"); end
            jpeg_bytes = jpeg_bytes + n - 54;
            le32(0); le32(packets); le32(n - 12); le32(n - 12);
            for (i = 8; i < n - 4; i = i + 1) $fwrite(fd, "%c", pkt[i]);
            packets = packets + 1;
        end
    endtask

    always @(posedge clk) begin
        if (tx_en) begin pkt[n] = txd; n = n + 1; end
        else if (n > 0) begin check_packet; n = 0; end
    end

    initial begin
        fd = $fopen("hdmi_jpeg.pcap", "wb");
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'hd4, 8'hc3, 8'hb2, 8'ha1, 8'h02, 8'h00, 8'h04, 8'h00);
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'hff, 8'hff, 8'h00, 8'h00, 8'h01, 8'h00, 8'h00, 8'h00);
        repeat (10) @(posedge pclk);
        @(negedge pclk) prst = 0;
        repeat (10) @(posedge clk);
        @(negedge clk) rst = 0;
        wait (frames_sent == N_FRAMES);
        repeat (200) @(posedge clk);
        $fclose(fd);
        $display("   encoder enabled=%b, %0d packets, %0d JPEG frames, %0d bytes/frame avg",
                 enc_en, packets, frames_sent, jpeg_bytes / N_FRAMES);
        if (v_ovf || p_ovf) begin errors = errors + 1; $display("ERROR FIFO overflow v=%b p=%b", v_ovf, p_ovf); end
        if (errors == 0) $display("TEST PASSED: tb_hdmi_jpeg (Ethernet framing; JPEG content checked by check_jpeg_pcap.py)");
        else             $display("TEST FAILED: tb_hdmi_jpeg, %0d errors", errors);
        $finish;
    end
    initial begin #20_000_000; $display("TEST FAILED: tb_hdmi_jpeg timeout (%0d frames)", frames_sent); $finish; end
endmodule
`default_nettype wire
