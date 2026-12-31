`timescale 1ns / 1ps

// Small INT8 matrix-multiply engine: C = A x B, all 8x8, row-major.
// A and B are signed 8-bit (64 bytes each); C is signed 32-bit (256 bytes).
// All three addresses must be 32-byte aligned. Computes one C element per
// cycle using 8 multipliers, and moves data to/from shared memory by bursts.
//   0x0000 CTRL   write 1 to start
//   0x0004 STATUS bit0 = done, bit1 = memory error, bit2 = busy
//   0x0008 A_BASE   0x000C B_BASE   0x0010 C_BASE
//   0x0018 ACK    write 1 to clear done, dropping the level interrupt
// Configuration writes are ignored while busy.
module wattstone_npu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,
    input  logic        we,
    input  logic [15:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,
    output logic        irq,      // high while a finished job is flagged done

    output logic [31:0]  m_awaddr,
    output logic [7:0]   m_awlen,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [255:0] m_wdata,
    output logic         m_wlast,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic [1:0]   m_bresp,
    input  logic         m_bvalid,
    output logic         m_bready,
    output logic [31:0]  m_araddr,
    output logic [7:0]   m_arlen,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [255:0] m_rdata,
    input  logic [1:0]   m_rresp,
    input  logic         m_rlast,
    input  logic         m_rvalid,
    output logic         m_rready
);
    typedef enum logic [2:0] {IDLE, AR, R, COMPUTE, AW, W, B} state_t;
    state_t state;

    logic [31:0]  a_base, b_base, c_base;
    logic [511:0] a_q, b_q;
    logic [255:0] c_q [8];
    logic         load_b, done, error;
    logic [0:0]   beat;
    logic [2:0]   row, col, wrow;

    // Dot product of row `row` of A with column `col` of B.
    logic signed [31:0] dot;
    always_comb begin
        dot = '0;
        for (int k = 0; k < 8; k++) begin
            logic signed [7:0]  x, y;
            logic signed [15:0] p;
            x   = a_q[8*(8*int'(row) + k) +: 8];
            y   = b_q[8*(8*k + int'(col)) +: 8];
            p   = x * y;
            dot = dot + 32'(p);
        end
    end

    wire start = sel && we && addr == 16'h0000 && wdata[0] && state == IDLE;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state  <= IDLE;
            done   <= 1'b0;
            error  <= 1'b0;
            a_base <= '0;
            b_base <= '0;
            c_base <= '0;
        end else begin
            if (sel && we && state == IDLE) begin
                if (addr == 16'h0008) a_base <= wdata;
                if (addr == 16'h000C) b_base <= wdata;
                if (addr == 16'h0010) c_base <= wdata;
            end
            // Interrupt acknowledge: clears done so the level line drops.
            // A job completing in the same cycle wins (the case below
            // assigns done later), so the flag is never lost.
            if (sel && we && addr == 16'h0018) done <= 1'b0;
            case (state)
                IDLE: if (start) begin
                    done   <= 1'b0;
                    error  <= 1'b0;
                    load_b <= 1'b0;
                    state  <= AR;
                end
                AR: if (m_arready) begin
                    beat  <= '0;
                    state <= R;
                end
                R: if (m_rvalid) begin
                    if (load_b) b_q[256*beat +: 256] <= m_rdata;
                    else        a_q[256*beat +: 256] <= m_rdata;
                    if (m_rresp[1]) error <= 1'b1;
                    beat <= beat + 1'b1;
                    if (m_rlast) begin
                        if (!load_b) begin
                            load_b <= 1'b1;
                            state  <= AR;
                        end else begin
                            row   <= '0;
                            col   <= '0;
                            state <= COMPUTE;
                        end
                    end
                end
                COMPUTE: begin
                    c_q[row][32*col +: 32] <= dot;
                    col <= col + 1'b1;
                    if (col == 3'd7) begin
                        row <= row + 1'b1;
                        if (row == 3'd7) state <= AW;
                    end
                end
                AW: if (m_awready) begin
                    wrow  <= '0;
                    state <= W;
                end
                W: if (m_wready) begin
                    wrow <= wrow + 1'b1;
                    if (wrow == 3'd7) state <= B;
                end
                B: if (m_bvalid) begin
                    if (m_bresp[1]) error <= 1'b1;
                    done  <= 1'b1;
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end

    assign irq       = done;
    assign m_araddr  = load_b ? b_base : a_base;
    assign m_arlen   = 8'd1;
    assign m_arvalid = (state == AR);
    assign m_rready  = (state == R);
    assign m_awaddr  = c_base;
    assign m_awlen   = 8'd7;
    assign m_awvalid = (state == AW);
    assign m_wdata   = c_q[wrow];
    assign m_wlast   = (wrow == 3'd7);
    assign m_wvalid  = (state == W);
    assign m_bready  = (state == B);

    always_comb begin
        case (addr)
            16'h0004: rdata = {29'b0, state != IDLE, error, done};
            16'h0008: rdata = a_base;
            16'h000C: rdata = b_base;
            16'h0010: rdata = c_base;
            default:  rdata = '0;
        endcase
    end
endmodule
