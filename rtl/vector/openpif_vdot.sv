// openpif_vdot.sv — CustVdot 点积累加单元（G2：算术核，`op_out = vd`）
//
// 形态：**纯组合**，一个 128 bit 片内完成
//   `acc[31:0][i] += Σ_{j=0..3} (a[i*4+j] op b[i*4+j])`
//   操作数是固定 8 bit 元素（CustVdot 的 int8 组；SEW 合法性由上层按 e32 判）。
//   `.vx` 时 a = 32 bit 标量的 **byte j**（打包标量，不是广播），b = vs2；
//   `.vv` 时 a = vs1、b = vs2。符号语义唯一出处 = `openpif_vdot_pkg::vdot_mul`。
//   掩码位按源元素号：`v0[i*4+j]`，只跳过该乘积，lane 仍写回。
//   `lane_en[i]` = 本片第 i 个目的 lane 在 vl 内（调用方按 `slice*4+i < vl` 给）；
//   不在窗口内的 lane 保持 `acc_in`（tail undisturbed，不写由调用方掩码保证）。
//   LMUL 组的多片推进由 `openpif_vec_top` 逐片发起。
//
// **不做的**：饱和（S32 环绕）、e16/e8 变宽（操作数恒 8 bit）、元素级异常、
//   `vstart≠0`（运算类要求 0，由 vu_exec 判）、int4 组（`vpmaqa`，f3=111）。
//
// @spec-ref spec/ip/isa.md §2.16
// @spec-ref plan/ongoing/isa-gaps.md G2
module openpif_vdot
  import openpif_params_pkg::*;
  import openpif_vdot_pkg::*;
(
    input  vdot_op_e        op,
    input  logic [127:0]    vs1,      // .vv：被乘向量一（4 B/lane）
    input  logic [127:0]    vs2,      // 向量二（4 B/lane）
    input  logic            vx,       // 1 = .vx：a 取 scalar 的打包字节
    input  logic [31:0]     scalar,   // .vx 的 32 bit 打包标量（byte j 给源元素 j）
    input  logic            vm,       // 1 = 不掩码
    input  logic [127:0]    v0,       // 掩码位（bit e = 源元素 e；本片 16 bit 有效）
    input  logic [3:0]      lane_en,  // 本片目的 lane 是否在 vl 内
    input  logic [127:0]    acc_in,   // 4 × S32 累加器（vd 旧值）
    input  logic            ena,      // 1 = 本拍 op 确为 vdot（调用方 op 分类）
    output logic [127:0]    acc_out,
    // 2026-12-08：**纯点积和**（4 x 34 bit，每 lane 一项），并按两级树拆成两个
    //   部分和（dot_a_o = p0+p1、dot_b_o = p2+p3）：末级加法交给调用方的下一拍
    //   （vec_top S2b）。acc_out 里那一级加法正是 400 ps 下 S2a 段的尾巴
    //   （实测 rd data -> acc_out 0.324）；acc_out 保留给单元 TB。
    output logic [135:0]    dot_o,
    output logic [135:0]    dot_a_o,   // p0 + p1
    output logic [135:0]    dot_b_o
);

  // 2026-12-08：乘积和改成**平衡树 + 窄位宽**。
  //   原式 `sum = sum + vdot_mul(...)` 在 64 bit 上串了 4 级加法（+ 1 级 acc 加），
  //   实测 `rd data → acc_out` 0.324（vu_exec 400 ps 的 S2a 阶段就卡在这里）。
  //   8 bit 元素的积 ≤ 2^15（带符号 16 bit），4 项和 ≤ 2^17 ⇒ 34 bit 足够；
  //   两项一组相加（(p0+p1)+(p2+p3)）少两级 64 bit 加法，面积同时下降。
  always_comb begin
    acc_out = acc_in;
    dot_o   = '0;
    dot_a_o = '0;
    dot_b_o = '0;
    if (ena) begin
      for (int lane = 0; lane < 4; lane++) begin
        automatic logic signed [33:0] p0, p1, p2, p3;
        automatic logic signed [33:0] sum;
        automatic logic [7:0] aa0, aa1, aa2, aa3;
        // 掩码关断**操作数**（0 × b = 0）而不是乘积：乘后不再有 34 bit 的 mux，
        //   求和树入口少一级（2026-12-08，S2a 收尾）。
        automatic logic m0, m1, m2, m3;
        m0 = vm || v0[lane*4 + 0];
        m1 = vm || v0[lane*4 + 1];
        m2 = vm || v0[lane*4 + 2];
        m3 = vm || v0[lane*4 + 3];
        aa0 = (vx ? scalar[(lane*4+0)*8 +: 8] : vs1[(lane*4+0)*8 +: 8]) & {8{m0}};
        aa1 = (vx ? scalar[(lane*4+1)*8 +: 8] : vs1[(lane*4+1)*8 +: 8]) & {8{m1}};
        aa2 = (vx ? scalar[(lane*4+2)*8 +: 8] : vs1[(lane*4+2)*8 +: 8]) & {8{m2}};
        aa3 = (vx ? scalar[(lane*4+3)*8 +: 8] : vs1[(lane*4+3)*8 +: 8]) & {8{m3}};
        p0 = 34'(vdot_mul(op, aa0, vs2[(lane*4+0)*8 +: 8] & {8{m0}}));
        p1 = 34'(vdot_mul(op, aa1, vs2[(lane*4+1)*8 +: 8] & {8{m1}}));
        p2 = 34'(vdot_mul(op, aa2, vs2[(lane*4+2)*8 +: 8] & {8{m2}}));
        p3 = 34'(vdot_mul(op, aa3, vs2[(lane*4+3)*8 +: 8] & {8{m3}}));
        dot_a_o[lane*34 +: 34] = 34'(p0 + p1);
        dot_b_o[lane*34 +: 34] = 34'(p2 + p3);
        sum = (p0 + p1) + (p2 + p3);
        dot_o[lane*34 +: 34] = 34'(sum);
        // S32 环绕累加（无饱和）
        if (lane_en[lane])
          acc_out[lane*32 +: 32] = 32'(acc_in[lane*32 +: 32] + 34'(sum));
      end
    end
  end

endmodule

