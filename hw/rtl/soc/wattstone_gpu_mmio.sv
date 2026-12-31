`timescale 1ns / 1ps

// Puts the tiny-gpu behind 32-bit memory-mapped registers.
//   0x0000 CTRL    bit0 = start, bit1 = hold in reset
//   0x0004 STATUS  bit0 = done, bit1 = memory error
//   0x0008 THREADS number of threads in the job
//   0x000C DATA_BASE shared-memory address of GPU data address 0
//   0x0018 ACK     write 1 to mask the level interrupt; start unmasks
//   0x1000 program memory, one 16-bit instruction per word
// GPU loads and stores go to shared memory through an AXI4 master port.
module wattstone_gpu_mmio (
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
    logic [31:0] data_base, req_addr;
    logic [7:0]  req_byte;
    logic [1:0]  chan;
    logic        mem_error;
    logic        start, soft_reset, done, dcr_we;
    logic        ack;          // interrupt acknowledged: masks the level line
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
        if (sel && we && addr[15:12] == 4'h1) prog[addr[9:2]] <= wdata[15:0];
    end

    // Serve the GPU's four data channels one at a time.
    typedef enum logic [2:0] {M_IDLE, M_AR, M_R, M_AW, M_W, M_B, M_DONE, M_GAP} mstate_t;
    mstate_t ms;

    logic       pick_valid, pick_write;
    logic [1:0] pick;
    always_comb begin
        pick_valid = 1'b0;
        pick_write = 1'b0;
        pick       = '0;
        for (int i = 3; i >= 0; i--) begin
            if (r_valid[i] || w_valid[i]) begin
                pick_valid = 1'b1;
                pick_write = w_valid[i];
                pick       = 2'(i);
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ms        <= M_IDLE;
            mem_error <= 1'b0;
        end else begin
            case (ms)
                M_IDLE: if (pick_valid) begin
                    chan     <= pick;
                    req_addr <= data_base + 32'(pick_write ? w_addr[pick] : r_addr[pick]);
                    req_byte <= w_data[pick];
                    ms       <= pick_write ? M_AW : M_AR;
                end
                M_AR: if (m_arready) ms <= M_R;
                M_R: if (m_rvalid) begin
                    r_data[chan] <= m_rdata[8*req_addr[4:0] +: 8];
                    if (m_rresp[1]) mem_error <= 1'b1;
                    ms <= M_DONE;
                end
                M_AW: if (m_awready) ms <= M_W;
                M_W:  if (m_wready)  ms <= M_B;
                M_B: if (m_bvalid) begin
                    if (m_bresp[1]) mem_error <= 1'b1;
                    ms <= M_DONE;
                end
                M_DONE: ms <= M_GAP;   // ready is high for this one cycle
                M_GAP:  ms <= M_IDLE;  // let the request drop
                default: ms <= M_IDLE;
            endcase
            // A new job clears the error flag.
            if (sel && we && addr == 16'h0000 && wdata[1]) mem_error <= 1'b0;
        end
    end

    // A channel has either a read or a write pending, never both.
    always_comb begin
        r_ready = '0;
        w_ready = '0;
        if (ms == M_DONE) begin
            r_ready[chan] = r_valid[chan];
            w_ready[chan] = w_valid[chan];
        end
    end

    // The interrupt line stays low once a finished job is acknowledged,
    // until the next start re-arms it.  STATUS still reports done.
    assign irq       = done && !ack;
    assign m_araddr  = {req_addr[31:5], 5'b0};
    assign m_awaddr  = {req_addr[31:5], 5'b0};
    assign m_arvalid = (ms == M_AR);
    assign m_rready  = (ms == M_R);
    assign m_awvalid = (ms == M_AW);
    assign m_wdata   = {32{req_byte}};
    assign m_wstrb   = 32'b1 << req_addr[4:0];
    assign m_wvalid  = (ms == M_W);
    assign m_bready  = (ms == M_B);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            start      <= 1'b0;
            soft_reset <= 1'b1;
            dcr_we     <= 1'b0;
            dcr_data   <= '0;
            data_base  <= '0;
            ack        <= 1'b0;
        end else begin
            dcr_we <= 1'b0;
            if (sel && we && addr == 16'h0000) {soft_reset, start} <= wdata[1:0];
            if (sel && we && addr == 16'h000C) data_base <= wdata;
            if (sel && we && addr == 16'h0008) begin
                dcr_we   <= 1'b1;
                dcr_data <= wdata[7:0];
            end
            // Interrupt acknowledge; starting the next job re-arms the line.
            if (sel && we && addr == 16'h0018)      ack <= 1'b1;
            if (sel && we && addr == 16'h0000 && wdata[0]) ack <= 1'b0;
        end
    end

    always_comb begin
        case (addr[15:12])
            4'h1:    rdata = {16'b0, prog[addr[9:2]]};
            default: rdata = (addr == 16'h0004) ? {30'b0, mem_error, done} : 32'b0;
        endcase
    end
endmodule
