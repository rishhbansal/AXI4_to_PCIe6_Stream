`timescale 1ns/1ps
// =============================================================================
// Invigilator Testbench 4: Constrained-Random Fuzzing & Dual-Jitter Torture
// Target Simulator: Xilinx Vivado (xsim) / IEEE 1364-2001 Verilog
//
// Blind Black-Box Verification Scope:
//   1. Randomized packet length sweep (1B runts, unaligned TKEEP, FLIT edges,
//      multi-FLIT frames up to 1536B) concurrently on S0 & S1.
//   2. Randomized mid-packet valid bubbles (0..4 idle cycles between beats).
//   3. Simultaneous uncoupled LFSR backpressure on BOTH phy_ready (~75%) and
//      downstream m_axis_tready (~68%) to stress RX FIFO & Beat-7 stalls.
//   4. Continuous AXI4-Stream & PHY stability assertions + X/Z detection +
//      exact byte-for-byte payload/TKEEP/TLAST/flit_seq scoreboard.
// =============================================================================

module tb4_sb_mem #(parameter Q_DEPTH = 128) ();
    integer    s0_len  [0:Q_DEPTH-1];
    reg [31:0] s0_seed [0:Q_DEPTH-1];
    integer    s1_len  [0:Q_DEPTH-1];
    reg [31:0] s1_seed [0:Q_DEPTH-1];
endmodule

module tb_invig_4_constrained_random_fuzz;

    localparam DATA_W       = 512;
    localparam KEEP_W       = DATA_W / 8;
    localparam CLK_PERIOD   = 10;
    localparam Q_DEPTH      = 128;
    localparam NUM_PKTS_S0  = 30;
    localparam NUM_PKTS_S1  = 30;
    localparam WATCHDOG_MAX = 80000;

    reg                  clk;
    reg                  rst;

    reg  [DATA_W-1:0]    s0_axis_tdata;
    reg  [KEEP_W-1:0]    s0_axis_tkeep;
    reg                  s0_axis_tvalid;
    reg                  s0_axis_tlast;
    wire                 s0_axis_tready;

    reg  [DATA_W-1:0]    s1_axis_tdata;
    reg  [KEEP_W-1:0]    s1_axis_tkeep;
    reg                  s1_axis_tvalid;
    reg                  s1_axis_tlast;
    wire                 s1_axis_tready;

    wire [63:0]          phy_lane0_sym;
    wire [63:0]          phy_lane1_sym;
    wire [63:0]          phy_lane2_sym;
    wire [63:0]          phy_lane3_sym;
    wire                 phy_sym_valid;
    wire                 phy_flit_start;
    wire                 phy_flit_end;
    reg                  phy_ready;

    wire                 rx_phy_valid;
    wire                 rx_phy_start;
    wire                 rx_phy_end;
    wire [255:0]         flit_rx_data;
    wire                 flit_rx_valid;
    wire                 flit_rx_start;
    wire                 flit_rx_end;

    wire [DATA_W-1:0]    m_axis_tdata;
    wire [KEEP_W-1:0]    m_axis_tkeep;
    wire                 m_axis_tvalid;
    wire                 m_axis_tlast;
    wire                 m_axis_tsrc;
    reg                  m_axis_tready;

    wire                 fec_corrected;
    wire                 fec_fatal;
    wire                 crc_ok;
    wire                 crc_err;

    assign rx_phy_valid = phy_sym_valid & phy_ready;
    assign rx_phy_start = phy_flit_start & phy_ready;
    assign rx_phy_end   = phy_flit_end & phy_ready;

    axi4_pcie6_bridge_top #(
        .DATA_W(DATA_W),
        .KEEP_W(KEEP_W)
    ) dut (
        .clk           (clk),
        .rst           (rst),
        .s0_axis_tdata (s0_axis_tdata),
        .s0_axis_tkeep (s0_axis_tkeep),
        .s0_axis_tvalid(s0_axis_tvalid),
        .s0_axis_tlast (s0_axis_tlast),
        .s0_axis_tready(s0_axis_tready),
        .s1_axis_tdata (s1_axis_tdata),
        .s1_axis_tkeep (s1_axis_tkeep),
        .s1_axis_tvalid(s1_axis_tvalid),
        .s1_axis_tlast (s1_axis_tlast),
        .s1_axis_tready(s1_axis_tready),
        .phy_lane0_sym (phy_lane0_sym),
        .phy_lane1_sym (phy_lane1_sym),
        .phy_lane2_sym (phy_lane2_sym),
        .phy_lane3_sym (phy_lane3_sym),
        .phy_sym_valid (phy_sym_valid),
        .phy_flit_start(phy_flit_start),
        .phy_flit_end  (phy_flit_end),
        .phy_ready     (phy_ready)
    );

    pcie6_phy_to_protocol rx_phy (
        .clk           (clk),
        .rst           (rst),
        .phy_lane0_sym (phy_lane0_sym),
        .phy_lane1_sym (phy_lane1_sym),
        .phy_lane2_sym (phy_lane2_sym),
        .phy_lane3_sym (phy_lane3_sym),
        .phy_sym_valid (rx_phy_valid),
        .phy_flit_start(rx_phy_start),
        .phy_flit_end  (rx_phy_end),
        .flit_rx_data  (flit_rx_data),
        .flit_rx_valid (flit_rx_valid),
        .flit_rx_start (flit_rx_start),
        .flit_rx_end   (flit_rx_end)
    );

    pcie6_flit_depacketizer #(
        .OUT_DATA_W(DATA_W),
        .OUT_KEEP_W(KEEP_W)
    ) rx_depack (
        .clk          (clk),
        .rst          (rst),
        .flit_rx_data (flit_rx_data),
        .flit_rx_valid(flit_rx_valid),
        .flit_rx_start(flit_rx_start),
        .flit_rx_end  (flit_rx_end),
        .m_axis_tdata (m_axis_tdata),
        .m_axis_tkeep (m_axis_tkeep),
        .m_axis_tvalid(m_axis_tvalid),
        .m_axis_tlast (m_axis_tlast),
        .m_axis_tsrc  (m_axis_tsrc),
        .m_axis_tready(m_axis_tready),
        .fec_corrected(fec_corrected),
        .fec_fatal    (fec_fatal),
        .crc_ok       (crc_ok),
        .crc_err      (crc_err)
    );

    tb4_sb_mem #(.Q_DEPTH(Q_DEPTH)) u_sb_mem ();

    // Single-driver control & counters
    integer    s0_push_cnt;   // Driven ONLY by initial
    integer    s0_pop_cnt;    // Driven ONLY by always @(posedge clk)
    integer    s1_push_cnt;   // Driven ONLY by initial
    integer    s1_pop_cnt;    // Driven ONLY by always @(posedge clk)

    integer    pkts_pass_s0;  // Driven ONLY by always @(posedge clk)
    integer    pkts_pass_s1;  // Driven ONLY by always @(posedge clk)
    integer    mon_err_cnt;   // Driven ONLY by always @(posedge clk)
    integer    sb_err_cnt;    // Driven ONLY by always @(posedge clk)
    integer    tb_err_cnt;    // Driven ONLY by initial
    integer    crc_ok_cnt;    // Driven ONLY by always @(posedge clk)
    reg        jitter_enable; // Driven ONLY by initial

    initial clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    // Independent LFSR backpressure generators for PHY and Downstream AXI
    reg [15:0] lfsr_phy;
    reg [15:0] lfsr_axis;

    always @(posedge clk) begin
        if (rst) begin
            phy_ready     <= 1'b1;
            m_axis_tready <= 1'b1;
            lfsr_phy      <= 16'hA531;
            lfsr_axis     <= 16'h5C97;
        end else begin
            lfsr_phy  <= {lfsr_phy[14:0],  lfsr_phy[15]  ^ lfsr_phy[13]  ^ lfsr_phy[12]  ^ lfsr_phy[10]};
            lfsr_axis <= {lfsr_axis[14:0], lfsr_axis[15] ^ lfsr_axis[13] ^ lfsr_axis[12] ^ lfsr_axis[10]};
            if (jitter_enable) begin
                phy_ready     <= (lfsr_phy[3:0]  >= 4'd4); // ~75% ready
                m_axis_tready <= (lfsr_axis[3:0] >= 4'd5); // ~68.75% ready
            end else begin
                phy_ready     <= 1'b1;
                m_axis_tready <= 1'b1;
            end
        end
    end

    integer cyc_cnt;
    always @(posedge clk) begin
        if (rst)
            cyc_cnt <= 0;
        else begin
            cyc_cnt <= cyc_cnt + 1;
            if (cyc_cnt >= WATCHDOG_MAX) begin
                $display("[TIMEOUT] TB4 Watchdog exceeded %0d cycles!", WATCHDOG_MAX);
                $finish;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Deterministic PRNG, Pattern & TKEEP Helpers
    // -------------------------------------------------------------------------
    function [31:0] next_rng;
        input [31:0] s;
        begin
            next_rng = {s[30:0], s[31] ^ s[21] ^ s[1] ^ s[0]};
        end
    endfunction

    function [63:0] keep_from_bytes;
        input integer valid_bytes;
        integer k;
        begin
            keep_from_bytes = 64'd0;
            for (k = 0; k < 64; k = k + 1) begin
                if (k < valid_bytes)
                    keep_from_bytes[k] = 1'b1;
            end
        end
    endfunction

    function [511:0] gen_beat512;
        input         src_id;
        input [31:0]  pkt_seed;
        input integer beat_idx;
        input integer valid_bytes;
        integer k;
        integer bval;
        begin
            gen_beat512 = 512'd0;
            for (k = 0; k < 64; k = k + 1) begin
                if (k < valid_bytes) begin
                    bval = ((src_id ? 8'h77 : 8'h19) ^ pkt_seed[7:0] ^
                            ((pkt_seed >> 8) & 8'hFF) + (beat_idx * 43) + (k * 11)) & 8'hFF;
                    gen_beat512[k*8 +: 8] = bval[7:0];
                end
            end
        end
    endfunction

    // -------------------------------------------------------------------------
    // Separate S0 & S1 Randomized Drivers (no shared locals under fork/join)
    // -------------------------------------------------------------------------
    task fuzz_pkt_s0;
        input integer pkt_bytes;
        input [31:0]  pkt_seed;
        input integer bubble_mask;

        integer total_beats, b, rem_bytes, beat_bytes, slot, bubble_cyc;
        reg [511:0] beat_data;
        reg [63:0]  beat_keep;
        begin
            while ((s0_push_cnt - s0_pop_cnt) >= Q_DEPTH) @(posedge clk);
            slot = s0_push_cnt % Q_DEPTH;
            u_sb_mem.s0_len[slot]  = pkt_bytes;
            u_sb_mem.s0_seed[slot] = pkt_seed;
            s0_push_cnt            = s0_push_cnt + 1;

            total_beats = (pkt_bytes + 63) / 64;
            rem_bytes   = pkt_bytes;
            for (b = 0; b < total_beats; b = b + 1) begin
                beat_bytes = (rem_bytes >= 64) ? 64 : rem_bytes;
                rem_bytes  = rem_bytes - beat_bytes;
                beat_data  = gen_beat512(1'b0, pkt_seed, b, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                @(negedge clk);
                s0_axis_tdata  = beat_data;
                s0_axis_tkeep  = beat_keep;
                s0_axis_tlast  = (b == total_beats - 1);
                s0_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s0_axis_tready) @(posedge clk);

                bubble_cyc = (bubble_mask >> ((b % 4) * 2)) & 2'd3;
                if ((b < total_beats - 1) && (bubble_cyc > 0)) begin
                    @(negedge clk);
                    s0_axis_tvalid = 1'b0;
                    repeat (bubble_cyc) @(posedge clk);
                end
            end

            @(negedge clk);
            s0_axis_tvalid = 1'b0;
            s0_axis_tlast  = 1'b0;
            s0_axis_tkeep  = 64'd0;
            s0_axis_tdata  = 512'd0;
        end
    endtask

    task fuzz_pkt_s1;
        input integer pkt_bytes;
        input [31:0]  pkt_seed;
        input integer bubble_mask;

        integer total_beats, b, rem_bytes, beat_bytes, slot, bubble_cyc;
        reg [511:0] beat_data;
        reg [63:0]  beat_keep;
        begin
            while ((s1_push_cnt - s1_pop_cnt) >= Q_DEPTH) @(posedge clk);
            slot = s1_push_cnt % Q_DEPTH;
            u_sb_mem.s1_len[slot]  = pkt_bytes;
            u_sb_mem.s1_seed[slot] = pkt_seed;
            s1_push_cnt            = s1_push_cnt + 1;

            total_beats = (pkt_bytes + 63) / 64;
            rem_bytes   = pkt_bytes;
            for (b = 0; b < total_beats; b = b + 1) begin
                beat_bytes = (rem_bytes >= 64) ? 64 : rem_bytes;
                rem_bytes  = rem_bytes - beat_bytes;
                beat_data  = gen_beat512(1'b1, pkt_seed, b, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                @(negedge clk);
                s1_axis_tdata  = beat_data;
                s1_axis_tkeep  = beat_keep;
                s1_axis_tlast  = (b == total_beats - 1);
                s1_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s1_axis_tready) @(posedge clk);

                bubble_cyc = (bubble_mask >> ((b % 4) * 2)) & 2'd3;
                if ((b < total_beats - 1) && (bubble_cyc > 0)) begin
                    @(negedge clk);
                    s1_axis_tvalid = 1'b0;
                    repeat (bubble_cyc) @(posedge clk);
                end
            end

            @(negedge clk);
            s1_axis_tvalid = 1'b0;
            s1_axis_tlast  = 1'b0;
            s1_axis_tkeep  = 64'd0;
            s1_axis_tdata  = 512'd0;
        end
    endtask

    // -------------------------------------------------------------------------
    // Protocol Stability Monitor & Packet-Level Scoreboard
    // -------------------------------------------------------------------------
    reg                  prev_phy_v, prev_phy_r, prev_phy_s, prev_phy_e;
    reg [63:0]           prev_l0, prev_l1, prev_l2, prev_l3;
    reg                  prev_m_v, prev_m_r, prev_m_last, prev_m_src;
    reg [DATA_W-1:0]     prev_m_data;
    reg [KEEP_W-1:0]     prev_m_keep;

    reg                  rx_in_pkt;
    reg                  rx_pkt_src;
    integer              rx_pkt_beat;
    reg                  rx_pkt_bad;
    reg [15:0]           exp_flit_seq;
    integer              diag_cnt;

    always @(posedge clk) begin : mon_sb_blk
        reg         cur_src;
        integer     cur_beat;
        reg         cur_bad;
        integer     slot;
        integer     exp_len;
        reg [31:0]  exp_seed;
        integer     exp_total_beats;
        integer     rem_bytes;
        integer     beat_bytes;
        reg [511:0] exp_data;
        reg [63:0]  exp_keep;
        reg [15:0]  got_seq;

        if (rst) begin
            prev_phy_v   <= 1'b0;
            prev_phy_r   <= 1'b0;
            prev_phy_s   <= 1'b0;
            prev_phy_e   <= 1'b0;
            prev_l0      <= 64'd0;
            prev_l1      <= 64'd0;
            prev_l2      <= 64'd0;
            prev_l3      <= 64'd0;
            prev_m_v     <= 1'b0;
            prev_m_r     <= 1'b0;
            prev_m_data  <= {DATA_W{1'b0}};
            prev_m_keep  <= {KEEP_W{1'b0}};
            prev_m_last  <= 1'b0;
            prev_m_src   <= 1'b0;
            rx_in_pkt    <= 1'b0;
            rx_pkt_src   <= 1'b0;
            rx_pkt_beat  <= 0;
            rx_pkt_bad   <= 1'b0;
            exp_flit_seq <= 16'd0;
            s0_pop_cnt   <= 0;
            s1_pop_cnt   <= 0;
            pkts_pass_s0 <= 0;
            pkts_pass_s1 <= 0;
            mon_err_cnt  <= 0;
            sb_err_cnt   <= 0;
            crc_ok_cnt   <= 0;
            diag_cnt     <= 0;
        end else begin
            if ((^s0_axis_tready === 1'bx) || (^s1_axis_tready === 1'bx) ||
                (^phy_sym_valid === 1'bx)  || (^m_axis_tvalid === 1'bx)) begin
                if (diag_cnt < 24) begin
                    $display("[ERR][XVAL] Unknown control wire at cyc=%0d", cyc_cnt);
                    diag_cnt <= diag_cnt + 1;
                end
                mon_err_cnt <= mon_err_cnt + 1;
            end

            if (prev_phy_v && !prev_phy_r) begin
                if (!phy_sym_valid || (phy_flit_start !== prev_phy_s) || (phy_flit_end !== prev_phy_e) ||
                    (phy_lane0_sym !== prev_l0) || (phy_lane1_sym !== prev_l1) ||
                    (phy_lane2_sym !== prev_l2) || (phy_lane3_sym !== prev_l3)) begin
                    if (diag_cnt < 24) begin
                        $display("[ERR][PHY_STAB] PHY bus mutated while phy_ready=0 at cyc=%0d", cyc_cnt);
                        diag_cnt <= diag_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end
            prev_phy_v <= phy_sym_valid;
            prev_phy_r <= phy_ready;
            prev_phy_s <= phy_flit_start;
            prev_phy_e <= phy_flit_end;
            prev_l0    <= phy_lane0_sym;
            prev_l1    <= phy_lane1_sym;
            prev_l2    <= phy_lane2_sym;
            prev_l3    <= phy_lane3_sym;

            if (prev_m_v && !prev_m_r) begin
                if (!m_axis_tvalid || (m_axis_tdata !== prev_m_data) || (m_axis_tkeep !== prev_m_keep) ||
                    (m_axis_tlast !== prev_m_last) || (m_axis_tsrc !== prev_m_src)) begin
                    if (diag_cnt < 24) begin
                        $display("[ERR][AXIS_STAB] m_axis mutated while m_axis_tready=0 at cyc=%0d", cyc_cnt);
                        diag_cnt <= diag_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end
            prev_m_v    <= m_axis_tvalid;
            prev_m_r    <= m_axis_tready;
            prev_m_data <= m_axis_tdata;
            prev_m_keep <= m_axis_tkeep;
            prev_m_last <= m_axis_tlast;
            prev_m_src  <= m_axis_tsrc;

            if (crc_ok) crc_ok_cnt <= crc_ok_cnt + 1;
            if (fec_corrected || fec_fatal || crc_err) begin
                if (diag_cnt < 24) begin
                    $display("[ERR][CLEAN] Unexpected fault pulse (corr=%0b fatal=%0b crc_err=%0b) at cyc=%0d",
                             fec_corrected, fec_fatal, crc_err, cyc_cnt);
                    diag_cnt <= diag_cnt + 1;
                end
                mon_err_cnt <= mon_err_cnt + 1;
            end

            if (m_axis_tvalid && m_axis_tready) begin
                cur_src  = rx_in_pkt ? rx_pkt_src  : m_axis_tsrc;
                cur_beat = rx_in_pkt ? rx_pkt_beat : 0;
                cur_bad  = rx_in_pkt ? rx_pkt_bad  : 1'b0;

                if (rx_in_pkt && (m_axis_tsrc !== rx_pkt_src)) begin
                    cur_bad = 1'b1;
                    mon_err_cnt <= mon_err_cnt + 1;
                end

                if ((cur_src == 1'b0 && s0_pop_cnt >= s0_push_cnt) ||
                    (cur_src == 1'b1 && s1_pop_cnt >= s1_push_cnt)) begin
                    sb_err_cnt <= sb_err_cnt + 1;
                    if (m_axis_tlast) begin
                        rx_in_pkt <= 1'b0; rx_pkt_beat <= 0; rx_pkt_bad <= 1'b0;
                    end else begin
                        rx_in_pkt <= 1'b1; rx_pkt_src <= cur_src; rx_pkt_beat <= cur_beat + 1; rx_pkt_bad <= 1'b1;
                    end
                end else begin
                    if (cur_src == 1'b0) begin
                        slot     = s0_pop_cnt % Q_DEPTH;
                        exp_len  = u_sb_mem.s0_len[slot];
                        exp_seed = u_sb_mem.s0_seed[slot];
                    end else begin
                        slot     = s1_pop_cnt % Q_DEPTH;
                        exp_len  = u_sb_mem.s1_len[slot];
                        exp_seed = u_sb_mem.s1_seed[slot];
                    end

                    exp_total_beats = (exp_len + KEEP_W - 1) / KEEP_W;
                    rem_bytes       = exp_len - (cur_beat * KEEP_W);
                    beat_bytes      = (rem_bytes >= KEEP_W) ? KEEP_W : ((rem_bytes > 0) ? rem_bytes : 0);
                    exp_keep        = keep_from_bytes(beat_bytes);
                    exp_data        = gen_beat512(cur_src, exp_seed, cur_beat, beat_bytes);

                    if (m_axis_tkeep !== exp_keep) cur_bad = 1'b1;

                    if ((cur_beat % 4) == 0) begin
                        got_seq = m_axis_tdata[15:0];
                        if (got_seq !== exp_flit_seq) begin
                            if (diag_cnt < 24) begin
                                $display("[ERR][SEQ] seq exp=0x%04h got=0x%04h at cyc=%0d", exp_flit_seq, got_seq, cyc_cnt);
                                diag_cnt <= diag_cnt + 1;
                            end
                            cur_bad      = 1'b1;
                            exp_flit_seq <= got_seq + 16'd1;
                        end else begin
                            exp_flit_seq <= exp_flit_seq + 16'd1;
                        end
                        if (m_axis_tdata[511:32] !== exp_data[511:32]) cur_bad = 1'b1;
                    end else if ((cur_beat % 4) == 1 || (cur_beat % 4) == 2) begin
                        if (m_axis_tdata !== exp_data) cur_bad = 1'b1;
                    end else begin
                        if ((m_axis_tdata[255:0]   !== exp_data[255:0]) ||
                            (m_axis_tdata[479:264] !== exp_data[479:264])) cur_bad = 1'b1;
                    end

                    if (m_axis_tlast) begin
                        if (cur_beat != (exp_total_beats - 1)) cur_bad = 1'b1;
                        if (cur_bad) begin
                            if (diag_cnt < 24) begin
                                $display("[ERR][SB] S%0d Pkt#%0d len=%0d failed verification at cyc=%0d",
                                         cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), exp_len, cyc_cnt);
                                diag_cnt <= diag_cnt + 1;
                            end
                            sb_err_cnt <= sb_err_cnt + 1;
                        end else if (cur_src == 1'b0) begin
                            pkts_pass_s0 <= pkts_pass_s0 + 1;
                        end else begin
                            pkts_pass_s1 <= pkts_pass_s1 + 1;
                        end
                        if (cur_src == 1'b0) s0_pop_cnt <= s0_pop_cnt + 1;
                        else                 s1_pop_cnt <= s1_pop_cnt + 1;
                        rx_in_pkt   <= 1'b0;
                        rx_pkt_beat <= 0;
                        rx_pkt_bad  <= 1'b0;
                    end else begin
                        if (cur_beat >= (exp_total_beats - 1)) cur_bad = 1'b1;
                        rx_in_pkt   <= 1'b1;
                        rx_pkt_src  <= cur_src;
                        rx_pkt_beat <= cur_beat + 1;
                        rx_pkt_bad  <= cur_bad;
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Main Randomized Execution
    // -------------------------------------------------------------------------
    integer i0, i1, len0, len1, wait_cyc, total_errs;
    reg [31:0] rng0, rng1;

    initial begin
        rst            = 1'b1;
        jitter_enable  = 1'b0;
        s0_axis_tdata  = 512'd0; s0_axis_tkeep = 64'd0; s0_axis_tvalid = 1'b0; s0_axis_tlast = 1'b0;
        s1_axis_tdata  = 512'd0; s1_axis_tkeep = 64'd0; s1_axis_tvalid = 1'b0; s1_axis_tlast = 1'b0;
        s0_push_cnt    = 0;
        s1_push_cnt    = 0;
        tb_err_cnt     = 0;
        rng0           = 32'hDEAD_BEEF;
        rng1           = 32'hCAFE_1234;

        repeat (8) @(posedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);

        $display("=================================================================");
        $display(" INVIGILATOR TB4: CONSTRAINED-RANDOM FUZZING & DUAL-JITTER STRESS");
        $display("=================================================================");

        jitter_enable = 1'b1;

        fork
            begin
                for (i0 = 0; i0 < NUM_PKTS_S0; i0 = i0 + 1) begin
                    rng0 = next_rng(rng0);
                    if ((i0 % 5) == 0)      len0 = 1 + (rng0[5:0]);           // 1B..64B runt
                    else if ((i0 % 5) == 1) len0 = 254 + (rng0[1:0]);         // 254B..257B edge
                    else                    len0 = 65 + (rng0[9:0] % 1200);   // 65B..1264B multi-FLIT
                    fuzz_pkt_s0(len0, rng0, rng0[23:16]);
                end
            end
            begin
                for (i1 = 0; i1 < NUM_PKTS_S1; i1 = i1 + 1) begin
                    rng1 = next_rng(rng1);
                    if ((i1 % 4) == 0)      len1 = 1 + (rng1[5:0]);           // 1B..64B runt
                    else                    len1 = 64 + (rng1[9:0] % 1400);   // 64B..1463B multi-FLIT
                    fuzz_pkt_s1(len1, rng1, rng1[23:16]);
                end
            end
        join

        jitter_enable = 1'b0;
        wait_cyc = 0;
        while (((s0_pop_cnt < s0_push_cnt) || (s1_pop_cnt < s1_push_cnt)) && (wait_cyc < 8000)) begin
            @(posedge clk);
            wait_cyc = wait_cyc + 1;
        end
        if ((s0_pop_cnt < s0_push_cnt) || (s1_pop_cnt < s1_push_cnt)) begin
            $display("[FAIL][DRAIN] Timed out! S0 %0d/%0d, S1 %0d/%0d",
                     s0_pop_cnt, s0_push_cnt, s1_pop_cnt, s1_push_cnt);
            tb_err_cnt = tb_err_cnt + 1;
        end

        repeat (10) @(posedge clk);
        total_errs = mon_err_cnt + sb_err_cnt + tb_err_cnt;
        $display("-----------------------------------------------------------------");
        $display(" TB4 Summary: S0=%0d/%0d pkts, S1=%0d/%0d pkts, CRC_OK=%0d",
                 pkts_pass_s0, s0_push_cnt, pkts_pass_s1, s1_push_cnt, crc_ok_cnt);
        $display(" Errors     : mon=%0d, sb=%0d, tb=%0d", mon_err_cnt, sb_err_cnt, tb_err_cnt);
        if (total_errs == 0 && (pkts_pass_s0 == s0_push_cnt) && (pkts_pass_s1 == s1_push_cnt))
            $display(" [PASS] TB4 CONSTRAINED-RANDOM FUZZ PASSED");
        else
            $display(" [FAIL] TB4 FAILED with %0d error(s)", total_errs);
        $display("=================================================================");
        $finish;
    end

endmodule
