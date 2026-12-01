`timescale 1ns/1ps
// =============================================================================
// Invigilator Testbench 3: Sustained Jumbo/Tensor Saturation & PAM4/FEC Faults
// Target Simulator: Xilinx Vivado (xsim) / IEEE 1364-2001 Verilog
//
// Verification Scope (Aligned to Fixed Full-FLIT RTL):
//   1. Sustained line-rate mixed SmartNIC (64B..9000B Jumbo) + ML tensor (1KB..4KB)
//      concurrent streaming at 100% duty cycle with packet-level TLAST & TKEEP.
//   2. Gray-coded PAM4 1-bit symbol fault matrix across lanes 0..3 and beats 0, 3, 7
//      -> verifies full-FLIT SEC-DED repairs every beat (fec_corrected=1, crc_ok=1).
//   3. Multi-bit burst noise on Beat 0 Lane 0 -> verifies fec_fatal=1 + inline
//      packet squelch (Packet B dropped), followed by clean recovery on Packet C.
// =============================================================================

module tb3_sb_mem #(parameter Q_DEPTH = 64) ();
    integer s0_id    [0:Q_DEPTH-1];
    integer s0_bytes [0:Q_DEPTH-1];
    integer s1_id    [0:Q_DEPTH-1];
    integer s1_bytes [0:Q_DEPTH-1];
endmodule

module tb_invig_3_pam4_fec_saturation;

    localparam DATA_W       = 512;
    localparam KEEP_W       = DATA_W / 8;
    localparam CLK_PERIOD   = 10;
    localparam Q_DEPTH      = 64;
    localparam WATCHDOG_MAX = 120000;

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
    // Fault Injector Control (single-driver request/ack handshake)
    //   mode 1: single-bit PAM4 symbol error (sym ^ 2'b01) -> guaranteed 1-bit
    //           post-Gray-demap flip across all 4 PAM4 symbols
    //   mode 2: 2-bit burst noise on adjacent symbols (mask64 = 64'h0005 << 2*s)
    // -------------------------------------------------------------------------
    integer fault_mode;         // 0=clean, 1=single-bit PAM4, 2=multi-bit burst
    integer fault_arm_seq;      // Driven ONLY by initial
    integer fault_done_seq;     // Driven ONLY by always @(posedge clk)
    wire    fault_armed;
    integer fault_target_beat;  // 0..7
    integer fault_target_lane;  // 0..3
    integer fault_target_sym;   // 0..31
    integer tx_flit_beat;

    assign fault_armed = (fault_arm_seq != fault_done_seq);

    always @(*) begin : chan_fault_comb
        reg [1:0]  orig_s;
        reg [1:0]  new_s;
        reg [63:0] mask64;

        ch_lane0_sym = phy_lane0_sym;
        ch_lane1_sym = phy_lane1_sym;
        ch_lane2_sym = phy_lane2_sym;
        ch_lane3_sym = phy_lane3_sym;

        if (fault_armed && (fault_mode != 0) && phy_sym_valid && phy_ready &&
            (tx_flit_beat == fault_target_beat)) begin
            if (fault_mode == 1) begin
                if (fault_target_lane == 0) begin
                    orig_s = phy_lane0_sym[(fault_target_sym * 2) +: 2];
                    new_s  = orig_s ^ 2'b01;
                    ch_lane0_sym[(fault_target_sym * 2) +: 2] = new_s;
                end else if (fault_target_lane == 1) begin
                    orig_s = phy_lane1_sym[(fault_target_sym * 2) +: 2];
                    new_s  = orig_s ^ 2'b01;
                    ch_lane1_sym[(fault_target_sym * 2) +: 2] = new_s;
                end else if (fault_target_lane == 2) begin
                    orig_s = phy_lane2_sym[(fault_target_sym * 2) +: 2];
                    new_s  = orig_s ^ 2'b01;
                    ch_lane2_sym[(fault_target_sym * 2) +: 2] = new_s;
                end else begin
                    orig_s = phy_lane3_sym[(fault_target_sym * 2) +: 2];
                    new_s  = orig_s ^ 2'b01;
                    ch_lane3_sym[(fault_target_sym * 2) +: 2] = new_s;
                end
            end else if (fault_mode == 2) begin
                mask64 = (64'h0000_0000_0000_0005 << (fault_target_sym * 2));
                if (fault_target_lane == 0)
                    ch_lane0_sym = phy_lane0_sym ^ mask64;
                else if (fault_target_lane == 1)
                    ch_lane1_sym = phy_lane1_sym ^ mask64;
                else if (fault_target_lane == 2)
                    ch_lane2_sym = phy_lane2_sym ^ mask64;
                else
                    ch_lane3_sym = phy_lane3_sym ^ mask64;
            end
        end
    end

    // -------------------------------------------------------------------------
    // DUT & Closed-Loop RX Instantiation
    // -------------------------------------------------------------------------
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

    tb3_sb_mem #(.Q_DEPTH(Q_DEPTH)) u_sb_mem ();

    // -------------------------------------------------------------------------
    // Clocks, Telemetry & Scoreboard Variables (Single-Driver Compliant)
    // -------------------------------------------------------------------------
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

    reg         suppress_rx_sb;    // Driven ONLY by initial (1 during burst fault victim)
    integer     fault_expect_mode; // Driven ONLY by initial (0=clean, 1=expect fec_corr, 2=expect fatal/crc_err)
    reg [15:0]  exp_flit_seq;      // Driven ONLY by always @(posedge clk)

    always @(posedge clk) begin
        if (rst) begin
            tx_flit_beat   <= 0;
            fault_done_seq <= 0;
        end else if (phy_sym_valid && phy_ready) begin
            if (fault_armed && (fault_mode != 0) && (tx_flit_beat == fault_target_beat)) begin
                fault_done_seq <= fault_arm_seq;
            end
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
                $display("[TIMEOUT] TB3 Watchdog exceeded %0d cycles!", WATCHDOG_MAX);
                $finish;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Deterministic 512-bit Beat & Keep Helper Functions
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
        input         src_id;
        input integer pkt_id;
        input integer beat_idx;
        input integer valid_bytes;
        integer k;
        integer bval;
        begin
            gen_beat512 = 512'd0;
            for (k = 0; k < 64; k = k + 1) begin
                if (k < valid_bytes) begin
                    bval = ((src_id ? 8'hB0 : 8'h30) + (pkt_id * 23) + (beat_idx * 37) + (k * 13)) & 8'hFF;
                    if (k == 0 && bval == 8'h00)
                        bval = 8'h5C;
                    gen_beat512[k*8 +: 8] = bval[7:0];
                end
            end
        end
    endfunction

    // -------------------------------------------------------------------------
    // Concurrent Zero-Bubble Drivers with Packet-Level Scoreboard Enqueue
    // -------------------------------------------------------------------------
    task stream_pkt_s0;
        input integer pkt_id;
        input integer pkt_bytes;
        input         record_exp;

        integer total_beats;
        integer b;
        integer rem_bytes;
        integer beat_bytes;
        integer slot;
        reg [511:0] beat_data;
        reg [63:0]  beat_keep;
        begin
            if (record_exp) begin
                while ((s0_push_cnt - s0_pop_cnt) >= Q_DEPTH) @(posedge clk);
                slot = s0_push_cnt % Q_DEPTH;
                u_sb_mem.s0_id[slot]    = pkt_id;
                u_sb_mem.s0_bytes[slot] = pkt_bytes;
                s0_push_cnt             = s0_push_cnt + 1;
            end

            total_beats = (pkt_bytes + 63) / 64;
            rem_bytes   = pkt_bytes;

            for (b = 0; b < total_beats; b = b + 1) begin
                beat_bytes = (rem_bytes >= 64) ? 64 : rem_bytes;
                rem_bytes  = rem_bytes - beat_bytes;
                beat_data  = gen_beat512(1'b0, pkt_id, b, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                @(negedge clk);
                s0_axis_tdata  = beat_data;
                s0_axis_tkeep  = beat_keep;
                s0_axis_tlast  = (b == total_beats - 1);
                s0_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s0_axis_tready) @(posedge clk);
            end

            @(negedge clk);
            s0_axis_tvalid = 1'b0;
            s0_axis_tlast  = 1'b0;
            s0_axis_tkeep  = 64'd0;
            s0_axis_tdata  = 512'd0;
        end
    endtask

    task stream_pkt_s1;
        input integer pkt_id;
        input integer pkt_bytes;
        input         record_exp;

        integer total_beats;
        integer b;
        integer rem_bytes;
        integer beat_bytes;
        integer slot;
        reg [511:0] beat_data;
        reg [63:0]  beat_keep;
        begin
            if (record_exp) begin
                while ((s1_push_cnt - s1_pop_cnt) >= Q_DEPTH) @(posedge clk);
                slot = s1_push_cnt % Q_DEPTH;
                u_sb_mem.s1_id[slot]    = pkt_id;
                u_sb_mem.s1_bytes[slot] = pkt_bytes;
                s1_push_cnt             = s1_push_cnt + 1;
            end

            total_beats = (pkt_bytes + 63) / 64;
            rem_bytes   = pkt_bytes;

            for (b = 0; b < total_beats; b = b + 1) begin
                beat_bytes = (rem_bytes >= 64) ? 64 : rem_bytes;
                rem_bytes  = rem_bytes - beat_bytes;
                beat_data  = gen_beat512(1'b1, pkt_id, b, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                @(negedge clk);
                s1_axis_tdata  = beat_data;
                s1_axis_tkeep  = beat_keep;
                s1_axis_tlast  = (b == total_beats - 1);
                s1_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s1_axis_tready) @(posedge clk);
            end

            @(negedge clk);
            s1_axis_tvalid = 1'b0;
            s1_axis_tlast  = 1'b0;
            s1_axis_tkeep  = 64'd0;
            s1_axis_tdata  = 512'd0;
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
                $display("[FAIL][DRAIN] Timed out! S0 %0d/%0d pkts, S1 %0d/%0d pkts",
                         s0_pop_cnt, s0_push_cnt, s1_pop_cnt, s1_push_cnt);
                tb_err_cnt = tb_err_cnt + 1;
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // RX Telemetry & Packet-Level Scoreboard Monitor
    // -------------------------------------------------------------------------
    reg          rx_in_pkt;
    reg          rx_pkt_src;
    integer      rx_pkt_beat;
    reg          rx_pkt_bad;
    reg          prev_suppress;
    reg          resync_seq_next;
    integer      diag_print_cnt;

    always @(posedge clk) begin : rx_mon_sb
        reg         cur_src;
        integer     cur_beat;
        reg         cur_bad;
        integer     slot;
        integer     exp_id;
        integer     exp_len;
        integer     exp_total_beats;
        integer     rem_bytes;
        integer     beat_bytes;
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
            diag_print_cnt  <= 0;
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
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][CLEAN_CH] Fault flag on clean channel: fec_corr=%0b fec_fatal=%0b crc_err=%0b at t=%0t",
                                 fec_corrected, fec_fatal, crc_err, $time);
                        diag_print_cnt <= diag_print_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end else if (fault_expect_mode == 1) begin
                if (fec_fatal || crc_err) begin
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][FEC_1BIT] Unexpected fatal/crc_err during single-bit PAM4 test: fatal=%0b crc_err=%0b at t=%0t",
                                 fec_fatal, crc_err, $time);
                        diag_print_cnt <= diag_print_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end else if (fault_expect_mode == 2) begin
                // Squelch verification: Packet B must NEVER emerge on m_axis_tvalid
                if (m_axis_tvalid) begin
                    $display("[ERR][SQUELCH] Corrupted Packet B leaked onto m_axis_tvalid at t=%0t!", $time);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end

            if (!suppress_rx_sb && m_axis_tvalid && m_axis_tready) begin
                cur_src  = rx_in_pkt ? rx_pkt_src  : m_axis_tsrc;
                cur_beat = rx_in_pkt ? rx_pkt_beat : 0;
                cur_bad  = rx_in_pkt ? rx_pkt_bad  : 1'b0;

                if (rx_in_pkt && (m_axis_tsrc !== rx_pkt_src)) begin
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][ATOM] m_axis_tsrc changed mid-packet at t=%0t", $time);
                        diag_print_cnt <= diag_print_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                    cur_bad      = 1'b1;
                end

                if ((cur_src == 1'b0 && s0_pop_cnt >= s0_push_cnt) ||
                    (cur_src == 1'b1 && s1_pop_cnt >= s1_push_cnt)) begin
                    $display("[ERR][SB_S%0d] Unexpected beat when queue empty at t=%0t", cur_src, $time);
                    sb_err_cnt <= sb_err_cnt + 1;
                    if (m_axis_tlast) begin
                        rx_in_pkt   <= 1'b0;
                        rx_pkt_beat <= 0;
                        rx_pkt_bad  <= 1'b0;
                    end else begin
                        rx_in_pkt   <= 1'b1;
                        rx_pkt_src  <= cur_src;
                        rx_pkt_beat <= cur_beat + 1;
                        rx_pkt_bad  <= 1'b1;
                    end
                end else begin
                    if (cur_src == 1'b0) begin
                        slot    = s0_pop_cnt % Q_DEPTH;
                        exp_id  = u_sb_mem.s0_id[slot];
                        exp_len = u_sb_mem.s0_bytes[slot];
                    end else begin
                        slot    = s1_pop_cnt % Q_DEPTH;
                        exp_id  = u_sb_mem.s1_id[slot];
                        exp_len = u_sb_mem.s1_bytes[slot];
                    end

                    exp_total_beats = (exp_len + KEEP_W - 1) / KEEP_W;
                    rem_bytes       = exp_len - (cur_beat * KEEP_W);
                    beat_bytes      = (rem_bytes >= KEEP_W) ? KEEP_W : ((rem_bytes > 0) ? rem_bytes : 0);
                    exp_keep        = keep_from_bytes(beat_bytes);
                    exp_data        = gen_beat512(cur_src, exp_id, cur_beat, beat_bytes);

                    if (m_axis_tkeep !== exp_keep) begin
                        if (diag_print_cnt < 24) begin
                            $display("[ERR][KEEP] S%0d Pkt#%0d beat %0d tkeep mismatch at t=%0t",
                                     cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, $time);
                            diag_print_cnt <= diag_print_cnt + 1;
                        end
                        cur_bad = 1'b1;
                    end

                    if ((cur_beat % 4) == 0) begin
                        got_seq = m_axis_tdata[15:0];
                        if (resync_seq_next) begin
                            if (got_seq !== (exp_flit_seq + 16'd1)) begin
                                $display("[ERR][SEQ_REC] Post-fault recovery seq mismatch: exp=0x%04h got=0x%04h at t=%0t",
                                         (exp_flit_seq + 16'd1), got_seq, $time);
                                cur_bad = 1'b1;
                            end
                            exp_flit_seq    <= got_seq + 16'd1;
                            resync_seq_next <= 1'b0;
                        end else if (got_seq !== exp_flit_seq) begin
                            if (diag_print_cnt < 24) begin
                                $display("[ERR][SEQ] FLIT seq mismatch (src=%0b): exp=0x%04h got=0x%04h at t=%0t",
                                         cur_src, exp_flit_seq, got_seq, $time);
                                diag_print_cnt <= diag_print_cnt + 1;
                            end
                            cur_bad      = 1'b1;
                            exp_flit_seq <= got_seq + 16'd1;
                        end else begin
                            exp_flit_seq <= exp_flit_seq + 16'd1;
                        end

                        if (m_axis_tdata[511:32] !== exp_data[511:32]) begin
                            if (diag_print_cnt < 24) begin
                                $display("[ERR][SB_S%0d] Pkt#%0d beat %0d[511:32] mismatch at t=%0t",
                                         cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, $time);
                                diag_print_cnt <= diag_print_cnt + 1;
                            end
                            cur_bad = 1'b1;
                        end
                    end else if ((cur_beat % 4) == 1 || (cur_beat % 4) == 2) begin
                        if (m_axis_tdata !== exp_data) begin
                            if (diag_print_cnt < 24) begin
                                $display("[ERR][SB_S%0d] Pkt#%0d beat %0d mismatch at t=%0t",
                                         cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, $time);
                                diag_print_cnt <= diag_print_cnt + 1;
                            end
                            cur_bad = 1'b1;
                        end
                    end else begin
                        if ((m_axis_tdata[255:0]   !== exp_data[255:0]) ||
                            (m_axis_tdata[479:264] !== exp_data[479:264])) begin
                            if (diag_print_cnt < 24) begin
                                $display("[ERR][SB_S%0d] Pkt#%0d beat %0d payload mismatch at t=%0t",
                                         cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, $time);
                                diag_print_cnt <= diag_print_cnt + 1;
                            end
                            cur_bad = 1'b1;
                        end
                    end

                    if (m_axis_tlast) begin
                        if (cur_beat != (exp_total_beats - 1)) begin
                            if (diag_print_cnt < 24) begin
                                $display("[ERR][LEN] S%0d Pkt#%0d tlast at beat %0d (exp %0d) at t=%0t",
                                         cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, exp_total_beats - 1, $time);
                                diag_print_cnt <= diag_print_cnt + 1;
                            end
                            cur_bad = 1'b1;
                        end

                        if (cur_bad) sb_err_cnt <= sb_err_cnt + 1;
                        else if (cur_src == 1'b0) pkts_pass_s0 <= pkts_pass_s0 + 1;
                        else                      pkts_pass_s1 <= pkts_pass_s1 + 1;

                        if (cur_src == 1'b0) s0_pop_cnt <= s0_pop_cnt + 1;
                        else                 s1_pop_cnt <= s1_pop_cnt + 1;

                        rx_in_pkt   <= 1'b0;
                        rx_pkt_beat <= 0;
                        rx_pkt_bad  <= 1'b0;
                    end else begin
                        if (cur_beat >= (exp_total_beats - 1))
                            cur_bad = 1'b1;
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
    // Main Test Sequence
    // -------------------------------------------------------------------------
    integer c;
    integer base_fec_corr, base_fec_fatal, base_crc_ok, base_crc_err;
    integer total_err;

    initial begin
        rst               = 1'b1;
        phy_ready         = 1'b1;
        m_axis_tready     = 1'b1;
        suppress_rx_sb    = 1'b0;
        fault_expect_mode = 0;

        fault_mode        = 0;
        fault_arm_seq     = 0;
        fault_target_beat = 7;
        fault_target_lane = 0;
        fault_target_sym  = 0;

        s0_axis_tdata     = 512'd0;
        s0_axis_tkeep     = 64'd0;
        s0_axis_tvalid    = 1'b0;
        s0_axis_tlast     = 1'b0;
        s1_axis_tdata     = 512'd0;
        s1_axis_tkeep     = 64'd0;
        s1_axis_tvalid    = 1'b0;
        s1_axis_tlast     = 1'b0;

        s0_push_cnt       = 0;
        s1_push_cnt       = 0;
        tb_err_cnt        = 0;

        repeat (8) @(posedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);

        $display("=================================================================");
        $display(" INVIGILATOR TB3: JUMBO/TENSOR SATURATION & PAM4/FEC FAULT MATRIX");
        $display("=================================================================");

        // ---------------------------------------------------------------------
        // Phase 1: Sustained Line-Rate Concurrent SmartNIC + ML Saturation
        // ---------------------------------------------------------------------
        $display("[PHASE 1] Concurrent SmartNIC (64B..9000B) + ML (1KB..4KB) saturation...");
        fork
            begin
                stream_pkt_s0(0,   64, 1'b1);
                stream_pkt_s0(1,  128, 1'b1);
                stream_pkt_s0(2,  512, 1'b1);
                stream_pkt_s0(3, 1518, 1'b1);
                stream_pkt_s0(4, 4096, 1'b1);
                stream_pkt_s0(5, 9000, 1'b1);
            end
            begin
                stream_pkt_s1(0, 1024, 1'b1);
                stream_pkt_s1(1, 2048, 1'b1);
                stream_pkt_s1(2, 4096, 1'b1);
            end
        join
        wait_drain(6000);
        repeat (6) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 2: 8-Case Single-Bit PAM4 Channel Error Injection Matrix
        //   Covers payload beats (7, 3, 0), lanes 0..3, CRC trailer (beat 7 sym 31),
        //   and FEC parity positions themselves (beat 0 sym 8, beat 7 sym 0).
        // ---------------------------------------------------------------------
        $display("[PHASE 2] 8-case single-bit PAM4 fault matrix across Beats 7, 3, 0, Lanes 0..3 & FEC parity...");
        fault_expect_mode = 1;

        for (c = 0; c < 8; c = c + 1) begin
            case (c)
                0: begin fault_target_beat = 7; fault_target_lane = 3; fault_target_sym = 31; end // CRC trailer bit
                1: begin fault_target_beat = 7; fault_target_lane = 1; fault_target_sym = 12; end // Upper payload
                2: begin fault_target_beat = 7; fault_target_lane = 0; fault_target_sym = 8;  end
                3: begin fault_target_beat = 7; fault_target_lane = 2; fault_target_sym = 20; end
                4: begin fault_target_beat = 3; fault_target_lane = 1; fault_target_sym = 5;  end // Mid-FLIT beat 3
                5: begin fault_target_beat = 0; fault_target_lane = 0; fault_target_sym = 16; end // Beat 0 payload
                6: begin fault_target_beat = 7; fault_target_lane = 0; fault_target_sym = 0;  end // FEC[11:4] parity bit
                7: begin fault_target_beat = 0; fault_target_lane = 2; fault_target_sym = 0;  end // FEC[3:0] parity bit (byte 2 -> L2)
            endcase

            base_fec_corr  = fec_corr_cnt;
            base_fec_fatal = fec_fatal_cnt;
            base_crc_ok    = crc_ok_cnt;
            base_crc_err   = crc_err_cnt;

            fault_mode    = 1;
            fault_arm_seq = fault_arm_seq + 1;

            stream_pkt_s0(20 + c, 256, 1'b1);
            wait_drain(1000);
            repeat (4) @(posedge clk);

            if (fault_done_seq != fault_arm_seq) begin
                $display("[FAIL][PAM4_CASE%0d] Fault injector did not trigger!", c);
                tb_err_cnt = tb_err_cnt + 1;
            end
            if ((fec_corr_cnt == base_fec_corr) || (crc_ok_cnt == base_crc_ok) ||
                (fec_fatal_cnt != base_fec_fatal) || (crc_err_cnt != base_crc_err)) begin
                $display("[FAIL][PAM4_CASE%0d] Beat=%0d Lane=%0d Sym=%0d: fec_corr=%0d(exp+1) crc_ok=%0d(exp+1) fatal=%0d crc_err=%0d",
                         c, fault_target_beat, fault_target_lane, fault_target_sym,
                         fec_corr_cnt - base_fec_corr, crc_ok_cnt - base_crc_ok,
                         fec_fatal_cnt - base_fec_fatal, crc_err_cnt - base_crc_err);
                tb_err_cnt = tb_err_cnt + 1;
            end else begin
                $display("[PASS][PAM4_CASE%0d] Beat=%0d Lane=%0d Sym=%0d single-bit error corrected.",
                         c, fault_target_beat, fault_target_lane, fault_target_sym);
            end
        end
        fault_mode        = 0;
        fault_expect_mode = 0;
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 3: Clean Packet A -> 2-Bit Burst Fault Packet B -> Clean Recovery C
        // ---------------------------------------------------------------------
        $display("[PHASE 3a] Clean baseline Packet A before burst noise...");
        stream_pkt_s0(30, 512, 1'b1);
        wait_drain(1000);
        repeat (4) @(posedge clk);

        $display("[PHASE 3b] Injecting 2-bit burst error on Beat 0 Lane 0 (Packet B)...");
        suppress_rx_sb    = 1'b1;
        fault_expect_mode = 2;
        base_fec_fatal    = fec_fatal_cnt;
        base_crc_err      = crc_err_cnt;

        fault_target_beat = 0;
        fault_target_lane = 0;
        fault_target_sym  = 4;
        fault_mode        = 2;
        fault_arm_seq     = fault_arm_seq + 1;

        stream_pkt_s0(31, 256, 1'b0);
        repeat (40) @(posedge clk);

        fault_mode        = 0;
        suppress_rx_sb    = 1'b0;
        fault_expect_mode = 0;

        if ((fec_fatal_cnt == base_fec_fatal) && (crc_err_cnt == base_crc_err)) begin
            $display("[FAIL][BURST] Silent fault pass! Beat0 Lane0 2-bit burst yielded fec_fatal=0 and crc_err=0.");
            tb_err_cnt = tb_err_cnt + 1;
        end else begin
            $display("[PASS][BURST] Multi-bit burst fault flagged & squelched (delta fatal=%0d, delta crc_err=%0d).",
                     fec_fatal_cnt - base_fec_fatal, crc_err_cnt - base_crc_err);
        end

        $display("[PHASE 3c] Post-fault clean recovery Packet C (512B S0 + 256B S1)...");
        fork
            stream_pkt_s0(32, 512, 1'b1);
            stream_pkt_s1(32, 256, 1'b1);
        join
        wait_drain(1500);
        repeat (8) @(posedge clk);

        total_err = mon_err_cnt + sb_err_cnt + tb_err_cnt;
        $display("=================================================================");
        $display(" TB3 Summary  : S0=%0d/%0d pkts, S1=%0d/%0d pkts",
                 pkts_pass_s0, s0_push_cnt, pkts_pass_s1, s1_push_cnt);
        $display(" Telemetry    : crc_ok=%0d, crc_err=%0d, fec_corr=%0d, fec_fatal=%0d",
                 crc_ok_cnt, crc_err_cnt, fec_corr_cnt, fec_fatal_cnt);
        if (total_err == 0 && (pkts_pass_s0 == s0_push_cnt) && (pkts_pass_s1 == s1_push_cnt))
            $display(" [PASS] TB3 COMPLETED SUCCESSFULLY");
        else
            $display(" [FAIL] TB3 FAILED with %0d error(s) (mon=%0d, sb=%0d, tb=%0d)",
                     total_err, mon_err_cnt, sb_err_cnt, tb_err_cnt);
        $display("=================================================================");
        $finish;
    end

endmodule
