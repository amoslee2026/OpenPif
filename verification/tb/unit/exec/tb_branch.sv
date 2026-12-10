// tb_branch.sv — 分支单元 TB（全条件 × taken/not-taken × 预测命中/失配）
//
// 覆盖
//   - BEQ/BNE/BLT/BGE/BLTU/BGEU 的 taken 与 not-taken，逐一对比有符号/无符号分界；
//   - JAL（pc+imm）与 JALR（rs1+imm 清 bit0）目标计算，含 VA_W 回绕；
//   - mispredict = taken 与预测不符，或 taken 且目标不符；not-taken 时不比较预测目标；
//   - JALR 只清 bit0（IALIGN=16，bit1=1 合法，不产生异常）；
//   - valid=0 / BR_NONE 不产生 taken/mispredict；
//   - 同拍 2 lane 完全独立；br_id / rob_tag 透传。
//
// 判据：TB branch: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_branch;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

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
      // I-221：本 TB 覆盖基本分支语义（目标可能是任意随机值），固定 Bare 口径
      .canon_en_i    (1'b0),
      .taken_o       (taken_o),
      .target_o      (target_o),
      .misp_o        (misp_o),
      .br_id_o       (br_id_o),
      .rob_tag_o     (rob_tag_o),
      .exc_valid_o   (exc_valid_o),
      .exc_cause_o   (exc_cause_o),
      .exc_tval_o    (exc_tval_o)
  );

  // ---- 参考模型 ----------------------------------------------------------
  function automatic bit ref_cond(input br_op_e op,
                                  input logic [63:0] a, b);
    bit r;
    r = 1'b0;
    case (op)
      BR_BEQ:  r = (a == b);
      BR_BNE:  r = (a != b);
      BR_BLT:  r = ($signed(a) < $signed(b));
      BR_BGE:  r = ($signed(a) >= $signed(b));
      BR_BLTU: r = (a < b);
      BR_BGEU: r = (a >= b);
      BR_JAL, BR_JALR: r = 1'b1;
      default: r = 1'b0;
    endcase
    return r;
  endfunction

  function automatic logic [VA_W-1:0] ref_target(input br_op_e op,
                                                 input logic [63:0] a,
                                                 input logic [VA_W-1:0] pc,
                                                 input logic [63:0] imm);
    logic [63:0] s;
    s = (op == BR_JALR) ? (a + imm) : ({{(64 - VA_W) {pc[VA_W-1]}}, pc} + imm);
    if (op == BR_JALR) return {s[VA_W-1:1], 1'b0};
    return s[VA_W-1:0];
  endfunction

  // ---- lane0 单 lane 驱动 -------------------------------------------------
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
    br_id_i[0]       = (pc[1:0]);
    rob_tag_i[0]     = pc[ROB_W+3:4];
    #0.2;
  endtask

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
    #0.2;
  endtask

  // 条件分支：taken 与预测一致性四象限
  task automatic cond_case(input br_op_e op, input string nm,
                           input logic [63:0] a, b,
                           input logic [VA_W-1:0] pc, input logic [63:0] imm);
    logic exp_taken;
    logic [VA_W-1:0] exp_tgt;
    logic [VA_W-1:0] other;
    exp_taken = ref_cond(op, a, b);
    exp_tgt   = ref_target(op, a, pc, imm);
    other     = exp_tgt + 16;

    // 预测与实际一致（taken 时目标也一致）
    drive0(op, a, b, pc, imm, exp_taken, exp_tgt);
    chk(taken_o[0] == exp_taken, $sformatf("%s taken", nm));
    chk(target_o[0] == exp_tgt, $sformatf("%s target", nm));
    chk(misp_o[0] == 1'b0, $sformatf("%s no misp when predicted", nm));
    chk(exc_valid_o[0] == 1'b0, $sformatf("%s no exc", nm));

    // 预测方向相反 ⇒ 必 mispredict
    drive0(op, a, b, pc, imm, ~exp_taken, exp_tgt);
    chk(misp_o[0] == 1'b1, $sformatf("%s misp on direction flip", nm));

    // 预测 taken 但目标不同 ⇒ mispredict（仅 taken 时比较目标）
    drive0(op, a, b, pc, imm, 1'b1, other);
    chk(misp_o[0] == (!exp_taken || (other != exp_tgt)),
        $sformatf("%s misp on target mismatch", nm));

    // 预测 not-taken：目标字段不参与比较（not-taken 时即使目标字段是垃圾也不 mispredict）
    drive0(op, a, b, pc, imm, 1'b0, other);
    if (!exp_taken) begin
      chk(misp_o[0] == 1'b0, $sformatf("%s not-taken ignores pred target", nm));
    end else begin
      chk(misp_o[0] == 1'b1, $sformatf("%s taken but predicted not-taken -> misp", nm));
    end
  endtask

  localparam logic [VA_W-1:0] PC0 = 39'h0000_0000_1000;

  initial begin
    valid_i = '0;
    op_i    = {BR_NONE, BR_NONE};
    a_i     = '0;
    b_i     = '0;
    pc_i    = '0;
    imm_i   = '0;
    pred_taken_i  = '0;
    pred_target_i = '0;
    br_id_i       = '0;
    rob_tag_i     = '0;
    #0.2;

    // ---- B1 条件分支全覆盖 ----------------------------------------------
    cond_case(BR_BEQ,  "B1 beq equal",        64'd7,  64'd7,  PC0, 64'd8);
    cond_case(BR_BEQ,  "B1 beq not equal",    64'd7,  64'd8,  PC0, 64'd8);
    cond_case(BR_BNE,  "B1 bne not equal",    64'd7,  64'd8,  PC0, 64'd8);
    cond_case(BR_BNE,  "B1 bne equal",        64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, PC0, 64'd8);
    cond_case(BR_BLT,  "B1 blt signed -1<1",  64'hFFFF_FFFF_FFFF_FFFF, 64'd1, PC0, 64'd8);
    cond_case(BR_BLT,  "B1 blt unsigned would be false", 64'd1, 64'hFFFF_FFFF_FFFF_FFFF, PC0, 64'd8);
    cond_case(BR_BGE,  "B1 bge signed 1>=-1", 64'd1, 64'hFFFF_FFFF_FFFF_FFFF, PC0, 64'd8);
    cond_case(BR_BLTU, "B1 bltu 1<MAXU",      64'd1, 64'hFFFF_FFFF_FFFF_FFFF, PC0, 64'd8);
    cond_case(BR_BLTU, "B1 bltu -1<1 false",  64'hFFFF_FFFF_FFFF_FFFF, 64'd1, PC0, 64'd8);
    cond_case(BR_BGEU, "B1 bgeu MAXU>=1",     64'hFFFF_FFFF_FFFF_FFFF, 64'd1, PC0, 64'd8);
    cond_case(BR_BGEU, "B1 bgeu equal",       64'd9, 64'd9, PC0, 64'd8);
    cond_case(BR_BLT,  "B1 blt equal false",  64'd9, 64'd9, PC0, 64'd8);

    // ---- B2 目标计算：负偏移 / 跨 2^(VA_W-1) 的回绕 ----------------------
    cond_case(BR_BEQ, "B2 negative offset",
              64'd0, 64'd0, 39'h0000_0000_2000, 64'hFFFF_FFFF_FFFF_FFF0);
    // I-206：**低半区**跨 2^(VA_W-1)（0x7F_FFFF_FFFE + 4 = 0x0000_0080_0000_0002，
    // va[VA_W-1]=1 而 va[63:VA_W]=0）是**非 canonical**，已不再是"合法回绕"：
    // 该情形搬到 tb_branch_canon 判 exc。这里保留一个**高半区**的合法回绕
    // （0xFF_FFFF_FFFC + 8 = 0x0000_0000_0000_0004，符号扩展后 va[63:VA_W] 全 1）。
    cond_case(BR_BEQ, "B2 wrap at VA_W (high half, canonical)",
              64'd0, 64'd0, 39'hFF_FFFF_FFFC, 64'd8);

    // ---- B3 JAL ---------------------------------------------------------
    drive0(BR_JAL, '0, '0, PC0, 64'd16, 1'b1, PC0 + 16);
    chk(taken_o[0] && (target_o[0] == PC0 + 16), "B3 jal target");
    chk(misp_o[0] == 1'b0, "B3 jal predicted taken, no misp");

    drive0(BR_JAL, '0, '0, PC0, 64'd16, 1'b0, PC0 + 4);
    chk(misp_o[0] == 1'b1, "B3 jal predicted not-taken -> misp");

    drive0(BR_JAL, '0, '0, PC0, 64'd16, 1'b1, PC0 + 20);
    chk(misp_o[0] == 1'b1, "B3 jal wrong target -> misp");

    // ---- B4 JALR --------------------------------------------------------
    // rs1+imm 为奇数 → 清 bit0
    drive0(BR_JALR, 64'h0000_0000_0000_1001, '0, PC0, 64'd0, 1'b1, 39'h0000_0000_1000);
    chk(taken_o[0] && (target_o[0] == 39'h0000_0000_1000), "B4 jalr clears bit0");
    chk(misp_o[0] == 1'b0, "B4 jalr predicted cleared target, no misp");
    chk(exc_valid_o[0] == 1'b0, "B4 jalr no exc");

    drive0(BR_JALR, 64'h0000_0000_0000_1000, '0, PC0, 64'd4, 1'b1, 39'h0000_0000_1000);
    chk(misp_o[0] == 1'b1, "B4 jalr target mismatch -> misp");

    // bit1=1 且 IALIGN=16（支持 C）→ **不是**异常：目标 bit1 合法
    // （misalign 异常只在 IALIGN=32 时成立；本核 misa.C=1）。
    drive0(BR_JALR, 64'h0000_0000_0000_0002, '0, PC0, 64'd0, 1'b0, 39'h0);
    chk(exc_valid_o[0] == 1'b0, "B4 jalr bit1 no exc (IALIGN=16)");
    chk(taken_o[0] && (target_o[0] == 39'h0000_0000_0002), "B4 jalr bit1 target kept");
    drive0(BR_JALR, 64'h0000_0000_0000_0002, '0, PC0, 64'd0, 1'b1, 39'h0000_0000_0002);
    chk(misp_o[0] == 1'b0, "B4 jalr bit1 predicted target matches, no misp");

    // ---- B5 valid / BR_NONE ---------------------------------------------
    clear_inputs();
    chk(taken_o[0] == 1'b0 && misp_o[0] == 1'b0, "B5 invalid lane idle");

    valid_i[0]      = 1'b1;
    op_i[0]         = BR_NONE;
    pred_taken_i[0] = 1'b1;
    #0.2;
    chk(taken_o[0] == 1'b0, "B5 BR_NONE not taken");
    chk(misp_o[0] == 1'b0, "B5 BR_NONE no misp");

    // ---- B6 双 lane 独立 + 字段透传 --------------------------------------
    valid_i       = 2'b11;
    op_i[0]       = BR_BEQ;
    op_i[1]       = BR_JAL;
    a_i[0]        = 64'd5;
    b_i[0]        = 64'd5;
    pc_i[0]       = 39'h0000_0000_3000;
    imm_i[0]      = 64'd12;
    pred_taken_i[0]  = 1'b1;
    pred_target_i[0] = 39'h0000_0000_300C;
    br_id_i[0]       = 2'd1;
    rob_tag_i[0]     = 8'd17;

    a_i[1]        = '0;
    b_i[1]        = '0;
    pc_i[1]       = 39'h0000_0000_4000;
    imm_i[1]      = 64'hFFFF_FFFF_FFFF_FFF0;
    pred_taken_i[1]  = 1'b0;
    pred_target_i[1] = 39'h0;
    br_id_i[1]       = 2'd2;
    rob_tag_i[1]     = 8'd99;
    #0.2;

    chk(taken_o[0] == 1'b1 && target_o[0] == 39'h0000_0000_300C, "B6 lane0 taken/target");
    chk(misp_o[0] == 1'b0, "B6 lane0 predicted correctly");
    chk(br_id_o[0] == 2'd1 && rob_tag_o[0] == 8'd17, "B6 lane0 tags passthrough");
    chk(taken_o[1] == 1'b1 && target_o[1] == 39'h0000_0000_3FF0, "B6 lane1 jal target");
    chk(misp_o[1] == 1'b1, "B6 lane1 not-taken prediction -> misp");
    chk(br_id_o[1] == 2'd2 && rob_tag_o[1] == 8'd99, "B6 lane1 tags passthrough");

    // ---- B7 有符号/无符号全边界扫描 --------------------------------------
    for (int k = 1; k <= 6; k++) begin
      drive0(br_op_e'(k), 64'h8000_0000_0000_0000, 64'h7FFF_FFFF_FFFF_FFFF,
             PC0, 64'd8, ref_cond(br_op_e'(k), 64'h8000_0000_0000_0000,
                                  64'h7FFF_FFFF_FFFF_FFFF), PC0 + 8);
      chk(taken_o[0] == ref_cond(br_op_e'(k), 64'h8000_0000_0000_0000,
                                 64'h7FFF_FFFF_FFFF_FFFF),
          $sformatf("B7 cond %0d IMIN vs IMAX", k));
      chk(misp_o[0] == 1'b0, $sformatf("B7 cond %0d predicted", k));

      drive0(br_op_e'(k), 64'h7FFF_FFFF_FFFF_FFFF, 64'h8000_0000_0000_0000,
             PC0, 64'd8, 1'b0, PC0 + 4);
      chk(taken_o[0] == ref_cond(br_op_e'(k), 64'h7FFF_FFFF_FFFF_FFFF,
                                 64'h8000_0000_0000_0000),
          $sformatf("B7 cond %0d IMAX vs IMIN", k));
    end

    $display("TB branch: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_branch");
    else             $display("FAILED tb_branch");
    $finish;
  end

endmodule
