// -----------------------------------------------------------------------------
// tb_rgb_to_yuyv: our pipelined rgb_to_yuyv must produce exactly the same
// YUYV stream as mjpegZero's own rgb_to_ycbcr (reference), for random pixels,
// random tlast/tuser and random output backpressure (each DUT gets its own
// random tready; the streams are compared word by word, in order).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_rgb_to_yuyv;
    localparam integer N = 200_000;
    reg clk = 0; always #4 clk = ~clk;
    reg rst = 1;

    // shared random source; each DUT consumes it at its own pace via a queue
    reg [25:0] src [0:N-1];
    integer i, ia = 0, ib = 0, oa = 0, ob = 0, errors = 0;
    initial for (i = 0; i < N; i = i + 1) src[i] = {($random & 32'hF) == 0, ($random & 32'h1F) == 0, $random};

    wire [15:0] da, db; wire va, vb, la, lb, ua, ub, ra, rb;
    reg rdya = 0, rdyb = 0;
    wire sva = (ia < N), svb = (ib < N);

    rgb_to_ycbcr u_ref (.clk(clk), .rst_n(!rst),
        .s_axis_tdata(src[ia < N ? ia : 0][23:0]), .s_axis_tvalid(sva), .s_axis_tready(ra),
        .s_axis_tlast(src[ia < N ? ia : 0][24]), .s_axis_tuser(src[ia < N ? ia : 0][25]),
        .m_axis_tdata(da), .m_axis_tvalid(va), .m_axis_tready(rdya),
        .m_axis_tlast(la), .m_axis_tuser(ua));
    rgb_to_yuyv u_dut (.clk(clk), .rst(rst),
        .s_tdata(src[ib < N ? ib : 0][23:0]), .s_tvalid(svb), .s_tready(rb),
        .s_tlast(src[ib < N ? ib : 0][24]), .s_tuser(src[ib < N ? ib : 0][25]),
        .m_tdata(db), .m_tvalid(vb), .m_tready(rdyb), .m_tlast(lb), .m_tuser(ub));

    reg [17:0] qa [0:N-1];
    reg [17:0] qb [0:N-1];
    always @(posedge clk) if (!rst) begin
        if (sva && ra) ia <= ia + 1;
        if (svb && rb) ib <= ib + 1;
        if (va && rdya) begin qa[oa] = {ua, la, da}; oa = oa + 1; end
        if (vb && rdyb) begin qb[ob] = {ub, lb, db}; ob = ob + 1; end
        rdya <= ($random & 3) != 0;
        rdyb <= ($random & 3) != 0;
    end

    initial begin
        repeat (5) @(posedge clk); @(negedge clk) rst = 0;
        wait (oa >= N && ob >= N);
        for (i = 0; i < N; i = i + 1)
            if (qa[i] !== qb[i]) begin
                errors = errors + 1;
                if (errors <= 5) $display("ERROR word %0d: ref %h, ours %h", i, qa[i], qb[i]);
            end
        $display("   %0d words compared, %0d mismatches", N, errors);
        if (errors == 0) $display("TEST PASSED: tb_rgb_to_yuyv (bit-identical to mjpegZero rgb_to_ycbcr)");
        else             $display("TEST FAILED: tb_rgb_to_yuyv");
        $finish;
    end
    initial begin #20_000_000; $display("TEST FAILED: tb_rgb_to_yuyv timeout %0d %0d", oa, ob); $finish; end
endmodule
`default_nettype wire
