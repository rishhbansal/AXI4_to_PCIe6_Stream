`timescale 1ns/1ps
// =============================================================================
// Invigilator Testbench 1: AXI4 Protocol, Packet Framing & TKEEP/Bubble Sweep
// Target Simulator: Xilinx Vivado (xsim) / IEEE 1364-2001 Verilog
//
// Verification Scope (Aligned to Fixed Full-FLIT RTL):
//   1. Reset state & zero X/Z propagation.
//   2. TX PHY & RX AXI4-Stream handshake stability.
//   3. Strict 8-beat PHY FLIT framing & monotonic flit_seq tracking.
//   4. Single-beat unaligned TKEEP sweep (1B..64B) on S0 & S1 (exact m_axis_tkeep).
//   5. Multi-beat FLIT-boundary sweep (65B..1024B) across S0 & S1 (packet-level TLAST).
//   6. Mid-packet producer idle bubbles (tvalid=0) without premature flush.
// =============================================================================

module tb1_sb_mem #(parameter Q_DEPTH = 64) ();
    integer s0_len [0:Q_DEPTH-1];
    reg [7:0] s0_tag [0:Q_DEPTH-1];
    integer s1_len [0:Q_DEPTH-1];
    reg [7:0] s1_tag [0:Q_DEPTH-1];
endmodule

module tb_invig_1_protocol_framing;

    localparam DATA_W       = 512;
    localparam KEEP_W       = DATA_W / 8; // 64
    localparam CLK_PERIOD   = 10;
    localparam Q_DEPTH      = 64;
    localparam WATCHDOG_MAX = 50000;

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

    tb1_sb_mem #(.Q_DEPTH(Q_DEPTH)) u_sb_mem ();

    // Single-driver scoreboard & monitor variables
    integer   s0_push_cnt;    // Driven ONLY by initial
    integer   s0_pop_cnt;     // Driven ONLY by always @(posedge clk)
    integer   s1_push_cnt;    // Driven ONLY by initial
    integer   s1_pop_cnt;     // Driven ONLY by always @(posedge clk)

    integer   pkts_pass_s0;   // Driven ONLY by always @(posedge clk)
    integer   pkts_pass_s1;   // Driven ONLY by always @(posedge clk)
    integer   mon_err_cnt;    // Driven ONLY by always @(posedge clk)
    integer   sb_err_cnt;     // Driven ONLY by always @(posedge clk)
    integer   tb_err_cnt;     // Driven ONLY by initial
    integer   flit_count;     // Driven ONLY by always @(posedge clk)
    integer   crc_ok_cnt, crc_err_cnt, fec_corr_cnt, fec_fatal_cnt;

    reg        mon_arm;       // Driven ONLY by initial
    reg        prev_phy_valid, prev_phy_ready, prev_phy_start, prev_phy_end;
    reg [63:0] prev_lane0, prev_lane1, prev_lane2, prev_lane3;
    integer    flit_beat_cnt;

    reg               prev_m_valid, prev_m_ready, prev_m_last, prev_m_src;
    reg [DATA_W-1:0]  prev_m_data;
    reg [KEEP_W-1:0]  prev_m_keep;

    reg               rx_in_pkt;
    reg               rx_pkt_src;
    integer           rx_pkt_beat;
    reg               rx_pkt_bad;
    reg [15:0]        exp_flit_seq;
    integer           cycle_cnt;

    initial clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    always @(posedge clk) begin
        if (rst) begin
            cycle_cnt <= 0;
        end else begin
            cycle_cnt <= cycle_cnt + 1;
            if (cycle_cnt >= WATCHDOG_MAX) begin
                $display("[FAIL] TB1 WATCHDOG TIMEOUT at cycle %0d (s0_pend=%0d, s1_pend=%0d)",
                         cycle_cnt, (s0_push_cnt - s0_pop_cnt), (s1_push_cnt - s1_pop_cnt));
                $finish;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Shared Data Pattern & TKEEP Generators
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
        input [7:0]   tag;
        input integer beat_idx;
        input integer valid_bytes;
        integer k;
        integer byte_off;
        begin
            gen_beat512 = 512'd0;
            for (k = 0; k < 64; k = k + 1) begin
                if (k < valid_bytes) begin
                    byte_off = beat_idx * 64 + k;
                    if (src_id == 1'b0)
                        gen_beat512[k*8 +: 8] = ((tag + byte_off * 7 + (byte_off >> 6)) & 8'hFF);
                    else
                        gen_beat512[k*8 +: 8] = ((tag ^ (byte_off * 13) ^ (byte_off >> 5)) & 8'hFF);
                end
            end
        end
    endfunction

    // -------------------------------------------------------------------------
    // Protocol, Framing, X-Check & Telemetry Monitors
    // -------------------------------------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            prev_phy_valid <= 1'b0;
            prev_phy_ready <= 1'b0;
            flit_beat_cnt  <= 0;
            prev_m_valid   <= 1'b0;
            prev_m_ready   <= 1'b0;
            mon_err_cnt    <= 0;
            flit_count     <= 0;
            crc_ok_cnt     <= 0;
            crc_err_cnt    <= 0;
            fec_corr_cnt   <= 0;
            fec_fatal_cnt  <= 0;
        end else if (!mon_arm) begin
            prev_phy_valid <= 1'b0;
            prev_phy_ready <= 1'b0;
            flit_beat_cnt  <= 0;
            prev_m_valid   <= 1'b0;
            prev_m_ready   <= 1'b0;
        end else begin
            if ((^s0_axis_tready === 1'bx) || (^s1_axis_tready === 1'bx) ||
                (^phy_sym_valid === 1'bx)  || (^phy_flit_start === 1'bx) ||
                (^phy_flit_end === 1'bx)   || (^m_axis_tvalid === 1'bx)) begin
                $display("[FAIL] Unknown (X/Z) control output at cycle %0d", cycle_cnt);
                mon_err_cnt <= mon_err_cnt + 1;
            end

            if (prev_phy_valid && !prev_phy_ready) begin
                if (!phy_sym_valid || (phy_flit_start !== prev_phy_start) ||
                    (phy_flit_end !== prev_phy_end) ||
                    (phy_lane0_sym !== prev_lane0) || (phy_lane1_sym !== prev_lane1) ||
                    (phy_lane2_sym !== prev_lane2) || (phy_lane3_sym !== prev_lane3)) begin
                    $display("[FAIL] PHY output mutated while phy_ready=0 at cycle %0d", cycle_cnt);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end
            prev_phy_valid <= phy_sym_valid;
            prev_phy_ready <= phy_ready;
            prev_phy_start <= phy_flit_start;
            prev_phy_end   <= phy_flit_end;
            prev_lane0     <= phy_lane0_sym;
            prev_lane1     <= phy_lane1_sym;
            prev_lane2     <= phy_lane2_sym;
            prev_lane3     <= phy_lane3_sym;

            if (phy_sym_valid && phy_ready) begin
                if (flit_beat_cnt == 0) begin
                    if (!phy_flit_start || phy_flit_end) begin
                        $display("[FAIL] PHY FLIT beat 0 framing error at cycle %0d", cycle_cnt);
                        mon_err_cnt <= mon_err_cnt + 1;
                    end
                    flit_beat_cnt <= 1;
                end else if (flit_beat_cnt == 7) begin
                    if (phy_flit_start || !phy_flit_end) begin
                        $display("[FAIL] PHY FLIT beat 7 framing error at cycle %0d", cycle_cnt);
                        mon_err_cnt <= mon_err_cnt + 1;
                    end
                    flit_beat_cnt <= 0;
                    flit_count    <= flit_count + 1;
                end else begin
                    if (phy_flit_start || phy_flit_end) begin
                        $display("[FAIL] Mid-FLIT PHY framing error at beat %0d, cycle %0d", flit_beat_cnt, cycle_cnt);
                        mon_err_cnt <= mon_err_cnt + 1;
                    end
                    flit_beat_cnt <= flit_beat_cnt + 1;
                end
            end

            if (prev_m_valid && !prev_m_ready) begin
                if (!m_axis_tvalid || (m_axis_tdata !== prev_m_data) ||
                    (m_axis_tkeep !== prev_m_keep) || (m_axis_tlast !== prev_m_last) ||
                    (m_axis_tsrc !== prev_m_src)) begin
                    $display("[FAIL] RX m_axis output mutated while m_axis_tready=0 at cycle %0d", cycle_cnt);
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end
            prev_m_valid <= m_axis_tvalid;
            prev_m_ready <= m_axis_tready;
            prev_m_data  <= m_axis_tdata;
            prev_m_keep  <= m_axis_tkeep;
            prev_m_last  <= m_axis_tlast;
            prev_m_src   <= m_axis_tsrc;

            if (crc_ok)        crc_ok_cnt    <= crc_ok_cnt + 1;
            if (crc_err)       crc_err_cnt   <= crc_err_cnt + 1;
            if (fec_corrected) fec_corr_cnt  <= fec_corr_cnt + 1;
            if (fec_fatal)     fec_fatal_cnt <= fec_fatal_cnt + 1;

            if (crc_err || fec_fatal || fec_corrected) begin
                $display("[FAIL] Clean-channel RX error/repair pulsed (crc_err=%b, fec_fatal=%b, fec_corr=%b) at cycle %0d",
                         crc_err, fec_fatal, fec_corrected, cycle_cnt);
                mon_err_cnt <= mon_err_cnt + 1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Packet-Level Byte & TKEEP Scoreboard Checker
    // -------------------------------------------------------------------------
    always @(posedge clk) begin : rx_scoreboard_blk
        reg         cur_src;
        integer     cur_beat;
        reg         cur_bad;
        integer     slot_idx;
        integer     exp_len;
        reg [7:0]   exp_tag;
        integer     exp_total_beats;
        integer     rem_bytes;
        integer     beat_bytes;
        reg [511:0] exp_data;
        reg [63:0]  exp_keep;
        reg [15:0]  got_seq;

        if (rst) begin
            rx_in_pkt    <= 1'b0;
            rx_pkt_src   <= 1'b0;
            rx_pkt_beat  <= 0;
            rx_pkt_bad   <= 1'b0;
            exp_flit_seq <= 16'd0;
            s0_pop_cnt   <= 0;
            s1_pop_cnt   <= 0;
            pkts_pass_s0 <= 0;
            pkts_pass_s1 <= 0;
            sb_err_cnt   <= 0;
        end else if (mon_arm && m_axis_tvalid && m_axis_tready) begin
            cur_src  = rx_in_pkt ? rx_pkt_src  : m_axis_tsrc;
            cur_beat = rx_in_pkt ? rx_pkt_beat : 0;
            cur_bad  = rx_in_pkt ? rx_pkt_bad  : 1'b0;

            if (rx_in_pkt && (m_axis_tsrc !== rx_pkt_src)) begin
                $display("[FAIL] Mid-packet m_axis_tsrc switched (%0b -> %0b) at beat %0d, cycle %0d",
                         rx_pkt_src, m_axis_tsrc, cur_beat, cycle_cnt);
                cur_bad = 1'b1;
            end

            if ((cur_src == 1'b0 && s0_pop_cnt >= s0_push_cnt) ||
                (cur_src == 1'b1 && s1_pop_cnt >= s1_push_cnt)) begin
                $display("[FAIL] Unexpected RX beat for src=%0b (queue empty) at cycle %0d",
                         cur_src, cycle_cnt);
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
                    slot_idx = s0_pop_cnt % Q_DEPTH;
                    exp_len  = u_sb_mem.s0_len[slot_idx];
                    exp_tag  = u_sb_mem.s0_tag[slot_idx];
                end else begin
                    slot_idx = s1_pop_cnt % Q_DEPTH;
                    exp_len  = u_sb_mem.s1_len[slot_idx];
                    exp_tag  = u_sb_mem.s1_tag[slot_idx];
                end

                exp_total_beats = (exp_len + KEEP_W - 1) / KEEP_W;
                rem_bytes       = exp_len - (cur_beat * KEEP_W);
                beat_bytes      = (rem_bytes >= KEEP_W) ? KEEP_W : ((rem_bytes > 0) ? rem_bytes : 0);
                exp_keep        = keep_from_bytes(beat_bytes);
                exp_data        = gen_beat512(cur_src, exp_tag, cur_beat, beat_bytes);

                if (m_axis_tkeep !== exp_keep) begin
                    $display("[FAIL] S%0d Pkt#%0d beat %0d TKEEP mismatch: exp=0x%016h got=0x%016h at cycle %0d",
                             cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, exp_keep, m_axis_tkeep, cycle_cnt);
                    cur_bad = 1'b1;
                end

                if ((cur_beat % 4) == 0) begin
                    got_seq = m_axis_tdata[15:0];
                    if (got_seq !== exp_flit_seq) begin
                        $display("[FAIL] FLIT seq mismatch at S%0d beat %0d: exp=%0d got=%0d at cycle %0d",
                                 cur_src, cur_beat, exp_flit_seq, got_seq, cycle_cnt);
                        cur_bad = 1'b1;
                    end
                    exp_flit_seq <= got_seq + 16'd1;
                    if (m_axis_tdata[511:32] !== exp_data[511:32]) begin
                        $display("[FAIL] S%0d Pkt#%0d beat %0d data[511:32] mismatch at cycle %0d",
                                 cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, cycle_cnt);
                        cur_bad = 1'b1;
                    end
                end else if ((cur_beat % 4) == 1 || (cur_beat % 4) == 2) begin
                    if (m_axis_tdata !== exp_data) begin
                        $display("[FAIL] S%0d Pkt#%0d beat %0d data mismatch at cycle %0d",
                                 cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, cycle_cnt);
                        cur_bad = 1'b1;
                    end
                end else begin
                    if ((m_axis_tdata[255:0]   !== exp_data[255:0]) ||
                        (m_axis_tdata[479:264] !== exp_data[479:264])) begin
                        $display("[FAIL] S%0d Pkt#%0d beat %0d data[479:264,255:0] mismatch at cycle %0d",
                                 cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, cycle_cnt);
                        cur_bad = 1'b1;
                    end
                end

                if (m_axis_tlast) begin
                    if (cur_beat != (exp_total_beats - 1)) begin
                        $display("[FAIL] S%0d Pkt#%0d early/wrong TLAST at beat %0d (expected %0d) at cycle %0d",
                                 cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, exp_total_beats - 1, cycle_cnt);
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
                    if (cur_beat >= (exp_total_beats - 1)) begin
                        $display("[FAIL] S%0d Pkt#%0d missing TLAST at beat %0d at cycle %0d",
                                 cur_src, (cur_src ? s1_pop_cnt : s0_pop_cnt), cur_beat, cycle_cnt);
                        cur_bad = 1'b1;
                    end
                    rx_in_pkt   <= 1'b1;
                    rx_pkt_src  <= cur_src;
                    rx_pkt_beat <= cur_beat + 1;
                    rx_pkt_bad  <= cur_bad;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Packet Drivers
    // -------------------------------------------------------------------------
    task send_pkt_s0;
        input integer pkt_len;
        input [7:0]   tag;
        input integer bubble_cycles;
        integer idx, beat_idx, total_beats, beat_bytes, slot;
        reg [DATA_W-1:0] beat_data;
        reg [KEEP_W-1:0] beat_keep;
        begin
            while ((s0_push_cnt - s0_pop_cnt) >= Q_DEPTH) @(posedge clk);
            slot = s0_push_cnt % Q_DEPTH;
            u_sb_mem.s0_len[slot] = pkt_len;
            u_sb_mem.s0_tag[slot] = tag;
            s0_push_cnt           = s0_push_cnt + 1;

            total_beats = (pkt_len + KEEP_W - 1) / KEEP_W;
            idx         = 0;
            for (beat_idx = 0; beat_idx < total_beats; beat_idx = beat_idx + 1) begin
                beat_bytes = pkt_len - idx;
                if (beat_bytes > KEEP_W) beat_bytes = KEEP_W;
                beat_data  = gen_beat512(1'b0, tag, beat_idx, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                s0_axis_tdata  = beat_data;
                s0_axis_tkeep  = beat_keep;
                s0_axis_tlast  = (beat_idx == total_beats - 1);
                s0_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s0_axis_tready) @(posedge clk);
                #1;
                idx = idx + beat_bytes;

                if ((beat_idx < total_beats - 1) && (bubble_cycles > 0)) begin
                    s0_axis_tvalid = 1'b0;
                    s0_axis_tlast  = 1'b0;
                    s0_axis_tkeep  = {KEEP_W{1'b0}};
                    s0_axis_tdata  = {DATA_W{1'b0}};
                    repeat (bubble_cycles) @(posedge clk);
                    #1;
                end
            end

            s0_axis_tvalid = 1'b0;
            s0_axis_tlast  = 1'b0;
            s0_axis_tkeep  = {KEEP_W{1'b0}};
            s0_axis_tdata  = {DATA_W{1'b0}};
        end
    endtask

    task send_pkt_s1;
        input integer pkt_len;
        input [7:0]   tag;
        input integer bubble_cycles;
        integer idx, beat_idx, total_beats, beat_bytes, slot;
        reg [DATA_W-1:0] beat_data;
        reg [KEEP_W-1:0] beat_keep;
        begin
            while ((s1_push_cnt - s1_pop_cnt) >= Q_DEPTH) @(posedge clk);
            slot = s1_push_cnt % Q_DEPTH;
            u_sb_mem.s1_len[slot] = pkt_len;
            u_sb_mem.s1_tag[slot] = tag;
            s1_push_cnt           = s1_push_cnt + 1;

            total_beats = (pkt_len + KEEP_W - 1) / KEEP_W;
            idx         = 0;
            for (beat_idx = 0; beat_idx < total_beats; beat_idx = beat_idx + 1) begin
                beat_bytes = pkt_len - idx;
                if (beat_bytes > KEEP_W) beat_bytes = KEEP_W;
                beat_data  = gen_beat512(1'b1, tag, beat_idx, beat_bytes);
                beat_keep  = keep_from_bytes(beat_bytes);

                s1_axis_tdata  = beat_data;
                s1_axis_tkeep  = beat_keep;
                s1_axis_tlast  = (beat_idx == total_beats - 1);
                s1_axis_tvalid = 1'b1;

                @(posedge clk);
                while (!s1_axis_tready) @(posedge clk);
                #1;
                idx = idx + beat_bytes;

                if ((beat_idx < total_beats - 1) && (bubble_cycles > 0)) begin
                    s1_axis_tvalid = 1'b0;
                    s1_axis_tlast  = 1'b0;
                    s1_axis_tkeep  = {KEEP_W{1'b0}};
                    s1_axis_tdata  = {DATA_W{1'b0}};
                    repeat (bubble_cycles) @(posedge clk);
                    #1;
                end
            end

            s1_axis_tvalid = 1'b0;
            s1_axis_tlast  = 1'b0;
            s1_axis_tkeep  = {KEEP_W{1'b0}};
            s1_axis_tdata  = {DATA_W{1'b0}};
        end
    endtask

    task wait_queues_drain;
        input integer max_wait_cycles;
        integer w;
        begin
            w = 0;
            while ((((s0_push_cnt - s0_pop_cnt) > 0) || ((s1_push_cnt - s1_pop_cnt) > 0)) && (w < max_wait_cycles)) begin
                @(posedge clk);
                w = w + 1;
            end
            if (((s0_push_cnt - s0_pop_cnt) > 0) || ((s1_push_cnt - s1_pop_cnt) > 0)) begin
                $display("[FAIL] Drain timeout! Pending packets: s0=%0d, s1=%0d",
                         (s0_push_cnt - s0_pop_cnt), (s1_push_cnt - s1_pop_cnt));
                tb_err_cnt = tb_err_cnt + 1;
            end
        end
    endtask

    integer k, total_errs;
    integer len_table [0:11];

    initial begin
        $display("======================================================================");
        $display("  INVIGILATOR TB1: AXI4 PROTOCOL, PACKET FRAMING & TKEEP SWEEP");
        $display("======================================================================");

        rst            = 1'b1;
        mon_arm        = 1'b0;
        s0_axis_tdata  = {DATA_W{1'b0}};
        s0_axis_tkeep  = {KEEP_W{1'b0}};
        s0_axis_tvalid = 1'b0;
        s0_axis_tlast  = 1'b0;
        s1_axis_tdata  = {DATA_W{1'b0}};
        s1_axis_tkeep  = {KEEP_W{1'b0}};
        s1_axis_tvalid = 1'b0;
        s1_axis_tlast  = 1'b0;
        phy_ready      = 1'b1;
        m_axis_tready  = 1'b1;

        s0_push_cnt   = 0;
        s1_push_cnt   = 0;
        tb_err_cnt    = 0;

        repeat (8) @(posedge clk);
        #1;
        rst     = 1'b0;
        mon_arm = 1'b1;
        repeat (2) @(posedge clk);
        #1;

        $display("[*] Phase 1: Single-beat unaligned TKEEP sweep on S0 (1B .. 64B)...");
        send_pkt_s0(1,  8'h11, 0);
        send_pkt_s0(7,  8'h14, 0);
        send_pkt_s0(31, 8'h16, 0);
        send_pkt_s0(63, 8'h19, 0);
        send_pkt_s0(64, 8'h1A, 0);
        wait_queues_drain(1000);

        $display("[*] Phase 2: Single-beat unaligned TKEEP sweep on S1 (1B .. 64B)...");
        send_pkt_s1(1,  8'h21, 0);
        send_pkt_s1(17, 8'h23, 0);
        send_pkt_s1(63, 8'h25, 0);
        send_pkt_s1(64, 8'h26, 0);
        wait_queues_drain(1000);

        $display("[*] Phase 3: Multi-beat FLIT-boundary sweep (65B .. 1024B)...");
        len_table[0]  = 65;
        len_table[1]  = 128;
        len_table[2]  = 192;
        len_table[3]  = 255;
        len_table[4]  = 256;
        len_table[5]  = 257;
        len_table[6]  = 384;
        len_table[7]  = 511;
        len_table[8]  = 512;
        len_table[9]  = 513;
        len_table[10] = 768;
        len_table[11] = 1024;
        for (k = 0; k < 12; k = k + 1) begin
            if ((k % 2) == 0) send_pkt_s0(len_table[k], 8'h40 + k[7:0], 0);
            else              send_pkt_s1(len_table[k], 8'h70 + k[7:0], 0);
        end
        wait_queues_drain(2000);

        $display("[*] Phase 4: Mid-packet producer idle bubbles (1, 4, 11 cycles)...");
        send_pkt_s0(256, 8'hA1, 1);
        send_pkt_s1(512, 8'hB2, 4);
        send_pkt_s0(512, 8'hC3, 11);
        send_pkt_s1(256, 8'hD4, 3);
        wait_queues_drain(2000);

        repeat (15) @(posedge clk);
        total_errs = mon_err_cnt + sb_err_cnt + tb_err_cnt;

        $display("----------------------------------------------------------------------");
        $display("  TB1 Summary: S0 Pkts=%0d/%0d passed, S1 Pkts=%0d/%0d passed, PHY FLITs=%0d",
                 pkts_pass_s0, s0_push_cnt, pkts_pass_s1, s1_push_cnt, flit_count);
        $display("  Telemetry  : crc_ok=%0d, crc_err=%0d, fec_corr=%0d, fec_fatal=%0d",
                 crc_ok_cnt, crc_err_cnt, fec_corr_cnt, fec_fatal_cnt);
        if ((total_errs == 0) && (pkts_pass_s0 == s0_push_cnt) &&
            (pkts_pass_s1 == s1_push_cnt) && (crc_ok_cnt > 0)) begin
            $display("  [PASS] TB1 ALL PROTOCOL & FRAMING CHECKS PASSED");
        end else begin
            $display("  [FAIL] TB1 FAILED with %0d error(s) (mon=%0d, sb=%0d, tb=%0d)",
                     total_errs, mon_err_cnt, sb_err_cnt, tb_err_cnt);
        end
        $display("======================================================================");
        $finish;
    end

endmodule
