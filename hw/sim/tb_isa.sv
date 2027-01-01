`timescale 1ns / 1ps

// Runs one official riscv-tests binary (+hex=file +tohost=address).
module tb_isa;
    logic clk = 0, rst_n = 0, io_we;
    logic [15:0] io_addr;
    logic [31:0] io_wdata;
    always #5 clk = ~clk;

    logic [3:0] ddr_awid;
    logic [31:0] ddr_awaddr;
    logic [7:0] ddr_awlen;
    logic [2:0] ddr_awsize;
    logic [1:0] ddr_awburst;
    logic  ddr_awvalid;
    logic  ddr_awready;
    logic [255:0] ddr_wdata;
    logic [31:0] ddr_wstrb;
    logic  ddr_wlast;
    logic  ddr_wvalid;
    logic  ddr_wready;
    logic [3:0] ddr_bid;
    logic [1:0] ddr_bresp;
    logic  ddr_bvalid;
    logic  ddr_bready;
    logic [3:0] ddr_arid;
    logic [31:0] ddr_araddr;
    logic [7:0] ddr_arlen;
    logic [2:0] ddr_arsize;
    logic [1:0] ddr_arburst;
    logic  ddr_arvalid;
    logic  ddr_arready;
    logic [3:0] ddr_rid;
    logic [255:0] ddr_rdata;
    logic [1:0] ddr_rresp;
    logic  ddr_rlast;
    logic  ddr_rvalid;
    logic  ddr_rready;

    // A deliberately tiny cache so code and data are evicted constantly.
    parameter bit DCACHE = 1, FASTFETCH = 1;
    parameter SETS = 4, WAYS = 2;
    wattstone_soc #(.DCACHE(DCACHE), .FASTFETCH(FASTFETCH), .SETS(SETS), .WAYS(WAYS)) dut (
        .clk(clk), .rst_n(rst_n), .io_we(io_we), .uart_rx(1'b1), .uart_tx(),
        .io_addr(io_addr), .io_wdata(io_wdata), .ddr_awid(ddr_awid), .ddr_awaddr(ddr_awaddr), .ddr_awlen(ddr_awlen), .ddr_awsize(ddr_awsize), .ddr_awburst(ddr_awburst), .ddr_awvalid(ddr_awvalid), .ddr_awready(ddr_awready), .ddr_wdata(ddr_wdata), .ddr_wstrb(ddr_wstrb), .ddr_wlast(ddr_wlast), .ddr_wvalid(ddr_wvalid), .ddr_wready(ddr_wready), .ddr_bid(ddr_bid), .ddr_bresp(ddr_bresp), .ddr_bvalid(ddr_bvalid), .ddr_bready(ddr_bready), .ddr_arid(ddr_arid), .ddr_araddr(ddr_araddr), .ddr_arlen(ddr_arlen), .ddr_arsize(ddr_arsize), .ddr_arburst(ddr_arburst), .ddr_arvalid(ddr_arvalid), .ddr_arready(ddr_arready), .ddr_rid(ddr_rid), .ddr_rdata(ddr_rdata), .ddr_rresp(ddr_rresp), .ddr_rlast(ddr_rlast), .ddr_rvalid(ddr_rvalid), .ddr_rready(ddr_rready));

    logic [255:0] mem [32768];   // 1 MB of DRAM at 0x8000_0000

    wire [14:0] wline = ddr_awaddr[19:5], rline = ddr_araddr[19:5];
    logic [14:0] wline_q;

    // Single-beat DDR model matching what the cache issues.
    assign ddr_awready = 1'b1;
    assign ddr_wready  = 1'b1;
    assign ddr_bid = '0, ddr_bresp = '0, ddr_rid = '0, ddr_rresp = '0, ddr_rlast = 1'b1;
    assign ddr_arready = !ddr_rvalid;

    always @(posedge clk) begin
        if (!rst_n) begin
            ddr_bvalid <= 0;
            ddr_rvalid <= 0;
        end else begin
            if (ddr_awvalid) wline_q <= wline;
            if (ddr_wvalid) begin
                mem[wline_q] <= ddr_wdata;   // the cache writes whole lines
                ddr_bvalid <= 1;
            end else if (ddr_bready) ddr_bvalid <= 0;
            if (ddr_arvalid && ddr_arready) begin
                ddr_rdata  <= mem[rline];
                ddr_rvalid <= 1;
            end else if (ddr_rready) ddr_rvalid <= 0;
        end
    end

    string hex;
    longint tohost, cycles = 0;

    initial begin
        if (!$value$plusargs("hex=%s", hex) || !$value$plusargs("tohost=%h", tohost))
            $fatal(1, "need +hex= and +tohost=");
        $readmemh(hex, mem);
        repeat (10) @(negedge clk);
        rst_n = 1;
    end

    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (rst_n && dut.u_cpu.mem_valid && dut.u_cpu.mem_ready && dut.u_cpu.mem_wstrb != 0 &&
            dut.u_cpu.mem_addr == tohost) begin
            if (dut.u_cpu.mem_wdata[31:0] != 1)
                $fatal(1, "FAIL: test case %0d", dut.u_cpu.mem_wdata[31:0] >> 1);
            $display("PASS");
            $display("cycles %0d instructions %0d", cycles, dut.u_cpu.u_core.minstret);
            $finish;
        end
        if (cycles > 20000000) $fatal(1, "TIMEOUT");
    end
endmodule
