`timescale 1ns / 1ps

// Serial port with the 16550 register layout (Linux "ns16550a"), 8N1 only,
// 16-byte FIFOs. A bit lasts 16 * divisor clocks. Byte-wide registers:
//   0 RBR/THR (DLL when LCR[7])   1 IER (DLM when LCR[7])   2 IIR/FCR
//   3 LCR   4 MCR (bit 4 loopback)   5 LSR   6 MSR   7 SCR
// Simplified: the receive interrupt fires on the first byte (no trigger level),
// and parity, break and modem pins are not implemented.
module wattstone_uart (
    input  logic       clk,
    input  logic       rst_n,
    input  logic       sel,        // one cycle per access
    input  logic       we,
    input  logic [2:0] addr,
    input  logic [7:0] wdata,
    output logic [7:0] rdata,      // valid with sel
    output logic       irq,
    input  logic       rx,
    output logic       tx
);
    logic [7:0] ier, lcr, mcr, scr, dll, dlm;
    logic       fifo_en, overrun, thre_pending;

    wire dlab = lcr[7];
    wire loopback = mcr[4];
    wire [19:0] bit_clocks = {({dlm, dll} == 0) ? 16'd1 : {dlm, dll}, 4'b0000};

    logic [7:0] txf [16], rxf [16];
    logic [3:0] tx_head, tx_tail, rx_head, rx_tail;
    logic [4:0] tx_count, rx_count;

    wire wr = sel && we, rd = sel && !we;
    wire thr_write = wr && addr == 0 && !dlab;
    wire rbr_read  = rd && addr == 0 && !dlab;

    // ----------------------------------------------------------- transmitter
    logic [9:0]  tx_shift;
    logic [3:0]  tx_bits;
    logic [19:0] tx_timer;
    wire tx_busy = tx_bits != 0;
    wire tx_pop  = !tx_busy && tx_count != 0;
    wire tx_push = thr_write && tx_count != 16;
    wire serial_out = tx_busy ? tx_shift[0] : 1'b1;
    assign tx = loopback ? 1'b1 : serial_out;

    // -------------------------------------------------------------- receiver
    logic [1:0]  rx_sync;
    logic [3:0]  rx_bits;      // start + 8 data + stop still to sample
    logic [7:0]  rx_shift;
    logic [19:0] rx_timer;
    wire rx_in     = loopback ? serial_out : rx_sync[1];
    wire rx_sample = rx_bits != 0 && rx_timer == 0;
    wire rx_done   = rx_sample && rx_bits == 1 && rx_in;   // valid stop bit
    wire rx_push   = rx_done && rx_count != 16;
    wire rx_pop    = rbr_read && rx_count != 0;

    // ------------------------------------------------------------ interrupts
    wire int_line = ier[2] && overrun;
    wire int_rx   = ier[0] && rx_count != 0;
    wire int_tx   = ier[1] && thre_pending;
    wire [3:0] iid = int_line ? 4'h6 : int_rx ? 4'h4 : int_tx ? 4'h2 : 4'h1;
    assign irq = iid != 4'h1;

    always_comb begin
        case (addr)
            3'd0: rdata = dlab ? dll : rxf[rx_head];
            3'd1: rdata = dlab ? dlm : ier;
            3'd2: rdata = {fifo_en, fifo_en, 2'b00, iid};
            3'd3: rdata = lcr;
            3'd4: rdata = mcr;
            3'd5: rdata = {1'b0, tx_count == 0 && !tx_busy, tx_count == 0, 3'b0,
                           overrun, rx_count != 0};
            3'd6: rdata = loopback ? {mcr[3], mcr[2], mcr[0], mcr[1], 4'b0} : 8'hB0;
            default: rdata = scr;
        endcase
    end

    always_ff @(posedge clk) begin
        if (tx_push) txf[tx_tail] <= wdata;
        if (rx_push) rxf[rx_tail] <= rx_shift;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            {ier, lcr, mcr, scr, dll, dlm} <= '0;
            {fifo_en, overrun, thre_pending} <= '0;
            {tx_head, tx_tail, rx_head, rx_tail} <= '0;
            {tx_count, rx_count} <= '0;
            {tx_bits, tx_timer, rx_bits, rx_timer, rx_shift} <= '0;
            tx_shift <= '1;
            rx_sync  <= 2'b11;
        end else begin
            rx_sync <= {rx_sync[0], rx};

            if (tx_pop) begin
                tx_shift <= {1'b1, txf[tx_head], 1'b0};
                tx_bits  <= 4'd10;
                tx_timer <= bit_clocks - 1'b1;
                tx_head  <= tx_head + 1'b1;
            end else if (tx_busy) begin
                if (tx_timer == 0) begin
                    tx_shift <= {1'b1, tx_shift[9:1]};
                    tx_bits  <= tx_bits - 1'b1;
                    tx_timer <= bit_clocks - 1'b1;
                end else tx_timer <= tx_timer - 1'b1;
            end
            if (tx_push) tx_tail <= tx_tail + 1'b1;
            tx_count <= tx_count + 5'(tx_push) - 5'(tx_pop);

            // Sample each bit in its middle.
            if (rx_bits == 0) begin
                if (!rx_in) begin
                    rx_bits  <= 4'd10;
                    rx_timer <= bit_clocks >> 1;
                end
            end else if (rx_timer != 0) begin
                rx_timer <= rx_timer - 1'b1;
            end else begin
                rx_timer <= bit_clocks - 1'b1;
                rx_bits  <= (rx_bits == 10 && rx_in) ? 4'd0 : rx_bits - 1'b1; // glitch
                if (rx_bits != 1) rx_shift <= {rx_in, rx_shift[7:1]};
            end
            if (rx_push) rx_tail <= rx_tail + 1'b1;
            if (rx_pop)  rx_head <= rx_head + 1'b1;
            rx_count <= rx_count + 5'(rx_push) - 5'(rx_pop);

            if (rx_done && rx_count == 16) overrun <= 1'b1;
            else if (rd && addr == 5) overrun <= 1'b0;

            // "Transmitter empty" is an event: raised when the FIFO drains or
            // the interrupt is switched on while empty, cleared by reading IIR
            // or writing more data.
            if (tx_pop && tx_count == 1 && !tx_push) thre_pending <= 1'b1;
            else if (wr && addr == 1 && !dlab && wdata[1] && !ier[1] && tx_count == 0)
                thre_pending <= 1'b1;
            else if (thr_write || (rd && addr == 2 && iid == 4'h2)) thre_pending <= 1'b0;

            if (wr) case (addr)
                3'd0: if (dlab) dll <= wdata;
                3'd1: if (dlab) dlm <= wdata; else ier <= {4'b0, wdata[3:0]};
                3'd2: begin
                    fifo_en <= wdata[0];
                    if (wdata[1]) begin rx_head <= '0; rx_tail <= '0; rx_count <= '0; end
                    if (wdata[2]) begin tx_head <= '0; tx_tail <= '0; tx_count <= '0; end
                end
                3'd3: lcr <= wdata;
                3'd4: mcr <= {3'b0, wdata[4:0]};
                3'd7: scr <= wdata;
                default: ;
            endcase
        end
    end
endmodule
