`timescale 1ns/1ps

// One 32-bit signed Q16.16 weight per address, synchronous one-cycle read.
// MEM_FILE contains one eight-digit two's-complement hex value per line.
module weight_rom #(
    parameter int DEPTH = 1,
    parameter string MEM_FILE = "weights.mem",
    parameter int ADDR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  logic                     clk,
    input  logic                     read_enable,
    input  logic [ADDR_W-1:0]        read_address,
    output logic signed [31:0]       read_data
);
    logic [31:0] words [0:DEPTH-1];

    initial $readmemh(MEM_FILE, words);

    always_ff @(posedge clk) begin
        if (read_enable)
            read_data <= $signed(words[read_address]);
    end
endmodule
