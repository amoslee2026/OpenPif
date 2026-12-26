// openpif_dbg_csr.sv — 调试模式 CSR 片（dcsr/dpc/dscratch0/dscratch1）
//
// 职责
//   实现 R3S1 表 4.3 / §19.1.9（PDF p381–p383）与 RISC-V External Debug 0.13.2
//   §4.1 的**调试模式 CSR 子集**：
//     - `dcsr`(0x7B0)：xdebugver[31:28]=4（RO）、ebreakm/ebreaks/ebreaku、
//       stepie、stopcount、stoptime、cause[8:6]、mprven、nmip[3]（RO=0）、step、prv；
//     - `dpc`(0x7B1)：进入调试时写"下一条指令地址"，退出调试时由 core 从它重定向；
//     - `dscratch0/1`(0x7B2/0x7B3)：全宽 RW（调试器/核内数据交换）。
//   这四笔**只在 Debug Mode 可访问**（Debug 0.13.2 §4.1）；非调试模式访问一律
//   非法（ILL_PRIV，不静默读 0）。0x7B4–0x7BF 未实现：本模块不认领。
//
//   为什么是独立模块（phase 1）
//     `openpif_csr` 由 `openpif_core_top` 例化；在 core_top 接线（phase 2）之前给
//     `openpif_csr` 加端口会让多个输入悬空（PINMISSING，DC/VCS 约束 C-1 要求
//     所有输入显式驱动）。因此本单把调试 CSR 面做成可独立验证的**片**：
//     phase 2 在 `openpif_csr` 内部例化本模块、把 `o_hit/o_rdata/o_illegal/
//     o_ill_kind` 并入它的读/写/合法性三处判决，并把 `i_dbg_*` 端口上提给
//     core_top（清单见 spec/design/mas_debug.md §7.4）。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位、同步释放的低有效复位 `rst_n`；dcsr 复位值 =
//   xdebugver=4、其余字段 0（UM 图 19.16 的 Reset 行：XDEBUGVER=0x4、PRV=0）。
//
// 关键不变量
//   - `i_dbg_entry`（进入调试）优先于同拍提交写：进入那拍写 cause/prv 与 dpc，
//     提交写被丢弃（与 `openpif_csr` 的 trap/xret 优先口径一致）。
//   - 进入调试**不写** mepc/mcause/mtval：ebreak 走调试入口时它不是异常，
//     两者是互斥路径（ebreakm=0 才是 breakpoint 异常，走 trap 入口）。
//   - `dpc[0]` 恒 0；`dpc[1]` 可写（本核实现 C 扩展，Debug 0.13.2 §4.1）。
//   - `dcsr.prv` 是 WARL：写 2 收敛到 3；`xdebugver/nmip` 写忽略（非非法）。
//   - `dcsr.stepie/stopcount/stoptime/mprven` 只做存储与导出，消费点在 core_top
//     （单步中断屏蔽、计数器暂停、MPRV 生效），本模块不产生副作用。
//
// @spec-ref 输入手册 R3S1 表 4.3（PDF p64）、§19.1.9.1–§19.1.9.4（PDF p381–p383）
// @spec-ref RISC-V External Debug Support 0.13.2 §4.1（dcsr/dpc 字段与进入/退出规则）
// @spec-ref spec/design/mas_debug.md §6（hook 契约）、§7.4（P7-5）
// @spec-invariant 调试模式的访存特权由 `o_mem_prv` 给出：dcsr.mprven=1 且
//   mstatus.MPRV=1 时取 mstatus.MPP，否则 M（Debug 0.13.2 §4.1）。MMU/LSU 侧的
//   接线属 phase 2。
module openpif_dbg_csr
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,

    // ---- W1 提交口（与 openpif_csr 同形；phase 2 由 openpif_csr 内部并联）----
    input  logic             i_commit_valid,
    input  logic [11:0]      i_commit_addr,
    input  csr_op_e          i_commit_op,
    input  logic [63:0]      i_commit_wdata,
    input  logic             i_commit_rd_is_x0,
    input  logic [1:0]       i_prv,

    // ---- 调试模式控制/事件（phase 2 由 core_top 的 halt FSM 驱动）----------
    input  logic             i_dbg_mode,        // 当前处于 Debug Mode
    input  logic             i_dbg_entry,       // 1 拍：本拍进入 Debug Mode
    input  logic [3:0]       i_dbg_entry_cause, // 1/2/3/4/5，8=异步 halt（→ dcsr.cause 记 3）
    input  logic [VA_W-1:0]  i_dbg_entry_pc,    // 下一条指令地址 → dpc
    input  logic [1:0]       i_dbg_entry_prv,   // 进入时的特权 → dcsr.prv
    // mstatus 视图（只取 MPRV/MPP 派生 o_mem_prv；不存储、不改写）
    input  logic [63:0]      i_mstatus,

    // ---- 提交口判决（phase 2 并入 openpif_csr 的三处 unique case）----------
    output logic             o_hit,             // 地址属于 0x7B0–0x7B3
    output logic [63:0]      o_rdata,
    output logic             o_illegal,
    output csr_ill_e         o_ill_kind,

    // ---- 状态导出 ---------------------------------------------------------
    output logic [63:0]      o_dcsr,
    output logic [63:0]      o_dpc,
    output logic [63:0]      o_dscratch0,
    output logic [63:0]      o_dscratch1,
    output logic             o_ebreak_en,       // 当前 i_prv 下 ebreak 进调试？
    output logic [1:0]       o_prv,             // dcsr.prv（退出调试后的特权）
    output logic             o_step,            // dcsr.step
    output logic             o_stepie,          // dcsr.stepie
    output logic             o_stopcount,       // dcsr.stopcount
    output logic             o_mprven,          // dcsr.mprven
    output logic [1:0]       o_mem_prv          // 调试模式下访存的有效特权
);

  // ---- 存储 -------------------------------------------------------------
  // dcsr 只存可写字段（[15:0] 覆盖全部可写位）；xdebugver/nmip 读出时合成。
  logic [15:0] dcsr_q;
  logic [63:0] dpc_q, dscratch0_q, dscratch1_q;

  // ---- 组合 -------------------------------------------------------------
  logic        hit_c, illegal_c;
  logic [63:0] rdata_c, wdata_eff;
  logic [63:0] dcsr_rdata;
  logic [15:0] dcsr_wval;             // dcsr 可写位只到 [15]（DCSR_WMASK[63:16]=0）
  logic [1:0]  prv_wval;
  logic [2:0]  cause_enc;
  csr_ill_e    ill_kind_c;

  // ======================================================================
  // 地址认领 / 读值
  // ======================================================================
  always_comb begin
    hit_c = (i_commit_addr == CSR_DCSR)     || (i_commit_addr == CSR_DPC) ||
            (i_commit_addr == CSR_DSCRATCH0) || (i_commit_addr == CSR_DSCRATCH1);

    dcsr_rdata = DCSR_RO | {{(64-16){1'b0}}, dcsr_q};

    rdata_c = 64'd0;
    unique case (i_commit_addr)
      CSR_DCSR:      rdata_c = dcsr_rdata;
      CSR_DPC:       rdata_c = dpc_q;
      CSR_DSCRATCH0: rdata_c = dscratch0_q;
      CSR_DSCRATCH1: rdata_c = dscratch1_q;
      default:       rdata_c = 64'd0;
    endcase

    // csrrs/csrrc 的合并基值：与 openpif_csr 同口径（读值参与合并）
    unique case (i_commit_op)
      CSR_RS:  wdata_eff = rdata_c | i_commit_wdata;
      CSR_RC:  wdata_eff = rdata_c & ~i_commit_wdata;
      default: wdata_eff = i_commit_wdata;
    endcase

    // 进入原因编码：dcsr.cause 只有 3 bit（[8:6]），异步 halt（hook 的 4 bit 编码 8，
    // 见 mas_debug.md §6 / A-DBG-3）在 dcsr 里记为 haltreq(3)。
    cause_enc = i_dbg_entry_cause[2:0];
    if (i_dbg_entry_cause == 4'd8) cause_enc = DCSR_CAUSE_HALTREQ;

    // dcsr 写值：可写掩码 + prv 的 WARL 收敛（2 → 3）
    prv_wval = wdata_eff[DC_PRV_L+:2];
    if (prv_wval == 2'b10) prv_wval = 2'b11;
    dcsr_wval = wdata_eff[15:0] & DCSR_WMASK[15:0];
    dcsr_wval[DC_PRV_L+:2] = prv_wval;
  end

  // ======================================================================
  // 合法性：四笔都只在 Debug Mode 可访问；无 RO 笔（字段级 RO 写忽略）
  // ======================================================================
  always_comb begin
    illegal_c   = 1'b0;
    ill_kind_c  = ILL_NONE;
    if (i_commit_valid && hit_c) begin
      if (!i_dbg_mode) begin
        illegal_c  = 1'b1;      // 非调试模式访问调试 CSR：非法指令（不静默读 0）
        ill_kind_c = ILL_PRIV;
      end
    end
  end

  assign o_hit      = hit_c;
  assign o_illegal  = illegal_c;
  assign o_ill_kind = ill_kind_c;
  // csrrw rd=x0 抑制读（与 openpif_csr 同口径）
  assign o_rdata    = (i_commit_valid && i_commit_rd_is_x0 && (i_commit_op == CSR_RW))
                      ? 64'd0 : rdata_c;
  // 口径：调试模式下对 CSR 的访问按 M 特权判（Debug 0.13.2 §4.1）；本片的四笔
  // 地址本身就是 Debug-only，`!i_dbg_mode` 已覆盖"低特权不可访问"，不需要再做
  // `prv < PRV_M` 比较（i_prv 只在 o_ebreak_en 的选择上使用）。

  // ======================================================================
  // 写 / 进入调试
  // ======================================================================
  logic wr_en;
  assign wr_en = i_commit_valid && (i_commit_op != CSR_NOP) &&
                 !illegal_c && !i_dbg_entry;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dcsr_q      <= 16'd0;
      dpc_q       <= 64'd0;
      dscratch0_q <= 64'd0;
      dscratch1_q <= 64'd0;
    end else begin
      // ---- 提交写 ----------------------------------------------------
      if (wr_en) begin
        unique case (i_commit_addr)
          CSR_DCSR:      dcsr_q      <= dcsr_wval;
          // dpc[0] 恒 0；C 扩展已实现 ⇒ dpc[1] 可写（Debug 0.13.2 §4.1）
          CSR_DPC:       dpc_q       <= {wdata_eff[63:1], 1'b0};
          CSR_DSCRATCH0: dscratch0_q <= wdata_eff;
          CSR_DSCRATCH1: dscratch1_q <= wdata_eff;
          default:       ;
        endcase
      end

      // ---- 进入调试（优先于同拍提交写）--------------------------------
      // 写 cause/prv + dpc（"下一条指令地址"）；**不写** mepc/mcause/mtval。
      if (i_dbg_entry) begin
        dcsr_q[DC_CAUSE_L+:3] <= cause_enc;
        dcsr_q[DC_PRV_L+:2]   <= (i_dbg_entry_prv == 2'b10) ? 2'b11 : i_dbg_entry_prv;
        // dpc[0] 恒 0（本核实现 C 扩展 ⇒ bit1 保留）
        dpc_q                 <= {{(64-VA_W){1'b0}}, i_dbg_entry_pc} & ~64'd1;
      end
    end
  end

`ifndef SYNTHESIS
  // 进入调试的原因只能是 §19.1.9.1 的 1..5，或 8=异步 halt（A-DBG-3）；
  // 0 = 未进入，不能在入口拍使用。
  always_ff @(posedge clk or negedge rst_n) begin
    if (rst_n && i_dbg_entry)
      assert (((i_dbg_entry_cause >= 4'd1) && (i_dbg_entry_cause <= 4'd5)) ||
              (i_dbg_entry_cause == 4'd8))
        else $error("openpif_dbg_csr: bad i_dbg_entry_cause=%0d", i_dbg_entry_cause);
  end
`endif

  // ======================================================================
  // 导出
  // ======================================================================
  assign o_dcsr       = dcsr_rdata;
  assign o_dpc        = dpc_q;
  assign o_dscratch0  = dscratch0_q;
  assign o_dscratch1  = dscratch1_q;
  // ebreak 进调试的使能：按**当前**特权选 ebreakm/ebreaks/ebreaku
  assign o_ebreak_en  = (i_prv == PRV_M) ? dcsr_q[DC_EBREAKM] :
                        (i_prv == PRV_S) ? dcsr_q[DC_EBREAKS] :
                                           dcsr_q[DC_EBREAKU];
  assign o_prv        = dcsr_q[DC_PRV_L+:2];
  assign o_step       = dcsr_q[DC_STEP];
  assign o_stepie     = dcsr_q[DC_STEPIE];
  assign o_stopcount  = dcsr_q[DC_STOPCOUNT];
  assign o_mprven     = dcsr_q[DC_MPRVEN];
  // 调试模式访存特权：mprven & MPRV ⇒ MPP，否则 M
  assign o_mem_prv    = (dcsr_q[DC_MPRVEN] && i_mstatus[MS_MPRV])
                        ? i_mstatus[MS_MPP_L+:2] : PRV_M;

endmodule
