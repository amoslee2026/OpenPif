---
title: "OpenPif（原 OPENPIF）Go cycle-accurate 性能模型契约"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [model, go, cycle-accurate, coremark, performance]
related_docs:
  - architecture.md
  - microarch/interface.md
  - perf_model.md
section_meta: []
---

# Go cycle-accurate 性能模型契约

| 我需要… | 章节 |
|---|---|
| 看 Go 包布局与归属 | §1 |
| 看 ISA 功能层冻结 API | §2 |
| 看时序模型必须建模的结构 | §3 |
| 看 CoreMark 运行与评分口径 | §4 |
| 看验收判据 | §5 |

用途：在写 RTL 之前，用 Go 实现 **cycle-accurate** 的 OpenPif 模型，跑真实 CoreMark ELF，
产出 `cycles/iteration`、`CoreMark/MHz`、IPC 与分项计数；微架构迭代以模型证据为准。
模型校准锚点为 `openpiflike` + F-ELF `7.2 ±10%`；RTL 当前性能硬门为 **SC-1-17 asm10 ≥7.2**（legacy S-ELF ≥9.0 / SC-1-11 已 waived，历史参考）。

## 1 工作区与包布局

| 路径 | 内容 | 归属 |
|---|---|---|
| `models/model_v2/go.mod` | module `openpif/model`，go 1.22 | 主 session |
| `models/model_v2/isa/` | RV64IMA+C 译码 + 功能语义（寄存器/CSR/trap/内存访问） | GoISA |
| `models/model_v2/mem/` | 平坦内存、ELF segment 装入、MMIO（`tohost`）、字节序 | GoISA |
| `models/model_v2/elf/` | ELF64 loader（`debug/elf` 封装） | GoISA |
| `models/model_v2/cfg/` | `Config`，字段与 `openpif_params_pkg.sv` 一一对应 | GoTiming |
| `models/model_v2/core/` | 流水线时序模型（`openpif` 13 级；`openpiflike` 校准档按 OpenPif 的 12 级口径，见 §3.4）：BPU/I-cache/ibuf/decode/rename/dispatch/ROB/IQ/PRF/LSU/L1D/L2/retire | GoTiming |
| `models/model_v2/cmd/iss/` | 纯功能 runner：执行 ELF，输出 dynamic instruction 数、tohost、CRC | GoISA |
| `models/model_v2/cmd/coremark/` | 时序 runner：执行 CoreMark，输出 cycles、IPC、CoreMark/MHz | GoTiming |

依赖方向单向：`core` → `isa` / `mem` / `cfg`；`isa` 不依赖 `core`。禁止 core 之外出现周期概念。

## 2 ISA 功能层 API（冻结）

```go
package isa

type Class uint8
const (
    ClassIllegal Class = iota
    ClassLui; ClassAuipc; ClassJal; ClassJalr
    ClassBranch; ClassLoad; ClassStore
    ClassOpImm; ClassOp; ClassOpImm32; ClassOp32
    ClassMul; ClassDiv; ClassAmo; ClassLrSc
    ClassFence; ClassSystem; ClassCsr; ClassNop
)

type Inst struct {
    Raw      uint32
    PC       uint64
    Len      uint8   // 2 or 4
    Class    Class
    Rd, Rs1, Rs2 uint8
    Imm      int64
    MemSize  uint8   // 1,2,4,8
    Signed   bool
    AmoOp    uint8   // 0=none, 1=lr, 2=sc, 3=swap, 4=add...
    CsrAddr  uint16
    CsrOp    uint8   // 0=nop,1=rw,2=rs,3=rc
    IsCompressed bool
}

type Bus interface {
    Read(addr uint64, size uint8) (uint64, error)
    Write(addr uint64, size uint8, val uint64) error
}

type State struct {
    X       [32]uint64
    PC      uint64
    CSR     map[uint16]uint64  // 仅实现所需 CSR；未实现 = illegal
    Retired uint64
}

type Trap struct { Cause, Tval uint64 }

// Decode 读取 pc 处的 32-bit word（小端）；若低 2 位非 11 则按 16-bit 压缩指令译码。
func Decode(pc uint64, word uint32) (Inst, error)

// Exec 执行一条已译码指令；返回下一条 PC（顺序指令 = pc+Len）。
// 控制流指令在这里计算实际方向和目标（时序模型据此校验预测）。
func Exec(st *State, in Inst, bus Bus) (nextPC uint64, trap *Trap)
```

约束：
- 实现 RV64I、M、A、C；不实现 F/D/V（CoreMark 不用；RTL 阶段另测）。
- CSR 最小集：`mstatus/misa/mtvec/mepc/mcause/mtval/mhartid/mcycle/minstret/mcounteren`；
  见 `Exec` 的 README 表格；未实现 CSR 访问 → `ClassIllegal`。
- 内存访问一律通过 `Bus`，错误以 exception 返回，不 panic。
- 单元测试：每条指令类至少 1 个用例；RVC 边界、符号扩展、`x0` 写忽略、AMO/LRSC、`fence.i`。

## 3 时序模型（core）契约

### 3.1 参数

`cfg.Config` 字段与 `rtl/common/openpif_params_pkg.sv` 同名同义：
`CoreWidth, RetireWidth, IssuePorts, RobEntries, PrfInt, PrfFp, IqInt, IqFp, IqMem,
LqEntries, SqEntries, MshrD, MshrI, L1IKB, L1DKB, L1Ways, L2KB, L2Ways,
BTBEntries, UBTBEntries, TageTables, IttageEntries, RasEntries, LoopBufUops,
MispredictPenalty, LoadUseLat, FetchBytes`。

### 3.2 必须建模的结构

| 结构 | 行为要求 |
|---|---|
| `F1` | PC 选择、uBTB/FTB/BTB 查询、I-cache 路预测；taken 分支目标在 1 拍内产生 |
| `F2` | I-cache tag/data + ITLB 并行；hit 2 拍（`F1`/`F2`）；miss 走 MSHR-I，非阻塞 |
| `F3` | 32 B/cycle（2×16 B bank）对齐、RVC 拼接、写入 ibuf（32 条/48 uop） |
| `D1/D2` | 4-wide 译码，RVC 展开；每拍最多 4 uop |
| `R1/R2` | 4-wide rename + dispatch；ROB/IQ/LSQ 分配；结构满则 stall 且不越序 |
| `I1/I2` | issue 选择 6 端口；PRF 读；唤醒延迟按 FU |
| `E1/E2/M1` | ALU/Branch 1 拍；MUL 3 拍；DIV 可变（模型用固定 8/16/24 拍按迭代次数）；LSU：AGU 1 拍 + L1D 2 拍 |
| `W1` | 4-wide 按序 retire；store 在 retire 后提交到 L1D |
| BPU | uBTB + BTB + TAGE（4 张 tagged 表：历史 8/16/32/64、2048 项、10 位 tag、3 位 ctr、1 位 useful，每表 28,672 b；`T0` 4096×2 b；方向合计 122,880 b）+ ITTAGE 256 + RAS(32)；`GHR` 256；无统计校正器/loop predictor；mispredict 由 `Exec` 实际结果驱动 |
| L1D | 64 KB 8-way，VIPT 1 alias bit，16 MSHR，2 load/1 store 访问口；store-to-load forwarding（命中判定） |
| L1I | 64 KB 8-way，8 MSHR，2 拍 hit，non-blocking |
| L2 | 1 MB 16-way，10 拍 hit（可配），双 bank；L1 miss 等待 L2 |
| 预测/恢复 | mispredict：`E1` 末 flush，9 拍 penalty；checkpoint 恢复 RAT（模型按 tag 截断） |

### 3.3 输出与计数

`models/model_v2/core` 每 tick 维护并最终导出：

| 计数 | 含义 |
|---|---|
| `cycles` | 总周期 |
| `retired` | 退休指令数 |
| `ipc` | `retired/cycles` |
| `mispredicts` / `branches` | 方向与目标错误 |
| `fetch_stall_cycles` | icache miss / ibuf full / redirect |
| `load_use_stalls` | load 立即使用造成的发射阻塞 |
| `l1d_miss` / `l2_miss` | 缺失次数 |
| `iq_empty_cycles` | 各 IQ 空且可发射指令为 0 |

CLI：`go run ./cmd/coremark --elf <path> --iters <N> --cfg default`，
输出一行 JSON：`{"cycles":…,"retired":…,"ipc":…,"cm_per_mhz":…,"crc_ok":true,…}`。

`cm_per_mhz = iters * 1e6 / cycles`（与 `plan/goal.md` 定义一致；`iters` 取自 ELF 运行参数）。

### 3.4 级数与校准口径（12 vs 13）

级数归属（`architecture.md` §3、§6 为唯一来源）：

| 核 | 级数 | 来源 |
|---|---|---|
| 厂商 A OpenPif（发布 7.2 CoreMark/MHz 的那颗核） | **12**（手册 §1.2.2 p.29 标称 9~12，取区间上界） | `architecture.md:210-213` |
| OpenPif（本设计，原 OPENPIF） | **13**（`F1..W1`） | `architecture.md` §3 |

因此：**`openpiflike` 校准档是 12 级、4-wide、3-retire 的 OpenPif 框架**（另加 L1 64K 2-way、
64 Kb BI-MODE、BTB 1K 2-way、RAS 12、9 拍 penalty），7.2 这个数只对 12 级 OpenPif 成立，
不是对 13 级 OpenPif 的期望值；`openpif` 档才是 13 级。任何"7.2 vs 本设计分数"的并列必须
写明两侧级数（`architecture.md:212-213` 的同一条要求）。

实现现状与代价记账：`cfg.Config` **没有** `StageCount` 字段（`models/model_v2/cfg/cfg.go`），
时序内核不含逐级 FIFO，`cycles` 完全由 §3.2 的延迟常数导出
（`MispredictPenalty=9`、`LoadUseLat=4`、I-cache hit 2 拍、L2 10 拍）。所以：

- 两个档的 cycle 记账都**不含**级数带来的额外周期；`openpiflike` 的 12 级框架与其常数自洽
  （`MispredictPenalty=9`、`LoadUseLat=4` 取 OpenPif 公开值；I-cache 命中 2 拍、L2 10 拍是
  `Config` 的可配常数），因此不存在"13 级几何冒充 12 级校准"的情况。
- OpenPif 相对 12 级多出的那 1 级，按 `architecture.md:111` 的解耦划分落在 `F1`–`F3` 与
  `D1`/`D2` 之间的 instruction buffer 边界内：ibuf 有货时不给 mispredict / load-use 链路加拍。
  这是**乐观偏置**，必须在报告里声明，不得据此声称模型已计入 13 级代价。
- 该偏置的量化上限（按 `perf_model.md` §5 当前一轮计数，ELF 重定基后按新计数复算）：误预测
  `3,744` 次、`cycles = 154,673`，若每 mispredict 多 1 拍则 `cycles` 增加
  `3,744 / 154,673 ≈ 2.4 %`，落在校准带 `±10 %` 内，但**不得**在带外解释分数差。
- 若后续内核引入逐级 FIFO（把级数计入 `cycles`），`openpiflike` 必须置 `StageCount=12`、
  `openpif` 置 13，并重跑 `7.2 ±10 %` 校准；本节的"不计级数"免责说明随之删除。

校准读法（防止误读为 13-vs-12 对比）：`openpiflike` 的 `score` 只回答"同一组延迟常数下，
OpenPif 的宽度/退休/预测器/Cache 配置能到多少"；它**不是**对 OpenPif 13 级几何的预测，
也不得用来折算 OpenPif 的 SC-1-17（asm10 ≥7.2）门槛；legacy S-ELF 9.0/SC-1-11 已 waived。

## 4 CoreMark 运行契约

- ELF：bare-metal newlib，链接到 `0x8000_0000`，`tohost` 在 `0x8000_1000`
  （写 `iterations+1` 结束，`0` = 失败；与 RTL TB 使用同一约定）。
- `argv`/`ITERS`：模型通过内存注入（`core_portme` 支持时）或编译期常量 `ITERATIONS`。
- 合法性：必须输出官方 CRC（`total_errors == 0`）；模型不得跳过任何指令。
- 历史达成判据（已 superseded）：旧 S-ELF ≥9.0（SC-1-11 已 waived）；当前 RTL 性能硬门以 `plan/goal.tsv` **SC-1-17（asm10 ≥7.2，i10 cycles≤1,388,889，CRC ok）** 为准，模型保留 `openpiflike` + F-ELF `7.2±10%` 校准锚点；
  F-ELF 只用于 OpenPif 校准。

### 4.1 已测功能基线（VERIFIED 2026-11-18）

性能数字的唯一报告出处是 `perf_model.md`（§2 ELF 身份、§5 当前分数与计数器）；本节只保留
判定口径直接依赖的派生量，全部可从 `logs/iss/*.json` 复算。

`cmd/iss` 跑 `/tmp/newtest/coremark/coremark.elf`（**F-ELF**）：`crc_ok=true`（`0xe714/0x1fd7/0x8e3a`），
`traps=0`，`tohost=2`；timed region `N = 337,123`（`g_stop_instret - g_start_instret`，`retired = 359,294`），
证据 `logs/iss/latest_coremark_iss.json`。F-ELF 与 S-ELF 使用同一组优化开关
（`-O2 -funroll-all-loops -finline-functions`），只差 ISA 串（`-march=rv64imac_zicsr_zifencei -mabi=lp64`）；
`N` 随该 ELF（与 S-ELF 同优化开关）重定基，旧基线的 N 作废。

**S-ELF**（`rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei`，`-mabi=lp64d`，SHA256 `7a2ef842…`）同样
`crc_ok=true`，`retired = 317,119`、`N = 295,737`，证据 `logs/iss/latest_coremark_hp_iss.json`。

评分口径（`CoreMark/MHz = ITERS × 1e6 / cycles`，`cycles = N / IPC` ⇒ `score = IPC × 1e6 / N`）：

| 用途 | ELF | 门 | 派生 IPC 门槛 |
|---|---|---|---|
| 功能 + OpenPif 校准 | F-ELF（`rv64imac`） | `7.2 ±10 %`（6.48–7.92） | `7.2 × 337,123 / 1e6 = 2.4273` |
| 历史性能签字（`SC-1-11` waived / `SC-1-14` waived） | S-ELF（历史） | `≥ 9.0`（历史，不作当前门） | `9.0 × 295,737 / 1e6 = 2.6616` |
| 当前性能硬门（`SC-1-17`） | **asm10**（`testbenchs/coremark-asm10/coremark-10.elf`，N=211,694） | `≥ 7.2`（i10 `cycles≤1,388,889`，CRC ok） | `7.2 × 211,694 / 1e6 = 1.5242` |

F-ELF 的分数只作校准读数：**F-ELF 永不用于 signoff**，也不得据其对外发布性能结论。

## 5 验收

| 项 | 判据 |
|---|---|
| 功能 | `cmd/iss` 跑完 CoreMark，`total_errors==0`，输出 `retired` 与 tohost（已 PASS，见 §4.1） |
| 时序 | `cmd/coremark` 输出 JSON；同参数重复运行结果完全一致（确定性） |
| 校准（硬门） | 用 OpenPifV3 等效配置跑 **F-ELF**（rv64imac，与 OpenPif 公开 7.2 同口径；**只校准、不计分**，评分口径见下一行），`cm_per_mhz` 必须落在 **7.2 ±10%**；偏差超出时先修模型，不得用参数调分。等效配置按手册固定：4-wide、**3 retire**（手册 §2.2.5，L469）、L1 64K 2-way、**64 Kb BI-MODE BHT（预测器+选择器，分支历史+PC 索引，每周期 1 条条件分支，§7.2.4）**、**BTB 1024 项 2-way（§7.2.5）**、**256 项历史索引间接预测器（§7.2.6）**、**RAS 12（§7.2.7）**、**32 B 循环加速缓存 ON（§7.2.3）**、**12 级**（OpenPif 口径，级数记账见 §3.4；**不得**读成 13 级 OpenPif 的对比）、9 拍 penalty |
| 性能计量（当前 SC-1-17） | RTL 用 **asm10 ELF**（`rv64imac_zicsr`，SHA256 a48a8b01…，N=211,694）跑 i10，`score ≥7.2`/`cycles≤1,388,889`/CRC ok；legacy S-ELF 仅历史参考（SC-1-11 waived）；F-ELF 只作 §4.1 校准读数，两个 ELF 不在同一判据里混用 |
| 归因 | 同一 ELF 下，OpenPif 配置相对 OpenPif 配置的 `cm_per_mhz` 差值必须能用计数器（mispredict、fetch_stall、load_use、l1d_miss）解释 |
| 可迭代 | 改 `cfg.Config` 不需改 core 代码；每次改动输出 before/after 计数 |
