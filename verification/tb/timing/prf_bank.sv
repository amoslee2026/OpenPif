// prf_bank.sv -- OPENPIF physical register file bank, FLOP-BASED model.
//
// 288 entries x 64 bit, 7 read groups x 2 reads = 14 read ports,
// 8 write ports, write-first (bypass) read semantics.
//
// The real design would use a compiled SRAM/register-file macro.  This model
// deliberately uses flop arrays so dc_shell can synthesise it with a standard
// cell library only: the resulting read-mux tree is much slower and much
// larger than a macro, so the numbers are pessimistic for the storage itself
// and only meaningful for the surrounding decode/bypass logic.
`timescale 1ps/1ps

module prf_bank #(
    parameter integer NW  = 288,
    parameter integer DW  = 64,
    parameter integer AW  = 9,
    parameter integer NRG = 7,      // read groups (2 reads each)
    parameter integer WRP = 8       // write ports
) (
    input  wire                     clk,
    input  wire [NRG*2*AW-1:0]      raddr_i,
    output reg  [NRG*2*DW-1:0]      rdata_o,
    input  wire [WRP-1:0]           we_i,
    input  wire [WRP*AW-1:0]        waddr_i,
    input  wire [WRP*DW-1:0]        wdata_i
);

    localparam integer NRP = NRG*2;

    reg [DW-1:0] mem [0:NW-1];

    integer p, q;

    // ---- write ports ----------------------------------------------------
    always @(posedge clk) begin
        for (p = 0; p < WRP; p = p + 1)
            if (we_i[p])
                mem[waddr_i[p*AW +: AW]] <= wdata_i[p*DW +: DW];
    end

    // ---- read ports with write-first bypass ------------------------------
    // A read that collides with any write in the same cycle returns the
    // write data (youngest write wins by port order).
    always @* begin
        for (p = 0; p < NRP; p = p + 1) begin
            rdata_o[p*DW +: DW] = mem[raddr_i[p*AW +: AW]];
            for (q = 0; q < WRP; q = q + 1)
                if (we_i[q] && (waddr_i[q*AW +: AW] == raddr_i[p*AW +: AW]))
                    rdata_o[p*DW +: DW] = wdata_i[q*DW +: DW];
        end
    end

endmodule
