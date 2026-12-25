`timescale 1ns / 1ps

// Self-checking test: four masters issue random reads, partial writes and
// bursts through a tiny cache (forcing evictions) against a slow DDR model.
// Each master owns its own addresses, so expected data is deterministic, but
// all masters map onto the same cache sets.
module tb_uncore;
    localparam N = 4, DATA_WIDTH = 256, ADDR_WIDTH = 32, ID_WIDTH = 4;
    localparam LINES = 16;          // lines per master
    localparam OPS   = 500;         // operations per master

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic [N-1:0][ID_WIDTH-1:0] s_awid;
    logic [ID_WIDTH-1:0] ddr_awid;
    logic [N-1:0][ADDR_WIDTH-1:0] s_awaddr;
    logic [ADDR_WIDTH-1:0] ddr_awaddr;
    logic [N-1:0][7:0] s_awlen;
    logic [7:0] ddr_awlen;
    logic [N-1:0][2:0] s_awsize;
    logic [2:0] ddr_awsize;
    logic [N-1:0][1:0] s_awburst;
    logic [1:0] ddr_awburst;
    logic [N-1:0] s_awvalid;
    logic  ddr_awvalid;
    logic [N-1:0] s_awready;
    logic  ddr_awready;
    logic [N-1:0][DATA_WIDTH-1:0] s_wdata;
    logic [DATA_WIDTH-1:0] ddr_wdata;
    logic [N-1:0][DATA_WIDTH/8-1:0] s_wstrb;
    logic [DATA_WIDTH/8-1:0] ddr_wstrb;
    logic [N-1:0] s_wlast;
    logic  ddr_wlast;
    logic [N-1:0] s_wvalid;
    logic  ddr_wvalid;
    logic [N-1:0] s_wready;
    logic  ddr_wready;
    logic [N-1:0][ID_WIDTH-1:0] s_bid;
    logic [ID_WIDTH-1:0] ddr_bid;
    logic [N-1:0][1:0] s_bresp;
    logic [1:0] ddr_bresp;
    logic [N-1:0] s_bvalid;
    logic  ddr_bvalid;
    logic [N-1:0] s_bready;
    logic  ddr_bready;
    logic [N-1:0][ID_WIDTH-1:0] s_arid;
    logic [ID_WIDTH-1:0] ddr_arid;
    logic [N-1:0][ADDR_WIDTH-1:0] s_araddr;
    logic [ADDR_WIDTH-1:0] ddr_araddr;
    logic [N-1:0][7:0] s_arlen;
    logic [7:0] ddr_arlen;
    logic [N-1:0][2:0] s_arsize;
    logic [2:0] ddr_arsize;
    logic [N-1:0][1:0] s_arburst;
    logic [1:0] ddr_arburst;
    logic [N-1:0] s_arvalid;
    logic  ddr_arvalid;
    logic [N-1:0] s_arready;
    logic  ddr_arready;
    logic [N-1:0][ID_WIDTH-1:0] s_rid;
    logic [ID_WIDTH-1:0] ddr_rid;
    logic [N-1:0][DATA_WIDTH-1:0] s_rdata;
    logic [DATA_WIDTH-1:0] ddr_rdata;
    logic [N-1:0][1:0] s_rresp;
    logic [1:0] ddr_rresp;
    logic [N-1:0] s_rlast;
    logic  ddr_rlast;
    logic [N-1:0] s_rvalid;
    logic  ddr_rvalid;
    logic [N-1:0] s_rready;
    logic  ddr_rready;

    wattstone_uncore #(.SETS(4), .WAYS(2)) dut (.clk(clk), .rst_n(rst_n), .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize), .s_awburst(s_awburst), .s_awvalid(s_awvalid), .s_awready(s_awready), .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid), .s_wready(s_wready), .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready), .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize), .s_arburst(s_arburst), .s_arvalid(s_arvalid), .s_arready(s_arready), .s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid), .s_rready(s_rready), .ddr_awid(ddr_awid), .ddr_awaddr(ddr_awaddr), .ddr_awlen(ddr_awlen), .ddr_awsize(ddr_awsize), .ddr_awburst(ddr_awburst), .ddr_awvalid(ddr_awvalid), .ddr_awready(ddr_awready), .ddr_wdata(ddr_wdata), .ddr_wstrb(ddr_wstrb), .ddr_wlast(ddr_wlast), .ddr_wvalid(ddr_wvalid), .ddr_wready(ddr_wready), .ddr_bid(ddr_bid), .ddr_bresp(ddr_bresp), .ddr_bvalid(ddr_bvalid), .ddr_bready(ddr_bready), .ddr_arid(ddr_arid), .ddr_araddr(ddr_araddr), .ddr_arlen(ddr_arlen), .ddr_arsize(ddr_arsize), .ddr_arburst(ddr_arburst), .ddr_arvalid(ddr_arvalid), .ddr_arready(ddr_arready), .ddr_rid(ddr_rid), .ddr_rdata(ddr_rdata), .ddr_rresp(ddr_rresp), .ddr_rlast(ddr_rlast), .ddr_rvalid(ddr_rvalid), .ddr_rready(ddr_rready));

    logic [255:0] mem   [N*LINES];  // DDR contents
    logic [255:0] model [N*LINES];  // what masters should observe
    int errors = 0, checks = 0, writebacks = 0;
    bit inject_read_error = 0;

    function automatic logic [255:0] rand256();
        logic [255:0] v;
        for (int i = 0; i < 8; i++) v[32*i +: 32] = $urandom;
        return v;
    endfunction

    // Handshake convention: drive on negedge, sample 1 ns later.
    initial begin : ddr_write
        ddr_awready = 0; ddr_wready = 0; ddr_bvalid = 0; ddr_bresp = 0; ddr_bid = 0;
        forever begin
            int line;
            @(negedge clk); #1;
            if (ddr_awvalid) begin
                line = int'(ddr_awaddr >> 5);
                repeat ($urandom_range(0, 3)) @(negedge clk);
                ddr_awready = 1; @(negedge clk); ddr_awready = 0;
                ddr_wready = 1; #1;
                while (!ddr_wvalid) begin @(negedge clk); #1; end
                mem[line] = ddr_wdata;
                writebacks++;
                @(negedge clk); ddr_wready = 0;
                ddr_bvalid = 1; #1;
                while (!ddr_bready) begin @(negedge clk); #1; end
                @(negedge clk); ddr_bvalid = 0;
            end
        end
    end

    initial begin : ddr_read
        ddr_arready = 0; ddr_rvalid = 0; ddr_rresp = 0; ddr_rid = 0;
        ddr_rlast = 1; ddr_rdata = '0;
        forever begin
            int line;
            @(negedge clk); #1;
            if (ddr_arvalid) begin
                line = int'(ddr_araddr >> 5);
                repeat ($urandom_range(0, 3)) @(negedge clk);
                ddr_arready = 1; @(negedge clk); ddr_arready = 0;
                repeat ($urandom_range(0, 5)) @(negedge clk);
                ddr_rdata = mem[line % (N*LINES)];
                ddr_rresp = inject_read_error ? 2'b10 : 2'b00;
                ddr_rvalid = 1; #1;
                while (!ddr_rready) begin @(negedge clk); #1; end
                @(negedge clk); ddr_rvalid = 0;
            end
        end
    end

    task automatic write_burst(int m, int line, int beats, logic [31:0] strb);
        @(negedge clk);
        s_awid[m] = ID_WIDTH'(m); s_awaddr[m] = 32'(line * 32);
        s_awlen[m] = 8'(beats - 1); s_awsize[m] = 3'd5; s_awburst[m] = 2'b01;
        s_awvalid[m] = 1; #1;
        while (!s_awready[m]) begin @(negedge clk); #1; end
        @(negedge clk); s_awvalid[m] = 0;
        for (int i = 0; i < beats; i++) begin
            logic [255:0] d;
            d = rand256();
            s_wdata[m] = d; s_wstrb[m] = strb; s_wlast[m] = (i == beats - 1);
            s_wvalid[m] = 1; #1;
            while (!s_wready[m]) begin @(negedge clk); #1; end
            for (int b = 0; b < 32; b++)
                if (strb[b]) model[line + i][8*b +: 8] = d[8*b +: 8];
            @(negedge clk); s_wvalid[m] = 0;
        end
        s_bready[m] = 1; #1;
        while (!s_bvalid[m]) begin @(negedge clk); #1; end
        checks++;
        if (s_bresp[m] !== 2'b00 || s_bid[m] !== ID_WIDTH'(m)) begin
            errors++; $display("bad B: master %0d line %0d", m, line);
        end
        @(negedge clk); s_bready[m] = 0;
    endtask

    task automatic read_burst(int m, int line, int beats, logic [1:0] resp);
        @(negedge clk);
        s_arid[m] = ID_WIDTH'(m); s_araddr[m] = 32'(line * 32);
        s_arlen[m] = 8'(beats - 1); s_arsize[m] = 3'd5; s_arburst[m] = 2'b01;
        s_arvalid[m] = 1; #1;
        while (!s_arready[m]) begin @(negedge clk); #1; end
        @(negedge clk); s_arvalid[m] = 0;
        for (int i = 0; i < beats; i++) begin
            s_rready[m] = 1; #1;
            while (!s_rvalid[m]) begin @(negedge clk); #1; end
            checks++;
            if (s_rresp[m] !== resp || s_rlast[m] !== (i == beats - 1) ||
                s_rid[m] !== ID_WIDTH'(m) ||
                (resp == 2'b00 && s_rdata[m] !== model[line + i])) begin
                errors++; $display("bad R: master %0d line %0d beat %0d", m, line, i);
            end
            @(negedge clk); s_rready[m] = 0;
        end
    endtask

    task automatic run_master(int m);
        for (int n = 0; n < OPS; n++) begin
            int beats, line;
            beats = $urandom_range(1, 4);
            line  = m * LINES + $urandom_range(0, LINES - beats);
            if ($urandom_range(0, 1) == 1)
                write_burst(m, line, beats, ($urandom_range(0, 1) == 1) ? '1 : $urandom);
            else
                read_burst(m, line, beats, 2'b00);
        end
    endtask

    initial begin
        s_awvalid = '0; s_wvalid = '0; s_bready = '0; s_arvalid = '0; s_rready = '0;
        for (int i = 0; i < N*LINES; i++) begin
            mem[i] = rand256();
            model[i] = mem[i];
        end
        repeat (5) @(negedge clk);
        rst_n = 1;

        fork
            run_master(0);
            run_master(1);
            run_master(2);
            run_master(3);
        join

        // Read back everything.
        for (int i = 0; i < N*LINES; i++) read_burst(i % N, i, 1, 2'b00);

        // A DDR read error must reach the requester and must not be cached.
        inject_read_error = 1;
        read_burst(0, 0, 1, 2'b10);
        inject_read_error = 0;
        read_burst(0, 0, 1, 2'b00);

        if (writebacks == 0) begin errors++; $display("no write-backs exercised"); end
        $display("checks=%0d writebacks=%0d errors=%0d", checks, writebacks, errors);
        if (errors != 0) $fatal(1, "FAIL");
        $display("PASS");
        $finish;
    end

    initial begin
        #5_000_000;
        $fatal(1, "TIMEOUT");
    end
endmodule
