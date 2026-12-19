// openpif_vec_alu.sv — 向量整数 ALU（单 128 bit 寄存器，1 元素组/拍）
//
// 形态（`spec/design/microarch/rvv.md` 附录 A、`rvv_p2_wiring` 的 P2b 切片 1）：
//   - **纯组合**：调用方给 `a/b/c`（已是本拍元素组的两/三路源）与 `sew/op`，本拍出 `y`；
//     拍序（每拍一个 128 bit 片、LMUL 组逐片推进）由向量顶层的序列器负责，不在本模块
//     做状态（与 `openpif_alu` 的“按 lane 出结果”同哲学）。
//   - 元素语义**唯一出处**是 `openpif_vec_alu_pkg::vec_alu_eval`（RTL 只做打包/拆包），
//     避免“RTL 一份、TB 一份”两套符号/移位规则。
//   - 比较/掩码类（含 FV-09 的 vmadc/vmsbc）：`y=0`、`o_mask_vld=1`，元素的 1/0
//     放在 `o_mask[e]`（掩码类指令据此写目的寄存器的位）。
//   - FV-09 追加端口：`c`（vmacc 族第三源 = 旧 vd）、`vxrm`（定点舍入）、
//     `i_cin[15:0]`（vadc 族逐元素进位/借位入）、`o_sat[15:0]`（饱和，CSR vxsat）。
//
// 不做（后续切片）：除法/取余（VDIV/VREM）、加宽/窄化、归约（vu_exec 的归约
// 状态机）、置换（vec_top）。
//
// @spec-ref RVV 1.0 §11（整数算术）、§12（比较/进位/饱和/定点）、§4.4（移位量）
// @spec-ref spec/design/microarch/fpu_vector.md §5.2（vec_alu 单元分配）
// @spec-ref spec/design/mas_vector.md §6/§7（as-built 覆盖与易错口径）
// @spec-ref spec/design/microarch/rvv.md 附录 A
module openpif_vec_alu
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;    // vec_alu_op_e（Verilator 不透传包内 import）
  import openpif_vec_alu_pkg::*;
(
    input  vec_alu_op_e     op,
    input  logic [2:0]      sew,     // vsew（0..3，decode/vtype 已保证合法）
    input  logic [VLEN-1:0] a,       // vs2（元素右对齐）
    input  logic [VLEN-1:0] b,       // vs1 / 标量（vx 已展开）
    input  logic [VLEN-1:0] c,       // 旧 vd（vmacc/vnmsac/vmadd/vnmsub 第三源）
    input  logic [1:0]      vxrm,    // 定点舍入（vaadd/vaaddu/vsmul）
    input  logic [15:0]     i_cin,   // 逐元素进位/借位入（vadc/vsbc/vmadc/vmsbc）
    output logic [VLEN-1:0] y,       // 数据类结果（比较/掩码类恒 0）
    output logic [VLEN-1:0] o_mask,  // bit[e] = 第 e 个元素的谓词/进位出
    output logic            o_mask_vld,
    output logic [15:0]     o_sat    // 逐元素饱和（vsaddu/vssubu/vaadd(u)/vsmul）
);

  logic [63:0] ra;
  vec_alu_res_t rr;

  always_comb begin
    y          = '0;
    o_mask     = '0;
    o_mask_vld = vec_alu_is_cmp(op);
    o_sat      = '0;
    unique case (sew)
      3'd0: begin
        for (int e = 0; e < 16; e++) begin
          rr = vec_alu_eval(op, sew, {56'd0, a[e*8 +: 8]}, {56'd0, b[e*8 +: 8]},
                            {56'd0, c[e*8 +: 8]}, vxrm, i_cin[e]);
          ra = rr.y;
          o_sat[e] = rr.sat;
          if (o_mask_vld) o_mask[e] = ra[0];
          else            y[e*8 +: 8] = ra[7:0];
        end
      end
      3'd1: begin
        for (int e = 0; e < 8; e++) begin
          rr = vec_alu_eval(op, sew, {48'd0, a[e*16 +: 16]}, {48'd0, b[e*16 +: 16]},
                            {48'd0, c[e*16 +: 16]}, vxrm, i_cin[e]);
          ra = rr.y;
          o_sat[e] = rr.sat;
          if (o_mask_vld) o_mask[e] = ra[0];
          else            y[e*16 +: 16] = ra[15:0];
        end
      end
      3'd2: begin
        for (int e = 0; e < 4; e++) begin
          rr = vec_alu_eval(op, sew, {32'd0, a[e*32 +: 32]}, {32'd0, b[e*32 +: 32]},
                            {32'd0, c[e*32 +: 32]}, vxrm, i_cin[e]);
          ra = rr.y;
          o_sat[e] = rr.sat;
          if (o_mask_vld) o_mask[e] = ra[0];
          else            y[e*32 +: 32] = ra[31:0];
        end
      end
      default: begin
        for (int e = 0; e < 2; e++) begin
          rr = vec_alu_eval(op, sew, a[e*64 +: 64], b[e*64 +: 64],
                            c[e*64 +: 64], vxrm, i_cin[e]);
          ra = rr.y;
          o_sat[e] = rr.sat;
          if (o_mask_vld) o_mask[e] = ra[0];
          else            y[e*64 +: 64] = ra[63:0];
        end
      end
    endcase
  end

`ifndef SYNTHESIS
  // 结构不变量：比较类不产生数据、数据类不产生掩码
  always_comb begin
    if (o_mask_vld && (y != '0))
      $error("vec_alu: compare must not drive data output");
    if (!o_mask_vld && (o_mask != '0))
      $error("vec_alu: data op must not drive mask output");
  end
`endif

endmodule
