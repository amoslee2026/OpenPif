// =============================================================================
// openpif_lsu_amo.svh — AMO/SC 覆盖表
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：已出 M1 未 drain 的 AMO/SC 新值覆盖表及其释放条件
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §8
// @agent-caution 覆盖项数量不得超过 ROB 深度；释放必须与 SQ 项离队同步
// =============================================================================
  // =====================================================================
  // AMO/SC 覆盖表（≤ ROB 深度）
  //   SQ 项阵列只在分配时写（2 写口全给 2 lane 分配），因此 M1 得到的 AMO RMW
  //   新值与 SC 失败标记不能回写项阵列。top 侧按 **SQ 索引**逐项保留覆盖记录
  //   （`sq_rmw_*`）：覆盖记录从 read-old 完成（M1）存活到 **drain ack**，而
  //   drain 落后退休的深度只受 SQ 容量约束（I-172 的滞留积压正是这种场景），
  //   并不是"一定还挂在 ROB 里"。旧实现按 ROB_W 定深（8 条），覆盖同时在飞的
  //   AMO/SC 达到 8 条时 `ov_sel` 落空，RMW 新值被**静默丢弃**：SQ 项保持分配
  //   时的 data（= rs2 操作数），被更年轻 load 原样转发，drain 又把操作数写进
  //   L1D（双份错值）。按 SQ 逐项索引后"装不下"在结构上不可能，ov 分配器
  //   （`ov_sel`/`ov_free`）整体删除。
  //   —— 实测 ISA_AMO @3437cab37（FAIL 6566，instret=6487）：t=64945000
  //      `sq_upd_v=1 idx=20`（amoor.w.aq @0x80002932 的 RMW 新值 0x6f24d75b）
  //      因表满（8/8：idx 6,8,10,12,13,15,17,18 未 drain）无对应写入；
  //      t=64975000 lwu @0x8000293a 转发拿到操作数 0x0f248141（期望
  //      0x6f24d75b）⇒ bne 落 fail；t=65795000 该项 drain 时 `ov_dr_hit=0`，
  //      又把操作数写进 L1D。修复后由下方两条 SIM 断言咬合。
  // =====================================================================
  localparam int OVN = SQ_ENTRIES;

  logic [OVN-1:0]              sq_rmw_v;
  logic [OVN-1:0][63:0]        sq_rmw_data;
  logic [OVN-1:0]              sq_rmw_skip;
  // `sq_rmw_wdone`：该覆盖项的存储写**已由非缓存原子序列完成**（I-170）。它与
  //   `skip` 分开：转发仍用 `data`（新值），但 drain 不得再写一次（重复写会把
  //   别核随后完成的 AMO 覆盖掉）。SC 失败的项用 `skip`（不写、不转发新值）。
  logic [OVN-1:0]              sq_rmw_wdone;

  // （`sq_amo_q`/`sq_amo_pend` 已在 sq_cam 声明块前置声明——st_fwd 例化在先）

  // 每项 SQ 是否**真的要写内存**：覆盖记录带 `skip` 的项（典型是
  // reservation 失败的 SC：`sq_upd_skip = !resv_hit_eff`）最终不会写内存，
  // 因此不属于 ISA 意义上的「LR 与 SC 之间的同 8 B 粒度 store」。
  //   ACT `Sv_ExceptionsZalrsc*` 实测：`lr.w; nop; sc.w` 重试循环里，
  //   每条失败的 SC 都在 SQ 里留一条同 PA、`cam_v=1` 的项（drain 惰性），
  //   于是下一轮 `sc_iv_st` 恒 1 ⇒ SC 永远失败（自锁死）。按「只算真要写的项」
  //   过滤后，重试能在一次 LR 建起保留位后成功。
  //   注意 `sq_rmw_skip` 是寄存器输出（`sq_upd_skip` 在 M1 打表），不构成组合环。
  logic [SQ_ENTRIES-1:0] sq_no_write;
  always_comb begin
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      sq_no_write[i] = sq_rmw_v[i] && sq_rmw_skip[i];
    end
  end

  always_comb begin
    sc_iv_st = 1'b0;
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      if (sq_cam_v[i] && !sq_no_write[i] &&
          (sq_cam_pa[i][PA_W-1:3] == resv_lr_gran_q) &&
          lsu_is_older(resv_lr_seq_q, sq_cam_seq[i]) &&
          lsu_is_older(sq_cam_seq[i], op_m1[0].seq)) begin
        sc_iv_st = 1'b1;
      end
    end
  end

  logic                      ov_dr_hit, ov_dr_skip, ov_dr_wdone;
  logic [63:0]               ov_dr_data;
  logic                      ov_fw_hit [1:0], ov_fw_skip [1:0];
  logic [63:0]               ov_fw_data [1:0];
  logic [63:0]               fwd_data_e1o [1:0];
  logic                      dr_skip_e;
  logic [63:0]               dr_data;

  // 覆盖记录：按 SQ 索引直写（无分配器）。分配拍清（索引复用，含 flush 后
  // 复用）；M1 打表（AMO RMW 新值 / SC 标记）；drain ack 释放。
  //   同拍优先级说明：`sq_upd` 与 `sq_dr_ack` 不可能同拍同 idx —— 覆盖记录在
  //   read-old 完成（M1）才写入，而该项 drain 必须先退休（完成 → 退休 → drain
  //   至少隔 2 拍）；索引复用又要求旧项先释放。故写优先、释放其次即无歧义。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      sq_rmw_v     <= '0;
      sq_rmw_data  <= '0;
      sq_rmw_skip  <= '0;
      sq_rmw_wdone <= '0;
      sq_amo_q    <= '0;
    end else begin
      for (int l = 0; l < LANES; l++) begin
        if (accept_new[l] && u_is_store[l]) begin
          sq_rmw_v[issue_sq_idx_i[l]]     <= 1'b0;
          sq_rmw_wdone[issue_sq_idx_i[l]] <= 1'b0;
          sq_amo_q[issue_sq_idx_i[l]] <= u_is_rmw[l] && !cand[l].fault;
        end
      end
      if (sq_upd_v) begin
        sq_rmw_v[sq_upd_idx]     <= 1'b1;
        sq_rmw_data[sq_upd_idx]  <= sq_upd_data;
        sq_rmw_skip[sq_upd_idx]  <= sq_upd_skip;
        sq_rmw_wdone[sq_upd_idx] <= sq_upd_wdone;
      end
      if (sq_dr_ack) begin
        sq_rmw_v[sq_dr_i] <= 1'b0;
        sq_amo_q[sq_dr_i] <= 1'b0;
      end
    end
  end

  assign sq_amo_pend = sq_amo_q & ~sq_rmw_v;

  // drain 侧查表（按 sq_dr_i 索引）
  assign ov_dr_hit   = sq_rmw_v[sq_dr_i];
  assign ov_dr_data  = sq_rmw_data[sq_dr_i];
  // drain 不写：SC 失败（skip）或存储已由 nc 原子序列写过（wdone）
  assign ov_dr_skip  = sq_rmw_skip[sq_dr_i] | sq_rmw_wdone[sq_dr_i];
  assign ov_dr_wdone = sq_rmw_wdone[sq_dr_i];

  // 转发侧查表（AMO 项未 drain 前，转发数据取 RMW 新值）
  //   genvar 用 `gv_ov`：与上面 `g_fwd` 的模块级 `genvar gf` 重名会被 VCS 判
  //   "Second declaration for identifier 'gf' ignored"（IPDW，功能等价但稀释告警）。
  generate
    for (genvar gv_ov = 0; gv_ov < 2; gv_ov++) begin : g_ov_fw
      always_comb begin
        ov_fw_hit[gv_ov]  = sq_rmw_v[fwd_idx_e1[gv_ov]];
        ov_fw_data[gv_ov] = sq_rmw_data[fwd_idx_e1[gv_ov]];
        ov_fw_skip[gv_ov] = sq_rmw_skip[fwd_idx_e1[gv_ov]];
        fwd_data_e1o[gv_ov] = (ov_fw_hit[gv_ov] && !ov_fw_skip[gv_ov]) ? ov_fw_data[gv_ov]
                                                                       : fwd_data_e1[gv_ov];
      end
    end
  endgenerate

