---
title: "OpenPif（原 OPENPIF）多 hart 集群微架构（mas_cluster：hart 身份 / 启动 / 一致性 / 原子 / 中断路由 / 总线共享）"
type: composite
purpose: mas
status: pending
version: "0.2.0"
created: "2026-11-24"
updated: "2026-11-24"
audience: both
direction: output
tags: [design, mas, cluster, smp, hartid, coherence, mesi, lrsc, atomic, plic, clint, multi-hart]
related_docs:
  - architecture.md
  - mas_bus.md
  - mas_l2.md
  - mas_memory.md
  - mas_pic.md
  - ../spec/interrupt_bus.md
  - ../spec/memory_model.md
  - ../../spec/design/microarch/system.md
  - ../../spec/design/microarch/l2_bus.md
  - ../../spec/design/microarch/memory.md
section_meta: []
---

# OpenPif（原 OPENPIF）多 hart 集群微架构（mas_cluster）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

> **本文件的版本关系（先读这一段）**
> 本文件在 2026-11-24 按 `openpif_*` 核**重写**（台账 `I-168`）。上一版描述的是迁移前
> 的 `openpif_cluster` / `openpif_core`（4 核 + 私有 L2 + 8 B 通道 + 外部 PIC/DM），其代码
> 目录 `rtl/cluster/**` 在 OPENPIF 迁移中**已被删除**，文中引用的 `openpif_core`、
> `openpif_core_defs_pkg`、`openpif_axi8_ram_bridge`、`openpif_smp_arb` 在当前树中都不存在。
> 为不破坏既有的锚点引用（`designs/openpif/verif/test_points.json` 等），旧文**整段保留在
> 附录 A**（标题逐字未改，编号也未改，因此旧锚点仍然解析），但**不再代表当前设计**。
>
> 本文的判据分级：**VERIFIED** = 本单在本仓实测/读码得到；**INFERENCE** = 由已证事实推导，
> 未实测；**UNKNOWN** = 手册无定义或本阶段不做（§9 登记）。工作量估算一律标 [INFERENCE]。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 手册要求 vs 本仓现状（逐条映射） | §1、§2 |
| 多 hart 的设计决策（hart 数/mhartid/启动/一致性/原子/中断/总线/复位） | §3 D-CL-1 … D-CL-9 |
| 主核要改什么（patch 草案，文件:行） | §4 P1 … P8 |
| 本单实测的可行性证据（2 核 + 共享存储 + 微基准） | §5 |
| 分阶段路线、验收点与工作量 | §6 |
| 最小可交付子集 | §7 |
| `max_power_multicore_novec` 要达到什么条件 | §8 |
| 风险、未决项、偏差登记 | §9 |
| 与既有文档的接口 | §10 |
| 旧 `openpif_cluster` 设计（已废弃，原文） | 附录 A |

---

## 1 目标、范围与手册映射

### 1.1 目标

**1-03** 要求「参考 TB 全量例 `PASS=19` 的判据不降档」，因此 `max_power_multicore_novec`
目前记 `n/a`（`utils/run_vendor_tb.sh:90-93` 的 `CASES_NA`）这件事**必须按能力补齐**才能算数。
本文件回答三件事：

1. **设计**：多 hart 集群的架构口径（hart 数、`mhartid`/`misa`、启动、一致性、原子、中断路由、
   总线共享、复位/时钟、参数化清单）；
2. **可行性**：在**不改冻结 RTL** 的前提下，用两颗真核 + 一份共享存储把关键前提测出来（§5）；
3. **路线**：使该用例可达的分阶段工作与工作量，以及最小可交付子集（§6/§7/§8）。

> **先说结论（本单实测，详见 §8.1.1）**：`max_power_multicore_novec` 的 in-tree 配置是
> `CORE_NUM=1`，它在本仓**当前单 hart RTL 上就跑出了 `RESULT ... PASS`**（Verilator，判据与
> 其余 18 例同一套）。也就是说"全量例 PASS"**不依赖**多 hart RTL；多 hart 要补的是"真实 4 核
> 能力"（`CORE_NUM=4` 的变体、跨核可见性与原子性），那是另一笔账（§6 的 R0–R4）。

### 1.2 范围

| 在范围内 | 不在范围内（归属） |
|---|---|
| hart 身份、启动与复位策略、集群层次 | JTAG TAP / DTM / DM 本体（`I-167`、`mas_dm.md`） |
| 一致性方案选择与论证（含"为什么 L2 单点不可行"） | L1D/L2 内部微架构（`memory.md` / `l2_bus.md`） |
| LR/SC 与 AMO 的跨 hart 语义与缺口 | 向量/浮点执行（`fpvec.md`） |
| PLIC/CLINT 的目标 hart 路由（本体在 SoC 层） | PLIC 内部优先级仲裁细节（`mas_pic.md`） |
| 多 hart 的 AXI/ACE 端口汇聚与独占监视 | DCP/LLP 的完整实现（S2 之后） |

### 1.3 手册映射（R3S1 `inputs_docs/user_manual_r3s1/`，页码=印刷页）

| 手册条目 | 位置 | 要求 | 本仓现状 |
|---|---|---|---|
| 同构多核，1~4 核可配 | §1.1（PDF p1 附近，行 144/150） | 1~4 个核 | 1 核（`openpif_core_top`） |
| L1 支持 MESI、L2 支持 MESI | §1.1（行 164）、§7.3.2/§7.4.2（p65/p66） | 硬件维护一致性 | **未实现**（§2.2） |
| 4 核共享 1 个 L2；核间一致性硬件维护 | §7.1（p64，行 2311） | 共享 L2 | **每核私有 L2**（偏差 D-CL-01） |
| shareable + cacheable ⇒ 硬件保证一致；non-shareable + cacheable ⇒ 软件维护 | §7.3.2（p65，行 2460-2464） | 两条口径 | 只实现后者（软件维护） |
| L1 局部监测器 + L2 全局监测器；NC 页需两者共同作用 | §7.3.3（p65-66，行 2468-2500） | LR/SC 两级监测器 | **只有本地监测器**（§2.4） |
| CIU：MESI + 2 路监听缓冲 + 数据旁路 + TLB/I-Cache 无效广播 | §2.3.1（p10 附近，行 488-490） | 集群 CIU | **as-built 部分**：`rtl/ciu/` 存在目录+snoop 引擎（MSI 语义，256×4，4 hart），但未在 `openpif_cluster` 例化；L2 `ciu_*` 口由核内 CMO 请求驱动 `@spec-ref rtl/ciu/openpif_ciu_top.sv:1-25` |
| DCP：1 个可配 AXI4.0 设备一致性口，128 bit | §1.1（行 158）、§2.3.4（行 500-502） | DCP | 核边界无 DCP 引脚 |
| PIC = PLIC（1023 源/32 级）+ CLINT（软/计时中断）；外置、支持多 cluster 分发 | §2.4（行 511-521）、§10 | 外置 PIC | 核内只有 `irq_src_i[16:0]` 桩 |
| 全局 64 bit 计时器 + 每核私有 `mtimecmp` | §2.4（行 521） | CLINT | 核内只有 `mtime_i` 与 `stimecmp` |
| `mhartid`=0xF14，机器模式只读；非 M 访问非法 | §4 CSR 表（p37，行 1341）、§19.1 | 每核不同 | 只读常量 **0**（所有 hart 相同） |
| `msmpr`=0x7F3，bit0=SMPEN：0 表示不处理监听、顶层不下发监听 | §14.7.1（p146，行 4688-4694）、§19.4.2.4 | 监听使能 | **无此 CSR** |
| `mrvbr` 由 `pad_core(x)_rvba[39:1]` 决定、**各核私有**、MRO | §14.7.1（行 4698-4700） | 每核复位向量 | `boot_pc_i` 已是每核引脚（§2.5） |
| `mrmr` 已删除；各核复位由 `pad_core(x)_rst_b` 独立控制 | §14.7.1（行 4682-4686） | 每核复位 | 只有单个 `rst_n`（§2.6） |
| 推荐编程序列含 `csrsi msmpr,0x1`（开 D-Cache/MMU 之前） | §16.1 示例（p173，行 5185-5197） | 软件会写 `msmpr` | 写 `msmpr` 现在**非法指令** |

---

## 2 as-built 现状（VERIFIED）

### 2.1 层次：每核自带 L1I/L1D/L2，核边界只有一个 ACE-lite 主口

```text
openpif_core_top                        (rtl/core/openpif_core_top.sv)
├── frontend / rename / issue / exec / fpu / mdu / retire / csr ...
├── LSU ─ L1D(64KB/8way, write-back)  ─┐
├── LSU ─ nc 旁路（NC_LD/NC_ST）      ─┤
├── frontend ─ L1I(64KB/8way)         ─┴─ openpif_l2_top（1MB/16way，write-back）─ openpif_bus
└── m_ar*/m_r*/m_aw*/m_w*/m_b*  ← **唯一对外端口**（ACE-lite + AXI4 子集，128 bit）
```

证据：`rtl/core/openpif_core_top.sv:117-186`（端口）、`:2380-2502`（`l2_top` 例化）、
`spec/design/microarch/l2_bus.md` §1/§2。核边界**没有**：snoop 从口（`ac*/cr*/cd*`）、
DCP 从口、LLP 独立引脚、`l2cache_flush_*` 引脚。

### 2.2 写策略：L1D 与 L2 都是 write-back ⇒「L2 单点一致」不成立

| 事实 | 证据 |
|---|---|
| L1D 有 dirty 位、脏行逐出时 4×16 B 写回 L2；`fence.i` 的 clean-all 需要扫全部脏行 | `rtl/lsu/openpif_l1d.sv:1-24`（职责 3/6）、`:111-116`（clean_all 口）、`:910-960`（写回通道）、`memory.md` §5.2 |
| L2 是 write-back + write-allocate；脏行替换走 `WriteBack` | `l2_bus.md` §1、§7 |
| L2 与 L1D 的包含关系：as-built **不维护**（单核不需要） | `l2_bus.md` §1「非包含」、§8「L2 tag 即目录（单核）」 |
| 每核 L2 私有 ⇒ 数据可能同时脏在两个核的两级里 | 结构：`rtl/core/openpif_core_top.sv:2494-2502`（L2 在核内） |

**结论（这是本设计的第一个关键判断）**：本仓 L1D **不是写穿**，L2 也**不是共享**，所以
「让 L2 成为唯一一致性点」这一简化**在 cacheable 路径上不成立**——一份共享数据的权威副本
可能停在某个核的 L1D（dirty），连它自己的 L2 都没有。§5 的 T2b 用真核实测证明了这一点
（另一核持续读到 0，DRAM 也一直是 0）。

要让「L2 = 唯一一致性点」成立，只有三条路（§3 D-CL-4 展开）：
**(a)** 共享页不进 L1D（PMA 上 `c=0`，即 NC 旁路——零 RTL 改动，今天就能用）；
**(b)** 把共享页的写改成写穿并让 L1D 可被监听/失效（要改冻结 RTL）；
**(c)** 把 L2 移出核、做成共享 L2 + 目录（要重构层次）。

### 2.3 L2 已经预埋了单核 MESI 的"目录点"与 CIU 口

`openpif_l2_top` 的端口里有完整的一组 CIU 口（`ciu_req_valid/ready/op[1:0]/addr`、
`ciu_rsp_state[1:0]/hit/data[511:0]`），语义见 `l2_bus.md` §3/§8（`SNOOP_FILL` / `SELF_CMO`，
行状态 I/S/E/M，2 项 snoop buffer）。**但在核顶层它被接死成 0**：

```systemverilog
// rtl/core/openpif_core_top.sv:2494
`.ciu_req_valid_i    (l2_ciu_req_valid),
.ciu_req_ready_o    (l2_ciu_req_ready),
.ciu_req_op_i       (2'd0),
.ciu_req_addr_i     ('0),
```

同样，LSU 的 CMO 请求在核内被接 0（`:3475  assign lsu_cmo_req = 1'b0;`，文件头 `:86`
的 WAIT 条目明说「ciu/cmo 口悬空」）。

**这就是最便宜的扩展点**：S1/S2 需要的"按 PA 让某个核的 L2 写回/失效"只差把这两组口
**引出到核边界**（P4），不需要重写 L2。

### 2.4 LR/SC 与 AMO：只有本地监测器，没有全局监测器，NC 页的 SC 恒失败

| 事实 | 证据 |
|---|---|
| 保留位在 `openpif_amo` 内，粒度 8 B（`pa[PA_W-1:3]`），记录 LR 的字节集合，SC 的字节集合必须 ⊆ 它 | `rtl/lsu/openpif_amo.sv:14-24`（职责 2）、`:73-107` |
| 清除条件：SC（成败）、**比该 LR 更年轻**的同 8 B 粒度本核 store、`resv_clear_i`（flush/trap/sfence/写 satp） | 同上、`memory.md` §8 |
| 跨 hart 写**没有**任何通路能清本核的保留位（核边界没有 `i_rsv_clr_ext`，`amo` 的 `resv_clear_i` 由核内 LSU 驱动） | `rtl/lsu/openpif_amo.sv:52`、`core_top` 端口表无该信号 |
| NC/IO 页的 AMO **没有**读-改-写三段事务（`memory.md` §8 的 as-built 注记；但本单实测显示 NC AMO 的 RMW 自身可用，见 §5.3 T3a） | `rtl/lsu/openpif_lsu.sv` 的 `@agent-caution`、`memory.md` §8 |
| 总线主口把 `ARLOCK/AWLOCK` **恒接 0** | `rtl/bus/openpif_bus_axi_master.sv:154/167` |

实测补充（§5.3）：**本核的本地保留位寿命很短**——LR 之后做 8 次整数环仍能 SC 成功，
16 次（约 30 拍）就必失败；300 次当然也失败。手册与 `memory.md` §8 的口径是"直到下次
清除事件"，所以这是 as-built 的**新发现缺陷**（候选 `I-168-a`，见 §9），它把"用 LR/SC 做
锁"的可用窗口压到"紧邻两条指令"。

### 2.5 hart 身份与启动

| 项 | 现状 | 证据 |
|---|---|---|
| `mhartid`(0xF14) | 地址已实现、**只读常量 0**（`rdata_c = 64'd0`），写非法（`f_csr_ro`），非 M 访问非法（`f_csr_min_prv`：4'hF ⇒ M） | `rtl/csr/openpif_csr.sv:215/245/463`、`:262-272` |
| hart id 输入 | **无**（`HART_ID_W=4` 只在 `params_pkg:116` 定义，没人用） | `rtl/common/openpif_params_pkg.sv:116`、`core_top` 端口表 |
| `misa` | 只读常量 `0x8000_0000_0014_112f`，与 hart 无关 | `params_pkg:130-140`、`system.md` §3 |
| 复位向量 | **每核引脚已存在**：`boot_pc_i[63:0]`（= `pad_core(x)_rvba`），tie 0 时回落参数 `BOOT_PC_DFLT` | `rtl/core/openpif_core_top.sv:121/191-195`、`system.md` §10 |
| 复位入口特权 | M 态，`mstatus.MPP=11` | `system.md` §10 |

**这块几乎是白送的**：手册要求"`mrvbr` 各核私有、由引脚决定"，本核的 `boot_pc_i` 已经就是
这个引脚。多 hart 只需要每核接不同的 strap，再补 `mhartid` 的值来源。

### 2.6 中断、复位、时钟

| 项 | 现状 | 证据 |
|---|---|---|
| 中断输入 | `irq_src_i[16:0]`，**每一位就是 `mip` 的 code**（bit3=MSIP、7=MTIP、11=MEIP、1/5/9=SSIP/STIP/SEIP、13=LCOFI、16=MCIP） | `rtl/core/openpif_core_top.sv:124` → `u_csr.i_irq_src`（`:3187`）；`official TB` 的映射 `verification/tb/vendor/tb_vendor_core.sv:268-271` |
| 计时器 | `mtime_i[63:0]` 全局唯一；核内 `stimecmp` 比较产生 STIP | `system.md` §6 |
| PLIC / CLINT | **核内没有**（`system.md` §1 明确划到 SoC 层）；手册要求外置 PIC | `system.md` §1 |
| 复位 | 单个 `rst_n`（+ `sys_clk_i`）；**没有** per-hart 复位、没有 `hartreset` | `core_top` 端口表 |
| 时钟 | `clk_i` / `sys_clk_i`（CPU/SYS 两域由 `bus_cdc` 桥接，`BUS_CLK_RATIO`） | `l2_bus.md` §9.4 |
| `msmpr`(SMPEN) | **完全未实现**（手册 §16 的推荐序列会写它 ⇒ 现在必陷非法指令） | 全树 grep 无 `msmpr`；`csr.sv` 的 `f_csr_hit` 不含 0x7F3 |

### 2.7 总线

- 主口是 ACE-lite 风格的 AXI4 子集：`AxLEN ∈ {0,3}`、`AxBURST=INCR`、`AxLOCK=0`、
  读/写各 8 并发（`BUS_RD_OSTD/WR_OSTD`），ID 4 bit（`BUS_ID_W`）；`AxDOMAIN/AxSNOOP` 已按
  手册表 11.6 选型（`l2_bus.md` §9.1）。
- NC 路径（`openpif_l2_nc`）是**单拍旁路**，读用精确字节地址、写 16 B 对齐 + `WSTRB`；
  同一核同一时刻只有 1 笔在途（LSU 的 `nc_gate`，`rtl/lsu/openpif_lsu.sv:46/534`）。
- 因此"多 hart 汇聚"就是**多主口仲裁 + 独占监视 + 地址译码**，不需要改核内总线。

---

## 3 设计决策

### D-CL-1 hart 数

| 项 | 取值 | 理由 |
|---|---|---|
| 参数 | `N_HART`（默认 **4**，合法 1/2/4） | 手册 1~4 核；`max_power_multicore_novec` 的 4 条 CPU 路径与 `mas_pic.md` 的 4 context 都按 4 写 |
| 最小可交付 | **2** | 2 核足以暴露/验证全部一致性与原子机制；4 核只是把端口与仲裁器加宽 |
| hart id 宽度 | `HART_ID_W`（已存在，默认 4） | `params_pkg:116`；集成手册 `pad_core(x)_hartid[7:0]` |
| 全局 hart 号 | `cluster_index × N_HART + h` | 多 cluster 时 `mhartid` 不得重复（手册 §2.4） |

### D-CL-2 `mhartid` / `misa`

| 项 | 决策 |
|---|---|
| 来源 | 新增核输入 `i_hart_id[HART_ID_W-1:0]`（P1），由 cluster 从 `pad_core(x)_hartid` 直接给，**不做隐含推导** |
| `mhartid` 读值 | `{60'd0, i_hart_id}`，零扩展 |
| 写 / 非 M 访问 | 保持现状：写非法（`f_csr_ro`）、非 M 非法（`f_csr_min_prv`）。手册 §CSR 表明确"非机器模式访问和机器模式写操作都会导致非法指令" |
| `misa` | **不变**（`H/V/X` 位不动，与一致性无关）。多 hart 不改变单核 ISA；`misa` 是每核相同的常量 |
| `msmpr`(0x7F3) | **新增**（P2）：只实现 bit0=SMPEN，其余读 0、写忽略；复位 0（手册默认 0）。语义：SMPEN=0 时本核**不响应**监听请求（cluster 也 MUST NOT 向它发监听）；软件在开 D-Cache/MMU 之前置 1 |
| `CSR_MHARTID` 的 SS/ISS 双口径 | RTL 与 ISS 都改成"从 hart id 输入取"，避免多 hart 用例里模型与 RTL 分叉（`m4_mhartid` 的 7 个观测点沿用） |

### D-CL-3 启动

| 项 | 决策 | 理由 |
|---|---|---|
| boot hart | **hart 0**（`mhartid==0`） | 与厂商 `crt0`/`max_power_*` 的 `beqz x28, CPU0` 分派一致 |
| 复位向量 | 每 hart 各自的 `boot_pc_i`（**已存在**，R0 无需改动） | 手册 `mrvbr` 各核私有 |
| 非 boot hart 的启动 | **两段式**：复位释放后停在 `boot-wait`（`wfi` 或 `j .`），由 boot hart 通过 CLINT 的 `MSIP[h]` 唤醒；唤醒后从各自的 `boot_pc_i` 取指 | 避免"所有核抢同一段初始化代码"；与手册 §14.7.1 的"每核独立 `rst_b`"可共存（SoC 也可以直接延迟放开 `rst_b[h]`） |
| 启动地址图 | boot hart 的 `boot_pc` = 固件入口；其它 hart 的 `boot_pc` = 同一入口（靠 `mhartid` 分派）**或**各自的 secondary 入口 | 固件两种模型都支持；建议**同一入口 + `mhartid` 分派**（厂商用例就是这么写的） |
| 启动期间的一致性 | boot hart 写 secondary 入口/页表/栈指针后，用 `fence` + `MSIP` 唤醒；secondary 醒来第一条 `fence` | 见 §3 D-CL-4 S0/S1 的可见性条件 |
| `misa`/`CSR` 差异 | 不允许 | 每核 CSR 复位值必须相同（除 `mhartid`/`mrvbr`），否则 `mstatus`/`misa` 对拍会分叉 |

### D-CL-4 一致性方案（含"为什么 L2 单点不成立"的论证）

先把**判定条件**写死（本文件的验收口径）：

> **@spec-invariant COH-1**：设 hart A 在时刻 t 对地址 X 执行一次 store 并使其**对体系结构可见**；
> hart B 在 t 之后（按程序序与 fence 定序）对 X 执行 load，则 B MUST 读到 A 的写入值，或读到
> **更晚**的写入值。不存在"B 永远读到旧值"。

> **@spec-invariant COH-2**：同一 8 B 粒度上的并发 AMO/LR-SC 必须被**串行化**（存在一个全序），
> 且每个 AMO 的读相位 MUST 看到上一个 AMO 的写相位（无丢失更新）。

三条候选：

| 档 | 名称 | 共享数据落点 | 一致性点 | RTL 改动 | 覆盖 |
|---|---|---|---|---|---|
| **S0** | NC-only 共享 | PMA `c=0` 的窗口（`sysmap` seg4 `0x0-0xFFFF`，或新增共享窗） | **存储器**（L2 NC 旁路，no allocate） | **0** | COH-1 成立；COH-2 **不成立** |
| **S1** | 写后失效 + 存储器唯一一致性点 | cacheable 共享窗 | 存储器（每次共享 store 后把其它核的 L1D/L2 副本失效/写回） | P3（L1D 失效口）+ P4（L2 CIU/CMO 引出）+ P5（共享 store 事件）+ cluster 序列器 | COH-1 成立；COH-2 需 A1 |
| **S2** | 共享 L2 + MESI + 目录 | cluster L2（核内 L2 外移或旁路） | L2（+ 2 路 snoop buffer + 数据旁路 + DVM） | 层次重构（P7）+ P3 + cluster CIU | COH-1/COH-2 全成立（手册形态） |

**论证 1：为什么「L2 单点一致」在 cacheable 路径上不成立**

若要让 L2 做唯一一致性点，必须满足"任何时刻共享行的最新值在 L2"。而 as-built 是两级写回：

1. core A store 命中自己的 L1D → **只有 L1D 脏**，连 A 的 L2 都还是旧的；
2. core B 读同一行 → 命中自己的 L1D/L2，或 miss 到存储器（旧值）。

要让 (1) 不成立，共享页的写必须**写穿 L1D**（并且 L1D 不能保留该行的独占状态）；本仓
`openpif_l1d` 的写口是"命中即写脏"（`dirty` 位 + 逐出写回，`l1d.sv:1-24` 职责 3），改写穿
等于重做 L1D 的写路径。实测（§5.3 T2b）与这条分析一致：A 写 `0x8001_0200` 之后，
DRAM 仍是 0，B 两读都是 0。

**论证 2：为什么 S0（NC-only）是可证正确的，以及它的边界**

S0 把共享数据放在 `c=0` 的窗口（`sysmap` 的 `ATTR_NC = 9'b000_110_100`：`c=0`、`so=0`、
`shareable=1`、`idempotent=1`）。此时：

- LSU 的判定 `cand.nc = issue_unc_i | ~tlb_attr[5]`（`lsu.sv:1211`）⇒ 请求**不进 L1D**；
- L2 的 NC 引擎（`openpif_l2_nc`）**不分配行**（`l2_bus.md` §9.6 的旁路），⇒ 请求**不进 L2**；
- ⇒ 每次 load/store 都直达存储器 ⇒ **存储器就是唯一一致性点**，COH-1 自动成立；
- `idempotent=1` 保证可以安全地重复读；`so=0` 表示弱序，跨 hart 的定序必须靠 `fence`
  （与手册 §6.1.2 的 Weak Memory Ordering 一致）。

边界（必须写进软件 ABI/文档）：

| 不覆盖 | 原因 | 归属 |
|---|---|---|
| 性能 | 每次共享访问都走总线，无 cache 收益 | S1/S2 |
| 原子性（COH-2） | NC 路径的 AMO 是"读 + 算 + 写"两笔事务，没有锁；LR/SC 在 NC 页恒失败（§5.3 T5） | A1/S2 |
| 共享数据落在 cacheable 页 | 各核私有缓存 ⇒ COH-1 破 | 软件规则（见下） |
| `dma`/DCP 与核的一致性 | 无 DCP | S2 |

**软件规则（S0 的唯一约束，MUST 进 ABI）**：
> 可被多个 hart 同时访问的普通数据 MUST 落在 PMA `c=0` 的共享窗口；
> `shareable=1 && c=1` 的页在本实现下**不保证一致**（与手册 §7.3.2 的第一句相反，登记为偏差 D-CL-02）。

**论证 3：S1 的最小改动与代价**

S1 的做法沿用本仓已有的一致思路（旧 `openpif_cluster` 的 C2-1「写后失效，失效方不回数据」，
见附录 A §4.5，当年实测 litmus 从 16 万拍降到 1722~2728 拍）。对 OPENPIF 需要：

1. **核要能报告"我刚做完一次共享 store"**：`l1d` 的写口（`st_done_o`）已在，但共享属性要
   从 PMA 带下来（`shareable` 位已有）；把该事件引到核边界（P5）。
2. **其它核的 L1D 要能被失效**：`l1d` 目前只有 `clean_all_req_i`（整表写回）与 PTW probe 口，
   **没有**按 PA 的 invalidate/snoop 口（P3，模型：`clean_all` 的 FSM + 位图）。
3. **其它核的 L2 要能按 PA 写回/失效**：`l2_top` 的 CIU 口（`SNOOP_FILL`/`SELF_CMO`）与
   CMO 引擎（`CMO_ADDR`）都已存在，只是核内被接 0（§2.3）⇒ 引出即可（P4）。
4. **序列器**：cluster 里的一个小 FSM，逐 hart 串行（单飞）：发起核的 store 完成 → 对每个
   `SMPEN=1` 的非发起核：L2 `CLNINV(PA)` → L1D `invalidate(PA)` → 等 ack → 释放发起核。
   必须先"写回"再"失效"，否则会出现"存储器仍是旧值而别人的副本已失效"的窗口
   （附录 A §4.5.1 在旧设计上踩过这个坑）。

代价 [INFERENCE]：P3 约 +120 行/改 3 处状态机、P4 约 +40 行连线、P5 约 +20 行、序列器约
250 行；每笔共享 store 的延迟 ≈ `1 + 2(N-1)` 次行操作。

### D-CL-5 原子（LR/SC 与 AMO 的跨 hart 语义）

| 档 | 内容 | 覆盖 |
|---|---|---|
| **A0**（现状） | 单核、可缓存页的 LR/SC 与 AMO 可用（实测 T6 成功）；NC 页 LR/SC 恒失败（T5）；跨核无任何保证（T3b/T3c） | 单 hart 用例 |
| **A1** | (i) cluster 侧**独占监视器**：对 `EXCL_GRANULE=8 B` 的 granule 做锁/标签，记录"哪个 hart 持有"；(ii) 核侧 NC AMO/LR/SC 发出**锁定事务**（打开 `ARLOCK/AWLOCK`，见 P5）；(iii) 跨核 store 清别人的保留位（P6，`i_rsv_clr_ext` → `amo.resv_clear_i`）；(iv) 本地保留位寿命缺陷要修（§9 I-168-a） | COH-2（cacheable 共享页 + NC 共享页） |
| **A2** | S2 的目录 + 全局监测器（手册 §7.3.3 的两级监测器） | 手册形态 |

**LR/SC 语义表（本设计口径，与 `memory.md` §8 一致，多 hart 部分为新加）**

| 事件 | 动作 |
|---|---|
| `LR.d/w`（cacheable） | 置本地监测器：`{granule=PA[PA_W-1:3], 字节集合, seq}`；同时向 cluster 登记全局监测器（A1） |
| `LR`（NC/IO） | 同上 + **必须**走锁定读（A1）；as-built 下 SC 恒失败（实测 T5） |
| `SC` | 本地通过 **且** 全局通过（A1）→ 写、`rd=0`；否则不写、`rd=1`（不是异常） |
| 本核更年轻的同 granule store | 清本地保留位（已有年龄门，`amo.sv:104-110`） |
| **其它 hart 对同 granule 的 store** | cluster 广播 `rsv_clr`（P6）→ 清本地保留位（**as-built 缺失**） |
| trap / xret / `sfence.vma` / 写 `satp` / `fence.i` | 清（已有） |
| 分支误预测 / 普通 `fence` / 异址 store | **不清**（实测 T8/T9/T17 证实） |
| 保留位寿命 | 手册口径=直到清除事件；**as-built 只有十余拍**（实测 T20：8 次整数环可、16 次不可）→ 必须修（§9 I-168-a） |

**AMO**：RISC-V 的 AMO 没有 "条件写" 语义，必须在**存储器侧**原子完成。AXI4 没有原子操作，
所以只有两条实现路径：

- **路径 1（推荐，A1）**：核把 AMO 拆成 `ARLOCK` 读 + 计算 + `AWLOCK` 写，**cluster 的独占
  监视器在两次事务之间锁住该 granule**（AXI4 exclusive 的语义），其它 hart 对同 granule 的
  访问在监视器处排队。手册 §7.3.3 对 NC 页的要求正是"用户在 Slave 端集成 exclusive monitor"。
- **路径 2（S2）**：共享 L2 里做 AMO（`ReadUnique` + 本地 RMW），cluster 只需 MESI。

实测证据（§5.3）：cacheable 页上两核各 64 次 `amoadd.d` → 各自读 0、DRAM 仍 0（丢失更新）；
NC 页上两核并发 64 次 → 终值 **1**（应为 128）。即**当前 AMO 的跨 hart 原子性为 0**。

### D-CL-6 中断路由

| 项 | 决策 | 依据 |
|---|---|---|
| PLIC | 每 hart 一个 **M context**（`MEIP`）与一个 **S context**（`SEIP`）；源 → context 的使能/优先级/阈值/claim 全在 PLIC；cluster 只把 `MEIP[h]/SEIP[h]` 接进该 hart 的 `irq_src_i[11]/[9]` | 手册 §2.4/§10；`system.md` §6 |
| CLINT | **1 个全局 64 bit `mtime`** + **每 hart 一个 `mtimecmp[h]`** → `MTIP[h]`；**每 hart 一个 `MSIP[h]`** → 软件中断；`SSIP[h]` 可由 CLINT 或核内 `mip` 写 | 手册 §2.4、§7.3（p52） |
| 核内 `stimecmp` | 保留（S 态计时器中断不经 CLINT） | `system.md` §6 |
| 地址 | CLINT `0x0200_0000`（`sysmap` seg2 已是 ATTR_IO，64 KB）；PLIC `0x0C00_0000`（seg3，4 MB） | `rtl/mmu/openpif_sysmap.sv:113-118` |
| 电平/边沿 | PLIC 源可配电平/脉冲（`mas_pic.md`）；`mtimecmp`/`MSIP` 是电平 | 手册 §2.4 |
| 同步 | **同域不加 2FF**；只有 PIC 属另一时钟域时才在集成层加 | 与旧文 §2 同一判断（附录 A） |
| 唤醒 | `MSIP` 写必须能唤醒 `wfi`（核内 `mip & mie` 待决即醒，`system.md` §6） | 启动流程依赖 |
| 广播 | `sfence.vma`/`fence.i`/`sync` 的跨核广播（DVM）——S2 再说；S0/S1 靠软件（boot hart 唤醒后各自 `fence`） | 手册 §2.3.1 |

### D-CL-7 总线与端口汇聚

```text
hart0.m_* ─┐
hart1.m_* ─┤  openpif_cluster_xbar（N→1 ACE-lite/AXI4 + 独占监视 + 地址译码）
hart2.m_* ─┤      ├── 共享存储器（AXI4 从端，S0/S1 的唯一一致性点）
hart3.m_* ─┘      ├── CLINT（0x0200_0000，IO/NC）
                  ├── PLIC （0x0C00_0000，IO/NC）
                  └── （S2）cluster L2 / DCP
```

| 契约 | 内容 |
|---|---|
| X-1 | 每 hart 一个主口；xbar 对每个主口独立仲裁，**同一笔事务全程独占**（与附录 A 的 A-1 同理由：不能中途换 hart） |
| X-2 | 公平：环形轮转；无饥饿；授权不可抢占、无超时（死锁由 TB 看门狗判） |
| X-3 | **独占监视器**：`EXCL_GRANULE=8 B`（可配 8/16/64），按 `{PA[..:3], ID}` 记账；`ARLOCK` 读 → 置锁；`AWLOCK` 写 → 校验并释放；他 master 对同 granule 的写 → 清锁；超时（可配）释放 |
| X-4 | 地址译码：CLINT/PLIC 段走 **弱序单拍**通道，不进任何缓存；其余按 `sysmap` 属性直通存储器 |
| X-5 | 顺序：同一个 hart 的 NC 事务已经由核内 `nc_gate` 串行（1 笔在途）；xbar **不得**跨 hart 重排同一 granule 的写（S1 由序列器保证，S2 由 MESI 保证） |
| X-6 | ID：主口 `BUS_ID_W=4`；xbar 回 `RID/BID` 必须原样回显（核按 ID 配对） |
| X-7 | 不支持 DCP/LLP/SBA（S2 再做）；`AxCACHE/AxDOMAIN/AxSNOOP` 透传不解释 |

### D-CL-8 复位、时钟与低功耗

| 项 | 决策 | 依据 |
|---|---|---|
| 时钟 | **单域** `clk`（CPU）；SYS 域由核内 `bus_cdc` 桥接，cluster 不引入新域 | `l2_bus.md` §9.4 |
| cluster 复位 | `rst_n` 复位 xbar/CLINT/PLIC | 手册 §14.7.1 |
| 每 hart 复位 | `core_rst_n[h] = rst_n & pad_core_rst_b[h] & ~dm_hartreset[h]`；**boot hart 先释放**（或在 boot hart 拉起 CLINT 之后再放其它核） | 手册 §14.7.1（`mrmr` 已删除，靠 `pad_core(x)_rst_b` 独立控制） |
| `MSMPR` 与复位 | 下电前置 `SMPEN=0`；上电后软件置 1。cluster MUST 在 `SMPEN=0` 时**不发**监听给该核 | 手册 §14.7.1 |
| 时钟门控 | 沿用核内 `clk_en_o[3:0]` + `core_sleep_o`；cluster 不加门控 | `system.md` §10 |
| 复位期间的总线 | 每 hart 的 `m_*valid` 在复位期间必须为 0（核已保证）；xbar 对来自复位中 hart 的 `valid` 不授权 | 结构性 |

### D-CL-9 参数化清单

| 参数 | 默认 | 说明 |
|---|---|---|
| `N_HART` | 4 | 1/2/4 |
| `HART_ID_W` | 4 | 已存在（`params_pkg:116`） |
| `BOOT_PC[h]` | 引脚 `rvba[h]` | 已存在（`boot_pc_i`） |
| `BOOT_HART` | 0 | 启动 hart |
| `SHARE_WIN_BASE/SIZE` | `0x0000_0000`/64 KB（复用 `sysmap` seg4 的 NC 窗）或新增段 | S0 的共享窗 |
| `EXCL_GRANULE` | 8 B | LR/SC 与独占监视的粒度（与 `amo.sv` 的 `pa[PA_W-1:3]` 对齐） |
| `EXCL_ENTRIES` | 16 | 独占监视器表项 |
| `N_PLIC_SRC` | 1023 | 手册上限 |
| `N_PLIC_CTX` | `N_HART×2` | 每 hart 的 M/S context |
| `CLINT_BASE` | `0x0200_0000` | `sysmap` seg2 |
| `PLIC_BASE` | `0x0C00_0000` | `sysmap` seg3 |
| `SMPEN_EN` | 1 | `msmpr.SMPEN` 功能开关（=0 时行为与单核逐拍一致） |
| `COH_MODE` | 0 | 0=S0，1=S1，2=S2（elaboration 期选择，便于逐档回归） |
| `AXI_ID_W` | `BUS_ID_W`=4 | 沿用 |

---

## 4 patch 草案（主核 RTL 冻结 ⇒ 只出草案，不改文件）

> 每条给出**插入点**（文件:行，均按 2026-11-24 的 `HEAD`）、**行为**、**验证判据**。
> 全部改动 MUST 在 `SMPEN_EN=0` 或 `COH_MODE=0` 时对单核**逐拍不变**（这是验收硬条件）。

### P1 hart 身份（`mhartid`）

| 位置 | 改动 |
|---|---|
| `rtl/core/openpif_core_top.sv:121` 之后 | 新增端口 `input logic [HART_ID_W-1:0] i_hart_id,`（放在 `boot_pc_i` 之后，同属"静态 strap"组） |
| `rtl/core/openpif_core_top.sv:3167` 的 `u_csr` 例化 | 新增 `.i_hart_id (i_hart_id),` |
| `rtl/csr/openpif_csr.sv` 端口表（`output ... o_mcor_pulse` 附近，:148） | 新增 `input logic [HART_ID_W-1:0] i_hart_id,` |
| `rtl/csr/openpif_csr.sv:463` | `CSR_MARCHID, CSR_MIMPID, CSR_MCONFIGPTR: rdata_c = 64'd0;` 拆开，`CSR_MHARTID: rdata_c = {{(64-HART_ID_W){1'b0}}, i_hart_id}` |

验证：`m4_mhartid` 用例扩到 2/4 核，逐核读 `mhartid` = 自己的 id；写/非 M 读仍非法；
ISS 同口径。工作量 [INFERENCE]：0.5 人日（含 ISS 与用例）。

### P2 `msmpr.SMPEN`（0x7F3）

| 位置 | 改动 |
|---|---|
| `rtl/csr/pkg/openpif_csr_pkg.sv`（CSR 常量区，:70-90 附近） | 新增 `CSR_MSMPR = 12'h7F3` |
| `rtl/csr/openpif_csr.sv:215/245`（`f_csr_hit` 两张表） | 加入 `CSR_MSMPR`；写掩码只留 bit0 |
| `rtl/csr/openpif_csr.sv`（`mstatus_q` 等存储声明处，:160-170） | 新增 `msmpr_q`（复位 0） |
| `rtl/csr/openpif_csr.sv`（输出端口区，:148 附近） | 新增 `output logic o_smpen,` |
| `rtl/core/openpif_core_top.sv:186` 之后 | 新增 `output logic o_smpen,`（cluster 用它决定是否发监听） |

验证：读 `msmpr` = 0/1、写 bit0 生效、其余位读 0；`SMPEN=0` 时 cluster 不发监听（TB 断言）。

### P3 L1D 按 PA 失效/监听口

| 位置 | 改动 |
|---|---|
| `rtl/lsu/openpif_l1d.sv:111-116`（`clean_all_*` 端口旁） | 新增 `snoop_req_valid_i/snoop_req_pa_i/snoop_req_cmd_i[1:0]`、`snoop_rsp_valid_o/snoop_rsp_dirty_o`；`cmd`：`INVAL`/`CLEAN`/`CLEAN_INVAL`/`READ_LINE` |
| `rtl/lsu/openpif_l1d.sv` 的 clean FSM（`:1170-1220`） | 复用该 FSM 的"按组/按路挑行 + 写回"骨架，把"全表扫描"换成"按 PA 命中比较"；`READ_LINE` 走 C 级整字读（`:693` 的 store RMW 读路径） |
| `rtl/lsu/openpif_lsu.sv`（`clean_all` 转发处） | 转发 snoop 口；与核心访问冲突时**核心优先**（与 probe 口同口径，`memory.md` §5.1） |

验证：TB 先 store 一行（脏），再从口发 `INVAL` → 再读该行必须 miss 且存储器仍是旧值
（INVAL 丢脏，`CLEAN_INVAL` 才写回）；`READ_LINE` 返回行内最新数据（含脏数据）。
工作量 [INFERENCE]：3~4 人日（含 L1D 内部冲突/位图维护）。

### P4 引出 L2 的 CIU/CMO 口

| 位置 | 改动 |
|---|---|
| `rtl/core/openpif_core_top.sv:2494-2502` | 把 `ciu_*` 从接 0 改成接新端口 `i_ciu_*`/`o_ciu_*`（名字沿用 `l2_top`） |
| `rtl/core/openpif_core_top.sv:3475`（`lsu_cmo_req = 1'b0`） | 改为接新端口 `i_l2_cmo_req/addr/op`（cluster 侧按 PA 注入 `CMO_ADDR`） |
| `rtl/core/openpif_core_top.sv` 端口表 | 新增两组端口 + `o_l2_busy`（序列器要用它判"L2 静默"） |

验证：单核无外部请求时行为逐拍不变（`ciu_req_valid=0`、`cmo=0`）；TB 用 CIU 口发
`SNOOP_FILL` 读回 L2 行状态与数据；用 CMO 口按 PA 让 L2 写回一行 → 存储器出现新值。
工作量 [INFERENCE]：1 人日（连线 + 断言）。

### P5 NC 侧 AMO/LR/SC 的锁定事务

| 位置 | 改动 |
|---|---|
| `rtl/lsu/openpif_lsu.sv` 的 nc 通路（`:534` `nc_req_v/nc_busy` 一组；`:1207-1213` 的 `cand`） | `cand.amo_nc = cand.nc && (uop.amo_op != AMO_NONE)`：AMO 拆 `NC_LD`（带 `lock=1`）→ `rmw`（复用 `openpif_amo` 的 `rmw_*`）→ `NC_ST`（`lock=1`）；SC 用 `NC_ST`（`lock=1`）+ 全局监测器结果 |
| `rtl/lsu/openpif_lsu.sv:230-231`（`l2_nc_wdata/wstrb_o` 旁） | 新增 `l2_nc_lock_o`（1 bit）透传到 L2 NC 引擎 |
| `rtl/l2/openpif_l2_nc.sv` | 新增 `lock` 透传，`openpif_bus_axi_master` 的 `arlock/awlock` 改成端口（现在 `:154/:167` 恒 0） |

验证：NC 页 `amoadd.d` 的 `rd` = 旧值、存储器 = 旧值+1；两核并发 64×2 次 → 终值 128（§5.3 T3c 的判据）。
工作量 [INFERENCE]：4~6 人日（含 nc 通路的顺序/重发与 SC 失败路径）。

### P6 跨 hart 清保留位

| 位置 | 改动 |
|---|---|
| `rtl/core/openpif_core_top.sv:186` 之后 | 新增 `input logic i_rsv_clr_ext,` |
| `rtl/lsu/openpif_lsu.sv`（`resv_clear_i` 的驱动处） | `resv_clear = ... | i_rsv_clr_ext` |
| `rtl/lsu/openpif_amo.sv:52` | 不改（复用现成的 `resv_clear_i`） |

验证：hart0 在 X 上 `lr.d`；hart1 对 X 执行 `store`；且 hart0 **在 LR 之后不执行任何本地 store**
（否则本地 store 也会清）→ hart0 的 `sc.d` 必须失败。这正是 §5.3 T15 的激励（当前结果是
"SC 失败"，但**归因于保留位寿命**，不是跨核检测；P6 落地后要能在"寿命修复后"重现同一判据）。

### P7（S2）共享 L2 / MESI

把 `l2_top` 从核内移出（或让核以 `bypass` 模式直连 cluster L2）+ cluster CIU（2 路 snoop
buffer + 数据旁路 + DVM 广播 + 目录）。这是**结构性**改动，接口清单：
`l2_l1d_*`/`l2_l1i_*`（核边界）、`ciu_probe_*`（L1D）、`ciu_l2_*`（L2 目录）、`dvm_*`。
工作量 [INFERENCE]：15~25 人日（含 4 核 litmus 与性能回归）。

### P8（配套）修本地保留位寿命缺陷

见 §9 `I-168-a`。候选根因：`resv_clear_i` 被某个周期性 `flush` 源驱动（`amo.sv:52` 的注释
列了 flush/trap/sfence/satp，但实测 `fence`/分支/trap 都不会清——`mcause=0`），或者保留位
只在 LR 所在 LQ 项存活期间有效。**必须先定位**（见 §9 的排查建议），否则 A1 的 LR/SC 方案
在真实锁代码里不可用。

---

## 5 可行性验证（本单实测，VERIFIED）

### 5.1 方案：两颗真核 + 一份共享存储，不改核 RTL

| 文件 | 作用 |
|---|---|
| `verification/tb/integration/cluster/tb_cluster_2hart.sv` | 顶层：2 × `openpif_core_top`，各自 `boot_pc_i`（`0x8000_0000` / `0x8000_2000`），共享存储，退休 trace，结果汇总 |
| `verification/tb/integration/cluster/cluster_axi_ram.sv` | 共享存储模型：**2 个 AXI4 从端 → 同一份字节阵列**（16 MB DRAM @ `0x8000_0000` + 64 KB NC 低区 @ `0x0`），`tohost` 魔法窗，TB 回读口 |
| `verification/tb/integration/cluster/dual_core.S` | 微基准：两个入口，T1…T20 观测槽全落在 **NC 窗口**（TB 能直接回读） |
| `verification/tb/integration/cluster/link.ld` | 两入口地址图 |
| `verification/tb/integration/cluster/run.sh` | 汇编 → `elf2hex` → Verilator 构建 → 跑（增量；产物在 `logs/cluster_2hart/`） |

为什么用 NC 窗口做观测槽：DRAM 是可缓存写回（§2.2），核把结果写进 L1D 就**永远到不了**
存储器，TB 看不到；NC 窗口（`sysmap` seg4，`c=0`）直达存储器，正好既是"共享通路"又是"观测面"。

运行：

```bash
bash verification/tb/integration/cluster/run.sh            # ≈50 s（Verilator 5.054，--binary --timing）
  # 产物: logs/cluster_2hart/{sim.log, dual_core.dis, cluster_hart{0,1}.trace}
```

实测规模：**T1–T20 全跑约 4.7k 拍**（只跑到 T7 时约 1.7k 拍），Verilator 墙钟 <1 s。

### 5.2 微基准与观测槽

| 编号 | 激励 | 观测槽 | 判据 |
|---|---|---|---|
| T1 | 两核各写不同 NC 地址 | `nc[0x100]`/`nc[0x108]` | 各自可见（无竞争） |
| T2a | hart0 写 `nc[0x200]=0xA5`；hart1 轮询后回写 `0x210` | `0x200/0x210/0x208` | 消费者读到 `0xA5` |
| T2b | hart1 先把 `0x8001_0200` 读进自己的 L1D → hart0 写 `0x5A` → hart1 再读 | `0x310/0x308/0x320` + `DRAM[0x8001_0200]` | hart1 两次都是 0；hart0 自读 `0x5A`；DRAM 仍 0 |
| T3a | 两核先后（不重叠）对 `nc[0x400]` 各一次 `amoadd.d 1` | `0x400`、两核 rd | 终值 2（NC 的 RMW 自身可用） |
| T3b | 两核各一次 `amoadd.d 1` 到 `0x8001_0400`（可缓存） | 两核 rd + DRAM | rd 都是 0；DRAM 仍 0（丢失更新） |
| T3c | 屏障同起跑，两核各 **64** 次 `amoadd.d 1` 到 `nc[0x600]` | `0x600` | 原子 ⇒ 128 |
| T4 | hart0 `lr.d` 于 `nc[0x500]`；hart1 写 `0x77`；hart0 `sc.d` | `0x520` | 0=成功（ISA 违例）/1=失败 |
| T5/T6 | 同核紧邻 `lr.d;sc.d`，分别 NC / cacheable | `0x708/0x710` | 基线：NC=1（不支持）、cacheable=0（支持） |
| T7 | 可缓存行 `lr.d` → 他核写同址 → `sc.d` | `0x730` | 1=失败（正确） |
| T8/T9/T17 | `LR` 与 `SC` 之间插入 `fence` / 异址 NC store / 异址 store+3 次 NC 访问 | `0x738/0x748/0x7e8` | 0=不清保留位 |
| T10/T11 | `LR` 与 `SC` 之间：他核只回执 / 他核写另一行 | `0x760/0x778` | 期望 0（只有同 granule 才该清） |
| T12/T13/T14 | 中间插 4 次 NC load / 短分支环 / 同行 load | `0x780/0x788/0x790` | 0=不清 |
| T15 | **LR 之前**发请求，LR 之后只有 load（无本地 store），他核写同址 → `sc.d` | `0x7b0` | 1=看得到他核写（有全局监测器） |
| T18/T19/T20 | LR 之后插 300 次整数环 / 60 次 NC load 环 / 8·16·32·200 次整数环 | `0x7f0/0x7f8/0x810-0x828` | 0=保留位仍在 |

### 5.3 实测结果（`logs/cluster_2hart/sim.log`，一次跑出）

| 检查 | 结果 | 结论 |
|---|---|---|
| T1 | `nc[0x100]=0x11`、`nc[0x108]=0x22` | ✅ 共享存储通路可用（2 核同时工作） |
| T2a | `nc[0x210]=0xA5`、flag=1 | ✅ **NC 路径的跨核可见性成立**（S0 的前提） |
| T2b | hart1 两读都是 0；hart0 自读 `0x5A`；`DRAM[0x8001_0200]=0` | ✅ **cacheable 路径跨核不可见，且脏数据连存储器都到不了** ⇒ 私有 L1D+L2 的写回形态被坐实 |
| T3a | `0x400=2`，rd = 1/0 | ✅ NC 页 AMO 的 RMW 自身可用（**修正** `memory.md` §8 as-built 注记里"NC AMO 只写操作数"的说法） |
| T3b | 两核 rd=0，`DRAM[0x8001_0400]=0` | ❌ **可缓存页的跨核 AMO 丢失更新**（两份私有副本各加 1） |
| T3c | `0x600=1`（应为 128） | ❌ **NC 页的并发 AMO 丢失 127 次更新**：RMW 是两笔无锁事务 |
| T4 | SC=1（失败） | ⚠️ 表面符合 ISA，但 **T10 的对照证明不是因为他核写**：他核完全不写时 SC 也失败 |
| T5 | NC 页紧邻 `lr.d;sc.d` → SC=1 | ❌ **NC 页的 LR/SC 恒失败** ⇒ NC 锁不可用（手册要求全局监测器，本仓没有） |
| T6 | cacheable 紧邻 `lr.d;sc.d` → SC=0 | ✅ 本地监测器在可缓存页上可用（单核语义 OK） |
| T7 | 他核写同址后 SC → 1（失败） | ⚠️ 与 T10 对照 ⇒ 不能归因于"跨核检测"（见 T15/T18） |
| T8/T9/T12/T13/T14/T17 | 全 0 | ✅ `fence`、异址 store（含已落地）、NC load、分支、同行 load 都**不清**保留位（与 `memory.md` §8 一致） |
| T10/T11 | 均 1（失败） | ❌ 说明"失败"来自**时间/其它机制**，不是他核写：他核只回执、甚至写别的行也失败 |
| T15 | 1（失败） | ⚠️ 同上：LR 之后本核没有任何 store，仍失败 ⇒ 不是"本地 store 清位"，而是寿命（T20） |
| T18/T20 | 300 次整数环 → SC=1；**8 次可、16 次不可**；32/200 更不可 | ❌ **本地保留位寿命只有十余拍**（新发现，§9 I-168-a） |

### 5.4 结论（4 条，全部由上面实测支撑）

1. **两核 + 共享存储的骨架在现状 RTL 上完全可跑**（~1.7k 拍跑完 T1–T20，两核 `mcause=0`）。多 hart
   的门槛不在"能不能例化两个核"，而在一致性与原子。
2. **S0（NC-only 共享）可行且今天就能用**：T1/T2a 证明跨核可见性成立，零 RTL 改动。
   S0 **不能**用于共享数据结构（无原子）。
3. **cacheable 共享数据在现状下没有任何一致性**（T2b/T3b）：L1D 与 L2 都是私有写回。
   想让 cacheable 共享正确，必须走 S1（写后失效）或 S2（共享 L2 + MESI）。
4. **跨 hart 原子性现在是 0**（T3c: 128→1），且本地保留位寿命不足（T18/T20），
   两个缺陷叠加使"LR/SC 锁"和"AMO 计数器"在多 hart 下都不可用；A1 是唯一低成本出路，
   但**必须先修保留位寿命**（P8）。

---

## 6 分阶段路线与工作量

依赖关系：R0 → R1 → {R2, R3} → R4。R2 与 R3 可以并行（都依赖 R0/R1，互不改同一批文件）。

| 阶段 | 内容 | 交付物 | 验收点（可执行） | 估算 [INFERENCE] |
|---|---|---|---|---|
| **R0** 骨架与身份 | P1（`mhartid`）+ cluster xbar（`rtl/cluster/openpif_cluster_top.sv` + `_xbar.sv`）+ 2 hart TB 落地为回归 | `rtl/cluster/**`、`verification/tb/integration/cluster/**`、`m4_mhartid` 扩到多核 | §5.3 的 T1/T2a 在本仓回归里稳定 PASS；每核 `mhartid` 正确；单核 全量例逐拍不变 | 2~3 人日 |
| **R1** 中断与启动 | CLINT（`mtime`+`mtimecmp[h]`+`MSIP[h]`）+ PLIC 接进每 hart 的 `irq_src_i`；`msmpr`（P2）；secondary 启动流程 | `rtl/cluster/openpif_clint.sv`、PIC 接线、启动固件片段 | 每核 `MTIP/MSIP` 独立可触发；`wfi` 被 `MSIP` 唤醒；`msmpr` 读写与 SMPEN 门控；`plic_int` 类用例在 2 hart 下仍 PASS | 3~4 人日 |
| **R2** S1 一致性 | P3（L1D 失效/监听口）+ P4（L2 CIU/CMO 引出）+ P5（共享 store 事件）+ 序列器；`COH_MODE=1` | cluster 一致性序列器 | 2 核 MP/SB litmus 各 1000 次全 PASS；§5.2 T2b 变成"读到 0x5A"；单核逐拍不变；`COH_MODE=0` 可回退 | 6~9 人日 |
| **R3** A1 原子 | P5（NC AMO 锁定事务 + `ARLOCK/AWLOCK`）+ P6（跨核清保留）+ xbar 独占监视 + P8（修寿命） | cluster 独占监视器 + 核侧 lock | §5.2 T3c 终值 = 128（重复 50 次稳定）；T15 在寿命修复后仍=1（全局检测）；T5 变成 0（NC LR/SC 可用）；单核 AMO 用例全 PASS | 5~7 人日 |
| **R4** S2（手册形态） | P7：核内 L2 外移成 cluster L2 + CIU（MESI + 2 路 snoop buffer + 数据旁路 + DVM） | cluster L2/CIU | 4 核 litmus（MP/SB/IRIW 子集）全 PASS；4 核 `max_power_multicore_novec`（`CORE_NUM=4` 变体）PASS；性能不低于单核 L2 的 70% | 15~25 人日 |

合计到"4 核 + 手册形态"：**31~48 人日** [INFERENCE]；到"2 核 + S0 + 中断 + 原子"（R0+R1+R3 的 2 核子集）：**10~14 人日**。

风险与依赖（每条都在 §9 登记）：R2 的关键不确定性是"按 PA 让 L2 写回一行"是否真的不需要动
`openpif_l2` 内部（CIU/CMO 口存在但从未被外部驱动过，属于"设计上支持、实测未验证"）；
R3 的关键不确定性是 P8 的根因（若是结构性的，工作量 +2~3 人日）。

---

## 7 最小可交付子集

**目标：2 hart + `mhartid` + CLINT（`mtime`/`mtimecmp[h]`/`MSIP[h]`）+ 中断路由 + S0 共享 +
A1 原子。不含 ACE/LLP/DCP/共享 L2/DVM。**

| # | 项 | 状态 | 验收 |
|---|---|---|---|
| 1 | `N_HART=2` 的 cluster 顶层（xbar + CLINT + PIC 接线） | 新增 `rtl/cluster/**` | §5.3 T1/T2a 回归 PASS |
| 2 | 每 hart `mhartid`（P1）+ `msmpr.SMPEN`（P2） | patch | 每核读值正确；写/非 M 非法；SMPEN 门控生效 |
| 3 | 每 hart `mtimecmp`/`MSIP`（CLINT） | 新增 | 每核 MTIP/MSIP 独立；`wfi` 唤醒 |
| 4 | S0：共享窗 + 软件规则 | **零 RTL 改动**（复用 `sysmap` seg4/新增段） | T2a PASS；文档进 ABI（`COH_MODE=0`） |
| 5 | A1：独占监视 + 核侧 lock + 跨核清保留 + 寿命修复 | P5/P6/P8 | T3c=128；T5=0；T15=1 |
| 6 | 回归与单核零退化 | 全量例 | 单核 全量例逐拍不变；`COH_MODE=0`/`SMPEN_EN=0` 可完全回退 |

**明确不在最小子集**：4 核、共享 L2、MESI 目录、DCP、DVM 广播、LLP、性能调优。理由：
`max_power_multicore_novec` 在 in-tree `CORE_NUM=1` 下不需要一致性（§8），而"真正 4 核跑该用例"
需要 R4。

---

## 8 `max_power_multicore_novec` 要达到什么条件

### 8.1 先看清这个用例到底要什么（VERIFIED，读源码）

`vendor_tb/tests/cases/max_power/max_power_multicore_novec/max_power_multicore_novec.s`：

```asm
	.set	CORE_NUM                , 1       #should set CORE_NUM=4 in multicore system
...
MULTI_CORE:
	csrr    x28, mhartid
	beqz    x28, CPU0
	...            # mhartid==1/2/3 → CPU1/2/3
```

- **in-tree 的 `CORE_NUM` 就是 1**（第 10 行，注释说"多核系统应设 4"）。`BBLK_SYNC` 的展开是
  `li t,1; amoadd.d x0,t,(addr); 循环 ld 到 == core_num`（`tests/lib/stress_inst.s:351-359`），
  所以 `CORE_NUM=1` 时**屏障退化成"加 1 再读回 1"**，只有 CPU0 会跑（`mhartid==0`）。
- 用例用到的指令/CSR 在本仓都已有实现：`ldd/sdd`（th.ldd/sdd，`decode_pkg:1246-1300`）、
  `mula`（XTheadMac，`decode_pkg:1159-1175`）、`sync.is`（`build_case.sh` 映射成 `fence`）、
  `dcache.ciall`（`mcor`/CMO 路径）、`tcontrol/tdata1/tdata2`（4 个触发器）。
- 它确实会进 S 态（`csrc mstatus,0x1000` 清 MPP[1] → MPP=S，再 `mret`），并用
  `MAX_MMU_PTW_1G/4K` 自建页表（`MMU`/`smoke_bus` 两例已证明这条链路可用）。

⇒ 三条可达路径：

| 路径 | 需要什么 | 代价 | 备注 |
|---|---|---|---|
| **(a) 单 hart 跑（`CORE_NUM=1`）** | `mhartid`=0（现状已满足）+ 该用例的指令/CSR 覆盖（已齐） | **0 RTL；本单已实测通过（§8.1.1）** | 用例源码 SET 为 1，不是我们改的；判据仍是 `print` 流 + `RESULT=PASS` |
| **(b) 2 hart 但 `CORE_NUM=1`** | 多核 TB 能起来（R0），其余同 (a) | R0（2~3 人日） | 只是"证明多核平台能跑这个镜像"，并未验证一致性 |
| **(c) 4 hart + `CORE_NUM=4`（真多核）** | 完整 S1/A1 或 S2（§3/§4）；`BBLK_SYNC` 的 `amoadd.d` 在 **cacheable** 地址 `0x800a0000` 上，且要跨核可见 | R1+R2+R3（≈14~20 人日）或 R4（+15~25） | 这与 `CASES_NA` 的理由一致："多 hart 负载/一致性用例" |

#### 8.1.1 实测：单 hart 跑该用例 PASS（VERIFIED，2026-11-24）

本单在本机跑通了它（用**当前树**的 RTL 现场重建 Verilator 二进制，不是复用旧产物）：

```bash
  # 1) 编译用例（厂商 Makefile + 迁移链接，产物在 logs/ 下）
source utils/paths.sh
bash verification/tb/vendor/build_case.sh max_power_multicore_novec
  # 2) 用当前 RTL 重建 official TB 的 Verilator 二进制
FILES="$(find rtl -name '*_pkg.sv' | sort) $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort)"
verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
    --top-module tb_vendor_core -j 8 -Mdir logs/vendor_tb/build/vsim_mp -o vendor_sim \
    verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $FILES
  # 3) 跑（plusargs 与 utils/run_vendor_tb.sh 的 sim_local 完全一致）
logs/vendor_tb/build/vsim_mp/vendor_sim +case=max_power_multicore_novec \
    +hex=logs/vendor_tb/build/max_power_multicore_novec/max_power_multicore_novec.hex \
    +report=/tmp/mp/report +print=/tmp/mp/print.log +max_cycles=0x3000000 +latency=1 \
    +boot_pc=0x80000000 +hex_base=0x80000000
```

结果：

```text
RESULT max_power_multicore_novec PASS 64634
PRINT_CHARS 0  PLIC_CLAIMS 0
report: TEST PASS
```

（64634 拍，墙钟 4.1 s；判定走的是**与其余 18 例同一套** TB 协议——退休出现 `crt0` 的
`__exit` magic，不是超时放行。）

**结论与边界（必须分开记账）**：

1. `CASES_NA` 里 `max_power_multicore_novec` 的理由（"多 hart 负载/一致性用例；TB 只实例化
   1 个 hart"）**与用例源码不符**：in-tree `CORE_NUM=1`，它就是一个单 hart 的功耗/压力用例。
   建议在 VCS 上复核一次后把该条从 `CASES_NA` 移除——这**不需要任何多 hart RTL**。
2. 这**不**证明多 hart 能力：镜像里 `mhartid!=0` 的三条路径根本没执行。1-03 要求
   "保持 全量例判据不降档"，"跑通 in-tree 配置"与"具备 4 核能力"是两笔账，都要记。
3. 本机没有 VCS（`module load vcs` 不可用，VCS 在 <EDA_NODE> 上）。上面是 Verilator 2 态结果，
   按本仓惯例（`utils/run_vendor_tb.sh` 的 Verilator 分支是"秒级探针"，VCS 4 态是判据），
   **最终判据仍以 VCS 为准**；本结果把"是否可能通过"从疑问变成"很可能通过"。

### 8.2 路径 (c) 的条件清单（逐条可勾）

| # | 条件 | 现状 | 归属 |
|---|---|---|---|
| 1 | `N_HART=4`，cluster 能例化 4 个核 | ❌ 只有单核 | R0 |
| 2 | 每 hart `mhartid` = 0/1/2/3，且写/非 M 访问非法 | ❌ 恒 0 | R0/P1 |
| 3 | 每 hart 独立 `boot_pc`（同一入口，靠 `mhartid` 分派） | ✅ 已有 | — |
| 4 | 4 个 hart 同时从复位释放后不互相踩（独立栈/`CPU_MEM_INIT` 各写各的区） | 用例自身保证（`mhartid` 分派） | — |
| 5 | 每 hart `mtimecmp`/`MSIP`（CLINT），`csrr mhartid` 后按核初始化 | ❌ 无 CLINT | R1 |
| 6 | PLIC：`MEIP/SEIP` 每 hart 独立（本例不依赖中断，但 `CORE_REG_INIT` 会写 `mideleg`） | ❌ | R1 |
| 7 | **跨核可见性**：`BBLK_SYNC` 的 `0x800a0000` 是 cacheable ⇒ 需要 S1 或 S2 | ❌（T2b 实测不可见） | R2/R4 |
| 8 | **跨核原子**：`BBLK_SYNC` 的第一步是 `amoadd.d` 到该 cacheable 地址 | ❌（T3b/T3c 实测丢更新） | R3/R4 |
| 9 | `dcache.ciall`（`CPU_MEM_INIT` 末尾）在每核上可用 | ✅（核内 CMO 引擎；`cache_op` 例已 PASS） | — |
| 10 | `tcontrol/tdata*`（`DTU_CONFIG` 装 4 个触发器） | ✅（4 个 `mcontrol`） | — |
| 11 | `msmpr.SMPEN=1`（厂商 `csrsi msmpr` 序列；本例的 `CSR_CONFIG` 没写 `msmpr`，但真多核固件会写） | ❌ | R1/P2 |
| 12 | 判据：`print.log` 期望流 + `RESULT=PASS` + 与 ISS 的 `signature` MATCH | 需 runner 支持多 hart 镜像 | R0 |

---

## 9 风险、未决项与偏差登记

### 9.1 缺陷/风险（本单新发现）

| ID | 问题 | 证据 | 影响 | 处置 |
|---|---|---|---|---|
| `I-168-a` | **本地保留位寿命只有十余拍** | §5.3 T20：8 次整数环可（SC=0），16 次必失败；T8/T9/T12–T14 排除了 fence/异址 store/NC load/分支/同行 load | LR/SC 只能"紧邻"用；真实锁的 `lr;bnez;sc` 仍可用，但 `lr; <任何多拍工作>; sc` 不可用；A1 的全局监测器会被它掩盖 | 先定位：在 `amo.sv` 的 `resv_valid_q`/`resv_clear_i` 上挂 `$display`/断言（不改逻辑），跑 T18/T20 的 8 vs 16 两版，找清位源。候选：某周期性 `flush`（`flush_ctrl` 广播）或 LQ 项回收 |
| `I-168-b` | 他核写**不清**本核保留位 | §5.3 T10/T11（他核不写/写别的行也失败，说明当前的失败与跨核无关）；结构上无通路（§2.4） | 跨核 LR/SC 语义不成立 | P6 |
| `I-168-c` | NC 页 LR/SC 恒失败 | §5.3 T5 | NC 锁不可用 | A1（P5 + 全局监测器） |
| `I-168-d` | 并发 AMO 丢更新 | §5.3 T3c（128→1）、T3b | 任何共享计数器/屏障失效 | A1（P5 + xbar 独占） |
| `I-168-e` | `memory.md` §8 的 as-built 注记"NC AMO 只写操作数、不 RMW"与本单实测不符 | §5.3 T3a：NC 页两次不重叠的 AMO 终值 = 2，rd = 1/0 | 文档与实现不一致，会误导后续排期 | 建议以 T3a 为准修正该注记（不在本单文件域，交 `mas_memory.md`/`memory.md` owner） |

### 9.2 UNKNOWN

| ID | 内容 | 处置 |
|---|---|---|
| U-1 | 多 cluster 的 DVM/中断分发（手册 §2.4 的"多 cluster"） | S2 之后 |
| U-2 | DCP 的完整语义（分配策略、8 并发、`AxLOCK` 必须 0） | S2；`l2_bus.md` §9.2 已有口径 |
| U-3 | `msmpr` 的其它位（手册只说 bit0） | 读 0、写忽略 |
| U-4 | 共享 L2 的 bank/端口映射（手册 2 line/cycle、2 bank） | R4 设计时定 |
| U-5 | `stimecmp` 复位 0 ⇒ `mtime >= 0` 恒真（STIP 常 pending） | 单核用例 `mie.STIE=0` 时无害；多 hart 固件 MUST 先写 `stimecmp`。已在 §D-CL-6 记录 |

### 9.3 偏差（有意的实现选择，与手册不完全一致）

| ID | 偏差 | 理由 | 关闭条件 |
|---|---|---|---|
| D-CL-01 | **每核私有 L2**，而非手册"4 核共享 1 个 L2"（§7.1） | OPENPIF 的 as-built 层次（L2 在 `core_top` 内） | R4（P7） |
| D-CL-02 | `shareable && cacheable` 不保证一致（与手册 §7.3.2 第一句相反） | 无 MESI/CIU | R2/R4；在此之前软件 MUST 把共享数据放 NC 窗（S0 规则） |
| D-CL-03 | `misa` 不随 hart 变化；`H/V/X` 恒 0 | 与一致性无关，里程碑口径不变 | 向量交付时统一改 |
| D-CL-04 | `msmpr` 只实现 bit0 | 手册只说 bit0 | 手册更新 |

---

## 10 与既有文档的接口

| 文档 | 关系 |
|---|---|
| `spec/design/microarch/l2_bus.md` | 上游：L2 内部（CIU 口、snoop buffer、MESI 状态、NC 旁路、ACE 选型）。本文件只**引出**这些口（P4），不改其语义 |
| `spec/design/microarch/memory.md` | 上游：L1D 写策略、LR/SC 本地监测器、PMA 属性、L1D↔L2 通道。§9.1 的 I-168-e 建议回改 §8 的 as-built 注记 |
| `spec/design/microarch/system.md` | 上游：CSR/trap/PMP/WFI、`irq_src_i` 的位定义、复位向量。P1/P2 会新增两个 CSR 输入 |
| `mas_pic.md` / `mas_dm.md` | 邻居：PLIC/CLINT 与 DM 的形态。本文件只定"每 hart 的 M/S context + `mtimecmp/MSIP` 路由" |
| `mas_bus.md` | 邻居：ACE/AXI 主口的契约与 ID 空间 |
| `spec/ip/interrupt_bus.md` | 中断总线的位序与优先级（与 `irq_src_i[16:0]` 一一对应） |
| `spec/ip/memory_model.md` | 弱序模型与 `fence` 语义（S0 的软件规则依赖它） |
| 附录 A（旧 `openpif_cluster` 设计） | 历史：其中 C2-1"写后失效 + 存储器唯一一致性点"、C2-2"共享 L2 + inclusive + 目录"、C2-2e"簇级 AMO 令牌"三条思路在本文 S1/S2/A1 里被沿用；旧的 8 B 通道仲裁器不适用于 OPENPIF |

---

---

## 变更记录

| 日期 | 版本 | 变更 |
|---|---|---|
| 2026-11-13 | 0.1.0 | 旧 `openpif_cluster`（4 核 + 私有 L2 + 8 B 通道）设计，见附录 A（迁移后作废） |
| 2026-11-24 | 0.2.0 | 按 `openpif_*` 核重写（`I-168`）：手册映射、as-built 证据、一致性三档论证、LR/SC/AMO 语义、patch 草案 P1–P8、2 核可行性实测（§5）、分阶段路线与工作量、`max_power_multicore_novec` 条件清单；并实测该用例在**当前单 hart RTL** 上 PASS（`64634` 拍，Verilator，§8.1.1） |

---

## 附录 A（已废弃，2026-11-13）：旧 `openpif_cluster` 设计原文

> 以下内容是**迁移前**（`openpif_core` + `rtl/cluster/**`）的设计原文，逐字保留（含标题与编号），
> 只为不破坏既有锚点引用。它描述的对象在当前树中**不存在**，请勿据此实现。当前设计见 §1–§10。

### 附录 A 原文：OPENPIF 多 hart 集群微架构（openpif_cluster，M4-C1）

> 本文是 `rtl/cluster/**` 的微架构与验收口径：`openpif_cluster.sv`（4 hart 顶层）、
> `openpif_smp_arb.sv`（8 B 存储器通道 4 路轮转仲裁 + PIC 窗口译码），以及为多 hart
> 引入的 core 侧最小改动（`i_hart_id` / `mhartid`）。
>
> **范围声明（先读这一段）**：C1 是**路径 A / 最小可过 M4** 的交付物
> （`../plan/m4_plan.md` §6.1）。它**不**实现手册要求的多核一致性
> （R3S1 PDF p88「4 核共享一个 L2，多核一致性由硬件维护」、p91 MESI）。
> C1 的一致性口径是「**仅 non-shareable 页 + 软件维护**」，共享数据 MUST 落在
> PMA 的 NC 窗口（`openpif_pma_nc()`）。硬件一致性（共享 L2 + MESI + snoop + DVM +
> 全局监视器）是 **C2**，接口预留见 §7。
>
> 术语：`@spec-ref` 指向既定规格/手册原文；【设计选择】标注手册未写死、由本文冻结的
> 实现取值（编号见 §9）；**UNKNOWN** 标注手册无定义且本阶段不实现（编号见 §8）。

| 我需要 | 章节 |
|---|---|
| 层次与拓扑 | §1 |
| 时钟/复位策略 | §2 |
| 端口表（含与手册端口的对账） | §3 |
| 8 B 仲裁器的协议、公平性、PIC 窗口译码 | §4 |
| 多 hart TB / harness 契约 | §5 |
| 验收判据与命令 | §6 |
| 预留给 C2 的 snoop / ACE 接口 | §7 |
| UNKNOWN、未实现、偏差登记 | §8 |
| 实现取舍（【设计选择】） | §9 |
| 与既有文档的接口 | §10 |

---

## 1 层次与拓扑

```text
openpif_cluster                                   (rtl/cluster/openpif_cluster.sv)
├── g_hart[0..N_HART-1] : openpif_core            (每核私有：IFU/IDU/IU/FPU/VU/LSU/
│                                                        MMU/L1I/L1D/CIU/L2/BUSIF/AXI8 桥)
├── u_arb   : openpif_smp_arb                     (N 路 8 B 通道轮转仲裁 + PIC 窗口译码)
├── u_pic   : openpif_pic_top(N_HART, N_SRC)      (PLIC + CLINT + APB 从口 + 6×N_HART 中断)
└── g_dm(DBG_EN) : openpif_dm(HART_NUM=N_HART)    (cluster 级一份 DM，per-hart hook)
```

**每核一条自包含的存储通路**（`m4_plan.md` §0 结论 4 / §2.1 VERIFIED）：

```text
openpif_core:
  L1I/L1D ── CIU ── L2(256KB/16way/2bank) ── BUSIF(AXI4 128bit) ── openpif_axi8_ram_bridge
                                                                        │
                                                              o_dmem_* (8 B)  ← 唯一出口
```

因此 cluster 只在**最外层 8 B 口**做多 hart 汇聚，**不改 core 内的存储路径**
（这是「单核零退化」的结构性保证）。这个拓扑与手册的差距见 §8（G-C1-1）。

### 1.1 hart 身份（`mhartid`）

| 项 | 实现 |
|---|---|
| CSR 地址 | `0xF14`（`CSR_MHARTID`，`rtl/core/pkg/openpif_core_defs_pkg.sv`） |
| 读值 | `{56'b0, i_hart_id[HART_ID_W-1:0]}`（零扩展；`HART_ID_W` 默认 8 = 集成手册表 4.8 `pad_core(x)_hartid[7:0]` 的引脚宽度） |
| 写 | **非法指令**（`csr_ro_write`：地址 `[11:10]=2'b11` 的只读编码） |
| 非 M 态读 | **非法指令**（`csr_mhartid_gate`，R3S1 PDF p365 原文：「非机器模式访问和机器模式写操作访问都会导致非法指令异常」） |
| 身份来源 | `i_core_hartid[N_HART-1:0][7:0]`（= 集成手册 `pad_core(x)_hartid`），cluster **不做**任何隐含推导（M7：全局 hart 号 = cluster_index×N_HART + h） |

> **偏差修正（2026-11-13）**：改前 `mhartid` 落 `default` 读 0、写不抛异常，
> 与 p365 不符。C1 一并修正，并由 `verification/testcases/directed/m4_mhartid` 守住
> （M 态读 / M 态写 / S 态读 / trap 后状态完好共 7 个观测点，RTL 与 ISS 逐值一致）。

---

## 2 时钟与复位（单域，C1 范围）

| 项 | 取值 | 依据 |
|---|---|---|
| 时钟 | `i_pll_cpu_clk` 单域馈全部 hart + arb + PIC + DM | INT p36「`pll_cpu_clk` 提供各个处理器核和 L2 Cache 的工作时钟」；R3S1 p39「L2 与核同频」 |
| cluster 复位 | `i_rst_b`（`pad_cpu_rst_b`）复位 arb / PIC / DM | INT p36 |
| 每核复位 | `core_rst_n[h] = i_rst_b & i_core_rst_b[h] & ~dm_hartreset[h]` | **结构性满足** INT p54「第一个核的 `pad_core(x)_rst_b` 上升时 `pad_cpu_rst_b` 必须已为 1」 |
| CDC | **无**（C1 单域） | 见 §8 UNKNOWN-1 |
| 中断同步 | **不做 2FF**：PIC 与核同域，`o_irq_*` 直连 `i_irq_*` | INT p44 的「集成层负责 2FF」只在 PIC 属于另一时钟域时成立；同域加同步器只会白送 2 拍延迟 |

---

## 3 端口表

命名沿用集成手册 §4.1（`pad_*` 输入、`*_pad` 输出、`_b` 低有效）。**逐组对账**见 §3.2。

### 3.1 端口（C1 as-built）

**（1）时钟/复位**

| 端口 | 方向/宽度 | 说明 |
|---|---|---|
| `i_pll_cpu_clk` | in 1 | 单域时钟 |
| `i_rst_b` | in 1 | `pad_cpu_rst_b` |
| `i_core_rst_b` | in `[N_HART-1:0]` | `pad_core(x)_rst_b` |
| `o_dm_ndmreset_n` | out 1 | `tdt_dm_pad_ndmreset_n`（= `~DM.ndmreset`） |
| `o_dm_hartreset_n` | out `[N_HART-1:0]` | `tdt_dm_pad_hartreset_n`（= `i_core_rst_b & ~DM.hartreset`） |

**（2）每 hart**

| 端口 | 方向/宽度 | 说明 |
|---|---|---|
| `i_core_hartid` | in `[N_HART-1:0][7:0]` | `pad_core(x)_hartid[7:0]` → core 的 `i_hart_id` |
| `o_core_halted` | out `[N_HART-1:0]` | `core(x)_pad_halted`（= core 的 `o_dbg_halted`） |
| `o_core_lpmd_b` | out `[N_HART-1:0][1:0]` | `core(x)_pad_lpmd_b`；C1 恒 `2'b11`（Normal） |
| `o_core_priv` | out `[N_HART-1:0][1:0]` | 观测：每核当前特权级 |

**（3）中断与计时器**

| 端口 | 方向/宽度 | 说明 |
|---|---|---|
| `i_pic_src` / `i_pic_src_cfg` | in `[N_SRC-1:0]` | PLIC 外部中断源 + 电平/脉冲 |
| `i_sys_cnt` | in `[63:0]` | `pad_cpu_sys_cnt`：全系统**唯一** 64 bit 计时器；同时是全部 hart 的 `i_mtime` 与 CLINT 的 MTIME 源（M12） |
| `i_core_clint_ee` / `i_core_stce` | in `[N_HART-1:0]` | `mxstatus.CLINTEE` / `menvcfg.STCE`（PIC 门控输入） |
| `o_ciu_async_abort_int` | out 1 | L2 ECC 错误指示；C1 恒 0（L2 私有、无对外 ECC 指示） |

**（4）调试**

| 端口 | 方向/宽度 | 说明 |
|---|---|---|
| `i_dmi_req_vld/op[1:0]/addr[9:0]/data[31:0]` | in | DMI 从口（TAP 在 `tdt_dmi_top`，cluster 只出 DMI） |
| `o_dmi_rsp_vld/op[1:0]/data[31:0]` | out | 同上 |

**（5）裸核 8 B 存储器口**（本仓 TB/SoC 契约，**非手册端口**）

| 端口 | 方向/宽度 |
|---|---|
| `o_mem_req_valid` / `o_mem_req_we` / `o_mem_req_addr[63:0]` / `o_mem_req_wdata[63:0]` / `o_mem_req_wstrb[7:0]` | out |
| `i_mem_req_ready` / `i_mem_rsp_valid` / `i_mem_rsp_rdata[63:0]` | in |

**（6）退休观测**（每 hart 一组，非架构接口）：`o_retire_vld/pc/insn/len/rd/wdata/has_rd/priv`。

### 3.2 与集成手册表 4.2/4.5/4.7/4.8 的对账

| 手册端口 | C1 处置 | 理由 |
|---|---|---|
| `pll_cpu_clk` / `pad_cpu_rst_b` / `pad_core(x)_rst_b` | ✅ 落地 | INT p36 |
| `pad_core(x)_hartid[7:0]` | ✅ 落地 | INT p45 |
| `pad_core(x)_rvba[39:0]` | ❌ **不落地**（偏差 D-C1-01） | `openpif_core.RESET_PC` 是 elaboration 期参数；要支持运行时复位向量需在 core 内加一个「复位向量寄存器」，超出 C1 的 core 改动范围。C1 用 cluster 参数 `RESET_PC` 统一下发 |
| `pad_core(x)_{me,ms,mt,se,ss,st}_int` | ❌ **不落地** | C1 的 PIC 在 cluster 内（决策 D-2 (a)），中断由内部 `u_pic` 产生；外部注入口是 `i_pic_src[]`。PIC 外置时这些线由上层引出（mas_pic.md §7） |
| `core(x)_pad_halted` / `core(x)_pad_lpmd_b` | ✅ 落地（lpmd 恒 Normal） | INT p45–p46 |
| `pad_cpu_sys_cnt[63:0]` | ✅ 落地 | INT p44 |
| `ciu_pic_*`（cluster→pic_top 的 APB） | ⚠️ **内部信号** | PIC 在 cluster 内；`arb`（主）→`u_pic`（从）直连 |
| `pad_tdt_dm_core_unavail` / 跨 cluster `halt/resume_req` | ❌ **仍不落地**（UNKNOWN-2） | `openpif_dm` 已有 `i_hart_unavail`（带默认值）；跨 cluster halt/resume 仍未接 |
| `pad_tdt_dm_nextdm_base` | ✅ **已接参数** | `.NEXTDM_BASE(32'h0)`（单 cluster）；多 cluster 链式时由 pad 的基址传入 |
| DM 的 `o_hart_resethaltreq` / `o_sba_req_*`（DbgTrig 新增） | ⚠️ **显式置空** | 本波 `SBA_EN=0`（不实例化 SBA 能力）⇒ `o_sba_req_*` 悬空，与官方 BFM 的 NO-SBA 分支一致；`resethaltreq` 未参与复位策略（复位仍按 §2 的两级 AND）。完整 APB 调试总线（`openpif_dbg_apb` + SYSAPB + nextdm 链）见 `plan/wiring_req/dbg_apb.md`，未开工 |
| `DM_COMPID` | ✅ 手册值 | `32'hB6F0_0001`（UM 表 13.5；`openpif_dm_pkg::COMPID_RESET` 同值） |
| `i_l2cache_flush_req` / `o_l2cache_flush_done` / `o_no_op` / `i_l2cache_init_disable` | ❌ **不落地**（C3） | R3S1 p155–156 的 13 步下电流程，C3 实现 |
| 外部 AXI/ACE 主口（AR/R/AW/W/B、`ac*/cr*/cd*`） | ❌ **不落地**（C2） | C1 每核私有 L2，cluster 对外只有 8 B 通道；共享 L2 + ACE 是 C2（§7） |

---

## 4 8 B 存储器仲裁（`openpif_smp_arb`）

### 4.1 协议

与 `openpif_core` 的 `o_dmem_*` 逐条一致（core 文件头「协议约束」）：

1. 每通道同一时刻只有 1 个未完成事务；
2. 请求在 `req_valid && req_ready` 同拍被接收；
3. 读响应不与被接收同拍（≥1 拍延迟）；
4. 写无独立写响应（被 `req_ready` 接收即完成）；
5. `wstrb[i]` 对应 `req_addr + i`；`req_addr` 恒 **8 B 对齐**；
   `wstrb == 0` 的写是**空写**，不得产生任何副作用（上游 AXI8 桥在跨 8 B 边界时
   会发这种拍）。

### 4.1.1 仲裁契约（**写死**，C1 实现与后续 C2 都不得违反）

| # | 契约 | 实现/证据 |
|---|---|---|
| A-1 | **单笔事务全程独占**：从 `req_valid && req_ready` 起锁住发起 hart，直到该笔的响应发出（读）或副作用完成（写）。**不得**按拍轮转或在事务中途换 hart | `st_q != ST_IDLE` 期间 `o_h_req_ready` 除持锁者外**恒 0**（`h_ready` 只在 `ST_IDLE` 由 `sel_oh` 驱动）；`g_q` 锁存持锁者，响应只回 `g_q`。证据：`tb_openpif_smp_arb` C3（ready 恒 one-hot-or-zero） |
| A-2 | **每个 hart 的排队深度 = 1**（与 `openpif_core` 的 8 B 口契约一致）。仲裁器不提供请求 FIFO，也不替 hart 暂存第二笔 | 端口只有 1 组 per-hart valid/ready；无队列寄存器。上游（AXI8 桥）本身单 outstanding |
| A-3 | **授权不可抢占、无超时**：一旦授权，只有「完成」或「复位」两条出路。8 B 协议没有 abort/取消通路，所以本模块**不实现**超时抢占（实现超时抢占反而会破坏 A-1 的原子性） | 状态机无 timeout 分支；下游永久不响应时通道永久持有 → 由 TB 看门狗判死锁（`MAX_WAIT=200`，`+inject=no_ready`/`no_rsp` 验证该判据不是空转） |
| A-4 | 授权选择 = 环形轮转（`rr_ptr_q` 在**接收**时推进），保证无饥饿 | `tb_openpif_smp_arb` C2：4 hart 同时请求 40 笔，各 10 笔且严格按 `(last+1)%N` 轮转 |
| A-5 | 写事务在存储器侧「被接收即完成」，因此接收后立即释放授权（读要等 `i_mem_rsp_valid`） | `ST_MEM_REQ` 的 `we_q ? ST_IDLE : ST_MEM_WAIT` |

### 4.2 公平性与原子性

| 性质 | 实现 | 验证 |
|---|---|---|
| 单笔事务原子 | 从被接受到响应发出（读）/副作用完成（写）之间**独占**，`o_h_req_ready` 除持锁者外恒 0 | `tb_openpif_smp_arb` C1/C3 |
| 无饥饿 | 轮转指针 `rr_ptr_q` 在**事务被接收**时推进到 `grant+1`（环形）；优先级顺序 = `rr_ptr, rr_ptr+1, …` | C2：4 hart 同时请求 40 笔，各 10 笔且严格轮转 |
| 无死锁 | 持锁事务的完成路径只有「下游 `req_ready`/`rsp_valid`」或「APB `pready`」，两者由外部模型在有限拍内给出 | C4 + 看门狗（`MAX_WAIT=200`）；负向注入 `no_ready`/`no_rsp` 必红 |
| 写立即释放 | 存储器写在被接收后进入 `ST_IDLE`（不等响应），避免白占通道 | C9 |

### 4.3 PIC 窗口译码与字节语义

命中 `PLIC_BASE..+PLIC_SIZE` 或 `CLINT_BASE..+CLINT_SIZE` 的事务**不发到 8 B 通道**，
就地折到 `openpif_pic_top` 的 APB 从口（决策 D-2 (a)）。

**为什么必须「读两个字」**：8 B 通道**不带 size**，一笔读只表达「这一拍给我
`addr` 起 8 字节」。上游（AXI8 桥 + L1D 的 NC 旁路）再按 lane 抽出它要的字。因此：

| 访问 | 本模块动作 |
|---|---|
| 读 | **总是** APB 读 `addr` 与 `addr+4` 两个字，返回 `{word@addr+4, word@addr}` |
| 写 | 按 `wstrb[3:0]` / `wstrb[7:4]` 决定写 0/1/2 个 32 bit 字；`wstrb==0` → 直接释放 |

- `ld`（8 B，如 `rdtime` 读 MTIME 高/低字）**因此正确**；
- `lw`/`sw` 由上游按 lane 抽取，也正确（`tb_openpif_smp_arb` C5/C6/C8 逐项验证）；
- **副作用风险**：PLIC 的 claim/complete 是「读即弹出」。本模块固定读两个字，
  但另一字是保留区（无读副作用），所以一次 claim 只弹一次
  （`mas_cluster.md` U-3 记录该假设）。
- `pslverr` 在 8 B 通道上**没有上报通路**，被吸收并由 `o_pic_slverr` 观测。
- `pprot` 取**发起 hart** 的 `o_priv`（事务被接收那一拍锁存）：
  `3→2'b11 / 1→2'b01 / 其他→2'b00`。core 的 PMA/PMP 已按同一特权级放行过，
  这里再送一份是为了让 `openpif_pic_top` 的越权检查在多 hart 下仍成立。

### 4.4 拍数

| 路径 | 拍数 |
|---|---|
| 存储器读 | 2（接收 → `req_ready` → `rsp_valid`） |
| 存储器写 | 1（接收即释放） |
| PIC 读 | 6（APB setup+access ×2 + 拼装 + 响应） |
| PIC 写 | 2（单字）/ 4（双字） |

---

## 4.5 C2-1 as-built：写后失效 + 存储器为唯一一致性点（**已批准的简化**）

> 批准：`D-M4-01` / 用户决策 `1-03`（2026-11-13）。**不做 cache-to-cache transfer**：
> 失效方不回数据。这是「慢、但可证正确」的取舍；C2-2（共享 L2 + inclusive +
> snoop filter）落地后本节的形态被取代。

### 4.5.1 为什么必须「L2 也要 FLUSH」

`openpif_l2` 是 write-back：L1D 的 `T_WB`（store 后的单行 clean）在 L2 侧只写阵列并
置 M（`rtl/l2/openpif_l2.sv:666`）。所以「静止态无脏行」**只对 L1D 成立、对私有 L2
不成立**。若只做「广播失效、不回数据」：读者在失效后 miss → 从**存储器**取到的是
陈旧值 ⇒ 不成立。私有 L2 又没有 snoop 口，只能按 PA 发 `T_CMO`
（`CLEAN=0 / CLNINV=2 / FLUSH=3`）。

### 4.5.2 序列（逐 hart 串行，单飞）

| 步 | 动作 | 为什么这个顺序 |
|---|---|---|
| 0 | 发起核 `h` 的 L1D 完成 store 后的单行 clean，`T_WB` 被**本核 L2** 接收 | 此时数据已在 L2（可能在 L2 是脏的），CIU 给出 `o_ciu_st_vld/pa` 单拍脉冲并**冻结本核 L1D**（`st_stall_q`） |
| 1 | `h` 的 L2：`T_CMO` **`CLNINV(2)`**(PA) | 按行「写回存储器 + 失效」⇒ 存储器成为权威值。**必须先做**：若先失效别人的副本，会出现「存储器仍是旧值」的窗口。**MUST 用 `CLNINV`，不能用 `FLUSH(3)`** —— `openpif_l2` 的 `CMO_FLUSH` 是**整表 flush 引擎**（`flush_start`/`flush_busy`：把全部脏行写回并在此期间阻塞所有 bank），用它做「按 PA 刷一行」既慢几十倍又与正常写回路径争用 BUSIF → 实测**数据错误**（X-1） |
| 2 | 对每个 `k != h` 且 `SMPEN[k]=1`：`k` 的 L2 `T_CMO CLNINV(2)`(PA) | 别人的 L2 里可能也有该行的脏副本（其 L1D 的 `T_WB` 造成） |
| 3 | 对同一个 `k`：`k` 的 L1D `snoop(type=11 Invalidate)` 并等 ack | 行在 L1D 已 clean，失效即可；L1D 的监控引擎（`sn_st`）已支持 type=11 |
| 4 | 全部 ack → 释放 `h` 的 L1D | 见下行 |
| — | 拍数量级 | 修好子操作后：`m4_coh_mp` 161841 → **2728**、`m4_coh_sb` 173478 → **1722**、`m4_soc_smoke`（8 轮）358776 → **7072**（50–100 倍） |
| 4 | 全部 ack → 释放 `h` 的 L1D | 发起核的后续访存（含 `fence` 后的 store）因此在广播之后，形成顺序点 |

### 4.5.3 参与条件（三条件，全部复用既有语义）

```c
pma_sh(pa) && !pma_nc(pa) && !pma_so(pa)      // openpif_core_defs_pkg
```

* `openpif_pma_sh()` = 新增（A-154，窗口 `params_pkg::SHARE_BASE/SHARE_END`，默认
  `0x8000_0000..0x87FF_FFFF`）；
* `!pma_nc` 排除 NC 旁路窗口（`TEST_OBS` 等，本来就不进 cache）；
* `!pma_so` 排除 Device/强序段。
* **`MSMPR.SMPEN=0` 时整笔跳过**（R3S1 p157，复位 0）：这是 42 例单核/未启用路径
  逐拍不变的关键；`SMPEN=0` 的核既不被广播、也不收监听与 CMO。

### 4.5.4 边界（明确不覆盖）

| 不覆盖 | 说明 | 归属 |
|---|---|---|
| cache-to-cache transfer | 失效方不回数据；每次都经存储器往返 | 已批准简化 |
| 迁移式共享（同一行在核间来回搬） | 功能正确（每次重新取），性能差 | C2-2 |
| `sfence.vma` / `fence.i` 跨核广播（DVM） | ~~CIU 的 DVM 通路仍未接~~ → **C2-2d 已落地**（§4.6 与 §7.1；`m4_coh_dvm` PASS 5702 + MATCH） | 已关闭 |
| 严格 inclusive 反标（L2 驱逐 → L1D 失效） | ~~私有 L2，不适用~~ → **C2-2 已落地**（`openpif_l2 #(.INCL_EN(1))`，§4.6；`m4_coh_evict` PASS 32909 + MATCH） | 已关闭 |
| 跨核 LR/SC / AMO 的原子性 | LR/SC 已由全局监视器保证（C2-2）；**AMO** 在 `SMPEN=1` 时由 §4.7 的簇级 AMO 令牌串行化；`SHARED_L2=0` 的 C2-1 回退路径仍是「仅单核内串行」 | C2-2e / §4.7 |
| 每笔共享 store 都要 `1 + 2(N-1)` 次「L2 按行 CLNINV + L1D inval」 | 慢，但**不是**病态慢（修好子操作后 litmus 在几千拍量级；早期用整表 FLUSH 时是几十万拍） | 已批准：C2-1 的目标是正确性可证 |

### 4.5.5 观测（TB/断言用）

`openpif_coh` 导出 `o_busy` / `o_state[1:0]` / `o_inval_cnt[N]` / `o_stuck_cnt[N]`，
cluster 透出为 `o_coh_busy` / `o_coh_state` / `o_coh_inval_cnt` / `o_coh_bcast_cnt`。

### 4.6 C2-2：共享 L2 形态的一致性序列（as-built，2026-11-13）

拓扑（`SHARED_L2=1`，默认）：4 × (`openpif_core` 的 CIU 侧 L2 口) → `openpif_l2_arb`
→ **1 个** `openpif_l2 #(.INCL_EN(1))` → `openpif_busif` → AXI4 128 bit → `openpif_axi8_ram_bridge`
→ 1 路 8 B 通道 → `openpif_smp_arb`（PIC/CLINT 窗口译码）→ 存储器。
序列器 `openpif_coh_l2` 与 L2 之间只有四组线：`acc_*`（受理事件，用于 presence 记账）、
`evict_*`（inclusive 反标）、snoop 四件套、DVM 五入五出 + LR/SC。

| 事件 | 源 | 目标 | 关键约束 |
|---|---|---|---|
| 写前失效（store） | CIU 的 `st_vld/st_pa`（cacheable store 提交） | `smpen & ~writer`，再与 presence 表项求交；查不到表项就全广播 | 目标 L1D 被冻结到全 ack；`o_ld_release[h]` 逐 hart 放开 |
| inclusive 反标（L2 驱逐） | L2 `l2_inc_evict_vld/pa`（每 bank 一条） | 该行的 presence 持有者；无表项则不发（保守超集不需要） | L2 bank 停在 `S_INCD` 直到 `o_evict_ack[b]`；**反标必须先于新行落盘** |
| presence 记账 | `openpif_l2_arb` 的 `o_acc_*`（只对 FILL/PF） | 影子目录（`pc_vld/pc_tag/pc_pres`，64 项） | fill 置位；store 广播完成后收敛为 `{writer}`；evict 完成后清表项；**分配失败不建半张表** |
| DVM（**已接线**，C2-2d） | 核的 `o_core_dvm_req_vld/pa/op`（`openpif_cluster.sv:433`–`:435`；`sfence.vma`=TLB-ALL、`fence.i`=PICI、`sync`=SYNC 三类） | `~initiator`，再与 `MHINT.*_BROAD_DIS` 求差（被禁的核不广播但**仍回** ack） | 聚合各目标 `i_dvm_done` 后发起核拿 1 拍 `o_dvm_ack`；证据 `m4_coh_dvm` PASS 5702 + MATCH（VCS 5789，`sig.diff` 空）：P3 远端 `sfence.vma` → 本核重走查、P5 远端 `fence.i` → 本核重新取指） |
| 跨核清保留 | store 广播完成那一拍 | 同行的其它保留者 | `rsv_clr` 单拍脉冲 → `i_core_rsv_clr_ext` |

**整表 CMO 的簇级互斥（as-built，2026-11-13）**

`openpif_l2` 对 flush 类请求的受理条件是「另一 bank 空闲」（`l2_ciu_req_ready[b]` 的
`!is_flush_in || other_idle_in`）。若两个 hart 同时把整表 flush 压到不同 bank，
两边都等对方 bank 空闲 ⇒ 检查板死锁（用户实测 4 核并发 `dcache.ciall`：hart2/3 卡在
`CMO_DRAIN`、`flush_hold=1` 永久，hart0 的 load `mem_busy=1` 永不返回）。

因此 cluster 在**进仲裁器之前**做一次簇级授权（`openpif_cluster` 的 `g_coh_shared`）：

| 项 | 实现 |
|---|---|
| 识别 | `o_core_l2_req_type == 3`（`T_CMO`）且该 bank 的 `wstrb[1:0] == 3`（整表 flush；CIU 把子操作放在 `wstrb` 低 2 位） |
| 唯一性 | 同拍多个请求者时只放行**编号最小**的 hart（`cmo_first_oh`）；已被受理的那一路持有 `cmo_tok_oh` 直到它的响应末拍（`rsp_last`） |
| 被挡者 | 请求有效性被清零（不占 bank），核心的 CIU 按既有 backpressure 等待 —— 不与任何 ack 形成环 |
| 非整表 CMO | 不受影响（按行 clean/inval 只占一个 bank、一次响应） |

### 4.6.1 L2 事务仲裁契约（`openpif_l2_arb`，**写死**）

4 个 CIU 的 L2 口（每 hart 2 bank）收敛成 1 个 `openpif_l2` 的 2 bank。

| # | 契约 | 实现/证据 |
|---|---|---|
| L-1 | **每 bank 单飞**：`busy_q[b]=1` 期间该 bank 不再受理任何 hart 的请求 | `sel_oh` 在 `busy_q[b]` 时清 0；`o_req_ready[h][b] = sel_oh[b][h] && !busy_q[b] && i_req_ready[b]` |
| L-2 | **响应恰好一次、`rsp_last` 不丢**：受理时按 type 判 `exp_q[b]`，会回响应的事务必须在 `i_rsp_valid[b] && i_rsp_last[b]` 才释放 bank，并把响应回投 `src_q[b]`；不产生响应的事务（`T_WB`、NC 写）在受理当拍就释放 | `exp_q[b] <= !((tp==T_WB) || ((tp==T_NC) && wr))`；**反例（2026-11-13 实测）**：`tp` 曾取整 6 bit（每 hart 2 bank × 3 bit），bank1 的 `T_FILL` 被读成 `T_WB` ⇒ `exp_q=0` ⇒ L2 回的 4 拍被 `DROP` ⇒ 该核 `l1d_busy[b]` 永久粘滞、L1D 冻结（`m4_coh_sb` 1 M 拍超时）。修法：`tp = i_req_type[sel[b]][b*3 +: 3]` |
| L-3 | **type/pid 是每 hart 6 bit（2 bank × 3 bit），pa/wdata/wstrb 是每 hart 展平**（`2*PAW`/256/32 bit）；任何一处切片都必须先选 hart、再选 bank | 端口声明；`o_acc_vld/o_acc_type` 同一处修法 |
| L-4 | **公平**：`rr_q[b]` 在受理时推进，环形优先，无饥饿 | `tb_openpif_coh_l2` |
| L-5 | **整表 CMO 的簇级互斥在仲裁器之外**（见下表），仲裁器只按 L-1/L-2 办事 | `g_coh_shared` 的 `cmo_tok_*` |
| L-6 | **授权不可抢占、无超时**（与 A-3 同理由）：bank 只有「响应末拍」或「复位」两条释放路径；卡死由 `l1d_busy` 粘滞断言/top 看门狗抓 | 无 timeout 分支；`m4_plan §5.5.2` R-2 |

**为什么 evict 优先于 store**：L2 bank 停在反标里就不再受理新请求；若先做 store 广播，
可能出现「被 snoop 的核的 L1D 因写回队列非空拒绝监听、其写回又等被停住的 L2 bank」的环。

**回退路径**：`SHARED_L2=0` 保留 C2-1 的 `openpif_coh`（写后失效 + CMO 注入 + 存储器为一致性点），
逐拍不变；本波只改默认值，不改那条路径的任何逻辑。

### 4.7 C2-2e：跨 hart AMO 全局原子性（as-built 设计冻结，2026-11-13）

**@spec-invariant（本节的验收口径，实现 MUST 满足）**

设 `N` 个 hart（`MSMPR.SMPEN=1`）对**同一** cacheable+shareable 地址各执行 `M` 次
`amoadd.{w,d} x, inc`：

1. 终值 `= N*M*inc`（无丢失更新、无重复加）；
2. 把每个 hart 观察到的旧值收集成一个多重集，它**恰为** `{0, 1, …, N*M-1}`（每个
   序号出现一次；无重复、无丢失）——等价于「所有 AMO 在该地址上被串行化，且每个
   AMO 的读相位取到的是上一个 AMO 写下的值」；
3. 任一 hart 在全部 hart 都完成后再读该地址，读到 `N*M*inc`（最终值的跨核可见性）。

**为什么不满足（as-built 缺陷）**：`openpif_lsu_m3` 的 AMO 是**本核内**的阻塞式
读-改-写（`LS_L1D` 读 → `openpif_amo_apply` → `LS_L1D` 写 → `LS_CLEAN`）。两个 hart
的读相位可以读到同一旧值（各自 L1D 的副本在对方写广播到达之前仍是 valid），
写相位互相覆盖 ⇒ 丢失更新。实测 `m4_amo_coh`（**当时的 2 hart 版本**）：`FAILCODE=0xC0DEA007`、X 终值
`0x64`(=100，期望 200)、旧值总和 9802（期望 19900）。（2026-11-14 起用例已扩为
4 hart × 100，期望 400 / 79800；历史数字只作判别力证据。）

**机制选择（三选一，本设计冻结 (i)）**

| 候选 | 取舍 | 结论 |
|---|---|---|
| **(i) 簇级 AMO 令牌 + 借现有 snoop 通路建立独占** | 只加「谁可以开始 RMW」的互斥与**等待既有写广播完成**的尾判据；数据通路、L1D、9 类 AMO 的 ALU 全不动；单 hart 路径零改动（`SMPEN=0` 不进令牌） | **采用** |
| (ii) AMO 上送 coh 的「原子单元」串行执行 | 要在 L2 侧再放一份 9 类 AMO 的 ALU + 行内 RMW 引擎 + 回填到请求方 L1D 的通路，且 L1D 写端口没有「外部注入」通道（需新增），与 `3.3` 的「失效方不回数据」简化冲突 | 拒绝：改动面 ≈ 2 个新数据通路 + L2 事务语义，收益仅省一次 L1D 往返 |
| (iii) 逐地址锁表（CAM/hash + 分配/淘汰） | 只为并行不同地址的 AMO；本波 4 hart、AMO 占比极低，锁表带来「表项淘汰 ⇒ 语义丢失」的新风险面，且**仍要**解决 (i) 的尾判据（谁的数据已经到一致性点） | 拒绝：不解决核心不变量，只优化吞吐 |

**关键洞察（决定 (i) 的最小形态）**：本设计的一致性口径是「L2 是唯一一致性点、
L1D 写穿（store 后单行 clean）、写者广播失效后才释放写者的 L1D」（§4.5/§4.6）。
因此 **L1D 里 valid 的副本永不陈旧**：唯一能改数据的路径都要先落 L2，再广播失效
其余副本，而且广播完成前写者 L1D 被冻结。于是 AMO 只需要两个条件：

* **R0（静态）**：本 hart 的 L1D 副本 valid ⇒ 等于 L2 当前值；
* **R1（动态）**：RMW 的**读**发生之前，上一笔 AMO 的写广播已完成。

R1 **不是**由「授予要求全静默」给出的（那样会被别的行上的 store 流饿死，见
§4.7.5 L-1），而是由**尾判据**给出：上一笔 AMO 的令牌在它的写广播 `C_FIN` 之后
才释放（H4/H6），所以下一笔被授予时必然晚于该 `C_FIN`。因此**不需要**额外的
「acquire 失效波」：本笔的读要么命中一个 `C_FIN` 之后才填入的副本（值来自已含
上一笔结果的 L2），要么缺失回 L2。RMW 的**写**必须按既有 store 路径广播；在广播
完成前**不得把令牌交给下一个 hart**，否则下一个 hart 会读到本笔尚未失效的旧副本。

#### 4.7.1 R0 的信号级论证（为什么 `bcast_done` 成立时别核副本一定已 invalid）

`bcast_done`（H6）= 本笔 AMO 的写广播事务在 `openpif_coh_l2` 到达 **`C_FIN`**。
逐条落到信号：

| 步 | 事实 | 证据（file:line） |
|---|---|---|
| P1 | 写广播事务的**唯一触发**是 `i_st_vld[h]`，而它在 CIU 里由「L1D 的 `T_WB` 被 **L2 受理**」那一拍产生（`l1d_ciu_req_vld && l1d_ciu_req_rdy && type==T_WB` 握手）⇒ 广播开始时**数据已在 L2** | `rtl/ciu/openpif_ciu.sv:503-514` |
| P2 | 目标集 `wave_q = (SMPEN & ~writer) ∩ presence`，presence 查不到该行时退化为「全部 SMPEN 核」⇒ **目标集是所有可能持有副本的核的超集** | `rtl/cluster/openpif_coh_l2.sv` 的 `tgt_mask`/`cam_pres`（K_STORE 分支） |
| P3 | 每个目标只有在 `i_snoop_rsp_vld[h]` 那一拍才进入 `done_q`；`C_FIN` 的条件是 `(done_nxt \| ~wave_q) == 全 1`，即**每个目标都 ack 过** | 同文件 `ack_now`/`all_done`/`C_WAVE` |
| P4 | 目标的 ack（`i_snoop_rsp_vld`）= CIU 的 `ciu_snoop_rsp_vld` = L1D 的 `l1d_ciu_snoop_rsp_vld`，而后者**只在 `SN_RSP` 态有效**；到达 `SN_RSP` 之前必经 `SN_EVAL`（把该 set/way 的 MESI 写成 `MSI_I`）与 `SN_INV`（等 tag 被清零的写周期） | `rtl/cache/openpif_l1d.sv:1248-1252`（`rsp_vld = sn_st==SN_RSP`，`req_rdy = sn_st==SN_IDLE && !init_busy`）、`:2016-2046`（SN_EVAL 置 I、SN_INV 等 `WR_INV`） |
| P5 | 监听请求**只在 L1D 无缺失安装在飞时被受理**（`req_rdy = (sn_st==SN_IDLE) && !init_busy`）⇒ 「先 fill 后 inval」的顺序被硬件保证：任何与该监听竞争的 fill 要么先完成（随后被 inval），要么在 inval 之后才发起（数据取自 P1 之后已含新值的 L2） | `rtl/cache/openpif_l1d.sv:1248` |

⇒ `bcast_done` 成立的那一拍：**数据在 L2（P1）** + **所有 presence 覆盖的别核副本已
被 SN_INV 失效并 ack（P2–P4）** + **不存在「监听之后才形成、且装的是旧值」的副本（P5）**。
这就是 R0/R1 所需的全部。**不做** `bcast_done` 的额外加固条件；若将来把
`SN_RSP` 提前到 `SN_EVAL`（或允许 `init_busy` 期间受理监听），本节的结论立刻失效
—— 那是 MUST 保持的接口契约，写进 §4.7 的依赖清单。

**依赖（MUST 保持，否则本机制退化）**：presence 表必须是**保守超集**（§4.6 的
「查不到 → 广播给全部 SMPEN 核」兜底不可删）；L1D store 必须先 clean 到 L2 再发
`o_ciu_st_vld`（CIU 的 `T_WB` 受理拍，见 `rtl/ciu/openpif_ciu.sv`）。

#### 4.7.2 新增跨块信号（core ↔ cluster，PAW=`PA_W`）

| 方向 | 信号 | 位宽 | 复位 | 语义/时序 |
|---|---|---|---|---|
| core→cluster | `o_core_amo_req_vld` | 1 | 0 | **电平**。LSU 进入 `LS_AMO_ACQ` 起拉高，保持到该笔 AMO 的 `o_done`（正常完成或异常）为止 —— 高通期间 = 令牌持有期 |
| core→cluster | `o_core_amo_req_pa` | PAW | 0 | 与 `req_vld` 同拍有效；AMO 是自然对齐访问，`pa[5:0]` 一并给出，比较用 `pa[PAW-1:6]` |
| core→cluster | `o_core_amo_req_cach` | 1 | 0 | 与 `req_vld` 同拍有效、令牌持有期稳定：本笔 AMO 的写**是否会产生 `o_ciu_st_vld` 那条 store 广播**（`pbmt==0 && !pma_nc && pma_sh`，与 CIU 的判定同源）。序列器据此决定释放是否要等尾判据 |
| core→cluster | `o_core_amo_abort` | 1 | 0 | **1 拍脉冲**：拿到令牌后 RMW 在 L1D 读/写上遇到访问错误（`o_exc` 同拍），请求方放弃令牌 |
| cluster→core | `i_core_amo_gnt` | 1 | 0（组合） | **电平**：独占授权。LSU 只在 `LS_AMO_ACQ` 消费；`SMPEN=0` 的 hart 恒为 1（组合直通，不排队） |

cluster 内部：`openpif_coh_l2` 新增 `i_amo_req_vld[N_HART]` / `i_amo_req_pa[N_HART]`
/ `i_amo_abort[N_HART]` 与 `o_amo_gnt[N_HART]`，另加观测
`o_amo_own[N_HART]`、`o_amo_wait_cnt[N_HART]`（授予次数）、`o_amo_state`。

**为什么不需要新的「写完成」信号**：尾判据由序列器自己观测既有 `i_st_vld/pa`
（`T_WB` 被 L2 受理那一拍）得到 —— 那是「数据已到一致性点」的唯一权威事件；
`o_done` 只表示 L1D 的 cacheop `clean` **分配到了 WBUF 槽**（`openpif_l1d` 的
`cp_done_q`），**不**表示数据已落 L2，不能用作释放依据。

#### 4.7.3 握手（LSU 侧，`openpif_lsu_m3`）

| 步 | 状态 | 动作 |
|---|---|---|
| 1 | `LS_TLB` | 翻译响应无异常且 `openpif_amo_is_rmw(amo_q)` 且 `i_amo_seq_en`(=本核 `MSMPR.SMPEN`) 为 1 → 置 `amo_tok_q`，进 `LS_AMO_ACQ` |
| 2 | `LS_AMO_ACQ` | 保持 `o_amo_req_vld=1` / `o_amo_req_pa=pa_q`；等 `i_amo_gnt` → 进 `LS_L1D`（读相位）。**该状态期间不访问 L1D**（关键：等待者绝不持有 L1D 事务，见 §4.7.5 D-1） |
| 3 | `LS_L1D`/`LS_RESP` | 读相位 → `openpif_amo_apply` → 写相位（与 as-built 相同） |
| 4 | `LS_CLEAN` | 单行 clean；`l1d_cacheop_done` 那一拍 `o_done`，同拍清 `amo_tok_q`（`req_vld` 落下） |
| 5 | `LS_ERR` | `o_exc`+`o_done` 同拍；若 `amo_tok_q=1` 则**同时**发 `o_amo_abort` 单拍并清 `amo_tok_q` |

`i_amo_seq_en=0`（复位默认 / 单核 / 未启用 SMP）时**完全不进 `LS_AMO_ACQ`**：状态、
拍数、`o_done` 时序与 as-built 逐拍一致（零回归的判据）。

#### 4.7.4 令牌（`openpif_coh_l2` 侧）

| 规则 | 条件 | 说明 |
|---|---|---|
| H1 请求 | `i_amo_req_vld[h] && i_smpen[h]` | 电平请求，不重试 |
| H2 授予 | `!tok_vld && st_q==C_IDLE && \|amo_req_sel`，其中 `amo_req_sel` = 编号最小的「`i_amo_req_vld && i_smpen` 且 `!amo_line_pend(h, pa)`」的 hart | **不做全静默**（否则被别的行上的 store 流饿死，见 L-1）。赢家 = 编号最小者；请求是电平、不重试。置 `tok_hart`、`tok_pa_q=pa`、`bcast_done=0`、`gnt_cnt++` |
| H2b 资格过滤 | `amo_line_pend(h,pa)` = 该 hart 在 store 队列（`sq_vld[i] \& sq_hart[i][h] \& 同行 tag`）、当前未完成的 `K_STORE` 事务是它的且同行、**或同拍到达的 `i_st_vld[h]` 同行**（这一拍才进队列，`sq_vld` 还看不到；漏掉会让授予与它同拍发生 ⇒ 它的 `C_FIN` 被误当成本笔 AMO 的写广播） | 尾判据的**消歧**：否则那条更早 store 的 `C_FIN` 会被误当成本笔 AMO 的写广播 ⇒ 提前释放 ⇒ 丢失更新。该 hart 此刻卡在 `LS_AMO_ACQ`，不可能再产生新事件 ⇒ 最多 2 笔（每 bank 一笔） |
| H3 gnt | `o_amo_gnt[h] = (amo_admit && tok_hart[h]) \| (i_amo_req_vld[h] && !i_smpen[h])`（`amo_admit` 见 H9；`tail_done = !expect_wb \|\| bcast_done`） | 非 SMPEN 核直接放行（退化到 as-built）。**持令牌者也要等 `tail_done`**（H9） |
| H4 释放 | `i_amo_abort[owner]` → 当拍清；否则 `!i_amo_req_vld[owner] && tail_done` | 尾判据 |
| H5 `expect_wb` | `\|(tok_hart & i_amo_cach)`，由**请求方**在 `o_core_amo_req_cach` 上给出：`pbmt==0 && !pma_nc(pa) && pma_sh(pa)`（`pma_nc` 已覆盖全部 SO 段），与 CIU 生成 `o_ciu_st_vld` 的条件同源（`rtl/ciu/openpif_ciu.sv` 的 `T_WB` 判定） | 为什么由请求方给：那段判定在 `rtl/ciu`，cluster 若重算就得依赖 `rtl/core` 的包（`rtl/cluster` 的单元 TB 只编 `rtl/common`+`rtl/l2`+`rtl/cluster`）。为 0 ⇒ 本笔不产生写广播（NC/设备/非 shareable），无需等尾 |
| H6 `bcast_done` | 授予之后，`C_FIN` 且 `kind_q==K_STORE` 且 `init_q==tok_hart` 且 `pa_q[PAW-1:6]==tok_pa_q[PAW-1:6]` | H2b 已排除授予前的同行事件 + 请求方在 ACQ/RMW 期间不可能再发 store ⇒ 该 C_FIN **只能**是本笔 AMO 的写广播。R0 的信号级论证见 §4.7.1 |
| H7 令牌期间 | 序列器**照常**处理 store/evict/DVM（H6 需要它处理本笔写广播）；只挡「授予新令牌」 | 不引入新的优先级反转 |
| H8 授予优先级 | `C_IDLE` 时：「可授予」优先于**启动**一笔 store/DVM 事务，但**不抢 evict**（L2 的 bank 正停在反标里等 `o_evict_ack`） | 授予只占 1 拍（不跑波），在飞事务最多被推迟 1 拍；这条把 L-1 的推迟变成有界 |
| H9 同 hart 相继（放行） | `amo_admit = tok_vld && owner_req && (!admitted \|\| tail_done)`；`o_amo_gnt[owner] = amo_admit && tok_hart[owner]`；`admitted` 在**放行**拍置 1、在**授予**拍清 0 | ① 一个令牌可以连续放行同一 hart 的多笔 AMO（不必重新排队），但第 2 笔起必须等第 1 笔的写广播落地。实测成因：LSU 在 `LS_AMO_ACQ` 看到自己仍持令牌（`gnt` 是电平）就立刻进 RMW，它的读抢在自己上一笔 `T_WB` 到达 L2 之前发出；同一窗口里它的 L1 副本刚被别的 hart 的**在飞**写广播失效 ⇒ 读缺失 ⇒ 从 L2 拿到旧值 ⇒ 两 hart 读到同一旧值（实测重复读到的旧值 = `3`）。② **`!admitted` 这一项不能删**：若直接写成 `gnt = tok_hart && tail_done`，则「令牌刚授予、LSU 还在 `LS_AMO_ACQ`、还没产生任何写」时 `tail_done=0` ⇒ **等 gnt ↔ 等 bcast_done** 的鸡生蛋死锁（实测：signature 全零 + `REASON timeout (max-cycles reached)`）。`admitted` 正是「这一笔是否已被放行过」的判据：第 1 笔立即放行（`!admitted`），第 2 笔起才看尾判据 |
| H10 `cach`/`pa` 锁存 | **放行**那一拍锁存 `cach_q = \|(tok_hart & i_amo_cach)`、`pa_q = amo_owner_pa`、`bcast_done=0` | 释放判定要等若干拍，期间请求方可能已离开（`pa_q/pbmt_q` 变化）；锁存保证「等不等尾」和「等哪一行」都按**本笔**的决定执行 |
| H11 事件口径 | `i_st_vld` = **每笔 `T_WB` 一个单拍脉冲**（CIU 取整行 4 拍传输的**末拍**，见 `mas_memory.md` §2.10 的「`T_WB` 的拍编码与 `st_vld` 契约」） | 契约本来就写在 `openpif_coh.sv` 头注释里（「`o_ciu_st_vld/pa` 单拍脉冲」），但 as-built 的 CIU 按**每个 handshake 拍**都拉高 ⇒ 一笔 store 出 4 个事件：① 深度 4 的 store 队列被一笔灌满，后续事件 `sq_overflow` 丢弃（AMO 尾判据永远等不到：实测 max-cycles 超时、signature 全零）；② 每笔 store 冗余广播 4 次；③ 尾判据可能匹配到上一笔的重复事件（提前释放）。**已在 CIU 侧根治**（`pa[5:4]==3` 门控），序列器不再做任何拍计数 |

**历史缺陷（2026-11-13 定位并修，记录以免再犯）**

| 缺陷 | 现象 | 机制 | 修法 |
|---|---|---|---|
| **幽灵波**：CIU 对每个 `T_WB` handshake 拍都发 `o_ciu_st_vld` | `m4_amo_coh` 在 `C_AMO` 里挂死（signature 全零、max-cycles 超时），`sq_overflow=0`（**不是**丢事件） | 一笔 store 变 4 个事件 ⇒ 写者的首次 `C_FIN` 就让令牌释放，但**另外 3 个冗余波仍在序列器里排队**；它们会在下一个 hart 的 AMO 写之后、它的 `clean` 之前把该行失效 ⇒ `cp_wb_need=0` ⇒ **没有 `T_WB`** ⇒ 尾判据永远等不到。（数据本身没丢：该行是 M 态，snoop 失效会带回写。） | CIU 侧取整行 4 拍的**末拍**（`pa[5:4]==2'd3`）发单脉冲，见 `mas_memory.md` §2.10 |
| 同一 hart 的下一笔 AMO 抢在自己上一笔写落 L2 之前读 | `m4_amo_coh`（2 hart 版本）丢 1 次（199/200、旧值和 19704） | 见 H9① | H9 的尾判据 + `admitted` |
| 尾判据用 `o_done` 代替 `i_st_vld` | 释放早 3~10 拍 ⇒ 丢更新 | `openpif_l1d` 的 `cp_done_q` 只表示 clean 拿到了 WBUF 槽，数据还没到 L2 | 尾判据 MUST 用 CIU 的 `i_st_vld`（末拍） |

**为何不先发「acquire 失效波」**：R0+R1 已保证请求者的 valid 副本等于 L2 当前值；
再发一次失效只会把「必然命中」变成「必然缺失」，多一轮 snoop（≈ 每笔 AMO +10 拍），
没有正确性收益。§4.5.4 里 C2-1 的 `COH_TGT_SNOOP` 波形**不**被本机制复用。

#### 4.7.5 死锁 / 活锁分析（R-5 的答复）

| # | 环？ | 论证 |
|---|---|---|
| D-1 | 「等令牌」↔「snoop ack」 | 等待者停在 `LS_AMO_ACQ`，**没有**任何在飞 L1D 事务 ⇒ 其 L1D 空闲 ⇒ 立即 ack 别人的 snoop。令牌持有者从不需要等待者做任何事（除 ack） |
| D-2 | 「AMO 写广播」↔「本核 L1D 冻结」 | `st_stall_q` 只挡 L1D→L2 的**新请求**（`l1d_ciu_req_rdy`），不挡 snoop 应答与 `i_snoop_block` 的排空；冻结由广播完成释放，两者同向而非互等 |
| D-3 | 「授予」↔「store 流」 | 见下表 L-1 的**量化上界**：授予只看「本 hart 同行事件」与「序列器是否在 IDLE」，因此推迟量与别的 hart 的 store 流量无关 |
| D-4 | 「尾判据」↔「广播被别的 AMO 挡住」 | 同一时刻只有一个令牌；其它 AMO 在 `LS_AMO_ACQ` 不产生 store 事件，因此不占用序列器 |
| D-5 | 与整表 CMO 的簇级互斥（§4.6） | 令牌不占用 L2 bank、不发 CMO；`i_st_vld` 与 CMO 授权无交集 |
| L-1 | 活锁（量化） | 无重试、释放路径单调。**推迟上界 = 3 笔事务**：① 序列器当前在飞的那 1 笔（`C_IDLE` 之外一律不授予）；② 本 hart 自己在 `LS_AMO_ACQ` 之前已发出的**同行** store 事件，最多 **2 笔**（CIU 的 `st_stall_q` 在 T_WB 受理拍才置位，而 `l1d_ciu_req_rdy` 按 bank 独立 ⇒ 同一 hart 最多 2 个 bank 各一笔在飞/排队）。这 3 笔都是有限事务（每笔 = 一次 `C_WAVE` 的 snoop 往返，CIU 侧另有 A-214 的有界放弃兜底），完成即达 `C_IDLE`；H8 保证授予优先于**启动**新事务，因此不会被新到的 store 无限推后。别的 hart 的 store 流量**不进**这个上界（H2 不做全静默）。上述 3 笔都完成后仍不授予的唯一可能是「本 hart 的同行事件又出现」—— 不可能，该 hart 卡在 `LS_AMO_ACQ`/RMW 里不产生任何 store |

**已知边界（有意不覆盖，登记为残留风险）**

| 不覆盖 | 原因 | 归属 |
|---|---|---|
| AMO 与**普通 store** 的线性化（同址并发） | 需要「行所有权」状态（MESI/目录锁）。本设计的一致性点是 L2 + 失效，没有所有权；AMO 期间的普通 store 可能落在读/写相位之间 | A-218（`spec/design/assumptions.md`）+ `spec/ip/memory_model.md` 残留风险；彻底解决需 C2-3 的 MESI 形态 |
| NC/Device 段的 AMO 跨核原子性 | 令牌仍会把两笔 NC AMO 串行化，但 `expect_wb=0` ⇒ 不等到「写落地」就释放（NC 写经旁路队列异步到总线，无 `T_WB` 事件），读-改-写之间仍可能被插入（R3S1 未要求 I/O 区 AMO 原子） | 同上 |
| **SMPEN 混用** | 同一共享内存域里既有 `SMPEN=1` 又有 `SMPEN=0` 的核 ⇒ 后者不参与令牌也不收 snoop，AMO 与其并发即丢失更新。**软件约束：一致性域内 SMPEN MUST 一致**（R3S1 p157 的语义前提） | A-218 |
| `SHARED_L2=0`（C2-1 回退路径） | 该路径没有 AMO 序列器，cluster 把 `i_core_amo_gnt` 钉 1（退化 = as-built） | §4.5 |
| `SMPEN=0` 的 hart | 语义上不参与一致性，AMO 不进令牌（零回归的前提） | R3S1 p157 |

#### 4.7.6 时钟 / 复位假设

* **单时钟域**：`clk`（= `i_pll_cpu_clk`），与 core/CIU/L2 同域，令牌是纯寄存器状态，
  没有跨域握手；`rst_n` 异步置位低有效，令牌状态复位为「无主」。
* 复位释放顺序（`i_core_rst_b[h]` 逐 hart 释放）不影响令牌：令牌只由
  `i_amo_req_vld`（来自已释放的核）驱动；未释放的核 `req_vld=0`，不参与仲裁。
* **不假设**任何跨 hart 的绝对时间关系；正确性只依赖上面 R0/R1 与 H1–H6。

#### 4.7.7 观测与验收

| 观测 | 含义 |
|---|---|
| `o_amo_own[N]` | 当前令牌持有者（one-hot，全 0 = 无主） |
| `o_amo_gnt_cnt[N]`（8 bit） | 每 hart 获得的令牌次数（`m4_amo_coh` 期望每 hart 100） |
| `o_amo_state` | 0=IDLE / 1=HELD / 2=DRAIN（已释放请求、等写广播） |

验收（2026-11-13 实测，`BUILD_JOBS=12 utils/rtl_sim.sh --case …`）：

| 用例 | 结果 | 关键数 |
|---|---|---|
| `m4_amo_coh` | **PASS 22629 + signature MATCH**（4 hart × 100） | X 终值 `0x190`=400、4 hart 旧值之和 `0x137b8`=79800、hart1 回读 `0x190`=400、旧值平方和 `0x1444d18`=21253400、位图 0 |
| `m2_amo`（单核） | PASS 13436 + MATCH | 零回归（`SMPEN=0` 不进 `LS_AMO_ACQ`） |
| `m4_coh_sb` / `m4_coh_lrsc` / `m4_coh_dvm` / `m4_coh_cmo` | PASS + MATCH（1394 / 2880 / 5702 / 3732） | 写前失效 / LR-SC / DVM / CMO 不回归 |
| `utils/rtl_lint.sh --path rtl` | warnings=0 errors=0 | |
| `tb_openpif_coh_l2` | PASS 28（+ negative 3/3 注入检出） | T10 尾判据、T11 abort |
| `tb_openpif_amo` | PASS | T15 等令牌期间零 L1D 请求、T16 abort 一拍 |

**判别力自检（注入即红，跑完已还原）**：

| 注入 | 结果 | X 终值 / 旧值和 / 回读 / 位图 |
|---|---|---|
| `o_amo_gnt = i_amo_req_vld`（无令牌，永远 grant） | FAIL 7304 | 101 / 9999 / 101 / 7 |
| `amo_tail_done = 1'b1`（去掉尾判据） | FAIL 7046 | 120 / 11899 / 120 / 7 |

⇒ 两条都按「两核各自本地累加、互相覆盖」的特征红掉；只有「令牌 + 尾判据 + 末拍事件」
三者同时成立才 PASS。

**下游既有挂死（已由 busif 修复，记录因果）**：把 store 事件从「每笔 4 个」收成「1 个」后，
`m5_cmo_mp` 曾撞到 `rtl/bus/openpif_busif.sv` 的既有挂死（L1I 饿死：`l2` bank 停在 `S_NCR`、
桥停在 `ST_R_A1`）。根因是 busif 的 NC 读引擎在 `rd_req_vld` 被 refill 的共享读地址口屏蔽时
仍按**只看 rdy** 的判据进收集态（`NO_RISS → NO_RCOLL`），而 axi 层根本没有发出该请求 ⇒
永等响应。改前 PASS 只是因为 `st_stall_q` 把 L1D 压住、NC 与 refill 撞不上同一拍，掩盖了它。
修法：`rd_req_hs = rd_req_vld & rd_req_rdy`，`FO_ISSUE`/`NO_RISS` 只认握手。修后
`m5_cmo_mp` PASS 25845 + MATCH（保留 `pa[5:4]==2'd3` 单脉冲）。

## 5 多 hart TB / harness 契约

| 链路 | 文件 | 顶层 | 关键点 |
|---|---|---|---|
| Verilator | `verification/tb/harness/openpif_cluster_main.cpp` | `openpif_cluster` | 4 hart 共享 1 MiB 存储模型；`i_core_hartid[h]=h`；`i_sys_cnt` 每拍 +1；PLIC/CLINT **不在**哑设备白名单里（漏过来即译码缺陷） |
| VCS | `verification/tb/vcs/tb_openpif_cluster.sv` | `tb_openpif_cluster` | 与上者**逐语义等价**；plusargs 同 `tb_openpif_core` |
| 顶层选择 | `utils/rtl_sim.sh --top`、`utils/rtl_sim_vcs.sh --top` | — | 用例目录里的 `top` 文件（内容 = 模块名）自动选择，`regress.sh` 无需特判 |
| 单核 harness | `verification/tb/harness/openpif_sim_main.cpp` | `openpif_core` | 新增 `--hart`（= `i_hart_id` 值 + retire trace 的 `hart` 字段），默认 0 |

**复位序列（两侧一致）**：`i_rst_b` 保持 8 拍 → 释放 → `i_core_rst_b[h]` 在
`4×(h+1)` 拍释放（hart0 最先）。这既是 INT p54 的顺序要求，也让「MSIP 在核复位
之前就被置起」这一场景变成可测（CLINT 的 MSIP 是电平）。

**tohost / signature**：单一 `tohost@0x8000_2000`（4 个 hart 共用；只有主核在
自检通过后写 1，失败时任一 hart 写 `(code<<16)|(hart<<8)|0xFF`）；
signature `0x8000_1000 + 0x80`。

> **注意**：`0x8000_1000..0x8000_2FFF` 是 `openpif_pma_nc()` 的 NC 窗口，
> 跨 hart 通信 MUST 放在这里（cacheable 页上各核私有 L1D/L2 会各存一份）。

---

## 6 验收判据（C1 gate）

| # | 判据 | 命令 | 期望 |
|---|---|---|---|
| C1-1 | 既有用例零退化 | `utils/regress.sh --jobs 3` | 38/38 + `signature: MATCH` |
| C1-2 | 同上商用链路 | `utils/regress.sh --sim vcs --jobs 3` | 38/38 + MATCH |
| C1-3 | 4 hart 可跑、`mhartid` 互异且与槽位一致 | `utils/regress.sh --case m4_smp_basic` | PASS + MATCH（每 hart 写 `0xA5000000+h` 到 `slot[h]`，主核校验 4 个槽位后写 `tohost=1`） |
| C1-4 | `mhartid` CSR 语义（读/M-only/只读） | `utils/regress.sh --case m4_mhartid` | PASS + MATCH（RTL 与 ISS 逐值一致） |
| C1-5 | 仲裁器单元（含负向自检） | `verification/tb/unit/run_smp_arb_unit.sh` 与 `--negative` | 9/9 PASS；3/3 注入必红 |
| C1-6 | lint | `utils/rtl_lint.sh --path rtl` | 未豁免 0/0 |
| C1-7 | VCS elaborate | `utils/rtl_vcs_compile.sh`（+ `--top tb_openpif_cluster`） | exit=0 |
| C1-8 | 厂商语料不回退 | `utils/run_vendor_tb.sh --case ...` | 与基线一致 |
| **C3-1**（SoC smoke） | cluster + 存储器 + PLIC/CLINT + 两核并发同一 shareable 行；有界轮询、不挂死 | `utils/regress.sh --case m4_soc_smoke` | PASS + MATCH（2 轮，358776 拍） |
| **C3-2**（进门禁） | cluster 级用例**默认**参与回归（无需额外开关） | `utils/regress.sh --jobs 3` / `--sim vcs --jobs 3` | 用例目录里的 `top` 文件被 `rtl_sim*.sh` 自动识别 ⇒ 46/46 双口径 PASS |

---

## 7 预留给 C2 的接口（**不在 C1 落地**）

C1 **不**引入这些端口/信号（避免死逻辑）；C2 增加 `rtl/cluster/openpif_coh.sv` 时
按下表接线。表的内容与 `../plan/m4_plan.md` §4.2(3)/§4.3 一致。

### 7.1 core ↔ cluster（C2）

| 方向 | 信号 | 位宽/语义 |
|---|---|---|
| core→cluster | `o_core_l2_req_valid[1:0]` / `req_pa[2*PAW-1:0]` / `req_type[5:0]` / `req_wdata[255:0]` / `req_wstrb[31:0]` / `req_pid[5:0]` | 即现有 `openpif_ciu → openpif_l2` 的 CIU 侧口 |
| cluster→core | `i_core_l2_req_ready[1:0]` | 每 bank 一位 |
| cluster→core | `i_core_l2_rsp_valid[1:0]` / `rsp_rdata[255:0]` / `rsp_last[1:0]` / `rsp_state[3:0]` / `rsp_err[1:0]` | `rsp_ready` 恒 1（L2 契约） |
| cluster→core | `i_core_snoop_req_vld/addr[PAW-1:0]/type[1:0]` | **C2-1 已落地**（只用 type=11 Invalidate） |
| core→cluster | `o_core_snoop_rsp_vld/rsp_hit/rsp_state[1:0]` | **C2-1 已落地**（`openpif_ciu` 真转发 L1D；不供数，`rsp_data` 留 C2-2） |
| core→cluster | `o_core_smpen`（`MSMPR.SMPEN`，R3S1 p157） | snoop 发送侧掩码 |
| 双向 | `core_dvm_req_*` / `core_dvm_ack` | **仍预留**（C2-2）：TLB / ICache / Sync 三类（R3S1 p135） |
| core→cluster | `o_core_st_vld/st_pa` + `i_core_coh_release` | **C2-1 已落地**：store 落 L2 事件 + L1D 冻结/释放；`i_core_cmo_*`/`o_core_cmo_done` 为 CMO 注入口 |
| core→cluster | `o_core_smpen` | **C2-1 已落地**：`MSMPR.SMPEN`（R3S1 p157） |
| core→cluster | `o_core_amo_req_vld` / `req_pa[PAW-1:0]` / `o_core_amo_req_cach` / `o_core_amo_abort` | **C2-2e 已落地**（§4.7.2）：AMO 令牌请求（电平，保持到 `o_done`）+ 「本笔写会产生广播」声明 + 放弃脉冲 |
| cluster→core | `i_core_amo_gnt` | **C2-2e 已落地**（§4.7.2）：独占授权电平；`SMPEN=0` 恒 1 |

### 7.2 cluster ↔ 外部（C2/C3）

| 组 | 信号 |
|---|---|
| ACE-NOSNOOP 扩展 | `arbar[1:0]`、`ardomain[1:0]`、`arsnoop[3:0]`、`awbar`、`awdomain`、`awsnoop[2:0]`、`rack`、`wack` |
| ACE 监听通道 | `i_pad_biu_acaddr[39:0]`、`acsnoop[3:0]`、`acprot[2:0]`、`crvalid/crready`、`cddata[127:0]/cdlast/cdvalid/cdready` |
| 低功耗 | `i_l2cache_flush_req`、`o_l2cache_flush_done`、`o_no_op`、`i_l2cache_init_disable` |
| 多 cluster 调试 | `i_tdt_dm_core_unavail[N-1:0]`、`i_tdt_dm_nextdm_base[31:0]`、跨 cluster `halt_req`/`resume_req` |

---

## 8 UNKNOWN、未实现与偏差登记

### 8.1 UNKNOWN（手册无定义 / 本阶段不做）

| ID | 项 | 手册只说到哪 | C1 处置 | 确认方法 |
|---|---|---|---|---|
| U-1 | 跨时钟域（`pad_cpu_apb_clk`、`tclk`） | INT p36 有 `pad_cpu_apb_clk`，未给同步策略 | C1 声明**单域**：cluster 无 CDC，`i_sys_apb_clk`/`tclk` 不引出 | C3 引入 `pic_clk`/`tclk` 时补 2FF/异步 FIFO，并在本文登记各级同步器 |
| U-2 | `pad_tdt_dm_core_unavail` / `nextdm_base` / 跨 cluster halt-resume | INT p45 列了信号，未给协议 | C1 不引出（`openpif_dm` 无对应端口） | C3 扩 DM 端口后一起接 |
| U-3 | PIC 读是否允许「一次读两个字」 | 手册未规定 PIC 的读粒度 | 固定读两个字；只有 claim 地址那一次有读副作用 | 新增有读副作用的 PIC 寄存器时复核（`openpif_smp_arb.sv` caution 4） |
| U-4 | 多 hart 下 `pprot` 的来源 | 手册把 `pprot` 交给 APB 主 | 取发起 hart 的 `o_priv` | 若将来 PIC 需要「按 hart」的权限（TEE），改为显式端口 |
| U-5 | L2 ECC 错误指示 | INT p44 `ciu_pad_async_abort_int` | C1 恒 0（私有 L2 无对外 ECC 指示） | C2 共享 L2 时由 `openpif_l2` 出 ecc_err 后接上 |
| U-6 | `pad_core(x)_lpmd_b` 的状态机 | INT p46 只给编码（00 低功耗/11 Normal） | C1 恒 `2'b11` | C3 与下电握手一起实现 |

### 8.2 偏差登记（有意的实现选择，与手册不完全一致）

| ID | 偏差 | 影响 | 备注 |
|---|---|---|---|
| **G-C1-1** | ~~每核私有 L2、**L1D 无监听**~~ → **C2-1** 已消除「L1D 无监听」（`openpif_coh` 广播写后失效 + CIU 真转发 + `MSMPR.SMPEN` 门控）；**C2-2（2026-11-13，as-built）** 再落地三条：① 4 核共享 1 个 2 bank L2（`openpif_cluster #(.SHARED_L2(1))` 默认开，L2 = 唯一一致性点，L1D 的 store 写穿到 L2）；② 严格 inclusive（L2 缺失分配前先经 `l2_inc_evict_*` 反标 → 序列器反向失效持有者）；③ snoop filter（`openpif_coh_l2` 的 presence 影子目录，64 项，容量不足/查不到就退化成全广播——只损性能不损正确性）；④ 跨核 LR/SC 全局监视器（行粒度 `PA[PAW-1:6]`，`o_rsv_clr` → 核 `i_core_rsv_clr_ext`）。**剩余**：`sfence.vma`/`fence.i`/`sync.*` 的 DVM **硬件广播**——核侧 DVM 端口（`plan/wiring_req/coh_c2.md` 批次 B）未落地，序列器已有完整 DVM 通路（单测 T5/T7 覆盖），cluster 侧暂 tie 0 | 共享 L2 形态下 Linux SMP 的关键路径（inclusive + snoop filter + LR/SC）已具备；**DVM 未接** ⇒ 跨核改页表/改代码后仍需软件逐核 `fence`（多核 Linux 的 `flush_tlb_mm` 会用 IPI 兜底，但 native DVM 通路缺） | 范围声明见 `spec/ip/scope.md §3.1`；序列见 §4.6；计划见 `plan/m4_plan.md §5.5.2` |
| D-C1-01 | 不引 `pad_core(x)_rvba`（复位向量用参数 `RESET_PC`） | 运行时改复位向量不可行 | 见 §3.2；C3 可在 core 加复位向量寄存器 |
| D-C1-02 | ~~C2 的 snoop/ACE 端口只在文档里预留~~ → **snoop 已于 C2-1 落地**（§7.1 的 snoop/CMO/SMPEN 三组已是 as-built）；ACE 与 DVM 仍预留 | C1 阶段无死逻辑；C2-1 只加了真正被消费的端口 | 见 §7 |
| D-C1-03 | `o_ciu_async_abort_int` 恒 0、`o_core_lpmd_b` 恒 Normal、`o_par_violation` 空接 | 三个信号在 C1 无真实来源 | 见 §8.1 U-5/U-6 |

### 8.3 本次一并修正的既有缺陷

| 缺陷 | 现象 | 修正 | 影响面 |
|---|---|---|---|
| `openpif_csr` 的 `mip_ext` 位号整体右移一位 | `i_irq_msip` 落在 mip[2]（规范是 bit3）、`meip` 落 bit10（规范 11）…，而仲裁/`mie`/`mip_sw` 全是规范位号 ⇒ **外部中断引脚从来不可能被仲裁到** | 改为 `{52'b0, meip, 1'b0, seip, 1'b0, mtip, 1'b0, stip, 1'b0, msip, 1'b0, ssip, 1'b0}` | 单核 38 例把 6 根 `i_irq_*` 全接 0，所以此前无人踩到；cluster 的 CLINT MSIP 唤醒因此才是可能的 |
| `mhartid` 读 0、写不抛异常 | 与 R3S1 p365 不符 | `i_hart_id` + `CSR_MHARTID` + M-only 门 | `m4_mhartid` 守住 |

---

## 9 实现取舍（【设计选择】）

| 编号 | 取舍 | 备选 | 为什么选它 |
|---|---|---|---|
| S-C1-1 | 仲裁粒度 = **整笔事务**（不拆 8 B beat） | 按 beat 交错 | 8 B 通道每通道单 outstanding，拆 beat 没有收益；整笔独占把「原子性」变成结构性质而不是时序巧合 |
| S-C1-2 | 轮转指针在**接收**时推进 | 在响应时推进 | 多拍事务（PIC 读 6 拍）期间到达的新请求不会打乱公平性 |
| S-C1-3 | PIC 读固定两字（8 B 原子窗口） | 只读所需那一个字 | 8 B 通道不带 size，无法知道请求者要哪个字；两字的代价是 2 拍 APB，可接受 |
| S-C1-4 | PIC 在 cluster 内 + 8 B 口径译码 | PIC 完全外置（只出 `ciu_pic_*`） | 决策 D-2 (a)：不依赖 SoC 提供地址译码，cluster 自成一体；多 cluster 时仍可把 PIC 提到上层 |
| S-C1-5 | 中断直连（无 2FF） | 每路 2FF | 单域；加同步器只会掩盖真实 CDC 问题并白送延迟 |
| S-C1-6 | `i_hart_id` 是**端口**而不是参数 | 参数 `HART_ID` | 集成手册要求 `pad_core(x)_hartid` 是 SoC 配置（运行时可改）；参数会在 4 个 hart 上产生 4 份例化差异，反而更难写 |
| S-C2-1 | 一致性 = **写后失效 + 存储器为唯一一致性点**（不做 cache-to-cache） | ① 完整 MESI + 数据供給；② 纯 snoop-inval（不回数据、不 flush L2） | ① 需要共享 L2（C2-2）；② 在私有 **write-back** L2 下不成立（读者会 miss 到陈旧存储器）。已批准（`D-M4-01` / 决策 `1-03`）：慢但可证正确 |
| S-C2-2 | shareable = **PMA 窗口**（`openpif_pma_sh`），不是 PTE 位 | 用 PTE `RSW[1]` | RISC-V 把 shareability 定义在 PMA 层；`RSW` 是本仓发明且要改 `openpif_lsu_m3`（A-154） |
| S-C2-3 | CMO 采用「**挂起即关该 bank 的 L1D 入口**」 | 只在 bank 恰好空闲时插入 | 后者会被持续不断的 L1D 请求（多核 poll 循环）永久饿死（实测卡在 `COH_TGT_FLUSH`） |
| S-C2-4 | 一致性广播**全局冻结所有核的 L1D**（`o_ld_release` 单根） | 只冻结发起核 | 单根更简单；广播窗口很短（每笔 ~百拍），且冻结只影响新请求、不影响 snoop/CMO 通路 |

---

## 10 与既有文档的接口

| 文档 | 关系 |
|---|---|
| `../plan/m4_plan.md` | 手册对账、C1/C2/C3 分步、风险表；本文是它的 C1 落地规格 |
| `../plan/m4_cluster_dm.md` | C2 的一致性协议细节（MESI 转移表、`openpif_coh` 事务表、AMO/LR-SC、DVM）；本文不重复 |
| `mas_pic.md` | PIC 的寄存器表与 APB 时序；本文只用它的端口 |
| `mas_dm.md` | DM 寄存器表与 core hook 清单；本文只做 per-hart 切片接线 |
| `mas_l2.md` / `mas_backend.md` | L2/CIU/BUSIF 的端口与契约；C1 不改，C2 才把 L2 提到 cluster |
| `architecture.md` | 层次图（本文 §1 的图已同步） |
| `assumptions.md` | 新增 A-CL1-01（C1 一致性范围）、A-CL1-02（mip_ext 位号修正） |
| `../spec/scope.md` | 「M4-C1：仅 non-shareable 页语义」的范围声明（§8.2 G-C1-1） |

---

## 11 需求表（REQ）

> 编号：本文件占用 `REQ-CLU-*` 与 `AC-CLU-*` 两个族（与 `mas_backend.md` 的 `REQ-BE-*` /
> `AC-CL-*`/`AC-CIU-*`/`AC-L2-*`/`AC-BIU-*` 不重号）。**`AC-CL-*` 属 backend，本文不续编。**
> 一条 REQ = 一条可独立验证的能力断言。「内容」列取自 §1–§7 的 as-built 描述。
> 与 backend 语义等价的能力（MESI/监听、DVM、LR/SC、inclusive+snoop filter、多 hart 与
> 中断路由）**不新建 REQ**，以「参见」行引用 backend 的 REQ/AC；本文只对 cluster 独有的
> 仲裁器、cluster 级总线面与 AMO 令牌机制建新 REQ。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-CLU-CLUSTER-01` | 拓扑：`N_HART` 个 `openpif_core` 各自维持「L1I/L1D → CIU → L2 → BUSIF → AXI8 桥」自包含通路，cluster 只在最外层 8 B 口汇聚；`SMPEN=0`/单 hart 配置下该通路逐拍与单核一致（单核零退化） | CLUSTER | `AC-CLU-01` |
| `REQ-CLU-CLUSTER-02` | 单时钟域：`i_pll_cpu_clk` 同域馈全部 hart + arb + PIC + DM，cluster 内无 CDC；每核复位 `core_rst_n[h] = i_rst_b & i_core_rst_b[h] & ~dm_hartreset[h]`，`o_dm_hartreset_n` 与 `o_dm_ndmreset_n` 按同一式导出 | CLUSTER | `AC-CLU-02` |
| `REQ-CLU-CLUSTER-03` | 中断同域直连：`openpif_pic_top` 的 `6×N_HART` 输出不经 2FF 直接驱动各核 `i_irq_{me,se,ms,mt,ss,st}`，且六路不串扰 | CLUSTER | `AC-CLU-03` |
| `REQ-CLU-CLUSTER-04` | `i_sys_cnt[63:0]` 是全系统唯一 64 bit 计时器：同源馈全部 hart 的 `i_mtime` 与 CLINT 的 MTIME/STIME 读数 | CLUSTER | `AC-CLU-04` |
| `REQ-CLU-CLUSTER-05` | 整表 CMO 的簇级互斥：`T_CMO` 且该 bank `wstrb[1:0]==3` 时同拍只放行编号最小的 hart（`cmo_first_oh`），受理者持令牌到自身响应末拍（`rsp_last`）；被挡者的请求有效性清零（不占 bank、不形成 ack 环）；非整表 CMO 不受影响 | CLUSTER | `AC-CLU-05` |
| `REQ-CLU-SMPARB-01` | 8 B 通道协议：每通道同一时刻仅 1 个未完成事务；`req_valid && req_ready` 同拍接收；读响应不早于接收后 1 拍；写无独立写响应；`wstrb[i]` 对应 `addr+i` 且 `addr` 恒 8 B 对齐；`wstrb==0` 的空写无任何副作用 | SMPARB | `AC-CLU-06` |
| `REQ-CLU-SMPARB-02` | 事务级原子性：从接收到响应（读）/副作用完成（写）期间锁住发起 hart，`o_h_req_ready` 除持锁者外恒 0；仲裁器不提供请求 FIFO，每 hart 排队深度 = 1 | SMPARB | `AC-CLU-07` |
| `REQ-CLU-SMPARB-03` | 公平与释放：授权选择为环形轮转且 `rr_ptr` 在**接收**时推进（无饥饿）；写事务被存储器接收后立即释放授权；授权不可抢占、无超时分支 | SMPARB | `AC-CLU-08` |
| `REQ-CLU-SMPARB-04` | PIC 窗口译码与字节语义：命中 `PLIC_BASE..+SIZE` 或 `CLINT_BASE..+SIZE` 的访问不发 8 B 通道而就地折到 PIC 的 APB 从口；读固定读 `addr` 与 `addr+4` 两字并返回 `{word@addr+4, word@addr}`；写按 `wstrb[3:0]`/`wstrb[7:4]` 写 0/1/2 个字；`pslverr` 由 `o_pic_slverr` 观测；`pprot` 取发起 hart 特权（`3→2'b11 / 1→2'b01 / 其他→2'b00`） | SMPARB | `AC-CLU-09` |
| `REQ-CLU-SMPARB-05` | 拍数上界：存储器读 2 拍、存储器写 1 拍、PIC 读 6 拍、PIC 写 2 拍（单字）/4 拍（双字） | SMPARB | `AC-CLU-10` |
| `REQ-CLU-L2ARB-01` | 每 bank 单飞：`busy_q[b]=1` 期间该 bank 不再受理任何 hart 的请求（`o_req_ready[h][b]=0`） | L2ARB | `AC-CLU-11` |
| `REQ-CLU-L2ARB-02` | 响应恰好一次且不丢末拍：受理时按 type 判 `exp_q[b]`，需响应的事务只在 `rsp_valid && rsp_last` 才释放 bank 并把响应回投 `src_q[b]`；不产生响应的事务（`T_WB`、NC 写）在受理当拍释放 | L2ARB | `AC-CLU-12` |
| `REQ-CLU-L2ARB-03` | 切片契约：`type`/`pid` 每 hart 6 bit（2 bank × 3 bit），`pa`/`wdata`/`wstrb` 每 hart 展平；任一处切片 MUST 先选 hart 再选 bank，`o_acc_*` 同规矩 | L2ARB | `AC-CLU-13` |
| `REQ-CLU-L2ARB-04` | 公平与不可抢占：`rr_q[b]` 在受理时推进、环形优先无饥饿；bank 只有「响应末拍」或「复位」两条释放路径，无 timeout 分支 | L2ARB | `AC-CLU-14` |
| `REQ-CLU-COHL2-01` | store 写前失效广播：目标集 = (`SMPEN` & `~writer`) ∩ presence；presence 查不到该行时退化为「全部 SMPEN 核」（保守超集兜底不可删）；目标 L1D 被冻结到全 ack，`o_ld_release[h]` 逐 hart 放开 | COHL2 | `AC-CLU-15` |
| `REQ-CLU-COHL2-02` | inclusive 反标：L2 驱逐（`l2_inc_evict_vld/pa`）只发给该行的 presence 持有者，无表项不发；L2 bank 停在 `S_INCD` 直到 `o_evict_ack[b]`；反标 MUST 先于新行落盘；evict 优先于启动 store 广播 | COHL2 | `AC-CLU-16` |
| `REQ-CLU-COHL2-03` | presence 影子目录（64 项）记账：FILL/PF 置位、store 广播完成后收敛为 `{writer}`、evict 完成后清表项、容量不足/分配失败不建半张表（退化为全广播） | COHL2 | `AC-CLU-17` |
| `REQ-CLU-COHL2-04` | 跨 hart AMO 全局原子性（`SMPEN=1`）：N 个 hart 各 M 次对同一 cacheable+shareable 地址 `amoadd` 后，终值 = N×M×inc、各 hart 观察到的旧值多重集恰为 `{0..N×M-1}`、全部完成后任一路回读 = N×M×inc | COHL2 | `AC-CLU-18` |
| `REQ-CLU-COHL2-05` | 令牌规则：赢家 = 编号最小的合格请求者；**不做全静默**；资格过滤排除「本 hart 同行在飞/同拍 store 事件」；`admitted` 门使令牌内的第 1 笔立即放行、第 2 笔起等尾判据；尾判据 = 本笔写广播的 `C_FIN`（`expect_wb=0` 时不等）；`abort` 当拍释放；`SMPEN=0` 的 hart 组合直通放行 | COHL2 | `AC-CLU-19` |
| `REQ-CLU-COHL2-06` | 可观测性：token 持有者（`o_amo_own`）、每 hart 授予次数（`o_amo_gnt_cnt`）、序列器状态（`o_amo_state`）、一致性忙碌/状态/失效计数/广播计数（`o_coh_busy/o_coh_state/o_coh_inval_cnt/o_coh_bcast_cnt`）必须可由 TB/断言直接读取 | COHL2 | `AC-CLU-20` |
| `REQ-CLU-LSU3-01` | `SMPEN=0`（或 `SHARED_L2=0`）时 LSU 完全不进 `LS_AMO_ACQ`：状态、拍数、`o_done` 时序与 as-built 逐拍一致；`LS_AMO_ACQ` 期间不访问 L1D（等待者不持任何 L1D 事务） | LSU3 | `AC-CLU-21` |
| `REQ-CLU-LSU3-02` | 异常路径：RMW 遇访问错误时 `o_exc` 与 `o_done` 同拍，若此时持令牌则同时发 `o_amo_abort` 单拍并清 `amo_tok_q`（令牌当拍可再授予） | LSU3 | `AC-CLU-22` |
| `REQ-CLU-COH-01` | C2-1 回退路径的一致性序列：发起核 L2 按行 `CLNINV(2)`（MUST NOT 用整表 `FLUSH(3)`）→ 其余 `SMPEN` 核 L2 按行 `CLNINV` → 逐核 L1D `snoop(11)` 并等 ack → 全 ack 后释放发起核 L1D；参与条件 `pma_sh(pa) && !pma_nc(pa) && !pma_so(pa)`，`SMPEN=0` 整笔跳过 | COH | `AC-CLU-23` |
| `REQ-CLU-CLUSTER-06` | 行级 CMO 的簇级受理：`T_CMO` 且非整表（`wstrb[1:0] != 3`）的行级 clean / clean+invalidate / invalidate 在簇级只占 **1 个 L2 bank、恰好 1 次响应**，且不参与整表 CMO 的簇级互斥令牌（`cmo_tok_*` 不被持有、请求不被清零）；三类操作的下发编码与作用域由 L1D 执行（`REQ-MEM-L1D-06`：clean=写回、clean+invalidate=写回后失效、invalidate=只失效），cluster 只保证受理、响应计数与不额外串行化其它 hart | CLUSTER | `AC-CLU-24` |
| 参见 `REQ-BE-CIU-01` | MESI 状态机、2 路监听缓冲、监听数据旁路——本文件 §4.6 只负责把 snoop 送达各核 CIU/L1D 并聚合 ack，协议语义与判据归 backend | COHL2 | `AC-CIU-01`、`AC-CIU-02`、`AC-CIU-03` |
| 参见 `REQ-BE-CIU-02` | TLB/ICache 广播与 DVM（`sfence.vma`→TLB-ALL、`fence.i`→PICI、`sync`→SYNC）——本文件 §4.6 的 DVM 通路是其 cluster 侧落点 | COHL2 | `AC-CIU-04`、`AC-CIU-07` |
| 参见 `REQ-BE-CIU-03` | LR/SC 全局监视器——本文件 §4.6 只加「store 广播完成拍发 `rsv_clr` 单拍」的外部清保留接线 | COHL2 | `AC-CIU-05`、`AC-CIU-06` |
| 参见 `REQ-BE-L2-04` | Inclusive 与 snoop filter 的协议侧定义——本文件 §4.6 提供簇级实现（反标路由 + presence 目录），判据以 `AC-L2-07` 为准 | COHL2 | `AC-L2-07` |
| 参见 `REQ-BE-CL-01` | 多 hart、共享 L2、6 路中断按 (hart, 模式) 分发、`mhartid` 回读一致——本文件 §1.1/§2/§3 是其 C1 落点，字段级判据归 backend | CLUSTER | `AC-CL-01`、`AC-CL-02`、`AC-CL-03` |
| 参见 `AC-CIU-08` | `SMPEN=0` 时不向该核发 snoop——本文件在 `tgt_mask` 里以 `i_smpen` 求交，门控点不同、语义相同 | COHL2 | `AC-CIU-08` |

## 12 验收条件（AC）

> 「来源」列只引用本文已登记的手册/集成手册出处（R3S1 PDF p88/p91/p135/p155–157/p365、
> INT p36/p44/p45/p54，集成手册表 4.2/4.5/4.7/4.8）或本文自身章节。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-CLU-01` | 拓扑与单核零退化 | `N_HART=1` 时 `openpif_cluster` 的 8 B 口时序、拍数与 `openpif_core` 逐一相同；`N_HART=4` 时每 hart 的 L2/BUSIF/桥实例独立，只有 8 B 口进仲裁器 | R3S1 PDF p88（4 核共享 L2 的手册要求，本文按 §8.2 G-C1-1 分阶段落地）、MAS §1 |
| `AC-CLU-02` | 单域时钟/复位 | `core_rst_n[h]` 在 `i_rst_b` 与 `i_core_rst_b[h]` 同时为 1 且 `dm_hartreset[h]=0` 后才释放；`i_rst_b` 先于任一 `i_core_rst_b` 上升时无亚稳态传播；cluster 内无 2FF/异步 FIFO | INT p36、p54、MAS §2 |
| `AC-CLU-03` | 中断直连不串扰 | 单根 `i_pic_src[k]` 拉高，只有对应 (hart, 模式) 的 `i_irq_*` 变化，其余 5×N-1 根保持 0；`o_irq_*` 到 `i_irq_*` 延迟为 0 拍（同域） | INT p44、MAS §2 |
| `AC-CLU-04` | 计时器单源 | 把 `i_sys_cnt` 改成任意单调序列，各 hart 的 `rdtime`/CSR `time` 与 CLINT 的 MTIME/STIME 读数逐拍相同 | R3S1 PDF p44（INT p44 `pad_cpu_sys_cnt`）、MAS §3.1 |
| `AC-CLU-05` | 整表 CMO 互斥 | 4 hart 同拍发起 `dcache.ciall`（`T_CMO` + `wstrb[1:0]=3`）：只有编号最小的 hart 的请求进 bank，其余请求有效性为 0；令牌保持到该 hart 的 `rsp_last`；全部完成后无 bank 停在 `S_NCR`/`COH_TGT_FLUSH`，无 `flush_hold` 永久为 1 | MAS §4.6（用户实测死锁场景的回归） |
| `AC-CLU-06` | 8 B 协议六条 | ①并发两笔请求时只有一笔被接收；②`valid&&ready` 同拍即接收；③读响应相对接收 ≥1 拍；④写无独立响应；⑤`wstrb[i]` 命中 `addr+i`、非 8 B 对齐的 `addr` 不被发出；⑥`wstrb==0` 的写不改变存储器内容且不产生 PIC 副作用 | MAS §4.1、MAS §4.3 |
| `AC-CLU-07` | 事务独占与深度 1 | 4 hart 持续请求期间，`o_h_req_ready` 恒为 one-hot 或全 0（不出现多位同时为 1）；持锁 hart 的响应回投该 hart；同一 hart 的第二笔请求在首笔完成前不被接收 | MAS §4.1.1 A-1/A-2，单元用例 C3 |
| `AC-CLU-08` | 轮转公平与释放 | 4 hart 同时请求 40 笔，各得 10 笔且严格按 `(last+1)%N` 轮转；写事务在 `ST_MEM_REQ` 被接收后同一拍进 `ST_IDLE`；`no_ready`/`no_rsp` 注入下通道永久持有（看门狗 `MAX_WAIT=200` 判死锁），证明无超时抢占 | MAS §4.1.1 A-3/A-4/A-5、MAS §4.2 |
| `AC-CLU-09` | PIC 窗口与字节语义 | 命中 PLIC/CLINT 窗口的 8 B 读产生两次 APB 读（`addr`、`addr+4`）且返回拼装值；单字写只产生一次 APB 写；跨窗口的两字写产生两次；`pslverr` 在 `o_pic_slverr` 可见且不进入 8 B 响应；M/S/U 三种发起 hart 的 `pprot` 分别为 `2'b11/2'b01/2'b00` | MAS §4.3、集成手册 §7.2 |
| `AC-CLU-10` | 拍数 | 存储器读 = 2、存储器写 = 1、PIC 读 = 6、PIC 写 = 2（单字）/4（双字），逐项用计数器断言 | MAS §4.4 |
| `AC-CLU-11` | 每 bank 单飞 | bank b 的 `busy_q=1` 期间向该 bank 发请求，`o_req_ready[h][b]` 恒 0 且无新请求进入 L2 | MAS §4.6.1 L-1 |
| `AC-CLU-12` | 响应恰好一次 | 每笔需响应的事务在 `rsp_valid && rsp_last` 后 bank 才释放、响应恰好回投一次；`T_WB`/NC 写在受理当拍释放且不期待响应（含 `T_FILL` 被误判为 `T_WB` 的负向注入必须红） | MAS §4.6.1 L-2（含 2026-11-13 实测反例） |
| `AC-CLU-13` | 切片契约 | 4 hart × 2 bank 的 `type`/`pid` 全组合扫描：每个 bank 读到的 type 等于该 hart 该 bank 的输入；`pa/wdata/wstrb` 按 hart 展平无串位 | MAS §4.6.1 L-3 |
| `AC-CLU-14` | 公平与不可抢占 | N 笔等长事务按环形顺序受理；单笔事务中途不换 hart；无释放超时分支 | MAS §4.6.1 L-4/L-6 |
| `AC-CLU-15` | 广播目标集 | `SMPEN=0` 的核不出现在 `tgt_mask`；presence 无表项时广播给全部 `SMPEN` 核；全 ack 前发起核 `o_ld_release=0`，全 ack 后同拍放开 | R3S1 PDF p157（`SMPEN`）、MAS §4.6 |
| `AC-CLU-16` | 反标顺序 | 注入 L2 驱逐：持有者收到 snoop/inval，bank 在 `S_INCD` 等到 `o_evict_ack`；反标完成前新行不得落盘；同拍有 evict 与 store 时 evict 先赢 | R3S1 PDF p92（inclusive）、MAS §4.6 |
| `AC-CLU-17` | presence 记账 | fill 后表项置位；store 广播完成后表项收敛为 `{writer}`；evict 完成后表项清 0；表满时新行不建半张表且行为退化为全广播（功能仍正确） | MAS §4.6 |
| `AC-CLU-18` | AMO 不变量 | `m4_amo_coh`（4 hart × 100）：X 终值 = 400、4 hart 旧值之和 = 79800、hart1 回读 = 400、旧值平方和 = 21253400，全部 PASS + signature MATCH | MAS §4.7 的 @spec-invariant、MAS §4.7.7 |
| `AC-CLU-19` | 令牌规则 | 令牌持有者单一时 `o_amo_own` one-hot；同一令牌内第 1 笔立即授予、第 2 笔在上一笔 `C_FIN` 后才授予；`abort` 当拍释放；`SMPEN=0` 的 hart 的 `i_core_amo_gnt` 恒 1；**判别力**：`o_amo_gnt = i_amo_req_vld`、`amo_tail_done=1` 两种注入必须 FAIL | MAS §4.7.4 H1–H11、MAS §4.7.7 注入表 |
| `AC-CLU-20` | 可观测性 | 上述观测端口在 4 hart 用例中可读且数值自洽（`o_amo_gnt_cnt[h]=100`、`o_amo_state` 在 IDLE/HELD/DRAIN 间迁移、`o_coh_inval_cnt` 随广播递增） | MAS §4.5.5、MAS §4.7.7 |
| `AC-CLU-21` | `SMPEN=0` 零回归 | `m2_amo`（单核）：PASS + MATCH，且 trace 中不出现 `LS_AMO_ACQ`；等待期间 L1D 端口无请求（`o_l1d_req_valid` 恒 0） | R3S1 PDF p157、MAS §4.7.3 |
| `AC-CLU-22` | 异常中止 | 构造 RMW 访问错误：`o_exc` 与 `o_done` 同拍，`o_amo_abort` 单拍脉冲宽度 = 1 拍，下一笔 AMO 可立即获得令牌（无残留持有） | MAS §4.7.3 第 5 步、MAS §4.7.7 T16 |
| `AC-CLU-23` | C2-1 序列 | `SHARED_L2=0`：单笔跨核 store 完成后，其余核读到新值；L2 收到的 CMO 子操作为 `CLNINV(2)` 而非 `FLUSH(3)`；NC/Device/非 shareable 地址不触发广播；`m4_coh_mp/m4_coh_sb` 拍数落在数千量级（非整表 flush 的数十万） | MAS §4.5.1–§4.5.4、MAS §4.5.2 拍数行 |
| `AC-CLU-24` | 行级 CMO 受理与响应 | 单 hart 依次执行 `dcache.cva`（clean）、`dcache.civa`（clean+invalidate）、`dcache.iva`（invalidate）各 ≥1 例：每笔在 L2 侧只出现在 1 个 bank、恰好 1 次响应（`rsp_last` 后该 bank 释放）；`civa` 之后同址 load 读到写回后的新值，`iva` 在 L2/存储器侧不产生该行的写事务；4 hart 并发对不同行做行级 CMO 全部完成且无死锁（整表 flush 才需 `cmo_tok_*`） | MAS §4.6、MAS §4.6.1 L-1/L-2/L-5；MAS §6（`REQ-MEM-L1D-06` 的 op 语义） |

### 未决（不进 REQ）

| 项 | 为什么不能成为需求 |
|---|---|
| U-1 跨时钟域（`pad_cpu_apb_clk`、`tclk`，§8.1） | 手册只列信号未给同步策略，C1 声明单域、端口不引出 ⇒ 无实现可验收 |
| U-2 `pad_tdt_dm_core_unavail` / `nextdm_base` / 跨 cluster halt-resume（§8.1） | 端口未引出、协议未定义，无判据 |
| U-3 PIC 读是否允许一次读两个字（§8.1） | 手册未规定读粒度；本文固定读两字，属实现选择，其正确性已并入 `AC-CLU-09` 的能力验收而非独立需求 |
| U-4 多 hart 下 `pprot` 的来源（§8.1） | 手册把 `pprot` 交给 APB 主；「取发起 hart 特权」是实现选择，已并入 `AC-CLU-09` |
| U-5 L2 ECC 错误指示 `o_ciu_async_abort_int`（§8.1） | C1 恒 0、私有 L2 无对外 ECC 指示 ⇒ 无真实来源可判 |
| U-6 `pad_core(x)_lpmd_b` 状态机（§8.1） | 手册只给编码（00/11），C1 恒 `2'b11` ⇒ 状态机不在范围内 |
| D-C1-01 不引 `pad_core(x)_rvba`（§8.2） | 复位向量为 elaboration 期参数，未落寄存器 ⇒ 「运行时改复位向量」不可验收 |
| 上下电/flush 握手（`l2cache_flush_req/done`、`no_op`，§3.2） | 不落地（C3），无端口即无判据（该能力已由 backend `REQ-BE-CL-02` 定义） |
| ACE 监听通道与外部 ACE 主口（§7.2） | C2/C3 预留，未接 ⇒ 只能登记接口形状，不能作为需求 |
| AMO 与普通 store 的同址线性化（§4.7.5 残留风险） | 需要「行所有权」状态（MESI/目录锁），本设计一致性点无所有权 ⇒ 已知不满足，登记于 A-218 与 `memory_model.md`，不得写成需求 |
| NC/Device 段 AMO 的跨核原子性（§4.7.5） | `expect_wb=0` ⇒ 不等写落地；R3S1 未要求 I/O 区 AMO 原子，属已知边界 |
| `SMPEN` 混用的软件约束（§4.7.5） | 「一致性域内 `SMPEN` MUST 一致」是软件契约（A-218），硬件无法强制、无法验收 |
| 本文 §8.2 G-C1-1 与 §4.6 关于 DVM 接线的表述冲突 | §4.6 记「C2-2d 已接线，`m4_coh_dvm` PASS 5702 + MATCH」，§8.2 的该行仍写「DVM 未接」——文档内部不一致，判据按 §4.6（有实测）执行，冲突待文档修订后消失，故不新建 REQ（能力判据已在 backend `AC-CIU-04/07`） |
| 与 backend 的重叠关系 | MESI/监听/旁路（`REQ-BE-CIU-01`）、DVM（`REQ-BE-CIU-02`）、LR/SC（`REQ-BE-CIU-03`）、inclusive+snoop filter（`REQ-BE-L2-04`）、多 hart/中断路由/`mhartid`（`REQ-BE-CL-01`）由 backend 定义并验收；本文只补 cluster 独有的仲裁器、8 B 总线面、整表 CMO 互斥与 AMO 令牌机制，避免同一能力在两处各写一套判据 |
