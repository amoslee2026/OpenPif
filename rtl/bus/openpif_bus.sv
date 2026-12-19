// openpif_bus.sv — 总线组顶层（CPU 侧主口 + 时钟桥 + CMO 通道 + 错误映射）
//
// 职责
//   1) 把 L2 的读/写请求接到 `openpif_bus_axi_master`，再经 `openpif_bus_cdc`
//      驱动到 SYS 域引脚（RATIO==1 时旁路）；
//   2) CMO 通道：维护/失效类操作无数据，本实现在写通道上发 AW(LEN=0)+1 个
//      `WLAST` 空 beat（全 0 数据、`WSTRB=0`），用固定 ID `BUS_ID_CMO=4'hF`
//      收回 B，因此不与 L2 写回的 ID（ID[3:2]=00/01）冲突；
//   3) 错误响应按 §10 分类为 refill/pf/wb/cmo 脉冲（PMU 计数 + mcause 来源），
//      `err_code_o` 给出响应编码；
//   4) `sync_req/sync_ack` 直通 `openpif_bus_axi_master`（drain 语义）。
//
// 关键不变量
//   I-1 CMO 与 L2 写回共用 AW/W 通道：CMO 在飞期间 L2 的 `wr_ready/w_ready`
//       恒 0，L2 侧必须保持请求（其 WB FSM 以 ready 为准）。
//   I-2 B 通道按 ID 分流：`BUS_ID_CMO` 归 CMO FSM，其余给 L2；两路都按
//       `valid && ready` 消费，不丢响应。
//   I-3 错误脉冲只在 `valid && ready` 拍产生（单拍）。
//
// @spec-ref spec/design/microarch/l2_bus.md §6.3、§9.1、§9.4、§10
module openpif_bus
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;
#(
    parameter int BUSTYPE    = 1,          // 0=AXI4, 1=ACE-lite
    parameter int RATIO      = 1,          // CPU:SYS 频率比
    parameter int ID_W       = BUS_ID_W,   // AxID 位宽（默认 4，可配 8）
    parameter bit WRAP4_EN   = (BUS_WRAP4_EN != 0),
    parameter bit OUT_REG    = (BUS_OUT_REG != 0),
    parameter bit LP_CHAN_EN = (BUS_LP_CHAN_EN != 0)
) (
    input  logic                    clk_i,
    input  logic                    sys_clk_i,
    input  logic                    rst_n_i,
    // ---- L2 读请求 --------------------------------------------------------
    input  logic                    rd_valid_i,
    output logic                    rd_ready_o,
    input  logic [PA_W-1:0]         rd_addr_i,
    input  logic [ID_W-1:0]         rd_id_i,
    input  logic [7:0]              rd_len_i,
    input  logic [1:0]              rd_burst_i,
    input  logic [3:0]              rd_snoop_i,
    // ARLOCK：独占读（非缓存 LR / 非缓存 AMO 的独占读段）
    input  logic                    rd_lock_i,
    // ---- L2 写请求 --------------------------------------------------------
    input  logic                    wr_valid_i,
    output logic                    wr_ready_o,
    input  logic [PA_W-1:0]         wr_addr_i,
    input  logic [ID_W-1:0]     wr_id_i,
    input  logic [7:0]              wr_len_i,
    input  logic [3:0]              wr_snoop_i,
    // AWLOCK：独占写（非缓存 SC / 非缓存 AMO 的独占写段）
    input  logic                    wr_lock_i,
    // ---- L2 写数据 --------------------------------------------------------
    input  logic                    w_valid_i,
    output logic                    w_ready_o,
    input  logic [127:0]            w_data_i,
    input  logic [15:0]             w_strb_i,
    input  logic                    w_last_i,
    // ---- 读数据 / 写响应（发往 L2）--------------------------------------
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
    // ---- CMO 通道 ---------------------------------------------------------
    input  logic                    cmo_valid_i,
    output logic                    cmo_ready_o,
    input  logic [1:0]              cmo_op_i,     // 0=clean 1=flush 2=invalidate
    input  logic [PA_W-1:0]         cmo_addr_i,
    output logic                    cmo_done_o,
    // ---- SYNC -------------------------------------------------------------
    input  logic                    sync_req_i,
    output logic                    sync_ack_o,
    output logic                    idle_o,
    // ---- 低功耗通道（默认关闭时为手册复位值 1）----------------------------
    input  logic                    csysreq_i,
    output logic                    csysack_o,
    output logic                    cactive_o,
    // ---- 错误上报 ---------------------------------------------------------
    output logic                    err_refill_o,
    output logic                    err_pf_o,
    output logic                    err_wb_o,
    output logic                    err_cmo_o,
    output logic                    err_excl_ok_o,
    output logic [1:0]              err_code_o,
    // ---- SYS 域引脚 -------------------------------------------------------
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
    // AWLOCK：非缓存独占访问（SC/AMO 的独占写段）驱动，其余为 0
    output logic                    m_awlock,
    output logic [3:0]              m_awcache,
    output logic [2:0]              m_awprot,
    output logic [2:0]              m_awbar,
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
    output logic                    m_bready
);


  localparam logic [ID_W-1:0] BUS_ID_CMO = '1;

  // ---- CMO 控制 ----------------------------------------------------------
  typedef enum logic [2:0] {
    CMO_IDLE = 3'd0,
    CMO_AW   = 3'd1,
    CMO_W    = 3'd2,
    CMO_B    = 3'd3
  } cmo_st_e;

  cmo_st_e                cmo_st_q;
  logic [3:0]             cmo_snoop_q;
  logic                   cmo_done_q;
  logic                   cmo_b_ok_q;

  logic                   mst_rd_ready;
  logic                   mst_wr_ready;
  logic                   mst_w_ready;
  logic                   mst_r_valid;
  logic                   mst_b_valid;
  logic [3:0]             mst_r_resp;
  logic [1:0]             mst_b_resp;
  logic [ID_W-1:0]    mst_r_id;
  logic [ID_W-1:0]    mst_b_id;
  logic                   mst_b_ready;

  logic                   cmo_aw_sel;
  logic                   cmo_w_sel;
  logic                   b_to_l2;
  logic                   b_to_cmo;
  // W 通道没有 WID：AXI 要求 W beat 顺序与 AW 顺序一致。主口把「有未完成 W burst」
  // 暴露出来，CMO 的空 beat 必须等它清零才能插入，否则会插进 L2 的 4 beat burst
  // 中间，把两笔写的数据错配到对方地址（M-12）。
  logic                   mst_wr_open;

  assign cmo_aw_sel = (cmo_st_q == CMO_AW);
  assign cmo_w_sel  = (cmo_st_q == CMO_W);

  // ---- 主口 ↔ 时钟桥（CPU 域）------------------------------------------
  logic [ID_W-1:0] cm_arid;
  logic [PA_W-1:0]     cm_araddr;
  logic [7:0]          cm_arlen;
  logic [2:0]          cm_arsize;
  logic [1:0]          cm_arburst;
  logic                cm_arlock;
  logic [3:0]          cm_arcache;
  logic [2:0]          cm_arprot;
  logic [1:0]          cm_ardomain;
  logic [3:0]          cm_arsnoop;
  logic                cm_arvalid, cm_arready;
  logic [ID_W-1:0] cm_rid;
  logic [127:0]        cm_rdata;
  logic [3:0]          cm_rresp;
  logic                cm_rlast, cm_rvalid, cm_rready;
  logic [ID_W-1:0] cm_awid;
  logic [PA_W-1:0]     cm_awaddr;
  logic [7:0]          cm_awlen;
  logic [2:0]          cm_awsize;
  logic [1:0]          cm_awburst;
  logic                cm_awlock;
  logic [3:0]          cm_awcache;
  logic [2:0]          cm_awprot;
  logic [1:0]          cm_awdomain;
  logic [3:0]          cm_awsnoop;
  logic [2:0]          cm_awbar;
  logic                cm_awvalid, cm_awready;
  logic [127:0]        cm_wdata;
  logic [15:0]         cm_wstrb;
  logic                cm_wlast, cm_wvalid, cm_wready;
  logic [ID_W-1:0] cm_bid;
  logic [1:0]          cm_bresp;
  logic                cm_bvalid, cm_bready;

  logic mst_idle;

  openpif_bus_axi_master #(
      .BUS_TYPE   (BUSTYPE),
      .ID_W       (ID_W),
      .WRAP4_EN   (WRAP4_EN),
      .OUT_REG    (OUT_REG),
      .LP_CHAN_EN (LP_CHAN_EN)
  ) u_master (
      .clk_i       (clk_i),
      .rst_n_i     (rst_n_i),
      .rd_valid_i  (rd_valid_i),
      .rd_ready_o  (mst_rd_ready),
      .rd_addr_i   (rd_addr_i),
      .rd_id_i     (rd_id_i),
      .rd_len_i    (rd_len_i),
      .rd_burst_i  (rd_burst_i),
      .rd_snoop_i  (rd_snoop_i),
      .rd_lock_i   (rd_lock_i),
      .wr_valid_i  (cmo_aw_sel ? 1'b1 : wr_valid_i),
      .wr_ready_o  (mst_wr_ready),
      .wr_addr_i   (cmo_aw_sel ? cmo_addr_i : wr_addr_i),
      .wr_id_i     (cmo_aw_sel ? BUS_ID_CMO : wr_id_i),
      .wr_len_i    (cmo_aw_sel ? 8'd0 : wr_len_i),
      .wr_snoop_i  (cmo_aw_sel ? cmo_snoop_q : wr_snoop_i),
      .wr_lock_i   (cmo_aw_sel ? 1'b0 : wr_lock_i),
      .w_valid_i   (cmo_w_sel ? 1'b1 : w_valid_i),
      .w_ready_o   (mst_w_ready),
      .w_data_i    (cmo_w_sel ? 128'd0 : w_data_i),
      .w_strb_i    (cmo_w_sel ? 16'd0 : w_strb_i),
      .w_last_i    (cmo_w_sel ? 1'b1 : w_last_i),
      .r_valid_o   (mst_r_valid),
      .r_ready_i   (r_ready_i),
      .r_data_o    (r_data_o),
      .r_resp_o    (mst_r_resp),
      .r_last_o    (r_last_o),
      .r_id_o      (mst_r_id),
      .b_valid_o   (mst_b_valid),
      .b_ready_i   (mst_b_ready),
      .b_resp_o    (mst_b_resp),
      .b_id_o      (mst_b_id),
      .m_arid      (cm_arid),
      .m_araddr    (cm_araddr),
      .m_arlen     (cm_arlen),
      .m_arsize    (cm_arsize),
      .m_arburst   (cm_arburst),
      .m_arlock    (cm_arlock),
      .m_arcache   (cm_arcache),
      .m_arprot    (cm_arprot),
      .m_ardomain  (cm_ardomain),
      .m_arsnoop   (cm_arsnoop),
      .m_arvalid   (cm_arvalid),
      .m_arready   (cm_arready),
      .m_rid       (cm_rid),
      .m_rdata     (cm_rdata),
      .m_rresp     (cm_rresp),
      .m_rlast     (cm_rlast),
      .m_rvalid    (cm_rvalid),
      .m_rready    (cm_rready),
      .m_awid      (cm_awid),
      .m_awaddr    (cm_awaddr),
      .m_awlen     (cm_awlen),
      .m_awsize    (cm_awsize),
      .m_awburst   (cm_awburst),
      .m_awlock    (cm_awlock),
      .m_awcache   (cm_awcache),
      .m_awprot    (cm_awprot),
      .m_awdomain  (cm_awdomain),
      .m_awsnoop   (cm_awsnoop),
      .m_awvalid   (cm_awvalid),
      .m_awready   (cm_awready),
      .m_wdata     (cm_wdata),
      .m_wstrb     (cm_wstrb),
      .m_wlast     (cm_wlast),
      .m_wvalid    (cm_wvalid),
      .m_wready    (cm_wready),
      .m_bid       (cm_bid),
      .m_bresp     (cm_bresp),
      .m_bvalid    (cm_bvalid),
      .m_bready    (cm_bready),
      .sync_req_i  (sync_req_i),
      .sync_ack_o  (sync_ack_o),
      .csysreq_i   (csysreq_i),
      .csysack_o   (csysack_o),
      .cactive_o   (cactive_o),
      .idle_o      (mst_idle),
      .w_open_o    (mst_wr_open)
  );

  // ---- 时钟桥 ------------------------------------------------------------
  openpif_bus_cdc #(
      .RATIO     (RATIO),
      .BUS_ID_W  (ID_W),
      .BUS_DATA_W(128),
      .BUS_ADDR_W(PA_W),
      .BUS_RESP_W(4)
  ) u_cdc (
      .clk_i         (clk_i),
      .sys_clk_i     (sys_clk_i),
      .rst_n_i       (rst_n_i),
      // 本包装未引出 clk_en 模式（USE_CLK_EN=0）；RATIO==1 旁路时该输入被忽略，
      // tie 1 与旁路语义一致；FIFO 模式下同样不参与逻辑。
      .axim_clk_en_i (1'b1),
      .ar_valid_i    (cm_arvalid),
      .ar_ready_o    (cm_arready),
      .ar_addr_i     (cm_araddr),
      .ar_id_i       (cm_arid),
      .ar_len_i      (cm_arlen),
      .ar_size_i     (cm_arsize),
      .ar_burst_i    (cm_arburst),
      .ar_snoop_i    (cm_arsnoop),
      .ar_domain_i   (cm_ardomain),
      .ar_cache_i    (cm_arcache),
      .ar_prot_i     (cm_arprot),
      .ar_lock_i     (cm_arlock),
      .r_valid_o     (cm_rvalid),
      .r_ready_i     (cm_rready),
      .r_data_o      (cm_rdata),
      .r_id_o        (cm_rid),
      .r_resp_o      (cm_rresp),
      .r_last_o      (cm_rlast),
      .aw_valid_i    (cm_awvalid),
      .aw_ready_o    (cm_awready),
      .aw_addr_i     (cm_awaddr),
      .aw_id_i       (cm_awid),
      .aw_len_i      (cm_awlen),
      .aw_size_i     (cm_awsize),
      .aw_burst_i    (cm_awburst),
      .aw_snoop_i    (cm_awsnoop),
      .aw_domain_i   (cm_awdomain),
      .aw_cache_i    (cm_awcache),
      .aw_prot_i     (cm_awprot),
      .aw_bar_i      (cm_awbar),
      .w_valid_i     (cm_wvalid),
      .w_ready_o     (cm_wready),
      .w_data_i      (cm_wdata),
      .w_strb_i      (cm_wstrb),
      .w_last_i      (cm_wlast),
      .b_valid_o     (cm_bvalid),
      .b_ready_i     (cm_bready),
      .b_id_o        (cm_bid),
      .b_resp_o      (cm_bresp),
      // ---- SYS 引脚 ----
      .ar_valid_o    (m_arvalid),
      .ar_ready_i    (m_arready),
      .ar_addr_o     (m_araddr),
      .ar_id_o       (m_arid),
      .ar_len_o      (m_arlen),
      .ar_size_o     (m_arsize),
      .ar_burst_o    (m_arburst),
      .ar_snoop_o    (m_arsnoop),
      .ar_domain_o   (m_ardomain),
      .ar_cache_o    (m_arcache),
      .ar_prot_o     (m_arprot),
      .ar_lock_o     (m_arlock),
      .r_valid_i     (m_rvalid),
      .r_ready_o     (m_rready),
      .r_data_i      (m_rdata),
      .r_id_i        (m_rid),
      .r_resp_i      (m_rresp),
      .r_last_i      (m_rlast),
      .aw_valid_o    (m_awvalid),
      .aw_ready_i    (m_awready),
      .aw_addr_o     (m_awaddr),
      .aw_id_o       (m_awid),
      .aw_len_o      (m_awlen),
      .aw_size_o     (m_awsize),
      .aw_burst_o    (m_awburst),
      .aw_snoop_o    (m_awsnoop),
      .aw_domain_o   (m_awdomain),
      .aw_cache_o    (m_awcache),
      .aw_prot_o     (m_awprot),
      .aw_bar_o      (m_awbar),
      .w_valid_o     (m_wvalid),
      .w_ready_i     (m_wready),
      .w_data_o      (m_wdata),
      .w_strb_o      (m_wstrb),
      .w_last_o      (m_wlast),
      .b_valid_i     (m_bvalid),
      .b_ready_o     (m_bready),
      .b_id_i        (m_bid),
      .b_resp_i      (m_bresp)
  );

  // ACE-lite/AXI4：AWLOCK 只由非缓存独占访问（LR/SC/AMO）驱动，其余为 0；AWBAR 恒无效
  // m_awbar 已由 u_cdc.aw_bar_o 驱动（aw_bar_i ← cm_awbar = 3'b000，纯直通），
  // 这里不能再 assign 一次：m_awbar 双驱动 → DC 常量传播后把它判成
  // 'u_l2_top/u_bus/*Logic0*' 自环（LINT-66），compile_ultra 因此拒绝映射（netlist 全 GTECH）。
  assign idle_o    = mst_idle;

  assign m_awlock  = cm_awlock;
  assign cm_awbar  = 3'b000;

  // ---- SIM 不变式：AWBAR 恒常量 0（REQ-BUS-03；ACE5 编码保留 3 bit）-------
`ifndef SYNTHESIS
  assert property (@(posedge clk_i) disable iff (!rst_n_i) (m_awbar == 3'b000))
    else $error("bus: m_awbar must be constant 0");
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      !$isunknown({m_awbar, m_awlock, m_arsnoop, m_ardomain, m_awsnoop, m_awdomain}))
    else $error("bus: ACE attributes must not be X");
`endif

  assign rd_ready_o = mst_rd_ready;
  assign wr_ready_o = cmo_aw_sel ? 1'b0 : mst_wr_ready;
  assign w_ready_o  = cmo_w_sel  ? 1'b0 : mst_w_ready;

  // ---- B 通道分流 --------------------------------------------------------
  assign b_to_l2  = mst_b_valid && (mst_b_id != BUS_ID_CMO);
  assign b_to_cmo = mst_b_valid && (mst_b_id == BUS_ID_CMO);

  assign mst_b_ready = b_to_cmo ? 1'b1 : b_ready_i;

  assign b_valid_o = b_to_l2;
  assign b_resp_o  = mst_b_resp;
  assign b_id_o    = mst_b_id;

  assign r_valid_o = mst_r_valid;
  assign r_resp_o  = mst_r_resp;
  assign r_id_o    = mst_r_id;

  // ---- CMO FSM -----------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      cmo_st_q    <= CMO_IDLE;
      cmo_snoop_q <= ACE_AW_CLEAN_SHARED;
      cmo_done_q  <= 1'b0;
      cmo_b_ok_q  <= 1'b1;
    end else begin
      cmo_done_q <= 1'b0;
      unique case (cmo_st_q)
        CMO_IDLE: begin
          // 必须用「可作为受理依据」的条件：cmo_ready 在 W burst 在飞时为 0，
          // 此时不能把 cmo_valid 当成已握手（M-12）。
          if (cmo_valid_i && !mst_wr_open) begin
            cmo_st_q <= CMO_AW;
            unique case (cmo_op_i)
              2'd0:    cmo_snoop_q <= ACE_AW_CLEAN_SHARED;
              2'd1:    cmo_snoop_q <= ACE_AW_CLEAN_INVALID;
              default: cmo_snoop_q <= ACE_AW_MAKE_INVALID;
            endcase
          end
        end
        CMO_AW: begin
          if (mst_wr_ready) begin
            cmo_st_q <= CMO_W;
          end
        end
        CMO_W: begin
          if (mst_w_ready) begin
            cmo_st_q <= CMO_B;
          end
        end
        CMO_B: begin
          if (b_to_cmo) begin
            cmo_done_q <= 1'b1;
            cmo_b_ok_q <= (mst_b_resp == BUS_OKAY);
            cmo_st_q   <= CMO_IDLE;
          end
        end
        default: cmo_st_q <= CMO_IDLE;
      endcase
    end
  end

  // ready 必须反映「此刻能否受理」：W burst 在飞时不得给出 cmo_ready，
  // 否则 L2 侧会认为 CMO 已被受理而实际要等到 burst 结束（M-12）。
  assign cmo_ready_o = (cmo_st_q == CMO_IDLE) && !mst_wr_open;
  assign cmo_done_o  = cmo_done_q;
  assign err_cmo_o   = cmo_done_q && !cmo_b_ok_q;

  // ---- 错误映射 ----------------------------------------------------------
  logic       r_hs;
  logic       b_hs;
  logic       r_is_pf;

  assign r_hs    = mst_r_valid && r_ready_i;
  assign b_hs    = b_to_l2 && b_ready_i;
  assign r_is_pf = (mst_r_id == ID_W'(4'h8)); // PF 源 slot

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_bus_err_map u_err_map (
      .r_resp_i         (mst_r_resp),
      .b_resp_i         (mst_b_resp),
      .r_is_refill_i    (r_hs && !r_is_pf),
      .r_is_prefetch_i  (r_hs && r_is_pf),
      .r_is_excl_i      (1'b0),
      .b_is_writeback_i (b_hs),
      .b_is_cmo_i       (1'b0),
      .err_code_o       (err_code_o),
      .refill_err_o     (err_refill_o),
      .pf_err_o         (err_pf_o),
      .wb_err_o         (err_wb_o),
      .cmo_err_o        (),
      .excl_ok_o        (err_excl_ok_o)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
