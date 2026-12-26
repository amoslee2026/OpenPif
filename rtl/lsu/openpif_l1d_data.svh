// =============================================================================
// openpif_l1d_data.svh — 数据阵列读 mux 与 E1 快口
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：数据 way mux（FASTHIT 快/慢两路）、同字旁路、E1 快口、load 响应与 store 写事件
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §5
// @agent-caution FASTHIT=0/1 必须逐拍等价（快口只提前出数，不替代 M1 响应）
// =============================================================================

  // ---- way 8:1 mux + C 级寄存 --------------------------------------------
  //   FAST=0：port0/port1 都在 C 级按寄存的 way 组合 mux（与旧窄口阵列逐拍等价）。
  //   FAST=1：port0 的数据在 B 级按当拍比较出的 `way0` 选，并打一拍进 C 级；
  //           port1 仍在 C 级 mux。B 级选出的字另外送 `ld_e1_*` 快口。
  localparam bit FASTHIT = openpif_params_pkg::L1D_FASTHIT;

  /* verilator lint_off UNUSEDSIGNAL */   // FASTHIT=1 时 port0 走 flop，这两根不用
  logic [127:0] dat_mux_c0, dat_mux_c1;
  logic [27:0]  dat_chk_mux_c0, dat_chk_mux_c1;

  // FASTHIT port0：直接用 B 级 one-hot 命中向量做 AND-OR way mux，去掉
  //  way0 编码→8:1 译码的一级组合；无命中时保持旧 way0=0 的等价选择。
  logic [127:0] dat_b0_mux;
  logic [27:0]  dat_b0_chk_mux;
  logic [L1D_WAYS_L-1:0] dat_b0_oh;
  assign dat_b0_oh = hit_any0 ? hit_oh0 : L1D_WAYS_L'(1);
  always_comb begin
    dat_b0_mux = '0;
    dat_b0_chk_mux = '0;
    for (int w = 0; w < L1D_WAYS_L; w++) begin
      dat_b0_mux     |= dat_way_dat[0][w] & {128{dat_b0_oh[w]}};
      dat_b0_chk_mux |= dat_way_chk[0][w] & {28{dat_b0_oh[w]}};
    end
  end
  always_comb begin
    dat_mux_c0     = dat_way_dat[0][dat_rd_way_q[0]];
    dat_chk_mux_c0 = dat_way_chk[0][dat_rd_way_q[0]];
    dat_mux_c1     = dat_way_dat[1][dat_rd_way_q[1]];
    dat_chk_mux_c1 = dat_way_chk[1][dat_rd_way_q[1]];
  end
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (FASTHIT) begin : g_dat_fast
      always_ff @(posedge clk_i) begin
        if (dat_a_en_b) begin
          dat_rd_data[0] <= dat_b0_mux;
          dat_rd_chk[0]  <= dat_b0_chk_mux;
        end
      end
      assign dat_rd_data[1] = dat_mux_c1;
      assign dat_rd_chk[1]  = dat_chk_mux_c1;
    end else begin : g_dat_slow
      assign dat_rd_data[0] = dat_mux_c0;
      assign dat_rd_chk[0]  = dat_chk_mux_c0;
      assign dat_rd_data[1] = dat_mux_c1;
      assign dat_rd_chk[1]  = dat_chk_mux_c1;
    end
  endgenerate

  // ---- B 级单份 ECC 解码（FAST 的 E1 快口用；FAST=0 时输出被忽略）----------
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0][6:0] b_ecc_dum_chk;
  /* verilator lint_on UNUSEDSIGNAL */
  openpif_l1d_ecc #(.CHUNKS(4)) u_ecc_b (
      .enc_data_i   ('0),
      .enc_chk_o    (b_ecc_dum_chk),
      .dec_data_i   (dat_b0_mux),
      .dec_chk_i    (dat_b0_chk_mux),
      .dec_data_o   (b_dat_ecc_corr),
      .dec_corr_o   (b_ecc_corr),
      .dec_uncorr_o (b_ecc_unc)
  );

  // ---- B 级字与 C 级（M1）**逐位同构**的旁路（E1 快口的唯一数据源） --------
  //   不变式：`b_dat_ecc_m(N)` 必须恒等于 `dat_rd_corr_m[0](N+1)`（同一 load）。
  //   两边的差别只有旁路项，故这里把 B 级的旁路改成**与 C 级同一表达式**：
  //     C 级：`dat_rd_corr_w[0]`（= 本拍 `dat_rd_data[0]` 的 ECC 纠正）在本拍用
  //           `st_wr_valid_q/st_wr_addr_q/st_wr_data_q` 同字替换；
  //     而 `st_wr_valid_q(N+1)/st_wr_addr_q(N+1)/st_wr_data_q(N+1)` 正是
  //           `st_pend_wr(N)/{st_pend_set_q,st_pend_way_q,st_pend_word_q}(N)/st_merge(N)`
  //           的寄存（见 `openpif_l1d_mshr.svh` 的 `st_wr_* <=` 块）。
  //   ⇒ B 级用 `st_pend_wr && 同字` 选 `st_merge`，两侧**逐位相同**（ECC 纠正也
  //   同序：先纠正后旁路）。原先 B 级用的是**上一拍**的写（`st_wr_valid_q`），C 级
  //   用的是**本拍**的写 —— 两个旁路项各自生效时就是 E1/M1 分叉的全部来源
  //   （sha-test / radix2 在 3.0M/2.9M 拍触发：load 的 A 级读与同字 store 的阵列
  //   写同沿，B 级把上一笔写补上去，C 级补的是本拍这笔）。
  //   其余写源（fill/scrub/poison/inval）两侧都不旁路，且 fill/inval 连带改 tag
  //   ⇒ 由 hit/miss 口径覆盖（miss 时 `hit_any0=0` 已排除）。
  logic st_pend_b0_hit;                 // 本拍落盘的写落在 lane0 这个字上
  assign st_pend_b0_hit = st_pend_wr &&
                          ({st_pend_set_q, st_pend_way_q, st_pend_word_q} ==
                           {dat_a_sw_q[8:2], way0, dat_a_sw_q[1:0]});
  logic st_a0_hit;                      // 上一拍落盘的写落在 lane0 这个字上
  // 地址拼接序必须与 `st_wr_addr_q = {set, way, word}` 一致：
  //   `dat_a_sw_q = {set[6:0], word[1:0]}` ⇒ 正确形式是 {dat_a_sw_q[8:2], way0, dat_a_sw_q[1:0]}。
  //   原先写的 `{dat_a_sw_q, way0}` = {set, word, way}（way/word 次序颠倒）⇒ 只有
  //   word==way 时才偶然命中：这就是 B 级同字旁路"时灵时不灵"的根因（sha-test
  //   2.9959M tag=41：B 级按错的拼接错误命中，把别的字数据塞进 E1 播值）。
  assign st_a0_hit = st_wr_valid_q &&
                     ({dat_a_sw_q[8:2], way0, dat_a_sw_q[1:0]} == st_wr_addr_q);
  // 两级同字旁路（与 C 级 `dat_rd_corr_m[0]` 的两级逐条同源）：
  //   ① `st_wr_valid_q`：A 级读发出那一沿落盘的写（WR_BYPASS=0 ⇒ 读到写前值）；
  //   ② `st_pend_wr`：本拍落盘的写（B 级读之后才写进阵列）。
  //   后写的更新 ⇒ ② 放在最后覆盖 ①。
  always_comb begin
    b_dat_ecc_m = b_dat_ecc_corr;
    if (st_a0_hit)     b_dat_ecc_m = st_wr_data_q;
    if (st_pend_b0_hit) b_dat_ecc_m = st_merge;
  end

  assign ld_e1_valid_o[0]  = FASTHIT && cmp_vld_q[0] && !cmp_xwin_q[0];
  assign ld_e1_hit_o[0]    = cmp_vld_q[0] && hit_any0 && !(|b_ecc_unc);
  assign ld_e1_off_o[0]    = cmp_off_q[0];
  assign ld_e1_nbytes_o[0] = cmp_nbytes_q[0];
  assign ld_e1_win_o[0]    = {128'd0, b_dat_ecc_m};
  // lane1 保持 3 拍通路（"lane0-only"变体）；全 way 变体在此按同一方式接 lane1。
  assign ld_e1_valid_o[1]  = 1'b0;
  assign ld_e1_hit_o[1]    = 1'b0;
  assign ld_e1_off_o[1]    = '0;
  assign ld_e1_nbytes_o[1] = '0;
  assign ld_e1_win_o[1]    = '0;


  // ---- C 级：响应 ---------------------------------------------------------
  logic              m1_vld_q [1:0];
  logic              m1_hit_q [1:0];
  logic              m1_full_q [1:0];
  logic              m1_xwin_q [1:0];
  logic [3:0]        m1_off_q [1:0];
  logic [3:0]        m1_nbytes_q [1:0];

  // load 数据读与 store 的 RMW 整字写同拍同字：阵列 WR_BYPASS=0，该拍读回写前
  // 数据（且 SQ 项可能已随 st_done 释放、转发不可用）。把**真正写进阵列的那个
  // 16 B 字**（RMW 合并结果，含未写字节）寄存一拍，在该字的响应拍整体替换，
  // 等价于把 pending write merge 进返回窗口——不需要 replay，也不会形成风暴。
  //   声明前移：B 级快口（`b_dat_ecc_m`）也要做同一个同字旁路。
  logic [127:0]         dat_rd_corr_m [1:0];

  logic [255:0]      rsp_win [1:0];

  // PTW probe 的 8 B 数据：`dat_rd_corr_m[1]` 是**本次读口 1 地址**对应的 16 B 字
  //   （已含同拍/上一拍写入的同字旁路），8 B 由 pa[3] 选择高/低半。
  assign probe_data_o = ptw_hi_q ? dat_rd_corr_m[1][127:64]
                                 : dat_rd_corr_m[1][63:0];

  logic [1:0] rsp_unc_lane;

  // pending store 的整字写与本次响应同字时，用"写后的整字"替换读回值（WR_BYPASS=0
  // 的阵列在写边沿才更新，这一拍读到的是旧值）。`dat_rd_addr_q` 与 `dat_rd_corr_w`
  // 严格同源（同一拍寄存的读地址/读数据）。
  always_comb begin
    // 先铺"迟一拍"的第二级旁路（`st_wr2_*` = 落盘于 A→B 的那笔写），再由
    //   一级旁路（`st_wr_valid_q` = 落盘于 B→C 的更新一笔）覆盖 ⇒ **程序序更晚的
    //   store 永远赢**。这个顺序必须与 B 级快口 `b_dat_ecc_m` 的两级旁路顺序
    //   （`st_a0_hit` 先、`st_pend_b0_hit` 后）逐条一致：两笔相邻 store 落在同一
    //   16B 字上时，旧顺序让 C 级用"老的覆盖新的"、B 级用"新的覆盖老的"，
    //   E1 播值与 M1 响应就分叉（sha-test/radix2/parser 的 E1 fast broadcast 断言）。
    for (int p = 0; p < 2; p++)
      dat_rd_corr_m[p] = dat_rd_corr_w[p];
    // FASTHIT 的 port0 读在 **A 级** 发出（比 B 级读口早一拍）⇒ 它还可能错过
    //   "A 级读那一沿落盘"的写；这一笔在下一拍的 `st_wr_valid_q` 里，故 C 级
    //   响应（本拍）要用 `st_wr2_*`（再迟一拍的那组）补第二级旁路。port1 的读
    //   在 B 级发出，一级旁路已经对齐，不能重复旁路。
    if (FASTHIT && st_wr2_valid_q && (dat_rd_addr_q[0] == st_wr2_addr_q))
      dat_rd_corr_m[0] = st_wr2_data_q;
    for (int p = 0; p < 2; p++)
      if (st_wr_valid_q && (dat_rd_addr_q[p] == st_wr_addr_q))
        dat_rd_corr_m[p] = st_wr_data_q;
  end

  always_comb begin
    for (int l = 0; l < 2; l++) begin
      // 单 lane 访问时 lo 口固定为 lane 号；跨窗时 hi 口是另一个口
      rsp_win[l] = {128'd0, dat_rd_corr_m[l]};
      if (m1_xwin_q[l]) begin
        rsp_win[l] = {dat_rd_corr_m[1 - l], dat_rd_corr_m[l]};
      end
    end
  end

  // 2 bit 错：该次访问按 miss 处理（LQ replay -> 分配 fill），并 poison 该行
  always_comb begin
    rsp_unc_lane[0] = dat_port_unc[0] | (m1_xwin_q[0] && dat_port_unc[1]);
    rsp_unc_lane[1] = dat_port_unc[1] | (m1_xwin_q[1] && dat_port_unc[0]);
  end

  assign ld_rsp_valid_o[0]     = m1_vld_q[0];
  assign ld_rsp_valid_o[1]     = m1_vld_q[1];
  assign ld_rsp_hit_o[0]       = m1_hit_q[0] && !rsp_unc_lane[0];
  assign ld_rsp_hit_o[1]       = m1_hit_q[1] && !rsp_unc_lane[1];
  assign ld_rsp_miss_o[0]      = m1_vld_q[0] && (!m1_hit_q[0] || rsp_unc_lane[0]);
  assign ld_rsp_miss_o[1]      = m1_vld_q[1] && (!m1_hit_q[1] || rsp_unc_lane[1]);
  assign ld_rsp_mshr_full_o[0] = m1_vld_q[0] && !m1_hit_q[0] && m1_full_q[0];
  assign ld_rsp_mshr_full_o[1] = m1_vld_q[1] && !m1_hit_q[1] && m1_full_q[1];
  assign ld_rsp_off_o          = {m1_off_q[1], m1_off_q[0]};
  assign ld_rsp_nbytes_o       = {m1_nbytes_q[1], m1_nbytes_q[0]};
  assign ld_rsp_win_o[0]       = rsp_win[0];
  assign ld_rsp_win_o[1]       = rsp_win[1];
  assign ld_rsp_miss_id_o[0]   = m1_line_id_q[0];
  assign ld_rsp_miss_id_o[1]   = m1_line_id_q[1];

  // ---- 写口仲裁：invalidate > fill > store(ECC 合并) > scrub；
  //      tag 写：invalidate > fill > store > poison
  logic        st_hit_wr;
  logic        poison_vld_q;
  logic [SET_W-1:0] poison_set_q;
  logic [WAY_W-1:0] poison_way_q;
  logic        poison_go;
  // CMO 扫表写：一拍把一个 set 的 8 个 way 全部写成 INVALID（每 way 一个写口，
  //   共享 set 地址 ⇒ 128 拍扫完全表）。只在阵列完全静止时发起。
  logic        inval_wr_valid;
  logic [SET_W-1:0] inval_wr_set;

  // 阵列静止：无在途 miss/fill/写回、无 store 合并/scrub/poison、load 与 probe
  //   流水全空。CMO 只在此时开始（调用方 LSU 此时也已排空，见 bar_done_base）。
  logic        array_quiet;
  assign array_quiet_base = !fill_busy_q && !wb_busy &&
                      (cln_state_q == CLN_IDLE) && !st_pend_q && !scrub_vld_q &&
                      !poison_vld_q && !cmp_vld_q[0] && !cmp_vld_q[1] &&
                      !cmp_st_q && !cmp_ptw_q && !m1_vld_q[0] && !m1_vld_q[1] &&
                      !ptw_dat_vld_q && (pb_st_q == PB_IDLE);
  assign array_quiet = array_quiet_base && !ms_any;

  // 扫表写的前置由序列器内部判（`wr_free_i`），本拍写口可用时 `cmo_inval_en` 才 1
  assign inval_wr_valid = cmo_inval_en;
  assign inval_wr_set   = cmo_inval_set;

  assign st_hit_wr   = cmp_st_q && hit_st;
  assign st_rmw_need = st_hit_wr && !fill_busy_q && !st_pend_q;
  // fill 抢占 pending 合并时作废并报 miss（`st_miss_d` 已有该项），由 SQ 重试。
  // 注意：不能把 pending 保留到 fill 之后——fill 可能换掉该 way，导致回写污染新行；
  // 也不能静默丢弃——`st_miss_o` 必须脉冲，否则单笔在途的 drain 会挂死。
  assign st_pend_cancel = st_pend_q && fill_busy_q;

  always_comb begin
    dat_wr_en    = 1'b0;
    dat_wr_addr  = '0;
    dat_wr_data  = '0;
    dat_wr_strb  = '0;
    tag_wr_valid = 1'b0;
    tag_wr_way   = '0;
    tag_wr_word  = '0;
    tag_wr_set   = '0;
    st_pend_wr   = 1'b0;
    scrub_go     = 1'b0;
    poison_go    = 1'b0;

    if (inval_wr_valid) begin
      // 整 set 无效化：所有 way 同时写 INVALID（`tag_wr_en` 在下面的生成块里
      //   对这一拍置全 1；校验位由本 word 重新编码，与写入值同源）。
      tag_wr_valid = 1'b1;
      tag_wr_way   = '0;                       // 仅作占位，写使能不用它
      tag_wr_set   = inval_wr_set;
      tag_wr_word  = {28'd0, L1D_ST_INVALID, 1'b0, 1'b0};
    end else if (line_inval_en) begin
      // I-595：按行 invalidate——只写命中 way（与整表扫表写互斥：两者分属
      //   不同序列化指令，ex_sys 保证不同时在飞）
      tag_wr_valid = 1'b1;
      tag_wr_way   = line_inval_way;
      tag_wr_set   = line_inval_set;
      tag_wr_word  = {28'd0, L1D_ST_INVALID, 1'b0, 1'b0};
    end else if (fill_busy_q) begin
      // fill 4 拍整字写（校验位由 dat_wr_data 重新编码）
      dat_wr_en   = 1'b1;
      dat_wr_addr = {ms_set_q[ms_fill_idx], ms_way_q[ms_fill_idx], fill_cnt_q};
      dat_wr_data = fill_buf_q[fill_cnt_q*128 +: 128];
      dat_wr_strb = 16'hFFFF;
      // I-CMP-PARSER：fill **首拍**先把 victim way 的 tag 置 INVALID（valid 清 0），
      //   数据仍逐拍写入，最后一拍再写新 tag+valid。否则 fill 期间 way 的数据已被
      //   逐拍覆盖、而 tag 仍是 victim 的 ⇒ 在飞 load 命中旧 tag、读回新行数据
      //   （parser-125k n=32000 的首错现场：ALLOC way=1 → FILL beat0 → TAGWR）。
      //   P2（victim buffer + lazy writeback）：脏 victim 的身份/数据已存进分配它
      //   的 MSHR 项（`ms_vb_*`），WB_RD 捕获在新行安装期间完成、排空在其后 ——
      //   这里清 valid/清 dirty 与写回的顺序依赖**解除**：victim 行身份已安全落在
      //   victim buffer 里，fill 首拍置 INVALID 不再与在途写回冲突（boot P1 的
      //   `!wb_busy` 请求门与 l2i 的 per-way 避让只作保守余量保留）。
      if (fill_cnt_q == 2'd0) begin
        tag_wr_valid = 1'b1;
        tag_wr_way   = ms_way_q[ms_fill_idx];
        tag_wr_set   = ms_set_q[ms_fill_idx];
        tag_wr_word  = {28'd0, L1D_ST_INVALID, 1'b0, 1'b0};
      end
      if (fill_cnt_q == 2'd3) begin
        tag_wr_valid = 1'b1;
        tag_wr_way   = ms_way_q[ms_fill_idx];
        tag_wr_set   = ms_set_q[ms_fill_idx];
        tag_wr_word  = {ms_tag_q[ms_fill_idx], L1D_ST_CLEAN, 1'b0, 1'b0};
      end
    end else if (st_pend_q) begin
      // store：旧字（C 级读口 1 的返回值）+ 写数据按字节合并后整字写
      dat_wr_en    = 1'b1;
      dat_wr_addr  = {st_pend_set_q, st_pend_way_q, st_pend_word_q};
      dat_wr_data  = st_merge;
      dat_wr_strb  = 16'hFFFF;
      st_pend_wr   = 1'b1;
      tag_wr_valid = 1'b1;
      tag_wr_way   = st_pend_way_q;
      tag_wr_set   = st_pend_set_q;
      tag_wr_word  = {st_pend_tag_q, L1D_ST_DIRTY, 1'b1, 1'b0};
    end else if (scrub_vld_q) begin
      // 1 bit 纠正后的写回（整字重编码）
      dat_wr_en   = 1'b1;
      dat_wr_addr = scrub_addr_q;
      dat_wr_data = scrub_data_q;
      dat_wr_strb = 16'hFFFF;
      scrub_go    = 1'b1;
    end

    // tag poison（2 bit 错 -> 该 way 置 INVALID，下次命中变 miss refill）
    if (!fill_busy_q && !st_pend_q && poison_vld_q) begin
      tag_wr_valid = 1'b1;
      tag_wr_way   = poison_way_q;
      tag_wr_set   = poison_set_q;
      tag_wr_word  = {28'd0, L1D_ST_INVALID, 1'b0, 1'b0};
      poison_go    = 1'b1;
    end
  end

  // 掩码字节合并：be=1 取写数据，be=0 保留（纠正后的）旧字节
  always_comb begin
    st_merge = '0;
    for (int b = 0; b < 16; b++) begin
      st_merge[b*8 +: 8] = st_pend_be_q[b] ? st_pend_data_q[b*8 +: 8]
                                          : dat_rd_corr_w[1][b*8 +: 8];
    end
  end

  always_comb begin
    for (int w = 0; w < L1D_WAYS_L; w++) begin
      // 整 set 无效化：8 个 way 的写口同拍全开（地址相同 = inval_wr_set）
      tag_wr_en[w]   = inval_wr_valid | (tag_wr_valid && (tag_wr_way == WAY_W'(w)));
      tag_wr_data[w] = tag_wr_word;
    end
  end

  // `fill_done` 是"等待者可能晚一拍登记"的事件：L1D 在 B 级决定 alloc/mshr_full
  // （fill_cnt_q==3 时 busy_mshr 仍为 1），C 级才把 miss 响应交给 LSU，LSU 在同一
  // C 级（= 响应拍）的 M1 才把"等 fill"写进 LQ。若 fill 恰在 B 级完成，脉冲比
  // 等待登记早一拍 → LQ 永远等不到事件（I-26b：两个 load 卡在 LQ, wms=1 wid=0,
  // MSHR 已空、无后续 fill）。
  // 解决：事件窗口 = 脉冲拍 + 寄存的下一拍。等待者无论在响应拍还是 +1 拍登记，
  // 都能在同一事件窗口内看到并清 waiting（LQ 的 target-met 与 rpl_set 同拍生效，
  // 后来的赋值胜出 ⇒ 恰好清一次，不会重复完成）。窗口只有 2 拍，不会掩盖真事件。
  // "资源可用"事件：除了 fill 完成，**脏 victim 写回**（wb_busy）也计入
  // `busy_mshr`，而写回结束不会产生 fill_done。若一个 miss 在 wb_busy 期间被
  // 判成 mshr_full，它会去等一个永不到来的 fill 事件（I-26e：load tag 204 在
  // wb_state=WB_WR 期间响应 mshr_full，之后 MSHR 已空但 LQ 永远 waiting）。
  // 因此事件 = fill_done 脉冲/延展 ∪ `busy_mshr` 下降沿（排除紧跟在 fill
  // 脉冲后的那次下降，避免同一事件产生 3 拍窗口）。
  logic fill_done_pulse, fill_done_q, busy_mshr_q, mshr_free_pulse;
  assign fill_done_pulse = fill_busy_q && (fill_cnt_q == 2'd3);
  assign mshr_free_pulse = busy_mshr_q && !busy_mshr && !fill_done_q;
  assign fill_done_valid_o = fill_done_pulse | fill_done_q | mshr_free_pulse;
  assign fill_done_id_o    = fill_id_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      fill_done_q <= 1'b0;
      busy_mshr_q <= 1'b0;
    end else begin
      fill_done_q <= fill_done_pulse;
      busy_mshr_q <= busy_mshr;
    end
  end

  logic st_done_d, st_miss_d;
  assign st_done_o = st_done_d;
  assign st_miss_o = st_miss_d;

  // store 整字写事件（断言/PMU 用）：写入发生在 `st_pend_wr` 那一拍的时钟沿。
  assign st_wr_pulse_o = st_pend_wr;
  assign st_wr_sw_o    = {st_pend_set_q, st_pend_word_q};
  assign st_wr_be_o    = st_pend_be_q;
  assign st_wr_tag_o   = st_pend_tag_q[27:1];

