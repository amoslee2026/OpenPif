---
title: 高性能 RISC-V CPU IP 产品需求文档（PRD）
type: composite
purpose: spec
status: draft
version: 0.3.0
created: 2026-11-18
audience: both
direction: both
tags: [prd, cpu, riscv, requirements]
related_docs:
  - prd_ooo.md
  - prd_traceability.md
  - ../ip/scope.md
  - ../ip/变更记录.md
  - architecture.md
  - verification_plan.md
section_meta: []
---

# 高性能 RISC-V CPU IP 产品需求文档（PRD）

## 快速导航

| 我需要 | 章节 |
|---|---|
| 版本、编号规则、需求文档集合 | §0 |
| 产品定位、目标应用、关键特性 | §1 |
| 使用场景与用户故事 | §2 |
| 核实现与需求归属；指令集 / 流水线 / 特权 / MMU / cache / 矢量 / 中断 / 安全 / 调试 / PMU / 功耗 / 协处理器 | §3 |
| 主接口 / DCP / LLP / 调试 / 中断 / 时钟复位 | §4 |
| 频率、CoreMark、带宽、延迟 | §5 |
| 功耗/面积预算与 margin | §6 |
| 时钟域与 CDC | §7 |
| CSR / CLINT / PLIC / 调试寄存器映射 | §8 |
| DFT、验证、可配置性、集成约束 | §9–§12 |
| 里程碑、标准合规、质量清单、风险 | §13–§16 |
| 需求追溯矩阵（机器生成） | `prd_traceability.md` |

**产品代号**：OPENPIF
**文档级别**：IP 级（`scope=ip`，覆盖 core + cluster 子系统 + 多 cluster 组件）
**核实现**：按序核 `openpif_core`（交付主线）与乱序核 `openpif_core_ooo`（性能目标档），两者外部端口逐条等价、可互换
**需求文档集合**：`prd.md`（本文件）+ `prd_ooo.md`（乱序核）+ `prd_traceability.md`（机器生成）

## 0. Document Control

| 版本 | 日期 | 作者 | 变更 |
|---|---|---|---|
| 0.1.0 | 2026-11-18 | agent | 首版：IP 级产品需求全集 |
| 0.2.0 | 2026-11-18 | agent | 需求表收敛为 ID / 陈述 / 指标 / 验证方法 四列（删去来源列）；乱序核需求移入独立文档 `prd_ooo.md`，本文只保留指针 |
| 0.3.0 | 2026-12-08 | agent | **as-built 对齐**：以 `rtl/**` 为事实源逐条核对 §3–§12，把流水线宽度/级数、cache/TLB 几何、PMU 计数、总线位宽/outstanding、工艺与频率、CSR/调试资源等过时取值改为 RTL 实际值并附 `@spec-ref`；RTL 未实现/冲突项不在本文伪造，登记 `plan/ongoing/prd_rtl_gap.tsv` |

### 0.1 需求分层与编号规则

`REQ-<域>-<3 位序号>`，域取值：ISA / CORE / CSR / MM / MEM / VEC / PIC / SEC / DBG / PMU / PM / COP / INTF / PERF / PWR / AREA / CLK / REG / DFT / VERIFY / CFG / INTG / DOC / OOO。序号在域内连续，不跳号。

`OOO` 域的需求全部位于 `prd_ooo.md`，与本文件共用同一编号空间：域内序号在两份文件之间整体连续，由 `utils/check_prd.py` 跨文件校验。

### 0.2 需求文档集合与校验

| 文件 | 内容 | 维护方式 |
|---|---|---|
| `prd.md` | 本文件：IP 级功能、接口、性能、PPA、DFT、验证、可配置性与集成约束 | 手工维护 |
| `prd_ooo.md` | 乱序核 `openpif_core_ooo` 的独立 PRD | 手工维护 |
| `prd_traceability.md` | 全量需求追溯矩阵 | 由 `utils/check_prd.py` 生成，勿手改 |

校验口径：ID 唯一；陈述 / 指标 / 验证方法非空；域内序号连续；不含模糊词与占位符；追溯矩阵行数 = 需求总数。校验命令：

```bash
uv run --no-project python utils/check_prd.py --check   # 只校验
uv run --no-project python utils/check_prd.py           # 校验并重生成追溯矩阵
```

### 0.3 as-built 口径（2026-12-08）

本文的**实现基准是 `rtl/**`（as-built）**，不是 R3S1 手册的参考核。凡「指标/取值」列给出具体数字的条目，均已到 RTL 找事实源并在行内附 `@spec-ref <file>:<line>`；RTL 与需求不一致时分两类处理：

| 类别 | 处理 | 出口 |
|---|---|---|
| `prd-stale`（PRD 过时） | 直接把本文取值改成 RTL 实际值，附 `@spec-ref` | 本文 |
| `rtl-missing` / `rtl-conflict`（RTL 未实现 / 与需求冲突） | 本文保留需求语义并标注「as-built 未实现」，不伪造取值 | `plan/ongoing/prd_rtl_gap.tsv`（逐项证据 + 处置） |

审计范围：§3.1–§3.12、§4、§5、§7、§8、§11、§12 中可落到 RTL 的断言（201 条）；PPA/验证/交付类条目（§6、§9、§10、§13–§15）属流程门，不在 RTL 事实核对范围。`prd-stale` 项已在本文就地修正；`rtl-missing` / `rtl-conflict` 逐项登记在 `plan/ongoing/prd_rtl_gap.tsv`。

## 1. Executive Summary

- **IP 名称**：OPENPIF 高性能 RISC-V CPU IP。
- **IP 类型**：`cpu_core` + cluster 子系统（同构 1~4 核；多 cluster 互连属 SoC 集成，RTL 未实现）。
- **产品定位**：64 位高性能同构多核 RISC-V 处理器，面向对单线程性能与能效同时敏感的边缘计算场景。
- **目标应用**：边缘服务器、边缘计算卡、高端机器视觉、高端视频监控、自动驾驶、移动智能终端、5G 基站（7 类）。
- **关键特性（5 条，as-built）**：
  1. 14 级深流水（`F1..W1`）、6 宽译码/rename/dispatch、8 发射口、每周期退休 6 条；按序取指 / 乱序发射 / 乱序完成 / 按序退休。`@spec-ref spec/design/architecture.md:223`、`@spec-ref rtl/common/openpif_params_pkg.sv:23-29,40`
  2. RV64IMAFDCBV + 厂商 6 子集（算术/位操作/内存访问/Cache/多核同步/半精度浮点；协处理器 CPX0–CPX10 未实现、`misa.X=0`）；矢量 VLEN=128，4 核 2 GHz 理论 512 GOPS@int8 / 256 GFlops@FP16。`@spec-ref rtl/common/openpif_params_pkg.sv:250-253,311-312`
  3. 两级 cache：L1 I/D 各 64 KB、8 路、64 B 行；L2 1 MB、16 路、2 bank、2 请求/周期、1024 bit/周期。`@spec-ref rtl/common/openpif_params_pkg.sv:124-136,182-184`
  4. 每核 ACE-lite 128 bit 主接口（AXI4 可配）+ 可选 DCP（默认关）；读/写各 8 笔 outstanding；无 LLP 端口；簇内 CIU 目录存在但未例化、外部 ACE snoop 为 Phase-1。`@spec-ref rtl/common/openpif_params_pkg.sv:335-343,350`、`@spec-ref rtl/bus/pkg/openpif_bus_pkg.sv:104`
  5. TEE Zone CSR/pad、PLIC（1024 源）/CLINT、PMU（8 个计数器）、RISC-V Debug 0.13.2 单 JTAG 端口广播到多核。`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:52-155`、`@spec-ref rtl/common/openpif_params_pkg.sv:280`
- **性能目标**：TSMC N6 工艺，签核约束 2.5 GHz（period 0.400 ns，SDC `designs/sdc/openpif_core_signoff_0p4.sdc`；五角 setup 主/额外=`ss`/`ss_lv`、hold 主/额外=`ff`/`ff_hv`，PT 四组 `summary.tsv` WNS≥0/TNS=0/viol_endpoints=0 + `PT_EXIT=0` + `hold_viol=0` + `check_timing`，pre-layout 无 SPEF 非 final signoff，SRAM blackbox 真宏时序与全角 closure 仍 OPEN）；6.0 DMIPS/MHz；**SC-1-17 性能硬门 asm10 CoreMark/MHz ≥7.2（i10 cycles≤1,388,889，CRC ok）**；as-built asm10 实测 7.7319（cycles 1,293,342）；旧 S-ELF 9.0/SC-1-11 已 waived，xpack 7.13/asm9 7.47 仅历史。`@spec-ref logs/perf/rtl/asm10-main-20261206/coremark.json`、`@spec-ref designs/sdc/openpif_core_signoff_0p4.sdc:1-2`

## 2. Use Cases & Integration Context

### 2.1 集成场景

| UC ID | Use Case | Target System | KPI |
|---|---|---|---|
| UC-01 | 边缘服务器 / 计算卡：4 核 SMP，Linux 用户态负载 | 多 cluster SoC | CoreMark/MHz ≥7.2（SC-1-17 asm10）；4 核 ≥2 GHz |
| UC-02 | 机器视觉 / 视频监控：矢量 int8 推理前处理 | 单 cluster SoC + NPU | int8 矢量 ≥512 GOPS（4 核 2 GHz） |
| UC-03 | 自动驾驶 / 移动终端：REE 与 TEE 双域隔离 | 带 TEE OS 的 SoC | Zone 隔离 + 安全中断路由 |
| UC-04 | 5G 基站：低延迟外设访问与确定性中断 | 多 cluster 基站 SoC | LLP 独立通路；1023 中断源；64 位系统计时器 |
| UC-05 | SoC 集成：DMA 与 CPU 缓存一致性 | 带外部 DMA 的 SoC | DCP 128 bit，读写各 8 并发 |

### 2.2 用户故事

| Story ID | Actor | Action | Benefit |
|---|---|---|---|
| US-01 | SoC 集成工程师 | 按配置参数表选择核数 / cache 容量 / 总线协议 | 同一 RTL 覆盖 1~4 核与 AXI/ACE 两种形态 |
| US-02 | 系统软件工程师 | 通过 CLINT/PLIC 与 Sstc 管理中断和计时器 | 与 RISC-V 标准软件栈兼容 |
| US-03 | 安全固件工程师 | 在 M 模式切换 Zone 并重配 PMP | REE/TEE 强隔离，共享内存受控 |
| US-04 | 调试工程师 | 单 JTAG 端口调试多 cluster | 降低多核调试布线复杂度 |

## 3. Functional Requirements

### 3.0 核实现与需求归属

本 IP 的 as-built 核实现只有一个：`openpif_core`（`rtl/core/openpif_core_top.sv`，14 级、6 宽、乱序发射/乱序完成/按序退休）。`rtl/` 中**不存在** `openpif_core_ooo`；`prd_ooo.md` 描述的是独立的目标档需求（域 `REQ-OOO-*`），在本文件之外维护，两文共用同一编号空间与同一份追溯矩阵。

> as-built 说明：§3.1–§3.12 全部需求的实现主体是 `openpif_core` + `openpif_cluster` + 可选 `openpif_soc`；「按序核/乱序核」二分是 0.2.0 及以前的口径，已与 RTL 不符。

### 3.1 指令集架构

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-ISA-001 | 实现 RV64I 基础整数指令集 | 63 条，11 类 | ACT + sim |
| REQ-ISA-002 | 实现 RV64M 乘除法 | 13 条 | ACT |
| REQ-ISA-003 | 实现 RV64A 原子指令 | 22 条（LR/SC 各 2 + AMO 18） | ACT + sim |
| REQ-ISA-004 | 实现 RV64F 单精度浮点 | 30 条（运算 9 + 符号注入 3 + 传送 2 + 比较 5 + 转换 8 + 访存 2 + 分类 1） | ACT + sim |
| REQ-ISA-005 | 实现 RV64D 双精度浮点 | 以 RV64FD 为目标；D 指令编码与语义按 RISC-V 标准 | sim |
| REQ-ISA-006 | 实现 RV64C 压缩指令 | 37 条 | ACT |
| REQ-ISA-007 | 实现厂商扩展指令 | as-built 6 子集已实现：算术（`addsl` 等）/位操作（`rev/revw/ff0/ff1/tst/tstnbz/ext/extu/srri/srriw`）/内存访问（`ldd/sdd/lwd/swd/lwud`、MemIdx、`flrw` 族）/Cache（`th.*cache.*`）/多核同步（`sync/sync.s`）/半精度浮点；**协处理器 CPX0–CPX10 未实现**（custom-1 保持非法）。逐条清单见 `rtl/decode/openpif_decode_pkg.sv` | sim |
| REQ-ISA-008 | 仅支持小端 | 不支持大端 | sim |
| REQ-ISA-009 | 架构寄存器规格 | GPR 32×64（x0 硬绑 0）、FPR 32×64、VR 32×128 `@spec-ref rtl/common/openpif_params_pkg.sv:250-253` | review + sim |
| REQ-ISA-010 | `misa` 只读 | as-built = **0x8000_0000_0034_112f**（I/M/A/F/D/C/B + S/U/V；X=0）；写无效。B 已交付（Zba/Zbb/Zbc/Zbs），V 默认置位（`ENABLE_RVV=1`）。`@spec-ref rtl/common/openpif_params_pkg.sv:311-312` | sim |
| REQ-ISA-011 | 浮点数据布局约束 | 单精度占低 32 位、高 32 位必须全 1；半精度占低 16 位、高 48 位必须全 1 | sim |
| REQ-ISA-012 | 扩展使能互斥 | CUSTISAEE 与 COPINSTEE 硬件互斥；算术/位操作/内存访问类要求 CUSTISAEE=1 且 COPINSTEE=0 | sim |
| REQ-ISA-013 | 版本符合 Zicsr / Zifencei | 均为 2.0 | ACT |
| REQ-ISA-014 | 版本符合 Sstc / Sscofpmf | Sstc 0.5.4-3f9ed34；Sscofpmf 支持 | sim |
| REQ-ISA-015 | 版本符合 Svnapot / Svpbmt / Svinval | Svnapot 1.0（仅 64 KiB 编码）与 Svpbmt 1.0 已实现 `@spec-ref rtl/mmu/openpif_mmu_pkg.sv:48-54,100-102`；**Svinval 未实现**（无 `sinval.vma`/`sfence.w.inval` 译码） | sim |
| REQ-ISA-016 | 版本符合 Zicbom / Zicboz / Zicbop | `cbo.inval/clean/flush/zero` 已译码执行 `@spec-ref rtl/decode/openpif_decode_pkg.sv:1449-1455`；Zicbop 预取提示按 hint 处理 | sim |
| REQ-ISA-017 | 版本符合 Zfh / Zfa / bfloat16 | Zfh 1.0（`ENABLE_ZFH=1`）；Zfa；bfloat16：FPU 含 BF16 格式数据通路 `@spec-ref rtl/fpu/pkg/openpif_fpu_pkg.sv:143-180`、`@spec-ref rtl/common/openpif_params_pkg.sv:209` | ACT |
| REQ-ISA-018 | 版本符合位操作扩展 | 实现 Zba / Zbb / Zbc / Zbs；编码与语义按 RISC-V Bit-Manip 1.0.0-38-g865e7a7；B 已交付，`misa.B=1`（R-11 关闭）`@spec-ref rtl/common/openpif_params_pkg.sv:311` | ACT |
| REQ-ISA-019 | 版本符合密码学扩展 | Zbkc（`clmul/clmulh/clmulr`）/ Zkt 支持；Zkt 延时固定（MXSTATUS.ZKTE=1 只读）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:296-297` | sim |
| REQ-ISA-020 | 版本符合 Zawrs / ZiCond / Zihintpause / Zihintntl | ZiCond 1.0 已实现（`czero.eqz/nez`）`@spec-ref rtl/decode/openpif_decode_pkg.sv:1293`；Zihintpause/Zihintntl 按 hint；**Zawrs（`wrs.nto/sto`）未实现** | sim |
| REQ-ISA-021 | Zc 代码压缩扩展 | as-built：Zca/Zcb/Zcd 支持（`ENABLE_ZC=1` 默认，置 0 时 Zcb 编码非法）；Zcf/Zcmp/Zcmt 不实现 `@spec-ref rtl/common/openpif_params_pkg.sv:212-216`，R-01 关闭 | review |

### 3.2 流水线与执行

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-CORE-001 | 流水级数 | 14 级（`F1`–`W1`）`@spec-ref spec/design/architecture.md:223`；宽度常量见 `@spec-ref rtl/common/openpif_params_pkg.sv:23-29` | review |
| REQ-CORE-002 | 译码 / 执行宽度 | 每周期译码/rename/dispatch 6 条；发射口 8 个（3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU + 2 AGU）`@spec-ref rtl/common/openpif_params_pkg.sv:25,40,75` | sim |
| REQ-CORE-003 | 执行模型 | 按序取指、乱序发射、乱序完成、按序退休 | sim |
| REQ-CORE-004 | 退休宽度 | 每时钟周期 6 条 `@spec-ref rtl/common/openpif_params_pkg.sv:29`、`@spec-ref rtl/cluster/openpif_cluster.sv:165` | sim |
| REQ-CORE-005 | 取指宽度 | 64 B/cycle（4×16 B bank），每拍最多 12 条入 ibuf `@spec-ref rtl/common/openpif_params_pkg.sv:23-24` | sim |
| REQ-CORE-006 | 条件分支预测器 | TAGE：4 张 tagged 表（历史 8/16/32/64）+ T0 基表，约 120 Kbit；无 BI-MODE BHT `@spec-ref rtl/common/openpif_params_pkg.sv:198` | sim |
| REQ-CORE-007 | 分支目标缓存器 | BTB 4096 项 2 路 + uBTB 256 项 `@spec-ref rtl/common/openpif_params_pkg.sv:196-197` | sim |
| REQ-CORE-008 | 返回地址栈 | 32 层 `@spec-ref rtl/common/openpif_params_pkg.sv:200` | sim |
| REQ-CORE-009 | 间接跳转预测器 | ITTAGE 256 表项 `@spec-ref rtl/common/openpif_params_pkg.sv:199` | sim |
| REQ-CORE-010 | 快速跳转目标预测器 | 4 项全相联跳转对缓存，F1 组合命中，减少 ≥1 周期损失 `@spec-ref rtl/bpu/openpif_fastjump.sv:1-5` | sim |
| REQ-CORE-011 | 寄存器重命名 | 基于物理寄存器；支持 0 延时 move | sim |
| REQ-CORE-012 | 访存发射 | LSU 入口 2 load + 2 store、全乱序；as-built 受理速率 load ≤1 条/拍、store ≤0.25 条/拍（D-27 实测）`@spec-ref spec/design/architecture.md:220`、`@spec-ref rtl/common/openpif_params_pkg.sv:93-94` | sim |
| REQ-CORE-013 | 总线并发与写合并 | 读/写各 8 笔并发 `@spec-ref rtl/common/openpif_params_pkg.sv:342-343`；**写合并未实现**（逐笔 W beat 发送，见 GAP-05） | sim |
| REQ-CORE-014 | 数据预取 | **8 通道 stride 数据预取未实现**；L2 仅提供下一行预取（IPRF/TPRF/L2PLD）`@spec-ref rtl/l2/openpif_l2_prefetch.sv:1-6`，见 GAP-06 | sim |
| REQ-CORE-015 | 短循环缓存 | 512 B / 128 uop，命中时关闭 I-Cache/BPU 访问 `@spec-ref rtl/common/openpif_params_pkg.sv:201-202` | sim |
| REQ-CORE-016 | 精确异常 | 异常在指令退休时响应；异常指令退休前后续指令不得改变 CPU 状态 | sim |
| REQ-CORE-017 | 典型执行延时 | ALU/分支 1；MUL 3；DIV 36（2 拍 start + 32 次 radix-4 + 1 拍 WB）；FDIV/FSQRT 9~30（H/BF/S/D）`@spec-ref rtl/exec/mdu/openpif_mdu_pkg.sv:79-80`、`@spec-ref rtl/fpu/pkg/openpif_fpu_pkg.sv:171-180` | sim |
| REQ-CORE-018 | 非阻塞访存 | 缓存缺失后支持总线并行访问；MSHR D 16 / I 8 `@spec-ref rtl/common/openpif_params_pkg.sv:95-96` | sim |

### 3.3 特权、CSR 与异常

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-CSR-001 | 特权模式 | M / S / U 三态；复位进入 M 模式 | sim |
| REQ-CSR-002 | 标准 CSR 范围 | 全量实现：M 模式（信息/异常配置/异常处理/环境配置/PMP/计数/调试）；S 模式 14 项；U 模式（FP 3 + 计数 3 + 矢量 7）`@spec-ref rtl/csr/openpif_csr.sv:275-310`、`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:142-175` | review |
| REQ-CSR-003 | 厂商扩展 CSR 规模 | as-built **40 项**（M 39 + S 1：scontext），清单见 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:52-155` 与认领表 `@spec-ref rtl/csr/openpif_csr.sv:275-301` | review |
| REQ-CSR-004 | 厂商与版本标识 | mvendorid=0x5B7 `@spec-ref rtl/csr/openpif_csr.sv:660`；marchid/mimpid/mconfigptr 读 0（版本字段未编码，见 GAP-07）`@spec-ref rtl/csr/openpif_csr.sv:662` | sim |
| REQ-CSR-005 | `mstatus` 关键字段 | SIE/MIE/SPIE/MPIE/SPP/MPP/FS/XS/MPRV/SUM/MXR/TVM/TW/TSR/VS/UXL/SXL/SD | sim |
| REQ-CSR-006 | 陷阱入口模式 | mtvec.MODE=0 统一入口；MODE=1 中断入口=Base+4×cause | sim |
| REQ-CSR-007 | 异常/中断委托 | medeleg 低 16 bit；mideleg 支持 5 类可降级中断 | sim |
| REQ-CSR-008 | 同步异常覆盖 | 必须支持 13 类：1/2/3/4/5/6/7/8/9/11/12/13/15 | ACT + sim |
| REQ-CSR-009 | 中断类型覆盖 | 必须支持 8 类：1/3/5/7/9/11/13/16 | sim |
| REQ-CSR-010 | 中断优先级 | 13 级：L1 ECC > M 外部 > M 软件 > M 计时器 > S 外部 > S 软件 > S 计时器 > PMU 溢出 > 各降级版本 | sim |
| REQ-CSR-011 | 中断嵌套 | 无硬件自动嵌套；MIE/MPIE 单层保存恢复 | sim |
| REQ-CSR-012 | 有效特权宽度 | mstatus.SXL/UXL 只读固定 2（64 位）；as-built **仅 Sv39（VA 39）/Sv48（VA 48）**，无 32 bit U 模式虚拟地址模式 `@spec-ref rtl/common/openpif_params_pkg.sv:6-14`（见 GAP-08） | sim |
| REQ-CSR-013 | `mtval` 更新规则 | 访问错误/页错误/非对齐写虚拟地址；非法指令写指令码；断点/环境调用写 0 `@spec-ref rtl/csr/openpif_trap.sv:18-23` | sim |
| REQ-CSR-014 | `mstatus.TVM/TW/TSR` | TVM=1 时 S 模式访问 satp/sfence 非法；TW=1 时 S 模式 wfi 非法；TSR=1 时 S 模式 sret 非法 `@spec-ref rtl/csr/openpif_csr.sv:484-503` | sim |
| REQ-CSR-015 | TEE 相关扩展 CSR | mzoneid / mllcpid / mllwp / mcper 已实现 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:91-104`；**msbepa / msbepa2 未实现**（仅 pkg 常量，见 GAP-09） | sim |

### 3.4 内存模型与地址转换

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-MM-001 | 内存一致性模型 | 弱序（Weak Memory Ordering）；同址保序；异址放松；other-multi-copy 原子 | sim + formal |
| REQ-MM-002 | 显式顺序指令 | SYNC / SYNC.S / SYNC.I / SYNC.IS 四个变体 | sim |
| REQ-MM-003 | SYSMAP 地址属性 | 8 段，边界 4 KB 对齐；未命中默认 Device（SO=1） | sim |
| REQ-MM-004 | PTE 内存类型 | PBMT：0=PMA / 1=NC / 2=IO / 3=保留；由 menvcfg.PBMTE 使能 | sim |
| REQ-MM-005 | 分页模式 | SV39 / SV48；VA 39/48 → PA 40/48 `@spec-ref rtl/common/openpif_params_pkg.sv:1-14` | ACT + sim |
| REQ-MM-006 | TLB 结构 | I-uTLB **32 项全相联** + D-uTLB **48 项全相联** + jTLB **1024 项 8 路组相联**，2 个并行 page walker `@spec-ref rtl/common/openpif_params_pkg.sv:189-192`、`@spec-ref rtl/mmu/openpif_mmu_pkg.sv:39-41` | review |
| REQ-MM-007 | TLB 页大小 | uTLB/jTLB 混合支持 4 KB / 2 MB / 1 GB `@spec-ref rtl/mmu/openpif_mmu_pkg.sv:14` | sim |
| REQ-MM-008 | TLB 命中延时 | uTLB 命中当拍；jTLB 命中 3 周期 `@spec-ref spec/design/microarch/frontend.md:263-268` | sim |
| REQ-MM-009 | NAPOT 大页 | 仅 64 KiB 连续区（pte.napot=4）；其他编码 page fault `@spec-ref rtl/mmu/openpif_ptw.sv:34,142-143`、`@spec-ref rtl/mmu/openpif_mmu_pkg.sv:48-54` | sim |
| REQ-MM-010 | 权限检查 | PMP 与 PTE 的 R/W/X 取最小权限；PTE A/D/U/G/RSW 语义按 RISC-V 特权规范 | sim |
| REQ-MM-011 | PMP 规格 | as-built 固定 **16 项**（`PMP_ENTRIES` 包参数，改 8/32/64 需改 pkg）；粒度 **4 KB**（G=10）；OFF/TOR/NAPOT；不支持 NA4；L 位锁；ePMP（mseccfg）已实现、无独立使能开关 `@spec-ref rtl/common/openpif_params_pkg.sv:193`、`@spec-ref rtl/csr/openpif_pmp.sv:13,43,48,94-97` | sim |
| REQ-MM-012 | PMP 寄存器 | 每项 8 bit 配置 + 64 bit 地址；pmpcfg 8 项/寄存器；仅 M 模式可访问 | sim |
| REQ-MM-013 | 非对齐访问 | MXSTATUS.MM=1 时仅在 SO=0 区硬件处理非对齐；默认 1 | sim |
| REQ-MM-014 | 页表遍历 | SV39 3 级 / SV48 4 级；PTE 64 bit 格式；遍历入口需 PMP 读权限 | sim |
| REQ-MM-015 | TLB 失效与保护 | SFENCE.VMA；jTLB 校验错误按 miss 处理并重新遍历 | sim |

### 3.5 Cache 与存储子系统

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-MEM-001 | L1 I-Cache 组织 | **64 KB，8 路，64 B 行，VIPT**，路预测 + 轮转替换，64 B/拍（4 bank × 128 bit）`@spec-ref rtl/common/openpif_params_pkg.sv:124-129`、`@spec-ref rtl/mem/openpif_sram_l1i_data.sv:2` | sim |
| REQ-MEM-002 | L1 I-Cache 校验 | 可选奇偶校验；tag 28 bit / data 32 bit 粒度 `@spec-ref rtl/mem/openpif_sram_l1i_tagw.sv:16`、`@spec-ref rtl/mem/openpif_sram_l1i_data.sv:14` | sim |
| REQ-MEM-003 | L1 D-Cache 组织 | **64 KB，8 路，64 B 行，VIPT**，每组 3 bit 轮转选 victim；读 2×128 bit / 写 2×128 bit（256 bit）`@spec-ref rtl/common/openpif_params_pkg.sv:131-136`、`@spec-ref rtl/lsu/openpif_l1d.sv:1-8` | sim |
| REQ-MEM-004 | L1 D-Cache 写策略 | 写回-写分配 + 写回-写不分配；任意字节掩码；自适应写分配（MHINT.AMR）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:266-269` | sim |
| REQ-MEM-005 | L1 D-Cache ECC | SEC-DED：32 bit 数据 + 7 bit 校验；1 bit 纠错、2 bit 检错并上报 MCIP（cause 16）`@spec-ref rtl/lsu/openpif_l1d_ecc.sv:1-13`、`@spec-ref rtl/core/openpif_core_top.sv:5079-5082` | sim |
| REQ-MEM-006 | L2 组织 | **1 MB**（默认）/ 16 路 / 64 B 行 / PIPT / FIFO，2 bank × 512 组 `@spec-ref rtl/common/openpif_params_pkg.sv:182-184`、`@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:107-110` | sim |
| REQ-MEM-007 | L2 包含关系 | as-built **非包含**：无 back-invalidate 通路，L2 只做 snoop filter；「对 L1D 严格 Inclusive」未实现（见 GAP-10）`@spec-ref spec/design/architecture.md:214`、`@spec-ref rtl/l2/openpif_l2_coh_dir.sv:19-24` | sim |
| REQ-MEM-008 | L2 流水与带宽 | 2 bank（按 PA[6]），2 请求/周期，4×128 bit 微块，1024 bit/周期 `@spec-ref rtl/l2/openpif_l2_data_bank.sv:1-4`、`@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:108` | sim |
| REQ-MEM-009 | L2 RAM 延时 | as-built 固定 `L2_TAG_LAT=2`、`L2_DATA_LAT=3`、TAG/DATA setup=1，accept→rsp **10 拍**；改延时须改 pkg 常量（无运行期档位）`@spec-ref rtl/common/openpif_params_pkg.sv:315-318`、`@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:91-97` | sim |
| REQ-MEM-010 | L2 ECC | 默认开启（`MCCR2.ECCEN=1`）；1 bit 纠错、2 bit 检错并上报；TAG/DATA/Dirty 分别编码 `@spec-ref rtl/common/openpif_params_pkg.sv:321` | sim |
| REQ-MEM-011 | L2 预取 | as-built 仅**下一行预取**（IPRF/TPRF/L2PLD，`pf_en` 开关）；无 0/1/2/3 条档位、无 TLB 预取（见 GAP-11）`@spec-ref rtl/l2/openpif_l2_prefetch.sv:1-14` | sim |
| REQ-MEM-012 | L2 partition 与 flush | **partition（MCCR2.PAE）未实现**；cluster 下电时 flush_req/done 四相握手已实现（见 GAP-12）`@spec-ref rtl/cluster/openpif_cluster_lpm_tee.sv:86-100` | sim |
| REQ-MEM-013 | 一致性协议 | as-built：簇内 CIU 目录（snoop filter，MSI 语义）存在但**未在 cluster 例化**；L2 外部 AC/CR/CD 为 Phase-1 骨架（`COH_EN=0`）；MESI 与 DVM 外部广播未实现（见 GAP-13）`@spec-ref rtl/ciu/openpif_ciu_top.sv:1-25`、`@spec-ref rtl/bus/openpif_bus_ace_snoop.sv:16-19` | sim |
| REQ-MEM-014 | 独占访问监测 | 每核 1 个本地 reservation（8 B 粒度**字节集合包含**判定）+ AXI exclusive（EXOKAY）系统监视；**无 L2 全局 monitor**，SC 判据不是「地址与 size 完全匹配」（见 GAP-14）`@spec-ref rtl/lsu/openpif_amo.sv:8-11,44-56` | sim |
| REQ-MEM-015 | Cache 维护指令 | 21 条 `th.*cache.*` 译码，其中 18 条真实执行面：I 侧 4 + D 侧整表 3 + D 侧按行 8 + L2 整表 3 `@spec-ref rtl/decode/openpif_decode_pkg.sv:657`、`@spec-ref spec/design/architecture.md:203-216` | sim |
| REQ-MEM-016 | 复位后 cache 状态 | L1 自动无效化；`MHCR` 复位值 0x11FF 即开 cache/预测（PRD 旧口径「默认关闭」已过时）；L2 后台 INIT 自动无效化后开启，`init_disable` 可跳过 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:302-305`、`@spec-ref rtl/l2/openpif_l2.sv:40-42` | sim |
| REQ-MEM-017 | Cache 控制寄存器 | mhcr / mcor / mcins / mcindex / mcdata0-1 / mccr2 / mcer2 / meicr / meicr2 已实现；**无 shcr / scer**；mcer（0x7C8）与 sysmap0 地址冲突（I-248，见 GAP-15）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:72-84`、`@spec-ref rtl/mmu/openpif_sysmap.sv:11` | sim |
| REQ-MEM-018 | L2 ECC 中断号 | as-built 走核内 MCIP（cause 16），不占 PLIC 源；PLIC 源 1 仅为「预留给 L2 ECC」约定、未接线 `@spec-ref rtl/core/openpif_core_top.sv:5079-5082`、`@spec-ref rtl/soc/openpif_soc.sv:59` | review |

### 3.6 矢量计算

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-VEC-001 | 矢量架构 | RVV 1.0，VLEN=128，32 个矢量寄存器 `@spec-ref rtl/common/openpif_params_pkg.sv:250-253` | sim |
| REQ-VEC-002 | 分组与元素宽度 | LMUL=1/2/4/8；SEW=8/16/32/64（ELEN=64）`@spec-ref rtl/common/openpif_params_pkg.sv:251-252` | sim |
| REQ-VEC-003 | 数据类型 | 整型 INT8/16/32/64；浮点 BF16/FP16/FP32（FPU 生成器含 bf 通路）`@spec-ref rtl/gen/Pif_fp_madd_dr/bf/cfg.json` | sim |
| REQ-VEC-004 | 矢量 CSR | 7 个：vstart/vxsat/vxrm/vcsr/vl/vtype/vlenb `@spec-ref rtl/vector/openpif_vec_ctrl.sv:155-170` | sim |
| REQ-VEC-005 | vstart 约束 | 运算类要求 vstart=0；仅矢量 store 支持非 0；每条指令后清零 | sim |
| REQ-VEC-006 | 矢量异常边界 | 仅矢量 load 可触发异常；运算/store 不触发（store 忽略 BRESP 错误） | sim |
| REQ-VEC-007 | 矢量流水线 | as-built 1 个向量发射口（P8 / `IQ_P_VEC`），运算与访存共用；组请求宽度 16 B（VLEN/8），跨窗由 LSU 拆拍 `@spec-ref rtl/common/openpif_params_pkg.sv:240-260` | review |
| REQ-VEC-008 | 矢量算力 | 4 核 2 GHz 理论峰值：512 GOPS@int8、256 GFlops@FP16（未做 4 核实测） | sim |
| REQ-VEC-009 | 矢量版本 | 统一按 V 1.0 实现（R-03 关闭）`@spec-ref rtl/common/openpif_params_pkg.sv:219-231` | review |

### 3.7 中断控制器

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-PIC-001 | CLINT 地址空间 | 64 KB；仅字对齐访问；hart 1~256（MSIP/SSIP 各 256 项字阵列）`@spec-ref rtl/pic/openpif_pic_clint.sv:41,74-79` | sim |
| REQ-PIC-002 | CLINT 寄存器映射 | CLINT 基址默认 **0x0200_0000**（`CLINT_BASE`）；偏移 MSIP=+0x0000+4n；MTIMECMP=+0x4000+8n；MTIME=+0xBFF8；SSIP=+0xC000+4n；STIMECMP=+0xD000+8n；STIME=+0xFFF8 `@spec-ref rtl/pic/openpif_pic_clint.sv:68-77`、`@spec-ref rtl/pic/openpif_pic_top.sv:52` | sim |
| REQ-PIC-003 | 系统计时器 | as-built 默认 **外部输入** `mtime_i`（`MTIME_INTERNAL=0`）；内部计时器为可选参数；64 位、不可写 `@spec-ref rtl/pic/openpif_pic_top.sv:55` | sim |
| REQ-PIC-004 | 计时器中断条件 | 比较值 ≤ 计数值时触发；各核私有比较寄存器 | sim |
| REQ-PIC-005 | PLIC 中断源 | `N_SRC` 默认 1024（有效源 ID 1~1023）；支持电平与脉冲；5 bit 优先级寄存器，可编程值 0~31 `@spec-ref rtl/pic/openpif_pic_plic.sv:60,113,460` | sim |
| REQ-PIC-006 | PLIC 仲裁规则 | M 模式优先于 S 模式；同优先级中断 ID 小者优先；claim/complete 流程 | sim |
| REQ-PIC-007 | PLIC 地址空间 | 寄存器组 PRIO/IP/IE/CTRL/TH/CLAIM；as-built 空间 **4 MB**（`PLIC_SIZE`），非 64/128 MB `@spec-ref rtl/soc/openpif_soc.sv:43`、`@spec-ref rtl/pic/openpif_pic_top.sv:53` | review |
| REQ-PIC-008 | 中断分组 | 每核 2 个 PLIC 上下文（M/S），共 `2×N_CORES`；`TEE_EXT=1` 时增加安全位图/hart 掩码窗口 `@spec-ref rtl/pic/openpif_pic_plic.sv:90,105-108` | sim |
| REQ-PIC-009 | 多 cluster 中断分发 | **未实现**：无多 cluster 互连，中断出口为每核 6 根离散线（见 GAP-16）`@spec-ref rtl/cluster/openpif_cluster.sv:111-118` | sim |

### 3.8 安全设计

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-SEC-001 | TEE Zone 隔离 | as-built 提供执行（mdbgen/zdbgen 调试鉴权）、内存（PMP + 访问属性）、外设/I-O（`openpif_zone_auth` 总线鉴权）门控；四维隔离由 TF 组合配置，RTL 不内建 Zone 调度 | sim |
| REQ-SEC-002 | Zone 切换 | 由 M 模式可信固件（TF）切换；切换时占用整核并更新域标识 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:91-93` | sim |
| REQ-SEC-003 | Zone 内存保护 | **未实现按 Zone 多套 PMP**：RTL 只有单套 16 项 PMP，Zone 切换由 TF 重写同一套配置（见 GAP-17）`@spec-ref rtl/csr/openpif_pmp.sv:43` | sim |
| REQ-SEC-004 | 总线主设备保护 | RTL **内置**可选 IOPMP（`rtl/soc/iopmp/`，`IOPMP_EN=0` 默认）过滤系统主口；DCP 从口后端直连 L2 CIU，未经过 IOPMP（与「DCP 不内建保护」一致，但「IOPMP 外置」表述已过时，见 GAP-32）`@spec-ref rtl/soc/openpif_soc.sv:55-63` | review + sim |
| REQ-SEC-005 | Cache 访问保护 | 任何 cache 访问先经 PMP 检查；一致性流量同样受 PMP 约束 | sim |
| REQ-SEC-006 | 安全中断 | 机器模式中断源仅 M 响应；S 模式中断源按 delegation 分发；降级后 M 模式不响应 | sim |
| REQ-SEC-007 | 安全调试 | 关闭安全调试时忽略同步/异步/内部断点请求，EBREAK 按 nop 处理 | sim |
| REQ-SEC-008 | 密码与随机数 | 本 IP 不提供 TRNG / 加解密引擎 / 密钥存储，属 SoC 职责 | review |

### 3.9 调试

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-DBG-001 | 调试标准 | RISC-V External Debug 0.13.2；5 线 JTAG；多 cluster 单端口 | sim |
| REQ-DBG-002 | 断点资源 | **未实现**：`N_TRIG=4` 固定；仅有寄存器面，无触发器引擎/触发链（见 GAP-18）`@spec-ref rtl/common/openpif_params_pkg.sv:281`、`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:414-420` | sim |
| REQ-DBG-003 | Trigger 类型与匹配 | **未实现**：tdata1-3 仅全宽存储，无 PC/指令码/访存地址/数据匹配逻辑（见 GAP-19）`@spec-ref rtl/csr/openpif_csr.sv:1026-1031` | sim |
| REQ-DBG-004 | Abstract command | 仅支持 CSR 与 GPR 读写；内存访问经 program buffer 或 system bus | sim |
| REQ-DBG-005 | System Bus Access | **未实现**（`sbcs` 读 0，无 SBA）；该能力在 PRD 中为可选，as-built 选择不做 `@spec-ref rtl/debug/openpif_dm.sv:16,204` | sim |
| REQ-DBG-006 | 厂商扩展调试寄存器 | ITR 0x1F、CUSTOMCS 0x70、CUSTOMCMD 0x71、COMPID 0x7F；CUSTOMBUF 8 个未实现 | sim |
| REQ-DBG-007 | 同步/异步调试 | haltreq 同步进入（当前指令退休后）；CUSTOMCMD.type=0 异步立即进入 | sim |
| REQ-DBG-008 | 调试基础能力 | 软断点、单步/多步、程序快速下载、复位后进调试、JTAG 热插拔 | sim |

### 3.10 性能监测单元

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-PMU-001 | 计数器资源 | `hpmcounter3~10`（**8 个**）64 位；11~31 架构存在但硬连 0 `@spec-ref rtl/common/openpif_params_pkg.sv:280` | sim |
| REQ-PMU-002 | 事件集 | 事件号 `0x02~0x3E`：0x02~0x2B 沿用手册表 15.9 可驱动集，0x2B~0x3E 为本实现扩展（FE 事件等）；`evt_o` 64 bit 位图 `@spec-ref rtl/core/openpif_pmu_evt_pkg.sv:1-35` | sim |
| REQ-PMU-003 | 溢出中断 | 向量 13（LCOFI）；mhpmevent 含 OF/MINH/SINH/UINH 过滤位 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:62-71` | sim |
| REQ-PMU-004 | 计数控制寄存器 | mcountinhibit、mcounterwen、mcounteren、scounteren、scountovf 已实现；**无 scountinhibit**（见 GAP-20）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:42-60` | sim |
| REQ-PMU-005 | 触发寄存器 | MHPMCR/MHPMSR/MHPMER（M 态）与 TRIGGER/STOP、START/END 两种模式；**无 SHPMSR/SHPMER**（见 GAP-21）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:57-60` | sim |
| REQ-PMU-006 | Sscofpmf 支持 | scountovf、MINH/SINH/UINH 过滤已实现；mhpmevent 事件号为 **6 bit**（0~63），非 8 bit `@spec-ref rtl/core/openpif_pmu_evt_pkg.sv:3` | sim |

### 3.11 功耗管理

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-PM-001 | 电源域划分 | 最多 6 个：PD_CORE×4、PD_TDT×1、PD_CPU×1（含 L2） | review |
| REQ-PM-002 | 低功耗模式 | 4 种：正常、核 WFI、单核下电、cluster 下电（另有整体下电简化流程） | sim |
| REQ-PM-003 | WFI 行为 | 进入时 lpmd_b=2'b00；中断/复位/调试请求退出；snoop 处理后不回退出 | sim |
| REQ-PM-004 | 单核下电 | 核侧 8 步 + 系统侧 5 步；下电后仅复位可重启；重启 7 步 | sim |
| REQ-PM-005 | Cluster 下电 | 主核 8 步 + 系统侧 13 步；L2 flush 四相握手；DCP 静默后等 no_op | sim |
| REQ-PM-006 | 整体下电简化流程 | 系统前置 2 步 + 核 7 步 + 系统后续 9 步 | sim |
| REQ-PM-007 | 低功耗寄存器变化 | MRMR 删除（0x7C6 读 0/写无效）；**无 MSMPR**；MRVBR（0x7C7）只读 0x8000_0000 `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:54,83`、`@spec-ref rtl/csr/openpif_csr.sv:631` | sim |
| REQ-PM-008 | 低功耗接口信号 | lpmd_b[1:0]、no_op、l2cache_flush_req/done、iso_en 已实现；**dm_core_unavail[x]、clamp 无端口**（见 GAP-22）`@spec-ref rtl/cluster/openpif_cluster_lpm_tee.sv:85-100` | review |

### 3.12 协处理器接口

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-COP-001 | 指令编码空间 | **as-built 未实现**：CPX0–CPX10 的 custom-1（0x2B）空间保持非法；custom-2 被自研 `th.fma.acc` 占用（见 GAP-23）`@spec-ref rtl/decode/openpif_decode_pkg.sv:2152-2158` | sim |
| REQ-COP-002 | 通道与握手 | **未实现**：无 cpx_req/cpx_rsp 端口与 valid/ready 协议（见 GAP-24） | sim |
| REQ-COP-003 | 源操作数上限 | **未实现**（无协处理器接口） | sim |
| REQ-COP-004 | 矢量参数约定 | **未实现**（无协处理器接口） | sim |
| REQ-COP-005 | 发送与退休 | **未实现**（无协处理器接口） | sim |
| REQ-COP-006 | 回写约束 | **未实现**（无协处理器接口） | sim |
| REQ-COP-007 | 互联场景 | **未实现**（无协处理器接口） | review |

## 4. Interface Requirements

### 4.1 主设备接口（AXI / ACE）

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-INTF-001 | 主接口协议与位宽 | as-built 默认 **ACE-lite**（`BUS_BUSTYPE=1`），`QY_BUS_AXI4` 切纯 AXI4；数据 128 bit `@spec-ref rtl/common/openpif_params_pkg.sv:335-340`、`@spec-ref rtl/bus/pkg/openpif_bus_pkg.sv:104` | sim |
| REQ-INTF-002 | 主接口地址位宽 | **PA 40 / 48 二选一**（`PA_W`）；无 44 bit 档 `@spec-ref rtl/common/openpif_params_pkg.sv:1-5` | sim |
| REQ-INTF-003 | 主接口 ID | 默认 **4 bit**（`BUS_ID_W=4`），可配 8；SoC 不得依赖具体编码 `@spec-ref rtl/common/openpif_params_pkg.sv:322` | review |
| REQ-INTF-004 | 主接口 outstanding | 每核读 **8**、写 **8**（`BUS_RD_OSTD`/`BUS_WR_OSTD`）；同一 ID 同时只允许 1 个未完成 burst `@spec-ref rtl/common/openpif_params_pkg.sv:342-343`、`@spec-ref rtl/bus/openpif_bus_axi_master.sv:5-7` | sim |
| REQ-INTF-005 | 主接口传输子集 | BURST 仅 INCR（WRAP4 需 `WRAP4_EN=1`）；LEN 0/3；**AxSIZE 固定 16 B**（3'b100）；ARLOCK/AWLOCK 支持 exclusive `@spec-ref rtl/bus/openpif_bus_axi_master.sv:196-218` | sim |
| REQ-INTF-006 | 主接口响应 | OKAY/EXOKAY/SLVERR/DECERR；读错误报异常，写错误忽略 | sim |
| REQ-INTF-007 | ACE 事务族 | as-built 仅 ACE-lite：ARSNOOP/AWSNOOP 使用 6 类值集 + `4'b1111` DVM 保留；**无完整 ACE 事务族 / DVM 消息外部通道**（见 GAP-25）`@spec-ref rtl/bus/pkg/openpif_bus_pkg.sv:111-124` | sim |
| REQ-INTF-008 | 主接口时钟比 | 系统时钟:CPU 时钟支持 1:1~1:8（`BUS_CLK_RATIO` 默认 1 旁路）`@spec-ref rtl/common/openpif_params_pkg.sv:346` | sim |
| REQ-INTF-009 | ACE 通道信号 | **未引出** AC/CR/CD 端口：仅 L2 内部 `COH_EN=1` 时例化 Phase-1 骨架（见 GAP-26）`@spec-ref rtl/l2/openpif_l2_top.sv:616-640` | sim |

### 4.2 设备一致性接口（DCP）

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-INTF-010 | DCP 协议与位宽 | AXI4 从接口；128 bit；地址 40/48；ID 5 bit | sim |
| REQ-INTF-011 | DCP 并发能力 | 读、写各 8 个并发传输 | sim |
| REQ-INTF-012 | DCP 传输约束 | 仅 INCR、LEN 0/3；AxSIZE 固定 128 bit；AxCACHE 限 4'b1111/1011/0111；不支持 exclusive | sim |
| REQ-INTF-013 | DCP 响应与分配 | 仅 OKAY/SLVERR；读/写 L2 分配按 ARCACHE/AWCACHE 三档 | sim |

### 4.3 低延时外设接口（LLP）

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-INTF-014 | LLP 协议与位宽 | **as-built 未实现**：无 LLP 端口（soc 注释「core 无对应端口，不引出」）；`LLP_RD/WR_OSTD` 为未消费参数（见 GAP-27）`@spec-ref rtl/soc/openpif_soc.sv:29` | sim |
| REQ-INTF-015 | LLP outstanding | **未实现**（无 LLP 端口） | sim |
| REQ-INTF-016 | LLP 时钟比 | **未实现**（无 LLP 端口） | sim |
| REQ-INTF-017 | LLP 传输能力 | **未实现**（无 LLP 端口） | sim |

### 4.4 调试、中断与时钟复位

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-INTF-018 | 调试物理接口 | 5 线 JTAG 直连 DTM（tck/trst_n/tms/tdi/tdo）；**无 APB 端口**（`openpif_dmi_apb` 未例化，见 GAP-28）`@spec-ref rtl/cluster/openpif_cluster.sv:99-104` | review |
| REQ-INTF-019 | 外部中断接口 | pic_top：`N_SRC` 默认 1024（可配）、每核 2 上下文、hart 1~256 `@spec-ref rtl/pic/openpif_pic_plic.sv:60,90`、`@spec-ref rtl/pic/openpif_pic_clint.sv:41` | review |
| REQ-INTF-020 | 时钟结构 | 1 个 CPU 主时钟 + 1 个系统时钟；L2 与核同频 `@spec-ref rtl/core/openpif_core_top.sv:119-121` | review |
| REQ-INTF-021 | 复位策略 | 异步置位、同步释放；复位同步器默认 **2 级**（`STAGES` 可配 3）；`rst_n` 低有效 `@spec-ref rtl/common/openpif_rst_sync.sv:18,25` | review |
| REQ-INTF-022 | 接口分类 | 时钟复位、总线、中断、调试、低功耗、DFT、CPU 运行观测 7 类 | review |

## 5. Performance Requirements

| REQ ID | 需求陈述 | min / typ / max | 验证方法 |
| --- | --- | --- | --- |
| REQ-PERF-001 | 主频 @TSMC **N6** | 2.5 / 2.5 / 2.5 GHz（签核 SDC period 0.400 ns；五角 `tt/ss/ss_lv/ff/ff_hv`，setup 主/额外=`ss`/`ss_lv`、hold 主/额外=`ff`/`ff_hv`；PT 四组 WNS≥0/TNS=0/viol_endpoints=0 + `PT_EXIT=0` + `hold_viol=0` + `check_timing`；pre-layout 非 final，全角/SRAM 真宏/PPA OPEN）`@spec-ref designs/sdc/openpif_core_signoff_0p4.sdc:1-2` | synth + PT STA |
| REQ-PERF-002 | CoreMark/MHz（SC-1-17 asm10） | 7.2（min gate，i10 cycles≤1,388,889，CRC ok）/ 7.73（as-built typ/max 7.7319）`@spec-ref logs/perf/rtl/asm10-main-20261206/coremark.json` | boot + sim |
| REQ-PERF-003 | DMIPS/MHz | 5.8 / 6.0 / 6.2（as-built 未实测 Dhrystone） | boot + sim |
| REQ-PERF-004 | 矢量算力 | 512 / 512 / 512 GOPS@int8（4 核 2 GHz 理论峰值） | sim |
| REQ-PERF-005 | 矢量浮点算力 | 256 / 256 / 256 GFlops@FP16（4 核 2 GHz 理论峰值） | sim |
| REQ-PERF-006 | 退休吞吐 | 6 条/周期 `@spec-ref rtl/common/openpif_params_pkg.sv:29` | sim |
| REQ-PERF-007 | 访存吞吐 | 标量入口 2 load + 2 store，as-built 实测受理 load ≤1、store ≤0.25 条/周期；矢量 1 条/周期 `@spec-ref spec/design/architecture.md:220` | sim |
| REQ-PERF-008 | L2 带宽 | 1024 bit/周期；2 请求/周期 `@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:108` | sim |
| REQ-PERF-009 | L1 访问宽度 | I 64 B/拍（4×128 bit）；D 读 2×128 bit / 写 2×128 bit `@spec-ref rtl/lsu/openpif_l1d.sv:1-3`、`@spec-ref rtl/l2/openpif_l2_top.sv:44-49` | sim |
| REQ-PERF-010 | TLB 延迟 | uTLB 当拍；jTLB 3 周期 | sim |
| REQ-PERF-011 | 分支恢复 | as-built mispredict penalty **5 拍**（实测 p50=4 / p90=5）；快速跳转预测 ≥1 周期收益 `@spec-ref rtl/common/openpif_params_pkg.sv:41` | sim |
| REQ-PERF-012 | 典型指令延迟 | ALU 1；MUL 3；DIV 36；FDIV/FSQRT 9~30（H/BF/S/D）`@spec-ref rtl/exec/mdu/openpif_mdu_pkg.sv:79-80`、`@spec-ref rtl/fpu/pkg/openpif_fpu_pkg.sv:171-180` | sim |
| REQ-PERF-013 | L2 RAM 延迟 | as-built 固定 TAG_LAT=2 / DATA_LAT=3 / setup=1，accept→rsp 10 拍（非运行期可配）`@spec-ref rtl/common/openpif_params_pkg.sv:315-318` | sim |

## 6. Power & Area Requirements

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-PWR-001 | 功耗预算 | 以首轮 PD 签核结果为基线，签核上限 = 基线 × 1.10（≥10% margin）；绝对 W 值未定 | PD |
| REQ-PWR-002 | 动态功耗管理 | 实时检测并关断空闲模块；L2 提供全局 ICG；WFI 时关核内全局 ICG | sim + PD |
| REQ-PWR-003 | 漏电目标 | cluster 下电后 PD_CPU/PD_CORE 漏电 ≤ 全开漏电的 5% | PD |
| REQ-PWR-004 | 低功耗意图 | 提供 UPF 参考（power domain + isolation + retention 策略） | review |
| REQ-AREA-001 | 面积预算 | 以首轮综合面积为基线，上限 = 基线 × 1.10；绝对 mm² 待首轮综合后回填 | synth |
| REQ-AREA-002 | SRAM 要求 | 所有 data RAM 必须支持位写使能；形状/时序/面积可按宏单元调整 | review |

用户 2026-11-18 决策 2-01 确认：功耗/面积采用上述相对式预算，绝对 W/mm² 待 PD 首轮后回填。

## 7. Timing & Clock Requirements

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-CLK-001 | 时钟域 | 1 个 CPU 主时钟域 + 1 个系统时钟域（SYS）`@spec-ref rtl/core/openpif_core_top.sv:119-121` | review |
| REQ-CLK-002 | 频率比 | 主接口 1:1~1:8（`BUS_CLK_RATIO` 默认 1 旁路）；**LLP 未实现** | sim |
| REQ-CLK-003 | CDC 处理 | 跨域信号两级同步或异步 FIFO；复位同步器默认 2 级（`STAGES` 可配 3）`@spec-ref rtl/common/openpif_rst_sync.sv:18,25` | review + sim |
| REQ-CLK-004 | L2 RAM 时钟 | **未实现**：L2 TAG/DATA 阵列直接用 `clk_i`，无 2 分频器（见 GAP-29）`@spec-ref rtl/l2/openpif_l2_data_bank.sv:1-11` | review |

## 8. Register Map Requirements

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-REG-001 | CSR 地址空间 | 标准读写 0x000–0x0FF / 0x400–0x4FF / 0xC00–0xCBF；机器自定义 0x7C0–0x7FF、0xFC0–0xFE3；S 自定义 0x5A8/0x5C2；用户自定义 0x800（FXCR）`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:52-180` | review |
| REQ-REG-002 | CLINT 基址 | 64 KB 空间；默认基址 **0x0200_0000**；低 16 位偏移固定（MSIP/MTIMECMP/…），高位由 SoC 决定 `@spec-ref rtl/soc/openpif_soc.sv:42`、`@spec-ref rtl/pic/openpif_pic_clint.sv:68-77` | review |
| REQ-REG-003 | PLIC 地址空间 | as-built **4 MB**（`PLIC_SIZE`），非 64/128 MB `@spec-ref rtl/soc/openpif_soc.sv:43` | review |
| REQ-REG-004 | 调试寄存器映射 | DMI: ITR 0x1F、CUSTOMCS 0x70、CUSTOMCMD 0x71、COMPID 0x7F `@spec-ref rtl/debug/openpif_dm_pkg.sv:25,33-35` | review |
| REQ-REG-005 | CSR 访问权限 | 标准/扩展 CSR 按 CSR 清单的 RO/RW 与特权级执行；越权访问触发非法指令异常 | sim |

## 9. DFT Requirements

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-DFT-001 | 扫描接口 | scan_enable / scan_mode / icg_scan_en / scan_rst_b / dft_clk_rst_b / dft_clk_disable / dft_ram_hold / dft_mcp_hold / dft_clk_sel | review |
| REQ-DFT-002 | MBIST 接口 | mbist_mode / mbist_req / mbist_rst_b（ShareBus）；BIST 期间功能复位绑定 0 | review |
| REQ-DFT-003 | 扫描覆盖率 | ≥99%（项目目标） | synthesis + ATPG |

## 10. Verification Requirements

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-VERIFY-001 | 功能覆盖率 | 100% | URG |
| REQ-VERIFY-002 | 代码覆盖率 | line 100%、branch ≥95%、toggle ≥90% | URG |
| REQ-VERIFY-003 | 架构合规 | riscv-arch-test / ACT 子集全 pass（RV64I/M/A/F/D/C + 特权态；对齐 MRD R-02）`@spec-ref spec/design/requirements.md:355` | ACT |
| REQ-VERIFY-004 | 系统启动 | Linux 启动到用户态 shell 的 smoke（M4 标签） | boot |
| REQ-VERIFY-005 | Unit TB 覆盖维度 | 正常、边界、背压、复位中/后、异常响应 5 类断言 | review |

## 11. IP Quality Attributes

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-CFG-001 | 可配置项集合 | as-built 两条通道：编译宏（`OPENPIF_PA48`、`OPENPIF_SV48`、`QY_BUS_AXI4`、`QY_SO_FASTPATH`、`QY_BOOT_PC_4K`、`QY_OBS_TRACE_OFF` 等）+ 包参数（`params_pkg` 的容量/项数/延时/ostd）；见 `rtl/common/openpif_params_pkg.sv` 与 `spec/ip/params.md`，无魔法数字约束不变 | review |
| REQ-CFG-002 | 核数配置 | 1/2/3/4（`N_CORES` 参数）`@spec-ref rtl/cluster/openpif_cluster.sv:33-45` | sim |
| REQ-CFG-003 | Cache 配置 | **as-built 固定**：L1 I/D 64 KB 8-way、L2 1 MB 16-way；无容量编译宏（`params.md` 所列 `OPENPIF_L1*`/`OPENPIF_L2_*` 在当前 pkg 不存在，见 GAP-30）`@spec-ref rtl/common/openpif_params_pkg.sv:124-136,182-184` | sim |
| REQ-CFG-004 | 总线配置 | ACE-lite/AXI4 二选一（`QY_BUS_AXI4`）；地址 40/48；DCP 有/无（`DCP_EN`，默认无）；**LLP 无** `@spec-ref rtl/common/openpif_params_pkg.sv:335-352` | sim |
| REQ-CFG-005 | 调试资源三档 | **未实现**：`N_TRIG=4` 固定且无功能触发器引擎（见 GAP-31）`@spec-ref rtl/common/openpif_params_pkg.sv:281` | sim |
| REQ-DOC-001 | 交付文档集 | 用户文档、集成文档、MAS、验证报告、寄存器参考 | review |
| REQ-DOC-002 | RTL 语言与风格 | SystemVerilog IEEE 1800-2017 可综合子集；`always_ff`/`always_comb` | lint |

## 12. Integration Constraints

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
| --- | --- | --- | --- |
| REQ-INTG-001 | ID 编码解耦 | SoC 不得依赖 AXI/ACE ID 的具体编码；编码随版本可能变化 | review |
| REQ-INTG-002 | DCP 外部保护 | as-built RTL **内置**可选 IOPMP（`IOPMP_EN=0` 默认）过滤系统主口；DCP 从口后端直连 L2 CIU、未经 IOPMP，故使用 DCP 时 SoC 仍须外接 IOPMP 或等效保护（与 GAP-32 一致）`@spec-ref rtl/soc/openpif_soc.sv:55-63`、`@spec-ref rtl/bus/openpif_dcp_slave.sv:12-14` | review |
| REQ-INTG-003 | 非缓存独占访问 | NC/Device 区 LR/SC 需系统侧 exclusive monitor，否则结果 UNPREDICTABLE | review |
| REQ-INTG-004 | 计时器电源 | 64 位系统计时器必须置于 always-on 电压域 | review |
| REQ-INTG-005 | 中断控制器外置 | `pic_top`（PLIC+CLINT）可独立例化，`openpif_soc` 默认集成；无多 cluster 分发 | review |
| REQ-INTG-006 | 多 cluster 调试桥 | **未实现**：单 JTAG 端口直连 DTM，DM 向 N 核广播；无 JTAG→APB 桥、无多 cluster 层次（见 GAP-33）`@spec-ref rtl/cluster/openpif_cluster.sv:99-104` | review |
| REQ-INTG-007 | L2 flush 握手 | SoC 拉高 req → 核返回 done → 拉低 req → 核拉低 done；之后确保 DCP 静默 `@spec-ref rtl/cluster/openpif_cluster_lpm_tee.sv:92-100` | review + sim |
| REQ-INTG-008 | 复位入口 | 各核复位向量由 `pad_core(x)_rvba[39:0]`（bit0 忽略，2 B 对齐）决定；`BOOT_PC_ALIGN_LSB=1`，`QY_BOOT_PC_4K` 时校验 4 KiB 对齐 `@spec-ref rtl/cluster/openpif_cluster.sv:71`、`@spec-ref rtl/common/openpif_params_pkg.sv:266-274` | review |
| REQ-INTG-009 | 时序收敛接口 | as-built 主接口默认组合直通（`BUS_OUT_REG=0`）；`BUS_OUT_REG=1` 才给 AR/AW 加 1 级寄存器（见 GAP-34）`@spec-ref rtl/common/openpif_params_pkg.sv:327-329` | review |
| REQ-INTG-010 | 时钟比 CDC | 1:1~1:8 时钟比下所有总线/低功耗信号必须安全跨域 | sim |

## 13. Milestones & Timeline

> 日期由项目计划维护；本节只定义**交付门**。M1–M4 为既有里程碑，M5 为多发射完整形态（项目决策）。

| Milestone | 交付物 | 进入下一阶段的判据 |
|---|---|---|
| PRD Freeze | `prd.md` + `prd_ooo.md` + `prd_traceability.md` | 全量 REQ 唯一、域内连续、可追溯、无占位指标 |
| MAS Sign-off | 模块 MAS、接口契约、参数表 | 覆盖全部 in-scope block，接口无未决项 |
| RTL Freeze | `rtl/**` | lint clean；DC 综合 0 error 出网表 |
| IP Validation | `reports/verification/**` | ACT 子集 + directed + boot smoke 全 pass；覆盖率达标 |
| 乱序核收片（目标档，RTL 未落地） | `rtl/ooo/**`（当前不存在）+ `logs/ooo/summary.tsv` | `prd_ooo.md` §6 判据全绿；CoreMark/MHz ≥7.2（SC-1-17 asm10） |
| IP Release | RTL + 文档 + 验证包 | 交付验收（DoD）全部满足 |

## 14. Standards Compliance

| 标准 | 版本 | 需求属性 |
|---|---|---|
| RISC-V User-Level ISA | 20191213 Ratified | 强制 |
| RISC-V Privileged Architecture | 20211203 | 强制 |
| RISC-V Vector Extension | 1.0（R-03 已关闭） | 强制 |
| RISC-V External Debug | 0.13.2 | 强制 |
| RISC-V PLIC | 1.0 | 强制 |
| RISC-V Profile | RVA23 | 可选 |
| AMBA AXI4 / ACE | AMBA 4.0 | 条件（按总线形态二选一，至少满足其一） |
| IEEE 1800 | SystemVerilog-2017 | 强制 |
| IEEE 1801 | UPF | 可选 |
| IEEE 1685 | IP-XACT（交付打包，非 RTL 功能） | 条件（交付打包时适用） |

## 15. Quality Checklist

- [x] 所有 REQ 有唯一 ID，域内连续无缺号（机器校验：全量唯一）
- [x] 每条需求符合 SMART：陈述含对象 + 量化取值 + 验证方法
- [x] 需求表只保留 ID / 陈述 / 指标 / 验证方法 四列，不含来源追述
- [x] 性能指标有 min/typ/max
- [x] Interface 规格已按 as-built 标注：主接口 / DCP 已实现；**LLP 未实现**（GAP-27）
- [x] Power/Area budget 已分配（相对基线 ×1.10；绝对 PPA 待 PD 首轮回填）
- [x] DFT 要求已定义（扫描 + MBIST 端口；覆盖率有量化目标）
- [x] Verification 目标已设定（功能/代码覆盖率 + ACT + boot）
- [x] 乱序核需求独立成文（`prd_ooo.md`），并在同一追溯矩阵中合并覆盖
- [x] 用户决策已登记：1-02（补齐 B、恢复 `misa.B`）、2-01（PPA 相对预算）
- [x] Milestone 已规划（门判据，不含日期）
- [x] 2026-12-08 as-built 对齐：§3–§12 可落 RTL 断言逐条核对（201 条），过时值已改、缺口登记 `plan/ongoing/prd_rtl_gap.tsv`
- [ ] 绝对功耗/面积数值：待 PD 首轮后回填（见 §16 风险 R-06）

## 16. Risks & Open Items

| 编号 | 风险/开放项 | 影响 | 处置 |
|---|---|---|---|
| R-01 | Zc 扩展实现集合 | 已关闭：as-built Zca/Zcb/Zcd 支持（`ENABLE_ZC=1`），Zcf/Zcmp/Zcmt 不实现 | 见 §3.1 REQ-ISA-021 |
| R-02 | D 扩展指令清单 | 已关闭：RV64D 已实现（含 C.FLD/C.FSD），`misa.D=1` | 见 §3.1 REQ-ISA-005 |
| R-03 | V 版本表述 | 已关闭：按 V 1.0 实现，数据通路默认开启（`ENABLE_RVV=1`） | 见 §3.6 |
| R-04 | PLIC 空间 | 已关闭：as-built 4 MB（`PLIC_SIZE`） | 见 §3.7 REQ-PIC-007 |
| R-05 | L2 ECC 中断号 | 已关闭：走核内 MCIP（cause 16）；PLIC 源 1 仅保留未接线 | 见 §3.5 REQ-MEM-018 |
| R-06 | 绝对功耗/面积/温度范围未定 | PPA 签核无绝对门 | 相对预算 + PD 首轮回填 |
| R-07 | 中断响应延迟未量化 | 实时性指标不可验收 | 用 PMU 事件度量并记录 |
| R-08 | 协处理器吞吐/延迟未定义 | **前置能力缺失**：CPX0–CPX10 未实现（GAP-23/24），性能指标无从验收 | 先裁决是否纳入交付；纳入则补接口后测吞吐 |
| R-09 | jTLB 表项总数 | 已关闭：1024 项 8 路，2 page walker | 见 §3.4 REQ-MM-006 |
| R-10 | CoreMark/MHz 目标 | **已满足 SC-1-17**：asm10 as-built 7.7319（i10 cycles 1,293,342，CRC ok），≥7.2 门；旧 S-ELF 9.0/SC-1-11 已 waived，xpack/asm9 仅历史；2.5 GHz 时序签核仍按 requirements §3.3/verification_plan §6.4 闭环 | 保持 exact 代理回归；完成 2.5 GHz block/PT 时序收敛 |
| R-11 | B 扩展缺口 | 已关闭：Zba/Zbb/Zbc/Zbs 已交付，`misa.B=1` | 见 §3.1 REQ-ISA-018 |
| R-12 | 地址位宽档位 | 已关闭：as-built 仅 PA40/PA48 二档，无 44 bit | 见 §4.1 REQ-INTF-002 |
| R-13 | LLP 主接口未实现（GAP-27） | §4.3 四类需求全部无 RTL 落点，SoC 低延时通路不可用 | 裁决：实现 LLP 或从 PRD 移除该接口 |
| R-14 | 外部 ACE / 多核一致性未闭环（GAP-13/25/26） | 每核独立 L2；CIU 目录未例化；L2 AC/CR/CD 为 Phase-1；多核 MESI 不可用 | 多核一致性作为独立交付项排期；PRD 不宣称已具备 |
| R-15 | 调试触发器引擎缺失（GAP-18/19） | 硬件断点/触发链不可用，仅软断点与单步 | 裁决是否补 mcontrol 引擎；否则由调试器侧替代 |
| R-16 | XThead 扩展与 `misa.X` 不一致（GAP-01/02） | 软件按 misa 判断会漏认已实现的 XThead 指令；协处理器子集缺失 | 置 `misa.X`（若范围确认）并补 CPX 接口，或从 ISA 承诺移除 |
| R-17 | 可配置性收敛（GAP-30） | L1/L2 容量、PMP 项数无编译宏；`spec/ip/params.md` 所述宏与当前 pkg 不符 | 统一参数通道并修 params.md（跨文档，单独派发） |

## Appendix A: Traceability

完整追溯矩阵（REQ → 所在文件 → 承接模块 → 验证层）见 `prd_traceability.md`，由 `prd.md` 与 `prd_ooo.md` 的表格机器生成；覆盖率校验与重生成命令：

```bash
uv run --no-project python utils/check_prd.py --check
uv run --no-project python utils/check_prd.py
```

## Appendix B: Glossary

| 术语 | 定义 |
|---|---|
| ACE | AMBA 4.0 AXI Coherency Extensions，带监听与 DVM 的一致性总线协议 |
| BHT / BTB / RAS | 分支历史表 / 分支目标缓存 / 返回地址栈 |
| CIU | Coherency Interface Unit：簇内一致性单元（snoop filter + 目录，MSI 语义；as-built 未在 cluster 例化） |
| CLINT | Core-Local Interruptor，核局部中断控制器（软件中断 + 计时器） |
| DCP | Device Coherence Port，外设一致性从接口（AXI4 slave，`DCP_EN` 默认关） |
| jTLB | 两级 TLB 中的第二级（1024 项 8 路），指令数据共用 |
| LLP | Low Latency Port，低延时外设主接口（PRD 要求，**as-built 未实现**） |
| MESI | Modified/Exclusive/Shared/Invalid 缓存一致性协议（as-built 为 MSI 目录 + 每核私有 L2） |
| PLIC | Platform-Level Interrupt Controller |
| PMP / ePMP | Physical Memory Protection / enhanced PMP |
| uTLB | 两级 TLB 中的第一级，I/D 分离 |
| VLEN | 矢量寄存器位宽，本 IP 为 128 bit |
| 按序核 / 乱序核 | 0.2.0 及以前的二分口径；as-built 只有 `openpif_core`（14 级、6 宽乱序），`openpif_core_ooo` 不存在于 `rtl/` |
| ROB / LSQ / PRF | 重排序缓冲 / 加载-存储队列 / 物理寄存器堆 |
| checkpoint | 换名状态快照，用于组边界的快速回滚 |
| TAGE / uBTB | 基于长历史的分支方向预测器 / 单级分支目标缓冲 |
