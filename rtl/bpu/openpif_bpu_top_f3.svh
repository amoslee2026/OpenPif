// openpif_bpu_top_f3.svh — openpif_bpu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：F3 定案（方向/目标/掩码/路预测/RAS 动作）与历史/RAS 训练更新
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §3.1、§4、§5、§6、§10、§11
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。

  // 历史：E1 当拍移入（每拍最多 2 条；模块支持 4 条）
  logic [NB-1:0]           hist_vld, hist_cond, hist_taken, hist_ind;
  logic [NB-1:0][VA_W-2:0] hist_tgt;

  always_comb begin
    hist_vld   = '0;
    hist_cond  = '0;
    hist_taken = '0;
    hist_ind   = '0;
    hist_tgt   = '0;
    for (int s = 0; s < 2; s++) begin
      hist_vld[s]   = i_e1_br_valid[s] & ~i_trap_flush;
      hist_cond[s]  = i_e1_btype[s] == BPU_BTYPE_COND;
      hist_taken[s] = i_e1_taken[s];
      hist_ind[s]   = i_e1_btype[s] == BPU_BTYPE_JALR;
      hist_tgt[s]   = i_e1_target[s][VA_W-1:1];
    end
  end

  // F3 预测侧历史插入（PredGhrSpec）：只插预测路径上的条件分支。
  // blk_on_path[b] = 本块之前没有改道（A→D 顺序），改道块自身仍在路径上。
  logic [NB-1:0] hist_f3_ins, hist_f3_bit, blk_on_path;
  logic [NB-1:0][BPU_BR_ID_W-1:0] hist_upd_br_id;
  logic [NB-1:0] hist_upd_fb;
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      hist_upd_br_id[s] = i_e1_br_id[s];
      // PredGhrSpec 下预测侧已插入的分支不再重复插；只有"该组没有预测快照"
      // （meta.valid=0，重定向首组常见）的样本在这里补插。
      hist_upd_fb[s]    = ~i_e1_meta[s].valid;
    end
    hist_upd_br_id[3:2] = '0;
    hist_upd_fb[3:2]    = '0;
  end

  // "本次 F3 侧效应有效"：快照有效 **且** 该 F1 索引是真前进（不是停顿拍对同一个
  // 组的重复索引）。见上方 U-2 说明；只用于 RAS/GHR/uBTB 的副作用，预测输出不变。
  // 声明必须早于 `u_hist` 的端口连接（VCS 会为先用者建隐式线网 ⇒ IPDW 重复声明）。
  logic                f3_act_vld;
  assign f3_act_vld = snap_vld_f3_q && f1_adv_f3_q;

  openpif_hist #(
      .HIST_FIX (BPU_V2_HIST_FIX),
      .GHR_SPEC (BPU_V2_GHR_SPEC)
  ) u_hist (
      .clk_i           (clk_i),
      .rst_n           (rst_n),
      .i_upd_valid     (hist_vld),
      .i_upd_cond      (hist_cond),
      .i_upd_taken     (hist_taken),
      .i_upd_indirect  (hist_ind),
      .i_upd_target    (hist_tgt),
      .i_upd_seq       ({4'd0, 4'd0, i_e1_seq[1], i_e1_seq[0]}),
      .i_upd_br_id     (hist_upd_br_id),
      .i_upd_fb        (hist_upd_fb),
      .i_f3_vld        (f3_act_vld),
      .i_f3_ins        (hist_f3_ins),
      .i_f3_bit        (hist_f3_bit),
      .o_fold_tage     (fold_tage),
      .o_fold_ittage   (fold_ittage),
      .o_ghr           (ghr_obs),
      .o_ih            (ih_obs),
      .i_chk_valid     (i_chk_valid),
      .i_chk_br_id     (i_chk_br_id),
      .i_restore_valid (i_restore_valid),
      .i_restore_br_id (i_restore_br_id),
      .i_restore_seq   (i_restore_seq),
      .i_clear         (i_satp_wr)
  );

  // RAS 更新源
  //   * PredRasSpec（candidate B）：F3 定案拍按预测的 call/ret 动作 push/pop，
  //     同一组内按 A→D 顺序（RAS 模块本身支持 4 动作/拍）。链接地址 = 块基址
  //     + 2*off + 指令长度；长度用 uBTB 记录的 RVC 位（pc+2 / pc+4）。
  //     局限（接口请求 2）：JALR 的 call 属性在 F3 不可知，因此只有 JAL 被 push，
  //     JALR 链接调用不 push；这是与旧实现相同的分类口径，只是提前到预测侧。
  //   * 旧实现：E1+1 的实测 call/ret 驱动（lane0/lane1 对应槽 0/1）。
  //   链接地址按 VA[38:1] 计：pc+2 加 1，pc+4 加 2（M-05）。
  // F3 定案方向（声明前移：下方 RAS 组合块先用后本文件末段 F3 组合块再赋值；
  // 语义不变，纯位置移动）。
  logic [NB-1:0]      f3_taken_v;
  // f3_btype_act 同样先用后赋值（下方 RAS 组合块先用，赋值留在 F3 定案块），
  // 故声明前移到此处：纯位置移动，语义不变。
  logic [NB-1:0][2:0] f3_btype_act;
  always_comb begin
    ras_push      = '0;
    ras_pop       = '0;
    ras_push_addr = '0;
    if (BPU_V2_RAS_SPEC) begin
      for (int b = 0; b < NB; b++) begin
        ras_push[b] = f3_act_vld && blk_on_path[b] && f3_taken_v[b] &&
                      (f3_btype_act[b] == BPU_BTYPE_JAL);
        ras_pop[b]  = f3_act_vld && blk_on_path[b] && f3_taken_v[b] &&
                      (f3_btype_act[b] == BPU_BTYPE_RET);
        ras_push_addr[b] = f3_blk_pc_q[b][VA_W-1:1] +
                           (VA_W-1)'(f3_off_q[b]) +
                           (f3_rvc_q[b] ? (VA_W-1)'(1) : (VA_W-1)'(2));
      end
    end else begin
      for (int s = 0; s < 2; s++) begin
        ras_push[s]      = upd_vld_q[s] && upd_call_ret_q[s][0];
        ras_pop[s]       = upd_vld_q[s] && upd_call_ret_q[s][1];
        ras_push_addr[s] = upd_pc_q[s][VA_W-1:1] +
                           (upd_rvc_q[s] ? {{(VA_W-2){1'b0}}, 1'b1}
                                         : {{(VA_W-3){1'b0}}, 2'd2});
      end
    end
  end

  // 见 u_ras 端口的说明（I-624）：投机 RAS 动作与链接地址打一拍。
  //   I-624T（2026-12-11）：本寄存从 `OPENPIF_CFG_TIMING` 专属改为**两档都生效**
  //   ——块级 400 ps 实测这一段的 `i_push → ras_pair(9-case) → ptr → 阵列读 →
  //   o_top` 占 bpu 块 reg→out 48 级里的 20 级（0.146→0.332 ns，186 ps），
  //   是 `u_tage/tag_f3_q → o_f3_br_mask` 的主段。打一拍后该链在块内寄存器闭合，
  //   出口只剩 `o_top → 目标 mux → 掩码`。语义：投机 push/pop/链接地址晚 1 拍
  //   生效（RAS 只是预测器，E1 实测路径兜底；重定向拍 `i_restore_valid` 清栈
  //   优先于迟到动作，被清掉的动作本就是错误路径的投机）。PERF 档 CPI 代价以
  //   CoreMark i10 实测为准（见 reports/timing/logic-level-20261211.md）。
  logic [NB-1:0]             ras_push_q, ras_pop_q;
  logic [NB-1:0][VA_W-2:0]   ras_push_addr_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ras_push_q      <= '0;
      ras_pop_q       <= '0;
      ras_push_addr_q <= '0;
    end else begin
      ras_push_q      <= ras_push;
      ras_pop_q       <= ras_pop;
      ras_push_addr_q <= ras_push_addr;
    end
  end
`ifdef OPENPIF_CFG_TIMING
  // I-F3R（时序，块级 0.4 ns 主锥之一）：F3 定案束的组合出口打一拍再出块。
  //   基线锥：`u_tage/tag_f3_q → 命中 → 槽选择（f3_sel_*）→ 目标 mux/39 bit
  //   比较 → o_f3_br_mask`（块级 reg→out 实测 49 级、−115.6 ps）；出块后经
  //   core_top 直达 fetch 的 loop-fill 消费锥（`bpu_f3_br_mask_i →
  //   b1_contig_st_reg` 55 级、−189.9 ps）。打一拍后 49 级锥在块内寄存器闭合，
  //   出口只剩 reg→out；消费侧（fetch_top 的 `fif_*` 拍 + fetch_pipe 的快照窗口）
  //   同步后移一拍。出口寄存值在拍 T 描述 `bpu_f1_line_pc[T-3]`（晚 3 拍的组），
  //   故 core_top 的组基址影子取晚 3 拍 `bpu_f3_shadow3_pc_q`（与出口寄存值同组）；
  //   `bpu_f3_valid_i` 取与 `o_f3_dir` 同拍成立的 `bpu_f2_valid_q`（见 bpu_top
  //   头部契约 2 / core_top 的 I-F3R 声明与连线注释）。
  //   PERF 档不寄存（逐位不变）。`o_f3_way_pred`/`o_f3_ras_action` 的消费方
  //   （L1I way 提示 / E1 记账）不在这两条锥上，保持组合、相位差 1 拍无害。
`endif
  // I-F3R：组合出口中间量在两档都存在（TIMING 档经出口寄存器送出，PERF 档
  // 直接 assign），故声明移出 `ifdef`，由下方 RAS/F3 组合块统一赋值。
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]  f3_tgt_c;
  logic [1:0][BPU_MASK_W-1:0]             f3_mask_c;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]       f3_slots_c;
  logic [BPU_FETCH_BLOCKS-1:0]            f3_ovr_c;       // I-198 + I-F3R
`ifdef OPENPIF_CFG_TIMING
  logic [BPU_FETCH_BLOCKS-1:0]            f3_dir_c;
  logic [BPU_FETCH_BLOCKS-1:0]            f3_dir_q;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]  f3_tgt_q;
  logic [1:0][BPU_MASK_W-1:0]             f3_mask_q;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]       f3_slots_q;
  logic [BPU_FETCH_BLOCKS-1:0]            f3_ovr_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f3_dir_q   <= '0;
      f3_tgt_q   <= '0;
      f3_mask_q  <= '0;
      f3_slots_q <= '0;
      f3_ovr_q   <= '0;
    end else begin
      f3_dir_q   <= f3_dir_c;
      f3_tgt_q   <= f3_tgt_c;
      f3_mask_q  <= f3_mask_c;
      f3_slots_q <= f3_slots_c;
      f3_ovr_q   <= f3_ovr_c;
    end
  end
  assign o_f3_dir       = f3_dir_q;
  assign o_f3_target    = f3_tgt_q;
  assign o_f3_br_mask   = f3_mask_q;
  assign o_f3_br_slots  = f3_slots_q;
  assign o_f3_override  = f3_ovr_q;
`else
  assign o_f3_dir       = f3_taken_v;
  assign o_f3_target    = f3_tgt_c;
  assign o_f3_br_mask   = f3_mask_c;
  assign o_f3_br_slots  = f3_slots_c;
  // I-198：`o_f3_override` 在 PERF 档由 openpif_bpu_top_obs 的观测寄存器驱动
  // （见 obs.svh 的 I-198 段），此处不再 assign，避免与观测寄存器双驱动。
`endif


  openpif_ras #(
      .KEEP_ON_NO_CHK (BPU_V2_RAS_KEEP)
  ) u_ras (
      .clk_i           (clk_i),
      .rst_n           (rst_n),
      .i_ras_en        (i_mhcr_rs),
      // I-624T：投机动作与链接地址经一级寄存器后送 u_ras（两档一致，理由见上）。
      //   打一拍后该链拆成 [F3 组合 → 3 组 flop] + [flop → RAS 复合] 两段。
      .i_push          (ras_push_q),
      .i_pop           (ras_pop_q),
      .i_push_addr     (ras_push_addr_q),
      .o_top           (ras_top),
      .o_ovf           (ras_ovf),
      .o_ptr           (ras_ptr),
      .o_unreliable    (ras_unreliable),
      .i_chk_valid     (i_chk_valid),
      .i_chk_br_id     (i_chk_br_id),
      .i_restore_valid (i_restore_valid),
      .i_restore_br_id (i_restore_br_id),
      .i_inval         (i_mcor_ras_inv | i_satp_wr)
  );

  // ---------------------------------------------------------------------------
  // F3：方向/目标/掩码/路预测/RAS 动作
  //   taken：cond 用 TAGE；JAL/JALR/RET 恒 taken。
  //   目标：RET→RAS；JALR→ITTAGE（miss 用 FTB 槽）；其余→FTB 槽。
  //
  // 双槽契约（BTB_2SLOT）：每个块只有**一个**方向预测（TAGE 按 F1 的块内槽号
  //   `f3_off_q` 索引），所以 F3 的方向、块内槽号 off、target、掩码必须取自
  //   **同一个** FTB 槽。旧实现固定取 slot0：训练保留 slot1 之后，slot0 不一定
  //   是 TAGE 预测的那条分支（uBTB 记的是最近一次 taken 的分支），方向与
  //   off/target 错配会把组截断在错误的分支上。
  //   双槽时按 off 升序取第一条"可采信 taken"的槽：cond 槽仅在它是 F1 预测的
  //   那条（off == f3_off_q）时采信 `tage_dir`，否则方向未知、不参与截断；无条件
  //   槽恒 taken。这就是 bpu.md §8.4「slot0 的 cond 分支 not-taken 才轮到 slot1」
  //   ——slot1 第一次真正到达交付边界（落点/目标都按槽自己的值）。
  //   单槽（含 BTB_2SLOT=0）完全沿用旧口径，保证已交付行为逐位不变。
  // ---------------------------------------------------------------------------
  logic [NB-1:0]           f3_sel_v;      // 选中一个真实 FTB 槽（否则走旧回退）
  logic [NB-1:0][2:0]      f3_sel_off;
  logic [NB-1:0][2:0]      f3_sel_btype;
  logic [NB-1:0][VA_W-2:0] f3_sel_tgt;
  logic [NB-1:0]           f3_sel_taken;
  // I-F3T（0.4 ns，纯重排、语义逐位不变）：`taken_k` 需要的"目标是否为 0"在
  //   **表项寄存器输出**上就归约成 1 bit/槽（`btb_slot_tgt_nz`/`it_tgt_nz`/
  //   `f1_tgt_nz`），F3 定案只对这 1 bit 做 mux。原实现走
  //   `tag_f3_q → … → 39 bit 目标 mux → 39 bit `tgt != '0` → mask`，
  //   最后那段全宽比较（块级 reg→out 尾段 4 级）被整段摘掉；`tgt` 本身仍按原式
  //   算给 `o_f3_target`，两者同拍、同值。
  logic [NB-1:0]           f3_sel_is1;    // 选中的是 slot1（否则 slot0）
  logic [NB-1:0][1:0]      btb_slot_tgt_nz;
  logic [NB-1:0]           f1_tgt_nz;
  logic [NB-1:0]           it_tgt_nz;
  logic [NB-1:0]           f3_sel_tgt_nz;
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      btb_slot_tgt_nz[b][0] = |btb_slot_target[b][0];
      btb_slot_tgt_nz[b][1] = |btb_slot_target[b][1];
      f1_tgt_nz[b]          = |f1_target_c[b];
      it_tgt_nz[b]          = |it_target[b];
    end
  end
  always_comb begin
    for (int b = 0; b < NB; b++)
      f3_sel_tgt_nz[b] = btb_slot_tgt_nz[b][f3_sel_is1[b]];
  end


  // 单个槽的方向：无条件槽恒 taken；cond 槽只有"就是 TAGE 索引的那条分支"
  // 才拿到方向，否则未知（按 not-taken 处理，由 E1 校正）。
  function automatic logic f3_slot_taken(input logic cmp_off_eq, input logic cond,
                                         input logic dir, input logic any_slot);
    return any_slot && (!cond || (cmp_off_eq && dir));
  endfunction

  always_comb begin
    f3_sel_v     = '0;
    f3_sel_off   = '0;
    f3_sel_btype = '0;
    f3_sel_tgt   = '0;
    f3_sel_taken = '0;
    f3_sel_is1   = '0;
    for (int b = 0; b < NB; b++) begin
      logic t0, t1;
      t0 = 1'b0;
      t1 = 1'b0;
      if (btb_slot_vld[b][0] && btb_slot_vld[b][1]) begin
        // 双槽：按 off 升序（slot0.off < slot1.off）取第一条可采信 taken 的槽。
        t0 = f3_slot_taken(btb_slot_off[b][0] == f3_off_q[b],
                           btb_slot_cond[b][0], tage_dir[b], 1'b1);
        t1 = f3_slot_taken(btb_slot_off[b][1] == f3_off_q[b],
                           btb_slot_cond[b][1], tage_dir[b], 1'b1);
        if (t0) begin
          f3_sel_v[b]     = 1'b1;
          f3_sel_off[b]   = btb_slot_off[b][0];
          f3_sel_btype[b] = btb_slot_cond[b][0] ? BPU_BTYPE_COND
                                                : ubtype2bpu(btb_slot_btype[b][0]);
          f3_sel_tgt[b]   = btb_slot_target[b][0];
          f3_sel_taken[b] = 1'b1;
        end else if (t1) begin
          f3_sel_v[b]     = 1'b1;
          f3_sel_is1[b]   = 1'b1;
          f3_sel_off[b]   = btb_slot_off[b][1];
          f3_sel_btype[b] = btb_slot_cond[b][1] ? BPU_BTYPE_COND
                                                : ubtype2bpu(btb_slot_btype[b][1]);
          f3_sel_tgt[b]   = btb_slot_target[b][1];
          f3_sel_taken[b] = 1'b1;
        end else if (BPU_V2_DELIVER_TAKEN && tage_dir[b]) begin
          // R1/I-594 投递层单向：TAGE 判 taken，但**没有任何槽与 F1 的 off 匹配**
          //   （走到这里的充要条件：两条都是 cond 槽，且 `btb_slot_off != f3_off_q`
          //   —— tage_dir=1 时 off 匹配的 cond 槽必然已由 t0/t1 采信）。
          //   旧口径在此沉默 ⇒ TAGE 的 taken 被丢弃（cond_dir 一半的损失来源）。
          //   新口径按程序序落**最早的有效槽**（训练保证 slot0.off < slot1.off）：
          //   FTB 槽只登记**实际 taken 过**的分支，其 off/target 可靠；方向归 TAGE、
          //   落点归 FTB，两者不互相覆盖。
          f3_sel_v[b]     = 1'b1;
          f3_sel_off[b]   = btb_slot_off[b][0];
          f3_sel_btype[b] = btb_slot_cond[b][0] ? BPU_BTYPE_COND
                                                : ubtype2bpu(btb_slot_btype[b][0]);
          f3_sel_tgt[b]   = btb_slot_target[b][0];
          f3_sel_taken[b] = 1'b1;
        end
        // 两条 cond 都判 not-taken 且 TAGE 也判 not-taken：F3 不表态（保留 F1 预测），
        // 与单槽旧行为一致。
      end else if (btb_slot_vld[b][0]) begin
        // 单槽：旧口径（COND 直接用 tage_dir，不要求 off 匹配）。
        f3_sel_v[b]     = 1'b1;
        f3_sel_off[b]   = btb_slot_off[b][0];
        f3_sel_btype[b] = btb_slot_cond[b][0] ? BPU_BTYPE_COND
                                              : ubtype2bpu(btb_slot_btype[b][0]);
        f3_sel_tgt[b]   = btb_slot_target[b][0];
        f3_sel_taken[b] = (f3_sel_btype[b] == BPU_BTYPE_COND) ? tage_dir[b] : 1'b1;
      end else if (btb_slot_vld[b][1]) begin
        // 只有 slot1 有效（训练写不应产生，防御性处理）：与单槽同口径。
        f3_sel_v[b]     = 1'b1;
        f3_sel_is1[b]   = 1'b1;
        f3_sel_off[b]   = btb_slot_off[b][1];
        f3_sel_btype[b] = btb_slot_cond[b][1] ? BPU_BTYPE_COND
                                              : ubtype2bpu(btb_slot_btype[b][1]);
        f3_sel_tgt[b]   = btb_slot_target[b][1];
        f3_sel_taken[b] = (f3_sel_btype[b] == BPU_BTYPE_COND)
                          ? (btb_slot_off[b][1] == f3_off_q[b]) && tage_dir[b] : 1'b1;
      end
    end
  end

  // 没有选中槽（本块无 FTB 项，或两条 cond 都判 not-taken）：F3 不表态。
  // 旧实现回退到 `f2_btype_q`/`f2_off_q`（比 F3 组**晚一组的下一组**数据）与
  // `f1_target_c`（当前 F1 组的 uBTB 目标）：三者不同源。BTB_2SLOT 开启后该路径
  // 实测产生 "btype=JAL、target=0" 的 F3 改道（双 cond 槽都判 not-taken 时
  // `sel_v=0`），mask 落在**下一组**的 off 上——该 off 在本组未必是分支，
  // 于是改道没有任何已交付分支可校验，错误路径指令进入 ROB 并退休
  // （i1：0x80000000..0xc0 的非法指令触发 mcause=2、mtvec=0 ⇒ 陷阱死循环）。
  // F1 自己的预测已经覆盖"无 FTB 项"的情形，F3 沉默即可。
  // I-174：F3 改道的目标必须来自"真实登记过的地址"。RAS 空/不可信时 `o_top`
  // 恒 0、ITTAGE 的未初始化项 target=0、无槽时退回的 F1 uBTB 目标也可能为 0
  // ——这些情况一律不许出 taken 改道，否则取指会被打到地址 0（实测 CoreMark
  // 每 ~2.5k 拍一次改道 0，副产物是一整页 BOOTROM 取指 + OOB 访问）。
  // 判据放在**目标 mux 之后**（`taken && tgt==0 ⇒ taken=0`）：这里 `taken` 只喂
  // `o_f3_br_mask`，不喂 RAS 的 push/pop 组合块；若把 `ras_top` 拉进 `f3_taken_v`
  // 的门控，会形成 `f3_taken_v → ras_pop → ptr_nxt → o_top → f3_taken_v` 的组合环
  // （lint 实测 3 条 UNOPTFLAT）。没有 mask 位时 fetch_pipe 的 f3_pick 不会采信。
  logic [NB-1:0][2:0] f3_btype;
  logic [NB-1:0][2:0] f3_off;
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      if (f3_sel_v[b]) begin
        f3_btype[b]   = f3_sel_btype[b];
        f3_off[b]     = f3_sel_off[b];
        f3_taken_v[b] = f3_sel_taken[b];
      end else if (BTB_2SLOT_EN) begin
        // 双槽：没有可采信槽 ⇒ 沉默（见上面的注释）。旧回退的
        // "F2 拍 btype/off + F1 uBTB 目标" 会产生不可校验的改道。
        f3_btype[b]   = BPU_BTYPE_NONE;
        f3_off[b]     = '0;
        f3_taken_v[b] = 1'b0;
      end else begin
        // 单槽（含 BTB_2SLOT=0）：完全沿用已交付口径，逐位不变。
        f3_btype[b] = f2_btype_q[b];
        f3_off[b]   = f2_off_q[b];
        unique case (f3_btype[b])
          BPU_BTYPE_COND: f3_taken_v[b] = tage_dir[b];
          BPU_BTYPE_JAL:  f3_taken_v[b] = 1'b1;
          BPU_BTYPE_JALR: f3_taken_v[b] = 1'b1;
          BPU_BTYPE_RET:  f3_taken_v[b] = 1'b1;
          default:        f3_taken_v[b] = 1'b0;
        endcase
      end
    end
  end
  // o_f3_dir 由上面的 I-F3R 出口段统一 assign（两档都覆盖），此处不再直连。

  // 预测侧动作（PredRasSpec / PredGhrSpec）用的块类型：与 F3 定案**严格同拍**。
  // 双槽无选中槽 = 本块没有可采信的 taken 分支，不插入历史、不做 RAS 动作；
  // 单槽保持旧口径（f3_btype_q），保证已交付行为逐位不变。
  // 声明已前移到本文件 RAS 组合块之前（先声明后使用）。
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      if (f3_sel_v[b])            f3_btype_act[b] = f3_sel_btype[b];
      else if (BTB_2SLOT_EN)      f3_btype_act[b] = BPU_BTYPE_NONE;
      else                        f3_btype_act[b] = f3_btype_q[b];
    end
  end

  always_comb begin
    f3_tgt_c        = '0;
    f3_mask_c       = '0;
    f3_slots_c      = '0;
    o_f3_way_pred   = '0;
    o_f3_ras_action = '0;

    for (int b = 0; b < NB; b++) begin
      logic            taken;
      logic            taken_k;   // taken 且目标非 0（只用于改道掩码/RAS 动作）
      logic            tgt_nz;    // I-F3T：目标非 0（1 bit，按来源预归约）
      logic [VA_W-1:0] tgt;
      logic [2:0]      off;
      taken  = 1'b0;
      tgt_nz = 1'b1;
      tgt   = f2_blk_pc_q[b] + VA_W'(4);
      off   = f3_off[b];

      taken = f3_taken_v[b];
      // 目标一律取"被采信的那个槽"自己的 target；无槽时退回 F1 的 uBTB 目标
      // （旧口径，仅观测/兜底）。
      if (f3_btype[b] == BPU_BTYPE_COND) begin
        if (taken) begin
          tgt = {f3_sel_v[b] ? f3_sel_tgt[b] : f1_target_c[b], 1'b0};
        end
      end else if (f3_btype[b] == BPU_BTYPE_JAL) begin
        taken = 1'b1;
        tgt   = {f3_sel_v[b] ? f3_sel_tgt[b] : f1_target_c[b], 1'b0};
      end else if (f3_btype[b] == BPU_BTYPE_JALR) begin
        taken = 1'b1;
        tgt   = it_hit[b] ? {it_target[b], 1'b0}
                          : {f3_sel_v[b] ? f3_sel_tgt[b] : f1_target_c[b], 1'b0};
      end else if (f3_btype[b] == BPU_BTYPE_RET) begin
        taken = 1'b1;
        // I-174：RAS 空/不可信时 `o_top` 恒 0（openpif_ras 的 ptr==0 / unreliable
        // 通路），直接拿来当目标会把取指改道到地址 0。此时退回该 RET 槽训练时
        // 记录的真实返回目标（FTB slot target）；连槽都没有才退回 F1 的 uBTB 目标。
        // 三者都是"真实登记过的地址"，不会再产生 0 目标。
        tgt   = (ras_top[b] != '0) ? {ras_top[b], 1'b0}
                          : (f3_sel_v[b] ? {f3_sel_tgt[b], 1'b0}
                                         : {f1_target_c[b], 1'b0});
      end

      // I-174：算出 0 目标 ⇒ 本块不出 taken 改道（o_f3_br_mask 不置位，fetch_pipe
      // 的 f3_pick 便不会采信；F1 预测与 E1 校正接管）。
      //   * 判据只进 `taken_k`（改道掩码/RAS 动作）——`o_f3_override` 是纯观测出口，
      //     继续用未抑制的 `taken`；
      //   * I-F3T：判据从"39 bit 目标 mux 之后做全宽比较"改成"按来源选 1 bit"
      //     （`tgt_nz`）。逐位等价：`tgt` 恒为 `{来源值, 1'b0}`，故 `tgt != 0`
      //     ⇔ `|来源值`；四个来源的归约位都是表项/寄存器输出的纯函数，与 `tgt`
      //     的 mux 结构一一对应。这样 39 bit mux 不再串进 mask 锥。
      //     RET 的 `ras_top != 0` 仍留在本拍（它是 RAS 读出值的 38 bit 归约），
      //     但不再需要对 mux 结果做二次比较。
      if (f3_btype[b] == BPU_BTYPE_JALR) begin
        tgt_nz = it_hit[b] ? it_tgt_nz[b]
                           : (f3_sel_v[b] ? f3_sel_tgt_nz[b] : f1_tgt_nz[b]);
      end else if (f3_btype[b] == BPU_BTYPE_RET) begin
        tgt_nz = (ras_top[b] != '0) ||
                 (f3_sel_v[b] ? f3_sel_tgt_nz[b] : f1_tgt_nz[b]);
      end else begin
        tgt_nz = f3_sel_v[b] ? f3_sel_tgt_nz[b] : f1_tgt_nz[b];
      end
      taken_k = taken && tgt_nz;

      f3_tgt_c[b]   = tgt;
`ifdef OPENPIF_CFG_TIMING
      f3_dir_c[b]   = f3_taken_v[b];
`endif

      // I-198（时序）：`o_f3_override` 是**纯观测出口**（frontend 只在
      // `fetch_top` 的 `unused_f3` 里拼一下防 lint 未用；F3 定案走 fetch_pipe 自己的
      // `f3_pick(...)`，不读它）。原实现把它接在 `tag_f3_q → 路命中 → 槽选择 →
      // 39 位目标比较` 这条最长链上，成为 `bpu` 块 reg→out 的 0.5431 ns 终点。
      // 这里按"观测口径"重定义 + 打一拍：
      //   * 只保留**方向**比较（去掉 39 位目标 mux/比较）；
      //   * 寄存一拍再出块 ⇒ 端点从 reg→out（可用 0.42）变成 reg→reg（可用 0.45）。
      f3_ovr_c[b] = f2_valid_q &&
                    (btb_f3_valid || tage_f3_valid || it_f3_valid) &&
                    (taken != o_f1_taken[b]);
      f3_slots_c[b]    = (btb_slot_vld[b][0] ? 2'd1 : 2'd0) +
                         (btb_slot_vld[b][1] ? 2'd1 : 2'd0);
      if (btb_way_hit[b][0]) begin
        o_f3_way_pred[b] = 3'd0;
      end else if (btb_way_hit[b][1]) begin
        o_f3_way_pred[b] = 3'd1;
      end else if (f2_way_pred_q[b] != 3'd0) begin
        o_f3_way_pred[b] = f2_way_pred_q[b];
      end else begin
        // I-120：BTB 的 LRU 位**无复位**（bpu.md §10：只有 BTB_INV 扫掠才清）。
        // 本口是 I-cache 读口提示，不是"有效/状态"位，但 X 落在这里会直接变成
        // F1 的 data way 选择（openpif_fetch_pipe 的 `data_way_issue`）：
        //   4 态下 way 为 X ⇒ data 读地址 X ⇒ 读出 X 指令；
        //   且 `f2_need_data_replay = (hit_way != f2_data_way_q)` 在 X 上求值为 X，
        //   way replay 不触发，X 数据被当成指令送进译码。
        // 无 BTB 命中就没有可信的路信息，退回确定值 0（tag 全并行比较才是判定，
        // 预测错只是多一次 data replay）。
        o_f3_way_pred[b] = 3'd0;
      end
      // 预测侧 RAS 动作（重定向时给 core_top 记账用；RAS 的权威更新在 E1+1 用实测
      // i_e1_call_ret 完成）。旧实现直接转发 E1+1 的实测动作，跨了两级流水且是
      // 上一组分支的动作（M-06）。
      //   push 只标 JAL/C.J：JALR 在 F3 无法区分 call（rd=x1/x5）与普通跳转，
      //   不予标注，避免假 push；RET 标 pop。
      o_f3_ras_action[b] = {(f3_btype[b] == BPU_BTYPE_RET),
                            taken_k && (f3_btype[b] == BPU_BTYPE_JAL)};

      // 32 B 半区掩码：块 A/B → 半区 0，块 C/D → 半区 1；每块 8 个半字，
      // 位号 = 块内半字号 (b[0]*8) + 块内偏移 off[2:0]。
      // 旧实现用 b[0]*4，块 B 的位与块 A 的高 4 位重叠、位 12..15 永远置不上（M-06）。
      if (taken_k) begin
        f3_mask_c[b[1]][(b[0] * 8) + off] = 1'b1;
      end
    end
  end
