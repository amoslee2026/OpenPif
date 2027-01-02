---
title: OpenPif（原 OPENPIF）ISS I0 CSR 矩阵
type: list
purpose: checklist
status: draft
version: "1.0.0"
created: 2026-11-12
audience: both
direction: output
tags: [iss, csr, matrix, openpif]
related_docs:
  - iss_contract.md
  - iss_matrix_isa.md
  - iss_matrix_mem.md
  - assumptions.md
section_meta: []
---

# CSR 矩阵（ISS I0）

逐行取自 R3S1 手册表 4.3 至表 4.8（§4.6，PDF p62–68），细则页为附录 C（§19，PDF p365–420）。「权限」用 M/S/U/D 表示机器/超级用户/用户/调试模式，RW/RO 表示读写。「PDF 页」为表 4.x 所在页，「附录页」为该寄存器在附录 C 的条目页；`—` 表示附录 C 无该条目（缺口见表末）。

状态定义：`READY` = 实现进 `csr_defs.go`；`NEEDS_SPEC` = 在范围内但手册缺位号或细则；`OUT_OF_SCOPE` = 不建模硬件行为，但 `csr.go` 仍须登记为哑寄存器以免误报非法指令异常。

## 0 快速导航

| 我需要... | 章节 |
|---|---|
| 查机器模式 CSR 与地址 | §1 |
| 查超级用户/用户模式 CSR | §2 |
| 看缺口与哑寄存器策略 | §3 |

## 1 机器模式 CSR

| CSR | 地址 | 权限 | 位域要点 | PDF 页 | 附录页 | 状态 |
|---|---|---|---|---|---|---|
| `mvendorid` | 0xF11 | M-RO | 全 64 位为 0x5B7（PDF p365） | 63 | 365 | READY |
| `marchid` | 0xF12 | M-RO | 全 64 位，复位值由产品决定（p365） | 63 | 365 | READY |
| `mimpid` | 0xF13 | M-RO | [27:24] 主版本、[23:18] 子版本、[17:12] 补丁版本（p365） | 63 | 365 | READY |
| `mhartid` | 0xF14 | M-RO | hart 逻辑编号（p365） | 63 | 365 | READY |
| `mconfigptr` | 0xF15 | M-RO | 为 0 表示不存在配置数据结构（p366） | 63 | 366 | READY |
| `mstatus` | 0x300 | M-RW | SIE/MIE/SPIE/MPIE/SPP/MPP/FS/XS/MPRV/SUM/MXR/TVM/TW/TSR/VS[10:9]/UXL=2/SXL=2/SD；复位 MPP=11b、SPP=1（p366–368、p102） | 63 | 366 | READY |
| `misa` | 0x301 | M-RW | 复位值 0x8000000000b4112d（RV64，B 位按决策 1-02 清 0），写无效（p368） | 63 | 368 | READY |
| `medeleg` | 0x302 | M-RW | [15:0] 逐位对应异常号，1=降级到 S（p368） | 63 | 368 | READY |
| `mideleg` | 0x303 | M-RW | SSIE/STIE/SEIE/LCOFIE/MCIE_DELEG 中断降级位（p369） | 63 | 369 | READY |
| `mie` | 0x304 | M-RW | SSIE/MSIE/STIE/MTIE/SEIE/MEIE/LCOFIE/MCIE 使能位（p370–371） | 63 | 370 | READY |
| `mtvec` | 0x305 | M-RW | BASE[63:2]、MODE[1:0]（0=直通，1=向量 BASE+4×cause）（p371） | 63 | 371 | READY |
| `mcounteren` | 0x306 | M-RW | 逐位授权 S 访问对应 U 计数器（p371） | 63 | 371 | READY |
| `mscratch` | 0x340 | M-RW | 整 64 位软件暂存（p371） | 63 | 371 | READY |
| `mepc` | 0x341 | M-RW | 整 64 位，bit0=0（16 位对齐）（p372） | 63 | 372 | READY |
| `mcause` | 0x342 | M-RW | Interrupt[63]、Exception Code[62:0]（p372） | 63 | 372 | READY |
| `mtval` | 0x343 | M-RW | MXLEN 位，异常附带信息（表 5.2，p73） | 63 | 372 | READY |
| `mip` | 0x344 | M-RW | SSIP/MSIP(RO)/STIP/MTIP/SEIP/MEIP/LCOFIP/MCIP 等待位（p372–374） | 63 | 372 | READY |
| `menvcfg` | 0x30A | M-RW | STCE=63、PBMTE=62、CBZE=7、CBCFE=6、CBIE=5:4、FIOM=0（p374–375，图 19.7） | 63 | 374 | READY |
| `mseccfg` | 0x747 | M-RW | MML/MMWP/RLB，配 Smepmp 规则（p375–376） | 63 | 375 | READY |
| `pmpcfg0` | 0x3A0 | M-RW | 8 项×8bit；每项 L=7、A=4:3、X=2、W=1、R=0（p376、p84–85） | 63 | — | READY |
| `pmpcfg2` | 0x3A2 | M-RW | 同上，项 8–15；本核仅实现偶数号 pmpcfg（p63、p84） | 63 | — | READY |
| `pmpcfg14` | 0x3AE | M-RW | 项 56–63 的配置（p63） | 63 | — | READY |
| `pmpaddr0` | 0x3B0 | M-RW | 存放 PA[PA-1:2]，最小粒度 4KB（p87、p376） | 63 | — | READY |
| `pmpaddr63` | 0x3EF | M-RW | 同上，第 63 项（p63） | 63 | — | READY |
| `mcycle` | 0xB00 | M-RW | 64 位周期计数，reset 清零（p377） | 63 | 377 | READY |
| `minstret` | 0xB02 | M-RW | 64 位退休指令计数（p377） | 64 | 377 | READY |
| `mhpmcounter3` | 0xB03 | M-RW | 事件计数 3–31（p64、p377） | 64 | — | READY |
| `mhpmcounter31` | 0xB1F | M-RW | 同上末端 | 64 | — | READY |
| `mcountinhibit` | 0x320 | M-RW | 逐位禁止对应计数器递增（p377） | 64 | — | READY |
| `mhpmevent3` | 0x323 | M-RW | 事件选择 3–31（p64、p378） | 64 | — | READY |
| `mhpmevent31` | 0x33F | M-RW | 同上末端 | 64 | — | READY |
| `tselect` | 0x7A0 | M-RW | 整 64 位；主字段 TSELECT | 64 | 378 | OUT_OF_SCOPE |
| `tdata1` | 0x7A1 | M-RW | 整 64 位；主字段 TDATA1/TDATA1/TDATA2/TDATA3 | 64 | 378 | OUT_OF_SCOPE |
| `tdata2` | 0x7A2 | M-RW | 整 64 位；主字段 TDATA2 | 64 | 379 | OUT_OF_SCOPE |
| `tdata3` | 0x7A3 | M-RW | 整 64 位；主字段 TDATA3 | 64 | 379 | OUT_OF_SCOPE |
| `tinfo` | 0x7A4 | M-RO | 整 64 位数据寄存器 | 64 | 380 | OUT_OF_SCOPE |
| `tcontrol` | 0x7A5 | M-RW | 整 64 位；主字段 TCONTROL | 64 | 380 | OUT_OF_SCOPE |
| `mcontext` | 0x7A8 | M-RW | 整 64 位；主字段 MCONTEXT | 64 | 381 | OUT_OF_SCOPE |
| `dcsr` | 0x7B0 | D-RW | 整 64 位；主字段 EBREAKS/STEP/PRV | 64 | 381 | OUT_OF_SCOPE |
| `dpc` | 0x7B1 | D-RW | 整 64 位；主字段 DPC[63:0] | 64 | 383 | OUT_OF_SCOPE |
| `dscratch0` | 0x7B2 | D-RW | 整 64 位；主字段 DSCRATCH0[63:0] | 64 | 383 | OUT_OF_SCOPE |
| `dscratch1` | 0x7B3 | D-RW | 整 64 位；主字段 DSCRATCH1[63:0] | 64 | 383 | OUT_OF_SCOPE |
| `mxstatus` | 0x7C0 | M-RW | OFINT/SPCE/PMDU/PMDS/PMDM/PMP4K/MM/UCME/CLINTEE/INSDE/CUSTISAEE/ZKTE/COPINSTEE/PM；位号仅见位图（p392–395） | 66 | 392 | NEEDS_SPEC |
| `mhcr` | 0x7C1 | M-RW | IE/DE/WA/WB(固定 1)/RS/BPE/BTB/IBPE/WBR(固定 1)/L0BTB/SCK(固定 0)（p395–396） | 66 | 395 | OUT_OF_SCOPE |
| `mcor` | 0x7C2 | M-RW | CACHESEL/INV/CLR 等 Cache 操作位（p396–397）；存储面 = 操作位自清 + 单拍脉冲 `o_mcor_pulse`（写 1 后下一拍脉冲、读回恒 0；I-99/I-107 期间从 W1S 改为自清） | 66 | 396 | READY（脉冲输出；操作副作用仍不实现） |
| `mccr2` | 0x7C3 | M-RW | 整 64 位；主字段 L2EN-L2Cache/pae-Partition；可写位 `0x1_CE71_0001` | 66 | 397 | READY（RW 位掩码；硬件只读镜像不建模） |
| `mcer2` | 0x7C4 | M-RW | 整 64 位；主字段 MCER2/FIX_CNT[4:0]/RAMID[2:0]/ECC | 66 | 399 | READY（软件只「写 0 清除」） |
| `mhint` | 0x7C5 | M-RW | DPLD/IPLD/LPE/L2_DIS/FENCEI_BROAD_DIS/TLBPLD/PCFIFO_FREEZE 等预取与隐式操作位（p401–403） | 66 | 401 | READY（整 64 位存储；功能位不建模） |
| `mrmr` | 0x7C6 | M-RW | RRE3..RRE0 复位释放；R1S4 起删除，读 0 写忽略（p67、p403） | 66 | 403 | READY（读 0、写忽略、不陷入） |
| `mrvbr` | 0x7C7 | M-RO | Resetvectorbase[39:0]（p404）；写投递非法（I-111 地址级 RO 判据） | 66 | 404 | READY（只读常量 + 写非法） |
| `mcer` | 0x7C8 | M-RW | 整 64 位；主字段 MCER/ECC_ERR-ECC/ERR_VLD/FIX_CNT/ERROR | 66 | 404 | READY（软件只「写 0 清除」） |
| `mcounterwen` | 0x7C9 | M-RW | 逐位授权写对应计数器（p406） | 66 | 406 | OUT_OF_SCOPE |
| `mhpmevent0` | 0x7E0 | M-RW | cycle 事件设置（p66、p168） | 66 | — | OUT_OF_SCOPE |
| `mhpmevent2` | 0x7E1 | M-RW | instret 事件设置（p66、p168） | 66 | — | OUT_OF_SCOPE |
| `mhpmcr` | 0x7F0 | M-RW | PMU 控制（p406） | 66 | 406 | NEEDS_SPEC |
| `mhpmsr` | 0x7F1 | M-RW | PMU 起始触发（p406） | 66 | 406 | NEEDS_SPEC |
| `mhpmer` | 0x7F2 | M-RW | PMU 终止触发（p406） | 66 | 406 | NEEDS_SPEC |
| `msmpr` | 0x7F3 | M-RW | 整 64 位数据寄存器 | 66 | 406 | OUT_OF_SCOPE |
| `mzoneid` | 0x7F5 | M-RW | 整 64 位；主字段 MZONEID/ZoneID | 66 | 407 | READY（存 [43:0]） |
| `mllcpid` | 0x7F6 | M-RW | 整 64 位；主字段 MLLCPID | 66 | 407 | READY（存 [2:0]） |
| `mllwp` | 0x7F7 | M-RW | 整 64 位数据寄存器 | 67 | 407 | READY（整 64 位存储） |
| `msbepa` | 0x7FB | M-RW | 整 64 位；主字段 MSBEPA | 67 | 408 | READY（存 PA_W=40 位） |
| `msbepa2` | 0x7FC | M-RW | 整 64 位；主字段 MSBEPA | 67 | 408 | READY（存 PA_W=40 位） |
| `mcins` | 0x7D2 | M-RW | Cache 指令寄存器（p409） | 67 | 409 | READY（整 64 位存储） |
| `mcindex` | 0x7D3 | M-RW | WAY/INDEX 域（p409） | 67 | 409 | READY（整 64 位存储） |
| `mcdata0` | 0x7D4 | M-RO | Cache 数据 0（p410）；读 0、写投递非法（I-111） | 67 | 410 | READY（只读，无 Cache 访问引擎） |
| `mcdata1` | 0x7D5 | M-RO | Cache 数据 1（p410）；读 0、写投递非法（I-111） | 67 | 410 | READY（只读，无 Cache 访问引擎） |
| `meicr` | 0x7D6 | M-RW | 整 64 位；主字段 MEICR；可写位 `0xE000_0003` | 67 | 413 | READY（RAMID/FATAL_INJ/INJ_EN） |
| `meicr2` | 0x7D7 | M-RW | 整 64 位数据寄存器；可写位 `0xE000_0003` | 67 | 413 | READY（RAMID/FATAL_INJ/INJ_EN） |
| `mbeaddr` | 0x7D8 | M-RW | 整 64 位；主字段 MBEADDR | 67 | 414 | READY（整 64 位存储） |
| `mcper` | 0x7D9 | M-RW | 整 64 位；主字段 SPER:（bit0，复位 1） | 67 | 415 | READY（SPER 门控 21 条 cache 类指令） |
| `mcpuid` | 0xFC0 | M-RO | 处理器型号（RO）（p415） | 67 | 415 | OUT_OF_SCOPE |
| `mapbaddr` | 0xFC1 | M-RO | 片上总线基地址（RO）（p415） | 67 | 415 | OUT_OF_SCOPE |
| `mapbaddr2` | 0xFC3 | M-RO | 片上系统互联寄存器基地址（RO）（p415） | 67 | 415 | OUT_OF_SCOPE |
| `mhaltcause` | 0xFE0 | M-RO | 整 64 位数据寄存器 | 67 | 416 | OUT_OF_SCOPE |
| `mdbginfo` | 0xFE1 | M-RO | 整 64 位数据寄存器 | 67 | 416 | OUT_OF_SCOPE |
| `mpcfifo` | 0xFE2 | M-RO | 整 64 位数据寄存器 | 67 | 416 | OUT_OF_SCOPE |
| `mdbginfo2` | 0xFE3 | M-RO | 整 64 位数据寄存器 | 67 | 416 | OUT_OF_SCOPE |

## 2 超级用户模式与用户模式 CSR

| CSR | 地址 | 权限 | 位域要点 | PDF 页 | 附录页 | 状态 |
|---|---|---|---|---|---|---|
| `sstatus` | 0x100 | S-RW | MSTATUS 的部分映射（SIE/SPIE/SPP/FS/XS/SUM/MXR/UXL/SD）（p383–384） | 64 | 383 | READY |
| `sie` | 0x104 | S-RW | MIE 的部分映射，写权限受 mideleg 约束（p384） | 64 | 384 | READY |
| `stvec` | 0x105 | S-RW | BASE[63:2]、MODE[1:0]，同 mtvec（p384） | 64 | 384 | READY |
| `scounteren` | 0x106 | S-RW | 授权 U 访问对应计数器（p384） | 64 | 384 | READY |
| `scountovf` | 0xDA0 | S-RO | S 态计数器溢出指示（p384） | 64 | 384 | NEEDS_SPEC |
| `senvcfg` | 0x10a | S-RW | CBZE=7、CBCFE=6、CBIE=5:4、FIOM=0（p385，图 19.20） | 65 | 385 | READY |
| `sscratch` | 0x140 | S-RW | 整 64 位软件暂存（p385） | 65 | 385 | READY |
| `sepc` | 0x141 | S-RW | 整 64 位，bit0=0（p386） | 65 | 386 | READY |
| `scause` | 0x142 | S-RW | 同 mcause 布局（p386） | 65 | 386 | READY |
| `stval` | 0x143 | S-RW | —（附录 C 无条目，仅表 4.4 列名） | 65 | — | NEEDS_SPEC |
| `sip` | 0x144 | S-RW | MIP 的部分映射，写权限受 mideleg 约束（p386） | 65 | 386 | READY |
| `satp` | 0x180 | S-RW | MODE[63:60]（0=Bare,8=Sv39,9=Sv48）、ASID[59:44]、PPN[43:0]（p82–83、p387） | 65 | 387 | READY |
| `scontext` | 0x5A8 | S-RW | S 态 context 值，供 trigger 匹配（p387） | 65 | 387 | OUT_OF_SCOPE |
| `stimecmp` | 0x14D | S-RW | 64 位比较值；需 MENVCFG.STCE=1 且 mcounteren.TM=1 才可写（p387） | 65 | 387 | READY |
| `fflags` | 0x001 | U-RW | FCSR 的异常累积域映射：NX/UF/OF/DZ/NV（p388） | 65 | 388 | READY |
| `frm` | 0x002 | U-RW | FCSR 的 RM 域映射（p388） | 65 | 388 | READY |
| `fcsr` | 0x003 | U-RW | NX/UF/OF/DZ/NV 与 RM[2:0]（RNE/RTZ/RDN/RUP/RMM），另映射 VXSAT/VXRM（p388–389） | 65 | 388 | READY |
| `cycle` | 0xC00 | U-RO | 64 位执行周期计数，逐周期自增，reset 清零（p389） | 65 | 389 | READY |
| `time` | 0xC01 | U-RO | MTIME 只读映射（p389） | 65 | 389 | READY |
| `instret` | 0xC02 | U-RO | 64 位退休指令计数（p389） | 65 | 389 | READY |
| `hpmcounter3` | 0xC03 | U-RO | MHPMCOUNTERn 的 U 态映射（p390） | 65 | 390 | READY |
| `hpmcounter31` | 0xC1F | U-RO | MHPMCOUNTER31 的 U 态映射（p390） | 65 | 390 | READY |
| `vstart` | 0x008 | U-RW | 元素起始索引，每条矢量指令执行后清零（p390、p101） | 65 | 390 | READY |
| `vxsat` | 0x009 | U-RW | bit0 定点溢出标志（p390、p101） | 65 | 390 | READY |
| `vxrm` | 0x00A | U-RW | RM[1:0]：RNU/RNE/RDN/ROD（p390） | 66 | 390 | READY |
| `vcsr` | 0x00F | U-RW | VXRM/VXSAT 镜像（p391） | 66 | 391 | READY |
| `vl` | 0xC20 | U-RO | 只读，vsetvl 类指令更新（p390） | 66 | 390 | READY |
| `vtype` | 0xC21 | U-RO | VILL/VMA/VTA/VSEW/VLMUL；SEW∈{8,16,32,64}，LMUL∈{1/8…8}（p391–392） | 66 | 391 | READY |
| `vlenb` | 0xC22 | U-RO | 只读 = 16（VLEN=128）（p392） | 66 | 392 | READY |
| `sxstatus` | 0x5C0 | S-RW | S 态扩展状态位（p416） | 67 | 416 | OUT_OF_SCOPE |
| `shcr` | 0x5C1 | S-RW | S 态硬件控制（p417） | 67 | 417 | OUT_OF_SCOPE |
| `scer2` | 0x5C2 | S-RO | S 态 L2 ECC 状态（p417） | 68 | 417 | OUT_OF_SCOPE |
| `scer` | 0x5C3 | S-RO | S 态 L1 ECC 状态（p417） | 68 | 417 | OUT_OF_SCOPE |
| `shint` | 0x5C6 | S-RW | S 态隐式寄存器（附录 C 无条目） | 68 | — | NEEDS_SPEC |
| `shint2` | 0x5C7 | S-RW | S 态隐式寄存器 2（附录 C 无条目） | 68 | — | NEEDS_SPEC |
| `scountinhibit` | 0x5C8 | S-RW | S 态计数禁止（p417） | 68 | 417 | OUT_OF_SCOPE |
| `shpmcr` | 0x5C9 | S-RW | S 态 PMU 控制（p417） | 68 | 417 | NEEDS_SPEC |
| `shpmsr` | 0x5CA | S-RW | S 态 PMU 起始触发（p417） | 68 | 417 | NEEDS_SPEC |
| `shpmer` | 0x5CB | S-RW | S 态 PMU 终止触发（p417） | 68 | 417 | NEEDS_SPEC |
| `sllcpid` | 0x5CC | S-RW | 末级 Cache partition ID（p418） | 68 | 418 | OUT_OF_SCOPE |
| `sllwp` | 0x5CD | S-RW | L2 partition 访问配置（p418） | 68 | 418 | OUT_OF_SCOPE |
| `sbeaddr` | 0x5D0 | S-RW | S 态 L1 总线错误地址（p418） | 68 | 418 | OUT_OF_SCOPE |
| `ssbepa` | 0x5D1 | S-RW | S 态 L1 ECC 单比特错误物理地址（p418） | 68 | 418 | OUT_OF_SCOPE |
| `ssbepa2` | 0x5D2 | S-RW | S 态 L2 ECC 单比特错误物理地址（p418） | 68 | 418 | OUT_OF_SCOPE |
| `scycle` | 0x5E0 | S-RW | S 态周期计数器（p418） | 68 | 418 | READY |
| `sinstret` | 0x5E2 | S-RW | S 态退休指令计数器（p418） | 68 | 418 | READY |
| `shpmcounter3` | 0x5F3 | S-RW | 整 64 位数据寄存器 | 68 | — | OUT_OF_SCOPE |
| `shpmcounter31` | 0x5FF | S-RW | 整 64 位数据寄存器 | 68 | — | OUT_OF_SCOPE |

## 3 缺口与哑寄存器策略

### 3.1 NEEDS_SPEC 与 UNKNOWN

| 项 | 缺口 | 取证 |
|---|---|---|
| `stval` | 表 4.4 列为 0x143，附录 C 无条目，细则 UNKNOWN | PDF p65；附录 C PDF p383–387 |
| `shint`/`shint2` | 表 4.7 列为 0x5C6/0x5C7，附录 C 无条目；且与 `shpmcr`(0x5C9) 间编码空隙无说明 | PDF p68 |
| `scountovf` | 附录条目仅循环引用“参考 SCOUNTOVF”，未给位定义 | PDF p384 |
| `mxstatus` 位号 | 字段清单齐全，但位号仅存于图 19.28（位图）。**2026-11-14 已定案**：`CUSTISAEE=22`、`MM=15`、`CLINTEE=17`、`UCME=16`、`SPCE=9`、`OFINT=8`（图 19.28 + 图 18.27 双图交叉验证，见 `../spec/mxstatus_bitmap.md#双图交叉验证`）；`COPINSTEE` 仍 UNKNOWN（不建模） | PDF p392–395 |
| `mstatus`/`mip`/`mie` 位号 | 文本只显式给出 `mstatus[10:9]=VS`；其余位号按 RISC-V 特权规范取值 | §8.3 PDF p102；附录 C PDF p366–374 |
| `mhpmcr`/`mhpmsr`/`mhpmer` 及 S 态对应件 | 手册给寄存器名与用途，未给位定义；PMU 事件编号映射见 §15，ISS 不建模 | PDF p406、p417 |
| 命名差异 | R3S1 用 `MXSTATUS.CUSTISAEE`，R2S1 与 `iss_contract.md` 用 `CUSTISAEE`，二者同义；实现用常量名 `MXStatusTheadISAEE` 并在注释标 R3S1 名 | PDF p394；`iss_contract.md` §3 |

### 3.2 不建模但需登记（哑寄存器）

| 组 | 处置 | 取证 |
|---|---|---|
| 调试/触发：`tselect`、`tdata1–3`、`tinfo`、`tcontrol`、`mcontext`、`scontext`、`dcsr`、`dpc`、`dscratch0/1` | ISS 无调试模式；登记为哑寄存器，读回写入值或 0 | 表 4.3 PDF p64；附录 C PDF p378–383 |
| Cache/ECC/分区**功能**：上表已标 `READY` 的 `mcor/mccr2/mcer2/mhint/mrmr/mcer/mcins/mcindex/mcdata0/1/meicr/meicr2/mbeaddr/mcper/mzoneid/mllcpid/mllwp/msbepa/msbepa2` | **存储面已建模**（掩码/位宽/W1S/W0C/复位值，见各行的状态列；`mcor` 为自清脉冲），**功能行为**（Cache 操作、ECC 上报/注错、分区生效）不建模 | PDF p66–68、p396–418；判据用例 `verification/testcases/directed/m3_csr_ext2` |
| PMU 控制与 XThead 计数器：`mhpmcr`、`mhpmsr`、`mhpmer`、`mhpmevent0/2`、`mcounterwen`、`msmpr`（`mzoneid/mllcpid/mllwp` 的存储面已按 `READY` 建模，见 §1） | 不建模计数/触发；`mcycle`/`minstret` 仍按 READY 实现 | PDF p406–407 |
| `mrmr` | R1S4 起删除，读 0 写忽略 | PDF p67、p403 |
| `mcpuid`、`mapbaddr`、`mapbaddr2`、`mhaltcause`、`mdbginfo`、`mdbginfo2`、`mpcfifo` | 只读信息寄存器，返回常量即可 | PDF p67、p415–416 |
