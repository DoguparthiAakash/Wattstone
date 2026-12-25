`timescale 1ns / 1ps

// ============================================================================
// Module      : system_level_cache
// Description : Shared, set-associative, write-back / write-allocate cache.
//               Blocking: one transaction at a time, one beat per lookup.
//               Line size equals the bus width. Supports FIXED, INCR and WRAP
//               bursts and byte strobes. Arrays are read combinationally, so
//               a synthesis build needs a pipelined SRAM version.
//               DDR errors are returned to the requester; a failed write-back
//               keeps the dirty victim line.
// ============================================================================

module system_level_cache #(
    parameter DATA_WIDTH = 256,
    parameter ADDR_WIDTH = 32,
    parameter ID_WIDTH   = 4,
    parameter SETS       = 256,   // power of two, >= 2
    parameter WAYS       = 4      // >= 2
)(
    input  logic         clk,
    input  logic         rst_n,
    
    // AXI Slave Interface (From SoC Fabric)
    input  logic [ID_WIDTH-1:0]    s_axi_awid,
    input  logic [ADDR_WIDTH-1:0]  s_axi_awaddr,
    input  logic [7:0]             s_axi_awlen,
    input  logic [2:0]             s_axi_awsize,
    input  logic [1:0]             s_axi_awburst,
    input  logic                   s_axi_awvalid,
    output logic                   s_axi_awready,
    
    input  logic [DATA_WIDTH-1:0]  s_axi_wdata,
    input  logic [DATA_WIDTH/8-1:0]s_axi_wstrb,
    input  logic                   s_axi_wlast,
    input  logic                   s_axi_wvalid,
    output logic                   s_axi_wready,
    
    output logic [ID_WIDTH-1:0]    s_axi_bid,
    output logic [1:0]             s_axi_bresp,
    output logic                   s_axi_bvalid,
    input  logic                   s_axi_bready,
    
    input  logic [ID_WIDTH-1:0]    s_axi_arid,
    input  logic [ADDR_WIDTH-1:0]  s_axi_araddr,
    input  logic [7:0]             s_axi_arlen,
    input  logic [2:0]             s_axi_arsize,
    input  logic [1:0]             s_axi_arburst,
    input  logic                   s_axi_arvalid,
    output logic                   s_axi_arready,
    
    output logic [ID_WIDTH-1:0]    s_axi_rid,
    output logic [DATA_WIDTH-1:0]  s_axi_rdata,
    output logic [1:0]             s_axi_rresp,
    output logic                   s_axi_rlast,
    output logic                   s_axi_rvalid,
    input  logic                   s_axi_rready,

    // AXI Master Interface (To DDR Controller)
    output logic [ID_WIDTH-1:0]    m_axi_awid,
    output logic [ADDR_WIDTH-1:0]  m_axi_awaddr,
    output logic [7:0]             m_axi_awlen,
    output logic [2:0]             m_axi_awsize,
    output logic [1:0]             m_axi_awburst,
    output logic                   m_axi_awvalid,
    input  logic                   m_axi_awready,
    
    output logic [DATA_WIDTH-1:0]  m_axi_wdata,
    output logic [DATA_WIDTH/8-1:0]m_axi_wstrb,
    output logic                   m_axi_wlast,
    output logic                   m_axi_wvalid,
    input  logic                   m_axi_wready,
    
    input  logic [ID_WIDTH-1:0]    m_axi_bid,
    input  logic [1:0]             m_axi_bresp,
    input  logic                   m_axi_bvalid,
    output logic                   m_axi_bready,
    
    output logic [ID_WIDTH-1:0]    m_axi_arid,
    output logic [ADDR_WIDTH-1:0]  m_axi_araddr,
    output logic [7:0]             m_axi_arlen,
    output logic [2:0]             m_axi_arsize,
    output logic [1:0]             m_axi_arburst,
    output logic                   m_axi_arvalid,
    input  logic                   m_axi_arready,
    
    input  logic [ID_WIDTH-1:0]    m_axi_rid,
    input  logic [DATA_WIDTH-1:0]  m_axi_rdata,
    input  logic [1:0]             m_axi_rresp,
    input  logic                   m_axi_rlast,
    input  logic                   m_axi_rvalid,
    output logic                   m_axi_rready
);

    localparam BYTES  = DATA_WIDTH / 8;
    localparam OFF_W  = $clog2(BYTES);
    localparam IDX_W  = $clog2(SETS);
    localparam TAG_W  = ADDR_WIDTH - IDX_W - OFF_W;
    localparam WAY_W  = $clog2(WAYS);

    typedef enum logic [3:0] {
        IDLE, LOOKUP, WB_ADDR, WB_DATA, WB_RESP,
        FILL_ADDR, FILL_DATA, RD_BEAT, WR_BEAT, WR_RESP
    } state_t;

    logic [DATA_WIDTH-1:0] data_q  [SETS][WAYS];
    logic [TAG_W-1:0]      tag_q   [SETS][WAYS];
    logic [WAYS-1:0]       valid_q [SETS];
    logic [WAYS-1:0]       dirty_q [SETS];
    logic [WAY_W-1:0]      rr_q    [SETS];

    state_t                state;
    logic                  is_write, fail;
    logic [ID_WIDTH-1:0]   id_q;
    logic [ADDR_WIDTH-1:0] addr_q;
    logic [7:0]            len_q, beat_q;
    logic [2:0]            size_q;
    logic [1:0]            burst_q, resp_q, beat_resp;
    logic [WAY_W-1:0]      way_q;

    wire [IDX_W-1:0] set = addr_q[OFF_W +: IDX_W];
    wire [TAG_W-1:0] tag = addr_q[ADDR_WIDTH-1 -: TAG_W];

    // Hit detection and victim choice (an invalid way first, else round-robin).
    logic             hit;
    logic [WAY_W-1:0] hit_way, victim;
    always_comb begin
        hit     = 1'b0;
        hit_way = '0;
        victim  = rr_q[set];
        for (int w = WAYS - 1; w >= 0; w--) begin
            if (!valid_q[set][w]) victim = WAY_W'(w);
            if (valid_q[set][w] && tag_q[set][w] == tag) begin
                hit     = 1'b1;
                hit_way = WAY_W'(w);
            end
        end
    end

    // Address of the next beat in the burst.
    logic [ADDR_WIDTH-1:0] step, incr, wrap_mask, next_addr;
    always_comb begin
        step      = ADDR_WIDTH'(1) << size_q;
        incr      = (addr_q & ~(step - 1'b1)) + step;
        wrap_mask = ((ADDR_WIDTH'(len_q) + 1'b1) << size_q) - 1'b1;
        case (burst_q)
            2'b00:   next_addr = addr_q;
            2'b10:   next_addr = (addr_q & ~wrap_mask) | (incr & wrap_mask);
            default: next_addr = incr;
        endcase
    end

    // Writes win a same-cycle tie.
    assign s_axi_awready = (state == IDLE);
    assign s_axi_arready = (state == IDLE) && !s_axi_awvalid;
    assign s_axi_wready  = (state == WR_BEAT);
    assign s_axi_bvalid  = (state == WR_RESP);
    assign s_axi_bid     = id_q;
    assign s_axi_bresp   = resp_q;
    assign s_axi_rvalid  = (state == RD_BEAT);
    assign s_axi_rid     = id_q;
    assign s_axi_rdata   = data_q[set][way_q];
    assign s_axi_rresp   = beat_resp;
    assign s_axi_rlast   = (beat_q == len_q);

    assign m_axi_awid    = '0;
    assign m_axi_awaddr  = {tag_q[set][way_q], set, {OFF_W{1'b0}}};
    assign m_axi_awlen   = 8'd0;
    assign m_axi_awsize  = 3'(OFF_W);
    assign m_axi_awburst = 2'b01;
    assign m_axi_awvalid = (state == WB_ADDR);
    assign m_axi_wdata   = data_q[set][way_q];
    assign m_axi_wstrb   = '1;
    assign m_axi_wlast   = 1'b1;
    assign m_axi_wvalid  = (state == WB_DATA);
    assign m_axi_bready  = (state == WB_RESP);
    assign m_axi_arid    = '0;
    assign m_axi_araddr  = {tag, set, {OFF_W{1'b0}}};
    assign m_axi_arlen   = 8'd0;
    assign m_axi_arsize  = 3'(OFF_W);
    assign m_axi_arburst = 2'b01;
    assign m_axi_arvalid = (state == FILL_ADDR);
    assign m_axi_rready  = (state == FILL_DATA);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= IDLE;
            is_write  <= 1'b0;
            fail      <= 1'b0;
            resp_q    <= 2'b00;
            beat_resp <= 2'b00;
            beat_q    <= '0;
            for (int i = 0; i < SETS; i++) begin
                valid_q[i] <= '0;
                dirty_q[i] <= '0;
                rr_q[i]    <= '0;
            end
        end else begin
            case (state)
                IDLE: begin
                    beat_q <= '0;
                    resp_q <= 2'b00;
                    if (s_axi_awvalid) begin
                        is_write <= 1'b1;
                        id_q     <= s_axi_awid;
                        addr_q   <= s_axi_awaddr;
                        len_q    <= s_axi_awlen;
                        size_q   <= s_axi_awsize;
                        burst_q  <= s_axi_awburst;
                        state    <= LOOKUP;
                    end else if (s_axi_arvalid) begin
                        is_write <= 1'b0;
                        id_q     <= s_axi_arid;
                        addr_q   <= s_axi_araddr;
                        len_q    <= s_axi_arlen;
                        size_q   <= s_axi_arsize;
                        burst_q  <= s_axi_arburst;
                        state    <= LOOKUP;
                    end
                end

                LOOKUP: begin
                    fail      <= 1'b0;
                    beat_resp <= 2'b00;
                    if (hit) begin
                        way_q <= hit_way;
                        state <= is_write ? WR_BEAT : RD_BEAT;
                    end else begin
                        way_q <= victim;
                        state <= (valid_q[set][victim] && dirty_q[set][victim])
                                 ? WB_ADDR : FILL_ADDR;
                    end
                end

                WB_ADDR: if (m_axi_awready) state <= WB_DATA;
                WB_DATA: if (m_axi_wready)  state <= WB_RESP;
                WB_RESP: if (m_axi_bvalid) begin
                    if (m_axi_bresp[1]) begin
                        fail      <= 1'b1;
                        beat_resp <= m_axi_bresp;
                        state     <= is_write ? WR_BEAT : RD_BEAT;
                    end else begin
                        dirty_q[set][way_q] <= 1'b0;
                        state               <= FILL_ADDR;
                    end
                end

                FILL_ADDR: if (m_axi_arready) begin
                    valid_q[set][way_q] <= 1'b0;
                    state               <= FILL_DATA;
                end
                FILL_DATA: if (m_axi_rvalid) begin
                    data_q[set][way_q] <= m_axi_rdata;
                    if (m_axi_rresp[1]) begin
                        fail      <= 1'b1;
                        beat_resp <= m_axi_rresp;
                    end else begin
                        tag_q[set][way_q]   <= tag;
                        valid_q[set][way_q] <= 1'b1;
                        rr_q[set]           <= (way_q == WAY_W'(WAYS - 1)) ? '0 : way_q + 1'b1;
                    end
                    state <= is_write ? WR_BEAT : RD_BEAT;
                end

                RD_BEAT: if (s_axi_rready) begin
                    if (s_axi_rlast) begin
                        state <= IDLE;
                    end else begin
                        beat_q <= beat_q + 1'b1;
                        addr_q <= next_addr;
                        state  <= LOOKUP;
                    end
                end

                // On a failed beat the write data is accepted and discarded.
                WR_BEAT: if (s_axi_wvalid) begin
                    if (fail) begin
                        resp_q <= beat_resp;
                    end else begin
                        for (int b = 0; b < BYTES; b++)
                            if (s_axi_wstrb[b])
                                data_q[set][way_q][8*b +: 8] <= s_axi_wdata[8*b +: 8];
                        dirty_q[set][way_q] <= 1'b1;
                    end
                    if (beat_q == len_q) begin
                        state <= WR_RESP;
                    end else begin
                        beat_q <= beat_q + 1'b1;
                        addr_q <= next_addr;
                        state  <= LOOKUP;
                    end
                end

                WR_RESP: if (s_axi_bready) state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end

endmodule
