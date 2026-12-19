// -----------------------------------------------------------------------------
// tb_ddr3_memtest: ddr3_memtest against a behavioural model of the MIG native
// interface: random app_rdy / app_wdf_rdy stalls, reads returned in order after
// a random 10..40 cycle latency (with gaps).
//
// Checks:
//   * three clean passes over a small memory (ADDR_BITS = 11 -> 256 words),
//     0 errors, every word written each pass, pass time plausible
//   * a stuck data bit injected in the model is reported as errors
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none
module tb_ddr3_memtest;
    localparam integer ADDR_BITS = 11;
    localparam integer WORDS = 1 << (ADDR_BITS - 3);

    reg clk = 0, rst = 1, calib = 0;
    always #5 clk = ~clk;

    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en, app_wdf_wren, app_wdf_end;
    wire [127:0] app_wdf_data;
    wire [15:0]  app_wdf_mask;
    reg          app_rdy = 0, app_wdf_rdy = 0;
    reg  [127:0] app_rd_data = 0;
    reg          app_rd_data_valid = 0;
    wire [15:0]  passes;
    wire [31:0]  errors, pass_cyc;
    wire [1:0]   phase;

    ddr3_memtest #(.ADDR_BITS(ADDR_BITS)) dut (
        .clk(clk), .rst(rst), .calib_done(calib),
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en),
        .app_wdf_data(app_wdf_data), .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_end),
        .app_wdf_mask(app_wdf_mask), .app_rdy(app_rdy), .app_wdf_rdy(app_wdf_rdy),
        .app_rd_data(app_rd_data), .app_rd_data_valid(app_rd_data_valid),
        .passes(passes), .errors(errors), .pass_cyc(pass_cyc), .phase(phase)
    );

    // ---------------- MIG model ----------------
    reg [127:0] mem [0:WORDS-1];
    reg [127:0] stuck_mask = 128'd0;           // bits forced to 1 on read
    integer writes = 0, reads = 0, proto_err = 0;

    // read queue: data + cycle at which it may come back
    reg [127:0] q_data [0:255];
    integer     q_time [0:255];
    integer     q_wr = 0, q_rd = 0, now = 0;
    integer     seed = 7;
    reg [127:0] d_data [0:15];
    integer     d_wr = 0, d_rd = 0;

    always @(posedge clk) begin
        now <= now + 1;
        app_rdy     <= ($random(seed) & 7) != 0;      // ~88 % ready
        app_wdf_rdy <= ($random(seed) & 3) != 0;      // ~75 % ready
        app_rd_data_valid <= 1'b0;
        if (app_wdf_wren && app_wdf_rdy) begin        // write data FIFO
            if (!app_wdf_end || app_wdf_mask != 0) proto_err = proto_err + 1;
            d_data[d_wr & 15] = app_wdf_data;
            d_wr = d_wr + 1;
        end
        if (app_en && app_rdy) begin
            if (app_addr[2:0] != 3'b000 || app_addr >= (WORDS << 3)) proto_err = proto_err + 1;
            if (app_cmd == 3'd0) begin
                if (d_rd == d_wr) proto_err = proto_err + 1;   // data must not lag its command
                else begin
                    mem[app_addr[ADDR_BITS-1:3]] <= d_data[d_rd & 15];
                    d_rd = d_rd + 1;
                    writes = writes + 1;
                end
            end else if (app_cmd == 3'd1) begin
                q_data[q_wr & 255] = mem[app_addr[ADDR_BITS-1:3]] | stuck_mask;
                q_time[q_wr & 255] = now + 10 + ($random(seed) & 31);
                q_wr = q_wr + 1;
            end else proto_err = proto_err + 1;
        end
        if (q_rd != q_wr && q_time[q_rd & 255] <= now && ($random(seed) & 3) != 0) begin
            app_rd_data       <= q_data[q_rd & 255];
            app_rd_data_valid <= 1'b1;
            q_rd = q_rd + 1;
            reads = reads + 1;
        end
    end

    integer errors_tb = 0;
    task check(input ok, input [8*48-1:0] what);
        if (ok) $display("  ok   %0s", what);
        else begin $display("  FAIL %0s", what); errors_tb = errors_tb + 1; end
    endtask

    initial begin
        repeat (20) @(posedge clk);
        rst = 0;
        repeat (50) @(posedge clk);
        check(phase == 0 && !app_en, "idle until calibration");
        calib = 1;
        wait (passes == 3);
        @(posedge clk);
        $display("  passes %0d, errors %0d, pass %0d cycles, %0d writes, %0d reads",
                 passes, errors, pass_cyc, writes, reads);
        check(errors == 0, "no errors on clean memory");
        check(writes == 3 * WORDS && reads == 3 * WORDS, "every word written and read each pass");
        check(pass_cyc > 2 * WORDS && pass_cyc < 6 * WORDS, "pass time plausible");
        check(proto_err == 0 && d_wr == d_rd, "native-interface protocol");

        stuck_mask = 128'd1 << 77;                    // one stuck-at-1 data bit
        wait (passes == 5);
        @(posedge clk);
        $display("  with a stuck bit: errors %0d after 2 more passes", errors);
        // the bit is 0 in about half of the words in each pass
        check(errors > WORDS / 2 && errors < 2 * WORDS, "stuck bit detected");

        if (errors_tb == 0) $display("TEST PASSED: tb_ddr3_memtest");
        else                $display("TEST FAILED: tb_ddr3_memtest, %0d errors", errors_tb);
        $finish;
    end

    initial begin
        #5_000_000;
        $display("TEST FAILED: tb_ddr3_memtest, timeout (passes %0d, phase %0d)", passes, phase);
        $finish;
    end
endmodule
`default_nettype wire
