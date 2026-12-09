`timescale 1ns/1ps
`include "weight_rom_config.svh"

// Build-configured top: bank count, bank depth, and image path are generated
// from the checkpoint by tools/export_banked_weight_rom.py.
module laymo_riscv_custom_rom #(
    parameter int MAX_M = 256,
    parameter int MAX_P = 256,
    parameter int MAX_K = `LAYMO_ROM_MAX_K,
    parameter bit A_VECTOR_READ_ENABLE = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        inst_valid,
    output logic        inst_ready,
    input  logic [31:0] inst_word,
    output logic [4:0]  rs1_index,
    output logic [4:0]  rs2_index,
    input  logic [31:0] rs1_value,
    input  logic [31:0] rs2_value,
    output logic        inst_done,
    output logic        inst_error,
    output logic        mem_req_valid,
    input  logic        mem_req_ready,
    output logic        mem_req_write,
    output logic [63:0] mem_req_addr,
    output logic [63:0] mem_req_wdata,
    input  logic        mem_rsp_valid,
    input  logic [(A_VECTOR_READ_ENABLE ? `LAYMO_ROM_BANKS : 1)*32-1:0] mem_rsp_rdata,
    output logic [31:0] mem_req_read_words,
    output logic [31:0] mem_req_read_stride_bytes,
    output logic [31:0] mem_req_write_words
);
    laymo_riscv_custom #(
        .N(`LAYMO_ROM_BANKS),
        .MAX_M(MAX_M), .MAX_P(MAX_P), .MAX_K(MAX_K),
        .WEIGHT_ROM_ENABLE(1'b1),
        .WEIGHT_ROM_ONLY(1'b1),
        .WEIGHT_ROM_GENERATED(1'b1),
        .WEIGHT_ROM_DEPTH(`LAYMO_ROM_DEPTH),
        .WEIGHT_ROM_PREFIX(`LAYMO_ROM_PREFIX),
        .A_VECTOR_READ_ENABLE(A_VECTOR_READ_ENABLE)
    ) accelerator (.*);
endmodule
