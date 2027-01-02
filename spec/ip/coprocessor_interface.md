---
title: 协处理器接口规格（R3S1 第 12 章 + 附录 B-7）
type: composite
purpose: spec
status: draft
version: 0.2.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, coprocessor, interface, m4]
related_docs:
  - scope.md
  - 变更记录.md
section_meta: []
---

# 协处理器接口规格

来源：R3S1 用户手册（Rev.11，442 页，）。页码 = **PDF 页序**（印刷页 = PDF 页 − 27）。
In-scope 依据：D-07（决策 2-02），里程碑 **M4**。
手册未给细节处置见 `spec/design/assumptions.md#A-18`。

## 1. 使能与异常（PDF p144）

- 自扩展协处理器指令集需在 **`MXSTATUS.COPINSTEE`** 置位后才可执行，否则产生**非法指令异常**。
- 手册未给出 `MXSTATUS` 其它位或 `COPINSTEE` 的具体 bit 位置 → 待附录 C 抽取时补齐（UNKNOWN）。

## 2. 指令接口特性（PDF p145）

| 属性 | 规格 |
|---|---|
| 扩展编码空间 | `custom0` ~ `custom3` |
| 指令类型 | scalar 整型、scalar 浮点、vector |
| 操作数可见性 | GPR、FPR、VGPR 可作 source；支持回写目的寄存器，也允许不回写 |
| 发送时机 | **确认不在错误路径（非投机）后才按序发送**；协处理器收到的均为必须执行的指令 |
| 握手 | `valid`/`ready`：`req` 侧需等到接收方 `ready` 才确认发送成功 |
| 数量 | 可配置最多 **32 个**协处理器；编码中 `index` 字段最大 5 bit 指定目标协处理器 |
| 工具链 | 按功能描述文件自动生成 intrinsic / 汇编器 / 反汇编器 / 调试器适配 |

## 3. 编码约束（PDF p145–p146）

- scalar 类型扩展指令最多 **3 个 source 寄存器**（`rs1`、`rs2`、第三源写进 `rd` 域）。
- vector 类型最多 **4 个 vector source 寄存器**，含 `vm`（标准编码中 1 bit，固定指向 `v0`）。
- `index` 表示目标协处理器（最大 5 bit）；`func` 用于区分同协处理器内不同指令；`rs1/rs2/rd` 依功能可当 GPR/FPR/VGPR 使用，部分编码空间可作立即数。
- vector 协处理器指令默认 **`lmul = 1`，`vlmax = 1 × vlenb/vsew`**。
- 编码 MUST 落在 `custom` 域内、MUST NOT 与厂商扩展指令（附录 B-7）重合。

## 4. 译码接口（PDF p146–p147）

译码模块（手册示例文件名 `ct_idu_id_cop_decd.v`）需暴露：

1. 源操作数与目的操作数索引
2. 指令非法标记
3. 目标协处理器 `index` 编号
4. 浮点/向量类型指令标记

## 5. 退休与流控语义（PDF p147）

- 非投机确认后发送；处理器**快速退休**，不等协处理器的接受响应。
- 需回写的指令，协处理器 MUST 完成回写，否则寄存器资源被持续占用直至耗尽 → 处理器卡死。
- 回写结果经 `resp` 通道返回。
- 互联场景：单核单协处理器、单核多协处理器、多核共享单协处理器、多核共享多协处理器；可直连或经互联网络，协处理器与 CPU 可连同一 shared cache 做数据同步。
- 性能注意：全需回写时会因相关性串行等待拖慢 CPU；不回写的控制指令可连续发送。

## 6. 附录 B-7 预定义协处理器扩展指令（PDF p324 起）

编码固定用 `custom1`（`[6:0] = 0101011`），`reserved` 域按 0 处理，`index` 表示协处理器编号（预定义集最多 4 个）。共 29 条：

| 类别 | 指令 | 条数 |
|---|---|---|
| 整型 | `cpx0` ~ `cpx10` | 11 |
| vector | `vcpx0` ~ `vcpx10` | 11 |
| 浮点 | `fcpx0` ~ `fcpx6` | 7 |

手册明确：这些指令**仅为示例**，不符合需求时可自定义编码；指令功能由用户定义，立即数经 `req_insn` 域传出。

## 7. 待确认项（进 MAS 前必须闭环）

| 编号 | 问题 | 处置 |
|---|---|---|
| Q-1 | `MXSTATUS.COPINSTEE` 位位置与复位值 | 附录 C 抽取时补 |
| Q-2 | `req`/`resp` 通道信号名与位宽（手册仅给 `req_insn`/`req_cop`/`req_hint`/`index` 片段） | 图 12.1~12.3 图注与第 12 章原文逐句核对；缺口记 A-18 |
| Q-3 | 协处理器数量 32 vs 预定义集 4 的关系 | 按"编码空间支持 32、预定义指令集用 4"实现 |
| Q-4 | 第三源操作数经 `rd` 域的合法值范围（与回写目的寄存器冲突时如何区分） | 手册未说明 → A-18 |

## 8. 验证要点（M4）

- `COPINSTEE=0` 时执行自定义指令 → 非法指令异常（定向用例）。
- 32 个 `index` 译码、非法 `index` 行为。
- 非投机才发送：错误预测路径上的自定义指令 MUST NOT 出现在 `req` 通道。
- 不回写指令连续发送不阻塞；回写指令相关性串行正确。
- 协处理器不回写导致资源耗尽的边界（手册声明为设计约束，验证记为约束检查而非缺陷）。

## 9. as-built（2026-11-13）

实现：`rtl/coproc/openpif_cop_defs_pkg.sv`、`openpif_cop_decd.sv`、`openpif_cop_if.sv`。
本节记录**已冻结**的实现契约（与 `spec/design/mas_backend.md` §9 一致）；
手册未给的部分（信号名/位宽/位号）全部登记在 `spec/design/assumptions.md#A-18`。

### 9.1 指令编码（图 12.3 的位号化）

图 12.3 只给字段名与「index 最大 5 bit」，未给位号。按 R 型布局把 `funct7`
的 7 bit 拆成 `index[4:0] + func[1:0]`（宽度和恰为 32）：

| 位 | 31:27 | 26:25 | 24:20 | 19:15 | 14:12 | 11:7 | 6:0 |
|---|---|---|---|---|---|---|---|
| 字段 | `index` | `func` | `rs2/vs2/fs2` | `rs1/vs1/fs1` | `funct3` | `rd` | `custom0–3` |

`funct3` 解释（OpenPif 定义，手册只要求译码暴露「浮点/向量标记」与「是否回写」）：

| funct3 | 含义 |
|---|---|
| `[1:0]` | `00` scalar 整型 / `01` scalar 浮点 / `10` vector / `11` 保留（非法指令） |
| `[2]` | `we`：1 = `rd` 域是目的寄存器；0 = 无回写，`rd` 域作第三源 |

### 9.2 门控（手册 §12.1 + §19.4.1.1）

- 协处理器指令合法 ⇔ `MXSTATUS.COPINSTEE==1 && MXSTATUS.CUSTISAEE==0`；
  其余组合（含 `(1,1)`）一律非法指令（cause 2，`mtval` = 原始 32 bit 编码）。
- 手册声明两位**互斥**、软件同时写 1 时保持原值：因此 `(1,1)` 只是「软件违规后的
  可观测状态」，硬件判非法即可。
- `COPINSTEE` 的**位号仍是 UNKNOWN**（图 19.28 为位图，OCR 不可用 → A-31）。
  本实现的 `openpif_cop_if` 把门控作为输入，core 侧暂接 0 ⇒ 复位态「关闭」，
  与手册复位值一致；打开步骤见 `plan/wiring_req/coproc.md` §4。

### 9.3 与厂商扩展的编码冲突

`custom0` 与厂商扩展共用 opcode `0x0b`，且 `th.ext/th.extu` 的匹配掩码只含
`funct3 + opcode`，因此 **`custom0` 的 `funct3=010/011` 恒等于厂商编码**，不能用
作协处理器指令。译码器对任何 `openpif_xt_decode()` 命中的 `custom0` 置
`o_conflict=1 / o_is_cop=0`（该编码由 core 的厂商路径判定），`custom1–3`
不受影响。这是手册 §12.2.3 第 1 条「MUST NOT 与厂商扩展重合」的结构性保证。

### 9.4 队列、事务号与信用（实现口径）

| 资源 | 容量 | 分配/释放 | 耗尽时 |
|---|---|---|---|
| `iq_cop` | 8 项 | 入队占用；发送握手出队 | `o_enq_ready=0`（IDU 停发该指令） |
| 事务槽 | 8（3 bit txn） | 发送握手当拍分配；匹配 resp 释放 | 队头停发（`o_req_valid=0`） |
| 每 index 信用 | 8 | 同上（按 `index` 独立计数） | 该 index 的队头停发；**全局实现会在此误停其它 index**（单测 I6 用 `OSTD_CAP=2` 例化证明） |
| 回写挂账 PWB | 8（仅 `we=1`） | 发送时占用；resp 释放 | `we=1` 停发 |

- **矢量两拍**占队列 **2 项**（`beat1=0/1`），FIFO 相邻 ⇒ 两次 `req` 握手之间不会
  插入其它请求；事务号只在第 0 拍分配，第 1 拍沿用。
- 入队协议：`o_enq_ready` 在「第 0 拍已入队、第 1 拍未入队」时只接受
  `i_enq_beat1=1`（保证两拍相邻）；IDU MUST 先给 `valid+payload` 再等 `ready`
  （`ready` 依赖 `beat1`，反序会死锁）。
- 回写路由**只认 `i_resp_txn`**；`resp` 的 `index/rd/ptag` 仅作一致性断言
  （不符时 `o_err_resp_mismatch` 脉冲，仍按挂账项写回）。
- 越界/重复 `resp` → 丢弃 + `o_err_unexpected_resp` 脉冲，**不产生架构异常**。
- `i_flush` 只丢**未发送**的队列项；已发送事务的挂账项必须保留到 resp 返回。
  若冲刷时存在「第 0 拍已发、第 1 拍未发」的半条矢量指令 → `o_err_flush_inflight`
  上报（正常接线不会出现：发送点 = 非投机点）。

### 9.5 与 MAS §9.5 的差异（实现新增，勿删）

| 新增 | 原因 |
|---|---|
| `o_wb_we` | MAS 用「`ptag=0` 表示不回写」，但 ptag 0 是合法值；显式 `we` 消除歧义 |
| `o_err_resp_mismatch` / `o_err_flush_inflight` | 断言与调试可见性；MAS 只列了 `cop_err_unexpected_resp` |
| `i_flush` | 顺序核在 EX 入队，冲刷时必须丢弃未发送项 |
| 容量参数 `TXN_CAP/OSTD_CAP/PWB_CAP` | 只为单测能例化「不等容量」以证明每 index 信用独立；默认值 = 包内冻结值 |

### 9.6 验证证据

| 项 | 证据 |
|---|---|
| `AC-COP-01`（未使能即非法） | `verification/testcases/directed/m5_coproc`：12 条 custom0–3 全部 cause 2、`mtval` = 原始编码、`x5` 哨兵不被写；RTL **PASS + MATCH** |
| `AC-COP-02`（32 index） | `verification/tb/unit/tb_openpif_cop.sv` D3/D4（N_COP=4 越界非法、N_COP=32 全 32 合法） |
| `AC-COP-04`（按序） | 单测 I4（`req_insn` 顺序 = 入队顺序） |
| `AC-COP-05/07`（不回写连续发/背压） | 单测 I2/I3（`req_ready=0` 期间 valid 保持、载荷不变） |
| `AC-COP-08`（信用耗尽只停 COP） | 单测 I5/I6（8 在途停发、每 index 信用独立） |
| `AC-COP-09`（编码冲突） | 单测 D6/D1b |
| `AC-COP-10`（txn 路由 vs ptag 复用） | 单测 I9（乱序 resp、按 txn 写回） |
| `AC-COP-11`（越界/重复 resp） | 单测 I10/I11/I12 |
| 超时/协议 | 单测 I13 看门狗（`TMOUT=120` 拍）+ 负向自检 3 注入（`no_resp`/`wrong_data`/`wrong_txn`）必红 |
| lint | `utils/rtl_lint.sh --path rtl`：`rtl/coproc/**` 0 warning；单测编译 0 warning（RTL 侧） |
