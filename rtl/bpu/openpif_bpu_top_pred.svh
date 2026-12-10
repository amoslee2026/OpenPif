// openpif_bpu_top_pred.svh — openpif_bpu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：F1/F2 预测请求流水、预测结构观测声明、E1 样本寄存与 SUQ 入队
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §3.1、§4、§5、§6、§10、§11
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。
  localparam int NB = BPU_FETCH_BLOCKS;

  // ---------------------------------------------------------------------------
  // F1：四块地址（64 B 组基址 + 0/16/32/48）
  // ---------------------------------------------------------------------------
  logic [NB-1:0][VA_W-1:0] blk_pc;
  logic [NB-1:0][VA_W-5:0] blk_pc_hi;      // pc[VA-1:4]
  logic [NB-1:0][BPU_UBTB_IDX_W-1:0] blk_idx;   // pc[6+IDX_W-1:6]
  logic [NB-1:0][BPU_UBTB_TAG_W-1:0] blk_tag;   // pc[VA_W-1:6+IDX_W]

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      blk_pc[b]    = i_f1_pc + (VA_W'(b) << 4);
      blk_pc_hi[b] = blk_pc[b][VA_W-1:4];
      blk_idx[b]   = blk_pc[b][BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
      blk_tag[b]   = blk_pc[b][VA_W-1:BPU_UBTB_TAG_LSB];
    end
  end

  // ---- uBTB ---------------------------------------------------------------
  logic [NB-1:0]           ubtb_hit;
  logic [NB-1:0][VA_W-2:0] ubtb_target;
  logic [NB-1:0][1:0]      ubtb_btype;
  logic [NB-1:0][1:0]      ubtb_ctr;
  logic [NB-1:0][2:0]      ubtb_off;
  logic [NB-1:0]           ubtb_rvc;
  logic                    ubtb_busy;
  // ---- S3：uBTB 每槽观察口（条目格式 v2 的对外视图）------------------------
  //   S3′（PredArchHist）要把 `o_f3_dir` 从"每块 1 位"扩成"每块每槽 1 位"
  //   （宽度 = `BPU_UBTB_F3DIR_W` = 8），届时直接消费这里的 slot_taken/slot_dir；
  //   本分支暂不参与任何决策（保留总线是为了让字段/位宽一次定型，避免二次改宽）。
  logic [NB-1:0][BPU_UBTB_SLOTS-1:0]     ubtb_slot_hit;
  logic [NB-1:0][BPU_UBTB_SLOTS-1:0]     ubtb_slot_taken;
  logic [NB-1:0][BPU_UBTB_SLOTS-1:0][2:0] ubtb_slot_off;
  logic [NB-1:0][BPU_UBTB_SLOTS-1:0][1:0] ubtb_slot_dir;
  // BPU_V2_DELIVER_TAKEN2：另一槽侧带（与 o_slot_* 同批连出，供 o_f1_taken2）
  logic [NB-1:0]            ubtb_slot2_hit;
  logic [NB-1:0][2:0]       ubtb_slot2_off;
  logic [NB-1:0][VA_W-2:0]  ubtb_slot2_target;

  // ---- 快速跳转对 ----------------------------------------------------------
  logic [NB-1:0]           fj_hit;
  logic [NB-1:0][2:0]      fj_off;
  logic [NB-1:0][VA_W-2:0] fj_target;
  logic [1:0]              fj_pair_vld;
  logic [1:0][VA_W-2:0]    fj_pair_target;

  // uBTB 的 2 位 btype（0=cond 1=jal 2=jalr 3=ret）映射到 BPU 3 位编码
  function automatic logic [2:0] ubtype2bpu(input logic [1:0] t);
    unique case (t)
      2'd0:    return BPU_BTYPE_COND;
      2'd1:    return BPU_BTYPE_JAL;
      2'd2:    return BPU_BTYPE_JALR;
      2'd3:    return BPU_BTYPE_RET;
      default: return BPU_BTYPE_NONE;   // 2 位编码已穷举，仅为工具安全值
    endcase
  endfunction

  // BPU 3 位 btype → uBTB 2 位编码（训练写用）。
  //   旧实现直接截 `upd_btype_q[s][1:0]`：COND(1)→jal、JAL(2)→jalr、JALR(3)→ret、
  //   RET(4)→cond，写回 uBTB 的类型全错（M-06）。
  function automatic logic [1:0] bpu2ubtype(input logic [2:0] t);
    unique case (t)
      BPU_BTYPE_JAL:  return 2'd1;
      BPU_BTYPE_JALR: return 2'd2;
      BPU_BTYPE_RET:  return 2'd3;
      default:        return 2'd0;      // COND；NONE 不会进入写通路
    endcase
  endfunction

  logic [NB-1:0]           f1_taken_c;
  logic [NB-1:0][2:0]      f1_btype_c;
  logic [NB-1:0][2:0]      f1_off_c;
  logic [NB-1:0][VA_W-2:0] f1_target_c;
  logic [NB-1:0]           f1_rvc_c;      // uBTB 记录的链接长度（RVC，PredRasSpec 用）

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      f1_taken_c[b]  = ubtb_hit[b] | fj_hit[b];
      f1_btype_c[b]  = ubtb_hit[b] ? ubtype2bpu(ubtb_btype[b]) : BPU_BTYPE_NONE;
      f1_off_c[b]    = ubtb_hit[b] ? ubtb_off[b] : fj_off[b];
      f1_target_c[b] = ubtb_hit[b] ? ubtb_target[b] : fj_target[b];
      f1_rvc_c[b]    = ubtb_hit[b] & ubtb_rvc[b];
    end
  end

  always_comb begin
    o_f1_taken  = '0;
    o_f1_target = '0;
    o_f1_pred   = '0;
    o_f1_btype  = '0;
    o_f1_off    = '0;
    o_f1_rvc    = '0;
    o_f1_taken2  = '0;
    o_f1_off2    = '0;
    o_f1_target2 = '0;
    for (int b = 0; b < NB; b++) begin
      o_f1_taken[b]  = i_f1_valid && f1_taken_c[b];
      o_f1_pred[b]   = i_f1_valid && f1_taken_c[b];
      o_f1_target[b] = {f1_target_c[b], 1'b0};
      o_f1_btype[b]  = ubtb_btype[b];
      o_f1_off[b]    = f1_off_c[b];
      // I-201：只在 uBTB 命中块给出长度（fj 命中无此信息，保持保守 4 B）
      o_f1_rvc[b]    = i_f1_valid && f1_rvc_c[b];
      // BPU_V2_DELIVER_TAKEN2：uBTB 另一槽也命中时的第二条 taken 侧带
      //   （fj 无槽可看；slot2 已在 ubtb_arr 里排除单槽情形）。
      o_f1_taken2[b]  = BPU_V2_DELIVER_TAKEN2 & i_f1_valid & ubtb_slot2_hit[b];
      o_f1_off2[b]    = ubtb_slot2_off[b];
      o_f1_target2[b] = {ubtb_slot2_target[b], 1'b0};
    end
  end

  // ---------------------------------------------------------------------------
  // F1→F2：路预测、块类型与块内槽号随流水（F3 选择目标时用）
  // ---------------------------------------------------------------------------
  logic                          f2_valid_q;
  logic [NB-1:0][VA_W-1:0]       f2_blk_pc_q;
  logic [NB-1:0][2:0]            f2_way_pred_q;
  logic [NB-1:0][2:0]            f2_btype_q;
  logic [NB-1:0][2:0]            f2_off_q;
  logic [NB-1:0]                 f2_rvc_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f2_valid_q    <= 1'b0;
      f2_blk_pc_q   <= '0;
      f2_way_pred_q <= '0;
      f2_btype_q    <= '0;
      f2_off_q      <= '0;
      f2_rvc_q      <= '0;
    end else begin
      f2_valid_q <= i_f1_valid;
      for (int b = 0; b < NB; b++) begin
        f2_blk_pc_q[b]   <= blk_pc[b];
        f2_way_pred_q[b] <= i_f1_way_pred[b];
        f2_btype_q[b]    <= f1_btype_c[b];
        f2_off_q[b]      <= f1_off_c[b];
        f2_rvc_q[b]      <= f1_rvc_c[b];
      end
    end
  end

  // F3 拍仍然需要"本组"的块基址/半字号（PredRasSpec 的 push 链接地址）。
  // `f2_*_q` 是 F1 的一级延迟 = **当前 F2 的组**；F3 定案属于它在 F2 时的那个组，
  // 因此这里再打一拍，与 `f3_valid_q`（BTB/TAGE 的 F2→F3 寄存器）严格同拍。
  logic [NB-1:0][VA_W-1:0]       f3_blk_pc_q;
  logic [NB-1:0][2:0]            f3_off_q;
  logic [NB-1:0]                 f3_rvc_q;
  logic [NB-1:0][2:0]            f3_btype_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f3_blk_pc_q <= '0;
      f3_off_q    <= '0;
      f3_rvc_q    <= '0;
      f3_btype_q  <= '0;
    end else begin
      f3_blk_pc_q <= f2_blk_pc_q;
      f3_off_q    <= f2_off_q;
      f3_rvc_q    <= f2_rvc_q;
      f3_btype_q  <= f2_btype_q;
    end
  end

  // uBTB F1 命中随 F1→F2→F3 两级对齐（与 `f3_blk_pc_q` 严格同拍）：逐项删除
  // （bpu.md §5.1）只在「该块 F1 确实命中本表」且 F3 定案与之不一致时触发，
  // 此时删除的地址必然就是当初命中的那一项，删除是精确失效。
  logic [NB-1:0] ubtb_hit_f2_q, ubtb_hit_f3_q;
  // I-65B：uBTB 项的 btype 随命中一起打两拍（决定该次失效走"软"还是"硬"）：
  //   条件分支（COND）软掉 = 退化成"预测 not-taken"，是合法兜底；
  //   而 JAL/JALR/RET 的 uBTB 项是**控制流本身**（F1 唯一的 taken 来源），一旦
  //   预测被关掉又没有 FTB 兜底，取指会径直穿过跳转 → 实测 i10 活锁。故非 COND
  //   一律保留历史的硬失效（该项立刻不可用，下一次训练写重建）。
  logic [NB-1:0][1:0] ubtb_btype_f2_q, ubtb_btype_f3_q;
  // U-5：F1 的 taken 决定随同一条两级延迟链对齐到 F3（`ubtb_dir_mis` 用）。
  logic [NB-1:0] f1_taken_f2_q, f1_taken_f3_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ubtb_hit_f2_q <= '0;
      ubtb_hit_f3_q <= '0;
      ubtb_btype_f2_q <= '0;
      ubtb_btype_f3_q <= '0;
      f1_taken_f2_q <= '0;
      f1_taken_f3_q <= '0;
    end else begin
      ubtb_hit_f2_q <= ubtb_hit;
      ubtb_hit_f3_q <= ubtb_hit_f2_q;
      ubtb_btype_f2_q <= ubtb_btype;
      ubtb_btype_f3_q <= ubtb_btype_f2_q;
      f1_taken_f2_q <= o_f1_taken;
      f1_taken_f3_q <= f1_taken_f2_q;
    end
  end

  // F2 四块地址（FTB 读取用，来自 `i_f2_pc`）
  logic [NB-1:0][VA_W-1:0] f2_blk_pc;
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      f2_blk_pc[b] = i_f2_pc + (VA_W'(b) << 4);
    end
  end

  // ---- 历史折叠 -----------------------------------------------------------
  logic [BPU_TAGE_TABLES-1:0][9:0]   fold_tage;
  logic [BPU_ITTAGE_TABLES-1:0][7:0] fold_ittage;
  logic [BPU_GHR_BITS-1:0]           ghr_obs;
  logic [BPU_IH_BITS-1:0]            ih_obs;

  // 预测快照的 GHR 折叠：F1 拍采样（TAGE 在这一拍寄存索引/标签时用的就是它），
  // 随 F2/F3 两级流水对齐到定案拍（`f3_valid_q` 与它同源、同拍有效）。
  logic [BPU_TAGE_TABLES-1:0][9:0]   snap_fold_f2_q, snap_fold_f3_q;
  logic                              snap_vld_f2_q, snap_vld_f3_q;

  // ---------------------------------------------------------------------------
  // F1 索引流"前进"脉冲（U-2：停顿拍重复索引同一个组）
  //   core_top 在 F2 停顿时把 `i_f1_valid` 保持为**电平**（`bpu_f1_valid =
  //   fe_f2_hold ? fe_f2_valid : fe_f1_valid | …`，I-56 的补索引），且 `i_f1_pc`
  //   在停顿期间不变（= F2 的组基址）。于是同一个取指组会被连续多拍重复索引，
  //   而 F3 的**副作用**是"每组一次"的语义：
  //     * RAS 的 push/pop（PredRasSpec 在 F3 动作）⇒ 停顿 k 拍就 push k 次；
  //     * GHR 的预测侧插入（PredGhrSpec）⇒ 同一个方向位被重复插 k 次；
  //     * uBTB 逐项软失效 ⇒ 一次不一致被扣 k 级信任度（2 位计数器 2 拍即归零）。
  //   实测 RAS `ovf≠0` 占 48.3% 拍、`unreliable` 占 23.6% 拍，正是"只 push 不 pop
  //   且被重复 push"的直接后果；GHR 被重复位污染则让 T1..T4 反不如 T0。
  //   这里用"i_f1_pc 与上一拍不同（或上一拍无效）"判定真正前进，并随
  //   snap_vld_f2/f3 两级对齐到 F3 定案拍；只门控副作用，**不改** F3 的预测输出。
  // ---------------------------------------------------------------------------
  logic                       f1_adv, f1_adv_f2_q, f1_adv_f3_q;
  logic [VA_W-1:0]            f1_pc_q;
  logic                       f1_vld_q;
  always_comb begin
    f1_adv = i_f1_valid && (!f1_vld_q || (i_f1_pc != f1_pc_q));
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f1_pc_q       <= '0;
      f1_vld_q      <= 1'b0;
      f1_adv_f2_q   <= 1'b0;
      f1_adv_f3_q   <= 1'b0;
    end else begin
      f1_pc_q     <= i_f1_pc;
      f1_vld_q    <= i_f1_valid;
      f1_adv_f2_q <= f1_adv;
      f1_adv_f3_q <= f1_adv_f2_q;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      snap_fold_f2_q <= '0;
      snap_fold_f3_q <= '0;
      snap_vld_f2_q  <= 1'b0;
      snap_vld_f3_q  <= 1'b0;
    end else begin
      snap_fold_f2_q <= fold_tage;
      snap_fold_f3_q <= snap_fold_f2_q;
      snap_vld_f2_q  <= i_f1_valid;
      snap_vld_f3_q  <= snap_vld_f2_q;
    end
  end

  // ---- TAGE ---------------------------------------------------------------
  logic                          tage_f3_valid;
  logic [NB-1:0]                 tage_dir;
  logic [NB-1:0][2:0]            tage_provider, tage_alt;
  logic [NB-1:0][1:0]            tage_conf;
  logic [NB-1:0][2:0]            tage_prov_ctr, tage_alt_ctr;
  logic [NB-1:0]                 tage_prov_u;
  logic [NB-1:0][1:0]            tage_t0_ctr;
  logic                          tage_busy;

  // ---- BTB ----------------------------------------------------------------
  logic                          btb_f3_valid;
  logic [NB-1:0][1:0]            btb_way_hit;
  logic [NB-1:0][1:0]            btb_slot_vld;
  logic [NB-1:0][1:0][2:0]       btb_slot_off;
  logic [NB-1:0][1:0][VA_W-2:0]  btb_slot_target;
  logic [NB-1:0][1:0]            btb_slot_cond;
  logic [NB-1:0][1:0][1:0]       btb_slot_btype;
  logic [NB-1:0]                 btb_lru_way;
  logic                          btb_busy;

  // ---- ITTAGE -------------------------------------------------------------
  logic                          it_f3_valid;
  logic [NB-1:0]                 it_hit;
  logic [NB-1:0][2:0]            it_tbl;
  logic [NB-1:0][VA_W-2:0]       it_target;
  logic                          it_busy;

  // ---- RAS ----------------------------------------------------------------
  logic [NB-1:0]                 ras_push, ras_pop;
  logic [NB-1:0][VA_W-2:0]       ras_push_addr;
  logic [NB-1:0][VA_W-2:0]       ras_top;
  logic [1:0]                    ras_ovf;
  logic [BPU_RAS_PTR_W-1:0]      ras_ptr;
  logic                          ras_unreliable;

  // ---------------------------------------------------------------------------
  // E1 → E1+1：解析样本寄存（只供 RAS 记账与 PMU 计数）
  // ---------------------------------------------------------------------------
  logic [1:0]                    upd_vld_q;
  logic [1:0][VA_W-1:0]          upd_pc_q;
  logic [1:0][VA_W-1:0]          upd_target_q;
  logic [1:0][2:0]               upd_btype_q;
  logic [1:0]                    upd_taken_q;
  logic [1:0]                    upd_rvc_q;
  logic [1:0]                    upd_pred_taken_q;
  logic [1:0][1:0]               upd_call_ret_q;
  logic [1:0]                    upd_target_diff_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      upd_vld_q         <= '0;
      upd_pc_q          <= '0;
      upd_target_q      <= '0;
      upd_btype_q       <= '0;
      upd_taken_q       <= '0;
      upd_rvc_q         <= '0;
      upd_pred_taken_q  <= '0;
      upd_call_ret_q    <= '0;
      upd_target_diff_q <= '0;
    end else begin
      upd_vld_q         <= i_e1_br_valid & {2{~i_trap_flush}};
      upd_pc_q          <= i_e1_pc;
      upd_target_q      <= i_e1_target;
      upd_btype_q       <= i_e1_btype;
      upd_taken_q       <= i_e1_taken;
      upd_rvc_q         <= i_e1_rvc;
      upd_call_ret_q    <= i_e1_call_ret;
      for (int s = 0; s < 2; s++) begin
        upd_pred_taken_q[s]  <= i_e1_meta[s].pred_taken;
        upd_target_diff_q[s] <= (i_e1_meta[s].pred_target != i_e1_target[s][VA_W-1:1]);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 训练流：SUQ 出队（bpu.md §6；M-07）
  //   E1 解析的分支带程序序 `seq` 入队；SUQ 每拍出队 `seq` 最老的 1~2 项，并丢弃
  //   被重定向作废（`delta = entry.seq - redir.seq ∈ [1,7]`）的错误路径项。
  //   BPU 只按这条流训练，修掉两件事：
  //     - 排序：乱序解析时年轻分支可能先进 E1+1，直接训练会覆盖更老分支的更新；
  //     - 过滤：旧实现只有 `i_trap_flush` 一个屏蔽位，普通重定向（mispredict）
  //       后错误路径样本照样写表。
  //   训练写是盲写（无回读、无 ack 依赖），故 `train_ready_i` 恒 1；SUQ 满时该拍
  //   入队样本被丢弃（只损失精度，不影响正确性）。
  // ---------------------------------------------------------------------------
  logic [1:0][$bits(bpu_meta_t)-1:0] suq_enq_meta, suq_train_meta;
  logic [1:0]        suq_enq_ready;
  logic [1:0][3:0]   train_seq;
  logic [1:0][BPU_BR_ID_W-1:0] train_br_id;
  logic [4:0]        suq_count;
  logic              suq_empty, suq_full;
  logic [1:0]        train_vld;
  logic [1:0][VA_W-1:0]  train_pc;
  logic [1:0]        train_taken;
  logic [1:0][VA_W-1:0]  train_target_full;
  logic [1:0][2:0]   train_btype;
  logic [1:0][VA_W-2:0]  train_target;
  logic [1:0]        train_is_cond;
  logic [1:0]        train_is_jalr;
  logic [1:0]        train_tgt_diff;
  bpu_meta_t [1:0]   train_meta;

  // 入队载荷 = E1 的 F3 快照 + 本拍补进去的 RVC 位（uBTB 训练写用它记链接长度；
  // 该字段 core_top 不需要搬，因为它与 `i_e1_rvc` 端口同源）。
  always_comb begin
    automatic bpu_meta_t m;
    for (int s = 0; s < 2; s++) begin
      m           = i_e1_meta[s];
      m.rvc       = i_e1_rvc[s];
      suq_enq_meta[s] = m;
    end
  end
  assign train_meta   = suq_train_meta;

  // I-69：TAGE 训练写口的块内半字号 = 训练元数据里的**预测时** off（同源）。
  // 不要换成 `train_pc[s][3:1]`（实测值）：那会让读/写两侧的键不同源（I-65）。
  // 由 bpu_top 的 SIM 断言 A3 锁住；单测见 tb_openpif_tage_pc_rw。
  logic [1:0][2:0]    tage_upd_off;
  assign tage_upd_off = {train_meta[1].off, train_meta[0].off};

  openpif_suq #(.PAYLOAD_W($bits(bpu_meta_t))) u_suq (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n),
      .enq_valid_i    (i_e1_br_valid & {2{~i_trap_flush}}),
      .enq_seq_i      (i_e1_seq),
      .enq_br_id_i    (i_e1_br_id),
      .enq_pc_i       (i_e1_pc),
      .enq_taken_i    (i_e1_taken),
      .enq_target_i   (i_e1_target),
      .enq_btype_i    (i_e1_btype),
      .enq_payload_i  (suq_enq_meta),
      .enq_ready_o    (suq_enq_ready),
      .train_valid_o  (train_vld),
      .train_ready_i  (1'b1),          // 盲写：BPU 恒接受出队
      .train_seq_o    (train_seq),
      .train_br_id_o  (train_br_id),
      .train_pc_o     (train_pc),
      .train_taken_o  (train_taken),
      .train_target_o (train_target_full),
      .train_btype_o  (train_btype),
      .train_payload_o(suq_train_meta),
      .redir_valid_i  (i_restore_valid),
      .redir_seq_i    (i_restore_seq),
      .redir_br_id_i  (i_restore_br_id),
      .flush_all_i    (i_trap_flush | i_fence_i),
      .count_o        (suq_count),
      .empty_o        (suq_empty),
      .full_o         (suq_full)
  );
