// rename_alloc.sv -- OPENPIF rename / allocation micro-benchmark (canonical form).
//
// 6-wide rename: 12 architectural source reads (6 lanes x 2), 6 destination
// writes, and a FIFO-pointer freelist (head/tail counters into a 256-entry
// free-tag array): allocate = 6 consecutive reads at head, retire = writes at
// tail.  No find-first-set / bit-vector pop chain.
// Plus 4 checkpoints (RAT snapshots) with restore muxes.
//
// RAT / checkpoint / freelist storage are flop arrays (no macros): the free
// array read is therefore a 256:1 mux tree instead of a macro port.
`timescale 1ps/1ps

module rename_alloc #(
    parameter integer NA  = 64,     // architectural registers (RAT entries)
    parameter integer NP  = 256,    // physical registers (freelist depth)
    parameter integer TW  = 8,      // physical tag width
    parameter integer AW  = 6,      // architectural index width
    parameter integer WD  = 6,      // rename width
    parameter integer RT  = 8,      // retire (free) ports
    parameter integer NCK = 4       // checkpoints
) (
    input  wire                  clk,
    input  wire                  rst_n,

    // source lookup
    input  wire [WD*AW-1:0]      src_a_i,
    input  wire [WD*AW-1:0]      src_b_i,
    input  wire [WD-1:0]         lane_vld_i,
    output reg  [WD*2*TW-1:0]    src_tag_o,

    // allocation from the free-list FIFO
    input  wire                  alloc_en_i,
    output reg  [WD*TW-1:0]      alloc_tag_o,
    output reg  [WD-1:0]         alloc_vld_o,
    output wire [TW-1:0]         free_count_o,

    // destination rename write
    input  wire [WD-1:0]         dst_we_i,
    input  wire [WD*AW-1:0]      dst_i,
    input  wire [WD*TW-1:0]      dst_tag_i,

    // retirement returns tags to the FIFO tail
    input  wire [RT-1:0]         retire_vld_i,
    input  wire [RT*TW-1:0]      retire_tag_i,

    // checkpoints
    input  wire [NCK-1:0]        ck_create_i,
    input  wire [NCK-1:0]        ck_restore_i
);

    localparam integer PW = 8;      // FIFO pointer width (NP = 256)

    reg [TW-1:0] rat  [0:NA-1];
    reg [TW-1:0] ckpt [0:NCK*NA-1];
    reg [TW-1:0] frq  [0:NP-1];     // free-tag FIFO storage
    reg [PW-1:0] head, tail;
    reg [PW:0]   cnt;               // occupancy

    integer p, w, r, c;

    // ------------------------------------------------------------------
    // RAT read (12 ports) with same-cycle rename bypass
    // ------------------------------------------------------------------
    reg [AW-1:0] raddr;
    reg [TW-1:0] rdata;

    always @* begin
        for (p = 0; p < WD; p = p + 1) begin
            raddr = src_a_i[p*AW +: AW];
            rdata = rat[raddr];
            for (w = 0; w < WD; w = w + 1)
                if (dst_we_i[w] && (dst_i[w*AW +: AW] == raddr))
                    rdata = dst_tag_i[w*TW +: TW];
            src_tag_o[p*TW +: TW] = rdata;
        end
    end

    always @* begin
        for (p = 0; p < WD; p = p + 1) begin
            raddr = src_b_i[p*AW +: AW];
            rdata = rat[raddr];
            for (w = 0; w < WD; w = w + 1)
                if (dst_we_i[w] && (dst_i[w*AW +: AW] == raddr))
                    rdata = dst_tag_i[w*TW +: TW];
            src_tag_o[(WD+p)*TW +: TW] = rdata;
        end
    end

    // ------------------------------------------------------------------
    // allocation: WD consecutive FIFO entries starting at head
    // ------------------------------------------------------------------
    reg [PW-1:0] rd_ptr;
    always @* begin
        for (p = 0; p < WD; p = p + 1) begin
            rd_ptr = head + p[PW-1:0];
            alloc_tag_o[p*TW +: TW] = frq[rd_ptr];
            alloc_vld_o[p]          = alloc_en_i & lane_vld_i[p] &
                                      (cnt > p[PW:0]);
        end
    end

    assign free_count_o = cnt[TW-1:0];

    // ------------------------------------------------------------------
    // checkpoint restore source mux (4:1 per RAT entry)
    // ------------------------------------------------------------------
    reg [1:0]    csel;
    reg          ck_any;
    reg [TW-1:0] ck_rd [0:NA-1];

    always @* begin
        ck_any = |ck_restore_i;
        csel   = 2'd0;
        for (c = NCK-1; c >= 0; c = c - 1)
            if (ck_restore_i[c]) csel = c[1:0];
        for (p = 0; p < NA; p = p + 1)
            ck_rd[p] = ckpt[csel*NA + p];
    end

    // ------------------------------------------------------------------
    // state update
    // ------------------------------------------------------------------
    wire [3:0] n_alloc = alloc_vld_o[0] + alloc_vld_o[1] + alloc_vld_o[2] +
                         alloc_vld_o[3] + alloc_vld_o[4] + alloc_vld_o[5];
    reg  [3:0] n_ret;

    always @* begin
        n_ret = 1'b0;
        for (r = 0; r < RT; r = r + 1) n_ret = n_ret + retire_vld_i[r];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (p = 0; p < NA; p = p + 1) rat[p] <= p[TW-1:0];
            for (p = 0; p < NP; p = p + 1) frq[p] <= (p + NA) % NP;
            head <= {PW{1'b0}};
            tail <= NA[PW-1:0];
            cnt  <= NP[PW:0] - NA[PW:0];
        end else begin
            for (p = 0; p < NA; p = p + 1)
                if (ck_any)
                    rat[p] <= ck_rd[p];
            for (w = 0; w < WD; w = w + 1)
                if (dst_we_i[w] && !ck_any)
                    rat[dst_i[w*AW +: AW]] <= dst_tag_i[w*TW +: TW];
            for (c = 0; c < NCK; c = c + 1)
                if (ck_create_i[c])
                    for (p = 0; p < NA; p = p + 1)
                        ckpt[c*NA + p] <= rat[p];

            for (r = 0; r < RT; r = r + 1)
                if (retire_vld_i[r])
                    frq[tail + r[PW-1:0]] <= retire_tag_i[r*TW +: TW];

            head <= head + n_alloc;
            tail <= tail + n_ret;
            cnt  <= cnt - n_alloc + n_ret;
        end
    end

endmodule
