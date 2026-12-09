`timescale 1ns/1ps

module tb_laymo_accelerator #(
    parameter bit A_VECTOR_READ_ENABLE = 1,
    parameter bit C_VECTOR_WRITE_ENABLE = 1,
    parameter int READ_LATENCY = 4,
    parameter int N = 4,
    parameter bit STALL_REQUESTS = 0
);
    import laymo_command_pkg::*;
    localparam int ROWS = N + 3;
    localparam int COLS = N + 3;
    localparam int INNER = 5;
    localparam int A_WORD = 16;
    localparam int B_WORD = A_WORD + ROWS * 8;
    localparam int B_STRIDE = COLS + 3;
    localparam int C_STRIDE = COLS + 2;
    localparam int C_WORD = B_WORD + INNER * B_STRIDE;
    localparam int MEM_WORDS = C_WORD + ROWS * C_STRIDE;
    localparam int WRITE_LANES = C_VECTOR_WRITE_ENABLE ? N : 1;
    localparam int MEM_INDEX_BITS = $clog2(MEM_WORDS);
    logic clk;
    logic rst_n = 1'b0;
    logic cmd_valid = 1'b0;
    logic cmd_ready, cmd_busy, cmd_done, cmd_error;
    logic [2:0] cmd_opcode = '0;
    logic [31:0] cmd_m = '0, cmd_p = '0, cmd_k = '0;
    logic [31:0] cmd_rom_base_row = '0, cmd_rom_groups_per_k = '0;
    logic [63:0] cmd_ext_addr = '0;
    logic [31:0] cmd_ext_stride_bytes = '0;
    logic [31:0] cmd_a_row = '0, cmd_a_k = '0;
    logic [31:0] cmd_b_k = '0, cmd_b_col = '0;
    logic [31:0] cmd_c_row = '0, cmd_c_col = '0;
    logic mem_req_valid, mem_req_ready, mem_req_write;
    logic [63:0] mem_req_addr;
    logic [WRITE_LANES*64-1:0] mem_req_wdata;
    logic mem_rsp_valid;
    localparam int READ_LANES = A_VECTOR_READ_ENABLE ? N : 1;
    logic [READ_LANES*32-1:0] mem_rsp_rdata;
    logic [31:0] mem_req_read_words, mem_req_read_stride_bytes, mem_req_write_words;
    logic signed [63:0] memory [MEM_WORDS];
    logic [READ_LATENCY-1:0] response_valid;
    logic [READ_LANES*32-1:0] response_data [READ_LATENCY];
    int cycles, read_requests, read_responses, peak_pending;
    int first_read_cycle, last_read_cycle, write_requests, first_write_cycle, last_write_cycle;
    wire read_accepted = mem_req_valid && mem_req_ready && !mem_req_write;
    assign mem_rsp_valid = response_valid[READ_LATENCY-1];
    assign mem_rsp_rdata = response_data[READ_LATENCY-1];

    function automatic logic signed [31:0] make_a(input int r, input int kk);
        return (r * 3 - kk - 4) * 65536 + 32768;
    endfunction
    function automatic logic signed [31:0] make_b(input int kk, input int c);
        return (kk * 2 + c - 3) * 65536 - 16384;
    endfunction

    always #5 clk = ~clk;
    assign mem_req_ready = !STALL_REQUESTS || (cycles % 4 != 1);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cycles <= 0;
            read_requests <= 0;
            first_read_cycle <= 0;
            write_requests <= 0;
            first_write_cycle <= 0;
            last_write_cycle <= 0;
            last_read_cycle <= 0;
            read_responses <= 0;
            peak_pending <= 0;
            response_valid <= '0;
            for (int stage = 0; stage < READ_LATENCY; stage++)
                response_data[stage] <= '0;
        end else begin
            cycles <= cycles + 1;
            if (mem_rsp_valid)
                read_responses <= read_responses + 1;
            if (read_requests - read_responses > peak_pending)
                peak_pending <= read_requests - read_responses;
            response_valid[0] <= read_accepted;
            for (int stage = 1; stage < READ_LATENCY; stage++) begin
                response_valid[stage] <= response_valid[stage-1];
                response_data[stage] <= response_data[stage-1];
            end
            if (mem_req_valid && mem_req_ready) begin
                if (mem_req_addr[2:0] != 0 || mem_req_addr / 8 >= 64'(MEM_WORDS))
                    $fatal(1, "invalid external address %0d", mem_req_addr);
                if (mem_req_write) begin
                    if (mem_req_write_words == 0 || mem_req_write_words > WRITE_LANES ||
                        mem_req_addr / 8 + 64'(mem_req_write_words) > 64'(MEM_WORDS))
                        $fatal(1, "invalid write count %0d", mem_req_write_words);
                    if (write_requests == 0)
                        first_write_cycle <= cycles;
                    last_write_cycle <= cycles;
                    write_requests <= write_requests + 1;
                    for (int lane = 0; lane < WRITE_LANES; lane++)
                        if (lane < mem_req_write_words)
                            memory[MEM_INDEX_BITS'(mem_req_addr / 8 + 64'(lane))]
                                <= $signed(mem_req_wdata[lane*64 +: 64]);
                end else begin
                    if (mem_req_read_words == 0 || mem_req_read_words > READ_LANES)
                        $fatal(1, "invalid read count %0d", mem_req_read_words);
                    if (read_requests == 0)
                        first_read_cycle <= cycles;
                    last_read_cycle <= cycles;
                    read_requests <= read_requests + 1;
                    for (int lane = 0; lane < READ_LANES; lane++) begin
                        if (lane < mem_req_read_words) begin
                            automatic longint addr = mem_req_addr +
                                64'(lane) * 64'(mem_req_read_stride_bytes);
                            if (addr[2:0] != 0 || addr / 8 >= 64'(MEM_WORDS))
                                $fatal(1, "invalid lane address %0d", addr);
                            response_data[0][32*lane +: 32] <= memory[addr[MEM_INDEX_BITS+2:3]][31:0];
                        end
                    end
                end
            end
        end
    end

    laymo_accelerator #(.N(N), .MAX_M(2*N+4), .MAX_P(2*N+3), .MAX_K(8),
                        .A_VECTOR_READ_ENABLE(A_VECTOR_READ_ENABLE),
                        .C_VECTOR_WRITE_ENABLE(C_VECTOR_WRITE_ENABLE)) dut (.*);

    task automatic issue(input logic [2:0] op, input bit expect_error);
        bit saw_done;
        @(negedge clk);
        if (!cmd_ready || cmd_busy)
            $fatal(1, "command port not ready");
        cmd_opcode = op;
        cmd_valid = 1'b1;
        @(posedge clk);
        #1;
        cmd_valid = 1'b0;
        saw_done = cmd_done;
        for (int t = 0; t < 20000 && !saw_done; t++) begin
            @(posedge clk);
            #1;
            saw_done = cmd_done;
        end
        if (!saw_done)
            $fatal(1, "command %0d timed out", op);
        if (cmd_error !== expect_error)
            $fatal(1, "command %0d error=%0d expected=%0d",
                   op, cmd_error, expect_error);
        if (cmd_busy || !cmd_ready)
            $fatal(1, "command %0d did not return to idle", op);
    endtask

    initial begin
        int load_start;
        clk = 1'b0;
        for (int i = 0; i < MEM_WORDS; i++)
            memory[i] = '0;
        for (int r = 0; r < ROWS; r++) begin
            for (int kk = 0; kk < INNER; kk++)
                memory[A_WORD + r * 8 + kk] = 64'(make_a(r, kk));
        end
        for (int kk = 0; kk < INNER; kk++) begin
            for (int c = 0; c < COLS; c++)
                memory[B_WORD + kk * B_STRIDE + c] = 64'(make_b(kk, c));
        end

        repeat (3) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        cmd_m = ROWS;
        cmd_k = INNER;
        cmd_a_row = N;
        cmd_a_k = 1;
        cmd_ext_addr = 64'(A_WORD * 8);
        cmd_ext_stride_bytes = 64;
        load_start = cycles;
        issue(LAYMO_LOAD_A, 1'b0);
        if (read_requests != INNER * ((ROWS + READ_LANES - 1) / READ_LANES))
            $fatal(1, "unexpected LOAD_A request count %0d", read_requests);
        if (read_requests != read_responses ||
            peak_pending > (A_VECTOR_READ_ENABLE ? 4 : 1) ||
            (A_VECTOR_READ_ENABLE && READ_LATENCY > 1 && peak_pending < 2))
            $fatal(1, "unexpected LOAD_A pipeline depth %0d", peak_pending);
        if (A_VECTOR_READ_ENABLE && !STALL_REQUESTS && READ_LATENCY <= 4 &&
            last_read_cycle - first_read_cycle + 1 != read_requests)
            $fatal(1, "LOAD_A inserted a request bubble");
        $display("LOAD_A: %0d elements, %0d requests, %0d cycles, peak in flight %0d",
                 ROWS * INNER, read_requests, cycles - load_start, peak_pending);

        cmd_k = INNER;
        cmd_p = COLS;
        cmd_b_k = 2;
        cmd_b_col = N;
        cmd_ext_addr = 64'(B_WORD * 8);
        cmd_ext_stride_bytes = 8 * B_STRIDE;
        issue(LAYMO_LOAD_B, 1'b0);

        cmd_m = ROWS;
        cmd_p = COLS;
        cmd_k = INNER;
        cmd_c_row = 1;
        cmd_c_col = N;
        issue(LAYMO_GEMM, 1'b0);

        cmd_ext_addr = 64'(C_WORD * 8);
        cmd_ext_stride_bytes = 8 * C_STRIDE;
        issue(LAYMO_STORE_C, 1'b0);
        if (write_requests != ROWS * ((COLS + WRITE_LANES - 1) / WRITE_LANES))
            $fatal(1, "unexpected STORE_C request count %0d", write_requests);
        if (!STALL_REQUESTS && last_write_cycle - first_write_cycle + 1 != write_requests)
            $fatal(1, "STORE_C inserted a request bubble");
        $display("STORE_C: %0d elements, %0d requests",
                 ROWS * COLS, write_requests);

        for (int r = 0; r < ROWS; r++) begin
            for (int c = 0; c < COLS; c++) begin
                longint signed expected_value;
                expected_value = 0;
                for (int kk = 0; kk < INNER; kk++)
                    expected_value += (longint'(make_a(r, kk)) *
                                       longint'(make_b(kk, c))) >>> 16;
                if (memory[C_WORD + r * C_STRIDE + c] !== expected_value)
                    $fatal(1, "C[%0d][%0d] expected %0d got %0d",
                           r, c, expected_value, memory[C_WORD + r * C_STRIDE + c]);
            end
        end

        cmd_a_row = 1;
        issue(LAYMO_GEMM, 1'b1);
        cmd_a_row = N;
        cmd_b_col = 1;
        issue(LAYMO_GEMM, 1'b1);
        cmd_b_col = N;
        cmd_c_col = 1;
        issue(LAYMO_GEMM, 1'b1);
        cmd_c_col = N;
        cmd_a_row = 2*N;
        issue(LAYMO_GEMM, 1'b1);
        $display("PASS command DMA and offset GEMM: %0d outputs, cycles=%0d",
                 ROWS * COLS, cycles);
        $finish;
    end
endmodule
