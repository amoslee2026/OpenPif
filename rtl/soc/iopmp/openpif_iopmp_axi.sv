// =============================================================================
// 文件: rtl/soc/iopmp/openpif_iopmp_axi.sv
// 模块: openpif_iopmp_axi — 主设备侧 AXI4 事务过滤器（IOPMP 数据面）
//
// 拓扑
//   `c_*`（upstream，被保护 master）→ [检查 → 放行/本地报错] → `m_*`（downstream）
//
// 检查粒度
//   每笔 AR/AW 在**握手当拍**用 `openpif_iopmp_check` 求值一次，覆盖整段
//   [addr, addr + (len+1)<<size)。起止必须落在同一规则条目内（见 check 头注释），
//   因此无需逐拍重查；W/R 数据面完全透传。
//
// 违规模仿（不向下游转发）
//   * 读：不上送 AR，本地产生 ARLEN+1 拍 R，RRESP = DECERR/SLVERR，RID=ARID；
//   * 写：不上送 AW，吸收 LW 拍 W，回一拍 B，BRESP = DECERR/SLVERR，BID=AWID；
//   * 同时产生单拍 `viol_o` 事件（写优先），由 `openpif_iopmp_regs` 记 ERRINFO。
//
// 时序口径
//   * 读/写各**单笔在途**（与 `openpif_soc_port` 同口径）；AW 后再收 W（合法
//     背压：AXI 禁止 master 等 W 被接收才发 AW）；
//   * 只按 INCR 语义做区间上界（`addr + (len+1)<<size - 1`）；WRAP/FIXED 用
//     同一上界做保守检查（不会漏检，可能多拒）；
//   * R/B 的 ID 用握手时锁存的 ARID/AWID 覆盖下游返回 ID（单笔在途下等价）。
//
// 集成点（由 join 阶段接入，本模块不自行例化）
//   放在**外部 master / DMA 端口**上：master 的 AXI4 主口接 `c_*`，`m_*` 接
//   fabric 的主设备侧（例如 `openpif_soc_axim_merge` 的一个输入口，或独立的
//   DMA 窗口）。`src_id_i` 由该端口常量驱动（一个端口一个 source）。CSR 从口
//   `openpif_iopmp_top.sv` 的 `s_*` 挂到配置互连（核内 NC 窗口）。
//   核内 PMP 仍管 hart 视角，本 IP 只管 master 视角（REQ-SEC-004）。
//
// @spec-ref rtl/soc/iopmp/openpif_iopmp_pkg.sv 头注释（寄存器表）
// @spec-ref spec/ip/ip_list.md IP-26
module openpif_iopmp_axi
  import openpif_iopmp_pkg::*;
#(
    parameter int unsigned ADDR_W       = 40,
    parameter int unsigned DATA_W       = 64,
    parameter int unsigned ID_W         = 4,
    parameter int unsigned MD_NUM       = 4,
    parameter int unsigned ENTRY_PER_MD = 4,
    parameter int unsigned SRC_N        = 8
) (
    input  logic              clk,
    input  logic              rst_n,

    // ---- 配置（来自 openpif_iopmp_regs）------------------------------------
    input  logic                                  cfg_en_i,
    input  logic                                  err_resp_i,
    input  logic [MD_NUM-1:0][31:0]               mdcfg_i,
    input  logic [SRC_N-1:0][3:0]                 md_map_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_cfg_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_addr_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][SRC_N-1:0] ent_en_i,
    input  logic [$clog2(SRC_N)-1:0]              src_id_i,

    // ---- 上游：被保护 master 侧（本模块为从端）------------------------------
    input  logic [ID_W-1:0]   c_arid,
    input  logic [ADDR_W-1:0] c_araddr,
    input  logic [7:0]        c_arlen,
    input  logic [2:0]        c_arsize,
    input  logic [1:0]        c_arburst,
    input  logic              c_arlock,
    input  logic [3:0]        c_arcache,
    input  logic [2:0]        c_arprot,
    input  logic [1:0]        c_ardomain,
    input  logic [3:0]        c_arsnoop,
    input  logic              c_arvalid,
    output logic              c_arready,
    output logic [ID_W-1:0]   c_rid,
    output logic [DATA_W-1:0] c_rdata,
    output logic [1:0]        c_rresp,
    output logic              c_rlast,
    output logic              c_rvalid,
    input  logic              c_rready,

    input  logic [ID_W-1:0]   c_awid,
    input  logic [ADDR_W-1:0] c_awaddr,
    input  logic [7:0]        c_awlen,
    input  logic [2:0]        c_awsize,
    input  logic [1:0]        c_awburst,
    input  logic              c_awlock,
    input  logic [3:0]        c_awcache,
    input  logic [2:0]        c_awprot,
    input  logic [2:0]        c_awbar,
    input  logic [1:0]        c_awdomain,
    input  logic [3:0]        c_awsnoop,
    input  logic              c_awvalid,
    output logic              c_awready,
    input  logic [DATA_W-1:0] c_wdata,
    input  logic [DATA_W/8-1:0] c_wstrb,
    input  logic              c_wlast,
    input  logic              c_wvalid,
    output logic              c_wready,
    output logic [ID_W-1:0]   c_bid,
    output logic [1:0]        c_bresp,
    output logic              c_bvalid,
    input  logic              c_bready,

    // ---- 下游：fabric / 内存侧（本模块为主端）------------------------------
    output logic [ID_W-1:0]   m_arid,
    output logic [ADDR_W-1:0] m_araddr,
    output logic [7:0]        m_arlen,
    output logic [2:0]        m_arsize,
    output logic [1:0]        m_arburst,
    output logic              m_arlock,
    output logic [3:0]        m_arcache,
    output logic [2:0]        m_arprot,
    output logic [1:0]        m_ardomain,
    output logic [3:0]        m_arsnoop,
    output logic              m_arvalid,
    input  logic              m_arready,
    input  logic [ID_W-1:0]   m_rid,
    input  logic [DATA_W-1:0] m_rdata,
    input  logic [1:0]        m_rresp,
    input  logic              m_rlast,
    input  logic              m_rvalid,
    output logic              m_rready,

    output logic [ID_W-1:0]   m_awid,
    output logic [ADDR_W-1:0] m_awaddr,
    output logic [7:0]        m_awlen,
    output logic [2:0]        m_awsize,
    output logic [1:0]        m_awburst,
    output logic              m_awlock,
    output logic [3:0]        m_awcache,
    output logic [2:0]        m_awprot,
    output logic [2:0]        m_awbar,
    output logic [1:0]        m_awdomain,
    output logic [3:0]        m_awsnoop,
    output logic              m_awvalid,
    input  logic              m_awready,
    output logic [DATA_W-1:0] m_wdata,
    output logic [DATA_W/8-1:0] m_wstrb,
    output logic              m_wlast,
    output logic              m_wvalid,
    input  logic              m_wready,
    input  logic [ID_W-1:0]   m_bid,
    input  logic [1:0]        m_bresp,
    input  logic              m_bvalid,
    output logic              m_bready,

    // ---- 违规事件（单拍脉冲，写优先）---------------------------------------
    output logic                              viol_o,
    output logic                              viol_wr_o,
    output logic [1:0]                        viol_cause_o,
    output logic [IOPMP_ERRINFO_ENT_W-1:0]    viol_ent_o,
    output logic [IOPMP_ERRINFO_MD_W-1:0]     viol_md_o,
    output logic [IOPMP_ERRINFO_SRC_W-1:0]    viol_src_o,
    output logic [ADDR_W-1:0]                 viol_addr_o
);

  localparam int unsigned ENTRY_N = MD_NUM * ENTRY_PER_MD;
  localparam int unsigned IDX_W   = (ENTRY_N <= 1) ? 1 : $clog2(ENTRY_N);

  // ---- 事务区间上界 --------------------------------------------------------
  localparam int unsigned KEY_W = ADDR_W - 8;

  logic [15:0]       ar_beats;     // (len+1)                   ≤ 256
  logic [15:0]       ar_bytes;     // (len+1) << size           ≤ 32 KiB
  logic [15:0]       ar_lo_sum;
  logic [KEY_W-1:0]  ar_end_key;
  logic [15:0]       aw_beats;
  logic [15:0]       aw_bytes;
  logic [15:0]       aw_lo_sum;
  logic [KEY_W-1:0]  aw_end_key;

  // 区间上界 = addr + (len+1)<<size - 1；只保留 4 KiB key（规则粒度）与
  // 低 8 位的进位——不产生无消费者的整宽地址低位
  assign ar_beats   = {7'h00, ({1'b0, c_arlen} + 9'd1)};
  assign ar_bytes   = ar_beats << c_arsize;
  assign ar_lo_sum  = {8'h00, c_araddr[7:0]} + ar_bytes - 16'd1;
  assign ar_end_key = c_araddr[ADDR_W-1:8] + KEY_W'(ar_lo_sum >> 8);
  assign aw_beats   = {7'h00, ({1'b0, c_awlen} + 9'd1)};
  assign aw_bytes   = aw_beats << c_awsize;
  assign aw_lo_sum  = {8'h00, c_awaddr[7:0]} + aw_bytes - 16'd1;
  assign aw_end_key = c_awaddr[ADDR_W-1:8] + KEY_W'(aw_lo_sum >> 8);

  // ---- 检查器（读 / 写各一份）---------------------------------------------
  logic              ar_allow;
  logic [1:0]        ar_cause;
  logic [IDX_W-1:0]  ar_ent;
  logic [3:0]        ar_md;
  logic              aw_allow;
  logic [1:0]        aw_cause;
  logic [IDX_W-1:0]  aw_ent;
  logic [3:0]        aw_md;

  openpif_iopmp_check #(
    .ADDR_W       (ADDR_W),
    .MD_NUM       (MD_NUM),
    .ENTRY_PER_MD (ENTRY_PER_MD),
    .SRC_N        (SRC_N)
  ) u_chk_rd (
    .enable_i    (cfg_en_i),
    .start_key_i (c_araddr[ADDR_W-1:8]),
    .end_key_i   (ar_end_key),
    .is_write_i  (1'b0),
    .is_instr_i  (c_arprot[2]),   // AMBA AXI：AxPROT[2]=instruction（[0]=privileged）
    .src_id_i    (src_id_i),
    .mdcfg_i     (mdcfg_i),
    .md_map_i    (md_map_i),
    .ent_cfg_i   (ent_cfg_i),
    .ent_addr_i  (ent_addr_i),
    .ent_en_i    (ent_en_i),
    .allow_o     (ar_allow),
    .cause_o     (ar_cause),
    .ent_o       (ar_ent),
    .md_o        (ar_md)
  );

  openpif_iopmp_check #(
    .ADDR_W       (ADDR_W),
    .MD_NUM       (MD_NUM),
    .ENTRY_PER_MD (ENTRY_PER_MD),
    .SRC_N        (SRC_N)
  ) u_chk_wr (
    .enable_i    (cfg_en_i),
    .start_key_i (c_awaddr[ADDR_W-1:8]),
    .end_key_i   (aw_end_key),
    .is_write_i  (1'b1),
    .is_instr_i  (1'b0),
    .src_id_i    (src_id_i),
    .mdcfg_i     (mdcfg_i),
    .md_map_i    (md_map_i),
    .ent_cfg_i   (ent_cfg_i),
    .ent_addr_i  (ent_addr_i),
    .ent_en_i    (ent_en_i),
    .allow_o     (aw_allow),
    .cause_o     (aw_cause),
    .ent_o       (aw_ent),
    .md_o        (aw_md)
  );

  // ---- 状态机 --------------------------------------------------------------
  typedef enum logic [1:0] {
    RD_IDLE, RD_AR, RD_RDATA, RD_ERR
  } rd_st_e;

  typedef enum logic [2:0] {
    WR_IDLE, WR_AW, WR_DATA, WR_RESP, WR_DROP, WR_ERRB
  } wr_st_e;

  rd_st_e           rd_st_q;
  wr_st_e           wr_st_q;

  logic [ID_W-1:0]   rd_id_q;
  logic [ADDR_W-1:0] rd_addr_q;
  logic [7:0]        rd_len_q;
  logic [2:0]        rd_size_q;
  logic [1:0]        rd_burst_q;
  logic              rd_lock_q;
  logic [3:0]        rd_cache_q;
  logic [2:0]        rd_prot_q;
  logic [1:0]        rd_domain_q;
  logic [3:0]        rd_snoop_q;
  logic [7:0]        rd_cnt_q;

  logic [ID_W-1:0]   wr_id_q;
  logic [ADDR_W-1:0] wr_addr_q;
  logic [7:0]        wr_len_q;
  logic [2:0]        wr_size_q;
  logic [1:0]        wr_burst_q;
  logic              wr_lock_q;
  logic [3:0]        wr_cache_q;
  logic [2:0]        wr_prot_q;
  logic [2:0]        wr_bar_q;
  logic [1:0]        wr_domain_q;
  logic [3:0]        wr_snoop_q;

  logic              ar_fire;
  logic              aw_fire;
  logic [1:0]        err_code;

  assign err_code = err_resp_i ? IOPMP_RESP_SLVERR : IOPMP_RESP_DECERR;

  assign ar_fire = (rd_st_q == RD_IDLE) && c_arvalid;
  assign aw_fire = (wr_st_q == WR_IDLE) && c_awvalid;

  // ---- 读通道 --------------------------------------------------------------
  assign c_arready = (rd_st_q == RD_IDLE);

  assign m_arvalid = (rd_st_q == RD_AR);
  assign m_arid    = rd_id_q;
  assign m_araddr  = rd_addr_q;
  assign m_arlen   = rd_len_q;
  assign m_arsize  = rd_size_q;
  assign m_arburst = rd_burst_q;
  assign m_arlock  = rd_lock_q;
  assign m_arcache = rd_cache_q;
  assign m_arprot  = rd_prot_q;
  assign m_ardomain= rd_domain_q;
  assign m_arsnoop = rd_snoop_q;

  assign m_rready  = (rd_st_q == RD_RDATA) ? c_rready : 1'b0;
  assign c_rvalid  = (rd_st_q == RD_RDATA) ? m_rvalid
                   : (rd_st_q == RD_ERR);
  assign c_rdata   = (rd_st_q == RD_ERR) ? '0 : m_rdata;
  assign c_rresp   = (rd_st_q == RD_ERR) ? err_code : m_rresp;
  assign c_rlast   = (rd_st_q == RD_ERR) ? (rd_cnt_q == rd_len_q) : m_rlast;
  assign c_rid     = rd_id_q;

  // ---- 写通道 --------------------------------------------------------------
  assign c_awready = (wr_st_q == WR_IDLE);

  assign m_awvalid = (wr_st_q == WR_AW);
  assign m_awid    = wr_id_q;
  assign m_awaddr  = wr_addr_q;
  assign m_awlen   = wr_len_q;
  assign m_awsize  = wr_size_q;
  assign m_awburst = wr_burst_q;
  assign m_awlock  = wr_lock_q;
  assign m_awcache = wr_cache_q;
  assign m_awprot  = wr_prot_q;
  assign m_awbar   = wr_bar_q;
  assign m_awdomain= wr_domain_q;
  assign m_awsnoop = wr_snoop_q;

  assign m_wvalid  = (wr_st_q == WR_DATA) ? c_wvalid : 1'b0;
  assign m_wdata   = c_wdata;
  assign m_wstrb   = c_wstrb;
  assign m_wlast   = c_wlast;
  assign c_wready  = (wr_st_q == WR_DATA) ? m_wready
                   : (wr_st_q == WR_DROP);
  assign m_bready  = (wr_st_q == WR_RESP) ? c_bready : 1'b0;
  assign c_bvalid  = (wr_st_q == WR_RESP) ? m_bvalid
                   : (wr_st_q == WR_ERRB);
  assign c_bid     = wr_id_q;
  assign c_bresp   = (wr_st_q == WR_ERRB) ? err_code : m_bresp;

  // ---- 状态推进 ------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_st_q     <= RD_IDLE;
      rd_id_q     <= '0;
      rd_addr_q   <= '0;
      rd_len_q    <= '0;
      rd_size_q   <= '0;
      rd_burst_q  <= '0;
      rd_lock_q   <= 1'b0;
      rd_cache_q  <= '0;
      rd_prot_q   <= '0;
      rd_domain_q <= '0;
      rd_snoop_q  <= '0;
      rd_cnt_q    <= '0;
      wr_st_q     <= WR_IDLE;
      wr_id_q     <= '0;
      wr_addr_q   <= '0;
      wr_len_q    <= '0;
      wr_size_q   <= '0;
      wr_burst_q  <= '0;
      wr_lock_q   <= 1'b0;
      wr_cache_q  <= '0;
      wr_prot_q   <= '0;
      wr_bar_q    <= '0;
      wr_domain_q <= '0;
      wr_snoop_q  <= '0;
    end else begin
      // 读：AR 握手当拍锁存 payload 并按检查结果分流
      if (ar_fire) begin
        rd_id_q     <= c_arid;
        rd_addr_q   <= c_araddr;
        rd_len_q    <= c_arlen;
        rd_size_q   <= c_arsize;
        rd_burst_q  <= c_arburst;
        rd_lock_q   <= c_arlock;
        rd_cache_q  <= c_arcache;
        rd_prot_q   <= c_arprot;
        rd_domain_q <= c_ardomain;
        rd_snoop_q  <= c_arsnoop;
        rd_cnt_q    <= 8'h0;
        rd_st_q     <= ar_allow ? RD_AR : RD_ERR;
      end else begin
        case (rd_st_q)
          RD_AR: begin
            if (m_arready) rd_st_q <= RD_RDATA;
          end
          RD_RDATA: begin
            if (m_rvalid && c_rready && m_rlast) rd_st_q <= RD_IDLE;
          end
          RD_ERR: begin
            if (c_rready) begin
              if (rd_cnt_q == rd_len_q) rd_st_q <= RD_IDLE;
              else                      rd_cnt_q <= rd_cnt_q + 8'h1;
            end
          end
          default: ;
        endcase
      end

      // 写：AW 握手当拍锁存 payload 并按检查结果分流
      if (aw_fire) begin
        wr_id_q     <= c_awid;
        wr_addr_q   <= c_awaddr;
        wr_len_q    <= c_awlen;
        wr_size_q   <= c_awsize;
        wr_burst_q  <= c_awburst;
        wr_lock_q   <= c_awlock;
        wr_cache_q  <= c_awcache;
        wr_prot_q   <= c_awprot;
        wr_bar_q    <= c_awbar;
        wr_domain_q <= c_awdomain;
        wr_snoop_q  <= c_awsnoop;
        wr_st_q     <= aw_allow ? WR_AW : WR_DROP;
      end else begin
        case (wr_st_q)
          WR_AW: begin
            if (m_awready) wr_st_q <= WR_DATA;
          end
          WR_DATA: begin
            if (c_wvalid && c_wready && c_wlast) wr_st_q <= WR_RESP;
          end
          WR_RESP: begin
            if (m_bvalid && c_bready) wr_st_q <= WR_IDLE;
          end
          WR_DROP: begin
            if (c_wvalid && c_wready && c_wlast) wr_st_q <= WR_ERRB;
          end
          WR_ERRB: begin
            if (c_bready) wr_st_q <= WR_IDLE;
          end
          default: ;
        endcase
      end
    end
  end

  // ---- 违规事件（写优先：同拍读写双违规只记一笔）---------------------------
  assign viol_wr_o   = aw_fire && !aw_allow;
  assign viol_o      = (aw_fire && !aw_allow) || (ar_fire && !ar_allow);
  assign viol_cause_o= (aw_fire && !aw_allow) ? aw_cause : ar_cause;
  assign viol_ent_o  = (aw_fire && !aw_allow) ? 6'(aw_ent) : 6'(ar_ent);
  assign viol_md_o   = (aw_fire && !aw_allow) ? aw_md : ar_md;
  assign viol_src_o  = 8'(src_id_i);
  assign viol_addr_o = (aw_fire && !aw_allow) ? c_awaddr : c_araddr;

`ifndef SYNTHESIS
  // 单笔在途 ⇒ 下游返回 ID 必须等于锁存的 ARID/AWID（AXI4 协议要求）
  always @(posedge clk) begin
    if (rst_n) begin
      if ((rd_st_q == RD_RDATA) && m_rvalid && (m_rid !== rd_id_q)) begin
        $error("iopmp: RID mismatch got %0h want %0h", m_rid, rd_id_q);
      end
      if ((wr_st_q == WR_RESP) && m_bvalid && (m_bid !== wr_id_q)) begin
        $error("iopmp: BID mismatch got %0h want %0h", m_bid, wr_id_q);
      end
    end
  end
`endif

endmodule
