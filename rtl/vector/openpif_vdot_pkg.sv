// openpif_vdot_pkg.sv — CustVdot（`vmaqa*`）的操作码与逐元素语义（G2a）
//
// 编码取证（**工具链实测，非手推**；`riscv64-unknown-elf-as -march=rv64gcv_xtheadvdot`）：
//   opcode = 0x0b（CUSTOM-0）、funct3 = 110、bit25 = vm（0 = 掩码）
//   funct6 = insn[31:26]：
//     100000 vmaqa.vv    100010 vmaqau.vv   100100 vmaqasu.vv
//     100001 vmaqa.vx    100011 vmaqau.vx   100101 vmaqasu.vx   100111 vmaqaus.vx
//   （`vmaqaus.vv` **不存在** —— 工具链拒绝该助记符；14 条 = vv 3×2 + vx 4×2）
//   实测编码样例：vmaqa.vv = 0x8231608b / vmaqa.vv(v0.t) = 0x8031608b /
//                 vmaqau.vx = 0x8e25608b / vmaqaus.vx(v0.t) = 0x9c25608b
//   funct3=111 是 int4 组（`th.vpmaqa*`/`vpwadd*`），不属本 ticket 的 14 条。
//
// 语义（**以厂商 QEMU V2.8.1 为 golden**，`target/riscv/vector_helper.c`
//   `do_vext_vv_x`/`do_vext_vx_x` + `trans_rvv.c.inc` `opivv_x_check`）：
//   - **vtype 必须 SEW=e32**，LMUL ∈ {mf2,m1,m2,m4,m8}；否则非法（cause 2）。
//   - 操作数是 **8 bit 元素**（固定，不随 SEW 变化）：每个 32 bit 目的 lane i 汇总
//     源元素 `4i..4i+3`：`vd[i] += Σ_j (vs1[4i+j] op vs2[4i+j])`。
//   - `.vx` 的标量是**32 bit 打包的 4 个 8 bit 元素**：源元素 j 用 GPR 的 byte j
//     （QEMU `(s1 >> (j*8)) & 0xff`），不是单字节广播。
//   - 掩码位按**源元素号**取：`v0[4i+j]`；vm=0 时只跳过该乘积，目的 lane 仍写回。
//   - `i >= vl` 的目的 lane 不写（tail undisturbed）；`vstart` 必须为 0（运算类）。
//   - 累加为 **S32 环绕**（无饱和；`vpmaqa` 才是 int4 组）。
//
// 变体符号（操作数顺序 = 汇编顺序：.vv 先 vs1 后 vs2；.vx 先标量后向量）：
//   vmaqa signed×signed、vmaqau unsigned×unsigned、vmaqasu signed×unsigned、
//   vmaqaus unsigned×signed（只有 .vx）。
//
// @spec-ref spec/ip/isa.md §2.16（CustVdot）
// @spec-ref plan/ongoing/isa-gaps.md G2
package openpif_vdot_pkg;

  import openpif_params_pkg::*;

  typedef enum logic [2:0] {
    VDOT_SS = 3'd0,   // vmaqa：signed × signed
    VDOT_UU = 3'd1,   // vmaqau：unsigned × unsigned
    VDOT_SU = 3'd2,   // vmaqasu：signed × unsigned
    VDOT_US = 3'd3    // vmaqaus：unsigned × signed
  } vdot_op_e;

  // funct6 → 操作（含 .vv/.vx 区分：bit0 = vx）
  typedef struct packed {
    logic      valid;
    logic      vx;        // 1 = .vx（标量在 rs1 域）
    vdot_op_e  op;
  } vdot_dec_t;

  function automatic vdot_dec_t vdot_decode(input logic [5:0] funct6);
    vdot_dec_t d;
    d = '{valid: 1'b1, vx: funct6[0], op: VDOT_SS};
    unique case (funct6)
      6'b100000: d.op = VDOT_SS;
      6'b100010: d.op = VDOT_UU;
      6'b100100: d.op = VDOT_SU;
      6'b100001: d.op = VDOT_SS;
      6'b100011: d.op = VDOT_UU;
      6'b100101: d.op = VDOT_SU;
      6'b100111: d.op = VDOT_US;
      default:   d = '{valid: 1'b0, vx: 1'b0, op: VDOT_SS};
    endcase
    return d;
  endfunction

  // vtype 合法性（QEMU `opivv_x_check`/`opivx_x_check`）：SEW = e32 且
  // LMUL ∈ {mf2,m1,m2,m4,m8}（ratified 编码 111/000/001/010/011）。
  // 保留编码 100 与 mf4/mf8 对 vdot 都是保留用法 ⇒ 非法。
  function automatic logic vdot_vtype_ok(input logic [2:0] sew, input logic [2:0] lmul);
    if (sew != 3'd2) return 1'b0;
    unique case (lmul)
      3'd7, 3'd0, 3'd1, 3'd2, 3'd3: return 1'b1;   // mf2, m1, m2, m4, m8
      default:                       return 1'b0;
    endcase
  endfunction

  // 单元素乘（8 bit 元素，按变体做符号语义），返回**18 bit** 有符号积。
  // 符号扩展只在这里定义一次；任何调用方不得再做截断/扩展。
  // 2026-12-08：原为 64 bit 返回值 —— 8x8 有符号积 ≤ 2^15，9x9 中间量足够；
  //   收窄后求和树入口不再是 64 位操作数（vec_top S2a 段 400 ps 的收尾项）。
  function automatic logic signed [17:0] vdot_mul(input vdot_op_e op,
                                                  input logic [7:0] a,
                                                  input logic [7:0] b);
    logic signed [8:0] sa, sb;
    logic [8:0] ua, ub;
    sa = {a[7], a};
    sb = {b[7], b};
    ua = {1'b0, a};
    ub = {1'b0, b};
    unique case (op)
      VDOT_SS: vdot_mul = 18'(sa * sb);
      VDOT_UU: vdot_mul = 18'($signed(ua) * $signed(ub));
      VDOT_SU: vdot_mul = 18'(sa * $signed(ub));
      default: vdot_mul = 18'($signed(ua) * sb);   // VDOT_US
    endcase
  endfunction

endpackage
