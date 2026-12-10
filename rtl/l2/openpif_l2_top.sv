// openpif_l2_top.sv — L2 子系统顶层（L2 控制器 + 总线组，`l2_bus.md` §2）
//
// 职责
//   把 `openpif_l2` 与 `openpif_bus` 组成一个有明确对外边界的子系统：
//     * L1D / L1I / CIU / 预取 四类 CPU 侧端口直连 L2；
//     * L2 的读/写请求与读数据/写响应接到总线组，总线组再驱动 SYS 域 AXI/ACE-lite 引脚；
//     * CMO 下传通道（L2 行级/整表 CMO → ACE CMO 通道）与 SYNC 排空信号穿过本层；
//     * PMU 事件与错误脉冲直接由本层引出（不在此层寄存，保持单拍）。
//
// 关键不变量
//   I-1 本层只做连线与命名统一，不引入时序元件（便于按模块独立 STA）。
//   I-2 `cmo_op` 在 L2 侧为 3 bit（bit2 保留 0），总线组取低 2 bit 译码。
//   I-3 `bypass_o`/`init_done_o` 直通，供 CSR 与 L1 的初始化门控使用。
//
// @spec-ref spec/design/microarch/l2_bus.md §2（结构）、§6（通道）、§10（错误）
module openpif_l2_top
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
#(
    parameter int BUSTYPE = 1,          // 0=AXI4, 1=ACE-lite
    parameter int RATIO   = 1,          // CPU:SYS 频率比
    parameter bit ECC_EN  = 1'b1,       // 与 L2_ECC_EN 一致；0 时按无校验运行
    parameter bit CMO_EN  = 1'b1,
    // SI-B1 特性开关（默认全 0 = 与加参数前逐位一致）
    parameter int ID_W       = BUS_ID_W,
    parameter bit WRAP4_EN   = (BUS_WRAP4_EN != 0),
    parameter bit OUT_REG    = (BUS_OUT_REG != 0),
    parameter bit LP_CHAN_EN = (BUS_LP_CHAN_EN != 0),
    // SI-B3 DCP 从口（默认关闭：不例化、端口常量）
    parameter bit DCP_ENABLE     = openpif_params_pkg::DCP_EN,
    parameter int DCP_DATA_WIDTH = openpif_params_pkg::DCP_DATA_W,
    // SI-B6：=1 跳过 L2 上电后台 INIT 扫描（集 §4.3 p37 / §9.1 p74）。
    parameter bit INIT_DISABLE = 1'b0,
    // Phase-1 ACE 一致性骨架总开关（`spec/ip/ace.md`）。默认 0 = 不例化目录/snoop，
    // 新引脚全部 tie 0，与加参数前逐位一致；=1 仅供 Phase-2 起逐级接通。
    parameter bit COH_EN = 1'b0
) (
    input  logic                       clk_i,
    input  logic                       sys_clk_i,
    input  logic                       rst_n_i,
    // SI-B6：L2 上电 INIT 旁路（复位释放前采样）。
    input  logic                       init_disable_i,
    // ---- L1D --------------------------------------------------------------
    input  logic                       l1d_req_valid_i,
    output logic                       l1d_req_ready_o,
    input  logic [2:0]                 l1d_req_op_i,
    input  logic [PA_W-1:0]            l1d_req_addr_i,
    input  logic [255:0]               l1d_req_wdata_i,
    input  logic [31:0]                l1d_req_wstrb_i,
    input  logic [3:0]                 l1d_req_id_i,
    input  logic                       l1d_req_lock_i,
    output logic                       l1d_rsp_valid_o,
    input  logic                       l1d_rsp_ready_i,
    output logic [511:0]               l1d_rsp_rdata_o,
    output logic                       l1d_rsp_err_o,
    output logic                       l1d_rsp_excl_o,
    output logic [3:0]                 l1d_rsp_id_o,
    // ---- L1I --------------------------------------------------------------
    input  logic                       l1i_req_valid_i,
    output logic                       l1i_req_ready_o,
    input  logic [PA_W-1:6]            l1i_req_addr_i,
    input  logic [2:0]                 l1i_req_id_i,
    output logic                       l1i_rsp_valid_o,
    input  logic                       l1i_rsp_ready_i,
    output logic [511:0]               l1i_rsp_rdata_o,
    output logic                       l1i_rsp_err_o,
    output logic [2:0]                 l1i_rsp_id_o,
    // ---- CIU --------------------------------------------------------------
    input  logic                       ciu_req_valid_i,
    output logic                       ciu_req_ready_o,
    input  logic [1:0]                 ciu_req_op_i,
    // I-594：SELF_CMO_ALL 的子操作（th.l2cache.*：0=clean 1=flush 2=invalidate）
    input  logic [1:0]                 ciu_req_subop_i,
    input  logic [PA_W-1:0]            ciu_req_addr_i,
    output logic                       ciu_rsp_valid_o,
    input  logic                       ciu_rsp_ready_i,
    output logic [1:0]                 ciu_rsp_state_o,
    output logic                       ciu_rsp_hit_o,
    output logic [511:0]               ciu_rsp_data_o,
    // ---- 预取控制 ---------------------------------------------------------
    input  logic                       pf_en_i,
    // ---- SYNC -------------------------------------------------------------
    input  logic                       sync_req_i,
    output logic                       sync_ack_o,
    // ---- 状态 / 事件 ------------------------------------------------------
    output logic                       init_done_o,
    output logic                       bypass_o,
    output logic                       busy_o,
    // ---- 低功耗通道（BIU，SYS）-------------------------------------------
    input  logic                       csysreq_i,
    output logic                       csysack_o,
    output logic                       cactive_o,
    output logic                       evt_hit_o,
    output logic                       evt_miss_o,
    output logic                       evt_bank_conflict_o,
    output logic                       evt_mshr_full_o,
    output logic                       evt_refill_o,
    output logic                       evt_wb_err_o,
    output logic                       evt_wb_dirty_o,
    output logic                       evt_ecc_corr_o,
    output logic                       evt_ecc_uncorr_o,
    output logic                       evt_pf_issue_o,
    output logic                       evt_pf_useful_o,
    // ---- 总线错误 ---------------------------------------------------------
    output logic                       err_refill_o,
    output logic                       err_pf_o,
    output logic                       err_wb_o,
    output logic                       err_cmo_o,
    output logic [1:0]                 err_code_o,
    // ---- DCP AXI4 从口（SYS；DCP_EN=0 时输出常量、输入忽略）-------------
    input  logic                       slvif_clk_en_i,
    input  logic [PA_W-1:0]            pad_slvif_araddr,
    input  logic [1:0]                 pad_slvif_arburst,
    input  logic [3:0]                 pad_slvif_arcache,
    input  logic [DCP_ID_W-1:0]        pad_slvif_arid,
    input  logic [7:0]                 pad_slvif_arlen,
    input  logic                       pad_slvif_arlock,
    input  logic [2:0]                 pad_slvif_arprot,
    input  logic [2:0]                 pad_slvif_arsize,
    input  logic                       pad_slvif_aruser,
    input  logic                       pad_slvif_arvalid,
    output logic                       slvif_pad_arready,
    output logic [DCP_DATA_WIDTH-1:0]      slvif_pad_rdata,
    output logic [DCP_ID_W-1:0]        slvif_pad_rid,
    output logic [1:0]                 slvif_pad_rresp,
    output logic                       slvif_pad_rlast,
    output logic                       slvif_pad_rvalid,
    input  logic                       pad_slvif_rready,
    input  logic [PA_W-1:0]            pad_slvif_awaddr,
    input  logic [1:0]                 pad_slvif_awburst,
    input  logic [3:0]                 pad_slvif_awcache,
    input  logic [DCP_ID_W-1:0]        pad_slvif_awid,
    input  logic [7:0]                 pad_slvif_awlen,
    input  logic                       pad_slvif_awlock,
    input  logic [2:0]                 pad_slvif_awprot,
    input  logic [2:0]                 pad_slvif_awsize,
    input  logic                       pad_slvif_awuser,
    input  logic                       pad_slvif_awvalid,
    output logic                       slvif_pad_awready,
    input  logic [DCP_DATA_WIDTH-1:0]      pad_slvif_wdata,
    input  logic [(DCP_DATA_WIDTH/8)-1:0]  pad_slvif_wstrb,
    input  logic                       pad_slvif_wlast,
    input  logic                       pad_slvif_wvalid,
    output logic                       slvif_pad_wready,
    output logic [DCP_ID_W-1:0]        slvif_pad_bid,
    output logic [1:0]                 slvif_pad_bresp,
    output logic                       slvif_pad_bvalid,
    input  logic                       pad_slvif_bready,
    // ---- SYS 域引脚 -------------------------------------------------------
    output logic [ID_W-1:0]        m_arid,
    output logic [PA_W-1:0]            m_araddr,
    output logic [7:0]                 m_arlen,
    output logic [2:0]                 m_arsize,
    output logic [1:0]                 m_arburst,
    output logic                       m_arlock,
    output logic [3:0]                 m_arcache,
    output logic [2:0]                 m_arprot,
    output logic [1:0]                 m_ardomain,
    output logic [3:0]                 m_arsnoop,
    output logic                       m_arvalid,
    input  logic                       m_arready,
    input  logic [ID_W-1:0]        m_rid,
    input  logic [127:0]               m_rdata,
    input  logic [3:0]                 m_rresp,
    input  logic                       m_rlast,
    input  logic                       m_rvalid,
    output logic                       m_rready,
    output logic [ID_W-1:0]        m_awid,
    output logic [PA_W-1:0]            m_awaddr,
    output logic [7:0]                 m_awlen,
    output logic [2:0]                 m_awsize,
    output logic [1:0]                 m_awburst,
    output logic                       m_awlock,
    output logic [3:0]                 m_awcache,
    output logic [2:0]                 m_awprot,
    output logic [2:0]                 m_awbar,
    output logic [1:0]                 m_awdomain,
    output logic [3:0]                 m_awsnoop,
    output logic                       m_awvalid,
    input  logic                       m_awready,
    output logic [127:0]               m_wdata,
    output logic [15:0]                m_wstrb,
    output logic                       m_wlast,
    output logic                       m_wvalid,
    input  logic                       m_wready,
    input  logic [ID_W-1:0]        m_bid,
    input  logic [1:0]                 m_bresp,
    input  logic                       m_bvalid,
    output logic                       m_bready
);


  // ---- L2 ↔ 总线组 ------------------------------------------------------
  logic                       l2_rd_valid, l2_rd_ready;
  logic [PA_W-1:0]            l2_rd_addr;
  logic [ID_W-1:0]            l2_rd_id;
  logic [7:0]                 l2_rd_len;
  logic [1:0]                 l2_rd_burst;
  logic [3:0]                 l2_rd_snoop;
  logic                       l2_rd_lock;
  logic                       l2_wr_valid, l2_wr_ready;
  logic [PA_W-1:0]            l2_wr_addr;
  logic [ID_W-1:0]            l2_wr_id;
  logic [7:0]                 l2_wr_len;
  logic [3:0]                 l2_wr_snoop;
  logic                       l2_wr_lock;
  logic                       l2_w_valid, l2_w_ready;
  logic [127:0]               l2_w_data;
  logic [15:0]                l2_w_strb;
  logic                       l2_w_last;
  logic                       l2_r_valid, l2_r_ready;
  logic [127:0]               l2_r_data;
  logic [3:0]                 l2_r_resp;
  logic                       l2_r_last;
  logic [ID_W-1:0]            l2_r_id;
  logic                       l2_b_valid, l2_b_ready;
  logic [1:0]                 l2_b_resp;
  logic [ID_W-1:0]            l2_b_id;

  logic                       l2_cmo_valid, l2_cmo_ready, l2_cmo_done;
  logic [1:0]                 l2_cmo_op;
  logic [PA_W-1:0]            l2_cmo_addr;

  logic                       l2_bus_sync_req, l2_bus_sync_ack;

  // ---- CIU 前置仲裁：core CMO/snoop 与 DCP 从口共享 L2 的单一 CIU 请求口 ----
  // 同一时刻只允许一个 owner；owner 在请求握手时置位、在响应握手时清除。
  // 这样 L2 的 `ciu_rsp_*` 可以按 owner 无歧义分流（CIU 口无 ID 字段）。
  typedef enum logic [1:0] {
    CIU_OWN_NONE = 2'd0,
    CIU_OWN_CORE = 2'd1,
    CIU_OWN_DCP  = 2'd2
  } ciu_owner_e;

  ciu_owner_e                 ciu_owner_q;
  logic                       l2_ciu_req_valid, l2_ciu_req_ready;
  logic [1:0]                 l2_ciu_req_op;
  logic [1:0]                 l2_ciu_req_subop;
  logic [PA_W-1:0]            l2_ciu_req_addr;
  logic                       l2_ciu_req_wr;
  logic [255:0]               l2_ciu_req_wdata;
  logic [31:0]                l2_ciu_req_wstrb;
  logic                       l2_ciu_rsp_valid, l2_ciu_rsp_ready;
  logic [1:0]                 l2_ciu_rsp_state;
  logic                       l2_ciu_rsp_hit;
  logic [511:0]               l2_ciu_rsp_data;

  // DCP 从口 ↔ CIU（DCP_EN=0 时由 generate 绑定常量）
  logic                       dcp_be_req_valid, dcp_be_req_ready;
  logic                       dcp_be_req_wr;
  logic [PA_W-1:0]            dcp_be_req_addr;
  logic [255:0]               dcp_be_req_wdata;
  logic [31:0]                dcp_be_req_wstrb;
  logic                       dcp_be_rsp_valid, dcp_be_rsp_ready;
  logic [511:0]               dcp_be_rsp_data;
  logic                       dcp_be_rsp_err;
  logic                       dcp_sel;
  logic                       core_sel;

  assign core_sel = (ciu_owner_q == CIU_OWN_NONE) && ciu_req_valid_i;
  assign dcp_sel  = (ciu_owner_q == CIU_OWN_NONE) && !ciu_req_valid_i &&
                    dcp_be_req_valid;
  assign l2_ciu_req_valid = core_sel | dcp_sel;
  assign l2_ciu_req_op    = core_sel ? ciu_req_op_i : L2_CIU_DCP;
  assign l2_ciu_req_subop = ciu_req_subop_i;
  assign l2_ciu_req_addr  = core_sel ? ciu_req_addr_i : dcp_be_req_addr;
  assign l2_ciu_req_wr    = !core_sel && dcp_be_req_wr;
  assign l2_ciu_req_wdata = dcp_be_req_wdata;
  assign l2_ciu_req_wstrb = dcp_be_req_wstrb;

  assign ciu_req_ready_o   = core_sel && l2_ciu_req_ready;
  assign dcp_be_req_ready  = dcp_sel && l2_ciu_req_ready;

  assign l2_ciu_rsp_ready = (ciu_owner_q == CIU_OWN_CORE) ? ciu_rsp_ready_i
                          : (ciu_owner_q == CIU_OWN_DCP)  ? dcp_be_rsp_ready
                                                          : 1'b0;
  assign ciu_rsp_valid_o  = l2_ciu_rsp_valid && (ciu_owner_q == CIU_OWN_CORE);
  assign ciu_rsp_state_o  = l2_ciu_rsp_state;
  assign ciu_rsp_hit_o    = l2_ciu_rsp_hit && (ciu_owner_q == CIU_OWN_CORE);
  assign ciu_rsp_data_o   = l2_ciu_rsp_data;
  // DCP 响应路由：**单驱动**三元，条件是模块参数 `DCP_ENABLE`（不是 pkg 常量 DCP_EN——
  //   后者会绕过实例覆盖，DCP_ENABLE=1 的 TB 会生成从口却没有响应路由）。
  // 历史缺陷（I-211）：模块级 assign 与 g_no_dcp 常量 assign 同时驱动 ⇒ VCS Error-ICSD。
  assign dcp_be_rsp_valid = DCP_ENABLE ? (l2_ciu_rsp_valid && (ciu_owner_q == CIU_OWN_DCP))
                                       : 1'b0;
  assign dcp_be_rsp_data  = DCP_ENABLE ? l2_ciu_rsp_data : '0;
  assign dcp_be_rsp_err   = 1'b0;   // L2 行访问错误按 CMO/写回路径单独上报

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ciu_owner_q <= CIU_OWN_NONE;
    end else if (l2_ciu_req_valid && l2_ciu_req_ready) begin
      ciu_owner_q <= core_sel ? CIU_OWN_CORE : CIU_OWN_DCP;
    end else if (l2_ciu_rsp_valid && l2_ciu_rsp_ready) begin
      ciu_owner_q <= CIU_OWN_NONE;
    end
  end

  openpif_l2 #(
      .ECC_EN       (ECC_EN),
      .CMO_EN       (CMO_EN),
      .ID_W         (ID_W),
      .WRAP4_EN     (WRAP4_EN),
      .INIT_DISABLE (INIT_DISABLE)
  ) u_l2 (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .init_disable_i     (init_disable_i),
      .l1d_req_valid_i    (l1d_req_valid_i),
      .l1d_req_ready_o    (l1d_req_ready_o),
      .l1d_req_op_i       (l1d_req_op_i),
      .l1d_req_addr_i     (l1d_req_addr_i),
      .l1d_req_wdata_i    (l1d_req_wdata_i),
      .l1d_req_wstrb_i    (l1d_req_wstrb_i),
      .l1d_req_id_i       (l1d_req_id_i),
      .l1d_req_lock_i     (l1d_req_lock_i),
      .l1d_rsp_valid_o    (l1d_rsp_valid_o),
      .l1d_rsp_ready_i    (l1d_rsp_ready_i),
      .l1d_rsp_rdata_o    (l1d_rsp_rdata_o),
      .l1d_rsp_err_o      (l1d_rsp_err_o),
      .l1d_rsp_excl_o     (l1d_rsp_excl_o),
      .l1d_rsp_id_o       (l1d_rsp_id_o),
      .l1i_req_valid_i    (l1i_req_valid_i),
      .l1i_req_ready_o    (l1i_req_ready_o),
      .l1i_req_addr_i     (l1i_req_addr_i),
      .l1i_req_id_i       (l1i_req_id_i),
      .l1i_rsp_valid_o    (l1i_rsp_valid_o),
      .l1i_rsp_ready_i    (l1i_rsp_ready_i),
      .l1i_rsp_rdata_o    (l1i_rsp_rdata_o),
      .l1i_rsp_err_o      (l1i_rsp_err_o),
      .l1i_rsp_id_o       (l1i_rsp_id_o),
      .ciu_req_valid_i    (l2_ciu_req_valid),
      .ciu_req_ready_o    (l2_ciu_req_ready),
      .ciu_req_op_i       (l2_ciu_req_op),
      .ciu_req_subop_i    (l2_ciu_req_subop),
      .ciu_req_addr_i     (l2_ciu_req_addr),
      .ciu_req_wr_i       (l2_ciu_req_wr),
      .ciu_req_wdata_i    (l2_ciu_req_wdata),
      .ciu_req_wstrb_i    (l2_ciu_req_wstrb),
      .ciu_rsp_valid_o    (l2_ciu_rsp_valid),
      .ciu_rsp_ready_i    (l2_ciu_rsp_ready),
      .ciu_rsp_state_o    (l2_ciu_rsp_state),
      .ciu_rsp_hit_o      (l2_ciu_rsp_hit),
      .ciu_rsp_data_o     (l2_ciu_rsp_data),
      .pf_en_i            (pf_en_i),
      .bus_rd_valid_o     (l2_rd_valid),
      .bus_rd_ready_i     (l2_rd_ready),
      .bus_rd_addr_o      (l2_rd_addr),
      .bus_rd_id_o        (l2_rd_id),
      .bus_rd_len_o       (l2_rd_len),
      .bus_rd_burst_o     (l2_rd_burst),
      .bus_rd_snoop_o     (l2_rd_snoop),
      .bus_rd_lock_o      (l2_rd_lock),
      .bus_wr_valid_o     (l2_wr_valid),
      .bus_wr_ready_i     (l2_wr_ready),
      .bus_wr_addr_o      (l2_wr_addr),
      .bus_wr_id_o        (l2_wr_id),
      .bus_wr_len_o       (l2_wr_len),
      .bus_wr_snoop_o     (l2_wr_snoop),
      .bus_wr_lock_o      (l2_wr_lock),
      .bus_w_valid_o      (l2_w_valid),
      .bus_w_ready_i      (l2_w_ready),
      .bus_w_data_o       (l2_w_data),
      .bus_w_strb_o       (l2_w_strb),
      .bus_w_last_o       (l2_w_last),
      .bus_r_valid_i      (l2_r_valid),
      .bus_r_ready_o      (l2_r_ready),
      .bus_r_data_i       (l2_r_data),
      .bus_r_resp_i       (l2_r_resp),
      .bus_r_last_i       (l2_r_last),
      .bus_r_id_i         (l2_r_id),
      .bus_b_valid_i      (l2_b_valid),
      .bus_b_ready_o      (l2_b_ready),
      .bus_b_resp_i       (l2_b_resp),
      .bus_b_id_i         (l2_b_id),
      .cmo_valid_o        (l2_cmo_valid),
      .cmo_ready_i        (l2_cmo_ready),
      .cmo_op_o           (l2_cmo_op),
      .cmo_addr_o         (l2_cmo_addr),
      .cmo_done_i         (l2_cmo_done),
      .sync_req_i         (sync_req_i),
      .sync_ack_o         (sync_ack_o),
      .bus_sync_req_o     (l2_bus_sync_req),
      .bus_sync_ack_i     (l2_bus_sync_ack),
      .init_done_o        (init_done_o),
      .bypass_o           (bypass_o),
      .evt_hit_o          (evt_hit_o),
      .evt_miss_o         (evt_miss_o),
      .evt_bank_conflict_o(evt_bank_conflict_o),
      .evt_mshr_full_o    (evt_mshr_full_o),
      .evt_refill_o       (evt_refill_o),
      .evt_wb_err_o       (evt_wb_err_o),
      .evt_wb_dirty_o     (evt_wb_dirty_o),
      .evt_ecc_corr_o     (evt_ecc_corr_o),
      .evt_ecc_uncorr_o   (evt_ecc_uncorr_o),
      .evt_pf_issue_o     (evt_pf_issue_o),
      .evt_pf_useful_o    (evt_pf_useful_o)
  );

  openpif_bus #(
      .BUSTYPE    (BUSTYPE),
      .RATIO      (RATIO),
      .ID_W       (ID_W),
      .WRAP4_EN   (WRAP4_EN),
      .OUT_REG    (OUT_REG),
      .LP_CHAN_EN (LP_CHAN_EN)
  ) u_bus (
      .clk_i          (clk_i),
      .sys_clk_i      (sys_clk_i),
      .rst_n_i        (rst_n_i),
      .rd_valid_i     (l2_rd_valid),
      .rd_ready_o     (l2_rd_ready),
      .rd_addr_i      (l2_rd_addr),
      .rd_id_i        (l2_rd_id),
      .rd_len_i       (l2_rd_len),
      .rd_burst_i     (l2_rd_burst),
      .rd_snoop_i     (l2_rd_snoop),
      .rd_lock_i      (l2_rd_lock),
      .wr_valid_i     (l2_wr_valid),
      .wr_ready_o     (l2_wr_ready),
      .wr_addr_i      (l2_wr_addr),
      .wr_id_i        (l2_wr_id),
      .wr_len_i       (l2_wr_len),
      .wr_snoop_i     (l2_wr_snoop),
      .wr_lock_i      (l2_wr_lock),
      .w_valid_i      (l2_w_valid),
      .w_ready_o      (l2_w_ready),
      .w_data_i       (l2_w_data),
      .w_strb_i       (l2_w_strb),
      .w_last_i       (l2_w_last),
      .r_valid_o      (l2_r_valid),
      .r_ready_i      (l2_r_ready),
      .r_data_o       (l2_r_data),
      .r_resp_o       (l2_r_resp),
      .r_last_o       (l2_r_last),
      .r_id_o         (l2_r_id),
      .b_valid_o      (l2_b_valid),
      .b_ready_i      (l2_b_ready),
      .b_resp_o       (l2_b_resp),
      .b_id_o         (l2_b_id),
      .cmo_valid_i    (l2_cmo_valid),
      .cmo_ready_o    (l2_cmo_ready),
      .cmo_op_i       (l2_cmo_op),
      .cmo_addr_i     (l2_cmo_addr),
      .cmo_done_o     (l2_cmo_done),
      .sync_req_i     (l2_bus_sync_req),
      .sync_ack_o     (l2_bus_sync_ack),
      .idle_o         (busy_o),
      .csysreq_i      (csysreq_i),
      .csysack_o      (csysack_o),
      .cactive_o      (cactive_o),
      .err_refill_o   (err_refill_o),
      .err_pf_o       (err_pf_o),
      .err_wb_o       (err_wb_o),
      .err_cmo_o      (err_cmo_o),
      /* verilator lint_off PINCONNECTEMPTY */
      .err_excl_ok_o  (),
      /* verilator lint_on PINCONNECTEMPTY */
      .err_code_o     (err_code_o),
      .m_arid         (m_arid),
      .m_araddr       (m_araddr),
      .m_arlen        (m_arlen),
      .m_arsize       (m_arsize),
      .m_arburst      (m_arburst),
      .m_arlock       (m_arlock),
      .m_arcache      (m_arcache),
      .m_arprot       (m_arprot),
      .m_ardomain     (m_ardomain),
      .m_arsnoop      (m_arsnoop),
      .m_arvalid      (m_arvalid),
      .m_arready      (m_arready),
      .m_rid          (m_rid),
      .m_rdata        (m_rdata),
      .m_rresp        (m_rresp),
      .m_rlast        (m_rlast),
      .m_rvalid       (m_rvalid),
      .m_rready       (m_rready),
      .m_awid         (m_awid),
      .m_awaddr       (m_awaddr),
      .m_awlen        (m_awlen),
      .m_awsize       (m_awsize),
      .m_awburst      (m_awburst),
      .m_awlock       (m_awlock),
      .m_awcache      (m_awcache),
      .m_awprot       (m_awprot),
      .m_awbar        (m_awbar),
      .m_awdomain     (m_awdomain),
      .m_awsnoop      (m_awsnoop),
      .m_awvalid      (m_awvalid),
      .m_awready      (m_awready),
      .m_wdata        (m_wdata),
      .m_wstrb        (m_wstrb),
      .m_wlast        (m_wlast),
      .m_wvalid       (m_wvalid),
      .m_wready       (m_wready),
      .m_bid          (m_bid),
      .m_bresp        (m_bresp),
      .m_bvalid       (m_bvalid),
      .m_bready       (m_bready)
  );


  // =========================================================================
  // DCP 从口（SI-B3）
  // =========================================================================
  // DCP_EN=0（默认）时整个从口不生成：AXI 输出保持确定常量（ready=0 反压、
  // valid=0），输入进 reduction 防止 lint 未用告警。DCP_EN=1 时从口挂在 L2 CIU
  // 的第二个 owner 上（见上方 CIU 前置仲裁）。
  generate
    if (DCP_ENABLE) begin : g_dcp
      openpif_dcp_slave #(
          .DATA_W (DCP_DATA_WIDTH),
          .ADDR_W (PA_W),
          .ID_W   (DCP_ID_W),
          .OSTD   (8)
      ) u_dcp (
          .clk_i        (clk_i),
          .rst_n_i      (rst_n_i),
          .s_arid       (pad_slvif_arid),
          .s_araddr     (pad_slvif_araddr),
          .s_arlen      (pad_slvif_arlen),
          .s_arsize     (pad_slvif_arsize),
          .s_arburst    (pad_slvif_arburst),
          .s_arlock     (pad_slvif_arlock),
          .s_arcache    (pad_slvif_arcache),
          .s_arprot     (pad_slvif_arprot),
          .s_aruser     (pad_slvif_aruser),
          .s_arvalid    (pad_slvif_arvalid),
          .s_arready    (slvif_pad_arready),
          .s_rdata      (slvif_pad_rdata),
          .s_rid        (slvif_pad_rid),
          .s_rresp      (slvif_pad_rresp),
          .s_rlast      (slvif_pad_rlast),
          .s_rvalid     (slvif_pad_rvalid),
          .s_rready     (pad_slvif_rready),
          .s_awid       (pad_slvif_awid),
          .s_awaddr     (pad_slvif_awaddr),
          .s_awlen      (pad_slvif_awlen),
          .s_awsize     (pad_slvif_awsize),
          .s_awburst    (pad_slvif_awburst),
          .s_awlock     (pad_slvif_awlock),
          .s_awcache    (pad_slvif_awcache),
          .s_awprot     (pad_slvif_awprot),
          .s_awuser     (pad_slvif_awuser),
          .s_awvalid    (pad_slvif_awvalid),
          .s_awready    (slvif_pad_awready),
          .s_wdata      (pad_slvif_wdata),
          .s_wstrb      (pad_slvif_wstrb),
          .s_wlast      (pad_slvif_wlast),
          .s_wvalid     (pad_slvif_wvalid),
          .s_wready     (slvif_pad_wready),
          .s_bid        (slvif_pad_bid),
          .s_bresp      (slvif_pad_bresp),
          .s_bvalid     (slvif_pad_bvalid),
          .s_bready     (pad_slvif_bready),
          .be_req_valid (dcp_be_req_valid),
          .be_req_ready (dcp_be_req_ready),
          .be_req_wr    (dcp_be_req_wr),
          .be_req_addr  (dcp_be_req_addr),
          .be_req_wdata (dcp_be_req_wdata),
          .be_req_wstrb (dcp_be_req_wstrb),
          .be_rsp_valid (dcp_be_rsp_valid),
          .be_rsp_ready (dcp_be_rsp_ready),
          .be_rsp_data  (dcp_be_rsp_data),
          .be_rsp_err   (dcp_be_rsp_err)
      );
      // 同步整数比时钟下 clk_en 仅作集成就绪指示，本实现不门控协议逻辑。
      logic unused_slvif_clk_en;
      assign unused_slvif_clk_en = slvif_clk_en_i;
    end else begin : g_no_dcp
      assign dcp_be_req_valid = 1'b0;
      assign dcp_be_req_wr    = 1'b0;
      assign dcp_be_req_addr  = '0;
      assign dcp_be_req_wdata = '0;
      assign dcp_be_req_wstrb = '0;
      // dcp_be_rsp_valid/data/err 由模块级单驱动三元（DCP_ENABLE 条件）驱动；
      // dcp_be_rsp_ready 在 DCP_ENABLE=0 时是纯输入，绑 0。
      assign dcp_be_rsp_ready = 1'b0;

      assign slvif_pad_arready = 1'b0;
      assign slvif_pad_rdata   = '0;
      assign slvif_pad_rid     = '0;
      assign slvif_pad_rresp   = 2'b00;
      assign slvif_pad_rlast   = 1'b0;
      assign slvif_pad_rvalid  = 1'b0;
      assign slvif_pad_awready = 1'b0;
      assign slvif_pad_wready  = 1'b0;
      assign slvif_pad_bid     = '0;
      assign slvif_pad_bresp   = 2'b00;
      assign slvif_pad_bvalid  = 1'b0;

      logic unused_dcp_in;
      assign unused_dcp_in = &{1'b0, slvif_clk_en_i,
                               pad_slvif_araddr, pad_slvif_arburst,
                               pad_slvif_arcache, pad_slvif_arid,
                               pad_slvif_arlen, pad_slvif_arlock,
                               pad_slvif_arprot, pad_slvif_arsize,
                               pad_slvif_aruser, pad_slvif_arvalid,
                               pad_slvif_rready, pad_slvif_awaddr,
                               pad_slvif_awburst, pad_slvif_awcache,
                               pad_slvif_awid, pad_slvif_awlen,
                               pad_slvif_awlock, pad_slvif_awprot,
                               pad_slvif_awsize, pad_slvif_awuser,
                               pad_slvif_awvalid, pad_slvif_wdata,
                               pad_slvif_wstrb, pad_slvif_wlast,
                               pad_slvif_wvalid, pad_slvif_bready,
                               dcp_be_req_ready, dcp_be_rsp_valid,
                               dcp_be_rsp_ready, dcp_be_rsp_data,
                               dcp_be_rsp_err};
    end
  endgenerate

  // =========================================================================
  // Phase-1 ACE 一致性骨架（`spec/ip/ace.md`；COH_EN=0 为默认）
  // =========================================================================
  // COH_EN=1 时例化 fabric 侧 AC/CR/CD snoop 通道（`openpif_bus_ace_snoop`）与
  // L2 侧一致性目录（`openpif_l2_coh_dir`），二者经 `snp_req_*` / `snp_rsp_*` 直连。
  //
  // Phase-1 **不接任何数据面**：
  //   * AC 输入在本子系统内 tie 0，CR/CD 不引出——Phase-2 由 SoC 集成任务把
  //     AC/CR/CD 提升为 l2_top 引脚并接到 fabric 的 snoop filter / RN-F 口；
  //   * 目录的 tag 侧（lk_*/upd_*）与 hit/dirty/block 未接——Phase-2 接 tag_bank
  //     的命中/分配/写回事件；
  //   * 两个模块本体都只做 tie-off，COH_EN=1 会在仿真里 $error（协议未实现）。
  //
  // COH_EN=0（默认）：整段不例化、不产生任何逻辑，端口与时序与加参数前逐位一致。
  generate
    if (COH_EN) begin : g_coh
      logic            snp_req_valid;
      logic            snp_req_ready;
      logic [PA_W-1:0] snp_req_addr;
      logic [3:0]      snp_req_snoop;
      logic            snp_rsp_valid;
      logic            snp_rsp_ready;
      logic [4:0]      snp_rsp_resp;
      logic            snp_rsp_data_valid;
      logic [127:0]    snp_rsp_data;
      logic            snp_rsp_data_last;

      openpif_bus_ace_snoop #(
          .COH_EN (COH_EN)
      ) u_ace_snoop (
          .clk_i                (clk_i),
          .rst_n_i              (rst_n_i),
          // AC 在子系统内未引出（Phase-2 接 fabric）
          .ac_valid_i           (1'b0),
          .ac_ready_o           (),
          .ac_addr_i            ('0),
          .ac_snoop_i           ('0),
          .ac_prot_i            ('0),
          .ac_id_i              ('0),
          .cr_valid_o           (),
          .cr_ready_i           (1'b0),
          .cr_resp_o            (),
          .cd_valid_o           (),
          .cd_ready_i           (1'b0),
          .cd_data_o            (),
          .cd_last_o            (),
          .snp_req_valid_o      (snp_req_valid),
          .snp_req_ready_i      (snp_req_ready),
          .snp_req_addr_o       (snp_req_addr),
          .snp_req_snoop_o      (snp_req_snoop),
          .snp_rsp_valid_i      (snp_rsp_valid),
          .snp_rsp_ready_o      (snp_rsp_ready),
          .snp_rsp_resp_i       (snp_rsp_resp),
          .snp_rsp_data_valid_i (snp_rsp_data_valid),
          .snp_rsp_data_i       (snp_rsp_data),
          .snp_rsp_data_last_i  (snp_rsp_data_last)
      );

      openpif_l2_coh_dir #(
          .COH_EN (COH_EN)
      ) u_coh_dir (
          .clk_i                (clk_i),
          .rst_n_i              (rst_n_i),
          // tag 侧未接（Phase-2 接 tag_bank）
          .lk_valid_i           (1'b0),
          .lk_ready_o           (),
          .lk_addr_i            ('0),
          .lk_hit_o             (),
          .lk_state_o           (),
          .lk_sharers_o         (),
          .upd_valid_i          (1'b0),
          .upd_ready_o          (),
          .upd_addr_i           ('0),
          .upd_inval_i          (1'b0),
          .upd_state_i          ('0),
          .upd_sharers_i        ('0),
          .snp_req_valid_i      (snp_req_valid),
          .snp_req_ready_o      (snp_req_ready),
          .snp_req_addr_i       (snp_req_addr),
          .snp_req_snoop_i      (snp_req_snoop),
          .snp_rsp_valid_o      (snp_rsp_valid),
          .snp_rsp_ready_i      (snp_rsp_ready),
          .snp_rsp_resp_o       (snp_rsp_resp),
          .snp_rsp_data_valid_o (snp_rsp_data_valid),
          .snp_rsp_data_o       (snp_rsp_data),
          .snp_rsp_data_last_o  (snp_rsp_data_last),
          .hit_o                (),
          .dirty_o              (),
          .block_o              ()
      );
    end
  endgenerate

endmodule
