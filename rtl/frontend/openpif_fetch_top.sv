// openpif_fetch_top.sv — 前端顶层（pc_gen + fetch_pipe + ibuf + loopbuf 连线）
//
// 职责
//   把 F1..F4 取指流水、48 entry ibuf、128 uop loop buffer 连成可取指的前端 IP：
//     - 重定向（E1/W1）与 fence.i 的 flush 广播；
//     - loop buffer 的 D1 影子填充（回边闭合判定 + 误预测解毒，frontend.md §6）；
//     - loop buffer 命中时旁路 L1I/ITLB/BPU（frontend.md §6），命中条目写 ibuf；
//     - BPU checkpoint 恢复口（`fe_bpu_redirect_*`）与 PMU 事件流（§11）；
//     - BPU F3 精预测的消费：定案 taken 分支替换组内截断点，并经 pc_gen 改道
//       （低于 trap/E1 优先级）；同时把 F2/F3 的组标识导出给 core_top，供 BPU
//       表索引、FTQ 按 id 作废（`fe_f3_redirect_ftq_valid_o`）与预测快照回填；
//     - 与 BPU/ITLB/L1I/MSHR 的端口契约；
//     - `fetch_pkt_t` 交付契约与 PMU/异常/parity 上报。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。
//
// 关键不变量
//   - 前端不产生 flush：只消费 `fe_redirect_*`/`trap_redirect_*`/`fe_fence_i_flush_i`
//     （frontend.md §1 FE-I4）。
//   - `ftq_id` 只来自外部 FTQ 的 `alloc_id_o`（`ftq_alloc_id_i`）：本模块不做本地
//     计数；FTQ 满时 `f1_hold` 阻止本组下传，id 绝不会与 FTQ 窗口错位。
//   - 同一拍 ibuf 写口只有一个来源：fetch_pipe（老，优先）或 loop buffer（年轻）。
//   - loop 命中拍 `f1_valid` 不进流水（无 L1I/ITLB 访问），由 loop 读口直接供 ibuf；
//     `fe_fetch_valid_o` 同拍为 0（BTB/TAGE 访问一并关闭）。
//   - loop 命中启用前必须等流水排空（`loop_clean_q` + 当拍 `!pipe_inflight`）：命中
//     条目直接写 ibuf，若越过 pipe 里更老的组会重复/越序；`loop_wait` 期间压住 F1
//     （重定向拍除外）等排空。见 :396 的量化（不压 F1 会等于关掉 loop）。
//   - 取指异常既随条目入 ibuf（`dec_exc_*` 与 uop 同束，§11），也给出侧带脉冲
//     `fe_fetch_exc_valid_o`（每组恰好一拍，仅供 PMU/统计）。
//   - 重定向拍起 ibuf 占用为 0、loop buffer disarm、拼接寄存器清空。
//
// @spec-ref spec/design/microarch/frontend.md §2（模块拆分与顶层端口）
// @spec-ref spec/design/microarch/frontend.md §8（重定向时序）
// @spec-ref spec/design/microarch/frontend.md §10（反压链与 stall 归因）
// @spec-invariant loop 命中拍写 ibuf 的条目必须与普通取指**同源**：`uop_cnt` 与
//   6 bit 预译码都由 `openpif_fe_types_pkg::fe_uop_count/fe_predecode_bits` 从
//   `inst/len` 重算（loop 条目只存 {pc,inst,len,后继 PC,is_branch}，没有预译码位）。
//   这样同一条指令无论走 pipe 还是走 loop，进 ibuf 的 pred/uop_cnt 完全一致。
// @spec-note §6 的 "D1 旁路" 端口（`loop_valid_o[8]`/`loop_pc_o`/...）已导出；本波
//   D1 仍从 ibuf 取指，loop 命中按"写 ibuf"交付（与 pipe 同一条流水与信用记账）。
//   接 D1 旁路时只需让 dec 在 `loop_hit_o` 拍从该端口取指并停读 ibuf。
// @agent-caution ibuf 写口优先级（pipe > loop）保证了程序序；若改成 loop 优先，
//   跨组边界会出现年轻条目先入队，重定向按 ftq_id 清除会误杀。
// @agent-caution loop 直写口（`loop_wr_fire`）除 pipe 优先/容量/`!f1_hold` 外，还须
//   与 pc_gen 的 redirect/hold 账目一致：补 `!flush_all`（fence.i flush 拍不受理写）
//   与 `!f1_redirect`（重定向/挂起当拍 FTQ 正按组回收 id）。两者共同封住 I-175② 的
//   等待环，见 :418 的 I-175② 注释（FE-14）。
// 填充窗口流水深度（2-01 深度化实验的旋钮）：1 = 单拍（交付态），2/3/4 = 加 1/2/3 级。
// 用编译宏给出默认值（SYN_DEFINES / Verilator -D 均可覆盖），避免动 core_top 的例化。
`ifndef OPENPIF_FILL_STG
// 填充深度 2 → 4（D 级 = fill→loopbuf 边界整束打拍）。这是 `tb_loop_fill_pipe` 的
// 参考模型**验证过**的最深一档（STG=2/3/4 各 1e6 向量逐拍等价）；STG=5（A1 级独立
// 打拍）实测在 last 拍 `fill_pc` 上 232/1e6 向量不等价 ⇒ 未采用（改回 2/3 只需改本宏）。
`define OPENPIF_FILL_STG 4
`endif
module openpif_fetch_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
  import openpif_fe_depth_cfg_pkg::*;
#(
    parameter int FILL_STG = `OPENPIF_FILL_STG
    // loop-fill 影子消费者的 lane 输入恒打一拍（见 g_fill_pipe 处注释）。
    // 曾经是 `FE_CFG_FILL_IN_REG` 门控的 TIMING 档 A/B（`OPENPIF_CFG_NO_FILL_REG`
    // 实测把它关掉以量「影子寄存器值不值一拍」）：实测 netlist 里 fif_* 寄存器块
    // 不存在 ⇒ 合成时它就是关的，而这正是 54 级锥的 15 级 fill 段（`ibuf 读口 →
    // 直通 mux → fill A 级 → b1_contig_st_q`）的切点。2026-12-11 改为恒开：fill 是
    // 影子消费者（只抄 D1 已交付的 lane），晚一拍不影响 D1→rename 交付流与
    // fe_stream_check 契约，故两档行为等价、无 CPI 代价。
)(
    input  logic                clk_i,
    input  logic                rst_n_i,

    // ---- 复位向量（引脚 rvba；core_top 的 boot_pc_i）------------------------
    // 透传给 pc_gen：复位释放后 F1 从这里开始取指（system.md §12）。
    input  logic [VA_W-1:0]     boot_pc_i,

    // ---- 重定向 ------------------------------------------------------------
    input  logic                fe_redirect_valid_i,
    input  logic [VA_W-1:0]     fe_redirect_pc_i,
    input  logic [BR_ID_W-1:0]  fe_redirect_br_id_i,
    input  logic [2:0]          fe_redirect_way_i,
    input  logic                trap_redirect_valid_i,
    input  logic [VA_W-1:0]     trap_redirect_pc_i,
    input  logic                fe_fence_i_flush_i,
    // I-593（fencei_op_q）：fe_fence_i_flush_i 同源子类位 —— 行类 icache CMO
    //（iva/ipa）的 retire 脉冲。flush/重取照常，但**不**启动整表 sweep
    //（单行失效已由 ex_sys 在退休前做掉）。
    input  logic                fe_icmo_line_flush_i,
    // I-593：icache CMO cacheop（ex_sys 的 L1I 序列化点；电平握手）
    input  logic                l1i_cmo_req_i,
    input  logic [1:0]          l1i_cmo_op_i,
    input  logic [63:0]         l1i_cmo_va_i,
    output logic                l1i_cmo_done_o,
    // sfence.vma / satp 写完成脉冲（映射变更）。只有它能证明"已填的 loop body 里
    // 的指令在新的 VA→PA 映射下仍然有效"；`fence.i` 与本信号是两类不同事件。
    // 端口**不带默认值**（DC `VER-721`：SV 入端口默认值不可综合），每个例化点必须
    // 显式连接。core_top 以 `mmu_sfence_done | bpu_satp_wr` 经一级边沿锁存驱动
    // （`fe_sfence_flush_edge`）：命中时不查 L1I/ITLB 的影子副本在映射变更时被整体
    // 作废——这是启用 LPE 的**前置条件**（FE-12；frontend.md §6「映射变更必须在册」）。
    input  logic                fe_sfence_flush_i,
    input  logic                fe_mhint_lpe_i,
    input  logic                fe_mhint_iwpe_i,
    input  logic                fe_mhint_ipld_i,

    // ---- BPU checkpoint 恢复（frontend.md §2/§8：重定向同拍送 BPU）----------
    // `br_id` 是 checkpoint 标签：rename 用它恢复 RAT，BPU 用它恢复 TAGE/ITTAGE
    // 历史与 SUQ。重定向拍与 PC 同拍送出，避免 BPU 用旧历史预测目标自身。
    output logic                fe_bpu_redirect_o,
    output logic [BR_ID_W-1:0]  fe_bpu_redirect_br_id_o,

    // ---- FTQ（ftq_id 的唯一来源，core_top 直连 openpif_ftq）----------------
    input  logic [FTQ_ID_W-1:0] ftq_alloc_id_i,
    input  logic                ftq_alloc_ready_i,
    output logic                ftq_alloc_valid_o,

    // ---- BPU 预测（F1）-----------------------------------------------------
    // `bpu_pred_pc_i` 是**分支 PC**（BPU 块号 + 块内半字号还原，2 B 粒度），
    // 不是组基址：pc_gen 用它判断预测是否属于本组且未被越过，fetch_pipe 用它
    // 截断组内后续指令（I-17）。`bpu_pred_way_i` 是 L1I 路预测。
    input  logic                bpu_pred_valid_i,
    input  logic                bpu_pred_taken_i,
    input  logic [VA_W-1:0]     bpu_pred_pc_i,
    input  logic [VA_W-1:0]     bpu_pred_target_i,
    // I-201：预测分支自身是 16 bit（RVC）—— 行尾偏移 61..63 的分支能否被 F1
    // 采信取决于它（2 B 整条在行内，4 B 要跨行 stitch）。见 pc_gen 的同名端口。
    input  logic                bpu_pred_rvc_i,
    input  logic [2:0]          bpu_pred_way_i,
    input  logic [BR_ID_W-1:0]  bpu_pred_br_id_i,
    // BPU_V2_DELIVER_TAKEN2：F1 第二候选侧带。fetch_top 不消费，只透传给
    // fetch_pipe（f3_pick 的第二候选，E2 纠错）。恒 0 = 无第二候选。
    input  logic                bpu_pred2_valid_i,
    input  logic [VA_W-1:0]     bpu_pred2_pc_i,
    input  logic [VA_W-1:0]     bpu_pred2_target_i,

    // ---- BPU F3 精预测（F3 定案拍；core_top 用 F2 级影子限定）--------------
    // 见 openpif_fetch_pipe 的同名端口与 bpu_top 头部的接线契约 2：
    // BPU 没有 `o_f3_valid`，`bpu_f3_valid_i` 是"产生本次 o_f3_* 的组在 F2 级
    // 有效"的一级延迟影子，`bpu_f3_pc_i` 是该组的 64 B 组基址（复核用）。
    input  logic                bpu_f3_valid_i,
    input  logic [VA_W-1:0]     bpu_f3_pc_i,
    input  logic [3:0]          bpu_f3_dir_i,
    input  logic [3:0][VA_W-1:0] bpu_f3_target_i,
    input  logic [1:0][15:0]    bpu_f3_br_mask_i,
    input  logic [3:0][1:0]     bpu_f3_br_slots_i,
    input  logic                bpu_f3_busy_i,
    input  logic [3:0]          bpu_f3_override_i,   // 仅观测/断言（见 fetch_pipe 注释）

    // ---- 前端各级向外暴露（BPU 索引 / FTQ 按 id 作废与快照回填）-----------
    // F2 级：BPU 表索引流（停顿期间仍指向 F2 的组）与 F3 重定向的作废起点。
    output logic                fe_f2_valid_o,
    output logic [VA_W-1:0]     fe_f2_pc_o,
    output logic                fe_f2_hold_o,
    output logic [FTQ_ID_W-1:0]          fe_f2_ftq_id_o,
    // F3 级：`fe_f3_meta_valid_o` 拍用 `fe_f3_ftq_id_o` 回填 FTQ 预测快照（I-25）。
    output logic [FTQ_ID_W-1:0]          fe_f3_ftq_id_o,
    output logic                fe_f3_meta_valid_o,
    // F3 精预测改道：目标 + "作废起点是 F2 的组"（= FTQ 的 kill_from）。
    output logic                fe_f3_redirect_o,
    output logic [VA_W-1:0]     fe_f3_redirect_pc_o,
    output logic [FTQ_ID_W-1:0]          fe_f3_redirect_ftq_id_o,
    output logic                fe_f3_redirect_ftq_valid_o,
    // 前端在飞组的 ftq_id 掩码（按 FTQ 窗口槽位；I-CMP-CJPEG v2）。
    //   置位 = 该槽位的组在前端仍有 uop：F1 本拍持有的组、F2/F3/F4/组后半/拼接
    //   寄存器、ibuf 队列里的条目。
    //   rename 的 `seen && idle_ok` 尾部收口改用它判"**head 组自己**是否已走完"，
    //   取代旧的全局 `fe_empty`（任何在飞组都阻止归还 ⇒ 窗口满时 alloc_ready=0 →
    //   f1_hold，asm10 实测 +5,799 拍）。
    //   时序：pipe/F1 两路组合（都是 few-gate 的 id 选择）；ibuf 那路是 48 项 OR，
    //   在 fetch_top 内**打一拍**再并进来（`ibuf_ftq_mask_q`），把长锥挡在
    //   rename → FTQ → alloc_ready → f1_hold 这条链之外。滞后一拍不会漏在飞 uop：
    //   ibuf 只要有条目，`dec_valid_i != 0` 本身就否掉 idle 收口；条目被弹走后的
    //   下一拍仍由寄存的那一位挡住（只多保守一拍）。
    output logic [FTQ_ENTRIES-1:0] fe_inflight_mask_o,

    // ---- ITLB --------------------------------------------------------------
    output logic                itlb_req_valid_o,
    output logic [VA_W-1:0]     itlb_req_va_o,
    input  logic                itlb_req_ready_i,
    input  logic                itlb_resp_valid_i,
    input  logic [PPN_W-1:0]    itlb_resp_ppn_i,
    input  logic [2:0]          itlb_resp_perm_i,
    input  logic [1:0]          itlb_resp_fault_i,
    input  logic [5:0]          itlb_resp_attr_i,
    // ---- PMP 准入（I-216）：取指页 X 权限检查的透传口（f2 响应拍）----------
    output logic                pmp_if_chk_req_o,
    output logic [PA_W-1:0]     pmp_if_chk_pa_o,
    input  logic                pmp_if_deny_i,

    // ---- L1I 行请求（MSHR）-------------------------------------------------
    output logic                l1i_req_valid_o,
    output logic [PA_W-1:0]     l1i_req_pa_o,
    input  logic                l1i_req_ready_i,
    // id = MSHR 项号：L2 的 L1I 通道 id 只有 3 bit，响应按它原样回显
    //（`l2_l1i_req_id` / `l2_l1i_rsp_id`）。多笔在飞时这是唯一的归属判据。
    output logic [2:0]          l1i_req_id_o,

    // ---- L1I 回填响应（id 回显，单拍 512 bit 整行）--------------------------
    // MSHR 用项上锁存的 PA/way 自己算 fill 地址（旧实现由 core_top 的单笔适配层
    // 算，地址取 `l1i_out_pa_q`；多笔在飞时那套不再成立）。
    input  logic                l1i_rsp_valid_i,
    input  logic [511:0]        l1i_rsp_data_i,
    input  logic                l1i_rsp_err_i,
    input  logic [2:0]          l1i_rsp_id_i,

    // ---- L1I fill 观测（core_top 的 lat 追踪沿用旧信号名）-------------------
    // 本拍真正落盘的 fill（两个来源二选一）；仅供波形/追踪，不参与功能。
    output logic                l1i_fill_obs_we_o,
    output logic [9:0]          l1i_fill_obs_addr_o,
    output logic [PA_W-1:0]     l1i_fill_obs_pa_o,

    // ---- L1I 宏写口（直写口：core_top 旧单笔适配层 / TB 预装）--------------
    // core_top 改为 id 直通（见报告里的接线 hunk）后这一组恒 0，由 MSHR 自己驱动
    // 宏写口；保留端口是为了"前端先落地"的过渡期里既有 TB 仍可预装行。
    input  logic                l1i_fill_tag_we_i,
    input  logic [9:0]          l1i_fill_tag_addr_i,
    input  logic [27:0]         l1i_fill_tag_data_i,
    input  logic                l1i_fill_data_we_i,
    input  logic [9:0]          l1i_fill_data_addr_i,
    input  logic [511:0]        l1i_fill_data_i,
    input  logic [63:0]         l1i_fill_data_strb_i,
    input  logic                l1i_fill_err_i,
    input  logic [PA_W-7:0]     l1i_fill_err_pa_i,

    // ---- 解码侧（D1，6 条/拍）---------------------------------------------
    input  logic                dec_ready_i,
    // I-19：本拍 rename 实际接收的 lane 数（0..6，恒为 dec_valid_o 的前缀）。
    // ibuf 只弹出这么多条；其余条目留在队首，下拍从 lane 0 重新呈现。
    input  logic [2:0]          dec_acc_num_i,
    output logic [CORE_WIDTH-1:0]           dec_valid_o,
    output logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pc_o,
    output logic [CORE_WIDTH-1:0][31:0]     dec_inst_o,
    output logic [CORE_WIDTH-1:0][1:0]      dec_len_o,
    output logic [CORE_WIDTH-1:0][1:0]      dec_uop_cnt_o,
    output logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]      dec_ftq_id_o,
    output logic [CORE_WIDTH-1:0][5:0]      dec_pred_o,
    // I-18：随条目携带的"本组预测 taken 的分支"方向/目标（其余 lane 恒 0）。
    output logic [CORE_WIDTH-1:0]           dec_pred_taken_o,
    output logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pred_target_o,
    // 取指异常随条目交付（与 dec_* 同拍同 lane；D1 直接拼进 uop_t.exc_*）
    output logic [CORE_WIDTH-1:0]           dec_exc_valid_o,
    output logic [CORE_WIDTH-1:0][4:0]      dec_exc_cause_o,
    // I-230：取指异常的 `mtval` 相对 `mepc` 的 +2 标志（跨行 32 bit 指令高半被拒时
    //   为 1：mepc = 低半 pc、mtval = 失败的 parcel = mepc+2）。其余取指异常恒 0。
    output logic [CORE_WIDTH-1:0]           dec_exc_p2_o,

    // ---- loop buffer 旁路（给 D1 的 8 uop/拍）------------------------------
    output logic                loop_hit_o,
    output logic [LOOP_RD_PORTS-1:0]        loop_valid_o,
    output logic [LOOP_RD_PORTS-1:0][VA_W-1:0] loop_pc_o,
    output logic [LOOP_RD_PORTS-1:0][31:0]     loop_inst_o,
    output logic [LOOP_RD_PORTS-1:0][1:0]      loop_len_o,
    output logic [LOOP_RD_PORTS-1:0][VA_W-1:0] loop_next_pc_o,

    // ---- 交付契约 ----------------------------------------------------------
    output fetch_pkt_t          fe_fetch_pkt_o,

    // ---- 送 BPU 的取指流 ---------------------------------------------------
    output logic                fe_fetch_valid_o,
    output logic [VA_W-1:0]     fe_fetch_pc_o,
    output logic                fe_fetch_stall_o,

    // ---- 取指异常 ----------------------------------------------------------
    output logic                fe_fetch_exc_valid_o,
    output logic [4:0]          fe_fetch_exc_cause_o,
    output logic [VA_W-1:0]     fe_fetch_exc_tval_o,
    output logic [VA_W-1:0]     fe_fetch_exc_pc_o,

    // ---- 缓存错误上报（MCER/SCER）-----------------------------------------
    output logic                fe_cer_valid_o,
    output logic [1:0]          fe_cer_type_o,
    output logic [2:0]          fe_cer_way_o,
    output logic [6:0]          fe_cer_index_o,

    // ---- PMU ---------------------------------------------------------------
    output logic [3:0]          pmu_fe_f2id_o,
    output logic [3:0]          pmu_fe_stall_o,
    // frontend.md §11 事件：本模块给出未单列成专用口的那些 id
    // （0/4 由 pmu_fe_f2id_o/pmu_fe_stall_o 单列，见 §11 表）。
    output logic                pmu_fe_evt_valid_o,
    output logic [3:0]          pmu_fe_evt_id_o
);

  // TS-21 Cut C：fetch_pipe→ibuf 组描述寄存器的可选级（`OPENPIF_CFG_IBUF_WR_STG=1`
  //   打开；默认 0 = 交付态同拍直写）。见下方 g_ibuf_wr_stg/g_ibuf_wr_bypass。
  `ifdef OPENPIF_CFG_IBUF_WR_STG_ON
  localparam bit IBUF_WR_STG = 1'b1;
  `else
  localparam bit IBUF_WR_STG = 1'b0;
  `endif

  // =========================================================================
  // pc_gen ↔ fetch_pipe
  // =========================================================================
  logic                f1_valid;
  logic [VA_W-1:0]     f1_pc;
  logic [FTQ_ID_W-1:0]          f1_ftq_id;
  logic [2:0]          f1_way_pred;
  logic                f1_loop_hit;
  logic [6:0]          f1_bytes_valid;
  logic                f1_branch_taken;
  logic [VA_W-1:0]     f1_branch_pc;
  logic [VA_W-1:0]     f1_branch_target;

  // =========================================================================
  // loop buffer
  // =========================================================================
  logic                loop_arm_hit;
  logic [LOOP_RD_PORTS-1:0]        lp_valid;
  logic [3:0]                      lp_cnt;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] lp_pc;
  logic [LOOP_RD_PORTS-1:0][31:0]     lp_inst;
  logic [LOOP_RD_PORTS-1:0][1:0]      lp_len;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] lp_next_pc;
  // loopbuf 的预译码/uop 影子 + "最后一条有效 lane"（2 GHz：把 fe_predecode /
  // popcount+比较 从 `rd_ptr → ibuf 写口` 的组合锥里摘掉，见 loopbuf 端口注释）。
  logic [LOOP_RD_PORTS-1:0][5:0]      lp_dec;
  logic [LOOP_RD_PORTS-1:0][1:0]      lp_uopc;
  logic [LOOP_RD_PORTS-1:0]           lp_lastlane;
  logic                loop_last;
  logic [VA_W-1:0]     loop_backedge_pc;
  logic                loop_armed;
  logic [7:0]          loop_body_len;
  logic [VA_W-1:0]     loop_body_base;
  logic                loop_overflow;

  // =========================================================================
  // ibuf
  // =========================================================================
  logic                ibuf_wr_valid;
  logic [3:0]          ibuf_wr_cnt;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_pc;
  logic [FETCH_INST-1:0][31:0]     ibuf_wr_inst;
  logic [FETCH_INST-1:0][1:0]      ibuf_wr_len;
  logic [FETCH_INST-1:0][1:0]      ibuf_wr_uop_cnt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0]      ibuf_wr_ftq_id;
  logic [FETCH_INST-1:0][5:0]      ibuf_wr_pred;
  logic [FETCH_INST-1:0]           ibuf_wr_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_ptarget;
  // TS-21 Cut C：fetch_pipe → ibuf 之间的组描述寄存器（+1 拍，断开 emit→ibuf 写口锥）。
  // 生产者侧（pipe/loop 仲裁）写 *_d；ibuf 只消费寄存后的 *_q（下面沿用 ibuf_wr_* 名）。
  logic [FETCH_INST-1:0]      ibuf_wr_exc_valid_d;
  logic [FETCH_INST-1:0][4:0] ibuf_wr_exc_cause_d;
  logic [FETCH_INST-1:0]      ibuf_wr_exc_p2_d;
  logic [FETCH_INST-1:0]      ibuf_wr_valid_d;
  logic [3:0]                 ibuf_wr_cnt_d;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_pc_d;
  logic [CORE_WIDTH-1:0][7:0] ibuf_wr_ofs_d;
  logic [FETCH_INST-1:0][31:0] ibuf_wr_inst_d;
  logic [FETCH_INST-1:0][1:0] ibuf_wr_len_d;
  logic [FETCH_INST-1:0][1:0] ibuf_wr_uop_cnt_d;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] ibuf_wr_ftq_id_d;
  logic [FETCH_INST-1:0][5:0] ibuf_wr_pred_d;
  logic [FETCH_INST-1:0]      ibuf_wr_ptaken_d;
  logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_ptarget_d;
  logic                       ibuf_wr_slot_v;
  logic                       ibuf_wr_slot_ready;

  logic                ibuf_wr_ready;
  logic                ibuf_wr_ready_any;   // 与条数无关的整批可写（F3 直写判定）

  logic [CORE_WIDTH-1:0]           ibuf_rd_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0] ibuf_rd_pc;
  // 零拍锥分解（2026-11-28）：直通判据用的阵列侧 pc + 写组偏移 + 直通选中位
  logic [CORE_WIDTH-1:0][VA_W-1:0] ibuf_rd_pc_raw;
  logic                            ibuf_rd_byp;
  logic [CORE_WIDTH-1:0][7:0]      ibuf_wr_ofs;
  logic [CORE_WIDTH-1:0][7:0]      ibuf_rd_ofs;
  logic [CORE_WIDTH-1:0][31:0]     ibuf_rd_inst;
  logic [CORE_WIDTH-1:0][1:0]      ibuf_rd_len;
  logic [CORE_WIDTH-1:0][1:0]      ibuf_rd_uop_cnt;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]      ibuf_rd_ftq_id;
  logic [3:0]                      ibuf_rd_cnt;
  logic [CORE_WIDTH-1:0][5:0]      ibuf_rd_pred;
  logic [CORE_WIDTH-1:0]           ibuf_rd_ptaken;
  logic [CORE_WIDTH-1:0][VA_W-1:0] ibuf_rd_ptarget;
  logic [CORE_WIDTH-1:0]           ibuf_rd_exc_valid;
  logic [CORE_WIDTH-1:0][4:0]      ibuf_rd_exc_cause;
  logic [6:0]                      ibuf_entries;
  logic [IBUF_CREDIT_W-1:0]        ibuf_credit;
  logic                            ibuf_empty;

  // =========================================================================
  // fetch_pipe 输出
  // =========================================================================
  logic                pipe_wr_valid;
  logic                pipe_wr_reg_valid;
  logic [3:0]          pipe_wr_cnt;
  logic [FETCH_INST-1:0][VA_W-1:0] pipe_wr_pc;
  logic [FETCH_INST-1:0][7:0]      pipe_wr_ofs;
  logic [FETCH_INST-1:0][31:0]     pipe_wr_inst;
  logic [FETCH_INST-1:0][1:0]      pipe_wr_len;
  logic [FETCH_INST-1:0][1:0]      pipe_wr_uop_cnt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0]      pipe_wr_ftq_id;
  logic [FETCH_INST-1:0][5:0]      pipe_wr_pred;
  logic [FETCH_INST-1:0]           pipe_wr_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] pipe_wr_ptarget;
  logic [FETCH_INST-1:0]           pipe_wr_exc_valid;
  logic [FETCH_INST-1:0][4:0]      pipe_wr_exc_cause;
  logic [FETCH_INST-1:0]           pipe_wr_exc_p2;   // I-230：exc mtval = pc + 2 标志
  logic                pipe_stall;
  logic [3:0]          pipe_stall_code;
  logic                l1i_inval_busy;   // fence.i tag 清扫中（pipe 停取指；调试观测）
  logic                pipe_f1_ready;
  logic                way_replay;
  logic                itlb_miss;
  logic                icache_miss;
  logic                rvc_stitch;
  logic                page_cross;
  logic                fe_cer_valid;
  logic [1:0]          fe_cer_type;
  logic [2:0]          fe_cer_way;
  logic [6:0]          fe_cer_index;
  logic [3:0]          pmu_f2id;

  // =========================================================================
  // flush 广播
  // =========================================================================
  logic flush_all;
  assign flush_all = fe_fence_i_flush_i | trap_redirect_valid_i | fe_redirect_valid_i;

  // ---- loop 命中启用条件（防越序 / 防抢跑）--------------------------------
  // loop 命中把条目**直接写 ibuf**，而 pipe 里可能还有更老的组没落 ibuf。若命中
  // 先写，ibuf 里就会出现"新条目在旧条目之前"（越序）或重复 uop。
  //
  // `loop_clean_q` 是 arm 后第一次排空的 **sticky** 记忆，单靠它不够：redirect→base
  // 之后 loop 仍 armed/clean，而 pipe 继续把本轮后半取完；下一个回边把 PC 拉回
  // base 时命中用的是 sticky 值，会做两件错事：
  //   ① 越序：命中条目**先于**仍在 F2/F3/F4 的更老组写入 ibuf；
  //   ② 抢跑：loop 几拍就能把分支目标路径整段写进 ibuf，而 F3 精预测改道**不
  //      flush**（`flush_all` 只含 fence/trap/E1），ibuf 也没有按 ftq_id 逐项失效
  //      的口（本文件 `flush_ftq_*` 恒 0）⇒ 错误路径的 loop 条目无法被 F3 改道
  //      回收。实测 LPE=1 i10：退休流在 0x227a 之后多出 0x21a8..0x21c4 整段
  //      （+2135 条、CRC 0x624c≠0xfcaf）。
  // 故命中要求**当拍** `!pipe_inflight`，与 `loop_clean_q` 取与。
  //
  // 不用"压住 F1 等排空"（`loop_wait`）换命中率会**取消命中**：pipe 常驻在飞组，
  // 只有 flush/排空拍才碰得上 ⇒ i10 命中从 10,308 掉到 218（140 万拍里）= 等于关掉。
  // 故保留 `loop_wait`（命中待命时压 F1 等排空），代价在下面的注释里量化。
  logic loop_hit_use;     // 真正启用的命中（写 ibuf / 供 pc_gen / 旁路口）
  logic loop_wait;        // 命中待命：压住 F1，等流水排空
  logic loop_clean_q;     // 本轮 arm 后流水已排空（sticky）
  logic loop_ready;       // 命中可启用：已排空且当拍无在飞组
  logic pipe_inflight;
  logic f1_redirect;      // pcgen 输出：any_redirect 的转发（FE-14 门控用；须先声明）

  assign loop_ready   = loop_clean_q && !pipe_inflight;
  assign loop_hit_use = loop_arm_hit && loop_ready;
  // 命中待命压住 F1，但**重定向拍不能压**：那一拍 F1 上放的是重定向目标
  // （pc_gen `f1_pc_o = redirect_pc`，I-201），fetch_pipe 的 flush 分支正是靠
  // `f1_valid_i` 把目标组采进 F2；而 loop 侧同拍被 `!f1_redirect` 闸住（不写
  // ibuf）⇒ 目标组三条路全丢（pipe 不收 / loop 不写 / pc_gen 已按 I-201 推进到
  // 目标的顺序后继或预测目标），ibuf 写流在目标处出现空洞（LPE=1 i10 实测
  // c≈150k：uop-stream prev=0x488 cur=0x340，loop base 0x316 命中臂在同一拍）。
  // LPE=0 时 loop_wait 恒 0，无此路径 —— 只用 loop 态修，不碰 pipe 契约。
  assign loop_wait    = loop_arm_hit && !loop_ready && !f1_redirect;

  // ---- 在飞组掩码（I-CMP-CJPEG v2）----------------------------------------
  // 见端口注释。uop 只可能从 F1 进流水 / 由 loop 或 F3 直写进 ibuf，之后沿
  // F2→F3→F4→ibuf→D1 前进；pipe 掩码 + F1 覆盖"当拍在流水/本拍被采走"的组，
  // ibuf 掩码（寄存一拍）覆盖队列里的条目。新组的 id 只能由 FTQ 分配产生
  // （`alloc_id_o = tail`，未归还的 head 不会被分配），故不存在"同拍归还 + 同拍
  // 分配同一 id"的漏判。
  logic [FTQ_ENTRIES-1:0] pipe_ftq_mask;
  logic [FTQ_ENTRIES-1:0] ibuf_ftq_mask;
  logic [FTQ_ENTRIES-1:0] ibuf_ftq_mask_q;   // 48 项 OR 打一拍（时序）

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) ibuf_ftq_mask_q <= '0;
    else          ibuf_ftq_mask_q <= ibuf_ftq_mask;
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i)                  loop_clean_q <= 1'b0;
    else if (!loop_armed)          loop_clean_q <= 1'b0;
    else if (ibuf_empty && !pipe_inflight) loop_clean_q <= 1'b1;
  end

  // ---- loop 写 ibuf 的握手（pipe 优先）----------------------------------
  logic loop_wr_fire;
  // DC 要求「先声明后使用」（VER-956）：以下信号在本文件后面才被声明，前置到使用之前（仅搬声明）。
  logic f1_hold;        // pcgen 输出：FTQ 无 id，本拍不得采走
  // `f1_redirect` 已在 loop 态段落前声明（line 419），此处不再重复。
  // 用 `ibuf_wr_ready_any`（space ≥ 12）而不是精确的 `ibuf_wr_ready`：loop 一拍最多
  // 写 LOOP_RD_PORTS(=8) 项，12 个空位一定够；而精确判据会让 f1_can_accept 组合
  // 依赖 pipe 的写条数（F3 直写改造后那条链会绕回对齐扫描，形成组合环）。
  // 用 `pipe_wr_reg_valid`（只含 F4 寄存器的写，不含 F3 直写）而不是
  // `pipe_wr_valid`：直写在 `!loop_armed` 时才可能成立，此时 loop 写必为 0，
  // 两者逐拍等价；而用寄存器版可以剪掉
  // "pipe_wr_valid → f1_can_accept → ftq_alloc_fire → BPU → o_f3_* → 对齐扫描"
  // 这条组合回路（见 openpif_fetch_pipe 的 `ibuf_rdy_f4` 注释）。
  // I-175②（FE-14）：命中拍还要与 pc_gen 的 redirect/hold 账目一致后才能落 ibuf。
  // pc_gen 内部把命中按 `~any_redirect` 门控（`f1_loop_hit_o`/`loop_sel`），但
  // `flush_all` 与 `any_redirect` 不等价（`redir_pend_q` 挂起拍也算 redirect）：
  // 重定向/挂起当拍若放行 loop 直写，条目带的 `f1_ftq_id` 正是 FTQ 要按重定向组
  // 回收的 id，而 flush 拍 pipe 侧按 `f1_valid` 受理新组 ⇒ loop 条目可能越过更老
  // 的 pipe 组（I-175② 的"loop 写口 ftq_id 记账不一致"等待环）。补 `!f1_redirect`
  // （pc_gen `any_redirect` 的转发，与 `loop_sel` 同一条件）与 `!flush_all`
  // （fence.i flush 拍本就不受理写）。`!f1_hold` 保留：hold 拍 id 未分配，条目会
  // 带未分配的 `f1_ftq_id`。
  assign loop_wr_fire = loop_hit_use && !pipe_wr_reg_valid && (!pipe_wr_valid || !IBUF_WR_STG) &&
                        (IBUF_WR_STG ? (ibuf_wr_slot_v ? ibuf_wr_ready_any : 1'b1) : ibuf_wr_ready_any) &&
                        !f1_hold && !flush_all && !f1_redirect;
  // ---- F1 推进条件 -------------------------------------------------------
  // `f1_can_accept` 是下游本拍可接收；pcgen 再用 `f1_hold`（FTQ 无 id）门控：
  // 组真正离开 F1 = f1_can_accept & ~f1_hold。hold 拍不采组、也不做 loop 写，
  // 下一拍重试（不丢组、不带错 ftq_id）。
  logic f1_can_accept;
  assign f1_can_accept = loop_wait   ? 1'b0 :
                         loop_hit_use ? loop_wr_fire : pipe_f1_ready;

  // ---- 在飞组掩码组合 ----------------------------------------------------
  // pipe/F1 两路必须**当拍**：它们覆盖的组可能在本拍离开流水进入 ibuf（条目下一
  // 拍才在 ibuf 掩码里）。写束不需要单独一路：F4 寄存器腿的 id 在 pipe 掩码的
  // F4 lane 里、F3 直写在 F3/grp 里、loop 直写在 F1 里（`loop_wr_fire` 含
  // `!f1_hold`/`!flush_all`/`!f1_redirect`，与重定向/hold 账目一致后才落 ibuf）。
  // F1 的 id 只在 `!f1_hold` 时可信（hold 拍尚未分配 id，`f1_ftq_id` 是 FTQ 的
  // `alloc_id_o` 自由槽，把它算进来会与尚未归还的 head 撞车）。
  always_comb begin
    fe_inflight_mask_o = pipe_ftq_mask | ibuf_ftq_mask_q;
    if (f1_valid && !f1_hold)
      fe_inflight_mask_o[f1_ftq_id[FTQ_DEPTH_W-1:0]] = 1'b1;
  end

  // =========================================================================
  // openpif_pc_gen
  // =========================================================================
  // DC 要求「先声明后使用」（VER-956/VER-954）：以下信号在本文件后面才声明，前置到使用之前（仅搬声明）。
  logic [VA_W-1:0] loop_advance_pc;
  // F3 精预测改道（fetch_pipe 产生 → pc_gen 选目标，优先级低于 trap/E1）
  logic                f3_redirect_valid;
  logic [VA_W-1:0]     f3_redirect_pc;
  logic                fe_f3_valid;            // F3 级有组（仅观测）
  logic                fe_f3_meta_valid_raw;   // pipe 的对齐拍（再由 flush 门控）
  openpif_pc_gen u_pc_gen (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .boot_pc_i           (boot_pc_i),
      .fe_redirect_valid_i (fe_redirect_valid_i),
      .fe_redirect_pc_i    (fe_redirect_pc_i),
      .fe_redirect_way_i   (fe_redirect_way_i),
      .trap_redirect_valid_i(trap_redirect_valid_i),
      .trap_redirect_pc_i  (trap_redirect_pc_i),
      .fe_fence_i_flush_i  (fe_fence_i_flush_i),
      .f3_redirect_valid_i (f3_redirect_valid),
      .f3_redirect_pc_i    (f3_redirect_pc),
      .loop_hit_i          (loop_hit_use),
      .loop_next_pc_i      (loop_advance_pc),
      .bpu_pred_valid_i    (bpu_pred_valid_i),
      .bpu_pred_taken_i    (bpu_pred_taken_i),
      .bpu_pred_pc_i       (bpu_pred_pc_i),
      .bpu_pred_target_i   (bpu_pred_target_i),
      .bpu_pred_rvc_i      (bpu_pred_rvc_i),
      .bpu_pred_way_i      (bpu_pred_way_i),
      .advance_i           (f1_can_accept),
      .ftq_alloc_id_i      (ftq_alloc_id_i),
      .ftq_alloc_ready_i   (ftq_alloc_ready_i),
      .ftq_alloc_valid_o   (ftq_alloc_valid_o),
      .f1_valid_o          (f1_valid),
      .f1_pc_o             (f1_pc),
      .f1_ftq_id_o         (f1_ftq_id),
      .f1_way_pred_o       (f1_way_pred),
      .f1_loop_hit_o       (f1_loop_hit),
      .f1_bytes_valid_o    (f1_bytes_valid),
      .f1_branch_taken_o   (f1_branch_taken),
      .f1_branch_pc_o      (f1_branch_pc),
      .f1_branch_target_o  (f1_branch_target),
      .f1_hold_o           (f1_hold),
      .f1_redirect_o       (f1_redirect)
  );

  // F3 重定向输出（pipe → pc_gen / core_top 的 FTQ kill / 本文件的 loop 填充）
  assign fe_f3_redirect_o              = f3_redirect_valid;
  assign fe_f3_redirect_pc_o           = f3_redirect_pc;
  // 预测快照回填拍：flush 拍 F3 组已作废（pipe 同拍清 valid），不写 FTQ。
  assign fe_f3_meta_valid_o            = fe_f3_meta_valid_raw & ~flush_all;

  // =========================================================================
  // L1I MSHR：fetch_pipe 的行请求 → L1I/L2 通道（id 回显），L2 回填 → 宏写口
  // =========================================================================
  // `MSHR_I`（=8）在这里被真实消费：每一笔在飞缺失占一个项，id = 项号。fetch_pipe
  // 侧看到的仍是"发请求 → 等这一行的 fill"的旧契约（`fp_l1i_req_*` /
  // `fp_l1i_fill_*`），所以 pipe 的判定/唤醒逻辑逐位不变。
  logic                fp_l1i_req_valid;
  logic [PA_W-1:0]     fp_l1i_req_pa;
  logic                fp_l1i_req_ready;
  logic                fp_l1i_fill_tag_we;
  logic [9:0]          fp_l1i_fill_tag_addr;
  logic [27:0]         fp_l1i_fill_tag_data;
  logic                fp_l1i_fill_data_we;
  logic [9:0]          fp_l1i_fill_data_addr;
  logic [511:0]        fp_l1i_fill_data;
  logic [63:0]         fp_l1i_fill_data_strb;
  logic                fp_l1i_fill_err;
  logic [PA_W-7:0]     fp_l1i_fill_err_pa;

  logic                mshr_fill_tag_we;
  logic [9:0]          mshr_fill_tag_addr;
  logic [27:0]         mshr_fill_tag_data;
  logic                mshr_fill_data_we;
  logic [9:0]          mshr_fill_data_addr;
  logic [511:0]        mshr_fill_data;
  logic [63:0]         mshr_fill_data_strb;
  logic                mshr_fill_err;
  logic [PA_W-7:0]     mshr_fill_err_pa;
  logic [PA_W-1:0]     mshr_fill_pa;

  // fill 的两个来源（MSHR 按 id 回填 / 直写口预装或旧 core_top 适配层）互斥：
  // MSHR 驱动时地址与数据全部取 MSHR。core_top 改为 id 直通后 `l1i_fill_*_i`
  // 恒 0，这里的 mux 常量折叠成 MSHR 直通（无额外逻辑）。
  assign fp_l1i_fill_tag_we    = mshr_fill_tag_we | l1i_fill_tag_we_i;
  assign fp_l1i_fill_tag_addr  = mshr_fill_tag_we ? mshr_fill_tag_addr
                                                  : l1i_fill_tag_addr_i;
  assign fp_l1i_fill_tag_data  = mshr_fill_tag_we ? mshr_fill_tag_data
                                                  : l1i_fill_tag_data_i;
  assign fp_l1i_fill_data_we   = mshr_fill_data_we | l1i_fill_data_we_i;
  assign fp_l1i_fill_data_addr = mshr_fill_data_we ? mshr_fill_data_addr
                                                   : l1i_fill_data_addr_i;
  assign fp_l1i_fill_data      = mshr_fill_data_we ? mshr_fill_data
                                                   : l1i_fill_data_i;
  assign fp_l1i_fill_data_strb = mshr_fill_data_we ? mshr_fill_data_strb
                                                   : l1i_fill_data_strb_i;
  assign fp_l1i_fill_err       = mshr_fill_err | l1i_fill_err_i;
  assign fp_l1i_fill_err_pa    = mshr_fill_err ? mshr_fill_err_pa
                                               : l1i_fill_err_pa_i;

  // 观测口：本拍真正落盘的 fill（直写口的 PA 由 {tag,set} 还原，与 pipe 的
  // `fill_line_is_miss` 同口径）。core_top 的 lat 追踪按旧信号名采样这一组。
  assign l1i_fill_obs_we_o   = fp_l1i_fill_tag_we;
  assign l1i_fill_obs_addr_o = fp_l1i_fill_tag_addr;
  assign l1i_fill_obs_pa_o   = mshr_fill_tag_we
                             ? mshr_fill_pa
                             : {{l1i_fill_tag_data_i[27:1], l1i_fill_tag_addr_i[6:0]},
                                6'b0};

  openpif_l1i_mshr #(.N(MSHR_I)) u_l1i_mshr (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .req_valid_i         (fp_l1i_req_valid),
      .req_pa_i            (fp_l1i_req_pa),
      .req_ready_o         (fp_l1i_req_ready),
      .req_merge_o         (),
      .full_o              (),
      .l2_req_valid_o      (l1i_req_valid_o),
      .l2_req_pa_o         (l1i_req_pa_o),
      .l2_req_id_o         (l1i_req_id_o),
      .l2_req_ready_i      (l1i_req_ready_i),
      .l2_rsp_valid_i      (l1i_rsp_valid_i),
      .l2_rsp_data_i       (l1i_rsp_data_i),
      .l2_rsp_err_i        (l1i_rsp_err_i),
      .l2_rsp_id_i         (l1i_rsp_id_i),
      .fill_tag_we_o       (mshr_fill_tag_we),
      .fill_tag_addr_o     (mshr_fill_tag_addr),
      .fill_tag_data_o     (mshr_fill_tag_data),
      .fill_data_we_o      (mshr_fill_data_we),
      .fill_data_addr_o    (mshr_fill_data_addr),
      .fill_data_o         (mshr_fill_data),
      .fill_data_strb_o    (mshr_fill_data_strb),
      .fill_err_o          (mshr_fill_err),
      .fill_err_pa_o       (mshr_fill_err_pa),
      .fill_pa_o           (mshr_fill_pa),
      .ext_fill_tag_we_i   (l1i_fill_tag_we_i),
      .ext_fill_tag_addr_i (l1i_fill_tag_addr_i),
      .ext_fill_tag_data_i (l1i_fill_tag_data_i),
      .ext_fill_err_i      (l1i_fill_err_i),
      .ext_fill_err_pa_i   (l1i_fill_err_pa_i),
      // 整表失效：与 tag 清扫同源（fence.i / icache 整表 CMO）。行类 CMO 的
      // retire 脉冲不启动 sweep（I-593），由下面的单行口处理。
      .inval_i             (fe_fence_i_flush_i & ~fe_icmo_line_flush_i),
      .inval_line_i        (l1i_cmo_req_i && (l1i_cmo_op_i == 2'b10)),
      // 单行失效的地址必须是 **PA**（tag 阵列存 `PA[39:13]`）。M8 之后该值由构造
      // 保证：`ex_sys` 在分页生效（satp.MODE!=Bare 且 prv!=M）时把 VA 类 iva 判成
      // 非法指令，到不了这里；Bare/M 态下 VA==PA，ipa 的 rs1 本来就是 PA。
      // 见 spec/design/microarch/frontend.md §3.2。
      .inval_line_pa_i     (l1i_cmo_va_i[PA_W-1:0]),
      .busy_o              (),
      .valid_o             ()
  );

  // =========================================================================
  // openpif_fetch_pipe
  // =========================================================================
  openpif_fetch_pipe #(
      // PERF/TIMING 两档都保留 F3→ibuf 直写：TIMING 档关掉它（=再插一级）会让
      // 官方 `didt_wfi_novec` 在 TIMING 档 stuck self-loop（cut-1 单独 19/0/0），
      // 属交付契约破坏 ⇒ 不作交付态。见 openpif_fe_depth_cfg_pkg 的负结果留档。
      .F4_BYPASS_EN        (1'b1),
      .FE_BR_OFF6          (1'b1)   /* EXP: 行内偏移域截断（6 bit 比较） */
      /* TS-40：`ALIGN_IMPL_PREFIX`/`ALIGN_TWO_STAGE` 两个对齐实现开关已退役，
         交付态固定 F2 fe_scan → F3 fe_get（寄存）→ F3b fe_pack → F4 写口。 */
  ) u_fetch_pipe (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      // loop_wait 期间不给 pipe 新组：要等它在飞的组排空，命中才能安全接管
      // ibuf（否则 F1 不断造出同一迭代的副本，永远排不空）。
      .f1_valid_i          (f1_valid & ~f1_loop_hit & ~f1_hold & ~loop_wait),
      .f1_pc_i             (f1_pc),
      .f1_ftq_id_i         (f1_ftq_id),
      .f1_way_pred_i       (f1_way_pred),
      .f1_loop_hit_i       (f1_loop_hit),
      .f1_bytes_valid_i    (f1_bytes_valid),
      .f1_branch_taken_i   (f1_branch_taken),
      .f1_branch_pc_i      (f1_branch_pc),
      .f1_branch_target_i  (f1_branch_target),
      .f3_pred_valid_i     (bpu_f3_valid_i),
      .f3_pred_pc_i        (bpu_f3_pc_i),
      .f3_dir_i            (bpu_f3_dir_i),
      .f3_target_i         (bpu_f3_target_i),
      .f3_br_mask_i        (bpu_f3_br_mask_i),
      .f3_br_slots_i       (bpu_f3_br_slots_i),
      .f3_busy_i           (bpu_f3_busy_i),
      .f3_pred2_valid_i   (bpu_pred2_valid_i),
      .f3_pred2_pc_i      (bpu_pred2_pc_i),
      .f3_pred2_target_i  (bpu_pred2_target_i),
      .itlb_req_valid_o    (itlb_req_valid_o),
      .itlb_req_va_o       (itlb_req_va_o),
      .itlb_req_ready_i    (itlb_req_ready_i),
      .itlb_resp_valid_i   (itlb_resp_valid_i),
      .itlb_resp_ppn_i     (itlb_resp_ppn_i),
      .itlb_resp_perm_i    (itlb_resp_perm_i),
      .itlb_resp_fault_i   (itlb_resp_fault_i),
      .itlb_resp_attr_i    (itlb_resp_attr_i),
      .pmp_if_chk_req_o    (pmp_if_chk_req_o),
      .pmp_if_chk_pa_o     (pmp_if_chk_pa_o),
      .pmp_if_deny_i       (pmp_if_deny_i),
      .l1i_req_valid_o     (fp_l1i_req_valid),
      .l1i_req_pa_o        (fp_l1i_req_pa),
      .l1i_req_ready_i     (fp_l1i_req_ready),
      .l1i_fill_tag_we_i   (fp_l1i_fill_tag_we),
      .l1i_fill_tag_addr_i (fp_l1i_fill_tag_addr),
      .l1i_fill_tag_data_i (fp_l1i_fill_tag_data),
      .l1i_fill_data_we_i  (fp_l1i_fill_data_we),
      .l1i_fill_data_addr_i(fp_l1i_fill_data_addr),
      .l1i_fill_data_i     (fp_l1i_fill_data),
      .l1i_fill_data_strb_i(fp_l1i_fill_data_strb),
      .l1i_fill_err_i      (fp_l1i_fill_err),
      .l1i_fill_err_pa_i   (fp_l1i_fill_err_pa),
      // fence.i 的 tag 失效清扫：脉冲与取指 flush 同源（同一拍起清扫、其后
      // 1024 拍 pipe 停取指，见 openpif_l1i_inval / frontend.md §3）。
      // I-593：行类 icache CMO（iva/ipa）的 retire 脉冲不启动 sweep。
      .l1i_inval_req_i     (fe_fence_i_flush_i & ~fe_icmo_line_flush_i),
      .l1i_inval_busy_o    (l1i_inval_busy),
      // I-593：icache CMO cacheop（电平握手）
      .l1i_cmo_req_i       (l1i_cmo_req_i),
      .l1i_cmo_op_i        (l1i_cmo_op_i),
      .l1i_cmo_va_i        (l1i_cmo_va_i),
      .l1i_cmo_done_o      (l1i_cmo_done_o),
      .ibuf_wr_valid_o     (pipe_wr_valid),
      .ibuf_wr_reg_valid_o (pipe_wr_reg_valid),
      .ibuf_wr_cnt_o       (pipe_wr_cnt),
      .ibuf_wr_pc_o        (pipe_wr_pc),
      .ibuf_wr_ofs_o       (pipe_wr_ofs),
      .ibuf_wr_inst_o      (pipe_wr_inst),
      .ibuf_wr_len_o       (pipe_wr_len),
      .ibuf_wr_uop_cnt_o   (pipe_wr_uop_cnt),
      .ibuf_wr_ftq_id_o    (pipe_wr_ftq_id),
      .ibuf_wr_pred_o      (pipe_wr_pred),
      .ibuf_wr_ptaken_o    (pipe_wr_ptaken),
      .ibuf_wr_ptarget_o   (pipe_wr_ptarget),
      .ibuf_wr_exc_valid_o (pipe_wr_exc_valid),
      .ibuf_wr_exc_cause_o (pipe_wr_exc_cause),
      .ibuf_wr_exc_p2_o    (pipe_wr_exc_p2),
      .ibuf_wr_ready_i     (ibuf_wr_slot_ready),
      .ibuf_room_any_i     (IBUF_WR_STG ? (ibuf_wr_slot_v ? ibuf_wr_ready_any : 1'b1) : ibuf_wr_ready_any),
      .loop_armed_i        (loop_armed),
      .fetch_pkt_o         (fe_fetch_pkt_o),
      .fe_exc_valid_o      (fe_fetch_exc_valid_o),
      .fe_exc_cause_o      (fe_fetch_exc_cause_o),
      .fe_exc_tval_o       (fe_fetch_exc_tval_o),
      .fe_exc_pc_o         (fe_fetch_exc_pc_o),
      .flush_i             (flush_all),
      .stall_o             (pipe_stall),
      .stall_code_o        (pipe_stall_code),
      .way_replay_o        (way_replay),
      .itlb_miss_o         (itlb_miss),
      .icache_miss_o       (icache_miss),
      .rvc_stitch_o        (rvc_stitch),
      .page_cross_o        (page_cross),
      .fe_cer_valid_o      (fe_cer_valid),
      .fe_cer_type_o       (fe_cer_type),
      .fe_cer_way_o        (fe_cer_way),
      .fe_cer_index_o      (fe_cer_index),
      .pmu_f2id_o          (pmu_f2id),
      .f1_ready_o          (pipe_f1_ready),
      .inflight_o          (pipe_inflight),
      .inflight_ftq_mask_o (pipe_ftq_mask),
      // F2/F3 级观测 + F3 精预测改道（见 pipe 的同名端口）
      .f2_valid_o          (fe_f2_valid_o),
      .f2_pc_o             (fe_f2_pc_o),
      .f2_hold_o           (fe_f2_hold_o),
      .f2_ftq_id_o         (fe_f2_ftq_id_o),
      .f3_valid_o          (fe_f3_valid),
      .f3_ftq_id_o         (fe_f3_ftq_id_o),
      .f3_meta_valid_o     (fe_f3_meta_valid_raw),
      .f3_redirect_valid_o (f3_redirect_valid),
      .f3_redirect_pc_o    (f3_redirect_pc),
      .f3_redirect_ftq_id_o    (fe_f3_redirect_ftq_id_o),
      .f3_redirect_ftq_valid_o (fe_f3_redirect_ftq_valid_o)
  );

  // =========================================================================
  // loop buffer 影子填充（D1 读侧，frontend.md §6）
  // =========================================================================
  // 契约：填充在 D1 **影子**进行（不阻塞译码），体只由"已确认连续、且以回边
  // 闭合"的指令序列构成。回边目标只有两个来源：BPU 的 taken 目标（预测）与
  // E1 重定向（纠正）。本实现按预测工作，靠 flush 解毒：
  //
  //   1) 锚点（cand）：BPU 报出 taken 时记下目标 PC，作为窗口起点候选。
  //      只认"目标"不认"分支 PC"：`bpu_pred_pc_i` 已经是 BPU 还原出的分支 PC
  //      （块号 + `o_f1_off`，见 openpif_f1_pred_sel），但 loop 体首只需要回边
  //      目标；分支 PC 已由 pc_gen 做组内/未越过判定（I-07）。
  //   2) 抓取（win）：D1 lane 的 pc == 锚点时开窗，逐 lane 抓；要求 pc 严格
  //      等于上一条的 pc+len（含 RVC），任何跳变都算"路径断裂"。
  //   3) 闭合：跳变唯一合法的情形是 pc 回到窗口起点，且上一 lane 是已预测
  //      taken 的合法分支（BRANCH/JAL，非 JALR）——这就是回边。此时本窗口
  //      即循环体，抄本写进 loopbuf 并 arm。
  //   4) 解毒：flush（redirect/trap/fence.i）当拍丢弃窗口（loopbuf 同拍
  //      invalidate）；路径断裂但未闭合的窗口拉 fill_abort 清掉 loopbuf 半填
  //      状态；arm 后只在 loopbuf 失效后才会重新抓取（armed 门控）。
  //
  // 资格（§6，本实现比 spec 更严）：
  //   - 体内无 CSR 写 / fence.i / sfence.vma / SYNC：预译码没有 fence/SYNC 位，
  //     故按 opcode 保守拒绝整个 0x73(SYSTEM) 与 0x0f(MISC-MEM)。
  //   - 体内无 JALR（含 C.JR/C.JALR）。
  //   - 回边唯一：8 uop/拍是**顺序**读出，体内多分支无法按序供数，故只允许
  //     闭合分支这一条；内层分支一律拒绝（比 spec 严，绝不送出错误 uop）。
  //   - 体长 1..128；溢出时 loopbuf 拒绝 arm 并置 overflow，窗口停止重试。
  //   - 命中把条目直接写 ibuf，因此 arm 之后必须等流水排空才启用命中（见下文
  //     `loop_hit_use/loop_clean_q`），否则 loop 的条目会越过更老的 pipe 组。
  // 窗口态（单拍版写在 g_fill_seq 内；流水版由 openpif_loop_fill_pipe 自带）
  logic                  fill_cand_valid_q;
  logic [VA_W-1:0]       fill_cand_target_q;

  logic                loop_fill_valid;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] loop_fill_pc;
  logic [LOOP_WR_PORTS-1:0][31:0]     loop_fill_inst;
  logic [LOOP_WR_PORTS-1:0][1:0]      loop_fill_len;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] loop_fill_next_pc;
  logic [LOOP_WR_PORTS-1:0]           loop_fill_is_branch;
  logic [2:0]                         loop_fill_cnt;
  logic                               loop_fill_last;
  logic [VA_W-1:0]                    loop_fill_base;
  logic                               loop_fill_abort;


  // 资格判定（单条指令）：用 D1 已带的预译码位 + opcode 补足 SYSTEM/MISC-MEM
  // （预译码只有 fence.i 一位，fence/SYNC/sfence/CBO 得靠 opcode 兜住）。
  /* verilator lint_off UNUSEDSIGNAL */  // 形参按字段切片使用
  function automatic logic loop_lane_legal(input logic [31:0] inst, input logic [5:0] pred);
    logic [6:0] opc;
    opc = inst[6:0];
    loop_lane_legal = !pred[4] && !pred[1] && !pred[0] &&   // is_jalr / is_csr / is_fence_i
                      (opc != 7'h0f) && (opc != 7'h73);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // loop 填充窗口（T-05/TS-23：前缀化改写，原串行实现留作等价参考 IMPL=0）
  // =========================================================================
  generate
  // 流水窗口的观测线（仅波形/调试；并进 observe_unused 以免被 lint 判未用）。
  // **声明必须在例化之前**：stock DC 按序解析会为未声明的连接建 1 bit 隐式网，
  // 随后报 `Width mismatch on port 'win_base_o'`（LINK-3/LINK-25，feR1/feR2 实测）。
  logic                  pipe_win_active;
  logic [VA_W-1:0]       pipe_win_base;
  logic [VA_W-1:0]       pipe_win_next;
  logic [7:0]            pipe_win_len;
  logic                  pipe_win_prev_br;

  if (FILL_STG <= 1) begin : g_fill_seq
    // ---- 交付态：单拍窗口（TS-27 已确证 fill 窗口必须单拍，这里保留为参考/回退）
    logic            fill_win_active_q;
    logic [VA_W-1:0] fill_win_base_q;    // 体首 = 回边目标
    logic [VA_W-1:0] fill_win_next_q;    // 下一条应出现的 PC
    logic [7:0]      fill_win_len_q;
    logic            fill_win_prev_br_q; // 上一 lane 是合法分支（回边候选）
    // 组合态（下拍值）
    logic            win_active_nxt;
    logic            win_prev_br_nxt;
    logic [VA_W-1:0] win_base_nxt;
    logic [VA_W-1:0] win_next_nxt;
    logic [7:0]      win_len_nxt;
    openpif_loop_fill_win #(.IMPL(1)) u_loop_fill_win (
        .ibuf_rd_valid_i     (ibuf_rd_valid),
        .ibuf_rd_pc_i        (ibuf_rd_pc),
        .ibuf_rd_inst_i      (ibuf_rd_inst),
        .ibuf_rd_len_i       (ibuf_rd_len),
        .ibuf_rd_pred_i      (ibuf_rd_pred),
        .ibuf_rd_ptaken_i    (ibuf_rd_ptaken),
        .ibuf_rd_exc_valid_i (ibuf_rd_exc_valid),
        .dec_ready_i         (dec_ready_i),
        .dec_acc_num_i       (dec_acc_num_i),
        .flush_all_i         (flush_all),
        .fill_win_active_q   (fill_win_active_q),
        .fill_win_base_q     (fill_win_base_q),
        .fill_win_next_q     (fill_win_next_q),
        .fill_win_len_q      (fill_win_len_q),
        .fill_win_prev_br_q  (fill_win_prev_br_q),
        .fill_cand_valid_q   (fill_cand_valid_q),
        .fill_cand_target_q  (fill_cand_target_q),
        .loop_armed_i        (loop_armed),
        .loop_overflow_i     (loop_overflow),
        .win_active_nxt      (win_active_nxt),
        .win_prev_br_nxt     (win_prev_br_nxt),
        .win_base_nxt        (win_base_nxt),
        .win_next_nxt        (win_next_nxt),
        .win_len_nxt         (win_len_nxt),
        .fill_valid_o        (loop_fill_valid),
        .fill_pc_o           (loop_fill_pc),
        .fill_inst_o         (loop_fill_inst),
        .fill_len_o          (loop_fill_len),
        .fill_next_pc_o      (loop_fill_next_pc),
        .fill_is_branch_o    (loop_fill_is_branch),
        .fill_cnt_o          (loop_fill_cnt),
        .fill_last_o         (loop_fill_last),
        .fill_base_o         (loop_fill_base),
        .fill_abort_o        (loop_fill_abort)
    );
    // 单拍窗口态寄存器（本分支私有）
    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) begin
        fill_win_active_q  <= 1'b0;
        fill_win_base_q    <= '0;
        fill_win_next_q    <= '0;
        fill_win_len_q     <= '0;
        fill_win_prev_br_q <= 1'b0;
      end else begin
        fill_win_active_q  <= win_active_nxt;
        fill_win_base_q    <= win_base_nxt;
        fill_win_next_q    <= win_next_nxt;
        fill_win_len_q     <= win_len_nxt;
        fill_win_prev_br_q <= win_prev_br_nxt;
      end
    end
  end else begin : g_fill_pipe
    // 时序化改动（2026-12-11）：mux 拆掉，lane 束恒经 `fif_*` 寄存器。此前
    // `FILL_IN_REG ? fif_* : ibuf_rd_*` 的两路在实测合成里走的是直连路（netlist.v
    // 无 fif_* 块），使 `stitch_pc_q` 锥一路穿过 ibuf 读口直达 fill A 级（15 级）。
    // ---- TIMING 档：fill 影子消费者的 lane 输入打一拍 ------------------------
    // 块级 0.4 ns 最差锥（`u_fetch_pipe/f3_pc_q → … → ibuf 写口/直通 →
    // u_loop_fill_pipe/b1_contig_st_q`）跨"ibuf 读口"这一结构边界。loop buffer
    // 填充是**影子消费者**：它只把 D1 已交付的 lane 抄一份，不影响 D1→rename
    // 交付流。故把这一支的 lane 束连同 `dec_ready/dec_acc_num` 同拍寄存：
    // 交付流（fe_dec_*）不动 ⇒ fe_stream_check 契约不受影响；fill 侧晚一拍看
    // 同一批 lane（lane 与消费计数始终锁步）。
    // flush：当拍记 `fif_kill_q`，下一拍以 valid=0 呈现迟到的 lane；fill 模块
    // 自身同拍已被 flush_all_i 清态，重定向前的一批不会抄进 loop buffer。
    logic                            fif_kill_q;
    logic [CORE_WIDTH-1:0]           fif_valid_q;
    logic [CORE_WIDTH-1:0][VA_W-1:0] fif_pc_q;
    logic [CORE_WIDTH-1:0][VA_W-1:0] fif_pc_arr_q;
    logic [CORE_WIDTH-1:0][7:0]      fif_ofs_q;
    logic                            fif_ofs_vld_q;
    logic [CORE_WIDTH-1:0][31:0]     fif_inst_q;
    logic [CORE_WIDTH-1:0][1:0]      fif_len_q;
    logic [CORE_WIDTH-1:0][5:0]      fif_pred_q;
    logic [CORE_WIDTH-1:0]           fif_ptaken_q;
    logic [CORE_WIDTH-1:0]           fif_exc_q;
    logic                            fif_rdy_q;
    logic [2:0]                      fif_acc_q;
    logic [CORE_WIDTH-1:0]           fif_valid_e;   // 本拍送给 fill 的 lane 使能
    logic                            fif_rdy_e;
    assign fif_valid_e = fif_valid_q & {CORE_WIDTH{~fif_kill_q}};
    assign fif_rdy_e   = fif_rdy_q & ~fif_kill_q;
    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) begin
        fif_kill_q    <= 1'b0;
        fif_valid_q   <= '0;
        fif_pc_q      <= '0;
        fif_pc_arr_q  <= '0;
        fif_ofs_q     <= '0;
        fif_ofs_vld_q <= 1'b0;
        fif_inst_q    <= '0;
        fif_len_q     <= '0;
        fif_pred_q    <= '0;
        fif_ptaken_q  <= '0;
        fif_exc_q     <= '0;
        fif_rdy_q     <= 1'b0;
        fif_acc_q     <= '0;
      end else begin
        fif_kill_q    <= flush_all;
        fif_valid_q   <= ibuf_rd_valid;
        fif_pc_q      <= ibuf_rd_pc;
        fif_pc_arr_q  <= ibuf_rd_pc_raw;
        fif_ofs_q     <= ibuf_rd_ofs;
        fif_ofs_vld_q <= ibuf_rd_byp;
        fif_inst_q    <= ibuf_rd_inst;
        fif_len_q     <= ibuf_rd_len;
        fif_pred_q    <= ibuf_rd_pred;
        fif_ptaken_q  <= ibuf_rd_ptaken;
        fif_exc_q     <= ibuf_rd_exc_valid;
        fif_rdy_q     <= dec_ready_i;
        fif_acc_q     <= dec_acc_num_i;
      end
    end

    // ---- 深度化：2/3/4 级流水（模块自带窗口态，与 lane 流同拍推进）
    openpif_loop_fill_pipe #(
        .STG      (FILL_STG),
        .MUTANT   (1'b0),          // 显式给值：空位会让 VCS 报 PCWM-W，且参数表变更时静默错绑
        .CORE_W   (CORE_WIDTH),
        .LOOP_WR  (LOOP_WR_PORTS)
    ) u_loop_fill_pipe (
        .clk_i               (clk_i),
        .rst_n_i             (rst_n_i),
        .ibuf_rd_valid_i     (fif_valid_e),
        .ibuf_rd_pc_i        (fif_pc_q),
        .ibuf_rd_pc_arr_i    (fif_pc_arr_q),
        .ibuf_rd_ofs_i       (fif_ofs_q),
        .ibuf_rd_ofs_vld_i   ((fif_ofs_vld_q & ~fif_kill_q)),
        .ibuf_rd_inst_i      (fif_inst_q),
        .ibuf_rd_len_i       (fif_len_q),
        .ibuf_rd_pred_i      (fif_pred_q),
        .ibuf_rd_ptaken_i    (fif_ptaken_q),
        .ibuf_rd_exc_valid_i (fif_exc_q),
        .dec_ready_i         (fif_rdy_e),
        .dec_acc_num_i       (fif_acc_q),
        .flush_all_i         (flush_all),
        .cand_valid_i        (fill_cand_valid_q),
        .cand_target_i       (fill_cand_target_q),
        .loop_armed_i        (loop_armed),
        .loop_overflow_i     (loop_overflow),
        .fill_valid_o        (loop_fill_valid),
        .fill_pc_o           (loop_fill_pc),
        .fill_inst_o         (loop_fill_inst),
        .fill_len_o          (loop_fill_len),
        .fill_next_pc_o      (loop_fill_next_pc),
        .fill_is_branch_o    (loop_fill_is_branch),
        .fill_cnt_o          (loop_fill_cnt),
        .fill_last_o         (loop_fill_last),
        .fill_base_o         (loop_fill_base),
        .fill_abort_o        (loop_fill_abort),
        .win_active_o        (pipe_win_active),
        .win_base_o          (pipe_win_base),
        .win_next_o          (pipe_win_next),
        .win_len_o           (pipe_win_len),
        .win_prev_br_o       (pipe_win_prev_br)
    );
  end
  endgenerate

  // 锚点寄存器（两种模式共用）：BPU 的 taken 目标（flush 后作废，避免用旧预测开窗）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      fill_cand_valid_q  <= 1'b0;
      fill_cand_target_q <= '0;
    end else if (flush_all) begin
      fill_cand_valid_q <= 1'b0;
    end else if (bpu_pred_valid_i && bpu_pred_taken_i) begin
      fill_cand_valid_q  <= 1'b1;
      fill_cand_target_q <= bpu_pred_target_i;
    end
  end

  // =========================================================================
  // openpif_loopbuf
  // =========================================================================
  // 失效口径按 spec §6：fence.i / trap / 调试进入才**整体**失效；E1 mispredict
  // 只走 redirect 口（目标 = 体首则读指针归零保持 armed，落体外才 disarm），
  // 否则每次循环分支误预测都会白白丢掉已填好的体。
  logic loop_invalidate;
  // 使 loop 体失效的**全部**来源：`fence.i`（自修改代码）、`trap`（进入调试/异常
  // 会丢弃一切）、以及**映射变更**（`fe_sfence_flush_i` = sfence.vma/satp 写）。
  // 映射变更必须在册：loop 体是"影子副本"，交付时不查 L1I/ITLB，映射一变旧副本
  // 就是错的。E1 mispredict **不**在册——它不改变映射，且 loopbuf 有自己的
  // redirect 口（目标=体首则保持武装），这是 frontend.md §6 的设计意图。
  assign loop_invalidate = fe_fence_i_flush_i | trap_redirect_valid_i |
                           fe_sfence_flush_i;

  // 命中拍的下一个 F1 PC：8 uop 窗口末项的后继 PC（体尾项的后继 PC 就是回边
  // 目标，填充时写入），因此体内推进与回边闭环共用一条线。
  always_comb begin
    loop_advance_pc = loop_backedge_pc;
    for (int i = 0; i < LOOP_RD_PORTS; i++) begin
      if (lp_valid[i]) loop_advance_pc = lp_next_pc[i];
    end
  end

  openpif_loopbuf u_loopbuf (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n_i),
      .fill_valid_i   (loop_fill_valid),
      .fill_pc_i      (loop_fill_pc),
      .fill_inst_i    (loop_fill_inst),
      .fill_len_i     (loop_fill_len),
      .fill_next_pc_i (loop_fill_next_pc),
      .fill_is_branch_i(loop_fill_is_branch),
      .fill_cnt_i     (loop_fill_cnt),
      .fill_last_i    (loop_fill_last),
      .fill_base_pc_i (loop_fill_base),
      .fill_abort_i   (loop_fill_abort),
      .lpe_en_i       (fe_mhint_lpe_i),
      .invalidate_i   (loop_invalidate),
      .redirect_valid_i(fe_redirect_valid_i),
      .redirect_pc_i  (fe_redirect_pc_i),
      .jump_valid_i   (bpu_pred_valid_i & bpu_pred_taken_i),
      .jump_pc_i      (bpu_pred_target_i),
      .fetch_pc_i     (f1_pc),
      .rd_advance_i   (loop_wr_fire),
      .hit_o          (loop_arm_hit),
      .hit_valid_o    (lp_valid),
      .hit_cnt_o      (lp_cnt),
      .hit_pc_o       (lp_pc),
      .hit_inst_o     (lp_inst),
      .hit_len_o      (lp_len),
      .hit_next_pc_o  (lp_next_pc),
      .hit_dec_o      (lp_dec),
      .hit_uopc_o     (lp_uopc),
      .hit_lastlane_o (lp_lastlane),
      .hit_last_o     (loop_last),
      .backedge_pc_o  (loop_backedge_pc),
      .armed_o        (loop_armed),
      .body_len_o     (loop_body_len),
      .body_base_pc_o (loop_body_base),
      .overflow_o     (loop_overflow)
  );

  // =========================================================================
  // ibuf 写口仲裁：pipe（老，优先）> loop（年轻）
  // =========================================================================
  logic [FETCH_INST-1:0]      ibuf_wr_exc_valid;
  logic [FETCH_INST-1:0][4:0] ibuf_wr_exc_cause;
  logic [FETCH_INST-1:0]      ibuf_wr_exc_p2;   // I-230
  logic [CORE_WIDTH-1:0]      ibuf_rd_exc_p2;   // I-230
  always_comb begin
    ibuf_wr_valid_d = pipe_wr_valid || loop_wr_fire;
    if (pipe_wr_reg_valid || !loop_armed) begin
      ibuf_wr_cnt_d = pipe_wr_cnt;
      ibuf_wr_pc_d = pipe_wr_pc;
      ibuf_wr_ofs_d = pipe_wr_ofs[CORE_WIDTH-1:0];
      ibuf_wr_inst_d = pipe_wr_inst;
      ibuf_wr_len_d = pipe_wr_len;
      ibuf_wr_uop_cnt_d = pipe_wr_uop_cnt;
      ibuf_wr_ftq_id_d = pipe_wr_ftq_id;
      ibuf_wr_pred_d = pipe_wr_pred;
      ibuf_wr_ptaken_d = pipe_wr_ptaken;
      ibuf_wr_ptarget_d = pipe_wr_ptarget;
      ibuf_wr_exc_valid_d = pipe_wr_exc_valid;
      ibuf_wr_exc_cause_d = pipe_wr_exc_cause;
      ibuf_wr_exc_p2_d = pipe_wr_exc_p2;
    end else begin
      // I-175：必须是**握手**（`loop_wr_fire`），不是"命中即有效"。
      // `loop_wr_fire` 里含 `!f1_hold`（FTQ 无 id 时不得落 ibuf，否则条目带的是
      // 未分配的 `f1_ftq_id`）、`!flush_all`（fence.i flush 拍不受理写）与
      // `!f1_redirect`（重定向/挂起当拍不与 pc_gen 抢 FTQ 回收，I-175②/FE-14）
      // 以及 `ibuf_wr_ready_any`。旧写法用 `loop_hit_use`
      // ⇒ `f1_hold` 拍也会被 ibuf 受理，而读指针（`rd_advance_i=loop_wr_fire`）
      // 不前进 ⇒ 同一批 uop 被重复写入、ftq_id 无效 ⇒ rename 一条都不收
      // （`dec_acc_num=0`）⇒ ibuf 停在 43/48 不再排空 ⇒ F1 冻在体首，永久死锁
      // （实测：LPE=1 时 400k 拍 retired 1.35M、tohost 不达）。
      // lp_cnt 是 4 bit（0..8）：曾经只取 lp_cnt[2:0]，8 项命中会变成 0（丢整拍）。
      ibuf_wr_cnt_d = lp_cnt;
      ibuf_wr_pc_d = '0;
      ibuf_wr_ofs_d = '0;
      ibuf_wr_inst_d = '0;
      ibuf_wr_len_d = '0;
      ibuf_wr_uop_cnt_d = '0;             // 仅有效 lane 占信用
      ibuf_wr_ftq_id_d = {FETCH_INST{f1_ftq_id}};
      ibuf_wr_pred_d = '0;
      ibuf_wr_ptaken_d = '0;
      ibuf_wr_ptarget_d = '0;
      ibuf_wr_exc_valid_d = '0;
      ibuf_wr_exc_cause_d = '0;
      ibuf_wr_exc_p2_d = '0;   // loop 体不含异常条目
      for (int i = 0; i < FETCH_INST; i++) begin
        if (i < LOOP_RD_PORTS && lp_valid[i]) begin
          ibuf_wr_pc_d[i] = lp_pc[i];
          if (i < CORE_WIDTH)
            ibuf_wr_ofs_d[i] = lp_pc[i][7:0] - lp_pc[0][7:0];
          ibuf_wr_inst_d[i] = lp_inst[i];
          ibuf_wr_len_d[i] = lp_len[i];
          // loop 影子寄存器（与 fill 同源，逐位等价）：免去阵列 inst 现算长锥。
          ibuf_wr_uop_cnt_d[i] = lp_uopc[i];
          ibuf_wr_pred_d[i] = lp_dec[i];
          // loop 体最后一个条目就是预测 taken 的回边分支：目标 = 体首。
          // "最后一条"由 loopbuf 的后缀 OR（`hit_lastlane_o`）直接给出，
          // 不再用 `i == lp_cnt-1`（popcount→比较，同在该锥上）。
          ibuf_wr_ptaken_d[i] = lp_dec[i][5] && lp_lastlane[i];
          ibuf_wr_ptarget_d[i] = ibuf_wr_ptaken_d[i] ? lp_next_pc[i] : '0;
        end
      end
    end
  end

  // 槽位握手（可选级）：IBUF_WR_STG=1 时 fetch_pipe→ibuf 之间多一拍组描述寄存器。
  // 默认 0 = 保持交付态同拍直写（单元/回归不变）；DC/性能 A/B 时用
  // `-DOPENPIF_CFG_IBUF_WR_STG_ON` 打开。
  // bypass 档也必须给出真实的 ibuf 写 ready（HEAD 语义）：fetch_pipe 的
  // `ibuf_wr_ready_i` 直连这里；给常量 1 会让 f4_ld 恒真 ⇒ ibuf 满时不再 stall。
  assign ibuf_wr_slot_ready = (IBUF_WR_STG == 1'b0) ? ibuf_wr_ready
                                                   : (!ibuf_wr_slot_v || ibuf_wr_ready);
  if (IBUF_WR_STG) begin : g_ibuf_wr_stg
    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) begin
        ibuf_wr_slot_v <= 1'b0;
        ibuf_wr_valid  <= '0;
        ibuf_wr_cnt    <= '0;
        ibuf_wr_pc     <= '0;
        ibuf_wr_ofs    <= '0;
        ibuf_wr_inst   <= '0;
        ibuf_wr_len    <= '0;
        ibuf_wr_uop_cnt<= '0;
        ibuf_wr_ftq_id <= '0;
        ibuf_wr_pred   <= '0;
        ibuf_wr_ptaken <= '0;
        ibuf_wr_ptarget<= '0;
        ibuf_wr_exc_valid <= '0;
        ibuf_wr_exc_cause <= '0;
        ibuf_wr_exc_p2    <= '0;
      end else if (flush_all) begin
        ibuf_wr_slot_v <= 1'b0;
        ibuf_wr_valid  <= '0;
      end else begin
        if (ibuf_wr_slot_ready) begin
          ibuf_wr_cnt    <= ibuf_wr_cnt_d;
          ibuf_wr_pc     <= ibuf_wr_pc_d;
          ibuf_wr_ofs    <= ibuf_wr_ofs_d;
          ibuf_wr_inst   <= ibuf_wr_inst_d;
          ibuf_wr_len    <= ibuf_wr_len_d;
          ibuf_wr_uop_cnt<= ibuf_wr_uop_cnt_d;
          ibuf_wr_ftq_id <= ibuf_wr_ftq_id_d;
          ibuf_wr_pred   <= ibuf_wr_pred_d;
          ibuf_wr_ptaken <= ibuf_wr_ptaken_d;
          ibuf_wr_ptarget<= ibuf_wr_ptarget_d;
          ibuf_wr_exc_valid <= ibuf_wr_exc_valid_d;
          ibuf_wr_exc_cause <= ibuf_wr_exc_cause_d;
          ibuf_wr_exc_p2    <= ibuf_wr_exc_p2_d;
        end
        if (ibuf_wr_valid_d && ibuf_wr_slot_ready) begin
          ibuf_wr_slot_v <= 1'b1;
          ibuf_wr_valid  <= ibuf_wr_valid_d;
        end else if (ibuf_wr_slot_v && ibuf_wr_ready) begin
          ibuf_wr_slot_v <= 1'b0;
          ibuf_wr_valid  <= '0;
        end
      end
    end
  end else begin : g_ibuf_wr_bypass
    assign ibuf_wr_slot_v = 1'b0;
    assign ibuf_wr_valid  = ibuf_wr_valid_d;
    assign ibuf_wr_cnt    = ibuf_wr_cnt_d;
    assign ibuf_wr_pc     = ibuf_wr_pc_d;
    assign ibuf_wr_ofs    = ibuf_wr_ofs_d;
    assign ibuf_wr_inst   = ibuf_wr_inst_d;
    assign ibuf_wr_len    = ibuf_wr_len_d;
    assign ibuf_wr_uop_cnt= ibuf_wr_uop_cnt_d;
    assign ibuf_wr_ftq_id = ibuf_wr_ftq_id_d;
    assign ibuf_wr_pred   = ibuf_wr_pred_d;
    assign ibuf_wr_ptaken = ibuf_wr_ptaken_d;
    assign ibuf_wr_ptarget= ibuf_wr_ptarget_d;
    assign ibuf_wr_exc_valid = ibuf_wr_exc_valid_d;
    assign ibuf_wr_exc_cause = ibuf_wr_exc_cause_d;
    assign ibuf_wr_exc_p2    = ibuf_wr_exc_p2_d;
  end

  openpif_ibuf u_ibuf (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .wr_valid_i         (ibuf_wr_valid),
      .wr_pc_i            (ibuf_wr_pc),
      .wr_inst_i          (ibuf_wr_inst),
      .wr_len_i           (ibuf_wr_len),
      .wr_uop_cnt_i       (ibuf_wr_uop_cnt),
      .wr_ftq_id_i        (ibuf_wr_ftq_id),
      .wr_pred_i          (ibuf_wr_pred),
      .wr_ptaken_i        (ibuf_wr_ptaken),
      .wr_ptarget_i       (ibuf_wr_ptarget),
      .wr_exc_valid_i     (ibuf_wr_exc_valid),
      .wr_exc_cause_i     (ibuf_wr_exc_cause),
      .wr_exc_p2_i        (ibuf_wr_exc_p2),
      .wr_cnt_i           (ibuf_wr_cnt),
      .wr_ready_o         (ibuf_wr_ready),
      .wr_ready_any_o     (ibuf_wr_ready_any),
      .rd_ready_i         (dec_ready_i),
      .rd_cnt_i           ({1'b0, dec_acc_num_i}),
      .rd_valid_o         (ibuf_rd_valid),
      .rd_pc_o            (ibuf_rd_pc),
      .rd_pc_raw_o        (ibuf_rd_pc_raw),
      .rd_byp_o           (ibuf_rd_byp),
      .rd_inst_o          (ibuf_rd_inst),
      .rd_len_o           (ibuf_rd_len),
      .rd_uop_cnt_o       (ibuf_rd_uop_cnt),
      .rd_ftq_id_o        (ibuf_rd_ftq_id),
      .rd_pred_o          (ibuf_rd_pred),
      .rd_ptaken_o        (ibuf_rd_ptaken),
      .rd_ptarget_o       (ibuf_rd_ptarget),
      .rd_exc_valid_o     (ibuf_rd_exc_valid),
      .rd_exc_cause_o     (ibuf_rd_exc_cause),
      .rd_exc_p2_o        (ibuf_rd_exc_p2),
      .rd_cnt_o           (ibuf_rd_cnt),
      .flush_all_i        (flush_all),
      .flush_ftq_valid_i  (1'b0),
      .flush_ftq_id_i     ('0),
      .entries_o          (ibuf_entries),
      .uop_credit_o       (ibuf_credit),
      .empty_o            (ibuf_empty),
      .ftq_mask_o         (ibuf_ftq_mask)
  );

  // 直通拍（ibuf 空 + 本拍写入）时读口呈现的就是写组的前 CORE_WIDTH lane ⇒ 偏移同源。
  assign ibuf_rd_ofs   = ibuf_wr_ofs;

  // =========================================================================
  // 输出连线
  // =========================================================================
  assign dec_valid_o   = ibuf_rd_valid;
  assign dec_pc_o      = ibuf_rd_pc;
  assign dec_inst_o    = ibuf_rd_inst;
  assign dec_len_o     = ibuf_rd_len;
  assign dec_uop_cnt_o = ibuf_rd_uop_cnt;
  assign dec_ftq_id_o  = ibuf_rd_ftq_id;
  assign dec_pred_o    = ibuf_rd_pred;
  assign dec_pred_taken_o  = ibuf_rd_ptaken;
  assign dec_pred_target_o = ibuf_rd_ptarget;
  assign dec_exc_valid_o = ibuf_rd_exc_valid;
  assign dec_exc_cause_o = ibuf_rd_exc_cause;
  assign dec_exc_p2_o    = ibuf_rd_exc_p2;

  assign loop_hit_o    = loop_hit_use;
  assign loop_valid_o  = lp_valid;
  assign loop_pc_o     = lp_pc;
  assign loop_inst_o   = lp_inst;
  assign loop_len_o    = lp_len;
  assign loop_next_pc_o= lp_next_pc;

  // loop 命中拍关闭 BTB/TAGE 访问（frontend.md §6）：不向 BPU 送取指索引流，
  // 也不受其预测影响；退出/失效后由 redirect 重新同步。
  assign fe_fetch_valid_o = f1_valid & ~flush_all & ~f1_hold & ~f1_loop_hit & ~loop_wait;
  assign fe_fetch_pc_o    = f1_pc;
  assign fe_fetch_stall_o = pipe_stall | (f1_loop_hit & ~loop_wr_fire) | f1_hold |
                            loop_wait;

  assign fe_cer_valid_o = fe_cer_valid;
  assign fe_cer_type_o  = fe_cer_type;
  assign fe_cer_way_o   = fe_cer_way;
  assign fe_cer_index_o = fe_cer_index;

  assign pmu_fe_f2id_o  = pmu_f2id;
  assign pmu_fe_stall_o = pipe_stall ? pipe_stall_code : 4'd0;

  // ---- BPU checkpoint 恢复（spec §2/§8）：重定向拍与 PC 同拍送出 -------------
  // trap/mret/sret 不携带 checkpoint，`br_id` 只在 E1 mispredict 有效。
  assign fe_bpu_redirect_o        = fe_redirect_valid_i | trap_redirect_valid_i;
  assign fe_bpu_redirect_br_id_o  = fe_redirect_valid_i ? fe_redirect_br_id_i
                                                       : {BR_ID_W{1'b0}};

  // ---- PMU 事件（frontend.md §11）------------------------------------------
  // 单拍单事件，按"稀有 → 常见"优先编码，各 id 与 §11 表一一对应：
  //   1=FE_ICACHE_MISS 2=FE_ITLB_MISS 3=FE_WAY_MISPRED 5=FE_LOOP_HIT
  //   6=FE_RVC_STITCH  7=FE_PAGE_CROSS 9=FE_REDIRECT
  // （0=FE_F2ID、4=FE_IBUF_FULL 已由 pmu_fe_f2id_o/pmu_fe_stall_o 单列。）
  logic       pmu_evt_valid;
  logic [3:0] pmu_evt_id;
  always_comb begin
    pmu_evt_valid = 1'b1;
    pmu_evt_id    = 4'd5;                       // 默认：loop 命中拍
    if (fe_redirect_valid_i)          pmu_evt_id = 4'd9;
    else if (itlb_miss)               pmu_evt_id = 4'd2;
    else if (icache_miss)             pmu_evt_id = 4'd1;
    else if (way_replay)              pmu_evt_id = 4'd3;
    else if (page_cross)              pmu_evt_id = 4'd7;
    else if (rvc_stitch)              pmu_evt_id = 4'd6;
    else if (!loop_hit_use)            pmu_evt_valid = 1'b0;
  end
  assign pmu_fe_evt_valid_o = pmu_evt_valid;
  assign pmu_fe_evt_id_o    = pmu_evt_id;

  // ---- 仅观测用的块内输出（无功能消费方）--------------------------------
  // 这些是"给 PMU/波形看"的量，不参与任何决策。此处保留命名线 + 单一聚合，
  // 且只收观测类信号；有功能语义的信号（br_id 恢复、路预测、loop 命中/溢出）
  // 都必须有真实消费方，不再混进聚合里（N-03 的根因）。
  /* verilator lint_off UNUSEDSIGNAL */
  logic observe_unused;
  assign observe_unused = ^{ibuf_entries, ibuf_credit, ibuf_empty, ibuf_rd_cnt,
                            loop_body_len, loop_body_base, loop_last,
                            pipe_win_active, pipe_win_base, pipe_win_next,
                            pipe_win_len, pipe_win_prev_br,
                            fe_mhint_iwpe_i, fe_mhint_ipld_i};
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 显式保留的接口输入（无消费方，逐条给出理由 -----------------------
  // 这里**不用** XOR/伪逻辑"消费"它们：那会让 lint 与读者都看不到真实依赖
  // （N-03 的原始问题）。每个保留项都必须有单独理由，新增消费方时删掉豁免。
  /* verilator lint_off UNUSEDSIGNAL */
  // bpu_f3_override_i: BPU 的"F3 与 F1 不同"逐块标记。F3 拍它拿**当拍** o_f1_*
  //   （下一组的 uBTB 输出）做比较，流水滞后/停顿时不指向本组，不能作为改道依据；
  //   fetch_pipe 用随组携带的 F1 预测自行比较（同源、逐组精确）。本信号保留给
  //   波形/PMU 与后续 BPU 内部改成"比较对象随流水寄存"后的直接消费。
  // fe_f3_valid: F3 级有组，仅观测（F3 重定向/快照回填分别有专用口）。
  logic unused_f3;
  assign unused_f3 = ^{bpu_f3_override_i, fe_f3_valid};
  /* verilator lint_on UNUSEDSIGNAL */
  // fe_mhint_iwpe_i: 手册 §7.2.2 的 L1I way 预测开关，消费方是 L1I 路选择/
  //   MSHR（尚未从 fetch_pipe 拆出）；`fe_mhint_lpe_i` 已在此消费（loop 使能）。
  // fe_mhint_ipld_i: 手册 §7.5.1 的预取深度开关，同上属 L1I/MSHR。
  // bpu_pred_br_id_i: 预测携带的 checkpoint 标签。前端无用；真正的消费方是
  //   `uop.br_id`（rename 校验 br_checkpoint，interface.md §5），需要 core_top
  //   把 F1 预测标签经 FTQ meta 带到 D1 —— 跨 block，登记为契约（见 N-03）。
  logic unused_if_reserved;
  assign unused_if_reserved = ^{bpu_pred_br_id_i};
  /* verilator lint_on UNUSEDSIGNAL */


`ifndef SYNTHESIS
  bit qydbg_ft;
  int qycyc_ft;   // 初值由 SV 隐式 0 给定（避免 initial + always_ff 双驱动）
  initial qydbg_ft = $test$plusargs("qy_debug");
  always_ff @(posedge clk_i) begin
    qycyc_ft <= qycyc_ft + 1;
    if (qydbg_ft && ((qycyc_ft % 200) == 0))
      $display("[QYFT %0d] wrv=%b wrr=%b flushall=%b dec_ready=%b decv=%h looparmed=%b invbusy=%b",
               qycyc_ft, ibuf_wr_valid, ibuf_wr_ready, flush_all, dec_ready_i, dec_valid_o,
               loop_armed, l1i_inval_busy);
  end
`endif

endmodule
