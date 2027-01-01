// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

// Runs the operations from gen_qpu_vectors.js on the quantum-like unit and
// checks every value read against the JavaScript model.
module tb_qpu;
    logic clk = 0;
    always #5 clk = !clk;

    logic        rst_n = 0, sel = 0, we = 0;
    logic [15:0] addr = 0;
    logic [31:0] wdata = 0, rdata;

    wattstone_qpu dut (.*);

    string path;
    int fd, code, is_write, operations = 0, reads = 0;
    logic [15:0] a;
    logic [31:0] v;

    // Waits until the core at this address has finished.
    task automatic wait_idle(input logic [15:0] at);
        addr = {at[15:8], 8'h08};
        #1;
        for (int i = 0; rdata[0]; i++) begin
            if (i > 10000) $fatal(1, "FAIL: operation %0d never finished", operations);
            @(negedge clk);
            #1;
        end
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s", path)) $fatal(1, "no +vectors");
        fd = $fopen(path, "r");
        if (fd == 0) $fatal(1, "cannot open %s", path);
        repeat (4) @(negedge clk);
        rst_n = 1;
        forever begin
            code = $fscanf(fd, "%h %h %h", is_write, a, v);
            if (code != 3) break;
            @(negedge clk);
            wait_idle(a);
            addr = a;
            if (is_write != 0) begin
                wdata = v;
                sel = 1;
                we = 1;
                @(negedge clk);
                sel = 0;
                we = 0;
            end else begin
                #1;
                if (rdata !== v)
                    $fatal(1, "FAIL: operation %0d, address %h reads %h, not %h", operations, a, rdata, v);
                reads++;
            end
            operations++;
        end
        if (reads == 0) $fatal(1, "FAIL: nothing checked");
        $display("Quantum unit: %0d operations, %0d values checked", operations, reads);
        $finish;
    end
endmodule
