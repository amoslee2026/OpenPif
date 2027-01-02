---
title: OpenPif Zone / TEE 安全域规格（zoneid、安全调试、安全中断分组）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-12-05
audience: both
direction: both
tags: [spec, zone, tee, security, mzoneid, debug, plic, pmp]
related_docs:
  - iopmp.md
  - debug.md
  - interrupt_bus.md
  - memory_model.md
  - ../../spec/design/soc_integration.md
section_meta: []
---

# OpenPif Zone / TEE 安全域规格

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看 Zone 的设计意图与手册要求 | §1 |
| 查 `mzoneid`（0x7F5）的 as-built 位域与写路径 | §2.1 |
| 查 TEE pad 接口与默认放行行为 | §2.2 |
| 查安全调试鉴权（`mdbgen`/`zdbgen`/`zoneid`） | §2.3 |
| 查安全中断分组现状 | §2.4 |
| 查 Zone 内存隔离现状与目标（总线 zoneid 属性） | §2.5 §3.1 |
| 查缺口、验收判据与未决项 | §3.2 §3.3 §3.4 |

## 1 范围与手册要求

### 1.1 状态口径

| 标记 | 含义 |
|---|---|
| **as-built** | 当前 `rtl/` 有实现与证据 |
| **planned** | 定义了接口/判据，RTL 未落地 |
| **not-supported** | 明确不做，给理由 |

**一句话 as-built**：Zone 在本仓是**软件标签 + 调试授权 + pad 观测**三件事：
`mzoneid` 可写、低 4 位经 pad 输出、`mdbgen`/`zdbgen[zoneid]` 决定调试是否放行。
**没有**任何基于 zoneid 的内存/总线隔离，也没有 Zone 相关的中断硬件分组。

### 1.2 手册要求（R3S1 第 9 章）

| 项 | 手册结论 | 出处 |
|---|---|---|
| Zone 定义 | 软件协调下的多个「执行域」，每个 Zone 可独立跑 OS + 应用；切换时整核归属该 Zone | PDF p104（printed 77）§9.2 |
| 隔离维度 | 代码执行、内存访问、外设、I/O 资源；Zone 间可共享内存 | PDF p103（printed 76）§9.1 |
| 内存隔离手段 | **PMP**：每个 Zone 一套 PMP 配置，由 M 模式可信固件（TF）在切换时保存/载入 | PDF p105（printed 78）§9.3.1 |
| 共享内存 | 把共享区权限同时写进各 Zone 的 PMP 配置表 | PDF p105 §9.3.1、图 9.3 |
| 缓存访问 | cache 命中同样先过 PMP；多核一致性同样受 PMP 保护 | PDF p107（printed 80）§9.3.1 |
| 中断隔离基础 | RISC-V 的 M 模式拦截 + `mideleg`；两种方案：M 模式统一分发 / 中断分组 | PDF p107–p109 §9.3.2 |
| 安全调试 | 安全调试使能关闭时，忽略同步/异步/硬件断点调试请求；`EBREAK` 当 nop | PDF p112（printed 85）§9.3.4 |
| Zone ID 寄存器 | `mzoneid`，M-RW，0x7F5；「不同的 ZoneID，对应不同的权限」 | PDF p407（printed 380）§19.4.2.5 |
| DVM 携带 ZoneID | TLB Invalidate 报文的 `ARADDR[31:24]` = ZoneID[7:0] | PDF p135（printed 108）表 11.7 |
| 侦听使能 | `MSMPR.SMPEN`（0x7F3，M-RW，复位 0） | PDF p157（printed 130）§14.7.1 |

集成侧（INT R2S1）另有 TEE pad 定义，见 §2.2。

## 2 as-built

### 2.1 `mzoneid`（0x7F5）

| 项 | as-built | 证据 |
|---|---|---|
| 地址 / 权限 | `0x7F5`，M 模式读写 | `rtl/csr/pkg/openpif_csr_pkg.sv:91` |
| 存储宽度 | 44 bit（写掩码 `0x0000_0FFF_FFFF_FFFF`），其余位读 0 | 同文件 `:102`；`rtl/csr/openpif_csr.sv:632`（读）、`:1008`（写） |
| 复位值 | 0 | `rtl/csr/openpif_csr.sv:885` |
| 语义 | 仅存储；**不参与任何权限判定**（PMP/LSU/总线均不消费） | 全树检索：`mzoneid` 只出现在 CSR 与镜像逻辑 |
| 低 4 位镜像 | `zoneid_q[3:0]`，在 retire/DM 共用提交口写 `0x7F5` 时更新 | `rtl/core/openpif_core_top.sv:4341`–`:4346` |
| 对外输出 | `zoneid_o[3:0]` | `rtl/core/openpif_core_top.sv:5883` |

**宽度口径冲突（登记，不裁决）**：手册图 19.37 的 Zone ID 字段覆盖 `[43:0]`
（PDF p407）；集成手册的 pad 只有 `core(x)_pad_zoneid[3:0]`（INT 表 4.10 p46）。
本仓按「CSR 存 44 bit、pad 出 4 bit」实现，`zdbgen[15:0]` 的 16 个 Zone 与 4 bit
pad 也不自洽（`../../spec/design/soc_integration.md` D-15 已登记同一冲突）。

### 2.2 TEE pad 接口

| 信号 | 方向 | 宽 | 本仓行为 | 出处 |
|---|---|---|---|---|
| `pad_cpu_mdbgen` | I | 1 | M 模式安全调试使能，扇出到各核 | INT 表 4.10（p46） |
| `pad_cpu_zdbgen` | I | 16 | 每 Zone 一位的 S 模式安全调试使能 | 同上 |
| `core(x)_pad_zoneid` | O | 4 | 镜像 `mzoneid[3:0]` | 同上 |
| `core(x)_pad_par_violation` | O | 5 | 关键寄存器奇偶校验错分类 | 同上 |

实现层次：

| 层 | 行为 | 证据 |
|---|---|---|
| `openpif_cluster_lpm_tee` | pad 汇聚/扇出；`TEE_EN=0`（默认）时 `mdbgen=1`、`zdbgen=16'hFFFF`（全放行），`zoneid`/`par_violation` 恒 0 | `rtl/cluster/openpif_cluster_lpm_tee.sv:14`–`:17`、`:28` |
| `openpif_cluster` | `TEE_EN` 参数透传；核侧端口在 `` `ifdef QY_CORE_PWR_TEE `` 内才接线 | `rtl/cluster/openpif_cluster.sv:40`–`:41`、`:278`–`:289` |
| `openpif_soc` | `TEE_EN` 参数（默认 0），pad 直引 | `rtl/soc/openpif_soc.sv:44`、`:145`–`:146` |

**构建口径**：`-DQY_CORE_PWR_TEE` 未定义时，cluster 不连接核的 `mdbgen_i`/
`zdbgen_i`/`lpmd_b_o`/`par_violation_o`，TEE 通路不生效。当前只有 SoC 集成 TB 的
`n1_lpm` 构建带该宏（`verification/tb/integration/soc/run.sh:100`）；默认 lint/回归构建不带。

`par_violation` 的 5 个 bit（集成手册要求 SoC 做 OR 后接系统复位）：

| bit | 含义 | as-built 源 |
|---|---|---|
| 0 | L1D/整数路径奇偶错 | `lsu_parity_err` |
| 1 | CSR 奇偶错 | 无源，tie 0 |
| 2 | TLB 奇偶错 | `mmu_parity_err` |
| 3 | BPU 奇偶错 | 无源，tie 0 |
| 4 | L1I 奇偶错 | `fe_cer_valid` |

证据：`rtl/core/openpif_core_top.sv:5886`。SoC 侧只把 5 bit 引出为 pad，
**没有**做 OR-接复位（`rtl/soc/openpif_soc.sv` 无该逻辑）⇒ 属 SoC 集成方责任。

### 2.3 安全调试鉴权

两层门控：

| 层 | 条件 | 被门控的动作 | 证据 |
|---|---|---|---|
| DM（编译期） | `SEC_DBG_EN=1`（默认） | 仅放行 halt 请求（`o_hart_halt_req` 的与项） | `rtl/debug/openpif_dm.sv:26`、`:246`–`:247` |
| core（运行期，按 Zone） | `dbg_sec_en = mdbgen_i \| zdbgen_i[zoneid_q]` | halt/resume/step/resethaltreq、抽象 CSR/GPR 访问、PB/ITR 注入、`dbg_req` | `rtl/core/openpif_core_top.sv:4328`–`:4340` |

鉴权失败的后果（as-built）：

- halt/resume/step/resethaltreq 请求被吞掉，核不进 Debug Mode；
- 抽象寄存器访问与 PB 访问回 `err`（DM 侧累加 `abstractcs.cmderr`）；
- `EBREAK` 在无调试模式时按普通异常处理（手册 p112 要求安全调试关闭时当 nop，
  本仓未按 nop 处理 ⇒ 见 §3.2 缺口 Z-3）。

`zdbgen` 用 `zoneid_q[3:0]` 选位，因此可区分的 Zone 数是 16；`mzoneid` 高 40 位
不参与选位。

### 2.4 安全中断分组

| 项 | as-built | 证据 |
|---|---|---|
| PLIC 安全属性 | **无**：PLIC 只有 U/S 权限检查与 offset 合法性检查，没有「安全中断源」位 | `rtl/pic/openpif_pic_plic.sv:264`–`:272` |
| M 模式拦截 | 有：标准 `mideleg`/`mip`/`mie` 通路 | `rtl/csr/openpif_csr.sv`（mideleg 存储）、`interrupt_bus.md` §2 |
| 中断分组 | **纯软件**：TF 把普通中断源配成 S 使能、安全中断源配成 M 使能，并设 `mideleg` | 手册 PDF p109 §9.3.2（图 9.9/9.10 的 TF 步骤） |
| Zone 与中断的绑定 | 无硬件绑定；Zone 切换由 TF 改 PLIC 使能与 `mideleg` | 同上 |

即：手册的「中断分组」在本仓就是标准 RISC-V 的 M 拦截 + 委托，没有额外硬件。

### 2.5 Zone 内存隔离现状

| 能力 | 状态 | 证据 |
|---|---|---|
| PMP 按 Zone 切换 | **有（软件）**：16 项 PMP/ePMP，TF 在切换时保存/载入 | `rtl/csr/openpif_pmp.sv` 文件头；手册 p105 |
| zoneid 参与 PMP 判定 | **无**：PMP 只看特权级/`MML`/`MMWP`，不看 zoneid | `openpif_pmp.sv` 端口无 zoneid |
| 总线 zoneid 属性 | **无**：`AxPROT` 恒 `3'b010`（全 Non-secure），`AxDOMAIN` 恒 `01`，无 USER/zoneid 侧带 | `rtl/bus/pkg/openpif_bus_pkg.sv:53`、`openpif_bus_axi_master.sv:207` |
| DVM 报文携带 ZoneID | **无**：本仓不产生 DVM | `ace.md` §2.4 |
| 外设/I-O 资源隔离 | **有（as-built，SoC 未例化）** | `iopmp.md` §1.1 |

## 3 目标规格、缺口与判据

### 3.1 目标：Zone 隔离的硬件化（planned）

分三级，按投入递增；**当前一律 planned**。

| 级 | 能力 | 方案 | 入口条件 |
|---|---|---|---|
| Z-L1 | zoneid 上总线 | 在 `AxPROT` 之外增加 zoneid 侧带（AXI `AxUSER` 或 ACE `AxDOMAIN` 复用，见 U-Z-1）；SoC 防火墙按 zoneid + 地址检查 | 互连/防火墙确定侧带格式 |
| Z-L2 | Zone 内存域 | 每个 Zone 一张「允许访问的物理区间」表；越权返回总线错误；表由 TF 在 M 模式维护 | 与 `iopmp.md` 的 MD 机制共用实现 |
| Z-L3 | Zone 外设隔离 | 外设访问带上 zoneid，外设侧或目标端 IOPMP 按 zoneid 放行 | 目标端 IOPMP（`iopmp.md` U-IOPMP-4） |

Z-L1 的判定来源建议：`mzoneid[3:0]` 在 LSU 发射时随事务锁存，跟随该事务到总线，
**不随后续 `mzoneid` 写变化**（与 PMP 检查同理，必须按访问发起时的上下文判定）。

**not-supported**（现阶段）：Zone 级 cache 分区（`mllcpid`/`mllwp` 只是 CSR 存储，
L2 无 way 分区逻辑）、Zone 级 TLB 标记、Zone 间可信通信硬件通道。

### 3.2 缺口清单

| # | 缺口 | 证据 | 影响 | 归属 |
|---|---|---|---|---|
| Z-1 | zoneid 不参与内存访问判定 | `openpif_pmp.sv` 无 zoneid 端口 | Zone 隔离靠 PMP 表的软件切换，切换窗口有风险 | planned Z-L1/L2 |
| Z-2 | 无总线 zoneid 属性 | `AxPROT` 恒 Non-secure | 外设无法区分 Zone | planned Z-L1 |
| Z-3 | 安全调试关闭时 `EBREAK` 未按 nop 处理 | `rtl/core/**` 无 `dbg_sec_en` 与 EBREAK 的与项 | 与手册 p112 不符 | 待定（core 属主） |
| Z-4 | `par_violation` 未接系统复位 | `rtl/soc/openpif_soc.sv` 只引出 | 篡改后系统不复位 | SoC 集成方 |
| Z-5 | `MSMPR`（0x7F3）未实现 | `openpif_csr_pkg.sv` 无 0x7F3 | SMPEN 无法编程 | 与 `ace.md` §3.6 #3 同一项 |
| Z-6 | `mllcpid`/`mllwp` 无 L2 效果 | CSR 仅存储 | cache 分区不可用 | planned/后续波次 |
| Z-7 | TEE 通路依赖全局宏 | `ifdef QY_CORE_PWR_TEE` | 默认构建下 pad 无效 | 集成约定 |

### 3.3 验收判据（目标态）

| # | 判据 | 方法 |
|---|---|---|
| V-Z-1 | `mzoneid` 读写/掩码/复位符合 §2.1 | CSR 单元 TB（`tb_csr`） |
| V-Z-2 | `mdbgen=0 && zdbgen[zone]=0` 时 halt/抽象访问/PB 全被拒绝且 `cmderr` 正确 | `verification/tb/unit/lpm_tee` 扩展 |
| V-Z-3 | `zoneid_o` 跟随 `mzoneid` 写（含 DM 写路径） | SoC 集成 TB（写 0x7F5=5 观测 5） |
| V-Z-4 | Z-L1 落地后：同一事务的 zoneid 与发起时一致，跨 Zone 访问报错 | SoC 防火墙用例 |
| V-Z-5 | 安全中断分组：M 模式拦截 + `mideleg` 行为符合手册表 9.1 | 中断定向用例 |

### 3.4 未决项

| # | 项 | 现状 | 处置 |
|---|---|---|---|
| U-Z-1 | zoneid 侧带载体（`AxUSER` / `AxDOMAIN` / 专用线） | 未定 | 与互连协议一并冻结；`AxDOMAIN` 已被一致性占用，倾向 `AxUSER` |
| U-Z-2 | Zone 数与位宽（4/8/16/44） | CSR 44、pad 4、`zdbgen` 16 三者不一致 | 交付前统一；短期按 pad 4 bit 对外 |
| U-Z-3 | Zone 切换的原子性（PMP 与总线表同时生效） | 无硬件保证 | 软件按「关中断→改表→开中断」序列；如需硬件，另立条目 |
| U-Z-4 | `par_violation` 的复位策略（分级/整机） | SoC 未接 | 由集成方按安全等级决定 |
