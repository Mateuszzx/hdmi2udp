// -----------------------------------------------------------------------------
// h264_refwr: one encoder's reconstruction (h264_enc_core REC_*) -> DDR3, as
// the reference picture for the next P frame. Runs on the encoders' CLK2.
//
// The reconstruction comes 4 pixels per word, per macroblock:
//   luma   16 4x4 blocks in H.264 scan order (block b at x = 4*{b2,b0},
//          y = 4*{b3,b1}), 4 rows each = 64 words
//   chroma Cb blocks 0-3 then Cr 0-3 (2x2 raster), 4 rows each = 32 words
// Luma and chroma arrive interleaved in time, so each has its own position.
// They are gathered per block of 2 macroblocks (the layout of h264_mbseq: 48
// words of 16 bytes; 32 luma lines-halves, 8 Cb lines, 8 Cr lines) in a
// 2-slot staging RAM with 32-bit lanes, and a block is written out once both
// its luma and its chroma are complete: 48 words {word address, data} to the
// write FIFO (w_*, valid/ready), at the address it was read from in the
// input picture's layout (fb_writer.v), in buffer rec_buf.
// overflow (sticky): a block was still being written out when its slot was
// needed again (the write FIFO was full for two blocks' time, ~3400 cycles).
// -----------------------------------------------------------------------------
`default_nettype none
module h264_refwr #(
    parameter integer MBW       = 80,       // macroblocks per row
    parameter integer LINE_LOG2 = 11,
    parameter integer BUF_LOG2  = 22,
    parameter integer FIRST_ROW = 0         // macroblock row this encoder starts at
) (
    input  wire         clk,                // CLK2
    input  wire         rst,
    input  wire         start,              // new frame (rec_buf valid)
    input  wire [2:0]   rec_buf,
    input  wire         rec_strobe,         // luma word
    input  wire         rec_cstrobe,        // chroma word
    input  wire [31:0]  rec_data,
    output reg  [151:0] w_data = 152'd0,    // {word address, 16 bytes}
    output reg          w_valid = 1'b0,
    input  wire         w_ready,
    output wire         busy,
    output reg          overflow = 1'b0
);
    localparam integer P  = MBW / 2;                       // blocks per row
    localparam integer LW = LINE_LOG2 - 4;
    localparam [23:0]  CH_BASE_W = 24'd1 << (BUF_LOG2 - 5);
    localparam [23:0]  CR_OFF_W  = 24'd1 << (LINE_LOG2 - 5);

    // ---------------- staging RAM: 2 slots x 64 words, four 32-bit lanes
    reg [31:0] lane0 [0:127];
    reg [31:0] lane1 [0:127];
    reg [31:0] lane2 [0:127];
    reg [31:0] lane3 [0:127];
    reg [6:0]  waddr;
    reg [1:0]  wlane;
    reg        we;
    reg [6:0]  raddr = 7'd0;
    reg [127:0] rdata = 128'd0;
    always @(posedge clk) begin
        if (we && wlane == 2'd0) lane0[waddr] <= rec_data;
        if (we && wlane == 2'd1) lane1[waddr] <= rec_data;
        if (we && wlane == 2'd2) lane2[waddr] <= rec_data;
        if (we && wlane == 2'd3) lane3[waddr] <= rec_data;
        rdata <= {lane3[raddr], lane2[raddr], lane1[raddr], lane0[raddr]};
    end

    // ---------------- positions
    reg  [5:0]  lw = 0;  reg lm = 1'b0;  reg [11:0] lp = 0;   // luma word, macroblock, block
    reg  [4:0]  cw = 0;  reg cm = 1'b0;  reg [11:0] cp = 0;   // chroma
    reg  [11:0] dp = 0;                                       // blocks written out
    reg  [7:0]  drow = FIRST_ROW, dpair = 0;
    reg  [2:0]  buf_i = 3'd0;
    // luma word lw: block b = lw[5:2], row r = lw[1:0];
    //   picture line in the macroblock = {b3, b1, r}, 4-pixel lane = {b2, b0}
    wire [3:0]  lb = lw[5:2];
    wire [3:0]  lline = {lb[3], lb[1], lw[1:0]};
    // chroma word cw: component c = cw[4], block q = cw[3:2], row r = cw[1:0]
    //   line = {q1, r}, lane = {macroblock, q0}
    wire [2:0]  cline = {cw[3], cw[1:0]};

    always @(*) begin
        we = rec_strobe | rec_cstrobe;
        if (rec_strobe) begin
            waddr = {lp[0], 1'b0, lline, lm};                  // word 2*line + macroblock
            wlane = {lb[2], lb[0]};
        end else begin
            waddr = {cp[0], 2'b10, cw[4], cline};              // word 32 + 8*c + line
            wlane = {cm, cw[2]};
        end
    end

    // ---------------- drain
    localparam [1:0] S_IDLE = 2'd0, S_RD = 2'd1, S_W1 = 2'd2, S_OUT = 2'd3;
    reg  [1:0]  st = S_IDLE;
    reg  [5:0]  dk = 6'd0;
    wire        ready_blk = lp != dp && cp != dp;
    wire [23:0] bbase = {{(24-3-(BUF_LOG2-4)){1'b0}}, buf_i, {(BUF_LOG2-4){1'b0}}};
    wire [3:0]  gl = dk[4:1];
    wire [23:0] ya = bbase + ({16'd0, drow, gl} << LW) + {15'd0, dpair, dk[0]};
    wire [23:0] ca = bbase + CH_BASE_W + ({16'd0, drow, dk[2:0]} << LW) + {16'd0, dpair}
                     + (dk[3] ? CR_OFF_W : 24'd0);
    assign busy = st != S_IDLE || lp != dp || cp != dp;

    always @(posedge clk) begin
        if (rst || start) begin
            lw <= 0; lm <= 1'b0; lp <= 0;
            cw <= 0; cm <= 1'b0; cp <= 0;
            dp <= 0; drow <= FIRST_ROW; dpair <= 0;
            st <= S_IDLE; w_valid <= 1'b0;
            if (start) buf_i <= rec_buf;
            if (rst) overflow <= 1'b0;
        end else begin
            if (rec_strobe) begin
                if (lp - dp >= 12'd2) overflow <= 1'b1;
                lw <= lw + 1'b1;
                if (lw == 6'd63) begin
                    lm <= ~lm;
                    if (lm) lp <= lp + 1'b1;
                end
            end
            if (rec_cstrobe) begin
                if (cp - dp >= 12'd2) overflow <= 1'b1;
                cw <= cw + 1'b1;
                if (cw == 5'd31) begin
                    cm <= ~cm;
                    if (cm) cp <= cp + 1'b1;
                end
            end
            case (st)
                S_IDLE: if (ready_blk) begin
                    dk <= 6'd0;
                    st <= S_RD;
                end
                S_RD: begin
                    raddr <= {dp[0], dk};
                    st    <= S_W1;
                end
                S_W1: st <= S_OUT;                          // rdata valid next cycle
                S_OUT: begin
                    if (!w_valid) begin
                        w_data  <= {dk[5] ? ca : ya, rdata};
                        w_valid <= 1'b1;
                    end else if (w_ready) begin
                        w_valid <= 1'b0;
                        dk <= dk + 1'b1;
                        if (dk == 6'd47) begin
                            dp <= dp + 1'b1;
                            if (dpair == P - 1) begin
                                dpair <= 0;
                                drow  <= drow + 1'b1;
                            end else
                                dpair <= dpair + 1'b1;
                            st <= S_IDLE;
                        end else
                            st <= S_RD;
                    end
                end
            endcase
        end
    end
endmodule
`default_nettype wire
