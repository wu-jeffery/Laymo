`timescale 1ns/1ps

// Signed Q16.16 multiply-accumulate. The 64-bit intermediate product is
// shifted back to Q16.16 before accumulation (negative fractions round down).
// The 64-bit accumulator wraps on overflow.
module mac #(parameter bit PIPELINED = 0) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               enable,
    input  logic               clear,
    input  logic               drain,
    input  logic signed [63:0] drain_in,
    input  logic signed [31:0] a,
    input  logic signed [31:0] b,
    output logic signed [63:0] acc
);
    logic accumulate;
    logic signed [63:0] product;
    logic [63:0] acc_sum;
    logic [8:0] unused_final_carry_select;

    if (PIPELINED) begin : piped
        // High halves are signed, low halves are unsigned (zero extended).
        logic signed [31:0] ll, lh, hl, hh;
        logic [63:0] x, y, z, w, sum1, carry1, sum2, carry2;
        logic signed [63:0] product_reg;
        logic [2:0] valid;
        always_ff @(posedge clk) begin
            ll <= $unsigned(a[15:0]) * $unsigned(b[15:0]);
            lh <= $signed({1'b0,a[15:0]}) * $signed(b[31:16]);
            hl <= $signed(a[31:16]) * $signed({1'b0,b[15:0]});
            hh <= $signed(a[31:16]) * $signed(b[31:16]);
            sum2 <= sum1 ^ carry1 ^ w;
            carry2 <= ((sum1 & carry1) | ((sum1 ^ carry1) & w)) << 1;
            product_reg <= $signed(sum2 + carry2) >>> 16;
            if (!rst_n || clear || drain) valid <= '0;
            else valid <= {valid[1:0],enable};
        end
        assign x = {32'b0,ll};
        assign y = {{16{lh[31]}},lh,16'b0};
        assign z = {{16{hl[31]}},hl,16'b0};
        assign w = {hh,32'b0};
        assign sum1 = x ^ y ^ z;
        assign carry1 = ((x & y) | ((x ^ y) & z)) << 1;
        assign product = product_reg;
        assign accumulate = valid[2];
    end else begin : direct
        logic signed [63:0] full_product;
        assign full_product = 64'(a) * 64'(b);
        assign product = full_product >>> 16;
        assign accumulate = enable;
    end
    assign unused_final_carry_select[0] = 1'b0;

    // Eight 8-bit carry-select groups keep the full 64-bit accumulator while
    // replacing one long ripple path with a short local add and group muxes.
    for (genvar group = 0; group < 8; group++) begin : acc_add_groups
        logic [8:0] sum_carry_zero, sum_carry_one;
        logic [7:0] acc_chunk, product_chunk;

        assign acc_chunk = acc[8*group +: 8];
        assign product_chunk = product[8*group +: 8];
        assign sum_carry_zero = {1'b0, acc_chunk} + {1'b0, product_chunk};
        assign sum_carry_one = {1'b0, acc_chunk} + {1'b0, product_chunk} + 9'd1;
        assign acc_sum[8*group +: 8] = unused_final_carry_select[group] ?
                                       sum_carry_one[7:0] : sum_carry_zero[7:0];
        assign unused_final_carry_select[group+1] = unused_final_carry_select[group] ?
                                       sum_carry_one[8] : sum_carry_zero[8];
    end

    always_ff @(posedge clk) begin
        if (!rst_n)
            acc <= '0;
        else if (clear)
            acc <= '0;
        else if (drain)
            acc <= drain_in;
        else if (accumulate)
            acc <= acc_sum;
    end
endmodule
