// openpif_l2_mshr.sv — L2 未命中状态项（32 项）与同址合并（`l2_bus.md` §6.2）
//
// 职责
//   1) 未命中项分配：同址（PA[PA_W-1:6]）命中已有项时合并（最多两个等待者），
//      否则取最低空项；无同址项且无空项时 `full_o=1`（`L0` 停等，PMU `L2_MSHR_FULL`）；
//   2) AR 发射选择：`WAIT` 态中最低索引项 → `ar_*`，握手后转 `DATA`；
//   3) 填充 beat 计数：`last` 拍转 `DONE` 并给出 `fill_done_*`（addr/way 供阵列写入）；
//   4) 响应交付完成后按 `rel_mask_i`（每项一位）释放项；两 bank 可在同拍各自
//      释放一项（同址合并时两位重合，幂等）。
//
// 阵列说明
//   MSHR 元数据（32 × ~50 bit）是**本 block 内的 flop CAM**，不做大阵列推断；
//   `rtl/mem` 目前没有 MSHR 包装，已在 `spec/design/timing_budget.d/l2.json` 的
//   `mshr_note` 与本模块注释中登记为「待补 inventory 行」，未声称已 IP 化。
//
// @spec-ref spec/design/microarch/l2_bus.md §6.2 §6.3
module openpif_l2_mshr
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
(
    input  logic                              clk_i,
    input  logic                              rst_n_i,
    // ---- 分配 / 合并 ------------------------------------------------------
    input  logic                              alloc_valid_i,
    input  logic [PA_W-1:0]                   alloc_addr_i,
    input  logic [L2_WAY_W-1:0]               alloc_way_i,
    input  logic [4:0]                        alloc_age_i,
    input  logic [1:0]                        alloc_port_i,
    input  logic [3:0]                        alloc_id_i,
    input  logic                              alloc_is_wr_i,
    output logic                              alloc_ok_o,
    output logic                              alloc_merge_o,
    output logic [L2_MSHR_W-1:0]              alloc_idx_o,
    output logic                              full_o,
    // ---- AR 发射（总线读请求）-------------------------------------------
    output logic                              ar_valid_o,
    input  logic                              ar_ready_i,
    output logic [PA_W-1:0]                   ar_addr_o,
    output logic [L2_MSHR_W-1:0]              ar_idx_o,
    input  logic [L2_MSHR-1:0]                ar_ok_mask_i,
    // ---- 填充 beat --------------------------------------------------------
    input  logic                              beat_valid_i,
    input  logic [L2_MSHR_W-1:0]              beat_idx_i,
    input  logic                              beat_last_i,
    output logic                              fill_done_valid_o,
    output logic [L2_MSHR_W-1:0]              fill_done_idx_o,
    // ---- 释放（每项一位；两 bank 同拍完成响应时两项可在同拍释放）---------
    input  logic [L2_MSHR-1:0]                rel_mask_i,
    // ---- 状态查询 ---------------------------------------------------------
    output logic [L2_MSHR-1:0]                valid_o,
    output logic [L2_MSHR-1:0][PA_W-1:0]      addr_o,
    output logic [L2_MSHR-1:0][L2_WAY_W-1:0]  way_o,
    output logic [L2_MSHR-1:0][4:0]           age_o,
    output logic [L2_MSHR-1:0][1:0]           state_o,
    output logic [L2_MSHR-1:0][1:0]           port_o,
    output logic [L2_MSHR-1:0][3:0]           id_o,
    output logic [L2_MSHR-1:0]                mvalid_o,
    output logic [L2_MSHR-1:0][1:0]           mport_o,
    output logic [L2_MSHR-1:0][3:0]           mid_o,
    output logic [L2_MSHR-1:0]                is_wr_o
);


  localparam int IDX_W = L2_MSHR_W;

  logic [L2_MSHR-1:0]            valid_q;
  logic [L2_MSHR-1:0][PA_W-1:0]  addr_q;
  logic [L2_MSHR-1:0][L2_WAY_W-1:0] way_q;
  logic [L2_MSHR-1:0][4:0]       age_q;
  logic [L2_MSHR-1:0][1:0]       port_q;
  logic [L2_MSHR-1:0][3:0]       id_q;
  logic [L2_MSHR-1:0][1:0]       state_q;
  logic [L2_MSHR-1:0][1:0]       beat_q;
  logic [L2_MSHR-1:0]            mvalid_q;
  logic [L2_MSHR-1:0][1:0]       mport_q;
  logic [L2_MSHR-1:0][3:0]       mid_q;
  logic [L2_MSHR-1:0]            is_wr_q;

  assign valid_o  = valid_q;
  assign addr_o   = addr_q;
  assign way_o    = way_q;
  assign age_o    = age_q;
  assign state_o  = state_q;
  assign port_o   = port_q;
  assign id_o     = id_q;
  assign mvalid_o = mvalid_q;
  assign mport_o  = mport_q;
  assign mid_o    = mid_q;
  assign is_wr_o  = is_wr_q;

  // ---- 分配搜索 ----------------------------------------------------------
  // T-06：原实现是两条 **32 深度串行优先链**（同址匹配 / 最低空项各自降序扫描、
  //   后赋值覆盖），DC 展平后与 victim 锥串在同一个 cmp 拍里，是 `mshr.addr_q`
  //   端点长路径的主要成分。现在：
  //     * **同址匹配**（merge 判定）：32 叶子 + 5 级平衡树，携带命中项的 `mvalid_q`
  //       （省掉 `mvalid_q[match_idx]` 的 32:1 选择）；
  //     * **最低空项**：改成**寄存指针** `free_ptr_q`（不变量 = 当前 `valid_q` 的最低
  //       空索引）。维护它的「下一个最低空项」搜索只走寄存器→寄存器，分配拍只看到
  //       寄存器输出 ⇒ 分配拍锥里不再有「32 项搜索 + 索引编码」。
  //   两者都与原「降序扫描、最后赋值生效 ⇒ 取最低索引」**逐位等价**（空项仍取最低
  //   索引、同址匹配仍最低索引优先），MSHR 分配序/总线行为不变。
  logic                       match_any;
  logic [IDX_W-1:0]           match_idx;
  logic                       match_mv;
  logic                       free_any;            // 当前拍存在空项
  logic [IDX_W-1:0]           free_ptr_q;          // 最低空项（寄存不变量）

  localparam int NMS = L2_MSHR;                    // 32

  // ---- 同址匹配树 --------------------------------------------------------
  logic [NMS-1:0]             m_l;
  logic [NMS/2-1:0]           ma_f;
  logic [NMS/2-1:0][IDX_W-1:0] ma_i;
  logic [NMS/2-1:0]           ma_v;
  logic [NMS/4-1:0]           mb_f;
  logic [NMS/4-1:0][IDX_W-1:0] mb_i;
  logic [NMS/4-1:0]           mb_v;
  logic [NMS/8-1:0]           mc_f;
  logic [NMS/8-1:0][IDX_W-1:0] mc_i;
  logic [NMS/8-1:0]           mc_v;
  logic [NMS/16-1:0]          md_f;
  logic [NMS/16-1:0][IDX_W-1:0] md_i;
  logic [NMS/16-1:0]          md_v;
  logic                       me_f;
  logic [IDX_W-1:0]           me_i;
  logic                       me_v;

  // ---- 「下一拍最低空项」树（寄存器 → 寄存器，不在分配拍上）-------------
  logic [NMS-1:0]             vnext;               // 下一拍有效位图
  logic [NMS/2-1:0]           na_f;
  logic [NMS/2-1:0][IDX_W-1:0] na_i;
  logic [NMS/4-1:0]           nb_f;
  logic [NMS/4-1:0][IDX_W-1:0] nb_i;
  logic [NMS/8-1:0]           nc_f;
  logic [NMS/8-1:0][IDX_W-1:0] nc_i;
  logic [NMS/16-1:0]          nd_f;
  logic [NMS/16-1:0][IDX_W-1:0] nd_i;
  logic [IDX_W-1:0]           ne_i;
  logic [IDX_W-1:0]           free_next;

  always_comb begin
    for (int i = 0; i < NMS; i++) begin
      m_l[i] = valid_q[i] &&
               (addr_q[i][PA_W-1:BLK_W] == alloc_addr_i[PA_W-1:BLK_W]);
      // 下一拍有效位图：本拍释放清位、本拍「分配到空项」置位（可同拍复用被释放项）
      vnext[i] = (valid_q[i] & !rel_mask_i[i]) |
                 (alloc_ok_o & !alloc_merge_o & (free_ptr_q == IDX_W'(i)));
    end

    // 匹配树（携带命中项 mvalid）
    for (int i = 0; i < NMS/2; i++) begin
      ma_f[i] = m_l[2*i] | m_l[2*i+1];
      ma_i[i] = m_l[2*i] ? IDX_W'(2*i) : IDX_W'(2*i+1);
      ma_v[i] = m_l[2*i] ? mvalid_q[2*i] : mvalid_q[2*i+1];
    end
    for (int i = 0; i < NMS/4; i++) begin
      mb_f[i] = ma_f[2*i] | ma_f[2*i+1];
      mb_i[i] = ma_f[2*i] ? ma_i[2*i] : ma_i[2*i+1];
      mb_v[i] = ma_f[2*i] ? ma_v[2*i] : ma_v[2*i+1];
    end
    for (int i = 0; i < NMS/8; i++) begin
      mc_f[i] = mb_f[2*i] | mb_f[2*i+1];
      mc_i[i] = mb_f[2*i] ? mb_i[2*i] : mb_i[2*i+1];
      mc_v[i] = mb_f[2*i] ? mb_v[2*i] : mb_v[2*i+1];
    end
    for (int i = 0; i < NMS/16; i++) begin
      md_f[i] = mc_f[2*i] | mc_f[2*i+1];
      md_i[i] = mc_f[2*i] ? mc_i[2*i] : mc_i[2*i+1];
      md_v[i] = mc_f[2*i] ? mc_v[2*i] : mc_v[2*i+1];
    end
    me_f = md_f[0] | md_f[1];
    me_i = md_f[0] ? md_i[0] : md_i[1];
    me_v = md_f[0] ? md_v[0] : md_v[1];

    // 最低空项树（对 vnext 取最低 0 位）
    for (int i = 0; i < NMS/2; i++) begin
      na_f[i] = !vnext[2*i] | !vnext[2*i+1];
      na_i[i] = !vnext[2*i] ? IDX_W'(2*i) : IDX_W'(2*i+1);
    end
    for (int i = 0; i < NMS/4; i++) begin
      nb_f[i] = na_f[2*i] | na_f[2*i+1];
      nb_i[i] = na_f[2*i] ? na_i[2*i] : na_i[2*i+1];
    end
    for (int i = 0; i < NMS/8; i++) begin
      nc_f[i] = nb_f[2*i] | nb_f[2*i+1];
      nc_i[i] = nb_f[2*i] ? nb_i[2*i] : nb_i[2*i+1];
    end
    for (int i = 0; i < NMS/16; i++) begin
      nd_f[i] = nc_f[2*i] | nc_f[2*i+1];
      nd_i[i] = nc_f[2*i] ? nc_i[2*i] : nc_i[2*i+1];
    end
    // 全满时指针固定给 0（不变量仅在存在空项时有意义）
    ne_i = (!nd_f[0] && !nd_f[1]) ? '0 : (nd_f[0] ? nd_i[0] : nd_i[1]);

    match_any = me_f;
    match_idx = me_i;
    match_mv  = me_v;
    free_any  = |(~valid_q);
    free_next = ne_i;
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) free_ptr_q <= '0;
    else          free_ptr_q <= free_next;
  end

  // 合并项已占用两个等待者时视为不可分配（背压）
  logic merge_slot_free;
  assign merge_slot_free = !match_mv;

  assign alloc_merge_o = alloc_valid_i && match_any && merge_slot_free;
  assign alloc_ok_o    = alloc_valid_i && (alloc_merge_o || (!match_any && free_any));
  assign alloc_idx_o   = match_any ? match_idx : free_ptr_q;
  assign full_o        = !free_any && !match_any;

  // ---- AR 发射：WAIT 态最低索引（T-06：32 深度串行扫描 → 5 级平衡树）------
  logic             ar_found;
  logic [IDX_W-1:0] ar_pick;
  logic [NMS-1:0]   ar_l;

  logic [NMS/2-1:0]           aa_f;
  logic [NMS/2-1:0][IDX_W-1:0] aa_i;
  logic [NMS/4-1:0]           ab_f;
  logic [NMS/4-1:0][IDX_W-1:0] ab_i;
  logic [NMS/8-1:0]           ac_f;
  logic [NMS/8-1:0][IDX_W-1:0] ac_i;
  logic [NMS/16-1:0]          ad_f;
  logic [NMS/16-1:0][IDX_W-1:0] ad_i;
  logic                       ae_f;
  logic [IDX_W-1:0]           ae_i;

  always_comb begin
    for (int i = 0; i < NMS; i++) begin
      ar_l[i] = valid_q[i] && (state_q[i] == L2_MSHR_WAIT) && ar_ok_mask_i[i];
    end
    for (int i = 0; i < NMS/2; i++) begin
      aa_f[i] = ar_l[2*i] | ar_l[2*i+1];
      aa_i[i] = ar_l[2*i] ? IDX_W'(2*i) : IDX_W'(2*i+1);
    end
    for (int i = 0; i < NMS/4; i++) begin
      ab_f[i] = aa_f[2*i] | aa_f[2*i+1];
      ab_i[i] = aa_f[2*i] ? aa_i[2*i] : aa_i[2*i+1];
    end
    for (int i = 0; i < NMS/8; i++) begin
      ac_f[i] = ab_f[2*i] | ab_f[2*i+1];
      ac_i[i] = ab_f[2*i] ? ab_i[2*i] : ab_i[2*i+1];
    end
    for (int i = 0; i < NMS/16; i++) begin
      ad_f[i] = ac_f[2*i] | ac_f[2*i+1];
      ad_i[i] = ac_f[2*i] ? ac_i[2*i] : ac_i[2*i+1];
    end
    ae_f = ad_f[0] | ad_f[1];
    ae_i = ad_f[0] ? ad_i[0] : ad_i[1];

    ar_found = ae_f;
    ar_pick  = ae_i;
  end

  assign ar_valid_o = ar_found;
  assign ar_idx_o   = ar_pick;
  assign ar_addr_o  = addr_q[ar_pick];

`ifndef SYNTHESIS
  // I-AR-ALIGN：AXI AR 必须是 64 B 行地址。`addr_q` 由请求地址登记，调用方可能给
  //   8 B 粒度地址（PTW 的 PTE 读）；非块对齐 AR 会让整条 refill 按 `req[5:4]`
  //   位移（2026-12-09 boot：fixmap pmd 表项读回 0 ⇒ store page fault 15）。
  //   变异：把 `openpif_l2.sv` 的 `mshr_alloc_addr` 改回 `c_addr[b]` 即触发。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && ar_valid_o && (ar_addr_o[BLK_W-1:0] != '0))
      $error("openpif_l2_mshr: I-AR-ALIGN violated, AR addr 0x%0h not %0d B aligned",
             ar_addr_o, (1 << BLK_W));
  end
`endif

  // ---- 顺序状态更新 ------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      valid_q           <= '0;
      addr_q            <= '0;
      way_q             <= '0;
      age_q             <= '0;
      port_q            <= '0;
      id_q              <= '0;
      state_q           <= '0;
      beat_q            <= '0;
      mvalid_q          <= '0;
      mport_q           <= '0;
      mid_q             <= '0;
      is_wr_q           <= '0;
      fill_done_valid_o <= 1'b0;
      fill_done_idx_o   <= '0;
    end else begin
      fill_done_valid_o <= 1'b0;
      fill_done_idx_o   <= '0;

      // 1) 释放（mask 形式：两个 bank 同拍各自完成一笔 miss 响应时都要生效，
      //    旧实现只放行一个 idx，另一项会永久留在 DONE 态）
      for (int i = 0; i < L2_MSHR; i++) begin
        if (rel_mask_i[i]) begin
          valid_q[i]  <= 1'b0;
          state_q[i]  <= L2_MSHR_EMPTY;
          mvalid_q[i] <= 1'b0;
        end
      end

      // 2) 分配 / 合并（与释放同拍时以分配为准：被释放项可同拍复用）
      if (alloc_ok_o) begin
        if (alloc_merge_o) begin
          // 已有项：记录第二等待者；同址项状态不变
          mvalid_q[alloc_idx_o] <= 1'b1;
          mport_q[alloc_idx_o]  <= alloc_port_i;
          mid_q[alloc_idx_o]    <= alloc_id_i;
        end else begin
          valid_q[alloc_idx_o]  <= 1'b1;
          addr_q[alloc_idx_o]   <= alloc_addr_i;
          way_q[alloc_idx_o]    <= alloc_way_i;
          age_q[alloc_idx_o]    <= alloc_age_i;
          port_q[alloc_idx_o]   <= alloc_port_i;
          id_q[alloc_idx_o]     <= alloc_id_i;
          state_q[alloc_idx_o]  <= L2_MSHR_WAIT;
          beat_q[alloc_idx_o]   <= 2'd0;
          mvalid_q[alloc_idx_o] <= 1'b0;
          mport_q[alloc_idx_o]  <= 2'd0;
          mid_q[alloc_idx_o]    <= 4'd0;
          is_wr_q[alloc_idx_o]  <= alloc_is_wr_i;
        end
      end

      // 3) AR 握手 → DATA
      if (ar_valid_o && ar_ready_i) begin
        state_q[ar_idx_o] <= L2_MSHR_DATA;
        beat_q[ar_idx_o]  <= 2'd0;
      end

      // 4) 填充 beat
      if (beat_valid_i) begin
        if (beat_last_i) begin
          state_q[beat_idx_i]       <= L2_MSHR_DONE;
          fill_done_valid_o         <= 1'b1;
          fill_done_idx_o           <= beat_idx_i;
        end else begin
          beat_q[beat_idx_i] <= beat_q[beat_idx_i] + 2'd1;
        end
      end
    end
  end

endmodule
