`timescale 1ns/1ps

// Software-facing command port and external-memory mover.
// GEMM_ROM streams B from fixed banked ROM while this port loads A and stores C.
// External addresses are bytes. LOAD reads the low 32 bits of each 8-byte
// slot, optionally gathering A rows into one response. STORE writes 64-bit C.
module laymo_accelerator #(
    parameter int N = 128,
    parameter int MAX_M = 256,
    parameter int MAX_P = 256,
    parameter int MAX_K = 256,
    parameter bit WEIGHT_ROM_ENABLE = 0,
    parameter bit WEIGHT_ROM_ONLY = 0,
    parameter bit WEIGHT_ROM_GENERATED = 0,
    parameter int WEIGHT_ROM_DEPTH = 1,
    parameter string WEIGHT_ROM_PREFIX = "build/weight-banks/bank",
    parameter bit A_VECTOR_READ_ENABLE = 0,
    parameter int A_MAX_OUTSTANDING = 4,
    parameter bit C_VECTOR_WRITE_ENABLE = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cmd_valid,
    output logic        cmd_ready,
    input  logic [2:0]  cmd_opcode,
    input  logic [31:0] cmd_m,
    input  logic [31:0] cmd_p,
    input  logic [31:0] cmd_k,
    input  logic [31:0] cmd_rom_base_row,
    input  logic [31:0] cmd_rom_groups_per_k,
    input  logic [63:0] cmd_ext_addr,
    input  logic [31:0] cmd_ext_stride_bytes,
    input  logic [31:0] cmd_a_row,
    input  logic [31:0] cmd_a_k,
    input  logic [31:0] cmd_b_k,
    input  logic [31:0] cmd_b_col,
    input  logic [31:0] cmd_c_row,
    input  logic [31:0] cmd_c_col,
    output logic        cmd_busy,
    output logic        cmd_done,
    output logic        cmd_error,
    output logic        mem_req_valid,
    input  logic        mem_req_ready,
    output logic        mem_req_write,
    output logic [63:0] mem_req_addr,
    output logic [(C_VECTOR_WRITE_ENABLE ? N : 1)*64-1:0] mem_req_wdata,
    input  logic        mem_rsp_valid,
    input  logic [(A_VECTOR_READ_ENABLE ? N : 1)*32-1:0] mem_rsp_rdata,
    output logic [31:0] mem_req_read_words,
    output logic [31:0] mem_req_read_stride_bytes,
    output logic [31:0] mem_req_write_words
);
    import laymo_command_pkg::*;

    typedef enum logic [2:0] {
        IDLE, READ_REQ, READ_WAIT, WRITE_SP, EXEC_START, EXEC_WAIT, WRITE_MEM, STREAM_A
    } state_t;
    state_t state;
    logic [2:0] op_reg;
    logic [31:0] m_reg, p_reg, k_reg;
    logic [31:0] rom_base_row_reg, rom_groups_per_k_reg;
    logic [31:0] a_row_reg, a_k_reg, b_k_reg, b_col_reg;
    logic [31:0] c_row_reg, c_col_reg;
    logic [63:0] ext_row_addr, ext_addr_reg;
    logic [31:0] ext_stride_reg;
    localparam int ROW_IDX_BITS = ($clog2(MAX_M + 1) > $clog2(MAX_K + 1)) ?
                                  $clog2(MAX_M + 1) : $clog2(MAX_K + 1);
    localparam int COL_IDX_BITS = ($clog2(MAX_P + 1) > $clog2(MAX_K + 1)) ?
                                  $clog2(MAX_P + 1) : $clog2(MAX_K + 1);
    logic [ROW_IDX_BITS-1:0] row_idx, transfer_rows;
    logic [COL_IDX_BITS-1:0] col_idx, transfer_cols;
    localparam int READ_LANES = A_VECTOR_READ_ENABLE ? N : 1;
    localparam int PENDING_BITS = $clog2(A_MAX_OUTSTANDING + 1);
    logic [31:0] read_data_reg;
    logic [ROW_IDX_BITS-1:0] rsp_row;
    logic [COL_IDX_BITS-1:0] rsp_col;
    logic [PENDING_BITS-1:0] pending_reads;
    logic all_reads_issued;

    function automatic logic [31:0] a_group_words(input logic [ROW_IDX_BITS-1:0] row);
        logic [31:0] left;
        left = m_reg - 32'(row);
        if ((a_row_reg + 32'(row)) % N != 0)
            return 32'd1;
        return (left < 32'(N)) ? left : 32'(N);
    endfunction

    wire stream_a = state == STREAM_A;
    wire [31:0] issue_words = a_group_words(row_idx);
    wire [31:0] rsp_words = a_group_words(rsp_row);
    wire [ROW_IDX_BITS-1:0] next_issue_row = row_idx + ROW_IDX_BITS'(issue_words);
    wire [ROW_IDX_BITS-1:0] next_rsp_row = rsp_row + ROW_IDX_BITS'(rsp_words);
    // A returning response frees its credit on the same edge as a new issue.
    wire returning_credit = (pending_reads != 0) && mem_rsp_valid;
    wire stream_request = stream_a && !all_reads_issued &&
                          (pending_reads < PENDING_BITS'(A_MAX_OUTSTANDING) ||
                           returning_credit);
    wire issue_fire = stream_request && mem_req_ready;
    wire rsp_fire = stream_a && mem_rsp_valid && (pending_reads != 0 || issue_fire);
    wire vector_write = rsp_fire && rsp_words > 1;
    logic engine_start, engine_busy, engine_done;
    logic signed [(C_VECTOR_WRITE_ENABLE ? N : 1)*64-1:0] c_data;
    wire [31:0] c_read_col = c_col_reg + 32'(col_idx);
    wire [31:0] store_cols_left = p_reg - 32'(col_idx);
    wire [31:0] store_words = (C_VECTOR_WRITE_ENABLE && c_read_col % N == 0)
        ? ((store_cols_left < 32'(N)) ? store_cols_left : 32'(N)) : 32'd1;
    wire [COL_IDX_BITS-1:0] next_store_col = col_idx + COL_IDX_BITS'(store_words);
    wire signed [31:0] a_vec [N];
    wire signed [31:0] unused_b_vec [N];

    for (genvar lane = 0; lane < N; lane++) begin : vector_lanes
        if (lane < READ_LANES) begin : read_lane
            assign a_vec[lane] = mem_rsp_rdata[lane*32 +: 32];
        end else begin : unused_lane
            assign a_vec[lane] = '0;
        end
        assign unused_b_vec[lane] = '0;
    end

    assign cmd_ready = (state == IDLE);
    assign cmd_busy = (state != IDLE) || engine_busy;
    assign engine_start = (state == EXEC_START);
    assign transfer_rows = ROW_IDX_BITS'((op_reg == LAYMO_LOAD_B) ? k_reg : m_reg);
    assign transfer_cols = COL_IDX_BITS'((op_reg == LAYMO_LOAD_A) ? k_reg : p_reg);

    assign mem_req_valid = stream_request || (state == READ_REQ) || (state == WRITE_MEM);
    assign mem_req_write = (state == WRITE_MEM);
    assign mem_req_addr = ext_addr_reg;
    assign mem_req_wdata = c_data;
    assign mem_req_read_words = stream_request ? issue_words : 32'(state == READ_REQ);
    assign mem_req_write_words = mem_req_write ? store_words : 32'd0;
    assign mem_req_read_stride_bytes = (stream_request && issue_words > 1)
                                       ? ext_stride_reg : 32'd0;
    wire [63:0] ext_next_row_addr = ext_row_addr + 64'(ext_stride_reg);
    wire [63:0] ext_next_group_addr = (issue_words > 1)
        ? ext_row_addr + 64'(N) * 64'(ext_stride_reg) : ext_next_row_addr;
    wire [31:0] a_write_row = a_row_reg + 32'(stream_a ? rsp_row : row_idx);
    wire [31:0] a_write_k = a_k_reg + 32'(stream_a ? rsp_col : col_idx);

    gemm_engine #(.N(N), .MAX_M(MAX_M), .MAX_P(MAX_P), .MAX_K(MAX_K),
                  .WEIGHT_ROM_ENABLE(WEIGHT_ROM_ENABLE),
                  .WEIGHT_ROM_ONLY(WEIGHT_ROM_ONLY),
                  .WEIGHT_ROM_GENERATED(WEIGHT_ROM_GENERATED),
                  .WEIGHT_ROM_DEPTH(WEIGHT_ROM_DEPTH),
                  .WEIGHT_ROM_PREFIX(WEIGHT_ROM_PREFIX),
                  .C_VECTOR_WRITE_ENABLE(C_VECTOR_WRITE_ENABLE)) engine (
        .clk, .rst_n, .start(engine_start),
        .m(m_reg), .p(p_reg), .k(k_reg),
        .use_weight_rom(op_reg == LAYMO_GEMM_ROM),
        .rom_base_row(rom_base_row_reg),
        .rom_groups_per_k(rom_groups_per_k_reg),
        .a_row_base(a_row_reg), .a_k_base(a_k_reg),
        .b_k_base(b_k_reg), .b_col_base(b_col_reg),
        .c_row_base(c_row_reg), .c_col_base(c_col_reg),
        .busy(engine_busy), .done(engine_done),
        .read_stall(1'b0), .write_stall(1'b0),
        .host_a_we(((state == WRITE_SP) && (op_reg == LAYMO_LOAD_A)) ||
                   (rsp_fire && rsp_words == 1)),
        .host_a_row(a_write_row),
        .host_a_k(a_write_k),
        .host_a_data(stream_a ? mem_rsp_rdata[31:0] : read_data_reg),
        .host_a_vec_we(vector_write), .host_a_vec_m0(a_write_row),
        .host_a_vec_k(a_write_k),
        .host_a_vec_rows(rsp_words), .host_a_vec_data(a_vec),
        .host_b_we((state == WRITE_SP) && (op_reg == LAYMO_LOAD_B)),
        .host_b_k(b_k_reg + 32'(row_idx)),
        .host_b_col(b_col_reg + 32'(col_idx)),
        .host_b_data(read_data_reg[31:0]),
        .host_b_vec_we(1'b0), .host_b_vec_p0('0), .host_b_vec_k('0),
        .host_b_vec_cols('0), .host_b_vec_data(unused_b_vec),
        .host_c_row(c_row_reg + 32'(row_idx)),
        .host_c_col(c_read_col),
        .host_c_data(c_data)
    );

    // A zero stride means tightly packed rows in external memory.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
            op_reg <= '0;
            m_reg <= '0;
            p_reg <= '0;
            k_reg <= '0;
            rom_base_row_reg <= '0;
            rom_groups_per_k_reg <= '0;
            a_row_reg <= '0;
            a_k_reg <= '0;
            b_k_reg <= '0;
            b_col_reg <= '0;
            c_row_reg <= '0;
            c_col_reg <= '0;
            ext_row_addr <= '0;
            ext_addr_reg <= '0;
            ext_stride_reg <= '0;
            row_idx <= '0;
            col_idx <= '0;
            read_data_reg <= '0;
            rsp_row <= '0;
            rsp_col <= '0;
            pending_reads <= '0;
            all_reads_issued <= 1'b0;
            cmd_done <= 1'b0;
            cmd_error <= 1'b0;
        end else begin
            cmd_done <= 1'b0;
            cmd_error <= 1'b0;
            case (state)
                IDLE: if (cmd_valid) begin
                    if ((cmd_opcode != LAYMO_LOAD_A) &&
                        (cmd_opcode != LAYMO_LOAD_B) &&
                        (cmd_opcode != LAYMO_GEMM) &&
                        (cmd_opcode != LAYMO_GEMM_ROM) &&
                        (cmd_opcode != LAYMO_STORE_C)) begin
                        cmd_done <= 1'b1;
                        cmd_error <= 1'b1;
                    end else if (WEIGHT_ROM_ONLY &&
                                 (cmd_opcode == LAYMO_LOAD_B ||
                                  cmd_opcode == LAYMO_GEMM)) begin
                        cmd_done <= 1'b1;
                        cmd_error <= 1'b1;
                    end else if (((cmd_opcode != LAYMO_GEMM) &&
                                  (cmd_opcode != LAYMO_GEMM_ROM) &&
                                  ((cmd_ext_addr[2:0] != 0) ||
                                   (cmd_ext_stride_bytes[2:0] != 0))) ||
                                 ((cmd_opcode == LAYMO_GEMM ||
                                   cmd_opcode == LAYMO_GEMM_ROM) &&
                                  ((cmd_a_row % N != 0) || (cmd_b_col % N != 0) ||
                                   (cmd_c_col % N != 0))) ||
                                 ((cmd_opcode == LAYMO_GEMM_ROM) &&
                                  (!WEIGHT_ROM_ENABLE || cmd_k == 0 || cmd_p == 0 ||
                                   cmd_rom_groups_per_k == 0 ||
                                   ({32'b0, cmd_b_col} + {32'b0, cmd_p} >
                                    64'(cmd_rom_groups_per_k) * 64'(N)) ||
                                   (64'(cmd_rom_base_row) +
                                    ((64'(cmd_b_k) + 64'(cmd_k) - 64'd1) *
                                     64'(cmd_rom_groups_per_k)) +
                                    ((64'(cmd_b_col) + 64'(cmd_p) - 64'd1) /
                                     64'(N)) >= 64'(WEIGHT_ROM_DEPTH)))) ||
                                 ((cmd_opcode == LAYMO_LOAD_A ||
                                   cmd_opcode == LAYMO_GEMM ||
                                   cmd_opcode == LAYMO_GEMM_ROM) &&
                                  (({1'b0, cmd_a_row} + {1'b0, cmd_m} > 33'(MAX_M)) ||
                                   ({1'b0, cmd_a_k} + {1'b0, cmd_k} > 33'(MAX_K)))) ||
                                 ((cmd_opcode == LAYMO_LOAD_B ||
                                   cmd_opcode == LAYMO_GEMM) &&
                                  (({1'b0, cmd_b_k} + {1'b0, cmd_k} > 33'(MAX_K)) ||
                                   ({1'b0, cmd_b_col} + {1'b0, cmd_p} > 33'(MAX_P)))) ||
                                 ((cmd_opcode == LAYMO_STORE_C ||
                                   cmd_opcode == LAYMO_GEMM ||
                                   cmd_opcode == LAYMO_GEMM_ROM) &&
                                  (({1'b0, cmd_c_row} + {1'b0, cmd_m} > 33'(MAX_M)) ||
                                   ({1'b0, cmd_c_col} + {1'b0, cmd_p} > 33'(MAX_P))))) begin
                        cmd_done <= 1'b1;
                        cmd_error <= 1'b1;
                    end else begin
                        op_reg <= cmd_opcode;
                        m_reg <= cmd_m;
                        p_reg <= cmd_p;
                        k_reg <= cmd_k;
                        rom_base_row_reg <= cmd_rom_base_row;
                        rom_groups_per_k_reg <= cmd_rom_groups_per_k;
                        a_row_reg <= cmd_a_row;
                        a_k_reg <= cmd_a_k;
                        b_k_reg <= cmd_b_k;
                        b_col_reg <= cmd_b_col;
                        c_row_reg <= cmd_c_row;
                        c_col_reg <= cmd_c_col;
                        ext_row_addr <= cmd_ext_addr;
                        ext_addr_reg <= cmd_ext_addr;
                        ext_stride_reg <= (cmd_ext_stride_bytes != 0) ?
                            cmd_ext_stride_bytes :
                            ((cmd_opcode == LAYMO_LOAD_A) ?
                                32'(64'(cmd_k) * 64'd8) : 32'(64'(cmd_p) * 64'd8));
                        row_idx <= '0;
                        col_idx <= '0;
                        rsp_row <= '0;
                        rsp_col <= '0;
                        all_reads_issued <= 1'b0;
                        if (cmd_opcode == LAYMO_GEMM ||
                            cmd_opcode == LAYMO_GEMM_ROM)
                            state <= EXEC_START;
                        else if ((cmd_opcode == LAYMO_LOAD_B ? cmd_k : cmd_m) == 0 ||
                                 (cmd_opcode == LAYMO_LOAD_A ? cmd_k : cmd_p) == 0)
                            cmd_done <= 1'b1;
                        else if (cmd_opcode == LAYMO_STORE_C)
                            state <= WRITE_MEM;
                        else if (A_VECTOR_READ_ENABLE && cmd_opcode == LAYMO_LOAD_A)
                            state <= STREAM_A;
                        else
                            state <= READ_REQ;
                    end
                end
                READ_REQ, READ_WAIT: if (state == READ_WAIT || mem_req_ready) begin
                    if (mem_rsp_valid) begin
                        read_data_reg <= mem_rsp_rdata[31:0];
                        state <= WRITE_SP;
                    end else
                        state <= READ_WAIT;
                end
                WRITE_SP: begin
                    if (col_idx + COL_IDX_BITS'(1) < transfer_cols) begin
                        col_idx <= col_idx + COL_IDX_BITS'(1);
                        ext_addr_reg <= ext_addr_reg + 64'd8;
                    end else begin
                        col_idx <= '0;
                        row_idx <= row_idx + ROW_IDX_BITS'(1);
                        ext_row_addr <= ext_next_row_addr;
                        ext_addr_reg <= ext_next_row_addr;
                    end
                    if ((row_idx + ROW_IDX_BITS'(1) == transfer_rows) &&
                        (col_idx + COL_IDX_BITS'(1) == transfer_cols)) begin
                        cmd_done <= 1'b1;
                        state <= IDLE;
                    end else
                        state <= READ_REQ;
                end
                STREAM_A: begin
                    // Requests and responses walk the same groups independently.
                    case ({issue_fire, rsp_fire})
                        2'b10: pending_reads <= pending_reads + PENDING_BITS'(1);
                        2'b01: pending_reads <= pending_reads - PENDING_BITS'(1);
                        default: ;
                    endcase
                    if (issue_fire) begin
                        if (col_idx + COL_IDX_BITS'(1) < transfer_cols) begin
                            col_idx <= col_idx + COL_IDX_BITS'(1);
                            ext_addr_reg <= ext_addr_reg + 64'd8;
                        end else if (next_issue_row == transfer_rows) begin
                            all_reads_issued <= 1'b1;
                        end else begin
                            col_idx <= '0;
                            row_idx <= next_issue_row;
                            ext_row_addr <= ext_next_group_addr;
                            ext_addr_reg <= ext_next_group_addr;
                        end
                    end
                    if (rsp_fire) begin
                        if (rsp_col + COL_IDX_BITS'(1) < transfer_cols) begin
                            rsp_col <= rsp_col + COL_IDX_BITS'(1);
                        end else if (next_rsp_row == transfer_rows) begin
                            cmd_done <= 1'b1;
                            state <= IDLE;
                        end else begin
                            rsp_col <= '0;
                            rsp_row <= next_rsp_row;
                        end
                    end
                end
                EXEC_START: state <= EXEC_WAIT;
                EXEC_WAIT: if (engine_done) begin
                    cmd_done <= 1'b1;
                    state <= IDLE;
                end
                WRITE_MEM: if (mem_req_ready) begin
                    if (next_store_col < transfer_cols) begin
                        col_idx <= next_store_col;
                        ext_addr_reg <= ext_addr_reg + (64'(store_words) << 3);
                    end else begin
                        col_idx <= '0;
                        row_idx <= row_idx + ROW_IDX_BITS'(1);
                        ext_row_addr <= ext_next_row_addr;
                        ext_addr_reg <= ext_next_row_addr;
                    end
                    if ((row_idx + ROW_IDX_BITS'(1) == transfer_rows) &&
                        (next_store_col == transfer_cols)) begin
                        cmd_done <= 1'b1;
                        state <= IDLE;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
