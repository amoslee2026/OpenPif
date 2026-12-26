// openpif_dbg_top.sv — 调试子系统顶层：JTAG 引脚 → DTM(TAP/DMI) → CDC → DM/APB → hart hook
//
// DMI 去向由 `DMI_APB_EN` 选择（REQ-DBG-02）：
//   0（默认）：CDC → 片内 openpif_dm，行为与既有实现逐位相同；APB 端口恒 0。
//   1        ：CDC → openpif_dmi_apb → 片外 APB Master（tdt_dmi_*），片内 DM 不再接收
//              JTAG 事务；`DMI_APB_PORTS` 配置 APB 端口数（1–32）。
//
// 这是 `openpif_cluster` 内部例化的调试壳（每 cluster 1 个）。core_top 侧已经实现
// dcsr/dpc + GPR/CSR 抽象访问口 + PB 取指注入口，本模块把 DM 侧的全部 hook 引到端口上
// （与 spec/design/mas_dm.md §4 的契约同名同宽），并另引两份旧桩副本便于回退接线：
//
//   o_core_dbg_req  → openpif_core_top.dbg_req_i   （WFI 唤醒；dbg 请求也算唤醒源）
//   o_core_dbg_halt → openpif_core_top.dbg_halt_i  （core 侧空桩，仅兼容保留）
//
// hook 接线（`openpif_cluster` 已按此实现，见该文件的 g_dbg / g_dbg_fan）：
//   hart0（DM 选中 hart）：25 个 hook 全接 ——
//     i_hart_halted/i_hart_dbg_mode/i_hart_halt_cause/i_hart_dpc/i_hart_dcsr_prv/
//     i_hart_dcsr_step = core_top 的 dbg_*_o；i_hart_reg_* = dbg_reg_rsp/err/rdata；
//     i_hart_pb_* = dbg_pb_idx/done/err；o_hart_* = core_top 的同名输入。
//   hart1..DBG_HARTS-1：只接 o_hart_halt_req / o_hart_resume_req / o_hart_resethaltreq
//     （停机组广播）与 hartreset；抽象访问/PB/step/状态回灌只对 hart0。
//   hart >= DBG_HARTS：hook 全 tie 0。
// `o_hart_unmatched` 仍可用于观测「halt 请求未被 hart 响应」的拍数（集成期自检）。
//
// 时钟域（INT §5.2）
//   `USE_SYSAPB=0`（缺省）：DTM/DMI CDC/DM 全部挂 `clk`/`rst_n`，行为与既有实现逐位
//   相同；`sys_apb_clk_i`/`sys_apb_rst_n_i` 不参与逻辑。
//   `USE_SYSAPB=1`：DM 改挂 `sys_apb_clk_i`/`sys_apb_rst_n_i`（手册：sys_apb_clk 驱动
//   cluster level DM），DMI 请求/响应仍由 `openpif_dtm_dmi_cdc` 的两级同步器跨 tclk↔APB，
//   因此 DM 及其 hart hook 输出整体属于 APB 域；`o_hart_unmatched` 计数仍在 `clk` 域。
//
// @spec-ref spec/design/mas_debug.md §1/§3/§4
//           inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §4.3、§5.2
module openpif_dbg_top
  import openpif_dm_pkg::*;
#(
    parameter int          PROGBUF_SIZE = 2,
    parameter logic [31:0] COMPID       = 32'hB6F0_0001,
    parameter int          CMD_TIMEOUT  = 1024,
    parameter logic        SEC_DBG_EN   = 1'b1,
    parameter logic [31:0] IDCODE       = 32'h1C92_06DB,
    parameter int          UNMATCH_W    = 32,
    parameter logic        USE_SYSAPB   = 1'b0,
    // DMI → APB Master（REQ-DBG-02）：0 = DTM→CDC→片内 DM（既有行为，逐位不变）；
    // 1 = DTM→CDC→APB Master（外部 cluster DM），片内 DM 不再接收 JTAG 事务。
    parameter logic        DMI_APB_EN   = 1'b0,
    // 端口数 1–32（openpif_dmi_apb 的端口号 5 bit）；dbg_top 只从 addr[9:7] 选 8 个。
    parameter int          DMI_APB_PORTS = 1
) (
    // ---- JTAG 5 线（UM §13.1）-------------------------------------------
    input  logic        tclk,
    input  logic        trst_n,
    input  logic        tms,
    input  logic        tdi,
    output logic        tdo,
    // ---- core 时钟/复位 ---------------------------------------------------
    input  logic        clk,
    input  logic        rst_n,
    // ---- APB 时钟/复位（USE_SYSAPB=1 时驱动 DM；否则忽略）-----------------
    /* verilator lint_off UNUSEDSIGNAL */
    // 说明：USE_SYSAPB=0 时两端口不参与逻辑。
    input  logic        sys_apb_clk_i,
    input  logic        sys_apb_rst_n_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // ---- DMI APB Master（INT §8.1.2；DMI_APB_EN=0 时恒 0/不消费）---------
    /* verilator lint_off UNUSEDSIGNAL */
    output logic [DMI_APB_PORTS-1:0]      dmi_psel,
    output logic                          dmi_penable,
    output logic                          dmi_pwrite,
    output logic [11:0]                   dmi_paddr,
    output logic [31:0]                   dmi_pwdata,
    input  logic [DMI_APB_PORTS-1:0]      dmi_pready,
    input  logic [DMI_APB_PORTS-1:0]      dmi_pslverr,
    input  logic [DMI_APB_PORTS*32-1:0]   dmi_prdata,
    /* verilator lint_on UNUSEDSIGNAL */
    // ---- 到 hart：控制/状态（同 mas_dm.md §4.1）--------------------------
    output logic        o_hart_halt_req,
    output logic        o_hart_resume_req,
    output logic        o_hart_step,
    output logic        o_hart_resethaltreq,
    output logic        o_ndmreset,
    output logic        o_hartreset,
    // ---- 到 hart：抽象寄存器访问（§4.2）---------------------------------
    output logic        o_hart_reg_vld,
    output logic        o_hart_reg_wr,
    output logic        o_hart_reg_is_csr,
    output logic [15:0] o_hart_reg_addr,
    output logic [63:0] o_hart_reg_wdata,
    output logic [1:0]  o_hart_reg_size,
    input  logic        i_hart_reg_rsp_vld,
    input  logic        i_hart_reg_err,
    input  logic [63:0] i_hart_reg_rdata,
    // ---- 到 hart：PB / ITR 取指注入（§4.3）------------------------------
    output logic        o_hart_pb_vld,
    output logic [31:0] o_hart_pb_insn,
    output logic        o_hart_pb_itr,
    input  logic [3:0]  i_hart_pb_idx,
    input  logic        i_hart_pb_done,
    input  logic        i_hart_pb_err,
    // ---- hart 状态（§4.1）------------------------------------------------
    input  logic        i_hart_halted,
    input  logic        i_hart_dbg_mode,
    input  logic [3:0]  i_hart_halt_cause,
    input  logic [63:0] i_hart_dpc,
    input  logic [1:0]  i_hart_dcsr_prv,
    input  logic        i_hart_dcsr_step,
    // ---- core_top 现有两条桩的直连副本 -----------------------------------
    output logic        o_core_dbg_req,
    output logic        o_core_dbg_halt,
    output logic        o_core_dbg_resume,
    // ---- 观测 -------------------------------------------------------------
    output logic [3:0]  o_hart_halt_cause,
    output logic [63:0] o_hart_dpc,
    output logic [1:0]  o_hart_prv,
    output logic [UNMATCH_W-1:0] o_hart_unmatched
);

  // ---- DM 时钟域选择（USE_SYSAPB=0 时与既有连线逐位相同）-----------------
  logic dm_clk;
  logic dm_rst_n;

  generate
    if (USE_SYSAPB) begin : g_sysapb
      assign dm_clk   = sys_apb_clk_i;
      assign dm_rst_n = sys_apb_rst_n_i;
    end else begin : g_coreclk
      assign dm_clk   = clk;
      assign dm_rst_n = rst_n;
    end
  endgenerate

  // ---- DTM ⇄ DM 的 DMI 通道 ----------------------------------------------
  logic        dmi_req_vld_t;
  logic [1:0]  dmi_req_op_t;
  logic [9:0]  dmi_req_addr_t;
  logic [31:0] dmi_req_data_t;
  logic        dmi_busy_t;
  logic        dmi_rsp_vld_t;
  logic [1:0]  dmi_rsp_op_t;
  logic [31:0] dmi_rsp_data_t;

  logic        dmi_req_vld_c;
  logic [1:0]  dmi_req_op_c;
  logic [9:0]  dmi_req_addr_c;
  logic [31:0] dmi_req_data_c;
  logic        dmi_rsp_vld_c;
  logic [1:0]  dmi_rsp_op_c;
  logic [31:0] dmi_rsp_data_c;

  // DMI 汇聚：DMI_APB_EN=0 → 片内 DM；=1 → APB Master（片内 DM 输入恒 0）。
  logic        dm_dmi_req_vld;
  logic [1:0]  dm_dmi_req_op;
  logic [9:0]  dm_dmi_req_addr;
  logic [31:0] dm_dmi_req_data;
  logic        dm_dmi_rsp_vld;
  logic [1:0]  dm_dmi_rsp_op;
  logic [31:0] dm_dmi_rsp_data;

  logic        apb_rsp_vld;
  logic [1:0]  apb_rsp_op;
  logic [31:0] apb_rsp_data;

  openpif_dtm #(.IDCODE(IDCODE)) u_dtm (
      .tclk           (tclk),
      .trst_n         (trst_n),
      .tms            (tms),
      .tdi            (tdi),
      .tdo            (tdo),
      .o_dmi_req_vld  (dmi_req_vld_t),
      .o_dmi_req_op   (dmi_req_op_t),
      .o_dmi_req_addr (dmi_req_addr_t),
      .o_dmi_req_data (dmi_req_data_t),
      .i_dmi_busy     (dmi_busy_t),
      .i_dmi_rsp_vld  (dmi_rsp_vld_t),
      .i_dmi_rsp_op   (dmi_rsp_op_t),
      .i_dmi_rsp_data (dmi_rsp_data_t)
  );

  openpif_dtm_dmi_cdc u_cdc (
      .tclk        (tclk),
      .trst_n      (trst_n),
      .i_req_vld   (dmi_req_vld_t),
      .i_req_op    (dmi_req_op_t),
      .i_req_addr  (dmi_req_addr_t),
      .i_req_data  (dmi_req_data_t),
      .o_busy      (dmi_busy_t),
      .o_rsp_vld   (dmi_rsp_vld_t),
      .o_rsp_op    (dmi_rsp_op_t),
      .o_rsp_data  (dmi_rsp_data_t),
      .clk         (dm_clk),
      .rst_n       (dm_rst_n),
      .o_req_vld   (dmi_req_vld_c),
      .o_req_op    (dmi_req_op_c),
      .o_req_addr  (dmi_req_addr_c),
      .o_req_data  (dmi_req_data_c),
      .i_rsp_vld   (dmi_rsp_vld_c),
      .i_rsp_op    (dmi_rsp_op_c),
      .i_rsp_data  (dmi_rsp_data_c)
  );

  // ---- DMI 汇聚：JTAG 事务的去向 ------------------------------------------
  generate
    if (DMI_APB_EN) begin : g_dmi_apb
      // 端口号取 DMI 地址高 3 bit（0.13.2 DM 寄存器只用 addr[6:0]）；10-bit DMI 下
      // 最多寻址 8 个 APB 端口。
      logic [4:0] apb_port_idx;
      assign apb_port_idx = {2'b00, dmi_req_addr_c[9:7]};

      openpif_dmi_apb #(.N_PORTS(DMI_APB_PORTS)) u_dmi_apb (
          .clk            (dm_clk),
          .rst_n          (dm_rst_n),
          .i_dmi_req_vld  (dmi_req_vld_c),
          .i_dmi_req_op   (dmi_req_op_c),
          .i_dmi_req_addr (dmi_req_addr_c),
          .i_dmi_req_data (dmi_req_data_c),
          .i_port_idx     (apb_port_idx),
          .o_dmi_rsp_vld  (apb_rsp_vld),
          .o_dmi_rsp_op   (apb_rsp_op),
          .o_dmi_rsp_data (apb_rsp_data),
          .o_psel         (dmi_psel),
          .o_penable      (dmi_penable),
          .o_pwrite       (dmi_pwrite),
          .o_paddr        (dmi_paddr),
          .o_pwdata       (dmi_pwdata),
          .i_pready       (dmi_pready),
          .i_pslverr      (dmi_pslverr),
          .i_prdata       (dmi_prdata)
      );
    end else begin : g_dmi_local
      assign apb_rsp_vld  = 1'b0;
      assign apb_rsp_op   = 2'b00;
      assign apb_rsp_data = 32'd0;
      assign dmi_psel     = '0;
      assign dmi_penable  = 1'b0;
      assign dmi_pwrite   = 1'b0;
      assign dmi_paddr    = 12'd0;
      assign dmi_pwdata   = 32'd0;
    end
  endgenerate

  // APB 模式下片内 DM 不接收 JTAG 事务（其 hart hook 保持空闲/由 SYSAPB 另接）。
  assign dm_dmi_req_vld  = DMI_APB_EN ? 1'b0      : dmi_req_vld_c;
  assign dm_dmi_req_op   = DMI_APB_EN ? 2'b00     : dmi_req_op_c;
  assign dm_dmi_req_addr = DMI_APB_EN ? 10'd0     : dmi_req_addr_c;
  assign dm_dmi_req_data = DMI_APB_EN ? 32'd0     : dmi_req_data_c;

  assign dmi_rsp_vld_c = DMI_APB_EN ? apb_rsp_vld  : dm_dmi_rsp_vld;
  assign dmi_rsp_op_c  = DMI_APB_EN ? apb_rsp_op   : dm_dmi_rsp_op;
  assign dmi_rsp_data_c= DMI_APB_EN ? apb_rsp_data : dm_dmi_rsp_data;

  openpif_dm #(
      .PROGBUF_SIZE (PROGBUF_SIZE),
      .COMPID       (COMPID),
      .CMD_TIMEOUT  (CMD_TIMEOUT),
      .SEC_DBG_EN   (SEC_DBG_EN)
  ) u_dm (
      .clk                (dm_clk),
      .rst_n              (dm_rst_n),
      .i_dmi_req_vld      (dm_dmi_req_vld),
      .i_dmi_req_op       (dm_dmi_req_op),
      .i_dmi_req_addr     (dm_dmi_req_addr),
      .i_dmi_req_data     (dm_dmi_req_data),
      .o_dmi_rsp_vld      (dm_dmi_rsp_vld),
      .o_dmi_rsp_op       (dm_dmi_rsp_op),
      .o_dmi_rsp_data     (dm_dmi_rsp_data),
      .o_hart_halt_req    (o_hart_halt_req),
      .o_hart_resume_req  (o_hart_resume_req),
      .o_hart_step        (o_hart_step),
      .o_hart_resethaltreq(o_hart_resethaltreq),
      .o_ndmreset         (o_ndmreset),
      .o_hartreset        (o_hartreset),
      .o_hart_reg_vld     (o_hart_reg_vld),
      .o_hart_reg_wr      (o_hart_reg_wr),
      .o_hart_reg_is_csr  (o_hart_reg_is_csr),
      .o_hart_reg_addr    (o_hart_reg_addr),
      .o_hart_reg_wdata   (o_hart_reg_wdata),
      .o_hart_reg_size    (o_hart_reg_size),
      .i_hart_reg_rsp_vld (i_hart_reg_rsp_vld),
      .i_hart_reg_err     (i_hart_reg_err),
      .i_hart_reg_rdata   (i_hart_reg_rdata),
      .o_hart_pb_vld      (o_hart_pb_vld),
      .o_hart_pb_insn     (o_hart_pb_insn),
      .o_hart_pb_itr      (o_hart_pb_itr),
      .i_hart_pb_idx      (i_hart_pb_idx),
      .i_hart_pb_done     (i_hart_pb_done),
      .i_hart_pb_err      (i_hart_pb_err),
      .i_hart_halted      (i_hart_halted),
      .i_hart_dbg_mode    (i_hart_dbg_mode),
      .i_hart_halt_cause  (i_hart_halt_cause),
      .i_hart_dpc         (i_hart_dpc),
      .i_hart_dcsr_prv    (i_hart_dcsr_prv),
      .i_hart_dcsr_step   (i_hart_dcsr_step),
      .o_hart_halt_cause  (o_hart_halt_cause),
      .o_hart_dpc         (o_hart_dpc),
      .o_hart_prv         (o_hart_prv)
  );

  // ---- core_top 现有桩的直连（halt 请求也当唤醒源）-----------------------
  assign o_core_dbg_req    = o_hart_halt_req | o_hart_resume_req;
  assign o_core_dbg_halt   = o_hart_halt_req;
  assign o_core_dbg_resume = o_hart_resume_req;

  // ---- "halt 请求未被 hart 响应"的拍数（core 侧 hook 缺失的证据）--------
  // APB 模式下 halt_req 来自 APB 域、halted 来自 hart 域，计数在 clk 域：
  // 两个单 bit 先各做 2 级同步；缺省模式同域直连（逐位不变）。
  logic halt_req_cnt;
  logic halted_cnt;

  generate
    if (USE_SYSAPB) begin : g_unmatched_sync
      (* ASYNC_REG = "true" *) logic [1:0] halt_sync_q;
      (* ASYNC_REG = "true" *) logic [1:0] halted_sync_q;

      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
          halt_sync_q   <= 2'b00;
          halted_sync_q <= 2'b00;
        end else begin
          halt_sync_q   <= {halt_sync_q[0], o_hart_halt_req};
          halted_sync_q <= {halted_sync_q[0], i_hart_halted};
        end
      end

      assign halt_req_cnt = halt_sync_q[1];
      assign halted_cnt   = halted_sync_q[1];
    end else begin : g_unmatched_direct
      assign halt_req_cnt = o_hart_halt_req;
      assign halted_cnt   = i_hart_halted;
    end
  endgenerate

  logic [UNMATCH_W-1:0] unmatched_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      unmatched_q <= '0;
    end else if (halt_req_cnt && !halted_cnt) begin
      if (unmatched_q != {UNMATCH_W{1'b1}}) unmatched_q <= unmatched_q + 1'b1;
    end
  end

  assign o_hart_unmatched = unmatched_q;

endmodule
