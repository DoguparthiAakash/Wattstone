`timescale 1ns / 1ps

// Wattstone SoC: Wattstone's own RV64 core (Wattcore) reaches DRAM
// through the arbiter and system level cache, and drives the GPU over MMIO.
//   0x0010_0000 test registers (exposed as io_*)
//   0x0011_0000 system control block (wattstone_sysctl)
//   0x0200_0000 timer and software interrupts (wattstone_clint)
//   0x0C00_0000 interrupt controller (wattstone_plic)
//   0x1000_0000 serial port (wattstone_uart)
//   0x3000_0000 GPU
//   0x5000_0000 NPU
//   0x6000_0000 TPU
//   0x8000_0000 DRAM (CPU reset address)
// Interrupt sources: 1 GPU, 2 NPU, 3 TPU, 10 serial port.
// Uncore ports: 0 = CPU, 1 = GPU, 2 = NPU, 3 = TPU.
module wattstone_soc #(
    parameter bit ICACHE = 1,
    parameter bit DCACHE = 1,
    parameter bit PMP_STRICT = 1,   // deny S/U accesses matching no PMP entry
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

    logic        mem_valid, mem_ready;
    logic [63:0] mem_addr, mem_wdata, mem_rdata;
    logic [7:0]  mem_wstrb;

    logic irq_soft, irq_timer, gpu_irq, npu_irq, tpu_irq, uart_irq;
    logic [1:0] irq_ext;           // PLIC: bit 0 machine, bit 1 supervisor

    logic [63:0] mtime;
    logic        dc_inv;

    wattcore #(.ICACHE(ICACHE), .DCACHE(DCACHE),
               .PMP_STRICT(PMP_STRICT)) u_cpu (
        .clk, .rst_n, .mtime, .irq_soft, .irq_timer,
        .irq_ext(irq_ext[0]), .irq_ext_s(irq_ext[1]), .dc_inv,
        .mem_valid, .mem_ready, .mem_addr, .mem_wdata, .mem_wstrb, .mem_rdata
    );

    // Addresses above 32 bits map nowhere. Registers are 32 bits wide and take
    // whichever half of the 64-bit bus the address selects.
    wire [31:0] preg_wdata = mem_addr[2] ? mem_wdata[63:32] : mem_wdata[31:0];

    wire is_dram = mem_addr[31] && mem_addr[63:32] == 0;
    wire is_gpu  = mem_addr[31:24] == 8'h30;
    wire is_npu  = mem_addr[31:24] == 8'h50;
    wire is_tpu  = mem_addr[31:24] == 8'h60;
    wire is_clint = mem_addr[31:16] == 16'h0200;
    wire is_io   = mem_addr[31:16] == 16'h0010;
    wire is_sysctl = mem_addr[31:16] == 16'h0011;
    wire is_uart = mem_addr[31:16] == 16'h1000;
    wire is_plic = mem_addr[31:26] == 6'b000011;
    wire is_wr   = mem_wstrb != 8'b0;

    // One-cycle peripheral accesses.
    logic         mem_ready_q;
    wire          periph = mem_valid && !is_dram && !mem_ready_q;
    logic [31:0]  gpu_rdata;
    logic [63:0]  periph_rdata_q;

    // GPU memory master, wired to uncore port 1.
    logic [31:0]  g_awaddr, g_araddr, g_wstrb;
    logic [255:0] g_wdata;
    logic         g_awvalid, g_wvalid, g_bready, g_arvalid, g_rready;

    wattstone_gpu_mmio u_gpu (
        .clk(clk), .rst_n(rst_n), .sel(periph && is_gpu), .we(is_wr),
        .addr(mem_addr[15:0]), .wdata(preg_wdata), .rdata(gpu_rdata), .irq(gpu_irq),
        .m_awaddr(g_awaddr), .m_awvalid(g_awvalid), .m_awready(s_awready[1]),
        .m_wdata(g_wdata), .m_wstrb(g_wstrb), .m_wvalid(g_wvalid), .m_wready(s_wready[1]),
        .m_bresp(s_bresp[1]), .m_bvalid(s_bvalid[1]), .m_bready(g_bready),
        .m_araddr(g_araddr), .m_arvalid(g_arvalid), .m_arready(s_arready[1]),
        .m_rdata(s_rdata[1]), .m_rresp(s_rresp[1]), .m_rvalid(s_rvalid[1]), .m_rready(g_rready)
    );

    logic [31:0]  npu_rdata;
    logic [31:0]  n_awaddr, n_araddr;
    logic [255:0] n_wdata;
    logic [7:0]   n_awlen, n_arlen;
    logic         n_awvalid, n_wvalid, n_wlast, n_bready, n_arvalid, n_rready;

    wattstone_npu u_npu (
        .clk(clk), .rst_n(rst_n), .sel(periph && is_npu), .we(is_wr),
        .addr(mem_addr[15:0]), .wdata(preg_wdata), .rdata(npu_rdata), .irq(npu_irq),
        .m_awaddr(n_awaddr), .m_awlen(n_awlen), .m_awvalid(n_awvalid), .m_awready(s_awready[2]),
        .m_wdata(n_wdata), .m_wlast(n_wlast), .m_wvalid(n_wvalid), .m_wready(s_wready[2]),
        .m_bresp(s_bresp[2]), .m_bvalid(s_bvalid[2]), .m_bready(n_bready),
        .m_araddr(n_araddr), .m_arlen(n_arlen), .m_arvalid(n_arvalid), .m_arready(s_arready[2]),
        .m_rdata(s_rdata[2]), .m_rresp(s_rresp[2]), .m_rlast(s_rlast[2]),
        .m_rvalid(s_rvalid[2]), .m_rready(n_rready)
    );

    logic [31:0]  tpu_rdata;
    logic [31:0]  t_awaddr, t_araddr;
    logic [255:0] t_wdata;
    logic [7:0]   t_awlen, t_arlen;
    logic         t_awvalid, t_wvalid, t_wlast, t_bready, t_arvalid, t_rready;

    wattstone_tpu u_tpu (
        .clk(clk), .rst_n(rst_n), .sel(periph && is_tpu), .we(is_wr),
        .addr(mem_addr[15:0]), .wdata(preg_wdata), .rdata(tpu_rdata), .irq(tpu_irq),
        .m_awaddr(t_awaddr), .m_awlen(t_awlen), .m_awvalid(t_awvalid), .m_awready(s_awready[3]),
        .m_wdata(t_wdata), .m_wlast(t_wlast), .m_wvalid(t_wvalid), .m_wready(s_wready[3]),
        .m_bresp(s_bresp[3]), .m_bvalid(s_bvalid[3]), .m_bready(t_bready),
        .m_araddr(t_araddr), .m_arlen(t_arlen), .m_arvalid(t_arvalid), .m_arready(s_arready[3]),
        .m_rdata(s_rdata[3]), .m_rresp(s_rresp[3]), .m_rlast(s_rlast[3]),
        .m_rvalid(s_rvalid[3]), .m_rready(t_rready)
    );

    logic [63:0] clint_rdata;
    wattstone_clint u_clint (
        .clk, .rst_n, .sel(periph && is_clint), .addr(mem_addr[15:0]),
        .wdata(mem_wdata), .wstrb(mem_wstrb), .rdata(clint_rdata),
        .irq_soft, .irq_timer,
        .time_now(mtime)
    );

    // Serial port registers are bytes; reads are repeated on every byte lane.
    logic [7:0] uart_rdata;
    wattstone_uart u_uart (
        .clk, .rst_n, .sel(periph && is_uart), .we(is_wr), .addr(mem_addr[2:0]),
        .wdata(mem_wdata[8*mem_addr[2:0] +: 8]), .rdata(uart_rdata), .irq(uart_irq),
        .rx(uart_rx), .tx(uart_tx)
    );

    logic [31:0] sysctl_rdata;
    wattstone_sysctl u_sysctl (
        .clk, .rst_n, .sel(periph && is_sysctl), .we(is_wr),
        .addr(mem_addr[3:0]), .wdata(preg_wdata), .rdata(sysctl_rdata),
        .dcache_present(DCACHE), .dc_inv
    );

    logic [31:0] plic_rdata;
    wattstone_plic u_plic (
        .clk, .rst_n, .sel(periph && is_plic), .we(is_wr), .addr(mem_addr[23:0]),
        .wdata(preg_wdata), .rdata(plic_rdata),
        .source({uart_irq, 6'b0, tpu_irq, npu_irq, gpu_irq}), .irq(irq_ext)
    );

    assign io_we    = periph && is_io && is_wr;
    assign io_addr  = mem_addr[15:0];
    assign io_wdata = preg_wdata;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_ready_q    <= 1'b0;
            periph_rdata_q <= '0;
        end else begin
            mem_ready_q    <= periph;
            periph_rdata_q <= is_clint ? clint_rdata
                            : is_uart ? {8{uart_rdata}}
                            : {2{is_gpu ? gpu_rdata : is_npu ? npu_rdata
                                 : is_tpu ? tpu_rdata : is_sysctl ? sysctl_rdata
                                 : is_plic ? plic_rdata : 32'b0}};
        end
    end

    // 64-bit CPU accesses become single-beat 256-bit AXI transfers.
    typedef enum logic [1:0] {B_IDLE, B_ADDR, B_DATA, B_RESP} bstate_t;
    bstate_t bs;
    wire [1:0] lane = mem_addr[4:3];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) bs <= B_IDLE;
        else case (bs)
            B_IDLE: if (mem_valid && is_dram) bs <= B_ADDR;
            B_ADDR: if (is_wr ? s_awready[0] : s_arready[0]) bs <= is_wr ? B_DATA : B_RESP;
            B_DATA: if (s_wready[0]) bs <= B_RESP;
            B_RESP: if (is_wr ? s_bvalid[0] : s_rvalid[0]) bs <= B_IDLE;
        endcase
    end

    wire dram_ready = (bs == B_RESP) && (is_wr ? s_bvalid[0] : s_rvalid[0]);
    assign mem_ready = mem_ready_q || dram_ready;
    assign mem_rdata = mem_ready_q ? periph_rdata_q : s_rdata[0][64*lane +: 64];

    always_comb begin
        s_awid = '0; s_awaddr = '0; s_awlen = '0; s_awsize = '0; s_awburst = '0; s_awvalid = '0;
        s_wdata = '0; s_wstrb = '0; s_wlast = '0; s_wvalid = '0; s_bready = '0;
        s_arid = '0; s_araddr = '0; s_arlen = '0; s_arsize = '0; s_arburst = '0; s_arvalid = '0;
        s_rready = '0;

        s_awaddr[0]  = {mem_addr[31:5], 5'b0};
        s_awsize[0]  = 3'd5;
        s_awburst[0] = 2'b01;
        s_awvalid[0] = (bs == B_ADDR) && is_wr;
        s_wdata[0]   = {4{mem_wdata}};
        s_wstrb[0]   = 32'(mem_wstrb) << (8 * lane);
        s_wlast[0]   = 1'b1;
        s_wvalid[0]  = (bs == B_DATA);
        s_bready[0]  = (bs == B_RESP) && is_wr;
        s_araddr[0]  = {mem_addr[31:5], 5'b0};
        s_arsize[0]  = 3'd5;
        s_arburst[0] = 2'b01;
        s_arvalid[0] = (bs == B_ADDR) && !is_wr;
        s_rready[0]  = (bs == B_RESP) && !is_wr;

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
