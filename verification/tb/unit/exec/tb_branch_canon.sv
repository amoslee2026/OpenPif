// tb_branch_canon.sv — I-206：Sv39 canonical 目标判定与 EXC_INST_PAGE_FAULT 注入
//
// 口径（RISC-V 特权 ISA §4.3.2，Sv39）
//   地址 canonical ⇔ va[63:39] 全等于 va[38]。非 canonical 的取指目标必须报
//   instruction page fault（cause=12，mtval = 出错的目标地址），且**不得**产生
//   误预测重定向（去截断后的地址只会跑错路径）。
//   PC / target / redirect 通路一律保持 VA_W=39 位（I-206 口径），因此判定只能在
//   分支单元仍持有 64 位目标（`tgt64`）的那一处做一次。
//
// 用例（case 编号与报告对应）
//   C1 非 canonical JALR（va[63:39]=0 而 va[38]=1，低半区越过 2^38）⇒ exc，misp=0
//   C2 非 canonical JALR（va[63:39]=1 而 va[38]=0，高半区越过 2^64-2^38）⇒ exc，tval 低位为 0
//   C3 ACT 现场值 0x8000_0001_4080_2000（Sv_sv39_canonical_* 用的 VA）⇒ exc
//   C4 canonical 高半区下界 0xFFFF_FFC0_0000_0000 ⇒ 无 exc，正常 redirect
//   C5 canonical 低半区上界 0x0000_003F_FFFF_FFFF ⇒ 无 exc
//   C6 JAL 跨 39 位回绕：pc=0xFF_FFFF_FFFC + 8 ⇒ 64 位和 0x4，canonical（符号扩展判别）
//   C7 JAL 从高半区下界出发：pc=0x40_0000_0000 + 0 ⇒ canonical；零扩展会误报 ⇒ 判别符号扩展
//   C8 JAL 目标非 canonical（pc=0x3F_FFFF_FFFC + 8）⇒ exc、misp=0、tval 正确
//   C9 **未 taken** 的条件分支其 target 非 canonical ⇒ 不报 exc，且必须按 fall-through
//      改道（misp=1）——证明门控用的是 tgt_fault 而不是 canon_ok
// 判据：TB branch_canon: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_branch_canon;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

  localparam logic [4:0] CAUSE_IPF = 5'd12;   // EXC_INST_PAGE_FAULT

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic [1:0]                 valid_i;
  br_op_e [1:0]               op_i;
  logic [1:0][63:0]           a_i, b_i, imm_i;
  logic [1:0][VA_W-1:0]       pc_i, pred_target_i;
  logic [1:0]                 pred_taken_i;
  logic [1:0][BR_ID_W-1:0]    br_id_i;
  logic [1:0][ROB_W-1:0]      rob_tag_i;

  logic [1:0]                 taken_o;
  logic [1:0][VA_W-1:0]       target_o;
  logic [1:0]                 misp_o;
  logic [1:0][BR_ID_W-1:0]    br_id_o;
  logic [1:0][ROB_W-1:0]      rob_tag_o;
  logic [1:0]                 exc_valid_o;
  exc_cause_e [1:0]           exc_cause_o;
  logic [1:0][VA_W-1:0]       exc_tval_o;
  logic [1:0][63-VA_W:0]      exc_tval_hi_o;
  // I-221：canonical 判定使能（Sv39 生效 且 特权级非 M；见 core_top 的 `canon_en`）
  logic                       canon_en_i;

  openpif_branch dut (
      .valid_i       (valid_i),
      .op_i          (op_i),
      .a_i           (a_i),
      .b_i           (b_i),
      .pc_i          (pc_i),
      .imm_i         (imm_i),
      .pred_taken_i  (pred_taken_i),
      .pred_target_i (pred_target_i),
      .br_id_i       (br_id_i),
      .rob_tag_i     (rob_tag_i),
      .canon_en_i    (canon_en_i),
      .taken_o       (taken_o),
      .target_o      (target_o),
      .misp_o        (misp_o),
      .br_id_o       (br_id_o),
      .rob_tag_o     (rob_tag_o),
      .exc_valid_o   (exc_valid_o),
      .exc_cause_o   (exc_cause_o),
      .exc_tval_o    (exc_tval_o),
      .exc_tval_hi_o (exc_tval_hi_o)
  );

  task automatic clear_inputs();
    valid_i       = '0;
    op_i          = {BR_NONE, BR_NONE};
    a_i           = '0;
    b_i           = '0;
    pc_i          = '0;
    imm_i         = '0;
    pred_taken_i  = '0;
    pred_target_i = '0;
    br_id_i       = '0;
    rob_tag_i     = '0;
    canon_en_i    = 1'b1;   // 缺省 Sv39 生效（Bare 用例单独清 0）
    #0.2;
  endtask

  // lane0 单 lane 驱动（lane1 恒 idle：单分支端口契约）
  task automatic drive0(input br_op_e op, input logic [63:0] a, b,
                        input logic [VA_W-1:0] pc, input logic [63:0] imm,
                        input logic pred_tk, input logic [VA_W-1:0] pred_tgt);
    valid_i[0]       = 1'b1;
    op_i[0]          = op;
    a_i[0]           = a;
    b_i[0]           = b;
    pc_i[0]          = pc;
    imm_i[0]         = imm;
    pred_taken_i[0]  = pred_tk;
    pred_target_i[0] = pred_tgt;
    br_id_i[0]       = 2'd1;
    rob_tag_i[0]     = 8'h2A;
    #0.2;
  endtask

  // canonical 目标：taken、无异常、按预测比较 misp
  task automatic chk_canon_target(input string nm,
                                  input logic [VA_W-1:0] exp_tgt);
    chk(taken_o[0] == 1'b1,          $sformatf("%s: taken", nm));
    chk(target_o[0] == exp_tgt,      $sformatf("%s: target=%h (exp %h)", nm, target_o[0], exp_tgt));
    chk(exc_valid_o[0] == 1'b0,      $sformatf("%s: no exc", nm));
    chk(exc_cause_o[0] == EXC_NONE,  $sformatf("%s: cause NONE", nm));
    chk(misp_o[0] == 1'b0,           $sformatf("%s: no misp when prediction hits", nm));
    chk(exc_tval_hi_o[0] == '0,      $sformatf("%s: tval_hi driven 0", nm));
  endtask

  // 非 canonical 目标：报 EXC_INST_PAGE_FAULT、tval（**64 位全宽**）精确、
  // 且**不**重定向（misp=0）。exp_addr 是出错目标的完整 64 位地址；JALR 的 bit0 被清。
  task automatic chk_fault_target(input string nm, input logic [63:0] exp_addr);
    logic [63:0] exp_tval64;
    exp_tval64 = exp_addr & ~64'd1;
    chk(taken_o[0] == 1'b1,                     $sformatf("%s: taken", nm));
    chk(exc_valid_o[0] == 1'b1,                 $sformatf("%s: exc_valid", nm));
    chk(exc_cause_o[0] == EXC_INST_PAGE_FAULT,  $sformatf("%s: cause=%0d (exp 12)",
                                                          nm, exc_cause_o[0]));
    chk(exc_cause_o[0] == exc_cause_e'(CAUSE_IPF),
        $sformatf("%s: cause numeric 12", nm));
    chk(exc_tval_o[0] == exp_tval64[VA_W-1:0],
        $sformatf("%s: tval=%h (exp %h)", nm, exc_tval_o[0], exp_tval64[VA_W-1:0]));
    // I-206 P3：25 位高位必须精确（mtval 逐位比对靠它）。
    chk(exc_tval_hi_o[0] == exp_tval64[63:VA_W],
        $sformatf("%s: tval_hi=%h (exp %h)", nm, exc_tval_hi_o[0], exp_tval64[63:VA_W]));
    chk({exc_tval_hi_o[0], exc_tval_o[0]} == exp_tval64,
        $sformatf("%s: tval64=%h (exp %h)", nm, {exc_tval_hi_o[0], exc_tval_o[0]}, exp_tval64));
    // 变体 A：异常优先 ⇒ 该 lane 不再产生误预测重定向
    chk(misp_o[0] == 1'b0,                      $sformatf("%s: no redirect on fault", nm));
  endtask

  initial begin
    clear_inputs();

    // ---- C1 非 canonical JALR：低半区越过 2^38 -------------------------
    // rs1=0x0000_0040_0000_0000：va[38]=1 而 va[63:39]=0 ⇒ 非 canonical。
    // pred_taken=0（预测 not-taken）⇒ 若没有异常优先，这里必然 misp=1。
    drive0(BR_JALR, 64'h0000_0040_0000_0000, '0, 39'h0000_0000_1000, 64'd0,
           1'b0, 39'h0);
    chk_fault_target("C1 non-canonical JALR (low half overflow)", 64'h0000_0040_0000_0000);

    // 同一目标 + 奇地址：JALR 清 bit0 后 tval 才是出错地址
    drive0(BR_JALR, 64'h0000_0040_0000_0001, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h40_0000_0000);
    chk_fault_target("C1b non-canonical JALR clears bit0 in tval", 64'h0000_0040_0000_0001);

    // ---- C2 非 canonical JALR：高半区越过 2^64-2^38 ---------------------
    // rs1=0xFFFF_FF80_0000_0000：va[63:39] 全 1 而 va[38]=0 ⇒ 非 canonical。
    drive0(BR_JALR, 64'hFFFF_FF80_0000_0000, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h0);
    chk_fault_target("C2 non-canonical JALR (high half overflow)", 64'hFFFF_FF80_0000_0000);

    // ---- C3 ACT 现场值（Sv_sv39_canonical_* 的 va）----------------------
    drive0(BR_JALR, 64'h8000_0001_4080_2000, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h0);
    chk_fault_target("C3 ACT va 0x8000_0001_4080_2000", 64'h8000_0001_4080_2000);

    // ---- C4 canonical 高半区下界 ---------------------------------------
    // 0xFFFF_FFC0_0000_0000：va[63:38] 全 1 ⇒ canonical。
    drive0(BR_JALR, 64'hFFFF_FFC0_0000_0000, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h40_0000_0000);
    chk_canon_target("C4 canonical high-half lower bound", 39'h40_0000_0000);

    // 高半区 canonical 的普通值 -4（0xFFFF_FFFF_FFFF_FFFC）也必须放行
    drive0(BR_JALR, 64'hFFFF_FFFF_FFFF_FFFC, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h7F_FFFF_FFFC);
    chk_canon_target("C4b canonical -4", 39'h7F_FFFF_FFFC);

    // ---- C5 canonical 低半区上界 ---------------------------------------
    // 0x0000_003F_FFFF_FFFF：va[63:39]=0 且 va[38]=0 ⇒ canonical（bit0 被清）。
    drive0(BR_JALR, 64'h0000_003F_FFFF_FFFF, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h3F_FFFF_FFFE);
    chk_canon_target("C5 canonical low-half upper bound", 39'h3F_FFFF_FFFE);

    // ---- C6 JAL 跨 39 位回绕（高半区 → 低半区）-------------------------
    // pc=0xFF_FFFF_FFFC（va[38]=1）符号扩展 = 0xFFFF_FFFF_FFFF_FFFC，+8 = 0x4。
    drive0(BR_JAL, '0, '0, 39'hFF_FFFF_FFFC, 64'd8, 1'b1, 39'h0000_0000_0004);
    chk_canon_target("C6 JAL wraps 2^39 (sign-extended)", 39'h0000_0000_0004);
    // 同一目标预测错 ⇒ 正常 mispredict（证明重定向未被异常门控误伤）
    drive0(BR_JAL, '0, '0, 39'hFF_FFFF_FFFC, 64'd8, 1'b1, 39'h0000_0000_0040);
    chk(misp_o[0] == 1'b1 && exc_valid_o[0] == 1'b0, "C6b JAL wrap still redirects");

    // ---- C7 JAL 从 canonical 高半区下界出发（符号扩展判别）-------------
    // pc=0x40_0000_0000（va[38]=1）符号扩展 = 0xFFFF_FFC0_0000_0000 ⇒ canonical。
    // 若 pc 零扩展（旧实现）则是 0x0000_0040_0000_0000 ⇒ 会被误报成 page fault。
    drive0(BR_JAL, '0, '0, 39'h40_0000_0000, 64'd0, 1'b1, 39'h40_0000_0000);
    chk_canon_target("C7 JAL from high-half bound (needs sext pc)", 39'h40_0000_0000);

    // ---- C8 JAL 目标非 canonical ---------------------------------------
    // pc=0x3F_FFFF_FFFC + 8 = 0x0000_0040_0000_0004 ⇒ 非 canonical。
    drive0(BR_JAL, '0, '0, 39'h3F_FFFF_FFFC, 64'd8, 1'b1, 39'h40_0000_0004);
    chk_fault_target("C8 non-canonical JAL target", 64'h0000_0040_0000_0004);

    // ---- C9 未 taken 的条件分支其 target 非 canonical --------------------
    // a=1,b=2 ⇒ 条件不成立；预测 taken ⇒ 必须 misp=1 按 fall-through 改道，
    // 且**不得**因为 target 非 canonical 而报异常（target 根本没被取）。
    drive0(BR_BEQ, 64'd1, 64'd2, 39'h3F_FFFF_FFF8, 64'd16, 1'b1, 39'h40_0000_0008);
    chk(taken_o[0] == 1'b0, $sformatf("C9 not-taken: taken=%b", taken_o[0]));
    chk(exc_valid_o[0] == 1'b0, "C9 not-taken: no exc on garbage target");
    chk(misp_o[0] == 1'b1, "C9 not-taken but predicted taken: fall-through redirect");

    // taken 的同一条分支 ⇒ 真去取非 canonical 目标 ⇒ 报异常、不重定向
    drive0(BR_BEQ, 64'd1, 64'd1, 39'h3F_FFFF_FFF8, 64'd16, 1'b1, 39'h40_0000_0008);
    chk_fault_target("C9b taken to non-canonical target", 64'h0000_0040_0000_0008);

    // ---- C10 idle / BR_NONE 不产生异常 ---------------------------------
    clear_inputs();
    chk(exc_valid_o == 2'b00, "C10 idle no exc");
    chk(misp_o == 2'b00, "C10 idle no misp");
    drive0(BR_NONE, 64'h0000_0040_0000_0000, '0, 39'h1000, 64'd0, 1'b1, 39'h0);
    chk(exc_valid_o[0] == 1'b0 && misp_o[0] == 1'b0, "C10 BR_NONE no exc/misp");
    // lane1 恒 idle（单分支端口）
    chk(exc_valid_o[1] == 1'b0 && taken_o[1] == 1'b0 && misp_o[1] == 1'b0,
        "C10 lane1 idle");

    // ---- C11 I-221：Bare/M 态（canon_en=0）跨 2^38 的跳转必须正常执行 -----
    // pc=0x3F_FFFF_FFFC + 8 = 0x40_0000_0004：低半区越过 2^38 ⇒ Sv39 下非 canonical，
    // 但 Bare/M 态下它就是**物理地址**，非 canonical 由 PMA/PMP 定 cause（1/5/7），
    // 不是 page fault。必须 taken、无异常、且按预测正常走（misp=0）。
    canon_en_i = 1'b0;
    drive0(BR_JAL, '0, '0, 39'h3F_FFFF_FFFC, 64'd8, 1'b1, 39'h40_0000_0004);
    chk(taken_o[0] == 1'b1,       "C11 Bare: taken");
    chk(exc_valid_o[0] == 1'b0,   "C11 Bare: no page fault on physical addr");
    chk(target_o[0] == 39'h40_0000_0004,
        $sformatf("C11 Bare: target=%h (exp 40_0000_0004)", target_o[0]));
    chk(misp_o[0] == 1'b0,        "C11 Bare: prediction hits, no redirect");

    // 同一目标在 Bare 下用 JALR 形态同样放行（目标 = 0x40_0000_0000）
    drive0(BR_JALR, 64'h0000_0040_0000_0000, '0, 39'h0000_0000_1000, 64'd0,
           1'b1, 39'h40_0000_0000);
    chk(exc_valid_o[0] == 1'b0 && target_o[0] == 39'h40_0000_0000,
        "C11b Bare: non-canonical JALR target is a plain physical address");

    // ---- C12 同一地址 + Sv39 生效（canon_en=1）⇒ cause 12 ---------------
    canon_en_i = 1'b1;
    drive0(BR_JAL, '0, '0, 39'h3F_FFFF_FFFC, 64'd8, 1'b1, 39'h40_0000_0004);
    chk_fault_target("C12 Sv39: same target -> IPF", 64'h0000_0040_0000_0004);

    // ---- C13 负向自检：C11 的"不报"必须由 canon_en=0 造成 -----------------
    // 同一激励在 canon_en=1 下必须报异常（C12），在 canon_en=0 下必须不报（C11）。
    // 这里把两者放在一起显式比对：若有人把 canon_en 打回恒 1，C11 就会 FAIL。
    begin
      bit bare_verdict, sv39_verdict;
      canon_en_i = 1'b0;
      drive0(BR_JAL, '0, '0, 39'h3F_FFFF_FFFC, 64'd8, 1'b1, 39'h40_0000_0004);
      bare_verdict = exc_valid_o[0];
      canon_en_i = 1'b1;
      drive0(BR_JAL, '0, '0, 39'h3F_FFFF_FFFC, 64'd8, 1'b1, 39'h40_0000_0004);
      sv39_verdict = exc_valid_o[0];
      chk(bare_verdict == 1'b0 && sv39_verdict == 1'b1,
          $sformatf("C13 gate self-check: bare=%b sv39=%b (exp 0/1)",
                    bare_verdict, sv39_verdict));
    end
    canon_en_i = 1'b1;

    $display("TB branch_canon: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_branch_canon");
    else             $display("FAILED tb_branch_canon");
    $finish;
  end

endmodule
