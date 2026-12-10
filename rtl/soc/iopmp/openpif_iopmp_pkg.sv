// =============================================================================
// 文件: rtl/soc/iopmp/openpif_iopmp_pkg.sv
// 模块: openpif_iopmp_pkg — IOPMP 寄存器映射 / 位域 / 编码常量（唯一数值来源）
//
// 用途
//   保护**系统总线主设备**（DMA / 外部 master，非 hart）对内存的访问。核内 PMP
//   管 hart 视角，本 IP 管 master 视角：两者不重复、不互相替代（REQ-SEC-004）。
//
// 规范基线
//   RISC-V IOPMP 1.0 的**子集**：单级（无 SMD/MD 级联 HWCFG 层）、4 KiB 地址
//   粒度、TOR / EXACT4K / NAPOT / OFF 四种地址模式（A 域编码沿用 PMP 取值，
//   但 2=EXACT4K 表示「整 4 KiB key 精确匹配」，**不是** PMP 的 NA4=4 B）。
//   `openpif_iopmp_top.sv` 头注释的「未实现清单」。
//
// 寄存器表（AXI4-Lite，32 bit，字节偏移）
//   0x000 VERSION    RO    {vendor=0, major=1, minor=0} = 0x0001_0000
//   0x004 CFG        RW    [0] en（0=旁路，1=检查） [1] lock（置 1 后冻结配置）
//   0x008 ENTRYNUM   RO    条目总数 = MD_NUM * ENTRY_PER_MD
//   0x00C HWCFG0     RO    [7:0] MD_NUM [15:8] ENTRY_PER_MD [23:16] SRC_N
//                          [31:24] ADDR_W
//   0x010 ERRCFG     RW    [0] ie（违规中断使能） [1] lock（冻结本寄存器）
//                          [2] resp（0=DECERR 0b11，1=SLVERR 0b10）
//   0x014 ERRINFO    RO/W1C [0] v [1] type(0=R,1=W) [3:2] cause
//                          [9:4] ent [13:10] md [21:14] src（写 1 清 v）
//   0x018 ERRADDR    RO    出错事务起始地址 [31:0]
//   0x01C ERRUPPER   RO    出错地址高位 [ADDR_W-1:32]
//   0x020 MD         RW    每 source 4 bit 的 MD 映射：[4*src +: 4]
//   0x040+4*m MDCFG  RW    MD m 的 TOR 上界（key = PA[ADDR_W-1:8]，4 KiB 粒度）
//                           区域 m = [MDCFG[m-1], MDCFG[m])，MDCFG[-1] = 0
//   0x100+16*i ENTRY RW    条目 i（i = md*ENTRY_PER_MD + j）：
//                           +0x0 CFG  [0]R [1]W [2]X [4:3]A [7]L
//                           +0x4 ADDR [KEY_W-1:0] = PA[ADDR_W-1:8]（NAPOT/EXACT4K 为
//                                     基址、TOR 为上界）
//                           +0x8 EN   [SRC_N-1:0] 适用 source 位图
//                           +0xC RSVD 保留（RAZ/WI）
//
// 地址模式 A（与 PMP 同编码）
//   0=OFF（不匹配） 1=TOR（区间 [上一同级条目 ADDR, 本条目 ADDR)）
//   2=EXACT4K（PA[ADDR_W-1:8] 相等，即精确 4 KiB；≠ PMP NA4 的 4 B）
//   3=NAPOT（低位全 1 掩码区间）
//
// 违规原因 cause
//   0=NONE 1=NOMATCH（默认拒绝 / 跨条目） 2=MD（地址所属 MD ≠ source 映射）
//   3=PERM（条目命中但缺 R/W/X）
//
// @spec-ref spec/ip/iopmp.md（SocSpec 输出；本表为 RTL 侧权威）
// @spec-ref spec/ip/ip_list.md IP-26（AXI 事务级过滤，可挂主设备侧）
// @spec-ref spec/design/prd.md REQ-SEC-004 / REQ-INTG-002
package openpif_iopmp_pkg;

  // ---- 寄存器字节偏移 -------------------------------------------------------
  localparam logic [11:0] IOPMP_VERSION_OFF  = 12'h000;
  localparam logic [11:0] IOPMP_CFG_OFF      = 12'h004;
  localparam logic [11:0] IOPMP_ENTRYNUM_OFF = 12'h008;
  localparam logic [11:0] IOPMP_HWCFG0_OFF   = 12'h00C;
  localparam logic [11:0] IOPMP_ERRCFG_OFF   = 12'h010;
  localparam logic [11:0] IOPMP_ERRINFO_OFF  = 12'h014;
  localparam logic [11:0] IOPMP_ERRADDR_OFF  = 12'h018;
  localparam logic [11:0] IOPMP_ERRUPPER_OFF = 12'h01C;
  localparam logic [11:0] IOPMP_MD_OFF       = 12'h020;
  localparam logic [11:0] IOPMP_MDCFG_BASE   = 12'h040;
  localparam logic [11:0] IOPMP_ENTRY_BASE   = 12'h100;

  // 条目 16 B 一字对齐：+0 CFG / +4 ADDR / +8 EN / +12 RSVD
  localparam int unsigned IOPMP_ENTRY_STRIDE = 16;

  // ---- VERSION --------------------------------------------------------------
  localparam logic [31:0] IOPMP_VERSION_VAL = 32'h0001_0000;  // major=1 minor=0

  // ---- CFG 位域 -------------------------------------------------------------
  localparam int unsigned IOPMP_CFG_EN    = 0;
  localparam int unsigned IOPMP_CFG_LOCK  = 1;

  // ---- ERRCFG 位域 ----------------------------------------------------------
  localparam int unsigned IOPMP_ERRCFG_IE   = 0;
  localparam int unsigned IOPMP_ERRCFG_LOCK = 1;
  localparam int unsigned IOPMP_ERRCFG_RESP = 2;

  // ---- ERRINFO 位域 ---------------------------------------------------------
  localparam int unsigned IOPMP_ERRINFO_V        = 0;
  localparam int unsigned IOPMP_ERRINFO_TYPE     = 1;
  localparam int unsigned IOPMP_ERRINFO_CAUSE_LO = 2;
  localparam int unsigned IOPMP_ERRINFO_ENT_LO   = 4;
  localparam int unsigned IOPMP_ERRINFO_ENT_W    = 6;
  localparam int unsigned IOPMP_ERRINFO_MD_LO    = 10;
  localparam int unsigned IOPMP_ERRINFO_MD_W     = 4;
  localparam int unsigned IOPMP_ERRINFO_SRC_LO   = 14;
  localparam int unsigned IOPMP_ERRINFO_SRC_W    = 8;

  // ---- 条目 CFG 位域 --------------------------------------------------------
  localparam int unsigned IOPMP_ECFG_R    = 0;
  localparam int unsigned IOPMP_ECFG_W    = 1;
  localparam int unsigned IOPMP_ECFG_X    = 2;
  localparam int unsigned IOPMP_ECFG_A_LO = 3;
  localparam int unsigned IOPMP_ECFG_L    = 7;

  // ---- 地址模式 -------------------------------------------------------------
  localparam logic [1:0] IOPMP_AMODE_OFF   = 2'd0;
  localparam logic [1:0] IOPMP_AMODE_TOR   = 2'd1;
  localparam logic [1:0] IOPMP_AMODE_EXACT4K = 2'd2;   // 4 KiB 精确，非 PMP NA4
  localparam logic [1:0] IOPMP_AMODE_NAPOT = 2'd3;

  // ---- 违规原因 -------------------------------------------------------------
  localparam logic [1:0] IOPMP_CAUSE_NONE    = 2'd0;
  localparam logic [1:0] IOPMP_CAUSE_NOMATCH = 2'd1;
  localparam logic [1:0] IOPMP_CAUSE_MD      = 2'd2;
  localparam logic [1:0] IOPMP_CAUSE_PERM    = 2'd3;

  // ---- 响应码（AXI RESP；本 IP 只产生 OKAY / SLVERR / DECERR）---------------
  localparam logic [1:0] IOPMP_RESP_OKAY   = 2'b00;
  localparam logic [1:0] IOPMP_RESP_SLVERR = 2'b10;
  localparam logic [1:0] IOPMP_RESP_DECERR = 2'b11;

endpackage
