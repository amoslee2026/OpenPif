// =============================================================================
// 文件: rtl/csr/openpif_zone_auth.sv
// 模块: openpif_zone_auth — TEE 总线鉴权（mdbgen / zdbgen 按 Zone 门控）
//
// 职责
//   在 fabric 侧对「谁在哪个 Zone 发起的总线访问」做安全鉴权：
//     * 调试口访问（`req_dbg_i=1`，DM/DCP/SLVIF 发起）：只有当前 Zone 的安全
//       使能打开（`dbg_sec_en = pad_cpu_mdbgen | pad_cpu_zdbgen[zoneid]`）才放行；
//       否则拦下该笔访问，并由调用方回 DECERR。
//     * S/U 态普通访问（`AUTH_EN=1` 时）：同样要求 `dbg_sec_en=1`，用于把
//       「未授权 Zone」整体降权（Zone 关掉安全使能后不能在总线上发起访问）。
//     * M 态（可信固件 TF）**恒放行**：与 PMP 的 M 态旁路同口径（手册 §9.3.1
//       「只有 M 模式才有权限配置 PMP」，TF 负责整个安全模型）。
//   拒绝事件粘滞记录（可写到 SoC 复位控制器，与 `pic_pad_par_violation` 同类）。
//
// 鉴权式（与 core_top 内 `dbg_sec_en` 逐字一致，避免两处语义分叉）:
//     dbg_sec_en = mdbgen_i | zdbgen_i[zoneid_i]
//   `zdbgen_i` 为 16 bit（手册表 4.10），按 `zoneid[3:0]` 选位；超出 16 的
//   Zone ID 在 `ZONE_W>4` 时按低 4 bit 选位（WARL）。
//
// 配置窗口（字节偏移；M 态寄存器面，由系统总线译码驱动）
//   0x00 CTRL      R/W  [0]=AUTH_EN（S/U 普通访问鉴权） [1]=DBG_EN（调试口鉴权）
//   0x08 STATUS    R/W  [0]=VIOL（粘滞，写 1 清）
//   0x10 DENY_ADDR RO   最近一次被拒访问的物理地址
//   0x18 DENY_INFO RO   {zoneid[7:0], priv[1:0], wr, dbg, reason[1:0]}
//   复位后 CTRL=0：两个鉴权都关闭 ⇒ 接上本模块不改变既有行为；TF 显式打开。
//
// 时序: 判定纯组合（与 AR/AW 握手同拍）；STATUS/LOG 在时钟沿更新。
//
// @spec-ref inputs_docs/user_manual_r3s1/user_manual_r3s1.md §9.3.4（安全调试）
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §4.9（表 4.10）
// =============================================================================

module openpif_zone_auth
  import openpif_params_pkg::*;
#(
    // Zone 属性位宽（与 `core(x)_pad_zoneid[3:0]` 一致）。
    parameter int unsigned ZONE_W = 4,
    // 被拒访问的响应码（2'b10=SLVERR，2'b11=DECERR）。
    parameter logic [1:0] DENY_RESP = 2'b11
) (
    input  logic                  clk,
    input  logic                  rst_n,

    // ---- 请求属性（与 AR/AW 握手同拍）-----------------------------------
    input  logic [ZONE_W-1:0]     zoneid_i,
    input  logic [1:0]            priv_i,      // 2'b11=M / 2'b01=S / 其他=U
    input  logic                  req_vld_i,
    input  logic                  req_wr_i,
    input  logic                  req_dbg_i,   // 1 = 调试口（DM/DCP）发起
    input  logic [PA_W-1:0]       addr_i,

    // ---- TEE 安全使能（pad 层）------------------------------------------
    input  logic                  mdbgen_i,
    input  logic [15:0]           zdbgen_i,

    // ---- 配置窗口（M 态）------------------------------------------------
    input  logic                  cfg_wr_i,
    input  logic [11:0]           cfg_addr_i,
    input  logic [63:0]           cfg_wdata_i,
    output logic [63:0]           cfg_rdata_o,

    // ---- 判定结果 -------------------------------------------------------
    output logic                  dbg_sec_en_o,
    output logic                  deny_o,
    output logic                  allow_o,
    output logic [1:0]            resp_o,        // 拒绝时 = DENY_RESP，否则 OKAY
    output logic [1:0]            deny_reason_o, // bit0=调试口未授权 bit1=S/U 未授权
    output logic                  viol_o         // 粘滞违规（接 SoC 复位控制器）
);

  localparam logic [11:0] CFG_CTRL   = 12'h000;
  localparam logic [11:0] CFG_STATUS = 12'h008;
  localparam logic [11:0] CFG_DADDR  = 12'h010;
  localparam logic [11:0] CFG_DINFO  = 12'h018;

  logic [1:0]  ctrl_q;        // [0]=AUTH_EN [1]=DBG_EN
  logic        viol_q;
  logic [PA_W-1:0] deny_addr_q;
  logic [15:0] deny_info_q;

  // ---------------------------------------------------------------------------
  // 安全使能（与 core_top `dbg_sec_en` 同式）
  // ---------------------------------------------------------------------------
  logic [3:0] zone_idx;
  assign zone_idx   = zoneid_i[3:0];          // 低 4 bit 选 zdbgen 位（WARL）
  assign dbg_sec_en_o = mdbgen_i | zdbgen_i[zone_idx];

  // ---------------------------------------------------------------------------
  // 判定
  // ---------------------------------------------------------------------------
  logic is_m, auth_on, deny_c;
  assign is_m   = (priv_i == 2'b11);
  assign auth_on = (req_dbg_i && ctrl_q[1]) || (!req_dbg_i && !is_m && ctrl_q[0]);

  always_comb begin
    deny_c        = 1'b0;
    deny_reason_o = 2'b00;
    if (req_vld_i && auth_on && !dbg_sec_en_o) begin
      deny_c        = 1'b1;
      deny_reason_o = req_dbg_i ? 2'b01 : 2'b10;
    end
  end

  assign deny_o  = deny_c;
  assign allow_o = req_vld_i && !deny_c;
  assign resp_o  = deny_c ? DENY_RESP : 2'b00;

  // ---------------------------------------------------------------------------
  // 粘滞记录 / 配置窗口
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ctrl_q      <= 2'b00;
      viol_q      <= 1'b0;
      deny_addr_q <= '0;
      deny_info_q <= '0;
    end else begin
      if (cfg_wr_i) begin
        if (cfg_addr_i == CFG_CTRL)   ctrl_q <= cfg_wdata_i[1:0];
        if (cfg_addr_i == CFG_STATUS) viol_q <= viol_q & ~cfg_wdata_i[0];
      end
      // 拒绝事件：粘滞 + 记录现场（配置写与拒绝同拍时以事件为准）
      if (deny_c) begin
        viol_q      <= 1'b1;
        deny_addr_q <= addr_i;
        deny_info_q <= {6'd0, zoneid_i[3:0], priv_i, req_wr_i, req_dbg_i,
                        deny_reason_o};
      end
    end
  end

  always_comb begin
    cfg_rdata_o = 64'd0;
    if (cfg_addr_i == CFG_CTRL)   cfg_rdata_o = {62'd0, ctrl_q};
    if (cfg_addr_i == CFG_STATUS) cfg_rdata_o = {63'd0, viol_q};
    if (cfg_addr_i == CFG_DADDR)  cfg_rdata_o = {{(64-PA_W){1'b0}}, deny_addr_q};
    if (cfg_addr_i == CFG_DINFO)  cfg_rdata_o = {48'd0, deny_info_q};
  end

  assign viol_o = viol_q;

`ifndef SYNTHESIS
  // 不变量：M 态请求永不因 TEE 鉴权被拒（TF 必须能配置/恢复系统）。
  /* verilator lint_off SYNCASYNCNET */
  assert property (@(posedge clk) disable iff (!rst_n)
      (req_vld_i && (priv_i == 2'b11)) |-> !deny_o)
    else $error("zone_auth: M-mode request denied by TEE auth");
  /* verilator lint_on SYNCASYNCNET */
`endif

  // 未使用的配置高位显式消费（避免 lint 噪声）
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_cfg_wdata;
  assign unused_cfg_wdata = ^cfg_wdata_i[63:2];
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
