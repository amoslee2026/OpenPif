---
title: OpenPif（原 OPENPIF）内存子系统规格（L1/L2 Cache、TLB、校验与 Cache 操作）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, cache, mmu, tlb, ecc, workplan]
related_docs:
  - sram_list.md
  - scope.md
  - ../design/assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）内存子系统规格（L1/L2 Cache、TLB、校验与 Cache 操作）

**取证约定**：用户手册 = R3S1（442 页），写作 `R3S1 §x.y（PDF pNN / printed PP）`，printed = PDF − 27。
标 **（推导）** 的数值由手册结构参数算术得出，算式写在同行；手册未写的写 **UNKNOWN**，不臆造。
存储阵列的深度×位宽、`RAMID` 映射、行为模型计划见 `sram_list.md`，本件只引用编号（`SRAM-NN`）不重复参数表。

| 我需要… | 章节 |
|---|---|
| 查 L1 I/D Cache 的容量、相联度、索引方式、读写宽度与替换策略 | §1.1 |
| 查路预测、短循环缓存与 BPU 各结构（BHT/BTB/IBP/RAS/快速跳转） | §1.2 |
| 查 MESI 一致性、LR/SC 监测器与非阻塞能力 | §1.3 |
| 查 L2 的容量、16 路组织、`PA[6]` 分块与 micro-block | §2.1 |
| 查 L2 TAG/DATA RAM 的 setup/latency 编码、有效周期与 2 分频时钟 | §2.2 |
| 查 L2 partition（`MCCR2.PAE`/`MLLCPID`/`MLLWP`）与 L2 预取 | §2.3 |
| 查 uTLB/jTLB 结构、项数、命中延时与缺失处理 | §3.1 |
| 查 Svnapot/Svpbmt/Svinval 在本手册中的覆盖程度 | §3.2 |
| 查各阵列 1bit/2bit 错误的检测、纠正与中断上报 | §3.3 |
| 查 18 条 Cache 操作指令的语义、作用域与执行权限 | §4.1 |
| 查复位后 cache 状态、相关 CSR 分组 | §4.2 |
| 查 RTL 划分要点与可测验收点 | §4.3、§4.4 |
| 查手册缺口与需要新增的假设 | §4.5 |

## 1. L1 I/D Cache

### 1.1 结构参数

| 项 | L1 I-Cache | L1 D-Cache | 出处 |
|---|---|---|---|
| 容量 | 32KB/64KB，硬件可配置 | 32KB/64KB，硬件可配置 | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64）；表 1.1（PDF p30 / printed 3） |
| 相联度 / 行大小 | 2 路组相联，64B 行 | 2 路组相联，64B 行 | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |
| 索引 / 标记 | VIPT（虚拟地址索引、物理地址标记） | PIPT（物理地址索引、物理地址标记） | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |
| 访问宽度 | 读 128 bit | 读最大 128 bit（B/H/W/D/Q）；写最大 256 bit，支持任意字节组合 | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |
| 替换策略 | FIFO（先进先出） | FIFO | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |
| 写策略 | 不适用（只读取指） | 写回-写分配 / 写回-写不分配 | R3S1 §7.3.1（PDF p91 / printed 64） |
| 无效/清除粒度 | 全部无效、单行无效 | 全部无效、全部清除、单行无效、单行清除 | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |
| 校验 | 奇偶校验（可配置） | ECC + 奇偶校验（可配置） | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64）；§3.3 |
| 其他 | 支持指令预取、路预测；缺失请求可 snoop D-Cache（有开关位） | 支持多通道数据预取 | R3S1 §7.2.1（PDF p88 / printed 61）；§7.3.1（PDF p91 / printed 64） |

- set 数推导：2 路 × 64B 行 → 32KB = 256 set、64KB = 512 set；与 `sram_list.md` SRAM-01/03 一致。
- I-Cache 的 tag/data 宏需 `Q` 保持、data 宏无位写使能（`_nobw`），属存储阵列属性，见 `sram_list.md` §2.1 SRAM-01/02。
- 写合并：手册只给出「每次写最大 256 bit 且支持任意字节组合」（R3S1 §7.3.1，PDF p91 / printed 64），**未见**写合并缓冲器的描述 → 写合并器容量 UNKNOWN（§4.5 U-01）。

### 1.2 取指侧加速结构（路预测、循环缓存、BPU）

| 结构 | 规格 | 使能/配置 | 出处 |
|---|---|---|---|
| 路预测 | 预测信息有效时只访问预测路；分顺序访问（按上次命中的路预测）与跳转访问（分支取目标时一并取路预测信息）两类 | `MHINT.IWPE` | R3S1 §7.2.2（PDF p88–p89 / printed 61–62）；§19.4.1.6（PDF p402 / printed 375） |
| 循环加速缓存器 | 32B，装入短循环体；命中时直接给出指令与跳转目标，关闭 I-Cache/BHT/BTB 访问 | `MHINT.LPE` | R3S1 §7.2.3（PDF p89 / printed 62） |
| BHT | 64Kb，BI-MODE 预测器（跳转/非跳转预测器 + 选择器），每周期 1 条分支方向预测 | — | R3S1 §7.2.4（PDF p89 / printed 62） |
| BTB | 1024/2048 表项，2 路组相联，按分支指令低位 PC 选择替换；维护 I-Cache 路预测信息 | 硬件可配 | R3S1 §7.2.5（PDF p89 / printed 62）；表 1.1（PDF p30 / printed 3） |
| 间接分支预测器 | 用分支历史区分同一间接分支的多个目标 | — | R3S1 §7.2.6（PDF p89–p90 / printed 62–63） |
| RAS | 最多 12 层嵌套，超出则预测错误 | `MHCR.RS` | R3S1 §7.2.7 表 7.1（PDF p90 / printed 63） |
| 快速跳转目标预测器 | 位于取指第一级，记录连续跳转的第二条跳转地址与目标，至少省 1 周期 | — | R3S1 §7.2.8（PDF p90 / printed 63） |

- 参与方向预测的分支：`BEQ/BNE/BLT/BLTU/BGE/BGEU/C.BEQZ/C.BNEZ`；BTB 另含 `JAL/C.J`；间接分支为 `JALR`（源寄存器 X1、X5 除外）、`C.JALR`（X5 除外）、`C.JR`（X1、X5 除外）（R3S1 §7.2.4–§7.2.6，PDF p89–p90 / printed 62–63）。
- RAS 的 push/pop 由 `rd`/`rs1` 是否为 link 寄存器及二者是否相同决定，规则见 R3S1 表 7.1（PDF p90 / printed 63）。
- 这些结构的存储介质与规格（BHT/BTB/IBP 宏、RAS 12 层、loop buffer 32B）见 `sram_list.md` SRAM-16～SRAM-20。

### 1.3 一致性、独占访问与非阻塞

| 项 | 规则 | 出处 |
|---|---|---|
| 一致性维护范围 | 页面属性 shareable 且 cacheable：硬件维护多核 L1 D-Cache 一致性；non-shareable 且 cacheable：不维护，需软件维护 | R3S1 §7.3.2（PDF p91 / printed 64） |
| 协议与状态 | MESI（M=UniqueDirty、E=UniqueClean、S=ShareClean、I=Invalid） | R3S1 §7.3.2（PDF p91 / printed 64）；L2 侧同 §7.4.2（PDF p92–p93 / printed 65–66） |
| 监测器 | 每核 1 个 L1 D-Cache 局部监测器 + 每核 1 个 L2 全局监测器；状态机 IDLE/EXCLUSIVE，含地址与 Size 缓存器 | R3S1 §7.3.3（PDF p91 / printed 64） |
| cacheable 页的 LR/SC | 只查局部监测器：LR 置 EXCLUSIVE 并记地址+Size；SC 要求状态与地址/Size 全匹配才写成功并回 IDLE，否则写失败并回 IDLE | R3S1 §7.3.3（PDF p91–p92 / printed 64–65） |
| non-cacheable 页的 LR/SC | LR 同时置局部与全局监测器；SC 需两者都通过才写成功 | R3S1 §7.3.3（PDF p92 / printed 65） |
| 失效条件 | 他核写命中同一 cacheline → 局部监测器回 IDLE；他核写命中全局监测器地址 → 全局监测器回 IDLE；进程切换须清局部监测器；D-Cache 未使能时 SC 必失败 | R3S1 §7.3.3（PDF p92 / printed 65） |
| 系统要求 | 原子锁地址为 Non-cacheable/Device/Strongly Ordered 时，需 Slave 端集成 exclusive monitor；其他用法结果 UNPREDICTABLE | R3S1 §7.3.3（PDF p92 / printed 65） |
| **as-built 总线通路** | non-cacheable LR/SC 与 NC AMO 的全局监测器通过主口 AXI exclusive 实现（`ARLOCK/AWLOCK` + R 通道 `EXOKAY`），AXI4（BUSTYPE=0）与 ACE-lite（BUSTYPE=1）两档同源；ACE-only 的 snoop/domain 属性与独占语义正交。`BUS_OUT_REG=1` 时出栈寄存器同步暂存 lock。cacheable 页 LR/SC 只用本地监测器 | I-170/I-171 实现（2026-12-03） |
| 非阻塞 | LSU 支持高速缓存非阻塞访问；缺失后支持总线并行访问；支持 8 路数据流硬件预取 | R3S1 §2.2.4（PDF p38 / printed 11） |
| 在飞请求上限 | 全局最多 42 个 Cacheable 读请求（28 个来自读/写数据、TLB、取指回填 L1 及 L2 预取；14 个来自写数据回填 L2） | R3S1 §11.1.2（PDF p127 / printed 100） |

- MISS 状态机条数、refill 缓冲深度：手册未给 → UNKNOWN（§4.5 U-02）；W0 以 42 个 cacheable 读 outstanding 作为总线侧上限对齐。

## 2. L2 Cache

### 2.1 结构与组织

| 项 | 规格 | 出处 |
|---|---|---|
| 容量 | 256KB/512KB/1MB/2MB/4MB/8MB，硬件可配置 | R3S1 §7.4.1（PDF p92 / printed 65） |
| 相联度 / 行大小 | 16 路组相联，64B 行 | R3S1 §7.4.1（PDF p92 / printed 65） |
| 包含关系 | 与 L1 D-Cache 严格 Inclusive；与 L1 I-Cache 非严格 Inclusive；`MCCR2.RFE` 固定为 1 | R3S1 §7.4.1（PDF p92 / printed 65）；§19.4.1.4（PDF p397–p398 / printed 370–371） |
| 索引 | PIPT | R3S1 §7.4.1（PDF p92 / printed 65） |
| 访问宽度 | 每次最大 64B | R3S1 §7.4.1（PDF p92 / printed 65） |
| 写策略 / 替换 | 写回-写分配、写回-写不分配；FIFO | R3S1 §7.4.1（PDF p92 / printed 65） |
| 分块 | TAG 按 `PA[6]` 分 Tag bank0/bank1（同拍处理 2 个请求）；DATA 同按 `PA[6]` 分 Data bank0/bank1，每 bank 再分 4 个 128 bit micro-block（并行取一条 64B 行） | R3S1 §7.4.3 图 7.1（PDF p93 / printed 66） |
| 校验 | 可选 ECC（TAG/DATA/Dirty） | R3S1 §7.4.1（PDF p92 / printed 65）；§3.3 |
| 共享 | 4 核共享一个 L2（每核独立 L1 I/D） | R3S1 §7.1（PDF p88 / printed 61） |

- set 数推导：16 路 × 64B 行 → 每 set 1KB，set 数 = 容量/1KB = 256（256KB）…8192（8MB）。
- 宏深度/位宽与 bank 映射见 `sram_list.md` SRAM-05～SRAM-07 与 U-02；`PA[6]` 分块意味着同一 64B 行只落在一个 bank，两个 bank 支持两个不同行地址并行。

### 2.2 RAM 延时配置

| 配置选项 | 编码 | 有效访问周期 | 出处 |
|---|---|---|---|
| L2 TAG setup | `1b0`=0 cycle，`1b1`=1 cycle | setup 为 1 时额外 +1 周期（访问 SRAM 前对输入 flop） | R3S1 §7.4.4 表 7.2（PDF p93–p94 / printed 66–67）、表 7.3（PDF p94 / printed 67）、备注（PDF p95 / printed 68） |
| L2 TAG latency | `3b000`…`3b011` = 1…4 cycle；`3b1xx` = 5 cycle（最大有效 5） | 1/2/3/4/5 | 同上 |
| L2 DATA setup | `1b0`=0 cycle，`1b1`=1 cycle | setup 为 1 时额外 +1 周期 | 同上 |
| L2 DATA latency | `3b000`…`3b111` = 1…8 cycle（最大有效 9） | 1…8 | 同上 |

- 有效周期表：TAG = latency + setup（`1xx` 行为 5/5）；DATA = latency + setup（`111` 行为 8/9）（R3S1 表 7.3、表 7.4，PDF p94–p95 / printed 67–68）。
- 默认值等于硬件配置值；**latency 硬件配置值 ≥ 2 cycle 时 RAM 时钟改用 2 分频时钟**（R3S1 §7.4.4，PDF p94 / printed 67；集成侧 `pad_yy_dft_mcp_hold` 关断该分频时钟，见 `sram_list.md` §1.1）。
- 对应 CSR：`MCCR2.DLTNCY/DSETUP/TLTNCY/TSETUP`，其中 `DSETUP`/`TSETUP` 为只读（R3S1 §19.4.1.4，PDF p398–p399 / printed 371–372）。

### 2.3 partition 与预取

| 项 | 规则 | 出处 |
|---|---|---|
| partition 使能 | `MCCR2.PAE=1` 打开 L2 partition 访问（`PAE=0` 表示不支持 partition） | R3S1 §19.4.1.4（PDF p399 / printed 372）；§16.4.4（PDF p179 / printed 152） |
| 核 ID | `MLLCPID.PARTID[2:0]`，每核 1 个，表示当前核 PID；reset 0 | R3S1 §19.4.2.6 图 19.38（PDF p407 / printed 380） |
| way group 映射 | `MLLWP` 8 个 `group[7:0]` 字段（共 64 bit），某 group 的 bit[PID]=1 表示该 PID 可访问该 group 的 cache way；所有核共用 1 个 `MLLWP` | R3S1 §19.4.2.7 图 19.39（PDF p407–p408 / printed 380–381）；§16.4.4（PDF p179 / printed 152） |
| 边界规则 | 每个 ID 至少使能 1 个 group，否则写入后该 ID 对每个 group 都使能 | R3S1 §16.4.4（PDF p179 / printed 152） |
| S 态开放 | `MXSTATUS.SPCE`（bit 9）=1 时才允许 S 态配置 `SLLWP`/`SLLCPID`，否则 S 态读写非法 | R3S1 §16.4.4（PDF p179 / printed 152）；§19.5.1.9/§19.5.1.10（PDF p411 / printed 384） |

- group 数 8 与 L2 的 16 way 的关系（每 group 对应几个 way）手册未写 → UNKNOWN（§4.5 U-03）。
- L2 预取：软件可配指令预取条数 0/1/2/3（`MCCR2.IPRF`），全部回填 L2；TLB 预取数固定为 1（`MCCR2.TPRF`）；以 4KB 页为边界，跨 4KB 即停止预取（R3S1 §7.5.4，PDF p96 / printed 69；§19.4.1.4，PDF p399 / printed 372）。
- L1 侧预取/写分配：I-Cache 预取 `MHINT.IPLD`（预取行须与当前行同页，读敏感外设地址禁止进入指令空间）；D-Cache 最多 8 通道，连续与间隔（stride ≤ 32 行，可为负）两种模式，`MHINT.DPLD` 使能、`MHINT.DPLD_DIS` 决定条数，cache 无效/清除期间停止；自适应写分配由 `MHINT.AMR` 使能，连续写入时自动关闭该页写分配（R3S1 §7.5.1–§7.5.3，PDF p95–p96 / printed 68–69）。
- L2 写分配自适应由 `MHINT.AMR2` 控制（R3S1 §19.4.1.6，PDF p401 / printed 374）。

## 3. TLB 与校验机制

### 3.1 TLB 组织

| 级 | 结构 | 命中延时 | 出处 |
|---|---|---|---|
| 第一级（I-uTLB） | 16 个全相联表项，混合存储 4K/2M/1G 页 | 取指命中当拍得物理地址与权限 | R3S1 §6.2.2（PDF p79 / printed 52） |
| 第一级（D-uTLB） | 16 个全相联表项，混合存储 4K/2M/1G 页 | 加载/存储命中当拍得物理地址与权限 | R3S1 §6.2.2（PDF p79 / printed 52） |
| 第二级（jTLB） | 指令与数据共用，4 路组相联，混合存储 4K/2M/1G 页 | uTLB 缺失、jTLB 命中最快 3 cycle 返回 | R3S1 §6.2.2（PDF p79 / printed 52） |
| 缺失后 | jTLB 再缺失 → 硬件 Page Table Walk，PTE 回填 jTLB | — | R3S1 §6.2.3（PDF p80 / printed 53） |

- 复位后硬件自动无效化 uTLB 与 jTLB，软件无需初始化（R3S1 §6.2.2，PDF p79 / printed 52）。
- 转换模式 SV39/SV48（`SATP.Mode` = 8/9），SXLEN 固定 64；UXL=32 时按 32 位虚拟地址转换，高 32 位非 0 产生 page fault（R3S1 §6.2.1，PDF p79 / printed 52；§6.2.4.1 表 6.6，PDF p83 / printed 56）。
- 表项数与 tag/data 位宽手册未给 → jTLB 表项数 UNKNOWN（`sram_list.md` U-04）；uTLB 是否为寄存器堆见 `sram_list.md` U-05。
- `sfence.vma` 的广播可由 `MHCR.TLB_BROAD_DIS` 关闭（R3S1 §19.4.1.2，PDF p403 / printed 376）。

### 3.2 Svnapot / Svpbmt / Svinval

| 扩展 | 手册给出的内容 | 出处 |
|---|---|---|
| Svnapot | 表 1.3 列为 Version 1.0 支持；PTE 的 `N` 位置位表示 NAPOT 扩展表项，标准目前只定义 64KiB（`pte.ppn[0]` 形如 `xxxx1000`，napot bits=4），其他 PPN 取值视为 page fault、表项无效 | R3S1 表 1.3（PDF p32 / printed 5）；§6.2.3 表 6.3（PDF p80–p81 / printed 53–54） |
| Svpbmt | 表 1.3 列为 Version 1.0 支持；`PBMT` 字段 0=PMA（沿用 sysmap 物理属性）、1=NC（不可缓存/幂等/弱排序，主存）、2=IO（不可缓存/非幂等/强排序，外设）、3=保留；需 `menvcfg.PBMTE=1` 使能 | R3S1 表 1.3（PDF p33 / printed 6）；§6.2.3 表 6.4（PDF p81 / printed 54）；§19.2.4（`PBMTE`，PDF p352 / printed 325） |
| Svinval | 仅在表 1.3 列为 Version 1.0 支持，**正文无行为描述**（无 `SINVAL.VMA`/`SFENCE.W.INVAL` 条目） | R3S1 表 1.3（PDF p33 / printed 6） |

- Svnapot 的 64KiB 之外组合、Svinval 的指令语义按 RISC-V 标准实现；本手册未定义的部分记 UNKNOWN（§4.5 U-04）。
- PBMT 与 PMA 的优先级：PBMT 未涉及的属性沿用物理地址 PMA，强制覆盖的属性以 PBMT 为准（R3S1 §6.2.3，PDF p81 / printed 54）。

### 3.3 校验能力与错误处置

| 缓存类型 | 1bit 错误 | 2bit 错误 | 2bit 以上 | 出处 |
|---|---|---|---|---|
| L1 I-Cache | 可检测，不报异常/中断 | 无法检测 | 无法检测 | R3S1 表 7.6（PDF p98 / printed 71） |
| L1 D-Cache | 可检测并纠正，不报异常/中断 | 可检测，发中断 | 无法检测 | 同上 |
| jTLB | 可检测，不报异常/中断 | 无法检测 | 无法检测 | 同上 |
| L2 | 可检测并纠正，不报异常/中断 | 可检测，发中断 | 无法检测 | 同上 |

| 校验单元 | 粒度 / 校验位 | 处置 | 出处 |
|---|---|---|---|
| I-Cache tag | 28 bit / 奇偶 | 1bit 错误 → 无效该数据、重新向总线取指回填；记路/索引信息到 `MCER`/`SCER`；仅 M 态写 `MCER` 可清 | R3S1 §7.7.1（PDF p98 / printed 71） |
| I-Cache data | 32 bit / 奇偶 | 同上 | R3S1 §7.7.1（PDF p98 / printed 71） |
| D-Cache tag | 29 bit / 7 bit ECC | 1bit 自动纠正并返回正确数据；2bit 检出 → 校验错误中断，需软件按寄存器信息无效该行 | R3S1 §7.7.2 表 7.7（PDF p99 / printed 72） |
| D-Cache data | 32 bit / 7 bit ECC | 同上 | R3S1 §7.7.2 表 7.7（PDF p99 / printed 72） |
| jTLB tag/data | 1 bit 奇偶 | 1bit 错误 → 上报、无效出错行、本次请求按 jTLB Miss 处理并重走 page table walk 回填 | R3S1 §6.3（PDF p83 / printed 56） |
| L2 tag | 23/24/25/26/27 bit / 7 bit ECC | 1bit 纠正；2bit 上报、返回错误数据并无效该行 | R3S1 §7.7.3 表 7.8（PDF p99 / printed 72） |
| L2 dirty | 8 bit（fifo 除外）/ 5 bit ECC | 同上 | R3S1 §7.7.3 表 7.8（PDF p99 / printed 72） |
| L2 data | 64 bit / 8 bit ECC | 同上 | R3S1 §7.7.3 表 7.8（PDF p99 / printed 72） |

- 使能位：L1 校验由 `MHINT` bit 19 统一使能（I-Cache 与 D-Cache 共用）；L2 ECC 由 `MCCR2` bit 1 使能（R3S1 §7.7.1，PDF p98 / printed 71；§7.7.3，PDF p99 / printed 72；`MCCR2.ECCEN`，PDF p398 / printed 371）。
- 中断：L1 D-Cache 2bit 错误经 `MCIP` 位置位触发，核内中断向量号 **16**；L2 2bit 错误作为中断源进 PLIC，中断 ID 固定为 **1**（R3S1 §7.7.2，PDF p99 / printed 72；§7.7.3，PDF p100 / printed 73）。
- 错误记录与清除：`MCER`/`SCER`（L1、jTLB）、`MCER2`/`SCER2`（L2），只能由 M 态写 0 清除；软件注入用 `MEICR`（L1、jTLB）/`MEICR2`（L2）（R3S1 §7.7.1–§7.7.3，PDF p98–p100 / printed 71–73）。
- 章节覆盖：第七章止于 §7.7.3（PDF p100 / printed 73），第八章「矢量计算」自 PDF p101 起，**手册无 §7.8 分节**；校验规则即 §7.7 与 §6.3 的全部内容。
- 逐 `RAMID` 的错误记录/注入映射与模型 wrapper 端口见 `sram_list.md` §3.1、§3.2；`RAMID` 与阵列的一一对应不在本件重复。

## 4. Cache 操作指令、实现要点与验收

### 4.1 Cache 操作指令

| 分组 | 指令 | 语义 | 出处 |
|---|---|---|---|
| I-Cache 无效 | `ICACHE.IALL` / `ICACHE.IALLS` / `ICACHE.IPA` / `ICACHE.IVA` | 全部无效 / 广播全部无效 / 按物理地址无效 / 按虚拟地址无效 | R3S1 §7.6.3 表 7.5（PDF p97 / printed 70）；§3.2.4 表 3.9（PDF p54 / printed 27） |
| D-Cache 清+无效 | `DCACHE.CIALL` / `DCACHE.CIPA` / `DCACHE.CISW` / `DCACHE.CIVA` | 全部、按物理地址、按 set/way、按虚拟地址清脏并无效 | 同上 |
| D-Cache 清 | `DCACHE.CALL` / `DCACHE.CPA` / `DCACHE.CPAL1` / `DCACHE.CVA` / `DCACHE.CVAL1` / `DCACHE.CSW` | 全部 / 按物理地址（含 L2 作用域）/ 仅 L1 按物理地址 / 按虚拟地址（含 L2）/ 仅 L1 按虚拟地址 / 按 set/way | 同上 |
| D-Cache 无效 | `DCACHE.IPA` / `DCACHE.ISW` / `DCACHE.IVA` / `DCACHE.IALL` | 按物理地址、按 set/way、按虚拟地址、全部无效 | 同上 |

- 作用域：表 3.9 明确 `DCACHE.CIPA/CIVA/CPA/CVA/IPA/IVA` 的作用域包含 L2 Cache，带 `L1` 后缀的仅作用于 L1；`DCACHE.CALL` 为阻塞执行，其余为不定周期（R3S1 §3.2.4 表 3.9，PDF p54 / printed 27）。附录 B-4 中 `dcache.call` 注明「仅操作当前核」（R3S1 §18.4.1，PDF p318 / printed 291）。
- 编码与权限：每条 32 位；执行权限 M/S 态，U 态执行产生非法指令异常；`MXSTATUS.CUSTISAEE=0` 且 `MXSTATUS.COPINSTEE=0` 时产生非法指令异常（R3S1 §18.4，PDF p317 / printed 290）。
- 指令的参数编码（set/way 取自 `rs1` 位域、`rs2` 承载 way）在附录 B-4 中逐条给出，按指令分别查阅（R3S1 §18.4，PDF p317–p320 / printed 290–293）。逐条补记（`rs1[31]`=way、`rs1[w:6]`=set（32K→w=13、64K→w=14）、U 态权限例外、虚拟地址类另报页面错误）见 `isa.md §2.10`。
- **手册未收录的 L2 整表 CMO**：附录 B-4 止于 `DCACHE.CSW`/`ICACHE.IPA`，没有 `th.l2cache.call/iall/ciall`；其编码按扩展空间同布局推定（与其余 CMO 同布局；手册无依据 ⇒ UNKNOWN），M3 已实现（`isa.md §2.10`、A-125）。

### 4.2 复位与寄存器

- 复位后 L1 I/D-Cache 自动无效化且**默认关闭**；L2 自动无效化后**自动开启且不可关闭**；L1 关闭时 L2 在缺失时仍发起回填（R3S1 §7.6，PDF p96 / printed 69）。
- `MCCR2.L2EN`：为 0 时禁止在 L1 关闭状态下分配 L2；L1 D-Cache 开启时应先置该位（R3S1 §19.4.1.4，PDF p398 / printed 371）。
- L1 相关寄存器分三组：使能与模式（`MHCR`，S 态只读映射 `SHCR`）、脏表项清除与无效（`MCOR`）、Cache 读访问（`MCINS`/`MCINDEX`/`MCDATA0/1`）（R3S1 §7.6.1，PDF p96–p97 / printed 69–70）。
- L2 相关寄存器：延时与使能 `MCCR2`；读访问复用 `MCINS`/`MCINDEX`/`MCDATA0/1`（R3S1 §7.6.2，PDF p97 / printed 70）。

### 4.3 RTL 实现要点

| 要点 | 依据 | 实现约束 |
|---|---|---|
| I-Cache 用 VIPT | R3S1 §7.2.1（PDF p88 / printed 61） | 索引取 VA，tag 比较用 PA；路预测有效时只使能被预测路的 tag/data 读，未预测路 `CEN*` 拉高 |
| D-Cache 用 PIPT | R3S1 §7.3.1（PDF p91 / printed 64） | 索引与 tag 均取 PA，需 D-uTLB 当拍给出 PA；TLB 缺失时不得下发 D-Cache 读 |
| 行填充与 bank | §7.4.1、§7.4.3（PDF p92–p93 / printed 65–66） | L2 以 `PA[6]` 选 tag/data bank，单行填充落在单 bank；每 bank 4 个 128 bit micro-block 并行出一行 |
| RAM 延时 | §7.4.4 表 7.2–7.4（PDF p93–p95 / printed 66–68） | `TLTNCY/TSETUP/DLTNCY/DSETUP` 参数化流水级数；latency ≥ 2 时生成 2 分频 RAM 时钟，且该时钟受 `pad_yy_dft_mcp_hold` 关断 |
| ECC/Parity | §7.7 表 7.6–7.8（PDF p98–p99 / printed 71–72） | 按 `sram_list.md` 的粒度/校验位例化编码器；校验关闭时数据通路位宽与延迟不变（旁路） |
| partition | §16.4.4、§19.4.2.6/7（PDF p179、p407–p408 / printed 152、380–381） | way 分配前用 `{MLLWP.group[7:0]}` 与 `MLLCPID.PARTID` 生成 16 way 掩码；某 PID 无可用 group 时按「全 group 使能」处理 |
| 独占监测器 | §7.3.3（PDF p91–p92 / printed 64–65） | 局部监测器跟随 D-Cache 生命周期（未使能即 SC 失败），进程切换与同 cacheline 他核写均清状态 |
| Cache 操作 | §7.6.3 表 7.5、§3.2.4 表 3.9 | 按地址/set-way/全部三种遍历状态机；`*ALLS` 与 `sfence/fence.i` 走 DVM 广播通道，`MHCR.TLB_BROAD_DIS`/`FENCEI_BROAD_DIS` 可关闭广播 |
| 预取 | §7.5.1–§7.5.4（PDF p95–p96 / printed 68–69） | 预取须校验同页/4KB 边界、排除读敏感外设；cache 无效/清除期间冻结预取 |

### 4.4 可测验收点

1. 32KB/64KB 两组配置下，I-Cache 2 路 × 256/512 set、D-Cache 2 路 × 256/512 set 的 tag 命中与 FIFO 替换顺序可观测（§1.1；`sram_list.md` §2.2）。
2. VIPT I-Cache 在同色（同 set、不同 PA tag）地址序列下无别名误命中；D-Cache 在 PIPT 下无虚拟别名问题（§1.1、§4.3）。
3. `MHINT.IWPE=1` 时未预测路的 `CEN*` 保持无效，且路预测错误只引起一次重取，不影响体系结构可见结果（§1.2）。
4. `MHINT.LPE=1` 时 32B 短循环体命中后不再访问 I-Cache/BHT/BTB；`LPE=0` 时回到常规取指（§1.2）。
5. RAS 12 层嵌套内返回地址预测正确，第 13 层预测错误但不产生错误提交（§1.2 表 7.1）。
6. shareable+cacheable 页上两核读写同一行，MESI 状态迁移 M/E/S/I 与监听一致性无丢失；non-shareable 页不产生硬件一致性动作（§1.3）。
7. cacheable 页 LR/SC：地址或 Size 不匹配、他核写同 cacheline、进程切换后 SC 均失败；non-cacheable 页需局部+全局监测器同时通过才成功（§1.3）。
8. `MCCR2.TLTNCY/TSETUP/DLTNCY/DSETUP` 每种取值下，L2 访问延迟等于表 7.3/7.4 的有效周期；latency ≥ 2 时 RAM 时钟为 2 分频（§2.2）。
9. `PA[6]` 不同的两个 L2 行可在同拍并行访问；同一行的 4 个 micro-block 并行读出 64B（§2.1）。
10. `MCCR2.PAE=1` + `MLLWP` 掩码限制后，各 PID 只能分配到其 group 对应的 way；某 PID 掩码全 0 时表现为全 group 使能（§2.3）。
11. `MCCR2.IPRF` = 0/1/2/3 时 L2 指令预取条数正确并可回填；跨 4KB 边界停止预取（§2.3）。
12. uTLB 命中当拍得 PA；uTLB 缺失、jTLB 命中 ≤ 3 cycle；jTLB 缺失触发硬件 page table walk 并回填（§3.1）。
13. 复位后 uTLB/jTLB 全无效，无需软件初始化即可正常取指（§3.1）。
14. Svnapot 64KiB 表项命中覆盖 64KiB；非标准 NAPOT 组合产生 page fault；Svpbmt 的 NC/IO 覆盖属性生效、mode 3 按保留处理（§3.2）。
15. 逐 `RAMID` 注入 1bit 错误：I-Cache 重取、D-Cache 纠正并返回正确数据、jTLB 按 miss 重填、L2 纠正且 `FIX_CNT` 递增（§3.3；`sram_list.md` §3.4）。
16. 逐 `RAMID` 注入 2bit 错误：D-Cache 触发中断向量 16、L2 触发 PLIC 中断 ID 1，`ERR_WAY`/`ERR_INDEX` 可读，写 0 可清（§3.3）。
17. 18 条 Cache 操作指令逐条执行后，目标行/全部表项的脏数据已写回、表项已无效；带 `L1` 后缀的指令不改变 L2，其余按表 3.9 的作用域生效（§4.1）。
18. U 态执行任一 Cache 操作指令产生非法指令异常；`CUSTISAEE=0` 且 `COPINSTEE=0` 时在 M/S 态同样非法（§4.1）。
19. 复位后 L1 默认关闭、L2 自动开启；L1 关闭期间 L2 缺失仍回填（§4.2）。

### 4.5 UNKNOWN 与建议新增假设

| 编号 | 未覆盖项 | 现状证据 | 建议处置 |
|---|---|---|---|
| U-01 | 写合并（write combining）缓冲的存在与深度 | §7.3.1 只写「写最大 256 bit、支持任意字节组合」，未提写合并 | W0 不实现写合并，按 256 bit 写通路 + 写分配策略建模 |
| U-02 | L1/L2 MISS 状态机条数与 refill 缓冲深度 | 手册只给总线侧 outstanding（§11.1.2），未给核内 MSHR 数 | 参数化 `MSHR_NUM`，建议 8（对齐 8 通道数据预取），并在 MAS 记录 |
| U-03 | L2 partition 的 8 个 group 与 16 way 的对应关系 | §19.4.2.7 只给 group↔ID 掩码，未给 group↔way 映射 | 建议 2 way/group（16 way ÷ 8 group），参数化 |
| U-04 | Svnapot 非 64KiB 组合、Svinval 指令语义 | 表 1.3 只列版本号，正文无行为描述 | 按 RISC-V 标准实现；Svinval 至少实现 `SINVAL.VMA`/`SFENCE.W.INVAL`/`SFENCE.INVAL.IR` 的等价语义 |
| U-05 | `MHINT` 各使能位的具体 bit 位置（除 bit 19 外） | 图 19.33 为位图，OCR 未还原字段位号 | 按 §19.4.1.6 字段顺序建模，位号待核原 PDF 后回填 |

**建议新增假设**（本文件不改 `spec/design/assumptions.md`；编号由主代理统一分配，避免与其他 wave 重号）：

- **A-34**（MSHR）：L1/L2 MSHR 数与 refill 缓冲深度取参数化、默认 8，依据 §11.1.2 的 42 个 cacheable 读 outstanding 与 8 通道预取；验证方式为参数扫描 + 总线 outstanding 上限断言。
- **A-35**（partition）：L2 partition 按 2 way/group 建模（16 way ÷ 8 group），依据 `MLLWP` 的 8 个 group 字段与 16 路相联；验证方式为 8 个 PID 的 way 掩码定向用例。
- **A-36**（Svinval）：Svinval 行为按 RISC-V 1.0 标准实现（手册仅在表 1.3 声明支持），验证方式为 `sinval.vma`/`sfence.w.inval` 序列与 `sfence.vma` 等价性对照。
