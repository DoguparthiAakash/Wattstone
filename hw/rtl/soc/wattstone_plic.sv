`timescale 1ns / 1ps

// RISC-V platform-level interrupt controller for one hart with two contexts
// (0 = machine mode, 1 = supervisor mode). Level-triggered sources 1..SOURCES.
//   0x000000 + 4*id        priority (0 = never)
//   0x001000               pending bits
//   0x002000 + 0x80*ctx    enable bits
//   0x200000 + 0x1000*ctx  threshold
//   0x200004 + 0x1000*ctx  claim (read) / complete (write)
module wattstone_plic #(
    parameter int SOURCES = 10   // at most 31
)(
    input  logic             clk,
    input  logic             rst_n,
    input  logic             sel,     // one cycle per access
    input  logic             we,
    input  logic [23:0]      addr,
    input  logic [31:0]      wdata,
    output logic [31:0]      rdata,   // valid with sel
    input  logic [SOURCES:1] source,
    output logic [1:0]       irq
);
    logic [2:0]       prio [1:SOURCES];
    logic [SOURCES:0] pending, active;     // active: claimed, not yet completed
    logic [SOURCES:0] enable [2];
    logic [2:0]       threshold [2];

    // Highest priority pending source per context; the lowest ID wins ties.
    logic [4:0] best_id [2];
    logic [2:0] best_prio [2];
    always_comb begin
        for (int c = 0; c < 2; c++) begin
            best_id[c]   = '0;
            best_prio[c] = '0;
            for (int i = 1; i <= SOURCES; i++)
                if (pending[i] && enable[c][i] && prio[i] > best_prio[c]) begin
                    best_id[c]   = 5'(i);
                    best_prio[c] = prio[i];
                end
            irq[c] = best_prio[c] > threshold[c];
        end
    end

    wire ctx_space = addr[23:13] == 11'b0010_0000_000;   // 0x200000..0x201FFF
    wire ctx       = addr[12];
    wire claim_reg = ctx_space && addr[11:0] == 12'h004;
    wire thres_reg = ctx_space && addr[11:0] == 12'h000;
    wire prio_reg  = addr[23:12] == 0 && addr[11:2] >= 1 && addr[11:2] <= 10'(SOURCES);
    wire [4:0] id  = addr[6:2];
    wire claim     = sel && !we && claim_reg;
    wire complete  = sel && we && claim_reg;

    always_comb begin
        rdata = '0;
        if (prio_reg)                 rdata = 32'(prio[id]);
        else if (addr == 24'h001000)  rdata = 32'(pending);
        else if (addr == 24'h002000)  rdata = 32'(enable[0]);
        else if (addr == 24'h002080)  rdata = 32'(enable[1]);
        else if (thres_reg)           rdata = 32'(threshold[ctx]);
        else if (claim_reg)           rdata = 32'(best_id[ctx]);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 1; i <= SOURCES; i++) prio[i] <= '0;
            pending <= '0;
            active  <= '0;
            enable[0] <= '0;
            enable[1] <= '0;
            threshold[0] <= '0;
            threshold[1] <= '0;
        end else begin
            for (int i = 1; i <= SOURCES; i++) begin
                if (claim && best_id[ctx] == 5'(i)) begin
                    pending[i] <= 1'b0;
                    active[i]  <= 1'b1;
                end else if (source[i] && !active[i]) begin
                    pending[i] <= 1'b1;
                end
                if (complete && wdata == 32'(i)) active[i] <= 1'b0;
            end
            if (sel && we) begin
                if (prio_reg)                prio[id] <= wdata[2:0];
                else if (addr == 24'h002000) enable[0] <= {wdata[SOURCES:1], 1'b0};
                else if (addr == 24'h002080) enable[1] <= {wdata[SOURCES:1], 1'b0};
                else if (thres_reg)          threshold[ctx] <= wdata[2:0];
            end
        end
    end
endmodule
