`timescale 1ns/1ps

// End-to-end test of an image generated from the real checkpoint.
// Build target generates the 4-bank PFN image and an independent C reference.
module tb_checkpoint_weight_rom;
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
    logic signed [63:0] reference [64];
    int rom_reads, streak, max_streak;

    always #5 clk = ~clk;
    assign mem_req_ready = 1'b1;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            mem_rsp_valid <= 1'b0;
            mem_rsp_rdata <= '0;
            rom_reads <= 0;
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
                    $fatal(1, "bad external address");
                if (mem_req_write)
                    memory[mem_req_addr[9:3]] <= $signed(mem_req_wdata);
                else begin
                    mem_rsp_valid <= 1'b1;
                    mem_rsp_rdata <= memory[mem_req_addr[9:3]][31:0];
                end
            end
            if (dut.accelerator.accelerator.engine.read_req) begin
                rom_reads <= rom_reads + 1;
                streak <= streak + 1;
                if (streak + 1 > max_streak)
                    max_streak <= streak + 1;
            end else begin
                streak <= 0;
            end
        end
    end

    laymo_riscv_custom_rom #(.MAX_M(1), .MAX_P(64), .MAX_K(10)) dut (.*);

    task automatic instruction(input logic [6:0] funct7,
                               input logic [31:0] rs1,
                               input logic [31:0] rs2);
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
        for (int t = 0; t < 5000 && !finished; t++) begin
            @(posedge clk);
            #1;
            finished = inst_done;
        end
        if (!finished || inst_error)
            $fatal(1, "instruction %0d done=%0d error=%0d",
                   funct7, finished, inst_error);
    endtask

    initial begin
        clk = 1'b0;
        rst_n = 1'b0;
        inst_valid = 1'b0;
        inst_word = '0;
        rs1_value = '0;
        rs2_value = '0;
        $readmemh("build/checkpoint-rom/expected.mem", reference);
        for (int i = 0; i < 128; i++) memory[i] = '0;
        for (int k = 0; k < 10; k++)
            memory[k] = 64'(k + 1) * 64'd65536;
        repeat (3) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        instruction(7'd7, 0, 16);  // select real PFN layer before any load
        instruction(7'd0, 1, 64);
        instruction(7'd1, 10, 0);
        instruction(7'd2, 0, 0);
        instruction(7'd4, 0, 0);
        instruction(7'd5, 0, 0);
        instruction(7'd6, 0, 0);
        instruction(7'd16, 0, 0);  // A only
        instruction(7'd20, 0, 0);  // stream generated ROM B vectors
        instruction(7'd5, 32*8, 0);
        instruction(7'd19, 0, 0);

        for (int p = 0; p < 64; p++) begin
            if (memory[32+p] !== reference[p])
                $fatal(1, "C[0,%0d] got %0d expected %0d",
                       p, memory[32+p], reference[p]);
        end
        if (rom_reads != 160 || max_streak < 10)
            $fatal(1, "ROM reads=%0d longest streak=%0d", rom_reads, max_streak);
        $display("PASS checkpoint ROM: 64 outputs, 160 vector reads, max streak %0d",
                 max_streak);
        $finish;
    end
endmodule
