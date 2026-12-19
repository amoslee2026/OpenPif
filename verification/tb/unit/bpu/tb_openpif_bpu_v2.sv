// tb_openpif_bpu_v2.sv — v2 candidate-B 预测保真度定向回归（含"关掉特性"的变异对照）
//
// 覆盖（每项都成对：candidate B 参数 vs 已交付参数，证明特性真的在起作用）：
//   V1  PredTagePC   ：同一 16 B 块内不同半字的分支各占一项（T0 索引随 off 变）
//   V2  PredT0Always ：tagged 表当 provider 时 T0 仍被训练（变异：不写 T0）
//   V3  PredTageFull ：弱 provider（ctr 3/4）同拍训练 alt 表（变异：不写 alt）
//   V4  PredGhrSpec  ：F3 预测侧插入 GHR，E1 解析不再改历史
//   V5  PredHistFix  ：重定向恢复后补插正确路径的解析结果（变异：整拍丢弃）
//   V6  PredRasSpec  ：栈顶 / push 地址（bpu_top 的 P10 已覆盖预测侧 push）
//   V7  RAS 无快照保留：重定向且无 checkpoint 时不清栈（变异：清栈重建）
//   V8  PredBtbTwoSlot：训练写保留另一个 FTB 槽（变异：只写 slot0）
//   V9  uBTB RVC 位   ：链接长度随项存储，供预测侧 RAS push 计算 pc+2
`timescale 1ns/1ps
module tb_openpif_bpu_v2;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  localparam int NB = BPU_FETCH_BLOCKS;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  // ===========================================================================
  // V1–V3：TAGE 参数（两个实例：candidate B / 已交付）
  // ===========================================================================
  logic                          t_bpe, t_f1v, t_bht_inv, t_busy;
  logic [NB-1:0][VA_W-1:0]       t_f1pc;
  logic [NB-1:0][2:0]            t_f1off;
  logic [BPU_TAGE_TABLES-1:0][9:0] t_fold;
  logic                          t_f3v;
  logic [NB-1:0]                 t_dir;
  logic [NB-1:0][2:0]            t_prov, t_alt, t_prov_ctr, t_alt_ctr;
  logic [NB-1:0]                 t_prov_u;
  logic [NB-1:0][1:0]            t_conf, t_t0ctr;
  logic [1:0]                    t_updv;
  logic [1:0][VA_W-1:0]          t_updpc;
  // V1（PredTagePC）的训练 off：本 TB 沿用"训练侧实测 pc[3:1]"口径（V1 的预测 off
  // 与实测 off 相同，判据不变）。读写同源（meta 带回预测 off）由
  // tb_openpif_tage_pc_rw 覆盖。
  logic [1:0][2:0]               t_updoff;
  assign t_updoff = {t_updpc[1][3:1], t_updpc[0][3:1]};
  logic [1:0][BPU_TAGE_TABLES-1:0][9:0] t_updfold;
  logic [1:0]                    t_updtaken;
  logic [1:0][2:0]               t_updprov, t_updalt, t_updprov_ctr, t_updalt_ctr;
  logic [1:0][2:0]               t_updalloc;
  logic [1:0]                    t_updprov_u;
  logic [1:0][1:0]               t_updt0;

  openpif_tage #(.PER_PC(1'b1), .T0_ALWAYS(1'b1), .TAGE_FULL(1'b1)) u_tage_b (
      .clk_i (clk), .rst_n (rst_n), .i_bpe (t_bpe),
      .i_f1_valid (t_f1v), .i_f1_pc (t_f1pc), .i_f1_off (t_f1off), .i_fold (t_fold),
      .o_f3_valid (t_f3v), .o_f3_dir (t_dir), .o_f3_provider (t_prov),
      .o_f3_alt (t_alt), .o_f3_conf (t_conf), .o_f3_prov_ctr (t_prov_ctr),
      .o_f3_prov_u (t_prov_u), .o_f3_alt_ctr (t_alt_ctr), .o_f3_t0_ctr (t_t0ctr),
      .i_upd_valid (t_updv), .i_upd_pc (t_updpc), .i_upd_off (t_updoff), .i_upd_fold (t_updfold),
      .i_upd_taken (t_updtaken), .i_upd_provider (t_updprov), .i_upd_alt (t_updalt),
      .i_upd_prov_ctr (t_updprov_ctr), .i_upd_prov_u (t_updprov_u),
      .i_upd_alt_ctr (t_updalt_ctr), .i_upd_t0_ctr (t_updt0),
      .i_upd_alloc_tbl (t_updalloc), .i_bht_inv (t_bht_inv), .o_busy (t_busy)
  );

  openpif_tage #(.PER_PC(1'b0), .T0_ALWAYS(1'b0), .TAGE_FULL(1'b0)) u_tage_rtl (
      .clk_i (clk), .rst_n (rst_n), .i_bpe (t_bpe),
      .i_f1_valid (t_f1v), .i_f1_pc (t_f1pc), .i_f1_off (t_f1off), .i_fold (t_fold),
      .o_f3_valid (), .o_f3_dir (), .o_f3_provider (), .o_f3_alt (), .o_f3_conf (),
      .o_f3_prov_ctr (), .o_f3_prov_u (), .o_f3_alt_ctr (),
      .o_f3_t0_ctr (t_t0ctr_rtl),
      .i_upd_valid (t_updv), .i_upd_pc (t_updpc), .i_upd_off (t_updoff), .i_upd_fold (t_updfold),
      .i_upd_taken (t_updtaken), .i_upd_provider (t_updprov), .i_upd_alt (t_updalt),
      .i_upd_prov_ctr (t_updprov_ctr), .i_upd_prov_u (t_updprov_u),
      .i_upd_alt_ctr (t_updalt_ctr), .i_upd_t0_ctr (t_updt0),
      .i_upd_alloc_tbl (t_updalloc), .i_bht_inv (t_bht_inv), .o_busy ()
  );

  // 局部读回（变异对照用）：直接看两个实例的 T0 读口
  logic [1:0] t0_b, t0_rtl;
  logic [NB-1:0][1:0] t_t0ctr_rtl;

  task automatic t_predict(input logic [VA_W-1:0] pc, input logic [2:0] off);
    @(negedge clk);
    t_f1pc      = '0;
    t_f1pc[0]   = pc;
    t_f1off     = '0;
    t_f1off[0]  = off;
    t_f1v       = 1'b1;
    @(negedge clk);
    t_f1v = 1'b0;
    @(negedge clk);
  endtask

  // 训练一拍：驱动后停在"有效电平"，调用方在同拍做组合检查，再 t_train_end。
  task automatic t_train(input logic [VA_W-1:0] pc,
                         input logic [2:0] prov, input logic [2:0] alt,
                         input logic [2:0] prov_ctr, input logic [1:0] t0_ctr,
                         input logic [2:0] alt_ctr, input logic taken,
                         input logic [2:0] alloc_tbl);
    @(negedge clk);
    t_updv        = 2'b01;
    t_updpc       = '0;
    t_updpc[0]    = pc;
    t_updfold     = '0;
    t_updtaken    = {1'b0, taken};
    t_updprov     = {3'd0, prov};
    t_updalt      = {3'd0, alt};
    t_updprov_ctr = {3'd0, prov_ctr};
    t_updalt_ctr  = {3'd0, alt_ctr};
    t_updt0       = {2'd0, t0_ctr};
    t_updalloc    = {3'd0, alloc_tbl};
    t_updprov_u   = 2'b00;
    @(posedge clk);
    #0.1;
  endtask

  task automatic t_train_end();
    @(negedge clk);
    t_updv = 2'b00;
    @(posedge clk);
    #0.1;
  endtask

  // ===========================================================================
  // V4–V5：历史（candidate B / 已交付）
  // ===========================================================================
  logic                          h_updv, h_updcond, h_updtaken, h_updind;
  logic [NB-1:0][VA_W-2:0]       h_updtgt;
  logic [NB-1:0][3:0]            h_updseq;
  logic [NB-1:0][BPU_BR_ID_W-1:0] h_updbr;
  logic [NB-1:0]                 h_updfb;
  logic                          h_f3v;
  logic [NB-1:0]                 h_f3ins, h_f3bit;
  logic [BPU_TAGE_TABLES-1:0][9:0]   h_fold;
  logic [BPU_ITTAGE_TABLES-1:0][7:0] h_ifold;
  logic [BPU_GHR_BITS-1:0]       h_ghr;
  logic [BPU_IH_BITS-1:0]        h_ih;
  logic [1:0]                    h_chkv;
  logic [1:0][BPU_BR_ID_W-1:0]   h_chkid;
  logic                          h_rstv, h_clr;
  logic [BPU_BR_ID_W-1:0]        h_rstid;
  logic [3:0]                    h_rstseq;

  openpif_hist #(.HIST_FIX(1'b1), .GHR_SPEC(1'b1)) u_hist_b (
      .clk_i (clk), .rst_n (rst_n),
      .i_upd_valid (h_updv), .i_upd_cond (h_updcond), .i_upd_taken (h_updtaken),
      .i_upd_indirect (h_updind), .i_upd_target (h_updtgt),
      .i_upd_seq (h_updseq), .i_upd_br_id (h_updbr), .i_upd_fb (h_updfb),
      .i_f3_vld (h_f3v), .i_f3_ins (h_f3ins), .i_f3_bit (h_f3bit),
      .o_fold_tage (h_fold), .o_fold_ittage (h_ifold),
      .o_ghr (h_ghr), .o_ih (h_ih),
      .i_chk_valid (h_chkv), .i_chk_br_id (h_chkid),
      .i_restore_valid (h_rstv), .i_restore_br_id (h_rstid),
      .i_restore_seq (h_rstseq), .i_clear (h_clr)
  );

  logic [BPU_GHR_BITS-1:0] h_ghr_rtl;
  openpif_hist #(.HIST_FIX(1'b0), .GHR_SPEC(1'b0)) u_hist_rtl (
      .clk_i (clk), .rst_n (rst_n),
      .i_upd_valid (h_updv), .i_upd_cond (h_updcond), .i_upd_taken (h_updtaken),
      .i_upd_indirect (h_updind), .i_upd_target (h_updtgt),
      .i_upd_seq (h_updseq), .i_upd_br_id (h_updbr), .i_upd_fb (h_updfb),
      .i_f3_vld (h_f3v), .i_f3_ins (h_f3ins), .i_f3_bit (h_f3bit),
      .o_fold_tage (), .o_fold_ittage (), .o_ghr (h_ghr_rtl), .o_ih (),
      .i_chk_valid (h_chkv), .i_chk_br_id (h_chkid),
      .i_restore_valid (h_rstv), .i_restore_br_id (h_rstid),
      .i_restore_seq (h_rstseq), .i_clear (h_clr)
  );

  // ===========================================================================
  // V7：RAS（保留 / 清栈两个实例）
  // ===========================================================================
  logic                          r_en, r_rstv, r_inval;
  logic [NB-1:0]                 r_push, r_pop;
  logic [NB-1:0][VA_W-2:0]       r_paddr, r_top;
  logic [1:0]                    r_ovf, r_chkv;
  logic [BPU_RAS_PTR_W-1:0]      r_ptr;
  logic                          r_unrel;
  logic [1:0][BPU_BR_ID_W-1:0]   r_chkid;
  logic [BPU_BR_ID_W-1:0]        r_rstid;

  openpif_ras #(.KEEP_ON_NO_CHK(1'b1)) u_ras_keep (
      .clk_i (clk), .rst_n (rst_n), .i_ras_en (r_en),
      .i_push (r_push), .i_pop (r_pop), .i_push_addr (r_paddr),
      .o_top (r_top), .o_ovf (r_ovf), .o_ptr (r_ptr), .o_unreliable (r_unrel),
      .i_chk_valid (r_chkv), .i_chk_br_id (r_chkid),
      .i_restore_valid (r_rstv), .i_restore_br_id (r_rstid), .i_inval (r_inval)
  );

  logic [BPU_RAS_PTR_W-1:0] r_ptr_rtl;
  logic [NB-1:0][VA_W-2:0]  r_top_rtl;
  openpif_ras #(.KEEP_ON_NO_CHK(1'b0)) u_ras_rtl (
      .clk_i (clk), .rst_n (rst_n), .i_ras_en (r_en),
      .i_push (r_push), .i_pop (r_pop), .i_push_addr (r_paddr),
      .o_top (r_top_rtl), .o_ovf (), .o_ptr (r_ptr_rtl), .o_unreliable (),
      .i_chk_valid (r_chkv), .i_chk_br_id (r_chkid),
      .i_restore_valid (r_rstv), .i_restore_br_id (r_rstid), .i_inval (r_inval)
  );

  task automatic r_push1(input logic [VA_W-2:0] a);
    @(negedge clk);
    r_push[0] = 1'b1;
    r_paddr[0] = a;
    @(negedge clk);
    r_push[0] = 1'b0;
  endtask

  // ===========================================================================
  // V8–V9：bpu_top（BTB 双槽 / uBTB RVC）
  // ===========================================================================
  logic [VA_W-1:0]   b_f1pc, b_f2pc;
  logic              b_f1v, b_f2v;
  logic [NB-1:0][2:0] b_waypred;
  logic [NB-1:0]     b_f1taken, b_f1pred, b_f3dir, b_f3ovr;
  logic [NB-1:0][VA_W-1:0] b_f1tgt, b_f3tgt;
  logic [NB-1:0][1:0] b_f1bt, b_f3slots, b_f3ras;
  logic [NB-1:0][2:0] b_f1off, b_f3way;
  logic [NB-1:0]      b_f1rvc;      // I-201：命中项分支长度
  logic [1:0][BPU_MASK_W-1:0] b_f3mask;
  bpu_grp_meta_t     b_f3meta;
  logic [1:0]        b_e1v, b_e1taken, b_e1rvc, b_chkv;
  logic [1:0][3:0]   b_e1seq;
  logic [1:0][BPU_BR_ID_W-1:0] b_e1br, b_chkid;
  logic [1:0][2:0]   b_e1bt;
  logic [1:0][1:0]   b_e1cr;
  logic [1:0][VA_W-1:0] b_e1pc, b_e1tgt;
  bpu_meta_t [1:0]   b_e1meta;
  logic              b_rstv, b_trap, b_fence, b_satp;
  logic [BPU_BR_ID_W-1:0] b_rstid;
  logic [3:0]        b_rstseq;
  logic              b_bpe, b_btb, b_ibpe, b_rs, b_l0;
  logic              b_ibht, b_ibtb, b_iibp, b_il0, b_iras;
  logic [63:0]       b_pmu;
  logic [31:0]       b_du, b_df, b_dt, b_di;
  logic [127:0]      b_dbg;
  logic              b_busy;
  // 快照归属行覆盖（变异用例用）：b_line_use=0 时 line = 分支 pc 的 64 B 组基址
  logic              b_line_use;
  logic [VA_W-7:0]   b_line_ovr;

  // PredBtbTwoSlot 需要 core_top 透传 meta 字段（IR-1）；系统默认关，这里显式打开
  // 验证特性本身，V8 的第二个用例同时验证"没有快照字段时退化为单槽"。
  openpif_bpu_top #(.BTB_2SLOT_EN(1'b1)) u_top (
      .clk_i (clk), .rst_n (rst_n),
      .i_f1_pc (b_f1pc), .i_f1_valid (b_f1v), .i_f1_way_pred (b_waypred),
      .o_f1_taken (b_f1taken), .o_f1_target (b_f1tgt), .o_f1_pred (b_f1pred),
      .o_f1_btype (b_f1bt), .o_f1_off (b_f1off), .o_f1_rvc (b_f1rvc),
      .i_f2_pc (b_f2pc), .i_f2_valid (b_f2v),
      .o_f3_dir (b_f3dir), .o_f3_target (b_f3tgt), .o_f3_override (b_f3ovr),
      .o_f3_br_mask (b_f3mask), .o_f3_br_slots (b_f3slots),
      .o_f3_way_pred (b_f3way), .o_f3_ras_action (b_f3ras),
      .o_f3_meta (b_f3meta),
      .i_e1_br_valid (b_e1v), .i_e1_br_id (b_e1br), .i_e1_seq (b_e1seq),
      .i_e1_btype (b_e1bt), .i_e1_call_ret (b_e1cr),
      .i_e1_pc (b_e1pc), .i_e1_taken (b_e1taken), .i_e1_target (b_e1tgt),
      .i_e1_rvc (b_e1rvc), .i_e1_meta (b_e1meta),
      .i_chk_valid (b_chkv), .i_chk_br_id (b_chkid),
      .i_restore_valid (b_rstv), .i_restore_br_id (b_rstid), .i_restore_seq (b_rstseq),
      .i_trap_flush (b_trap), .i_fence_i (b_fence), .i_satp_wr (b_satp),
      .i_mhcr_bpe (b_bpe), .i_mhcr_btb (b_btb), .i_mhcr_ibpe (b_ibpe),
      .i_mhcr_rs (b_rs), .i_mhcr_l0btb (b_l0),
      .i_mcor_bht_inv (b_ibht), .i_mcor_btb_inv (b_ibtb),
      .i_mcor_ibp_inv (b_iibp), .i_mcor_l0btb_inv (b_il0),
      .i_mcor_ras_inv (b_iras),
      .o_pmu_evt (b_pmu), .o_dbg_ubtb_hit (b_du), .o_dbg_ftb_hit (b_df),
      .o_dbg_tage_mispred (b_dt), .o_dbg_ittage_mispred (b_di),
      .o_dbg (b_dbg), .o_busy (b_busy)
  );

  // bpu_top 训练一条分支（可选携带"另一个 FTB 槽"和 RVC 位）
  // `b_line_use` 置 1 时用 `b_line_ovr` 伪造快照归属行（验证归属校验的变异用例）。
  task automatic b_train(input logic [3:0] seq,
                         input logic [VA_W-1:0] pc,
                         input logic [2:0] btype,
                         input logic taken,
                         input logic [VA_W-1:0] tgt,
                         input logic rvc,
                         input logic oth_vld,
                         input logic [2:0] oth_off,
                         input logic [VA_W-1:0] oth_tgt,
                         // 盲写契约：训练侧必须带回"预测时读到的" T0 计数器（真实核心
                         // 由 F3 快照经 FTQ meta 带回）。合成用例声明 0 = 冷项；
                         // 需要"高置信 taken"的用例显式声明 3（见 V8c）。
                         input logic [1:0] t0c = 2'd0);
    @(negedge clk);
    b_e1v          = 2'b01;
    b_e1br[0]      = 2'd0;
    b_e1seq[0]     = seq;
    b_e1bt[0]      = btype;
    b_e1pc[0]      = pc;
    b_e1taken[0]   = taken;
    b_e1tgt[0]     = tgt;
    b_e1cr[0]      = 2'b00;
    b_e1rvc[0]     = rvc;
    b_e1meta[0]    = '0;
    b_e1meta[0].valid      = 1'b1;
    b_e1meta[0].t0_ctr     = t0c;
    // 快照归属：正常与本分支同一 64 B 组；变异用例可伪造别的行。
    b_e1meta[0].line       = b_line_use ? b_line_ovr : pc[VA_W-1:6];
    b_e1meta[0].pred_taken = taken;
    b_e1meta[0].pred_target= tgt[VA_W-1:1];
    b_e1meta[0].btb_slot[0].vld   = oth_vld;
    b_e1meta[0].btb_slot[0].off   = oth_off;
    b_e1meta[0].btb_slot[0].tgt   = oth_tgt[VA_W-1:1];
    b_e1meta[0].btb_slot[0].cond  = 1'b1;
    b_e1meta[0].btb_slot[0].btype = 2'd0;
    @(negedge clk);
    b_e1v = '0;
    repeat (3) @(negedge clk);
  endtask

  // 端口契约 5：i_f2_pc 是 i_f1_pc **晚 1 拍**的同一组。F3 的 BTB/TAGE/snapshot
  // 三者都在"F2 有效拍之后的下一拍"成立，因此这里按真实流驱动（F1 连续两组），
  // 在 F3 拍采样。`nxt` 只是占位组（不要落在被测组上）。
  task automatic b_predict(input logic [VA_W-1:0] grp, input logic [VA_W-1:0] nxt);
    @(negedge clk);
    b_f1pc = grp; b_f1v = 1'b1; b_f2v = 1'b0;
    @(negedge clk);
    b_f1pc = nxt; b_f2pc = grp; b_f2v = 1'b1;
    @(negedge clk);              // F3 拍：BTB/TAGE/snapshot 同拍有效
    #0.1;
  endtask

  task automatic b_predict_end();
    @(negedge clk);
    b_f1v = 1'b0;
    b_f2v = 1'b0;
    @(negedge clk);
  endtask

  // ===========================================================================
  // 主流程
  // ===========================================================================
  logic [VA_W-1:0] pc_p, pc_g2;
  initial begin
    // ---- 默认值 ----
    t_bpe = 1'b1; t_f1v = 1'b0; t_f1pc = '0; t_f1off = '0; t_fold = '0;
    t_bht_inv = 1'b0;
    t_updv = '0; t_updpc = '0; t_updfold = '0; t_updtaken = '0;
    t_updprov = '0; t_updalt = '0; t_updprov_ctr = '0; t_updalt_ctr = '0;
    t_updprov_u = '0; t_updt0 = '0; t_updalloc = '0;

    h_updv = '0; h_updcond = '0; h_updtaken = '0; h_updind = '0; h_updtgt = '0;
    h_updseq = '0; h_updbr = '0; h_updfb = '0; h_f3v = 1'b0; h_f3ins = '0; h_f3bit = '0;
    h_chkv = '0; h_chkid = '0; h_rstv = 1'b0; h_rstid = '0; h_rstseq = '0;
    h_clr = 1'b0;

    r_en = 1'b1; r_push = '0; r_pop = '0; r_paddr = '0; r_chkv = '0; r_chkid = '0;
    r_rstv = 1'b0; r_rstid = '0; r_inval = 1'b0;

    b_f1pc = '0; b_f2pc = '0; b_f1v = 1'b0; b_f2v = 1'b0; b_waypred = '0;
    b_e1v = '0; b_e1seq = '0; b_e1br = '0; b_e1bt = '0; b_e1cr = '0;
    b_e1pc = '0; b_e1taken = '0; b_e1tgt = '0; b_e1rvc = '0; b_e1meta = '0;
    b_line_use = 1'b0; b_line_ovr = '0;
    b_chkv = '0; b_chkid = '0; b_rstv = 1'b0; b_rstid = '0; b_rstseq = '0;
    b_trap = 1'b0; b_fence = 1'b0; b_satp = 1'b0;
    b_bpe = 1'b1; b_btb = 1'b1; b_ibpe = 1'b1; b_rs = 1'b1; b_l0 = 1'b1;
    b_ibht = 1'b0; b_ibtb = 1'b0; b_iibp = 1'b0; b_il0 = 1'b0; b_iras = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // -----------------------------------------------------------------------
    // V1：PredTagePC —— 同一块内不同半字各占一项
    //   训练 pc=0x1044（off=2）的 T0 计数器 1→2；预测同块 off=2 应读到 2，
    //   off=0 读到另一项（0）。已交付实例忽略 off，两种预测都读到 2。
    // -----------------------------------------------------------------------
    pc_p = 39'h0000_0000_1044;                        // pc[3:1] = 2
    t_train(pc_p, 3'd0, 3'd0, 3'd0, 2'd1, 3'd0, 1'b1, 3'd0);
    t_train_end();
    t_predict(pc_p, 3'd2);
    t0_b = t_t0ctr[0];
    t_predict(pc_p, 3'd0);
    t0_rtl = t_t0ctr[0];
    chk(t0_b == 2'd2, "V1 per-PC T0 entry keyed by branch halfword (off=2)");
    chk(t0_rtl != 2'd2, "V1 off=0 reads a different T0 entry");
    // RTL 实例（PER_PC=0）在同一地址上，两次预测读到同一项
    chk(u_tage_rtl.o_f3_t0_ctr[0] == 2'd2,
        "V1 mutation: block-indexed RTL reads the same entry for any off");

    // -----------------------------------------------------------------------
    // V2：PredT0Always —— tagged provider 时 T0 仍训练
    // -----------------------------------------------------------------------
    t_train(pc_p, 3'd2, 3'd0, 3'd3, 2'd1, 3'd0, 1'b1, 3'd0);
    chk(u_tage_b.s_t0_wr_en[0] === 1'b1, "V2 T0 written while T2 is provider");
    chk(u_tage_b.s_t0_data[0] === 2'd2, "V2 T0 counter increments 1 -> 2");
    chk(u_tage_b.s_wr_en[0][1] === 1'b1, "V2 provider table still trained");
    chk(u_tage_rtl.s_t0_wr_en[0] === 1'b0,
        "V2 mutation: shipped RTL does not train T0 when a tagged table provides");
    t_train_end();

    // -----------------------------------------------------------------------
    // V3：PredTageFull —— 弱 provider（ctr=4）同拍训练 alt 表
    // -----------------------------------------------------------------------
    t_train(pc_p, 3'd3, 3'd1, 3'd4, 2'd0, 3'd2, 1'b0, 3'd0);
    chk(u_tage_b.s_wr_en[0][2] === 1'b1, "V3 provider (T3) trained");
    chk(u_tage_b.s_wr_en[0][0] === 1'b1, "V3 alt table (T1) trained on weak provider");
    chk(u_tage_b.s_wr_data[0][0][3:1] === 3'd1, "V3 alt counter steps 2 -> 1 (not-taken)");
    chk(u_tage_b.s_wr_data[0][0][0] === 1'b1, "V3 alt entry keeps u=1 (useful)");
    chk(u_tage_rtl.s_wr_en[0][0] === 1'b0,
        "V3 mutation: shipped RTL never trains the alt table");
    t_train_end();

    // 强 provider（ctr=5）不应牵动 alt：只在弱态才训练
    t_train(pc_p, 3'd3, 3'd1, 3'd5, 2'd0, 3'd2, 1'b1, 3'd0);
    chk(u_tage_b.s_wr_en[0][0] === 1'b0, "V3 strong provider does not touch alt");
    t_train_end();

    // -----------------------------------------------------------------------
    // V4：PredGhrSpec —— F3 预测侧插入，E1 解析不改历史
    // -----------------------------------------------------------------------
    @(negedge clk);
    h_f3v   = 1'b1;
    h_f3ins = 4'b0101;          // 块 A、C 各一条 on-path cond
    h_f3bit = 4'b0011;          // A taken、C not-taken
    @(negedge clk);
    h_f3v = 1'b0; h_f3ins = '0; h_f3bit = '0;
    chk(h_ghr[1:0] == 2'b10, "V4 F3 inserts predicted directions (A=1 then C=0)");
    chk(h_ghr_rtl[1:0] == 2'b00, "V4 mutation: shipped path ignores F3 prediction");
    begin
      logic [BPU_GHR_BITS-1:0] snap, rtl_base;
      snap = h_ghr;
      @(negedge clk);
      h_updv = 4'b0001; h_updcond = 4'b0001; h_updtaken = 4'b0001;
      @(negedge clk);
      h_updv = '0; h_updcond = '0; h_updtaken = '0;
      chk(h_ghr == snap, "V4 spec mode: predicted-elsewhere branch not re-inserted");
      chk(h_ghr_rtl != snap, "V4 mutation: shipped RTL moves GHR at resolve");
      // 无预测快照的分支（fb=1）必须在解析时补插，否则历史永久丢一位
      rtl_base = h_ghr;
      @(negedge clk);
      h_updv = 4'b0001; h_updcond = 4'b0001; h_updtaken = 4'b0001; h_updfb = 4'b0001;
      @(negedge clk);
      h_updv = '0; h_updcond = '0; h_updtaken = '0; h_updfb = '0;
      chk(h_ghr == {rtl_base[BPU_GHR_BITS-2:0], 1'b1},
          "V4 no-snapshot branch is inserted at resolve (history not lost)");
    end

    // -----------------------------------------------------------------------
    // V5：PredHistFix —— 重定向恢复后补插正确路径的解析结果
    //   无快照（br_id 3 从未分配）：保持当前值 + 补插重定向分支（lane0）
    //   更年轻的 lane1（seq = rst_seq+1，不同 br_id）必须被丢弃。
    // -----------------------------------------------------------------------
    begin
      logic [BPU_GHR_BITS-1:0] base, snap, rtl_base;
      // 打开 GHR_SPEC 插入让历史再走两位，构造已知上下文
      @(negedge clk);
      h_f3v = 1'b1; h_f3ins = 4'b0001; h_f3bit = 4'b0001;
      @(negedge clk);
      h_f3v = 1'b0; h_f3ins = '0; h_f3bit = '0;
      base = h_ghr;
      rtl_base = h_ghr_rtl;
      @(negedge clk);
      h_rstv   = 1'b1; h_rstid = 2'd3; h_rstseq = 4'd5;
      h_updv   = 4'b0011; h_updcond = 4'b0011;
      h_updtaken = 4'b0001;            // lane0 taken，lane1 not-taken
      h_updseq[0] = 4'd5; h_updseq[1] = 4'd6;      // lane1 更年轻
      h_updbr[0]  = 2'd3; h_updbr[1]  = 2'd1;
      @(negedge clk);
      h_rstv = 1'b0; h_updv = '0; h_updcond = '0; h_updtaken = '0;
      chk(h_ghr == {base[BPU_GHR_BITS-2:0], 1'b1},
          "V5 fix: redirect branch outcome re-inserted after restore");
      chk(h_ghr_rtl == rtl_base,
          "V5 mutation: shipped RTL drops the whole cycle's history update");
      // 更老的 lane（seq = rst_seq-1 ⇒ delta 15）必须保留
      base = h_ghr;
      @(negedge clk);
      h_rstv   = 1'b1; h_rstid = 2'd3; h_rstseq = 4'd5;
      h_updv   = 4'b0011; h_updcond = 4'b0011; h_updtaken = 4'b0001;
      h_updseq[0] = 4'd4; h_updseq[1] = 4'd5;
      h_updbr[0]  = 2'd0; h_updbr[1]  = 2'd3;
      @(negedge clk);
      h_rstv = 1'b0; h_updv = '0; h_updcond = '0; h_updtaken = '0;
      chk(h_ghr == {base[BPU_GHR_BITS-2:0], 1'b1},
          "V5 older lane kept, younger lane dropped");
      // 有快照时：恢复到快照 + 补插
      @(negedge clk);
      h_chkv = 2'b01; h_chkid[0] = 2'd2;
      @(negedge clk);
      h_chkv = '0;
      snap = h_ghr;
      @(negedge clk);
      h_f3v = 1'b1; h_f3ins = 4'b0001; h_f3bit = 4'b0000;
      @(negedge clk);
      h_f3v = 1'b0; h_f3ins = '0; h_f3bit = '0;
      chk(h_ghr != snap, "V5 history advanced past the checkpoint");
      @(negedge clk);
      h_rstv = 1'b1; h_rstid = 2'd2; h_rstseq = 4'd9;
      h_updv = 4'b0001; h_updcond = 4'b0001; h_updtaken = 4'b0001;
      h_updseq[0] = 4'd9; h_updbr[0] = 2'd2;
      @(negedge clk);
      h_rstv = 1'b0; h_updv = '0; h_updcond = '0; h_updtaken = '0;
      chk(h_ghr == {snap[BPU_GHR_BITS-2:0], 1'b1},
          "V5 checkpoint restore then re-insert");
    end

    // -----------------------------------------------------------------------
    // V7：RAS 无快照保留（KEEP_ON_NO_CHK）
    // -----------------------------------------------------------------------
    r_push1(VA_W'(16'h0300) >> 1);
    r_push1(VA_W'(16'h0304) >> 1);
    r_push1(VA_W'(16'h0308) >> 1);
    chk(r_ptr == 6'd3 && r_ptr_rtl == 6'd3, "V7 both RAS instances 3 deep");
    @(negedge clk);
    r_rstv = 1'b1; r_rstid = 2'd2;      // 从未分配
    @(negedge clk);
    r_rstv = 1'b0;
    chk(r_ptr == 6'd3, "V7 keep: stack survives a redirect without a snapshot");
    chk(r_top[0] == (VA_W'(16'h0308) >> 1), "V7 keep: top unchanged");
    chk(r_ptr_rtl == 6'd0, "V7 mutation: shipped RTL clears the stack");
    // 有快照时仍然精确恢复
    @(negedge clk);
    r_chkv = 2'b01; r_chkid[0] = 2'd1;
    @(negedge clk);
    r_chkv = '0;
    r_push1(VA_W'(16'h030c) >> 1);
    @(negedge clk);
    r_rstv = 1'b1; r_rstid = 2'd1;
    @(negedge clk);
    r_rstv = 1'b0;
    chk(r_ptr == 6'd3, "V7 exact checkpoint restore still works");

    // -----------------------------------------------------------------------
    // V8：PredBtbTwoSlot —— 训练写保留另一个 FTB 槽
    //   G1：off=1 的 taken JAL + 快照带的 off=5 cond 槽 ⇒ 读回两槽
    //   G2（变异）：快照不带槽 ⇒ 只写 slot0
    // -----------------------------------------------------------------------
    begin
      logic [VA_W-1:0] g1, g2, pc_b1, pc_b2;
      int b1, b2;
      g1    = 39'h0000_0000_4000;
      pc_b1 = g1 + 39'd16 + 39'd2;         // 块 1，off = 1
      b1    = int'(pc_b1[5:4]);
      g2    = 39'h0000_0000_6000;
      pc_b2 = g2 + 39'd16 + 39'd2;
      b2    = int'(pc_b2[5:4]);
      b_train(4'd1, pc_b1, BPU_BTYPE_JAL, 1'b1, g1 + 39'h300,
              1'b0, 1'b1, 3'd5, g1 + 39'h380);
      b_predict(g1, g1 + 39'd64);
      chk(b_f3slots[b1] == 2'd2, "V8 both FTB slots survive a training write");
      chk(b_f3dir[b1] == 1'b1, "V8 block still predicts taken");
      chk(u_top.u_btb.o_f3_slot_off[b1][0] == 3'd1, "V8 slot0 = resolving branch");
      chk(u_top.u_btb.o_f3_slot_off[b1][1] == 3'd5, "V8 slot1 = preserved snapshot slot");
      b_predict_end();
      // 变异：同样的分支但快照不带另一个槽
      b_train(4'd2, pc_b2, BPU_BTYPE_JAL, 1'b1, g2 + 39'h300,
              1'b0, 1'b0, 3'd0, '0);
      b_predict(g2, g2 + 39'd64);
      chk(b_f3slots[b2] == 2'd1, "V8 mutation: without the snapshot only slot0 exists");
      b_predict_end();
    end

    // -----------------------------------------------------------------------
    // V8b：快照归属校验 —— 别的 64 B 组的槽不得被搬进本项
    //   实测 i1 根因：ftq_id 复用/未回填时 E1 读到别的组的快照，BTB_2SLOT 会把
    //   那组的槽（off/target/btype）写进本项，F3 于是在**非分支地址**上截断并
    //   改道（0x80002c3a 被静默跳过）。归属行不匹配 ⇒ 只写 slot0。
    // -----------------------------------------------------------------------
    begin
      logic [VA_W-1:0] g4, pc_f;
      int bf;
      g4   = 39'h0000_0000_c000;
      pc_f = g4 + 39'd16 + 39'd2;          // 块 1，off = 1
      bf   = int'(pc_f[5:4]);
      b_line_use = 1'b1;
      b_line_ovr = (g4 + 39'h40) >> 6;      // 伪造：快照来自下一行
      b_train(4'd4, pc_f, BPU_BTYPE_JAL, 1'b1, g4 + 39'h300,
              1'b0, 1'b1, 3'd3, g4 + 39'h380);
      b_line_use = 1'b0;
      b_predict(g4, g4 + 39'd64);
      chk(b_f3slots[bf] == 2'd1, "V8b foreign-line snapshot rejected");
      chk(!u_top.u_btb.o_f3_slot_vld[bf][1], "V8b no foreign slot1 written");
      b_predict_end();
    end

    // -----------------------------------------------------------------------
    // V8c：第二个槽真正到达交付边界（双槽契约）
    //   块内两个 cond 分支：slot0=off1、slot1=off5。S3 之后 uBTB 两个槽都存（方向
    //   计数决定 F1 预测哪一条），这里把 off1 的方向压成 not-taken ⇒ F1 预测 off5，
    //   方向也只对 off5 有效。F3 必须取 **slot1** 的 off/target 落截断点；旧实现
    //   固定取 slot0（off1），方向和目标会错配到另一条分支。
    //   方向来源：系统默认 GHR_SPEC=0（解析历史）下，本用例的合成训练折叠（meta.fold=0）
    //   与预测拍的真实折叠不同 ⇒ 带 tag 的表按设计必然 miss，方向由 T0 基表给出。
    //   T0 是**盲写**，训练侧必须带回预测时读到的计数器：这里显式声明"热 taken"
    //   （t0_ctr=3），等价于真实核心从 F3 快照带回 provider/ctr 的那条通路。
    // -----------------------------------------------------------------------
    begin
      logic [VA_W-1:0] g5, pc_a, pc_b;
      int bc, i;
      g5   = 39'h0000_0000_e000;
      pc_a = g5 + 39'd16 + 39'd2;          // 块 1，off = 1
      pc_b = g5 + 39'd16 + 39'd10;         // 块 1，off = 5
      bc   = int'(pc_a[5:4]);
      // slot0 = off1（快照带 off5）
      b_train(4'd6, pc_a, BPU_BTYPE_COND, 1'b1, g5 + 39'h300,
              1'b0, 1'b1, 3'd5, g5 + 39'h380, 2'd3);
      // S3（uBTB 每块 2 槽）：uBTB 现在**同时**保存 off1 与 off5，F1 默认取 off
      // 较小（程序序更早）的那条，也就是 off1 —— 本用例要验证的契约却是"F1 预测
      // off5 ⇒ F3 取 slot1"，所以先把 off1 的方向计数压到 not-taken（两次解析：
      // 3→2→1），F1 就会改选 off5。not-taken 解析不写 FTB/uBTB 表体，只动方向计数。
      for (i = 0; i < 2; i++) begin
        b_train(4'(10 + i), pc_a, BPU_BTYPE_COND, 1'b0, g5 + 39'h300,
                1'b0, 1'b0, 3'd0, '0, 2'd0);
      end
      // slot1 = off5（快照带 off1）；多训几次让 T0 对 off5 判 taken
      for (i = 0; i < 3; i++) begin
        b_train(4'(7 + i), pc_b, BPU_BTYPE_COND, 1'b1, g5 + 39'h380,
                1'b0, 1'b1, 3'd1, g5 + 39'h300, 2'd3);
      end
      b_predict(g5, g5 + 39'd64);
      chk(b_f3slots[bc] == 2'd2, "V8c both FTB slots present");
      chk(u_top.u_btb.o_f3_slot_off[bc][0] == 3'd1 &&
          u_top.u_btb.o_f3_slot_off[bc][1] == 3'd5, "V8c slots sorted by off");
      chk(b_f3dir[bc] == 1'b1, "V8c direction belongs to the off5 branch");
      chk(b_f3mask[bc[1]][(bc[0] * 8) + 5] == 1'b1,
          "V8c truncation point = slot1 off (5)");
      chk(b_f3mask[bc[1]][(bc[0] * 8) + 1] == 1'b0,
          "V8c slot0 off (1) not used for the off5 direction");
      chk(b_f3tgt[bc] == (g5 + 39'h380), "V8c target = slot1 target");
      b_predict_end();
    end

    // -----------------------------------------------------------------------
    // V9：uBTB RVC 位（链接长度）随项存储
    // -----------------------------------------------------------------------
    begin
      logic [VA_W-1:0] g3, pc_c;
      int b3;
      g3   = 39'h0000_0000_8000;
      pc_c = g3 + 39'd2;                    // 块 0，off = 1
      b3   = int'(pc_c[5:4]);
      b_train(4'd3, pc_c, BPU_BTYPE_JAL, 1'b1, g3 + 39'h200,
              1'b1, 1'b0, 3'd0, '0);
      @(negedge clk);
      b_f1pc = g3; b_f1v = 1'b1;
      #0.2;
      chk(b_f1taken[b3] == 1'b1, "V9 uBTB hit for the RVC call");
      chk(u_top.ubtb_rvc[b3] == 1'b1, "V9 uBTB stores the RVC link-length bit");
      b_f1v = 1'b0;
      @(negedge clk);
    end

    // -----------------------------------------------------------------------
    // V10（R1/I-594 投递层单向）：F1 **没有** taken 预测（L0BTB/快跳关），
    //   而 FTB 双槽与 TAGE 的方向状态都在 ⇒ 旧口径 F3 沉默（`cmp_off_eq` 两条都不
    //   匹配），把 TAGE 的 taken 丢掉；新口径必须按程序序落**最早的有效槽**。
    //   训练序列与 V8c 完全相同（已证明能造出 slots={1,5} 且 T0 判 taken），只把
    //   L0BTB 关掉来复现"投递地板"的成因（uBTB 失配、FTB/TAGE 仍在）。
    // -----------------------------------------------------------------------
    begin
      logic [VA_W-1:0] g6, pc_6a, pc_6b;
      int b6, i6;
      g6    = 39'h0000_0000_9000;
      pc_6a = g6 + 39'd2;                  // 块 0，off = 1
      pc_6b = g6 + 39'd16 + 39'd10;        // 块 1，off = 5
      b6    = int'(pc_6a[5:4]);
      b_l0  = 1'b1;
      // T0 是**块粒度**的：只练本块（bank 0）那条，连续 taken 饱和到 3，
      // 避免任何 not-taken 解析（那会把盲写计数打回 0）。
      for (i6 = 0; i6 < 4; i6++) begin
        b_train(4'(6 + i6), pc_6a, BPU_BTYPE_COND, 1'b1, g6 + 39'h300,
                1'b0, 1'b1, 3'd5, g6 + 39'h380, 2'd3);
      end
      // 关 L0BTB/快跳：F1 不再有 taken 预测（`f3_off_q` 退化成快跳对/0），
      // 但 FTB 双槽与 TAGE 的 T0 状态都保留 ⇒ 正是"投递地板"的复现形态。
      b_l0 = 1'b0;
      b_predict(g6, g6 + 39'd64);
      chk(b_f1taken[b6] == 1'b0, "V10 F1 has no taken prediction (L0BTB off)");
      chk(b_f3slots[b6] == 2'd2, "V10 both FTB slots survive");
      chk(b_f3dir[b6] == 1'b1, "V10 TAGE taken lands as pred_taken (R1)");
      chk(b_f3mask[b6[1]][(b6[0] * 8) + 1] == 1'b1,
          "V10 truncation point = earliest slot off (1)");
      chk(b_f3tgt[b6] == (g6 + 39'h300), "V10 target = earliest slot target");
      b_predict_end();
      b_l0 = 1'b1;
    end

    repeat (2) @(negedge clk);
    $display("TB bpu_v2: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_bpu_v2");
    else             $display("FAILED tb_openpif_bpu_v2");
    $finish;
  end

  // V1 判定helper：B 实例的 T0 读口（off 由 i_f1_off 决定）
  function automatic bit t0ctr_hit(input logic [1:0] exp);
    return (u_tage_b.t0_rd_c[0] == exp);
  endfunction

endmodule
