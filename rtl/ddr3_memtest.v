// -----------------------------------------------------------------------------
// ddr3_memtest: endless write / read-back test of the DDR3 through the MIG
// native interface (ui_clk domain, 128-bit, BL8 = one app_addr step of 8).
//
// Each pass writes every 128-bit word in [0, ADDR_WORDS) with a pattern made
// from the word address and the pass number, then reads everything back and
// compares. The pattern is inverted on odd passes, so every DQ bit is written
// as 0 and as 1 at every address over two passes; the address term catches
// address-line faults (aliasing).
//
// Write data and write commands are separate streams (the MIG takes each one
// independently); a command goes out only after its data was taken. Reads
// return in order, so the expected value comes from a separate return counter.
//
// Status (ui_clk):
//   passes      completed write+read passes (wraps)
//   errors      128-bit words that read back wrong (saturates)
//   pass_cyc    ui_clk cycles of the last complete pass (write + read)
//   phase       0 = waiting for calibration, 1 = writing, 2 = reading
// -----------------------------------------------------------------------------
`default_nettype none
module ddr3_memtest #(
    parameter integer ADDR_BITS = 27            // 2^27 x 16 bit = 256 MB
) (
    input  wire         clk,                    // ui_clk
    input  wire         rst,                    // ui_clk_sync_rst
    input  wire         calib_done,             // init_calib_complete
    // MIG native interface
    output reg  [27:0]  app_addr = 28'd0,
    output reg  [2:0]   app_cmd = 3'd0,
    output reg          app_en = 1'b0,
    output reg  [127:0] app_wdf_data = 128'd0,
    output reg          app_wdf_wren = 1'b0,
    output wire         app_wdf_end,
    output wire [15:0]  app_wdf_mask,
    input  wire         app_rdy,
    input  wire         app_wdf_rdy,
    input  wire [127:0] app_rd_data,
    input  wire         app_rd_data_valid,
    // status
    output reg  [15:0]  passes = 16'd0,
    output reg  [31:0]  errors = 32'd0,
    output reg  [31:0]  pass_cyc = 32'd0,
    output reg  [1:0]   phase = 2'd0
);
    localparam integer WB = ADDR_BITS - 3;      // 128-bit word index bits
    localparam [WB-1:0] LAST = {WB{1'b1}};
    localparam [2:0] CMD_WR = 3'd0, CMD_RD = 3'd1;

    assign app_wdf_end  = app_wdf_wren;         // BL8 on a 16-bit bus = 1 beat
    assign app_wdf_mask = 16'h0000;

    function [127:0] pattern(input [WB-1:0] w, input [15:0] pass);
        reg [31:0] a;
        begin
            a = {{(32-WB){1'b0}}, w};
            pattern = {a ^ 32'hA5C3_0F96, ~a, {a[15:0], a[31:16]} ^ 32'h5A3C_F069,
                       a + {pass, pass}} ^ {128{pass[0]}};
        end
    endfunction

    reg  [WB-1:0] wa = {WB{1'b0}};              // next word to command
    reg  [WB-1:0] wd = {WB{1'b0}};              // next word whose data to present
    reg  [WB-1:0] dt = {WB{1'b0}};              // write-data words taken by the MIG
    reg  [WB-1:0] ra = {WB{1'b0}};              // next word to come back
    reg           cmd_done = 1'b0;              // all commands of this phase issued
    reg           dat_done = 1'b0;              // all write data of this phase presented
    reg  [31:0]   cyc = 32'd0;

    // The MIG takes the command (app_en & app_rdy) and the write data
    // (app_wdf_wren & app_wdf_rdy) independently; each is held until taken.
    // Write data may run ahead of its command, but must not lag behind it, so a
    // write command is issued only once its data has been taken; data runs at
    // most 2 words ahead.
    wire cmd_free  = !app_en || app_rdy;
    wire dat_free  = !app_wdf_wren || app_wdf_rdy;
    wire dat_taken = app_wdf_wren && app_wdf_rdy;
    wire [WB-1:0] lead = wd - wa;               // data presented, not yet commanded
    wire [WB-1:0] dt_n = dat_taken ? dt + 1'b1 : dt;
    wire issue_dat = phase == 2'd1 && dat_free && !dat_done && lead < 2;
    wire issue_cmd = cmd_free && !cmd_done &&
                     (phase == 2'd2 || (phase == 2'd1 && dt != wa));    // data of wa taken

    always @(posedge clk) begin
        if (rst) begin
            app_en <= 1'b0; app_wdf_wren <= 1'b0; phase <= 2'd0;
            wa <= {WB{1'b0}}; wd <= {WB{1'b0}}; dt <= {WB{1'b0}}; ra <= {WB{1'b0}};
            cmd_done <= 1'b0; dat_done <= 1'b0;
            passes <= 16'd0; errors <= 32'd0; pass_cyc <= 32'd0; cyc <= 32'd0;
        end else begin
            if (phase != 2'd0) cyc <= cyc + 1'b1;

            // ---- write data
            dt <= dt_n;
            if (dat_taken) app_wdf_wren <= 1'b0;
            if (issue_dat) begin
                app_wdf_wren <= 1'b1;
                app_wdf_data <= pattern(wd, passes);
                wd           <= wd + 1'b1;
                if (wd == LAST) dat_done <= 1'b1;
            end

            // ---- commands
            if (app_en && app_rdy) app_en <= 1'b0;
            if (issue_cmd) begin
                app_en   <= 1'b1;
                app_cmd  <= (phase == 2'd1) ? CMD_WR : CMD_RD;
                app_addr <= {{(28-ADDR_BITS){1'b0}}, wa, 3'b000};
                wa       <= wa + 1'b1;
                if (wa == LAST) cmd_done <= 1'b1;
            end

            // ---- read data check
            if (app_rd_data_valid) begin
                if (app_rd_data != pattern(ra, passes) && errors != 32'hFFFF_FFFF)
                    errors <= errors + 1'b1;
                ra <= ra + 1'b1;
            end

            // ---- phase sequencing
            case (phase)
                2'd0: if (calib_done) begin
                    phase <= 2'd1; cyc <= 32'd0;
                    wa <= {WB{1'b0}}; wd <= {WB{1'b0}}; dt <= {WB{1'b0}};
                    cmd_done <= 1'b0; dat_done <= 1'b0;
                end
                2'd1: if (cmd_done && cmd_free) begin               // all writes taken
                    phase <= 2'd2; wa <= {WB{1'b0}}; ra <= {WB{1'b0}}; cmd_done <= 1'b0;
                end
                2'd2: if (cmd_done && app_rd_data_valid && ra == LAST) begin
                    phase    <= 2'd1;                           // last word checked
                    passes   <= passes + 1'b1;
                    pass_cyc <= cyc + 1'b1;
                    cyc      <= 32'd0;
                    wa <= {WB{1'b0}}; wd <= {WB{1'b0}}; dt <= {WB{1'b0}};
                    cmd_done <= 1'b0; dat_done <= 1'b0;
                end
                default: phase <= 2'd0;
            endcase
        end
    end
endmodule
`default_nettype wire
