`timescale 1ns/1ps

// One independent, synchronous Q16.16 ROM per systolic-array column.
// Bank files are PREFIX_000.mem, PREFIX_001.mem, ...; each line is one word.
// One common row address returns N weights together after a clock edge.
module banked_weight_rom #(
    parameter int N = 128,
    parameter int DEPTH = 1,
    parameter string PREFIX = "build/weight-banks/bank",
    parameter int ADDR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  logic                      clk,
    input  logic                      read_enable,
    input  logic [ADDR_W-1:0]         read_address,
    output logic signed [31:0]        read_data [N]
);
    for (genvar bank = 0; bank < N; bank++) begin : banks
        logic [31:0] words [0:DEPTH-1];
        initial $readmemh($sformatf("%s_%03d.mem", PREFIX, bank), words);
        always_ff @(posedge clk) begin
            if (read_enable)
                read_data[bank] <= $signed(words[read_address]);
        end
    end
endmodule
