// =============================================================================
// openpif_lsu_decl.svh — 声明区与跨页拆分辅助
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：模块内所有顶层声明、x4k 跨 4 KiB 拆分辅助函数、CMO 三态序列与成对 load 状态
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §2 §9
// @agent-caution 声明顺序即使用顺序；切片不得重排，否则 DC/Verilator 会对隐式网络告警
// =============================================================================


  localparam int LANES = 2;

`ifndef SYNTHESIS
  // 仿真侧 trace 文件（+lsu_trace=FILE，见文件末尾的记录点）
  integer lsu_trc_fd;
  string  lsu_trc_path;
`endif

  // ---------------------------------------------------------------------
  // 声明区（先声明，组合块按此顺序引用）
  // ---------------------------------------------------------------------
  logic [1:0] u_is_load, u_is_store, u_is_amo, u_is_sc;
  logic [1:0] u_is_lr, u_is_rmw;
  // CustMemIdx：本 lane 是否为索引形态 / 索引形态的 **store**（数据取自 sidx 口）
  logic [1:0] u_is_idx, u_is_idx_store;
  // FMemIdx store：索引在**第三读口**（rs2 槽位留给了被存的 FPR，见 decode）
  logic [1:0] u_is_idx_store_fp;
  logic [63:0] lsu_idx_val0, lsu_idx_val1;   // AGU 的索引值（整数 rs2 / FMemIdx 第三源）
  logic [1:0] u_is_fp;          // flw/fld/fsw/fsd（opcode 判定，见 lsu_pkg I-4）
  // I-110 CustMemPair：成对 load（`ldd/lwd/lwud`，两个整数目的）与成对 store
  // （`sdd/swd`，两个被存值）。`u_is_pair` = 任一形态（对齐判据对两者一致）。
  logic [1:0] u_is_pair_ld, u_is_pair_st, u_is_pair;
  logic [1:0][3:0] u_pair_bytes;   // 单个元素字节数（4 = W 对，8 = D 对）
  // I-131 CustMemIdx IA/IB（基址自增）：本 lane 是否基址回写形态、ia 位、增量
  logic [1:0]      u_is_upd;
  logic [1:0]      u_upd_ia;
  logic [1:0][63:0] u_upd_inc;
  // 基址回写保持寄存器（1 项：`upd_busy` 保证同拍至多一条 IA/IB 在飞）
  logic            upd_v_q;
  logic [ROB_W-1:0] upd_tag_q;
  logic [PREG_W-1:0] upd_preg_q;
  logic [VA_W-1:0] upd_val_q;
  logic [1:0]      upd_use;        // 本拍用哪个 wb 槽播它
  logic            upd_busy;       // 有一条 IA/IB 在流水/在保持寄存器里

  // AMO/LR/SC（memory.md §8 §9）：AMO 独占发射，读旧值走 lane0 的 load 通路
  logic                 amo_q_v;
  lsu_op_t              amo_q_op, amo_rd_op;
  logic                 amo_go, amo_pre, amo_any_pipe, amo_busy, amo_order_q;
  logic                 amo_wait_fill_q, amo_wait_sq_q;
  logic [SQ_W-1:0]      amo_wait_sq_i_q;
  logic [SQ_W-1:0]      amo_order_sq_q;
  logic                 amo_older_st_pend, amo_rl_wait, amo_push;
  logic [1:0][63:0]     m1_amo_old;
  logic [1:0]           amo_done_v;
  logic [63:0]          amo_rmw_new_raw;
  logic                 sq_upd_v;
  logic [SQ_W-1:0]      sq_upd_idx;
  logic [63:0]          sq_upd_data;
  logic                 sq_upd_skip;
  // LR/SC reservation
  /* verilator lint_off UNUSEDSIGNAL */
  // resv_valid 只作为 CSR/调试观察点（后续 mstatus 侧读取），流水内部只用 resv_hit
  logic                 resv_set_v, resv_clear, resv_valid, resv_hit, resv_hit_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [PA_W-1:0]      resv_set_pa, resv_chk_pa;
  logic [SEQ_W-1:0]     resv_set_seq, st_wr_seq;
  logic [1:0]           resv_set_size, resv_chk_size;
  logic [1:0]           sc_chk_v;
  logic                 st_wr_v;
  logic [PA_W-1:0]      st_wr_pa;
  // 保留位的 LR 影子（供"中间同粒度 store"判定）与被屏蔽后的 SC 命中
  logic [PA_W-4:0]      resv_lr_gran_q;   // 只有粒度位参与比较
  logic [SEQ_W-1:0]     resv_lr_seq_q;
  logic                 sc_iv_st;
  logic                 dr_skip;

  logic [1:0][VA_W-1:0] agu_base;
  logic [1:0][63:0]     agu_imm;
  // CustMemIdx：索引值 / 移位量 / 使能（见 lsu_agu 的 idx_* 端口与 lsu_pkg 的
  // `lsu_is_idx_imm()`；索引值走第二源通路 `issue_sdata_i`）
  logic [1:0][63:0]     agu_idx;
  logic [1:0][1:0]      agu_idx_sh;
  logic [1:0]           agu_idx_en;
  logic [1:0][1:0]      agu_size;
  logic [1:0]           agu_amo;
  logic [1:0]           agu_fp;
  logic [1:0][VA_W-1:0] agu_va;
  // I-206 数据侧：本 lane 的候选地址非 canonical（已在 exec 的 AGU 侧按 Sv39
  //   生效门控），这里再按 lane 的**来源合格性**收窄（见 lsu_iss.svh 的 assign）。
  //   标志 + 64 位 VA 高位必须与 op_e1/op_m1 同条件推进到 M1（异常在 M1 才报给 WB，
  //   `op.exc_tval` 只有 39 位）。
  logic [1:0]                 canon_fault;
  logic [1:0]                 canon_e1, canon_m1;
  logic [1:0][63-VA_W:0]      canon_hi_e1, canon_hi_m1;
  logic [1:0][3:0]      agu_off, agu_nbytes;
  /* verilator lint_off UNUSEDSIGNAL */
  // AGU 的窗口字节使能与跨窗标志在 top 不使用：store 的 16 B 掩码在 drain 期按
  // `pa[3:0]` 重算（跨窗拆两拍由 dr_cross 处理）。保留连线使 AGU 端口契约在
  // 单元 TB 与集成处一致。
  logic [1:0][15:0]     agu_belo, agu_behi;
  logic [1:0]           agu_xwin, agu_x4k, agu_misalign;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [1:0]            lq_av, lq_ar;
  logic [1:0]            lq_comp_v;
  logic [1:0][LQ_W-1:0]  lq_comp_i;
  // I-110：重发请求口 2 → 3（第 3 口 = 成对 load 低半在 nc 通路上完成后的重发）
  logic [2:0]            lq_rset_v;
  logic [2:0][LQ_W-1:0]  lq_rset_i;
  logic [2:0]            lq_rset_mshr;
  logic [2:0][3:0]       lq_rset_id;
  logic [2:0][SQ_W-1:0]  lq_rset_sq;
  logic [2:0]            lq_rset_nowait;
  logic                  lq_st_ack_v;
  logic [SQ_W-1:0]       lq_st_ack_i;
  logic                  lq_fill_v;
  logic [3:0]            lq_fill_id;
  logic                  lq_disp_v;
  logic [LQ_W-1:0]       lq_disp_i;
  logic                  lq_rpl_v;
  logic [LQ_W-1:0]       lq_rpl_i;
  logic                  lq_blk;
  logic [LQ_W:0]         lq_count;
  /* verilator lint_off UNUSEDSIGNAL */
  // LQ 读口返回完整 entry，top 只用 replay 重发需要的字段（地址/尺寸/标签）；
  // 其余 valid/replay 状态由 LQ 内部维护，不外露（避免双份状态）。
  lsu_lq_entry_t         lq_rd_entry;
  logic                  lq_rd_is_lr;
  logic                  lq_rd_is_fp;
  // `all_done_o`：所有有效 load 项都完成（AMO release 等强判据）。
  // `bar_ok_o`：屏障感知版本 —— 去掉"等未退休 store 写回"的自环项（I-141），
  //   屏障完成用这个（见 openpif_lq.sv 的 `bar_exempt`）。
  logic                  lq_all_done;
  logic                  lq_bar_ok;

  logic [1:0]            sq_av, sq_ar;
  logic [1:0]            sq_alloc_fault;
  logic                  sq_dr_v;
  logic [SQ_W-1:0]       sq_dr_i;
  // SQ drain 口同样给完整 entry；valid/committed/wb_ack/is_sc 由 SQ 内部保证，
  // top 只用 pa/size/data/rob_tag/nc/fault/lo_done。
  lsu_sq_entry_t         sq_dr_entry;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                  sq_dr_lo_done, sq_dr_ack;
  logic                  sq_full;
  logic                  sq_cmt_pend;   // SQ 里仍有「已退休未写回」的 store（向量访存顺序门）
  // `sq_empty`（SQ 全空）**不是**屏障判据（见 `sq_bar_ok`）：只留给 SIM 侧的
  // trace/看门狗打印"SQ 全空"这一项，综合侧无负载。
  /* verilator lint_off UNUSEDSIGNAL */
  logic                  sq_empty;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SQ_W:0]         sq_count;
  logic [SQ_ENTRIES-1:0]            sq_cam_v;
  logic [SQ_ENTRIES-1:0][PA_W-1:0]  sq_cam_pa;
  logic [SQ_ENTRIES-1:0][63:0]      sq_cam_data;
  // I-110：CAM 的访问字节数（5 bit；成对 store = 2×元素（最大 16），普通 store = 元素）
  logic [SQ_ENTRIES-1:0][4:0]       sq_cam_nbytes;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_cam_seq;
  logic [SQ_ENTRIES-1:0]            sq_cam_nc, sq_cam_sc;
  logic [SQ_ENTRIES-1:0]            sq_cam_pair;   // I-110：成对 store（不转发）
  // AMO RMW 项位图 + "RMW 终值未落覆盖表"视图（定义见下方 AMO/SC 覆盖记录块；
  // 前置声明：st_fwd 例化（g_fwd）在本块之前就要引用 `sq_amo_pend`）
  logic [SQ_ENTRIES-1:0]            sq_amo_q;
  logic [SQ_ENTRIES-1:0]            sq_amo_pend;

  // ---- D-1：SQ 的"地址已知"广播（早期地址写 ∪ 已发射项）--------------------
  //   本波只建通路（SQ 侧写口已接 0），I1 的别名比较在第二段接上；先在这里把
  //   端口消费掉，避免空连接/未用告警。
  logic [SQ_ENTRIES-1:0]            sq_ead_valid;
  logic [SQ_ENTRIES-1:0][11:0]      sq_ead_off;
  logic [SQ_ENTRIES-1:0][4:0]       sq_ead_nbytes;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] sq_ead_seq;
  logic [SQ_ENTRIES-1:0]            sq_ead_xpage;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                             unused_sq_ead;
  assign unused_sq_ead = &{1'b0, sq_ead_valid, sq_ead_off, sq_ead_nbytes, sq_ead_seq,
                            sq_ead_xpage};
  /* verilator lint_on UNUSEDSIGNAL */

  logic [SEQ_W-1:0] seq0, seq1;
  // D-1：早期地址写的程序序键（唯一真源；赋值见 `po_base` 之后）
  logic [SEQ_W-1:0] ead_wr_seq;
  // `po_base` 声明必须在 `u_sq` 实例化**之前**（VCS：先用后声明会按 1 bit 隐式
  //   线网固定，IPDW/PCWM 直接判假——po_base_i 只收到 1 bit）。
  logic [SEQ_W-1:0] po_base;

  lsu_op_t rpl_op;
  logic     rpl_go;
  // ---- I-104：DTLB 翻译前端（实例见“新发射候选 op”之后）-------------------
  logic                       rpl_cand;      // lane0 的重放候选（不等翻译结果）
  logic                       rpl_x4k_hi;    // 重放高半：VA 换成下一页页首
  logic [1:0]                 tlb_ok, tlb_need, tlb_lane_v, tlb_lane_store;
  logic [1:0][VA_W-1:0]       tlb_lane_va;
  logic [1:0][1:0]            tlb_lane_acc;
  lsu_op_t                    cand [1:0];    // 本拍两条新发射候选（含 PA/属性）
  logic [1:0][PA_W-1:0]       tlb_pa;
  logic [1:0][1:0]            tlb_fault;
  logic [1:0][4:0]            tlb_cause;
  logic [1:0][VA_W-1:0]       tlb_tval;
  logic [1:0][5:0]            tlb_attr;
  logic                       tlb_store_busy;
  logic [1:0]                 cand_nc_va;    // VA 侧 PMA 译码（拆分资格判定用）
  logic [1:0]                 cand_local_fault;
  // I-202：NC/Device 访问必须**自然对齐**（从而完整落在它的单个 8 B 块内）。
  //   nc_path 的 beat 只有一个 8 B（memory.md §15），`off + nbytes > 8` 会被
  //   `lsu_load_align` 移出界 ⇒ 零填充（数据静默变 0）。这条口径只能判“故障”：
  //   像可缓存 load 那样拆两拍需要与总线 beat 重组，本实现不声称该能力；规范对
  //   Device 的非对齐访问本就允许 trap（§11 的非对齐承诺只覆盖可缓存整数访问）。
  logic [1:0]                 cand_nc_blk_f; // nc 且 off+nbytes 越出 8 B 块
  logic [1:0] i1_vld, accept_new, pre_ok, new_ok, room;
  // 预仲裁源有效（不含 L1D 授权反馈）：lane0 = AMO 读出 / LQ 重放 / 新发射，
  //   lane1 = 新发射。用于在 I1 拍就发出 L1D 请求（I-14），同时避免
  //   `请求 → 授权 → 受理 → 请求` 的组合环。
  logic [1:0] src_pre_v;
  logic [1:0] ld_gnt_ok;   // 本拍要发的 L1D 请求已被授权（不需要请求则恒 1）
  logic [1:0] e1_vld, e1_hold, e1_go, e1_free;
  logic [1:0] fl_kill_i1, fl_kill_e1, fl_kill_m1;
  logic [1:0] m1_vld;
  // LQ 槽有效性（当前拍）：load 的 in-flight op 只要其 LQ 槽已死，就必须在流水里
  // 被杀/停止推进——不以 rob_tag 比较为准（tag 在索引复用/世代分叉时会与 LQ 的
  // flush 判据不一致，实测导致"槽被清、下一拍仍完成"）。
  logic [LQ_ENTRIES-1:0] lq_vld_vec;
  logic [LQ_ENTRIES-1:0] lq_fl_vec;   // 本拍被 flush 清掉的 LQ 槽
  logic [1:0] slot_dead_e1, slot_dead_m1;
  // I-98 属主（代）检查：3 个口 = M1 lane0 / M1 lane1 / ncwb 保持项
  logic [2:0]            lq_own_chk_valid;
  logic [2:0][LQ_W-1:0]  lq_own_chk_idx;
  logic [2:0][ROB_W-1:0] lq_own_chk_tag;
  logic [2:0]            lq_own_chk_ok;

  lsu_op_t op_e1 [1:0];
  lsu_op_t op_m1 [1:0];

  // =====================================================================
  // I-100b：MM=1 时跨 4 KiB 页的整数 load 拆两拍
  //   L1D 一拍只读一个 set（一个 tag 口），跨 4 KiB 的访存必然落在两行/两页上 ⇒
  //   必须拆。第 1 拍把 `nbytes` 截到页尾、读回低半并存进 split 槽（按
  //   {lq_idx, rob_tag, seq} 标识），置 LQ replay；第 2 拍把地址改到**下一页页首**
  //   （当前 PA=VA 恒等映射；接入 DTLB 后这里换成第二个翻译结果），读回高半并与
  //   槽里的低半拼接。槽是"部分结果缓存"：满时按轮转指针覆盖，被覆盖的项重新做
  //   一次低半读，因此无活锁、无结构上限假设；flush 按 tag 清年轻项。
  //   范围：仅**可缓存整数 load**。nc/Device 是单拍总线语义（仍按 MM 前口径 trap），
  //   AMO/LR/SC 是原子访问（不可拆分，仍 trap），FP load 仍按自然对齐 trap。
  //   驱动约定（VCS Error-[ICPD]）：`x4k_*` 只在下面那个 "M1 拆分判定" comb 里驱动；
  //   主 M1 comb 只写 `m1_x4k_*_r` 请求位，二者单驱动、无环。
  localparam int X4K_N = 8;
  logic [X4K_N-1:0][LQ_W-1:0]   x4k_idx_q;
  logic [X4K_N-1:0][ROB_W-1:0]  x4k_tag_q;
  logic [X4K_N-1:0][SEQ_W-1:0]  x4k_seq_q;
  logic [X4K_N-1:0][3:0]        x4k_nlo_q;
  logic [X4K_N-1:0][63:0]       x4k_lo_q;
  logic [X4K_N-1:0]             x4k_v_q;
  logic [2:0]                   x4k_rr_q;

  logic [1:0]                   x4k_split_m1;   // 本拍 M1 是拆分 load
  logic [1:0]                   x4k_hi_m1;      // 1 = 高半（pass2）
  logic [1:0][2:0]              x4k_sel_m1;     // 命中的槽号
  logic [1:0][X4K_N-1:0]        x4k_hit_m1;     // 槽命中向量（M1）
  logic [1:0][2:0]              x4k_alloc_idx;  // 低半分配的槽号
  logic [1:0]                   x4k_save;       // 低半存槽（单驱动：拆分判定块）
  logic [1:0]                   x4k_free;       // 高半释放槽（单驱动：拆分判定块）
  logic [1:0][3:0]              x4k_save_nlo;
  logic [1:0][63:0]             x4k_save_data;
  // 主 M1 comb 的"请求位"（只在这里驱动；由拆分判定块组合成 x4k_*）
  logic [1:0]                   m1_x4k_save_r;
  logic [1:0]                   m1_x4k_free_r;
  logic [1:0][3:0]              m1_x4k_nlo_r;
  logic [1:0][63:0]             m1_x4k_data_r;

  // 跨 4 KiB 判定与低半字节数（页内 va + nbytes > 0x1000）
  /* verilator lint_off UNUSEDSIGNAL */   // pa 只用 [11:0]
  function automatic logic x4k_cross(input logic [PA_W-1:0] pa, input logic [3:0] nb);
    x4k_cross = (nb != 4'd0) &&
                (({1'b0, pa[11:0]} + {9'd0, nb}) > 13'h1000);
  endfunction

  function automatic logic [3:0] x4k_nlo(input logic [PA_W-1:0] pa, input logic [3:0] nb);
    x4k_nlo = x4k_cross(pa, nb) ? 4'(13'h1000 - {1'b0, pa[11:0]}) : nb;
  endfunction

  // 槽命中（按 {lq_idx, rob_tag, seq} 三元组，避免 lq 索引复用/tag 回卷误匹配）
  function automatic logic [X4K_N-1:0] x4k_hit_vec(input logic [LQ_W-1:0]  idx,
                                                   input logic [ROB_W-1:0] tag,
                                                   input logic [SEQ_W-1:0]  sq);
    x4k_hit_vec = '0;
    for (int k = 0; k < X4K_N; k++)
      x4k_hit_vec[k] = x4k_v_q[k] && (x4k_idx_q[k] == idx) &&
                       (x4k_tag_q[k] == tag) && (x4k_seq_q[k] == sq);
  endfunction

  function automatic logic [2:0] x4k_first_hit(input logic [X4K_N-1:0] v);
    x4k_first_hit = '0;
    for (int k = X4K_N - 1; k >= 0; k--) if (v[k]) x4k_first_hit = 3'(k);
  endfunction

  // 重放候选是否落在「拆分高半（pass2）」。I-104：接了 DTLB 之后第二半的地址必须
  // 是**下一页页首**（VA 相邻的两页可以映射到不连续的 PA），所以翻译请求的 VA
  // 要在发起前就定下来；这里与 I1 拆分块**同口径**（同一批字段、同一个槽判定）。
  function automatic logic x4k_hi_of(input lsu_op_t o);
    logic [X4K_N-1:0] hv;
    x4k_hi_of = 1'b0;
    // I-110：成对 load 有自己的两遍机制（`pair_hi_q`），必须与跨页拆分互斥，
    //   否则同一条 load 会同时被两个两遍机制改写地址/宽度。
    if (mm_i && o.is_replay && o.is_load && !o.fault && !o.nc &&
        !o.amo_rd && !o.is_fp && !o.is_pair) begin
      hv = x4k_hit_vec(o.lq_idx, o.rob_tag, o.seq);
      x4k_hi_of = (hv != '0);
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic [1:0]           fwd_hit_e1, fwd_rpl_e1;
  logic [1:0][63:0]     fwd_data_e1;
  logic [1:0][SQ_W-1:0] fwd_wait_e1;
  logic [1:0]           fwd_hit_m1, fwd_rpl_m1;
  logic [1:0][63:0]     fwd_data_m1;
  logic [1:0][SQ_W-1:0] fwd_wait_m1;

  logic [1:0]           ld_req_v, ld_req_r;
  logic [1:0][PA_W-1:0] ld_req_pa;
  logic [1:0][3:0]      ld_req_off, ld_req_nbytes;
  logic [1:0]           ld_rsp_v, ld_rsp_hit, ld_rsp_miss, ld_rsp_full;
  logic [1:0][3:0]      ld_rsp_miss_id;
  logic [1:0][3:0]      ld_rsp_off, ld_rsp_nbytes;
  logic [1:0][255:0]    ld_rsp_win;
  // L1D 的 E1 快口（L1D_FASTHIT=1 时有效）：B 级即出数，用于同拍唤醒/前递
  //   F-2：L1D 源的 E1 快口已在 `openpif_lsu_wb.svh` 的 `e1_fast_v` 关断
  //   （B 级数据可能与 M1 分叉）；这两根仍连到本模块，供断言/修复后原位打开。
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]           ld_e1_v, ld_e1_hit;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0][3:0]      ld_e1_off, ld_e1_nbytes;
  logic [1:0][255:0]    ld_e1_win;
  logic [1:0]           e1_fast_v;
  logic [1:0][63:0]     e1_fast_data;
  // L1D 的 store 整字写事件（I-15 断言与 PMU 用）
  logic                 l1d_st_wr_pulse;
  logic [8:0]           l1d_st_wr_sw;
  logic [15:0]          l1d_st_wr_be;
  logic [26:0]          l1d_st_wr_tag;
  logic                 l1d_st_v, l1d_st_r, l1d_st_done, l1d_st_miss;
  logic [PA_W-1:0]      l1d_st_pa;
  logic [127:0]         l1d_st_data;
  logic [15:0]          l1d_st_be;
  logic                 l1d_l2_req_v, l1d_l2_req_r, l1d_l2_rsp_v;
  logic [2:0]           l1d_l2_req_type;
  logic [PA_W-1:0]      l1d_l2_req_pa;
  logic [3:0]           l1d_l2_req_id;
  logic                 l1d_fill_v, l1d_mshr_full, l1d_evt_miss;
  logic                 l1d_parity, l1d_rsp_err;
  logic [3:0]           l1d_fill_id;

  logic                 nc_req_v, nc_req_r, nc_busy;
  logic [63:0]          nc_data;
  logic                 nc_done_v, nc_done_store, nc_done_err, nc_done_fp;
  logic [6:0]           nc_done_idx;
  logic [ROB_W-1:0]     nc_done_tag;
  logic                 nc_l2_req_v, nc_l2_req_r, nc_l2_rsp_v;
  logic [2:0]           nc_l2_req_type;
  logic [PA_W-1:0]      nc_l2_req_pa;
  logic [3:0]           nc_l2_req_id;

  // ---- 非缓存原子（I-170）与跨 hart 保留（I-171）-------------------------
  //   AMO/SC 的 nc 请求带原子属性；LR 带 exclusive 属性（ARLOCK），响应回报
  //   slave 监视器是否授予。AMO/SC 完成不再走 ncwb（没有 LQ 项），由下面的
  //   挂起寄存器接住，再在下一次注入的 M1 完成（写回 + 覆盖表 + 出队）。
  logic                 nc_req_is_atomic, nc_req_is_sc, nc_req_excl, nc_req_is_lr;
  amo_op_e              nc_req_amo_op;
  logic [1:0]           nc_req_size;
  logic [SEQ_W-1:0]     nc_req_lr_seq;
  logic                 nc_l2_req_lock;
  logic                 nc_done_atomic, nc_done_sc, nc_done_excl;
  logic [63:0]          nc_done_new;
  logic                 m1_amo_disp, m1_sc_disp;   // 本拍 M1 发 AMO/SC 的 nc 请求
  logic                 amo_wait_nc_q;             // AMO 的 nc 原子序列在途
  logic                 amo_nc_ok_q;               // 响应已到，等下一次注入消费
  logic [63:0]          amo_nc_old_q, amo_nc_new_q;
  logic                 sc_nc_go_q;                // SC 的独占写已发出
  logic                 sc_nc_ok_q;                // 写响应已到
  logic                 sc_nc_succ_q;
  logic                 lr_pend_q;                 // 有更老的在飞 LR
  logic [ROB_W-1:0]     lr_tag_q;
  logic                 resv_global;               // 本地保留由 slave monitor 裁决
  logic                 resv_set_v_nc, resv_set_global_nc;
  logic [PA_W-1:0]      resv_set_pa_nc;
  logic [1:0]           resv_set_size_nc;
  logic [SEQ_W-1:0]     resv_set_seq_nc;
  // 在途 nc 请求的 LR 语义（完成时置保留）
  logic                 ncreq_is_lr_q;
  logic [PA_W-1:0]      ncreq_pa_q;
  logic [1:0]           ncreq_size_q;
  logic [SEQ_W-1:0]     ncreq_seq_q;
  logic                 sq_upd_wdone;              // 覆盖项：存储已由 nc 原子序列写过

  // ---- 总线错误（SLVERR/DECERR）→ 架构 access fault 的状态 -------------------
  //   load 侧（含 LR）在 ncwb 播出的完成项上带 cause 5；store/AMO/SC 侧带 cause 7。
  //   精确性：load/AMO/SC 的 ROB 项在总线响应到达前不会完成；plain NC store 则在
  //   **ROB 头**（=`seq==po_base`）时才发总线写，写响应回来后才完成 ROB 项（见
  //   `ncs_*` 与 `openpif_lsu_sq` 的 head-NC drain 口），因此异常一定落在退休之前。
  logic [VA_W-1:0]      nc_req_va;      // 本拍 nc 请求的访问 VA（mtval）
  logic [VA_W-1:0]      ncreq_va_q;     // 在途 nc 请求的 VA
  logic [VA_W-1:0]      ncld_va_q;      // nc load 保持项的 VA
  logic                 ncwb_err_q;     // nc load 完成带总线错误
  logic [VA_W-1:0]      ncwb_va_q;
  // plain NC store 的完成项（写响应后）——独立于 M1，占用普通 wb 槽
  logic                 ncs_v_q;
  logic [ROB_W-1:0]     ncs_tag_q;
  logic                 ncs_err_q;
  logic [VA_W-1:0]      ncs_va_q;
  logic                 ncs_use0, ncs_use1;
  // SC 无可写保留时先做一次 NC 读探测地址可达性（见 m1 的 SC 分支：reference
  //   模型对未映射 PA 的 SC 同样报 access fault）；探测结果走 sc_nc_ok 完成通路。
  logic                 sc_probe_q;
  logic                 m1_sc_probe_disp;
  // AMO/SC 的 nc 事务收到总线错误：等下一次 M1 注入时以 cause 7 完成（精确异常）
  logic                 nc_atom_err_q;
  logic [VA_W-1:0]      nc_atom_va_q;
  logic [1:0]           m1_bus_err;     // 本拍 M1 完成项带 access fault（cause 7）
  // 每个 SQ 项：访问 VA（nc store 的 mtval；SQ 阵列行宽固定 203 b，不扩阵列）
  logic [SQ_ENTRIES-1:0][VA_W-1:0] sq_va_q;
  // 每个 SQ 项：CustMemIdx 的基址回写（IA/IB）。这类 store 的第二个完成项
  //   （基址）仍走 M1 的 `m1_upd_latch`，因此它保留 M1 完成（总线错误对这类
  //   极少见形态不保证退休前精确）；nc store 的提前 drain 必须排除它们。
  logic [SQ_ENTRIES-1:0] sq_upd_q;

  logic                 ncwb_vld_q;
  logic                 ncwb_kill_q;      // 该 nc 完成属于已被 flush 的错误路径：不写回、不完成 LQ
  logic                 ncwb_fp_q;
  logic [63:0]          ncwb_data_q;
  logic [ROB_W-1:0]     ncwb_tag_q;
  logic [PREG_W-1:0]    ncwb_dst_preg_q;  // nc 完成项的目的 preg（随请求登记）
  logic [PREG_W-1:0]    ncreq_preg_q;     // 在途 nc 请求的目的 preg
  logic [LQ_W-1:0]      ncwb_idx_q;
  // I-110：nc 通路上的"成对 load 低半"标记。低半完成项照常写 preg1，但**不完成
  //   LQ**，而是置 `pair_hi_q` 并走第 3 个重发口再看一遍高半（高半那一遍的标记
  //   为 0 ⇒ 它的完成项正常完成 LQ）。
  logic                 ncwb_pair_q;
  logic                 ncreq_pair_q;
  logic                 ncld_pair_q;
  // nc load 保持寄存器：M1 无法就地停住，nc 通路忙时请求落盘后重试（B-15）
  logic                 ncld_pend_q;
  logic [PA_W-1:0]      ncld_pa_q;
  logic [3:0]           ncld_off_q, ncld_nbytes_q;
  logic                 ncld_uns_q, ncld_fp_q;
  logic [ROB_W-1:0]     ncld_tag_q;
  logic [PREG_W-1:0]    ncld_dst_preg_q;
  logic [LQ_W-1:0]      ncld_idx_q;
  // I-171：nc LR 的保留语义随保持项一起落盘（完成拍据此置保留位）
  logic                 ncld_lr_q;
  logic [1:0]           ncld_size_q;
  logic [SEQ_W-1:0]     ncld_seq_q;

  logic                 bar_pending_q, bar_fence_q, bar_sync_q, bar_cmo_q;
  logic                 bar_done, pipe_busy, nc_gate, nc_any_pipe;
  // 屏障的 store 侧判据：无"已退休未写回"的 store，写口也无在途请求。声明前置
  //   （LQ 的屏障感知判据要用它做豁免前提，DC 要求声明先于使用）。
  logic                 sq_bar_ok;

  // ---- CustCmo 整表维护（dcache.call / ciall / iall）三态序列 ----------
  //   CMO_IDLE → CMO_DRAIN（SQ/LQ/流水排空）→ CMO_EXEC（对 L1D 发维护请求，
  //   call 的 clean 段与 iall 的扫表段严格串行）→ CMO_QUIET（4 拍静默）
  //   → CMO_DONE（抬高 cmo_done_o 一个同步周期）。
  //   `bar_cmo_q` 在整个序列期间为 1：`new_ok` 由此拦住 CMO 之后的访存发射，
  //   ROB 的按序退休保证它们也不会先于 CMO 退休（顺序语义）。
  typedef enum logic [2:0] {
    CMO_IDLE  = 3'd0,
    CMO_DRAIN = 3'd1,
    CMO_EXEC  = 3'd2,
    CMO_QUIET = 3'd3,
    CMO_DONE  = 3'd4
  } cmo_state_e;

  cmo_state_e  cmo_st_q;
  logic [1:0]  cmo_kind_q;
  logic [1:0]  cmo_phase_q;    // EXEC 子阶段：0=clean 段 1=段间空拍 2=iall 段
  logic [1:0]  cmo_qcnt_q;
  logic        cmo_l1d_req_q;  // 到 L1D 的 req（寄存器输出，打断组合环）
  logic [1:0]  cmo_l1d_kind_q;
  logic        l1d_cmo_done;   // L1D 的完成电平（req 期间）

  // 本次请求是否需要各段（kind 在 CMO_IDLE 拍采样）
  logic        cmo_need_clean, cmo_need_inval;
  logic        cmo_op_done;    // 序列完成（CMO_DONE 状态）

  assign cmo_need_clean = (cmo_kind_q == 2'b01) || (cmo_kind_q == 2'b10);
  assign cmo_need_inval = (cmo_kind_q == 2'b10) || (cmo_kind_q == 2'b11);
  assign cmo_op_done    = (cmo_st_q == CMO_DONE);

  logic                 dr_v, dr_fault, dr_nc, dr_l1d, dr_cross, dr_part;
  logic [PA_W-1:0]      dr_pa;
  logic                 dr_nc_ack;

  //   `m1_exc`/`m1_st` 在本文件后段才 assign，但声明放在这里（VCS 要求先声明
  //   后使用：I-131 的保持寄存器块在 assign 之前就引用它们）
  logic [1:0]           m1_wb, m1_comp, m1_rset, m1_rset_mshr, m1_nc_load;
  // I-210：NC 请求的"意图"与"去向"必须分开。`m1_nc_want` = 本拍 M1 有一条
  //   nc load 想发请求；`nc_ld_absorb` = 本拍它真的被 nc 通路吸收（直发进
  //   nc_path，或落进唯一的保持寄存器）。`m1_nc_load = want & absorb`，没被吸收
  //   的项由 m1.svh 改为 LQ 重发 —— 请求脉冲**不得**静默消失（par-perf 65.4M：
  //   同一拍另一 lane 也有一条 nc load，窄路只认 lane0，lane1 的请求凭空蒸发，
  //   nc_gate 随即释放而 LQ 项永远等不到完成）。
  logic [1:0]           m1_nc_want;
  logic [1:0]           nc_ld_absorb;
  // 因"没拿到 nc 通路"而改判的重发没有外部等待目标 ⇒ LQ 走 nowait
  //   （否则会错误地 waiting 在 `wait_sq=0` 的任意 SQ 项上，可能永不到来）。
  logic [1:0]           m1_nc_rpl_nt;
  logic [1:0]           m1_exc, m1_st;
  logic [1:0]           wb_dead_now;      // I-98：本拍写回 tag 属于已作废代
  logic                 ncwb_owner_ok;    // I-98：ncwb 保持项的 LQ 属主仍是它自己
  logic [PREG_W-1:0]    lq_rd_dst_preg;   // replay 项的目的 preg（LQ flop 影子）
  logic [PREG_W-1:0]    lq_rd_dst_preg2;  // 第二目的 preg（I-110，同上）
  logic [9:0]           lq_rd_upd;        // 基址回写信息 `{en, ia, inc}`（I-131）
  logic [PREG_W-1:0]    nc_req_preg;      // nc 请求的目的 preg
  logic                 nc_req_pair;      // 该 nc 请求是成对 load 的**低半**（I-110）
  logic                 pair_nc_lo;       // 本拍 ncwb 播出的是成对 load 的低半
  // ---- I-110：成对 load（`th.ldd`）的两遍状态 ---------------------------------
  //   `pair_hi_q[lq_idx] = 1` ⇔ 该 LQ 项的低半已经读回并写进 preg1，下一次重发是
  //   **高半**（地址 +8、目的 preg 换成 preg2）。状态放在 LSU 的 flop 影子（按
  //   LQ 索引），随 LQ 的分配/冲刷清零；这样重发 op 只需 `{lq_idx, rob_tag, seq}`
  //   就能重建第二遍，不必把 pass 号塞进 161 b 的 LQ 阵列字。
  logic [openpif_params_pkg::LQ_ENTRIES-1:0] pair_hi_q;
  logic [1:0]           pair_hi_m1;       // 本拍 M1 是成对 load 的第二遍
  logic [1:0]           pair_lo_m1;       // 本拍 M1 是成对 load 的第一遍（低半，写 preg1）
  logic [1:0]           pair_set_m1;      // 低半数据到手 ⇒ 置 pair_hi_q 并重发
  logic                 rpl_pair_hi;      // 重放候选是成对 load 的第二遍
  logic [SQ_W-1:0]      fwd_idx_e1 [1:0];
  logic [1:0][63:0]     m1_data;
  logic [1:0][3:0]      m1_rset_id;
  logic [1:0][SQ_W-1:0] m1_rset_sq;
  logic [1:0][4:0]      m1_exc_cause;

  // =====================================================================
  // RVV S3：向量访存组引擎（openpif_lsu_vec_mem）的接口与阻塞
  // =====================================================================
  //   向量口只在 `ENABLE_RVV` 打开后才可能有请求（core_top 把未接线的请求
  //   恒 0）；`vec_blk` 把「向量占用内存子系统」的事实并进标量发射判据 ——
  //   `ENABLE_RVV=0` 时它恒 0，标量路径逐位不变。
  logic                     vec_req_valid, vec_req_ready, vec_req_v_gated;
  logic                     vec_req_we;
  logic [VA_W-1:0]          vec_req_va;
  logic [4:0]               vec_req_nbytes;
  logic [127:0]             vec_req_wdata;
  logic [15:0]              vec_req_be;
  logic [7:0]               vec_req_elem_idx;
  logic                     vec_rsp_valid, vec_rsp_ready;
  logic [127:0]             vec_rsp_rdata;
  logic [15:0]              vec_rsp_be;
  logic [7:0]               vec_rsp_elem_idx;
  logic                     vec_rsp_fault;
  logic [4:0]               vec_rsp_cause;
  logic [VA_W-1:0]          vec_rsp_tval;
  logic [3:0]               vec_rsp_fault_boff;
  // DTLB 共享口（向量）
  logic                     vec_tlb_v;
  logic [VA_W-1:0]          vec_tlb_va;
  logic [1:0]               vec_tlb_acc;
  logic                     vec_tlb_ok;
  logic [PA_W-1:0]          vec_tlb_pa;
  logic [1:0]               vec_tlb_fault;
  logic [4:0]               vec_tlb_cause;
  logic [VA_W-1:0]          vec_tlb_tval;
  logic [5:0]               vec_tlb_attr;
  // L1D 共享端口上的向量请求（load 只占 lane0 读口；store 占唯一写口）
  logic                     vec_ld_v;
  logic [PA_W-1:0]          vec_ld_pa;
  logic [3:0]               vec_ld_off, vec_ld_nbytes;
  logic                     vec_st_v;
  logic [PA_W-1:0]          vec_st_pa;
  logic [127:0]             vec_st_data;
  logic [15:0]              vec_st_be;
  // 与标量共享 L1D 端口时的本拍占用（标量优先；两者不会同时成立）
  logic                     vec_ld_go, vec_ld_r;
  logic                     vec_st_go, vec_st_r;
  // 忙 / 环境静默 / 发射阻塞
  logic                     vec_busy;
  logic                     vec_env_idle;
  logic                     vec_go;
  logic                     vec_blk;
