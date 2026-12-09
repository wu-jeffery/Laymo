`timescale 1ns/1ps

module tb_banked_weight_rom;
    logic clk, rst_n, inst_valid;
    logic inst_ready, inst_done, inst_error;
    logic [31:0] inst_word, rs1_value, rs2_value;
    logic [4:0] rs1_index, rs2_index;
    logic mem_req_valid, mem_req_ready, mem_req_write;
    logic [63:0] mem_req_addr, mem_req_wdata;
    logic [31:0] mem_req_read_words, mem_req_read_stride_bytes, mem_req_write_words;
    logic mem_rsp_valid;
    logic [31:0] mem_rsp_rdata;
    logic signed [63:0] memory [128];
    int rom_requests, streak, max_streak;

    always #5 clk = ~clk;
    assign mem_req_ready = 1'b1;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            mem_rsp_valid <= 1'b0;
            mem_rsp_rdata <= '0;
            rom_requests <= 0;
            streak <= 0;
            max_streak <= 0;
        end else begin
            mem_rsp_valid <= 1'b0;
            if (mem_req_valid && mem_req_ready) begin
                if (mem_req_read_words != (mem_req_write ? 0 : 1) ||
                    mem_req_read_stride_bytes != 0 ||
                    mem_req_write_words != (mem_req_write ? 1 : 0))
                    $fatal(1, "unexpected scalar memory request metadata");
                if (mem_req_addr[2:0] != 0 || mem_req_addr / 8 >= 128)
                    $fatal(1, "bad external memory address");
                if (mem_req_write)
                    memory[mem_req_addr[9:3]] <= $signed(mem_req_wdata);
                else begin
                    mem_rsp_valid <= 1'b1;
                    mem_rsp_rdata <= memory[mem_req_addr[9:3]][31:0];
                end
            end
            if (dut.accelerator.engine.read_req &&
                dut.accelerator.engine.use_weight_rom_reg) begin
                rom_requests <= rom_requests + 1;
                streak <= streak + 1;
                if (streak + 1 > max_streak)
                    max_streak <= streak + 1;
            end else begin
                streak <= 0;
            end
        end
    end

    laymo_riscv_custom #(
        .N(4), .MAX_M(4), .MAX_P(8), .MAX_K(4),
        .WEIGHT_ROM_ENABLE(1'b1), .WEIGHT_ROM_ONLY(1'b1),
        .WEIGHT_ROM_DEPTH(8),
        .WEIGHT_ROM_PREFIX("rtl/dv/banked_rom")
    ) dut (.*);

    task automatic instruction(input logic [6:0] funct7,
                               input logic [31:0] rs1,
                               input logic [31:0] rs2,
                               input bit expected_error);
        bit finished;
        @(negedge clk);
        if (!inst_ready) $fatal(1, "instruction port not ready");
        inst_word = {funct7, 5'd2, 5'd1, 3'd0, 5'd0, 7'h0b};
        rs1_value = rs1;
        rs2_value = rs2;
        inst_valid = 1'b1;
        @(posedge clk);
        #1;
        if (rs1_index != 1 || rs2_index != 2)
            $fatal(1, "register index decode failed");
        inst_valid = 1'b0;
        finished = inst_done;
        for (int t = 0; t < 500 && !finished; t++) begin
            @(posedge clk);
            #1;
            finished = inst_done;
        end
        if (!finished || inst_error !== expected_error)
            $fatal(1, "instruction %0d done=%0d error=%0d m=%0d p=%0d k=%0d bcol=%0d rombase=%0d groups=%0d",
                   funct7, finished, inst_error,
                   dut.m_reg, dut.p_reg, dut.k_reg, dut.b_col_reg,
                   dut.rom_base_row_reg, dut.rom_groups_per_k_reg);
    endtask

    initial begin
        clk = 1'b0;
        rst_n = 1'b0;
        inst_valid = 1'b0;
        inst_word = '0;
        rs1_value = '0;
        rs2_value = '0;
        for (int i = 0; i < 128; i++) memory[i] = '0;
        // Layer 0: A[2,3] * B[3,6]. Only A comes from external RAM.
        memory[0] = 64'sd65536;
        memory[1] = 64'sd0;
        memory[2] = 64'sd131072;
        memory[3] = -64'sd65536;
        memory[4] = 64'sd65536;
        memory[5] = 64'sd65536;
        // Layer 1: A[1,2] * B[2,3] at ROM base row 6.
        memory[16] = 64'sd131072;
        memory[17] = -64'sd65536;
        repeat (3) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        instruction(7'd7, 0, 2, 1'b0);  // select ROM layer before loading A
        instruction(7'd0, 2, 6, 1'b0);  // M,P
        instruction(7'd1, 3, 0, 1'b0);  // K
        instruction(7'd2, 0, 0, 1'b0);  // A scratchpad origin
        instruction(7'd3, 0, 0, 1'b1);  // ROM-only hardware rejects SET_B
        instruction(7'd4, 0, 0, 1'b0);  // C scratchpad origin
        instruction(7'd5, 0, 0, 1'b0);  // A RAM byte address
        instruction(7'd6, 0, 0, 1'b0);  // packed A rows
        instruction(7'd16, 0, 0, 1'b0); // LOAD_A
        instruction(7'd17, 0, 0, 1'b1); // ROM-only hardware rejects LOAD_B
        instruction(7'd18, 0, 0, 1'b1); // and scratchpad GEMM
        instruction(7'd20, 0, 0, 1'b0); // GEMM_ROM (no LOAD_B)
        instruction(7'd5, 64*8, 0, 1'b0);
        instruction(7'd19, 0, 0, 1'b0); // STORE_C
        for (int c = 0; c < 6; c++) begin
            if (memory[64+c] !== 64'((27 + 3*c) * 65536))
                $fatal(1, "layer 0 C[0,%0d] = %0d", c, memory[64+c]);
            if (memory[70+c] !== 64'((19 + 64'(c)) * 65536))
                $fatal(1, "layer 0 C[1,%0d] = %0d", c, memory[70+c]);
        end

        // Select the second output-column group without a B input or reload.
        instruction(7'd0, 2, 2, 1'b0);
        instruction(7'd8, 0, 4, 1'b0);  // ROM K/column offset
        instruction(7'd20, 0, 0, 1'b0);
        instruction(7'd5, 80*8, 0, 1'b0);
        instruction(7'd19, 0, 0, 1'b0);
        if (memory[80] !== 64'sd2555904 || memory[81] !== 64'sd2752512 ||
            memory[82] !== 64'sd1507328 || memory[83] !== 64'sd1572864)
            $fatal(1, "ROM column offset result mismatch");

        instruction(7'd7, 6, 1, 1'b0);  // select second layer before loading A
        instruction(7'd0, 1, 3, 1'b0);
        instruction(7'd1, 2, 0, 1'b0);
        instruction(7'd2, 0, 0, 1'b0);
        instruction(7'd4, 2, 0, 1'b0);
        instruction(7'd5, 16*8, 0, 1'b0);
        instruction(7'd16, 0, 0, 1'b0);
        instruction(7'd20, 0, 0, 1'b0);
        instruction(7'd5, 96*8, 0, 1'b0);
        instruction(7'd19, 0, 0, 1'b0);
        if (memory[96] !== -64'sd131072 ||
            memory[97] !== 64'sd327680 ||
            memory[98] !== -64'sd32768)
            $fatal(1, "second ROM layer result mismatch");
        instruction(7'd7, 8, 1, 1'b0);
        instruction(7'd20, 0, 0, 1'b1); // reject out-of-range ROM row
        if (rom_requests != 11 || max_streak < 3)
            $fatal(1, "ROM streaming: requests=%0d longest_streak=%0d",
                   rom_requests, max_streak);
        $display("PASS banked ROM: two layer bases, partial tile, %0d vector reads, longest streak %0d",
                 rom_requests, max_streak);
        $finish;
    end
endmodule
