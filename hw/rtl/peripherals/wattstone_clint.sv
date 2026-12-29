`timescale 1ns / 1ps

// Timer and software interrupts (CLINT register layout).
//   0x0000 msip       0x4000 mtimecmp     0xBFF8 mtime (counts core clocks)
module wattstone_clint (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,
    input  logic [15:0] addr,
    input  logic [63:0] wdata,
    input  logic [7:0]  wstrb,
    output logic [63:0] rdata,
    output logic [63:0] time_now,
    output logic        irq_soft,
    output logic        irq_timer
);
    logic        msip;
    logic [63:0] mtime, mtimecmp;

    // Byte-strobed merge, so 32-bit and 64-bit writes both work.
    function automatic [63:0] merge(input [63:0] old);
        for (int i = 0; i < 8; i++)
            merge[8*i +: 8] = wstrb[i] ? wdata[8*i +: 8] : old[8*i +: 8];
    endfunction

    wire [15:0] reg_addr = {addr[15:3], 3'b000};
    wire        write    = sel && wstrb != 0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            msip     <= 1'b0;
            mtime    <= '0;
            mtimecmp <= '1;
        end else begin
            mtime <= mtime + 1'b1;
            if (write) case (reg_addr)
                16'h0000: if (wstrb[0]) msip <= wdata[0];
                16'h4000: mtimecmp <= merge(mtimecmp);
                16'hBFF8: mtime <= merge(mtime);
                default: ;
            endcase
        end
    end

    always_comb begin
        case (reg_addr)
            16'h0000: rdata = {63'b0, msip};
            16'h4000: rdata = mtimecmp;
            16'hBFF8: rdata = mtime;
            default:  rdata = '0;
        endcase
    end

    assign time_now  = mtime;
    assign irq_soft  = msip;
    assign irq_timer = mtime >= mtimecmp;
endmodule
