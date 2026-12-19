// -----------------------------------------------------------------------------
// udp_mjpeg_streamer: sends MJPEG as UDP packets on a GMII-style byte stream
// (125 MHz, 1 byte/clock = 1 Gb/s). Two payload sources, chosen per packet:
//
//  live = 0: test ROM. Every FRAME_PERIOD_CYC the next pre-compressed JPEG
//            frame (frames listed in IDX_FILE) is split into UDP datagrams of
//            up to MAX_PAYLOAD bytes.
//  live = 1: jpeg_packetizer. Each descriptor (length, last-of-frame) becomes
//            one datagram; its bytes are popped from the packetizer's FIFO.
//            Sent as soon as they are ready (the encoder sets the frame rate).
//
// Telemetry (telemetry.v): when tlm_req is high, the TLM_BYTES record on tlm_data
// goes out as one datagram to TLM_PORT, ahead of the next video packet (under
// 1 us of line time; in ROM mode it waits for the end of the JPEG frame).
//
// The payload is the raw JPEG byte stream (no extra header), so a receiver
// just concatenates the datagrams and cuts frames at the JPEG SOI (FF D8) /
// EOI (FF D9) markers - "ffplay -f mjpeg udp://..." works as-is.
//
// Packet on the wire: preamble(7) SFD | Ethernet(14) | IPv4(20, DF, TTL 64,
// header checksum) | UDP(8, checksum 0 = unused, legal for IPv4) | payload |
// FCS(4, CRC-32). Default destination: broadcast MAC + 255.255.255.255, so the
// PC needs no ARP entry (give its wired port a static IP in SRC_IP's subnet so
// reverse-path filtering accepts the source address).
//
// Byte pipeline: position p -> (ROM address | header byte) -> 2-cycle ROM ->
// mux -> output register + CRC. The CRC register already contains the last
// payload byte when the first FCS slot reaches the output stage.
// -----------------------------------------------------------------------------
`default_nettype none
module udp_mjpeg_streamer #(
    parameter         MEM_FILE         = "test_mjpeg.mem",
    parameter         IDX_FILE         = "test_mjpeg_idx.mem",
    parameter integer N_FRAMES         = 5,
    parameter integer ROM_DEPTH        = 131072,
    parameter integer FRAME_PERIOD_CYC = 125_000_000 / 30,
    parameter integer FRAME_REPEAT     = 1,           // send each ROM frame N times
    parameter integer ALT_PERIOD_CYC   = FRAME_PERIOD_CYC, // used while alt_rate = 1
    parameter integer ALT_REPEAT       = FRAME_REPEAT,
    parameter integer MAX_PAYLOAD      = 1400,
    parameter integer IFG_CYC          = 16,          // >= 12 byte times
    parameter [47:0]  SRC_MAC          = 48'h02_00_00_00_00_01,
    parameter [47:0]  DST_MAC          = 48'hFF_FF_FF_FF_FF_FF,
    parameter [31:0]  SRC_IP           = {8'd192, 8'd168, 8'd1, 8'd128},
    parameter [31:0]  DST_IP           = {8'd255, 8'd255, 8'd255, 8'd255},
    parameter [15:0]  SRC_PORT         = 16'd5000,
    parameter [15:0]  DST_PORT         = 16'd5000,
    parameter [15:0]  TLM_PORT         = 16'd5010,
    parameter integer TLM_BYTES        = 64           // telemetry record size
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       enable,
    input  wire       alt_rate,     // 0: FRAME_PERIOD/REPEAT, 1: ALT_* (synchronous)
    input  wire       live,         // 0: test ROM, 1: live packets (synchronous)
    input  wire        pk_valid,
    input  wire [10:0] pk_len,
    input  wire        pk_last,
    output reg         pk_pop,
    input  wire [7:0]  pb_data,
    output reg         pb_pop,
    input  wire         tlm_req,    // telemetry record ready (held until tlm_ack)
    input  wire [8*TLM_BYTES-1:0] tlm_data,   // top byte = first byte on the wire
    output reg          tlm_ack,
    output reg  [7:0] txd    = 8'd0,
    output reg        tx_en  = 1'b0,
    output reg [15:0] frames_sent = 16'd0
);
    initial pk_pop = 1'b0;
    initial tlm_ack = 1'b0;
    localparam integer AW  = $clog2(ROM_DEPTH);
    localparam integer HDR = 50;                 // preamble+SFD+ETH+IP+UDP

    // ----------------------------------------------------------- ROMs
    (* rom_style = "block" *) reg [7:0] rom [0:ROM_DEPTH-1];
    reg [19:0] idx [0:2*N_FRAMES-1];             // {offset, length} per frame
    initial begin
        $readmemh(MEM_FILE, rom);
        $readmemh(IDX_FILE, idx);
    end

    reg  [AW-1:0] rom_addr;
    reg  [7:0]    rom_q1 = 8'd0, rom_q2 = 8'd0;
    always @(posedge clk) begin
        rom_q1 <= rom[rom_addr];
        rom_q2 <= rom_q1;                        // BRAM output register
    end

    // ----------------------------------------------------------- frame timer
    localparam integer MAX_PER = (ALT_PERIOD_CYC > FRAME_PERIOD_CYC) ? ALT_PERIOD_CYC : FRAME_PERIOD_CYC;
    localparam integer MAX_REP = (ALT_REPEAT > FRAME_REPEAT) ? ALT_REPEAT : FRAME_REPEAT;
    localparam integer FT_W = $clog2(MAX_PER + 1);
    wire [FT_W-1:0] period_m1 = alt_rate ? ALT_PERIOD_CYC - 1 : FRAME_PERIOD_CYC - 1;
    reg [FT_W-1:0] ftimer = {FT_W{1'b0}};
    reg            frame_due = 1'b0;

    // ----------------------------------------------------------- control
    localparam [2:0] S_IDLE = 3'd0, S_PREP = 3'd1, S_SUM = 3'd2, S_FOLD = 3'd3,
                     S_TX = 3'd4, S_IFG = 3'd5;
    reg [2:0]  state = S_IDLE;
    reg [$clog2(N_FRAMES+1)-1:0] fr = 0;
    reg [$clog2(MAX_REP+1)-1:0] rep = 0;
    wire [$clog2(MAX_REP+1)-1:0] rep_m1 = alt_rate ? ALT_REPEAT - 1 : FRAME_REPEAT - 1;
    reg [19:0] fr_off = 20'd0, fr_len = 20'd0, sent = 20'd0;
    reg [10:0] plen = 11'd0;
    reg [AW-1:0] pk_base = {AW{1'b0}};
    reg [15:0] ip_total = 16'd0, ip_id = 16'd0, cks = 16'd0;
    reg [31:0] csum = 32'd0;
    reg [11:0] p = 12'd0;
    reg        live_r = 1'b0, live_last = 1'b0;   // packet source, last of frame
    reg [5:0]  ifg = 6'd0;
    reg         tlm_r  = 1'b0;                    // this packet is telemetry
    reg [8*TLM_BYTES-1:0] tlm_sh = {8*TLM_BYTES{1'b0}};

    localparam [31:0] CKS_CONST = 32'h4500 + 32'h4000 + 32'h4011 +
                                  SRC_IP[31:16] + SRC_IP[15:0] +
                                  DST_IP[31:16] + DST_IP[15:0];
    wire [19:0] remain   = fr_len - sent;
    wire [15:0] udp_len  = {5'd0, plen} + 16'd8;
    // Ethernet frames must be at least 60 bytes before the FCS (preamble + 60 =
    // byte 68): shorter ones (UDP payload < 18 bytes, e.g. a small last H.264
    // chunk) get zero padding; IP/UDP lengths keep the true size. Runts are
    // dropped silently by NICs and switches.
    wire [11:0] pay_end  = HDR + plen;           // first byte after the payload
    wire [11:0] fcs_pos  = pay_end < 12'd68 ? 12'd68 : pay_end;   // first FCS byte position
    wire [11:0] last_pos = fcs_pos + 3;

    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; ftimer <= 0; frame_due <= 1'b0; fr <= 0;
            ip_id <= 16'd0; frames_sent <= 16'd0; rep <= 0;
            tlm_ack <= 1'b0; pk_pop <= 1'b0;
        end else begin
            if (ftimer >= period_m1) begin          // >=: rate may change on the fly
                ftimer    <= 0;
                frame_due <= 1'b1;
            end else
                ftimer <= ftimer + 1'b1;

            pk_pop  <= 1'b0;
            tlm_ack <= 1'b0;
            case (state)
            S_IDLE: if (tlm_req && !tlm_ack && enable) begin
                tlm_r   <= 1'b1;
                live_r  <= 1'b0;
                tlm_sh  <= tlm_data;
                tlm_ack <= 1'b1;
                plen    <= TLM_BYTES[10:0];
                state   <= S_SUM;
            end else if (live && enable) begin
                tlm_r     <= 1'b0;
                frame_due <= 1'b0;
                live_r    <= 1'b1;
                if (pk_valid && !pk_pop) begin
                    plen      <= pk_len;
                    live_last <= pk_last;
                    pk_pop    <= 1'b1;
                    state     <= S_SUM;
                end
            end else if (frame_due && enable) begin
                tlm_r     <= 1'b0;
                live_r    <= 1'b0;
                frame_due <= 1'b0;
                fr_off    <= idx[2*fr];
                fr_len    <= idx[2*fr+1];
                sent      <= 20'd0;
                state     <= S_PREP;
            end
            S_PREP: begin
                plen     <= (remain > MAX_PAYLOAD) ? MAX_PAYLOAD[10:0] : remain[10:0];
                pk_base  <= fr_off[AW-1:0] + sent[AW-1:0];
                sent     <= sent + ((remain > MAX_PAYLOAD) ? MAX_PAYLOAD : remain);
                state    <= S_SUM;
            end
            S_SUM: begin
                ip_total <= {5'd0, plen} + 16'd28;
                csum     <= CKS_CONST + {5'd0, plen} + 32'd28 + ip_id;
                state    <= S_FOLD;
            end
            S_FOLD: begin
                cks   <= ~(csum[15:0] + csum[31:16] + {15'd0, (({1'b0, csum[15:0]} + csum[31:16]) > 17'hFFFF)});
                p     <= 12'd0;
                state <= S_TX;
            end
            S_TX: begin
                p <= p + 1'b1;
                if (tlm_r && p >= HDR) tlm_sh <= tlm_sh << 8;
                if (p == last_pos) begin
                    ifg   <= IFG_CYC + 3;        // + pipeline flush
                    state <= S_IFG;
                end
            end
            S_IFG: begin
                ifg <= ifg - 1'b1;
                if (ifg == 0) begin
                    ip_id <= ip_id + 1'b1;
                    if (tlm_r)
                        state <= S_IDLE;
                    else if (live_r) begin
                        if (live_last) frames_sent <= frames_sent + 1'b1;
                        state <= S_IDLE;
                    end else if (sent < fr_len)
                        state <= S_PREP;
                    else begin
                        if (rep >= rep_m1) begin
                            rep <= 0;
                            fr  <= (fr == N_FRAMES - 1) ? 0 : fr + 1'b1;
                        end else
                            rep <= rep + 1'b1;
                        frames_sent <= frames_sent + 1'b1;
                        state       <= S_IDLE;
                    end
                end
            end
            default: state <= S_IDLE;
            endcase
        end
    end

    // ----------------------------------------------------------- stage A (comb)
    localparam [1:0] K_NONE = 2'd0, K_PRE = 2'd1, K_DATA = 2'd2, K_FCS = 2'd3;
    reg [1:0] a_kind;
    reg       a_pay;
    reg [7:0] a_byte;
    reg [1:0] a_fcs;

    function [7:0] mac_byte(input [47:0] m, input [2:0] i);   // i = 0 first on wire
        mac_byte = m[47 - 8*i -: 8];
    endfunction
    function [7:0] ip_byte(input [31:0] a, input [1:0] i);
        ip_byte = a[31 - 8*i -: 8];
    endfunction

    always @* begin
        a_kind   = K_NONE;
        a_pay    = 1'b0;
        a_byte   = 8'h00;
        a_fcs    = 2'd0;
        pb_pop   = 1'b0;
        rom_addr = pk_base + (p - HDR);
        if (state == S_TX) begin
            a_kind = K_DATA;
            if (p < 7)                 begin a_kind = K_PRE; a_byte = 8'h55; end
            else if (p == 7)           begin a_kind = K_PRE; a_byte = 8'hD5; end
            else if (p < 14)           a_byte = mac_byte(DST_MAC, p - 8);
            else if (p < 20)           a_byte = mac_byte(SRC_MAC, p - 14);
            else if (p == 20)          a_byte = 8'h08;
            else if (p == 21)          a_byte = 8'h00;
            else if (p < HDR) begin
                case (p)
                    22: a_byte = 8'h45;            23: a_byte = 8'h00;
                    24: a_byte = ip_total[15:8];   25: a_byte = ip_total[7:0];
                    26: a_byte = ip_id[15:8];      27: a_byte = ip_id[7:0];
                    28: a_byte = 8'h40;            29: a_byte = 8'h00;     // DF
                    30: a_byte = 8'h40;            31: a_byte = 8'h11;     // TTL, UDP
                    32: a_byte = cks[15:8];        33: a_byte = cks[7:0];
                    34, 35, 36, 37: a_byte = ip_byte(SRC_IP, p - 34);
                    38, 39, 40, 41: a_byte = ip_byte(DST_IP, p - 38);
                    42: a_byte = SRC_PORT[15:8];   43: a_byte = SRC_PORT[7:0];
                    44: a_byte = tlm_r ? TLM_PORT[15:8] : DST_PORT[15:8];
                    45: a_byte = tlm_r ? TLM_PORT[7:0]  : DST_PORT[7:0];
                    46: a_byte = udp_len[15:8];    47: a_byte = udp_len[7:0];
                    default: a_byte = 8'h00;       // UDP checksum = 0
                endcase
            end
            else if (p >= pay_end && p < fcs_pos)
                a_byte = 8'h00;            // padding to the minimum frame size
            else if (p < fcs_pos) begin
                if (tlm_r)
                    a_byte = tlm_sh[8*TLM_BYTES-1 -: 8];
                else if (live_r) begin     // FWFT FIFO: byte now, pop it
                    a_byte = pb_data;
                    pb_pop = 1'b1;
                end else
                    a_pay  = 1'b1;         // ROM: data arrives 2 cycles later
            end
            else begin                 a_kind = K_FCS; a_fcs = p - fcs_pos; end
        end
    end

    // ----------------------------------------------------------- stages B, C
    reg [1:0] b_kind = K_NONE, c_kind = K_NONE;
    reg       b_pay = 1'b0, c_pay = 1'b0;
    reg [7:0] b_byte = 8'd0, c_byte = 8'd0;
    reg [1:0] b_fcs = 2'd0, c_fcs = 2'd0;
    always @(posedge clk) begin
        b_kind <= a_kind; b_pay <= a_pay; b_byte <= a_byte; b_fcs <= a_fcs;
        c_kind <= b_kind; c_pay <= b_pay; c_byte <= b_byte; c_fcs <= b_fcs;
    end
    wire [7:0] c_data = c_pay ? rom_q2 : c_byte;

    // ----------------------------------------------------------- output + CRC
    function [31:0] crc32_byte(input [31:0] c, input [7:0] d);   // reflected, poly EDB88320
        integer i; reg [31:0] x; begin
            x = c ^ {24'd0, d};
            for (i = 0; i < 8; i = i + 1)
                x = x[0] ? ((x >> 1) ^ 32'hEDB88320) : (x >> 1);
            crc32_byte = x;
        end
    endfunction

    reg [31:0] crc = 32'hFFFFFFFF;
    wire [31:0] fcs = ~crc;
    always @(posedge clk) begin
        tx_en <= (c_kind != K_NONE);
        case (c_kind)
            K_PRE:  begin txd <= c_byte; crc <= 32'hFFFFFFFF; end
            K_DATA: begin txd <= c_data; crc <= crc32_byte(crc, c_data); end
            K_FCS:  txd <= fcs[8*c_fcs +: 8];
            default: txd <= 8'h00;
        endcase
    end
endmodule
`default_nettype wire
