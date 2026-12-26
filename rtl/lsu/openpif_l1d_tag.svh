// =============================================================================
// openpif_l1d_tag.svh — 端口仲裁/tag 比较/way 选择
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：load/store/PTW 三源端口仲裁、tag 比较与 way 选择、victim 选择、tag ECC
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §5
// @agent-caution B 级比较与 C 级数据拍位固定；仲裁优先级改变会影响命中延迟
// =============================================================================

  // ---- PTW probe FSM（A: tag 口 -> B: 比较 -> 等读口 -> C: 出数据）--------
  //   probe 不占 L1D 的 2 lane 响应流水（不改 `m1_vld_q`/`ld_rsp_*` 时序），
  //   自己走一条可停的小状态机；所有争用点都让核心先走（grant 链最后、读口 1
  //   在 `dat_rd_en[1]` 空闲时、fill/wb/RMW 期间不接）。
  //   声明前置：下面的 tag 口 grant 链要判 `pb_idle`（DC 要求先声明后使用）。
  typedef enum logic [1:0] {
    PB_IDLE = 2'd0,
    PB_TAG  = 2'd1,   // 比较拍（tag_corr_data 对应本 probe 的 set）
    PB_RD   = 2'd2    // 等数据读口
  } pb_state_e;

  pb_state_e         pb_st_q;
  logic              pb_idle;
  logic              cmp_ptw_q;
  logic [PA_W-1:0]   cmp_ptw_pa_q;
  logic [SET_W-1:0]  ptw_set_q;
  logic [WAY_W-1:0]  ptw_way_q;
  logic [WORD_W-1:0] ptw_word_q;
  logic              ptw_hi_q;      // 该 8 B 在 16 B 字里的高/低半（pa[3]）
  logic              ptw_dat_req, ptw_dat_go, ptw_dat_vld_q;

  assign pb_idle     = (pb_st_q == PB_IDLE);
  assign ptw_dat_req = (pb_st_q == PB_RD);

  // ---- tag 口申请（grant）：一拍服务一个 set ------------------------------
  //   这三个寄存器在 grant 公式里就要用（`b_need_port0`），故声明前移；
  //   驱动仍在下面的 B 级时序块里。
  logic              cmp_vld_q [1:0];
  logic              cmp_both_q;
  logic              cmp_xwin_q [1:0];
  logic [SET_W-1:0]  set0, set1, set_st, set_ptw;
  logic              xwin0, xwin1;
  logic              grant0, grant1, grant_st, grant_both, grant_ptw, grant_cln;
  logic              grant_line;   // I-595：按行维护的 tag 读口授予
  // I-14（top 侧三级流水）：`ld_req_ready_o` 的语义改为"**若本拍有请求就一定授予**
  //   的条件"，与 `ld_req_valid_i` 无关。原因：top 在 I1 拍就用组合地址发请求，
  //   而请求有效本身又依赖"受理"，受理又要看授权 —— 若 ready 里含 valid，
  //   `valid → ready → 受理 → valid` 就是组合环（Verilator UNOPTFLAT）。
  //   实现上 `grantX = ld_req_valid_i[X] && gnt_nvX`，行为与旧版逐拍等价。
  logic              gnt_nv0, gnt_nv1;

  assign set0   = ld_req_pa_i[0][SET_W+5:6];
  assign set1   = ld_req_pa_i[1][SET_W+5:6];
  assign set_st = st_pa_i[SET_W+5:6];
  assign set_ptw = probe_req_pa_i[SET_W+5:6];
  assign xwin0  = ({1'b0, ld_req_off_i[0]} + {1'b0, ld_req_nbytes_i[0]}) > 5'd16;
  assign xwin1  = ({1'b0, ld_req_off_i[1]} + {1'b0, ld_req_nbytes_i[1]}) > 5'd16;

  // lane0 恒为最高优先：写回读口占用（`wb_busy`）时只接不跨窗的 lane0。
  // FAST 模式（命中 2 拍）下 port0 在 B 级还要服务"lane1 跨窗高半"（见读口分配），
  //   那种拍不能再让 A 级的 lane0 读占用同一口 ⇒ 本拍不受理新 lane0。
  //   判据只看上一拍的寄存器（`cmp_*_q`），不看 grant ⇒ 不成组合环。
  logic              b_need_port0;
  assign b_need_port0 = openpif_params_pkg::L1D_FASTHIT && !cmp_both_q &&
                        !cmp_vld_q[0] && cmp_vld_q[1] && cmp_xwin_q[1];
  // CustCmo 互锁：req 保持期间不接任何新 load/store/probe。调用方（LSU）此时
  //   已排空流水且不再发新访问；这一层是 L1D 自身的硬互锁（单元 TB 直接驱动时
  //   同样成立）：维护期间不得有 fill 写回该 set，也不接受新的 store 命中。
  // ---- CustCmo 按行维护（I-595）：单行引擎（rtl/l1d/openpif_l1d_cmo_line.sv）------
  //   声明前置（VCS Error-[IND]）：先于 busy_mshr/cmo_blk 的使用点。
  logic               line_tag_req;    // 申请 tag 读口（grant 链末位）
  logic [SET_W-1:0]   line_set;
  logic               line_inval_en;   // 单拍：该 way 写 INVALID
  logic [WAY_W-1:0]   line_inval_way;
  logic [SET_W-1:0]   line_inval_set;
  // 单行 clean 完成（组合电平）：req 期间 CLN 空闲且该行已不脏、victim 写回通
  //   路空闲，且最后一笔写回被 L2 接收后再留 4 拍消费余量（与整表 cln_all_done
  //   同口径 —— L2 的 posted 写进 bank 流水需要余量，紧跟着的 CIU 按行 clean
  //   必须排在该行写回之后，否则 clean 到的是旧行）。req 撤销即回 0。
  assign cln_line_done = cln_line_req && (cln_state_q == CLN_IDLE) &&
                         !dirty_q[cln_line_set][cln_line_way] && !vb_busy &&
                         (line_settle_q == 2'd3);

  logic              cmo_blk;
  // CustCmo 互锁：整表与按行维护期间都不接任何新 load/store/probe。
  assign cmo_blk = cmo_req_i || line_req_int;
  // I-212：tag 阵列 WR_BYPASS=0 —— fill 的**最后一拍**（fill_cnt==3）同时写 tag。
  //   若同拍给同 set 的请求发 tag 口，下一拍比较用的是写前 tag（该行仍是
  //   INVALID/旧 tag）⇒ 误判 miss；而这时 `busy_mshr` 已随 fill 结束降下，
  //   miss 会**再分配一次 fill**，同一行落进两个 way。store 命中优先级只更新
  //   其中一个 way，另一份旧数据在该 way 被逐出/回填后复活（CoreMark par-ver
  //   `lbu` 读回 0x20 的现场：tag 0x80031 同时出现在 way5/way6）。
  logic              fill_tagw;
  assign fill_tagw = fill_busy_q && (fill_cnt_q == 2'd3);
  // boot P3：port 1 只被**捕获**（PRE/RD 用读口 1 读 victim）占用，排空（WB_WR 走
  //   l2_wr 通道）不占 ⇒ lane1/store/lane0 的跨窗阻塞判据从 `wb_busy` 收窄到
  //   `wb_cap_busy`；排空相位不再挡 lane1 load 与 store tag 口（含 T15 窗只在捕获期）。
  assign gnt_nv0 = !(wb_cap_busy && xwin0) && !b_need_port0 && !cmo_blk &&
                   !(fill_tagw && (ms_set_q[ms_fill_idx] == set0));
  // lane1：捕获期间不接（捕获读占读口 1）；lane0 无请求时接；lane0 有请求时
  //   只有"同 set 且都不跨窗"才同拍共用一个 tag 读口。只依赖 lane0 的 valid。
  assign gnt_nv1 = !wb_cap_busy && !cmo_blk &&
                   !(fill_tagw && (ms_set_q[ms_fill_idx] == set1)) &&
                   (!ld_req_valid_i[0] ||
                    ((set0 == set1) && !xwin0 && !xwin1));

  always_comb begin
    grant0     = ld_req_valid_i[0] && gnt_nv0;
    grant1     = ld_req_valid_i[1] && gnt_nv1;
    grant_st   = 1'b0;
    grant_both = grant0 && grant1;
    grant_ptw  = 1'b0;
    grant_cln  = 1'b0;
    grant_line = 1'b0;
    tag_rd_set = '0;

    if (grant0) begin
      tag_rd_set = set0;
    end else if (grant1) begin
      tag_rd_set = set1;
    end else if (!wb_cap_busy && !cmo_blk && st_valid_i && !fill_busy_q && coh_st_ok &&
                !(fill_tagw && (ms_set_q[ms_fill_idx] == set_st))) begin
      // 捕获读占读口 1 期间不接 store（`wb_cap_busy` 那拍只有 lane0 能拿 tag 口）；
      //   排空相位（WB_WR）不占读口 1，store 可接（boot P3）。
      // I-212：fill 写 tag 的同拍同 set 也让一拍（理由见 `fill_tagw`）。
      grant_st   = 1'b1;
      tag_rd_set = set_st;
    end else if (!wb_busy && !cmo_blk && probe_req_valid_i && !fill_busy_q && !st_pend_q &&
                 pb_idle && !(fill_tagw && (ms_set_q[ms_fill_idx] == set_ptw))) begin
      // PTW probe：最低优先级；fill/writeback/store RMW 期间不接（阵列读写口
      // 正在被占用，probe 只看静止的行，避免读到"填充中"的半行）。
      grant_ptw  = 1'b1;
      tag_rd_set = set_ptw;
    end else if (!wb_busy && cln_tag_req) begin
      // fence.i clean-all 取该脏行的 tag（最后顺位：任何核心访问都优先）
      grant_cln  = 1'b1;
      tag_rd_set = cln_set_q;
    end else if (!wb_busy && line_tag_req) begin
      // I-595：按行维护取目标 set 的 tag（与 CLN 互斥：line 引擎只在 CLN_IDLE
      // 且自身 line 模式未挂起时申请；core 访问已被 cmo_blk 挡住）
      grant_line = 1'b1;
      tag_rd_set = line_set;
    end
  end

  assign ld_req_ready_o[0] = gnt_nv0;
  assign ld_req_ready_o[1] = gnt_nv1;
  assign st_ready_o        = grant_st;
  assign probe_req_ready_o = grant_ptw;
  assign cln_tag_gnt       = grant_cln;

  // ---- B 级：请求寄存器 + tag 比较 ---------------------------------------
  logic [PA_W-1:0]   cmp_pa_q [1:0];
  logic [3:0]        cmp_off_q [1:0];
  logic [3:0]        cmp_nbytes_q [1:0];
  logic              cmp_st_q;
  logic [PA_W-1:0]   cmp_st_pa_q;
  logic [127:0]      cmp_st_data_q;
  logic [15:0]       cmp_st_be_q;

  logic [27:0] tag_cmp0, tag_cmp1, tag_cmp_st, tag_cmp_ptw;
  logic [7:0]  hit_vec0, hit_vec1, hit_vec_st, hit_vec_ptw;
  logic        hit_any0, hit_any1, hit_st, hit_any_ptw;
  logic [L1D_WAYS_L-1:0] hit_oh0, hit_oh1, hit_oh_st, hit_oh_ptw;
  logic [WAY_W-1:0] way0, way1, way_st, way_ptw;

  // tag 比较字段：行内 28 bit = PA[39:12]（PA48 见 @agent-caution）
  assign tag_cmp0   = 28'(cmp_pa_q[0] >> 12);
  assign tag_cmp1   = 28'(cmp_pa_q[1] >> 12);
  assign tag_cmp_st = 28'(cmp_st_pa_q >> 12);
  // store 命中“正在写回/正被替换”的同一行：WB 可能已经读走旧数据，store 若继续
  //   写该行，零写会落进已退休的行而 WB 带走旧值，之后回填又从 L2 取回旧值
  //   （boot canary：cyc 7,186,040 WB 旧值，7,186,068 store 命中同 way，7,186,133
  //   同 PA 回填旧值）。此时必须按 miss 上报，由 SQ 重试到该行真正消失。
  // store 命中的 way 已被某个在飞 MSHR 选为 victim（fill 尚未写 tag，故仍命中）：
  //   WB 可能已经结束（boot canary：WB 7,186,040-049，store 7,186,068，wb_busy=0），
  //   但该行注定被新行替换 ⇒ store 写进去的数据会随回填丢失。此处按 miss 上报，
  //   由 SQ 重试到 fill 完成（届时 store 命中新行或 miss 后重新分配）。
  logic st_wb_conflict_wr;
  always_comb begin
    automatic logic wb_mine;
    st_wb_conflict_wr = 1'b0;
    wb_mine = hit_st && cmp_st_q && wb_done_valid_q &&
              (wb_done_set_q == cmp_st_pa_q[SET_W+5:6]) &&
              (wb_done_way_q == way_st) &&
              (wb_done_tag_q == tag_cmp_st);
    if (wb_mine)
      for (int e = 0; e < L1D_MSHR_N; e++)
        if (ms_valid_q[e] &&
            (ms_set_q[e] == cmp_st_pa_q[SET_W+5:6]) &&
            (ms_way_q[e] == way_st) &&
            (ms_tag_q[e] != tag_cmp_st) &&
            // 脏 victim：WB 已发走则丢写；未发则 store 可完成并并入 WB（T15）。
            // 干净 victim：没有 WB，fill 直接覆盖该 way ⇒ 任何时刻都必须 miss。
            (!ms_dirty_q[e] || wb_mine))
          st_wb_conflict_wr = 1'b1;
    // P2：命中的 way 正被一个**在飞 VB 槽**持有（tag 阵列里可能仍是旧行 —— fill
    //   首拍才置 INVALID）。与 WB_WR 期间的同行 store 同口径按 miss 报（SQ 重试到
    //   该行消失）。只在 VB 捕获已开始（`wb_cnt_q >= 1`）后生效 —— 与 `st_pend_wr`
    //   的最早可能拍（WB_PRE 后一拍起）严格一致：WB_PRE 拍的 store 不会让它的
    //   `st_pend_wr` 落在同一拍，T15 的 NUL store（捕获开始前的那一拍受理、第 1 拍
    //   落盘）因此照常并入写缓冲，不会被误报 miss。
    // P3：判据从实时 `vb_any`（捕获槽视图）扩为 `vb_active`（捕获 ∪ 排空槽），
    //   并按槽取行身份：
    //   - 捕获槽（`wb_cnt_q >= 1`）：T15 捕获期挡 store（`wb_cnt_q` 在此区间 >= 1，
    //     与 `st_pend_wr` 的最早可能拍严格一致）；
    //   - 排空槽（`vb_idx_r` 有效且 `wb_state_q == WB_WR`）：行身份取槽项
    //     `ms_vb_*`（与 `wb_done_*` 行身份形成双重保险）—— `wb_cnt_q` 在 WB_WR 期
    //     恒 0，不能用捕获槽的 `wb_cnt_q >= 1` 守卫。
    if (hit_st && cmp_st_q &&
        (((wb_cnt_q >= 3'd1) && (vb_set == cmp_st_pa_q[SET_W+5:6]) &&
          (vb_way == way_st)) ||
         ((wb_state_q == WB_WR) && (vb_way_r == way_st) &&
          (ms_vb_set_q[vb_idx_r] == cmp_st_pa_q[SET_W+5:6]) &&
          (ms_vb_tag_q[vb_idx_r] == tag_cmp_st))))
      st_wb_conflict_wr = 1'b1;
  end
  assign tag_cmp_ptw= 28'(cmp_ptw_pa_q >> 12);

  always_comb begin
    hit_vec0   = '0;
    hit_vec1   = '0;
    hit_vec_st = '0;
    hit_vec_ptw= '0;
    for (int w = 0; w < L1D_WAYS_L; w++) begin
      hit_vec0[w]   = (tag_corr_data[w][3:2] != L1D_ST_INVALID) && !tag_way_unc[w] &&
                      (tag_corr_data[w][31:4] == tag_cmp0);
      hit_vec1[w]   = (tag_corr_data[w][3:2] != L1D_ST_INVALID) && !tag_way_unc[w] &&
                      (tag_corr_data[w][31:4] == tag_cmp1);
      hit_vec_st[w] = (tag_corr_data[w][3:2] != L1D_ST_INVALID) && !tag_way_unc[w] &&
                      (tag_corr_data[w][31:4] == tag_cmp_st);
      // PTW probe：任意状态（CLEAN/DIRTY/LOCK）命中都算命中——脏行就是最新值
      hit_vec_ptw[w]= (tag_corr_data[w][3:2] != L1D_ST_INVALID) && !tag_way_unc[w] &&
                      (tag_corr_data[w][31:4] == tag_cmp_ptw);
    end
  end

  // one-hot 最低 way：与原降序循环“低 way 优先”等价；常量 mask 归约编码，
  // 同时把 hit_oh0 直接交给 data 切片做 one-hot way mux（去掉编码→译码）。
  always_comb begin
    hit_oh0    = hit_vec0    & (~hit_vec0    + L1D_WAYS_L'(1));
    hit_oh1    = hit_vec1    & (~hit_vec1    + L1D_WAYS_L'(1));
    hit_oh_st  = hit_vec_st  & (~hit_vec_st  + L1D_WAYS_L'(1));
    hit_oh_ptw = hit_vec_ptw & (~hit_vec_ptw + L1D_WAYS_L'(1));
  end
  assign hit_any0    = |hit_vec0;
  assign hit_any1    = |hit_vec1;
  assign hit_st      = |hit_vec_st;
  assign hit_any_ptw = |hit_vec_ptw;
  assign way0    = l1d_oh_way(hit_oh0);
  assign way1    = l1d_oh_way(hit_oh1);
  assign way_st  = l1d_oh_way(hit_oh_st);
  assign way_ptw = l1d_oh_way(hit_oh_ptw);

  // PTW probe 输出（比较拍给 miss，读口数据回来后给 hit；两者互斥且都是单拍）
  assign probe_miss_o = cmp_ptw_q && !hit_any_ptw;
  assign probe_hit_o  = ptw_dat_vld_q;
  assign probe_err_o  = ptw_dat_vld_q && dat_unc_eff[1];

  // ---- miss 判定与分配 ----------------------------------------------------
  logic miss_req0, miss_req1, miss_req_st, alloc_ok;
  logic alloc_ld0, alloc_ld1, alloc_st, miss_any;
  logic [SET_W-1:0] miss_set_sel;
  logic [27:0]      miss_tag_sel;
  logic [WAY_W-1:0] miss_way_sel;
  logic             victim_dirty;
  // 行级归并命中（waiter 归并，memory.md §6）：同 set+tag 已有在飞 MSHR 项时，
  //   新 miss **不再分配新项**——它成为该项的 waiter（LQ 以 `wait_id` 等同一 id 的
  //   `fill_done`）。L2 对同址合并响应会把两个等待者 id 一次性回投，因此"一行一个
  //   在飞 id"与"L2 的两个 mport"天然一致（id 空间划分见 openpif_lsu_l2 §15）。
  logic             merge_hit0, merge_hit1, merge_hit_st;
  logic [MSHR_W-1:0] merge_idx0, merge_idx1, merge_idx_st;
  // 同 set 在飞 miss 串行化：victim_q 仅 hit/fill_done 推进，并发会撞同一 victim way；被挡 lane 等冲突项 fill_done。
  logic             set_busy0, set_busy1, set_busy_st;
  logic [MSHR_W-1:0] set_conf_idx0, set_conf_idx1;
  assign miss_req0   = cmp_vld_q[0] && !hit_any0;
  assign miss_req1   = cmp_vld_q[1] && !hit_any1;
  assign miss_req_st = cmp_st_q && !hit_st;
  // clean 的活动窗口里 `busy_mshr` 已为 1 ⇒ 不会分配新 miss（不会插进 victim 写回）；
  // settle 阶段允许分配（clean 已无剩余工作、行只可能变 CLEAN），但一旦开 fill/wb，
  // `busy_mshr` 又为 1 ⇒ 屏障 ack 会等它结束（`bar_done_base` 的 `!l1d_mshr_full`）。
  // 分配闸：还有空位（`ms_free_any`）且不在维护窗口（fill/写回/clean/CMO/DVM）
  //   就能分配；若干项已占用（`ms_any`）不再阻塞分配（这正是 N 项 MSHR 的意义）。
  //   P3 修正：接力槽等待交棒期间不再分配（单捕获槽不变量）；空闲项扫描同时
  //   排除仍挂 victim buffer 的槽（`ms_vb_q=1`，即使 fill 已释放 `ms_valid_q`）。
  assign alloc_ok    = ms_free_any && !mshr_maint && !cmo_blk && !vb_relay_pending;

  logic [L1D_MSHR_N-1:0] set_match0, set_match1, set_match_st;
  always_comb begin
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      set_match0[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_pa_q[0][SET_W+5:6]);
      set_match1[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_pa_q[1][SET_W+5:6]);
      set_match_st[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_st_pa_q[SET_W+5:6]);
    end
    set_busy0 = |set_match0; set_busy1 = |set_match1; set_busy_st = |set_match_st;
    set_conf_idx0 = l1d_oh_mshr(set_match0 & (~set_match0 + L1D_MSHR_N'(1)));
    set_conf_idx1 = l1d_oh_mshr(set_match1 & (~set_match1 + L1D_MSHR_N'(1)));
  end

`ifndef SYNTHESIS
  // SIM-only 监视：alloc 新行时，同 set 其它 way 不得已有相同 tag（否则产生双 way 副本）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("l1d_dup_chk") && alloc_st) begin
      for (int w = 0; w < L1D_WAYS; w++)
        if (tag_corr_data[w][3:2] != L1D_ST_INVALID &&
            tag_corr_data[w][31:4] == tag_cmp_st)
          $error("l1d DUP-ALLOC st set=%0d way=%0d tag=%0h cyc=%0t",
                 cmp_st_pa_q[SET_W+5:6], w, tag_cmp_st, $time);
    end
    // 载入 miss 的 fill 同样会分配 way；旧检查只看 store，会漏掉“store 占 way0、
    // load fill 再占 way4 同 tag”的双副本路径。
    for (int l = 0; l < 2; l++) begin
      automatic logic alloc_l = (l == 0) ? alloc_ld0 : alloc_ld1;
      automatic logic [27:0] tag_l = (l == 0) ? tag_cmp0 : tag_cmp1;
      automatic logic [SET_W:0] set_l = cmp_pa_q[l][SET_W+5:6];
      if (rst_n_i && $test$plusargs("l1d_dup_chk") && alloc_l) begin
        for (int w = 0; w < L1D_WAYS; w++)
          if (tag_corr_data[w][3:2] != L1D_ST_INVALID &&
              tag_corr_data[w][31:4] == tag_l)
            $error("l1d DUP-ALLOC ld%0d set=%0d way=%0d tag=%0h cyc=%0t",
                   l, set_l, w, tag_l, $time);
      end
    end
  end
`endif

  // 同 set+tag 的合法在飞项唯一（memory.md §6），用 match 向量归约代替 12 级逐项覆盖。
  logic [L1D_MSHR_N-1:0] merge_match0, merge_match1, merge_match_st;
  always_comb begin
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      merge_match0[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_pa_q[0][SET_W+5:6]) &&
                        (ms_tag_q[e] == tag_cmp0);
      merge_match1[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_pa_q[1][SET_W+5:6]) &&
                        (ms_tag_q[e] == tag_cmp1);
      merge_match_st[e] = ms_valid_q[e] && (ms_set_q[e] == cmp_st_pa_q[SET_W+5:6]) &&
                          (ms_tag_q[e] == tag_cmp_st);
    end
    merge_hit0 = |merge_match0; merge_hit1 = |merge_match1;
    merge_hit_st = |merge_match_st;
    merge_idx0 = l1d_oh_mshr(merge_match0 & (~merge_match0 + L1D_MSHR_N'(1)));
    merge_idx1 = l1d_oh_mshr(merge_match1 & (~merge_match1 + L1D_MSHR_N'(1)));
    merge_idx_st = l1d_oh_mshr(merge_match_st & (~merge_match_st + L1D_MSHR_N'(1)));
  end

  // 分配优先级：lane0 > store > lane1（与原实现一致）；同 tag 行已有在飞项时归并。
  //   空闲项查找取最低空闲位（确定性；分配后该项即 valid，不会被同拍第二请求选中）。
  logic [L1D_MSHR_N-1:0] ms_free_vec;
  always_comb begin
    alloc_ld0   = miss_req0 && alloc_ok && !set_busy0 && !merge_hit0;
    alloc_ld1   = miss_req1 && alloc_ok && !set_busy1 && !merge_hit1 && !merge_hit0;
    alloc_st    = miss_req_st && alloc_ok && !set_busy_st && !merge_hit_st &&
                  !merge_hit0 && !merge_hit1;
    for (int e = 0; e < L1D_MSHR_N; e++)
      ms_free_vec[e] = !ms_valid_q[e] && !ms_vb_q[e];
    ms_free_any = |ms_free_vec;
    ms_alloc_idx = l1d_oh_mshr(ms_free_vec & (~ms_free_vec + L1D_MSHR_N'(1)));
  end

  always_comb begin
    miss_set_sel = '0;
    miss_tag_sel = '0;
    miss_way_sel = '0;
    miss_any     = 1'b0;
    if (alloc_ld0) begin
      miss_set_sel = cmp_pa_q[0][SET_W+5:6];
      miss_tag_sel = tag_cmp0;
      miss_way_sel = victim_q[cmp_pa_q[0][SET_W+5:6]];
      miss_any     = 1'b1;
    end else if (alloc_st) begin
      miss_set_sel = cmp_st_pa_q[SET_W+5:6];
      miss_tag_sel = tag_cmp_st;
      miss_way_sel = victim_q[cmp_st_pa_q[SET_W+5:6]];
      miss_any     = 1'b1;
    end else if (alloc_ld1) begin
      miss_set_sel = cmp_pa_q[1][SET_W+5:6];
      miss_tag_sel = tag_cmp1;
      miss_way_sel = victim_q[cmp_pa_q[1][SET_W+5:6]];
      miss_any     = 1'b1;
    end
  end

  assign victim_dirty = (tag_corr_data[miss_way_sel][3:2] != L1D_ST_INVALID) &&
                        tag_corr_data[miss_way_sel][1];
  assign evt_miss_o   = miss_any;
  always_comb begin
    tag_any_corr = 1'b0;
    tag_any_unc  = 1'b0;
    tag_chk_any  = 1'b0;
    for (int w = 0; w < L1D_WAYS_L; w++) begin
      tag_any_corr = tag_any_corr | tag_way_corr[w];
      tag_any_unc  = tag_any_unc  | tag_way_unc[w];
      tag_chk_any  = tag_chk_any  | tag_chk_err[w];
    end
  end
  always_comb begin
    for (int p = 0; p < 2; p++) begin
      dat_port_corr[p] = |dat_port_corr_f[p];
      dat_port_unc[p]  = |dat_port_unc_f[p];
      dat_rd_corr_w[p] = dat_rd_corr[p];
      // 阵列读口在 rd_en=0 时保持输出，错误标志必须用"上一拍确实发过读"门控
      dat_corr_eff[p]  = dat_port_corr[p] && dat_rd_en_q[p];
      dat_unc_eff[p]   = dat_port_unc[p]  && dat_rd_en_q[p];
    end
  end
  // 1 bit 纠正 / 2 bit 检出都上报（CSR 侧按 ZER 区分；RAMID/way 由 CSR 记录）
  assign parity_err_o = tag_any_corr | tag_any_unc |
                        dat_corr_eff[0] | dat_corr_eff[1] |
                        dat_unc_eff[0] | dat_unc_eff[1] | tag_chk_any;
  // 真实错误的致命性/域（spec §1：L1D TAG=RAMID 2，DATA=RAMID 3）
  assign ecc_fatal_o = tag_any_unc | dat_unc_eff[0] | dat_unc_eff[1];
  assign ecc_ramid_o = (dat_corr_eff[0] | dat_corr_eff[1] |
                        dat_unc_eff[0]  | dat_unc_eff[1]) ? 3'd3 : 3'd2;

  // ---- 数据读口分配（A 级 / B 级）-----------------------------------------
  //   阵列地址只含 {set[6:0], word[1:0]}，一次读出整组 8 way。
  //   FAST=0（默认，命中 3 拍）：两个读口都在 B 级发（way 已知），C 级 mux 出数。
  //   FAST=1（命中 2 拍）：port0 提前到 A 级（I1）为 lane0 读低字，B 级用当拍
  //     比较出的 way 做 8:1 mux 并直接驱动 `ld_e1_*`；port1 保持 B 级不变
  //     （lane1 的字 / 跨窗高半 / 写回 / clean / store RMW / probe 全在 port1）。
  logic [WORD_W-1:0] word0, word1;
  assign word0 = cmp_pa_q[0][5:4];
  assign word1 = cmp_pa_q[1][5:4];

  logic [WAY_W-1:0] dat_rd_way_b0, dat_rd_way_b1;   // B 级读的 way（C 级 mux 用）

  // A 级读：只在 FAST 模式、lane0 拿到 tag 口、且 port0 没被 B 级占用时发出。
  //   地址取**本拍**的请求（way 未知；set/word 与 tag 读同源）。
  assign dat_rd_a_en   = openpif_params_pkg::L1D_FASTHIT &&
                         ld_req_valid_i[0] && gnt_nv0;
  assign dat_rd_a_addr = {set0, ld_req_pa_i[0][5:4]};

  always_comb begin
    dat_rd_ren[0]    = 1'b0;
    dat_rd_ren[1]    = 1'b0;
    dat_rd_raddr[0]  = '0;
    dat_rd_raddr[1]  = '0;
    dat_rd_way_b0    = '0;
    dat_rd_way_b1    = '0;
    dat_rd_addr_b[0] = '0;
    dat_rd_addr_b[1] = '0;

    // ---- A 级（FAST 的 lane0 低字）----
    if (dat_rd_a_en) begin
      dat_rd_ren[0]   = 1'b1;
      dat_rd_raddr[0] = dat_rd_a_addr;
    end

    // ---- B 级：lane0（仅 FAST=0）/ lane1 ----
    if (cmp_both_q) begin
      if (cmp_vld_q[0] && hit_any0 && !openpif_params_pkg::L1D_FASTHIT) begin
        dat_rd_ren[0]   = 1'b1;
        dat_rd_raddr[0] = {cmp_pa_q[0][SET_W+5:6], word0};
        dat_rd_way_b0   = way0;
      end
      if (cmp_vld_q[1] && hit_any1) begin
        dat_rd_ren[1]   = 1'b1;
        dat_rd_raddr[1] = {cmp_pa_q[1][SET_W+5:6], word1};
        dat_rd_way_b1   = way1;
      end
    end else if (cmp_vld_q[0]) begin
      if (hit_any0) begin
        if (!openpif_params_pkg::L1D_FASTHIT) begin
          dat_rd_ren[0]   = 1'b1;
          dat_rd_raddr[0] = {cmp_pa_q[0][SET_W+5:6], word0};
          dat_rd_way_b0   = way0;
        end
        if (cmp_xwin_q[0]) begin
          // 跨 16 B 窗口的高半：两种模式都在 B 级借 port1（低半在 FAST 模式来自 A 级）
          dat_rd_ren[1]   = 1'b1;
          dat_rd_raddr[1] = {cmp_pa_q[0][SET_W+5:6], word0 + 2'd1};
          dat_rd_way_b1   = way0;
        end
      end
    end else if (cmp_vld_q[1]) begin
      if (hit_any1) begin
        dat_rd_ren[1]   = 1'b1;
        dat_rd_raddr[1] = {cmp_pa_q[1][SET_W+5:6], word1};
        dat_rd_way_b1   = way1;
        if (cmp_xwin_q[1]) begin
          // lane1 的跨窗高半只能借 port0（B 级）；`b_need_port0` 已保证那种拍
          // 不再发出 A 级读、也不受理新的 lane0。
          dat_rd_ren[0]   = 1'b1;
          dat_rd_raddr[0] = {cmp_pa_q[1][SET_W+5:6], word1 + 2'd1};
          dat_rd_way_b0   = way1;
        end
      end
    end

    // 脏 victim 写回读优先占读口 1（P3：地址/way 改读实时视图 —— `ms_vb_cap_q`
    //   键，排空槽上 `wb_state_q != WB_RD` 天然不在此支）
    if ((wb_state_q == WB_RD) && (wb_cnt_q < 3'd4)) begin
      dat_rd_ren[1]   = 1'b1;
      dat_rd_raddr[1] = {vb_set, wb_cnt_q[1:0]};
      dat_rd_way_b1   = vb_way;
    end

    // fence.i clean-all 的整字读（与 victim 写回互斥：clean 只在无 miss/fill/wb
    // 时启动，且 clean 期间不允许分配新 miss）。放在 store RMW 之前保证前进。
    if ((cln_state_q == CLN_TAGW) ||
        ((cln_state_q == CLN_RD) && (cln_cnt_q < 3'd4))) begin
      dat_rd_ren[1]   = 1'b1;
      dat_rd_raddr[1] = {cln_set_q, cln_cnt_q[1:0]};
      dat_rd_way_b1   = cln_way_q;
    end

    // store 的 ECC 整字重编码：B 级读回旧 16 B 字（读口 1 空闲时）
    port1_used = dat_rd_ren[1];
    st_rmw_go  = 1'b0;
    if (st_rmw_need && !port1_used) begin
      dat_rd_ren[1]   = 1'b1;
      dat_rd_raddr[1] = {cmp_st_pa_q[SET_W+5:6], cmp_st_pa_q[5:4]};
      dat_rd_way_b1   = way_st;
      st_rmw_go      = 1'b1;
    end

    // PTW probe 的整字读：读口 1 的最后顺位（load lane0/1 与 store RMW 之后）。
    // 同字写入的旁路由 `dat_rd_corr_m` 统一处理（含本拍 st_pend 写的字）。
    ptw_dat_go = 1'b0;
    if (ptw_dat_req && !dat_rd_ren[1] && !fill_busy_q && !wb_busy) begin
      dat_rd_ren[1]   = 1'b1;
      dat_rd_raddr[1] = {ptw_set_q, ptw_word_q};
      dat_rd_way_b1   = ptw_way_q;
      ptw_dat_go      = 1'b1;
    end

    // 12 bit 地址（C 级的 scrub 回写 / 同字旁路 / poison 定位都用它）：
    //   位序与写口一致 = {set[6:0], way[2:0], word[1:0]}
    dat_rd_addr_b[0] = {dat_rd_raddr[0][8:2], dat_rd_way_b0, dat_rd_raddr[0][1:0]};
    dat_rd_addr_b[1] = {dat_rd_raddr[1][8:2], dat_rd_way_b1, dat_rd_raddr[1][1:0]};
  end

`ifndef SYNTHESIS
  // I-212 不变量（SIM）：一个 set 内不得有两个 valid way 持有同一 tag。
  //   双份来自"fill 写 tag 的同拍给同 set 请求发 tag 口 ⇒ 下一拍按写前 tag 误判
  //   miss ⇒ busy_mshr 已降 ⇒ 再分配一次 fill"；store 只更新命中优先级高的那份，
  //   另一份旧数据在该 way 被逐出/回填后复活（par-ver `lbu` 读回 0x20 的现场：
  //   tag 0x80031 同时在 way5/way6）。在 tag 写后一拍直接查阵列。
  function automatic logic [31:0] tagmem_rd(input int w, input logic [9:0] s);
    case (w)
      0: tagmem_rd = g_tag[0].u_tag.u_tag.mem[s][31:0];
      1: tagmem_rd = g_tag[1].u_tag.u_tag.mem[s][31:0];
      2: tagmem_rd = g_tag[2].u_tag.u_tag.mem[s][31:0];
      3: tagmem_rd = g_tag[3].u_tag.u_tag.mem[s][31:0];
      4: tagmem_rd = g_tag[4].u_tag.u_tag.mem[s][31:0];
      5: tagmem_rd = g_tag[5].u_tag.u_tag.mem[s][31:0];
      6: tagmem_rd = g_tag[6].u_tag.u_tag.mem[s][31:0];
      7: tagmem_rd = g_tag[7].u_tag.u_tag.mem[s][31:0];
      default: tagmem_rd = '0;
    endcase
  endfunction

  logic             tag_wr_d_q;
  logic [SET_W-1:0] tag_wr_set_d_q;
  /* verilator lint_off UNUSEDSIGNAL */   // 只比 tag/state/dirty；lock 位不参与

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    logic [31:0] ta, tb;
    if (!rst_n_i) begin
      tag_wr_d_q     <= 1'b0;
      tag_wr_set_d_q <= '0;
    end else begin
      tag_wr_d_q     <= tag_wr_valid;
      tag_wr_set_d_q <= tag_wr_set;
      if (tag_wr_d_q) begin
        for (int a = 0; a < L1D_WAYS_L; a++) begin
          for (int b = a + 1; b < L1D_WAYS_L; b++) begin
            ta = tagmem_rd(a, 10'(tag_wr_set_d_q));
            tb = tagmem_rd(b, 10'(tag_wr_set_d_q));
            if ((ta[3:2] != L1D_ST_INVALID) && (tb[3:2] != L1D_ST_INVALID) &&
                (ta[31:4] == tb[31:4]))
              $error("l1d: duplicate tag %07x in set %0d (ways %0d/%0d) — stale tag read re-allocated a fill",
                     ta[31:4], tag_wr_set_d_q, a, b);
          end
        end
      end
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */
`endif
