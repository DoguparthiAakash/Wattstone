`timescale 1ns / 1ps

// Peripherals and the register bus: the address map, the timer, the interrupt
// controller, the serial port, the test registers, and the select lines of the
// accelerators' registers. Every access takes one cycle.
module wattstone_peripherals (
    input  logic        clk,
    input  logic        rst_n,

    // Register bus from the CPU cluster
    input  logic        p_valid,
    input  logic [63:0] p_addr,
    input  logic [63:0] p_wdata,
    input  logic [7:0]  p_wstrb,
    output logic        p_ready,
    output logic [63:0] p_rdata,

    // Accelerator registers
    output logic        gpu_sel,
    output logic        npu_sel,
    output logic        tpu_sel,
    output logic        qpu_sel,
    output logic        acc_we,
    output logic [15:0] acc_addr,
    output logic [31:0] acc_wdata,
    input  logic [31:0] gpu_rdata,
    input  logic [31:0] npu_rdata,
    input  logic [31:0] tpu_rdata,
    input  logic [31:0] qpu_rdata,
    input  logic        gpu_irq,
    input  logic        npu_irq,
    input  logic        tpu_irq,

    // To the CPU
    output logic        irq_soft,
    output logic        irq_timer,
    output logic [1:0]  irq_ext,     // bit 0 machine, bit 1 supervisor
    output logic [63:0] mtime,

    // Pins
    output logic        io_we,
    output logic [15:0] io_addr,
    output logic [31:0] io_wdata,
    input  logic        uart_rx,
    output logic        uart_tx
);
    // Registers are 32 bits wide and take whichever half of the 64-bit bus the
    // address selects.
    wire [31:0] wdata32 = p_addr[2] ? p_wdata[63:32] : p_wdata[31:0];

    // Addresses above 32 bits map nowhere, apart from these decodes, which have
    // always looked at the low bits only.
    wire is_gpu   = p_addr[31:24] == 8'h30;
    wire is_npu   = p_addr[31:24] == 8'h50;
    wire is_tpu   = p_addr[31:24] == 8'h60;
    wire is_qpu   = p_addr[31:24] == 8'h70;
    wire is_clint = p_addr[31:16] == 16'h0200;
    wire is_io    = p_addr[31:16] == 16'h0010;
    wire is_uart  = p_addr[31:16] == 16'h1000;
    wire is_plic  = p_addr[31:26] == 6'b000011;
    wire is_wr    = p_wstrb != 8'b0;

    wire periph = p_valid && !p_ready;

    assign gpu_sel   = periph && is_gpu;
    assign npu_sel   = periph && is_npu;
    assign tpu_sel   = periph && is_tpu;
    assign qpu_sel   = periph && is_qpu;
    assign acc_we    = is_wr;
    assign acc_addr  = p_addr[15:0];
    assign acc_wdata = wdata32;

    logic [63:0] clint_rdata;
    wattstone_clint u_clint (
        .clk, .rst_n, .sel(periph && is_clint), .addr(p_addr[15:0]),
        .wdata(p_wdata), .wstrb(p_wstrb), .rdata(clint_rdata),
        .irq_soft, .irq_timer,
        .time_now(mtime)
    );

    // Serial port registers are bytes; reads are repeated on every byte lane.
    logic [7:0] uart_rdata;
    logic       uart_irq;
    wattstone_uart u_uart (
        .clk, .rst_n, .sel(periph && is_uart), .we(is_wr), .addr(p_addr[2:0]),
        .wdata(p_wdata[8*p_addr[2:0] +: 8]), .rdata(uart_rdata), .irq(uart_irq),
        .rx(uart_rx), .tx(uart_tx)
    );

    // Interrupt sources: 1 GPU, 2 NPU, 3 TPU, 10 serial port.
    logic [31:0] plic_rdata;
    wattstone_plic u_plic (
        .clk, .rst_n, .sel(periph && is_plic), .we(is_wr), .addr(p_addr[23:0]),
        .wdata(wdata32), .rdata(plic_rdata),
        .source({uart_irq, 6'b0, tpu_irq, npu_irq, gpu_irq}), .irq(irq_ext)
    );

    assign io_we    = periph && is_io && is_wr;
    assign io_addr  = p_addr[15:0];
    assign io_wdata = wdata32;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p_ready <= 1'b0;
            p_rdata <= '0;
        end else begin
            p_ready <= periph;
            p_rdata <= is_clint ? clint_rdata
                     : is_uart ? {8{uart_rdata}}
                     : {2{is_gpu ? gpu_rdata : is_npu ? npu_rdata
                          : is_tpu ? tpu_rdata : is_qpu ? qpu_rdata : is_plic ? plic_rdata : 32'b0}};
        end
    end
endmodule
