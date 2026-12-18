// -----------------------------------------------------------------------------
// telemetry: builds the 80-byte status record that udp_mjpeg_streamer sends to
// its own UDP port (HDMI2UDP_TELEMETRY_PORT) every PERIOD_CYC clocks.
// PC side: scripts/telemetry.py (same table), scripts/dashboard.py.
//
// Record, big-endian, byte offset first on the wire:
//   0  "H2UT"                     4  version (2; version 1 = bytes 0-63 only)
//   5  flags: 7 packet-buffer overflow  6 video-FIFO overflow  5 VSync pol.
//             4 HSync polarity  3 timing OK  2 VSync seen  1 video present
//             0 TMDS clock locked; while this is 0, bytes 7, 16 and 22-53 are 0
//   6  DIP switches (bit n = DIP n+1, 1 = ON)     7 align error {0, ch2..ch0}
//   8  uptime, s (32)            12 record number (32)
//  16  fps in    17 JPEG fps out   18 peak packet buffer, KB    19 reserved
//  20  die temperature, XADC code (12 bits: C = code*503.975/4096 - 273.15)
//  22  pixel clock, 10 kHz
//  24  h_active  26 h_total  28 h_sync  30 v_active  32 v_total  34 v_sync
//  36  lines/s with a wrong width
//  38  TMDS link errors/s ch0 (blue), 40 ch1 (green), 42 ch2 (red)
//  44  TMDS encoder-rule violations/s ch0, 46 ch1, 48 ch2
//  50  eye width in IDELAY taps ch0, 51 ch1, 52 ch2     53 reserved
//  54  TMDS lock losses          56 reserved
//  58  broken JPEG frames: encoder output     60 bytes sent to Ethernet
//  62  JPEG frames sent (16, wraps)
//  64  DDR3: bit 0 calibrated, bits 2:1 memory test phase (0 wait, 1 write,
//       2 read), bit 7 errors seen                 65 reserved
//  66  DDR3 test passes (16, wraps)   68 DDR3 words read back wrong (32)
//  72  DDR3 last pass, ui_clk (100 MHz) cycles (32): write + read of 256 MB
//  76  reserved (32)
// Counters are cumulative since reset unless marked "/s".
// -----------------------------------------------------------------------------
`default_nettype none
module telemetry #(
    parameter integer CLK_HZ     = 125_000_000,
    parameter integer PERIOD_CYC = CLK_HZ / 2
) (
    input  wire         clk,
    input  wire         rst,
    input  wire [247:0] mon,          // hdmi_monitor "tlm" bus, already in clk
    input  wire [49:0]  enc_diag,     // {p_ovf, v_ovf, peak_kb, fps_enc, brk_pkt, brk_enc}
    input  wire [7:0]   dip,          // synchronous
    input  wire [11:0]  temp_code,
    input  wire [15:0]  frames_sent,
    input  wire [82:0]  ddr,          // {calibrated, phase[1:0], passes[15:0], errors[31:0], pass_cyc[31:0]}
    output reg          req  = 1'b0,  // record ready; held until ack
    output reg  [639:0] data = 640'd0,
    input  wire         ack
);
    // mon: {locked, present, saw_vsync, timing_ok, hs_pol, vs_pol}, lock_loss,
    //      strict{2,1,0}, align_err, eye{2,1,0}, link{2,1,0}, line_err, fps,
    //      pclk, h_active, h_total, h_sync, v_active, v_total, v_sync
    wire        locked, present, saw_vsync, timing_ok, hs_pol, vs_pol;
    wire [15:0] lock_loss, str2, str1, str0, lnk2, lnk1, lnk0, line_err, pclk;
    wire [2:0]  aerr;
    wire [4:0]  eye2, eye1, eye0;
    wire [7:0]  fps;
    wire [11:0] h_active, h_total, h_sync, v_active, v_total, v_sync;
    assign {locked, present, saw_vsync, timing_ok, hs_pol, vs_pol, lock_loss,
            str2, str1, str0, aerr, eye2, eye1, eye0, lnk2, lnk1, lnk0, line_err,
            fps, pclk, h_active, h_total, h_sync, v_active, v_total, v_sync} = mon;

    localparam integer PW = $clog2(PERIOD_CYC);
    localparam integer SW = $clog2(CLK_HZ);
    reg [PW-1:0] per = {PW{1'b0}};
    reg [SW-1:0] sec = {SW{1'b0}};
    reg [31:0]   uptime = 32'd0, num = 32'd0;

    always @(posedge clk) begin
        if (rst) begin
            per <= {PW{1'b0}}; sec <= {SW{1'b0}};
            uptime <= 32'd0; num <= 32'd0; req <= 1'b0;
        end else begin
            if (sec == CLK_HZ - 1) begin
                sec    <= {SW{1'b0}};
                uptime <= uptime + 1'b1;
            end else
                sec <= sec + 1'b1;

            if (ack) req <= 1'b0;
            if (per == PERIOD_CYC - 1) begin
                per <= {PW{1'b0}};
                if (!req) begin              // never change data under the reader
                    req  <= 1'b1;
                    num  <= num + 1'b1;
                    data <= {
                        "H2UT", 8'd2,
                        enc_diag[49], enc_diag[48], vs_pol, hs_pol,
                        timing_ok, saw_vsync, present, locked,
                        dip, 5'd0, aerr,
                        uptime, num,
                        fps, enc_diag[39:32], enc_diag[47:40], 8'd0,
                        4'd0, temp_code, pclk,
                        4'd0, h_active, 4'd0, h_total, 4'd0, h_sync,
                        4'd0, v_active, 4'd0, v_total, 4'd0, v_sync,
                        line_err, lnk0, lnk1, lnk2, str0, str1, str2,
                        3'd0, eye0, 3'd0, eye1, 3'd0, eye2, 8'd0,
                        lock_loss, 16'd0,
                        enc_diag[15:0], enc_diag[31:16], frames_sent,
                        |ddr[63:32], 4'd0, ddr[81:80], ddr[82], 8'd0,
                        ddr[79:64], ddr[63:32], ddr[31:0], 32'd0};
                end
            end else
                per <= per + 1'b1;
        end
    end
endmodule
`default_nettype wire
