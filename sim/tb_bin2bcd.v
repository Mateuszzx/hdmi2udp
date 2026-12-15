// Exhaustive test of bin2bcd for all 14-bit inputs.
`timescale 1ns/1ps
`default_nettype none
module tb_bin2bcd;
    reg  [13:0] bin;
    wire [15:0] bcd;
    wire        ovf;
    integer     i, errors = 0;
    reg  [15:0] exp_bcd;
    integer     m;

    bin2bcd dut (.bin(bin), .bcd(bcd), .ovf(ovf));

    initial begin
        for (i = 0; i < 16384; i = i + 1) begin
            bin = i;
            #1;
            m = i % 10000;
            exp_bcd = ((m / 1000) % 10) * 4096 + ((m / 100) % 10) * 256 + ((m / 10) % 10) * 16 + (m % 10);
            if (bcd !== exp_bcd || ovf !== (i > 9999)) begin
                if (errors < 10)
                    $display("ERROR bin=%0d bcd=%h exp=%h ovf=%b", i, bcd, exp_bcd, ovf);
                errors = errors + 1;
            end
        end
        if (errors == 0) $display("TEST PASSED: tb_bin2bcd (16384 vectors)");
        else             $display("TEST FAILED: tb_bin2bcd, %0d errors", errors);
        $finish;
    end
endmodule
`default_nettype wire
