// openpif_fpu_pkg.sv — 标量浮点单元（F/D/Zfh）内部契约
//
// 职责
//   `rtl/fpu/**` 内部唯一的操作码/格式/舍入编码来源，并给出跨模块共用的小工具：
//   规范 NaN 生成、half 装箱、`rm` 合法性、Pif 8-bit status → 5-bit fflags 映射。
//
// 关键不变量
//   - `fp_op_e` 数值只追加不改写（`openpif_fpu_top` 端口直接透传该编码）。
//   - `frm` 的 5 种合法编码与 RISC-V 一致：000 RNE / 001 RTZ / 010 RDN / 011 RUP /
//     100 RMM；101/110 保留（非法指令），111 = 动态（取 `fcsr.frm`）。
//   - `fflags` 位序 = RISC-V `fcsr.fflags`：bit4 NV / bit3 DZ / bit2 OF / bit1 UF /
//     bit0 NX；与 `wb_pkt_t.fflags` 同口径，随写回进 ROB。
//   - 生成核（`rtl/gen`）只提供 2-bit `rnd_mode`（RNE/RTZ/RDN/RUP），输出已舍入的
//     结果 + 8-bit status，**不暴露** guard/round/sticky。因此 RMM 分两类处理
//     （I-153）：
//       · **转换类（已真实现）**：`fp_f2i_lane` 用 RTZ 核 + 源位型的 GRS 判 tie、
//         `fp_i2f_lane` / `fp_f2f_lane` 用**手工精确舍入**（整数/源值本身是精确的，
//         GRS 可直接算）⇒ RMM 的 tie 远离零是真的。
//       · **算术类（仍近似）**：add/mul/fma/div/sqrt 只能把 `FP_RM_RMM` 映到 RNE
//         （tie→even）。修正路径是让 ipgen 生成 3-bit `rnd_mode`（模板里已有
//         `sum[2]`/`guard` 的 GRS，只需 `inc = guard` 一个 case）；偏差登记在
//         spec/design/microarch/fpu_vector.md §3.3 的偏差表。
//     `fp_stage_t.rm_rmm` 是「本条是 RMM」的唯一判据（`rm_hw` 对 RMM 是 RNE 近似）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §2.1（模块划分）
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（流水与延迟）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（舍入与 fflags）
// @spec-ref spec/design/microarch/fpu_vector.md §3.4（Zfh、装箱与单一舍入）
// @agent-caution `fp_op_e` 是执行期微操作码，不是译码器口径：`fmt`/`dst_fmt`、
//   `int_signed`、`int_w`、`cmp_sel`、FMA 符号位是 `fp_req_t` 的**独立字段**，
//   由 `uop_t` 的同源字段（`fp_op`/`fp_fmt`/`dst_fmt`/`fp_int_signed`/
//   `fp_int_w`/`fp_cmp_sel`/`fp_neg_prod`/`fp_neg_add`）逐位给出，decode 产出、
//   IQ 的 FP side-band 透传。不要在 FPU 内按 `fp_op` 重新推导它们
//   （I-10：曾经由 core_top 接常量，表现为 feq/flt/fle 同结果、fcvt 宽度错、
//   fnmsub/fnmadd 符号错）。位宽只用 `UOP_FP_*_W`（types_pkg）。

package openpif_fpu_pkg;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  // fp PRF 地址宽：阵列深度 160 ⇒ 8 位（与 rtl/exec/pkg 的同名常量一致，
  // 两个 block 各自推导一次，避免跨 block 依赖 exec_pkg）。
  localparam int FP_PREG_W = $clog2(PRF_FP_ENTRIES);

  // ---- 数据格式 ----------------------------------------------------------
  // fmt 同时决定 Pif 配置选择（SIG_WIDTH/EXP_WIDTH）与写回装箱宽度。
  typedef enum logic [1:0] {
    FMT_H  = 2'd0,  // binary16（Zfh），11/5 含隐藏位，Pif SIG_WIDTH=10 EXP=5
    FMT_S  = 2'd1,  // binary32，24/8，Pif 23/8
    FMT_D  = 2'd2,  // binary64，53/11，Pif 52/11
    FMT_BF = 2'd3   // bfloat16（FXCR.BP16=1 时的 16 bit 解释），8/8 含隐藏位，
                    // Pif SIG_WIDTH=7 EXP=8；位型 = fp32 高 16 位（D-MAS-BE-23）
  } fp_fmt_e;

  // 16 bit 的两种解释由 FXCR.BP16 选择：=1 时 `.h` 指令的 16 bit 操作数按 bfloat16
  // 执行。该映射只在 `openpif_fpu_top` 的分发口做一次（译码仍发 FMT_H），所以
  // 下游各 pipe/lane 只认「一个 fmt」，不感知 BP16。
  // @spec-ref spec/design/mas_backend.md D-MAS-BE-23；spec/design/assumptions.md A-145
  function automatic fp_fmt_e fp_efmt(input fp_fmt_e f, input logic bf16);
    return (bf16 && (f == FMT_H)) ? FMT_BF : f;
  endfunction

  // ---- 微操作 ------------------------------------------------------------
  typedef enum logic [4:0] {
    FP_ADD    = 5'd0,   // fadd.{h,s,d}   fd = fs1 + fs2
    FP_SUB    = 5'd1,   // fsub.{h,s,d}   fd = fs1 - fs2
    FP_MIN    = 5'd2,   // fmin.{h,s,d}
    FP_MAX    = 5'd3,   // fmax.{h,s,d}
    FP_SGNJ   = 5'd4,   // fsgnj：sign = b.sign
    FP_SGNJN  = 5'd5,   // fsgnjn：sign = ~b.sign
    FP_SGNJX  = 5'd6,   // fsgnjx：sign = a.sign ^ b.sign
    FP_MUL    = 5'd7,   // fmul.{h,s,d}
    FP_FMA    = 5'd8,   // fmadd/fmsub/fnmsub/fnmadd：符号由 fma_neg_prod/neg_add 决定
    FP_DIV    = 5'd9,   // fdiv.{h,s,d}
    FP_SQRT   = 5'd10,  // fsqrt.{h,s,d}
    FP_CMP    = 5'd11,  // feq/flt/fle：结果为 1-bit 进 int 写回（cmp_sel 选择）
    FP_CLASS  = 5'd12,  // fclass.{h,s,d}：10-bit 分类码进 int 写回
    FP_MV_XF  = 5'd13,  // fmv.x.w / fmv.x.h：fp 位模式 → int（符号扩展）
    FP_MV_FX  = 5'd14,  // fmv.w.x / fmv.h.x：int 低半 → fp（NaN 装箱）
    FP_CVT_FF = 5'd15,  // fcvt.{s,d,h}.{s,d,h}：fmt → dst_fmt 单次舍入
    FP_CVT_I2F= 5'd16,  // fcvt.{h,s,d}.{w,wu,l,lu}：int → fmt
    FP_CVT_F2I= 5'd17,  // fcvt.{w,wu,l,lu}.{h,s,d}：fmt → int（饱和 + NV）
    // 自研 th.fma.acc（A-232）：语义同 FP_FMA，附加「rs3 为链式累加数」的性能
    // 提示；`openpif_fp_fma_pipe` 据此启用 E5 晚到加数旁路。不得改变结果/fflags。
    FP_FMA_ACC= 5'd18
  } fp_op_e;

  // ---- 舍入模式（`rm`/`frm` 编码，与 RISC-V 一致）------------------------
  localparam logic [2:0] FP_RM_RNE = 3'b000;
  localparam logic [2:0] FP_RM_RTZ = 3'b001;
  localparam logic [2:0] FP_RM_RDN = 3'b010;
  localparam logic [2:0] FP_RM_RUP = 3'b011;
  localparam logic [2:0] FP_RM_RMM = 3'b100;
  localparam logic [2:0] FP_RM_DYN = 3'b111;

  // ---- fflags 位序（= fcsr.fflags = wb_pkt_t.fflags）----------------------
  localparam int FF_NX = 0;
  localparam int FF_UF = 1;
  localparam int FF_OF = 2;
  localparam int FF_DZ = 3;
  localparam int FF_NV = 4;

  // ---- 延迟（拍，accept 记为第 1 拍）------------------------------------
  // 加法类 = **共享迭代数据通路**（1-05 / TS-13d）：单条在飞，一次运算走
  // `FP_ADD_STEPS` 个迭代步（每步只有一次宽操作，单步 0.5 ns 档实测见
  // reports/experiment/fpu-iter-add-20261126.md），完成拍是第 `FP_ADD_STEPS` 拍，
  // 故写口预约口径为 `FP_ADD_STEPS + 1`。
  //   S_CMP → S_HEAD → S_ALO → S_AHI → S_ADD → S_FIX → S_LZC → S_NRM → S_RND → S_PACK
  // 改这里必须同步 `openpif_fp_add_pipe` 的步序与 verification/tb/unit/fpu 的 exp_lat（后者读本常量）。
  localparam int FP_ADD_STEPS = 10;             // 算术族迭代步数（FADD/FSUB）
  localparam int FP_LAT_ADD  = FP_ADD_STEPS + 1; // FADD/FSUB
                                    // （单条在飞 ⇒ 吞吐 1/11，FP 非本设计瓶颈）
  // 非算术族（FMIN/FMAX/FSGNJ*/FCMP/FCLASS/FMV）的结果在**第 2 步（S_HEAD）**就已
  // 完备，第 3 步即写回：不吃对阶/加/规格化/舍入那条链，延迟与吞吐都短。
  // 这同时让 vendor 官方用例里 `feq.d` 的检查块保持短窗口（didt_wfi_novec 对 ISR
  // 时长敏感：长延迟会让定时器中断在 ISR 内重入）。
  localparam int FP_ADD_FAST_STEPS = 3;
  localparam int FP_LAT_ADD_FAST   = FP_ADD_FAST_STEPS + 1;
  // 乘法族 = **共享迭代数据通路**（2-01，与加法族同构）：单条在飞，radix-4 Booth
  // 每位一拍，之后前导零/规格化/次正规右移/舍入/装箱各占一拍。步数 `ND + 8`
  // （ND = Booth 位数），完成拍 = 第 `ND + 8` 步 ⇒ 写口预约口径 = `ND + 9 - 1`。
  //   S_UNP → S_MLP×ND → S_LZ1 → S_LZ2 → S_NRM → S_SUB1 → S_SUB2 → S_RND → S_PCK
  // 改这里必须同步 `openpif_fp_mul_pipe` 的步序与 verification/tb/unit/fpu 的 exp_lat。
  // Booth 位数 ND = ceil((SN+1)/2)：**偶数 SN 的最高位是奇数位**，它同时进本位数
  // 与下一位的「-2×b[2j-1]」项，所以必须多一位；漏掉会让该位整段丢失（实测：
  // S/BF 少一位时 b = 2^-126 这类尾数为 0 的操作数乘积整个反向）。
  // **2 GHz 重构（R-01 结构方案）**：乘法族不再是「每位一拍」的迭代单元，
  // 改成**固定 10 级流水**：Booth 行生成 + 3:2 CSA 压缩树（E2/E3 两级）+ 末级单 CPA
  // （E4）+ 前导零两拍（E5/E6）+ 规格化桶形（E7）+ 次正规右移（E8）+ 舍入（E9）+
  // 装箱（E10）。四格式走同一条 106 bit 宽通路 ⇒ 延迟统一。
  // 写口预约口径 = accept → 写回的拍数 + 2（与 tb_fpu_top / tb_fpu_mul_equiv 的
  // `lat-2` 采样一致）；本实现 accept 后第 9 拍出写回 ⇒ 常量 11。
  // 改这里必须同步 `openpif_fp_mul_pipe` 的级序与 verification/tb/unit/fpu 的 exp_lat。
  // Booth 位数 ND = ceil((SN+1)/2)：**偶数 SN 的最高位是奇数位**，它同时进本位数
  // 与下一位的「-2×b[2j-1]」项，所以必须多一位；漏掉会让该位整段丢失（实测：
  // S/BF 少一位时 b = 2^-126 这类尾数为 0 的操作数乘积整个反向）。
  // 流水实现按 D 的最坏位数（27）一档通吃四格式，ND 常量仅作几何说明保留。
  localparam int FP_MUL_ND_D  = 27;   // SN=53 → ceil(54/2)
  localparam int FP_MUL_ND_S  = 13;   // SN=24 → ceil(25/2)
  localparam int FP_MUL_ND_BF = 5;    // SN=8  → ceil(9/2)
  localparam int FP_MUL_ND_H  = 6;    // SN=11 → ceil(12/2)
  localparam int FP_LAT_MUL    = 10;  // 四格式统一（9 个寄存器级；官方 *_novec 对 FP 延迟敏感，不再加拍）
  localparam int FP_LAT_MUL_D  = FP_LAT_MUL;
  localparam int FP_LAT_MUL_S  = FP_LAT_MUL;
  localparam int FP_LAT_MUL_BF = FP_LAT_MUL;
  localparam int FP_LAT_MUL_H  = FP_LAT_MUL;
  // **2 GHz 重构（R-01 结构方案）**：FMA 通路不再是「4 条 DW 组合核并行」
  // （那版在 0.5 ns 档是 fpu_top 的最差锥），改成乘积 CSA 树 + 加数对齐 + 单 CPA
  // 的流水（`openpif_fp_fma_pipe`）：E1 解包/Booth → E2/E3 CSA → E4 乘积 CPA →
  // E5 加数对齐 → E6 幅值比较 → E7 加/减 CPA → 共用 `openpif_fp_nr_pipe` 5 级。
  // 写口预约口径 = 写回拍 + 2（与 tb_fpu_top 的 `lat-2` 采样一致）。
  localparam int FP_LAT_FMA  = 13;  // accept → 写回第 11 拍（E1..E7 + nr 5 级）
  // **2 GHz 重构**：转换族不再并联 18 条生成核（块级 flat 45 级 / 0.69 ns 的 boss），
  // 改成 I2F/FF 共用 `openpif_fp_nr_pipe`（5 级）+ F2I 移位/舍入短链，三条路径统一
  // accept+4 拍写回 ⇒ 两个常量同步为 6（写口预约口径 = 写回拍 + 2）。
  localparam int FP_LAT_CVT3 = 6;   // int→FP、FMV
  localparam int FP_LAT_CVT4 = 6;   // FP→int、格式转换
  // --- FDSU 延迟 ---------------------------------------------------------
  // 三个口径，别混：
  //   a) accept → 写回拍（架构可见延迟，探针 temp/fpu_probe/tb_probe12.sv 实测，
  //      直接看 openpif_fpu_top 的 fp_wb_valid）：
  //        FDIV.H 7、FDIV.S 13、FDIV.D 28；FSQRT.H 7、FSQRT.BF 6、FSQRT.S 14、FSQRT.D 28
  //   b) `openpif_fdsu` 内完成游标 `target_q`（cnt 从 accept 拍的 1 起算）：
  //        DIV 8/6/14/29（= 核 CYCLES_PER_OP + 1），SQRT 8/7/15/29
  //        （= `openpif_fp_sqrt_seq` 的迭代拍数 + 2；开方自 400 ps 波次起是多拍
  //          restoring 核，不再是 ipgen piped 核的 8/8/9）
  //   c) 下面的常量 = 单测/唤醒的计分口径 = a) + 2（tb_fpu_top 以 lat-2 采样，
  //      与其它流水线（FADD=3、FMA=4）同一口径）。
  // 改 a)/b) 任一处必须同步 c) 并重跑 `bash verification/tb/unit/fpu/run.sh`。
  localparam int FP_FDSU_H   = 9;   // fdiv.h（实测写回第 7 拍）
  // bf16 的 div 核是 CYCLES_PER_OP=5（SIG=7 时的可行配置，见 fdsu 的 DIV_CYC_BF），
  // accept→写回 5 拍 ⇒ 计分口径 7。fsqrt.bf16 与 H/S 同（7 拍 ⇒ 9）。
  localparam int FP_FDSU_BF  = 7;   // fdiv.bf16（实测写回第 5 拍）
  localparam int FP_FDSU_S   = 15;  // fdiv.s（第 13 拍，每 pass 2 位）
  localparam int FP_FDSU_D   = 30;  // fdiv.d（第 28 拍，每 pass 2 位）
  localparam int FP_SQRT_LAT_H  = 9;  // fsqrt.h（写回第 7 拍）
  localparam int FP_SQRT_LAT_BF = 8;  // fsqrt.bf16（第 6 拍；NR=9 ⇒ 5 拍迭代）
  localparam int FP_SQRT_LAT_S  = 16; // fsqrt.s（第 14 拍；NR=25 ⇒ 13 拍迭代）
  localparam int FP_SQRT_LAT_D  = 30; // fsqrt.d（第 28 拍；NR=54 ⇒ 27 拍迭代）

  // ---- 请求载体 ----------------------------------------------------------
  typedef struct packed {
    fp_op_e               op;
    fp_fmt_e              fmt;        // 源/目的格式（F2F 的源格式）
    fp_fmt_e              dst_fmt;    // F2F 目的格式
    logic [UOP_FP_CMP_SEL_W-1:0] cmp_sel;    // 0 = eq, 1 = lt, 2 = le
    logic                 int_signed; // I2F/F2I 的有符号性
    logic [UOP_FP_INT_W_W-1:0] int_w; // 0 = 32-bit(W), 1 = 64-bit(L)
    logic [2:0]           rm;         // 111 = 动态（取 frm）
    logic                 neg_prod;   // FMA：乘积取负
    logic                 neg_add;    // FMA：加数取负
    logic [63:0]          src1;
    logic [63:0]          src2;
    logic [63:0]          src3;
    // FMA 第三源的物理号（A-232）：`th.fma.acc` 的晚到加数旁路按它做命中比较。
    // 非 FMA 请求填空/0（FPU 只在 FMA 通路消费）。
    logic [PREG_W-1:0]    src3_preg;
    // 目的物理号取 `PREG_W`（9 b）而非 fp 阵列宽：FP 目的只用低 8 b，而
    // **整数目的**（feq/flt/fle、fclass、fmv.x、fcvt.f2i，I-10b）需要完整 9 b
    // 才能写 int PRF（288 项）。rename 按目的类分配，两种目的不会混用。
    logic [PREG_W-1:0]    dst_preg;
    logic [ROB_W-1:0]     rob_tag;
  } fp_req_t;

  // ---- 流水/写回载体 -----------------------------------------------------
  // 流水寄存器的「请求」部分：`openpif_fpu_top` 解析舍入模式后按此格式分发。
  typedef struct packed {
    fp_op_e               op;
    fp_fmt_e              fmt;
    fp_fmt_e              dst_fmt;
    logic [UOP_FP_CMP_SEL_W-1:0] cmp_sel;
    logic                 int_signed;
    logic [UOP_FP_INT_W_W-1:0] int_w;
    logic [1:0]           rm_hw;
    // RMM（rm=4）不在生成核的 2-bit 编码里（{RNE,RTZ,RUP,RDN}）：`rm_hw` 对 RMM 取
    // RNE 的**近似**值，本位才是「真 RMM」的判据。转换类通路用 RTZ 核结果 + 本位做
    // GRS 修正（I-153）；算术通路暂未实现（见 fpu_vector.md §3.3 的偏差表）。
    logic                 rm_rmm;
    logic                 neg_prod;
    logic                 neg_add;
    logic [63:0]          src1;
    logic [63:0]          src2;
    logic [63:0]          src3;
    logic [PREG_W-1:0]    dst_preg;   // 9 b：fp 目的用低 8 b，整数目的用全部
    logic [ROB_W-1:0]     rob_tag;
  } fp_stage_t;

  // 写回结果：`is_int=1` 时 `data` 进整数 PRF/ROB，否则进 fp PRF（H/S 已装箱）。
  // `dst_preg` 是 9 b：`is_int=1` 时是整数物理号（`openpif_fpu_top.int_wb_preg_o`），
  // 否则只取低 `FP_PREG_W` 位（`fp_wb_preg_o`）。
  typedef struct packed {
    logic                 valid;
    logic                 is_int;
    logic [63:0]          data;
    logic [4:0]           fflags;
    logic [PREG_W-1:0]    dst_preg;
    logic [ROB_W-1:0]     rob_tag;
  } fp_wb_t;

  // ---- 工具函数 ----------------------------------------------------------

  // 规范 qNaN（未装箱口径：H/BF 只占低 16 位，由 `fp_box` 补高位）。
  function automatic logic [63:0] fp_canon_nan(input fp_fmt_e f);
    case (f)
      FMT_H:   return 64'h0000_0000_0000_7E00;
      FMT_BF:  return 64'h0000_0000_0000_7FC0;   // bf16 规范 qNaN（= fp32 高 16 位）
      FMT_S:   return 64'h0000_0000_7FC0_0000;
      default: return 64'h7FF8_0000_0000_0000;
    endcase
  endfunction

  // H/BF/S 结果写回必须 NaN 装箱（高位全 1）；D 原样。
  function automatic logic [63:0] fp_box(input fp_fmt_e f, input logic [63:0] raw);
    case (f)
      FMT_H:   return {48'hFFFF_FFFF_FFFF, raw[15:0]};
      FMT_BF:  return {48'hFFFF_FFFF_FFFF, raw[15:0]};   // 装箱规则与 half 相同
      FMT_S:   return {32'hFFFF_FFFF, raw[31:0]};
      default: return raw;
    endcase
  endfunction

  // 该格式的有效位宽（含符号/指数/尾数）。
  function automatic int fp_width(input fp_fmt_e f);
    case (f)
      FMT_H:   return 16;
      FMT_BF:  return 16;
      FMT_S:   return 32;
      default: return 64;
    endcase
  endfunction

  function automatic int fp_exp_w(input fp_fmt_e f);
    case (f)
      FMT_H:   return 5;
      FMT_BF:  return 8;
      FMT_S:   return 8;
      default: return 11;
    endcase
  endfunction

  function automatic int fp_sig_w(input fp_fmt_e f);
    case (f)
      FMT_H:   return 10;
      FMT_BF:  return 7;
      FMT_S:   return 23;
      default: return 52;
    endcase
  endfunction

  // 101/110 为保留编码（110 在旧规范里是 RDN 的别名，本设计不实现）；
  // 111（动态）总是允许，其取出的 `frm` 由调用者另行校验。
  function automatic logic fp_rm_legal(input logic [2:0] rm);
    return (rm != 3'b101) && (rm != 3'b110);
  endfunction

   // rm（已解析，非 111）→ Pif `rnd_mode`。RMM 见文件头不变量说明。
  //
  // @agent-caution 生成核的 2-bit `rnd_mode` 顺序是 {0 RNE, 1 RTZ, 2 RUP, 3 RDN}
  //   —— **不是** RISC-V 的 010=RDN / 011=RUP。实测证据（verification/tb/unit/fpu 的 probe）：
  //   2^53+1→D 的精确中点、2.5→W、1+2^-11→H 三个核都在 rnd_mode=2 向上取整、
  //   rnd_mode=3 向下取整；max×1.5 的溢出结果同理（2→±Inf, 3→±max）。映射写反
  //   会让 RDN/RUP 恰好互换，且只在「非 RNE/RTZ」与中点/溢出用例上暴露。
  function automatic logic [1:0] fp_rm_hw(input logic [2:0] rm);
    case (rm)
      FP_RM_RTZ: return 2'd1;
      FP_RM_RUP: return 2'd2;
      FP_RM_RDN: return 2'd3;
      default:   return 2'd0;  // RNE（含 RMM 的近似）
    endcase
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // status 的高位类标记不进入 fflags
  // Pif 8-bit status → fflags 的 OF/UF/NX/DZ 部分（NV 由本 block 独立判定）。
  // 位序（生成核统一口径）：[7] DZ, [6] 非法/NV, [5] NX, [4] OF, [3] tiny/denorm,
  // [2] NaN 结果, [1] Inf 结果, [0] 零结果。
  function automatic logic [4:0] fp_flags_status(input logic [7:0] st);
    logic [4:0] f;
    f = '0;
    f[FF_NX] = st[5];
    f[FF_OF] = st[4];
    f[FF_UF] = st[3] & st[5];   // 下溢 = 结果 tiny 且不精确（IEEE 754 §7.5）
    f[FF_DZ] = st[7];
    return f;
  endfunction

  // 8-bit status 的类判定（用于把 IP 的「NaN/Inf/零结果」标记变成装箱/规范化依据）。
  function automatic logic fp_status_nan(input logic [7:0] st);
    return st[2];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 判龄（与 `rename_pkg::tag_younger` / LSU 的 `lsu_tag_younger` 同语义）：
  //   a 比 b 年轻 ⇔ 8 位环绕差非零且最高位为 0。flush 取消只杀**严格年轻**于
  //   flush 点的在飞项；flush 点自身（触发重定向的分支/系统指令）必须完成。
  function automatic logic fp_tag_younger(input logic [ROB_W-1:0] a,
                                          input logic [ROB_W-1:0] b);
    logic [ROB_W-1:0] d;
    d = a - b;
    return (d != '0) && !d[ROB_W-1];
  endfunction

endpackage
