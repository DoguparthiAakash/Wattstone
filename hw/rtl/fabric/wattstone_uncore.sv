`timescale 1ns / 1ps

// Wattstone uncore: N requesters -> arbiter -> system level cache -> DDR.
// Compute IP (CPU, GPU, TPU, NPU) attaches to the s_* ports.
module wattstone_uncore #(
    parameter N          = 4,
    parameter DATA_WIDTH = 256,
    parameter ADDR_WIDTH = 32,
    parameter ID_WIDTH   = 4,
    parameter SETS       = 256,
    parameter WAYS       = 4
)(
    input  logic clk,
    input  logic rst_n,
    input  logic [N-1:0][ID_WIDTH-1:0] s_awid,
    input  logic [N-1:0][ADDR_WIDTH-1:0] s_awaddr,
    input  logic [N-1:0][7:0] s_awlen,
    input  logic [N-1:0][2:0] s_awsize,
    input  logic [N-1:0][1:0] s_awburst,
    input  logic [N-1:0] s_awvalid,
    output logic [N-1:0] s_awready,
    input  logic [N-1:0][DATA_WIDTH-1:0] s_wdata,
    input  logic [N-1:0][DATA_WIDTH/8-1:0] s_wstrb,
    input  logic [N-1:0] s_wlast,
    input  logic [N-1:0] s_wvalid,
    output logic [N-1:0] s_wready,
    output logic [N-1:0][ID_WIDTH-1:0] s_bid,
    output logic [N-1:0][1:0] s_bresp,
    output logic [N-1:0] s_bvalid,
    input  logic [N-1:0] s_bready,
    input  logic [N-1:0][ID_WIDTH-1:0] s_arid,
    input  logic [N-1:0][ADDR_WIDTH-1:0] s_araddr,
    input  logic [N-1:0][7:0] s_arlen,
    input  logic [N-1:0][2:0] s_arsize,
    input  logic [N-1:0][1:0] s_arburst,
    input  logic [N-1:0] s_arvalid,
    output logic [N-1:0] s_arready,
    output logic [N-1:0][ID_WIDTH-1:0] s_rid,
    output logic [N-1:0][DATA_WIDTH-1:0] s_rdata,
    output logic [N-1:0][1:0] s_rresp,
    output logic [N-1:0] s_rlast,
    output logic [N-1:0] s_rvalid,
    input  logic [N-1:0] s_rready,
    output logic [ID_WIDTH-1:0] ddr_awid,
    output logic [ADDR_WIDTH-1:0] ddr_awaddr,
    output logic [7:0] ddr_awlen,
    output logic [2:0] ddr_awsize,
    output logic [1:0] ddr_awburst,
    output logic  ddr_awvalid,
    input  logic  ddr_awready,
    output logic [DATA_WIDTH-1:0] ddr_wdata,
    output logic [DATA_WIDTH/8-1:0] ddr_wstrb,
    output logic  ddr_wlast,
    output logic  ddr_wvalid,
    input  logic  ddr_wready,
    input  logic [ID_WIDTH-1:0] ddr_bid,
    input  logic [1:0] ddr_bresp,
    input  logic  ddr_bvalid,
    output logic  ddr_bready,
    output logic [ID_WIDTH-1:0] ddr_arid,
    output logic [ADDR_WIDTH-1:0] ddr_araddr,
    output logic [7:0] ddr_arlen,
    output logic [2:0] ddr_arsize,
    output logic [1:0] ddr_arburst,
    output logic  ddr_arvalid,
    input  logic  ddr_arready,
    input  logic [ID_WIDTH-1:0] ddr_rid,
    input  logic [DATA_WIDTH-1:0] ddr_rdata,
    input  logic [1:0] ddr_rresp,
    input  logic  ddr_rlast,
    input  logic  ddr_rvalid,
    output logic  ddr_rready
);
    logic [ID_WIDTH-1:0] c_awid;
    logic [ADDR_WIDTH-1:0] c_awaddr;
    logic [7:0] c_awlen;
    logic [2:0] c_awsize;
    logic [1:0] c_awburst;
    logic  c_awvalid;
    logic  c_awready;
    logic [DATA_WIDTH-1:0] c_wdata;
    logic [DATA_WIDTH/8-1:0] c_wstrb;
    logic  c_wlast;
    logic  c_wvalid;
    logic  c_wready;
    logic [ID_WIDTH-1:0] c_bid;
    logic [1:0] c_bresp;
    logic  c_bvalid;
    logic  c_bready;
    logic [ID_WIDTH-1:0] c_arid;
    logic [ADDR_WIDTH-1:0] c_araddr;
    logic [7:0] c_arlen;
    logic [2:0] c_arsize;
    logic [1:0] c_arburst;
    logic  c_arvalid;
    logic  c_arready;
    logic [ID_WIDTH-1:0] c_rid;
    logic [DATA_WIDTH-1:0] c_rdata;
    logic [1:0] c_rresp;
    logic  c_rlast;
    logic  c_rvalid;
    logic  c_rready;

    wattstone_axi_arbiter #(
        .N(N), .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)
    ) u_arbiter (
        .clk(clk), .rst_n(rst_n),
        .s_awid(s_awid),
        .s_awaddr(s_awaddr),
        .s_awlen(s_awlen),
        .s_awsize(s_awsize),
        .s_awburst(s_awburst),
        .s_awvalid(s_awvalid),
        .s_awready(s_awready),
        .s_wdata(s_wdata),
        .s_wstrb(s_wstrb),
        .s_wlast(s_wlast),
        .s_wvalid(s_wvalid),
        .s_wready(s_wready),
        .s_bid(s_bid),
        .s_bresp(s_bresp),
        .s_bvalid(s_bvalid),
        .s_bready(s_bready),
        .s_arid(s_arid),
        .s_araddr(s_araddr),
        .s_arlen(s_arlen),
        .s_arsize(s_arsize),
        .s_arburst(s_arburst),
        .s_arvalid(s_arvalid),
        .s_arready(s_arready),
        .s_rid(s_rid),
        .s_rdata(s_rdata),
        .s_rresp(s_rresp),
        .s_rlast(s_rlast),
        .s_rvalid(s_rvalid),
        .s_rready(s_rready),
        .m_awid(c_awid),
        .m_awaddr(c_awaddr),
        .m_awlen(c_awlen),
        .m_awsize(c_awsize),
        .m_awburst(c_awburst),
        .m_awvalid(c_awvalid),
        .m_awready(c_awready),
        .m_wdata(c_wdata),
        .m_wstrb(c_wstrb),
        .m_wlast(c_wlast),
        .m_wvalid(c_wvalid),
        .m_wready(c_wready),
        .m_bid(c_bid),
        .m_bresp(c_bresp),
        .m_bvalid(c_bvalid),
        .m_bready(c_bready),
        .m_arid(c_arid),
        .m_araddr(c_araddr),
        .m_arlen(c_arlen),
        .m_arsize(c_arsize),
        .m_arburst(c_arburst),
        .m_arvalid(c_arvalid),
        .m_arready(c_arready),
        .m_rid(c_rid),
        .m_rdata(c_rdata),
        .m_rresp(c_rresp),
        .m_rlast(c_rlast),
        .m_rvalid(c_rvalid),
        .m_rready(c_rready)
    );

    system_level_cache #(
        .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH),
        .SETS(SETS), .WAYS(WAYS)
    ) u_slc (
        .clk(clk), .rst_n(rst_n),
        .s_axi_awid(c_awid),
        .s_axi_awaddr(c_awaddr),
        .s_axi_awlen(c_awlen),
        .s_axi_awsize(c_awsize),
        .s_axi_awburst(c_awburst),
        .s_axi_awvalid(c_awvalid),
        .s_axi_awready(c_awready),
        .s_axi_wdata(c_wdata),
        .s_axi_wstrb(c_wstrb),
        .s_axi_wlast(c_wlast),
        .s_axi_wvalid(c_wvalid),
        .s_axi_wready(c_wready),
        .s_axi_bid(c_bid),
        .s_axi_bresp(c_bresp),
        .s_axi_bvalid(c_bvalid),
        .s_axi_bready(c_bready),
        .s_axi_arid(c_arid),
        .s_axi_araddr(c_araddr),
        .s_axi_arlen(c_arlen),
        .s_axi_arsize(c_arsize),
        .s_axi_arburst(c_arburst),
        .s_axi_arvalid(c_arvalid),
        .s_axi_arready(c_arready),
        .s_axi_rid(c_rid),
        .s_axi_rdata(c_rdata),
        .s_axi_rresp(c_rresp),
        .s_axi_rlast(c_rlast),
        .s_axi_rvalid(c_rvalid),
        .s_axi_rready(c_rready),
        .m_axi_awid(ddr_awid),
        .m_axi_awaddr(ddr_awaddr),
        .m_axi_awlen(ddr_awlen),
        .m_axi_awsize(ddr_awsize),
        .m_axi_awburst(ddr_awburst),
        .m_axi_awvalid(ddr_awvalid),
        .m_axi_awready(ddr_awready),
        .m_axi_wdata(ddr_wdata),
        .m_axi_wstrb(ddr_wstrb),
        .m_axi_wlast(ddr_wlast),
        .m_axi_wvalid(ddr_wvalid),
        .m_axi_wready(ddr_wready),
        .m_axi_bid(ddr_bid),
        .m_axi_bresp(ddr_bresp),
        .m_axi_bvalid(ddr_bvalid),
        .m_axi_bready(ddr_bready),
        .m_axi_arid(ddr_arid),
        .m_axi_araddr(ddr_araddr),
        .m_axi_arlen(ddr_arlen),
        .m_axi_arsize(ddr_arsize),
        .m_axi_arburst(ddr_arburst),
        .m_axi_arvalid(ddr_arvalid),
        .m_axi_arready(ddr_arready),
        .m_axi_rid(ddr_rid),
        .m_axi_rdata(ddr_rdata),
        .m_axi_rresp(ddr_rresp),
        .m_axi_rlast(ddr_rlast),
        .m_axi_rvalid(ddr_rvalid),
        .m_axi_rready(ddr_rready)
    );
endmodule
