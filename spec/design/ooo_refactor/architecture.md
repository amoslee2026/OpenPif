---
title: "W9 — openpif_core_ooo 微架构蓝图（6 宽 OoO，目标 7.0 CoreMark/MHz）"
type: composite
purpose: architecture
status: draft
version: "1.0.0"
created: "2026-11-18"
audience: llm
direction: output
tags: [design, ooo, openpif, w9]
related_docs:
  - ../../../plan/ongoing/w9_ooo_refactor.md
  - ../../../plan/ongoing/perf_12stage_to7p0.md
  - ../../../plan/ongoing/perf_to3p0.md
  - interface.md
  - waves.md
  - assumptions_ooo.md
  - ../mas_frontend.md
  - ../mas_backend.md
section_meta: []
---

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道 7.0 要多少 IPC、CPI 预算怎么拆 | §0 |
| 看总体框图与端口类 | §1 |
| 看 12 级流水、每级职责、时序预算 | §2 |
| 看分支在哪一级判向、惩罚几拍 | §2.3 |
| 看取指/BPU/L1I 怎么切 | §3 |
| 看换名、checkpoint 快照、回滚语义、精确点 | §4 |
| 看发射口/IQ/依赖延迟/旁路 | §5 |
| 看 PRF/ROB/提交与外部观测口冲突 | §6 |
| 看 LDQ/STQ、2 load/拍、store 提交、L1D | §7 |
| 看 CSR/异常/中断/trigger 怎么接 | §8 |
| 查参数目标值与中间档 | §9 |
| 知道每个结构为什么这样切 | §10 |
| 知道不做什么与风险 | §11 |

# openpif_core_ooo 微架构蓝图

本文件是 W9 施工图的**架构层**：给出流水线切分、每个结构的职责、参数取值与「为什么这样切」。
信号名/位宽/握手在 `interface.md`；切片与派发在 `waves.md`；无依据的设计假设在
`assumptions_ooo.md`（编号 `A-OOO-NN`）。

**硬约束（W9 §1，逐条不可违反）**：新 top = `openpif_core_ooo`，外部端口与 `openpif_core` **逐条一致**
（机检见 `interface.md` §4）；新 RTL 只落 `rtl/ooo/**` + `rtl/common/openpif_ooo_params_pkg.sv`
（+ 允许的新文件 `rtl/cache/openpif_l1d_ooo.sv` 一类，但本蓝图不建，见 §10-8）；
`rtl/core/**` 与 `rtl/cache/**` 既有文件**零改动**；本蓝图从零给结构，不拷贝任何第三方 RTL。

---

## 0 目标、换算与预算

### 0.1 目标（VERIFIED 输入 + 算术）

| 项 | 值 | 来源 |
|---|---|---|
| 旧核 i10 | 8,581,854 拍 = 1.1652 CoreMark/MHz | `plan/ongoing/baselines.tsv`（LS_TLB_MERGE 行） |
| 7.0 门 | i10 ≤ **1,428,571** 拍 | 10e6 / 7.0 |
| 退休指令 | 3,300,272 条 | `[M1W]` |
| 所需总 IPC / 稳态 IPC | **2.31 / 2.66** | §0.2 |
| 6 宽占用率 | 2.66 / 6 = **44.3%**（4 宽需 66.5%） | 算术；见 `w9_ooo_refactor.md` §0 |

选 6 宽的唯一理由：把「每拍占用」从 4 宽下的 66.5% 降到 44.3%，让分支惩罚与访存停顿有地方消化。
**6 宽不是交付指标**，i10 才是；任何「参数 6 宽但每拍只发 2 条」的实现都算未达标
（见 §5.5 的发射探针判据）。

### 0.2 CPI 预算分配（INFERRED：目标分摊，不是实测）

稳态 CPI 目标 = 1 / 2.66 = **0.376 cyc/instr**。把它拆成 7 行，每行绑一个波次与一个探针
（探针名见 `waves.md` §3），实现者按行交付，总和不超 0.376：

| # | 项 | 预算（cyc/instr） | 占 CPI | 由谁攻 | 探针 |
|---|---|---|---|---|---|
| B1 | 分支误预测（`dir_bad` 4% × 密度 1/7 × 惩罚 10） | 0.057 | 15% | W9.6 + §2.3 | `bpu_mispred_cnt` |
| B2 | L1D 缺失（MPKI 5 × L2 12 拍，与重填并发） | 0.050 | 13% | W9.4 | `l1d_miss_cnt`, `lsu_stall_cnt` |
| B3 | 依赖链停顿（IQ 空 / 唤醒不足） | 0.100 | 27% | W9.3 | `iss_empty_cnt` |
| B4 | 前端供给不足（IB 空 / 重定向气泡） | 0.050 | 13% | W9.1 | `ib_empty_cnt`, `fe_redir_cnt` |
| B5 | 访存端口冲突与 replay（2 ld/拍不够用） | 0.030 | 8% | W9.4 | `ldq_replay_cnt` |
| B6 | 串行点（CSR/fence/sfence/serial 指令） | 0.020 | 5% | W9.5 | `ser_stall_cnt` |
| B7 | 结构性余量（写口冲突、ROB/CP 满、启动成本摊销） | 0.069 | 18% | W9.7 | `commit_full_cnt`, `cp_full_cnt` |
| 合计 | | **0.376** | 100% | | |

> B7 含 188k 拍的启动成本摊销（188,172 / 3,300,272 = 0.057 cyc/instr）。**别把 0.376 当
> 「结构 IPC 上限」**：它已扣掉启动成本，是稳态口径。启动成本本身不可压，只能靠总 IPC 稀释。

### 0.3 三条供给不等式（除法算出来的硬约束）

| 约束 | 数 | 设计要求 |
|---|---|---|
| 组率 | 943k 组 / 1.24M 拍 = **1.31 拍/组** | 2×32B/拍取指 + 组装配 ≥1 组/拍（§3.2） |
| 换名率 | 2.96–3.33 条/拍（drop 10–20%） | 6 宽换名 + 6 宽派发，drop ≤10%（§4） |
| 退役率 | **2.66 条/拍** | 提交 4–6 宽、平均 ≥2.66、突发 ≤6（§6.3） |

一切「加深流水/提频」都不进这张账（CoreMark/MHz 与频率无关）。分数只来自**宽度被真正喂满 +
访存并行 + 分支精度**三件事（`perf_12stage_to7p0.md` §4b）。

---

## 1 总体框图

```mermaid
flowchart TB
  subgraph FE["前端（W9.1）"]
    PCG["openpif_ooo_pcgen<br/>PC 选择 / 2x32B 块指针"]
    UBTB["openpif_ooo_bpu_ubtb<br/>512 / S1 出目标"]
    RAS["openpif_ooo_bpu_ras<br/>32 层"]
    TAGE["openpif_ooo_bpu_tage<br/>TAGE-SC 6 表 + ITTAGE-lite"]
    BTB["openpif_ooo_bpu_btb<br/>2048 x 4 路"]
    L1I["openpif_ooo_l1i<br/>32KB/4 路/2 bank / 2x32B/拍"]
    FET["openpif_ooo_fetch<br/>对齐 / IB 32x32B / 6 条组装配"]
    DEC["openpif_ooo_dec<br/>6 宽译码/展开/拆分/非法"]
  end
  subgraph RN["换名与派发（W9.2）"]
    RAT["openpif_ooo_rat<br/>RAT 32x3 类 + CP 池 64"]
    FL["openpif_ooo_freelist<br/>INT 192 / FP 96 / VEC 64"]
    DSP["openpif_ooo_disp<br/>6 宽入队 / LSQ 分配"]
  end
  subgraph IS["发射与执行（W9.3）"]
    IQ["openpif_ooo_iq x5 队列<br/>ALU24 / MD8 / MEM24 / FP12 / VEC8"]
    ISS["openpif_ooo_iss<br/>7 口独立最老-ready 选择"]
    PRF["openpif_ooo_prf<br/>INT192 + FP96 + VEC64 / 10 写 28 读"]
    ALU["openpif_ooo_ex_alu x4<br/>含 BRU（S10 判向）"]
    MD["openpif_ooo_ex_md<br/>MUL 4 级 / DIV 3–20"]
  end
  subgraph MEM["访存（W9.4）"]
    LSQ["openpif_ooo_lsq<br/>LDQ 48 / STQ 32"]
    DC["openpif_ooo_dcache<br/>32KB/4 路 / 3 级 / WBUF 32 / MSHR 16"]
  end
  subgraph RT["提交（W9.2）"]
    ROB["openpif_ooo_rob<br/>192 项 / 4–6 宽提交"]
    TRC["trace 重放队列 16<br/>（外部观测口 ≤3/拍）"]
  end
  CSR["openpif_ooo_csr_bridge<br/>退休点 CSR / trap / fence"]
  EXT["openpif_csr（复用，语义不改）<br/>openpif_trigger / openpif_mmu / openpif_l2 / openpif_ciu"]

  PCG --> UBTB --> L1I
  PCG --> RAS
  PCG --> BTB
  BTB --> TAGE
  L1I --> FET
  TAGE --> FET
  FET --> DEC
  DEC --> FL
  FL --> RAT
  RAT --> DSP
  DSP --> IQ
  IQ --> ISS
  ISS --> PRF
  PRF --> ALU
  PRF --> MD
  PRF --> LSQ
  ALU --> ROB
  MD --> ROB
  LSQ --> LSQ
  LSQ --> DC
  DC --> LSQ
  LSQ --> ROB
  ROB --> TRC
  ROB --> CSR
  CSR --> EXT
  ROB -->|"冲刷 / 重定向（10 拍惩罚）"| PCG
  ALU -->|"误预测（S10 末）"| PCG
  ROB -->|"BPU 训练（提交时）"| TAGE
  LSQ -->|"ptag 写回"| PRF
  ALU -->|"ptag 写回"| PRF
  DC -->|"load 写回"| LSQ
```

**端口类（7 个，> 换名宽度 6）**：`ALU0..ALU3`、`MD`、`MEM0/MEM1`；FP/VEC 各 1 口由 `iq_fp`/`iq_vec`
在 W9.5 接入。7 口是**上限**而非每拍目标 —— 任一拍最多 6 条发射（换名宽度），因此不会出现
「7 口同时抢 6 个 renaming slot」的死角。

---

## 2 流水线与每级职责

### 2.1 级表（12 级 = 手册 §1.2.2「9–12 级」的上沿）

| 级 | 名 | 职责 | 关键路径预算（FO4，粗） |
|---|---|---|---|
| S1 | `PC` | PC 选择（redirect / 预测目标 / 顺序 +32）；`uBTB` 512 查表出「块 B 的 PC」；`RAS` 查 | uBTB SRAM 读 + 2:1 mux ≈ 10 |
| S2 | `FT` | I-cache 路预测；tag SRAM 读；**I-uTLB 查**（命中当拍出 PA，miss 走 jTLB/PTW，前端冻结） | tag 读 + 16 项 CAM ≈ 12 |
| S3 | `FD` | data SRAM 读（2 bank × 32B）；`BTB` 2048×4 路查；`TAGE-SC` 查（索引 S1 起算）；命中判定 | 单 SRAM 读 + 比较 ≈ 12 |
| S4 | `FA` | 组装配：跨块重对齐、RVC 边界、按「首个预测 taken 分支」截断、≤6 条成组；写 IB | 桶形移位 + 长度前缀和 ≈ 13 |
| S5 | `D1` | 预译码（长度/边界/分支类型/call-ret）；`RAS` 早更新（call/ret 修复） | 小译码表 ≈ 9 |
| S6 | `D2` | 全译码 + 压缩展开 + 拆分（§4.3 拆分表）+ 非法判定 + **端口类绑定** + 目的/源架构号 | 主译码表 + 非法逻辑 ≈ 13 |
| S7 | `RN` | 6 路并行：free list 分配 → 新 ptag；RAT 读（源）+ 写（目的）；ROB 分配；**建 checkpoint** | 6R6W + 分配优先编码 ≈ 14 |
| S8 | `DP` | 6 宽派发入 IQ（按类）；LSQ（LDQ/STQ）分配；依赖位/年龄戳落库 | 6 口入队仲裁 + 满判据 ≈ 12 |
| S9 | `IS` | 每口独立「最老且 ready」选择；发 PRF 读地址（每口 ≤3 源）；写回唤醒记分板 | 24 项 × 3 源优先树 ≈ 13 |
| S10 | `RF` | PRF 数据返回 + 3 源 mux；**BRU 组合比较（方向/目标）**；重定向当拍发出 | SRAM 读 + mux + 比较 ≈ 13 |
| S11 | `EX` | ALU/移位/比较；MUL 首级；MEM 地址生成 + DTLB（CAM 命中当拍 PA）；load 发 L1D | 单 ALU / 单 64×64 片 ≈ 12 |
| S12 | `WB` | 写 PRF（按 ptag，1 拍）；置 ROB `done`；唤醒广播；访存结果回填 | 写口仲裁 ≈ 10 |
| — | `RT` | 提交：ROB 头 ≥1 条 done 则退 4–6 条；释放 ptag、提交 CSR/fence/store、BPU 训练、trace | 迭代（不占流水级，与 S12 同拍） |

**与 `perf_12stage_to7p0.md` §1 的分级差异（有意）**：那份方案把取指压成 S1–S3 三级、后端留 S11=MEM/
S12=WB；本设计把**对齐/组装配**单独提成 S4（跨块桶形移位 + 长度前缀和在 S3 末与 data 读并联不稳），
后端相应少一级（S11=EX、S12=WB，L1D 的 3 级在访存队列内部流水）。**总级数仍是 12，分支惩罚
仍按 10 拍记账**（§2.3）——变的是每级装什么，不是深度。

**时序预算怎么用**：上表是「单级不超 ~14 FO4」的分配，不是签核结论。若某级超预算，**先加流水级
（CoreMark/MHz 不罚），不要加宽组合逻辑** —— 唯一例外是 §2.3 的分支判向（加级会加惩罚，
必须用专用读口而不是加级来解）。

### 2.2 供给与背压（每拍能发生什么）

| 事件 | 每拍上限 | 背压去向 |
|---|---|---|
| 取指块交付 | **2 × 32B** | L1I miss / uTLB miss → 冻结 S2（不再发新 PC） |
| 组装配 | ≥1 组/拍（6 条） | IB 满 → 停 S4 |
| 译码 | 6 uop | IB 空 → D1 空转（前端气泡，不是后端气泡） |
| 换名/派发 | 6 uop | CP 池满 / free list < 32 / ROB 满 / IQ 类满 → 停 S7（**单一 stall 点**） |
| 发射 | 7 口 ≤6 条/拍（宽度截断） | IQ 空 → 该口空转 |
| 提交 | 4–6 条/拍（`COMMIT_W=6`） | ROB 头未 done → 停 RT |

**单一 stall 点原则**：S7 是全核唯一「整段停」的位置；S8..S12 各自只按自己的口背压。
这条是可测的（`rn_stall_cnt` 应等于所有 stall 原因之和，不得有第二个全局冻结信号）。

### 2.3 分支解析级与误预测惩罚（MUST 写清）

| 分支类 | 何时判定 | 依据 |
|---|---|---|
| `jal`（直接跳转） | 目标 = PC + imm，**S6 译码即知** ⇒ S7 可解析（不发往 EX，或发但已确定） | 立即数在译码已展开 |
| 条件分支（beq/bne/blt/…） | 方向 = rs1 vs rs2 比较 ⇒ **S10**（PRF 数据到达同拍） | 需要操作数 |
| `jalr` / `ret` | 目标 = rs1 + imm ⇒ **S10** | 需要操作数 |

**专用读口**：`openpif_ooo_prf` 为 4 个 ALU 口各留 **2 个分支专用读口**（`br_rs1/br_rs2`，共 8 口），
在 S9 与普通操作数同拍发地址、S10 数据到达即比较，**不额外加拍、不走 EX 的 ALU 结果路径**。
这是 `perf_12stage_to7p0.md` §1「惩罚 12 → 8」那条代价的落地方式：付 8 个读口，换 2 拍。

**误预测惩罚 = 10 拍**（定义清楚，实现按它记账）：

```text
T-1: 分支在 S9 发射（选择 + 发 PRF 读地址）
T  : S10 操作数到、方向/目标比较 → 当拍末发 redirect
T+1: S1 用新 PC 取指（S2..S10 里 9 级错误路径被冲刷，IF 侧同时清 IB）
T+9: 正确路径后继指令进入 S9 发射
⇒ 分支发射拍 → 后继发射拍 = 10 ⇒ 惩罚 10 拍（流水空泡 9 拍）
```

该惩罚与 `dir_bad` 一起进 CPI 预算 B1（0.04 × 1/7 × 10 = 0.057）。**若实现者按「S6 解析 ⇒
6 拍」记账，9.x 阶段会发现账差近一倍**（`perf_12stage_to7p0.md` §5 已警告）。

**两级冲刷**（必须区分，否则前端会被执行级冲刷的代价拖死）：

| 类 | 触发 | 冲刷范围 | 代价 |
|---|---|---|---|
| 前端修正 | S3/S4 发现 `uBTB` 目标错、BTB 与 TAGE 不一致、跨块对齐失败 | IB + S1..S4（未派发的组） | 2–3 拍 |
| 执行级冲刷 | S10 误预测 / 异常 / 中断 / `xret` / `fence.i` / `sfence.vma` | 全核（RAT + free list + ROB + IQ + LSQ 后缀） | 10 拍（分支）/ drain + 1（异常） |

---

## 3 前端

### 3.1 PC 生成与预测层次

| 结构 | 容量 | 拍 | 作用 |
|---|---|---|---|
| `openpif_ooo_bpu_ubtb` | 512 项直连 | S1 | 给**块 B** 的 PC（块 A 命中 taken 时块 B = 目标，否则 A+32）。1 拍出结果，就是「不产生气泡地跨块」的关键 |
| `openpif_ooo_bpu_ras` | 32 层 | S1 | call/ret 目标；S5 用译码结果纠正（call 压栈、ret 弹栈） |
| `openpif_ooo_bpu_btb` | 2048 × 4 路（512 set） | S3 | 确认 uBTB：目标 + 分支类型 + 是否 taken |
| `openpif_ooo_bpu_tage` | 1 base bimodal + **4–6 张 tagged** + 1 个 SC；128 bit GHR | S3 | 方向；4 表起步（历史 `{8,13,32,119}`），不达 `dir_bad` 再加表；`SC` 修长历史偏差 |
| `openpif_ooo_bpu_tage`（ITTAGE-lite） | 3 表 × 64 项 | S3 | 间接跳转目标（CoreMark 的 state 机有间接调用） |

**每拍 2 个查询口**（每个 32B 块一个）：`BPU_LK_PORTS=2`。`why`：只做 1 口时，块 B 的下一个 PC
要等下一拍，等于把 2×32B 退化成 1×32B（§0.3 的 1.31 拍/组立刻失守）。

### 3.2 L1I：32KB / 4 路 / 2×32B 每拍

| 项 | 值 | why |
|---|---|---|
| 容量/set | 32 KB / 4 路 / 64B 行 ⇒ **128 set**（7 bit 索引，way 2 bit） | 容量取 32 KB 控面积（`param_baseline.md` §10.1），路数取 4 |
| 路数 | **4 路**（旧核 2 路） | 2 路 + 32B 双块 ⇒ 冲突缺失占 miss 的 ~30%；4 路把这部分压到 <10%，代价是 2 份 tag 阵列 |
| tag 端口 | **2 份**（每块一份） | `why`：不复制 tag 就只能取「同一 64B 行内的两个块」，被 taken 分支打断时白丢半个 slot（CoreMark 实测这类打断占 fetch slot 的 12–18%）。复制 tag 是拿面积换拍数，CoreMark/MHz 只认拍数 |
| data bank | 2 × 32B（按 `PA[5]` 分） | 两个块可能落在不同行/不同 bank，双 bank 才能真的 2×32B/拍 |
| MSHR | 8（`L1I_MSHR`） | 2 路并发取指 + 预取；`miss` 期命中可服务（§7.6） |
| 回填 | 复用现 `openpif_l1i` 的 L2 侧四端口形状（`l1i_l2_req_*` / `l1i_l2_refill_*` 128b×4 拍） | `why`：`openpif_ciu` 的接线不动，W9 只换核内前端 |

### 3.3 IB 与组装配

| 项 | 值 | 说明 |
|---|---|---|
| IB | 32 项 × 32B = 1KB | 缓冲 2 拍突发，吸收 L1I 3 拍的响应抖动 |
| 组 | ≤6 条指令 / ≤2 块 | 组在「首个预测 taken 分支」处截断；组不跨 32B 块边界超过 1 次 |
| RVC | 一个 32-bit 存储槽可放 2 条 16-bit，但**译码 lane 一条一 uop** | 存储视图 vs 译码视图分开，见 `interface.md` §2.1 注 |
| 组元数据 | `fg_id`（6 bit，FTQ 64 项环形） | 分支重定向以 `fg_id` 为界，不用 64-bit PC 比较 |

---

## 4 译码 / 换名 / 派发 / 回滚

### 4.1 6 宽译码

- 每拍 1 组、≤6 条 → 6 个 uop；RVC 展开成 32 位等价 uop（`uop_len=0/1` 保留原长度供 trace）。
- 拆分表沿用 `mas_frontend.md` §4.3（AMO→3 uop、`LxIA`→2、`LDD`→2 等），**拆分后 uop 共享
  `uop_fg_id`**，异常只记在组内最老 uop（精确异常边界不变）。
- 非法/门控在 S6 末判定，命中前不读 GPR、不分配 ptag（`mas_frontend.md` §4.1 同一约束）。
- **端口类绑定在译码完成**（`uop_port`），换名/派发不再改类 —— 避免派发级再做一次仲裁。

### 4.2 换名（6 宽）与三种资源

| 资源 | 容量 | 每拍 | 说明 |
|---|---|---|---|
| RAT | 3 类 × 32 项 × 9 bit | 6 读 + 6 写 | 读源（`rs1/rs2/rs3`）、写目的 |
| Free list | INT 192 / FP 96 / VEC 64 | 分配 ≤6；回收 ≤12 | **FIFO 环形**（不是位图）：`head` 分配、`tail` 退休回收 |
| Checkpoint 池 | **64 项**（每组 1 项） | 建 ≤1 / 恢复 ≤2 读口 | 落 SRAM（1024 bit 宽 × 64），见 §4.3 |
| ROB | 192 项 | 分配 ≤6 | 与换名同拍分配，`rob_idx` 随 uop 下发 |

**Free list 用 FIFO 而非位图**（`why`）：位图快照在回滚后无法区分「快照后被退休归还的 ptag」，
会永久泄漏；FIFO 只需恢复 `head`（`tail` 不回卷），退休归还自然保留，既不漏也不重。
这是老核 `openpif_rat` 位图 + 反向走查方案在新宽度下的必要替换，理由写在 `assumptions_ooo.md` A-OOO-06。

**分配水位**：`free_cnt < FL_LOW_WMK(8)` 时停 S7。`why`：PRF_INT=192 而 ROB=192，最坏情况
「每条 uop 都写目的」需要 192 个物理寄存器；留 8 个余量（> 每拍 6 条分配 + 2）后**有效在飞窗口 = 184 条**，
既不死锁也不浪费（`A-OOO-05`）。

### 4.3 Checkpoint 快照内容与回滚语义

每组建 1 个 checkpoint（`cp_id` 随组进 FTQ/ROB），只在该组**分配过 ptag** 时建立
（纯 store/fence 组不建，`cp_id=63` 表示「无」）。

| 字段 | 内容 | 为什么需要 |
|---|---|---|
| `cp_rat_int[32]` / `cp_rat_fp[32]` / `cp_rat_vec[32]` | 组首时刻的架构→物理映射 | 恢复 RAT 只需一次读 + 一次并行写（6 拍内完成，实际 1 拍广播） |
| `cp_fl_head_int/fp/vec` | 三类 free list 的 `head` 指针 | 回卷分配指针；`tail` 不动（退休归还在回滚后仍然有效） |
| `cp_rob_tail` / `cp_rob_tail_seq` | ROB 尾指针 + `seq` | 走查边界；`seq` 用于「同 ptag 双写」年龄仲裁 |
| `cp_ldq_tail` / `cp_stq_tail` | LSQ 分配指针 | 让被冲刷的 LDQ/STQ 项下一次分配直接覆盖 |
| `cp_fg_pc` / `cp_fg_id` / `cp_epoch` | 组首 PC、组号、冲刷世代 | 前端重取的起点；`epoch` 用于丢弃在飞写 PRF |

**ROB 驱动的 walk-back（回滚的两段式）**：

1. **组边界冲刷**（分支误预测、`xret`、中断）：恢复点 = 冲刷点所在**组的起点** ⇒ 直接读
   checkpoint，1 拍把 RAT/free-head/LSQ 指针全部恢复，前端当拍就能用 `cp_fg_pc` 重取。
2. **组内部分冲刷**（异常落在组内第 2–6 条、`sfence.vma` 之后的部分后缀）：checkpoint 恢复到
   组首后，用 ROB **反向走查**把组内「不该回滚的前缀」重新打回去 —— 走查宽度 6、深度 ≤5，
   1–2 拍完成。走查数据取自 ROB 项的 `{arch_rd, rd_ptag_new, rd_ptag_old}`，无需额外存储。
3. 走查期间 `rn_hold=1`（只停 S7，不停已在 IQ 的指令），走查完成后自动放开。

> `why` 两段式而不是纯走查：纯 ROB 走查在 192 项窗口下最坏 32 拍（192/6），比 10 拍分支惩罚
> 还长；纯 checkpoint 又处理不了组内异常。两段式把「常见路径」压到 1 拍。

**CP 深度与 WBS 的「6 checkpoint」对账**：WBS §2 与 `param_baseline.md` §10.3
都写「6 个 checkpoint」。6 项只覆盖 6 个组（组均 3.5 条 ≈ 21 条），盖不住 192 项 ROB ⇒ 更老的
冲刷只能走 ROB 走查（最坏 32 拍）。因此 **6 是最低档**（纯走查兜底），目标档 64（全覆盖、恢复 1 拍），
中间档 32。判据：`cp_full_cnt` 与冲刷恢复拍数（`cp_restore_lat`）。这是本蓝图中唯一一处
「采纳值大于 WBS 字面值」的参数，理由是可测的（`A-OOO-07`）。

**精确点（MUST 逐条实现）**：

| 事件 | 精确点定义 | 动作 |
|---|---|---|
| 同步异常 | ROB 头项 `exc_vld=1` 且所有更老已退休 | 停提交 → `csr_bridge` 送 `trap(cause/tval/epc=该项 PC)` → 冲刷全部（含该项）→ 从 `mtvec/stvec` 重取 |
| 中断 | 每拍在**提交点**采样 `mip & mie & 使能` | `mepc` = ROB 头项 PC（**不打**该项）→ 冲刷全部 → 从向量重取；不等待 LSQ 清空以外的东西 |
| `sfence.vma` | 该 uop 到达 ROB 头 | 等待 `lsu_idle`（在途访存全应答）→ 发 TLB flush + DVM（`DVM_EN=1`）→ 提交 → 冲刷全部（后续取指的地址翻译必须重来） |
| `fence` | 同 head | 等 LSQ 空（地址全部解析、store 全部进 WBUF）→ 提交；**不冲刷** |
| `fence.i` | 同 head | 等 LSQ 空 → 发 L1I 全失效 + 前端冲刷（`IB` 清空，从下一条的 PC 重取） |
| `xret`（mret/sret） | 同 head | `csr_bridge` 取 `xret_pc` → 提交 → 冲刷全部 → 从 `xret_pc` 重取 |
| `wfi` | 同 head | 进入 LPM 冻结前端；中断到来时从 `mepc=wfi 的下一条` 继续 |
| 调试 halt / PB | 由 `openpif_dm` hook 在提交点插入 | 复用老核语义（`front_stall` + `mepc/dpc`） |

**`fence`/`sfence.vma`/`csrrw satp` 的派发屏障**：这些 uop 一旦进入 IQ，`disp` **停止派发更年轻的
访存类 uop**，直到它完成。`why`：让「屏障」在派发级就受限，比在提交级等 LSQ 排空便宜，
且不需要给 LSQ 加「按 tag 丢弃全部后缀」的复杂路径（该路径老核已有 `idu_lsu_flush_tag`，
新核仍保留用于分支冲刷）。

---

## 5 发射与执行

### 5.1 端口与队列

| 队列 | 口 | 深度 | 内容 | 延迟 |
|---|---|---|---|---|
| `iq_alu` | ALU0..ALU3 | 24 | 整数 ALU/移位/比较/位操作/LUI/AUIPC/`jal`/条件分支/`jalr`/CSR 地址计算 | 1 |
| `iq_md` | MD | 8 | `MUL*`（4 级流水）、`DIV/REM*`（3–20，迭代） | 4 / 3–20 |
| `iq_mem` | MEM0/MEM1 | 24 | load/store 地址 + 访问 | load 3+、（store 1） |
| `iq_fp` | FP | 12 | 复用现 `openpif_fpu`（W9.5 经 adapter 接入，单飞 1 项） | FALU 3 / FMA 4 / FDIV 8–14 |
| `iq_vec` | VEC | 8 | 复用现 `openpif_vu`（同 adapter，2 拍打包） | 见 `mas_backend.md` §4.4 |

- 入队：S8，按 `uop_port` 分队列，**每队列每拍 ≤ 队列口数**；类满即停 S7（不回压单个 lane）。
- 唤醒：S11 结果 + S12 写回两处广播（`ptag` CAM）。唤醒后**下一拍**可见（记分板延迟 1 拍）。
- 选择：每口一棵「最老且 ready」优先树，`ready = 自身三源全就位`；**同拍不同口不得选同一条
  uop**（7 口选择器共用一张 `issued` 位图，S9 内解决，不跨拍）。
- 年龄：`seq`（12 bit，ROB 分配序）比较，环形差 < 2^11 判「更年轻」。

### 5.2 数据通路与依赖延迟

| 生产者 → 消费者 | 延迟（拍） | 机制 |
|---|---|---|
| ALU → ALU | **2** | 生产者 S11 出结果 → S12 写 PRF + 唤醒 → 消费者 S9 选、S10 读（1 拍 PRF）、S11 执行 |
| ALU → 分支（同口） | 2 | 同上；分支在 S10 比较（数据来自 PRF 或 S11 旁路 `ex2rf`） |
| load → 消费者 | **4** | L1D 3 级 + 回填 1 拍 |
| MUL → 消费者 | 4 | 4 级流水，末级写 PRF |
| DIV → 消费者 | 3–20 | 记分板：完成广播置 ready |
| FP/VEC → 消费者 | 3 / 8 / 2 | 复用原单元延迟表（`mas_backend.md` §2.3/§3.4） |

**旁路策略**：只保留一条 `S11 → S10` 的「结果直送」（`ex2rf`，64 bit × 6），覆盖 ALU 背靠背；
其余依赖走 PRF。`why`：全旁路网（每条 lane × 每类源）在 6 宽下是 36 条 64-bit mux，STA 上
不可收敛；而 CoreMark 的 ALU 链只占依赖的 ~30%，用 1 条旁路拿 90% 的收益。

### 5.3 分支单元（BRU）

- 每个 ALU 口内含一个 BRU（`why`：条件分支在 CoreMark 占指令 ~14%，若只给 1 个 BRU 口，
  分支密度高时会在单口排队，实测（`perf_to3p0.md` §1）分支排队占 idle 的 6%）。
- S10 判定：`taken = f(op, rs1, rs2)`；`target = (jalr) ? rs1+imm : pc+imm`。
- 判定当拍与预测比：`(taken != pred_taken) || (taken && target != pred_target)` → `redirect`。
- `jal` 在 S6 已知目标 ⇒ 若预测错，S7 就能 redirect（惩罚 3 拍），不必等到 S10。

### 5.4 执行单元构成

| 单元 | 数量 | 内容 |
|---|---|---|
| `openpif_ooo_ex_alu` | **4** | add/sub/logic/shift/compare/`TST/REV/FF0/FF1/EXT`/LUI/AUIPC + BRU + CSR 地址 |
| `openpif_ooo_ex_md` | **1** | `MUL/MULH/MULHSU/MULHU/*W` 4 级流水（含 `MULA/MULS` 累加档）；`DIV/DIVU/REM/REMU` 迭代 3–20 |
| FP/VEC | 复用 | `openpif_fpu`（FALU/FMA/FDSU 三口在内部仲裁）、`openpif_vu`；W9.5 接 adapter |
| AMO/LR/SC | 在 `iq_mem` + LSQ | 单飞（`lsq_atomic_busy`），L1D 走 RMW 路径 |

### 5.5 发射探针（DoD 0 的硬判据，不是性能账）

必须能证明「6 宽结构真实发生过」：

| 计数器 | 判据 |
|---|---|
| `iss_lane_cnt_ge3` | ≥3 条同拍发射的拍数 > 0（目标稳态占比 ≥55%） |
| `iss_lane_cnt_ge5` | ≥5 条同拍发射的拍数 > 0 |
| `commit_cnt_ge4` | ≥4 条同拍提交的拍数 > 0 |
| `port_alu_busy[4]` | 4 个 ALU 口同拍全忙的拍数 > 0 |

这四个计数器在提交前**不得为凑数而编译掉**（`perf_to3p0.md` §4 的同一纪律）。

---

## 6 PRF / ROB / 提交

### 6.1 PRF

| 项 | 值 | 说明 |
|---|---|---|
| INT 项数 | **192**（`PTAG_W=9`，ptag 1..191） | 见 §4.2 水位 |
| FP / VEC | 96 / 64 | FP ptag 192..287、VEC 288..351 |
| 写口 | **10**（4 ALU + MD + 2 load 返回 + FP + VEC + 1 预留） | 写按 `ptag`，**不等退休**（retire-point 语义只用于架构可见性，不用于写口） |
| 读口 | **28** = 4 ALU×2 + 8 分支专用 + 2 MEM×2 + MD×2 + FP×3 + VEC×3（4 bank × 7 口 + 4→1 交叉开关） | 见 `interface.md` §3.16 端口表 |
| 同 ptag 双写 | `seq` 年龄仲裁取年轻者 | 复用老核 `openpif_prf` 的双键思想（`rob_idx`+`seq`） |
| 冲刷后写 | `epoch` 不匹配即在写口丢弃 | 2 bit 世代，回滚时 +1 |

### 6.2 ROB 192 项

- 字段见 `interface.md` §2.6（`qy_ooo_rob_t`，453 bit × 192，用触发器阵列 —— 需要 6 读（提交）
  + 6 写（完成）+ 4 读（走查）+ 1 读（head 判定），多口小容量只有 flops 可实现）。
- 完成：执行级写 `done`（按 `rob_idx`，不按 `seq`）；`done` 只增不减，冲刷时按 `epoch` 清。
- 提交：从 head 起扫到第一个 `!done` 或 `exc_vld` 或 6 条；**异常项本身不提交**。
- 满：`rob_cnt + 6 > 192` → 停 S7（与 CP/free list 同一 stall 点）。

### 6.3 提交与外部观测口（契约冲突的处理）

内部 `COMMIT_W=6`（4 为最低档）。但外部观测口是**逐条克隆**的，位宽锁死：

| 外部口 | 原位宽 | 新核驱动方式 |
|---|---|---|
| `o_retire_num[1:0]` | 2 bit（≤3） | `min(本拍提交条数, 3)` |
| `o_retire_grp_*` | `RETIRE_W=4` 槽 | 只带前 4 条 |
| `o_retire_vld/pc/insn/len/rd/wdata/has_rd/priv` | 单条 | 取本拍**第 0 条** |
| `o_pad_retire/…_pc` | 3 槽 | 同前 3 条 |

**6 条提交 vs 3 条观测口 ⇒ 必须加 `trace 重放队列`（16 项，≤3 条/拍出队）**，把每次提交的
每条指令**恰好上报一次**（顺序不变）。`why`：直接截断会丢指令，`[M1W]` 的指令计数与
ISS 逐条对拍都会失真；而把提交宽度压到 3 又会违反宽度账（§0.3 退役率 2.66）。
重放队列只在「连续 6 条提交」突发时占用，均值 2.66 < 3 ⇒ 不会持续背压。

---

## 7 访存

### 7.1 队列

| 队列 | 深度 | 分配 | 释放 |
|---|---|---|---|
| LDQ | **48** | S8 派发 | load 写回且提交（提交后 1 拍） |
| STQ | **32** | S8 派发 | store 数据进 WBUF 且提交 |
| WBUF | **32** | 提交时 push | L1D 取走（1–2 条/拍） |
| MSHR | 16 | L1D miss | 重填完成 |

### 7.2 2 load/拍与端口冲突

- `iq_mem` 两个口，每口独立选最老 ready 的 load 或 store。
- L1D 有 **2 个独立读口**（tag ×2、data 2 bank）。同 bank 冲突（两个 load 落同一 32B bank）
  → 较年轻的那个 `replay`（回 IQ 队头，1 拍代价，计数 `ldq_replay_cnt`）。
- load 写回：L1D 3 级（S_a 查 tag / S_b 读 data / S_c ECC + 旋转对齐）+ 1 拍回写 ⇒ **4 拍**。

### 7.3 store 的「提前提交」到底做什么

**不做什么**：store **不得**越过 ROB 头写 L1D（不可撤销的副作用）。
`why`：写内存是架构可见动作，提前写无法在冲刷后回滚。任何「提前写 + 冲刷丢弃」的方案都需要
store 撤销缓冲，代价大于收益。

**做什么（三项，全部在发射后立即做）**：

1. **地址翻译提前**：store 在 S11 就做 DTLB（CAM 命中当拍 PA）与地址计算，不等提交。
2. **数据收集提前**：store 数据在 S11 从 PRF 读入 STQ 项（`stq_data_rdy=1`）。
3. **提交只做 1 拍 push**：ROB 头提交时，STQ 项 `{pa, data, size, attr}` 压 WBUF（单拍），
   store 立刻完成、**不等 L1D 往返、不占后续拍**。L1D 从 WBUF 逐拍 drain（1/拍，可配 2）。

⇒ 「提前提交」= 把 store 的**延迟**挪到发射后、把**可见性**留在提交点。这才是既有语义安全
又有性能的做法。

### 7.4 L1D：32KB / 4 路 / 3 级 / miss 期命中服务

| 项 | 值 |
|---|---|
| 几何 | 32KB、4 路、64B 行、**128 set**（7 bit 索引；`L1D_KB/L1D_WAYS` 可配到 64K/4 路） |
| 流水 | 3 级：`S_a` 路预测 + tag 读 → `S_b` data 读 → `S_c` ECC 校验 + 字节旋转 |
| 写策略 | 写回 + 写分配；`WBUF` 32 项吸收；写合并按 32B |
| MSHR | 16（旧的 1 笔 outstanding 是第二大停顿源，`perf_12stage_to7p0.md` §2） |
| miss 期命中 | **允许**：miss 只占 MSHR，不冻结 LDQ；命中项继续服务（`hit_under_miss=1`） |
| 非阻塞点 | 仅当「MSHR 满」或「LDQ 满」或「同 bank 冲突」时背压 |
| ECC | 复用 `openpif_ecc` 的 SEC-DED（32 bit 粒度 + tag 29 bit），RAMID 2/3 不变 |
| L2 侧 | 端口形状沿用现 `openpif_l1d`（`l1d_l2_req_vld[1:0]`/`…_pa`/`…_type`/`…_wdata[255:0]`；`l1d_l2_rsp_*` 无 ready），`openpif_ciu` 接线不动 |

### 7.5 访存一致性检查（load 越过 store）

- load 在 S11 与 STQ **全部有效项**做地址 CAM（PA 段比较，32 项，按 8B 粒度分组以减少比较器）。
- 命中「更老 store 且数据已就绪」→ 直接前递（`ld_fwd`，不算 replay）。
- 命中「更老 store 但地址未就绪」→ 该 load `replay`（进 IQ 队头），不冲刷。
- 命中「更老 store 且地址就绪但数据未就绪」→ 等数据（记分板），不 replay。
- AMO/LR/SC/`fence` 走 `lsq_atomic_busy` 单飞路径。

### 7.5a 已知权衡：写分配 + 读口背压换正确性（W9.8，2026-11-18）

**现状（as-built）**：可缓存 store 缺失时**在 L1D 写分配**（申请 MSHR → 回填 → 合入字节），
而不是「32B chunk 直发 L2 了事」；同时读口在「更老的 store 还没走到一致点」时**背压**
（WBUF/wq 里同 64B 行的未落盘写 ⇒ `req_rdy=0`）。

**为什么必须这样**（两条实测，见 `assumptions_ooo.md` A-OOO-42/43）：
1. 只直发 L2 不装行 ⇒ 同行更年轻的 load 必然 miss 回填，而回填与那笔写落在**不同 bank
   端口**，CIU/L2 不保证「bank0 写先于 bank1 读」⇒ 读回旧行（m1_rvc：`sd 0x…38` /
   `sd 0x…40` 之后紧跟的 `c.ld` 读到 0）。
2. 回填装的是**整行**，所以背压粒度必须是 64B 行而不是 32B chunk：否则同行另一半
   chunk 的 pending store 会被回填一起装成旧值。

**代价（实测）**：每笔缺失 store 多一次回填；`m1_boot` 887→934 拍、`m1_load_ext`
389→414 拍（`m1_prefetch` 518 不变）。属**正确性换周期**，接受。

**升级路径**：`store→load` 前递（store 不进阵列、也不等它落盘，就直接给同 64B 行的年轻
load 供数）——可同时拿回周期与正确性；需要 L1D 侧对 WBUF（32 项）+ wq（8 项）做 CAM
字节合并树，并在 MSHR 回填路径上叠加同样的字节合并。**本片已实现其中一半**：响应拍
（`c_data_m`）已把 WBUF/wq 里同行的未落盘字节合并进读响应（见 `probe_ld_wb_merge_cnt`），
因此「年轻 load 读到旧行」已不可能；剩下的优化空间是取消读口背压、把周期拿回来。

**禁止回退**：把 store 缺失改回「32B chunk 直发 L2、不装行」是**禁退动作** —— 它会重新
引入 m1_rvc 的 store→load 不可见（回填与写在 L1D 的 bank 端口上无跨 bank 顺序保证）。
同理，去掉读口对「同行未落盘写」的背压/合并也是禁退。任何为了跑分的改动都必须先过
`tb_openpif_ooo_dcache` 的 `D14`（含 `D14.2b`）与 `m1_rvc`。

### 7.6 前端与访存的解耦

L1D miss、MSHR 满、WBUF 满只背压 `iq_mem` 与 `disp`（LDQ/STQ 满时），**不得**冻结前端。
`why`：老核最大单点是 `mem_busy` 全局冻结前端（`front_stall` 27.9%），W9 用「队列满才背压」
替换 —— 这条是 `perf_to3p0.md` E2 的直接教训，不是新发明。

---

## 8 中断 / 异常 / CSR / 触发器 / LPM 接入

**原则：语义一行不改，`openpif_csr` 一字不改。** 新核只做「时序适配」。

| 面 | 老核做法 | 新核做法（`openpif_ooo_csr_bridge`） |
|---|---|---|
| CSR 读写 | EX 级直接组合读、WB 级写 | **退休点执行**：CSR uop 在 IQ 里等 `uop_aged=1`（= 到达 ROB 头且更老全退）→ S11 执行、经 bridge 单拍访问 `openpif_csr` → 写 PRF → 次拍提交。非法访问的异常在**执行时**就已知，记 ROB 项，在提交边界上报 |
| trap 进入 | 组合优先级链（`mem_exc_take`/`ex_take_trap`） | 只有**一个**入口：ROB 头异常项 → 停提交 → `csr_bridge` 发 `trap_vld/cause/tval/epc` → 全冲刷 |
| 中断 | 提交点采样 | 同上；`mepc` = ROB 头 PC（不提交该项） |
| `xret` | WB 级 | 头部执行 → 取 `xret_pc` → 全冲刷 |
| `sfence.vma` / `fence.i` / `fence` | 组合阻塞 | 头部执行 + 派发屏障（§4.3） |
| `openpif_trigger` | 退休观测 + EX 地址比较 | 提交组逐条比较（最多 6 条/拍，`trigger` 原语按 1 条/拍串行送入）；load/store 地址断点在 S11 比较，命中即在 ROB 项打异常 |
| `openpif_pmu` | 事件总线 | 直接复用；新增 `pmu_ooo_*` 事件（发射 lane 数、miss 期命中、replay） |
| LPM（`openpif_core_lpm`） | WFI 冻结前端 | `wfi` 在头部提交后置「冻结 S1–S4」；唤醒走原中断待决路径 |
| DVM / CMO / snoop / L2 共享口 | core 顶层直连 | 原样透传：`o_core_dvm_*`、`i_core_snoop_*`、`o_core_l2_*` 全部由新 top 直接前推到 `openpif_ooo_l1i`/`openpif_ooo_dcache` |

**为什么 CSR 不在执行级投机读**：`csr` 的读值依赖当前特权态与更老指令的写（如 `mstatus`
被前一条 `csrw` 改），投机读需要版本化 CSR 或在冲刷后重放 —— 两条都要重写 `openpif_csr` 语义，
违反「不重写语义」的约束，且收益为 0（CSR 指令在 CoreMark 里 ≈0.3%）。

---

## 9 参数表（目标值 / 依据 / 可回退中间档）

全部落 `rtl/common/openpif_ooo_params_pkg.sv`（单一真源），模块只引用不重定义。

> **基线档一列不凭记忆写**：目标值与基线档取值 MUST 出自 `param_baseline.md`（每条带依据）。
> 本文件只负责「本仓采纳值 + 自洽理由」——目标值必须能由宽度/端口/队列深度推出吞吐（§0.3），
> 不得出现无推导的数字。

| 参数 | 目标 | 中间档 | 最低档 | 依据 | 基线档 |
|---|---|---|---|---|---|
| `RENAME_W` | 6 | 5 | 4 | §0.1 宽度账（44% 占用）；4 宽需 66.5%，逼死前端 | 见 `param_baseline.md` |
| `DECODE_W` | 6 | 5 | 4 | 与 `RENAME_W` 同宽（否则换名饿死） | 见 `param_baseline.md` |
| `DISPATCH_W` | 6 | 5 | 4 | 同 `DECODE_W`（包内已改名 `DISPATCH_W`） | 见 `param_baseline.md` |
| `COMMIT_W` | 6 | 5 | 4 | §0.3 退役 2.66/拍，突发要能到 6 | 见 `param_baseline.md` |
| `ROB_DEPTH` | 192 | 160 | 128 | `perf_12stage_to7p0.md` §2（128→192）；再大收益 <1% | 见 `param_baseline.md` |
| `PRF_INT_N` | 192 | 160 | 128 | 与 ROB 同量级；水位见 `FL_LOW_WMK` | 见 `param_baseline.md` |
| `PRF_FP_N` / `PRF_VEC_N` | 96 / 64 | 96 / 64 | 64 / 64 | FP 在 CoreMark ≈0；基线档 FP 64，本仓 9-bit ptag 有余量故取 96（A-OOO-29） | 见 `param_baseline.md` |
| `FL_LOW_WMK` | 8 | 16 | 32 | 水位只需 ≥ 每拍分配数(6)+2 防死锁；8 是激进档，回退档取更保守的 16/32（窗口更小） | 见 `param_baseline.md` |
| `CP_POOL`（+ `CHECKPOINTS`） | 64 | 32 | 6 | §4.3；64 = 192/3 全覆盖。`CHECKPOINTS=6` 是 WBS 最低档：只覆盖 6 组，更老冲刷走 ROB 走查（`A-OOO-07`） | 见 `param_baseline.md` |
| `LDQ_DEPTH` | 48 | 40 | 32 | 2 load/拍 × L2 往返 ~24 拍 ≈ 48（A-OOO-21） | 见 `param_baseline.md` |
| `STQ_DEPTH` | 32 | 24 | 16 | store 密度 ~1/8 × 窗口 184 | 见 `param_baseline.md` |
| `WBUF_DEPTH` | 32 | 24 | 16 | store drain 抖动；8→16 是旧核已证收益项 | 见 `param_baseline.md` |
| `L1D_MSHR` | 16 | 8 | 8 | MPKI 5 下 8 项常满（`perf_12stage_to7p0.md` §2） | 见 `param_baseline.md` |
| `L1I_MSHR` | 8 | 4 | 4 | demand 4 + 预取 4；2×32B/拍 × 4 拍响应 | 见 `param_baseline.md` |
| `FETCH_BLOCKS` | 2 | 2 | 1 | §3.2；1 = 退回 32B/拍（已知上限 ~3 CD/MHz） | 见 `param_baseline.md` |
| `IB_DEPTH` | 32 | 16 | 8 | 每项 32B；吸收 L1I 3 级流水的响应抖动 | 见 `param_baseline.md` |
| `FTQ_DEPTH` | 64 | 64 | 32 | ≥ ROB 内最老组跨度（192/3 ≈ 55 组），GHR 回读的前提（`A-OOO-28`） | 见 `param_baseline.md` |
| `L1I_WAYS` | 4 | 4 | 2 | §3.2 冲突缺失；32KB/4 路/64B ⇒ 128 set | 见 `param_baseline.md` |
| `BTB_ENTRIES` | 2048 | 1024 | 1024 | 手册表 1.1 可配 1024/2048；路由取 4 路（512 set） | 见 `param_baseline.md` |
| `UBTB_ENTRIES` | 512 | 256 | 128 | 1 拍出目标，容量换命中率 | 见 `param_baseline.md` |
| `TAGE_TABLES` | 6 | 4 | 4 | 4 表起步（历史 `{8,13,32,119}`）→ 不达 `dir_bad` 再加表（§10-13） | 见 `param_baseline.md` |
| `GHR_W` | 128 | 128 | 64 | TAGE 最长历史 119 位 ⇒ 128；存 FTQ（`A-OOO-28`） | 见 `param_baseline.md` |
| `ITTAGE_TBL`（×64 项/表） | 3 | 2 | 0 | 间接跳转；0 = 关（CoreMark 影响 <1%） | 见 `param_baseline.md` |
| `RAS_DEPTH` | 32 | 16 | 12 | 调用深度；旧核 12 | 见 `param_baseline.md` |
| `BPU_LK_PORTS` | 2 | 2 | 1 | §3.1；1 口 = 2×32B 失效 | 见 `param_baseline.md` |
| `IQ_ALU_DEPTH` | 24 | 20 | 16 | 4 口 × 6 项，覆盖 ALU 突发 | 见 `param_baseline.md` |
| `IQ_MD_DEPTH` | 8 | 6 | 4 | 乘除单飞 | 见 `param_baseline.md` |
| `IQ_MEM_DEPTH` | 24 | 20 | 16 | 2 口 × 12 | 见 `param_baseline.md` |
| `IQ_FP_DEPTH` / `IQ_VEC_DEPTH` | 12 / 8 | 8 / 6 | 8 / 4 | 复用原单元，单飞 | 见 `param_baseline.md` |
| `ALU_PORTS` | 4 | 4 | 4 | **W9 §1 C4 禁退**：不得下调 | 见 `param_baseline.md` |
| `MEM_PORTS` | 2 | 2 | 2 | **禁退**（2 ld + 2 st 能力） | 见 `param_baseline.md` |
| `MD_PORTS` | 1 | 1 | 1 | MUL/DIV 合口 | 见 `param_baseline.md` |
| `PTAG_W` | 9 | 9 | 8 | 192 INT + 96 FP + 64 VEC = 352 值 | 见 `param_baseline.md` |
| `SEQ_W` | 12 | 12 | 10 | 环形年龄比较，半窗 2048 ≫ 192 | 见 `param_baseline.md` |
| `PRF_NWR` | 10 | 10 | 10 | 4 ALU + MD + 2 load 返回 + FP + VEC + 1 预留 | 见 `param_baseline.md` |
| `PRF_NRD` | 28 | 20 | 14 | 4 ALU×2 + 8 分支专用 + 2 MEM×2 + MD×2 + FP×3 + VEC×3（§10-12） | 见 `param_baseline.md` |
| `TRC_DEPTH` | 16 | 8 | 4 | §6.3；均值 2.66 < 3 ⇒ 不背压 | 见 `param_baseline.md` |
| `COMMIT_LANE_OBS` | 3 | 3 | 3 | 外部口 `o_retire_num[1:0]` 锁死 | 见 `param_baseline.md` |

### 9.1 与参数包 as-built 的名字对照（`rtl/common/openpif_ooo_params_pkg.sv`）

参数包的**名字**是唯一真源（`interface.md` §1.2 的纪律）；本表的「本蓝图名」只在文档里出现，
实现侧一律用包内名。W9.0c 已先落一版包，对照如下：

| 本蓝图名 | 包内名 | 状态 |
|---|---|---|
| `DISP_W` | `DISPATCH_W` | 已改名，一致 |
| `ROB_N` | `ROB_DEPTH` | 已改名，一致（192） |
| `CP_NUM` | `CP_POOL`（64）/ `CHECKPOINTS`（6） | 两个档都在包里：`CHECKPOINTS` = WBS 档，`CP_POOL` = 目标档 |
| `LDQ_N` / `STQ_N` | `LDQ_DEPTH` / `STQ_DEPTH` | 已改名，一致（48 / 32） |
| `WBUF_N` | `WBUF_DEPTH` | 已改名，一致（32） |
| `IB_N` | `IB_DEPTH` | 已改名，一致（32） |
| `BTB_N` / `UBTB_N` | `BTB_ENTRIES` / `UBTB_ENTRIES` | 已改名，一致（2048 / 512） |
| `TAGE_TBL` | `TAGE_TABLES` | 已改名，一致（6；起步按 4 表跑） |
| `RAS_N` | `RAS_DEPTH` | 已改名，一致（32） |
| `EX_ALU_N` / `EX_MEM_N` / `EX_MD_N` | `ALU_PORTS` / `MEM_PORTS` / `MD_PORTS` | 已改名，一致（4 / 2 / 1） |
| `IQ_*_N` | `IQ_*_DEPTH` | 已改名，一致（24/8/24/12/8） |
| `TRACE_BUF_N` | `TRC_DEPTH` | 已改名，一致（16） |
| `FE_BLK_N` | `FETCH_BLOCKS` | 已改名，一致（2） |
| `PRF_INT_N` / `PRF_FP_N` / `PRF_VEC_N` / `PRF_NWR` / `PRF_NRD` | 同名 | 一致（192 / 96 / 64 / 10 / 28） |

**待收口（W9.0c/包 owner 需补的 3 项，本蓝图已给出取值）**：

| 缺项 | 本蓝图取值 | 为什么必须补 |
|---|---|---|
| `GHR_W` | 128 | TAGE 最长历史 119 位；FTQ 项与 `bpu_tage` 的端口宽度都依赖它（`A-OOO-28`） |
| `ITTAGE_TBL` | 3（每表 64 项） | `bpu_tage` 例化参数；现在包里没有，实现会写字面量 |
| L1I/L1D 几何 | `L1I_WAYS=4`、128 set、`L1D_WAYS=4`、128 set | 新 `l1i`/`dcache` 的 set/索引位宽从它推导；写字面量会与 `openpif_params_pkg` 的 2 路口径打架 |

另：包内现有一处**自相矛盾**必须删——`PRF_RPORT = (ALU+MD+MEM)*2 = 14` 与 `PRF_NRD = 28`
并存。以 `PRF_NRD = 28` 为准（读口分配见 `interface.md` §3.16），`PRF_RPORT` 应删除或改成
`4*2 + 8 + 2*2 + 2 + 3 + 3`。

**「禁退」机检**：`ALU_PORTS≥4`、`MEM_PORTS=2`、`COMMIT_W≥4`、`RENAME_W≥4`、`DECODE_W≥4` 由
`utils/ooo_gate.sh` 在编译前对参数包做 `rg` 断言（与 `utils/no_revert_check.py` 同精神）；
诊断开关（如 `DBG_DISABLE_ALU3`）MUST 在提交前移除。

---

## 10 关键取舍（每条一句 `why`）

1. **6 宽而不是 4 宽**：4 宽要 66.5% 占用才到 2.66 IPC，实测这一类机器占用上限 ~45–55%；
   6 宽把要求降到 44.3%。面积差 ~20%，但 7.0 只在 6 宽下可达。
2. **12 级而不是更深**：级数只换 fmax、不换 CoreMark/MHz，每加一级就把分支惩罚 +1
   （§2.3 已按 10 拍记账）。选 12 是因为 6 宽 + 4 路 L1I + 24 项 ALU 队列在 12 级内每级 ≤14 FO4。
3. **分支在 S10（ISS+1）判向 + 8 个专用读口**：把惩罚从 12 压到 10，代价是 8 个读口与一条
   64-bit 比较路径。`why`：`dir_bad=4%` 下每减 1 拍值 0.0057 cyc/instr（CPI 的 1.5%），
   而读口只在 PRF 上增加面积、不增加关键路径（S10 的路径本来就等 SRAM 读）。
4. **checkpoint 快照 + ROB 组内走查**（§4.3）：纯走查在 192 项窗口下最坏 32 拍；
   纯快照处理不了组内异常。两段式把常见路径压到 1 拍、把面积压到 64×1024 bit 的 SRAM 池。
5. **L1I 双 tag 端口**（§3.2）：不复制 tag 就只能取同一 64B 行内的两块，被 taken 分支打断
   白丢 12–18% 的 fetch slot。复制 tag 是「拿面积换拍数」，CoreMark/MHz 只认拍数。
6. **L1D 双读口 + 同 bank replay**：真双端口 SRAM 面积翻倍；按 `PA[5]` 分 bank + replay
   在 CoreMark（顺序数组遍历）里 replay 率 <3%，是这一档的性价比点。
7. **store 不在提交前写 L1D**（§7.3）：不可撤销的副作用无法回滚；把「提前」做在地址翻译与
   数据收集上，提交只 push WBUF 单拍。这条与「提前提交」的字面说法**不冲突**，但实现者
   常把它做成越过 ROB 写内存 —— 明确禁止。
8. **不新建 `rtl/cache/openpif_l1d_ooo.sv`**：W9.4 的文件域许可包含该路径，但新 L1D 与 LSQ、
   WBUF、MSHR、replay 强耦合，拆两个文件只会让 `rtl/ooo/lsu/**` 的 owner 与 `rtl/cache/**`
   的既有文件边界打架。落地路径统一为 `rtl/ooo/lsu/openpif_ooo_dcache.sv`（**决定，不再讨论**）。
9. **CSR 在退休点执行**（§8）：投机读 CSR 需要版本化或重放，等于重写 `openpif_csr` 语义；
   CSR 指令占比 0.3%，收益为 0。
10. **FP/VEC 不重写**：复用 `openpif_fpu`/`openpif_vu` + adapter（单飞、2 拍打包）。`why`：
    它们在 CoreMark 中占比 ≈0，重写只会把 W9 的工期从「宽度+访存+分支」三件事上分走。
11. **`fence`/`sfence` 用派发屏障而不是 LSQ 全冲刷路径**：屏障在派发级受限，代价是几条
    不派发；而「按 tag 丢弃全部后缀」需要 LSQ 全 CAM + 重放，复杂度不对等（这类指令 <0.1%）。
12. **PRF 读口取 28 个（基线档 14+）**：8 个分支专用读口是惩罚 10 拍的直接代价（§2.3），
    其余 20 个按「每口 × 每源」算。PRF 读口是 mux 面积，不进关键路径的串行段（S10 本来等 SRAM）。
13. **TAGE 起步 4 表、按 `dir_bad` 增到 6 表**：基线档 4 表（历史 8/13/32/119 量级），直接上 6 表
    要多两份长历史表却未必用到；先用 4 表测 `dir_bad`，不达 4% 再加（加表只动 `bpu_tage` 一处）。
14. **trace 重放队列**（§6.3）：外部观测口位宽锁死 3 条，而内部提交 6 条；重放队列让它
    「恰好一次」而不是「截断」。这是契约克隆带来的必付成本，不是可选项。

---

## 11 不做项与已识别风险

**不做**：

- 不重写 `openpif_l2` / `openpif_ciu` / `openpif_busif` / `openpif_csr` / `openpif_mmu`（只做接线与适配）。
- 不做 SMT、不做多核簇内共享前端、不做向量长度 >128。
- 不做「参数 6 宽但默认 4 宽」的伪实现（W9 §1 C4 / `no_revert_check.py` 会红）。
- 不做超线程式 IQ 压缩、不做 memory renaming / store-to-load 预测（收益 <1%，风险高）。
- 不在 W9 内动 PD/时序收敛（`synth_gate.md` 的口径不变，W9 只保证结构可综合：无 latch、
  无组合环、无 `initial` 功能逻辑）。

**风险（按影响排序，均登记在 `assumptions_ooo.md`）**：

| 风险 | 影响 | 缓解 |
|---|---|---|
| CP 快照面积（64×~1000 bit） | 面积 +8%，可能挤爆 SRAM 预算 | 落 SRAM；`CP_NUM=32` 中间档；`cp_rat_vec` 在 W9.5 前不建（A-OOO-07） |
| ROB 453 bit × 192 触发器 | 面积/功耗 | 去掉 `rob_pc`（用 `fg_id`+`slot` 还原）可省 55 bit；作为 W9.7 的优化项（A-OOO-08） |
| S9 选择树 24 项 × 3 源 × 7 口 | 关键路径 13–15 FO4 | 分两级选择（先按 ready 位与 age 分组），必要时把「选」与「读地址」分拍（+1 延迟） |
| L1I 双 tag 端口 | 面积与功耗 | `L1I_2BLK_1TAG` 中间档（同 64B 行限制） |
| `dir_bad ≤4%` 是否可达 | B1 预算 15% | TAGE-SC 6 表 + 16 历史；W9.6 有独立验收与探针，未达则先修预测不回退宽度 |

---

## 12 与既有文档的关系

| 文档 | 本文件对它的引用方式 |
|---|---|
| `plan/ongoing/w9_ooo_refactor.md` | 波次/切片/里程碑的唯一来源；本文件只细化到「结构 + 参数 + 语义」 |
| `plan/ongoing/perf_12stage_to7p0.md` | CPI 预算、分支惩罚、供给不等式的原始推导 |
| `plan/ongoing/perf_to3p0.md` | 老核瓶颈（`mem_busy` 全局冻结、单 outstanding、组首预测）的证词 |
| `spec/design/mas_frontend.md` | uop 字段命名唯一集（D-11）、拆分表、BPU 语义 |
| `spec/design/mas_backend.md` | 写回/完成广播契约、CSR 端口、FP/VEC 延迟 |
| `interface.md` | 端口表、结构体字段、外部契约机检 |
| `waves.md` | 切片 → 任务 → 探针 → 预期 i10 |
