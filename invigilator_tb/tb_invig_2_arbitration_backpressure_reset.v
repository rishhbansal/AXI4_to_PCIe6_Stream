`timescale 1ns/1ps
// =============================================================================
// Invigilator Testbench 2: Concurrent Arbitration, Backpressure & Reset Recovery
// Target Simulator: Xilinx Vivado (xsim) / IEEE 1364-2001 Verilog
//
// Verification Scope (Aligned to Fixed Full-FLIT RTL):
//   1. Simultaneous S0 & S1 contention with packet-atomicity & fairness checks.
//   2. Mid-packet stalled master (25-cycle producer pause) without deadlock.
//   3. Pathological phy_ready backpressure (deep stalls, 50% toggle, 70% LFSR).
//   4. Downstream m_axis_tready backpressure stability check (uncoupled PHY).
//   5. Abrupt mid-flight reset during active FLIT + backpressure, followed by
//      clean recovery with zero stale/ghost bytes & reset of flit_seq to 0.
// =============================================================================

module tb2_sb_mem #(parameter Q_DEPTH = 64) ();
    integer s0_id    [0:Q_DEPTH-1];
    integer s0_bytes [0:Q_DEPTH-1];
    integer s1_id    [0:Q_DEPTH-1];
    integer s1_bytes [0:Q_DEPTH-1];
endmodule

module tb_invig_2_arbitration_backpressure_reset;

    localparam DATA_W       = 512;
    localparam KEEP_W       = DATA_W / 8;
    localparam CLK_PERIOD   = 10;
    localparam Q_DEPTH      = 64;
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
    reg                  drv_phy_ready;
    wire                 phy_ready;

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

    assign phy_ready    = drv_phy_ready;
    assign rx_phy_valid = phy_sym_valid & phy_ready;
    assign rx_phy_start = phy_flit_start & phy_ready;
    assign rx_phy_end   = phy_flit_end & phy_ready;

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

    tb2_sb_mem #(.Q_DEPTH(Q_DEPTH)) u_sb_mem ();

    // -------------------------------------------------------------------------
    // Clocks, Control & Single-Driver Variables
    // -------------------------------------------------------------------------
    initial clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    integer s0_push_cnt;      // Driven ONLY by initial
    integer s0_pop_cnt;       // Driven ONLY by always @(posedge clk)
    integer s1_push_cnt;      // Driven ONLY by initial
    integer s1_pop_cnt;       // Driven ONLY by always @(posedge clk)

    integer pkts_pass_s0;     // Driven ONLY by always @(posedge clk)
    integer pkts_pass_s1;     // Driven ONLY by always @(posedge clk)
    integer mon_err_cnt;      // Driven ONLY by always @(posedge clk)
    integer sb_err_cnt;       // Driven ONLY by always @(posedge clk)
    integer tb_err_cnt;       // Driven ONLY by initial
    integer src_switch_cnt;   // Driven ONLY by always @(posedge clk)

    reg         init_reset_active; // Driven ONLY by initial
    reg         suppress_rx_sb;    // Driven ONLY by initial
    reg [15:0]  exp_flit_seq;      // Driven ONLY by always @(posedge clk)

    // Background PHY / Ready Stress Generators
    integer     phy_bp_mode;  // 0=always ready, 1=50% toggle, 2=70% LFSR, 3=periodic deep stall
    reg         m_ready_lfsr_en;
    reg [15:0]  lfsr_phy;
    reg [15:0]  lfsr_m;
    integer     bp_cyc_cnt;

    always @(posedge clk) begin
        if (rst) begin
            drv_phy_ready <= 1'b1;
            m_axis_tready <= 1'b1;
            lfsr_phy      <= 16'hBEEF;
            lfsr_m        <= 16'hCAFE;
            bp_cyc_cnt    <= 0;
        end else begin
            lfsr_phy <= {lfsr_phy[14:0], lfsr_phy[15] ^ lfsr_phy[13] ^ lfsr_phy[12] ^ lfsr_phy[10]};
            lfsr_m   <= {lfsr_m[14:0],   lfsr_m[15]   ^ lfsr_m[13]   ^ lfsr_m[12]   ^ lfsr_m[10]};
            bp_cyc_cnt <= bp_cyc_cnt + 1;

            case (phy_bp_mode)
                0: drv_phy_ready <= 1'b1;
                1: drv_phy_ready <= ~drv_phy_ready;
                2: drv_phy_ready <= (lfsr_phy[3:0] >= 4'd5); // ~68.75% ready
                3: begin
                    if ((bp_cyc_cnt % 24) < 12)
                        drv_phy_ready <= 1'b0;
                    else
                        drv_phy_ready <= 1'b1;
                end
                default: drv_phy_ready <= 1'b1;
            endcase

            if (m_ready_lfsr_en)
                m_axis_tready <= (lfsr_m[2:0] >= 3'd3); // ~62.5% ready
            else
                m_axis_tready <= 1'b1;
        end
    end

    integer cyc_cnt;
    always @(posedge clk) begin
        if (rst)
            cyc_cnt <= 0;
        else begin
            cyc_cnt <= cyc_cnt + 1;
            if (cyc_cnt >= WATCHDOG_MAX) begin
                $display("[TIMEOUT] TB2 Watchdog exceeded %0d cycles!", WATCHDOG_MAX);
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
                    bval = ((src_id ? 8'h90 : 8'h20) + (pkt_id * 19) + (beat_idx * 41) + (k * 7)) & 8'hFF;
                    if (k == 0 && bval == 8'h00)
                        bval = 8'hA5;
                    gen_beat512[k*8 +: 8] = bval[7:0];
                end
            end
        end
    endfunction

    // -------------------------------------------------------------------------
    // Independent S0 and S1 Drivers with Packet-Level Scoreboard Enqueue
    // -------------------------------------------------------------------------
    task send_pkt_s0;
        input integer pkt_id;
        input integer pkt_bytes;
        input integer stall_after_beat; // -1 = no stall
        input integer stall_cycles;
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
                while (!s0_axis_tready && !rst) @(posedge clk);

                if ((stall_after_beat >= 0) && (b == stall_after_beat) && (stall_cycles > 0) && !rst) begin
                    @(negedge clk);
                    s0_axis_tvalid = 1'b0;
                    repeat (stall_cycles) @(posedge clk);
                end
            end

            @(negedge clk);
            s0_axis_tvalid = 1'b0;
            s0_axis_tlast  = 1'b0;
            s0_axis_tkeep  = 64'd0;
            s0_axis_tdata  = 512'd0;
        end
    endtask

    task send_pkt_s1;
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
                while (!s1_axis_tready && !rst) @(posedge clk);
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
    // RX Monitor, AXI-Stream Stability Checker & Packet-Level Scoreboard
    // -------------------------------------------------------------------------
    reg                  prev_rx_valid;
    reg                  prev_rx_ready;
    reg [DATA_W-1:0]     prev_rx_tdata;
    reg [KEEP_W-1:0]     prev_rx_tkeep;
    reg                  prev_rx_tlast;
    reg                  prev_rx_tsrc;

    reg                  rx_in_pkt;
    reg                  rx_pkt_src;
    integer              rx_pkt_beat;
    reg                  rx_pkt_bad;
    reg                  has_prev_src;
    reg                  prev_done_src;
    integer              diag_print_cnt;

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
            prev_rx_valid <= 1'b0;
            prev_rx_ready <= 1'b0;
            prev_rx_tdata <= {DATA_W{1'b0}};
            prev_rx_tkeep <= {KEEP_W{1'b0}};
            prev_rx_tlast <= 1'b0;
            prev_rx_tsrc  <= 1'b0;
            rx_in_pkt     <= 1'b0;
            rx_pkt_src    <= 1'b0;
            rx_pkt_beat   <= 0;
            rx_pkt_bad    <= 1'b0;
            exp_flit_seq  <= 16'd0;
            if (init_reset_active) begin
                s0_pop_cnt     <= 0;
                s1_pop_cnt     <= 0;
                pkts_pass_s0   <= 0;
                pkts_pass_s1   <= 0;
                mon_err_cnt    <= 0;
                sb_err_cnt     <= 0;
                src_switch_cnt <= 0;
                has_prev_src   <= 1'b0;
                prev_done_src  <= 1'b0;
                diag_print_cnt <= 0;
            end
        end else begin
            // 1. AXI-Stream output stability under m_axis_tready backpressure
            if (prev_rx_valid && !prev_rx_ready) begin
                if ((m_axis_tvalid !== 1'b1) ||
                    (m_axis_tdata  !== prev_rx_tdata) ||
                    (m_axis_tkeep  !== prev_rx_tkeep) ||
                    (m_axis_tlast  !== prev_rx_tlast) ||
                    (m_axis_tsrc   !== prev_rx_tsrc)) begin
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][AXIS] m_axis changed while m_axis_tready=0 at t=%0t", $time);
                        diag_print_cnt <= diag_print_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end

            prev_rx_valid <= m_axis_tvalid;
            prev_rx_ready <= m_axis_tready;
            prev_rx_tdata <= m_axis_tdata;
            prev_rx_tkeep <= m_axis_tkeep;
            prev_rx_tlast <= m_axis_tlast;
            prev_rx_tsrc  <= m_axis_tsrc;

            // 2. X/Z detection & clean-channel telemetry check
            if (!suppress_rx_sb) begin
                if (m_axis_tvalid) begin
                    if ((^m_axis_tdata === 1'bx) || (^m_axis_tkeep === 1'bx) ||
                        (m_axis_tlast === 1'bx)  || (m_axis_tsrc === 1'bx)) begin
                        $display("[ERR][XVAL] X/Z on m_axis during active valid at t=%0t", $time);
                        mon_err_cnt <= mon_err_cnt + 1;
                    end
                end
                if (fec_corrected || fec_fatal || crc_err) begin
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][CLEAN_CH] Unexpected fault pulse on clean channel: fec_corr=%0b fec_fatal=%0b crc_err=%0b at t=%0t",
                                 fec_corrected, fec_fatal, crc_err, $time);
                        diag_print_cnt <= diag_print_cnt + 1;
                    end
                    mon_err_cnt <= mon_err_cnt + 1;
                end
            end

            // 3. Packet-Level Scoreboard on m_axis handshake
            if (!suppress_rx_sb && m_axis_tvalid && m_axis_tready) begin
                cur_src  = rx_in_pkt ? rx_pkt_src  : m_axis_tsrc;
                cur_beat = rx_in_pkt ? rx_pkt_beat : 0;
                cur_bad  = rx_in_pkt ? rx_pkt_bad  : 1'b0;

                if (rx_in_pkt && (m_axis_tsrc !== rx_pkt_src)) begin
                    if (diag_print_cnt < 24) begin
                        $display("[ERR][ATOM] m_axis_tsrc changed mid-packet (%0b -> %0b) at beat %0d t=%0t",
                                 rx_pkt_src, m_axis_tsrc, cur_beat, $time);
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
                        if (got_seq !== exp_flit_seq) begin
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
                        if (has_prev_src && (cur_src !== prev_done_src))
                            src_switch_cnt <= src_switch_cnt + 1;
                        has_prev_src  <= 1'b1;
                        prev_done_src <= cur_src;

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
                        if (cur_beat >= (exp_total_beats - 1)) begin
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
    end

    // -------------------------------------------------------------------------
    // Main Test Phases
    // -------------------------------------------------------------------------
    integer p0, p1;
    integer total_err;
    integer sw_before;

    initial begin
        rst               = 1'b1;
        init_reset_active = 1'b1;
        suppress_rx_sb    = 1'b0;
        phy_bp_mode       = 0;
        m_ready_lfsr_en   = 1'b0;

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
        rst               = 1'b0;
        init_reset_active = 1'b0;
        repeat (4) @(posedge clk);

        $display("=================================================================");
        $display(" INVIGILATOR TB2: ARBITRATION, BACKPRESSURE & RESET RECOVERY");
        $display("=================================================================");

        // ---------------------------------------------------------------------
        // Phase 1: Simultaneous S0 & S1 Contention + Fairness Check
        // ---------------------------------------------------------------------
        $display("[PHASE 1] Concurrent S0 + S1 arbitration & fairness...");
        sw_before = src_switch_cnt;
        fork
            begin
                for (p0 = 0; p0 < 8; p0 = p0 + 1) begin
                    if (p0 == 2)      send_pkt_s0(p0, 128, -1, 0, 1'b1);
                    else if (p0 == 5) send_pkt_s0(p0, 512, -1, 0, 1'b1);
                    else              send_pkt_s0(p0, 256, -1, 0, 1'b1);
                end
            end
            begin
                for (p1 = 0; p1 < 8; p1 = p1 + 1) begin
                    if (p1 == 3)      send_pkt_s1(p1, 192, 1'b1);
                    else if (p1 == 6) send_pkt_s1(p1, 512, 1'b1);
                    else              send_pkt_s1(p1, 256, 1'b1);
                end
            end
        join
        wait_drain(1500);
        if ((src_switch_cnt - sw_before) < 2) begin
            $display("[FAIL][FAIR] Insufficient arbitration switching (%0d switches)",
                     src_switch_cnt - sw_before);
            tb_err_cnt = tb_err_cnt + 1;
        end else begin
            $display("[PASS][PHASE 1] Arbitration switched %0d times.", src_switch_cnt - sw_before);
        end

        // ---------------------------------------------------------------------
        // Phase 2: Mid-Packet Stalled Master (25-cycle S0 Pause)
        // ---------------------------------------------------------------------
        $display("[PHASE 2] Mid-packet stalled S0 master (25-cycle pause) + S1 contender...");
        fork
            begin
                send_pkt_s0(10, 512, 2, 25, 1'b1);
                send_pkt_s0(11, 256, -1, 0, 1'b1);
            end
            begin
                for (p1 = 10; p1 < 14; p1 = p1 + 1)
                    send_pkt_s1(p1, 256, 1'b1);
            end
        join
        wait_drain(1500);

        // ---------------------------------------------------------------------
        // Phase 3: Pathological phy_ready Backpressure (Modes 3, 1, 2)
        // ---------------------------------------------------------------------
        $display("[PHASE 3a] Deep periodic phy_ready stalls (12 cyc low)...");
        phy_bp_mode = 3;
        fork
            begin
                send_pkt_s0(20, 512, -1, 0, 1'b1);
                send_pkt_s0(21, 256, -1, 0, 1'b1);
            end
            begin
                send_pkt_s1(20, 512, 1'b1);
                send_pkt_s1(21, 256, 1'b1);
            end
        join
        wait_drain(2500);

        $display("[PHASE 3b] 50%% alternating phy_ready toggle...");
        phy_bp_mode = 1;
        fork
            begin
                send_pkt_s0(22, 256, -1, 0, 1'b1);
                send_pkt_s0(23, 512, -1, 0, 1'b1);
            end
            begin
                send_pkt_s1(22, 256, 1'b1);
                send_pkt_s1(23, 512, 1'b1);
            end
        join
        wait_drain(2500);

        $display("[PHASE 3c] 70%% LFSR pseudo-random phy_ready...");
        phy_bp_mode = 2;
        fork
            begin
                send_pkt_s0(24, 512, -1, 0, 1'b1);
                send_pkt_s0(25, 256, -1, 0, 1'b1);
            end
            begin
                send_pkt_s1(24, 512, 1'b1);
                send_pkt_s1(25, 256, 1'b1);
            end
        join
        wait_drain(2500);
        phy_bp_mode = 0;
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 4: Downstream m_axis_tready Backpressure (Uncoupled PHY!)
        // ---------------------------------------------------------------------
        $display("[PHASE 4] Downstream m_axis_tready LFSR backpressure (uncoupled from PHY)...");
        m_ready_lfsr_en = 1'b1;
        fork
            begin
                for (p0 = 30; p0 < 34; p0 = p0 + 1)
                    send_pkt_s0(p0, 512, -1, 0, 1'b1);
            end
            begin
                for (p1 = 30; p1 < 34; p1 = p1 + 1)
                    send_pkt_s1(p1, 256, 1'b1);
            end
        join
        wait_drain(3000);
        m_ready_lfsr_en = 1'b0;
        repeat (6) @(posedge clk);

        // ---------------------------------------------------------------------
        // Phase 5: Abrupt Mid-Flight Reset + Ghost-Byte & Recovery Verification
        // ---------------------------------------------------------------------
        $display("[PHASE 5] Abrupt mid-flight reset during active FLIT + backpressure...");
        suppress_rx_sb = 1'b1;
        phy_bp_mode    = 3;

        fork : mid_flight_victim
            begin
                send_pkt_s0(40, 1024, -1, 0, 1'b0);
            end
            begin
                send_pkt_s1(40, 1024, 1'b0);
            end
            begin
                repeat (18) @(posedge clk);
                rst = 1'b1;
                disable mid_flight_victim;
            end
        join

        s0_axis_tvalid = 1'b0;
        s0_axis_tlast  = 1'b0;
        s0_axis_tkeep  = 64'd0;
        s0_axis_tdata  = 512'd0;
        s1_axis_tvalid = 1'b0;
        s1_axis_tlast  = 1'b0;
        s1_axis_tkeep  = 64'd0;
        s1_axis_tdata  = 512'd0;
        phy_bp_mode    = 0;

        repeat (10) @(posedge clk);
        rst = 1'b0;
        repeat (10) @(posedge clk);

        if (m_axis_tvalid !== 1'b0 || phy_sym_valid !== 1'b0) begin
            $display("[FAIL][RST] Ghost valid active after reset release (m_valid=%0b phy_valid=%0b)",
                     m_axis_tvalid, phy_sym_valid);
            tb_err_cnt = tb_err_cnt + 1;
        end

        suppress_rx_sb = 1'b0;

        $display("[PHASE 5] Streaming post-reset recovery packets (expecting seq reset to 0x0000)...");
        fork
            begin
                send_pkt_s0(50, 256, -1, 0, 1'b1);
                send_pkt_s0(51, 512, -1, 0, 1'b1);
                send_pkt_s0(52, 64,  -1, 0, 1'b1);
            end
            begin
                send_pkt_s1(50, 256, 1'b1);
                send_pkt_s1(51, 512, 1'b1);
                send_pkt_s1(52, 64,  1'b1);
            end
        join
        wait_drain(1500);

        repeat (10) @(posedge clk);

        total_err = mon_err_cnt + sb_err_cnt + tb_err_cnt;
        $display("=================================================================");
        $display(" TB2 Summary: S0=%0d/%0d pkts, S1=%0d/%0d pkts, Switches=%0d",
                 pkts_pass_s0, s0_push_cnt, pkts_pass_s1, s1_push_cnt, src_switch_cnt);
        $display(" Errors     : mon_err=%0d, sb_err=%0d, tb_err=%0d",
                 mon_err_cnt, sb_err_cnt, tb_err_cnt);
        if (total_err == 0 && (pkts_pass_s0 == s0_push_cnt) && (pkts_pass_s1 == s1_push_cnt))
            $display(" [PASS] TB2 COMPLETED SUCCESSFULLY");
        else
            $display(" [FAIL] TB2 FAILED with %0d error(s)", total_err);
        $display("=================================================================");
        $finish;
    end

endmodule
