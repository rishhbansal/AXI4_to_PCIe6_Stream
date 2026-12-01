`timescale 1ns/1ps
// -----------------------------------------------------------------------------
// pcie6_fec.v -- Forward Error Correction (FEC) Engine for PCIe Gen 6 FLITs
//
// Implements a full-FLIT [2048, 2036, 4] Extended Hamming SEC-DED code
// (Single Error Correction, Double Error Detection):
// - Protects all 2036 non-FEC bits of every 256-Byte (2048-bit) FLIT across
//   all 8 PHY beats and all 4 lanes.
// - Compile-time elaborated parity masks (HMASK0..HMASK10) eliminate runtime
//   combinational loops for fast simulation and clean timing closure.
// - Parity bits P[10:0] occupy power-of-2 codeword positions (1, 2, ..., 1024);
//   non-power-of-2 positions in 1..2047 carry the 2036 protected FLIT bits.
// - Overall parity P[11] covers all 2047 data + Hamming parity bits so any
//   1-bit error (in data or parity) recovers with err_fatal=0, and any
//   2-bit error anywhere in the 2048-bit FLIT flags err_fatal=1.
// -----------------------------------------------------------------------------

module pcie6_fec_encoder (
    input  wire [2035:0] data_in,     // 2036 protected FLIT bits
    output wire [11:0]   parity_out   // {P11 overall, P10..P0 Hamming parity}
);
    function [2035:0] calc_hmask;
        input integer pbit;
        integer h;
        integer k;
        reg [2035:0] mask;
        begin
            mask = 2036'd0;
            k    = 0;
            for (h = 1; h < 2048; h = h + 1) begin
                if ((h & (h - 1)) != 0) begin
                    mask[k] = ((h >> pbit) & 1) ? 1'b1 : 1'b0;
                    k       = k + 1;
                end
            end
            calc_hmask = mask;
        end
    endfunction

    localparam [2035:0] HMASK0  = calc_hmask(0);
    localparam [2035:0] HMASK1  = calc_hmask(1);
    localparam [2035:0] HMASK2  = calc_hmask(2);
    localparam [2035:0] HMASK3  = calc_hmask(3);
    localparam [2035:0] HMASK4  = calc_hmask(4);
    localparam [2035:0] HMASK5  = calc_hmask(5);
    localparam [2035:0] HMASK6  = calc_hmask(6);
    localparam [2035:0] HMASK7  = calc_hmask(7);
    localparam [2035:0] HMASK8  = calc_hmask(8);
    localparam [2035:0] HMASK9  = calc_hmask(9);
    localparam [2035:0] HMASK10 = calc_hmask(10);

    wire [10:0] p_synd = {
        ^(data_in & HMASK10),
        ^(data_in & HMASK9),
        ^(data_in & HMASK8),
        ^(data_in & HMASK7),
        ^(data_in & HMASK6),
        ^(data_in & HMASK5),
        ^(data_in & HMASK4),
        ^(data_in & HMASK3),
        ^(data_in & HMASK2),
        ^(data_in & HMASK1),
        ^(data_in & HMASK0)
    };

    wire p_overall = (^data_in) ^ (^p_synd);
    assign parity_out = {p_overall, p_synd};
endmodule


module pcie6_fec_decoder (
    input  wire [2035:0] data_in,
    input  wire [11:0]   parity_in,
    output reg  [2035:0] data_out,
    output wire          err_corrected, // Single-bit error corrected (or parity flip absorbed)
    output wire          err_fatal      // Uncorrectable double-bit error detected
);
    function [2035:0] calc_hmask;
        input integer pbit;
        integer h;
        integer k;
        reg [2035:0] mask;
        begin
            mask = 2036'd0;
            k    = 0;
            for (h = 1; h < 2048; h = h + 1) begin
                if ((h & (h - 1)) != 0) begin
                    mask[k] = ((h >> pbit) & 1) ? 1'b1 : 1'b0;
                    k       = k + 1;
                end
            end
            calc_hmask = mask;
        end
    endfunction

    localparam [2035:0] HMASK0  = calc_hmask(0);
    localparam [2035:0] HMASK1  = calc_hmask(1);
    localparam [2035:0] HMASK2  = calc_hmask(2);
    localparam [2035:0] HMASK3  = calc_hmask(3);
    localparam [2035:0] HMASK4  = calc_hmask(4);
    localparam [2035:0] HMASK5  = calc_hmask(5);
    localparam [2035:0] HMASK6  = calc_hmask(6);
    localparam [2035:0] HMASK7  = calc_hmask(7);
    localparam [2035:0] HMASK8  = calc_hmask(8);
    localparam [2035:0] HMASK9  = calc_hmask(9);
    localparam [2035:0] HMASK10 = calc_hmask(10);

    wire [10:0] syn_calc = {
        ^(data_in & HMASK10),
        ^(data_in & HMASK9),
        ^(data_in & HMASK8),
        ^(data_in & HMASK7),
        ^(data_in & HMASK6),
        ^(data_in & HMASK5),
        ^(data_in & HMASK4),
        ^(data_in & HMASK3),
        ^(data_in & HMASK2),
        ^(data_in & HMASK1),
        ^(data_in & HMASK0)
    };

    wire [10:0] syn_diff         = syn_calc ^ parity_in[10:0];
    wire        p_overall_calc   = (^data_in) ^ (^parity_in[10:0]);
    wire        overall_mismatch = (p_overall_calc != parity_in[11]);
    wire        has_syn_error    = (syn_diff != 11'd0);
    wire        is_pow2_syn      = ((syn_diff & (syn_diff - 11'd1)) == 11'd0);
    wire        do_data_flip     = overall_mismatch && has_syn_error && !is_pow2_syn;

    assign err_corrected = overall_mismatch;
    assign err_fatal     = has_syn_error && !overall_mismatch;

    // Exact bijection from non-power-of-2 Hamming position h in [3..2047]
    // to 0-indexed data bit k in [0..2035]: k = h - floor(log2(h)) - 2
    reg [3:0]  log2_h;
    reg [10:0] err_bit_idx;

    always @* begin
        if (syn_diff[10])      log2_h = 4'd10;
        else if (syn_diff[9])  log2_h = 4'd9;
        else if (syn_diff[8])  log2_h = 4'd8;
        else if (syn_diff[7])  log2_h = 4'd7;
        else if (syn_diff[6])  log2_h = 4'd6;
        else if (syn_diff[5])  log2_h = 4'd5;
        else if (syn_diff[4])  log2_h = 4'd4;
        else if (syn_diff[3])  log2_h = 4'd3;
        else if (syn_diff[2])  log2_h = 4'd2;
        else                   log2_h = 4'd1;

        err_bit_idx = syn_diff - {7'd0, log2_h} - 11'd2;

        data_out = data_in;
        if (do_data_flip && (err_bit_idx < 11'd2036)) begin
            data_out[err_bit_idx] = ~data_in[err_bit_idx];
        end
    end
endmodule


module pcie6_fec_encoder_pipe (
    input  wire          clk,
    input  wire          rst,
    input  wire [2035:0] data_in,     // 2036 protected FLIT bits
    output reg  [11:0]   parity_out   // Registered {P11 overall, P10..P0 Hamming} (2-cycle latency)
);
    function [2035:0] calc_hmask;
        input integer pbit;
        integer h;
        integer k;
        reg [2035:0] mask;
        begin
            mask = 2036'd0;
            k    = 0;
            for (h = 1; h < 2048; h = h + 1) begin
                if ((h & (h - 1)) != 0) begin
                    mask[k] = ((h >> pbit) & 1) ? 1'b1 : 1'b0;
                    k       = k + 1;
                end
            end
            calc_hmask = mask;
        end
    endfunction

    localparam [2035:0] HMASK0  = calc_hmask(0);
    localparam [2035:0] HMASK1  = calc_hmask(1);
    localparam [2035:0] HMASK2  = calc_hmask(2);
    localparam [2035:0] HMASK3  = calc_hmask(3);
    localparam [2035:0] HMASK4  = calc_hmask(4);
    localparam [2035:0] HMASK5  = calc_hmask(5);
    localparam [2035:0] HMASK6  = calc_hmask(6);
    localparam [2035:0] HMASK7  = calc_hmask(7);
    localparam [2035:0] HMASK8  = calc_hmask(8);
    localparam [2035:0] HMASK9  = calc_hmask(9);
    localparam [2035:0] HMASK10 = calc_hmask(10);

    // Stage 1: 8 independent slices (7x256b + 1x244b = 2036b) to cut XOR depth & routing span
    reg [7:0] s_synd0, s_synd1, s_synd2, s_synd3, s_synd4, s_synd5;
    reg [7:0] s_synd6, s_synd7, s_synd8, s_synd9, s_synd10;
    reg [7:0] s_all;

    integer s;
    always @(posedge clk) begin
        if (rst) begin
            s_synd0    <= 8'd0; s_synd1  <= 8'd0; s_synd2  <= 8'd0; s_synd3  <= 8'd0;
            s_synd4    <= 8'd0; s_synd5  <= 8'd0; s_synd6  <= 8'd0; s_synd7  <= 8'd0;
            s_synd8    <= 8'd0; s_synd9  <= 8'd0; s_synd10 <= 8'd0; s_all    <= 8'd0;
            parity_out <= 12'd0;
        end else begin
            for (s = 0; s < 7; s = s + 1) begin
                s_synd0[s]  <= ^(data_in[s*256 +: 256] & HMASK0[s*256 +: 256]);
                s_synd1[s]  <= ^(data_in[s*256 +: 256] & HMASK1[s*256 +: 256]);
                s_synd2[s]  <= ^(data_in[s*256 +: 256] & HMASK2[s*256 +: 256]);
                s_synd3[s]  <= ^(data_in[s*256 +: 256] & HMASK3[s*256 +: 256]);
                s_synd4[s]  <= ^(data_in[s*256 +: 256] & HMASK4[s*256 +: 256]);
                s_synd5[s]  <= ^(data_in[s*256 +: 256] & HMASK5[s*256 +: 256]);
                s_synd6[s]  <= ^(data_in[s*256 +: 256] & HMASK6[s*256 +: 256]);
                s_synd7[s]  <= ^(data_in[s*256 +: 256] & HMASK7[s*256 +: 256]);
                s_synd8[s]  <= ^(data_in[s*256 +: 256] & HMASK8[s*256 +: 256]);
                s_synd9[s]  <= ^(data_in[s*256 +: 256] & HMASK9[s*256 +: 256]);
                s_synd10[s] <= ^(data_in[s*256 +: 256] & HMASK10[s*256 +: 256]);
                s_all[s]    <= ^data_in[s*256 +: 256];
            end
            s_synd0[7]  <= ^(data_in[2035:1792] & HMASK0[2035:1792]);
            s_synd1[7]  <= ^(data_in[2035:1792] & HMASK1[2035:1792]);
            s_synd2[7]  <= ^(data_in[2035:1792] & HMASK2[2035:1792]);
            s_synd3[7]  <= ^(data_in[2035:1792] & HMASK3[2035:1792]);
            s_synd4[7]  <= ^(data_in[2035:1792] & HMASK4[2035:1792]);
            s_synd5[7]  <= ^(data_in[2035:1792] & HMASK5[2035:1792]);
            s_synd6[7]  <= ^(data_in[2035:1792] & HMASK6[2035:1792]);
            s_synd7[7]  <= ^(data_in[2035:1792] & HMASK7[2035:1792]);
            s_synd8[7]  <= ^(data_in[2035:1792] & HMASK8[2035:1792]);
            s_synd9[7]  <= ^(data_in[2035:1792] & HMASK9[2035:1792]);
            s_synd10[7] <= ^(data_in[2035:1792] & HMASK10[2035:1792]);
            s_all[7]    <= ^data_in[2035:1792];

            // Stage 2: Combine registered slice parities into final 12-bit SEC-DED parity
            parity_out[10:0] <= {
                ^s_synd10, ^s_synd9, ^s_synd8, ^s_synd7, ^s_synd6,
                ^s_synd5,  ^s_synd4, ^s_synd3, ^s_synd2, ^s_synd1, ^s_synd0
            };
            parity_out[11] <= (^s_all) ^ (^s_synd10) ^ (^s_synd9) ^ (^s_synd8)
                            ^ (^s_synd7) ^ (^s_synd6) ^ (^s_synd5) ^ (^s_synd4)
                            ^ (^s_synd3) ^ (^s_synd2) ^ (^s_synd1) ^ (^s_synd0);
        end
    end
endmodule
