`timescale 1ns / 1ps

// Expands an RV64C 16-bit instruction into its 32-bit equivalent.
// Reserved encodings give 0, which traps as illegal.
module wattcore_decompress (
    input  logic [15:0] c,
    output logic [31:0] out
);
    localparam [6:0] LOAD = 7'b0000011, STORE = 7'b0100011, OPIMM = 7'b0010011,
                     OPIMMW = 7'b0011011, OP = 7'b0110011, OPW = 7'b0111011,
                     LUI = 7'b0110111, JALR = 7'b1100111,
                     LOADFP = 7'b0000111, STOREFP = 7'b0100111;

    function automatic [31:0] itype(input [11:0] imm, input [4:0] rs1,
                                    input [2:0] f3, input [4:0] rd, input [6:0] op);
        itype = {imm, rs1, f3, rd, op};
    endfunction
    function automatic [31:0] stype(input [11:0] imm, input [4:0] rs2,
                                    input [4:0] rs1, input [2:0] f3);
        stype = {imm[11:5], rs2, rs1, f3, imm[4:0], STORE};
    endfunction
    function automatic [31:0] rtype(input [6:0] f7, input [4:0] rs2, input [4:0] rs1,
                                    input [2:0] f3, input [4:0] rd, input [6:0] op);
        rtype = {f7, rs2, rs1, f3, rd, op};
    endfunction

    wire [4:0]  rd   = c[11:7], rs2 = c[6:2];
    wire [4:0]  rdp  = {2'b01, c[4:2]}, rs1p = {2'b01, c[9:7]};
    wire [11:0] imm6 = {{7{c[12]}}, c[6:2]};
    wire [5:0]  sh   = {c[12], c[6:2]};
    wire [11:0] lw_off   = {5'b0, c[5], c[12:10], c[6], 2'b00};
    wire [11:0] ld_off   = {4'b0, c[6:5], c[12:10], 3'b000};
    wire [11:0] lwsp_off = {4'b0, c[3:2], c[12], c[6:4], 2'b00};
    wire [11:0] ldsp_off = {3'b0, c[4:2], c[12], c[6:5], 3'b000};
    wire [11:0] swsp_off = {4'b0, c[8:7], c[12:9], 2'b00};
    wire [11:0] sdsp_off = {3'b0, c[9:7], c[12:10], 3'b000};
    wire [11:0] spn_imm  = {2'b0, c[10:7], c[12:11], c[5], c[6], 2'b00};
    wire [11:0] sp16_imm = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0000};
    wire [20:0] j = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
    wire [12:0] br = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};

    always_comb begin
        out = 32'b0;
        case ({c[1:0], c[15:13]})
            // quadrant 0
            5'b00_000: if (spn_imm != 0) out = itype(spn_imm, 5'd2, 3'b000, rdp, OPIMM);
            5'b00_001: out = itype(ld_off, rs1p, 3'b011, rdp, LOADFP);                // c.fld
            5'b00_101: out = {ld_off[11:5], rdp, rs1p, 3'b011, ld_off[4:0], STOREFP};  // c.fsd
            5'b00_010: out = itype(lw_off, rs1p, 3'b010, rdp, LOAD);
            5'b00_011: out = itype(ld_off, rs1p, 3'b011, rdp, LOAD);
            5'b00_110: out = stype(lw_off, rdp, rs1p, 3'b010);
            5'b00_111: out = stype(ld_off, rdp, rs1p, 3'b011);
            // quadrant 1
            5'b01_000: out = itype(imm6, rd, 3'b000, rd, OPIMM);
            5'b01_001: if (rd != 0) out = itype(imm6, rd, 3'b000, rd, OPIMMW);
            5'b01_010: out = itype(imm6, 5'd0, 3'b000, rd, OPIMM);
            5'b01_011: if (sh != 0)
                out = (rd == 5'd2) ? itype(sp16_imm, 5'd2, 3'b000, 5'd2, OPIMM)
                                   : {{15{c[12]}}, c[6:2], rd, LUI};
            5'b01_100: case (c[11:10])
                2'b00: out = itype({6'b000000, sh}, rs1p, 3'b101, rs1p, OPIMM);
                2'b01: out = itype({6'b010000, sh}, rs1p, 3'b101, rs1p, OPIMM);
                2'b10: out = itype(imm6, rs1p, 3'b111, rs1p, OPIMM);
                default: case ({c[12], c[6:5]})
                    3'b000: out = rtype(7'b0100000, rdp, rs1p, 3'b000, rs1p, OP);
                    3'b001: out = rtype(7'b0000000, rdp, rs1p, 3'b100, rs1p, OP);
                    3'b010: out = rtype(7'b0000000, rdp, rs1p, 3'b110, rs1p, OP);
                    3'b011: out = rtype(7'b0000000, rdp, rs1p, 3'b111, rs1p, OP);
                    3'b100: out = rtype(7'b0100000, rdp, rs1p, 3'b000, rs1p, OPW);
                    3'b101: out = rtype(7'b0000000, rdp, rs1p, 3'b000, rs1p, OPW);
                    default: out = 32'b0;
                endcase
            endcase
            5'b01_101: out = {j[20], j[10:1], j[11], j[19:12], 5'd0, 7'b1101111};
            5'b01_110, 5'b01_111:
                out = {br[12], br[10:5], 5'd0, rs1p, 2'b00, c[13], br[4:1], br[11], 7'b1100011};
            // quadrant 2
            5'b10_000: out = itype({6'b000000, sh}, rd, 3'b001, rd, OPIMM);
            5'b10_010: if (rd != 0) out = itype(lwsp_off, 5'd2, 3'b010, rd, LOAD);
            5'b10_011: if (rd != 0) out = itype(ldsp_off, 5'd2, 3'b011, rd, LOAD);
            5'b10_100: begin
                if (rs2 != 0)
                    out = rtype(7'b0, rs2, c[12] ? rd : 5'd0, 3'b000, rd, OP);  // mv / add
                else if (rd != 0)
                    out = itype(12'b0, rd, 3'b000, {4'b0, c[12]}, JALR);        // jr / jalr
                else if (c[12])
                    out = 32'h0010_0073;                                        // ebreak
            end
            5'b10_110: out = stype(swsp_off, rs2, 5'd2, 3'b010);
            5'b10_111: out = stype(sdsp_off, rs2, 5'd2, 3'b011);
            5'b10_001: out = itype(ldsp_off, 5'd2, 3'b011, rd, LOADFP);               // c.fldsp
            5'b10_101: out = {sdsp_off[11:5], rs2, 5'd2, 3'b011, sdsp_off[4:0], STOREFP};
            default: out = 32'b0;
        endcase
    end
endmodule
