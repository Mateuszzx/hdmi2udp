// cdc_bus_handshake: data integrity (no tearing) and ordering for
// fast->slow and slow->fast clock ratios. Source data = {cnt, ~cnt}.
`timescale 1ns/1ps
`default_nettype none
module cdc_harness #(
    parameter real SRC_HALF = 6.734,
    parameter real DST_HALF = 5.0,
    parameter integer MIN_XFERS = 1000
) (
    output reg done = 1'b0,
    output reg [31:0] errors
);
    reg src_clk = 0, dst_clk = 0;
    reg src_rst = 1, dst_rst = 1;
    always #(SRC_HALF) src_clk = ~src_clk;
    always #(DST_HALF) dst_clk = ~dst_clk;

    reg  [15:0] cnt = 0;
    wire [31:0] src_data = {cnt, ~cnt};
    wire [31:0] dst_data;
    wire        dst_valid;
    always @(posedge src_clk) if (!src_rst) cnt <= cnt + 1'b1;

    cdc_bus_handshake #(.W(32)) dut (
        .src_clk(src_clk), .src_rst(src_rst), .src_data(src_data),
        .dst_clk(dst_clk), .dst_rst(dst_rst), .dst_data(dst_data), .dst_valid(dst_valid)
    );

    integer xfers = 0;
    reg [15:0] last = 0;
    initial errors = 0;

    always @(posedge dst_clk) if (dst_valid) begin
        if (dst_data[31:16] !== ~dst_data[15:0]) begin
            errors = errors + 1;
            $display("ERROR %m: torn word %h", dst_data);
        end
        if (xfers > 0 && dst_data[31:16] < last) begin
            errors = errors + 1;
            $display("ERROR %m: not increasing %0d after %0d", dst_data[31:16], last);
        end
        last  = dst_data[31:16];
        xfers = xfers + 1;
    end

    initial begin
        #100 src_rst = 0; dst_rst = 0;
        wait (xfers >= MIN_XFERS);
        // reset source only mid-stream, must recover
        @(posedge src_clk) src_rst = 1;
        repeat (5) @(posedge src_clk);
        src_rst = 0;
        xfers = 0;
        wait (xfers >= 10);
        $display("%m: transfers OK, last=%0d, errors=%0d", last, errors);
        done = 1;
    end
endmodule

module tb_cdc_bus_handshake;
    wire d0, d1, d2;
    wire [31:0] e0, e1, e2;
    // a source reset may legally re-deliver the last word once (dup allowed)
    cdc_harness #(.SRC_HALF(6.734), .DST_HALF(5.0))   h_pix2sys (.done(d0), .errors(e0));
    cdc_harness #(.SRC_HALF(2.5),   .DST_HALF(18.52)) h_fast2slow (.done(d1), .errors(e1));
    cdc_harness #(.SRC_HALF(20.0),  .DST_HALF(2.5))   h_slow2fast (.done(d2), .errors(e2));

    initial begin
        wait (d0 && d1 && d2);
        if (e0 + e1 + e2 == 0) $display("TEST PASSED: tb_cdc_bus_handshake");
        else                   $display("TEST FAILED: tb_cdc_bus_handshake, %0d errors", e0+e1+e2);
        $finish;
    end
    initial begin #50_000_000; $display("TEST FAILED: tb_cdc_bus_handshake timeout"); $finish; end
endmodule
`default_nettype wire
