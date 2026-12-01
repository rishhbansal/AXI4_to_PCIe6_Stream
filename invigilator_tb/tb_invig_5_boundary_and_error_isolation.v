`timescale 1ns/1ps
// =============================================================================
// Invigilator Testbench 5: Extremal Patterns, Cross-Beat FEC & Error Isolation
// Target Simulator: Xilinx Vivado (xsim) / IEEE 1364-2001 Verilog
//
// Blind Black-Box Verification Scope:
//   1. Extremal payload stress: All-0s (0x00), All-1s (0xFF), and Checkerboard
//      (0xAA/0x55) across 64B, 256B, and 512B frames (exposes zero-CRC /
//      all-1s FEC corner bugs).
//   2. Comprehensive 10-case single-bit PAM4 fault matrix across ALL beats (0..7),
//      all 4 lanes, header/sequence, CRC trailer, FEC[11:4], FEC[3:0], and
//      all-0s/all-1s payloads.
//   3. Cross-beat 2-bit & 3-bit uncorrectable error isolation (including
//      1-bit parity + 1-bit payload split across two beats/lanes), verifying
//      fec_fatal/crc_err flagging, strict zero-leakage squelching, and clean
//      post-fault recovery on both S0 and S1.
// =============================================================================

module tb5_sb_mem #(parameter Q_DEPTH = 64) ();
    integer    s0_len  [0:Q_DEPTH-1];
    integer    s0_mode [0:Q_DEPTH-1]; // 0=zeros, 1=ones, 2=check, 3=seeded
    reg [31:0] s0_seed [0:Q_DEPTH-1];
    integer    s1_len  [0:Q_DEPTH-1];
    integer    s1_mode [0:Q_DEPTH-1];
    reg [31:0] s1_seed [0:Q_DEPTH-1];
endmodule

module tb_invig_5_boundary_and_error_isolation;

    localparam DATA_W       = 512;
    localparam KEEP_W       = DATA_W / 8;
    localparam CLK_PERIOD   = 10;
    localparam Q_DEPTH      = 64;
    localparam WATCHDOG_MAX = 60000;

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

    // Programmable dual-hit channel fault injector
    // Hit A + optional Hit B allow exact cross-beat 2-bit / 3-bit faults
    reg  [63:0]          ch_lane0_sym;
    reg  [63:0]          ch_lane1_sym;
    reg  [63:0]          ch_lane2_sym;
    reg  [63:0]          ch_lane3_sym;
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

    // -------------------------------------------------------------------------
    // Dual-Event Channel Fault Injector (Single-Driver Request/Ack)
    // -------------------------------------------------------------------------
    integer inj_arm_seq;   // Driven ONLY by initial
    integer inj_done_seq;  // Driven ONLY by always @(posedge clk)
    wire    inj_armed;
    integer inj_num_hits;  // 1=hitA only, 2=hitA + hitB (can be separate beats/lanes)
    integer hitA_beat, hitA_lane, hitA_sym;
    reg [1:0] hitA_xor;    // 2'b01=1-bit flip, 2'b11=1-bit data + 2'b01 in adj -> 2 or 3 bits
    integer hitB_beat, hitB_lane, hitB_sym;
    reg [1:0] hitB_xor;
    integer tx_flit_beat;

    assign inj_armed = (inj_arm_seq != inj_done_seq);

    always @(*) begin
        ch_lane0_sym = phy_lane0_sym;
        ch_lane1_sym = phy_lane1_sym;
        ch_lane2_sym = phy_lane2_sym;
        ch_lane3_sym = phy_lane3_sym;

        if (inj_armed && phy_sym_valid && phy_ready) begin
            if (tx_flit_beat == hitA_beat) begin
                if (hitA_lane == 0)      ch_lane0_sym[(hitA_sym * 2) +: 2] = phy_lane0_sym[(hitA_sym * 2) +: 2] ^ hitA_xor;
                else if (hitA_lane == 1) ch_lane1_sym[(hitA_sym * 2) +: 2] = phy_lane1_sym[(hitA_sym * 2) +: 2] ^ hitA_xor;
                else if (hitA_lane == 2) ch_lane2_sym[(hitA_sym * 2) +: 2] = phy_lane2_sym[(hitA_sym * 2) +: 2] ^ hitA_xor;
                else                     ch_lane3_sym[(hitA_sym * 2) +: 2] = phy_lane3_sym[(hitA_sym * 2) +: 2] ^ hitA_xor;
            end
            if ((inj_num_hits >= 2) && (tx_flit_beat == hitB_beat)) begin
                // Note: use ^ on ch_lane*_sym in case hitA and hitB share same beat & lane
                if (hitB_lane == 0)      ch_lane0_sym[(hitB_sym * 2) +: 2] = ch_lane0_sym[(hitB_sym * 2) +: 2] ^ hitB_xor;
                else if (hitB_lane == 1) ch_lane1_sym[(hitB_sym * 2) +: 2] = ch_lane1_sym[(hitB_sym * 2) +: 2] ^ hitB_xor;
                else if (hitB_lane == 2) ch_lane2_sym[(hitB_sym * 2) +: 2] = ch_lane2_sym[(hitB_sym * 2) +: 2] ^ hitB_xor;
                else                     ch_lane3_sym[(hitB_sym * 2) +: 2] = ch_lane3_sym[(hitB_sym * 2) +: 2] ^ hitB_xor;
            end
        end
    end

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
        .phy_lane0_sym (ch_lane0_sym),
        .phy_lane1_sym (ch_lane1_sym),
        .phy_lane2_sym (ch_lane2_sym),
        .phy_lane3_sym (ch_lane3_sym),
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

    tb5_sb_mem #(.Q_DEPTH(Q_DEPTH)) u_sb_mem ();

    initial clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    integer s0_push_cnt;       // Driven ONLY by initial
    integer s0_pop_cnt;        // Driven ONLY by always @(posedge clk)
    integer s1_push_cnt;       // Driven ONLY by initial
    integer s1_pop_cnt;        // Driven ONLY by always @(posedge clk)

    integer pkts_pass_s0;      // Driven ONLY by always @(posedge clk)
    integer pkts_pass_s1;      // Driven ONLY by always @(posedge clk)
    integer fec_corr_cnt;      // Driven ONLY by always @(posedge clk)
    integer fec_fatal_cnt;     // Driven ONLY by always @(posedge clk)
    integer crc_ok_cnt;        // Driven ONLY by always @(posedge clk)
    integer crc_err_cnt;       // Driven ONLY by always @(posedge clk)
    integer mon_err_cnt;       // Driven ONLY by always @(posedge clk)
    integer sb_err_cnt;        // Driven ONLY by always @(posedge clk)
    integer tb_err_cnt;        // Driven ONLY by initial

    reg     suppress_rx_sb;    // Driven ONLY by initial
    integer fault_expect_mode; // Driven ONLY by initial (0=clean, 1=1-bit, 2=fatal/squelch)
    reg [15:0] exp_flit_seq;   // Driven ONLY by always @(posedge clk)

    always @(posedge clk) begin
        if (rst) begin
            tx_flit_beat <= 0;
            inj_done_seq <= 0;
        end else if (phy_sym_valid && phy_ready) begin
            if (inj_armed && phy_flit_end)
                inj_done_seq <= inj_arm_seq;

            if (phy_flit_end)
                tx_flit_beat <= 0;
            else if (phy_flit_start)
                tx_flit_beat <= 1;
            else
                tx_flit_beat <= tx_flit_beat + 1;
        end
    end

    integer cyc_cnt;
    always @(posedge clk) begin
        if (rst)
            cyc_cnt <= 0;
        else begin
            cyc_cnt <= cyc_cnt + 1;
            if (cyc_cnt >= WATCHDOG_MAX) begin
                $display("[TIMEOUT] TB5 Watchdog exceeded %0d cycles!", WATCHDOG_MAX);
                $finish;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Extremal Data & TKEEP Generators
    // -------------------------------------------------------------------------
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
        input integer pat_mode;
        input [31:0]  pkt_seed;
        input integer beat_idx;
        input integer valid_bytes;
        integer k;
        begin
            gen_beat512 = 512'd0;
            for (k = 0; k < 64; k = k + 1) begin
                if (k < valid_bytes) begin
                    if (pat_mode == 0)
                        gen_beat512[k*8 +: 8] = 8'h00;
                    else if (pat_mode == 1)
                        gen_beat512[k*8 +: 8] = 8'hFF;
                    else if (pat_mode == 2)
                        gen_beat512[k*8 +: 8] = (((beat_idx + k) & 1) == 0) ? 8'hAA : 8'h55;
                    else
                        gen_beat512[k*8 +: 8] = (pkt_seed[7:0] + (beat_idx * 29) + (k * 7)) & 8'hFF;
                end
            end
        end
    endfunction

    task send_pkt;
        input         src_id;
        input integer pkt_bytes;
        input integer pat_mode;
        input [31:0]  pkt_seed;
        input         record_exp;

        integer total_beats, b, rem_bytes, beat_bytes, slot;
        reg [511:0] beat_data;
        reg [63:0]  beat_keep;
        begin
            if (record_exp) begin
                if (src_id == 1'b0) begin
                    while ((s0_push_cnt - s0_pop_cnt) >= Q_DEPTH) @(posedge clk);
                    slot = s0_push_cnt % Q_DEPTH;
                    u_sb_mem.s0_len[slot]  = pkt_bytes;
                    u_sb_mem.s0_mode[slot] = pat_mode;
                    u_sb_mem.s0_seed[slot] = pkt_seed;
                    s0_push_cnt            = s0_push_cnt + 1;
                end else begin
                    while ((s1_push_cnt - s1_pop_cnt) >= Q_DEPTH) @(posedge clk);
                    slot = s1_push_cnt % Q_DEPTH;
                    u_sb_mem.s1_len[slot]  = pkt_bytes;
                    u_sb_mem.s1_mode[slot] = pat_mode;
                    u_sb_mem.s1_seed[slot] = pkt_seed;
                    s1_push_cnt            = s1_push_cnt + 1;
                end
            end

            total_beats = (pkt_bytes + 63) / 64;
            rem_bytes   = pkt_bytes;
            for (b = 0; b < total_beats; b = b + 1) begin
                beat_bytes = (rem_bytes >= 64) ? 64 : rem_bytes;
                rem_bytes  = rem_bytes - beat_bytes;
                beat_data  = gen_beat512(pat_mode, pkt_seed, b, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                @(negedge clk);
                if (src_id == 1'b0) begin
                    s0_axis_tdata  = beat_data;
                    s0_axis_tkeep  = beat_keep;
                    s0_axis_tlast  = (b == total_beats - 1);
                    s0_axis_tvalid = 1'b1;
                    @(posedge clk);
                    while (!s0_axis_tready) @(posedge clk);
                end else begin
                    s1_axis_tdata  = beat_data;
                    s1_axis_tkeep  = beat_keep;
                    s1_axis_tlast  = (b == total_beats - 1);
                    s1_axis_tvalid = 1'b1;
                    @(posedge clk);
                    while (!s1_axis_tready) @(posedge clk);
                end
            end

            @(negedge clk);
            if (src_id == 1'b0) begin
                s0_axis_tvalid = 1'b0; s0_axis_tlast = 1'b0; s0_axis_tkeep = 64'd0; s0_axis_tdata = 512'd0;
            end else begin
                s1_axis_tvalid = 1'b0; s1_axis_tlast = 1'b0; s1_axis_tkeep = 64'd0; s1_axis_tdata = 512'd0;
            end
        end
    endtask

    task wait_drain;
        input integer max_wait_cyc;
        integer t;
        begin
            t = 0;
            while (((s0_pop_cnt < s0_push_cnt) || (s1_pop_cnt < s1_push_cnt)) && (t < max_wait_cyc)) begin
                @(posedge clk);
                t = t + 1;
            end
            if ((s0_pop_cnt < s0_push_cnt) || (s1_pop_cnt < s1_push_cnt)) begin
                $display("[FAIL][DRAIN] Timed out! S0 %0d/%0d, S1 %0d/%0d",
                         s0_pop_cnt, s0_push_cnt, s1_pop_cnt, s1_push_cnt);
                tb_err_cnt = tb_err_cnt + 1;
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // RX Telemetry, Error Isolation & Payload Scoreboard Monitor
    // -------------------------------------------------------------------------
    reg          rx_in_pkt;
    reg          rx_pkt_src;
    integer      rx_pkt_beat;
    reg          rx_pkt_bad;
    reg          prev_suppress;
    reg          resync_seq_next;

    always @(posedge clk) begin : rx_mon_sb
        reg         cur_src;
        integer     cur_beat;
        reg         cur_bad;
        integer     slot;
        integer     exp_len, exp_mode;
        reg [31:0]  exp_seed;
        integer     exp_total_beats, rem_bytes, beat_bytes;
        reg [511:0] exp_data;
        reg [63:0]  exp_keep;
        reg [15:0]  got_seq;

        if (rst) begin
            s0_pop_cnt      <= 0;
            s1_pop_cnt      <= 0;
            pkts_pass_s0    <= 0;
            pkts_pass_s1    <= 0;
            fec_corr_cnt    <= 0;
            fec_fatal_cnt   <= 0;
            crc_ok_cnt      <= 0;
            crc_err_cnt     <= 0;
            mon_err_cnt     <= 0;
            sb_err_cnt      <= 0;
            rx_in_pkt       <= 1'b0;
            rx_pkt_src      <= 1'b0;
            rx_pkt_beat     <= 0;
            rx_pkt_bad      <= 1'b0;
            exp_flit_seq    <= 16'd0;
            prev_suppress   <= 1'b0;
            resync_seq_next <= 1'b0;
        end else begin
            prev_suppress <= suppress_rx_sb;
            if (prev_suppress && !suppress_rx_sb)
                resync_seq_next <= 1'b1;

            if (fec_corrected) fec_corr_cnt  <= fec_corr_cnt + 1;
            if (fec_fatal)     fec_fatal_cnt <= fec_fatal_cnt + 1;
            if (crc_ok)        crc_ok_cnt    <= crc_ok_cnt + 1;
            if (crc_err)       crc_err_cnt   <= crc_err_cnt + 1;

            if (fault_expect_mode == 0) begin
                if (fec_corrected || fec_fatal || crc_err) begin
                    $display("[ERR][CLEAN] Unexpected fault flag (corr=%0b fatal=%0b crc_err=%0b) at cyc=%0d",
                             fec_corrected, fec_fatal, crc_err, cyc_cnt);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end else if (fault_expect_mode == 1) begin
                if (fec_fatal || crc_err) begin
                    $display("[ERR][1BIT] Unrepaired error (fatal=%0b crc_err=%0b) at cyc=%0d",
                             fec_fatal, crc_err, cyc_cnt);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end else if (fault_expect_mode == 2) begin
                if (m_axis_tvalid) begin
                    $display("[ERR][LEAK] Corrupted victim leaked onto m_axis_tvalid at cyc=%0d!", cyc_cnt);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end

            if (!suppress_rx_sb && m_axis_tvalid && m_axis_tready) begin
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
                        exp_mode = u_sb_mem.s0_mode[slot];
                        exp_seed = u_sb_mem.s0_seed[slot];
                    end else begin
                        slot     = s1_pop_cnt % Q_DEPTH;
                        exp_len  = u_sb_mem.s1_len[slot];
                        exp_mode = u_sb_mem.s1_mode[slot];
                        exp_seed = u_sb_mem.s1_seed[slot];
                    end

                    exp_total_beats = (exp_len + KEEP_W - 1) / KEEP_W;
                    rem_bytes       = exp_len - (cur_beat * KEEP_W);
                    beat_bytes      = (rem_bytes >= KEEP_W) ? KEEP_W : ((rem_bytes > 0) ? rem_bytes : 0);
                    exp_keep        = keep_from_bytes(beat_bytes);
                    exp_data        = gen_beat512(exp_mode, exp_seed, cur_beat, beat_bytes);

                    if (m_axis_tkeep !== exp_keep) cur_bad = 1'b1;

                    if ((cur_beat % 4) == 0) begin
                        got_seq = m_axis_tdata[15:0];
                        if (resync_seq_next) begin
                            if (got_seq !== (exp_flit_seq + 16'd1)) begin
                                $display("[ERR][SEQ_REC] exp=0x%04h got=0x%04h at cyc=%0d",
                                         exp_flit_seq + 16'd1, got_seq, cyc_cnt);
                                cur_bad = 1'b1;
                            end
                            exp_flit_seq    <= got_seq + 16'd1;
                            resync_seq_next <= 1'b0;
                        end else if (got_seq !== exp_flit_seq) begin
                            $display("[ERR][SEQ] exp=0x%04h got=0x%04h at cyc=%0d",
                                     exp_flit_seq, got_seq, cyc_cnt);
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
                        if (cur_bad) sb_err_cnt <= sb_err_cnt + 1;
                        else if (cur_src == 1'b0) pkts_pass_s0 <= pkts_pass_s0 + 1;
                        else                      pkts_pass_s1 <= pkts_pass_s1 + 1;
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
    // Main Invigilator Test Phases
    // -------------------------------------------------------------------------
    integer c, f, pat_m;
    integer base_corr, base_fatal, base_crc_ok, base_crc_err, total_errs;

    initial begin
        rst               = 1'b1;
        phy_ready         = 1'b1;
        m_axis_tready     = 1'b1;
        suppress_rx_sb    = 1'b0;
        fault_expect_mode = 0;

        inj_arm_seq  = 0;
        inj_num_hits = 1;
        hitA_beat = 0; hitA_lane = 0; hitA_sym = 0; hitA_xor = 2'b01;
        hitB_beat = 0; hitB_lane = 0; hitB_sym = 0; hitB_xor = 2'b01;

        s0_axis_tdata = 512'd0; s0_axis_tkeep = 64'd0; s0_axis_tvalid = 1'b0; s0_axis_tlast = 1'b0;
        s1_axis_tdata = 512'd0; s1_axis_tkeep = 64'd0; s1_axis_tvalid = 1'b0; s1_axis_tlast = 1'b0;
        s0_push_cnt = 0; s1_push_cnt = 0; tb_err_cnt = 0;

        repeat (8) @(posedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);

        $display("=================================================================");
        $display(" INVIGILATOR TB5: EXTREMAL PATTERNS, FULL-FLIT FEC & ISOLATION");
        $display("=================================================================");

        // ---------------------------------------------------------------------
        // Phase 1: Extremal Patterns (All-0s, All-1s, Checkerboard)
        // ---------------------------------------------------------------------
        $display("[PHASE 1] Extremal all-0s, all-1s & checkerboard patterns (64B, 256B, 512B)...");
        send_pkt(1'b0,  64, 0, 32'h0, 1'b1);
        send_pkt(1'b1, 256, 0, 32'h0, 1'b1);
        send_pkt(1'b0, 512, 0, 32'h0, 1'b1);
        send_pkt(1'b1,  64, 1, 32'h0, 1'b1);
        send_pkt(1'b0, 256, 1, 32'h0, 1'b1);
        send_pkt(1'b1, 512, 2, 32'h0, 1'b1);
        send_pkt(1'b0, 256, 2, 32'h0, 1'b1);
        wait_drain(1500);
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 2: 10-Case Exhaustive Single-Bit PAM4 Repair Sweep
        // ---------------------------------------------------------------------
        $display("[PHASE 2] 10-case single-bit sweep (all beats 0..7, all lanes, FEC/CRC/all-0s/all-1s)...");
        fault_expect_mode = 1;
        inj_num_hits      = 1;
        hitA_xor          = 2'b01;

        for (c = 0; c < 10; c = c + 1) begin
            pat_m = 3;
            case (c)
                0: begin hitA_beat = 0; hitA_lane = 0; hitA_sym = 0;  pat_m = 0; end // Beat 0 seq on all-0s!
                1: begin hitA_beat = 0; hitA_lane = 2; hitA_sym = 0;  pat_m = 1; end // Beat 0 FEC[1:0] on all-1s!
                2: begin hitA_beat = 1; hitA_lane = 1; hitA_sym = 15; end
                3: begin hitA_beat = 2; hitA_lane = 2; hitA_sym = 7;  end
                4: begin hitA_beat = 3; hitA_lane = 3; hitA_sym = 22; end
                5: begin hitA_beat = 4; hitA_lane = 0; hitA_sym = 10; end
                6: begin hitA_beat = 5; hitA_lane = 1; hitA_sym = 29; end
                7: begin hitA_beat = 6; hitA_lane = 2; hitA_sym = 18; end
                8: begin hitA_beat = 7; hitA_lane = 0; hitA_sym = 1;  end            // FEC[11:4] parity bit
                9: begin hitA_beat = 7; hitA_lane = 3; hitA_sym = 30; end            // CRC-32 trailer bit
            endcase

            base_corr   = fec_corr_cnt;
            base_fatal  = fec_fatal_cnt;
            base_crc_ok = crc_ok_cnt;
            base_crc_err= crc_err_cnt;

            inj_arm_seq = inj_arm_seq + 1;
            send_pkt(c[0], 256, pat_m, 32'h1357_0000 + c, 1'b1);
            wait_drain(500);
            repeat (4) @(posedge clk);

            if ((inj_done_seq != inj_arm_seq) || (fec_corr_cnt != base_corr + 1) ||
                (crc_ok_cnt != base_crc_ok + 1) || (fec_fatal_cnt != base_fatal) || (crc_err_cnt != base_crc_err)) begin
                $display("[FAIL][1BIT_CASE%0d] beat=%0d lane=%0d sym=%0d corr=%0d crc_ok=%0d fatal=%0d crc_err=%0d",
                         c, hitA_beat, hitA_lane, hitA_sym, fec_corr_cnt - base_corr,
                         crc_ok_cnt - base_crc_ok, fec_fatal_cnt - base_fatal, crc_err_cnt - base_crc_err);
                tb_err_cnt = tb_err_cnt + 1;
            end
        end
        fault_expect_mode = 0;
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 3: Cross-Beat 2-Bit & 3-Bit Error Isolation + Clean Recovery
        // ---------------------------------------------------------------------
        $display("[PHASE 3] Cross-beat 2-bit & 3-bit error isolation & squelch + clean recovery...");
        for (f = 0; f < 4; f = f + 1) begin
            suppress_rx_sb    = 1'b1;
            fault_expect_mode = 2;
            base_fatal        = fec_fatal_cnt;
            base_crc_err      = crc_err_cnt;

            if (f == 0) begin
                // 2-bit same beat (Beat 0 Lane 0)
                inj_num_hits = 2;
                hitA_beat = 0; hitA_lane = 0; hitA_sym = 4; hitA_xor = 2'b01;
                hitB_beat = 0; hitB_lane = 0; hitB_sym = 5; hitB_xor = 2'b01;
            end else if (f == 1) begin
                // 1 bit in FEC parity (Beat 7 Lane 0) + 1 bit in Beat 2 payload (cross-beat 2-bit)
                inj_num_hits = 2;
                hitA_beat = 7; hitA_lane = 0; hitA_sym = 0;  hitA_xor = 2'b01;
                hitB_beat = 2; hitB_lane = 3; hitB_sym = 19; hitB_xor = 2'b01;
            end else if (f == 2) begin
                // 1 bit in CRC trailer (Beat 7 Lane 3) + 1 bit in Beat 5 payload (cross-beat 2-bit)
                inj_num_hits = 2;
                hitA_beat = 7; hitA_lane = 3; hitA_sym = 31; hitA_xor = 2'b01;
                hitB_beat = 5; hitB_lane = 1; hitB_sym = 11; hitB_xor = 2'b01;
            end else begin
                // 3-bit odd error (2 bits on Beat 4 Lane 1 + 1 bit on Beat 6 Lane 2 -> CRC catches + squelches!)
                inj_num_hits = 2;
                hitA_beat = 4; hitA_lane = 1; hitA_sym = 8;  hitA_xor = 2'b10; // Binary 2-bit decoded flip!
                hitB_beat = 6; hitB_lane = 2; hitB_sym = 12; hitB_xor = 2'b01; // +1 bit = 3-bit error
            end

            inj_arm_seq = inj_arm_seq + 1;
            send_pkt(1'b0, 256, 3, 32'hBAD0_0000 + f, 1'b0);
            repeat (35) @(posedge clk);

            suppress_rx_sb    = 1'b0;
            fault_expect_mode = 0;

            if ((fec_fatal_cnt == base_fatal) && (crc_err_cnt == base_crc_err)) begin
                $display("[FAIL][ISO_CASE%0d] Multi-bit error went undetected (fatal=0, crc_err=0)!", f);
                tb_err_cnt = tb_err_cnt + 1;
            end else begin
                $display("[PASS][ISO_CASE%0d] Multi-bit fault isolated & squelched (fatal+=%0d, crc_err+=%0d).",
                         f, fec_fatal_cnt - base_fatal, crc_err_cnt - base_crc_err);
            end

            // Follow every squelched packet with a clean recovery packet on S0 and S1
            send_pkt(1'b0, 128, 3, 32'h600D_0000 + f, 1'b1);
            send_pkt(1'b1, 256, 2, 32'h600D_1000 + f, 1'b1);
            wait_drain(500);
        end

        repeat (10) @(posedge clk);
        total_errs = mon_err_cnt + sb_err_cnt + tb_err_cnt;

        $display("=================================================================");
        $display(" TB5 Summary: S0=%0d/%0d pkts, S1=%0d/%0d pkts",
                 pkts_pass_s0, s0_push_cnt, pkts_pass_s1, s1_push_cnt);
        $display(" Telemetry  : crc_ok=%0d, crc_err=%0d, fec_corr=%0d, fec_fatal=%0d",
                 crc_ok_cnt, crc_err_cnt, fec_corr_cnt, fec_fatal_cnt);
        if (total_errs == 0 && (pkts_pass_s0 == s0_push_cnt) && (pkts_pass_s1 == s1_push_cnt))
            $display(" [PASS] TB5 BOUNDARY & ERROR ISOLATION PASSED");
        else
            $display(" [FAIL] TB5 FAILED with %0d error(s) (mon=%0d, sb=%0d, tb=%0d)",
                     total_errs, mon_err_cnt, sb_err_cnt, tb_err_cnt);
        $display("=================================================================");
        $finish;
    end

endmodule
