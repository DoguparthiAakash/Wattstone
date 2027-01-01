`timescale 1ns / 1ps

// The quantum-like unit: four independent cores (wattstone_qcore.sv), each
// with four qubits. Core n's registers start at 0x100 * n. The cores are not
// entangled with each other.
module wattstone_qpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,
    input  logic        we,
    input  logic [15:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata
);
    logic [31:0] core_rdata [4];
    wire here = addr[15:10] == 6'd0;

    for (genvar n = 0; n < 4; n++) begin : cores
        wattstone_qcore #(.SEED(32'(n + 1))) u_core (
            .clk, .rst_n,
            .we(sel && we && here && addr[9:8] == 2'(n)),
            .addr(addr[7:0]), .wdata, .rdata(core_rdata[n])
        );
    end

    assign rdata = here ? core_rdata[addr[9:8]] : 32'd0;
endmodule
