// =============================================================================
// openpif_l1d_sim.svh — 仿真断言
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：`ifndef SYNTHESIS` 段：L1D 行/tag 影子表与一致性断言
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §5
// @agent-caution 仅仿真；断言判据不得放宽
// =============================================================================

`ifndef SYNTHESIS
  // ---- I-200 永久护栏（时钟沿）：认领的 refill 响应必须属于本 L1D 的行请求 ----
  // L1D 的认领判据是 `l2_rsp_valid_i && ms_valid_q`（id 已在 `l2_req_id_o` 固定为
  //   行 refill 类 0）。L1D 的写回/clean 是 **posted 写**：`l2_wr_*` 只有
  //   valid/ready，没有写响应端口，所以 L2 对写完成回的 ack 必须无人认领。
  //   一旦写通道用了 refill 的响应 id（I-200：core_top 曾给写通道发 id 0），
  //   clean-all 的最后一个 ack 会落在 `ms_valid_q=1` 的拍上，被当成缺失行的
  //   回填数据 —— 缺失行里出现的是**被 clean 的那一行**的内容。
  //   本条把"认领的响应 id"钉死为最近一次行请求发出的 id；变异（写通道 id 改回
  //   0）会与 core_top 的 id 类断言一起打停。
  //   `l2_req_id_q` 在 decl.svh 声明、mshr.svh 时序块寄存（请求握手拍）。
  //   N 项 MSHR 后，一笔响应可以认领**任一项**的行级 id（不再恒等于最近一次
  //   请求的 id）；本条改为"响应 id 必须是某个在飞项的 id"，仍能抓住写通道
  //   误用 refill 响应 id 类的 I-200 现场。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && l2_rsp_valid_i && ms_any) begin
      logic [3:0] claim_id;
      claim_id = 4'd0;
      for (int e = 0; e < L1D_MSHR_N; e++)
        if (ms_valid_q[e] && (l2_rsp_id_i == ms_id_q[e])) claim_id = l2_rsp_id_i;
      assert (claim_id == l2_rsp_id_i)
        else $error("l1d: refill response id %0d != any outstanding request id — unclaimed response accepted as fill data (I-200)",
                    l2_rsp_id_i);
    end
  end
`endif

  // ---- CustCmo 整表维护序列器（rtl/l1d/openpif_l1d_inval_all.sv）-------
  //   kind：01=call(clean) / 10=ciall(clean→inval) / 11=iall(inval)。
  //   clean 段复用本模块的 clean-all 引擎（`cln_req_any`），扫表段用整组 tag 写。
  openpif_l1d_inval_all #(
      .SET_W (SET_W),
      .SETS  (L1D_SETS)
  ) u_l1d_inval_all (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .req_i         (seq_req),
      .kind_i        (seq_kind),
      .array_quiet_i (seq_quiet),
      .wr_free_i     (!fill_busy_q && !st_pend_q && !scrub_vld_q && !poison_vld_q),
      .clean_done_i  (cln_all_done),
      .fence_clean_i (clean_all_req_i),
      .clean_req_o   (cmo_cln_req),
      .inval_en_o    (cmo_inval_en),
      .inval_set_o   (cmo_inval_set),
      .done_o        (cmo_seq_done)
  );

  // ---- I-595：按行维护引擎实例移到 `openpif_l1d_coh.svh` ----------------
  //   引擎的请求口由 coh 切片做 EXT/SNP 串行仲裁（COH_EN=0 时为直通），
  //   故实例与其 done/hit 门的驱动同址，避免跨切片的多驱动。
  logic [L1D_WAYS_L*32-1:0] line_tag_flat;
  always_comb begin
    for (int w = 0; w < L1D_WAYS_L; w++)
      line_tag_flat[w*32 +: 32] = tag_corr_data[w];
  end
`ifndef SYNTHESIS
  // ---- 默认可关的接口监视（+l1d_mon=1 开启；不改变任何功能）----
  //   目的：store/load 端口字段不一致或带 X 时立即在失败拍打停，避免下游“静默旧值”。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("l1d_mon")) begin
      if (st_valid_i && st_ready_o) begin
        assert (st_be_i != 16'd0)
          else $error("l1d_mon: store accepted with be=0 pa=%0h", st_pa_i);
        assert (!$isunknown({st_pa_i, st_be_i, st_data_i}))
          else $error("l1d_mon: store beat has X pa=%0h be=%0h", st_pa_i, st_be_i);
      end
      for (int l = 0; l < 2; l++) begin
        if (ld_rsp_valid_o[l]) begin
          assert (!$isunknown({ld_rsp_win_o[l], ld_rsp_off_o[l], ld_rsp_nbytes_o[l]}))
            else $error("l1d_mon: load response lane%0d has X off=%0h n=%0h",
                        l, ld_rsp_off_o[l], ld_rsp_nbytes_o[l]);
          // 4 bit + 4 bit 的和在 4 bit 上下文里会把 16 截成 0（误报），显式扩 1 bit
          assert (({1'b0, ld_rsp_off_o[l]} + {1'b0, ld_rsp_nbytes_o[l]}) <= 5'd16)
            else $error("l1d_mon: load response lane%0d off=%0h n=%0h exceeds 16B",
                        l, ld_rsp_off_o[l], ld_rsp_nbytes_o[l]);
        end
      end
    end
  end
`endif
