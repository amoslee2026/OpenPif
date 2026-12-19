// openpif_bpu_top_train.svh — openpif_bpu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：训练写数据生成、训练写口时序与 uBTB/FJ/BTB/TAGE/ITTAGE 例化
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §3.1、§4、§5、§6、§10、§11
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。

  logic [1:0][2:0]       train_alloc_tbl;

  always_comb begin
    for (int s = 0; s < 2; s++) begin
      train_target[s]   = train_target_full[s][VA_W-1:1];
      // I-25：只有拿到预测快照的样本才训练。快照无效 = 该组在 F1 没有被 BPU 预测
      // （重定向当拍的目标组，`fe_fetch_valid_o` 被 flush 关断），此时既没有
      // provider/ctr，也没有正确的 T0 计数器；用 0 训练会把 T0 写成 1/0，
      // 主动破坏一个正在学习中的计数器。宁可不训练（只损失精度）。
      train_is_cond[s]  = train_vld[s] && train_meta[s].valid &&
                          (train_btype[s] == BPU_BTYPE_COND);
      train_is_jalr[s]  = train_vld[s] && train_meta[s].valid &&
                          (train_btype[s] == BPU_BTYPE_JALR);
      train_tgt_diff[s] = (train_meta[s].pred_target != train_target[s]);
      // 分配目标表：比 provider 长一级（T0 分配进 T1，T4 已最长则不分配）。
      // TAGE 内部还会按「预测错且 u==0」门控，这里只给候选。
      train_alloc_tbl[s] = (train_meta[s].provider < 3'(BPU_TAGE_TABLES))
                           ? (train_meta[s].provider + 3'd1) : 3'd0;
    end
  end

  // 训练写使能：**逐 lane**，只登记 taken 分支（bpu.md §5.1 uBTB「只登记 taken 分支」、
  // §5.2 FTB「每项描述块内至多 2 条 taken 分支」）。
  // 旧实现把 `upd_taken_q[0] | upd_taken_q[1]` 广播到两个 lane：某 lane 未 taken 时也会
  // 写自己的项——条件分支 not-taken 会往 uBTB 装入「恒 taken」项（M-06），也会用
  // 空槽项覆盖 FTB 的另一路。现按 lane 独立门控。
  logic [1:0]      ubtb_wr_vld;
  logic [1:0]      btb_wr_vld;
  logic [1:0]      fj_wr_vld;
  logic [1:0][1:0] ubtb_wr_btype;
  // S3：每槽方向计数的更新源 = **每条已解析的条件分支**（含 not-taken）。
  // 与 `train_is_cond` 不同，这里不要求预测快照有效：方向学习只需要"解析结果"，
  // 而快照缺失恰恰说明该组 F1 没预测过，正是需要学习方向的场合。
  logic [1:0]      ubtb_dir_cond;
// I-P2A（`BPU_V2_UBTB_PREFILL`）：uBTB 兄弟槽预填源（见 uBTB 端口说明）。
  logic [1:0]            ubtb_pf_valid;
  logic [1:0][VA_W-1:0]  ubtb_pf_pc;
  logic [1:0][VA_W-2:0]  ubtb_pf_target;
  logic [1:0][1:0]       ubtb_pf_btype;
  logic [1:0][2:0]       ubtb_pf_off;
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      ubtb_wr_vld[s]   = train_vld[s] & train_taken[s];
      btb_wr_vld[s]    = train_vld[s] & train_taken[s];
      fj_wr_vld[s]     = train_vld[s] & train_taken[s] &
                         (train_btype[s] != BPU_BTYPE_COND);
      ubtb_wr_btype[s] = bpu2ubtype(train_btype[s]);
      ubtb_dir_cond[s] = train_vld[s] & (train_btype[s] == BPU_BTYPE_COND);
      // ---- I-P2A 兄弟槽预填选择（`BPU_V2_UBTB_PREFILL`=0 时整块不生成）----
      //   与下方 BTB 双槽保留同一套校验（同 64 B 行 + off != 本分支 off），
      //   取第一个满足条件的槽。uBTB 侧只在训练写命中的是**新项**且相对槽
      //   空闲时消费；off 相同（同一分支）由 uBTB 的 `!= i_wr_off` 再挡一次。
      if (BPU_V2_UBTB_PREFILL) begin
        logic pf_done;
        ubtb_pf_valid[s]  = 1'b0;
        ubtb_pf_pc[s]     = '0;
        ubtb_pf_target[s] = '0;
        ubtb_pf_btype[s]  = 2'd0;
        ubtb_pf_off[s]    = '0;
        pf_done           = 1'b0;
        for (int k = 0; k < BPU_FTB_SLOTS; k++) begin
          if (!pf_done && train_meta[s].valid &&
              (train_meta[s].line == train_pc[s][VA_W-1:6]) &&
              train_meta[s].btb_slot[k].vld &&
              (train_meta[s].btb_slot[k].off != train_pc[s][3:1])) begin
            pf_done           = 1'b1;
            ubtb_pf_valid[s]  = 1'b1;
            ubtb_pf_pc[s]     = train_pc[s];   // 同 64 B 行 ⇒ tag/set 相同
            ubtb_pf_target[s] = train_meta[s].btb_slot[k].tgt;
            ubtb_pf_btype[s]  = train_meta[s].btb_slot[k].btype;
            ubtb_pf_off[s]    = train_meta[s].btb_slot[k].off;
          end
        end
      end
    end
  end

  // ---- 训练写数据 ---------------------------------------------------------
  logic [1:0][BPU_FTB_W-1:0]     btb_wr_data;
  logic [1:0]                    train_rvc;
  logic [1:0][BPU_ITTAGE_TABLES-1:0][7:0] it_fold;

  always_comb begin
    for (int s = 0; s < 2; s++) begin
      // BTB：整项盲写（tag 来自实测 pc，槽号 pc[3:1]）；
      // 槽 btype 用 2 位 uBTB 编码（与 `ubtype2bpu` 成对），不能截 3 位 btype。
      // PredBtbTwoSlot：把 F3 快照带回的另一个槽一起写回（按 off 排序），否则一个
      // 块内的两条 taken 分支会互相把对方从项里抹掉（旧 RTL 只重建 slot0）。
      // 快照字段未接（core_top 未搬 bpu_meta_t.btb_slot）时 oth_vld=0，退化为旧行为。
      begin
        logic [BPU_FTB_SLOT_W-1:0] sl_new, sl_oth, sl0, sl1;
        logic [2:0]                off_new, off_oth;
        logic                      oth_vld;
        off_new = train_pc[s][3:1];
        sl_new  = bpu_ftb_slot(btb_wr_vld[s], off_new, train_target[s],
                               train_btype[s] == BPU_BTYPE_COND,
                               bpu2ubtype(train_btype[s]));
        sl_oth  = '0;
        off_oth = '0;
        oth_vld = 1'b0;
        for (int k = 0; k < BPU_FTB_SLOTS; k++) begin
          // 归属校验：快照必须来自本分支所在的 64 B 组（同 line + 同块号 = 同一条
          // FTB 项）。否则（ftq_id 复用 / 该组从未回填快照）保留的"另一槽"会把
          // 别的行的分支搬进本项——双槽开启后这是结构性错误（F3 会在非分支地址
          // 上截断并改道，错误路径指令静默退休）。
          if (!oth_vld && BTB_2SLOT_EN && train_meta[s].valid &&
              (train_meta[s].line == train_pc[s][VA_W-1:6]) &&
              train_meta[s].btb_slot[k].vld &&
              (train_meta[s].btb_slot[k].off != off_new)) begin
            sl_oth  = BPU_FTB_SLOT_W'(train_meta[s].btb_slot[k]);
            off_oth = train_meta[s].btb_slot[k].off;
            oth_vld = 1'b1;
          end
        end
        if (oth_vld && (off_oth < off_new)) begin
          sl0 = sl_oth; sl1 = sl_new;
        end else begin
          sl0 = sl_new; sl1 = oth_vld ? sl_oth : '0;
        end
        btb_wr_data[s] = bpu_ftb_entry(train_pc[s][VA_W-1:15], sl0, sl1);
      end
      train_rvc[s] = train_meta[s].rvc;
      for (int t = 0; t < BPU_ITTAGE_TABLES; t++) begin
        it_fold[s][t] = train_meta[s].fold[t][7:0];
      end
    end
  end

  // 删除请求打一拍再送 uBTB（声明前移：实例端口在下方子模块区先用到；
  // 语义不变，纯位置移动）。S3：每块 2 槽后删除必须精确到槽 ⇒ 一并寄存块内 off
  // （`f3_off_q` = 当初 F1 预测的那条分支的半字号，与该次命中的槽一一对应）。
  logic [NB-1:0][VA_W-1:0] ubtb_del_pc_q;
  logic [NB-1:0]           ubtb_del_soft_q;
  logic [NB-1:0]           ubtb_del_vld_q;
  logic [NB-1:0][2:0]      ubtb_del_off_q;

  // ---------------------------------------------------------------------------
  // 子模块实例
  // ---------------------------------------------------------------------------
  openpif_ubtb #(
      .DEL_MODE (BPU_V2_UBTB_DEL_MODE),
      .DIR_SEL  (BPU_V2_UBTB2_DIR)
  ) u_ubtb (
      .clk_i       (clk_i),
      .rst_n       (rst_n),
      .i_l0btb_en  (i_mhcr_l0btb),
      .i_f1_valid  ({NB{i_f1_valid}}),
      .i_rd_idx    (blk_idx),
      .i_rd_tag    (blk_tag),
      .i_rd_base   (i_f1_pc[5:4]),   // I-178：读侧 bank 与写侧同口径
      .o_hit       (ubtb_hit),
      .o_target    (ubtb_target),
      .o_btype     (ubtb_btype),
      .o_ctr       (ubtb_ctr),
      .o_off       (ubtb_off),
      .o_rvc       (ubtb_rvc),
      .i_wr_valid  (ubtb_wr_vld),
      .i_wr_pc     (train_pc),
      .i_wr_target (train_target),
      .i_wr_btype  (ubtb_wr_btype),
      .i_wr_off    ({train_pc[1][3:1], train_pc[0][3:1]}),
      .i_wr_rvc    (train_rvc),
      // I-P2A：兄弟槽预填源 —— 训练快照里"未被本条分支占据"的另一个 FTB 槽
      //   （与 BTB 双槽保留同一套归属校验：同 64 B 行、off != 本分支 off）。
      //   uBTB 内部只在训练写命中的是新项时消费。
      .i_wr_pf_valid  (ubtb_pf_valid),
      .i_wr_pf_pc     (ubtb_pf_pc),
      .i_wr_pf_target (ubtb_pf_target),
      .i_wr_pf_btype  (ubtb_pf_btype),
      .i_wr_pf_off    (ubtb_pf_off),
      .i_dir_valid ({train_vld[1] & ubtb_dir_cond[1], train_vld[0] & ubtb_dir_cond[0]}),
      .i_dir_taken ({train_taken[1], train_taken[0]}),
      .i_del_valid (ubtb_del_vld_q),
      .i_del_pc    (ubtb_del_pc_q),
      .i_del_off   (ubtb_del_off_q),
      .i_del_soft  (ubtb_del_soft_q),
      .i_inval     (i_mcor_l0btb_inv | i_fence_i | i_satp_wr),
      .o_busy      (ubtb_busy),
      .o_slot_hit   (ubtb_slot_hit),
      .o_slot_taken (ubtb_slot_taken),
      .o_slot_off   (ubtb_slot_off),
      .o_slot_dir   (ubtb_slot_dir),
      .o_slot2_hit    (ubtb_slot2_hit),
      .o_slot2_off    (ubtb_slot2_off),
      .o_slot2_target (ubtb_slot2_target)
  );

  openpif_fastjump u_fastjump (
      .clk_i         (clk_i),
      .rst_n         (rst_n),
      .i_en          (i_mhcr_l0btb),
      .i_f1_valid    ({NB{i_f1_valid}}),
      .i_f1_blk_pc   (blk_pc_hi),
      .o_hit         (fj_hit),
      .o_off         (fj_off),
      .o_target      (fj_target),
      .o_pair_vld    (fj_pair_vld),
      .o_pair_target (fj_pair_target),
      .i_wr_valid    (fj_wr_vld),
      .i_wr_pc       (train_pc),
      .i_wr_off      ({train_pc[1][3:1], train_pc[0][3:1]}),
      .i_wr_target   (train_target),
      .i_inval       (i_fence_i | i_satp_wr)
  );

  openpif_btb u_btb (
      .clk_i            (clk_i),
      .rst_n            (rst_n),
      .i_btb_en         (i_mhcr_btb),
      .i_f2_valid       (i_f2_valid),
      .i_f2_pc          (f2_blk_pc),
      .o_f3_valid       (btb_f3_valid),
      .o_f3_way_hit     (btb_way_hit),
      .o_f3_slot_vld    (btb_slot_vld),
      .o_f3_slot_off    (btb_slot_off),
      .o_f3_slot_target (btb_slot_target),
      .o_f3_slot_cond   (btb_slot_cond),
      .o_f3_slot_btype  (btb_slot_btype),
      .o_f3_lru_way     (btb_lru_way),
      .i_wr_valid       (btb_wr_vld),
      .i_wr_pc          (train_pc),
      .i_wr_way         ({train_meta[1].btb_way_vld ? train_meta[1].btb_way[0] : 1'b0,
                          train_meta[0].btb_way_vld ? train_meta[0].btb_way[0] : 1'b0}),
      .i_wr_data        (btb_wr_data),
      .i_inval          (i_mcor_btb_inv),
      .o_busy           (btb_busy)
  );

  openpif_tage #(
      .PER_PC    (TAGE_PC_EN),
      .T0_ALWAYS (BPU_V2_T0_ALWAYS),
      .TAGE_FULL (BPU_V2_TAGE_FULL),
      .TAGE_ALT2 (BPU_V2_TAGE_ALT2)
  ) u_tage (
      .clk_i          (clk_i),
      .rst_n          (rst_n),
      .i_bpe          (i_mhcr_bpe),
      .i_f1_valid     (i_f1_valid),
      .i_f1_pc        (blk_pc),
      .i_f1_off       (f1_off_c),
      .i_fold         (fold_tage),
      .o_f3_valid     (tage_f3_valid),
      .o_f3_dir       (tage_dir),
      .o_f3_provider  (tage_provider),
      .o_f3_alt       (tage_alt),
      .o_f3_conf      (tage_conf),
      .o_f3_prov_ctr  (tage_prov_ctr),
      .o_f3_prov_u    (tage_prov_u),
      .o_f3_alt_ctr   (tage_alt_ctr),
      .o_f3_t0_ctr    (tage_t0_ctr),
      .i_upd_valid    (train_is_cond),
      .i_upd_pc       (train_pc),
      .i_upd_off      (tage_upd_off),
      .i_upd_fold     ({train_meta[1].fold, train_meta[0].fold}),
      .i_upd_taken    (train_taken),
      .i_upd_provider ({train_meta[1].provider, train_meta[0].provider}),
      .i_upd_alt      ({train_meta[1].alt, train_meta[0].alt}),
      .i_upd_prov_ctr ({train_meta[1].prov_ctr, train_meta[0].prov_ctr}),
      .i_upd_prov_u   ({train_meta[1].prov_u, train_meta[0].prov_u}),
      .i_upd_alt_ctr  ({train_meta[1].alt_ctr, train_meta[0].alt_ctr}),
      .i_upd_t0_ctr   ({train_meta[1].t0_ctr, train_meta[0].t0_ctr}),
      .i_upd_alloc_tbl({train_alloc_tbl[1], train_alloc_tbl[0]}),
      .i_bht_inv      (i_mcor_bht_inv),
      .o_busy         (tage_busy)
  );

  openpif_ittage u_ittage (
      .clk_i        (clk_i),
      .rst_n        (rst_n),
      .i_ibpe       (i_mhcr_ibpe),
      .i_f1_valid   (i_f1_valid),
      .i_f1_pc      (blk_pc),
      .i_fold       (fold_ittage),
      .o_f3_valid   (it_f3_valid),
      .o_hit        (it_hit),
      .o_tbl        (it_tbl),
      .o_target     (it_target),
      .i_upd_valid  (train_is_jalr & {train_tgt_diff[1], train_tgt_diff[0]}),
      .i_upd_pc     (train_pc),
      .i_upd_fold   (it_fold),
      .i_upd_tbl    ({train_meta[1].itbl != 3'd0 ? train_meta[1].itbl : 3'd1,
                      train_meta[0].itbl != 3'd0 ? train_meta[0].itbl : 3'd1}),
      .i_upd_target (train_target),
      .i_upd_ctr    ('0),
      .i_inval      (i_mcor_ibp_inv | i_satp_wr),
      .o_busy       (it_busy)
  );
