`timescale 1ns / 1ps

// Wattstone SoC, the top level. It only connects the sections of the chip:
//
//   +------------------+-----------+------------------+
//   |   CPU cluster    |    GPU    |  Neural engine   |
//   | Wattcore, caches |           |     NPU, TPU     |
//   +------------------+-----------+------------------+
//   |        fabric: shared cache and arbiter         |
//   +-------------------------------------------------+
//   |     peripherals and pins, quantum-like unit     |
//
// Memory map:
//   0x0010_0000 test registers (exposed as io_*)
//   0x0200_0000 timer and software interrupts
//   0x0C00_0000 interrupt controller
//   0x1000_0000 serial port
//   0x3000_0000 GPU
//   0x5000_0000 NPU
//   0x6000_0000 TPU
//   0x7000_0000 quantum-like unit (four cores, registers only)
//   0x8000_0000 DRAM (CPU reset address)
// Interrupt sources: 1 GPU, 2 NPU, 3 TPU, 10 serial port.
// Fabric ports: 0 = CPU, 1 = GPU, 2 = NPU, 3 = TPU.
//
// With WATTSTONE_HARD_BLOCKS defined, the CPU cluster is used without
// parameters, because the layout flow places it as a finished block.
module wattstone_soc #(
    parameter bit ICACHE = 1,
    parameter bit DCACHE = 1,
    parameter bit FASTFETCH = 1,
    parameter SETS = 256,
    parameter WAYS = 4
)(
    input  logic        clk,
    input  logic        rst_n,
    output logic        io_we,
    output logic [15:0] io_addr,
    output logic [31:0] io_wdata,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [3:0] ddr_awid,
    output logic [31:0] ddr_awaddr,
    output logic [7:0] ddr_awlen,
    output logic [2:0] ddr_awsize,
    output logic [1:0] ddr_awburst,
    output logic  ddr_awvalid,
    input  logic  ddr_awready,
    output logic [255:0] ddr_wdata,
    output logic [31:0] ddr_wstrb,
    output logic  ddr_wlast,
    output logic  ddr_wvalid,
    input  logic  ddr_wready,
    input  logic [3:0] ddr_bid,
    input  logic [1:0] ddr_bresp,
    input  logic  ddr_bvalid,
    output logic  ddr_bready,
    output logic [3:0] ddr_arid,
    output logic [31:0] ddr_araddr,
    output logic [7:0] ddr_arlen,
    output logic [2:0] ddr_arsize,
    output logic [1:0] ddr_arburst,
    output logic  ddr_arvalid,
    input  logic  ddr_arready,
    input  logic [3:0] ddr_rid,
    input  logic [255:0] ddr_rdata,
    input  logic [1:0] ddr_rresp,
    input  logic  ddr_rlast,
    input  logic  ddr_rvalid,
    output logic  ddr_rready
);

    // Fabric ports
    logic [3:0][3:0] s_awid;
    logic [3:0][31:0] s_awaddr;
    logic [3:0][7:0] s_awlen;
    logic [3:0][2:0] s_awsize;
    logic [3:0][1:0] s_awburst;
    logic [3:0] s_awvalid;
    logic [3:0] s_awready;
    logic [3:0][255:0] s_wdata;
    logic [3:0][31:0] s_wstrb;
    logic [3:0] s_wlast;
    logic [3:0] s_wvalid;
    logic [3:0] s_wready;
    logic [3:0][3:0] s_bid;
    logic [3:0][1:0] s_bresp;
    logic [3:0] s_bvalid;
    logic [3:0] s_bready;
    logic [3:0][3:0] s_arid;
    logic [3:0][31:0] s_araddr;
    logic [3:0][7:0] s_arlen;
    logic [3:0][2:0] s_arsize;
    logic [3:0][1:0] s_arburst;
    logic [3:0] s_arvalid;
    logic [3:0] s_arready;
    logic [3:0][3:0] s_rid;
    logic [3:0][255:0] s_rdata;
    logic [3:0][1:0] s_rresp;
    logic [3:0] s_rlast;
    logic [3:0] s_rvalid;
    logic [3:0] s_rready;

    // Register bus
    logic        p_valid, p_ready;
    logic [63:0] p_addr, p_wdata, p_rdata;
    logic [7:0]  p_wstrb;

    logic        gpu_sel, npu_sel, tpu_sel, qpu_sel, acc_we;
    logic [15:0] acc_addr;
    logic [31:0] acc_wdata, gpu_rdata, npu_rdata, tpu_rdata, qpu_rdata;
    logic        gpu_irq, npu_irq, tpu_irq;

    logic        irq_soft, irq_timer;
    logic [1:0]  irq_ext;
    logic [63:0] mtime;

    // CPU memory port
    logic [31:0]  c_awaddr, c_araddr, c_wstrb;
    logic [255:0] c_wdata;
    logic         c_awvalid, c_wvalid, c_bready, c_arvalid, c_rready;
    // GPU memory port
    logic [31:0]  g_awaddr, g_araddr, g_wstrb;
    logic [255:0] g_wdata;
    logic         g_awvalid, g_wvalid, g_bready, g_arvalid, g_rready;
    // NPU and TPU memory ports
    logic [31:0]  n_awaddr, n_araddr, t_awaddr, t_araddr;
    logic [255:0] n_wdata, t_wdata;
    logic [7:0]   n_awlen, n_arlen, t_awlen, t_arlen;
    logic         n_awvalid, n_wvalid, n_wlast, n_bready, n_arvalid, n_rready;
    logic         t_awvalid, t_wvalid, t_wlast, t_bready, t_arvalid, t_rready;

    // ---- CPU cluster -------------------------------------------------------
    wattstone_cpu_cluster
`ifndef WATTSTONE_HARD_BLOCKS
    #(.ICACHE(ICACHE), .DCACHE(DCACHE), .FASTFETCH(FASTFETCH))
`endif
    u_cpu (
        .clk, .rst_n, .mtime, .irq_soft, .irq_timer,
        .irq_ext(irq_ext[0]), .irq_ext_s(irq_ext[1]),
        // The accelerators' writes empty the data cache, from the request to
        // the response.
        .dma_write(|s_awvalid[3:1] || |s_bvalid[3:1]),
        .p_valid, .p_addr, .p_wdata, .p_wstrb, .p_ready, .p_rdata,
        .m_awaddr(c_awaddr), .m_awvalid(c_awvalid), .m_awready(s_awready[0]),
        .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wvalid(c_wvalid), .m_wready(s_wready[0]),
        .m_bvalid(s_bvalid[0]), .m_bready(c_bready),
        .m_araddr(c_araddr), .m_arvalid(c_arvalid), .m_arready(s_arready[0]),
        .m_rdata(s_rdata[0]), .m_rvalid(s_rvalid[0]), .m_rready(c_rready)
    );

    // ---- GPU ---------------------------------------------------------------
    wattstone_gpu_cluster u_gpu (
        .clk, .rst_n, .sel(gpu_sel), .we(acc_we),
        .addr(acc_addr), .wdata(acc_wdata), .rdata(gpu_rdata), .irq(gpu_irq),
        .m_awaddr(g_awaddr), .m_awvalid(g_awvalid), .m_awready(s_awready[1]),
        .m_wdata(g_wdata), .m_wstrb(g_wstrb), .m_wvalid(g_wvalid), .m_wready(s_wready[1]),
        .m_bresp(s_bresp[1]), .m_bvalid(s_bvalid[1]), .m_bready(g_bready),
        .m_araddr(g_araddr), .m_arvalid(g_arvalid), .m_arready(s_arready[1]),
        .m_rdata(s_rdata[1]), .m_rresp(s_rresp[1]), .m_rvalid(s_rvalid[1]), .m_rready(g_rready)
    );

    // ---- Neural engine -----------------------------------------------------
    wattstone_neural_engine u_neural (
        .clk, .rst_n, .we(acc_we), .addr(acc_addr), .wdata(acc_wdata),
        .npu_sel, .npu_rdata, .npu_irq,
        .n_awaddr, .n_awlen, .n_awvalid, .n_awready(s_awready[2]),
        .n_wdata, .n_wlast, .n_wvalid, .n_wready(s_wready[2]),
        .n_bresp(s_bresp[2]), .n_bvalid(s_bvalid[2]), .n_bready,
        .n_araddr, .n_arlen, .n_arvalid, .n_arready(s_arready[2]),
        .n_rdata(s_rdata[2]), .n_rresp(s_rresp[2]), .n_rlast(s_rlast[2]),
        .n_rvalid(s_rvalid[2]), .n_rready,
        .tpu_sel, .tpu_rdata, .tpu_irq,
        .t_awaddr, .t_awlen, .t_awvalid, .t_awready(s_awready[3]),
        .t_wdata, .t_wlast, .t_wvalid, .t_wready(s_wready[3]),
        .t_bresp(s_bresp[3]), .t_bvalid(s_bvalid[3]), .t_bready,
        .t_araddr, .t_arlen, .t_arvalid, .t_arready(s_arready[3]),
        .t_rdata(s_rdata[3]), .t_rresp(s_rresp[3]), .t_rlast(s_rlast[3]),
        .t_rvalid(s_rvalid[3]), .t_rready
    );

    // ---- Quantum-like unit -------------------------------------------------
    wattstone_qpu u_qpu (
        .clk, .rst_n, .sel(qpu_sel), .we(acc_we),
        .addr(acc_addr), .wdata(acc_wdata), .rdata(qpu_rdata)
    );

    // ---- Peripherals and register bus --------------------------------------
    wattstone_peripherals u_periph (
        .clk, .rst_n, .p_valid, .p_addr, .p_wdata, .p_wstrb, .p_ready, .p_rdata,
        .gpu_sel, .npu_sel, .tpu_sel, .qpu_sel, .acc_we, .acc_addr, .acc_wdata,
        .gpu_rdata, .npu_rdata, .tpu_rdata, .qpu_rdata, .gpu_irq, .npu_irq, .tpu_irq,
        .irq_soft, .irq_timer, .irq_ext, .mtime,
        .io_we, .io_addr, .io_wdata, .uart_rx, .uart_tx
    );

    // ---- Fabric: arbiter and shared cache ----------------------------------
    always_comb begin
        s_awid = '0; s_awaddr = '0; s_awlen = '0; s_awsize = '0; s_awburst = '0; s_awvalid = '0;
        s_wdata = '0; s_wstrb = '0; s_wlast = '0; s_wvalid = '0; s_bready = '0;
        s_arid = '0; s_araddr = '0; s_arlen = '0; s_arsize = '0; s_arburst = '0; s_arvalid = '0;
        s_rready = '0;

        s_awaddr[0]  = c_awaddr;
        s_awsize[0]  = 3'd5;
        s_awburst[0] = 2'b01;
        s_awvalid[0] = c_awvalid;
        s_wdata[0]   = c_wdata;
        s_wstrb[0]   = c_wstrb;
        s_wlast[0]   = 1'b1;
        s_wvalid[0]  = c_wvalid;
        s_bready[0]  = c_bready;
        s_araddr[0]  = c_araddr;
        s_arsize[0]  = 3'd5;
        s_arburst[0] = 2'b01;
        s_arvalid[0] = c_arvalid;
        s_rready[0]  = c_rready;

        s_awid[1]    = 4'd1;
        s_awaddr[1]  = g_awaddr;
        s_awsize[1]  = 3'd5;
        s_awburst[1] = 2'b01;
        s_awvalid[1] = g_awvalid;
        s_wdata[1]   = g_wdata;
        s_wstrb[1]   = g_wstrb;
        s_wlast[1]   = 1'b1;
        s_wvalid[1]  = g_wvalid;
        s_bready[1]  = g_bready;
        s_arid[1]    = 4'd1;
        s_araddr[1]  = g_araddr;
        s_arsize[1]  = 3'd5;
        s_arburst[1] = 2'b01;
        s_arvalid[1] = g_arvalid;
        s_rready[1]  = g_rready;

        s_awid[2]    = 4'd2;
        s_awaddr[2]  = n_awaddr;
        s_awlen[2]   = n_awlen;
        s_awsize[2]  = 3'd5;
        s_awburst[2] = 2'b01;
        s_awvalid[2] = n_awvalid;
        s_wdata[2]   = n_wdata;
        s_wstrb[2]   = '1;
        s_wlast[2]   = n_wlast;
        s_wvalid[2]  = n_wvalid;
        s_bready[2]  = n_bready;
        s_arid[2]    = 4'd2;
        s_araddr[2]  = n_araddr;
        s_arlen[2]   = n_arlen;
        s_arsize[2]  = 3'd5;
        s_arburst[2] = 2'b01;
        s_arvalid[2] = n_arvalid;
        s_rready[2]  = n_rready;

        s_awid[3]    = 4'd3;
        s_awaddr[3]  = t_awaddr;
        s_awlen[3]   = t_awlen;
        s_awsize[3]  = 3'd5;
        s_awburst[3] = 2'b01;
        s_awvalid[3] = t_awvalid;
        s_wdata[3]   = t_wdata;
        s_wstrb[3]   = '1;
        s_wlast[3]   = t_wlast;
        s_wvalid[3]  = t_wvalid;
        s_bready[3]  = t_bready;
        s_arid[3]    = 4'd3;
        s_araddr[3]  = t_araddr;
        s_arlen[3]   = t_arlen;
        s_arsize[3]  = 3'd5;
        s_arburst[3] = 2'b01;
        s_arvalid[3] = t_arvalid;
        s_rready[3]  = t_rready;
    end

    wattstone_uncore #(.SETS(SETS), .WAYS(WAYS)) u_uncore (
        .clk(clk), .rst_n(rst_n), .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize), .s_awburst(s_awburst), .s_awvalid(s_awvalid), .s_awready(s_awready), .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid), .s_wready(s_wready), .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready), .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize), .s_arburst(s_arburst), .s_arvalid(s_arvalid), .s_arready(s_arready), .s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid), .s_rready(s_rready), .ddr_awid(ddr_awid), .ddr_awaddr(ddr_awaddr), .ddr_awlen(ddr_awlen), .ddr_awsize(ddr_awsize), .ddr_awburst(ddr_awburst), .ddr_awvalid(ddr_awvalid), .ddr_awready(ddr_awready), .ddr_wdata(ddr_wdata), .ddr_wstrb(ddr_wstrb), .ddr_wlast(ddr_wlast), .ddr_wvalid(ddr_wvalid), .ddr_wready(ddr_wready), .ddr_bid(ddr_bid), .ddr_bresp(ddr_bresp), .ddr_bvalid(ddr_bvalid), .ddr_bready(ddr_bready), .ddr_arid(ddr_arid), .ddr_araddr(ddr_araddr), .ddr_arlen(ddr_arlen), .ddr_arsize(ddr_arsize), .ddr_arburst(ddr_arburst), .ddr_arvalid(ddr_arvalid), .ddr_arready(ddr_arready), .ddr_rid(ddr_rid), .ddr_rdata(ddr_rdata), .ddr_rresp(ddr_rresp), .ddr_rlast(ddr_rlast), .ddr_rvalid(ddr_rvalid), .ddr_rready(ddr_rready)
    );
endmodule
