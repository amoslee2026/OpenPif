// openpif_rename_pkg.sv — rename / dispatch 内部类型与常量
//
// 只放本 block 内部（rename ↔ dispatch ↔ rob 顶层）使用的派生常量和小函数；
// 跨 block 的字段契约仍由 `openpif_types_pkg` 的 `uop_t` / `rob_entry_t` 定义
// （spec/design/microarch/interface.md §4–§5）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3/§4
// @spec-ref spec/design/microarch/interface.md §2
package openpif_rename_pkg;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam int LANES  = CORE_WIDTH;      // 6：decode/rename/dispatch 组宽
  localparam int CHK_N  = RAT_CHECKPOINTS; // 4 个 checkpoint
  localparam int CHK_W  = $clog2(CHK_N);   // 2
  localparam int CHK_SEQ_W = $clog2(CHK_N);

  localparam int RAT_N   = 32;                          // 架构寄存器数
  localparam int RAT_W   = PREG_W;                      // 9
  localparam int CK_W    = 2 * RAT_N * RAT_W;           // 576 b（int 32 + fp 32）
  localparam int ZERO_PREG = 0;                         // x0 固定零物理寄存器

  localparam int FL_INT_DEPTH = PRF_INT_ENTRIES;        // 288 项数组
  localparam int FL_INT_FREE0 = 32;                     // 复位空闲 32..287 = 256 项
  localparam int FL_INT_COUNT = PRF_INT_ENTRIES - 32;
  localparam int FL_FP_DEPTH  = PRF_FP_ENTRIES;         // 160 项数组
  localparam int FL_FP_FREE0  = 32;
  localparam int FL_FP_COUNT  = PRF_FP_ENTRIES - 32;

  localparam int ROB_DEPTH = ROB_ENTRIES;               // 256
  localparam int ROB_EW    = ROB_W;                     // 8

  localparam logic [2:0] SEV_NONE = 3'd0, SEV_FREELIST = 3'd1, SEV_CKPT = 3'd2, SEV_FSM = 3'd3;

  // ROB 项（234 b，与 `rtl/mem` 的 ROB 阵列同宽）。
  // 与 `rob_entry_t` 的差异（已在报告里列为接口变更）：
  //   去掉 `vec_ctl[20:0]`（RVV 门控，M4 需要时扩宽阵列），新增 `dst_preg[8:0]`（am_rat 更新）
  //   与 `dst_is_fp`（old_preg 释放到正确域的 freelist）；余 11 b 保留。
  // `completed`/`exception`/`ser_done`/`fflags` 的权威副本在 openpif_rob 的触发器向量里
  // （广播式完成写不能走 6 个寻址写口），本结构中对应字段是分发快照。
  //
  // I-110（双目的，字宽仍 234）：`th.ldd` 的**第二整数目的**物理号 `dst_preg2` 9 b
  //   从 rsvd（7→3 b，借 4 b）与本结构的 `fflags`（5 b，**恒 0 且无人消费**：退休侧
  //   的 fflags 一律取 `fflags_q` 触发器权威副本，见 openpif_rob 的 `te.fflags`）
  //   挤出。第二目的的架构号沿用 `dst_arch[1]`、旧物理号沿用 `old_preg[1]`
  //   （这两个槽此前对整数指令恒 0，见 `openpif_rename` 的 `dst_preg_o[l][1]`）。
  typedef struct packed {
    logic [0:0]       rsvd;   // 1 b 保留（原 7 b：I-110 借 4 b 给 dst_preg2、PerfNext-20261129 借 1 b 给 br_checkpoint、1 b 给 ftq_id 的 epoch 位）
    logic [FTQ_ID_W-1:0] ftq_id;  // 取指组 id（含 epoch 位；从 rsvd 借 1 b，字宽仍 234）
    logic             is_vec;
    logic             ser_done;
    logic [4:0]       fflags_pending;
    logic             mem_wait_ack;
    logic [6:0]       sq_idx;
    logic [11:0]      csr_addr;
    logic [38:0]      exc_tval;
    logic [4:0]       exc_cause;
    logic             dbg_halt_boundary;
    logic             csr_illegal;
    logic [BR_ID_W-1:0] br_checkpoint;   // PerfNext-20261129：2→3 b（从 rsvd 借 1 b，字宽仍 234）
    logic             is_ebreak;
    logic             is_sret;
    logic             is_mret;
    logic             is_csr;
    logic             is_fence;
    // 原 `fflags[4:0]`（分发快照，恒 0；退休取 `fflags_q`）位置改为第二目的 preg。
    logic [8:0]       dst_preg2;
    logic             serializing;
    logic             is_branch;
    logic             store_committed;
    logic             is_store;
    logic             is_load;    // uop.is_load 快照（退休侧 LSU load-commit 通知；从 rsvd 借 1 b）
    logic [2:0][8:0]  old_preg;
    logic [2:0][4:0]  dst_arch;
    logic [7:0]       rob_tag;
    logic [31:0]      inst;
    logic [38:0]      pc;
    logic             exception;
    logic             completed;
    logic             valid;
    logic             dst_is_fp;
    logic [8:0]       dst_preg;
  } rob_word_t;

  // ROB 阵列字 → 跨 block 的 `rob_entry_t`（vec_ctl 在 M1–M3 门控，恒 0）。
  // `rsvd` 与 `dst_preg`/`dst_is_fp` 只被 ROB 的 am_rat 路径使用，本转换不消费，故局部豁免。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic rob_entry_t word_to_entry(input rob_word_t w);
    rob_entry_t e;
    e.valid             = w.valid;
    e.completed         = w.completed;
    e.exception         = w.exception;
    e.pc                = w.pc;
    e.inst              = w.inst;
    e.rob_tag           = w.rob_tag;
    e.dst_arch          = w.dst_arch;
    e.old_preg          = w.old_preg;
    e.is_store          = w.is_store;
    e.is_load           = w.is_load;
    e.store_committed   = w.store_committed;
    e.is_branch         = w.is_branch;
    e.serializing       = w.serializing;
    // I-110：`rob_word_t` 的 `fflags` 快照位已改作 `dst_preg2`（见该结构注释）；
    // 退休侧真正消费的 fflags 由 openpif_rob 用 `fflags_q` 覆盖，这里给 0。
    e.fflags            = 5'd0;
    e.is_fence          = w.is_fence;
    e.is_csr            = w.is_csr;
    e.is_mret           = w.is_mret;
    e.is_sret           = w.is_sret;
    e.is_ebreak         = w.is_ebreak;
    e.br_checkpoint     = w.br_checkpoint;
    e.csr_illegal       = w.csr_illegal;
    e.dbg_halt_boundary = w.dbg_halt_boundary;
    e.exc_cause         = exc_cause_e'(w.exc_cause);
    e.exc_tval          = w.exc_tval;
    e.csr_addr          = w.csr_addr;
    e.sq_idx            = w.sq_idx;
    e.mem_wait_ack      = w.mem_wait_ack;
    e.fflags_pending    = w.fflags_pending;
    e.ser_done          = w.ser_done;
    e.is_vec            = w.is_vec;
    e.vec_ctl           = '0;
    return e;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 目的寄存器**域**判定（I-10b）：由目的寄存器类决定，不由 `fu`/opcode 家族决定。
  //   1) `fu == FU_FPU` 里只有「结果写整数寄存器」的四类微操作是整数目的：
  //      FP_CMP（feq/flt/fle）、FP_CLASS（fclass）、FP_MV_XF（fmv.x.*）、
  //      FP_CVT_F2I（fcvt.{w,wu,l,lu}.*）—— 其余（算术/√/符号注入/FCVT_FF/
  //      FP_CVT_I2F/FP_MV_FX）都是 fp 目的；
  //   2) FU_FMA / FU_FDIV 全部是 fp 目的；
  //   3) LOAD-FP（flh/flw/fld）用 decode 打好的 `uop.is_fp`（I-10c）判，`fu` 在这里
  //      是访存类，按家族判会把 flw/fld 当整数目的；STORE-FP 的返回值是 1（`is_fp`
  //      直接透传），但它的目的域由 `has_dst(arch, is_fp, is_store)` 的 `is_store`
  //      判掉（I-67），不会分配 preg；
  //   4) 其它一律整数目的。
  // 旧实现按 `fu ∈ {FPU,FMA,FDIV}` 判 fp，把 feq/flt/fle/fclass/fmv.x/fcvt.f2i 也
  // 当成 fp 目的：它们拿到 fp preg，而写回走 `fpu_int_wb_*`（整数口）⇒ 该 ROB 项
  // 永不完成，核在 ROB 头死锁（I-10b 实测 retired=8 停死）。
  // @agent-caution 判据必须是**目的类**而不是 `fu`：feq/fcvt.f2i 与 fadd 共用
  //   `FU_FPU`，两者唯一的区别在 `fp_op`。也不要按 `inst[6:0]` 判：RVC 的
  //   `c.fld/c.fsd` 在 `uop.inst` 里是 16 bit 原文（`uop.is_fp` 才是 decode 的口径）。
  // 形参只取三个判定字段（不用整条 `uop_t`）：函数按值传 struct 会让未使用的
  // 字段触发 UNUSEDSIGNAL（lint 基线），而这三个字段就是全部判据。
  function automatic logic dst_is_fp(input fu_e fu, input logic [4:0] fp_op,
                                     input logic is_fp_ldst);
    if (fu == FU_FPU)
      return !((fp_op == UOP_FP_CMP)    || (fp_op == UOP_FP_CLASS) ||
               (fp_op == UOP_FP_MV_XF)  || (fp_op == UOP_FP_CVT_F2I));
    if ((fu == FU_FMA) || (fu == FU_FDIV)) return 1'b1;
    return is_fp_ldst;
  endfunction

  // 源寄存器域改用 `openpif_types_pkg::src_is_fp()`（rename 与 IQ 共用一份，
  // 避免换名与唤醒两处判域漂移）。

  // 目的域是否有效。
  //   * 整数目的：dst_arch[0]==0 即 x0 ⇒ 无目的（零寄存器，写被丢弃）。
  //   * fp 目的（I-67）：f0 是**普通**寄存器（GCC 会用），arch 0 不是哨兵，
  //     必须分配/写回/释放 old_preg；只有「真的没有目的」的指令才是无目的，
  //     即 FP store（`is_store`，decode 的 has_rd=0 在这里只剩 dst_arch=0）。
  //     判据不能只看 dst_arch：FP store 的 dst_arch 也是 0，且它的 `dst_is_fp`
  //     为 1（`dst_is_fp()` 对 is_fp_ldst 直接返回 is_fp），漏掉 is_store 会把
  //     每条 fsd 当成 f0 写，在 RAT_FP[0] 上分配一个永不写回的 preg。
  function automatic logic has_dst(input logic [4:0] arch, input logic is_fp,
                                   input logic is_store);
    if (is_store) return 1'b0;
    return is_fp || (arch != 5'd0);
  endfunction

  // 带符号的 program-order 比较：a 比 b 老 ⇔ 8 位环绕差 (a-b) 为负。
  // 必须先把差截到 ROB_W 位再解释为有符号：零扩展后相减（9 位）在 ROB 环绕时
  // 会把 a=5 / b=250 判成 -245（"5 更老"），而程序序里 5 比 250 年轻。
  function automatic logic tag_older(input logic [ROB_W-1:0] a, input logic [ROB_W-1:0] b);
    return $signed(a - b) < 0;
  endfunction

  // a 比 b 年轻（flush 截断用；与 openpif_lsu_pkg::lsu_tag_younger 同语义）。
  function automatic logic tag_younger(input logic [ROB_W-1:0] a, input logic [ROB_W-1:0] b);
    logic [ROB_W-1:0] diff;
    diff = a - b;
    return (diff != '0) && !diff[ROB_W-1];
  endfunction

  // mret/sret 的架构编码（uop_t 没有 is_mret/is_sret 字段：改名/派发用 `inst` 判定，
  // types_pkg 补齐这两个字段前这是唯一的无损来源；ROB 的 rob_word_t 已带两位）。
  localparam logic [31:0] INST_MRET = 32'h3020_0073;
  localparam logic [31:0] INST_SRET = 32'h1020_0073;

  function automatic logic dec_mret(input logic [31:0] inst);
    return (inst == INST_MRET);
  endfunction

  function automatic logic dec_sret(input logic [31:0] inst);
    return (inst == INST_SRET);
  endfunction

  // ROB 环窗口判定：idx 落在 [head, tail) 内（tail/head 为扩展计数器）。
  function automatic logic in_rob_window(input int idx, input int head, input int tail);
    return ((idx - head) % ROB_DEPTH) < (tail - head);
  endfunction

endpackage
