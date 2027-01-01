`timescale 1ns / 1ps

// Wattcore's floating-point unit: the RISC-V F and D operations (IEEE 754),
// multi-cycle. Loads, stores and the register file are in the core.
// Addition, multiplication and the fused forms share one multiply-add path
// with a single rounding; division and square root are one bit per cycle.
//
// Pulse `start` for one cycle and hold the instruction and operands until
// `done`, which is high for one cycle with `result` and `flags`.
module wattcore_fpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,
    input  logic [31:0] ins,          // OP-FP or one of the four fused opcodes
    input  logic [2:0]  frm,          // dynamic rounding mode
    input  logic [63:0] fa,           // f[rs1]
    input  logic [63:0] fb,           // f[rs2]
    input  logic [63:0] fc,           // f[rs3]
    input  logic [63:0] ix,           // x[rs1]
    output logic        legal,        // from ins and frm alone
    output logic        to_int,       // the result goes to an integer register
    output logic        done,
    output logic [63:0] result,
    output logic [4:0]  flags         // NV DZ OF UF NX
);
    localparam logic [2:0] RNE = 0, RTZ = 1, RDN = 2, RUP = 3, RMM = 4;
    localparam logic [4:0] NV = 5'b10000, DZ = 5'b01000;

    // ---------------------------------------------------------------- decode
    wire [6:0] opcode = ins[6:0];
    wire [2:0] f3     = ins[14:12];
    wire [4:0] rs2    = ins[24:20];
    wire [4:0] f5     = ins[31:27];
    wire       dbl    = ins[25];
    wire       op_fp  = opcode == 7'b1010011;
    wire       fused  = opcode == 7'b1000011 || opcode == 7'b1000111 ||
                        opcode == 7'b1001011 || opcode == 7'b1001111;
    wire [2:0] rm     = (f3 == 3'b111) ? frm : f3;
    wire       rm_ok  = rm <= RMM;

    always_comb begin
        legal = 1'b0;
        if (!ins[26]) begin                                  // S or D only
            if (fused) legal = rm_ok;
            else if (op_fp) case (f5)
                5'h00, 5'h01, 5'h02, 5'h03: legal = rm_ok;   // add sub mul div
                5'h0B: legal = rm_ok && rs2 == 0;            // sqrt
                5'h04: legal = f3 <= 2;                      // sign injection
                5'h05: legal = f3 <= 1;                      // min max
                5'h08: legal = rm_ok && rs2 == {4'b0, !dbl}; // between S and D
                5'h14: legal = f3 <= 2;                      // compare
                5'h18, 5'h1A: legal = rm_ok && rs2 <= 3;     // to / from integer
                5'h1C: legal = rs2 == 0 && f3 <= 1;          // move out, class
                5'h1E: legal = rs2 == 0 && f3 == 0;          // move in
                default: legal = 1'b0;
            endcase
        end
    end
    assign to_int = op_fp && (f5 == 5'h14 || f5 == 5'h18 || f5 == 5'h1C);

    // ------------------------------------------------------------- unpacking
    typedef struct packed {
        logic               sign;
        logic               nan;
        logic               snan;
        logic               inf;
        logic               zero;
        logic signed [13:0] exp;      // exponent of the leading one
        logic [52:0]        sig;      // leading one at bit 52 unless zero
    } val_t;

    function automatic logic [7:0] lzc(input logic [128:0] v);
        lzc = 8'd129;
        for (int i = 0; i <= 128; i++) if (v[i]) lzc = 8'(128 - i);
    endfunction

    // A single must be NaN-boxed, else it reads as the canonical NaN.
    function automatic logic [63:0] bits_of(input logic [63:0] r, input logic d);
        bits_of = d ? r : (&r[63:32]) ? {32'b0, r[31:0]} : 64'h7FC0_0000;
    endfunction

    function automatic val_t decode_val(input logic [63:0] bits, input logic d);
        logic [10:0] e;
        logic [51:0] m;
        logic        emax;
        logic [7:0]  shift;
        e    = d ? bits[62:52] : {3'b0, bits[30:23]};
        m    = d ? bits[51:0] : {bits[22:0], 29'b0};
        emax = d ? &bits[62:52] : &bits[30:23];
        decode_val.sign = d ? bits[63] : bits[31];
        decode_val.nan  = emax && m != 0;
        decode_val.snan = emax && m != 0 && !m[51];
        decode_val.inf  = emax && m == 0;
        decode_val.zero = e == 0 && m == 0;
        decode_val.exp  = $signed({3'b0, e}) - (d ? 14'sd1023 : 14'sd127);
        decode_val.sig  = {1'b1, m};
        if (e == 0) begin                                    // subnormal
            shift       = lzc({m, 77'b0}) + 8'd1;
            decode_val.sig  = {1'b0, m} << shift;
            decode_val.exp  = (d ? -14'sd1022 : -14'sd126) - $signed({6'b0, shift});
        end
    endfunction

    wire [63:0] a_bits = bits_of(fa, dbl), b_bits = bits_of(fb, dbl);
    val_t       ua, ub, uc, us;
    assign ua = decode_val(a_bits, dbl);
    assign ub = decode_val(b_bits, dbl);
    assign uc = decode_val(bits_of(fc, dbl), dbl);
    assign us = decode_val(bits_of(fa, !dbl), !dbl);             // source of S<->D

    // ------------------------------------------------------- packed constants
    function automatic logic [63:0] boxed(input logic [63:0] v, input logic d);
        boxed = d ? v : {32'hFFFF_FFFF, v[31:0]};
    endfunction
    function automatic logic [63:0] f_nan(input logic d);
        f_nan = d ? 64'h7FF8_0000_0000_0000 : 64'hFFFF_FFFF_7FC0_0000;
    endfunction
    function automatic logic [63:0] f_inf(input logic s, input logic d);
        f_inf = d ? {s, 11'h7FF, 52'b0} : {32'hFFFF_FFFF, s, 8'hFF, 23'b0};
    endfunction
    function automatic logic [63:0] f_zero(input logic s, input logic d);
        f_zero = d ? {s, 63'b0} : {32'hFFFF_FFFF, s, 31'b0};
    endfunction

    // --------------------------------------------------- one-cycle operations
    wire [63:0] sign_mask = dbl ? 64'h8000_0000_0000_0000 : 64'h0000_0000_8000_0000;
    wire        new_sign  = f3 == 0 ? ub.sign : f3 == 1 ? !ub.sign : ua.sign ^ ub.sign;
    wire [63:0] injected  = (a_bits & ~sign_mask) | (new_sign ? sign_mask : 64'b0);

    wire [63:0] a_mag = a_bits & ~sign_mask, b_mag = b_bits & ~sign_mask;
    wire        both_zero = ua.zero && ub.zero;
    // Total order of non-NaNs, with -0 below +0.
    wire        below = ua.sign != ub.sign ? ua.sign : ua.sign ? a_mag > b_mag : a_mag < b_mag;
    wire        equal = both_zero || a_bits == b_bits;
    wire        less  = !both_zero && below;
    wire        unordered = ua.nan || ub.nan;

    wire [9:0] class_bits = ua.nan ? (ua.snan ? 10'h100 : 10'h200)
        : ua.sign ? (ua.inf ? 10'h001 : ua.zero ? 10'h008
                     : ua.exp < (dbl ? -14'sd1022 : -14'sd126) ? 10'h004 : 10'h002)
                  : (ua.inf ? 10'h080 : ua.zero ? 10'h010
                     : ua.exp < (dbl ? -14'sd1022 : -14'sd126) ? 10'h020 : 10'h040);

    // Float to integer. rs2: 0 w, 1 wu, 2 l, 3 lu.
    wire               long_int = rs2[1], uns = rs2[0];
    wire signed [13:0] down = 14'sd63 - ua.exp;
    wire [127:0]       fixed_in = {ua.sig, 75'b0};
    wire [127:0]       fixed = (down >= 128) ? 128'b0 : fixed_in >> down[6:0];
    wire               fixed_lost = (down >= 128) ? !ua.zero : (fixed << down[6:0]) != fixed_in;
    wire               int_g = fixed[63];
    wire               int_r = |fixed[62:0] || fixed_lost;
    logic              int_inc;
    always_comb begin
        case (rm)
            RNE:     int_inc = int_g && (int_r || fixed[64]);
            RDN:     int_inc = ua.sign && (int_g || int_r);
            RUP:     int_inc = !ua.sign && (int_g || int_r);
            RMM:     int_inc = int_g;
            default: int_inc = 1'b0;
        endcase
        if (ua.zero) int_inc = 1'b0;
    end
    wire [64:0] mag = ua.zero ? 65'b0 : {1'b0, fixed[127:64]} + {64'b0, int_inc};
    wire        neg = ua.sign && !ua.nan;
    wire [64:0] top = uns ? (long_int ? 65'h0_FFFF_FFFF_FFFF_FFFF : 65'h0_0000_0000_FFFF_FFFF)
                          : (long_int ? 65'h0_7FFF_FFFF_FFFF_FFFF : 65'h0_0000_0000_7FFF_FFFF);
    wire [64:0] bottom = uns ? 65'b0 : top + 65'd1;          // magnitude
    wire        out_of_range = ua.nan || ua.inf || (!ua.zero && ua.exp >= 14'sd64) ||
                               mag > (neg ? bottom : top);
    wire [64:0] sat = neg ? -bottom : top;
    wire [64:0] signed_value = out_of_range ? sat : neg ? -mag : mag;
    wire [63:0] int_value = long_int ? signed_value[63:0]
                          : {{32{signed_value[31]}}, signed_value[31:0]};
    wire [4:0]  int_flags = out_of_range ? NV : {4'b0, !ua.zero && (int_g || int_r)};

    // Integer to float.
    wire [63:0] iv = long_int ? ix : uns ? {32'b0, ix[31:0]} : {{32{ix[31]}}, ix[31:0]};
    wire        iv_neg = !uns && iv[63];
    wire [63:0] iv_mag = iv_neg ? -iv : iv;
    wire [7:0]  iv_lz = lzc({iv_mag, 65'b0});

    // ------------------------------------------------ multiply-add operands
    // add/sub are a * 1 + b, mul is a * b + (-)0.
    wire       is_add = op_fp && f5[4:1] == 0;
    wire       is_mul = op_fp && f5 == 5'h02;
    val_t      one, mb, addend;
    wire       negate_product = opcode == 7'b1001011 || opcode == 7'b1001111;
    wire       negate_addend  = opcode == 7'b1000111 || opcode == 7'b1001111;
    wire       product_sign = ua.sign ^ mb.sign ^ negate_product;
    always_comb begin
        one      = '0;
        one.sig  = {1'b1, 52'b0};
        mb       = is_add ? one : ub;
        addend   = is_add ? ub : uc;
        if (is_add) addend.sign = ub.sign ^ f5[0];
        if (fused) addend.sign = uc.sign ^ negate_addend;
        if (is_mul) begin
            addend      = '0;
            addend.zero = 1'b1;
            addend.sign = ua.sign ^ ub.sign;      // the product's sign
        end
    end
    wire bad_product = (ua.inf && mb.zero) || (mb.inf && ua.zero);
    wire product_inf = ua.inf || mb.inf;
    wire product_zero = ua.zero || mb.zero;

    // ------------------------------------------------------------- sequencer
    typedef enum logic [2:0] {IDLE, ALIGN, DIVIDE, SQRT, PACK, ROUND, SPEC} state_t;
    state_t state;

    logic [105:0]       product;
    logic [6:0]         count;
    logic [54:0]        d_rem;
    logic [63:0]        quot;                 // quotient or root
    logic [127:0]       radicand;
    logic [65:0]        s_rem;
    logic signed [13:0] w_exp;
    logic               r_sign, r_sticky, r_dbl;
    logic signed [13:0] r_exp;
    logic [63:0]        r_sig;                // leading one at bit 63
    logic [63:0]        s_result;
    logic [4:0]         s_flags;

    // Alignment and addition of the exact product and the addend.
    wire [127:0]       x_raw = {product, 22'b0};
    wire [127:0]       x_sig = product[105] ? x_raw : x_raw << 1;
    wire signed [13:0] x_exp = w_exp + $signed({13'b0, product[105]});
    wire [127:0]       y_sig = {addend.sig, 75'b0};
    wire               x_big = x_exp > addend.exp || (x_exp == addend.exp && x_sig >= y_sig);
    wire [127:0]       big = x_big ? x_sig : y_sig, small_in = x_big ? y_sig : x_sig;
    wire signed [13:0] big_exp = x_big ? x_exp : addend.exp;
    wire signed [13:0] gap = x_big ? x_exp - addend.exp : addend.exp - x_exp;
    wire [127:0]       small_sh = (gap >= 128) ? 128'b0 : small_in >> gap[6:0];
    wire               lost = (gap >= 128) || (small_sh << gap[6:0]) != small_in;
    wire               subtract = product_sign != addend.sign;
    wire [128:0]       total = subtract ? {1'b0, big} - {1'b0, small_sh} - {128'b0, lost}
                                        : {1'b0, big} + {1'b0, small_sh};
    wire [7:0]         total_lz = lzc(total);
    wire [128:0]       total_norm = total << total_lz;

    // Divide: one quotient bit per cycle.
    wire        d_bit = d_rem >= {2'b0, ub.sig};
    wire [54:0] d_sub = d_bit ? d_rem - {2'b0, ub.sig} : d_rem;
    // Square root: two radicand bits in, one root bit out.
    wire [65:0] s_in = {s_rem[63:0], radicand[127:126]};
    wire [65:0] s_try = {quot[63:0], 2'b01};
    wire        s_bit = s_in >= s_try;
    wire signed [13:0] even_exp = ua.exp - $signed({13'b0, ua.exp[0]});

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
        end else begin
            case (state)
                IDLE: if (start) begin
                    state    <= SPEC;
                    s_flags  <= '0;
                    r_dbl    <= dbl;
                    r_sticky <= 1'b0;
                    if (fused || is_add || is_mul) begin
                        if (ua.nan || mb.nan || addend.nan || bad_product) begin
                            s_result <= f_nan(dbl);
                            s_flags  <= (bad_product || ua.snan || mb.snan || addend.snan) ? NV : '0;
                        end else if (product_inf) begin
                            if (addend.inf && addend.sign != product_sign) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= NV;
                            end else s_result <= f_inf(product_sign, dbl);
                        end else if (addend.inf) begin
                            s_result <= f_inf(addend.sign, dbl);
                        end else if (product_zero && addend.zero) begin
                            s_result <= f_zero(product_sign == addend.sign ? product_sign
                                                                           : rm == RDN, dbl);
                        end else if (product_zero) begin
                            r_sign <= addend.sign;
                            r_exp  <= addend.exp;
                            r_sig  <= {addend.sig, 11'b0};
                            state  <= ROUND;
                        end else begin
                            product <= {53'b0, ua.sig} * {53'b0, mb.sig};
                            w_exp   <= ua.exp + mb.exp;
                            state   <= ALIGN;
                        end
                    end else case (f5)
                        5'h03: begin                                   // divide
                            r_sign <= ua.sign ^ ub.sign;
                            if (ua.nan || ub.nan) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= (ua.snan || ub.snan) ? NV : '0;
                            end else if ((ua.inf && ub.inf) || (ua.zero && ub.zero)) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= NV;
                            end else if (ua.inf) s_result <= f_inf(ua.sign ^ ub.sign, dbl);
                            else if (ub.inf || ua.zero) s_result <= f_zero(ua.sign ^ ub.sign, dbl);
                            else if (ub.zero) begin
                                s_result <= f_inf(ua.sign ^ ub.sign, dbl);
                                s_flags  <= DZ;
                            end else begin
                                w_exp <= ua.exp - ub.exp;
                                d_rem <= {2'b0, ua.sig};
                                count <= 7'd64;
                                state <= DIVIDE;
                            end
                        end
                        5'h0B: begin                                   // square root
                            r_sign <= 1'b0;
                            if (ua.nan) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= ua.snan ? NV : '0;
                            end else if (ua.zero) s_result <= f_zero(ua.sign, dbl);
                            else if (ua.sign) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= NV;
                            end else if (ua.inf) s_result <= f_inf(1'b0, dbl);
                            else begin
                                radicand <= ua.exp[0] ? {ua.sig, 1'b0, 74'b0} : {1'b0, ua.sig, 74'b0};
                                w_exp    <= even_exp >>> 1;
                                s_rem    <= '0;
                                quot     <= '0;
                                count    <= 7'd64;
                                state    <= SQRT;
                            end
                        end
                        5'h04: s_result <= boxed(injected, dbl);
                        5'h05: begin                                   // min, max
                            s_flags <= (ua.snan || ub.snan) ? NV : '0;
                            if (ua.nan && ub.nan) s_result <= f_nan(dbl);
                            else if (ua.nan) s_result <= boxed(b_bits, dbl);
                            else if (ub.nan) s_result <= boxed(a_bits, dbl);
                            else s_result <= boxed((below != f3[0]) ? a_bits : b_bits, dbl);
                        end
                        5'h08: begin                                   // S <-> D
                            if (us.nan) begin
                                s_result <= f_nan(dbl);
                                s_flags  <= us.snan ? NV : '0;
                            end else if (us.inf) s_result <= f_inf(us.sign, dbl);
                            else if (us.zero) s_result <= f_zero(us.sign, dbl);
                            else begin
                                r_sign <= us.sign;
                                r_exp  <= us.exp;
                                r_sig  <= {us.sig, 11'b0};
                                state  <= ROUND;
                            end
                        end
                        5'h14: begin                                   // fle flt feq
                            if (unordered) begin
                                s_result <= 64'b0;
                                s_flags  <= (f3 != 2 || ua.snan || ub.snan) ? NV : '0;
                            end else
                                s_result <= {63'b0, f3 == 2 ? equal : f3 == 1 ? less : less || equal};
                        end
                        5'h18: begin
                            s_result <= int_value;
                            s_flags  <= int_flags;
                        end
                        5'h1A: begin
                            if (iv == 0) s_result <= f_zero(1'b0, dbl);
                            else begin
                                r_sign <= iv_neg;
                                r_exp  <= 14'sd63 - $signed({6'b0, iv_lz});
                                r_sig  <= iv_mag << iv_lz;
                                state  <= ROUND;
                            end
                        end
                        5'h1C: s_result <= f3[0] ? {54'b0, class_bits}
                                         : dbl ? fa : {{32{fa[31]}}, fa[31:0]};
                        default: s_result <= boxed(ix, dbl);           // move in
                    endcase
                end
                ALIGN: begin
                    if (addend.zero) begin
                        r_sign   <= product_sign;
                        r_exp    <= x_exp;
                        r_sig    <= x_sig[127:64];
                        r_sticky <= |x_sig[63:0];
                        state    <= ROUND;
                    end else if (total == 0 && !lost) begin
                        s_result <= f_zero(rm == RDN, dbl);
                        state    <= SPEC;
                    end else begin
                        r_sign   <= x_big ? product_sign : addend.sign;
                        r_exp    <= big_exp + 14'sd1 - $signed({6'b0, total_lz});
                        r_sig    <= total_norm[128:65];
                        r_sticky <= lost || |total_norm[64:0];
                        state    <= ROUND;
                    end
                end
                DIVIDE: begin
                    d_rem <= {d_sub[53:0], 1'b0};
                    quot  <= {quot[62:0], d_bit};
                    count <= count - 7'd1;
                    if (count == 7'd1) state <= PACK;
                end
                SQRT: begin
                    s_rem    <= s_bit ? s_in - s_try : s_in;
                    quot     <= {quot[62:0], s_bit};
                    radicand <= radicand << 2;
                    count    <= count - 7'd1;
                    if (count == 7'd1) state <= PACK;
                end
                PACK: begin
                    r_sig    <= quot[63] ? quot : quot << 1;
                    r_exp    <= w_exp - $signed({13'b0, !quot[63]});
                    r_sticky <= (f5 == 5'h03) ? d_rem != 0 : s_rem != 0;
                    state    <= ROUND;
                end
                default: state <= IDLE;                                // ROUND, SPEC
            endcase
        end
    end

    // -------------------------------------------------------------- rounding
    wire signed [13:0] emin = r_dbl ? -14'sd1022 : -14'sd126;
    wire signed [13:0] emax = r_dbl ? 14'sd1023 : 14'sd127;
    wire signed [13:0] under = emin - r_exp;
    wire [6:0]         denorm = under <= 0 ? 7'd0 : under > 14'sd64 ? 7'd64 : under[6:0];
    wire [127:0]       wide = {r_sig, 64'b0} >> denorm;
    wire [63:0]        sh = wide[127:64];
    wire               sh_lost = |wide[63:0] || r_sticky;

    function automatic logic increment(input logic [2:0] mode, input logic s,
                                       input logic lsb, input logic g, input logic r);
        case (mode)
            RNE:     increment = g && (r || lsb);
            RDN:     increment = s && (g || r);
            RUP:     increment = !s && (g || r);
            RMM:     increment = g;
            default: increment = 1'b0;
        endcase
    endfunction

    wire [52:0] kept = r_dbl ? sh[63:11] : {29'b0, sh[63:40]};
    wire        g_bit = r_dbl ? sh[10] : sh[39];
    wire        rest = (r_dbl ? |sh[9:0] : |sh[38:0]) || sh_lost;
    wire [53:0] rounded = {1'b0, kept} + {53'b0, increment(rm, r_sign, kept[0], g_bit, rest)};
    wire        carry = r_dbl ? rounded[53] : rounded[24];
    wire [53:0] final_sig = carry ? rounded >> 1 : rounded;
    wire signed [13:0] final_exp = (r_exp < emin ? emin : r_exp) + $signed({13'b0, carry});
    wire        normal = r_dbl ? final_sig[52] : final_sig[23];
    wire        overflow = normal && final_exp > emax;
    wire        inexact = g_bit || rest;

    // Underflow is judged after rounding with an unbounded exponent.
    wire        u_ones = r_dbl ? &r_sig[63:11] : &r_sig[63:40];
    wire        u_g = r_dbl ? r_sig[10] : r_sig[39];
    wire        u_r = (r_dbl ? |r_sig[9:0] : |r_sig[38:0]) || r_sticky;
    wire        reaches_normal = r_exp == emin - 14'sd1 && u_ones &&
                                 increment(rm, r_sign, 1'b1, u_g, u_r);
    wire        underflow = r_exp < emin && !reaches_normal && inexact;

    wire signed [13:0] biased = normal ? final_exp + emax : 14'sd0;
    wire        to_inf = rm == RNE || rm == RMM || rm == (r_sign ? RDN : RUP);
    wire [63:0] largest = r_dbl ? {r_sign, 11'h7FE, {52{1'b1}}}
                                : {32'hFFFF_FFFF, r_sign, 8'hFE, {23{1'b1}}};
    wire [63:0] packed_value = r_dbl ? {r_sign, biased[10:0], final_sig[51:0]}
                             : {32'hFFFF_FFFF, r_sign, biased[7:0], final_sig[22:0]};

    assign done   = state == ROUND || state == SPEC;
    assign result = state != ROUND ? s_result
                  : overflow ? (to_inf ? f_inf(r_sign, r_dbl) : largest)
                  : packed_value;
    assign flags  = state != ROUND ? s_flags
                  : overflow ? 5'b00101
                  : {3'b0, underflow, inexact};
endmodule
