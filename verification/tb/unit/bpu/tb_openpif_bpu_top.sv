// tb_openpif_bpu_top.sv — BPU 顶层：F1/F3 接口契约、SUQ 训练闭环、PMU 事件、无效化
//
// 覆盖（回归项对应 plan/ongoing/ledger_review.tsv）：
//   P1  复位：无 busy / 无预测 / 无 PMU 事件
//   P2  冷启动 F3 判 not-taken
//   P3  JAL 经 SUQ 训练 → uBTB 命中，且 uBTB btype 编码正确（M-06）
//   P4  cond 误判 PMU 事件（E1+1 单样本，M-06）
//   P5  PMU 不混拍：方向错/目标错落在各自的样本上（M-06）
//   P6  not-taken 条件分支不写 uBTB（M-06）
//   P7  F3 br_mask 半字位号正确（块 A/B → 半区 0，块 C/D → 半区 1，M-06）
//   P8  F3 ras_action：预测 RET → pop（M-06）
//   P9  SUQ 重定向过滤：被重定向作废的样本不训练（M-07）
//   P10 RVC call 的 RAS 链接地址 = pc+2（M-05）
//   P11 satp 清 uBTB / fence.i / BHT_INV 扫掠完成
//   P15 override 观测口径反向自检：方向一致、目标不同 ⇒ 旧谓词=1、新谓词=0（I-198）
`timescale 1ns/1ps
module tb_openpif_bpu_top;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [VA_W-1:0] i_f1_pc, i_f2_pc;
  logic i_f1_valid, i_f2_valid;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] i_f1_way_pred;
  logic [BPU_FETCH_BLOCKS-1:0] o_f1_taken, o_f1_pred, o_f3_dir, o_f3_override;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] o_f1_target, o_f3_target;
  logic [BPU_FETCH_BLOCKS-1:0][1:0] o_f1_btype, o_f3_br_slots, o_f3_ras_action;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_f1_off, o_f3_way_pred;
  logic [BPU_FETCH_BLOCKS-1:0] o_f1_rvc;      // I-201：命中项分支的长度（RVC）
  logic [1:0][BPU_MASK_W-1:0] o_f3_br_mask;
  bpu_grp_meta_t o_f3_meta;
  logic [1:0] i_e1_br_valid, i_e1_taken, i_e1_rvc;
  logic [1:0][3:0] i_e1_seq;
  logic [1:0][BPU_BR_ID_W-1:0] i_e1_br_id;
  logic [1:0][2:0] i_e1_btype;
  logic [1:0][1:0] i_e1_call_ret;
  logic [1:0][VA_W-1:0] i_e1_pc, i_e1_target;
  bpu_meta_t [1:0] i_e1_meta;
  logic [1:0] i_chk_valid;
  logic [1:0][BPU_BR_ID_W-1:0] i_chk_br_id;
  logic i_restore_valid, i_trap_flush, i_fence_i, i_satp_wr;
  logic [BPU_BR_ID_W-1:0] i_restore_br_id;
  logic [3:0] i_restore_seq;
  logic i_mhcr_bpe, i_mhcr_btb, i_mhcr_ibpe, i_mhcr_rs, i_mhcr_l0btb;
  logic i_mcor_bht_inv, i_mcor_btb_inv, i_mcor_ibp_inv, i_mcor_l0btb_inv, i_mcor_ras_inv;
  logic [63:0] o_pmu_evt;
  logic [31:0] o_dbg_ubtb_hit, o_dbg_ftb_hit, o_dbg_tage_mispred, o_dbg_ittage_mispred;
  logic [127:0] o_dbg;
  logic o_busy;

  openpif_bpu_top dut (
      .clk_i (clk), .rst_n (rst_n),
      .i_f1_pc (i_f1_pc), .i_f1_valid (i_f1_valid), .i_f1_way_pred (i_f1_way_pred),
      .o_f1_taken (o_f1_taken), .o_f1_target (o_f1_target), .o_f1_pred (o_f1_pred),
      .o_f1_btype (o_f1_btype), .o_f1_off (o_f1_off), .o_f1_rvc (o_f1_rvc),
      .i_f2_pc (i_f2_pc), .i_f2_valid (i_f2_valid),
      .o_f3_dir (o_f3_dir), .o_f3_target (o_f3_target), .o_f3_override (o_f3_override),
      .o_f3_br_mask (o_f3_br_mask), .o_f3_br_slots (o_f3_br_slots),
      .o_f3_way_pred (o_f3_way_pred), .o_f3_ras_action (o_f3_ras_action),
      .o_f3_meta (o_f3_meta),
      .i_e1_br_valid (i_e1_br_valid), .i_e1_br_id (i_e1_br_id), .i_e1_seq (i_e1_seq),
      .i_e1_btype (i_e1_btype), .i_e1_call_ret (i_e1_call_ret),
      .i_e1_pc (i_e1_pc), .i_e1_taken (i_e1_taken), .i_e1_target (i_e1_target),
      .i_e1_rvc (i_e1_rvc), .i_e1_meta (i_e1_meta),
      .i_chk_valid (i_chk_valid), .i_chk_br_id (i_chk_br_id),
      .i_restore_valid (i_restore_valid), .i_restore_br_id (i_restore_br_id),
      .i_restore_seq (i_restore_seq),
      .i_trap_flush (i_trap_flush), .i_fence_i (i_fence_i), .i_satp_wr (i_satp_wr),
      .i_mhcr_bpe (i_mhcr_bpe), .i_mhcr_btb (i_mhcr_btb), .i_mhcr_ibpe (i_mhcr_ibpe),
      .i_mhcr_rs (i_mhcr_rs), .i_mhcr_l0btb (i_mhcr_l0btb),
      .i_mcor_bht_inv (i_mcor_bht_inv), .i_mcor_btb_inv (i_mcor_btb_inv),
      .i_mcor_ibp_inv (i_mcor_ibp_inv), .i_mcor_l0btb_inv (i_mcor_l0btb_inv),
      .i_mcor_ras_inv (i_mcor_ras_inv),
      .o_pmu_evt (o_pmu_evt), .o_dbg_ubtb_hit (o_dbg_ubtb_hit),
      .o_dbg_ftb_hit (o_dbg_ftb_hit), .o_dbg_tage_mispred (o_dbg_tage_mispred),
      .o_dbg_ittage_mispred (o_dbg_ittage_mispred), .o_dbg (o_dbg), .o_busy (o_busy)
  );

  localparam logic [VA_W-1:0] PC  = 39'h0000_0000_1240;
  localparam logic [VA_W-1:0] TGT = 39'h0000_0000_1300;

  // 预测一拍，然后空两拍让 F3 定案。
  task automatic predict(input logic [VA_W-1:0] pc);
    @(negedge clk);
    i_f1_pc    = pc;
    i_f1_valid = 1'b1;
    i_f2_pc    = pc;
    i_f2_valid = 1'b1;
    @(negedge clk);
    i_f1_valid = 1'b0;
    i_f2_valid = 1'b0;
    @(negedge clk);
  endtask

  // 契约 5 的严格时序：i_f2_pc = i_f1_pc 晚 1 拍的同一组。F3 的 BTB/TAGE/snapshot
  // 在"F2 有效拍之后"同拍成立。PredictRasSpec 的 push/pop 需要这条时序。
  task automatic predict_seq(input logic [VA_W-1:0] pc);
    @(negedge clk);
    i_f1_pc = pc; i_f1_valid = 1'b1; i_f2_valid = 1'b0;
    @(negedge clk);
    // 占位组必须落在没有训练项的区域：它的 F3 也在预测流里，有项就会 push。
    i_f1_pc = pc + 39'h1_0000; i_f2_pc = pc; i_f2_valid = 1'b1;
    @(negedge clk);              // F3 拍
    i_f1_valid = 1'b0; i_f2_valid = 1'b0;
    #0.1;
  endtask

  // 一条 E1 解析样本；训练经内部 SUQ 在 E1+1 出队，写表在之后可见。
  task automatic e1_one(input logic [3:0] seq,
                        input logic [VA_W-1:0] pc,
                        input logic [2:0] btype,
                        input logic taken,
                        input logic [VA_W-1:0] tgt,
                        input logic [1:0] call_ret,
                        input logic rvc,
                        input logic pred_taken);
    @(negedge clk);
    i_e1_br_valid   = 2'b01;
    i_e1_br_id[0]   = 2'd0;
    i_e1_seq[0]     = seq;
    i_e1_btype[0]   = btype;
    i_e1_pc[0]      = pc;
    i_e1_taken[0]   = taken;
    i_e1_target[0]  = tgt;
    i_e1_call_ret[0]= call_ret;
    i_e1_rvc[0]     = rvc;
    i_e1_meta[0].valid      = 1'b1;
    i_e1_meta[0].pred_taken = pred_taken;
    i_e1_meta[0].pred_target= tgt[VA_W-1:1];
    @(negedge clk);
    i_e1_br_valid = '0;
    i_e1_rvc     = '0;
  endtask

  task automatic train_one(input logic [3:0] seq,
                           input logic [VA_W-1:0] pc,
                           input logic [2:0] btype,
                           input logic taken,
                           input logic [VA_W-1:0] tgt);
    e1_one(seq, pc, btype, taken, tgt, 2'b00, 1'b0, taken);
    repeat (3) @(negedge clk);   // SUQ 出队 + 表写
  endtask

  // 训练流监视器：记录 SUQ 出队顺序（M-07 的「按程序序训练」证据）
  logic [VA_W-1:0] mon_pc [0:15];
  int              mon_n;
  always @(posedge clk) begin
    if (rst_n) begin
      if (dut.train_vld[0] && (mon_n < 16)) begin
        mon_pc[mon_n] = dut.train_pc[0];
        mon_n = mon_n + 1;
      end
      if (dut.train_vld[1] && (mon_n < 16)) begin
        mon_pc[mon_n] = dut.train_pc[1];
        mon_n = mon_n + 1;
      end
    end
  end

  initial begin
    mon_n = 0;
    i_f1_pc = '0; i_f2_pc = '0; i_f1_valid = 1'b0; i_f2_valid = 1'b0;
    i_f1_way_pred = '0; i_e1_br_valid = '0; i_e1_br_id = '0; i_e1_seq = '0;
    i_e1_btype = '0; i_e1_call_ret = '0; i_e1_pc = '0; i_e1_taken = '0;
    i_e1_target = '0; i_e1_rvc = '0; i_e1_meta = '0;
    i_chk_valid = '0; i_chk_br_id = '0; i_restore_valid = 1'b0;
    i_restore_br_id = '0; i_restore_seq = '0;
    i_trap_flush = 1'b0; i_fence_i = 1'b0; i_satp_wr = 1'b0;
    i_mhcr_bpe = 1'b1; i_mhcr_btb = 1'b1; i_mhcr_ibpe = 1'b1;
    i_mhcr_rs = 1'b1; i_mhcr_l0btb = 1'b1;
    i_mcor_bht_inv = 1'b0; i_mcor_btb_inv = 1'b0; i_mcor_ibp_inv = 1'b0;
    i_mcor_l0btb_inv = 1'b0; i_mcor_ras_inv = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // --- P1：复位后无 busy、无预测、无 PMU 事件 ---------------------------
    chk(o_busy == 1'b0, "P1 no busy after reset");
    chk(o_f1_taken == '0, "P1 no F1 prediction");
    chk(o_pmu_evt == '0, "P1 no PMU event");

    // --- P2：冷启动预测（TAGE T0=0 ⇒ not-taken），F3 有效路径不挂死 --------
    predict(PC);
    chk(o_f3_dir[0] == 1'b0, "P2 cold prediction not-taken");

    // --- P3：JAL 经 SUQ 训练 ⇒ uBTB 命中，类型编码正确 --------------------
    train_one(4'd1, PC, BPU_BTYPE_JAL, 1'b1, TGT);
    i_f1_pc = PC;
    i_f1_valid = 1'b1;
    #0.2;                      // uBTB 组合读：同拍可见
    chk(o_f1_taken[0] == 1'b1, "P3 uBTB learned JAL");
    chk(o_f1_target[0] == TGT, "P3 uBTB target");
    chk(o_f1_btype[0] == 2'd1, "P3 uBTB btype == jal (2-bit code)");
    i_f1_valid = 1'b0;

    // --- P4：cond 误判事件（同一 E1+1 样本）-------------------------------
    // 预测 not-taken、实测 taken、目标一致 ⇒ 只有方向错。
    e1_one(4'd2, PC, BPU_BTYPE_COND, 1'b1, TGT, 2'b00, 1'b0, 1'b0);
    // e1_one 返回时正好是 E1+1：PMU 用的是同拍寄存样本
    chk(o_pmu_evt[7] == 1'b1, "P4 cond-branch event 0x07");
    chk(o_pmu_evt[6] == 1'b1, "P4 cond-mispred event 0x06");
    chk(o_pmu_evt[27] == 1'b0, "P4 no target-mispred when target matches");
    @(negedge clk);
    chk(o_pmu_evt[6] == 1'b0, "P4 event is a single-cycle pulse");

    // --- P5：PMU 不混拍：方向正确、目标错的下一样本必须单独计 0x06/0x27 ---
    // S0：方向错、目标对；S1：方向对、目标错（相邻两拍）。
    @(negedge clk);
    i_e1_br_valid   = 2'b01;
    i_e1_btype[0]   = BPU_BTYPE_COND;
    i_e1_pc[0]      = PC;
    i_e1_taken[0]   = 1'b1;
    i_e1_target[0]  = TGT;
    i_e1_meta[0].valid      = 1'b1;
    i_e1_meta[0].pred_taken = 1'b0;              // 方向错
    i_e1_meta[0].pred_target= TGT[VA_W-1:1];     // 目标对
    @(negedge clk);
    chk(o_pmu_evt[6] == 1'b1 && o_pmu_evt[27] == 1'b0, "P5 S0: dir wrong only");
    // 同拍换成 S1（方向对、目标错）
    i_e1_taken[0]   = 1'b1;
    i_e1_target[0]  = TGT + 39'h40;
    i_e1_meta[0].pred_taken = 1'b1;              // 方向对
    i_e1_meta[0].pred_target= TGT[VA_W-1:1];     // 目标错
    @(negedge clk);
    i_e1_br_valid = '0;
    chk(o_pmu_evt[6] == 1'b1, "P5 S1: target-only mispredict still sets 0x06");
    chk(o_pmu_evt[27] == 1'b1, "P5 S1: target-mispred uses its own sample");
    @(negedge clk);
    chk(o_pmu_evt[6] == 1'b0 && o_pmu_evt[27] == 1'b0, "P5 events drain");

    // --- P6：not-taken 条件分支不得写 uBTB（M-06）--------------------------
    train_one(4'd6, PC + 39'h80, BPU_BTYPE_COND, 1'b0, PC + 39'h84);
    i_f1_pc = PC + 39'h80;
    i_f1_valid = 1'b1;
    #0.2;
    chk(o_f1_taken[0] == 1'b0, "P6 not-taken cond installs no uBTB entry");
    i_f1_valid = 1'b0;

    // --- P7：br_mask 半字位号（块 A/B → 半区 0，块 C/D → 半区 1）----------
    // 每组 64 B = 4 块；块 C 的 pc[5:4]=2、块 D 的 pc[5:4]=3。
    begin
      logic [VA_W-1:0] pc_c, pc_d;
      pc_c = PC + 39'd32;        // 块 C（b=2）：半区 1，位号 = off
      pc_d = PC + 39'd48;        // 块 D（b=3）：半区 1，位号 = 8 + off
      train_one(4'd7, pc_c, BPU_BTYPE_JAL, 1'b1, TGT);
      train_one(4'd8, pc_d, BPU_BTYPE_JAL, 1'b1, TGT + 39'h20);
      @(negedge clk);
      i_f1_pc = PC; i_f1_valid = 1'b1;
      i_f2_pc = PC; i_f2_valid = 1'b1;
      @(negedge clk);
      i_f1_valid = 1'b0;
      i_f2_valid = 1'b0;
      #0.2;
      chk(o_f3_dir[2] == 1'b1, "P7 block C taken");
      chk(o_f3_br_mask[1][4'(pc_c[3:1])] == 1'b1,
          $sformatf("P7 block C mask bit %0d", pc_c[3:1]));
      chk(o_f3_dir[3] == 1'b1, "P7 block D taken");
      chk(o_f3_br_mask[1][4'(8 + pc_d[3:1])] == 1'b1,
          $sformatf("P7 block D mask bit %0d", 8 + pc_d[3:1]));
      chk(o_f3_br_mask[0] == '0, "P7 no mask bits in half 0");
      @(negedge clk);
    end

    // --- P8：F3 ras_action：RET → pop -------------------------------------
    begin
      logic [VA_W-1:0] pc_r, grp_r;
      pc_r  = PC + 39'd96;       // 另一个组，避免与上测同块
      grp_r = pc_r & ~VA_W'(64 - 1);
      train_one(4'd9, pc_r, BPU_BTYPE_RET, 1'b1, TGT);
      @(negedge clk);
      // i_f1_pc / i_f2_pc 是 64 B 组基址（4 块 = 组基址 +0/16/32/48）
      i_f1_pc = grp_r; i_f1_valid = 1'b1;
      i_f2_pc = grp_r; i_f2_valid = 1'b1;
      @(negedge clk);
      i_f1_valid = 1'b0;
      i_f2_valid = 1'b0;
      #0.2;
      chk(o_f3_ras_action[pc_r[5:4]] == 2'b10, "P8 RET block asks pop");
      @(negedge clk);
    end

    // --- P9：SUQ 重定向过滤（M-07）---------------------------------------
    // 两条入队，seq=11 的分支重定向 ⇒ 更年轻的 seq=12 不得训练。
    begin
      logic [VA_W-1:0] pc_y, TGT2;
      pc_y = PC + 39'd512;
      TGT2 = TGT + 39'h40;
      @(negedge clk);
      i_e1_br_valid = 2'b11;
      i_e1_br_id[0] = 2'd0; i_e1_seq[0] = 4'd11;
      i_e1_br_id[1] = 2'd1; i_e1_seq[1] = 4'd12;
      i_e1_pc[0] = pc_y;       i_e1_pc[1] = pc_y + 39'd16;
      i_e1_btype[0] = BPU_BTYPE_JAL; i_e1_btype[1] = BPU_BTYPE_JAL;
      i_e1_taken = 2'b11;
      i_e1_target[0] = TGT; i_e1_target[1] = TGT2;
      i_e1_meta[0].pred_taken = 1'b1; i_e1_meta[1].pred_taken = 1'b1;
      i_e1_meta[0].pred_target = TGT[VA_W-1:1];
      i_e1_meta[1].pred_target = TGT2[VA_W-1:1];
      // 同拍重定向（seq=11）：seq=12 属于错误路径
      i_restore_valid = 1'b1;
      i_restore_br_id = 2'd1;
      i_restore_seq   = 4'd11;
      @(negedge clk);
      i_e1_br_valid   = '0;
      i_restore_valid = 1'b0;
      repeat (4) @(negedge clk);
      i_f1_pc = pc_y; i_f1_valid = 1'b1;
      #0.2;
      chk(o_f1_taken[1] == 1'b0, "P9 wrong-path sample is not trained");
      i_f1_valid = 1'b0;
    end

    // --- P9b：SUQ 按程序序训练（同拍乱序解析）----------------------------
    // 同拍入队：lane0 = seq 6、lane1 = seq 5（乱序解析）⇒ 出队必须先 5 后 6。
    begin
      logic [VA_W-1:0] pc5, pc6;
      pc5 = PC + 39'd640;      // 组内块 0
      pc6 = PC + 39'd656;      // 组内块 1
      mon_n = 0;
      @(negedge clk);
      i_e1_br_valid = 2'b11;
      i_e1_br_id    = 2'b00;
      i_e1_seq[0]   = 4'd6;
      i_e1_seq[1]   = 4'd5;
      i_e1_btype    = {BPU_BTYPE_JAL, BPU_BTYPE_JAL};
      i_e1_pc[0]    = pc6;
      i_e1_pc[1]    = pc5;
      i_e1_taken    = 2'b11;
      i_e1_target[0]= TGT;
      i_e1_target[1]= TGT;
      i_e1_meta[0].pred_taken = 1'b1;
      i_e1_meta[1].pred_taken = 1'b1;
      i_e1_meta[0].pred_target= TGT[VA_W-1:1];
      i_e1_meta[1].pred_target= TGT[VA_W-1:1];
      @(negedge clk);
      i_e1_br_valid = '0;
      repeat (3) @(negedge clk);
      chk(mon_n >= 2, "P9b two samples trained");
      chk(mon_pc[0] == pc5 && mon_pc[1] == pc6,
          "P9b training order follows program seq (5 then 6)");
    end

    // --- P10：RVC call 的 RAS 链接地址 = pc+2（M-05 / PredRasSpec）---------
    // candidate B 在 F3 预测侧 push：先让 uBTB/FTB 学会这条 RVC call，再预测它
    // 所在组（F3 push，链接地址 = 块基址 + 2*off + 2），最后预测 ret 组取栈顶。
    begin
      logic [VA_W-1:0] pc_call, pc_ret, grp_c, grp_r;
      int              blk_c, blk_r;
      pc_call = PC + 39'd600;
      pc_ret  = PC + 39'd768;
      grp_c   = pc_call & ~VA_W'(64 - 1);
      grp_r   = pc_ret  & ~VA_W'(64 - 1);
      blk_c   = int'(pc_call[5:4]);
      blk_r   = int'(pc_ret[5:4]);
      // RVC call：链接地址 = pc_call + 2（uBTB 记 RVC 位）
      e1_one(4'd10, pc_call, BPU_BTYPE_JAL, 1'b1, TGT, 2'b01, 1'b1, 1'b1);
      repeat (3) @(negedge clk);
      train_one(4'd11, pc_ret, BPU_BTYPE_RET, 1'b1, '0);
      predict_seq(grp_c);                   // F3：push（预测侧）
      repeat (2) @(negedge clk);
      if (BPU_V2_RAS_SPEC) begin
        chk(dut.u_ras.o_ptr != 0, "P10 spec RAS pushed at F3");
      end
      predict_seq(grp_r);                   // F3：ret 取栈顶
      chk(o_f3_target[blk_r] == (pc_call + 39'd2),
          "P10 RVC call link address is pc+2");
      chk(o_f3_ras_action[blk_r] == 2'b10, "P10 ret block asks pop");
      @(negedge clk);
    end

    // --- P11：satp 写清 uBTB（扫掠结束后不再命中）-------------------------
    @(negedge clk);
    i_satp_wr = 1'b1;
    @(negedge clk);
    i_satp_wr = 1'b0;
    repeat (BPU_UBTB_DEPTH + 8) @(posedge clk);
    i_f1_pc = PC; i_f1_valid = 1'b1;
    #0.2;
    chk(o_f1_taken[0] == 1'b0, "P11 satp write cleared uBTB");
    i_f1_valid = 1'b0;

    // --- P12：fence.i 只清 uBTB，不阻塞 -----------------------------------
    @(negedge clk);
    i_fence_i = 1'b1;
    @(negedge clk);
    i_fence_i = 1'b0;
    repeat (BPU_UBTB_DEPTH + 8) @(posedge clk);
    chk(o_busy == 1'b0, "P12 fence.i completes without other invalidation");

    // --- P13：BHT_INV 扫掠 1024 拍 ---------------------------------------
    @(negedge clk);
    i_mcor_bht_inv = 1'b1;
    @(negedge clk);
    i_mcor_bht_inv = 1'b0;
    chk(o_busy == 1'b1, "P13 BHT_INV busy");
    repeat (1040) @(posedge clk);
    chk(o_busy == 1'b0, "P13 BHT_INV done");

    // --- P14：F3 预测快照（I-25）-------------------------------------------
    // 14a 快照的 fold 必须是 **F1 拍**的 GHR 折叠：E1 解析会移位 GHR，
    //     F3 拍再读 fold 就会得到另一份历史（写回的表项与预测时不同项）。
    begin
      logic [VA_W-1:0]      grp_s, pc_s, other;
      logic [BPU_TAGE_TABLES-1:0][9:0] fold_f1;
      bpu_meta_t            m;
      logic [63:0]          ghr_f1;

      grp_s = PC & ~VA_W'(64 - 1);
      pc_s  = grp_s;                       // 块 A
      other = PC + 39'd900;                // 另一条条件分支（只用来推进 GHR）

      // BHT_INV 之后 T0 复位成弱 taken(2)，方向判定的语义在 P2 已覆盖；
      // 这里只看快照字段，先把它清成冷态以外都不影响。
      @(negedge clk);
      i_f1_pc = grp_s; i_f1_valid = 1'b1;
      i_f2_pc = grp_s; i_f2_valid = 1'b1;
      #0.1;
      fold_f1 = dut.fold_tage;             // T 拍（F1）的折叠
      ghr_f1  = dut.ghr_obs;
      @(negedge clk);
      i_f1_valid = 1'b0; i_f2_valid = 1'b0;
      // T+1：解析一条 taken 条件分支 ⇒ GHR 移位，fold 自下一拍起改变
      i_e1_br_valid   = 2'b01;
      i_e1_br_id[0]   = 2'd0;
      i_e1_seq[0]     = 4'd13;
      i_e1_btype[0]   = BPU_BTYPE_COND;
      i_e1_pc[0]      = other;
      i_e1_taken[0]   = 1'b1;
      i_e1_target[0]  = other + 39'h40;
      i_e1_call_ret[0]= 2'b00;
      i_e1_rvc[0]     = 1'b0;
      i_e1_meta[0]    = '0;                // 本条样本不参与本项判定
      @(negedge clk);
      i_e1_br_valid = '0;
      #0.1;
      // T+2：F3 定案拍
      chk(o_f3_meta.valid === 1'b1, "P14a snapshot valid at F3");
      chk(o_f3_meta.fold === fold_f1, "P14a fold snapshot is the F1-cycle GHR fold");
      if (BPU_V2_GHR_SPEC) begin
        // PredGhrSpec：历史由 F3 预测侧插入；本条 E1 样本的 meta.valid=0
        // （本组没有预测快照）⇒ 走"无快照补插"路径，恰好插一位 taken。
        chk(dut.ghr_obs === {ghr_f1[BPU_GHR_BITS-2:0], 1'b1},
            "P14a PredGhrSpec: no-snapshot branch inserted at resolve");
      end else begin
        chk(dut.fold_tage != fold_f1 && dut.ghr_obs != ghr_f1,
            "P14a GHR moved between F1 and F3 (check is meaningful)");
      end
      chk(o_f3_meta.blk[0].t0_ctr === dut.tage_t0_ctr[0],
          "P14a block-A t0 counter matches F3 TAGE read");

      // 14b F1 无预测的组（valid=0）不得给快照盖 valid 章
      @(negedge clk);
      i_f1_valid = 1'b0; i_f2_valid = 1'b0;
      @(negedge clk);
      @(negedge clk);
      #0.1;
      chk(o_f3_meta.valid === 1'b0, "P14b snapshot invalid when F1 had no valid group");

      // 14c t0_ctr 走通到 T0 写口：meta.t0_ctr=2 + taken ⇒ 写 3（不是从 0 写 1）
      repeat (4) @(negedge clk);
      m = '0;
      m.valid    = 1'b1;
      m.t0_ctr   = 2'd2;
      m.provider = 3'd0;
      @(negedge clk);
      i_e1_br_valid   = 2'b01;
      i_e1_br_id[0]   = 2'd0;
      i_e1_seq[0]     = 4'd14;
      i_e1_btype[0]   = BPU_BTYPE_COND;
      i_e1_pc[0]      = pc_s;
      i_e1_taken[0]   = 1'b1;
      i_e1_target[0]  = pc_s + 39'h40;
      i_e1_meta[0]    = m;
      @(negedge clk);
      i_e1_br_valid = '0;
      begin
        int guard;
        guard = 0;
        while (!dut.train_vld[0] && (guard < 8)) begin
          @(negedge clk);
          guard = guard + 1;
        end
      end
      #0.1;
      chk(dut.train_vld[0] === 1'b1, "P14c training sample dequeued from SUQ");
      chk(dut.u_tage.s_t0_wr_en[0] === 1'b1 && dut.u_tage.s_t0_data[0] === 2'd3,
          "P14c T0 write uses meta.t0_ctr (2 -> 3)");
      chk(dut.u_tage.s_wr_en[0] == '0,
          "P14c provider=0 writes no tagged table");
      repeat (2) @(negedge clk);

      // 14d provider/prov_ctr 走通到 tagged 写口：provider=3 ⇒ 写 T3(idx 2)
      m = '0;
      m.valid    = 1'b1;
      m.provider = 3'd3;
      m.prov_ctr = 3'd4;
      m.alt_ctr  = 3'd0;
      m.t0_ctr   = 2'd1;
      m.fold     = fold_f1;
      @(negedge clk);
      i_e1_br_valid   = 2'b01;
      i_e1_br_id[0]   = 2'd0;
      i_e1_seq[0]     = 4'd15;
      i_e1_btype[0]   = BPU_BTYPE_COND;
      i_e1_pc[0]      = pc_s;
      i_e1_taken[0]   = 1'b1;
      i_e1_target[0]  = pc_s + 39'h40;
      i_e1_meta[0]    = m;
      @(negedge clk);
      i_e1_br_valid = '0;
      begin
        int guard;
        guard = 0;
        while (!dut.train_vld[0] && (guard < 8)) begin
          @(negedge clk);
          guard = guard + 1;
        end
      end
      #0.1;
      chk(dut.train_vld[0] === 1'b1, "P14d training sample dequeued from SUQ");
      chk(dut.u_tage.s_wr_en[0][2] === 1'b1,
          "P14d provider=3 selects tagged table T3 only");
      chk(dut.u_tage.s_wr_en[0][0] === 1'b0 && dut.u_tage.s_wr_en[0][1] === 1'b0 &&
          dut.u_tage.s_wr_en[0][3] === 1'b0,
          "P14d no other tagged table written");
      chk(dut.u_tage.s_wr_data[0][2][3:1] === 3'd5,
          "P14d tagged counter increments from meta.prov_ctr (4 -> 5)");
      chk(dut.u_tage.s_wr_data[0][2][3:1] !== 3'd4 &&
          dut.u_tage.s_wr_data[0][2][3:1] !== 3'd1,
          "P14d counter is not a blind 0/1 write");
      // PredT0Always：provider 命中时 T0 仍然训练（candidate B 默认）。
      chk(dut.u_tage.s_t0_wr_en[0] === 1'b1,
          "P14d PredT0Always trains T0 even when a tagged table provides");
      chk(dut.u_tage.s_t0_data[0] === 2'd2,
          "P14d T0 counter increments from meta.t0_ctr (1 -> 2)");
      repeat (2) @(negedge clk);

      // 14e 变异：同一样本把 meta 的内容清零（valid 仍为 1）⇒ 训练退化（写 T0=1），
      //     证明训练写的是**快照带来的**值，而不是模块内部重新推导的值。
      @(negedge clk);
      i_e1_br_valid   = 2'b01;
      i_e1_br_id[0]   = 2'd0;
      i_e1_seq[0]     = 4'd0;
      i_e1_btype[0]   = BPU_BTYPE_COND;
      i_e1_pc[0]      = pc_s;
      i_e1_taken[0]   = 1'b1;
      i_e1_target[0]  = pc_s + 39'h40;
      i_e1_meta[0]    = '0;                // 变异：内容全 0
      i_e1_meta[0].valid = 1'b1;
      @(negedge clk);
      i_e1_br_valid = '0;
      begin
        int guard;
        guard = 0;
        while (!dut.train_vld[0] && (guard < 8)) begin
          @(negedge clk);
          guard = guard + 1;
        end
      end
      #0.1;
      chk(dut.u_tage.s_t0_data[0] === 2'd1,
          "P14e mutation: zero meta content degrades training to T0 <- 1");
      repeat (3) @(negedge clk);

      // 14f 快照无效（valid=0）时整条样本不训练：TAGE 写口全静默，避免用 0
      //     元数据把正在学习中的计数器写坏。
      @(negedge clk);
      i_e1_br_valid   = 2'b01;
      i_e1_br_id[0]   = 2'd0;
      i_e1_seq[0]     = 4'd1;
      i_e1_btype[0]   = BPU_BTYPE_COND;
      i_e1_pc[0]      = pc_s;
      i_e1_taken[0]   = 1'b1;
      i_e1_target[0]  = pc_s + 39'h40;
      i_e1_meta[0]    = '0;                // valid = 0：无预测快照
      @(negedge clk);
      i_e1_br_valid = '0;
      begin
        int guard;
        guard = 0;
        while (!dut.train_vld[0] && (guard < 8)) begin
          @(negedge clk);
          guard = guard + 1;
        end
      end
      #0.1;
      chk(dut.u_tage.s_t0_wr_en[0] === 1'b0 && dut.u_tage.s_wr_en[0] == '0,
          "P14f invalid snapshot trains nothing (no T0/tagged write)");
      repeat (3) @(negedge clk);
    end

    // --- P15：override 观测口径反向自检（I-198）---------------------------
    // 方向一致、目标不同 ⇒ 旧谓词（方向∨39 位目标比较）=1、新谓词（仅方向）=0。
    // 场景：RET 块 F1 目标来自 uBTB 训练值 T1，F3 目标 = RAS 栈顶（另一地址）。
    begin
      logic [VA_W-1:0] pc_call, pc_ret, grp_c, grp_r;
      int              blk_r;
      logic            old_pred;
      pc_call = PC + 39'd1280;      // 全新区域，避开 P10 的 call/ret
      pc_ret  = PC + 39'd1408;
      grp_c   = pc_call & ~VA_W'(64 - 1);
      grp_r   = pc_ret  & ~VA_W'(64 - 1);
      blk_r   = int'(pc_ret[5:4]);
      // RET：uBTB/BTB 用目标 T1 训练（taken）
      train_one(4'd16, pc_ret, BPU_BTYPE_RET, 1'b1, TGT);
      // call：JAL taken；predict_seq(grp_c) 让 F3 预测侧 push 链接地址 pc_call+4
      e1_one(4'd17, pc_call, BPU_BTYPE_JAL, 1'b1, TGT + 39'h100, 2'b01, 1'b0, 1'b1);
      repeat (3) @(negedge clk);
      predict_seq(grp_c);
      repeat (2) @(negedge clk);
      chk((pc_call + 39'd4) != TGT, "P15 scenario sanity: F3 target != F1 target");
      // 手动 F1→F2→F3；F3 拍保持 F1 也在 grp_r（uBTB 命中 blk_r，方向一致）
      @(negedge clk);
      i_f1_pc = grp_r; i_f1_valid = 1'b1; i_f2_valid = 1'b0;
      @(negedge clk);
      i_f1_pc = grp_r; i_f1_valid = 1'b1; i_f2_pc = grp_r; i_f2_valid = 1'b1;
      @(negedge clk);               // F3 拍
      #0.1;
      chk(o_f1_taken[blk_r] == 1'b1,       "P15 F1 predicts taken (uBTB)");
      chk(o_f1_target[blk_r] == TGT,       "P15 F1 target = trained T1");
      chk(o_f3_dir[blk_r] == 1'b1,         "P15 F3 direction also taken");
      chk(o_f3_target[blk_r] == (pc_call + 39'd4),
          "P15 F3 target = RAS top (differs from T1)");
      // 旧谓词（I-198 前）：方向不同**或**目标不同；新谓词（I-198 后）：仅方向。
      old_pred = dut.f2_valid_q &&
                 (dut.btb_f3_valid || dut.tage_f3_valid || dut.it_f3_valid) &&
                 ((dut.f3_taken_v[blk_r] != o_f1_taken[blk_r]) ||
                  (o_f3_target[blk_r] != o_f1_target[blk_r]));
      chk(old_pred == 1'b1, "P15 old predicate (dir|target) would fire");
      chk(dut.f3_ovr_c[blk_r] == 1'b0, "P15 new predicate (dir only) silent");
      @(posedge clk); #0.1;         // o_f3_override 寄存一拍后仍静默
      chk(o_f3_override[blk_r] == 1'b0, "P15 registered override silent");
      @(negedge clk);
      i_f1_valid = 1'b0; i_f2_valid = 1'b0;
    end

    $display("TB bpu_top: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_bpu_top");
    else             $display("FAILED tb_openpif_bpu_top");
    $finish;
  end

endmodule
