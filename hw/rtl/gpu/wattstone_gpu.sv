// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Nux-Lang
`timescale 1ns / 1ps

// Wattstone's GPU: a small SIMT processor. A job is a number of threads, run
// as blocks of four that share one program counter. Each thread has sixteen
// 8-bit registers, of which r13 (block number), r14 (block size) and r15
// (thread within the block) are fixed.
//
// Instructions are 16 bits: opcode [15:12], rd [11:8], rs [7:4], rt [3:0].
//   0 NOP
//   1 BR    if any flag in [11:9] is set, continue at [7:0]
//   2 CMP   flags from the block's first thread: {rs != rt, rs == rt, 0}
//   3 ADD   4 SUB   5 MUL   6 DIV (by zero gives 255)
//   7 LDR   rd = data[rs]
//   8 STR   data[rs] = rt
//   9 CONST rd = [7:0]
//  15 RET   the block is finished
//
// Data addresses are 8 bits, offsets into shared memory from data_base, and
// are reached through a single-beat 256-bit AXI4 master, one thread at a time.
module wattstone_gpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        abort,      // give up the job and clear done and error
    input  logic        start,      // one cycle
    input  logic [7:0]  threads,
    input  logic [31:0] data_base,
    output logic        done,
    output logic        error,

    // Program memory; data arrives the cycle after the address
    output logic [7:0]  pc,
    input  logic [15:0] instruction,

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
    localparam LANES = 4;

    typedef enum logic [3:0] {IDLE, BLOCK, FETCH, EXEC, LANE, AR, R, AW, W, B} state_t;
    state_t state;

    logic [7:0] regs [LANES][13];
    logic [7:0] block;
    logic [1:0] lane;
    logic [2:0] nzp;
    logic       stop;        // an abort arrived during a memory transaction
    logic [31:0] address;
    logic [7:0]  store;

    wire [3:0] op = instruction[15:12];
    wire [3:0] rd = instruction[11:8];
    wire [3:0] rs = instruction[7:4];
    wire [3:0] rt = instruction[3:0];

    logic [7:0] threads_q;
    wire [9:0] first     = {block, 2'b00};                 // block's first thread
    wire [9:0] remaining = {2'b0, threads_q} - first;
    wire [LANES-1:0] active = {remaining > 3, remaining > 2, remaining > 1, 1'b1};
    wire       last_lane  = lane == 2'd3 || !active[lane + 2'd1];
    wire       last_block = remaining <= LANES;

    // Operands of every lane, and the arithmetic result.
    logic [7:0] x [LANES];
    logic [7:0] y [LANES];
    logic [7:0] result [LANES];

    function automatic logic [7:0] read_reg(input logic [3:0] n, input logic [1:0] l,
                                            input logic [7:0] stored);
        case (n)
            4'd13:   read_reg = block;
            4'd14:   read_reg = 8'(LANES);
            4'd15:   read_reg = {6'b0, l};
            default: read_reg = stored;
        endcase
    endfunction

    always_comb begin
        for (int l = 0; l < LANES; l++) begin
            x[l] = read_reg(rs, 2'(l), rs < 4'd13 ? regs[l][rs] : 8'd0);
            y[l] = read_reg(rt, 2'(l), rt < 4'd13 ? regs[l][rt] : 8'd0);
            case (op)
                4'd3:    result[l] = x[l] + y[l];
                4'd4:    result[l] = x[l] - y[l];
                4'd5:    result[l] = x[l] * y[l];
                4'd6:    result[l] = y[l] == 0 ? 8'hFF : x[l] / y[l];
                default: result[l] = instruction[7:0];
            endcase
        end
    end

    wire writes_result = op == 4'd3 || op == 4'd4 || op == 4'd5 || op == 4'd6 || op == 4'd9;
    wire in_memory = state == AR || state == R || state == AW || state == W || state == B;
    wire loaded = state == R && m_rvalid;
    wire stored_ok = state == B && m_bvalid;

    // Register file. A new block starts from zeroed registers.
    always_ff @(posedge clk) begin
        if (state == BLOCK) begin
            for (int l = 0; l < LANES; l++)
                for (int r = 0; r < 13; r++) regs[l][r] <= 8'd0;
        end else if (state == EXEC && writes_result && rd < 4'd13) begin
            for (int l = 0; l < LANES; l++)
                if (active[l]) regs[l][rd] <= result[l];
        end else if (loaded && rd < 4'd13) begin
            regs[lane][rd] <= m_rresp[1] ? 8'd0 : m_rdata[8*address[4:0] +: 8];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            {done, error, stop} <= '0;
            {pc, block, lane, nzp, threads_q, address, store} <= '0;
        end else begin
            case (state)
                IDLE: if (start) begin
                    done      <= threads == 0;
                    error     <= 1'b0;
                    threads_q <= threads;
                    block     <= 8'd0;
                    if (threads != 0) state <= BLOCK;
                end
                BLOCK: begin
                    pc    <= 8'd0;
                    nzp   <= 3'd0;
                    state <= FETCH;
                end
                FETCH: state <= EXEC;
                EXEC: begin
                    lane <= 2'd0;
                    if (op == 4'd7 || op == 4'd8) begin
                        state <= LANE;
                    end else if (op == 4'd15) begin
                        if (last_block) begin
                            done  <= 1'b1;
                            state <= IDLE;
                        end else begin
                            block <= block + 1'b1;
                            state <= BLOCK;
                        end
                    end else begin
                        if (op == 4'd2) nzp <= {x[0] != y[0], x[0] == y[0], 1'b0};
                        pc    <= (op == 4'd1 && (nzp & instruction[11:9]) != 0) ? instruction[7:0]
                                                                                : pc + 1'b1;
                        state <= FETCH;
                    end
                end
                LANE: begin
                    address <= data_base + 32'(x[lane]);
                    store   <= y[lane];
                    state   <= op == 4'd8 ? AW : AR;
                end
                AR: if (m_arready) state <= R;
                AW: if (m_awready) state <= W;
                W:  if (m_wready)  state <= B;
                R, B: if (loaded || stored_ok) begin
                    if (state == R ? m_rresp[1] : m_bresp[1]) error <= 1'b1;
                    if (last_lane) begin
                        pc    <= pc + 1'b1;
                        state <= FETCH;
                    end else begin
                        lane  <= lane + 1'b1;
                        state <= LANE;
                    end
                end
                default: state <= IDLE;
            endcase

            // An abort waits for a transaction already on the bus to finish.
            if (abort) begin
                done  <= 1'b0;
                error <= 1'b0;
                if (in_memory) stop <= 1'b1;
                else state <= IDLE;
            end
            if ((stop || abort) && (loaded || stored_ok)) begin
                done  <= 1'b0;
                error <= 1'b0;
                stop  <= 1'b0;
                state <= IDLE;
            end
        end
    end

    assign m_araddr  = {address[31:5], 5'b0};
    assign m_awaddr  = {address[31:5], 5'b0};
    assign m_arvalid = state == AR;
    assign m_rready  = state == R;
    assign m_awvalid = state == AW;
    assign m_wdata   = {32{store}};
    assign m_wstrb   = 32'b1 << address[4:0];
    assign m_wvalid  = state == W;
    assign m_bready  = state == B;
endmodule
