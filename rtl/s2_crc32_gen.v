`timescale 1ns/1ps
// -----------------------------------------------------------------------------
// s2_crc32_gen.v -- Parameterized Parallel IEEE 802.3 CRC-32 Beat Calculator
//
// Computes reflected IEEE 802.3 CRC-32 (polynomial 0xEDB88320) over any
// byte-aligned bus width DATA_W (e.g., 32, 64, 128, 256, 512):
//   crc_full : updated CRC across all DATA_W/8 lanes (dead lanes zero-masked)
//   crc_part : updated CRC across only valid lanes where keep[b] == 1
//   nvalid   : count of set bits in keep
// Synthesis unrolls the constant loops into a pure combinational XOR tree.
// -----------------------------------------------------------------------------

module s2_crc32_beat #(parameter DATA_W = 64) (
    input  wire [31:0]          crc_in,
    input  wire [DATA_W-1:0]    data,
    input  wire [DATA_W/8-1:0]  keep,
    output reg  [31:0]          crc_full,
    output reg  [31:0]          crc_part,
    output reg  [7:0]           nvalid
);
    localparam integer BYTES = DATA_W / 8;

    always @* begin : crc_eval
        integer b;
        integer k;
        reg [31:0] cf;
        reg [31:0] cp;
        reg [7:0]  nv;
        reg [7:0]  byte_m;

        cf = crc_in;
        cp = crc_in;
        nv = 8'd0;

        for (b = 0; b < BYTES; b = b + 1) begin
            byte_m = keep[b] ? data[b*8 +: 8] : 8'h00;

            cf = cf ^ {24'd0, byte_m};
            for (k = 0; k < 8; k = k + 1) begin
                cf = cf[0] ? ((cf >> 1) ^ 32'hEDB88320) : (cf >> 1);
            end

            if (keep[b]) begin
                cp = cp ^ {24'd0, data[b*8 +: 8]};
                for (k = 0; k < 8; k = k + 1) begin
                    cp = cp[0] ? ((cp >> 1) ^ 32'hEDB88320) : (cp >> 1);
                end
                nv = nv + 8'd1;
            end
        end

        crc_full = cf;
        crc_part = cp;
        nvalid   = nv;
    end
endmodule

// Bytes 250..255 carry CRC/FEC and are excluded from the CRC calculation.
module pcie6_flit_crc_step (
    input  wire [31:0]  crc_in,
    input  wire [255:0] word_data,
    input  wire         last_word,
    output wire [31:0]  crc_out
);
    wire [31:0] crc_after_26_bytes;
    wire [31:0] crc_after_32_bytes;

    s2_crc32_beat #(.DATA_W(208)) u_prefix (
        .crc_in(crc_in), .data(word_data[207:0]), .keep({26{1'b1}}),
        .crc_full(crc_after_26_bytes), .crc_part(), .nvalid()
    );
    s2_crc32_beat #(.DATA_W(48)) u_suffix (
        .crc_in(crc_after_26_bytes), .data(word_data[255:208]), .keep({6{1'b1}}),
        .crc_full(crc_after_32_bytes), .crc_part(), .nvalid()
    );

    assign crc_out = last_word ? crc_after_26_bytes : crc_after_32_bytes;
endmodule
