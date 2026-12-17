// -----------------------------------------------------------------------------
// tb_udp_mjpeg: udp_mjpeg_streamer + rgmii_tx (real ODDR models), with a
// PHY-like receiver that samples TXD/TX_CTL on the edges of the forwarded,
// 90-degree shifted TXC (low nibble on rising, high nibble on falling edge).
// Every packet is checked: preamble/SFD, MACs, EtherType, IPv4 header fields
// and checksum, UDP ports/length, FCS (independent bit-serial CRC-32). The
// payload stream must equal the JPEG frames from the ROM file, in order,
// wrapping around after the last frame. Packets are written to
// udp_mjpeg.pcap (no preamble/FCS) for scripts/check_pcap.py / Wireshark.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_udp_mjpeg;
    localparam integer N_FRAMES = 5, ROM_DEPTH = 131072, MAXP = 1400, REP = 2;
    localparam integer PER = 30_000, ALT_PER = 50_000;   // > one frame's wire time (~23k)
    localparam [47:0] SRC_MAC = 48'h02_00_00_00_00_01, DST_MAC = 48'hFF_FF_FF_FF_FF_FF;
    localparam [31:0] SRC_IP = 32'hC0A80180, DST_IP = 32'hFFFFFFFF;

    reg clk = 0, clk90 = 0;
    always #4.0 clk = ~clk;                         // 125 MHz
    initial begin #2.0; forever #4.0 clk90 = ~clk90; end   // +90 deg
    reg rst = 1, alt = 0;

    wire [7:0] txd;
    wire       tx_en;
    wire [15:0] frames_sent;
    udp_mjpeg_streamer #(
        .MEM_FILE("test_mjpeg.mem"), .IDX_FILE("test_mjpeg_idx.mem"),
        .N_FRAMES(N_FRAMES), .ROM_DEPTH(ROM_DEPTH),
        .FRAME_PERIOD_CYC(PER), .FRAME_REPEAT(REP), .ALT_PERIOD_CYC(ALT_PER), .ALT_REPEAT(REP),
        .MAX_PAYLOAD(MAXP),
        .SRC_MAC(SRC_MAC), .DST_MAC(DST_MAC), .SRC_IP(SRC_IP), .DST_IP(DST_IP)
    ) dut (.tlm_req(1'b0), .tlm_data(512'd0), .tlm_ack(),
        .clk(clk), .rst(rst), .enable(1'b1), .alt_rate(alt), .live(1'b0),
           .pk_valid(1'b0), .pk_len(11'd0), .pk_last(1'b0), .pk_pop(),
           .pb_data(8'd0), .pb_pop(), .txd(txd), .tx_en(tx_en),
           .frames_sent(frames_sent));

    wire       txc, tx_ctl;
    wire [3:0] rgmii_d;
    rgmii_tx u_phy_if (.clk(clk), .clk_txc(clk90), .txd(txd), .tx_en(tx_en),
                       .rgmii_txc(txc), .rgmii_txd(rgmii_d), .rgmii_tx_ctl(tx_ctl));

    reg [7:0] pkt [0:2047];                         // received frame (incl. preamble)

    // ---------------------------------------------------------- reference data
    reg [7:0]  rom [0:ROM_DEPTH-1];
    reg [19:0] idx [0:2*N_FRAMES-1];
    initial begin
        $readmemh("test_mjpeg.mem", rom);
        $readmemh("test_mjpeg_idx.mem", idx);
    end

    function [31:0] crc_bitwise(input integer n);   // over pkt[8 .. n-1]
        integer i, b; reg [31:0] c; reg fb; begin
            c = 32'hFFFFFFFF;
            for (i = 8; i < n; i = i + 1)
                for (b = 0; b < 8; b = b + 1) begin
                    fb = c[0] ^ pkt[i][b];
                    c  = {1'b0, c[31:1]};
                    if (fb) c = c ^ 32'hEDB88320;
                end
            crc_bitwise = ~c;
        end
    endfunction

    // ---------------------------------------------------------- PHY receiver
    integer   n = 0, errors = 0, packets = 0, frames_ok = 0;
    integer   exp_frame = 0, exp_pos = 0, exp_rep = 0;
    reg [3:0] lo;
    reg       ctl_r, in_pkt = 0;
    integer   fd;

    initial begin
        fd = $fopen("udp_mjpeg.pcap", "wb");
        // pcap global header (little endian), linktype 1 = Ethernet
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'hd4, 8'hc3, 8'hb2, 8'ha1, 8'h02, 8'h00, 8'h04, 8'h00);
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
        $fwrite(fd, "%c%c%c%c%c%c%c%c", 8'hff, 8'hff, 8'h00, 8'h00, 8'h01, 8'h00, 8'h00, 8'h00);
    end

    task le32(input [31:0] v);
        $fwrite(fd, "%c%c%c%c", v[7:0], v[15:8], v[23:16], v[31:24]);
    endtask

    task fail(input [8*48-1:0] what);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("ERROR pkt %0d: %0s", packets, what);
        end
    endtask

    task check_packet;
        integer i, plen, sum; reg [31:0] fcs;
        begin
            for (i = 0; i < 7; i = i + 1) if (pkt[i] !== 8'h55) fail("preamble");
            if (pkt[7] !== 8'hD5) fail("SFD");
            for (i = 0; i < 6; i = i + 1) begin
                if (pkt[8+i]  !== DST_MAC[47-8*i -: 8]) fail("dst MAC");
                if (pkt[14+i] !== SRC_MAC[47-8*i -: 8]) fail("src MAC");
            end
            if ({pkt[20], pkt[21]} !== 16'h0800) fail("EtherType");
            if (pkt[22] !== 8'h45 || pkt[31] !== 8'h11) fail("IP version/proto");
            sum = 0;
            for (i = 22; i < 42; i = i + 2) sum = sum + {pkt[i], pkt[i+1]};
            sum = (sum & 16'hFFFF) + (sum >> 16);
            sum = (sum & 16'hFFFF) + (sum >> 16);
            if (sum !== 16'hFFFF) fail("IP header checksum");
            if ({pkt[34], pkt[35], pkt[36], pkt[37]} !== SRC_IP) fail("src IP");
            if ({pkt[38], pkt[39], pkt[40], pkt[41]} !== DST_IP) fail("dst IP");
            plen = {pkt[46], pkt[47]} - 8;
            if ({pkt[24], pkt[25]} !== plen + 28) fail("IP total length");
            if ({pkt[42], pkt[43]} !== 16'd5000 || {pkt[44], pkt[45]} !== 16'd5000) fail("UDP ports");
            if (n !== 50 + plen + 4) fail("frame length");
            if (plen > MAXP || plen < 1) fail("payload size");
            fcs = crc_bitwise(n - 4);
            if ({pkt[n-1], pkt[n-2], pkt[n-3], pkt[n-4]} !== fcs) fail("FCS");
            // payload == next bytes of the expected JPEG frame
            for (i = 0; i < plen; i = i + 1) begin
                if (pkt[50+i] !== rom[idx[2*exp_frame] + exp_pos]) fail("payload byte");
                exp_pos = exp_pos + 1;
                if (exp_pos == idx[2*exp_frame+1]) begin
                    frames_ok = frames_ok + 1;
                    exp_pos   = 0;
                    exp_rep   = exp_rep + 1;
                    if (exp_rep == REP) begin
                        exp_rep   = 0;
                        exp_frame = (exp_frame + 1) % N_FRAMES;
                    end
                    if (i != plen - 1) fail("frame end not at packet end");
                end
            end
            // pcap record: Ethernet frame without preamble/SFD and FCS
            le32(packets / 1000); le32((packets % 1000) * 1000); le32(n - 12); le32(n - 12);
            for (i = 8; i < n - 4; i = i + 1) $fwrite(fd, "%c", pkt[i]);
            packets = packets + 1;
        end
    endtask

    always @(posedge txc) begin
        lo    <= rgmii_d;
        ctl_r <= tx_ctl;
    end
    always @(negedge txc) begin
        if (ctl_r && tx_ctl) begin
            pkt[n] = {rgmii_d, lo};
            n = n + 1;
            in_pkt = 1;
        end else if (in_pkt) begin
            check_packet;
            n = 0;
            in_pkt = 0;
        end
    end

    // time between two frame completions must equal the selected period
    task measure_period(input integer exp_cyc, input [8*9-1:0] what);
        realtime t0, t1; integer got; begin
            @(frames_sent); @(frames_sent);
            t0 = $realtime;
            @(frames_sent);
            t1 = $realtime;
            got = (t1 - t0) / 8.0;      // real -> integer rounds
            if (got != exp_cyc) begin
                errors = errors + 1;
                $display("ERROR  %0s: frame period %0d cycles, expected %0d", what, got, exp_cyc);
            end else
                $display("  ok   %0s: frame period %0d cycles", what, got);
        end
    endtask

    initial begin
        repeat (20) @(posedge clk);
        @(negedge clk) rst = 0;
        wait (frames_ok == N_FRAMES * REP + 1);     // all frames (repeated) + wrap-around
        repeat (100) @(posedge clk);
        $fclose(fd);
        $display("   %0d packets, %0d complete frames, frames_sent=%0d", packets, frames_ok, frames_sent);
        // frame period follows the rate select
        measure_period(PER,     "main rate");
        alt = 1;
        @(posedge frames_sent[0] or negedge frames_sent[0]);   // let the switch settle
        measure_period(ALT_PER, "alt rate ");
        alt = 0;
        if (errors == 0) $display("TEST PASSED: tb_udp_mjpeg");
        else             $display("TEST FAILED: tb_udp_mjpeg, %0d errors", errors);
        $finish;
    end
    initial begin #40_000_000; $display("TEST FAILED: tb_udp_mjpeg timeout (%0d frames)", frames_ok); $finish; end
endmodule
`default_nettype wire
