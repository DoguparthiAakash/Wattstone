// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

// Runs the kernels from gen_gpu_vectors.js on the GPU, with a slow and
// irregular memory, and aborts some jobs part way before running them again.
module tb_gpu;
    logic clk = 0;
    always #5 clk = !clk;

    logic        rst_n = 0, abort = 0, start = 0, done, error;
    logic [7:0]  threads;
    logic [31:0] data_base;
    logic [7:0]  pc;
    logic [15:0] instruction;
    logic [31:0] m_awaddr, m_araddr, m_wstrb;
    logic [255:0] m_wdata, m_rdata;
    logic [1:0]  m_bresp, m_rresp;
    logic        m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid = 0, m_bready;
    logic        m_arvalid, m_arready, m_rvalid = 0, m_rready;

    wattstone_gpu dut (.*);

    logic [15:0] prog [256];
    always @(posedge clk) instruction <= prog[pc];

    // 256 bytes of memory at BASE; anything above answers with an error.
    localparam logic [31:0] BASE = 32'h8000_0000;
    logic [7:0] mem [256];
    logic       go = 0;                // irregular ready signals
    always @(negedge clk) go <= ($urandom % 3) != 0;
    assign m_arready = go && !m_rvalid;
    assign m_awready = go;
    assign m_wready  = go;

    logic [31:0] waddr;
    always @(posedge clk) begin
        if (m_rvalid && m_rready) m_rvalid <= 0;
        if (m_bvalid && m_bready) m_bvalid <= 0;
        if (m_arvalid && m_arready) begin
            // The line is wholly inside, partly inside or outside the memory;
            // the access fails if the byte asked for is outside.
            for (int i = 0; i < 32; i++)
                m_rdata[8*i +: 8] <= (m_araddr - BASE + i) < 256 ? mem[8'(m_araddr - BASE + i)] : 8'hEE;
            m_rresp  <= (dut.address - BASE) < 256 ? 2'b00 : 2'b10;
            m_rvalid <= 1;
        end
        if (m_awvalid && m_awready) waddr <= m_awaddr;
        if (m_wvalid && m_wready) begin
            for (int i = 0; i < 32; i++)
                if (m_wstrb[i] && (waddr - BASE + i) < 256) mem[8'(waddr - BASE + i)] <= m_wdata[8*i +: 8];
            m_bresp  <= (dut.address - BASE) < 256 ? 2'b00 : 2'b10;
            m_bvalid <= 1;
        end
    end

    // A request may not be withdrawn before it is accepted.
    logic ar_held = 0, aw_held = 0, w_held = 0;
    always @(posedge clk) if (rst_n) begin
        if (ar_held && !m_arvalid) $fatal(1, "FAIL: read address withdrawn");
        if (aw_held && !m_awvalid) $fatal(1, "FAIL: write address withdrawn");
        if (w_held && !m_wvalid)   $fatal(1, "FAIL: write data withdrawn");
        ar_held <= m_arvalid && !m_arready;
        aw_held <= m_awvalid && !m_awready;
        w_held  <= m_wvalid && !m_wready;
    end

    string path;
    int fd, code, jobs = 0, aborted = 0, t, b, len, v, want_error;
    int initial_bytes [256];
    int expected [256];

    task automatic load;
        for (int i = 0; i < 256; i++) mem[i] = 8'(initial_bytes[i]);
    endtask

    task automatic pulse_start;
        @(negedge clk) start = 1;
        @(negedge clk) start = 0;
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s", path)) $fatal(1, "no +vectors");
        fd = $fopen(path, "r");
        if (fd == 0) $fatal(1, "cannot open %s", path);
        repeat (4) @(negedge clk);
        rst_n = 1;
        forever begin
            code = $fscanf(fd, "%h %h %h", t, b, len);
            if (code != 3) break;
            for (int i = 0; i < 256; i++) prog[i] = 16'hF000;
            for (int i = 0; i < len; i++) begin code = $fscanf(fd, "%h", v); prog[i] = 16'(v); end
            for (int i = 0; i < 256; i++) begin code = $fscanf(fd, "%h", v); initial_bytes[i] = v; end
            for (int i = 0; i < 256; i++) begin code = $fscanf(fd, "%h", v); expected[i] = v; end
            code = $fscanf(fd, "%h", want_error);
            threads = 8'(t);
            data_base = BASE + 32'(b);
            load();
            if (jobs % 5 == 0) begin
                pulse_start();
                repeat ($urandom % 200) @(negedge clk);
                abort = 1;
                repeat (30) @(negedge clk);
                if (done || error || m_arvalid || m_awvalid || m_wvalid || m_rvalid || m_bvalid)
                    $fatal(1, "FAIL: job %0d did not stop", jobs);
                abort = 0;
                load();
                aborted++;
            end
            pulse_start();
            for (int i = 0; !done; i++) begin
                if (i > 2_000_000) $fatal(1, "FAIL: job %0d never finished", jobs);
                @(negedge clk);
            end
            for (int i = 0; i < 256; i++)
                if (mem[i] != 8'(expected[i]))
                    $fatal(1, "FAIL: job %0d byte %0d is %0d, not %0d", jobs, i, mem[i], expected[i]);
            if (error != want_error[0]) $fatal(1, "FAIL: job %0d error flag %0d", jobs, error);
            jobs++;
        end
        if (jobs == 0) $fatal(1, "FAIL: no jobs");
        $display("GPU: %0d jobs passed (%0d aborted and rerun)", jobs, aborted);
        $finish;
    end
endmodule
