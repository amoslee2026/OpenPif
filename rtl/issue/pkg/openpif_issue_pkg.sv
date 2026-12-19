// openpif_issue_pkg.sv — 发射队列表项与分区编码（backend.md §3）
//
// 表项 203 b，字段与 backend.md §3.2 逐项一致。阵列（`rtl/mem` 的 IQ_*）只存该表项；
// wakeup/flush/rank 需要的**活状态**（valid、src_ready、src_preg、rob_tag）在每个分区内
// 另有触发器影子（见 openpif_iq.sv 的说明），因为阵列的 6 个寻址写口无法承载广播式唤醒。
//
// side-band（`iq_sb_t`，50 b）
//   §3.2 的 203 b 表项不含 CSR/SYS/FP 语义字段，而发射后的消费方需要它们：
//     `ex_sys`（backend.md §3.1 端口表）要 `csr_addr[11:0]`/`csr_op[1:0]`；
//     `ex_fpu` 要 `fp_rm[2:0]`（「舍入模式随 uop 的 fp_rm」）；
//     串行发射门控与 `ex_sys` 要 `serializing`；`inst` 供非法指令/`mtval` 复核。
//   阵列字宽 203 b 由 `rtl/mem` 生成（改宽需 ipgen 重生成宏 + 更新 budget/manifest），
//   故这 5 个字段用**触发器 side-band** 与表项同拍写入/读出，只在能承载对应 uop 的分区
//   实例化：BR（FU_CSR/FU_SYS）带 47 b × 64，FP（FU_FPU/FMA/FDIV）带 3 b × 40；
//   其余分区不带（`fu_to_part` 保证 CSR/SYS 只进 BR、FPU 只进 FP）。
//
// 操作选择子 side-band（`IQ_SEL_W_*`，合计 3304 b 触发器）
//   uop 的 alu_op/alu_b_sel/br_op/mdu_op/fp_op/fp_fmt/dst_fmt 也不在 203 b 表项里。
//   它们同样用触发器影子随项同拍写入/读出，但按分区裁剪到执行单元真正消费的位
//   （ALU 7 b、MULDIV 5 b、BR 4 b、FP 16 b、MEM 17 b），比复制整个 uop_t 省。
//   发射口由 `uop_apply_*_sel()` 拼回 `uop_t`，因此 issue_top 输出的是完整 uop。
//   MEM 的 17 b = {is_fp, sq_idx[6:0], lq_idx[6:0], fp_fmt[1:0]}：LSU 必须使用
//   dispatch 分配的 LQ/SQ 索引（不得自行分配），故两个索引随表项一起在 IQ 里寄存
//   （7+7 位 × 96 项 = 1344 b 触发器；表项 203 b 不变）。`is_fp`（I-10c）是
//   LOAD-FP/STORE-FP 的判型位：`inst` 只在 BR/FP 分区 side-band 里，MEM 分区
//   拿不到，LSU 无法按 opcode 判 FP 访存（96 b 触发器）。
package openpif_issue_pkg;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam int IQ_ENTRY_W = 203;
  localparam int IQ_SB_W    = 50;   // inst 32 + csr_addr 12 + csr_op 2 + fp_rm 3 + serializing 1
  // 操作选择子 side-band（interface.md §4.1）：203 b 表项里没有这些字段，阵列字宽
  // 又不能改（改宽需 rtl/mem 重生成），所以与语义 side-band 一样用触发器影子承载。
  // 按分区只带该分区执行单元**真正消费**的位，避免整个 uop 复制：
  //   ALU    {alu_b_sel, alu_op[5:0]}                   7 b × 48
  //   MULDIV {mdu_op[4:0]}                              5 b × 16
  //   BR     {br_op[3:0]}                               4 b × 64
  //   FP     {fp_neg_add, fp_neg_prod, fp_int_w[1:0], fp_int_signed,
  //           fp_cmp_sel[1:0], dst_fmt[1:0], fp_fmt[1:0], fp_op[4:0]}  16 b × 40
  //          （I-10 追加后 7 项 = 16 b：比较谓词、转换的整数宽/符号性、FMA 取负
  //           变体都是执行期选择子，必须随 uop 过 IQ；位宽由 UOP_FP_*_W 推导）
  //   MEM    {is_fp, sq_idx[SQ_W-1:0], lq_idx[LQ_W-1:0], fp_fmt[1:0]}  17 b × 96
  //          （LOAD-FP/STORE-FP 需要访问宽度；整数 load/store 恒 D，无副作用。
  //           两个索引位宽由参数推导，默认 SQ_W=LQ_W=7）
  //          I-110 追加 `dst_preg[1]`（9 b）：`th.ldd` 的**第二整数目的**物理号。
  //          `iq_entry_t.dst_preg` 只有 9 b（= dst_preg[0]），若不放 side-band，
  //          LSU 执行期就看不到第二目的、无法写第二个架构寄存器。`dst_preg[1]
  //          != 0` 同时是「本 uop 有成对 load 的第二笔」的判据（rename 对非 ldd
  //          的 uop 必须填 0）。
  // 合计新增触发器 336 + 80 + 256 + 16×40 + 17×96 = 3304 b（+ 9×96 = 866 b，I-110）。
  localparam int IQ_SEL_W_ALU = 7;
  localparam int IQ_SEL_W_MD  = 5;
  localparam int IQ_SEL_W_BR  = 4;
  // FP side-band 字段偏移：位宽只从 openpif_types_pkg 的 UOP_* 推导。
  localparam int IQ_FP_OP_LSB  = 0;                                   // fp_op[4:0]
  localparam int IQ_FP_FMT_LSB = IQ_FP_OP_LSB + 5;                    // fp_fmt[1:0]
  localparam int IQ_FP_DST_LSB = IQ_FP_FMT_LSB + 2;                   // dst_fmt[1:0]
  localparam int IQ_FP_CMP_LSB = IQ_FP_DST_LSB + 2;                   // fp_cmp_sel
  localparam int IQ_FP_SGN_LSB = IQ_FP_CMP_LSB + UOP_FP_CMP_SEL_W;    // fp_int_signed
  localparam int IQ_FP_IW_LSB  = IQ_FP_SGN_LSB + 1;                   // fp_int_w
  localparam int IQ_FP_NP_LSB  = IQ_FP_IW_LSB + UOP_FP_INT_W_W;       // fp_neg_prod
  localparam int IQ_FP_NA_LSB  = IQ_FP_NP_LSB + 1;                    // fp_neg_add
  localparam int IQ_SEL_W_FP  = IQ_FP_NA_LSB + 1;
  // MEM side-band 在 I-110 前是 17 b（{is_fp, sq_idx, lq_idx, fp_fmt}）；追加
  // `dst_preg[1]` 9 b 后 26 b。两段宽度都留参数：apply 侧的老字段按 `_PRE` 定位，
  // 第二目的固定在最高 9 位。
  localparam int IQ_SEL_W_MEM_PRE = LQ_W + SQ_W + 2 + 1;   // + is_fp（I-10c）= 17
  localparam int IQ_SEL_W_DST2    = 9;                     // dst_preg[1]（I-110）
  localparam int IQ_SEL_W_MEM     = IQ_SEL_W_MEM_PRE + IQ_SEL_W_DST2;
  // I-18 预测 side-band：只在 BR 分区实例化（64 × 45 触发器）。
  // 203 b 表项不扩：分支预测是"随分支走"的语义字段，和上面选择子同一处理方式。
  // I-25 追加 5 b：{is_ret, is_call, ftq_id[2:0]}（40 b → 45 b）。
  //   * is_call/is_ret：RAS 的 E1+1 更新（`i_e1_call_ret`）与预测侧 push/pop 都要
  //     它们，而 203 b 表项里没有；`iq_to_uop` 会丢这两个字段，导致 RAS 恒不更新。
  //   * ftq_id：E1 训练样本要按组取回 BPU 的预测快照（FTQ `e1_meta_o`），表项里
  //     同样没有 ftq_id。放这里只加 5 b × 64 = 320 个触发器，不动 203 b 阵列字宽。
  localparam int IQ_PRED_W = 1 + VA_W + 2 + FTQ_ID_W;   // PerfNext-20261129：ftq_id 3→4 b（含 epoch 位）
  localparam logic [2:0] IQ_P_ALU = 3'd0, IQ_P_MULDIV = 3'd1, IQ_P_BR = 3'd2,
                         IQ_P_FP = 3'd3, IQ_P_MEM = 3'd4;

  localparam int IQ_ALU_N    = 48;
  localparam int IQ_MULDIV_N = 16;
  localparam int IQ_BR_N     = 64;
  localparam int IQ_FP_N     = 40;
  localparam int IQ_MEM_N    = 96;
  // P2b 切片 2：向量分区（仅 `RVV_VEC_PORT=1` 时例化；16 项、单发射、按序）
  localparam int IQ_VEC_N    = 16;
  localparam logic [2:0] IQ_P_VEC = 3'd5;

  typedef struct packed {
    logic        valid;
    logic [7:0]  rob_tag;
    logic [3:0]  fu;
    logic [5:0]  iq_tag;
    logic [2:0][8:0] src_preg;
    logic [2:0]  src_ready;
    // 6 b 源生产者类型（原 9 b 槽位：PerfNext-20261129 借 2 b 给 br_id，字宽仍 203）：
    //   src_cyc[s][0] = 1 ⇔ 源 s 的生产者是一条在飞 load（PMU load-use 计数）
    //   src_cyc[s][1] 保留 0
    logic [2:0][1:0] src_cyc;
    logic [8:0]  dst_preg;
    logic [63:0] imm;
    logic [38:0] pc;
    logic [3:0]  pred_lat;
    // BE-01（backend.md §6.3/§3.2）：第 2 级 replay 的**优先级重插**与第 1 级
    //   cancel 的**就绪位撤销**都只动触发器活状态，不进这条 203 b 阵列字（I-3：
    //   活状态的权威副本在 IQ flop，阵列里只是 dispatch 快照）：
    //   * `replay_pri`  发射优先级位。uop_to_iq 从 `u.replay_pri[0]` 写入阵列快照，
    //     openpif_iq 用触发器影子 `pri_q[DEPTH]` 承载活副本（重插项 1、发射后清 0）。
    //   * 脉冲/cancel 走 `openpif_iq_part` 的 `pulse_ok/pulse_tag`、`cxl_ok/cxl_tag`
    //     广播口（按 src_preg 匹配、带域比较），不占表项位。
    //   字段留在表项里只为「快照可见」：发射口 issue_entry_o 上用活影子
    //   `pri_q[sel_idx]` 把它覆盖回去（openpif_iq.sv 的 BE-01 段）。
    logic        replay_pri;
    logic        is_load;
    logic        is_store;
    logic [4:0]  amo_op;
    logic [1:0]  mem_size;
    logic        mem_unsigned;
    logic [15:0] br_mask;
    logic [BR_ID_W-1:0] br_id;   // PerfNext-20261129：2→3 b（从 src_cyc 保留位借，字宽仍 203）
    logic [1:0]  rsvd_iq;        // 保持 203 b 表项字宽（原 src_cyc 的 2 个保留位）
  } iq_entry_t;

  // 阵列字宽之外、发射后仍需的语义字段（只在 BR/FP 分区实例化，见文件头）。
  typedef struct packed {
    logic [31:0] inst;
    logic [11:0] csr_addr;
    csr_op_e     csr_op;
    logic [2:0]  fp_rm;
    logic        serializing;
  } iq_sb_t;

  // uop_t ↔ 队列表项：本 block 只消费下面映射的字段，uop_t 其余位（vec_ctl、fence 字段等）
  // 在本 block 不参与，故对函数入参做局部 UNUSEDSIGNAL 豁免（不是遗漏字段）。
  /* verilator lint_off UNUSEDSIGNAL */
  // uop_t → 队列表项（dispatch 写口）
  function automatic iq_entry_t uop_to_iq(input uop_t u);
    iq_entry_t e;
    e.valid        = u.valid;
    e.rob_tag      = u.rob_tag;
    e.fu           = u.fu;
    e.iq_tag       = 6'd0;
    e.src_preg     = u.src_preg;
    e.src_ready    = u.src_ready;
    e.src_cyc      = '0;
    for (int s = 0; s < 3; s++) e.src_cyc[s][0] = u.src_ld[s];
    e.dst_preg     = u.dst_preg[0];
    e.imm          = u.imm;
    e.pc           = u.pc;
    e.pred_lat     = u.pred_lat;
    e.replay_pri   = u.replay_pri[0];
    // BE-01：脉冲/cancel 不进阵列（openpif_iq_part 的 pulse/cxl 广播口承载）；
    // 这里只是 dispatch 快照，活副本是 IQ 的 `pri_q` 影子。
    e.is_load      = u.is_load;
    e.is_store     = u.is_store;
    e.amo_op       = u.amo_op;
    e.mem_size     = u.mem_size;
    e.mem_unsigned = u.mem_unsigned;
    e.br_mask      = u.br_mask;
    e.br_id        = u.br_id;
    return e;
  endfunction

  // uop_t → side-band（dispatch 写口）
  function automatic iq_sb_t uop_to_sb(input uop_t u);
    iq_sb_t s;
    s.inst        = u.inst;
    s.csr_addr    = u.csr_addr;
    s.csr_op      = u.csr_op;
    s.fp_rm       = u.fp_rm;
    s.serializing = u.serializing;
    return s;
  endfunction

  // uop_t ↔ 分区选择子 side-band（位宽见上面 IQ_SEL_W_*）。
  function automatic logic [6:0] uop_to_alu_sel(input uop_t u);
    return {u.alu_b_sel, u.alu_op};
  endfunction

  function automatic logic [4:0] uop_to_md_sel(input uop_t u);
    return u.mdu_op;
  endfunction

  function automatic logic [3:0] uop_to_br_sel(input uop_t u);
    return u.br_op;
  endfunction

  function automatic logic [IQ_SEL_W_FP-1:0] uop_to_fp_sel(input uop_t u);
    return {u.fp_neg_add, u.fp_neg_prod, u.fp_int_w, u.fp_int_signed,
            u.fp_cmp_sel, u.dst_fmt, u.fp_fmt, u.fp_op};
  endfunction

  // MEM 分区带 FP 访问宽度（FLH/FLW/FLD/FSH/FSW/FSD）与 dispatch 分配的 LQ/SQ 索引。
  // 索引位宽由参数推导（默认 7+7+2+1 = 17 b）。
  function automatic logic [IQ_PRED_W-1:0] uop_to_pred(input uop_t u);
    return {u.pred_taken, u.pred_target, u.is_ret, u.is_call, u.ftq_id};
  endfunction

  function automatic uop_t uop_apply_pred(input uop_t u, input logic [IQ_PRED_W-1:0] s);
    u.pred_taken  = s[IQ_PRED_W-1];
    u.pred_target = s[IQ_PRED_W-2:FTQ_ID_W+2];
    u.is_ret      = s[FTQ_ID_W+1];
    u.is_call     = s[FTQ_ID_W];
    u.ftq_id      = s[FTQ_ID_W-1:0];
    return u;
  endfunction

  function automatic logic [IQ_SEL_W_MEM-1:0] uop_to_mem_sel(input uop_t u);
    return {u.dst_preg[1], u.is_fp, u.sq_idx, u.lq_idx, u.fp_fmt};
  endfunction

  function automatic uop_t uop_apply_alu_sel(input uop_t u, input logic [6:0] s);
    u.alu_op    = s[5:0];
    u.alu_b_sel = s[6];
    return u;
  endfunction

  function automatic uop_t uop_apply_md_sel(input uop_t u, input logic [4:0] s);
    u.mdu_op = s;
    return u;
  endfunction

  function automatic uop_t uop_apply_br_sel(input uop_t u, input logic [3:0] s);
    u.br_op = s;
    return u;
  endfunction

  function automatic uop_t uop_apply_fp_sel(input uop_t u,
                                            input logic [IQ_SEL_W_FP-1:0] s);
    u.fp_op        = s[IQ_FP_OP_LSB+4 : IQ_FP_OP_LSB];
    u.fp_fmt       = s[IQ_FP_FMT_LSB+1 : IQ_FP_FMT_LSB];
    u.dst_fmt      = s[IQ_FP_DST_LSB+1 : IQ_FP_DST_LSB];
    u.fp_cmp_sel   = s[IQ_FP_CMP_LSB+UOP_FP_CMP_SEL_W-1 : IQ_FP_CMP_LSB];
    u.fp_int_signed= s[IQ_FP_SGN_LSB];
    u.fp_int_w     = s[IQ_FP_IW_LSB+UOP_FP_INT_W_W-1 : IQ_FP_IW_LSB];
    u.fp_neg_prod  = s[IQ_FP_NP_LSB];
    u.fp_neg_add   = s[IQ_FP_NA_LSB];
    return u;
  endfunction

  function automatic uop_t uop_apply_mem_sel(input uop_t u,
                                             input logic [IQ_SEL_W_MEM-1:0] s);
    u.fp_fmt  = s[1:0];
    u.dst_fmt = s[1:0];      // load 的目的宽度与源宽度一致；store 只用 fp_fmt
    u.lq_idx  = s[LQ_W+1:2];
    u.sq_idx  = s[IQ_SEL_W_MEM_PRE-2:LQ_W+2];
    u.is_fp   = s[IQ_SEL_W_MEM_PRE-1];   // LOAD-FP/STORE-FP 判型（LSU 消费）
    // I-110：第二整数目的物理号（`th.ldd` 的 rd2）；非成对 load 恒 0。
    u.dst_preg[1] = s[IQ_SEL_W_MEM-1 -: IQ_SEL_W_DST2];
    return u;
  endfunction

  // 队列表项 + side-band → uop_t（发射口；执行侧消费的字段全部还原）
  // 选择子字段在此为 0，由调用方按分区紧接 uop_apply_*_sel() 写入。
  function automatic uop_t iq_to_uop(input iq_entry_t e, input iq_sb_t s);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = fu_e'(e.fu);
    u.rob_tag    = e.rob_tag;
    u.src_preg   = e.src_preg;
    u.src_ready  = e.src_ready;
    u.dst_preg[0] = e.dst_preg;
    u.imm        = e.imm;
    u.pc         = e.pc;
    u.pred_lat   = e.pred_lat;
    u.replay_pri = {1'b0, e.replay_pri};
    // 活副本说明：阵列字里的 replay_pri 是 dispatch 快照（恒 0）；发射口的活位由
    //   openpif_iq 用触发器影子 `pri_q[sel_idx]` 在 issue_entry_o 上覆盖（见其 BE-01 段）。
    u.is_load    = e.is_load;
    u.is_store   = e.is_store;
    u.amo_op     = amo_op_e'(e.amo_op);
    u.mem_size   = mem_size_e'(e.mem_size);
    u.mem_unsigned = e.mem_unsigned;
    u.br_mask    = e.br_mask;
    u.br_id      = e.br_id;
    u.inst        = s.inst;
    u.csr_addr    = s.csr_addr;
    u.csr_op      = s.csr_op;
    u.fp_rm       = s.fp_rm;
    u.serializing = s.serializing;
    return u;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // lane → IQ 分区
  //   `FU_NOP` 只由译码在**非法指令 / 取指异常**时产生（同时 exc_valid=1，没有执行
  //   单元会为它产生完成项）。它必须落在一个"只发射、不产生副作用"的分区：ALU 分区
  //   的发射不写 PRF、也不产生完成项，ROB 在派发时已直接置完成+异常（见
  //   openpif_rob 的派发期异常路径）。落到 MEM 分区会让 LSU 收下一条永不完结的
  //   load/store 项（LQ/SQ 泄漏 + ROB head 卡死，I-15）。
  function automatic logic [2:0] fu_to_part(input fu_e fu, input logic is_vset = 1'b0);
    unique case (fu)
      FU_ALU, FU_NOP:          return IQ_P_ALU;
      FU_MUL, FU_DIV:          return IQ_P_MULDIV;
      // D-RVV-01：`FU_VEC` 的去向是**编译期**决定的：
      //   RVV_VEC_PORT=1 → 专用向量分区 IQ_P_VEC（第 9 口 P8，最低优先级）；
      //   RVV_VEC_PORT=0 → 回落 IQ_P_BR（P1 现状：vset 走 P3），与今天逐位相同。
      FU_BR, FU_CSR, FU_SYS:   return IQ_P_BR;
      // 只有「分区实例 + 第 9 口」都就绪（RVV_VEC_PART_READY）才映射到 IQ_P_VEC；
      // 否则回落 IQ_P_BR，避免越界索引一个不存在的分区。
      // S2：`is_vset`（vset 族）**恒走 IQ_P_BR/P3**——它的完成边界在 ex_sys 的
      //   vecop 路径（serializing + ROB head 才 fire + 写 vec_ctrl 状态），
      //   不进向量执行核。
      FU_VEC:                  return (is_vset) ? IQ_P_BR :
                                  (openpif_params_pkg::RVV_VEC_PORT &&
                                   openpif_params_pkg::RVV_VEC_PART_READY)
                                      ? IQ_P_VEC : IQ_P_BR;
      FU_FPU, FU_FMA, FU_FDIV: return IQ_P_FP;
      default:                 return IQ_P_MEM;
    endcase
  endfunction

endpackage
