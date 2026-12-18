// telemetry + udp_mjpeg_streamer as wired in hdmi2udp_top (cocotb wrapper)
`default_nettype none
module telemetry_top #(
    parameter MEM_FILE = "test_mjpeg.mem",
    parameter IDX_FILE = "test_mjpeg_idx.mem",
    parameter integer PERIOD_CYC = 3000
) (
    input  wire         clk, rst, enable, live,
    input  wire [247:0] mon,
    input  wire [49:0]  enc_diag,
    input  wire [7:0]   dip,
    input  wire [11:0]  temp_code,
    input  wire [82:0]  ddr,
    input  wire         pk_valid, pk_last,
    input  wire [10:0]  pk_len,
    output wire         pk_pop, pb_pop,
    input  wire [7:0]   pb_data,
    output wire [7:0]   txd,
    output wire         tx_en,
    output wire [15:0]  frames_sent
);
    wire req, ack; wire [639:0] data;
    telemetry #(.CLK_HZ(10_000), .PERIOD_CYC(PERIOD_CYC)) u_tlm (
        .clk(clk), .rst(rst), .mon(mon), .enc_diag(enc_diag), .dip(dip),
        .temp_code(temp_code), .frames_sent(frames_sent), .ddr(ddr), .req(req), .data(data), .ack(ack));
    udp_mjpeg_streamer #(.MEM_FILE(MEM_FILE), .IDX_FILE(IDX_FILE), .FRAME_PERIOD_CYC(30000), .TLM_BYTES(80)) u_tx (
        .clk(clk), .rst(rst), .enable(enable), .alt_rate(1'b0), .live(live),
        .pk_valid(pk_valid), .pk_len(pk_len), .pk_last(pk_last), .pk_pop(pk_pop),
        .pb_data(pb_data), .pb_pop(pb_pop), .tlm_req(req), .tlm_data(data), .tlm_ack(ack),
        .txd(txd), .tx_en(tx_en), .frames_sent(frames_sent));
endmodule
`default_nettype wire
