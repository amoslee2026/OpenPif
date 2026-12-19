// =============================================================================
// openpif_l1d_decl.svh — 参数/类型与阵列例化
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：L1D 参数、状态类型、顶层声明，tag/data SRAM 阵列与 ECC 编解码例化
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §5 §15
// @agent-caution 阵列例化名/端口是 SRAM 宏契约（综合 blackbox/flop 双视图），不得改名
// =============================================================================


  localparam int SET_W  = L1D_IDX_W;      // 7
  localparam int WAY_W  = L1D_WAY_W;      // 3
  localparam int WORD_W = L1D_WORD_W;     // 2
  localparam int MSHR_W = $clog2(L1D_MSHR_N);   // MSHR 项地址位宽

  // one-hot → binary：只对置位 bit 的常量 mask 做 OR 归约（每位一棵归约树）。
  function automatic logic [WAY_W-1:0] l1d_oh_way(input logic [L1D_WAYS_L-1:0] oh);
    l1d_oh_way = '0;
    for (int b = 0; b < WAY_W; b++)
      for (int w = 0; w < L1D_WAYS_L; w++)
        if (((w >> b) & 1) != 0) l1d_oh_way[b] |= oh[w];
  endfunction
  function automatic logic [MSHR_W-1:0] l1d_oh_mshr(input logic [L1D_MSHR_N-1:0] oh);
    l1d_oh_mshr = '0;
    for (int b = 0; b < MSHR_W; b++)
      for (int e = 0; e < L1D_MSHR_N; e++)
        if (((e >> b) & 1) != 0) l1d_oh_mshr[b] |= oh[e];
  endfunction

  // MSHR 项级寄存器：每组 `{valid, id, set, tag, way, sent}` 一项（memory.md §6）。
  //   id 是 L2 的**行级** id（`1+entry`，见 §15 的 id 空间划分）；LQ 用 `wait_id`
  //   等它对应的 fill_done（不再是恒 0 广播）。
  logic                       ms_valid_q [L1D_MSHR_N];
  logic [3:0]                ms_id_q    [L1D_MSHR_N];
  logic [SET_W-1:0]          ms_set_q   [L1D_MSHR_N];
  logic [27:0]               ms_tag_q   [L1D_MSHR_N];
  logic [WAY_W-1:0]          ms_way_q   [L1D_MSHR_N];
  logic                      ms_dirty_q [L1D_MSHR_N];   // 该项 victim 是否脏（决定 store 能否并入 WB）
  logic                      ms_sent_q  [L1D_MSHR_N];   // L2 请求已发出
  //   P2：该项的 victim buffer 驻留属性。`ms_vb_q` 在分配拍由 `victim_dirty` 置位、
  //   **fill 释放项时不清**（它是该项的持久属性，供排空期读 set/way/tag）；
  //   {set,way,tag,buf} 供 VB 引擎逐拍读取（见 mshr.svh 的 VB 段 / decl 的视图）。
  //   P3：`ms_vb_q` 是**槽**占用位 —— 排空槽（`wb_state_q == WB_WR`）期间新来的
  //   脏 victim 可以认领空闲项作为第二个槽（其捕获与排连同槽，见 mshr.svh 的
  //   `vb_cnt`/`vb_dr` 视图）；`ms_vb_cap_q` 只标**捕获中**的项（`alloc_ok` 含
  //   `mshr_maint` ⇒ 同拍至多一个，`vb_idx` 恒无二义）。
  logic                      ms_vb_q    [L1D_MSHR_N];
  logic                      ms_vb_cap_q [L1D_MSHR_N];
  logic [SET_W-1:0]          ms_vb_set_q [L1D_MSHR_N];
  logic [WAY_W-1:0]          ms_vb_way_q [L1D_MSHR_N];
  logic [27:0]               ms_vb_tag_q [L1D_MSHR_N];
  logic [511:0]              ms_vb_buf_q [L1D_MSHR_N];
  // 接力槽（`ms_vb_q && !ms_vb_cap_q`，排空相位登记、等排空完成拍交棒）驻留中。
  //   该窗口内禁止再分配新项并保持“单接力槽”不变量（避免多个捕获槽并存）；
  //   也禁止接力槽自己的 fill 请求抢在 victim 捕获之前覆盖 L1D way。
  logic                      vb_relay_pending;
  //   `waiter_vec`（memory.md §6 字段）按 LQ 项位跟踪"等本行 fill_done"的 LSU
  //   等待者：同 tag 行的新 miss 不再分配新项，挂进 `waiter_vec`（LQ 侧的
  //   `wait_id` 恒为本项 id）；fill 完成时 `fill_done` 按项广播唤醒（LQ 侧匹配
  //   `wait_id`），本向量是"本行还有没有等待者"的聚合视图（SIM/PMU 用）。
  //   注意 L2 对同一请求地址的合并响应会把**两个等待者 id**一次性回投
  //   （`openpif_l2_mshr` 的 `mid/mport` 合并位），因此同一行最多一个在飞 id、
  //   两次唤醒都落在同一项的 `fill_done` 上（id 空间划分见 openpif_lsu_l2）。
  logic [LQ_ENTRIES-1:0]     ms_waiter_vec_q [L1D_MSHR_N];
  logic [L1D_MSHR_N-1:0]     ms_amo_lock_q;             // AMO 目标锁（fill 前不改写）
  logic                      ms_any;              // 至少一项占用
  logic                      ms_free_any;         // 有空闲项
  logic [MSHR_W-1:0]         ms_alloc_idx;        // 分配/命中目标项（组合）
  logic [MSHR_W-1:0]         ms_fill_idx;         // 本拍被认领 fill 响应的项（= `l2_rsp_idx_c`）
  logic [3:0]                fill_id_active;      // fill 期间锁存的行级 id（唤醒广播用）
  logic [3:0]                fill_id_q;           // 最近一次 fill 响应的行级 id（`fill_done_id` 用）
  logic                      fill_busy_q;
  logic [1:0]                fill_cnt_q;
  logic [511:0]              fill_buf_q;
  logic                      wb_pend_q;           // 有一笔（可能排队的）脏 victim 写回（P2 前遗留，未用）
  logic                      amo_lock_gnt_c;      // 本拍 amo_lock_req_i 是否有可挂的项
  logic [MSHR_W-1:0]         amo_lock_idx_c;      // 目标项索引（输出 `amo_lock_idx_o` 用）
  logic [1:0][MSHR_W-1:0]    m1_line_id_q;        // B→C 寄存：本 lane miss 行的 MSHR 项 id（LQ `wait_id`）

  // ---- L2 端口仲裁与 fill 响应认领（`openpif_l1d_l2i.svh`）----------------
  //   L1D 的 fill 端口是**共享序列化器**：每拍最多挑出一个可发请求的项；
  //   fill 响应按 id 认领回本项（`ms_fill_idx`），再锁进唯一的 4 拍写阵列通道。
  logic                       l2_req_vld_c;
  logic [MSHR_W-1:0]          l2_req_idx_c;
  logic [3:0]                l2_req_id_c;
  logic                       l2_rsp_claim_c;
  logic [MSHR_W-1:0]          l2_rsp_idx_c;
  logic [3:0]                l2_req_id_q;          // 最近一次发出的行级 id（断言用）
  logic                      l2_req_pending;      // 一笔 L2 请求已发出、响应未认领

  typedef enum logic [1:0] {
    WB_IDLE = 2'd0,
    WB_PRE  = 2'd1,
    WB_RD   = 2'd2,
    WB_WR   = 2'd3
  } wb_state_e;

  wb_state_e         wb_state_q;
  logic [2:0]        wb_cnt_q;

  //   P3：写回引擎的读口寻址两项（`wb_set_q`/`wb_way_q`）已移除 —— 捕获读口 1
  //   与排空都改读 `vb_*` 实时视图（`ms_vb_cap_q` 键）/锁存视图（`vb_cnt_*`/
  //   `vb_dr_buf`）。
  // 上一笔 victim 写回“已发完”的行身份：区分“victim 已选但 WB 未发”（store 可完成）
  //   与“WB 已发走”（store 写该行会丢），见 tag.svh 的 st_wb_conflict_wr。
  logic              wb_done_valid_q;
  logic [SET_W-1:0]  wb_done_set_q;
  logic [WAY_W-1:0]  wb_done_way_q;
  logic [27:0]       wb_done_tag_q;

  logic [WAY_W-1:0]  victim_q [L1D_SETS];

  // ---- P2：victim buffer + lazy writeback（boot L1D P2，见 mshr.svh 的 VB 段）----
  //   脏 victim 的 64 B 捕获+排空状态驻留在**分配它的 MSHR 项**上（ms_vb_q：
  //   fill 释放项时**不清** ms_vb_q —— 它是该项的持久属性位）：分配拍只登记
  //   {set,way,tag}，数据由 WB_RD 逐拍从读口 1 捕获，排空在**新行安装之后**沿
  //   既有 l2_wr 通道后台进行。`vb_*` 是当前项的**组合视图**（全部输入为寄存
  //   值，无组合环）；`wb_state_q` 保留为该视图的状态机状态（IDLE=无在飞排空）。
  //   `alloc_ok` 已含 `ms_free_any` ⇒ 分配拍必有空闲项，`ms_vb_q[e]` 总能驻留在
  //   分配它的项上，无需后备槽（曾经的单槽后备在 alloc 块内不可达，已移除）。
  //   P3 双槽视图：`vb_*` 是**捕获槽**的组合视图（排空槽不进视图，见下）；
  //   排空槽的行身份住在槽项 `ms_vb_*`，`l2_wr` 通道经 `vb_idx_r` 直接读槽项。
  logic [MSHR_W-1:0] vb_idx;              // 捕获槽项索引（排空槽不进视图，见下）
  logic              vb_v;                // 当前视图 valid
  logic [SET_W-1:0]  vb_set;
  logic [WAY_W-1:0]  vb_way;
  logic [27:0]       vb_tag;
  /* verilator lint_off UNUSEDSIGNAL */
  //   `vb_buf`/`vb_any`：P3 后视图数据改由捕获引擎直接读 `ms_vb_buf_q[vb_idx]`
  //   （排空槽经 `vb_idx_r` 读 `ms_vb_buf_q[vb_idx_r]`），`vb_any` 仅作 `vb_v`
  //   别名（外部 probe 习惯沿用），无内部消费者。
  logic [511:0]      vb_buf;
  logic              vb_any;
  /* verilator lint_on UNUSEDSIGNAL */

  logic              wb_cap_busy;         // 捕获相位（PRE/RD）占读口 1：挡 alloc/ST
  logic              wb_busy;             // 任一槽在飞（捕获 ∪ 排空）：静止判据
  logic              vb_busy;             // 任一槽在飞（捕获 ∪ 排空），同 wb_busy
  logic              vb_active;           // 任一槽在飞（l2i 避让/认领守卫用）
  logic              busy_mshr;

  // clean-all FSM 的状态类型/寄存器必须在首个使用点（下面的 `busy_mshr`）之前声明：
  // VCS 的 `Error-[IND]` 不接受声明前使用（Verilator 容忍）。
  typedef enum logic [2:0] {
    CLN_IDLE  = 3'd0,   // 等 req / 挑下一脏行
    CLN_TAG   = 3'd1,   // 申请 tag 读口（grant_cln，最低优先级）
    CLN_TAGW  = 3'd2,   // tag 数据落脚：锁 tag + 起第 1 个 16 B 读
    CLN_RD    = 3'd3,   // 4 拍读 4 个 16 B 字
    CLN_WR    = 3'd4    // 4 拍 16 B beat 写回 L2
  } cln_state_e;

  cln_state_e        cln_state_q;

  // ---- CustCmo 整表维护：序列器单独成模块 -------------------------------
  //   状态机在 `rtl/l1d/openpif_l1d_inval_all.sv`（IDLE→WAIT→CLEAN→GAP→INVAL
  //   →QUIET→DONE）；本模块只把它接到 clean-all 引擎 / tag 写口 / done 电平。
  //   声明必须在首个使用点（`busy_mshr` 的 clean 窗口）之前（VCS Error-[IND]）。
  logic              cmo_cln_req;     // clean 段请求（复用 clean-all 引擎）
  logic              cmo_inval_en;    // 本拍整组写 INVALID
  logic [SET_W-1:0]  cmo_inval_set;
  logic              cmo_seq_done;    // 序列器完成（已与 req 相与的电平）

  // ---- DVM 接收（Phase-2 第二步；`COH_EN=1` 时由 coh 切片驱动）-------------
  //   整表维护序列器（u_l1d_inval_all）只有一个请求口：CustCmo 的整表维护
  //   (`cmo_req_i`) 与 CIU 的 DVM（sfence.vma 广播）串行共用，DVM 优先（它是屏障）。
  //   `seq_*` 是送进序列器的最终请求；`COH_EN=0` 时直接等于 cmo 口，逐位零回归。
  logic              seq_req;
  logic [1:0]        seq_kind;
  logic              seq_quiet;
  logic              dvm_active;      // DVM 在飞（受理到完成之间）

  logic              cln_req_any;     // clean-all 请求（fence 通道 ∪ CMO 的 clean 段）
  logic              cln_all_done;    // 无脏行 + 引擎空闲 + 写回排空 + 消费余量
  // I-595：按行引擎在飞（req 到 done；前置声明，busy_mshr 用，实例在文件尾）
  logic              line_cmo_active;
  logic              line_done_int;   // 引擎完成电平（req 期间）
  // 单行 clean 接口（引擎输出 + CLN line 模式；前置声明防 VCS Error-[IND]）
  logic              cln_line_req;
  logic [SET_W-1:0]  cln_line_set;
  logic [WAY_W-1:0]  cln_line_way;
  logic              cln_line_taken_q; // 本次 req 已被 CLN 装载过（防 done 窗口重复装载）
  logic              cln_line_done;    // 单行 clean 完成（组合电平，req 期间）
  logic [1:0]        line_settle_q;    // 单行写回后的 L2 消费余量（与 cln_settle_q 同口径）

  // ---- Phase-2 一致性信号（`COH_EN=0`：全部常量/直通，无新增时序）----------
  //   按行引擎只有一个物理请求口：LSU 的 line_cmo 与 CIU 的 snoop 由 coh 切片
  //   串行仲裁（owner 状态机），二者之间留一拍 QUIET 让引擎真正回 IDLE。
  logic              line_req_int;     // 送引擎的请求（EXT 或 SNP）
  logic [1:0]        line_op_int;
  logic              line_sw_int;
  logic [PA_W-1:0]   line_pa_int;
  logic              line_quiet_int;   // 引擎离开 IDLE 的静止条件（snoop 用宽松版）
  logic              line_hit_int;     // 引擎命中原行（done 拍）
  logic              coh_st_ok;        // 本拍 store 是否持有该行独占令牌
  logic              array_quiet_base; // 同 array_quiet 但不含 !ms_any（snoop 用）
  assign cln_req_any = clean_all_req_i | cmo_cln_req;

  // 当前**捕获槽**视图（组合）。输入全部是寄存值 ⇒ 无环。
  //   槽 1（捕获槽）：`ms_vb_cap_q[e]` 标记的项。捕获互斥 —— 同拍恒至多一个捕获槽：
  //   捕获 alloc 被 `mshr_maint`（含 `wb_cap_busy`）挡住、排空相位新来的脏 victim 只
  //   登记 `ms_vb_cap_q=0` 的**接力槽**、接力完成拍是"清旧捕获槽 + 置新捕获槽"的
  //   单拍交接 ⇒ 视图取最低索引项即唯一。
  //   槽 2（排空槽/接力槽）**不进视图**：它的行身份 {set,way,tag,buf} 就住在槽项
  //   `ms_vb_*` 寄存器里，`l2_wr` 通道直接读 `ms_vb_buf_q[vb_idx_r]`（见 mshr.svh），
  //   捕获引擎不需要"看见"它。若让它进视图会有两个坏处：
  //   (1) 排空槽重登记（接力第二槽）时 `vb_v=1` ⇒ 与捕获槽同键 ⇒ `vb_idx` 二义；
  //   (2) `vb_idx` 在排空拍失去排空槽身份 ⇒ `wb_done_*`/排空 PA 无法从视图取数。
  //   故排空槽身份改由 `vb_idx_r`（见下）供给，视图只管捕获槽。
  always_comb begin
    vb_idx    = '0;
    vb_v      = 1'b0;
    vb_set    = '0;
    vb_way    = '0;
    vb_tag    = '0;
    vb_buf    = '0;
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      if (ms_vb_cap_q[e]) begin
        vb_idx = MSHR_W'(e);
        vb_v   = 1'b1;
        vb_set = ms_vb_set_q[e];
        vb_way = ms_vb_way_q[e];
        vb_tag = ms_vb_tag_q[e];
        vb_buf = ms_vb_buf_q[e];
      end
    end
  end
  assign vb_any = vb_v;   // 兼容别名（外部 probe/断言可用）
  always_comb begin
    vb_relay_pending = 1'b0;
    for (int e = 0; e < L1D_MSHR_N; e++)
      if (ms_vb_q[e] && !ms_vb_cap_q[e]) vb_relay_pending = 1'b1;
  end

  // 排空槽（含接力槽）索引 = **引擎当前所在的槽**：正常 VB 排空时槽项还挂着
  //   `ms_vb_cap_q`（捕获完成、槽持有到排空结束）⇒ 用捕获视图 `vb_idx`；接力/
  //   排空专用槽（`ms_vb_q && !ms_vb_cap_q`）才落进 `vb_idx_r` 的兜底分支。
  //   换言之 `vb_idx_r` 只在"无捕获槽在视图上"时才非 '0 —— 正是接力槽/排空槽。
  //   `vb_way_r` 同步取出（l2i 的 per-way 避让用）。
  logic [MSHR_W-1:0] vb_idx_r;
  logic [WAY_W-1:0]  vb_way_r;
  always_comb begin
    vb_idx_r = '0;
    vb_way_r = '0;
    if (vb_v) begin
      vb_idx_r = vb_idx;
      vb_way_r = vb_way;
    end else begin
      for (int e = 0; e < L1D_MSHR_N; e++)
        if (ms_vb_q[e] && !ms_vb_cap_q[e]) begin
          vb_idx_r = MSHR_W'(e);
          vb_way_r = ms_vb_way_q[e];
        end
    end
  end

  // 三段 busy（boot P3 解耦）：
  //   `wb_cap_busy` = 捕获相位（PRE/RD），占 tag 读口 1 —— 挡分配闸（`mshr_maint`）
  //     与 store tag 口（`grant_st`/`gnt_nv1`，含 T15 同拍合并窗）。
  //   `wb_busy`     = 任一槽在飞（捕获 ∪ 排空）—— clean-all 静止判据/`busy_mshr`
  //     的 VB 分量：排空槽也要等到静止窗结束才算干净。
  //   `vb_active`   = l2i 避让/认领守卫：任一槽在飞时按 way 避让、占 l2_wr 通道
  //     的拍不认领（与 `wb_busy` 此处等价，分开命名让意图在 l2i 一眼可见）。
  assign wb_cap_busy = (wb_state_q == WB_PRE) || (wb_state_q == WB_RD);
  assign wb_busy     = (wb_state_q != WB_IDLE);
  assign vb_busy     = vb_v || (wb_state_q == WB_WR);
  assign vb_active   = vb_busy || (wb_state_q == WB_WR);
  // clean-all 的**活动窗口**也算 MSHR 资源占用：这样
  //   (a) 期间新的 miss 报 `mshr_full`（LSU 会等 `fill_done` 窗口后重发），
  //   (b) clean 结束（`busy_mshr` 下降）时 `mshr_free_pulse` 一定会把等待者唤醒
  //       —— 否则"clean 期间漏报 mshr_full 但没有唤醒事件"会让重发项永久等待。
  //   注意窗口里用 `dirty_any_o` 覆盖"行间那 1 拍 IDLE"，避免 busy_mshr 抖动。
  //   `ms_any` 取代旧的单 bit `ms_valid_q`：任何一项在飞都让分配闸关闭。
  always_comb begin
    ms_any    = 1'b0;
    for (int e = 0; e < L1D_MSHR_N; e++) ms_any |= ms_valid_q[e];
  end
  logic ms_occ_full;
  always_comb begin
    ms_occ_full = 1'b1;
    for (int e = 0; e < L1D_MSHR_N; e++) ms_occ_full &= ms_valid_q[e];
  end
  // `mshr_maint`：`busy_mshr` 里**不含占用**的那部分（fill/写回/clean/CMO/DVM
  //   维护窗口）。分配闸 `alloc_ok` 用它而不是 `busy_mshr`：若干项已被占用
  //   （`ms_any`）只要还有空位就该继续分配，只有维护窗口才真正阻塞分配。
  logic mshr_maint;
  //   P3：VB 项用 `wb_cap_busy`（捕获相位 PRE/RD）而非整段 `wb_busy`。`alloc_ok`
  //   只被**捕获**挡住（占读口 1 + T15 窗），排空相位（WB_WR）不再挡分配闸 —— 新
  //   miss 可在排空期间分配并认领空闲项作第二槽捕获（接力）。clean-all 的静止窗
  //   另用 `!wb_busy`（含排空槽），见 `cln_all_done`/clean 装载判据。
  assign mshr_maint = fill_busy_q || wb_cap_busy ||
                      ((cln_req_any || cln_line_req) &&
                      ((cln_state_q != CLN_IDLE) || dirty_any_o || cln_line_req)) ||
                      line_cmo_active || dvm_active;
  assign busy_mshr   = ms_any || mshr_maint;
  // `mshr_full_o`：MSHR 项占用满（`&ms_valid_q`），不再是"任一 miss 在飞"。
  //   `busy_mshr`（含 fill/wb/clean 窗口）仍是 L1D 内部互斥/静止判据。
  assign mshr_full_o = ms_occ_full;

  // ---- 脏行位图（fence.i clean-all 的依据，memory.md §5.2）-----------------
  //   `dirty_q[set][way]` 与 tag 行的 dirty 位**同源**（唯一写 tag 的点是
  //   `tag_wr_valid`：fill 写 CLEAN、store 合并写 DIRTY、poison 写 INVALID），
  //   因此不需要为扫描去抢 tag 读口；clean FSM 直接从位图挑行。
  logic [L1D_SETS-1:0]        set_dirty_vec;
  logic                       cln_sel_vld;
  logic [SET_W-1:0]           cln_sel_set;
  logic [WAY_W-1:0]           cln_sel_way;
  localparam int              CLN_BS = 8;  // 每 bank 8 set：128 = 16 bank
  localparam int              CLN_NB = L1D_SETS / CLN_BS;
  logic [L1D_SETS-1:0]        cln_set_oh;
  logic [CLN_NB-1:0]          cln_bank_v, cln_bank_oh;
  logic [L1D_SETS-1:0]        dirty_col [L1D_WAYS_L];
  logic [L1D_WAYS_L-1:0]      cln_way_dirty, cln_way_oh;

  logic [SET_W-1:0]  cln_set_q;
  logic [WAY_W-1:0]  cln_way_q;
  /* verilator lint_off UNUSEDSIGNAL */
  // cln_tag_q[0] = PA[12]，已由 cln_set_q[6] 携带；写回行基址只需 tag[27:1]
  logic [27:0]       cln_tag_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]        cln_cnt_q;
  logic [511:0]      cln_buf_q;
  logic [1:0]        cln_settle_q;   // 最后一笔写回后的 L2 消费余量
  logic              cln_tag_req, cln_tag_gnt;

  assign cln_tag_req = (cln_state_q == CLN_TAG);

  logic              dirty_q [L1D_SETS][L1D_WAYS_L];

  // 位图归约：每 way 一列 packed，供 one-hot AND-OR 选择；再两级 one-hot 选
  // 最低 dirty set（16 bank × 8 set），用 set_oh 选 way，避免串行扫描与
  // `dirty_q[cln_sel_set]` 的 1024 路变量索引大 mux。
  always_comb begin
    for (int w = 0; w < L1D_WAYS_L; w++)
      for (int s = 0; s < L1D_SETS; s++)
        dirty_col[w][s] = dirty_q[s][w];
    set_dirty_vec = '0;
    for (int s = 0; s < L1D_SETS; s++)
      for (int w = 0; w < L1D_WAYS_L; w++)
        set_dirty_vec[s] = set_dirty_vec[s] | dirty_col[w][s];
    for (int b = 0; b < CLN_NB; b++)
      cln_bank_v[b] = |set_dirty_vec[b*CLN_BS +: CLN_BS];
    cln_bank_oh = cln_bank_v & (~cln_bank_v + CLN_NB'(1));
    for (int b = 0; b < CLN_NB; b++)
      cln_set_oh[b*CLN_BS +: CLN_BS] =
          {CLN_BS{cln_bank_oh[b]}} &
          (set_dirty_vec[b*CLN_BS +: CLN_BS] &
           (~set_dirty_vec[b*CLN_BS +: CLN_BS] + CLN_BS'(1)));
    cln_sel_vld = |cln_bank_v;
    for (int w = 0; w < L1D_WAYS_L; w++)
      cln_way_dirty[w] = |(dirty_col[w] & cln_set_oh);
    cln_way_oh = cln_way_dirty & (~cln_way_dirty + L1D_WAYS_L'(1));
  end

  // one-hot → binary 编码用常量 mask 的 OR 归约（每位一棵归约树），避免串行 OR 链
  for (genvar gb = 0; gb < SET_W; gb++) begin : g_cln_set_enc
    logic [L1D_SETS-1:0] mask;
    for (genvar gs = 0; gs < L1D_SETS; gs++) begin : g_mask
      assign mask[gs] = ((gs >> gb) & 1) != 0;
    end
    assign cln_sel_set[gb] = |(cln_set_oh & mask);
  end
  for (genvar gb = 0; gb < WAY_W; gb++) begin : g_cln_way_enc
    logic [L1D_WAYS_L-1:0] mask;
    for (genvar gw = 0; gw < L1D_WAYS_L; gw++) begin : g_mask
      assign mask[gw] = ((gw >> gb) & 1) != 0;
    end
    assign cln_sel_way[gb] = |(cln_way_oh & mask);
  end

  // `done` 是电平：req 保持期间，位图已空 + clean FSM 空闲 + 写回不在途 + 已过
  //   L2 消费余量 ⇒ 再没有任何脏数据会晚于 fence.i 到达 L2。
  assign dirty_any_o        = |set_dirty_vec;
  assign cln_all_done       = !dirty_any_o &&
                              (cln_state_q == CLN_IDLE) && !vb_busy &&
                              (cln_settle_q == 2'd3);
  assign clean_all_done_o   = clean_all_req_i && cln_all_done;
  // CMO 完成是电平（req 期间）：维护跑完 + 4 拍静默后才拉高，req 撤销即回 0。
  //   序列器请求口与 DVM 共用（`seq_req`），故这里必须再用 `cmo_req_i` 限定归属，
  //   否则 DVM 的完成会被误报成本核 CMO 完成（COH_EN=0 时 seq_req≡cmo_req_i，等价）。
  assign cmo_done_o         = cmo_req_i && cmo_seq_done && !dvm_active;

  // ---- 阵列 ---------------------------------------------------------------
  logic [31:0] tag_rd_data [L1D_WAYS_L];
  logic        tag_chk_err [L1D_WAYS_L];
  logic [31:0] tag_wr_data [L1D_WAYS_L];
  logic        tag_wr_en   [L1D_WAYS_L];
  logic        tag_rd_en   [L1D_WAYS_L];
  logic [9:0]  tag_rd_addr [L1D_WAYS_L];
  logic [9:0]  tag_wr_addr [L1D_WAYS_L];
  /* verilator lint_off UNUSEDSIGNAL */
  // ECC/parity 校验位读出：openpif_l1d_ecc（memory.md §5）接入前不参与判决
  logic [6:0]  tag_chk_rd  [L1D_WAYS_L];

  // 数据阵列读口：地址只含 {set[6:0], word[1:0]}（9 bit），一次读出整组 8 way 的
  //   128 bit 字（1024 bit）与 28 bit 校验（224 bit）；way 选择（8:1 mux）在下面。
  logic        dat_rd_ren   [1:0];      // 阵列读使能（B 级；FAST 模式 port0 由 A 级驱动）
  logic [8:0]  dat_rd_raddr [1:0];      // {set, word}
  logic [1023:0] dat_rd_wide [1:0];
  logic [223:0]  dat_rd_chk_wide [1:0];
  logic [127:0]  dat_way_dat [1:0][L1D_WAYS_L];   // [port][way]
  logic [27:0]   dat_way_chk [1:0][L1D_WAYS_L];
  logic [127:0] dat_rd_data [1:0];      // C 级（M1）该 lane 的 16 B 字（mux 后）
  logic [27:0]  dat_rd_chk  [1:0];
  logic [WAY_W-1:0] dat_rd_way_q [1:0]; // B 级读的 way（C 级 mux 用）
  logic [11:0]  dat_rd_addr_b [1:0];    // B 级读的 12 bit {set,way,word}（C 级 scrub/旁路用）
  // A 级（I1）宽读：FAST 模式只服务 lane0 的低字（跨窗高半仍走 B 级 port1）
  logic         dat_rd_a_en;
  logic [8:0]   dat_rd_a_addr;
  logic [8:0]   dat_a_sw_q;             // A→B：{set, word}
  logic         dat_a_en_b;             // 上一拍 A 级确实发过读（= 本拍用 B 级 way 选）
  logic [3:0]   b_ecc_corr;             // B 级 mux 后单份 ECC 解码
  logic [3:0]   b_ecc_unc;
  logic [127:0] b_dat_ecc_corr;
  logic [127:0] b_dat_ecc_m;
  // 上一拍真正写进阵列的 16 B 字（B 级快口与 C 级响应都要做同字旁路）
  logic         st_wr_valid_q;
  logic [11:0]  st_wr_addr_q;           // {set[6:0], way[2:0], word[1:0]}
  logic [127:0] st_wr_data_q;
  // 再迟一拍的同一组（FASTHIT 的 port0 在 **A 级** 发读，比 B 级读口早一拍 ⇒
  //   它可能错过"更早那一笔写"，C 级响应用这组做第二级同字旁路）
  logic         st_wr2_valid_q;
  logic [11:0]  st_wr2_addr_q;
  logic [127:0] st_wr2_data_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        dat_rd_chk_err [1:0];
  logic        dat_wr_en;
  logic [11:0] dat_wr_addr;             // {set[6:0], way[2:0], word[1:0]}
  logic [127:0] dat_wr_data;
  logic [15:0] dat_wr_strb;

  // ---- SEC-DED（openpif_l1d_ecc）：写侧编码 + 读侧纠正 --------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0][6:0]      dat_wr_chk;                 // 写 16 B 的 4 个码
  logic [6:0]           tag_wr_chk_word;            // tag 写校验位
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0][31:0]     dat_rd_corr [1:0];          // 每读口纠正后的 4 个码字
  logic [3:0]           dat_port_corr_f [1:0];
  logic [3:0]           dat_port_unc_f  [1:0];
  logic [1:0]           dat_port_corr, dat_port_unc;
  logic [1:0]           dat_corr_eff, dat_unc_eff;   // 只有真实发生读的拍才上报
  logic [127:0]         dat_rd_corr_w [1:0];        // 展平后的纠正数据（字节索引用）
  logic                 tag_chk_any;
  logic [31:0]          tag_corr_data [L1D_WAYS_L];
  logic                 tag_way_corr [L1D_WAYS_L];
  logic                 tag_way_unc  [L1D_WAYS_L];
  logic                 tag_any_corr, tag_any_unc;

  // store 的 ECC 读写回合并（掩码写必须整字重编码）
  logic                 st_rmw_need, st_rmw_go, port1_used;
  logic                 st_pend_q;
  logic [SET_W-1:0]     st_pend_set_q;
  logic [WAY_W-1:0]     st_pend_way_q;
  logic [1:0]           st_pend_word_q;
  logic [127:0]         st_pend_data_q;
  logic [15:0]          st_pend_be_q;
  logic [27:0]          st_pend_tag_q;
  logic [127:0]         st_merge;
  logic                 st_pend_wr;
  logic                 st_pend_cancel;

  // 单 bit 纠正后的写回（scrub，尽力而为：写口被 fill/store 占用时顺延）
  logic                 scrub_vld_q;
  logic [11:0]          scrub_addr_q;
  logic [127:0]         scrub_data_q;
  logic                 scrub_go;
  logic [1:0]           dat_rd_en_q;
  logic [11:0]          dat_rd_addr_q [1:0];

  logic [SET_W-1:0] tag_rd_set;
  logic             tag_wr_valid;
  logic [WAY_W-1:0] tag_wr_way;
  logic [31:0]      tag_wr_word;
  logic [SET_W-1:0] tag_wr_set;

  genvar gw;
  generate
    for (gw = 0; gw < L1D_WAYS_L; gw++) begin : g_tag
      assign tag_rd_en[gw]   = 1'b1;    // 阵列常读；set 由 tag_rd_set 选择
      assign tag_rd_addr[gw] = {{(10-SET_W){1'b0}}, tag_rd_set};
      assign tag_wr_addr[gw] = {{(10-SET_W){1'b0}}, tag_wr_set};

      openpif_sram_l1d_tag u_tag (
          .clk_i       (clk_i),
          .rd_en_i     (tag_rd_en[gw]),
          .rd_addr_i   (tag_rd_addr[gw]),
          .rd_data_o   (tag_rd_data[gw]),
          .chk_rd_o    (tag_chk_rd[gw]),
          .chk_err_o   (tag_chk_err[gw]),
          .chk_err_i   (1'b0),
          .bit_flip_i  (32'd0),
          .wr_en_i     (tag_wr_en[gw]),
          .wr_addr_i   (tag_wr_addr[gw]),
          .wr_data_i   (tag_wr_data[gw]),
          .wr_strb_i   (1'b1),
          .wr_chk_i    (tag_wr_chk_word)
      );
    end
  endgenerate

  openpif_sram_l1d_data #(.WAY_PAR(L1D_WAYS_L)) u_data (
      .clk_i          (clk_i),
      .rd0_en_i       (dat_rd_ren[0]),
      .rd0_addr_i     (dat_rd_raddr[0]),
      .rd0_data_o     (dat_rd_wide[0]),
      .rd0_chk_o      (dat_rd_chk_wide[0]),
      .rd0_chk_err_o  (dat_rd_chk_err[0]),
      .rd0_chk_err_i  (1'b0),
      .rd0_bit_flip_i (1024'd0),
      .rd1_en_i       (dat_rd_ren[1]),
      .rd1_addr_i     (dat_rd_raddr[1]),
      .rd1_data_o     (dat_rd_wide[1]),
      .rd1_chk_o      (dat_rd_chk_wide[1]),
      .rd1_chk_err_o  (dat_rd_chk_err[1]),
      .rd1_chk_err_i  (1'b0),
      .rd1_bit_flip_i (1024'd0),
      .wr_en_i        (dat_wr_en),
      .wr_addr_i      (dat_wr_addr),
      .wr_data_i      (dat_wr_data),
      .wr_strb_i      (dat_wr_strb),
      .wr_chk_i       (dat_wr_chk)
  );

  // ---- way 切片 + 8:1 mux -------------------------------------------------
  //   阵列一次读出整组 8 way；`dat_rd_data[p]` 是**指定 way**的那个 16 B 字：
  //     FAST=0：B 级发出读（way 已知）→ C 级用寄存的 `dat_rd_way_q[p]` 选；
  //     FAST=1：port0 在 A 级发出（way 未知）→ B 级用当拍比较出的 `way0` 选，
  //             并把结果打一拍到 C 级（`dat_rd_data[0]` 变成 flop）。
  //   两种模式下 C 级看到的数据与"地址含 way 的窄口阵列"逐位相同。
  always_comb begin
    for (int w = 0; w < L1D_WAYS_L; w++) begin
      for (int p = 0; p < 2; p++) begin
        dat_way_dat[p][w] = dat_rd_wide[p][w*128 +: 128];
        dat_way_chk[p][w] = dat_rd_chk_wide[p][w*28 +: 28];
      end
    end
  end

  // ---- SEC-DED 编解码（写侧 1 个编码器 + 读侧 2 口解码 + tag 8 way 解码）----
  // 所有写路径（fill / store 合并 / scrub）都经 `dat_wr_data`，故只需一个编码器。
  /* verilator lint_off UNUSEDSIGNAL */
  // 只用一个方向时另一方向的端口接固定 dummy，避免 PINCONNECTEMPTY。
  // **每个 output 端口必须有独立 dummy**：把 `dec_corr_o`/`dec_uncorr_o` 接到同一
  // 根线等于两个结构驱动，Verilator 容忍、VCS 报 Error-[ICSD]。
  logic [3:0][31:0] ecc_wr_dum_data;
  logic [3:0]       ecc_wr_dum_corr_b;
  logic [3:0]       ecc_wr_dum_unc_b;
  logic [31:0]      ecc_tw_dum_data;
  logic             ecc_tw_dum_corr_b;
  logic             ecc_tw_dum_unc_b;
  logic [1:0][3:0][6:0] ecc_rd_dum_chk;   // 每口 CHUNKS=4 → 4×7 bit（与 enc_chk_o 等宽）
  logic [7:0][6:0]  ecc_tag_dum_chk;
  /* verilator lint_on UNUSEDSIGNAL */
  openpif_l1d_ecc #(.CHUNKS(4)) u_ecc_wr (
      .enc_data_i   (dat_wr_data),
      .enc_chk_o    (dat_wr_chk),
      .dec_data_i   ('0),
      .dec_chk_i    ('0),
      .dec_data_o   (ecc_wr_dum_data),
      .dec_corr_o   (ecc_wr_dum_corr_b),
      .dec_uncorr_o (ecc_wr_dum_unc_b)
  );

  for (genvar gp = 0; gp < 2; gp++) begin : g_ecc_rd
    openpif_l1d_ecc #(.CHUNKS(4)) u_ecc_rd (
        .enc_data_i   ('0),
        .enc_chk_o    (ecc_rd_dum_chk[gp]),
        .dec_data_i   (dat_rd_data[gp]),
        .dec_chk_i    (dat_rd_chk[gp]),
        .dec_data_o   (dat_rd_corr[gp]),
        .dec_corr_o   (dat_port_corr_f[gp]),
        .dec_uncorr_o (dat_port_unc_f[gp])
    );
  end

  for (genvar gt = 0; gt < L1D_WAYS_L; gt++) begin : g_ecc_tag
    openpif_l1d_ecc #(.CHUNKS(1)) u_ecc_tag (
        .enc_data_i   ('0),
        .enc_chk_o    (ecc_tag_dum_chk[gt]),
        .dec_data_i   (tag_rd_data[gt]),
        .dec_chk_i    (tag_chk_rd[gt]),
        .dec_data_o   (tag_corr_data[gt]),
        .dec_corr_o   (tag_way_corr[gt]),
        .dec_uncorr_o (tag_way_unc[gt])
    );
  end

  openpif_l1d_ecc #(.CHUNKS(1)) u_ecc_tag_wr (
      .enc_data_i   (tag_wr_word),
      .enc_chk_o    (tag_wr_chk_word),
      .dec_data_i   ('0),
      .dec_chk_i    ('0),
      .dec_data_o   (ecc_tw_dum_data),
      .dec_corr_o   (ecc_tw_dum_corr_b),
      .dec_uncorr_o (ecc_tw_dum_unc_b)
  );
