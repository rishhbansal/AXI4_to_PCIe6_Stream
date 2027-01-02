`timescale 1ns/1ps
module tb_bridge_regression;
    reg clk = 0;
    always #5 clk = !clk;
    reg rst = 1;

    reg [511:0] input_data [0:1];
    reg [63:0] input_keep [0:1];
    reg [1:0] input_valid = 0, input_last = 0;
    wire [1:0] input_ready;
    wire [63:0] lane [0:3];
    wire phy_valid, phy_start, phy_end, phy_ready, demap_ready;
    reg link_enable = 1;
    reg [63:0] symbol_flip = 0;
    reg flip_on_word_one = 0;
    reg omit_end = 0, early_end = 0, omit_start = 0;

    wire [255:0] rx_data;
    wire rx_valid, rx_ready, rx_start, rx_end;
    wire [511:0] output_data;
    wire [63:0] output_keep;
    wire output_valid, output_last, output_source;
    reg output_ready = 1;
    wire fec_corrected, fec_fatal, crc_ok, crc_err, framing_err;

    integer phy_word, frames, crc_passes, crc_errors, fec_corrections, fec_errors, frame_errors;
    reg saw_fifo_stall;
    assign phy_ready = link_enable && demap_ready;
    wire [63:0] lane0 = lane[0] ^ ((flip_on_word_one && phy_word == 1) ? symbol_flip : 64'd0);

    axi4_pcie6_bridge_top tx (
        .clk(clk), .rst(rst),
        .s0_axis_tdata(input_data[0]), .s0_axis_tkeep(input_keep[0]),
        .s0_axis_tvalid(input_valid[0]), .s0_axis_tlast(input_last[0]), .s0_axis_tready(input_ready[0]),
        .s1_axis_tdata(input_data[1]), .s1_axis_tkeep(input_keep[1]),
        .s1_axis_tvalid(input_valid[1]), .s1_axis_tlast(input_last[1]), .s1_axis_tready(input_ready[1]),
        .phy_lane0_sym(lane[0]), .phy_lane1_sym(lane[1]), .phy_lane2_sym(lane[2]), .phy_lane3_sym(lane[3]),
        .phy_sym_valid(phy_valid), .phy_flit_start(phy_start), .phy_flit_end(phy_end), .phy_ready(phy_ready)
    );

    pcie6_phy_to_protocol demap (
        .clk(clk), .rst(rst),
        .phy_lane0_sym(lane0), .phy_lane1_sym(lane[1]), .phy_lane2_sym(lane[2]), .phy_lane3_sym(lane[3]),
        .phy_sym_valid(phy_valid && link_enable),
        .phy_flit_start(phy_start && !omit_start),
        .phy_flit_end((phy_end && !omit_end) || (early_end && phy_word == 3)),
        .phy_ready(demap_ready), .flit_rx_ready(rx_ready),
        .flit_rx_data(rx_data), .flit_rx_valid(rx_valid), .flit_rx_start(rx_start), .flit_rx_end(rx_end)
    );

    // Inject a valid SEC-DED codeword delta in the reserved trailer nibble.
    // CRC covers bytes 0..249, so this checks format validation independently.
    reg bad_trailer = 0;
    wire [11:0] parity_delta;
    pcie6_fec_encoder u_delta (.data_in({1'b1, {2035{1'b0}}}), .parity_out(parity_delta));
    wire [255:0] checked_word = bad_trailer && rx_end ?
        rx_data ^ {4'h8, parity_delta, 240'd0} : rx_data;

    pcie6_flit_depacketizer rx (
        .clk(clk), .rst(rst),
        .flit_rx_data(checked_word), .flit_rx_valid(rx_valid),
        .flit_rx_start(rx_start), .flit_rx_end(rx_end), .flit_rx_ready(rx_ready),
        .m_axis_tdata(output_data), .m_axis_tkeep(output_keep), .m_axis_tvalid(output_valid),
        .m_axis_tlast(output_last), .m_axis_tsrc(output_source), .m_axis_tready(output_ready),
        .fec_corrected(fec_corrected), .fec_fatal(fec_fatal),
        .crc_ok(crc_ok), .crc_err(crc_err), .framing_err(framing_err)
    );

    reg [511:0] expected_data [0:255];
    reg [63:0] expected_keep [0:255];
    reg expected_last [0:255], expected_source [0:255];
    integer expected_count = 0, received;
    reg phy_stalled, axis_stalled;
    reg [257:0] held_phy;
    reg [577:0] held_axis;

    always @(posedge clk) begin
        if (rst) begin
            phy_word <= 0;
            frames <= 0;
            received <= 0;
            crc_passes <= 0;
            crc_errors <= 0;
            fec_corrections <= 0;
            fec_errors <= 0;
            frame_errors <= 0;
            saw_fifo_stall <= 0;
            phy_stalled <= 0;
            axis_stalled <= 0;
        end else begin
            if (phy_stalled && (!phy_valid || held_phy !== {lane[0], lane[1], lane[2], lane[3], phy_start, phy_end}))
                $fatal(1, "PHY output changed while stalled");
            if (axis_stalled && (!output_valid || held_axis !== {output_data, output_keep, output_last, output_source}))
                $fatal(1, "AXI output changed while stalled");

            phy_stalled <= phy_valid && !phy_ready;
            held_phy <= {lane[0], lane[1], lane[2], lane[3], phy_start, phy_end};
            axis_stalled <= output_valid && !output_ready;
            held_axis <= {output_data, output_keep, output_last, output_source};

            if (phy_valid && phy_ready) begin
                if (phy_start !== (phy_word == 0) || phy_end !== (phy_word == 7))
                    $fatal(1, "TX FLIT boundary at word %0d", phy_word);
                phy_word <= (phy_word + 1) % 8;
                if (phy_end) frames <= frames + 1;
            end
            if (rx_valid && !rx_ready) saw_fifo_stall <= 1;

            if (crc_ok) crc_passes <= crc_passes + 1;
            if (crc_err) crc_errors <= crc_errors + 1;
            if (fec_corrected) fec_corrections <= fec_corrections + 1;
            if (fec_fatal) fec_errors <= fec_errors + 1;
            if (framing_err) frame_errors <= frame_errors + 1;

            if (output_ready && output_valid) begin
                if (received >= expected_count)
                    $fatal(1, "Unexpected AXI beat");
                if (output_keep !== expected_keep[received] ||
                    output_last !== expected_last[received] || output_source !== expected_source[received])
                    $fatal(1, "AXI metadata mismatch at beat %0d", received);
                for (integer b = 0; b < 64; b++)
                    if (output_keep[b] && output_data[b*8 +: 8] !== expected_data[received][b*8 +: 8])
                        $fatal(1, "AXI payload mismatch at beat %0d, byte %0d", received, b);
                received <= received + 1;
            end
        end
    end

    // Independent bit-serial CRC reference over the demapped wire bytes.
    function automatic [31:0] reference_crc(input [1999:0] bytes);
        reg [31:0] checksum;
        checksum = 32'hffffffff;
        for (integer bit_index = 0; bit_index < 2000; bit_index++)
            checksum = (checksum >> 1) ^ ((checksum[0] ^ bytes[bit_index]) ? 32'hedb88320 : 32'd0);
        return ~checksum;
    endfunction

    reg [1791:0] captured_words;
    integer wire_index;
    wire [2047:0] wire_flit = {rx_data, captured_words};
    always @(posedge clk) begin
        if (rst) begin
            wire_index <= 0;
        end else if (rx_valid && rx_ready) begin
            if (rx_start) begin
                captured_words[255:0] <= rx_data;
                wire_index <= 1;
            end else if (wire_index == 7) begin
                if (rx_end && !flip_on_word_one && wire_flit[2031:2000] !== reference_crc(wire_flit[1999:0]))
                    $fatal(1, "Wire CRC differs from the independent reference");
                wire_index <= 0;
            end else begin
                captured_words[wire_index*256 +: 256] <= rx_data;
                wire_index <= wire_index + 1;
            end
        end
    end

    function automatic [511:0] pattern(input integer salt);
        for (integer b = 0; b < 64; b++)
            pattern[b*8 +: 8] = 8'(3*b + salt);
    endfunction

    task automatic expect_beat(input bit source, input integer salt, input [63:0] keep, input bit last);
        expected_data[expected_count] = pattern(salt);
        expected_keep[expected_count] = keep;
        expected_last[expected_count] = last;
        expected_source[expected_count] = source;
        expected_count++;
    endtask

    task automatic send_beat(input bit source, input integer salt, input [63:0] keep, input bit last);
        @(negedge clk);
        input_data[source] = pattern(salt);
        input_keep[source] = keep;
        input_last[source] = last;
        input_valid[source] = 1;
        do @(posedge clk); while (input_ready[source] !== 1'b1);
        #1 input_valid[source] = 0;
    endtask

    task automatic reset_test;
        @(negedge clk);
        rst = 1;
        input_valid = 0;
        expected_count = 0;
        output_ready = 1;
        link_enable = 1;
        flip_on_word_one = 0;
        omit_end = 0;
        early_end = 0;
        omit_start = 0;
        repeat (3) @(negedge clk);
        rst = 0;
    endtask

    task automatic finish_case(input integer expected_frames, input integer good_frames);
        repeat (100) @(negedge clk);
        if (received != expected_count || frames != expected_frames || crc_passes != good_frames)
            $fatal(1, "Expected beats/frames/good %0d/%0d/%0d, got %0d/%0d/%0d",
                expected_count, expected_frames, good_frames, received, frames, crc_passes);
    endtask

    localparam [63:0] FULL = '1, SPARSE = 64'h8001_7100_0000_0110;
    initial begin
        reset_test();
        fork
            begin
                for (integer length = 1; length <= 7; length++) begin
                    for (integer b = 0; b < length; b++) begin
                        expect_beat(0, 16*length+b, b == 1 ? SPARSE : FULL, b == length-1);
                        send_beat(0, 16*length+b, b == 1 ? SPARSE : FULL, b == length-1);
                    end
                end
                expect_beat(0, 120, 64'd0, 1);
                send_beat(0, 120, 64'd0, 1);
            end
            begin
                for (integer cycle = 0; cycle < 500; cycle++) begin
                    @(negedge clk);
                    link_enable = cycle % 7 >= 2;
                    output_ready = cycle % 9 >= 4;
                end
                link_enable = 1;
                output_ready = 1;
            end
        join
        finish_case(13, 13);
        if (frame_errors || fec_errors || crc_errors) $fatal(1, "Unexpected telemetry during clean traffic");

        reset_test();
        expect_beat(0, 1, FULL, 0);
        expect_beat(0, 2, FULL, 1);
        expect_beat(1, 3, SPARSE, 1);
        expect_beat(0, 4, FULL, 1);
        fork
            begin
                send_beat(0, 1, FULL, 0);
                send_beat(0, 2, FULL, 1);
                send_beat(0, 4, FULL, 1);
            end
            begin
                @(negedge clk);
                send_beat(1, 3, SPARSE, 1);
            end
        join
        finish_case(3, 3);

        reset_test();
        output_ready = 0;
        fork
            begin
                for (integer n = 0; n < 24; n++) begin
                    expect_beat(0, n, FULL, 1);
                    send_beat(0, n, FULL, 1);
                end
            end
            begin
                repeat (390) @(negedge clk);
                if (!saw_fifo_stall || rx.fifo_count != 8)
                    $fatal(1, "RX FIFO did not backpressure a full queue");
                output_ready = 1;
            end
        join
        finish_case(24, 24);
        if (frame_errors || fec_errors || crc_errors) $fatal(1, "Unexpected telemetry during FIFO stress");

        for (integer fault = 1; fault <= 3; fault++) begin
            reset_test();
            flip_on_word_one = 1;
            case (fault)
                1: symbol_flip = 64'h1;
                2: symbol_flip = 64'h5;
                3: symbol_flip = 64'h15;
            endcase
            if (fault == 1) expect_beat(0, 6, FULL, 1);
            send_beat(0, 6, FULL, 1);
            finish_case(1, fault == 1 ? 1 : 0);
            if ((fault == 1 && fec_corrections != 1) || (fault == 2 && fec_errors != 1) ||
                (fault == 3 && crc_errors != 1))
                $fatal(1, "Wrong telemetry for %0d flipped bits", fault);
        end

        for (integer fault = 1; fault <= 3; fault++) begin
            reset_test();
            omit_end = fault == 1;
            early_end = fault == 2;
            omit_start = fault == 3;
            send_beat(0, 8, FULL, 1);
            finish_case(1, 0);
            if (!frame_errors || crc_errors || fec_errors)
                $fatal(1, "Malformed frame was not rejected by framing logic");
            omit_end = 0;
            early_end = 0;
            omit_start = 0;
            expect_beat(1, 9, SPARSE, 1);
            send_beat(1, 9, SPARSE, 1);
            finish_case(2, 1);
        end

        reset_test();
        bad_trailer = 1;
        send_beat(0, 12, FULL, 1);
        finish_case(1, 0);
        if (frame_errors != 1 || fec_errors || crc_errors)
            $fatal(1, "Invalid reserved trailer accepted or misclassified");
        bad_trailer = 0;
        reset_test();
        send_beat(0, 10, FULL, 1);
        wait (phy_word == 3);
        reset_test();
        expect_beat(1, 11, FULL, 1);
        send_beat(1, 11, FULL, 1);
        finish_case(1, 1);
        if (frame_errors || fec_errors || crc_errors) $fatal(1, "Unexpected telemetry after reset");

        $display("PASS: payload, TKEEP, TLAST, arbitration, CRC/FEC, malformed framing, FIFO backpressure and reset");
        $finish;
    end

    initial #100000 $fatal(1, "Bridge regression timed out");
endmodule
