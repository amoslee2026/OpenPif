// openpif_csr_pkg.sv — CSR/trap/PMP/sfence 地址、位域与编码常量
//
// 职责
//   本 block（CSR / trap / PMP / sfence）共用的地址、位号、掩码与中断/异常编号。
//   数值口径：R3S1 用户手册附录 C（PDF p365–p404）与 spec/design/microarch/system.md §3。
//
// 时钟 / 复位
//   纯常量包，无状态。
//
// 关键不变量
//   - 异常编号必须与 openpif_types_pkg::exc_cause_e 的架构编码一致（cause 0..15）。
//   - 中断编号：SSI=1 MSI=3 STI=5 MTI=7 SEI=9 MEI=11 LCOFI=13 L1ECC=16（exceptions.md §1.2）。
//   - `medeleg` 不含 bit3/bit11（断点与 M 态 ecall 不可委托，A-39）；
//     `mideleg` 仅 1/5/9/13/16（M 态三源 bit3/7/11 硬连 0）。
//   - CSR 实现集由 csr 的 `f_csr_impl()` 单点列举；本包只给地址常量。
//   - `fflags/frm/fcsr` 的**唯一权威存储**在 openpif_csr（I-143）；`fxcr` 的 RM/fflags
//     只是它的映射视图（写穿），不另存一份（csr.md §3.4）。`frm` 不做 WARL 收敛
//     （保留编码 5/6/7 原样存储，I-149；违法性由 rm=DYN 的指令在 FPU 侧判）。
//
// @spec-ref spec/design/microarch/system.md §3（CSR 组织）、§5（trap）、§7（PMP）
// @spec-ref spec/ip/csr.md §2.1–§2.4、§3.3（WARL/锁定）
// @spec-ref spec/ip/exceptions.md §1.2–§1.4、§2.2–§2.6、§3.2
// @spec-invariant 本包不定义流水/时序；位号缺失项按 assumptions A-198/A-206 的 as-built 口径。

package openpif_csr_pkg;
  import openpif_params_pkg::*;

  // ---- CSR 地址（标准 M）-------------------------------------------------
  localparam logic [11:0] CSR_MSTATUS     = 12'h300;
  localparam logic [11:0] CSR_MISA        = 12'h301;
  localparam logic [11:0] CSR_MEDELEG     = 12'h302;
  localparam logic [11:0] CSR_MIDELEG     = 12'h303;
  localparam logic [11:0] CSR_MIE         = 12'h304;
  localparam logic [11:0] CSR_MTVEC       = 12'h305;
  localparam logic [11:0] CSR_MCOUNTEREN  = 12'h306;
  localparam logic [11:0] CSR_MENVCFG     = 12'h30A;
  localparam logic [11:0] CSR_MSCRATCH    = 12'h340;
  localparam logic [11:0] CSR_MEPC        = 12'h341;
  localparam logic [11:0] CSR_MCAUSE      = 12'h342;
  localparam logic [11:0] CSR_MTVAL       = 12'h343;
  localparam logic [11:0] CSR_MIP         = 12'h344;
  localparam logic [11:0] CSR_MCOUNTINHIBIT=12'h320;
  localparam logic [11:0] CSR_MHPMEVENT3  = 12'h323;  // .. 0x32A (PMU_COUNTERS=8)
  localparam logic [11:0] CSR_MHPMEVENT_LAST = 12'(32'h323 + PMU_COUNTERS - 1);
  // 11..31 按 priv 1.12 架构存在但本实现硬连 0（读 0、写忽略、不陷入）
  localparam logic [11:0] CSR_MHPMEVENT_ARCH_LAST = 12'h33F;
  localparam logic [11:0] CSR_MCYCLE      = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET    = 12'hB02;
  localparam logic [11:0] CSR_MHPMCOUNTER3= 12'hB03;  // .. 0xB0A
  localparam logic [11:0] CSR_MHPMCOUNTER_LAST = 12'(32'hB03 + PMU_COUNTERS - 1);
  localparam logic [11:0] CSR_MHPMCOUNTER_ARCH_LAST = 12'hB1F;
  localparam logic [11:0] CSR_MXSTATUS    = 12'h7C0;
  localparam logic [11:0] CSR_MHINT       = 12'h7C5;
  localparam logic [11:0] CSR_MSCRATCH2    = 12'h7C6; // mrmr：读 0/写无效/不陷入
  // PMU 控制面（spec/pmu.md §3.2–§3.7；手册 ch15 表 15.3/15.4/15.7/15.13）
  localparam logic [11:0] CSR_MCOUNTERWEN = 12'h7C9; // 计数器 S 态写使能（表 15.4）
  localparam logic [11:0] CSR_MHPMCR      = 12'h7F0; // PMU 控制（表 15.3）
  localparam logic [11:0] CSR_MHPMSR      = 12'h7F1; // 起始触发 PC（表 15.13）
  localparam logic [11:0] CSR_MHPMER      = 12'h7F2; // 终止触发 PC（表 15.13，别名 mhpmep）
  localparam logic [11:0] CSR_SCOUNTOVF   = 12'hDA0; // S 级计数器溢出只读视图（表 15.7）
  // S 视图 PMU 寄存器族（spec/pmu.md §3.4–§3.5/§3.11；SCE 门控的 S 级视图）：
  //   shpmcr = mhpmcr 的 S 视图（不含 SCE）；shpmsr/shpmer = mhpmsr/mhpmer 的
  //   S 视图；scountinhibit = mcountinhibit 的 S 视图（逐位受 mcounterwen 门控）。
  //   shint/shint2（0x5C6/0x5C7）在实现集内但位域未知（csr.md U-4）⇒ 只做
  //   寄存器面（全宽存储）。
  localparam logic [11:0] CSR_SHINT        = 12'h5C6;
  localparam logic [11:0] CSR_SHINT2       = 12'h5C7;
  localparam logic [11:0] CSR_SCOUNTINHIBIT= 12'h5C8;
  localparam logic [11:0] CSR_SHPMCR       = 12'h5C9;
  localparam logic [11:0] CSR_SHPMSR       = 12'h5CA;
  localparam logic [11:0] CSR_SHPMER       = 12'h5CB;
  // cycle/instret 事件选择器（spec/pmu.md §3.9 / §15.3.11）：mhpmevent0(0x7E0)/
  // mhpmevent2(0x7E1)，位域同表 15.8（{OF,INH[2:0],evt[7:0]}，事件号固定）；
  // 受 mxstatus.OFINT 门控（OFINT=0 时读 0、写无效）。
  localparam logic [11:0] CSR_MHPMEVENT0   = 12'h7E0;
  localparam logic [11:0] CSR_MHPMEVENT2   = 12'h7E1;
  // 中断抑制的 mcounterwen 门控位：bit0=MCY、bit2=MIR、bit[10:3]=MHPM_3..10
  // （bit1 TM 保留；与 MCOUNTINHIBIT_WMASK 同布局）
  localparam logic [31:0] MCOUNTINHIBIT_MWEN_MASK = 32'h0000_07FD;
  // mcounterwen：bit1 保留（读 0、写忽略），其余可存储
  localparam logic [31:0] MCOUNTERWEN_WMASK = 32'hFFFF_FFFD;
  // mhpmcr：TS(63)/SCE(62)/PMDM(13)/PMDS(11)/PMDU(10)/TME(1:0)，其余保留读 0
  localparam int unsigned PM_TS   = 63;
  localparam int unsigned PM_SCE  = 62;
  localparam int unsigned PM_PMDM = 13;
  localparam int unsigned PM_PMDS = 11;
  localparam int unsigned PM_PMDU = 10;
  // mhpmcr：TS(63)/SCE(62)/PMDM(13)/PMDS(11)/PMDU(10)/TME(1:0)，其余保留读 0
  localparam logic [63:0] MHPMCR_WMASK =
      (64'd1 << PM_TS) | (64'd1 << PM_SCE) | (64'd1 << PM_PMDM) |
      (64'd1 << PM_PMDS) | (64'd1 << PM_PMDU) | 64'd3;
  // shpmcr：mhpmcr 的 S 视图（不含 SCE）；shpmsr/shpmer 全宽存储
  localparam logic [63:0] SHPMCR_WMASK =
      (64'd1 << PM_TS) | (64'd1 << PM_PMDM) | (64'd1 << PM_PMDS) |
      (64'd1 << PM_PMDU) | 64'd3;
  localparam logic [11:0] CSR_MHCR        = 12'h7C1; // 机器模式硬件配置（图 19.29）
  localparam logic [11:0] CSR_MCOR        = 12'h7C2; // 机器模式硬件操作（图 19.30，写 1 脉冲/自清）
  localparam logic [11:0] CSR_MCCR2       = 12'h7C3; // 机器模式 L2 配置（图 19.31）
  // ECC 上报 / 平台复位向量（spec/csr.md:306、:311「扩展存储面」与「平台 ID」两行）
  //   MCER2：L2 ECC 状态，软件只「写 0 清除」、不存储写入值（读恒 0，本核无 L2 ECC
  //          事件源 ⇒ 恒 0；写不陷入，与 MCER 同口径）
  //   MRVBR：复位向量只读镜像（= RESET_PC[39:0]）
  // MCER：L1/jTLB 错误状态（spec/ecc.md §2.1）。地址 0x7C8 同时被 sysmap 段 0 认领
  // （I-248/I-540）：I-581 的裁决是**读归 ECC、写照旧双落**（见 core_top 的读优先例外）。
  localparam logic [11:0] CSR_MCER        = 12'h7C8;
  localparam logic [11:0] CSR_MCER2       = 12'h7C4;
  localparam logic [11:0] CSR_MRVBR       = 12'h7C7;
  localparam logic [11:0] CSR_SCER2       = 12'h5C2; // S 视图：写 → cause 2（只读）
  // 扩展存储面（@spec-ref spec/ip/csr.md:311；掩码口径 A-203）
  //   mbeaddr/mllwp/mcontext 全 64 位存储；mzoneid=[43:0]；mllcpid=[2:0]；
  //   msbepa/msbepa2 = PA_W 位；mcper = bit0（SPER，复位 1）。
  localparam logic [11:0] CSR_MCONTEXT    = 12'h7A8; // 触发器上下文（全宽存储）
  localparam logic [11:0] CSR_MBEADDR     = 12'h7D8; // 全 64 位存储
  localparam logic [11:0] CSR_MCPER       = 12'h7D9; // bit0 = SPER，复位 1
  localparam logic [11:0] CSR_MZONEID     = 12'h7F5; // [43:0]
  localparam logic [11:0] CSR_MLLCPID     = 12'h7F6; // [2:0]
  localparam logic [11:0] CSR_MLLWP       = 12'h7F7; // 全 64 位存储
  localparam logic [11:0] CSR_MSBEPA      = 12'h7FB; // PA_W 位
  localparam logic [11:0] CSR_MSBEPA2     = 12'h7FC; // PA_W 位
  // ECC 注入控制（@spec-ref spec/ip/csr.md:311/:313 的 ECC 域）
  //   只做**寄存器面**：RAMID[31:29] | FATAL_INJ(bit1) | INJ_EN(bit0)。
  //   注错引擎不在本票（GC-07）：INJ_EN 写 1 不产生任何副作用。
  localparam logic [11:0] CSR_MEICR       = 12'h7D6;
  localparam logic [11:0] CSR_MEICR2      = 12'h7D7;
  localparam logic [63:0] MEICR_WMASK     = 64'h0000_0000_E000_0003;
  localparam logic [63:0] MZONEID_WMASK   = 64'h0000_0FFF_FFFF_FFFF;  // [43:0]
  localparam logic [63:0] MLLCPID_WMASK   = 64'h0000_0000_0000_0007;  // [2:0]
  localparam logic [63:0] MCPER_WMASK     = 64'h0000_0000_0000_0001;  // bit0
  localparam logic [63:0] MSBEPA_WMASK    = (64'd1 << PA_W) - 64'd1;  // PA_W 位
  // 调试/追踪触发器组（表 4.3；§19.1.8 图 19.9–19.14）。本核只有寄存器面，
  // 无触发器引擎 ⇒ 见下方 T*_WMASK 的口径说明。
  localparam logic [11:0] CSR_TSELECT     = 12'h7A0;
  localparam logic [11:0] CSR_TDATA1      = 12'h7A1;
  localparam logic [11:0] CSR_TDATA2      = 12'h7A2;
  localparam logic [11:0] CSR_TDATA3      = 12'h7A3;
  localparam logic [11:0] CSR_TINFO       = 12'h7A4; // 只读能力位图（图 19.13）
  localparam logic [11:0] CSR_TCONTROL    = 12'h7A5;
  // 调试模式寄存器组（表 4.3 p64；§19.1.9 图 19.16 / p381–p383）
  //   仅 Debug Mode 可访问（Debug 0.13.2 §4.1）；本核实现 0x7B0–0x7B3 四笔，
  //   0x7B4–0x7BF 未实现（访问非法，不静默读 0）。
  localparam logic [11:0] CSR_DCSR        = 12'h7B0;
  localparam logic [11:0] CSR_DPC         = 12'h7B1;
  localparam logic [11:0] CSR_DSCRATCH0   = 12'h7B2;
  localparam logic [11:0] CSR_DSCRATCH1   = 12'h7B3;
  // 机器模式 Cache 访问扩展组（表 4.6；§19.4.3 图 19.42–19.44，PDF p409–411）
  localparam logic [11:0] CSR_MCINS       = 12'h7D2;
  localparam logic [11:0] CSR_MCINDEX     = 12'h7D3;
  localparam logic [11:0] CSR_MCDATA0     = 12'h7D4; // 只读（图 19.44）
  localparam logic [11:0] CSR_MCDATA1     = 12'h7D5; // 只读（图 19.44）
  localparam logic [11:0] CSR_MVENDORID   = 12'hF11;
  localparam logic [11:0] CSR_MARCHID     = 12'hF12;
  localparam logic [11:0] CSR_MIMPID      = 12'hF13;
  localparam logic [11:0] CSR_MHARTID     = 12'hF14;
  localparam logic [11:0] CSR_MCONFIGPTR  = 12'hF15;
  // 厂商平台 ID / 调试信息只读组（@spec-ref spec/ip/csr.md:306）：全部读 0，
  //   写 → cause 2（RO 编码 0x11）。m3_csr_ext2 §C 逐地址读它们并要求不陷入。
  localparam logic [11:0] CSR_MCPUID      = 12'hFC0;
  localparam logic [11:0] CSR_MAPBADDR    = 12'hFC1;
  localparam logic [11:0] CSR_MAPBADDR2   = 12'hFC3;
  localparam logic [11:0] CSR_MHALTCAUSE  = 12'hFE0;
  localparam logic [11:0] CSR_MDBGINFO    = 12'hFE1;
  localparam logic [11:0] CSR_MPCFIFO     = 12'hFE2;
  localparam logic [11:0] CSR_MDBGINFO2   = 12'hFE3;

  // ---- CSR 地址（标准 S）-------------------------------------------------
  localparam logic [11:0] CSR_SSTATUS     = 12'h100;
  localparam logic [11:0] CSR_SIE         = 12'h104;
  localparam logic [11:0] CSR_STVEC       = 12'h105;
  localparam logic [11:0] CSR_SCOUNTEREN  = 12'h106;
  localparam logic [11:0] CSR_SENVCFG     = 12'h10A;
  localparam logic [11:0] CSR_SSCRATCH    = 12'h140;
  localparam logic [11:0] CSR_SEPC        = 12'h141;
  localparam logic [11:0] CSR_SCAUSE      = 12'h142;
  localparam logic [11:0] CSR_STVAL       = 12'h143;
  localparam logic [11:0] CSR_SIP         = 12'h144;
  localparam logic [11:0] CSR_STIMECMP    = 12'h14D;
  localparam logic [11:0] CSR_SATP        = 12'h180;
  localparam logic [11:0] CSR_SCONTEXT    = 12'h5A8; // trigger 匹配用的 S 态 context

  // ---- CSR 地址（标准 U / 计数器视图）------------------------------------
  localparam logic [11:0] CSR_FXCR        = 12'h800; // 用户模式扩展浮点控制（表 4.8 / 图 19.50）
  localparam logic [11:0] CSR_FFLAGS      = 12'h001;
  localparam logic [11:0] CSR_FRM         = 12'h002;
  localparam logic [11:0] CSR_FCSR        = 12'h003;
  localparam logic [11:0] CSR_CYCLE       = 12'hC00;
  localparam logic [11:0] CSR_TIME        = 12'hC01;
  localparam logic [11:0] CSR_INSTRET     = 12'hC02;
  localparam logic [11:0] CSR_HPMCOUNTER3 = 12'hC03;  // .. 0xC0A
  localparam logic [11:0] CSR_HPMCOUNTER_LAST = 12'(32'hC03 + PMU_COUNTERS - 1);
  // 11..31 按 priv 1.12 架构存在但硬连 0（读 0、写忽略、不陷入）——与
  // MHPMCOUNTER/MHPMEVENT 的 ARCH_LAST 同口径；缺这两笔会让 0xC12/0xC1F/
  // 0x5F2.. 落成“未实现 ⇒ cause 2”（m5_pmu 的 hpmcounter18/31 实测）。
  localparam logic [11:0] CSR_HPMCOUNTER_ARCH_LAST  = 12'hC1F;
  localparam logic [11:0] CSR_SHPMCOUNTER_ARCH_LAST = 12'h5FF;
  localparam logic [11:0] CSR_SCYCLE      = 12'h5E0;
  localparam logic [11:0] CSR_SINSTRET    = 12'h5E2;
  localparam logic [11:0] CSR_SHPMCOUNTER3= 12'h5E3;  // .. 0x5EA
  localparam logic [11:0] CSR_SHPMCOUNTER_LAST = 12'(32'h5E3 + PMU_COUNTERS - 1);

  // ---- CSR 地址（PMP / 安全配置）----------------------------------------
  localparam logic [11:0] CSR_PMPCFG0     = 12'h3A0;
  localparam logic [11:0] CSR_PMPADDR0    = 12'h3B0;
  localparam logic [11:0] CSR_MSECCFG     = 12'h747;
  localparam int unsigned PMP_CFG_WORDS   = PMP_ENTRIES / 8;   // 16 项 => 2 个字
  localparam int unsigned PMP_ADDR_W      = PA_W - 2;          // 存 PA[PA_W-1:2]

  // ---- mstatus / sstatus 位号（图 19.1 p366–p368）------------------------
  localparam int unsigned MS_SIE   = 1;
  localparam int unsigned MS_MIE   = 3;
  localparam int unsigned MS_SPIE  = 5;
  localparam int unsigned MS_MPIE  = 7;
  localparam int unsigned MS_SPP   = 8;
  localparam int unsigned MS_VS_L  = 9;
  localparam int unsigned MS_VS_H  = 10;
  localparam int unsigned MS_MPP_L = 11;
  localparam int unsigned MS_FS_L  = 13;
  localparam int unsigned MS_XS_L  = 15;
  localparam int unsigned MS_MPRV  = 17;
  localparam int unsigned MS_SUM   = 18;
  localparam int unsigned MS_MXR   = 19;
  localparam int unsigned MS_TVM   = 20;
  localparam int unsigned MS_TW    = 21;
  localparam int unsigned MS_TSR   = 22;
  localparam int unsigned MS_UXL_L = 32;
  localparam int unsigned MS_SXL_L = 34;
  localparam int unsigned MS_SD    = 63;

  // mstatus 可写字段掩码（S 态视图另见 sstatus_mask()）
  localparam logic [63:0] MSTATUS_WMASK =
      (64'd1 << MS_SIE) | (64'd1 << MS_MIE) | (64'd1 << MS_SPIE) |
      (64'd1 << MS_MPIE) | (64'd1 << MS_SPP) |
      (64'd3 << MS_MPP_L) | (64'd3 << MS_FS_L) |
      (64'd1 << MS_MPRV) | (64'd1 << MS_SUM) | (64'd1 << MS_MXR) |
      (64'd1 << MS_TVM) | (64'd1 << MS_TW) | (64'd1 << MS_TSR);
  // S 视图可写：SIE/SPIE/SPP/FS/SUM/MXR（M-only 位在 S 视图读 0 写无效）
  localparam logic [63:0] SSTATUS_WMASK =
      (64'd1 << MS_SIE) | (64'd1 << MS_SPIE) | (64'd1 << MS_SPP) |
      (64'd3 << MS_FS_L) | (64'd1 << MS_SUM) | (64'd1 << MS_MXR);
  // sstatus 暴露给 S/U 的位（其余读 0）
  localparam logic [63:0] SSTATUS_RMASK =
      (64'd1 << MS_SIE) | (64'd1 << MS_SPIE) | (64'd1 << MS_SPP) |
      (64'd3 << MS_FS_L) | (64'd3 << MS_VS_L) | (64'd1 << MS_SUM) |
      (64'd1 << MS_MXR) | (64'd1 << MS_UXL_L) | (64'd1 << MS_SD);
  localparam logic [63:0] MSTATUS_RESET = (64'd1 << MS_SPP) | (64'd3 << MS_MPP_L);

  // ---- mxstatus 位号（图 19.28 p393–p395，A-198 定案）--------------------
  localparam int unsigned MX_PM_L      = 30;  // 只读，当前特权镜像
  localparam int unsigned MX_COPINSTEE = 24;
  localparam int unsigned MX_ZKTE      = 23;  // 只读恒 1
  localparam int unsigned MX_CUST_ISA_EE   = 22;
  localparam int unsigned MX_INSDE     = 19;
  localparam int unsigned MX_CLINTEE   = 17;
  localparam int unsigned MX_UCME      = 16;
  localparam int unsigned MX_MM        = 15;
  localparam int unsigned MX_PMDM      = 13;
  localparam int unsigned MX_PMDS      = 11;
  localparam int unsigned MX_PMDU      = 10;
  localparam int unsigned MX_SPCE      = 9;
  localparam int unsigned MX_OFINT     = 8;
  localparam logic [63:0] MXSTATUS_WMASK =
      (64'd1 << MX_COPINSTEE) | (64'd1 << MX_CUST_ISA_EE) | (64'd1 << MX_INSDE) |
      (64'd1 << MX_CLINTEE) | (64'd1 << MX_UCME) | (64'd1 << MX_MM) |
      (64'd1 << MX_PMDM) | (64'd1 << MX_PMDS) | (64'd1 << MX_PMDU) |
      (64'd1 << MX_SPCE) | (64'd1 << MX_OFINT);
  // 存储复位值：ZKTE+MM（PM 由当前特权派生，故读回 0xC080_8000）
  localparam logic [63:0] MXSTATUS_RESET = (64'd1 << MX_ZKTE) | (64'd1 << MX_MM);
  localparam logic [63:0] MXSTATUS_RO    = (64'd1 << MX_ZKTE);

  // ---- menvcfg/senvcfg 位号（R3S1 §19.1.4.1 p374 + Svadu/Svpbmt）--------
  localparam int unsigned ME_FIOM = 0;
  localparam int unsigned ME_CBIE_L = 4;
  localparam int unsigned ME_CBCFE = 6;
  localparam int unsigned ME_CBZE  = 7;
  localparam int unsigned ME_ADUE  = 61;   // Svadu：PTE A/D 硬件置位使能
  localparam int unsigned ME_PBMTE = 62;
  localparam int unsigned ME_STCE  = 63;

  // ---- menvcfg/senvcfg 可写位掩码 ---------------------------------------
  // menvcfg 独有位：STCE(63)/PBMTE(62)/ADUE(61)；senvcfg 无这三位（R3S1 §19.2.2.1）。
  localparam logic [63:0] MENVCFG_WMASK =
      (64'd1 << ME_STCE) | (64'd1 << ME_PBMTE) | (64'd1 << ME_ADUE) |
      (64'd1 << ME_CBZE) | (64'd1 << ME_CBCFE) | (64'd3 << ME_CBIE_L) |
      (64'd1 << ME_FIOM);
  localparam logic [63:0] SENVCFG_WMASK =
      (64'd1 << ME_CBZE) | (64'd1 << ME_CBCFE) | (64'd3 << ME_CBIE_L) |
      (64'd1 << ME_FIOM);
  // ---- mhint 实现位（A-206 as-built：其余位读 0）-------------------------
  // bit0 = LPE（loop 使能，fe_mhint_lpe_i）：此前漏写 ⇒ 软件置 LPE 被掩掉、
  // loop buffer 永不武装（FE-13；`csr_mhint[0]` -> fetch_top 的接线见 core_top）。
  localparam logic [63:0] MHINT_WMASK =
      (64'd1 << 19) | (64'd3 << 13) | (64'd1 << 8) |
      (64'd1 << 5) | (64'd1 << 3) | (64'd1 << 2) | (64'd1 << 0);

  // ---- mhcr 位号（图 19.29 逐格还原；厂商 core_ifu.s 宏互证）--------------
  //   bit0 IE / bit1 DE / bit2 WA / bit3 WB(固定 1) / bit4 RS / bit5 BPE /
  //   bit6 BTB / bit7 IBPE / bit8 WBR(固定 1) / bit12 L0BTB；
  //   SCK=[18:16] 固定 0，其余保留读 0、写忽略。
  // @ledger I-107（文档位号错）：spec/design/mas_bpu.md §6 / 假设 A-BPU-12 把
  //   RS/BPE/BTB/IBPE/WBR/L0BTB 记成 3/4/5/6/7/8，与本节（图 19.29 + 厂商宏
  //   BPE=0x20、BTB=0x40、IBPE=0x80、RS=0x10、L0BTB=0x1000）冲突；改文档前
  //   以本常量为准。
  localparam int unsigned MH_IE   = 0;
  localparam int unsigned MH_DE   = 1;
  localparam int unsigned MH_WA   = 2;
  localparam int unsigned MH_WB   = 3;
  localparam int unsigned MH_RS   = 4;
  localparam int unsigned MH_BPE  = 5;
  localparam int unsigned MH_BTB  = 6;
  localparam int unsigned MH_IBPE = 7;
  localparam int unsigned MH_WBR  = 8;
  localparam int unsigned MH_L0BTB = 12;
  localparam logic [63:0] MHCR_WMASK =
      (64'd1 << MH_IE) | (64'd1 << MH_DE) | (64'd1 << MH_WA) |
      (64'd1 << MH_RS) | (64'd1 << MH_BPE) | (64'd1 << MH_BTB) |
      (64'd1 << MH_IBPE) | (64'd1 << MH_L0BTB);
  // OpenPifV3 固定位：WB=1（只支持写回）、WBR=1（支持写突发）
  localparam logic [63:0] MHCR_RO = (64'd1 << MH_WB) | (64'd1 << MH_WBR);
  // 存储复位值 = 0x11FF 的存储位部分（A-173：复位即开 cache/预测；bit12=L0BTB）
  localparam logic [63:0] MHCR_RESET = 64'h0000_0000_0000_11FF & MHCR_WMASK;

  // ---- mccr2（A-210 as-built：可写位 L2EN/TPRF/DLTNCY/TLTNCY/IPRF/PAE）----
  // @ledger I-108（位图冲突）：手册图 19.31 逐格还原 + 厂商 core_l2c.s 宏
  //   （L2EN=0x8→bit3、RFE=0x1→bit0、DLTNCY slli16、DSETUP slli19、TLTNCY
  //   slli22、TSETUP slli25、IPRF 0x6000_0000、TPRF 0x8000_0000）给出的映射与
  //   A-210 / spec/ip/csr.md / ISS mccr2Mask **互为镜像**。本实现按 A-210
  //   （i99 判据同源、当前无功能消费者）；若改按手册，须同改 i99 的 CHECK3。
  localparam logic [63:0] MCCR2_WMASK = 64'h0000_0001_CE71_0001;
  // 硬件只读镜像：RFE(3) 固定 1（严格包含性）、ECCEN(1)/TSETUP(19)/DSETUP(24)
  // 取当前 L2 参数（ECC_L2_IMPL=0、延时参数 0）⇒ 读 0。
  localparam logic [63:0] MCCR2_RO    = 64'd1 << 3;
  localparam logic [63:0] MCCR2_RESET = 64'h0000_0000_0000_0009 & MCCR2_WMASK;

  // ---- fcsr 家族（I-143）-------------------------------------------------
  //   本核把 fcsr 放在 CSR 文件里（唯一权威存储，csr.md §3.4）：
  //     `fflags`（0x001，U-RW）= fcsr[4:0]     —— FPU 经 `i_fp_flags_we/i_fp_flags`
  //                                             把退役 FP 结果的异常标志**累积**（按位或）；
  //     `frm`    （0x002，U-RW）= fcsr[7:5]     —— **纯存储**（不 WARL 收敛）：0..7 全部
  //                                             可存，含保留编码 5/6/7（I-149 裁定）；
  //     `fcsr`   （0x003，U-RW）= {frm, fflags} —— 读是同一存储的视图，写同源更新两者。
  //   frm 不做 WARL 的依据（F §11.2）：规范把「保留 frm」的违法性绑在**使用它的指令**上——
  //   不使用动态舍入的 FP 指令在 frm=5..7 时照常执行，而 `rm=DYN` 的指令取到 5..7 必须
  //   投递非法指令异常。存储面掩成 0..4 会让后一条永远不可达，故合法性判在 FPU
  //   （`rm_eff = (rm==DYN)?frm:rm` + `fp_rm_legal`），不在 CSR。
  localparam int unsigned FCSR_FFLAGS_L = 0;   // fflags[4:0]
  localparam int unsigned FCSR_FRM_L    = 5;   // frm[2:0]
  localparam logic [4:0]  FFLAGS_WMASK  = 5'h1F;
  localparam logic [4:0]  FFLAGS_RESET = 5'd0;
  localparam logic [2:0]  FRM_RESET    = 3'd0; // RNE

  // ---- fxcr（图 19.50 + A-145/A-158 as-built + I-143 同源）----------------
  //   bit31 BP16 / bit23 QNANCH / bit6 BF16 是本寄存器**自有存储**；
  //   bit[26:24] RM 是 `fcsr.frm` 的映射视图（读视图 + 写穿），
  //   bit[4:0] fflags 是 `fcsr.fflags` 的映射视图（读视图 + 写穿），
  //   bit5 FE = |fflags 是派生只读位（写忽略）。
  //   即 `fcsr` 仍是 flags/frm 的唯一权威存储，`fxcr` 不另存一份（csr.md §3.4）。
  localparam int unsigned FX_BP16   = 31;
  localparam int unsigned FX_RM_L   = 24;
  localparam int unsigned FX_QNANCH = 23;
  localparam int unsigned FX_BF16   = 6;
  localparam int unsigned FX_FE     = 5;
  localparam int unsigned FX_FFLAGS_L = 0;
  // 软件可写位（含映射视图位；RM/fflags 不落在 fxcr 自己的寄存器里）
  localparam logic [63:0] FXCR_WMASK =
      (64'd1 << FX_BP16) | (64'd7 << FX_RM_L) | (64'd1 << FX_QNANCH) |
      (64'd1 << FX_BF16) | (64'd1 << FX_FE) | (64'd31 << FX_FFLAGS_L);
  // fxcr 自身存储的可写位（RM/fflags/FE 走 fcsr 存储，不在此列）
  localparam logic [63:0] FXCR_STORE_WMASK =
      (64'd1 << FX_BP16) | (64'd1 << FX_QNANCH) | (64'd1 << FX_BF16);
  // @ledger I-109（FXCR.BP16 未接线）：本副本 FPU 无 bf16 数据通路，BP16 只存储。
  localparam logic [63:0] FXCR_RESET = 64'd0;

  // ==== mcor 操作位（脉冲口径）============================================
  // 图 19.30 错行 ⇒ 只登记**有厂商宏互证**的操作位；其余位不定义位置，
  // o_mcor_pulse 按全宽透传写入值（消费者只取下列位；TLB_INV/L0BTB_INV/
  // RAS_INV 待原厂位图补录，届时只加常量，不改 RTL）。
  //   厂商 core_ifu.s：CACHESEL 用 `csrsi mcor,0x1` / `csrci mcor,0x2`；
  //   INV 用 `csrsi mcor,0x10`（bit4）；BHT_INV `li 0x10000`(16)、
  //   BTB_INV `li 0x20000`(17)、IBP_INV `li 0x40000`(18)。
  //   厂商 ct_idcache_oper.s：DCACHE_CLR_ALL 用 `li 0x20` ⇒ CLR = bit5。
  localparam int unsigned MCOR_CACHESEL_L = 0;   // [1:0]
  localparam int unsigned MCOR_CACHESEL_W = 2;
  localparam int unsigned MCOR_INV        = 4;
  localparam int unsigned MCOR_CLR        = 5;
  localparam int unsigned MCOR_BHT_INV    = 16;
  localparam int unsigned MCOR_BTB_INV    = 17;
  localparam int unsigned MCOR_IBP_INV    = 18;

  // ==== 调试模式寄存器组（I-167 P7-5；表 4.3 / §19.1.9）===================
  // dcsr 位号 = RISC-V External Debug 0.13.2 §4.1 的标准布局（UM 图 19.16 的
  // drawio 文本层只给出字段名，未给位号；标准布局与 mas_dm.md §4 的口径一致）：
  //   [31:28] xdebugver | [27:16] 0 | [15] ebreakm | [14] 0 | [13] ebreaks
  //   [12] ebreaku | [11] stepie | [10] stopcount | [9] stoptime | [8:6] cause
  //   [5] 0 | [4] mprven | [3] nmip | [2] step | [1:0] prv
  //   - xdebugver[31:28] 只读恒 4（支持 Debug 0.13.2）；
  //   - nmip[3] 只读 0（本核无 NMI）；
  //   - cause[8:6] 软件可写（DM 用抽象 CSR 写置原因），硬件在进入调试时覆写；
  //   - prv[1:0] 是 WARL：2 为保留编码，写 2 收敛到 3（Debug 0.13.2 §4.1）。
  localparam int unsigned DC_XDEBUGVER_L = 28;
  localparam int unsigned DC_EBREAKM     = 15;
  localparam int unsigned DC_EBREAKS     = 13;
  localparam int unsigned DC_EBREAKU     = 12;
  localparam int unsigned DC_STEPIE      = 11;
  localparam int unsigned DC_STOPCOUNT   = 10;
  localparam int unsigned DC_STOPTIME    = 9;
  localparam int unsigned DC_CAUSE_L     = 6;   // [8:6]
  localparam int unsigned DC_MPRVEN      = 4;
  localparam int unsigned DC_NMIP        = 3;   // 只读 0
  localparam int unsigned DC_STEP        = 2;
  localparam int unsigned DC_PRV_L       = 0;   // [1:0]
  // 可写字段掩码（xdebugver / nmip 只读，不在掩码内）
  localparam logic [63:0] DCSR_WMASK =
      (64'd1 << DC_EBREAKM) | (64'd1 << DC_EBREAKS) | (64'd1 << DC_EBREAKU) |
      (64'd1 << DC_STEPIE) | (64'd1 << DC_STOPCOUNT) | (64'd1 << DC_STOPTIME) |
      (64'd7 << DC_CAUSE_L) | (64'd1 << DC_MPRVEN) | (64'd1 << DC_STEP) |
      (64'd3 << DC_PRV_L);
  // 只读派生位：xdebugver=4（图 19.16 Reset 行 "0x4"；其余字段复位 0，含 prv=0）
  localparam logic [63:0] DCSR_RO    = (64'd4 << DC_XDEBUGVER_L);
  localparam logic [63:0] DCSR_RESET = DCSR_RO;
  // 进入调试的原因编码（§19.1.9.1 CAUSE 枚举；0 = 非调试进入/无原因）
  localparam logic [2:0] DCSR_CAUSE_NONE        = 3'd0;
  localparam logic [2:0] DCSR_CAUSE_EBREAK      = 3'd1;
  localparam logic [2:0] DCSR_CAUSE_TRIGGER     = 3'd2;
  localparam logic [2:0] DCSR_CAUSE_HALTREQ     = 3'd3;
  localparam logic [2:0] DCSR_CAUSE_STEP        = 3'd4;
  localparam logic [2:0] DCSR_CAUSE_RESETHALTREQ= 3'd5;
  // PB（program buffer）/ITR 取指窗口的 PC 基址：核内实现自定（Debug 0.13.2 §4.1
  // 允许），只用于被注入指令的 PC 归属，**不访存**。progbuf[idx] 的 PC =
  // PB_BASE + 4*idx；ITR（idx=4'hF）的 PC = PB_BASE + 4*15。
  // 选 0x1F00_0000 与厂商 debug 例的 PB 访存地址（0x1F00_5000）同区，便于波形
  // 对照；本核注入路径不产生对该地址的取指/数据访问。
  localparam logic [63:0] PB_BASE = 64'h0000_0000_1F00_0000;
  // progbuf 索引编码：4'hF = ITR（mas_debug.md §6）；可用 progbuf 条目 0..14
  localparam logic [3:0]  PB_IDX_ITR  = 4'hF;
  localparam logic [3:0]  PB_IDX_LAST = 4'hE;

  // ==== 调试/追踪触发器组（I-106）==========================================
  // 本组只做**寄存器面**：无触发器引擎 ⇒ 不产生断点/触发动作，tselect 不切换
  // 物理触发器（单存储面），tdata* 不做 TYPE 硬连（mcontrol TYPE=2 / 可配置
  // 触发器复位 0x5 的区分需要"第 n 个触发器是哪种类型"才成立，本核未建模）。
  //
  // tselect：SELECT = 当前选中的触发器编号。
  //   图 19.9 位图逐格还原（PNG 列框线 px 59.5/866.5/928.5 → drawio 28.5/
  //   414.9/444.6，OCR 数字 63/4/3/0 的中心 34.4/414.4/421.1/443.2）给出
  //   SELECT 占 cell [414.9,444.6]：数字 0 在右边界、4 在左边界 ⇒ 5 bit
  //   [4:0]（数字 4 也可读成 bit5|4 的分界，按 5 bit 实现最保守）。
  localparam logic [63:0] TSELECT_WMASK = 64'h0000_0000_0000_001F;
  // tdata1：TYPE=[63:60]、DEMODE（图 19.10：数字 63/6059/58/0 + 标签
  //   TYPE/DEMODE/DATA），其余 DATA 含义由 TYPE 决定（RISC-V External Debug
  //   0.13.2 §5.2，手册未转录）⇒ **全宽存储**（A-30 哑寄存器口径），不掩码。
  // tdata2：DATA[63:0]（图 19.11 全宽）⇒ 全宽存储。
  // tdata3：MVALUE/MSELECT（高 32 位）+ SVALUE/SSELECT（低 32 位，图 19.12
  //   两行；SSELECT 2 bit、MSELECT 1 bit）⇒ 全宽存储（字段位号 OCR 不唯一）。
  // tcontrol：MTE/MPTE（图 19.14）。图 19.14 的数字（98/76/4/3/2/0）与标签
  //   MTE/MPTE 位置互不自洽（OCR 行错位），且厂商 max_power/didt 用例把
  //   `la BKPT` 的**完整地址**写进 tcontrol 而不回读 ⇒ 全宽存储。
  //   若后续接触发器引擎，按 §19.1.8.6 补 MTE/MPTE 掩码（标准 Debug 0.13.2
  //   为 bit3/bit7，本核待原厂位图确认）。
  localparam logic [63:0] TDATA_WMASK    = {64{1'b1}};
  localparam logic [63:0] TCONTROL_WMASK = {64{1'b1}};
  // tinfo（图 19.13）：INFO[31:0] 只读能力位图。手册字面值（U-D-1）：
  //   mcontrol 类单元 = 0x0000_0100；最后一个「可配置」单元 = 0x0011_1000。
  //   本副本无触发器引擎，但 tselect 按 4 个单元建模（m5_trig 写 1..3 读回），
  //   故 0..2 报 mcontrol、3 报可配置；tselect ≥ 4 无对应单元 ⇒ 读 0。
  localparam logic [31:0] TINFO_MCONTROL_V = 32'h0000_0100;
  localparam logic [31:0] TINFO_FLEXIBLE_V = 32'h0011_1000;
  localparam logic [63:0] TSELECT_N_TRIG   = 64'd4;

  // ==== 机器模式 Cache 访问扩展组（I-106）==================================
  // mcins（图 19.42）：R = bit0（1 = 发起 Cache 读请求），图上另画出 bit1 一列
  //   但无字段名；厂商 A 后续手册把 op 编码放在高位、本版未转录 ⇒ 全宽存储。
  // mcindex（图 19.43）：INDEX / WAY / RID 三段。图与厂商宏互相印证到
  //   INDEX=[20:0]（厂商注释 "mcindex_INDEX=21'h3fc0"）、RID 低位 = bit28
  //   （0x1000_0000=RID 1、0x2000_0000=RID 2、0x3000_0000=RID 3），但 RID
  //   宽度在"4 bit（厂商注释 mcindex_RID=4'h）"与"5 bit（RID 枚举到 25）"
  //   之间不唯一 ⇒ 全宽存储，不掩码（RID/WAY/INDEX 消费者落地时再定）。
  // mcdata0/1（图 19.44）：DATA[63:0]，手册明写**机器模式只读**
  //   （§19.4.3.3「读写权限是机器模式只读」）⇒ 不存储、读 0、写被
  //   `csr_ro_addr` 拦下（模块级 + E1 共用 pkg 的地址表 ⇒ 写投递 cause 2）。
  localparam logic [63:0] MCINS_WMASK   = {64{1'b1}};
  localparam logic [63:0] MCINDEX_WMASK = {64{1'b1}};

  // ---- 中断编号与掩码（exceptions.md §1.2）-------------------------------
  localparam int unsigned IRQ_SSI   = 1;
  localparam int unsigned IRQ_MSI   = 3;
  localparam int unsigned IRQ_STI   = 5;
  localparam int unsigned IRQ_MTI   = 7;
  localparam int unsigned IRQ_SEI   = 9;
  localparam int unsigned IRQ_MEI   = 11;
  localparam int unsigned IRQ_LCOFI = 13;
  localparam int unsigned IRQ_MCIP  = 16;
  localparam logic [16:0] IRQ_MASK = (17'd1 << IRQ_SSI) | (17'd1 << IRQ_MSI) |
                                     (17'd1 << IRQ_STI) | (17'd1 << IRQ_MTI) |
                                     (17'd1 << IRQ_SEI) | (17'd1 << IRQ_MEI) |
                                     (17'd1 << IRQ_LCOFI) | (17'd1 << IRQ_MCIP);
  // `mie` 的 WARL 可写位 = 本核**实现了中断源**的那几位（I-158）：
  //   SSIE(1) MSIE(3) STIE(5) MTIE(7) SEIE(9) MEIE(11) LCOFIE(13) MCIE(16)
  //   —— 与 R3S1 §19.1.2.5 图 19.3 / spec/ip/csr.md §2.1 的 `mie` 位集合逐位一致。
  // 位 0/2/4（USIE/UTIE/UEIE）与 6/8/10/12/14/15 无中断源 ⇒ 只读 0（写忽略）。
  // 厂商 ISA_IMAC 的证据（logs/vendor_tb/build/ISA_IMAC/ISA_IMAC.elf 反汇编）：
  //   `MIE_CSRRWL` 写全 1 后 `csrr ra,mie` 再 `and ra,0xFFF`，期望 **0xAAA**
  //   （⇒ 位 1/3/5/7/9/11 全可写，不是只有 1/3）；
  //   `MIE_CSRRWI` 写 zimm=31 后读回期望 **0xA**（31 只落 [4:0]，0/2/4 被 WARL 挡掉）。
  localparam logic [16:0] MIE_WMASK = IRQ_MASK;
  // mideleg 可写位：M 态三源 3/7/11 硬连 0（A-39）
  localparam logic [16:0] MIDELEG_WMASK = (17'd1 << IRQ_SSI) | (17'd1 << IRQ_STI) |
                                          (17'd1 << IRQ_SEI) | (17'd1 << IRQ_LCOFI) |
                                          (17'd1 << IRQ_MCIP);
  // medeleg 可写位（system.md §5 委托表 + priv 1.10 §4.1.8）：
  //   - 可写：异常 0..9、12、13、15（bit3 断点在本实现固定从 M 处理，见 system.md §5；
  //     故 bit3 硬连 0，trap 单元同时显式拒绝 cause 3/11）。
  //   - 只读 0：bit10/bit14（保留异常码，本实现不产生也不可委托）、
  //     bit11（M ecall 不可委托）、bit16（medeleg 仅低 16 位有效，A-29）。
  localparam logic [16:0] MEDELEG_WMASK = 17'hB3F7;

  // mip 中软件可写位：SSIP/STIP/SEIP（委托后 S 通过 sip 写同一存储）
  localparam logic [16:0] MIP_SW_WMASK = (17'd1 << IRQ_SSI) | (17'd1 << IRQ_STI) |
                                          (17'd1 << IRQ_SEI);

  // ---- 特权编码（与 trap 输出一致）---------------------------------------
  localparam logic [1:0] PRV_U = 2'd0;
  localparam logic [1:0] PRV_S = 2'd1;
  localparam logic [1:0] PRV_M = 2'd3;

  // ---- satp --------------------------------------------------------------
  localparam int unsigned SATP_MODE_L = 60;
  localparam int unsigned SATP_ASID_L = 44;
  localparam logic [3:0] SATP_MODE_BARE = 4'd0;
`ifdef OPENPIF_SV48
  localparam logic [3:0] SATP_MODE_SV   = 4'd9;   // Sv48
`else
  localparam logic [3:0] SATP_MODE_SV   = 4'd8;   // Sv39
`endif
  localparam logic [43:0] SATP_PPN_MASK = 44'hF_FFFF_FFFF;

  // ---- 返回 openpif_csr 的非法类别（用于调试/覆盖）------------------------
  typedef enum logic [2:0] {
    ILL_NONE        = 3'd0,
    ILL_PRIV        = 3'd1,  // 特权不足
    ILL_RO          = 3'd2,  // 只读 CSR 被写
    ILL_UNIMPL      = 3'd3,  // 地址不在实现集
    ILL_TVM         = 3'd4,  // TVM 下 S 访问 satp / sfence
    ILL_COUNTER     = 3'd5,  // 计数器未授权 / 无写权限
    ILL_MISC        = 3'd6   // 其它（stimecmp 授权、mhint 等）
  } csr_ill_e;

  // ------------------------------------------------------------------------
  // 只读 CSR 地址判定（I-111）
  //   ISA 通用编码（csr[11:10]==2'b11）覆盖不到实现集里的 01 编码只读地址
  //   （mcdata0/1 = 0x7D4/0x7D5、mrvbr = 0x7C7）⇒ 由本函数给出**地址级**判据。
  //   openpif_csr 的模块级写判决与 openpif_ex_sys 的 E1 写拦截共用这一处，
  //   避免两份列表再次漂移（E1 必须在写只读 CSR 时补 trap：core_top 的读探针
  //   用 CSR_NOP，模块级 `wr_is_write` 项在探针上恒 0）。
  // ------------------------------------------------------------------------
  function automatic logic csr_ro_addr(input logic [11:0] a);
    logic r;
    r = 1'b0;
    unique case (a)
      CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MHARTID, CSR_MCONFIGPTR,
      CSR_MCPUID, CSR_MAPBADDR, CSR_MAPBADDR2, CSR_MHALTCAUSE,
      CSR_MDBGINFO, CSR_MPCFIFO, CSR_MDBGINFO2,
      CSR_MCDATA0, CSR_MCDATA1,
      CSR_MRVBR,
      CSR_SCOUNTOVF,
      CSR_TINFO,
      CSR_CYCLE, CSR_TIME, CSR_INSTRET: r = 1'b1;
      default: r = 1'b0;
    endcase
    if ((a >= CSR_HPMCOUNTER3) && (a <= CSR_HPMCOUNTER_ARCH_LAST)) r = 1'b1;
    return r;
  endfunction

endpackage
