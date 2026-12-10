// =============================================================================
// 文件: rtl/soc/iopmp/openpif_iopmp_top.sv
// 模块: openpif_iopmp_top — IOPMP 顶层（配置面 + 规则检查 + AXI 过滤）
//
// 边界与职责
//   * 保护**系统总线 master**（DMA / 外部主设备）对内存的读写，不保护 hart
//     自身（hart 视角由核内 PMP 负责）——两者不重复（REQ-SEC-004 / IP-26）。
//   * 位于 master 与 fabric 之间：`c_*` 接 master，`m_*` 接 fabric；CSR 从口
//     `s_*` 接配置互连。
//
// 实现范围（v1，RISC-V IOPMP 1.0 子集）
//   [x] 寄存器 VERSION / CFG / ENTRYNUM / HWCFG0 / ERRCFG / ERRINFO / ERRADDR /
//       ERRUPPER / MD / MDCFG[m] / ENTRY[i]（表见 openpif_iopmp_pkg.sv）
//   [x] source-id → MD 映射（MD 寄存器，4 bit/source）
//   [x] MD 地址域（MDCFG TOR 链，4 KiB 粒度）+ 越域检测
//   [x] 条目地址模式 OFF / TOR / EXACT4K / NAPOT（A 域编码同 PMP；EXACT4K 是 4 KiB
//       精确匹配，不是 PMP 的 NA4=4 B）
//   [x] R/W/X 权限（写查 W，AxPROT[2]=1 取指查 X，其余查 R）
//   [x] 违规阻断：不向下游转发，本地回 DECERR/SLVERR（ERRCFG.resp 选）
//   [x] 违规上报：ERRINFO/ERRADDR 快照 + 可屏蔽中断（ERRCFG.ie）
//   [x] 锁：CFG.lock（全局）、ERRCFG.lock、条目 L 位
//
// 未实现（明确排除，避免误判"已具备"）
//   [ ] 多级 MD / SMD（HWCFG0 层级字段固定为单级）
//   [ ] SRCMD 完整表（用 MD 寄存器代替：source → MD 直接映射）
//   [ ] 每 source 独立的 R/W 位图（v1 只有条目级 R/W/X + EN 位图）
//   [ ] 静态索引表（SRCMD_TABLE 的 hw 固定项）与 MDLOCK
//   [ ] 事务级 stall / 异步违规上报（MDSTALL、ERRREACT）
//   [ ] ACE snoop/coherent 语义（本 IP 只做地址/权限过滤，不参与一致性）
//
// 集成点（join 阶段统一接线；本模块不自行例化）
//   1) 选一个外部 master / DMA 端口，master 的 AXI4 主口接 `c_*`；
//   2) `m_*` 接 fabric 的主设备侧输入（如 `openpif_soc_axim_merge` 的一个口）；
//   3) `src_id_i` 用该端口的常量 source 编号驱动（一端口一 source）；
//   4) `s_*` 挂到核内配置窗口的 AXI4-Lite 从口，基址由 sysmap 分配（建议
//      0x0D00_0000 + 4 KiB，避开 PLIC 0x0C00_0000 窗口）；
//   5) `irq_o` 接到 PLIC 一个 source（与 `irq_src_i` 的某一位绑定）。
//   时钟/复位与所在 fabric 同域（`clk` / `rst_n`）。
//
// 参数约束（越界不报错但不保证正确，集成方负责）
//   ADDR_W ∈ [32, 40]：条目 ADDR/MDCFG 寄存器存 PA[ADDR_W-1:8]，需塞进 32 bit
//   SRC_N  ≤ 8：MD 寄存器是单个 32 bit 字，每 source 占 4 bit
//   MD_NUM ≤ 12：MDCFG 表占 0x040..0x0FF，ENTRY 表从 0x100 起
//   MD_NUM*ENTRY_PER_MD ≤ 64：ERRINFO.ent 字段 6 bit
//
// @spec-ref spec/ip/iopmp.md（SocSpec 输出；寄存器表以 pkg 为准）
// @spec-ref spec/ip/ip_list.md IP-26
// @spec-ref spec/design/prd.md REQ-SEC-004 / REQ-INTG-002
module openpif_iopmp_top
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

    // ---- 被保护 master 侧（AXI4 从端）--------------------------------------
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

    // ---- fabric / 内存侧（AXI4 主端）---------------------------------------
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

    // ---- source id / 中断 --------------------------------------------------
    input  logic [$clog2(SRC_N)-1:0] src_id_i,
    output logic              irq_o
);

  // ---- 配置广播 ------------------------------------------------------------
  logic                                  cfg_en;
  logic                                  err_resp;
  logic [MD_NUM-1:0][31:0]               mdcfg;
  logic [SRC_N-1:0][3:0]                 md_map;
  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_cfg;
  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_addr;
  logic [MD_NUM*ENTRY_PER_MD-1:0][SRC_N-1:0] ent_en;

  // ---- 违规事件 ------------------------------------------------------------
  logic                             viol;
  logic                             viol_wr;
  logic [1:0]                       viol_cause;
  logic [IOPMP_ERRINFO_ENT_W-1:0]   viol_ent;
  logic [IOPMP_ERRINFO_MD_W-1:0]    viol_md;
  logic [IOPMP_ERRINFO_SRC_W-1:0]   viol_src;
  logic [ADDR_W-1:0]                viol_addr;

  openpif_iopmp_regs #(
    .ADDR_W       (ADDR_W),
    .MD_NUM       (MD_NUM),
    .ENTRY_PER_MD (ENTRY_PER_MD),
    .SRC_N        (SRC_N)
  ) u_regs (
    .clk         (clk),
    .rst_n       (rst_n),
    .s_awaddr    (s_awaddr),
    .s_awvalid   (s_awvalid),
    .s_awready   (s_awready),
    .s_wdata     (s_wdata),
    .s_wstrb     (s_wstrb),
    .s_wvalid    (s_wvalid),
    .s_wready    (s_wready),
    .s_bresp     (s_bresp),
    .s_bvalid    (s_bvalid),
    .s_bready    (s_bready),
    .s_araddr    (s_araddr),
    .s_arvalid   (s_arvalid),
    .s_arready   (s_arready),
    .s_rdata     (s_rdata),
    .s_rresp     (s_rresp),
    .s_rvalid    (s_rvalid),
    .s_rready    (s_rready),
    .cfg_en_o    (cfg_en),
    .err_resp_o  (err_resp),
    .mdcfg_o     (mdcfg),
    .md_map_o    (md_map),
    .ent_cfg_o   (ent_cfg),
    .ent_addr_o  (ent_addr),
    .ent_en_o    (ent_en),
    .viol_i      (viol),
    .viol_wr_i   (viol_wr),
    .viol_cause_i(viol_cause),
    .viol_ent_i  (viol_ent),
    .viol_md_i   (viol_md),
    .viol_src_i  (viol_src),
    .viol_addr_i (viol_addr),
    .irq_o       (irq_o)
  );

  openpif_iopmp_axi #(
    .ADDR_W       (ADDR_W),
    .DATA_W       (DATA_W),
    .ID_W         (ID_W),
    .MD_NUM       (MD_NUM),
    .ENTRY_PER_MD (ENTRY_PER_MD),
    .SRC_N        (SRC_N)
  ) u_axi (
    .clk          (clk),
    .rst_n        (rst_n),
    .cfg_en_i     (cfg_en),
    .err_resp_i   (err_resp),
    .mdcfg_i      (mdcfg),
    .md_map_i     (md_map),
    .ent_cfg_i    (ent_cfg),
    .ent_addr_i   (ent_addr),
    .ent_en_i     (ent_en),
    .src_id_i     (src_id_i),
    .c_arid       (c_arid),
    .c_araddr     (c_araddr),
    .c_arlen      (c_arlen),
    .c_arsize     (c_arsize),
    .c_arburst    (c_arburst),
    .c_arlock     (c_arlock),
    .c_arcache    (c_arcache),
    .c_arprot     (c_arprot),
    .c_ardomain   (c_ardomain),
    .c_arsnoop    (c_arsnoop),
    .c_arvalid    (c_arvalid),
    .c_arready    (c_arready),
    .c_rid        (c_rid),
    .c_rdata      (c_rdata),
    .c_rresp      (c_rresp),
    .c_rlast      (c_rlast),
    .c_rvalid     (c_rvalid),
    .c_rready     (c_rready),
    .c_awid       (c_awid),
    .c_awaddr     (c_awaddr),
    .c_awlen      (c_awlen),
    .c_awsize     (c_awsize),
    .c_awburst    (c_awburst),
    .c_awlock     (c_awlock),
    .c_awcache    (c_awcache),
    .c_awprot     (c_awprot),
    .c_awbar      (c_awbar),
    .c_awdomain   (c_awdomain),
    .c_awsnoop    (c_awsnoop),
    .c_awvalid    (c_awvalid),
    .c_awready    (c_awready),
    .c_wdata      (c_wdata),
    .c_wstrb      (c_wstrb),
    .c_wlast      (c_wlast),
    .c_wvalid     (c_wvalid),
    .c_wready     (c_wready),
    .c_bid        (c_bid),
    .c_bresp      (c_bresp),
    .c_bvalid     (c_bvalid),
    .c_bready     (c_bready),
    .m_arid       (m_arid),
    .m_araddr     (m_araddr),
    .m_arlen      (m_arlen),
    .m_arsize     (m_arsize),
    .m_arburst    (m_arburst),
    .m_arlock     (m_arlock),
    .m_arcache    (m_arcache),
    .m_arprot     (m_arprot),
    .m_ardomain   (m_ardomain),
    .m_arsnoop    (m_arsnoop),
    .m_arvalid    (m_arvalid),
    .m_arready    (m_arready),
    .m_rid        (m_rid),
    .m_rdata      (m_rdata),
    .m_rresp      (m_rresp),
    .m_rlast      (m_rlast),
    .m_rvalid     (m_rvalid),
    .m_rready     (m_rready),
    .m_awid       (m_awid),
    .m_awaddr     (m_awaddr),
    .m_awlen      (m_awlen),
    .m_awsize     (m_awsize),
    .m_awburst    (m_awburst),
    .m_awlock     (m_awlock),
    .m_awcache    (m_awcache),
    .m_awprot     (m_awprot),
    .m_awbar      (m_awbar),
    .m_awdomain   (m_awdomain),
    .m_awsnoop    (m_awsnoop),
    .m_awvalid    (m_awvalid),
    .m_awready    (m_awready),
    .m_wdata      (m_wdata),
    .m_wstrb      (m_wstrb),
    .m_wlast      (m_wlast),
    .m_wvalid     (m_wvalid),
    .m_wready     (m_wready),
    .m_bid        (m_bid),
    .m_bresp      (m_bresp),
    .m_bvalid     (m_bvalid),
    .m_bready     (m_bready),
    .viol_o       (viol),
    .viol_wr_o    (viol_wr),
    .viol_cause_o (viol_cause),
    .viol_ent_o   (viol_ent),
    .viol_md_o    (viol_md),
    .viol_src_o   (viol_src),
    .viol_addr_o  (viol_addr)
  );

endmodule
