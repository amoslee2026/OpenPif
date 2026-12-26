// tb_l2_wb_way.sv — I-L2-WBDONE-WAY 定向复现与回归（wb 完成必须按 way 放行 AR）
//
// 缺陷
//   `openpif_l2.sv` 的 `wb_done_valid` 清 `mshr_wb_pend` 只比 (bank,set)，不比 way。
//   同一 (bank,set) 上若还有**别的 way** 的写回在飞，前一笔 wb 完成就会提前放行
//   后一笔 miss 的 AR。只要 wb 引擎排在后者自己的阵列读之前被卡（队列里还有更早
//   的项在等 AW/W/B），它读到的就是被 refill 覆盖后的新行数据，于是**新行数据被
//   写到 victim 地址**（静默数据损坏）。
//
// 门槛最低的触发路径（本 TB 采用；不依赖竞态）
//   行级 CMO `clean`：脏行先入写回队列，但行**保留在 cache**（转 S）。所以
//     1) CMO clean L1_15（set S1 / way15 / 脏）   → 写回项 E1(bank0,S1,way15)
//     2) CMO clean S2L0 （set S2 / way0  / 脏）   → 写回项 E2(bank0,S2,way0)
//     3) set S1 的新 tag 读 miss Lx → victim = way0（最老且脏）→ 写回项
//        E3(bank0,S1,way0)，该 MSHR 的 AR 被 `mshr_wb_pend` 屏蔽
//   四元组 (bank,set) 在 E1 与 E3 上相同、way 不同 ⇒ 旧逻辑用 E1 的完成清掉了 E3
//   的 pend。
//
// 为什么一定能把 wb 引擎卡在 E3 的阵列读之前
//   TB 在总线上对 AW 设闸：先全关，等 E3 的 pend 置起后只放行 E1，E1 完成时
//   E2 仍被闸住 ⇒ wb 队列 FIFO 的 head 停在 E2 的 AW，E3 的阵列读不会发生。
//   此时（旧逻辑下）Lx 的 AR 已经发出、refill 已写 way0。放开闸后 E3 才去读
//   way0 —— 读到的必然是 Lx 的新行数据。全程确定性。
//
// 判定
//   * 旧逻辑：AR(Lx) 早于 E3 的 AW（`lx_ar_cyc < l0_aw_cyc`）且写回 L1_0 的数据
//     == line_data(LX) != D0 ⇒ FAIL（复现成立）。
//   * 按 way 放行：AR(Lx) 只能等到 E3 完成（晚于其 AW），写回 L1_0 的数据 == D0
//     ⇒ PASS。
//
// 观测点：总线事务 + 层级探针（`--public-flat-rw`；VCS 亦支持层级引用）。
// 只探 `mshr_wb_pend`/`mshr_way`/`mshr_addr`/`wb_done_valid`/`wb_done_bank`/
// `wb_done_set` —— 这些在修前/修后都存在，故本 TB 在两版 RTL 上都能编译。
//
// @spec-ref spec/design/microarch/l2_bus.md §6.2（写回队列）、§7（写回/CMO）
`timescale 1ns/1ps

module tb_l2_wb_way;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
  import openpif_bus_pkg::*;

  // ---- 地址：bank = PA[6]，set = PA[15:7]，tag = PA[39:16] ---------------------
  localparam logic [PA_W-1:0] S1_BASE = PA_W'(40'h0000_0000_0000_1000); // bank0，set=0x020
  localparam logic [PA_W-1:0] S2_BASE = PA_W'(40'h0000_0000_0000_1800); // bank0，set=0x030
  localparam logic [PA_W-1:0] LX_TAG  = PA_W'(40'h0000_0000_0000_0040); // Lx 的 tag（同 S1）

  function automatic logic [PA_W-1:0] s1_line(input int i);
    s1_line = S1_BASE | (PA_W'(i) << 16);
  endfunction

  logic [PA_W-1:0] L1_0;   // way0（最老，脏）
  logic [PA_W-1:0] L1_15;  // way15（最新，CMO 目标，脏）
  logic [PA_W-1:0] LX;     // 触发 miss 的新 tag（同 set S1）
  logic [PA_W-1:0] S2L0;   // S2 的 way0（脏，写回项 E2）

  // ---- 时钟 / 复位 -------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #0.5 clk = ~clk;
  int cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  // ---- DUT 端口 -----------------------------------------------------------------
  logic            l1d_req_valid, l1d_req_ready;
  logic [2:0]      l1d_req_op;
  logic [PA_W-1:0] l1d_req_addr;
  logic [255:0]    l1d_req_wdata;
  logic [31:0]     l1d_req_wstrb;
  logic [3:0]      l1d_req_id;
  logic            l1d_rsp_valid, l1d_rsp_ready;
  logic [511:0]    l1d_rsp_rdata;
  logic            l1d_rsp_err, l1d_rsp_excl;
  logic [3:0]      l1d_rsp_id;

  logic            l1i_req_valid, l1i_req_ready;
  logic [PA_W-1:6] l1i_req_addr;
  logic [2:0]      l1i_req_id;
  logic            l1i_rsp_valid, l1i_rsp_ready;
  logic [511:0]    l1i_rsp_rdata;
  logic            l1i_rsp_err;
  logic [2:0]      l1i_rsp_id;

  logic            ciu_req_valid, ciu_req_ready;
  logic [1:0]      ciu_req_op;
  logic [1:0]      ciu_req_subop;
  logic [PA_W-1:0] ciu_req_addr;
  logic            ciu_req_wr;
  logic [255:0]    ciu_req_wdata;
  logic [31:0]     ciu_req_wstrb;
  logic            ciu_rsp_valid, ciu_rsp_ready;
  logic [1:0]      ciu_rsp_state;
  logic            ciu_rsp_hit;
  logic [511:0]    ciu_rsp_data;

  logic            init_done, bypass;
  logic            evt_hit, evt_miss, evt_conflict, evt_mshr_full, evt_refill;
  logic            evt_wb_err, evt_wb_dirty, evt_ecc_corr, evt_ecc_uncorr;
  logic            evt_pf_issue, evt_pf_useful;

  logic            bus_rd_valid, bus_rd_ready;
  logic [PA_W-1:0] bus_rd_addr;
  logic [BUS_ID_W-1:0] bus_rd_id;
  logic [7:0]      bus_rd_len;
  logic [1:0]      bus_rd_burst;
  logic [3:0]      bus_rd_snoop;
  logic            bus_rd_lock;
  logic            bus_wr_valid, bus_wr_ready;
  logic [PA_W-1:0] bus_wr_addr;
  logic [BUS_ID_W-1:0] bus_wr_id;
  logic [7:0]      bus_wr_len;
  logic [3:0]      bus_wr_snoop;
  logic            bus_wr_lock;
  logic            bus_w_valid, bus_w_ready;
  logic [127:0]    bus_w_data;
  logic [15:0]     bus_w_strb;
  logic            bus_w_last;
  logic            bus_r_valid, bus_r_ready;
  logic [127:0]    bus_r_data;
  logic [3:0]      bus_r_resp;
  logic            bus_r_last;
  logic [BUS_ID_W-1:0] bus_r_id;
  logic            bus_b_valid, bus_b_ready;
  logic [1:0]      bus_b_resp;
  logic [BUS_ID_W-1:0] bus_b_id;

  logic            cmo_valid, cmo_ready;
  logic [1:0]      cmo_op;
  logic [PA_W-1:0] cmo_addr;
  logic            cmo_done;
  logic            sync_ack, bus_sync_req;

  openpif_l2 u_dut (
      .clk_i(clk), .rst_n_i(rst_n), .init_disable_i(1'b0),
      .l1d_req_valid_i(l1d_req_valid), .l1d_req_ready_o(l1d_req_ready),
      .l1d_req_op_i(l1d_req_op), .l1d_req_addr_i(l1d_req_addr),
      .l1d_req_wdata_i(l1d_req_wdata), .l1d_req_wstrb_i(l1d_req_wstrb),
      .l1d_req_id_i(l1d_req_id), .l1d_req_lock_i(1'b0),
      .l1d_rsp_valid_o(l1d_rsp_valid), .l1d_rsp_ready_i(l1d_rsp_ready),
      .l1d_rsp_rdata_o(l1d_rsp_rdata), .l1d_rsp_err_o(l1d_rsp_err),
      .l1d_rsp_excl_o(l1d_rsp_excl), .l1d_rsp_id_o(l1d_rsp_id),
      .l1i_req_valid_i(l1i_req_valid), .l1i_req_ready_o(l1i_req_ready),
      .l1i_req_addr_i(l1i_req_addr), .l1i_req_id_i(l1i_req_id),
      .l1i_rsp_valid_o(l1i_rsp_valid), .l1i_rsp_ready_i(l1i_rsp_ready),
      .l1i_rsp_rdata_o(l1i_rsp_rdata), .l1i_rsp_err_o(l1i_rsp_err),
      .l1i_rsp_id_o(l1i_rsp_id),
      .ciu_req_valid_i(ciu_req_valid), .ciu_req_ready_o(ciu_req_ready),
      .ciu_req_op_i(ciu_req_op), .ciu_req_subop_i(ciu_req_subop),
      .ciu_req_addr_i(ciu_req_addr), .ciu_req_wr_i(ciu_req_wr),
      .ciu_req_wdata_i(ciu_req_wdata), .ciu_req_wstrb_i(ciu_req_wstrb),
      .ciu_rsp_valid_o(ciu_rsp_valid), .ciu_rsp_ready_i(ciu_rsp_ready),
      .ciu_rsp_state_o(ciu_rsp_state), .ciu_rsp_hit_o(ciu_rsp_hit),
      .ciu_rsp_data_o(ciu_rsp_data),
      .pf_en_i(1'b0),
      .bus_rd_valid_o(bus_rd_valid), .bus_rd_ready_i(bus_rd_ready),
      .bus_rd_addr_o(bus_rd_addr), .bus_rd_id_o(bus_rd_id),
      .bus_rd_len_o(bus_rd_len), .bus_rd_burst_o(bus_rd_burst),
      .bus_rd_snoop_o(bus_rd_snoop), .bus_rd_lock_o(bus_rd_lock),
      .bus_wr_valid_o(bus_wr_valid), .bus_wr_ready_i(bus_wr_ready),
      .bus_wr_addr_o(bus_wr_addr), .bus_wr_id_o(bus_wr_id),
      .bus_wr_len_o(bus_wr_len), .bus_wr_snoop_o(bus_wr_snoop),
      .bus_wr_lock_o(bus_wr_lock),
      .bus_w_valid_o(bus_w_valid), .bus_w_ready_i(bus_w_ready),
      .bus_w_data_o(bus_w_data), .bus_w_strb_o(bus_w_strb),
      .bus_w_last_o(bus_w_last),
      .bus_r_valid_i(bus_r_valid), .bus_r_ready_o(bus_r_ready),
      .bus_r_data_i(bus_r_data), .bus_r_resp_i(bus_r_resp),
      .bus_r_last_i(bus_r_last), .bus_r_id_i(bus_r_id),
      .bus_b_valid_i(bus_b_valid), .bus_b_ready_o(bus_b_ready),
      .bus_b_resp_i(bus_b_resp), .bus_b_id_i(bus_b_id),
      .cmo_valid_o(cmo_valid), .cmo_ready_i(cmo_ready),
      .cmo_op_o(cmo_op), .cmo_addr_o(cmo_addr), .cmo_done_i(cmo_done),
      .sync_req_i(1'b0), .sync_ack_o(sync_ack),
      .bus_sync_req_o(bus_sync_req), .bus_sync_ack_i(1'b0),
      .init_done_o(init_done), .bypass_o(bypass),
      .evt_hit_o(evt_hit), .evt_miss_o(evt_miss),
      .evt_bank_conflict_o(evt_conflict), .evt_mshr_full_o(evt_mshr_full),
      .evt_refill_o(evt_refill), .evt_wb_err_o(evt_wb_err),
      .evt_wb_dirty_o(evt_wb_dirty), .evt_ecc_corr_o(evt_ecc_corr),
      .evt_ecc_uncorr_o(evt_ecc_uncorr), .evt_pf_issue_o(evt_pf_issue),
      .evt_pf_useful_o(evt_pf_useful)
  );

  // ---- 数据模型（与总线应答一致）------------------------------------------------
  function automatic logic [127:0] beat_data(input logic [PA_W-1:0] a, input int b);
    beat_data = {a[PA_W-1:6], 2'b00, 2'(b), 64'h0123_4567_89AB_CDEF};
  endfunction
  function automatic logic [511:0] line_data(input logic [PA_W-1:0] a);
    line_data = {beat_data(a, 3), beat_data(a, 2), beat_data(a, 1), beat_data(a, 0)};
  endfunction
  function automatic logic [255:0] wr_pat(input int i);
    for (int k = 0; k < 32; k++) wr_pat[k*8 +: 8] = 8'(8'hA0 + 8'(i) + 8'(k));
  endfunction
  // 写 miss / 写命中合并后的整行（低 32 B 被 wdata 覆盖）
  function automatic logic [511:0] merged_line(input logic [PA_W-1:0] a, input logic [255:0] wd);
    merged_line       = line_data(a);
    merged_line[255:0] = wd;
  endfunction

  // ---- 总线应答（手写；AW 可按地址设闸）----------------------------------------
  // aw_mode: 0=全部不放行 1=只放行 L1_15（E1） 2=全部放行
  int aw_mode = 0;

  function automatic bit aw_allow(input logic [PA_W-1:0] a);
    aw_allow = (aw_mode == 2) || ((aw_mode == 1) && (a == L1_15));
  endfunction

  // AR/R：一次一笔突发，4 beat
  localparam int RDLAT = 2;
  logic            r_busy, r_start_q;
  int              r_wait_q;
  logic [BUS_ID_W-1:0] r_id_q;
  logic [PA_W-1:0] r_addr_q;
  logic [1:0]      r_beat_q;

  assign bus_rd_ready = !r_busy && !r_start_q;
  assign bus_r_valid  = r_busy;
  assign bus_r_id     = r_id_q;
  assign bus_r_data   = beat_data(r_addr_q, int'(r_beat_q));
  assign bus_r_last   = (r_beat_q == 2'd3);
  assign bus_r_resp   = 4'd0;

  // AW/W/B（同一时刻一笔在飞）
  logic            aw_busy;
  logic [BUS_ID_W-1:0] aw_id_q;
  logic [PA_W-1:0] aw_addr_q;
  logic [1:0]      aw_beat_q;
  logic [511:0]    w_acc_q;
  logic            b_valid_q;
  logic [BUS_ID_W-1:0] b_id_q;

  assign bus_wr_ready = !aw_busy && aw_allow(bus_wr_addr);
  assign bus_w_ready  = aw_busy;
  assign bus_b_valid  = b_valid_q;
  assign bus_b_id     = b_id_q;
  assign bus_b_resp   = 2'd0;

  // ---- 写回日志（完整地址 + 数据）----------------------------------------------
  localparam int WLOG_N = 16;
  logic [PA_W-1:0] wlog_addr [0:WLOG_N-1];
  logic [511:0]    wlog_data [0:WLOG_N-1];
  int              wlog_n = 0;

  // 已受理的 AW（按序）—— wb_done 时据此判断完成项属于哪一路
  localparam int AWQ_N = 16;
  logic [PA_W-1:0] awq_addr [0:AWQ_N-1];
  int              awq_head = 0, awq_tail = 0;

  function automatic int way_of_line(input logic [PA_W-1:0] a);
    way_of_line = -1;
    if (a == S2L0) way_of_line = 0;
    else for (int i = 0; i < L2_WAYS; i++) if (a == s1_line(i)) way_of_line = i;
  endfunction

  // ---- 观测 -------------------------------------------------------------------
  logic lx_ar_seen;
  int   lx_ar_cyc;
  logic l0_aw_seen;
  int   l0_aw_cyc;
  int   hazard_cnt;          // 跨 way 完成事件（本场景应出现 1 次）
  int   max_same_set_pend;   // 同 (bank,set) 并发 pend 最大值（应恒为 1）
  int   pend_seen_cnt;       // 该 miss 的 pend 置起次数
  logic wb_dirty_seen;       // evt_wb_dirty 是脉冲：粘住它
  always_ff @(posedge clk) if (rst_n && evt_wb_dirty) wb_dirty_seen <= 1'b1;

  // ---- 调试探针（复现/定位用；不影响判定）-------------------------------------
  always @(posedge clk) begin
    if (rst_n && u_dut.mshr_alloc && u_dut.mshr_alloc_ok)
      $display("[dbg] @%0d alloc idx=%0d addr=%h way=%0d vic_dirty=%0b merge=%0b",
               cyc, u_dut.mshr_alloc_idx, u_dut.mshr_alloc_addr,
               u_dut.mshr_alloc_way, u_dut.victim_dirty[u_dut.alloc_bank],
               u_dut.mshr_alloc_merge);
    if (rst_n && u_dut.wb_push)
      $display("[dbg] @%0d wb_push bank=%0b set=%0h way=%0d addr=%h src=%0d rdy=%0b",
               cyc, u_dut.wb_push_bank, u_dut.wb_push_set, u_dut.wb_push_way,
               u_dut.wb_push_addr, u_dut.wb_push_src, u_dut.wb_push_ready);
    if (rst_n && u_dut.wb_done_valid)
      $display("[dbg] @%0d wb_done bank=%0b set=%0h", cyc,
               u_dut.wb_done_bank, u_dut.wb_done_set);
    if (rst_n && bus_rd_valid && bus_rd_ready)
      $display("[dbg] @%0d AR id=%0h addr=%h", cyc, bus_rd_id, bus_rd_addr);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_busy     <= 1'b0;
      r_start_q  <= 1'b0;
      r_wait_q   <= 0;
      aw_busy    <= 1'b0;
      b_valid_q  <= 1'b0;
      lx_ar_seen <= 1'b0;
      lx_ar_cyc  <= 0;
      l0_aw_seen <= 1'b0;
      l0_aw_cyc  <= 0;
      hazard_cnt <= 0;
      max_same_set_pend <= 0;
      pend_seen_cnt     <= 0;
      w_acc_q    <= '0;
      for (int i = 0; i < WLOG_N; i++) begin
        wlog_addr[i] <= '0;
        wlog_data[i] <= '0;
      end
    end else begin
      // ---- AR 受理 ----
      if (bus_rd_valid && bus_rd_ready) begin
        r_id_q    <= bus_rd_id;
        r_addr_q  <= bus_rd_addr;
        r_beat_q  <= 2'd0;
        r_wait_q  <= 0;
        r_start_q <= 1'b1;
        if (!lx_ar_seen && (bus_rd_addr == LX)) begin
          lx_ar_seen <= 1'b1;
          lx_ar_cyc  <= cyc;
        end
      end
      if (r_start_q) begin
        if (r_wait_q >= RDLAT) begin
          r_start_q <= 1'b0;
          r_busy    <= 1'b1;
        end else begin
          r_wait_q <= r_wait_q + 1;
        end
      end else if (r_busy && bus_r_ready) begin
        if (r_beat_q == 2'd3) r_busy <= 1'b0;
        else                  r_beat_q <= r_beat_q + 2'd1;
      end

      // ---- AW 受理 ----
      if (bus_wr_valid && bus_wr_ready) begin
        aw_busy   <= 1'b1;
        aw_id_q   <= bus_wr_id;
        aw_addr_q <= bus_wr_addr;
        aw_beat_q <= 2'd0;
        awq_addr[awq_tail % AWQ_N] <= bus_wr_addr;
        awq_tail  <= awq_tail + 1;
        if (!l0_aw_seen && (bus_wr_addr == L1_0)) begin
          l0_aw_seen <= 1'b1;
          l0_aw_cyc  <= cyc;
        end
      end

      // ---- W beat ----
      if (bus_w_valid && bus_w_ready && aw_busy) begin
        w_acc_q[aw_beat_q*128 +: 128] <= bus_w_data;
        if (aw_beat_q == 2'd3) begin
          if (wlog_n < WLOG_N) begin
            wlog_addr[wlog_n] <= aw_addr_q;
            wlog_data[wlog_n] <= {bus_w_data, w_acc_q[383:0]};
            wlog_n <= wlog_n + 1;
          end
          aw_busy   <= 1'b0;
          b_valid_q <= 1'b1;
          b_id_q    <= aw_id_q;
        end else begin
          aw_beat_q <= aw_beat_q + 2'd1;
        end
      end
      if (b_valid_q && bus_b_ready) b_valid_q <= 1'b0;

      // ---- 跨 way 完成事件 / 同 (bank,set) 并发 pend 观测 ----
      if (u_dut.wb_done_valid) begin
        automatic int done_way;
        done_way = way_of_line(awq_addr[awq_head % AWQ_N]);
        if (awq_head != awq_tail) awq_head <= awq_head + 1;
        for (int i = 0; i < L2_MSHR; i++) begin
          if (u_dut.mshr_wb_pend[i] &&
              (u_dut.mshr_addr[i][BLK_W] == u_dut.wb_done_bank) &&
              (u_dut.mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1] == u_dut.wb_done_set) &&
              (int'(u_dut.mshr_way[i]) != done_way)) begin
            hazard_cnt <= hazard_cnt + 1;
            $display("[tb] @%0d cross-way wb done: done(bank=%0b,set=%0h,way=%0d) vs mshr[%0d](set=%0h,way=%0d) addr=%h",
                     cyc, u_dut.wb_done_bank, u_dut.wb_done_set, done_way,
                     i, u_dut.mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1],
                     u_dut.mshr_way[i], u_dut.mshr_addr[i]);
          end
        end
      end
      if (u_dut.mshr_wb_pend[0] || u_dut.mshr_wb_pend[1] || u_dut.mshr_wb_pend[2] ||
          u_dut.mshr_wb_pend[3] || u_dut.mshr_wb_pend[4] || u_dut.mshr_wb_pend[5] ||
          u_dut.mshr_wb_pend[6] || u_dut.mshr_wb_pend[7] || u_dut.mshr_wb_pend[8] ||
          u_dut.mshr_wb_pend[9] || u_dut.mshr_wb_pend[10] || u_dut.mshr_wb_pend[11] ||
          u_dut.mshr_wb_pend[12] || u_dut.mshr_wb_pend[13] || u_dut.mshr_wb_pend[14] ||
          u_dut.mshr_wb_pend[15] || u_dut.mshr_wb_pend[16] || u_dut.mshr_wb_pend[17] ||
          u_dut.mshr_wb_pend[18] || u_dut.mshr_wb_pend[19] || u_dut.mshr_wb_pend[20] ||
          u_dut.mshr_wb_pend[21] || u_dut.mshr_wb_pend[22] || u_dut.mshr_wb_pend[23] ||
          u_dut.mshr_wb_pend[24] || u_dut.mshr_wb_pend[25] || u_dut.mshr_wb_pend[26] ||
          u_dut.mshr_wb_pend[27] || u_dut.mshr_wb_pend[28] || u_dut.mshr_wb_pend[29] ||
          u_dut.mshr_wb_pend[30] || u_dut.mshr_wb_pend[31]) begin
        pend_seen_cnt <= pend_seen_cnt + 1;
      end
      begin
        automatic int pend_max;
        for (int b = 0; b < 2; b++) begin
          for (int i = 0; i < L2_MSHR; i++) begin
            pend_max = 0;
            if (u_dut.mshr_wb_pend[i] && (u_dut.mshr_addr[i][BLK_W] == b[0])) begin
              for (int j = 0; j < L2_MSHR; j++) begin
                if (u_dut.mshr_wb_pend[j] &&
                    (u_dut.mshr_addr[j][BLK_W] == b[0]) &&
                    (u_dut.mshr_addr[j][BLK_W+L2_SET_W-1:BLK_W+1] ==
                     u_dut.mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1])) begin
                  pend_max = pend_max + 1;
                end
              end
            end
            if (pend_max > max_same_set_pend) max_same_set_pend <= pend_max;
          end
        end
      end
    end
  end

  // ---- L1D 响应队列 -------------------------------------------------------------
  logic [511:0] rq_data[$];
  logic [3:0]   rq_id[$];
  logic         rq_err[$];
  always @(posedge clk) begin
    if (rst_n && l1d_rsp_valid && l1d_rsp_ready) begin
      rq_data.push_back(l1d_rsp_rdata);
      rq_id.push_back(l1d_rsp_id);
      rq_err.push_back(l1d_rsp_err);
    end
  end

  int pass = 0;
  int fail = 0;
  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  task automatic l1d_send(input logic [2:0] op, input logic [PA_W-1:0] addr,
                          input logic [255:0] wd, input logic [31:0] ws,
                          input logic [3:0] id);
    int guard;
    @(negedge clk);
    l1d_req_valid = 1'b1;
    l1d_req_op    = op;
    l1d_req_addr  = addr;
    l1d_req_wdata = wd;
    l1d_req_wstrb = ws;
    l1d_req_id    = id;
    #0.05;
    guard = 0;
    while (!l1d_req_ready && guard < 200000) begin
      @(negedge clk);
      guard++;
    end
    if (guard >= 200000) chk(1'b0, $sformatf("request never accepted (op=%0d addr=%h)", op, addr));
    @(posedge clk);
    #0.05;
    l1d_req_valid = 1'b0;
  endtask

  task automatic pop_rsp(input logic [3:0] id, input logic [511:0] expd, input string tag);
    bit found;
    int n, i;
    found = 1'b0;
    for (n = 0; (n < 200000) && !found; n++) begin
      for (i = 0; i < rq_id.size(); i++) begin
        if (!found && (rq_id[i] === id)) begin
          chk(rq_data[i] === expd, $sformatf("%s: data", tag));
          chk(!rq_err[i], $sformatf("%s: no error", tag));
          rq_id.delete(i);
          rq_data.delete(i);
          rq_err.delete(i);
          found = 1'b1;
        end
      end
      if (!found) begin
        @(posedge clk);
        #0.05;
      end
    end
    chk(found, $sformatf("%s: response id=%0h", tag, id));
  endtask

  task automatic ciu_clean(input logic [PA_W-1:0] addr);
    int guard;
    @(negedge clk);
    ciu_req_valid = 1'b1;
    ciu_req_op    = 2'(L2_CIU_SELF_CMO);
    ciu_req_subop = 2'd0;                 // clean：脏行先写回，行转 S（保留）
    ciu_req_addr  = addr;
    ciu_req_wr    = 1'b0;
    ciu_req_wdata = '0;
    ciu_req_wstrb = '0;
    #0.05;
    guard = 0;
    while (!ciu_req_ready && guard < 200000) begin
      @(negedge clk);
      guard++;
    end
    if (guard >= 200000) chk(1'b0, $sformatf("CMO never accepted (addr=%h)", addr));
    @(posedge clk);
    #0.05;
    ciu_req_valid = 1'b0;
    guard = 0;
    while (!ciu_rsp_valid && guard < 200000) begin
      @(posedge clk);
      guard++;
    end
    if (guard >= 200000) chk(1'b0, $sformatf("CMO no response (addr=%h)", addr));
    chk(ciu_rsp_hit === 1'b1, $sformatf("CMO clean hit (addr=%h)", addr));
    #0.05;
  endtask

  function automatic bit wlog_get(input logic [PA_W-1:0] a, output logic [511:0] d);
    bit found;
    found = 1'b0;
    d = '0;
    for (int i = 0; i < wlog_n; i++) begin
      if (wlog_addr[i] == a) begin
        d = wlog_data[i];
        found = 1'b1;
      end
    end
    wlog_get = found;
  endfunction

  logic [511:0] D0, D15, D2, wr_d;
  logic [255:0] wd0, wd15, wd2;
  int   n;
  bit   early_lx_ar;

  initial begin
    l1d_req_valid = 1'b0; l1d_req_op = '0; l1d_req_addr = '0;
    l1d_req_wdata = '0; l1d_req_wstrb = '0; l1d_req_id = '0;
    l1d_rsp_ready = 1'b1;
    l1i_req_valid = 1'b0; l1i_req_addr = '0; l1i_req_id = '0; l1i_rsp_ready = 1'b1;
    ciu_req_valid = 1'b0; ciu_req_op = '0; ciu_req_subop = '0; ciu_req_addr = '0;
    ciu_req_wr = 1'b0; ciu_req_wdata = '0; ciu_req_wstrb = '0; ciu_rsp_ready = 1'b1;
    cmo_ready = 1'b0; cmo_done = 1'b0;

    L1_0  = s1_line(0);
    L1_15 = s1_line(15);
    LX    = S1_BASE | (LX_TAG << 16);
    S2L0  = S2_BASE;

    repeat (5) @(negedge clk);
    rst_n = 1'b1;

    // ---- 等 INIT 完成（整表置 I）----
    n = 0;
    while (!init_done && n < 200000) begin
      @(negedge clk);
      n++;
    end
    chk(init_done === 1'b1, "init_done");

    // ---- 1. 预填 set S1 的 16 路（way i ← L1_i，age 递增）----
    for (int i = 0; i < L2_WAYS; i++) begin
      if (i == 0) begin
        wd0 = wr_pat(1);
        l1d_send(L2_OP_WR, L1_0, wd0, 32'hFFFF_FFFF, 4'h2);
        pop_rsp(4'h2, merged_line(L1_0, wd0), "preload way0 (write miss)");
      end else if (i == 15) begin
        wd15 = wr_pat(2);
        l1d_send(L2_OP_WR, L1_15, wd15, 32'hFFFF_FFFF, 4'h2);
        pop_rsp(4'h2, merged_line(L1_15, wd15), "preload way15 (write miss)");
      end else begin
        l1d_send(L2_OP_RD, s1_line(i), '0, '0, 4'h1);
        pop_rsp(4'h1, line_data(s1_line(i)), $sformatf("preload way%0d", i));
      end
    end
    D0  = merged_line(L1_0, wd0);
    D15 = merged_line(L1_15, wd15);
    repeat (10) @(negedge clk);
    chk(wlog_n == 0, "no writeback during preload");

    // ---- 2. 预填 S2 的 way0（脏），作为 E2（排在 E1 之后、E3 之前）----
    wd2 = wr_pat(3);
    l1d_send(L2_OP_WR, S2L0, wd2, 32'hFFFF_FFFF, 4'h2);
    pop_rsp(4'h2, merged_line(S2L0, wd2), "preload S2 way0");
    D2 = merged_line(S2L0, wd2);
    repeat (10) @(negedge clk);
    chk(wlog_n == 0, "no writeback before CMO");

    // ---- 3. 关 AW 闸（E1 也先卡住），发两笔行级 CMO clean ----
    aw_mode = 0;
    ciu_clean(L1_15);
    ciu_clean(S2L0);

    // ---- 4. 发起 set S1 新 tag 的读 miss（victim 应为 way0 脏行）----
    l1d_send(L2_OP_RD, LX, '0, '0, 4'h3);

    // 等该 miss 的 wb_pend 置起（最多 4000 拍）
    n = 0;
    while (!(u_dut.mshr_wb_pend[0] || u_dut.mshr_wb_pend[1] || u_dut.mshr_wb_pend[2] ||
             u_dut.mshr_wb_pend[3] || u_dut.mshr_wb_pend[4] || u_dut.mshr_wb_pend[5] ||
             u_dut.mshr_wb_pend[6] || u_dut.mshr_wb_pend[7] || u_dut.mshr_wb_pend[8] ||
             u_dut.mshr_wb_pend[9] || u_dut.mshr_wb_pend[10] || u_dut.mshr_wb_pend[11] ||
             u_dut.mshr_wb_pend[12] || u_dut.mshr_wb_pend[13] || u_dut.mshr_wb_pend[14] ||
             u_dut.mshr_wb_pend[15] || u_dut.mshr_wb_pend[16] || u_dut.mshr_wb_pend[17] ||
             u_dut.mshr_wb_pend[18] || u_dut.mshr_wb_pend[19] || u_dut.mshr_wb_pend[20] ||
             u_dut.mshr_wb_pend[21] || u_dut.mshr_wb_pend[22] || u_dut.mshr_wb_pend[23] ||
             u_dut.mshr_wb_pend[24] || u_dut.mshr_wb_pend[25] || u_dut.mshr_wb_pend[26] ||
             u_dut.mshr_wb_pend[27] || u_dut.mshr_wb_pend[28] || u_dut.mshr_wb_pend[29] ||
             u_dut.mshr_wb_pend[30] || u_dut.mshr_wb_pend[31]) && n < 4000) begin
      @(posedge clk);
      n++;
    end
    chk(n < 4000, "miss allocated with dirty victim (wb_pend set)");

    // ---- 5. 只放行 E1（L1_15 的写回），E2/E3 继续被闸住 ----
    aw_mode = 1;
    n = 0;
    while (!wb_dirty_seen && n < 4000) begin
      @(posedge clk);
      n++;
    end
    chk(n < 4000, "E1 writeback completed");

    // ---- 6. 判定：E1 完成后 Lx 的 AR 是否被提前放行 ----
    early_lx_ar = 1'b0;
    for (n = 0; n < 400; n++) begin
      @(posedge clk);
      if (lx_ar_seen) begin
        early_lx_ar = 1'b1;
        break;
      end
    end
    if (early_lx_ar) begin
      chk(1'b0, "PREMATURE AR: Lx 的 AR 在它自己的 victim 写回(E3)之前被放行");
      // 让 refill 先落地，再把闸放开（制造出旧逻辑下的真实数据损坏）
      n = 0;
      while (!u_dut.fill_line_done && n < 4000) begin
        @(posedge clk);
        n++;
      end
      repeat (5) @(posedge clk);
    end else begin
      chk(1'b1, "no premature AR before victim writeback (way-precise release)");
    end
    aw_mode = 2;

    // ---- 7. 等 Lx 的响应，并等写回排空 ----
    pop_rsp(4'h3, line_data(LX), "Lx refill response");
    repeat (200) @(negedge clk);

    // ---- 8. 数据完整性：victim 地址必须写回它自己的旧数据 ----
    chk(wlog_get(L1_15, wr_d) && (wr_d === D15), "writeback of L1_15 keeps its own data");
    chk(wlog_get(S2L0,  wr_d) && (wr_d === D2),  "writeback of S2 way0 keeps its own data");
    if (!wlog_get(L1_0, wr_d)) begin
      chk(1'b0, "no writeback seen for L1_0 (victim of the miss)");
    end else begin
      chk(wr_d === D0, $sformatf("writeback of L1_0 (victim) keeps its own data: got %h exp %h",
                                 wr_d[63:0], D0[63:0]));
    end
    chk(lx_ar_seen, "Lx AR eventually issued");
    if (lx_ar_seen && l0_aw_seen) begin
      chk(lx_ar_cyc > l0_aw_cyc,
          $sformatf("AR(Lx) after victim writeback AW (ar@%0d aw@%0d)", lx_ar_cyc, l0_aw_cyc));
    end
    chk(max_same_set_pend <= 1, "at most one wb_pend per (bank,set)");
    chk(wb_dirty_seen, "wb dirty event seen");

    $display("---- tb_l2_wb_way: wlog=%0d hazard=%0d early_ar=%0b",
             wlog_n, hazard_cnt, early_lx_ar);
    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
