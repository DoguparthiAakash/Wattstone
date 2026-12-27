`timescale 1ns / 1ps

// Drives the floating-point unit with vectors: instruction, rounding mode,
// three FP operands, the integer operand, and the expected result and flags.
module tb_fpu;
    logic        clk = 0, rst_n = 0, start = 0;
    logic [31:0] ins;
    logic [2:0]  frm;
    logic [63:0] fa, fb, fc, ix;
    wire         legal, to_int, done;
    wire  [63:0] result;
    wire  [4:0]  flags;

    wattcore_fpu dut (.*);

    always #5 clk = !clk;

    initial begin
        string path;
        int    fd, count = 0, failures = 0, waited;
        // Read into variables of their own: the simulator may not notice that
        // $fscanf changed a signal that drives logic.
        logic [31:0] v_ins;
        logic [2:0]  v_frm;
        logic [63:0] v_a, v_b, v_c, v_x, expected;
        logic [4:0]  expected_flags;
        if (!$value$plusargs("vectors=%s", path)) $fatal(1, "need +vectors=");
        fd = $fopen(path, "r");
        if (fd == 0) $fatal(1, "cannot open vectors");
        repeat (3) @(negedge clk);
        rst_n = 1;
        while ($fscanf(fd, "%h %h %h %h %h %h %h %h\n",
                       v_ins, v_frm, v_a, v_b, v_c, v_x, expected, expected_flags) == 8) begin
            @(negedge clk);
            ins = v_ins;
            frm = v_frm;
            fa  = v_a;
            fb  = v_b;
            fc  = v_c;
            ix  = v_x;
            #1;
            if (!legal) $fatal(1, "vector %0d: %h not legal", count, ins);
            start = 1;
            @(negedge clk);
            start = 0;
            waited = 0;
            while (!done) begin
                @(negedge clk);
                waited++;
                if (waited > 200) $fatal(1, "vector %0d: %h never finished", count, ins);
            end
            if (result !== expected || flags !== expected_flags) begin
                failures++;
                if (failures <= 30)
                    $display("FAIL ins=%h frm=%0d a=%h b=%h c=%h x=%h: got %h/%h, want %h/%h",
                             ins, frm, fa, fb, fc, ix, result, flags, expected, expected_flags);
            end
            count++;
        end
        if (failures != 0 || count == 0) $fatal(1, "%0d of %0d vectors failed", failures, count);
        $display("FPU: %0d vectors passed", count);
        $finish;
    end
endmodule
