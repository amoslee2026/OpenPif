---
title: "OpenPif（原 OPENPIF）架构规格（architecture）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [architecture, riscv, ooo, 14-stage, 6-wide, coremark]
related_docs:
  - research/microarch_techniques.md
  - （原 `research/baseline_archive.md` 已于 2026-12-04 归档到 `temp/deleted/20261204-openpif-baseline/`，不再随仓维护）
  - research/toolchain_inventory.md
  - ../../plan/goal.md
section_meta: []
---

# OpenPif（原 OPENPIF）架构规格

> **as-built 对齐（2026-12-08，唯一事实源 = `rtl/**`）**
> 本文的默认参数与 `rtl/common/openpif_params_pkg.sv` 对齐；与旧手册口径冲突的数值以 RTL 为准。
> 当前核：14 级 `F1..W1`、6 宽、8 发射口、6 退休、ROB 256（在飞上限 128）、PRF 288/160、IQ 128/40/96、
> LQ/SQ 128/96、MSHR D16/I8 `@spec-ref rtl/common/openpif_params_pkg.sv:23-96`；
> L1 I/D 各 64 KB 8-way、L2 1 MB 16-way、ITLB 32 / DTLB 48 / jTLB 1024 8-way `@spec-ref rtl/common/openpif_params_pkg.sv:124-192`；
> 总线 ACE-lite 128 bit、ID 4 bit、读/写各 8 outstanding，DCP 可选（默认关），LLP 未实现 `@spec-ref rtl/common/openpif_params_pkg.sv:322-352`。
> 逐 block 的权威微架构规格是 `spec/design/microarch/*.md`；`mas_*.md` 中未重写的旧 block 划分由
> `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件是 OpenPif 的顶层架构契约：ISA 基线、流水线、参数、block 划分与性能预算。
实现细节见 `spec/design/microarch/*.md`；判据见 `plan/goal.md`。

> `openpif` / `openpif_*` 是内部 RTL 前缀（模块名、文件名、参数包与宏名），产品名以 **OpenPif** 为准；产品名原为 OPENPIF。

| 我需要… | 章节 |
|---|---|
| 看目标、判据与设计取向 | §1 |
| 看 ISA 扩展承诺与里程碑 | §2 |
| 看 14 级流水与延迟基线 | §3 |
| 看默认参数（宽度/容量/BPU） | §4 |
| 看 block 划分与数据通路 | §5 |
| 看 CoreMark 性能预算与达标条件 | §6 |
| 看已定决策的理由与代价 | §7 |
| 看未决项与风险 | §8 |

## 1. 目标与约束

| 项 | 值 | 来源 |
|---|---|---|
| 判据 | 12 级流水线（本设计 14 级，≥12） | `plan/goal.md` §Goal |
| 判据 | ≥4 发射 | 同上 |
| 判据 | **SC-1-17** CoreMark/MHz = `ITERS × 1e6 / cycles` ≥ **7.2**（asm10 ELF，i10 cycles ≤1,388,889，CRC ok；2026-12-06 用户裁决；legacy S-ELF 9.0/SC-1-11 waived） | `plan/goal.md` / `plan/goal.tsv` |
| 判据 | N6 2.5 GHz（0.400 ns）时序收敛 + hier/PT signoff（四组 WNS≥0/TNS=0/viol=0 且 PT_EXIT=0） | `requirements.md` §3.3 / `verification_plan.md` §6.4 |
| 判据 | ACT4 `rv64i_m` MATCH ≥165、`sv39_in_scope` MATCH ≥41 | `SC-1-04` |
| 判据 | 纯 RTL 仿真启动 Linux 到 init | `SC-1-05` |
| 判据 | DC 综合全树无 Error，`dc_qor.json valid=true` | `SC-1-10` |
| 参考基线 | 厂商 OpenPif R3S1 用户手册（`inputs_docs/user_manual_r3s1/`） | 输入 |

设计取向：在 14 级（`F1..W1`，§3）、6-wide 前端上把 CoreMark 的 cycles/iteration 压到 SC-1-17 判据（asm10 ≤138,889 拍/iter，i10 ≤1,388,889 拍）以内，
同时保持 OpenPif 级软件可见行为（CSR/trap/MMU/PMP/中断/调试）与总线接口。级数口径：**本设计 14 级**（决策 8：6-wide + 前端重构）；
参考基线 **参考核手册标称「9~12 级」**（原 `research/baseline_archive.md` §1.2.2，p.29；文档已归档），按区间上界 12 级建模（§6），
两者相差 1 级，任何性能对比必须写明是哪一颗核的级数。

## 2. ISA 基线

| 类别 | 内容 | 里程碑 |
|---|---|---|
| 基础 | RV64I + Zicsr + Zifencei + Zicntr | M1 |
| 整数乘除 | M | M2 |
| 原子 | A（LR/SC、AMO，含 AQ/RL 语义） | M2 |
| 压缩 | C | M2 |
| 压缩（代码密度） | Zc*（Zca/Zcb/Zcd 支持；Zcf/Zcmp/Zcmt 不实现）：**supported（默认开启）** | M3 |
| 单/双精度浮点 | F、D（含 FMA、转换、异常标志） | M2 |
| 半精度浮点 | Zfh / Zfhmin（binary16，复用 F/FMA 通路，`ENABLE_ZFH=1`） | M2（决策 5-03） |
| 位操作 | Zba、Zbb、Zbs、Zbc（性能默认档，禁止关闭） | M2 |
| 分页 | Sv39；Sv48 可配；Svnapot、Svpbmt、Svinval | M2 |
| 保护 | PMP **16 项固定**（无容量宏）、G=10（4 KB）、ePMP/mseccfg、S/U/M 三态 `@spec-ref rtl/common/openpif_params_pkg.sv:193`、`@spec-ref rtl/csr/openpif_pmp.sv:48` | M2 |
| 条件运算 | Zicond（czero.eqz/nez，性能默认档） | M2 |
| 缓存维护 | Zicbom、Zicboz（与 CMO 指令共用引擎） | M3 |
| 矢量 | RVV 1.0，VLEN=128，LMUL 1–8（**默认开启** `ENABLE_RVV=1`） | M4 |
| 厂商扩展 | XThead 6 子集已实现（24 条助记符）；`misa.X=0` 为已知不一致 | M4 |
| 协处理器 | `cpx0~10` 指令接口：**not-implemented**（custom-1 保持非法） | M4 |
| 一致性 | RVWMO；fence/fence.i 按手册语义；`SYNC` 家族 | M2 |
| 虚拟化 | H 扩展（门控 M3，M1/M2 不实现） | M3 |

`misa` 的实现位与手册复位值对齐，但**只置位真实实现**的扩展（不虚报）；扩展在 `misa` 里**只有基础位**，
Zb 子扩展没有独立位。`misa.B`（bit 1，单一基础位）在 RV64 下表示 B 的并集，本设计实现的子扩展为
**Zba / Zbb / Zbc / Zbs**（§2 表，M2 默认档、禁止关闭），故置 1；RTL 侧只在 `misa` 的 bit1 处写 1 并附注释
`// B: Zba|Zbb|Zbc|Zbs`，不写任何 `misa.Zb*` 伪位。

`Zc*` 不是 `misa` 位（`misa` 无 Zc 位）：其状态为 **supported（默认开启）**，由编译参数
`ENABLE_ZC=1`（默认开启，2026-12-04 决策）；置 0 时 Zcb 编码按非法指令（cause 2）处理，
`misa.C`（基础压缩）不受影响；该项参数需在 `rtl/common/openpif_params_pkg.sv` 与 `microarch/interface.md` §2 登记。

## 3. 流水线（14 级）

| 级 | 名称 | 主要工作 | 关键约束 |
|---|---|---|---|
| 1 | `F1` | PC 选择、uBTB/FTB 预读、I-cache 路预测、TAGE 索引 | 分支目标 1 拍内可用 |
| 2 | `F2` | I-cache tag 读、ITLB 并行查、TAGE 16 bank 读 | tag 与 TLB 同拍 |
| 3 | `F3` | I-cache data 读（4×16 B bank）、TAGE 比较/选择 | 64 B/拍 |
| 4 | `F4` | 对齐/拼接、instruction buffer 写入、预译码 | 12 条/拍入 buffer |
| 5 | `D1` | 长度译码、C 扩展展开、指令边界 | 6 条/拍 |
| 6 | `D2` | 译码 + uop 生成、融合、rename 源/目的 | 6 uop/拍 |
| 7 | `R1` | RAT 读、物理寄存器分配、freelist 弹出 | 6-wide，1 拍内完成 |
| 8 | `R2` | dispatch：ROB/IQ/LSQ 分配、lane 约束 | 6-wide |
| 9 | `I1` | 发射选择、wakeup 广播 | 8 端口 |
| 10 | `I2` | PRF 读 + bypass 选择 | 读写端口数受限 |
| 11 | `E1` | ALU、branch 解析（2 条/拍）、AGU | 分支重定向在 E1 末 |
| 12 | `E2` | MUL/DIV、FMA、L1D tag 查 | 可变延迟单元握手 |
| 13 | `M1` | L1D data 读、store 数据写、WB 广播 | 写回总线 8 写口 |
| 14 | `W1` | 6-wide 按序退休、异常/CSR 提交 | 精确异常 |

派生延迟（设计值，作为验证基线）：

| 事件 | 延迟 | 说明 |
|---|---|---|
| 分支 mispredict | 10 cycles | `E1` 末重定向，`F1` 次拍重启（前端 4 级） |
| load-to-use | 4 cycles | `I1` 发射到 `M1` 末写回 |
| L1D hit | 4 cycles | tag `E2`、data `M1` |
| L2 hit | +10~14 cycles | 可配 RAM 延时 |
| 中断响应 | ≤10 cycles | 在 `W1` 边界取中断 |

`F1`–`F4` 与 `D1`/`D2` 之间以 instruction buffer 解耦：I-cache miss 不阻塞后端；
buffer 深度 48 条（按 uop 计 72）。

## 4. 核心参数

| 参数 | 默认 | 可配 | 说明 |
|---|---|---|---|
| 取指宽度 | 64 B/cycle | — | 4×16 B I-cache bank；12 条/拍入 buffer |
| 译码/rename/dispatch | 6/6/6 | — | 满足 ≥6 发射 |
| issue 端口 | 8 | — | 3 ALU + 1 ALU/Branch + 1 MUL/DIV + 1 FPU/FMA + 2 AGU |
| LSU | **发射入口 2 load + 2 store；实测受理速率 load ≤1/cycle、store ≤0.25/cycle（4 拍/条）** | — | 双发射入口保留，但 L1D 写回/提交受限（D-27，2026-11-25 能力微基准实测） |
| 退休宽度 | 6 | — | 精确异常；2 条/拍 branch 解析 |
| ROB | 256（在飞上限 128） | — | ROB tag 8 bit 有符号年龄比较要求在飞 <128；mispredict penalty 5 拍 `@spec-ref rtl/common/openpif_params_pkg.sv:86,99-101,41` |
| int PRF | 288 | — | 64-bit，**2 bank × 2R1W ×2 组**（8 双源读组/16 读口、8 写口）+ 操作数复用/读口仲裁；`288−32=256` 条 freelist = ROB 窗口 |
| fp PRF | 160 | — | 64-bit；128 in-flight + 32 arch |
| vec 寄存器 | 32 × 128-bit | — | VR 为架构寄存器，不参与 rename（scoreboard 顺序） |
| int IQ | 128 | — | 分区：ALU 48 / MUL-DIV 16 / Branch 64 |
| fp IQ | 40 | — | FMA/转换/除法共享 |
| mem IQ | 96 | — | 2 lane × 48，AGU + load/store |
| load queue / store queue | 128 / 96 | — | 支持 store-load forwarding；6-wide 下窗口需求实测 |
| MSHR（D / I） | 16 / 8 | — | 非阻塞 |
| L1I | 64 KB 8-way 64 B | **固定**（无容量宏） | 路预测 + parity + 预取 `@spec-ref rtl/common/openpif_params_pkg.sv:124-129` |
| L1D | 64 KB 8-way 64 B | **固定**（无容量宏） | VIPT，SEC-DED，非阻塞，3 bit 轮转 victim `@spec-ref rtl/common/openpif_params_pkg.sv:131-136` |
| L2 | 1 MB 16-way 64 B | **固定**（无容量宏） | 非包含、sliced、双请求/拍、命中 10 拍 `@spec-ref rtl/common/openpif_params_pkg.sv:182-184`、`@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:91-97` |
| ITLB / DTLB / L2 TLB | 32 / 48 / 1024 | — | 2 个并行 page walker |
| uBTB / BTB | 256 / 4096 | — | 2-way BTB |
| 方向预测 | TAGE，4 张 tagged 表（历史 8/16/32/64）+ `T0` 基表（5 阵列） | — | 120 Kb 存储（122,880 b，见 `microarch/bpu.md` §2.2）；无 SC/loop predictor |
| 间接预测 | ITTAGE 256 项 | — | 覆盖 JALR/返回 |
| RAS | 32 项 | — | 与 OpenPif 12 层相比加深 |
| loop buffer | 512 B 体 / 128 uop / 读 8 uop·拍⁻¹ | — | 命中时旁路 I-cache/BPU；读口 ≥ `CORE_WIDTH` |
| 数据预取 | **仅 L2 下一行预取**（IPRF/TPRF/L2PLD）；L1 8 流 stride 未实现 | — | `@spec-ref rtl/l2/openpif_l2_prefetch.sv:1-6` |
| 物理地址 | PA40 | PA48 | 与 Sv39/Sv48 一致 |
| 总线 | 核级 ACE-lite（AXI 可配），ID **4 bit**，读/写各 **8** 笔；完整 ACE/外部 snoop **未实现**（`COH_EN=0`）；CIU 模块存在但 cluster 未例化 | — | 读/写各 8 路并发 `@spec-ref rtl/common/openpif_params_pkg.sv:322,342-343`、`@spec-ref rtl/bus/openpif_bus_ace_snoop.sv:16-19` |

## 5. Block 划分

```mermaid
flowchart LR
  subgraph FE["Frontend"]
    PC["PCGen + FTB/uBTB"] --> IML1["L1I + ITLB"]
    IML1 --> IB["Instruction Buffer"]
    IB --> DEC["Decode 6-wide"]
    BPU["BTB + TAGE(4 表) + ITTAGE + RAS"] -.-> PC
    L1IIV["l1i_inval：I$ 整表/单行失效\n（icache.iall/ialls/ipa/iva）"]
    L1IIV -.-> IML1
  end
  subgraph BACK["Out-of-order Backend"]
    DEC --> REN["Rename 6-wide / RAT / Freelist"]
    REN --> DIS["Dispatch + ROB 256"]
    DIS --> IQ["Int IQ / FP IQ / Mem IQ\n（Vdot 译码骨架已入，默认非法）"]
    IQ --> EX["ALU x3 / MUL-DIV(MAC 早唤醒 w4) / FPU / AGU\n+ EX_SYS：fencei/CMO 序列化"]
    EX --> WB["PRF + Writeback"]
    WB --> RET["Retire 6-wide"]
  end
  subgraph MEM["Memory"]
    AGU --> L1D["L1D + DTLB + MSHR"]
    L1D --> L2["L2 1 MB\n+ whole-CMO scan（逐组让位）"]
    L2 --> CIU["CIU / ACE Master"]
    L1D -.-> PF["Stride Prefetch x8"]
  end
  subgraph MAINT["CMO 维护路径（I-593/594/595 as-built）"]
    EX_SYS["EX_SYS fencei/CMO 通道\n（fencei_op_q + icmo/l2cmo）"] --> L1IIV
    EX_SYS --> L1DMAINT["l1d_inval_all（call/ciall/iall 整表）\n+ l1d_cmo_line（cpa/ipa/cva/iva 单行）"]
    L1DMAINT --> L1D
    EX_SYS --> CIUCMO["CIU：L2_CIU_SELF_CMO(_ALL)\n（作用域含 L2，子操作 clean/flush/inval）"]
    CIUCMO --> L2
  end
  CSRS["CSR / Trap / PMP / PMU / Debug"] --- RET
  RET --> CSRS
```

### 5.1 as-built 增补（2026-12-02，I-593/594/595 + G3）

| 增补 | 内容 | 交付 |
|---|---|---|
| CMO 维护路径 | `th.*cache.*` 21 条从屏障空接改为真实执行：I 侧 4 条（l1i_inval 整表/单行，复用 fence.i 序列化点）、D 侧整表 3 条（l1d_inval_all：call=clean 保留行/ciall=两段/iall=不写回）、D 侧按行 8 条（l1d_cmo_line：PA tag 比较只清命中 way，clean 写回+保留）、l2cache 整表 3 条（CIU 口 `L2_CIU_SELF_CMO(_ALL)` + L2 scan 引擎**逐组让位**防 L1D 补线饿死） | I-593/594/595 |
| MAC 早唤醒 | exec_top `(g=7,s=1)` 补 w4 前递（`MUL_ACC_WAKE=1`） | mac-wake G3 |
| VU 状态 | `rtl/vector/`：vset 族 + 数据通路（ALU/FP/访存）已落地，`ENABLE_RVV=1` 默认、`VEC_EXEC_READY=1`、`RVV_VEC_PORT=1`；`misa.V=1`，1 个向量发射口（P8）`@spec-ref rtl/common/openpif_params_pkg.sv:219-260` | RVV M4 已交付 |

### 5.2 既有结构基线（2026-11-18 版图，git 历史 `2e3f5a7e1^` 可查；CMO/向量/MAC 增补前的形态）

## 6. 性能预算（CoreMark）

定义（`plan/goal.md`）：`score = ITERS × 1e6 / cycles_total`，即每百万拍完成的 iteration 数。
等价形式：

```text
score = 1e6 × IPC / N
N     = 每个 iteration 的动态指令数（同一 CoreMark 二进制、同一 toolchain）
IPC   = N / (cycles_total / ITERS)
```

`N` 已实测（VERIFIED）：F-ELF（功能/校准）`337,123`；**asm10 评分 ELF** `211,694`（`logs/perf/rtl/asm10-main-20261206/coremark.json`，retired 2,116,940 / 10）；历史 S-ELF `295,737`（旧 SC-1-11 已 waived）。

**性能门（SC-1-17，2026-12-06 唯一硬门）**：asm10 `score ≥ 7.2` ⇒ i10 `cycles ≤ 1,388,889`、`cycles/iteration ≤ 138,889`、
`IPC ≥ 1.5242`；6-wide 下等于 `1.5242/6 = 25.4 %` 的峰值发射利用率。F-ELF 的 7.2 只作 `openpiflike` 校准锚点；
legacy S-ELF 9.0/SC-1-11 已 waived，不得作为交付门。

结构预算（INFERRED，仅作迭代方向，不以解析预算签字）：

| 损失源 | 目标 |
|---|---|
| 依赖链 + 端口约束 | 有效 IPC ≥ 2.9（峰值 6 的 48 %） |
| 分支误预测 | ≤ 4.5 %（refill 5 拍，`MISPREDICT_PENALTY=5`） `@spec-ref rtl/common/openpif_params_pkg.sv:41` |
| load-use 暴露 | load-to-use 4 拍，OoO 隐藏后 ≤ 0.03 CPI |
| 前端气泡 | 64 B/cycle 供数，taken 1 拍内改道，loop buffer 命中 |
| L1D/L2 miss | 工作集 < L1D，miss ≤1 % × 12 拍 |

已发布证据（同调研 §6.2）：OpenPif 为 4 译码 / 10 执行 / 3 retire / L1 2-way + 64Kb BI-MODE +
1–2K BTB + 12 层 RAS，手册 §1.2.2（p.29）标称 **9~12 级**流水线，原厂表 **7.2 CoreMark/MHz**。
本设计 OpenPif 为 **14 级、6-wide**（`F1..W1`，§3，决策 8）——与参考核的 12 级/4-wide 不是同一口径，比较时不得混用
（`model_spec.md` 的 `openpiflike` 校准配置取 12 级/4-wide/3-retire，`openpif` 配置取 14 级/6-wide/6-retire）。

达标判据以 **SC-1-17 RTL asm10 实测 ≥7.2** 为准（`plan/goal.tsv`）；Go 模型保留 `openpiflike` + F-ELF `7.2±10%` 校准锚点（`spec/design/model_spec.md`），解析预算不得替代。legacy S-ELF ≥9.0 / SC-1-11 已 waived。
未达标时按固定顺序迭代（每轮记录 before/after 计数）：

1. 结构纠错：模型与规格的级数/时点不一致（LSU 请求、分支解析、重填深度）。
2. 前端供给：64 B/cycle、loop buffer 读口 ≥6、fast-jump 跨块覆盖、ibuf 背压。
3. 预测器：TAGE 索引/训练时点、表数/历史长度配置；目标误预测 ≤4.5 %。
4. 带宽：8 端口仲裁、2 store/cycle 提交、PRF 读口组。
5. 以上用尽仍 <7.2（SC-1-17 asm10）时，按 `X-NN` 提交取舍或报阻塞，不静默改门限/换 ELF。

## 8. 未决与风险

| 项 | 状态 | 处置 |
|---|---|---|
| CoreMark `N`（指令/iteration） | asm10 211,694（当前 SC-1-17，VERIFIED）；F-ELF 337,123 仅校准；历史 S-ELF 295,737 | 同一 ELF 复测；变更 ELF/toolchain 时重测 |
| SC-1-17 性能门（asm10 ≥7.2） | **target-met（既有证据）**：i10 cycles=1,293,342、score=7.7319、CRC ok、ELF SHA a48a8b01… | `logs/perf/rtl/asm10-main-20261206/coremark.json`；2.5 GHz 时序签核另按 §8/requirements §3.3 |
| 模型保真度 vs RTL | UNKNOWN（SC-1-14 waived） | 同一 ELF 比较 cycles/iteration：≤5% 通过；5–15% 校准模型；>15% 判定模型失效（对应 R-11） |
| CoreMark 历史口径 | as-built 旧 S-ELF/9.0 口径 7.13（xpack-C）/7.47（asm9）仅历史；当前 asm10 7.7319 | `@spec-ref reports/experiment/README.md:51` + `logs/perf/rtl/asm10-main-20261206/coremark.json` |
| N6 时序（2.5 GHz / 0.400 ns） | 签核 SDC 已落地（`designs/sdc/openpif_core_signoff_0p4.sdc`，0.400 ns、IO 30/40 ps）；五角 `tt/ss/ss_lv/ff/ff_hv`（setup 主/额外=`ss`/`ss_lv`，hold 主/额外=`ff`/`ff_hv`）；block DC 四组 + PT 每角 `summary.tsv` 四组 WNS≥0/TNS0/viol0 + `PT_EXIT=0` + `hold_viol=0` + `check_timing`；pre-layout 无 SPEF 非 final signoff；SRAM blackbox 缺真宏时序、全角 PT 与绝对 PPA 仍 OPEN | `requirements.md` §3.3、`verification_plan.md` §6.4、`designs/sdc/openpif_core_signoff_0p4.sdc:1-2` |
| RVV 与 XThead 的 M4 范围 | 待用户确认 | 默认按 `spec/ip/scope.md` 全量 |
| 多核/一致性（ACE） | M4 | CIU 设计延后，单核先绿 |
| 面积/功耗预算 | UNKNOWN（绝对 PPA 未闭环） | 2.5 GHz 0.400 ns 五角签核链见 `requirements.md` §3.3、`verification_plan.md` §6.4；全角 PT、真 SRAM 宏时序与 PPA 保持 OPEN，需 DC/PT/QoR 证据回填 |
