// tage_pred.sv -- OPENPIF TAGE direction/next-PC predictor micro-benchmark.
//
// 12 TAGE tables x 2 fetch blocks per cycle, per-entry tag compare,
// provider/alternate selection (13 ways including the base bimodal predictor),
// and a 39-bit predicted-target mux.
//
// Table storage (tag/ctr/target) is modelled as flop arrays: no SRAM macros
// are available in this flow.  The array read is therefore a mux tree, which
// is far slower/larger than a compiled macro; only the hash -> compare ->
// select -> target-mux logic is representative.
`timescale 1ps/1ps

module tage_pred #(
    parameter integer NT    = 12,
    parameter integer IDXW  = 6,
    parameter integer TAGW  = 9,
    parameter integer TW    = 39,
    parameter integer HISTW = 64,
    parameter integer BIDXW = 9,     // 512 base bimodal counters
    parameter integer BTBW  = 8      // 256 BTB entries (base target)
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire [TW-1:0]                pc_i,
    input  wire [NT*HISTW-1:0]          hist_i,

    // two update ports (one per fetch block, on redirect)
    input  wire [1:0]                   upd_we_i,
    input  wire [2*4-1:0]               upd_tbl_i,
    input  wire [2*IDXW-1:0]            upd_idx_i,
    input  wire [2*TAGW-1:0]            upd_tag_i,
    input  wire [2*TW-1:0]              upd_tgt_i,
    input  wire [2*3-1:0]               upd_ctr_i,

    input  wire [1:0]                   base_upd_i,
    input  wire [BIDXW-1:0]             base_idx_i,
    input  wire [2-1:0]                 btb_idx_i,
    input  wire [TW-1:0]                btb_tgt_i,

    output reg  [1:0]                   pred_taken_o,
    output reg  [2*TW-1:0]              pred_tgt_o,
    output reg  [1:0]                   pred_alt_o,
    output reg  [7:0]                   pred_prov_o
);

    localparam integer TENT = 1 << IDXW;
    localparam integer NB   = 1 << BIDXW;
    localparam integer NBTB = 1 << BTBW;

    reg [TAGW-1:0] t_tag [0:NT*TENT-1];
    reg [2:0]      t_ctr [0:NT*TENT-1];
    reg [TW-1:0]   t_tgt [0:NT*TENT-1];
    reg [2:0]      b_ctr [0:NB-1];
    reg [TW-1:0]   b_tgt [0:NBTB-1];

    integer k;

    // ------------------------------------------------------------------
    // per-fetch-block read / select logic
    // ------------------------------------------------------------------
    genvar gb, gt;
    generate
    for (gb = 0; gb < 2; gb = gb + 1) begin : g_blk

        wire [IDXW-1:0] idx  [0:NT-1];
        wire [TAGW-1:0] tagc [0:NT-1];
        wire            hit  [0:NT-1];

        reg  [TAGW-1:0] rtag [0:NT-1];
        reg  [TW-1:0]   rtgt [0:NT-1];
        reg  [2:0]      rctr [0:NT-1];

        reg  [TW-1:0]   btgt_r;
        reg  [2:0]      bctr_r;

        reg  [NT-1:0]   hitv;
        reg  [3:0]      prov, alt;
        reg  [TW-1:0]   tgt_mux, alt_tgt_mux;
        reg  [2:0]      ctr_mux;
        integer         m, m2, n;

        for (gt = 0; gt < NT; gt = gt + 1) begin : g_tbl
            integer kk;
            assign idx[gt]  = pc_i[IDXW-1:0] ^ hist_i[gt*HISTW +: IDXW] ^
                              pc_i[IDXW+1:2];
            assign tagc[gt] = pc_i[IDXW+TAGW-1:IDXW] ^ hist_i[gt*HISTW +: TAGW];
            assign hit[gt]  = (rtag[gt] == tagc[gt]);

            always @* begin
                rtag[gt] = {TAGW{1'b0}};
                rtgt[gt] = {TW{1'b0}};
                rctr[gt] = 3'b000;
                for (kk = 0; kk < TENT; kk = kk + 1)
                    if (kk == idx[gt]) begin
                        rtag[gt] = t_tag[gt*TENT + kk];
                        rtgt[gt] = t_tgt[gt*TENT + kk];
                        rctr[gt] = t_ctr[gt*TENT + kk];
                    end
            end
        end

        // base bimodal counter read
        always @* begin
            bctr_r = 3'b000;
            for (m = 0; m < NB; m = m + 1)
                if (m == pc_i[BIDXW-1:0]) bctr_r = b_ctr[m];
        end

        // base target (BTB) read
        always @* begin
            btgt_r = {TW{1'b0}};
            for (m2 = 0; m2 < NBTB; m2 = m2 + 1)
                if (m2 == pc_i[BTBW+1:2]) btgt_r = b_tgt[m2];
        end

        // provider / alternate selection + 13-way 39-bit target mux
        always @* begin
            hitv = {NT{1'b0}};
            for (m = 0; m < NT; m = m + 1) hitv[m] = hit[m];

            prov = 4'd12;      // base predictor
            alt  = 4'd12;
            n    = 0;
            for (m = NT-1; m >= 0; m = m - 1) begin
                if (hitv[m] && (n == 0)) begin prov = m[3:0]; n = 1; end
                else if (hitv[m] && (n == 1)) begin alt = m[3:0]; n = 2; end
            end

            tgt_mux     = btgt_r;
            alt_tgt_mux = btgt_r;
            ctr_mux     = bctr_r;
            for (m = 0; m < NT; m = m + 1) begin
                if (prov == m) begin
                    tgt_mux = rtgt[m];
                    ctr_mux = rctr[m];
                end
                if (alt == m) alt_tgt_mux = rtgt[m];
            end
        end

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                pred_taken_o[gb]          <= 1'b0;
                pred_tgt_o[gb*TW +: TW]   <= {TW{1'b0}};
                pred_prov_o[gb*4 +: 4]    <= 4'd12;
                pred_alt_o[gb]            <= 1'b0;
            end else begin
                pred_taken_o[gb]          <= ctr_mux[2];
                pred_tgt_o[gb*TW +: TW]   <= tgt_mux;
                pred_prov_o[gb*4 +: 4]    <= prov;
                pred_alt_o[gb]            <= (alt != 4'd12);
            end
        end

    end
    endgenerate

    // ------------------------------------------------------------------
    // update ports
    // ------------------------------------------------------------------
    integer u;
    reg [IDXW+4:0] u_flat;
    reg [3:0]      u_tbl;
    reg [BIDXW-1:0] u_bidx;

    always @(posedge clk) begin
        for (u = 0; u < 2; u = u + 1) begin
            u_tbl  = upd_tbl_i[u*4 +: 4];
            u_flat = {u_tbl[3:0], upd_idx_i[u*IDXW +: IDXW]};
            if (upd_we_i[u] && (u_tbl < NT)) begin
                t_tag[u_flat] <= upd_tag_i[u*TAGW +: TAGW];
                t_ctr[u_flat] <= upd_ctr_i[u*3 +: 3];
                t_tgt[u_flat] <= upd_tgt_i[u*TW +: TW];
            end
        end

        for (u = 0; u < 2; u = u + 1) begin
            if (base_upd_i[u]) begin
                u_bidx = base_idx_i;
                b_ctr[u_bidx] <= (b_ctr[u_bidx] == 3'b111) ? b_ctr[u_bidx] :
                                 (b_ctr[u_bidx] + 1'b1);
                b_tgt[btb_idx_i] <= btb_tgt_i;
            end
        end
    end

endmodule
