// =============================================================================
// 文件: rtl/soc/iopmp/openpif_iopmp_regs.sv
// 模块: openpif_iopmp_regs — IOPMP 配置面（AXI4-Lite 32 bit 从口 + 寄存器阵列）
//
// 职责
//   1) 提供寄存器表（见 `openpif_iopmp_pkg.sv` 头注释）的读写；
//   2) 把 MDCFG / MD / ENTRY 配置广播给 `openpif_iopmp_check`；
//   3) 锁存违规事件（ERRINFO/ERRADDR/ERRUPPER）并按 ERRCFG.ie 产生中断电平。
//
// 写口径
//   * `CFG.lock=1` 之后冻结 CFG / ERRCFG / MD / MDCFG / ENTRY 的全部写入
//     （ERRINFO 的 W1C 除外），直到复位；
//   * `ENTRY.CFG.L=1` 只冻结该条目；
//   * `ERRCFG.lock=1` 只冻结 ERRCFG；
//   * 未定义偏移读回 0、写忽略；保留位读出 0、写入忽略。
//
// 总线口径（简化 AXI4-Lite，单笔在途）
//   * AW/W 各自独立握手，两者都到手才提交一笔写并回 B（OKAY）；
//   * AR 单笔在途，读数据当拍组合选出、下一拍回 R（OKAY）；
//   * 不支持 AxPROT 语义（配置口只接受信任的核内总线）。
//
// @spec-ref rtl/soc/iopmp/openpif_iopmp_pkg.sv 头注释（寄存器表）
module openpif_iopmp_regs
  import openpif_iopmp_pkg::*;
#(
    parameter int unsigned ADDR_W       = 40,
    parameter int unsigned MD_NUM       = 4,
    parameter int unsigned ENTRY_PER_MD = 4,
    parameter int unsigned SRC_N        = 8
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 配置面 AXI4-Lite 从口（32 bit）------------------------------------
    input  logic [11:0]       s_awaddr,
    input  logic              s_awvalid,
    output logic              s_awready,
    input  logic [31:0]       s_wdata,
    input  logic [3:0]        s_wstrb,
    input  logic              s_wvalid,
    output logic              s_wready,
    output logic [1:0]        s_bresp,
    output logic              s_bvalid,
    input  logic              s_bready,

    input  logic [11:0]       s_araddr,
    input  logic              s_arvalid,
    output logic              s_arready,
    output logic [31:0]       s_rdata,
    output logic [1:0]        s_rresp,
    output logic              s_rvalid,
    input  logic              s_rready,

    // ---- 广播给检查器 ------------------------------------------------------
    output logic                                  cfg_en_o,
    output logic                                  err_resp_o,
    output logic [MD_NUM-1:0][31:0]               mdcfg_o,
    output logic [SRC_N-1:0][3:0]                 md_map_o,
    output logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_cfg_o,
    output logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_addr_o,
    output logic [MD_NUM*ENTRY_PER_MD-1:0][SRC_N-1:0] ent_en_o,

    // ---- 违规事件（来自 openpif_iopmp_axi，单拍脉冲）-----------------------
    input  logic                              viol_i,
    input  logic                              viol_wr_i,
    input  logic [1:0]                        viol_cause_i,
    input  logic [IOPMP_ERRINFO_ENT_W-1:0]    viol_ent_i,
    input  logic [IOPMP_ERRINFO_MD_W-1:0]     viol_md_i,
    input  logic [IOPMP_ERRINFO_SRC_W-1:0]    viol_src_i,
    input  logic [ADDR_W-1:0]                 viol_addr_i,

    // ---- 中断 --------------------------------------------------------------
    output logic                              irq_o
);

  localparam int unsigned ENTRY_N = MD_NUM * ENTRY_PER_MD;
  localparam int unsigned KEY_W   = ADDR_W - 8;
  localparam int unsigned EN_W    = SRC_N;

  localparam logic [31:0] ADDR_MASK = (KEY_W >= 32) ? 32'hFFFF_FFFF
                                                    : ((32'd1 << KEY_W) - 32'd1);
  localparam logic [31:0] EN_MASK   = (EN_W  >= 32) ? 32'hFFFF_FFFF
                                                    : ((32'd1 << EN_W) - 32'd1);
  // 12 bit 偏移域的边界（与 s_awaddr/s_araddr 同宽，避免 12→32 位扩展告警）
  localparam logic [11:0] MDCFG_END = IOPMP_MDCFG_BASE + 12'(4*MD_NUM);
  localparam logic [11:0] ENTRY_END = IOPMP_ENTRY_BASE + 12'(IOPMP_ENTRY_STRIDE*ENTRY_N);
  localparam logic [11:0] MD_NUM_12 = 12'(MD_NUM);

  // ---- 寄存器阵列 ----------------------------------------------------------
  logic [31:0]              cfg_q;        // [0] en [1] lock
  logic [31:0]              errcfg_q;     // [0] ie [1] lock [2] resp
  logic [31:0]              md_reg_q;     // [4*src +: 4]
  logic [MD_NUM-1:0][31:0]  mdcfg_q;
  logic [ENTRY_N-1:0][31:0] ent_cfg_q;
  logic [ENTRY_N-1:0][31:0] ent_addr_q;
  logic [ENTRY_N-1:0][31:0] ent_en_q;

  // 违规快照（ERRINFO / ERRADDR / ERRUPPER）
  logic                     err_v_q;
  logic                     err_type_q;
  logic [1:0]               err_cause_q;
  logic [IOPMP_ERRINFO_ENT_W-1:0] err_ent_q;
  logic [IOPMP_ERRINFO_MD_W-1:0]  err_md_q;
  logic [IOPMP_ERRINFO_SRC_W-1:0] err_src_q;
  logic [ADDR_W-1:0]        err_addr_q;

  // ---- 总线侧 --------------------------------------------------------------
  logic                     aw_pend_q;
  logic                     w_pend_q;
  logic                     bvalid_q;
  logic [11:0]              awaddr_q;
  logic [31:0]              wdata_q;
  logic [3:0]               wstrb_q;
  logic                     rvalid_q;
  logic [31:0]              rdata_q;

  logic                     wr_fire;
  logic [11:0]              wr_addr;
  logic [11:0]              w_md_ix;
  logic [11:0]              w_ent_ix;

  assign s_awready = ~aw_pend_q & ~bvalid_q;
  assign s_wready  = ~w_pend_q & ~bvalid_q;
  assign s_bvalid  = bvalid_q;
  assign s_bresp   = IOPMP_RESP_OKAY;
  assign s_arready = ~rvalid_q;
  assign s_rvalid  = rvalid_q;
  assign s_rdata   = rdata_q;
  assign s_rresp   = IOPMP_RESP_OKAY;

  assign wr_fire = aw_pend_q & w_pend_q & ~bvalid_q;
  assign wr_addr = awaddr_q;
  // 写索引（12 bit 域内自定宽，避免混宽运算）
  assign w_md_ix  = (wr_addr - IOPMP_MDCFG_BASE) >> 2;
  assign w_ent_ix = (wr_addr - IOPMP_ENTRY_BASE) >> 4;

  // ---- 字节选通合并 --------------------------------------------------------
  function automatic logic [31:0] merge32(input logic [31:0] old_w,
                                          input logic [31:0] new_w,
                                          input logic [3:0]  strb);
    merge32 = old_w;
    for (int b = 0; b < 4; b++) begin
      if (strb[b]) merge32[8*b +: 8] = new_w[8*b +: 8];
    end
  endfunction

  // ---- 读选择 --------------------------------------------------------------
  function automatic logic [31:0] csr_read(input logic [11:0] a);
    logic [31:0] v;
    logic [11:0] ix;
    v = 32'h0;
    ix = 12'h0;
    if (a == IOPMP_VERSION_OFF) begin
      v = IOPMP_VERSION_VAL;
    end else if (a == IOPMP_CFG_OFF) begin
      v = cfg_q;
    end else if (a == IOPMP_ENTRYNUM_OFF) begin
      v = ENTRY_N;
    end else if (a == IOPMP_HWCFG0_OFF) begin
      v = {8'(ADDR_W), 8'(SRC_N), 8'(ENTRY_PER_MD), 8'(MD_NUM)};
    end else if (a == IOPMP_ERRCFG_OFF) begin
      v = errcfg_q;
    end else if (a == IOPMP_ERRINFO_OFF) begin
      v = {10'h0, err_src_q, err_md_q, err_ent_q, err_cause_q,
           err_type_q, err_v_q};
    end else if (a == IOPMP_ERRADDR_OFF) begin
      v = err_addr_q[31:0];
    end else if (a == IOPMP_ERRUPPER_OFF) begin
      // ADDR_W > 32 时给出 PA 高位；ADDR_W = 32 时为 0（右移不越界）
      v = 32'(err_addr_q >> 32);
    end else if (a == IOPMP_MD_OFF) begin
      v = md_reg_q;
    end else if ((a >= IOPMP_MDCFG_BASE) && (a < MDCFG_END)) begin
      ix = (a - IOPMP_MDCFG_BASE) >> 2;
      if (ix < MD_NUM_12) v = mdcfg_q[ix];
    end else if ((a >= IOPMP_ENTRY_BASE) && (a < ENTRY_END)) begin
      ix = (a - IOPMP_ENTRY_BASE) >> 4;
      if (ix < 12'(ENTRY_N)) begin
        case (a[3:2])
          2'd0:    v = ent_cfg_q[ix];
          2'd1:    v = ent_addr_q[ix];
          2'd2:    v = ent_en_q[ix] & EN_MASK;
          default: v = 32'h0;      // RSVD
        endcase
      end
    end
    return v;
  endfunction

  // ---- 写提交（wr_fire 当拍生效）-------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cfg_q      <= 32'h0;
      errcfg_q   <= 32'h0;
      md_reg_q   <= 32'h0;
      mdcfg_q    <= {MD_NUM{32'hFFFF_FFFF}};   // 全地址归最后一个 MD
      ent_cfg_q  <= '0;
      ent_addr_q <= '0;
      ent_en_q   <= '0;
      err_v_q    <= 1'b0;
      err_type_q <= 1'b0;
      err_cause_q<= IOPMP_CAUSE_NONE;
      err_ent_q  <= '0;
      err_md_q   <= '0;
      err_src_q  <= '0;
      err_addr_q <= '0;
    end else begin
      if (wr_fire) begin
        // ERRINFO W1C：不受 lock 限制
        if ((wr_addr == IOPMP_ERRINFO_OFF) && wdata_q[IOPMP_ERRINFO_V]) begin
          err_v_q <= 1'b0;
        end
        if (!cfg_q[IOPMP_CFG_LOCK]) begin
          if (wr_addr == IOPMP_CFG_OFF) begin
            cfg_q <= merge32(cfg_q, wdata_q, wstrb_q) & 32'h0000_0003;
          end else if ((wr_addr == IOPMP_ERRCFG_OFF) &&
                       !errcfg_q[IOPMP_ERRCFG_LOCK]) begin
            errcfg_q <= merge32(errcfg_q, wdata_q, wstrb_q) & 32'h0000_0007;
          end else if (wr_addr == IOPMP_MD_OFF) begin
            md_reg_q <= merge32(md_reg_q, wdata_q, wstrb_q);
          end else if ((wr_addr >= IOPMP_MDCFG_BASE) && (wr_addr < MDCFG_END)) begin
            if (w_md_ix < MD_NUM_12) begin
              mdcfg_q[w_md_ix] <= merge32(mdcfg_q[w_md_ix], wdata_q, wstrb_q)
                                  & ADDR_MASK;
            end
          end else if ((wr_addr >= IOPMP_ENTRY_BASE) && (wr_addr < ENTRY_END)) begin
            if ((w_ent_ix < 12'(ENTRY_N)) &&
                !ent_cfg_q[w_ent_ix][IOPMP_ECFG_L]) begin
              case (wr_addr[3:2])
                2'd0: ent_cfg_q[w_ent_ix]  <= merge32(ent_cfg_q[w_ent_ix], wdata_q,
                                                      wstrb_q) & 32'h0000_009F;
                2'd1: ent_addr_q[w_ent_ix] <= merge32(ent_addr_q[w_ent_ix], wdata_q,
                                                      wstrb_q) & ADDR_MASK;
                2'd2: ent_en_q[w_ent_ix]   <= merge32(ent_en_q[w_ent_ix], wdata_q,
                                                      wstrb_q) & EN_MASK;
                default: ;               // RSVD：忽略
              endcase
            end
          end
        end
      end

      // 违规快照：**首错保留**（err_v_q 已置位则不再覆盖，W1C 清 v 后才接受下一条），
      // 便于取证「谁先越权」；同拍与写冲突时违规优先。
      if (viol_i && !err_v_q) begin
        err_v_q    <= 1'b1;
        err_type_q <= viol_wr_i;
        err_cause_q<= viol_cause_i;
        err_ent_q  <= viol_ent_i;
        err_md_q   <= viol_md_i;
        err_src_q  <= viol_src_i;
        err_addr_q <= viol_addr_i;
      end
    end
  end

  // ---- 总线时序：AW/W 独立握手，单笔在途 -----------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_pend_q <= 1'b0;
      w_pend_q  <= 1'b0;
      bvalid_q  <= 1'b0;
      awaddr_q  <= '0;
      wdata_q   <= '0;
      wstrb_q   <= '0;
      rvalid_q  <= 1'b0;
      rdata_q   <= '0;
    end else begin
      if (s_awvalid && s_awready) begin
        awaddr_q <= s_awaddr;
        aw_pend_q<= 1'b1;
      end
      if (s_wvalid && s_wready) begin
        wdata_q  <= s_wdata;
        wstrb_q  <= s_wstrb;
        w_pend_q <= 1'b1;
      end
      if (wr_fire) begin
        aw_pend_q <= 1'b0;
        w_pend_q  <= 1'b0;
        bvalid_q  <= 1'b1;
      end else if (bvalid_q && s_bready) begin
        bvalid_q  <= 1'b0;
      end
      if (s_arvalid && s_arready) begin
        rdata_q  <= csr_read(s_araddr);
        rvalid_q <= 1'b1;
      end else if (rvalid_q && s_rready) begin
        rvalid_q <= 1'b0;
      end
    end
  end

  // ---- 广播 / 中断 ---------------------------------------------------------
  assign cfg_en_o   = cfg_q[IOPMP_CFG_EN];
  assign err_resp_o = errcfg_q[IOPMP_ERRCFG_RESP];
  assign irq_o      = err_v_q && errcfg_q[IOPMP_ERRCFG_IE];

  always_comb begin
    md_map_o = '0;
    for (int s = 0; s < SRC_N; s++) begin
      md_map_o[s] = md_reg_q[4*s +: 4];
    end
  end

  assign mdcfg_o    = mdcfg_q;
  assign ent_cfg_o  = ent_cfg_q;
  assign ent_addr_o = ent_addr_q;

  always_comb begin
    ent_en_o = '0;
    for (int i = 0; i < ENTRY_N; i++) begin
      ent_en_o[i] = ent_en_q[i][EN_W-1:0];
    end
  end

endmodule
