`timescale 1ns / 1ps

// Wattcore: Wattstone's own RISC-V core, written from the RISC-V specification.
// RV64IMAC, Zicsr, Zifencei, and the B extension (Zba, Zbb, Zbs); machine,
// supervisor and user modes; Sv39 virtual memory; traps, delegation and
// interrupts.
// Multi-cycle (not pipelined). Has a small instruction cache and a write-through,
// read-allocate data cache. Because the data cache is write-through, DRAM (and
// the shared system level cache) always holds the latest data the core wrote,
// so the accelerators always see fresh input; accelerator writes only make
// core-side lines stale, so software invalidates the data cache (through the
// system control block) before reading accelerator output.
// Hardware handles misaligned loads and stores (each half translated on its
// own); atomic instructions must be naturally aligned, as the spec requires.
// Physical memory protection: 16 PMP entries, TOR/NA4/NAPOT matching, grain
// four bytes, priority by entry number; locked entries bind machine mode too.
// Not implemented: debug triggers, ASIDs in the TLB, and hardware A/D bit
// updates (a clear bit page-faults, as Svade allows).
module wattcore #(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter bit ICACHE = 1,        // 4 KB direct-mapped, DRAM only
    parameter int ICACHE_LINES = 512, // 8-byte lines, power of two
    parameter bit DCACHE = 1,        // 4 KB write-through, DRAM only
    parameter int DCACHE_LINES = 512, // 8-byte lines, power of two
    parameter bit HW_MISALIGNED = 1,  // two-step misaligned loads/stores
    parameter int PMP_ENTRIES = 16,   // CSR list below assumes sixteen
    parameter bit PMP_STRICT = 1      // deny S/U accesses matching no entry
)(
    input  logic        clk,
    input  logic        rst_n,

    // Level-sensitive interrupts.
    input  logic        irq_soft,
    input  logic        irq_timer,
    input  logic        irq_ext,     // machine external
    input  logic        irq_ext_s,   // supervisor external
    input  logic [63:0] mtime,       // read through the time CSR
    input  logic        dc_inv,      // invalidate the whole data cache

    // One outstanding access; valid is held until ready.
    output logic        mem_valid,
    input  logic        mem_ready,
    output logic [63:0] mem_addr,
    output logic [63:0] mem_wdata,
    output logic [7:0]  mem_wstrb,   // zero for reads
    input  logic [63:0] mem_rdata    // the aligned 8 bytes around mem_addr
);
    typedef enum logic [2:0] {FETCH, FETCH2, EXEC, MEM, MEM2, DIV, AMOW, WALK} state_t;
    state_t state, ret;            // ret: state to resume after a page walk
    state_t acting;                // the state whose access is being served
    assign acting = (state == WALK) ? ret : state;

    logic [63:0] pc;
    logic [31:0] ir;
    logic        ir_short;      // the current instruction is 16 bits long
    logic [15:0] ir_raw;        // its encoding, for mtval
    logic [15:0] ir_low;        // first half of an instruction split across words
    logic [63:0] regs [32];

    // ---------------------------------------------------------------- decode
    wire [6:0] opcode = ir[6:0];
    wire [4:0] rd     = ir[11:7];
    wire [2:0] f3     = ir[14:12];
    wire [4:0] rs1    = ir[19:15];
    wire [4:0] rs2    = ir[24:20];
    wire [6:0] f7     = ir[31:25];

    wire [63:0] imm_i = {{52{ir[31]}}, ir[31:20]};
    wire [63:0] imm_s = {{52{ir[31]}}, ir[31:25], ir[11:7]};
    wire [63:0] imm_b = {{52{ir[31]}}, ir[7], ir[30:25], ir[11:8], 1'b0};
    wire [63:0] imm_u = {{32{ir[31]}}, ir[31:12], 12'b0};
    wire [63:0] imm_j = {{44{ir[31]}}, ir[19:12], ir[20], ir[30:21], 1'b0};

    wire [63:0] a = (rs1 == 0) ? 64'b0 : regs[rs1];
    wire [63:0] b = (rs2 == 0) ? 64'b0 : regs[rs2];

    wire is_lui    = opcode == 7'b0110111;
    wire is_auipc  = opcode == 7'b0010111;
    wire is_jal    = opcode == 7'b1101111;
    wire is_jalr   = opcode == 7'b1100111 && f3 == 0;
    wire is_branch = opcode == 7'b1100011;
    wire is_load   = opcode == 7'b0000011;
    wire is_store  = opcode == 7'b0100011;
    wire is_opimm  = opcode == 7'b0010011;
    wire is_opimmw = opcode == 7'b0011011;
    wire is_op     = opcode == 7'b0110011;
    wire is_opw    = opcode == 7'b0111011;
    wire is_fence  = opcode == 7'b0001111 && f3[2:1] == 0;  // f3=1 is fence.i
    wire is_amo    = opcode == 7'b0101111 && f3[2:1] == 2'b01;
    wire [4:0] f5  = ir[31:27];
    wire is_lr     = is_amo && f5 == 5'b00010;
    wire is_sc     = is_amo && f5 == 5'b00011;
    wire amo_legal = (is_lr && rs2 == 0) || is_sc || f5 == 5'b00001 || f5[1:0] == 2'b00;
    wire is_system = opcode == 7'b1110011;

    wire is_reg    = is_op || is_opw;
    wire is_word   = is_opimmw || is_opw;
    wire is_muldiv = is_reg && f7 == 7'b0000001;
    wire is_mul    = is_muldiv && !f3[2] && (!is_opw || f3 == 0);
    wire is_divrem = is_muldiv && f3[2];
    wire is_alu    = is_opimm || is_opimmw || (is_reg && !is_muldiv);

    // ------------------------------------------------------------------- ALU
    wire [63:0] x     = a;
    wire [63:0] y     = is_reg ? b : imm_i;
    wire        is_sub = is_reg && f7[5];
    wire        arith  = ir[30];
    wire [5:0]  shamt  = is_word ? {1'b0, y[4:0]} : y[5:0];
    wire [63:0] sr_in  = !is_word ? x : arith ? {{32{x[31]}}, x[31:0]} : {32'b0, x[31:0]};

    logic [63:0] alu_raw;
    always_comb begin
        case (f3)
            3'b000:  alu_raw = is_sub ? x - y : x + y;
            3'b001:  alu_raw = x << shamt;
            3'b010:  alu_raw = {63'b0, $signed(x) < $signed(y)};
            3'b011:  alu_raw = {63'b0, x < y};
            3'b100:  alu_raw = x ^ y;
            3'b101:  alu_raw = arith ? $unsigned($signed(sr_in) >>> shamt) : sr_in >> shamt;
            3'b110:  alu_raw = x | y;
            default: alu_raw = x & y;
        endcase
    end
    wire [63:0] alu = is_word ? {{32{alu_raw[31]}}, alu_raw[31:0]} : alu_raw;

    // Which funct7 / shift encodings exist.
    logic alu_legal;
    always_comb begin
        if (is_reg)
            alu_legal = (f7 == 0 || (f7 == 7'b0100000 && (f3 == 0 || f3 == 5))) &&
                        (!is_opw || f3 == 0 || f3 == 1 || f3 == 5);
        else if (f3 == 1)
            alu_legal = is_word ? f7 == 0 : ir[31:26] == 0;
        else if (f3 == 5)
            alu_legal = is_word ? (f7 == 0 || f7 == 7'b0100000)
                                : (ir[31:26] == 0 || ir[31:26] == 6'b010000);
        else
            alu_legal = !is_word || f3 == 0;
    end

    // ------------------------------------------ bit manipulation (Zba/Zbb/Zbs)
    // The B extension.  Encodings are matched exactly; anything else stays
    // illegal through the rules above.  Register forms key on the full
    // funct7; immediate forms on funct6 (ir[31:26]) because RV64 shifts
    // take a six-bit amount in ir[25:20].
    typedef enum logic [5:0] {
        BM_NONE, BM_ANDN, BM_ORN, BM_XNOR, BM_MIN, BM_MINU, BM_MAX, BM_MAXU,
        BM_ROL, BM_ROR, BM_RORI, BM_ZEXTH, BM_SH1ADD, BM_SH2ADD, BM_SH3ADD,
        BM_CLZ, BM_CTZ, BM_CPOP, BM_SEXTB, BM_SEXTH, BM_ORCB, BM_REV8,
        BM_CLZW, BM_CTZW, BM_CPOPW, BM_ROLW, BM_RORW, BM_RORIW,
        BM_BSET, BM_BSETI, BM_BCLR, BM_BCLRI, BM_BINV, BM_BINVI,
        BM_BEXT, BM_BEXTI,
        BM_ADDUW, BM_SH1ADDUW, BM_SH2ADDUW, BM_SH3ADDUW, BM_SLLIUW
    } bm_op_t;
    bm_op_t bm_op;
    wire    is_bm = bm_op != BM_NONE;
    wire [5:0] bm_sh = ir[25:20];      // immediate shift amount

    function automatic logic [63:0] clz64(logic [63:0] v);
        clz64 = 64;
        for (int i = 63; i >= 0; i--)
            if (clz64 == 64 && v[i]) clz64 = 63 - i;
    endfunction
    function automatic logic [63:0] ctz64(logic [63:0] v);
        ctz64 = 64;
        for (int i = 0; i < 64; i++)
            if (ctz64 == 64 && v[i]) ctz64 = i;
    endfunction
    function automatic logic [31:0] clz32(logic [31:0] v);
        clz32 = 32;
        for (int i = 31; i >= 0; i--)
            if (clz32 == 32 && v[i]) clz32 = 31 - i;
    endfunction
    function automatic logic [31:0] ctz32(logic [31:0] v);
        ctz32 = 32;
        for (int i = 0; i < 32; i++)
            if (ctz32 == 32 && v[i]) ctz32 = i;
    endfunction
    function automatic logic [63:0] rol64(logic [63:0] v, logic [5:0] s);
        rol64 = (v << s) | (v >> ((6'd64 - s) & 6'd63));
    endfunction
    function automatic logic [63:0] ror64(logic [63:0] v, logic [5:0] s);
        ror64 = (v >> s) | (v << ((6'd64 - s) & 6'd63));
    endfunction
    function automatic logic [31:0] rol32(logic [31:0] v, logic [4:0] s);
        rol32 = (v << s) | (v >> ((5'd32 - s) & 5'd31));
    endfunction
    function automatic logic [31:0] ror32(logic [31:0] v, logic [4:0] s);
        ror32 = (v >> s) | (v << ((5'd32 - s) & 5'd31));
    endfunction
    function automatic logic [63:0] sext32f(logic [31:0] v);
        sext32f = {{32{v[31]}}, v};
    endfunction

    always_comb begin
        bm_op = BM_NONE;
        if (!is_muldiv) begin
            case (opcode)
                7'b0110011:                                    // OP
                    case (f7)
                        7'b0100000:
                            case (f3)
                                3'b100:   bm_op = BM_XNOR;
                                3'b110:   bm_op = BM_ORN;
                                3'b111:   bm_op = BM_ANDN;
                                default:  ;
                            endcase
                        7'b0000101:
                            case (f3)
                                3'b100:   bm_op = BM_MIN;
                                3'b101:   bm_op = BM_MINU;
                                3'b110:   bm_op = BM_MAX;
                                3'b111:   bm_op = BM_MAXU;
                                default:  ;
                            endcase
                        7'b0010000:                            // Zba
                            case (f3)
                                3'b010:   bm_op = BM_SH1ADD;
                                3'b100:   bm_op = BM_SH2ADD;
                                3'b110:   bm_op = BM_SH3ADD;
                                default:  ;
                            endcase
                        7'b0110000:
                            case (f3)
                                3'b001:   bm_op = BM_ROL;
                                3'b101:   bm_op = BM_ROR;
                                default:  ;
                            endcase
                        7'b0010100: if (f3 == 3'b001) bm_op = BM_BSET;   // Zbs
                        7'b0100100: bm_op = (f3 == 3'b001) ? BM_BCLR
                                           : (f3 == 3'b101) ? BM_BEXT : BM_NONE;
                        7'b0110100: if (f3 == 3'b001) bm_op = BM_BINV;
                        default:  ;
                    endcase
                7'b0111011:                                    // OP-32
                    case (f7)
                        7'b0000100:
                            if (f3 == 3'b000)                    bm_op = BM_ADDUW;
                            else if (f3 == 3'b100 && rs2 == 0)   bm_op = BM_ZEXTH;
                        7'b0010000:                            // Zba
                            case (f3)
                                3'b010:   bm_op = BM_SH1ADDUW;
                                3'b100:   bm_op = BM_SH2ADDUW;
                                3'b110:   bm_op = BM_SH3ADDUW;
                                default:  ;
                            endcase
                        7'b0110000:
                            case (f3)
                                3'b001:   bm_op = BM_ROLW;
                                3'b101:   bm_op = BM_RORW;
                                default:  ;
                            endcase
                        default:  ;
                    endcase
                7'b0010011:                                    // OP-IMM
                    if (f3 == 3'b001) begin
                        if (ir[31:26] == 6'b011000) begin        // Zbb unary
                            case (rs2)
                                5'b00000:  bm_op = BM_CLZ;
                                5'b00001:  bm_op = BM_CTZ;
                                5'b00010:  bm_op = BM_CPOP;
                                5'b00100:  bm_op = BM_SEXTB;
                                5'b00101:  bm_op = BM_SEXTH;
                                default:   ;
                            endcase
                        end else
                            case (ir[31:26])                     // Zbs
                                6'b001010: bm_op = BM_BSETI;
                                6'b010010: bm_op = BM_BCLRI;
                                6'b011010: bm_op = BM_BINVI;
                                default:   ;
                            endcase
                    end else if (f3 == 3'b101) begin
                        if (ir[31:26] == 6'b011000)              bm_op = BM_RORI;
                        else if (ir[31:26] == 6'b010010)         bm_op = BM_BEXTI;
                        else if (ir[31:20] == 12'h287)           bm_op = BM_ORCB;
                        else if (ir[31:20] == 12'h6b8)           bm_op = BM_REV8;
                    end
                7'b0011011:                                    // OP-IMM-32
                    if (f3 == 3'b001) begin
                        if (ir[31:26] == 6'b000010)              bm_op = BM_SLLIUW;
                        else if (ir[31:26] == 6'b011000) begin
                            case (rs2)                           // Zbb unary, word
                                5'b00000:  bm_op = BM_CLZW;
                                5'b00001:  bm_op = BM_CTZW;
                                5'b00010:  bm_op = BM_CPOPW;
                                default:   ;
                            endcase
                        end
                    end else if (f3 == 3'b101 && ir[31:26] == 6'b011000) begin
                        bm_op = BM_RORIW;
                    end
                default:  ;
            endcase
        end
    end

    logic [63:0] bm_res;
    always_comb begin
        case (bm_op)
            BM_ANDN:     bm_res = a & ~b;
            BM_ORN:      bm_res = a | ~b;
            BM_XNOR:     bm_res = ~(a ^ b);
            BM_MIN:      bm_res = $signed(a) <  $signed(b) ? a : b;
            BM_MINU:     bm_res = a <  b ? a : b;
            BM_MAX:      bm_res = $signed(a) >= $signed(b) ? a : b;
            BM_MAXU:     bm_res = a >= b ? a : b;
            BM_ROL:      bm_res = rol64(a, b[5:0]);
            BM_ROR:      bm_res = ror64(a, b[5:0]);
            BM_RORI:     bm_res = ror64(a, bm_sh);
            BM_ZEXTH:    bm_res = {32'b0, a[15:0]};
            BM_SH1ADD:   bm_res = (a << 1) + b;
            BM_SH2ADD:   bm_res = (a << 2) + b;
            BM_SH3ADD:   bm_res = (a << 3) + b;
            BM_CLZ:      bm_res = clz64(a);
            BM_CTZ:      bm_res = ctz64(a);
            BM_CPOP:     bm_res = 64'($countones(a));
            BM_SEXTB:    bm_res = {{56{a[7]}},  a[7:0]};
            BM_SEXTH:    bm_res = {{48{a[15]}}, a[15:0]};
            BM_ORCB:     bm_res = {{8{|a[63:56]}}, {8{|a[55:48]}},
                                {8{|a[47:40]}},  {8{|a[39:32]}},
                                {8{|a[31:24]}},  {8{|a[23:16]}},
                                {8{|a[15:8]}},   {8{|a[7:0]}}};
            BM_REV8:     bm_res = {a[7:0], a[15:8], a[23:16], a[31:24],
                                a[39:32], a[47:40], a[55:48], a[63:56]};
            BM_CLZW:     bm_res = {{32{1'b0}}, clz32(a[31:0])};
            BM_CTZW:     bm_res = {{32{1'b0}}, ctz32(a[31:0])};
            BM_CPOPW:    bm_res = {{32{1'b0}}, 32'($countones(a[31:0]))};
            BM_ROLW:     bm_res = sext32f(rol32(a[31:0], b[4:0]));
            BM_RORW:     bm_res = sext32f(ror32(a[31:0], b[4:0]));
            BM_RORIW:    bm_res = sext32f(ror32(a[31:0], bm_sh[4:0]));
            BM_BSET:     bm_res = a |  (64'd1 << b[5:0]);
            BM_BSETI:    bm_res = a |  (64'd1 << bm_sh);
            BM_BCLR:     bm_res = a & ~(64'd1 << b[5:0]);
            BM_BCLRI:    bm_res = a & ~(64'd1 << bm_sh);
            BM_BINV:     bm_res = a ^  (64'd1 << b[5:0]);
            BM_BINVI:    bm_res = a ^  (64'd1 << bm_sh);
            BM_BEXT:     bm_res = {63'b0, a[b[5:0]]};
            BM_BEXTI:    bm_res = {63'b0, a[bm_sh]};
            BM_ADDUW:    bm_res = {32'b0, a[31:0]} + b;
            BM_SH1ADDUW: bm_res = ({32'b0, a[31:0]} << 1) + b;
            BM_SH2ADDUW: bm_res = ({32'b0, a[31:0]} << 2) + b;
            BM_SH3ADDUW: bm_res = ({32'b0, a[31:0]} << 3) + b;
            BM_SLLIUW:   bm_res = {32'b0, a[31:0]} << bm_sh;
            default:     bm_res = alu;
        endcase
    end

    // -------------------------------------------------------------- multiply
    wire a_signed = f3 == 3'b001 || f3 == 3'b010;
    wire b_signed = f3 == 3'b001;
    wire signed [129:0] ma = $signed({{66{a_signed && a[63]}}, a});
    wire signed [129:0] mb = $signed({{66{b_signed && b[63]}}, b});
    wire signed [129:0] prod = ma * mb;
    wire [63:0] mul_res = is_opw ? {{32{prod[31]}}, prod[31:0]}
                        : (f3 == 0) ? prod[63:0] : prod[127:64];

    // ---------------------------------------------------------------- divide
    wire div_signed = !f3[0];
    wire [63:0] dividend = !is_opw ? a : {{32{div_signed && a[31]}}, a[31:0]};
    wire [63:0] divisor  = !is_opw ? b : {{32{div_signed && b[31]}}, b[31:0]};
    wire neg_n = div_signed && dividend[63];
    wire neg_d = div_signed && divisor[63];

    logic [63:0] d_quot, d_rem, d_div;
    logic [6:0]  d_count;
    logic        d_neg_q, d_neg_r;
    wire [64:0]  d_shift = {d_rem, d_quot[63]};
    wire [64:0]  d_diff  = d_shift - {1'b0, d_div};

    wire [63:0] q_signed = d_neg_q ? -d_quot : d_quot;
    wire [63:0] r_signed = d_neg_r ? -d_rem : d_rem;
    wire [63:0] div_raw  = f3[1] ? r_signed : q_signed;
    wire [63:0] div_res  = is_opw ? {{32{div_raw[31]}}, div_raw[31:0]} : div_raw;

    // -------------------------------------------------------------- branches
    logic taken;
    always_comb begin
        case (f3)
            3'b000:  taken = a == b;
            3'b001:  taken = a != b;
            3'b100:  taken = $signed(a) < $signed(b);
            3'b101:  taken = $signed(a) >= $signed(b);
            3'b110:  taken = a < b;
            3'b111:  taken = a >= b;
            default: taken = 1'b0;
        endcase
    end
    wire branch_legal = f3 != 2 && f3 != 3;

    wire [63:0] pc_next = pc + (ir_short ? 64'd2 : 64'd4);
    wire [63:0] target = is_jal ? pc + imm_j
                       : is_jalr ? (a + imm_i) & ~64'd1
                       : (is_branch && taken) ? pc + imm_b
                       : pc_next;

    // ------------------------------------------------------------ load/store
    wire [63:0] ea = a + (is_amo ? 64'd0 : is_store ? imm_s : imm_i);
    wire misaligned = (f3[1:0] == 2'b01 && ea[0]) ||
                      (f3[1:0] == 2'b10 && ea[1:0] != 0) ||
                      (f3[1:0] == 2'b11 && ea[2:0] != 0);
    wire mem_legal = is_store ? !f3[2] : f3 != 3'b111;
    wire [7:0] size_mask = f3[1:0] == 0 ? 8'h01 : f3[1:0] == 1 ? 8'h03
                         : f3[1:0] == 2 ? 8'h0F : 8'hFF;
    // A misaligned access whose bytes spill into the next 8-byte word takes a
    // second memory access (state MEM2).  Atomics stay naturally aligned, as
    // the spec requires, so only plain loads and stores use the two-step path.
    wire [3:0] nbytes = f3[1:0] == 0 ? 4'd1 : f3[1:0] == 1 ? 4'd2
                      : f3[1:0] == 2 ? 4'd4 : 4'd8;
    wire crossing_raw = (is_load || is_store) &&
                        ({1'b0, ea[2:0]} + nbytes) > 4'd8;
    wire crossing = crossing_raw && HW_MISALIGNED;
    wire [3:0] first_bytes = 4'd8 - {1'b0, ea[2:0]};    // bytes from word one
    wire [63:0] ea2 = {ea[63:3], 3'b000} + 64'd8;       // address of word two
    wire [7:0]  strb1  = size_mask << ea[2:0];          // store half one
    wire [7:0]  strb2  = size_mask >> first_bytes;      // store half two
    wire [63:0] wdata2 = b >> {first_bytes, 3'b000};
    // The low bytes of a misaligned load that arrived in the first word.
    logic [63:0] mis_part;

    // Reservation for load-reserved / store-conditional.
    logic        res_valid;
    logic [63:0] res_addr;
    wire         sc_ok = res_valid && res_addr == ea;

    // Read-modify-write: old value from memory, combined with rs2.
    logic [63:0] amo_old;
    wire [63:0]  amo_src = f3[0] ? b : {{32{b[31]}}, b[31:0]};
    logic [63:0] amo_new;
    always_comb begin
        case (f5)
            5'b00000: amo_new = amo_old + amo_src;
            5'b00100: amo_new = amo_old ^ amo_src;
            5'b01100: amo_new = amo_old & amo_src;
            5'b01000: amo_new = amo_old | amo_src;
            5'b10000: amo_new = $signed(amo_old) < $signed(amo_src) ? amo_old : amo_src;
            5'b10100: amo_new = $signed(amo_old) > $signed(amo_src) ? amo_old : amo_src;
            5'b11000: amo_new = amo_old < amo_src ? amo_old : amo_src;
            5'b11100: amo_new = amo_old > amo_src ? amo_old : amo_src;
            default:  amo_new = amo_src;                              // swap
        endcase
    end

    // ------------------------------------------------------- address translation
    logic [1:0]  priv;                  // 0 = user, 1 = supervisor, 3 = machine
    logic        sie_bit, mie_bit, spie_bit, mpie_bit, spp, mprv, sum, mxr, tvm, tw, tsr;
    logic [1:0]  mpp;
    logic [63:0] satp;

    wire fetching  = acting == FETCH || acting == FETCH2;
    wire data_acc  = acting == MEM || acting == MEM2 || acting == AMOW;
    wire accessing = fetching || data_acc;
    // An instruction that straddles two 8-byte words takes a second fetch;
    // a misaligned access that crosses a word boundary takes a second data
    // access, and each half is translated on its own.
    wire [63:0] fetch_addr = (acting == FETCH2) ? pc + 64'd2 : pc;
    wire [63:0] ea_cur = (acting == MEM2) ? ea2 : ea;
    wire [63:0] va = fetching ? fetch_addr : ea_cur;
    wire need_write = is_store || is_sc || (is_amo && !is_lr);
    wire [63:0] fault_cause = fetching ? 64'd12 : need_write ? 64'd15 : 64'd13;

    wire [1:0] acc_priv  = (!fetching && mprv) ? mpp : priv;
    wire       translate = satp[63:60] == 4'd8 && acc_priv != 2'd3;
    wire       canonical = va[63:39] == {25{va[38]}};

    localparam int TLB = 16;
    logic [TLB-1:0] tlb_valid;
    logic [26:0]    tlb_vpn   [TLB];
    logic [43:0]    tlb_ppn   [TLB];
    logic [7:0]     tlb_flags [TLB];    // D A G U X W R V
    logic [1:0]     tlb_level [TLB];    // 0 = 4 KB, 1 = 2 MB, 2 = 1 GB
    logic [3:0]     tlb_next;

    logic        hit;
    logic [7:0]  hit_flags;
    logic [55:0] hit_pa;
    always_comb begin
        hit       = 1'b0;
        hit_flags = '0;
        hit_pa    = '0;
        for (int i = 0; i < TLB; i++) begin
            if (tlb_valid[i] && tlb_vpn[i][26:18] == va[38:30] &&
                (tlb_level[i] == 2 || tlb_vpn[i][17:9] == va[29:21]) &&
                (tlb_level[i] != 0 || tlb_vpn[i][8:0] == va[20:12])) begin
                hit       = 1'b1;
                hit_flags = tlb_flags[i];
                case (tlb_level[i])
                    2'd2:    hit_pa = {tlb_ppn[i][43:18], va[29:0]};
                    2'd1:    hit_pa = {tlb_ppn[i][43:9], va[20:0]};
                    default: hit_pa = {tlb_ppn[i], va[11:0]};
                endcase
            end
        end
    end

    wire f_r = hit_flags[1], f_w = hit_flags[2], f_x = hit_flags[3];
    wire f_u = hit_flags[4], f_a = hit_flags[6], f_d = hit_flags[7];
    wire user_ok = (acc_priv == 2'd0) ? f_u : (!f_u || (sum && !fetching));
    wire kind_ok = fetching ? f_x : need_write ? (f_w && f_d) : (f_r || (mxr && f_x));
    wire perm    = user_ok && kind_ok && f_a;

    wire [63:0] pa        = translate ? {8'b0, hit_pa} : va;
    wire        tx_ok     = !translate || (canonical && hit && perm);
    wire        live      = state != WALK && accessing;
    wire        hit_fault = live && translate && (!canonical || (hit && !perm));
    wire        need_walk = live && translate && canonical && !hit;

    // ------------------------------------------------------ PMP (physical
    // memory protection).  TOR / NA4 / NAPOT matching, grain four bytes,
    // priority by entry number (the lowest matching entry wins).  Machine
    // mode bypasses entries without the lock bit; locked entries bind
    // every mode.  An access matching no entry is allowed in machine mode
    // and, when PMP_STRICT, denied in supervisor and user mode.
    logic [7:0]  pmpcfg  [PMP_ENTRIES];
    logic [63:0] pmpaddr [PMP_ENTRIES];

    // The lowest-numbered entry whose region contains a, or PMP_ENTRIES
    // when none does.
    function automatic logic [4:0] pmp_entry(input logic [67:0] a);
        logic [4:0]  sel;
        logic [6:0]  t;                 // trailing ones of pmpaddr
        logic [63:0] mask;
        logic [67:0] lo, hi, base, top;
        sel = 5'(PMP_ENTRIES);
        // Scan from the highest entry down so the lowest number wins.
        for (int i = PMP_ENTRIES - 1; i >= 0; i--) begin
            t = 7'd0;
            for (int b = 0; b < 64; b++)
                if (pmpaddr[i][b] && t == b) t = t + 7'd1;
            // NAPOT keeps everything above the trailing-one run, its
            // terminating zero bit included; all sixty-four ones covers
            // the whole address space from zero.
            mask = (t == 7'd64) ? '0 : ~((64'd1 << t) - 64'd1);
            lo = 68'd0;
            if (i != 0) lo = {pmpaddr[i-1], 2'b00};
            hi   = {pmpaddr[i], 2'b00};
            base = {pmpaddr[i] & mask, 2'b00};
            top  = base + (68'd4 << t);
            case (pmpcfg[i][4:3])
                2'b01: if (a >= lo && a < hi)         sel = 5'(i);  // TOR
                2'b10: if (a >= hi && a < hi + 68'd4) sel = 5'(i);  // NA4
                2'b11: if (a >= base && a < top)      sel = 5'(i);  // NAPOT
                default: ;                                          // OFF
            endcase
        end
        return sel;
    endfunction

    // A page-table walk reads the PTE at walk_addr; other accesses use pa.
    wire [63:0] pa_acc = (state == WALK) ? {8'b0, walk_addr} : pa;
    wire [67:0] pmp_a  = {4'b0, pa_acc};
    // The whole access must lie inside one entry: its first and last byte
    // have to select the same one.  Misaligned data accesses are split at
    // word boundaries, and each half checked on its own; a fetch checks
    // the two bytes of a compressed instruction, and the second word of a
    // straddling instruction is fetched (and checked) again.
    wire [3:0] pmp_bytes = (state == WALK) ? 4'd8
                         : fetching        ? 4'd2
                         : (state == MEM2) ? 4'($countones(strb2))
                         :                   4'($countones(strb1));
    wire [4:0] pmp_e0 = pmp_entry(pmp_a);
    wire [4:0] pmp_e1 = pmp_entry(pmp_a + 68'(pmp_bytes) - 68'd1);
    // A straddling access fails irrespective of the permission bits.
    wire       pmp_straddle = (pmp_e0 != pmp_e1);
    wire       pmp_matched  = !pmp_straddle && (pmp_e0 != 5'(PMP_ENTRIES));
    wire [7:0] pmp_c = pmpcfg[pmp_e0[3:0]];
    // A page-table walk is a read; other accesses keep their own type.
    wire       pmp_w = (state != WALK) && need_write;
    wire       pmp_x = (state != WALK) && fetching;
    wire       pmp_ok = pmp_straddle ? 1'b0
                     : pmp_matched
                       ? ((!pmp_c[7] && acc_priv == 2'd3) ||
                          (pmp_x ? pmp_c[2] : pmp_w ? pmp_c[1] : pmp_c[0]))
                     : (acc_priv == 2'd3 || !PMP_STRICT);
    // The access passed address translation but PMP denies it.
    wire       pmp_fault      = live && tx_ok && !pmp_ok;
    wire       walk_pmp_fault = state == WALK && !pmp_ok;

    // Page table walk.
    logic [55:0] walk_addr;
    logic [1:0]  walk_level;
    wire [63:0]  pte = mem_rdata;
    wire         pte_bad  = !pte[0] || (!pte[1] && pte[2]) || pte[63:54] != 0;
    wire         pte_leaf = pte[1] || pte[3];
    wire         leaf_ok  = walk_level == 0 ||
                            (walk_level == 1 && pte[18:10] == 0) ||
                            (walk_level == 2 && pte[27:10] == 0);
    wire         walk_fault = state == WALK && mem_ready &&
                              (pte_bad || (pte_leaf && !leaf_ok) ||
                               (!pte_leaf && (walk_level == 0 || pte[4] || pte[6] || pte[7])));
    wire [8:0]   next_vpn = (walk_level == 2) ? va[29:21] : va[20:12];

    // ------------------------------------------------------- instruction cache
    // Physically indexed and tagged, DRAM only.
    localparam int IDX = $clog2(ICACHE_LINES);
    logic [63:0]             ic_data  [ICACHE_LINES];
    logic [28-IDX-1:0]       ic_tag   [ICACHE_LINES];
    logic [ICACHE_LINES-1:0] ic_valid;
    wire [IDX-1:0]     ic_idx = pa[3 +: IDX];
    wire               dram_region = pa[63:31] == 33'd1;
    wire               cacheable = ICACHE && dram_region;
    wire [28-IDX-1:0]  pa_tag = pa[30:3+IDX];
    wire               ic_hit = tx_ok && pmp_ok && cacheable &&
                               ic_valid[ic_idx] && ic_tag[ic_idx] == pa_tag;
    wire [63:0]        fetch_word = ic_hit ? ic_data[ic_idx] : mem_rdata;

    wire [31:0] window = 32'(fetch_word >> {fetch_addr[2:1], 4'b0000});
    wire        is_short = window[1:0] != 2'b11;
    wire [31:0] expanded;
    wattcore_decompress u_decompress (.c(window[15:0]), .out(expanded));
    wire        fetch_ok = state != WALK && fetching && tx_ok && pmp_ok &&
                          (ic_hit || mem_ready);

    // --------------------------------------------------------------- data cache
    // Physically indexed and tagged, DRAM only.  Write-through, read-allocate:
    // stores and atomic write-backs always go to memory and update a present
    // line, so memory (and the shared system level cache) always holds the
    // newest data and the accelerators always see fresh input.  Accelerator
    // writes can only make core lines stale; software invalidates the data
    // cache through the system control block before reading their output.
    localparam int DIDX = $clog2(DCACHE_LINES);
    logic [63:0]             dc_data  [DCACHE_LINES];
    logic [28-DIDX-1:0]      dc_tag   [DCACHE_LINES];
    logic [DCACHE_LINES-1:0] dc_valid;
    wire [DIDX-1:0]    dc_idx = pa[3 +: DIDX];
    wire [28-DIDX-1:0] dc_pa_tag = pa[30:3+DIDX];
    wire               dc_hit = dc_valid[dc_idx] && dc_tag[dc_idx] == dc_pa_tag;
    wire               dc_cacheable = DCACHE && dram_region;
    // A load completes from the cache this cycle.
    wire dc_ack = DCACHE && (state == MEM || state == MEM2) &&
                  !is_store && !is_amo && tx_ok && pmp_ok && dc_cacheable && dc_hit;
    wire [63:0] data_word = dc_ack ? dc_data[dc_idx] : mem_rdata;

    // Byte extraction for loads, including the two-step misaligned path.
    wire [63:0] shifted = data_word >> {ea[2:0], 3'b000};
    wire [63:0] load_raw = (state == MEM2)
                         ? mis_part | (data_word << {first_bytes, 3'b000})
                         : shifted;
    logic [63:0] load_val;
    always_comb begin
        case (f3)
            3'b000:  load_val = {{56{load_raw[7]}}, load_raw[7:0]};
            3'b001:  load_val = {{48{load_raw[15]}}, load_raw[15:0]};
            3'b010:  load_val = {{32{load_raw[31]}}, load_raw[31:0]};
            3'b100:  load_val = {56'b0, load_raw[7:0]};
            3'b101:  load_val = {48'b0, load_raw[15:0]};
            3'b110:  load_val = {32'b0, load_raw[31:0]};
            default: load_val = load_raw;
        endcase
    end
    wire [63:0] load_val_amo = f3[0] ? shifted : {{32{shifted[31]}}, shifted[31:0]};

    wire sc_fail = is_sc && !sc_ok;
    wire store_now = (state == MEM && (is_store || is_sc)) ||
                     (state == MEM2 && is_store) || state == AMOW;
    // The current memory access finished: over the bus, or out of the caches.
    wire mem_ack = dc_ack || (mem_valid && mem_ready);

    assign mem_valid = (state == WALK && pmp_ok) ||
                       (live && tx_ok && pmp_ok &&
                        !(fetching && ic_hit) && !dc_ack);
    assign mem_addr  = (state == WALK) ? {8'b0, walk_addr} : pa;
    assign mem_wdata = (state == AMOW) ? amo_new << {ea[2:0], 3'b000}
                    : (state == MEM2)  ? wdata2
                    : b << {ea[2:0], 3'b000};
    assign mem_wstrb = store_now ? ((state == MEM2) ? strb2 : strb1) : 8'h00;

    // ------------------------------------------------------------------ CSRs
    logic        seip, stip, ssip;
    logic [63:0] mtvec, mscratch, mepc, mcause, mtval, mie, mcycle, minstret;
    logic [63:0] stvec, sscratch, sepc, scause, stval, medeleg, mideleg;
    logic [2:0]  mcounteren, scounteren;

    wire [63:0] mip = {52'b0, irq_ext, 1'b0, seip | irq_ext_s, 1'b0, irq_timer, 1'b0, stip, 1'b0,
                       irq_soft, 1'b0, ssip, 1'b0};
    wire [63:0] mstatus = {28'b0, 4'b1010, 9'b0, tsr, tw, tvm, mxr, sum, mprv, 4'b0, mpp,
                           2'b0, spp, mpie_bit, 1'b0, spie_bit, 1'b0, mie_bit, 1'b0,
                           sie_bit, 1'b0};
    // The supervisor's view: SIE, SPIE, SPP, SUM, MXR and UXL.
    wire [63:0] sstatus = mstatus & 64'h0000_0003_000C_0122;

    wire [11:0] csr = ir[31:20];
    logic [63:0] csr_rd;
    logic        csr_exists;
    always_comb begin
        csr_exists = 1'b1;
        case (csr)
            12'h100: csr_rd = sstatus;
            12'h104: csr_rd = mie & mideleg;
            12'h105: csr_rd = stvec;
            12'h106: csr_rd = {61'b0, scounteren};
            12'h140: csr_rd = sscratch;
            12'h141: csr_rd = sepc;
            12'h142: csr_rd = scause;
            12'h143: csr_rd = stval;
            12'h144: csr_rd = mip & mideleg;
            12'h180: csr_rd = satp;
            12'h300: csr_rd = mstatus;
            12'h301: csr_rd = 64'h8000_0000_0014_1107;          // RV64IMACSU + B
            12'h302: csr_rd = medeleg;
            12'h303: csr_rd = mideleg;
            12'h304: csr_rd = mie;
            12'h305: csr_rd = mtvec;
            12'h306: csr_rd = {61'b0, mcounteren};
            12'h340: csr_rd = mscratch;
            12'h341: csr_rd = mepc;
            12'h342: csr_rd = mcause;
            12'h343: csr_rd = mtval;
            12'h344: csr_rd = mip;
            12'hB00, 12'hC00: csr_rd = mcycle;
            12'hC01: csr_rd = mtime;
            12'hB02, 12'hC02: csr_rd = minstret;
            12'hF11, 12'hF12, 12'hF13, 12'hF14: csr_rd = 64'b0; // IDs, mhartid
            // PMP.  RV64 packs eight entries per pmpcfg register; entries
            // 0-7 in pmpcfg0 and 8-15 in pmpcfg2 (the odd numbers are
            // RV32-only, so they stay unimplemented).
            12'h3A0: csr_rd = {pmpcfg[7], pmpcfg[6], pmpcfg[5], pmpcfg[4],
                               pmpcfg[3], pmpcfg[2], pmpcfg[1], pmpcfg[0]};
            12'h3A2: csr_rd = {pmpcfg[15], pmpcfg[14], pmpcfg[13], pmpcfg[12],
                               pmpcfg[11], pmpcfg[10], pmpcfg[9], pmpcfg[8]};
            12'h3B0: csr_rd = pmpaddr[0];
            12'h3B1: csr_rd = pmpaddr[1];
            12'h3B2: csr_rd = pmpaddr[2];
            12'h3B3: csr_rd = pmpaddr[3];
            12'h3B4: csr_rd = pmpaddr[4];
            12'h3B5: csr_rd = pmpaddr[5];
            12'h3B6: csr_rd = pmpaddr[6];
            12'h3B7: csr_rd = pmpaddr[7];
            12'h3B8: csr_rd = pmpaddr[8];
            12'h3B9: csr_rd = pmpaddr[9];
            12'h3BA: csr_rd = pmpaddr[10];
            12'h3BB: csr_rd = pmpaddr[11];
            12'h3BC: csr_rd = pmpaddr[12];
            12'h3BD: csr_rd = pmpaddr[13];
            12'h3BE: csr_rd = pmpaddr[14];
            12'h3BF: csr_rd = pmpaddr[15];
            default: begin
                csr_rd     = 64'b0;
                csr_exists = 1'b0;
            end
        endcase
    end

    wire        is_csr    = is_system && f3 != 0 && f3 != 4;
    wire [63:0] csr_src   = f3[2] ? {59'b0, rs1} : a;
    wire        csr_write = f3[1:0] == 2'b01 || rs1 != 0;
    wire [63:0] csr_wd    = f3[1:0] == 2'b01 ? csr_src
                          : f3[1:0] == 2'b10 ? csr_rd | csr_src
                          : csr_rd & ~csr_src;
    // mip.SEIP reads as the software bit OR the interrupt controller, but
    // set/clear instructions must update only the software bit.
    wire seip_wd = f3[1:0] == 2'b01 ? csr_src[9]
                 : f3[1:0] == 2'b10 ? seip | csr_src[9]
                 : seip & ~csr_src[9];
    // Privilege, read-only space, TVM and the counter enables.
    wire is_counter = csr[11:2] == 10'b1100_0000_00 && csr[1:0] != 2'b11;
    wire counter_ok = priv == 2'd3 ||
                      (mcounteren[csr[1:0]] && (priv == 2'd1 || scounteren[csr[1:0]]));
    wire csr_legal  = csr_exists && priv >= csr[9:8] &&
                      !(csr_write && csr[11:10] == 2'b11) &&
                      !(csr == 12'h180 && priv == 2'd1 && tvm) &&
                      (!is_counter || counter_ok);

    wire is_ecall  = ir == 32'h0000_0073;
    wire is_ebreak = ir == 32'h0010_0073;
    wire is_mret   = ir == 32'h3020_0073 && priv == 2'd3;
    wire is_sret   = ir == 32'h1020_0073 && (priv == 2'd3 || (priv == 2'd1 && !tsr));
    wire is_wfi    = ir == 32'h1050_0073 && (priv == 2'd3 || (priv == 2'd1 && !tw));
    wire is_sfence = is_system && f3 == 0 && f7 == 7'b0001001 && rd == 0 &&
                     (priv == 2'd3 || (priv == 2'd1 && !tvm));

    // ------------------------------------------------------------ interrupts
    wire [63:0] pending = mip & mie;
    wire [63:0] m_pend  = (priv != 2'd3 || mie_bit) ? pending & ~mideleg : 64'b0;
    wire [63:0] s_pend  = (priv == 2'd0 || (priv == 2'd1 && sie_bit)) ? pending & mideleg : 64'b0;
    wire [63:0] irqs    = (m_pend != 0) ? m_pend : s_pend;
    wire        irq_take = irqs != 0;   // taken between instructions
    wire [5:0]  irq_num  = irqs[11] ? 6'd11 : irqs[3] ? 6'd3 : irqs[7] ? 6'd7
                         : irqs[9] ? 6'd9 : irqs[1] ? 6'd1 : 6'd5;

    // ----------------------------------------------------------------- traps
    logic        trap;
    logic [63:0] cause, tval;
    always_comb begin
        trap  = 1'b0;
        cause = 64'd2;                 // illegal instruction
        tval  = ir_short ? {48'b0, ir_raw} : {32'b0, ir};
        if (hit_fault || walk_fault) begin
            trap = 1'b1; cause = fault_cause; tval = va;
        end else if (walk_pmp_fault) begin
            // A PMP entry denied the page-table read; the access fault
            // matches the access that triggered the walk.
            trap  = 1'b1;
            cause = fetching ? 64'd1 : need_write ? 64'd7 : 64'd5;
            tval  = va;
        end else if (pmp_fault) begin
            trap  = 1'b1;
            cause = fetching ? 64'd1 : need_write ? 64'd7 : 64'd5;
            tval  = va;
        end else if (state == EXEC) begin
            if (irq_take) begin
                trap = 1'b1; cause = {1'b1, 57'b0, irq_num}; tval = 0;
            end else if (is_ecall) begin
                trap = 1'b1; cause = 64'd8 + {62'b0, priv}; tval = 0;
            end else if (is_ebreak) begin
                trap = 1'b1; cause = 64'd3; tval = pc;
            end else if ((is_amo || !HW_MISALIGNED) && misaligned &&
                         ((is_load && mem_legal) || (is_store && mem_legal) ||
                          (is_amo && amo_legal))) begin
                // Atomics must be naturally aligned; plain loads and stores
                // are handled by hardware at any alignment.
                trap = 1'b1; cause = (is_load || is_lr) ? 64'd4 : 64'd6; tval = ea;
            end else if (!(is_lui || is_auipc || is_jal || is_jalr || is_fence ||
                           (is_branch && branch_legal) ||
                           ((is_load || is_store) && mem_legal) ||
                           (is_amo && amo_legal) ||
                           (is_alu && alu_legal) || is_bm || is_mul ||
                           is_divrem ||
                           (is_csr && csr_legal) || is_mret || is_sret || is_wfi || is_sfence)) begin
                trap = 1'b1;
            end
        end
    end

    // ------------------------------------------------------------- sequencer
    // Register write and PC advance happen together when an instruction ends.
    logic        done, wen;
    logic [63:0] wval;
    always_comb begin
        done = 1'b0;
        wen  = 1'b0;
        wval = alu;
        case (state)
            EXEC: if (!trap && sc_fail) begin
                done = 1'b1;
                wen  = 1'b1;
                wval = 64'd1;
            end else if (!trap && !is_load && !is_store && !is_amo && !is_divrem) begin
                done = 1'b1;
                wen  = !(is_branch || is_fence || is_mret || is_sret || is_wfi || is_sfence);
                wval = is_lui ? imm_u
                     : is_auipc ? pc + imm_u
                     : (is_jal || is_jalr) ? pc_next
                     : is_bm ? bm_res
                     : is_mul ? mul_res
                     : is_csr ? csr_rd
                     : alu;
            end
            MEM: if (mem_ack && !crossing && (!is_amo || is_lr || is_sc)) begin
                done = 1'b1;
                wen  = is_load || is_amo;
                wval = is_sc ? 64'd0 : load_val;
            end
            MEM2: if (mem_ack) begin      // second half of a misaligned access
                done = 1'b1;
                wen  = is_load;           // stores write nothing back
                wval = load_val;
            end
            AMOW: if (mem_valid && mem_ready) begin
                done = 1'b1;
                wen  = 1'b1;
                wval = amo_old;
            end
            DIV: if (d_count == 0) begin
                done = 1'b1;
                wen  = 1'b1;
                wval = div_res;
            end
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin
        if (wen && rd != 0) regs[rd] <= wval;
    end

    // Where a trap goes, and the handler address (vectored mode is for interrupts).
    wire        deleg = priv != 2'd3 &&
                        (cause[63] ? mideleg[cause[5:0]] : medeleg[cause[5:0]]);
    wire [63:0] tvec  = deleg ? stvec : mtvec;
    wire [63:0] handler = {tvec[63:2], 2'b00} +
                          ((tvec[0] && cause[63]) ? {cause[61:0], 2'b00} : 64'd0);
    wire page_fault = hit_fault || walk_fault;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= FETCH;
            ret   <= FETCH;
            pc    <= RESET_PC;
            priv  <= 2'd3;
            {sie_bit, mie_bit, spie_bit, mpie_bit, spp, mprv, sum, mxr, tvm, tw, tsr} <= '0;
            mpp <= 2'd0;
            {seip, stip, ssip} <= '0;
            {mtvec, mscratch, mepc, mcause, mtval, mie, mcycle, minstret} <= '0;
            {stvec, sscratch, sepc, scause, stval, medeleg, mideleg, satp} <= '0;
            {mcounteren, scounteren} <= '0;
            res_valid <= 1'b0;
            ic_valid  <= '0;
            dc_valid  <= '0;
            tlb_valid <= '0;
            tlb_next  <= '0;
            for (int i = 0; i < PMP_ENTRIES; i++) begin
                pmpcfg[i]  <= 8'b0;
                pmpaddr[i] <= 64'b0;
            end
        end else begin
            mcycle <= mcycle + 1'b1;

            // ------------------------------------------------------- data cache
            // Fill a line on a load that went to memory.
            if (mem_valid && mem_ready && (state == MEM || state == MEM2) &&
                !is_store && !is_amo && dc_cacheable) begin
                dc_data[dc_idx]  <= mem_rdata;
                dc_tag[dc_idx]   <= dc_pa_tag;
                dc_valid[dc_idx] <= 1'b1;
            end
            // Write-through: a completed store, store-conditional or atomic
            // write-back also updates a line that is present.
            if (store_now && mem_valid && mem_ready && dc_cacheable && dc_hit)
                for (int i = 0; i < 8; i++)
                    if (mem_wstrb[i])
                        dc_data[dc_idx][8*i +: 8] <= mem_wdata[8*i +: 8];

            case (state)
                FETCH, FETCH2: if (fetch_ok) begin
                    if (!ic_hit && cacheable) begin
                        ic_data[ic_idx]  <= mem_rdata;
                        ic_tag[ic_idx]   <= pa_tag;
                        ic_valid[ic_idx] <= 1'b1;
                    end
                    if (state == FETCH2) begin
                        ir       <= {window[15:0], ir_low};
                        ir_short <= 1'b0;
                        state    <= EXEC;
                    end else if (!is_short && pc[2:1] == 2'b11) begin
                        ir_low <= window[15:0];
                        state  <= FETCH2;
                    end else begin
                        ir       <= is_short ? expanded : window;
                        ir_raw   <= window[15:0];
                        ir_short <= is_short;
                        state    <= EXEC;
                    end
                end
                EXEC: if (!trap) begin
                    if (is_fence && f3[0]) ic_valid <= '0;
                    if (is_sfence) tlb_valid <= '0;
                    if (is_load || is_store || (is_amo && !sc_fail)) state <= MEM;
                    else if (is_divrem) begin
                        state   <= DIV;
                        d_count <= 7'd64;
                        d_rem   <= '0;
                        d_quot  <= neg_n ? -dividend : dividend;
                        d_div   <= neg_d ? -divisor : divisor;
                        d_neg_q <= (neg_n ^ neg_d) && divisor != 0;
                        d_neg_r <= neg_n;
                    end
                end
                DIV: if (d_count != 0) begin
                    d_count <= d_count - 1'b1;
                    d_rem   <= d_diff[64] ? d_shift[63:0] : d_diff[63:0];
                    d_quot  <= {d_quot[62:0], !d_diff[64]};
                end
                MEM: if (mem_ack) begin
                    if (crossing) begin
                        // First half of a misaligned load/store: keep the low
                        // bytes and take the second half from the next word.
                        if (is_load)
                            mis_part <= (dc_ack ? dc_data[dc_idx] : mem_rdata)
                                        >> {ea[2:0], 3'b000};
                        state <= MEM2;
                    end else if (is_lr) begin
                        res_valid <= 1'b1;
                        res_addr  <= ea;
                    end else if (is_amo && !is_sc) begin
                        amo_old <= load_val_amo;
                        state   <= AMOW;
                    end
                end
                MEM2: if (mem_ack) begin
                    // Nothing to register: the sequencer completes the
                    // instruction and load_val merges both halves.
                end
                WALK: if (mem_ready && !walk_fault) begin
                    if (pte_leaf) begin
                        tlb_valid[tlb_next] <= 1'b1;
                        tlb_vpn[tlb_next]   <= va[38:12];
                        tlb_ppn[tlb_next]   <= pte[53:10];
                        tlb_flags[tlb_next] <= pte[7:0];
                        tlb_level[tlb_next] <= walk_level;
                        tlb_next            <= tlb_next + 1'b1;
                        state               <= ret;
                    end else begin
                        walk_addr  <= {pte[53:10], next_vpn, 3'b000};
                        walk_level <= walk_level - 1'b1;
                    end
                end
                default: ;
            endcase

            if (need_walk) begin
                state      <= WALK;
                ret        <= state;
                walk_addr  <= {satp[43:0], va[38:30], 3'b000};
                walk_level <= 2'd2;
            end

            if (done) begin
                if (is_sc) res_valid <= 1'b0;
                state    <= FETCH;
                pc       <= is_mret ? mepc : is_sret ? sepc : target;
                minstret <= minstret + 1'b1;
                if (state == EXEC && is_mret) begin
                    mie_bit  <= mpie_bit;
                    mpie_bit <= 1'b1;
                    priv     <= mpp;
                    mpp      <= 2'd0;
                    if (mpp != 2'd3) mprv <= 1'b0;
                end
                if (state == EXEC && is_sret) begin
                    sie_bit  <= spie_bit;
                    spie_bit <= 1'b1;
                    priv     <= {1'b0, spp};
                    spp      <= 1'b0;
                    mprv     <= 1'b0;
                end
                if (state == EXEC && is_csr && csr_write) begin
                    case (csr)
                        12'h100: begin
                            {mxr, sum} <= csr_wd[19:18];
                            spp        <= csr_wd[8];
                            spie_bit   <= csr_wd[5];
                            sie_bit    <= csr_wd[1];
                        end
                        12'h104: mie        <= (mie & ~mideleg) | (csr_wd & mideleg);
                        12'h105: stvec      <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                        12'h106: scounteren <= csr_wd[2:0];
                        12'h140: sscratch   <= csr_wd;
                        12'h141: sepc       <= {csr_wd[63:1], 1'b0};
                        12'h142: scause     <= csr_wd;
                        12'h143: stval      <= csr_wd;
                        12'h144: if (mideleg[1]) ssip <= csr_wd[1];
                        12'h180: if (csr_wd[63:60] == 4'd0 || csr_wd[63:60] == 4'd8) begin
                            satp      <= csr_wd;
                            tlb_valid <= '0;
                        end
                        12'h300: begin
                            {tsr, tw, tvm, mxr, sum, mprv} <= csr_wd[22:17];
                            mpp      <= csr_wd[12:11] == 2'b10 ? 2'd0 : csr_wd[12:11];
                            spp      <= csr_wd[8];
                            mpie_bit <= csr_wd[7];
                            spie_bit <= csr_wd[5];
                            mie_bit  <= csr_wd[3];
                            sie_bit  <= csr_wd[1];
                        end
                        12'h302: medeleg    <= csr_wd & 64'hB3FF;
                        12'h303: mideleg    <= csr_wd & 64'h222;
                        12'h304: mie        <= csr_wd & 64'hAAA;
                        12'h305: mtvec      <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                        12'h306: mcounteren <= csr_wd[2:0];
                        12'h340: mscratch   <= csr_wd;
                        12'h341: mepc       <= {csr_wd[63:1], 1'b0};
                        12'h342: mcause     <= csr_wd;
                        12'h343: mtval      <= csr_wd;
                        12'h344: {seip, stip, ssip} <= {seip_wd, csr_wd[5], csr_wd[1]};
                        12'hB00: mcycle     <= csr_wd;
                        12'hB02: minstret   <= csr_wd;
                        // PMP writes.  The WPRI bits of each config byte
                        // (bits 6:5) read as zero, and an entry with its
                        // lock bit set ignores writes to both its config
                        // and its address.
                        12'h3A0: for (int i = 0; i < 8; i++)
                            if (!pmpcfg[i][7])
                                pmpcfg[i] <= csr_wd[8*i +: 8] & 8'h9F;
                        12'h3A2: for (int i = 8; i < 16; i++)
                            if (!pmpcfg[i][7])
                                pmpcfg[i] <= csr_wd[8*(i-8) +: 8] & 8'h9F;
                        12'h3B0: if (!pmpcfg[0][7])  pmpaddr[0]  <= csr_wd;
                        12'h3B1: if (!pmpcfg[1][7])  pmpaddr[1]  <= csr_wd;
                        12'h3B2: if (!pmpcfg[2][7])  pmpaddr[2]  <= csr_wd;
                        12'h3B3: if (!pmpcfg[3][7])  pmpaddr[3]  <= csr_wd;
                        12'h3B4: if (!pmpcfg[4][7])  pmpaddr[4]  <= csr_wd;
                        12'h3B5: if (!pmpcfg[5][7])  pmpaddr[5]  <= csr_wd;
                        12'h3B6: if (!pmpcfg[6][7])  pmpaddr[6]  <= csr_wd;
                        12'h3B7: if (!pmpcfg[7][7])  pmpaddr[7]  <= csr_wd;
                        12'h3B8: if (!pmpcfg[8][7])  pmpaddr[8]  <= csr_wd;
                        12'h3B9: if (!pmpcfg[9][7])  pmpaddr[9]  <= csr_wd;
                        12'h3BA: if (!pmpcfg[10][7]) pmpaddr[10] <= csr_wd;
                        12'h3BB: if (!pmpcfg[11][7]) pmpaddr[11] <= csr_wd;
                        12'h3BC: if (!pmpcfg[12][7]) pmpaddr[12] <= csr_wd;
                        12'h3BD: if (!pmpcfg[13][7]) pmpaddr[13] <= csr_wd;
                        12'h3BE: if (!pmpcfg[14][7]) pmpaddr[14] <= csr_wd;
                        12'h3BF: if (!pmpcfg[15][7]) pmpaddr[15] <= csr_wd;
                        default: ;
                    endcase
                end
            end

            if (trap) begin
                state     <= FETCH;
                pc        <= handler;
                res_valid <= 1'b0;
                if (page_fault) tlb_valid <= '0;   // never keep a faulting entry
                if (deleg) begin
                    sepc     <= pc;
                    scause   <= cause;
                    stval    <= tval;
                    spie_bit <= sie_bit;
                    sie_bit  <= 1'b0;
                    spp      <= priv[0];
                    priv     <= 2'd1;
                end else begin
                    mepc     <= pc;
                    mcause   <= cause;
                    mtval    <= tval;
                    mpie_bit <= mie_bit;
                    mie_bit  <= 1'b0;
                    mpp      <= priv;
                    priv     <= 2'd3;
                end
            end

            // Software asks for a full data-cache invalidation (system
            // control block) before reading accelerator output.  Placed
            // last so it wins over fills in the same cycle.
            if (dc_inv) dc_valid <= '0;
        end
    end
endmodule
