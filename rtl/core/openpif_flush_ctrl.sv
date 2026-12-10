// openpif_flush_ctrl.sv — 单拍 redirect/flush 广播：跨源仲裁 + 各 block 扇出
//
// 职责
//   把 W1（retire）的 exception/interrupt/xret/CSR 强制重取/sfence.vma 与 E1 的
//   branch mispredict、W1 的 fence.i 汇总成**一条**广播，按固定优先级选源后寄存 1 拍
//   输出（寄存器输出 ⇒ 无跨模块组合环，脉宽恒为 1 拍），并扇出到：
//     frontend（redirect / trap redirect / fence.i 刷新）、rename（checkpoint 恢复或
//     am_rat 重建）、issue、exec、LSU（按 rob_tag 清年轻项）、BPU（restore/trap/表刷新）、
//     MMU（sfence.vma 失效握手、satp 全表失效）。
//
// 优先级（高 → 低，同拍只发一个源）
//   1. exception（W1，kind=10，含异常指令及更年轻项）
//   2. interrupt（W1，kind=10，全部未退休项）
//   3. mret/sret（W1，kind=10，重定向到 mepc/sepc）
//   4. CSR 写后强制重取（W1，kind=10，satp/mstatus/pmpcfg*）
//   5. sfence.vma（W1，kind=10 + MMU 失效脉冲）
//   6. branch mispredict（E1，kind=01，截断 tag > br_tag）
//   理由：1–5 都属于 W1 已提交指令，E1 的 mispredict 必然更年轻；同拍丢弃年轻源安全
//   （它本就在被截断集合内）。**同拍 W1-trap + E1-mispredict 的判定**就是「W1 全截断
//   胜、E1 丢弃」：只有一条广播（src=EXC/INTR、kind=10），mispredict 的 fe_redirect /
//   ren_br_resolve / bpu_restore 全部不置位（否则会把 BPU/RAT 回滚到被截断的年轻分支，
//   覆盖 trap 的全清）。BPU 侧同拍只做 `bpu_trap_flush`（历史整体复位）。
//   fence.i **是**一种 W1 flush 源（低优先级），但仍**逐拍 1:1 转发**它的两条单拍
//   副作用脉冲，见下。
//
// fence.i（W1）：两件事并行——
//   ① **flush 广播**（src=SRC_FENCEI，kind=10，tag=该提交组最后 tag，pc=fence_pc+4）：
//      squash 比 fence 年轻的所有已取/已重命名指令，并把取指重定向到 fence_pc+4。
//      这是 fence.i 语义（「后续指令必须重取」）的必要条件：更年轻的指令可能在
//      patch 生效前就被取进 ibuf/rename，只清前端 + 失效 L1I 不足以让它们重取。
//      优先级：**高于**同拍 E1 mispredict（fence 更老；否则 fence 与分支之间的指令
//      不被清掉），**低于**其它 W1 源（trap/xret/CSR/sfence 各自全清并给自己的 PC）。
//      广播槽被占时进 1 项 pending，不丢。
//   ② **副作用脉冲** `fe_fence_i_flush_o`/`bpu_fence_i_o`（输入的 1 拍寄存）：
//      前端 L1I tag sweep（§frontend.md 3.1）与 BPU I-cache/uBTB 失效，任何仲裁结果
//      下都不丢；背靠背两条 fence.i 必须是连续两拍脉冲——用 `&& !prev` 去重会把第二
//      拍吞掉（M-13），故这里只寄存、不去重。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位、同步释放低有效 `rst_n`。所有输出都是寄存器或寄存器
//   派生，源输入到任何输出都至少一级 flop。
//
// 关键不变量
//   I-1 输出广播 `flush_valid_o` 恒为 1 拍；输入源要求是 W1/E1 的单拍脉冲。
//   I-2 `flush_tag_o`：kind=01 为分支 `rob_tag`；kind=10 为「最后一条已提交项的 tag」，
//       下游用「比 base 年轻」比较，正好保留已提交项、清掉未提交项。
//   I-3 `mmu_sfence_valid_o` 是保持式握手（直到 `sfence_ready_i`），va/asid/all 在接收
//       时锁存；它不经仲裁，即使同拍更高优先源取胜也不会丢失效。
//   I-4 广播占用拍到达的 **mispredict** 被丢弃（比同拍 W1 事件年轻，必在截断集合内）；
//       **W1 源不能被丢**（指令已提交），故先存入 1 项 pending，下一拍优先播出；
//       启动 pending 的同一拍再到的 W1 源会重新装入 pending（不随消费一起清掉）。
//       `w1_ack_o` 只在 W1 源真正播出时置位，`retire` 用它清 hold，保证延迟播出期间
//       ROB 不前进（否则下一组会越过待处理的全截断）。
//   I-5 fence.i 作为低优先级 W1 flush 源占广播槽（squash 年轻指令 + 重定向 pc+4），
//       但它的两条**副作用脉冲**（`fe_fence_i_flush_o`/`bpu_fence_i_o`）逐拍 1:1
//       转发、不占仲裁：连续两条 fence.i 产生连续两拍脉冲（不得去重，M-13）。
//       广播槽被占时 fence 进自己的 1 项 pending；pending 非空时新到的脉冲可丢弃
//       （它必在本次 flush 的截断集合里，会被重新取回并再次提交）。
//   I-6 全部输出由寄存器派生；源 → 输出至少一级 flop，跨模块无组合环。
//   I-7 同拍多源只产生一条广播，扇出集合由 `flush_src_o` 决定；W1 源（已提交）与
//       E1 mispredict 同拍时只有 W1 的扇出（含 BPU trap 复位），mispredict 的
//       restore/checkpoint 恢复一律不置位（M-14）。
//   I-8 BPU 回滚：mispredict 与 xret 都用 `bpu_restore_valid_o`+br_id（一次回滚）；
//       trap/中断以及 xret 还拉 `bpu_trap_flush_o`（squash 在飞样本 / 训练项）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §7（flush 源与恢复时序）、§7.1/§7.2
// @spec-ref spec/design/microarch/interface.md §1（flush 只来自 W1/E1）、§5
// @spec-ref spec/design/microarch/bpu.md §7（restore/trap/fence.i/satp 清空）
// @spec-ref spec/design/microarch/memory.md §12（sfence.vma 失效序列）
// @agent-caution `fe_redirect_way_o` 由分支单元的 I-cache 路预测携带；未接时前端按
//   默认路取指，不影响正确性但会多一次 miss。
module openpif_flush_ctrl
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_n,

    // ---- W1 源（openpif_retire；互斥单拍脉冲）-----------------------------
    input  logic              exc_valid_i,
    input  logic [7:0]        exc_tag_i,
    input  logic [BR_ID_W-1:0] exc_br_id_i,
    input  logic [VA_W-1:0]   exc_pc_i,

    input  logic              intr_valid_i,
    input  logic [7:0]        intr_tag_i,
    input  logic [VA_W-1:0]   intr_pc_i,

    input  logic              xret_valid_i,
    input  logic [7:0]        xret_tag_i,
    input  logic [BR_ID_W-1:0] xret_br_id_i,
    input  logic [VA_W-1:0]   xret_pc_i,

    input  logic              csr_flush_valid_i,
    input  logic [7:0]        csr_flush_tag_i,
    input  logic              csr_flush_satp_i,
    input  logic [VA_W-1:0]   csr_flush_pc_i,

    input  logic              sfence_valid_i,
    input  logic [7:0]        sfence_tag_i,
    input  logic [VA_W-1:0]   sfence_va_i,
    input  logic [15:0]       sfence_asid_i,
    input  logic              sfence_all_i,
    input  logic [VA_W-1:0]   sfence_pc_i,     // sfence 提交后的重取 PC

    input  logic              fence_i_valid_i,
    // I-593（fencei_op_q）：fence_i_valid_i 同拍子类位 —— 行类 icache CMO
    //（iva/ipa）时为 1。随 `fi_pulse_q` 一起寄存转发，`fe_fence_i_icmo_line_o=1`
    // 的那拍前端**不**启动整表 sweep（单行失效已由 ex_sys 在退休前做掉），
    // 只保留 flush 广播的 squash/重取副作用。
    input  logic              fence_i_icmo_line_i,
    input  logic [7:0]        fence_i_tag_i,
    // fence.i 之后的取指起点（= fence.i 的 pc + 4，retire 已寄存项算出）：
    // fence.i 作为低优先级 W1 flush 源做「squash 年轻指令 + 重定向到这里」。
    input  logic [VA_W-1:0]   fence_i_pc_i,

    // ---- E1 源（分支解析）-------------------------------------------------
    input  logic              br_misp_valid_i,
    input  logic [7:0]        br_misp_tag_i,
    input  logic [BR_ID_W-1:0] br_misp_br_id_i,
    input  logic [VA_W-1:0]   br_misp_pc_i,
    input  logic [2:0]        br_misp_way_i,

    // ---- 调试重定向（core_top 的 halt/resume FSM；最高优先）-----------------
    //   语义与 exc/intr 源**完全同形**（kind=FULL 全截断 + fe_trap_redirect +
    //   bpu_trap_flush + ren_flush_ext_valid）：调试进入/退出把在飞项清成"从未
    //   执行"、并把取指重定向到 dpc。tag 由 core_top 给"最后一条已提交项"。
    //   单拍脉冲；广播槽被占时进同一条 1 项 pending（不丢）。
    input  logic              dbg_valid_i,
    input  logic [7:0]        dbg_tag_i,
    input  logic [VA_W-1:0]   dbg_pc_i,

    // ---- MMU 失效握手 ------------------------------------------------------
    input  logic              sfence_ready_i,

    // ---- 统一广播（寄存器输出，1 拍）--------------------------------------
    output logic              flush_valid_o,
    output logic [1:0]        flush_kind_o,     // 01 = 部分（mispredict）；10 = 全截断
    output logic [7:0]        flush_tag_o,
    output logic [BR_ID_W-1:0] flush_br_id_o,
    output logic [2:0]        flush_src_o,
    output logic              w1_ack_o,         // 本拍广播源自 W1（给 retire 清 hold）
    output logic              redirect_valid_o,
    output logic [VA_W-1:0]   redirect_pc_o,

    // ---- frontend ----------------------------------------------------------
    output logic              fe_redirect_valid_o,
    output logic [VA_W-1:0]   fe_redirect_pc_o,
    output logic [BR_ID_W-1:0] fe_redirect_br_id_o,
    output logic [2:0]        fe_redirect_way_o,
    output logic              fe_trap_redirect_valid_o,
    output logic [VA_W-1:0]   fe_trap_redirect_pc_o,
    output logic              fe_fence_i_flush_o,
    // I-593：fe_fence_i_flush_o 同源子类位（fencei_op_q 寄存转发）
    output logic              fe_fence_i_icmo_line_o,

    // ---- rename ------------------------------------------------------------
    output logic              ren_flush_valid_o,
    output logic [1:0]        ren_flush_kind_o,
    output logic [7:0]        ren_flush_tag_o,
    output logic              ren_br_resolve_valid_o,
    output logic              ren_br_mispredict_o,
    output logic [BR_ID_W-1:0] ren_br_resolve_id_o,
    output logic              ren_flush_ext_valid_o,

    // ---- issue / exec / LSU ------------------------------------------------
    output logic              issue_flush_valid_o,
    output logic [7:0]        issue_flush_tag_o,
    output logic              issue_redirect_valid_o,
    output logic              exec_flush_o,
    output logic [7:0]        exec_flush_tag_o,
    output logic              lsu_flush_valid_o,
    output logic [7:0]        lsu_flush_tag_o,

    // ---- BPU ---------------------------------------------------------------
    output logic              bpu_restore_valid_o,
    output logic [BR_ID_W-1:0] bpu_restore_br_id_o,
    output logic              bpu_trap_flush_o,
    output logic              bpu_fence_i_o,
    output logic              bpu_satp_wr_o,

    // ---- MMU ---------------------------------------------------------------
    output logic              mmu_sfence_valid_o,
    output logic [VA_W-1:0]   mmu_sfence_va_o,
    output logic [15:0]       mmu_sfence_asid_o,
    output logic              mmu_sfence_all_o,
    output logic              mmu_satp_wr_o
);

  // 源编码
  localparam logic [2:0] SRC_NONE    = 3'd0;
  localparam logic [2:0] SRC_EXC     = 3'd1;
  localparam logic [2:0] SRC_INTR    = 3'd2;
  localparam logic [2:0] SRC_XRET    = 3'd3;
  localparam logic [2:0] SRC_CSR     = 3'd4;
  localparam logic [2:0] SRC_SFENCE  = 3'd5;
  localparam logic [2:0] SRC_MISP    = 3'd6;
  // 3'd7 = fence.i 的 W1 flush 源（I-83）。它 squash 年轻指令并重定向到 fence_pc+4；
  // 与旧的「只发脉冲」相比多占一个广播槽，但这是 fence.i 语义（后续指令必须重取）
  // 的必要条件。单拍 `fe_fence_i_flush_o`/`bpu_fence_i_o` 脉冲照旧（L1I sweep/BPU）。
  localparam logic [2:0] SRC_FENCEI  = 3'd7;

  localparam logic [1:0] KIND_PARTIAL = 2'b01;
  localparam logic [1:0] KIND_FULL    = 2'b10;

  // =====================================================================
  // 1) W1 源内部仲裁（异常 > 中断 > mret/sret > CSR 强制重取 > sfence.vma）
  //    W1 源是**已提交**指令的动作，绝不能丢；广播占用的拍先存入 1 项 pending。
  //    fence.i **不**进这条仲裁（它有自己的 pending 与更低的优先级，见 §2），但仍然
  //    占用广播槽：它的 flush 用 `fence_i_tag_i`（= 该提交组的最后 tag）截断年轻项。
  // =====================================================================
  logic            w1_sel_valid;
  logic [2:0]      w1_sel_src;
  logic [1:0]      w1_sel_kind;
  logic [7:0]      w1_sel_tag;
  logic [BR_ID_W-1:0] w1_sel_br_id;
  logic [VA_W-1:0] w1_sel_pc;
  logic            w1_sel_satp;

  always_comb begin
    w1_sel_valid = 1'b1;
    w1_sel_src   = SRC_EXC;
    w1_sel_kind  = KIND_FULL;
    w1_sel_tag   = exc_tag_i;
    w1_sel_br_id = exc_br_id_i;
    w1_sel_pc    = exc_pc_i;
    w1_sel_satp  = 1'b0;

    if (dbg_valid_i) begin
      // 调试重定向：最高优先（调试器要求"立即 halt"；它在退休边界采信，比任何
      // 同拍的 W1 动作都晚一拍，被它清掉的项会在 resume 后重放，例外不丢）。
      // 源编码复用 SRC_INTR：扇出集合与中断完全一致（全截断 + fe_trap_redirect +
      // bpu_trap_flush + ren_flush_ext_valid），不需要新的 src 编码/更宽的端口。
      w1_sel_src   = SRC_INTR;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = dbg_tag_i;
      w1_sel_br_id = '0;
      w1_sel_pc    = dbg_pc_i;
      w1_sel_satp  = 1'b0;
    end else if (exc_valid_i) begin
      // 最高优先：保持默认载荷
    end else if (intr_valid_i) begin
      w1_sel_src   = SRC_INTR;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = intr_tag_i;
      w1_sel_br_id = '0;
      w1_sel_pc    = intr_pc_i;
    end else if (xret_valid_i) begin
      w1_sel_src   = SRC_XRET;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = xret_tag_i;
      w1_sel_br_id = xret_br_id_i;
      w1_sel_pc    = xret_pc_i;
    end else if (csr_flush_valid_i) begin
      w1_sel_src   = SRC_CSR;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = csr_flush_tag_i;
      w1_sel_br_id = '0;
      w1_sel_pc    = csr_flush_pc_i;
      w1_sel_satp  = csr_flush_satp_i;
    end else if (sfence_valid_i) begin
      w1_sel_src   = SRC_SFENCE;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = sfence_tag_i;
      w1_sel_br_id = '0;
      w1_sel_pc    = sfence_pc_i;
    end else begin
      w1_sel_valid = 1'b0;
      w1_sel_src   = SRC_NONE;
      w1_sel_kind  = KIND_FULL;
      w1_sel_tag   = 8'd0;
      w1_sel_br_id = '0;
      w1_sel_pc    = '0;
      w1_sel_satp  = 1'b0;
    end
  end

  // pending：广播占用拍时暂存本拍 W1 源（下一拍优先播出）
  logic            wp_valid_q;
  logic [2:0]      wp_src_q;
  logic [1:0]      wp_kind_q;
  logic [7:0]      wp_tag_q;
  logic [BR_ID_W-1:0] wp_br_id_q;
  logic [VA_W-1:0] wp_pc_q;
  logic            wp_satp_q;

  // =====================================================================
  // 2) 最终广播源：pending W1 > 本拍 W1 > mispredict > fence.i
  //    mispredict/fence.i 比同拍 W1 事件年轻，仲裁失败即丢弃（必在被截断集合内）。
  // =====================================================================
  logic            arb_valid;
  logic [2:0]      arb_src;
  logic [1:0]      arb_kind;
  logic [7:0]      arb_tag;
  logic [BR_ID_W-1:0] arb_br_id;
  logic [VA_W-1:0] arb_pc;
  logic [2:0]      arb_way;
  logic            arb_satp;

  // fence.i flush 的 1 项 pending 触发器（声明前移：下方仲裁块先用，
  // 语义/赋值见第 3 段的 fence.i pending 说明；纯位置移动）。
  logic            fp_valid_q;
  logic [7:0]      fp_tag_q;
  logic [VA_W-1:0] fp_pc_q;

  always_comb begin
    arb_valid = 1'b1;
    arb_src   = wp_src_q;
    arb_kind  = wp_kind_q;
    arb_tag   = wp_tag_q;
    arb_br_id = wp_br_id_q;
    arb_pc    = wp_pc_q;
    arb_way   = 3'd0;
    arb_satp  = wp_satp_q;

    if (wp_valid_q) begin
      // 已提交的 W1 动作优先播出（通常只延迟 1 拍）
    end else if (w1_sel_valid) begin
      arb_src   = w1_sel_src;
      arb_kind  = w1_sel_kind;
      arb_tag   = w1_sel_tag;
      arb_br_id = w1_sel_br_id;
      arb_pc    = w1_sel_pc;
      arb_satp  = w1_sel_satp;
    end else if (fp_valid_q || fence_i_valid_i) begin
      // fence.i 的 flush（I-83）：比 E1 mispredict **老**（同拍必须赢，否则 fence
      // 与分支之间的指令不被清掉、旧指令继续执行），比其它 W1 源年轻（trap/xret/
      // CSR/sfence 优先，它们各自会全清并给出自己的重定向 PC）。
      arb_src   = SRC_FENCEI;
      arb_kind  = KIND_FULL;
      arb_tag   = fp_valid_q ? fp_tag_q : fence_i_tag_i;
      arb_br_id = '0;
      arb_pc    = fp_valid_q ? fp_pc_q  : fence_i_pc_i;
      arb_satp  = 1'b0;
    end else if (br_misp_valid_i) begin
      arb_src   = SRC_MISP;
      arb_kind  = KIND_PARTIAL;
      arb_tag   = br_misp_tag_i;
      arb_br_id = br_misp_br_id_i;
      arb_pc    = br_misp_pc_i;
      arb_way   = br_misp_way_i;
      arb_satp  = 1'b0;
    end else begin
      arb_valid = 1'b0;
      arb_src   = SRC_NONE;
      arb_kind  = KIND_FULL;
      arb_tag   = 8'd0;
      arb_br_id = '0;
      arb_pc    = '0;
      arb_way   = 3'd0;
      arb_satp  = 1'b0;
    end
  end

  // =====================================================================
  // 3) 打拍：广播恒 1 拍；广播占用拍到达的 W1 源进 pending（不丢已提交动作）
  // =====================================================================
  logic            bcast_valid_q;
  logic [2:0]      bcast_src_q;
  logic [1:0]      bcast_kind_q;
  logic [7:0]      bcast_tag_q;
  logic [BR_ID_W-1:0] bcast_br_id_q;
  logic [VA_W-1:0] bcast_pc_q;
  logic [2:0]      bcast_way_q;
  logic            bcast_satp_q;
  logic            fi_pulse_q;
  logic            fi_line_q;      // I-593：fencei_op_q（行类 icache CMO 子类位）
  logic            launch;        // 本拍启动一条新广播（空闲且仲裁有源）
  logic            wp_consumed;   // 本拍启动的广播源来自 pending
  logic            wp_set;        // 本拍要把新的 W1 源写入 pending

  // ---- fence.i flush 的 1 项 pending -------------------------------------
  // `fence_i_valid_i` 是 retire 的单拍脉冲（retire 已因它拉 w1_hold，下一组不会提交），
  // 但广播槽可能正被别的源占用 ⇒ 必须暂存，否则「squash + 重取 fence_pc+4」丢失。
  // pending 非空时新到的 fence.i 脉冲直接丢弃：它必在本次 flush 的截断集合里，会被
  // 重新取回并再次提交（幂等）。
  // 触发器 fp_valid_q/fp_tag_q/fp_pc_q 已在第 2 段（仲裁块）之前声明。
  logic            fp_launch;     // 本拍播出的广播源是 fence.i
  logic            fp_take_new;   // 本拍新到的 fence.i 需要进 pending
  logic            fp_keep;       // pending 仍未播出，保持

  assign fp_launch   = launch && (arb_src == SRC_FENCEI);
  assign fp_take_new = fence_i_valid_i && !fp_launch && !fp_valid_q;
  assign fp_keep     = fp_valid_q && !fp_launch;

  assign launch      = !bcast_valid_q && arb_valid;
  assign wp_consumed = launch && wp_valid_q;
  // 本拍由 w1 选择器直接播出的源**不**再进 pending；只有「本拍拿不到广播槽」的
  // W1 源（广播占用拍、或正在启动 pending 时又到的新源）才暂存。
  assign wp_set      = w1_sel_valid && !(launch && !wp_consumed);

`ifdef SIM
  // pending 溢出只在仿真断言里用；不参与硬件（1 项 pending 的容量由 retire 的
  // `w1_hold` 保证够用，见下方注释）。
  logic wp_overflow;
  assign wp_overflow = w1_sel_valid && wp_valid_q && !wp_consumed && !launch;
`endif

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      bcast_valid_q <= 1'b0;
      bcast_src_q   <= SRC_NONE;
      bcast_kind_q  <= KIND_FULL;
      bcast_tag_q   <= 8'd0;
      bcast_br_id_q <= '0;
      bcast_pc_q    <= '0;
      bcast_way_q   <= 3'd0;
      bcast_satp_q  <= 1'b0;
      wp_valid_q    <= 1'b0;
      wp_src_q      <= SRC_NONE;
      wp_kind_q     <= KIND_FULL;
      wp_tag_q      <= 8'd0;
      wp_br_id_q    <= '0;
      wp_pc_q       <= '0;
      wp_satp_q     <= 1'b0;
      fi_pulse_q    <= 1'b0;
      fi_line_q     <= 1'b0;
      fp_valid_q    <= 1'b0;
      fp_tag_q      <= 8'd0;
      fp_pc_q       <= '0;
    end else begin
      // ---- 广播寄存器：启动 / 恒 1 拍脉宽 ----
      bcast_valid_q <= launch;
      if (launch) begin
        bcast_src_q   <= arb_src;
        bcast_kind_q  <= arb_kind;
        bcast_tag_q   <= arb_tag;
        bcast_br_id_q <= arb_br_id;
        bcast_pc_q    <= arb_pc;
        bcast_way_q   <= arb_way;
        bcast_satp_q  <= arb_satp;
      end

      // ---- pending：1 项队列 ----
      //   * 广播占用拍到达的 W1 源进 pending（不丢已提交动作）；
      //   * 启动 pending 的同一拍又到一条 W1 源时重新装入（不能随 wp_valid 一起清掉，
      //     否则 retire 已进 hold，该动作永久丢失）；
      //   * 溢出（pending 满且未被消费又来一条 W1）由 SIM 断言报错：retire 的
      //     `w1_hold` 保证两个 W1 源至少间隔 ack，实际不可达。
      wp_valid_q <= wp_set || (wp_valid_q && !wp_consumed);
      if (wp_set) begin
        wp_src_q   <= w1_sel_src;
        wp_kind_q  <= w1_sel_kind;
        wp_tag_q   <= w1_sel_tag;
        wp_br_id_q <= w1_sel_br_id;
        wp_pc_q    <= w1_sel_pc;
        wp_satp_q  <= w1_sel_satp;
      end

      // ---- fence.i flush 的 pending ----
      fp_valid_q <= fp_take_new || fp_keep;
      if (fp_take_new) begin
        fp_tag_q <= fence_i_tag_i;
        fp_pc_q  <= fence_i_pc_i;
      end

      // ---- fence.i 副作用（BPU 定向失效 / L1I sweep）：逐拍 1:1 转发 ----
      // 这条脉冲与上面的 flush 广播**并行**：脉冲驱动 BPU 失效与前端 L1I tag sweep，
      // 广播负责 squash 年轻指令 + 重定向到 fence_pc+4。
      // 必须纯寄存转发（旧实现 `&& !fi_pulse_q` 会把背靠背的第二条吞掉，M-13）。
      fi_pulse_q <= fence_i_valid_i;
      // I-593：fencei_op_q —— 子类位与 pulse 逐拍 1:1 寄存转发（同 M-13 纯寄存）
      fi_line_q  <= fence_i_valid_i && fence_i_icmo_line_i;
    end
  end

`ifdef SIM
  // 断言：W1 源（已提交动作，含 trap/xret/CSR/sfence）不得因 pending 溢出而丢失。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && wp_overflow)
      $error("flush_ctrl: W1 source dropped (1-entry pending full)");
  end
`endif

  // =====================================================================
  // 3) MMU sfence 握手（保持到 ready）
  // =====================================================================
  logic            sf_pend_q;
  logic [VA_W-1:0] sf_va_q;
  logic [15:0]     sf_asid_q;
  logic            sf_all_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      sf_pend_q <= 1'b0;
      sf_va_q   <= '0;
      sf_asid_q <= '0;
      sf_all_q  <= 1'b0;
    end else if (sfence_valid_i) begin
      sf_pend_q <= 1'b1;
      sf_va_q   <= sfence_va_i;
      sf_asid_q <= sfence_asid_i;
      sf_all_q  <= sfence_all_i;
    end else if (sfence_ready_i) begin
      sf_pend_q <= 1'b0;
    end
  end

  // =====================================================================
  // 4) 广播与扇出（全部由寄存器派生）
  //
  //    每个源的完整扇出集合（M-14）：
  //      exc/intr：flush_valid + w1_ack + redirect + fe_trap_redirect + fe_trap_pc
  //                （前端据此 flush FTQ / disarm loopbuf / 重取）
  //              + ren_flush_ext_valid（rename 恢复 checkpoint / am_rat 重建）
  //              + issue/exec/LSU flush（按 tag 清年轻项）
  //              + bpu_trap_flush（BPU 历史整体复位）
  //      xret    ：同上（kind=10）但 BPU 侧为 `bpu_restore_valid + br_id`（GHR/RAS 回滚
  //                到该 xret 的 checkpoint）**并同时** `bpu_trap_flush`（squash 在飞
  //                样本 + SUQ kill-all 在飞训练项；xret 后无 SUQ 程序序可用）。
  //      csr/sfence：同 xret 的 flush 扇出（无 BPU 回滚口，见 @agent-caution）
  //      misp    ：flush_valid(kind=01) + fe_redirect + ren_br_resolve（checkpoint
  //                恢复）+ bpu_restore（GHR/RAS 回滚）+ issue/exec/LSU
  //      fence.i ：flush_valid(kind=10, tag=该提交组末 tag) + fe_trap_redirect(pc+4)
  //                + issue/exec/LSU 按 tag 清年轻项（squash 已取到的旧指令），
  //                **并同时** fe_fence_i_flush + bpu_fence_i（L1I tag sweep / BPU 定向
  //                失效）。比同拍 E1 mispredict 优先（fence 更老），比其它 W1 源低。
  // =====================================================================
  logic bcast_is_flush;
  assign bcast_is_flush = bcast_valid_q && (bcast_src_q != SRC_NONE);

  assign flush_valid_o  = bcast_is_flush;
  assign flush_kind_o   = bcast_kind_q;
  assign flush_tag_o    = bcast_tag_q;
  assign flush_br_id_o  = bcast_br_id_q;
  assign flush_src_o    = bcast_src_q;
  assign w1_ack_o       = bcast_is_flush &&
                          ((bcast_src_q == SRC_EXC) || (bcast_src_q == SRC_INTR) ||
                           (bcast_src_q == SRC_XRET) || (bcast_src_q == SRC_CSR) ||
                           (bcast_src_q == SRC_SFENCE) || (bcast_src_q == SRC_FENCEI));
  assign redirect_valid_o = bcast_is_flush;
  assign redirect_pc_o    = bcast_pc_q;

  // ---- frontend ----------------------------------------------------------
  assign fe_redirect_valid_o     = bcast_valid_q && (bcast_src_q == SRC_MISP);
  assign fe_redirect_pc_o        = bcast_pc_q;
  assign fe_redirect_br_id_o     = bcast_br_id_q;
  assign fe_redirect_way_o       = bcast_way_q;
  assign fe_trap_redirect_valid_o = bcast_is_flush && (bcast_src_q != SRC_MISP);
  assign fe_trap_redirect_pc_o   = bcast_pc_q;
  assign fe_fence_i_flush_o      = fi_pulse_q;
  assign fe_fence_i_icmo_line_o  = fi_line_q;

  // ---- rename ------------------------------------------------------------
  assign ren_flush_valid_o      = bcast_is_flush;
  assign ren_flush_kind_o       = bcast_kind_q;
  assign ren_flush_tag_o        = bcast_tag_q;
  assign ren_br_resolve_valid_o = bcast_valid_q && (bcast_src_q == SRC_MISP);
  assign ren_br_mispredict_o    = bcast_valid_q && (bcast_src_q == SRC_MISP);
  assign ren_br_resolve_id_o    = bcast_br_id_q;
  assign ren_flush_ext_valid_o  = bcast_is_flush && (bcast_src_q != SRC_MISP);

  // ---- issue / exec / LSU ------------------------------------------------
  assign issue_flush_valid_o    = bcast_is_flush;
  assign issue_flush_tag_o      = bcast_tag_q;
  assign issue_redirect_valid_o = bcast_is_flush;
  assign exec_flush_o           = bcast_is_flush;
  assign exec_flush_tag_o       = bcast_tag_q;
  assign lsu_flush_valid_o      = bcast_is_flush;
  assign lsu_flush_tag_o        = bcast_tag_q;

  // ---- BPU ---------------------------------------------------------------
  // restore 的 br_id 来自广播载荷：mispredict 用分支自身 br_id，xret 用该 xret 项
  // 的 checkpoint id（retire 已提供）。两者互斥（同拍只发一个源），BPU 一拍只回滚一次。
  // xret 额外拉 `trap_flush`（BPU 侧语义 = squash in-flight：屏蔽在飞样本的 GHR/ih
  // 更新并让 SUQ kill-all 在飞训练项），因为 xret 之后的 E1 解析全在错误路径上，
  // 且没有 SUQ 程序序（`i_restore_seq`）可用。这是 RtlBpuFix 的 bpu_top 契约。
  // @agent-caution 因 xret 拉 `trap_flush`，与该广播同拍解析的 E1 分支会被**故意**
  //   从 PMU 计数与 GHR/RAS 更新中丢弃——那是 post-xret 的错误路径，属预期 squash；
  //   后续不要把它当「PMU 丢事件」去"修"成补一个 PMU 脉冲。
  //   反过来：trap/中断**不**回滚 RAS/GHR（trap 之前的在飞分支仍在架构路径上），
  //   csr 写不改变控制流（不回滚、不 flush），satp/sfence 走 `bpu_satp_wr` 专用清空，
  //   fence.i 只走 `bpu_fence_i`——这四类都**不要**加 restore/trap_flush。
  assign bpu_restore_valid_o = bcast_valid_q &&
                               ((bcast_src_q == SRC_MISP) || (bcast_src_q == SRC_XRET));
  assign bpu_restore_br_id_o = bcast_br_id_q;
  assign bpu_trap_flush_o    = bcast_is_flush &&
                               ((bcast_src_q == SRC_EXC) || (bcast_src_q == SRC_INTR) ||
                                (bcast_src_q == SRC_XRET));
  assign bpu_fence_i_o       = fi_pulse_q;
  assign bpu_satp_wr_o       = bcast_is_flush && (bcast_src_q == SRC_CSR) && bcast_satp_q;

  // ---- MMU ---------------------------------------------------------------
  assign mmu_sfence_valid_o = sf_pend_q;
  assign mmu_sfence_va_o    = sf_va_q;
  assign mmu_sfence_asid_o  = sf_asid_q;
  assign mmu_sfence_all_o   = sf_all_q;
  assign mmu_satp_wr_o      = bcast_is_flush && (bcast_src_q == SRC_CSR) && bcast_satp_q;

endmodule
