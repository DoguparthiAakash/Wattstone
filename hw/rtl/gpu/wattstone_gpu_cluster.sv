`timescale 1ns / 1ps

// Puts wattstone_gpu behind 32-bit memory-mapped registers.
//   0x0000 CTRL    bit0 = start, bit1 = hold in reset
//   0x0004 STATUS  bit0 = done, bit1 = memory error
//   0x0008 THREADS number of threads in the job
//   0x000C DATA_BASE shared-memory address of GPU data address 0
//   0x1000 program memory, one 16-bit instruction per word
// GPU loads and stores go to shared memory through an AXI4 master port.
module wattstone_gpu_cluster (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,      // one cycle per access
    input  logic        we,
    input  logic [15:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,
    output logic        irq,      // high while a finished job is flagged done

    // Shared memory (single-beat AXI4, 256-bit)
    output logic [31:0]  m_awaddr,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [255:0] m_wdata,
    output logic [31:0]  m_wstrb,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic [1:0]   m_bresp,
    input  logic         m_bvalid,
    output logic         m_bready,
    output logic [31:0]  m_araddr,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [255:0] m_rdata,
    input  logic [1:0]   m_rresp,
    input  logic         m_rvalid,
    output logic         m_rready
);
    logic [15:0] prog [256];
    logic [15:0] instruction;
    logic [7:0]  pc, threads;
    logic [31:0] data_base;
    logic        start, hold, done, mem_error;

    // Writing CTRL with bit1 holds the GPU in reset; with only bit0, starts a job.
    wire ctrl_we = sel && we && addr == 16'h0000;
    assign start = ctrl_we && wdata[1:0] == 2'b01;

    wattstone_gpu u_gpu (
        .clk, .rst_n, .abort(hold), .start, .threads, .data_base,
        .done, .error(mem_error), .pc, .instruction,
        .m_awaddr, .m_awvalid, .m_awready, .m_wdata, .m_wstrb, .m_wvalid, .m_wready,
        .m_bresp, .m_bvalid, .m_bready, .m_araddr, .m_arvalid, .m_arready,
        .m_rdata, .m_rresp, .m_rvalid, .m_rready
    );

    always_ff @(posedge clk) begin
        instruction <= prog[pc];
        if (sel && we && addr[15:12] == 4'h1) prog[addr[9:2]] <= wdata[15:0];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hold      <= 1'b1;
            threads   <= '0;
            data_base <= '0;
        end else begin
            if (ctrl_we) hold <= wdata[1];
            if (sel && we && addr == 16'h0008) threads <= wdata[7:0];
            if (sel && we && addr == 16'h000C) data_base <= wdata;
        end
    end

    assign irq = done;

    always_comb begin
        case (addr[15:12])
            4'h1:    rdata = {16'b0, prog[addr[9:2]]};
            default: rdata = (addr == 16'h0004) ? {30'b0, mem_error, done} : 32'b0;
        endcase
    end
endmodule
