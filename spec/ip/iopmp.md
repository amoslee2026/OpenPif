---
title: OpenPif IOPMP 子集规格（SoC 侧总线主设备保护，寄存器表以 RTL 为准）
type: composite
purpose: spec
status: draft
version: 0.3.0
created: 2026-12-05
updated: 2026-12-05
audience: both
direction: both
tags: [spec, iopmp, pmp, security, dcp, axi, zone]
related_docs:
  - memory_model.md
  - zone.md
  - ip_list.md
  - ../../spec/design/prd.md
section_meta: []
---

# OpenPif IOPMP 子集规格

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看状态（RTL/TB 已入 main；原 `t/iopmp` 930a74c89 已回收） | §1.1 |
| 查与 PMP 的层级关系 | §1.2 |
| 查 v1 未实现清单 | §1.3 |
| 查手册对 IOPMP 的要求与挂载方式 | §2.1 |
| 查本 IP 的端口、参数与约束 | §2.2 §2.3 |
| 查寄存器表（偏移/位域/复位值） | §3.1 |
| 查规则检查算法与违规定级 | §3.2 |
| 查错误上报、响应与中断 | §3.3 |
| 查时序与配置流程 | §3.4 |
| 查验收判据与 TB 覆盖 | §3.5 |
| 查未决项（SoC 例化 / PLIC 源 / 兼容性映射） | §3.6 |

## 1 范围、状态与层级

### 1.1 状态口径

| 标记 | 含义 |
|---|---|
| **as-built** | RTL 已落地并有单元 TB；本文 as-built 指 **main 当前版本**（原分支 `t/iopmp` tip `930a74c89`，经合并提交 `26c975c40` 入 main；分支/worktree 已回收） |
| **planned** | 接口/判据已定，RTL 未落地或未并入 main |
| **not-supported** | 明确不做，给理由 |

**落地状态**：

| 项 | 状态 | 证据 |
|---|---|---|
| RTL（pkg/regs/check/axi/top 5 文件） | **as-built（main 当前版本）** | `rtl/soc/iopmp/openpif_iopmp_{pkg,regs,check,axi,top}.sv` |
| 单元 TB | **as-built**（owner 报告 63 checks PASS） | `verification/tb/unit/iopmp/tb_iopmp.sv`（10 个 phase）+ `run.sh`（Verilator）；证据目录 `logs/wt-evidence/iopmp/` 已随 worktree 回收、未入库，结果见 owner 回包 |
| 并入 `main` | **已合并** | 合并提交 `26c975c40`；main 当前版本含最终修复；SoC 顶层仍未例化 |
| SoC 例化 | **planned** | `rtl/soc/openpif_soc.sv` 未引用 IOPMP；集成点见 §3.4 |
| hart 侧保护 | **as-built** | PMP/ePMP 16 项（`rtl/csr/openpif_pmp.sv`） |

寄存器表的**唯一数值来源**是 `rtl/soc/iopmp/openpif_iopmp_pkg.sv`；本文与 RTL 冲突时以 RTL 为准。

### 1.2 与 PMP 的层级关系

| 维度 | PMP/ePMP（as-built，核内） | IOPMP（本 IP，SoC 侧） |
|---|---|---|
| 位置 | hart 内 CSR + 检查端口 | master 与 fabric 之间（`c_*` 接 master、`m_*` 接 fabric） |
| 保护对象 | 本 hart 的取指/load/store/PTE 走查 | 外部 master（DMA / 外设）的 AXI4 读写 |
| 地址 | 物理地址 | 物理地址（不做翻译） |
| 配置者 | M 模式（CSR 写） | M 模式经 AXI4-Lite 配置从口 |
| 条目 | 16 项、4 KiB 粒度、NA4 不支持（收敛为 OFF） | 16 项（默认 4 MD × 4）、4 KiB 粒度、OFF/TOR/EXACT4K/NAPOT |
| 失败后果 | 访问异常（cause 5/7）送 hart | 本地错误响应（DECERR/SLVERR），不向下游转发 |

两者**不重叠、不互相替代**：PMP 是 RISC-V 架构面，IOPMP 是平台件（`REQ-SEC-004` / IP-26）。
同一笔 master 访问只经 IOPMP；hart 自身访问只经 PMP。

### 1.3 v1 未实现清单（RTL 头注释口径）

| 项 | 状态 | 说明 |
|---|---|---|
| 多级 MD / SMD（HWCFG 层级） | not-supported | `HWCFG0` 只给单级字段 |
| SRCMD 完整表（`SRCMD_EN`/`SRCMD_PERM`） | not-supported | 用 `MD` 寄存器（source→MD 直接映射）+ 条目 `EN` 位图代替 |
| 每 source 独立 R/W 位图 | not-supported | 只有条目级 R/W/X |
| 静态索引表 / `MDLOCK` | not-supported | 只有 `CFG.lock`、`ERRCFG.lock`、条目 `L` |
| stall / 异步违规上报（`MDSTALL`/`ERRREACT`） | not-supported | 违规即本地错误响应，不背压 |
| ACE snoop / 一致语义 | not-supported | 只做地址/权限过滤 |

## 2 手册要求与挂载

### 2.1 手册要求（R3S1 §9.3.1）

| 项 | 手册结论 | 出处 |
|---|---|---|
| 定义 | 总线上的其他主设备同样需要保护；外设需增加 IOPMP | PDF p105（printed 78） |
| 连接方式 1 | 请求端：每个主设备与总线之间一个 IOPMP，互不共享 | PDF p106（printed 79）图 9.4 |
| 连接方式 2 | 目标端：需每笔请求带 Master ID | PDF p106 图 9.5 |
| 厂商选择 | 请求端挂载 | PDF p106 图 9.6 |
| DCP | DCP 口不内建保护，须由接在该口的 master 外接 IOPMP | PDF p107（printed 80）、图 9.7 |

**项目决策**：按**请求端**实现（与图 9.4/9.6 一致），一个实例保护一个主设备接口；
`src_id_i` 由该端口常量驱动（一端口一 source）。

### 2.2 端口与结构

```text
 master AXI4 主口 ──► c_*  [openpif_iopmp_axi]  m_* ──► fabric
                              │        │
                              │        └─ viol_o（单拍，写优先）→ regs
                              └─ openpif_iopmp_check（握手当拍求值）
 配置互连 ──► s_*（AXI4-Lite 32 bit 从口）──► openpif_iopmp_regs
```

| 端口组 | 方向 | 说明 |
|---|---|---|
| `c_ar*`/`c_r*`/`c_aw*`/`c_w*`/`c_b*` | in/out | 被保护 master 侧（AXI4 从端），含 `c_arprot[2:0]`/`c_awprot[2:0]`、`c_ardomain` |
| `m_ar*`/`m_r*`/`m_aw*`/`m_w*`/`m_b*` | out/in | fabric 侧（AXI4 主端） |
| `s_aw*`/`s_w*`/`s_b*`/`s_ar*`/`s_r*` | — | 配置面 AXI4-Lite，12 bit 字节地址、32 bit 数据 |
| `src_id_i` | in | source 编号（一端口一个常量） |
| `irq_o` | out | 违规中断（电平，`ERRCFG.ie` 使能） |
| `clk`/`rst_n` | in | 与所在 fabric 同域 |

### 2.3 参数与约束

| 参数 | 默认 | 语义 |
|---|---|---|
| `ADDR_W` | 40 | 物理地址宽；条目 `ADDR`/`MDCFG` 存 `PA[ADDR_W-1:8]` |
| `DATA_W` | 64 | 数据宽 |
| `ID_W` | 4 | AXI ID 宽 |
| `MD_NUM` | 4 | MD 数 |
| `ENTRY_PER_MD` | 4 | 每 MD 条目数 |
| `SRC_N` | 8 | source 数 |
| `ENTRYNUM` | `MD_NUM*ENTRY_PER_MD` = 16 | 条目总数（只读寄存器） |

约束（越界不报错但不保证正确，集成方负责）：

- `ADDR_W ∈ [32, 40]`（key 塞进 32 bit）；
- `SRC_N ≤ 8`（`MD` 是单 32 bit 字，4 bit/source）；
- `MD_NUM ≤ 12`（`MDCFG` 占 `0x040..0x0FF`，条目表从 `0x100` 起）；
- `MD_NUM*ENTRY_PER_MD ≤ 64`（`ERRINFO.ent` 6 bit）。

## 3 RTL 规格（以 pkg / top 为准）

### 3.1 寄存器表

| 偏移 | 名称 | 属性 | 复位 | 位域 |
|---|---|---|---|---|
| `0x000` | `VERSION` | RO | `0x0001_0000` | `{vendor=0, major=1, minor=0}` |
| `0x004` | `CFG` | RW | `0x0` | `[0]` en（0=旁路，1=检查）、`[1]` lock（冻结配置） |
| `0x008` | `ENTRYNUM` | RO | `MD_NUM*ENTRY_PER_MD` | 条目总数 |
| `0x00C` | `HWCFG0` | RO | `0x2808_0404`（默认参数） | `[7:0]` MD_NUM、`[15:8]` ENTRY_PER_MD、`[23:16]` SRC_N、`[31:24]` ADDR_W |
| `0x010` | `ERRCFG` | RW | `0x0` | `[0]` ie、`[1]` lock、`[2]` resp（0=DECERR，1=SLVERR） |
| `0x014` | `ERRINFO` | RO/W1C | `0x0` | `[0]` v、`[1]` type（0=R，1=W）、`[3:2]` cause、`[9:4]` ent、`[13:10]` md、`[21:14]` src |
| `0x018` | `ERRADDR` | RO | `0` | 出错事务起始地址 `[31:0]` |
| `0x01C` | `ERRUPPER` | RO | `0` | `PA[ADDR_W-1:32]` |
| `0x020` | `MD` | RW | `0` | `[4*src +: 4]` = 该 source 的 MD 号（source 0..7） |
| `0x040 + 4m` | `MDCFG[m]` | RW | `0xFFFF_FFFF` | MD m 的 TOR 上界，key = `PA[ADDR_W-1:8]` |
| `0x100 + 16i` | `ENTRY[i]` | RW | 全 0 | 见下：`+0 CFG`、`+4 ADDR`、`+8 EN`、`+0xC RSVD` |

条目 `ENTRY[i]` 子字段（`i = md*ENTRY_PER_MD + j`）：

| 偏移 | 字段 | 位域 | 复位 | 语义 |
|---|---|---|---|---|
| `+0x0` | `CFG` | `[0]` R、`[1]` W、`[2]` X、`[4:3]` A、`[7]` L | 0 | A：0=OFF、1=TOR、2=EXACT4K、3=NAPOT；L=1 冻结该条目 |
| `+0x4` | `ADDR` | `PA[ADDR_W-1:8]` | 0 | NAPOT/EXACT4K 为基址、TOR 为上界 |
| `+0x8` | `EN` | `[SRC_N-1:0]` | 0 | 该条目适用的 source 位图 |
| `+0xC` | `RSVD` | — | — | 保留（RAZ/WI） |

配置面：AXI4-Lite 32 bit，字节偏移寻址；未实现偏移读 0、写忽略（不报错）。

**命名口径（`930a74c89` 起）**：A=2 的符号是 **`EXACT4K`**，语义为「`PA[ADDR_W-1:8]`
相等 = 精确 4 KiB」，**不是** RISC-V PMP/规范里 NA4 的「4 字节」——两者编码同为 2、
粒度不同，RTL 注释已写明，对外文档必须保留这句区别。

#### 3.1.1 与 IOPMP 1.0 规范命名的映射（项目决策）

本 IP 是自定子集，寄存器名与 IOPMP 1.0 文本不同；下表给出对应关系（供宣称兼容性时逐项核对）：

| IOPMP 1.0 概念 | 本 IP 实现 | 差异 |
|---|---|---|
| `SRCMD_EN(h)` + `SRCMD_PERM(h)`（每 source 的 MD 位图与每 MD 权限） | `MD` 寄存器（source→MD，4 bit/src）+ 条目 `EN` 位图 + 条目级 R/W/X | **无** per-source 权限位图；权限只在条目上 |
| `MDCFG(m)` | `MDCFG[m]`（TOR 上界，4 KiB key） | — |
| `ENTRY_ADDR(n)` / `ENTRY_CFG(n)` | `ENTRY.ADDR` / `ENTRY.CFG` | — |
| `MDLCK` / `MDCFGLCK` | `CFG.lock`（全局冻结） | 无逐 MD 锁 |
| `ENTRYLCK` | 条目 `CFG.L` | 每条目一位 |
| `ERR_CFG` | `ERRCFG`（ie/lock/resp） | 少 `stall`/`reaction` 位 |
| `ERR_REQINFO` / `ERR_INFO` | `ERRINFO`（v/type/cause/ent/md/src） | 单寄存器承载 |
| `ERR_REQADDR` / `ERR_REQADDRH` | `ERRADDR` / `ERRUPPER` | — |
| `STALLD` / `MDSTALL` / `ERRREACT` | **not-supported** | 违规即错误响应 |
| `SMD` / 多级 `HWCFG1/2` | **not-supported** | 单级，仅 `HWCFG0` |
| `IMPLEMENTATION` / `SRCMD_TABLE` | **未实现** | 读 0/忽略 |

### 3.2 规则检查算法

每笔 AR/AW 在**握手当拍**求值一次，覆盖整段 `[addr, addr + (len+1)<<size)`；
WRAP/FIXED 用同一上界做保守检查（可能多拒，不会漏检）。检查顺序：

1. **旁路**：`CFG.en=0` ⇒ 放行，`cause=NONE`（复位态即旁路）。
2. **source → MD**：取 `MD[4*src +: 4]` 得 MD 号 m。
3. **MD 归属（TOR 链）**：`MDCFG` 为全 1 时全部地址归最后一个 MD；区域 m 为
   `[MDCFG[m-1], MDCFG[m])`，`MDCFG[-1]=0`。地址不落在 m 的区域 ⇒ **拒绝**，
   `cause=MD`（越域）。
4. **条目匹配**：在该 MD 的 `ENTRY_PER_MD` 个条目内按 j 升序找**首个命中**：
   - `A=OFF` 跳过；
   - `A=TOR`：`[上一同级条目 ADDR, 本条目 ADDR)`，`j=0` 时下界 0；
   - `A=EXACT4K`：key 相等（4 KiB 精确）；
   - `A=NAPOT`：按低位全 1 掩码区间；
   - 该条目 `EN[src]=0` 不参与匹配。
   起止 4 KiB key 必须落在**同一条目**内（跨条目 ⇒ 拒绝）。
5. **权限**：写查 `CFG.W`，`AxPROT[2]=1`（instruction）查 `CFG.X`，其余查 `CFG.R`；缺失 ⇒ 拒绝，
   `cause=PERM`。
6. **无命中** ⇒ 拒绝，`cause=NOMATCH`（默认拒绝；复位后条目全 OFF 即全拒）。

`cause` 编码：0=NONE、1=NOMATCH（含跨条目）、2=MD（越域）、3=PERM。
`L=1` 的条目、`CFG.lock=1` 后的配置、`ERRCFG.lock=1` 后的 `ERRCFG` 均不可再改，
写被丢弃且不报错。

### 3.3 错误上报与响应

| 事件 | 数据面行为 | 记录 | 中断 |
|---|---|---|---|
| 读违规 | **不向 fabric 发 AR**；本地产生 `ARLEN+1` 拍 R，`RRESP=ERRCFG.resp`，`RID=ARID` | `ERRINFO`（v=1、type=0、cause/ent/md/src）、`ERRADDR`、`ERRUPPER` | `ERRCFG.ie=1` 时 `irq_o` 拉高 |
| 写违规 | **不向 fabric 发 AW**；吸收整笔 W 后回 1 拍 B，`BRESP=ERRCFG.resp`，`BID=AWID` | 同上（type=1） | 同上 |

- `ERRINFO.v` 为粘滞位，写 1 清；清 v 后中断随之撤销（电平）；
- **首错保留**：`viol && !ERRINFO.v` 才刷新 `ERRINFO/ERRADDR/ERRUPPER`；`v=1` 期间后续违规
  不改快照，**写 1 清 v 之后**才接收下一条（`930a74c89` 起，`openpif_iopmp_regs.sv:245`）；
- `resp` 复位值 0 = **DECERR**；`1` = SLVERR；
- 不实现 stall：违规事务立即以错误响应结束，不阻塞后续事务。

### 3.4 时序与配置流程

| 项 | 行为 |
|---|---|
| 检查粒度 | 每笔 AR/AW 握手当拍一次，覆盖整段 burst |
| 在途数 | 读、写各**单笔在途**（与 `openpif_soc_port` 同口径）；R/B 的 ID 用握手时锁存的 ARID/AWID 覆盖下游返回 |
| 数据面 | W/R 数据完全透传 |
| 配置面 | 独立 AXI4-Lite 从口，读写不占用数据通路 |

配置流程（M 模式安全固件）：

1. 保持 `CFG.en=0`（复位值），写 `MD`（source→MD 映射）；
2. 写 `MDCFG[m]` 与各 `ENTRY[i]`（`ADDR/CFG/EN`）；
3. 可选：置条目 `L`、`CFG.lock`、`ERRCFG.lock` 冻结；
4. 清历史错误（写 `ERRINFO` v=1 清），按需置 `ERRCFG.ie`；
5. 置 `CFG.en=1` 开始检查。Zone 切换时由同一固件按同一序列切换本 IP 与 PMP。

SoC 集成点（planned，尚未例化）：

| 项 | 建议/状态 |
|---|---|
| 位置 | 外部 master/DMA 端口与 fabric 之间；`m_*` 接 `openpif_soc_axim_merge` 的一个输入口 |
| 配置窗口 | 建议 `0x0D00_0000 + 4 KiB`（避开 PLIC `0x0C00_0000`） |
| 中断 | `irq_o` 接 PLIC 一个 source（源号未定，U-3） |
| `src_id_i` | 每端口常量（一端口一 source） |

### 3.5 验收判据与 TB 覆盖

| # | 判据 | 覆盖 |
|---|---|---|
| V-1 | 复位值（VERSION/ENTRYNUM/HWCFG0/MDCFG=全 1/条目=0） | `tb_iopmp` phase 1 |
| V-2 | `CFG.en=0` 全放行（旁路） | phase 2 |
| V-3 | 规则编程后命中放行、权限拒绝 | phase 3、6 |
| V-4 | NAPOT + MD 越域 | phase 4 |
| V-5 | TOR 链下界（含 `j=0` 下界 0） | phase 5 |
| V-6 | 默认拒绝（无命中） | phase 7 |
| V-7 | burst 区间覆盖与跨条目拒绝 | phase 8 |
| V-8 | 拒绝读的本地 R 形状（拍数/RID/RRESP） | phase 9 |
| V-9 | `ERRINFO` 快照与 `irq` | phase 10 |
| V-10 | `AxPROT[2]` 取指判定：`prot[0]=1` 特权读仍查 R（X-only 条目 → cause=3），`prot[2]=1` 才查 X | `930a74c89` 新增 |
| V-11 | 首错保留：再打一笔不同类型/源/条目的违例，`ERRINFO` 的 src/ent/type 不被覆盖 | `930a74c89` 新增 4 项 |

运行：`bash verification/tb/unit/iopmp/run.sh`（Verilator `--binary --assert`，判定 `RESULT tb_iopmp PASS`）。
owner 报告：`tb_iopmp` **63 checks PASS**（58 原有 + prot[2] 1 项 + 首错 4 项）；本 spec 未重跑。

### 3.6 未决项

| # | 项 | 现状 | 处置 |
|---|---|---|---|
| U-1 | ~~`is_instr` 取 `c_arprot[0]`~~ | **已修正（`930a74c89`）**：改用 `c_arprot[2]`（AMBA `AxPROT[2]`=instruction），`[0]` 仅表 privileged | 无遗留 |
| U-2 | ~~`NA4` 命名~~ | **已改名（`930a74c89`）**：`IOPMP_AMODE_EXACT4K`（编码仍 2，语义为 4 KiB key 精确，**≠** PMP NA4 的 4 B） | 无遗留；对外保留该区别说明 |
| U-3 | 中断接哪一路 PLIC 源 | 未定（owner 给建议值，join 由 Main 定） | SoC 集成时分配（避开源 1 = L2 ECC） |
| U-4 | 与 IOPMP 1.0 规范寄存器的映射 | 已补 §3.1.1 映射表（`SRCMD_*` ↔ `MD`+`EN`） | 若宣称兼容，按表逐项复核 |
| U-5 | SoC 未例化 | RTL 已并入 main（`26c975c40`），`openpif_soc.sv` 仍无 IOPMP | join 阶段接线 + SoC 级用例 |
| U-6 | ~~快照策略~~ | **已修正（`930a74c89`）**：`viol && !v` ⇒ **首错保留**，W1C 清 v 后才接收下一条 | 无遗留 |
