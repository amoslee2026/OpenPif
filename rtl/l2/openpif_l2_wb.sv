// openpif_l2_wb.sv — 写回队列（4 项）与 4 拍 ACE 写回引擎（`l2_bus.md` §6.2 §7）
//
// 职责
//   1) 4 项写回队列（`MSHR_WB=4`，对应写类 `00_xx` 的 4 个槽，满则停 `WB_ALLOC`）；
//   2) 每项执行：数据阵列整行读（经 `rd_req_*` 握手）→ AW（`AWID={2'b00,slot}`、
//      `AWLEN=3`、`WriteBack`）→ 4 × 128 bit W（`WSTRB` 全 1）→ 等 B；
//   3) `done_*` 脉冲通知 L2「该 (bank,set,way) 的 victim 已腾空且数据已读走」，用于
//      放行**同一路** fill 的 AR。必须带 way（I-L2-WBDONE-WAY）：同一 (bank,set) 上
//      可能同时挂着两个不同 way 的脏行写回（行级 CMO clean 保留行 + 新 miss 的脏
//      victim），只按 bank/set 匹配会让前一笔的完成提前放行后一笔的 AR，后者的
//      refill 就会在它的写回读之前覆盖该 way ⇒ 新行数据被写到 victim 地址；
//   4) `B` 响应错误只置 `wb_err_o`（`l2_bus.md` §10：写错误忽略、计 PMU）。
//
// 关键不变量
//   I-1 队列按 FIFO 出队，同一时刻只有一个写回在飞（写回带宽不是瓶颈）。
//   I-2 `w_valid_o` 在 `w_ready_i` 前保持，`w_last_o` 在第 4 拍置位。
//   I-3 写回不改变阵列内容：victim 的 tag/state 由其拥有者（fill / CMO）更新。
//   I-4 `done_way_o` 与 `done_bank_o`/`done_set_o` 同源（同一个出队项的读路号），
//       三者只在完成拍脉冲有效；AR 的放行判据是三者的联合匹配。
//
// @spec-ref spec/design/microarch/l2_bus.md §6.2（写回队列）、§7（脏行写回 AWID/Evict）
module openpif_l2_wb
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
  import openpif_bus_pkg::*;
(
    input  logic                             clk_i,
    input  logic                             rst_n_i,
    // ---- 入队 -------------------------------------------------------------
    input  logic                             wb_valid_i,
    output logic                             wb_ready_o,
    input  logic [PA_W-1:0]                  wb_addr_i,
    input  logic [L2_LSET_W-1:0]             wb_set_i,
    input  logic [L2_WAY_W-1:0]              wb_way_i,
    input  logic                             wb_bank_i,
    input  logic [1:0]                       wb_src_i,   // 0=evict 1=cmo
    // ---- 数据阵列读（整行）------------------------------------------------
    output logic                             rd_req_valid_o,
    input  logic                             rd_req_ready_i,
    output logic [L2_LSET_W-1:0]             rd_req_set_o,
    output logic [L2_WAY_W-1:0]              rd_req_way_o,
    output logic                             rd_req_bank_o,
    input  logic                             rd_data_valid_i,
    input  logic [511:0]                     rd_data_i,
    // ---- 总线写 -----------------------------------------------------------
    output logic                             wr_valid_o,
    input  logic                             wr_ready_i,
    output logic [PA_W-1:0]                  wr_addr_o,
    output logic [3:0]                       wr_id_o,
    output logic [7:0]                       wr_len_o,
    output logic [3:0]                       wr_snoop_o,
    output logic                             w_valid_o,
    input  logic                             w_ready_i,
    output logic [127:0]                     w_data_o,
    output logic [15:0]                      w_strb_o,
    output logic                             w_last_o,
    input  logic                             b_valid_i,
    output logic                             b_ready_o,
    input  logic [1:0]                       b_resp_i,
    input  logic [3:0]                       b_id_i,
    // ---- 事件 / 状态 ------------------------------------------------------
    output logic                             wb_err_o,
    output logic                             busy_o,
    output logic                             evt_wb_dirty_o,
    output logic                             done_valid_o,
    output logic                             done_bank_o,
    output logic [L2_LSET_W-1:0]             done_set_o,
    output logic [L2_WAY_W-1:0]              done_way_o
);


  localparam int QN   = MSHR_WB;         // 4
  localparam int QW   = $clog2(QN);
  localparam int CNT_W = 2;

  typedef enum logic [2:0] {
    WB_IDLE = 3'd0,
    WB_RD   = 3'd1,
    WB_WAIT = 3'd2,
    WB_AW   = 3'd3,
    WB_W    = 3'd4,
    WB_B    = 3'd5
  } wb_state_e;

  wb_state_e            st_q;
  logic [QW-1:0]        head_q;
  logic [QW-1:0]        tail_q;
  // I-594：队列深度精确计数（push +1 / B 完成 -1）。ready_q 的归纳式
  //   （!ent_valid[tailp1] ∥ fold）在「scan 让位窗口快速连推 + head 在飞」的
  //   形态下会把 tail 包回到 head 的在飞槽上（实测 m3_cmo：push 覆盖了
  //   WB_WAIT 中 head 项的 ent_bank ⇒ 读数据冒名顶替 ⇒ WB_WAIT 永挂）。
  //   计数闸是第二道防线：cnt==QN（满）时一律不再受理 push，绝不覆写有效项。
  logic [CNT_W:0]       cnt_q;   // 0..QN（3 bit 容纳「满」= QN）
  logic [QN-1:0]        ent_valid_q;
  logic [QN-1:0][PA_W-1:0]     ent_addr_q;
  logic [QN-1:0][L2_LSET_W-1:0] ent_set_q;
  logic [QN-1:0][L2_WAY_W-1:0] ent_way_q;
  logic [QN-1:0]        ent_bank_q;
  logic [QN-1:0][1:0]   ent_src_q;
  logic [511:0]         line_q;
  logic [1:0]           beat_q;

  assign busy_o = (st_q != WB_IDLE);
  // ---------------------------------------------------------------------------
  // I-213（时序）：`wb_ready_o` 改**寄存不变量**，摘掉 32:1 动态读出锥。
  //   基线：`!ent_valid_q[tail_q]` 是 32:1 动态读，经 l2 顶层的分配使能
  //   `(!victim_dirty || wb_push_ready)` 串进 `u_mshr/addr_q` 的 D 端选择锥
  //   （bpu 组外 l2 块 flat 最差端点 0.4167，28 lv，slack −0.0861）。
  //   改法：`ready_q(τ+1) = !ent_valid(τ+1)[tail(τ+1)]` 的**寄存不变量**——
  //     * tailp1_q(τ+1) = tail(τ) + push(τ)（push = wb_valid && ready_q）；
  //     * 读 `ent_valid_q[tailp1_q]`（地址 = 寄存器，3 级，终点是本 flop）；
  //     * **done 折叠**：完成拍（WB_B 握手，`wb_b_fire`）清 `ent_valid_q[head_q]`；
  //       当 `head_q(τ) == tail_q(τ)+push(τ)`（在飞项恰为本尾槽目标）时该清零
  //       正好命中 tail(τ+1) 槽 ⇒ 该拍 ready 直接给 1。归纳可证
  //       `ready_q(τ) ≡ !ent_valid(τ)[tail(τ)]` 每拍成立 ⇒ 对所有消费者
  //       （分配使能 / bank scan / push 门控）**逐拍等价**。
  //   这只改 ready 的实现，不改任何出队/入队/完成时序 ⇒ i10 逐位不变。
  // ---------------------------------------------------------------------------
  logic        ready_q;
  logic        push_fire;
  logic [QW-1:0] tailp1_q;
  // 本拍 B 握手（与 WB_B case 的完成条件同源）：发生时清 ent_valid_q[head_q]
  logic        wb_b_fire;
  assign wb_b_fire = (st_q == WB_B) && b_valid_i &&
                     (b_id_i == {ent_src_q[head_q][0], 1'b0, head_q});

  localparam logic [CNT_W:0] CNT_FULL = QN;   // 满计数（3 bit 容纳）

  assign wb_ready_o = ready_q && (cnt_q != CNT_FULL); // 满闸（I-594）
  assign push_fire  = wb_valid_i && wb_ready_o;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ready_q  <= 1'b1;      // 复位空队：tail 槽必空
      tailp1_q <= '0;
      cnt_q    <= '0;
    end else begin
      cnt_q    <= cnt_q + CNT_W'(push_fire) - CNT_W'(wb_b_fire);
      tailp1_q <= push_fire ? (tail_q + QW'(1)) : tail_q;
      ready_q  <= !ent_valid_q[tailp1_q] ||
                  (wb_b_fire && (head_q == (push_fire ? (tail_q + QW'(1)) : tail_q)));
    end
  end

  assign wr_valid_o = (st_q == WB_AW);
  assign wr_addr_o  = ent_addr_q[head_q];
  assign wr_id_o    = {ent_src_q[head_q][0], 1'b0, head_q};
  assign wr_len_o   = 8'd3;
  assign wr_snoop_o = ACE_AW_WRITE_BACK;

  assign w_valid_o  = (st_q == WB_W);
  assign w_last_o   = (st_q == WB_W) && (beat_q == 2'd3);
  assign b_ready_o  = (st_q == WB_B);

  always_comb begin
    w_data_o = line_q[beat_q*128 +: 128];
    w_strb_o = 16'hFFFF;
  end

  assign rd_req_valid_o = (st_q == WB_RD);
  assign rd_req_set_o   = ent_set_q[head_q];
  assign rd_req_way_o   = ent_way_q[head_q];
  assign rd_req_bank_o  = ent_bank_q[head_q];

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q          <= WB_IDLE;
      head_q        <= '0;
      tail_q        <= '0;
      ent_valid_q   <= '0;
      ent_addr_q    <= '0;
      ent_set_q     <= '0;
      ent_way_q     <= '0;
      ent_bank_q    <= '0;
      ent_src_q     <= '0;
      line_q        <= '0;
      beat_q        <= '0;
      wb_err_o      <= 1'b0;
      evt_wb_dirty_o <= 1'b0;
      done_valid_o  <= 1'b0;
      done_bank_o   <= 1'b0;
      done_set_o    <= '0;
      done_way_o    <= '0;
    end else begin
      wb_err_o       <= 1'b0;
      evt_wb_dirty_o <= 1'b0;
      done_valid_o   <= 1'b0;

      // 入队
      if (wb_valid_i && wb_ready_o) begin
        ent_valid_q[tail_q] <= 1'b1;
        ent_addr_q[tail_q]  <= wb_addr_i;
        ent_set_q[tail_q]   <= wb_set_i;
        ent_way_q[tail_q]   <= wb_way_i;
        ent_bank_q[tail_q]  <= wb_bank_i;
        ent_src_q[tail_q]   <= wb_src_i;
        tail_q <= tail_q + QW'(1);
      end

      unique case (st_q)
        WB_IDLE: begin
          if (ent_valid_q[head_q]) begin
            st_q <= WB_RD;
          end
        end
        WB_RD: begin
          if (rd_req_ready_i) begin
            st_q <= WB_WAIT;
          end
        end
        WB_WAIT: begin
          if (rd_data_valid_i) begin
            line_q <= rd_data_i;
            beat_q <= 2'd0;
            st_q   <= WB_AW;
          end
        end
        WB_AW: begin
          if (wr_ready_i) begin
            evt_wb_dirty_o <= 1'b1;
            st_q           <= WB_W;
          end
        end
        WB_W: begin
          if (w_ready_i) begin
            if (beat_q == 2'd3) begin
              st_q <= WB_B;
            end else begin
              beat_q <= beat_q + 2'd1;
            end
          end
        end
        WB_B: begin
          if (b_valid_i && (b_id_i == {ent_src_q[head_q][0], 1'b0, head_q})) begin
            if (b_resp_i != BUS_OKAY) begin
              wb_err_o <= 1'b1;
            end
            done_valid_o <= 1'b1;
            done_bank_o  <= ent_bank_q[head_q];
            done_set_o   <= ent_set_q[head_q];
            done_way_o   <= ent_way_q[head_q];
            ent_valid_q[head_q] <= 1'b0;
            head_q <= head_q + QW'(1);
            st_q   <= WB_IDLE;
          end
        end
        default: st_q <= WB_IDLE;   // 安全值：3'd6/3'd7 不可达，回 IDLE 防锁死
      endcase
    end
  end

endmodule
