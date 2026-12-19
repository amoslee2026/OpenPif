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


  // 比较/掩码形（结果写目的寄存器的**位**）：谓词类 + vmadc/vmsbc（进位出位）。
  //   闭区间：S2 在比较类**之后**追加了 merge/置换枚举（21..28）与 FV-09 的
  //   32..50，开放区间会把它们误判成比较类。
  function automatic bit vec_alu_is_cmp(input vec_alu_op_e op);
    vec_alu_is_cmp = ((op >= OP_EQ) && (op <= OP_GTU)) ||
                     (op == OP_VMADC) || (op == OP_VMSBC);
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

  // vaadd 的「SEW+1 位有符号和 → 右移 1（带 vxrm 舍入）」**唯一实现**（RVV 1.0 §12.4）。
  //   入参 = SEW+1 位有符号和（两元素符号扩展后相加）；返回 SEW+1 位有符号商，
  //   调用方按 SEW 截断。vaaddu 是无符号路径，**不**复用本函数。
  //
  // ⚠ 每个分支的 `>>>` 被移对象必须整体是**有符号**表达式：写成
  //   `ssum + 65'($unsigned(ssum[1]))` 时加法被上下文判成无符号，`>>>` 退化成
  //   逻辑右移。65 bit 结果再被 `64'(ssh)` 截断时，逻辑右移的第 63 位恰好等于
  //   符号位 ⇒ 当前 RTL 宽度下**不可观测**（L1，2026-12-12；一旦加宽即错）。
  //   故增量先落有符号临时量再移；`tb_vec_alu` 直接在本函数的 65 bit 精度上
  //   与独立模型对拍（旧的 RNE 写法在该检查下必红）。
  function automatic logic signed [64:0] vec_alu_avg_round(input logic signed [64:0] ssum,
                                                            input logic [1:0]  vxrm);
    logic signed [64:0] shq, inc;
    shq = '0;
    inc = '0;
    if (vxrm == 2'b11) begin
      shq = ssum >>> 1;
      vec_alu_avg_round = shq | 65'($unsigned(ssum[0]));        // ROD
    end else begin
      unique case (vxrm)
        2'b00:   vec_alu_avg_round = (ssum + 65'sd1) >>> 1;      // RNU
        2'b01: begin
          // RNE：舍入增量 = 被丢弃半 LSB 之上的那位（bit1），必须是**有符号** 65 bit
          inc = ssum[1] ? 65'sd1 : 65'sd0;
          shq = ssum + inc;
          vec_alu_avg_round = shq >>> 1;                        // RNE
        end
        default: vec_alu_avg_round = ssum >>> 1;                // RDN
      endcase
    end
  endfunction

  // 单元素结果：数据 + 饱和标志。
  //   `sat` 只可能在 vsaddu/vssubu/vaadd(u)/vsmul 上为 1（CSR 侧 sticky 到 vxsat）。
  typedef struct packed {
    logic        sat;
    logic [63:0] y;      // 右对齐结果；比较/掩码形 = {63'd0, predicate}
  } vec_alu_res_t;

  // 单元素语义**唯一出处**：a/b/c 均为右对齐、未符号扩展的元素值。
  //   a   = vs2
  //   b   = vs1（.vv）/ GPR 标量（.vx）/ imm5（.vi）
  //   c   = 旧 vd（vmacc/vnmsac/vmadd/vnmsub 的第三源；其余 op 忽略）
  //   cin = 进位/借位入（vadc/vsbc/vmadc/vmsbc；vm=0 时 = v0[e]，vm=1 时 0）
  //   vxrm= 定点舍入（vaadd/vaaddu/vsmul；00 RNU / 01 RNE / 10 RDN / 11 ROD）
  // 语义（RVV 1.0 §11.2/§11.3/§11.4/§12.3/§12.4/§12.5）：
  //   - 乘：低半 = 模 2^SEW 积；高半按符号组合（h/hu/hsu）；
  //   - 乘加：MAC 族第三源 = 旧 vd（vmadd/vnmsub 的乘积含 vd）；
  //   - 进位链：进/借位在 **SEW 边界**判定（不是 64 bit 边界）；
  //   - 平均/定点：先在 SEW+1 / 2*SEW 宽度上做舍入增量，再算术/逻辑右移，
  //     vsmul 右移 SEW-1 后对 SEW 有符号范围饱和。
  function automatic vec_alu_res_t vec_alu_eval(input vec_alu_op_e op,
                                                input logic [2:0]  sew,
                                                input logic [63:0] a,
                                                input logic [63:0] b,
                                                input logic [63:0] c,
                                                input logic [1:0]  vxrm,
                                                input logic        cin);
    vec_alu_res_t        res;
    logic signed [63:0]  sa, sb;
    logic [63:0]         ua, ub, uc, umax, smax, smin;
    // 65 位中间量：SEW=64 时和/差需要第 65 位；右移 1 后该位不再被读（高半
    //   已并入结果的符号/无符号解释），故对「最高位未用」显式豁免。
    /* verilator lint_off UNUSEDSIGNAL */
    logic [64:0]         usum, ush;
    logic signed [64:0]  ssum, ssh;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [127:0]        uprod;
    logic signed [127:0] sprod, sh, shq;
    logic [63:0]         rv;
    logic                sat;
    int                  sw, dsh;

    sa   = vec_alu_sext(a, sew);
    sb   = vec_alu_sext(b, sew);
    ua   = vec_alu_trunc(a, sew);
    ub   = vec_alu_trunc(b, sew);
    uc   = vec_alu_trunc(c, sew);
    sw   = 8 << sew;                        // SEW bit 数（8/16/32/64）
    dsh  = sw - 1;                          // vsmul 的右移量
    umax = vec_alu_trunc(~64'd0, sew);      // 无符号上界（全 1）
    smax = (64'd1 << (sw - 1)) - 64'd1;     // 有符号上界（右对齐）
    smin = (64'd1 << (sw - 1));             // 有符号下界位型（0x80..）
    sat  = 1'b0;
    rv   = 64'd0;

    unique case (op)
      OP_ADD:  rv = ua + ub;
      OP_SUB:  rv = ua - ub;
      OP_RSUB: rv = ub - ua;
      OP_AND:  rv = ua & ub;
      OP_OR:   rv = ua | ub;
      OP_XOR:  rv = ua ^ ub;
      OP_SLL:  rv = ua << int'(vec_alu_shamt(b, sew));
      OP_SRL:  rv = ua >> int'(vec_alu_shamt(b, sew));
      OP_SRA:  rv = $unsigned(sa >>> int'(vec_alu_shamt(b, sew)));
      OP_MIN:  rv = (sa < sb) ? ua : ub;
      OP_MAX:  rv = (sa > sb) ? ua : ub;
      OP_MINU: rv = (ua < ub) ? ua : ub;
      OP_MAXU: rv = (ua > ub) ? ua : ub;
      OP_EQ:   rv = {63'd0, (ua == ub)};
      OP_NE:   rv = {63'd0, (ua != ub)};
      OP_LT:   rv = {63'd0, (sa <  sb)};
      OP_LTU:  rv = {63'd0, (ua <  ub)};
      OP_LE:   rv = {63'd0, (sa <= sb)};
      OP_LEU:  rv = {63'd0, (ua <= ub)};
      OP_GT:   rv = {63'd0, (sa >  sb)};
      OP_GTU:  rv = {63'd0, (ua >  ub)};
      // ---- 乘 / 乘加（FV-09）---------------------------------------------
      OP_MUL:   rv = ua * ub;                       // 低 SEW 位（模 2^SEW）
      OP_MULHU: begin
        uprod = {64'd0, ua} * {64'd0, ub};          // 2*SEW 无符号积
        rv    = 64'(uprod >> sw);
      end
      OP_MULH: begin
        sprod = $signed({{64{sa[63]}}, sa}) * $signed({{64{sb[63]}}, sb});
        rv    = 64'(sprod >>> sw);
      end
      OP_MULHSU: begin
        sprod = $signed({{64{sa[63]}}, sa}) * $signed({64'd0, ub});
        rv    = 64'(sprod >>> sw);
      end
      // 第三源（c = 旧 vd）的位置：vmacc/vnmsac 累加在**旧 vd** 上（乘积是 vs1×vs2），
      //   vmadd/vnmsub 的乘积**含旧 vd**（vd = vs1×vd + vs2 / −vs1×vd + vs2）。
      OP_MACC:  rv = uc + (ua * ub);
      OP_NMSAC: rv = uc - (ua * ub);
      OP_MADD:  rv = ua + (ub * uc);
      OP_NMSUB: rv = ua - (ub * uc);
      // ---- 饱和 / 定点（FV-09）------------------------------------------
      OP_SADDU: begin
        usum = {1'b0, ua} + {1'b0, ub};
        if (usum > {1'b0, umax}) begin rv = umax; sat = 1'b1; end
        else                     rv = 64'(usum);
      end
      OP_SSUBU: begin
        if (ua < ub) begin rv = 64'd0; sat = 1'b1; end
        else           rv = ua - ub;
      end
      OP_AADD: begin
        // 有符号平均：SEW+1 位有符号和 → 舍入右移 1（舍入语义唯一实现在
        //   vec_alu_avg_round；旧的内联 RNE 写法把加法判成无符号、
        //   >>> 退化成逻辑右移，见该函数上的说明）。
        ssum = $signed({sa[63], sa}) + $signed({sb[63], sb});
        ssh  = vec_alu_avg_round(ssum, vxrm);
        rv   = 64'(ssh);
      end
      OP_AADDU: begin
        usum = {1'b0, ua} + {1'b0, ub};
        if (vxrm == 2'b11) begin
          ush = (usum >> 1) | 65'(usum[0]);                  // ROD
        end else begin
          unique case (vxrm)
            2'b00:   ush = (usum + 65'd1) >> 1;               // RNU
            2'b01:   ush = (usum + 65'(usum[1])) >> 1;        // RNE
            default: ush = usum >> 1;                        // RDN
          endcase
        end
        rv = 64'(ush);
      end
      OP_SMUL: begin
        sprod = $signed({{64{sa[63]}}, sa}) * $signed({{64{sb[63]}}, sb});
        if (vxrm == 2'b11) begin
          // ROD：右移后把「被丢弃位非零」或进 bit0。算术右移先落有符号临时量
          //   （同 OP_AADD 的说明：与无符号操作数同处 OR 会把 >>> 降级）。
          shq = sprod >>> dsh;
          sh  = shq | 128'($unsigned(|(sprod & ((128'sd1 <<< dsh) - 128'sd1))));
        end else begin
          unique case (vxrm)
            2'b00:   sh = (sprod + (128'sd1 <<< (dsh - 1))) >>> dsh;
            2'b01:   sh = (sprod + (128'sd1 <<< (dsh - 1)) - 128'sd1 +
                           ((sprod >>> dsh) & 128'sd1)) >>> dsh;
            default: sh = sprod >>> dsh;
          endcase
        end
        // 饱和到 SEW 有符号范围
        if (sh > ((128'sd1 <<< (sw - 1)) - 128'sd1)) begin
          rv = smax; sat = 1'b1;
        end else if (sh < -(128'sd1 <<< (sw - 1))) begin
          rv = smin; sat = 1'b1;
        end else begin
          rv = 64'(sh);
        end
      end
      // ---- 进位链（FV-09）：进/借位在 SEW 边界 --------------------------
      OP_VADC: begin
        usum = {1'b0, ua} + {1'b0, ub} + 65'(cin);
        rv   = 64'(usum);
      end
      OP_VSBC: begin
        usum = {1'b0, ua} - {1'b0, ub} - 65'(cin);
        rv   = 64'(usum);
      end
      OP_VMADC: begin
        usum = {1'b0, ua} + {1'b0, ub} + 65'(cin);
        rv   = {63'd0, usum[sw]};          // 进位出（SEW 位边界）
      end
      OP_VMSBC: begin
        usum = {1'b0, ua} - {1'b0, ub} - 65'(cin);
        rv   = {63'd0, usum[sw]};          // 借位出（a < b+bin ⇒ 65 位补码最高位 1）
      end
      default: rv = 64'd0;
    endcase

    res.y   = vec_alu_is_cmp(op) ? {63'd0, rv[0]} : vec_alu_trunc(rv, sew);
    res.sat = sat;
    return res;
  endfunction

  // 兼容入口：二源、无进位入、RNU（既有单测/调用点用它）。
  function automatic logic [63:0] vec_alu_elem(input vec_alu_op_e op,
                                               input logic [2:0]  sew,
                                               input logic [63:0] a,
                                               input logic [63:0] b);
    /* verilator lint_off UNUSEDSIGNAL */   // sat 位在本入口刻意不消费
    automatic vec_alu_res_t r = vec_alu_eval(op, sew, a, b, 64'd0, 2'd0, 1'b0);
    /* verilator lint_on UNUSEDSIGNAL */
    vec_alu_elem = r.y;
  endfunction

  // ---- 归约（vred*.vs）：算子选择 = funct6[2:0]（RVV 1.0 编码序） ----------
  //   逐元素折叠 + 与初值 vs1[0] 的最终合并都用它；`vec_red_identity` 给折叠
  //   起始值（无参与元素时，结果必须等于 vs1[0]）。
  function automatic logic [63:0] vec_red_combine(input logic [2:0] sel,
                                                  input logic [2:0] sew,
                                                  input logic [63:0] acc,
                                                  input logic [63:0] val);
    automatic logic [63:0]        ua = vec_alu_trunc(acc, sew);
    automatic logic [63:0]        ub = vec_alu_trunc(val, sew);
    automatic logic signed [63:0] sa = vec_alu_sext(acc, sew);
    automatic logic signed [63:0] sb = vec_alu_sext(val, sew);
    unique case (sel)
      3'd0:    vec_red_combine = vec_alu_trunc(ua + ub, sew);   // vredsum
      3'd1:    vec_red_combine = ua & ub;                       // vredand
      3'd2:    vec_red_combine = ua | ub;                       // vredor
      3'd3:    vec_red_combine = ua ^ ub;                       // vredxor
      3'd4:    vec_red_combine = (ua < ub) ? ua : ub;           // vredminu
      3'd5:    vec_red_combine = (sa < sb) ? ua : ub;           // vredmin
      3'd6:    vec_red_combine = (ua > ub) ? ua : ub;           // vredmaxu
      default: vec_red_combine = (sa > sb) ? ua : ub;           // vredmax
    endcase
  endfunction

  function automatic logic [63:0] vec_red_identity(input logic [2:0] sel,
                                                   input logic [2:0] sew);
    automatic logic [63:0] umax_o = vec_alu_trunc(~64'd0, sew);
    automatic logic [63:0] smax_o = vec_alu_trunc((64'd1 << (vec_alu_sew_bits(sew) - 1)) - 64'd1, sew);
    automatic logic [63:0] smin_o = vec_alu_trunc(64'd1 << (vec_alu_sew_bits(sew) - 1), sew);
    unique case (sel)
      3'd1:    vec_red_identity = umax_o;   // and：全 1
      3'd4:    vec_red_identity = umax_o;   // minu：全 1
      3'd5:    vec_red_identity = smax_o;   // min：最大有符号
      3'd7:    vec_red_identity = smin_o;   // max：最小有符号
      default: vec_red_identity = 64'd0;    // sum/or/xor/maxu
    endcase
  endfunction

endpackage
