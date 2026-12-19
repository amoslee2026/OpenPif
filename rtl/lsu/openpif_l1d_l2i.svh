// =============================================================================
// openpif_l1d_l2i.svh — L2 端口按项仲裁与 fill 响应认领
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织。
//
// 职责：L2 读 fill 请求的按项序列化（一拍一个可发项）与 fill 响应按 id 认领
//   （`l2_rsp_claim_c`/`l2_rsp_idx_c`），登记 `ms_fill_idx`/`fill_id_active`。
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §15 §9
// @agent-caution fill 与写回互斥；L2 端口拍位与 ack 契约不得改
// =============================================================================

  // ---- L2 请求序列化：一拍最多挑出一个可发请求的 MSHR 项 -----------------
  //   `l2_req_vld_c` 原先还要求 `!wb_busy`，boot P1 放宽为：写回在途时仍可发
  //   fill 请求，只按 victim way 避让在途写回（见下方 pick）。
  //   `l2_req_id_c` 即该项的行级 id（`L1I_ID_BASE + entry`，memory.md §15 的 id
  //   空间划分）。
  logic [MSHR_W-1:0] l2_req_pick;
  logic              l2_req_pick_vld;
  logic [L1D_MSHR_N-1:0] l2_req_cand;
  always_comb begin
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      l2_req_cand[e] = 1'b0;
      if (ms_valid_q[e] && !ms_sent_q[e]) begin
        // I-CMP-PARSER 放宽（boot P1）：原先 `l2_req_vld_c` 整词要求 `!wb_busy`，
        //   现在写回在途时仍可发 fill 请求 —— 但只挑 victim way 与在途写回不同的项。
        //   脏 victim 一定就是分配它的 MSHR 项；比较用本项自己的 way（`ms_way_q[e]`），
        //   不是本项的索引（`e` 是 MSHR 项号 0..11，way 是 cache way 0..7，比错空间会
        //   漏避让）。同 way 时首拍 tag 置 INVALID 会把尚未排空的 victim 行身份先
        //   摸黑（store 重试路径），异 way 则互不相干。挑到即发，不回退成整词等待。
        // P2：victim buffer 让排空脱离 store/fill 关键路径后，这条 per-way 避让
        //   仍在 —— 但它避让的是**在飞 VB 槽正被捕获/排空摸黑的那个 way**：判据
        //   从 P1 的 `wb_way_q`（分配拍锁存的 victim way）改为 `vb_way_r`（捕获槽
        //   优先，否则排空槽的统一 way 身份，见 decl）。用 `vb_active` 限定：只在
        //   有槽在飞时挡同 way 项。
        // P3 修正：接力槽（ms_vb_q=1、cap=0）尚未捕获 victim 行，fill 请求必须
        //   等交棒并完成捕获/排空后才能发；否则 fill 会把该 way 里的脏 victim
        //   覆盖成新行，随后 VB 捕获写回错误数据。
        if (!(ms_vb_q[e] && !ms_vb_cap_q[e]) &&
            (!vb_active || (ms_way_q[e] != vb_way_r)))
          l2_req_cand[e] = 1'b1;
      end
    end
    l2_req_pick_vld = |l2_req_cand;
    l2_req_pick = l1d_oh_mshr(l2_req_cand & (~l2_req_cand + L1D_MSHR_N'(1)));
  end
  //   认领守卫只在 VB 槽在飞时生效：写回的完成 ack（id 3）与 fill 响应共用 L1D
  //   响应端口，`l2_wr_valid_o` 占住 L2 的 l1d 请求口期间 fill 响应无法回投 ——
  //   与 `l2_req_pending` 同属"单笔在途"，不允许再次认领。P3 把 `wb_busy`（捕获）
  //   扩到 `vb_active`（捕获 ∪ 排空槽）：排空槽占用 l2_wr 通道的拍里同样不认领。
  //   注：`vb_busy` 在排空拍退化为 `(wb_state_q == WB_WR)`（视图已不含排空槽），
  //   但排空槽也在 `vb_active` 里；per-way 避让同理改用 `vb_active`（见上）。
  assign l2_req_vld_c = !fill_busy_q && !l2_req_pending && l2_req_pick_vld &&
                       !(l2_rsp_claim_c && vb_active);
  assign l2_req_idx_c = l2_req_pick;
  //   id 映射：L2 响应按 `l2_rsp_id_i == ms_id_q[e]` 精确认领回 L1D 项；
  //   L1D 通道的 0..3 为 posted/NC/PTW/写完成保留 id，故 fill 取 4..15
  //   （N=L1D_MSHR_N=12，与 MSHR_D-4 一致）。L1I 走独立 3-bit 通道。
  assign l2_req_id_c  = l2_req_pick_vld
                      ? (4'(L1I_ID_BASE + l2_req_pick) + 4'd4)
                      : 4'd0;

  // ---- fill 响应按 id 认领：id == 本项 id ⇒ 本项被认领 ---------------------
  //   认领拍同时登记 `ms_fill_idx`（data 切片的 4 拍写阵列取行字段用，mshr 时序块）
  //   与 `fill_id_active`（行级 id 的寄存形式，唤醒广播用）。
  logic [L1D_MSHR_N-1:0] l2_rsp_match;
  always_comb begin
    for (int e = 0; e < L1D_MSHR_N; e++)
      l2_rsp_match[e] = l2_rsp_valid_i && !fill_busy_q && (l2_rsp_id_i != 4'd3) &&
                        ms_valid_q[e] && (l2_rsp_id_i == ms_id_q[e]);
    l2_rsp_claim_c = |l2_rsp_match;
    l2_rsp_idx_c = l1d_oh_mshr(l2_rsp_match & (~l2_rsp_match + L1D_MSHR_N'(1)));
  end

  // ---- AMO lock 输出（l1d.sv 端口）-----------------------------------------
  assign amo_lock_gnt_o  = amo_lock_gnt_c;
  assign amo_lock_idx_o  = amo_lock_idx_c;
