// openpif_vec_alu_pkg.sv — 向量整数 ALU 的操作码与逐元素语义（RVV 1.0 P2b 切片 1）
//
// 只放**纯函数**与枚举，不做存储：模块 `openpif_vec_alu.sv` 负责 128 bit 打包/拆包；
// 单元 TB 用它做「第二源」参考（与被测 RTL 走同一条语义函数 vs 独立模型对照）。
//
// 语义（RVV 1.0 §11 整数算术、§12 比较、§4.4 移位量）：
//   - 所有运算按 SEW 取元素、结果截到 SEW；
//   - 有符号运算（SUB/MIN/MAX/SLT/SLE/SGT/SRA）先按 SEW 符号扩展；
//   - 移位量 = vs2 元素的低 log2(SEW) 位（`b & (SEW-1)`）；
//   - 比较类输出 **1 bit/元素**（放在结果的 bit0），由调用方打包成掩码向量。
//
// @spec-ref RVV 1.0 §11/§12/§4.4
// @spec-ref spec/design/microarch/rvv.md 附录 A（P2 执行槽）
package openpif_vec_alu_pkg;

  import openpif_params_pkg::*;
  // vec_alu_op_e 的唯一出处 = openpif_types_pkg（与 UOP_ALU_*/UOP_FP_* 同层）：
  // decode_pkg 在文件序上先于本包解析，无法 import 本包（VCS/Verilator 文本序）。
  import openpif_types_pkg::*;

  // 单寄存器最大元素数（SEW=8）——循环上界，与 VLEN 绑定
  localparam int unsigned VEC_ALU_ELEM_MAX = VLEN / 8;   // 16


  function automatic bit vec_alu_is_cmp(input vec_alu_op_e op);
    // 闭区间：S2 在比较类**之后**追加了 merge/置换枚举（21..28），开放区间会
    // 把它们误判成比较类（实测 tb_vec_top T11-T19 全红的根因）。
    vec_alu_is_cmp = (op >= OP_EQ) && (op <= OP_GTU);
  endfunction

  // 只支持 LMUL=1 的置换类（跨片源需要在飞缓冲，M4 受限；A-5b 同口径）。
  // 调用方（执行槽）对「这些 op && lmul≠m1」报 cause 2。
  function automatic bit vec_alu_is_lmul1_only(input vec_alu_op_e op);
    case (op)
      OP_SLIDEUP, OP_SLIDEDOWN, OP_SLIDE1UP, OP_SLIDE1DOWN,
      OP_GATHER, OP_COMPRESS: vec_alu_is_lmul1_only = 1'b1;
      default: vec_alu_is_lmul1_only = 1'b0;
    endcase
  endfunction

  // SEW 的位宽（3 → 8/16/32/64）；非法编码回落 8（decode 已拦，纯防御）
  function automatic int vec_alu_sew_bits(input logic [2:0] sew);
    vec_alu_sew_bits = 8 << sew;
  endfunction

  // 按 SEW 把 64 bit 当有符号数扩展
  function automatic logic signed [63:0] vec_alu_sext(input logic [63:0] v,
                                                       input logic [2:0]  sew);
    unique case (sew)
      3'd0:    vec_alu_sext = {{56{v[7]}},  v[7:0]};
      3'd1:    vec_alu_sext = {{48{v[15]}}, v[15:0]};
      3'd2:    vec_alu_sext = {{32{v[31]}}, v[31:0]};
      default: vec_alu_sext = v;
    endcase
  endfunction

  // 结果按 SEW 截断（无符号视图）
  function automatic logic [63:0] vec_alu_trunc(input logic [63:0] v,
                                                input logic [2:0]  sew);
    unique case (sew)
      3'd0:    vec_alu_trunc = {56'd0, v[7:0]};
      3'd1:    vec_alu_trunc = {48'd0, v[15:0]};
      3'd2:    vec_alu_trunc = {32'd0, v[31:0]};
      default: vec_alu_trunc = v;
    endcase
  endfunction

  // 移位量：vs2 元素的低 log2(SEW) 位
  // lint: 该函数按规范只看 b 的低 log2(SEW) 位，其余位**有意**不用（RVV 1.0 §4.4）。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [5:0] vec_alu_shamt(input logic [63:0] b,
                                               input logic [2:0]  sew);
    unique case (sew)
      3'd0:    vec_alu_shamt = {3'd0, b[2:0]};
      3'd1:    vec_alu_shamt = {2'd0, b[3:0]};
      3'd2:    vec_alu_shamt = {1'b0, b[4:0]};
      default: vec_alu_shamt = b[5:0];
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 单元素语义：a/b 为**右对齐、未符号扩展**的元素值；返回右对齐结果。
  //   比较类：返回 {63'd0, predicate}（1/0）。
  function automatic logic [63:0] vec_alu_elem(input vec_alu_op_e op,
                                               input logic [2:0]  sew,
                                               input logic [63:0] a,
                                               input logic [63:0] b);
    logic signed [63:0] sa, sb;
    logic [63:0]        ua, ub;
    logic [63:0]        r;
    int                 shb;
    sa = vec_alu_sext(a, sew);
    sb = vec_alu_sext(b, sew);
    ua = vec_alu_trunc(a, sew);
    ub = vec_alu_trunc(b, sew);
    shb = int'(vec_alu_shamt(b, sew));
    unique case (op)
      OP_ADD:  r = ua + ub;
      OP_SUB:  r = ua - ub;
      OP_RSUB: r = ub - ua;
      OP_AND:  r = ua & ub;
      OP_OR:   r = ua | ub;
      OP_XOR:  r = ua ^ ub;
      OP_SLL:  r = vec_alu_trunc(ua << shb, sew);
      OP_SRL:  r = vec_alu_trunc(ua >> shb, sew);
      OP_SRA:  r = $unsigned(sa >>> shb);
      OP_MIN:  r = (sa < sb) ? ua : ub;
      OP_MAX:  r = (sa > sb) ? ua : ub;
      OP_MINU: r = (ua < ub) ? ua : ub;
      OP_MAXU: r = (ua > ub) ? ua : ub;
      OP_EQ:   r = {63'd0, (ua == ub)};
      OP_NE:   r = {63'd0, (ua != ub)};
      OP_LT:   r = {63'd0, (sa <  sb)};
      OP_LTU:  r = {63'd0, (ua <  ub)};
      OP_LE:   r = {63'd0, (sa <= sb)};
      OP_LEU:  r = {63'd0, (ua <= ub)};
      OP_GT:   r = {63'd0, (sa >  sb)};
      OP_GTU:  r = {63'd0, (ua >  ub)};
      default: r = 64'd0;
    endcase
    vec_alu_elem = vec_alu_is_cmp(op) ? {63'd0, r[0]} : vec_alu_trunc(r, sew);
  endfunction

endpackage
