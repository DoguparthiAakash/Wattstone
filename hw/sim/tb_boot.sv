`timescale 1ns / 1ps

// Boots OpenSBI and whatever follows it (+hex=file). Everything printed
// arrives over the serial line. The run passes when the payload writes exit
// code 0, or, with +marker=text, when that text has been printed.
module tb_boot #(parameter int MEM_LOG2 = 19);      // 32-byte lines: 19 = 16 MB
    string hex = "boot.hex", marker = "", recent = "";
    longint max_cycles = 100_000_000, failing_since = 0;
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

    function automatic bit seen(string text);
        return text != "" && recent.len() >= text.len() &&
               recent.substr(recent.len() - text.len(), recent.len() - 1) == text;
    endfunction

    // Serial line, 16 clocks per bit (the firmware sets divisor 1).
    logic uart_rx = 1'b1, uart_tx;
    int uart_chars = 0;

    // Print whatever the chip transmits, sampling the middle of each bit.
    initial begin
        logic [7:0] c;
        @(posedge rst_n);
        forever begin
            @(negedge uart_tx);
            repeat (8) @(posedge clk);
            for (int i = 0; i < 8; i++) begin
                repeat (16) @(posedge clk);
                c[i] = uart_tx;
            end
            repeat (16) @(posedge clk);
            if (uart_tx !== 1'b1) $fatal(1, "FAIL: serial framing error");
            $write("%c", c);
            uart_chars++;
            if (c == 8'h0A) $fflush();
            recent = {recent, string'(c)};
            if (recent.len() > 64) recent = recent.substr(recent.len() - 64, recent.len() - 1);
            if (seen(marker)) begin
                $display("\nBOOT PASS cycles=%0d serial_chars=%0d", cycles, uart_chars);
                $finish;
            end
            // Keep running a while after a failure so the whole report is printed.
            if (failing_since == 0 && (seen("Kernel panic") || seen("-init: FAIL")))
                failing_since = cycles;
        end
    end

    wattstone_soc dut (
        .clk(clk), .rst_n(rst_n), .io_we(io_we), .uart_rx(uart_rx), .uart_tx(uart_tx),
        .io_addr(io_addr), .io_wdata(io_wdata), .ddr_awid(ddr_awid), .ddr_awaddr(ddr_awaddr), .ddr_awlen(ddr_awlen), .ddr_awsize(ddr_awsize), .ddr_awburst(ddr_awburst), .ddr_awvalid(ddr_awvalid), .ddr_awready(ddr_awready), .ddr_wdata(ddr_wdata), .ddr_wstrb(ddr_wstrb), .ddr_wlast(ddr_wlast), .ddr_wvalid(ddr_wvalid), .ddr_wready(ddr_wready), .ddr_bid(ddr_bid), .ddr_bresp(ddr_bresp), .ddr_bvalid(ddr_bvalid), .ddr_bready(ddr_bready), .ddr_arid(ddr_arid), .ddr_araddr(ddr_araddr), .ddr_arlen(ddr_arlen), .ddr_arsize(ddr_arsize), .ddr_arburst(ddr_arburst), .ddr_arvalid(ddr_arvalid), .ddr_arready(ddr_arready), .ddr_rid(ddr_rid), .ddr_rdata(ddr_rdata), .ddr_rresp(ddr_rresp), .ddr_rlast(ddr_rlast), .ddr_rvalid(ddr_rvalid), .ddr_rready(ddr_rready));

    logic [255:0] mem [2**MEM_LOG2];   // DRAM at 0x8000_0000

    wire [MEM_LOG2-1:0] wline = ddr_awaddr[5 +: MEM_LOG2], rline = ddr_araddr[5 +: MEM_LOG2];
    logic [MEM_LOG2-1:0] wline_q;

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
                ddr_bvalid <= 1;
            end else if (ddr_bready) ddr_bvalid <= 0;
            if (ddr_arvalid && ddr_arready) begin
                ddr_rdata  <= mem[rline];
                ddr_rvalid <= 1;
            end else if (ddr_rready) ddr_rvalid <= 0;
        end
    end

    initial begin
        void'($value$plusargs("hex=%s", hex));
        void'($value$plusargs("marker=%s", marker));
        void'($value$plusargs("max-cycles=%d", max_cycles));
        $readmemh(hex, mem);
        repeat (10) @(negedge clk);
        rst_n = 1;
    end

    always @(posedge clk) begin
        if (io_we && io_addr == 16'h0004) begin
            repeat (400) @(posedge clk);       // let the serial line drain
            if (io_wdata != 0) $fatal(1, "FAIL: payload exit code %0d", io_wdata);
            $display("BOOT PASS cycles=%0d serial_chars=%0d", cycles, uart_chars);
            $finish;
        end
        if (cycles != 0 && cycles % 50_000_000 == 0) begin
            $display("\n[sim] %0d million cycles, pc=%h priv=%0d", cycles / 1_000_000,
                     dut.u_cpu.u_core.pc, dut.u_cpu.u_core.priv);
            $fflush();
        end
        if (failing_since != 0 && cycles - failing_since > 2_000_000)
            $fatal(1, "FAIL: the kernel or init reported a failure");
        if (cycles > max_cycles)
            $fatal(1, "TIMEOUT pc=%h priv=%0d", dut.u_cpu.u_core.pc, dut.u_cpu.u_core.priv);
    end
endmodule
