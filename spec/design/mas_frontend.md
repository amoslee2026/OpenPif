---
title: OpenPif（原 OPENPIF）前端微架构（openpif_ifu + openpif_idu）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-12
audience: both
direction: output
tags: [design, mas, ifu, idu, frontend, bpu, icache, rename, rob]
related_docs:
  - architecture.md
  - assumptions.md
  - ../spec/isa.md
  - ../spec/cache_mmu.md
  - ../spec/exceptions.md
  - ../spec/csr.md
  - ../spec/sram_list.md
  - ../spec/coprocessor_interface.md
  - iss_contract.md
section_meta: []
---

# OpenPif（原 OPENPIF）前端微架构（`openpif_ifu` + `openpif_idu`）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件展开 `architecture.md` §2 冻结的两个 block：`openpif_ifu`（取指、BPU、循环缓存、I-cache 接口）与 `openpif_idu`（译码、重命名、发射队列、ROB、退休）。**不改**块边界、命名与 §3 参数；M1/M2 差异在 §9 单独成章。

## 0 取证与编号约定

- 页码一律 `R3S1 §x.y（PDF pNN / printed PP）`，printed = PDF − 27；手册未写处标 **UNKNOWN**，推导标 **（推导）**，工程取舍写 **假设 MAS-A-FE-nn / MAS-A-ID-nn**（§13，待登记到 `assumptions.md`，本文件不修改该文件）。
- 手册未枚举的资源（端口划分、队列深度、表项字段）先给可收敛的 W0 取值，再列 UNKNOWN，不把假设写成规格。
- 信号命名：跨 block 通道优先沿用对端 MAS 的既定名（`mas_memory.md` 的 `l1i_*`/`itlb_*`、`mas_backend.md` 的 `uop_*`/`wb_*`）；前端自有信号用 `<模块>_<语义>_<o|i>`，`_o` = 本 block 输出，`_i` = 输入。跨文档差异集中列在 §14.1。
- Mermaid 图不带 `%%{init}%%` 指令，主题与字号由读者端决定（与 `mas_memory.md`/`mas_backend.md` 写法一致）。

| 我需要… | 章节 |
|---|---|
| 看前端整体结构与流水级划分 | §1 |
| 看取指：PC、路预测、指令暂存、循环缓存、非对齐取指、I-cache 接口 | §2 |
| 看 BPU（BHT/BTB/IBP/RAS/L0BTB）组成、预测优先级与更新时机 | §3 |
| 看译码：4 宽、重命名、指令拆分、非法指令判定 | §4 |
| 看发射/ROB：10 端口、队列深度、按序退休、精确异常 | §5 |
| 看 M1 简化版与 M1→M2 参数化兼容 | §9 |
| 看接口表（含方向/位宽/时钟域/复位值） | §6 §7 |
| 看状态机与重定向时序 | §8 |
| 看验收点/UNKNOWN/假设清单 | §10 §11 §13 |
| 看多发射（3-02）怎么落地、判据与施工顺序 | §12 |

## 1 结构与流水级

### 1.1 Block 结构

```mermaid
graph TB
    subgraph IFU["openpif_ifu"]
        subgraph F1["F1 PC 生成"]
            PCGEN["PC Select"]
            L0["L0BTB 快速跳转"]
            LB["Loop Buffer 32B"]
            RAS["RAS 12 层"]
        end
        subgraph F2["F2 查表与访存"]
            WP["Way Predict"]
            BHT["BHT 64Kb BI-MODE"]
            BTB["BTB 1024/2048 2-way"]
            IBP["IBP 256"]
            UT["I-uTLB 接口"]
        end
        subgraph F3["F3 命中与对齐"]
            ALIGN["Instruction Aligner"]
            IQ["Instruction Queue 指令暂存器"]
        end
        PCGEN --> WP
        PCGEN --> BHT
        PCGEN --> BTB
        PCGEN --> IBP
        L0 --> PCGEN
        LB --> PCGEN
        RAS --> PCGEN
        BHT --> PCGEN
        BTB --> PCGEN
        IBP --> PCGEN
        WP --> ALIGN
        UT --> ALIGN
        ALIGN --> IQ
    end
    subgraph IDU["openpif_idu"]
        subgraph DD["D1/D2 译码"]
            DEC4["4 宽译码 + 非法判定"]
            SPLIT["指令拆分"]
        end
        subgraph RN["RN 重命名"]
            RAT["RAT 4 宽"]
            FL["Free List"]
            MV["Move Elimination"]
        end
        subgraph IS["IS 发射"]
            IQS["9 个发射队列"]
            SEL["唤醒与选择"]
            PRF["PRF INT96 FP64 VEC64"]
        end
        subgraph RT["RT 退休"]
            ROB["ROB 256（在飞 128）"]
            EXC["精确异常"]
        end
        DEC4 --> SPLIT
        SPLIT --> RAT
        RAT --> FL
        RAT --> MV
        RAT --> IQS
        IQS --> SEL
        SEL --> PRF
        PRF --> ROB
        ROB --> EXC
    end
    L1I["openpif_l1i 或 M1 memory 适配"] --> ALIGN
    UT --> MMU["openpif_mmu I-uTLB"]
    IQ -->|"取指组 最多 8 条"| DEC4
    SEL -->|"10 个发射端口"| EXEC["openpif_iu / fpu / vu / lsu"]
    EXEC -->|"写回 ptag"| ROB
    ROB -->|"冲刷 + 重定向 PC"| PCGEN
    ROB -->|"BPU 更新 1 条/拍"| BTB
    CSR["openpif_csr"] -->|"cfg 与 trap 入口"| ROB
    ROB -->|"异常 / mret / sret"| CSR
```

### 1.2 流水级映射

手册只给总级数 9–12（§1.2.2，PDF p29 / printed 2），未给逐级划分；下表是（推导）映射，作为 RTL 与 SDC 的统一口径。

| 级 | 名称 | IFU/IDU 职责 | 依据 |
|---|---|---|---|
| F1 | PC 生成/BPU 查 | PC 选择、L0BTB、循环缓存命中、RAS、I-cache 索引（VA） | §7.2.2–§7.2.8（PDF p88–p90）；级数属推导 |
| F2 | 查表与访存 | 路预测选择、I-uTLB 查、I-cache tag 比较/数据读出、BHT/BTB/IBP 结果 | §6.2.2（PDF p79）、§7.2.1（PDF p88） |
| F3 | 命中/对齐/入队 | 命中判定、跨边界指令对齐、组截断、缺失/预取判定、写指令暂存器 | §7.2.1（PDF p88）；对齐细节假设 |
| D1 | 预译码 | 指令长度/边界/分支类型识别，喂 RAS 与 BPU 早更新 | §7.2.7（PDF p90）「取指单元译码得到」 |
| D2 | 全译码 | 展开压缩、非法/门控判定、拆分 | §2.2.2（PDF p38）、§3.1.5（PDF p48–50） |
| RN | 重命名 | **6 宽** RAT/Free List、move elimination、分配 ROB | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:25,75` |
| IS | 发射 | 入队/唤醒/选择（每拍最多 **6** 条进 IQ，**8** 个按类型发射口） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:40,75` |
| RF | 读 PRF | 物理寄存器读（多读口） | §2.2.5（PDF p38）PRF 属 RTU |
| E | 执行 | IU/FPU/VU/LSU | §2.2.3–§2.2.4（PDF p38） |
| W | 写回 | ptag + 数据 + 异常标记；广播唤醒 | 推导 |
| RT | 退休 | 按序退休 **6 条/拍**、释放 ptag、提交 BPU 更新、精确异常 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:29` |

合计 **14 级**（`F1..W1`，as-built；旧文「11 级」为推导值）`@spec-ref spec/design/architecture.md:223`。

### 1.3 吞吐预算

| 项 | W0 值 | 依据 |
|---|---|---|
| 取指带宽 | **64 B/拍**（4×16 B bank），最多 **12** 条指令/拍入 ibuf | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:23-24` |
| 分支方向预测 | 1 条/拍 | §7.2.4（PDF p89） |
| 译码 | **6 条/拍**（as-built） | `@spec-ref rtl/common/openpif_params_pkg.sv:25` |
| 重命名/分发入队 | **6 条 uop/拍**（as-built） | `@spec-ref rtl/common/openpif_params_pkg.sv:25,75` |
| 发射 | 最多 **8** 条 uop/拍（8 个按类型端口各 1） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:40` |
| 退休 | **6 条/拍**（`MHINT.SRE=1` 时 1 条/拍） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:29` |
| 标量 load/store | 双发射、全乱序 | §2.2.4（PDF p38） |
| 向量 load/store | 单发射 | §2.2.4（PDF p38） |

## 2 取指单元（`openpif_ifu`）

### 2.1 PC 生成

PC 来源优先级（每拍至多 1 个，F1 组合选择）：

| 优先级 | 来源 | 说明 | 依据 |
|---|---|---|---|
| 1 | 冲刷重定向 | `idu_ifu_redirect_pc_o`（分支误预测、异常入口、`mret`/`sret`、`fence.i`/`SYNC.IS`） | §2.2.3（PDF p38）BJU 单周期完成误预测处理；§5.1（PDF p71）指令边界异常；§6.1.2（PDF p77）`SYNC.IS/I` 清流水线重新取指 |
| 2 | L0BTB 命中 | 连续跳转的第二跳在第一级发起 | §7.2.8（PDF p90） |
| 3 | 循环缓存命中 | 直接给出指令与跳转目标 | §7.2.3（PDF p89） |
| 4 | BPU 预测跳转 | RAS → IBP → BTB+BHT | §7.2.4–§7.2.7（PDF p89–p90） |
| 5 | 顺序 | `PC + 4`（32 位）/`PC + 2`（压缩） | §1.2.2（PDF p29）按序取指；§3.1.5（PDF p48–p50）压缩 |

- PC 恒 16 位对齐（`PC[0] = 0`）；RISC-V C 使 `IALIGN = 16`，因此 **不产生指令地址非对齐异常（cause 0）**（`R3S1 §19.1.3.2`，PDF p372；`exceptions.md` §1.3）。复位后 PC 取 CSR 侧 `MRVBR` 保存的复位异常向量基址（§19.4.1.8，PDF p404），其初始值由硬件 `pad_core(x)_rvba[39:1]` 决定（§14.7.1，PDF p157）；`MRMR` 已删除、核心复位由 `pad_core(x)_rst_b` 控制（同页）。
- 取指顺序性：一个取指组最多跨 2 个 64B 行、最大 8 条指令；组在「预测跳转」处截断（§7.2.4 每拍只预测 1 条分支 → 组后部只能是顺序指令）。**假设 MAS-A-FE-02**。

### 2.2 路预测

| 项 | 规格 | 依据 |
|---|---|---|
| 目的 | 只访问预测路，省 I-cache 动态功耗 | §7.2.2（PDF p88–p89） |
| 使能 | `MHINT.IWPE` | §7.2.2（PDF p88–p89）；§19.4.1.6（PDF p402） |
| 顺序访问 | 按上次命中的路预测本次访问 | §7.2.2（PDF p88） |
| 跳转访问 | BTB 表项携带目标行路预测信息 | §7.2.2（PDF p88–p89）、§7.2.5（PDF p89）「维护指令高速缓存路预测信息」 |
| 预测无效 | 并行访问两路（等价于 `IWPE=0`） | 推论：§7.2.2「在路预测信息有效时关闭无效数据路」 |
| 修复 | 命中路 ≠ 预测路 → 用命中路更新顺序路预测表 | 假设 MAS-A-FE-10 |
| 接口 | `l1i_req_way_pred[1:0] = {有效, way}` 送 L1I | §7.2.2（PDF p88–p89） |

- 顺序路预测表：每 set 1 bit，深度 = I-cache set 数（32KB/2 路/64B → 256，推导自 §7.2.1 PDF p88），复位值 0（两路都访问的前置条件）；无 SRAM 项（`sram_list.md` 未列，按 flop 实现）。
- 路预测错误只影响性能，不改变架构行为 → 验收 R2/§10 `G-FE-4`。

### 2.3 指令暂存器（Instruction Queue）

手册只给名称（§2.2.1，PDF p38「指令暂存器」），深度与组织 **UNKNOWN**（§11 U-FE-1）。W0 取值：

| 项 | W0 值 | 说明 |
|---|---|---|
| 组织 | 队列，每项 = 一个取指组（≤8 条 + PC + 长度位 + 预测元数据） | 与 §1.3 的 8 条/拍对齐 |
| 深度 | 8 组（最多 64 条指令） | 假设 MAS-A-FE-01：吸收「8 条/拍取指 vs 4 条/拍译码」的速率差，约 2 拍抖动余量 + 缺失恢复 |
| 写 | IFU 侧 1 组/拍（F3） | 推导 |
| 读 | IDU 侧 1 组/拍（4 条译码从组头取，余量留在队列内重对齐） | §2.2.2（PDF p38）4 译码 |
| 满 | `ifu_idu_grp_rdy_i = 0` → F3 停、F2/F1 冻结 | A-14 单拍 valid/ready 规则 |
| 冲刷 | 收到 `idu_ifu_flush_vld_o` 当拍清空，`ifu_idu_flush_ack_o` 次拍回 1 拍脉冲 | §8.4 |

### 2.4 循环加速缓存器（Loop Buffer）

| 项 | 规格 | 依据 |
|---|---|---|
| 容量 | 32 B | §7.2.3（PDF p89） |
| 功能 | 短路循环体装入后，命中时直接给指令 **与跳转目标**，关闭 I-cache/BHT/BTB 访问 | §7.2.3（PDF p89） |
| 使能 | `MHINT.LPE` | §7.2.3（PDF p89）、§19.4.1.6（PDF p402） |
| 装入判据 | **UNKNOWN**：手册只说「检测到短循环指令序列」 | §11 U-FE-7 |
| 假设判据 | 同一取指窗口内出现「向后且落在 32B 内的已取指令」两次 → 装入循环体；替换为直接映射（1 个 loop） | 假设 MAS-A-FE-07 |
| 失效 | `fence.i`、`ICACHE.IALL/IPA` 命中自身、store 到循环体页（由 `fence.i` 语义覆盖） | §3.1.1（PDF p42–45）`FENCE.I`；§3.2.4（PDF p54） |
| 存储 | 触发器阵列，非 SRAM（`sram_list.md` SRAM-20 记为介质 UNKNOWN，推断 flop） | `sram_list.md` §2.1 SRAM-20 |

### 2.5 非对齐取指与指令对齐

前端 MUST 支持 16/32 位混合指令流（§3.1.5，PDF p48–p50；§1.2.2，PDF p29），因此「非对齐」指 **32 位指令跨取指节拍/行/页边界**：

| 情形 | 处理 | 依据 |
|---|---|---|
| 32 位指令跨 16B 取指节拍 | F3 保留上一拍高 16 位作 carry，拼装后送队列；IDU 见到的 `grp_insn` 已完整 | 推导（128 bit/拍，§7.2.1 PDF p88） |
| 32 位指令跨 64B 行 | F3 发起下一行请求；组截断在行边界之后 | 推导 |
| 32 位指令跨 4KB 页 | F1 抑制跨页取指，拆成两个请求（两次翻译）；跨界指令的第二个 16 位来自新页 | 假设 MAS-A-FE-03（`I-uTLB` 一次只翻一个 VA，§6.2.2 PDF p79） |
| 取指地址 | 恒 16 位对齐，不存在奇地址取指 | §19.1.3.2（PDF p372）、`exceptions.md` §1.3 |
| 重定向后残留 | 重定向清 carry 与在飞节拍，禁止拼出跨重定向的「伪 32 位指令」 | 推导（正确性要求） |
| 取指访问异常 | `cause = 1`（取指访问错误）/`12`（取指页面错误），`mtval = VA`，随组携带 `exc_vld/cause/tval` | `exceptions.md` §1.3（PDF p72）、表 5.2（PDF p73） |

### 2.5.1 16 B 块缓冲与失效契约（S2 as-built，2026-11-16）

一次 16 B 响应里最多有 4 条指令（RV64C 混合流），块缓冲把这 4 条一次性展开进 8 槽
组队列，块内不再重复请求；这是「每次取指往返交付 >1 条」的唯一来源（实测
`l1i_req_per_insn` 1.12 → 0.62 @ `m1_boot`、1.14 → 0.36 @ `m1_rvc`）。

| 项 | 实现位置与口径 |
|---|---|
| 状态 | `rtl/core/openpif_ifu_grp.sv` 的 `blk_vld_q`/`blk_base_q`（= `pc[63:4]`）/`blk_data_q`（128 bit）。**S2 前**这份副本在 `openpif_core.sv` 的 IF 段（`if_blk_*`），S2 随单条装配一起迁入组包器；core 侧只保留 `IF_BLK_BUF_EN` 参数（不再门控，块缓冲对组交付恒定开启） |
| 命中判据 | `in_blk = blk_vld_q && (pc[63:4] == blk_base_q)`；命中时 `cur_data = blk_data_q`，不再发请求 |
| 何时作废 | 见下表六类来源（`i_blk_inval` 是「无条件作废」，`i_smc_vld`+`i_smc_blk_base` 是「本核写命中该块」的定向作废；两者与重定向/flush 一样**同拍胜出**） |
| 顺序 | 作废判据放在「响应装块 / 展开入队」之后 ⇒ 同拍既有新装填又有失效请求时以失效为准 |
| 跨块 | 32 位指令跨 16B 边界时进入 `straddle_q` 相位：暂存低半字、`pc` 直推下一块基址、块缓存作废（否则 `in_blk` 仍成立会让续拼取到本块字节） |

失效来源（MUST 全覆盖；`rtl/core/openpif_core.sv` 的 `grp_blk_inval` 一处收敛）：

| # | 来源 | 原因 |
|---|---|---|
| 1 | `l1i_cacheop_vld`（`fence.i` / `ICACHE.IALL*` / `SYNC.IS`） | L1I 内容被改写/失效，副本可能陈旧 |
| 2 | `fence_wait` / `sfence_wait` / `sfence_go` | 翻译可能改变（同一 VA 指向新 PA） |
| 3 | `dbg_halted_q` / `dbg_halt_pend`（调试排空） | 排空期间不保证副本与 L1I 一致（DM 可写内存） |
| 4 | `dcsn_sn_req_vld` / `ciu_sn_req_vld`（他核 snoop） | SMP 下他核改写本核缓存的指令块 |
| 5 | 本核 store 命中该块（`sq_l1d_req_*`，自修改代码） | 同核 SMC |
| 6 | 重定向 / `flush_younger` | 组包器内部直接作废（`i_redirect_vld` 分支），不在 core 侧重复 |

判据：`m3_cmo`（I 侧维护）、`m3_fencei_patch_next`（fence.i + patch）、`m4_coh_cmo` /
`m4_smp_basic`（他核 snoop）签名 MATCH；块缓冲曾因漏掉第 5 类使 `m4_smp_basic`
1470→1362 拍并签名失配，这条回归是本节契约的原始证词。

### 2.6 I-cache 接口（命中/缺失/预取）

L1I 结构由 `cache_mmu.md` §1.1 与 SRAM-01/02 定义（2 路、64B 行、VIPT、128 bit 读、FIFO、Parity），本 block 只定义**请求/响应契约**（§7.1 接口表）。

| 事件 | IFU 行为 | 依据 |
|---|---|---|
| 命中 | F2 得到 128 bit 数据，F3 直接对齐入队；同步更新顺序路预测 | §7.2.1–§7.2.2（PDF p88–p89） |
| 缺失 | 停止该组前进，请求交 L1I MSHR；缺失期间同 set 其它行的取指可继续（I-cache 非阻塞由 L1I 侧保证，深度 UNKNOWN） | §7.2.1（PDF p88）；`cache_mmu.md` §1.3 U-02 |
| 缺失 snoop D-cache | 由 L1I 实现（开关位在 L1I/LSU 侧），IFU 不建端口 | §7.2.1（PDF p88）「缺失的请求会 snoop 数据高速缓存」 |
| 行回填 | 命中后 `l1i_resp_*` 逐 16B 节拍返回，F3 逐拍消费；每拍由 `l1i_resp_vld & l1i_resp_rdy_o` 握手（BM-2），IFU 停顿（`rdy` 拉低）期间该节拍由 L1I **保持**直到被接收 | 推导；§7.1 |
| Parity 1 bit 错 | L1I 使该行无效并重新向总线取指；IFU 视为 miss 重发同一请求；错误信息落 `MCER`（`RAMID` 0/1） | §7.7.1（PDF p98）；`sram_list.md` §3.1 |
| 预取 | 由 `openpif_l1i` 内部执行（`MHINT.IPLD` 经 `l1i_cfg_ipld` 送达）：本行 miss 时预取下一条连续行，须与当前行同 4KB 页，读敏感外设地址禁止进指令空间，结果进 L1I 内的预取缓冲器；IFU 只在 miss 时等待 | §7.5.1（PDF p95）；`mas_memory.md` §4.5 |
| 预取缓冲深度 | **UNKNOWN**（只写「预取缓冲器」），归 L1I 侧定义 | §11 U-FE-8；MAS-A-FE-08 |
| L2 预取 | L2 侧按 `MCCR2.IPRF` 预取 0/1/2/3 行并回填 L2，IFU 不参与 | §7.5.4（PDF p96） |
| 复位状态 | 复位后 I-cache 自动无效化且默认关闭（`MHCR.IE=0`）；关闭时取指直达内存，功能不受影响 | §7.6（PDF p96）、§19.4.1.2（PDF p395–p396） |
| 无效化请求 | `fence.i`、`ICACHE.IALL/IALLS/IPA`、`SYNC.IS/I` 退休后由前端发 `l1i_cacheop_*`，等 `l1i_cacheop_done` 再放行取指；DVM 广播失效由 CIU 经 `l1i_dvm_inval_*` 驱动，不经前端 | §3.1.1（PDF p42–p45）、§3.2.4（PDF p54）、§6.1.2（PDF p77） |

## 3 分支预测单元（BPU）

### 3.1 组成（W0 配置）

| 结构 | 规格 | 使能 | 删/改依据 |
|---|---|---|---|
| BHT | 64 Kb，BI-MODE（跳转预测器 + 非跳转预测器 + 选择器），1 条方向预测/拍；索引 = 分支历史 + 当前分支地址 | 常开（无单独使能位） | §7.2.4（PDF p89）；§1.2.2（PDF p29）「64Kb 的两级多路并行分支预测器」 |
| BTB | 1024 表项（可配 2048），2 路组相联，低位 PC 选择替换，维护 I-cache 路预测信息 | `MHCR.BTB`（=0 关目标预测） | §7.2.5（PDF p89）；表 1.1（PDF p30）；§19.4.1.2（PDF p396） |
| IBP | 256 表项，按分支历史区分同一间接分支的多个目标 | `MHCR.IBPE` | §1.2.2（PDF p29）；§7.2.6（PDF p89–p90）；§19.4.1.2（PDF p396） |
| RAS | 12 层嵌套，超出即预测错误（不抛异常） | `MHCR.RS` | §7.2.7（PDF p90） |
| L0BTB | 取指第一级，记录连续跳转的第二跳地址与目标，至少省 1 拍 | `MHCR.L0BTB` | §7.2.8（PDF p90）；§19.4.1.2（PDF p396） |
| 方向预测指令集 | `BEQ/BNE/BLT/BLTU/BGE/BGEU/C.BEQZ/C.BNEZ` | — | §7.2.4（PDF p89） |
| 目标预测指令集 | 上述 8 条 + `JAL/C.J`（BTB）；`JALR`（除 X1/X5）、`C.JALR`（除 X5）、`C.JR`（除 X1/X5）（IBP） | — | §7.2.5–§7.2.6（PDF p89–p90） |
| 清空手段 | `MCOR.BHT_INV/BTB_INV/IBP_INV/L0BTB_INV`，写 1 启动、完成后硬件清 0 | — | §19.4.1.3（PDF p397） |

### 3.2 存储映射与索引（假设）

| 结构 | W0 组织 | 依据/说明 |
|---|---|---|
| BHT | 1024×64 + 128×16 两片（SRAM-16）；每项 = 跳转计数器 2 bit + 非跳转计数器 2 bit + 选择器 1 bit（每索引覆盖 8 条分支时按 bank 内偏移展开） | 阵列宽度取自 `sram_list.md` SRAM-16；索引/历史位宽 **UNKNOWN**（§11 U-FE-4），假设 MAS-A-FE-05：索引 = `PC[12:2] ^ GHR[10:0]`，GHR 16 位 |
| BTB | 1024 项 = 512 set × 2 way；每 way 一项 44 bit = `{tag[19:0], target[23:0]}`；第二片 512×22 存 `{valid, way_pred, is_call, is_ret, 部分 tag}` | 表项数/相联度取证自 §7.2.5；字段划分由 `sram_list.md` SRAM-17 的宏宽度（512×44、512×22）反推，**假设 MAS-A-FE-06** |
| IBP | 256×23（SRAM-18 `_nobw`）；每项 = 23 bit 部分目标地址，索引 = `{GHR[7:0] ^ PC[11:4]}` | 容量取证自 §1.2.2；索引/字段 **假设 MAS-A-FE-09** |
| RAS | 12 × 64 bit 触发器 + 栈指针 + 饱和计数（防下溢） | §7.2.7（PDF p90）；`sram_list.md` SRAM-19 推断 flop |
| L0BTB | 4 项全相联（地址 + 目标 + 有效） | 表项数 **UNKNOWN**（§11 U-FE-9），假设 MAS-A-FE-04 |

### 3.3 预测优先级与组截断

```text
L0BTB 命中（第一级） > 循环缓存命中 > RAS 命中（返回） > IBP 命中（间接）
  > BTB 命中 + BHT 方向 > 顺序取指
```

依据：§7.2.8（PDF p90）「在第一级发起跳转」；§7.2.3（PDF p89）循环缓存关闭 ICache/BHT/BTB；§7.2.7（PDF p90）返回预测；§7.2.6（PDF p89–p90）间接分支；§7.2.5（PDF p89）目标。

- 一个取指组内最多 1 次预测跳转，跳转后 PC 换向、组截断（§7.2.4 每拍 1 条分支预测）。
- 预测结果必须随指令带到后端：`ifu_idu_grp_pred_taken/pred_target` + `bht_hit/btb_hit/btb_idx/ras_hit/ibp_hit/l0_hit/loop_hit/ghr`，供退休侧更新与诊断（§7.1）。

### 3.4 RAS 规则

| `rd` 是 link | `rs1` 是 link | `rs1 == rd` | RAS 动作 | 依据 |
|---|---|---|---|---|
| 否 | 否 | — | 无 | 表 7.1（PDF p90） |
| 否 | 是 | — | pop | 同上 |
| 是 | 否 | — | push | 同上 |
| 是 | 是 | 0 | push + pop | 同上 |
| 是 | 是 | 1 | push | 同上 |

- link 寄存器 = X1/X5（RISC-V 约定；手册表 7.1 只写 `link`，具体编号见 §7.2.6 PDF p90 对 X1/X5 的用法）。
- RAS 在 **F1/D1 早译码**时 push/pop（§7.2.7 PDF p90「取指单元译码得到」）；超标量/压缩指令同拍多条时按组内顺序串行处理（假设 MAS-A-FE-11）。
- 第 13 层嵌套：不再 push，标记 `ras_overflow`，后续 pop 直接判预测错误（§7.2.7「超出嵌套次数会导致目标地址预测错误」）。

### 3.5 更新时机

| 事件 | 更新对象 | 时机 | 依据 |
|---|---|---|---|
| 条件分支方向 | BHT（计数器/选择器） | **退休提交点**，用 `rtu→BPU` 更新总线，1 条分支/拍 | 手册未定时机（§11 U-FE-12）；1/拍上限取自 §7.2.4（PDF p89） |
| 分支目标 | BTB 分配/替换（2 路，低位 PC） | 退休提交点 | §7.2.5（PDF p89） |
| 间接分支目标 | IBP（按 GHR 区分） | 退休提交点 | §7.2.6（PDF p89–p90） |
| 连续跳转 | L0BTB 装入/更新 | 退休提交点，成对记录 | §7.2.8（PDF p90） |
| 调用/返回 | RAS push/pop | F1/D1（预测侧，非提交） | §7.2.7（PDF p90） |
| 路预测 | 顺序表 + BTB 表项内路信息 | 命中/退休两路：命中即时修顺序表；BTB 内路信息随目标更新 | §7.2.2、§7.2.5（PDF p88–p89） |
| 清空 | MCOR.*_INV | CSR 写后 1 拍内启动，清扫由 IFU 后台完成（每次 1 组，不动流水） | §19.4.1.3（PDF p397） |

退休提交更新的理由（假设 MAS-A-FE-12）：非提交路径的分支会污染 BHT/IBP，且手册未给「投机更新 + 回滚」的机制；代价是训练延迟约 1 次流水往返（可接受，正确性不受影响）。**M1 无 BPU**，该总线在 M1 保持端口存在但恒 0。

## 4 译码单元（`openpif_idu`）

### 4.1 译码宽度与分级

| 项 | 规格 | 依据 |
|---|---|---|
| 宽度 | 4 条/拍，同时检测数据相关性 | §2.2.2（PDF p38） |
| D1 | 长度/边界/分支类型/是否为 call/ret（供 RAS 与 BPU 早更新） | §7.2.7（PDF p90） |
| D2 | 压缩展开（16→32）、主译码表、非法/门控、拆分 | §3.1.5（PDF p48–p50）；§3.2 门控（PDF p50） |
| 压缩展开 | 展开成等价 32 位微操作，保留 `len=2`；与 32 位共用执行器 | §3.1.5（PDF p48–p50）、`isa.md` §2.5 |
| 队头阻塞 | 组内出现非法/需串行 uop 时，只放行其之前的 uop，其余留在组内下拍重试 | 推导 |
| 门控检查位置 | D2 末级；命中前不得读 GPR、不得写任何状态 | `isa.md` §2.7 gate `G-ISA-XA-3` |

### 4.2 物理寄存器重命名

| 项 | W0 值 | 依据 |
|---|---|---|
| 重命名宽度 | 4 ptag/拍 | 推导自 §2.2.2 4 译码 |
| 物理寄存器 | INT 96、FP 64、VEC 64 | **假设 MAS-A-ID-01**（手册只看「物理寄存器堆」§2.2.5 PDF p38；旧登记 A-01 为 160（int96/fp-v64），本设计把 FP/V 拆开以适配 RVV 128 bit） |
| 架构寄存器 | INT x0–x31、FP f0–f31、VEC v0–v31 | §4.2（PDF p59–p60，`csr.md` U-9） |
| RAT | 每类 32 项（int/fp/vec），4 读 4 写/拍 | 推导 |
| x0 | 恒映射 ptag0，不分配、不释放、不写回 | 推导（`rd=x0` 不写回，`isa.md` §2.1） |
| Free List | 每类一个 FIFO；4 pop（分配）/最多 3 push（退休释放） | 推导（退休 3/拍 §2.2.5） |
| 回滚 | **不做 checkpoint**：ROB 每项存 `old_ptag`，冲刷时从最老被冲刷项起反向归还 ptag 并回滚 RAT | **假设 MAS-A-ID-02**（手册 U-ID-2） |
| move elimination | `mv rd, rs` / `c.mv` / `fmv.s` 在 RN 直接把 `rd` 映射到 `rs` 的 ptag，不发执行 uop；ROB 记 `is_move=1`，退休时随指令计数 | §1.2.2（PDF p29）「支持 0 延时 move 指令」 |
| 发射前读 PRF | RF 级读 src1/src2/src3 随 uop 下发（标量 64 bit；向量 uop 按 §7.4 两拍打包，每拍给 64 bit 半，两拍 = 128 bit 全宽）；写回同时广播唤醒 | §2.2.5（PDF p38）PRF「结果的乱序回收和传递」 |

- ptag 编码（8 bit）：`0` = x0/常数 0；`1..96` INT、`97..160` FP、`161..224` VEC；uop 中 ptag 统一 8 bit（§7.4 `uop` bundle）。
- 重命名后仍按序分配 ROB（§2.2.5 乱序回收、按序退休）。

### 4.3 指令拆分

| 原始指令 | 拆分结果（uop 序列） | uop 数 | 依据 |
|---|---|---|---|
| `LxIA/LxIB`（segment 式基址自增） | load + ALU（基址回写），基址回写晚于访存成功 | 2 | 表 3.8（PDF p52–p53）「拆分为 load/store 指令和 alu 指令」；`isa.md` §2.9 |
| `SxIA/SxIB` | store + ALU（基址回写） | 2 | 同上 |
| `LDD/LWD/LWUD` | 2 × load（两路目的寄存器 `rd`、`rd+1`） | 2 | 表 3.8（PDF p52–p53）「拆分为两条 load/store」 |
| `SDD/SWD` | 2 × store | 2 | 同上 |
| `LR.W/D`、`SC.W/D`、9 类 AMO × 2 宽 | load + ALU + store 的原子序列（同一 ROB 组，不可与其它访存交错到同一地址） | 3 | 表 3.3（PDF p46）「拆分为多条原子指令执行」；`isa.md` §2.3 |
| `FMV.X.W`、`FEQ/FLT/FLE`、`FCLASS.S`、`FCVT.W/WU/L/LU.S` | 执行 + GPR 回写两拍（对应手册「1+1」「3+1」） | 2 | 表 3.4（PDF p46–p48）；`isa.md` §2.4 |
| `FMADD/FMSUB/FNMSUB/FNMADD` | 1 uop（4 拍，单次舍入） | 1 | 表 3.4（PDF p46–p48） |
| RVV `vle*/vse*`（unit-stride/strided/indexed，含 `nf` 段式） | 按元素/字段拆多个 uop；段式 load/store 按 field 拆（segment load/store） | ≥1 | §1.2.3（PDF p30「支持 segment load、store 指令」）；§3.1.6（PDF p50）；**假设 MAS-A-ID-03**（拆分粒度） |
| RVV 运算指令 | 按 VLEN=128 / SEW 拆 1–2 拍 uop（128 bit = 2×64） | 1–2 | §1.2.3（PDF p29）VLEN=128；§2.2.3（PDF p38）矢量单元在浮点单元基础上扩展 |
| `vsetvl/vsetvli/vsetivli` | 1 uop + 串行化屏障（更新 `vtype/vl` 后才放行后续向量 uop） | 1 | `isa.md` §2.6 |
| 16 位压缩指令 | 展开为 32 位规范 uop，不拆分，`len=2` | 1 | §3.1.5（PDF p48–p50） |
| `FENCE` | 1 uop，阻塞至前序访存完成 | 1 | 表 3.1（PDF p42–p45）「不定周期」 |
| `FENCE.I` | 1 uop + 退休后前端冲刷 + I-cache 无效 | 1 | 表 3.1（PDF p42–p45）；`isa.md` §2.1 |
| `CSR*`、`MRET/SRET`、`SFENCE.VMA` | 1 uop，阻塞执行（更老指令全退休、在途访存全应答） | 1 | 表 3.1（PDF p42–p45）「阻塞执行、不定周期」 |
| 协处理器 `custom0–3`（`cpx*/vcpx*/fcpx*`） | 1 uop；**非投机**：退休确认后才经 COP 接口发送，不等接受响应 | 1 | §12.2.1（PDF p145）；`coprocessor_interface.md` §2/§5 |

- 拆分产生的 uop 共享同一 `rob_idx` 组，异常只记在组内最老 uop，退休按组边界对齐（保证精确异常，§5.1 PDF p71）。
- 拆分表是 ISA 层与执行层唯一衔接点；新增拆分 MUST 在此表登记，不得在 RTL 里隐式拆分（可维护性约束）。

### 4.4 非法指令判定

| 条件 | 结果 | 依据 |
|---|---|---|
| 未定义/保留编码（含 16 位 `0x0000`） | cause 2 | `isa.md` §2.1/§2.5（PDF p42–p50）；C 全零编码按 RISC-V C 定义（`isa.md` U-ISA-7） |
| `C.JR`（`rs1=0`）、`C.ADDI4SPN`（`imm=0`）等保留形式 | cause 2 | `isa.md` §2.5 |
| **RV64D 压缩档**：`C.FLD/C.FSD/C.FLDSP/C.FSDSP` | **已合法**（2026-11-13 as-built，A-17b）：展开为 `FLD/FSD`，只有 `FS=00`（D 未启用）才 cause 2；**`C.FLDSP rd=0` 不是保留编码**（rd 是 fregidx，f0 合法；I-155） | A-17b（`assumptions.md#A-17b`）；`isa.md` §2.4.1/§2.5；SAIL `zcd_insts.sail`（`C_FLDSP : fregidx`） |
| `misa.D = 1` | 与 D 指令合法一致（A-17b 起；`misa` 仍是信息性字段，不是使能开关） | A-32（`assumptions.md#A-32`） |
| 厂商算术/位操作/内存访问类，`CUSTISAEE=1` 且 `COPINSTEE=0` 才合法 | 否则 cause 2 | §3.2 开篇（PDF p50）；§3.2.7.2（PDF p57）；`isa.md` §1.3 |
| Cache/多核同步子集：`CUSTISAEE` 与 `COPINSTEE` **恰一为 1** | 其余组合 cause 2 | 同上 |
| 协处理器扩展指令，`COPINSTEE=1` 且 `CUSTISAEE=0` | 否则 cause 2 | §3.2.7.2（PDF p57）；§12.2（PDF p144） |
| `mstatus.FS=00` 时的浮点指令 | cause 2（[INFERENCE]：手册写「产生异常」未写类型，按 Priv 规范取非法指令） | §19.1.2.1（PDF p367）；`csr.md` §3.2 |
| `mstatus.VS=00` 时的向量指令 | cause 2（同上） | §19.1.2.1（PDF p368） |
| `vtype.VSEW ∉ {000,001,010,011}` 等非法 `vtype` | cause 2，且不写向量状态 | 表 19.2（PDF p392）；`isa.md` §2.6 `G-ISA-V-3` |
| CSR 特权级/只读位违规 | cause 2 | §19.1.1（PDF p365–p366）；`csr.md` §3.1 |
| `mstatus.TVM` 下 S 态 `sfence`/`satp`，`TW` 下 `wfi`，`TSR` 下 `sret` | cause 2 | §19.1.2.1（PDF p367–p368）；`csr.md` §3.2 |
| 未实现 CSR 地址（不在 `f_csr_impl()` 且非 PMU/ECC/触发器 claim） | **cause 2**（`mcause=2`、`mtval`=指令编码）；实现集内地址的未建模位才是读 0/写忽略的哑寄存器 | A-217（哑寄存器部分见 A-30）；`csr.md` §3.4 |
| 取指地址非对齐 | **不产生**（IALIGN=16，cause 0 未实现） | §19.1.3.2（PDF p372）；`exceptions.md` §1.3 |

- 非法判定在 D2 完成并以 uop 异常标记随行；**副作用零容忍**：判定命中前不得读 GPR、不得分配 ptag、不得写 CSR（`isa.md` `G-ISA-XA-3`）。
- 门控位与 `mstatus.FS/VS` 由 CSR 块以字段形式送来（§7.5 `csr_idu_cfg_i`）；具体 bit 号 **UNKNOWN**（图 19.28/19.33 为位图，`csr.md` U-1；§11 U-FE-11）。

## 5 发射、ROB 与退休

### 5.1 10 个执行端口分配

手册只给「10 执行」（§1.2.2 PDF p29），**未枚举端口**（§11 U-FE-3）。下表为 W0 分配（假设 MAS-A-ID-04），执行单元构成取证自 §2.2.3（PDF p38）。

| 端口 | 名称 | 处理 uop | 时延 | 依据 |
|---|---|---|---|---|
| p0 | `alu0` | 整数 ALU/逻辑/移位/比较/位操作（`TST/REV/FF0/FF1/EXT...`）/CSR 地址计算 | 1 | §2.2.3（PDF p38）；§3.2.2（PDF p51）位操作 1 周期 |
| p1 | `alu1` | 同 p0（第二 ALU，双 ALU 才撑得起 4 译码 + 2 访存） | 1 | 同上；推导 |
| p2 | `mul` | `MUL/MULH/MULHSU/MULHU/MULW`、`MULA/MULS/MULAW/MULSW/MULAH/MULSH` | 4 / 累加 1 | 表 3.2（PDF p45）；表 3.6（PDF p50–p51） |
| p3 | `div` | `DIV/DIVU/REM/REMU/*W` | 3–20 | 表 3.2（PDF p45） |
| p4 | `bru` | 条件分支、`JAL/JALR`、`MRET/SRET` 控制流发起 | 1 | §2.2.3（PDF p38）「BJU 单周期完成分支预测错误处理」 |
| p5 | `falu` | FP 加减/比较/转换/符号注入/分类/`FMV`；**兼矢量** VFALU | 3（FP→GPR 多 1） | 表 3.4（PDF p46–p48）；§2.2.3（PDF p38） |
| p6 | `fma` | `FMADD/FMSUB/...`、FP 乘；**兼矢量** VFMAU | 4 | 表 3.4（PDF p46–p48） |
| p7 | `fdiv` | `FDIV/FSQRT`；**兼矢量** VFDSU | 8–14 | 表 3.4（PDF p46–p48） |
| p8 | `lsu0` | 标量 load/store | ≥3 / 1 | §2.2.4（PDF p38）；表 3.1（PDF p42–p45） |
| p9 | `lsu1` | 标量 load/store（第二口）；向量 load/store 只走 p8 或 p9 之一（单发射） | 同上 | §2.2.4（PDF p38）「标量双发射、向量单发射」 |

- 矢量运算复用 `falu/fma/fdiv` 三口的理由：手册明确「矢量执行单元在浮点单元的基础上扩展而成」（§2.2.3 PDF p38），且 §1.2.3（PDF p29）只承诺「两条矢量运算流水线」→ 每条向量 uop 拆 2 拍占同一口 2 个周期（推导 + 假设 MAS-A-ID-04）。
- 端口 → 队列的映射见 §5.2；`iu/fpu/vu/lsu` 的对外端口契约见 §7.4。
- **发射占用（矢量 2 拍）**：`uop_flags.is_vec=1` 的 uop 在**任一所选端口**上连续占 2 个发射拍（§7.4 两拍打包），因此 ① 该端口 2 拍内不得插入其它 uop（`rdy` 全程顶住，或仅在两拍都 ready 时才 `vld`）；② 矢量 load/store 走 `lsu0`/`lsu1`（不进 `iq_vec`），同样占所选端口 2 拍、单发射（§2.2.4）；③ 矢量运算走 `falu/fma/fdiv` 且另占 `iq_vec` 子队列，2 拍占用使矢量峰值吞吐减半（W0 可接受，`G-ID-8` 记录）。标量 uop 恒 1 拍。

### 5.2 发射队列

| 队列 | 服务端口 | 深度（W0） | 假设 |
|---|---|---|---|
| `iq_int` | p0, p1 | 32 | MAS-A-ID-05（旧登记 A-02 的「每类 32」沿用，按 10 端口细分） |
| `iq_mul` | p2 | 12 | 同上 |
| `iq_div` | p3 | 8 | 同上 |
| `iq_bru` | p4 | 16 | 同上 |
| `iq_falu` | p5 | 12 | 同上 |
| `iq_fma` | p6 | 12 | 同上 |
| `iq_fdiv` | p7 | 8 | 同上 |
| `iq_lsu` | p8, p9 | 24 | 同上 |
| `iq_vec` | p5–p7（矢量 uop 专用子队列） | 16 | MAS-A-ID-03 |

- 入队：RN 每拍最多 4 个 uop，按类别压入；队列满则 RN 停（`rob` 未满时也停）。
- 唤醒：写回广播（ptag）CAM 命中即置 ready；发射选择「最老且 ready」，每口 1 条/拍。
- 访存：`iq_lsu` 与 LSU 的访存队列（SQ/LQ）之间用 `uop_sq_idx` 关联；`idu_lsu_sq_full_i` 反压 RN。
- 无投机越界：load/store 只在 ROB 有空间时分配，避免队列与 ROB 死锁（假设 MAS-A-ID-06）。

### 5.3 ROB 与按序退休

| 项 | W0 值 | 依据 |
|---|---|---|
| ROB 深度 | 128 项 | **假设 MAS-A-ID-07**（沿用旧登记 A-01；手册 §2.2.5 只写「重排序缓冲器」PDF p38） |
| 分配 | ≤4/拍（随 RN） | 推导 |
| 完成 | 乱序（写回即完成） | §2.2.5（PDF p38）「乱序回收」 |
| 退休 | 按序，3 条/拍；`MHINT.SRE=1` → 1 条/拍 | §2.2.5（PDF p38–p39）；§19.4.1.6（PDF p402） |
| 退休动作 | 释放 ptag（写 Free List）、提交 CSR 写/访存可见/BPU 更新、写 trace；FP `fflags` 在此按位 OR 合并后经 `idu_csr_fflags_vld_o`/`idu_csr_fflags_o` 提交（§7.5） | §2.2.5（PDF p38）；`iss_contract.md` §4 trace 字段 |
| 例外 | 组内任一 uop 带异常 → 该组为「异常组」，只退休到它之前 | §5.1（PDF p71）指令边界 |
| 冲刷 | 退休侧或 BRU 误预测触发的冲刷见 §8.4 | §2.2.3（PDF p38） |

### 5.4 精确异常入口衔接

| 步骤 | 动作 | 依据 |
|---|---|---|
| 1 | 执行级发现异常 → 在 uop/ROB 项打 `exc` 标记（`cause/tval`），**不立即跳转** | §5.1（PDF p71） |
| 2 | ROB 头为异常组时停止退休，先排空更老 store（`idu_lsu_drain_o` → `lsu_idu_idle_i`）与更老 CSR 写 | §5.1（PDF p71）；表 3.1（PDF p42–p45）阻塞类进入条件 |
| 3 | 送 `idu_csr_trap_vld_o` + `cause/tval/epc`（`epc` = 异常指令 PC，16 位对齐） | 表 5.2（PDF p73）；§19.1.3.2（PDF p372） |
| 4 | CSR 返回 `csr_idu_redirect_vld_i` + `redirect_pc`（`mtvec`/`stvec`，向量模式已由 CSR 算好） | §19.1.2.6（PDF p371）；§5.3.2（PDF p74） |
| 5 | 前端冲刷（§8.4），取指从 `redirect_pc` 开始；`mcause/mepc/mtval` 已由 CSR 落库 | §5.2.1（PDF p73） |
| 6 | `mret/sret` 同路径：退休确认后送 `idu_csr_mret_o/sret_o`，CSR 回 `xret_pc`，前端冲刷 | §5.2.2（PDF p73）；§5.3.3（PDF p75） |
| 7 | 中断：CSR 送 `intr_vld/code` → 在**当前退休点**打断，`mepc` = 下一条指令 PC | §5.3.2（PDF p74） |
| 8 | 总线在退休后返回 Error → 非精确异常，按手册声明「`mepc` 指向后续指令」，前端只保证不死锁 | §5.2.3（PDF p74） |

- 取指侧异常（cause 1/12）随取指组携带，在 D2 转成 uop 异常并在该指令退休时统一上报 → 与数据侧同一入口（§5.1 PDF p71）。
- 数据侧异常由 LSU 随写回送 `lsu_idu_wb_exc_i` + `lsu_idu_wb_cause_i` + `lsu_idu_wb_tval_i`（D-15），ROB 项记录后按上表第 3 步入 CSR；`mtval` 取值按表 5.2（PDF p73），cause 5/7 填访问 VA。
- 冲刷时 `idu_lsu_flush_vld_o` + `idu_lsu_flush_tag_o`（D-16）让 LSU 丢弃比该 tag 更年轻的 LQ/SQ 项，防止被冲刷的 store 在 LSU 内残活或年轻 load 前递错误数据；已提交（更老）项不受影响。

### 5.4.1 M3 接线回填（2026-11-13）：MEM 例外 × 取指异常互锁

W0 的 5 级单发射实现（`rtl/core/openpif_core.sv`）把上表压成一条组合优先级链，五个状态变量
互相咬合，任何一处改动都要同时看这五个：

| 信号 | 语义 | 互锁关系 |
|---|---|---|
| `mem_exc_take` | MEM（最老）级访存例外当拍提交（`mem_valid_q && lsu_done && lsu_exc`） | 优先级最高：`trap_cause/trap_pc/trap_tval` 选它，且**抑制** EX 提交（`ex_take_trap`/`ex_advance`）与 WB 写回 |
| `ex_take_trap` | EX 级例外（含**取指异常伪指令** `ex_fault_q`）提交 | 要求 `drain_ok = !mem_valid_q && !wb_valid_q`：MEM/WB 未排空时原地等（`ex_wait`），绝不越过 MEM |
| `ex_advance` | EX → MEM 前进 | 被 `ex_hold`（含 `ex_wait`/`mem_busy`）与 `ex_take_trap`/`mem_exc_take` 双重抑制 |
| `front_flush` / `flush_younger` | 冲刷 EX（及更年轻）/ 只冲刷 ID-F | `front_flush = ex_take_trap \| ex_redirect \| mem_exc_take`；中断只冲刷 ID/F |
| `if_busy_q` / `flush_q` | 取指在飞 / 重定向后该响应应被丢弃 | `if_busy_q` 只由 `if_rsp_fire`/`if_flt_fire` 清除；冲刷当拍若已有在飞请求则置 `flush_q`，响应到达时丢弃并同时清 `if_busy_q`（**不得**在冲刷时直接清 `if_busy_q`，否则丢失在飞响应 → 永久等待） |

**复核过的「挂死」报告（结案：不是 core 缺陷）。** `verification/testcases/directed/m3_cov/README.md` §4 第 3 条
记录「同一 VA 先 store 页错误（cause 15）、再取指页错误（cause 12）后不再退休，换一个未映射 VA 就正常」。
逐层复现的结果：

1. 在**当时的 RTL**（`rtl/core`/`rtl/mmu` 的最后改动均早于该记录；`rtl/cache/openpif_l1d.sv` 尚未修
   §5.9 缺陷 6）上跑该程序：C9（store PF）/C10（fetch PF）**都完成了**——`w15` 已写出，
   `s9` 记到了 cause 12；挂死点在**其后的 Device 段页表测试**（`DEVSEG`），即 `perr_pend`
   驻留错误的触发点。
2. 把 C10 改回与 C9 同一个 VA（即报告里的"坏"配置）在当时的 RTL 上同样 PASS；当前 RTL 亦然。
   → 「同一 VA」与现象**无因果关系**，是同一程序里的两处独立现象被归到了一起。
3. 修掉 §5.9 缺陷 6 后，两者都不再复现；`verification/testcases/directed/m3_fault` 把两者都固化成回归：
   T1/T2（同 VA 的 store PF→fetch PF，cause 15/12 与 `stval` 必须对）、T4（两笔 Device 段页表
   走查都必须回 access fault 5，且之后正常翻译仍成功——旧 RTL 在第二笔就 `FAILCODE=5`）。

**更严格的互锁形态也已覆盖**（`m3_fault` T5）：把一条 `sd` 放在「代码页别名」的最后一个字
（VA `0x4000_2FFC` → PA `0x8000_0FFC`），它的下一次取指落在未映射的 VA `0x4000_3000`
→ store 页错误在 MEM 提交的同一窗口里，年轻取指异常的伪指令已经在 ID/EX 在飞。判据：
MEM 例外必须赢（先报 cause 15、`sepc`=stub 地址），handler 跳 +4 后重新取 `0x4000_3000`
再报 cause 12，两次 trap 的 cause/`stval` 全对且之后继续退休（signature w12..w15）。
这说明 `mem_exc_take` / `ex_fault` / `flush_younger` / `if_busy_q` 的互锁**没有**永久挂起。


## 6 接口总览

| 分组 | 对端 | 方向 | 通道数 | 说明 |
|---|---|---|---|---|
| 取指总线 | `openpif_l1i`（M1：memory 适配） | IFU 出/入 | 请求 + 响应 + miss + cacheop | §7.1 |
| 地址翻译 | `openpif_mmu`（I-uTLB） | IFU 出/入 | 1 请求 + 1 响应 | §7.2 |
| 译码输入 | `openpif_ifu` → `openpif_idu` | 内部 | 1 取指组/拍 | §7.3 |
| 发射 | `openpif_idu` → `iu/fpu/vu/lsu` | 出 | 10 端口 × (vld/rdy/uop) | §7.4 |
| 写回 | `iu/fpu/vu/lsu` → `openpif_idu` | 入 | INT 3 组 + FPU/VU/LSU 各 1 条/拍 | §7.4 |
| CSR / trap | `openpif_csr` | 双向 | 读写 + trap + 中断 + cfg | §7.5 |
| 前端冲刷 | IDU → IFU | 内部 | 1 | §7.6 |
| BPU 更新 | IDU(退休) → IFU(BPU) | 内部 | 1 条/拍 | §7.6 |
| 访存流控 | `openpif_lsu` | 双向 | 队列满/排空/fence | §7.4 |
| 调试 | debug / `ITR` | 入 | 1 指令 | §7.7 |

全部信号均在单时钟域 `clk`；复位 `rst_n` 异步置位、同步释放（`architecture.md` §4）。

## 7 接口表

> 约定：「方向」= 相对 `openpif_ifu`/`openpif_idu`（`出` = 本 block 驱动）。「复位值」= `rst_n` 有效期间输出被驱动的值；输入记「取对端」。「时钟域」全部 `clk`（单域，`architecture.md` §4），L2 分频不进入前端。

### 7.1 取指总线（IFU ↔ L1I / M1 memory）

信号名与 `mas_memory.md` §4.5 对齐（L1I 侧命名）；「方向」列仍相对前端。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明/依据 |
|---|---|---|---|---|---|
| `l1i_req_vld` | 出 | 1 | clk | 0 | 取指请求（16B/拍）；A-14 单拍 valid/ready |
| `l1i_req_va` | 出 | 64 | clk | 0 | 虚拟地址（VIPT 索引；`[3:0]` 选 16B 节拍） |
| `l1i_req_pa` | 出 | 40 | clk | 0 | I-uTLB 翻译结果（tag 比较） |
| `l1i_req_way_pred` | 出 | 2 | clk | 0 | `{有效, way}`；无效时双路读（§7.2.2，PDF p88–p89） |
| `l1i_req_rdy` | 入 | 1 | clk | 取对端 | L1I 可接收（冰封时拉低） |
| `l1i_resp_vld` | 入 | 1 | clk | 取对端 | 数据节拍有效（hold-until-accept，见下） |
| `l1i_resp_rdy_o` | 出 | 1 | clk | 0 | 前端可接收本拍数据（BM-2 新增；`resp_vld & resp_rdy` 为节拍握手） |
| `l1i_resp_data` | 入 | 128 | clk | 取对端 | 16B 指令数据（§7.2.1，PDF p88） |
| `l1i_resp_hit` | 入 | 1 | clk | 取对端 | 命中标志（0 = 缺失） |
| `l1i_resp_way` | 入 | 1 | clk | 取对端 | 命中路（0/1），用于路预测修复 |
| `l1i_resp_parity_err` | 入 | 1 | clk | 取对端 | tag/data parity 错 → 行无效并重取（§7.7.1，PDF p98） |
| `l1i_miss_vld` | 入 | 1 | clk | 取对端 | 行缺失请求（IFU 据此停顿该组） |
| `l1i_miss_line` | 入 | 40 | clk | 取对端 | 缺失行物理地址 |
| `l1i_cacheop_vld` | 出 | 1 | clk | 0 | `fence.i` / `ICACHE.IALL/IALLS/IPA` 的 I-cache 操作 |
| `l1i_cacheop_op` | 出 | 3 | clk | 0 | 0=IALL、1=IALLS、2=IPA、3=IVA、4=fence.i 单行 |
| `l1i_cacheop_va` | 出 | 64 | clk | 0 | 操作地址（IPA/IVA 用） |
| `l1i_cacheop_done` | 入 | 1 | clk | 取对端 | 操作完成（放行取指） |

- **响应通道采用 hold-until-accept（BM-2 冻结）**：`l1i_resp_vld=1` 表示有节拍待接收，`l1i_resp_rdy_o=1` 表示前端当拍接收；握手成功的判据恒为 `l1i_resp_vld & l1i_resp_rdy_o`（单拍 valid/ready，A-14）。
  - **L1I 侧 MUST**：`resp_vld` 一旦有效，在前端 `resp_rdy=0` 期间**不得撤销** `resp_vld`、不得改变 `resp_data/hit/way/parity_err`，也不得把同一节拍重发为下一拍；只有在握手被接收后才允许推进到下一节拍或撤销 `resp_vld`。
  - **IFU 侧 MUST**：`resp_rdy` 只在 `ALIGN`/入队缓冲无空位时拉低，且不得因为 `resp_rdy=0` 而丢弃已成功握手的节拍；`resp_rdy` 连续为低 MUST ≤ 8 拍（= 指令队列 8 组的排空上界，§2.3 假设 MAS-A-FE-01），保证 L1I 侧无饥饿。
  - 行回填的节拍序号隐含（一次 64B 行回填 = 连续 4 拍 × 16B，地址由低到高、同一行内），因此**不需要 `resp_last`**；IFU 只在节拍边界拉低 `resp_rdy`，行到第 4 拍后 L1I 撤销 `resp_vld`。
  - 缺失（`l1i_miss_vld`）与响应可在同一行上并发，互不阻塞；`resp_parity_err=1` 的节拍仍须完成握手（前端据 `hit=0`/parity 丢弃该行并重取，§2.6）。
- `l1i_cacheop_*` 的 `done` 由本文件要求新增，`mas_memory.md` §4.5 尚未列（§14.1 第 4 条）；`l1i_cfg_ie/iwpe/ipld`、`l1i_err_*`、`l1i_pmu_*` 由 CSR/L1I 内部使用，不属前端端口。
- 预取不经前端端口：`MHINT.IPLD` 与预取缓冲都在 L1I 内（`mas_memory.md` §4.5；§7.5.1 PDF p95）。
- M1 变体：同一组接口；`openpif_l1i` 以 `ICACHE_EN=0` 直通模式工作（单 outstanding、变长延迟、按 16B/拍返回），行为要求见 §9.2；`l1i_cacheop_*` 恒 0（无 cache 可失效）。

### 7.2 I-uTLB（IFU ↔ MMU）

信号名与 `mas_memory.md` §3.2 对齐（MMU 侧命名）。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明/依据 |
|---|---|---|---|---|---|
| `itlb_req_vld` | 出 | 1 | clk | 0 | I 侧翻译请求 |
| `itlb_req_va` | 出 | 64 | clk | 0 | 虚拟地址（16 位对齐） |
| `itlb_req_rdy` | 入 | 1 | clk | 取对端 | MMU 可接收（§14.1 第 4 条：要求新增） |
| `itlb_req_asid` | 出 | 16 | clk | 0 | 当前 ASID = `satp.ASID`（BM-3 新增；`satp.Mode=0`（Bare）时驱动 0） |
| `itlb_req_priv` | 出 | 2 | clk | 3 | 取指特权级：0=U、1=S、3=M、2 保留（BM-3 新增；`mstatus.MPRV` **不**作用于取指） |
| `itlb_resp_vld` | 入 | 1 | clk | 取对端 | 翻译结果有效 |
| `itlb_resp_pa` | 入 | 40 | clk | 取对端 | 物理地址（PA40，表 1.1 PDF p30） |
| `itlb_resp_exc` | 入 | 1 | clk | 取对端 | 页错误/访问错误 |
| `itlb_resp_cause` | 入 | 5 | clk | 取对端 | 1=取指访问错误、12=取指页面错误（表 5.1，PDF p72；§14.1 第 4 条：要求新增） |
| `itlb_resp_pbmt` | 入 | 2 | clk | 取对端 | 页属性（表 6.4，PDF p81；要求新增） |
| `itlb_resp_perm` | 入 | 3 | clk | 取对端 | `{X,R,W}`，取指只校验 X（要求新增） |
| `mmu_tlb_flush_done` | 入 | 1 | clk | 取对端 | `sfence.vma`/`sinval.vma` 失效完成（顺序点） |
| `ifu_itlb_idle` | 出 | 1 | clk | 1 | 前端无在飞翻译（供 `sfence.vma` 完成判定） |

- 命中当拍得 PA（§6.2.2 PDF p79）；jTLB 命中最快 3 拍，期间 F2 冻结；页表走查由 MMU 负责。
- `itlb_req_asid`/`itlb_req_priv` 的**消费方语义**（BM-3，消费方 = `openpif_mmu` 的 I-uTLB 查表路径）：
  - `asid`：作为 uTLB/jTLB 表项 tag 的一部分参与比较（命中判据 = `{VA 掩码后 VPN, asid}`）；`satp.ASID` 写、`sinval.vma` 的 asid 精确/全匹配失效都只由 MMU 执行，前端只保证「`satp` 写生效后发出的第一个 `itlb_req_*` 已带新 ASID」（前端不缓存 ASID，直连 CSR 输出）。
  - `priv`：用于 ① PTE 的 U 位与特权匹配判定（U 页在 S 模式取指、非 U 页在 U 模式取指 → page fault 12）；② 最终 PMP 取指 `X` 权限检查（含 Smepmp 的 M 模式锁定项与 `mseccfg` 门控考虑）。这两项判定按 `mas_memory.md` §3.4 第 5/6/8 项执行，**前端不复制权限逻辑**，只提供 `priv`；`SUM`/`MXR` 属 load/store 语义，前端不送、不由 I-uTLB 使用。
  - 时序：`asid`/`priv` 与 `itlb_req_va`/`itlb_req_vld` **同拍**有效，并在 `itlb_req_vld & itlb_req_rdy` 握手拍被 MMU 采样；同一 VA 的翻译请求在 `priv`/`asid` 变化后必须重新发起（前端在 `satp` 写或特权级变化的冲刷后强制重新翻译，§8.1 `FLUSH→F1`）。
- **特权级/ASID 单一来源（同源声明，D-14 口径；CSR 面名称按 2026-11-12 冻结）**：`itlb_req_asid`/`itlb_req_priv` 与 D 侧的 `lsu_satp_asid[15:0]`、`lsu_priv_eff[1:0]`、`csr_mmu_mprv`/`csr_mmu_sum`/`csr_mmu_mxr` **同源于** CSR 块的同一组状态，由 CSR 单向广播，各消费方（IFU/MMU/LSU）只读、**MUST NOT** 各自打拍保存副本后独立演进：
  - `itlb_req_asid` ≡ `lsu_satp_asid`（同一 `satp.ASID` 寄存器；`satp.Mode=0` 时两者同为 0）；
  - `itlb_req_priv` = **当前特权级**（未施加 MPRV），源为 §7.5 `idu_csr_priv_o`（U=0/S=1/M=3）。取指恒按当前特权级做 PTE.U 匹配与 PMP 取指检查，**不使用** `lsu_priv_eff`（= `csr_mmu_priv_eff`，其为 MPRV 施加后的 D 侧有效特权级）；仅在 `csr_mmu_mprv=0` 时两者相等；
  - `csr_mmu_mprv`/`csr_mmu_sum`/`csr_mmu_mxr` 是 `mstatus` 的 CSR 单点输出，只作用于 load/store 通路，前端**不消费**（取指无 MPRV/SUM/MXR 语义），也不出现在 §7.2 端口表。
  - `csr_mmu_priv` 是 `idu_csr_priv_o` 在 CSR 侧的寄存副本（**产生方唯一 = IDU**），供 PTW 使用，取值与 `itlb_req_priv` 相同；`csr_mmu_priv_eff`（= `dtlb_req_priv`/`lsu_priv_eff`）是 MPRV 单点施加的结果。trap/xret 改特权级时 `csr_mmu_priv_eff` 比 `idu_csr_priv_o` 晚 1 拍，但同拍已冲刷 younger 访存，不会用旧 priv 做数据翻译；取指侧同理——特权级变化由 §7.6 冲刷 + §7.2「同 VA 强制重翻」保证，不存在用旧 `priv` 命中 I-uTLB 的窗口。
- `sfence.vma`/`satp` 写后的失效由 MMU 内部完成，前端只丢弃在飞翻译并在 `mmu_tlb_flush_done` 后恢复取指（§3.7 语义见 `mas_memory.md`）。
- 复位后 uTLB 硬件无效化，软件无需初始化（§6.2.2 PDF p79）。

### 7.3 IFU → IDU（取指组）

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明/依据 |
|---|---|---|---|---|---|
| `ifu_idu_grp_vld_o` | 出 | 1 | clk | 0 | 组有效 |
| `ifu_idu_grp_rdy_i` | 入 | 1 | clk | 取对端 | IDU 可接收（组缓冲有空位） |
| `ifu_idu_grp_pc_o` | 出 | 64 | clk | 0 | 组首指令 PC（16 位对齐） |
| `ifu_idu_grp_insn_o` | 出 | 256 | clk | 0 | 8 × 32 bit 槽位；压缩指令占低 16 位 |
| `ifu_idu_grp_len_o` | 出 | 8 | clk | 0 | 每槽长度：0=16 bit、1=32 bit |
| `ifu_idu_grp_num_o` | 出 | 4 | clk | 0 | 有效槽数（1–8），1–8 编码（8=`1000`） |
| `ifu_idu_grp_exc_vld_o` | 出 | 1 | clk | 0 | 组内含取指异常（该组只含 1 条无效指令） |
| `ifu_idu_grp_exc_cause_o` | 出 | 5 | clk | 0 | 1 / 12 |
| `ifu_idu_grp_exc_tval_o` | 出 | 64 | clk | 0 | 触发异常的 VA（表 5.2，PDF p73） |
| `ifu_idu_grp_pred_taken_o` | 出 | 1 | clk | 0 | 组内预测跳转 |
| `ifu_idu_grp_pred_target_o` | 出 | 64 | clk | 0 | 预测目标 |
| `ifu_idu_grp_bht_hit_o` | 出 | 1 | clk | 0 | BHT 命中（方向有依据） |
| `ifu_idu_grp_btb_hit_o` | 出 | 1 | clk | 0 | BTB 命中 |
| `ifu_idu_grp_btb_idx_o` | 出 | 10 | clk | 0 | BTB set 索引（支持 2048 项的 10 bit） |
| `ifu_idu_grp_ras_hit_o` | 出 | 1 | clk | 0 | RAS 提供目标 |
| `ifu_idu_grp_ibp_hit_o` | 出 | 1 | clk | 0 | IBP 提供目标 |
| `ifu_idu_grp_l0_hit_o` | 出 | 1 | clk | 0 | L0BTB 提供目标 |
| `ifu_idu_grp_loop_hit_o` | 出 | 1 | clk | 0 | 循环缓存命中 |
| `ifu_idu_grp_ghr_o` | 出 | 16 | clk | 0 | 该分支处的全局历史快照 |
| `ifu_idu_grp_wpred_ok_o` | 出 | 1 | clk | 0 | 本次路预测是否命中（诊断/PMU） |

### 7.4 发射端口与写回（IDU ↔ IU/FPU/VU/LSU）

`uop` bundle（共 448 bit，含 7 bit 预留；**字段命名唯一集** = 前端短名 + `uop_` 前缀，D-11）：

| 字段 | 宽 | 说明 |
|---|---|---|
| `uop_pc` | 64 | 指令 PC |
| `uop_insn` | 32 | 规范 32 位编码（压缩已展开） |
| `uop_len` | 1 | 0=16 bit、1=32 bit |
| `uop_op` | 10 | uop 操作码（拆分后微操作） |
| `uop_rd_ptag` | 8 | 目的 ptag；0 = 不写回 |
| `uop_rs1_ptag` | 8 | 源 1 ptag |
| `uop_rs2_ptag` | 8 | 源 2 ptag |
| `uop_rs3_ptag` | 8 | 源 3 ptag（FMA/第三源） |
| `uop_src1` | 64 | 源 1 数据（RF 级读）；向量 uop 每拍给当前半的 64 bit（§7.4 两拍打包） |
| `uop_src2` | 64 | 源 2 数据；向量 uop 同上逐拍 64 bit |
| `uop_src3` | 64 | 第三源：与 `uop_src1/2` 同构，**逐拍 64 bit**；`.is_vec=1` 的 uop 占 2 拍，第 0/1 拍分别给 `vd`/`vs3` 的低/高 64 bit（两拍合起来即完整 128 bit，BM-6）；标量 uop 只占 1 拍，仅低 64 bit 有效 |
| `uop_imm` | 64 | 立即数（已符号扩展/移位）；`is_vec=1` 的第 0/1 拍分别承载 `v0[63:0]`/`v0[127:64]`（`vm=1` 忽略） |
| `uop_rob_idx` | 7 | ROB 项号 |
| `uop_sq_idx` | 5 | LSU 访存队列槽号 |
| `uop_rm` | 3 | 浮点舍入模式 |
| `uop_tag` | 8 | 分支/异常恢复标签（与 `iu_idu_bru_redirect_tag_i`、`idu_lsu_flush_tag_o` 同域） |
| `uop_vcfg` | 17 | `{vsew[2:0], vlmul[2:0], vl[7:0], vta, vma, vm}` |
| `uop_flags` | 6 | `{is_vec, is_fp, is_cop, is_atomic, is_grp_last, serial}` |
| 预留 | 7 | 契约扩展位（M2 起不得改宽度） |

与两份对端文档的差异（字段名已统一，仅余下列语义差）：

| 差异项 | 说明 |
|---|---|
| `uop_src1..3` | 本文与 `mas_memory.md` 承载操作数数据；`mas_backend.md` §0.3 原写「后端自读 PRF」，已由 C-2 裁决为 PRF 在 IDU（§14.1） |
| `uop_src1..3_rdy`（对端有） | 本文以发射队列项的 ready 位表达，不占线上位宽 |
| `uop_rd_class`（对端有） | 本文由 `uop_op` 隐含 |
| `uop_insn` / `uop_len` / `uop_imm` | 对端未列，本文件新增 |
| `uop_vcfg`（17 bit） | 对端拆为 `uop_vl`（8）+ `uop_vtype` |

- **命名唯一集（D-11）**：在线 bundle 的字段名只有一套 —— 上表的 `uop_<短名>`（如 `uop_rd_ptag`、`uop_rob_idx`、`uop_src3`）。文档中**不得**再出现 `idu_*_uop_*` 内层别名、`uop_rd_tag`/`uop_rd_arch` 一类同义名或 `src3_hi` 拆名；块前缀（`idu_`/`lsu_`/`iu_`）只出现在**通道名**（`idu_lsu0_uop_o`、`lsu_idu_wb0_data_i`），不进入字段名。`mas_backend.md` §0.3 与 `mas_memory.md` §2.3 一律引用同一套字段名。
- **向量 uop 两拍打包（BM-6，与 `mas_backend.md` D-MAS-BE-12 同名同宽，已冻结）**：`uop_flags.is_vec=1` 的 uop 在同一端口上连续占 **2 拍**（发射带宽 2 周期，§5.1），两拍字段同位：
  - 第 0 拍：`uop_src1/uop_src2/uop_src3` = `vs1/vs2/vs3`（或 `vd`）的 **低 64 bit**，`uop_imm[63:0]` = `v0[63:0]`；
  - 第 1 拍：同名字段 = **高 64 bit**，`uop_imm[63:0]` = `v0[127:64]`；
  - `uop_vcfg.vm=1`（无掩码）时第 1 拍的 `uop_imm` 忽略；两拍的 `uop_rob_idx`/`uop_tag`/`uop_pc` 相同，接收方据此把两拍归并为同一条向量 uop（不需要额外 beat 位）。
  - 因此**向量操作数/`vd` 的 128 bit 由两拍完整承载**（BM-6 关闭点）：任何一拍单独看是 64 bit，两拍合起来无截断；`mas_memory.md` §2.3 的 `uop_src3` 仍为 64 bit/拍，位宽与本文一致。标量 uop 恒 1 拍，语义不变。
- 写回侧对齐：`lsu_idu_wb_data_i` 同步加宽到 128 bit（向量 load 128 bit、标量 load 低 64 bit + 高 64 bit 驱 0），与 `vu_idu_wb_data_i` 同宽；`mas_memory.md` §2.3/§4.6 的 64 bit 版本须按 §14.1 C-6 同步（不改字段名）。

每端口 3 条信号（`vld` 出 / `rdy` 入 / `uop` 出）；下表每行的三个位宽、方向与复位值按 `vld / rdy / uop` 同序对应。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `idu_alu0_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p0 整数 ALU0 |
| `idu_alu1_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p1 整数 ALU1 |
| `idu_mul_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p2 乘法 |
| `idu_div_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p3 除法 |
| `idu_bru_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p4 分支/跳转 |
| `idu_falu_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p5 FP ALU（兼矢量） |
| `idu_fma_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p6 FP FMA（兼矢量） |
| `idu_fdiv_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p7 FP 除/开方（兼矢量） |
| `idu_lsu0_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p8 访存 0 |
| `idu_lsu1_vld_o` / `_rdy_i` / `_uop_o` | 出 / 入 / 出 | 1 / 1 / 448 | clk | 0 / 取对端 / 0 | p9 访存 1 |

写回通道（INT 3 组，同拍可同时写回；组号 `0=alu0`、`1=alu1`、`2=mul|div` 仲裁，每拍至多 1 组；3 组各自独立握手，IDU 按 ptag 广播唤醒）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `iu_idu_wb{0,1,2}_vld_i` | 入 | 1 | clk | 取对端 | INT 写回有效（3 组各 1 bit；`_vld` 统一拼写） |
| `iu_idu_wb{0,1,2}_ptag_i` | 入 | 8 | clk | 取对端 | 目的 ptag |
| `iu_idu_wb{0,1,2}_data_i` | 入 | 64 | clk | 取对端 | 数据 |
| `iu_idu_wb{0,1,2}_rob_i` | 入 | 7 | clk | 取对端 | ROB 项号（标记完成） |
| `iu_idu_wb{0,1,2}_exc_i` | 入 | 1 | clk | 取对端 | 执行期异常标记 |
| `iu_idu_wb{0,1,2}_cause_i` | 入 | 5 | clk | 取对端 | 异常 cause（表 5.1，PDF p72），`_exc_i=1` 时有效；与 `lsu_idu_wb_cause_i`、`fpu_idu_wb_cause_i`、`ifu_idu_grp_exc_cause_o` 同名同宽（5 bit，"cause 宽度 4 vs 5" 关闭） |
| `iu_idu_wb{0,1,2}_tval_i` | 入 | 64 | clk | 取对端 | 异常 `mtval`（表 5.2，PDF p73），`_exc_i=1` 时有效 |
| `fpu_idu_wb_vld_i` | 入 | 1 | clk | 取对端 | FP 写回有效 |
| `fpu_idu_wb_ptag_i` | 入 | 8 | clk | 取对端 | 目的 ptag |
| `fpu_idu_wb_data_i` | 入 | 64 | clk | 取对端 | 数据（NaN 装箱） |
| `fpu_idu_wb_rob_i` | 入 | 7 | clk | 取对端 | ROB 项号 |
| `fpu_idu_wb_fflags_i` | 入 | 5 | clk | 取对端 | `NV/DZ/OF/UF/NX` |
| `fpu_idu_wb_exc_i` | 入 | 1 | clk | 取对端 | 异常标记 |
| `fpu_idu_wb_cause_i` | 入 | 5 | clk | 取对端 | 异常 cause（表 5.1，PDF p72），随 `_exc_i` 同拍有效 |
| `fpu_idu_wb_tval_i` | 入 | 64 | clk | 取对端 | 异常 `mtval`（表 5.2，PDF p73），随 `_exc_i` 同拍有效 |
| `vu_idu_wb_vld_i` | 入 | 1 | clk | 取对端 | 向量写回有效 |
| `vu_idu_wb_ptag_i` | 入 | 8 | clk | 取对端 | 目的 ptag |
| `vu_idu_wb_data_i` | 入 | 128 | clk | 取对端 | 向量数据（VLEN=128） |
| `vu_idu_wb_rob_i` | 入 | 7 | clk | 取对端 | ROB 项号 |
| `vu_idu_wb_vstart_i` | 入 | 8 | clk | 取对端 | 逐元素异常时的 `vstart` |
| `vu_idu_wb_exc_i` | 入 | 1 | clk | 取对端 | 异常标记 |
| `vu_idu_wb_cause_i` | 入 | 5 | clk | 取对端 | 异常 cause，随 `_exc_i` 同拍有效 |
| `vu_idu_wb_tval_i` | 入 | 64 | clk | 取对端 | 异常 `mtval`，随 `_exc_i` 同拍有效 |
| `lsu_idu_wb_vld_i` | 入 | 1 | clk | 取对端 | load 写回有效 |
| `lsu_idu_wb_ptag_i` | 入 | 8 | clk | 取对端 | 目的 ptag |
| `lsu_idu_wb_data_i` | 入 | 128 | clk | 取对端 | load 数据：向量/段式 load 128 bit（`vu`/`lsu` 两路同宽，BM-6）；标量 load 低 64 bit 有效、高 64 bit 驱 0 |
| `lsu_idu_wb_rob_i` | 入 | 7 | clk | 取对端 | ROB 项号 |
| `lsu_idu_wb_exc_i` | 入 | 1 | clk | 取对端 | 4/5/6/7/13/15 异常标记 |
| `lsu_idu_wb_cause_i` | 入 | 5 | clk | 取对端 | 异常 cause，随 `wb_exc` 同时有效；D-15 |
| `lsu_idu_wb_tval_i` | 入 | 64 | clk | 取对端 | 异常 `mtval`（触发访问的 VA，表 5.2 PDF p73）；D-15 |
| `lsu_idu_wb_vstart_vld_i` | 入 | 1 | clk | 取对端 | 逐元素访存异常时 `vstart` 有效（向量 load/store 由 LSU 上报，D-MAS-BE-12） |
| `lsu_idu_wb_vstart_i` | 入 | 8 | clk | 取对端 | 异常元素序号 `vstart`；与 `vu_idu_wb_vstart_i` 同域 |
| `lsu_idu_store_done_i` | 入 | 1 | clk | 取对端 | store 已可退休（写缓冲已接收） |

完成广播（`done_bcast`，仅唤醒/释放记分牌，不携带数据；多周期单元单飞，每拍至多 1 个 ptag，与对应 `wb_*` 同拍或早 1 拍）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `iu_idu_done_bcast_vld_i` / `iu_idu_done_bcast_ptag_i` | 入 / 入 | 1 / 8 | clk | 取对端 / 取对端 | DIV 完成广播，对应写回组 `iu_idu_wb2_*` |
| `fpu_idu_done_bcast_vld_i` / `fpu_idu_done_bcast_ptag_i` | 入 / 入 | 1 / 8 | clk | 取对端 / 取对端 | FDSU 完成广播 |
| `vu_idu_done_bcast_vld_i` / `vu_idu_done_bcast_ptag_i` | 入 / 入 | 1 / 8 | clk | 取对端 / 取对端 | VDIVU/VFDSU 完成广播 |

分支恢复（执行级）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `iu_idu_bru_redirect_vld_i` | 入 | 1 | clk | 取对端 | 分支/跳转结果与预测不符 |
| `iu_idu_bru_redirect_pc_i` | 入 | 64 | clk | 取对端 | 正确目标 |
| `iu_idu_bru_redirect_tag_i` | 入 | 8 | clk | 取对端 | 被恢复 uop 的 `uop_tag`（冲刷界） |
| `iu_idu_bru_mispred_i` | 入 | 1 | clk | 取对端 | 1=误预测（需冲刷），0=仅更新 |

访存流控：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `idu_lsu_sq_full_i` | 入 | 1 | clk | 取对端 | LSU 访存队列满 → 停 RN |
| `idu_lsu_store_commit_o` | 出 | 1 | clk | 0 | 退休时释放 store |
| `idu_lsu_fence_vld_o` | 出 | 1 | clk | 0 | `fence/fence.i/sfence` 退休确认 |
| `idu_lsu_fence_type_o` | 出 | 2 | clk | 0 | 0=`fence`、1=`fence.i`、2=`sfence.vma`、3=`sync.is` |
| `idu_lsu_flush_vld_o` | 出 | 1 | clk | 0 | 冲刷 LSU 中 younger 的 LQ/SQ 项（分支误预测、异常入口、xret、`fence.i`）；D-16 |
| `idu_lsu_flush_tag_o` | 出 | 8 | clk | 0 | 冲刷界：与 `uop_tag` 同域，凡比该 tag 更年轻的 LQ/SQ 项全部丢弃；D-16 |
| `lsu_idu_fence_done_i` | 入 | 1 | clk | 取对端 | 屏障完成 |
| `idu_lsu_drain_o` | 出 | 1 | clk | 0 | 异常/中断入口前排空 |
| `lsu_idu_idle_i` | 入 | 1 | clk | 取对端 | 无在途访存 |

### 7.5 CSR 与 trap

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明/依据 |
|---|---|---|---|---|---|
| `idu_csr_rreq_o` | 出 | 1 | clk | 0 | CSR 读请求（退休点） |
| `idu_csr_raddr_o` | 出 | 12 | clk | 0 | CSR 地址 |
| `csr_idu_rvld_i` | 入 | 1 | clk | 取对端 | 读数据有效 |
| `csr_idu_rdata_i` | 入 | 64 | clk | 取对端 | 读数据 |
| `csr_idu_rillegal_i` | 入 | 1 | clk | 取对端 | 读违规 → cause 2 |
| `idu_csr_wreq_o` | 出 | 1 | clk | 0 | CSR 写请求 |
| `idu_csr_waddr_o` | 出 | 12 | clk | 0 | CSR 地址 |
| `idu_csr_wdata_o` | 出 | 64 | clk | 0 | 写数据 |
| `csr_idu_wack_i` | 入 | 1 | clk | 取对端 | 写完成（1 拍脉冲） |
| `csr_idu_willegal_i` | 入 | 1 | clk | 取对端 | 写违规 → cause 2 |
| `idu_csr_priv_o` | 出 | 2 | clk | 3 | 当前特权级（U=0/S=1/M=3） |
| `idu_csr_mret_o` | 出 | 1 | clk | 0 | `mret` 退休确认 |
| `idu_csr_sret_o` | 出 | 1 | clk | 0 | `sret` 退休确认 |
| `csr_idu_xret_pc_i` | 入 | 64 | clk | 取对端 | xret 目标 PC（`mepc/sepc`） |
| `idu_csr_trap_vld_o` | 出 | 1 | clk | 0 | 异常入口请求 |
| `idu_csr_trap_cause_o` | 出 | 64 | clk | 0 | `mcause` 值（Interrupt 位已置好） |
| `idu_csr_trap_tval_o` | 出 | 64 | clk | 0 | `mtval`（表 5.2） |
| `idu_csr_trap_epc_o` | 出 | 64 | clk | 0 | 异常指令 PC（`[0]=0`） |
| `csr_idu_trap_ack_i` | 入 | 1 | clk | 取对端 | 入口 CSR 已更新 |
| `csr_idu_redirect_vld_i` | 入 | 1 | clk | 取对端 | 重定向 PC 有效（trap/xret） |
| `csr_idu_redirect_pc_i` | 入 | 64 | clk | 取对端 | 重定向 PC |
| `csr_idu_intr_vld_i` | 入 | 1 | clk | 取对端 | 中断待处理 |
| `csr_idu_intr_code_i` | 入 | 64 | clk | 取对端 | 中断 cause 编码 |
| `idu_csr_intr_ack_o` | 出 | 1 | clk | 0 | 中断已接受（下一条指令边界） |
| `idu_csr_fflags_vld_o` | 出 | 1 | clk | 0 | 退休点提交 `fflags` 有效（D-MAS-BE-14，BLK-06 冻结） |
| `idu_csr_fflags_o` | 出 | 5 | clk | 0 | `{NV,DZ,OF,UF,NX}`；每拍最多 3 条退休指令按位 OR 合并；`mstatus.FS=00` 或异常指令不计入 |
| `csr_idu_cfg_i` | 入 | 24 | clk | 取对端 | 功能开关 bundle（下表） |
| `csr_idu_mstatus_fs_i` | 入 | 2 | clk | 取对端 | `mstatus.FS`（00 时 FP 指令非法） |
| `csr_idu_mstatus_vs_i` | 入 | 2 | clk | 取对端 | `mstatus.VS`（00 时 V 指令非法） |
| `csr_idu_tvm_i` | 入 | 1 | clk | 取对端 | `mstatus.TVM` |
| `csr_idu_tw_i` | 入 | 1 | clk | 取对端 | `mstatus.TW` |
| `csr_idu_tsr_i` | 入 | 1 | clk | 取对端 | `mstatus.TSR` |

`csr_idu_cfg_i` 字段（bit 号由 CSR 块定义；手册位图未可读，§11 U-FE-11）：

| 字段 | 宽 | 来源 | 作用 |
|---|---|---|---|
| `mhcr_ie` | 1 | `MHCR.IE`（PDF p395–p396） | I-cache 开关 |
| `mhcr_bpe` | 1 | `MHCR.BPE`（PDF p396） | 预测跳转总开关 |
| `mhcr_btb` | 1 | `MHCR.BTB`（PDF p396） | BTB 开关 |
| `mhcr_ibpe` | 1 | `MHCR.IBPE`（PDF p396） | IBP 开关 |
| `mhcr_rs` | 1 | `MHCR.RS`（PDF p396） | RAS 开关 |
| `mhcr_l0btb` | 1 | `MHCR.L0BTB`（PDF p396） | L0BTB 开关 |
| `mhint_ipld` | 1 | `MHINT.IPLD`（PDF p401） | I-cache 预取 |
| `mhint_lpe` | 1 | `MHINT.LPE`（PDF p401） | 循环缓存 |
| `mhint_iwpe` | 1 | `MHINT.IWPE`（PDF p402） | 路预测 |
| `mhint_ecc` | 1 | `MHINT[19]`（PDF p402、§7.7.1 PDF p98） | L1 校验使能 |
| `mhint_sre` | 1 | `MHINT.SRE`（PDF p402） | 单退休模式 |
| `mcor_bht_inv` | 1 | `MCOR.BHT_INV`（PDF p397） | BHT 清空（写 1 启动、完成清 0） |
| `mcor_btb_inv` | 1 | `MCOR.BTB_INV`（PDF p397） | BTB 清空 |
| `mcor_ibp_inv` | 1 | `MCOR.IBP_INV`（PDF p397） | IBP 清空 |
| `mcor_l0btb_inv` | 1 | `MCOR.L0BTB_INV`（PDF p397） | L0BTB 清空 |
| `mxstatus_xuantieisaee` | 1 | `MXSTATUS.CUSTISAEE`（PDF p393，位号 UNKNOWN） | 厂商扩展门控 |
| `mxstatus_copinstee` | 1 | `MXSTATUS.COPINSTEE`（PDF p144，位号 UNKNOWN） | 协处理器门控 |
| 预留 | 7 | — | M2 起不得改宽度 |

### 7.6 前端冲刷与 BPU 更新

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `idu_ifu_flush_vld_o` | 出 | 1 | clk | 0 | 前端冲刷（分支误预测/异常/xret/fence.i） |
| `idu_ifu_flush_cause_o` | 出 | 3 | clk | 0 | 0=误预测、1=异常入口、2=xret、3=fence.i、4=icache 无效、5=调试、6/7 保留 |
| `idu_ifu_redirect_pc_o` | 出 | 64 | clk | 0 | 新取指 PC（16 位对齐） |
| `ifu_idu_flush_ack_o` | 出 | 1 | clk | 0 | 冲刷已生效（1 拍脉冲；此前 IDU 不得再接收新组） |
| `idu_bpu_upd_vld_o` | 出 | 1 | clk | 0 | BPU 更新（退休提交，1 条/拍） |
| `idu_bpu_upd_pc_o` | 出 | 64 | clk | 0 | 已退休分支 PC |
| `idu_bpu_upd_target_o` | 出 | 64 | clk | 0 | 实际目标 |
| `idu_bpu_upd_type_o` | 出 | 3 | clk | 0 | 0=条件不跳、1=条件跳、2=`jal`、3=`jalr`、4=return、5=`call` |
| `idu_bpu_upd_ghr_o` | 出 | 16 | clk | 0 | 该分支的历史快照（IBP 索引重建） |

### 7.7 调试与性能观测

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明/依据 |
|---|---|---|---|---|---|
| `itr_vld_i` | 入 | 1 | clk | 取对端 | ITR 注入指令有效（§13.4.1，PDF p151） |
| `itr_insn_i` | 入 | 32 | clk | 取对端 | 注入指令字，直接送 D2 执行（省取址） |
| `ifu_itr_ready_o` | 出 | 1 | clk | 1 | 前端可接收注入 |
| `ifu_pmu_icache_miss_o` | 出 | 1 | clk | 0 | I-cache miss 事件（1 拍/次） |
| `ifu_pmu_bpred_false_o` | 出 | 1 | clk | 0 | 分支误预测事件 |
| `idu_pmu_rob_full_o` | 出 | 1 | clk | 0 | ROB 满（吞吐瓶颈） |

### 7.8 时钟/复位/DFT

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `clk` | 入 | 1 | clk | — | 单时钟域（`architecture.md` §4） |
| `rst_n` | 入 | 1 | 异步置位/同步释放 | 0（有效） | 唯一复位源 |
| `dft_ram_hold_i` | 入 | 1 | clk | 取对端 | shift 时拉低 SRAM 片选（IM-R2S1 第十章，PDF p78） |
| `mem_cfg_in_i` | 入 | 13 | clk | 13'h0 | 存储 wrapper 配置透传（IM-R2S1 §4.12 表 4.13，PDF p49） |

## 8 状态机与时序

### 8.1 IFU 取指主状态机

```mermaid
stateDiagram-v2
    state "IDLE 复位等待" as IDLE
    state "F1 PC 生成" as F1
    state "F2 命中判定" as F2
    state "MISS 等回填" as MISS
    state "BUSY 等翻译" as BUSY
    state "ALIGN 对齐装配" as ALIGN
    state "QUEUE 入队" as QUEUE
    state "HOLD 队列满" as HOLD
    state "FLUSH 冲刷" as FLUSH
    [*] --> IDLE
    IDLE --> F1
    F1 --> F2
    F2 --> ALIGN
    F2 --> MISS
    F2 --> BUSY
    F2 --> F2 : rdy=0 保持
    BUSY --> F2
    MISS --> F2
    ALIGN --> QUEUE
    QUEUE --> F1
    QUEUE --> HOLD
    HOLD --> QUEUE
    F1 --> FLUSH
    F2 --> FLUSH
    ALIGN --> FLUSH
    MISS --> FLUSH
    BUSY --> FLUSH
    QUEUE --> FLUSH
    HOLD --> FLUSH
    FLUSH --> F1
```

| 状态 | 输出 | 退出条件 | 依据 |
|---|---|---|---|
| `IDLE` | 请求全 0 | 复位释放 + I-cache 无效化完成 | §7.6（PDF p96）复位自动 invalidate |
| `F1` | PC 更新、BPU 查 | 每拍 | §7.2.2–§7.2.8 |
| `F2` | IC 请求、uTLB 请求 | 命中或缺失；`itlb_req_rdy=0` 或 `l1i_req_rdy=0` 时**自环**（不重复发送、不推进 PC、不重复计 PMU 事件），直到请求被接收（BM-2/A-14） | §6.2.2（PDF p79）、§7.2.1（PDF p88） |
| `MISS` | 等 `l1i_resp_*` / `l1i_miss_*` 握手 | 回填完成（逐拍 `resp_vld & resp_rdy`）；收到冲刷 → `FLUSH` | 推导；§7.1 |
| `BUSY` | 冻结 | 翻译返回（jTLB ≤3 拍 / PTW）；收到冲刷 → `FLUSH`（丢弃在飞翻译） | §6.2.2（PDF p79） |
| `ALIGN` | 对齐/拼接 | 组就绪；收到冲刷 → `FLUSH`（清 carry） | §2.5 |
| `QUEUE`/`HOLD` | `ifu_idu_grp_*` | `grp_rdy`；收到冲刷 → `FLUSH`（清队列，§2.3） | §2.3 |
| `FLUSH` | `flush_ack` | 1 拍 → `F1`（取 `idu_ifu_redirect_pc_o`） | §8.4 |

- **冲刷边的优先级高于其它边**：任何状态下 `idu_ifu_flush_vld_o=1` 当拍即进 `FLUSH`（组合优先），`FLUSH` 清空在飞 IC 请求/uTLB 请求/carry/BPU 投机状态与指令队列，次拍回 `ifu_idu_flush_ack_o` 单拍脉冲后进 `F1`；`IDLE` 收到冲刷直接进 `F1`（复位后无需 ack 之外的动作）。

### 8.2 IDU 译码/重命名状态机

```mermaid
stateDiagram-v2
    state "DEC 预译码与全译码" as DEC
    state "DEC_STALL 串行等待" as DECSTALL
    state "RN 重命名" as RN
    state "RN_STALL 资源不足" as RNSTALL
    state "DISP 写发射队列" as DISP
    state "FLUSH 回滚" as FLUSH
    [*] --> DEC
    DEC --> RN
    DEC --> DECSTALL
    DECSTALL --> DEC
    RN --> DISP
    RN --> RNSTALL
    RNSTALL --> RN
    DISP --> DEC
    DEC --> FLUSH
    DECSTALL --> FLUSH
    RN --> FLUSH
    RNSTALL --> FLUSH
    DISP --> FLUSH
    FLUSH --> DEC
```

| 状态 | 关键动作 | 依据 |
|---|---|---|
| `DEC` | D1/D2；非法/门控/拆分 | §2.2.2（PDF p38）、§4.4 |
| `RN` | RAT 读改、Free List、move elimination、ROB 分配 | §1.2.2（PDF p29）、§2.2.2（PDF p38） |
| `DISP` | 写发射队列（带 `sq_idx`） | §5.2 |
| `*_STALL` | 全冻结，不丢已译码指令；收到冲刷（`iu_idu_bru_redirect_vld_i.mispred`、`csr_idu_redirect_vld_i`、`idu_ifu_flush_vld_o` 触发）→ `FLUSH`，已译码/未分配指令一律丢弃 | 推导 |
| `FLUSH` | 反向归还 ptag、回滚 RAT、清队列、回 `flush_ack`；`FLUSH→DEC` 时丢弃 `DEC_STALL`/`RN_STALL` 中残留的待处理指令（组已失效） | §5.3 |

### 8.3 ROB 退休状态机

```mermaid
stateDiagram-v2
    state "RUN 运行" as RUN
    state "RETIRE 退休提交" as RETIRE
    state "FLUSH 冲刷回滚" as RFLUSH
    state "TRAP_WAIT 排空" as TRAPWAIT
    state "TRAP_ENTRY 异常入口" as TRAPENTRY
    state "XRET 异常返回" as XRET
    state "HALT 调试停机" as HALT
    [*] --> RUN
    RUN --> RETIRE
    RETIRE --> RUN
    RUN --> RFLUSH
    RETIRE --> RFLUSH
    RFLUSH --> RUN
    RUN --> TRAPWAIT
    TRAPWAIT --> TRAPENTRY
    TRAPENTRY --> RUN
    RUN --> XRET
    XRET --> RUN
    RUN --> HALT
    HALT --> RUN
```

| 状态 | 条件 | 依据 |
|---|---|---|
| `RUN` | 正常退休 3 条/拍（`SRE=1` 时 1 条/拍） | §2.2.5（PDF p38–p39）、§19.4.1.6（PDF p402） |
| `RETIRE` | 组内全部 uop 完成 | 推导 |
| `FLUSH` | `RUN`/`RETIRE` 收到冲刷（`iu_idu_bru_redirect_vld_i` 且 `mispred=1`、或 `csr_idu_redirect_vld_i`、或 `idu_ifu_flush_vld_o`）：按 `uop_tag` 丢弃更年轻的 ROB 项、释放其 ptag 与 Free List、回滚 RAT、同时驱动 `idu_lsu_flush_vld_o`/`idu_lsu_flush_tag_o`（D-16）与 §7.6 前端冲刷，1 拍后回 `RUN` | §5.1（PDF p71）、§5.3、§8.4 |
| `TRAP_WAIT` | 有更老 store/CSR 在途 | §5.1（PDF p71）、表 3.1 阻塞语义（PDF p42–p45） |
| `TRAP_ENTRY` | 送 `idu_csr_trap_*`，等 ack + redirect | §5.2.1（PDF p73） |
| `XRET` | `mepc/sepc` 回填 | §5.2.2（PDF p73） |
| `HALT` | 异步/同步调试请求在退休边界生效 | §13.3（PDF p150） |

### 8.4 重定向时序

```mermaid
sequenceDiagram
    participant ifu as "openpif_ifu"
    participant idu as "openpif_idu"
    participant bru as "openpif_iu BJU"
    participant csr as "openpif_csr"
    participant mem as "LSU 与 MMU"

    note over ifu,bru: 场景 A 分支误预测，执行级单周期恢复
    ifu->>idu: 取指组 含 pred_taken / pred_target / ghr
    idu->>bru: 发射分支 uop，tag 为 T
    bru->>idu: bru_redirect_vld，tag 为 T，correct_pc
    idu->>idu: ROB 中 tag 之后的项全清，ptag 回滚，队列清空
    idu->>ifu: flush_vld，cause 为 0，redirect_pc
    ifu->>ifu: 清 carry 与在飞请求，1 拍后 ack
    ifu->>ifu: F1 取 redirect_pc，6 拍后首条指令译码

    note over ifu,csr: 场景 B 异常入口，退休点精确异常
    bru->>idu: 异常 uop 到 ROB，带 cause 与 tval
    idu->>mem: drain，等 store 与取指在途归零
    mem-->>idu: idle
    idu->>csr: trap_vld，cause / tval / epc
    csr-->>idu: trap_ack 与 redirect_pc
    idu->>ifu: flush_vld，cause 为 1，redirect_pc
    ifu-->>idu: flush_ack

    note over ifu,csr: 场景 C xret，阻塞类指令
    idu->>csr: mret_o，更老指令全部退休且访存应答
    csr-->>idu: xret_pc
    idu->>ifu: flush_vld，cause 为 2，redirect_pc
    ifu-->>idu: flush_ack
```

| 场景 | 识别点 | 冲刷范围 | 恢复延迟（推导） | 依据 |
|---|---|---|---|---|
| 分支误预测 | BRU E 级 | 该分支之后全部 uop + IFU 在飞 | 6 拍（F1 重取到 D2 完成） | §2.2.3（PDF p38）「单周期完成分支预测错误处理」 |
| 异常入口 | ROB 队头 | 全部在飞 + 队列 | 6 拍 + CSR 入口拍 | §5.1（PDF p71） |
| xret | ROB 队头 | 全部在飞 | 6 拍 + CSR 拍 | §5.2.2（PDF p73） |
| `fence.i`/`SYNC.IS` | ROB 队头 | 全部在飞 + I-cache 无效 + 循环缓存清 | 6 拍 + 无效化完成 | §3.1.1（PDF p42–p45）、§6.1.2（PDF p77） |
| `ICACHE.IALL/IPA` | ROB 队头 | I-cache 里对应行 + IFU 在飞 | 6 拍 + 无效化完成 | §3.2.4（PDF p54） |

- 冲刷界用 `uop_tag`（uop 携带）而非 PC，避免「同 PC 多 uop」误保留；8 bit 在翻转窗口内唯一，窗口长度 = ROB 深度（假设 MAS-A-ID-08）。
- `flush_ack` 之前 IDU MUST NOT 接收新取指组，防止残留组被重复消费。

## 9 M1 简化版（可 boot）与 M1→M2 兼容

### 9.1 M1 目标与取舍

M1 gate：单 hart、RV64I + Zicsr + Zifencei、直连 memory、boot 跑通（`tohost` PASS）（`wbs.md` W2 M1；`isa.md` gate `G-ISA-I`）。

| 项 | M1 | M2 | 依据/说明 |
|---|---|---|---|
| 发射宽度 | 1（顺序） | 10 端口 | `architecture.md` §2；§1.2.2（PDF p29） |
| 译码宽度 | 1 | 4 | 同上 |
| 重命名 | 无（直用架构寄存器，记分牌互锁） | 4 宽物理重命名 | 同上 |
| ROB | 8 项 FIFO（只为精确异常与多周期完成排序） | 128 项乱序 | **假设 MAS-A-ID-07** |
| BPU | 无（恒顺序/不跳预测），分支在 E 级解析后冲刷 | BHT+BTB+IBP+RAS+L0 | §7.2 |
| I-cache | 无（`ICACHE_EN=0` 直通；单 outstanding，变长延迟） | 32KB 2 路 | §7.2.1（PDF p88） |
| 循环缓存 / 路预测 / 预取 | 全关 | 开 | §7.2.2–§7.2.3、§7.5.1 |
| 取指宽度 | 4 B（1 条/拍） | 16 B（≤8 条） | §7.2.1（PDF p88） |
| MMU | 无（`pa = va`，不产生页错误） | I-uTLB + jTLB + PTW | §6.2.2（PDF p79） |
| 压缩指令 | ~~不支持（RV64I）~~ → **已实现 RV64C**（2026-11-13，见 §9.5） | 支持 16/32 混合 | §3.1.5（PDF p48–p50） |
| FPU/VU | 不例化 | M2（F）/M3（V） | `architecture.md` §2 |
| 流水级 | F1/F2/D/E/W（5 级） | 11 级（§1.2） | 推导 |
| CSR | M 模式最小集（`mstatus/mtvec/mepc/mcause/mtval/mhartid/misa/mie/mip/mcounteren`）由 `openpif_csr` 的 M1 子集提供 | 完整 CSR | `architecture.md` §2（CSR block M2 完整） |

### 9.2 M1 取指行为

- `l1i_*` 端口不变，M1 由 `openpif_l1i` 的直通模式承接，对端要求：单 outstanding；`l1i_req_rdy` 可在任意拍拉低；`l1i_resp_vld` 一旦有效须保持到 `l1i_resp_rdy_o` 握手（§7.1）；`l1i_resp_data` 按 16B 节拍整行返回，M1 用 `l1i_req_pa[3:2]` 选出其中的 32 位字；`l1i_resp_parity_err` 恒 0（无校验）。
- 取指地址按**指令长度**推进：32 位 +4、16 位 +2（RV64C，IALIGN=16；详见 §9.5）。分支在 E 级解析，`bru_redirect` 直接冲刷。
- 不做路预测（`l1i_req_way_pred=0`）、不预取（`l1i_cfg_ipld` 无关，无 cache）、不发无效化（`l1i_cacheop_vld=0`，I-cache 不存在）。

### 9.3 M1 译码/发射/退休

- 1 条/拍译码；无重命名：`uop` bundle 中 `uop_rd_ptag = rd`、`uop_rs*_ptag = rs*`（ptag 域低 5 位即架构号，M1 兼容编码），记分牌对 `rd` 置忙直到写回。
- 发射：只用 `idu_alu0_*` 一个端口；其余 9 组端口驱动 0（`vld=0`、`uop=0`），`rdy` 输入忽略。LSU 走 `idu_lsu0_*`（`lsu1` 恒 0），因此 M1 实际用 2 个端口（`alu0` + `lsu0`）。
- 退休：8 项 FIFO，1 条/拍；异常在队头上报，流程与 §5.4 相同（走同一 `idu_csr_trap_*` 接口）。
- 阻塞类（CSR/`fence.i`/`mret`）：M1 直接停发射直到完成（更简单的「全排空」实现，行为与 M2 一致）。

### 9.4 参数化与端口兼容

| 参数 | 含义 | M1 | W0/M2 |
|---|---|---|---|
| `ICACHE_EN` | I-cache/直通 | 0 | 1 |
| `BPU_EN` | BPU 总开关 | 0 | 1 |
| `FETCH_BYTES` | 每拍取指字节 | 4 | 16 |
| `FETCH_INSNS` | 每组最大指令数 | 1 | 8 |
| `IQ_DEPTH` | 指令暂存器组数 | 2 | 8 |
| `DECODE_W` | 译码宽度 | 1 | 4 |
| `RENAME_EN` | 物理重命名 | 0 | 1 |
| `ROB_DEPTH` | ROB 项数 | 8 | 128 |
| `PRF_INT/FP/VEC` | 物理寄存器数 | 32/32/0 | 96/64/64 |
| `ISSUE_PORTS` | 例化端口数 | 2（`alu0`,`lsu0`） | 10 |
| `BTB_ENTRIES` | 表项 | 0 | 1024（可 2048） |
| `BHT_BITS` | BHT 容量 | 0 | 64 Kb |
| `IBP_ENTRIES` | 表项 | 0 | 256 |
| `RAS_DEPTH` | 层数 | 0 | 12 |
| `LOOP_BUF_BYTES` | 循环缓存 | 0 | 32 |
| `VLEN` | 向量位宽 | 0 | 128 |

兼容规则（M1 → M2 MUST 成立）：

1. **端口表不变**：§7 全部信号在 M1 例化时存在（未用输出驱动 0、未用输入悬空/忽略），不得增删或改位宽（预留在 M2 也不得改）。
2. **uop bundle 宽度不变**（448 bit）：M1 使用其中 `uop_pc/uop_insn/uop_len/uop_op/uop_rd_ptag/uop_rs*_ptag/uop_src*/uop_imm/uop_rob_idx/uop_tag` 子集。
3. **握手协议不变**：全部单拍 `valid/ready`（A-14）；`l1i_resp_*` 在 M1 直通模式下同样遵守 §7.1 的 hold-until-accept（`resp_rdy=0` 期间不得撤销 `resp_vld`）。
4. **CSR 字段口径不变**：`csr_idu_cfg_i` 位定义在 M1 已固定，M1 把这些字段置为「功能关闭」值。
5. **验证取代**：M1 gate 只跑 `G-ISA-I` 子集 + boot；M2 起按 §10 全量。

### 9.5 RVC（RV64C）as-built（2026-11-13）

本核（单发射 5 级：F/ID/EX/MEM/WB）已实现 RV64C 全套 **37 条**（A-17b 起含
`C.FLD/C.FSD/C.FLDSP/C.FSDSP` 4 条 D 类压缩访存）。目标微架构（§2.5/§4.1 的 4 宽、16B/拍取指）与 as-built 的
差异按下表落地；口径登记于 `assumptions.md#A-135`～`#A-137`。

| 项 | as-built 实现 | 依据/取舍 |
|---|---|---|
| IALIGN | **16**（`pc[0]` 恒 0、`misa.C=1`） | §19.1.3.2（PDF p372）；`exceptions.md` §1.3 |
| PC 推进 | 响应被消费时按长度推进：`insn[1:0] != 2'b11` → +2，否则 +4 | §3.1.5（PDF p48–p50） |
| 取指数据面 | `openpif_core_ifu_l1i.o_rsp_data` 从 8 B 改为 **16 B 整块**（L1I 的天然块粒度，`va[5:4]` 选块）；core 按 `pc[3:0]` 切 2 字节对齐窗口 | 8 B 选择会丢掉跨 8B 边界的两个半字（RVC 的 32 位指令可从块内偏移 6 起） |
| 跨块（偏移 14 的 32 位指令） | 保存低半字 `if_lo16_q` + 置 `if_straddle_q`，对**下一块**再取一次（走同一 ITLB+L1I，约 4–8 拍），拼接后送 F | 只有 1/8 指令地址命中，功能正确性优先；重定向/取指异常清 `if_straddle_q` |
| 取指异常 | 保持「伪指令 + cause/tval」的流动异常机制；续取期间 `intr_epc` 取 `if_pc_q`（尚未推进） | §2.5 表「取指访问异常」行 |
| 展开 | **ID 级** `openpif_core_defs_pkg::openpif_rvc_expand`（16→32 等价编码），展开后走同一主译码表/执行器；`d_illegal` 由展开的 `legal` 位并入 | §4.1「压缩展开」行；与 ISS `isa.ExpandCompressed` 逐编码等价（65536 条穷举 0 差异） |
| 原始编码保留 | `id_insn_q` 存原始半字（低 16 位有效），随流水到 EX 的 `ex_orig_q`/MEM/WB：非法指令的 `mtval` = 零扩展原始编码，退休 trace 的 `insn` 也是原始编码 | C 定义（mtval 记录原始编码）；`iss_contract.md` §4 |
| 退休长度 | `o_retire_len` = log2(字节数)：`2'b01`=2 B、`2'b10`=4 B | 与 ISS trace 的 `len` 字段、`lockstep_cmp.py` 的按 len 掩码比较一致 |
| 链接地址 | `ex_link = PC + {61'b0, len}`（`c.jalr` → PC+2） | 展开成 `jalr x1` 后按实际长度链接 |
| 跳转对齐 | 只查目标 `bit0`（IALIGN=16）：`jal/branch` 偏移恒偶、`jalr` 的 bit0 被屏蔽 → RV64C 下不产生 cause 0 | Priv 1.12 §3.1.6.2；`assumptions.md#A-136` |
| 非法编码集 | 12 类（Q0 funct3=100；`C.ADDI4SPN` nzuimm=0；`C.ADDIW` rd=0；`C.ADDI16SP` nzimm=0；`C.LUI` **rd=0 或** imm=0；`C.OR/C.AND` 的 bit12=1 保留位；`C.JR` rs1=0；`C.LWSP/C.LDSP` rd=0）→ cause 2。**`C.FLDSP rd=0` 不在此列**（fregidx，f0 合法；I-155） | RISC-V C 定义、SAIL `C_LWSP` 的 `when rd != zreg` 对照 `C_FLDSP : fregidx`、`isa.md` §2.5、`G-ID-5` |
| **uimm 位序（易错点）** | `C.LD/C.SD` 与 `C.FLD/C.FSD` 都是 `uimm[7:6]=h[6:5]、uimm[5:3]=h[12:10]`；`C.LW/C.SW` 是 `uimm[2]=h[6]、uimm[6]=h[5]`；`C.LDSP/C.FLDSP` 是 `uimm[5]=h[12]、[4:3]=h[6:5]、[8:6]=h[4:2]`；`C.SDSP/C.FSDSP` 是 `uimm[5:3]=h[12:10]、[8:6]=h[9:7]`。**LD/SD 与 FLD/FSD 同形，但和 LW/SW 不同形，勿互抄** | RVC 20291213 §16 编码表；2026-11-13 两次实测 bug（C.LD 用了 LW 排布 → ≥0x40 偏移读错地址；C.FLD 同错）|
| 验收 | `verification/testcases/directed/m1_rvc`（37 条断言）PASS + signature MATCH + 本地流程脚本 `lockstep_case.sh m1_rvc`（）MATCH；展开 65536 条与 ISS 穷举一致 | §10 `G-FE-2`/`G-FE-3`/`G-ID-5` 的 as-built 子集 |

**已知差异（不在本波收敛）**：`mtvec[1]` 的口径 —— RTL 保留（2 字节对齐向量基址合法），
ISS 清零（4 字节对齐口径）。用例以「4 字节对齐的 trap 入口」规避，登记在
`assumptions.md#A-137`。


## 10 验收点

| ID | 判据 | 里程碑 | 依据 |
|---|---|---|---|
| `G-FE-1` | boot 到 `tohost` PASS，signature 一致（M1，单发射直连） | M1 | `wbs.md` W2 M1；`isa.md` `G-ISA-I` |
| `G-FE-2` | 随机指令流（16/32 混合 1e5 条）取指组打包/PC 连续/长度位正确，前端 trace 与预期序列逐条一致 | M2 | §2.2.1（PDF p38）、§3.1.5（PDF p48–p50） |
| `G-FE-3` | 32 位指令跨 16B 节拍、跨 64B 行、跨 4KB 页三类边界各 ≥20 例，取指结果正确 | M2/M3 | §7.2.1（PDF p88）、§6.2.2（PDF p79） |
| `G-FE-4` | `MHINT.IWPE=0/1` 功能等价（指令流签名一致），路预测命中率可读 | M3 | §7.2.2（PDF p88–p89） |
| `G-FE-5` | `MHINT.LPE=0/1` 功能等价，循环缓存命中时 I-cache/BHT/BTB 请求数为 0 | M3 | §7.2.3（PDF p89） |
| `G-FE-6` | `BTB_ENTRIES=1024/2048` 两种配置 elaborate + lint 通过；误预测路径功能正确 | M3 | §7.2.5（PDF p89）、表 1.1（PDF p30） |
| `G-FE-7` | RAS 12 层满后第 13 次调用不破坏功能（只增误预测）；`MHCR.RS=0` 时无 push/pop | M3 | §7.2.7（PDF p90） |
| `G-FE-8` | 预取不跨 4KB 页；读敏感外设地址不进指令空间；`IPLD=0` 时无预取流量（与 `mas_memory.md` 的 L1I 侧联合验收） | M3 | §7.5.1（PDF p95） |
| `G-FE-9` | 注入 I-cache tag/data parity 错（`RAMID` 0/1）→ 该行无效 + 重取成功，`MCER` 记录 | M3 | §7.7.1（PDF p98）、`sram_list.md` §3.1 |
| `G-FE-10` | 自修改代码：store → `fence.i` → 取到新指令；`SYNC.IS` 同效；`ICACHE.IALL/IPA` 后无陈旧指令 | M2/M3 | §3.1.1（PDF p42–p45）、§6.1.2（PDF p77）、§3.2.4（PDF p54） |
| `G-FE-11` | **取指响应背压**（BM-2）：在 `l1i_resp_rdy_o` 上随机注入背压（含行内连续 8 拍拉低、4 拍行中途停顿、与 `l1i_miss_vld` 并发），取指指令序列与无背压基线逐条一致；无丢拍、无重拍、无重复/缺失指令；`resp_rdy` 连续低时长 ≤ 8 拍（SVA 断言） | M2 | §7.1、§2.6 |
| `G-ID-1` | 4 宽译码 + 双 ALU 的 IPC 基线达标（与 M1 单发射对比记录），无死锁 | M2 | §2.2.2（PDF p38）、§1.2.2（PDF p29） |
| `G-ID-2` | 4 宽重命名 + move elimination；随机冲刷 1e4 次后 ptag 无泄漏/重复（Free List 计数自洽） | M2 | §1.2.2（PDF p29） |
| `G-ID-3` | ROB 128、退休 3 条/拍；`MHINT.SRE=1` 退化为 1 条/拍 | M2 | §2.2.5（PDF p38–p39）、§19.4.1.6（PDF p402） |
| `G-ID-4` | 拆分正确：`LxIA/SxIA`、`LDD/SDD`、`LR/SC/AMO`、`FMV.X.W`、RVV 段式 load/store 各 ≥10 例 | M2/M3 | 表 3.8（PDF p52–p53）、表 3.3（PDF p46）、表 3.4（PDF p46–p48）、§1.2.3（PDF p30） |
| `G-ID-5` | 非法指令矩阵：D 全编码（含 4 条压缩）、门控 4 种组合、`vtype` 非法、`FS/VS=00`、压缩保留编码 → cause 2 且零副作用 | M2 | A-17、A-32、§3.2（PDF p50）、表 19.2（PDF p392）、§19.1.2.1（PDF p367–p368） |
| `G-ID-6` | 精确异常：异常指令及其后所有 uop 不改变架构状态（GPR/CSR/内存），`mepc` 指向异常指令 | M2 | §5.1（PDF p71） |
| `G-ID-7` | 重定向：分支/异常/xret/fence.i 四场景无死锁，恢复拍数与 §8.4 记录一致（性能计数器） | M2 | §2.2.3（PDF p38）、§5.2（PDF p73） |
| `G-ID-8` | 10 端口/9 队列在 1e6 周期随机流下无饥饿、无队列溢出；看门狗不超时 | M2 | §1.2.2（PDF p29） |
| `G-ID-9` | M1/M2 端口表逐信号比对一致（`iface_check`），uop bundle 宽度不变 | M1→M2 | §9.4 |
| `G-ID-10` | **三组 INT 写回**：`iu_idu_wb{0,1,2}_*` 同拍三组并发写回时 ptag 唤醒/ROB 完成/`_cause`+`_tval` 记录正确；`_vld` 与 `_cause` 命名/位宽与对端 `iface_check` 一致 | M2 | §7.4 |
| `G-ID-11` | **冲刷全态覆盖**（MAJOR 关闭项）：在 `DEC_STALL`/`RN_STALL`/ROB `RUN`/`RETIRE` 各态注入冲刷，全部回滚正确（ptag 无泄漏、RAT 回滚一致、LQ/SQ 按 tag 丢弃），1e4 次随机冲刷无死锁 | M2 | §8.2、§8.3、§5.4 |
| `G-ID-12` | **向量 uop 两拍打包**（D-MAS-BE-12）：每拍 `uop_src1..3` 为对应半 64 bit、`uop_imm` 为 `v0` 切片；两拍 `uop_rob_idx`/`uop_tag`/`uop_pc` 一致；`vm=1` 时第 1 拍 `uop_imm` 被忽略；端口连续 2 拍内无其它 uop 插入；128 bit 操作数端到端无截断（SVA：同一 uop 两拍字段拼接 = 全宽） | M2 | §7.4、§5.1 |
| `G-ISSUE-1` | 同拍 ≥2 条非访存 uop 从不同端口发射且同拍 ≥2 条退休（`o_perf_dual_issue_cnt`/`o_perf_retire2_cnt` 阈值、`ISSUE_W=1` 反证归零） | M2（D-23） | §12.3；`设计计划文档 missue（）` §4.4 |
| `G-ISSUE-2` | 长延迟 load 后的独立 ALU 链先完成、退休仍按程序序（`o_perf_ooo_cnt ≥ 32`、`ISSUE_OOO=0` 反证归零） | M2（D-23） | §12.3；`设计计划文档 missue（）` §4.4 |
| `G-ISSUE-3` | 精确异常：异常组只退到它之前、更老 store 先排空（`o_perf_drain_wait_cnt ≥ 1`）、异常后指令零副作用 | M2（D-23） | §12.3；`设计计划文档 missue（）` §4.4 |

## 11 UNKNOWN 清单

| ID | 缺口 | 影响 | 取证 |
|---|---|---|---|
| U-FE-1 | 指令暂存器深度/组织（只给名称） | 取指抖动吸收能力 | §2.2.1（PDF p38） |
| U-FE-2 | 「8 条/拍取指」与「1 条分支预测/拍」的组合规则、组截断规则 | 取指组打包 | §2.2.1（PDF p38）、§7.2.4（PDF p89） |
| U-FE-3 | 10 个执行端口的具体划分 | 端口分配全表 | §1.2.2（PDF p29）只给数量 |
| U-FE-4 | BHT 索引函数/历史长度、BI-MODE 三表的具体结构与更新策略 | 预测准确率 | §7.2.4（PDF p89）只给容量与机制名 |
| U-FE-5 | BTB 表项字段划分（tag/target/路信息各多少位） | 目标可达范围 | §7.2.5（PDF p89）；由 `sram_list.md` SRAM-17 宏宽度反推 |
| U-FE-6 | IBP 索引与表项字段（256 表项之外的 23 bit 语义） | 间接分支命中率 | §7.2.6（PDF p89–p90）、SRAM-18 |
| U-FE-7 | 循环缓存装入/命中判据、替换策略、是否可存压缩指令 | 功能等价性 | §7.2.3（PDF p89）只给 32B |
| U-FE-8 | 预取缓冲器深度与预取条数 | 取指延迟 | §7.5.1（PDF p95）只写「预取缓冲器」 |
| U-FE-9 | L0BTB 表项数/字段/命中判据 | 第一级跳转加速 | §7.2.8（PDF p90）只给功能 |
| U-FE-10 | 顺序路预测信息的存储与更新点 | 功耗/命中 | §7.2.2（PDF p88–p89） |
| U-FE-11 | `MHCR/MCOR/MHINT/MXSTATUS` 各字段 bit 号（图为位图，OCR 不可读） | 开关位映射 | §19.4.1.2/§19.4.1.3/§19.4.1.6（PDF p395–p402）、`csr.md` U-1 |
| U-FE-12 | BPU 更新时机（投机更新 or 提交更新） | 预测训练延迟 | §7.2.4–§7.2.8 全节未声明 |
| U-FE-13 | `fence.i` 与在飞取指/预取的精确排序粒度 | 自修改代码正确性 | §3.1.1（PDF p42–p45）只写「清空」 |
| U-ID-1 | PRF/队列/ROB 深度（手册只给「重排序缓冲器」「物理寄存器堆」） | 面积与 IPC | §2.2.5（PDF p38） |
| U-ID-2 | 重命名回滚机制（checkpoint 数量、溢出处理） | 冲刷恢复延迟 | §2.2.2（PDF p38）仅一句 |
| U-ID-3 | 拆分 uop 的对外可见粒度（trace/性能计数器是否见 uop） | trace 对齐 | §3.1.3（PDF p46）等只说「拆分执行」 |
| U-ID-4 | 阻塞类指令（CSR/`mret`/`sfence`）完成判定的精确条件 | 进入条件 | 表 3.1（PDF p42–p45）只写「阻塞执行、不定周期」 |
| U-ID-5 | `MHINT.SRE` 的完整语义（只写「单退休模式」） | 退休宽度 | §19.4.1.6（PDF p402） |

## 12 实施分解（3-02）

> **本节 2026-11-13 新增**（D-23：M2 判据 = 4 译码 / 10 发射 / ROB 128 / 乱序发射按序退休）。
> 插入时原 §12 假设清单改为 **§13**、原 §13 与其他 block 的约定改为 **§14**（其 §14.1 即原 §13.1）；
> 文内对「§14.1」的引用已同步。文中形如 `§12.2.1（PDF p145）`、`§13.3（PDF p150）` 的编号是
> **手册章节号**，与本文自编号无关。
> 细到信号级、命令级、逐字期望输出的执行清单在 **`设计计划文档 missue（）`**；本节只给它与本 MAS 的
> 对账面：模块边界、口径修正、完成判据、前置串行化。

### 12.1 模块分解（对照 §4/§5/§7）

当前 `rtl/core/openpif_core.sv` 是 §9.3 的单发射 5 级顺序流水（IF→ID→EX→MEM→WB，译码/冒险/trap
全部内联，退休 = WB 单条），与 §4/§5 的 4 宽重命名 + 10 端口 + ROB 128 之间**不是参数化关系**，
是整体替换。落地后的 block 内部结构：

| 新模块 | 对应 §4/§5 的定义 | 职责 | 阶段 |
|---|---|---|---|
| `openpif_ifu_grp` | §7.3（取指组） | PC/请求/`flush_q` 纪律 + 16 B→8 槽指令队列 + ≤4 条/组打包 | P2 |
| `openpif_dec` ×4 | §4.1 D1/D2、§4.3、§4.4 | 单通道译码（从现有 core ID 组合块原样搬出，语义不变） | P1 |
| `openpif_idu` | §4.1–§4.4、§7.4 | 组解包、队头阻塞、4 通道并行译码、拆分、rename/alloc、`serial` 标记 | P1 |
| `openpif_rat` | §4.2 | RAT（int/fp/vec 各 32）+ Free List（96/64/64）+ 4 宽分配 / 3 宽释放 + 冲刷反向回滚 + move elimination | P1 |
| `openpif_prf` | §4.2 | `p_int[96]/p_fp[64]/p_vec[64]`，6 写口（ptag 索引） | P1 |
| `openpif_rob` | §5.3、§5.4 | ROB 128、4 宽分配、乱序完成、按序退休 3 条/拍、组边界、头异常入口、中断边界、退休提交脉冲 | P1 |
| `openpif_iq` ×9 | §5.2 | 年龄矩阵 + 唤醒 CAM + 数据捕获 + oldest-ready + 矢量 2 拍占用 | P2/P3 |
| `openpif_sq` | §5.4、§7.4 访存流控 | store queue：执行期入队、**退休后**按序写 L1D + 单行 clean、同址转发、排空握手 | P2 |
| `openpif_exu_int` ×3 | §5.1 p0/p1/p4、§7.4 | `openpif_iu` + `openpif_xt` 端口适配 + 结果寄存/写回；p4 例化直发 `bru_redirect` | P2 |
| `openpif_exu_lsu` ×2 | §5.1 p8/p9 | p8/p9 适配 + 双 lane 到单 L1D 口仲裁 | P2 |
| `openpif_exu_mul/div` | §5.1 p2/p3 | M 扩展执行体（**已实现（2026-11-13）**：`rtl/core/openpif_exu_mul.sv` 组合 64×64→128、`rtl/core/openpif_exu_div.sv` 基 16（每拍 4 商位）3–17 拍 / `*W` 3–9 拍 + EX 阻塞；端口/时延见 `mas_backend.md` §2.4.1、`mas_exu.md` §2） | 已交付（M2） |
| `openpif_ser` | §4.3 阻塞类、§5.4 | CSR / mret / sret / fence / fence.i / sfence.vma / CMO / WFI / COP 的退休点串行执行 | P1/P3 |
| 改造：`openpif_lsu_m3` / `openpif_csr` / `openpif_core_ifu_l1i` / `openpif_core` | §7.4/§7.5 | 删 store 执行期写、退休计数与 fflags 合并端口、16 B 响应与 `idle`、顶层瘦身 | P1/P2 |
| 不动 | — | `openpif_fpu`（已是 §7.4 的 3 口 + 1 写回）、`openpif_iu`、`openpif_xt`、全部存储器子系统 | — |

### 12.2 对 §4/§5 已有条文的五处实施口径修正

| # | 原文 | 问题 | 实施口径（本节生效） |
|---|---|---|---|
| M-1 | §4.2「发射前读 PRF：RF 级读 src1/src2/src3 随 uop 下发」 | 10 端口 × 3 源 = **30 个读口**，物理不可实现 | 改为 **IQ 内 capture-on-wakeup**：dispatch 只写 ptag，唤醒拍把写回数据直接捕入队列项，发射时 `uop_src1..3` 由队列项驱动。**§7.4 的 bundle 契约不变**（字段/位宽/「随 uop 下发」都不变，只是数据来源变）。PRF 读口降为 1（move elimination/调试），写口 6 |
| M-2 | §5.3 退休 | 原文未定义退休观测的对外形态 | `o_retire_*` 由单条改为 `o_retire_num[1:0]` + 3 组数组；RTU 内部按「组边界」切分（拆分 uop 不拆退休）。trace schema（`iss_contract.md` §4）与 ISS 侧**不变**，harness 按 `num` 展开写 JSONL |
| M-3 | §5.4 第 2/3 步「先排空更老 store 与 CSR 写」 | 原文按 EX 级提交设计 | 全部异常（含 load 的 4/5/6/7/13/15）只在 **ROB head** 提交，判据 `trap_vld = head_exc && lsu_idle && sq_idle`；§5.4.1 的五个互锁状态在该实现下压缩为「head 异常 + 两个排空信号」 |
| M-4 | §5.4 访存顺序 | 原文未说 store 何时写内存 | store 在**退休后**由 `openpif_sq` 按序发起（`lsu_idu_store_done_i` = SQ 项已写入；`idu_lsu_store_commit_o` = 退休释放）；同址 load 由 SQ 转发，转发不了则 replay |
| M-5 | §5.3「`MHINT.SRE=1` → 1 条/拍」 | `openpif_csr` 里**没有 MHINT**（只有 MHCR 的 IE/DE/WA） | 随 P4 补 MHINT 读写 + `o_mhint_sre`；位号仍属 U-FE-11，登记为假设 |

另：§9.3「M1 兼容编码 `uop_rd_ptag = rd`」在 `RENAME_EN=1` 下不再成立（真实 ptag 8 bit 全域）；
该编码只保留给 `RENAME_EN=0` 的 M1 构建，参数与端口表都不删。

### 12.3 完成判据（可失败的三条；「9 个老用例全 PASS」不算）

| ID | 判据 | RTL 可观测 | 专门用例 | 反证构建（关掉能力后必须归零） |
|---|---|---|---|---|
| `G-ISSUE-1` | 同拍 **≥2 条非访存 uop 从不同端口发射**，且同拍 **≥2 条退休** | `o_perf_dual_issue_cnt ≥ 64`、`o_perf_retire2_cnt ≥ 64`（`m2_issue`；阈 = 静态 4×64 = 256 个独立 ALU 对的 25%）、`o_perf_retire3_cnt ≥ 1`（`m3_cov`） | `verification/testcases/directed/m2_issue` | `--define ISSUE_W=1`：两计数必须为 0，用例仍 PASS |
| `G-ISSUE-2` | 长延迟 load 之后的独立 ALU 链在 load 写回**前**完成，而退休仍按程序序 | `o_perf_ooo_cnt ≥ 32` + `o_retire_*` 序列中该 load 的 PC 出现在 32 条 ALU 之后 | `verification/testcases/directed/m2_ooo` | `--define ISSUE_OOO=0`：`ooo == 0`，用例仍 PASS |
| `G-ISSUE-3` | 异常组只退休到它之前；更老 store 先排空；异常之后的指令零副作用 | `o_perf_drain_wait_cnt ≥ 1` + 异常与后继指令 PC 都不出现在 `o_retire_*` + signature MATCH | `verification/testcases/directed/m2_exc`（**新用例**，不复用 `m1_csr_trap`/`m3_fault`） | 用例 v2：把「异常后指令」移到异常**之前** → signature 必须不同，两版都与 ISS MATCH |

门禁：三条全过 + 本地流程脚本 `regress.sh`（）全绿（13/13、签名全 MATCH）+ 5 个用例 lockstep 全 MATCH +
`rtl_lint` 0/0，才允许在 `status.md`/`wbs.md` 把 M2 标「已过」；否则写「未过（缺 G-ISSUE-x）」。
详见 `设计计划文档 missue（）` §4.4/§6.2。

### 12.4 前置与串行化（本 block 的施工顺序约束）

| # | 约束 | 原因 |
|---|---|---|
| S-1 | `rtl/core` 必须等 **CMO 译码/序列化改造任务**释放 | 本节要整块重写 `openpif_core.sv`（2798 → ~700 行）；CMO 的几个 FSM 只在 §5.4 口径下搬到 `openpif_ser` |
| S-2 | `openpif_l1d` 的 **WBUF 同址多快照出队顺序**（`mas_l2.md` L2-U-07）必须先修 | 现状「同址并发 ≤1 项」是余量而非保证；双 store 端口会把它打成真实故障，且现场会被误判为多发射 bug |
| S-3 | `rtl/core/pkg/openpif_core_defs_pkg.sv` 与 `openpif_core.sv` 同批次串行改 | uop/ROB 结构与顶层接线是同一次接口变更的两面 |
| S-4 | `verification/tb/harness` 的退休端口展开必须与 RTL 加宽同批 | 否则退休 trace 空/错位，lockstep 全红（`设计计划文档 lockstep（）` §2 的 `seq` 规则不变） |

阶段划分（P0 基线 → P1 重命名+ROB → P2 双 ALU/双 LSU → P3 乱序+退休 3 条 → P4 10 端口全开）与
每阶段的回归命令、逐字期望输出、cycle 上限，见 `设计计划文档 missue（）` §4。

### 12.5 as-built（2026-11-13，分支 `waveb/missue`）

本节记录**实际落地形态**与 §12.1–§12.4 的差异（全部在 `rtl/core/**` 内，存储器子系统端口零改动）。

| # | 计划/§12 口径 | as-built | 原因/影响 |
|---|---|---|---|
| A-1 | 独立 `openpif_idu` 模块 | **IDU 内联在 `openpif_core`**（4×`openpif_dec` + `openpif_rat` + 分配/路由/接收判据），接口面不变 | 4 宽编排与 CSR/中断/冲刷判据耦合紧，单独成模块只会多一层无意义端口；`openpif_dec`/`openpif_rat`/`openpif_prf` 仍是独立模块 |
| A-2 | `openpif_iq` ×9（按类） | **×10，每个执行端口一个队列**（p0..p9），每队列 1 发射口、4 push 口 | 「10 发射端口」与队列一一对应，选择逻辑最省；深度按 §5.2：int32/mul12/div8/bru16/falu12/fma12/fdiv8/lsu12×2 |
| A-3 | 年龄矩阵 | **16 bit 分配序号 + 最小 seq 选择** | 语义等价（oldest-ready 的年龄序同一全序），省 N² 位；`ISSUE_OOO=0` 时退化为「只允许最小 seq 项发射」 |
| A-4 | §4.2「RF 级读 PRF」 | **派发捕获 + ptag_written 表 + 写回广播唤醒**：PRF 14 读口（4 lane×3 源 + head 2 源）、9 写口 | M-1 的落地形态；同拍写回用「写口 vs ptag」比较旁路，无竞争窗口 |
| A-5 | store 全部退休后写 | **对齐普通 store 退休后由 `openpif_sq` 写**；非对齐拆分 store / AMO / SC / MemPair store 仍在执行期写（SQ 项记 `prewritten`，只占顺序与 drain 判据） | 拆分/原子事务的写序列无法用单 SQ 槽表达（R-5 与 §12.2 M-4 的收敛取舍）；对 `m3_mem`/`m3_cov`/`m3_wbuf` 的内存映像无影响（与 M1 同口径） |
| A-6 | SQ 同址转发 + replay | **不做转发**：只要 SQ 里存在更老的未排空 store，load 就不进 LSU（阻塞到该 store 退休并排空） | 保守但免去「转发 CAM + replay」这条最容易出静默错的路径；代价是 store→load 密集程序变慢（观测见 `o_perf_*` 与 cycle 表） |
| A-7 | BPU：BHT 64 Kb BI-MODE / BTB 1024×2 / IBP 256 / RAS 12 / L0BTB 4 / 32 B 循环体 | **BTB 64 直接映射 + BHT 256×2 bit（GHR 8 bit 异或索引）+ RAS 12 + L0BTB 4 + 循环预测 4 项**；BHT/BTB 宽度与索引口径同 §3.2，表项规模按仿真/面积缩比 | 结构与预测优先级（§3.3）不变；手册的 32 B **循环指令回放**需要 IFU 侧指令阵列，M2 先落地同判据的**循环预测**（后向 taken 分支命中即预测 taken），留给 M3 的 IFU 优化 |
| A-8 | `MHINT.SRE` 单退休门控 | **未实现**：`openpif_csr` 没有 MHINT（U-FE-11 位号未定），`i_sre` 恒 0 | P4 的该子项**未完成**，M2 判据不以它为条件（§12.3 未列）；已在 missue §9 记录 |
| A-9 | 串行类（CSR/xret/fence.i/sfence/CMO/wfi）在退休点执行 | 落地为：**head 串行执行 → 该条单独退休 → 作废其后所有投机指令并重取**（等价于 M1 的「CSR 排空」） | 保证 CSR 写、TLB 失效、I-cache 失效、CMO 的可见性边界与 M1 完全一致；代价是每次串行提交约 3–5 拍 + 重取 |
| A-10 | M2 无 RVV 执行体（R-14） | 未实例化任何矢量端口；`reg_class_e` 保留 `RC_VEC` 编码域 | 与 R-14 一致：矢量能力另立项目 |
| A-11 | 取指组 ≤4 条 / 16 B | `openpif_ifu_grp` 用**16 B 块缓存 + 每拍展开 ≤4 条**（RVC 2/4 字节混合），组在首个「预测 taken」或取指异常处截断 | 单次 16 B 响应即可喂满 4 译码（M1 是 1 条/16 B 请求，带宽差 4×） |
| A-12 | 退休观测 1 条 | `o_retire_num[1:0]` + 3 组数组（`[0]` 最老）；harness 与 VCS TB 同批展开为逐条 JSONL | 见 §12.2 M-2；`o_retire_len` 仍为 log2 编码 |


## 13 假设清单（待登记到 `spec/design/assumptions.md`）

| ID | 假设 | 依据/理由 | 影响 | 验证 |
|---|---|---|---|---|
| MAS-A-FE-01 | 指令暂存器 = 8 组队列（每组 ≤8 条 + 元数据） | U-FE-1；吸收 8 条/拍取指与 4 条/拍译码速率差 | 取指抖动 | `G-FE-2` + 看门狗 |
| MAS-A-FE-02 | 取指组在首个预测跳转处截断，组最多 2 个 64B 行 | §7.2.4 每拍 1 条方向预测 | 组打包 | `G-FE-2` |
| MAS-A-FE-03 | 跨 4KB 页的 32 位指令拆成两次翻译请求 | I-uTLB 一次翻一个 VA（PDF p79） | 边界取指 | `G-FE-3` |
| MAS-A-FE-04 | L0BTB = 4 项全相联（地址 + 目标 + 有效） | U-FE-9 | 第一级加速 | `G-FE-6` 变体 |
| MAS-A-FE-05 | BHT 索引 = `PC[12:2] ^ GHR[10:0]`，GHR 16 位 | U-FE-4；容量固定 64Kb | 准确率 | `G-FE-4` |
| MAS-A-FE-06 | BTB 表项 = `{tag[19:0], target[23:0]}`（44 bit）+ `{valid, way_pred, is_call, is_ret, 部分 tag}`（22 bit） | U-FE-5；由 SRAM-17 宏宽度反推 | 目标范围 | `G-FE-6` |
| MAS-A-FE-07 | 循环缓存装入判据：32B 内向后跳转被连续命中 2 次即装入，直接映射 1 项 | U-FE-7 | 功耗与命中 | `G-FE-5` |
| MAS-A-FE-08 | 预取判定与预取缓冲归 `openpif_l1i`（前端不建预取端口）；同页约束由 L1I 执行，缓冲深度 W0 取 1 行 | U-FE-8；§7.5.1 同页约束 | 取指延迟 | `G-FE-8` |
| MAS-A-FE-09 | IBP 索引 = `{GHR[7:0] ^ PC[11:4]}`，表项 = 23 bit 部分目标 | U-FE-6 | 间接分支 | `G-FE-6` |
| MAS-A-FE-10 | 命中路 ≠ 预测路时用命中路更新顺序路预测表 | U-FE-10 | 功耗 | `G-FE-4` |
| MAS-A-FE-11 | 同拍多条 call/ret 时 RAS 按组内顺序串行更新 | §7.2.7 只描述单条 | 返回预测 | `G-FE-7` |
| MAS-A-FE-12 | BPU 只在退休提交点更新（1 条/拍），投机路径不更新 | U-FE-12；避免污染，正确性无关 | 训练延迟 | `G-FE-6` |
| MAS-A-FE-13 | `fence.i` 等无效化完成后才放行取指，且在飞取指全部丢弃 | U-FE-13 | 自修改代码 | `G-FE-10` |
| MAS-A-ID-01 | PRF = INT 96 / FP 64 / VEC 64（ptag 8 bit，0 为 x0，共 225 个编码） | U-ID-1；旧 A-01 的 160（int96/fp-v64）按 RVV 拆分 | 面积/IPC | `G-ID-2` |
| MAS-A-ID-02 | 无 checkpoint：ROB 存 `old_ptag`，冲刷时反向归还并回滚 RAT | U-ID-2 | 恢复延迟 | `G-ID-2` |
| MAS-A-ID-03 | 向量 uop 拆分粒度 = 128 bit/VSEW 向上取整；段式 load/store 按 field 拆 | §1.2.3（VLEN=128、segment）；手册未给粒度 | 向量吞吐 | `G-ID-4` |
| MAS-A-ID-04 | 10 端口 = `alu0/alu1/mul/div/bru/falu/fma/fdiv/lsu0/lsu1`；矢量复用 falu/fma/fdiv | U-FE-3；§2.2.3 矢量在 FPU 上扩展、§1.2.3 两条矢量流水线 | 全表映射 | `G-ID-8` |
| MAS-A-ID-05 | 队列深度：int32/mul12/div8/bru16/falu12/fma12/fdiv8/lsu24/vec16 | U-ID-1；沿用旧 A-02「每类 32」并按 10 端口细分 | 面积/IPC | `G-ID-8` |
| MAS-A-ID-06 | RN 分配前检查 ROB 与目标队列容量，二者同时满足才分配 | 防死锁 | 吞吐 | `G-ID-8` |
| MAS-A-ID-07 | ROB = 128（M1 8 项 FIFO） | U-ID-1；沿用旧 A-01 | 吞吐 | `G-ID-3` |
| MAS-A-ID-08 | 冲刷界用 8 bit `uop_tag`，同一 tag 在 256 条 uop 窗口内唯一 | 无手册依据；工程要求 | 冲刷正确性 | `G-ID-7` |
| MAS-A-ID-09 | 拆分 uop 共享 `rob_idx` 组，异常只记组内最老 uop，退休按组边界对齐 | U-ID-3；保证精确异常 | 精确异常 | `G-ID-6` |
| MAS-A-ID-10 | 协处理器 uop 只在退休确认后发送，且不进发射队列（走独立的 COP 退休通路） | §12.2.1（PDF p145）「确认不在错误路径后才按序发送」 | COP 语义 | `G-ID-4` |

## 14 与其他 block MAS 的对端约定（开放项）

| 对端 | 本文件给出的要求 | 待对端确认 |
|---|---|---|
| `openpif_l1i`（MasMemSub） | §7.1 端口与 16B 节拍返回、**`l1i_resp_rdy_o` 的 hold-until-accept**（`resp_rdy=0` 期间不得撤销 `resp_vld`/改数据、不得重发同一节拍）、parity 错时整行无效重取、预取同页约束、直通模式（M1）行为 | 预取缓冲深度、MSHR 深度对 IFU 可见的背压上限 |
| `openpif_mmu`（MasMemSub） | §7.2 端口、命中当拍返回、jTLB 3 拍、`mmu_tlb_flush_done`、**`itlb_req_asid[15:0]`/`itlb_req_priv[1:0]` 的消费方语义**（uTLB tag 比较含 asid；U 位匹配与 PMP 取指检查用 priv；与 `lsu_satp_asid`/`lsu_priv_eff`/`dtlb_req_*` 同源（`csr_mmu_{mprv,sum,mxr}` 只作用于 D 侧）） | `sfence.vma` 完成判定的 `ifu_itlb_idle` 语义 |
| `openpif_iu/fpu/vu/lsu`（MasBackendSoc） | §7.4 端口/uop bundle（**448 bit**，向量 uop **两拍打包**：每拍 `uop_src1..3` 64 bit、`uop_imm` 承载 `v0` 切片）、**INT 3 组写回 `iu_idu_wb{0,1,2}_*`（含 `_cause[4:0]`/`_tval[63:0]`，统一 `_vld`）**、3 组 `done_bcast_{vld,ptag}`、`idu_csr_{fflags_vld,fflags}`、`lsu_idu_wb_data[127:0]`、bru redirect 单拍、写回 ptag、`sq_idx` 关联 | `lsu_idu_store_done` 与 `drain` 的精确时序 |
| `openpif_csr`（MasBackendSoc） | §7.5 读写/trap/中断/`cfg` 字段、trap 提交流程 | `cfg` 字段 bit 分配与 `MXSTATUS` 位号（U-FE-11） |
| `openpif_l2/busif` | 只经 L1I/LSU 间接使用，前端无直接端口 | — |

### 14.1 已识别的跨 MAS 差异

同日并行产出的 `mas_memory.md`、`mas_backend.md` 与本文件在下列 7 处不一致；本文按手册与自身 block 边界取定一方，最终以 Main 冻结为准。

| 编号 | 差异 | 本文件立场 | 建议冻结 |
|---|---|---|---|
| C-1 | uop 线上形态：本文 **448 bit** 打包；`mas_backend.md` §0.3 分字段、宽度参数化 | 语义同一，映射见 §7.4；RTL 用打包 struct，字段名以本文唯一集为准 | 采用本文字段名 + 本文位宽（448 bit、`src1..3` 64 bit、向量两拍），两侧字面已对齐 |
| C-2 | PRF 位置与操作数读口：手册把 PRF 放在 RTU（§2.2.5 PDF p38），本设计 RTU 归 `openpif_idu` → PRF 与读口在 IDU，uop 携带操作数数据；`mas_backend.md` 假设后端自读 PRF（`fpu_fpr_rd_*`/`fpu_fpr_wr_*`、`done_bcast`） | PRF 在 IDU；后端只写回 ptag，不自带 PRF | 按本文冻结；后端 MAS 删除自带 PRF 读口，`done_bcast` 仅用于释放记分牌 |
| C-3 | 发射端口数：本文 10（`alu0/alu1/mul/div/bru` + `falu/fma/fdiv` + `lsu0/lsu1`）；`mas_backend.md` 为 11（IU P0–P5 含 ALU2 + FPU 3 + LSU 2） | 10，与手册口径一致（§1.2.2 PDF p29） | 按 10 冻结并去掉 ALU2；若保留 11，需同步改 §5.1 与 `G-ID-8` |
| C-4 | 本文件需要、对端尚未列的信号：`itlb_req_rdy`、`itlb_req_asid[15:0]`（BM-3）、`itlb_req_priv[1:0]`（BM-3）、`itlb_resp_cause[4:0]`、`itlb_resp_pbmt[1:0]`、`itlb_resp_perm[2:0]`、`l1i_resp_rdy_o`（BM-2）、`l1i_cacheop_done`、`ifu_itlb_idle` | 无这些信号无法做取指异常、页属性、`sfence.vma` 顺序点与响应背压 | 加入 `mas_memory.md` §3.2/§4.5（`dtlb_req_asid/priv` 已有，I 侧对称补齐） |
| C-5 | I-cache 操作指令的产生者：`mas_memory.md` §4.5 只把 `l1i_cacheop_*` 列为 L1I 输入 | 由前端在退休点驱动（§2.6、§7.1） | 按本文冻结，L1I 只需实现 `done` |
| C-6 | 向量数据通路位宽（BM-6）：操作数侧三份文档一致（每拍 64 bit、两拍 = 128 bit，D-MAS-BE-12）；**写回侧**本文 `lsu_idu_wb_data` 已加宽到 128 bit，`mas_memory.md` §2.3/§4.6 仍写 64 bit | 按 VLEN=128：写回数据 128 bit（标量低 64 bit 有效 + 高位驱 0，向量整体 128 bit） | `mas_memory.md` 写回数据同步 64→128（不改字段名） |
| C-7 | 写回通道（C-02..C-04 前端侧）：`mas_backend.md` §0.3 用 `iu_idu_wb{0,1,2}_valid`（`exc` 1 bit、`exc_code` 4 bit、无 `tval`、无 `done_bcast`）；本文 3 组 + `_vld` 拼写 + `_cause[4:0]`/`_tval[63:0]` + 3 组 `done_bcast`（BLK-06 口径） | 按本文冻结：组数/命名/位宽统一，`_exc_code` 一律作废改 `_cause`（与 `lsu_idu_wb_cause_i` 同名同宽） | 对端改名：`_valid`→`_vld`、`exc_code`→`cause` 且 4→5 bit、补 `tval` 与 `done_bcast` |

裁决结果（Main D-09～D-16）：C-1 字段名按本文唯一集（`uop_` 前缀）、位宽按本文（§7.4）；C-2 PRF 在 IDU，LSU 无 PRF 读口；C-3 全核 10 端口、无 ALU2；C-4 全部采纳（`mas_memory.md` §3.2/§4.5 已回填，本轮卷-2 再补 `l1i_resp_rdy`、`itlb_req_asid/priv`）；C-5 由前端在退休点发起；C-6（写回 128 bit）与 C-7（3 组写回/`_vld`/`cause` 5 bit/`tval`/`done_bcast`）为 loop-2 BM-6、MAJOR 与 BLK-06 前端侧的连带改动；向量 uop 两拍打包按后端 D-MAS-BE-12 冻结（§7.4 已同名同宽）；`idu_csr_fflags_*`、`lsu_idu_wb_vstart_*` 按 D-MAS-BE-14/D-MAS-BE-12 落库。另按 D-15/D-16 追加 `lsu_idu_wb_cause_i`/`lsu_idu_wb_tval_i` 与 `idu_lsu_flush_vld_o`/`idu_lsu_flush_tag_o`（§7.4）。

## 15 需求表（REQ）

> 本节只写「一条可独立验证的能力断言」，内容取自本文件 §2/§3/§4/§5/§7/§8 的既有条文；
> 每条 `验收点` 列引用 §16 的 AC ID。手册未定的量化值（队列深度、端口映射、索引位宽）
> 不进本表，见 §16.1。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-FE-IFU-01 | PC 恒 16 位对齐（`PC[0]=0`），前端不产生指令地址非对齐异常（`IALIGN=16`，cause 0 未实现） | IFU | AC-FE-IFU-01 |
| REQ-FE-IFU-02 | 每拍至多 1 个 PC 来源，按「冲刷重定向 > L0BTB > 循环缓存 > BPU 预测跳转 > 顺序 +4/+2」五级组合选择 | IFU | AC-FE-IFU-02 |
| REQ-FE-IFU-03 | 一个取指组 ≤8 条指令、最多跨 2 个 64B 行，且在首个预测跳转处截断（组后部只能顺序指令） | IFU | AC-FE-IFU-03 |
| REQ-FE-IFU-04 | 路预测受 `MHINT.IWPE` 门控：有效时只访问预测路并输出 `l1i_req_way_pred[1:0]={vld,way}`，无效时并行访问两路；命中路≠预测路时用命中路更新顺序表 | IFU | AC-FE-IFU-04、AC-FE-IFU-05 |
| REQ-FE-IFU-05 | 指令暂存器按「取指组」组织，IFU 侧 1 组/拍写、IDU 侧 1 组/拍读；`grp_rdy=0` 时 F3 停并冻结 F2/F1，不丢组 | IFU | AC-FE-IFU-06 |
| REQ-FE-IFU-06 | 循环缓存命中时直接输出指令字与跳转目标，并关闭该次 I-cache/BHT/BTB 访问；受 `MHINT.LPE` 门控 | IFU | AC-FE-IFU-07 |
| REQ-FE-IFU-07 | 32 位指令跨 16B 取指节拍用 carry 拼装、跨 64B 行发下一行请求、跨 4KB 页拆成两次翻译请求；IDU 见到的组内指令必须完整 | IFU | AC-FE-IFU-08 |
| REQ-FE-IFU-08 | 取指访问异常以 `exc_vld`/`cause`（1 取指访问错、12 取指页错）/`tval=VA` 随组携带到 IDU，在该指令退休时经统一入口上报 | IFU | AC-FE-IFU-09 |
| REQ-FE-IFU-09 | L1I 响应按 16B 节拍以 `l1i_resp_vld & l1i_resp_rdy_o` 逐拍消费；`rdy=0` 期间不改写数据、不重发同一节拍、不重复推进 PC，背压连续时长 ≤8 拍 | IFU | AC-FE-IFU-10 |
| REQ-FE-IFU-10 | I-cache parity 1 bit 错时该行被无效并重取同一请求，错误记录到 `MCER`（`RAMID` 0/1），取指流功能不受影响 | IFU | AC-FE-IFU-11 |
| REQ-FE-IFU-11 | 复位后 I-cache 自动无效化且默认关闭（`MHCR.IE=0`）；关闭时取指直达内存仍可完成 boot | IFU | AC-FE-IFU-12 |
| REQ-FE-IFU-12 | 任意状态下 `idu_ifu_flush_vld_o=1` 当拍进入 FLUSH：清在飞 IC/uTLB 请求、carry、指令队列与 BPU 投机态，次拍回单拍 `flush_ack` 并从 `redirect_pc` 重取 | IFU | AC-FE-IFU-13 |
| REQ-FE-IFU-13 | 冲刷不得丢弃已发出的在飞取指响应：冲刷时置 `flush_q`，响应到达后丢弃并同时清 `if_busy_q`，不得出现永久等待 | IFU | AC-FE-IFU-14 |
| REQ-FE-IFU-14 | `fence.i`、`ICACHE.IALL/IALLS/IPA`、`SYNC.IS/I` 在退休点驱动 `l1i_cacheop_*`，等 `l1i_cacheop_done` 后才放行取指 | IFU | AC-FE-IFU-15 |
| REQ-FE-IFU-15 | 预测结果随指令带到后端：`grp_pred_taken`/`grp_pred_target` 与 `bht_hit`/`btb_hit`/`btb_idx`/`ras_hit`/`ibp_hit`/`l0_hit`/`loop_hit`/`ghr` 与该组同拍有效 | IFU | AC-FE-IFU-16 |
| REQ-FE-IDU-01 | 译码宽度 4 条/拍并分 D1（长度/边界/分支类型/call-ret）与 D2（压缩展开、非法与门控、拆分）两级；组内出现非法或需串行的 uop 时只放行其之前的 uop | IDU | AC-FE-IDU-01 |
| REQ-FE-IDU-02 | 16 位压缩指令在 D2 展开为等价 32 位 uop，保留 `len=2`，与 32 位指令共用执行器 | IDU | AC-FE-IDU-02 |
| REQ-FE-IDU-03 | 非法指令矩阵（保留编码、C 保留形式、门控组合、`FS/VS=00`、非法 `vtype`、CSR 特权/只读违规、`TVM/TW/TSR`）判 cause 2，且判定命中前不读 GPR、不分配 ptag、不写 CSR | IDU | AC-FE-IDU-03 |
| REQ-FE-IDU-04 | 重命名 4 宽：RAT 4 读 4 写、Free List 每拍 4 pop 且最多 3 push；x0 恒映射 ptag0、不分配/不释放/不写回 | IDU | AC-FE-IDU-04 |
| REQ-FE-IDU-05 | 不做 checkpoint 回滚：ROB 每项存 `old_ptag`，冲刷时从最老被冲刷项反向归还 ptag 并回滚 RAT | IDU | AC-FE-IDU-05 |
| REQ-FE-IDU-06 | `mv`/`c.mv`/`fmv.s` 在 RN 直接把目的映射到源 ptag、不产生执行 uop，ROB 记 `is_move=1`，退休仍按 1 条指令计 | IDU | AC-FE-IDU-06、AC-IU-05 |
| REQ-FE-IDU-07 | 拆分按 §4.3 表执行：`LxIA/SxIA`、`LDD/LWD/LWUD/SDD/SWD`、`LR/SC/AMO`、`FMV.X.W` 类、RVV 元素与段式、`vsetvl` 串行屏障、`FENCE/CSR/MRET/SRET/SFENCE.VMA` 阻塞、协处理器非投机 | IDU | AC-FE-IDU-07 |
| REQ-FE-IDU-08 | 拆分产生的 uop 共享同一 `rob_idx` 组，异常只记组内最老 uop，退休按组边界对齐（精确异常） | IDU | AC-FE-IDU-08 |
| REQ-FE-IDU-09 | 发射组织为 10 个端口（每口 1 条 uop/拍、只在 ready 且最老时发射）与 9 个发射队列；队列满或 ROB 满时 RN 停，不越界分配 | IDU | AC-FE-IDU-09 |
| REQ-FE-IDU-10 | ROB 128 项、每拍最多分配 4 项、乱序完成按序退休 3 条/拍；`MHINT.SRE=1` 时退化为 1 条/拍 | IDU | AC-FE-IDU-10 |
| REQ-FE-IDU-11 | 异常/中断/xret 入口统一：异常组只退休到它之前并先排空更老 store 与 CSR 写，送 `trap_vld+cause/tval/epc` 等 CSR 回 redirect；中断在当前退休点打断且 `mepc`=下一条；`mret/sret` 走同一路径 | IDU | AC-FE-IDU-11、AC-CSR-04 |
| REQ-FE-IDU-12 | 冲刷按 `uop_tag` 丢弃更年轻 ROB 项并释放其 ptag/Free List、回滚 RAT，同时驱动 `idu_lsu_flush_vld_o`/`idu_lsu_flush_tag_o` 丢弃年轻 LQ/SQ 项；`flush_ack` 之前不接收新取指组 | IDU | AC-FE-IDU-12 |
| REQ-FE-IDU-13 | 写回通道为 INT 3 组 `iu_idu_wb{0,1,2}_*` 加 FPU/VU/LSU 各 1 条/拍，统一 `_vld` 并携带 `_cause[4:0]`/`_tval[63:0]`；FP `fflags` 在退休点按位 OR 合并后提交 | IDU | AC-FE-IDU-13 |
| REQ-FE-IDU-14 | 向量 uop 两拍打包：每拍 `uop_src1..3` 为对应半 64 bit、`uop_imm` 承载 `v0` 切片，两拍 `rob_idx`/`tag`/`pc` 一致，端口连续 2 拍内不插入其它 uop，128 bit 操作数端到端无截断 | IDU | AC-FE-IDU-14 |
| REQ-FE-IFU-16 | I-cache 缺失不冻结整个前端：某个 miss 在飞期间，同 set 其它行与其它 set 的取指仍可推进，`l1i_miss_vld` 与 `l1i_resp_vld` 可同拍并发且互不阻塞；只有等待该 miss 数据的那一组停住。非阻塞深度（MSHR 项数/并行 miss 数）属 UNKNOWN，不由本条断言 | IFU | AC-FE-IFU-17 |
| REQ-FE-IDU-15 | 唤醒：写回广播（含 `done_bcast`）按 ptag 与各发射队列等待项做 CAM 比对，命中项在同一拍把 ready 置 1，唤醒不额外加拍；同拍多组写回可唤醒同一队列的多个等待项，被唤醒的最老项在下一拍即可被端口选中发射 | IDU | AC-FE-IDU-15 |
| REQ-FE-IDU-16 | ptag 分类编码与隔离：8 bit 编码 `0`=x0/常数 0、`1..96`=INT、`97..160`=FP、`161..224`=VEC；RAT 与 Free List 每类一套（各 32 项）；任一类写回广播不得置位其它类队列项的 ready（跨类同数值 ptag 不误唤醒），三类 Free List 计数各自守恒 | IDU | AC-FE-IDU-16 |
| REQ-FE-IDU-17 | 串行类（`CSR` 读/写、`mret`/`sret`、`fence`/`fence.i`/`sfence.vma`、CMO、`wfi`）只在 **ROB head** 执行：该条成为 head 且更老指令全部退休、更老 store 与 CSR 写已排空（M1 口径「全排空」）之前不发起 `idu_csr_wreq_o`；发起后等 `csr_idu_wack_i` 单拍握手，`wack` 之前 CSR 状态不变；该条单独退休、作废其后投机指令并重取 | IDU + SER | AC-FE-IDU-17 |

## 16 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-FE-IFU-01 | PC 对齐 | 连续 1e4 次取指采样 `PC[0]==0`；`jalr` 落到奇地址与跨页取指场景均不报 cause 0 | R3S1 §19.1.3.2（PDF p372）；`exceptions.md` §1.3 |
| AC-FE-IFU-02 | PC 来源优先级 | 同拍注入「冲刷 + BPU 预测 + 顺序」多来源时 PC 取最高优先级，且单拍只换向一次（SVA） | MAS §2.1 |
| AC-FE-IFU-03 | 组打包与截断 | 随机 16/32 混合流 1e5 条：组内条数 ≤8、跨行数 ≤2、预测跳转之后无顺序外指令 | R3S1 §2.2.1（PDF p38）；MAS §2.1（MAS-A-FE-02） |
| AC-FE-IFU-04 | 路预测门控 | `IWPE=0` 时 `way_pred` 无效且两路都被访问；`IWPE=1` 时只访问预测路 | R3S1 §7.2.2（PDF p88–p89）；R3S1 §19.4.1.6（PDF p402） |
| AC-FE-IFU-05 | 路预测修复 | 命中路≠预测路后，顺序路预测表在下一拍被更新为实际命中路 | MAS §2.2（MAS-A-FE-10） |
| AC-FE-IFU-06 | 队列反压 | 队列满时 `grp_rdy=0` 且 F1/F2/F3 冻结、不丢组；恢复后指令序列与无背压基线逐条一致 | MAS §2.3；MAS §8.1 |
| AC-FE-IFU-07 | 循环缓存命中 | `LPE=1` 且命中时 I-cache/BHT/BTB 请求数均为 0、组内指令与跳转目标正确；`LPE=0` 时恒不命中 | R3S1 §7.2.3（PDF p89） |
| AC-FE-IFU-08 | 边界取指 | 跨 16B 节拍、跨 64B 行、跨 4KB 页三类边界各 ≥20 例，组内指令编码与长度位正确 | R3S1 §7.2.1（PDF p88）；MAS §2.5（MAS-A-FE-03） |
| AC-FE-IFU-09 | 取指异常 | 注入取指访问错/页错：`cause=1/12`、`tval=VA`、`mepc` 指向该指令，处理后重取成功 | `exceptions.md` §1.3；表 5.2（PDF p73） |
| AC-FE-IFU-10 | 响应背压 | `resp_rdy` 随机背压（连续 8 拍拉低、行中途 4 拍停顿、与 `miss_vld` 并发）下指令序列与基线逐条一致；SVA 断言 `resp_rdy` 连续低 ≤8 拍 | MAS §2.6；MAS §7.1（A-14） |
| AC-FE-IFU-11 | parity 错 | 注入 `RAMID` 0/1 parity 错后该行无效并重取成功，`MCER` 有对应记录 | R3S1 §7.7.1（PDF p98）；`sram_list.md` §3.1 |
| AC-FE-IFU-12 | 复位直通 | 复位后 I-cache 无内容仍取到首条指令并跑到 `tohost` PASS | R3S1 §7.6（PDF p96）；R3S1 §19.4.1.2（PDF p395–p396） |
| AC-FE-IFU-13 | 冲刷响应 | 在 F1/F2/MISS/BUSY/ALIGN/QUEUE/HOLD 各态注入冲刷：当拍进 FLUSH、次拍单拍 `flush_ack`、重取 PC = `redirect_pc`、无残留组 | MAS §8.1；MAS §8.4 |
| AC-FE-IFU-14 | 在飞响应不丢 | 冲刷当拍已有在飞请求时响应到达后被丢弃且 `if_busy_q` 被清；store 页错与年轻取指异常同窗场景继续退休（无永久挂起） | MAS §5.4.1（`m3_fault` T5） |
| AC-FE-IFU-15 | cacheop 顺序点 | `fence.i` 退休后至 `cacheop_done` 之间无新取指请求；完成后取到新指令（自修改代码） | R3S1 §3.1.1（PDF p42–p45）；R3S1 §6.1.2（PDF p77）；R3S1 §3.2.4（PDF p54） |
| AC-FE-IFU-16 | 预测边带 | 组内每条指令的 `pred_taken`/`pred_target`/`ghr` 与前端 trace 一致，`*_hit` 与 BPU 内部当拍结果一致 | MAS §3.3；MAS §7.3 |
| AC-FE-IDU-01 | 译码宽度与分级 | 连续流中每拍 ≤4 条译码，D1/D2 不重复处理同一条；组内非法项之前的 uop 全部放行、其余下拍重试 | R3S1 §2.2.2（PDF p38）；MAS §4.1 |
| AC-FE-IDU-02 | 压缩展开 | 16/32 混合流 1e5 条：展开结果与等价 32 位指令语义一致、`len=2` 保留、签名一致 | R3S1 §3.1.5（PDF p48–p50）；`isa.md` §2.5 |
| AC-FE-IDU-03 | 非法判定零副作用 | §4.4 全部条件各 ≥1 例 → cause 2；判定命中前无 GPR 读、无 ptag 分配、无 CSR 写（探针断言） | R3S1 §3.2（PDF p50）；表 19.2（PDF p392）；R3S1 §19.1.2.1（PDF p367–p368） |
| AC-FE-IDU-04 | 重命名宽度与 x0 | 4 ptag/拍分配；1e4 条随机流后 Free List 计数自洽（无泄漏/重复）；`rd=x0` 不分配且不写回 | R3S1 §2.2.2（PDF p38）；MAS §4.2（MAS-A-ID-01） |
| AC-FE-IDU-05 | 冲刷回滚 | 1e4 次随机冲刷后 ptag 计数与 RAT 内容恢复到冲刷前一致 | MAS §4.2（MAS-A-ID-02）；MAS §8.2 |
| AC-FE-IDU-06 | move elimination | `mv`/`c.mv`/`fmv.s` 不产生执行 uop、目的映射到源 ptag、结果正确且退休计 1 条 | R3S1 §1.2.2（PDF p29）；MAS §4.2 |
| AC-FE-IDU-07 | 拆分正确性 | §4.3 每个拆分项各 ≥10 例：uop 数、`rob_idx` 组归属、退休计数与最终语义正确 | 表 3.8（PDF p52–p53）；表 3.3（PDF p46）；表 3.4（PDF p46–p48） |
| AC-FE-IDU-08 | 拆分组精确异常 | 组内任一 uop 异常时只退休到该组之前，`mepc` 指向原指令 PC，后续 uop 无架构副作用 | MAS §4.3（MAS-A-ID-09）；§5.1（PDF p71） |
| AC-FE-IDU-09 | 发射与队列 | 1e6 周期随机流：每口 ≤1 条 uop/拍、选择最老且 ready、无饥饿、无队列溢出；RN 在队列/ROB 满时停 | R3S1 §1.2.2（PDF p29）；MAS §5.2 |
| AC-FE-IDU-10 | ROB 与退休宽度 | ROB 128 项；稳态 3 条/拍退休；`MHINT.SRE=1` 时 1 条/拍 | R3S1 §2.2.5（PDF p38–p39）；R3S1 §19.4.1.6（PDF p402） |
| AC-FE-IDU-11 | 异常/中断/xret 入口 | 异常组之后零架构副作用且 `mepc`=异常指令；中断 `mepc`=下一条；`mret/sret` 返回地址正确 | R3S1 §5.1（PDF p71）；R3S1 §5.3.2（PDF p74）；R3S1 §5.2.2（PDF p73） |
| AC-FE-IDU-12 | 冲刷全态覆盖 | 在 `DEC_STALL`/`RN_STALL`/ROB `RUN`/`RETIRE` 各态注入冲刷：ptag 无泄漏、RAT 一致、LQ/SQ 按 tag 丢弃、1e4 次无死锁 | MAS §8.2；MAS §8.3；MAS §5.4（MAS-A-ID-08） |
| AC-FE-IDU-13 | 写回通道与 fflags | 三组 INT 同拍并发写回加 FPU/VU/LSU 各 1 条：唤醒、ROB 完成、`_cause`+`_tval` 记录正确；`fflags` 逐位 OR 合并正确 | MAS §7.4；MAS §5.3 |
| AC-FE-IDU-14 | 向量两拍打包 | SVA：同一向量 uop 两拍字段拼接等于全宽；端口 2 拍内无其它 uop；`vm=1` 时第 1 拍 `uop_imm` 被忽略 | MAS §7.4；MAS §5.1（D-MAS-BE-12） |
| AC-FE-IFU-17 | 缺失期前端不冻结 | 构造两个同 set 不同行的取指地址交替访问：首个 miss 等待期间第二个地址的请求照常发出（`l1i_req_vld` 连续，且出现 `l1i_miss_vld` 与 `l1i_resp_vld` 同拍），指令流最终与无 miss 基线逐条一致；本判据**不**断言并行 miss 项数/深度（`U-FE-8` 同口径的 UNKNOWN 归 L1I） | MAS §2.6；R3S1 §7.2.1（PDF p88） |
| AC-FE-IDU-15 | CAM 唤醒 | 构造同一 ptag 被 ≥2 个队列项等待：写回广播拍这些项的 ready **同拍**置 1，置位项数 = 等待项数；被唤醒的最老项在下一拍被端口选中发射（发射拍 − 写回拍 = 1）；SVA：写回拍之后不得出现「ready 已置位却推迟 ≥2 拍才发射」（同口有更老 ready 项按程序序豁免） | MAS §5.2；MAS §4.2（「写回同时广播唤醒」） |
| AC-FE-IDU-16 | ptag 分类隔离 | 逐类边界 ptag（`0/1/96/97/160/161/224`）注入写回：只有对应类的等待项 ready 变 1，另两类的同数值 ptag 项保持 0；追加 1e4 条混合类随机流：三类 Free List 各自守恒（分配−释放=0），且不出现跨类越界 ptag | MAS §4.2（ptag 编码、每类 RAT/Free List） |
| AC-FE-IDU-17 | 串行类退休点执行 | 构造「CSR 写指令在队头、更老长延迟 load/store 未完成」：该窗口内 `idu_csr_wreq_o=0` 且目标 CSR 读回值不变；更老指令全部退休且访存排空后 `idu_csr_wreq_o` 拉高，`csr_idu_wack_i` 单拍后该条退休、其后指令重取；`mret/sret/fence/fence.i/sfence.vma` 同口径（状态可见性只在 `wack`/`done` 之后） | MAS §5.3、§7.5、§9.3、§12.5 A-9 |

### 未决（不进 REQ）

以下条目在正文里是 UNKNOWN/假设/开放项，缺手册量化依据或结论未冻结，**不能**写成需求：

- `U-FE-1` 指令暂存器深度与组织：手册只给名称，8 组是假设 `MAS-A-FE-01`。REQ-FE-IFU-05 只断言「按组组织 + 可反压 + 不丢组」，不断言深度等于 8。
- `U-FE-3` 10 个执行端口的具体划分：手册只给数量，端口清单是假设 `MAS-A-ID-04`。REQ-FE-IDU-09 只断言「10 口各 1 条/拍」，端口↔队列映射不入需求。
- `U-FE-4`/`U-FE-5`/`U-FE-6` BHT 索引、BTB 字段划分、IBP 索引：手册只给容量与机制名，位宽由 SRAM 宏宽度反推（`MAS-A-FE-05/06/09`），属 `mas_bpu.md` 的 `A-BPU-01/02` 记录范围。
- `U-FE-7` 循环缓存装入/替换判据：手册只写「检测到短循环指令序列」，`MAS-A-FE-07` 是本设计取舍，故只断言「命中行为与关闭行为」（REQ-FE-IFU-06），不断言装入判据。
- `U-FE-8` 预取缓冲深度：归 `openpif_l1i` 定义，前端不建预取端口（`MAS-A-FE-08`）。
- `U-FE-9` L0BTB 表项数：手册只给功能，`MAS-A-FE-04` 的 4 项无手册依据。
- `U-FE-10` 顺序路预测信息的存储与更新点：手册只要求「有效时关闭无效数据路」，实现取 flop 表。
- `U-FE-11` `MHCR/MCOR/MHINT/MXSTATUS` 各字段 bit 号：图为位图且 OCR 不可读，位级验收无法成立（`csr.md` U-1）。
- `U-FE-12` BPU 更新时机（投机更新 vs 提交更新）：手册全节未声明，本实现取退休提交点（`MAS-A-FE-12`），只能作为 as-built 约束而非需求。
- `U-FE-13` `fence.i` 与在飞取指/预取的精确排序粒度：手册只写「清空」。
- `U-ID-1` PRF/队列/ROB 深度：手册只写「物理寄存器堆」「重排序缓冲器」，W0 值是假设 `MAS-A-ID-01/05/07`。
- `U-ID-2` 重命名 checkpoint 数量与溢出处理：本实现不做 checkpoint（`MAS-A-ID-02`），无手册依据可验。
- `U-ID-3` 拆分 uop 的对外可见粒度（trace/性能计数器是否见 uop）：手册未定。
- `U-ID-4` 阻塞类指令（CSR/`mret`/`sfence`）完成判定的精确条件：手册只写「阻塞执行、不定周期」。
- `U-ID-5` `MHINT.SRE` 的完整语义：手册只写「单退休模式」，本实现取 1 条/拍。
- §14 开放项：L1I 预取缓冲深度与 MSHR 深度对 IFU 可见的背压上限、`ifu_itlb_idle` 在 `sfence.vma` 完成判定中的语义、`csr_idu_cfg_i` 字段 bit 分配——均待对端 block 冻结后另行立项。
- 与 `mas_backend.md` 共享验收面的两条不另立命名空间：move elimination 的「0 延时」性能判据引用既有 `AC-IU-05`（`REQ-BE-IU-03`），本节只保留前端结构判据；trap 五步的寄存器副作用判据引用既有 `AC-CSR-04`（`REQ-BE-CSR-02`），本节只保留 ROB 侧「先排空、`mepc`=异常指令」的时序判据。

---

## 17 组交付与 lane 隔离契约（P2-3，2026-11-16 新增）

### 17.1 组内 PC = 各 lane 长度前缀和

组内 `lane l` 的 PC MUST 为组首 PC 加前 `l` 条指令长度之和：

```
pc[l] = base + Σ_{k<l} len[k]
```

压缩指令 `len=2`，32 位指令 `len=4`。`[FAIL] T1.2/T2.3/T3.2/T6.1` 是「4 lane 同 PC」的错误形态。

### 17.2 lane 间译码状态互不影响

`lane l` 的译码结果 MUST 等于「该指令单独译码」的结果，与其它 lane 的 `vld/insn/len` 无关。
共享 RVC 展开寄存器（lane l 复用 lane l-1 的指令）是禁止形态（`+inject=share` 9 处红）。

### 17.3 组交付背压

- `i_grp_rdy=0` 时组 MUST 被丢弃并计数（`grp_drop`），**不得**静默丢指令；
- 组队列满且仍置 `i_grp_rdy=1` MUST 触发 `[GRP-OVF]`；
- `flush_younger` MUST 清空整个组队列（重定向后不得发射旧指令）。

## 18 4 发射集成（前端视角，as-built P2-4g，2026-11-16）

> 后端结构、仲裁细则与实测见 **`spec/design/missue_4wide.md`**；后端 MAS 口径见
> **`mas_backend.md` §12**。本节只写「前端看得见的变化」。

### 18.1 宽度口径

| 项 | 值 | 出处 |
|---|---|---|
| 译码/换名 lane 数 | `DECODE_W = 4`（一个取指组 ≤4 条一次换名） | `mas_frontend` §4.1 |
| 发射口 | `ISSUE_LANES = 4`：1 主流水槽（任意 uop）+ 3 旁路 ALU 槽（简单 ALU） | pkg |
| 每拍实退 | `RETIRE_MAX = 3`（窗 `RETIRE_W = 4`） | pkg |
| 发射队列深度 | `IQ_DEPTH = 32`（`iq_alu0` / `iq_lsu` 各一） | pkg |

### 18.2 派发（IDU → IQ）不变的部分

- 派发仍是「每拍一条真实派发事件」（`id_advance`），一个组内的指令按程序序逐拍进队；
  组交付侧（`ifu_grp` 8 槽组队列、`grp_drop=0`）的语义**不变**。
- 排空旁路（FP/FPU/VEC/COP/写 FPR/厂商扩展）仍**不进队列**：它们需要的 EX 字段
  （FPR 读口 / 向量 ptag / 协处理器载荷 / 索引寻址）不在 uop 里，放行条件是
  「下游全空」（现在多了一条：3 个旁路槽也必须空）。
- 换名 stash 改为**环形缓冲**（`st_wptr - st_rptr` 导出占用）：F 槽取 `ren_stash_q[st_rptr]`，
  占用恒由指针导出，不存在可漂移的计数器。

### 18.3 对前端可见的新增约束

1. **控制流类独占发射拍**：分支/跳转/CSR/xret/ecall/ebreak/fence/wfi/浮点/向量/协处理器/
   厂商/非法均只进 lane0，且该拍不向旁路槽放项（重定向下一拍生效，同拍放行只会被冲掉）。
2. **访存严格程序序**：只有 lane0 发访存，每拍 ≤1 条；`lsu` 队列里还有 ≥2 项时旁路槽整拍停。
3. **弹多少收多少**：`i_pop_n`（0..3）MUST 等于「进 lane0 的条数 + 进旁路槽的条数」，
   出队却不收 = 静默丢指令（有 `[ASSERT-ISS-ACCEPT]`）。
4. **冲刷界逐槽判**：旁路槽按 `iq_flush_seq` 只清「比界年轻」的项（见 `missue_4wide.md` §5）。

### 18.4 实测（<EDA_NODE> VCS，4 态）

`m1_boot` 1625 拍、`m1_rvc` 4486 拍、`m3_csr_cov` 3558 拍、`m3_xt_pair` 15134 拍，
七例全 `PASS` + 签名 `MATCH`；`iss_max=3`、`multi_ex(m1_rvc)=110`、`ret_max=2..3`。
瓶颈仍在取指侧（`m1_rvc`：`if_busy` 占 71% 拍、ID 无指令占 65% 拍），
后端宽度不是当前 CPI 的限制项（详见 `missue_4wide.md` §10）。
