`timescale 1ns/1ps

// Sequences compute tiles while independently streaming the prior result tile
// from the array snapshot into C scratchpad.
module gemm_controller #(
    parameter int N = 128,
    parameter int MAX_M = 256,
    parameter int MAX_P = 256,
    parameter int unsigned MAX_K = 32'hFFFF_FFFF
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,
    input  logic [31:0] m,
    input  logic [31:0] p,
    input  logic [31:0] k,
    input  logic        read_stall,
    input  logic        vector_ready,
    input  logic        feed_done,
    input  logic        compute_done,
    input  logic        buffer_in_ready,
    input  logic        buffer_out_valid,
    output logic        busy,
    output logic        done,
    output logic        array_clear,
    output logic        array_snapshot,
    output logic        snapshot_drain,
    output logic        tile_start,
    output logic [31:0] tile_m0,
    output logic [31:0] tile_p0,
    output logic [31:0] tile_rows,
    output logic [31:0] tile_cols,
    output logic [31:0] k_len,
    output logic        read_req,
    output logic [31:0] read_k,
    output logic        buffer_in_valid,
    output logic [31:0] buffer_in_row,
    output logic [31:0] buffer_in_m0,
    output logic [31:0] buffer_in_p0,
    output logic [31:0] buffer_in_cols
);
    typedef enum logic [2:0] {
        IDLE, PREP_TILE, FETCH, WAIT_COMPUTE, WAIT_CAPTURE, WAIT_FINAL
    } state_t;
    state_t state;
    localparam int M_COUNTER_BITS = (MAX_M > 1) ? $clog2(MAX_M + 1) : 1;
    localparam int P_COUNTER_BITS = (MAX_P > 1) ? $clog2(MAX_P + 1) : 1;
    localparam int M_REMAIN_BITS = M_COUNTER_BITS + 1;
    localparam int P_REMAIN_BITS = P_COUNTER_BITS + 1;
    localparam int M_TILE_LIMIT = (MAX_M < N) ? MAX_M : N;
    localparam int P_TILE_LIMIT = (MAX_P < N) ? MAX_P : N;
    // The accelerator checks dimensions against these capacities before start.
    logic [M_COUNTER_BITS-1:0] m_reg, tile_m0_reg;
    logic [P_COUNTER_BITS-1:0] p_reg, tile_p0_reg;
    logic [31:0] k_reg;
    wire [M_REMAIN_BITS-1:0] m_remaining = M_REMAIN_BITS'(m_reg) -
                                               M_REMAIN_BITS'(tile_m0_reg);
    wire [P_REMAIN_BITS-1:0] p_remaining = P_REMAIN_BITS'(p_reg) -
                                               P_REMAIN_BITS'(tile_p0_reg);
    localparam int K_COUNTER_BITS = (MAX_K > 1) ? $clog2(64'(MAX_K) + 64'd1) : 1;
    localparam int SNAPSHOT_ROW_BITS = (N > 1) ? $clog2(N) : 1;
    localparam int SNAPSHOT_COUNT_BITS = (N > 1) ? $clog2(N + 1) : 1;
    logic [K_COUNTER_BITS-1:0] request_k;
    logic [SNAPSHOT_COUNT_BITS-1:0] snapshot_rows;
    logic [SNAPSHOT_ROW_BITS-1:0] snapshot_row;
    logic [SNAPSHOT_COUNT_BITS-1:0] snapshot_row_count_next;
    logic snapshot_valid;

    assign busy = (state != IDLE);
    assign array_clear = (state == PREP_TILE);
    assign tile_start = (state == PREP_TILE);
    assign k_len = k_reg;
    assign tile_m0 = 32'(tile_m0_reg);
    assign tile_p0 = 32'(tile_p0_reg);
    assign tile_rows = 32'((m_remaining < M_REMAIN_BITS'(M_TILE_LIMIT)) ?
                           m_remaining : M_REMAIN_BITS'(M_TILE_LIMIT));
    assign tile_cols = 32'((p_remaining < P_REMAIN_BITS'(P_TILE_LIMIT)) ?
                           p_remaining : P_REMAIN_BITS'(P_TILE_LIMIT));
    assign read_req = (state == FETCH) && (read_k < k_reg) &&
                      !read_stall && vector_ready;
    assign read_k = 32'(request_k);
    assign array_snapshot = (state == WAIT_CAPTURE) && !snapshot_valid;
    assign snapshot_drain = snapshot_valid && buffer_in_ready;
    assign buffer_in_valid = snapshot_valid;
    assign buffer_in_row = 32'(snapshot_row);
    assign snapshot_row_count_next = SNAPSHOT_COUNT_BITS'(snapshot_row) +
                                     SNAPSHOT_COUNT_BITS'(1);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
            m_reg <= '0;
            p_reg <= '0;
            k_reg <= '0;
            tile_m0_reg <= '0;
            tile_p0_reg <= '0;
            request_k <= '0;
            snapshot_valid <= 1'b0;
            snapshot_rows <= '0;
            snapshot_row <= '0;
            buffer_in_m0 <= '0;
            buffer_in_p0 <= '0;
            buffer_in_cols <= '0;
            done <= 1'b0;
        end else begin
            done <= 1'b0;
            if (snapshot_drain) begin
                if (snapshot_row_count_next == snapshot_rows)
                    snapshot_valid <= 1'b0;
                else
                    snapshot_row <= snapshot_row + 1;
            end
            if (array_snapshot) begin
                snapshot_valid <= 1'b1;
                snapshot_rows <= SNAPSHOT_COUNT_BITS'(tile_rows);
                snapshot_row <= '0;
                buffer_in_m0 <= 32'(tile_m0_reg);
                buffer_in_p0 <= 32'(tile_p0_reg);
                buffer_in_cols <= tile_cols;
            end
            case (state)
                IDLE: if (start) begin
                    m_reg <= M_COUNTER_BITS'(m);
                    p_reg <= P_COUNTER_BITS'(p);
                    k_reg <= k;
                    tile_m0_reg <= '0;
                    tile_p0_reg <= '0;
                    if ((m == 0) || (p == 0))
                        done <= 1'b1;
                    else
                        state <= PREP_TILE;
                end
                PREP_TILE: begin
                    request_k <= '0;
                    state <= (k_reg == 0) ? WAIT_CAPTURE : FETCH;
                end
                FETCH: begin
                    if (read_req)
                        request_k <= request_k + 1;
                    if (feed_done)
                        state <= WAIT_COMPUTE;
                end
                WAIT_COMPUTE: if (compute_done)
                    state <= WAIT_CAPTURE;
                WAIT_CAPTURE: if (array_snapshot) begin
                    if (p_remaining > P_REMAIN_BITS'(P_TILE_LIMIT)) begin
                        tile_p0_reg <= tile_p0_reg + P_COUNTER_BITS'(N);
                        state <= PREP_TILE;
                    end else if (m_remaining > M_REMAIN_BITS'(M_TILE_LIMIT)) begin
                        tile_m0_reg <= tile_m0_reg + M_COUNTER_BITS'(N);
                        tile_p0_reg <= '0;
                        state <= PREP_TILE;
                    end else begin
                        state <= WAIT_FINAL;
                    end
                end
                WAIT_FINAL: if (!snapshot_valid && !buffer_out_valid) begin
                    done <= 1'b1;
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
