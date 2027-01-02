`timescale 1ns/1ps
`include "pcie6_flit_layout.vh"

// Packetize up to three AXI4-Stream beats into one custom FLIT.
module pcie6_link_layer #(
    parameter IN_DATA_W = 512,
    parameter OUT_DATA_W = 256
)(
    input  wire                    clk,
    input  wire                    rst,
    input  wire [IN_DATA_W-1:0]    raw_tdata,
    input  wire [IN_DATA_W/8-1:0]  raw_tkeep,
    input  wire                    raw_tvalid,
    input  wire                    raw_tlast,
    input  wire                    raw_tsrc,
    output wire                    raw_tready,
    output wire [OUT_DATA_W-1:0]   flit_tdata,
    output wire                    flit_tvalid,
    output wire                    flit_tstart,
    output wire                    flit_tend,
    input  wire                    flit_tready
);

    // The wire format has fixed-width fields. Reject incompatible parameter
    // overrides during elaboration, before Verilog can truncate a stream.
    generate
        if (IN_DATA_W != 512 || OUT_DATA_W != 256) begin : unsupported_width
            bridge_requires_512_bit_axi_64_bit_keep_and_256_bit_link invalid_configuration();
        end
    endgenerate

    localparam [2:0] ACCUM = 0, CRC_LOAD = 1, CRC = 2,
                     FEC_STAGE1 = 3, FEC_STAGE2 = 4, SEND = 5;

    reg [2:0] state;
    reg [1:0] input_index;
    reg [2:0] word_index;
    reg [15:0] sequence_number;
    reg [`BRIDGE_FLIT_BITS-1:0] flit;
    reg [255:0] crc_word;
    reg [31:0] crc_state;
    wire [31:0] crc_next;
    wire [11:0] parity;
    wire [`BRIDGE_FLIT_BITS-1:0] encoded_flit = {flit[2047:2044], parity, flit[2031:0]};

    assign raw_tready = !rst && state == ACCUM;
    assign flit_tvalid = !rst && state == SEND;
    assign flit_tdata = encoded_flit[word_index*256 +: 256];
    assign flit_tstart = flit_tvalid && word_index == 3'd0;
    assign flit_tend = flit_tvalid && word_index == 3'd7;

    wire [511:0] masked_data;
    genvar lane;
    generate
        for (lane = 0; lane < 64; lane = lane + 1) begin : mask_lane
            assign masked_data[lane*8 +: 8] = raw_tkeep[lane] ? raw_tdata[lane*8 +: 8] : 8'd0;
        end
    endgenerate

    pcie6_flit_crc_step u_crc (
        .crc_in(crc_state), .word_data(crc_word),
        .last_word(word_index == 3'd7), .crc_out(crc_next)
    );

    pcie6_fec_encoder_pipe u_fec (
        .clk(clk), .rst(rst),
        .data_in({flit[2047:2044], flit[2031:0]}), .parity_out(parity)
    );

    always @(posedge clk) begin
        if (rst) begin
            state <= ACCUM;
            input_index <= 2'd0;
            word_index <= 3'd0;
            sequence_number <= 16'd0;
            flit <= 0;
            crc_word <= 256'd0;
            crc_state <= 32'hffffffff;
        end else begin
            case (state)
                ACCUM: if (raw_tvalid && raw_tready) begin
                    flit[input_index*512 +: 512] <= masked_data;
                    flit[`BRIDGE_KEEP_BASE + input_index*64 +: 64] <= raw_tkeep;
                    if (raw_tlast || input_index == 2'd2) begin
                        flit[`BRIDGE_SEQ_RANGE] <= sequence_number;
                        flit[`BRIDGE_COUNT_RANGE] <= input_index + 2'd1;
                        flit[`BRIDGE_EOP_BIT] <= raw_tlast;
                        flit[`BRIDGE_SOURCE_BIT] <= raw_tsrc;
                        sequence_number <= sequence_number + 16'd1;
                        input_index <= 2'd0;
                        state <= CRC_LOAD;
                    end else begin
                        input_index <= input_index + 2'd1;
                    end
                end
                CRC_LOAD: begin
                    crc_word <= flit[255:0];
                    crc_state <= 32'hffffffff;
                    word_index <= 3'd0;
                    state <= CRC;
                end
                CRC: begin
                    crc_state <= crc_next;
                    word_index <= word_index + 3'd1;
                    if (word_index == 3'd7) begin
                        flit[`BRIDGE_CRC_RANGE] <= ~crc_next;
                        state <= FEC_STAGE1;
                    end else begin
                        crc_word <= flit[(word_index + 1)*256 +: 256];
                    end
                end
                FEC_STAGE1: state <= FEC_STAGE2;
                FEC_STAGE2: state <= SEND;
                SEND: if (flit_tready) begin
                    word_index <= word_index + 3'd1;
                    if (word_index == 3'd7) begin
                        flit <= 0;
                        state <= ACCUM;
                    end
                end
                default: state <= ACCUM;
            endcase
        end
    end
endmodule
