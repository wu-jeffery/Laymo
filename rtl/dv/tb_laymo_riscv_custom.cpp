#include "Vlaymo_riscv_custom.h"
#include "verilated.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <iostream>
#include <stdexcept>
#include <string>

// A small CPU and external-memory model for the RTL instruction port. It
// sends the same custom-0 instruction words that RV32 software would emit.
class Bench {
public:
    struct Stat {
        uint64_t count = 0;
        uint64_t cycles = 0;
        uint64_t nanoseconds = 0;
    };

    static constexpr unsigned lanes = 4;
    Vlaymo_riscv_custom dut;
    std::array<uint64_t, 512> memory{};
    std::array<Stat, 20> stats{};
    uint64_t cycles = 0;

    void tick() {
        dut.clk = 0;
        dut.mem_req_ready = (cycles % 4 != 1);
        dut.mem_rsp_valid = response_valid_;
        for (unsigned lane = 0; lane < lanes; ++lane)
            dut.mem_rsp_rdata[lane] = response_data_[lane];
        dut.eval();

        const bool request = dut.mem_req_valid && dut.mem_req_ready;
        const bool write = dut.mem_req_write;
        const uint64_t address = dut.mem_req_addr;
        const auto write_data = dut.mem_req_wdata;
        const unsigned words = write ? dut.mem_req_write_words : dut.mem_req_read_words;
        const unsigned stride = write ? 8 : dut.mem_req_read_stride_bytes;

        dut.clk = 1;
        dut.eval();

        response_valid_ = false;
        if (request) {
            if (words == 0 || words > lanes)
                throw std::runtime_error("invalid external-memory vector length");
            for (unsigned lane = 0; lane < words; ++lane) {
                const uint64_t slot = address + uint64_t(lane) * stride;
                if ((slot & 7) != 0 || slot / 8 >= memory.size())
                    throw std::runtime_error("invalid external-memory address");
                if (write)
                    memory[slot / 8] = uint64_t(write_data[2*lane]) |
                                       (uint64_t(write_data[2*lane+1]) << 32);
                else
                    response_data_[lane] = static_cast<uint32_t>(memory[slot / 8]);
            }
            response_valid_ = !write;
        }
        ++cycles;
    }

    void reset() {
        dut.rst_n = 0;
        dut.inst_valid = 0;
        dut.inst_word = 0;
        dut.rs1_value = 0;
        dut.rs2_value = 0;
        response_valid_ = false;
        response_data_.fill(0);
        for (int i = 0; i < 3; ++i) tick();
        dut.rst_n = 1;
    }

    void instruction(uint32_t funct7, uint32_t rs1, uint32_t rs2,
                     bool expect_error = false) {
        const auto start_time = std::chrono::steady_clock::now();
        const uint64_t start_cycles = cycles;
        // R type: funct7 | rs2=x2 | rs1=x1 | funct3=0 | rd=x0 | custom-0.
        dut.inst_word = (funct7 << 25) | (2u << 20) | (1u << 15) | 0x0bu;
        dut.rs1_value = rs1;
        dut.rs2_value = rs2;
        dut.inst_valid = 1;
        dut.clk = 0;
        dut.eval();
        if (!dut.inst_ready || dut.rs1_index != 1 || dut.rs2_index != 2)
            throw std::runtime_error("CPU instruction handshake failed");

        tick();
        dut.inst_valid = 0;
        for (int timeout = 0; timeout < 2000; ++timeout) {
            if (dut.inst_done) {
                if (static_cast<bool>(dut.inst_error) != expect_error)
                    throw std::runtime_error("unexpected instruction error");
                if (!expect_error && funct7 < stats.size()) {
                    auto& stat = stats[funct7];
                    ++stat.count;
                    stat.cycles += cycles - start_cycles;
                    stat.nanoseconds += static_cast<uint64_t>(
                        std::chrono::duration_cast<std::chrono::nanoseconds>(
                            std::chrono::steady_clock::now() - start_time).count());
                }
                return;
            }
            tick();
        }
        throw std::runtime_error("instruction timed out");
    }

    void report_benchmarks() const {
        constexpr std::array<const char*, 20> names = {
            "SET_MP", "SET_K", "SET_A", "SET_B", "SET_C", "SET_EXT",
            "SET_STRIDE", nullptr, nullptr, nullptr, nullptr, nullptr,
            nullptr, nullptr, nullptr, nullptr, "LOAD_A", "LOAD_B",
            "GEMM", "STORE_C"
        };
        for (std::size_t i = 0; i < names.size(); ++i) {
            const auto& stat = stats[i];
            if (names[i] && stat.count)
                std::cout << "BENCH op=" << names[i] << " count=" << stat.count
                          << " total_cycles=" << stat.cycles
                          << " avg_cycles=" << double(stat.cycles) / stat.count
                          << " total_us=" << double(stat.nanoseconds) / 1000.0
                          << '\n';
        }
    }

private:
    bool response_valid_ = false;
    std::array<uint32_t, lanes> response_data_{};
};

static int32_t make_a(int row, int k) {
    return (row * 3 - k - 4) * 65536 + 32768;
}
static int32_t make_b(int k, int col) {
    return (k * 2 + col - 3) * 65536 - 16384;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    try {
        constexpr int rows = 5, cols = 3, inner = 5;
        constexpr int a_word = 16, b_word = 128, c_word = 256;
        Bench bench;
        for (int r = 0; r < rows; ++r)
            for (int k = 0; k < inner; ++k)
                bench.memory[a_word + r * 8 + k] =
                    static_cast<uint64_t>(static_cast<int64_t>(make_a(r, k)));
        for (int k = 0; k < inner; ++k)
            for (int c = 0; c < cols; ++c)
                bench.memory[b_word + k * 6 + c] =
                    static_cast<uint64_t>(static_cast<int64_t>(make_b(k, c)));
        bench.reset();

        bench.instruction(0, rows, cols);       // SET_MP
        bench.instruction(1, inner, 0);         // SET_K
        bench.instruction(2, 4, 1);             // SET_A: A[4][1]
        bench.instruction(3, 2, 4);             // SET_B: B[2][4]
        bench.instruction(4, 1, 4);             // SET_C: C[1][4]
        bench.instruction(5, a_word * 8, 0);    // SET_EXT A
        bench.instruction(6, 64, 0);            // SET_STRIDE A
        bench.instruction(16, 0, 0);            // LOAD_A
        bench.instruction(5, b_word * 8, 0);    // SET_EXT B
        bench.instruction(6, 48, 0);            // SET_STRIDE B
        bench.instruction(17, 0, 0);            // LOAD_B
        bench.instruction(18, 0, 0);            // GEMM
        bench.instruction(5, c_word * 8, 0);    // SET_EXT C
        bench.instruction(6, 40, 0);            // SET_STRIDE C
        bench.instruction(19, 0, 0);            // STORE_C

        for (int r = 0; r < rows; ++r) {
            for (int c = 0; c < cols; ++c) {
                int64_t expected = 0;
                for (int k = 0; k < inner; ++k)
                    expected += (static_cast<int64_t>(make_a(r, k)) *
                                 static_cast<int64_t>(make_b(k, c))) >> 16;
                const auto got = static_cast<int64_t>(
                    bench.memory[c_word + r * 5 + c]);
                if (got != expected)
                    throw std::runtime_error("C[" + std::to_string(r) + "][" +
                                             std::to_string(c) + "] mismatch");
            }
        }

        // Software cannot increase the built scratchpad capacities.
        bench.instruction(0, 11, cols);
        bench.instruction(2, 0, 0);
        bench.instruction(16, 0, 0, true);
        bench.instruction(0, rows, 11);
        bench.instruction(3, 0, 0);
        bench.instruction(17, 0, 0, true);
        bench.instruction(0, rows, cols);
        bench.instruction(1, 9, 0);
        bench.instruction(16, 0, 0, true);
        bench.report_benchmarks();
        std::cout << "PASS C++ custom-instruction RTL test: " << rows * cols
                  << " outputs, M/P/K capacity errors checked, cycles="
                  << bench.cycles << '\n';
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL C++ custom-instruction RTL test: " << error.what()
                  << '\n';
        return 1;
    }
}
