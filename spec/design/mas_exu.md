---
title: "EXU 执行单元 as-built（G-12：整数除法器改基 16）"
type: narrative
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [exu, div, g12, latency, as-built, m-extension]
related_docs:
  - mas_backend.md
  - ../spec/isa.md
  - ../plan/manual_gap_audit/part-A.md
section_meta: []
---

# EXU 执行单元 as-built（G-12）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 知道 8 条 DIV 指令的实测拍数与逐档直方图 | §2.3 |
| 核对除零 / `INT_MIN/-1` / `*W` 的返回值语义 | §2.4 |
| 看数据通路（4 步恢复余数/拍 + 前导零跳过） | §2.2 |
| 评估面积/关键路径取舍（为什么不拆成 2+2 拍） | §2.5 |
| 找验证证据与复现命令 | §2.6 |
| 看还有哪些注释/口径要同步落地 | §3 |

## 0. 定位

本文件记录 **EXU 执行体的微架构级 as-built 事实**：算法、拍数、边界语义、
时序/面积取舍与验证证据。**端口契约、端口分配、写回/阻塞握手**仍以
`mas_backend.md` §2.3 / §2.4 为唯一权威，本文件不复述、也不改动它们。

起因：`plan/manual_gap_audit/part-A.md` 的 A3-12（手册表 3.2/3.4 的
「执行延时」列）与 M-11（DIV 固定 65 拍 vs 手册 3–20 拍）；缺口编号 **G-12**。
本轮把 `rtl/core/openpif_exu_div.sv` 由 radix-2 恢复余数法改为 **基 16**，
消除 M-11，语义逐位不变。

## 1. EXU 执行体一览（as-built 延时）

| 执行体 | 文件 | 手册标称 | as-built | 差异 |
|---|---|---|---|---|
| 乘 `MUL/MULH/MULHSU/MULHU/MULW` | `openpif_exu_mul.sv` | 4 拍 | 纯组合，EX 级出结果 | 更短（`A-139`） |
| **除/余 `DIV/DIVU/REM/REMU`** | `openpif_exu_div.sv` | **3–20 拍** | **3–17 拍（实测）** | 区间内（§2） |
| **除/余 `DIVW/DIVUW/REMW/REMUW`** | `openpif_exu_div.sv` | **3–12 拍** | **3–9 拍（实测）** | 区间内（§2） |
| `ALU/XT/BRU` | `openpif_core.sv`（EX 内） | 1 拍 | 1 拍 | — |
| 浮点 `FADD/FMUL/...`、`FDIV/FSQRT` | `rtl/fpu/**` | 见 §3.1.4 | 见 `mas_fpu.md` | — |

## 2. 整数除法器（DIV 系 8 条）

### 2.1 变更摘要（G-12，2026-11-13）

| 项 | 改前（radix-2） | 改后（基 16） |
|---|---|---|
| 算法 | 恢复余数法，1 商位/拍 | 恢复余数法，**4 商位/拍**（4 步条件减组合级联） |
| 迭代长度 | 固定 64 拍 | **m 拍**，m = clamp(⌈bitlen(\|dividend\|)/4⌉, 2, m_max) |
| 除零 | 1 拍快路径（旁路迭代） | **无快路径**：除数 = 0 时每步「rem ≥ 0 恒真 → 减 0、商位 1」，余数自然等于被除数；商由 `div0` 选择器覆写为全 1 |
| 除零/溢出延时 | 1 拍 / 65 拍 | 与普通除法同拍数（3–17 / 3–9） |
| 端口/握手 | `i_start/i_op/i_rs1/i_rs2/o_rdy/o_busy/o_done/o_result/i_flush` | **完全不变**（core 无需改动） |
| 结果 | 逐位相同（含 `INT_MIN/-1`、`*W` 截断再符号扩展） | 逐位相同（旧实现三方比对 1e6 组，§2.6） |

### 2.2 数据通路

1. **操作数准备**：`*W` 形式先按符号性把低 32 位扩到 64 位；有符号取绝对值
   迭代、末尾按「商符号 = rs1^rs2 / 余数符号 = rs1」补回（与改前一致）。
2. **迭代长度**：`m_raw` = `|dividend|` 的最高非零 **nibble** 序号 + 1
   （16 路 OR 归约 + 优先级编码）；`m = clamp(m_raw, 2, m_max)`，
   `m_max` = 64 位 16 / `*W` 8。下界 2 对应手册的 **3 周期下界**（启动 1 + 2）。
3. **对齐**：被除数左移 `(m_max − m)` 个 nibble（4 级 mux，仅启动拍使用），
   使前 `4m` bit 恰为 `|dividend|` 的全部有效位。因为 `q = A/B ≤ A < 2^(4m)`，
   m 个 nibble 足以表示商；商从 LSB 侧 `{quo[59:0], qdig}` 压入，**无需末轮
   移位/校正**（这是本实现不做 SRT 冗余商数字的收益）。
4. **每拍 4 步**：`t = {rem[63:0], dividend_q[63−k]}`（65 bit）、
   `diff = t − {1'b0, divisor}`；`diff[64] = 借位` ⇒ 商位 0 且 rem 保持 `t`，
   否则 rem = `diff[63:0]`、商位 1。4 级级联即 radix-16 一步。
   `rem` 的状态位宽 64 bit（`rem < divisor ≤ 2^64−1`），中间量 65 bit。
5. **结果归位**：`div0` → 商 = 全 1；有符号补码取负；`*W` 取低 32 位再符号扩展。

### 2.3 延时（实测）

契约公式：

```text
拍数 = 1 + m,   m = clamp( ceil(bitlen(|dividend_eff|) / 4), 2, m_max )
m_max = 16（DIV/DIVU/REM/REMU） / 8（DIVW/DIVUW/REMW/REMUW）
```

实测（`verification/tb/unit/run_div_unit.sh`，1,033,393 组比对，seed = 20261113；
「拍数」= 启动被受理后到 `o_done` 可见的 negedge 数，与 `tb_openpif_muldiv` T10 同口径）：

| 类别 | 下界 | 上界 | 手册标称 | 结论 |
|---|---|---|---|---|
| 64 位 `DIV/DIVU/REM/REMU` | **3** | **17** | 3–20 | 区间内 |
| `*W DIVW/DIVUW/REMW/REMUW` | **3** | **9** | 3–12 | 区间内 |

实测直方图（拍数: 次数；含定向 + 随机全部算子）：

| 拍数 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 | 17 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 64 位 | 94013 | 11164 | 10824 | 10668 | 10555 | 10658 | 10113 | 10020 | 9427 | 9230 | 9479 | 9514 | 10702 | 32330 | 267744 |
| `*W` | 157239 | 11221 | 10804 | 10820 | 12287 | 36683 | 277898 | — | — | — | — | — | — | — | — |

解读：延时随**被除数位宽**单调（`2^k` 型被除数落到 `k/4+1` 档）；
全 64 位宽被除数（含除零时的 `INT64_MIN`）取上界 17 拍，`*W` 最坏 9 拍。
除零与 `INT_MIN/-1` 溢出与普通除法同拍数（无快路径）。

### 2.4 边界语义（逐条，全部不产生异常）

| 情形 | `DIV/DIVW` | `DIVU/DIVUW` | `REM/REMW` | `REMU/REMUW` |
|---|---|---|---|---|
| 除数 = 0 | 全 1（−1） | 2^64−1（`*W` 结果 = 2^32−1 再符号扩展 → −1） | 被除数（`*W`：低 32 位符号扩展） | 被除数 |
| `INT64_MIN / −1` | `INT64_MIN` | —（无符号不退化为该情形） | 0 | — |
| `INT32_MIN / −1`（`*W`） | `0xFFFF_FFFF_8000_0000` | — | 0 | — |
| 一般有符号 | 向零截断，商符号 = rs1^rs2 | — | 余数符号 = 被除数 | — |
| `*W` 高位垃圾 | 忽略（只取低 32 位） | 忽略 | 忽略 | 忽略 |

依据：RISC-V Unpriv 2.1 §7.2；R3S1 §17.2.1（PDF p211「异常：无」）。

### 2.5 时序 / 面积取舍

- **面积**：+4 个 65 bit 条件减（4 步级联）、一个 nibble 粒度左移（4 级 64 bit mux）、
  一个 16 路 nibble 检测优先级编码、一个 5 bit 计数器；**减少**：除零快路径的
  比较器/结果 mux 与 65 拍计数逻辑。
- **时序**：关键路径 = 4 级 65 bit 减法/借位链 + 末级选择（每拍一条），即
  一级组合深度 ≈ 4 × (65 bit 减法 + mux)。相对 radix-2 的 1 级减法 × 1/拍，
  这条路径**更长但每拍仍是一级操作**；`rem` 状态寄存器到寄存器的路径是
  「rem → 4 级减法 → rem」，是除法器的天然关键路径，也是手册 3–20 拍
  （基 16）方案的固有代价。
- **不能简单拆成 2+2 拍**：64 位会退化到 33 拍，超出手册 3–20；若要降频，
  只能改成**基 8 两拍流水**（商位 3/拍）或 SRT 冗余商数字（需商位选择表）。
  当前实现的取舍：**先满足手册延时区间 + 语义可证**，把时序留给综合/PD 阶段
  用约束验证（见 `../plan/sdc.md`）。

### 2.6 验证证据

| 证据 | 内容 | 结果 |
|---|---|---|
| `verification/tb/unit/run_div_unit.sh` | 新实现 vs **旧实现逐字冻结副本**（`verification/tb/unit/openpif_exu_div_ref.sv`）vs **主机无符号算术 golden**：定向（8 条 opcode × 除零/溢出/极值/符号组合）+ 64×64×8 交叉网格 + `*W` 高位垃圾 + 随机 1e6 组，逐位比对；同一笔核对延时公式 | `RESULT tb_openpif_div PASS`（1,033,393 组，0 失配） |
| `verification/tb/unit/run_muldiv_unit.sh muldiv` | 13 条 RV64M 逐条 + 握手/延时/flush/负向自检（T10/T11 已改基 16 口径） | `RESULT tb_openpif_muldiv PASS` |
| `utils/rtl_lint.sh` | 本机 Verilator `--lint-only -Wall` | `openpif_exu_div.sv` **0 warning / 0 error** |
| `utils/regress.sh --jobs 3` | directed 全量（含 `m2_muldiv` 13 条 × 边界 + 随机 32 组、ISS golden + lockstep） | 见回归报告（`logs/regress/latest/regress.md`） |

复现：

```bash
verification/tb/unit/run_div_unit.sh                      # 1e6 组随机（~35 s）
verification/tb/unit/run_div_unit.sh +N=20000             # 快检
utils/rtl_lint.sh                            # 0/0 快检
utils/regress.sh --jobs 3                    # directed 全量
```

## 3. 未覆盖 / 后继

- **未做**：SRT 冗余商数字（省掉 4 级减法链，代价是商位选择表 + 末轮校正）；
  基 8 两拍流水（面积更小、拍数 11–33，**不满足** 3–20，故不采用）。
- **未做**：除零/溢出「提前出结果」的快路径（会破坏手册 3 拍下界口径，
  且省下的拍数对单发射核无实际吞吐意义）。
- **待办（非本轨）**：`openpif_core.sv` / `openpif_core_defs_pkg.sv` 里「恢复余数法 /
  64 拍 / 1 商位/拍」的四条注释需同步（CoreWiring 持有；清单见
  `../plan/wiring_req/div.md`）。

## 4. 需求表（REQ）

编号空间：`REQ-EXU-<BLK>-<NN>`，`BLK ∈ {DIV, MUL, ALU}`（`openpif_exu_div` / `openpif_exu_mul` /
core EX 内的 ALU·XT·BRU）。`mas_backend.md` §11.1 的 `REQ-BE-IU-02`（RV64M 乘除、3–20 周期）
是 **block 级**需求；本节只给**执行单元级**的可量化断言（算法、逐档拍数、边界语义、握手），
两者互补、不重复。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-EXU-DIV-01` | 8 条 DIV 系指令（`DIV/DIVU/REM/REMU`、`DIVW/DIVUW/REMW/REMUW`）全部实现，算法为基 16 恢复余数（每拍 4 商位、4 级条件减级联），结果与 RISC-V 整数除法定义逐位一致 | DIV | `AC-EXU-01`、`AC-EXU-02` |
| `REQ-EXU-DIV-02` | 拍数满足闭式契约：拍数 = 1 + m，m = clamp(ceil(bitlen(abs(dividend_eff))/4), 2, m_max)，m_max = 16（64 位）/ 8（`*W`）；即 64 位落在 3–17 拍、`*W` 落在 3–9 拍，同时落在手册 3–20 / 3–12 区间内 | DIV | `AC-EXU-03` |
| `REQ-EXU-DIV-03` | 除零语义：`DIV/DIVW` 商为全 1（−1），`DIVU/DIVUW` 商为 2^64−1（`*W` 为 2^32−1），`REM/REMUW` 余数等于被除数；除零与普通除法同拍数（无快路径） | DIV | `AC-EXU-04` |
| `REQ-EXU-DIV-04` | 有符号口径：商向零截断、商符号 = rs1^rs2、余数符号 = rs1；`INT64_MIN/−1` 得 `INT64_MIN`、余 0；`INT32_MIN/−1`（`*W`）得 `0xFFFF_FFFF_8000_0000`、余 0；上述情形**均不产生异常** | DIV | `AC-EXU-05` |
| `REQ-EXU-DIV-05` | `*W` 语义：只取两操作数低 32 位参与运算，结果低 32 位符号扩展后写回 64 位，操作数高 32 位（任意值）不影响结果 | DIV | `AC-EXU-06` |
| `REQ-EXU-DIV-06` | 端口与握手对 core 冻结不变（`i_start/i_op/i_rs1/i_rs2/o_rdy/o_busy/o_done/o_result/i_flush`）；`o_rdy` 仅在空闲态为 1（单飞，busy 期间 `i_start` 被忽略），`i_flush` 丢弃在途迭代且不产生 `o_done` | DIV | `AC-EXU-07` |
| `REQ-EXU-DIV-07` | `o_result` 在 `o_done` 拍稳定有效；`o_done` 为单拍脉冲，`o_busy` 覆盖从受理到 `o_done` 前一拍 | DIV | `AC-EXU-08` |
| `REQ-EXU-MUL-01` | 5 条 `MUL/MULH/MULHSU/MULHU/MULW` 纯组合实现，EX 级当拍出结果（无 `o_busy/o_done` 握手），延时 1 拍 | MUL | `AC-EXU-09` |
| `REQ-EXU-MUL-02` | 高位积符号口径：`MULH` 有符号×有符号、`MULHU` 无符号×无符号、`MULHSU` rs1 有符号×rs2 无符号；`MULW` 取积的低 32 位再符号扩展 | MUL | `AC-EXU-10` |
| `REQ-EXU-ALU-01` | `ALU/XT/BRU` 执行体 1 拍（组合）出结果，写回与阻塞握手完全遵循 `mas_backend.md` §2.3 / §2.4，本文件不引入任何旁路 | ALU | `AC-EXU-11` |

## 5. 验收条件（AC）

来源列只引用本文件已在册的手册出处（`R3S1`、`RISC-V Unpriv 2.1`、`MAS §x`、`part-A` 转录），
不新增页码。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-EXU-01` | DIV 系指令覆盖 | 8 条 opcode 均有定向用例；`verification/tb/unit/run_div_unit.sh` 对新实现、旧实现冻结副本 `openpif_exu_div_ref.sv` 与主机无符号 golden 三方逐位比对 1,033,393 组（定向 + 64×64×8 网格 + `*W` 高位垃圾 + 随机）0 失配 | R3S1 §17.2.1（PDF p211）+ MAS §2.6 |
| `AC-EXU-02` | 基 16 算法 | 每拍推进 4 个商位（4 级条件减级联）；商从 LSB 侧压入、末轮无移位/校正；未引入 SRT 冗余商数字 | MAS §2.1、§2.2 |
| `AC-EXU-03` | 拍数区间 | 64 位下界 3 / 上界 17，`*W` 下界 3 / 上界 9；`run_div_unit.sh` 按契约公式复算每笔拍数并逐档直方图核对（与 `tb_openpif_muldiv` T10 同口径：受理后到 `o_done` 的 negedge 数） | R3S1 表 3.2/3.4 执行延时列（MAS §0 经 part-A A3-12 引）+ MAS §2.3 |
| `AC-EXU-04` | 除零 | 除数 = 0 向量：`DIV/DIVW` = −1、`DIVU` = 2^64−1、`REM/REMU` = 被除数；拍数与同宽普通除法一致（无 1 拍快路径） | RISC-V Unpriv 2.1 §7.2 + MAS §2.4 |
| `AC-EXU-05` | 截断与溢出 | `INT64_MIN/−1`、`INT32_MIN/−1`、四类符号组合的定向网格结果逐位等于定义值；`wb_exc` 类异常信号不置起（该单元无异常出口） | R3S1 §17.2.1（PDF p211「异常：无」）+ MAS §2.4 |
| `AC-EXU-06` | `*W` 窄化 | 高 32 位填随机「垃圾」的被除数/除数向量结果与高 32 位清零时完全相同；结果低 32 位符号扩展正确 | MAS §2.4 |
| `AC-EXU-07` | 握手与 flush | 端口名/位宽与 G-12 改前逐名一致（core 无需改动）；`o_busy=1` 期间给 `i_start` 不启动新迭代；`i_flush` 后在途迭代终止且不产生 `o_done`（`tb_openpif_muldiv` T11 负向自检） | MAS §2.1、§2.6 |
| `AC-EXU-08` | `done`/`result` 时序 | `o_result` 在 `o_done` 拍稳定；`o_done` 单拍脉冲；`o_busy` 起止点与 `o_done` 相邻 | MAS §2.3 |
| `AC-EXU-09` | MUL 单拍 | `verification/tb/unit/run_muldiv_unit.sh muldiv` 的 13 条 RV64M 定向 + 随机用例：`MUL` 系结果在 EX 级当拍可得，模块无 `o_busy`/`o_done` 端口 | MAS §1（A-139：短于手册 4 拍） |
| `AC-EXU-10` | 高位积符号 | `MULH/MULHU/MULHSU/MULW` 定向（含 `INT64_MIN`、全 1、2^63 组合）与 golden 逐位一致 | RISC-V Unpriv 2.1 §7.1 + MAS §1 |
| `AC-EXU-11` | ALU/XT/BRU 1 拍 | 核心回归（`utils/regress.sh --jobs 3` directed 全量，含 `m2_muldiv`）与单测均 PASS，`ALU/XT/BRU` 无额外状态寄存器 | MAS §1 + MAS §2.6 |

### 共享条目（与 `mas_backend.md` 重合，不另立 REQ）

| 共享对象 | 关系 |
|---|---|
| `REQ-BE-IU-02` | backend 的「RV64M 乘除（基 16 SRT，3–20 周期）」是 block 级能力；本文 `REQ-EXU-DIV-0x` / `REQ-EXU-MUL-0x` 把它细化为逐 opcode 的拍数契约与边界语义，二者共同由 `AC-IU-02`–`AC-IU-04` 与本文 AC 双向覆盖 |
| `REQ-BE-IU-01` | 「保留编码非法」属译码/CSR 侧（`AC-IU-01`、`AC-IU-06`），DIV 单元不产生异常，故本文不重复 |

### 未决（不进 REQ）

- **算法未落地部分**：SRT 冗余商数字（省 4 级减法链，代价是商位选择表 + 末轮校正）**未实现**，
  无可验证 RTL，写不成需求；若将来引入须另立「商位选择表 + 末轮校正」需求。
- **基 8 两拍流水**：已评估并**否决**（64 位退化为 11–33 拍，超出手册 3–20），不存在待实现能力。
- **除零/溢出快路径**：**明确不做**（与手册 3 拍下界口径冲突，且对单发射核无吞吐收益），
  作为设计取舍记在 §2.1，不是需求。
- **关键路径/频率**：「rem → 4 级 65 bit 减法 → rem」是天然关键路径，能否收敛由 SDC 与综合/PD
  判定（`../plan/sdc.md`），MAS 级无法给出可判据，不进 REQ。
- **注释同步待办**（§3 末条）：文档/注释一致性工作，非硬件行为。
- **手册 4 拍 MUL 标称与 as-built 1 拍的差异**：A-139 已裁定以 as-built 为准，但手册侧修订
  未回写，属未决口径，不写成需求。
