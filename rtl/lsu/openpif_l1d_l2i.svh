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
  //   `l2_req_vld_c` 要求 `!fill_busy_q && !wb_busy`（fill 数据通道与写回通道
  //   都在途时不得再发新请求）；可选项 = 已分配未发出的最低索引项。
  //   `l2_req_id_c` 即该项的行级 id（`L1I_ID_BASE + entry`，memory.md §15 的 id
  //   空间划分）。
  logic [MSHR_W-1:0] l2_req_pick;
  logic              l2_req_pick_vld;
  always_comb begin
    l2_req_pick     = '0;
    l2_req_pick_vld = 1'b0;
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      if (ms_valid_q[e] && !ms_sent_q[e] && !l2_req_pick_vld) begin
        l2_req_pick     = MSHR_W'(e);
        l2_req_pick_vld = 1'b1;
      end
    end
  end
  assign l2_req_vld_c = !fill_busy_q && !wb_busy && !l2_req_pending && l2_req_pick_vld;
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
  always_comb begin
    l2_rsp_claim_c = 1'b0;
    l2_rsp_idx_c   = '0;
    for (int e = 0; e < L1D_MSHR_N; e++) begin
      // 守卫：posted 写回的完成 ack（id 3）与 fill 共用 L1D 响应端口，排除之；
      //   再按 `== ms_id_q[e]` 精确保领本项。`!fill_busy_q` 防止一笔响应在一次
      //   fill 进行中重复认领（同一 `fill_cnt` 被重置）。首中即停：id 映射跳过
      //   保留 id 3 后 entry 15 回卷为 0，与 entry 0 同名，取低索引项保证两笔
      //   id-0 响应各归各项。
      if (!l2_rsp_claim_c && l2_rsp_valid_i && !fill_busy_q && ms_valid_q[e] &&
          l2_rsp_id_i != 4'd3 && (l2_rsp_id_i == ms_id_q[e])) begin
        l2_rsp_claim_c = 1'b1;
        l2_rsp_idx_c   = MSHR_W'(e);
      end
    end
  end

  // ---- AMO lock 输出（l1d.sv 端口）-----------------------------------------
  assign amo_lock_gnt_o  = amo_lock_gnt_c;
  assign amo_lock_idx_o  = amo_lock_idx_c;
