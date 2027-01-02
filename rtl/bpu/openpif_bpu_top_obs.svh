// openpif_bpu_top_obs.svh — openpif_bpu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：uBTB 逐项失效、F3 预测快照、PMU/调试计数、观测出口与 SIM 断言
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §3.1、§4、§5、§6、§10、§11
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。

  // ---------------------------------------------------------------------------
  // uBTB 逐项删除（bpu.md §5.1）
  //   F1 命中 uBTB（`ubtb_hit_f3_q`）而 F3 定案在方向/目标上与之不一致 ⇒ 该项已
  //   过时，本拍精确失效这一项（写 valid=0），不必等 64 拍 L0BTB_INV 扫掠，也不会
  //   误清同一 bank 其它项。F3 沉默（无 override）时不动，避免把只是方向预测错、
  //   目标仍正确的快预测项丢掉（那是 TAGE 的职责，uBTB 只负责目标/零气泡）。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][VA_W-1:0] ubtb_del_pc;
  logic [NB-1:0]           ubtb_del_vld;
  // I-65B：只对**方向**不一致做软失效。
  //   目标不一致（F1/F3 都判 taken、目标不同）不软化：taken 这件事本身是对的，错误
  //   目标是 E1 一次重定向即可纠正的老问题，把项软掉反而丢掉零气泡预测（实测
  //   CoreMark i1 上"目标不一致也软化"比"只按方向"多 ~7k 拍）。
  //   方向不一致（F1 说 taken、F3 定案不是 taken）才是"这项可能是幽灵项"的证据，
  //   也是当年硬删要防的活锁来源。
  logic [NB-1:0] ubtb_dir_mis;
  logic [NB-1:0] ubtb_del_soft;
  always_comb begin
    ubtb_del_vld = '0;
    ubtb_del_pc  = '0;
    ubtb_dir_mis = '0;
    ubtb_del_soft= '0;
    for (int b = 0; b < NB; b++) begin
      // 失效事件：F3 方向与**同一组**的 F1 命中不一致。不用"目标不一致"：taken 这件
      // 事本身是对的，错误目标是 E1 一次重定向即可纠正，软掉反而丢零气泡。
      // 也不用"F3 的 not-taken 高置信"做门（方案 B 的一种）：实测 CoreMark hp10
      // ITERS=10 会因门太严而活锁（cycle 512,064 退休停涨），故不做置信门。
      // U-5：比较对象必须是同一组的 F1 预测（`f1_taken_f3_q`，与 `f3_taken_v` 严格
      // 同拍）。旧实现取当拍 `o_f1_taken`——那是**两拍后**的下一组；两者只在 F2
      // 停顿时对齐，正常流水下每组都在"跟别的组比方向"，于是条件项被软扣信任度
      // （2 拍即归零）、JAL/JALR/RET 项被硬删（控制流本身没了）。这一处对齐单独
      // 就值 −5.8% 拍（uBTB 命中率与 `taken_without_f1_pred` 同时改善）。
      ubtb_dir_mis[b] = f2_valid_q && (btb_f3_valid || tage_f3_valid || it_f3_valid) &&
                        (f3_taken_v[b] != f1_taken_f3_q[b]);
      ubtb_del_vld[b]  = f3_act_vld && ubtb_hit_f3_q[b] && ubtb_dir_mis[b];
      ubtb_del_pc[b]   = f3_blk_pc_q[b];
      // 该事件是否走"软失效"（只关预测使能）：仅条件分支（btype 0 = COND）；
      // JAL/JALR/RET 的 uBTB 项就是控制流本身，关掉预测会活锁（见 bpu.md §5.1）。
      ubtb_del_soft[b] = (ubtb_btype_f3_q[b] == 2'd0);
    end
  end

  // 删除请求打一拍再送 uBTB：`o_f3_override` 依赖 F1 组合输出 `o_f1_taken`（→ `o_hit`），
  // 而删除写会经写旁路回灌 F1 读比较，直接驱动会形成组合环。寄存一拍只让删除晚
  // 1 个周期生效（仍是逐项失效，不影响 F3 当拍改道）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ubtb_del_vld_q <= '0;
      ubtb_del_pc_q  <= '0;
      ubtb_del_soft_q<= '0;
      ubtb_del_off_q <= '0;
    end else begin
      ubtb_del_vld_q <= ubtb_del_vld;
      ubtb_del_pc_q  <= ubtb_del_pc;
      ubtb_del_soft_q<= ubtb_del_soft;
      ubtb_del_off_q <= f3_off_q;
    end
  end

  // ---------------------------------------------------------------------------
  // 路径过滤（PredGhrSpec / PredRasSpec 共用）
  //   一个 64 B 组里改道块之后的块不会被取指：它们既不能进 GHR，也不能 push/pop
  //   RAS。blk_on_path[b] = "b 之前没有改道"（改道块自己在路径上）。
  // ---------------------------------------------------------------------------
  always_comb begin
    blk_on_path = '0;
    for (int b = 0; b < NB; b++) begin
      if (b == 0) begin
        blk_on_path[b] = 1'b1;
      end else begin
        blk_on_path[b] = blk_on_path[b-1] && !f3_taken_v[b-1];
      end
      hist_f3_ins[b] = blk_on_path[b] && (f3_btype_act[b] == BPU_BTYPE_COND);
      hist_f3_bit[b] = tage_dir[b];
    end
  end

  // ---------------------------------------------------------------------------
  // F3 预测快照（I-25）：训练元数据必须与**产生这条预测**的表状态同源。
  //   * valid 用 snap_vld_f3_q（= F1 拍 i_f1_valid 的两级延迟，与 TAGE 的
  //     f3_valid_q 同源同拍）：重定向当拍 F1 的 valid=0（`fe_fetch_valid_o` 被
  //     flush 关断），该组没有走 F3 预测，快照标记为无效，训练侧退回旧口径。
  //   * provider/alt/ctr/u/t0/itbl 逐块取自 F3 组合结果（块=pc[5:4]，E1 侧同一索引）。
  //   * btb_way 取 F3 命中的 BTB 路：训练写回同一路，避免每次训练都写 way0。
  //   * fold 用 F1 采样值：E1 时重新读 GHR 会得到被后续解析分支改写后的历史。
  // ---------------------------------------------------------------------------
  always_comb begin
    o_f3_meta           = '0;
    o_f3_meta.valid     = snap_vld_f3_q;
    // 归属校验用：本组 64 B 组基址（F3 对齐拍仍有块 A 的块基址）。
    o_f3_meta.line      = f3_blk_pc_q[0][VA_W-1:6];
    o_f3_meta.fold      = snap_fold_f3_q;
    for (int b = 0; b < NB; b++) begin
      // I-69：本块**预测时**的块内半字号（f1_off_c[b] 的两级流水副本）。TAGE 的读
      // 键就是用它算的，训练侧必须拿同一个值重算 ⇒ 随快照带回（→ core_top →
      // bpu_meta_t.off → openpif_tage.i_upd_off）。用 f3_off_q 而不是 FTB 槽 off：
      // 后者是 FTB 表里的实测分支位置，与"本次读表用的键"无关。
      o_f3_meta.blk[b].off         = f3_off_q[b];
      o_f3_meta.blk[b].provider    = tage_provider[b];
      o_f3_meta.blk[b].alt         = tage_alt[b];
      o_f3_meta.blk[b].prov_ctr    = tage_prov_ctr[b];
      o_f3_meta.blk[b].alt_ctr     = tage_alt_ctr[b];
      o_f3_meta.blk[b].prov_u      = tage_prov_u[b];
      o_f3_meta.blk[b].t0_ctr      = tage_t0_ctr[b];
      o_f3_meta.blk[b].itbl        = it_tbl[b];
      o_f3_meta.blk[b].btb_way     = {1'b0, btb_way_hit[b][1]};
      o_f3_meta.blk[b].btb_way_vld = |btb_way_hit[b];
      // PredBtbTwoSlot：把本块 FTB 的两个槽带回训练侧（整项盲写时保留另一槽）
      for (int k = 0; k < BPU_FTB_SLOTS; k++) begin
        o_f3_meta.blk[b].btb_slot[k].vld   = btb_slot_vld[b][k];
        o_f3_meta.blk[b].btb_slot[k].off   = btb_slot_off[b][k];
        o_f3_meta.blk[b].btb_slot[k].tgt   = btb_slot_target[b][k];
        o_f3_meta.blk[b].btb_slot[k].cond  = btb_slot_cond[b][k];
        o_f3_meta.blk[b].btb_slot[k].btype = btb_slot_btype[b][k];
      end
    end
  end

  // ---------------------------------------------------------------------------
  // PMU 事件（表 15.9）与调试计数器
  //   全部事件都取**同一个** E1+1 训练样本（`upd_*` 寄存器：pc/target/taken/btype
  //   与 `pred_taken`/`pred_target` 同拍寄存）。旧实现的方向比较用当拍 E1 样本、
  //   目标比较用上一拍寄存样本，两拍两个分支混算（M-06）。事件因此比 E1 晚 1 拍，
  //   采样粒度不变（每拍至多 2 条）。
  // ---------------------------------------------------------------------------
  logic evt_cond_mispred, evt_cond, evt_ind_mispred, evt_ind;
  logic evt_tgt_mispred, evt_long;

  always_comb begin
    evt_cond_mispred = 1'b0;
    evt_cond         = 1'b0;
    evt_ind_mispred  = 1'b0;
    evt_ind          = 1'b0;
    evt_tgt_mispred  = 1'b0;
    evt_long         = 1'b0;
    for (int s = 0; s < 2; s++) begin
      logic dir_bad;
      dir_bad = (upd_pred_taken_q[s] != upd_taken_q[s]);
      if (upd_vld_q[s] && (upd_btype_q[s] == BPU_BTYPE_COND)) begin
        evt_cond         = 1'b1;
        evt_cond_mispred = dir_bad || (upd_taken_q[s] && upd_target_diff_q[s]);
      end
      if (upd_vld_q[s] &&
          ((upd_btype_q[s] == BPU_BTYPE_JALR) || (upd_btype_q[s] == BPU_BTYPE_RET))) begin
        evt_ind         = 1'b1;
        evt_ind_mispred = upd_target_diff_q[s];
      end
      evt_tgt_mispred = evt_tgt_mispred |
                        (upd_vld_q[s] && upd_taken_q[s] && upd_target_diff_q[s]);
      evt_long = evt_long |
                 (upd_vld_q[s] && upd_taken_q[s] &&
                  (upd_target_q[s][VA_W-1:20] != upd_pc_q[s][VA_W-1:20]));
    end
  end

  always_comb begin
    o_pmu_evt        = '0;
    o_pmu_evt[6'd6] = evt_cond_mispred;
    o_pmu_evt[6'd7] = evt_cond;
    o_pmu_evt[6'd8] = evt_ind_mispred;
    o_pmu_evt[6'd9] = evt_ind;
    o_pmu_evt[6'd27] = evt_tgt_mispred;
    o_pmu_evt[6'd28] = |(o_f3_dir & {NB{i_f2_valid}});
    o_pmu_evt[6'd38] = evt_long;
  end

  logic [31:0] dbg_ubtb_q, dbg_ftb_q, dbg_tage_q, dbg_it_q;
  logic [NB-1:0] ftb_slot_hit;

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      ftb_slot_hit[b] = btb_slot_vld[b][0] && (f3_btype[b] != BPU_BTYPE_NONE);
    end
  end

  // 四个 32 bit **调试**计数器的使能打一拍（2026-12-03，无条件生效）。
  //   `|ubtb_hit` 是 F1 读路径的末端（o_hit），直连 32 bit 增量器的 D 端会让
  //   `→ o_hit → dbg_ubtb_q` 成为块级最差端点之一（0.4 ns 档实测 0.38，§DC 报告）。
  //   使能寄存后该链 = [读路径] 与 [flop → 32 bit 增量器] 两段，互不串联；
  //   计数晚 1 拍（仅调试观测口径，不参与任何功能/架构行为，`o_dbg_*` 无功能消费者）。
  logic [3:0] dbg_en_d, dbg_en_q;
  always_comb begin
    dbg_en_d[0] = |(ubtb_hit & {NB{i_f1_valid}});
    dbg_en_d[1] = |ftb_slot_hit;
    dbg_en_d[2] = evt_cond_mispred;
    dbg_en_d[3] = evt_ind_mispred;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) dbg_en_q <= '0;
    else        dbg_en_q <= dbg_en_d;
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      dbg_ubtb_q <= '0;
      dbg_ftb_q  <= '0;
      dbg_tage_q <= '0;
      dbg_it_q   <= '0;
    end else begin
      if (dbg_en_q[0] && (dbg_ubtb_q != 32'hFFFF_FFFF)) begin
        dbg_ubtb_q <= dbg_ubtb_q + 32'd1;
      end
      if (dbg_en_q[1] && (dbg_ftb_q != 32'hFFFF_FFFF)) begin
        dbg_ftb_q <= dbg_ftb_q + 32'd1;
      end
      if (dbg_en_q[2] && (dbg_tage_q != 32'hFFFF_FFFF)) begin
        dbg_tage_q <= dbg_tage_q + 32'd1;
      end
      if (dbg_en_q[3] && (dbg_it_q != 32'hFFFF_FFFF)) begin
        dbg_it_q <= dbg_it_q + 32'd1;
      end
    end
  end

  assign o_dbg_ubtb_hit       = dbg_ubtb_q;
  assign o_dbg_ftb_hit        = dbg_ftb_q;
  assign o_dbg_tage_mispred   = dbg_tage_q;
  assign o_dbg_ittage_mispred = dbg_it_q;

  always_comb begin
    o_dbg         = '0;
    o_dbg[31:0]   = ghr_obs[31:0];
    o_dbg[63:32]  = {tage_provider, tage_alt, 8'b0};
    o_dbg[95:64]  = {tage_conf, tage_prov_ctr[0], tage_prov_u,
                     tage_t0_ctr[0], ubtb_ctr, 7'b0};
    o_dbg[127:96] = {ih_obs[12:0], ras_unreliable, ras_ovf, ras_ptr,
                     btb_lru_way, fj_pair_vld, 2'(i_e1_br_id)};   // 调试观测：只留低 2 b（位宽固定 32）
  end

`ifndef OPENPIF_CFG_TIMING
  // I-198：观测出口打一拍（无功能消费者，见 o_f3_override 的注释）。
  // TIMING 档（I-F3R）下 `o_f3_override` 已由 f3.svh 的出口寄存器驱动，
  // 此处不再重复寄存（否则与 mux 形成双驱动）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) o_f3_override <= '0;
    else        o_f3_override <= f3_ovr_c;
  end
`endif

  assign o_busy = ubtb_busy | btb_busy | tage_busy | it_busy;

  // 观测点：F1 快预测对、RAS 栈顶与 SUQ 训练流（不参与功能，保留给波形/调试 CSR）
  logic unused_obs;
  always_comb begin
    unused_obs = 1'b0;
    for (int b = 0; b < NB; b++) begin
      unused_obs = unused_obs ^ ^{fj_pair_target[b[0]], ras_top[b],
                                  tage_alt_ctr[b], it_tbl[b]};
    end
    unused_obs = unused_obs ^ ^ghr_obs ^ ^ih_obs ^ ^tage_prov_ctr ^ ^tage_t0_ctr;
    unused_obs = unused_obs ^ ^suq_count ^ suq_empty ^ suq_full ^
                 ^suq_enq_ready ^ ^train_seq ^ ^train_br_id ^ ^train_pc ^
                 ^train_vld ^ ^train_taken ^ ^train_btype ^ ^suq_train_meta;
  end

`ifndef SYNTHESIS
  // ===========================================================================
  // I-187：F1 预测随组携带 tap（SIM-only，**零功能改动**）
  //   目的：判定 A 类（pred_taken=1 但目标错）是
  //     (a) F1 的目标本身错，还是
  //     (b) E1 读到的 `bpu_e1_meta[].pred_target` 不是 F1 当初的预测（FTQ 快照被覆盖）。
  //   消费侧（verification/tb/core 的 `+fe_probe`）用层次路径读：`<bpu>.e1_f1_*`，本段不新增端口、
  //   不接 core_top、不驱动任何预测路径 ⇒ 不带 `+f1t_tap` 时逐拍与基线相同。
  //
  //   几何（按 spec v1.0 的命名，深度按 Main 的修订从 4 加深到 16）：
  //     * 16 项直接映射，写索引 idx = i_f1_pc[9:6]（相邻 16 个 64 B 组互不别名）；
  //     * 每项保存**全宽 line**（pc[38:6]）⇒ 读侧要求 line 相等才算命中，
  //       被更晚的组抢占的项返回 hit=0，消费侧剔除（不会给出错组的预测）；
  //     * 每项 4 块：taken / off / target(VA[38:1])。
  //   为什么 16 项：F1→E1 跨 F2/F3/FTQ/rename/issue，实测组距 10~20 个组；
  //   4 项（spec 初版）命中率过低会把"未命中"误读成"口径不一致"。
  //   时序：F1 写、E1 组合读（同一时钟域，无跨拍握手）。
  // ===========================================================================
  localparam int F1T_DEPTH = 16;
  logic [F1T_DEPTH-1:0][32:0]           f1s_line_q;   // 组基址 pc[38:6]
  logic [F1T_DEPTH-1:0][3:0]            f1s_taken_q;  // 每块 F1 taken 预测
  logic [F1T_DEPTH-1:0][3:0][2:0]       f1s_off_q;    // 每块块内半字号
  logic [F1T_DEPTH-1:0][3:0][VA_W-2:0]  f1s_tgt_q;    // 每块目标 VA[38:1]
  logic                                 f1t_en_q;     // +f1t_tap 电平（寄存一拍）
  // 这 4 个只被 verification/tb/core 的层次引用消费（本文件内不读）⇒ 局部抑制 UNUSEDSIGNAL，
  // 保持全树 lint 告警集合与基线逐条一致。
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]                           e1_f1_hit, e1_f1_taken;
  logic [1:0][2:0]                      e1_f1_off;
  logic [1:0][VA_W-1:0]                 e1_f1_tgt;
  /* verilator lint_on UNUSEDSIGNAL */

  // F1 写：每个 F1 组按 idx=pc[9:6] 直接映射写入 4 块
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) f1t_en_q <= 1'b0;
    else        f1t_en_q <= $test$plusargs("f1t_tap");
    if (i_f1_valid) begin
      f1s_line_q[i_f1_pc[9:6]] <= i_f1_pc[VA_W-1:6];
      for (int b = 0; b < NB; b++) begin
        f1s_taken_q[i_f1_pc[9:6]][b] <= o_f1_taken[b];
        f1s_off_q  [i_f1_pc[9:6]][b] <= o_f1_off[b];
        f1s_tgt_q  [i_f1_pc[9:6]][b] <= o_f1_target[b][VA_W-1:1];
      end
    end
  end

  // E1 读：按 line 全宽匹配（含块号 pc[5:4] 选块）
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      automatic logic [3:0] fidx = i_e1_pc[s][9:6];
      automatic logic [1:0] fblk = i_e1_pc[s][5:4];
      automatic logic       fhit = f1t_en_q && i_e1_br_valid[s] &&
                                   (f1s_line_q[fidx] == i_e1_pc[s][VA_W-1:6]);
      e1_f1_hit[s]   = fhit;
      e1_f1_taken[s] = fhit && f1s_taken_q[fidx][fblk];
      e1_f1_off[s]   = f1s_off_q[fidx][fblk];
      e1_f1_tgt[s]   = {f1s_tgt_q[fidx][fblk], 1'b0};
    end
  end
`endif

`ifdef SIM
  // 端口契约 5：`i_f1_pc` 必须是 **64 B 组基址**。uBTB 的 bank 号由
  // `blk_pc[b] = i_f1_pc + 16*b` 推出、fastjump 直接按 `pc[VA-1:4]` 全相联比较，
  // 传入未对齐 PC 会把行尾块映射到下一行（如 0x914+48 = 0x944 命中 0x946 的分支，
  // 组内截断点被前移 16 B，I-30）。这里在源头兜住，接线回退立刻报错。
  always_comb begin
    if (i_f1_valid && (i_f1_pc[5:0] != 6'd0))
      $error("bpu_top: i_f1_pc=%h 不是 64 B 组基址（端口契约 5）", i_f1_pc);
  end

  // ---------------------------------------------------------------------------
  // I-69：TAGE_PC 的**读/写同源**不变量（时钟沿断言）
  //   读（预测）侧：TAGE/T0 的索引与标签混入 `off = f1_off_c[b]` —— uBTB 命中时是
  //     该项存的 off（实测 pc[3:1] 写进去的），未命中时是快跳对 off / 0。
  //   写（训练）侧：必须用同一个 off（F3 快照 `blk[b].off` → core_top →
  //     `bpu_meta_t.off` → `openpif_tage.i_upd_off`）；用实测 `pc[3:1]` 就是 I-65
  //     的"读 A 项、写 B 项"。
  //   A1  meta.off == 该块 F1 读侧的 off（独立 2 级采样，不复用 f3_off_q）
  //   A2  uBTB 命中时 meta.off == 该项存储的 off（另一条独立 2 级采样链）
  //   A3  训练口 off == 训练元数据 off（"改回实测 pc[3:1]"的变异守卫）
  // 传递链：A1/A2 ⇒ F3 快照里的 off 就是 F1 读表用的那一个；A3 ⇒ 训练写口用的是
  // 快照里的 off。F3→E1 是 core_top 的**逐字段结构体搬运**（与 provider/ctr/fold
  // 同一条通路，IR-6 新增一行），不在此处重复断言：E1 到达时刻同一 64 B 行可能已被
  // 重新取指且 uBTB 项的 off 变了（实测 0x8000210 的 blk0 在 0↔7 抖动），逐拍比对
  // 会假报；那一段的正确性由 IR-6 的逐字段搬运 + 本文件 A3 共同保证。
  // 全部只在 SIM 下存在（与端口契约 5 的检查同一开关），不改任何功能拍。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][2:0] pred_off_f2_q, pred_off_f3_q;   // A1：f1_off_c 的 2 级副本
  logic [NB-1:0][2:0] ubtoff_f2_q,  ubtoff_f3_q;      // A2：uBTB 项 off 的 2 级副本
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      pred_off_f2_q <= '0;
      pred_off_f3_q <= '0;
      ubtoff_f2_q   <= '0;
      ubtoff_f3_q   <= '0;
    end else begin
      pred_off_f2_q <= f1_off_c;
      pred_off_f3_q <= pred_off_f2_q;
      ubtoff_f2_q   <= ubtb_off;
      ubtoff_f3_q   <= ubtoff_f2_q;
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      // ---- A1 / A2：F3 拍（本拍 o_f3_meta 就是这一组的快照）----
      for (int b = 0; b < NB; b++) begin
        if (snap_vld_f3_q && (o_f3_meta.blk[b].off !== pred_off_f3_q[b]))
          $error("A1 tage_pc: blk%0d meta.off=%0d != F1 读侧 off=%0d（读写不同源）",
                 b, o_f3_meta.blk[b].off, pred_off_f3_q[b]);
        if (ubtb_hit_f3_q[b] && (o_f3_meta.blk[b].off !== ubtoff_f3_q[b]))
          $error("A2 tage_pc: blk%0d meta.off=%0d != uBTB 项存的 off=%0d",
                 b, o_f3_meta.blk[b].off, ubtoff_f3_q[b]);
      end
      // ---- A3：训练写口（取**子模块端口上真正的值**，而不是本地 assign 的线；
      //      否则"把端口连接改回 train_pc[3:1]"这种变异会在本地线上看不出来）----
      for (int s = 0; s < 2; s++) begin
        if (train_is_cond[s] && (u_tage.i_upd_off[s] !== train_meta[s].off))
          $error("A3 tage_pc: lane%0d 训练 off=%0d != meta.off=%0d（改回实测 pc[3:1]？）",
                 s, u_tage.i_upd_off[s], train_meta[s].off);
      end
    end
  end
`endif

