// openpif_rob.sv — 256 项重排序缓冲：6-wide dispatch、6-wide 按序退休、精确 flush 与 CSR/store 提交
//
// 阵列绑定
//   `openpif_sram_rob`：8 bank × 32 项 × 234 b，每 bank 2R/2W，bank = tag[2:0]、word = tag[7:3]。
//   本模块用 bank 的 wr0 = dispatch（6 条 dispatch 的 tag 连续 ⇒ 6 个不同 bank）、
//   rd0 = 退休读（组内 6 条也连续 ⇒ 6 个不同 bank）；wr1/rd1 留给后续 RMW（当前未用）。
//
// 为什么完成状态在触发器里
//   WB 是**广播式**更新：8 条完成项的 tag 任意，最多可全落同一个 bank，2W/bank 的阵列
//   结构上无法承受。故 `completed_q`/`exception_q`/`ser_done_q`/`fflags_q` 作为权威副本
//   留在本模块的触发器向量（与 `valid_q` 同类：flush 需 1 拍清 256 项），阵列里的
//   对应字段只是 dispatch 快照。
//
// 完成口（8 条）与 writeback 侧缓冲
//   `wb_arb` 每拍最多交 8 条完成项（w0–w5 整数 + fw0/fw1 浮点），本模块的完成口就是
//   8 条：不截断、不合并，任何一条都不会因为"口不够"被丢掉。`wb_arb` 是纯组合广播，
//   固定延迟流水不能重放，所以本模块的完成路径**必须无条件接收**：
//   异常明细与 CSR 写数据不能再用「按 tag 低位索引、冲突即反压」的小表（那会把两条
//   相隔 4 的 CSR 写回踩到同一个槽，退休提交错误的 CSR 数据），改为：
//     - CSR 写数据：8 项**全相联**表（全 8 位 tag 比较）。CSR/SYS 是串行指令，
//       IQ 保证上一条未退休前不发射下一条，故同时在飞 ≤2 条；8 项永不耗尽。
//     - 异常明细：**只保留最老的异常**（组形成遇异常即截断并全截断，因此任一时刻
//       只有最老那条的 cause/tval 会被退休消费）。按「离 head 的距离」择优，永不丢。
//   `wb_ready_o` = 「本拍写回能全部落表 且 下拍仍有空槽」。CSR 写数据表被 8 条
//   同拍写回填满时它拉低（真实反压，TB 用例 R7 覆盖）。注意 `openpif_wb_arb`
//   的信号源是固定延迟流水、无 skid，**不消费**本信号（见该模块文件头
//   @agent-caution）：它的意义是给集成断言/未来完成缓冲留的真实反压口。
//   本模块**不会**因为 preg/异常/CSR 冲突而静默丢弃完成项（无损侧表）。
//   dispatch 复用同 tag 时清掉该 tag 的完成状态与侧表项；WB 更新写在 dispatch 之前，
//   dispatch 覆盖写在最后（同槽同拍以新项为准，避免把上一代的完成位带进来）。
//
// 指针与 flush
//   head/tail 为 9 位扩展计数器（2×256 = 512），项有效 = 在 [head, tail) 窗口内。
//   「按 rob_tag 截断」= tail ← flush_tag+1（kind=01）/ head+commit_n（kind=10，本拍先
//   退休 commit_n 条，剩下的全部作废）；后者不能写 `head_q`，否则 tail < head、count
//   回绕成 512-k，`in_win` 于是接受已清空项的完成。
//   窗口外的状态位由 dispatch 复用同 tag 时清零，退休侧用 in_win 屏蔽。
//
// 退休组形成（W1，spec §6）
//   从 head 顺序取至多 6 项，按序遇以下任一即截断：未完成、更老 lane 已 store/serializing、
//   异常 lane（异常指令本身不提交）、串行项 `ser_done=0`。`ret_ready_i=0` 时整组不前进（A8）。
//
// 中断 epc（W1，`ret_next_pc_o`）
//   本组提交后「最老未退休指令」的 PC，与 `ret_num_o`/`exc_commit_o` 同拍有效，retire 可在
//   组形成的同一拍直接写 `mepc`（retire 无法从 6-lane 组内推出它：第 k 条的 PC 不在
//   `ret_entry_o` 的有效窗口里）。五档优先级，按本拍提交后的 ROB 状态选（高 → 低）：
//     S) 本组最后提交的是**顺序型串行指令**（`serializing` 且非分支、非 mret/sret：
//        CSR / sfence.vma / 同步屏障 / wfi 等）→ 该 lane 的 `pc + len`。串行项在组形成里
//        「提交后截断」，故它必是本组最后一条；它的架构下一条 PC 就是 pc+len，既不需要
//        分支目标、也不依赖前端走到哪。W1 flush（CSR 强制重取 / sfence 重取）的
//        **重取 PC 取的就是 `ret_next_pc_o`**（retire `csr_flush_pc_o`/`sfence_pc_o` =
//        `next_pc_i` → flush_ctrl 寄存播出 → 前端 redirect），退回 pcgen 的取指 PC 会把
//        「flush 点之后、下一次 dispatch 之前」整段指令跳过（实测 `csrw pmpcfg0` 之后
//        11 条从未退休、签名错位）。该档压过下面的第 0 档：同拍在飞的 mispredict 属于
//        **更年轻**的分支，flush 仲裁里 W1 赢、mispredict 被丢弃，它的 redirect 目标
//        不是本次 flush 的重取点。
//     0) **在飞 mispredict 且截断点比候选更老**（`epc_from_flush`）→ `flush_pc_i`
//        （= flush_ctrl kind=01 广播的 redirect 目标）。此时 `rob[head+commit_n]` 是
//        被判死的错路径项（典型：本拍刚提交的 ret/jalr 是 flush 点，阵列里下一项是它的
//        顺序后继），拿它当 epc 会让 `mret` 跳到错路径（I-180）。优先级最高。
//     1) `commit_n < count`        → `rob[head + commit_n].pc`；
//     2) 提交后 ROB 空、同拍有 dispatch → `disp_entry_i[0].pc`（本拍刚入 ROB 的最老项才是重放点，
//        pcgen 当前 PC 已经越过它）；
//     3) 提交后 ROB 空、无 dispatch → flush 之后**还没有 dispatch** 过 ⇒ `redir_pc_q`
//        （最近一次 flush 的重定向目标）；否则用最后提交 lane 的架构下一条 PC
//        （顺序/串行 `pc+len`；非 xret 分支取 dispatch 暂存在 `exc_tval` 的预测下一条 PC）；
//        仅在复位/无提交历史时才退回 `empty_pc_i`。
//        为什么：flush 把 ROB 清空后，pcgen 的取指 PC 要么已越过 redirect 目标（F1 同拍被
//        采走），要么还停在错路径上（redirect 未落地），两者都不是 epc；普通行边界与预测
//        正确分支后的空窗下，取指 PC 也可能已到下一行尾/后继，必须由最后提交的架构 PC 兜底。
//   阵列访问：组内 6 个连续 tag 只占 6 个 bank，`head + commit_n` 用同一 rd0 端口补第 7 个访问
//   （`commit_n < 6` 时与 lane `commit_n` 同 bank 同址，重复驱动同值；`commit_n = 6` 时落在
//   6 个连续 tag 之外的空 bank）；RDLAT=0，当拍出数。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §5/§6/§7
// @spec-ref spec/design/microarch/interface.md §5

module openpif_rob
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
#(
    // S2/M4：完成 lane 数。默认 8（= wb_arb 的 8 条总线）；向量执行面加第 9 条
    // （lane 8 = VU 完成项：无 PRF 写/无唤醒，仅 ROB 完成 + 异常 + fflags）。
    parameter int WB_N_P = 8
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // ---- dispatch（6 项/拍，前缀有效）-------------------------------------
    input  logic [CORE_WIDTH-1:0]       disp_valid_i,
    input  openpif_rename_pkg::rob_word_t [CORE_WIDTH-1:0] disp_entry_i,
    output logic [8:0]                  rob_count_o,
    output logic                        rob_full_o,
    // ---- 写回（乱序完成，WB_N 项/拍 = wb_arb 8 条 + 可选 VU lane 8）---------
    input  logic [WB_N_P-1:0]                  wb_valid_i,
    input  logic [WB_N_P-1:0][7:0]             wb_tag_i,
    input  logic [WB_N_P-1:0][4:0]             wb_fflags_i,
    input  logic [WB_N_P-1:0]                  wb_exc_valid_i,
    input  logic [WB_N_P-1:0][4:0]             wb_exc_cause_i,
    input  logic [WB_N_P-1:0][38:0]            wb_exc_tval_i,
    input  logic [WB_N_P-1:0][63-VA_W:0]       wb_exc_tval_hi_i,   // I-206 P3：tval 高位（仅分支会给出精确值）
    input  logic [WB_N_P-1:0]                  wb_exc_epc_v_i,     // I-206 P3：epc 取 tval（分支非 canonical）
    input  logic [WB_N_P-1:0]                  wb_ser_done_i,
    input  logic [WB_N_P-1:0]                  wb_csr_en_i,
    input  logic [WB_N_P-1:0][63:0]            wb_csr_wdata_i,
    output logic                        wb_ready_o,
    // ---- 退休（W1）---------------------------------------------------------
    input  logic                        ret_ready_i,
    output logic [CORE_WIDTH-1:0]       ret_valid_o,
    output openpif_types_pkg::rob_entry_t [CORE_WIDTH-1:0] ret_entry_o,
    output logic [CORE_WIDTH-1:0][2:0]  ret_free_en_o,
    output logic [CORE_WIDTH-1:0][2:0][8:0] ret_free_preg_o,
    output logic [CORE_WIDTH-1:0][2:0]  ret_dst_is_fp_o,
    output logic [CORE_WIDTH-1:0]       ret_store_commit_o,
    output logic                        ret_csr_req_o,
    output logic [11:0]                 ret_csr_addr_o,
    output logic [63:0]                 ret_csr_wdata_o,
    output logic [NUM_W-1:0]            ret_num_o,
    // 本拍提交 lane 的取指组 id（与 ret_valid_o 同拍有效；rename_top 的 FTQ 回收计数用）
    output logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] ret_ftq_id_o,
    output logic                        instret_en_o,
    output logic                        retire_stall_o,
    // 中断 epc / W1 flush 重取 PC：本组提交后最老未退休指令的 PC（与 ret_num_o 同拍
    // 有效，见文件头）。retire 直接把它当 `csr_flush_pc_o`/`sfence_pc_o`（flush_ctrl
    // 寄存一拍后驱动前端 redirect）——故 CSR/sfence 提交拍必须给出「该指令的 pc+len」。
    input  logic [openpif_params_pkg::VA_W-1:0] empty_pc_i,     // ROB 空时的下一条 PC（pcgen 当前 PC）
    // 本次 flush 的 arch next-PC（与 `flush_valid_i` 同拍有效）= flush_ctrl 广播的
    // `redirect_pc`：kind=01 是分支的真实下一条 PC，kind=10 是 trap/xret/CSR/sfence 的
    // 重取 PC。两种都必须能当 epc（见文件头「中断 epc」第 0 档与第 3 档）。
    input  logic [openpif_params_pkg::VA_W-1:0] flush_pc_i,
    output logic [openpif_params_pkg::VA_W-1:0] ret_next_pc_o,
    // ---- 异常提交 ----------------------------------------------------------
    output logic                        exc_commit_o,
    output logic [LANE_W-1:0]           exc_lane_o,
    output logic [38:0]                 exc_pc_o,
    output logic [4:0]                  exc_cause_o,
    output logic [38:0]                 exc_tval_o,
    output logic [63-VA_W:0]            exc_tval_hi_o,
    output logic                        exc_epc_from_tval_o,
    // ---- 架构映射更新（am_rat 写，6/拍）------------------------------------
    // I-110：int 侧 12 个写口 —— 0..5 = 各提交 lane 主目的，6..11 = 第二目的
    // （`th.ldd` 的 rd2）。同一架构寄存器在一个退休组内只放行最年轻的那个写者。
    output logic [2*CORE_WIDTH-1:0]     am_int_en_o,
    output logic [2*CORE_WIDTH-1:0][4:0] am_int_arch_o,
    output logic [2*CORE_WIDTH-1:0][8:0] am_int_preg_o,
    output logic [CORE_WIDTH-1:0]       am_fp_en_o,
    output logic [CORE_WIDTH-1:0][4:0]  am_fp_arch_o,
    output logic [CORE_WIDTH-1:0][8:0]  am_fp_preg_o,
    // ---- flush（按 rob_tag 截断）------------------------------------------
    // `flush_br_valid_i`：E1 分支解析的部分截断（不含 W1 陷阱源）。组形成用它把
    // **本拍提交**夹紧到 flush 点（见 `kill_young`），故它必须是纯外部信号——
    // `flush_valid_i` 里的 `exc_commit_o` 项是本模块自己的输出，用它做夹紧会形成
    // 组合环（Verilator UNOPTFLAT）。同拍陷阱 + mispredict 时该信号可以是 1：
    // 陷阱指令比 E1 分支更老，夹紧对已停在异常 lane 的提交组是空操作。
    input  logic                        flush_br_valid_i,
    input  logic                        flush_valid_i,
    input  logic [1:0]                  flush_kind_i,   // 01 = 部分截断，10 = 全截断
    input  logic [7:0]                  flush_tag_i,
    output logic                        rob_empty_o,
    output logic [8:0]                  rob_head_ext_o,
    output logic [8:0]                  rob_tail_ext_o,
    // 每 lane「本拍分配的 ROB tag」= 当拍 `tail_q + lane` 的**寄存器**副本。
    //   旧写法让消费者自己做 8 位加（`tail_q + 8'(l)`）：0.400 ns 块级实测的最差锥
    //   正是 `u_rob/tail_q_reg[3] → u_disp/tag_block 索引 → plan_num → alloc_en →
    //   ren_uop_o`（35 级）。加法搬到本模块寄存器的 D 端（`tail_next + l`，与
    //   `tail_q` 同沿更新、同式回卷），消费者只剩「寄存器 → 表查找」，语义逐位不变。
    output logic [CORE_WIDTH-1:0][7:0]  rob_tail_plus_o,
    // ---- S2/M4：最老未完成串行项（向量分区的程序序发射门消费）--------------
    // valid=1 ⇔ ROB 窗口内存在「serializing 且未写回完成」的项，tag = 其中最老者。
    // 向量 uop 执行时读 vtype/vl/vstart 快照，必须不得越过更老的 vset/CSR 写。
    output logic                        ser_pend_valid_o,
    output logic [7:0]                  ser_pend_tag_o
);


  // ---- 分段文件（见 rtl/rename/openpif_rob_*.svh；纯 `include` 切分，无逻辑变化）
  `include "rtl/rename/openpif_rob_decl.svh"
  `include "rtl/rename/openpif_rob_ptr.svh"
  `include "rtl/rename/openpif_rob_wb.svh"
  `include "rtl/rename/openpif_rob_retire.svh"
  `include "rtl/rename/openpif_rob_flush.svh"

endmodule
