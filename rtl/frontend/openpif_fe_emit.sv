// openpif_fe_emit.sv — 12 条 lane 的发射（T-05 对齐级两级拆分的第二级）
//
// 职责
//   用**已寄存**的整行指令起点位图/秩（`openpif_fe_scan` 的 F2 拍结果）做
//   rank/select，取出本拍这一批 12 条 lane 的行内偏移，再做：16/32 bit 取指、
//   预译码、行内窗口截断、预测-taken 分支截断、12 条上限切分、行尾跨行拼接。
//   输出与原 `openpif_fe_align` 的 `w_*` **逐位相同**（tb_align_equiv 1e6 向量）。
//
// 为什么这样分
//   原单拍对齐锥 257 级 / 3.42 ns：真正串行的只有偏移链，本模块承担的部分在
//   偏移已知后本就全并行。把它放在 **F3 拍**（组已在 F3 的那一拍），F2 拍只做
//   扫描 ⇒ 每级深度减半而流水级数不变（CPI 不变）。
//
// 时钟/复位
//   纯组合。调用方（fetch_pipe）在 F3 拍驱动它，结果进 F4 寄存器 / ibuf 写口。
//
// @spec-ref spec/design/microarch/frontend.md §5（F4 对齐/拼接/ibuf 记账）
// @spec-invariant 跨行拼接的 32 bit 指令，其 `uop.ftq_id` 取**低半所在组**的
//   `stitch_ftq_q`（I-103），否则会出现"零 uop 组"⇒ FTQ 永不归还 ⇒ 取指冻结。
// @agent-caution `lane_base` 是"本批在整行指令序列中的起点"（0/12/24）：组后半
//   复用它而不重扫；与 fetch_pipe 的 `grp_lane_base_q` 必须同步。
// ===========================================================================
// openpif_fe_emit — 12 条 lane 的发射（F3 拍组合）
//
// 输入是**已寄存**的整行位图/秩 + 本拍所属组的上下文；lane 基址 `lane_base`
// 让同一份位图连续供 3 批（0/12/24），组后半无需重扫。逐位语义与原
// `openpif_fe_align` 的 pass-2 一致（`tb_align_equiv` 证明）。
module openpif_fe_emit
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    parameter bit FE_BR_OFF6   = 1'b0,
    parameter bit ALIGN_MUTANT = 1'b0,
    // 0 = 本模块内部做 rank/select（0.667 档 FE_ALIGN_STAGES=2，配 r_bm/rank 输入）；
    // 1 = 偏移已由上一拍算好并寄存（2 GHz 档 FE_ALIGN_STAGES=3，走 ofs_* 输入）。
    parameter bit OFS_IN       = 1'b0,
    // 1 = `br_rel_i` 由调用方在**上一拍**算好并寄存（组进 F3 的那一拍与
    // `al_line_base`/`al_branch_pc` 同相）；0 = 本模块按两输入自行比较（默认，
    // 单测/对照实现走这条）。两路逐位等价，见下方 `al_br_same_line` 处注释。
    parameter bit BR_REL_IN    = 1'b0,
    // 1 = 拼接消费判据 `al_pc == stitch_pc_p2_i` 由调用方在**上一拍**算好并寄存
    // （straddle 写拍与下一组进 F3 同拍时用写拍的新值）；0 = 本模块自行比较
    // （默认，单测口径）。逐位等价，见 `p_stitch_c` 处注释。
    parameter bit CONSUME_IN   = 1'b0
) (
    // ---- 整行指令起点（F2 拍扫描结果，已寄存）-----------------------------
    input  logic [31:0]      r_bm,
    input  logic [31:0][5:0] rank,
    // 链 B（组首条是上一行跨行 32 bit 后半时用：从 offset 2 起算）
    input  logic [31:0]      r_bm_s,
    input  logic [31:0][5:0] rank_s,
    // ---- OFS_IN=1：上一拍（F2b）已算好的本批偏移（两条链，按 lane_base 选好）----
    /* verilator lint_off UNUSEDSIGNAL */  // 仅在 OFS_IN=1 分支使用（0.667 档接常量）
    input  logic [6:0]       ofs_A  [13],   // FETCH_INST+1 = 13
    input  logic             ofs4_A [13],
    input  logic [6:0]       ofs_B  [13],
    input  logic             ofs4_B [13],
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [5:0]       lane_base,      // 本批 12 条在整行指令序列中的起点（0/12/24）
    // 本组首块曾消费拼接 ⇒ 后续块必须沿用**链 B** 的编号（否则组的 lane 序号在两条
    // 链之间错位，实测会跳过整条指令：0x6e6 -> 0x6ea）
    input  logic             grp_use_b,
    // ---- 组上下文（与原 fe_align 的 al_* 同名同义）------------------------
    input  logic                al_valid,
    input  logic [VA_W-1:0]     al_pc,
    input  logic [511:0]        al_data,
    input  logic [6:0]          al_bytes,
    input  logic                al_bt,
    input  logic [VA_W-1:0]     al_branch_pc,
    input  logic [VA_W-1:0]     al_btgt,
    input  logic                al_fault,
    input  logic [FTQ_ID_W-1:0] al_ftq,
    input  logic [VA_W-1:0]     al_line_base,
    // ---- 分支 PC 与组基址的 64 B 行号关系（BR_REL_IN=1 时用）----------------
    // {gt, same}：`al_line_base[VA_W-1:6]` 相对 `al_branch_pc[VA_W-1:6]` 的
    // 无符号关系（gt = 组基址行号更大，即分支在更早的行）。调用方在上一拍用
    // 寄存器算好后随组带进 F3，使 F3 拍不再有 33 bit 行号比较器（它曾是
    // `f3_pc_q → ibuf 写口` 的锥头）。
    input  logic [1:0]          br_rel_i,
    // ---- 拼接消费（CONSUME_IN=1 时用）-------------------------------------
    // 上一拍算好/寄存的 `stitch_valid && (al_pc == stitch_pc+2)`；`oA[0]==0` 的
    // 行首条件仍在本模块内判（寄存器输入，锥短）。
    input  logic                stitch_consume_i,
    // 拼接消费比较用的 `stitch_pc+2`（调用方在拼接写拍预算进寄存器）：
    // 省掉消费锥尖的 40 bit 常量加法/借位链（flat 实测该锥 = 全块最差家族，
    // `stitch_pc_q → 写口/影子读` 0.84）。`stitch_pc_q` 本体仍是合并指令的 pc 值。
    input  logic [VA_W-1:0]     stitch_pc_p2_i,
    input  logic                stitch_valid_q,
    input  logic [VA_W-1:0]     stitch_pc_q,
    input  logic [15:0]         stitch_hi_q,
    input  logic [FTQ_ID_W-1:0] stitch_ftq_q,
    input  logic                stitch_page_q,
    // ---- 结果（与原 fe_align 的 w_* 逐位相同）-----------------------------
    output logic [FETCH_INST-1:0][31:0]     w_inst,
    output logic [FETCH_INST-1:0][VA_W-1:0] w_pc,
    // 2026-11-28 零拍锥分解：每 lane 的 pc **相对 `al_line_base`** 的 8 bit 偏移
    // （mod 256；组首条消费拼接时 = stitch_pc − line_base 的补码 = −2）。
    // 用途：loop fill 的连续性判据 `pc[i] == pc[pidx] + len[pidx]` 里两边的组基址
    // **相消**，因此可以在偏移域算（8 bit 加 + 8 bit 等），把 38 bit 加法/比较从
    // "grp_pc_q → fill 连续性"这条锥上摘掉。见 openpif_loop_fill_pipe 的 A 级。
    output logic [FETCH_INST-1:0][7:0]      w_ofs,
    output logic [FETCH_INST-1:0][1:0]      w_len,
    output logic [FETCH_INST-1:0][1:0]      w_uop,
    output logic [FETCH_INST-1:0][5:0]      w_pred,
    output logic [FETCH_INST-1:0]           w_ptaken,
    output logic [FETCH_INST-1:0][VA_W-1:0] w_ptgt,
    output logic [FETCH_INST-1:0][FTQ_ID_W-1:0] w_ftq,
    // TS-47：逐 lane 有效位（= `i < w_cnt`，前缀性质 ⇒ 逐位同值，深度浅一截）。
    // 写口掩码/bypass 选择用它，不再等 popcount。
    output logic w_valid_o [FETCH_INST-1:0],
    output logic [3:0]                      w_cnt,
    output logic                            w_more,
    output logic [5:0]                      w_next_off,
    output logic                            w_stitch_valid,
    output logic [VA_W-1:0]                 w_stitch_pc,
    output logic [15:0]                     w_stitch_hi,
    output logic                            w_stitch_page,
    output logic                            w_page_cross_hit,
    output logic                            w_rvc_stitch_hit,
    output logic                            w_use_b_o       // 本组是否用链 B（供后续块沿用）
);
  localparam int NL = 12;   // FETCH_INST

`ifndef SYNTHESIS
  // 断言：批宽与常量的对应关系（改 FETCH_INST 时必须同步本模块）
  initial begin
    if (FETCH_INST != NL) $error("openpif_fe_emit: FETCH_INST=%0d 与 NL=%0d 不符", FETCH_INST, NL);
  end
`endif

  // ---- 行内 2 bit 头（长度判据）与 16 bit 取指素材 -----------------------
  logic [31:0] t4;
  always_comb begin
    for (int h = 0; h < 32; h++) t4[h] = (al_data[16*h +: 2] == 2'b11);
  end

  // ---- rank/select：本拍 12 条 lane 的行内偏移 ---------------------------
  // 第 i 条（全行序）的秩目标是 lane_base+i+1；无命中 ⇒ 64（哨兵）。
  // o[NL] = 下一批（组后半）首条偏移（供 w_more/w_next_off）。
  // 偏移取 7 bit（0..64）：无命中时给哨兵 **64**，使下游 `o < end_off` 自然为假
  // （6 bit 装不下 64，会绕成 0 ⇒ 假有效，见 T-05 调试记录）。
  // 两套：`oA` = 链 A（正常）、`oB` = 链 B（拼接消费、本行只占 2 B）。`o` 是最终值。
  logic [6:0]  oA   [NL+1];
  logic        l4A  [NL+1];
  logic [6:0]  oB   [NL+1];
  logic        l4B  [NL+1];
  logic [6:0]  o    [NL+1];
  logic        l4   [NL+1];
  generate
  if (!OFS_IN) begin : g_sel_here
    // 0.667 档：本拍自己做 rank/select（走 openpif_fe_sel，逻辑与内联时逐位相同）
    openpif_fe_sel #(.NL(NL)) u_sel (
        .r_bm (r_bm), .rank (rank), .r_bm_s (r_bm_s), .rank_s (rank_s),
        .t4   (t4),   .lane_base (lane_base),
        .oA (oA), .l4A (l4A), .oB (oB), .l4B (l4B)
    );
  end else begin : g_sel_prev
    // 2 GHz 档：偏移由 F2b 拍算好并寄存（lane_base 已在那边用上）
    always_comb begin
      for (int i = 0; i < NL+1; i++) begin
        oA[i]  = ofs_A[i];
        l4A[i] = ofs4_A[i];
        oB[i]  = ofs_B[i];
        l4B[i] = ofs4_B[i];
      end
    end
  end
  endgenerate

  // ---- 组首条跨行拼接消费 ------------------------------------------------
  // 用**链 A 的** lane0（= 组起点偏移）判决，不能用最终 o[0]：后者由本信号选链
  // 决定，会成环。
  // `stitch_pc_p2_i` = stitch_pc+2 在拼接写拍预算好的寄存器（TS-47 刀 1）：
  //   老写法 `al_pc == stitch_pc_q + 2` 的 40 bit 常量加法/借位链是全块最差锥尖
  //   （`blocks-fegp2/3` 的 timing_all.rpt：0.83+ 家族全部起点 stitch_pc_q）。
  logic p_stitch_c;
  // 40 bit 等值比较（`al_pc == stitch_pc+2`）曾是 `f3_pc_q → 写口 / w_stitch_*` 的
  // 锥头。CONSUME_IN=1 时该关系由 fetch_pipe 在 s2→F3 拍算好寄存（写拍同拍换新值），
  // 本模块只保留行首判据；两路逐位等价（比较的两端都是随组寄存的值）。
  generate
  if (CONSUME_IN) begin : g_consume_in
    assign p_stitch_c = stitch_consume_i && (oA[0] == 7'd0);
  end else begin : g_consume_calc
    assign p_stitch_c = stitch_valid_q && (oA[0] == 7'd0) &&
                        (al_pc == stitch_pc_p2_i);
  end
  endgenerate
  // 合法域：跨行 32 bit 的低半必在 64 B 行尾（偏移 62），因此消费拼接时
  // stitch_pc[5:0] 恒为 62 —— 这正是"本行只占 2 B、其后从 offset 2 继续"的前提
  // （链 B）。若断言命中，说明拼接寄存器的来源语义被破坏。
`ifndef SYNTHESIS
  // 诊断（不是断言）：拼接消费时 stitch_pc 的正常取值是行尾 62；出现其它值时要
  // 打印上下文定位（历史上抓到过 0，见 T-05 报告）。
  always_comb begin
    if (p_stitch_c && (stitch_pc_q[5:0] != 6'd62) && $test$plusargs("stitchdbg"))
      $display("[stitch] odd consume: pc=%h lb=%h spc=%h oA0=%0d base=%0d t4_0=%b",
               al_pc, al_line_base, stitch_pc_q, oA[0], lane_base, t4[0]);
  end
`endif

  // 组首条为跨行拼接后半时，本行内的长度由 stitch_pc 决定：
  //   stitch_pc 落在行尾 62 ⇒ 本行只占 2 B（其后的链 = 从 offset 2 起 = 链 B）；
  //   stitch_pc 落在行首  0  ⇒ 整条都在本行（4 B），其后就是链 A 的正常后继。
  logic stitch_l0_4b;
  assign stitch_l0_4b = (stitch_pc_q[5:0] == 6'd0);
  logic use_chain_b;   // 本组用链 B（首块消费拼接，或该组首块已消费、后续块沿用）
  logic use_shift;     // 首块消费拼接 ⇒ lane0 = 合并指令，其余 lane 相对链 B 左移 1
  assign use_chain_b = grp_use_b || (p_stitch_c && !stitch_l0_4b);
  assign use_shift   = (lane_base == 6'd0) && p_stitch_c && !stitch_l0_4b;
  assign w_use_b_o   = use_chain_b;
  always_comb begin
    for (int i = 0; i < NL+1; i++) begin
      if (use_shift && (i == 0)) begin
        o[i]  = 7'd0;          // 组首块 lane0 = 跨行拼接的合并指令（pc = stitch_pc）
        l4[i] = 1'b1;
      end else if (use_chain_b) begin
        o[i]  = oB[i];
        l4[i] = l4B[i];
      end else begin
        o[i]  = oA[i];
        l4[i] = l4A[i];
      end
    end
  end

  // OFS_IN=1（2 GHz 交付态）时 rank/select 及其输入（r_bm/rank/r_bm_s/rank_s/t4）
  // 由上一级（fetch_pipe 的 F2 拍 fe_sel）算好，本模块不读这些口；显式并进观测线
  // 以免 lint 判未用（OFS_IN=0 的对照实现仍在 `g_sel_here` 分支里）。
  /* verilator lint_off UNUSEDSIGNAL */
  logic obs_sel_unused;
  assign obs_sel_unused = (OFS_IN ? ^{r_bm, rank, r_bm_s, rank_s, t4} : 1'b0) ^
                          (BR_REL_IN ? ^{br_rel_i} : 1'b0) ^
                          (CONSUME_IN ? stitch_consume_i : 1'b0);
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 行内窗口 / 分支判据（与原 pass-2 同式）----------------------------
  logic [5:0] al_off0;
  logic [6:0] bytes_eff;
  logic [6:0] p_end_off;
  logic       al_br_same_line;
  logic       al_br_line_gt;
  logic [5:0] al_br_61;     // 刀 2：`al_br_off6[6:1]` = `{1'b0, al_branch_pc[5:1]}`（bit6 恒 0）
  logic [6:0] al_br_off6;   // PERF 档原始 7 bit 比较用
  logic       al_br_b0;     // 刀 2：`al_branch_pc[0]`（分支偏移可为奇：指令中间截断）
  // 刀 2（逐 lane 比较预解码）：分支偏移 `al_br_off6 = {1'b0, al_branch_pc[5:0]}`
  // 一次性拆成两段（旧式每 lane 各跑一遍 7 bit 全宽等值/大小比较器，12 份同构锥）：
  //   `al_br_61` = `al_br_off6[6:1]` = `{1'b0, al_branch_pc[5:1]}`（高位段，bit6 恒 0）
  //   `al_br_b0` = `al_branch_pc[0]`（bit0）
  // 每 lane 改成 (hi, lo) 字典序比较：
  //   等值：`o[i][6:1] == al_br_61` 且 `o[i][0] == al_br_b0`
  //   大小：`o[i][6:1] > al_br_61`，或高位相等且 `o[i][0] > al_br_b0`
  // 分支偏移可以是奇数（`al_branch_pc` 取指令中间偏移，如 0x…7e3），所以 bit0
  // 不是 don't-care，必须显式带上；`o[i]` 虽是 2 B 对齐（bit0=0），`o[i][0] >
  // al_br_b0` 在 `al_br_b0=1` 时恒假，不会误判。哨兵 `o[i]=64` 的 `o[i][6]=1`
  // 令 `o[i][6:1]=32 > al_br_61`（≤31），只会被判 past，与 7 bit 大于逐位相同。
  assign al_off0         = o[0][5:0];   // o[0] 恒 ≤ 62（组起点），[6] 只是哨兵位
  // 组后半的窗口由调用方的 al_bytes（= 64 − 本批首条偏移）保证到行尾，见 fetch_pipe
  assign bytes_eff       = al_bytes;
  // 本 lane 的 pc 恒在 `al_line_base` 那一行内（`o[i] ≤ 64` 哨兵，故 `vpc` 的行号
  // 就是 `al_line_base` 的行号）。于是两条全宽比较可以按行号/偏移拆开：
  //   `vpc[i] == al_branch_pc` ⇔ `same_line && o[i] == al_branch_pc[5:0]`
  //   `vpc[i] >  al_branch_pc` ⇔ `line_gt || (same_line && o[i] > al_branch_pc[5:0])`
  // 其中 `line_gt` = **组基址行号 > 分支 PC 行号**（分支在更早的行 ⇒ 全体 lane 都
  // 已越过它）。逐位等价（行号不等时相等必假、大小关系只由行号决定）。拆开后
  // 每 lane 只剩 6 bit 比较；行号比较（33 bit）由调用方在上一拍寄存
  // （BR_REL_IN=1）或本模块各算一次（BR_REL_IN=0，单测口径）。
  generate
  if (BR_REL_IN) begin : g_br_rel_in
    assign al_br_same_line = br_rel_i[0];
    assign al_br_line_gt   = br_rel_i[1];
  end else begin : g_br_rel_calc
    assign al_br_same_line = (al_line_base[VA_W-1:6] == al_branch_pc[VA_W-1:6]);
    assign al_br_line_gt   = (al_line_base[VA_W-1:6] >  al_branch_pc[VA_W-1:6]);
  end
  endgenerate
  assign al_br_61        = {1'b0, al_branch_pc[5:1]};  // = al_br_off6[6:1]（bit6 恒 0）
  assign al_br_off6      = {1'b0, al_branch_pc[5:0]};  // PERF 档 7 bit 比较
  assign al_br_b0        = al_branch_pc[0];
  always_comb begin
    p_end_off = bytes_eff + {1'b0, al_off0[5:0]};
    if (p_end_off > (ALIGN_MUTANT ? 7'd63 : 7'd64))
      p_end_off = ALIGN_MUTANT ? 7'd63 : 7'd64;
  end

  logic        p_atbr  [NL];
  logic        p_past  [NL];
  logic        p_valid [NL];
  logic        p_stradc[NL];   // 跨行候选（**不含**前缀终止，见下）
  logic        strad_any_c, strad_has_prev, strad_br_past;
  logic [6:0]  strad_prev_off;
  logic        p_strad_any;
  logic [2:0]  p_lenb  [NL];
  logic [VA_W-1:0] vpc [NL];
  logic [7:0]      vpc_lo [NL];
  logic [VA_W-8:0] vpc_hi_p1 [NL];   // = al_line_base[VA_W-1:7] + 1（与低位加并行预算）

  // 逐 lane 的**无前缀依赖**判据（全部可并行）。
  always_comb begin
    for (int i = 0; i < NL; i++)
      vpc_hi_p1[i] = al_line_base[VA_W-1:7] + 1'b1;
    for (int i = 0; i < NL; i++) begin
      // 拼接消费时组首条的行内长度由 stitch 决定（见 stitch_l0_4b）
      p_lenb[i] = ((i == 0) && p_stitch_c) ? (stitch_l0_4b ? 3'd4 : 3'd2)
                                           : (l4[i] ? 3'd4 : 3'd2);
      // 零拍锥头拆分：`al_line_base + o[i]` 的 38 bit 进位链改成
      // "低位 7 bit 加（base 只有 bit6 可能为 1）+ 高位 +1 并行预算 + 1 级 2:1"。
      // 逐位等价（同一算术，低位进位就是高位的增量）。
      vpc_lo[i] = {1'b0, al_line_base[6:0]} + {1'b0, o[i]};
      vpc[i]    = {vpc_lo[i][7] ? vpc_hi_p1[i] : al_line_base[VA_W-1:7], vpc_lo[i][6:0]};
      // 刀 2：等值 = 高 6 bit 全等 且 bit0 全等（(hi, lo) 字典序）；大小 = 高位大于
      // 或（高位相等且低位大于）。分支偏移可为奇数 ⇒ bit0 显式参与。
      // 刀 2 仅在 BR_REL_IN（= TIMING/SCAN_SPLIT）档启用：PERF 档保留 7 bit 全宽
      // 比较的原始写法（实测 PERF 档预解码反而使 Cut C 的最差锥变差 13 ps）。
      if (BR_REL_IN) begin
        p_atbr[i] = al_bt && al_br_same_line &&
                    (o[i][6:1] == al_br_61) && (o[i][0] == al_br_b0);
        p_past[i] = al_bt && (al_br_line_gt ||
                              (al_br_same_line &&
                               ((o[i][6:1] > al_br_61) ||
                                ((o[i][6:1] == al_br_61) && (o[i][0] > al_br_b0)))));
      end else begin
        p_atbr[i] = al_bt && al_br_same_line && (o[i] == al_br_off6);
        p_past[i] = al_bt && (al_br_line_gt ||
                              (al_br_same_line && (o[i] > al_br_off6)));
      end
      p_stradc[i] = (o[i] < p_end_off) && (o[i] + {4'd0, p_lenb[i]} > 7'd64) &&
                    (o[i] < 7'd64);
      // 常量式 payload（pc=base+62、hi=data[511:496]）依赖"straddle 只在偏移 62"。
      // 判据与 p_stradc 同一 always_comb、同一组局部值 ⇒ 不会采到跨块中间态
      // （VCS 对多块 always_comb 逐 delta 采样会误报，见 openpif_f1_pred_sel 注释）。
      `ifndef SYNTHESIS
      if (p_stradc[i] && (o[i] != 7'd62))
        $error("[fe_emit] straddle candidate offset %0d != 62（2 B 对齐不变量破坏）", o[i]);
      `endif
    end
  end

  always_comb begin
    for (int i = 0; i < NL; i++) begin
      p_valid[i] = (o[i] < p_end_off) && !p_past[i] &&
                   (o[i] + {4'd0, p_lenb[i]} <= p_end_off);
    end
  end

  // straddle 仅偏移 62/len4；branch 截断判据按前一 lane 的 past/atbr 单次比较，
  // o 选择与 branch 无关（去掉每 lane 的 past/atbr + 前缀 OR 链）。
  always_comb begin
    strad_any_c = 1'b0;
    strad_has_prev = 1'b0;
    strad_prev_off = 7'd0;
    for (int i = 0; i < NL; i++)
      if (p_stradc[i]) begin
        strad_any_c = 1'b1;
        if (i > 0) begin
          strad_has_prev = 1'b1;
          strad_prev_off = o[i-1];
        end
      end
  end
  assign strad_br_past = strad_has_prev &&
      ((strad_prev_off >= 7'd62) ||
       (al_bt && (al_br_line_gt ||
                  (al_br_same_line &&
                   ((strad_prev_off[6:1] > al_br_61) ||
                    ((strad_prev_off[6:1] == al_br_61) &&
                     (strad_prev_off[0] >= al_br_b0)))))));

  // ---- 前缀性质（TS-47 刀 2 的正确性依据）-------------------------------
  // valid[i]=0 ⇒ valid[j>i]=0：终止项（past/atbr/stradc）进前缀 OR 单调；
  // 窗口项 (o+len > end) 时后继 o[j] ≥ o[i]+len > end 也不可达；o 的哨兵 64
  // 同样判不出窗口。因此 `i < w_cnt` ⟺ p_valid[i]，写口掩码/bypass 选择可用
  // 逐 lane valid 替代 popcount 比较。断言锁住（tb_align_equiv 随机向量覆盖）。
  `ifndef SYNTHESIS
  always_comb begin
    if ($test$plusargs("align_prefix_chk")) begin
      for (int i = 0; i < NL-1; i++)
        if (!p_valid[i] && p_valid[i+1])
          $error("[fe_emit] valid 前缀性质破坏：lane%0d 无效而 lane%0d 有效（end=%0d）",
                 i, i+1, p_end_off);
    end
  end
  `endif
  assign w_valid_o = p_valid;

  assign p_strad_any = strad_any_c && !strad_br_past;

  // ---- 本批有效条数：前缀 tap（p_valid 恒前缀，2 层 AND-OR，替代 4 层 popcount）----
  logic [3:0] p_cnt_taps;
  always_comb begin
    p_cnt_taps[0] = (p_valid[0] & ~p_valid[1]) | (p_valid[2] & ~p_valid[3]) |
                    (p_valid[4] & ~p_valid[5]) | (p_valid[6] & ~p_valid[7]) |
                    (p_valid[8] & ~p_valid[9]) | (p_valid[10] & ~p_valid[11]);
    p_cnt_taps[1] = (p_valid[1] & ~p_valid[3]) | (p_valid[5] & ~p_valid[7]) |
                    (p_valid[9] & ~p_valid[11]);
    p_cnt_taps[2] = (p_valid[3] & ~p_valid[7]) | p_valid[11];
    p_cnt_taps[3] = p_valid[7];
  end

  // ---- 输出 --------------------------------------------------------------
  logic [8:0]      boff;
  logic [15:0]     hw;
  logic [31:0]     iinst;
  logic [1:0]      ilen;
  logic [15:0]     uop_lo;   // uop 计数只看低 16 bit（见 w_uop 处）
  logic [VA_W-1:0] ipc;
  fe_pred_t        pd;
  always_comb begin
    w_inst = '0; w_pc = '0; w_ofs = '0; w_len = '0; w_uop = '0; w_pred = '0;
    w_ptaken = '0; w_ptgt = '0; w_ftq = '0;
    w_cnt = 4'd0; w_more = 1'b0; w_next_off = 6'd0;
    w_stitch_valid = 1'b0; w_stitch_pc = '0; w_stitch_hi = '0; w_stitch_page = 1'b0;
    w_page_cross_hit = 1'b0; w_rvc_stitch_hit = 1'b0;

    // 循环用的临时量在块首统一给默认值（块内声明会判 latch）
    boff   = 9'd0;
    hw     = 16'd0;
    iinst  = 32'd0;
    ilen   = 2'd2;
    uop_lo = 16'd0;
    ipc   = '0;
    pd    = '0;

    if (al_valid && !al_fault) begin
      w_cnt = p_cnt_taps;
      // 统计位：能进入本 lane 时即置（不要求最终 emit，legacy 语义）
      if (p_stitch_c && (o[0] < p_end_off)) begin
        w_rvc_stitch_hit = 1'b1;
        if (stitch_page_q) w_page_cross_hit = 1'b1;
      end
      for (int i = 0; i < NL; i++) begin
        boff  = {o[i][5:0], 3'b000};
        hw    = 16'd0; iinst = 32'd0; ilen = 2'd2; ipc = '0; pd = '0;
        if (p_valid[i]) begin
          hw = al_data[boff +: 16];
          ipc = vpc[i];
          if (i == 0 && p_stitch_c) begin
            iinst = {hw, stitch_hi_q};
            ipc   = stitch_pc_q;
            ilen  = 2'd0;
            w_rvc_stitch_hit = 1'b1;
            if (stitch_page_q) w_page_cross_hit = 1'b1;
          end else begin
            ilen  = l4[i] ? 2'd0 : 2'd2;
            iinst = l4[i] ? al_data[boff +: 32] : {16'b0, hw};
          end
          pd = fe_predecode(iinst, ilen);
          w_inst[i]  = iinst;
          w_pc[i]    = ipc;
          // 偏移域（mod 256）：正常 lane 直接是 rank/select 的偏移；拼接消费的
          // lane 0 的 pc 是 `stitch_pc_q`（行尾前 2 B），其偏移即 stitch−line_base。
          w_ofs[i]   = (i == 0 && p_stitch_c)
                       ? (stitch_pc_q[7:0] - al_line_base[7:0])
                       : {1'b0, o[i]};
          w_len[i]   = ilen;
          // TS-48 刀 3：`fe_uop_count` 只读 inst[6:0] 与 inst[14:12] ⇒ 只取**低
          // 16 bit** 就够（拼接消费的 lane0 低半是 `stitch_hi_q`，其余是 `hw`）。
          // 逐位等价，但把这一支从 512→32 bit 的取字 mux 上摘到 16 bit 上
          // （`w_inst` 仍走 32 bit 取字，不受影响）。
          uop_lo     = (i == 0 && p_stitch_c) ? stitch_hi_q : hw;
          w_uop[i]   = fe_uop_count({16'b0, uop_lo}, ilen);
          w_pred[i]  = {pd.is_branch, pd.is_jalr, pd.is_call, pd.is_ret, pd.is_csr, pd.is_fence_i};
          // legacy（两套实现一致）：消费拼接后**同一组**所有 lane 都取 stitch 组的 id
          w_ftq[i]   = p_stitch_c ? stitch_ftq_q : al_ftq;
          w_ptaken[i]= p_atbr[i];
          w_ptgt[i]  = p_atbr[i] ? al_btgt : '0;
        end
      end
      // 组尾：第 12 条之后还有指令、且第 12 条不是分支（与 legacy 的
      // `w_cnt==FETCH_INST && !atbr[11] && p_ofs[12] < p_end_off` 同式）。
      // TS-47 刀 2：`w_cnt==NL` ⟺ `p_valid[NL-1]`（前缀性质）⇒ 少等一级
      // popcount，bypass 选择/组后半预算提前。
      if (p_valid[NL-1] && !p_atbr[NL-1] && (o[NL] < p_end_off)) begin
        w_more     = 1'b1;
        w_next_off = o[NL][5:0];
      end
      // 行尾跨行拼接：本批内至多一条，且必然是行内偏移 62 的 4 B 指令
      // （指令起点恒 2 B 对齐 ⇒ `o+len > 64 ⇒ o=62, len=4`）。因此其 pc/高半/page
      // 都由 `al_line_base` 直接给出（pc = base+62，高半 = data[511:496]，
      // 跨页 ⇔ base[11:6]==0x3f），不再走 12 路优先级 mux + 取字 mux。
      // 同式在 P 级（fetch_pipe 的 grp 拍）保持一致。
      w_stitch_valid = p_strad_any;
      w_stitch_pc    = p_strad_any ? {al_line_base[VA_W-1:6], 6'd62} : '0;
      w_stitch_hi    = p_strad_any ? al_data[496 +: 16] : 16'd0;
      w_stitch_page  = p_strad_any && (al_line_base[11:6] == 6'h3f);
    end else if (al_valid) begin
      // fault 组：一个携带异常的条目（组起始 PC）
      w_inst[0] = 32'h0000_0000;
      w_pc[0]   = al_pc;
      w_ofs[0]  = al_pc[7:0] - al_line_base[7:0];
      w_len[0]  = 2'd2;
      w_uop[0]  = 2'd1;
      w_cnt     = 4'd1;
    end
  end
endmodule
