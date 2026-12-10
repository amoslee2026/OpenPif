// tb_openpif_hist.sv — 历史单元 TB：GHR 移位、折叠、ih 间接历史、检查点恢复、清零
`timescale 1ns/1ps
module tb_openpif_hist;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [BPU_FETCH_BLOCKS-1:0] i_upd_valid, i_upd_cond, i_upd_taken, i_upd_indirect;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] i_upd_target;
  logic [BPU_FETCH_BLOCKS-1:0][3:0] i_upd_seq;
  logic [BPU_FETCH_BLOCKS-1:0][BPU_BR_ID_W-1:0] i_upd_br_id;
  logic [BPU_FETCH_BLOCKS-1:0] i_upd_fb;
  logic i_f3_vld;
  logic [BPU_FETCH_BLOCKS-1:0] i_f3_ins, i_f3_bit;
  logic [BPU_TAGE_TABLES-1:0][9:0] o_fold_tage;
  logic [BPU_ITTAGE_TABLES-1:0][7:0] o_fold_ittage;
  logic [BPU_GHR_BITS-1:0] o_ghr;
  logic [BPU_IH_BITS-1:0] o_ih;
  logic [1:0] i_chk_valid;
  logic [1:0][BPU_BR_ID_W-1:0] i_chk_br_id;
  logic i_restore_valid, i_clear;
  logic [BPU_BR_ID_W-1:0] i_restore_br_id;
  logic [3:0] i_restore_seq;

  openpif_hist dut (
      .clk_i (clk), .rst_n (rst_n),
      .i_upd_valid (i_upd_valid), .i_upd_cond (i_upd_cond), .i_upd_taken (i_upd_taken),
      .i_upd_indirect (i_upd_indirect), .i_upd_target (i_upd_target),
      .i_upd_seq (i_upd_seq), .i_upd_br_id (i_upd_br_id), .i_upd_fb (i_upd_fb),
      .i_f3_vld (i_f3_vld), .i_f3_ins (i_f3_ins), .i_f3_bit (i_f3_bit),
      .o_fold_tage (o_fold_tage), .o_fold_ittage (o_fold_ittage),
      .o_ghr (o_ghr), .o_ih (o_ih),
      .i_chk_valid (i_chk_valid), .i_chk_br_id (i_chk_br_id),
      .i_restore_valid (i_restore_valid), .i_restore_br_id (i_restore_br_id),
      .i_restore_seq (i_restore_seq),
      .i_clear (i_clear)
  );

  // ---- I-65：预测侧投机插入（GHR_SPEC=1）的专用实例 --------------------------
  // 本实例**显式**固定 GHR_SPEC/HIST_FIX = 1：H9/H10 覆盖的是"投机插入 + 恢复补插"
  // 这条通路本身。系统默认已改为 GHR_SPEC=0（解析历史，实测 CoreMark i10 −2.8%），
  // 若跟着默认走，H9/H10 就没有被测对象了；默认档的行为由 H9 末尾的配对断言
  // （`dut` 无投机插入）覆盖。
  logic [BPU_GHR_BITS-1:0] o_ghr_s;

  openpif_hist #(
      .HIST_FIX (1'b1),
      .GHR_SPEC (1'b1)
  ) u_spec (
      .clk_i (clk), .rst_n (rst_n),
      .i_upd_valid (i_upd_valid), .i_upd_cond (i_upd_cond), .i_upd_taken (i_upd_taken),
      .i_upd_indirect (i_upd_indirect), .i_upd_target (i_upd_target),
      .i_upd_seq (i_upd_seq), .i_upd_br_id (i_upd_br_id), .i_upd_fb (i_upd_fb),
      .i_f3_vld (i_f3_vld), .i_f3_ins (i_f3_ins), .i_f3_bit (i_f3_bit),
      .o_fold_tage (), .o_fold_ittage (), .o_ghr (o_ghr_s), .o_ih (),
      .i_chk_valid (i_chk_valid), .i_chk_br_id (i_chk_br_id),
      .i_restore_valid (i_restore_valid), .i_restore_br_id (i_restore_br_id),
      .i_restore_seq (i_restore_seq),
      .i_clear (i_clear)
  );

  logic [BPU_GHR_BITS-1:0] snap;

  task automatic cond_upd(input logic t0, input logic t1);
    @(negedge clk);
    i_upd_valid = 4'b0011;
    i_upd_cond  = 4'b0011;
    i_upd_taken = {2'b00, t1, t0};
    @(negedge clk);
    i_upd_valid = '0;
    i_upd_cond  = '0;
  endtask

  initial begin
    i_upd_valid = '0; i_upd_cond = '0; i_upd_taken = '0; i_upd_indirect = '0;
    i_upd_target = '0; i_chk_valid = '0; i_chk_br_id = '0;
    i_upd_seq = '0; i_upd_br_id = '0; i_upd_fb = '0; i_f3_vld = 1'b0; i_f3_ins = '0; i_f3_bit = '0;
    i_restore_valid = 1'b0; i_restore_br_id = '0; i_restore_seq = '0; i_clear = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // --- H1：复位后 GHR/ih 全 0 -------------------------------------------
    chk(o_ghr == '0, "H1 ghr reset 0");
    chk(o_ih == '0, "H1 ih reset 0");

    // --- H2：两条 cond taken ⇒ GHR 低两位 11 ------------------------------
    cond_upd(1'b1, 1'b1);
    chk(o_ghr[1:0] == 2'b11, "H2 ghr low bits = 11");

    // --- H3：再来一条 not-taken ⇒ 左移，低 3 位 110 -----------------------
    cond_upd(1'b0, 1'b0);          // 两条 not-taken 再左移两位
    chk(o_ghr[3:0] == 4'b1100, "H3 ghr = 1100");

    // --- H4：折叠与函数一致（四条历史长度）--------------------------------
    // 历史长度不在 TB 里写死：引用 openpif_bpu_pkg::BPU_TAGE_HIST（唯一来源），
    // 这样调参（例如 T1 置 0 = 带标签双模）时本用例仍然校验"折叠==函数(该长度)"。
    for (int t = 0; t < BPU_TAGE_TABLES; t++) begin
      chk(o_fold_tage[t] == bpu_fold10(o_ghr, BPU_TAGE_HIST[t]), "H4 tage fold matches");
    end

    // --- H5：检查点快照后继续更新，恢复回快照 ------------------------------
    @(negedge clk);
    i_chk_valid = 2'b01;
    i_chk_br_id[0] = 2'd1;
    @(negedge clk);
    i_chk_valid = '0;
    snap = o_ghr;
    cond_upd(1'b1, 1'b1);
    cond_upd(1'b1, 1'b0);
    chk(o_ghr != snap, "H5 ghr advanced");
    @(negedge clk);
    i_restore_valid = 1'b1;
    i_restore_br_id = 2'd1;
    @(negedge clk);
    i_restore_valid = 1'b0;
    chk(o_ghr == snap, "H5 ghr restored from checkpoint");

    // --- H6：间接历史 ih 按目标 hash 移位 ---------------------------------
    @(negedge clk);
    i_upd_valid[0] = 1'b1;
    i_upd_indirect[0] = 1'b1;
    i_upd_target[0] = 39'h0000_0000_1240;
    @(negedge clk);
    i_upd_valid = '0;
    i_upd_indirect = '0;
    chk(o_ih != '0, "H6 ih updated by indirect target");
    for (int t = 0; t < BPU_ITTAGE_TABLES; t++) begin
      int len;
      case (t)
        0: len = 4; 1: len = 10; 2: len = 24; default: len = 56;
      endcase
      chk(o_fold_ittage[t] == bpu_fold8_ih(o_ih, len), "H6 ittage fold matches");
    end

    // --- H7：i_clear（satp 写）清 GHR 与 ih -------------------------------
    @(negedge clk);
    i_clear = 1'b1;
    @(negedge clk);
    i_clear = 1'b0;
    chk(o_ghr == '0, "H7 ghr cleared");
    chk(o_ih == '0, "H7 ih cleared");

    // --- H8：恢复时检查点无效 ⇒ 历史保持不变 ------------------------------
    cond_upd(1'b1, 1'b0);
    snap = o_ghr;
    @(negedge clk);
    i_restore_valid = 1'b1;
    i_restore_br_id = 2'd3;      // 从未分配
    @(negedge clk);
    i_restore_valid = 1'b0;
    chk(o_ghr == snap, "H8 invalid checkpoint keeps history");

    // =====================================================================
    // I-65：GHR 投机插入 / 恢复补插的定向用例（作用于 u_spec = 顶层实际开关）
    // =====================================================================
    // 先清一次（H7 之后 ih/GHR 都是 0，但 u_spec 与 dut 共用激励，行为一致）
    @(negedge clk);
    i_clear = 1'b1;
    @(negedge clk);
    i_clear = 1'b0;
    @(negedge clk);
    chk(o_ghr_s == '0, "H9 spec ghr cleared");

    // --- H9：GHR_SPEC=1 时，预测侧插入必须逐位进 GHR（每组一拍、每拍最多 1 位）----
    // 20 轮"只有 F3 定案插入、没有 E1 解析"（模拟 F3 已定案而 E1 还没到）：
    // 期望 GHR 低 20 位全 1、第 20 位为 0。
    // 变异守卫：把 `BPU_V2_GHR_SPEC` 改回 0 ⇒ 预测侧不再插入 ⇒ o_ghr 恒 0 ⇒ 本用例红。
    for (int r = 0; r < 20; r++) begin
      @(negedge clk);
      i_f3_vld  = 1'b1;
      i_f3_ins  = 4'b0010;         // 块 1 上有一条预测路径内的条件分支
      i_f3_bit  = 4'b0010;         // 预测 taken
    end
    @(negedge clk);
    i_f3_vld = 1'b0; i_f3_ins = '0; i_f3_bit = '0;
    @(negedge clk);
    chk(o_ghr_s[19:0] == 20'hF_FFFF, "H9 20 spec inserts -> 20 ones");
    chk(o_ghr_s[20]   == 1'b0,       "H9 no extra bit beyond 20 inserts");
    // 配对断言（系统默认档 GHR_SPEC=0）：同样的 20 拍预测侧插入**不得**改动历史。
    // 这一条与上面的 o_ghr_s 一起把两个模式都钉住：投机插入只在 GHR_SPEC=1 生效。
    chk(o_ghr == '0, "H9 default (GHR_SPEC=0): F3 insert must not touch GHR");

    // --- H10：恢复拍（无检查点）不得丢历史、也不得重复插入同一分支 -------------
    // 驱动：本拍既有 E1 解析（br_id 与恢复 br_id 相同 ⇒ HIST_FIX 会补插一位），
    // 又有 restore。允许的结果只有两种：保持不变，或只多 1 位；
    // 丢位（历史被清/回滚）或重复插 2 位都算错。
    snap = o_ghr_s;
    @(negedge clk);
    i_upd_valid = 4'b0010;
    i_upd_cond  = 4'b0010;
    i_upd_taken = 4'b0010;
    i_upd_br_id = 4'b0001;
    i_upd_seq   = 4'd0;
    i_upd_fb    = '0;              // 有预测快照 ⇒ 不做"无快照补插"
    i_restore_valid = 1'b1;
    i_restore_br_id = 2'd1;        // 与解析分支的 br_id 相同 ⇒ keep_lane 成立
    i_restore_seq   = 4'd0;
    @(negedge clk);
    i_upd_valid = '0; i_upd_cond = '0; i_upd_taken = '0; i_upd_br_id = '0;
    i_restore_valid = 1'b0;
    @(negedge clk);
    chk((o_ghr_s == snap) || (o_ghr_s == ((snap << 1) | 40'd1)),
        "H10 restore cycle adds at most one bit and never loses history");

    $display("TB hist: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_hist");
    else             $display("FAILED tb_openpif_hist");
    $finish;
  end

endmodule
