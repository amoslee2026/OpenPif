// =============================================================================
// openpif_lsu_st.svh — store drain 到 L1D/nc
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：committed SQ 项每拍 1 条 drain、跨 16 B 拆两拍、写口在途登记与 ack 匹配
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §9 §10
// @agent-caution 只用 committed 项 drain；ack 必须匹配登记的 (SQ 项, 窗) 对
// =============================================================================
  // =====================================================================
  // store drain（committed -> L1D / nc，1 条/拍）
  // =====================================================================
  logic [255:0] dr_win;
  logic [31:0]  dr_bemask;
  logic         dr_pair;    // I-110：成对 store（两拍元素写）

  assign dr_v       = sq_dr_v;
  assign dr_skip_e  = ov_dr_hit && ov_dr_skip;   // AMO/SC 覆盖：判定不写（SC 失败）
  // I-110 成对 store（`sdd/swd`）：**两拍 drain**，每拍一笔元素：
  //   beat0（`lo_done=0`）= 低元素：addr = pa，data = `data`（= rd1）
  //   beat1（`lo_done=1`）= 高元素：addr = pa + elem，data = `data2`（= rd2）
  //   两拍都按"元素自然对齐"（起始地址已判过对齐，见 cand_local_fault）⇒ 每拍
  //   都落在一个 16 B 窗口内，不会与跨窗机制叠加。第二拍在**退休后**才发（drain
  //   本身只在 committed 后进行）⇒ 两笔都不会在 trap/squash 路径上提前可见。
  assign dr_pair    = dr_v && sq_dr_entry.pair && !sq_dr_entry.fault && !dr_skip_e;
  assign dr_data    = (dr_part && dr_pair) ? sq_dr_entry.data2
                    : ((ov_dr_hit && !ov_dr_skip) ? ov_dr_data : sq_dr_entry.data);
  assign dr_skip    = dr_v && dr_skip_e;
  assign dr_fault   = dr_v && sq_dr_entry.fault;
  assign dr_nc      = dr_v && !sq_dr_entry.fault && !dr_skip_e && sq_dr_entry.nc;
  assign dr_l1d     = dr_v && !sq_dr_entry.fault && !dr_skip_e && !sq_dr_entry.nc;
  // 跨 16 B 窗口：只对**单笔**元素判定；成对 store 的两拍各自窗口内（见上）。
  assign dr_cross   = !sq_dr_entry.pair &&
                      (({1'b0, sq_dr_entry.pa[3:0]} +
                        {1'b0, lsu_size_bytes(sq_dr_entry.size)}) > 5'd16);
  assign dr_part    = sq_dr_entry.lo_done;
  assign dr_pa      = sq_dr_entry.pa +
                      (dr_part ? (sq_dr_entry.pair ? PA_W'(lsu_size_bytes(sq_dr_entry.size))
                                                   : PA_W'(16))
                               : PA_W'(0));
  assign dr_win     = lsu_store_win(dr_data, dr_pa[3:0]);
  assign dr_bemask  = lsu_byte_mask(dr_pa[3:0], lsu_size_bytes(sq_dr_entry.size));

  assign l1d_st_pa   = dr_pa;
  // 成对 store 的每一拍都是一个"自己的窗口内"的元素访问（`dr_win`/`dr_bemask` 已按
  // `dr_pa[3:0]` 重建）⇒ 取低半；只有单笔 store 的跨窗第二拍才取高半。
  assign l1d_st_data = (dr_part && !sq_dr_entry.pair) ? dr_win[255:128] : dr_win[127:0];
  assign l1d_st_be   = (dr_part && !sq_dr_entry.pair) ? dr_bemask[31:16]
                                                      : dr_bemask[15:0];

  // L1D 写口是"发请求 -> B 级读回 -> C 级合并写 -> 下一拍 st_done"的多拍流水，
  // 因此同一笔最多只能有 1 个请求在途；ack 必须能对应回**它自己**那次请求。
  // 只按 `dr_l1d && l1d_st_done` 应答会把在途的旧请求的 done 算到刚被选中的
  // 下一笔 store 头上（重复 ack + store 永久丢失，B-14）。
  logic                 st_if_q;        // 1 = 有一笔写请求在 L1D 内未完成
  logic [SQ_W-1:0]      st_if_idx_q;    // 该请求对应的 SQ 项
  logic                 st_if_part_q;   // 该请求写的是跨窗 store 的哪一半
  logic                 st_req_fire, st_done_own;

  assign l1d_st_v    = dr_l1d && !l1d_mshr_full && !st_if_q && !vec_blk;
  assign st_req_fire = l1d_st_v && l1d_st_r;
  assign st_done_own = l1d_st_done && st_if_q &&
                       (st_if_idx_q == sq_dr_i) && (st_if_part_q == dr_part);

  // NC store 的完成 ack 必须同时匹配 **索引与 rob_tag**：只比索引时，被 flush 的
  // 旧 NC store 完成若撞上复用同索引的新 drain 项，会把新 store 误判成已写
  // （丢一次写）。当前 drain 项的 tag 由 SQ 项本身提供（请求发出时登记的
  // `nc_done_tag` 也是它），正常路径两值恒等。
  logic dr_nc_done_own;
  assign dr_nc_done_own = nc_done_v && nc_done_store && !nc_done_atomic && dr_nc &&
                          (nc_done_idx == 7'(sq_dr_i)) &&
                          (nc_done_tag == sq_dr_entry.rob_tag);
  // I-110：成对 store 的第一拍只置 lo_done（等第二拍），第二拍才应答释放
  assign dr_nc_ack = dr_nc_done_own && (!dr_pair || dr_part);

  assign sq_dr_ack     = dr_skip || dr_fault ||
                         (st_done_own && ((!dr_cross && !dr_pair) || dr_part)) ||
                         dr_nc_ack;
`ifdef OPENPIF_CFG_TIMING
  // I-640：本拍真正腾出的 SQ 项（与 SQ 内部 `rel_c` 同一判据）送给 rename 的
  //   空闲索引 FIFO 入队。若这一拍同时有 flush，SQ 的 free_vec 已含本次释放，
  //   FIFO 走单拍重建（rebuild_free = free_vec & ~rsv），不会丢项。
  assign sq_rel_vld_o = sq_dr_ack && sq_dr_v;
  assign sq_rel_idx_o = sq_dr_i;
`endif
  // 第一拍写完置 lo_done（等第二拍）：成对 store 的两个元素拍、跨窗 store 的两个窗口拍
  assign sq_dr_lo_done = (st_done_own || dr_nc_done_own) &&
                         (sq_dr_entry.pair ? !dr_part : (dr_cross && !dr_part));

  // 实际写入存储的应答（用于 reservation 的"同粒度 + 年龄"清除）。
  //   `st_wr_seq` 必须是被写那条 SQ 项的 seq：`st_done_own` 与 `dr_nc_ack` 都要求
  //   匹配当前 drain 项，因此 `sq_dr_entry.seq` 在此刻可信；不匹配任何 drain 项的
  //   迟到 nc 完成（被 flush 的旧事务）不得参与清位。
  // 非缓存 AMO 的存储写已由 nc 原子序列完成（drain 只跳过重复写），但它在 ISA
  //   语义上仍是一次"同粒度写"：这里补一个应答脉冲，让 LR 保留位按年龄清除。
  assign st_wr_v   = st_done_own | dr_nc_ack | (dr_v && ov_dr_wdone);
  assign st_wr_pa  = dr_pa;
  assign st_wr_seq = sq_dr_entry.seq;

  assign lq_st_ack_v = sq_dr_ack;
  assign lq_st_ack_i = sq_dr_i;
  assign lq_fill_v   = l1d_fill_v;
  assign lq_fill_id  = l1d_fill_id;

  // AMO 的读旧值拍不在 LQ 里（其 `lq_idx` 只是 dispatch 的号，没有对应 LQ 项），
  // 重发由 amo_q_v/等待标志负责；若把 replay 打进该号会破坏同号的真实 load 项。
  assign lq_rset_v[0] = m1_rset[0] && !op_m1[0].amo_rd;
  assign lq_rset_v[1] = m1_rset[1] && !op_m1[1].amo_rd;
  // I-110：成对 load 的低半在 **nc 通路**上完成（ncwb 发射）后的重发请求。它必须
  // 独立成一个口 —— ncwb 的发射与两个 M1 lane 的重发可以同拍发生，共用一个口会
  // 丢掉其中一方（丢重发 = 该 LQ 项永久悬空直到 flush）。
  assign lq_rset_v[2] = pair_nc_lo;
  assign lq_rset_i[0] = op_m1[0].lq_idx;
  assign lq_rset_i[1] = op_m1[1].lq_idx;
  assign lq_rset_i[2] = ncwb_idx_q;
  assign lq_rset_mshr = {1'b0, m1_rset_mshr};
  assign lq_rset_id   = {4'd0, m1_rset_id};
  assign lq_rset_sq   = { {SQ_W{1'b0}}, m1_rset_sq };
  // 等待目标已消失：M1 登记的 store-wait 指向的 SQ 项此刻已无效（它在本拍之前就被
  //   wb_ack 释放）⇒ 不置 waiting，只置 replay_pend，下一拍立刻重发（I-15）。
  // 拆分 load 的低半重发没有具体等待目标（等自己下一拍的"高半"）⇒ 必须走 nowait，
  // 否则会错误地 waiting 在 `wait_sq=0` 的任意 SQ 项上（可能永不到来）。
  // I-210：nc load 因"本拍没拿到 nc 通路"改判的重发同样没有外部等待目标
  //   （`m1_rset_sq=0` 只是占位）⇒ 必须走 nowait，下一拍立刻重发。
  assign lq_rset_nowait[0] = (x4k_save[0] && x4k_split_m1[0]) || pair_set_m1[0] ||
                             m1_nc_rpl_nt[0] ||
                             (m1_rset[0] && !m1_rset_mshr[0] && !sq_cam_v[m1_rset_sq[0]]);
  assign lq_rset_nowait[1] = (x4k_save[1] && x4k_split_m1[1]) || pair_set_m1[1] ||
                             m1_nc_rpl_nt[1] ||
                             (m1_rset[1] && !m1_rset_mshr[1] && !sq_cam_v[m1_rset_sq[1]]);
  assign lq_rset_nowait[2] = 1'b1;   // 成对 load 的高半重发：无外部等待目标

