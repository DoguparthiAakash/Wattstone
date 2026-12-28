`timescale 1ns / 1ps

// Wattcore: Wattstone's own RISC-V core, written from the RISC-V specification.
// RV64IMAFDC (RV64GC), Zicsr, Zifencei; machine, supervisor and user modes; Sv39 virtual
// memory; traps, delegation and interrupts.
// Multi-cycle. Has small instruction and data caches. The data cache is
// write-through and is emptied whenever an accelerator writes memory, so software
// sees their results without flushing anything. With FASTFETCH the next
// instruction is fetched while a simple one executes.
// Not implemented: PMP, debug triggers, hardware misaligned access, ASIDs in the
// TLB, and hardware A/D bit updates (a clear bit page-faults, as Svade allows).
module wattcore #(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter bit ICACHE = 1,        // 4 KB direct-mapped, DRAM only
    parameter int ICACHE_LINES = 512, // 8-byte lines, power of two
    parameter bit DCACHE = 1,        // 4 KB direct-mapped, DRAM only
    parameter int DCACHE_LINES = 512, // 8-byte lines, power of two
    parameter bit FASTFETCH = 1      // one cycle for simple instructions that hit
)(
    input  logic        clk,
    input  logic        rst_n,

    // Level-sensitive interrupts.
    input  logic        irq_soft,
    input  logic        irq_timer,
    input  logic        irq_ext,     // machine external
    input  logic        irq_ext_s,   // supervisor external
    input  logic [63:0] mtime,       // read through the time CSR
    input  logic        dma_write,   // another bus master is writing memory

    // One outstanding access; valid is held until ready.
    output logic        mem_valid,
    input  logic        mem_ready,
    output logic [63:0] mem_addr,
    output logic [63:0] mem_wdata,
    output logic [7:0]  mem_wstrb,   // zero for reads
    input  logic [63:0] mem_rdata    // the aligned 8 bytes around mem_addr
);
    typedef enum logic [3:0] {FETCH, FETCH2, EXEC, MEM, DIV, AMOW, WALK, FPU, MUL} state_t;
    state_t state, ret;            // ret: state to resume after a page walk
    state_t acting;                // the state whose access is being served
    assign acting = (state == WALK) ? ret : state;

    logic [63:0] pc;
    logic [31:0] ir;
    logic        ir_short;      // the current instruction is 16 bits long
    logic [15:0] ir_raw;        // its encoding, for mtval
    logic [15:0] ir_low;        // first half of an instruction split across words
    logic [63:0] regs [32];
    logic [63:0] fregs [32];
    logic [1:0]  fs;            // mstatus.FS: 0 off, 3 dirty
    logic [2:0]  frm;
    logic [4:0]  fflags;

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
    wire is_fload  = opcode == 7'b0000111 && f3[2:1] == 2'b01;
    wire is_fstore = opcode == 7'b0100111 && f3[2:1] == 2'b01;
    wire is_fpop   = opcode == 7'b1010011 || {opcode[6:4], opcode[1:0]} == 5'b100_11;

    wire        fpu_legal, fpu_to_int, fpu_done;
    wire [63:0] fpu_result;
    wire [4:0]  fpu_flags;
    wire        fpu_start;
    wattcore_fpu u_fpu (
        .clk, .rst_n, .start(fpu_start), .ins(ir), .frm,
        .fa(fregs[rs1]), .fb(fregs[rs2]), .fc(fregs[ir[31:27]]), .ix(a),
        .legal(fpu_legal), .to_int(fpu_to_int), .done(fpu_done),
        .result(fpu_result), .flags(fpu_flags));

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

    // -------------------------------------------------------------- multiply
    // Two cycles: four 33-bit partial products are registered during EXEC and
    // added during MUL, so no 64x64 multiplier sits in one clock period.
    wire a_signed = f3 == 3'b001 || f3 == 3'b010;
    wire b_signed = f3 == 3'b001;
    wire signed [32:0] a_lo = $signed({1'b0, a[31:0]});
    wire signed [32:0] b_lo = $signed({1'b0, b[31:0]});
    wire signed [32:0] a_hi = $signed({a_signed && a[63], a[63:32]});
    wire signed [32:0] b_hi = $signed({b_signed && b[63], b[63:32]});
    logic signed [65:0] p_ll, p_lh, p_hl, p_hh;
    always_ff @(posedge clk) if (state == EXEC) begin
        p_ll <= a_lo * b_lo;
        p_lh <= a_lo * b_hi;
        p_hl <= a_hi * b_lo;
        p_hh <= a_hi * b_hi;
    end
    wire signed [66:0] p_mid = 67'(p_lh) + 67'(p_hl);
    wire [127:0] prod = 128'(p_ll) + {{29{p_mid[66]}}, p_mid, 32'b0} + {p_hh[63:0], 64'b0};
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

    wire [63:0] target = is_jal ? pc + imm_j
                       : is_jalr ? (a + imm_i) & ~64'd1
                       : (is_branch && taken) ? pc + imm_b
                       : pc_next;

    // ------------------------------------------------------------ load/store
    wire [63:0] ea = a + (is_amo ? 64'd0 : (is_store || is_fstore) ? imm_s : imm_i);
    wire misaligned = (f3[1:0] == 2'b01 && ea[0]) ||
                      (f3[1:0] == 2'b10 && ea[1:0] != 0) ||
                      (f3[1:0] == 2'b11 && ea[2:0] != 0);
    wire mem_legal = is_store ? !f3[2] : f3 != 3'b111;
    wire [7:0] size_mask = f3[1:0] == 0 ? 8'h01 : f3[1:0] == 1 ? 8'h03
                         : f3[1:0] == 2 ? 8'h0F : 8'hFF;

    wire        dc_hit;               // the data cache answers this load
    wire [63:0] load_word;
    wire [63:0] shifted = load_word >> {ea[2:0], 3'b000};
    wire        mem_done = dc_hit || (mem_valid && mem_ready);
    logic [63:0] load_val;
    always_comb begin
        case (f3)
            3'b000:  load_val = {{56{shifted[7]}}, shifted[7:0]};
            3'b001:  load_val = {{48{shifted[15]}}, shifted[15:0]};
            3'b010:  load_val = {{32{shifted[31]}}, shifted[31:0]};
            3'b100:  load_val = {56'b0, shifted[7:0]};
            3'b101:  load_val = {48'b0, shifted[15:0]};
            3'b110:  load_val = {32'b0, shifted[31:0]};
            default: load_val = shifted;
        endcase
    end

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
    wire accessing = fetching || acting == MEM || acting == AMOW;
    // While an instruction executes, the fetch path looks up the one after it.
    wire prefetch = FASTFETCH && state == EXEC;
    wire insn = fetching || prefetch;        // the address is for an instruction
    // An instruction that straddles two 8-byte words takes a second fetch.
    wire [63:0] pc_next = pc + (ir_short ? 64'd2 : 64'd4);
    wire [63:0] fetch_addr = (acting == FETCH2) ? pc + 64'd2 : prefetch ? pc_next : pc;
    wire [63:0] va = insn ? fetch_addr : ea;
    wire need_write = is_store || is_fstore || is_sc || (is_amo && !is_lr);
    wire [63:0] fault_cause = fetching ? 64'd12 : need_write ? 64'd15 : 64'd13;

    wire [1:0] acc_priv  = (!insn && mprv) ? mpp : priv;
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
    wire user_ok = (acc_priv == 2'd0) ? f_u : (!f_u || (sum && !insn));
    wire kind_ok = insn ? f_x : need_write ? (f_w && f_d) : (f_r || (mxr && f_x));
    wire perm    = user_ok && kind_ok && f_a;

    wire [63:0] pa        = translate ? {8'b0, hit_pa} : va;
    wire        tx_ok     = !translate || (canonical && hit && perm);
    wire        live      = state != WALK && accessing;
    wire        hit_fault = live && translate && (!canonical || (hit && !perm));
    wire        need_walk = live && translate && canonical && !hit;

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
    wire               cacheable = ICACHE && pa[63:31] == 33'd1;
    wire [28-IDX-1:0]  pa_tag = pa[30:3+IDX];
    wire               ic_hit = tx_ok && cacheable && ic_valid[ic_idx] && ic_tag[ic_idx] == pa_tag;
    wire [63:0]        fetch_word = ic_hit ? ic_data[ic_idx] : mem_rdata;

    wire [31:0] window = 32'(fetch_word >> {fetch_addr[2:1], 4'b0000});
    wire        is_short = window[1:0] != 2'b11;
    wire [31:0] expanded;
    wattcore_decompress u_decompress (.c(window[15:0]), .out(expanded));
    wire        fetch_ok = state != WALK && fetching && tx_ok && (ic_hit || mem_ready);

    wire sc_fail = is_sc && !sc_ok;
    wire store_now = (state == MEM && (is_store || is_fstore || is_sc)) || state == AMOW;

    wire [63:0] load_val_amo = f3[0] ? shifted : {{32{shifted[31]}}, shifted[31:0]};

    assign mem_valid = state == WALK || (live && tx_ok && !(fetching && ic_hit) && !dc_hit);
    assign mem_addr  = (state == WALK) ? {8'b0, walk_addr} : pa;
    assign mem_wdata = (state == AMOW ? amo_new : is_fstore ? fregs[rs2] : b) << {ea[2:0], 3'b000};
    assign mem_wstrb = store_now ? size_mask << ea[2:0] : 8'h00;

    // ------------------------------------------------------------ data cache
    // Physically indexed and tagged, DRAM only. Atomics go to memory.
    localparam int DIDX = $clog2(DCACHE_LINES);
    logic [63:0]             dc_data [DCACHE_LINES];
    logic [28-DIDX-1:0]      dc_tag  [DCACHE_LINES];
    logic [DCACHE_LINES-1:0] dc_valid;
    wire [DIDX-1:0]     dc_idx    = pa[3 +: DIDX];
    wire [28-DIDX-1:0]  dc_pa_tag = pa[30:3+DIDX];
    wire                dc_able   = DCACHE && pa[63:31] == 33'd1;
    wire                dc_match  = dc_valid[dc_idx] && dc_tag[dc_idx] == dc_pa_tag;
    wire                plain_load = state == MEM && (is_load || is_fload);
    assign dc_hit    = plain_load && tx_ok && dc_able && dc_match && !dma_write;
    assign load_word = dc_hit ? dc_data[dc_idx] : mem_rdata;

    wire dc_fill  = plain_load && !dc_hit && mem_valid && mem_ready && dc_able;
    wire dc_store = store_now && mem_valid && mem_ready && dc_able && dc_match;
    always_ff @(posedge clk) begin
        if (dc_fill) begin
            dc_data[dc_idx] <= mem_rdata;
            dc_tag[dc_idx]  <= dc_pa_tag;
        end else if (dc_store) begin
            for (int i = 0; i < 8; i++)
                if (mem_wstrb[i]) dc_data[dc_idx][8*i +: 8] <= mem_wdata[8*i +: 8];
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)         dc_valid <= '0;
        else if (dma_write) dc_valid <= '0;
        else if (dc_fill)   dc_valid[dc_idx] <= 1'b1;
    end

    // ------------------------------------------------------------ fetch-ahead
    // Only after instructions that go straight on and change nothing about how
    // the next one is fetched.
    wire straight = is_lui || is_auipc || (is_alu && alu_legal) ||
                    (is_branch && branch_legal && !taken);
    wire chain = prefetch && !trap && straight && ic_hit &&
                 (is_short || fetch_addr[2:1] != 2'b11);

    // ------------------------------------------------------------------ CSRs
    logic        seip, stip, ssip;
    logic [63:0] mtvec, mscratch, mepc, mcause, mtval, mie, mcycle, minstret;
    logic [63:0] stvec, sscratch, sepc, scause, stval, medeleg, mideleg;
    logic [2:0]  mcounteren, scounteren;

    wire [63:0] mip = {52'b0, irq_ext, 1'b0, seip | irq_ext_s, 1'b0, irq_timer, 1'b0, stip, 1'b0,
                       irq_soft, 1'b0, ssip, 1'b0};
    wire [63:0] mstatus = {fs == 2'b11, 27'b0, 4'b1010, 9'b0, tsr, tw, tvm, mxr, sum, mprv,
                           2'b0, fs, mpp, 2'b0, spp, mpie_bit, 1'b0, spie_bit, 1'b0, mie_bit, 1'b0,
                           sie_bit, 1'b0};
    // The supervisor's view: SIE, SPIE, SPP, FS, SUM, MXR, UXL and SD.
    wire [63:0] sstatus = mstatus & 64'h8000_0003_000C_6122;

    wire [11:0] csr = ir[31:20];
    logic [63:0] csr_rd;
    logic        csr_exists;
    always_comb begin
        csr_exists = 1'b1;
        case (csr)
            12'h001: begin csr_rd = {59'b0, fflags}; csr_exists = fs != 0; end
            12'h002: begin csr_rd = {61'b0, frm};    csr_exists = fs != 0; end
            12'h003: begin csr_rd = {56'b0, frm, fflags}; csr_exists = fs != 0; end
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
            12'h301: csr_rd = 64'h8000_0000_0014_112D;          // RV64IMAFDCSU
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
        end else if (state == EXEC) begin
            if (irq_take) begin
                trap = 1'b1; cause = {1'b1, 57'b0, irq_num}; tval = 0;
            end else if (is_ecall) begin
                trap = 1'b1; cause = 64'd8 + {62'b0, priv}; tval = 0;
            end else if (is_ebreak) begin
                trap = 1'b1; cause = 64'd3; tval = pc;
            end else if ((((is_load || is_store) && mem_legal) || (is_amo && amo_legal) ||
                          ((is_fload || is_fstore) && fs != 0)) && misaligned) begin
                trap = 1'b1; cause = (is_load || is_fload || is_lr) ? 64'd4 : 64'd6; tval = ea;
            end else if (!(is_lui || is_auipc || is_jal || is_jalr || is_fence ||
                           (is_branch && branch_legal) ||
                           ((is_load || is_store) && mem_legal) ||
                           (is_amo && amo_legal) ||
                           ((is_fload || is_fstore || (is_fpop && fpu_legal)) && fs != 0) ||
                           (is_alu && alu_legal) || is_mul || is_divrem ||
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
            end else if (!trap && !is_load && !is_store && !is_amo && !is_divrem && !is_mul &&
                         !is_fload && !is_fstore && !is_fpop) begin
                done = 1'b1;
                wen  = !(is_branch || is_fence || is_mret || is_sret || is_wfi || is_sfence);
                wval = is_lui ? imm_u
                     : is_auipc ? pc + imm_u
                     : (is_jal || is_jalr) ? pc_next
                     : is_csr ? csr_rd
                     : alu;
            end
            MUL: begin
                done = 1'b1;
                wen  = 1'b1;
                wval = mul_res;
            end
            FPU: if (fpu_done) begin
                done = 1'b1;
                wen  = fpu_to_int;
                wval = fpu_result;
            end
            MEM: if (mem_done && (!is_amo || is_lr || is_sc)) begin
                done = 1'b1;
                wen  = is_load || is_amo;
                wval = is_sc ? 64'd0 : load_val;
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

    wire fload_done = state == MEM && is_fload && mem_done;
    wire fpu_to_f   = state == FPU && fpu_done && !fpu_to_int;
    assign fpu_start = state == EXEC && !trap && is_fpop;
    always_ff @(posedge clk) begin
        if (fload_done) fregs[rd] <= f3[0] ? shifted : {32'hFFFF_FFFF, shifted[31:0]};
        else if (fpu_to_f) fregs[rd] <= fpu_result;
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
            {fs, frm, fflags} <= '0;
            res_valid <= 1'b0;
            ic_valid  <= '0;
            tlb_valid <= '0;
            tlb_next  <= '0;
        end else begin
            mcycle <= mcycle + 1'b1;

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
                    if (is_load || is_store || is_fload || is_fstore ||
                        (is_amo && !sc_fail)) state <= MEM;
                    else if (is_fpop) state <= FPU;
                    else if (is_mul) state <= MUL;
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
                MEM: if (mem_done) begin
                    if (is_lr) begin
                        res_valid <= 1'b1;
                        res_addr  <= ea;
                    end else if (is_amo && !is_sc) begin
                        amo_old <= load_val_amo;
                        state   <= AMOW;
                    end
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

            if (fload_done || fpu_to_f) fs <= 2'b11;
            if (state == FPU && fpu_done && fpu_flags != 0) begin
                fflags <= fflags | fpu_flags;
                fs     <= 2'b11;
            end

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
                if (chain) begin                   // already fetched: no FETCH
                    ir       <= is_short ? expanded : window;
                    ir_raw   <= window[15:0];
                    ir_short <= is_short;
                    state    <= EXEC;
                end
                if (state == EXEC && is_csr && csr_write) begin
                    case (csr)
                        12'h001: begin fflags <= csr_wd[4:0]; fs <= 2'b11; end
                        12'h002: begin frm <= csr_wd[2:0]; fs <= 2'b11; end
                        12'h003: begin {frm, fflags} <= csr_wd[7:0]; fs <= 2'b11; end
                        12'h100: begin
                            fs         <= csr_wd[14:13];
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
                            // No ASIDs: the field reads as zero.
                            satp      <= {csr_wd[63:60], 16'b0, csr_wd[43:0]};
                            tlb_valid <= '0;
                        end
                        12'h300: begin
                            {tsr, tw, tvm, mxr, sum, mprv} <= csr_wd[22:17];
                            fs       <= csr_wd[14:13];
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
        end
    end
endmodule
