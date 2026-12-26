// tb_fp_req_sideband.sv — I-10 FP 请求旁带的包级单测（decode → uop_t → IQ side-band）
//
// 覆盖
//   1) `openpif_decode_pkg::dec32` 对 FP 家族产出的五个旁带字段（+ FMA 的 rs3）：
//        feq/flt/fle（f3=010/001/000）→ fp_cmp_sel = 0/1/2（eq/lt/le）
//        fcvt.{w,wu,l,lu}.{s,d,h} 与反向 → fp_int_signed/fp_int_w（4 种组合全查）
//        fmadd/fmsub/fnmsub/fnmadd → fp_neg_prod/fp_neg_add（4 种组合全查）
//        fadd/fdiv/sqrt/mv/class    → 五个字段与 rs3 恒 0（不泄漏上一次译码）
//      非法编码 → legal=0 且五个字段复位为 0。
//   2) `openpif_issue_pkg` 的 FP 分区 side-band：`uop_to_fp_sel()` 打包后
//      `uop_apply_fp_sel()` 还原，五个旁带字段逐位一致；打点位序按 IQ_FP_*_LSB
//      固定（cmp_sel=9、int_signed=11、int_w=12、neg_prod=14、neg_add=15）。
//   3) `uop_to_iq()`/`iq_to_uop()` 保留 FMA 的第三个源 `src_preg[2]`（rs3 载体）。
//   4) 位宽契约：`uop_t`/`IQ_SEL_W_FP`/`fp_req_t` 的这三处宽度同源
//      （types_pkg 的 UOP_FP_CMP_SEL_W / UOP_FP_INT_W_W），任一处写死就会在此失败。
//
// 为什么在 verification/tb/unit/fpu：本用例是 FP 请求字段的所有权边界（FPU 消费什么，
// decode/issue 就必须给什么），与 tb_fpu_top 的多拍行为互补，不依赖时钟。
//
// @spec-ref spec/design/microarch/fpu_vector.md §2.1（fp_req_t 字段契约）
// @spec-ref spec/design/microarch/interface.md §4.1（FP 选择子）

`timescale 1ns/1ps

module tb_fp_req_sideband
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;
  import openpif_issue_pkg::*;
  import openpif_fpu_pkg::*;
();

  int npass = 0, nfail = 0;

  task automatic chk(input string what, input logic cond);
    if (cond) npass++;
    else begin
      nfail++;
      if (nfail <= 40) $display("  FAIL %s", what);
    end
  endtask

  // ---- 指令编码辅助 ------------------------------------------------------
  function automatic logic [31:0] enc_opfp(input logic [6:0] f7, input logic [4:0] rs2,
                                           input logic [4:0] rs1, input logic [2:0] f3,
                                           input logic [4:0] rd);
    return {f7, rs2, rs1, f3, rd, 7'h53};
  endfunction

  function automatic logic [31:0] enc_fma(input logic [4:0] rs3, input logic [1:0] fmt,
                                          input logic [4:0] rs2, input logic [4:0] rs1,
                                          input logic [2:0] rm, input logic [4:0] rd,
                                          input logic [6:0] opc);
    return {rs3, fmt, rs2, rs1, rm, rd, opc};
  endfunction

  // 全零 uop（dec_lane 同样用 '0 初始化；Verilator 对含 enum 的 packed struct
  // 在函数实参位置接受性不同，故统一走本函数）
  function automatic uop_t zero_uop();
    uop_t u;
    u = '0;
    return u;
  endfunction

  // ---- dec_info_t → uop_t（与 openpif_dec_lane 的 FP 字段映射同源）--------
  function automatic uop_t uop_of(input dec_info_t inf);
    uop_t u;
    u = '0;
    u.fu            = inf.fu;
    u.fp_op         = inf.fp_op;
    u.fp_fmt        = inf.fp_fmt;
    u.dst_fmt       = inf.dst_fmt;
    u.fp_cmp_sel    = inf.fp_cmp_sel;
    u.fp_int_signed = inf.fp_int_signed;
    u.fp_int_w      = inf.fp_int_w;
    u.fp_neg_prod   = inf.fp_neg_prod;
    u.fp_neg_add    = inf.fp_neg_add;
    u.src_preg[0][4:0] = inf.rs1;
    u.src_preg[1][4:0] = inf.rs2;
    u.src_preg[2][4:0] = inf.rs3;
    return u;
  endfunction

  // 通用的「译码 + 旁带往返」检查
  task automatic check_inst(input string name, input logic [31:0] inst,
                            input int exp_op, input int exp_cmp, input int exp_sg,
                            input int exp_iw, input int exp_np, input int exp_na,
                            input int exp_rs3);
    dec_info_t inf;
    uop_t      u, rt;
    logic [IQ_SEL_W_FP-1:0] pk;

    inf = dec32(inst);
    chk($sformatf("%s: legal", name), inf.legal);
    chk($sformatf("%s: fp_op exp %0d got %0d", name, exp_op, int'(inf.fp_op)),
        int'(inf.fp_op) == exp_op);
    chk($sformatf("%s: cmp_sel exp %0d got %0d", name, exp_cmp, int'(inf.fp_cmp_sel)),
        int'(inf.fp_cmp_sel) == exp_cmp);
    chk($sformatf("%s: int_signed exp %0d got %0d", name, exp_sg, int'(inf.fp_int_signed)),
        int'(inf.fp_int_signed) == exp_sg);
    chk($sformatf("%s: int_w exp %0d got %0d", name, exp_iw, int'(inf.fp_int_w)),
        int'(inf.fp_int_w) == exp_iw);
    chk($sformatf("%s: neg_prod exp %0d got %0d", name, exp_np, int'(inf.fp_neg_prod)),
        int'(inf.fp_neg_prod) == exp_np);
    chk($sformatf("%s: neg_add exp %0d got %0d", name, exp_na, int'(inf.fp_neg_add)),
        int'(inf.fp_neg_add) == exp_na);
    chk($sformatf("%s: rs3 exp %0d got %0d", name, exp_rs3, int'(inf.rs3)),
        int'(inf.rs3) == exp_rs3);

    // IQ FP side-band：打包 → 还原
    u  = uop_of(inf);
    pk = uop_to_fp_sel(u);
    rt = uop_apply_fp_sel(zero_uop(), pk);
    chk($sformatf("%s: iq rt fp_op", name), int'(rt.fp_op) == int'(u.fp_op));
    chk($sformatf("%s: iq rt fmt", name),
        (int'(rt.fp_fmt) == int'(u.fp_fmt)) && (int'(rt.dst_fmt) == int'(u.dst_fmt)));
    chk($sformatf("%s: iq rt cmp_sel", name), int'(rt.fp_cmp_sel) == exp_cmp);
    chk($sformatf("%s: iq rt int", name),
        (int'(rt.fp_int_signed) == exp_sg) && (int'(rt.fp_int_w) == exp_iw));
    chk($sformatf("%s: iq rt neg", name),
        (int'(rt.fp_neg_prod) == exp_np) && (int'(rt.fp_neg_add) == exp_na));
    // packed 位序（IQ_FP_*_LSB）：任一处偏移写错都会在这里失败
    chk($sformatf("%s: packed cmp_sel bits[%0d:%0d]", name,
                  IQ_FP_CMP_LSB + UOP_FP_CMP_SEL_W - 1, IQ_FP_CMP_LSB),
        int'(pk[IQ_FP_CMP_LSB +: UOP_FP_CMP_SEL_W]) == exp_cmp);
    chk($sformatf("%s: packed int_signed bit %0d", name, IQ_FP_SGN_LSB),
        int'(pk[IQ_FP_SGN_LSB]) == exp_sg);
    chk($sformatf("%s: packed int_w", name), int'(pk[IQ_FP_IW_LSB +: UOP_FP_INT_W_W]) == exp_iw);
    chk($sformatf("%s: packed neg_prod bit %0d", name, IQ_FP_NP_LSB),
        int'(pk[IQ_FP_NP_LSB]) == exp_np);
    chk($sformatf("%s: packed neg_add bit %0d", name, IQ_FP_NA_LSB),
        int'(pk[IQ_FP_NA_LSB]) == exp_na);
    chk($sformatf("%s: packed width", name), $bits(pk) == IQ_SEL_W_FP);

    // rs3 经队列表项往返（FMA 的第三个源）
    chk($sformatf("%s: src_preg[2] through IQ", name),
        iq_to_uop(uop_to_iq(u), uop_to_sb(u)).src_preg[2] == u.src_preg[2]);

    // uop → fp_req_t 的字段映射（core_top 接线的那 5 条赋值）
    begin
      fp_req_t r;
      r.cmp_sel    = u.fp_cmp_sel;
      r.int_signed = u.fp_int_signed;
      r.int_w      = u.fp_int_w;
      r.neg_prod   = u.fp_neg_prod;
      r.neg_add    = u.fp_neg_add;
      chk($sformatf("%s: fp_req_t widths", name),
          ($bits(r.cmp_sel) == UOP_FP_CMP_SEL_W) && ($bits(r.int_w) == UOP_FP_INT_W_W));
      chk($sformatf("%s: fp_req_t round-trip", name),
          (int'(r.cmp_sel) == exp_cmp) && (int'(r.int_signed) == exp_sg) &&
          (int'(r.int_w) == exp_iw) && (int'(r.neg_prod) == exp_np) &&
          (int'(r.neg_add) == exp_na));
    end
  endtask

  int PASS_OP_CMP, PASS_OP_F2I, PASS_OP_I2F, PASS_OP_FMA, PASS_OP_ADD, PASS_OP_DIV;

  initial begin
    PASS_OP_CMP = 11; PASS_OP_F2I = 17; PASS_OP_I2F = 16;
    PASS_OP_FMA = 8;  PASS_OP_ADD = 0;  PASS_OP_DIV = 9;

    // ---- 比较：feq/flt/fle × 三种格式（cmp_sel 由 funct3 重映射而来）------
    // RISC-V funct3 是 010 feq / 001 flt / 000 fle，而 `fp_cmp_sel` 的内部编码是
    // {0 = eq, 1 = lt, 2 = le}（fpu_pkg），所以期望值是反序映射，不是 f3 本身。
    for (int f = 0; f < 3; f++) begin
      // fmt 码：0=S 1=D 2=H（指令编码口径，dec32 内部换算成 fp_fmt_e）
      for (int f3 = 0; f3 < 3; f3++) begin
        automatic logic [31:0] inst = enc_opfp(7'h50 | 7'(f3), 5'd0, 5'd1,
                                               3'(f3), 5'd2);
        automatic int exp_cmp = (f3 == 2) ? 0 : (f3 == 1) ? 1 : 2;
        inst[26:25] = 2'(f);
        check_inst($sformatf("f%s.fmt%0d", (f3 == 2) ? "eq" : (f3 == 1) ? "lt" : "le", f),
                   inst, PASS_OP_CMP, exp_cmp, 0, 0, 0, 0, 0);
      end
    end

    // ---- FP→int：fcvt.{w,wu,l,lu}.s（rs2 = {L,U}，f7=0x60）--------------
    for (int rs2 = 0; rs2 < 4; rs2++) begin
      automatic int sg = ((rs2 % 2) == 0) ? 1 : 0;    // rs2[0]=1 ⇒ 无符号
      automatic int iw = (rs2 / 2) % 2;               // rs2[1]=1 ⇒ 64 b(L)
      check_inst($sformatf("fcvt.%s.s", (rs2 == 0) ? "w" : (rs2 == 1) ? "wu" :
                                             (rs2 == 2) ? "l" : "lu"),
                 enc_opfp(7'h60, 5'(rs2), 5'd1, 3'b000, 5'd3),
                 PASS_OP_F2I, 0, sg, iw, 0, 0, 0);
    end
    // ---- int→FP：fcvt.s.{w,wu,l,lu}（rs2 = {L,U}，f7=0x68）--------------
    for (int rs2 = 0; rs2 < 4; rs2++) begin
      automatic int sg = ((rs2 % 2) == 0) ? 1 : 0;
      automatic int iw = (rs2 / 2) % 2;
      check_inst($sformatf("fcvt.s.%s", (rs2 == 0) ? "w" : (rs2 == 1) ? "wu" :
                                             (rs2 == 2) ? "l" : "lu"),
                 enc_opfp(7'h68, 5'(rs2), 5'd1, 3'b000, 5'd3),
                 PASS_OP_I2F, 0, sg, iw, 0, 0, 0);
    end

    // ---- FMA 四个变体：opcode [3:2] 决定 (neg_prod, neg_add) ------------
    for (int v = 0; v < 4; v++) begin
      automatic logic [6:0] opc = 7'h43 | (7'(v) << 2);
      check_inst($sformatf("fma.variant%0d", v),
                 enc_fma(5'h1d, 2'b01, 5'd2, 5'd1, 3'b000, 5'd3, opc),
                 PASS_OP_FMA, 0, 0, 0, (v / 2) % 2, v % 2, 29);
    end

    // ---- 其它 FP 家族不携带旁带（恒 0，不残留上一次译码）---------------
    check_inst("fadd.s", enc_opfp(7'h00, 5'd2, 5'd1, 3'b000, 5'd3),
               PASS_OP_ADD, 0, 0, 0, 0, 0, 0);
    check_inst("fdiv.s", enc_opfp(7'h0C, 5'd2, 5'd1, 3'b000, 5'd3),
               PASS_OP_DIV, 0, 0, 0, 0, 0, 0);
    check_inst("fsqrt.s", enc_opfp(7'h2C, 5'd0, 5'd1, 3'b000, 5'd3),
               10, 0, 0, 0, 0, 0, 0);
    check_inst("fmin.s", enc_opfp(7'h14, 5'd2, 5'd1, 3'b000, 5'd3),
               2, 0, 0, 0, 0, 0, 0);
    check_inst("fmv.x.w", enc_opfp(7'h70, 5'd0, 5'd1, 3'b000, 5'd3),
               13, 0, 0, 0, 0, 0, 0);
    check_inst("fclass.s", enc_opfp(7'h70, 5'd0, 5'd1, 3'b001, 5'd3),
               12, 0, 0, 0, 0, 0, 0);
    check_inst("fcvt.d.s", enc_opfp(7'h21, 5'd0, 5'd1, 3'b000, 5'd3),
               15, 0, 0, 0, 0, 0, 0);

    // ---- 非法编码：字段必须复位 ----------------------------------------
    begin
      automatic dec_info_t inf = dec32(32'h0000_0000);
      chk("illegal: legal=0", !inf.legal);
      chk("illegal: sideband cleared",
          (int'(inf.fp_cmp_sel) == 0) && !inf.fp_int_signed && (int'(inf.fp_int_w) == 0) &&
          !inf.fp_neg_prod && !inf.fp_neg_add && (inf.rs3 == 5'd0));
    end
    // 保留 f3=101（fgt 别名）在 fle/flt/feq 家族上非法
    begin
      automatic dec_info_t inf = dec32(enc_opfp(7'h50, 5'd0, 5'd1, 3'b101, 5'd3));
      chk("feq f3=101: illegal", !inf.legal);
    end

    // ---- I-66：RVC FP load/store 的寄存器域 ------------------------------
    // `uop.inst` 是 16 bit 原文，域判据只能来自 decode 的 `is_fp`/`is_store`
    // （distinct from 32 bit 的 07/27 opcode）。这里直接对着函数口径打点：
    //   c.fld f8,0(x8): rs1(x8)=int、无 rs2；c.fsd f9,8(x8): rs2(f9)=fp、rs1=int
    chk("c.fld: base is int",
        !src_is_fp(FU_LSU, UOP_FP_ADD, 0, 1'b1, 1'b0));
    chk("c.fld: no fp second source",
        !src_is_fp(FU_LSU, UOP_FP_ADD, 1, 1'b1, 1'b0));
    chk("c.fsd: base is int",
        !src_is_fp(FU_LSU, UOP_FP_ADD, 0, 1'b1, 1'b1));
    chk("c.fsd: fs2 is fp",
         src_is_fp(FU_LSU, UOP_FP_ADD, 1, 1'b1, 1'b1));
    chk("int store: rs2 is int",
        !src_is_fp(FU_LSU, UOP_FP_ADD, 1, 1'b0, 1'b1));
    chk("fadd: both sources fp",
        src_is_fp(FU_FPU, UOP_FP_ADD, 0, 1'b0, 1'b0) &&
        src_is_fp(FU_FPU, UOP_FP_ADD, 1, 1'b0, 1'b0));
    chk("fcvt.d.w: rs1 is int",
        !src_is_fp(FU_FPU, UOP_FP_CVT_I2F, 0, 1'b0, 1'b0));
    chk("fma: rs3 is fp",
         src_is_fp(FU_FMA, UOP_FP_FMA, 2, 1'b0, 1'b0));


    // ---- 位宽契约 ------------------------------------------------------
    chk("UOP_FP_CMP_SEL_W == 2", UOP_FP_CMP_SEL_W == 2);
    chk("UOP_FP_INT_W_W == 2", UOP_FP_INT_W_W == 2);
    chk("IQ_SEL_W_FP == 16", IQ_SEL_W_FP == 16);
    chk("IQ_SEL_W_FP == 5+2+2+cmp+1+intw+1+1",
        IQ_SEL_W_FP == 5 + 2 + 2 + UOP_FP_CMP_SEL_W + 1 + UOP_FP_INT_W_W + 1 + 1);
    begin
      uop_t u; fp_req_t r;
      chk("uop_t.fp_cmp_sel width", $bits(u.fp_cmp_sel) == UOP_FP_CMP_SEL_W);
      chk("uop_t.fp_int_w width", $bits(u.fp_int_w) == UOP_FP_INT_W_W);
      chk("fp_req_t.cmp_sel width", $bits(r.cmp_sel) == UOP_FP_CMP_SEL_W);
      chk("fp_req_t.int_w width", $bits(r.int_w) == UOP_FP_INT_W_W);
    end

    // 位宽清单（写进 fpu_vector.md §2.1.1 的数字由此打印）
    $display("WIDTHS uop_t=%0d fp_req_t=%0d fp_stage_t=%0d iq_entry_t=%0d iq_sb_t=%0d",
             $bits(uop_t), $bits(fp_req_t), $bits(fp_stage_t),
             $bits(iq_entry_t), $bits(iq_sb_t));
    $display("WIDTHS IQ_SEL_W_FP=%0d (fp_cmp_sel@%0d int_signed@%0d int_w@%0d np@%0d na@%0d)",
             IQ_SEL_W_FP, IQ_FP_CMP_LSB, IQ_FP_SGN_LSB, IQ_FP_IW_LSB,
             IQ_FP_NP_LSB, IQ_FP_NA_LSB);

    if (nfail == 0) $display("TB tb_fp_req_sideband: PASS %0d, FAIL 0", npass);
    else            $display("TB tb_fp_req_sideband: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end

endmodule
