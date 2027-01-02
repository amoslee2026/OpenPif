// tb_vdot_dec.sv — XTheadVdot 14 条译码判据（G2a）
//
// 判据：
//   D1 14 条编码（**工具链实测**）都满足 `xth_is_vdot()`，且 `dec32().legal==0`
//      （`ENABLE_RVV=0`/`VEC_EXEC_READY=0` ⇒ 必须非法，不得静默 NOP）；
//   D2 形状近邻**不得**误判：opcode/funct3/funct6 任一处不符 ⇒ `xth_is_vdot()==0`；
//   D3 既有 `th.sync` 四条（0x0180_000b…）不被 vdot 吞掉（同 opcode 0x0b）。
//
// 编码表（`riscv64-unknown-elf-as -march=rv64gcv_xtheadvdot` 实测）：
//   0x8231608b vmaqa.vv     0x8031608b vmaqa.vv(v0.t)
//   0x8a31608b vmaqau.vv    0x8831608b vmaqau.vv(v0.t)
//   0x9231608b vmaqasu.vv   0x9031608b vmaqasu.vv(v0.t)
//   0x8625608b vmaqa.vx     0x8425608b vmaqa.vx(v0.t)
//   0x8e25608b vmaqau.vx    0x8c25608b vmaqau.vx(v0.t)
//   0x9625608b vmaqasu.vx   0x9425608b vmaqasu.vx(v0.t)
//   0x9e25608b vmaqaus.vx   0x9c25608b vmaqaus.vx(v0.t)
`timescale 1ns/1ps

module tb_vdot_dec;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  logic [31:0] enc [0:13];
  dec_info_t   d;

  initial begin
    enc[0]  = 32'h8231_608b; enc[1]  = 32'h8031_608b;   // vmaqa.vv / .t
    enc[2]  = 32'h8a31_608b; enc[3]  = 32'h8831_608b;   // vmaqau.vv / .t
    enc[4]  = 32'h9231_608b; enc[5]  = 32'h9031_608b;   // vmaqasu.vv / .t
    enc[6]  = 32'h8625_608b; enc[7]  = 32'h8425_608b;   // vmaqa.vx / .t
    enc[8]  = 32'h8e25_608b; enc[9]  = 32'h8c25_608b;   // vmaqau.vx / .t
    enc[10] = 32'h9625_608b; enc[11] = 32'h9425_608b;   // vmaqasu.vx / .t
    enc[12] = 32'h9e25_608b; enc[13] = 32'h9c25_608b;   // vmaqaus.vx / .t

    // D1：14 条都识别；合法性跟随构建口径（D-RVV-03 → 用户决策 1-02）
    //   `ENABLE_RVV=1`（默认） ⇒ 这些编码走向量路径、合法；
    //   `-DOPENPIF_RVV_DIS`   ⇒ 必须非法（不得静默 NOP）。两端都钉。
    for (int i = 0; i < 14; i++) begin
      chk(xth_is_vdot(enc[i]) == 1'b1, $sformatf("D1 enc[%0d]=%08h 未被识别", i, enc[i]));
      d = dec32(enc[i]);
      chk(d.legal == (ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY),
          $sformatf("D1 enc[%0d]=%08h legal 必须跟随 ENABLE_RVV/RVV_VEC_PORT", i, enc[i]));
    end

    // D1b：合法构建下逐条核对**译码字段**（精确匹配，不只识别形状）：
    //   vd→imm[16:12]、funct6[2:1]→imm[18:17]、vm→imm[10]、vx→imm[11]、
    //   vs2→rs2、vs1/标量→rs3、.vx 的 rs1=编码 rs1（.vv 清 0）、OP_VDOT=29。
    //   非法构建（misa.V=0）不填执行字段，只钉 is_vec=0 / fu=NOP。
    for (int i = 0; i < 14; i++) begin
      automatic logic [31:0] w = enc[i];
      automatic logic [4:0]  e_rd  = w[11:7];
      automatic logic [4:0]  e_rs1 = w[19:15];
      automatic logic [4:0]  e_rs2 = w[24:20];
      automatic logic        e_vx  = w[26];
      d = dec32(w);
      if (d.legal) begin
        chk(d.fu == FU_VEC,           $sformatf("D1b enc[%0d] fu=FU_VEC", i));
        chk(d.is_vec == 1'b1,         $sformatf("D1b enc[%0d] is_vec", i));
        chk(d.has_rd == 1'b0,         $sformatf("D1b enc[%0d] 无 GPR 目的", i));
        chk(d.rs2 == e_rs2,           $sformatf("D1b enc[%0d] vs2=rs2 域", i));
        chk(d.rs3 == e_rs1,           $sformatf("D1b enc[%0d] vs1/标量=rs1 域", i));
        chk(d.rs1 == (e_vx ? e_rs1 : 5'd0),
            $sformatf("D1b enc[%0d] .vx 才把 rs1 当 GPR 源", i));
        chk(d.imm[UOP_VEC_VD_LSB +: 5] == e_rd,
            $sformatf("D1b enc[%0d] vd 打包", i));
        chk(openpif_types_pkg::uop_vec_op6(d.imm) == 6'(OP_VDOT),
            $sformatf("D1b enc[%0d] op=OP_VDOT", i));
        chk(d.imm[UOP_VEC_VM_BIT] == w[25],
            $sformatf("D1b enc[%0d] vm 位", i));
        chk(d.imm[UOP_VEC_VX_BIT] == e_vx,
            $sformatf("D1b enc[%0d] vx 位", i));
        chk(d.imm[UOP_VEC_VDOT_LSB +: 2] == 2'(w[28:27]),
            $sformatf("D1b enc[%0d] 变体=funct6[2:1]", i));
      end else begin
        chk(d.fu == FU_NOP,   $sformatf("D1b enc[%0d] 非法 ⇒ fu=NOP", i));
        chk(d.is_vec == 1'b0, $sformatf("D1b enc[%0d] 非法 ⇒ 不进向量账目", i));
      end
    end

    // D2：近邻负例
    chk(xth_is_vdot(32'h8231_608b) == 1'b1, "D2 控制例（正例）");
    chk(xth_is_vdot(32'h8231_608b & ~32'h0000_7000) == 1'b0, "D2 funct3=000 不符");
    chk(xth_is_vdot(32'h8a31_6087) == 1'b0, "D2 opcode 不符（0x07）");
    chk(xth_is_vdot(32'hfe31_608b) == 1'b0, "D2 funct6 不在表内（111111）");

    // D3：th.sync 四条不被 vdot 吞
    chk(xth_is_vdot(32'h0180_000b) == 1'b0, "D3 sync 不被识别为 vdot");
    chk(xth_is_vdot(32'h01b0_000b) == 1'b0, "D3 sync.is 不被识别为 vdot");

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vdot_dec FAILED"); end
  end

endmodule
