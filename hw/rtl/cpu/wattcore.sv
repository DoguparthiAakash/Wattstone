`timescale 1ns / 1ps

// Wattcore: Wattstone's own RISC-V core, written from the RISC-V specification.
// RV64IMAC, Zicsr, Zifencei, machine and user modes, traps and interrupts.
// Multi-cycle (not pipelined). Has a small instruction cache but no data cache,
// so it needs no coherence with the accelerators.
// Not yet implemented: supervisor mode and virtual memory. Linux needs all of these.
module wattcore #(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter bit ICACHE = 1,        // 4 KB direct-mapped, DRAM only
    parameter int ICACHE_LINES = 512 // 8-byte lines, power of two
)(
    input  logic        clk,
    input  logic        rst_n,

    // Level-sensitive machine interrupts.
    input  logic        irq_soft,
    input  logic        irq_timer,
    input  logic        irq_ext,

    // One outstanding access; valid is held until ready.
    output logic        mem_valid,
    input  logic        mem_ready,
    output logic [63:0] mem_addr,
    output logic [63:0] mem_wdata,
    output logic [7:0]  mem_wstrb,   // zero for reads
    input  logic [63:0] mem_rdata    // the aligned 8 bytes around mem_addr
);
    typedef enum logic [2:0] {FETCH, FETCH2, EXEC, MEM, DIV, AMOW} state_t;
    state_t state;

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

    wire [63:0] shifted = mem_rdata >> {ea[2:0], 3'b000};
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

    // Instruction cache.
    localparam int IDX = $clog2(ICACHE_LINES);
    logic [63:0]             ic_data  [ICACHE_LINES];
    logic [28-IDX-1:0]       ic_tag   [ICACHE_LINES];
    logic [ICACHE_LINES-1:0] ic_valid;
    // An instruction that straddles two 8-byte words takes a second fetch.
    wire [63:0]        fetch_addr = (state == FETCH2) ? pc + 64'd2 : pc;
    wire [IDX-1:0]     ic_idx = fetch_addr[3 +: IDX];
    wire               cacheable = ICACHE && fetch_addr[63:31] == 33'd1;
    wire [28-IDX-1:0]  pc_tag = fetch_addr[30:3+IDX];
    wire               ic_hit = cacheable && ic_valid[ic_idx] && ic_tag[ic_idx] == pc_tag;
    wire [63:0]        fetch_word = ic_hit ? ic_data[ic_idx] : mem_rdata;

    wire [31:0] window = 32'(fetch_word >> {fetch_addr[2:1], 4'b0000});
    wire        is_short = window[1:0] != 2'b11;
    wire [31:0] expanded;
    wattcore_decompress u_decompress (.c(window[15:0]), .out(expanded));
    wire        fetching = state == FETCH || state == FETCH2;
    wire        fetch_ok = fetching && (ic_hit || mem_ready);

    wire sc_fail = is_sc && !sc_ok;
    wire store_now = (state == MEM && (is_store || is_sc)) || state == AMOW;

    wire [63:0] load_val_amo = f3[0] ? shifted : {{32{shifted[31]}}, shifted[31:0]};

    assign mem_valid = (fetching && !ic_hit) || state == MEM || state == AMOW;
    assign mem_addr  = fetching ? fetch_addr : ea;
    assign mem_wdata = (state == AMOW ? amo_new : b) << {ea[2:0], 3'b000};
    assign mem_wstrb = store_now ? size_mask << ea[2:0] : 8'h00;

    // ------------------------------------------------------------------ CSRs
    logic        machine;                 // 1 = M mode, 0 = U mode
    logic        mie_bit, mpie_bit, mpp_m;
    logic [63:0] mtvec, mscratch, mepc, mcause, mtval, mie, mcycle, minstret;

    wire [11:0] csr = ir[31:20];
    logic [63:0] csr_rd;
    logic        csr_exists;
    always_comb begin
        csr_exists = 1'b1;
        case (csr)
            12'h300: csr_rd = {51'b0, {2{mpp_m}}, 3'b0, mpie_bit, 3'b0, mie_bit, 3'b0};
            12'h301: csr_rd = 64'h8000_0000_0010_1105;          // RV64IMACU
            12'h304: csr_rd = mie;
            12'h305: csr_rd = mtvec;
            12'h340: csr_rd = mscratch;
            12'h341: csr_rd = mepc;
            12'h342: csr_rd = mcause;
            12'h343: csr_rd = mtval;
            12'h344: csr_rd = mip;
            12'hB00, 12'hC00: csr_rd = mcycle;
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
    // User mode may only read the two user counters.
    wire csr_allowed = machine || csr[11:8] == 4'hC;
    wire csr_legal   = csr_exists && csr_allowed && !(csr_write && csr[11:10] == 2'b11);

    wire is_ecall  = ir == 32'h0000_0073;
    wire is_ebreak = ir == 32'h0010_0073;
    wire is_mret   = ir == 32'h3020_0073 && machine;
    wire is_wfi    = ir == 32'h1050_0073 && machine;

    // ------------------------------------------------------------ interrupts
    wire [63:0] mip = {52'b0, irq_ext, 3'b0, irq_timer, 3'b0, irq_soft, 3'b0};
    wire [63:0] pending = mip & mie;
    // Taken between instructions; always enabled while in user mode.
    wire        irq_take = pending != 0 && (mie_bit || !machine);
    wire [5:0]  irq_num  = pending[11] ? 6'd11 : pending[3] ? 6'd3 : 6'd7;

    // ----------------------------------------------------------------- traps
    logic        trap;
    logic [63:0] cause, tval;
    always_comb begin
        trap  = 1'b0;
        cause = 64'd2;                 // illegal instruction
        tval  = ir_short ? {48'b0, ir_raw} : {32'b0, ir};
        if (state == EXEC) begin
            if (irq_take) begin
                trap = 1'b1; cause = {1'b1, 57'b0, irq_num}; tval = 0;
            end else if (is_ecall) begin
                trap = 1'b1; cause = machine ? 64'd11 : 64'd8; tval = 0;
            end else if (is_ebreak) begin
                trap = 1'b1; cause = 64'd3; tval = pc;
            end else if ((((is_load || is_store) && mem_legal) || (is_amo && amo_legal))
                         && misaligned) begin
                trap = 1'b1; cause = (is_load || is_lr) ? 64'd4 : 64'd6; tval = ea;
            end else if (!(is_lui || is_auipc || is_jal || is_jalr || is_fence ||
                           (is_branch && branch_legal) ||
                           ((is_load || is_store) && mem_legal) ||
                           (is_amo && amo_legal) ||
                           (is_alu && alu_legal) || is_mul || is_divrem ||
                           (is_csr && csr_legal) || is_mret || is_wfi)) begin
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
                wen  = !(is_branch || is_fence || is_mret || is_wfi);
                wval = is_lui ? imm_u
                     : is_auipc ? pc + imm_u
                     : (is_jal || is_jalr) ? pc_next
                     : is_mul ? mul_res
                     : is_csr ? csr_rd
                     : alu;
            end
            MEM: if (mem_ready && (!is_amo || is_lr || is_sc)) begin
                done = 1'b1;
                wen  = is_load || is_amo;
                wval = is_sc ? 64'd0 : load_val;
            end
            AMOW: if (mem_ready) begin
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

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= FETCH;
            pc       <= RESET_PC;
            machine  <= 1'b1;
            mie_bit  <= 1'b0;
            mpie_bit <= 1'b0;
            mpp_m    <= 1'b0;
            mtvec    <= '0;
            mscratch <= '0;
            mepc     <= '0;
            mcause   <= '0;
            mtval    <= '0;
            mie      <= '0;
            mcycle   <= '0;
            minstret <= '0;
            res_valid <= 1'b0;
            ic_valid <= '0;
        end else begin
            mcycle <= mcycle + 1'b1;

            case (state)
                FETCH, FETCH2: if (fetch_ok) begin
                    if (!ic_hit && cacheable) begin
                        ic_data[ic_idx]  <= mem_rdata;
                        ic_tag[ic_idx]   <= pc_tag;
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
                MEM: if (mem_ready) begin
                    if (is_lr) begin
                        res_valid <= 1'b1;
                        res_addr  <= ea;
                    end else if (is_amo && !is_sc) begin
                        amo_old <= load_val_amo;
                        state   <= AMOW;
                    end
                end
                default: ;
            endcase

            if (done) begin
                if (is_sc) res_valid <= 1'b0;
                state    <= FETCH;
                pc       <= is_mret ? mepc : target;
                minstret <= minstret + 1'b1;
                if (is_mret) begin
                    mie_bit  <= mpie_bit;
                    mpie_bit <= 1'b1;
                    machine  <= mpp_m;
                    mpp_m    <= 1'b0;
                end
                if (state == EXEC && is_csr && csr_write) begin
                    case (csr)
                        12'h300: begin
                            mie_bit  <= csr_wd[3];
                            mpie_bit <= csr_wd[7];
                            mpp_m    <= csr_wd[12:11] == 2'b11;
                        end
                        12'h304: mie      <= csr_wd & 64'h888;
                        12'h305: mtvec    <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                        12'h340: mscratch <= csr_wd;
                        12'h341: mepc     <= {csr_wd[63:1], 1'b0};
                        12'h342: mcause   <= csr_wd;
                        12'h343: mtval    <= csr_wd;
                        12'hB00: mcycle   <= csr_wd;
                        12'hB02: minstret <= csr_wd;
                        default: ;
                    endcase
                end
            end

            if (trap) begin
                state    <= FETCH;
                // Vectored mode offsets interrupts only.
                pc       <= {mtvec[63:2], 2'b00} +
                            ((mtvec[0] && cause[63]) ? {cause[61:0], 2'b00} : 64'd0);
                mepc     <= pc;
                mcause   <= cause;
                mtval    <= tval;
                mpie_bit <= mie_bit;
                mie_bit  <= 1'b0;
                mpp_m    <= machine;
                machine  <= 1'b1;
                res_valid <= 1'b0;
            end
        end
    end
endmodule
