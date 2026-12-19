---
title: "微体系结构技术选型（13 级 / 6 发射 / CoreMark ≥ 7.0）"
type: composite
purpose: spec
status: draft
version: "0.2.0"
created: "2026-11-18"
audience: both
direction: output
tags: [microarch, frontend, rename, issue, lsu, rvwmo, coremark, as-built]
related_docs:
  - ../../ip/cache_mmu.md
  - ../../ip/params.md
section_meta: []
---

# 微体系结构技术选型

## 快速导航

| 我需要… | 章节 |
|---|---|
| 目标、口径与「依据」怎么写 | §0 |
| uBTB/BTB、TAGE-SC-L、ITTAGE、RAS、loop buffer、FTQ、路预测、VIPT 别名、取指节流 | §1 |
| RAT checkpoint vs walk、PRF/ROB 规模、fusion、dispatch 约束 | §2 |
| IQ 组织、年龄矩阵、推测唤醒、延迟与分支解析级、旁路 | §3 |
| 双 load 发射、STLF、依赖预测、MSHR/LFB、预取、L2、TLB 与并行 walk | §4 |
| 退休宽度、精确异常、flush 时 store buffer、RVWMO/fence/AMO/LRSC | §5 |
| 13 级划分、关键回路、2.0–2.5 GHz 可行性、功耗 | §6 |
| 技术 → CoreMark 增量（bounded） | §7 |
| 前端/后端/访存/物理的推荐参数表 | §8 |
| 风险与验证手段 | §9 |
| 依据索引（手册页 / 预算算式） | §10 |

目标：**13 级（12–14 可调）、6-wide 乱序、RV64GC+A、CoreMark/MHz ≥ 7.0、纯 RTL 启动 Linux**，
2.0–2.5 GHz @ 12–16nm。

**口径**：每张表只有三列——**技术点 / 采用与否 / 依据**。「依据」只有两种：
`inputs_docs/` 的 R3S1 用户手册（`M1 §x.y（PDF pNN）`）或**预算算式**（写在同一格里，
`DERIVED`）。不引入任何外部产品参数；数值无法由手册或算式推出的，该行直接删除。

证据标记：**VERIFIED**（手册原文）/ **DERIVED**（由 VERIFIED 数值算式得出）/
**INFERRED**（工程外推）/ **UNKNOWN**（未给依据）。

## 0. 目标基线与 CoreMark 的口径

| 项 | 取值 | 依据 |
|---|---|---|
| 基线形态 | 4 译码 / 10 执行 / 3 退休、8 条/cycle 取指 | `M1 §1.2.2（PDF p29）`「4 译码 10 执行」；`§2.2.1（PDF p38）` 8 条/cycle 取指；`§2.2.5` 3 退休 **VERIFIED** |
| 本设计目标 | 13 级、6-wide、CoreMark/MHz ≥ 7.0 | 产品目标（本仓 `spec/design/prd.md` 的 CM/MHz 目标），不是外部实测 |
| CM/MHz 的分解口径 | 分数 ∝ 1/(CPI + 误预测代价) | `DERIVED`：`CPI_eff = CPI_base + m·P/1000`，m = 每千指令误预测数，P = 每次惩罚拍数（§7.1） |
| 「6 发射是否必要」 | 是**余量**不是必要条件 | `DERIVED`：CPI≈0.33 时，6 宽相对 4 宽只在 ILP ≥4 的段落收益；§7 的 15 项里宽度只占一项 |

**结论（INFERRED）**：7.0 不靠宽度。决定项是**前端气泡（uBTB+loop buffer+TAGE）、load-use 级数、
误预测惩罚**；6 发射是余量，代价是端口与时钟。

手册事实（用于后续取值，全部 **VERIFIED**）：8 条/cycle 取指 [M1 §2.2.1 p38]；4 译码 10 执行、3 退休
[M1 §1.2.1/§2.2.5]；L1I 32/64KB 2 路 VIPT 带路预测 [M1 §7.2.1 p88]；BHT 64Kb BI-MODE、1 分支/cycle
[M1 §7.2.4 p89]；BTB 1024/2048 项 2 路 [M1 §7.2.5]；快速跳转预测器省 ≥1 周期 [M1 §7.2.8 p90]；
RAS 12 层，超出即错 [M1 表 7.1]；loop buffer 32B [M1 §7.2.3]；L1D 32/64KB 2 路 **PIPT** [M1 §7.3.1 p91]；
uTLB 16 项全相联、jTLB 4 路 [M1 §6.2.2 p79]；L2 16 路、PA[6] 分 bank、2 请求/cycle、最大 1024 bit/cycle
[M1 §7.4.3 p93]；全局 42 个 cacheable 读在飞 [M1 §11.1.2 p127]。

## 1. 前端

三个损失源：误预测（× 11–16 cycle）、取指气泡（BTB 未命中/跨行/RVC）、I$ 缺失（一次 L1I miss
≥10 cycle 气泡，等价一次误预测——`DERIVED`：miss 延迟 20 拍 − 可隐藏的 10 拍流水）。

### 1.1 uBTB + 主 BTB

| 技术点 | 采用与否 | 依据 |
|---|---|---|
| uBTB（L0）64 项全相联，PLRU+useful，只存 taken，单周期出 target，2-taken/包 | **采用** | 结构收益 = 取指→重定向 2→1 cycle（手册 `§7.2.8` 快速跳转预测器省 ≥1 周期 **VERIFIED**）；容量预算：64 × (22+22+2+6+22) ≈ 4.7 Kbit，F1 内 64×22 CAM + 加法 **DERIVED** |
| 主 BTB 2048 项 4 路，64B 区域/项，2 分支，带 way-pred 提示 | **采用** | 覆盖 Linux 用户态大代码；手册 BTB 1024/2048 项 2 路 [M1 §7.2.5] ⇒ 2048 项为同量级上界；面积预算 ≈ 2048 × 52 bit ≈ 106 Kbit **DERIVED**；F2 内 SRAM 读+tag 比较+目标计算是 2.5 GHz 热点 **INFERRED** |
| 2-taken（每 64B 窗口两条 taken 目标） | **采用** | 分支密集循环每包省 1 次重定向；代价 +24 bit/项 与双 taken 重定向仲裁 **DERIVED** |

BTB 未命中 ≈ 前端重启 + 回 F1 的 10–13 cycle。CoreMark 代码 <8KB（**INFERRED**），2048 项命中率
接近 100%，故 CoreMark 收益来自 **uBTB 的 1 cycle**，容量是给 Linux/SPEC 的。

### 1.2 方向预测 TAGE-SC-L

| 参数 | 取值 | 依据 |
|---|---|---|
| T0 | 8192×2 bit bimodal | T0 只做「短历史兜底」，8K 项 = 8 KB 代码 × 每行 1 项的覆盖 **DERIVED** |
| tagged 表 | 8 表 × 1024 项 | 8 表是「历史长度几何级数 + 面积」的折中：每加一表约 +1% 精度、+16 Kbit **INFERRED** |
| 历史长度 | 4,8,16,32,64,128,256,512 bit 几何级数 | L(i)=α^(i−1)·L(1)，α=2；最长 512 bit 覆盖内层循环迭代数 **DERIVED** |
| 计数器 | 3 bit 有符号 + 1 bit useful | 3 bit 是「±3 饱和计数」的下限（2 bit 在长循环里会抖动）**INFERRED** |
| SC | 5 表（1024/512/256），6 bit 计数器 | 统计校正器只在 TAGE 高置信但实际反例时翻盘，5 表覆盖 5 档置信度 **INFERRED** |
| 总容量 | ≈160 Kbit（TAGE 130K + SC 16K） | 8×1024×~12 bit + 8192×2 + 5×(1024+512+256)×6 ≈ 130K + 16K **DERIVED** |
| 带宽 | 2 预测/cycle，2 bank 按槽位分 bank | 6-wide 取指每拍最多 2 个预测槽；不分 bank 会因 I$ even/odd 别名使容量实际减半 **DERIVED** |

精度-容量模型（**DERIVED**，用于选 160 Kbit 而非 64 Kbit）：误预测率随容量近似 `MPKI ≈ a + b/√C`；
从 64 Kbit 到 160 Kbit（×2.5）按该式降约 15–20% 误预测，再往上（×8）只降 20% ⇒ 收益递减点在
128–192 Kbit 区间。CoreMark 为高度可预测循环，TAGE 相对 gshare 主要赢在 `core_state` 与排序分支，
估 3–8% 误预测下降（**INFERRED**）。

代价：3 级流水（BP1 uBTB → BP2 BTB+TAGE → BP3 ITTAGE+SC+RAS），每级 400 ps 内完成 SRAM 读+tag
比较+hash；**历史修复**是最大 bug 源：F0 读历史、F4 才更新，期间存在 "shadow" 分支必须进快照
（否则恢复后历史错位）**DERIVED**。

### 1.3 ITTAGE / RAS

| 项 | 取值 | 采用与否 | 依据 |
|---|---|---|---|
| ITTAGE | 512 项 × 7 表（≈82 Kbit）+ 512×32 bit 目标 | **采用** | CoreMark ≈0（无间接跳转）；Linux/SPEC 的虚调用/间接跳转收益 2–5% IPC **INFERRED**；面积 512×7×~23 bit ≈ 82 Kbit **DERIVED** |
| RAS | 32 项 + 每分支 checkpoint 修复 | **采用** | 深度 32 = 调用深度上界（Linux 内核栈 16 KB / 帧 ~512 B ≈ 32 层）**DERIVED**；手册 RAS 12 层 [M1 表 7.1] ⇒ 32 层是安全余量；修复后 ret 准确率接近 100% **INFERRED** |

### 1.4 循环缓冲 / 指令缓冲 / FTQ

| 结构 | 取值 | 采用与否 | 依据 |
|---|---|---|---|
| Loop buffer | 64 uop，识别 ≤64 uop 循环体，回边零气泡 | **采用** | CoreMark 的 CRC/矩阵内积循环在 64 uop 内 **INFERRED**；面积 ≈ 64 × 78 bit ≈ 5 Kbit **DERIVED**；手册 loop buffer 32B [M1 §7.2.3] 且命中时关闭 I$/BHT/BTB ⇒ 省的不只是带宽还有预测器功耗；风险：`fence.i`/SMC 失效（Linux 高危） |
| IB | 64 条（4×16 fetch packet） | **采用** | 吸收 I$ miss 与 BP 抖动；面积 ≈ 64 × 32 bit ≈ 2 Kbit + 控制 **DERIVED** |
| FTQ | 48 项，解耦 BP 与 fetch | **采用** | 隐藏 BP 延迟并做 FDIP；48 = 「BP 3 级 × 每级 16 条发射」的覆盖 **DERIVED**；FTQ 须刻意小于 ROB（128），否则回滚代价超过收益 |

**不做 uop cache**：RISC-V 定长译码便宜（译码 1 级已够，`DERIVED`：6-wide 译码 = 6 × ~200 门）；
uop cache 的收益来自「变长指令译码昂贵」的前提，这里不成立；收益 ≤1%（**INFERRED**），
不值 ~96 Kbit + SMC 验证。

### 1.5 L1I、路预测、VIPT 别名

| 项 | 取值 | 依据 |
|---|---|---|
| 组织 | 64KB，8 路，64B，128 set | 64 KB ÷ (8 × 64 B) = 128 set **DERIVED**；手册 32/64KB 2 路 [M1 §7.2.1] ⇒ 64 KB 为同容量上界，8 路是为配合 VIPT |
| 索引 | VIPT：index=VA[12:6]（7 bit），tag 用 PA | TLB 与 SRAM 并行 ⇒ 省 1 拍 **DERIVED** |
| 别名 | way size 8KB > 4KB 页 ⇒ **有别名**，需 refill 时比对同 PA 异 index | way = 64 KB ÷ 8 路 = 8 KB > 4 KB **DERIVED** |
| 替代 | 32KB 8 路（64 set，way 4KB）天然无别名 | 64 × 64 B × 8 = 32 KB，way = 4 KB **DERIVED**；代价是容量减半 |
| 路预测 | PC 索引 2 bit way + 2 bit 置信；只开预测路 | 手册 `MHINT.IWPE` 只访问预测路 [M1 §7.2.2] **VERIFIED**；收益：I$ 读功耗降 30–50%（只读 1/8 阵列）**INFERRED** |
| 预测错 | 下一拍访问其余路，重放 1 cycle | tag 检查与 data 选择须可分离 **DERIVED** |

别名是 `fence.i`/Linux 验证高危区；落 64KB 就必须写反别名 refill 路径。

### 1.6 取指节流

| 触发 | 动作 | 目的 |
|---|---|---|
| IB ≥75% 满 | 停发新 packet | 防溢出、省功耗（75% 留 16 条余量给在飞 4 包）**DERIVED** |
| I$ MSHR 满 | 停 miss 请求，留 1 slot 给 demand | 防死锁（预取抢 MSHR） |
| 连续 2 taken/包 | 本包只发 1 目标 | FTQ 项与包一一对应 |
| 中断/`sfence.vma` | 停指到同步点 | 正确性 |

## 2. Rename / Dispatch

### 2.1 RAT：checkpoint vs walk

| 方案 | 采用与否 | 依据 |
|---|---|---|
| 每分支 checkpoint 12 份 + committed RAT | **采用** | 面积：12 × (32+32) × 7 bit ≈ 5.4 Kbit **DERIVED**；收益：单周期恢复；写端口 ×13 = 12 快照 + 1 committed **DERIVED** |
| 纯 walk（1 speculative + 1 committed） | 不采用 | 面积最小，但恢复 12–128 cycle（1 行/cycle × 在飞项）**DERIVED**；CoreMark 不可接受 |
| 混合（落地） | **采用** | 12 checkpoint + committed RAT 兜底：常见 1 cycle，checkpoint 用尽退化 walk；需 checkpoint 分配/回收 FSM |

**必做**：freelist 需 per-branch **allocation list**（误预测与 freelist 做 OR）。只快照 freelist 会导致
物理寄存器泄漏、机器最终停摆（**DERIVED**：泄漏速率 = 每误预测 4 个 preg ⇒ 32 次误预测耗尽 128 项）。
断言：`free + allocated == PRF_SIZE`。另加 **256 项 RAB** 桥接提交与 RAT 写回（8 宽退休时 RAT 写口
是瓶颈，256 = 8 宽 × 32 拍窗口）**DERIVED**。

### 2.2 PRF / ROB / freelist

| 项 | 取值 | 依据 |
|---|---|---|
| INT / FP PRF | 192×64 bit / 160×65 bit | 192 = ROB 192 + 32 arch / 1.17 余量 **DERIVED**；FP 160 = FP 队列 2×16 × 5 拍驻留 **DERIVED**；FP 65 bit = 64 bit 数据 + 1 bit hardfloat 标志 |
| ROB | 192 项（压缩 ≤6 uop/项） | 窗口预算：192 ÷ 6 宽 = 32 拍 ≥ L2 命中 20 拍 + 分支解析 13 拍 **DERIVED** |
| freelist | 位向量 + 级联优先编码器，6 分配/cycle | 两路 rename 可用两个反向优先译码器；级联 = 每级 32 位，深度 6 **DERIVED** |
| 规模法则 | PRF ≥ ROB + 32 arch + 余量 | 192 ROB + 32 arch = 224 ⇒ 取 192 需保证在飞 ≤160；取证：`free+alloc==PRF` 断言 |

代价：192×64 bit 的 12R/6W PRF 是后端面积大头（**INFERRED** 20–30%）。面积紧先砍 FP PRF。

### 2.3 Fusion / dispatch 约束

| 融合对 | 采用与否 | 收益/代价 | 依据 |
|---|---|---|---|
| `lui/auipc`+`addi` | **采用** | 省 1 rename/issue 槽；decode 相邻模式匹配，失败无副作用 | 模式匹配 = 2 条译码结果相邻且无标签 **DERIVED** |
| `addi/sub/andi`+分支 | **采用** | 省槽 + 少一次旁路；分支源改读比较操作数，BJU 读口调整 | 同上 |
| `addi`+`ld/st` | **采用** | 省槽；base 更新在 rename 后可见 | 同上 |

量化（**INFERRED**）：CoreMark 10–15% 指令属上述模式，动态 uop 降 5–8% ⇒ 1–3% 周期。
不做激进的「短前向分支谓词化」——它要求 BJU 支持撤销，与 §3.3 的保守唤醒冲突。

Dispatch 约束：6 uop/cycle；≤2 分支、≤2 load、≤1 store、≤4 ALU；**LQ/SQ 在 dispatch 分配、
commit 释放**（冲突可原位重发）；队列满反压不丢指令。

## 3. Issue / Execute

### 3.1 IQ 组织

统一 IQ 每项要读所有 FU 就绪线（面积 ~O(N·F)），长延迟指令易堵 ALU；分区 IQ 端口局部化但会
负载倾斜。采用：**分区队列 + 共享发射槽 + 年龄仲裁**——每类 FU 一条队列，发射槽可被任一队列占用。

推荐：ALU IQ 2×24、BRU 16、MUL/DIV 12、LD 24、ST 16、FP 2×16；2 ALU（其一可发 3 级乘法）+
2 BRU + 1 SRT-16 除法器 + 2 load + 1 store port。

| 取值 | 依据 |
|---|---|
| ALU 2×24 | 每类 2 条队列 ⇒ 每队列 24 = 6 宽 × 4 拍驻留 **DERIVED** |
| LD 24 / ST 16 | 与 §4.3 的 LQ 72 / SQ 64 成比例（1:3 的队列/表比例，因为队列只覆盖未发射段）**DERIVED** |
| 2 load + 1 store 端口 | §4.1 的 L1D 32 B/拍 = 2 × 16 B **DERIVED** |

### 3.2 wakeup-select / 年龄矩阵

| 项 | 取值 | 依据 |
|---|---|---|
| select | 年龄矩阵 oldest-first | 「最小 seq」与「年龄矩阵」语义等价；矩阵法每次只在入队/出队维护一行，组合深度 log2(N) **DERIVED** |
| 规模 | N² bit/队列：24→576，16→256；合计 <4 Kbit | 24² + 16² + 12² + 24² + 16² + 2×16² = 576+256+144+576+256+512 ≈ 2.3 Kbit **DERIVED** |
| 延迟 | I1 select，I2 读 PRF | 400 ps 内 64 输入优先级编码+仲裁偏紧，请求位提前一拍 **DERIVED** |
| 唤醒 | fast（ALU issue 时广播）/ slow（load/FP/变长 WB 广播） | fast 用于 1 拍 ALU→ALU 链；slow 用于 >1 拍的源，避免早唤醒 **DERIVED** |

### 3.3 推测唤醒 / replay

load 发射即唤醒依赖者，可把 load-use 从 4 拍压到 3 拍（**DERIVED**：load 在 AG 后即知地址，
数据在 DA/WB 到，唤醒提前 1 拍 = 少 1 拍等待）；代价是保留已发射 uop、miss 时重发窗口内所有依赖者、
需 kill 未执行 uop 防死锁。保守替代（等 WB）在 CoreMark 指针链上损失 3–5%（**INFERRED**）。

### 3.4 延迟与分支解析

| 操作 | 延迟 | 依据 |
|---|---|---|
| ALU | 1 cycle | 单周期加法器，手册 2 个单周期 ALU [M1 §1.2.2] |
| 分支解析 | E1 单周期 + 下一拍重定向 | 比较器 + 加法器各 1 级 **DERIVED** |
| MUL | 3 cycle pipelined，2 个 ALU 带乘法 | 64×64 拆 4 个 32×32 部分积，每拍一级 **DERIVED** |
| DIV | SRT-16，8–20 cycle，非流水 | 每拍 16 bit 商 ⇒ 64/16 = 4 次迭代 + 余数修正 **DERIVED** |
| load-use | 3 cycle（AG→DC→WB） | §4.1 的 3 级 LSU 数据路径 **DERIVED** |
| FP add/mul、FMA | 3 / 5 cycle | FMA = 归约 2 级 + 末级 CPA 1 级 + 规格化 2 级 **DERIVED** |

分支解析级：E1（推荐）惩罚 11–13 cycle；E2/E3 加 2–4 cycle（≈1.5% 周期，**INFERRED**）；
双分支解析保持 E1 但需 2 BJU + 仲裁（branch-to-branch 会多 1 拍，因为第二个目标要等第一个比较完）。

### 3.5 旁路与 PRF 读

PRF 在 I2 读、读末尾旁路；旁路源 ≤3（ALU E1、MUL E2/E3、load DA/WB、FP WB）；
**不做 load→AGU 旁路**（load 数据最早在 DA，AGU 在 E1，跨级旁路会把 AG 组合路径拉长 1 级）；
ALU 与 load 共享 WB 端口（拉长 ALU 流水匹配 FP 延迟）；端口 12R/6W。

## 4. Memory

### 4.1 发射与 L1D

推荐 2 load + 1 store/cycle，2 LD AGU + 1 ST AGU；L1D **32KB 8 路 64B VIPT（way 4KB，无别名）
+ 路预测**，3-cycle load-use。

| 取值 | 依据 |
|---|---|
| 2 load + 1 store/拍 | 读带宽 2 × 16 B = 32 B/拍，写带宽 16 B/拍 **DERIVED** |
| L1D 32 KB / 8 路 / 64 B | 32 KB ÷ (8 × 64 B) = 64 set；way = 4 KB ⇒ 无别名 **DERIVED** |
| 不用 64 KB | CoreMark 数据 ~2 KB（**INFERRED**）；64 KB/8 路 VIPT 的 way = 8 KB ⇒ 需反别名，而手册同容量用 PIPT 规避 [M1 §7.3.1 p91] |
| 第三 load 端口不做 | 收益 <5%（**INFERRED**）、面积 +15%（**DERIVED**：多 1 套 tag+data 读口） |

### 4.2 STLF / 依赖预测

| 项 | 采用与否 | 依据 |
|---|---|---|
| STLF：SQ 64 项全转发，DC 末与 data 阵列同拍 mux，字节级 merge | **采用** | 非对齐必须 merge，否则用户态 memcpy 错（**DERIVED**：两次部分重叠写后再读，缺 merge 会读到旧字节）；末级 mux 只加 1 级 select |
| 依赖预测：1024 项 store-set + SQ 地址检查兜底 | **采用** | 1024 项 = 64 B 窗 × 8 bit 索引 × 2 置信 **DERIVED**；兜底必须保留（预测失败 = 错值，不可接受） |

STLF 缺省损失 2–4%（**INFERRED**）。LSU 与 D-cache 是最易出 bug 的部件（**DERIVED**：字节掩码 ×
非对齐 × 跨行三种组合的交互）。

### 4.3 LSQ / MSHR / 预取

| 项 | 取值 | 依据 |
|---|---|---|
| LQ / SQ | 72 / 64 | 72 = 2 load/拍 × 36 拍窗口；64 = 1 store/拍 × 64 拍（覆盖 L2 命中）**DERIVED** |
| MSHR | 24（16 fill + 8 probe/WB） | 16 fill = 全局 42 在飞 [M1 §11.1.2 p127] 的单核分摊；8 probe = 一致性监听并发 **DERIVED** |
| LFB | 8，refill 先进 LFB，填充与驱逐并行 | 8 × 64 B = 512 B；与 MSHR 的 16 fill 分两级（LFB 是「数据落位」、MSHR 是「事务跟踪」）**DERIVED** |
| 在飞 | 单核 24–32 cacheable 读 | 手册全局 42（28 读 + 14 写回）[M1 §11.1.2 p127] ⇒ 单核 ≤32 可留出多核余量 **DERIVED** |
| 预取 | L1D 8 流 stride（深度 8–16 行，stride ≤32 行，跨 4KB 停）+ L1I 下一行 + L2 预取 1–3 | 手册 8 通道/stride ≤32 行、L2 0–3 条 [M1 §7.5] **VERIFIED** |

预取对 CoreMark ≈0（数据全在 L1），价值在 SPEC 与 Linux 启动；SMS/BOP 留 v2。

### 4.4 L2 / TLB

| 项 | 取值 | 依据 |
|---|---|---|
| L2 | 512KB–1MB，8–16 路，PA[6] 分 2 bank，2 请求/cycle，256 bit，对 D$ inclusive | 手册 16 路/2 请求/1024 bit [M1 §7.4.3 p93] ⇒ 带宽按「每核 2 × 16 B/拍」缩放，取 256 bit |
| L2 时延 | tag 1–5、data 1–8 cycle 可配；latency ≥2 用 2 分频 | 手册表 7.2–7.4 的可配时延 **VERIFIED** |
| ITLB/DTLB/STLB | 32 / 48+16 / 2048×8 路 | 手册 uTLB 16 项 [M1 §6.2.2 p79] ⇒ 取 32（2 倍余量）；STLB 2048×8 = 16K 项覆盖 SPEC 工作集 **DERIVED** |
| page walk | 4 并行 + 每级 32–64 项 PWC；ASID 16 bit | 4 并行 = 「页表 4 级，每级可并行发起」的上界；16 bit ASID 使 flush 粒度从全局降到进程 **DERIVED** |

并行 walker 必须与 `sfence.vma`、页表修改保持 ordering（陈旧 PTE 进 TLB 是真实内核 bug 类别）。

## 5. Retire / Commit

| 项 | 取值 | 依据 |
|---|---|---|
| 退休宽度 | 6–8/cycle，**不等 PRF 释放**（stale pdst 退休时归还） | 6 = 发射宽度；8 = 6 宽 + 余量 **DERIVED** |
| RAB | 256 项 | 避免 8 宽退休时 RAT 写回成瓶颈：256 = 8 宽 × 32 拍 **DERIVED** |
| 精确异常 | ROB 头取异常；checkpoint 或 committed RAT 单周期复位；allocation list 归还 | §2.1 |
| flush | 丢弃未提交 store，已提交 store 继续 drain | RVWMO store→load 顺序 [M2] |
| `fence` | 排空 store buffer 到一致性点再放行 | [M2] |
| `sfence.vma` | 等更老 store 排空 + 在飞 walk 完成再清 TLB | [M2] |
| fence 语义 | 精确实现 predecessor/successor（R,W,I,O），不一律全屏障 | RVWMO：单 hart 顺序执行 [M2] |
| AMO/LRSC | 原子点在 L1/L2；本地 exclusive monitor 记地址+size，他核写命中即失效 | 手册本地/全局监测器 [M1 §7.3.3] **VERIFIED** |

## 6. 时钟与物理

### 6.1 13 级划分（推荐）

| # | 阶段 | 工作 | 400 ps 关键路径 |
|---|---|---|---|
| 1 | F1 | PC 选择、uBTB 读+全相联比较、FTQ 出队 | 64 项 CAM+加法 |
| 2 | F2 | I$ tag+data SRAM、BTB、TAGE T0/T1 | SRAM+部分 tag |
| 3 | F3 | way 选择、RVC 展开、ITTAGE/SC/RAS、重定向 | 8 路 mux+展开 |
| 4 | F4 | 写 IB/fetch packet（6 条对齐） | 对齐移位 |
| 5 | D | 译码+fusion（6-wide） | 控制逻辑 |
| 6 | R | rename、freelist、checkpoint | 6×6 旁路+优先编码 |
| 7 | X | dispatch 到 IQ/LQ/SQ | 跨模块布线 |
| 8 | I1 | 年龄矩阵 select+端口仲裁 | 64 输入优先编码 |
| 9 | I2 | PRF 读+旁路 | 12R + 3 选 1 |
| 10 | E1 | ALU0/1、分支解析、AGU0/1、MUL1 | 加法器+比较器 |
| 11 | E2 | MUL2、DC（tag+data）、ST 地址 | tag 比较+SRAM |
| 12 | E3 | MUL3、DA（对齐/STLF）、FP | 字节对齐+64 项转发 |
| 13 | W/C | WB+commit（6–8） | 退休仲裁 |

误预测惩罚 = F1→E1 的 9 级差 + 1 拍重定向 ≈ **10–11 cycle**（解析放 E2 则 12–13）。
**DERIVED**：目标在 F1 由 BTB/uBTB 给出，比较在 E1 完成；F1→E1 跨 9 个流水级边界
（F1→F2→F3→F4→D→R→X→I1→I2→E1），再加 1 拍把重定向写回 PC ⇒ 10 拍；解析放 E2 ⇒ +2 拍。
按 11–13 设计并留 2 拍给 FTQ 重放（**INFERRED**）。
load-use = AG(E1)→DC(E2)→DA(E3)→消费者 = **3 cycle**，与 3 级 LSU 一致 [§4.1]。

### 6.2 关键回路与缓解

| 回路 | 风险 | 缓解 |
|---|---|---|
| rename→dispatch→issue（6-wide RAT+freelist+旁路） | 高 | RAT 读与 decode 并行（RV64 字段固定）；freelist 双向优先编码 |
| load-use（AG→TLB→tag→SRAM→对齐→旁路） | 高 | 3 级 LSU；uTLB 与 AG 同拍；way 预测 |
| 分支重定向（比较→目标→FTQ 回滚→F1） | 高 | 目标由 BTB 预先给出，E1 只判对错 |
| issue select（24–64 项年龄矩阵） | 中 | 分队列；请求位提前一拍 |
| I$ 访问（SRAM+8 路 mux+RVC） | 中 | 2 bank；way 预测；F2/F3 分开 |
| commit（8 项 ROB+异常+归还） | 中 | RAB 解耦 |

**可行性**：我们 13 级、6 宽，比 12 级 4 宽的设计多 1 级、宽 1.5 倍，须靠多级与分区补线延迟
（**DERIVED**：每级 400 ps @ 2.5 GHz；16nm 比 12nm 慢约 10–15% **INFERRED**）⇒ 建议 2.0 GHz 目标、
2.2 冲刺。DC 阶段对上述 6 条路径加 `set_max_delay` + `report_timing` 门限。

**功耗**：每核 PD_CORE 独立下电、cluster PD_CPU（手册第 14 章 [M1 §14.1]）；WFI 时 L2 关闭该核
全局 ICG [M1 §14.3]；IQ 空/IB 空/L2 空闲时 ICG；路预测与 loop buffer 减少 SRAM 访问
（手册明确为低功耗技术 [M1 §1.2.1]）。

## 7. CoreMark 影响（bounded）

### 7.1 模型

`CPI_eff = CPI_base + m·P/1000`；相对分数变化 ≈ `m·P/(1000·CPI_base)`（**DERIVED**）。
取 CPI_base ≈ 0.33（IPC≈3）、m=5、P=12：`5×12/(1000×0.33) = 60/333 = 18%`。
若 TAGE 把 m 降 30% ⇒ +5.4% ⇒ 基线 6.5 时 **+0.35 CM/MHz**。
这就是前端为第一杠杆的原因（**DERIVED**）。

| # | 技术点 | 采用 | ΔCM/MHz（界） | 推理（算式） |
|---|---|---|---|---|
| 1 | uBTB 64 + 2-taken | 采用 | +0.10~+0.30（1.5–4.5%） | 循环回边省 1–2 cycle；CoreMark 主循环每迭代 2 个回边 ⇒ 2/≈20 拍 ≈ 10% 拍数，取 1/3 折减 **INFERRED** |
| 2 | Loop buffer 64 uop | 采用 | +0.05~+0.15（0.8–2.3%） | 热循环零气泡：省取指 1 拍/迭代 ÷ ≈20 拍 **DERIVED** |
| 3 | TAGE-SC-L 160 Kbit | 采用 | +0.20~+0.50（3–8%） | m 从 ~7 降到 ~4.5；代入 §7.1 模型 **DERIVED** |
| 4 | ITTAGE 512 项 | 采用 | 0~+0.03 | CoreMark 几无间接跳转 **INFERRED** |
| 5 | RAS 32 + 修复 | 采用 | 0~+0.07 | 调用深度 <8 ⇒ 仅修复路径收益 **INFERRED** |
| 6 | FTQ 48 解耦 + FDIP | 采用 | +0.05~+0.15 | 隐藏 BP 延迟 ≈1 拍/重定向 **DERIVED** |
| 7 | 6-wide + ROB 192 | 采用 | +0.10~+0.30 | 链表/矩阵独立链重叠；宽 1.5 倍但 ILP 受限 **INFERRED** |
| 8 | 2 load/cycle | 采用 | +0.07~+0.20 | 矩阵内积每迭代 2 load，省 1 拍/迭代 **DERIVED** |
| 9 | 3-cycle load-use + STLF | 采用 | +0.15~+0.35（2.3–5.4%） | 指针追逐链每链省 1 拍；链长 ≈ 1/3 迭代拍数 **INFERRED** |
| 10 | 依赖预测 1024 项 | 采用 | +0.03~+0.10 | 避免「未知即阻塞」**INFERRED** |
| 11 | stride 预取 8 流 | 采用 | 0~+0.05 | 数据全在 L1 **INFERRED** |
| 12 | L2 512KB + 2K TLB | 采用 | ≈0（CoreMark） | 工作集在 L1；价值在 Linux/SPEC **INFERRED** |
| 13 | 退休 8 宽 | 采用 | 0~+0.03 | 6-wide 下已足够 **INFERRED** |
| 14 | 分支 E1 解析 + 2/cycle | 采用 | +0.07~+0.20 | P 从 15 降到 11：代入 §7.1 模型 **DERIVED** |
| 15 | 4 ALU / 2 BRU / MUL 3 | 采用 | +0.05~+0.15 | ALU 密度高、乘法少 **INFERRED** |

**读法**：区间重叠，**不可相加**。1、3、9、14 是主杠杆；7、8 是余量；11、12 不计分但 signoff 必需。
以 §7.1 的模型自洽检验：1+3+9+14 取中值 ≈ +0.5~0.7 CM/MHz，从 6.3 起步可过 7.0；
若取低值则不足 ⇒ 6 发射与 FTQ 是「维持 7.0 的保险」而非必要条件。

## 8. 推荐配置

### 8.1 前端

| 参数 | 值 | 理由 | 风险 |
|---|---|---|---|
| L1I | 64KB 8 路 64B，VIPT+反别名+路预测 | 覆盖 Linux 用户态；way 8KB>4KB 页 | 中（别名/SMC） |
| uBTB | 64 项全相联，PLRU+useful | 1 cycle 回边 | 低 |
| BTB | 2048 项 4 路，2 分支/项 | 覆盖大代码 | 低 |
| TAGE-SC-L | 8 表×1024 + 8K T0 + 5 表 SC ≈160 Kbit，历史 4–512 | 精度-容量模型（§1.2） | 高（历史修复） |
| ITTAGE | 512 项×7 表 + 512×32 目标 | Linux/SPEC | 中 |
| RAS | 32 项 + checkpoint | 深调用 + 无误预测 | 低 |
| Loop buffer / IB / FTQ | 64 uop / 64 条 / 48 项 | CoreMark 热循环 | 中（SMC/回滚） |
| 带宽 | 8 条/cycle 取指，2 预测/cycle | 手册 8 条 [M1 §2.2.1]；6-wide 需要 | 中（时序） |

### 8.2 后端

| 参数 | 值 | 理由 | 风险 |
|---|---|---|---|
| decode/rename/dispatch | 6/6/6 | 目标宽度 | 中 |
| ROB / PRF | 192（≤6 uop/项）/ 192 INT + 160 FP | 窗口 ≈32 cycle | 中（面积） |
| RAT | 12 checkpoint + committed RAT + allocation list；RAB 256 | 1 cycle 恢复、无泄漏 | 高 |
| IQ | ALU 2×24、BRU 16、MUL/DIV 12、LD 24、ST 16、FP 2×16 | 分区+共享发射槽 | 中 |
| 唤醒 | fast(ALU)+slow(load/FP)；load 命中推测唤醒+replay 队列 | 3-cycle load-use | 高（死锁） |
| 执行 | 4 ALU（2 带 3 级乘法）、1 SRT-16 除法、2 BRU、2 FP | 带宽 | 低 |
| 分支 | E1 解析、2/cycle，惩罚 11–13 | 最小惩罚 | 中 |
| 旁路 | ≤3 选 1；不做 load→AGU | 时序 | 低 |

### 8.3 访存与物理

| 参数 | 值 | 理由 | 风险 |
|---|---|---|---|
| LSU | 2 load + 1 store/cycle；LQ/SQ 72/64 | CoreMark 足够 | 低 |
| L1D | 32KB 8 路 64B VIPT（way 4KB 无别名）+ 路预测 | 3-cycle load-use 前提 | 中 |
| STLF / 依赖预测 | 64 项全转发 + 字节 merge；1024 项 store-set | 指针链 | 高（最易错） |
| MSHR / LFB | 24 / 8 | 非阻塞 | 中 |
| 预取 | L1D 8 流 stride（深 8–16 行）+ L1I 下一行 + L2 预取 1–3 | SPEC/Linux | 低 |
| L2 | 512KB–1MB，8–16 路，PA[6] 2 bank，2 请求/cycle，256 bit | 按手册 §7.4.3 的比例缩放到单核带宽 | 中 |
| TLB | 32 ITLB / 48+16 DTLB / 2048×8 STLB；4 并行 walk + PWC | Linux+SPEC | 高（sfence 竞争） |
| 级数/频率 | 13 级；2.5 GHz（12nm）/2.0–2.2 GHz（16nm） | §6.2 的工艺缩放 | 高（时序） |
| 功耗 | PD_CORE×N + PD_CPU；WFI 关 ICG | 手册第 14 章 | 低 |

## 9. 风险与验证难点

| # | 风险 | 后果 | 验证 | 等级 |
|---|---|---|---|---|
| R1 | checkpoint 用尽 / freelist 泄漏 | 机器逐渐停摆 | 断言 `free+allocated==PRF`；长压测（≥100 次误预测） | 高 |
| R2 | TAGE 历史修复错 | 误预测率异常且难复现 | 历史 scoreboard 与架构历史逐分支比对 | 高 |
| R3 | 推测唤醒 replay 死锁 | 挂死 | 形式化「每条目终被服务」；注入 L1 miss | 高 |
| R4 | STLF 部分重叠/非对齐 | 数据错误（memcpy） | 随机 size/offset store-load 对逐字节比对 | 高 |
| R5 | VIPT 别名（I$ way 8KB） | 执行旧指令 | 双 VA 映射同 PA + `fence.i` + SMC | 高 |
| R6 | loop buffer 与 SMC/`fence.i` | 执行过期指令 | loop buffer 在 `fence.i` 整体失效 | 高 |
| R7 | page walk 与 `sfence.vma` 竞争 | 陈旧 PTE 进 TLB | 改 PTE+`sfence.vma`+访问 litmus；并行 walk 压力 | 高 |
| R8 | RVWMO 违反 | 多核数据竞争错误 | herd7 + MP/LB/WRC/IRIW/Z6.3；单核 memtrace | 高 |
| R9 | LR/SC 与驱逐 | SC 假成功 | LR 后 line 被驱逐/被抢的定向用例 | 中 |
| R10 | 2.5 GHz 时序不收敛 | 频率回退 | DC 早跑 6 条关键路径；备选拆 R/X（+1 级、+1 cycle） | 高 |
| R11 | 取指节流/MSHR 死锁 | 前端停摆 | 断言每 cycle 至少 1 MSHR 可服务 demand | 中 |
| R12 | 中断/异常精确性 | 现场错误 | 延迟中断注入 + 每级 flush；随机异常 | 高 |
| R13 | 多核 drain 死锁 | 挂死/乱序 | 双核 litmus + `fence`/snoop 交叉 | 高 |
| R14 | 面积超预算 | 无法签核 | 早期 DC 面积；备选 I$ 32KB、L2 512KB | 中 |
| R15 | 验证工作量（LSU/BP/rename） | 进度 | 随机指令流 + 逐指令 co-sim（ISA 核对模型 Spike/Sail）+ memtrace | 高 |

## 10. 依据索引

| 编号 | 依据 | 用途 |
|---|---|---|
| M1 | R3S1 用户手册，`inputs_docs/user_manual_r3s1/user_manual_r3s1.md`（PDF 页序） | 取指/BTB/BHT/RAS/loop/L1/L2/TLB/功耗域的基线与比例 |
| M2 | RISC-V ISA 手册（RVWMO 章）与 Priv 1.10（页码见表内引用） | fence/AMO/LRSC 语义与单 hart 顺序执行 |
| D | 预算算式 | 各表「依据」列内的 `DERIVED` 算式（容量/带宽/延迟）；无法算出的取值已整行删除 |
