`timescale 1ns / 1ps

// Boots compiled RISC-V code on wattstone_soc and waits for its exit code.
module tb_soc #(parameter bit ICACHE = 1);
    longint cycles = 0;
    always @(posedge clk) if (rst_n) cycles <= cycles + 1;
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
    wattstone_soc #(.ICACHE(ICACHE), .SETS(4), .WAYS(2)) dut (
        .clk(clk), .rst_n(rst_n), .io_we(io_we),
        .io_addr(io_addr), .io_wdata(io_wdata), .ddr_awid(ddr_awid), .ddr_awaddr(ddr_awaddr), .ddr_awlen(ddr_awlen), .ddr_awsize(ddr_awsize), .ddr_awburst(ddr_awburst), .ddr_awvalid(ddr_awvalid), .ddr_awready(ddr_awready), .ddr_wdata(ddr_wdata), .ddr_wstrb(ddr_wstrb), .ddr_wlast(ddr_wlast), .ddr_wvalid(ddr_wvalid), .ddr_wready(ddr_wready), .ddr_bid(ddr_bid), .ddr_bresp(ddr_bresp), .ddr_bvalid(ddr_bvalid), .ddr_bready(ddr_bready), .ddr_arid(ddr_arid), .ddr_araddr(ddr_araddr), .ddr_arlen(ddr_arlen), .ddr_arsize(ddr_arsize), .ddr_arburst(ddr_arburst), .ddr_arvalid(ddr_arvalid), .ddr_arready(ddr_arready), .ddr_rid(ddr_rid), .ddr_rdata(ddr_rdata), .ddr_rresp(ddr_rresp), .ddr_rlast(ddr_rlast), .ddr_rvalid(ddr_rvalid), .ddr_rready(ddr_rready));

    logic [255:0] mem [2048];   // 64 KB of DRAM at 0x8000_0000
    int writebacks = 0, gpu_reads = 0, gpu_writes = 0, npu_beats = 0;

    // Three NPU jobs write eight beats each.
    always @(posedge clk)
        if (dut.s_wvalid[2] && dut.s_wready[2]) npu_beats <= npu_beats + 1;

    // The GPU must really use shared memory: 16 loads and 8 stores.
    always @(posedge clk) begin
        if (dut.s_arvalid[1] && dut.s_arready[1]) gpu_reads <= gpu_reads + 1;
        if (dut.s_awvalid[1] && dut.s_awready[1]) gpu_writes <= gpu_writes + 1;
    end

    wire [10:0] wline = ddr_awaddr[15:5], rline = ddr_araddr[15:5];
    logic [10:0] wline_q;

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
                mem[wline_q] <= ddr_wdata;
                writebacks <= writebacks + 1;
                ddr_bvalid <= 1;
            end else if (ddr_bready) ddr_bvalid <= 0;
            if (ddr_arvalid && ddr_arready) begin
                ddr_rdata  <= mem[rline];
                ddr_rvalid <= 1;
            end else if (ddr_rready) ddr_rvalid <= 0;
        end
    end

    initial begin
        $readmemh("firmware.hex", mem);
        repeat (10) @(negedge clk);
        rst_n = 1;
    end

    always @(posedge clk) begin
        if (io_we && io_addr == 16'h0000) $write("%c", io_wdata[7:0]);
        if (io_we && io_addr == 16'h0004) begin
            if (io_wdata != 0) $fatal(1, "FAIL: firmware exit code %0d", io_wdata);
            if (gpu_reads != 16 || gpu_writes != 8)
                $fatal(1, "FAIL: GPU made %0d reads, %0d writes", gpu_reads, gpu_writes);
            if (writebacks == 0) $fatal(1, "FAIL: no cache write-backs");
            if (npu_beats != 32) $fatal(1, "FAIL: NPU wrote %0d beats", npu_beats);
            $display("PASS npu_beats=%0d", npu_beats);
            $display("CYCLES icache=%0d total=%0d", ICACHE, cycles);
            $display("PASS gpu_reads=%0d gpu_writes=%0d", gpu_reads, gpu_writes);
            $finish;
        end
    end

    initial begin
        #200_000_000;
        $fatal(1, "TIMEOUT");
    end
endmodule
