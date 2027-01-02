`timescale 1ns/1ps
`include "pcie6_flit_layout.vh"

module pcie6_flit_depacketizer #(
    parameter OUT_DATA_W = 512,
    parameter OUT_KEEP_W = OUT_DATA_W / 8
)(
    input  wire                   clk,
    input  wire                   rst,
    input  wire [255:0]           flit_rx_data,
    input  wire                   flit_rx_valid,
    input  wire                   flit_rx_start,
    input  wire                   flit_rx_end,
    output wire                   flit_rx_ready,

    output wire [OUT_DATA_W-1:0]  m_axis_tdata,
    output wire [OUT_KEEP_W-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    output wire                   m_axis_tlast,
    output wire                   m_axis_tsrc,
    input  wire                   m_axis_tready,

    output reg                    fec_corrected,
    output reg                    fec_fatal,
    output reg                    crc_ok,
    output reg                    crc_err,
    output reg                    framing_err
);

    // The wire format has fixed-width fields. Reject incompatible parameter
    // overrides during elaboration, before Verilog can truncate a stream.
    generate
        if (OUT_DATA_W != 512 || OUT_KEEP_W != 64) begin : unsupported_width
            bridge_requires_512_bit_axi_64_bit_keep_and_256_bit_link invalid_configuration();
        end
    endgenerate

    localparam [1:0] IDLE = 0, CHECK_CRC = 1, OUTPUT_BEATS = 2;
    localparam [3:0] FIFO_DEPTH = 4'd8;

    reg [2:0] capture_index;
    reg [1791:0] capture_data;
    reg [`BRIDGE_FLIT_BITS-1:0] fifo_mem [0:FIFO_DEPTH-1];
    reg [2:0] write_ptr, read_ptr;
    reg [3:0] fifo_count;

    // Starting a FLIT reserves the free slot until the eighth word or an error.
    // No other producer can fill that slot during capture.
    assign flit_rx_ready = !rst && (capture_index != 3'd0 || fifo_count < FIFO_DEPTH);
    wire rx_transfer = flit_rx_valid && flit_rx_ready;
    wire fifo_push = rx_transfer && !flit_rx_start && flit_rx_end && capture_index == 3'd7;

    wire [`BRIDGE_FLIT_BITS-1:0] fifo_head = fifo_mem[read_ptr];
    wire [2035:0] corrected_data;
    wire corrected, uncorrectable;
    pcie6_fec_decoder u_fec (
        .data_in({fifo_head[2047:2044], fifo_head[2031:0]}),
        .parity_in(fifo_head[`BRIDGE_FEC_RANGE]),
        .data_out(corrected_data), .err_corrected(corrected), .err_fatal(uncorrectable)
    );

    reg [1:0] state;
    reg [2031:0] checked_flit;
    reg [2:0] crc_index;
    reg [1:0] output_index;
    reg [31:0] crc_state;
    wire [`BRIDGE_FLIT_BITS-1:0] crc_input = {16'd0, checked_flit};
    wire [255:0] crc_word = crc_input[crc_index*256 +: 256];
    wire [31:0] crc_next;

    pcie6_flit_crc_step u_crc (
        .crc_in(crc_state), .word_data(crc_word),
        .last_word(crc_index == 3'd7), .crc_out(crc_next)
    );

    wire [1:0] beat_count = checked_flit[`BRIDGE_COUNT_RANGE];
    wire last_beat = output_index + 2'd1 == beat_count;
    assign m_axis_tvalid = !rst && state == OUTPUT_BEATS;
    assign m_axis_tdata = checked_flit[output_index*512 +: 512];
    assign m_axis_tkeep = checked_flit[`BRIDGE_KEEP_BASE + output_index*64 +: 64];
    assign m_axis_tsrc = checked_flit[`BRIDGE_SOURCE_BIT];
    assign m_axis_tlast = m_axis_tvalid && last_beat && checked_flit[`BRIDGE_EOP_BIT];

    wire fifo_pop = state == IDLE && fifo_count != 4'd0;

    always @(posedge clk) begin
        if (rst) begin
            capture_index <= 3'd0;
            write_ptr <= 3'd0;
            read_ptr <= 3'd0;
            fifo_count <= 4'd0;
            state <= IDLE;
            checked_flit <= 0;
            crc_index <= 3'd0;
            output_index <= 2'd0;
            crc_state <= 32'hffffffff;
            fec_corrected <= 1'b0;
            fec_fatal <= 1'b0;
            crc_ok <= 1'b0;
            crc_err <= 1'b0;
            framing_err <= 1'b0;
        end else begin
            fec_corrected <= 1'b0;
            fec_fatal <= 1'b0;
            crc_ok <= 1'b0;
            crc_err <= 1'b0;
            framing_err <= 1'b0;

            if (rx_transfer) begin
                if (flit_rx_start && !flit_rx_end) begin
                    // A new start replaces any partial frame.
                    framing_err <= capture_index != 3'd0;
                    capture_data[255:0] <= flit_rx_data;
                    capture_index <= 3'd1;
                end else if (fifo_push) begin
                    fifo_mem[write_ptr] <= {flit_rx_data, capture_data};
                    write_ptr <= write_ptr + 3'd1;
                    capture_index <= 3'd0;
                end else if (capture_index == 3'd0 || capture_index == 3'd7 ||
                             flit_rx_end || flit_rx_start) begin
                    framing_err <= 1'b1;
                    capture_index <= 3'd0;
                end else begin
                    capture_data[capture_index*256 +: 256] <= flit_rx_data;
                    capture_index <= capture_index + 3'd1;
                end
            end

            case ({fifo_push, fifo_pop})
                2'b10: fifo_count <= fifo_count + 4'd1;
                2'b01: fifo_count <= fifo_count - 4'd1;
                default: ;
            endcase

            case (state)
                IDLE: if (fifo_pop) begin
                    read_ptr <= read_ptr + 3'd1;
                    if (uncorrectable) begin
                        fec_fatal <= 1'b1;
                    end else if (|corrected_data[2035:2032] || |corrected_data[1999:1748]) begin
                        // Reserved header, padding, and trailer bits must decode to zero.
                        framing_err <= 1'b1;
                    end else begin
                        checked_flit <= corrected_data[2031:0];
                        fec_corrected <= corrected;
                        crc_index <= 3'd0;
                        crc_state <= 32'hffffffff;
                        state <= CHECK_CRC;
                    end
                end
                CHECK_CRC: begin
                    crc_state <= crc_next;
                    crc_index <= crc_index + 3'd1;
                    if (crc_index == 3'd7) begin
                        state <= IDLE;
                        if (~crc_next != checked_flit[`BRIDGE_CRC_RANGE]) begin
                            crc_err <= 1'b1;
                        end else if (beat_count == 2'd0 ||
                                     (beat_count != 2'd3 && !checked_flit[`BRIDGE_EOP_BIT])) begin
                            framing_err <= 1'b1;
                        end else begin
                            crc_ok <= 1'b1;
                            output_index <= 2'd0;
                            state <= OUTPUT_BEATS;
                        end
                    end
                end
                OUTPUT_BEATS: if (m_axis_tready) begin
                    if (last_beat)
                        state <= IDLE;
                    else
                        output_index <= output_index + 2'd1;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
