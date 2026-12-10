// openpif_vec_defs_pkg.sv — RVV 1.0 参数派生 + vtype/vl 纯组合函数（P1 切片）
//
// 职责（**唯一真相源**：其它 RTL 不得再写字面量 128/64/16 或 SEW/LMUL 表）：
//   1) 由 `openpif_params_pkg` 的 VLEN/ELEN 派生向量参数（VLENB、vl 宽度、vstart 掩码）；
//   2) RVV 1.0 §6.2 的 vtype 位域：解析（含 vill 判定）、编码回读视图、VLMAX 派生；
//   3) RVV 1.0 §6.3 的 vl 选择三条规则（含 AVL=VLMAX 的调用约定）；
//   4) 7 条非特权向量 CSR 的地址常量。
//
// 语义来源（逐条取证，勿凭记忆改）：
//   - 本仓 golden = `models/iss/internal/cpu/vstate.go::ParseVType/VLMAX` 与
//     `models/iss/internal/cpu/exec_rvv_vset.go::selectVL`（m5_rvv 的 expected 由它生成）。
//     ⇒ vill 判据 = 「vtype 值 bit63 或 bit[62:8] 任一非 0」或「vsew>3 / vlmul=4 /
//     VLMAX==0」；分数 LMUL（mf2/mf4/mf8）**合法**（只要 VLMAX≠0）——这一点与
//     `fpu_vector.md` 的 U-4 草案（不做分数 LMUL）不同，以 golden 为准。
//   - vtype 位序：bit[2:0]=vlmul、bit[5:3]=vsew、bit6=vta、bit7=vma、bit XLEN-1=vill；
//     bits[62:8] 保留，读 0（RVV 1.0 §6.2）。
//   - LMUL 编码是 **ratified 1.0**：000/001/010/011 = 1/2/4/8，100 保留，
//     101/110/111 = 1/8、1/4、1/2。
//   - 指令编码分类（哪条是 vsetvli/vsetvl/vsetivli）**不在这里**：它是译码职责，
//     单一出处 = `openpif_decode_pkg::dec_vset_kind / dec_vec_space`。
//
// @spec-ref spec/ip/isa.md §2.6（RVV 1.0）
// @spec-ref spec/design/microarch/rvv.md §1–§3
package openpif_vec_defs_pkg;

  import openpif_params_pkg::*;

  // ---------------------------------------------------------------------------
  // 参数派生
  // ---------------------------------------------------------------------------
  localparam int unsigned VEC_VLEN   = VLEN;            // 128 bit
  localparam int unsigned VEC_ELEN   = ELEN;            // 64 bit
  localparam int unsigned VEC_VLENB  = VLEN / 8;        // 16 B（vlenb CSR 值）
  // VLMAX 上界 = (VLEN/SEW_min) * LMUL_max = (128/8)*8 = 128 ⇒ vl 8 bit 够
  localparam int unsigned VEC_VL_W   = 8;
  localparam int unsigned VEC_VLMAX_W = 9;              // 派生中间量（≤128）
  // vstart 是组内元素索引；VLEN=128 时取值 0..127 ⇒ 7 bit（与 golden 掩码 0x7f 同口径）
  localparam int unsigned VEC_VSTART_W = 7;
  localparam logic [VEC_VSTART_W-1:0] VEC_VSTART_MASK = '1;

  // 分数 LMUL 支持开关：**必须为 1** 才与 golden 一致（见文件头）。
  // 置 0 只会让 mf2/mf4/mf8 整体判 vill（保留参数位以便将来按 profile 裁剪）。
  localparam bit VEC_LMUL_FRAC = 1'b1;

  // ---------------------------------------------------------------------------
  // 向量 CSR 地址（RVV 1.0 §6.2 / §11；全部为用户级 WARL/RO）
  // ---------------------------------------------------------------------------
  localparam logic [11:0] VEC_CSR_VSTART = 12'h008;
  localparam logic [11:0] VEC_CSR_VXSAT  = 12'h009;
  localparam logic [11:0] VEC_CSR_VXRM   = 12'h00A;
  localparam logic [11:0] VEC_CSR_VCSR   = 12'h00F;
  localparam logic [11:0] VEC_CSR_VL     = 12'hC20;
  localparam logic [11:0] VEC_CSR_VTYPE  = 12'hC21;
  localparam logic [11:0] VEC_CSR_VLENB  = 12'hC22;

  // ---------------------------------------------------------------------------
  // vtype 解析视图
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic       vill;    // 非法配置：置位后任何向量指令都是非法指令
    logic       vma;     // 掩码关闭元素 1=undisturbed
    logic       vta;     // 尾部元素 1=undisturbed
    logic [2:0] vsew;    // 0/1/2/3 = 8/16/32/64；4..7 保留
    logic [2:0] vlmul;   // ratified 编码（见文件头）
  } vec_vtype_t;          // 9 bit = {vill,vma,vta,vsew,vlmul}

  localparam vec_vtype_t VEC_VTYPE_RESET = 9'b0_0_0_000_000;  // e8,m1,不置 vill（golden 口径）

  // SEW 位数（vsew 4..7 → 0 = 保留）
  function automatic logic [6:0] vec_sew_bits(input logic [2:0] vsew);
    case (vsew)
      3'd0:    vec_sew_bits = 7'd8;
      3'd1:    vec_sew_bits = 7'd16;
      3'd2:    vec_sew_bits = 7'd32;
      3'd3:    vec_sew_bits = 7'd64;
      default: vec_sew_bits = 7'd0;
    endcase
  endfunction

  // LMUL 分子（ratified 编码：0/1/2/3 = 1/2/4/8；5/6/7 = 1/8、1/4、1/2；4 保留）
  // 只用于「保留编码」判定与分数 LMUL 门控；VLMAX 用移位实现（见 vec_vlmax）。
  function automatic logic [3:0] vec_lmul_num(input logic [2:0] vlmul);
    case (vlmul)
      3'd0:    vec_lmul_num = 4'd1;
      3'd1:    vec_lmul_num = 4'd2;
      3'd2:    vec_lmul_num = 4'd4;
      3'd3:    vec_lmul_num = 4'd8;
      3'd5:    vec_lmul_num = 4'd1;   // mf8
      3'd6:    vec_lmul_num = 4'd1;   // mf4
      3'd7:    vec_lmul_num = 4'd1;   // mf2
      default: vec_lmul_num = 4'd0;   // 3'd4 = 保留
    endcase
  endfunction

  // 单寄存器元素数 = VLEN/SEW（log2 移位，避免除法；SEW 保留编码 → 0）
  function automatic logic [7:0] vec_elems_per_reg(input logic [2:0] vsew);
    vec_elems_per_reg = 8'(VEC_VLEN >> (vsew + 3'd3));
  endfunction

  // VLMAX = VLEN/SEW × LMUL（正 LMUL 左移、分数 LMUL 右移；保留编码/SEW 保留 → 0）
  // 宽度：VLEN/SEW ≤ 16、LMUL ≤ 8 ⇒ 结果 ≤ 128，正好落在 VEC_VLMAX_W=9 bit 内。
  function automatic logic [VEC_VLMAX_W-1:0] vec_vlmax(input logic [2:0] vsew,
                                                        input logic [2:0] vlmul);
    logic [VEC_VLMAX_W-1:0] base;
    base = VEC_VLMAX_W'(vec_elems_per_reg(vsew));
    case (vlmul)
      3'd0:    vec_vlmax = base;                              // m1
      3'd1:    vec_vlmax = VEC_VLMAX_W'(base << 1);           // m2
      3'd2:    vec_vlmax = VEC_VLMAX_W'(base << 2);           // m4
      3'd3:    vec_vlmax = VEC_VLMAX_W'(base << 3);           // m8
      3'd5:    vec_vlmax = base >> 3;                         // mf8
      3'd6:    vec_vlmax = base >> 2;                         // mf4
      3'd7:    vec_vlmax = base >> 1;                         // mf2
      default: vec_vlmax = '0;                                // 3'd4 = 保留
    endcase
  endfunction

  // 字段合法性（不含 vill 位与前缀保留位；那两项在 vec_vtype_parse 判）：
  //   vsew ≤ 3 且 SEW ≤ ELEN；vlmul ≠ 4；分数 LMUL 受 VEC_LMUL_FRAC 门控；VLMAX ≠ 0。
  function automatic logic vec_vtype_fields_ok(input logic [2:0] vsew,
                                               input logic [2:0] vlmul);
    logic [6:0] sew;
    sew = vec_sew_bits(vsew);
    vec_vtype_fields_ok = (sew != 7'd0) &&
                          (sew <= 7'(VEC_ELEN)) &&
                          (vec_lmul_num(vlmul) != 4'd0) &&
                          (VEC_LMUL_FRAC || (vlmul[2] == 1'b0)) &&
                          (vec_vlmax(vsew, vlmul) != '0);
  endfunction

  // 解析一个 vtype **值**（vsetvli 的 11 bit vtypei 零扩展到 64 bit、vsetivli 的
  // 10 bit vtypei 零扩展、vsetvl 的 rs2 全 64 bit 都走这里）：
  //   - bit63（vill 位）或 bits[62:8]（保留位）任一非 0 → vill；
  //   - 字段非法或 VLMAX==0 → vill（分数 LMUL 在 VLMAX==0 时同样 vill）。
  function automatic vec_vtype_t vec_vtype_parse(input logic [63:0] vtype_val);
    vec_vtype_t vt;
    // 注意位序：vtype 的 bit[7:0] = {vma,vta,vsew,vlmul}，bit8..62 保留、bit63 = vill。
    vt.vill  = (|vtype_val[63:8]);            // vill 位或任一保留位非 0
    vt.vma   = vtype_val[7];
    vt.vta   = vtype_val[6];
    vt.vsew  = vtype_val[5:3];
    vt.vlmul = vtype_val[2:0];
    if (!vec_vtype_fields_ok(vt.vsew, vt.vlmul))
      vt = '{vill: 1'b1, vma: 1'b0, vta: 1'b0, vsew: 3'd0, vlmul: 3'd0};
    return vt;
  endfunction

  // 编码回 vtype CSR 的 64 bit 读视图：vill 在 bit63，bits[62:9] 读 0。
  function automatic logic [63:0] vec_vtype_encode(input vec_vtype_t vt);
    vec_vtype_encode = {vt.vill, 55'd0, vt.vma, vt.vta, vt.vsew, vt.vlmul};
  endfunction

  // ---------------------------------------------------------------------------
  // vl 选择（RVV 1.0 §6.3；与 golden `selectVL` 逐值一致）
  //   VLMAX == 0                     → 0
  //   AVL ≤ VLMAX                    → AVL
  //   VLMAX < AVL < 2*VLMAX          → ceil(AVL/2)
  //   AVL ≥ 2*VLMAX                  → VLMAX
  // 调用约定：rs1=x0 的 AVL=VLMAX **由调用方**先取 VLMAX 再送进来（golden 同口径）。
  // ---------------------------------------------------------------------------
  function automatic logic [VEC_VL_W-1:0] vec_vl_select(input logic [63:0]       avl,
                                                          input logic [VEC_VLMAX_W-1:0] vlmax);
    logic [64:0] vlmax_ext;
    vlmax_ext = {56'd0, vlmax};
    if (vlmax_ext == 65'd0)
      vec_vl_select = '0;
    else if ({1'b0, avl} <= vlmax_ext)
      vec_vl_select = avl[VEC_VL_W-1:0];
    else if ({1'b0, avl} < (vlmax_ext << 1))
      vec_vl_select = VEC_VL_W'((avl + 64'd1) >> 1);
    else
      vec_vl_select = VEC_VL_W'(vlmax);
  endfunction

  // vstart / vl 的 WARL 截断：vstart 只留 VLEN-1 的索引位；vl 不得超过 VLMAX。
  function automatic logic [VEC_VSTART_W-1:0] vec_vstart_clip(input logic [VEC_VSTART_W-1:0] v);
    vec_vstart_clip = v & VEC_VSTART_MASK;
  endfunction

  function automatic logic [VEC_VL_W-1:0] vec_vl_clip(input logic [VEC_VL_W-1:0]      vl,
                                                        input logic [VEC_VLMAX_W-1:0] vlmax);
    vec_vl_clip = ({1'd0, vl} > vlmax) ? VEC_VL_W'(vlmax) : vl;
  endfunction

endpackage
