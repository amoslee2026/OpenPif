// tb_decode_vf.sv — OP-FP 向量族（OPFVV/OPFVF）**未实现即非法**的译码单元 TB
//
// 编译：`-DOPENPIF_RVV`（ENABLE_RVV=1；否则数据类向量一律非法）。
//
// 2026-12-09 定性（本 TB 的判据来源）：`openpif_vec_fp` 只有 FALU/MUL/FMA 切片，
//   未接 `openpif_fpu` 的完整舍入/异常/fflags 通路，实测「合法但不产生结果」。
//   decode 的 `VEC_FP_READY=0` 把整族 OPFVV/OPFVF 判非法（cause 2 + mtval=编码）：
//   「未实现即非法」是安全默认，绝不允许「合法但静默不执行」。
//
// 判据：
//   D0  f3=011 的整数形（vmv.v.i / vmerge.vim）**不得**被 FP 表截走（合法）；
//   D1  OPFVV（f3=001）全部已知 funct6（算术/FMA/比较/开方/转换）⇒ 非法；
//   D2  OPFVF（f3=101）同上，另含 vfmerge.vfm / vfmv.v.f ⇒ 非法；
//   D3  负向：未定义/保留 funct6 与整数向量合法性的边界 ⇒ 非法；
//   D4  整数数据类（OPIVV/OPIVX/OPIVI）仍合法（本族改动不得波及整数向量）。
//
// @spec-ref RVV 1.0 §14（OPFVV/OPFVF）
// @spec-ref spec/ip/isa.md §2.6（向量：向量浮点 not-implemented）
// @spec-ref rtl/decode/openpif_decode_pkg.sv::VEC_FP_READY
`timescale 1ns/1ps

module tb_decode_vf;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  function automatic logic [31:0] enc(input logic [5:0] f6, input logic vm,
                                      input logic [4:0] vs2, input logic [4:0] rs1,
                                      input logic [2:0] f3, input logic [4:0] vd);
    enc = {f6, vm, vs2, rs1, f3, vd, 7'h57};
  endfunction

  localparam logic [2:0] F3_VV = 3'b001;
  localparam logic [2:0] F3_VF = 3'b101;

  // 未实现的向量浮点：既不合法、也不得留下任何向量执行面副作用。
  task automatic chk_illegal(input logic [5:0] f6, input logic [2:0] f3,
                             input logic vm, input string nm);
    automatic dec_info_t d = dec32(enc(f6, vm, 5'd2, 5'd3, f3, 5'd1));
    chk(!d.legal, $sformatf("%s 必须非法（not-implemented）", nm));
    chk(d.fu == FU_NOP, $sformatf("%s 非法后 fu=FU_NOP", nm));
    chk(!d.is_vec, $sformatf("%s 非法后不得带 is_vec", nm));
    chk(d.rs1 == 5'd0 && d.rs2 == 5'd0 && d.rs3 == 5'd0,
        $sformatf("%s 非法后不得带源寄存器", nm));
  endtask

  // f3=011 的整数形（vmerge.vim / vmv.v.i，funct6=010111）绝不能被 FP 表截走
  task automatic chk_int(input logic [31:0] w, input string nm);
    automatic dec_info_t d = dec32(w);
    chk(d.legal && d.fu == FU_VEC, $sformatf("%s 整数向量合法", nm));
    chk(d.fp_op != UOP_FP_VF_SCALAR, $sformatf("%s 不是 FP 哨兵", nm));
    chk(d.imm[UOP_VEC_VF_BIT] == 1'b0, $sformatf("%s 不得置 .vf 位", nm));
    chk(d.imm[UOP_VEC_VF_LSB +: 5] == 5'd0, $sformatf("%s 走整数 ALU op", nm));
  endtask

  // OPIVI（f3=011）立即数形：imm[47]=VI、imm5=w[19:15]、vs1 域清零、VX=0
  task automatic chk_vi(input logic [5:0] f6, input logic [4:0] vs2, input logic [4:0] imm5,
                        input vec_alu_op_e op, input string nm);
    automatic dec_info_t d = dec32(enc(f6, 1'b1, vs2, imm5, 3'b011, 5'd1));
    chk(d.legal && d.fu == FU_VEC && d.is_vec, $sformatf("%s legal/is_vec", nm));
    chk(d.rs1 == 5'd0 && d.rs2 == vs2,
        $sformatf("%s 源域（rs1=0/rs2=vs2）", nm));
    chk(d.rs3 == 5'd0, $sformatf("%s vs1 域清零（imm5 不是寄存器号）", nm));
    chk(d.imm[UOP_VEC_VI_BIT] == 1'b1, $sformatf("%s imm[47] VI=1", nm));
    chk(d.imm[UOP_VEC_VX_BIT] == 1'b0, $sformatf("%s VX=0", nm));
    chk(d.imm[UOP_VEC_IMM5_LSB +: 5] == imm5, $sformatf("%s imm5", nm));
    chk(vec_alu_op_e'(openpif_types_pkg::uop_vec_op6(d.imm)) == op, $sformatf("%s alu op", nm));
  endtask

  initial begin
    // ---- D0：f3=011 整数编码不被 FP 表截走（m4_alu 死锁回归）-------------
    chk_int(32'h5E03_B0D7, "D0 vmv.v.i");
    chk_int(32'h5E22_B0D7, "D0 vmerge.vim");

    // ---- D1：OPFVV（f3=001）整族 ⇒ 非法 ---------------------------------
    // funct6 覆盖：add/sub/min/max、sgnj 三形、mul、div、FMA 8 形、比较 4 形、
    //   sqrt、vfcvt 族、加宽族。
    chk_illegal(6'b000000, F3_VV, 1'b1, "D1 vfadd.vv");
    chk_illegal(6'b000010, F3_VV, 1'b1, "D1 vfsub.vv");
    chk_illegal(6'b000100, F3_VV, 1'b1, "D1 vfmin.vv");
    chk_illegal(6'b000110, F3_VV, 1'b1, "D1 vfmax.vv");
    chk_illegal(6'b001000, F3_VV, 1'b1, "D1 vfsgnj.vv");
    chk_illegal(6'b001001, F3_VV, 1'b1, "D1 vfsgnjn.vv");
    chk_illegal(6'b001010, F3_VV, 1'b1, "D1 vfsgnjx.vv");
    chk_illegal(6'b100100, F3_VV, 1'b1, "D1 vfmul.vv");
    chk_illegal(6'b100000, F3_VV, 1'b1, "D1 vfdiv.vv");
    chk_illegal(6'b101100, F3_VV, 1'b1, "D1 vfmacc.vv");
    chk_illegal(6'b101101, F3_VV, 1'b1, "D1 vfnmacc.vv");
    chk_illegal(6'b101110, F3_VV, 1'b1, "D1 vfmsac.vv");
    chk_illegal(6'b101111, F3_VV, 1'b1, "D1 vfnmsac.vv");
    chk_illegal(6'b101000, F3_VV, 1'b1, "D1 vfmadd.vv");
    chk_illegal(6'b101001, F3_VV, 1'b1, "D1 vfnmadd.vv");
    chk_illegal(6'b101010, F3_VV, 1'b1, "D1 vfmsub.vv");
    chk_illegal(6'b101011, F3_VV, 1'b1, "D1 vfnmsub.vv");
    chk_illegal(6'b011000, F3_VV, 1'b0, "D1 vmfeq.vv");
    chk_illegal(6'b011001, F3_VV, 1'b0, "D1 vmfne.vv");
    chk_illegal(6'b011011, F3_VV, 1'b0, "D1 vmflt.vv");
    chk_illegal(6'b011100, F3_VV, 1'b0, "D1 vmfle.vv");
    chk_illegal(6'b010011, F3_VV, 1'b1, "D1 vfsqrt.v");
    chk_illegal(6'b010010, F3_VV, 1'b1, "D1 vfcvt 族");
    chk_illegal(6'b110000, F3_VV, 1'b1, "D1 vfwadd.vv（未实现）");

    // ---- D2：OPFVF（f3=101）整族 ⇒ 非法 ---------------------------------
    chk_illegal(6'b000000, F3_VF, 1'b1, "D2 vfadd.vf");
    chk_illegal(6'b000010, F3_VF, 1'b1, "D2 vfsub.vf");
    chk_illegal(6'b100111, F3_VF, 1'b1, "D2 vfrsub.vf");
    chk_illegal(6'b000100, F3_VF, 1'b1, "D2 vfmin.vf");
    chk_illegal(6'b000110, F3_VF, 1'b1, "D2 vfmax.vf");
    chk_illegal(6'b001000, F3_VF, 1'b1, "D2 vfsgnj.vf");
    chk_illegal(6'b001001, F3_VF, 1'b1, "D2 vfsgnjn.vf");
    chk_illegal(6'b001010, F3_VF, 1'b1, "D2 vfsgnjx.vf");
    chk_illegal(6'b100100, F3_VF, 1'b1, "D2 vfmul.vf");
    chk_illegal(6'b100000, F3_VF, 1'b1, "D2 vfdiv.vf");
    chk_illegal(6'b100001, F3_VF, 1'b1, "D2 vfrdiv.vf");
    chk_illegal(6'b101100, F3_VF, 1'b1, "D2 vfmacc.vf");
    chk_illegal(6'b101101, F3_VF, 1'b1, "D2 vfnmacc.vf");
    chk_illegal(6'b101110, F3_VF, 1'b1, "D2 vfmsac.vf");
    chk_illegal(6'b101111, F3_VF, 1'b1, "D2 vfnmsac.vf");
    chk_illegal(6'b101000, F3_VF, 1'b1, "D2 vfmadd.vf");
    chk_illegal(6'b101001, F3_VF, 1'b1, "D2 vfnmadd.vf");
    chk_illegal(6'b101010, F3_VF, 1'b1, "D2 vfmsub.vf");
    chk_illegal(6'b101011, F3_VF, 1'b1, "D2 vfnmsub.vf");
    chk_illegal(6'b011000, F3_VF, 1'b0, "D2 vmfeq.vf");
    chk_illegal(6'b011111, F3_VF, 1'b0, "D2 vmfgt.vf");
    chk_illegal(6'b011101, F3_VF, 1'b0, "D2 vmfge.vf");
    // OPFVF 010111：工具链实测 0x5c2550d7（vfmerge.vfm）/ 0x5e05d1d7（vfmv.v.f）
    chk(!dec32(32'h5C25_50D7).legal, "D2 vfmerge.vfm 非法");
    chk(!dec32(32'h5E05_D1D7).legal, "D2 vfmv.v.f 非法");

    // ---- D3：负向（保留/未定义编码）-------------------------------------
    chk(!dec32(enc(6'b100001, 1'b1, 5'd2, 5'd3, F3_VV, 5'd1)).legal,
        "D3 .vv funct6=100001 未定义");
    chk(!dec32(enc(6'b100010, 1'b1, 5'd2, 5'd3, F3_VV, 5'd1)).legal,
        "D3 .vv funct6=100010 未定义");
    // f3=011（OPIVI）里 funct6=100000 现在是 **vsaddu.vi**（FV-09 合法整数形），
    //   不能再当「非法」判据；改用 vssub.vi 的编码（RVV 未定义 .vi 形 ⇒ 保留）。
    chk(!dec32(enc(6'b100011, 1'b1, 5'd2, 5'd3, 3'b011, 5'd1)).legal,
        "D3 f3=011 + funct6=100011（vssub.vi 未定义）非法");
    chk(!dec32(enc(6'b110000, 1'b0, 5'd2, 5'd3, F3_VV, 5'd1)).legal,
        "D3 旧 cmp 编码 110000 非法（正确是 011000）");
    chk(!dec32(enc(6'b111111, 1'b0, 5'd2, 5'd3, 3'b011, 5'd1)).legal,
        "D3 f3=011 未定义 funct6=111111 非法");

    // ---- D4：整数数据类仍合法（本族改动不波及整数向量）------------------
    begin : d4
      dec_info_t d;
      d = dec32(enc(6'b000000, 1'b1, 5'd2, 5'd3, 3'b000, 5'd1));   // vadd.vv
      chk(d.legal && d.fu == FU_VEC && d.is_vec, "D4 vadd.vv 仍合法");
      d = dec32(enc(6'b000000, 1'b1, 5'd2, 5'd3, 3'b100, 5'd1));   // vadd.vx
      chk(d.legal && d.fu == FU_VEC && d.imm[UOP_VEC_VX_BIT], "D4 vadd.vx 仍合法");
      chk_vi(6'b000000, 5'd2, 5'd3, OP_ADD, "D4 vadd.vi");
      chk_vi(6'b010111, 5'd0, 5'd7, OP_MERGE, "D4 vmv.v.i");
    end

    $display("PASS %0d, FAIL %0d", n_pass, n_fail);
    $display("TB decode_vf: checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) $display("RESULT: PASS");
    else             $display("RESULT: FAIL");
    $finish;
  end
endmodule
