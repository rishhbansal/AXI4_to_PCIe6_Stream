`timescale 1ns/1ps
// -----------------------------------------------------------------------------
// pcie6_flit_depacketizer.v -- PCIe Gen 6 Link Layer De-packetizer & FEC Checker
//
// 1. Captures 8-beat 256b PHY FLITs concurrently into an 8-entry FLIT FIFO
//    synchronized to flit_rx_start / flit_rx_end (zero beat loss on <12-cycle
//    short-packet cadences or downstream m_axis_tready backpressure).
// 2. Runs full-FLIT [2048, 2036, 4] Extended Hamming SEC-DED decoding across all
//    2036 protected bits before CRC verification.
// 3. Computes IEEE 802.3 CRC-32 across all active beats (0..last_beat) and
//    squelches corrupted FLITs when (fec_fatal || !crc_match).
// 4. Emits single-cycle telemetry pulses and reconstructs exact 512-bit
//    AXI4-Stream TKEEP and packet-level TLAST with strict valid/ready stability.
// -----------------------------------------------------------------------------

module pcie6_flit_depacketizer #(
    parameter OUT_DATA_W = 512,
    parameter OUT_KEEP_W = OUT_DATA_W / 8
)(
    input  wire                   clk,
    input  wire                   rst,

    // ---- System-Synchronous 256-bit Bus (from PHY Rx) ----
    input  wire [255:0]           flit_rx_data,
    input  wire                   flit_rx_valid,
    input  wire                   flit_rx_start,
    input  wire                   flit_rx_end,

    // ---- Reconstructed 512-bit AXI4-Stream Output ----
    output reg  [OUT_DATA_W-1:0]  m_axis_tdata,
    output reg  [OUT_KEEP_W-1:0]  m_axis_tkeep,
    output reg                    m_axis_tvalid,
    output reg                    m_axis_tlast,
    output reg                    m_axis_tsrc,
    input  wire                   m_axis_tready,

    // ---- Status & Error Telemetry ----
    output reg                    fec_corrected, // Pulses 1 cycle: bit-error corrected
    output reg                    fec_fatal,     // Pulses 1 cycle: uncorrectable error
    output reg                    crc_ok,        // Pulses 1 cycle: FLIT CRC verified
    output reg                    crc_err        // Pulses 1 cycle: FLIT CRC corrupt
);

    localparam FLIT_BITS       = 2048;
    localparam FLIT_FIFO_DEPTH = 8;

    // -------------------------------------------------------------------------
    // Stage 0: Synchronous 8-Beat Capture -> 8-Entry FLIT FIFO
    // -------------------------------------------------------------------------
    reg [2:0]           rx_beat_cnt;
    reg [FLIT_BITS-1:0] rx_collect_buf;

    reg [FLIT_BITS-1:0] fifo_mem [0:FLIT_FIFO_DEPTH-1];
    reg [2:0]           wr_ptr;
    reg [2:0]           rd_ptr;
    reg [3:0]           fifo_count;

    // -------------------------------------------------------------------------
    // Stage 1: Full-FLIT [2048, 2036, 4] SEC-DED FEC Decoder
    // -------------------------------------------------------------------------
    wire [FLIT_BITS-1:0] fifo_head = fifo_mem[rd_ptr];
    wire [2035:0] fec_dec_data_in = {
        fifo_head[2047:1800],
        fifo_head[1791:20],
        fifo_head[15:0]
    };
    wire [11:0]   fec_dec_par_in = {fifo_head[1799:1792], fifo_head[19:16]};
    wire [2035:0] fec_dec_data_out;
    wire          fec_dec_corr;
    wire          fec_dec_fatal;

    pcie6_fec_decoder u_fec_dec (
        .data_in      (fec_dec_data_in),
        .parity_in    (fec_dec_par_in),
        .data_out     (fec_dec_data_out),
        .err_corrected(fec_dec_corr),
        .err_fatal    (fec_dec_fatal)
    );

    wire [FLIT_BITS-1:0] fec_dec_flit = {
        fec_dec_data_out[2035:1788],
        fifo_head[1799:1792],
        fec_dec_data_out[1787:16],
        fifo_head[19:16],
        fec_dec_data_out[15:0]
    };

    // Registered output of FEC stage
    reg [FLIT_BITS-1:0] corr_flit_reg;
    reg                 corr_fec_corr;
    reg                 corr_fec_fatal;
    reg                 dec_valid;

    // -------------------------------------------------------------------------
    // Stage 2: Sequential Beat-by-Beat IEEE 802.3 CRC-32 (1 shared instance)
    // -------------------------------------------------------------------------
    wire        dec_src         = corr_flit_reg[31];
    wire        dec_eop         = corr_flit_reg[30];
    wire [1:0]  dec_last_beat   = corr_flit_reg[29:28];
    wire [6:0]  dec_last_nbytes = corr_flit_reg[27:21];
    wire [31:0] dec_rec_crc     = corr_flit_reg[2047:2016];

    reg         crc_busy;
    reg [1:0]   crc_beat_idx;
    reg [31:0]  crc_acc;
    reg         crc_match_reg;

    reg [511:0] crc_beat_in;
    always @* begin
        case (crc_beat_idx)
            2'd0:    crc_beat_in = {corr_flit_reg[511:32], corr_flit_reg[31], 15'd0, corr_flit_reg[15:0]};
            2'd1:    crc_beat_in = corr_flit_reg[1023:512];
            2'd2:    crc_beat_in = corr_flit_reg[1535:1024];
            default: crc_beat_in = {32'd0, corr_flit_reg[2015:1800], 8'd0, corr_flit_reg[1791:1536]};
        endcase
    end

    wire [31:0] rx_crc_next;

    s2_crc32_beat #(.DATA_W(512)) u_rx_crc (
        .crc_in   (crc_acc),
        .data     (crc_beat_in),
        .keep     ({64{1'b1}}),
        .crc_full (rx_crc_next),
        .crc_part (),
        .nvalid   ()
    );

    wire [OUT_KEEP_W-1:0] dec_last_keep =
        (dec_last_nbytes == 7'd0)       ? {OUT_KEEP_W{1'b0}} :
        (dec_last_nbytes >= OUT_KEEP_W) ? {OUT_KEEP_W{1'b1}} :
                                          ~({OUT_KEEP_W{1'b1}} << dec_last_nbytes);

    // -------------------------------------------------------------------------
    // Stage 3: AXI4-Stream Packetizer Out
    // -------------------------------------------------------------------------
    reg                 tx_active;
    reg [1:0]           tx_beat_cnt;
    reg [FLIT_BITS-1:0] tx_buf_flit;
    reg                 tx_eop;
    reg [1:0]           tx_last_beat;
    reg [OUT_KEEP_W-1:0] tx_last_keep;
    reg                 tx_src;

    wire rx_push       = flit_rx_valid && !flit_rx_start && (rx_beat_cnt == 3'd7) && (fifo_count < FLIT_FIFO_DEPTH);
    wire tx_ready_step = (!m_axis_tvalid || m_axis_tready);
    wire dec_consume   = !tx_active && dec_valid && tx_ready_step;
    wire fifo_pop      = (fifo_count > 4'd0) && !crc_busy && (!dec_valid || dec_consume);

    always @(posedge clk) begin
        if (rst) begin
            rx_beat_cnt    <= 3'd0;
            rx_collect_buf <= {FLIT_BITS{1'b0}};
            wr_ptr         <= 3'd0;
            rd_ptr         <= 3'd0;
            fifo_count     <= 4'd0;
            corr_flit_reg  <= {FLIT_BITS{1'b0}};
            corr_fec_corr  <= 1'b0;
            corr_fec_fatal <= 1'b0;
            dec_valid      <= 1'b0;
            crc_busy       <= 1'b0;
            crc_beat_idx   <= 2'd0;
            crc_acc        <= 32'hFFFFFFFF;
            crc_match_reg  <= 1'b0;
            tx_active      <= 1'b0;
            tx_beat_cnt    <= 2'd0;
            tx_buf_flit    <= {FLIT_BITS{1'b0}};
            tx_eop         <= 1'b0;
            tx_last_beat   <= 2'd0;
            tx_last_keep   <= {OUT_KEEP_W{1'b0}};
            tx_src         <= 1'b0;
            m_axis_tdata   <= {OUT_DATA_W{1'b0}};
            m_axis_tkeep   <= {OUT_KEEP_W{1'b0}};
            m_axis_tvalid  <= 1'b0;
            m_axis_tlast   <= 1'b0;
            m_axis_tsrc    <= 1'b0;
            fec_corrected  <= 1'b0;
            fec_fatal      <= 1'b0;
            crc_ok         <= 1'b0;
            crc_err        <= 1'b0;
        end else begin
            // Default 1-cycle telemetry pulses low
            fec_corrected <= 1'b0;
            fec_fatal     <= 1'b0;
            crc_ok        <= 1'b0;
            crc_err       <= 1'b0;

            // --- Concurrent 256-bit PHY Capture ---
            if (flit_rx_valid) begin
                if (flit_rx_start) begin
                    rx_collect_buf[255:0] <= flit_rx_data;
                    rx_beat_cnt           <= 3'd1;
                end else begin
                    rx_collect_buf[rx_beat_cnt*256 +: 256] <= flit_rx_data;
                    if (rx_beat_cnt == 3'd7 || flit_rx_end) begin
                        if ((rx_beat_cnt == 3'd7) && (fifo_count < FLIT_FIFO_DEPTH)) begin
                            fifo_mem[wr_ptr] <= {flit_rx_data, rx_collect_buf[1791:0]};
                            wr_ptr           <= wr_ptr + 3'd1;
                        end
                        rx_beat_cnt <= 3'd0;
                    end else begin
                        rx_beat_cnt <= rx_beat_cnt + 3'd1;
                    end
                end
            end

            // --- FIFO Occupancy ---
            if (rx_push && !fifo_pop)
                fifo_count <= fifo_count + 4'd1;
            else if (!rx_push && fifo_pop)
                fifo_count <= fifo_count - 4'd1;

            // --- Stage 1 FEC Latch + Stage 2 Sequential Beat-by-Beat CRC ---
            if (fifo_pop) begin
                corr_flit_reg  <= fec_dec_flit;
                corr_fec_corr  <= fec_dec_corr;
                corr_fec_fatal <= fec_dec_fatal;
                crc_busy       <= 1'b1;
                crc_beat_idx   <= 2'd0;
                crc_acc        <= 32'hFFFFFFFF;
                crc_match_reg  <= 1'b0;
                dec_valid      <= 1'b0;
                rd_ptr         <= rd_ptr + 3'd1;
            end else if (crc_busy) begin
                crc_acc <= rx_crc_next;
                if (crc_beat_idx == dec_last_beat) begin
                    crc_busy      <= 1'b0;
                    dec_valid     <= 1'b1;
                    crc_match_reg <= (~rx_crc_next == dec_rec_crc);
                end else begin
                    crc_beat_idx  <= crc_beat_idx + 2'd1;
                end
            end else if (dec_consume) begin
                dec_valid <= 1'b0;
            end

            // --- Stage 3 AXI4-Stream Output & Telemetry ---
            if (tx_ready_step) begin
                if (tx_active) begin
                    m_axis_tvalid <= 1'b1;
                    m_axis_tsrc   <= tx_src;
                    m_axis_tkeep  <= (tx_beat_cnt == tx_last_beat) ? tx_last_keep : {OUT_KEEP_W{1'b1}};
                    m_axis_tlast  <= tx_eop && (tx_beat_cnt == tx_last_beat);

                    case (tx_beat_cnt)
                        2'd0: m_axis_tdata <= tx_buf_flit[511:0];
                        2'd1: m_axis_tdata <= tx_buf_flit[1023:512];
                        2'd2: m_axis_tdata <= tx_buf_flit[1535:1024];
                        2'd3: m_axis_tdata <= tx_buf_flit[2047:1536];
                    endcase

                    if (tx_beat_cnt == tx_last_beat) begin
                        tx_active   <= 1'b0;
                        tx_beat_cnt <= 2'd0;
                    end else begin
                        tx_beat_cnt <= tx_beat_cnt + 2'd1;
                    end
                end else if (dec_valid) begin
                    // One-shot telemetry pulses for this FLIT
                    if (corr_fec_corr)                      fec_corrected <= 1'b1;
                    if (corr_fec_fatal)                     fec_fatal     <= 1'b1;
                    if (!corr_fec_fatal && crc_match_reg)   crc_ok        <= 1'b1;
                    else if (!corr_fec_fatal)               crc_err       <= 1'b1;

                    // Inline error squelch on fatal FEC or CRC mismatch
                    if (corr_fec_fatal || !crc_match_reg) begin
                        m_axis_tvalid <= 1'b0;
                        m_axis_tlast  <= 1'b0;
                    end else begin
                        m_axis_tvalid <= 1'b1;
                        m_axis_tdata  <= corr_flit_reg[511:0];
                        m_axis_tsrc   <= dec_src;
                        m_axis_tkeep  <= (dec_last_beat == 2'd0) ? dec_last_keep : {OUT_KEEP_W{1'b1}};
                        m_axis_tlast  <= dec_eop && (dec_last_beat == 2'd0);

                        if (dec_last_beat != 2'd0) begin
                            tx_active    <= 1'b1;
                            tx_beat_cnt  <= 2'd1;
                            tx_buf_flit  <= corr_flit_reg;
                            tx_eop       <= dec_eop;
                            tx_last_beat <= dec_last_beat;
                            tx_last_keep <= dec_last_keep;
                            tx_src       <= dec_src;
                        end
                    end
                end else begin
                    m_axis_tvalid <= 1'b0;
                    m_axis_tlast  <= 1'b0;
                end
            end
        end
    end

endmodule
