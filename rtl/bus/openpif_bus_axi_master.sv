// openpif_bus_axi_master.sv — ACE-lite/AXI4 主口五通道 + outstanding tracker
//
// 职责
//   1) 把 L2/CIU 的读（AR）、写（AW+W）请求驱动到 ACE-lite/AXI 引脚，五通道各自握手；
//   2) `AxID = {class[1:0], slot[1:0]}`（默认 `BUS_ID_W=4`；可配 8），每方向最多
//      `BUS_RD_OSTD`/`BUS_WR_OSTD`（默认 8）笔在飞；同一 ID 同时只允许 1 个未完成 burst；
//   3) `sync_req/sync_ack`：`sync_req_i` 后停止受理新事务，等在飞读/写/写数据全部
//      排空后给出单拍 `sync_ack_o`（SYNC / fence 语义，`memory.md` §8）；
//   4) `BUSTYPE=BUS_BUSTYPE_AXI4` 时不驱动 domain/snoop（恒 0）；ACE-lite 按 §9.1；
//   5) 可选档（参数默认 0，与历史逐位等价）：
//      * `WRAP4_EN=1`：AR burst 透传 `rd_burst_i`（L2 对 4 拍行填充给 WRAP4）；
//      * `OUT_REG=1`：AR/AW 各加 1 级出栈寄存器；
//      * `LP_CHAN_EN=1`：`csysreq/csysack/cactive` 低功耗通道。
//
// 关键不变量
//   I-1 `valid` 不依赖 `ready`；`ready` 只由本模块的计数/ID 占用决定（无组合环）。
//   I-2 同 ID 的 burst 必须串行（`rd_busy/wr_busy` 位图），`last` 释放。
//   I-3 `sync_active` 期间不再受理 AR/AW，避免 drain 期间引入新事务。
//   I-4 W 通道与 AW 一一对应、顺序发出；`w_open` 计未完成的 W burst。
//   I-5 OUT_REG=1 时 tracker 在“受理进寄存器”时记 ID/计数，排空判据覆盖寄存器中
//       尚未上引脚的请求（`idle_o` 不会提前为 1）。
//
// @spec-ref spec/design/microarch/l2_bus.md §6.3（AxID/outstanding）、§9.1（通道与选型）、§9.4
// @spec-ref spec/design/timing_budget.d/l2.json（openpif_bus_axi_master 条目）
module openpif_bus_axi_master
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;
#(
    parameter int BUS_TYPE   = 1,       // 0=AXI4, 1=ACE-lite（openpif_bus_pkg）
    parameter int ID_W       = BUS_ID_W,
    parameter bit WRAP4_EN   = (BUS_WRAP4_EN != 0),
    parameter bit OUT_REG    = (BUS_OUT_REG != 0),
    parameter bit LP_CHAN_EN = (BUS_LP_CHAN_EN != 0)
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- 读请求（core 侧）------------------------------------------------
    input  logic                    rd_valid_i,
    output logic                    rd_ready_o,
    input  logic [PA_W-1:0]         rd_addr_i,
    input  logic [ID_W-1:0]         rd_id_i,
    input  logic [7:0]              rd_len_i,
    input  logic [1:0]              rd_burst_i,
    input  logic [3:0]              rd_snoop_i,
    // AXI/ACE exclusive 属性（LR/SC 与非缓存 AMO 的独占访问；0 = 普通传输）
    input  logic                    rd_lock_i,
    // ---- 写请求 -----------------------------------------------------------
    input  logic                    wr_valid_i,
    output logic                    wr_ready_o,
    input  logic [PA_W-1:0]         wr_addr_i,
    input  logic [ID_W-1:0]         wr_id_i,
    input  logic [7:0]              wr_len_i,
    input  logic [3:0]              wr_snoop_i,
    input  logic                    wr_lock_i,
    // ---- 写数据 -----------------------------------------------------------
    input  logic                    w_valid_i,
    output logic                    w_ready_o,
    input  logic [127:0]            w_data_i,
    input  logic [15:0]             w_strb_i,
    input  logic                    w_last_i,
    // ---- 读数据 / 写响应 --------------------------------------------------
    output logic                    r_valid_o,
    input  logic                    r_ready_i,
    output logic [127:0]            r_data_o,
    output logic [3:0]              r_resp_o,
    output logic                    r_last_o,
    output logic [ID_W-1:0]     r_id_o,
    output logic                    b_valid_o,
    input  logic                    b_ready_i,
    output logic [1:0]              b_resp_o,
    output logic [ID_W-1:0]     b_id_o,
    // ---- ACE/AXI 引脚 -----------------------------------------------------
    output logic [ID_W-1:0]     m_arid,
    output logic [PA_W-1:0]         m_araddr,
    output logic [7:0]              m_arlen,
    output logic [2:0]              m_arsize,
    output logic [1:0]              m_arburst,
    output logic                    m_arlock,
    output logic [3:0]              m_arcache,
    output logic [2:0]              m_arprot,
    output logic [1:0]              m_ardomain,
    output logic [3:0]              m_arsnoop,
    output logic                    m_arvalid,
    input  logic                    m_arready,
    input  logic [ID_W-1:0]     m_rid,
    input  logic [127:0]            m_rdata,
    input  logic [3:0]              m_rresp,
    input  logic                    m_rlast,
    input  logic                    m_rvalid,
    output logic                    m_rready,
    output logic [ID_W-1:0]     m_awid,
    output logic [PA_W-1:0]         m_awaddr,
    output logic [7:0]              m_awlen,
    output logic [2:0]              m_awsize,
    output logic [1:0]              m_awburst,
    output logic                    m_awlock,
    output logic [3:0]              m_awcache,
    output logic [2:0]              m_awprot,
    output logic [1:0]              m_awdomain,
    output logic [3:0]              m_awsnoop,
    output logic                    m_awvalid,
    input  logic                    m_awready,
    output logic [127:0]            m_wdata,
    output logic [15:0]             m_wstrb,
    output logic                    m_wlast,
    output logic                    m_wvalid,
    input  logic                    m_wready,
    input  logic [ID_W-1:0]     m_bid,
    input  logic [1:0]              m_bresp,
    input  logic                    m_bvalid,
    output logic                    m_bready,
    // ---- 同步（SYNC / fence）---------------------------------------------
    input  logic                    sync_req_i,
    output logic                    sync_ack_o,
    // ---- 低功耗通道（LP_CHAN_EN=0 时 csysack/cactive 恒 1，手册复位值）----
    input  logic                    csysreq_i,
    output logic                    csysack_o,
    output logic                    cactive_o,
    // ---- 状态 -------------------------------------------------------------
    output logic                    idle_o,
    // 有未完成的 W burst（AW 已受理、WLAST 未发）：W 通道顺序由调用方保证，
    // 其它写源（CMO 空 beat）必须等它为 0 才能插入（M-12）。
    output logic                    w_open_o
);


  localparam int ID_N  = 1 << ID_W;
  localparam int CNT_W = $clog2(BUS_RD_OSTD + 1);

  logic [ID_N-1:0]  rd_busy_q;
  logic [ID_N-1:0]  wr_busy_q;
  logic [CNT_W-1:0] rd_cnt_q;
  logic [CNT_W-1:0] wr_cnt_q;
  logic [3:0]       w_open_q;
  logic             sync_active_q;

  logic ar_ok;
  logic aw_ok;
  logic ar_accept;
  logic aw_accept;
  logic rd_fire;
  logic wr_fire;
  logic r_fire;
  logic b_fire;
  logic w_fire;
  logic rd_done;
  logic wr_done;
  logic w_done;
  logic aw_pin_fire;

  // ---- AR/AW 出栈寄存器（OUT_REG=1 时启用；=0 时绑定 0，与历史逐位等价）----
  logic [PA_W-1:0]  ar_stg_addr_q;
  logic [ID_W-1:0]  ar_stg_id_q;
  logic [7:0]       ar_stg_len_q;
  logic [1:0]       ar_stg_burst_q;
  logic [3:0]       ar_stg_snoop_q;
  logic             ar_stg_lock_q;
  logic             ar_stg_valid_q;
  logic [PA_W-1:0]  aw_stg_addr_q;
  logic [ID_W-1:0]  aw_stg_id_q;
  logic [7:0]       aw_stg_len_q;
  logic [3:0]       aw_stg_snoop_q;
  logic             aw_stg_lock_q;
  logic             aw_stg_valid_q;

  assign idle_o = (rd_cnt_q == '0) && (wr_cnt_q == '0) && (w_open_q == 4'd0);
  assign w_open_o = (w_open_q != 4'd0);

  assign ar_ok = rd_valid_i && !sync_active_q && !sync_req_i &&
                 (rd_cnt_q < CNT_W'(BUS_RD_OSTD)) && !rd_busy_q[rd_id_i];
  assign aw_ok = wr_valid_i && !sync_active_q && !sync_req_i &&
                 (wr_cnt_q < CNT_W'(BUS_WR_OSTD)) && !wr_busy_q[wr_id_i];

  // 受理 = 进入寄存器（OUT_REG=1）或直接上引脚（OUT_REG=0）。
  // tracker 在受理拍记账，因此寄存器中尚未上引脚的请求已计入 outstanding/idle。
  // OUT_REG=0：受理就是引脚握手（ready 必须参与）；OUT_REG=1：受理是装入寄存器。
  assign ar_accept = ar_ok && (OUT_REG ? !ar_stg_valid_q : m_arready);
  assign aw_accept = aw_ok && (OUT_REG ? !aw_stg_valid_q : m_awready);

  assign rd_fire = ar_accept;
  assign wr_fire = aw_accept;
  assign r_fire  = m_rvalid && m_rready;
  assign b_fire  = m_bvalid && m_bready;
  assign w_fire  = m_wvalid && m_wready;

  assign aw_pin_fire = m_awvalid && m_awready;

  assign rd_done = r_fire && m_rlast;
  assign wr_done = b_fire;
  assign w_done  = w_fire && m_wlast;

  // ---- 引脚驱动 ----------------------------------------------------------
  assign m_arvalid  = OUT_REG ? ar_stg_valid_q : ar_ok;
  assign m_arid     = (OUT_REG && ar_stg_valid_q) ? ar_stg_id_q    : rd_id_i;
  assign m_araddr   = (OUT_REG && ar_stg_valid_q) ? ar_stg_addr_q  : rd_addr_i;
  assign m_arlen    = (OUT_REG && ar_stg_valid_q) ? ar_stg_len_q   : rd_len_i;
  assign m_arsize   = 3'b100;                       // 16 B/beat
  // WRAP4 只允许 4 拍 burst；其余长度强制 INCR（手册 §6.2.1.1 的传输类型子集）。
  assign m_arburst  = (OUT_REG && ar_stg_valid_q)
                      ? ((WRAP4_EN && (ar_stg_len_q == 8'd3)) ? ar_stg_burst_q
                                                              : 2'b01)
                      : ((WRAP4_EN && (rd_len_i == 8'd3)) ? rd_burst_i : 2'b01);
  // ARLOCK/AWLOCK：非缓存 LR/SC/AMO 的独占访问（I-170；与 SI-B1 的 burst 参数化并存）
  assign m_arlock   = (OUT_REG && ar_stg_valid_q) ? ar_stg_lock_q : rd_lock_i;
  assign m_arcache  = (BUS_TYPE == 0) ? BUS_CACHE_DEV : BUS_CACHE_ALLOC;
  assign m_arprot   = BUS_PROT_DEFAULT;
  assign m_ardomain = (BUS_TYPE == 0) ? 2'b00 : ACE_DOMAIN_INNER_SHAREABLE;
  assign m_arsnoop  = (BUS_TYPE == 0) ? 4'b0000
                      : ((OUT_REG && ar_stg_valid_q) ? ar_stg_snoop_q : rd_snoop_i);
  assign rd_ready_o = ar_accept;

  assign m_awvalid  = OUT_REG ? aw_stg_valid_q : aw_ok;
  assign m_awid     = (OUT_REG && aw_stg_valid_q) ? aw_stg_id_q   : wr_id_i;
  assign m_awaddr   = (OUT_REG && aw_stg_valid_q) ? aw_stg_addr_q : wr_addr_i;
  assign m_awlen    = (OUT_REG && aw_stg_valid_q) ? aw_stg_len_q  : wr_len_i;
  assign m_awsize   = 3'b100;
  assign m_awburst  = 2'b01;                        // 写只发 INCR（手册 §6.2.2.1）
  assign m_awlock   = (OUT_REG && aw_stg_valid_q) ? aw_stg_lock_q : wr_lock_i;
  assign m_awcache  = (BUS_TYPE == 0) ? BUS_CACHE_DEV : BUS_CACHE_ALLOC;
  assign m_awprot   = BUS_PROT_DEFAULT;
  assign m_awdomain = (BUS_TYPE == 0) ? 2'b00 : ACE_DOMAIN_INNER_SHAREABLE;
  assign m_awsnoop  = (BUS_TYPE == 0) ? 4'b0000
                      : ((OUT_REG && aw_stg_valid_q) ? aw_stg_snoop_q : wr_snoop_i);
  assign wr_ready_o = aw_accept;

  assign m_wdata  = w_data_i;
  assign m_wstrb  = w_strb_i;
  assign m_wlast  = w_last_i;
  assign m_wvalid = w_valid_i && (w_open_q != 4'd0);
  assign w_ready_o = m_wready && (w_open_q != 4'd0);

  assign m_bready = b_ready_i;

  // R/B 透传
  assign r_valid_o = m_rvalid;
  assign r_data_o  = m_rdata;
  assign r_resp_o  = m_rresp;
  assign r_last_o  = m_rlast;
  assign r_id_o    = m_rid;
  assign m_rready  = r_ready_i;
  assign b_valid_o = m_bvalid;
  assign b_resp_o  = m_bresp;
  assign b_id_o    = m_bid;

  // ---- AR/AW 出栈寄存器 --------------------------------------------------
  // 只加 1 级：受理条件含 `!stg_valid`，因此寄存器和 L2 侧 ready 天然互锁，
  // 不需要 skid buffer 的回退路径；`valid` 只由寄存器驱动，不依赖 `ready`。
  generate
    if (OUT_REG) begin : g_ar_out_reg
      always_ff @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
          ar_stg_valid_q <= 1'b0;
        end else if (ar_accept) begin
          ar_stg_valid_q <= 1'b1;
          ar_stg_addr_q  <= rd_addr_i;
          ar_stg_id_q    <= rd_id_i;
          ar_stg_len_q   <= rd_len_i;
          ar_stg_burst_q <= rd_burst_i;
          ar_stg_snoop_q <= rd_snoop_i;
          ar_stg_lock_q  <= rd_lock_i;
        end else if (m_arvalid && m_arready) begin
          ar_stg_valid_q <= 1'b0;
        end
      end
    end else begin : g_ar_no_reg
      assign ar_stg_valid_q = 1'b0;
      assign ar_stg_addr_q  = '0;
      assign ar_stg_id_q    = '0;
      assign ar_stg_len_q   = '0;
      assign ar_stg_burst_q = '0;
      assign ar_stg_snoop_q = '0;
      assign ar_stg_lock_q  = 1'b0;
    end

    if (OUT_REG) begin : g_aw_out_reg
      always_ff @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
          aw_stg_valid_q <= 1'b0;
        end else if (aw_accept) begin
          aw_stg_valid_q <= 1'b1;
          aw_stg_addr_q  <= wr_addr_i;
          aw_stg_id_q    <= wr_id_i;
          aw_stg_len_q   <= wr_len_i;
          aw_stg_snoop_q <= wr_snoop_i;
          aw_stg_lock_q  <= wr_lock_i;
        end else if (aw_pin_fire) begin
          aw_stg_valid_q <= 1'b0;
        end
      end
    end else begin : g_aw_no_reg
      assign aw_stg_valid_q = 1'b0;
      assign aw_stg_addr_q  = '0;
      assign aw_stg_id_q    = '0;
      assign aw_stg_len_q   = '0;
      assign aw_stg_snoop_q = '0;
      assign aw_stg_lock_q  = 1'b0;
    end
  endgenerate

  // ---- 低功耗通道 --------------------------------------------------------
  // csysreq=1 期间保持受理闸门（由 sync/ready 之外的总线状态给出）；总线排空
  // （idle_o）的同一拍拉高 csysack。参数关闭时两路输出回到手册复位值 1。
  assign csysack_o = LP_CHAN_EN ? (~csysreq_i | idle_o) : 1'b1;
  assign cactive_o = LP_CHAN_EN ? ~idle_o              : 1'b1;

  // ---- tracker（下拍值集中计算，避免同拍多次赋值互相覆盖）---------------
  logic [ID_N-1:0]  rd_busy_d;
  logic [ID_N-1:0]  wr_busy_d;
  logic [CNT_W-1:0] rd_cnt_d;
  logic [CNT_W-1:0] wr_cnt_d;
  logic [3:0]       w_open_d;

  always_comb begin
    rd_busy_d = rd_busy_q;
    wr_busy_d = wr_busy_q;
    if (rd_done) begin
      rd_busy_d[m_rid] = 1'b0;
    end
    if (rd_fire) begin
      rd_busy_d[rd_id_i] = 1'b1;
    end
    if (wr_done) begin
      wr_busy_d[m_bid] = 1'b0;
    end
    if (wr_fire) begin
      wr_busy_d[wr_id_i] = 1'b1;
    end
    rd_cnt_d  = rd_cnt_q + CNT_W'(rd_fire ? 1 : 0) - CNT_W'(rd_done ? 1 : 0);
    wr_cnt_d  = wr_cnt_q + CNT_W'(wr_fire ? 1 : 0) - CNT_W'(wr_done ? 1 : 0);
    // W burst 从 AW **上引脚握手**起算：OUT_REG=1 时寄存器里的 AW 尚未被下游
    // 接收，提前计数会让 W 数据先于 AW 出现在引脚上（下游可能不支持 W-first）。
    w_open_d  = w_open_q + 4'(aw_pin_fire ? 1 : 0) - 4'(w_done ? 1 : 0);
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      rd_busy_q     <= '0;
      wr_busy_q     <= '0;
      rd_cnt_q      <= '0;
      wr_cnt_q      <= '0;
      w_open_q      <= 4'd0;
      sync_active_q <= 1'b0;
      sync_ack_o    <= 1'b0;
    end else begin
      rd_busy_q <= rd_busy_d;
      wr_busy_q <= wr_busy_d;
      rd_cnt_q  <= rd_cnt_d;
      wr_cnt_q  <= wr_cnt_d;
      w_open_q  <= w_open_d;
      sync_ack_o <= 1'b0;

      // sync：请求后阻塞新事务，排空后单拍 ack
      if (sync_active_q) begin
        if ((rd_cnt_d == '0) && (wr_cnt_d == '0) && (w_open_d == 4'd0)) begin
          sync_ack_o    <= 1'b1;
          sync_active_q <= 1'b0;
        end
      end else if (sync_req_i) begin
        sync_active_q <= 1'b1;
      end
    end
  end

  // ---- SIM 不变式：ACE 专属属性在非一致性档必须是确定常量 ------------------
  // REQ-BUS-02/03：BUSTYPE=AXI4 时 arsnoop/awsnoop/ardomain/awdomain 恒 0；
  // 两种模式下 arlock/awlock 都必须由 RTL 驱动（不得悬空/X）。
`ifndef SYNTHESIS
  if (BUS_TYPE == BUS_BUSTYPE_AXI4) begin : g_axi4_attr_chk
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        ({m_arsnoop, m_ardomain, m_awsnoop, m_awdomain} == '0))
      else $error("bus_axi_master: ACE attrs must be constant 0 in AXI4 mode");
  end

  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      !$isunknown({m_arsnoop, m_ardomain, m_awsnoop, m_awdomain,
                   m_arlock, m_awlock}))
    else $error("bus_axi_master: ACE/lock attributes must not be X");

  // ---- AXI 特性开关不变式（SI-B1）---------------------------------------
  if (!WRAP4_EN) begin : g_burst_incr_chk
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        (m_arburst == 2'b01) && (m_awburst == 2'b01))
      else $error("bus_axi_master: WRAP4 disabled but burst != INCR");
  end else begin : g_burst_wrap_chk
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        m_arvalid |-> ((m_arburst == 2'b01) || (m_arburst == 2'b10)))
      else $error("bus_axi_master: ARBURST must be INCR or WRAP4");
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        (m_arvalid && (m_arburst == 2'b10)) |-> (m_arlen == 8'd3))
      else $error("bus_axi_master: WRAP4 requires AxLEN=3");
  end
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (m_awburst == 2'b01))
    else $error("bus_axi_master: writes must always use INCR");

  // 低功耗通道：ack 只在总线排空时为 1（关闭时恒 1）
  if (LP_CHAN_EN) begin : g_lp_chk
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        (csysack_o == (~csysreq_i | idle_o)))
      else $error("bus_axi_master: csysack must equal (~csysreq | idle)");
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        (cactive_o == ~idle_o))
      else $error("bus_axi_master: cactive must be inverse of idle");
  end
`endif

endmodule
