`timescale 1ns / 1ps

// Wattstone SoC with XiangShan (Kunminghu, MinimalConfig) as the CPU.
// XSTop is generated from upstream XiangShan by CI; it is not in this repo.
//   0x1000_0000 test/console registers (exposed as io_*)
//   0x3000_0000 GPU
//   0x5000_0000 NPU
//   0x8000_0000 DRAM (reset vector)
// The GPU and NPU are NOT coherent with XiangShan's caches: software must
// flush shared buffers (Zicbom cbo.flush) around each job.
module wattstone_xs_soc #(
    parameter SETS = 512,
    parameter WAYS = 4
)(
    input  logic         clk,
    input  logic         rst,          // active high, hold for 100+ cycles
    input  logic         rtc_clock,
    output logic         io_we,
    output logic [15:0]  io_addr,
    output logic [31:0]  io_wdata,

    output logic [47:0]  ddr_awaddr,
    output logic         ddr_awvalid,
    input  logic         ddr_awready,
    output logic [255:0] ddr_wdata,
    output logic [31:0]  ddr_wstrb,
    output logic         ddr_wvalid,
    input  logic         ddr_wready,
    input  logic         ddr_bvalid,
    output logic         ddr_bready,
    output logic [47:0]  ddr_araddr,
    output logic         ddr_arvalid,
    input  logic         ddr_arready,
    input  logic [255:0] ddr_rdata,
    input  logic         ddr_rvalid,
    output logic         ddr_rready
);
    localparam IDW = 14, AW = 48;
    wire rst_n = !rst;

    // Uncore requester ports: 0 = CPU, 1 = GPU, 2 = NPU, 3 = unused.
    logic [3:0][IDW-1:0] s_awid, s_bid, s_arid, s_rid;
    logic [3:0][AW-1:0]  s_awaddr, s_araddr;
    logic [3:0][7:0]     s_awlen, s_arlen;
    logic [3:0][2:0]     s_awsize, s_arsize;
    logic [3:0][1:0]     s_awburst, s_arburst, s_bresp, s_rresp;
    logic [3:0][255:0]   s_wdata, s_rdata;
    logic [3:0][31:0]    s_wstrb;
    logic [3:0]          s_awvalid, s_awready, s_wlast, s_wvalid, s_wready,
                         s_bvalid, s_bready, s_arvalid, s_arready,
                         s_rlast, s_rvalid, s_rready;

    // XiangShan memory master.
    logic [IDW-1:0] c_awid, c_arid;
    logic [AW-1:0]  c_awaddr, c_araddr;
    logic [7:0]     c_awlen, c_arlen;
    logic [2:0]     c_awsize, c_arsize;
    logic [1:0]     c_awburst, c_arburst;
    logic [255:0]   c_wdata;
    logic [31:0]    c_wstrb;
    logic           c_awvalid, c_wvalid, c_wlast, c_bready, c_arvalid, c_rready;

    // XiangShan peripheral master (64-bit).
    logic        p_awvalid, p_wvalid, p_wlast, p_bready, p_arvalid, p_rready;
    logic        p_awready, p_wready, p_bvalid, p_arready, p_rvalid, p_rlast;
    logic [1:0]  p_awid, p_arid, p_bid, p_rid, p_bresp, p_rresp;
    logic [30:0] p_awaddr, p_araddr;
    logic [7:0]  p_arlen;
    logic [63:0] p_wdata, p_rdata;
    logic [7:0]  p_wstrb;

    XSTop u_cpu (
        .io_clock(clk), .io_reset(rst), .io_rtc_clock(rtc_clock),
        .io_riscv_rst_vec_0(48'h8000_0000),
        .nmi_0_0(1'b0), .nmi_0_1(1'b0), .io_extIntrs('0), .io_sram_config('0),
        .io_pll0_lock(1'b1),
        .io_systemjtag_jtag_TCK(1'b0), .io_systemjtag_jtag_TMS(1'b0),
        .io_systemjtag_jtag_TDI(1'b0), .io_systemjtag_reset(rst),
        .io_systemjtag_mfr_id('0), .io_systemjtag_part_number('0),
        .io_systemjtag_version('0),
        .io_cacheable_check_req_0_valid(1'b0), .io_cacheable_check_req_0_bits_addr('0),
        .io_cacheable_check_req_0_bits_size('0), .io_cacheable_check_req_0_bits_cmd('0),
        .io_cacheable_check_req_1_valid(1'b0), .io_cacheable_check_req_1_bits_addr('0),
        .io_cacheable_check_req_1_bits_size('0), .io_cacheable_check_req_1_bits_cmd('0),
        .io_traceCoreInterface_0_fromEncoder_enable(1'b0),
        .io_traceCoreInterface_0_fromEncoder_stall(1'b0),
        .imsic_axi4_awvalid(1'b0), .imsic_axi4_wvalid(1'b0), .imsic_axi4_arvalid(1'b0),
        .imsic_axi4_bready(1'b1), .imsic_axi4_rready(1'b1),
        .imsic_axi4_awid('0), .imsic_axi4_awaddr('0), .imsic_axi4_awlen('0),
        .imsic_axi4_awsize('0), .imsic_axi4_awburst('0), .imsic_axi4_awlock('0),
        .imsic_axi4_awcache('0), .imsic_axi4_awprot('0), .imsic_axi4_awqos('0),
        .imsic_axi4_wdata('0), .imsic_axi4_wstrb('0), .imsic_axi4_wlast('0),
        .imsic_axi4_arid('0), .imsic_axi4_araddr('0), .imsic_axi4_arlen('0),
        .imsic_axi4_arsize('0), .imsic_axi4_arburst('0), .imsic_axi4_arlock('0),
        .imsic_axi4_arcache('0), .imsic_axi4_arprot('0), .imsic_axi4_arqos('0),

        .memory_awvalid(c_awvalid), .memory_awready(s_awready[0]), .memory_awid(c_awid),
        .memory_awaddr(c_awaddr), .memory_awlen(c_awlen), .memory_awsize(c_awsize),
        .memory_awburst(c_awburst), .memory_wvalid(c_wvalid), .memory_wready(s_wready[0]),
        .memory_wdata(c_wdata), .memory_wstrb(c_wstrb), .memory_wlast(c_wlast),
        .memory_bvalid(s_bvalid[0]), .memory_bready(c_bready), .memory_bid(s_bid[0]),
        .memory_bresp(s_bresp[0]), .memory_arvalid(c_arvalid), .memory_arready(s_arready[0]),
        .memory_arid(c_arid), .memory_araddr(c_araddr), .memory_arlen(c_arlen),
        .memory_arsize(c_arsize), .memory_arburst(c_arburst), .memory_rvalid(s_rvalid[0]),
        .memory_rready(c_rready), .memory_rid(s_rid[0]), .memory_rdata(s_rdata[0]),
        .memory_rresp(s_rresp[0]), .memory_rlast(s_rlast[0]),

        .peripheral_awvalid(p_awvalid), .peripheral_awready(p_awready),
        .peripheral_awid(p_awid), .peripheral_awaddr(p_awaddr),
        .peripheral_wvalid(p_wvalid), .peripheral_wready(p_wready),
        .peripheral_wdata(p_wdata), .peripheral_wstrb(p_wstrb), .peripheral_wlast(p_wlast),
        .peripheral_bvalid(p_bvalid), .peripheral_bready(p_bready),
        .peripheral_bid(p_bid), .peripheral_bresp(p_bresp),
        .peripheral_arvalid(p_arvalid), .peripheral_arready(p_arready),
        .peripheral_arid(p_arid), .peripheral_araddr(p_araddr), .peripheral_arlen(p_arlen),
        .peripheral_rvalid(p_rvalid), .peripheral_rready(p_rready), .peripheral_rid(p_rid),
        .peripheral_rdata(p_rdata), .peripheral_rresp(p_rresp), .peripheral_rlast(p_rlast)
    );

    // Peripheral bridge: single-beat accesses of up to 32 bits to a register bus.
    // Longer read bursts are answered with SLVERR.
    typedef enum logic [2:0] {P_IDLE, P_W, P_ACC, P_B, P_R} pstate_t;
    pstate_t ps;
    logic        p_write;
    logic [1:0]  p_id;
    logic [30:0] p_addr;
    logic [7:0]  p_beats;
    logic [31:0] reg_wdata;
    logic [31:0] gpu_rdata, npu_rdata;
    logic [63:0] rdata_q;

    wire access = (ps == P_ACC);
    wire is_io  = p_addr[30:16] == 15'h1000;
    wire is_gpu = p_addr[30:24] == 7'h30;
    wire is_npu = p_addr[30:24] == 7'h50;

    assign p_awready = (ps == P_IDLE);
    assign p_arready = (ps == P_IDLE) && !p_awvalid;
    assign p_wready  = (ps == P_W);
    assign p_bvalid  = (ps == P_B);
    assign p_rvalid  = (ps == P_R);
    assign p_bid     = p_id;
    assign p_rid     = p_id;
    assign p_bresp   = 2'b00;
    assign p_rresp   = (p_arlen_q != 0) ? 2'b10 : 2'b00;
    assign p_rlast   = (p_beats == 0);
    assign p_rdata   = rdata_q;
    logic [7:0] p_arlen_q;

    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            ps        <= P_IDLE;
            p_arlen_q <= '0;
        end else begin
            case (ps)
                P_IDLE: if (p_awvalid) begin
                    p_write   <= 1'b1;
                    p_id      <= p_awid;
                    p_addr    <= p_awaddr;
                    p_arlen_q <= '0;
                    ps        <= P_W;
                end else if (p_arvalid) begin
                    p_write   <= 1'b0;
                    p_id      <= p_arid;
                    p_addr    <= p_araddr;
                    p_arlen_q <= p_arlen;
                    p_beats   <= p_arlen;
                    ps        <= P_ACC;
                end
                P_W: if (p_wvalid) begin
                    reg_wdata <= p_addr[2] ? p_wdata[63:32] : p_wdata[31:0];
                    if (p_wlast) ps <= P_ACC;
                end
                P_ACC: begin
                    rdata_q <= {2{is_gpu ? gpu_rdata : is_npu ? npu_rdata : 32'b0}};
                    ps      <= p_write ? P_B : P_R;
                end
                P_B: if (p_bready) ps <= P_IDLE;
                P_R: if (p_rready) begin
                    if (p_beats == 0) ps <= P_IDLE;
                    else p_beats <= p_beats - 1'b1;
                end
                default: ps <= P_IDLE;
            endcase
        end
    end

    assign io_we    = access && p_write && is_io;
    assign io_addr  = p_addr[15:0];
    assign io_wdata = reg_wdata;

    logic [31:0]  g_awaddr, g_araddr, g_wstrb, n_awaddr, n_araddr;
    logic [255:0] g_wdata, n_wdata;
    logic [7:0]   n_awlen, n_arlen;
    logic         g_awvalid, g_wvalid, g_bready, g_arvalid, g_rready;
    logic         n_awvalid, n_wvalid, n_wlast, n_bready, n_arvalid, n_rready;

    wattstone_gpu_mmio u_gpu (
        .clk(clk), .rst_n(rst_n), .sel(access && is_gpu), .we(p_write),
        .addr(p_addr[15:0]), .wdata(reg_wdata), .rdata(gpu_rdata),
        .m_awaddr(g_awaddr), .m_awvalid(g_awvalid), .m_awready(s_awready[1]),
        .m_wdata(g_wdata), .m_wstrb(g_wstrb), .m_wvalid(g_wvalid), .m_wready(s_wready[1]),
        .m_bresp(s_bresp[1]), .m_bvalid(s_bvalid[1]), .m_bready(g_bready),
        .m_araddr(g_araddr), .m_arvalid(g_arvalid), .m_arready(s_arready[1]),
        .m_rdata(s_rdata[1]), .m_rresp(s_rresp[1]), .m_rvalid(s_rvalid[1]), .m_rready(g_rready)
    );

    wattstone_npu u_npu (
        .clk(clk), .rst_n(rst_n), .sel(access && is_npu), .we(p_write),
        .addr(p_addr[15:0]), .wdata(reg_wdata), .rdata(npu_rdata),
        .m_awaddr(n_awaddr), .m_awlen(n_awlen), .m_awvalid(n_awvalid), .m_awready(s_awready[2]),
        .m_wdata(n_wdata), .m_wlast(n_wlast), .m_wvalid(n_wvalid), .m_wready(s_wready[2]),
        .m_bresp(s_bresp[2]), .m_bvalid(s_bvalid[2]), .m_bready(n_bready),
        .m_araddr(n_araddr), .m_arlen(n_arlen), .m_arvalid(n_arvalid), .m_arready(s_arready[2]),
        .m_rdata(s_rdata[2]), .m_rresp(s_rresp[2]), .m_rlast(s_rlast[2]),
        .m_rvalid(s_rvalid[2]), .m_rready(n_rready)
    );

    always_comb begin
        s_awid = '0; s_awaddr = '0; s_awlen = '0; s_awsize = '0; s_awburst = '0; s_awvalid = '0;
        s_wdata = '0; s_wstrb = '0; s_wlast = '0; s_wvalid = '0; s_bready = '0;
        s_arid = '0; s_araddr = '0; s_arlen = '0; s_arsize = '0; s_arburst = '0; s_arvalid = '0;
        s_rready = '0;

        s_awid[0] = c_awid;       s_awaddr[0] = c_awaddr;     s_awlen[0] = c_awlen;
        s_awsize[0] = c_awsize;   s_awburst[0] = c_awburst;   s_awvalid[0] = c_awvalid;
        s_wdata[0] = c_wdata;     s_wstrb[0] = c_wstrb;       s_wlast[0] = c_wlast;
        s_wvalid[0] = c_wvalid;   s_bready[0] = c_bready;
        s_arid[0] = c_arid;       s_araddr[0] = c_araddr;     s_arlen[0] = c_arlen;
        s_arsize[0] = c_arsize;   s_arburst[0] = c_arburst;   s_arvalid[0] = c_arvalid;
        s_rready[0] = c_rready;

        s_awid[1] = IDW'(1);      s_awaddr[1] = AW'(g_awaddr);
        s_awsize[1] = 3'd5;       s_awburst[1] = 2'b01;       s_awvalid[1] = g_awvalid;
        s_wdata[1] = g_wdata;     s_wstrb[1] = g_wstrb;       s_wlast[1] = 1'b1;
        s_wvalid[1] = g_wvalid;   s_bready[1] = g_bready;
        s_arid[1] = IDW'(1);      s_araddr[1] = AW'(g_araddr);
        s_arsize[1] = 3'd5;       s_arburst[1] = 2'b01;       s_arvalid[1] = g_arvalid;
        s_rready[1] = g_rready;

        s_awid[2] = IDW'(2);      s_awaddr[2] = AW'(n_awaddr); s_awlen[2] = n_awlen;
        s_awsize[2] = 3'd5;       s_awburst[2] = 2'b01;       s_awvalid[2] = n_awvalid;
        s_wdata[2] = n_wdata;     s_wstrb[2] = '1;            s_wlast[2] = n_wlast;
        s_wvalid[2] = n_wvalid;   s_bready[2] = n_bready;
        s_arid[2] = IDW'(2);      s_araddr[2] = AW'(n_araddr); s_arlen[2] = n_arlen;
        s_arsize[2] = 3'd5;       s_arburst[2] = 2'b01;       s_arvalid[2] = n_arvalid;
        s_rready[2] = n_rready;
    end

    wattstone_uncore #(.ADDR_WIDTH(AW), .ID_WIDTH(IDW), .SETS(SETS), .WAYS(WAYS)) u_uncore (
        .clk(clk), .rst_n(rst_n),
        .s_awid, .s_awaddr, .s_awlen, .s_awsize, .s_awburst, .s_awvalid, .s_awready,
        .s_wdata, .s_wstrb, .s_wlast, .s_wvalid, .s_wready,
        .s_bid, .s_bresp, .s_bvalid, .s_bready,
        .s_arid, .s_araddr, .s_arlen, .s_arsize, .s_arburst, .s_arvalid, .s_arready,
        .s_rid, .s_rdata, .s_rresp, .s_rlast, .s_rvalid, .s_rready,
        .ddr_awid(), .ddr_awaddr, .ddr_awlen(), .ddr_awsize(), .ddr_awburst(),
        .ddr_awvalid, .ddr_awready,
        .ddr_wdata, .ddr_wstrb, .ddr_wlast(), .ddr_wvalid, .ddr_wready,
        .ddr_bid('0), .ddr_bresp(2'b00), .ddr_bvalid, .ddr_bready,
        .ddr_arid(), .ddr_araddr, .ddr_arlen(), .ddr_arsize(), .ddr_arburst(),
        .ddr_arvalid, .ddr_arready,
        .ddr_rid('0), .ddr_rdata, .ddr_rresp(2'b00), .ddr_rlast(1'b1), .ddr_rvalid, .ddr_rready
    );
endmodule
