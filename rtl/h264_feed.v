// -----------------------------------------------------------------------------
// h264_feed: reads complete frames from the DDR3 frame buffer (framebuf, read
// side; layout in fb_writer.v) for two hardh264 encoders that share each
// picture: encoder 0 the macroblock rows 0..SPLIT-1 (slice 0), encoder 1 the
// rows SPLIT..end (slice 1). Runs on the encoders' CLK2.
//
// A new frame starts when both encoders are idle and framebuf has published
// a frame not encoded yet (frames that complete meanwhile are skipped, the
// newest wins). Each encoder has a 4-block buffer in its h264_mbseq; a block
// (2 macroblocks, 48 words, see h264_mbseq.v) is requested when a slot is
// free. Requests go one block at a time, taking turns between the encoders;
// the data comes back in request order and a small queue says which encoder
// each block belongs to. At most 8 blocks (384 words) are in flight, below
// framebuf's limit of 448.
//
// P frames (stage 4): every GOP-th frame is an IDR picture, the others are P
// pictures predicted from the previous picture's reconstruction (zero
// motion). The encoders write their reconstruction (h264_refwr) into one of
// two reference buffers, REF_BUF and REF_BUF+1 (same layout as the input
// buffers), alternating per frame; a P frame reads the other one. A P block
// is 96 words (48 input + 48 reference at the same place), so then at most
// 4 blocks are in flight. A new frame also waits until the reference
// writers have nothing pending (ref_busy), so its reads see the last frame.
// -----------------------------------------------------------------------------
`default_nettype none
module h264_feed #(
    parameter integer IMG_W      = 1280,
    parameter integer IMG_H      = 720,
    parameter integer LINE_LOG2  = 11,
    parameter integer BUF_LOG2   = 22,
    parameter integer SPLIT      = 22,    // macroblock rows of slice 0
    parameter integer ALIGN_WAIT = 128,
    parameter integer GOP        = 60,    // pictures per IDR (1 = all IDR)
    parameter integer REF_BUF    = 4      // reference buffers REF_BUF, REF_BUF+1
) (
    input  wire         clk,              // CLK2
    input  wire         rst,
    // framebuf read side
    input  wire [1:0]   done_buf,
    input  wire         done_toggle,
    output reg  [1:0]   rd_buf = 2'd3,
    output reg  [23:0]  q_addr = 24'd0,
    output reg          q_valid = 1'b0,
    input  wire [127:0] r_data,
    input  wire         r_valid,
    output wire         r_pop,
    // encoders (index 0 = top slice)
    output wire [1:0]   newslice,
    output wire [1:0]   newline,
    output wire [63:0]  y_data,           // {enc1, enc0}
    output wire [63:0]  y_ref,
    output wire [1:0]   y_strobe,
    input  wire [1:0]   y_ready,
    output wire [63:0]  c_data,
    output wire [63:0]  c_ref,
    output wire [1:0]   c_strobe,
    input  wire [1:0]   c_ready,
    input  wire [1:0]   xdone,
    output wire [1:0]   align,
    input  wire [1:0]   tdone,
    output wire [1:0]   pslice,           // per encoder, stable for its slice
    // reference writers (h264_refwr)
    output reg          ref_start = 1'b0, // frame start (1 cycle after start): rec_buf valid
    output reg  [2:0]   rec_buf = 3'd0,   // buffer the reconstruction goes to
    input  wire         ref_busy,
    input  wire         enable,           // start new frames (else idle; then an IDR)
    // status
    output reg  [15:0]  frames = 16'd0,   // pictures encoded (wraps)
    output reg  [15:0]  pframes = 16'd0,  // ... of them P pictures
    output wire         busy
);
    localparam integer MBW = IMG_W / 16;
    localparam integer MBH = IMG_H / 16;
    localparam integer P   = MBW / 2;                     // blocks per row
    localparam integer LW  = LINE_LOG2 - 4;
    localparam [23:0]  CH_BASE_W = 24'd1 << (BUF_LOG2 - 5);
    localparam [23:0]  CR_OFF_W  = 24'd1 << (LINE_LOG2 - 5);
    localparam [11:0]  NB0 = SPLIT * P;                  // blocks per slice
    localparam [11:0]  NB1 = (MBH - SPLIT) * P;
    localparam [7:0]   R0  = SPLIT;                      // macroblock rows per slice
    localparam [7:0]   R1  = MBH - SPLIT;

    // ---------------- sequencers
    reg          start = 1'b0;
    wire [1:0]   sbusy;
    reg  [11:0]  arrived [0:1];          // blocks in each sequencer's buffer
    reg  [11:0]  wblk [0:1];             // blocks received (one cycle ahead)
    wire [11:0]  ldone [0:1];
    wire [11:0]  cdone [0:1];
    reg          b_we0 = 1'b0, b_we1 = 1'b0;
    reg  [8:0]   b_waddr = 9'd0;
    reg          p_cur = 1'b0;           // this frame is P
    reg  [127:0] b_wdata = 128'd0;

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : g_seq
        h264_mbseq #(.MBW(MBW), .ALIGN_WAIT(ALIGN_WAIT)) u_seq (
            .clk(clk), .rst(rst), .start(start),
            .rows(g == 0 ? R0 : R1), .pslice_in(p_cur), .pslice(pslice[g]), .busy(sbusy[g]),
            .b_we(g == 0 ? b_we0 : b_we1), .b_waddr(b_waddr), .b_wdata(b_wdata),
            .arrived(arrived[g]), .luma_done(ldone[g]), .chroma_done(cdone[g]),
            .newslice(newslice[g]), .newline(newline[g]),
            .y_data(y_data[32*g +: 32]), .y_ref(y_ref[32*g +: 32]),
            .y_strobe(y_strobe[g]), .y_ready(y_ready[g]),
            .c_data(c_data[32*g +: 32]), .c_ref(c_ref[32*g +: 32]),
            .c_strobe(c_strobe[g]), .c_ready(c_ready[g]),
            .xdone(xdone[g]), .align(align[g]), .tdone(tdone[g])
        );
    end endgenerate
    assign busy = |sbusy || start;

    // ---------------- frame start: I or P, buffers
    reg        seen = 1'b0, busy_d = 1'b0, ref_ok = 1'b0;
    reg [7:0]  gop_n = 8'd0;              // pictures since the IDR
    reg [2:0]  ref_rd = 3'd0;             // reference read by this frame
    always @(posedge clk) begin
        start     <= 1'b0;
        ref_start <= start;                                        // rec_buf is updated by then
        busy_d    <= |sbusy;
        if (rst) begin
            seen <= 1'b0; rd_buf <= 2'd3; frames <= 16'd0; pframes <= 16'd0;
            ref_ok <= 1'b0; gop_n <= 8'd0; p_cur <= 1'b0; rec_buf <= REF_BUF;
        end else begin
            if (busy_d && !(|sbusy)) begin                         // both slices done
                frames <= frames + 1'b1;
                if (p_cur) pframes <= pframes + 1'b1;
            end
            if (!enable)
                ref_ok <= 1'b0;                                    // restart with an IDR
            else if (!busy && !ref_busy && done_toggle != seen && done_buf != 2'd3) begin
                seen      <= done_toggle;
                rd_buf    <= done_buf;
                start     <= 1'b1;
                p_cur     <= ref_ok && gop_n != 8'd0 && GOP > 1;
                if (!(ref_ok && gop_n != 8'd0 && GOP > 1))                 // I: count from 1
                    gop_n <= GOP > 1 ? 8'd1 : 8'd0;
                else                                                       // P
                    gop_n <= gop_n == GOP - 1 ? 8'd0 : gop_n + 1'b1;
                ref_rd    <= rec_buf;                              // last frame's reconstruction
                rec_buf   <= rec_buf == REF_BUF ? REF_BUF + 1 : REF_BUF;
                ref_ok    <= 1'b1;
            end
        end
    end

    // ---------------- block requests
    // route queue: encoder of each block in flight (8 deep)
    reg  [7:0]  rq = 8'd0;
    reg  [3:0]  rq_n = 4'd0;
    reg  [11:0] issued [0:1];
    reg  [7:0]  irow [0:1];               // absolute macroblock row
    reg  [7:0]  ipair [0:1];
    reg         gen = 1'b0, ge = 1'b0, turn = 1'b0;
    reg  [6:0]  gw = 7'd0;
    reg  [7:0]  grow = 0, gpair = 0;
    wire [11:0] used0 = issued[0] - (ldone[0] < cdone[0] ? ldone[0] : cdone[0]);
    wire [11:0] used1 = issued[1] - (ldone[1] < cdone[1] ? ldone[1] : cdone[1]);
    wire        room = !p_cur || rq_n < 4'd4;                 // P: 4 x 96 words in flight
    wire        can0 = room && sbusy[0] && issued[0] < NB0 && used0 < 12'd4;
    wire        can1 = room && sbusy[1] && issued[1] < NB1 && used1 < 12'd4;

    reg  [6:0]  rw = 7'd0;
    wire [6:0]  wlast = p_cur ? 7'd95 : 7'd47;              // last word of a block
    wire        rhead = rq[0];
    wire        push_rq = !gen && (can0 || can1);
    assign      r_pop = r_valid;
    wire        blk_end = r_valid && rw == wlast;
    // word gw of a block: 0..47 input picture, 48..95 reference (same layout)
    wire        gref = gw >= 7'd48;
    wire [5:0]  gx = gref ? gw[5:0] - 6'd48 : gw[5:0];
    wire [2:0]  gbuf = gref ? ref_rd : {1'b0, rd_buf};
    wire [23:0] bbase = {{(24-3-(BUF_LOG2-4)){1'b0}}, gbuf, {(BUF_LOG2-4){1'b0}}};
    wire [3:0]  gl = gx[4:1];
    wire [23:0] ya = bbase + ({16'd0, grow, gl} << LW) + {15'd0, gpair, gx[0]};
    wire [23:0] ca = bbase + CH_BASE_W + ({16'd0, grow, gx[2:0]} << LW) + {16'd0, gpair}
                     + (gx[3] ? CR_OFF_W : 24'd0);

    always @(posedge clk) begin
        q_valid <= 1'b0;
        if (rst || start) begin
            issued[0] <= 0; issued[1] <= 0;
            irow[0] <= 0; irow[1] <= R0;
            ipair[0] <= 0; ipair[1] <= 0;
            gen <= 1'b0;
        end else if (!gen) begin
            if (can0 || can1) begin
                ge   <= (can0 && can1) ? turn : can1;
                turn <= ~((can0 && can1) ? turn : can1);
                gen  <= 1'b1;
                gw   <= 7'd0;
                grow  <= irow[(can0 && can1) ? turn : can1];
                gpair <= ipair[(can0 && can1) ? turn : can1];
            end
        end else begin
            q_addr  <= gx[5] ? ca : ya;
            q_valid <= 1'b1;
            gw      <= gw + 1'b1;
            if (gw == wlast) begin
                gen <= 1'b0;
                issued[ge] <= issued[ge] + 1'b1;
                if (ipair[ge] == P - 1) begin
                    ipair[ge] <= 0;
                    irow[ge]  <= irow[ge] + 1'b1;
                end else
                    ipair[ge] <= ipair[ge] + 1'b1;
            end
        end
    end

    // ---------------- route returned words into the sequencers' buffers
    always @(posedge clk) begin
        b_we0 <= 1'b0;
        b_we1 <= 1'b0;
        if (rst || start) begin
            arrived[0] <= 0; arrived[1] <= 0;
            wblk[0] <= 0; wblk[1] <= 0;
            rw <= 7'd0;
        end else begin
            // the sequencer sees a block one cycle after its last word was
            // received, i.e. once that word is written into its buffer
            arrived[0] <= wblk[0];
            arrived[1] <= wblk[1];
            if (blk_end) wblk[rhead] <= wblk[rhead] + 1'b1;
            if (r_valid) begin
                b_waddr <= {wblk[rhead][1:0], rw};      // slot * 128 + word
                b_wdata <= r_data;
                b_we0   <= !rhead;
                b_we1   <= rhead;
                rw      <= blk_end ? 7'd0 : rw + 1'b1;
            end
        end
    end

    // route queue push (block request starts) / pop (block data complete)
    always @(posedge clk) begin
        if (rst || start) begin
            rq_n <= 4'd0;
        end else begin
            case ({push_rq, blk_end})
                2'b10: begin
                    rq[rq_n] <= (can0 && can1) ? turn : can1;
                    rq_n <= rq_n + 1'b1;
                end
                2'b01: begin
                    rq <= {1'b0, rq[7:1]};
                    rq_n <= rq_n - 1'b1;
                end
                2'b11: begin
                    rq <= {1'b0, rq[7:1]};
                    rq[rq_n - 1'b1] <= (can0 && can1) ? turn : can1;
                end
                default: ;
            endcase
        end
    end
endmodule
`default_nettype wire
