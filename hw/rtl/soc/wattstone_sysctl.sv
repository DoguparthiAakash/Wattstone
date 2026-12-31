`timescale 1ns / 1ps

// Wattstone system control block.  Small register file for chip-wide
// software services, currently data-cache maintenance:
//   0x00 ID      read 0x57535432 ("WST2")
//   0x04 FEAT    bit0 = Wattcore has a data cache
//   0x08 DCINV   write 1 to invalidate the whole data cache
// The data cache is write-through, so this only has to happen before reading
// memory that an accelerator (GPU, NPU, TPU) has written through the system
// level cache.
module wattstone_sysctl (
    input  logic       clk,
    input  logic       rst_n,
    input  logic       sel,      // one cycle per access
    input  logic       we,
    input  logic [3:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,   // valid with sel
    input  logic       dcache_present,
    output logic       dc_inv    // level, high while invalidating
);
    logic [1:0] inv_cnt;

    always_comb begin
        case (addr)
            4'h0:    rdata = 32'h5753_5432;
            4'h4:    rdata = {31'b0, dcache_present};
            default: rdata = 32'b0;
        endcase
    end

    assign dc_inv = inv_cnt != 0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            inv_cnt <= 2'b0;
        end else begin
            if (sel && we && addr == 4'h8 && wdata[0]) inv_cnt <= 2'd2;
            else if (inv_cnt != 0) inv_cnt <= inv_cnt - 1'b1;
        end
    end
endmodule
