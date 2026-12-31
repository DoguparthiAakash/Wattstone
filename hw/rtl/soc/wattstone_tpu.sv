`timescale 1ns / 1ps

// Systolic matrix engine: an 8x8 output-stationary array of INT8 MAC cells.
// Computes C = sum over t of A_t x B_t, i.e. an (8 x 8T) by (8T x 8) product
// for T = 1..255. A and B are T consecutive row-major 8x8 INT8 tiles (64 bytes
// each); C is 8x8 INT32. All addresses must be 32-byte aligned.
//   0x0000 CTRL   write 1 to start
//   0x0004 STATUS bit0 = done, bit1 = memory error, bit2 = busy
//   0x0008 A_BASE  0x000C B_BASE  0x0010 C_BASE  0x0014 TILES
//   0x0018 ACK    write 1 to clear done, dropping the level interrupt
// Configuration writes are ignored while busy.
module wattstone_tpu (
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
    typedef enum logic [2:0] {IDLE, AR, R, RUN, AW, W, B} state_t;
    state_t state;

    logic [31:0]  a_base, b_base, c_base;
    logic [7:0]   tiles, tile;
    logic [511:0] a_q, b_q;
    logic         load_b, done, error;
    logic [0:0]   beat;
    logic [4:0]   t;        // systolic time step, 0..21
    logic [2:0]   wrow;

    // Values travelling right (A) and down (B), and each cell's running sum.
    logic signed [7:0]  a_pipe [8][8];
    logic signed [7:0]  b_pipe [8][8];
    logic signed [7:0]  a_in   [8][8];
    logic signed [7:0]  b_in   [8][8];
    logic signed [31:0] acc    [8][8];

    // Edge inputs are skewed by one cycle per row (A) and per column (B).
    always_comb begin
        for (int i = 0; i < 8; i++) begin
            for (int j = 0; j < 8; j++) begin
                int k;
                if (j == 0) begin
                    k = int'(t) - i;
                    a_in[i][j] = (k >= 0 && k < 8) ? a_q[8*(8*i + (k & 7)) +: 8] : 8'sd0;
                end else
                    a_in[i][j] = a_pipe[i][j-1];
                if (i == 0) begin
                    k = int'(t) - j;
                    b_in[i][j] = (k >= 0 && k < 8) ? b_q[8*(8*(k & 7) + j) +: 8] : 8'sd0;
                end else
                    b_in[i][j] = b_pipe[i-1][j];
            end
        end
    end

    wire start = sel && we && addr == 16'h0000 && wdata[0] && state == IDLE;
    wire [31:0] offset = {18'b0, tile, 6'b0};

    always_ff @(posedge clk) begin
        for (int i = 0; i < 8; i++) begin
            for (int j = 0; j < 8; j++) begin
                if (state != RUN) begin
                    a_pipe[i][j] <= '0;
                    b_pipe[i][j] <= '0;
                end else begin
                    a_pipe[i][j] <= a_in[i][j];
                    b_pipe[i][j] <= b_in[i][j];
                end
                if (start)              acc[i][j] <= '0;
                else if (state == RUN)  acc[i][j] <= acc[i][j] + 32'(a_in[i][j] * b_in[i][j]);
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state  <= IDLE;
            done   <= 1'b0;
            error  <= 1'b0;
            a_base <= '0;
            b_base <= '0;
            c_base <= '0;
            tiles  <= 8'd1;
        end else begin
            if (sel && we && state == IDLE) begin
                if (addr == 16'h0008) a_base <= wdata;
                if (addr == 16'h000C) b_base <= wdata;
                if (addr == 16'h0010) c_base <= wdata;
                if (addr == 16'h0014) tiles  <= (wdata[7:0] == 0) ? 8'd1 : wdata[7:0];
            end
            // Interrupt acknowledge: clears done so the level line drops.
            // A job completing in the same cycle wins (the case below
            // assigns done later), so the flag is never lost.
            if (sel && we && addr == 16'h0018) done <= 1'b0;
            case (state)
                IDLE: if (start) begin
                    done   <= 1'b0;
                    error  <= 1'b0;
                    tile   <= '0;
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
                        load_b <= !load_b;
                        t      <= '0;
                        state  <= load_b ? RUN : AR;
                    end
                end
                RUN: begin
                    t <= t + 1'b1;
                    if (t == 5'd21) begin
                        if (tile == tiles - 1'b1) state <= AW;
                        else begin
                            tile  <= tile + 1'b1;
                            state <= AR;
                        end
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
    assign m_araddr  = (load_b ? b_base : a_base) + offset;
    assign m_arlen   = 8'd1;
    assign m_arvalid = (state == AR);
    assign m_rready  = (state == R);
    assign m_awaddr  = c_base;
    assign m_awlen   = 8'd7;
    assign m_awvalid = (state == AW);
    assign m_wlast   = (wrow == 3'd7);
    assign m_wvalid  = (state == W);
    assign m_bready  = (state == B);

    always_comb begin
        for (int j = 0; j < 8; j++) m_wdata[32*j +: 32] = acc[wrow][j];
        case (addr)
            16'h0004: rdata = {29'b0, state != IDLE, error, done};
            16'h0008: rdata = a_base;
            16'h000C: rdata = b_base;
            16'h0010: rdata = c_base;
            16'h0014: rdata = {24'b0, tiles};
            default:  rdata = '0;
        endcase
    end
endmodule
