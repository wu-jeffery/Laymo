`timescale 1ns/1ps

// One physical bank of the A, B, and C scratchpad memories.
module gemm_scratchpad_bank #(
    parameter int A_DEPTH = 1,
    parameter int B_DEPTH = 1,
    parameter int C_DEPTH = 1,
    parameter bit B_ENABLE = 1,
    parameter int A_BITS = (A_DEPTH > 1) ? $clog2(A_DEPTH) : 1,
    parameter int B_BITS = (B_DEPTH > 1) ? $clog2(B_DEPTH) : 1,
    parameter int C_BITS = (C_DEPTH > 1) ? $clog2(C_DEPTH) : 1
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               read_req,
    input  logic               a_read_enable,
    input  logic [A_BITS-1:0]  a_read_address,
    output logic signed [31:0] a_read_data,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic               b_read_enable,
    input  logic [B_BITS-1:0]  b_read_address,
    output logic signed [31:0] b_read_data,
    input  logic               host_a_we,
    input  logic [A_BITS-1:0]  host_a_address,
    input  logic signed [31:0] host_a_data,
    input  logic               host_a_vec_we,
    input  logic [A_BITS-1:0]  host_a_vec_address,
    input  logic signed [31:0] host_a_vec_data,
    input  logic               host_b_we,
    input  logic [B_BITS-1:0]  host_b_address,
    input  logic signed [31:0] host_b_data,
    input  logic               host_b_vec_we,
    input  logic [B_BITS-1:0]  host_b_vec_address,
    input  logic signed [31:0] host_b_vec_data,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic               c_we,
    input  logic [C_BITS-1:0]  c_address,
    input  logic signed [63:0] c_data,
    input  logic [C_BITS-1:0]  host_c_address,
    output logic signed [63:0] host_c_data
);
    logic signed [31:0] a_bank [A_DEPTH];
    logic signed [63:0] c_bank [C_DEPTH];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            a_read_data <= '0;
        end else if (read_req) begin
            a_read_data <= a_read_enable ? a_bank[a_read_address] : '0;
        end
        if (host_a_we)
            a_bank[host_a_address] <= host_a_data;
        if (host_a_vec_we)
            a_bank[host_a_vec_address] <= host_a_vec_data;
        if (c_we)
            c_bank[c_address] <= c_data;
    end

    if (B_ENABLE) begin : b_storage
        logic signed [31:0] b_bank [B_DEPTH];
        always_ff @(posedge clk) begin
            if (!rst_n)
                b_read_data <= '0;
            else if (read_req)
                b_read_data <= b_read_enable ? b_bank[b_read_address] : '0;
            if (host_b_we)
                b_bank[host_b_address] <= host_b_data;
            if (host_b_vec_we)
                b_bank[host_b_vec_address] <= host_b_vec_data;
        end
    end else begin : no_b_storage
        assign b_read_data = '0;
    end

    assign host_c_data = c_bank[host_c_address];
endmodule
