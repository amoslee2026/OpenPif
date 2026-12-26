// openpif_mdu_pkg.sv — MUL/DIV（P4）内部微操作码与派生属性
//
// 职责
//   `rtl/exec/mdu/**` 的唯一操作码来源：RV64M 的 13 条整数乘除指令 + Zbc 的
//   3 条进位无关乘法（clmul/clmulh/clmulr）+ CustMac 的 6 条乘累加 +
//   CustCondMov 的 2 条条件搬移，被压成一个 5-bit 微操作码，供
//   `openpif_mul` / `openpif_div` / `openpif_mdu_top` 共用。译码在 frontend
//   完成（uop 只带 `fu_e = FU_MUL/FU_DIV` + `mdu_op`），本包只在 exec 侧定义
//   「执行期怎么算」。
//
//   2026-11-24（I-129/I-132）加宽 4→5 bit：4 bit 的 0..15 已被 13 条乘除 +
//   3 条 clmul 用满，MAC/CMOV 只能进新值空间 16..23。旧值一个不动。
//
// 关键不变量
//   - 编码纯组合语义，无状态；新增只能追加，不得改已有数值。
//   - `mdu_is_div()` 的划分与 `openpif_mdu_top` 的发射路由一致：MUL 组走
//     3 拍乘法流水，DIV 组走 16 次迭代的串行除法器；clmul 族不是 DIV，与
//     MUL 组共用乘法流水（延迟同为 `MDU_MUL_LAT`）。
//   - `mdu_op_word()` 为 1 表示 *W 变体：操作数按 32 位截取、结果按
//     sext32 收敛（RV64 的 *W 规则）；`mdu_op_signed()` 为 1 表示有符号
//     （DIVW/REMW 属于有符号，DIVUW/REMUW 属于无符号）。
//   - 延迟常量是本 wave 的结构事实（不是估算）：MUL 3 拍、DIV 19 拍，
//     TB 与 budget 都引用这两个值，改结构必须同步改常量、budget 与规格。
//
// @spec-ref spec/design/microarch/backend.md §5.1（延迟表：MUL 落 w4、DIV 落 w4）
// @spec-ref spec/design/microarch/backend.md §5.3（MUL 3 级流水，1/拍吞吐）
// @spec-ref spec/design/microarch/backend.md §5.4（DIV 单条在飞、除零/溢出语义）
// @spec-invariant 乘除都不产生异常（`ex_mul`/`ex_div` 无 exception 输出，
//   backend.md §9 的异常优先级表不含乘除）。
// @agent-caution DIV 依赖 `rtl/gen/Pif_div_seq` 的 16 次迭代（端到端 19 拍）；换成别的
//   配置（CYCLES_PER_OP 变）必须同时改 `MDU_DIV_LAT` 与 budget。

package openpif_mdu_pkg;

  import openpif_params_pkg::*;

  // ---- RV64M 整数乘除微操作 ---------------------------------------------
  typedef enum logic [4:0] {
    MDU_MUL    = 5'd0,   // rd = rs1 * rs2（低 64 位）
    MDU_MULH   = 5'd1,   // rd = (signed(rs1) * signed(rs2))[127:64]
    MDU_MULHSU = 5'd2,   // rd = (signed(rs1) * unsigned(rs2))[127:64]
    MDU_MULHU  = 5'd3,   // rd = (unsigned(rs1) * unsigned(rs2))[127:64]
    MDU_MULW   = 5'd4,   // rd = sext32((rs1[31:0] * rs2[31:0])[31:0])
    MDU_DIV    = 5'd5,   // rd = signed(rs1) / signed(rs2)
    MDU_DIVU   = 5'd6,   // rd = unsigned(rs1) / unsigned(rs2)
    MDU_REM    = 5'd7,   // rd = signed(rs1) % signed(rs2)
    MDU_REMU   = 5'd8,   // rd = unsigned(rs1) % unsigned(rs2)
    MDU_DIVW   = 5'd9,   // rd = sext32(signed(rs1[31:0]) / signed(rs2[31:0]))
    MDU_DIVUW  = 5'd10,  // rd = sext32(unsigned(rs1[31:0]) / unsigned(rs2[31:0]))
    MDU_REMW   = 5'd11,  // rd = sext32(signed(rs1[31:0]) % signed(rs2[31:0]))
    MDU_REMUW  = 5'd12,  // rd = sext32(unsigned(rs1[31:0]) % unsigned(rs2[31:0]))
    // ---- Zbc：进位无关乘法（CLMUL 族）------------------------------------
    // 三者共用同一个 64×64 无进位积 P[127:0]（MUL 延迟类，走乘法流水）：
    MDU_CLMUL  = 5'd13,  // rd = P[63:0]
    MDU_CLMULH = 5'd14,  // rd = P[127:64]
    MDU_CLMULR = 5'd15,  // rd = P[126:63]（中间三分之一，Zbc 定义）
    // ---- CustMac：rd = rd ± (rs1 × rs2)（I-132，isa.md §2.7）-------------
    // 三类宽度口径共用同一条 3 拍乘法流水；`issue_c_i` = rd 旧值（第三读口），
    // 在 M1 与积相加/相减（W/H 口径再 sext32 收敛）。
    //   * d（64 位全宽）：`rd ± P[63:0]`，模 2^64 回绕；
    //   * w：操作数先 sext.w，结果 `sext.w(rd ± M)`；
    //   * h：操作数先 sext.h（再 sext.w），结果 `sext.w(rd ± M)`。
    MDU_MULA   = 5'd16,  // rd = rd + (rs1 × rs2)[63:0]
    MDU_MULS   = 5'd17,  // rd = rd - (rs1 × rs2)[63:0]
    MDU_MULAW  = 5'd18,  // rd = sext.w(rd + sext.w(rs1)×sext.w(rs2))
    MDU_MULSW  = 5'd19,
    MDU_MULAH  = 5'd20,  // rd = sext.w(rd + sext.h(rs1)×sext.h(rs2))
    MDU_MULSH  = 5'd21,
    // ---- CustCondMov：rd = cond ? rs1 : rd_old（I-129，isa.md §2.7）------
    // 走乘法流水的 clmul 旁路（E1 组合选择 → 随 `e1_cl_q` 打拍），不做乘法。
    MDU_CMOVEQZ = 5'd22, // rs2 == 0 时 rd = rs1，否则 rd 不变
    MDU_CMOVNEZ = 5'd23  // rs2 != 0 时 rd = rs1，否则 rd 不变
  } mdu_op_e;

  // ---- 结构常量（延迟表）-------------------------------------------------
  // MAC/CMOV 与 MUL 同延迟：都走同一条 E1/E2/M1 流水（累加数随级打拍、CMOV 的
  // 结果在 E1 算好后随 clmul 通路打拍）。手册写 CMOV 1 拍 / MAC 累加相关 1 拍
  // （否则 4 拍），本核统一 3 拍，属记录在案的实现选择（与「MUL 手册 4 / 本核 3」同类）。
  localparam int MDU_MUL_LAT = 3;   // E1 / E2 / M1 三级流水，1/拍吞吐（发射→写回可见）
  localparam int MDU_DIV_LAT = 36;  // 2 拍 start + 32 次 radix-4 迭代 + 1 拍 WB 打包

  // ---- 派生属性（纯组合，供 mul/div/top 三处共用同一口径）---------------
  function automatic logic mdu_is_div(input mdu_op_e op);
    return (op == MDU_DIV) || (op == MDU_DIVU) || (op == MDU_REM) ||
           (op == MDU_REMU) || (op == MDU_DIVW) || (op == MDU_DIVUW) ||
           (op == MDU_REMW) || (op == MDU_REMUW);
  endfunction

  // 结果取余数（1）还是商（0）。
  function automatic logic mdu_op_is_rem(input mdu_op_e op);
    return (op == MDU_REM) || (op == MDU_REMU) ||
           (op == MDU_REMW) || (op == MDU_REMUW);
  endfunction

  // Zbc 进位无关乘法族：与 MUL 同延迟类、同乘法流水、同 w4 写回口。
  function automatic logic mdu_is_clmul(input mdu_op_e op);
    return (op == MDU_CLMUL) || (op == MDU_CLMULH) || (op == MDU_CLMULR);
  endfunction

  // 唯一消费第三整数源（`issue_c_i`）的一组码是 16..23（MAC 的累加数 / CMOV 的
  // 兜底值）。decode 对它们置 `uop_t.uses_src2`（rename 据此把 `src_preg[2]`
  // 换成 rd 的旧物理号），`core_top` 则以「`src_preg[2] != 0` && fu==FU_MUL」
  // 选通第 7 组 s1 读口 —— 该结构条件与该集合等价（普通 P4 uop 的
  // `src_preg[2]` 恒 0），因此不需要在此另立一个「用不用第三源」的判据。

  // CustMac 的 6 条（16..21）：唯一「读第三源（rd 旧值）做累加」的一组。
  // 用途（I-584 / X-17-01）：把「累加数晚旁路」限定在这一组码上 —— CMOV（22/23）
  // 的第三源在 E1 组合选择里就要用到，**不能**吃晚一拍的旁路。
  function automatic logic mdu_is_mac(input mdu_op_e op);
    return (op == MDU_MULA) || (op == MDU_MULS) || (op == MDU_MULAW) ||
           (op == MDU_MULSW) || (op == MDU_MULAH) || (op == MDU_MULSH);
  endfunction

  // MAC 的减号变体（MULS/MULSW/MULSH）。
  function automatic logic mdu_mac_sub(input mdu_op_e op);
    return (op == MDU_MULS) || (op == MDU_MULSW) || (op == MDU_MULSH);
  endfunction

  // MAC 的字/半字口径：操作数在 E1 先 sext.w / sext.h 再进 Booth 编码器；
  // 结果在 M1 把 `rd ± M` 的低 32 位 sext.w（isa.md §2.7 的截断点）。
  function automatic logic mdu_mac_word(input mdu_op_e op);
    return (op == MDU_MULAW) || (op == MDU_MULSW);
  endfunction

  function automatic logic mdu_mac_half(input mdu_op_e op);
    return (op == MDU_MULAH) || (op == MDU_MULSH);
  endfunction

  // 32 位字变体：操作数低 32 位参与运算，结果 sext32。
  function automatic logic mdu_op_word(input mdu_op_e op);
    return (op == MDU_MULW) || (op == MDU_DIVW) || (op == MDU_DIVUW) ||
           (op == MDU_REMW) || (op == MDU_REMUW);
  endfunction

  // 有符号语义（DIVUW/REMUW 明确是无符号；MULHU 无符号）。
  function automatic logic mdu_op_signed(input mdu_op_e op);
    return (op == MDU_MUL) || (op == MDU_MULH) || (op == MDU_MULHSU) ||
           (op == MDU_DIV) || (op == MDU_REM) || (op == MDU_DIVW) ||
           (op == MDU_REMW);
  endfunction

  // rs1/rs2 各自的符号性（MULHSU 是唯一的「左有符号、右无符号」组合）。
  function automatic logic mdu_a_signed(input mdu_op_e op);
    return (op != MDU_MULHU);
  endfunction

  function automatic logic mdu_b_signed(input mdu_op_e op);
    return (op != MDU_MULHU) && (op != MDU_MULHSU);
  endfunction

endpackage
