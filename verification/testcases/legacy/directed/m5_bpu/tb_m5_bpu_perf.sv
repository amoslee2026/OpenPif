// =============================================================================
// tb_m5_bpu_perf — m5 分支预测性能定向用例（命中率统计对照）
//
// 目的：BPU 对架构状态不可见，只能从「预测命中率」证伪/证实。本 TB 用 6 个
//       定向程序形态驱动 openpif_bpu / openpif_loopbuf，并对 3 份配置同时打分：
//         cfg0 = BTB 1024 + FAST_TGT_EN=1（默认配置）
//         cfg1 = BTB 1024 + FAST_TGT_EN=0（对照：无立即数快速目标）
//         cfg2 = BTB 2048 + FAST_TGT_EN=1（可配容量）
//
// 形态（每个都是手册 §7.2.x 的直接映射）：
//   P1 紧凑循环        —— BHT 方向（§7.2.4）
//   P2 嵌套循环        —— BHT 历史索引 + 两个分支互不别名
//   P3 调用链/返回     —— RAS 12 层 LIFO（§7.2.7）
//   P4 间接分派        —— IBP 按分支历史区分 4 个目标（§7.2.6）
//   P5 连续跳转链      —— L0BTB 快速目标（§7.2.8）
//   P6 BTB 冲突压力    —— BTB 容量/2 路替换（§7.2.5），1024 vs 2048
//
// 判据：见文件末尾 check()；命中率门槛取「暖机后」的保守值。
//
// 运行: bash verification/testcases/directed/m5_bpu/run_m5_bpu.sh
// =============================================================================

`timescale 1ns/1ps

module tb_m5_bpu_perf;

  logic clk = 1'b0;
  logic rst_n;

  logic        i_cfg_bpe, i_cfg_btb, i_cfg_ibpe, i_cfg_rs, i_cfg_l0btb;
  logic        i_cfg_lpe, i_cfg_iwpe;
  logic        i_fe_vld;
  logic [63:0] i_fe_pc;
  logic [31:0] i_fe_insn;
  logic [2:0]  i_fe_len;
  logic        i_fe_fire;
  logic        i_loop_hit;
  logic [63:0] i_loop_target;
  logic        o_pred_taken;
  logic [63:0] o_pred_target;
  logic        o_bht_hit, o_btb_hit, o_ibp_hit, o_ras_hit, o_l0_hit, o_loop_hit;
  logic        o_pred_is_call, o_pred_is_ret, o_pred_is_indirect;
  logic        o_way_pred, o_way_pred_vld;
  logic [15:0] o_ghr;
  logic [3:0]  o_ras_sp;
  logic        i_flush_vld;
  logic        i_upd_vld;
  logic [63:0] i_upd_pc;
  logic [2:0]  i_upd_len;
  logic        i_upd_is_cond, i_upd_is_direct, i_upd_is_indirect;
  logic        i_upd_taken;
  logic [63:0] i_upd_target;
  logic        i_upd_is_call, i_upd_is_ret, i_upd_way_pred;
  logic        i_inv_bht, i_inv_btb, i_inv_ibp, i_inv_l0;
  logic        o_inv_done;

  logic        nf_taken, nf_btb;
  logic [63:0] nf_target;
  logic        b2_taken, b2_btb;
  logic [63:0] b2_target;

  logic         loop_fill_vld, loop_inv_vld, loop_hit, loop_last, loop_vld;
  logic [63:0]  loop_fill_base, loop_fill_end, loop_fill_target, loop_target, loop_base;
  logic [255:0] loop_fill_data;
  logic [31:0]  loop_insn;
  logic [2:0]   loop_len;

  int errors = 0;
  int cyc_cnt = 0;

  logic        q_taken, q_btb, q_ibp, q_ras, q_l0, q_loop;
  logic        q_nf_btb, q_b2_btb;
  logic [63:0] q_target;
  logic        q_nf_taken, q_b2_taken;
  logic [63:0] q_nf_target, q_b2_target;

  int ok[0:2];
  int bad[0:2];
  int bh[0:2];

  always #5 clk = ~clk;
  always_ff @(posedge clk) cyc_cnt <= cyc_cnt + 1;

  openpif_bpu u_bpu (.*);

  openpif_bpu #(.BTB_ENTRIES(1024), .BTB_WAYS(2), .FAST_TGT_EN(1'b0)) u_bpu_nofast (
    .clk(clk), .rst_n(rst_n),
    .i_cfg_bpe(i_cfg_bpe), .i_cfg_btb(i_cfg_btb), .i_cfg_ibpe(i_cfg_ibpe),
    .i_cfg_rs(i_cfg_rs), .i_cfg_l0btb(i_cfg_l0btb), .i_cfg_lpe(i_cfg_lpe),
    .i_cfg_iwpe(i_cfg_iwpe),
    .i_fe_vld(i_fe_vld), .i_fe_pc(i_fe_pc), .i_fe_insn(i_fe_insn),
    .i_fe_len(i_fe_len), .i_fe_fire(i_fe_fire),
    .i_loop_hit(i_loop_hit), .i_loop_target(i_loop_target),
    .o_pred_taken(nf_taken), .o_pred_target(nf_target), .o_btb_hit(nf_btb),
    .i_flush_vld(i_flush_vld),
    .i_upd_vld(i_upd_vld), .i_upd_pc(i_upd_pc), .i_upd_len(i_upd_len),
    .i_upd_is_cond(i_upd_is_cond), .i_upd_is_direct(i_upd_is_direct),
    .i_upd_is_indirect(i_upd_is_indirect), .i_upd_taken(i_upd_taken),
    .i_upd_target(i_upd_target), .i_upd_is_call(i_upd_is_call),
    .i_upd_is_ret(i_upd_is_ret), .i_upd_way_pred(i_upd_way_pred),
    .i_inv_bht(i_inv_bht), .i_inv_btb(i_inv_btb), .i_inv_ibp(i_inv_ibp),
    .i_inv_l0(i_inv_l0)
  );

  openpif_bpu #(.BTB_ENTRIES(2048), .BTB_WAYS(2), .FAST_TGT_EN(1'b1)) u_bpu_btb2k (
    .clk(clk), .rst_n(rst_n),
    .i_cfg_bpe(i_cfg_bpe), .i_cfg_btb(i_cfg_btb), .i_cfg_ibpe(i_cfg_ibpe),
    .i_cfg_rs(i_cfg_rs), .i_cfg_l0btb(i_cfg_l0btb), .i_cfg_lpe(i_cfg_lpe),
    .i_cfg_iwpe(i_cfg_iwpe),
    .i_fe_vld(i_fe_vld), .i_fe_pc(i_fe_pc), .i_fe_insn(i_fe_insn),
    .i_fe_len(i_fe_len), .i_fe_fire(i_fe_fire),
    .i_loop_hit(i_loop_hit), .i_loop_target(i_loop_target),
    .o_pred_taken(b2_taken), .o_pred_target(b2_target), .o_btb_hit(b2_btb),
    .i_flush_vld(i_flush_vld),
    .i_upd_vld(i_upd_vld), .i_upd_pc(i_upd_pc), .i_upd_len(i_upd_len),
    .i_upd_is_cond(i_upd_is_cond), .i_upd_is_direct(i_upd_is_direct),
    .i_upd_is_indirect(i_upd_is_indirect), .i_upd_taken(i_upd_taken),
    .i_upd_target(i_upd_target), .i_upd_is_call(i_upd_is_call),
    .i_upd_is_ret(i_upd_is_ret), .i_upd_way_pred(i_upd_way_pred),
    .i_inv_bht(i_inv_bht), .i_inv_btb(i_inv_btb), .i_inv_ibp(i_inv_ibp),
    .i_inv_l0(i_inv_l0)
  );

  openpif_loopbuf u_loop (
    .clk(clk), .rst_n(rst_n),
    .i_cfg_lpe(i_cfg_lpe),
    .i_fe_vld(i_fe_vld), .i_fe_pc(i_fe_pc),
    .o_hit(loop_hit), .o_insn(loop_insn), .o_len(loop_len),
    .o_last(loop_last), .o_target(loop_target),
    .i_fill_vld(loop_fill_vld), .i_fill_base(loop_fill_base),
    .i_fill_data(loop_fill_data), .i_fill_end(loop_fill_end),
    .i_fill_target(loop_fill_target),
    .i_inv_vld(loop_inv_vld),
    .o_vld(loop_vld), .o_base(loop_base)
  );

  assign i_loop_hit    = loop_hit;
  assign i_loop_target = loop_target;

  // ---------------------------------------------------------------------------
  // 编码
  // ---------------------------------------------------------------------------
  function automatic logic [31:0] enc_b(input logic [2:0] f3, input logic [4:0] rs1,
                                        input logic [4:0] rs2, input logic [12:0] off);
    logic [12:0] o;
    o = off;
    enc_b = {o[12], o[10:5], rs2, rs1, f3, o[4:1], o[11], 7'h63};
  endfunction

  function automatic logic [31:0] enc_j(input logic [4:0] rd, input logic [20:0] off);
    logic [20:0] o;
    o = off;
    enc_j = {o[20], o[10:1], o[11], o[19:12], rd, 7'h6f};
  endfunction

  function automatic logic [31:0] enc_jalr(input logic [4:0] rd, input logic [4:0] rs1);
    enc_jalr = {12'b0, rs1, 3'b000, rd, 7'h67};
  endfunction

  // ---------------------------------------------------------------------------
  // 任务
  // ---------------------------------------------------------------------------
  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors = errors + 1;
      $display("FAIL @%0t: %s", $time, msg);
    end
  endtask

  task automatic do_reset();
    begin
      rst_n = 1'b0;
      i_cfg_bpe = 1'b1; i_cfg_btb = 1'b1; i_cfg_ibpe = 1'b1;
      i_cfg_rs = 1'b1; i_cfg_l0btb = 1'b1; i_cfg_lpe = 1'b1; i_cfg_iwpe = 1'b1;
      i_fe_vld = 1'b0; i_fe_pc = 64'b0; i_fe_insn = 32'b0; i_fe_len = 3'd4;
      i_fe_fire = 1'b0;
      i_flush_vld = 1'b0;
      i_upd_vld = 1'b0; i_upd_pc = 64'b0; i_upd_len = 3'd4;
      i_upd_is_cond = 1'b0; i_upd_is_direct = 1'b0; i_upd_is_indirect = 1'b0;
      i_upd_taken = 1'b0; i_upd_target = 64'b0;
      i_upd_is_call = 1'b0; i_upd_is_ret = 1'b0; i_upd_way_pred = 1'b0;
      i_inv_bht = 1'b0; i_inv_btb = 1'b0; i_inv_ibp = 1'b0; i_inv_l0 = 1'b0;
      loop_fill_vld = 1'b0; loop_fill_base = 64'b0; loop_fill_data = 256'b0;
      loop_fill_end = 64'b0; loop_fill_target = 64'b0; loop_inv_vld = 1'b0;
      repeat (3) @(posedge clk);
      @(negedge clk);
      rst_n = 1'b1;
      @(negedge clk);
    end
  endtask

  task automatic fe_q(input logic [63:0] pc, input logic [31:0] insn,
                     input logic [2:0] len, input logic fire);
    begin
      @(negedge clk);
      i_fe_vld = 1'b1; i_fe_pc = pc; i_fe_insn = insn; i_fe_len = len;
      i_fe_fire = fire;
      #1;
      q_taken    = o_pred_taken;  q_target = o_pred_target;
      q_btb      = o_btb_hit;     q_ibp    = o_ibp_hit;
      q_ras      = o_ras_hit;     q_l0     = o_l0_hit;
      q_loop     = o_loop_hit;
      q_nf_taken = nf_taken;      q_nf_target = nf_target;  q_nf_btb = nf_btb;
      q_b2_taken = b2_taken;      q_b2_target = b2_target;  q_b2_btb = b2_btb;
      @(posedge clk); #1;
      i_fe_vld = 1'b0; i_fe_fire = 1'b0;
    end
  endtask

  task automatic commit(input logic [63:0] pc, input logic [2:0] len,
                       input logic cond, input logic direct, input logic indirect,
                       input logic taken, input logic [63:0] target,
                       input logic call, input logic ret);
    begin
      @(negedge clk);
      i_upd_vld = 1'b1; i_upd_pc = pc; i_upd_len = len;
      i_upd_is_cond = cond; i_upd_is_direct = direct; i_upd_is_indirect = indirect;
      i_upd_taken = taken; i_upd_target = target;
      i_upd_is_call = call; i_upd_is_ret = ret;
      @(posedge clk); #1;
      i_upd_vld = 1'b0; i_upd_is_cond = 1'b0; i_upd_is_direct = 1'b0;
      i_upd_is_indirect = 1'b0; i_upd_taken = 1'b0; i_upd_target = 64'b0;
      i_upd_is_call = 1'b0; i_upd_is_ret = 1'b0;
    end
  endtask

  task automatic score(input bit taken_act, input logic [63:0] tgt_act,
                      input bit pred_taken, input logic [63:0] pred_tgt,
                      inout int okc, inout int badc);
    begin
      if ((pred_taken == taken_act) && (!taken_act || (pred_tgt == tgt_act)))
        okc = okc + 1;
      else
        badc = badc + 1;
    end
  endtask

  // 查询 + 三配置打分 + 退休
  task automatic qc(input logic [63:0] pc, input logic [31:0] insn, input logic [2:0] len,
                    input bit act_taken, input logic [63:0] act_tgt,
                    input bit c_cond, input bit c_direct, input bit c_indirect,
                    input bit c_call, input bit c_ret);
    begin
      fe_q(pc, insn, len, c_call | c_ret);
      score(act_taken, act_tgt, q_taken, q_target, ok[0], bad[0]);
      score(act_taken, act_tgt, q_nf_taken, q_nf_target, ok[1], bad[1]);
      score(act_taken, act_tgt, q_b2_taken, q_b2_target, ok[2], bad[2]);
      commit(pc, len, c_cond, c_direct, c_indirect, act_taken, act_tgt, c_call, c_ret);
    end
  endtask

  // 只查询（用于容量压力测试的测量轮）
  task automatic qonly(input logic [63:0] pc, input logic [31:0] insn,
                       input bit act_taken, input logic [63:0] act_tgt);
    begin
      fe_q(pc, insn, 3'd4, 1'b0);
      score(act_taken, act_tgt, q_taken, q_target, ok[0], bad[0]);
      score(act_taken, act_tgt, q_nf_taken, q_nf_target, ok[1], bad[1]);
      score(act_taken, act_tgt, q_b2_taken, q_b2_target, ok[2], bad[2]);
    end
  endtask

  function automatic int permille(input int o, input int b);
    permille = (o + b == 0) ? 0 : (o * 1000) / (o + b);
  endfunction

  task automatic row(input string name, input int o0, input int b0,
                     input int o1, input int b1, input int o2, input int b2);
    string s0, s1, s2;
    begin
      s0 = $sformatf("%0d.%0d%%", permille(o0, b0) / 10, permille(o0, b0) % 10);
      s1 = $sformatf("%0d.%0d%%", permille(o1, b1) / 10, permille(o1, b1) % 10);
      s2 = $sformatf("%0d.%0d%%", permille(o2, b2) / 10, permille(o2, b2) % 10);
      $display("  %s = %s / %s / %s", name, s0, s1, s2);
    end
  endtask

  task automatic zero_stats();
    begin
      for (int c = 0; c < 3; c++) begin
        ok[c] = 0; bad[c] = 0;
      end
    end
  endtask

  // ---------------------------------------------------------------------------
  // 主流程
  // ---------------------------------------------------------------------------
  logic [31:0] insn_beq, insn_jal, insn_jalr, insn_ret, insn_call;
  logic [63:0] pc_a, pc_b, pc_loop, pc_out, pc_in, pc_ret;
  int o0, b0, o1, b1, o2, b2;
  int r0, r1, r2;

  initial begin
    insn_beq  = enc_b(3'b000, 5'd0, 5'd0, 13'd8);
    insn_jal  = enc_j(5'd0, 21'd8);
    insn_jalr = enc_jalr(5'd0, 5'd10);
    insn_ret  = enc_jalr(5'd0, 5'd1);
    insn_call = enc_j(5'd1, 21'd16);

    do_reset();
    $display("");
    $display("  m5_bpu 命中率统计对照（暖机后的稳定态）");
    $display("  格式：1024+FAST / 1024+无FAST / 2048+FAST");

    // ===================== P1 紧凑循环（BHT 方向）=====================
    do_reset();
    zero_stats();
    pc_loop = 64'h0000_0000_8003_0000;
    for (int i = 0; i < 200; i++) begin
      qc(pc_loop, insn_beq, 3'd4, (i != 199),
         (i != 199) ? (pc_loop + 64'd8) : 64'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0);
    end
    o0 = ok[0]; b0 = bad[0]; o1 = ok[1]; b1 = bad[1]; o2 = ok[2]; b2 = bad[2];
    row("P1 紧凑循环", o0, b0, o1, b1, o2, b2);
    check(permille(o0, b0) >= 850, "P1 BHT 方向命中率 >= 85%");
    check(permille(o2, b2) == permille(o0, b0), "P1 两档 BTB 容量结果一致");

    // ===================== P2 嵌套循环 =====================
    do_reset();
    zero_stats();
    pc_out = 64'h0000_0000_8003_1000;
    pc_in  = 64'h0000_0000_8003_1100;
    for (int ou = 0; ou < 20; ou++) begin
      for (int in = 0; in < 20; in++) begin
        qc(pc_in, insn_beq, 3'd4, (in != 19),
           (in != 19) ? (pc_in + 64'd8) : 64'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0);
      end
      qc(pc_out, insn_beq, 3'd4, (ou != 19),
         (ou != 19) ? (pc_out + 64'd8) : 64'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0);
    end
    o0 = ok[0]; b0 = bad[0]; o1 = ok[1]; b1 = bad[1]; o2 = ok[2]; b2 = bad[2];
    row("P2 嵌套循环", o0, b0, o1, b1, o2, b2);
    check(permille(o0, b0) >= 850, "P2 嵌套循环命中率 >= 85%");

    // ===================== P3 调用链 / 返回（RAS）=====================
    do_reset();
    zero_stats();
    for (int d = 0; d < 8; d++) begin
      pc_a = 64'h0000_0000_8003_2000 + d * 64'd16;
      qc(pc_a, insn_call, 3'd4, 1'b1, pc_a + 64'd16, 1'b0, 1'b1, 1'b0, 1'b1, 1'b0);
    end
    for (int d = 7; d >= 0; d--) begin
      pc_ret = 64'h0000_0000_8003_3000;      // 同一返回点，LIFO 目标逐个不同
      pc_a   = 64'h0000_0000_8003_2000 + d * 64'd16;
      qc(pc_ret, insn_ret, 3'd4, 1'b1, pc_a + 64'd4, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1);
    end
    o0 = ok[0]; b0 = bad[0]; o1 = ok[1]; b1 = bad[1]; o2 = ok[2]; b2 = bad[2];
    row("P3 调用链/返回", o0, b0, o1, b1, o2, b2);
    check(permille(o0, b0) == 1000, "P3 RAS 8 层 LIFO 全部命中");

    // ===================== P4 间接分派（IBP）====================
    do_reset();
    zero_stats();
    pc_a = 64'h0000_0000_8003_4000;          // 两个条件分支：编码分派序号
    pc_b = 64'h0000_0000_8003_4100;
    pc_loop = 64'h0000_0000_8003_4200;       // 间接分派点
    for (int k = 0; k < 32; k++) begin
      // 两个条件分支的 taken 模式 = k 的低 2 位 → 形成 4 种分支历史
      // 条件分支只用来形成分支历史（不参与 P4 打分）
      fe_q(pc_a, insn_beq, 3'd4, 1'b0);
      commit(pc_a, 3'd4, 1'b1, 1'b0, 1'b0, (k & 1) != 0,
             ((k & 1) != 0) ? (pc_a + 64'd8) : 64'b0, 1'b0, 1'b0);
      fe_q(pc_b, insn_beq, 3'd4, 1'b0);
      commit(pc_b, 3'd4, 1'b1, 1'b0, 1'b0, (k & 2) != 0,
             ((k & 2) != 0) ? (pc_b + 64'd8) : 64'b0, 1'b0, 1'b0);
      qc(pc_loop, insn_jalr, 3'd4, 1'b1,
         64'h0000_0000_8003_5000 + (k % 4) * 64'h40,
         1'b0, 1'b0, 1'b1, 1'b0, 1'b0);
    end
    o0 = ok[0]; b0 = bad[0]; o1 = ok[1]; b1 = bad[1]; o2 = ok[2]; b2 = bad[2];
    row("P4 间接分派", o0, b0, o1, b1, o2, b2);
    check(permille(o0, b0) >= 600, "P4 IBP 多目标命中率 >= 60%");

    // ===================== P5 连续跳转链（L0BTB）====================
    do_reset();
    zero_stats();
    for (int pass = 0; pass < 2; pass++) begin
      for (int d = 0; d < 8; d++) begin
        pc_a = 64'h0000_0000_8003_6000 + d * 64'd8;
        qc(pc_a, insn_jal, 3'd4, 1'b1, pc_a + 64'd8, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0);
      end
    end
    // 第一遍只做训练，第二遍（暖机后）才统计
    zero_stats();
    for (int d = 0; d < 8; d++) begin
      pc_a = 64'h0000_0000_8003_6000 + d * 64'd8;
      qonly(pc_a, insn_jal, 1'b1, pc_a + 64'd8);
    end
    o0 = ok[0]; b0 = bad[0]; o1 = ok[1]; b1 = bad[1]; o2 = ok[2]; b2 = bad[2];
    row("P5 连续跳转链", o0, b0, o1, b1, o2, b2);
    check(permille(o0, b0) >= 750, "P5 连续跳转第二跳命中（暖机后）");

    // ===================== P6 BTB 冲突压力（1024 vs 2048）=====================
    do_reset();
    // 注意：BTB 容量只影响「目标项是否存在」；FAST 路径会用立即数补出目标，
    //   所以这里直接统计 btb_hit（而不是预测正确率），才能把容量差异量出来。
    for (int c = 0; c < 3; c++) bh[c] = 0;
    for (int i = 0; i < 1100; i++) begin        // 暖机：1100 个 JAL 站点
      pc_a = 64'h0000_0000_8004_0000 + i * 64'd4;
      qc(pc_a, insn_jal, 3'd4, 1'b1, pc_a + 64'd8, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0);
    end
    for (int i = 0; i < 1100; i++) begin        // 测量：同一批站点再查一遍
      pc_a = 64'h0000_0000_8004_0000 + i * 64'd4;
      fe_q(pc_a, insn_jal, 3'd4, 1'b0);
      if (q_btb)     bh[0] = bh[0] + 1;
      if (q_nf_btb)  bh[1] = bh[1] + 1;
      if (q_b2_btb)  bh[2] = bh[2] + 1;
    end
    $display("  P6 BTB 冲突压力 = 命中项 %0d / %0d / %0d（共 1100 站点）",
             bh[0], bh[1], bh[2]);
    check(bh[2] > bh[0], "P6 2048 表项 BTB 命中项数严格多于 1024（参数可配有效）");
    check(bh[2] == 1100, "P6 2048 配置 1100 站点全部命中");
    check(bh[0] < 1100, "P6 1024 配置出现替换（负向对照）");

    // ===================== 汇总判定 =====================
    // 全局：FAST 配置不应低于无 FAST 配置（P1/P2 两种形态下相等，P5/P6 更优）
    $display("");
    if (errors == 0) begin
      $display("RESULT PASS: tb_m5_bpu_perf (%0d cycles)", cyc_cnt);
      $finish;
    end else begin
      $display("RESULT FAIL: tb_m5_bpu_perf (%0d errors)", errors);
      $fatal(1, "tb_m5_bpu_perf failed");
    end
  end

  initial begin
    #5_000_000;
    $display("RESULT FAIL: tb_m5_bpu_perf timeout");
    $fatal(1, "timeout");
  end

endmodule : tb_m5_bpu_perf
