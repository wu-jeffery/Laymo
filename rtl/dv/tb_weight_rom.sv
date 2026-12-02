`timescale 1ns/1ps

module tb_weight_rom;
    logic clk;
    logic read_enable = 1'b0;
    logic [1:0] read_address = '0;
    logic signed [31:0] read_data;

    always #5 clk = ~clk;

    weight_rom #(
        .DEPTH(4),
        .MEM_FILE("rtl/dv/weight_rom_fixture.mem")
    ) dut (.*);

    initial begin
        clk = 1'b0;
        read_enable = 1'b1;
        read_address = 2'd0;
        @(posedge clk);
        #1;
        if (read_data !== 32'sh00018000) $fatal(1, "1.5 read failed");

        read_address = 2'd1;
        @(posedge clk);
        #1;
        if (read_data !== 32'shfffdc000) $fatal(1, "-2.25 read failed");

        read_enable = 1'b0;
        read_address = 2'd3;
        @(posedge clk);
        #1;
        if (read_data !== 32'shfffdc000) $fatal(1, "read hold failed");

        read_enable = 1'b1;
        read_address = 2'd2;
        @(posedge clk);
        #1;
        if (read_data !== 32'sh00000001) $fatal(1, "low-bit read failed");
        $display("weight_rom PASS");
        $finish;
    end
endmodule
