`timescale 1ns / 1ps

// One quantum-like core: it keeps the state of four qubits (16 complex
// amplitudes) and applies gates to it. This is ordinary digital logic doing the
// arithmetic of a quantum circuit, not a quantum device, so it gives no quantum
// speed-up; its cost doubles with every qubit.
//
// Numbers are signed fixed point with 14 fraction bits (1.0 = 16384). Each
// amplitude reads as {imaginary[31:16], real[15:0]}.
//
// Registers:
//   0x00 CTRL    write bit 0: stop, and go back to the state |0000>
//   0x04 GATE    write: apply a gate. op[3:0], target qubit [9:8],
//                control qubit [13:12], used when bit 14 is set
//                op 0 X, 1 Y, 2 Z, 3 H, 4 S, 5 S-dagger, 6 T, 7 T-dagger,
//                8 the matrix in 0x20-0x2C, others none
//   0x08 STATUS  bit 0: busy. Writes other than to CTRL are ignored meanwhile.
//   0x0C MEASURE write: pick a basis state by its probability and collapse to it
//   0x10 SEED    write: seed of the random numbers measurement uses
//   0x14 RESULT  the basis state last measured; bit n is qubit n
//   0x20-0x2C    a 2x2 matrix, rows first: m00, m01, m10, m11
//   0x40-0x7C    the amplitudes of basis states 0 to 15
module wattstone_qcore #(
    parameter logic [31:0] SEED = 32'd1
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        we,
    input  logic [7:0]  addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata
);
    localparam logic signed [15:0] ONE = 16'sd16384;
    localparam logic signed [15:0] R2  = 16'sd11585;     // 1 / sqrt(2)

    typedef enum logic [2:0] {IDLE, GATE, TOTAL, DRAW, PICK} state_t;
    state_t state;

    logic signed [15:0] re [16];
    logic signed [15:0] im [16];
    logic [31:0] user [4];       // the matrix of op 8
    logic [31:0] random;
    logic [3:0]  result;

    logic [3:0]  op;
    logic [1:0]  target, control;
    logic        controlled;
    logic [2:0]  pair;           // which of the 8 pairs of amplitudes
    logic [3:0]  step;           // which of its 16 multiplications
    logic [4:0]  scan;           // measurement: amplitude and part

    // ---- The gate's matrix -------------------------------------------------
    logic [31:0] matrix [4];
    always_comb begin
        matrix[0] = {16'd0, ONE};
        matrix[1] = 32'd0;
        matrix[2] = 32'd0;
        matrix[3] = {16'd0, ONE};
        case (op)
            4'd0: begin matrix[0] = 0; matrix[1] = {16'd0, ONE}; matrix[2] = {16'd0, ONE}; matrix[3] = 0; end
            4'd1: begin matrix[0] = 0; matrix[1] = {-ONE, 16'd0}; matrix[2] = {ONE, 16'd0}; matrix[3] = 0; end
            4'd2: matrix[3] = {16'd0, -ONE};
            4'd3: begin
                matrix[0] = {16'd0, R2}; matrix[1] = {16'd0, R2};
                matrix[2] = {16'd0, R2}; matrix[3] = {16'd0, -R2};
            end
            4'd4: matrix[3] = {ONE, 16'd0};
            4'd5: matrix[3] = {-ONE, 16'd0};
            4'd6: matrix[3] = {R2, R2};
            4'd7: matrix[3] = {-R2, R2};
            4'd8: begin matrix[0] = user[0]; matrix[1] = user[1]; matrix[2] = user[2]; matrix[3] = user[3]; end
            default: ;
        endcase
    end

    // ---- Which amplitudes make up the pair ---------------------------------
    // i0 is the pair number with a 0 inserted at the target qubit's bit.
    wire [3:0] below = (4'd1 << target) - 4'd1;
    wire [3:0] i0 = ({1'b0, pair} & below) | (({1'b0, pair} & ~below) << 1);
    wire [3:0] i1 = i0 | (4'd1 << target);
    wire       skip = controlled && !i0[control];

    // ---- The one multiplier ------------------------------------------------
    // Step {j, q}: part j[0] (real, imaginary) of new amplitude j[1] takes four
    // products, two with each old amplitude q[1].
    wire                part    = step[2];
    wire [31:0]         element = matrix[{step[3], step[1]}];
    wire [3:0]          source  = step[1] ? i1 : i0;
    wire signed [15:0]  factor_m = step[0] ? element[31:16] : element[15:0];
    wire signed [15:0]  factor_x = (part ^ step[0]) ? im[source] : re[source];
    wire                negate   = !part && step[0];

    wire                measuring = state == TOTAL || state == PICK;
    wire signed [15:0]  square   = scan[0] ? im[scan[4:1]] : re[scan[4:1]];
    wire signed [15:0]  mul_a    = measuring ? square : factor_m;
    wire signed [15:0]  mul_b    = measuring ? square : factor_x;
    wire signed [31:0]  product  = mul_a * mul_b;

    // ---- Gate accumulator and rounding -------------------------------------
    logic signed [35:0] sum;
    wire signed [35:0] term = negate ? -36'(product) : 36'(product);
    wire signed [35:0] next = (step[1:0] == 2'd0 ? 36'sd0 : sum) + term;
    wire signed [35:0] rounded = (next + 36'sd8192) >>> 14;
    wire signed [15:0] clipped = rounded > 36'sd32767 ? 16'sh7FFF :
                                 rounded < -36'sd32768 ? 16'sh8000 : rounded[15:0];
    logic signed [15:0] held [3];          // the first three results of a pair

    // ---- Measurement -------------------------------------------------------
    // The probability of a basis state is (re^2 + im^2) / 16.
    logic [31:0] first;                    // re^2, waiting for im^2
    logic [31:0] total, cumulative, draw;
    wire  [31:0] probability = 32'((33'(first) + 33'(product[31:0])) >> 4);
    // All ones up to the highest one of total - 1.
    logic [31:0] mask;
    always_comb begin
        mask = total == 0 ? 32'd0 : total - 32'd1;
        mask |= mask >> 1;
        mask |= mask >> 2;
        mask |= mask >> 4;
        mask |= mask >> 8;
        mask |= mask >> 16;
    end
    logic [31:0] r1, r2, r3;               // xorshift32
    always_comb begin
        r1 = random ^ (random << 13);
        r2 = r1 ^ (r1 >> 17);
        r3 = r2 ^ (r2 << 5);
    end

    wire busy = state != IDLE;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            for (int i = 0; i < 16; i++) begin re[i] <= i == 0 ? ONE : 16'sd0; im[i] <= 16'sd0; end
            for (int i = 0; i < 4; i++) user[i] <= 32'd0;
            random <= SEED;
            result <= 4'd0;
            op <= 4'd0; target <= 2'd0; control <= 2'd0; controlled <= 1'b0;
            pair <= 3'd0; step <= 4'd0; scan <= 5'd0;
            sum <= 36'sd0;
            for (int i = 0; i < 3; i++) held[i] <= 16'sd0;
            first <= 32'd0; total <= 32'd0; cumulative <= 32'd0; draw <= 32'd0;
        end else if (we && addr == 8'h00 && wdata[0]) begin
            state <= IDLE;
            for (int i = 0; i < 16; i++) begin re[i] <= i == 0 ? ONE : 16'sd0; im[i] <= 16'sd0; end
            result <= 4'd0;
        end else begin
            case (state)
                IDLE: if (we) begin
                    if (addr == 8'h04) begin
                        op <= wdata[3:0];
                        target <= wdata[9:8];
                        control <= wdata[13:12];
                        controlled <= wdata[14];
                        pair <= 3'd0;
                        step <= 4'd0;
                        state <= GATE;
                    end
                    if (addr == 8'h0C) begin
                        scan <= 5'd0;
                        total <= 32'd0;
                        state <= TOTAL;
                    end
                    if (addr == 8'h10) random <= wdata == 0 ? 32'd1 : wdata;
                    if (addr[7:4] == 4'h2 && addr[1:0] == 2'b00) user[addr[3:2]] <= wdata;
                end

                GATE: begin
                    if (skip) begin
                        pair <= pair + 3'd1;
                        if (pair == 3'd7) state <= IDLE;
                    end else begin
                        sum <= next;
                        step <= step + 4'd1;
                        if (step == 4'd3)  held[0] <= clipped;
                        if (step == 4'd7)  held[1] <= clipped;
                        if (step == 4'd11) held[2] <= clipped;
                        if (step == 4'd15) begin
                            re[i0] <= held[0]; im[i0] <= held[1];
                            re[i1] <= held[2]; im[i1] <= clipped;
                            pair <= pair + 3'd1;
                            if (pair == 3'd7) state <= IDLE;
                        end
                    end
                end

                TOTAL: begin
                    scan <= scan + 5'd1;
                    if (!scan[0]) first <= product[31:0];
                    else total <= total + probability;
                    if (scan == 5'd31) state <= DRAW;
                end

                // Numbers below the total are drawn until one is, so that
                // none is likelier than another.
                DRAW: begin
                    random <= r3;
                    draw <= r3 & mask;
                    if (total == 0 || (r3 & mask) < total) begin
                        cumulative <= 32'd0;
                        scan <= 5'd0;
                        state <= PICK;
                    end
                end

                PICK: begin
                    scan <= scan + 5'd1;
                    if (!scan[0]) first <= product[31:0];
                    else begin
                        cumulative <= cumulative + probability;
                        if (total == 0 || draw < cumulative + probability) begin
                            result <= total == 0 ? 4'd0 : scan[4:1];
                            for (int i = 0; i < 16; i++) begin
                                re[i] <= 4'(i) == (total == 0 ? 4'd0 : scan[4:1]) ? ONE : 16'sd0;
                                im[i] <= 16'sd0;
                            end
                            state <= IDLE;
                        end
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

    always_comb begin
        rdata = 32'd0;
        if (addr[7:6] == 2'b01) rdata = {im[addr[5:2]], re[addr[5:2]]};
        else if (addr == 8'h08) rdata = {31'd0, busy};
        else if (addr == 8'h10) rdata = random;
        else if (addr == 8'h14) rdata = {28'd0, result};
        else if (addr[7:4] == 4'h2) rdata = user[addr[3:2]];
    end
endmodule
