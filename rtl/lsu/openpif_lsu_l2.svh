// =============================================================================
// openpif_lsu_l2.svh — L2 端口仲裁与屏障/串行门
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：L2 端口三级仲裁（fill > 核心 nc > PTW probe）、PTW miss 回退、保守阻塞与 barrier done
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §15 §9
// @agent-caution 核心永远优先；bar_done 不得用 SQ 全空判据（会死锁，I-12）
// =============================================================================
  // =====================================================================
  // L2 端口仲裁：L1D fill > 核心 nc > PTW probe nc（核心永远优先，probe 可等待）
  //   id 划分（memory.md §15）：L1D fill = {L1I_ID_BASE + entry}（8..15，bit3=1），
  //   L1I = {L1I_ID_BASE}（8，bit3=1，走 L2 的 l1i 回显口），NC=1（bit3=0）、
  //   PTW=2（bit3=0）。L1D 侧按 **bit3** 认领 fill 响应（而非旧的恒 0 广播），
  //   使 L1D 的 16 项行级 id 不再压住 L1I 的 3 bit 空间。
  //   probe 的 NC 读走独立 id（2），因此响应可以按 id 唯一回投，不会与核心 nc 混淆。
  // =====================================================================
  assign l2_req_valid_o = l1d_l2_req_v | nc_l2_req_v | ptw_nc_l2_v;
  // PTW probe 的 miss 回退：PTE 页可缓存（`pma_ptw_mem_i`）时**必须**用 L2 的
  // 可缓存读（`L2_RD_FILL`）而不是 `u_ptw_nc` 自带的 `L2_OP_NC_LD` —— NC 旁路在
  // L2 里不碰数据阵列、直接单拍打总线，读不到"脏在 L2"的 PTE（详见 `u_ptw_nc`
  // 上方的"一致性地雷"）。Device/强序页保持 NC（该段的写本就不进 cache）。
  assign l2_req_type_o  = l1d_l2_req_v ? l1d_l2_req_type :
                          nc_l2_req_v  ? nc_l2_req_type  :
                          (ptw_cacheable_q ? 3'(L2_RD_FILL) : ptw_nc_l2_type);
  assign l2_req_pa_o    = l1d_l2_req_v ? l1d_l2_req_pa :
                          nc_l2_req_v  ? nc_l2_req_pa    : ptw_nc_l2_pa;
  assign l2_req_id_o    = l1d_l2_req_v ? l1d_l2_req_id :
                          nc_l2_req_v  ? nc_l2_req_id    : ptw_nc_l2_id;
  // 独占属性只属于核心 NC 通路（L1D fill / PTW probe 恒 0）
  assign l2_req_lock_o  = !l1d_l2_req_v && nc_l2_req_v ? nc_l2_req_lock : 1'b0;
  assign l1d_l2_req_r   = l2_req_ready_i && l1d_l2_req_v;
  assign nc_l2_req_r    = l2_req_ready_i && !l1d_l2_req_v && nc_l2_req_v;
  assign ptw_l2_req_r   = l2_req_ready_i && !l1d_l2_req_v && !nc_l2_req_v;
   //   L1D fill 认领：L1D 行级 id 取 4..15（4=保留 id 3 之后第一段空闲空间，
   //   见 openpif_l1d_l2i.svh 的 id 映射），故 `>= 4` 即 L1D 通道；0/1/2 是
   //   L1I/NC/PTW、3 是 posted 写回在同端口的保留 id。
   assign l1d_l2_rsp_v   = l2_rsp_valid_i && (l2_rsp_id_i >= 4'd4);
  assign nc_l2_rsp_v    = l2_rsp_valid_i && (l2_rsp_id_i == 4'h1);
  assign ptw_nc_l2_rsp_v= l2_rsp_valid_i && (l2_rsp_id_i == 4'h2);

  // =====================================================================
  // 保守阻塞 / nc 串行门 / 串行化 barrier
  // =====================================================================
  assign nc_any_pipe = (e1_vld[0] && op_e1[0].nc) || (e1_vld[1] && op_e1[1].nc) ||
                       (m1_vld[0] && op_m1[0].nc) || (m1_vld[1] && op_m1[1].nc);

  assign nc_gate = nc_any_pipe || nc_busy || ncwb_vld_q || ncld_pend_q || ncs_v_q ||
                   (sq_dr_v && !sq_dr_entry.fault && sq_dr_entry.nc);

  assign pipe_busy = (|e1_vld) | (|m1_vld);

  // 屏障静止判据（fence/fence.tso/fence.i/SYNC/CMO）：
  //   只要求**所有已退休的 store 都已写回存储**（`sq_dr_v` = SQ 里存在
  //   `valid && committed && !wb_ack` 的最老项），以及写口没有在途请求
  //   （`st_if_q`，含跨窗 store 的低半）。
  //   不能用 `sq_empty`（SQ 全空）：屏障指令本身是 ROB 头时，SQ 里必然可能还有
  //   **更年轻的未退休 store**——它们不能 drain（I-3 只有 committed 项才 drain），
  //   而要提交又必须先等屏障退休 ⇒ `sq_empty` 永远不成立。实测 m1_store_mix
  //   （cp_sb_fence 循环：`sb; fence`，前端跑到下几轮把年轻 `sb` 带进 SQ）：
  //   bar 状态停在 `sq_cnt=1 dr_v=0 lq_done=1 pipe=000 nc=0 mshr=0`，
  //   retired 冻结 1227，最后一个退休项就是那条 `sb`。
  //   ISA 语义只要求"屏障之前的访问可见"，更年轻的 store 不参与本次排空。
  //   `sq_empty_o` 导出同一判据给 ex_sys（`drain_ok_c` 与 `bar_done` 必须同源）。
  //   （声明已前置到 barrier 状态组：LQ 的屏障感知判据要用它，见 I-141。）
  assign sq_bar_ok = !sq_dr_v && !st_if_q;

  // 「屏障静止」的公共部分：更老 store 已写回 + 更老 load 已完成 + LSU 流水/
  //   nc 通道/保留项全空 + L1D 无在途 miss/fill。
  //   load 侧用 `lq_bar_ok`（屏障感知，I-141）而**不是** `lq_all_done`：后者要求
  //   所有有效项都完成，包含屏障**之后**的 load。那些 load 若在等"更年轻的 store
  //   写回"，而该 store 要等屏障退休才能 drain ⇒ 自环（MMU 例 0x80000742 的
  //   `fence` 夹在 nc 同址 `sd`/`ld` 之前实测 8K 拍挂死）。`lq_bar_ok` 只排除这类
  //   "目标未退休"的 store 等待（条件：屏障在途 && 已退休 store 已排空），等 L1D
  //   fill 的项照旧计入。安全性由"屏障只在 ROB 头完成"保证：那时更老的访问都已
  //   退休（更老的未完成 load 不存在）。
  logic bar_done_base;
  assign bar_done_base = bar_pending_q && sq_bar_ok && lq_bar_ok && !pipe_busy &&
                         !nc_busy && !ncwb_vld_q && !ncld_pend_q && !l1d_mshr_full;

  // fence.i：**先把 L1D 的全部脏行写回 L2 并排空**，否则 L1I 失效后的回填仍从 L2
  //   读到旧行（L1D 是 write-back，`sw` 只落脏行）。只在 fence 通道（`bar_fence_q`）
  //   上做：fence.i 与 fence.tso 共用该通道（core_top 现状），SYNC（普通 `fence`）
  //   通道语义与开销不变。clean 请求只在其它条件全部满足后拉起 ⇒ clean 期间没有
  //   store 会再制造脏行（新发射被 bar_pending 拦住，流水已空）。
  //   注意 clean 请求**不能**依赖 `!l1d_mshr_full`：clean 活动期间该信号为 1
  //   （`busy_mshr` 覆盖 clean 窗口），依赖它会自己把自己掐断（振荡）。
  //   只依赖"不会再有新脏行产生"的那几项；L1D 侧自己会等阵列静止再开始每一行。
  assign l1d_clean_req = bar_pending_q && bar_fence_q && sq_bar_ok && lq_bar_ok &&
                         !pipe_busy && !nc_busy && !ncwb_vld_q && !ncld_pend_q;

  assign bar_done = bar_done_base && (!bar_fence_q || l1d_clean_done) &&
                    (!bar_cmo_q || cmo_op_done);

  assign fence_done_o = bar_done && bar_fence_q;
  assign sync_done_o  = bar_done && bar_sync_q;
  assign cmo_done_o   = bar_done && bar_cmo_q;

  assign sq_empty_o      = sq_bar_ok;
  assign lsu_port_free_o = !sq_full &&
                           (lq_count < (LQ_W + 1)'(LQ_ENTRIES)) &&
                           (sq_count < (SQ_W + 1)'(SQ_ENTRIES));

  assign replay_valid_o = lq_rpl_v;
  assign replay_tag_o   = lq_rd_entry.rob_tag;
  assign blk_o          = lq_blk;

  assign evt_miss_o      = l1d_evt_miss | l1d_st_miss;
  assign evt_ld_miss_o   = l1d_evt_miss;
  assign evt_st_miss_o   = l1d_st_miss;
  assign evt_replay_o    = m1_rset[0] | m1_rset[1];
  assign evt_mshr_full_o = ld_rsp_full[0] | ld_rsp_full[1];
  // tag/data 校验错与 L2 响应错误/旁路错误共用一根错误脚（CSR 侧再区分来源）
  assign parity_err_o    = l1d_parity | l1d_rsp_err | nc_done_err;
  // I-582（B4′）：真实 L1D 错误的致命性/域直接透传（parity_err_o 仍是"有错"汇总）
  assign ecc_fatal_o     = l1d_ecc_fatal;
  assign ecc_ramid_o     = l1d_ecc_ramid;

