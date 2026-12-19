// openpif_iq.sv — 发射队列：5 个分区（ALU48/MULDIV16/BR64/FP40/MEM96×203 b + side-band）
//
// 结构（backend.md §3）
//   每个分区 = 1 个 `rtl/mem` 阵列（203 b 表项）+ 触发器活状态：
//     valid_q[DEPTH]、rdy0/1/2_q[DEPTH]、sp0/1/2_q[DEPTH]（源 preg 影子，供唤醒匹配）、
//     rt_q[DEPTH]（rob_tag 影子，供单拍 flush 比较与 rank 选择）；
//     CSR/SYS/FP 的语义 side-band（`iq_sb_t`）也在这里，见 openpif_issue_pkg 文件头。
//   为什么影子在触发器：wakeup 是广播（同拍可唤醒任意多项），阵列只有 6 个寻址写口，
//   结构上无法承载；flush 也要 1 拍清空窗口外全部项。该状态属控制/唤醒类，与 ROB 的
//   valid_q 同类。已在报告中列为需要的 rtl-mem 行（IQ_TAG：DEPTH×35，6W + 全项匹配）。
//
// 分配（最低空闲槽优先，无 tail 指针）
//   DEPTH 非 2 的幂（48/40/96），环形 tail 指针在 DEPTH 处不自然回绕；更重要的是
//   OoO 发射/flush 会在任意位置留下空洞，单指针「从 tail 连续写」要么越界丢项、要么
//   覆盖 tail 之后仍有效的项，flush 后还得回绕 tail。故本分区与 SQ 用同一规则：
//     写入槽 = 当前空闲位图里**第 k 个最低空闲槽**（k = 本拍本分区第 k 个 dispatch lane）；
//     `free_o` = 空闲槽数，并把本拍 `issue_fire` 的槽算作可用（同拍离队后立即可写；
//     dispatch 写口在 always_ff 中最后生效）。
//   这样空洞、环绕、flush 三种情况都不需要额外指针修复。
//
// 选择（I1，单拍）
//   ready = valid && rdy0 && rdy1 && rdy2（src_ready 的推测副本，唤醒置位）；
//   顺序 = 重插优先级（`pri_q`）→ **rob_tag 最小**（8 位有符号差，等价最老优先
//   = age matrix 的顺序，无需 13.4 Kb 矩阵）→ 槽号最小。
//   实现 = **发射秩**：每项与同类可发射项并行两两比较，rank = |{排在它前面的项}|，
//   口 p 取 rank == p 的项（one-hot）。旧实现是"每口一遍 DEPTH 级串行扫描 +
//   taken 掩码"（口 p 还依赖前面所有口），合成出 DEPTH×RP 级依赖链；微基准同
//   结构实测 1 577 ps（spec/design/timing_n6.md §2），秩映射 450 ps。语义逐位不变。
//   `issue_ready_i` 同拍确认离队：清 valid 位。
//   8 位差比较必须写成 `$signed(a-b)`（零扩展后相减再解释为有符号会退化成无符号比较，
//   ROB 环绕时会把年轻项判成最老）。flush 的「比 flush_tag 年轻」同理。
//
// 端口映射（8 个发射口）
//   P0–P2 = ALU 的 3 个读口；P3 = BR；P4 = MULDIV；P5 = FP；P6/P7 = MEM 的 2 个读口。
//   ALU 阵列第 4 个读口留给后续 4-ALU 配置（当前不接）。
//
// @spec-ref spec/design/microarch/backend.md §3.3/§3.4/§6
// @spec-ref spec/design/microarch/interface.md §6（I1 预算）
/* verilator lint_off DECLFILENAME */

module openpif_iq_part
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;
#(
    parameter int DEPTH  = 48,
    parameter int AW     = 6,
    parameter int RP     = 3,
    // side-band 只在能承载对应 uop 的分区实例化（BR: CSR/SYS，FP: FPU）
    parameter bit SB_SYS = 1'b0,
    parameter bit SB_FP  = 1'b0,
    // 操作选择子 side-band：SEL_W = 本分区承载的位数
    // （ALU 7 / MULDIV 5 / BR 4 / FP 9 / MEM 16 = sq_idx+lq_idx+fp_fmt）。SEL_EN=0
    // 的分区不写存储体；为避开零宽向量 SEL_W 仍取 1，该位被常量折叠。
    parameter int SEL_W  = 1,
    parameter bit SEL_EN = 1'b0,
    // 保守内存序（只在 MEM 分区打开）：load 不得越过"更老的、尚未发射的 store"。
    // 本设计没有 MDP，store 的地址/数据只在 LSU 发射后才进 SQ；若允许 load 先发射，
    // 它会看不到这条更老的同地址 store，读到 L1D 旧值（I-30 实测：0x800034c0 的
    // load 越过 0x800034c4 的更老 store，读到 0x4b8a 而非 0x4bac）。
    // 这是 memory.md §4 的 MDP "conservative=1" 回退路径，属临时保守解：
    //   * 顺序键 = **dispatch 顺序**的 16 bit 计数器（dispatch 是程序序），
    //     与 rob_tag 无关；比较用 16 bit 模差（半窗 32768），因此不存在 8 bit
    //     rob_tag 的半窗歧义（歧义在 >32768 条指令驻留时才可能出现，实际不会）。
    //   * 更老的 store 被 flush（valid_q 清）时阻塞自然消失，load 不会饿死。
    //   * 代价：store 密集且 store 操作数晚就绪时 load 不能提前发射，牺牲部分
    //     memory-level parallelism；待真正的 MDP 落地后应删除。
    //   * **读侧判据**（I-82）：AMO/LR/SC 也是"读旧值"的访存，`is_store=1` 不代表
    //     可以对更老 store 乱序。decode 给 AMO 置 `is_store=1`（RMW 写侧），若门只挡
    //     `!is_store`，年轻 AMO 的 L1D 读旧值仍会越过尚未进 SQ 的更老 store
    //     （实测 `amoswap.w` 读到 0 而非 0x80000000）。故把 `amo_op != AMO_NONE`
    //     记为 `is_amo`，门控谓词为：
    //       block(i) = ∃j(valid_j ∧ store_j ∧ po_j < po_i) ∧ (¬store_i ∨ amo_i)
    //     即 load 与 AMO/LR/SC 的读都要等更老的 store 离开 IQ（进 SQ）。
    // STORE_ORDER deliberately left at default (1'b0): passing 1'b1 makes ISA_AMO __fail
    //   (FAIL 6554, 官方 18/1) because the conservative IQ gate is incompatible with the
    //   current AMO/SQ timing. Measured 2026-11-27; see plan/ongoing/ledger_review.tsv I-360.
    //   它的替代基底是 D-1 的 SO_GATE_EN 影子层（见下）。
    parameter bit STORE_ORDER = 1'b0,
    // D-1 A/B：`STORE_ORDER` 的**保守门开关**（影子/判据都保留，只旁路"挡"这一条）。
    //   1（默认）= 今天的语义；0 = 只保留影子与 `ord_st_*`，选择时不再挡 load
    //   （此时正确性依赖 LSU 的 I1 别名检查 `openpif_so_alias`，见
    //   `openpif_params_pkg::SO_FASTPATH`）。两者必须同波切换。
    parameter bit SO_GATE_EN  = 1'b1,
    // I-18 预测 side-band（只在 BR 分区打开）
    parameter int PRED_W  = 1,
    parameter bit PRED_EN = 1'b0,
    // I-10e：源域影子（只在可能有 FP 源的分区打开：FP/MEM）
    parameter bit SRC_FP_EN = 1'b0,
    // 同拍唤醒（load-use 前递的调度半边，见 openpif_issue_top 的 LD_USE_BYPASS）：
    // 置 1 时，本拍唤醒广播命中的源按"已就绪"参与选择，消费者在生产者写 PRF 的
    // **同一拍**发射；操作数由 exec_top 的 w5 前递保证（数据正确性不在本层）。
    // 只在承载整数消费者的分区打开（FP 分区没有对应前递）。
    parameter bit EARLY_WAKE = 1'b0,
    // E2 前递源（load-use 3→2）：LSU 在 load 的 M1 拍（= L1D 的 C 级响应拍）就
    // 给出整数 load 结果，比 w5 早一拍。置 1 时本分区把这两条 lane 也当成"本拍
    // 就绪"；操作数由 exec_top 的 E2 读口前递给出。只有 EARLY_WAKE=1 才有意义。
    parameter bit E2_WAKE = 1'b0,
    // MUL 早一拍（I-506/I-507）：w4（MDU）写回**当拍**的消费者也按就绪参与选择。
    // **独立 tag**（不复用 w5 的 `wake_early_i`）：w4 与 w5 的写回经常同拍
    // （mul wb 占 6% 拍 × LSU load 写回密度高），单 tag mux 会让 w4 抢走 w5 的
    // load-use 同拍唤醒（把 I-502 的收益还回去）。数据由 exec_top 的 w4 读口前递
    // 给出（`MUL_W4_BYPASS`，本层不碰数据）。只在 ALU 分区打开（消费者 96.9%）。
    parameter bit MUL_W4_WAKE = 1'b0,
    // 累加数早唤醒（I-584 / gate G-ISA-XA-2）：CustMac 的累加数（`src_preg[2]`）
    // 只需在 **M1 之前**到齐（`openpif_mul` 有 E2 捕获 / M1 输入两个晚旁路窗口），
    // 因此 MAC 类条目可以在生产者**发射后 1 拍**就置 `rdy2`（比 w4 写回拍早 2 拍），
    // 从而兑现手册「累加数相关性 1 周期」。**只置 src2、只对 MAC 条目**
    // （`sel_q` 的 mdu_op ∈ 16..21）—— CMOV（22/23）的第三源在 E1 就要用，必须排除。
    parameter bit ACC_LATE_WAKE = 1'b0,
    // S2/M4：向量分区的**程序序发射门**。VR 不重命名 ⇒ 若允许乱序出队，一条
    // 「源未就绪的老项」后面的年轻项会先写 VR，老项再读到新值（WAR/WAW 都
    // 无重命名兜底）。置 1 后分区只放行**最老有效项**（按 rt_q 年龄序）：
    // 它未就绪（源未到/执行面拒绝）时整个分区都不出队。
    // 只配单发射（RP=1）分区使用。
    parameter bit VEC_ORDER_EN = 1'b0,
    // A-232（th.fma.acc）：FP 累加早唤醒。生产者（P5 被 FPU 接收的 FMA）在接收后 7 拍
    // 广播 dst preg 时，只把本分区 `th.fma.acc` 条目的 **src3** 置就绪；数据由
    // `openpif_fp_fma_pipe` 的写回历史旁路在 E5 取。只开 FP 分区。
    parameter bit FP_ACC_WAKE = 1'b0,
    // RVV S3 顺序：本分区是否导出「最老未发射的向量访存项」（向量分区开）
    parameter bit VEC_MEM_TAG = 1'b0,
    // RVV S3 顺序：本分区是否消费「更老的向量访存屏障」（MEM 分区开）
    parameter bit VEC_BLK_EN = 1'b0
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // dispatch（本分区的 lane 子集，lane 序保持）
    input  logic [5:0]                  disp_valid_i,
    input  openpif_issue_pkg::iq_entry_t [5:0] disp_entry_i,
    input  openpif_issue_pkg::iq_sb_t    [5:0] disp_sb_i,
    input  logic [5:0][SEL_W-1:0]       disp_sel_i,
    input  logic [5:0][PRED_W-1:0]      disp_pred_i,
    // 每个源的寄存器域（1 = fp）；只有 SRC_FP_EN 的分区把它存进影子
    input  logic [5:0][2:0]             disp_src_fp_i,
    // wakeup 广播（8 条）
    input  logic [7:0][8:0]             wake_tag_i,
    input  logic [7:0]                  wake_ok_i,
    // 同拍唤醒（EARLY_WAKE=1 才使用）：**单 bit** —— 唯一的同拍前递源是"本拍
    // LSU 整数写回 lane（w5）确实在写 PRF"，故不需要 8 位掩码（也把整条写回
    // 向量从选择逻辑的组合图里摘出去，见 issue_top 的 `wake_early`）。
    input  logic                        wake_early_i,
    // E2 前递源（E2_WAKE=1 才使用）：{valid, tag} × 2 lane，比 w5 早一拍。
    input  logic [1:0]                  wake_e2_ok_i,
    input  logic [1:0][8:0]             wake_e2_tag_i,
    // MUL 早一拍（MUL_W4_WAKE=1 才使用）：w4 的 {valid, preg}，**独立于 w5 的
    // `wake_early_i`**（同拍两条广播各自生效，互不抢占）。valid 已由 issue_top
    // 用 exec 的写使能（`exec_bypass_valid[4]`，含 flush/死代门控）产生。
    input  logic                        wake_early_mul_i,
    input  logic [8:0]                  wake_early_mul_tag_i,
    // 累加数早唤醒（ACC_LATE_WAKE=1 才使用）：生产者**发射后 1 拍**广播其 dst preg，
    // 只把 MAC 条目的 `src2`（累加数）置就绪。见 openpif_issue_top 的
    // `wake_acc_ok/tag`（源=IQ 自己的 P4 发射历史，一级触发器）与 openpif_mul 的
    // 两个晚旁路窗口（E2 捕获 / M1 输入）。
    input  logic                        wake_acc_ok_i,
    input  logic [8:0]                  wake_acc_tag_i,
    // FP 累加早唤醒（FP_ACC_WAKE=1 才使用）：生产者**接收后 7 拍**广播其 dst preg，
    // 只把 `th.fma.acc` 条目的 src3 置就绪（见 openpif_issue_top 的
    // `fp_acc_wake_v_q` 与 `openpif_fp_fma_pipe` 的 E5 写回历史旁路）。
    input  logic                        wake_fp_acc_ok_i,
    input  logic [8:0]                  wake_fp_acc_tag_i,
    // ---- BE-01（backend.md §6.3/§3.2）：三级 replay 的 IQ 侧 plumbing ----
    // 脉冲/cancel 都按 `src_preg` 匹配（与 wakeup 同一条比较路径，复用 ely/rdy 的
    // 命中形状），带域比较：int 源（fp*_q=0）命中即生效——脉冲 tag 的域由 issue_top
    // 从 `disp_uop` 的 dst_preg 重建，与 fp 写口同号段，域比较防误醒。
    //   * pulse_ok/tag：第 2 级「优先级重插 + 重醒」。命中项 rdy*=1（重醒）且
    //     pri_q[i]<=1（下拍优先抢端口）。tag 是本拍离队项 dst_preg 的同源广播。
    //   * cxl_ok/tag：第 1 级 cancel（deadline 未到）。命中项 rdy*=0（撤就绪、项留
    //     在 IQ）；若本拍它已被某口 grant（sel_idx 命中同一 tag），fire 被压住
    //     （grant_ack=0 撤回的同拍形式）。
    // 两路都由 issue_top 逐分区下发（tag 同源 `wake_tag_i` 的 9 b preg 口径）。
    input  logic                        pulse_ok_i,
    input  logic [8:0]                  pulse_tag_i,
    input  logic                        cxl_ok_i,
    input  logic [8:0]                  cxl_tag_i,
    // 每个 dispatch lane 的 replay_pri 快照（BE-01 第 2 级的活副本初值：重插项
    //   的 `u.replay_pri[0]=1`）。openpif_iq 顶层按 lane 算好位掩码传下来。
    input  logic [5:0]                  disp_pri_i,
    // flush / redirect
    input  logic                        flush_valid_i,
    input  logic [7:0]                  flush_tag_i,
    // D-1：`has_ead_q` 的回执（"SQ 真的接收了这笔早期地址写"）。rob_tag 匹配
    //   —— IQ 已有 `rt_q` 影子，零新增存储；清零点与 `valid_q` 同寿命。
    input  logic                        ead_ack_valid_i,
    input  logic [7:0]                  ead_ack_rt_i,
    // D-1：确认拍该槽"地址已知"视图位（SQ `ead_ack_view_o`；SIM 收敛断言参照，
    //   RTL 语义不消费 —— 抓"确认在、视图不在"：影子提前置位或写被吞）
    input  logic                        ead_ack_view_i,
    // ---- RVV S3：向量访存的程序序屏障 ------------------------------------
    // 向量访存（vle*/vse*）不占 SQ/LQ，标量侧的 store→load 转发/别名检查看不到
    // 它；而它的元素是立即可见的架构副作用 ⇒ **比它年轻的标量 mem op 不得先发**。
    // `vblk_v_i/vblk_tag_i` = 更老的向量访存项（VU 在飞 或 本 IQ 向量分区里最老
    // 未发射项）；本分区只用它挡更年轻的候选。
    input  logic                        vblk_v_i,
    input  logic [7:0]                  vblk_tag_i,
    // 本分区最老未发射的向量访存项（`VEC_MEM_TAG=1` 时有意义；供 MEM 分区当屏障）
    output logic                        vmem_pend_v_o,
    output logic [7:0]                  vmem_pend_tag_o,
    // 状态
    output logic [6:0]                  free_o,
    // 发射
    output logic [RP-1:0]               issue_valid_o,
    input  logic [RP-1:0]               issue_ready_i,
    output logic [RP-1:0][7:0]          issue_tag_o,
    output openpif_issue_pkg::iq_entry_t [RP-1:0] issue_entry_o,
    output openpif_issue_pkg::iq_sb_t    [RP-1:0] issue_sb_o,
    output logic [RP-1:0][SEL_W-1:0]    issue_sel_o,
    output logic [RP-1:0][PRED_W-1:0]   issue_pred_o,
    // PMU：本拍存在"源的生产者是在飞 load 且未就绪"的项（load-use 停顿拍）
    output logic                        o_evt_lduse
);


  // 8 位 program-order 差（在飞 ≤ 256 项）⇒ 最老 = 最小 rob_tag。
  // 必须先把差截到 8 b 再解释为有符号（零扩展后相减会退化成无符号比较）。
  function automatic logic older(input logic [7:0] a, input logic [7:0] b);
    return $signed(a - b) < 0;
  endfunction

  // a 比 b 年轻（flush 用）：a - b 的 8 位差为正。
  function automatic logic younger(input logic [7:0] a, input logic [7:0] b);
    return $signed(a - b) > 0;
  endfunction

  // STORE_ORDER 的程序序比较：16 bit 模差 < 2^15 判 a 比 b 老。
  function automatic logic po_older(input logic [15:0] a, input logic [15:0] b);
    automatic logic [15:0] d = b - a;
    return (d != 16'd0) && !d[15];
  endfunction

  logic [DEPTH-1:0]    valid_q;
  logic [DEPTH-1:0]    is_store_q;   // STORE_ORDER 的 store 影子（dispatch 同拍写）
  logic [DEPTH-1:0]    is_amo_q;     // STORE_ORDER：AMO/LR/SC 的"读旧值"影子（I-82）
  logic [DEPTH-1:0][15:0] po_q;      // STORE_ORDER 的 dispatch 顺序键（程序序）
  // VEC_ORDER_EN（S2）：分区最老有效项；选择条件里用它只放行最老项。
  logic                ordv_valid;
  logic [7:0]          ordv_tag;
  logic [15:0]         po_cnt_q;
  logic [DEPTH-1:0]    rdy0_q, rdy1_q, rdy2_q;
  logic [DEPTH-1:0][8:0] sp0_q, sp1_q, sp2_q;
  // 源生产者类型影子（PMU load-use；随表项同槽写入，见 issue_pkg.src_cyc）
  logic [DEPTH-1:0]    ld0_q, ld1_q;
  logic [DEPTH-1:0][7:0] rt_q;
  // D-1：本项是否已有早期地址（IQ 本地 1 bit 影子，零 mux 进选择锥）
  logic [DEPTH-1:0]    has_ead_q;
  // BE-01：本项的发射优先级活副本（重插项置 1、发射/flush/dispatch 清 0）。
  //   与 valid_q 同寿命的触发器影子（I-3：活状态权威副本在 flop，阵列字里只是
  //   dispatch 快照）。选择锥里它压过年龄序（见 sel 段），发射口用它在
  //   issue_entry_o 上覆盖回表项快照。
  logic [DEPTH-1:0]    pri_q;
  // RVV S3：本项是不是向量访存（fu=FU_VEC 且 imm 的 op 选择子 = OP_VMEM）。
  // 只被 `VEC_MEM_TAG` 分区读；其余分区写 0（参数折叠），故显式豁免 UNUSEDSIGNAL。
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DEPTH-1:0]    is_vmem_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [5:0]          disp_is_vmem;

  // ---- 阵列 ---------------------------------------------------------------
  logic [5:0][6:0]     arr_wr_addr;
  logic [5:0][202:0]   arr_wr_data;
  logic [3:0][6:0]     arr_rd_addr;
  logic [3:0][202:0]   arr_rd_data;

  // 只有**真的分到槽**的 lane 才写（`wr_ok`，见下面的分配扫描）：空槽不足时
  // `wr_idx` 的默认值 0 会把最老的活项（通常是 ROB head）覆盖掉 ⇒ ROB 项永久
  // 缺 IQ 项 ⇒ 死锁（perf/issueperf 在 CoreMark i10 上实测：取指异常 uop 洪流
  // 让 ALU 分区超发，覆盖了 head 的槽）。信用账目必须由 rename 侧保证，
  // 这里只保证"绝不清掉别人的项"，并由 SIM 断言把违约叫出来。
  logic [5:0] arr_wr_en;

  openpif_issue_arr #(.DEPTH(DEPTH)) u_arr (
      .clk_i (clk_i),
      .rd_addr_i (arr_rd_addr), .rd_data_o (arr_rd_data),
      .wr_en_i (arr_wr_en), .wr_addr_i (arr_wr_addr), .wr_data_i (arr_wr_data)
  );

  // ---- dispatch 写地址：第 k 个最低空闲槽（并行秩映射，无跨槽依赖）--------
  // 旧实现是"槽号升序单遍扫描 + 运行 lane 指针"：槽 b 的判定要等槽 b-1 的指针，
  // 合成出 DEPTH 级依赖链（与 rename_alloc v1 的 FFS 弹出链同病，块级实测
  // 1.544 ns / 非架构必然，见 spec/design/timing_n6.md §2）。这里改成秩映射：
  //   slot_rank[b] = |{b' < b | avail[b']}|            （并行前缀和，log2(DEPTH) 级）
  //   lane_rank[l] = |{l' < l | disp_valid_i[l']}|    （6 lane，小串行可忽略）
  //   wr_idx[l]    = 唯一满足 avail[b] && slot_rank[b] == lane_rank[l] 的 b
  // 语义逐位不变：第 k 个**有效** dispatch lane 拿第 k 个最低空闲槽（lane 序），
  // 空槽不足时后面的 lane 不写（wr_ok=0，绝不覆盖活项）。本拍离队的槽仍视为可用
  // （同拍写口在该槽位最后一次生效）。
  logic [5:0][AW-1:0] wr_idx;
  // 本 lane 是否分到槽（空槽不足时后面的 lane 不写，避免覆盖活项）
  logic [5:0] wr_ok;
  // DC 要求「先声明后使用」（VER-956）：本拍离队掩码在下面的扫描里就要读
  logic [DEPTH-1:0] fire_mask;
  logic [DEPTH-1:0]          alloc_avail;   // 本拍可写的槽（空槽 ∪ 本拍离队槽）
  logic [DEPTH-1:0][AW-1:0]  slot_rank;     // 该槽之前（更低槽号）有多少可写槽
  logic [5:0][2:0]           lane_rank;     // 该 lane 之前有多少有效 dispatch lane
  // 前缀和中间级：Hillis–Steele，1/2/4/8/16/32/64 步各一级（DEPTH≤96）。
  // 位宽取 AW+1：DEPTH=16/32/64 时组内计数可达 DEPTH（AW 位会溢出 1）。
  localparam int PFX_W = AW + 1;
  logic [DEPTH-1:0][PFX_W-1:0] pfx_s0, pfx_s1, pfx_s2, pfx_s3, pfx_s4, pfx_s5, pfx_s6, pfx_s7;
  always_comb begin
    automatic logic [PFX_W-1:0] one = {{(PFX_W-1){1'b0}}, 1'b1};
    for (int i = 0; i < DEPTH; i++) begin
      alloc_avail[i] = !valid_q[i] || fire_mask[i];
      pfx_s0[i] = alloc_avail[i] ? one : {PFX_W{1'b0}};
    end
    for (int i = 0; i < DEPTH; i++) pfx_s1[i] = pfx_s0[i] + ((i >= 1)  ? pfx_s0[i-1]  : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s2[i] = pfx_s1[i] + ((i >= 2)  ? pfx_s1[i-2]  : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s3[i] = pfx_s2[i] + ((i >= 4)  ? pfx_s2[i-4]  : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s4[i] = pfx_s3[i] + ((i >= 8)  ? pfx_s3[i-8]  : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s5[i] = pfx_s4[i] + ((i >= 16) ? pfx_s4[i-16] : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s6[i] = pfx_s5[i] + ((i >= 32) ? pfx_s5[i-32] : {PFX_W{1'b0}});
    for (int i = 0; i < DEPTH; i++) pfx_s7[i] = pfx_s6[i] + ((i >= 64) ? pfx_s6[i-64] : {PFX_W{1'b0}});
    // 排他秩：inclusive(avail[b]) − avail[b]
    for (int i = 0; i < DEPTH; i++) slot_rank[i] = AW'(pfx_s7[i] - (alloc_avail[i] ? one : {PFX_W{1'b0}}));
  end
  always_comb begin
    automatic logic [2:0] lr = 3'd0;
    for (int l = 0; l < 6; l++) begin
      lane_rank[l] = lr;                        // 该 lane 前面有几个有效 lane
      if (disp_valid_i[l]) lr = lr + 3'd1;
    end
  end
  always_comb begin
    for (int l = 0; l < 6; l++) begin
      wr_idx[l] = '0;
      wr_ok[l]  = 1'b0;
    end
    for (int b = 0; b < DEPTH; b++) begin
      if (alloc_avail[b]) begin
        for (int l = 0; l < 6; l++) begin
          if (disp_valid_i[l] && (slot_rank[b] == AW'(lane_rank[l]))) begin
            wr_idx[l] = AW'(b);
            wr_ok[l]  = 1'b1;
          end
        end
      end
    end
    for (int l = 0; l < 6; l++) begin
      arr_wr_addr[l] = 7'(wr_idx[l]);
      arr_wr_data[l] = 203'(disp_entry_i[l]);
      arr_wr_en[l]   = disp_valid_i[l] && wr_ok[l];
    end
  end

  // dispatch 顺序键：本拍有效 lane 按 lane 序取连续的 po（不留空洞），计数器
  // 每拍前进 popcount。dispatch 是程序序 ⇒ 键的先后 == 程序序。
  logic [5:0][15:0] po_idx;
  always_comb begin
    automatic logic [15:0] n = 16'd0;
    for (int l = 0; l < 6; l++) begin
      po_idx[l] = po_cnt_q + n;
      if (disp_valid_i[l] && wr_ok[l]) n = n + 16'd1;
    end
  end

  // ---- 选择：rank 仲裁（顺序同旧实现，结构无串行链）----------------------
  logic [RP-1:0][AW-1:0] sel_idx;
  logic [RP-1:0]         sel_valid;
  logic [DEPTH-1:0]      sel_elig;     // 本拍可发射（所有门控都在这一个掩码里）
  logic [DEPTH-1:0]      pri_eff;      // pri_en 门后的重插优先级（变异构建恒 0）
  logic [DEPTH-1:0][AW-1:0] sel_rank;  // 该排在多少项之后 = 发射优先秩
  logic [RP-1:0][DEPTH-1:0] sel_hit;   // 每口的 one-hot 选中

  // ---- 同拍唤醒（EARLY_WAKE）：本拍写回广播命中的源视为就绪 ---------------
  // 只与寄存的 rdy_q 或起来用；1) 生产者这一拍才写 PRF，寄存位要到沿上才置位，
  // 不并进来就必然多等一拍；2) 是否真的允许当拍发射由 issue_top 的
  // `wake_early_i`（单 bit）决定；域固定为 int（唯一的同拍前递源是 w5）。
  // `!rdy` 条件保证只标"本拍才就绪"的源，已就绪项不受影响。
  // I-10e 源域影子（定义在下方 g_srcfp/g_nosrcfp）：早唤醒的域比较要用，故声明在此
  // （VCS `Error-IND` / DC VER-956 都要求先声明后使用）。
  logic [DEPTH-1:0] fp0_q, fp1_q, fp2_q;
  logic [DEPTH-1:0] ely0, ely1, ely2;
  // ACC_LATE_WAKE：条目是否为 CustMac 类（mdu_op 16..21，只读第三源做累加）。
  // 由 `sel_q`（MULDIV 分区的 5 b mdu_op 影子）组合译码，零新增触发器；
  // 关闭该参数的分区恒 0（generate 里 assign，不产生逻辑）。
  logic [DEPTH-1:0] sel_mac;
  // FP_ACC_WAKE：条目是否为自研 th.fma.acc（FP 分区 sel_q 的低 5 b = fp_op）。
  // 零新增触发器；关闭该参数的分区恒 0。
  logic [DEPTH-1:0] sel_fp_acc;
  always_comb begin
    ely0 = '0;
    ely1 = '0;
    ely2 = '0;
    if (EARLY_WAKE) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && wake_early_i) begin
          // 域必须同时匹配：fp 源与 int 写回共用 9 b 号段，只比 preg 号会把 fp
          // 消费者的源误标就绪（MEM 分区的 store data 可以是 fp）。
          // 不承载 fp 源的分区 fp*_q 恒 0 ⇒ 判据退化为纯号比较。
          if (!rdy0_q[i] && !fp0_q[i] && (sp0_q[i] == wake_tag_i[5])) ely0[i] = 1'b1;
          if (!rdy1_q[i] && !fp1_q[i] && (sp1_q[i] == wake_tag_i[5])) ely1[i] = 1'b1;
          if (!rdy2_q[i] && !fp2_q[i] && (sp2_q[i] == wake_tag_i[5])) ely2[i] = 1'b1;
        end
        // E2 前递（load-use 3→2）：LSU 在 load 的 M1 拍就给出整数 load 结果，
        // 比 w5 早一拍。E2_WAKE=1 的分区把它也当成"本拍就绪"参与选择；数据由
        // exec_top 的 E2 读口前递保证（本层不碰数据）。
        if (E2_WAKE) begin
          for (int k = 0; k < 2; k++) begin
            if (valid_q[i] && wake_e2_ok_i[k]) begin
              if (!rdy0_q[i] && !fp0_q[i] && (sp0_q[i] == wake_e2_tag_i[k])) ely0[i] = 1'b1;
              if (!rdy1_q[i] && !fp1_q[i] && (sp1_q[i] == wake_e2_tag_i[k])) ely1[i] = 1'b1;
              if (!rdy2_q[i] && !fp2_q[i] && (sp2_q[i] == wake_e2_tag_i[k])) ely2[i] = 1'b1;
            end
          end
        end
      end
    end
    // MUL 早一拍（I-506/I-507）：w4（MDU）本拍写回 ⇒ 命中同 preg 的源按"本拍就绪"。
    // **独立 tag**：与上面的 w5 早唤醒（`wake_tag_i[5]`）互不抢占 —— 两者同拍
    // 各自置位各自的命中项。域判据与 w5 相同（fp 源不能命中 int 写回）。
    if (MUL_W4_WAKE) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && wake_early_mul_i) begin
          if (!rdy0_q[i] && !fp0_q[i] && (sp0_q[i] == wake_early_mul_tag_i)) ely0[i] = 1'b1;
          if (!rdy1_q[i] && !fp1_q[i] && (sp1_q[i] == wake_early_mul_tag_i)) ely1[i] = 1'b1;
          if (!rdy2_q[i] && !fp2_q[i] && (sp2_q[i] == wake_early_mul_tag_i)) ely2[i] = 1'b1;
        end
      end
    end
    // 累加数早唤醒（I-584）：**只**置 src2，且**只**对 MAC 类条目（`sel_mac`）。
    // 第三源是整数的第二寄存器域之外的东西：CMOV（22/23）的第三源在 E1 组合选择里
    // 就要用，不能吃早唤醒，故 `sel_mac` 只认 16..21。同一拍就可以发射，累加数由
    // openpif_mul 的 M1 输入晚旁路（间隔 1 拍）或 E2 捕获窗口（间隔 2 拍）换掉。
    if (ACC_LATE_WAKE) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && wake_acc_ok_i && sel_mac[i] &&
            !rdy2_q[i] && !fp2_q[i] && (sp2_q[i] == wake_acc_tag_i))
          ely2[i] = 1'b1;
      end
    end
  end

  // 最老的有效 store（含本拍被别的口选中、但尚未离队的项：它们的 SQ 数据要
  // 下一拍才对 load 的转发 CAM 可见，同拍放行 load 仍会读到旧值）。
  // "读者" = `!is_store_q || is_amo_q`：AMO 在 decode 里 `is_store=1`（写侧），但它的
  // 读旧值同样必须等更老 store 进 SQ（I-82）。
  // 判据用 **严格更老**：`po_older(ord_st_po, po_i)`。AMO 自己也是 store，若写成
  // `!po_older(po_i, ord_st_po)`，当 IQ 里最老的 store 就是该 AMO 时它会自锁到饿死。
  logic        ord_st_v;
  logic [15:0] ord_st_po;
  always_comb begin
    ord_st_v  = 1'b0;
    ord_st_po = 16'hFFFF;
    if (STORE_ORDER) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && is_store_q[i]) begin
          if (!ord_st_v || po_older(po_q[i], ord_st_po)) begin
            ord_st_v  = 1'b1;
            ord_st_po = po_q[i];
          end
        end
      end
    end
  end

  // D-1：最老的"store 且没有早期地址"项（= 地址未知）。读者只要比它年轻就必须挡，
  //   与旧的 `ord_st_*`（最老 store，不分是否已知）相比只是把"已知"的那部分让给
  //   LSU 的 I1 别名检查去判。
  logic        ord_ne_v;
  logic [15:0] ord_ne_po;
  always_comb begin
    ord_ne_v  = 1'b0;
    ord_ne_po = 16'hFFFF;
    if (STORE_ORDER && !SO_GATE_EN) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && is_store_q[i] && !has_ead_q[i]) begin
          if (!ord_ne_v || po_older(po_q[i], ord_ne_po)) begin
            ord_ne_v  = 1'b1;
            ord_ne_po = po_q[i];
          end
        end
      end
    end
  end

  // RVV S3：本拍派发项里哪些是向量访存（编码进 imm 的 op 选择子，见 types_pkg）
  always_comb begin
    for (int l = 0; l < 6; l++)
      disp_is_vmem[l] = disp_valid_i[l] &&
                        (disp_entry_i[l].fu == 4'(FU_VEC)) &&
                        (uop_vec_op6(disp_entry_i[l].imm) == 6'(OP_VMEM));
  end

  // RVV S3：本分区最老未发射的向量访存项（供 MEM 分区的年龄门）
  always_comb begin
    vmem_pend_v_o   = 1'b0;
    vmem_pend_tag_o = 8'hFF;
    if (VEC_MEM_TAG) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && is_vmem_q[i] &&
            (!vmem_pend_v_o || older(rt_q[i], vmem_pend_tag_o))) begin
          vmem_pend_v_o   = 1'b1;
          vmem_pend_tag_o = rt_q[i];
        end
      end
    end
  end

  // BE-01 变异门（TB_IQ_MUT_NO_REPLAY_PRI）：把重插优先级从选择比较序里摘掉，
  //   退化为纯年龄序——期望 tb_iq_replay_pri 因此 FAIL（证明用例有鉴别力）。
  //   模块级常量：正常构建恒 1，变异构建恒 0；只在本 always_comb 的消费序读取。
`ifdef TB_IQ_MUT_NO_REPLAY_PRI
  logic pri_en = 1'b0;
`else
  logic pri_en = 1'b1;
`endif
  always_comb begin
    // VEC_ORDER_EN：全分区最老有效项（rt_q 8 bit 环绕年龄序，与下方
    // 发射秩的比较同源）。非向量分区常量折叠为无效。
    if (VEC_ORDER_EN) begin
      automatic logic          ov_v = 1'b0;
      automatic logic [7:0]    ov_t = 8'hFF;
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i] && (!ov_v || older(rt_q[i], ov_t))) begin
          ov_v = 1'b1;
          ov_t = rt_q[i];
        end
      end
      ordv_valid = ov_v;
      ordv_tag   = ov_t;
    end else begin
      ordv_valid = 1'b0;
      ordv_tag   = 8'hFF;
    end
    // 每个候选的"可发射"掩码（与旧逐口扫描里的判据逐字一致；旧实现的
    // `!taken[i]` 由秩唯一性自然满足，不再需要）。
    for (int i = 0; i < DEPTH; i++) begin
      // I-CSR-ORDER：serializing 项不得靠 replay 优先权越过更老的项；否则
      //   年轻 CSR 抢到唯一的 CSR/SYS 口，老项永远发不出去（ACT Zicsr）。
      pri_eff[i] = pri_en && pri_q[i] && !sb_q[i].serializing;
      sel_elig[i] = valid_q[i]
          && (rdy0_q[i] || ely0[i]) && (rdy1_q[i] || ely1[i])
          && (rdy2_q[i] || ely2[i])
          // S2/M4：VEC_ORDER_EN 只放行全分区最老有效项（年轻项一律等）——
          //   BE-01 例外：`pri_q` 项按「等价最老」处理（重插项本就该立刻重发，
          //   见 issue_pkg 的 replay_pri 段）。
          && (pri_eff[i] || !(VEC_ORDER_EN && ordv_valid && older(ordv_tag, rt_q[i])))
          // RVV S3：比在飞/待发射的向量访存**更年轻**的标量 mem op 一律不发
          //   （向量访存不占 SQ/LQ，标量侧的转发与别名检查看不到它）。
          && !(VEC_BLK_EN && vblk_v_i && younger(rt_q[i], vblk_tag_i))
          && !(STORE_ORDER && SO_GATE_EN && ord_st_v && (!is_store_q[i] || is_amo_q[i])
               && po_older(ord_st_po, po_q[i]))
          && !(STORE_ORDER && !SO_GATE_EN && ord_ne_v && (!is_store_q[i] || is_amo_q[i])
               && po_older(ord_ne_po, po_q[i]))
          // AMO/LR/SC 的"读旧值"**不**享受 D-1 放行：它们的读发生在 LSU 的 amo_rd 相，
          //   不受 I1 的 new-issue 别名检查覆盖（so_chk_v 排除了 amo_pre）⇒ 对它们
          //   保留旧的**全保守**门（任何更老 store 都挡）。CoreMark 无 AMO ⇒ 零代价。
          && !(STORE_ORDER && !SO_GATE_EN && is_amo_q[i] && ord_st_v
               && po_older(ord_st_po, po_q[i]));
    end
  end

  // ---- 发射秩：|{j | j 排在 i 之前}|（一次并行比较阵 + 平衡 popcount）----
  // 比较序与旧实现的"现任不被打平"逐位等价：
  //   重插项（pri_eff=1）压过非重插项；同层内 rob_tag 更老者优先；
  //   完全相同（不变量内不会发生）取槽号更小者。
  always_comb begin
    for (int i = 0; i < DEPTH; i++) begin
      automatic logic [DEPTH-1:0] beat;
      for (int j = 0; j < DEPTH; j++) begin
        beat[j] = sel_elig[j] && (i != j) &&
                  ((pri_eff[j] && !pri_eff[i]) ||
                   ((pri_eff[j] == pri_eff[i]) &&
                    (older(rt_q[j], rt_q[i]) ||
                     ((rt_q[j] == rt_q[i]) && (j < i)))));
      end
      sel_rank[i] = AW'($countones(beat));
    end
  end

  // ---- 口映射：口 p 取秩 == p 的项（各口完全并行，不再有 taken 串行链）----
  always_comb begin
    sel_idx   = '0;
    sel_valid = '0;
    issue_tag_o = '0;
    for (int p = 0; p < RP; p++) begin
      automatic logic [AW-1:0] idx_or = '0;
      automatic logic [7:0]    tag_or = 8'd0;
      for (int i = 0; i < DEPTH; i++) begin
        sel_hit[p][i] = sel_elig[i] && (sel_rank[i] == AW'(p));
        if (sel_hit[p][i]) begin
          idx_or = idx_or | AW'(i);
          tag_or = tag_or | rt_q[i];
        end
      end
      sel_valid[p]   = |sel_hit[p];
      sel_idx[p]     = idx_or;
      issue_tag_o[p] = tag_or;
      arr_rd_addr[p] = 7'(idx_or);
    end
    for (int p = RP; p < 4; p++) arr_rd_addr[p] = '0;
    issue_valid_o = sel_valid;
  end

  // BE-01：发射口的活副本——阵列字里 replay_pri 是 dispatch 快照（恒 0），
  //   这里用 `pri_q[sel_idx]` 覆盖回去（重插项的执行侧能看到 1）。
  // 单独一块（不放在上面的地址块里）：阵列读数据与读地址是同一拍组合直通
  // （RDLAT=0 模型），两件事写在同一 always 会让 Verilator 按整块建立依赖，
  // 得到 arr_rd_addr → rd_data → arr_rd_addr 的**假**组合环（UNOPTFLAT）。
  always_comb begin
    for (int p = 0; p < RP; p++) begin
      issue_entry_o[p] = iq_entry_t'(arr_rd_data[p]);
      if (sel_valid[p]) issue_entry_o[p].replay_pri = pri_q[sel_idx[p]];
    end
  end

  // ---- 状态更新 -----------------------------------------------------------
  logic [RP-1:0]    issue_fire;
  // BE-01 第 1 级的同拍撤回（grant_ack=0）：某口本拍 grant 的项正被 cancel 命中
  //   （src_preg 里有一个匹配 cxl_tag 的**就绪**源）⇒ 该口的 fire 被压住，项留在
  //   IQ（rdy 在下面状态更新的 cancel 段被清）。选择本身不换人：端口就是为它挑的，
  //   撤回后端口这一拍空转，重插项靠 `pri_q` 下一拍重发。
  logic [RP-1:0]    cxl_fire;
  always_comb begin
    fire_mask = '0;
    for (int p = 0; p < RP; p++) begin
      cxl_fire[p] = sel_valid[p] && cxl_ok_i &&
                    ((sp0_q[sel_idx[p]] == cxl_tag_i && rdy0_q[sel_idx[p]]) ||
                     (sp1_q[sel_idx[p]] == cxl_tag_i && rdy1_q[sel_idx[p]]) ||
                     (sp2_q[sel_idx[p]] == cxl_tag_i && rdy2_q[sel_idx[p]]));
      issue_fire[p] = sel_valid[p] && issue_ready_i[p] && !cxl_fire[p];
      if (issue_fire[p]) fire_mask[sel_idx[p]] = 1'b1;
    end
  end

`ifndef SYNTHESIS
  // 契约：被放行的"读者"（load 或 AMO/LR/SC 的读旧值）不得存在更老的、仍在 IQ
  // 里的 store（含同拍被别口选中的）。
  always_ff @(posedge clk_i) begin
    if (rst_n && STORE_ORDER) begin
      for (int p = 0; p < RP; p++) begin
        if (issue_fire[p] && (!is_store_q[sel_idx[p]] || is_amo_q[sel_idx[p]])) begin
          for (int j = 0; j < DEPTH; j++) begin
            // D-1：收窄后只对"**地址未知**的更老 store"守这条契约（`has_ead_q=0`）。
            //   `has_ead=1` 的老 store 由 LSU 的 I1 别名检查（`openpif_so_alias`）保证，
            //   放行它们是 D-1 的本意；对它们仍报错会把正确的放行判成违约。
            if (valid_q[j] && is_store_q[j] && !has_ead_q[j] &&
                po_older(po_q[j], po_q[sel_idx[p]]))
              $error("OPENPIF_IQ: read tag=%0d 越过更老的 store tag=%0d",
                     rt_q[sel_idx[p]], rt_q[j]);
          end
        end
      end
    end
  end

`endif

`ifndef SYNTHESIS
  // ---- D-1 影子↔视图收敛机检（SIM；`ead_ack_view_i` 仅在此消费）------------
  //   ① 确认拍对账：确认（SQ 写后一拍）必须伴随"地址已知"视图位=1。
  //     影子若改由"尝试写"（早一拍）置位 —— 变异自检 ① —— 在此红灯。
  //   ② ##1 收敛：确认拍命中的 store 项，下一拍必须已带 `has_ead_q=1`（该项
  //     若已离队则 `valid_q` 已清，自然跳过）。
  //   ③ 影子溯源：`has_ead_q=1` 的活项必须"见过"带视图位的 SQ 确认（dispatch
  //     重用/flush 残留在此红灯）。
  logic [DEPTH-1:0] d1_ack_seen_q;
  logic [DEPTH-1:0] d1_ack_match_q;
  logic [7:0]       d1_ack_rt_q;
  logic             d1_ack_fl_q;
  always_ff @(posedge clk_i) begin
    if (rst_n && STORE_ORDER) begin
      if (ead_ack_valid_i && !ead_ack_view_i)
        $error("OPENPIF_IQ: ead 确认拍视图位=0（影子/视图未对齐）rt=%0d",
               ead_ack_rt_i);
      d1_ack_match_q <= '0;
      d1_ack_rt_q    <= ead_ack_rt_i;
      d1_ack_fl_q    <= flush_valid_i;   // 确认拍 flush：整窗清影子是**正确**保守行为
      if (ead_ack_valid_i) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i] && is_store_q[i] && (rt_q[i] == ead_ack_rt_i)) begin
            d1_ack_match_q[i] <= 1'b1;
            d1_ack_seen_q[i]  <= 1'b1;
          end
        end
      end
      for (int i = 0; i < DEPTH; i++) begin
        // ②：上一拍确认命中、本拍仍是**同一项**（rt 未被重用覆盖）、且确认拍无 flush
        //   （flush 整窗清影子 = 与 SQ 整窗清 eadv 同拍的正确保守行为）⇒ 影子必须已置位。
        if (d1_ack_match_q[i] && valid_q[i] && (rt_q[i] == d1_ack_rt_q) &&
            !d1_ack_fl_q && !has_ead_q[i])
          $error("OPENPIF_IQ: ead 确认后影子未置位 idx=%0d rt=%0d", i, rt_q[i]);
        // ③：影子=1 必须见过 SQ 确认
        if (valid_q[i] && is_store_q[i] && has_ead_q[i] && !d1_ack_seen_q[i])
          $error("OPENPIF_IQ: has_ead 无 SQ 确认 idx=%0d rt=%0d", i, rt_q[i]);
      end
      // dispatch 覆盖 ⇒ 本项未见过确认（重置溯源）
      for (int l = 0; l < 6; l++) begin
        if (disp_valid_i[l] && wr_ok[l]) d1_ack_seen_q[wr_idx[l]] <= 1'b0;
      end
      for (int p = 0; p < RP; p++) begin
        if (issue_fire[p]) d1_ack_seen_q[sel_idx[p]] <= 1'b0;
      end
      if (flush_valid_i) d1_ack_seen_q <= '0;
    end else if (!rst_n) begin
      d1_ack_seen_q  <= '0;
      d1_ack_match_q <= '0;
    end
  end
`endif

`ifndef SYNTHESIS
  // ---- 契约断言：每个 dispatch lane 必须分到槽 ----------------------------
  // `wr_ok` 见上（空槽不足时 lane 不写）。超发是 rename 侧信用账目的错误，
  // 会让该 uop 有 ROB 项却永远没有 IQ 项（≡ 死锁），因此必须在 SIM 里响。
  // `TB_IQ_ALLOW_OVERDISP`：定向 TB（tb_iq_dispatch_credit）**故意**超发以证明
  // "不覆盖活项"，此时关掉本条断言以免噪声（断言本身仍由整核仿真覆盖）。
`ifndef TB_IQ_ALLOW_OVERDISP
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < 6; l++) begin
        if (disp_valid_i[l] && !wr_ok[l])
          $error("OPENPIF_IQ: over-dispatch lane=%0d（空槽不足：dispatch 数与 free_o 不一致）", l);
      end
    end
  end
`endif
`endif

  // ---- PMU：load-use 停顿拍 ----------------------------------------------
  // 条件 = 项有效 ∧ 某源未就绪 ∧ 该源的生产者是在飞 load。就绪位由唤醒广播
  // 置位，故该条件从派发一直持续到 load 写回那一拍（写回拍 rdy 仍为旧值 0，
  // 与"唤醒与放行不同拍"的契约一致）。
  always_comb begin
    o_evt_lduse = 1'b0;
    for (int i = 0; i < DEPTH; i++) begin
      if (valid_q[i] && ((!rdy0_q[i] && ld0_q[i]) || (!rdy1_q[i] && ld1_q[i])))
        o_evt_lduse = 1'b1;
    end
  end

  // ---- 余量：空闲槽数（本拍离队的槽算可用）--------------------------------
  always_comb begin
    automatic logic [DEPTH-1:0] busy = valid_q & ~fire_mask;
    free_o = 7'(DEPTH) - 7'($countones(busy));
  end

  // ---- side-band 影子（只在需要的分区存在）-------------------------------
  iq_sb_t [DEPTH-1:0] sb_q;
  // 操作选择子影子：与表项同槽写入/读出（SEL_EN=0 的分区不写，恒 0）
  logic [DEPTH-1:0][SEL_W-1:0] sel_q;

  // ACC_LATE_WAKE：MULDIV 分区的 `sel_q` 就是 5 b 的 `mdu_op`；16..21 =
  // 10000..10101 ⇒ `[4] && ![3] && [2:0] <= 5`。其它分区（SEL_W 可能是 4）不展开
  // 这段（generate），`sel_mac` 恒 0，因此导出式里不会出现越界切片。
  generate
    if (ACC_LATE_WAKE) begin : g_sel_mac
      always_comb begin
        for (int i = 0; i < DEPTH; i++)
          sel_mac[i] = sel_q[i][4] && !sel_q[i][3] && (sel_q[i][2:0] <= 3'd5);
      end
    end else begin : g_no_sel_mac
      assign sel_mac = '0;
    end
  endgenerate
  generate
    if (FP_ACC_WAKE) begin : g_sel_fp_acc
      always_comb begin
        for (int i = 0; i < DEPTH; i++)
          sel_fp_acc[i] = (sel_q[i][4:0] == UOP_FP_FMA_ACC);
      end
    end else begin : g_no_sel_fp_acc
      assign sel_fp_acc = '0;
    end
  endgenerate
  logic [DEPTH-1:0][PRED_W-1:0] pred_q;
  // I-10e：源的寄存器域（wakeup 必须带域比较 —— int/fp 两个 PRF 共用 9 b 号段，
  // 只比 preg 号会让 int 写回把 fp 消费者误唤醒，读到尚未写回的旧值）。
  // （`fp0_q/fp1_q/fp2_q` 的声明已前移到早唤醒块之前：DC/VCS 都要求先声明后使用。）
  // 不承载 FP 源的分区（ALU/MUL-DIV/BR）不占影子触发器，恒 0 即「只接受 int 唤醒」。
  generate
    if (SRC_FP_EN) begin : g_srcfp
      always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
          fp0_q <= '0;
          fp1_q <= '0;
          fp2_q <= '0;
        end else begin
          for (int l = 0; l < 6; l++) begin
            if (disp_valid_i[l] && wr_ok[l]) begin
              fp0_q[wr_idx[l]] <= disp_src_fp_i[l][0];
              fp1_q[wr_idx[l]] <= disp_src_fp_i[l][1];
              fp2_q[wr_idx[l]] <= disp_src_fp_i[l][2];
            end
          end
        end
      end
    end else begin : g_nosrcfp
      // 不承载 FP 源的分区：影子恒 0（只接受 int 唤醒），不实例化触发器。
      // `& '0` 只是让端口在每个实例上都有消费（综合后常量折叠，不产生逻辑）。
      assign fp0_q = '0 & {DEPTH{^disp_src_fp_i}};
      assign fp1_q = '0 & {DEPTH{^disp_src_fp_i}};
      assign fp2_q = '0 & {DEPTH{^disp_src_fp_i}};
    end
  endgenerate
  // 唤醒口域：0..5 = int 写回（w0..w5），6/7 = fp 写回（fw0/fw1）
  localparam logic [7:0] WAKE_IS_FP = 8'b1100_0000;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      valid_q <= '0;
      is_store_q <= '0;
      is_amo_q <= '0;
      po_cnt_q <= '0;
      rdy0_q  <= '0;
      rdy1_q  <= '0;
      rdy2_q  <= '0;
      sp0_q   <= '0;
      sp1_q   <= '0;
      sp2_q   <= '0;
      ld0_q   <= '0;
      ld1_q   <= '0;
      rt_q    <= '0;
      has_ead_q <= '0;
      pri_q     <= '0;
      is_vmem_q <= '0;
      sb_q    <= '0;
      sel_q   <= '0;
      pred_q  <= '0;
    end else begin
      // 1) 发射离队（`has_ead_q` 与 `valid_q` 同寿命：离队即清）
      for (int p = 0; p < RP; p++) begin
        if (issue_fire[p]) begin
          valid_q[sel_idx[p]]   <= 1'b0;
          has_ead_q[sel_idx[p]] <= 1'b0;
          pri_q[sel_idx[p]]     <= 1'b0;   // BE-01：离队即清优先级（活副本只活到发射）
        end
      end
      // D-1 回执：SQ 真的接收了这笔早期写 ⇒ 置位（按 rob_tag 匹配，仅 store 项）。
      //   放在离队/flush 之后 ⇒ 同拍"清 + 置"时置位胜（新状态），不会早于 SQ 有效。
      if (ead_ack_valid_i) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i] && is_store_q[i] && (rt_q[i] == ead_ack_rt_i))
            has_ead_q[i] <= 1'b1;
        end
      end
      if (flush_valid_i) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i] && younger(rt_q[i], flush_tag_i)) begin
            valid_q[i]   <= 1'b0;
            has_ead_q[i] <= 1'b0;
            pri_q[i]     <= 1'b0;          // BE-01：被冲刷的重插项清优先级
          end
        end
        // SQ 侧 flush 会**整窗**清掉早期地址（见 openpif_sq 的 eadv_q 清零）⇒ 影子必须
        // 同步整窗清，否则幸存的老 store 会出现 shadow=1 而 SQ 已无地址（静默错）。
        has_ead_q <= '0;
      end
      // 3) wakeup：命中原 preg **且域相同** 才置 ready（I-10e）。
      //    口 0..5 = int 写回、口 6/7 = fp 写回（fw0/fw1），见 core_top 的
      //    issue_wb_tag/valid 映射。
      for (int i = 0; i < DEPTH; i++) begin
        if (valid_q[i]) begin
          for (int k = 0; k < 8; k++) begin
            if (wake_ok_i[k] && (WAKE_IS_FP[k] == fp0_q[i]) &&
                !rdy0_q[i] && (sp0_q[i] == wake_tag_i[k])) rdy0_q[i] <= 1'b1;
            if (wake_ok_i[k] && (WAKE_IS_FP[k] == fp1_q[i]) &&
                !rdy1_q[i] && (sp1_q[i] == wake_tag_i[k])) rdy1_q[i] <= 1'b1;
            if (wake_ok_i[k] && (WAKE_IS_FP[k] == fp2_q[i]) &&
                !rdy2_q[i] && (sp2_q[i] == wake_tag_i[k])) rdy2_q[i] <= 1'b1;
          end
        end
      end
      if (STORE_ORDER) po_cnt_q <= po_cnt_q + 16'($countones(disp_valid_i & wr_ok));
      // 3b) 累加数早唤醒（I-584）：只置 src2、只对 MAC 类条目。置位后该条目在
      //     +1 / +2 / +3 任一拍发射都安全（openpif_mul 的 M1 / E2 两个晚旁路窗口，
      //     以及发射口的 w4 前递），所以这里与普通唤醒一样**记到触发器**，而不是
      //     只用同拍 `ely`。
      if (ACC_LATE_WAKE) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i] && wake_acc_ok_i && sel_mac[i] &&
              !fp2_q[i] && !rdy2_q[i] && (sp2_q[i] == wake_acc_tag_i))
            rdy2_q[i] <= 1'b1;
        end
      end
      // 3c) FP 累加早唤醒（A-232）：只置 th.fma.acc 的 src3。**只走触发器**，
      //     不并进 ely2：旁路要求消费者的 E5 落在生产者写回拍或之后；若允许
      //     广播同拍发射，E5 会早于写回 ⇒ 拿到陈旧加数。rdy 在广播后一拍生效
      //     正好把发射钉在「写回前 4 拍」。
      if (FP_ACC_WAKE) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i] && wake_fp_acc_ok_i && sel_fp_acc[i] &&
              fp2_q[i] && !rdy2_q[i] && (sp2_q[i] == wake_fp_acc_tag_i))
            rdy2_q[i] <= 1'b1;
        end
      end
      // 3d) BE-01 第 1 级 cancel（backend.md §6.3-1）：deadline 拍 `done` 未到 ⇒
      //     命中项撤就绪（`src_preg` 匹配 `cxl_tag` 的源，带域比较），项留在 IQ。
      //     与 3e 同序：cancel 先于 pulse ⇒ 同一拍里"重插脉冲晚于 cancel 到达"时
      //     pulse 胜（重醒重插），符合 §6.3 第 2 级"值最终到达"的时序。
      //     域比较与 wakeup 相同：只认 int 源（fp*_q=0）；fp 源要 cancel 走 pulse 域。
      if (cxl_ok_i) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i]) begin
            if (!fp0_q[i] && (sp0_q[i] == cxl_tag_i)) rdy0_q[i] <= 1'b0;
            if (!fp1_q[i] && (sp1_q[i] == cxl_tag_i)) rdy1_q[i] <= 1'b0;
            if (!fp2_q[i] && (sp2_q[i] == cxl_tag_i)) rdy2_q[i] <= 1'b0;
          end
        end
      end
      // 3e) BE-01 第 2 级 replay_pulse：命中项**重醒**（rdy*=1，同 wakeup 的比较
      //     路径）并置**绝对优先** `pri_q<=1`（下拍靠选择锥的优先级抢端口）。tag 由
      //     issue_top 按本拍离队项的 dst_preg 重建，与 fp 写口同号段；域比较同 3d。
      if (pulse_ok_i) begin
        for (int i = 0; i < DEPTH; i++) begin
          if (valid_q[i]) begin
            if (!fp0_q[i] && (sp0_q[i] == pulse_tag_i)) rdy0_q[i] <= 1'b1;
            if (!fp1_q[i] && (sp1_q[i] == pulse_tag_i)) rdy1_q[i] <= 1'b1;
            if (!fp2_q[i] && (sp2_q[i] == pulse_tag_i)) rdy2_q[i] <= 1'b1;
            // 命中即置绝对优先（不看 rdy：脉冲语义就是"这一项重发"）。
            if (!fp0_q[i] && (sp0_q[i] == pulse_tag_i)) pri_q[i] <= 1'b1;
            if (!fp1_q[i] && (sp1_q[i] == pulse_tag_i)) pri_q[i] <= 1'b1;
            if (!fp2_q[i] && (sp2_q[i] == pulse_tag_i)) pri_q[i] <= 1'b1;
          end
        end
      end
      // 4) dispatch 覆盖（最后写，同槽位以新项为准；只写分到槽的 lane）
      for (int l = 0; l < 6; l++) begin
        if (disp_valid_i[l] && wr_ok[l]) begin
          valid_q[wr_idx[l]] <= 1'b1;
          rdy0_q[wr_idx[l]]  <= disp_entry_i[l].src_ready[0];
          rdy1_q[wr_idx[l]]  <= disp_entry_i[l].src_ready[1];
          rdy2_q[wr_idx[l]]  <= disp_entry_i[l].src_ready[2];
          sp0_q[wr_idx[l]]   <= disp_entry_i[l].src_preg[0];
          sp1_q[wr_idx[l]]   <= disp_entry_i[l].src_preg[1];
          sp2_q[wr_idx[l]]   <= disp_entry_i[l].src_preg[2];
          ld0_q[wr_idx[l]]   <= disp_entry_i[l].src_cyc[0][0];
          ld1_q[wr_idx[l]]   <= disp_entry_i[l].src_cyc[1][0];
          rt_q[wr_idx[l]]    <= disp_entry_i[l].rob_tag;
          is_vmem_q[wr_idx[l]] <= disp_is_vmem[l];
          if (STORE_ORDER) begin
            is_store_q[wr_idx[l]] <= disp_entry_i[l].is_store;
            is_amo_q[wr_idx[l]]   <= (disp_entry_i[l].amo_op != AMO_NONE);
            po_q[wr_idx[l]]       <= po_idx[l];
            // D-1：槽位重用必须清影子 —— ack-set（同拍置位胜）可能把 `has_ead_q`
            //   留在一个刚离队/从未置位的槽上（写→发射→重派发的紧时序）；继承的
            //   影子会让新 store 无 ead 却被当"地址已知"，I1 视图看不到它 ⇒ 静默
            //   放行越过的 load。dispatch 是新项语义的唯一起点。
            has_ead_q[wr_idx[l]]  <= 1'b0;
          end
          if (SB_SYS || SB_FP) sb_q[wr_idx[l]] <= disp_sb_i[l];
          if (SEL_EN) sel_q[wr_idx[l]] <= disp_sel_i[l];
          if (PRED_EN) pred_q[wr_idx[l]] <= disp_pred_i[l];
          // BE-01：dispatch 快照的活副本初值（重插项的 `u.replay_pri[0]`）。槽位重用
          //   必须写：否则一个带 pri 的新项会继承上一个槽的陈旧 1。
          pri_q[wr_idx[l]] <= disp_pri_i[l];
        end
      end
    end
  end

  // 发射口 side-band：只有带影子的分区输出真实值
  always_comb begin
    issue_sb_o = '0;
    if (SB_SYS || SB_FP) begin
      for (int p = 0; p < RP; p++) begin
        if (sel_valid[p]) issue_sb_o[p] = sb_q[sel_idx[p]];
      end
    end
  end

  always_comb begin
    issue_sel_o = '0;
    if (SEL_EN) begin
      for (int p = 0; p < RP; p++) begin
        if (sel_valid[p]) issue_sel_o[p] = sel_q[sel_idx[p]];
      end
    end
  end

  always_comb begin
    issue_pred_o = '0;
    if (PRED_EN) begin
      for (int p = 0; p < RP; p++) begin
        if (sel_valid[p]) issue_pred_o[p] = pred_q[sel_idx[p]];
      end
    end
  end



endmodule

// ===========================================================================
// IQ 顶层：5 分区 + 8 发射口映射
// ===========================================================================
module openpif_iq
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;
#(
    // 同拍唤醒总开关（与 openpif_issue_top / openpif_exec_top 的 LD_USE_BYPASS
    // 是同一个逻辑开关）。0 = 回到"写回下一拍才能发射"的旧时序。
    parameter bit LD_USE_BYPASS = 1'b1,
    // E2 前递源的唤醒范围（load-use 3→2）：逐分区开关。E2 的收益集中在
    // load→load 地址链（MEM 分区）与 load→ALU 消费者；BR/FP 分区恒不开
    // （分支有 flush 组合环、FP 分区没有 int 读口前递）。
    parameter bit E2_WAKE_ALU = 1'b1,
    parameter bit E2_WAKE_MD  = 1'b1,
    parameter bit E2_WAKE_MEM = 1'b1,
    // MUL 早一拍（I-506/I-507）的唤醒范围：只开 ALU 分区（mul 消费者 96.9%）。
    // 与 exec_top / exec_pkg 的 `MUL_W4_BYPASS` 是同一个开关，两条要同时打开。
    parameter bit MUL_W4_WAKE_ALU = 1'b0,
    // 累加数早唤醒（I-584）：只开 MULDIV 分区（MAC 消费者只在那里），且只置 src2、
    // 只对 MAC 条目。见 openpif_iq_part.ACC_LATE_WAKE。
    parameter bit MUL_ACC_WAKE = 1'b0,
    // FP 累加早唤醒（A-232，th.fma.acc）：只开 FP 分区、只置 src3。见
    // openpif_iq_part.FP_ACC_WAKE。
    parameter bit FP_ACC_WAKE = 1'b0
)
(
    input  logic                        clk_i,
    input  logic                        rst_n,
    // dispatch
    input  logic [5:0]                  disp_valid_i,
    input  openpif_types_pkg::uop_t [5:0] disp_uop_i,
    // 每个源的寄存器域（I-10e：与 rename 的 src_is_fp 同源，供唤醒带域比较）
    input  logic [5:0][2:0]             disp_src_fp_i,
    // wakeup 广播（6 int + 2 fp）
    input  logic [7:0][8:0]             wake_tag_i,
    input  logic [7:0]                  wake_ok_i,
    // 同拍唤醒（单 bit：本拍 LSU 整数写回 lane 正在写 PRF；见
    // openpif_iq_part.EARLY_WAKE 与 issue_top 的 `wake_early`）
    input  logic                        wake_early_i,
    // E2 前递源的唤醒（2 条 lane，见 openpif_iq_part.E2_WAKE）
    input  logic [1:0]                  wake_e2_ok_i,
    input  logic [1:0][8:0]             wake_e2_tag_i,
    // MUL 早一拍（MUL_W4_WAKE_ALU=1 才使用）：w4 的 {valid, preg}，独立于 w5 的
    // `wake_early_i`（同拍两条广播各自生效，见 openpif_iq_part.MUL_W4_WAKE）
    input  logic                        wake_early_mul_i,
    input  logic [8:0]                  wake_early_mul_tag_i,
    // 累加数早唤醒（MUL_ACC_WAKE=1 才使用）：{valid, dst preg}，由 issue_top 从
    // "上一拍 P4 发射"产生（见 openpif_iq_part.ACC_LATE_WAKE）。
    input  logic                        wake_acc_ok_i,
    input  logic [8:0]                  wake_acc_tag_i,
    // FP 累加早唤醒（FP_ACC_WAKE=1 才使用）：生产者 P5 FMA 被接收后 7 拍的 dst preg。
    input  logic                        wake_fp_acc_ok_i,
    input  logic [8:0]                  wake_fp_acc_tag_i,
    // ---- BE-01（backend.md §6.3）：三级 replay 的广播口 ---------------------
    // pulse_ok/pulse_tag：第 2 级「重插 + 重醒」的脉冲广播。tag 是本拍某个离队项
    //   的 dst_preg（由 issue_top 重建）；命中的**在队**消费者重醒且获得绝对优先。
    // cxl_ok/cxl_tag：第 1 级 cancel 的撤销广播（tag 同源）。命中的在队项撤就绪、
    //   项留在 IQ；同拍被 grant 的口由 `cxl_fire` 压住 fire（grant_ack=0）。
    // 两条都逐分区下发给全部 6 片（无 replay 源的分区 tag 不命中 ⇒ 自然空转）。
    input  logic                        pulse_ok_i,
    input  logic [8:0]                  pulse_tag_i,
    input  logic                        cxl_ok_i,
    input  logic [8:0]                  cxl_tag_i,
    // flush
    input  logic                        flush_valid_i,
    input  logic [7:0]                  flush_tag_i,
    // D-1：早期地址回执（SQ 真接收那笔写；按 rob_tag 匹配到 MEM 分区的项）
    input  logic                        so_ead_ack_valid_i,
    input  logic [7:0]                  so_ead_ack_rt_i,
    // D-1：确认拍该槽"地址已知"视图位（SIM 收敛断言参照，RTL 语义不消费）
    input  logic                        so_ead_ack_view_i,
    // RVV S3：VU 里在飞的向量访存（若有，它比本 IQ 里任何向量访存都老）
    input  logic                        vmem_inflight_v_i,
    input  logic [7:0]                  vmem_inflight_tag_i,
    // 余量（给 dispatch）
    output logic [3:0][6:0]             free_o,        // {alu, muldiv, br, fp}
    output logic [6:0]                  mem_free_o,
    // S2/M4：向量分区（IQ_P_VEC）——仅 RVV_VEC_PORT=1 时非恒默认值
    output logic [6:0]                  vec_free_o,
    // 发射
    output logic [7:0]                  issue_valid_o,
    input  logic [7:0]                  issue_ready_i,
    output logic [7:0][7:0]             issue_tag_o,
    output openpif_types_pkg::uop_t [7:0] issue_uop_o,
    // S2/M4：第 9 发射口（P8，向量分区）
    output logic                        vec_valid_o,
    // 执行面准入门（exec/vu_exec 的组合 ready；redirect 拍由上层关断）
    input  logic                        vec_ready_i,
    output logic [7:0]                  vec_tag_o,
    output openpif_types_pkg::uop_t     vec_uop_o,
    // ---- PMU ---------------------------------------------------------------
    output logic                        o_evt_lduse,   // load-use 停顿拍
    output logic                        o_iq_empty     // 五个分区全空
);


  // ---- 每 lane 的分区与表项 ----------------------------------------------
  logic [5:0][2:0]      lane_part;
  iq_entry_t [5:0]      disp_entry;
  iq_sb_t    [5:0]      disp_sb;
  // S2：第 6 分区（IQ_P_VEC）——默认档 fu_to_part 回落 IQ_P_BR ⇒ 第 6 片恒 0，
  //   由 g_vec_part 的 tie-sink 吸收（不产生新 warning，网表逐位不变）。
  logic [5:0][5:0]      part_valid;
  iq_entry_t [5:0][5:0] part_entry;
  iq_sb_t    [5:0][5:0] part_sb;
  // 每 lane 的选择子打包（按分区裁剪的位宽，见 openpif_issue_pkg 的 IQ_SEL_W_*）
  logic [5:0][6:0]      lane_alu_sel;
  logic [5:0][4:0]      lane_md_sel;
  logic [5:0][3:0]      lane_br_sel;
  logic [5:0][IQ_SEL_W_FP-1:0] lane_fp_sel;
  logic [5:0][IQ_SEL_W_MEM-1:0] lane_mem_sel;
  logic [5:0][5:0][6:0] part_alu_sel;
  logic [5:0][5:0][4:0] part_md_sel;
  logic [5:0][5:0][3:0] part_br_sel;
  logic [5:0][5:0][IQ_SEL_W_FP-1:0] part_fp_sel;
  logic [5:0][5:0][IQ_SEL_W_MEM-1:0] part_mem_sel;
  // I-18：预测 side-band 只接 BR 分区（其余分区恒 0，不占触发器）
  logic [5:0][IQ_PRED_W-1:0] lane_pred;
  logic [5:0][5:0][IQ_PRED_W-1:0] part_pred;
  // BE-01：每 lane 的 replay_pri 快照位（重插项 = 1）。openpif_iq_part 的
  //   `disp_pri_i` 是同一条 [5:0] 位掩码（不按分区裁剪——表项里没有它）。
  logic [5:0]             lane_pri;

  // RVV S3：MEM 分区的年龄门 = {在飞向量访存（更老）} ∪ {向量分区最老未发射项}
  logic        vec_vmem_pend_v;
  logic [7:0]  vec_vmem_pend_tag;
  logic        vmem_blk_v;
  logic [7:0]  vmem_blk_tag;
  assign vmem_blk_v   = vmem_inflight_v_i | vec_vmem_pend_v;
  assign vmem_blk_tag = vmem_inflight_v_i ? vmem_inflight_tag_i : vec_vmem_pend_tag;

  always_comb begin
    for (int l = 0; l < 6; l++) begin
      lane_part[l]        = fu_to_part(disp_uop_i[l].fu, disp_uop_i[l].is_vset);
      disp_entry[l]       = uop_to_iq(disp_uop_i[l]);
      disp_entry[l].valid = disp_valid_i[l];
      disp_sb[l]          = uop_to_sb(disp_uop_i[l]);
      lane_alu_sel[l]     = uop_to_alu_sel(disp_uop_i[l]);
      lane_md_sel[l]      = uop_to_md_sel(disp_uop_i[l]);
      lane_br_sel[l]      = uop_to_br_sel(disp_uop_i[l]);
      lane_fp_sel[l]      = uop_to_fp_sel(disp_uop_i[l]);
      lane_mem_sel[l]     = uop_to_mem_sel(disp_uop_i[l]);
      lane_pred[l]        = uop_to_pred(disp_uop_i[l]);
      lane_pri[l]         = disp_uop_i[l].replay_pri[0];
    end
    for (int p = 0; p < 6; p++) begin
      for (int l = 0; l < 6; l++) begin
        // 派发期异常项（非法指令 / 取指异常，fu=FU_NOP 且 exc_valid=1）**不进 IQ**：
        // ROB 在派发时就把它置完成（openpif_rob 的派发期异常路径），没有任何执行
        // 单元会产生完成项，占一个 IQ 槽纯粹是浪费；更关键的是取指异常会成串派发
        // （每次 6 条），一旦分区信用账目有偏就撑爆分区（实测 CoreMark i10 死锁）。
        part_valid[p][l]  = disp_valid_i[l] && (lane_part[l] == 3'(p)) &&
                            !disp_uop_i[l].exc_valid;
        part_entry[p][l]  = disp_entry[l];
        part_sb[p][l]     = disp_sb[l];
        part_alu_sel[p][l] = lane_alu_sel[l];
        part_md_sel[p][l]  = lane_md_sel[l];
        part_br_sel[p][l]  = lane_br_sel[l];
        part_fp_sel[p][l]  = lane_fp_sel[l];
        part_mem_sel[p][l] = lane_mem_sel[l];
        part_pred[p][l]    = lane_pred[l];
      end
    end
  end

  // ---- 5 个分区 -----------------------------------------------------------
  logic [6:0]               free_alu, free_md, free_br, free_fp;
  logic [2:0]               alu_valid;
  logic [2:0][7:0]          alu_tag;
  iq_entry_t [2:0]          alu_entry;
  iq_sb_t    [2:0]          alu_sb;
  logic [2:0][6:0]          alu_sel;
  logic                     br_valid, mul_valid, fp_valid, mem_valid0, mem_valid1;
  logic [7:0]               br_tag, mul_tag, fp_tag, mem_tag0, mem_tag1;
  iq_entry_t                br_entry, mul_entry, fp_entry, mem_entry0, mem_entry1;
  iq_sb_t                   br_sb, mul_sb, fp_sb, mem_sb0, mem_sb1;
  logic [4:0]               md_sel;
  logic [3:0]               br_sel;
  logic [IQ_SEL_W_FP-1:0]   fp_sel;
  logic [1:0][IQ_SEL_W_MEM-1:0] mem_sel;      // MEM 两口的 {sq_idx,lq_idx,fp_fmt}
  logic [IQ_PRED_W-1:0]     br_pred;          // I-18：P3 的预测 side-band
  logic                     lduse_alu, lduse_md, lduse_br, lduse_fp, lduse_mem;
  // 非 BR 分区不实例化预测 side-band：输出口接观测线（空连接会触发 PINCONNECTEMPTY）
  logic [2:0]               alu_pred_unused;
  logic                     md_pred_unused;
  logic                     fp_pred_unused;
  logic [1:0]               mem_pred_unused;

  openpif_iq_part #(.DEPTH(IQ_ALU_N), .AW(6), .RP(3),
                    .SEL_W(IQ_SEL_W_ALU), .SEL_EN(1'b1),
                    .EARLY_WAKE(LD_USE_BYPASS), .E2_WAKE(E2_WAKE_ALU),
                    .MUL_W4_WAKE(MUL_W4_WAKE_ALU),
                    .ACC_LATE_WAKE(1'b0)) u_alu (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (part_valid[IQ_P_ALU]), .disp_entry_i (part_entry[IQ_P_ALU]),
      .disp_sb_i (part_sb[IQ_P_ALU]), .disp_sel_i (part_alu_sel[IQ_P_ALU]),
      .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
      .disp_pred_i ('0),
      .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
      .wake_early_i (wake_early_i),
      .wake_e2_ok_i (wake_e2_ok_i), .wake_e2_tag_i (wake_e2_tag_i),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .ead_ack_valid_i (1'b0), .ead_ack_rt_i (8'd0),
      .wake_early_mul_i (wake_early_mul_i),
      .wake_early_mul_tag_i (wake_early_mul_tag_i),
      .wake_acc_ok_i  (1'b0),
      .wake_acc_tag_i (9'd0),
      .wake_fp_acc_ok_i (1'b0),
      .wake_fp_acc_tag_i (9'd0),
      .ead_ack_view_i  (1'b0),
      .free_o (free_alu),
      .issue_valid_o (alu_valid), .issue_ready_i (issue_ready_i[2:0]),
      .issue_tag_o (alu_tag), .issue_entry_o (alu_entry), .issue_sb_o (alu_sb),
      .issue_sel_o (alu_sel), .issue_pred_o (alu_pred_unused),
      .o_evt_lduse (lduse_alu),
      .vblk_v_i (1'b0), .vblk_tag_i (8'd0),
      .vmem_pend_v_o (), .vmem_pend_tag_o ()
  );

  openpif_iq_part #(.DEPTH(IQ_MULDIV_N), .AW(4), .RP(1),
                    .SEL_W(IQ_SEL_W_MD), .SEL_EN(1'b1),
                    .EARLY_WAKE(LD_USE_BYPASS), .E2_WAKE(E2_WAKE_MD),
                    .ACC_LATE_WAKE(MUL_ACC_WAKE)) u_muldiv (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (part_valid[IQ_P_MULDIV]), .disp_entry_i (part_entry[IQ_P_MULDIV]),
      .disp_sb_i (part_sb[IQ_P_MULDIV]), .disp_sel_i (part_md_sel[IQ_P_MULDIV]),
      .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
      .disp_pred_i ('0),
      .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
      .wake_early_i (wake_early_i),
      .wake_e2_ok_i (wake_e2_ok_i), .wake_e2_tag_i (wake_e2_tag_i),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .ead_ack_valid_i (1'b0), .ead_ack_rt_i (8'd0),
      .ead_ack_view_i  (1'b0),
      .wake_early_mul_i (1'b0),
      .wake_early_mul_tag_i (9'd0),
      .wake_acc_ok_i  (wake_acc_ok_i),
      .wake_acc_tag_i (wake_acc_tag_i),
      .wake_fp_acc_ok_i (1'b0),
      .wake_fp_acc_tag_i (9'd0),
      .free_o (free_md),
      .issue_valid_o (mul_valid), .issue_ready_i (issue_ready_i[4]),
      .issue_tag_o (mul_tag), .issue_entry_o (mul_entry), .issue_sb_o (mul_sb),
      .issue_sel_o (md_sel), .issue_pred_o (md_pred_unused),
      .o_evt_lduse (lduse_md),
      .vblk_v_i (1'b0), .vblk_tag_i (8'd0),
      .vmem_pend_v_o (), .vmem_pend_tag_o ()
  );

  // BR 分区承载 FU_CSR/FU_SYS：带 inst/csr_addr/csr_op/serializing side-band
  openpif_iq_part #(.DEPTH(IQ_BR_N), .AW(6), .RP(1), .SB_SYS(1'b1),
                    .SEL_W(IQ_SEL_W_BR), .SEL_EN(1'b1),
                    .PRED_W(IQ_PRED_W), .PRED_EN(1'b1),
                    .EARLY_WAKE(1'b0)) u_br (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (part_valid[IQ_P_BR]), .disp_entry_i (part_entry[IQ_P_BR]),
      .disp_sb_i (part_sb[IQ_P_BR]), .disp_sel_i (part_br_sel[IQ_P_BR]),
      .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
      .disp_pred_i (part_pred[IQ_P_BR]),
      .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
      .wake_early_i (wake_early_i),
      .wake_e2_ok_i (wake_e2_ok_i), .wake_e2_tag_i (wake_e2_tag_i),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .ead_ack_valid_i (1'b0), .ead_ack_rt_i (8'd0),
      .ead_ack_view_i  (1'b0),
      .wake_early_mul_i (1'b0),
      .wake_early_mul_tag_i (9'd0),
      .wake_acc_ok_i  (1'b0),
      .wake_acc_tag_i (9'd0),
      .wake_fp_acc_ok_i (1'b0),
      .wake_fp_acc_tag_i (9'd0),
      .free_o (free_br),
      .issue_valid_o (br_valid), .issue_ready_i (issue_ready_i[3]),
      .issue_tag_o (br_tag), .issue_entry_o (br_entry), .issue_sb_o (br_sb),
      .issue_sel_o (br_sel), .issue_pred_o (br_pred),
      .o_evt_lduse (lduse_br),
      .vblk_v_i (1'b0), .vblk_tag_i (8'd0),
      .vmem_pend_v_o (), .vmem_pend_tag_o ()
  );

  // FP 分区带 fp_rm side-band；不带同拍唤醒（fp 读口没有对应的写总线前递，
  // 本波只做 int load-use）
  openpif_iq_part #(.DEPTH(IQ_FP_N), .AW(6), .RP(1), .SB_FP(1'b1),
                    .SEL_W(IQ_SEL_W_FP), .SEL_EN(1'b1),
                    .SRC_FP_EN(1'b1), .FP_ACC_WAKE(FP_ACC_WAKE)) u_fp (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (part_valid[IQ_P_FP]), .disp_entry_i (part_entry[IQ_P_FP]),
      .disp_sb_i (part_sb[IQ_P_FP]), .disp_sel_i (part_fp_sel[IQ_P_FP]),
      .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
      .disp_pred_i ('0),
      .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
      .wake_early_i (1'b0),
      .wake_e2_ok_i (2'd0), .wake_e2_tag_i ('0),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .ead_ack_valid_i (1'b0), .ead_ack_rt_i (8'd0),
      .ead_ack_view_i  (1'b0),
      .wake_early_mul_i (1'b0),
      .wake_early_mul_tag_i (9'd0),
      .wake_acc_ok_i  (1'b0),
      .wake_acc_tag_i (9'd0),
      .wake_fp_acc_ok_i (wake_fp_acc_ok_i),
      .wake_fp_acc_tag_i (wake_fp_acc_tag_i),
      .free_o (free_fp),
      .issue_valid_o (fp_valid), .issue_ready_i (issue_ready_i[5]),
      .issue_tag_o (fp_tag), .issue_entry_o (fp_entry), .issue_sb_o (fp_sb),
      .issue_sel_o (fp_sel), .issue_pred_o (fp_pred_unused),
      .o_evt_lduse (lduse_fp),
      .vblk_v_i (1'b0), .vblk_tag_i (8'd0),
      .vmem_pend_v_o (), .vmem_pend_tag_o ()
  );

  openpif_iq_part #(.DEPTH(IQ_MEM_N), .AW(7), .RP(2),
                    .SEL_W(IQ_SEL_W_MEM), .SEL_EN(1'b1),
                    .SRC_FP_EN(1'b1), .STORE_ORDER(1'b1),
                    .SO_GATE_EN(~openpif_params_pkg::SO_FASTPATH),
                    .EARLY_WAKE(LD_USE_BYPASS), .E2_WAKE(E2_WAKE_MEM),
                    .VEC_BLK_EN(1'b1)) u_mem (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (part_valid[IQ_P_MEM]), .disp_entry_i (part_entry[IQ_P_MEM]),
      .disp_sb_i (part_sb[IQ_P_MEM]), .disp_sel_i (part_mem_sel[IQ_P_MEM]),
      .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
      .disp_pred_i ('0),
      .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
      .wake_early_i (wake_early_i),
      .wake_e2_ok_i (wake_e2_ok_i), .wake_e2_tag_i (wake_e2_tag_i),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .ead_ack_valid_i (so_ead_ack_valid_i), .ead_ack_rt_i (so_ead_ack_rt_i),
      .ead_ack_view_i  (so_ead_ack_view_i),
      .wake_early_mul_i (1'b0),
      .wake_early_mul_tag_i (9'd0),
      .wake_acc_ok_i  (1'b0),
      .wake_acc_tag_i (9'd0),
      .wake_fp_acc_ok_i (1'b0),
      .wake_fp_acc_tag_i (9'd0),
      .free_o (mem_free_o),
      .issue_valid_o ({mem_valid1, mem_valid0}),
      .issue_ready_i ({issue_ready_i[7], issue_ready_i[6]}),
      .issue_tag_o ({mem_tag1, mem_tag0}),
      .issue_entry_o ({mem_entry1, mem_entry0}),
      .issue_sb_o ({mem_sb1, mem_sb0}),
      .issue_sel_o (mem_sel), .issue_pred_o (mem_pred_unused),
      .o_evt_lduse (lduse_mem),
      .vblk_v_i (vmem_blk_v), .vblk_tag_i (vmem_blk_tag),
      .vmem_pend_v_o (), .vmem_pend_tag_o ()
  );

  // ---- S2/M4：第 6 分区（IQ_P_VEC，仅 RVV_VEC_PORT && RVV_VEC_PART_READY 时例化）----
  // 16 项、单发射（RP=1）、VEC_ORDER_EN=1（程序序出队）、SB_SYS=1（`inst` 影子
  // 供非法指令 mtval）。无同拍唤醒（VR 源不在 int/fp 写口上，普通唤醒已足够）。
  logic [6:0]  free_vec;
  logic        vec_iq_valid;
  logic [7:0]  vec_iq_tag;
  iq_entry_t   vec_iq_entry;
  iq_sb_t      vec_iq_sb;
  logic        lduse_vec;
  logic [IQ_SEL_W_ALU-1:0] vec_sel_unused;
  // 向量分区是单发射（RP=1）且不传 PRED_W/PRED_EN ⇒ `issue_pred_o` 是 1 bit，
  // 与分区端口同宽（不是 46 bit 的 IQ_PRED_W；宽度不齐会被截断）。
  logic                    vec_pred_unused;
  logic        unused_vec_sel;
  assign unused_vec_sel = ^vec_sel_unused;
  logic        unused_vec_pred;
  assign unused_vec_pred = ^vec_pred_unused;

  generate
    if (openpif_params_pkg::RVV_VEC_PORT && openpif_params_pkg::RVV_VEC_PART_READY) begin : g_vec_part
      openpif_iq_part #(.DEPTH(IQ_VEC_N), .AW(4), .RP(1),
                        .SB_SYS(1'b1),
                        .SEL_W(IQ_SEL_W_ALU), .SEL_EN(1'b0),
                        .VEC_ORDER_EN(1'b1), .VEC_MEM_TAG(1'b1)) u_vec (
          .clk_i (clk_i), .rst_n (rst_n),
          .disp_valid_i (part_valid[IQ_P_VEC]), .disp_entry_i (part_entry[IQ_P_VEC]),
          .disp_sb_i (part_sb[IQ_P_VEC]), .disp_sel_i ('0),
          .disp_src_fp_i (disp_src_fp_i),
      .disp_pri_i (lane_pri),
      .pulse_ok_i (pulse_ok_i), .pulse_tag_i (pulse_tag_i),
      .cxl_ok_i (cxl_ok_i), .cxl_tag_i (cxl_tag_i),
          .disp_pred_i ('0),
          .wake_tag_i (wake_tag_i), .wake_ok_i (wake_ok_i),
          .wake_early_i (1'b0),
          .wake_e2_ok_i (2'd0), .wake_e2_tag_i ('0),
          .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
          .ead_ack_valid_i (1'b0), .ead_ack_rt_i (8'd0),
          .ead_ack_view_i  (1'b0),
          .wake_early_mul_i (1'b0),
          .wake_early_mul_tag_i (9'd0),
          .wake_acc_ok_i  (1'b0),
          .wake_acc_tag_i (9'd0),
          // A-232（main 并入的 FP 累加早唤醒）：向量分区无 FP 累加数，恒关。
          // 显式连接（其余分区同型）：VCS 悬空为 Z 会让选择锥出 X。
          .wake_fp_acc_ok_i (1'b0),
          .wake_fp_acc_tag_i (9'd0),
          .free_o (free_vec),
          .issue_valid_o (vec_iq_valid), .issue_ready_i (vec_ready_i),
          .issue_tag_o (vec_iq_tag), .issue_entry_o (vec_iq_entry), .issue_sb_o (vec_iq_sb),
          .issue_sel_o (vec_sel_unused), .issue_pred_o (vec_pred_unused),
          .o_evt_lduse (lduse_vec),
          .vblk_v_i (1'b0), .vblk_tag_i (8'd0),
          .vmem_pend_v_o (vec_vmem_pend_v), .vmem_pend_tag_o (vec_vmem_pend_tag)
      );
    end else begin : g_no_vec_part
      assign free_vec    = 7'(IQ_VEC_N);
      assign vec_iq_valid = 1'b0;
      assign vec_iq_tag   = 8'd0;
      assign vec_iq_entry = '0;
      assign vec_iq_sb    = '0;
      assign lduse_vec    = 1'b0;
      assign vec_vmem_pend_v   = 1'b0;
      assign vec_vmem_pend_tag = 8'd0;
      assign vec_sel_unused   = '0;
      assign vec_pred_unused  = '0;
      // 第 6 片数组由上面的 p<6 循环写入但无人读；第 9 口 ready 在默认档无消费者：
      // 显式 tie-sink（与 unused_pred_sb 同型），不产生新增 warning。
      logic unused_vec_part_arr;
      assign unused_vec_part_arr = ^{part_valid[5], part_entry[5], part_sb[5],
                                     part_alu_sel[5], part_md_sel[5], part_br_sel[5],
                                     part_fp_sel[5], part_mem_sel[5], part_pred[5],
                                     vec_ready_i};
    end
  endgenerate

  assign free_o = {free_fp, free_br, free_md, free_alu};

  // ---- PMU ---------------------------------------------------------------
  assign o_evt_lduse = lduse_alu | lduse_md | lduse_br | lduse_fp | lduse_mem |
                       lduse_vec;
  // 全空 = 每个分区的空闲槽数都等于深度（fire 的槽算可用，故含本拍离队）。
  assign o_iq_empty  = (free_alu == 7'(IQ_ALU_N)) && (free_md == 7'(IQ_MULDIV_N)) &&
                       (free_br  == 7'(IQ_BR_N))  && (free_fp == 7'(IQ_FP_N))    &&
                       (mem_free_o == 7'(IQ_MEM_N)) &&
                       (free_vec  == 7'(IQ_VEC_N));
  assign vec_free_o  = free_vec;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_pred_sb;
  assign unused_pred_sb = &{1'b0, alu_pred_unused, md_pred_unused,
                            fp_pred_unused, mem_pred_unused};
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 发射口映射 ---------------------------------------------------------
  always_comb begin
    issue_valid_o[2:0] = alu_valid;
    issue_valid_o[3]   = br_valid;
    issue_valid_o[4]   = mul_valid;
    issue_valid_o[5]   = fp_valid;
    issue_valid_o[6]   = mem_valid0;
    issue_valid_o[7]   = mem_valid1;

    issue_tag_o[2:0]   = alu_tag;
    issue_tag_o[3]     = br_tag;
    issue_tag_o[4]     = mul_tag;
    issue_tag_o[5]     = fp_tag;
    issue_tag_o[6]     = mem_tag0;
    issue_tag_o[7]     = mem_tag1;

    issue_uop_o[0]     = uop_apply_alu_sel(iq_to_uop(alu_entry[0], alu_sb[0]), alu_sel[0]);
    issue_uop_o[1]     = uop_apply_alu_sel(iq_to_uop(alu_entry[1], alu_sb[1]), alu_sel[1]);
    issue_uop_o[2]     = uop_apply_alu_sel(iq_to_uop(alu_entry[2], alu_sb[2]), alu_sel[2]);
    issue_uop_o[3]     = uop_apply_pred(uop_apply_br_sel(iq_to_uop(br_entry, br_sb), br_sel),
                                        br_pred);
    issue_uop_o[4]     = uop_apply_md_sel(iq_to_uop(mul_entry, mul_sb), md_sel);
    issue_uop_o[5]     = uop_apply_fp_sel(iq_to_uop(fp_entry, fp_sb), fp_sel);
    issue_uop_o[6]     = uop_apply_mem_sel(iq_to_uop(mem_entry0, mem_sb0), mem_sel[0]);
    issue_uop_o[7]     = uop_apply_mem_sel(iq_to_uop(mem_entry1, mem_sb1), mem_sel[1]);

    // S2/M4：第 9 口（无选择子 side-band——payload 全部在 iq_entry_t 内）
    vec_valid_o = vec_iq_valid;
    vec_tag_o   = vec_iq_tag;
    vec_uop_o   = iq_to_uop(vec_iq_entry, vec_iq_sb);
  end

endmodule

/* verilator lint_on DECLFILENAME */
