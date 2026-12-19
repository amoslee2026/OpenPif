// openpif_dispatch.sv — 6-wide 分发：前缀仲裁、ROB/IQ/LSQ 分配、rob_tag 回填、stall 原因
//
// 位置
//   `openpif_rename` 产生已重命名的前缀组（含 src/dst preg 与 old_preg），本模块把它落到
//   三个队列：ROB 项（rob_word_t）、IQ 表项（uop_t，含 rob_tag）、LSU 请求。
//
// 前缀规则（rename_dispatch.md §4.1）
//   m = min(dec 前缀, rob_free, 各 IQ 分区余量, LQ/SQ 余量, 1 个分支/组, 非 RVV lane)；
//   `rob_tag = rob_tail + lane`，组内连续；lane 级原子由 rename 保证（3 个目的全拿或全不拿）。
//   分支组另受 checkpoint 约束（由 rename 整组 stall，S3）。
//
// IQ 分区映射（backend.md §3.1）
//   FU_ALU→ALU48、FU_MUL/FU_DIV→MULDIV16、FU_BR/FU_CSR/FU_SYS→BR64、
//   FU_FPU/FMA/FDIV→FP40、FU_LSU/AMO→MEM96；FU_VEC 在 RVV 门控下不发射（截断该 lane）。
//
// **单一快照（I-185）**：lane 分类、余量上限、前缀仲裁、LSQ 索引分配全部在**一个**
//   always_comb 里完成：这些量互相约束（可分配位图 → 条数上限 → 前缀 → 逐 lane 索引），
//   合块后"任一时刻看到的输入快照"与"由它算出的前缀/索引"必然同代，不会出现
//   "位图已变窄、`disp_valid` 还是旧前缀"这种块间混代。
//
//   但要强调：**混代本身不是功能缺陷**。本块的输入来自 4 个不同到达时间的组合源
//   （LSU 的自由位图、rename 的预留 flop、ibuf 的 dec_valid/dec_uop、rename 另一个
//   always_comb 的 ren_uop），事件驱动仿真器（VCS）在同一个时间步里分几个 delta
//   把它们更新到位，中间态会出现"dec 说 load、ren 说 store"这类组合 —— 那一刻什么
//   也没写进 ROB/IQ，采样点在时钟沿。所以在组合块里判"索引账目"只会误报
//   （VCS official coremark 实测 548 次，全部 `$isunknown(...)==0`、
//   `sq_free_i == |free_vec|`、时钟沿 0 违例）。判据因此放在
//   `openpif_rename_top` 的时钟沿断言里（采样点 = 真正被消费的那一刻）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §2/§4.1
// @spec-ref spec/design/microarch/backend.md §3.1/§10
// @spec-ref spec/design/microarch/memory.md §3（SQ/LQ 索引由 rename 分配、LSU 按号落位）

module openpif_dispatch
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
  import openpif_issue_pkg::*;
#(
    // R6 开关：1 = 信用类余量用**寄存的保守下界**（把 128/96 位饱和 popcount 整段
    // 移出色锥，见下方 `*_lim_q`）；0 = 直接用当拍真实余量（旧的纯组合口径，
    // 只给"纯组合"单测用 —— 那个 TB 没有时钟，也不测信用时序）。
    parameter bit R6_REG_CREDIT = 1'b1
) (

    // R6：本模块不再是纯组合 —— 只多两组**信用寄存器**（见下方 `*_lim_q`），
    // 判定/索引/输出仍与输入同拍（握手语义、逐 bit 等价性不变）。
    input  logic                                     clk_i,
    input  logic                                     rst_n_i,
    // ---- decode 侧（仅用于前缀仲裁：不依赖任何重命名结果）-----------------
    input  logic [CORE_WIDTH-1:0]                    dec_valid_i,
    input  openpif_types_pkg::uop_t [CORE_WIDTH-1:0] dec_uop_i,
    // ---- rename 输出（同拍组合，用于填表）---------------------------------
    input  openpif_types_pkg::uop_t [CORE_WIDTH-1:0] ren_uop_i,
    input  logic [CORE_WIDTH-1:0][2:0][8:0]          ren_old_preg_i,
    input  logic [CORE_WIDTH-1:0][2:0]               ren_dst_is_fp_i,
    input  logic [CORE_WIDTH-1:0][BR_ID_W-1:0]       ren_br_id_i,
    // ---- 队列余量 ----------------------------------------------------------
    input  logic [8:0]                    rob_free_i,
    // 每 lane 本拍分配的 ROB tag（= 当拍 `tail + lane`，由 ROB 的寄存器给出，
    //   见 `openpif_rob.rob_tail_plus_o`）。旧写法在这里做 `rob_tail_i + 8'(l)`，
    //   那条 8 位进位链压在 0.400 ns 的最差锥上（`u_rob/tail_q_reg → ren_uop_o`）。
    input  logic [CORE_WIDTH-1:0][7:0]    rob_tail_plus_i,
    // I-CMO-ORDER：ROB 里还有未退休的 CMO / FENCE.I / FENCE.TSO 时为 1，本组整组
    //   停发（更年轻 uop 不得在该指令退休前进入 IQ）。同组内的截断由本模块自算
    //   （见下方 `ser_lane`），不依赖这个门。
    input  logic                          ser_stall_i,
    // I-643：仍有在途完成的 tag 位图（rob_tag 索引）。命中即在该 lane 截断前缀：
    //   旧代完成排空前不复用该 tag（同 (tag,preg) 无法区分新旧代）。
    input  logic [255:0]                  tag_block_i,
    input  logic [3:0][6:0]               iq_free_i,     // {alu, muldiv, br, fp}
    // D-RVV-01（P2b 切片 2）：向量分区 IQ_P_VEC 是否已满（1 bit；RVV_VEC_PORT=0 时恒 0，
    //   整个判据在 elaboration 期消失）。用 1 bit 而不是第 5 个 7-bit 余量，避免加宽
    //   `iq_free_i` 的 fanout（rename 关键锥上的一项）。
    input  logic                          vec_iq_full_i,
    input  logic [6:0]                    iq_mem_free_i,
    input  logic [7:0]                    lq_free_i,
    input  logic [7:0]                    sq_free_i,
    // SQ 空闲位图（1 = 该 SQ 项空闲）：store 的 sq_idx 必须等于 SQ 的分配结果，
    // 即「最低空闲项」。SQ 由 LSU 在发射后按同一规则分配，用环尾猜测在出现
    // squash/异常空洞后会指向别的项，退休就会释放错的 store。
    input  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_free_vec_i,
    // LQ 空闲位图（1 = 该 LQ 项空闲）：load 的 lq_idx 必须等于 LQ 的分配结果，
    // 规则与 SQ 完全相同（最低空闲优先，组内依次取下一个空闲项）。
    input  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_free_vec_i,
    // 预留位图（1 = 该 LSQ 项已被 rename 预留、LSU 尚未接管）。
    // 空闲位图只反映**物理占用**：已派发但还压在 MEM IQ 里的 uop 尚未落进 LQ/SQ，
    // 它的索引在空闲位图里仍显示空闲。预留位图补上这段账目：索引只能从
    // `free_vec & ~rsv` 里分配，否则同一索引会被二次分配（见 openpif_rename_top）。
    input  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_rsv_vec_i,
    input  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_rsv_vec_i,
    // 本拍真正写进 ROB/IQ 的 lane（= rename_top 的 `disp_fire`，含 accept/ren_valid）。
    //   只喂"预留置位一口出"（见下方索引块）：逐 lane 门控必须有它，否则被接收失败的
    //   lane 也会占住索引。
    input  logic [CORE_WIDTH-1:0]                    disp_fire_i,
    // 预留置位 one-hot（1 = 该 LSQ 项本拍被派发的 load/store 占用）。
    //   与「idx → 128/96 位译码」逐 bit 等价，但省掉译码级与 idx 的大扇出；
    //   PERF 档由 `rank[b] == k` 直出，TIMING 档按 FIFO 队头索引译码。
    output logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_rsv_oh_o,
    output logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_rsv_oh_o,
    // ---- 输出 --------------------------------------------------------------
    output logic [CORE_WIDTH-1:0]                    disp_valid_o,
    // 前缀派发掩码：`plan_mask_o[l] ≡ (l < plan_num_o)`。给 rename 的 `fail`/`lanes_ok`
    //   与 stall 判定直接用位选；旧接口让它自己解 `l < plan_num_i` 的 3 位比较，
    //   那级比较落在同一条关键锥上（见文件头「前缀掩码」注）。
    output logic [CORE_WIDTH-1:0]                    plan_mask_o,
    output openpif_rename_pkg::rob_word_t [CORE_WIDTH-1:0] rob_entry_o,
    output openpif_types_pkg::uop_t [CORE_WIDTH-1:0] iq_uop_o,
    output logic [CORE_WIDTH-1:0]                    iq_valid_o,
    output logic [CORE_WIDTH-1:0]                    lsu_load_o,
    output logic [CORE_WIDTH-1:0]                    lsu_store_o,
    output logic [CORE_WIDTH-1:0][6:0]               sq_idx_o,
`ifdef OPENPIF_CFG_TIMING
    // I-631（F1）：SQ 空闲索引 FIFO 的队头 6 项（程序序）；TIMING 档用它替代位图选索引。
    //   PERF 档不声明（保持位置图仲裁，逐位不变）。
    input  logic [5:0][6:0]                          sq_fifo_head_i,
    // I-640：FIFO 当前项数（队头槽 `[0,cnt)` 才是真项；其余是移位残值）。
    input  logic [7:0]                               sq_fifo_cnt_i,
    // I-640b：队头可用性只用于"索引选择 + 派发上限"（不再输出给 pop）。
`endif
`ifdef OPENPIF_CFG_TIMING
    // I-LQ-RSV-400：LQ 空闲索引 FIFO（与 SQ 侧 F1 同构）。队头窗口 + 可用性过滤
    //   取代「128 位 avail → 饱和前缀秩 → 第 k 个置位」。
    input  logic [5:0][6:0]                          lq_fifo_head_i,
    input  logic [7:0]                               lq_fifo_cnt_i,
    output logic [2:0]                               lq_head_drop_o,
`endif
    output logic [CORE_WIDTH-1:0][6:0]               lq_idx_o,
    output logic [NUM_W-1:0]              plan_num_o
`ifdef QY_LQBIND
    , output logic [2:0]                 lq_lost_o   // R3-A 代价探针（SIM-only）
`endif
);


  // ---- 可分配位图（空闲 ∧ 未预留）------------------------------------------
  // `avail = free_vec & ~rsv`：既物理空闲、又没被 rename 预留下来。
  // 前缀仲裁的 load/store 条数上限取 min(credit, |avail|)：credit 只反映 LSU 侧
  // 物理余量，若不按 avail 再收一道，就会出现"位图里挑不到索引却仍然派发"的
  // lane（索引被强制成 0 → 与别人撞号）。
  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_avail_vec;
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_avail_vec;

  assign sq_avail_vec = sq_free_vec_i & ~sq_rsv_vec_i;
  assign lq_avail_vec = lq_free_vec_i & ~lq_rsv_vec_i;

  // =====================================================================
  // LSQ 索引：**与旧实现逐 bit 等价**的"第 k 个置位"
  // =====================================================================
  // 旧规则 = 从可分配位图里取"最低空闲项、组内依次取下一个空闲项"，它等价于
  // "位图里第 k 个置位"（k = 本组第 k 条 load/store，1-based）。旧代码用 6 × 128
  // 的**串行扫洞**实现它（每位一条 `!found && avail[b]` 的 AND + 清零链），展平后
  // ~120 级，是 rename 块 150/162 levels 的主锥。
  //
  // 这里换成"前缀秩 + 逐 lane 比较"：
  //   rank[b]      = |avail[0..b]|（**饱和到 7**：k ≤ CORE_WIDTH = 6，更大不需要精确）
  //   onehot_l[b]  = (rank[b] == k_l) ⇒ 该位就是第 k 个置位；编码成索引
  //   |onehot_l    = 第 k 个置位存在（= 旧实现"扫得到"）
  // 与旧实现**同一张位图、同一规则 ⇒ 索引逐 bit 相同**（不是近似等价），
  // 所以分配顺序、预留账目、退休释放、LSU 落位全部不变（i10 必须逐拍相同）。
  // 秩用 Hillis-Steele 前缀（log2(128) = 7 级、3 bit 饱和加），深度与位宽无关。
  localparam int LQ_NB = openpif_params_pkg::LQ_ENTRIES;          // 128
  localparam int SQ_NB = openpif_params_pkg::SQ_ENTRIES;          // 96

  // ---------------------------------------------------------------------
  // 2026-12-12 LsqIndexCut：索引改成 **radix-8 分段**（组号 + 组内序号）
  // ---------------------------------------------------------------------
  // 上一版把 96/128 位整张位图展平成前缀秩：7 级 3 bit 饱和加 + 逐位 `rank==k`
  // 比较 + 7 个 96/128:1 的位平面 OR 编码。400 ps 块级实测的最差锥就是它：
  //   `sq_rsv_q[73] → u_rob/pw_q[4][sq_idx][6]`，dispatch 内 30 级、合计 37 级 /
  //   −55.8 ps（DC 2026-12-11 `rnlv` 块级）。位宽越大越慢，且每一次比较都是全宽。
  //
  // 分段后索引天然是 `{组号, 组内序号}`，两级各算各的：
  //   ① `gc[g]` = 组内 8 位的饱和计数（钳 7；k ≤ 6 ⇒ 3 bit 足够）—— 3 级加法树；
  //   ② `gp[g]` = 组前缀 `clamp7(Σ_{h<g} gc[h])` —— log2(12/16) = 4 级饱和加；
  //   ③ `wr[b]` = 组内 1-based 秩（钳 7）—— 8 位前缀 3 级，**与 k 无关、与 ① 并行**；
  //   ④ 逐 lane：`r = k − gp[g]`，命中组唯一（`1 ≤ r ≤ gc[g]`），组内 `wr[b]==r`
  //      的位唯一 ⇒ 组号与序号各自只是 12/16:1 的常量 OR（AOI 两级），
  //      不再有 96/128 宽的位平面。深度 ≈ 1 + 3 + 4 + 2 + 2 + 2 ≈ 14 级。
  // **等价性**：「第 k 个置位」在原位图上是唯一解，分段只是换一种算法把它算出来
  //   ⇒ 索引逐 bit 相同（与旧式 `oh_*` 不是近似等价）。`k = 0`（本 lane 不是
  //   load/store）与 `k > |avail|`（挑不到索引）都输出 0，与旧式一位不差。
  //   计数只要钳到 7 就够：k ≤ CORE_WIDTH = 6，饱和不影响"第 k 个"的判定。
  localparam int LSQ_SEG  = 8;                                          // 段宽
  localparam int LQ_SEG_N = (LQ_NB + LSQ_SEG - 1) / LSQ_SEG;            // 16
  localparam int SQ_SEG_N = (SQ_NB + LSQ_SEG - 1) / LSQ_SEG;            // 12

`ifdef OPENPIF_CFG_TIMING
  // =====================================================================
  // I-640：F1 队头槽的**可用性**（空闲 ∧ 未预留），与位图仲裁同一判据
  // =====================================================================
  // F1 把 SQ 索引来源换成"程序序 FIFO 的队头"，但 FUNC 上的安全判据仍是
  // `sq_avail_vec = free_vec & ~rsv`：
  //   · `[0, cnt)` 之外的槽是移位残值（尾部占位 = 槽号本身），不能当索引；
  //   · 槽内索引可能"此刻不可用"：LSU 已被**陈旧 store**占着（flush 窗口里被打死
  //     的 store 仍会落位一次，见 rename_top 的 I-563 取证），或已被预留（在飞）。
  //   I-640b（t/sqpop）：队头按**连续前缀（barrier）**语义使用 —— 第 k 条 store 取
  //   槽 k-1，且只允许 `k <= barrier`。`barrier` = 队头起连续可用槽数。这样：
  //     · 索引 = `head[cum_st-1]`（不再走 96:1 可用性 mux 的 rank 选择）；
  //     · pop 只等于 store 条数（不再依赖队头可用性）⇒ 从 FIFO 移位锥上摘掉；
  //     · 失效槽由 rename_top 的"空闲拍丢 1 项"路径清理（见那里的 sq_bad_q）。
  logic [CORE_WIDTH-1:0]      sq_head_ok;
  logic [2:0]                 sq_head_barrier; // 队头起连续可用槽数（0..6）

  always_comb begin
    automatic logic [2:0] c   = 3'd0;
    automatic logic       run = 1'b1;
    for (int b = 0; b < CORE_WIDTH; b++) begin
      // 注意：cnt 到 96（不是 3 bit！）——用 `[2:0]` 会把 96 截成 0 ⇒ 队头全不可用
      sq_head_ok[b] = (int'(b) < int'(sq_fifo_cnt_i)) &&
                      (sq_fifo_head_i[b] < SQ_W'(SQ_NB)) &&
                      sq_avail_vec[sq_fifo_head_i[b]];
      if (run && sq_head_ok[b]) c = 3'(b) + 3'd1;   // 前缀在第一个不可用槽结束
      else                      run = 1'b0;
    end
    sq_head_barrier = c;
  end
`endif

`ifdef OPENPIF_CFG_TIMING
  // =====================================================================
  // I-LQ-RSV-400：LQ 队头窗口的可用性（与 SQ 侧同一判据）
  //   `lq_avail_vec = free_vec & ~rsv` 仍是唯一安全判据；FIFO 只是把"第 k 个
  //   可用索引"变成"第 k 个可用**队头槽**"，于是关键路径上只剩 6 次 128:1 位选，
  //   不再有 128 位饱和前缀树。
  logic [CORE_WIDTH-1:0]      lq_head_ok;
  logic [2:0]                 lq_head_barrier; // 队头起连续可用槽数（0..6）
  logic [2:0]                 lq_head_drop;    // 队首不可用 ⇒ 挤 1 项（0/1）

  always_comb begin
    automatic logic [2:0] c   = 3'd0;
    automatic logic       run = 1'b1;
    for (int b = 0; b < CORE_WIDTH; b++) begin
      lq_head_ok[b] = (int'(b) < int'(lq_fifo_cnt_i)) &&
                      (int'(lq_fifo_head_i[b]) < LQ_NB) &&
                      lq_avail_vec[lq_fifo_head_i[b]];
      if (run && lq_head_ok[b]) c = 3'(b) + 3'd1;
      else                      run = 1'b0;
    end
    lq_head_barrier = c;
    lq_head_drop    = ((int'(lq_fifo_cnt_i) != 0) && !lq_head_ok[0]) ? 3'd1 : 3'd0;
  end
  assign lq_head_drop_o = lq_head_drop;
`endif

  // ---- 分段索引的三个原语（都是**树形**，绝不写串行累加链）-------------------
  // 3 bit 饱和加（钳 7）：`t ≥ 7` 的判据是 `t[3] | (&t[2:0])`（两级），钳位结果
  //   **恒为 7**，所以三个结果位同时只是 `t[j] | sat`（一级 OR）——
  //   比旧式「5 bit 比较 + 4:1 mux」少一级比较器和一级 mux，且数据通路窄 1 bit。
  function automatic logic [2:0] sat_add7(input logic [2:0] a, input logic [2:0] b);
    automatic logic [3:0] t   = {1'b0, a} + {1'b0, b};
    automatic logic       sat = t[3] | (&t[2:0]);
    return t[2:0] | {3{sat}};
  endfunction

  // 8 位饱和计数（钳 7）：4×(1+1) → 2×(2+2) → 1×(3+3) = 3 级加法。
  function automatic logic [2:0] cnt8_sat7(input logic [7:0] v);
    automatic logic [1:0] p0 = {1'b0, v[0]} + {1'b0, v[1]};
    automatic logic [1:0] p1 = {1'b0, v[2]} + {1'b0, v[3]};
    automatic logic [1:0] p2 = {1'b0, v[4]} + {1'b0, v[5]};
    automatic logic [1:0] p3 = {1'b0, v[6]} + {1'b0, v[7]};
    automatic logic [2:0] q0 = {1'b0, p0} + {1'b0, p1};
    automatic logic [2:0] q1 = {1'b0, p2} + {1'b0, p3};
    return sat_add7(q0, q1);
  endfunction

  // 8 位组内 1-based 秩（**精确，不钳**，0..8 装 4 bit），打包 8×4 bit（位 b 在 [4b +: 4]）。
  //   Hillis-Steele：1 → 2 → 4 位移位前缀，3 级加法，深 3。
  //   为什么不再钳 7：钳位是两级门（`t[3]`、`&t[2:0]` + 3 个 OR），而它只防"值 > 7"；
  //   下游的比较现在是 `cum[g] == k − wr[b]`（4 bit 有符号），`wr = 8` 自然落到
  //   `d = k − 8 < 0`（回绕到 12..15 ⇒ 永不等 cum ≤ 7）—— 语义与钳 7 完全相同，
  //   白省两级门。同理 `cum` 仍钳 7（跨带端点要它单调封顶）。
  function automatic logic [31:0] rank8_sat7(input logic [7:0] v);
    automatic logic [1:0] s1 [8];
    automatic logic [2:0] s2 [8];
    automatic logic [3:0] s4;
    automatic logic [31:0] o = '0;
    for (int b = 0; b < 8; b++)
      s1[b] = {1'b0, v[b]} + {1'b0, (b > 0) ? v[b-1] : 1'b0};
    for (int b = 0; b < 8; b++)
      s2[b] = {1'b0, s1[b]} + ((b >= 2) ? {1'b0, s1[b-2]} : 3'd0);
    for (int b = 0; b < 8; b++) begin
      s4 = {1'b0, s2[b]} + ((b >= 4) ? {1'b0, s2[b-4]} : 4'd0);
      o[4*b +: 4] = s4;
    end
    return o;
  endfunction

`ifndef VERILATOR
  // R2：上限判定的饱和 popcount（`|avail|` 饱和到 7）。与秩树**同深**（log2(N) 级
  // 3 bit 饱和加），但独立成形：limit 锥只依赖这棵窄树，不再从 128 宽的 Hillis-Steele
  // 中间量里取末位 —— 秩树留给索引路径（`oh_*`），两条锥可由 DC 独立优化/共享叶子。
  // R6 起上限计数饱和到 **15**（不是 7）：寄存的下界要减掉"上一拍已分配"，
  // 若饱和在 7，则满宽（6 条）组之后界被压到 1 ⇒ 连续满宽组被无故降速
  // （单测 R3 实测直接红）。只要真实余量 ≥ 15 就永不生效，只有真接近满时才收紧。
  function automatic logic [3:0] add15(input logic [3:0] a, input logic [3:0] b);
    automatic logic [4:0] t = {1'b0, a} + {1'b0, b};
    return (t > 5'd15) ? 4'd15 : t[3:0];
  endfunction
  function automatic logic [3:0] cnt_sat128(input logic [127:0] v);
    automatic logic [1:0] s1 [64];
    automatic logic [2:0] s2 [32];
    automatic logic [3:0] s3 [16];
    automatic logic [3:0] s4 [8];
    automatic logic [3:0] s5 [4];
    automatic logic [3:0] s6 [2];
    for (int i = 0; i < 64; i++) s1[i] = v[2*i] + v[2*i+1];              // 0..2
    for (int i = 0; i < 32; i++) s2[i] = {1'b0, s1[2*i]} + {1'b0, s1[2*i+1]}; // 0..4
    for (int i = 0; i < 16; i++) s3[i] = add15(4'(s2[2*i]),    4'(s2[2*i+1]));
    for (int i = 0; i <  8; i++) s4[i] = add15(s3[2*i],     s3[2*i+1]);
    for (int i = 0; i <  4; i++) s5[i] = add15(s4[2*i],     s4[2*i+1]);
    for (int i = 0; i <  2; i++) s6[i] = add15(s5[2*i],     s5[2*i+1]);
    return add15(s6[0], s6[1]);
  endfunction
`endif
  logic [3:0] lq_cnt_sat, sq_cnt_sat;

  // 分段表（SQ/LQ 各一份；与 k 无关 ⇒ 6 条 lane 共享，DC 只综合一份）
  // **3 bit（钳 7）而不是 4 bit**：判定只与 `k ≤ CORE_WIDTH = 6` 比较，任何 ≥ 7 的值
  //   行为完全相同（`cum < k` 恒假、`cum ≥ k` 恒真、`k − cum` 的负差永不被消费），
  //   所以第 4 位与"钳位比较 + 4:1 mux"整段都是白给的延时。改成
  //   `t[3] | &t[2:0] → 结果恒 7`（3 个 OR 门并行）后，每一级饱和加只剩
  //   3 bit 进位链 + 1 级钳位掩码。
  // `*_cum[g]`：**排他**累积（前 g 组的可用数，钳 7），g = 0..SEG_N（末项 = 总数）。
  //   它同时供三处使用（同一份逻辑）：`rank[b] = cum[g] + wr[b]`、跨带判定的区间端点、
  //   `cum[g+1] ≥ k > cum[g]` 的命中组判据。
  logic [SQ_SEG_N-1:0][2:0]  sq_gcnt;
  logic [SQ_SEG_N:0][2:0]    sq_cum;
  logic [SQ_SEG_N-1:0][31:0] sq_gwr;
  logic [LQ_SEG_N-1:0][2:0]  lq_gcnt;
  logic [LQ_SEG_N:0][2:0]    lq_cum;
  logic [LQ_SEG_N-1:0][31:0] lq_gwr;
  // **不再有全局秩表 `rank[b]`**（2026-12-12 Rename30b）：它把「组累积 + 组内秩」
  //   放在比较**之前**（`cum → 4 bit 加 → 4 bit 相等`，两级算术串在组前缀锥上）。
  //   现在每条 lane 直接算 `d[b] = k − wr[b]`（只依赖 k 与组内秩，**不在**组前缀锥上），
  //   位选择变成 `cum[g] == d[b]` —— 比较跟着 `cum` 走，只多一级相等，
  //   少一级 4 bit 加（实测那一级是 31.6 ps 的 XOR3D4 + 17.4 ps 的 AN2D16）。
  logic [2:0] cum_ld_v [CORE_WIDTH];
  logic [2:0] cum_st_v [CORE_WIDTH];
  // 前缀上限 = min(本拍 lane 数, 后端可接收的槽数)。CORE_WIDTH=6 时恒等；
  // CORE_WIDTH=8 且 DISP_W=6 时把 plan 收口到 6，rename 的接收集合随之收窄，
  // ibuf 只弹出被接收的条数 ⇒ 第 7/8 条留在 ibuf，不会被"改名了却没派发"地丢掉。
  // 声明前置：`ifdef QY_LQBIND`（下方）用它做数组维度（VCS Error-IND / DC VER-956）。
  localparam int PLAN_MAX = (CORE_WIDTH < DISP_W) ? CORE_WIDTH : DISP_W;


`ifdef QY_LQBIND
  // ---- [lqbind] R3-A 代价探针（SIM-only）--------------------------------
  // 本模块无时钟：只算"本拍因 LSQ/SQ 信用而少派的 lane 数"，计数在 rename_top。
  logic        lane_viol_nolsq [PLAN_MAX];
  logic [2:0]  lq_lost;
`endif

  always_comb begin
`ifdef VERILATOR
    // 仿真专用等价模型（Verilator 前端）：串行饱和计数，输出与原 6 级归约树逐 bit 相同。
    begin
      automatic logic [3:0] c;
      c = 4'd0;
      for (int b = 0; b < LQ_NB; b++) c = (c == 4'd15) ? c : 4'(c + 4'(lq_avail_vec[b]));
      lq_cnt_sat = c;
      c = 4'd0;
      for (int b = 0; b < SQ_NB; b++) c = (c == 4'd15) ? c : 4'(c + 4'(sq_avail_vec[b]));
      sq_cnt_sat = c;
    end
`else
    lq_cnt_sat = cnt_sat128(lq_avail_vec);
    sq_cnt_sat = cnt_sat128({{(128-SQ_NB){1'b0}}, sq_avail_vec});
`endif
  end

  // ---- 分段表的构建（与 lane 无关，6 条 lane 共用）--------------------------
  always_comb begin
    for (int g = 0; g < SQ_SEG_N; g++) begin
      automatic logic [7:0] v;
      for (int b = 0; b < 8; b++) begin
        automatic int ii = LSQ_SEG*g + b;
        v[b] = (ii < SQ_NB) ? sq_avail_vec[ii] : 1'b0;
      end
      sq_gcnt[g] = cnt8_sat7(v);
      sq_gwr[g]  = rank8_sat7(v);
    end
    for (int g = 0; g < LQ_SEG_N; g++) begin
      automatic logic [7:0] v;
      for (int b = 0; b < 8; b++) begin
        automatic int ii = LSQ_SEG*g + b;
        v[b] = (ii < LQ_NB) ? lq_avail_vec[ii] : 1'b0;
      end
      lq_gcnt[g] = cnt8_sat7(v);
      lq_gwr[g]  = rank8_sat7(v);
    end
  end

  // 组累积（**排他**，钳 7）：Hillis-Steele 4 级饱和加（组数 12/16 ⇒ 4 级），
  //   末项 `cum[SEG_N]` = 全段可用总数（同样钳 7）。组数与位宽无关，只与段数有关，
  //   这正是把"全宽展平"换成"分段"的收益来源。
  always_comb begin
    automatic logic [SQ_SEG_N-1:0][2:0] sp;
    automatic logic [LQ_SEG_N-1:0][2:0] lp;
    for (int g = 0; g < SQ_SEG_N; g++) sp[g] = sq_gcnt[g];
    for (int g = 0; g < LQ_SEG_N; g++) lp[g] = lq_gcnt[g];
    for (int st = 1; st < SQ_SEG_N; st <<= 1) begin
      automatic logic [SQ_SEG_N-1:0][2:0] pv;
      pv = sp;
      for (int g = 0; g < SQ_SEG_N; g++)
        if (g >= st) sp[g] = sat_add7(pv[g], pv[g-st]);
    end
    for (int st = 1; st < LQ_SEG_N; st <<= 1) begin
      automatic logic [LQ_SEG_N-1:0][2:0] pv;
      pv = lp;
      for (int g = 0; g < LQ_SEG_N; g++)
        if (g >= st) lp[g] = sat_add7(pv[g], pv[g-st]);
    end
    // 排他累积：`cum[0] = 0`、`cum[g] = sp[g-1]`（g = 1..SEG_N，末项即总数）。
    sq_cum[0] = 3'd0;
    lq_cum[0] = 3'd0;
    for (int g = 0; g < SQ_SEG_N; g++) sq_cum[g+1] = sp[g];
    for (int g = 0; g < LQ_SEG_N; g++) lq_cum[g+1] = lp[g];
  end

  // 逐 lane 的 load/store 累计条数（1-based 的 k）：**树形前缀**，不再是 6 级串行加。
  //   旧写法 `cl = cl + is_load[l]` 是一条 6 深的进位链，它恰好在索引锥的下游
  //   （`cum_st_v[l]` = "本 lane 是第几条 store"），串行链与秩树深度叠加。
  //   这里改成 Hillis-Steele（3 级 2 bit 加）：值域 ≤ 6 < 8 ⇒ 3 bit 无回绕，逐值不变。
  always_comb begin
    automatic logic [CORE_WIDTH-1:0][2:0] cl, cs;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      cl[l] = 3'(ren_uop_i[l].is_load);
      cs[l] = 3'(ren_uop_i[l].is_store);
    end
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0][2:0] pl, ps;
      pl = cl;
      ps = cs;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (l >= st) begin
          cl[l] = pl[l] + pl[l-st];
          cs[l] = ps[l] + ps[l-st];
        end
    end
    for (int l = 0; l < CORE_WIDTH; l++) begin
      cum_ld_v[l] = cl[l];
      cum_st_v[l] = cs[l];
    end
  end

  // 本拍真实可用数（饱和到 15）—— 只喂寄存器，不参与本拍判定；
  // 本拍**实际分配**出去的 load/store 条数（只用于把下界扣到"当前拍"口径）。
  // 声明必须在使用之前（VCS：Identifier ... has not been declared yet）。
  logic [3:0] lq_cap, sq_cap;
  logic [2:0] alloc_ld, alloc_st;

  // ---- R6：当拍真实余量（饱和到 7/15）。**独立 always_comb**：判定块里只读它们，
  // 避免"判定块 → 界 → 判定块"的组合环（Verilator 会把环按任意顺序求解 ⇒ 功能错）。
  always_comb begin
    lq_cap = lq_cnt_sat;
    sq_cap = sq_cnt_sat;
  end

  // =====================================================================
  // 前缀仲裁 + LSQ 索引分配（**同一个 always_comb = 同一份输入快照**，见文件头）
  // =====================================================================
  // 逐 lane 的违例位（并行仲裁用；累计条数是块内局部量，不外露）
  logic [CORE_WIDTH-1:0] lane_viol;

  // =====================================================================
  // R6：把「信用余量」整段移出色锥（寄存的**保守下界**）
  // =====================================================================
  // 旧式在色锥里做：`128/96 位空闲位图 → 饱和 popcount(7 级) → 与逐 lane 累计
  // 条数比较`。位图前的 `*_rsv_q`/free 向量 → popcount → 比较 → `m` → `disp_fire`
  // →（rename 侧）`dm` → 前缀和 → min 树 → `ftq_cnt_q`，正是 0.4 ns 下 3.1× 超
  // 预算的那条锥（实测起点 `sq_rsv_q_reg[41]` / `lq_rsv_q_reg[66]`，终点
  // `ftq_cnt_q_reg[7][5]`）。
  //
  // 保守性（不低估 ⇒ 只会少派，不会超发）：
  //   记 C(T) = 资源在 T 拍的可用数（`|avail|`，或 IQ/ROB 的空槽数）。
  //   一拍的资源变化只有两种：① 本模块在 T−1 拍分配出去的 A(T−1) 条（持仓）；
  //   ② LSU/ROB 的释放（持仓只增不减）。故恒有
  //        C(T) >= C(T−1) − A(T−1)
  //   寄存器取 `lim(T) = sat(C(T−1) − A(T−1))`，即 **lim(T) <= C(T)** 逐拍成立。
  //   逐项比较 `累加条数 > lim` ⇒ 只要真实可用数够就一定放行（不会误挡），
  //   不够时也绝不超发（lim 不可能比真实余量更大）。⇒ 功能安全，代价只是
  //   「余量在上一拍刚好用掉」时多挡一拍/一条（性能损失，见 `[lqbind]` 上界）。
  // 饱和到 7（= CORE_WIDTH+1）就够：判定只比较 ≤ CORE_WIDTH 的累加条数。
  // 饱和相减（a−b，负则 0，上限 15）—— 必须用宽中间量：窄位相减会在负数处回绕
  function automatic logic [3:0] sub_sat3(input logic [8:0] a, input logic [8:0] b);
    automatic logic [9:0] d = {1'b0, a} - {1'b0, b};
    return d[9] ? 4'd0 : ((d > 10'd15) ? 4'd15 : d[3:0]);
  endfunction

  // 宽度说明：判定只比较 ≤ CORE_WIDTH 的累加条数，所以「饱和到 15」足够，而且
  // **必须比 CORE_WIDTH 宽**：若饱和到 7，则"上一拍派了 6 条"会把界压成 1 ⇒
  // 连续满宽组被无故降速（实测单测 R3 直接红，吞吐损失可达 40%）。饱和到 15 时，
  // 只要真实余量 ≥ 15 就永远不挡（真实余量不足时才会逐步收紧，那是正确行为）。
  logic [3:0] lq_lim_q, sq_lim_q;      // 位图下界（|avail| 的口径）

  // 判定用界：R6 = 寄存下界；否则 = 当拍真实余量（旧口径，供纯组合单测）
  logic [3:0] lq_lim, sq_lim;
  always_comb begin
    if (R6_REG_CREDIT) begin
      lq_lim = lq_lim_q;
      sq_lim = sq_lim_q;
    end else begin
      lq_lim = lq_cap;
      sq_lim = sq_cap;
    end
  end



  always_comb begin
    automatic int m = PLAN_MAX;

    // ---- 每条 lane 的分区与目的域 --------------------------------------
    // 分区归属**必须与 IQ 同源**：这里原是一份本地拷贝，缺 `FU_NOP`（非法指令 /
    // 取指异常 uop）⇒ dispatch 按 MEM 记账、IQ 的 `fu_to_part` 把它落进 ALU 分区
    // ⇒ ALU 侧超发，空槽不足时把最老项（常是 ROB head）的槽覆盖掉 ⇒ 该项永久没有
    // IQ 项 ⇒ 死锁（perf/issueperf 在 CoreMark i10 实测）。直接用 IQ 的
    // `fu_to_part`，杜绝两张表再次漂移。
    // 三条判断都读 dec_uop_i，故与下面的仲裁同拍同源（这就是合块的目的）。

    // ---- 条数上限（R2：把 8 bit min/mux 从色锥上摘掉）-------------------
    // 旧写法先把上限收成 `*_lim = min(credit, |avail|)`（一个 8 bit 比较 + mux，
    // 位于 128/96 位秩树与逐 lane 判定之间），再和逐 lane 累计条数比较。判定等价
    // 改写成逐 lane 的析取，弧上没有那个 mux：
    //   `cld > min(a,b)  <=>  (cld > a) || (cld > b)`   （整数比较，逐值相同）
    // `|avail|` 仍取饱和到 7 的计数；`t_* <= CORE_WIDTH = 6 < 7` ⇒ 饱和无损判定
    // （与旧实现逐值一致，见文件头等价性证明）。

    // ---- 前缀仲裁（并行求值，判定与旧"串行 stop 链"逐 lane 相同）--------
    // 旧实现让 `stop` 串过 6 个 lane，每 lane 一次 3-bit 加 + 多路比较（~6 级依赖）；
    // 这里改成：① 每 lane 的资源归属/计数先各自算完；② 累计条数用**前缀和**；
    // ③ 逐 lane 判违例；④ 取"最小的违例 lane 号"= 优先编码。
    // 等价性：旧循环在第一个违例处停止累加，因此对 `l ≤ 首个违例` 的 lane，
    // 无条件前缀和与旧 `n_*` 逐值相同；而 `m` 在两者里都等于"第一个违例的 lane"
    // （没有违例则 PLAN_MAX）。⇒ 派发条数、m、索引全部逐 bit 不变。
    for (int l = 0; l < PLAN_MAX; l++) begin
      automatic int cl = 0, cm = 0, cb = 0, cf = 0, cme = 0, cv = 0;
      automatic int cld = 0, cst = 0, cbr = 0;
      for (int j = 0; j <= l; j++) begin
        automatic logic [2:0] pj = openpif_issue_pkg::fu_to_part(dec_uop_i[j].fu, dec_uop_i[j].is_vset);
        cl  = cl  + ((pj == 3'd0) ? 1 : 0);
        cm  = cm  + ((pj == 3'd1) ? 1 : 0);
        cb  = cb  + ((pj == 3'd2) ? 1 : 0);
        cf  = cf  + ((pj == 3'd3) ? 1 : 0);
        cme = cme + ((pj == 3'd4) ? 1 : 0);
        cv  = cv  + ((pj == 3'd5) ? 1 : 0);   // IQ_P_VEC（仅 RVV_VEC_PORT=1 时非 0）
        cld = cld + (dec_uop_i[j].is_load   ? 1 : 0);
        cst = cst + (dec_uop_i[j].is_store  ? 1 : 0);
        cbr = cbr + (dec_uop_i[j].is_branch ? 1 : 0);
      end
      // R6：只有「128/96 位位图 → 饱和 popcount」这一支换成寄存的保守下界
      // （它是色锥的起点：`lq_rsv_q/lq_free_vec_i → |avail|`）。其余余量都是
      // 窄计数（8 bit 以内的 level 值），比较便宜且**不经过宽位图**，保持当拍口径，
      // 语义与旧实现逐 bit 相同（不改握手、不改边界行为）。
      lane_viol[l] = !dec_valid_i[l] ||
                     // D-RVV-01：vset 族（FU_VEC + is_vset）放行；S2 起数据类向量
                     // 亦放行（RVV_VEC_PORT=1 时第 9 口/IQ_P_VEC 已落地）；端口未
                     // 落地的构建仍在此停发（合法性与 decode 门控双保险）。
                     (!openpif_params_pkg::RVV_VEC_PORT &&
                      dec_uop_i[l].is_vec && !dec_uop_i[l].is_vset) ||
                     (l >= int'(rob_free_i)) ||
                     tag_block_i[rob_tail_plus_i[l]] ||
                     (cl  > int'(iq_free_i[0])) || (cm > int'(iq_free_i[1])) ||
                     (cb  > int'(iq_free_i[2])) || (cf > int'(iq_free_i[3])) ||
                     (cme > int'(iq_mem_free_i)) ||
                     // 向量：每组至多 1 条，且分区未满（常量门控，默认档整项消失）
                     (openpif_params_pkg::RVV_VEC_PORT &&
                      ((cv > 1) || ((cv != 0) && vec_iq_full_i))) ||
                     (cld > int'(lq_free_i)) || (cld > int'(lq_lim)) ||
`ifdef OPENPIF_CFG_TIMING
                     // I-LQ-RSV-400：只收口到"队头连续可用前缀"（与 SQ 的 I-640b
                     //   对称）；索引直接取 `head[cld-1]`，故 `cld > barrier`
                     //   恰表示第 cld 条 load 没有连续可用队头槽。
                     (cld > int'(lq_head_barrier)) ||
`endif
                     (cst > int'(sq_free_i)) || (cst > int'(sq_lim)) ||
`ifdef OPENPIF_CFG_TIMING
                     // I-640b：只收口到"队头连续可用前缀"（索引的唯一来源）
                     (cst > int'(sq_head_barrier)) ||
`endif
                     (cbr > 1);
    end
    // ---- 前缀派发掩码（取代「最小违例 lane 号 m」的优先编码 + 消费端解码）----
    //   `plan_mask_o[l] ≡ (l < m)`：lane l 可派发 ⇔ 0..l 全无违例。旧写法先编码出
    //   3 位 m（5 级优先 mux），再由每个消费者做 `l < m` 的 3 位比较 —— 编码与解码
    //   两端都落在 `u_rob/tail_q_reg → … → ren_uop_o` 这条 0.400 ns 最差锥上。
    //   前缀式直接产出一份掩码：`lane_viol` 之后只剩一级前缀 AND，下游（本模块的
    //   `l < m` 索引门、rename 的 `fail`/`lanes_ok`）全部退化成位选。
    //   等价性：同一个 `lane_viol`，`l < min{viol}` 与「0..l 无违例」逐 lane 等价；
    //   m = |mask|（前缀长度），故 plan_num_o 逐值不变。
    for (int l = 0; l < PLAN_MAX; l++) plan_mask_o[l] = !lane_viol[l];
    for (int l = PLAN_MAX; l < CORE_WIDTH; l++) plan_mask_o[l] = 1'b0;
    for (int st = 1; st < PLAN_MAX; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0] pv;
      pv = plan_mask_o;
      for (int l = 0; l < CORE_WIDTH; l++) if (l >= st) plan_mask_o[l] = pv[l] & pv[l-st];
    end

    // ---- I-CMO-ORDER：serializing 指令的全串行化边界 ------------------------
    //   `ser_stall_i`：ROB 中还有未退休的同类指令 ⇒ 整组停发（m = 0）。
    //   同组内：找到最老的同类 lane（CMO / fence.i / fence.tso），在它**之后**截断
    //   （m = min(m, s+1)）—— 该 lane 本身照常派发，更年轻的 lane 留在 ibuf，下一拍
    //   起由 `ser_stall_i` 挡住，直到该指令退休。这样更年轻 uop 既不会与它同拍进
    //   IQ，也不会在它退休前被派发/读到旧数据。
    //   只跟踪这一族（不是所有 `serializing`）：CSR/xret 等没有 cache/取指可见性
    //   效果，全串行化它们只会白丢吞吐。
    begin
      automatic int s = PLAN_MAX;
      for (int l = PLAN_MAX - 1; l >= 0; l--)
        if (dec_valid_i[l] &&
            (ren_uop_i[l].is_cmo || ren_uop_i[l].fence_i || ren_uop_i[l].fence_tso))
          s = l;
      if (ser_stall_i && rst_n_i) begin
        plan_mask_o = '0;
      end else begin
        // 组内串行边界：m = min(m, s+1) ⇔ lane > s 一律不可派发
        for (int l = 0; l < CORE_WIDTH; l++) if (l > s) plan_mask_o[l] = 1'b0;
      end
    end

    // ---- R6：本拍实际分配出去的 load/store 条数（只喂信用寄存器的减法）----
    alloc_ld = 3'd0; alloc_st = 3'd0;
    for (int l = 0; l < PLAN_MAX; l++) begin
      if (plan_mask_o[l]) begin
        alloc_ld = alloc_ld + 3'(ren_uop_i[l].is_load);
        alloc_st = alloc_st + 3'(ren_uop_i[l].is_store);
      end
    end
    // plan_num_o = |mask|（前缀长度，与原 m 逐值相同）。这条 popcount 只喂
    // rename 的 stall 原因判定，不在派发数据锥上。
    m = 0;
    for (int l = 0; l < CORE_WIDTH; l++) m = m + (plan_mask_o[l] ? 1 : 0);
    plan_num_o = NUM_W'(m);
    disp_valid_o = plan_mask_o;
`ifdef QY_LQBIND
    // ---- [lqbind] R3-A 代价探针（SIM-only）--------------------------------
    // R3-A = 把 `|avail|` 换成 LSU 侧的**寄存信用**（+1 拍口径），从而把 128/96 位
    // 饱和 popcount 整段移出 `disp_valid` 的色锥。它唯一的功能代价是"信用偶尔偏小
    // ⇒ 少派几条"，所以这里直接量这个代价：去掉 LSQ/SQ 四项违例后能多派多少 lane。
    // 说明：这是**上界**（假设信用总是当拍就够），真实 1 拍延迟版只会在连续绑定拍
    // 出现损失；反过来任何时刻信用都不会偏大（少派安全），所以它也是安全裕度证据。
    for (int l = 0; l < PLAN_MAX; l++) begin
      automatic int clx = 0, cmx = 0, cbx = 0, cfx = 0, cmex = 0, cvx = 0;
      automatic int cbrx = 0;
      for (int j = 0; j <= l; j++) begin
        automatic logic [2:0] pjx = openpif_issue_pkg::fu_to_part(dec_uop_i[j].fu, dec_uop_i[j].is_vset);
        clx  = clx  + ((pjx == 3'd0) ? 1 : 0);
        cmx  = cmx  + ((pjx == 3'd1) ? 1 : 0);
        cbx  = cbx  + ((pjx == 3'd2) ? 1 : 0);
        cfx  = cfx  + ((pjx == 3'd3) ? 1 : 0);
        cmex = cmex + ((pjx == 3'd4) ? 1 : 0);
        cvx  = cvx  + ((pjx == 3'd5) ? 1 : 0);
        cbrx = cbrx + (dec_uop_i[j].is_branch ? 1 : 0);
      end
      lane_viol_nolsq[l] = !dec_valid_i[l] ||
                           (!openpif_params_pkg::RVV_VEC_PORT &&
                            dec_uop_i[l].is_vec && !dec_uop_i[l].is_vset) ||
                           (l >= int'(rob_free_i)) ||
                           (clx > int'(iq_free_i[0])) || (cmx > int'(iq_free_i[1])) ||
                           (cbx > int'(iq_free_i[2])) || (cfx > int'(iq_free_i[3])) ||
                           (cmex > int'(iq_mem_free_i)) ||
                           (openpif_params_pkg::RVV_VEC_PORT &&
                            ((cvx > 1) || ((cvx != 0) && vec_iq_full_i))) ||
                           (cbrx > 1);
    end
    begin
      automatic int m_no = PLAN_MAX;
      for (int l = PLAN_MAX - 1; l >= 0; l--)
        if (lane_viol_nolsq[l]) m_no = l;
      lq_lost = 3'((m_no > m) ? (m_no - m) : 0);
      lq_lost_o = lq_lost;
    end
`endif

    // ---- LSQ 项索引：**分段**第 k 个置位（radix-8，逐 bit 等价）--------------
    // k = 本 lane 是第几条 store/load（1-based，`cum_*_v`）。
    //   命中组唯一（`1 ≤ k − gp[g] ≤ gc[g]`），组内命中位唯一
    //   （`avail[b] ∧ wr[b] == r`）⇒ 索引 = {组号 4 bit, 组内序号 3 bit}，
    //   两级各自只是常量 OR（AOI 两级），没有 96/128 宽的位平面，也没有
    //   `rank[b]` 这种全宽比较。Verilator/VCS/综合三路**同一份代码**。
  end

  // ---- LSQ 项索引（**独立 always_comb**）------------------------------------
  //   为什么单独成块：`plan_mask_o` 属于 rename 的 valid/ready 环
  //   （`plan_mask → ren_valid → int_rdy → ren_uop.src_ready → dispatch`）。
  //   把索引写口留在同一个块里，Verilator 的 V3Order 会把"写 plan_mask"与
  //   "读 plan_mask"绑进同一个调度单元 ⇒ 报 UNOPTFLAT（环形组合逻辑）。
  //   拆成独立块后 `plan_mask_o` 变成"一块写、另一块读"，排序器按变量切得开。
  //   组合语义不变：两块都是输入的纯函数，采样点仍是同一个时钟沿（I-185 的前提
  //   是"块内同一份输入快照"，拆块不改变任何块看到的信号值）。
  always_comb begin
    // ---- 预留置位一口出：**由本块直接给 one-hot，不再由 idx 反译码** ----------
    //   旧链路：`idx → rename_top 的 128/96 位译码 → rsv_set → rsv_q`（4~6 级译码
    //   外加 idx 的大扇出缓冲）。位图一侧本来就已经有"第 k 个可用位"的逐 bit 判定
    //   （就是上面 `rank[b] == k`），直接把它的 OR 当置位即可：
    //       set_oh[b] ⇔ ∃ 本拍真正写 ROB/IQ 的 load(store)：rank[b] == k
    //   与「按 idx 译码」逐 bit 等价（rank 唯一 ⇒ 置位集合相同；`disp_fire` 逐 lane
    //   门控保证"没被接收的 lane 不占位"）。省掉译码级与 idx 扇出。
    lq_rsv_oh_o = '0;
    sq_rsv_oh_o = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
`ifdef OPENPIF_CFG_TIMING
      // I-LQ-RSV-400：队头连续可用前缀 ⇒ 第 k 条 load 直接取 `head[k-1]`。
      //   索引不再依赖 `lq_avail`/`plan_mask`（无效 lane 的索引无消费者；有效 lane
      //   由 `cld <= barrier` 保证 `head[k-1]` 可用），切断
      //   `lq_rsv_q → avail → barrier → lane_viol → plan_mask → lq_idx` 的 37 级锥。
      lq_idx_o[l] = ren_uop_i[l].is_load ? lq_fifo_head_i[cum_ld_v[l] - 3'd1] : '0;
      // I-640：第 k 条 store 取队头**第 k 个可用槽**（不是第 k 个槽）
      sq_idx_o[l] = ((plan_mask_o[l]) && ren_uop_i[l].is_store) ? sq_fifo_head_i[cum_st_v[l] - 3'd1] : '0;
      // TIMING 档索引来自 FIFO 队头（不是位图第 k 个置位）⇒ 置位只能按 idx 译码。
      //   挪进本模块只是为了让 rename_top 里那条译码只剩一份。
      if (disp_fire_i[l] && ren_uop_i[l].is_load)  lq_rsv_oh_o[lq_idx_o[l]] = 1'b1;
      if (disp_fire_i[l] && ren_uop_i[l].is_store) sq_rsv_oh_o[sq_idx_o[l]] = 1'b1;
`else
      automatic logic [2:0] lq_lo, sq_lo;
      automatic logic [3:0] lq_hi, sq_hi;
      automatic logic [2:0] kl, ks;
      // 逐 bit `d[b] = k − wr[b]`（4 bit 有符号）：见下方「组内序号」注
      automatic logic [3:0] lq_d [LQ_NB];
      automatic logic [3:0] sq_d [SQ_NB];
      // 索引只由本 lane 类型与前缀条数决定；未派发 lane 的索引无消费者
      //   （`*_rsv_oh_o` 仍按 `disp_fire_i` 门控、断言/捕获皆按 disp_fire；有效 lane
      //   的 plan_mask 恒 1），故不再串 `plan_mask`/`lane_viol` 锥。
      kl = ren_uop_i[l].is_load  ? cum_ld_v[l] : 3'd0;
      ks = ren_uop_i[l].is_store ? cum_st_v[l] : 3'd0;

      // ---- 组内序号（index 的低 3 位）：逐 bit `cum[g] == k − wr[b]` ----------
      //   `d[b] = k − wr[b]` 只依赖 k 与组内秩（**不在**组前缀锥上），
      //   位 b 是第 k 个可用位 ⇔ `cum[g] == d[b]` ⇔ `cum[g] + wr[b] == k`。
      //   `cum` 钳 7、`wr` 精确 0..8 ⇒ 负差 `d` 回绕到 12..15，永不等于 `cum ≤ 7`，
      //   判定与旧式「4 bit 秩相等」逐 bit 相同；而比较只吃 `cum`，不再串一级加法。
      //   命中位对可用位**唯一**（`cum` 单调、钳位只在 ≥ 7 时发生，而 k ≤ 6），
      //   所以跨组 OR 就等于命中组的组内序号 —— 不需要 `ghit`。
      for (int g = 0; g < LQ_SEG_N; g++)
        for (int b = 0; b < 8; b++) begin
          automatic int ii = LSQ_SEG*g + b;
          if (ii < LQ_NB)
            lq_d[ii] = 4'({1'b0, kl}) - lq_gwr[g][4*b +: 4];
        end
      for (int g = 0; g < SQ_SEG_N; g++)
        for (int b = 0; b < 8; b++) begin
          automatic int ii = LSQ_SEG*g + b;
          if (ii < SQ_NB)
            sq_d[ii] = 4'({1'b0, ks}) - sq_gwr[g][4*b +: 4];
        end
      lq_lo = 3'd0; sq_lo = 3'd0;
      for (int g = 0; g < LQ_SEG_N; g++)
        for (int b = 0; b < 8; b++) begin
          automatic int ii = LSQ_SEG*g + b;
          if (ii < LQ_NB && lq_avail_vec[ii] && ({1'b0, lq_cum[g]} == lq_d[ii]))
            lq_lo |= 3'(b);
        end
      for (int g = 0; g < SQ_SEG_N; g++)
        for (int b = 0; b < 8; b++) begin
          automatic int ii = LSQ_SEG*g + b;
          if (ii < SQ_NB && sq_avail_vec[ii] && ({1'b0, sq_cum[g]} == sq_d[ii]))
            sq_lo |= 3'(b);
        end

      // ---- 组号（index 的高 4 位）：**跨带阈值**，不是「命中组的 16:1 OR 平面」--
      //   旧写法 `hi |= 4'(g)`（命中组的组号位平面）让 hi 的每一位都依赖**最远组**的
      //   命中 —— 每一位都要走完整条组前缀（4 级饱和加）再叠 4 级 OR，这是 400 ps
      //   块级最差锥（`sq_rsv_q[25] → pw_q[5][sq_idx][6]`，35 级）。
      //   改成直接判「第 k 个置位落在哪一段」：
      //       hi[j] = ∃ 段 [lo, hi)：lo = m·2^(j+1) + 2^j，hi = lo + 2^j
      //               cum[lo] < k ≤ cum[hi]
      //   于是 hi[3] 只依赖 `cum[8]`（3 步前缀）、hi[2] 只依赖 `cum[4]/cum[8]/…`，
      //   与最远组无关。等价性：`cum` 单调（钳 7 后仍单调）⇒ 段归属唯一；
      //   钳位不影响判定（`cum ≥ 7` ⇒ `cum < k` 恒假，而真实累积 ≥ 7 > k，
      //   第 k 个确实不在该段之后）。
      lq_hi = 4'd0; sq_hi = 4'd0;
      for (int j = 0; j < 4; j++) begin
        for (int lo = (1 << j); lo < LQ_SEG_N; lo += (1 << (j+1))) begin
          automatic int hc = lo + (1 << j);
          automatic int hn = (hc < LQ_SEG_N) ? hc : LQ_SEG_N;
          if ((lq_cum[lo] < kl) && (lq_cum[hn] >= kl)) lq_hi[j] = 1'b1;
        end
        for (int lo = (1 << j); lo < SQ_SEG_N; lo += (1 << (j+1))) begin
          automatic int hc = lo + (1 << j);
          automatic int hn = (hc < SQ_SEG_N) ? hc : SQ_SEG_N;
          if ((sq_cum[lo] < ks) && (sq_cum[hn] >= ks)) sq_hi[j] = 1'b1;
        end
      end
      lq_idx_o[l] = {lq_hi[3:0], lq_lo[2:0]};
      sq_idx_o[l] = {sq_hi[3:0], sq_lo[2:0]};
      // PERF 档的置位一口出（与上面 `lo` 的判定同源，工具可共享那 128/96 个比较器）：
      //   `disp_fire` 已蕴含 `plan_mask ∧ is_load`，故这里的 `kl` 就是本 lane 的真 k。
      if (disp_fire_i[l] && ren_uop_i[l].is_load)
        for (int b = 0; b < LQ_NB; b++)
          if (lq_avail_vec[b] && ({1'b0, lq_cum[b/LSQ_SEG]} == lq_d[b])) lq_rsv_oh_o[b] = 1'b1;
      if (disp_fire_i[l] && ren_uop_i[l].is_store)
        for (int b = 0; b < SQ_NB; b++)
          if (sq_avail_vec[b] && ({1'b0, sq_cum[b/LSQ_SEG]} == sq_d[b])) sq_rsv_oh_o[b] = 1'b1;
`endif
      // 这里**不再**判"挑不到索引"：本块的输入是几组到达时间不同的组合量
      // （LSU 的 `*_free_vec_i`、rename 的 `*_rsv_q`、ibuf 的 `dec_valid_i`/`dec_uop_i`、
      // rename 另一个 always_comb 产出的 `ren_uop_i`），事件驱动仿真器在同一个
      // 时间步里会分几个 delta 把它们更新到位，中间态可能出现"dec 说 load、ren 说
      // store"这类混代组合（I-185 实测：`dst=0 dld=1 rst=1`，同一 lane）。那种
      // 中间态什么也不会写进 ROB/IQ（采样点在时钟沿），在组合块里判只会误报。
      // 真正的判据在 `openpif_rename_top` 的时钟沿断言：`disp_fire` 的每条
      // store/load 拿到的索引必须在该项空闲位图里、未被预留、组内不重复。
    end
  end


  // ---- R6：信用寄存器（保守下界 = sat(上一拍可用数 − 上一拍已分配)）--------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      lq_lim_q <= 4'd0;
      sq_lim_q <= 4'd0;
    end else begin
      // 减去**本拍**分配数（上一拍沿上派出去的）：`rsv_q` 在下个沿才会包含它们，
      // 所以 `|avail|(T−1)` 里仍含这部分 ⇒ 扣一次才得到 `|avail|(T)` 的下界。
      // 饱和到 15（> CORE_WIDTH）：只要真实余量 ≥ 15 就永不生效，避免满宽连续组
      // 被无故降速。
      lq_lim_q <= sub_sat3(9'(lq_cap), 9'(alloc_ld));
      sq_lim_q <= sub_sat3(9'(sq_cap), 9'(alloc_st));
    end
  end

`ifndef SYNTHESIS
`ifndef R6_TB_FREEFORM
  // 在线检查：寄存的界**永远不高于**真实可用数（高估 = 超发 = 正确性灾难）。
  // 变异反证：把任一 `*_lim_q` 的装载值人为 +1，这条必须立刻变红。
  //
  // 契约前提：`lq/sq_free_vec_i` 只在**本模块分配**时下降（物理占用只能经我们预留
  // 的项转化，而预留项已不在 `avail` 里）；释放只会让它上升。真核/LSU 满足这条。
  // 纯组合单测（`tb_openpif_rename_top`）为了构造边界会**任意**改位图（一拍内凭空
  // 抹掉若干空闲位），那是合同外的激励 ⇒ 那条 TB 定义 `R6_TB_FREEFORM` 关掉本检查；
  // 核级仿真（i10/官方）不定义，检查全程在线。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i) begin
      if (int'(lq_lim_q) > int'(lq_cap))
        $error("[r6] lq_lim_q=%0d > real avail=%0d (over-credit)", lq_lim_q, lq_cap);
      if (int'(sq_lim_q) > int'(sq_cap))
        $error("[r6] sq_lim_q=%0d > real avail=%0d", sq_lim_q, sq_cap);
    end
  end
`endif
`endif

`ifndef SYNTHESIS
`ifndef R6_TB_FREEFORM
  // ===========================================================================
  // I-563：LSQ 空闲位图的"无预留置位"取证断言（精确模型）
  // ===========================================================================
  // 事件：`free(T−1)[i]=1 && free(T)[i]=0 && rsv(T−1)[i]=0` —— 位图丢了没有被预留的位。
  // 实测（i10，CoreMark S-ELF）只有两类，且是两条不同的物理路径：
  //
  //   A「flush 窗口」（合法，允许）：`rsv_clr` 因 `rsv_flushed(tag)` 清掉了预留，而该
  //     store 仍在 MEM IQ 里、在被击杀前照样发射一次 ⇒ 用它**陈旧的 `sq_idx`** 落位。
  //     无害：① 排空/写回要求 `committed`（只有匹配 `lsu_commit_i` 才置位），被冲刷的
  //     tag 永不被提交；② 转发/重放要求 `lsu_is_older(st_seq, ld_seq)`，而被冲刷的 store
  //     比 flush_tag 年轻 ⇒ 比任何活着的 load 都年轻 ⇒ 永不被选中。
  //     签名：该位的预留是"**在仍 free 时**被清掉"的（`rsv_prev & ~rsv & free_prev`），
  //     且在 ≤16 拍内。事件因此在**清预留后 1~2 拍**发生（实测 trace：cyc 51 set →
  //     cyc 52 flush 清 → cyc 54/55 落位）。
  //
  //   B「陈旧索引再落位」（**未修的隐患**，只计数 + 告警）：该位的预留早先被
  //     `!free[i]`（= LSU 接管）清掉，项被排空释放后，同一个仍在飞的 store/重放再次
  //     落位到同一个索引；若 rename 此时已把该索引分给新 store，两者共用一个 SQ 项。
  //     实测 trace（cyc 294289/294290/294291）：位图释放 → 新 store 预留(tag 145) →
  //     老 store 落位，且 `rsv_clr` 同拍再清。i10 里 **26,429 次**（sq），crc 仍 ok 是
  //     因为 ①② 两条门控（同 A）挡住了可见效果，但"同槽两属主"本身没被构造性排除。
  //     ⚠ 修法要跨 owner：`rsv_clr` 必须**按 tag 匹配**（LSU 导出本次落位的 (idx,tag)），
  //       而不是用 `!free[i]` 猜。见 reports/experiment/lsu-credit-20261130.md §I-563。
  //
  // 说明：本块 SIM-only、且被 `R6_TB_FREEFORM` 豁免（`tb_openpif_rename_top` 直接灌位图）。
  localparam int DROP_WIN = 16;          // flush 清预留 → 落位 的合法窗口（实测 ≤8）
  logic [LQ_NB-1:0] lq_free_prev_q, lq_rsv_prev_q;
  logic [SQ_NB-1:0] sq_free_prev_q, sq_rsv_prev_q;
  logic [DROP_WIN-1:0] lq_drop_hist [LQ_NB];
  logic [DROP_WIN-1:0] sq_drop_hist [SQ_NB];
  int unsigned n_win, n_hz;
  logic lq_bad, sq_bad;
  assign lq_bad = |(lq_free_prev_q & ~lq_free_vec_i & ~lq_rsv_prev_q);
  assign sq_bad = |(sq_free_prev_q & ~sq_free_vec_i & ~sq_rsv_prev_q);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      lq_free_prev_q <= '0; lq_rsv_prev_q <= '0;
      sq_free_prev_q <= '0; sq_rsv_prev_q <= '0;
      n_win <= 0; n_hz <= 0;
      for (int k = 0; k < LQ_NB; k++) lq_drop_hist[k] <= '0;
      for (int k = 0; k < SQ_NB; k++) sq_drop_hist[k] <= '0;
    end else begin
      for (int k = 0; k < LQ_NB; k++) begin
        lq_drop_hist[k] <= {lq_drop_hist[k][DROP_WIN-2:0],
                            (lq_rsv_prev_q[k] & ~lq_rsv_vec_i[k] & lq_free_prev_q[k])};
        if (lq_free_prev_q[k] & ~lq_free_vec_i[k] & ~lq_rsv_vec_i[k] & ~lq_rsv_prev_q[k]) begin
          if (|lq_drop_hist[k]) n_win <= n_win + 1;
          else begin
            n_hz <= n_hz + 1;
            if (n_hz < 8)
              $display("[I-563 LQ] index %0d lost its free bit with no live reservation (class B: stale re-allocation)", k);
          end
        end
      end
      for (int k = 0; k < SQ_NB; k++) begin
        sq_drop_hist[k] <= {sq_drop_hist[k][DROP_WIN-2:0],
                            (sq_rsv_prev_q[k] & ~sq_rsv_vec_i[k] & sq_free_prev_q[k])};
        if (sq_free_prev_q[k] & ~sq_free_vec_i[k] & ~sq_rsv_vec_i[k] & ~sq_rsv_prev_q[k]) begin
          if (|sq_drop_hist[k]) n_win <= n_win + 1;
          else begin
            n_hz <= n_hz + 1;
            if (n_hz < 8)
              $display("[I-563 SQ] index %0d lost its free bit with no live reservation (class B: stale re-allocation)", k);
          end
        end
      end
      lq_free_prev_q <= lq_free_vec_i; lq_rsv_prev_q <= lq_rsv_vec_i;
      sq_free_prev_q <= sq_free_vec_i; sq_rsv_prev_q <= sq_rsv_vec_i;
    end
  end

  final begin
    // I-580a：classB 已退役（DEPRECATED）——它的判据用**上一拍**的预留位图，而真核里
    //   "建立预留 → 下一拍 uop 落位"是正常的相邻两拍 ⇒ 会把"有活预留的落位"误计成
    //   "无预留落位"（I-577 实测：修正采样点后 classA/classB 全为 0）。
    //   门禁量改用 `alloc_without_matching_rsv == 0`（见 `openpif_rename_top` 的
    //   `[I-580a SUMMARY]`，逐次落位比对 (idx, tag) ⇒ 无法被口径差绕过）。
    $display("[I-580a SUMMARY] classA(flush window, informational)=%0d | classB=%0d DEPRECATED(off-by-one sampling; use alloc_without_matching_rsv)",
             n_win, n_hz);
  end
`endif
`endif

  // ---- ROB 项 / IQ 项构造 ------------------------------------------------
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic rob_word_t w;
      w = '0;
      w.pc             = ren_uop_i[l].pc;
      w.inst           = ren_uop_i[l].inst;
      w.rob_tag        = rob_tail_plus_i[l];
      w.dst_arch       = ren_uop_i[l].dst_arch;
      w.old_preg       = ren_old_preg_i[l];
      w.dst_preg       = ren_uop_i[l].dst_preg[0];
      // I-110：第二整数目的的物理号（`th.ldd` 的 rd2）。非成对 load 恒 0
      // （rename 对无第二目的的 lane 明确填 0）。ROB 用
      // `dst_arch[1] != 0 && dst_preg2 != 0` 判"本条要等两个完成"。
      w.dst_preg2      = ren_uop_i[l].dst_preg[1];
      w.dst_is_fp      = ren_dst_is_fp_i[l][0];
      w.is_store       = ren_uop_i[l].is_store;
      w.is_load        = ren_uop_i[l].is_load;
      w.is_branch      = ren_uop_i[l].is_branch;
      w.serializing    = ren_uop_i[l].serializing;
      w.is_fence       = ren_uop_i[l].fence_i | ren_uop_i[l].fence_tso | ren_uop_i[l].serializing;
      w.is_csr         = (ren_uop_i[l].fu == FU_CSR);
      // uop_t 没有 is_mret/is_sret（types_pkg 待补）：从 `inst` 的架构编码恢复，
      // 否则 retire 的 xret 路径（mepc/sepc 重定向、MIE/MPIE/PRV 恢复）永远不触发。
      w.is_mret        = dec_mret(ren_uop_i[l].inst);
      w.is_sret        = dec_sret(ren_uop_i[l].inst);
      w.is_ebreak      = ren_uop_i[l].is_ebreak;
      w.br_checkpoint  = ren_br_id_i[l];
      w.ftq_id         = ren_uop_i[l].ftq_id;
      w.csr_addr       = ren_uop_i[l].csr_addr;
      w.sq_idx         = sq_idx_o[l];
      w.exc_cause      = ren_uop_i[l].exc_valid ? ren_uop_i[l].exc_cause : EXC_NONE;
      // 非异常分支：阵列字暂存「预测下一条 PC」，供 ROB 空窗时的中断/重取 epc；
      // 分支真实异常（非 canonical 目标）由 WB 侧表覆盖 tval，不依赖此槽。
      w.exc_tval       = ren_uop_i[l].exc_valid ? ren_uop_i[l].exc_tval :
                         (ren_uop_i[l].is_branch ?
                          (ren_uop_i[l].pred_taken ? ren_uop_i[l].pred_target :
                           VA_W'(ren_uop_i[l].pc) +
                           VA_W'((ren_uop_i[l].inst[1:0] == 2'b11) ? 4 : 2)) : 39'd0);
      w.valid          = disp_valid_o[l];
      w.is_vec         = ren_uop_i[l].is_vec;
      rob_entry_o[l]   = w;

      iq_uop_o[l]         = ren_uop_i[l];
      iq_uop_o[l].rob_tag = w.rob_tag;
      iq_uop_o[l].sq_idx  = sq_idx_o[l];
      iq_uop_o[l].lq_idx  = lq_idx_o[l];
      iq_valid_o[l]       = disp_valid_o[l];
      lsu_load_o[l]       = disp_valid_o[l] && ren_uop_i[l].is_load;
      lsu_store_o[l]      = disp_valid_o[l] && ren_uop_i[l].is_store;
    end
  end

endmodule
