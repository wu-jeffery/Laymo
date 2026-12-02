`timescale 1ns/1ps

module tb_mac;
    logic clk;
    logic rst_n = 1'b0;
    logic enable = 1'b0;
    logic clear = 1'b0;
    logic drain = 1'b0;
    logic signed [63:0] drain_in = '0;
    logic signed [31:0] a = '0;
    logic signed [31:0] b = '0;
    logic signed [63:0] acc;
    logic signed [63:0] expected = '0;
    int checks = 0;

    mac dut (.*);
    always #5 clk = ~clk;

    task automatic check_acc;
        if (acc !== expected)
            $fatal(1, "check %0d: expected %016x, got %016x", checks, expected, acc);
        checks++;
    endtask

    task automatic step(
        input logic en,
        input logic clr,
        input logic signed [31:0] lhs,
        input logic signed [31:0] rhs
    );
        @(negedge clk);
        enable = en;
        clear = clr;
        a = lhs;
        b = rhs;
        if (clr)
            expected = '0;
        else if (en)
            expected = expected + ((longint'(lhs) * longint'(rhs)) >>> 16);
        @(posedge clk);
        #1;
        check_acc();
    endtask

    initial begin
        clk = 1'b0;
        repeat (2) @(posedge clk);
        #1;
        check_acc();
        rst_n = 1'b1;

        step(1, 0, 32'sd3 <<< 16, 32'sd4 <<< 16);
        step(1, 0, -(32'sd2 <<< 16), 32'sd7 <<< 16);
        step(1, 0, 32'sd98304, -32'sd32768); // 1.5 * -0.5 = -0.75
        step(1, 0, -32'sd1, 32'sd1); // -1/65536^2 rounds down to -1 raw
        step(0, 0, 32'sh7fffffff, 32'sh7fffffff);
        step(1, 1, 99, 99); // clear wins over enable
        step(1, 0, 32'sh80000000, 32'sh80000000);
        step(1, 0, 32'sh80000000, 32'sh80000000);

        @(negedge clk);
        rst_n = 1'b0;
        expected = '0;
        @(posedge clk);
        #1;
        check_acc();
        rst_n = 1'b1;

        @(negedge clk);
        drain = 1'b1;
        drain_in = 64'sd42;
        enable = 1'b1;
        clear = 1'b0;
        @(posedge clk);
        #1;
        expected = 64'sd42;
        check_acc();
        @(negedge clk);
        drain = 1'b0;
        enable = 1'b0;

        for (int i = 0; i < 1000; i++)
            step(1'($urandom % 4 != 0), 1'(i % 137 == 0), $urandom, $urandom);

        $display("PASS: %0d Q16.16 MAC checks", checks);
        $finish;
    end
endmodule
