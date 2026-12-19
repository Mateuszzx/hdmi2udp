// -----------------------------------------------------------------------------
// h264_mbseq: feeds one hardh264 encoder (h264_enc_core) with one slice of a
// frame, macroblock by macroblock, from a 4-block buffer that h264_feed fills
// from DDR3. Runs on the encoder's CLK2.
//
// Block = 2 macroblocks side by side (32x16 luma, 2 x 16x8 chroma), 48 words
// of 16 bytes, at buffer address slot*128 + w (slot = block number % 4):
//   w  0..31  luma: line w/2 of macroblock w%2 (16 pixels, pixel k = byte k)
//   w 32..39  Cb line w-32 (16 values = both macroblocks, 8 each)
//   w 40..47  Cr line w-40
//   w 48..95  P slices only: the same for the reference picture (same place:
//             zero motion), sent on y_ref / c_ref together with each word.
//             Kept in a second RAM at slot*64 + w-48, so one read gives a
//             word and its reference word (no extra fetch time in P slices).
//
// The order of operations copies hardh264's own testbench (h264topsim): in a
// loop, a luma burst if intra4x4 is ready (8 words of 4 pixels = 2 lines of
// a macroblock), then a chroma burst if intra8x8cc is ready (8 words = 4 lines
// of 8 Cb or Cr values; Cb lines 0-3, 4-7, then Cr), then a spare cycle.
// After the last macroblock of a row: wait for xbuffer_DONE, raise NEWLINE
// until the next luma burst. Slice start: NEWSLICE + NEWLINE until the first
// luma burst. NEWLINE also resets intra8x8cc's input, dropping any chroma
// already loaded for the next row (chroma may run a macroblock ahead of
// luma), so - like h264topsim - chroma goes back to the start of the new row
// when NEWLINE rises, and no chroma is sent while NEWLINE is high. Slice end: wait for xbuffer_DONE, ALIGN_WAIT cycles, ALIGN for
// two CLK2 cycles (= exactly one CLK edge), then wait for tobytes_DONE.
// -----------------------------------------------------------------------------
`default_nettype none
module h264_mbseq #(
    parameter integer MBW        = 80,     // macroblocks per row
    parameter integer ALIGN_WAIT = 128     // CLK2 cycles from xbuffer_DONE to ALIGN
) (
    input  wire         clk,               // CLK2
    input  wire         rst,
    input  wire         start,             // begin a slice of `rows` macroblock rows
    input  wire [7:0]   rows,
    input  wire         pslice_in,         // with start: P slice
    output reg          pslice = 1'b0,
    output reg          busy = 1'b0,
    // buffer fill (h264_feed)
    input  wire         b_we,
    input  wire [8:0]   b_waddr,
    input  wire [127:0] b_wdata,
    input  wire [11:0]  arrived,           // blocks in the buffer so far (this slice)
    output reg  [11:0]  luma_done = 0,     // blocks finished by luma / chroma
    output reg  [11:0]  chroma_done = 0,
    // encoder
    output reg          newslice = 1'b0,
    output reg          newline = 1'b0,
    output reg  [31:0]  y_data = 32'd0,
    output reg  [31:0]  y_ref = 32'd0,
    output reg          y_strobe = 1'b0,
    input  wire         y_ready,
    output reg  [31:0]  c_data = 32'd0,
    output reg  [31:0]  c_ref = 32'd0,
    output reg          c_strobe = 1'b0,
    input  wire         c_ready,
    input  wire         xdone,             // xbuffer_DONE
    output reg          align = 1'b0,
    input  wire         tdone              // tobytes_DONE (CLK pulse = 2 CLK2 cycles)
);
    // ---------------- block buffer: 4 slots x 64 words, input and reference
    reg [127:0] mem  [0:255];
    reg [127:0] memr [0:255];
    reg [7:0]   raddr = 8'd0;
    reg [127:0] rdata = 128'd0, rdatar = 128'd0;
    wire        bref = b_waddr[6:0] >= 7'd48;
    wire [5:0]  bw   = bref ? b_waddr[5:0] - 6'd48 : b_waddr[5:0];
    always @(posedge clk) begin
        if (b_we && !bref) mem[{b_waddr[8:7], bw}]  <= b_wdata;
        if (b_we &&  bref) memr[{b_waddr[8:7], bw}] <= b_wdata;
        rdata  <= mem[raddr];
        rdatar <= memr[raddr];
    end

    // ---------------- position
    reg  [7:0]  lrow = 0;                  // luma: row, macroblock in row, burst
    reg  [7:0]  lmb = 0;
    reg  [2:0]  lb = 0;
    reg         lm = 1'b0;                 // macroblock within the block
    reg  [11:0] lblk = 0;
    reg         l_fin = 1'b0;
    reg  [1:0]  cbst = 0;                  // chroma: burst (Cb 0-3, Cb 4-7, Cr 0-3, Cr 4-7)
    reg         cm = 1'b0;
    reg  [11:0] cblk = 0;
    reg  [19:0] cmbs = 0;                  // chroma macroblocks done
    reg  [19:0] nmbs = 0;                  // macroblocks in the slice
    reg         c_fin = 1'b0;

    // ---------------- word fetch: fn words -> wv[0..3], their reference words
    // -> wv[4..7]; then 8 strobes
    reg [127:0] wv [0:7];
    reg [2:0]   fk = 0, fn = 0;
    reg [2:0]   sk = 0;
    reg         chroma = 1'b0;
    reg [7:0]   fbase = 0;                 // first word address
    reg [2:0]   fstep = 0;                 // address step between the words
    wire [2:0]  fj = fk - 3'd2;            // word arriving now
    integer     wi;
    initial for (wi = 0; wi < 8; wi = wi + 1) wv[wi] = 128'd0;

    localparam [3:0] S_IDLE = 4'd0, S_INIT = 4'd1, S_L = 4'd2, S_C = 4'd3, S_GAP = 4'd4,
                     S_FETCH = 4'd5, S_STROBE = 4'd6, S_WX = 4'd7,
                     S_E0 = 4'd8, S_E1 = 4'd9, S_E2 = 4'd10, S_E3 = 4'd11;
    reg [3:0]  st = S_IDLE;
    reg [8:0]  cnt = 0;
    reg        tseen = 1'b0;

    wire [127:0] ws  = wv[{2'd0, sk[2]}];                  // luma word
    wire [127:0] wsr = wv[{2'd2, sk[2]}];                  // ... its reference
    wire [127:0] wc  = wv[{1'b0, sk[2:1]}];                // chroma row
    wire [127:0] wcr = wv[{1'b1, sk[2:1]}];

    always @(posedge clk) begin
        y_strobe <= 1'b0;
        c_strobe <= 1'b0;
        if (tdone) tseen <= 1'b1;
        if (rst) begin
            st <= S_IDLE; busy <= 1'b0; newslice <= 1'b0; newline <= 1'b0; align <= 1'b0;
        end else case (st)
            S_IDLE: if (start) begin
                busy <= 1'b1;
                pslice <= pslice_in;
                newslice <= 1'b1; newline <= 1'b1;
                lrow <= 0; lmb <= 0; lb <= 0; lm <= 1'b0; lblk <= 0; l_fin <= 1'b0;
                cbst <= 0; cm <= 1'b0; cblk <= 0; cmbs <= 0; c_fin <= 1'b0;
                luma_done <= 0; chroma_done <= 0;
                nmbs <= rows * MBW;
                cnt <= 0;
                st <= S_INIT;
            end
            S_INIT: begin                  // NEWSLICE for a few CLK edges first
                cnt <= cnt + 1'b1;
                if (cnt == 9'd7) st <= S_L;
            end
            S_L: if (!l_fin && y_ready && lblk < arrived) begin
                chroma <= 1'b0;
                fbase  <= {lblk[1:0], 6'd0} + {3'd0, lb, 2'b00} + {7'd0, lm};   // line 2*lb
                fstep  <= 3'd2;                                               // next line
                fn     <= 3'd2;
                fk     <= 0;
                st     <= S_FETCH;
            end else
                st <= S_C;
            S_C: if (!c_fin && !newline && c_ready && cblk < arrived) begin
                chroma <= 1'b1;
                fbase  <= {cblk[1:0], 6'd32} + {4'd0, cbst[1], cbst[0], 2'b00};  // 32 + 8*comp + 4*half
                fstep  <= 3'd1;
                fn     <= 3'd4;
                fk     <= 0;
                st     <= S_FETCH;
            end else
                st <= S_GAP;
            S_GAP: st <= (l_fin && c_fin) ? S_E0 : S_L;
            S_FETCH: begin
                raddr <= fbase + fk * fstep;
                if (fk >= 3'd2) begin
                    wv[{1'b0, fj[1:0]}] <= rdata;
                    wv[{1'b1, fj[1:0]}] <= rdatar;
                end
                fk <= fk + 1'b1;
                if (fk == fn + 1) begin
                    sk <= 0;
                    st <= S_STROBE;
                end
            end
            S_STROBE: begin
                if (!chroma) begin
                    y_strobe <= 1'b1;
                    y_data   <= ws[{sk[1:0], 5'd0} +: 32];
                    y_ref    <= wsr[{sk[1:0], 5'd0} +: 32];
                    newslice <= 1'b0;
                    newline  <= 1'b0;
                end else begin
                    c_strobe <= 1'b1;
                    c_data   <= wc[{cm, sk[0], 5'd0} +: 32];
                    c_ref    <= wcr[{cm, sk[0], 5'd0} +: 32];
                end
                sk <= sk + 1'b1;
                if (sk == 3'd7) begin
                    if (!chroma) begin
                        lb <= lb + 1'b1;
                        st <= S_C;
                        if (lb == 3'd7) begin                  // macroblock done
                            lm <= ~lm;
                            if (lm) begin
                                lblk      <= lblk + 1'b1;
                                luma_done <= lblk + 1'b1;
                            end
                            if (lmb == MBW - 1) begin          // row done
                                lmb <= 0;
                                lrow <= lrow + 1'b1;
                                if (lrow == rows - 1) l_fin <= 1'b1;
                                st <= S_WX;
                            end else
                                lmb <= lmb + 1'b1;
                        end
                    end else begin
                        cbst <= cbst + 1'b1;
                        st   <= S_GAP;
                        if (cbst == 2'd3) begin                // macroblock done
                            cm   <= ~cm;
                            cmbs <= cmbs + 1'b1;
                            if (cm) begin
                                cblk        <= cblk + 1'b1;
                                chroma_done <= cblk + 1'b1;
                            end
                            if (cmbs == nmbs - 1) c_fin <= 1'b1;
                        end
                    end
                end
            end
            S_WX: if (xdone) begin
                newline <= 1'b1;
                // chroma restarts at the first macroblock of the new row
                cbst        <= 0;
                cm          <= 1'b0;
                cmbs        <= lrow * MBW;
                cblk        <= lrow * (MBW / 2);
                chroma_done <= lrow * (MBW / 2);
                c_fin       <= lrow == rows;
                st <= S_C;
            end
            // ---- end of slice
            S_E0: if (xdone) begin
                cnt <= 0;
                st  <= S_E1;
            end
            S_E1: begin
                cnt <= cnt + 1'b1;
                if (cnt == ALIGN_WAIT - 1) begin
                    align <= 1'b1;
                    tseen <= 1'b0;
                    cnt   <= 0;
                    st    <= S_E2;
                end
            end
            S_E2: begin                                   // ALIGN for 2 CLK2 cycles
                cnt <= cnt + 1'b1;
                if (cnt == 1) begin
                    align <= 1'b0;
                    st    <= S_E3;
                end
            end
            S_E3: if (tseen || tdone) begin   // NEWLINE stays high, as in h264topsim
                busy <= 1'b0;
                st   <= S_IDLE;
            end
            default: st <= S_IDLE;
        endcase
    end
endmodule
`default_nettype wire
