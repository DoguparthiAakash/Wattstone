`timescale 1ns / 1ps

// CPU cluster: one Wattcore with its caches, and the bridge that turns its
// 64-bit bus into a memory port (DRAM) and a register bus (everything else).
module wattstone_cpu_cluster #(
    parameter bit ICACHE = 1,
    parameter bit DCACHE = 1,
    parameter bit FASTFETCH = 1
)(
    input  logic        clk,
    input  logic        rst_n,

    // Time and interrupts
    input  logic [63:0] mtime,
    input  logic        irq_soft,
    input  logic        irq_timer,
    input  logic        irq_ext,
    input  logic        irq_ext_s,
    input  logic        dma_write,   // an accelerator is writing memory

    // Register bus: held until p_ready
    output logic        p_valid,
    output logic [63:0] p_addr,
    output logic [63:0] p_wdata,
    output logic [7:0]  p_wstrb,
    input  logic        p_ready,
    input  logic [63:0] p_rdata,

    // Memory port: single-beat 256-bit AXI4
    output logic [31:0]  m_awaddr,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [255:0] m_wdata,
    output logic [31:0]  m_wstrb,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic         m_bvalid,
    output logic         m_bready,
    output logic [31:0]  m_araddr,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [255:0] m_rdata,
    input  logic         m_rvalid,
    output logic         m_rready
);
    logic        mem_valid, mem_ready;
    logic [63:0] mem_addr, mem_wdata, mem_rdata;
    logic [7:0]  mem_wstrb;

    wattcore #(.ICACHE(ICACHE), .DCACHE(DCACHE), .FASTFETCH(FASTFETCH)) u_core (
        .clk, .rst_n, .mtime, .irq_soft, .irq_timer, .irq_ext, .irq_ext_s, .dma_write,
        .mem_valid, .mem_ready, .mem_addr, .mem_wdata, .mem_wstrb, .mem_rdata
    );

    wire is_dram = mem_addr[31] && mem_addr[63:32] == 0;
    wire is_wr   = mem_wstrb != 8'b0;

    assign p_valid = mem_valid && !is_dram;
    assign p_addr  = mem_addr;
    assign p_wdata = mem_wdata;
    assign p_wstrb = mem_wstrb;

    // 64-bit CPU accesses become single-beat 256-bit AXI transfers.
    typedef enum logic [1:0] {B_IDLE, B_ADDR, B_DATA, B_RESP} bstate_t;
    bstate_t bs;
    wire [1:0] lane = mem_addr[4:3];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) bs <= B_IDLE;
        else case (bs)
            B_IDLE: if (mem_valid && is_dram) bs <= B_ADDR;
            B_ADDR: if (is_wr ? m_awready : m_arready) bs <= is_wr ? B_DATA : B_RESP;
            B_DATA: if (m_wready) bs <= B_RESP;
            B_RESP: if (is_wr ? m_bvalid : m_rvalid) bs <= B_IDLE;
        endcase
    end

    wire dram_ready = (bs == B_RESP) && (is_wr ? m_bvalid : m_rvalid);
    assign mem_ready = p_ready || dram_ready;
    assign mem_rdata = p_ready ? p_rdata : m_rdata[64*lane +: 64];

    assign m_awaddr  = {mem_addr[31:5], 5'b0};
    assign m_awvalid = (bs == B_ADDR) && is_wr;
    assign m_wdata   = {4{mem_wdata}};
    assign m_wstrb   = 32'(mem_wstrb) << (8 * lane);
    assign m_wvalid  = (bs == B_DATA);
    assign m_bready  = (bs == B_RESP) && is_wr;
    assign m_araddr  = {mem_addr[31:5], 5'b0};
    assign m_arvalid = (bs == B_ADDR) && !is_wr;
    assign m_rready  = (bs == B_RESP) && !is_wr;
endmodule
