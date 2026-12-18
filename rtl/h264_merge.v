// -----------------------------------------------------------------------------
// h264_merge: the two slice streams (h264_out entries {end, byte}, from async
// FIFOs, first word fall-through) -> chunks, one chunk = one UDP datagram
// (tlast at its end; jpeg_packetizer turns each into a packet, so the
// chunk must fit its MAX_PAYLOAD: 7 + CHUNK + 1 bytes).
//
// Chunk layout:
//   0   'H' (0x48)            magic
//   1   '4' (0x34)
//   2   slice                 0 = top, 1 = bottom
//   3-4 frame number          per slice, big-endian, wraps (both slices of a
//                             picture carry the same number)
//   5-6 chunk number          within the slice, big-endian, from 0
//   7.. payload               up to CHUNK bytes of the Annex-B stream
//   last  1 if this chunk ends the slice, else 0
// The receiver joins the payloads of chunks 0..last of slice 0, then of
// slice 1, and gets one complete access unit (SPS, PPS, two slices).
//
// Each source first goes into a FIFO of 2^AW entries that counts its bytes
// and slice ends, so a chunk only starts when it can be sent without gaps:
// CHUNK bytes are waiting, or the end of the slice is in the FIFO. The two
// sources take turns. Output has no backpressure (the packetizer takes a
// byte every cycle).
// -----------------------------------------------------------------------------
`default_nettype none
module h264_merge #(
    parameter integer CHUNK = 1384,
    parameter integer AW    = 12
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [8:0] s0_data,
    input  wire       s0_valid,
    output wire       s0_pop,
    input  wire [8:0] s1_data,
    input  wire       s1_valid,
    output wire       s1_pop,
    output reg  [7:0] m_tdata = 8'd0,
    output reg        m_tvalid = 1'b0,
    output reg        m_tlast = 1'b0,
    output reg [15:0] frames = 16'd0,   // complete pictures (bottom slice ends)
    output reg        overflow = 1'b0   // a source FIFO filled up (sticky)
);
    // ---------------- per-source counting FIFOs
    wire [8:0] q_dout [0:1];
    wire       q_valid [0:1];
    wire       q_full [0:1];
    wire       q_pop [0:1];
    reg  [AW:0] lvl [0:1];             // bytes (non-end entries) queued
    reg  [7:0]  ends [0:1];            // end entries queued
    wire [8:0]  in_data [0:1];
    wire        in_valid [0:1];
    assign in_data[0] = s0_data;  assign in_valid[0] = s0_valid;
    assign in_data[1] = s1_data;  assign in_valid[1] = s1_valid;
    assign s0_pop = s0_valid && !q_full[0];
    assign s1_pop = s1_valid && !q_full[1];

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : g_src
        wire push = in_valid[g] && !q_full[g];
        sync_fifo #(.W(9), .AW(AW)) u_q (
            .clk(clk), .rst(rst), .din(in_data[g]), .wr_en(push), .full(q_full[g]),
            .dout(q_dout[g]), .dout_valid(q_valid[g]), .rd_en(q_pop[g])
        );
        always @(posedge clk) begin
            if (rst) begin
                lvl[g] <= 0; ends[g] <= 8'd0;
            end else begin
                lvl[g]  <= lvl[g]  + (push && !in_data[g][8]) - (q_pop[g] && !q_dout[g][8]);
                ends[g] <= ends[g] + (push &&  in_data[g][8]) - (q_pop[g] &&  q_dout[g][8]);
            end
        end
    end endgenerate

    // ---------------- chunk former
    localparam [1:0] S_IDLE = 2'd0, S_HEAD = 2'd1, S_DATA = 2'd2, S_TAIL = 2'd3;
    reg  [1:0]  st = S_IDLE;
    reg         src = 1'b0, turn = 1'b0, last = 1'b0;
    reg  [2:0]  hi = 3'd0;
    reg  [10:0] n = 11'd0;
    reg  [15:0] fnum [0:1];
    reg  [15:0] cnum [0:1];
    initial begin fnum[0] = 0; fnum[1] = 0; cnum[0] = 0; cnum[1] = 0; end

    wire ready0 = lvl[0] >= CHUNK || ends[0] != 0;
    wire ready1 = lvl[1] >= CHUNK || ends[1] != 0;
    // in S_DATA the head entry is always there (counted before the start)
    wire take = st == S_DATA && q_valid[src];
    assign q_pop[0] = take && !src;
    assign q_pop[1] = take &&  src;
    wire [8:0] head = q_dout[src];

    reg [7:0] hbyte;
    always @(*) begin
        case (hi)
            3'd0: hbyte = 8'h48;
            3'd1: hbyte = 8'h34;
            3'd2: hbyte = {7'd0, src};
            3'd3: hbyte = fnum[src][15:8];
            3'd4: hbyte = fnum[src][7:0];
            3'd5: hbyte = cnum[src][15:8];
            default: hbyte = cnum[src][7:0];
        endcase
    end

    always @(posedge clk) begin
        m_tvalid <= 1'b0;
        m_tlast  <= 1'b0;
        if (rst) begin
            st <= S_IDLE; turn <= 1'b0; overflow <= 1'b0; frames <= 16'd0;
            fnum[0] <= 0; fnum[1] <= 0; cnum[0] <= 0; cnum[1] <= 0;
        end else begin
            if ((in_valid[0] && q_full[0]) || (in_valid[1] && q_full[1])) overflow <= 1'b1;
            case (st)
                S_IDLE: if (ready0 || ready1) begin
                    src  <= (ready0 && ready1) ? turn : ready1;
                    turn <= ~((ready0 && ready1) ? turn : ready1);
                    hi   <= 3'd0;
                    st   <= S_HEAD;
                end
                S_HEAD: begin
                    m_tdata  <= hbyte;
                    m_tvalid <= 1'b1;
                    hi       <= hi + 1'b1;
                    if (hi == 3'd6) begin
                        n  <= 11'd0;
                        st <= S_DATA;
                    end
                end
                S_DATA: if (q_valid[src]) begin
                    if (head[8]) begin                  // end of slice
                        last <= 1'b1;
                        st   <= S_TAIL;
                    end else begin
                        m_tdata  <= head[7:0];
                        m_tvalid <= 1'b1;
                        n        <= n + 1'b1;
                        if (n == CHUNK - 1) begin
                            last <= 1'b0;
                            st   <= S_TAIL;
                        end
                    end
                end
                S_TAIL: begin
                    m_tdata  <= {7'd0, last};
                    m_tvalid <= 1'b1;
                    m_tlast  <= 1'b1;
                    if (last) begin
                        cnum[src] <= 16'd0;
                        fnum[src] <= fnum[src] + 1'b1;
                        if (src) frames <= frames + 1'b1;
                    end else
                        cnum[src] <= cnum[src] + 1'b1;
                    st <= S_IDLE;
                end
            endcase
        end
    end
endmodule
`default_nettype wire
