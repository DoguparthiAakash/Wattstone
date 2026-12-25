`timescale 1ns / 1ps

// Puts the tiny-gpu behind 32-bit memory-mapped registers.
//   0x0000 CTRL    bit0 = start, bit1 = hold in reset
//   0x0004 STATUS  bit0 = done
//   0x0008 THREADS number of threads in the job
//   0x1000 program memory, one 16-bit instruction per word
//   0x2000 data memory, one byte per word
module wattstone_gpu_mmio (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,      // one cycle per access
    input  logic        we,
    input  logic [15:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata
);
    logic [15:0] prog [256];
    logic [7:0]  dmem [256];
    logic        start, soft_reset, done, dcr_we;
    logic [7:0]  dcr_data;

    logic [0:0]  p_valid, p_ready;
    logic [7:0]  p_addr [0:0];
    logic [15:0] p_data [0:0];
    logic [3:0]  r_valid, r_ready, w_valid, w_ready;
    logic [7:0]  r_addr [3:0];
    logic [7:0]  r_data [3:0];
    logic [7:0]  w_addr [3:0];
    logic [7:0]  w_data [3:0];

    gpu u_gpu (
        .clk(clk), .reset(!rst_n || soft_reset), .start(start), .done(done),
        .device_control_write_enable(dcr_we), .device_control_data(dcr_data),
        .program_mem_read_valid(p_valid), .program_mem_read_address(p_addr),
        .program_mem_read_ready(p_ready), .program_mem_read_data(p_data),
        .data_mem_read_valid(r_valid), .data_mem_read_address(r_addr),
        .data_mem_read_ready(r_ready), .data_mem_read_data(r_data),
        .data_mem_write_valid(w_valid), .data_mem_write_address(w_addr),
        .data_mem_write_data(w_data), .data_mem_write_ready(w_ready)
    );

    always_ff @(posedge clk) begin
        p_ready   <= p_valid;
        p_data[0] <= prog[p_addr[0]];
        r_ready   <= r_valid;
        w_ready   <= w_valid;
        for (int i = 0; i < 4; i++) begin
            r_data[i] <= dmem[r_addr[i]];
            if (w_valid[i]) dmem[w_addr[i]] <= w_data[i];
        end
        if (sel && we && addr[15:12] == 4'h1) prog[addr[9:2]] <= wdata[15:0];
        if (sel && we && addr[15:12] == 4'h2) dmem[addr[9:2]] <= wdata[7:0];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            start      <= 1'b0;
            soft_reset <= 1'b1;
            dcr_we     <= 1'b0;
            dcr_data   <= '0;
        end else begin
            dcr_we <= 1'b0;
            if (sel && we && addr == 16'h0000) {soft_reset, start} <= wdata[1:0];
            if (sel && we && addr == 16'h0008) begin
                dcr_we   <= 1'b1;
                dcr_data <= wdata[7:0];
            end
        end
    end

    always_comb begin
        case (addr[15:12])
            4'h1:    rdata = {16'b0, prog[addr[9:2]]};
            4'h2:    rdata = {24'b0, dmem[addr[9:2]]};
            default: rdata = (addr == 16'h0004) ? {31'b0, done} : 32'b0;
        endcase
    end
endmodule
