`timescale 1ns / 1ps

// N-master to 1-slave AXI4 arbiter.
// One transaction (read or write) is in flight at a time, selected round-robin,
// so responses never need ID-based routing. Simple and correct, not fast.
module wattstone_axi_arbiter #(
    parameter N          = 4,
    parameter DATA_WIDTH = 256,
    parameter ADDR_WIDTH = 32,
    parameter ID_WIDTH   = 4
)(
    input  logic clk,
    input  logic rst_n,

    // Requesters (index 0 = CPU, 1 = GPU, 2 = TPU, 3 = NPU)
    input  logic [N-1:0][ID_WIDTH-1:0]     s_awid,
    input  logic [N-1:0][ADDR_WIDTH-1:0]   s_awaddr,
    input  logic [N-1:0][7:0]              s_awlen,
    input  logic [N-1:0][2:0]              s_awsize,
    input  logic [N-1:0][1:0]              s_awburst,
    input  logic [N-1:0]                   s_awvalid,
    output logic [N-1:0]                   s_awready,
    input  logic [N-1:0][DATA_WIDTH-1:0]   s_wdata,
    input  logic [N-1:0][DATA_WIDTH/8-1:0] s_wstrb,
    input  logic [N-1:0]                   s_wlast,
    input  logic [N-1:0]                   s_wvalid,
    output logic [N-1:0]                   s_wready,
    output logic [N-1:0][ID_WIDTH-1:0]     s_bid,
    output logic [N-1:0][1:0]              s_bresp,
    output logic [N-1:0]                   s_bvalid,
    input  logic [N-1:0]                   s_bready,
    input  logic [N-1:0][ID_WIDTH-1:0]     s_arid,
    input  logic [N-1:0][ADDR_WIDTH-1:0]   s_araddr,
    input  logic [N-1:0][7:0]              s_arlen,
    input  logic [N-1:0][2:0]              s_arsize,
    input  logic [N-1:0][1:0]              s_arburst,
    input  logic [N-1:0]                   s_arvalid,
    output logic [N-1:0]                   s_arready,
    output logic [N-1:0][ID_WIDTH-1:0]     s_rid,
    output logic [N-1:0][DATA_WIDTH-1:0]   s_rdata,
    output logic [N-1:0][1:0]              s_rresp,
    output logic [N-1:0]                   s_rlast,
    output logic [N-1:0]                   s_rvalid,
    input  logic [N-1:0]                   s_rready,

    // Shared downstream port
    output logic [ID_WIDTH-1:0]     m_awid,
    output logic [ADDR_WIDTH-1:0]   m_awaddr,
    output logic [7:0]              m_awlen,
    output logic [2:0]              m_awsize,
    output logic [1:0]              m_awburst,
    output logic                    m_awvalid,
    input  logic                    m_awready,
    output logic [DATA_WIDTH-1:0]   m_wdata,
    output logic [DATA_WIDTH/8-1:0] m_wstrb,
    output logic                    m_wlast,
    output logic                    m_wvalid,
    input  logic                    m_wready,
    input  logic [ID_WIDTH-1:0]     m_bid,
    input  logic [1:0]              m_bresp,
    input  logic                    m_bvalid,
    output logic                    m_bready,
    output logic [ID_WIDTH-1:0]     m_arid,
    output logic [ADDR_WIDTH-1:0]   m_araddr,
    output logic [7:0]              m_arlen,
    output logic [2:0]              m_arsize,
    output logic [1:0]              m_arburst,
    output logic                    m_arvalid,
    input  logic                    m_arready,
    input  logic [ID_WIDTH-1:0]     m_rid,
    input  logic [DATA_WIDTH-1:0]   m_rdata,
    input  logic [1:0]              m_rresp,
    input  logic                    m_rlast,
    input  logic                    m_rvalid,
    output logic                    m_rready
);
    localparam IDX = (N > 1) ? $clog2(N) : 1;
    typedef enum logic [1:0] {IDLE, WRITE, READ} state_t;

    state_t         state;
    logic [IDX-1:0] owner, last, pick;
    logic           found, addr_done, data_done;

    // Round-robin: first requester after the previous owner.
    always_comb begin
        found = 1'b0;
        pick  = '0;
        for (int i = 1; i <= N; i++) begin
            int c;
            c = (int'(last) + i) % N;
            if (!found && (s_awvalid[c] || s_arvalid[c])) begin
                found = 1'b1;
                pick  = IDX'(c);
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= IDLE;
            owner     <= '0;
            last      <= IDX'(N - 1);
            addr_done <= 1'b0;
            data_done <= 1'b0;
        end else begin
            case (state)
                IDLE: if (found) begin
                    owner     <= pick;
                    last      <= pick;
                    addr_done <= 1'b0;
                    data_done <= 1'b0;
                    state     <= s_awvalid[pick] ? WRITE : READ;
                end
                WRITE: begin
                    if (m_awvalid && m_awready)           addr_done <= 1'b1;
                    if (m_wvalid && m_wready && m_wlast)  data_done <= 1'b1;
                    if (m_bvalid && m_bready)             state     <= IDLE;
                end
                READ: begin
                    if (m_arvalid && m_arready)           addr_done <= 1'b1;
                    if (m_rvalid && m_rready && m_rlast)  state     <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end

    assign m_awid    = s_awid[owner];
    assign m_awaddr  = s_awaddr[owner];
    assign m_awlen   = s_awlen[owner];
    assign m_awsize  = s_awsize[owner];
    assign m_awburst = s_awburst[owner];
    assign m_awvalid = (state == WRITE) && !addr_done && s_awvalid[owner];
    assign m_wdata   = s_wdata[owner];
    assign m_wstrb   = s_wstrb[owner];
    assign m_wlast   = s_wlast[owner];
    assign m_wvalid  = (state == WRITE) && !data_done && s_wvalid[owner];
    assign m_bready  = (state == WRITE) && s_bready[owner];
    assign m_arid    = s_arid[owner];
    assign m_araddr  = s_araddr[owner];
    assign m_arlen   = s_arlen[owner];
    assign m_arsize  = s_arsize[owner];
    assign m_arburst = s_arburst[owner];
    assign m_arvalid = (state == READ) && !addr_done && s_arvalid[owner];
    assign m_rready  = (state == READ) && s_rready[owner];

    always_comb begin
        for (int i = 0; i < N; i++) begin
            logic mine;
            mine         = (owner == IDX'(i));
            s_awready[i] = mine && (state == WRITE) && !addr_done && m_awready;
            s_wready[i]  = mine && (state == WRITE) && !data_done && m_wready;
            s_bvalid[i]  = mine && (state == WRITE) && m_bvalid;
            s_arready[i] = mine && (state == READ) && !addr_done && m_arready;
            s_rvalid[i]  = mine && (state == READ) && m_rvalid;
            s_bid[i]     = m_bid;
            s_bresp[i]   = m_bresp;
            s_rid[i]     = m_rid;
            s_rdata[i]   = m_rdata;
            s_rresp[i]   = m_rresp;
            s_rlast[i]   = m_rlast;
        end
    end
endmodule
