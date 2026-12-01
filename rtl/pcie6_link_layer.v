`timescale 1ns/1ps
// -----------------------------------------------------------------------------
// pcie6_link_layer.v -- PCIe Gen 6 Link Layer: Packetizer & Error Correction
//
// - Accepts 512-bit AXI4-Stream beats from crossbar with TKEEP and TLAST.
// - Packs 1..4 beats (zero-padding unused upper bytes/beats on short packets or
//   partial TKEEP) into fixed 256-Byte (2048-bit) FLITs.
// - Header bits in Beat 0 [31:0]:
//     [31]    : src (0=Network, 1=ML)
//     [30]    : eop (raw_tlast on closing beat of this FLIT)
//     [29:28] : last_beat (0..3 index of last valid 512b beat in FLIT)
//     [27:21] : last_nbytes (0..64 valid low bytes in last beat)
//     [20]    : reserved (0)
//     [19:16] : FEC[3:0]
//     [15:0]  : monotonic flit_seq
// - Beat 3 [263:256] ([1799:1792]): FEC[11:4]; [511:480] ([2047:2016]): ~CRC-32.
// - Serializes every FLIT as 8x256b PHY beats (flit_tstart..flit_tend).
// -----------------------------------------------------------------------------

module pcie6_link_layer #(
    parameter IN_DATA_W  = 512,
    parameter OUT_DATA_W = 256
)(
    input  wire                   clk,
    input  wire                   rst,

    // ---- Raw Internal Parallel Bus (512-bit) ----
    input  wire [IN_DATA_W-1:0]   raw_tdata,
    input  wire [IN_DATA_W/8-1:0] raw_tkeep,
    input  wire                   raw_tvalid,
    input  wire                   raw_tlast,
    input  wire                   raw_tsrc,
    output wire                   raw_tready,

    // ---- System-Synchronous 256-bit Bus ----
    output reg  [OUT_DATA_W-1:0]  flit_tdata,
    output reg                    flit_tvalid,
    output reg                    flit_tstart, // Start of 256-Byte FLIT (beat 0)
    output reg                    flit_tend,   // End of 256-Byte FLIT (beat 7)
    input  wire                   flit_tready
);

    localparam FLIT_BITS = 2048;

    localparam [2:0] S_ACCUM    = 3'd0;
    localparam [2:0] S_CRC_LOAD = 3'd1;
    localparam [2:0] S_CRC      = 3'd2;
    localparam [2:0] S_FEC1     = 3'd3;
    localparam [2:0] S_FEC2     = 3'd4;
    localparam [2:0] S_TX       = 3'd5;

    reg [2:0] state;
    reg [1:0] accum_cnt;      // 0..3 (1..4 beats of 512-bit)
    reg [2:0] crc_proc_idx;   // 0..7 (half-beat 256-bit index currently in crc_half_data_reg)
    reg [2:0] tx_cnt;         // 0..7 (8 beats of 256-bit)

    reg [FLIT_BITS-1:0]   flit_buffer;
    reg [IN_DATA_W/8-1:0] last_tkeep_reg;
    reg [3:0]             pop8_reg [0:7];
    reg [255:0]           crc_half_data_reg;
    reg [31:0]            crc_accum;
    reg [15:0]            flit_seq;

    // Mask invalid bytes by raw_tkeep (CRC and TKEEP popcount are pipelined post-S_ACCUM)
    reg [IN_DATA_W-1:0] raw_tdata_masked;
    integer b;
    always @* begin
        for (b = 0; b < IN_DATA_W/8; b = b + 1) begin
            raw_tdata_masked[b*8 +: 8] = raw_tkeep[b] ? raw_tdata[b*8 +: 8] : 8'h00;
        end
    end

    // Stage-1 Popcount: 4-bit LUT popcount combined into 8x 4-bit byte-group counts (2 LUT levels)
    function [2:0] pop4_fn;
        input [3:0] v;
        begin
            case (v)
                4'h0: pop4_fn = 3'd0;
                4'h1, 4'h2, 4'h4, 4'h8: pop4_fn = 3'd1;
                4'h3, 4'h5, 4'h6, 4'h9, 4'hA, 4'hC: pop4_fn = 3'd2;
                4'h7, 4'hB, 4'hD, 4'hE: pop4_fn = 3'd3;
                4'hF: pop4_fn = 3'd4;
                default: pop4_fn = 3'd0;
            endcase
        end
    endfunction

    reg [3:0] pop8_comb [0:7];
    integer p;
    always @* begin
        for (p = 0; p < 8; p = p + 1) begin
            pop8_comb[p] = {1'b0, pop4_fn(last_tkeep_reg[p*8 +: 4])}
                         + {1'b0, pop4_fn(last_tkeep_reg[p*8 + 4 +: 4])};
        end
    end

    // Stage-2 Popcount: balanced binary tree summing registered pop8_reg[0..7] -> 7-bit count
    wire [4:0] pop16_0 = {1'b0, pop8_reg[0]} + {1'b0, pop8_reg[1]};
    wire [4:0] pop16_1 = {1'b0, pop8_reg[2]} + {1'b0, pop8_reg[3]};
    wire [4:0] pop16_2 = {1'b0, pop8_reg[4]} + {1'b0, pop8_reg[5]};
    wire [4:0] pop16_3 = {1'b0, pop8_reg[6]} + {1'b0, pop8_reg[7]};
    wire [5:0] pop32_0 = {1'b0, pop16_0} + {1'b0, pop16_1};
    wire [5:0] pop32_1 = {1'b0, pop16_2} + {1'b0, pop16_3};
    wire [6:0] last_nvalid_comb = {1'b0, pop32_0} + {1'b0, pop32_1};

    // Prefetch mux for next 256-bit CRC half-beat (indices 1..7; half 0 is loaded in S_CRC_LOAD)
    wire [2:0] crc_next_idx = crc_proc_idx + 3'd1;
    reg [255:0] crc_half_mux;
    always @* begin
        case (crc_next_idx)
            3'd1:    crc_half_mux = flit_buffer[511:256];
            3'd2:    crc_half_mux = flit_buffer[767:512];
            3'd3:    crc_half_mux = flit_buffer[1023:768];
            3'd4:    crc_half_mux = flit_buffer[1279:1024];
            3'd5:    crc_half_mux = flit_buffer[1535:1280];
            3'd6:    crc_half_mux = flit_buffer[1791:1536];
            default: crc_half_mux = {32'd0, flit_buffer[2015:1800], 8'd0};
        endcase
    end

    wire [31:0] crc_half_next;

    // 256-bit CRC-32 over registered crc_half_data_reg (zero input mux/masking on CRC path)
    s2_crc32_beat #(.DATA_W(256)) u_crc256 (
        .crc_in   (crc_accum),
        .data     (crc_half_data_reg),
        .keep     ({32{1'b1}}),
        .crc_full (crc_half_next),
        .crc_part (),
        .nvalid   ()
    );

    // 2-stage pipelined [2048, 2036, 4] Extended Hamming FEC Encoder over all non-FEC FLIT bits
    wire [2035:0] fec_data_in = {
        flit_buffer[2047:1800],
        flit_buffer[1791:20],
        flit_buffer[15:0]
    };
    wire [11:0] fec_par;

    pcie6_fec_encoder_pipe u_fec_enc (
        .clk       (clk),
        .rst       (rst),
        .data_in   (fec_data_in),
        .parity_out(fec_par)
    );

    assign raw_tready = (state == S_ACCUM);
    wire raw_fire = raw_tvalid && raw_tready;

    integer r;
    always @(posedge clk) begin
        if (rst) begin
            state             <= S_ACCUM;
            accum_cnt         <= 2'd0;
            crc_proc_idx      <= 3'd0;
            tx_cnt            <= 3'd0;
            flit_buffer       <= {FLIT_BITS{1'b0}};
            last_tkeep_reg    <= {(IN_DATA_W/8){1'b0}};
            for (r = 0; r < 8; r = r + 1)
                pop8_reg[r]   <= 4'd0;
            crc_half_data_reg <= 256'd0;
            crc_accum         <= 32'hFFFFFFFF;
            flit_seq          <= 16'd0;
            flit_tdata        <= {OUT_DATA_W{1'b0}};
            flit_tvalid       <= 1'b0;
            flit_tstart       <= 1'b0;
            flit_tend         <= 1'b0;
        end else begin
            case (state)
                S_ACCUM: begin
                    if (flit_tready) begin
                        flit_tvalid <= 1'b0;
                        flit_tstart <= 1'b0;
                        flit_tend   <= 1'b0;
                    end

                    if (raw_fire) begin
                        if (accum_cnt == 2'd0) begin
                            flit_buffer[511:32]   <= raw_tdata_masked[511:32];
                            flit_buffer[31]       <= raw_tsrc;
                            flit_buffer[20:16]    <= 5'd0;
                            flit_buffer[15:0]     <= flit_seq;
                            flit_buffer[2015:512] <= 1504'd0;
                        end else if (accum_cnt == 2'd1) begin
                            flit_buffer[1023:512] <= raw_tdata_masked;
                        end else if (accum_cnt == 2'd2) begin
                            flit_buffer[1535:1024] <= raw_tdata_masked;
                        end else begin
                            flit_buffer[2015:1536] <= raw_tdata_masked[479:0];
                        end

                        if (accum_cnt == 2'd3 || raw_tlast) begin
                            flit_buffer[30:28] <= {raw_tlast, accum_cnt};
                            flit_buffer[27:21] <= 7'd0;
                            last_tkeep_reg     <= raw_tkeep;
                            crc_accum          <= 32'hFFFFFFFF;
                            accum_cnt          <= 2'd0;
                            flit_seq           <= flit_seq + 1'b1;
                            state              <= S_CRC_LOAD;
                            tx_cnt             <= 3'd0;
                        end else begin
                            accum_cnt <= accum_cnt + 1'b1;
                        end
                    end
                end

                S_CRC_LOAD: begin
                    if (flit_tready) begin
                        flit_tvalid <= 1'b0;
                        flit_tstart <= 1'b0;
                        flit_tend   <= 1'b0;
                    end
                    crc_half_data_reg <= {flit_buffer[255:32], flit_buffer[31], 15'd0, flit_buffer[15:0]};
                    for (r = 0; r < 8; r = r + 1)
                        pop8_reg[r]   <= pop8_comb[r];
                    crc_proc_idx      <= 3'd0;
                    state             <= S_CRC;
                end

                S_CRC: begin
                    if (flit_tready) begin
                        flit_tvalid <= 1'b0;
                        flit_tstart <= 1'b0;
                        flit_tend   <= 1'b0;
                    end
                    if (crc_proc_idx == 3'd0) begin
                        flit_buffer[27:21] <= last_nvalid_comb;
                    end
                    if (crc_proc_idx == {flit_buffer[29:28], 1'b1}) begin
                        flit_buffer[2047:2016] <= ~crc_half_next;
                        crc_accum              <= 32'hFFFFFFFF;
                        state                  <= S_FEC1;
                    end else begin
                        crc_accum         <= crc_half_next;
                        crc_half_data_reg <= crc_half_mux;
                        crc_proc_idx      <= crc_proc_idx + 3'd1;
                    end
                end

                S_FEC1: begin
                    if (flit_tready) begin
                        flit_tvalid <= 1'b0;
                        flit_tstart <= 1'b0;
                        flit_tend   <= 1'b0;
                    end
                    state <= S_FEC2;
                end

                S_FEC2: begin
                    if (flit_tready) begin
                        flit_tvalid <= 1'b0;
                        flit_tstart <= 1'b0;
                        flit_tend   <= 1'b0;
                    end
                    state <= S_TX;
                end

                S_TX: begin
                    if (!flit_tvalid || flit_tready) begin
                        flit_tvalid <= 1'b1;
                        flit_tstart <= (tx_cnt == 3'd0);
                        flit_tend   <= (tx_cnt == 3'd7);

                        if (tx_cnt == 3'd0) begin
                            flit_tdata <= {flit_buffer[255:20], fec_par[3:0], flit_buffer[15:0]};
                        end else if (tx_cnt == 3'd7) begin
                            flit_tdata <= {flit_buffer[2047:1800], fec_par[11:4]};
                        end else begin
                            flit_tdata <= flit_buffer[tx_cnt*256 +: 256];
                        end

                        if (tx_cnt == 3'd7) begin
                            tx_cnt <= 3'd0;
                            state  <= S_ACCUM;
                        end else begin
                            tx_cnt <= tx_cnt + 1'b1;
                        end
                    end
                end

                default: state <= S_ACCUM;
            endcase
        end
    end

endmodule
