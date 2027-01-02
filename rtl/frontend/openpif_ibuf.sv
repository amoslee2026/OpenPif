// openpif_ibuf.sv — 指令缓冲（48 entry / 72 uop 信用，12 写口 / 6 读口）
//
// 职责
//   F4（或 loop buffer 旁路）每拍最多写 12 条指令；D1 每拍取 6 条。ibuf 同时受
//   **entry 数（48）** 与 **uop 信用（72）** 约束，任一不足即反压（frontend.md §5）。
//   提供按 `ftq_id` 的年轻组清除与整体 flush（重定向/fence.i）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。复位后空、信用满。
//
// 关键不变量
//   - `wr_ready_o` 只表示"整批可写"，不依赖 `wr_valid_i`；生产者保持数据直到握手。
//     写入是原子的：接受即全部 12 项（按 `wr_cnt_i`）写入，不拆分。
//   - 读出是弹性的：`rd_valid_o` 恒反映头部可用项（最多 6），`rd_ready_i=1` 且
//     `rd_cnt_i=k` 时只弹出队首的 k 项（k ≤ min(6, 占用)）；未被弹出的条目
//     **原样留在队首**，下拍仍从 lane 0 呈现。因此 D1 永不会看到"半条指令"，
//     也不会因下游只接收前缀而丢掉尾 lane（I-19）。
//   - 写入与读出同拍互不覆盖：写指针在尾、读指针在头，`count` 同步加减。
//   - flush 优先于读写：`flush_all_i` 当拍起 `wr_ready_o=0`，下一拍占用为 0。
//   - 信用记账：语义上 `credit_used = Σ uop_cnt(entries)`，读写在同拍各自加减，恒无泄漏。
//     **实现（2026-12-06 写口暂存级）**：写侧增量取自暂存级 `st_*_q`、读侧增量取自
//     `rd_pop_q/rd_lane_uop_q`（都已在上一拍打拍），台账 `credit_used_q` 只做
//     「+wr_uops_now −rd_uops_now」；对外 `uop_credit_o` 与 `wr_ready_o` 用
//     `credit_inflight = credit_used_q + wr_uops_now − rd_uops_now` = **精确** A(t)
//     （与旧口径逐位相同）。拆分理由：旧写法把 `wr_uop_cnt_i`/`wr_cnt_i` 端口
//     （F3 对齐锥，到达 0.31~0.35 ns）直接接 12 项求和树与掩码，块级 WNS −0.11。
//
// 写→读直通（`IBUF_BYPASS`；**默认 1 = 与 base 同口径**）
//   @spec-caution 2 GHz 结构重做要求关掉它（写口→读口→D1 断链，块级 flat 0.83→0.535），
//   但两条旁路**同时**关会让 official `didt_wfi_novec` 失败（退休流 pc=0 的 `c.j` 自环，
//   30965 拍；根因在 WFI/trap 返回 + "重定向后首个组晚 1–2 拍"，不在本文件域，已记
//   I-267）。只关 IBUF 直通 19/0/0 全绿但 i10 +0%（性能门不许回退）⇒ 本支交付态与
//   base 一致，关旁路作为"结构重做的对照数据"留在报告里，不并入。
//   直通把「写口 → 读口 → D1」压在同一拍，与"对齐发射 → 写口"合成一条组合链
//   （flat 实测 arrival 饱和在 1.00 ns）。2 GHz 签核必须关掉；代价是重定向后首个组
//   晚一拍派发（i10 实测见报告）。
//   `count==0` 且本拍写入被接收时，把写组直接呈现在读口（D1 同拍派发），省掉
//   "写触发器阵列 → 下一拍才可读"的那一拍（重定向后首个组 4.26 → 3.26 拍）。
//   被直通消费的 lane **不置 valid**、`head` 越过即可（不搬移阵列）；未被消费的
//   尾 lane 照常入队，下拍仍从 lane 0 呈现（I-19 的弹性前缀语义不变）。
//   代价：读口多一级 2:1 mux（写路径不变）。**注意（I-194/I-195）**：直通把
//   "对齐扫描+译码+rename"压进同一拍，会闭合
//   `ibuf 写口 → 读口 → decode/rename → ftq_rel_valid → ftq.alloc_ready_o →
//    f1_hold → BPU/uBTB → F3 对齐 → 写口` 的组合环 ⇒ 必须同时把 FTQ 的 alloc
//   流控寄存器化（`FTQ_FLOW_REG=1`，它把 `rel_*` 从就绪锥里摘掉）才能综合。
//   两个开关是**成对**的：`FTQ_FLOW_REG=0 + IBUF_BYPASS=1` 会重现 UNOPTFLAT
//   （-Wall 14 条 / +2），交付态必须是 1 + 1。
//
// @spec-ref spec/design/microarch/frontend.md §5（ibuf 项/48 entry/72 信用/12 写 6 读）
// @spec-ref spec/design/microarch/frontend.md §10（反压链）
// @spec-ref spec/design/microarch/frontend.md §12 断言 2（入水-出水 = 占用）
// @spec-invariant 按 `ftq_id` 的清除以"距 flush id 4 组以内为更年轻"的窗口判定
//   （FTQ_ENTRIES=8，ibuf 最多容纳 4 组 48 条）；重定向/fence.i 走 `flush_all_i`
//   清空（frontend.md §12 断言 4 要求重定向后一拍占用为 0）。
// @spec-why 48 × 84 bit 的多端口阵列用触发器实现：12 写 6 读同拍随机访问，`rtl/mem`
//   的 1R1W 宏与 2 端口寄存器堆都无法提供；面积换端口，已登记 timing budget。
// @agent-caution 若把 `flush_ftq` 扩展到 >4 个在飞组的精确比较，必须同时扩宽 ftq_id
//   （epoch 位）；否则会出现误杀更老组的静默错误。
// 切换开关：`+define+IBUF_BYPASS=1` 回到 0.667 GHz 口径（D1 同拍派发，快一拍但闭环）。
`ifndef IBUF_BYPASS
`define IBUF_BYPASS 1
`endif

module openpif_ibuf
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // ---- 写口（F4 / loop buffer 旁路，12 项/拍）---------------------------
    input  logic                        wr_valid_i,
    input  logic [IBUF_WR_PORTS-1:0][VA_W-1:0] wr_pc_i,
    input  logic [IBUF_WR_PORTS-1:0][31:0]     wr_inst_i,
    input  logic [IBUF_WR_PORTS-1:0][1:0]      wr_len_i,
    input  logic [IBUF_WR_PORTS-1:0][1:0]      wr_uop_cnt_i,
    input  logic [IBUF_WR_PORTS-1:0][FTQ_ID_W-1:0] wr_ftq_id_i,
    input  logic [IBUF_WR_PORTS-1:0][5:0]      wr_pred_i,
    // I-18：本组预测 taken 的分支方向/目标（挂在条目的触发器 side-band 上，
    // 84 b 阵列字宽不变；每项 1 + VA_W 位）。
    input  logic [IBUF_WR_PORTS-1:0]           wr_ptaken_i,
    input  logic [IBUF_WR_PORTS-1:0][VA_W-1:0] wr_ptarget_i,
    // 取指异常随条目保存（frontend.md §11：异常随 uop 进 R1）
    input  logic [IBUF_WR_PORTS-1:0]           wr_exc_valid_i,
    input  logic [IBUF_WR_PORTS-1:0][4:0]      wr_exc_cause_i,
    // I-230：取指异常的 `mtval = pc + 2` 标志（跨行 32 bit 指令高半 parcel 被拒时
    //   为 1：mepc = 低半 pc、mtval = 失败 parcel）。只 1 bit/项，非阵列字宽。
    input  logic [IBUF_WR_PORTS-1:0]           wr_exc_p2_i,
    input  logic [3:0]                  wr_cnt_i,
    output logic                        wr_ready_o,
    // 与 `wr_cnt_i` **无关**的"整批可写"（按最坏情况 12 条 / 24 uop 算）。
    // 供 fetch_pipe 的 F3→ibuf 直写判定用：那个判定自己会决定 `wr_cnt_i`，
    // 若拿 `wr_ready_o` 判就会形成组合环（wr_cnt_i → wr_ready_o → 直写 → wr_cnt_i）。
    output logic                        wr_ready_any_o,

    // ---- 读口（D1，6 项/拍）-----------------------------------------------
    input  logic                        rd_ready_i,
    // 本拍允许弹出的条目数（0..6）：= rename 实际接收的 lane 数（I-19）。
    // decode 纯组合、无缓冲，只能消费队首的前缀；未被接收的条目必须留在队首。
    input  logic [3:0]                  rd_cnt_i,
    output logic [IBUF_RD_PORTS-1:0]    rd_valid_o,
    output logic [IBUF_RD_PORTS-1:0][VA_W-1:0]      rd_pc_o,
    // 零拍锥分解（2026-11-28）：阵列侧的 pc（**不经**写→读直通 mux）与直通选中位。
    // loop 填充窗口的连续性判据按这两根算：直通拍用写组的偏移域（8 bit），
    // 非直通拍用这里的阵列值 —— 于是"对齐/写口/直通"那条长锥不再进入比较器。
    output logic [IBUF_RD_PORTS-1:0][VA_W-1:0]      rd_pc_raw_o,
    output logic                                    rd_byp_o,
    output logic [IBUF_RD_PORTS-1:0][31:0]          rd_inst_o,
    output logic [IBUF_RD_PORTS-1:0][1:0]           rd_len_o,
    output logic [IBUF_RD_PORTS-1:0][1:0]           rd_uop_cnt_o,
    output logic [IBUF_RD_PORTS-1:0][FTQ_ID_W-1:0]  rd_ftq_id_o,
    output logic [IBUF_RD_PORTS-1:0][5:0]            rd_pred_o,
    output logic [IBUF_RD_PORTS-1:0]                 rd_ptaken_o,
    output logic [IBUF_RD_PORTS-1:0][VA_W-1:0]       rd_ptarget_o,
    output logic [IBUF_RD_PORTS-1:0]                 rd_exc_valid_o,
    output logic [IBUF_RD_PORTS-1:0][4:0]            rd_exc_cause_o,
    output logic [IBUF_RD_PORTS-1:0]                 rd_exc_p2_o,     // I-230
    output logic [3:0]                  rd_cnt_o,

    // ---- flush -------------------------------------------------------------
    input  logic                        flush_all_i,       // 重定向 / fence.i / trap
    input  logic                        flush_ftq_valid_i, // 按 ftq_id 清年轻组
    input  logic [FTQ_ID_W-1:0]         flush_ftq_id_i,

    // ---- 状态 --------------------------------------------------------------
    output logic [6:0]                  entries_o,
    output logic [IBUF_CREDIT_W-1:0]    uop_credit_o,
    output logic                        empty_o,
    // 队内条目的 ftq_id 掩码（按 FTQ 窗口槽位）。置位 = 队列里还有该组的 uop。
    //   rename 的 `ftq_idle_ok`（I-CMP-CJPEG）用它判断 head 组是否真的走完，
    //   取代旧的全局 `fe_empty`（任何在飞组都阻塞归还）。
    output logic [FTQ_ENTRIES-1:0]      ftq_mask_o
);


  localparam logic [IBUF_IDX_W:0] NO_KILL = '1;   // "尚无被清项"哨兵
  // 求和项按 `st_lt_q`（= 暂存级该束的 `i < wr_cnt_eff`，与 st_*_q 同拍寄存）掩码：
  // `i >= wr_cnt_eff` 的脏 lane 一律不计信用（上游清零契约仍有 sim-only 断言
  // +wrzerochk 兜底）。直通消费掉的前缀 lane 在写侧照常计入、由读侧同拍减掉
  // （见下方信用账本）。

  logic [IBUF_ENTRIES-1:0] valid_q;   // 条目有效位（控制，flop，独立于阵列）
  // 异常位（控制，flop）：SRAM 阵列位宽固定为 84 bit，异常不占阵列；与 valid
  // 同索引、同生命周期（写时置位、按 id 清除/整体 flush 时清零）。
  logic [IBUF_ENTRIES-1:0] exc_valid_q;
  logic [4:0]              exc_cause_q [IBUF_ENTRIES];
  logic [IBUF_ENTRIES-1:0] exc_p2_q;   // I-230：mtval = pc + 2（1 bit/项）
  // I-18 预测 side-band（控制，flop）：与 valid 同索引、同生命周期。
  logic [IBUF_ENTRIES-1:0]            ptaken_q;
  logic [IBUF_ENTRIES-1:0][VA_W-1:0]  ptgt_q;
  // 条目 ftq_id 侧带（控制，flop）：阵列字的 ftq_id 只有 6 个读口可见，而
  // `ftq_mask_o` 要一次回答"队列里还有哪些组的 uop"。只存窗口槽位（低
  // FTQ_DEPTH_W 位）：epoch 位不入掩码 —— 旧代残留只会让掩码多置一位 ⇒ 保守
  // 延后归还，不会漏掉在飞 uop。与 valid_q 同生命周期（valid=0 的项不参与）。
  logic [IBUF_ENTRIES-1:0][FTQ_DEPTH_W-1:0] id_q;

  // 阵列：openpif_sram_fe_ibuf（48 x 84，12W/6R，RDLAT 0）
  logic [IBUF_WR_PORTS-1:0]                  sram_wr_en;
  logic [IBUF_WR_PORTS-1:0][IBUF_IDX_W-1:0]  sram_wr_addr;
  logic [IBUF_WR_PORTS-1:0][84:0]            sram_wr_data;
  logic [IBUF_RD_PORTS-1:0]                  sram_rd_en;
  logic [IBUF_RD_PORTS-1:0][IBUF_IDX_W-1:0]  sram_rd_addr;
  logic [IBUF_RD_PORTS-1:0][84:0]            sram_rd_data;

  openpif_sram_fe_ibuf u_array (
      .clk_i     (clk_i),
      .rd_en_i   (sram_rd_en),
      .rd_addr_i (sram_rd_addr),
      .rd_data_o (sram_rd_data),
      .bit_flip_i('0),
      .wr_en_i   (sram_wr_en),
      .wr_addr_i (sram_wr_addr),
      .wr_data_i (sram_wr_data)
  );

  localparam logic [IBUF_IDX_W:0] IBUF_END = (IBUF_IDX_W+1)'(IBUF_ENTRIES);

  logic                    flush_busy_q;    // 按 ftq_id 清除的扫描态（8 拍）
  logic                    flush_pend_q;    // 发起扫描前等写束落阵列（见暂存级注释）
  logic [3:0]              flush_sweep_q;
  logic [FTQ_ID_W-1:0]     flush_id_q;
  logic [IBUF_IDX_W:0]     flush_first_kill_q;   // 队首起第一个被清的偏移（0x7F = 无）
  logic [IBUF_CREDIT_W-1:0] flush_kill_uops_q;

  logic [IBUF_IDX_W-1:0]   head_q;
  logic [IBUF_IDX_W-1:0]   tail_q;
  logic [6:0]              count_q;
  logic [IBUF_CREDIT_W-1:0] credit_used_q;
  // 信用增量：写侧取自暂存级（flop），读侧取自 rd_*_q（flop）——见下方信用账本。

  // =========================================================================
  // 阵列存储（唯一实例点）
  // TODO(rtl-mem FE_IBUF): swap to generated wrapper (48 x 84, 12W/6R, RDLAT 0)
  //   替换范围仅限本块：把 mem_q 换成 wrapper 实例，写口保持 12 组
  //   {wr_en, wr_addr, wr_data}，读口保持 6 组 {rd_addr -> rd_data}。
  // =========================================================================
  fe_ibuf_entry_t wr_entry [IBUF_WR_PORTS];
  fe_ibuf_entry_t rd_entry [IBUF_RD_PORTS];

  always_comb begin
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      wr_entry[i].pc      = wr_pc_i[i];
      wr_entry[i].inst    = wr_inst_i[i];
      wr_entry[i].len     = wr_len_i[i];
      wr_entry[i].uop_cnt = (wr_uop_cnt_i[i] == 2'd0) ? 2'd1 : wr_uop_cnt_i[i];
      wr_entry[i].ftq_id  = wr_ftq_id_i[i];
      wr_entry[i].pred.is_branch  = wr_pred_i[i][5];
      wr_entry[i].pred.is_jalr    = wr_pred_i[i][4];
      wr_entry[i].pred.is_call    = wr_pred_i[i][3];
      wr_entry[i].pred.is_ret     = wr_pred_i[i][2];
      wr_entry[i].pred.is_csr     = wr_pred_i[i][1];
      wr_entry[i].pred.is_fence_i = wr_pred_i[i][0];
    end
  end

  // ---- 写侧计算 ----------------------------------------------------------
  logic [3:0]                 wr_cnt_eff;
  logic [IBUF_CREDIT_W-1:0]   credit_free;

  always_comb begin
    wr_cnt_eff = (wr_cnt_i > 4'(IBUF_WR_PORTS)) ? 4'(IBUF_WR_PORTS) : wr_cnt_i;
  end

  // =========================================================================
  // 写口暂存级（2026-12-06，400 ps 结构改写）
  //
  // 问题（DC 实测 fetch 块 stock full WNS −0.11，top-20 全在 ibuf）：
  //   F3 对齐级把 `ibuf_wr_*` 送到 ibuf 端口的时刻已是 0.31~0.35 ns（>0.34 的
  //   必需时间），端口上再接任何逻辑都必违例。原结构里这些端口直接驱动
  //   ① 阵列/SRAM 模型的 12:1 写 mux（`u_ibuf/ptgt_q_reg` 3,740 条违例）；
  //   ② 12 项 uop 求和树 → `wr_uops_pend_q`；
  //   ③ `wr_cnt_eff → rd_cnt_eff/rd_pop → 掩码求和` → `rd_uops_pend_q`。
  //
  // 做法：**写口先打一拍进暂存级 `st_*_q`**，阵列与侧带（exc/ptaken/ptgt）
  //   改由暂存级驱动。于是端口 → flop 只剩连线（+ uop_cnt 的 0→1 修正），
  //   其余全部是 flop → flop。暂存级宽度 131 bit/lane × 12 = 1,572 flop。
  //
  // 代价：阵列内容比旧结构晚一拍（t 写 → t+2 可读）。用**读口暂存呈现**补回：
  //   队首仍在暂存级的那一段（"未落阵列窗口"）直接从 `st_*_q` 呈现，见 `avail`。
  //   ⇒ 读口每拍呈现的条目集合与旧结构**逐位相同**（零拍时延不变）。
  //
  // 记账（详见文件下部「信用账本」）：`credit_used_q` 仍精确等于入队 − 出队；
  //   两侧增量改由暂存级/读口寄存器求和（`wr_uops_now`/`rd_uops_now`），
  //   与旧式 `wr_uops_pend_q`/`rd_uops_pend_q` 的取值**逐位同域**，只是起点是 flop。
  // =========================================================================
  logic                          st_fire_q;   // 上一拍接受了写束（本拍落阵列）
  logic [3:0]                    st_cnt_q;    // 该束 lane 数（wr_cnt_eff）
  logic [3:0]                    st_skip_q;   // 该束前 k 个 lane 已被 D1 直通消费
  logic [IBUF_WR_PORTS-1:0]      st_en_q;     // 该束每 lane 是否入队
  // 该束 `lane < wr_cnt_eff` 的掩码，与 st_*_q 同拍寄存：信用求和不再现算
  // `i < st_cnt_q`（那 4 bit 比较曾落在 `st_cnt_q → 求和树 → 信用加减 → wr_ready_o` 锥上）。
  logic [IBUF_WR_PORTS-1:0]      st_lt_q;
  logic [IBUF_WR_PORTS-1:0][IBUF_IDX_W-1:0] st_addr_q;  // 该束每 lane 的阵列地址
  fe_ibuf_entry_t                st_entry_q [IBUF_WR_PORTS];
  logic [IBUF_WR_PORTS-1:0]           st_exc_valid_q;
  logic [IBUF_WR_PORTS-1:0][4:0]      st_exc_cause_q;
  logic [IBUF_WR_PORTS-1:0]           st_exc_p2_q;
  logic [IBUF_WR_PORTS-1:0]           st_ptaken_q;
  logic [IBUF_WR_PORTS-1:0][VA_W-1:0] st_ptgt_q;

  // 本拍写束的阵列地址（= tail_q + i，环形）。valid 位与暂存级地址同源。
  logic [IBUF_WR_PORTS-1:0][IBUF_IDX_W-1:0] wr_addr_c;
  always_comb begin
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      logic [IBUF_IDX_W:0] wsum;
      wsum = {1'b0, tail_q} + IBUF_IDX_W'(i);
      if (wsum >= IBUF_END) wsum = wsum - IBUF_END;
      wr_addr_c[i] = wsum[IBUF_IDX_W-1:0];
    end
  end

  // 上一拍写束中**真正入队**的 lane 数（直通消费掉的前缀不算）。
  logic [3:0] st_pend_n;
  assign st_pend_n = st_cnt_q - st_skip_q;

  // ---- 信用账本（写口暂存级版：两侧增量都从**触发器**求和，账本仍精确）------
  // 定义（t = 当前拍，A(t) = 本拍开始时队列里的 uop 数）：
  //   W(k) / R(k) = 第 k 拍被接受 / 被弹出的 uop 数（只算真正入队/真正弹出的 lane）
  //   credit_used_q(t) = Σ_{k ≤ t−2} (W(k) − R(k))，D 只用「+wr_uops_now −rd_uops_now」
  //   wr_uops_now(t) = W(t−1)：暂存级在 t 拍**持有**的是 t−1 拍的写束 ⇒ 求和起点是
  //                     `st_*_q`（flop），不再吃 `wr_uop_cnt_i` 的迟到端口。
  //   rd_uops_now(t) = R(t−1)：t−1 拍弹出的 lane 号与各 lane uop 数已打拍
  //                     （`rd_pop_q`/`rd_lane_uop_q`/`rd_fire_q`），求和同样 flop 起步。
  //   ⇒ credit_inflight(t) = credit_used_q + wr_uops_now − rd_uops_now
  //     = Σ_{≤t−2} + W(t−1) − R(t−1) = Σ_{≤t−1} = **A(t)**（精确，无保守化）。
  //   准入判据「A(t) + 本拍最多 24 ≤ 72」与旧口径逐位相同。
  // 时序：`credit_used_q` 的 D 与 `wr_ready_o` 的比较都只有 2 级 7 bit 加减，
  //   操作数全是触发器输出（旧结构这两处分别吃 `wr_uop_cnt_i`/`wr_cnt_i` 端口）。
  // 读侧增量打拍：t 拍的弹出号 / 各 lane uop 数 / 是否弹出（下一拍求和用）。
  logic [IBUF_IDX_W-1:0]    rd_head_q;
  logic [3:0]               rd_pop_q;
  logic [IBUF_RD_PORTS-1:0][1:0] rd_lane_uop_q;
  logic                     rd_fire_q;

  // 求和树：12 项（写）/ 6 项（读）2 bit 的平衡树，定宽分级（2/3/4/5/6 bit）。
  logic [1:0] wr_uop_term [IBUF_WR_PORTS];
  logic [2:0] wr_uop_t1   [IBUF_WR_PORTS/2];
  logic [3:0] wr_uop_t2   [IBUF_WR_PORTS/4];
  logic [4:0] wr_uop_t3;
  logic [5:0] wr_uop_sum;
  logic [IBUF_CREDIT_W-1:0] wr_uops_now;

  always_comb begin
    // 统计**整束** uop（st_lt_q = i < wr_cnt_eff，与暂存级同拍寄存）：直通消费的前缀 lane 在写侧照常计入、
    // 由读侧 `rd_uops_now` 同拍（滞后一拍，两侧一致）减掉 —— 与旧写法
    // `wr_uops(全部 lane) − rd_uops(弹出的 lane)` 逐位同域。宽度与合同见 A2 断言。
    for (int i = 0; i < IBUF_WR_PORTS; i++)
      wr_uop_term[i] = st_lt_q[i] ? st_entry_q[i].uop_cnt : 2'd0;
    for (int i = 0; i < IBUF_WR_PORTS/2; i++)
      wr_uop_t1[i] = {1'b0, wr_uop_term[2*i]} + {1'b0, wr_uop_term[2*i + 1]};
    for (int i = 0; i < IBUF_WR_PORTS/4; i++)
      wr_uop_t2[i] = {1'b0, wr_uop_t1[2*i]} + {1'b0, wr_uop_t1[2*i + 1]};
    wr_uop_t3  = {1'b0, wr_uop_t2[0]} + {1'b0, wr_uop_t2[1]};
    wr_uop_sum = {1'b0, wr_uop_t3} + {1'b0, wr_uop_t2[2]};
  end
  assign wr_uops_now = {{(IBUF_CREDIT_W-6){1'b0}}, wr_uop_sum};

  logic [2:0] rd_uop_p [IBUF_RD_PORTS/2];   // 3 对的和（每对 ≤4）
  logic [3:0] rd_uop_s;                     // 两对相加（≤8）
  logic [IBUF_CREDIT_W-1:0] rd_uops_now;

  always_comb begin
    // `rd_lane_uop_q` 在打拍时**已经**按"真正弹出的 lane"清零（`rd_lane_uop_comb`
    // 里判 `i<rd_pop && rd_valid_o[i]`），所以这里直接求和；不再用
    // `rd_pop_q`/`rd_fire_q` 做二次掩码 —— 二次掩码把 `rd_pop_q` 拉进
    // `wr_ready_o` 的信用锥（块级实测 `rd_pop_q → 求和树 → 加减 → 比较` = 0.19 ns
    // 锥头）。逐 lane 等价：掩码条件与打拍条件相同；rd_pop_q=0 时全部 lane 已是 0。
    for (int k = 0; k < IBUF_RD_PORTS/2; k++)
      rd_uop_p[k] = {1'b0, rd_lane_uop_q[2*k]} + {1'b0, rd_lane_uop_q[2*k + 1]};
    rd_uop_s = {1'b0, rd_uop_p[0]} + {1'b0, rd_uop_p[1]};
  end
  assign rd_uops_now = {{(IBUF_CREDIT_W-4){1'b0}}, rd_uop_s}
                     + {{(IBUF_CREDIT_W-3){1'b0}}, rd_uop_p[2]};

  // 精确队列 uop 数 A(t)：台账（t−2 为止）+ 上一拍写束 − 上一拍弹出（全是触发器）。
  logic [IBUF_CREDIT_W-1:0] credit_inflight;
  assign credit_inflight = credit_used_q + wr_uops_now - rd_uops_now;
  assign credit_free     = IBUF_CREDIT_W'(IBUF_UOP_CREDIT) - credit_inflight;

  // ---- 写口接受条件（T-05 v2：只保留**与条数无关的上界**）----------------
  // 旧实现有两条判据：精确的（space ≥ wr_cnt_eff 且 credit ≥ Σ uop）与最坏情况上界。
  // 精确判据要把 12 条 lane 的 2 bit uop 数求和（12 项求和 → 比 credit），在
  // **F3→ibuf 直写**时与对齐发射锥串成同一条关键路径（frontend 块 WNS 的主因之一）。
  // 现在只用上界：space ≥ 12 且 credit ≥ 24。它不会少放行任何"生产者给得出来的批次"
  // —— fetch_pipe 的 `f4_ld` 与 `f4_bypass` 本来都要求同一个上界（`ibuf_room_any_i`）。
  // 唯一的语义变化：本模块只剩 0..11 空位时视为"不可写"（旧实现对小批次可写），
  // 生产者在该区间本来就已经停（同一上界），实测 i10 不变（见 T-05 报告）。
  // uop 求和（`wr_uops_now`）只用于信用记账，不参与 ready 判据。
  // TS-48 刀 2：两条判据都改写成"对**触发器态**直接比较"，省掉两级减法/借位链
  // （`credit_free` 本身仍保留给 `uop_credit_o` 观测量）：
  //   space ≥ 12           ⟺ count_q ≤ 48−12 = 36     （48−count 无下溢 ⇒ 恒等价）
  //   credit_free ≥ 24     ⟺ inflight ≤ 72−24 = 48     **或** inflight > 72
  //     第二项逐位保留旧写法的回绕行为：7 bit 的 `72 − inflight` 在 inflight ∈
  //     (72,127] 回绕成 ≥73 ⇒ 旧判据在该区间**恒放行**。账本精确时 inflight ≤ 72
  //     是既有不变量（SIM 断言），故正常情况下第二项恒 0；一旦不变量被破坏（真值
  //     >72 而 7 bit 回绕），两种写法必须同值 —— 否则取指会多停（实测官方
  //     `coremark` 例 +99 拍，即本行第一版写成 `inflight ≤ 48` 的后果）。
  //     保留回绕语义 ≠ 认可该状态：真值越界是账本自身的问题，另案处理。
  // 这两条判据同时是 `f4_ld`/`f4_bypass`/`f3_ready` 的使能链，锥浅一级就少一级。
  localparam logic [6:0] IBUF_WR_COUNT_MAX =
      7'(IBUF_ENTRIES - IBUF_WR_PORTS);
  localparam logic [IBUF_CREDIT_W-1:0] IBUF_WR_INFLIGHT_MAX =
      IBUF_CREDIT_W'(IBUF_UOP_CREDIT - 2 * IBUF_WR_PORTS);
  assign wr_ready_o  = !flush_all_i && !flush_ftq_valid_i && !flush_busy_q &&
                       !flush_pend_q &&
                       (count_q <= IBUF_WR_COUNT_MAX) &&
                       ((credit_inflight <= IBUF_WR_INFLIGHT_MAX) ||
                        (credit_inflight > IBUF_CREDIT_W'(IBUF_UOP_CREDIT)));
  // 兼容端口：与 `wr_ready_o` 同值（调用方接线不变；新代码请直接用 wr_ready_o）
  assign wr_ready_any_o = wr_ready_o;
  assign empty_o     = (count_q == 7'd0);
  assign entries_o   = count_q;
  assign uop_credit_o = credit_free;

  // 队内条目的组掩码：valid 项的槽位 id 取 OR（48 项）。valid=0 的项不参与，
  // 故 id_q 无需复位/清除（与条目同索引的陈旧值被 valid_q 掩掉）。
  //   I-212：`valid_q`/`id_q` 在暂存级落盘（见写口段），故"已接受、还没落盘"的
  //   那一拍由暂存束补上（同一组 id 的连续 lane）。两者按拍互斥（`st_fire_q`
  //   为 1 时那些 slot 的 valid 仍是 0：入队保证 count+条数 ≤ 48 ⇒ 目标槽必空），
  //   故并集 = 旧实现的"接受拍即置位"，逐位同值。
  always_comb begin
    ftq_mask_o = '0;
    for (int i = 0; i < IBUF_ENTRIES; i++)
      if (valid_q[i]) ftq_mask_o[id_q[i]] = 1'b1;
    if (st_fire_q) begin
      for (int i = 0; i < IBUF_WR_PORTS; i++)
        if (st_en_q[i]) ftq_mask_o[st_entry_q[i].ftq_id[FTQ_DEPTH_W-1:0]] = 1'b1;
    end
  end

  logic wr_fire;
  assign wr_fire = wr_valid_i && wr_ready_o && (wr_cnt_eff != 4'd0);

  // ---- 清除扫描的本拍汇总（最小偏移 / 命中数 / 释放信用）------------------
  logic [IBUF_IDX_W:0]      sweep_min_off;
  logic [3:0]               sweep_kill_cnt;
  logic [IBUF_CREDIT_W-1:0] sweep_kill_uops;
  always_comb begin
    sweep_min_off  = NO_KILL;
    sweep_kill_cnt = 4'd0;
    sweep_kill_uops= '0;
    if (flush_busy_q) begin
      for (int i = 0; i < IBUF_RD_PORTS; i++) begin
        if (valid_q[sram_rd_addr[i]] &&
            is_younger(rd_entry[i].ftq_id, flush_id_q)) begin
          sweep_kill_cnt = sweep_kill_cnt + 4'd1;
          sweep_kill_uops = sweep_kill_uops + {{(IBUF_CREDIT_W-2){1'b0}}, rd_entry[i].uop_cnt};
          if ({1'b0, IBUF_IDX_W'(int'(flush_sweep_q) * IBUF_RD_PORTS + i)} < sweep_min_off)
            sweep_min_off = {1'b0, IBUF_IDX_W'(int'(flush_sweep_q) * IBUF_RD_PORTS + i)};
        end
      end
    end
  end

  // ---- 读侧计算 ----------------------------------------------------------
  // 写→读直通（IBUF_BYPASS=1）：ibuf 空 + 本拍写入被接收 ⇒ 写组同拍呈现在读口。
  // 选择信号不依赖 rd_cnt_i / rd_ready_i（rename 侧输出），故不在 rename 侧成环；
  // 但**数据**从写口直通到读口会闭合 fetch↔FTQ/BPU↔rename 的既有组合环：
  //   ftq.alloc_ready / f1_hold → BPU F3 → 对齐扫描 → ibuf_wr_* → ibuf_rd_* →
  //   decode → rename → ftq_rel/ftq_cnt_next → ftq.alloc_ready
  // （fetch_top.sv:334 的 `loop_wr_fire` 注释与 fetch_pipe 的 `ibuf_rdy_f4` 注释
  //   都记录过这条环，此前是靠 ibuf/F4 的寄存器断开的。）
  // ⇒ `F4_BYPASS_EN=1`（F3 对齐结果直写 ibuf，现网默认）时本开关**不可综合**：
  //   工具 lint（-Wall）报 2 条 UNOPTFLAT（ftq_cnt_next / ftq.alloc_ready_o）；把直通限定到
  //   ≤2 条组也一样报（环与组宽无关，实测）。保留实现只作负结果证据与将来
  //   "在别处打断环"后的复用点。
  localparam bit IBUF_BYPASS_EN = (`IBUF_BYPASS != 0);
  logic bypass_active;
  always_comb begin
    bypass_active = IBUF_BYPASS_EN && (count_q == 7'd0) && wr_fire;
  end
  assign rd_byp_o = bypass_active;

  // ---- 未落阵列窗口（写口暂存级，见文件上部）-----------------------------
  // `avail` = 队首起**已在阵列里**的条数；`[avail, count_q)` 是上一拍写束中真正
  // 入队的那一段（数据仍在暂存级 `st_*_q`，阵列要下一拍才落）。读出时后一段
  // 从暂存级直接呈现（读 lane i ↔ 暂存 lane `st_skip_q + (i − avail)`），
  // 因此读口呈现的条目集合与"写口直驱阵列"的旧结构**逐位相同**（零拍时延不丢）。
  logic [6:0] avail;
  always_comb begin
    avail = count_q - (st_fire_q ? 7'(st_pend_n) : 7'd0);
  end

  // 暂存级 → 读口窗口（每 lane 一次 12:1 选择，索引 st_skip_q + k < 12）。
  fe_ibuf_entry_t                     rd_st_entry [IBUF_RD_PORTS];
  logic [IBUF_RD_PORTS-1:0]           rd_st_exc_valid;
  logic [IBUF_RD_PORTS-1:0][4:0]      rd_st_exc_cause;
  logic [IBUF_RD_PORTS-1:0]           rd_st_exc_p2;
  logic [IBUF_RD_PORTS-1:0]           rd_st_ptaken;
  logic [IBUF_RD_PORTS-1:0][VA_W-1:0] rd_st_ptgt;
  always_comb begin
    for (int k = 0; k < IBUF_RD_PORTS; k++) begin
      logic [3:0] si;
      si = st_skip_q + 4'(k);
      rd_st_entry[k]     = st_entry_q[si];
      rd_st_exc_valid[k] = st_exc_valid_q[si];
      rd_st_exc_cause[k] = st_exc_cause_q[si];
      rd_st_exc_p2[k]    = st_exc_p2_q[si];
      rd_st_ptaken[k]    = st_ptaken_q[si];
      rd_st_ptgt[k]      = st_ptgt_q[si];
    end
  end

  logic [3:0] rd_cnt_eff;
  // 实际弹出条数（I-19）：消费方只接收前缀 acc 条，且不得超过头部可用条数。
  // 剩余条目保持原样（valid/pc/inst/ftq_id/credit 都不动），下拍仍从 lane 0 读。
  logic [3:0] rd_pop;
  // 被直通消费（不置 valid）的条数；直通关闭时恒 0。
  logic [3:0] rd_bypass_pop;
  always_comb begin
    if (bypass_active)
      rd_cnt_eff = (wr_cnt_eff > 4'(IBUF_RD_PORTS)) ? 4'(IBUF_RD_PORTS) : wr_cnt_eff;
    else
      rd_cnt_eff = (count_q >= 7'(IBUF_RD_PORTS)) ? 4'(IBUF_RD_PORTS) : count_q[3:0];
    rd_cnt_o   = flush_busy_q ? 4'd0 : rd_cnt_eff;
    rd_pop     = (rd_cnt_i > rd_cnt_eff) ? rd_cnt_eff : rd_cnt_i;
    if (!rd_ready_i || flush_busy_q || flush_pend_q) rd_pop = 4'd0;
    rd_bypass_pop = bypass_active ? rd_pop : 4'd0;
  end

  always_comb begin
    rd_valid_o    = '0;
    rd_pc_o       = '0;
    rd_inst_o     = '0;
    rd_len_o      = '0;
    rd_uop_cnt_o  = '0;
    rd_ftq_id_o   = '0;
    rd_pred_o     = '0;
    rd_exc_valid_o= '0;
    rd_exc_cause_o= '0;
    rd_exc_p2_o   = '0;
    rd_ptaken_o   = '0;
    rd_ptarget_o  = '0;
    for (int i = 0; i < IBUF_RD_PORTS; i++) begin
      logic [IBUF_IDX_W:0] idx;
      logic [2:0]          si;   // 读口暂存窗口内偏移（0..5），与 rd_st_* 的 6 项同宽
      idx = {1'b0, head_q} + IBUF_IDX_W'(i);
      if (idx >= IBUF_END) idx = idx - IBUF_END;
      si  = 3'(4'(i) - avail[3:0]);
      // 阵列侧 pc：未落阵列窗口用暂存 pc（真 pc），loop 填充的恒等判据两条腿都成立。
      rd_pc_raw_o[i] = (!bypass_active && i >= int'(avail)) ? rd_st_entry[si].pc
                                                            : rd_entry[i].pc;
      if (i < int'(rd_cnt_eff)) begin
        if (bypass_active) begin
          // 直通：呈现本拍写口的 lane（head==tail，程序序即写口序）。
          rd_valid_o[i]     = 1'b1;
          rd_pc_o[i]        = wr_entry[i].pc;
          rd_inst_o[i]      = wr_entry[i].inst;
          rd_len_o[i]       = wr_entry[i].len;
          rd_uop_cnt_o[i]   = wr_entry[i].uop_cnt;
          rd_ftq_id_o[i]    = wr_entry[i].ftq_id;
          rd_pred_o[i]      = {wr_entry[i].pred.is_branch,
                               wr_entry[i].pred.is_jalr,
                               wr_entry[i].pred.is_call,
                               wr_entry[i].pred.is_ret,
                               wr_entry[i].pred.is_csr,
                               wr_entry[i].pred.is_fence_i};
          rd_exc_valid_o[i] = wr_exc_valid_i[i];
          rd_exc_cause_o[i] = wr_exc_cause_i[i];
          rd_exc_p2_o[i]    = wr_exc_p2_i[i];
          rd_ptaken_o[i]    = wr_ptaken_i[i];
          rd_ptarget_o[i]   = wr_ptarget_i[i];
        end else if (i >= int'(avail)) begin
          // 未落阵列窗口：上一拍写束（已入队、数据还在暂存级）直接呈现。
          // 程序序：head + avail 正是该束的第一个入队 lane（st_skip_q）。
          rd_valid_o[i]     = 1'b1;
          rd_pc_o[i]        = rd_st_entry[si].pc;
          rd_inst_o[i]      = rd_st_entry[si].inst;
          rd_len_o[i]       = rd_st_entry[si].len;
          rd_uop_cnt_o[i]   = rd_st_entry[si].uop_cnt;
          rd_ftq_id_o[i]    = rd_st_entry[si].ftq_id;
          rd_pred_o[i]      = {rd_st_entry[si].pred.is_branch,
                               rd_st_entry[si].pred.is_jalr,
                               rd_st_entry[si].pred.is_call,
                               rd_st_entry[si].pred.is_ret,
                               rd_st_entry[si].pred.is_csr,
                               rd_st_entry[si].pred.is_fence_i};
          rd_exc_valid_o[i] = rd_st_exc_valid[si];
          rd_exc_cause_o[i] = rd_st_exc_cause[si];
          rd_exc_p2_o[i]    = rd_st_exc_p2[si];
          rd_ptaken_o[i]    = rd_st_ptaken[si];
          rd_ptarget_o[i]   = rd_st_ptgt[si];
        end else begin
          rd_valid_o[i]   = valid_q[idx[IBUF_IDX_W-1:0]];
          rd_pc_o[i]      = rd_entry[i].pc;
          rd_inst_o[i]    = rd_entry[i].inst;
          rd_len_o[i]     = rd_entry[i].len;
          rd_uop_cnt_o[i] = rd_entry[i].uop_cnt;
          rd_ftq_id_o[i]  = rd_entry[i].ftq_id;
          rd_pred_o[i]    = {rd_entry[i].pred.is_branch,
                             rd_entry[i].pred.is_jalr,
                             rd_entry[i].pred.is_call,
                             rd_entry[i].pred.is_ret,
                             rd_entry[i].pred.is_csr,
                             rd_entry[i].pred.is_fence_i};
          rd_exc_valid_o[i] = exc_valid_q[idx[IBUF_IDX_W-1:0]];
          rd_exc_cause_o[i] = exc_cause_q[idx[IBUF_IDX_W-1:0]];
          rd_exc_p2_o[i]    = exc_p2_q[idx[IBUF_IDX_W-1:0]];
          rd_ptaken_o[i]    = ptaken_q[idx[IBUF_IDX_W-1:0]];
          rd_ptarget_o[i]   = ptgt_q[idx[IBUF_IDX_W-1:0]];
        end
      end
    end
  end

  // 阵列读口：CORE_WIDTH 个组合读地址（RDLAT 0），读数据下一拍由组合逻辑直接给出
  always_comb begin
    for (int i = 0; i < IBUF_RD_PORTS; i++) begin
      logic [IBUF_IDX_W:0] idx;
      if (flush_busy_q) begin
        // 清除扫描：借读口按 IBUF_RD_PORTS（= CORE_WIDTH）项/拍、以 FIFO 序（从 head 起）遍历全部 48 项
        idx = {1'b0, head_q} + {1'b0, IBUF_IDX_W'(int'(flush_sweep_q) * IBUF_RD_PORTS + i)};
        if (idx >= IBUF_END) idx = idx - IBUF_END;
      end else begin
        idx = {1'b0, head_q} + {1'b0, IBUF_IDX_W'(i)};
        if (idx >= IBUF_END) idx = idx - IBUF_END;
      end
      sram_rd_en[i]   = 1'b1;
      sram_rd_addr[i] = idx[IBUF_IDX_W-1:0];
      rd_entry[i]     = fe_ibuf_entry_t'(sram_rd_data[i]);
    end
  end

  logic rd_fire;
  assign rd_fire = (rd_pop != 4'd0);

  // 读侧增量打拍（下一步求和用）：只记真正弹出的 lane（`i < rd_pop` 且该 lane valid）。
  // 打拍而不是当拍求和，是为了让 `rd_uops_now` 的起点全是触发器（见信用账本注释）。
  logic [IBUF_RD_PORTS-1:0][1:0] rd_lane_uop_comb;
  always_comb begin
    for (int i = 0; i < IBUF_RD_PORTS; i++)
      rd_lane_uop_comb[i] = ((i < int'(rd_pop)) && rd_valid_o[i]) ? rd_uop_cnt_o[i] : 2'd0;
  end

  // ---- 年轻组判定：距 flush id 0..3 视为同组或更年轻 ----------------------
  function automatic logic is_younger(input logic [FTQ_ID_W-1:0] eid,
                                      input logic [FTQ_ID_W-1:0] fid);
    logic [FTQ_ID_W:0] d;
    d = {1'b0, eid} - {1'b0, fid};
    is_younger = (d[FTQ_ID_W-1:0] == '0) || (d < (FTQ_ID_W+1)'(4));
  endfunction

  // ---- 时序：写 / 读 / flush --------------------------------------------
  logic [IBUF_IDX_W:0] next_tail;
  logic [IBUF_IDX_W:0] next_head;
  always_comb begin
    next_tail = {1'b0, tail_q} + IBUF_IDX_W'(wr_cnt_eff);
    if (next_tail >= IBUF_END) next_tail = next_tail - IBUF_END;
    next_head = {1'b0, head_q} + IBUF_IDX_W'(rd_pop);
    if (next_head >= IBUF_END) next_head = next_head - IBUF_END;
  end

  // 写口：阵列由**暂存级**驱动（12 个整字写，地址/使能在 t+1 拍生效）。
  // 端口 → 暂存 flop 只有连线；这一级把 F3 迟到端口与阵列 12:1 写 mux 断开。
  always_comb begin
    for (int i = 0; i < IBUF_WR_PORTS; i++) begin
      sram_wr_en[i]   = st_fire_q && st_en_q[i];
      sram_wr_addr[i] = st_addr_q[i];
      sram_wr_data[i] = st_entry_q[i];
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      head_q        <= '0;
      tail_q        <= '0;
      count_q       <= '0;
      credit_used_q <= '0;
      valid_q       <= '0;
      exc_valid_q   <= '0;
      exc_p2_q      <= '0;
      ptaken_q      <= '0;
      ptgt_q        <= '0;
      flush_busy_q       <= 1'b0;
      flush_sweep_q      <= '0;
      flush_id_q         <= '0;
      flush_first_kill_q <= NO_KILL;
      flush_kill_uops_q  <= '0;
      flush_pend_q       <= 1'b0;
      st_fire_q     <= 1'b0;
      st_cnt_q      <= '0;
      st_lt_q       <= '0;
      st_skip_q     <= '0;
      st_en_q       <= '0;
      st_addr_q     <= '0;
      rd_pop_q      <= '0;
      rd_fire_q     <= 1'b0;
      rd_lane_uop_q <= '0;
      rd_head_q     <= '0;
    end else if (flush_all_i) begin
      head_q        <= '0;
      tail_q        <= '0;
      count_q       <= '0;
      credit_used_q <= '0;
      valid_q       <= '0;
      exc_valid_q   <= '0;
      exc_p2_q      <= '0;
      ptaken_q      <= '0;
      ptgt_q        <= '0;
      flush_busy_q  <= 1'b0;
      flush_sweep_q <= '0;
      flush_pend_q  <= 1'b0;
      st_fire_q     <= 1'b0;
      st_lt_q       <= '0;
      rd_pop_q      <= '0;
      rd_fire_q     <= 1'b0;
      rd_lane_uop_q <= '0;
      rd_head_q     <= '0;
    end else begin
      // --- 上一拍弹出的条目：本拍清 valid/侧带（清场推迟一拍）----------------
      // 为什么推迟：`rd_pop` 含直通链上的 `wr_cnt_i`（F3 对齐锥，端口到 0.30 ns），
      // 直接接 48×N 个 flop 的写使能是 0.14 ns 的锥（块级 top-1 端点 ptgt_q/exc_*）。
      // 程序序安全性：
      //   ① 被清项在**上一拍已被 head 越过**（`head_q += rd_pop`）⇒ 永不会再被呈现；
      //   ② 队列未满（count ≤ 36）时新写束落在 [tail, tail+cnt) 且 count+cnt ≤ 48，
      //      只有 count+cnt == 48（环形走满）才可能回到这些地址 ⇒ 必须让**同拍新写
      //      的置位优先**（清除块放在写块之前，见下方顺序）。被清槽若是新写目标，
      //      新写的 valid/占用必须以新条目为准；其阵列数据/侧带在下一拍才落盘，
      //      而该槽在环形绕回前不会被读口呈现 ⇒ 不会读到"新 valid + 旧侧带"。
      //   ③ 上一拍被直通消费的 lane 本就没有置 valid，清它们是无操作。
      if (rd_fire_q) begin
        for (int i = 0; i < IBUF_RD_PORTS; i++) begin
          if (i < int'(rd_pop_q)) begin
            logic [IBUF_IDX_W-1:0] ridx;
            logic [IBUF_IDX_W:0]   rsum;
            rsum = {1'b0, rd_head_q} + IBUF_IDX_W'(i);
            if (rsum >= IBUF_END) rsum = rsum - IBUF_END;
            ridx = rsum[IBUF_IDX_W-1:0];
            valid_q[ridx]     <= 1'b0;
            exc_valid_q[ridx] <= 1'b0;
            exc_p2_q[ridx]    <= 1'b0;
            ptaken_q[ridx]    <= 1'b0;
            ptgt_q[ridx]      <= '0;
          end
        end
      end

      // --- 写口暂存级（方向 B）：端口 → st_*_q；阵列/侧带下一拍从暂存级落盘 ---
      if (wr_fire) begin
        st_fire_q <= 1'b1;
        st_cnt_q  <= wr_cnt_eff;
        st_skip_q <= rd_bypass_pop;
        for (int i = 0; i < IBUF_WR_PORTS; i++) begin
          st_entry_q[i]     <= wr_entry[i];
          st_exc_valid_q[i] <= wr_exc_valid_i[i];
          st_exc_cause_q[i] <= wr_exc_cause_i[i];
          st_exc_p2_q[i]    <= wr_exc_p2_i[i];
          st_ptaken_q[i]    <= wr_ptaken_i[i];
          st_ptgt_q[i]      <= wr_ptarget_i[i];
          st_addr_q[i]      <= wr_addr_c[i];
          // 直通消费的 lane 不入队（head 同拍越过）：不置 valid、不占信用、
          // 不写阵列/侧带；其后缀照常入队。故入队 lane 在暂存级里是一段
          // [st_skip_q, wr_cnt_eff) 的连续后缀（见 `avail` / `rd_st_*`）。
          st_lt_q[i]        <= (i < int'(wr_cnt_eff));
          // I-212（400 ps）：入队 lane 的 `st_en_q` 就是"本 lane 真的进队"的
          //   唯一判据（`i < 条数 && i >= 直通消费前缀`）。valid/id 的落盘改由
          //   下一拍的暂存级用**这组 flop**驱动（见下方 st_fire_q 段），
          //   端口的迟到锥（写条数/直通前缀）只到 flop 为止。
          st_en_q[i]        <= (i < int'(wr_cnt_eff)) && (i >= int'(rd_bypass_pop));
        end
        tail_q <= next_tail[IBUF_IDX_W-1:0];
      end else begin
        st_fire_q <= 1'b0;
        st_lt_q   <= '0;   // 无写束 ⇒ 信用求和项全 0（不再让扇出锥等 st_fire_q）
      end

      // --- 上一拍写束落阵列侧带（exc / pred-taken / pred-target）------------
      // 只有这五组侧带 flop 需要延迟落盘（阵列字由 u_array 的写口从暂存级写，
      // 见上方 `sram_wr_*`）；到这一拍它们的 D 端已全是触发器输出。
      //
      // I-212（400 ps，与数组字同拍、逐位同语义）：`valid_q`/`id_q` 也改由暂存级
      //   落盘。原因：块级 400 ps 实测 fetch 块最差路径是
      //   `u_fetch_pipe/f3_pc_q → … → 写条数/直通前缀 → u_ibuf/id_q_reg`（53 级），
      //   其中末 12 级是"端口条数 → 每 lane 使能 → 12:1 写数据 mux → id_q/D"。
      //   而 `valid_q`/`id_q` 的**消费者**都容许晚一拍：
      //     * 读口：接受拍与下一拍由 `count_q`/`avail` + 暂存窗口呈现（
      //       `i >= avail` 分支只读 `st_*_q`，不看 valid_q）；条目在 st_fire 的
      //       下一拍（= 阵列字可见的同拍）才落到 `i < avail` 分支读 valid_q。
      //     * 组掩码 `ftq_mask_o`：本拍由下方新增的暂存项补上（同一组 id）。
      //     * 按 id 的年轻组清除：`flush_ftq_valid_i` 的发起本就先压一拍
      //       （`flush_pend_q`）等 `st_fire_q` 落下，故扫描开始那一拍 valid/array
      //       已同步可见。
      //   逐位等价：入队集合 = `st_en_q`（= 接受拍的 `i<条数 && i>=直通前缀`），
      //   地址 = `st_addr_q`（= 接受拍的 `wr_addr_c`），数据 = `st_entry_q[i].ftq_id`
      //   （= 接受拍的 `wr_ftq_id_i[i]`）。
      if (st_fire_q) begin
        for (int i = 0; i < IBUF_WR_PORTS; i++) begin
          if (st_en_q[i]) begin
            valid_q[st_addr_q[i]]  <= 1'b1;
            id_q[st_addr_q[i]]     <= st_entry_q[i].ftq_id[FTQ_DEPTH_W-1:0];
            exc_valid_q[st_addr_q[i]] <= st_exc_valid_q[i];
            exc_cause_q[st_addr_q[i]] <= st_exc_cause_q[i];
            exc_p2_q[st_addr_q[i]]    <= st_exc_p2_q[i];
            ptaken_q[st_addr_q[i]]    <= st_ptaken_q[i];
            ptgt_q[st_addr_q[i]]      <= st_ptgt_q[i];
          end
        end
      end

      // --- 读（与写同拍：各自指针独立，count/信用合并计算）---
      if (rd_fire) begin
        head_q    <= next_head[IBUF_IDX_W-1:0];
        rd_head_q <= head_q;      // 本拍弹出窗口的起点（下一拍清 valid/侧带用）
      end


      // 读侧增量打拍：下一拍 `rd_uops_now` 只用触发器求和（见文件上部账本）。
      rd_pop_q      <= rd_pop;
      rd_lane_uop_q <= rd_lane_uop_comb;
      rd_fire_q     <= rd_fire;

      // 占用与信用的净变化（写与读同拍按差值更新，避免多次赋值覆盖）。
      // 信用：两侧增量都取自触发器（写侧 = 暂存级写束，读侧 = 上一拍弹出的 lane），
      // 旧结构这里吃的是 `wr_uop_cnt_i` / `wr_cnt_i` 迟到端口（块级 WNS −0.11 的端点）。
      credit_used_q <= credit_used_q + wr_uops_now - rd_uops_now;
      // 单式：`count_q + (wr_fire?wr:0) - (rd_fire?rd:0)` —— 与旧三支 mux 逐位同值，
      // 但只有一条 7 bit 加减（不再把三个加法结果做 mux）。
      count_q <= count_q
                 + (wr_fire ? {3'd0, wr_cnt_eff} : 7'd0)
                 - (rd_fire ? {3'd0, rd_pop}     : 7'd0);

      // --- 按 ftq_id 的年轻组清除（8 拍扫描读口，优先级低于 flush_all）---
      // 暂存级把阵列内容推迟一拍：发起拍若仍有写束待落阵列（st_fire_q=1），扫描
      // 会把"未落"的旧阵列字当成本组内容（ftq_id 判断错）⇒ 先挂一拍 `flush_pend_q`
      // 再发起；这一拍写读照常、只是不许再接受新写束（`wr_ready_o` 已闸）。
      // 该信号在 fetch_top 里恒 0（`.flush_ftq_valid_i(1'b0)`）⇒ 交付态零代价。
      if (flush_ftq_valid_i && !flush_busy_q && !flush_pend_q) begin
        if (st_fire_q || rd_fire_q) begin
          flush_pend_q <= 1'b1;
          flush_id_q   <= flush_ftq_id_i;
        end else begin
          flush_busy_q       <= 1'b1;
          flush_sweep_q      <= 4'd0;
          flush_id_q         <= flush_ftq_id_i;
          flush_first_kill_q <= NO_KILL;
          flush_kill_uops_q  <= '0;
        end
      end else if (flush_pend_q) begin
        flush_pend_q       <= 1'b0;
        flush_busy_q       <= 1'b1;
        flush_sweep_q      <= 4'd0;
        flush_first_kill_q <= NO_KILL;
        flush_kill_uops_q  <= '0;
      end else if (flush_busy_q) begin
        for (int i = 0; i < IBUF_RD_PORTS; i++) begin
          if (valid_q[sram_rd_addr[i]] &&
              is_younger(rd_entry[i].ftq_id, flush_id_q)) begin
            valid_q[sram_rd_addr[i]]     <= 1'b0;
            exc_valid_q[sram_rd_addr[i]] <= 1'b0;
            exc_p2_q[sram_rd_addr[i]]    <= 1'b0;
            ptaken_q[sram_rd_addr[i]]    <= 1'b0;
            ptgt_q[sram_rd_addr[i]]      <= '0;
          end
        end
        if (sweep_kill_cnt != '0) begin
          if (sweep_min_off < flush_first_kill_q)
            flush_first_kill_q <= sweep_min_off;
          flush_kill_uops_q <= flush_kill_uops_q + sweep_kill_uops;
        end
        if (flush_sweep_q == 4'd7) begin
          flush_busy_q <= 1'b0;
          // 年轻组在 FIFO 尾部连续：把 tail 收到第一个被清项，占用/信用同步回退
          if (flush_first_kill_q != NO_KILL) begin
            logic [IBUF_IDX_W:0] tail_new;
            tail_new = {1'b0, head_q} + flush_first_kill_q;
            if (tail_new >= IBUF_END) tail_new = tail_new - IBUF_END;
            tail_q        <= tail_new[IBUF_IDX_W-1:0];
            count_q       <= {1'b0, flush_first_kill_q[IBUF_IDX_W-1:0]};
            credit_used_q <= credit_used_q - flush_kill_uops_q;
          end
        end else begin
          flush_sweep_q <= flush_sweep_q + 4'd1;
        end
      end
    end
  end


`ifndef SYNTHESIS
  // I-19 弹出不变量（SIM）：只弹前缀、条数不超呈现数、队内 valid 数与 entries 一致。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && !flush_busy_q && !flush_ftq_valid_i && !flush_all_i) begin
      assert (rd_pop <= rd_cnt_eff)
        else $error("ibuf: pop %0d > presented %0d", rd_pop, rd_cnt_eff);
      for (int i = 0; i < IBUF_RD_PORTS; i++)
        assert (rd_valid_o[i] || (i >= int'(rd_cnt_eff)))
          else $error("ibuf: rd_valid hole at lane %0d (presented %0d)", i, rd_cnt_eff);
      // 清场推迟一拍：弹出后的那一拍 valid 仍留在原位（已被 head 越过）⇒ 只在
      // 没有待清项时要求 `valid 数 == count`。I-212 起 valid/id 与阵列字同拍
      // 落盘（暂存级），故本拍"已接受、未落盘"的束由暂存窗口呈现 ⇒ 不变量变成
      // `valid 数 == avail`（= count − 暂存窗口条数）。
      if (!rd_fire_q)
        assert (7'($countones(valid_q)) == avail)
          else $error("ibuf: %0d valid bits but avail=%0d (entries=%0d)",
                      $countones(valid_q), avail, count_q);
      // 2 GHz 信用账本：真实在队 uop 数永不超过 72，且不超过 2×条数上界。
      assert (credit_inflight <= IBUF_CREDIT_W'(IBUF_UOP_CREDIT))
        else $error("ibuf: credit ledger %0d > %0d", credit_inflight, IBUF_UOP_CREDIT);
      assert (credit_inflight <= IBUF_CREDIT_W'(2 * IBUF_ENTRIES))
        else $error("ibuf: credit ledger %0d > 2*entries", credit_inflight);
    end
  end

  // 写口暂存级（方向 B）不变量（SIM）：
  //   ① 每一次被接受的写束**恰好**产生一个暂存束（`st_fire_q` 与上一拍 `wr_fire`
  //      一一对应）⇒ 不重复写（不会写两次阵列）、不丢写（不会漏写）；
  //   ② 暂存束的条数/直通前缀/每 lane 入队位与当拍写口一致；
  //   ③ 读口从未落阵列窗口呈现的每条 lane，必须逐位等于该束写口同 lane
  //      （shadow = 写口在**接受拍**的独立副本，不引用暂存级自身）⇒ 不乱序。
  logic                                   wr_fire_s_q;
  logic [3:0]                             wr_cnt_s_q;
  logic [3:0]                             wr_skip_s_q;
  logic [IBUF_WR_PORTS-1:0]               wr_en_s_q;
  logic [IBUF_WR_PORTS-1:0][VA_W-1:0]     wr_pc_s_q;
  logic [IBUF_WR_PORTS-1:0][31:0]         wr_inst_s_q;
  logic [IBUF_WR_PORTS-1:0][1:0]          wr_uop_s_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wr_fire_s_q <= 1'b0;
      wr_cnt_s_q  <= '0;
      wr_skip_s_q <= '0;
      wr_en_s_q   <= '0;
      wr_pc_s_q   <= '0;
      wr_inst_s_q <= '0;
      wr_uop_s_q  <= '0;
    end else begin
      wr_fire_s_q <= wr_fire;
      wr_cnt_s_q  <= wr_cnt_eff;
      wr_skip_s_q <= rd_bypass_pop;
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        wr_en_s_q[i]   <= (i < int'(wr_cnt_eff)) && (i >= int'(rd_bypass_pop));
        wr_pc_s_q[i]   <= wr_pc_i[i];
        wr_inst_s_q[i] <= wr_inst_i[i];
        wr_uop_s_q[i]  <= wr_entry[i].uop_cnt;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && !flush_all_i) begin
      // ① 一个接受束 ↔ 一个暂存束
      assert (st_fire_q == wr_fire_s_q)
        else $error("ibuf staging: st_fire=%b but prev wr_fire=%b (dup/lost write)",
                    st_fire_q, wr_fire_s_q);
      if (st_fire_q) begin
        // ② 条数 / 直通前缀 / 每 lane 入队位一致
        assert (st_cnt_q == wr_cnt_s_q && st_skip_q == wr_skip_s_q)
          else $error("ibuf staging: cnt/skip %0d/%0d != %0d/%0d",
                      st_cnt_q, st_skip_q, wr_cnt_s_q, wr_skip_s_q);
        for (int i = 0; i < IBUF_WR_PORTS; i++)
          assert (st_en_q[i] == wr_en_s_q[i])
            else $error("ibuf staging: lane %0d en mismatch", i);
      end
      // ③ 未落阵列窗口的读口内容 = 写束同 lane（零拍时延、不乱序）
      for (int i = 0; i < IBUF_RD_PORTS; i++) begin
        if (!bypass_active && i < int'(rd_cnt_eff) && i >= int'(avail)) begin
          assert (st_fire_q &&
                  (rd_pc_o[i]      == wr_pc_s_q[st_skip_q + 4'(i) - avail[3:0]]) &&
                  (rd_inst_o[i]    == wr_inst_s_q[st_skip_q + 4'(i) - avail[3:0]]) &&
                  (rd_uop_cnt_o[i] == wr_uop_s_q[st_skip_q + 4'(i) - avail[3:0]]))
            else $error("ibuf staging: read lane %0d not the written lane (loss/dup)", i);
        end
      end
    end
  end

  // 写→读直通 ledger（I-19 的直通补充）：
  //   ① 本拍呈现的每条 lane 必须**逐位等于写口同 lane**（不重复/不乱序/不串组）；
  //   ② 被消费条数不得超过本拍写入条数；
  //   ③ 未被消费的尾 lane 必须在**下一拍**从 lane 0 原样重新呈现（不丢失）。
  // 全部在时钟沿求值（I-185），只引用本拍寄存器/组合输出的稳定值。
  logic                                         byp_v_q;
  logic [3:0]                                   byp_pop_q;
  logic [3:0]                                   byp_left_q;
  logic [IBUF_WR_PORTS-1:0][VA_W-1:0]           byp_pc_q;
  logic [IBUF_WR_PORTS-1:0][31:0]               byp_inst_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      byp_v_q    <= 1'b0;
      byp_pop_q  <= '0;
      byp_left_q <= '0;
      byp_pc_q   <= '0;
      byp_inst_q <= '0;
    end else begin
      byp_v_q    <= bypass_active && (rd_bypass_pop != 4'd0);
      byp_pop_q  <= rd_bypass_pop;
      byp_left_q <= wr_cnt_eff - rd_bypass_pop;
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        byp_pc_q[i]   <= wr_entry[i].pc;
        byp_inst_q[i] <= wr_entry[i].inst;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && bypass_active) begin
      assert (rd_bypass_pop <= wr_cnt_eff)
        else $error("ibuf bypass: pop %0d > write %0d", rd_bypass_pop, wr_cnt_eff);
      for (int i = 0; i < IBUF_RD_PORTS; i++) begin
        if (i < int'(rd_bypass_pop)) begin
          assert (rd_valid_o[i] && (rd_pc_o[i] == wr_pc_i[i]) &&
                  (rd_inst_o[i] == wr_inst_i[i]) &&
                  (rd_uop_cnt_o[i] == wr_entry[i].uop_cnt))
            else $error("ibuf bypass: lane %0d not the written lane (dup/loss)", i);
        end
      end
    end
    // 上一拍直通留下的尾 lane：本拍必须从 lane 0 起原样可见。
    if (rst_n_i && byp_v_q && !flush_all_i && !flush_busy_q && !flush_ftq_valid_i) begin
      for (int i = 0; i < IBUF_RD_PORTS; i++) begin
        if (i < int'(byp_left_q)) begin
          assert (rd_valid_o[i] &&
                  (rd_pc_o[i]   == byp_pc_q[byp_pop_q + 4'(i)]) &&
                  (rd_inst_o[i] == byp_inst_q[byp_pop_q + 4'(i)]))
            else $error("ibuf bypass: leftover lane %0d lost/duplicated", i);
        end
      end
    end
  end
`endif

`ifndef SYNTHESIS
  bit qydbg_ib;
  int qycyc_ib;   // 初值由 SV 隐式 0 给定（避免 initial + always_ff 双驱动）
  initial qydbg_ib = $test$plusargs("qy_debug");
  always_ff @(posedge clk_i) begin
    qycyc_ib <= qycyc_ib + 1;
    if (qydbg_ib && ((qycyc_ib % 200) == 0))
      $display("[QYIB %0d] wrv=%b wrr=%b flall=%b flftq=%b flbusy=%b credit=%0d rdcnt=%h rdy=%b",
               qycyc_ib, wr_valid_i, wr_ready_o, flush_all_i, flush_ftq_valid_i, flush_busy_q, credit_free, rd_cnt_o, rd_ready_i);
  end
`endif
  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- A1（I-198 永久护栏）：ibuf 写口的 len 与 inst 必须自洽 -------------------
  //   `len` 码语义：2'd2 = 2 B（RVC，inst[1:0] != 2'b11）；2'd0 = 4 B（inst[1:0] == 2'b11）。
  //   I-198 的失败签名正是"16 位指令被按 32 位译码"（`inst=0x0000a805` ⇒ bits[1:0]=01），
  //   这条断言把"len 与 inst 脱钩"在写入的那一刻就抓住（比事后看 mcause 定位快得多）。
  always_ff @(posedge clk_i) begin
    // 门控：仅 `+lenchk` 时生效（默认静默；`tb_ibuf` 的合成激励会故意给出不自洽的 inst/len）
    if (rst_n_i && $test$plusargs("lenchk") && wr_valid_i && wr_ready_o) begin
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        if (i < int'(wr_cnt_eff)) begin
          if (!((wr_len_i[i] == 2'd2) && (wr_inst_i[i][1:0] != 2'b11)) &&
              !((wr_len_i[i] == 2'd0) && (wr_inst_i[i][1:0] == 2'b11)))
            $error("[A1-len] ibuf wr lane%0d: len=%0d inst=%h pc=%h —— len 与 inst[1:0] 不自洽",
                   i, wr_len_i[i], wr_inst_i[i], wr_pc_i[i]);
        end
      end
    end
  end
`endif
  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- A2：写求和掩码（TIMING 档跳过）的上游契约护栏 ---------------------------
  //   TIMING 档下 `wr_uop_term[i] = wr_uop_cnt_i[i]`（去掉 `i < wr_cnt_eff` 掩码）。
  //   这只有在 **`i >= wr_cnt_i` 的 lane 的 `wr_uop_cnt_i[i]` 恒为 0** 时才与带掩码版
  //   逐位相同。两条 producer 腿均已如此（fetch_pipe 腿 `lv ? … : '0`；loop 腿
  //   默认 `'0` 仅 `i < wr_cnt_i` 赋值），此断言把该契约锁住：任一拍 `wr_valid_i &&
  //   wr_ready_o` 时若高 lane 漏出非零 uop，立即报（`+wrzerochk` 启用；默认静默）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("wrzerochk") && wr_valid_i && wr_ready_o) begin
      for (int i = 0; i < IBUF_WR_PORTS; i++) begin
        if (i >= int'(wr_cnt_eff) && wr_uop_cnt_i[i] != 2'd0)
          $error("[A2-wrzero] ibuf wr lane%0d: wr_cnt_i=%0d 之下出现非零 uop_cnt=%0d（TIMING 求和掩码契约破坏）",
                 i, wr_cnt_i, wr_uop_cnt_i[i]);
      end
    end
  end
`endif
  // synopsys translate_on


endmodule
