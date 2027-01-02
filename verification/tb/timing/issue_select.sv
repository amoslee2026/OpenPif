// issue_select.sv -- OPENPIF issue-select micro-benchmark (canonical form).
//
// 64 issue-queue entries (ready + cancel masks), per-entry opclass, per-entry
// age.  Ports: 4 ALU-class ports (branch shares this class), 1 MUL/DIV,
// 1 FP, 2 AGU.
//
// Arbitration is a rank scheme, not a per-port serial chain: each eligible
// entry compares itself against every same-class eligible entry (age, tie ->
// lower index) and derives its rank with a balanced popcount tree.  Port p of
// a class grants the entry whose rank equals p, so all 8 grants come out of
// one comparator array in parallel (depth ~ compare + 6-level popcount +
// rank compare).
//
// Storage is 64 x 6-bit flop age counters -- no memory macro.
`timescale 1ps/1ps

module issue_select #(
    parameter integer N  = 64,
    parameter integer AW = 6,
    parameter integer TW = 6,
    parameter integer OW = 2          // 0 ALU/Branch, 1 MUL/DIV, 2 FP, 3 AGU
) (
    input  wire            clk,
    input  wire            rst_n,
    input  wire [N-1:0]    ready_i,
    input  wire [N-1:0]    cancel_i,
    input  wire [N*OW-1:0] opc_i,

    output wire [4*N-1:0]  grant_alu_o,   // 4 ports, one-hot each
    output wire [N-1:0]    grant_mul_o,
    output wire [N-1:0]    grant_fp_o,
    output wire [2*N-1:0]  grant_agu_o,   // 2 ports
    output wire [7:0]      any_o
);

    localparam integer NC = 4;
    localparam integer CW = 7;            // popcount word width (0..64)

    wire [N-1:0] elig = ready_i & ~cancel_i;

    // ---- class decode ----------------------------------------------------
    wire [NC-1:0] cls [0:N-1];
    genvar gi;
    generate
        for (gi = 0; gi < N; gi = gi + 1) begin : g_cls
            assign cls[gi][0] = (opc_i[gi*OW +: OW] == 2'd0);
            assign cls[gi][1] = (opc_i[gi*OW +: OW] == 2'd1);
            assign cls[gi][2] = (opc_i[gi*OW +: OW] == 2'd2);
            assign cls[gi][3] = (opc_i[gi*OW +: OW] == 2'd3);
        end
    endgenerate

    // ---- age storage -----------------------------------------------------
    reg  [TW-1:0] age [0:N-1];
    wire [N*TW-1:0] age_flat;
    generate
        for (gi = 0; gi < N; gi = gi + 1) begin : g_age
            assign age_flat[gi*TW +: TW] = age[gi];
        end
    endgenerate

    // ---- pairwise age comparison + per-entry rank -------------------------
    reg  [N*N-1:0]  older;                // older[i][j] = j is older than i
    reg  [N*CW-1:0] t0, t1, t2, t3, t4, t5, t6;
    reg  [N*CW-1:0] rank;
    reg  [TW-1:0]   ai, aj;
    integer         i, j, k;

    always @* begin
        for (i = 0; i < N; i = i + 1) begin
            for (j = 0; j < N; j = j + 1) begin
                ai = age_flat[i*TW +: TW];
                aj = age_flat[j*TW +: TW];
                older[i*N + j] = elig[j] & cls[j][opc_i[i*OW +: OW]] &
                                 ((aj < ai) | ((aj == ai) & (j < i)));
                t0[j*CW +: CW] = {{(CW-1){1'b0}}, older[i*N + j]};
            end
            // balanced popcount: 64 -> 32 -> 16 -> 8 -> 4 -> 2 -> 1
            for (k = 0; k < 32; k = k + 1)
                t1[k*CW +: CW] = t0[(2*k)*CW +: CW] + t0[(2*k+1)*CW +: CW];
            for (k = 0; k < 16; k = k + 1)
                t2[k*CW +: CW] = t1[(2*k)*CW +: CW] + t1[(2*k+1)*CW +: CW];
            for (k = 0; k <  8; k = k + 1)
                t3[k*CW +: CW] = t2[(2*k)*CW +: CW] + t2[(2*k+1)*CW +: CW];
            for (k = 0; k <  4; k = k + 1)
                t4[k*CW +: CW] = t3[(2*k)*CW +: CW] + t3[(2*k+1)*CW +: CW];
            for (k = 0; k <  2; k = k + 1)
                t5[k*CW +: CW] = t4[(2*k)*CW +: CW] + t4[(2*k+1)*CW +: CW];
            t6[0 +: CW]    = t5[0 +: CW] + t5[CW +: CW];
            rank[i*CW +: CW] = t6[0 +: CW];
        end
    end

    // ---- grants: rank p inside a class wins port p ------------------------
    wire [N-1:0] r0, r1, r2, r3, rm, rf, ra0, ra1;
    generate
        for (gi = 0; gi < N; gi = gi + 1) begin : g_gr
            assign r0[gi]  = elig[gi] & cls[gi][0] & (rank[gi*CW +: CW] == 7'd0);
            assign r1[gi]  = elig[gi] & cls[gi][0] & (rank[gi*CW +: CW] == 7'd1);
            assign r2[gi]  = elig[gi] & cls[gi][0] & (rank[gi*CW +: CW] == 7'd2);
            assign r3[gi]  = elig[gi] & cls[gi][0] & (rank[gi*CW +: CW] == 7'd3);
            assign rm[gi]  = elig[gi] & cls[gi][1] & (rank[gi*CW +: CW] == 7'd0);
            assign rf[gi]  = elig[gi] & cls[gi][2] & (rank[gi*CW +: CW] == 7'd0);
            assign ra0[gi] = elig[gi] & cls[gi][3] & (rank[gi*CW +: CW] == 7'd0);
            assign ra1[gi] = elig[gi] & cls[gi][3] & (rank[gi*CW +: CW] == 7'd1);
        end
    endgenerate

    assign grant_alu_o = {r3, r2, r1, r0};
    assign grant_mul_o = rm;
    assign grant_fp_o  = rf;
    assign grant_agu_o = {ra1, ra0};
    assign any_o = {|r0, |r1, |r2, |r3, |rm, |rf, |ra0, |ra1};

    // ---- age update -------------------------------------------------------
    wire [N-1:0] granted = r0 | r1 | r2 | r3 | rm | rf | ra0 | ra1;

    integer k2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (k2 = 0; k2 < N; k2 = k2 + 1) age[k2] <= {TW{1'b0}};
        end else begin
            for (k2 = 0; k2 < N; k2 = k2 + 1) begin
                if (granted[k2])
                    age[k2] <= {TW{1'b0}};
                else if (ready_i[k2] && (age[k2] != {TW{1'b1}}))
                    age[k2] <= age[k2] + 1'b1;
            end
        end
    end

endmodule
