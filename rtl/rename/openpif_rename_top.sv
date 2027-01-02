// openpif_rename_top.sv — 重命名/分发/退休顶层：RAT + 双域 freelist + 6-lane rename/dispatch + ROB
//
// 结构
//   openpif_dispatch 先做**纯队列余量**的前缀仲裁（`plan_num_o`，只依赖 decode 字段与
//   ROB/IQ/LSQ 余量），`openpif_rename` 再用 freelist 余量把前缀裁到 `ren_num` 并驱动
//   RAT/freelist/checkpoint 的写使能。仲裁不依赖任何重命名结果，故无组合环。
//
// flush 仲裁（rename_dispatch.md §7）
//   优先级：trap/full（kind=10，来自 ROB `exc_commit` 或外部中断/CSR/SYNC）> mispredict
//   （kind=01，来自 E1 分支解析）。
//   kind=01：RAT 从 `br_id` 对应 checkpoint 恢复，freelist 头回滚，ROB 截断到 tag+1。
//   kind=10：RAT 从 am_rat 重建，freelist 用 `~mapped` 重建（48 拍），ROB 全截断，
//            checkpoint 全清。
//
// 本文件的空引脚都是纯观测口（empty/ck_free/wb_ready/rob_empty），不参与功能。
/* verilator lint_off PINCONNECTEMPTY */
//
// I-19 接收集合与前端弹出（blocker）
//   decode 是纯组合、无缓冲：前端每拍只呈现 ibuf 队首的 6 条，rename 因为队列
//   余量/freelist/checkpoint 只能接收它的**前缀**。因此每拍必须把"真正接收了
//   几条"告给 ibuf：整批弹出会静默丢弃未接收的尾 lane（BSS 回环回边 c.j 就这样
//   丢过），整批滞留则会让已接收的 lane 被重复重命名。
//   契约：`acc_num_o` = 本拍接收集合（`ren_valid_o`）的条数，且该集合恒为
//   `dec_valid_i` 的前缀（SIM 断言 ④）。ibuf 只弹出 acc_num_o 条，剩余条目
//   留在队首、下拍从 lane 0 重新呈现。
//   `dec_ready_o` = "本拍至少接收一条"（或本拍无有效 lane），不再是整批许可。

// @spec-ref spec/design/microarch/rename_dispatch.md §4/§6/§7
// @spec-ref spec/design/microarch/interface.md §3/§5

module openpif_rename_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
#(
    // S2/M4：完成 lane 数透传给 ROB（默认 8；向量执行面 9 = +VU 完成项）
    parameter int WB_N_P = 8
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // ---- decode ------------------------------------------------------------
    input  logic [CORE_WIDTH-1:0]                  dec_valid_i,
    input  openpif_types_pkg::uop_t [CORE_WIDTH-1:0] dec_uop_i,
    output logic                        dec_ready_o,
    // I-19：本拍真正被接收（会写进 ROB/IQ/RAT）的**前缀 lane 数**（0..6）。
    // 前端 ibuf 必须只弹出这么多条：未接收的 lane 留在队首，下拍从 lane 0 重新
    // 呈现。`dec_ready_o` 只表示"本拍至少接收了一条"（或本拍本来就没有有效
    // lane），不再当整批弹出许可用。
    output logic [NUM_W-1:0]            acc_num_o,
    // ---- 重命名结果（给 IQ；rob_tag 已回填）--------------------------------
    output logic [CORE_WIDTH-1:0]                  ren_valid_o,
    output openpif_types_pkg::uop_t [CORE_WIDTH-1:0] ren_uop_o,
    input  logic                        ren_ready_i,
    // ---- 队列余量 / LSU 分配 ----------------------------------------------
    input  logic [3:0][6:0]             iq_free_i,
    input  logic                        vec_iq_full_i,   // RVV_VEC_PORT=0 时恒 0
    input  logic [6:0]                  iq_mem_free_i,
    input  logic [7:0]                  lq_free_i,
    input  logic [7:0]                  sq_free_i,
    // SQ 空闲位图（SQ 项是否空闲）：dispatch 从它得出"最低空闲基址 + 组内连续槽"，
    // 与 `rtl/lsu/openpif_sq.sv` 一致（索引由本块给出，LSU 按号落位）
    input  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_free_vec_i,
`ifdef OPENPIF_CFG_TIMING
    // I-631（F1）：LSU drain 释放的 SQ 索引（程序序最老，1 条/拍）；由 LsuRework 连线
    input  logic                        sq_rel_vld_i,
    input  logic [openpif_params_pkg::SQ_W-1:0] sq_rel_idx_i,
`endif
    // LQ 空闲位图（LQ 项是否空闲）：dispatch 从它得出"最低空闲基址 + 组内连续槽"，
    // 与 `rtl/lsu/openpif_lq.sv` I-1 一致（索引由本块给出，LSU 按号落位）
    input  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_free_vec_i,
    // ---- I-576：LSU 每拍落位事件（idx + rob_tag）------------------------------
    //   预留的"接管"清除必须**按 (idx, tag) 匹配**：只有 LSU 落位的正是我预留的那个
    //   uop 才清。旧的 `!free_vec_i[i]`（以及 I-575 的"按索引 consume"）分不清属主
    //   ⇒ 别人的落位会清掉我的活预留 ⇒ 索引二次分配（同槽两属主，I-563b）。
    //   注：有效 tag 视图**直接引用** X-06-04 B 刀的 pending 写口寄存器（同一份，见
    //   `*_eff_tag_is`），不另建掩码。
    input  logic [1:0]                                lq_alloc_evt_i,
    input  logic [1:0][openpif_params_pkg::LQ_W-1:0]  lq_alloc_idx_i,
    input  logic [1:0][ROB_W-1:0]                     lq_alloc_tag_i,
    input  logic [1:0]                                sq_alloc_evt_i,
    input  logic [1:0][openpif_params_pkg::SQ_W-1:0]  sq_alloc_idx_i,
    input  logic [1:0][ROB_W-1:0]                     sq_alloc_tag_i,
    // ---- I-643：仍有在途完成（旧代）的 tag 位图；这些 tag 不得被复用 ---------
    input  logic [255:0]                              tag_block_i,
    output logic [CORE_WIDTH-1:0]                  lsu_load_o,
    output logic [CORE_WIDTH-1:0]                  lsu_store_o,
    output logic [CORE_WIDTH-1:0][6:0]             lsu_sq_idx_o,
    // ---- 写回（WB_N 条完成 lane = wb_arb 8 条 + 可选 VU lane）--------------
    input  logic [WB_N_P-1:0]                  wb_valid_i,
    input  logic [WB_N_P-1:0][7:0]             wb_tag_i,
    input  logic [WB_N_P-1:0][4:0]             wb_fflags_i,
    input  logic [WB_N_P-1:0]                  wb_exc_valid_i,
    input  logic [WB_N_P-1:0][4:0]             wb_exc_cause_i,
    input  logic [WB_N_P-1:0][38:0]            wb_exc_tval_i,
    input  logic [WB_N_P-1:0][63-VA_W:0]       wb_exc_tval_hi_i,   // I-206 P3：tval 高位
    input  logic [WB_N_P-1:0]                  wb_exc_epc_v_i,     // I-206 P3：epc 取 tval
    input  logic [WB_N_P-1:0]                  wb_ser_done_i,
    input  logic [WB_N_P-1:0]                  wb_csr_en_i,
    input  logic [WB_N_P-1:0][63:0]            wb_csr_wdata_i,
    // ---- PRF 写回通知（窄口，仅"本 lane 真的写 PRF"时 wb_*_wr_i=1）--------
    // 与 wb_valid_i/wb_tag_i（8 b ROB tag，给 ROB）独立：就绪记分板与 IQ 唤醒
    // 都必须用 9 b 物理号，ROB tag 与 src_preg 不是同一个编号空间。
    input  logic [WB_INT_PORTS-1:0]                wb_int_wr_i,
    input  logic [WB_INT_PORTS-1:0][8:0]           wb_int_preg_i,
    input  logic [WB_FP_PORTS-1:0]      wb_fp_wr_i,
    input  logic [WB_FP_PORTS-1:0][7:0]  wb_fp_preg_i,
    // 完成口可接收指示（ROB 侧侧表耗尽时拉低；结构上恒 1，见 openpif_rob 文件头）
    output logic                        wb_ready_o,
    // ---- 退休 --------------------------------------------------------------
    input  logic                        ret_ready_i,
    output logic [CORE_WIDTH-1:0]                  ret_valid_o,
    output openpif_types_pkg::rob_entry_t [CORE_WIDTH-1:0] ret_entry_o,
    output logic [CORE_WIDTH-1:0][2:0]             ret_free_en_o,
    output logic [CORE_WIDTH-1:0][2:0][8:0]        ret_free_preg_o,
    output logic [CORE_WIDTH-1:0]                  ret_store_commit_o,
    output logic                        ret_csr_req_o,
    output logic [11:0]                 ret_csr_addr_o,
    output logic [63:0]                 ret_csr_wdata_o,
    output logic [NUM_W-1:0]            ret_num_o,
    output logic                        instret_en_o,
    output logic                        retire_stall_o,
    // 中断 epc：本组提交后 ROB head 的 PC（core_top 接 retire.next_pc_i）
    input  logic [openpif_params_pkg::VA_W-1:0] empty_pc_i,     // ROB 空时的下一条 PC（pcgen 当前 PC）
    output logic [openpif_params_pkg::VA_W-1:0] ret_next_pc_o,
    // ---- 异常 / flush ------------------------------------------------------
    output logic                        exc_commit_o,
    output logic [LANE_W-1:0]            exc_lane_o,
    output logic [38:0]                 exc_pc_o,
    output logic [4:0]                  exc_cause_o,
    output logic [38:0]                 exc_tval_o,
    output logic [63-VA_W:0]            exc_tval_hi_o,
    output logic                        exc_epc_from_tval_o,
    input  logic                        br_resolve_valid_i,
    input  logic [BR_ID_W-1:0]          br_resolve_id_i,
    input  logic                        br_mispredict_i,
    // 分支**正确解析**（无 mispredict、无异常）时释放它的 checkpoint。
    // flush_ctrl 的 ren_br_resolve_valid 只覆盖 mispredict 分支；正确预测的分支
    // 若不在这里释放，4 条之后 `ck_valid` 恒满 → SEV_CKPT 永久 stall（BSS 回环
    // 里的 bgeu 就是第一个受害者）。E1 只有单个分支口（P3），故每拍至多一个。
    input  logic                        br_ok_rel_valid_i,
    input  logic [BR_ID_W-1:0]          br_ok_rel_id_i,
    input  logic [7:0]                  br_flush_tag_i,
    // 本次 flush 的 arch next-PC（与 `flush_valid_i` 同拍）= flush_ctrl 广播的
    // `redirect_pc`。ROB 用它当中断 epc（I-180，见 openpif_rob 文件头「中断 epc」
    // 第 0/3 档：在飞 mispredict 的截断点、以及 flush 清空 ROB 后的重取点）。
    input  logic [openpif_params_pkg::VA_W-1:0] flush_pc_i,
    input  logic                        flush_ext_valid_i,   // 中断/CSR/SYNC/调试：kind=10
    // ---- FTQ 取指组回收（每组全部 uop 离开 ROB 后归还 ftq_id）-------------
    // 每拍最多一个脉冲（FTQ 的 rel_valid_i/rel_id_i 是单口、且只接受 head id）；
    // 同拍多组全退休时其余组进内部 pending，后续拍按程序序依次发出。
    output logic                        ftq_rel_valid_o,
    output logic [FTQ_ID_W-1:0]         ftq_rel_id_o,
    output logic [7:0]                  ftq_rel_mask_o,      // 本拍"已全退休"组集合（观测/断言）
    // 1 = 该 ftq_id 的取指组已被 FTQ 作废，须丢弃其计数与待发脉冲：
    //   mispredict → [X, tail)（X=分支所属组 id，含 X 自身）；trap/fence.i → 8'hFF
    input  logic [7:0]                  ftq_kill_mask_i,
    // FTQ 窗口最老组（= FTQ head_q）：归还必须按此顺序逐组发出，
    // 否则 FTQ 丢弃乱序脉冲，rename 的环形扫描会在同一 id 上反复重发而卡死。
    input  logic [FTQ_ID_W-1:0]         ftq_head_i,
    // FTQ 窗口内的组数（= FTQ 的 `count_o`）。`ftq_head_i` + `ftq_count_i` 给出
    // **寄存**的窗口 `[head, head+count)`：I-58 的精确 kill 只允许改写窗口内组的
    // 计数/seen，本拍新分配（tail，还没进窗口寄存器）与已离开窗口的 id 一律不动。
    input  logic [openpif_params_pkg::FTQ_CNT_W-1:0] ftq_count_i,
    // ---- I-184 候选 1：**exec 拍**的 mispredict 截断信息（flush_tag 还没走广播）--
    //   exec（T）当拍分支已解析，core_top 手上就有分支 `rob_tag`；提前一拍把这个
    //   tag 送进来，本模块就能用**同一套** `flush_tag` 数学算出"截断后存活 uop 数为
    //   0 的最老组"，让 FTQ 在 T 拍就按 id 回收（不必等 T+1 的前端广播）。
    input  logic                        exec_squash_valid_i,
    input  logic [7:0]                  exec_squash_tag_i,
    //   `[ftq_squash_from_o, tail)`：本次截断后**没有任何存活 uop** 的组 —— 按构造
    //   可以安全回收（不会出现"组还有在飞 uop 就离开窗口"）。core_top 直接拿它当
    //   FTQ 的按 id 作废点；本拍没有可回收组时为 0。
    output logic                        ftq_squash_valid_o,
    output logic [FTQ_ID_W-1:0]         ftq_squash_from_o,
    // ---- I-184：F3 取指改道的按 id 作废安全门 ------------------------------
    //   F3 改道只该作废**还没派发任何 uop** 的组（`!seen && !tag_vld && cnt==0`）。
    //   3 bit id 在窗口里绕回后，F3 手里那个 id 可能指向已经派发过的老组 —— 此时
    //   按 id 作废会把在飞 uop 的账目清零（`sum(cnt)` 永久少记），而这条路径没有
    //   squash，I-184 的截断断言看不到它。core_top 读 `ftq_f3_kill_safe_o`：
    //   F3 的后缀里有任一存活组就**不作废**（只是延后回收，功能不受影响）。
    input  logic                        ftq_f3_kill_valid_i,
    input  logic [FTQ_ID_W-1:0]         ftq_f3_kill_id_i,
    output logic                        ftq_f3_kill_safe_o,
    // ---- 前端在飞组掩码（按 FTQ 窗口槽位）------------------------------------
    //   I-CMP-CJPEG v2：`seen && idle_ok` 的尾部收口需要「本组再也不会进 uop」，
    //   而 uop 可能还压在 F2/F3（icache miss 等行数据）、拼接寄存器、fetch→ibuf
    //   的写路或 ibuf 队列里 —— 组被提前归还后它们会以窗口外 id 派发，同 id 复用
    //   时的代清零会把在飞计数丢掉（FTQ ledger 断言）。
    //   旧实现用全局「前端彻底排空」当前提：任何在飞组（哪怕全是更年轻的组）都会
    //   推迟 head 归还 ⇒ 窗口满时 `alloc_ready=0` → `f1_hold`（asm10 实测 +5,799
    //   拍）。掩码把判据收窄到 **head 组自己**：仅该槽位仍有 uop 时阻塞归还。
    //   槽位 = id 的低 FTQ_DEPTH_W 位（epoch 位不入掩码；旧代残留只会让掩码多
    //   置一位 ⇒ 保守延后，不会漏）。
    input  logic [FTQ_ENTRIES-1:0]      fe_inflight_mask_i,
    // ---- 观测 --------------------------------------------------------------
    output logic [8:0]                  rob_count_o,
    output logic                        rob_full_o,
    output logic [RAT_CHECKPOINTS-1:0]  ck_valid_o,
    output logic [8:0]                  fl_int_count_o,
    output logic [8:0]                  fl_fp_count_o,
    output logic [2:0]                  stall_cause_o,
    output logic [NUM_W-1:0]            ren_num_o,
    output logic                        init_busy_o,
    output logic                        rebuild_busy_o,
    output logic [8:0]                  rob_head_ext_o,
    output logic [8:0]                  rob_tail_ext_o,
    // S2/M4：最老未完成串行项（vu_exec 的向量发射门）
    output logic                        ser_pend_valid_o,
    output logic [7:0]                  ser_pend_tag_o
);


  // =====================================================================
  // flush 仲裁
  // =====================================================================
  logic        flush_valid, flush_mispredict;
  logic [1:0]  flush_kind;
  logic [7:0]  flush_tag;

  assign flush_valid      = (br_resolve_valid_i && br_mispredict_i) || flush_ext_valid_i || exc_commit_o;
  assign flush_mispredict = br_resolve_valid_i && br_mispredict_i && !flush_ext_valid_i && !exc_commit_o;
  assign flush_kind       = flush_mispredict ? 2'b01 : 2'b10;
  assign flush_tag        = br_flush_tag_i;

  // kind=10（异常/中断/CSR/SYNC）：清 checkpoint 与 RAT/freelist 重建。
  // 重建必须**晚一拍**：全截断拍 ROB 会同时提交 0..i-1 条（`commit_n>0`），这些提交的
  // am_rat 写在该拍时钟沿才生效；同拍读 am_rat 重建会把它们漏掉（重命名随即用回
  // 已释放的旧 preg）。故用 flush_full_fire 清 checkpoint、flush_full_q 触发重建，
  // 并在多等的一拍里挡住 accept。
  logic flush_full_fire, flush_full_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) flush_full_q <= 1'b0;
    else        flush_full_q <= flush_full_fire;
  end
  assign flush_full_fire = flush_valid && !flush_mispredict;

  // 接受本组（重命名写使能门控）：flush 拍与随后的重建启动拍都不接受
  logic accept;
  // I-51：ROB 派发窗口上限 128 条在飞（tag 只有 8 位，所有冲刷/写回门控都用
  // `$signed(a-b)` 年龄比较，在飞 ≥128 时同一差值既可能是更年轻也可能是更老
  // ⇒ 出现"写回被 flush 误杀但 uop 未被真正移除"的永久不完成项）。ROB 的
  // `rob_full_o` 原本只进 unused_bits、没人消费，这里直接用 ROB 占用把它接上。
  logic rob_win_ok;
  assign rob_win_ok = (rob_count_o <= 9'(ROB_INFLIGHT_MAX - CORE_WIDTH));
  assign accept = ren_ready_i && !flush_valid && !flush_full_q && rob_win_ok;

  // =====================================================================
  // dispatch（先算前缀），rename（再按 freelist 裁剪）
  // =====================================================================
  logic [NUM_W-1:0]       plan_num;
  logic [CORE_WIDTH-1:0]  plan_mask;
  logic [CORE_WIDTH-1:0][7:0] rob_tail_plus;   // ROB 侧寄存的「tail + lane」
  logic [CORE_WIDTH-1:0]             disp_valid;
  // I-CMO-ORDER：CMO/fence.i/fence.tso 全串行化门（实现见 reservation 段之前）
  logic                              ser_stall;
  logic                              ser_blk_q;
  logic [7:0]                        ser_blk_tag_q;
  logic [CORE_WIDTH-1:0]             ser_disp_v;
  logic [7:0]                        ser_disp_tag;
  logic                              ser_ret_v;
  rob_word_t [CORE_WIDTH-1:0]        rob_entry;
  uop_t [CORE_WIDTH-1:0]             iq_uop;
  logic [CORE_WIDTH-1:0]             iq_valid;
  logic [CORE_WIDTH-1:0][6:0]        sq_idx_v;
  logic [CORE_WIDTH-1:0][6:0]        lq_idx_v;
  // LSQ 索引预留（1 = 已分配给某条已派发、但 LSU 尚未接管的 load/store）
  logic [openpif_params_pkg::LQ_ENTRIES-1:0]      lq_rsv_q, lq_rsv_set, lq_rsv_clr;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0]      sq_rsv_q, sq_rsv_set, sq_rsv_clr;
  // dispatch 直出的预留置位 one-hot（见 `u_disp` 的 `lq_rsv_oh_o`/`sq_rsv_oh_o`）：
  //   旧链路是「idx → 本模块的 128/96 位译码」，现在由位图侧同源的 `rank==k` 直出，
  //   省掉译码级与 idx 的大扇出缓冲（400 ps 的 `lq_rsv_q → lq_rsv_q` 锥）。
  logic [openpif_params_pkg::LQ_ENTRIES-1:0]      lq_rsv_oh_w;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0]      sq_rsv_oh_w;
  logic [openpif_params_pkg::LQ_ENTRIES-1:0][7:0] lq_rsv_tag_q;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0][7:0] sq_rsv_tag_q;
  // X-06-04 B 刀：`*_rsv_tag_q` 的**写口打一拍**（位图 `*_rsv_q` 仍同拍写，它是 dispatch
  // 的可用性判据，打拍会二次分配）。tag 只被 `rsv_flushed()` 用来判"预留的 uop 是否被
  // 冲刷"，与数据通路（store→load 转发 / LQ·SQ 项 / retire 释放）无关 ⇒ 可延迟一拍。
  // 代价与正确性代价见下面 clear 段的注释（需要一个"刚 set 的项在 tag 落地前不许清"的屏蔽）。
  // 掩码（组合）："上一拍刚 set 的项" = 本拍 lane 捕获（`*_tagv_q`/`*_tagi_q`）的解码。
  // 不用寄存器：寄存一拍会变成"上一拍的上一拍"，正好错开一拍（那正是 K8 抓到的形态）。
  // I-576 的"有效 tag 视图"**复用这同一份掩码**（`!*_rsv_mask[i]` ⇒ `*_rsv_tag_q[i]` 才是
  // 本代 tag），不另建第二套判据。
  logic [openpif_params_pkg::LQ_ENTRIES-1:0]      lq_rsv_mask;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0]      sq_rsv_mask;
  logic [CORE_WIDTH-1:0]      lq_tagv_q, sq_tagv_q;         // 上一拍要写的 lane
  logic [CORE_WIDTH-1:0][6:0] lq_tagi_q, sq_tagi_q;         // 上一拍的目标索引
  logic [CORE_WIDTH-1:0][7:0] lq_tagt_q, sq_tagt_q;         // 上一拍的 rob_tag
  // 延迟一拍的 flush 视图：给"tag 还没落地的那个拍"补一次判据
  logic                       flush_d_v, flush_d_misp;
  logic [7:0]                 flush_d_tag;
  logic [CORE_WIDTH-1:0]             lsu_load, lsu_store;
  uop_t [CORE_WIDTH-1:0]             ren_uop_pre;

  logic [CORE_WIDTH-1:0]             ren_valid_pre;
  logic [CORE_WIDTH-1:0][1:0][4:0]   src_int_arch;
  logic [CORE_WIDTH-1:0][2:0][4:0]   src_fp_arch;
  logic [CORE_WIDTH-1:0][1:0][8:0]   src_int_preg;
  logic [CORE_WIDTH-1:0][2:0][8:0]   src_fp_preg;
  logic [CORE_WIDTH-1:0][2:0][8:0]   src_preg_sel;
  // Fix A：openpif_rename 输出的旁路命中位（src_ready/src_ld 消费者侧修正用）
  logic [CORE_WIDTH-1:0][2:0]        src_bp_int, src_bp_fp, src_bp_int2, src_bp_int_valid;
  // 旁路生产者类型（命中者是 load 时 = is_load）：`src_ld` 用它取代"选中 preg 与
  // 更老 lane 的 dst_preg 做 9 bit 等价比较"那条串在旁路链之后的锥。
  logic [CORE_WIDTH-1:0][2:0]        src_bp_ld;
  logic [CORE_WIDTH-1:0][2:0]        src_fp_sel;
  logic [CORE_WIDTH-1:0][2:0][8:0]   old_preg, dst_preg;
  logic [CORE_WIDTH-1:0][2:0]        lane_dst_is_fp;
  logic [CORE_WIDTH-1:0]             dst_int_en, dst_fp_en, alloc_int, alloc_fp;
  logic [CORE_WIDTH-1:0][4:0]        dst_int_arch, dst_fp_arch;
  logic [CORE_WIDTH-1:0][8:0]        dst_int_preg, dst_fp_preg;
  logic [CORE_WIDTH-1:0][BR_ID_W-1:0] br_id;
  logic                   ck_alloc_en;
  logic [BR_ID_W-1:0]     ck_alloc_id;
  logic [CORE_WIDTH-1:0]             ck_alloc_mask;
  logic [NUM_W-1:0]       ck_alloc_int_num, ck_alloc_fp_num;
  logic [RAT_CHECKPOINTS-1:0] ck_valid;
  logic [BR_ID_W-1:0]     ck_free_id;
  // "本拍释放后"的 ck_valid 视图（同拍复用）：声明在此因为 u_rename 先用到它。
  logic [RAT_CHECKPOINTS-1:0] ck_valid_alloc_view;
  logic [31:0][8:0]       am_int_map, am_fp_map;
  logic [31:0][8:0]       rat_int_all, rat_fp_all;

  logic [CORE_WIDTH-1:0][8:0]        fl_int_alloc, fl_fp_alloc;
  logic [8:0]             fl_int_count, fl_fp_count;
  logic [9:0]             fl_int_head, fl_int_head_rst;
  logic [8:0]             fl_fp_head, fl_fp_head_rst;
  logic                   fl_restore, fl_fp_init_busy, fl_int_init_busy;
  logic                   fl_int_rb_busy, fl_fp_rb_busy;
  logic [287:0]           fl_int_free_vec;
  logic [159:0]           fl_fp_free_vec;
  logic                   rat_init_busy, rat_rb_busy;

  assign init_busy_o    = rat_init_busy | fl_int_init_busy | fl_fp_init_busy;
  assign rebuild_busy_o = rat_rb_busy | fl_int_rb_busy | fl_fp_rb_busy;
  assign fl_int_count_o = fl_int_count;
  assign fl_fp_count_o  = fl_fp_count;
  assign ck_valid_o     = ck_valid;

  // =====================================================================
  // 物理寄存器就绪记分板（PRF ready bitmap）
  //
  // 语义：bit=1 ⇔ 该 preg 的当前值已经（或本拍即将）可见，消费者可直接发射。
  //   复位全 1：复位后没有任何在飞生产者，所有物reg的初值都视为可见（架构
  //     寄存器 x0..x31/f0..f31 的初始映射即为 preg 0..31）。
  //   派发（真正分配 dst 的那拍）清 dst_preg 的位：新 preg 的内容要等生产者
  //     写回。注意组内旁路复用的 preg 会被两个 lane 各清一次，结果相同。
  //   写回（wb_arb 真正写 PRF 的窄口）置位。
  //   清优先于置：同一拍对同一 preg 的"重新分配"必须赢过"旧写回"。
  //   preg 0（x0/f0）无生产者，恒就绪。
  //
  // src_ready 用 `bitmap | 本拍写回`（int_rdy_eff/fp_rdy_eff）：生产者早于
  // 消费者派发时必须"一进 IQ 就 ready"。若生产者恰在消费者派发同拍写回，
  // IQ 的 dispatch 写口会覆盖同拍唤醒广播，故这一拍的写回也必须直接折进
  // src_ready，否则该消费者永远等不到唤醒（广播已过）。
  // =====================================================================
  localparam int PRF_INT_N = openpif_params_pkg::PRF_INT_ENTRIES;
  localparam int PRF_FP_N  = openpif_params_pkg::PRF_FP_ENTRIES;

  // I-110：int 侧 12 个写口 —— 0..5 = 各退休 lane 的主目的，6..11 = 第二目的
  // （`th.ldd` 的 rd2）。ROB 已按"最年轻的同架构写者"抑制，这里只做搬运。
  logic [2*CORE_WIDTH-1:0]     am_int_en;
  logic [2*CORE_WIDTH-1:0][4:0] am_int_arch;
  logic [2*CORE_WIDTH-1:0][8:0] am_int_preg;
  // 第二整数目的的分配通路（rename → freelist/RAT/dispatch）。
  logic [CORE_WIDTH-1:0]      alloc_int2;
  logic [CORE_WIDTH-1:0][4:0] dst_int2_arch;
  logic [CORE_WIDTH-1:0][8:0] dst_int2_preg;

  logic [PRF_INT_N-1:0] int_rdy_q, int_rdy_set, int_rdy_clr, int_rdy_eff;
  logic [PRF_FP_N-1:0]  fp_rdy_q,  fp_rdy_set,  fp_rdy_clr,  fp_rdy_eff;
  // 2026-12-11（logic-level）：消费者侧 src_ready 的宽表读改用「登记值 | 本拍写回」
  // 的**不清位**版本。理由：被读的索引是**更老**生产者（fresh-bypass 那一支已在
  // 消费者块里直接给 0，见 Fix A），而 `int_rdy_clr/fp_rdy_clr` 只清**本拍刚分配**
  // 的 preg —— 二者不可能相同（freelist 保证在飞 preg 唯一）。因此
  //   `int_rdy_eff[P] == int_rdy_nc[P]`  对消费者读到的每个 P 成立，
  // 而读锥上少了一整片 288 bit 的清位译码（清位项只留在 `*_rdy_q` 的 D 端）。
  logic [PRF_INT_N-1:0] int_rdy_nc;
  logic [PRF_FP_N-1:0]  fp_rdy_nc;

  // 生产者类型位图（PMU load-use）：preg P 的当前在飞生产者是 load ⇒ bit P=1。
  //   派发写 is_load，写回/释放不动；只覆盖 int 域。
  logic [PRF_INT_N-1:0] int_ld_q, int_ld_eff;

  always_comb begin
    int_rdy_set = '0;
    fp_rdy_set  = '0;
    for (int w = 0; w < WB_INT_PORTS; w++)
      if (wb_int_wr_i[w]) int_rdy_set[wb_int_preg_i[w]] = 1'b1;
    for (int w = 0; w < WB_FP_PORTS; w++)
      if (wb_fp_wr_i[w]) fp_rdy_set[wb_fp_preg_i[w]] = 1'b1;

    int_rdy_clr = '0;
    fp_rdy_clr  = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (accept && dst_int_en[l]) int_rdy_clr[dst_preg[l][0]]      = 1'b1;
      // I-110：第二目的也是本拍新分配的生产者 ⇒ 同样清就绪位（否则消费者可能
      // 看到旧值就绪位 = 1 而提前发射，读到还没写回的 preg2）。
      if (accept && alloc_int2[l])  int_rdy_clr[dst_preg[l][1]]     = 1'b1;
      if (accept && dst_fp_en[l])  fp_rdy_clr[dst_preg[l][0][7:0]] = 1'b1;
    end

    int_rdy_nc     = int_rdy_q | int_rdy_set;
    fp_rdy_nc      = fp_rdy_q  | fp_rdy_set;
    int_rdy_eff    = int_rdy_nc & ~int_rdy_clr;
    fp_rdy_eff     = fp_rdy_nc  & ~fp_rdy_clr;
    int_rdy_eff[0] = 1'b1;
    fp_rdy_eff[0]  = 1'b1;
    int_rdy_nc[0]  = 1'b1;
    fp_rdy_nc[0]   = 1'b1;
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      int_rdy_q <= '1;
      fp_rdy_q  <= '1;
    end else begin
      // 单一表达式（与消费者侧的 `*_rdy_nc` 同源，见其声明处）：`*_rdy_eff` 已是
      // 「登记值 | 本拍写回」再清位、且 preg0 恒 1，逐位等于旧写法。
      int_rdy_q <= int_rdy_eff;
      fp_rdy_q  <= fp_rdy_eff;
    end
  end

  // 生产者类型位图：本拍分配（accept && dst_int_en）在组合上覆盖同拍旧值，
  // 使"同拍旧生产者写回 + 新生产者重新分配"时消费者看到的是新生产者的类型
  // （与 int_rdy_eff 的"清优先"一致）。
  always_comb begin
    automatic logic [CORE_WIDTH-1:0][PRF_INT_N-1:0] h0, h2, clr_l, set_l;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      h0[l] = '0; h2[l] = '0;
      if (accept && dst_int_en[l]) h0[l][dst_preg[l][0]] = 1'b1;
      if (accept && alloc_int2[l]) h2[l][dst_preg[l][1]] = 1'b1;
      clr_l[l] = h0[l] | h2[l];
      set_l[l] = dec_uop_i[l].is_load ? clr_l[l] : '0;
    end
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0][PRF_INT_N-1:0] pc, ps;
      pc = clr_l; ps = set_l;
      for (int l = 0; l < CORE_WIDTH; l++) if (l >= st) begin
        clr_l[l] = pc[l] | pc[l-st];
        set_l[l] = ps[l] | ps[l-st];
      end
    end
    int_ld_eff = (int_ld_q & ~clr_l[CORE_WIDTH-1]) | set_l[CORE_WIDTH-1];
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) int_ld_q <= '0;
    else        int_ld_q <= int_ld_eff;
  end

`ifndef SYNTHESIS
  // ---- 记分板不变量（SIM）------------------------------------------------
  // 观测点是 posedge 的 pre-edge 值：`*_rdy_q` 在 T 时刻 = 边沿 T-1 更新后的
  // 状态，与"上一拍"的 set/clr 一一对应，故直接比较即可，无需 $past。
  logic [PRF_INT_N-1:0] int_rdy_set_q, int_rdy_clr_q;
  logic [PRF_FP_N-1:0]  fp_rdy_set_q,  fp_rdy_clr_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      int_rdy_set_q <= '0;
      int_rdy_clr_q <= '0;
      fp_rdy_set_q  <= '0;
      fp_rdy_clr_q  <= '0;
    end else begin
      int_rdy_set_q <= int_rdy_set;
      int_rdy_clr_q <= int_rdy_clr;
      fp_rdy_set_q  <= fp_rdy_set;
      fp_rdy_clr_q  <= fp_rdy_clr;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      // ① 派发清位后（次拍观测）该 preg 必须仍未就绪 —— 目的值只能由写回置位
      for (int p = 1; p < PRF_INT_N; p++)
        if (int_rdy_clr_q[p])
          assert (!int_rdy_q[p])
            else $error("rename: int preg %0d ready right after dispatch", p);
      for (int p = 1; p < PRF_FP_N; p++)
        if (fp_rdy_clr_q[p])
          assert (!fp_rdy_q[p])
            else $error("rename: fp preg %0d ready right after dispatch", p);
      // ② 写回（未被同拍重新分配覆盖）必须把就绪位置 1
      for (int p = 0; p < PRF_INT_N; p++)
        if (int_rdy_set_q[p] && !int_rdy_clr_q[p])
          assert (int_rdy_q[p])
            else $error("rename: int preg %0d not ready after writeback", p);
      for (int p = 0; p < PRF_FP_N; p++)
        if (fp_rdy_set_q[p] && !fp_rdy_clr_q[p])
          assert (fp_rdy_q[p])
            else $error("rename: fp preg %0d not ready after writeback", p);
      // ③ 派发出去的 uop 不得携带 X（否则 IQ 永远等不到匹配的唤醒）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ren_valid_pre[l] && accept) begin
          assert (!$isunknown({ren_uop_pre[l].src_ready,
                               ren_uop_pre[l].src_preg[1],
                               ren_uop_pre[l].src_preg[0]}))
            else $error("rename: lane %0d src_ready/src_preg contains X", l);
          assert (!$isunknown(ren_uop_pre[l].dst_preg[0]))
            else $error("rename: lane %0d dst_preg contains X", l);
        end
      end
    end
  end

  // ---- I-19：接收集合必须是 "dec 有效前缀" 的前缀 ------------------------
  // ibuf 只按 acc_num_o 弹出，若接收集合中间出现空洞（accept 了 lane2 却拒绝
  // lane1），被拒的 lane1 会被留在队首而 lane2 已被消费 → 指令丢失/重复执行。
  // 这里把契约钉死在仿真里：接受 ⇒ 本 lane 有效；接受 ⇒ 所有更老 lane 也接受。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ren_valid_o[l]) begin
          assert (dec_valid_i[l])
            else $error("rename: lane %0d accepted but dec_valid=0 (non-prefix accept)", l);
          if (l != 0)
            assert (ren_valid_o[l-1])
              else $error("rename: lane %0d accepted while older lane %0d rejected",
                          l, l-1);
        end
        if (dec_valid_i[l])
          assert (!(ren_valid_o[l] == 1'b1 && accept == 1'b0))
            else $error("rename: lane %0d accepted while accept=0", l);
      end
      assert (dec_ready_o == (accept && ((acc_num_o != '0) || (dec_valid_i == '0))))
        else $error("rename: dec_ready_o inconsistent with acc_num_o");
      // ⑤ 被接收的分支必须有 checkpoint：`br_id` 必须就是本拍分配到的 id。
      //    正确解析路径按 br_id 释放 checkpoint；若 br_id 是默认 0，会误放别人的。
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ren_valid_o[l] && dec_uop_i[l].is_branch && accept)
          assert (ck_alloc_en && (br_id[l] == ck_alloc_id))
            else $error("rename: accepted branch lane %0d has no checkpoint (br_id=%0d)",
                        l, br_id[l]);
      // ⑥ 组内 WAW：更老 lane 写过同一架构寄存器时，本 lane 的 old_preg 必须是
      //    **最近一条**（最年轻）同架构 lane 的新 preg。否则两条 lane 退休时释放
      //    同一个 preg → freelist 双重压入 → 同拍两个 lane 分到同一 preg（源/目的
      //    自依赖，永久死锁）。三条以上同组写者必须顺序串起来。
      //   写者集合必须包含**第二目的**（I-110 成对 load 的 rd2、I-131 IA/IB 的 rs1
      //   基址回写）：它在本 lane 里比主目的更年轻，所以同一 lane 内先看主目的、
      //   再看第二目的；跨 lane 按 lane 序号递增。与 `openpif_rename` 里 `o_int`
      //   的组内旁路（`lane_int2_dst`/`dst_int2_preg_o`）同口径 —— 那边已经认第二
      //   目的为写者，断言这边若只认主目的就会把**正确**的旁路判成违规。
      for (int l = 0; l < CORE_WIDTH; l++) begin
        automatic logic [8:0] exp_p = 9'd0;
        automatic logic       hit   = 1'b0;
        for (int k = 0; k < l; k++) begin
          if (dst_int_en[k] && (dst_int_arch[k] == dst_int_arch[l])) begin
            exp_p = dst_int_preg[k];
            hit   = 1'b1;
          end
          if (alloc_int2[k] && (dst_int2_arch[k] == dst_int_arch[l])) begin
            exp_p = dst_int2_preg[k];
            hit   = 1'b1;
          end
        end
        if (dst_int_en[l] && hit)
          assert (old_preg[l][0] == exp_p)
            else $error("rename: lane %0d WAW old_preg %0d != 组内最近写者 dst %0d",
                        l, old_preg[l][0], exp_p);
      end
    end
  end
`endif


  // ---- rename 结果打包成 uop_t（src/dst preg 已物理化）-------------------
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic lfma = (dec_uop_i[l].fu == FU_FMA);
      // I-129/I-132：MAC/CMOV 把 `rd` 旧值当整数第三源（`uses_src2`）。物理号由
      // `openpif_rename` 的 `src_preg_sel[l][2]` 给出：按**架构号**查 RAT 全表 +
      // 组内旁路 —— 不能用本 lane 新分配的 dst（自依赖死锁），也不要求本 uop 有
      // 目的（索引 store 的 rd 只是源，`old_preg` 对它恒 0）。`rd == x0` 时该通路
      // 给 preg 0（恒就绪、恒读 0），与架构零一致。
      automatic logic lsrc2 = dec_uop_i[l].uses_src2 && !lfma;
      // S2：数据类向量的源域（vs2/vs1 = VR 原始号，恒就绪；rs1 仅 .vx 是 GPR）
      automatic logic lvec = (dec_uop_i[l].fu == FU_VEC) && !dec_uop_i[l].is_vset;
      automatic logic lvec_vx = lvec && dec_uop_i[l].imm[UOP_VEC_VX_BIT];
      automatic logic [8:0] sp0 = src_preg_sel[l][0];
      automatic logic [8:0] sp1 = src_preg_sel[l][1];
      automatic logic [8:0] sp2 = src_preg_sel[l][2];
      // Fix A：fresh-bypass 修正用的旁路命中位与本地就绪变量
      automatic logic fpd0 = src_fp_sel[l][0];
      automatic logic fpd1 = src_fp_sel[l][1];
      automatic logic bpi0 = src_bp_int[l][0] || src_bp_int2[l][0];
      automatic logic bpi1 = src_bp_int[l][1] || src_bp_int2[l][1];
      automatic logic bpi2 = src_bp_int[l][2] || src_bp_int2[l][2];
      automatic logic bpf0 = src_bp_fp[l][0];
      automatic logic bpf1 = src_bp_fp[l][1];
      automatic logic bpf2 = src_bp_fp[l][2];
      // 宽表读的**旁路前索引**：`src_int_preg` = int RAT 读回（寄存器 → 32:1 mux），
      // `rat_int_all[sarch2]` = 第三源的 RAT 全表 tap。二者都在旁路链之前就绪，
      // 与 `src_bp_ld` 的命中判定并行 ⇒ 288:1 的 `int_ld_q` 读不再串在旁路锥之后。
      automatic logic [8:0] sp0_rat = src_int_preg[l][0];
      automatic logic [8:0] sp1_rat = src_int_preg[l][1];
      automatic logic [4:0] sarch2  = dec_uop_i[l].src_preg[2][4:0];
      automatic logic [8:0] sp2_rat = (sarch2 == 5'd0) ? 9'd0 : rat_int_all[sarch2];
      // fp 域的旁路前索引（RAT 读口，恒 = 未旁路时的 sp）。
      automatic logic [7:0] sp0_fpd = src_fp_preg[l][0][7:0];
      automatic logic [7:0] sp1_fpd = src_fp_preg[l][1][7:0];
      automatic logic [7:0] sp2_fpd = src_fp_preg[l][2][7:0];
      automatic logic rd0, rd1, rd2;
      ren_uop_pre[l]             = dec_uop_i[l];
      // RVV 访存（fu=FU_VEC 且非 vset）**不占**标量 LQ/SQ：dispatch 按 is_load/
      // is_store 分配 LSQ 索引并扣信用，ROB 还会用 is_store 去提交一个 SQ 项
      // （`ret_store_commit_o`）——那项并不属于它。元素级访存由 VU 的定序器自持，
      // 方向/宽度放在 FU_VEC 的 imm 打包里（vu_exec 消费），故这里清掉两位。
      ren_uop_pre[l].is_load     = dec_uop_i[l].is_load  && !lvec;
      ren_uop_pre[l].is_store    = dec_uop_i[l].is_store && !lvec;
      ren_uop_pre[l].src_preg[0] = sp0;
      ren_uop_pre[l].src_preg[1] = sp1;
      // 第 3 源：FMA 的 rs3（fp RAT 读口 2）与 MAC/CMOV 的 rd 旧值（int 全表查）
      // 都由 `src_preg_sel[l][2]` 换名；其余固定 0 / ready=1
      // （IQ 的 rdy2 不能等待一个没有生产者的"源"）。
      // S2：数据类向量的 slot2 = vs1（VR 原始号，src_preg[2] 携带）——与 FMA
      //   rs3/MAC 第三源同槽透传；其余非第三源 uop 恒 0（原口径不变）。
      ren_uop_pre[l].src_preg[2] = (lfma || lsrc2 || lvec) ? sp2 : 9'd0;
      // 就绪位按**每个源自己的域**取记分板（FP store 的 base 是整数、data 是浮点；
      // preg 0 恒就绪，故 x0/f0 与未使用的第 3 源都会直接 ready）。
      // lvec 的 slot2 通常是 VR 原始号（恒就绪）；但 strided 访存的 slot2 是
      // 步长 GPR（lsrc2）⇒ 必须取整数记分板，否则会抢在生产者写回前发射。
      // -----------------------------------------------------------------
      // Fix A：源被更老 lane **旁路**（fresh bypass）⇒ 生产者是**本拍刚分配**的
      //   preg ⇒ `int_rdy_clr/fp_rdy_clr` 必在记分板里清掉它 ⇒ 本拍恒 not-ready、
      //   `int_ld_eff` 由该生产者的 is_load 决定。原来这个 0 只能等「旁路链定出 sp
      //   → 宽表读 int_rdy_eff[sp]」串联出来，宽表 mux 因此串在旁路锥之后
      //   （v4 src_ld / v5 src_ready 的 -50~-64 ps 尾段）。现在直接用旁路命中位
      //   `src_bp_*` 把 fresh-bypass 的就绪/负载**就地**算出，宽表读只在非旁路
      //   （老生产者）时才被消费 ⇒ 宽表 mux 从旁路锥上摘下。逐位等价：
      //     · 命中且 is_load ⇒ src_ready=0、src_ld=1；命中且 !is_load ⇒ 0/0；
      //     · 未命中 ⇒ 维持宽表读（老生产者，sp 早到）。
      //   int2 命中按整数域修正（域选择与 src_preg_sel 的 I-110 覆盖一致）。
      //
      // 2026-12-11（logic-level）：`bpld` 的「选中 preg 与更老 lane 的 dst_preg 做
      //   9 bit 等价比较」整段删除 —— 同一次匹配已经由 `openpif_rename` 的旁路链
      //   （架构号比较，`src_bp_ld_o`）算过，这里只是把它的 `is_load` 带出来。
      //   同时把宽表读改成「旁路前索引 + **登记值** `int_ld_q`」：
      //     · !bpi ⇒ 源的生产者是**更老**的 uop（在飞或已写回），它的 preg 不可能是
      //       本拍 freelist 刚弹出的分配项 ⇒ `int_ld_eff` 的本拍覆盖项全不命中
      //       ⇒ `int_ld_eff[sp] == int_ld_q[sp]`；而 !bpi 时 `sp == 旁路前索引`
      //       （旁路链只在命中时改写 p）⇒ 索引可以提前到 RAT 读口。
      //     · bpi ⇒ 用 `src_bp_ld`（命中生产者的 is_load），无需读表。
      //   两条通路都从寄存器出发、互不串联，`src_ld` 的锥从 15 级（162 ps）降到
      //   与旁路判定/宽表读取 max。
      ren_uop_pre[l].src_ld[0]    = !lvec && !fpd0 &&
                                    (bpi0 ? src_bp_ld[l][0] : int_ld_q[sp0_rat]);
      ren_uop_pre[l].src_ld[1]    = !lvec && !fpd1 &&
                                    (bpi1 ? src_bp_ld[l][1] : int_ld_q[sp1_rat]);
      ren_uop_pre[l].src_ld[2]    = lsrc2 &&
                                    (bpi2 ? src_bp_ld[l][2] : int_ld_q[sp2_rat]);
      if (lvec) begin
        rd0 = lvec_vx ? (bpi0 ? 1'b0 : int_rdy_nc[sp0_rat]) : 1'b1;
      end else if (fpd0) begin
        rd0 = bpf0 ? 1'b0 : fp_rdy_nc[sp0_fpd];
      end else begin
        rd0 = bpi0 ? 1'b0 : int_rdy_nc[sp0_rat];
      end
      if (lvec)      rd1 = 1'b1;
      else if (fpd1) rd1 = bpf1 ? 1'b0 : fp_rdy_nc[sp1_fpd];
      else           rd1 = bpi1 ? 1'b0 : int_rdy_nc[sp1_rat];
      if ((lvec && !lsrc2))   rd2 = 1'b1;
      else if (lfma)          rd2 = bpf2 ? 1'b0 : fp_rdy_nc[sp2_fpd];
      else if (lsrc2)         rd2 = bpi2 ? 1'b0 : int_rdy_nc[sp2_rat];
      else                    rd2 = 1'b1;
      ren_uop_pre[l].src_ready[0] = rd0;
      ren_uop_pre[l].src_ready[1] = rd1;
      ren_uop_pre[l].src_ready[2] = rd2;
      ren_uop_pre[l].dst_preg    = dst_preg[l];
      ren_uop_pre[l].br_id       = br_id[l];
      ren_uop_pre[l].valid       = ren_valid_pre[l];
    end
  end

  // =====================================================================
  // 实例：freelist ×2、RAT、rename、dispatch、ROB
  // =====================================================================
  // DC 要求「先声明后使用」（VER-956/VER-954）：以下信号在本文件后面才声明，前置到使用之前（仅搬声明）。
  logic [8:0]  rob_free;
  logic [CORE_WIDTH-1:0]  ret_free_int, ret_free_fp;
  logic [CORE_WIDTH-1:0][8:0] ret_free_preg_int, ret_free_preg_fp;
  logic [CORE_WIDTH-1:0]  am_fp_en;
  logic [CORE_WIDTH-1:0][4:0] am_fp_arch;
  logic [CORE_WIDTH-1:0][8:0] am_fp_preg;
  openpif_freelist #(.DEPTH(FL_INT_DEPTH), .COUNT0(FL_INT_COUNT)) u_fl_int (
      .clk_i (clk_i), .rst_n (rst_n),
      .alloc_en_i (alloc_int & {CORE_WIDTH{accept}}), .alloc_preg_o (fl_int_alloc),
      .alloc_en2_i (alloc_int2 & {CORE_WIDTH{accept}}),
      .free_en_i (ret_free_int), .free_preg_i (ret_free_preg_int),
      .count_o (fl_int_count), .empty_o (), .head_o (fl_int_head), .tail_o (),
      .restore_en_i (fl_restore), .restore_head_i (fl_int_head_rst),
      .rebuild_en_i (flush_full_q), .rebuild_free_i (fl_int_free_vec),
      .rebuild_busy_o (fl_int_rb_busy), .init_busy_o (fl_int_init_busy)
  );

  openpif_freelist #(.DEPTH(FL_FP_DEPTH), .COUNT0(FL_FP_COUNT)) u_fl_fp (
      .clk_i (clk_i), .rst_n (rst_n),
      .alloc_en_i (alloc_fp & {CORE_WIDTH{accept}}), .alloc_preg_o (fl_fp_alloc),
      .alloc_en2_i ('0),   // I-110：fp 域没有第二目的
      .free_en_i (ret_free_fp), .free_preg_i (ret_free_preg_fp),
      .count_o (fl_fp_count), .empty_o (), .head_o (fl_fp_head), .tail_o (),
      .restore_en_i (fl_restore), .restore_head_i (fl_fp_head_rst),
      .rebuild_en_i (flush_full_q), .rebuild_free_i (fl_fp_free_vec),
      .rebuild_busy_o (fl_fp_rb_busy), .init_busy_o (fl_fp_init_busy)
  );

  // ---- 本拍 checkpoint 释放事件（唯一表达式，喂 RAT 与下面的"释放后视图"）----
  // 同拍 alloc-vs-release 竞争是 b10 的机理：DispGap 实测 b10 的 60.79% 当拍就有
  // checkpoint 正在释放，只有 39.21% 是真的深度不足。释放要等下一拍才在
  // `ck_valid` 上可见，所以本拍必须把**正在释放的那个 id** 按已空闲参与满判与分配，
  // 否则每次都白等一拍（b10 平均 episode 只有 1.47 拍，这一拍几乎是全部损失）。
  logic                 ck_rel_en;
  logic [BR_ID_W-1:0]   ck_rel_id;
  assign ck_rel_en = (br_resolve_valid_i && !br_mispredict_i) || br_ok_rel_valid_i;
  assign ck_rel_id = br_ok_rel_valid_i ? br_ok_rel_id_i : br_resolve_id_i;

  openpif_rat u_rat (
      .clk_i (clk_i), .rst_n (rst_n),
      .src_int_arch_i (src_int_arch), .src_int_preg_o (src_int_preg),
      .src_fp_arch_i (src_fp_arch),  .src_fp_preg_o (src_fp_preg),
      .dst_int_en_i (dst_int_en & {CORE_WIDTH{accept}}), .dst_int_arch_i (dst_int_arch),
      .dst_int_preg_i (dst_int_preg),
      .dst_int2_en_i (alloc_int2 & {CORE_WIDTH{accept}}), .dst_int2_arch_i (dst_int2_arch),
      .dst_int2_preg_i (dst_int2_preg),
      .dst_fp_en_i (dst_fp_en & {CORE_WIDTH{accept}}), .dst_fp_arch_i (dst_fp_arch),
      .dst_fp_preg_i (dst_fp_preg),
      .rat_int_all_o (rat_int_all), .rat_fp_all_o (rat_fp_all),
      .ck_alloc_en_i (ck_alloc_en && accept), .ck_alloc_id_i (ck_alloc_id),
      .ck_alloc_lane_mask_i (ck_alloc_mask),
      .ck_alloc_int_num_i (ck_alloc_int_num), .ck_alloc_fp_num_i (ck_alloc_fp_num),
      .ck_rel_en_i (ck_rel_en),
      .ck_rel_id_i (ck_rel_id),
      .ck_restore_en_i (flush_mispredict), .ck_restore_id_i (br_resolve_id_i),
      .ck_clear_all_i (flush_full_fire),
      .ck_valid_o (ck_valid), .ck_free_o (),
      .fl_int_head_i (fl_int_head), .fl_fp_head_i (fl_fp_head),
      .fl_int_head_o (fl_int_head_rst), .fl_fp_head_o (fl_fp_head_rst),
      .fl_restore_o (fl_restore),
      .am_int_en_i (am_int_en), .am_int_arch_i (am_int_arch), .am_int_preg_i (am_int_preg),
      .am_fp_en_i (am_fp_en), .am_fp_arch_i (am_fp_arch), .am_fp_preg_i (am_fp_preg),
      .am_int_map_o (am_int_map), .am_fp_map_o (am_fp_map),
      .rebuild_en_i (flush_full_q), .rebuild_busy_o (rat_rb_busy),
      .init_busy_o (rat_init_busy)
  );

  openpif_rename u_rename (
      .dec_valid_i (dec_valid_i), .dec_uop_i (dec_uop_i), .plan_num_i (plan_num),
      .plan_mask_i (plan_mask),
      .src_int_preg_i (src_int_preg), .src_fp_preg_i (src_fp_preg),
      .rat_int_all_i (rat_int_all), .rat_fp_all_i (rat_fp_all),
      .fl_int_alloc_i (fl_int_alloc), .fl_fp_alloc_i (fl_fp_alloc),
      .fl_int_count_i (fl_int_count), .fl_fp_count_i (fl_fp_count),
      .ck_valid_i (ck_valid_alloc_view), .ck_free_id_i (ck_free_id),
      .init_busy_i (init_busy_o), .rebuild_busy_i (rebuild_busy_o),
      .ren_valid_o (ren_valid_pre), .ren_num_o (ren_num_o),
      .src_int_arch_o (src_int_arch), .src_fp_arch_o (src_fp_arch),
      .src_is_fp_o (src_fp_sel),
      .src_preg_o (src_preg_sel),
      .old_preg_o (old_preg), .dst_preg_o (dst_preg), .dst_is_fp_o (lane_dst_is_fp),
      .dst_int_en_o (dst_int_en), .dst_int_arch_o (dst_int_arch), .dst_int_preg_o (dst_int_preg),
      .dst_int2_arch_o (dst_int2_arch), .dst_int2_preg_o (dst_int2_preg),
      .alloc_en_int2_o (alloc_int2),
      .dst_fp_en_o (dst_fp_en), .dst_fp_arch_o (dst_fp_arch), .dst_fp_preg_o (dst_fp_preg),
      .alloc_en_int_o (alloc_int), .alloc_en_fp_o (alloc_fp),
      .ck_alloc_en_o (ck_alloc_en), .ck_alloc_id_o (ck_alloc_id),
      .ck_alloc_lane_mask_o (ck_alloc_mask),
      .ck_alloc_int_num_o (ck_alloc_int_num), .ck_alloc_fp_num_o (ck_alloc_fp_num),
      .br_id_o (br_id),
      .src_bp_int_o (src_bp_int), .src_bp_fp_o (src_bp_fp),
      .src_bp_int2_o (src_bp_int2), .src_bp_int_valid_o (src_bp_int_valid),
      .src_bp_ld_o (src_bp_ld),
      .stall_cause_o (stall_cause_o)
  );

`ifdef QY_LQBIND
  // [lqbind] dispatch 的探针输出（声明必须早于下面的端口连接：VCS Error-IND / DC VER-956）
  logic [2:0]  lq_lost_w;
`endif

  // disp_fire：模块级声明（**不得放进下方 `ifdef OPENPIF_CFG_TIMING`**——门控外的
  //   派发/ROB 端口也用它；放门控内会在关档编译时变隐式 1-bit 网 ⇒ INAV×8 +
  //   PCWM×1、参考 TB 全量例全崩，run-20261202T123750Z 实测）。
  logic [CORE_WIDTH-1:0]      disp_fire;

`ifdef OPENPIF_CFG_TIMING
  // ---- I-631（F1）：SQ 空闲索引程序序 FIFO ---------------------------------
  //   出队 = 本拍消费掉的队头槽（见下）；入队 = LSU drain 释放（程序序最老）；
  //   flush 拍单拍重建（R1），free 集合 = 物理空闲 & 非（本拍之后仍有效的预留）。
  logic [CORE_WIDTH-1:0][openpif_params_pkg::SQ_W-1:0] sq_fifo_head;
  logic [7:0]  sq_fifo_cnt;
  logic [2:0]  sq_pop_n;
  logic        sq_head_bad;    // 队头项此刻不可分配（occupied/reserved）
  logic        sq_bad_q;       // 上一拍采样：队头不可用且队列未移动 ⇒ 本拍丢 1 项
  logic        sq_rebuild;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_rebuild_free;
  logic [openpif_params_pkg::SQ_ENTRIES-1:0] sq_rsv_next;

  // I-640b（t/sqpop）：pop 数只依赖"store 条数"与一个**寄存器**标志，不再穿进
  //   dispatch 的队头可用性/rank 锥（那是 FIFO 移位 mux 选通的关键路径）：
  //   · 有 store 派发 ⇒ pop = store 条数（dispatch 已按"连续可用前缀"收口，
  //     用的正是头部的 k 个槽，直接移出即可）；
  //   · 空闲拍且上一拍队头不可用 ⇒ pop = 1（丢 1 项，逐拍清理失效槽）。
  //   丢项只在"队列本拍不移动（k=0）"时发生，故 sq_bad_q 描述的就是当前队头；
  //   若该队头在此间变回可用（drain 释放 → 入队 / flush 清预留 → 重建），
  //   索引会被重新推回或在重建里回来，不会永久泄漏。
  always_comb begin
    automatic logic [2:0] k = 3'd0;
    for (int l = 0; l < CORE_WIDTH; l++) k = k + 3'(disp_fire[l] && iq_uop[l].is_store);
    sq_pop_n = (k != 3'd0) ? k : (sq_bad_q ? 3'd1 : 3'd0);
  end
  // 队头不可分配 = FIFO 非空 ∧ 该索引不是（物理空闲 ∧ 未预留）
  assign sq_head_bad = (sq_fifo_cnt != 8'd0) &&
                       (sq_fifo_head[0] < openpif_params_pkg::SQ_W'(openpif_params_pkg::SQ_ENTRIES)) &&
                       !(sq_free_vec_i[sq_fifo_head[0]] & ~sq_rsv_q[sq_fifo_head[0]]);
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) sq_bad_q <= 1'b0;
    else        sq_bad_q <= (sq_pop_n == 3'd0) ? sq_head_bad : 1'b0;
  end
  assign sq_rebuild = flush_valid;
  assign sq_rsv_next = (sq_rsv_q & ~sq_rsv_clr) | sq_rsv_set;
  assign sq_rebuild_free = sq_free_vec_i & ~sq_rsv_next;

  openpif_sq_fifo #(
      .ENTRIES (openpif_params_pkg::SQ_ENTRIES),
      .AW      (openpif_params_pkg::SQ_W),
      .POPW    (CORE_WIDTH),
      .PUSHW   (CORE_WIDTH + 1)
  ) u_sq_fifo (
      .clk_i (clk_i), .rst_n_i (rst_n),
      .rel_vld_i (sq_rel_vld_i), .rel_idx_i (sq_rel_idx_i),
      .fdrop_vld_i ('0), .fdrop_idx_i ('0),     // flush 走重建，不需要逐项回队
      .pop_n_i (sq_pop_n), .head_idx_o (sq_fifo_head),
      .rebuild_i (sq_rebuild), .rebuild_free_i (sq_rebuild_free),
      .cnt_o (sq_fifo_cnt)
  );
`endif

`ifdef OPENPIF_CFG_TIMING
  // I-LQ-RSV-400：LQ 索引程序序 FIFO（FIFO 集合逐拍 == avail）。
  //   入队=free 上升沿；出队=连续可用队头前缀；flush/溢出/队首不可用拍整表重建。
  localparam int LQ_PUSHW = CORE_WIDTH + 2;   // 每拍新变空闲口数（释放 ≤ 提交组宽）
  logic [CORE_WIDTH-1:0][openpif_params_pkg::LQ_W-1:0] lq_fifo_head;
  logic [7:0]  lq_fifo_cnt;
  logic [2:0]  lq_pop_n;
  logic [2:0]  lq_head_drop;                  // 队首不可用 ⇒ 挤 1 项（0/1）
  logic        lq_rebuild;
  logic        lq_push_ovf;
  logic        lq_flush_d_q;      // flush 打一拍（覆盖"延迟一拍清预留"的重建）
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_rebuild_free;
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_rsv_next;
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_free_prev_q;
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] lq_push_mask;
  logic [LQ_PUSHW-1:0]                       lq_push_vld;
  logic [LQ_PUSHW-1:0][openpif_params_pkg::LQ_W-1:0] lq_push_idx;

  // pop 口径同 SQ：队头按连续可用前缀消费；无 load 时队首不可用则挤 1 项并重建。
  always_comb begin
    automatic logic [2:0] n = 3'd0;
    for (int l = 0; l < CORE_WIDTH; l++)
      n = n + 3'(disp_fire[l] && iq_uop[l].is_load);
    lq_pop_n = (n == 3'd0) ? lq_head_drop : n;
  end

  assign lq_rsv_next   = (lq_rsv_q & ~lq_rsv_clr) | lq_rsv_set;
  assign lq_rebuild_free = lq_free_vec_i & ~lq_rsv_next;
  assign lq_push_mask  = lq_free_vec_i & ~lq_free_prev_q;

  // `lq_free_vec_i` 是次态视图（含本拍分配/释放）：打一拍恰好得到 `free(T)`，
  // 与 `free(T+1)` 相与即"本拍新变空闲"。复位置全 1（复位态 LQ 全空）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) lq_free_prev_q <= '1;
    else        lq_free_prev_q <= lq_free_vec_i;
  end

  // 入队溢出：`newly` 的置位数 > PUSHW 时本拍改走重建（保证不漏项）。
  //   释放口 ≤ 提交组宽（≤ 6），复位后首拍 prev=全 1 ⇒ 正常情况下永不触发；
  //   这里是"任何情况下都不丢索引"的兜底。
  always_comb begin
    automatic logic [3:0] c = 4'd0;
    for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++)
      c = (c == 4'd15) ? c : 4'(c + 4'(lq_push_mask[i]));
    lq_push_ovf = (c > 4'(LQ_PUSHW));
  end
  // 重建触发：flush 拍/次拍、入队溢出、队首不可用（漏项自愈；同拍整表重排）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) lq_flush_d_q <= 1'b0;
    else        lq_flush_d_q <= flush_valid;
  end
  assign lq_rebuild = flush_valid | lq_flush_d_q | lq_push_ovf | (lq_head_drop != 3'd0);

  // 上升沿打包（按索引升序 = 程序序无关的确定性顺序，便于 TB 逐拍比对）
  always_comb begin
    automatic int pk = 0;
    lq_push_vld = '0;
    lq_push_idx = '0;
    for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++)
      if (lq_push_mask[i] && (pk < LQ_PUSHW)) begin
        lq_push_vld[pk] = 1'b1;
        lq_push_idx[pk] = openpif_params_pkg::LQ_W'(i);
        pk++;
      end
  end

  openpif_lq_fifo #(
      .ENTRIES (openpif_params_pkg::LQ_ENTRIES),
      .AW      (openpif_params_pkg::LQ_W),
      .POPW    (CORE_WIDTH),
      .PUSHW   (LQ_PUSHW)
  ) u_lq_fifo (
      .clk_i (clk_i), .rst_n_i (rst_n),
      .push_vld_i (lq_push_vld), .push_idx_i (lq_push_idx),
      .pop_n_i (lq_pop_n), .head_idx_o (lq_fifo_head),
      .rebuild_i (lq_rebuild), .rebuild_free_i (lq_rebuild_free),
      .cnt_o (lq_fifo_cnt)
  );

`ifndef SYNTHESIS
  // 集合不变量（TIMING 档 SIM 门）：FIFO 项数 == |free & ~rsv|。
  //   拍号对齐：`lq_free_prev_q` 是 `lq_free_vec_i` 打一拍 = `free(T)`，
  //   `lq_rsv_q` 也是 `rsv(T)` ⇒ 与 `lq_fifo_cnt`（当前态）同拍可比。
  //   这条能抓住"漏入队/重复入队/漏重建"的任何漂移（漂移的后果是 LQ 容量缓慢
  //   泄漏或同号双分配）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n &&
        (int'(lq_fifo_cnt) != $countones(lq_free_prev_q & ~lq_rsv_q)))
      $error("[lq_fifo] cnt=%0d != |free&~rsv|=%0d (set drift)",
             lq_fifo_cnt, $countones(lq_free_prev_q & ~lq_rsv_q));
  end
`endif
`endif

  openpif_dispatch u_disp (
      .clk_i (clk_i), .rst_n_i (rst_n),      // 注意：本模块复位端口名是 `rst_n`
      .dec_valid_i (dec_valid_i), .dec_uop_i (dec_uop_i),
      .ren_uop_i (ren_uop_pre), .ren_old_preg_i (old_preg),
      .ren_dst_is_fp_i (lane_dst_is_fp), .ren_br_id_i (br_id),
      .rob_free_i (rob_free), .rob_tail_plus_i (rob_tail_plus),
      .ser_stall_i (ser_stall),
      .tag_block_i (tag_block_i),
      .iq_free_i (iq_free_i), .iq_mem_free_i (iq_mem_free_i),
      .vec_iq_full_i (vec_iq_full_i),
      .lq_free_i (lq_free_i), .sq_free_i (sq_free_i), .sq_free_vec_i (sq_free_vec_i),
      .lq_free_vec_i (lq_free_vec_i),
      .sq_rsv_vec_i (sq_rsv_q), .lq_rsv_vec_i (lq_rsv_q),
      // 预留置位一口出：`disp_fire` 逐 lane 门控 + 位图直出 one-hot（见 dispatch 索引块）
      .disp_fire_i (disp_fire),
      .lq_rsv_oh_o (lq_rsv_oh_w), .sq_rsv_oh_o (sq_rsv_oh_w),
      .disp_valid_o (disp_valid), .rob_entry_o (rob_entry),
      .iq_uop_o (iq_uop), .iq_valid_o (iq_valid),
      .lsu_load_o (lsu_load), .lsu_store_o (lsu_store), .sq_idx_o (sq_idx_v),
      .lq_idx_o (lq_idx_v),
`ifdef OPENPIF_CFG_TIMING
      .sq_fifo_head_i (sq_fifo_head),
      .sq_fifo_cnt_i  (sq_fifo_cnt),
`endif
`ifdef OPENPIF_CFG_TIMING
      .lq_fifo_head_i (lq_fifo_head),
      .lq_fifo_cnt_i  (lq_fifo_cnt),
      .lq_head_drop_o (lq_head_drop),
`endif
      .plan_mask_o (plan_mask),
      .plan_num_o (plan_num)
`ifdef QY_LQBIND
      , .lq_lost_o (lq_lost_w)
`endif
  );

  logic [CORE_WIDTH-1:0][2:0] ret_dst_is_fp;

  // 退休释放：只发 slot0（fflags/vec 不占 preg），按域送到对应 freelist。
  // **0..31 是架构初值映射**（x_i / f_i → preg i），属于永久保留区：它们不在
  // freelist 初值里（COUNT0 = ENTRIES-32），也绝不能回到 freelist。否则第一次写
  // 某架构寄存器时 `old_preg`（= i < 32）会被压进池子，约 256 次分配后又被当地
  // 目的分配出去 → 把架构初值 preg 改写、clear 其 ready 位，之后 checkpoint 恢复
  // 到初值映射即读到脏值并且永远等不到写回（实测 BSS 回环 250 次后 deadlock）。
  localparam int PREG_RESV = 32;
  // I-110：双目的条（`th.ldd`）退休时要释放**两个** preg，而 freelist 只有 6 个
  // 释放口（per-lane 压缩写）。ROB 的组形成已按"释放需求 ≤ 6"截断退休组，这里
  // 把 slot0（各 lane 主目的）与 slot1（第二目的）压进同一个 6 位向量。
  always_comb begin
    automatic logic [2*CORE_WIDTH-1:0]        fv;
    automatic logic [2*CORE_WIDTH-1:0][8:0]   fp;
    automatic logic [2*CORE_WIDTH-1:0][3:0]   fr;
    automatic logic [2*CORE_WIDTH-1:0][3:0]   ps;
    ret_free_int      = '0;
    ret_free_preg_int = '0;
    ret_free_fp       = '0;
    ret_free_preg_fp  = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      ret_free_fp[l]      = ret_free_en_o[l][0] &&  ret_dst_is_fp[l][0] &&
                            (ret_free_preg_o[l][0][7:0] >= 8'(PREG_RESV));
      ret_free_preg_fp[l] = ret_free_preg_o[l][0];
      fv[l]               = ret_free_en_o[l][0] && !ret_dst_is_fp[l][0] &&
                            (ret_free_preg_o[l][0] >= 9'(PREG_RESV));
      fp[l]               = ret_free_preg_o[l][0];
      fv[CORE_WIDTH+l]    = ret_free_en_o[l][1] &&
                            (ret_free_preg_o[l][1] >= 9'(PREG_RESV));
      fp[CORE_WIDTH+l]    = ret_free_preg_o[l][1];
    end
    for (int i = 0; i < 2*CORE_WIDTH; i++) ps[i] = 4'(fv[i]);
    for (int st = 1; st < 2*CORE_WIDTH; st <<= 1) begin
      automatic logic [2*CORE_WIDTH-1:0][3:0] pv;
      pv = ps;
      for (int i = 0; i < 2*CORE_WIDTH; i++)
        if (i >= st) ps[i] = pv[i] + pv[i-st];
    end
    for (int i = 0; i < 2*CORE_WIDTH; i++) fr[i] = (i == 0) ? 4'd0 : ps[i-1];
    for (int k = 0; k < CORE_WIDTH; k++) begin
      for (int i = 0; i < 2*CORE_WIDTH; i++) begin
        if (fv[i] && (fr[i] == 4'(k))) begin
          ret_free_int[k]      = 1'b1;
          ret_free_preg_int[k] = fp[i];
        end
      end
    end
  end
`ifndef SYNTHESIS
  // 结构不变量：退休组的释放需求必须塞得进 6 个释放口（ROB 组形成的截断保证）。
  always_comb begin
    automatic int nd = 0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (ret_free_en_o[l][0]) nd = nd + 1;
      if (ret_free_en_o[l][1]) nd = nd + 1;
    end
    if (rst_n && (nd > FREE_PORTS))
      $error("rename_top: retire group frees %0d pregs > %0d free ports", nd, FREE_PORTS);
  end
`endif

  // =====================================================================
  // FTQ 组回收：每组未退休 uop 计数（8 × 6 bit）
  //   组大小上限 = 64 B 取指组 / 2 B = 32 条 RVC，故计数需 6 bit
  //   （评审建议的 3 bit 在 RVC 密集组上立即溢出）。
  //   计数饱和（不减到负），故 ftq_kill_mask_i 之后仍有该组的老年 uop
  //   退休也不会下溢。
  //
  // 回收条件（三者同时成立，电平式）：
  //   seen[g]                  该组至少派发过 1 条 uop（否则可能还没派发完）
  //   yng != g                 派发已"关闭"：已有别的组派发过 ⇒ 本组 uop 已
  //                            全部离开 rename（派发按程序序、组内连续，故
  //                            更年轻组的出现即证明本组派发结束）。缺这一条
  //                            时，若 rename 在组中途停顿而其老年 uop 已退休，
  //                            计数会提前归零 → 组被提前回收。
  //   cnt_next[g] == 0         组内 uop 全部退休
  //
  // 脉冲按环序发（FTQ 的 rel 口单口、且只接受 head id）：同拍多组可回收时
  // 一拍发一个，其余下拍继续（退休按程序序 ⇒ head 必是最老的已退休组）。
  // =====================================================================
  localparam int FTQ_N = 8;
  // 每组"已派发未退休"uop 计数：组大小上限 = 64 B 取指组 / 2 B = 32 条 RVC，
  // 故 6 bit（0..63）。**与 lane 宽度无关**，不要跟着 CORE_WIDTH 走：
  // 它是"一个取指组里有多少条 uop"，不是"一拍多少 lane"。
  localparam int FTQ_UCNT_W = 6;   // 每组 uop 计数的位宽（与 FTQ_CNT_W 的组数位宽不同）
  // disp_fire 声明已前置到首用（658 行 comb）之前。
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] ret_ftq_id;
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_cnt_q;
  // ---- I-184 解禁（X-12/01b）：FTQ 账本游走两级流水 -----------------------
  //   `ftq_ret_evt_id_q → ftq_cnt_q` 自环 0.4534 / 42 级是 rename 块级最差径；
  //   代数重写（I-618）已证否（同路径/45 级），深度由「逐组比较 + 6 lane 前缀 +
  //   选择」决定。这里把**与非计数无关的那一半**（逐组比较 → 前缀游走参数）打进
  //   一级寄存器，第二级只剩"参数 + 计数 → 次态"（≈10 级）：
  //     stage-1（本拍，输入 = R1/R5 的寄存事件）：每组求出
  //         pm = min_j (P_j + 6)、pt = P_6 + 6，P_j = Σ_{l<j}(d_l − r_l)
  //     stage-2（下拍）：n_next = (n + pm ≥ 6) ? n + pt − 6 : pt − pm
  //   等价性：I-618 已穷举 262,144 例；这里只是把同一函数切成两段寄存器。
  //   **时序口径不变**：游走对象仍是"上一拍事件"，但切分让计数寄存器比旧口径
  //   再晚一拍 ⇒ 所有读者统一读 `ftq_cnt_eff`（= 旧口径的 cnt_q，逐位相同）；
  //   覆盖写（冲刷/作废/ROB 空兜底）当拍生效并用 `ftq_skip_q` 抑制下一拍补记
  //   上一拍事件（旧口径该事件被覆盖写吞掉）⇒ `ftq_cnt_eff` 序列与旧 `cnt_q`
  //   逐拍逐位相同，`keep`/`flush_cnt`/`kill_now`/`squash_from` 语义不变。
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_cnt_walk;   // stage-2：下一拍的计数值
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_cnt_eff;    // = 旧口径的 `ftq_cnt_q`
  logic [FTQ_N-1:0][3:0] ftq_pmin_n, ftq_pmin_q;    // stage-1：min 前缀（+6 偏置）
  logic [FTQ_N-1:0][3:0] ftq_ptot_n, ftq_ptot_q;    // stage-1：总前缀（+6 偏置）
  logic [FTQ_N-1:0]      ftq_skip_next, ftq_skip_q; // 覆盖写后的一拍：只保持、不补记
  logic [FTQ_N-1:0]      ftq_ghost_clr;             // ROB 空兜底清账（对 `cnt_eff` 判）
  logic [FTQ_N-1:0]      ftq_ready, ftq_rel_set, ftq_rel_clr, ftq_disp_hit;
  // ---- TS-12h：归还判据只依赖**寄存**状态 ---------------------------------
  // 旧实现把「cnt_next==0」当归还条件，而 cnt_next 是"本拍派发 + 本拍退休"的
  // 闭式反射游走 ⇒ 归还口吞掉了整条 `sq_rsv_q → dispatch → disp_fire → 逐组
  // 计数 → rel_valid_o` 锥（0.5 ns 档实测 72 levels / 1.00 ns @0.667，rename 块
  // 最差路径，见 blocks-ta-rename-c1c）。
  // 新口径：`cnt_q[g] <= ret_n[g]`（寄存计数 vs 本拍退休条数）等价于"本拍退休后
  // 该组归零"，**且不含派发项**；"派发窗口已关闭"改用**只由真实派发置位**的寄存
  // 位 `ftq_closed_d_q`（TS-12e 的反例正是 I-58 的 flush 预置 `seen` 造成的假
  // closed：组 1 本拍仍在派发却被判 closed）。两者都来自寄存器后，归还锥从
  // ret_valid_o 起算只剩 ~12 级（退休条数 popcount + 6 bit 比较 + head mux）。
  // 节奏：条件与旧式逐拍同值（无派发时 `cnt_q<=ret_n` ⇔ `cnt_next==0`），故仍
  // 是 1 组/拍，不退化成 1 组/2 拍（`I-197` 的 relreg 退化）。
  logic [FTQ_N-1:0]      ftq_closed_d_q, ftq_closed_d_next;
  logic [FTQ_N-1:0]      ftq_dead_q, ftq_dead_next, ftq_kill_now;
  logic [FTQ_N-1:0]      ftq_disp_ord_lt;   // 本拍该组"被更年轻的派发越过了"
  logic [FTQ_DEPTH_W-1:0] ftq_disp_max_ord;  // 本拍派发命中组的最大环偏移
  // 每组"首个被派发 uop 的 ROB tag"：组内 uop 的 tag 连续，故 [lo, lo+cnt-1]
  // 就是该组在 ROB 中的 tag 区间，用于部分冲刷时精确判定"整组已被截断"。
  logic [FTQ_N-1:0][7:0] ftq_tag_lo_q;
  logic [FTQ_N-1:0][7:0] ftq_lo_tag;
  logic [FTQ_N-1:0]      ftq_first;      // 本拍是该组（重新见到后的）首条派发
  // 部分冲刷后该组"存活 uop"数
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_flush_cnt;
  // 本代组的 `ftq_tag_lo_q` 是否已采样（= 本代已派发过 uop）。不能用 `seen` 代替：
  // I-58 的 `ftq_flush_seen_set` 会提前把"未派发但派发窗口已关"的组标成 seen，
  // 之后该组真正派发时就不该再采样 tag_lo（会与 seen 语义打架）。
  logic [FTQ_N-1:0]      ftq_tag_vld_q;
  // 刀 G（R1）：退休事件再打一拍（ROB 退休拍 → 账本拍）。
  //   motiv：0.4 ns 档点名路径 `u_rob/head_q → ret_valid_o/ret_ftq_id_o → 逐组
  //   前缀游走 → ftq_cnt_q`（flat 1.0753，74 级）。把"哪些 lane 退休、属于哪个组"
  //   寄存一拍后，账本拍只剩寄存值之间的前缀游走 ⇒ ROB 读 mux + ret_valid 门控整段
  //   移出 cnt_q 的色锥。
  //   代价（v1 实测 +0.77% i10 → v2 修好）：组的 `cnt`/`tag_lo` 比退休**晚 1 拍**
  //   归零/前移，故归还判据与回收边界必须补上"本拍正在退休"这一笔（`ftq_ret_cur_n`），
  //   与旧口径 `cnt_q_pre <= ret_cur` 逐拍同值 —— 归还节奏不后移。
  //   冲刷写账本用**净值口径**（`cnt`/`tag_lo` 先按待记退休修正）：本拍退休装在
  //   `ftq_ret_evt_*_q` 里，下一拍随游走补扣，账目逐拍守恒。
  logic [CORE_WIDTH-1:0]      ftq_ret_evt_vld_q;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] ftq_ret_evt_id_q;
  // 各组"待记账"的退休条数（= 上一拍退休条数；由寄存事件归并，供账本游走 /
  // tag_lo 前移 / 冲刷截断统一使用）
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_ret_pend_n;
  // 本拍正在退休的条数（组合，只喂归还判据与回收边界的节奏口，不进账本游走）
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_ret_cur_n;
  // R5：派发事件再打一拍（与 R1 的退休侧严格对称）。IQ 写口仍用当拍 `iq_uop`，
  // 所以不需要 C1 那 +1 拍；只有"账本知道谁刚进本组"晚 1 拍。
  logic [CORE_WIDTH-1:0]      ftq_disp_evt_vld_q;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] ftq_disp_evt_id_q;
  // 同一份 R5 事件的 rob_tag：只在"按 id 提前回收"（I-184 候选 1）里用 —— 一个
  // `tag_vld==0` 的组被 `disp_pend_n != 0` 证明"上一拍还有 uop 派发进 ROB"时，
  // `keep_after` 恒 0（"从未派发"假设）不再成立，必须用**真实 tag** 复核这几条
  // uop 是否都落在本次截断范围内（见 `ftq_pend_dead`）。
  logic [CORE_WIDTH-1:0][7:0]  ftq_disp_evt_tag_q;
  // 各组"待记账"的派发条数（= 上一拍派发条数）
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] ftq_disp_pend_n;
  logic [FTQ_N-1:0]      ftq_flush_seen_set; // 部分冲刷后"派发窗口关闭"的组
  logic [FTQ_N-1:0]      ftq_seen_q;
  // "派发窗口已关闭"的持续证据：ROB 空且没有译码输出（ibuf 空）连续 N 拍。
  logic [2:0]            ftq_idle_streak_q;

  // ---- I-184 代清零：id **新进入** FTQ 窗口（= 新代分配）时清掉上一代账目 ----
  //   背景：FTQ 的组 id 只有 3 bit（无 epoch），一个 id 只有在"上一代已离开窗口
  //   （归还 / 作废 / 整窗清账）"后才会被重新分配，而账本离开/复用之间的**代界**
  //   没有显式表示。上一代离窗时 `cnt` 允许因 R1/R5 的记账滞后仍非零（本拍退休
  //   `ftq_ret_cur_n` 要到下一拍才随 `ftq_ret_pend_n` 入账）；若这个 id 在旧账
  //   归零前被复用，旧代 uop 数会被新代继承。实测 sha-perf @cycle 9,652,973：
  //   新分配的组 7 带着旧代 `cnt=11/tag_lo`，F3 改道按 id 作废它时 A2 断言
  //   `kill range zeroes id 7 cnt=11 but 11 uop(s) survive truncation at tag 48`。
  //   修法 = 设计注记里的「代清零」：在 id 进入窗口的沿上把该 id 的
  //   `cnt/tag_vld/seen/closed_d/dead` 清 0，并让账本游走跳过一拍，旧代事件不再
  //   记到新代；**同时在 `ftq_ready` 里禁止"入窗当拍归还"** —— 新组继承的
  //   `closed_d`/`dead`/`seen` 可能还是上一代的残值，若放行，新组会在自己的 uop
  //   派发之前就离开窗口，之后这些 uop 以窗口外 id 记账（`sum(cnt)` 与 ROB 失配）。
  //   新组只能等自己的派发关闭（更年轻组派发）或退休后才允许归还。
  //   时序：窗口 `(head,count)` 是 FTQ 的寄存输出；本拍与上一拍的窗口比较得知
  //   "哪个 id 本拍才进入"，清账在下一拍沿生效 —— 新代组此刻尚在 F2/F3，
  //   距离首条派发还有 ≥8 拍，故不会误清新代自己的账；入窗当拍的归还在
  //   `ftq_ready` 里用同一 `ftq_id_new` 组合屏蔽。
  logic                  ftq_win_vld_q;
  logic [FTQ_DEPTH_W-1:0] ftq_win_head_q;
  logic [FTQ_CNT_W-1:0]  ftq_win_cnt_q;
  logic [FTQ_N-1:0]      ftq_id_new;    // 本拍该 id 新进入窗口（= 新代分配）
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_CNT_W-1:0] ord_o =
          FTQ_CNT_W'((FTQ_DEPTH_W'(g) - ftq_win_head_q) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      automatic logic [FTQ_CNT_W-1:0] ord_n =
          FTQ_CNT_W'((FTQ_DEPTH_W'(g) - ftq_head_i[FTQ_DEPTH_W-1:0])
                     & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      automatic logic in_o = (ftq_win_cnt_q != '0) && (ord_o < ftq_win_cnt_q);
      automatic logic in_n = (ftq_count_i != '0) && (ord_n < ftq_count_i);
      // `!disp_hit && dpend==0`：块级契约里"进入窗口"由 FTQ 分配决定（远早于派发），
      // 但单测模型用"派发即入窗"近似 ⇒ 入窗拍可能有本组刚派发的 uop；那些账目
      // 属于**新代自己**，不能清（真核里新代入窗时该 id 不可能有派发事件）。
      ftq_id_new[g] = ftq_win_vld_q && !in_o && in_n &&
                      !ftq_disp_hit[g] && (ftq_disp_pend_n[g] == '0);
    end
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_win_vld_q  <= 1'b0;
      ftq_win_head_q <= '0;
      ftq_win_cnt_q  <= '0;
    end else begin
      ftq_win_vld_q  <= 1'b1;
      ftq_win_head_q <= ftq_head_i[FTQ_DEPTH_W-1:0];
      ftq_win_cnt_q  <= ftq_count_i;
    end
  end

  assign disp_fire = disp_valid & ren_valid_pre & {CORE_WIDTH{accept}};
`ifdef QY_LQBIND
  // ---- [lqbind] R3-A 代价估计：本拍因 LSQ/SQ 信用少派的 lane 数 -------------
  // 用途：给"把 `|avail|` 换成 LSU 侧寄存信用（+1 拍）"这条结构路线定代价上界。
  logic [63:0] lq_lost_sum, lq_lost_cyc, lq_bind_cyc;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      lq_lost_sum <= '0;
      lq_lost_cyc <= '0;
      lq_bind_cyc <= '0;
    end else begin
      lq_lost_sum <= lq_lost_sum + 64'(lq_lost_w);
      lq_lost_cyc <= lq_lost_cyc + 64'd1;
      if (lq_lost_w != '0) lq_bind_cyc <= lq_bind_cyc + 64'd1;
    end
  end
  final $display("[lqbind] lost_lanes=%0d bind_cycles=%0d total_cycles=%0d",
                 lq_lost_sum, lq_bind_cyc, lq_lost_cyc);
`endif


  // =====================================================================
  // LSQ 索引预留
  //
  // dispatch 在 R2 就定下 lq_idx/sq_idx（退休必须按这个号释放 LQ/SQ 项），但
  // LSU 要到 issue 被接受那一刻才把项真正落进 LQ/SQ；在此之前该索引在
  // `lq_free_vec_i`/`sq_free_vec_i`（纯物理占用）里仍显示空闲。若不做账，下一拍
  // 就会把同一索引再分给另一条 load/store —— 两条 uop 共享一个 LSQ 项，退休时
  // 释放错项，且 LQ/SQ 的 vld 位被互相踩掉。
  //
  //   set：本拍真正派发（disp_fire = ren_valid_o：已进 ROB/IQ 的那批 lane）
  //        load  → lq_rsv[lq_idx]、store → sq_rsv[sq_idx]，同时记下 rob_tag
  //   clr：① LSU 已接管该物理项。LQ/SQ 的 `free_vec` 是**含本拍分配**的次态值
  //          （openpif_lq.sv：free_vec_o = ~vld_nxt，alc_c 来自 alloc_valid &
  //          alloc_ready），故 `!free_vec[i]` 恰好等价于"LSU 在上一拍接受了
  //          这个索引的分配"，与 issue_valid & ready 的握手点一致，且不会像
  //          只看 issue_valid 那样被 held-E1（valid=1/ready=0）误清。
  //       ② 持有它的 uop 被冲刷而始终没进 LSU：kind=10（trap/中断/CSR/SYNC）
  //          全清；kind=01（mispredict）清比 flush_tag 年轻的项（与 ROB 截断
  //          到 tag+1、LQ/SQ 的 tag flush 同一判据）。
  // 预留位图回灌 dispatch：索引只能从 `free_vec & ~rsv` 里挑；前缀仲裁再按
  // |free_vec & ~rsv| 收口 load/store 条数，保证"挑不到索引"的 lane 不会被派发。
  // =====================================================================
  // "这条预留的 uop 是否被判死"：老口径（本拍 flush）+ 新口径（上一拍 flush，见下）
  function automatic logic rsv_killed(input logic [7:0] tag, input logic v,
                                      input logic misp, input logic [7:0] ft);
    if (!v)    return 1'b0;
    if (!misp) return 1'b1;           // 全截断（trap/中断/CSR/sync）：所有在飞项都作废
    return tag_younger(tag, ft);
  endfunction

  function automatic logic rsv_flushed(input logic [7:0] tag);
    return rsv_killed(tag, flush_valid, flush_mispredict, flush_tag);
  endfunction

  function automatic logic rsv_flushed_d(input logic [7:0] tag);
    return rsv_killed(tag, flush_d_v, flush_d_misp, flush_d_tag);
  endfunction

  // =====================================================================
  // I-CMO-ORDER：CMO / FENCE.I / FENCE.TSO 的全串行化门
  //   现象：L1D 的按行维护在 CMO 成为 ROB head 时才发起执行，而更年轻的 load
  //   早已乱序发射、读走旧脏行；`serializing` 原本只折进 ROB 的退休分组，
  //   不阻止更年轻 uop 进 IQ。修复 = 该类指令退休前**停止派发**更年轻 uop：
  //     · 同组内：dispatch 在该 lane 之后截断（`m = s+1`）；
  //     · 跨组：本模块登记该 lane 的 `rob_tag`，`ser_stall` 保持到它退休/被 flush。
  //   跟踪只需 1 项：门一开就不再派发新指令 ⇒ 在飞的最多 1 条该类指令。
  //   为什么只这一族、而不是全部 `serializing`（CSR/xret/wfi/vset 也是）：它们
  //   没有 cache/取指可见性效果，全串行化只会白丢吞吐。
  //   清除判据与预留/退休同源：退休事件按 tag 精确匹配；flush 用 `rsv_flushed`
  //   （全截断清、mispredict 只清比 flush 点年轻的项）。
  // =====================================================================
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++)
      ser_disp_v[l] = disp_fire[l] &&
                      (iq_uop[l].is_cmo || iq_uop[l].fence_i || iq_uop[l].fence_tso);
  end
  always_comb begin
    ser_disp_tag = '0;
    // 截断保证至多一条；仍取最老 lane（最小下标）以防未来放宽截断。
    for (int l = CORE_WIDTH - 1; l >= 0; l--)
      if (ser_disp_v[l]) ser_disp_tag = iq_uop[l].rob_tag;
  end
  always_comb begin
    ser_ret_v = 1'b0;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (ret_valid_o[l] && (ret_entry_o[l].rob_tag == ser_blk_tag_q))
        ser_ret_v = 1'b1;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ser_blk_q     <= 1'b0;
      ser_blk_tag_q <= '0;
    end else if (ser_blk_q && rsv_flushed(ser_blk_tag_q)) begin
      ser_blk_q <= 1'b0;
    end else if (ser_ret_v) begin
      ser_blk_q <= 1'b0;
    end else if (|ser_disp_v) begin
      ser_blk_q     <= 1'b1;
      ser_blk_tag_q <= ser_disp_tag;
    end
  end
  assign ser_stall = ser_blk_q;

  // Fix D：预留 set 的同拍直方图。锥从 `u_blk/sq_rsv_q_reg → dispatch 色锥 →
  //   set` 改为逐 lane 直方图：`disp_fire[l] && iq_uop[l].is_load/is_store` 决定
  //   set 位（decode 字段，浅锥）。
  // 2026-12-12 LsqIdxUnder30：**索引反译码整段退场** —— 置位改由 `u_disp` 直接给出
  //   one-hot（位图侧本来就有逐 bit 的 `rank[b] == k` 判定，与 idx 译码逐 bit 等价，
  //   但少了 4~6 级译码和 idx 的大扇出）。这里只剩一根连线。
  //   逐 bit 等价性：`rank[b] == k` 对可用位唯一（见 dispatch 的 rank 声明），
  //   ⇒ `{idx_l}` 的译码集合与 `{b : rank[b] == k_l}` 相同；`disp_fire` 门控在
  //   dispatch 里逐 lane 做（`disp_fire_i`），语义与旧式完全一致。
  assign lq_rsv_set = lq_rsv_oh_w;
  assign sq_rsv_set = sq_rsv_oh_w;

  // ---- I-576：预留项的"有效 tag 视图"（与 X-06-04 B 刀**同源**）------------
  //   预留的 tag 有两个可能的落点：
  //     · 已落地：`*_rsv_tag_q[i]`（前提：该项不是"上一拍刚 set"——那种情况下
  //       数组里还是上一代的旧值，见 B 刀的 `!*_rsv_mask` 掩码）；
  //     · 上一拍刚 set（`*_rsv_mask[i]`）：tag 正在**本拍沿**写入，此刻在
  //       `*_tagv_q/*_tagi_q/*_tagt_q`（B 刀的 pending 写口寄存器）里。
  //   合起来 = "该项当前属于哪个 rob_tag"。①只在这份视图与 LSU 的 `alloc_tag`
  //   相等时才清（否则是别人的项被占，不是接管我的项）。
  function automatic logic lq_eff_tag_is(input int i, input logic [7:0] atag);
    logic hit;
    hit = lq_rsv_q[i] && !lq_rsv_mask[i] && (lq_rsv_tag_q[i] == atag);
    for (int l = 0; l < CORE_WIDTH; l++)
      hit = hit | (lq_tagv_q[l] && (int'(lq_tagi_q[l]) == i) && (lq_tagt_q[l] == atag));
    return hit;
  endfunction

  function automatic logic sq_eff_tag_is(input int i, input logic [7:0] atag);
    logic hit;
    hit = sq_rsv_q[i] && !sq_rsv_mask[i] && (sq_rsv_tag_q[i] == atag);
    for (int l = 0; l < CORE_WIDTH; l++)
      hit = hit | (sq_tagv_q[l] && (int'(sq_tagi_q[l]) == i) && (sq_tagt_q[l] == atag));
    return hit;
  endfunction

  always_comb begin
    // 三条清除理由（缺一不可）：
    //   ① **LSU 落位事件按 (idx, tag) 匹配**（I-576，替换原来的 `!free_vec[i]`）：
    //      只有"落位的正是我预留的那个 uop"（idx 与 tag 同时相符）才清。旧判据用
    //      的是**位图的补集**、与 tag 无关（I-575 的"按索引 consume"同理），把
    //      "别人占着该位"当成"我的项被接管" ⇒ 清掉活预留 ⇒ 该索引被再分给另一条
    //      store，而老 store 仍悬在 IQ 里 ⇒ 同槽两属主（I-563b）；
    //   ② 本拍 flush 判死它 —— 但**屏蔽"上一拍刚 set"的项**：那一项的 tag 还在
    //      `*_tagv_q/tagi_q/tagt_q` 里没落地（见写口），读到的 tag 是上一代的旧值，
    //      可能被误判成"年轻"⇒ 误清活预留 ⇒ 索引双分配（`I-561` 类）；
    //   ③ 上一拍 flush 的**补判**：被 ② 屏蔽的那一项，它的 tag 在本拍已经落地
    //      （写口在上一拍沿写入）⇒ 用延迟一拍的 flush 视图做同一条比较，判死就清。
    //      ——这条也是"不泄漏"的保证：每个 flush 脉冲都恰好被应用一次（当拍或次拍）。
    //      安全性：flush 拍 `accept` 被门控 ⇒ 不会有"本拍才 set"的项被 ③ 用陈旧 tag 误判。
    // 2026-12-12 LsqIndexCut-B：落位腿从「按索引**读**预留位」改成「按索引**译码**」。
    //   旧写法 `*_rsv_clr[int'(alloc_idx_i[l])] = 1` 逼着综合把
    //   `*_rsv_q` / `*_rsv_tag_q` / `*_rsv_mask` 按 `alloc_idx` 做一次 128/96:1 的
    //   **变址读**：7 级 mux 直接串在 clr 的数据通路上（400 ps 块级实测
    //   `lq_rsv_q[30] → lq_rsv_q[115]` 33 级 / −49.8 ps，仅次于 LSQ 索引锥）。
    //   改成逐项译码后，每项只做 `i == alloc_idx[l]`（7 输入比较，2 级）与
    //   `i == tagi_q[l]`（同宽），深度 7 级 mux → 2 级比较；逐 bit 等价：
    //     · 旧式写入 = 「idx 命中 ∧ rsv_q[idx] ∧ tag 相符」时候选位无条件置 1，
    //       它只会覆盖 flush 判据的**结果**，而两条判据都要求 rsv_q[idx]=1
    //       ⇒ 与这里 `rsv_q[i] && (flush 判据 || alloc_hit)` 逐 bit 相同；
    //     · 组内两条 lane 命中同一 idx 时旧式后者覆盖前者、结果同为 1 ⇒ OR 等价。
    for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++) begin
      automatic logic alloc_hit = 1'b0;
      for (int l = 0; l < 2; l++)
        alloc_hit = alloc_hit | (lq_alloc_evt_i[l] && (int'(lq_alloc_idx_i[l]) == i) &&
                                 lq_eff_tag_is(i, lq_alloc_tag_i[l]));
      lq_rsv_clr[i] = lq_rsv_q[i] &&
                      ((!lq_rsv_mask[i] && rsv_flushed(lq_rsv_tag_q[i])) ||
                       rsv_flushed_d(lq_rsv_tag_q[i]) || alloc_hit);
    end
    for (int i = 0; i < openpif_params_pkg::SQ_ENTRIES; i++) begin
      automatic logic alloc_hit = 1'b0;
      for (int l = 0; l < 2; l++)
        alloc_hit = alloc_hit | (sq_alloc_evt_i[l] && (int'(sq_alloc_idx_i[l]) == i) &&
                                 sq_eff_tag_is(i, sq_alloc_tag_i[l]));
      sq_rsv_clr[i] = sq_rsv_q[i] &&
                      ((!sq_rsv_mask[i] && rsv_flushed(sq_rsv_tag_q[i])) ||
                       rsv_flushed_d(sq_rsv_tag_q[i]) || alloc_hit);
    end
  end

  // 掩码：只读寄存器（6 个 lane 的 (vld, idx)）⇒ 每个目的位只是 6 项比较的 OR
  //   （译码 + OR，2–3 级），不再是一次变址写。
  always_comb begin
    lq_rsv_mask = '0;
    sq_rsv_mask = '0;
    for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++)
      for (int l = 0; l < CORE_WIDTH; l++)
        if (lq_tagv_q[l] && (int'(lq_tagi_q[l]) == i)) lq_rsv_mask[i] = 1'b1;
    for (int i = 0; i < openpif_params_pkg::SQ_ENTRIES; i++)
      for (int l = 0; l < CORE_WIDTH; l++)
        if (sq_tagv_q[l] && (int'(sq_tagi_q[l]) == i)) sq_rsv_mask[i] = 1'b1;
  end

`ifndef SYNTHESIS
  // ---- I-577 取证：落位时"我有没有该 idx 的活预留"--------------------------
  //   三类落位（SQ/LQ 合计）：
  //     A) 有活预留且 tag 相符  ⇒ 正常首次落位（预留随即清）
  //     B) 有活预留但 tag 不符  ⇒ 别人的落位（I-563b 的形态；实测 0）
  //     C) 没有活预留           ⇒ classB 的来源：该 uop 的预留早已被清，
  //                                说明它**第二次**落位（重放/重发），或字段陈旧
  int unsigned n_alloc_rsv_ok, n_alloc_rsv_other, n_alloc_no_rsv;
  int unsigned n_no_rsv_same_tag_hist;   // 其中「该 idx 的历史属主 tag == 本次 tag」
  logic [1:0][7:0] sq_last_tag [openpif_params_pkg::SQ_ENTRIES];
  logic [1:0][7:0] lq_last_tag [openpif_params_pkg::LQ_ENTRIES];
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      n_alloc_rsv_ok <= 0; n_alloc_rsv_other <= 0; n_alloc_no_rsv <= 0;
      n_no_rsv_same_tag_hist <= 0;
      for (int i = 0; i < openpif_params_pkg::SQ_ENTRIES; i++) sq_last_tag[i] <= '0;
      for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++) lq_last_tag[i] <= '0;
    end else begin
      for (int l = 0; l < 2; l++) begin
        if (sq_alloc_evt_i[l]) begin
          automatic int ii = int'(sq_alloc_idx_i[l]);
          if (!sq_rsv_q[ii]) begin
            n_alloc_no_rsv <= n_alloc_no_rsv + 1;
            if (sq_last_tag[ii][0] == sq_alloc_tag_i[l][0]) ; // 占位（下面用 tag 全等判定）
            if (sq_last_tag[ii] == sq_alloc_tag_i[l]) n_no_rsv_same_tag_hist <= n_no_rsv_same_tag_hist + 1;
          end else if (sq_eff_tag_is(ii, sq_alloc_tag_i[l])) n_alloc_rsv_ok <= n_alloc_rsv_ok + 1;
          else n_alloc_rsv_other <= n_alloc_rsv_other + 1;
          sq_last_tag[ii] <= sq_alloc_tag_i[l];
        end
        if (lq_alloc_evt_i[l]) begin
          automatic int ii = int'(lq_alloc_idx_i[l]);
          if (!lq_rsv_q[ii]) begin
            n_alloc_no_rsv <= n_alloc_no_rsv + 1;
            if (lq_last_tag[ii] == lq_alloc_tag_i[l]) n_no_rsv_same_tag_hist <= n_no_rsv_same_tag_hist + 1;
          end else if (lq_eff_tag_is(ii, lq_alloc_tag_i[l])) n_alloc_rsv_ok <= n_alloc_rsv_ok + 1;
          else n_alloc_rsv_other <= n_alloc_rsv_other + 1;
          lq_last_tag[ii] <= lq_alloc_tag_i[l];
        end
      end
    end
  end
  // I-580a 门禁量：**每一次落位都必须有"我的"活预留**（(idx, tag) 同时相符）。
  //   比 `classB` 强：它在**落位那一拍**逐次比对 (idx, tag)，没有"上一拍位图"的采样窗口
  //   ⇒ 不会被"建立预留 → 下一拍落位"这种正常相邻两拍误计（I-577）。
  //   非零即"某个 uop 用了它没资格用的 LSQ 项"（同槽两属主的定义）。
  final $display("[I-580a SUMMARY] alloc_without_matching_rsv=%0d (no_rsv=%0d + rsv_other_tag=%0d) | alloc_total=%0d rsv_ok=%0d same_tag_realloc=%0d",
                 n_alloc_no_rsv + n_alloc_rsv_other, n_alloc_no_rsv, n_alloc_rsv_other,
                 n_alloc_rsv_ok + n_alloc_rsv_other + n_alloc_no_rsv, n_alloc_rsv_ok,
                 n_no_rsv_same_tag_hist);
`endif

`ifndef SYNTHESIS
  // ---- I-575 度量：**被本刀阻止的误清** ----------------------------------
  // 影子判据 = 「活预留 ∧ 该位本拍被别人占着 ∧ 本拍 LSU 没有接管它」。旧判据
  // `!free_vec_i[i]` 会把这一类当成"我的项被接管"从而清掉活预留（同槽两属主）；
  // 形态 A（**consume 证据**）不会。这个计数就是"本刀挡掉了多少次误清"。
  int unsigned n_prevented_clear;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) n_prevented_clear <= 0;
    else begin
      // 前提：存在「活预留 ∧ 本拍被别人占着」的项；没有这种项时逐项计数必为 0。
      // 128/96 位宽归约只要几条宿主指令，把 224 项逐项扫描降为仅嫌疑拍执行。
      if ((|(lq_rsv_q & ~lq_free_vec_i)) || (|(sq_rsv_q & ~sq_free_vec_i))) begin
      // 影子判据 = 「活预留 ∧ 该位本拍被别人占着 ∧ 落位事件里**没有**一个是我的 tag」
      //   ⇒ 旧判据（`!free` 或"按索引 consume"）会误清，形态 B 不会。
      for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++) begin
        automatic logic mine = 1'b0;
        for (int l = 0; l < 2; l++)
          mine = mine | (lq_alloc_evt_i[l] && (int'(lq_alloc_idx_i[l]) == i) &&
                         lq_eff_tag_is(i, lq_alloc_tag_i[l]));
        if (lq_rsv_q[i] && !lq_free_vec_i[i] && !mine)
          n_prevented_clear <= n_prevented_clear + 1;
      end
      for (int i = 0; i < openpif_params_pkg::SQ_ENTRIES; i++) begin
        automatic logic mine = 1'b0;
        for (int l = 0; l < 2; l++)
          mine = mine | (sq_alloc_evt_i[l] && (int'(sq_alloc_idx_i[l]) == i) &&
                         sq_eff_tag_is(i, sq_alloc_tag_i[l]));
        if (sq_rsv_q[i] && !sq_free_vec_i[i] && !mine)
          n_prevented_clear <= n_prevented_clear + 1;
      end
      end
    end
  end
  final $display("[I-576 SUMMARY] prevented_premature_clear=%0d (live rsv + foreign occupancy + no matching-tag alloc)",
                 n_prevented_clear);
`endif

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      lq_rsv_q     <= '0;
      sq_rsv_q     <= '0;
      lq_rsv_tag_q <= '0;
      sq_rsv_tag_q <= '0;
      lq_tagv_q    <= '0;
      sq_tagv_q    <= '0;
      lq_tagi_q    <= '0;
      sq_tagi_q    <= '0;
      lq_tagt_q    <= '0;
      sq_tagt_q    <= '0;
      flush_d_v    <= 1'b0;
      flush_d_misp <= 1'b0;
      flush_d_tag  <= '0;
    end else begin
      lq_rsv_q <= (lq_rsv_q & ~lq_rsv_clr) | lq_rsv_set;
      sq_rsv_q <= (sq_rsv_q & ~sq_rsv_clr) | sq_rsv_set;
      // tag 写口：源全部是寄存器（上一拍捕获的 lane/索引/tag）⇒ D 端无长锥
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (lq_tagv_q[l]) lq_rsv_tag_q[lq_tagi_q[l]] <= lq_tagt_q[l];
        if (sq_tagv_q[l]) sq_rsv_tag_q[sq_tagi_q[l]] <= sq_tagt_q[l];
      end
      // 捕获本拍要写的 lane（与 `*_rsv_q` 的 set 同源、同拍）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        lq_tagv_q[l] <= disp_fire[l] && iq_uop[l].is_load;
        lq_tagi_q[l] <= lq_idx_v[l];
        lq_tagt_q[l] <= iq_uop[l].rob_tag;
        sq_tagv_q[l] <= disp_fire[l] && iq_uop[l].is_store;
        sq_tagi_q[l] <= sq_idx_v[l];
        sq_tagt_q[l] <= iq_uop[l].rob_tag;
      end
      flush_d_v    <= flush_valid;
      flush_d_misp <= flush_mispredict;
      flush_d_tag  <= flush_tag;
    end
  end

  // SIM 断言：预留账目守恒
  //   ① 新分配的索引不得是当前已被预留的那一项（预留真的挡住二次分配）；
  //   ② 组内多条 load（store）不得拿到同一个 LQ（SQ）项；
  //   ③ 预留位被清的唯一合法理由 = LSU 已接管（该项此刻物理占用）或该 uop
  //      被冲刷。违反它意味着"预留位与物理占用同时为 0"的活 op 存在 ——
  //      索引会在 op 还悬在 MEM IQ 时被复用（本条即题目要求的不变量）。
`ifndef SYNTHESIS
  // X-06-04 B 刀的两条常开不变量（tag 写口打拍 + 屏蔽掩码）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      if ((|(lq_rsv_clr & lq_rsv_set)) || (|(sq_rsv_clr & sq_rsv_set))) begin
        for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++) begin
          // ① 同一拍不许既 set 又 clear（set 的项在本拍还不是 rsv ⇒ 结构上恒成立，
          //    这条钉住"掩码/延迟补判"不会把 set 与 clr 叠到同一项上）
          if (lq_rsv_clr[i])
            assert (!lq_rsv_set[i])
              else $error("rename: LQ rsv idx %0d set and cleared in the same cycle", i);
          if (sq_rsv_clr[i])
            assert (!sq_rsv_set[i])
              else $error("rename: SQ rsv idx %0d set and cleared in the same cycle", i);
        end
      end
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_fire[l] && iq_uop[l].is_load) begin
          assert (!lq_rsv_q[lq_idx_v[l]])
            else $error("rename: lane %0d load reuses reserved LQ index %0d",
                        l, lq_idx_v[l]);
          for (int k = l + 1; k < CORE_WIDTH; k++)
            if (disp_fire[k] && iq_uop[k].is_load)
              assert (lq_idx_v[k] != lq_idx_v[l])
                else $error("rename: load lanes %0d/%0d share LQ index %0d",
                            l, k, lq_idx_v[l]);
        end
        if (disp_fire[l] && iq_uop[l].is_store) begin
          assert (!sq_rsv_q[sq_idx_v[l]])
            else $error("rename: lane %0d store reuses reserved SQ index %0d",
                        l, sq_idx_v[l]);
          for (int k = l + 1; k < CORE_WIDTH; k++)
            if (disp_fire[k] && iq_uop[k].is_store)
              assert (sq_idx_v[k] != sq_idx_v[l])
                else $error("rename: store lanes %0d/%0d share SQ index %0d",
                            l, k, sq_idx_v[l]);
        end
      end
      if ((|(lq_rsv_clr & lq_free_vec_i)) || (|(sq_rsv_clr & sq_free_vec_i))) begin
      for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++)
        // X-06-04 B 刀：清除理由多了"上一拍 flush 的补判"（tag 落地后那条）
        if (lq_rsv_clr[i] && lq_free_vec_i[i] &&
            !rsv_flushed(lq_rsv_tag_q[i]) && !rsv_flushed_d(lq_rsv_tag_q[i]))
          $error("rename: LQ rsv[%0d] dropped while entry free and op live", i);
      for (int i = 0; i < openpif_params_pkg::SQ_ENTRIES; i++)
        if (sq_rsv_clr[i] && sq_free_vec_i[i] &&
            !rsv_flushed(sq_rsv_tag_q[i]) && !rsv_flushed_d(sq_rsv_tag_q[i]))
          $error("rename: SQ rsv[%0d] dropped while entry free and op live", i);
      end
    end
  end
`endif

  // =====================================================================
  // I-185 索引账目的**采样点**判据（时钟沿 = 真正被 ROB/IQ 采样的那一刻）
  //
  // 为什么判据必须落在时钟沿，而不是 `openpif_dispatch` 的组合块里：dispatch 的
  // 「前缀仲裁 / disp_valid / 索引选择」读的是 4 个**到达时间不同**的组合源 ——
  // LSU 的 `*_free_vec_i`（由 vld_q 组合出次态）、本模块的 `*_rsv_q`（flop）、
  // ibuf 的 `dec_valid_i`/`dec_uop_i`、以及本模块另一个 always_comb 产出的
  // `ren_uop_i`。事件驱动仿真器（VCS）在同一个时间步里分几个 delta 把它们更新
  // 到位；中间某个 delta 会出现"dec 说 load、ren 说 store"（实测
  // `dst=0 dld=1 rst=1`，且 dec 侧 `inst=0x0086bf03` opcode=0x03 自证是 load）
  // 或"位图已变窄、`disp_valid` 还是旧前缀"这类混代组合，索引选择自然挑不到。
  // 那不是上沿采样点，什么也没写进 ROB/IQ。VCS official coremark 实测：组合块
  // 命中 548 次，全部 `$isunknown(...)==0`、`sq_free_i == |free_vec_i|`、
  // 预留位与持有者 tag 一一对应；同一判据在时钟沿复算 **0/94,989 条 store lane**。
  // 所以真判据放这里（硬判据，不放行任何用例/路径）：
  //   disp_fire 的每条 store/load 拿到的索引必须 (a) 在该项空闲位图里、
  //   (b) 没被预留（上面的断言）、 (c) 组内不重复（上面的断言） —— 合起来就是
  //   "没有重复分配、没有拿不存在的项"。
  // =====================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_fire[l] && iq_uop[l].is_load)
          assert (lq_free_vec_i[lq_idx_v[l]])
            else $error("rename: lane %0d load takes LQ index %0d outside the free bitmap",
                        l, lq_idx_v[l]);
        if (disp_fire[l] && iq_uop[l].is_store) begin
          // I-640：索引必须先是一张 **SQ 项**（7 bit 索引空间 > 96 项；F1 队头残值/位图外
          //   取值会落到这里）。放在位图判据之前：同一条 clock-edge 采样点上先报范围。
          assert (int'(sq_idx_v[l]) < openpif_params_pkg::SQ_ENTRIES)
            else $error("rename: lane %0d store SQ index %0d >= SQ_ENTRIES",
                        l, sq_idx_v[l]);
          assert (sq_free_vec_i[sq_idx_v[l]])
            else $error("rename: lane %0d store takes SQ index %0d outside the free bitmap",
                        l, sq_idx_v[l]);
        end
      end
    end
  end
`endif

  // ROB 空 ⇒ 所有已派发 uop 都已退休（含本条 dispatch），"本组派发窗口是否已
  // 关闭"的 yng 证据不再更新（不会有更年轻的组来派发），必须把 ROB 空也当作
  // 关闭证据，否则 FTQ 满 + 头部组 cnt=0 + yng==head 时永久卡死（实测 CoreMark
  // 0x80000800 / 0x80001660 两处）。FTQ 的 id 只用于回收计数与按 id 作废，
  // 提前归还只影响计数归属，不产生架构可见错误。
  logic ftq_rob_idle;
  assign ftq_rob_idle = (rob_count_o == '0);

  localparam logic [2:0] FTQ_IDLE_N = 3'd4;
  logic ftq_idle_ok;
  //   I-CMP-CJPEG v2：判据收窄为「head 组自己在前端没有在飞 uop」。uop 可能还在
  //   F1/F2/F3/F4/拼接寄存器/ibuf 写束/ibuf 队列（掩码由前端逐拍汇总），任一处
  //   有该槽位就不许归还；其他（更年轻的）组在飞不再影响 head。掩码是前端打的
  //   一拍，滞后只会多阻塞一拍（保守），不会漏掉在飞 uop。
  assign ftq_idle_ok = ftq_rob_idle && (dec_valid_i == '0) &&
                       !fe_inflight_mask_i[ftq_head_i[FTQ_DEPTH_W-1:0]] &&
                       (ftq_idle_streak_q >= FTQ_IDLE_N);

  // ---- I-103：零 uop 组（只占 slot、不产生任何 uop）------------------------
  // 取指组可能**一个 uop 都不产生**：组只有 64 B 行内 offset 62 起的 2 字节，
  // 其中唯一一条 32 bit 指令跨 64 B 行，由 `stitch_q` 拼到下一条 64 B 行（下一个
  // 组）投递；若那次投递被重定向/停顿挡掉，本组就永远没有 uop 进 rename。它占着
  // 一个 FTQ slot，`seen` 永不置位 ⇒ 老实现里 `ftq_ready` 永不成立 ⇒ 满窗 →
  // `f1_hold` → 取指冻结 → IBUF 空 → 译码停（实测 sleep 0x80001fbe、coremark
  // 0x80003f26 之后的死锁；`RT: I-103`）。
  //
  // 判据只依赖「派发严格按程序序」（ibuf 单读口 + rename 前缀接收保证）：
  //   窗口内**比 head 年轻**的某个组已经派发过 ⇒ 若 head 组真有 uop，它们必然
  //   排在那批 uop 之前、必已派发过 ⇒ 与 seen[head]=0 矛盾。故 head 组一条
  //   uop 都没有，直接归还是安全的（它不会再有 uop 到来：派发序不可能被后来的
  //   组超过）。
  // `seen` 的精确性：分配（id 复用）时为 0、归还/作废时清 0、派发置 1，且窗口内
  // id 两两不同 ⇒ 它就是"窗口内当前组是否已开始派发"，不存在跨代的陈旧位。
  // 该判据与"head 组自身派发窗口是否关闭"无关（那是上面的 yng/idle 分支），
  // 因此不会与既有规则冲突。
  // ---- TS-12h：寄存的"派发窗口已关闭"位（只由**真实派发**置位）------------
  //   旧实现的 closed 证据来自 `seen`，而 `seen` 同时被 I-58 的 flush 预置
  //   （`ftq_flush_seen_set`）置位 ⇒ 对"本拍仍在派发的组"会假成立（TS-12e 的
  //   反例：g=1 cnt=0 ret=0 seen=1 young=1 closed=1 但该组本拍仍在派发）。
  //   这里改成按**本拍真实派发命中的最大环偏移** `ftq_disp_max_ord` 判"被更年轻
  //   的组越过"，并打一拍成 `ftq_closed_d_q`：它一旦置位，本代该组再也不会有
  //   uop 进来（派发严格按程序序 + ibuf 单读口），故可以当"派发已关闭"的硬证据。
  //   代价：派发越过本组的那一拍**结束**才置位 ⇒ 比旧的 seen 口径晚 1 拍，但归还
  //   本身仍按 1 组/拍推进（每组的条件并行预计算，不依赖 head 组合推进）。
  //   注意：这里**不**用 `ord < ftq_count_i` 做窗口过滤 —— 真实 FTQ 的 `count_o`
  //   比派发晚一拍（本拍刚分配的目标组下一拍才进寄存窗口），被派发的组常常还在
  //   窗口外；用 count 过滤会让"派发越过本组"永远看不见（实测 F1/F3 全部漏归还）。
  //   不加过滤是安全的：派发目标恒为已分配窗口内/窗口尾的组，故"比它年轻"的判定
  //   不会给窗口外的 id 置位；而窗口尾组不可能有更年轻的派发（它最新）。
  always_comb begin
    ftq_disp_max_ord = '0;
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_DEPTH_W-1:0] ord =
          FTQ_DEPTH_W'((FTQ_DEPTH_W'(g) - ftq_head_i[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      if (ftq_disp_hit[g] && (ord > ftq_disp_max_ord))
        ftq_disp_max_ord = ord;
    end
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_DEPTH_W-1:0] ord =
          FTQ_DEPTH_W'((FTQ_DEPTH_W'(g) - ftq_head_i[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      // 本组被本拍某个更年轻的派发命中越过了
      ftq_disp_ord_lt[g] = (ord < ftq_disp_max_ord);
      ftq_closed_d_next[g] = (flush_full_fire || ftq_kill_mask_i[g] || ftq_rel_clr[g] ||
                              ftq_id_new[g])
                             ? 1'b0
                             : (ftq_closed_d_q[g] | ftq_disp_ord_lt[g]);
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_closed_d_q <= '0;
    else        ftq_closed_d_q <= ftq_closed_d_next;
  end

`ifndef SYNTHESIS
  // SIM 探针（core TB 的 `[tb] FTQ:` 打印用）：本拍"某个组被更年轻的派发越过"。
  // TS-12h 起该证据不再来自 `seen`（含 I-58 预置）而是真实派发命中，
  // 名称保留只为兼容既有探针脚本（`ftqledg`/`loopbrk`/`l1d2` 三个分支逐字对比）。
  wire ftq_young_seen = |ftq_disp_ord_lt;
`endif

  // ---- stage-1：逐组前缀游走参数（输入 = R1/R5 的寄存事件，只喂采样寄存器）----
  //   P_j = Σ_{l<j}(d_l − r_l)，+6 偏置后 ∈ [0,12]（4 bit 无符号）；
  //   pm = min_j (P_j + 6)，pt = P_6 + 6。这一段只依赖**事件**、不含计数值 ⇒
  //   正是旧口径里挂在 42 级链前半段（逐组比较 + 6 lane 前缀 + min 树）的
  //   "非自环"半边。
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [4:0] p    = 5'd6;   // P_0 + 6（5 bit：p±1 不环绕）
      automatic logic [4:0] pmin = 5'd6;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        automatic logic d = ftq_disp_evt_vld_q[l] && (ftq_disp_evt_id_q[l] == FTQ_ID_W'(g));
        automatic logic r = ftq_ret_evt_vld_q[l]  && (ftq_ret_evt_id_q[l]  == FTQ_ID_W'(g));
        p = p + 5'(d) - 5'(r);
        if (p < pmin) pmin = p;
      end
      ftq_pmin_n[g] = 4'(pmin);
      ftq_ptot_n[g] = 4'(p);
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_pmin_q <= '0;
      ftq_ptot_q <= '0;
      ftq_skip_q <= '0;
    end else begin
      ftq_pmin_q <= ftq_pmin_n;
      ftq_ptot_q <= ftq_ptot_n;
      ftq_skip_q <= ftq_skip_next;
    end
  end

  // ---- stage-2：参数 + 计数 → 次态（两次 7 位加 + 比较 + 选择，≈10 级）------
  //   n_next = (n + pm ≥ 6) ? n + pt − 6 : pt − pm    （6 bit 回绕，与旧实现一致）
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [6:0] s = 7'(ftq_cnt_q[g]) + 7'(ftq_pmin_q[g]);
      ftq_cnt_walk[g] = (s < 7'd6)
                        ? 6'(7'(ftq_ptot_q[g]) - 7'(ftq_pmin_q[g]))
                        : 6'(7'(ftq_cnt_q[g]) + 7'(ftq_ptot_q[g]) - 7'd6);
      // 覆盖写（①②③）后的一拍：只保持。旧口径里该组"上一拍的事件"被覆盖写
      // 吞掉（游走整条被旁路），这一位把它显式化 ⇒ `cnt_eff` 序列逐位不变。
      ftq_cnt_eff[g]  = ftq_skip_q[g] ? ftq_cnt_q[g] : ftq_cnt_walk[g];
    end
  end

  // ---- ROB 空兜底清账判据（旧式 `cnt_q + dpend > rpend`，改读 `cnt_eff`）----
  always_comb begin
    for (int g = 0; g < FTQ_N; g++)
      ftq_ghost_clr[g] = ftq_rob_idle && !ftq_disp_hit[g] &&
                         (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g])
                            > 9'(ftq_ret_pend_n[g]));
  end

  // ---- 覆盖写掩码：本拍计数被 ①②③ 覆盖 ⇒ 下一拍只保持，不补记上一拍事件 ----
  always_comb begin
    for (int g = 0; g < FTQ_N; g++)
      ftq_skip_next[g] = (flush_full_fire || ftq_kill_mask_i[g] || ftq_id_new[g]) ? 1'b1
                       : ((flush_valid && flush_mispredict &&
                           (ftq_seen_q[g] || (ftq_disp_pend_n[g] != '0))) ? 1'b1
                       : ftq_ghost_clr[g]);
  end

  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      // 组计数更新 = 6 条 lane 的 ±1 步进、且"减到 0 为止"（不下溢）。
      // 旧写法是一条**串行**的 conditioned add/sub 链（12 步 = 实测占 rename 块
      // 最差路径 0.44 ns / ~26 级）：`for l: if(disp) n++; if(ret && n!=0) n--;`
      // 这里改成同一语义的**闭式解**（反射随机游走）：
      //   n_next = n + P_k − min(0, min_{j≤k} (n + P_j))，P_j = Σ_{l<j}(d_l − r_l)
      // 用 +8 偏置把"可能为负的中间量"变成无符号比较（w'_j = n + 8 + a_j − b_j
      // ∈ [2, 69]），于是 n_next = (mn' < 8) ? w'_k − mn' : w'_k − 8。
      // 展开后是两条**并行**前缀 popcount（3 级）+ 一棵 min 树（3 级），逐 lane 相同。
      automatic logic        hit = 1'b0;   // 证据面：当拍真实派发到本组（不许读 dpend）
      for (int l = 0; l < CORE_WIDTH; l++)
        hit = hit | (disp_fire[l] && (iq_uop[l].ftq_id == FTQ_ID_W'(g)));
      ftq_disp_hit[g] = hit;
      // TS-12h 归还条件（两条并存，都只依赖寄存状态）：
      //  ① `ftq_closed_d_q[g]`：本代有**真实派发**到更年轻组的事件 ⇒ 按"派发严格
      //     按程序序 + ibuf 单读口"，本组不会再有 uop 进来（含 I-103 零 uop 组：
      //     更年轻组派发过 ⇒ 本组若有 uop 必已先派发 ⇒ 矛盾 ⇒ 本组为空）。
      //     旧式用 `seen`（含 I-58 flush 预置）做同一判断，对"本拍仍在派发"的组
      //     会假成立（TS-12e 反例），故换成只由 disp_hit 置位的寄存位。
      //  ①' `ftq_dead_q[g]`：该组被**作废**（mispredict 截断整组、或 FTQ 广播
      //     的 `ftq_kill_mask`）⇒ 组内 uop 已全部离开流水线，不会再有 uop 进来。
      //  ② `ftq_seen_q[g] && ftq_idle_ok`：ROB 空 + 本拍无译码输入且已持续
      //     FTQ_IDLE_N 拍 ⇒ 前端再无可派发的 uop（尾部收口，避免 FTQ 满 +
      //     head 组 cnt=0 时卡死；实测 CoreMark 0x80000800）。`seen` 不可省：
      //     重定向目标组（刚分配、uop 还在 ibuf）必须留在窗口里等它派发。
      //  末项 `cnt_q[g] <= ftq_ret_pend_n[g]` = 本拍退休后本组计数归零；它不含派发项
      //  ⇒ 与旧式 `cnt_next==0` 在"无派发到本组"时逐拍同值（有派发时由①保证本组
      //  已关闭，二者同样不成立），所以节奏不变：仍是 1 组/拍。
      //  只有 FTQ head 会真的归还（`ftq_rel_valid_o = ftq_rel_set[ftq_head_i]`）；
      //  窗口外/id 不匹配的脉冲 FTQ 会忽略（rel_fire 有 count!=0 与 head 匹配）。
      ftq_ready[g] = (ftq_closed_d_q[g] || ftq_dead_q[g] ||
                      (ftq_seen_q[g] && ftq_idle_ok)) &&
                     // I-184 代界：本拍才进入窗口的 id 一律不许归还 —— 它的
                     // closed_d/dead/seen 可能还带着上一代的残值（真实 FTQ 的
                     // 窗口外 id 也会被 `ftq_disp_ord_lt` 置 closed_d）。若放行，
                     // 新组会在自己的 uop 派发**之前**就离开窗口，随后这些 uop
                     // 以窗口外 id 记账（sum(cnt) 与 ROB 失配的根因）。
                     !ftq_id_new[g] &&
                     // R5：寄存计数里还没有**本拍**刚派发的 uop，也没有上一拍的；
                     // 上一拍的用 `dpend` 补回，本拍的只能靠 `!ftq_disp_hit` 封死
                     // ⇒ 只会比旧判据更保守（最坏推迟 1 拍，且只在该组本拍仍收 uop 时）。
                     !ftq_disp_hit[g] &&
                     (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g])
                        <= 9'(ftq_ret_cur_n[g]) + 9'(ftq_ret_pend_n[g]));
    end
  end

  // 组首 tag 采样：取本拍派发到该组的最小（程序序最老）tag
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic       f = 1'b0;
      automatic logic [7:0] t = 8'd0;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (!f && disp_fire[l] && (iq_uop[l].ftq_id == FTQ_ID_W'(g))) begin
          t = iq_uop[l].rob_tag;
          f = 1'b1;
        end
      end
      ftq_first[g]  = f && !ftq_tag_vld_q[g];
      ftq_lo_tag[g] = t;
    end
  end

  // 部分冲刷（mispredict）的记账规则（I-58 边界 + I-103 精确截断）
  //   ① **只改 FTQ 窗口内**的 id：窗口外（本拍刚分配还没进寄存窗口的 tail、以及
  //      早已离开窗口的旧 id）一个 bit 都不写。它们的 uop 还在 ibuf/ROB，改写会让
  //      旧 id 与同 id 的新组互相串扰，甚至**归还还在飞的组**。
  //   ② 窗口内部的区分不再需要"重定向组 id"：每个组都按自己的存活 tag 区间
  //      与 `flush_tag` 求精确存活数（见下），比"按 id 划界 + 只截断年轻后缀"
  //      更准——后者对更老的组漏扣本拍退休的 uop，会让 cnt 永远多 1 回不到 0。
  //   ③ `seen` 的置位仍按 I-85 的宽口径（窗口内所有未见过的组），理由见下。
  // ---- 部分冲刷（mispredict）的计数截断 --------------------------------
  // 判据全部按「相对 ROB head 的 8 bit 前向距离」算，与 `openpif_rob` 的
  // `d8 = flush_tag - head_q[7:0]` 同一把尺子：
  //   · 8 bit tag 环在飞 ≤ 128 条 ⇒ 前向距离唯一（0..127）；
  //   · 组内存活 uop 的 tag 区间 = [tag_lo, tag_lo + cnt - 1]（`tag_lo` 是**最老
  //     存活** uop 的 tag，退休时前移）；
  //   · 存活数 = clamp(flush_d - start_d + 1, 0, cnt)，再扣掉本拍正在退休的 ret_n。
  // 旧实现用 `$signed({1'b0, tag_lo}) - $signed({1'b0, flush_tag})`（9 bit 无符号
  // 扩展相减）判"谁更老"，tag 环绕后（如 tag_lo=244、flush_tag=0）会把更老的组
  // 判成更年轻 ⇒ 计数被误清或漏截，组 cnt 永远回不到 0（I-103 的漏账根因之一：
  // 守恒断言实测 sum=0 vs ROB=9、sum=6 vs ROB=5）。
  // 本拍各组的退休条数（按程序序，每个组的退休就是它最老的若干条）。
  // 刀 G（R1）：退休事件装载拍。退休不可作废（已退休即成事实），不需要
  // flush/recycle 守卫；跨代别名不可能：归还条件（`cnt_q <= ret_cur + ret_pend`）
  // 本身由"该组最后一批退休入账"触发，故同 id 下一代组的首个派发事件最早也要晚
  // 2 拍才进寄存窗口，旧事件的窗口里不会有新代组的账。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_ret_evt_vld_q <= '0;
      ftq_ret_evt_id_q  <= '0;
    end else begin
      ftq_ret_evt_vld_q <= ret_valid_o;
      ftq_ret_evt_id_q  <= ret_ftq_id;
    end
  end

  // R5：派发事件装载拍（无条件、无门控；延迟恒 1 拍，与 R1 同构）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_disp_evt_vld_q <= '0;
      ftq_disp_evt_id_q  <= '0;
      ftq_disp_evt_tag_q <= '0;
    end else begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        ftq_disp_evt_vld_q[l] <= disp_fire[l];
        ftq_disp_evt_id_q[l]  <= iq_uop[l].ftq_id;
        ftq_disp_evt_tag_q[l] <= iq_uop[l].rob_tag;
      end
    end
  end

  // 各组待记账的派发条数（上一拍派发事件按组归并）。
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_UCNT_W-1:0] dn = 6'd0;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ftq_disp_evt_vld_q[l] && (ftq_disp_evt_id_q[l] == FTQ_ID_W'(g))) dn = dn + 6'd1;
      ftq_disp_pend_n[g] = dn;
    end
  end

  // 退休条数直接寄存本拍 `ftq_ret_cur_n`（归并移到寄存前，账本拍口径不变）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_ret_pend_n <= '0;
    else        ftq_ret_pend_n <= ftq_ret_cur_n;
  end

  // 本拍正在退休的条数（组合）：只喂归还判据/回收边界的节奏口。归还判据读它
  // 与 `ftq_ret_pend_n` 之和 ==> 与旧口径 `cnt_q <= ret_n(本拍)` 逐拍同值。
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_UCNT_W-1:0] rn = 6'd0;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ret_valid_o[l] && (ret_ftq_id[l] == FTQ_ID_W'(g))) rn = rn + 6'd1;
      ftq_ret_cur_n[g] = rn;
    end
  end

  always_comb begin
    for (int g = 0; g < FTQ_N; g++) begin
      automatic logic [FTQ_CNT_W-1:0] ord =
          FTQ_CNT_W'((FTQ_DEPTH_W'(g) - ftq_head_i[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      automatic logic       in_win = (ord < ftq_count_i);
      automatic logic [7:0] d_ft = flush_tag - rob_head_ext_o[7:0];
      // 刀 G：`tag_lo` 按待记退休前移（净值口径）后再参与 keep 数学；
      // 本拍正在退休的条目不在当拍扣（装在 ret_evt 寄存里，下一拍随游走补扣）。
      // ---- C1（FTQ ledger 算术，零寄存器）：`keep` 里 head 抵消 --------------
      //   keep = (d_ft − d_tl) + 1，而 d_ft = flush_tag − head、d_tl = tl_net − head
      //   ⇒ head 抵消，keep = (flush_tag − tl_net) + 1。两条 guard 改判符号位：
      //     d_tl  ≤ 127 ⇔ !(tl_net − head)[7]            （guard 支路，与 dl 并行）
      //     d_ft ≥ d_tl ⇔ !dl[7]（8 位模差的符号位；128 窗口内等价，见 plan §3）
      //   两条 8 位减从**串行**（d_tl 之后再做 d_ft − d_tl）变成**并行**，省 ≈8 级。
      automatic logic [7:0] tl_net = ftq_tag_vld_q[g]
                                     ? (ftq_tag_lo_q[g] + 8'(ftq_ret_pend_n[g]))
                                     : ftq_tag_lo_q[g];
      automatic logic [7:0] d_tl = tl_net - rob_head_ext_o[7:0];
      automatic logic [7:0] dl   = flush_tag - tl_net;   // = d_ft − d_tl（模 256）
      // 存活起点距 head；落在 head 之后（>127 = 环回）说明该组 uop 已全部退休，
      // 没有存活项参与截断（cnt 由 ROB 空清除兜底）。
      automatic logic [8:0] keep = 9'd0;
      automatic logic [8:0] keep_smp;
      automatic logic [FTQ_UCNT_W-1:0] keep_clr;
      // R5：净值 = cnt + dpend − pend（派发晚 1 拍入账、退休晚 1 拍入账）
      // ---- C3′（零寄存器）：先做 4 位小差、再一次 7 位加 ----------------------
      //   net_cnt = cnt + (dpend − rpend)，clamp 到 0。
      //   旧式把 cnt+dpend 与 −rpend 串成两个 8/9 位运算；改成
      //     db  = dpend − rpend + CORE_WIDTH ∈ [0, 2*CORE_WIDTH]   （4 位小差，与 flush 锥并行）
      //     s7  = cnt + db                                            （一次 7 位加）
      //     net = (s7 < CORE_WIDTH) ? 0 : (s7 − CORE_WIDTH)
      //   恒等：cnt+dpend−rpend = s7 − CORE_WIDTH；clamp ⇔ (cnt+dpend < rpend) ⇔ s7 < CORE_WIDTH。
      //   前提（可证）：dpend/rpend 是 CORE_WIDTH 条 lane 的 popcount ⇒ ∈ [0, CORE_WIDTH]，
      //   故 db ≥ 0 不借位；4 位加法要求 2*CORE_WIDTH ≤ 15（CW=6 ⇒ 12 ✔；CW 加宽需同步放宽）。
      automatic logic [3:0] db = 4'(ftq_disp_pend_n[g]) + 4'(CORE_WIDTH) - 4'(ftq_ret_pend_n[g]);
      automatic logic [6:0] s7 = {1'b0, ftq_cnt_eff[g]} + {3'b0, db};
      automatic logic [FTQ_UCNT_W-1:0] net_cnt =
          (s7 < 7'(CORE_WIDTH)) ? FTQ_UCNT_W'(9'd0) : FTQ_UCNT_W'(s7 - 7'(CORE_WIDTH));
      if (ftq_tag_vld_q[g] && (9'(d_tl) <= 9'd127) && !dl[7])
        keep = 9'(dl) + 9'd1;
      keep_smp = ftq_tag_vld_q[g] ? keep : 9'd0;
      // R1-v3: the clamp must use the NET count (`cnt_q - pend`): `cnt_q` still
      // carries the pending retires (the ledger lags one cycle, they are applied in
      // this very walk), while `d_tl` above was advanced by `pend` to compensate the
      // equally stale `tag_lo`. Clamping by the stale `cnt_q` over-states the
      // survivors of a truncation => the flush write leaves cnt>0 forever
      // (measured: i10@411275 trips the zero-uop-head-release invariant).
      keep_clr = (keep_smp >= 9'(net_cnt)) ? net_cnt : FTQ_UCNT_W'(keep_smp);
      // **seen 置位**集合：窗口内所有未派发过的组（I-58/I-85）。
      // 收窄到"被截断的年轻后缀"会漏掉"比重定向组更老、却一条 uop 都没派发过"
      // 的组：它 cnt 恒 0，但 `ftq_ready` 要求 seen ⇒ 永不归还 ⇒ FTQ 窗口被钉死、
      // `alloc_ready=0`、取指冻结（实测 CoreMark i10：满窗 8/8、head=7、
      // seen[7]=0、ROB 空、ibuf 空，retired 卡在 1125）。
      // 窗口外的 id 仍然一个 bit 都不写：那是本拍刚为重定向目标分配、还没进
      // 寄存窗口的 tail（它的 uop 还在 ibuf，置 seen 会被提前归还）。
      ftq_flush_seen_set[g] = flush_valid && flush_mispredict && in_win && !ftq_seen_q[g];
      // 截断集合 = **窗口内全部组**：更老的组 `keep_ret` 算出来恒 ≥ cnt（没有 uop
      // 被截断），天然同值；旧实现只截断"年轻后缀"，于是更老组本拍退休的 uop
      // 没被扣掉 ⇒ cnt 永远多 1、回不到 0。
      ftq_flush_cnt[g]  = (!flush_valid || !flush_mispredict || !in_win)
                          ? ftq_cnt_eff[g]
                          : keep_clr;
      // TS-12h：本拍"整组被作废"的证据（比"派发关闭"更强：组内 uop 已全部离开
      // 流水线）。判据 = 该组**最老存活 tag 严格晚于分支 tag**（`d_ft < d_tl`）：
      // 由"退休严格按程序序"可证，若该组比分支更老则其存活 uop 数必 > 0（分支还
      // 活着 ⇒ 更老的都没退休）⇒ `tag_vld && cnt==0` 的组不可能更老，故这个条件
      // 精确刻画"整组在分支的错误路径上"。
      ftq_kill_now[g] = flush_valid && flush_mispredict && in_win &&
                        ftq_tag_vld_q[g] &&
                        (9'(d_tl) <= 9'd127) && (9'(d_ft) <= 9'd127) &&
                        (9'(d_ft) < 9'(d_tl));
    end
  end

  // 作废位（mispredict 整组截断）一旦置位，本代该组不再会有 uop 进来 ⇒ 与
  // `ftq_closed_d_q` 一起构成"派发窗口已关闭"的硬证据。
  // **不**采信 `ftq_kill_mask_i`：那是 core_top 按 `[from, tail)` 预测的作废集合，
  // 文件头已注明它与 FTQ 实际作废集合在"同拍归还"时可能差一组（id 被 FTQ 立刻
  // 复用）。把它当"整组已死"会提前归还一个刚被复用的新组（实测 i10 54.3M 拍
  // 触发 `miskill` 断言：kill range zeroes id 0 cnt=6 but 4 uops survive）。
  always_comb begin
    for (int g = 0; g < FTQ_N; g++)
      ftq_dead_next[g] = (flush_full_fire || ftq_rel_clr[g] || ftq_kill_mask_i[g] ||
                          ftq_id_new[g])
                         ? 1'b0
                         : (ftq_dead_q[g] | ftq_kill_now[g]);
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_dead_q <= '0;
    else        ftq_dead_q <= ftq_dead_next;
  end

  // ---- I-184 候选 1：exec 拍的可回收边界（`ftq_squash_*`）------------------
  //   与上面 `ftq_flush_cnt` 同一套 tag 数学（[tag_lo, tag_lo+cnt-1] 与截断点求交、
  //   clamp 到 cnt、扣掉本拍退休），只是 tag 来自**本拍**传入的
  //   `exec_squash_tag_i`（exec 拍）或广播的 `flush_tag`（T+1 前端拍，二者同拍时取
  //   更老的广播 tag = 截得更狠）。判据沿程序序单调，故"第一个存活数为 0 的组"就是
  //   零后缀 `[from, tail)` 的起点。
  //   安全性：这些组的**已派发且存活** uop 数为 0（`tag_vld=0` ⇒ 从未派发，或所有
  //   存活 uop 都 > tag ⇒ 本次截断全清），所以回收它们的 id 不会让"还有在飞 uop 的
  //   组"离开 FTQ 窗口，`sum(cnt)==0 ⇔ ROB 空` 的不变量保持（见 core_top 断言与
  //   `FTQ ledger` 断言）。
  function automatic logic [FTQ_UCNT_W-1:0] ftq_keep_after(input logic [7:0] tag, input int g);
    // C1：与 inline flush 数学同一恒等式（head 抵消），两处必须一致。
    automatic logic [7:0] tl_net = ftq_tag_vld_q[g]
                                   ? (ftq_tag_lo_q[g] + 8'(ftq_ret_pend_n[g]))
                                   : ftq_tag_lo_q[g];
    automatic logic [7:0] d_tl = tl_net - rob_head_ext_o[7:0];
    automatic logic [7:0] dl   = tag - tl_net;        // = d_ft − d_tl（模 256）
    automatic logic [8:0] keep = 9'd0;
    automatic logic [8:0] keep_smp;
    automatic logic [FTQ_UCNT_W-1:0] keep_clr;
    // C3′：与 inline flush 数学同一形式（见上注释）——两处必须一致。
    automatic logic [3:0] db = 4'(ftq_disp_pend_n[g]) + 4'(CORE_WIDTH) - 4'(ftq_ret_pend_n[g]);
    automatic logic [6:0] s7 = {1'b0, ftq_cnt_eff[g]} + {3'b0, db};
    automatic logic [FTQ_UCNT_W-1:0] net_cnt =
        (s7 < 7'(CORE_WIDTH)) ? FTQ_UCNT_W'(9'd0) : FTQ_UCNT_W'(s7 - 7'(CORE_WIDTH));
    if (ftq_tag_vld_q[g] && (9'(d_tl) <= 9'd127) && !dl[7])
      keep = 9'(dl) + 9'd1;
    keep_smp = ftq_tag_vld_q[g] ? keep : 9'd0;
    // R1-v3: same net-count clamp as the inline flush path.
    keep_clr = (keep_smp >= 9'(net_cnt)) ? net_cnt : FTQ_UCNT_W'(keep_smp);
    // 刀 G：账本按待记退休已是净值；回收边界问的是“本次截断 + 本拍退休都结束后还剩几条”
    // ⇒ 再扣本拍正在退休的条目（与旧口径逐拍同值，节奏不后移）。
    if (keep_clr >= ftq_ret_cur_n[g]) ftq_keep_after = 6'(keep_clr - ftq_ret_cur_n[g]);
    else                              ftq_keep_after = 6'd0;
  endfunction

  // ---- I-184-C：待记派发（R5 一拍滞后）的组能否算"本次截断后存活 0" ----------
  //   `keep_after` 的前提是"`tag_vld==0` ⇒ 本代从未派发 ⇒ ROB 里没有它的 uop"。
  //   R5 把这个前提打破了一拍：`seen/tag_vld` 被同一拍的重定向清零后，`disp_pend_n`
  //   仍记着上一拍刚派发的 uop（它们已在 ROB）。此时不能一律判死（会永久少记，
  //   I-184-B），也不能一律判活（`noid@redir` 增多、FTQ 满窗时重定向目标拿不到 id，
  //   asm9 CoreMark +3.8%）。正确判据 = **这些 uop 是否都严格落在本次截断范围内**：
  //     · `dp = uop_tag − squash_tag`；`dp[7]`（uop 更老）或 `dp==0`（同一 tag，kind=01
  //       截断保留 flush_tag 本身）⇒ 该 uop 存活 ⇒ 整组不能进死后缀；
  //     · 全部 `dp ∈ [1,127]`（严格更年轻）⇒ 这些 uop 与已派发的存活 uop 一样会被
  //       ROB 截断带走，组可以安全回收（账目当拍清零与 `!seen && !tvld` 的旧口径一致）。
  //   本拍**正在派发**进该组的 uop（`ftq_disp_hit`）不在此列：派发严格按程序序，而
  //   分支已在 exec/广播拍（比它早 ≥2 拍派发）⇒ 它们的 tag 必严格年轻于 `squash_tag`。
  function automatic logic ftq_pend_dead(input logic [7:0] tag,
                                         input logic [FTQ_ID_W-1:0] gid);
    automatic logic dead = 1'b1;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic [7:0] dp = ftq_disp_evt_tag_q[l] - tag;
      if (ftq_disp_evt_vld_q[l] && (ftq_disp_evt_id_q[l] == gid) &&
          (dp[7] || (dp == 8'd0)))
        dead = 1'b0;
    end
    ftq_pend_dead = dead;
  endfunction

  // 本拍"截断动作"与截断 tag：exec 拍用分支 rob_tag；广播拍用 flush_tag（两者同拍时
  // 取更老的广播 tag，见下）。提到模块级是为了让常开断言与 `[ftqchk]` 探针用**同一
  // 口径**复算存活数，而不是各自复制一份表达式。
  logic        ftq_squash_act;
  logic [7:0]  ftq_squash_tag;
  // 同拍两者都在时取**更老**的广播 tag（广播是上一拍 exec 的，程序序更老）
  assign ftq_squash_act = (flush_valid && flush_mispredict) || exec_squash_valid_i;
  assign ftq_squash_tag = (flush_valid && flush_mispredict) ? flush_tag : exec_squash_tag_i;

  always_comb begin
    ftq_squash_valid_o = 1'b0;
    ftq_squash_from_o  = '0;
    if (ftq_squash_act && (ftq_count_i != 4'd0)) begin
      // **从最年轻组往回扫，取"死后缀"的起点**（不是"最老的死组"）。
      //   `ftq_squash_from_o` 在 core_top 被展开成**整段后缀** `[from, tail)`（FTQ
      //   只能按 id 把后缀作废），因此必须逐组确认"本次截断后存活 uop 数为 0"：
      //   一旦遇到仍存活的组，后缀就到此为止（更老的组一律留在窗口里）。
      //
      //   为什么不能取"最老的死组"（旧写法）：`seen==0` 的组可以是 **I-103 的零 uop
      //   组**（64 B 行尾只含一条跨行 32 bit 指令，被 `stitch` 拼到下一组投递）——
      //   它比已派发的组**更老**，于是 `[from, tail)` 会把"截断后仍有存活 uop"的组
      //   一起带走：`ftq_kill_mask_i` 同拍把它们的 `cnt` 清零，而 ROB 里还留着这些
      //   uop ⇒ 账目永久少记（实测官方 coremark 每 run 1014/1049 次、泄漏约
      //   9k~10k 条 uop；泄漏后一旦前端有一段不派发，`sum(cnt)` 会走到 0 而 ROB
      //   非空 ⇒ `FTQ ledger` 断言连响 22 拍）。见 `[ftqchk]` 的 miskill/leak。
      //
      //   判据里的 `!seen && !tag_vld` 不可省：这两位置位即"已有 uop 派发进 ROB"，
      //   即使 `keep_after==0`（截断后存活 0）也要到下一拍（广播截断）才离开 ROB，
      //   提前清账会让 `sum(cnt)==0 ⇔ ROB 空` 在那一拍失去一致性。
      for (int k = FTQ_N - 1; k >= 0; k--) begin
        automatic logic [3:0] ord = 4'(k);
        automatic logic [FTQ_ID_W-1:0] id = FTQ_ID_W'({1'b0, (FTQ_DEPTH_W'(ftq_head_i[FTQ_DEPTH_W-1:0]) + FTQ_DEPTH_W'(k))});
        if (ord < ftq_count_i) begin
          // I-184-B/C：待记派发（R5 一拍滞后）的组只有在"这些 uop 全部落在本次截断
          // 范围内"时才可进死后缀（`ftq_pend_dead`）。一律排除会让后缀起点后移、
          // 满窗时重定向目标拿不到 id（asm9 +3.8%）；一律放行则会在 uop 存活时把
          // `cnt` 清零并让 `skip` 吞掉下一拍的补记 ⇒ 永久少记。
          if (!ftq_seen_q[id[FTQ_DEPTH_W-1:0]] && !ftq_tag_vld_q[id[FTQ_DEPTH_W-1:0]] &&
              ftq_pend_dead(ftq_squash_tag, id[FTQ_ID_W-1:0]) &&
              (ftq_keep_after(ftq_squash_tag, int'(id[FTQ_DEPTH_W-1:0])) == 6'd0)) begin
            ftq_squash_valid_o = 1'b1;
            ftq_squash_from_o  = id;
          end else begin
            break;      // 该组本次截断后仍有存活 uop ⇒ 后缀起点不可能更老
          end
        end
      end
    end
  end

  // ---- I-184：F3 改道作废的安全门（SIM/SYNTH 共用，组合逻辑）------------------
  //   `[f3_id, tail)` 里每一组都必须是"从未派发过 uop"的组；只要有一组
  //   `seen || tag_vld || cnt!=0 || 本拍派发/待记`，就判不安全 —— 该 id 已绕回，
  //   F3 手里的 id 指向的是老组，作废会丢在飞 uop 的账目。core_top 用它压住
  //   `ftq_redir_valid` 里的 F3 分量：不作废的组按正常归还（closed_d/退休）走。
  //   判据只用**寄存态**（seen/tag_vld/cnt_q + 上一拍派发事件的归并 `disp_pend_n`），
  //   不读本拍 `disp_hit`/`cnt_eff`：后两者由当拍派发（`iq_uop`）组合得出，而
  //   `iq_uop` 又经 FTQ 分配依赖 `ftq_redir_valid` —— 读它们会造出
  //   `disp_hit -> f3_kill_safe -> redir -> alloc -> disp_hit` 的组合环
  //   （Verilator UNOPTFLAT）。`seen` 覆盖"本代已派发过"，`disp_pend_n` 覆盖
  //   "上一拍派发还没入账"，足以挡住绕回 id。
  always_comb begin
    automatic logic [FTQ_CNT_W-1:0] off;
    off = FTQ_CNT_W'((FTQ_ID_W'(ftq_f3_kill_id_i) - FTQ_ID_W'(ftq_head_i))
                     & FTQ_ID_W'(FTQ_ENTRIES-1));
    ftq_f3_kill_safe_o = ftq_f3_kill_valid_i && (ftq_count_i != '0) && (off < ftq_count_i);
    for (int k = 0; k < FTQ_N; k++) begin
      automatic logic [FTQ_ID_W-1:0]   idw = FTQ_ID_W'(FTQ_ID_W'(ftq_f3_kill_id_i) + FTQ_ID_W'(k));
      automatic logic [FTQ_DEPTH_W-1:0] id = idw[FTQ_DEPTH_W-1:0];
      automatic logic [FTQ_CNT_W-1:0]   rel = FTQ_CNT_W'(FTQ_ID_W'(idw) - FTQ_ID_W'(ftq_f3_kill_id_i));
      if (ftq_f3_kill_safe_o && (rel < (FTQ_CNT_W'(ftq_count_i) - off))) begin
        if (ftq_seen_q[id] || ftq_tag_vld_q[id] || (ftq_cnt_q[id] != '0) ||
            (ftq_disp_pend_n[id] != '0))
          ftq_f3_kill_safe_o = 1'b0;
      end
    end
  end
`ifndef SYNTHESIS
  // ---- I-184 候选 1 常开断言：提前回收的**唯一前提**（整段逐组检查）--------
  //   回收 `[ftq_squash_from, tail)` 的安全性要求**区间内每一组**都满足"ROB 里没有
  //   它的在飞 uop"且"本次截断后存活 uop 数为 0"：
  //     · `seen==0`（且 `tag_vld==0`）：从未派发 ⇒ ROB 无在飞项（I-103 零 uop 组也满足）；
  //     · `keep_after(ftq_squash_tag) == 0`：截断后存活数为 0。
  //   只检查边界组（旧写法）漏掉了"零 uop 组把存活后缀带进杀区"这一类：边界组自己
  //   是 `seen=0`，但它**更年轻的**被杀组可能还有在飞 uop（实测 1014/1049 次/run，
  //   泄漏 9k~10k 条 uop）。因此在时钟沿把区间内每一组都钉死。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && ftq_squash_valid_o) begin
      // ① 边界组必须在窗口内（`redir_stale` 的"保守整窗作废"路径在此不可达）
      if (!((FTQ_CNT_W'((ftq_squash_from_o[FTQ_DEPTH_W-1:0] - ftq_head_i[FTQ_DEPTH_W-1:0])
                        & FTQ_DEPTH_W'(FTQ_ENTRIES-1))) < ftq_count_i))
        $error("rename: I-184 squash boundary id %0d is outside the FTQ window (head %0d count %0d)",
               ftq_squash_from_o, ftq_head_i, ftq_count_i);
      // ② 区间 = [from, head+count)：逐组要求"无在飞 uop + 截断后存活 0"
      for (int k = 0; k < FTQ_N; k++) begin
        automatic logic [FTQ_ID_W-1:0] id = FTQ_ID_W'({1'b0, FTQ_DEPTH_W'(ftq_head_i) + FTQ_DEPTH_W'(k)});
        automatic logic [FTQ_CNT_W-1:0] oid = FTQ_CNT_W'((id[FTQ_DEPTH_W-1:0] - ftq_head_i[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));   // 窗口内偏移
        automatic logic [FTQ_CNT_W-1:0] off = FTQ_CNT_W'((ftq_squash_from_o[FTQ_DEPTH_W-1:0] - ftq_head_i[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
        automatic logic [FTQ_CNT_W-1:0] rel = FTQ_CNT_W'((id[FTQ_DEPTH_W-1:0] - ftq_squash_from_o[FTQ_DEPTH_W-1:0]) & FTQ_DEPTH_W'(FTQ_ENTRIES-1)); // 距边界
        automatic logic [FTQ_CNT_W-1:0] len = FTQ_CNT_W'(ftq_count_i) - off;   // 后缀长度 1..8
        if ((oid < ftq_count_i) && (rel < len)) begin
          if (ftq_seen_q[id[FTQ_DEPTH_W-1:0]] || ftq_tag_vld_q[id[FTQ_DEPTH_W-1:0]])
            $error("rename: I-184 squash range id %0d (from %0d, head %0d count %0d) already dispatched uops - they are still in ROB, early reclaim would break the FTQ ledger",
                   id, ftq_squash_from_o, ftq_head_i, ftq_count_i);
          else if (ftq_keep_after(ftq_squash_tag, int'(id[FTQ_DEPTH_W-1:0])) != 6'd0)
            $error("rename: I-184 squash range id %0d survives this truncation (keep=%0d, tag %0d) - early reclaim would drop live ledger entries",
                   id, ftq_keep_after(ftq_squash_tag, int'(id)), ftq_squash_tag);
        end
      end
    end
  end

  // ---- A2：任何"清账拍"都必须有 ROB 同步清 / 合法 squash 覆盖 ---------------
  //   `ftq_kill_mask_i` 会把被选中组的 `cnt` 直接清零（本文件 `ftq_cnt_q` 的更新式）。
  //   允许的情形只有两种：
  //     · `flush_full_fire`（整冲刷）：ROB 同拍收到同一组 `flush_valid/kind=10`，
  //       时钟沿后只剩本拍退休组 ⇒ 不需要额外前提；
  //     · 本拍存在截断动作（`ftq_squash_act`）且该组截断后存活 uop 数为 0
  //       （这些 uop 会在本拍/下一拍离开 ROB）。
  //   其余组合（尤其"提前回收边界把还有在飞 uop 的组带走"）会让"组离开 FTQ 窗口、
  //   其 uop 仍在 ROB"，`sum(cnt)` 从此少记 ⇒ 这里在时钟沿钉死。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && !flush_full_fire && (|ftq_kill_mask_i) && ftq_squash_act) begin
      for (int g = 0; g < FTQ_N; g++) begin
        automatic logic [FTQ_UCNT_W-1:0] keep = ftq_keep_after(ftq_squash_tag, g);
        if (ftq_kill_mask_i[g] && (ftq_cnt_eff[g] != 6'd0) && (keep != 6'd0))
          $error("rename: kill range zeroes id %0d cnt=%0d but %0d uop(s) survive truncation at tag %0d - ledger leak (miskill)",
                 g, ftq_cnt_eff[g], keep, ftq_squash_tag);
        // I-184-C（可失败判据）：待记派发（`disp_pend != 0`）的组被清零时，这些 uop
        // 必须**全部**落在本次截断范围内；只要还有一条存活，下一拍 `skip` 会吞掉它的
        // 补记 ⇒ 它仍在 ROB 而 `sum(cnt)` 永久少记。注入"扫描不查待记派发"即必响。
        if (ftq_kill_mask_i[g] && (ftq_disp_pend_n[g] != 6'd0) &&
            !ftq_pend_dead(ftq_squash_tag, FTQ_ID_W'(g)))
          $error("rename: kill range zeroes id %0d with %0d pending dispatch event(s) surviving the truncation at tag %0d - ledger leak",
                 g, ftq_disp_pend_n[g], ftq_squash_tag);
      end
    end
  end
`endif

  // ROB 空 ⇒ 任何"已派发未退休"计数都不可能还大于 0：剩下的必然是部分冲刷
  // （mispredict）留下的陈旧计数。
  // 这些组永远不会满足 n==0，会把 FTQ 窗口占满 → f1_hold → 取指停摆 →
  // IBUF 空 → 译码停 → 死锁（实测 CoreMark 0x80003520 处）。ROB 空时清掉它们
  // 是安全且精确的：正在派发的组由 ftq_disp_hit / ftq_closed_d_q 排除。
  always_comb begin
    ftq_rel_set = ftq_ready & ~ftq_kill_mask_i;
    // 只归还 FTQ 的 head（window 最老组）：FTQ 只接受 rel_id == head 的脉冲，
    // 因此按程序序逐组归还既不会丢脉冲，也不会在乱序 id 上反复重发卡死。
    //
    // I-151（归还 ↔ 作废互斥）：`ftq_kill_mask_i` 是 FTQ 本拍实际作废集合的
    // **单一真源**（`openpif_ftq.redir_kill_mask_o`）。这里用 `& ~kill_mask`
    // 把"本拍要被作废的组"从归还集合里剔掉，从而保证：
    //   `kill_mask ∩ {本拍归还的组} == ∅`
    // 这条互斥是整条链的关键：head 同时出现在掩码里只可能是**整窗作废**
    // （stale redirect / flush_all，此时掩码从 head 起），而那种情形下 FTQ 会把
    // 归还顺延（`rel_defer`）或整体清窗 —— 若这里仍发脉冲，FTQ 侧会把"已作废
    // 组"与"已归还组"记成同一代，rename 的 `cnt` 与 ROB 在飞项错位（I-151 的
    // cnt>0 窗口外组）。断言在下面 `ftq_rel_valid_o` 处逐拍钉住。
    ftq_rel_valid_o = ftq_rel_set[ftq_head_i[FTQ_DEPTH_W-1:0]];
    ftq_rel_id_o    = ftq_head_i;
    ftq_rel_clr = '0;
    if (ftq_rel_valid_o) ftq_rel_clr[ftq_rel_id_o[FTQ_DEPTH_W-1:0]] = 1'b1;
    ftq_rel_mask_o = ftq_rel_set;
  end

`ifndef SYNTHESIS
  // ---- I-151 常开断言：`kill_mask ∩ post_return_valid == ∅` ---------------
  //   "post_return_valid" = 本拍真正交给 FTQ 的归还脉冲（`ftq_rel_valid_o`）。
  //   两者相交意味着同一组在同一拍既被作废又被归还：FTQ 只执行其中一条
  //   （作废删窗口 / 归还推 head），另一条在 rename 侧已经把该组的 `seen/cnt/
  //   closed_d/tag_vld` 清掉 ⇒ 该组剩余的在飞 uop 无账（`sum(cnt)` 与 ROB 失配）。
  //   这里用**两套检查**：SVA（VCS / 形式）/ 时钟沿 `$error`（任何仿真器恒开）。
  //   反证：把 `ftq_rel_set` 里的 `& ~ftq_kill_mask_i` 删掉（单元 TB 的 F6/F7
  //   覆盖该变异），本断言立即响。
  always_ff @(posedge clk_i) begin
    if (rst_n && ftq_rel_valid_o && ftq_kill_mask_i[ftq_rel_id_o[FTQ_DEPTH_W-1:0]])
      $error("rename: I-151 group %0d returned and killed in the same cycle (mask=%b head=%0d count=%0d)",
             ftq_rel_id_o, ftq_kill_mask_i, ftq_head_i, ftq_count_i);
  end
  for (genvar g_i151 = 0; g_i151 < FTQ_N; g_i151++) begin : gen_i151_rel_excl
    assert property (@(posedge clk_i) disable iff (!rst_n)
        (ftq_rel_valid_o && (ftq_rel_id_o == FTQ_ID_W'(g_i151))) |-> !ftq_kill_mask_i[g_i151])
      else $error("rename: I-151 release/kill overlap on group %0d", g_i151);
  end
`endif

`ifndef SYNTHESIS
  // ---- I-85：FTQ 回收活性断言 -------------------------------------------
  // 满窗（8/8）+ ROB 空 + 本拍无译码输入（ibuf 空）⇒ 窗口里不可能还有存活 uop，
  // head 组必须在下拍归还。连续 `FTQ_LIVE_N` 拍都不归还就说明账目泄漏（例如
  // seen 永不置位），`ftq_alloc_ready=0` 会让取指静默冻结（实测 CoreMark i10：
  // 满窗、head=7、seen[7]=0、ROB 空、ibuf 空，retired 卡在 1125）。这里直接
  // 报错，让同类泄漏在单测/冒烟里 1 秒内暴露，而不是等到跑完几百万拍。
  // 只在"真的什么都没有"时计数：有 dec 输入或 ROB 非空都属于正常工作区间。
  // 0..16 拍的"仍无归还"计数（与 lane 宽度无关，固定 6 bit）
  localparam logic [5:0] FTQ_LIVE_N = 6'd16;
  logic [5:0] ftq_live_streak_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n)
      ftq_live_streak_q <= '0;
    else if ((ftq_count_i == 4'd8) && (rob_count_o == 9'd0) &&
             (dec_valid_i == '0) && !ftq_rel_valid_o)
      ftq_live_streak_q <= (ftq_live_streak_q == FTQ_LIVE_N) ? FTQ_LIVE_N
                                                             : (ftq_live_streak_q + 6'd1);
    else
      ftq_live_streak_q <= '0;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && (ftq_live_streak_q == FTQ_LIVE_N))
      $error("rename: FTQ full 8/8 with empty ROB/IBUF for %0d cycles (head id %0d seen=%b cnt=%0d) - FTQ release accounting leak",
             FTQ_LIVE_N, ftq_head_i, ftq_seen_q[ftq_head_i[FTQ_DEPTH_W-1:0]], ftq_cnt_eff[ftq_head_i[FTQ_DEPTH_W-1:0]]);
  end
  // ---- I-103：结构不变量「占用数 == 在飞组数」-----------------------------
  // ① **零 uop 组的活性**：head 组从未派发（`seen=0`）而窗口内更年轻的组已派发
  //    ⇒ 由"派发严格按程序序"可判定 head 组一条 uop 都没有（I-103 的零 uop 组），
  //    必须在当拍归还，否则满窗 → f1_hold → 取指冻结（死锁种子）。
  // ② **占空 ↔ 在飞**：`sum(cnt)`（账目里"已派发未退休"的 uop 数）为 0 与 ROB 空
  //    必须同时成立。允许 FTQ_CNT_N 拍过渡（ROB 变空那一拍账目下一拍才清；全冲刷
  //    同拍清）。持续不成立就说明有组多记/漏记。
  //    只断言 0 ↔ 0 的等价、不断言逐拍数值相等：`ftq_id` 是 3 bit 无 epoch，
  //    "某组的 cnt 属于窗口内哪一代"在跨代复用后无法从 ROB tag 反推，逐值相等
  //    需要改集成层（加宽 id 或 mask），不在本模块账目范围内。
  //    （I-151 已把 `ftq_kill_mask_i` 收敛为 FTQ 的单一真源输出 `redir_kill_mask_o`：
  //     它与 FTQ 本拍实际作废集合逐位相同，不再是"可能差一组"的两份实现；本拍
  //     归还的组一定落在掩码之外，见下方 `ftq_rel_valid_o` 的常开断言。）
  localparam logic [FTQ_CNT_W-1:0] FTQ_CNT_N = FTQ_CNT_W'(FTQ_ENTRIES);
  logic [FTQ_CNT_W-1:0] ftq_cnt_bad_q;
  logic [8:0] ftq_cnt_sum;
  always_comb begin
    ftq_cnt_sum = 9'd0;
    for (int g = 0; g < FTQ_N; g++) ftq_cnt_sum = ftq_cnt_sum + 9'(ftq_cnt_eff[g]);
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n)
      ftq_cnt_bad_q <= '0;
    else if ((ftq_cnt_sum == 9'd0) != (rob_count_o == 9'd0))
      ftq_cnt_bad_q <= (ftq_cnt_bad_q == FTQ_CNT_N) ? FTQ_CNT_N : (ftq_cnt_bad_q + 4'd1);
    else
      ftq_cnt_bad_q <= '0;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      // 只在"本拍仍然不成立 + 已持续 N 拍"时报：过渡拍（ROB 刚空、账目下一拍才清）
      // 恰好落在计数满格的同一拍时不能误报。
      if ((ftq_cnt_bad_q == FTQ_CNT_N) &&
          ((ftq_cnt_sum == 9'd0) != (rob_count_o == 9'd0)))
        $error("rename: FTQ ledger: sum(cnt)=%0d vs ROB in-flight %0d for %0d cycles - occupancy != in-flight uops",
               ftq_cnt_sum, rob_count_o, FTQ_CNT_N);
      // 零 uop 组的 head 必须归还。本拍 head 正在派发时它不空，不适用。
      // TS-12h：证据由 `ftq_young_seen`（seen 口径，含 I-58 预置）换成
      // `ftq_closed_d_q`（只由真实派发置位）。零 uop 组恒有 cnt_q==0 且无退休 ⇒
      // 一旦 closed_d 置位，下一拍 `ftq_ready` 必成立。
      // I-184 代界：本拍才进入窗口的 head 组有一拍宽限（`ftq_id_new`）——
      // 此时 `closed_d` 可能还是上一代的残值，N-代组也可能还没拿到任何 uop，
      // 与"零 uop 组该归还"是两回事；下一拍代清零已把 closed_d 清掉。
      if ((ftq_count_i != '0) && !ftq_seen_q[ftq_head_i[FTQ_DEPTH_W-1:0]] &&
          !ftq_disp_hit[ftq_head_i[FTQ_DEPTH_W-1:0]] &&
          !ftq_id_new[ftq_head_i[FTQ_DEPTH_W-1:0]] &&
          ftq_closed_d_q[ftq_head_i[FTQ_DEPTH_W-1:0]] && !ftq_idle_ok &&
          !((ftq_rel_valid_o && (ftq_rel_id_o == ftq_head_i)) ||
            ftq_kill_mask_i[ftq_head_i[FTQ_DEPTH_W-1:0]]))
        $error("rename: FTQ ledger: zero-uop head group (id %0d, younger_disp=%b) not released while younger group dispatched",
               ftq_head_i, ftq_young_seen);
    end
  end

  // =====================================================================
  // [ftqchk] FTQ 账目常驻探针（SIM-only；**计数器常开**，打印由 `+ftqchk` 打开）
  //
  //   固定输出行（ftqledg / loopbrk / l1d2 三个分支逐字对比，取 run 结束那行终值）：
  //     [ftqchk] miskill=N leak=U episode=E episode_max=M noid=N
  //   · miskill    : "清账拍"里存在被杀组 `keep_after(squash_tag)!=0`（本次截断后仍有
  //                  存活 uop）的次数 —— 每发生一次就是一次账目少记；
  //   · leak       : 上述事件累计少记的 uop 数 Σ min(cnt, keep_after)；
  //   · episode    : `(sum(cnt)==0) != (rob_count_o==0)` 的**连续段个数**；
  //   · episode_max: 这些段里最长的持续拍数（≥ 8 就会响 `FTQ ledger` 断言）；
  //   · noid       : 重定向拍（exec / 广播 mispredict）窗口满（8 组）且**没有**可提前
  //                  回收的死后缀 ⇒ 目标组当拍拿不到 id 的次数（id 饥饿 `noid@redir`）。
  //
  //   修前基线（官方 coremark，本地 Verilator）：miskill≈1014/1049、leak≈9k~10k、
  //   episode≥127、episode_max=5；修复后应全 0。计数器不引入任何时序路径（`ifndef
  //   SYNTHESIS`），打印默认关（`+ftqchk` 才开），不改变既有证据的日志。
  // =====================================================================
  logic        ftqchk_en;
  logic [31:0] ftqchk_cyc_q;
  logic [63:0] ftqchk_miskill_q, ftqchk_leak_q, ftqchk_episode_q, ftqchk_noid_q;
  logic [63:0] ftqchk_eplen_q, ftqchk_epmax_q;
  logic        ftqchk_mismatch_q;
  logic        ftqchk_mismatch, ftqchk_ep_ev;
  logic        ftqchk_miskill_ev, ftqchk_noid_ev;
  logic [8:0]  ftqchk_leak_ev;
  logic [63:0] ftqchk_eplen_nxt, ftqchk_epmax_nxt;
  logic [63:0] ftqchk_miskill_p, ftqchk_leak_p, ftqchk_episode_p, ftqchk_noid_p;

  assign ftqchk_mismatch = ((ftq_cnt_sum == 9'd0) != (rob_count_o == 9'd0));
  assign ftqchk_ep_ev    = ftqchk_mismatch && !ftqchk_mismatch_q;

  always_comb begin
    // 一次"清账拍"里被判死的组中，凡是"截断后仍有存活 uop"的就是少记。
    ftqchk_miskill_ev = 1'b0;
    ftqchk_leak_ev    = 9'd0;
    if (ftq_squash_act && (|ftq_kill_mask_i)) begin
      for (int g = 0; g < FTQ_N; g++) begin
        automatic logic [FTQ_UCNT_W-1:0] keep = ftq_keep_after(ftq_squash_tag, g);
        if (ftq_kill_mask_i[g] && (ftq_cnt_eff[g] != 6'd0) && (keep != 6'd0)) begin
          ftqchk_miskill_ev = 1'b1;
          ftqchk_leak_ev    = ftqchk_leak_ev +
                              ((ftq_cnt_eff[g] < keep) ? 9'(ftq_cnt_eff[g]) : 9'(keep));
        end
      end
    end
    // 重定向当拍满窗且无死后缀 ⇒ 目标组拿不到 id
    ftqchk_noid_ev = ftq_squash_act && (ftq_count_i == 4'(FTQ_N)) && !ftq_squash_valid_o;
    // episode 长度与历史最大值（本拍的值）
    ftqchk_eplen_nxt = ftqchk_mismatch ? (ftqchk_eplen_q + 64'd1) : 64'd0;
    ftqchk_epmax_nxt = (ftqchk_eplen_nxt > ftqchk_epmax_q) ? ftqchk_eplen_nxt
                                                           : ftqchk_epmax_q;
    // 打印用（含本拍增量）
    ftqchk_miskill_p = ftqchk_miskill_q + 64'(ftqchk_miskill_ev);
    ftqchk_leak_p    = ftqchk_leak_q    + 64'(ftqchk_leak_ev);
    ftqchk_episode_p = ftqchk_episode_q + 64'(ftqchk_ep_ev);
    ftqchk_noid_p    = ftqchk_noid_q    + 64'(ftqchk_noid_ev);
  end

  initial begin
    ftqchk_en = 1'b0;
    if ($test$plusargs("ftqchk")) ftqchk_en = 1'b1;
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftqchk_cyc_q        <= '0;
      ftqchk_miskill_q    <= '0;
      ftqchk_leak_q       <= '0;
      ftqchk_episode_q    <= '0;
      ftqchk_noid_q       <= '0;
      ftqchk_eplen_q      <= '0;
      ftqchk_epmax_q      <= '0;
      ftqchk_mismatch_q   <= 1'b0;
    end else begin
      ftqchk_cyc_q      <= ftqchk_cyc_q + 32'd1;
      ftqchk_mismatch_q <= ftqchk_mismatch;
      ftqchk_miskill_q  <= ftqchk_miskill_p;
      ftqchk_leak_q     <= ftqchk_leak_p;
      ftqchk_episode_q  <= ftqchk_episode_p;
      ftqchk_noid_q     <= ftqchk_noid_p;
      ftqchk_eplen_q    <= ftqchk_eplen_nxt;
      ftqchk_epmax_q    <= ftqchk_epmax_nxt;
      if (ftqchk_en && (ftqchk_miskill_ev || ftqchk_ep_ev || ftqchk_noid_ev))
        $display("[ftqchk] miskill=%0d leak=%0d episode=%0d episode_max=%0d noid=%0d",
                 ftqchk_miskill_p, ftqchk_leak_p, ftqchk_episode_p, ftqchk_epmax_nxt,
                 ftqchk_noid_p);
      else if (ftqchk_en && (ftqchk_cyc_q[16:0] == 17'h0FFFF))
        $display("[ftqchk] miskill=%0d leak=%0d episode=%0d episode_max=%0d noid=%0d",
                 ftqchk_miskill_p, ftqchk_leak_p, ftqchk_episode_p, ftqchk_epmax_nxt,
                 ftqchk_noid_p);
    end
  end

  // run 结束的终值（`rg '\[ftqchk\]' | tail -1`）。`final` 在 VCS / Verilator 都支持。
  // 只打**寄存**值：`_p` 是含本拍增量的组合值，在 `final` 里可能被再加一次。
  final begin
    if (ftqchk_en)
      $display("[ftqchk] miskill=%0d leak=%0d episode=%0d episode_max=%0d noid=%0d",
               ftqchk_miskill_q, ftqchk_leak_q, ftqchk_episode_q, ftqchk_epmax_q,
               ftqchk_noid_q);
  end

  // ---- I-184 取证探针（SIM-only；`+i184dbg` 打开，缺省零打印）--------------
  //   每次"清账/截断"留一份可离线判读的现场：清账来源（广播 mispredict / exec /
  //   整窗）、截断 tag、FTQ 窗口、kill mask、ROB 占用，以及逐组
  //   `cnt / keep_after / tag_vld / seen / tag_lo / 待记派发 / 待记退休 / 本拍退休`。
  //   用途：I-184/I-196 类台账事件的定位（详见 `core_top` 的 `ftq_flush_all` 注释）。
  logic i184_dbg_en;
  initial begin
    i184_dbg_en = 1'b0;
    if ($test$plusargs("i184dbg")) i184_dbg_en = 1'b1;
  end
  logic [FTQ_N-1:0][FTQ_UCNT_W-1:0] i184_dbg_keep;
  always_comb begin
    for (int g = 0; g < FTQ_N; g++) i184_dbg_keep[g] = ftq_keep_after(ftq_squash_tag, g);
  end
  // 停滞看门狗（SIM-only）：FTQ 满 + ROB 计数连续 512 拍不变 ⇒ 打一次全窗口账目。
  // 用来抓「FTQ cnt=8 满 / IQ 空 / retire 不涨」的现场（I-184 合流死锁）。
  logic [9:0] i184_stall_q;
  logic [8:0] i184_stall_rob_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      i184_stall_q     <= '0;
      i184_stall_rob_q <= '0;
    end else begin
      i184_stall_rob_q <= rob_count_o;
      if ((ftq_count_i == 4'(FTQ_N)) && (rob_count_o == i184_stall_rob_q))
        i184_stall_q <= (i184_stall_q == 10'h3ff) ? 10'h3ff : (i184_stall_q + 10'd1);
      else
        i184_stall_q <= '0;
    end
  end
  logic i184_dbg_evt;
  // 账目/ROB 失配拍也打（含过渡拍）：live 段长 > 阈值即断言，打印能看到失配期间
  // 的真实窗口与逐组 cnt —— 用来区分「窗口空 / 窗口在但 cnt 全 0」。
  logic i184_dbg_mism;
  assign i184_dbg_mism = ((ftq_cnt_sum == 9'd0) != (rob_count_o == 9'd0));
  assign i184_dbg_evt = (|ftq_kill_mask_i) || ftq_squash_act || flush_full_fire ||
                        ftq_squash_valid_o || i184_dbg_mism ||
                        (|ftq_id_new) || (|ftq_ghost_clr);
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && i184_dbg_en && (i184_dbg_evt ||
        ((ftq_count_i == 4'(FTQ_N)) && (i184_stall_q == 10'h3ff) &&
         (rob_count_o == i184_stall_rob_q)))) begin
      $display("[i184] t=%0t FV=%b FM=%b FT=%0d ESV=%b EST=%0d ACT=%b TAG=%0d SF=%b FROM=%0d HEAD=%0d CNT=%0d KM=%02x ROB=%0d RH=%0d SUM=%0d",
               $time, flush_valid, flush_mispredict, flush_tag,
               exec_squash_valid_i, exec_squash_tag_i,
               ftq_squash_act, ftq_squash_tag, ftq_squash_valid_o, ftq_squash_from_o,
               ftq_head_i, ftq_count_i, ftq_kill_mask_i, rob_count_o, rob_head_ext_o[7:0],
               ftq_cnt_sum);
      for (int g = 0; g < FTQ_N; g++)
        $display("[i184]   g%0d cnt=%0d keep=%0d tvld=%b seen=%b taglo=%0d dpend=%0d rpend=%0d rcur=%0d",
                 g, ftq_cnt_eff[g], i184_dbg_keep[g], ftq_tag_vld_q[g], ftq_seen_q[g],
                 ftq_tag_lo_q[g], ftq_disp_pend_n[g], ftq_ret_pend_n[g], ftq_ret_cur_n[g]);
    end
  end

  // ---- I-184 取证：mispredict 拍"窗口外仍带待记事件"的组 -------------------
  //   这类组不会被截断写覆盖（`ftq_flush_cnt` 对窗口外恒等于 `cnt_eff`）；若账本
  //   游走又被 `ftq_skip` 旁路，它们的事件会被丢弃、计数永久偏移（代界泄漏）。
  function automatic logic i184_in_win(input logic [FTQ_DEPTH_W-1:0] h,
                                       input logic [FTQ_CNT_W-1:0] c,
                                       input logic [2:0] g);
    automatic logic [FTQ_CNT_W-1:0] off =
        FTQ_CNT_W'((FTQ_DEPTH_W'(g) - h) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
    i184_in_win = (c != '0) && (off < c);
  endfunction
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && i184_dbg_en && flush_valid && flush_mispredict) begin
      for (int g = 0; g < FTQ_N; g++)
        if (!i184_in_win(ftq_head_i[FTQ_DEPTH_W-1:0], ftq_count_i, 3'(g)) &&
            (ftq_seen_q[g] || (ftq_disp_pend_n[g] != '0)))
          $display("[i184mp] t=%0t g=%0d win=%0d/%0d skip=%b c=%0d cntq=%0d dpend=%0d rpend=%0d rcur=%0d v=%b l=%0d seen=%b",
                   $time, g, ftq_head_i, ftq_count_i, ftq_skip_q[g],
                   ftq_cnt_eff[g], ftq_cnt_q[g], ftq_disp_pend_n[g],
                   ftq_ret_pend_n[g], ftq_ret_cur_n[g], ftq_tag_vld_q[g],
                   ftq_tag_lo_q[g], ftq_seen_q[g]);
    end
  end
`endif

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_cnt_q    <= '0;
      ftq_tag_lo_q <= '0;
      ftq_seen_q   <= '0;
      ftq_tag_vld_q <= '0;
      ftq_idle_streak_q <= 3'd0;
    end else begin
      if (ftq_rob_idle && (dec_valid_i == '0))
        ftq_idle_streak_q <= (ftq_idle_streak_q == 3'd7) ? 3'd7
                                                        : (ftq_idle_streak_q + 3'd1);
      else
        ftq_idle_streak_q <= 3'd0;
      // 全截断（trap / fence.i / 串行同步）后 ROB 必为空、FTQ 窗口亦被
      // flush_all 清空 ⇒ 计数/seen 归零；部分截断（mispredict）由本文件的
      // tag 区间判定 + ftq_kill_mask_i 精确清除（见上面的注释）。
      // 组首 tag：`ftq_first`（新组首条派发）时采样；之后随退休**前移**，保持
      // "最老存活 uop 的 tag"语义——冲刷截断要用它算存活条数（I-103）。
      for (int g = 0; g < FTQ_N; g++) begin
        if (ftq_first[g])
          ftq_tag_lo_q[g] <= ftq_lo_tag[g];
        else if (ftq_ret_pend_n[g] != '0)
          ftq_tag_lo_q[g] <= ftq_tag_lo_q[g] + 8'(ftq_ret_pend_n[g]);
      end
      for (int g = 0; g < FTQ_N; g++) begin
        // I-58：mispredict 的计数截断只作用于 FTQ 窗口内的组（`ftq_flush_cnt`
        // 对窗口外/非 mispredict 拍恒等于 `ftq_cnt_eff`），窗口外的 id 状态不动。
        ftq_cnt_q[g]  <= (flush_full_fire || ftq_kill_mask_i[g] || ftq_id_new[g])
                         ? 6'd0
                         : ((flush_valid && flush_mispredict &&
                             (ftq_seen_q[g] || (ftq_disp_pend_n[g] != '0)))
                            ? ftq_flush_cnt[g]
                            // R1 精确守卫：ROB 空 + cnt 非零时，只有"待记退休**完全**
                            // 解释不了这个非零计数"（cnt_eff > pend）才是幽灵；cnt_eff ≤ pend
                            // ⇒ 下一拍游走必然把它减到 0（事件延迟恒 1 拍，见装载拍注释）。
                            : (ftq_ghost_clr[g] ? 6'd0 : ftq_cnt_eff[g]));
        ftq_seen_q[g] <= (flush_full_fire || ftq_kill_mask_i[g] || ftq_rel_clr[g] ||
                          ftq_id_new[g]) ? 1'b0
                         : (ftq_seen_q[g] | ftq_disp_hit[g] | ftq_flush_seen_set[g]);
      // tag_lo 不变式维护：本代"全灭"（截断后存活 0 / ROB 空清账）时必须终结
      // 本代（tvld 清 0），否则 tag_lo 钉死在死 tag 上；同 id 重填后
      // `ftq_first=f && !tvld` 不再采样，下一轮 flush 的 keep 数学用死 tag
      // 算出 keep=0（→幽灵退休）或虚高存活数（→僵尸账本/提前归还）。
      // 实证：ISA_AMO@1406（tlo=114 回绕 keep=0 清掉 15 条活项）、
      // i10 RING@33524（tlo=0x27 → keep=0 清掉 11 条活账，4 条幽灵退休）。
      // 部分截断（ftq_flush_cnt[g]!=0）不需要动：存活的是旧代前缀，
      // tag_lo 仍指最老存活项，语义未破。
      ftq_tag_vld_q[g] <= (flush_full_fire || ftq_kill_mask_i[g] || ftq_rel_clr[g] ||
                           ftq_id_new[g] ||
                           (flush_valid && flush_mispredict && ftq_seen_q[g] &&
                            (ftq_flush_cnt[g] == 6'd0)) ||
                           ftq_ghost_clr[g])
                          ? 1'b0
                          : (ftq_tag_vld_q[g] | ftq_disp_hit[g]);
      end
    end
  end


`ifndef SYNTHESIS
  // =====================================================================
  // [ftq-ledger] 本代终结的机制级不变式（GhostRetire 修复的永久守护）
  //
  // 触发条件 = "全灭截断"：mispredict 广播、本组在 FTQ 窗口内、且截断后存活
  // 数为 0（`ftq_flush_cnt==0`），且不是整冲刷 / kill_mask 路径（那两条本来就
  // 清 tvld）。此时本代再无存活 uop ⇒ 次拍必须 `ftq_tag_vld_q[g]==0`，否则
  // `ftq_tag_lo_q[g]` 钉死在死 tag 上、同 id 重填不再采样 ⇒ 下一轮 keep 数学
  // 用死 tag 误清活账（幽灵退休）/虚高（僵尸账本）。实证与机制见
  // `wt/GhostRetire/reports/experiment/ghost_retire_diagnosis.md` §3/§5。
  //
  // 两种形式并存（同一判据，不是两套逻辑）：
  //   · `assert property`（SVA，VCS 默认检查 / 形式工具；仿真器需 --assert 才查）
  //   · 时钟沿 `$error`（默认不检查 concurrent assertion，故必须有一条恒生效的
  //     等价判据；本文件其余不变式也是这个风格）
  // =====================================================================
  logic [FTQ_N-1:0] ftq_allDead_now, ftq_allDead_q;
  always_comb begin
    for (int g = 0; g < FTQ_N; g++)
      ftq_allDead_now[g] = flush_valid && flush_mispredict && ftq_seen_q[g] &&
                           (ftq_flush_cnt[g] == 6'd0) &&
                           !flush_full_fire && !ftq_kill_mask_i[g];
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_allDead_q <= '0;
    else        ftq_allDead_q <= ftq_allDead_now;
  end

  // 判据只有一条（`ftq_allDead_q` = 上拍发生了全灭截断），两种检查形式：
  //   · SVA `|->`（VCS / 形式工具；Verilator 5 也检查）
  //   · 时钟沿 `$error`（保证任何仿真器 / 任何 flag 组合下都生效；本文件其余
  //     不变式都是这个风格）
  // 取证构建（`-DFTQ_LEDGER_NO_INV`）关掉这两条检查才能跑完全程：$error 会让
  // 仿真 $stop，而"变异反证"需要的正是"去掉修复后继续跑到出现幽灵退休"。
  // 默认（不带宏）恒开，unit / core / official / VCS 全部生效。
`ifndef FTQ_LEDGER_NO_INV
  for (genvar g_ = 0; g_ < FTQ_N; g_++) begin : gen_ftq_tvld_term
    assert property (@(posedge clk_i) disable iff (!rst_n)
        ftq_allDead_q[g_] |-> !ftq_tag_vld_q[g_])
      else $error("rename: [ftq-ledger] group %0d not terminated after all-dead truncation (tag_lo pinned on a dead tag)", g_);
  end
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int g = 0; g < FTQ_N; g++)
        if (ftq_allDead_q[g] && ftq_tag_vld_q[g])
          $error("rename: [ftq-ledger] group %0d keeps tag_vld after all-dead truncation - tag_lo stays pinned on a dead tag (ghost retire / zombie ledger)", g);
    end
  end
`endif

  // 观测：`ftq_rob_idle` 兜底清账次数（ROB 空 ⇒ 陈旧计数清零，见上面 ftq_cnt_q
  // 更新式；每个被清的非零组算一次）。修复前它在替"僵尸账本"兜底（官方
  // coremark 1980 段 ≥8 拍分叉），修复后应显著下降。只作观测，不作判据。
  logic [3:0]  ftq_idle_clr_n;
  logic [31:0] ftq_idle_clr_cnt_q;
  always_comb begin
    ftq_idle_clr_n = 4'd0;
    for (int g = 0; g < FTQ_N; g++)
      if (ftq_rob_idle && !ftq_disp_hit[g] &&
          (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g]) > 9'(ftq_ret_pend_n[g])))
        ftq_idle_clr_n = ftq_idle_clr_n + 4'd1;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_idle_clr_cnt_q <= '0;
    else        ftq_idle_clr_cnt_q <= ftq_idle_clr_cnt_q + 32'(ftq_idle_clr_n);
  end
  // ---------------------------------------------------------------------
  // R1 精确守卫的**不可遮断性**（SIM-only 断言）：
  //   ROB 空 + 该组 cnt 非零，且这个非零**被待记退休完全解释**（cnt_q <= pend）
  //   ⇒ 下一拍同一条件下游走必然把 cnt 减到 0（事件延迟恒 1 拍）。若下一拍仍非零
  //   且无新派发命中，说明"被 pend 解释"这个前提是假的 —— 真幽灵，守卫在遮断。
  //   这条与上面的 `idle_clear` 判定互补：前者证明"该清的清"，这条证"没乱清"。
  logic [FTQ_N-1:0] ftq_pend_explained_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) ftq_pend_explained_q <= '0;
    else
      for (int g = 0; g < FTQ_N; g++)
        ftq_pend_explained_q[g] <= ftq_rob_idle &&
                                   (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g]) != 9'd0) &&
                                   (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g])
                                      <= 9'(ftq_ret_pend_n[g]));
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int g = 0; g < FTQ_N; g++)
        if (ftq_pend_explained_q[g] && ftq_rob_idle && !ftq_disp_hit[g] &&
            (ftq_cnt_eff[g] != 6'd0))
          $error("rename: [ftq-ledger] group %0d: pending retire failed to explain the count (cnt=%0d pend=%0d) - R1 guard would mask a leak",
                 g, ftq_cnt_eff[g], ftq_ret_pend_n[g]);
    end
  end
`ifdef QY_FTQSUM
  // [r5dbg] 临时诊断：找出"closed + 无派发 + 计数非零"的第一现场
  int r5dbg_n;
  initial r5dbg_n = 0;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int g = 0; g < FTQ_N; g++) begin
        if (r5dbg_n < 8 && ftq_closed_d_q[g] && !ftq_seen_q[g] && !ftq_disp_hit[g] &&
            (9'(ftq_cnt_eff[g]) + 9'(ftq_disp_pend_n[g]) > 9'(ftq_ret_pend_n[g]))) begin
          r5dbg_n <= r5dbg_n + 1;
          $display("[r5dbg] cyc=%0t g=%0d cnt=%0d dpend=%0d pend=%0d cur=%0d tvld=%b tlo=%0d head=%0d fcnt=%0d dead=%b relv=%b deadq=%b",
                   $time, g, ftq_cnt_eff[g], ftq_disp_pend_n[g], ftq_ret_pend_n[g],
                   ftq_ret_cur_n[g], ftq_tag_vld_q[g], ftq_tag_lo_q[g], ftq_head_i,
                   ftq_count_i, ftq_dead_q[g], ftq_rel_valid_o, ftq_dead_q[g]);
        end
      end
    end
  end
`endif

`ifdef QY_FTQSUM
  // ---------------------------------------------------------------------
  // [ftqsum] 账本守恒式（全程逐拍）。三式同时实现，用实测决定哪条成立：
  //   A: Σcnt == rob                                  （dt=0 特例，纯幽灵修复树）
  //   B: Σcnt + Σpend == rob                          （先前口径，待证伪）
  //   C: Σcnt == rob + Σpend − Σdpend                 （通用式：派发/退休各晚 1 拍入账）
  // 时序口径（T 拍，沿 T−1→T 更新后）：
  //   rob_count(T)  = dispatched(≤T−1) − retired(≤T−1)
  //   cnt_q(T)      = dispatched(≤T−1−δd) − retired(≤T−1−δr)，R5 下 δd=δr=1
  //   pend(T)       = retired(T−1)，dpend(T) = dispatched(T−1)
  //   ⇒ Σcnt = rob + Σpend − Σdpend
  logic signed [12:0] ftq_sum_cnt, ftq_sum_pend, ftq_sum_dpend, ftq_sum_rob;
  logic [31:0] ftqsum_a_bad, ftqsum_b_bad, ftqsum_c_bad, ftqsum_chk;
  logic [31:0] ftqsum_a_diff, ftqsum_b_diff, ftqsum_c_diff;
  always_comb begin
    ftq_sum_cnt = '0; ftq_sum_pend = '0; ftq_sum_dpend = '0;
    for (int g = 0; g < FTQ_N; g++) begin
      ftq_sum_cnt   = ftq_sum_cnt   + 13'(ftq_cnt_eff[g]);
      ftq_sum_pend  = ftq_sum_pend  + 13'(ftq_ret_pend_n[g]);
      ftq_sum_dpend = ftq_sum_dpend + 13'(ftq_disp_pend_n[g]);
    end
    ftq_sum_rob = 13'(rob_count_o);
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftqsum_a_bad <= '0; ftqsum_b_bad <= '0; ftqsum_c_bad <= '0;
      ftqsum_a_diff <= '0; ftqsum_b_diff <= '0; ftqsum_c_diff <= '0;
      ftqsum_chk <= '0;
    end else begin
      ftqsum_chk <= ftqsum_chk + 32'd1;
      if (ftq_sum_cnt != ftq_sum_rob) begin
        ftqsum_a_bad <= ftqsum_a_bad + 32'd1;
        ftqsum_a_diff <= ftqsum_a_diff + 32'(ftq_sum_cnt - ftq_sum_rob);
      end
      if (ftq_sum_cnt + ftq_sum_pend != ftq_sum_rob) begin
        ftqsum_b_bad <= ftqsum_b_bad + 32'd1;
        ftqsum_b_diff <= ftqsum_b_diff + 32'(ftq_sum_cnt + ftq_sum_pend - ftq_sum_rob);
      end
      if (ftq_sum_cnt != ftq_sum_rob + ftq_sum_pend - ftq_sum_dpend) begin
        ftqsum_c_bad <= ftqsum_c_bad + 32'd1;
        ftqsum_c_diff <= ftqsum_c_diff +
                         32'(ftq_sum_cnt - (ftq_sum_rob + ftq_sum_pend - ftq_sum_dpend));
      end
    end
  end
  final $display("[ftqsum] checked=%0d | A(bad/diff)=%0d/%0d B=%0d/%0d C=%0d/%0d",
                 ftqsum_chk, ftqsum_a_bad, ftqsum_a_diff,
                 ftqsum_b_bad, ftqsum_b_diff, ftqsum_c_bad, ftqsum_c_diff);
`endif

  final $display("[ftq-ledger] idle_clear_events=%0d", ftq_idle_clr_cnt_q);
`endif

  openpif_rob #(.WB_N_P(WB_N_P)) u_rob (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (disp_fire),
      .disp_entry_i (rob_entry),
      .rob_count_o (rob_count_o), .rob_full_o (rob_full_o),
      .wb_valid_i (wb_valid_i), .wb_tag_i (wb_tag_i), .wb_fflags_i (wb_fflags_i),
      .wb_exc_valid_i (wb_exc_valid_i), .wb_exc_cause_i (wb_exc_cause_i),
      .wb_exc_tval_i (wb_exc_tval_i), .wb_exc_tval_hi_i (wb_exc_tval_hi_i),
      .wb_exc_epc_v_i (wb_exc_epc_v_i),
      .wb_ser_done_i (wb_ser_done_i),
      .wb_csr_en_i (wb_csr_en_i), .wb_csr_wdata_i (wb_csr_wdata_i),
      .wb_ready_o (wb_ready_o),
      .ret_ready_i (ret_ready_i), .ret_valid_o (ret_valid_o), .ret_entry_o (ret_entry_o),
      .ret_free_en_o (ret_free_en_o), .ret_free_preg_o (ret_free_preg_o),
      .ret_dst_is_fp_o (ret_dst_is_fp),
      .ret_store_commit_o (ret_store_commit_o),
      .ret_csr_req_o (ret_csr_req_o), .ret_csr_addr_o (ret_csr_addr_o),
      .ret_csr_wdata_o (ret_csr_wdata_o),
      .ret_num_o (ret_num_o), .ret_ftq_id_o (ret_ftq_id),
      .instret_en_o (instret_en_o), .retire_stall_o (retire_stall_o),
      .empty_pc_i (empty_pc_i), .ret_next_pc_o (ret_next_pc_o),
      .flush_pc_i (flush_pc_i),
      .exc_commit_o (exc_commit_o), .exc_lane_o (exc_lane_o), .exc_pc_o (exc_pc_o),
      .exc_cause_o (exc_cause_o), .exc_tval_o (exc_tval_o),
      .exc_tval_hi_o (exc_tval_hi_o),
      .exc_epc_from_tval_o (exc_epc_from_tval_o),
      .am_int_en_o (am_int_en), .am_int_arch_o (am_int_arch), .am_int_preg_o (am_int_preg),
      .am_fp_en_o (am_fp_en), .am_fp_arch_o (am_fp_arch), .am_fp_preg_o (am_fp_preg),
      .flush_br_valid_i (br_resolve_valid_i && br_mispredict_i && !flush_ext_valid_i),
      .flush_valid_i (flush_valid), .flush_kind_i (flush_kind), .flush_tag_i (flush_tag),
      .rob_empty_o (), .rob_head_ext_o (rob_head_ext_o), .rob_tail_ext_o (rob_tail_ext_o),
      .rob_tail_plus_o (rob_tail_plus),
      .ser_pend_valid_o (ser_pend_valid_o), .ser_pend_tag_o (ser_pend_tag_o)
  );

  assign rob_free    = 9'(ROB_ENTRIES) - rob_count_o;
  assign ren_valid_o = iq_valid & ren_valid_pre & {CORE_WIDTH{accept}};
  // I-19：本轮被接收的 lane 数 = 接收集合的 popcount。三个来源（dispatch 的
  // iq_valid、rename 的 ren_valid_pre、accept）都是**前缀**，所以接收集合是
  // dec_valid_i 的前缀（SIM 断言见文件上部 ④）。ibuf 只按这个数弹出条目，
  // 未接收的 lane 不会被丢弃。
  always_comb begin
    acc_num_o = '0;
    for (int l = 0; l < CORE_WIDTH; l++) acc_num_o = acc_num_o + NUM_W'(ren_valid_o[l]);
  end
  // dec_ready_o = "本拍至少接收一条（或本来就没有有效 lane）"。部分接收时也是 1，
  // 具体条数由 acc_num_o 给出；全组被裁掉（freelist/checkpoint 整组 stall）时为 0。
  assign dec_ready_o = accept && ((acc_num_o != '0) || (dec_valid_i == '0));
  assign ren_uop_o   = iq_uop;
  assign lsu_load_o  = lsu_load  & ren_valid_pre & {CORE_WIDTH{accept}};
  assign lsu_store_o = lsu_store & ren_valid_pre & {CORE_WIDTH{accept}};
  assign lsu_sq_idx_o = sq_idx_v;

  // checkpoint 空闲 id：valid 位图里最低的空位。
  // **同拍复用**：本拍正在释放的那个 id 也算空闲（见 `ck_rel_en` 处注释）——
  // b10 平均 episode 只有 1.47 拍，等释放下一拍可见几乎是全部损失。
  // 同一视图也喂 `openpif_rename`：否则它的 S3 满判仍会看到"满"，整组照样 stall。
  always_comb begin
    ck_valid_alloc_view = ck_valid;
    if (ck_rel_en) begin
      for (int c = 0; c < RAT_CHECKPOINTS; c++)
        if (BR_ID_W'(c) == ck_rel_id) ck_valid_alloc_view[c] = 1'b0;
    end
    ck_free_id = '0;
    for (int c = RAT_CHECKPOINTS - 1; c >= 0; c--)
      if (!ck_valid_alloc_view[c]) ck_free_id = BR_ID_W'(c);
  end

  // =====================================================================
  // 全截断重建：free = ~mapped（mapped 来自 am_rat 的 32 项映射）
  // =====================================================================
  always_comb begin
    fl_int_free_vec = '1;
    fl_fp_free_vec  = '1;
    for (int i = 0; i < 32; i++) begin
      fl_int_free_vec[am_int_map[i][8:0]] = 1'b0;
      fl_fp_free_vec[am_fp_map[i][7:0]]   = 1'b0;
    end
    // 0..31 的初始映射（x0..x31）不在 free 集里
    for (int p = 0; p < 32; p++) begin
      fl_int_free_vec[p] = 1'b0;
      fl_fp_free_vec[p]  = 1'b0;
    end
  end

`ifndef SYNTHESIS
  // ---- [ftqrel] 组归还节奏探针（SIM-only，run 结束打一行）-------------------
  //   口径：`ftq_rel_valid_o` 是"本拍归还一组"的脉冲（FTQ 单口、按 head 序）。
  //   `groups` = 总归还组数、`max_streak` = 全程**最长连续归还拍数**（= 是否维持
  //   1 组/拍；TS-12c 的 relreg 退化时该值恒为 1）、`cycles` = 全程拍数。
  logic [31:0] ftqrel_cyc_q, ftqrel_streak_q, ftqrel_streak_max_q, ftqrel_grp_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftqrel_cyc_q <= '0; ftqrel_streak_q <= '0;
      ftqrel_streak_max_q <= '0; ftqrel_grp_q <= '0;
    end else begin
      ftqrel_cyc_q <= ftqrel_cyc_q + 32'd1;
      if (ftq_rel_valid_o) begin
        ftqrel_streak_q <= ftqrel_streak_q + 32'd1;
        ftqrel_grp_q    <= ftqrel_grp_q + 32'd1;
        if ((ftqrel_streak_q + 32'd1) > ftqrel_streak_max_q)
          ftqrel_streak_max_q <= ftqrel_streak_q + 32'd1;
      end else begin
        ftqrel_streak_q <= '0;
      end
    end
  end
  final
    $display("[ftqrel] groups=%0d cycles=%0d max_streak=%0d",
             ftqrel_grp_q, ftqrel_cyc_q, ftqrel_streak_max_q);
`endif

  // =====================================================================
  // I-635：PRF 在飞写者唯一性台账（SIM-only，常开）
  //   I-1：任一 preg 在任一时刻至多一个在飞写者。
  //   ① alloc（派发接受）：本 lane 的 int/fp 目的 preg（含第二目的）不得已有主；
  //   ② free（退休释放）：被释放的 preg 必须在册（同一 preg 被 free 两次即报）；
  //   ③ 同拍 free→alloc 同一 preg 是合法的（freelist push 在尾、pop 在头），
  //      故 alloc 检查对"本拍被释放"的 preg 放行。
  //   断言带 preg / tag / lane / 来源，便于定位到具体指令。
  // =====================================================================
`ifndef SYNTHESIS
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0]      own_i_vld;
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0][7:0] own_i_tag;
  logic [openpif_params_pkg::PRF_FP_ENTRIES-1:0]       own_f_vld;
  logic [openpif_params_pkg::PRF_FP_ENTRIES-1:0][7:0]  own_f_tag;
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0]      own_i_fr_cyc;
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0]      own_i_seen;   // 诊断：曾分配过
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0][7:0] own_i_last;
  logic [openpif_params_pkg::PRF_FP_ENTRIES-1:0]       own_f_fr_cyc;
  // 诊断：每个 preg 的分配者 PC（SIM-only，把 double-alloc 直接对到指令）
  logic [openpif_params_pkg::PRF_INT_ENTRIES-1:0][38:0] own_i_pc;
  logic [openpif_params_pkg::PRF_FP_ENTRIES-1:0][38:0]  own_f_pc;

  always_comb begin
    own_i_fr_cyc = '0;
    own_f_fr_cyc = '0;
    for (int n = 0; n < FREE_PORTS; n++) begin
      if (ret_free_int[n]) own_i_fr_cyc[ret_free_preg_int[n][8:0]] = 1'b1;
      if (ret_free_fp[n])  own_f_fr_cyc[ret_free_preg_fp[n][7:0]]  = 1'b1;
    end
  end

  // 诊断探针门控（2026-12-02）：**默认关**。未门控时每拍 ~1 KB ⇒ TIMING i10 打出
  // 4.0 GB / 2191 万行，仿真变 I/O 瓶颈并超时（LsuRework 实测），性能门因此拿不到
  // retired/crc。打开方式：仿真加 `+i635`。
  logic i635_on;
  initial i635_on = $test$plusargs("i635");

  // 免费校验（退休释放）：① 被释放的 preg 必须在册；② 其主 tag 必须是**本拍退休的
  // 某条**（否则就是"释放了一条还活着的 uop 的 preg"⇒ 该 preg 之后会被再分配）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int n = 0; n < FREE_PORTS; n++) begin
        // 2026-12-02：原「PREMATURE free」判据（owner tag 必须**本拍退休**）在结构上恒假：
        //   `openpif_rob.sv:847` `ret_free_preg_o[i] = rdw[i].old_preg` ⇒ 退休拍释放的是
        //   **被覆盖的旧映射**，它的分配者是**更早、早已退休**的写者，永远不会出现在本拍
        //   `ret_tags` 里 ⇒ 每次覆盖活架构寄存器都误报一次（实测 TIMING i10 打出 4.0 GB /
        //   2191 万行，把仿真拖成 I/O 瓶颈）。已删除该打印；双分配证据由下面的 `$error` 承担。
        if (i635_on && ret_free_int[n] && !own_i_vld[ret_free_preg_int[n][8:0]])
          $display("[i635] WARN free of unowned int preg %0d (port %0d) seen=%b last_tag=%0d cur_flush=%b ftag=%0d (flush-cleared survivor or double free)",
                 ret_free_preg_int[n], n, own_i_seen[ret_free_preg_int[n][8:0]],
                 own_i_last[ret_free_preg_int[n][8:0]], flush_valid, flush_tag);
        if (i635_on && ret_free_fp[n] && !own_f_vld[ret_free_preg_fp[n][7:0]])
          $display("[i635] WARN free of unowned fp preg %0d (port %0d) last_pc=%016x (flush-cleared survivor or double free)",
                 ret_free_preg_fp[n], n, own_f_pc[ret_free_preg_fp[n][7:0]]);
      end
    end
  end

  // I-635 根因探针：flush（ck_restore）同拍**被接受进 ROB**、却不在 checkpoint 快照
  // 掩码里的 lane ⇒ 它的 spec RAT 写在恢复拍被整表覆盖 ⇒ 该架构寄存器的映射回到旧值
  // ⇒ 之后同架构写者的 old_preg 与更老写者相同 ⇒ 同一 preg 被 free 两次。
  always_ff @(posedge clk_i) begin
    if (rst_n && i635_on && flush_mispredict)
      for (int l = 0; l < CORE_WIDTH; l++)
        if (disp_fire[l] && !ck_alloc_mask[l] &&
            ((dec_uop_i[l].dst_arch[0] != 5'd0) || (dec_uop_i[l].dst_arch[1] != 5'd0)))
          $display("[i635-root] flush 同拍 lane %0d tag=%0d pc=%016x arch=%0d/%0d 被接受但不在快照掩码 ⇒ spec RAT 写丢失",
                 l, iq_uop[l].rob_tag, iq_uop[l].pc, dec_uop_i[l].dst_arch[0], dec_uop_i[l].dst_arch[1]);
  end

  // 主台账：alloc 置主、free 清主；alloc 时检查"不得已有主"
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      own_i_vld <= '0;
      own_i_tag <= '0;
      own_f_vld <= '0;
      own_f_tag <= '0;
      own_i_seen <= '0;
      own_i_last <= '0;
    end else begin
      // 冲刷：清在飞写者的主位。清除口径必须与 ROB 的真实截断语义一致：
      //   · kind=10（exc/ext，flush_full_fire）：ROB 本拍提交 commit_n 条后
      //     **tail ← head+commit_n**（openpif_rob.sv `flush_tail`）⇒ 在飞项**全部作废**
      //     （实测 `[RB-FL] kind=10 head=56 tail=60 count=4 cm=0`：异常就在 head，
      //     4 条全死）。此时 `br_flush_tag_i` 是**陈旧的**上次分支解析 tag（与本拍
      //     截断点无关）⇒ 用 tag 判龄会保留被 kill 项的主位，随后 freelist 按
      //     am_rat 重建把其 preg 正当放回空闲，再分配即误报 double-alloc
      //     （ACT PMP/Sv 的 trap 用例实测）。全清：退役项的释放由 ret_free 路径负责。
      //   · kind=01（mispredict）：只作废比 flush_tag 年轻者；更老（存活）的保留。
      // 释放口逐口清主：每拍最多 FREE_PORTS 个（原来对 288/160 项全表扫描，
      // 且每项都要判 fr_cyc/flush——稳态下 99% 的项与这三条判据都无关）。
      for (int n = 0; n < FREE_PORTS; n++) begin
        if (ret_free_int[n]) own_i_vld[ret_free_preg_int[n][8:0]] <= 1'b0;
        if (ret_free_fp[n])  own_f_vld[ret_free_preg_fp[n][7:0]]  <= 1'b0;
      end
      // 冲刷清主：整冲刷一次全清；mispredict 才需要按 tag 扫全表。
      if (flush_full_fire) begin
        own_i_vld <= '0;
        own_f_vld <= '0;
      end else if (flush_valid) begin
        for (int p = 0; p < openpif_params_pkg::PRF_INT_ENTRIES; p++) begin
          if (own_i_vld[p] &&
              openpif_rename_pkg::tag_younger(own_i_tag[p], flush_tag))
            own_i_vld[p] <= 1'b0;
        end
        for (int p = 0; p < openpif_params_pkg::PRF_FP_ENTRIES; p++) begin
          if (own_f_vld[p] &&
              openpif_rename_pkg::tag_younger(own_f_tag[p], flush_tag))
            own_f_vld[p] <= 1'b0;
        end
      end
      for (int l = 0; l < CORE_WIDTH; l++) begin
        // 主整数目的
        if (disp_fire[l] && alloc_int[l]) begin
          if (own_i_vld[dst_preg[l][0][8:0]] && !own_i_fr_cyc[dst_preg[l][0][8:0]])
            $error("rename: I-635 int preg %0d already owned by tag %0d (pc=%016x), double-alloc to tag %0d (pc=%016x, lane %0d dint=%b dint2=%b p0=%0d p1=%0d arch=%0d/%0d)",
                   dst_preg[l][0], own_i_tag[dst_preg[l][0][8:0]], own_i_pc[dst_preg[l][0][8:0]], iq_uop[l].rob_tag, iq_uop[l].pc[38:0], l,
                   alloc_int[l], alloc_int2[l], dst_preg[l][0], dst_preg[l][1],
                   iq_uop[l].dst_arch[0], iq_uop[l].dst_arch[1]);
          own_i_vld[dst_preg[l][0][8:0]] <= 1'b1;
          own_i_tag[dst_preg[l][0][8:0]] <= iq_uop[l].rob_tag;
          own_i_seen[dst_preg[l][0][8:0]] <= 1'b1;
          own_i_last[dst_preg[l][0][8:0]] <= iq_uop[l].rob_tag;
          own_i_pc[dst_preg[l][0][8:0]]   <= iq_uop[l].pc[38:0];
        end
        // 第二整数目的（mempair）
        if (disp_fire[l] && alloc_int2[l]) begin
          if (own_i_vld[dst_preg[l][1][8:0]] && !own_i_fr_cyc[dst_preg[l][1][8:0]])
            $error("rename: I-635 int2 preg %0d already owned by tag %0d, double-alloc to tag %0d (lane %0d)",
                   dst_preg[l][1], own_i_tag[dst_preg[l][1][8:0]], iq_uop[l].rob_tag, l);
          own_i_vld[dst_preg[l][1][8:0]] <= 1'b1;
          own_i_tag[dst_preg[l][1][8:0]] <= iq_uop[l].rob_tag;
          own_i_pc[dst_preg[l][1][8:0]]  <= iq_uop[l].pc[38:0];
        end
        // fp 目的
        if (disp_fire[l] && alloc_fp[l]) begin
          if (own_f_vld[dst_preg[l][0][7:0]] && !own_f_fr_cyc[dst_preg[l][0][7:0]])
            $error("rename: I-635 fp preg %0d already owned by tag %0d, double-alloc to tag %0d (lane %0d)",
                   dst_preg[l][0], own_f_tag[dst_preg[l][0][7:0]], iq_uop[l].rob_tag, l);
          own_f_vld[dst_preg[l][0][7:0]] <= 1'b1;
          own_f_tag[dst_preg[l][0][7:0]] <= iq_uop[l].rob_tag;
          own_f_pc[dst_preg[l][0][7:0]]  <= iq_uop[l].pc[38:0];
        end
      end
    end
  end
`endif

endmodule

/* verilator lint_on PINCONNECTEMPTY */
