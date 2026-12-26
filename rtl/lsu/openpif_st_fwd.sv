// openpif_st_fwd.sv — store-to-load forwarding 命中/覆盖判定（memory.md §7）
//
// 职责
//   对 96 项 SQ 做 `pa[PA_W-1:4]` 比较，判定 load 的每个字节是否被 **更老的、
//   已拿到数据的、非 SC、非 nc** store 完全覆盖；覆盖则给出转发数据与来源项，
//   否则给出 replay 目标（最老的覆盖不足 store）。转发必须遵守程序序：**更年轻
//   的重叠 store 的字节胜出**，因此"完全覆盖项"只有在它同时是最年轻的重叠项时才可
//   转发（见 I-2a / O-01）。
//
// 时钟 / 复位
//   无（纯组合；结果在 E1 末随流水寄存器进 E2/M1）。
//
// 结构（I-499 树化 → STFWD-BANK 银行化 one-hot 归约，零拍逐位等价）
//   历史：① 串行扫描（96 级依赖链，≈95–120 级）；② 三条 7 层 2:1 锦标赛树
//   （1.4208 ns / 102 级）；③ 本版把 ② 的"逐层 16 b 模差比较"换成**两级 one-hot
//   归约**：
//     第 1 级：96 项切成 16 个 bank（每 bank 6 项），bank 内 6 项两两比较
//             （15 个比较器**同层并行**，只依赖叶子键）⇒ 每项一个 one-hot 选中位，
//             再用 one-hot 把该 bank 的胜者键或出来（"部分优先级"）；
//     第 2 级：16 个 bank 胜者再做一次 16 选 1 的 one-hot 归约（120 个比较器并行）。
//   为什么快：2:1 锦标赛树每层都要"比较 + 键搬运"串一级，96 项要 **7 级**
//   （实测 7×141 ps ≈ 0.99 ns = 关键路径的 70%）；one-hot 归约把整棵树压到
//   **2 个比较级**，比较器全部同层（与树深无关），代价是面积（见报告 A/B）。
//
// 年龄键（把"最年轻/最老"变成一个无符号最小值）
//   `age = ld_seq − sq_seq`（16 b 模差）。候选已按 `lsu_is_older` 过滤 ⇒
//   `age ∈ [1, 0x7FFF]`。于是：
//     * 候选集合内 **最年轻 = age 最小**（同一半窗内标量序），**最老 = age 最大**；
//     * `age` 相同时旧扫描口径"保留较小 idx" ⇒ 键取 `{age, idx}` 的**最小**即可
//       （模差 + 平局口径全部塌进这一个比较，不再要 vld 三态 mux）；
//     * 无效项（未覆盖 / 非候选）-> `age = '1`（哨兵）：对 young 树它是最大键、
//       对 old 树（键用 `~age`，有效值 ∈ [0x8000,0xFFFE]）它同样是最大键 ⇒
//       **无效项永远输**，键里不再需要 vld 位；根本有效 = root `age != '1'`。
//   one-hot 键还随胜者搬 1 bit `covered`（只有"最年轻重叠"树用）：
//   I-2a 的 ④+⑤ 于是塌成 `hit = 最年轻重叠项覆盖`——证明：覆盖项必是重叠项 ⇒
//   `age(young_ovl) ≤ age(young_cover)`，且覆盖项 ∈ 重叠集合 ⇒ 反向亦成立；
//   `blk`(= 存在比覆盖项更年轻的重叠项) ⟺ `young_ovl` 不是覆盖项
//   ⇒ 关键路径上**只剩一条树**，不再有 ④+⑤ 的额外比较。
//
// 关键不变量
//   I-1 转发条件全满足（§7）：同 16 B 窗口、addr_valid && data_valid、load 字节
//       ⊆ store 字节（字节粒度、不要求同宽）、store 老于 load、store 非 sc、非 nc、
//       非 "RMW 终值未落表" 的 AMO（`sq_amo_pend_i`）。字节覆盖一律在 **32 B 视图**
//       （低 16 B = load 的窗口，高 16 B = 其后的相邻窗口）上计算，不能用 `[15:0]`
//       截断（B-13）。本实现把字节使能换成**区间包含**
//       （`[st_base, st_end) ⊇ [ld_base, ld_end)`）在同一 32 B 视图里算：
//       `st_base = 32 + 16·(win − ld_win) + off`（+32 把负偏移抬成无符号偏置）。
//   I-2 多个候选时选 **最年轻的更老 store**；`seq` 必须是**程序序**（LSU 顶层用
//       `po_base + (rob_tag − head_tag)` 生成，见 `lsu_po_seq`）。
//   I-2a（O-01 程序序）见上面"年龄键"段：`hit = young_ovl && covered[young_ovl]`。
//   I-3 未完全覆盖但存在更老重叠 store ⇒ `replay_o=1`，`replay_wait_idx_o` 指向
//       **最老**的重叠项（其 `wb_ack` 到达后即可重发，§7 `wait_sq_idx`）。
//       `lo_win`（前一个 16 B 窗口）项只参与 overlap/replay，永不构成完全覆盖。
//   I-4 无更老重叠项 ⇒ 不转发也不 replay，直接走 L1D。
//   I-5 `ld_no_fwd_i`（FP load）时不给转发，但把任意更老重叠 store 判成 replay；
//       等"最年轻覆盖项"（若有）否则"最老重叠项"——两者都随 wb_ack 消失，逐次收敛。
//
// 转发数据通路（只有 64 b 宽 + 3 级字节桶移）
//   命中项必与 load **同窗口**（`covered` 排除 `lo_win`；`hi_win` 基址 ≥16 装不下
//   off<16 的 load 字节区间），且 `ld_off ≥ st_off`、`ld_nb + (ld_off−st_off) ≤ st_nb`
//   ⇒ load 的字节就是 `sq_data[hit_idx]` 右移 `(ld_off−st_off)` 个字节后的低 `ld_nb`
//   字节。差值 ∈ [0,7] ⇒ 取 3 bit 模差（4 bit 差的低 3 位与它相同），桶移只有 3 级。
//
// @spec-ref spec/design/microarch/memory.md §7（表 4×4 的 F/R 判定）
// @spec-ref spec/design/microarch/memory.md §4（E1 AGU -> E2 CAM 时序）
// @spec-ref spec/design/microarch/fpu_vector.md §4（FP load 不走整数转发）
// @agent-caution 覆盖判定必须逐字节，不能用宽度比较：`F` 行的"1 B store 转发
//   给 4 B load"是合法 `R`（replay），反过来 8 B store 覆盖 1 B load 是 `F`。

module openpif_st_fwd
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic                     ld_valid_i,
    input  logic [PA_W-1:0]          ld_pa_i,      // 窗口内偏移取 pa[3:0]
    input  logic [3:0]               ld_nbytes_i,
    input  logic [SEQ_W-1:0]         ld_seq_i,
    input  logic                     ld_nc_i,
    input  logic                     ld_no_fwd_i,  // FP load：不转发，只按重叠判 replay
    // SQ CAM 视图
    input  logic [SQ_ENTRIES-1:0]            sq_valid_i,
    input  logic [SQ_ENTRIES-1:0][PA_W-1:0]  sq_pa_i,
    input  logic [SQ_ENTRIES-1:0][63:0]      sq_data_i,
    // 访问字节数（5 bit）：普通 store = 元素宽度；I-110 成对 store（`sdd/swd`）
    //   = 2×元素（16 B / 8 B）—— CAM 的字节覆盖/重叠判定必须看到全范围。
    input  logic [SQ_ENTRIES-1:0][4:0]       sq_nbytes_i,
    input  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_seq_i,
    input  logic [SQ_ENTRIES-1:0]            sq_nc_i,
    input  logic [SQ_ENTRIES-1:0]            sq_sc_i,
    // I-110：成对 store 的 `data` 只装**低半**，高半在 SQ 的 `data2` 里；转发电平
    //   只有一条 64 bit 数据总线 ⇒ 成对 store 一律**不转发**，与它重叠的 load 走
    //   replay-wait（等它 drain 后从 L1D 重读），语义与 I-93 一致。
    input  logic [SQ_ENTRIES-1:0]            sq_pair_i,
    // AMO RMW 项且 RMW 终值尚未落覆盖表（= SQ `data` 字段还是分配时的 rs2 操作数）。
    //   这类项**不许**进 covered（重叠照旧给 replay）。
    input  logic [SQ_ENTRIES-1:0]            sq_amo_pend_i,
    // 结果
    output logic                     fwd_hit_o,
    output logic [63:0]              fwd_data_o,
    output logic [SQ_W-1:0]          fwd_idx_o,
    output logic                     replay_o,
    output logic [SQ_W-1:0]          replay_wait_idx_o
);


  // 16 B 窗口号（pa[PA_W-1:4]）的宽度；`WIN_INC` = 窗口号 +1
  localparam int WIN_NUM_W = PA_W - 4;
  localparam logic [WIN_NUM_W-1:0] WIN_INC = 1;

  // 32 B 视图内的字节区间（偏置 32，全无符号；7 bit 足够到 79）
  localparam int POS_W = 7;

  // ---- one-hot 归约几何 ------------------------------------------------
  // 年龄键 = {age, pref, idx}（pref 只有 young-overlap 树用：同龄时覆盖优先）；
  // `age == '1` 是"本项不参与"的哨兵（见文件头"年龄键"段）。
  localparam int AGE_W = SEQ_W + SQ_W + 1;
  localparam logic [SEQ_W-1:0] AGE_NIL = '1;
  // bank 化：SQ_ENTRIES(96) = 16 bank × 6 项。GRP 必须整除 SQ_ENTRIES。
  localparam int GRP  = 6;
  localparam int NGRP = SQ_ENTRIES / GRP;

  logic                   ld_en;                 // load 参与判定的使能
  logic [POS_W-1:0]       ld_base, ld_end;
  logic [SQ_ENTRIES-1:0]  cand;                  // 同窗口（或相邻窗口）+ 更老 + 域匹配
  logic [SQ_ENTRIES-1:0]  hi_win;                // store 落在 load 基窗口之后那个 16 B 窗口
  logic [SQ_ENTRIES-1:0]  lo_win;                // store 落在 load 基窗口之前那个 16 B 窗口
  logic [SQ_ENTRIES-1:0]  overlap;               // 至少覆盖 load 的一个字节
  logic [SQ_ENTRIES-1:0]  covered;               // 完全覆盖 load 字节

  // ---- 年龄键（三条选择树共用同一套 bank 归约，只差 `tdist` / `tpref`）----
  //   t=0 young-covered  `age = covered ? age : NIL`
  //   t=1 young-overlap  `age = overlap ? age : NIL`；平局位 `tpref = ~covered`
  //       （同龄时**覆盖项优先** ⇒ 与 `young_cover` 选出同一项，见"键布局"）
  //   t=2 old-uncovered  `age = ~age`（有效值 ∈ [0x8000,0xFFFE]）⇒ 取最小 = 最老
  // 键布局 = {age, pref, idx}（高位在前），无符号最小 = 字典序最小：
  //   age 最小 -> pref 最小 -> idx 最小。`pref` 只有 t=1 用（同龄时覆盖优先），
  //   其它树恒 0。
  logic [2:0][SQ_ENTRIES-1:0][SEQ_W-1:0] tdist;
  logic [2:0][SQ_ENTRIES-1:0]            tpref;
  logic [2:0][NGRP-1:0][AGE_W-1:0]       gkey;   // bank 胜者键（第 1 级结果）
  logic [2:0][AGE_W-1:0]                 root_key;

  logic [SEQ_W-1:0] yc_d, yo_d, ro_d;            // 三条树的胜者 age
  logic [SQ_W-1:0]  yc_idx, yo_idx, ro_idx;
  logic             yo_cov;

  logic            hit_vld, blk_vld, rpl_vld, yc_vld;
  logic [SQ_W-1:0] hit_idx, blk_idx, rpl_idx;

  // 命中项数据（64 b，按 `ld_off − st_off` 字节对齐后按 `ld_nb` 掩码）
  logic [63:0] hit_data;
  logic [2:0]  fwd_sh_b;             // 字节差（命中时 ∈ [0,7]）
  logic [63:0] fwd_sh;
  logic [7:0]  fwd_ones;
  logic [63:0] fwd_mask;

  // ---- 逐项分类（全部并行；掩码/窗口/覆盖归约已塌成 7 b 区间比较）------
  assign ld_en   = ld_valid_i && (ld_nbytes_i != 4'd0);
  assign ld_base = POS_W'(32) + POS_W'(ld_pa_i[3:0]);
  assign ld_end  = ld_base + POS_W'(ld_nbytes_i);

  for (genvar i = 0; i < SQ_ENTRIES; i++) begin : g_ent
    logic [POS_W-1:0] st_base, st_end;
    logic [SEQ_W-1:0] age;         // ld_seq − sq_seq（模差），候选 ∈ [1, 0x7FFF]
    logic             older;

    // store 的字节区间挪到 load 的 32 B 视图：base = 32 + 16·(win − ld_win) + off
    // （后一窗口 +16，前一窗口 −16；两者互斥，偏置 32 让结果全无符号）
    assign hi_win[i] = (sq_pa_i[i][PA_W-1:4] == (ld_pa_i[PA_W-1:4] + WIN_INC));
    assign lo_win[i] = (sq_pa_i[i][PA_W-1:4] == (ld_pa_i[PA_W-1:4] - WIN_INC));
    assign st_base   = POS_W'(32) + POS_W'(sq_pa_i[i][3:0]) +
                       (hi_win[i] ? POS_W'(16) : POS_W'(0)) -
                       (lo_win[i] ? POS_W'(16) : POS_W'(0));
    assign st_end    = st_base + POS_W'(sq_nbytes_i[i]);

    // 年龄（`lsu_is_older` 的同一口径）：older = (ld_seq − seq) ∈ [1, 2^15)
    assign age   = ld_seq_i - sq_seq_i[i];
    assign older = (age != '0) && !age[SEQ_W-1];

    // -------- I-93：nc 与 cacheable 两个域隔离比较 --------------------
    // PMA 决定同一地址只可能有一种属性 ⇒ nc load 只与 nc store 比、cacheable 只与
    // cacheable 比。nc load 的修法是"等写回后重发"（数据必须来自总线）：
    // 同址重叠的更老 nc store ⇒ replay，等它 `wb_ack`（= `WN` 已被 L2 接受）后重发。
    assign cand[i] = ld_en && sq_valid_i[i] && (sq_nc_i[i] == ld_nc_i) && older &&
                     ((sq_pa_i[i][PA_W-1:4] == ld_pa_i[PA_W-1:4]) || hi_win[i] || lo_win[i]);

    // 区间相交 = 至少覆盖 load 的一个字节（load 非空由 `ld_en` 保证；store 的
    // `nbytes==0` 是空区间，必须显式排除——半开区间的端点会假相交）
    assign overlap[i] = cand[i] && (sq_nbytes_i[i] != 5'd0) &&
                        (st_base < ld_end) && (ld_base < st_end);

    // SC 项不转发（payload 是操作数）。nc load 不走"覆盖转发"（必须等写回重发）。
    // **lo_win 项不许转发**：它的字节在 load 视图里整体错位 16 B。
    assign covered[i] = cand[i] && !ld_nc_i && !sq_sc_i[i] && !lo_win[i] &&
                        !sq_pair_i[i] && !sq_amo_pend_i[i] &&
                        (st_base <= ld_base) && (st_end >= ld_end);

    // 年龄键：无效项一律哨兵（young 树里是最大键；old 树用 ~age，故同样"无效=最大"）
    assign tdist[0][i] = covered[i] ? age : AGE_NIL;
    assign tdist[1][i] = overlap[i] ? age : AGE_NIL;
    assign tdist[2][i] = (overlap[i] && !covered[i]) ? ~age : AGE_NIL;
    assign tpref[0][i] = 1'b0;                 // 不用（t=0 只在覆盖集合里选）
    assign tpref[1][i] = ~covered[i];          // ④⑤ 合并：同龄时覆盖项优先
    assign tpref[2][i] = 1'b0;                 //   （t=2 的键不搬平局位）
  end

  // ---- 第 1 级：bank 内 6 选 1 的 one-hot 归约 --------------------------
  // 每个 bank 的 15 个两两比较**同层并行**（只依赖叶子键），每项得到一个
  // "我在本 bank 最小"的选中位，再用 one-hot 把胜者键或出来（部分优先级）。
  // 键互不相同（`idx` 唯一）⇒ 恰好一个选中位为 1。
  for (genvar t = 0; t < 3; t++) begin : g_t1
    for (genvar g = 0; g < NGRP; g++) begin : g_bank
      logic [GRP-1:0][AGE_W-1:0]  key;
      logic [GRP-1:0][GRP-1:0]    lt;
      logic [GRP-1:0]             win;
      logic [GRP-1:0][AGE_W-1:0]  mkey;
      logic [AGE_W-1:0]           acc;

      for (genvar i = 0; i < GRP; i++) begin : g_key
        assign key[i] = {tdist[t][g*GRP+i], tpref[t][g*GRP+i], SQ_W'(g*GRP+i)};
      end
      for (genvar i = 0; i < GRP; i++) begin : g_win
        for (genvar j = 0; j < GRP; j++) begin : g_cmp
          // 对角线恒 1（自己不比），避免生成无名 genblk
          assign lt[i][j] = (i == j) ? 1'b1 : (key[i] < key[j]);
        end
        assign win[i]  = &lt[i];
        assign mkey[i] = {AGE_W{win[i]}} & key[i];
      end
      always_comb begin
        acc = '0;
        for (int q = 0; q < GRP; q++) acc |= mkey[q];
      end
      assign gkey[t][g] = acc;
    end
  end

  // ---- 第 2 级：16 个 bank 胜者再做 16 选 1 的 one-hot 归约 -------------
  for (genvar t = 0; t < 3; t++) begin : g_t2
    logic [NGRP-1:0][NGRP-1:0]  lt;
    logic [NGRP-1:0]            win;
    logic [NGRP-1:0][AGE_W-1:0] mkey;
    logic [AGE_W-1:0]           acc;

    for (genvar g = 0; g < NGRP; g++) begin : g_win
      for (genvar m = 0; m < NGRP; m++) begin : g_cmp
        assign lt[g][m] = (g == m) ? 1'b1 : (gkey[t][g] < gkey[t][m]);
      end
      assign win[g]  = &lt[g];
      assign mkey[g] = {AGE_W{win[g]}} & gkey[t][g];
    end
    always_comb begin
      acc = '0;
      for (int q = 0; q < NGRP; q++) acc |= mkey[q];
    end
    assign root_key[t] = acc;
  end

  // ---- 树根：键拆回 {age, pref, idx}；`age == '1` = 该树无候选 -----------
  assign yo_d   = root_key[1][SQ_W + 1 +: SEQ_W];
  assign yo_idx = root_key[1][0 +: SQ_W];
  assign yo_cov = !root_key[1][SQ_W];
  assign yc_d   = root_key[0][SQ_W + 1 +: SEQ_W];
  assign yc_idx = root_key[0][0 +: SQ_W];
  assign ro_d   = root_key[2][SQ_W + 1 +: SEQ_W];
  assign ro_idx = root_key[2][0 +: SQ_W];

  // ---- ④+⑤ 合并成一次"胜者自带 covered"（见文件头"年龄键"段的证明）------
  // `hit` ⟺ 最年轻重叠项**完全覆盖** load（此时它就是最年轻覆盖项）。
  // `blk` ⟺ 存在覆盖项 **且** 最年轻重叠项不覆盖 ⇒ 它就是旧第二遍扫描要挑的
  // "最年轻的阻塞者"（没有覆盖项时 `blk` 必须为 0，replay 等最老重叠项）。
  assign hit_vld = (yo_d != AGE_NIL) && yo_cov;
  assign yc_vld  = (yc_d != AGE_NIL);
  assign blk_vld = yc_vld && !yo_cov;
  assign rpl_vld = (ro_d != AGE_NIL);
  assign hit_idx = yo_idx;
  assign blk_idx = yo_idx;
  assign rpl_idx = ro_idx;

  // ---- 转发数据：64 b 3 级字节桶移 + 线连掩码 ---------------------------
  assign hit_data = sq_data_i[hit_idx];
  assign fwd_sh_b = ld_pa_i[2:0] - sq_pa_i[hit_idx][2:0];
  assign fwd_sh   = hit_data >> {fwd_sh_b, 3'b000};
  assign fwd_ones = 8'((8'd1 << ld_nbytes_i) - 8'd1);
  assign fwd_mask = {{8{fwd_ones[7]}}, {8{fwd_ones[6]}}, {8{fwd_ones[5]}}, {8{fwd_ones[4]}},
                     {8{fwd_ones[3]}}, {8{fwd_ones[2]}}, {8{fwd_ones[1]}}, {8{fwd_ones[0]}}};

  assign fwd_hit_o  = hit_vld && !ld_no_fwd_i;
  assign fwd_idx_o  = hit_vld ? hit_idx : '0;
  assign fwd_data_o = hit_vld ? (fwd_sh & fwd_mask) : 64'd0;
  // FP load（`ld_no_fwd_i`）不做数据转发：只要存在更老的、覆盖或重叠的 store 就必须
  // replay，等它写回 L1D 后从阵列重读（否则会读到旧行数据）。完全覆盖时等"最年轻的
  // 覆盖项"，部分重叠时沿用最老重叠项，两者都随 wb_ack 从 SQ 中消失，逐次收敛。
  // 整数 load：命中即写回；否则 replay —— 覆盖项被更年轻重叠项压住（I-2a）时等该
  // 阻塞项，纯部分覆盖时沿用最老重叠项。两条路都随 wb_ack 逐次收敛到命中或直读 L1D。
  // **nc load（I-93）**：只可能等更老的、同址重叠的 nc store；不转发，等它的
  //   wb_ack（WN 已被 L2 接受）后重发读总线。
  assign replay_o   = ld_en &&
                      (ld_nc_i ? rpl_vld
                               : (ld_no_fwd_i ? (yc_vld || rpl_vld)
                                              : (!hit_vld && (blk_vld || rpl_vld))));
  assign replay_wait_idx_o = ld_no_fwd_i ? (yc_vld ? yc_idx : rpl_idx)
                                         : (blk_vld ? blk_idx
                                                    : (rpl_vld ? rpl_idx : '0));

endmodule
