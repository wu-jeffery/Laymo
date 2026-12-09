`timescale 1ns/1ps

// Three logical N-bank memories. Each A row and B/C column has its own bank,
// so a vector read (or C row write) uses one port in each bank per cycle.
// Coordinate inputs are bounded by the configured capacity before the scratchpad
// is addressed; their upper bus bits are intentionally omitted from local indices.
/* verilator lint_off UNUSEDSIGNAL */
module gemm_scratchpad #(
    parameter int N = 128,
    parameter int MAX_M = 256,
    parameter int MAX_P = 256,
    parameter int MAX_K = 256,
    parameter bit B_ENABLE = 1,
    parameter bit C_VECTOR_WRITE_ENABLE = 0
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               host_a_we,
    input  logic [31:0]        host_a_row,
    input  logic [31:0]        host_a_k,
    input  logic signed [31:0] host_a_data,
    input  logic               host_a_vec_we,
    input  logic [31:0]        host_a_vec_m0,
    input  logic [31:0]        host_a_vec_k,
    input  logic [31:0]        host_a_vec_rows,
    input  logic signed [31:0] host_a_vec_data [N],
    input  logic               host_b_we,
    input  logic [31:0]        host_b_k,
    input  logic [31:0]        host_b_col,
    input  logic signed [31:0] host_b_data,
    input  logic               host_b_vec_we,
    input  logic [31:0]        host_b_vec_p0,
    input  logic [31:0]        host_b_vec_k,
    input  logic [31:0]        host_b_vec_cols,
    input  logic signed [31:0] host_b_vec_data [N],
    input  logic [31:0]        host_c_row,
    input  logic [31:0]        host_c_col,
    output logic signed [(C_VECTOR_WRITE_ENABLE ? N : 1)*64-1:0] host_c_data,
    input  logic               read_req,
    input  logic               read_b_from_scratchpad,
    input  logic [31:0]        read_m0,
    input  logic [31:0]        read_p0,
    input  logic [31:0]        read_k,
    input  logic [31:0]        read_rows,
    input  logic [31:0]        read_cols,
    input  logic [31:0]        read_a_row_base,
    input  logic [31:0]        read_a_k_base,
    input  logic [31:0]        read_b_k_base,
    input  logic [31:0]        read_b_col_base,
    output logic               read_rsp_valid,
    output logic signed [31:0] a_vector [N],
    output logic signed [31:0] b_vector [N],
    input  logic               write_valid,
    output logic               write_ready,
    input  logic               write_stall,
    input  logic [31:0]        write_m0,
    input  logic [31:0]        write_p0,
    input  logic [31:0]        write_row,
    input  logic [31:0]        write_cols,
    input  logic [31:0]        write_c_row_base,
    input  logic [31:0]        write_c_col_base,
    input  logic signed [63:0] write_data [N]
);
/* verilator lint_on UNUSEDSIGNAL */
    localparam int M_BLOCKS = (MAX_M + N - 1) / N;
    localparam int P_BLOCKS = (MAX_P + N - 1) / N;
    localparam int A_DEPTH = M_BLOCKS * MAX_K;
    localparam int B_DEPTH = MAX_K * P_BLOCKS;
    localparam int C_DEPTH = MAX_M * P_BLOCKS;
    localparam int M_IDX_BITS = (MAX_M > 1) ? $clog2(MAX_M) : 1;
    localparam int P_IDX_BITS = (MAX_P > 1) ? $clog2(MAX_P) : 1;
    localparam int K_IDX_BITS = (MAX_K > 1) ? $clog2(MAX_K) : 1;

    assign write_ready = !write_stall;
    wire [P_IDX_BITS-1:0] host_c_col_idx = P_IDX_BITS'(host_c_col);

    // GEMM origins are aligned to N. Each lane uses its own bank;
    // only the word address and the partial-tile mask change.
    localparam int A_BITS = (A_DEPTH > 1) ? $clog2(A_DEPTH) : 1;
    localparam int B_BITS = (B_DEPTH > 1) ? $clog2(B_DEPTH) : 1;
    localparam int C_BITS = (C_DEPTH > 1) ? $clog2(C_DEPTH) : 1;
    wire [M_IDX_BITS-1:0] host_a_row_idx = M_IDX_BITS'(host_a_row);
    wire [K_IDX_BITS-1:0] host_a_k_idx = K_IDX_BITS'(host_a_k);
    wire [K_IDX_BITS-1:0] host_b_k_idx = K_IDX_BITS'(host_b_k);
    wire [M_IDX_BITS-1:0] host_c_row_idx = M_IDX_BITS'(host_c_row);
    wire [P_IDX_BITS-1:0] host_b_col_idx = P_IDX_BITS'(host_b_col);
    wire [M_IDX_BITS-1:0] host_a_vec_m0_idx = M_IDX_BITS'(host_a_vec_m0);
    wire [K_IDX_BITS-1:0] host_a_vec_k_idx = K_IDX_BITS'(host_a_vec_k);
    wire [K_IDX_BITS-1:0] host_b_vec_k_idx = K_IDX_BITS'(host_b_vec_k);
    wire [P_IDX_BITS-1:0] host_b_vec_p0_idx = P_IDX_BITS'(host_b_vec_p0);
    wire [C_BITS-1:0] host_c_address_value = C_BITS'(
        (C_BITS'(host_c_row_idx) * C_BITS'(P_BLOCKS)) +
        C_BITS'(32'(host_c_col_idx) / N));
    wire [A_BITS-1:0] host_a_address = A_BITS'(
        ((32'(host_a_row_idx) / N) * MAX_K) + host_a_k_idx);
    wire [B_BITS-1:0] host_b_address = B_BITS'(
        (host_b_k_idx * P_BLOCKS) + (32'(host_b_col_idx) / N));
    wire [A_BITS-1:0] host_a_vec_address = A_BITS'(
        ((32'(host_a_vec_m0_idx) / N) * MAX_K) + host_a_vec_k_idx);
    wire [B_BITS-1:0] host_b_vec_address = B_BITS'(
        (host_b_vec_k_idx * P_BLOCKS) + (32'(host_b_vec_p0_idx) / N));
    wire [M_IDX_BITS-1:0] read_a_row = M_IDX_BITS'(read_a_row_base) +
                                         M_IDX_BITS'(read_m0);
    wire [K_IDX_BITS-1:0] read_a_k = K_IDX_BITS'(read_a_k_base) +
                                       K_IDX_BITS'(read_k);
    wire [A_BITS-1:0] a_address = A_BITS'((32'(read_a_row) / N) * MAX_K + read_a_k);
    wire [K_IDX_BITS-1:0] read_b_k = K_IDX_BITS'(read_b_k_base) +
                                       K_IDX_BITS'(read_k);
    wire [P_IDX_BITS-1:0] read_b_col = P_IDX_BITS'(read_b_col_base) +
                                         P_IDX_BITS'(read_p0);
    wire [B_BITS-1:0] b_address = B_BITS'(read_b_k * P_BLOCKS + 32'(read_b_col) / N);
    wire [M_IDX_BITS-1:0] write_c_row = M_IDX_BITS'(write_c_row_base) +
                                          M_IDX_BITS'(write_m0) +
                                          M_IDX_BITS'(write_row);
    wire [P_IDX_BITS-1:0] write_c_col = P_IDX_BITS'(write_c_col_base) +
                                          P_IDX_BITS'(write_p0);
    wire [C_BITS-1:0] c_address = C_BITS'(write_c_row * P_BLOCKS + 32'(write_c_col) / N);

    wire signed [63:0] host_c_bank_data [N];
    // Lane zero also supports scalar reads at any column. Aligned vector
    // reads share the address across banks, with lane i supplied by bank i.
    assign host_c_data[63:0] = host_c_bank_data[32'(host_c_col_idx) % N];
    if (C_VECTOR_WRITE_ENABLE) begin : c_vector_read
        for (genvar lane = 1; lane < N; lane++) begin : lanes
            assign host_c_data[lane*64 +: 64] = host_c_bank_data[lane];
        end
    end

    always_ff @(posedge clk)
        read_rsp_valid <= rst_n && read_req;

    for (genvar bank = 0; bank < N; bank++) begin : bank_ports
        gemm_scratchpad_bank #(
            .A_DEPTH(A_DEPTH), .B_DEPTH(B_DEPTH), .C_DEPTH(C_DEPTH),
            .B_ENABLE(B_ENABLE),
            .A_BITS(A_BITS), .B_BITS(B_BITS), .C_BITS(C_BITS)
        ) bank_storage (
            .clk, .rst_n,
            .a_read_enable(bank < read_rows), .a_read_address(a_address),
            .a_read_data(a_vector[bank]),
            .b_read_enable(read_b_from_scratchpad && (bank < read_cols)),
            .b_read_address(b_address),
            .b_read_data(b_vector[bank]), .read_req,
            .host_a_we(host_a_we && (bank == (32'(host_a_row_idx) % N))),
            .host_a_address, .host_a_data,
            .host_a_vec_we(host_a_vec_we && (bank < host_a_vec_rows)),
            .host_a_vec_address, .host_a_vec_data(host_a_vec_data[bank]),
            .host_b_we(host_b_we && (bank == (32'(host_b_col_idx) % N))),
            .host_b_address, .host_b_data,
            .host_b_vec_we(host_b_vec_we && (bank < host_b_vec_cols)),
            .host_b_vec_address, .host_b_vec_data(host_b_vec_data[bank]),
            .c_we(write_valid && write_ready && (bank < write_cols)),
            .c_address, .c_data(write_data[bank]),
            .host_c_address(host_c_address_value),
            .host_c_data(host_c_bank_data[bank])
        );
    end
endmodule
