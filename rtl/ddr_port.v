// -----------------------------------------------------------------------------
// ddr_port: connects the frame buffer FIFOs to the MIG native port (ui_clk).
//   writes: {word_addr[23:0], data[127:0]} from an async FIFO (fb_writer)
//   reads:  word addresses from an async FIFO (h264_feed); the data goes back,
//           in request order, into another async FIFO. That FIFO is never
//           checked for space: the reader limits the words in flight.
// One word = one BL8 burst = 16 bytes; app_addr = word_addr * 8.
//
// MIG rule: write data (app_wdf_wren & app_wdf_rdy) and commands (app_en &
// app_rdy) are taken independently; data may run ahead of its command but
// must not lag behind it. Here the data runs at most 2 words ahead: their
// addresses wait in a 2-entry queue, and writes queued this way go first.
// A second write FIFO (w2_*, same format) is taken when the first is empty.
// -----------------------------------------------------------------------------
`default_nettype none
module ddr_port (
    input  wire         clk,                // ui_clk
    input  wire         rst,                // ui_clk_sync_rst
    input  wire         calib_done,
    // write FIFO (first word fall-through)
    input  wire [151:0] w_dout,
    input  wire         w_valid,
    output wire         w_pop,
    input  wire [151:0] w2_dout,
    input  wire         w2_valid,
    output wire         w2_pop,
    // read request FIFO (first word fall-through)
    input  wire [23:0]  q_dout,
    input  wire         q_valid,
    output wire         q_pop,
    // read data -> FIFO
    output wire [127:0] r_din,
    output wire         r_wr,
    // MIG native port
    output wire [27:0]  app_addr,
    output wire [2:0]   app_cmd,
    output wire         app_en,
    output wire [127:0] app_wdf_data,
    output wire         app_wdf_wren,
    output wire         app_wdf_end,
    output wire [15:0]  app_wdf_mask,
    input  wire         app_rdy,
    input  wire         app_wdf_rdy,
    input  wire [127:0] app_rd_data,
    input  wire         app_rd_data_valid
);
    reg         cal = 1'b0;
    reg  [23:0] aq0 = 24'd0, aq1 = 24'd0;   // addresses of words already written
    reg  [1:0]  an  = 2'd0;

    wire         wsrc = !w_valid;                // 1: second FIFO
    wire [151:0] wd   = wsrc ? w2_dout : w_dout;
    assign app_wdf_wren = cal && (w_valid || w2_valid) && an != 2'd2;
    assign app_wdf_data = wd[127:0];
    assign app_wdf_end  = 1'b1;
    assign app_wdf_mask = 16'h0000;
    wire   dtake        = app_wdf_wren && app_wdf_rdy;
    assign w_pop        = dtake && !wsrc;
    assign w2_pop       = dtake && wsrc;

    wire   wsel   = an != 2'd0;
    assign app_en   = cal && (wsel || q_valid);
    assign app_cmd  = wsel ? 3'b000 : 3'b001;
    assign app_addr = {1'b0, wsel ? aq0 : q_dout, 3'b000};
    wire   ctake  = app_en && app_rdy;
    wire   wdone  = ctake && wsel;
    assign q_pop  = ctake && !wsel;

    assign r_din  = app_rd_data;
    assign r_wr   = app_rd_data_valid;

    always @(posedge clk) begin
        cal <= calib_done && !rst;
        if (rst) begin
            an <= 2'd0;
        end else begin
            case ({dtake, wdone})
                2'b10: begin
                    if (an == 2'd0) aq0 <= wd[151:128];
                    else            aq1 <= wd[151:128];
                    an <= an + 1'b1;
                end
                2'b01: begin
                    aq0 <= aq1;
                    an  <= an - 1'b1;
                end
                2'b11: begin
                    if (an == 2'd1) aq0 <= wd[151:128];
                    else begin aq0 <= aq1; aq1 <= wd[151:128]; end
                end
                default: ;
            endcase
        end
    end
endmodule
`default_nettype wire
