`timescale 1ns / 1ps

// Boots RV64 code on XiangShan inside wattstone_xs_soc.
module tb_xs_soc;
    logic clk = 0, rst = 1, rtc = 0, io_we;
    logic [15:0] io_addr;
    logic [31:0] io_wdata;
    always #5 clk = ~clk;
    always #500 rtc = ~rtc;

    logic [47:0]  ddr_awaddr, ddr_araddr;
    logic [255:0] ddr_wdata, ddr_rdata;
    logic [31:0]  ddr_wstrb;
    logic ddr_awvalid, ddr_awready, ddr_wvalid, ddr_wready, ddr_bvalid, ddr_bready;
    logic ddr_arvalid, ddr_arready, ddr_rvalid, ddr_rready;

    wattstone_xs_soc dut (.*, .rtc_clock(rtc));

    localparam LINES = 1 << 17;      // 4 MB at 0x8000_0000
    logic [255:0] mem [LINES];
    logic [16:0]  wline;
    longint cycles = 0;

    assign ddr_awready = 1'b1;
    assign ddr_wready  = 1'b1;
    assign ddr_arready = !ddr_rvalid;

    always @(posedge clk) begin
        if (rst) begin
            ddr_bvalid <= 0;
            ddr_rvalid <= 0;
        end else begin
            if (ddr_awvalid) wline <= ddr_awaddr[21:5];
            if (ddr_wvalid) begin
                for (int b = 0; b < 32; b++)
                    if (ddr_wstrb[b]) mem[wline][8*b +: 8] <= ddr_wdata[8*b +: 8];
                ddr_bvalid <= 1;
            end else if (ddr_bready) ddr_bvalid <= 0;
            if (ddr_arvalid && ddr_arready) begin
                ddr_rdata  <= mem[ddr_araddr[21:5]];
                ddr_rvalid <= 1;
            end else if (ddr_rready) ddr_rvalid <= 0;
        end
    end

    initial begin
        $readmemh("firmware_xs.hex", mem);
        repeat (200) @(negedge clk);
        rst = 0;
    end

    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (cycles % 100000 == 0) begin
            $display("cycle %0d", cycles);
            $fflush();
        end
        if (io_we && io_addr == 16'h0000) begin
            $write("%c", io_wdata[7:0]);
            $fflush();
        end
        if (io_we && io_addr == 16'h0004) begin
            if (io_wdata != 0) $fatal(1, "FAIL: firmware exit code %0d", io_wdata);
            $display("PASS cycles=%0d", cycles);
            $finish;
        end
        if (cycles > 3000000) $fatal(1, "TIMEOUT");
    end
endmodule
