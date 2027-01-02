// openpif_lq.sv — 128 项 load queue（memory.md §3、§7 replay 队列）
// 职责：按 dispatch 顺序分配 load 项；维护 replay/阻塞目标；释放条件
//   completed && committed && !replay_pend；重发选最老项（序号优先）。
// 时钟/复位：单时钟 clk_i，异步置位/同步释放 rst_n_i；控制位全 flop。
// 阵列/读流水（openpif_sram_lq，RDLAT=1）：SRAM 只放分配快照 payload（2 写口
//   全给分配）；valid/completed/committed/replay_*/wait_*/lr_q/fp_q/seqq_q/robt_q
//   全走 flop 影子。T 拍组合选 rpl_sel_idx 并寄存，T+1 拍与 rd_data_o 同出
//   （replay 请求晚 1 拍，其它接口拍位不变）；不做写数据旁路（避免组合环）。
// 关键不变量：
//   I-1 alloc_idx_i 由 dispatch/rename 给出；alloc_ready_o 仅报 !vld_q；
//   I-1b free_count_o/count_o 为次态信用；flush 拍保守忽略当拍 fl_n（下一拍
//       由精确 count_q 恢复，free_vec_o 当拍仍含 flush 精确）；非 flush 拍精确；
//   I-2 可重发项 = replay_pend && !waiting && !completed；waiting 由 st_ack/
//       fill_done 清；I-3 replay_cnt 饱和 3，再置 replay ⇒ replay_blk=1；
//   I-4 释放 = completed && committed && !replay_pend；flush 按 rob_tag 清年轻项
//       （优先于同拍其它更新）；I-5 SRAM payload 只分配时写一次；
//   I-6 SRAM 无 all_o，扫描/tag 比较全走 flop 影子（seqq_q/robt_q/有效位）；
//       SIM 白盒断言经 u_mem.mem[i] 后门；I-7 读口选 T 拍 rpl_sel_idx，T+1 输出；
//   I-8 老化扫描用 seqq_q 影子；I-9 屏障排空用 bar_ok_o（I-141），等 fill_done
//       的项不豁免；blk_o 只阻塞 new-issue，不阻塞 replay 与已发访问。
// @spec-ref spec/design/microarch/memory.md §3（LSQ 字段/流程）、§7（replay 表）
// @spec-ref spec/design/microarch/interface.md §5（flush 优先级）
// @spec-ref rtl/mem/openpif_sram_lq.sv（端口/位图来源，勿手改）
// @agent-caution blk_o 只阻塞 new-issue，不得阻塞 replay 重发与已发出访问，
//   否则会在"replay 目标永不达成"时死锁。

module openpif_lq
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic                  clk_i,
    input  logic                  rst_n_i,
    // 分配（I1）
    input  logic [1:0]            alloc_valid_i,
    output logic [1:0]            alloc_ready_o,
    input  logic [1:0][ROB_W-1:0] alloc_rob_tag_i,
    input  logic [1:0][SEQ_W-1:0] alloc_seq_i,
    input  logic [1:0][VA_W-1:0]  alloc_pc_i,
    input  logic [1:0][VA_W-1:0]  alloc_va_i,
    input  logic [1:0][PA_W-1:0]  alloc_pa_i,
    input  logic [1:0][1:0]       alloc_size_i,
    input  logic [1:0]            alloc_uns_i,
    input  logic [1:0]            alloc_nc_i,
    input  logic [1:0]            alloc_mmio_i,
    input  logic [1:0]            alloc_lr_i,
    input  logic [1:0]            alloc_fp_i,
    // 目的 preg 影子（161 bit payload 已满，与 LR/FP 同口径走 flop；replay 重发
    // 必须能还原目的 preg，否则 M1 写回无从写 PRF）
    input  logic [1:0][PREG_W-1:0] alloc_dst_preg_i,
    // I-110：第二目的 preg（`th.ldd` 的 rd2）；0 = 单目的。重发组装 op 时用。
    input  logic [1:0][PREG_W-1:0] alloc_dst_preg2_i,
    // I-131：MemIdx IA/IB 基址回写信息 `{en, ia, inc[7:0]}`（10 bit）。
    //   重发时要用它重建「新基址」：IB 的新基址 = LQ 里存的**访问地址**、
    //   IA 的新基址 = 访问地址 + inc。
    input  logic [1:0][9:0]       alloc_upd_i,
    // dispatch 分配的 LQ 索引（rename 是 LSQ 分配者；LSU 只按索引落位，
    // `alloc_ready_o` 报告该索引当拍是否真的空闲）
    input  logic [1:0][LQ_W-1:0]  alloc_idx_i,
    // 完成（M1 写回 / 异常 / nc 完成）
    input  logic [1:0]            comp_valid_i,
    input  logic [1:0][LQ_W-1:0]  comp_idx_i,
    // 退休（ROB 广播 load 退休 tag）
    input  logic                  cmt_valid_i,
    input  logic [ROB_W-1:0]      cmt_rob_tag_i,
    // replay 置位（2 lane 可同拍各置一个）
    // I-110：重发请求口 2 → 3。第 3 口只给"成对 load 的第一笔在 nc 通路上完成"
    // 用（ncwb 发射与 M1 的重发可以同拍发生，不能挤掉任何一方）。
    input  logic [2:0]            rpl_set_valid_i,
    input  logic [2:0][LQ_W-1:0]  rpl_set_idx_i,
    input  logic [2:0]            rpl_set_wait_mshr_i,
    input  logic [2:0][3:0]       rpl_set_wait_id_i,
    input  logic [2:0][SQ_W-1:0]  rpl_set_wait_sq_i,
    // 等待目标已消失（SQ 项在其 wb_ack 之后才被登记，事件已成过去）：本拍不置 waiting，
    //   只置 replay_pend ⇒ 下一拍立刻重发重新判定（否则永远等一个不会再来的事件）。
    input  logic [2:0]            rpl_set_nowait_i,
    // replay 目标达成广播
    input  logic                  st_ack_valid_i,
    input  logic [SQ_W-1:0]       st_ack_idx_i,
    input  logic                  fill_done_valid_i,
    input  logic [3:0]            fill_done_id_i,
    // replay 重发
    input  logic                  rpl_disp_valid_i,
    input  logic [LQ_W-1:0]       rpl_disp_idx_i,
    output logic                  rpl_req_valid_o,
    output logic [LQ_W-1:0]       rpl_req_idx_o,
    output logic                  blk_o,
    // 读口（replay 重发取字段）：与 rpl_req_valid_o/rpl_req_idx_o 同拍、同源（1 拍流水）
    output openpif_lsu_pkg::lsu_lq_entry_t rd_entry_o,
    output logic                  rd_is_lr_o,   // 该 load 是否为 LR（重发后仍需置 reservation）
    output logic                  rd_is_fp_o,   // 该 load 是否为 FP load（重发保持 is_fp）
    output logic [PREG_W-1:0]     rd_dst_preg_o, // 该 load 的目的 preg（重发组装 op 用）
    output logic [PREG_W-1:0]     rd_dst_preg2_o,// 该 load 的第二目的 preg（I-110）
    output logic [9:0]            rd_upd_o,      // 基址回写信息 `{en, ia, inc}`（I-131）
    // flush
    input  logic                  flush_valid_i,
    input  logic [ROB_W-1:0]      flush_tag_i,
    // ---- 屏障（fence/fence.i/SYNC/CMO）感知的排空判据（I-141）---------------
    //   `bar_pending_i`：LSU 里有一个屏障正在等排空；`sq_drained_i`：已退休 store
    //   全部写回且写口无在途（top 的 `sq_bar_ok`）。两者同时为 1 时，SQ 里剩下的
    //   每一项都**未退休**，因此"等某个 store 写回"的重放项，其目标必然要等屏障
    //   先退休才可能 drain —— 屏障依赖它就是自环（详见 `bar_ok_o`）。
    input  logic                  bar_pending_i,
    input  logic                  sq_drained_i,
    // 状态
    output logic                  all_done_o,   // 无"未完成"的 load（AMO rl 等强判据）
    // 屏障可以放行的 load 侧判据：`all_done_o` 减去"屏障自环项"（I-141）。见下方
    //   `bar_exempt` 的推导。屏障完成必须用它，不能用 `all_done_o`。
    output logic                  bar_ok_o,
    output logic [LQ_W:0]         count_o,
    // 队列余量（给 rename/dispatch 的信用）：已含本拍分配与释放的次态效果，
    // 即"下一拍可用的 LQ 项数"，因此本拍分配的项不会显示为 free。
    output logic [LQ_W:0]             free_count_o,
    output logic [LQ_ENTRIES-1:0]     free_vec_o,   // 1 = 该项下一拍可分配
    // **当前**有效位（不是次态）：LSU 流水用它做"槽已死 ⇒ in-flight op 必须杀"的
    // 原子判据。flush 用 tag 比较、流水用 op 的 tag 比较，两者在索引复用/世代
    // 不一致时会分叉（实测：槽被清、下一拍 E2/M1 的 op 仍正常完成 → complete idx
    // not allocated）。以 LQ 槽的有效性为唯一权威，流水跟随它。
    output logic [LQ_ENTRIES-1:0]     vld_vec_o,
    // **本拍** 被 flush 清掉的槽（与 `vld_vec_o` 一起构成流水的原子判据：flush 拍
    // 就要杀掉占用该槽的 in-flight op，而不是等下一拍槽变无效）。
    output logic [LQ_ENTRIES-1:0]     fl_vec_o,
    // ---- 属主（代）检查（I-98 假活）--------------------------------------
    //   给定 {idx, tag}：该槽**当前**属主的 rob_tag 是否就是给定 tag。
    //   用途：槽被 flush 后可能立即被新一代 load 复用，此时 `vld_vec_o[idx]=1`
    //   但槽里已经是别人的项；在飞/保持的旧 op 若照旧完成，就会把完成打到新项上
    //   并用旧代的 `dst_preg` 写 PRF（hello_world 实测：ncwb 保持项 tag=190 迟到
    //   播出 preg=261，属主已是另一条指令 ⇒ STALE-READ）。端口不复用 `vld_vec_o`
    //   是故意的：它把 128 项 tag 视图留在 LQ 内部（只 3 个 8 bit 选择器），
    //   不把 1 Kb 的 tag 总线拉到 top。
    input  logic [2:0]                own_chk_valid_i,
    input  logic [2:0][LQ_W-1:0]      own_chk_idx_i,
    input  logic [2:0][ROB_W-1:0]     own_chk_tag_i,
    output logic [2:0]                own_chk_ok_o
);


  localparam int ENT = LQ_ENTRIES;

  // ---------------------------------------------------------------------
  // 阵列（rtl/mem 生成的同步宏模型；位图 = lsu_lq_entry_t 的打包顺序）。宽度用 $bits
  // 从结构体派生，避免与 `rtl/mem/openpif_sram_lq` 的行宽（现在 167 = I-172 的 SEQ_W=16）漂移。
  // ---------------------------------------------------------------------
  logic [1:0]            mem_rd_en;
  logic [1:0][6:0]       mem_rd_addr;
  logic [1:0][$bits(lsu_lq_entry_t)-1:0]     mem_rd_data;
  logic [1:0]            mem_wr_en;
  logic [1:0][6:0]       mem_wr_addr;
  logic [1:0][$bits(lsu_lq_entry_t)-1:0]     mem_wr_data;
  logic [ENT-1:0]        alloc_oh[2];  // 分配 one-hot（见下）

  openpif_sram_lq u_mem (
      .clk_i     (clk_i),
      .rd_en_i   (mem_rd_en),
      .rd_addr_i (mem_rd_addr),
      .rd_data_o (mem_rd_data),
      .wr_en_i   (mem_wr_en),
      .wr_addr_i (mem_wr_addr),
      .wr_data_i (mem_wr_data)
  );

  // ---------------------------------------------------------------------
  // 活跃位影子（flop）：SRAM 里只有分配快照，控制位不进阵列
  // ---------------------------------------------------------------------
  logic [ENT-1:0]           vld_q;
  logic [ENT-1:0]           cmpl_q;
  logic [ENT-1:0]           cmt_q;
  logic [ENT-1:0]           rpp_q;   // replay_pend
  logic [ENT-1:0]           rpw_q;   // waiting
  logic [ENT-1:0]           rpb_q;   // replay_blk
  logic [ENT-1:0][1:0]      rpc_q;   // replay_cnt
  logic [ENT-1:0]           wms_q;   // wait_mshr
  logic [ENT-1:0][3:0]      wid_q;   // wait_id
  logic [ENT-1:0][SQ_W-1:0] wsq_q;   // wait_sq
  // I-15：迟到 ack/fill_done 补偿窗口（登记前 1~2 拍内已发生的事件）。
  //   E1 判重放、M1 登记等待；目标 store 的 `wb_ack`（或 L1D `fill_done`）若恰在这
  //   两拍内发生，事件过后不会重来 ⇒ 登记时直接不置 waiting（否则永久等待）。
  logic            ack_h0_v, ack_h1_v;
  logic [SQ_W-1:0] ack_h0_i, ack_h1_i;
  logic            fil_h0_v, fil_h1_v;
  logic [3:0]      fil_h0_i, fil_h1_i;
  // I-15 看门狗（综合）：任一 `rpp && rpw && !bar_exempt` 项连续停滞拍数。
  logic [ENT-1:0]  wstale_q;
  logic [12:0]     wcnt_q;
  // I-14：`rpp && rpb`（重放阻塞常高）的持续拍数 —— 等待目标消失时 blk 会一直为 1。
  logic [12:0]     bcnt_q;
  logic            any_blk;
  // I-141：屏障豁免（组合计算在下方 always_comb；声明须先于 `any_blk` 使用，
  //   否则 VCS 报 Error-IND，verilator 仅告警）。
  logic [ENT-1:0]  bar_exempt;
  assign any_blk = |(vld_q & rpp_q & rpb_q & ~bar_exempt);
  logic [ENT-1:0]           lr_q;    // LR 标记（控制位影子，不进 SRAM）
  logic [ENT-1:0]           fp_q;    // FP load 标记（同上，不进 SRAM）
  logic [ENT-1:0][PREG_W-1:0] dstp_q; // 目的 preg 影子（同上；replay 写回用）
  // I-110：第二目的 preg 影子（`th.ldd` 的 rd2；0 = 单目的）。与 `dstp_q` 同源
  // 同拍写入，重发组装 op 时把 `is_pair`/`dst_preg2` 一起还原。
  logic [ENT-1:0][PREG_W-1:0] dstp2_q;
  logic [ENT-1:0][9:0]        upd_q;   // I-131：`{en, ia, inc[7:0]}`（基址回写）
  // seq 影子：payload 里的 seq 分配后不变，老化扫描（选最老可重发项）用它而**不**读
  // 阵列 —— 阵列是 1 拍同步读、且已取消 `all_o` 全量视图，老化必须每拍组合地看到
  // 全部 128 项；用少量 bit/项的 flop 影子是唯一不引入 128:1 mux 或额外读口的做法。
  // 见 I-8。
  logic [ENT-1:0][SEQ_W-1:0] seqq_q;
  // rob_tag 影子（与 I-8 的 `seqq_q` 同口径）：rob_tag 是分配时不变量，影子与阵列
  // 在**同一时钟沿、同一 `mem_wr_en` 条件**下写入 ⇒ 逐拍取值等价。
  // 逐项 tag 比较（fl_c / cmt 清 / flush 清 / own-check）原先从 `all_o`（128×167 bit
  // flop 扇出）按项切 `rob_tag`，8-bit 减法器（lsu_tag_younger）输入悬在巨大扇出上
  // ⇒ 400 ps 下成为 LQ 主违例锥（startpoint 家族 = SRAM 行 flop → 8-bit 减法器 →
  //   影子 D 口）。改用 `robt_q` 后每个比较器只看到一个普通 8-bit flop 的 Q。
  logic [ENT-1:0][ROB_W-1:0] robt_q;

  lsu_lq_entry_t new_entry [1:0];

  logic [LQ_W:0]   count_c;
  logic [ENT-1:0]  rel_c, fl_c, alc_c, vld_nxt;
  // 增量计数（方案 2 flush 拍保守信用）：count_q = popcount(vld_q) 恒精确；
  // base_n = count_q + alc_n；count_o = base_n - popc(rel_c)（flush 拍忽略 fl_n，
  // 非 flush 拍 fl_c=0 即精确次态）；count_nxt = base_n - popc(rel_c|fl_c) 写回
  // count_q 保持精确、下一拍恢复；free_count_o = ENT - count_o；free_vec_o 精确。
  logic [LQ_W:0]   count_q, count_nxt, base_n, rel_n, relfl_n;
  logic [LQ_W:0]   alc_n;
  logic [LQ_W-1:0] rpl_sel_idx;
  logic            rpl_sel_vld;
  // 读流水（RDLAT=1）：T 拍的选择/地址寄存，T+1 拍与阵列读数据一起输出。
  logic [LQ_W-1:0] rpl_idx_q;
  logic            rpl_sel_vld_q;
  logic            rpl_out_vld;
  logic            blk_c;
  logic            all_done_c;
  logic            bar_ok_c;

  // ---- replay 选择：银行化 one-hot 归约（同 st_fwd 的 I-564 配方）---------
  // 旧实现是"槽号升序单遍扫描 + 运行最优项"：第 i 项的比较要等前 i−1 项的胜者，
  // 合成出 ENT(=128) 级依赖链（与 st_fwd 旧扫描同构，块级实测 ≈95–120 级 /
  // 1.42 ns，见 plan/ongoing/synth_timing_facts.md §st_fwd）。这里改成两级归约：
  //   bank 内 8 项两两比较**同层并行** ⇒ 每项一个"我在本 bank 最优"位，
  //   再用 one-hot 或出 bank 胜者；16 个 bank 胜者再做一级 16 选 1 归约。
  // 语义逐位不变：最老的 `replay_pend && !waiting && !completed` 项（同 seq 取
  // 小槽号），并跳过本拍正在重发的那一项（back-to-back 重发不留气泡）。
  localparam int RPL_GRP = 8;
  localparam int RPL_NG  = ENT / RPL_GRP;
  logic [ENT-1:0]                rpl_cand;
  logic [RPL_NG-1:0]             bn_v;
  logic [RPL_NG-1:0][SEQ_W-1:0]  bn_seq;
  logic [RPL_NG-1:0][LQ_W-1:0]   bn_idx;
  logic                          rpl_root_v;
  logic [LQ_W-1:0]               rpl_root_idx;

  // a 排在 b 前面：a 有效且（b 无效 | a 更老 | 同 seq 取小槽号）。
  function automatic logic rpl_better(input logic          a_v,
                                      input logic [SEQ_W-1:0] a_s,
                                      input logic [LQ_W-1:0]  a_i,
                                      input logic          b_v,
                                      input logic [SEQ_W-1:0] b_s,
                                      input logic [LQ_W-1:0]  b_i);
    rpl_better = a_v && (!b_v || lsu_is_older(a_s, b_s) ||
                         ((a_s == b_s) && (a_i < b_i)));
  endfunction

  always_comb begin
    for (int i = 0; i < ENT; i++)
      rpl_cand[i] = vld_q[i] && rpp_q[i] && !rpw_q[i] && !cmpl_q[i] &&
                    !(rpl_disp_valid_i && (LQ_W'(i) == rpl_disp_idx_i));
  end

  // 第 1 级：bank 内 8 选 1（28 个两两比较同层并行）
  always_comb begin
    for (int g = 0; g < RPL_NG; g++) begin
      automatic logic [RPL_GRP-1:0] win;
      for (int i = 0; i < RPL_GRP; i++) begin
        automatic logic all = 1'b1;
        for (int j = 0; j < RPL_GRP; j++) begin
          if (i != j)
            all = all && rpl_better(rpl_cand[g*RPL_GRP+i], seqq_q[g*RPL_GRP+i],
                                    LQ_W'(g*RPL_GRP+i), rpl_cand[g*RPL_GRP+j],
                                    seqq_q[g*RPL_GRP+j], LQ_W'(g*RPL_GRP+j));
        end
        win[i] = all;   // 键含槽号 ⇒ 全无效时无胜者；有候选时恰好一个
      end
      bn_v[g]   = |win;
      bn_seq[g] = '0;
      bn_idx[g] = '0;
      for (int i = 0; i < RPL_GRP; i++) begin
        if (win[i]) begin
          bn_seq[g] = bn_seq[g] | seqq_q[g*RPL_GRP+i];
          bn_idx[g] = bn_idx[g] | LQ_W'(g*RPL_GRP+i);
        end
      end
    end
  end

  // 第 2 级：16 个 bank 胜者 16 选 1
  always_comb begin
    automatic logic [RPL_NG-1:0] win;
    for (int i = 0; i < RPL_NG; i++) begin
      automatic logic all = 1'b1;
      for (int j = 0; j < RPL_NG; j++) begin
        if (i != j)
          all = all && rpl_better(bn_v[i], bn_seq[i], bn_idx[i],
                                  bn_v[j], bn_seq[j], bn_idx[j]);
      end
      win[i] = all;
    end
    rpl_root_v   = 1'b0;
    rpl_root_idx = '0;
    for (int i = 0; i < RPL_NG; i++) begin
      if (win[i]) begin
        rpl_root_v   = 1'b1;
        rpl_root_idx = rpl_root_idx | bn_idx[i];
      end
    end
  end
  assign rpl_sel_vld = rpl_root_v;
  assign rpl_sel_idx = rpl_root_idx;

  // ---- 新分配项内容（payload 快照）----------------------------------------
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      new_entry[l]           = '0;
      new_entry[l].valid     = 1'b1;
      new_entry[l].rob_tag   = alloc_rob_tag_i[l];
      new_entry[l].seq       = alloc_seq_i[l];
      new_entry[l].pc        = alloc_pc_i[l];
      new_entry[l].va        = alloc_va_i[l];
      new_entry[l].pa        = alloc_pa_i[l];
      new_entry[l].size      = alloc_size_i[l];
      new_entry[l].uns       = alloc_uns_i[l];
      new_entry[l].nc        = alloc_nc_i[l];
      new_entry[l].mmio      = alloc_mmio_i[l];
    end
  end

  // ---- 计数 / replay 选择 -------------------------------------------------
  // `bar_exempt`：**屏障自环项**（I-141）。推导：
  //   1) 屏障只在它是 ROB 头时才可能完成（ex_sys 的 `fire_c` 带 `is_rob_head`），
  //      而 ROB 头之前的一切都已退休 ⇒ 屏障完成时**不存在更老的未完成 load**，
  //      所以"更老的 load"这一约束恒真，屏障不需要用"全部 load 完成"来表达它。
  //   2) 当 `bar_pending && sq_drained`（已退休 store 全部写回）时，SQ 里仍在的
  //      每一项都未退休。一个 `wait_sq`（= 等 store `wb_ack`）的重放项，其目标 store
  //      要写回必须先退休，而退休又被屏障挡住（屏障在 ROB 头）⇒ 这个等待在屏障
  //      完成前**不可能**被满足。让屏障依赖它就是自环：
  //        屏障 → 更年轻的 store 退休 → wb_ack → 更年轻的 load 完成 → 屏障。
  //      实测（I-141）MMU 例：`fence`(0x80000742) 后紧跟 `sd t0,0(x30)`(0x776) +
  //      `ld tp,0(x30)`(0x77a)，load 是 nc 同址读（I-93 要求等 store 写回），
  //      SQ 未退休 ⇒ LQ 看门狗 8K 拍自环。
  //   3) 这类项在屏障完成后由"store 退休 → drain → wb_ack"自然解除等待，再重发
  //      （等待目标仍在 SQ 里，事件不会丢失），不存在活锁。
  //   等 L1D `fill_done` 的项（`wms_q=1`）**不豁免**：fill 与退休无关，与屏障之间
  //   没有依赖环，必须照旧计入（否则屏障可能在更老的 load 拿数据前放行）。
  always_comb begin
    for (int i = 0; i < ENT; i++) begin
      bar_exempt[i] = bar_pending_i && sq_drained_i &&
                      vld_q[i] && !cmpl_q[i] && rpp_q[i] && rpw_q[i] && !wms_q[i];
    end
  end

  // I-15：登记等待时，目标是否在"登记前 1~2 拍"刚被 ack（迟到事件）。
  function automatic logic lq_late_ack(input logic wms, input logic [SQ_W-1:0] wsq,
                                       input logic [3:0] wid);
    if (wms)
      lq_late_ack = (fil_h0_v && (fil_h0_i == wid)) || (fil_h1_v && (fil_h1_i == wid));
    else
      lq_late_ack = (ack_h0_v && (ack_h0_i == wsq)) || (ack_h1_v && (ack_h1_i == wsq));
  endfunction

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ack_h0_v <= 1'b0; ack_h0_i <= '0; ack_h1_v <= 1'b0; ack_h1_i <= '0;
      fil_h0_v <= 1'b0; fil_h0_i <= '0; fil_h1_v <= 1'b0; fil_h1_i <= '0;
    end else begin
      ack_h1_v <= ack_h0_v; ack_h1_i <= ack_h0_i;
      ack_h0_v <= st_ack_valid_i; ack_h0_i <= st_ack_idx_i;
      fil_h1_v <= fil_h0_v; fil_h1_i <= fil_h0_i;
      fil_h0_v <= fill_done_valid_i; fil_h0_i <= fill_done_id_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wstale_q <= '0;
      wcnt_q   <= '0;
      bcnt_q   <= '0;
    end else begin
      wstale_q <= vld_q & rpp_q & rpw_q & ~bar_exempt;
      if (|(vld_q & rpp_q & rpw_q & wstale_q & ~bar_exempt))
        wcnt_q <= (wcnt_q == 13'h1FFF) ? wcnt_q : (wcnt_q + 13'd1);
      else
        wcnt_q <= '0;
      if (any_blk)
        bcnt_q <= (bcnt_q == 13'h1FFF) ? bcnt_q : (bcnt_q + 13'd1);
      else
        bcnt_q <= '0;
    end
  end

  logic [LQ_W:0]   free_c;
  // 16 项一组的位向量求和：每个操作数是 1bit SEL，Verilator -Wall 会对 5bit 上下文里的
  //   1bit 加数报 WIDTHEXPAND。求和结果就是组内置位数（≤16），无信息丢失，统一豁免。
  /* verilator lint_off WIDTHEXPAND */
  function automatic logic [LQ_W:0] popc_lq128(input logic [ENT-1:0] v);
    // 每组 16 bit 全置位时 g=16，须 5bit（[3:0] 会把 16 截成 0）。
    logic [4:0] g0, g1, g2, g3, g4, g5, g6, g7;
    logic [7:0] h0, h1;
    begin
      g0 = v[ 0]+v[ 1]+v[ 2]+v[ 3]+v[ 4]+v[ 5]+v[ 6]+v[ 7]+v[ 8]+v[ 9]+v[10]+v[11]+v[12]+v[13]+v[14]+v[15];
      g1 = v[16]+v[17]+v[18]+v[19]+v[20]+v[21]+v[22]+v[23]+v[24]+v[25]+v[26]+v[27]+v[28]+v[29]+v[30]+v[31];
      g2 = v[32]+v[33]+v[34]+v[35]+v[36]+v[37]+v[38]+v[39]+v[40]+v[41]+v[42]+v[43]+v[44]+v[45]+v[46]+v[47];
      g3 = v[48]+v[49]+v[50]+v[51]+v[52]+v[53]+v[54]+v[55]+v[56]+v[57]+v[58]+v[59]+v[60]+v[61]+v[62]+v[63];
      g4 = v[64]+v[65]+v[66]+v[67]+v[68]+v[69]+v[70]+v[71]+v[72]+v[73]+v[74]+v[75]+v[76]+v[77]+v[78]+v[79];
      g5 = v[80]+v[81]+v[82]+v[83]+v[84]+v[85]+v[86]+v[87]+v[88]+v[89]+v[90]+v[91]+v[92]+v[93]+v[94]+v[95];
      g6 = v[96]+v[97]+v[98]+v[99]+v[100]+v[101]+v[102]+v[103]+v[104]+v[105]+v[106]+v[107]+v[108]+v[109]+v[110]+v[111];
      g7 = v[112]+v[113]+v[114]+v[115]+v[116]+v[117]+v[118]+v[119]+v[120]+v[121]+v[122]+v[123]+v[124]+v[125]+v[126]+v[127];
      h0 = g0+g1+g2+g3;
      h1 = g4+g5+g6+g7;
      // 注意：h0+h1 可达 128（全部置位），返回类型 [LQ_W:0]=8bit 恰好容纳；
      // 不可写 LQ_W'(...)（LQ_W=7 会把 128 截断成 0）。
      popc_lq128 = h0 + h1;
    end
  endfunction
  /* verilator lint_on WIDTHEXPAND */

  // 本拍计数（replay 选择已在上面用银行化归约单独实现，不再走 128 级串行扫描）。
  always_comb begin
    blk_c       = 1'b0;
    all_done_c  = 1'b1;
    bar_ok_c    = 1'b1;

    for (int i = 0; i < ENT; i++) begin
      if (vld_q[i]) begin
        if (!cmpl_q[i]) begin
          all_done_c = 1'b0;
          if (!bar_exempt[i]) begin
            bar_ok_c = 1'b0;
          end
        end
        if (rpp_q[i] && rpb_q[i]) begin
          blk_c = 1'b1;
        end
      end
    end
  end

  for (genvar g = 0; g < 2; g++) begin : g_oh_l
    for (genvar gi = 0; gi < ENT; gi++) begin : g_oh_b
      assign alloc_oh[g][gi] = (alloc_idx_i[g] == LQ_W'(gi)); end end
  assign alloc_ready_o[0] = !vld_q[alloc_idx_i[0]];
  assign alloc_ready_o[1] = !vld_q[alloc_idx_i[1]] &&
                            !(alloc_valid_i[0] && alloc_ready_o[0] &&
                              (alloc_idx_i[1] == alloc_idx_i[0]));

  // ---- 本拍 flush 清槽视图 -------------------------------------------------
  //   **单独一块**：`fl_c` 只依赖 flush 输入与有效位/rob_tag 寄存器。原来的实现把
  //   它与 `alc_c`（读 `mem_wr_en`/`alloc_idx_i`）放在同一个 always_comb 里，
  //   仿真器（Verilator）按"整块"建立依赖 ⇒ `fl_c` 被当成依赖 `mem_wr_en`，与
  //   `mem_wr_en ← lq_av ← i1_vld ← ld_gnt_ok ← L1D grant ← ld_req` 串成一个
  //   **假**组合环（UNOPTFLAT）。拆块后依赖精确到信号，环自然消失。
  //   语义不变（同样是 `flush_valid_i && vld && younger`）。
  always_comb begin
    fl_c = '0;
    for (int i = 0; i < ENT; i++) begin
      fl_c[i] = flush_valid_i && vld_q[i] && lsu_tag_younger(robt_q[i], flush_tag_i);
    end
  end

  // ---- 次态空闲视图（给 rename 的信用；含本拍分配/释放/flush）------------
  always_comb begin
    rel_c  = '0;
    alc_c  = '0;
    for (int l = 0; l < 2; l++)
      if (mem_wr_en[l]) alc_c |= alloc_oh[l];
    for (int i = 0; i < ENT; i++) begin
      rel_c[i] = vld_q[i] && cmpl_q[i] && cmt_q[i] && !rpp_q[i];  // 同 always_ff：completed && committed && !replay_pend
      vld_nxt[i] = (vld_q[i] & ~rel_c[i] & ~fl_c[i]) | alc_c[i];
    end
    alc_n    = LQ_W'(mem_wr_en[0]) + LQ_W'(mem_wr_en[1]);
    base_n   = count_q + alc_n;
    rel_n    = popc_lq128(rel_c);
    relfl_n  = popc_lq128(rel_c | fl_c);
    count_nxt = base_n - relfl_n;   // 寄存器次态：含本拍 flush，保持精确
    count_c   = base_n - rel_n;     // 输出信用：flush 拍保守忽略 fl_n
    free_c    = (LQ_W + 1)'(ENT) - count_c;
  end

  assign count_o         = count_c;
  assign free_count_o    = free_c;
  assign free_vec_o      = ~vld_nxt;
  assign vld_vec_o       = vld_q;
  assign fl_vec_o        = fl_c;

  // ---- 属主（代）检查 ---------------------------------------------------
  //   槽必须**当前有效**且槽内 rob_tag 就是请求的 tag。flush 后槽被新一代复用
  //   时 vld=1 但 tag 不同 ⇒ 在飞/保持的旧 op 不得完成（否则完成打到新项、
  //   旧代 dst_preg 写 PRF：hello_world 的 preg=261 STALE-READ 即此）。
  always_comb begin
    for (int k = 0; k < 3; k++) begin
      own_chk_ok_o[k] = own_chk_valid_i[k] &&
                        vld_q[own_chk_idx_i[k]] &&
                        (robt_q[own_chk_idx_i[k]] == own_chk_tag_i[k]);
    end
  end
  assign all_done_o      = all_done_c;
  assign bar_ok_o        = bar_ok_c;
  assign blk_o           = blk_c;

  // ---- 写口：仅分配（≤2 次/拍）-------------------------------------------
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      mem_wr_en[l]   = alloc_valid_i[l] && alloc_ready_o[l];
      mem_wr_addr[l] = 7'(alloc_idx_i[l]);
      mem_wr_data[l] = new_entry[l];
    end
  end

  // ---- 读口：replay 重发取字段（RDLAT=1 → 一级读流水）----------------------
  // I-7：不做写数据旁路。地址取**本拍**的组合选择 `rpl_sel_idx`；阵列在沿上采样，
  // 数据在 T+1 拍与寄存的选择 `{rpl_sel_vld_q, rpl_idx_q}` 一起输出。选择要求
  // `vld_q=1`，而 `vld_q` 与分配写同沿置位 ⇒ 被选中项的 payload 已稳定 ≥1 拍，
  // 读回的永远是正式内容；分配写（`mem_wr_en`）与选择（要求 `vld_q`）互斥。
  always_comb begin
    mem_rd_en[0]   = 1'b1;
    mem_rd_addr[0] = 7'(rpl_sel_idx);
    mem_rd_en[1]   = 1'b0;
    mem_rd_addr[1] = 7'd0;
  end

  // 输出拍按**当前**活跃位重判：寄存的选择在这 1 拍里可能已被完成/重发/flush，
  // 不能让 top 重发一个已经不成立的项。未使能的其它 bit 由这里统一门控。
  always_comb begin
    rpl_out_vld = rpl_sel_vld_q && vld_q[rpl_idx_q] && rpp_q[rpl_idx_q] &&
                  !rpw_q[rpl_idx_q] && !cmpl_q[rpl_idx_q];
  end

  always_comb begin
    lsu_lq_entry_t e;
    e             = mem_rd_data[0];
    e.valid       = vld_q[rpl_idx_q];
    e.completed   = cmpl_q[rpl_idx_q];
    e.committed   = cmt_q[rpl_idx_q];
    e.replay_pend = rpp_q[rpl_idx_q];
    e.waiting     = rpw_q[rpl_idx_q];
    e.replay_blk  = rpb_q[rpl_idx_q];
    e.replay_cnt  = rpc_q[rpl_idx_q];
    e.wait_mshr   = wms_q[rpl_idx_q];
    e.wait_id     = wid_q[rpl_idx_q];
    e.wait_sq     = wsq_q[rpl_idx_q];
    rd_entry_o    = e;
  end

  // 读口与 `rd_entry_o` 同拍、同索引（top 在 `rpl_req_valid_o` 拍组装重发 op）。
  assign rpl_req_valid_o = rpl_out_vld;
  assign rpl_req_idx_o   = rpl_idx_q;

  // LR/FP 标记不在项阵列 payload 内（167 bit 已满），单独影子输出给 top 组装重发 op
  assign rd_is_lr_o = lr_q[rpl_idx_q];
  assign rd_is_fp_o = fp_q[rpl_idx_q];
  assign rd_dst_preg_o  = dstp_q[rpl_idx_q];
  assign rd_dst_preg2_o = dstp2_q[rpl_idx_q];
  assign rd_upd_o       = upd_q[rpl_idx_q];

  // 本拍 rpl_set 的逐项视图（与 always_ff 里的 rpl_set 写口一一对应）。
  // 目标达成判定要用"含本拍集位"的有效状态，否则事件拍登记的等待会被漏掉。
  logic [ENT-1:0]         rset_e;
  logic [ENT-1:0]         rset_mshr_e;
  logic [ENT-1:0][3:0]    rset_id_e;
  logic [ENT-1:0][SQ_W-1:0] rset_sq_e;
  always_comb begin
    rset_e      = '0;
    rset_mshr_e = '0;
    rset_id_e   = '0;
    rset_sq_e   = '0;
    for (int l = 0; l < 3; l++) begin
      if (rpl_set_valid_i[l]) begin
        rset_e     [rpl_set_idx_i[l]] = 1'b1;
        rset_mshr_e[rpl_set_idx_i[l]] = rpl_set_wait_mshr_i[l];
        rset_id_e  [rpl_set_idx_i[l]] = rpl_set_wait_id_i[l];
        rset_sq_e  [rpl_set_idx_i[l]] = rpl_set_wait_sq_i[l];
      end
    end
  end

  // ---------------------------------------------------------------------
  // 状态更新（flop 影子；SRAM 只在分配时写）
  // ---------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      vld_q  <= '0;
      cmpl_q <= '0;
      cmt_q  <= '0;
      rpp_q  <= '0;
      rpw_q  <= '0;
      rpb_q  <= '0;
      rpc_q  <= '0;
      wms_q  <= '0;
      wid_q  <= '0;
      wsq_q  <= '0;
      lr_q   <= '0;
      fp_q   <= '0;
      dstp_q  <= '0;
      dstp2_q <= '0;
      upd_q   <= '0;
      seqq_q <= '0;
      robt_q <= '0;
      count_q <= '0;
      rpl_idx_q     <= '0;
      rpl_sel_vld_q <= 1'b0;
    end else begin
      // 读流水：T 拍的选择在沿上寄存，T+1 拍与阵列读数据一起输出（RDLAT=1）。
      rpl_idx_q     <= rpl_sel_idx;
      rpl_sel_vld_q <= rpl_sel_vld;
      for (int i = 0; i < ENT; i++)
        for (int l = 0; l < 2; l++)
          if (alloc_oh[l][i] && mem_wr_en[l]) begin
            vld_q[i]  <= 1'b1;
            cmpl_q[i] <= 1'b0;
            cmt_q[i]  <= 1'b0;
            rpp_q[i]  <= 1'b0;
            rpw_q[i]  <= 1'b0;
            rpb_q[i]  <= 1'b0;
            rpc_q[i]  <= '0;
            wms_q[i]  <= '0;
            wid_q[i]  <= '0;
            wsq_q[i]  <= '0;
            lr_q[i]   <= alloc_lr_i[l];
            fp_q[i]   <= alloc_fp_i[l];
            dstp_q[i]  <= alloc_dst_preg_i[l];
            dstp2_q[i] <= alloc_dst_preg2_i[l];
            upd_q[i]   <= alloc_upd_i[l];
            seqq_q[i] <= alloc_seq_i[l];
            robt_q[i] <= alloc_rob_tag_i[l];
          end

      // 完成
      for (int l = 0; l < 2; l++) begin
        if (comp_valid_i[l]) begin
          cmpl_q[comp_idx_i[l]] <= 1'b1;
          rpp_q[comp_idx_i[l]]  <= 1'b0;
          rpw_q[comp_idx_i[l]]  <= 1'b0;
          rpb_q[comp_idx_i[l]]  <= 1'b0;
        end
      end

      // 退休广播
      if (cmt_valid_i) begin
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && (robt_q[i] == cmt_rob_tag_i)) begin
            cmt_q[i] <= 1'b1;
          end
        end
      end

      // replay 置位
      for (int l = 0; l < 3; l++) begin
        if (rpl_set_valid_i[l]) begin
          rpp_q[rpl_set_idx_i[l]] <= 1'b1;
          // I-15：目标在本拍（见下方 target-met 的 `rset_e` 分支）或**前 1~2 拍**
          //   已 ack ⇒ 不置 waiting，只置 replay_pend，下一拍立刻重发。
          rpw_q[rpl_set_idx_i[l]] <= (rpl_set_nowait_i[l] ||
                                      lq_late_ack(rpl_set_wait_mshr_i[l], rpl_set_wait_sq_i[l],
                                                  rpl_set_wait_id_i[l])) ? 1'b0 : 1'b1;
          wms_q[rpl_set_idx_i[l]] <= rpl_set_wait_mshr_i[l];
          wid_q[rpl_set_idx_i[l]] <= rpl_set_wait_id_i[l];
          wsq_q[rpl_set_idx_i[l]] <= rpl_set_wait_sq_i[l];
          if (rpc_q[rpl_set_idx_i[l]] >= 2'd3) begin
            rpb_q[rpl_set_idx_i[l]] <= 1'b1;
          end
        end
      end

      // replay 目标达成：store wb_ack / L1D fill_done 广播。
      // 必须把**本拍 rpl_set** 也算进有效状态：fill_done 的事件窗口只有 2 拍
      // （L1D 脉冲 + 寄存延展），等待标志完全可能恰好在事件拍登记（I-26b：
      // LSU 的 M1 与 L1D 响应同拍）。只看 rpw_q 的旧值会漏掉同拍登记，
      // 事件过后该等待永远不解除。
      for (int i = 0; i < ENT; i++) begin
        if (vld_q[i] && (rpp_q[i] || rset_e[i]) && (rpw_q[i] || rset_e[i])) begin
          if (rset_e[i] ? rset_mshr_e[i] : wms_q[i]) begin
            if (fill_done_valid_i &&
                ((rset_e[i] ? rset_id_e[i] : wid_q[i]) == fill_done_id_i)) begin
              rpw_q[i] <= 1'b0;
            end
          end else if (st_ack_valid_i &&
                       ((rset_e[i] ? rset_sq_e[i] : wsq_q[i]) == st_ack_idx_i)) begin
            rpw_q[i] <= 1'b0;
          end
        end
      end

      // I-15 兜底（综合，优先级低于上面的 target-met 清位）：停滞 ≥4K 拍的等待
      //   强制解除 —— 迟到 ack 已成过去，继续等是死等；清 waiting 让 LSU 重发，
      //   重发会重新查 SQ CAM/L1D 取到正确数据。
      if (|(vld_q & rpp_q & rpw_q & wstale_q & ~bar_exempt) && (wcnt_q >= 13'd4095)) begin
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && rpp_q[i] && rpw_q[i] && wstale_q[i] && !bar_exempt[i])
            rpw_q[i] <= 1'b0;
        end
      end
      // I-14 兜底（综合）：`rpp && rpb` 连续 4K 拍 ⇒ 等待目标已消失（flush/迟到 ack），
      //   清 `rpb` 与重放计数让 LSU 重新派发（重发在 E1 用当时 SQ/L1D 状态重判，
      //   目标不在 ⇒ 直读 L1D 完成；目标仍在 ⇒ 4K 后重试，不再把 blk 永久拉高）。
      if (any_blk && (bcnt_q >= 13'd4095)) begin
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && rpp_q[i] && rpb_q[i] && !bar_exempt[i]) begin
            rpb_q[i] <= 1'b0;
            rpc_q[i] <= 2'd0;
          end
        end
      end

      // 重发
      if (rpl_disp_valid_i) begin
        rpp_q[rpl_disp_idx_i] <= 1'b0;
        rpw_q[rpl_disp_idx_i] <= 1'b0;
        if (rpc_q[rpl_disp_idx_i] != 2'd3) begin
          rpc_q[rpl_disp_idx_i] <= rpc_q[rpl_disp_idx_i] + 2'd1;
        end
      end

      // 释放
      for (int i = 0; i < ENT; i++) begin
        if (vld_q[i] && cmpl_q[i] && cmt_q[i] && !rpp_q[i]) begin
          vld_q[i] <= 1'b0;
        end
      end

      count_q <= count_nxt;

      // flush（优先）
      if (flush_valid_i) begin
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && lsu_tag_younger(robt_q[i], flush_tag_i)) begin
            vld_q[i]  <= 1'b0;
            cmpl_q[i] <= 1'b0;
            cmt_q[i]  <= 1'b0;
            rpp_q[i]  <= 1'b0;
            rpw_q[i]  <= 1'b0;
            rpb_q[i]  <= 1'b0;
            rpc_q[i]  <= '0;
            wms_q[i]  <= 1'b0;
            lr_q[i]   <= 1'b0;
            fp_q[i]   <= 1'b0;
          end
        end
        // flush 之后：**存活项**（比 flush tag 更老）的重放等待目标可能已被这次 flush
        //   杀掉（它等的 SQ 项未 drain 就消失，`wb_ack` 事件再也不会出现）。这种
        //   "等一个已不存在的目标"会让 `rpp && rpw` 永久成立 ⇒ `blk_o` 常高 ⇒ 新发射
        //   全停（实测 LSU-05 的 livelock）。清掉等待/阻塞位，让存活项回到可重发状态，
        //   在 E1 用当时的 SQ/L1D 状态重新判定（转发/重发都是幂等的）。
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && !lsu_tag_younger(robt_q[i], flush_tag_i)) begin
            rpw_q[i] <= 1'b0;
            rpb_q[i] <= 1'b0;
          end
        end
      end
    end
  end

`ifndef SYNTHESIS
  // I-15 统计（SIM）：迟到 ack 补偿次数 / 4K 兜底次数。正常负载应为 0（兜底是
  //   最后防线）。+lq_stat 打开 `[lq-stat]` 打印（final）。
  logic [2:0] lq_stat_late_ev;
  always_comb begin
    for (int l = 0; l < 3; l++)
      lq_stat_late_ev[l] = rpl_set_valid_i[l] &&
                           lq_late_ack(rpl_set_wait_mshr_i[l], rpl_set_wait_sq_i[l],
                                       rpl_set_wait_id_i[l]);
  end
  logic lq_stat_rec_ev;
  assign lq_stat_rec_ev = (|(vld_q & rpp_q & rpw_q & wstale_q & ~bar_exempt)) &&
                          (wcnt_q >= 13'd4095);
  logic [31:0] lq_stat_late_q, lq_stat_rec_q;
  logic        lq_stat_en;
  initial begin
    lq_stat_en = 1'b0;
    if ($test$plusargs("lq_stat")) lq_stat_en = 1'b1;
  end
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      lq_stat_late_q <= '0;
      lq_stat_rec_q  <= '0;
    end else begin
      lq_stat_late_q <= lq_stat_late_q + 32'($countones(lq_stat_late_ev));
      lq_stat_rec_q  <= lq_stat_rec_q + 32'(lq_stat_rec_ev);
    end
  end
  final begin
    if (lq_stat_en)
      $display("[lq-stat] late_ack_regs=%0d 4k_recoveries=%0d", lq_stat_late_q, lq_stat_rec_q);
  end

  // I-15（活性，SIM 断言）：`rpp && rpw` 的等待若 8K 拍仍不解除 ⇒ 迟到 ack/fill_done
  //   缺陷（目标是"事件在登记之前就发生"）。综合侧已在 4K 拍由兜底强制解除；把
  //   `lq_late_ack` 与兜底注入回旧行为（两者都删掉）时本断言必响。
  logic wrep_q;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      wrep_q <= 1'b0;
    end else if (wcnt_q >= 13'd8191) begin
      if (!wrep_q) begin
        for (int i = 0; i < ENT; i++)
          if (vld_q[i] && rpp_q[i] && rpw_q[i] && wstale_q[i] && !bar_exempt[i])
            $display("[lq-wstale] idx=%0d tag=%0d seq=%0d wmshr=%0b wsq=%0d wid=%0d lr=%0b cnt=%0d cmpl=%0b cmt=%0b rpp=%b rpw=%b t=%0t",
                     i, robt_q[i], seqq_q[i], wms_q[i], wsq_q[i], wid_q[i], lr_q[i],
                     rpc_q[i], cmpl_q[i], cmt_q[i], rpp_q[i], rpw_q[i], $time);
        $error("lq: replay wait never satisfied/cleared >8K cycles (late wb_ack/fill_done before registration)");
      end
      wrep_q <= 1'b1;
    end else begin
      wrep_q <= 1'b0;
    end
  end

  // I-14（活性，SIM）：重放阻塞 `blk_o` 不得永久成立。它是"保守停发新 mem op"的门，
  //   只有等待目标（store `wb_ack` / fill_done）被满足才会解除；目标若消失（例如它等的
  //   SQ 项被 flush 掉）而没人清等待，就会永久卡住整条 mem 流水（LSU-05 实测形态）。
  //   4K 拍上限远大于任何正常 drain/fill 延迟。
  integer blk_stuck_cnt;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      blk_stuck_cnt <= 0;
    end else if (!blk_c) begin
      blk_stuck_cnt <= 0;
    end else begin
      blk_stuck_cnt <= blk_stuck_cnt + 1;
      if (blk_stuck_cnt > 4096) begin
        $error("lq: replay block stuck >4K cycles (a replay wait target vanished without an ack)");
        blk_stuck_cnt <= 0;
      end
    end
  end

  // 重放阻塞诊断（+lsu_trace 打开时才打印）：blk 由 0→1 的那拍把"谁被阻塞、等谁"打出来。
  /* verilator lint_off UNUSEDSIGNAL */
  integer lq_trc_fd;
  string  lq_trc_path;
  logic   blk_q;
  initial begin
    lq_trc_fd = 0;
    if ($value$plusargs("lsu_trace=%s", lq_trc_path))
      lq_trc_fd = $fopen(lq_trc_path, "a");
  end
  final begin
    if (lq_trc_fd != 0) $fclose(lq_trc_fd);
  end
  always_ff @(posedge clk_i) begin
    if (lq_trc_fd != 0) begin
      blk_q <= blk_c;
      if (blk_c && !blk_q) begin
        $fwrite(lq_trc_fd, "BLK raise: waiting entries:\n");
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && rpp_q[i]) begin
            $fwrite(lq_trc_fd,
                    "  lq=%0d tag=%0d cmpl=%0b wait=%0b blk=%0b cnt=%0d mshr=%0b wid=%0d wsq=%0d t=%0t\n",
                    i, robt_q[i], cmpl_q[i], rpw_q[i], rpb_q[i], rpc_q[i],
                    wms_q[i], wid_q[i], wsq_q[i], $time);
          end
        end
      end
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */
`endif


`ifndef SYNTHESIS
  // ---- 增量计数等价性白盒断言（SIM only；方案 2 flush 拍保守信用）----------
  logic [LQ_W:0] count_ref, free_ref, cred_ref;
  assign count_ref = popc_lq128(vld_nxt);
  assign free_ref  = popc_lq128(~vld_nxt);
  assign cred_ref  = popc_lq128(vld_q & ~rel_c) + alc_n;
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      if (count_q !== popc_lq128(vld_q))
        $error("lq: count_q=%0d != popcount(vld_q)=%0d", count_q, popc_lq128(vld_q));
      if (flush_valid_i) begin
        if (count_o !== cred_ref)
          $error("lq: flush-cycle count_o=%0d != cred-ref=%0d", count_o, cred_ref);
        if (free_count_o !== ((LQ_W+1)'(ENT) - cred_ref))
          $error("lq: flush-cycle free_count_o=%0d != cred-free=%0d",
                 free_count_o, (LQ_W+1)'(ENT) - cred_ref);
      end else begin
        if (count_o !== count_ref)
          $error("lq: count_o=%0d != popcount(vld_nxt)=%0d", count_o, count_ref);
        if (free_count_o !== free_ref)
          $error("lq: free_count_o=%0d != free-ref=%0d", free_count_o, free_ref);
      end
      if (popc_lq128(free_vec_o) !== free_ref)
        $error("lq: free_vec_o popcount=%0d != free-ref=%0d",
               popc_lq128(free_vec_o), free_ref);
    end
  end
`endif
`ifndef SYNTHESIS
  // SIM 断言：分配索引当拍必须真空闲（dispatch 信用与实际状态一致）；完成/重发
  // 索引必须是已分配项。I-08 的 split-brain 会在这里立刻暴露。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < 2; l++) begin
        if (mem_wr_en[l] && vld_q[alloc_idx_i[l]])
          $error("lq: alloc idx %0d not free (lane %0d)", alloc_idx_i[l], l);
        if (comp_valid_i[l] && !vld_q[comp_idx_i[l]])
          $error("lq: complete idx %0d not allocated", comp_idx_i[l]);
        // I-7：选择要求 `vld_q=1`，而 alloc 要求 `!vld_q` ⇒ 读地址与同拍分配写口
        // 永不相等（alloc_ready 语义保证）。这里仍逐拍校验，防 alloc_ready 失配。
        if (mem_wr_en[l] && (alloc_idx_i[l] == rpl_sel_idx) && vld_q[rpl_sel_idx])
          $error("lq: rd select idx %0d collides with alloc write (lane %0d)", rpl_sel_idx, l);
      end
      // I-8：`seqq_q` 必须与阵列存储的 seq 逐位一致（seq 是分配后不变的不变量）。
      // 阵列没有 `all_o` 端口：经模型的 SIM-only 后门直接读存储（`(* public_flat_rd *)`
      // `mem`；DC 视图不含该数组，本块也在 `ifndef SYNTHESIS` 内）。
      // VCS 不接受 `(type'(expr)).field`（Error-[SE]），必须先落到临时变量再取字段。
      /* verilator lint_off UNUSEDSIGNAL */
      for (int i = 0; i < ENT; i++) begin
        automatic lsu_lq_entry_t arr_e = lsu_lq_entry_t'(u_mem.mem[i]);
        if (vld_q[i] && (seqq_q[i] !== arr_e.seq))
          $error("lq: seqq_q[%0d]=%0d != array payload seq=%0d",
                 i, seqq_q[i], arr_e.seq);
      end
      /* verilator lint_on UNUSEDSIGNAL */
    end
  end
`endif


endmodule
