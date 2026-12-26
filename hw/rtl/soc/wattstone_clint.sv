`timescale 1ns / 1ps

// Timer and software interrupts (CLINT register layout), plus a minimal
// accelerator interrupt enable (not a PLIC).
//   0x0000 msip       0x4000 mtimecmp     0xBFF8 mtime (counts core clocks)
//   0xC000 irq enable: bit0 GPU, bit1 NPU, bit2 TPU
//   0xC008 irq pending (read only)
module wattstone_clint (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        sel,
    input  logic [15:0] addr,
    input  logic [63:0] wdata,
    input  logic [7:0]  wstrb,
    output logic [63:0] rdata,
    input  logic [2:0]  done,       // level: GPU, NPU, TPU
    output logic [63:0] time_now,
    output logic        irq_soft,
    output logic        irq_timer,
    output logic        irq_ext
);
    logic        msip;
    logic [63:0] mtime, mtimecmp;
    logic [2:0]  enable;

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
            enable   <= '0;
        end else begin
            mtime <= mtime + 1'b1;
            if (write) case (reg_addr)
                16'h0000: if (wstrb[0]) msip <= wdata[0];
                16'h4000: mtimecmp <= merge(mtimecmp);
                16'hBFF8: mtime <= merge(mtime);
                16'hC000: if (wstrb[0]) enable <= wdata[2:0];
                default: ;
            endcase
        end
    end

    always_comb begin
        case (reg_addr)
            16'h0000: rdata = {63'b0, msip};
            16'h4000: rdata = mtimecmp;
            16'hBFF8: rdata = mtime;
            16'hC000: rdata = {61'b0, enable};
            16'hC008: rdata = {61'b0, done & enable};
            default:  rdata = '0;
        endcase
    end

    assign time_now  = mtime;
    assign irq_soft  = msip;
    assign irq_timer = mtime >= mtimecmp;
    assign irq_ext   = |(done & enable);
endmodule
