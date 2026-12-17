// -----------------------------------------------------------------------------
// tb_hdmi_monitor: two-clock integration test of hdmi_monitor
// (timing_meter + CDC + gates + display). The 7-segment outputs are decoded
// back into text ("25.00", " 160", "----") and compared for every DIP setting,
// plus status flags, loss of lock and a stopped pixel clock.
//
// Small raster (160x24 active, 240x40 total @ 25 MHz) and short gates keep the
// run time low; the logic is identical to the 720p configuration.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_hdmi_monitor;
    localparam integer HA = 160, HFP = 16, HS = 24, HBP = 40;   // 240 total
    localparam integer VA = 24,  VFP = 3,  VS = 4,  VBP = 9;    // 40 total
    localparam integer REFRESH = 20;

    reg sys_clk = 0, pix_clk_free = 0, pix_run = 1;
    always #5.0  sys_clk = ~sys_clk;          // 100 MHz
    always #20.0 pix_clk_free = ~pix_clk_free; // 25 MHz
    wire pix_clk = pix_clk_free & pix_run;

    reg sys_rst = 1, pix_rst = 1, gen_rst = 1, pix_locked = 0;
    reg [2:0] sel = 0;
    reg       page = 0, show_raw = 0;

    // TMDS symbol source for the link diagnostics: channels 0 and 2 always
    // send a control token, channel 1 sends an invalid symbol (balanced q_m
    // with the wrong bit 9) every 1000th pixel clock -> exactly 25 per 1 ms.
    localparam [9:0] TKN = 10'b1101010100, BAD = 10'b1111110000;
    integer   bad_div = 0;
    reg [9:0] sym1 = TKN;
    always @(posedge pix_clk) begin
        bad_div <= (bad_div == 999) ? 0 : bad_div + 1;
        sym1    <= (bad_div == 0) ? BAD : TKN;
    end

    wire de, hs, vs;
    video_timing_gen #(
        .H_ACTIVE(HA), .H_FP(HFP), .H_SYNC(HS), .H_BP(HBP),
        .V_ACTIVE(VA), .V_FP(VFP), .V_SYNC(VS), .V_BP(VBP)
    ) u_gen (.clk(pix_clk), .rst(gen_rst), .de(de), .hs(hs), .vs(vs),
             .x_o(), .y_o(), .rgb());

    wire [7:0]  seg;
    wire [3:0]  seg_en;
    wire        st_locked, st_present, st_saw_vsync, st_timing_ok;
    wire [229:0] pix_meas;

    hdmi_monitor #(
        .SYS_HZ(100_000_000),
        .FPS_GATE_CYC(100_000),      // 1 ms -> 2.6 frames
        .PCLK_GATE_CYC(10_000),      // 100 us -> 2500 = "25.00" MHz
        .DISP_UPD_CYC(5_000),
        .STALE_CYC(2_000),
        .REFRESH_CYC(REFRESH),
        .PIX_TIMEOUT_CYC(30_000),
        .EXP_H_ACTIVE(HA), .EXP_V_ACTIVE(VA),
        .EXP_H_TOTAL(HA+HFP+HS+HBP), .EXP_V_TOTAL(VA+VFP+VS+VBP)
    ) dut (
        .sys_clk(sys_clk), .sys_rst(sys_rst), .sel(sel), .page(page), .show_raw(show_raw), .pix_locked(pix_locked),
        .seg(seg), .seg_en(seg_en),
        .st_locked(st_locked), .st_present(st_present),
        .st_saw_vsync(st_saw_vsync), .st_timing_ok(st_timing_ok),
        .pix_clk(pix_clk), .pix_rst(pix_rst),
        .vid_de(de), .vid_hs(hs), .vid_vs(vs),
        .tmds_sym({TKN, sym1, TKN}), .tmds_vld(3'b111),
        .eye_size({5'd14, 5'd13, 5'd12}), .align_err(3'b010),
        .enc_diag({1'b1, 1'b0, 8'd17, 8'd60, 16'd5, 16'd3}),
        .pix_meas(pix_meas), .tlm()
    );

    // ---------------- 7-segment decoder (active-low seg / enables) ---------
    function [7:0] seg2chr(input [6:0] gfedcba);
        case (gfedcba)
            7'b0111111: seg2chr = "0";  7'b0000110: seg2chr = "1";
            7'b1011011: seg2chr = "2";  7'b1001111: seg2chr = "3";
            7'b1100110: seg2chr = "4";  7'b1101101: seg2chr = "5";
            7'b1111101: seg2chr = "6";  7'b0000111: seg2chr = "7";
            7'b1111111: seg2chr = "8";  7'b1101111: seg2chr = "9";
            7'b1000000: seg2chr = "-";  7'b0000000: seg2chr = " ";
            default:    seg2chr = "?";
        endcase
    endfunction

    reg [7:0] chr [0:3];   // [3] = left-most
    reg [3:0] dpm;
    reg [3:0] seen;

    // Read one full multiplex cycle; returns text like " 160" or "25.00".
    task read_display(output [8*5-1:0] txt);
        integer k, p;
        begin
            seen = 4'b0000;
            while (seen != 4'b1111) begin
                @(posedge sys_clk);
                for (k = 0; k < 4; k = k + 1)
                    if (seg_en == ~(4'b0001 << k)) begin
                        // board order seg[7:0] = {a,b,c,d,e,f,g,dp}, active-low
                        chr[k]  = seg2chr(~{seg[1], seg[2], seg[3], seg[4],
                                            seg[5], seg[6], seg[7]});
                        dpm[k]  = ~seg[0];
                        seen[k] = 1'b1;
                    end
            end
            txt = "";
            for (k = 3; k >= 0; k = k - 1) begin
                txt = {txt[8*4-1:0], chr[k]};
                if (dpm[k]) txt = {txt[8*4-1:0], "."};
            end
        end
    endtask

    integer errors = 0;
    reg [8*5-1:0] got;

    task expect_display(input [8*5-1:0] exp1, input [8*5-1:0] exp2, input [8*20-1:0] what);
        begin
            repeat (6_000) @(posedge sys_clk);   // > DISP_UPD_CYC
            read_display(got);
            if (got !== exp1 && got !== exp2) begin
                errors = errors + 1;
                $display("ERROR  %0s: display \"%0s\", expected \"%0s\"", what, got, exp1);
            end else
                $display("  ok   %0s: \"%0s\"", what, got);
        end
    endtask

    task expect_flag(input got_v, input exp_v, input [8*20-1:0] what);
        begin
            if (got_v !== exp_v) begin
                errors = errors + 1;
                $display("ERROR  %0s = %b, expected %b", what, got_v, exp_v);
            end else
                $display("  ok   %0s = %b", what, got_v);
        end
    endtask

    initial begin
        repeat (10) @(posedge sys_clk);
        sys_rst = 0;

        $display("-- no lock, no video");
        expect_display("----", "----", "sel0 no lock");
        expect_flag(st_locked,  1'b0, "st_locked");
        expect_flag(st_present, 1'b0, "st_present");

        $display("-- lock + video");
        pix_locked = 1;
        repeat (10) @(posedge pix_clk);
        pix_rst = 0;
        gen_rst = 0;
        wait (st_present === 1'b1);
        repeat (300_000) @(posedge sys_clk);     // > 2 fps windows
        expect_flag(st_locked,    1'b1, "st_locked");
        expect_flag(st_present,   1'b1, "st_present");
        expect_flag(st_saw_vsync, 1'b1, "st_saw_vsync");
        expect_flag(st_timing_ok, 1'b1, "st_timing_ok");

        sel = 0; expect_display("   2", "   3", "sel0 fps");
        sel = 1; expect_display(" 160", " 160", "sel1 h_active");
        sel = 2; expect_display("  24", "  24", "sel2 v_active");
        sel = 3; expect_display(" 240", " 240", "sel3 h_total");
        sel = 4; expect_display("  40", "  40", "sel4 v_total");
        sel = 5; expect_display("25.00", "24.99", "sel5 pclk MHz");
        sel = 6; expect_display("  24", "  24", "sel6 h_sync");
        sel = 7; expect_display("   0", "   0", "sel7 link errors");

        $display("-- diagnostics page");
        page = 1;
        sel = 0; expect_display("   0", "   0", "diag0 sym err ch0");
        sel = 1; expect_display("  25", "  25", "diag1 sym err ch1");
        sel = 2; expect_display("   0", "   0", "diag2 sym err ch2");
        show_raw = 1;
        sel = 1; expect_display("  25", "  25", "diag1 strict ch1");
        sel = 2; expect_display("   0", "   0", "diag2 strict ch2");
        sel = 3; expect_display("   1", "   1", "enc3 ovf flags v p");
        sel = 4; expect_display("   3", "   3", "enc4 broken at encoder");
        sel = 5; expect_display("   5", "   5", "enc5 broken at packets");
        sel = 6; expect_display("  60", "  60", "enc6 encoder fps");
        sel = 7; expect_display("  17", "  17", "enc7 peak KB");
        show_raw = 0;
        sel = 3; expect_display("  12", "  12", "diag3 eye ch0");
        sel = 4; expect_display("  13", "  13", "diag4 eye ch1");
        sel = 5; expect_display("  14", "  14", "diag5 eye ch2");
        sel = 6; expect_display("  10", "  10", "diag6 align err");
        sel = 7; expect_display("   0", "   0", "diag7 lock losses");
        page = 0;

        $display("-- lock lost");
        pix_locked = 0;
        sel = 1; expect_display("----", "----", "sel1 unlocked");
        expect_flag(st_present,   1'b0, "st_present");
        expect_flag(st_timing_ok, 1'b0, "st_timing_ok");

        $display("-- relock, then pixel clock stops (stale)");
        pix_locked = 1;
        wait (st_present === 1'b1);
        expect_display(" 160", " 160", "sel1 relocked");
        page = 1; sel = 7; expect_display("   1", "   1", "diag7 lock losses");
        page = 0; sel = 1;
        pix_run = 0;
        sel = 5; expect_display("----", "----", "sel5 clock stopped");
        expect_flag(st_present, 1'b0, "st_present");
        expect_flag(st_saw_vsync, 1'b1, "st_saw_vsync sticky");

        if (errors == 0) $display("TEST PASSED: tb_hdmi_monitor");
        else             $display("TEST FAILED: tb_hdmi_monitor, %0d errors", errors);
        $finish;
    end
    initial begin #50_000_000; $display("TEST FAILED: tb_hdmi_monitor timeout"); $finish; end
endmodule
`default_nettype wire
