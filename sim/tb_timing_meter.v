// -----------------------------------------------------------------------------
// tb_timing_meter: drives timing_meter with video_timing_gen and checks every
// measured value, the gated fps / pixel-clock counters, sync polarity
// detection and loss-of-signal detection.
//
//   case A: CEA 1280x720p60 @ 74.25 MHz, positive syncs (the real target)
//   case B: small 64x16 raster @ 25 MHz, negative syncs (polarity detection)
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module meter_harness #(
    parameter integer H_ACTIVE = 1280, H_FP = 110, H_SYNC = 40, H_BP = 220,
    parameter integer V_ACTIVE = 720,  V_FP = 5,   V_SYNC = 5,  V_BP = 20,
    parameter [0:0]   H_POL = 1'b1, V_POL = 1'b1,
    parameter real    PCLK_MHZ     = 74.25,
    parameter real    FPS_GATE_NS  = 50_000_000.0,   // gate window, ns
    parameter real    PCLK_GATE_NS = 100_000.0,      // 100 us -> 10 kHz units
    parameter integer TIMEOUT_CYC  = 2_000_000,
    parameter integer WAIT_FRAMES  = 3
) (
    output reg     done = 1'b0,
    output reg [31:0] errors
);
    localparam integer H_TOTAL = H_ACTIVE + H_FP + H_SYNC + H_BP;
    localparam integer V_TOTAL = V_ACTIVE + V_FP + V_SYNC + V_BP;
    localparam real    HALF_NS = 500.0 / PCLK_MHZ;

    reg clk = 1'b0, rst = 1'b1, gen_rst = 1'b1;
    always #(HALF_NS) clk = ~clk;

    // asynchronous measurement gates (stand-in for the sys-clock domain)
    reg gf = 1'b0, gp = 1'b0;
    always #(FPS_GATE_NS)  gf = ~gf;
    always #(PCLK_GATE_NS) gp = ~gp;

    wire de_gen, hs_gen, vs_gen;
    reg  sglitch = 1'b0;
    wire hs = hs_gen ^ sglitch;   // one-pixel HSync / VSync flips
    wire vs = vs_gen ^ sglitch;
    // TMDS bit-error model: a corrupted control token makes dvi2rgb report a
    // one-pixel DE pulse. Inject it 5 pixels into the HSync pulse.
    reg  glitch_en = 1'b0;
    integer glitches_left = 0;
    integer hs_run = 0;
    reg  glitch = 1'b0;
    reg  line_glitched = 1'b0;
    reg  had_de = 1'b0;    // only glitch lines that carry active video
    always @(posedge clk) begin
        hs_run <= (hs_gen == H_POL) ? hs_run + 1 : 0;
        if (de_gen)       had_de <= 1'b1;
        else if (hs_run == 6) had_de <= 1'b0;
        glitch  <= 1'b0;
        sglitch <= 1'b0;
        if (glitch_en && glitches_left > 0 && had_de && hs_gen == H_POL && hs_run == 5) begin
            glitch        <= 1'b1;
            line_glitched <= 1'b1;
            glitches_left <= glitches_left - 1;
        end
        if (line_glitched && hs_gen == H_POL && hs_run == 8) begin
            sglitch       <= 1'b1;
            line_glitched <= 1'b0;
        end
    end
    wire de = de_gen | glitch;

    video_timing_gen #(
        .H_ACTIVE(H_ACTIVE), .H_FP(H_FP), .H_SYNC(H_SYNC), .H_BP(H_BP),
        .V_ACTIVE(V_ACTIVE), .V_FP(V_FP), .V_SYNC(V_SYNC), .V_BP(V_BP),
        .H_POL(H_POL), .V_POL(V_POL)
    ) u_gen (
        .clk(clk), .rst(gen_rst), .de(de_gen), .hs(hs_gen), .vs(vs_gen),
        .x_o(), .y_o(), .rgb()
    );

    wire [11:0] h_active, h_total, h_sync, v_active, v_total, v_sync;
    wire [7:0]  fps;
    wire [15:0] pclk_cnt, err_cnt;
    wire        hs_pol, vs_pol, present, saw_vsync, frame_tick;

    timing_meter #(.TIMEOUT_CYC(TIMEOUT_CYC)) dut (
        .clk(clk), .rst(rst), .de(de), .hs(hs), .vs(vs),
        .gate_fps_tgl(gf), .gate_pclk_tgl(gp),
        .h_active(h_active), .h_total(h_total), .h_sync(h_sync),
        .v_active(v_active), .v_total(v_total), .v_sync(v_sync),
        .hs_pol(hs_pol), .vs_pol(vs_pol), .fps(fps), .pclk_cnt(pclk_cnt), .err_cnt(err_cnt),
        .present(present), .saw_vsync(saw_vsync), .frame_tick(frame_tick)
    );

    initial errors = 0;

    task check(input [8*16-1:0] name, input integer got, input integer exp_lo, input integer exp_hi);
        begin
            if (got < exp_lo || got > exp_hi) begin
                errors = errors + 1;
                $display("ERROR %m %0s = %0d, expected %0d..%0d", name, got, exp_lo, exp_hi);
            end else begin
                $display("  ok  %0s = %0d", name, got);
            end
        end
    endtask

    real    fps_exp, pclk_exp;
    integer i;

    initial begin
        fps_exp  = FPS_GATE_NS * 1.0e-9 * PCLK_MHZ * 1.0e6 / (H_TOTAL * V_TOTAL);
        pclk_exp = PCLK_GATE_NS * 1.0e-3 * PCLK_MHZ;           // clocks in window

        repeat (20) @(posedge clk);
        rst = 1'b0;
        repeat (20) @(posedge clk);
        gen_rst = 1'b0;

        // --- per-frame values ---
        wait (present === 1'b1);
        for (i = 0; i < WAIT_FRAMES; i = i + 1) @(posedge frame_tick);
        @(posedge clk);
        $display("%m: frame measurements (%0dx%0d)", H_ACTIVE, V_ACTIVE);
        check("h_active",  h_active, H_ACTIVE, H_ACTIVE);
        check("h_total",   h_total,  H_TOTAL,  H_TOTAL);
        check("h_sync",    h_sync,   H_SYNC,   H_SYNC);
        check("v_active",  v_active, V_ACTIVE, V_ACTIVE);
        check("v_total",   v_total,  V_TOTAL,  V_TOTAL);
        check("v_sync",    v_sync,   V_SYNC,   V_SYNC);
        check("hs_pol",    hs_pol,   H_POL,    H_POL);
        check("vs_pol",    vs_pol,   V_POL,    V_POL);
        check("saw_vsync", saw_vsync, 1, 1);

        // --- gated counters: video has run for >= 1 full window after 2 edges ---
        @(posedge gf or negedge gf);
        @(posedge gf or negedge gf);
        repeat (10) @(posedge clk);
        check("fps", fps, $rtoi(fps_exp), $rtoi(fps_exp + 0.999999));
        check("pclk_cnt", pclk_cnt, $rtoi(pclk_exp) - 2, $rtoi(pclk_exp) + 2);
        check("err_cnt(clean)", err_cnt, 0, 0);

        // --- TMDS bit-error model on 10 lines: one-pixel DE pulse, HSync dip
        // and VSync flip in each. Timing must stay exact; each = 1 error.
        @(posedge gf or negedge gf);
        glitches_left = 10;
        glitch_en     = 1'b1;
        wait (glitches_left == 0);
        glitch_en     = 1'b0;
        @(posedge gf or negedge gf);
        repeat (10) @(posedge clk);
        check("present(glitch)", present, 1, 1);
        check("hs_pol(glitch)",  hs_pol, H_POL, H_POL);
        check("vs_pol(glitch)",  vs_pol, V_POL, V_POL);
        check("err_cnt(glitch)", err_cnt, 30, 30);
        check("fps(glitch)",     fps, $rtoi(fps_exp), $rtoi(fps_exp + 0.999999));
        check("h_total(glitch)", h_total,  H_TOTAL,  H_TOTAL);
        check("v_active(glitch)",v_active, V_ACTIVE, V_ACTIVE);
        check("v_total(glitch)", v_total,  V_TOTAL,  V_TOTAL);
        @(posedge gf or negedge gf);
        repeat (10) @(posedge clk);
        check("err_cnt(after)",  err_cnt, 0, 0);

        // --- stop video: present must drop after TIMEOUT_CYC ---
        gen_rst = 1'b1;
        repeat (TIMEOUT_CYC + 100) @(posedge clk);
        check("present(lost)", present, 0, 0);
        check("saw_vsync(st)", saw_vsync, 1, 1);

        // --- restart: present must come back after 2 frames ---
        gen_rst = 1'b0;
        repeat (3 * H_TOTAL * V_TOTAL + 100) @(posedge clk);
        check("present(back)", present, 1, 1);

        done = 1'b1;
    end
endmodule

module tb_timing_meter;
    wire da, db;
    wire [31:0] ea, eb;

    // A: 720p60, 74.25 MHz, +H +V. fps window 50 ms -> exactly 3 frames.
    meter_harness #(
        .PCLK_MHZ(74.25), .FPS_GATE_NS(50_000_000.0), .TIMEOUT_CYC(2_000_000)
    ) case_a (.done(da), .errors(ea));

    // B: 64x16 (104x28 total), 25 MHz, -H -V. fps window 1 ms -> 8.58 frames.
    meter_harness #(
        .H_ACTIVE(64), .H_FP(8), .H_SYNC(12), .H_BP(20),
        .V_ACTIVE(16), .V_FP(3), .V_SYNC(4),  .V_BP(5),
        .H_POL(1'b0), .V_POL(1'b0),
        .PCLK_MHZ(25.0), .FPS_GATE_NS(1_000_000.0), .TIMEOUT_CYC(20_000)
    ) case_b (.done(db), .errors(eb));

    initial begin
        wait (da && db);
        if (ea + eb == 0) $display("TEST PASSED: tb_timing_meter");
        else              $display("TEST FAILED: tb_timing_meter, %0d errors", ea + eb);
        $finish;
    end
    initial begin #500_000_000; $display("TEST FAILED: tb_timing_meter timeout"); $finish; end
endmodule
`default_nettype wire
