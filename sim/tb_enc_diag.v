// -----------------------------------------------------------------------------
// tb_enc_diag: JPEG marker checkers, frame rate and peak level of enc_diag.
// Encoder side: 3 good frames, 1 without EOI, 1 good -> brk_enc = 1.
// Packet side : 2 good frames, 2 without EOI, 1 good -> brk_pkt = 2.
// Stuffed FF 00 and FF D0 (RST) must not count. fps over a 1000-cycle "second".
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_enc_diag;
    reg clk = 0; always #4 clk = ~clk;
    reg rst = 1;
    reg [7:0]  ed = 0, kd = 0;
    reg        ev = 0, kp = 0;
    reg [15:0] lvl = 0;
    wire [15:0] brk_enc, brk_pkt;
    wire [7:0]  fps_enc, peak_kb;
    wire        v_ovf;
    integer errors = 0;

    enc_diag #(.CLK_HZ(1000), .LEVEL_W(16)) dut (
        .clk(clk), .rst(rst), .enc_data(ed), .enc_valid(ev),
        .pkt_data(kd), .pkt_pop(kp), .pkt_level(lvl),
        .v_ovf_async(1'b1), .p_ovf(1'b0), .jpeg(1'b1), .frame_tick(1'b0),
        .brk_enc(brk_enc), .brk_pkt(brk_pkt), .fps_enc(fps_enc), .peak_kb(peak_kb), .v_ovf(v_ovf));

    task ebyte(input [7:0] b); begin ed <= b; ev <= 1; @(posedge clk); ev <= 0; @(posedge clk); end endtask
    task kbyte(input [7:0] b); begin kd <= b; kp <= 1; @(posedge clk); kp <= 0; end endtask
    task eframe(input with_eoi); begin
        ebyte(8'hFF); ebyte(8'hD8); ebyte(8'h12); ebyte(8'hFF); ebyte(8'h00);
        ebyte(8'hFF); ebyte(8'hD0); ebyte(8'h34);
        if (with_eoi) begin ebyte(8'hFF); ebyte(8'hD9); end
    end endtask
    task kframe(input with_eoi); begin
        kbyte(8'hFF); kbyte(8'hD8); kbyte(8'hFF); kbyte(8'h00); kbyte(8'h55);
        if (with_eoi) begin kbyte(8'hFF); kbyte(8'hD9); end
    end endtask
    task check(input [15:0] got, input [15:0] exp, input [8*24-1:0] what); begin
        if (got !== exp) begin errors = errors + 1; $display("ERROR %0s: got %0d, expected %0d", what, got, exp); end
        else $display("  ok   %0s = %0d", what, got);
    end endtask

    initial begin
        repeat (4) @(posedge clk); @(negedge clk) rst = 0;
        @(posedge clk);
        // align to the start of a 1000-cycle window
        wait (dut.sec == 0); @(posedge clk);
        eframe(1); eframe(1); eframe(1); eframe(0); eframe(1);
        kframe(1); kframe(1); kframe(0); kframe(0); kframe(1);
        lvl <= 16'd5000; @(posedge clk); lvl <= 16'd100; @(posedge clk);
        wait (dut.sec == 10); @(posedge clk);
        check(brk_enc, 1, "brk_enc");
        check(brk_pkt, 2, "brk_pkt");
        check(fps_enc, 4, "fps_enc (4 EOI)");
        check(peak_kb, 5, "peak_kb (5000 B)");
        check(v_ovf,   1, "v_ovf synced");
        if (errors == 0) $display("TEST PASSED: tb_enc_diag");
        else             $display("TEST FAILED: tb_enc_diag (%0d errors)", errors);
        $finish;
    end
endmodule
`default_nettype wire
