---
title: OpenPif ACE/ACE-lite 通道与一致性规格（as-built 出向 + 分阶段目标）
type: composite
purpose: spec
status: draft
version: 0.3.0
created: 2026-12-05
audience: both
direction: both
tags: [spec, ace, ace-lite, coherency, snoop, dvm, l2, axi]
related_docs:
  - interrupt_bus.md
  - scope.md
  - ../../spec/design/mas_cluster.md
  - ../../spec/design/mas_l2.md
section_meta: []
---

# OpenPif ACE/ACE-lite 通道与一致性规格

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看状态口径（as-built / planned / not-supported） | §1.1 |
| 查手册要求的 ACE 事务集合 | §1.2 |
| 查 as-built 逐场景 `AxSNOOP`/`AxDOMAIN` 取值 | §2.2 |
| 查 CMO / DVM 的 as-built 行为 | §2.3 §2.4 |
| 查与手册表 11.6 的逐项差异 | §2.5 |
| 查 snoop 过滤与一致性分阶段目标 | §3 |
| 查实现波次的端口/时序契约 | §3.5 |
| 查缺口、证据与未决项 | §3.6 §3.7 |
| 查 Phase-2 目录/状态机/snoop 引擎（as-built） | §4 |
| 查 MSI 消息层与写无效策略 | §4.7 |
| 查 DVM 广播与死锁论证 | §2.4 §6.4 |
| 查消息分类与排序 | §5 |
| 查死锁预防（依赖图/转发抑制） | §6 |
| 查 Phase-2 WBS 与验收证据 | §7 |

> 手册语义（信号表、表 11.6 事务类型、表 11.7–11.11 DVM 编码）已由
> `interrupt_bus.md` §2.1–§2.2 逐条抽取，本文不重复抄录；本文给的是**本仓实现口径**：
> 哪些字段真的被驱动、取什么值、和手册差异在哪、下一阶段要补什么。

## 1 范围与状态口径

### 1.1 状态标记

| 标记 | 含义 |
|---|---|
| **as-built** | 当前 `rtl/` 树里有 RTL，且有 lint/仿真证据（本节逐条给文件与行号） |
| **planned** | 已定接口/判据，RTL 未落地（或曾在他树落地、本树无文件） |
| **not-supported** | 明确不做（给出理由与边界） |

**一句话 as-built**：本仓是 **ACE-lite 出向主口 + 每核私有 L2**，没有任何入向
snoop 通道（AC/CR/CD）、没有 DVM 收发、没有 snoop filter、没有 MSMPR。
多 hart 一致性 **不由硬件保证**（软件维护/平台约束），这决定了下文的全部边界。

### 1.2 手册要求（R3S1 第 11 章）

| 项 | 手册要求 | 出处 |
|---|---|---|
| 主口协议 | AMBA 4.0 ACE **或** AXI，二选一配置；128 bit | PDF p127 §11.1.1 |
| ACE 专有信号 | `biu_pad_ar{bar,domain,snoop}`、`biu_pad_aw{bar,domain,snoop}`、`rack/wack`、AC/CR/CD 三通道 | PDF p133 |
| 读事务集合 | ReadNoSnoop / ReadOnce / ReadNotSharedDirty / ReadUnique / CleanUnique / MakeUnique / CleanShared / CleanInvalid / MakeInvalid / DVM Message / DVM Complete（表 11.6） | PDF p133–p135 |
| 写事务集合 | WriteNoSnoop / WriteClean / WriteBack / Evict（表 11.6） | PDF p135 |
| DVM 编码 | TLB Invalidate / Physical ICache Invalidate / Synchronization（表 11.7–11.11） | PDF p135–p137 |
| 共享 L2 拓扑 | 「4 个核心共享一个 L2 Cache」，核间一致性由硬件维护 | PDF p88（printed 61）§2.3 |
| 侦听使能 | `MSMPR.SMPEN`（0x7F3，复位 0）：SMPEN=0 时顶层屏蔽向该核发 snoop | PDF p157（printed 130）§14.7.1、§19.4.2.4 |

**as-built 结论**：本仓满足「ACE-lite 出向」这一档；表 11.6 里依赖**入向 snoop 应答**
的事务（ReadUnique/CleanUnique/MakeUnique 的语义、Evict、DVM）在单核/私有 L2 形态下
没有对端，本仓要么不发、要么用等价编码发送（§2.2、§2.5）。

## 2 as-built：ACE-lite 出向通道

### 2.1 层次与端口

| 层 | 文件 | as-built 形态 |
|---|---|---|
| L2 子系统 | `rtl/l2/openpif_l2_top.sv` | `BUSTYPE=1`（ACE-lite）默认；内含 `openpif_l2` + `openpif_bus` |
| 总线组 | `rtl/bus/openpif_bus.sv` | 主口 5 通道 + CMO 通道 + 时钟桥；`AxSNOOP`/`AxDOMAIN` 直通 |
| 主口驱动 | `rtl/bus/openpif_bus_axi_master.sv` | 逐引脚赋值（`:207`–`:222`） |
| 编码常量 | `rtl/bus/pkg/openpif_bus_pkg.sv` | `ACE_AR_*`/`ACE_AW_*`/`ACE_DOMAIN_*`（`:29`–`:51`） |
| 核内例化 | `rtl/core/openpif_core_top.sv:3694`–`:3703` | 每核一个 `openpif_l2_top`（**私有 L2**） |
| cluster | `rtl/cluster/openpif_cluster.sv:89`–`:130` | 每核主口原样引出为数组，**无** AC/CR/CD |
| SoC | `rtl/soc/openpif_soc.sv:84`–`:130` | 单核 pass-through 主口，**无** AC/CR/CD |

端口宽度口径（as-built）：

| 信号 | 本仓宽度 | 手册 | 差异 |
|---|---|---|---|
| `ARID/AWID/BID/RID` | **4 bit**（`BUS_ID_W=4`，`openpif_params_pkg.sv:322`） | 8 bit（表 11.2/11.3） | 窄 ID；手册明示 SoC MUST NOT 依赖具体 ID 值（PDF p128），可用 |
| `RDATA/WDATA` | 128 bit | 128 bit | — |
| `AxADDR` | 40 / 48 bit（`PA_W` 二选一，`openpif_params_pkg.sv:7`–`:9`） | 40 / 44 / 48 bit | 不做 44 bit 档（见 `interrupt_bus.md` §4.3 U-3） |
| `RRESP` | 4 bit | 4 bit（表 11.5） | — |
| `AxBAR` | 只有 `AWBAR`（恒 `3'b000`，`openpif_bus.sv:401`） | `ARBAR`+`AWBAR` | 无 `ARBAR` 端口 |

`BUS_TYPE=1`（ACE-lite）是默认；定义 `QY_BUS_AXI4` 时 `BUS_BUSTYPE=0`，
`AxSNOOP`/`AxDOMAIN`/`AxLOCK` 全部驱动为确定 0（`openpif_params_pkg.sv:333`–`:341`、
`openpif_bus_axi_master.sv:365`–`:375` 的断言 `REQ-BUS-02/03`）。

### 2.2 `AxSNOOP` / `AxDOMAIN` 驱动表（逐场景）

| 场景 | ARSNOOP | ARDOMAIN | 来源 |
|---|---|---|---|
| L2 allocate 填充（取指/数据/TLB/普通 miss） | `4'b0011` ReadNotSharedDirty | `2'b01` Inner Shareable | `openpif_l2.sv:1686`–`:1689` |
| L2 预取（`L2_PORT_PF`） | `4'b0000` ReadOnce | `2'b01` | 同上 |
| NC（Device/Non-cacheable）读 | `4'b0000` ReadOnce | `2'b01` | 同上 `nc_rd_valid` 分支 |
| CMO `clean` | — | — | 写通道，见 §2.3 |
| 写回（L2 dirty/clean 行替换、`cbo.flush*`） | — | — | AWSNOOP `4'b0011` WriteBack，`openpif_l2_wb.sv:142` |
| NC 写 | — | — | AWSNOOP `4'b0000` WriteUnique，`openpif_l2.sv:598` |
| CMO `clean` / `flush` / `invalidate` | — | — | AWSNOOP `1001` / `1010` / `1011`，`openpif_bus.sv:446`–`:448` |

`AxDOMAIN` 恒为 `2'b01`（`openpif_bus_axi_master.sv:207`/`:221` 的
`ACE_DOMAIN_INNER_SHAREABLE`），**没有任何路径驱动 `2'b11`（System）**。
`ACE_DOMAIN_SYSTEM` 常量已定义（`openpif_bus_pkg.sv:51`）但无使用者。

**命名口径**：`openpif_bus_pkg` 的常量名沿用 **ACE** 命名（`READ_ONCE`、`WRITE_UNIQUE`），
而端口是 **ACE-lite**（`BUSTYPE=1`）。同一编码在两种协议下含义不同（ACE 的 ReadOnce
= ACE-lite 的 ReadNoSnoop）；按 ACE-lite 解码时行为与手册表 11.6 一致，但常量名容易误读。

`AxPROT` 恒 `3'b010`（`BUS_PROT_DEFAULT`，`openpif_bus_pkg.sv:53`）：
bit1=1 即**总线上所有访问都标为非安全（Non-secure）**，没有 secure 属性的区分通道。

`AxCACHE`：ACE-lite 时 `4'b1111`（allocate），纯 AXI4 时 `4'b0000`
（`openpif_bus_axi_master.sv:206`/`:220`）。

`AxLOCK` 只给 NC 的独占访问（非缓存 LR/SC/AMO），L2 填充/写回/CMO 永不锁定
（`openpif_l2.sv:600`、`:1690`）。

### 2.3 CMO 通道（as-built 与手册差异最大的一处）

`openpif_bus.sv` 的 CMO FSM（`:139`–`:150`）把 `cmo_op` 译成 AWSNOOP，并用
**固定 ID `4'hF`（`BUS_ID_CMO`）** 在写通道上发送：

| `cmo_op` | AWSNOOP | 手册等价事务 |
|---|---|---|
| 0 clean | `4'b1001` CleanShared | WriteClean（表 11.6） |
| 1 flush | `4'b1010` CleanInvalid | WriteBack（表 11.6） |
| 2 invalidate | `4'b1011` MakeInvalid | （表 11.6 未列 AW 侧 MakeInvalid） |

**差异（VERIFIED，读 RTL）**：手册表 11.6 的 WriteClean/WriteBack 要求
`AWLEN=3`、4 拍、`WSTRB` 全 1；as-built 发的是 `AWLEN=0` + **1 个空 beat**
（`WSTRB=0`、数据 0），见 `openpif_bus.sv` 文件头第 6–8 行与 CMO FSM。
这在「私有 L2 + 无对端 snoop」形态下等价于一次"按行标记"的写事务，**不违反**本仓
单核语义；但接入真实 ACE 互连（P2/P3）后，对端可能按 `AWLEN=3` 语义解释并越界合并。
⇒ 列为 P2 入口条件（§3.4 G-ACE-3）。

### 2.4 DVM 与 `sfence.vma` / `fence.i`

**Phase-1 as-built（出向总线）**：不发任何 DVM **报文**。`openpif_bus.sv` 只有
`sync_req/sync_ack` 排空握手（`:78`–`:79`、`:290`–`:291`），不编码 DVM Sync。

**Phase-2 第二步（簇内，as-built）**：`rtl/ciu/openpif_ciu_dvm.sv` 把核内已退休的
`sfence.vma` 编码成一条**本地 DVM 消息**（`ciu_dvm_op_e`：ALL/ASID/VA），经
`openpif_ciu_top` 的 `CIU_TXN_DVM` 事务广播到全部 L1D；每个 L1D 对整表做
clean+invalidate（脏行先写回 L2），完成后 CIU 回单拍 `dvm_done_o` 释放 sfence。
接口见 `design/ace_if.md` §10。**范围边界**：只做簇内 L1D；TLB/I-Cache 的失效仍在
核内完成，DVM 报文（ACE `1111`）仍不解析（AC 侧 `error=1`）。

TLB/ICache 的失效在核内完成：`openpif_sfence.sv` + `openpif_tlb_inval.sv` +
`openpif_l1i_inval.sv`。因此：

| 场景 | Phase-2 as-built | 手册要求 |
|---|---|---|
| 本核 `sfence.vma` | 核内 TLB 失效 + **簇内 L1D clean+invalidate 广播** | 本核失效 + DVM 广播（PDF p135） |
| 本核 `fence.i` | 核内 I-Cache 失效 | 本核失效 + PICI 广播 |
| 跨核失效 | **簇内已有通路**（CIU 广播）；跨 cluster 无 | DVM / 一致性互连 |
| 外部 DVM 报文（AC `1111`） | `CRRESP.error=1`（明确未支持） | DVM 解码 + 应答 |

⇒ 多 hart 场景下不再依赖 IPI + 各核自行 `sfence.vma`；跨 cluster 仍靠软件。
`MSMPR`（0x7F3）**未实现**（`csr_pkg` 无该地址），SMPEN 门控不存在。

### 2.5 与手册表 11.6 的逐项差异

| # | 手册条目 | as-built | 判定 |
|---|---|---|---|
| A-1 | NC 读 = ReadNoSnoop（DOMAIN=11, LEN=0） | `4'b0000`（ACE-lite 下即 ReadNoSnoop）+ DOMAIN=**01** | **编码等价、DOMAIN 不符**（见 A-6） |
| A-2 | NC 写 = WriteNoSnoop（DOMAIN=11, LEN=0） | `4'b0000`（ACE-lite 下即 WriteNoSnoop）+ DOMAIN=01 | 同上 |
| A-3 | 写 allocate 用 ReadUnique / CleanUnique / MakeUnique | 统一用 ReadNotSharedDirty 回填 + WriteBack 写回 | **语义降级**：只在本核是唯一 owner 时正确 |
| A-4 | clean 行替换 = Evict（AWSNOOP=0100） | 一律 WriteBack（`openpif_l2_wb.sv:142`） | **多发数据**，功能安全、浪费带宽 |
| A-5 | CMO 用 4 拍全 strobe 写 | 1 拍 `LEN=0` + 空 W beat | 见 §2.3 |
| A-6 | NoSnoop 类事务 DOMAIN=11（System） | 恒 01（Inner Shareable） | **偏离**；对不支持一致性的事务标成 shareable |
| A-7 | `ARBAR` 端口 | 无 | 端口缺项 |
| A-8 | `rack`/`wack` 完成应答 | 无 | ACE 完整协议缺项 |
| A-9 | DVM Message/Complete | 无 | 见 §2.4 |

A-3 的风险边界：私有 L2 把自己视为唯一缓存 owner，因此写 allocate 不做
ownership 获取。**只要平台保证同一 shareable 行不被第二个 ACE master/L2 缓存**
（单核，或软件把 SMP 窗口当 NC 用），语义正确；一旦接入多核共享互连，
两个 L2 可同时持有同一行 dirty 副本 ⇒ 数据丢失。这条是 §3 分阶段的根本理由。

## 3 snoop 过滤、一致性目标与缺口（分阶段）

### 3.1 as-built 为什么"不需要" snoop 过滤

每核私有 L2（`openpif_core_top.sv:3694`）是**唯一一致性点**：一致性域等于单核，
不存在第二个缓存副本，故无需 presence 目录、无需 AC 通道、无需过滤。
`openpif_l2` 内部保留 `L2_OP_PROBE_RSP` 操作码（`rtl/l2/pkg/openpif_l2_pkg.sv:32`）
但**没有对应端口**，属预留。

### 3.2 P2：簇内共享 L2（planned）

设计口径来自 `../../spec/design/mas_cluster.md` §4.6/§4.7（**注意：该文的「已实现」措辞
与当前树不符，见 `scope.md` §3.1 更正**）：

| 组件 | 口径 | 状态 |
|---|---|---|
| 共享 L2 | 4 核经仲裁器共享一个 L2，`INCL_EN=1` | planned |
| 严格 inclusive 反标 | L2 驱逐前先失效所有 L1D 副本 | planned |
| snoop filter | presence 影子目录（容量不足退化为全广播） | planned |
| 全局 exclusive monitor | 行粒度 LR/SC 监视器 | planned |
| DVM 广播 | `sfence.vma`/`fence.i`/`sync` 五入五出 | planned |
| 簇级 AMO 令牌 | 保证 N×M 次同址 AMO 原子 | planned |

本树 `rtl/cluster/` 只有 `openpif_cluster.sv`（集成：复位/strap/中断聚合/主口引出）
与 `openpif_cluster_lpm_tee.sv`（低功耗/TEE pad 汇聚），**没有任何一致性模块**。
`designs/openpif/code/design/filelist/openpif_rtl.f` 仍列出 `rtl/ciu/*`、
`rtl/cluster/openpif_coh_l2*.sv`、`openpif_cluster_ace.sv` 等 8 个不存在的文件
（该 filelist 是 OPENPIF 样例载荷导入的残留；`utils/vcs_compile.sh` 用
`utils/synth/gen_filelist.py` 现生成，不读它）。

### 3.3 P3：跨 cluster ACE（not-supported，现阶段）

| 能力 | 状态 | 理由 |
|---|---|---|
| AC 通道接收 snoop 并应答（CR/CD） | not-supported | 无端口、无 snoop 应答状态机 |
| DVM 报文收发 | not-supported | 无编码器/解码器 |
| `AxDOMAIN=11`（System 域）事务 | not-supported | 恒 01 |
| 多 cluster 一致性（CHI/CCIX 桥） | not-supported | 超出 R3S1 单 cluster 集成边界 |

### 3.4 每阶段验收判据

| # | 阶段 | 入口条件 | 判据（可执行） |
|---|---|---|---|
| G-ACE-1 | P0（as-built 冻结） | — | `utils/rtl_lint.sh` 0 error；`m5_axi_full`/`m4_*` 既有用例不退化 |
| G-ACE-2 | P1（私有 L2 平台约束） | 文档规定 shareable 窗口只能单核使用 | `SHARE_BASE/END` 窗口外的多核一致性靠软件；平台一致性检查 |
| G-ACE-3 | P2 前置：CMO 事务形态对齐 | §2.3 的 `LEN/WSTRB` 改为手册口径 | ACE VIP 协议检查（4 拍全 strobe） |
| G-ACE-4 | P2：簇内共享 L2 | §3.2 组件全部落地 | 跨核写→读、LR/SC、AMO、DVM、驱逐反标各有 directed 用例 + MATCH |
| G-ACE-5 | P3：ACE 跨 cluster | AC/CR/CD + DVM + SMPEN 全部实现 | 双 cluster VIP 场景 + `MSMPR.SMPEN=0` 屏蔽用例 |

### 3.5 接口契约（实现波次用）

#### 3.5.1 端口（P2 入口需要新增的）

| 方向 | 端口 | 宽 | 语义 |
|---|---|---|---|
| in | `pad_biu_acaddr` | `PA_W` | snoop 地址（手册 PDF p133） |
| in | `pad_biu_acprot` | 3 | snoop 保护属性 |
| in | `pad_biu_acsnoop` | 4 | snoop 类型 |
| in | `pad_biu_acvalid` | 1 | — |
| out | `biu_pad_acready` | 1 | 复位 0 |
| out | `biu_pad_crresp` | 5 | snoop 响应（含数据/所有权转移编码） |
| out | `biu_pad_crvalid` | 1 | — |
| in | `pad_biu_crready` | 1 | — |
| out | `biu_pad_cddata` | 128 | cache-to-cache 数据 |
| out | `biu_pad_cdlast`/`cdvalid` | 1/1 | — |
| in | `pad_biu_cdready` | 1 | — |
| out | `biu_pad_rack`/`wack` | 1/1 | ACE 完成应答 |
| out | `biu_pad_arbar` | 2 | 读屏障 |
| in | `pad_cpu_mdbgen`/`smp_en` | 1 | SMPEN 门控来源 |

`MSMPR`（0x7F3，M-RW，bit0=SMPEN，复位 0）需按 PDF p157 实现；SMPEN=0 时
上层必须不发 snoop 给该核（`openpif_coh` 的 `i_smpen` 口径）。

#### 3.5.2 时序约定

- snoop 应答必须**单 outstanding**（本仓不实现 snoop 排队）；`ACVALID` 握手后
  在固定拍数内给出 `CRVALID`（建议 ≤ 32 拍，超时由互连处理）。
- `CRRESP` 的 `PassDirty`、`IsShared`、`DataTransfer` 位按 AMBA ACE 编码；
  数据经 CD 通道传输（`CDLAST` 标记末拍，128 bit/拍）。
- 与 `AxLOCK` 的互斥：同一行有在飞独占事务时不得接受 snoop（P2 的 AMO 令牌同源）。

#### 3.5.3 与复位的交互

`trst_n` 只复位 JTAG 域；ACE 通道属 `SYS` 域，复位用 `pad_cpu_rst_b`。snoop 接收
逻辑复位后必须处于「不应答」态（`ACREADY=0`），避免复位期间误应答。

### 3.6 缺口清单（含证据）

| # | 缺口 | 证据 | 影响 | owner/门槛 |
|---|---|---|---|---|
| 1 | 无 AC/CR/CD 通道 | `rtl/cluster/openpif_cluster.sv:89`–`:130` 无该组端口 | 不能接收 snoop | P3 |
| 2 | 无 DVM | `rg DVM rtl/` 空 | 跨核 TLB/ICache 失效靠软件 | P2 |
| 3 | 无 MSMPR | `openpif_csr_pkg.sv` 无 0x7F3 | SMPEN 无法编程 | P2 |
| 4 | 写事务无 ownership 获取（A-3） | `openpif_l2.sv:1686` 填充码固定 RNBSD | 多缓存副本丢数据 | P2 |
| 5 | clean 行替换用 WriteBack（A-4） | `openpif_l2_wb.sv:142` | 带宽浪费 | P2 |
| 6 | CMO 事务形态（A-5） | `openpif_bus.sv:6`–`:8`、`:446`–`:448` | 互连兼容性 | P2 |
| 7 | `ARBAR` 缺失（A-7） | `openpif_bus.sv` 只有 `m_awbar` | 协议缺项 | P1 |
| 8 | `rack/wack` 缺失（A-8） | 端口清单无 | ACE 完整协议缺项 | P3 |
| 9 | filelist 列不存在的文件 | `designs/openpif/code/design/filelist/openpif_rtl.f:53`–`:70` | 手工按该文件编译会失败 | P1（文档/脚本清理） |
| 10 | `AxDOMAIN` 恒 01（A-6） | `openpif_bus_axi_master.sv:207` | 非一致性事务标 shareable | P1 |

### 3.7 未决项

| # | 项 | 现状 | 处置 |
|---|---|---|---|
| U-ACE-1 | 44 bit 地址档（PA40+ACE+SV48） | 未实现 | 按 `interrupt_bus.md` U-3 以 48 bit 参数化 |
| U-ACE-2 | snoop filter 容量与退化策略 | 只有设计口径（64 项 presence） | P2 开工前定容量/替换/退化阈值 |
| U-ACE-3 | cache-to-cache 供数 | 未做 | P2 可只做"失效不回数据"（只损性能） |
| U-ACE-4 | `AxDOMAIN=11` 的判定来源 | 无（恒 01） | P1 按 PMA 属性（`pma_sh`）选 01/11 |
| U-ACE-5 | `RRESP` 4 bit 的 `[3:2]` 语义 | 直通，不解释 | 与互连约定后用 `[1:0]`；`[3:2]` 留观测量 |

## 4 Phase-2：CIU 目录 + snoop 引擎 + MSI/DVM（as-built）

> 实现：`rtl/ciu/{pkg/openpif_ciu_pkg,openpif_ciu_dir,openpif_ciu_snoop,openpif_ciu_dvm,openpif_ciu_top}.sv`
> + `rtl/lsu/openpif_l1d_coh.svh`（L1D 一致性/DVM 切片）。接口冻结见
> `design/ace_if.md`（v1.1.0）。验证：`verification/tb/unit/ciu/tb_ciu.sv`（3 × 真实 L1D + CIU +
> DVM 编码器 + 共享 L2 模型，201 检查）。
>
> 本节起「as-built」指 Phase-2 代码已在树内并有仿真证据；与 §2 的 Phase-1
> as-built（ACE-lite 出向、无入向通道）不冲突：CIU 是**新的簇级一致性点**，
> `rtl/bus/openpif_bus_ace_snoop.sv` / `rtl/l2/openpif_l2_coh_dir.sv` 仍是
> 每-L2/每-总线组的 Phase-3 占位骨架。

### 4.1 状态机选型：MESI（M/S/I 子集），不用 MOESI

**结论：MESI 语义，落地为 I / S / M 三态；E 与 O 本阶段不实现。**

| 态 | 含义 | 目录字段 |
|---|---|---|
| I | 无 L1D 副本 | `valid=0` |
| S | 1..N 个 **clean** 副本 | `valid=1, state=S, sharers≠0` |
| M | 恰 1 个副本，**可能为脏** | `valid=1, state=M, popcount(sharers)=1` |

理由：

1. **E 需要 L1D 本地一致性状态位**。E（Exclusive-clean）的价值是"独占且干净时
   store 无需升级"。本阶段 L1D tag 行只有 {state[1:0], dirty, lock}，没有 E 位；
   用"每次 store 向 CIU 取行独占令牌"（§4.4）替代，语义等价、面积更小。
   代价：clean 独占行的首次 store 多一次 CIU 往返（后续同行的 store 走令牌命中，
   零往返）。
2. **O（Owner/Shared-Dirty）需要 cache-to-cache 转发**（CD 通道 + 数据搬运 +
   责任转移的竞态处理）。U-ACE-3 已裁本阶段可不做；O 态的唯一收益是省一次 L2
   往返，而本阶段 CIU 本来就串行化事务，收益不可见。**任何脏副本在被读共享/被
   独占时先写回 L2**（`CLEAN`/`CLEAN_INVAL`），数据只经 L2 汇聚。
3. **与 ACE 五态兼容**：ACE 的 I/SC/UC/SD/UD 在本口径下映射
   I→I、SC→S、UC→S（clean 但非同权，不单独记）、SD/UD→M（`PassDirty` 责任位
   由"谁在 sharers 里"唯一确定）。映射函数 `ciu_state_to_esm()` 保留 E/S/M 的
   对外口径（PMU/调试），M 的 SD/UD 细分留给 Phase-3 的 `PassDirty`。

**逐事件状态转移（目录视角）**

| 事件 | 命中 I | 命中 S | 命中 M |
|---|---|---|---|
| RN 读填充 `FILL` | 分配 `S{req}` | `S{sharers ∪ req}` | snoop owner `CLEAN_INVAL` → `S{req}` |
| RN 写独占 `OWN` | 分配 `M{req}` | snoop `sharers\{req}`（`INVAL`）→ `M{req}` | owner==req：`M{req}`；否则 `CLEAN_INVAL` → `M{req}` |
| AC 读类 | 无动作（CR.shared=1） | 无动作 | owner `CLEAN` → `S`（sharers 不变） |
| AC 失效类 | 无动作（CR.shared=0） | `INVAL` 全部 → `I` | `CLEAN_INVAL` → `I` |
| RN 写回 `WB` | — | — | **不反标**（§4.3） |
| 目录置换 | — | 先 `INVAL` victim 共享者，再覆盖 | 先 `CLEAN_INVAL` victim owner，再覆盖 |

### 4.2 目录结构（容量 / 替换 / 溢出）

| 项 | 取值 | 说明 |
|---|---|---|
| 几何 | 256 组 × 4 路 = **1024 行** | 64 B 行 ⇒ 跟踪 64 KiB 足迹 |
| 索引 | `PA[13:6]` | 与 L1D 的 128 set（`PA[12:6]`）不同粒度：目录组比 L1D 组大一倍，避免"同组 4 hart × 8 way 挤 4 路" |
| tag | `PA[PA_W-1:14]`（PA40 下 26 bit；`PA_W-13` 位） | 行对齐，低 6 bit 忽略 |
| 条目 | `{valid, tag[PA_W-14:0], state[1:0], sharers[HART_N]}`；PA40 下 33 bit | 1024 × 33 ≈ 34 Kb 触发器 |
| 替换 | 同 set 首個 invalid way，否则 round-robin（`rr_q[set]`） | 不用 LRU：目录是过滤器，淘汰代价=多一次探针+写回 |
| 溢出处理 | **淘汰 victim**：读 victim 的 `{state, sharers}`，按状态对全部共享者发 `INVAL`/`CLEAN_INVAL`，完成后再写新条目 | 不允许静默丢弃；淘汰期间新请求在 CIU 入口**背压**（不丢事务） |
| 超时 | 不在可综合路径 | 仿真断言（`tb_ciu` 的看门狗 + `$error`）；真实互连的超时属 Phase-3 |

**为什么"多记"安全、"漏记"禁止**（I-1/I-3 的实现依据）：

* 副本只能**经 CIU 的 fill** 产生 ⇒ 目录必被更新（不漏记）；
* 副本消失有三条路：CIU 的 snoop（目录同步清）、L1D 静默驱逐 clean 行（目录多记）、
  L1D 脏行写回（目录多记）。两条"多记"路只造成**多余探针**，探针在 L1D miss 时
  无害返回；
* 因此 **WB 不反标目录**：省掉"写回完成 → 目录清位"的跨模块环与第二写口，
  并消除"写回被在飞事务挡住"的死锁面（§6 R1）。代价是目录命中率略降。

### 4.3 为什么 WB 不反标目录（安全性论证）

设 hart A 持有行 L 的脏副本（目录 `M{A}`），A 驱逐 L 经 `l2_wr_*` 写回 L2，目录仍
`M{A}`。之后任一事件：

1. **B 读 L**：CIU 见 `M{A}` → 对 A 发 `CLEAN_INVAL`。A 的行已不在（驱逐完成或
   写回在飞）：
   * 写回在飞 ⇒ A 的按行引擎被 `array_quiet` 挡到写回排空后才服务探针，探针
     miss，CIU 的写回静默窗保证随后读 L2 看到新数据；
   * 写回已完成 ⇒ 探针 miss，读 L2 看到新数据。
2. **B 写 L（OWN）**：同上，A 被探针 miss；B 得 `M{B}`，其 store 先 miss 再 refill
   （refill 时目录 `M{B}`，req==owner ⇒ 零探针）→ 最终 store 命中。
3. **A 再读 L**：目录 `M{A}`，`mask = sharers\{A} = 0`，直接读 L2（数据已被 A 自己
   写回）→ `S{A}`。

⇒ 多余的一条 `M{A}` 记录不会造成数据错误，只会多一次探针。**目录因此是严格的
snoop filter，不是一致性真相源**（真相源 = 各 L1D + 共享 L2）。

### 4.4 写独占（store permit）：每次 store 的契约

L1D 的 store 在拿到 tag 口之前必须先持有**该行独占令牌**：

```text
st_valid_i && !token_hit  →  coh_own_req_o / coh_own_addr_o
                          ←  coh_own_gnt_i（单拍）
token_hit = own_vld_q && own_line_q == st_pa_i[PA_W-1:6]
st_ready_o 的必要条件含 token_hit（COH_EN=1 时）
```

* 令牌是**单行缓存**；清除条件：snoop 受理、按行/整表 CMO、`miss_any`（新 fill
  分配）、复位；
* store miss 的处理沿用 Phase-1 语义：先取令牌 → 目录置 `M{req}` → store 命中判定
  miss → 分配 fill（清令牌）→ fill 完成 → store 重试（重新取令牌；此时目录已是
  `M{req}`，零探针）；
* 正确性依赖 §4.1 的 M 态定义：`M{req}` 意味着"其它 hart 没有副本"，所以拿到令牌
  后本地 store 不会与别人的副本冲突。

### 4.5 L1D 侧实现：复用按行 CMO 引擎

`snoop` 不需要新的阵列端口：L1D 的按行维护引擎（`openpif_l1d_cmo_line`）已能
"按 PA 找 way → clean / invalidate / clean+invalidate"。Phase-2 把它扩成**双源
（LSU line-CMO / CIU snoop）串行仲裁**：

| 步骤 | 行为 |
|---|---|
| 受理 | `snp_ready_o=1` 且 `SNP_IDLE`；锁存 `addr/op` |
| 派发 | owner 状态机在引擎 `IDLE` 时置 `line_req_int`（snoop 优先于新的 EXT 请求） |
| 完成 | 引擎 `done` → `snp_done_o` 单拍 + `snp_hit_o` |
| 换源 | owner 之间插一拍 `QUIET`，保证引擎真的回 IDLE（否则上一位的 done 电平会被下一位误认） |
| 映射 | CIU `INVAL→01`、`CLEAN→00`、`CLEAN_INVAL→10`（引擎编码） |
| 静止条件 | snoop 用 `array_quiet_base`（**不含 `!ms_valid_q`**）：本核有在飞 miss 时阵列仍静止，探针可完成 |

**D-2（本核在飞 miss）为什么必须放行**：CIU 串行化事务。若 hart B 的 fill 请求
还在 CIU 排队，而 A 的 OWN 事务要 snoop B，B 的引擎若等 `ms_valid_q=0`（等自己的
fill），就与 CIU 的串行 FSM 构成环。B 此时**还没有该行副本**（fill 数据未到），
其阵列除写口外静止，探针读 tag 安全（`array_quiet_base` 已排除 fill/writeback/
RMW/probe 流水）。放行后探针 miss，环解除。

### 4.6 与 ACE 线编码的映射

| 方向 | 本仓编码 | ACE 编码 |
|---|---|---|
| AC（snoop 请求） | `ac_snoop_i[3:0]` 直接取 `openpif_bus_pkg::ACE_SNOOP_*` | ACSNOOP |
| snoop op | `ciu_snp_op_e`（3 值） | ACSNOOP 的子集映射（见 `design/ace_if.md` §7） |
| CR | `cr_resp_o = {rsvd4,data,error,pass_dirty,shared}` | CRRESP |
| CD | 恒 0（不做转发）；端口已接线（`cd_valid_o/cd_data_o/cd_last_o`） | CD 通道本阶段不引出 |
| 内部消息 | `openpif_bus_pkg::coh_msg_e` 已实际驱动（`msi_msg_o` 可观测） | 本仓私有，不与线编码混用 |

⚠ 编码口径：`openpif_bus_pkg::ACE_SNOOP_*` 是 ACE5 通用值；内部 `coh_msg_e` 是
本仓私有消息集，二者**不得**互相赋值（Phase-3 的 MSI 层负责映射）。

⚠ AC 端口的适用范围：本簇出向访问不经 ACE（CIU 是簇内终点），外部 master 的副本不在
本簇目录内。Phase-2 的 AC 端口只保证入向探针语义（本簇副本按 ACE 失效/清回、脏数据
落 L2）；Phase-3 集成必须把本簇 fill/写接到互连 ACE，或由互连侧 snoop filter 跟踪
外部副本，否则外部副本会失去一致性。`CRRESP.shared` 在此前提下只是建议位。

### 4.7 MSI 消息层与写策略（as-built）

`openpif_ciu_top` 的 `C_LOOK` 先做**事务 → MSI 消息**译码，再由消息决定"探针打谁、
发什么 snoop op"（`msi_msg_o` 观测）：

| 事务 | 目录命中态 | MSI 消息 | 探针 op | 目录下一态 |
|---|---|---|---|---|
| RN FILL | M（owner≠req） | `CLEAN_UNIQUE` | `CLEAN_INVAL` | `S{req}` |
| RN FILL | 其它 | `REQ_SHARED` | — | `S{sharers∪req}` / `S{req}` |
| RN OWN | M（owner≠req） | `CLEAN_UNIQUE` | `CLEAN_INVAL` | `M{req}` |
| RN OWN | S（含其它共享者） | `MAKE_UNIQUE` | `INVAL` | `M{req}` |
| RN OWN | 其它（含 owner==req） | `REQ_UNIQUE` | — | `M{req}` |
| AC 读类 | M | `CLEAN_SHARED` | `CLEAN` | `S`（sharers 不变） |
| AC 失效/升独占类 | M | `MAKE_INVALID`/`CLEAN_UNIQUE` | `CLEAN_INVAL` | `I` |
| AC 失效/升独占类 | S | `MAKE_INVALID`/`MAKE_UNIQUE` | `INVAL` | `I` |
| DVM | — | `DVM` | 无（整表本地冲刷） | 不变 |

**写策略 = 写无效（Write-Invalidate）**。写更新（把新数据广播给共享者）本阶段
**不做**：它需要 CD 数据通道与"哪个副本被更新"的责任位，而 §6.3 已定转发抑制
（`PassDirty=0`、CD 恒空）。等价效果由 `CLEAN`/`CLEAN_INVAL` 经 L2 汇聚——
脏数据只走 L1D→L2→读者，读者见 L2 的新值（每条路径都有 TB 断言，见 §7）。

**为什么 RN FILL 命中脏行用 `CLEAN_INVAL` 而不是 `CLEAN`**：§4.1 的转移表要求
FILL 后目录只记 `S{req}`。若探针只 `CLEAN`（保留旧 owner 的副本），目录就**漏记**
该副本——违反"多记安全、漏记不可能"（§4.2），随后任何 OWN 都不会探针它，
形成陈旧副本。TB 的 T1/T7 变异即由此打停。

## 5 消息分类与排序

### 5.1 消息分类

| 类 | 消息 | 发起 | 通道 | 备注 |
|---|---|---|---|---|
| M1 RN 请求 | `FILL`（读共享填充） | L1D | `rn_fill_*` | 必须经目录 |
| M2 RN 请求 | `OWN`（写独占） | L1D | `rn_own_*` | 必须经目录 |
| M3 RN 通知 | `WB`（脏行写回，4 beat） | L1D | `rn_wb_*` | 直通 L2，不反标 |
| M4 探针 | `SNP(INVAL/CLEAN/CLEAN_INVAL)` | CIU | `rn_snp_*` | 单组并行、单 outstanding |
| M5 响应 | `FILL_RSP`（512 bit） | CIU | `rn_fill_rsp_*` | 单拍、无 ready |
| M6 授予 | `OWN_GNT` | CIU | `rn_own_gnt_*` | 单拍 |
| M7 外部 | `AC` / `CR` | 互连 | `ac_*`/`cr_*` | CD 恒空 |
| M8 存储 | `MEM_RD` / `MEM_RSP` / `MEM_WR` | CIU↔L2 | `mem_*` | 读写独立通道 |
| M9 消息 | `COH_MSG_*`（MSI 消息集） | CIU | CIU 内部 | 由 `C_LOOK` 译码驱动，`msi_msg_o` 可观测 |
| M10 DVM | `DVM(ALL/ASID/VA)` | 核（`openpif_ciu_dvm`） | `dvm_req_*` → `rn_dvm_*` | 只碰 L1D：不查目录、不访问 L2 |

### 5.2 排序规则（实现即契约）

| # | 规则 | 实现点 |
|---|---|---|
| O-1 | 任一时刻只有**一笔目录事务**在飞（FILL/OWN/AC/置换） | `openpif_ciu_top` 的 FSM（`C_IDLE` 起） |
| O-2 | 同一事务内 snoop 全部完成（或全部无需）才允许 L2 读 | `C_SNP_WAIT → C_SETTLE → C_MEM_REQ` |
| O-3 | L2 读晚于最后一次写回 beat 握手 ≥ 4 拍（静默窗） | `wb_recent_q` 倒计时 + `C_SETTLE` |
| O-4 | 目录写在同一事务的 L2 读之后、响应之前 | `C_DIR_WR → C_RESP` |
| O-5 | WB 与目录事务无相对顺序（独立通道），不得反标目录 | §4.3 |
| O-6 | 外部 AC 只在 CIU 空闲且无 RN 请求时受理（RN 优先） | `ac_ready_o = C_IDLE && !pick_valid` |
| O-7 | 无重排：一个 hart 的 fill 与 own 都由同一 RN 端口串行进入；响应按事务顺序 | 单 FSM |
| O-8 | DVM 只在 `C_IDLE` 受理，且**优先于** RN/AC（同拍门掉 fill ready 与 ac_ready）；受理后不查目录、不访问 L2、不写目录 | `dvm_req_ready_o` + `CIU_TXN_DVM` |
| O-9 | DVM 的完成回执只在全部 L1D `rn_dvm_done_i` 到齐后给单拍 `dvm_done_o` | `C_DVM → C_DVM_ACK` |

### 5.3 单 outstanding 的代价与后续扩展

本阶段 CIU 是**单线程一致性点**：吞吐 = 1 事务 / (探针 + 静默 + L2 延迟)。代价是
多核并行 miss/升级时排队；收益是把排序/死锁/目录写口复杂度压到最低，且与
"Phase-2 第一步可验子集"的目标一致。后续扩展点（不改本阶段接口）：
* 多 outstanding 的目录写口仲裁（目录已按单写口设计，扩为写队列即可）；
* FILL 与 WB 的 L2 端口流水化（当前 WB 已独立，读仍是单笔）；
* MSI 消息层加在 `C_LOOK` 与 snoop 引擎之间（§8 冻结条款）。

## 6 死锁预防

### 6.1 请求-响应依赖图

```text
RN 请求(FILL/OWN) ──> 目录查表 ──> snoop 组 ──> L1D 按行引擎
                                                  │
                                                  ├─(脏)─> L1D 写回 beats
                                                  │            │
                                                  │            ▼
                                                  └──────> CIU WB 仲裁 ──> L2 写口
snoop 组完成 ──> 静默窗 ──> L2 读口 ──> 目录写 ──> RN 响应
AC 请求 ──> 同上（无 L2 读）
```

图中任一节点的出边都不回到它的祖先，前提是下面 8 条规则同时成立：

| # | 规则 | 违反后果 |
|---|---|---|
| R1 | WB 通道**永不等待**目录事务（独立仲裁，只等 L2 写口） | snoop 的 clean 写回被在飞事务挡住 → 环 |
| R2 | snoop 完成**不依赖 L2 读**（只依赖 L1D 本地引擎） | 探针等读、读等探针 → 环 |
| R3 | L2 读只在 snoop + 静默之后发出（O-2/O-3） | 脏数据未落到 L2 → 读到旧值（功能错） |
| R4 | 单目录事务在飞（O-1） | 目录/写口竞态 |
| R5 | 不做 cache-to-cache 转发（CD 恒空） | 探针/数据交错与责任转移竞态 |
| R6 | 引擎 owner 之间插 `QUIET` 拍 | 上一位 done 被下一位误认（功能错） |
| R7 | 不向"正在被本事务服务的请求者"发探针（mask 去掉 req 位） | 自探针（无意义且可能自锁） |
| R8 | DVM 的 L1D 侧静止条件用 `array_quiet_base`（不等 `ms_valid_q`） | 「CIU 等 DVM、DVM 等 CIU 的 fill」环（D-4/D-5） |

### 6.2 三个具体的环及排除

**D-1：本核 fill 等待自己参与的 snoop？**
本核的 fill 请求由 CIU 串行处理；只有**别人的事务**才可能 snoop 本核。若本核没有
在飞 fill，事务顺序保证不会自探针。若本核有在飞 fill（未响应），R7 与 §4.5 的
`array_quiet_base` 保证探针可在其 `ms_valid` 期间完成（该行尚不存在，探针 miss）。

**D-2：CIU 等 B 的探针，B 等 CIU 的 fill（经典环）**
B 的 fill 请求在 CIU 队列里未服务；A 的 OWN 要 snoop B。B 的按行引擎若要求
`!ms_valid_q` 才能启动，就永远等不到（fill 由同一个串行 FSM 发）。**排除**：B 的
snoop 路径用 `array_quiet_base`（允许 `ms_valid_q=1`），B 的阵列在 fill 数据到达前
静止，探针安全完成（miss）。B 的 fill 随后被服务，其目录查表会看到 A 的 `M`，按
§4.1 对 A 发 `CLEAN_INVAL`，A 的脏数据在 B 读 L2 之前落盘。

**D-3：WB 被在飞事务挡住（snoop 内嵌写回）**
A 的脏行被 snoop，A 的引擎发起 4 beat 写回，CIU 的 WB 仲裁与事务 FSM 独立，只要
L2 写口空闲就立即接收；L2 写口从不被 FILL 读占用（读写分离），故写回总能排空，
`snp_done` 必达。写回完成后的静默窗（O-3）保证后续读看到新数据。

### 6.3 转发抑制（forwarding suppression）

本阶段**明确不转发数据**：snoop 的 `CRRESP.data=0`、`PassDirty=0`，CD 恒空；脏数据
只经"L1D 写回 → L2 → 请求者读 L2"。理由：
* 省掉 CD 通道的拍级协议与 `PassDirty` 责任竞态（U-ACE-3 允许）；
* 与"单 outstanding + 先清后读"的排序天然一致，死锁面最小；
* 代价仅是一次 L2 往返（性能，不是正确性）。
Phase-3 若做转发，必须在 §5.2 O-2 之前插入 CD 数据阶段，并重证 §6 的 R2/R5。

### 6.4 DVM 广播的排序与死锁（as-built）

DVM 是一条**不碰目录、不碰 L2** 的事务（O-8）：CIU 只把 `(op, asid, va)` 扇出到
全部 L1D，等各自整表 clean+invalidate 完成后回 `dvm_done_o`（O-9）。因此新增的
依赖边只有「CIU → L1D 阵列维护」，必须证明它不回指 CIU：

**D-4：DVM 与在飞 miss 的互等**
设 hart B 的 L1D 有在飞 miss（`ms_valid_q=1`，fill 请求排在 CIU 队列里或正在做脏
victim 写回），而 CIU 此时受理了 DVM。若 B 的 DVM 侧要求 `ms_valid_q=0` 才能开始
扫表，B 就要等自己的 fill；fill 只能由 CIU 服务，CIU 又在等 B 的 `dvm_done`
⇒ 环。**排除**：DVM 的静止条件用 `array_quiet_base`（不含 `!ms_valid_q`）——fill
数据未到之前阵列对扫表是静止的；B 的整表冲刷先完成，随后 CIU 服务 fill。冲刷期间
到达的 fill 只会装一条**与 L2 一致**的 clean 行，晚于冲刷落地是可接受的（DVM 是
地址翻译屏障，不要求作废之后到达的数据）。

**D-5：DVM 与 snoop / CMO 的互斥**
同一 L1D 只有一套阵列写口与一个整表序列器：DVM 的受理条件显式要求
`SNP_IDLE && !snp_pend_q && lo_q==LO_NONE && !line_cmo_req_i && !cmo_req_i &&
!snp_valid_i`。DVM 持有整表序列器期间（`seq_req = dvm_pend_q | cmo_req_i`，DVM
优先），新的 `cmo_req_i` 只等待、不抢占；而 CIU 在 DVM 期间不可能发 snoop（单事务
在飞 O-1），故不存在「DVM 与探针同时改阵列」的窗口。

**D-6：DVM 完成不会丢 / 不会被重复受理**
CIU 逐 hart 记录 `send/wait`（同 snoop 序列器口径），`dvm_done_o` 只在全部
`rn_dvm_done_i` 到齐后的单拍给出；编码器的 QUIET 一拍保证同一条 sfence 不会被
重复受理，`sf_ready_o` 在整条消息完成前保持 0（单 outstanding）。

## 7 Phase-2 WBS 与验收

### 7.1 已完成（本步）

| # | 交付 | 证据 |
|---|---|---|
| P2-1 | 目录（256×4、RR、溢出淘汰、三态） | `rtl/ciu/openpif_ciu_dir.sv`；`tb_ciu` T1–T6 |
| P2-2 | snoop 引擎（分组并行、单 outstanding、hit 聚合） | `rtl/ciu/openpif_ciu_snoop.sv`；`tb_ciu` 的 `snp_cnt` 断言 |
| P2-3 | CIU 顶层（FILL/OWN/AC/WB/置换、静默窗） | `rtl/ciu/openpif_ciu_top.sv` |
| P2-4 | L1D snoop 接收 + store 独占令牌（`COH_EN` 生成分支） | `rtl/lsu/openpif_l1d_coh.svh` |
| P2-5 | 接口冻结 | `spec/design/ace_if.md` v1.0.0 → **v1.1.0**（增量：DVM/CD 接线/MSI 观测） |
| P2-6 | 双核/三核一致 TB（6 定向 + 40 轮伪随机） | `verification/tb/unit/ciu/{tb_ciu.sv,run.sh}`：**PASS 201 / FAIL 0** |
| P2-7 | `COH_EN=0` 零回归 | `tb_l1d` 119/0、`tb_l1d_cmo` 156/0、`tb_l1d_ecc` 362388/0；LSU 12 个 TB 全 PASS；参考 TB 19/0；sanity 9/9；全树 lint errors=0；DC analyze errors=0；VCS `Error-=0` + WARNCHECK=PASS |
| P2-8 | MSI 消息层落地（事务 → `coh_msg_e` → 探针组/目录下一态，`msi_msg_o` 观测） | `rtl/ciu/openpif_ciu_top.sv` 的 `C_LOOK`；§4.7 表；`tb_ciu` T8–T11 |
| P2-9 | MSI 写无效（双核交替写同一行 / 脏行升级 / AC MakeUnique / 转发抑制） | `tb_ciu` T8–T11 + 全局 `cd_hits==0`、`cr_bad==0` 断言 |
| P2-10 | DVM 簇内广播（`sfence.vma` ALL/ASID/VA → CIU → L1D 整表 clean+invalidate） | `rtl/ciu/openpif_ciu_dvm.sv` + `CIU_TXN_DVM` + L1D `dvm_*`；`tb_ciu` T12–T15；§6.4 死锁论证 |
| P2-11 | CD 通道接线（恒空）+ 快照一致性 | `cd_valid_o/cd_data_o/cd_last_o`；`tb_ciu` 全局监控 |

### 7.2 下一步（AceMsi）

| # | 项 | 入口条件 |
|---|---|---|
| P2-12 | `MSMPR.SMPEN` 门控（0x7F3） | §3.6 缺口 3 |
| P2-13 | 簇级集成（多核共享 L2，替代每核私有 L2） | `mas_cluster.md` §4.6/§4.7 |
| P2-14 | DVM 的 ASID/VA 粒度过滤（需要 L1D tag 增 ASID 字段） | 接口不变的前提下扩展 |
| P2-15 | 外部 DVM 报文（AC `1111`）编解码 | 当前 `error=1`，不得静默 |
| P2-16 | 性能：多 outstanding / 转发 / E 态 | 接口不变的前提下扩展 |
