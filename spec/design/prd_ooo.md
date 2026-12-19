---
title: openpif_core_ooo 产品需求文档（6 宽乱序核）
type: composite
purpose: spec
status: draft
version: 0.2.0
created: 2026-11-18
audience: both
direction: both
tags: [prd, cpu, riscv, ooo, openpif-core-ooo]
related_docs:
  - prd.md
  - prd_traceability.md
  - ../../plan/ongoing/w9_ooo_refactor.md
  - ../design/ooo_refactor/architecture.md
  - ../design/ooo_refactor/interface.md
  - ../design/ooo_refactor/assumptions_ooo.md
section_meta: []
---

# openpif_core_ooo 产品需求文档（6 宽乱序核）

## 快速导航

| 我需要 | 章节 |
|---|---|
| 这个核的产品定位、适用场景与量化目标 | §1 |
| 功能需求（REQ-OOO 全表） | §2 |
| 性能门限与计分口径 | §3 |
| 外部接口与端口契约 | §4 |
| 配置参数与禁退项 | §5 |
| 验收判据（lint / 端口 / 综合 / 验证 / 覆盖率）+ 交付过程约束 | §6 |
| 未决约束与风险 | §7 |
| 明确不承载的能力 | §8 |

**部件名**：`openpif_core_ooo`
**部件类型**：CPU 核（可置入既有 cluster 子系统，替换按序核 `openpif_core`）
**需求域**：`REQ-OOO-<3 位序号>`，序号连续；与 `prd.md` 共用编号空间与同一份追溯矩阵（`prd_traceability.md`）

> 本文件是**规范性需求文档**：每条 `REQ-OOO-*` 都是对本核的约束（MUST / MUST NOT / SHOULD），
> 指标列给出门限与统计口径，不给实现快照。实现形态、模块划分与文件布局属设计文档（`docs/design/ooo_refactor/**`）范畴。

## 1. 定位与目标

### 1.1 产品定位

- 本核 MUST 作为同一 IP 的第二个核实现：单 hart、6 宽乱序执行，与按序核 `openpif_core` **并存可选**，供同一 cluster 集成位点在两种核之间二选一。
- 本核 MUST 面向以下目标场景：边缘服务器与计算卡的单线程敏感负载、机器视觉与视频监控的前处理、以及需要在既有 SoC 契约下提升单线程性能的集成项目。
- 本核 MUST 对 SoC 集成方、系统软件（OS/BSP）、验证与调试团队保持与按序核一致的使用方式：端口、参数、CSR 可见状态、中断与调试接口同一套契约。
- 性能提升 MUST 由结构（发射宽度、访存并行度、分支精度）达成；MUST NOT 以放宽架构合规、牺牲按序核可交付性或降低单级时序预算为代价。

### 1.2 量化目标

| 指标 | 门限 | 口径 |
|---|---|---|
| 单线程性能 | CoreMark/MHz ≥7.0 | 同 hex、i10 负载；cycles_total ≤1,428,571（@2 GHz） |
| 相对基线 | 相对按序核 CoreMark/MHz ≈1.16 提升 ≥6.0× | 同一份 hex 与同一组编译选项 |
| 稳态吞吐 | IPC ≥2.66 | 稳态区间退休率平均 ≥2.66 条/拍（6 宽配置） |
| 发射宽度 | 同时译码/换名/派发 uop 数 ≤6 | 持续满载时吞吐不低于 5 uop/拍 |
| 分支精度 | 条件分支方向错误率 ≤4% | 稳态统计，1 万拍窗口 ≤6% |
| 单级时序 | 每级 ≤14 FO4 | 分支解析级 MUST 用专用读口满足，不得靠加级 |
| 互换性 | 与按序核端口差异 = 0 | 逐条同名、同向、同 elaborated 位宽 |
| 工艺与频率 | TSMC 12 nm；>2 GHz | 综合 + STA 档（min/typ/max 见 `prd.md` §5） |

## 2. 功能需求

### 2.1 总体契约与互换性

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-001 | 本核 MUST 以 `openpif_core_ooo` 为顶层实体名，且外部端口集合、方向、位宽、顺序 MUST 与同 IP 按序核逐条等价。 | 端口总数 199（output 105 / input 94）；同名同向同宽差异数 MUST 为 0 | sim + review |
| REQ-OOO-002 | 本核 MUST 提供与按序核同名的 16 个顶层配置参数，同名参数 MUST 同名同默认值；遗留取指参数 MUST 声明为不影响架构可见行为。 | 16/16 参数同名同默认；3 个遗留参数取任意合法值后架构可见行为差异 MUST 为 0 | review + sim |
| REQ-OOO-003 | 本核 MUST 在单 hart、M/S/U 三特权级下提供与按序核逐条等价的架构可见行为；实现差异 MUST 只体现在性能与内部结构。 | ACT 子集与 directed 逐条对拍 100% MATCH；CSR/异常/中断/调试可见状态差异 MUST 为 0 | sim |
| REQ-OOO-004 | 本核 MUST 只保留单一异常汇聚点：任何同步异常与中断 MUST 在提交边界统一生效，MUST NOT 存在绕过该点的第二条通路。 | 异常生效点计数 = 1；构造第二通路注入用例 MUST 0 命中 | sim + review |
| REQ-OOO-005 | 本核 MUST 支持在与按序核相同的集成位点直接互换，集成侧 glue、TB 与回归脚本 MUST NOT 需要修改。 | 替换后既有回归 100% 可直接运行；接口适配层新增信号数 MUST 为 0 | review + sim |

### 2.2 前端与分支预测

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-006 | 本核 MUST 支持每拍取指并交付 ≥2 个取指块，单块 MUST ≥32 B。 | 持续取指带宽 ≥2 块/拍（≥64 B/拍）；单块跨 32 B 边界裂缝 MUST 为 0 | sim |
| REQ-OOO-007 | 本核 MUST 提供取指块缓冲，用于在后端整段停顿时维持供给。 | 缓冲容量 ≥32 个取指块、单块 ≥32 B；停顿 N 拍后 MUST 无缝恢复 ≥N 块供给 | sim |
| REQ-OOO-008 | 本核 MUST 支持每拍向译码交付 ≥1 个对齐指令组。 | 组交付率 ≥1 组/拍；相邻组之间的空泡拍占比 MUST ≤1% | sim |
| REQ-OOO-009 | 指令组组装 MUST 正确处理跨块重对齐与 RVC/32 位混排边界。 | 跨块边界用例、RVC 与 32 位混排用例 MUST 100% 组正确 | sim |
| REQ-OOO-010 | 指令组 MUST 在首条预测 taken 的分支处截断，截断点之后的指令 MUST NOT 进入同组。 | 组内 taken 分支后残留指令 MUST 0 条 | sim |
| REQ-OOO-011 | 本核 MUST 支持单组 ≥6 条指令成组（组宽可参数化）。 | 单组指令数 ≤6；持续 3 拍满载时组率 MUST ≥1 组/拍 | sim |
| REQ-OOO-012 | 本核 MUST 提供两级分支目标预测：一级直连结构覆盖短历史目标，二级组相联结构覆盖长历史目标。 | 一级 ≥512 项；二级 ≥2048 项 × 4 路；预测目标错误率 MUST ≤1% | sim |
| REQ-OOO-013 | 本核 MUST 提供基于长历史的条件分支方向预测器，表数与历史长度 MUST 可参数化。 | 起步 ≥4 表、历史长度覆盖 8~119 bit、可扩至 6 表；稳态方向错误率 MUST ≤4% | sim |
| REQ-OOO-014 | 本核 MUST 提供间接跳转预测与返回地址栈。 | 间接跳转预测 ≥3 表；返回地址栈深度 MUST ≥32 层；返回预测准确率 MUST ≥95% | sim |
| REQ-OOO-015 | 本核 MUST 每拍查询 ≥2 个指令组的预测信息，并在组内逐条给出方向与目标。 | 查询带宽 ≥2 组/拍；逐条输出方向 + 目标，MUST NOT 因缺项阻塞取指 | sim |
| REQ-OOO-016 | 分支历史状态 MUST 至少保存 128 bit 宽度（可参数化），并随预测队列逐项携带以支持回滚。 | 历史寄存器宽度 ≥128 bit；预测队列深度 ≥64 项；回滚后历史恢复错误 MUST 0 例 | sim |
| REQ-OOO-017 | 条件分支与间接跳转的解析 MUST 在提交前完成；直接跳转 MUST 在同拍确定目标。 | 条件分支/间接跳转误预测惩罚 MUST ≤10 拍；直接跳转目标确定延迟 MUST ≤1 拍 | sim |
| REQ-OOO-018 | 误预测恢复 MUST 分级：前端修正 MUST NOT 冲刷已提交状态；执行级冲刷 MUST 只在后端确有对应项时触发。 | 前端修正冲刷范围 MUST 限定在未提交指令；误冲已提交指令 MUST 0 例 | sim |
| REQ-OOO-019 | L1 指令缓存 MUST 满足容量、相联与缺失合并的并行度下限。 | 容量 ≥32 KB、≥4 路、行 ≥64 B、组 ≥128；缺失状态项 ≥8（demand ≥4 + 预取 ≥4） | sim |

### 2.3 译码、换名与派发

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-020 | 本核 MUST 支持每拍译码 ≥6 条指令并展开为等量 uop；RVC MUST 展开为 32 位等价 uop 且保留原指令长度。 | 译码宽度 ≥6 条/拍；uop 数 = 指令数；RVC 展开错误 MUST 0 例 | sim |
| REQ-OOO-021 | 译码 MUST 完成端口类绑定，换名与派发 MUST NOT 再改变端口类。 | 端口类在流水线中变更次数 MUST 为 0 | review |
| REQ-OOO-022 | 本核 MUST 支持每拍 ≥6 条 uop 的换名与派发。 | 换名宽度 ≥6、派发宽度 ≥6；持续 3 拍满载吞吐 MUST ≥5 uop/拍 | sim |
| REQ-OOO-023 | 架构寄存器到物理寄存器的映射 MUST 覆盖整数、浮点、向量三类，且 MUST 支持无假依赖的连续重命名。 | 映射表 ≥3 类 × 32 项；每拍可分配 ≥6 项且 MUST NOT 引入假依赖停顿 | sim |
| REQ-OOO-024 | 物理寄存器 MUST 提供 ≥184 条的有效在飞窗口。 | 物理寄存器 ≥192、保留水位 ≥8、有效窗口 ≥184；耗尽时 MUST 只停顿派发一级 | sim |
| REQ-OOO-025 | 本核 MUST 提供换名状态快照（checkpoint），用于分支误预测的组边界回滚。 | 快照容量 ≥6 组；覆盖三类映射、空闲表头、队列尾指针、组首 PC、组号与 epoch；组边界回滚 MUST ≤1 拍 | sim |
| REQ-OOO-026 | 回滚 MUST 支持组内部分恢复，无需整组重取。 | 反向走查深度 ≥5、每拍回退 ≥6 条；部分回滚后重复或丢失 uop MUST 0 条 | sim |
| REQ-OOO-027 | 派发 MUST 只有一个整段停顿点；其下游各级 MUST 只按自身端口背压。 | 整段停顿点数 = 1；下游因非本端口原因造成的停顿拍数 MUST 为 0 | sim |
| REQ-OOO-028 | 重定向 MUST 归为互斥三类，且只有后端确有对应项的类别才允许冲刷后端。 | 重定向类别 = 3；多余后端冲刷 MUST 0 次 | sim |

### 2.4 发射与执行

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-029 | 本核 MUST 提供 ≥7 个发射口，至少覆盖 4 个整数/分支口、1 个乘除口、2 个访存口。 | 发射口 ≥7（ALU ≥4 / MD ≥1 / MEM ≥2）；每拍发射 ≤6 条 | review + sim |
| REQ-OOO-030 | 发射队列 MUST 提供足以覆盖 ≥2 拍执行延迟与访存往返的容量。 | 队列容量 ≥ ALU 24 / MD 8 / MEM 24 / FP 12 / VEC 8 条 | sim |
| REQ-OOO-031 | 每个发射口 MUST 独立选择最老且操作数就绪的 uop，同拍不同口 MUST NOT 选中同一条 uop。 | 同一 uop 重复发射 MUST 0 次；单口连续 ≥100 拍无发射 MUST 0 例 | sim |
| REQ-OOO-032 | 本核 MUST 保证指令依赖链延迟不超过规定上限。 | ALU→ALU ≤2 拍；load→消费者 ≤4 拍；乘 ≤4 拍；除 ≤20 拍；FP/VEC MUST 不劣于被复用单元的规格 | sim |
| REQ-OOO-033 | 结果旁路 MUST 限于单条前递通路，其余依赖 MUST 通过物理寄存器堆解决。 | 旁路通路数 = 1；跨 ≥2 级的直送通路 MUST 0 条 | review |
| REQ-OOO-034 | 物理寄存器堆 MUST 支持每拍 ≥10 次写、≥28 次读，并 MUST 正确处理同拍同一寄存器双写。 | 写口 ≥10、读口 ≥28（含 ≥8 个分支专用读口）；双写冲突 MUST 取程序序更年轻的值，取错 MUST 0 例 | sim |
| REQ-OOO-035 | 重排序窗口 MUST 支撑每拍 4~6 条提交，并 MUST 保证异常项本身不提交。 | 窗口容量 ≥192 项；提交宽度 4~6 条/拍；异常项提交 MUST 0 条 | sim |
| REQ-OOO-036 | 外部观测 MUST 保证每条退休指令恰好上报一次，且顺序与程序序一致。 | 提交宽度 6 > 观测口 3 时重放队列 ≥16 项；漏报与重报 MUST 各为 0 条 | sim |

### 2.5 访存子系统

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-037 | L1 数据缓存 MUST 满足容量、相联与流水深度下限。 | 容量 ≥32 KB、≥4 路、行 ≥64 B、组 ≥128；访存流水 ≥3 级 | sim |
| REQ-OOO-038 | 本核 MUST 支持每拍 ≥2 条 load 与 ≥2 条 store 的发射能力，并 MUST 保证 store 可持续排空。 | load 发射 ≥2 条/拍；store 发射 ≥2 条/拍；store 排空 ≥1 条/拍 | sim |
| REQ-OOO-039 | 访存队列 MUST 提供覆盖缺失往返的容量。 | load 队列 ≥48、store 队列 ≥32、写缓冲 ≥32；队列满时 MUST 只回压对应端口 | sim |
| REQ-OOO-040 | store MUST 在提交后才对存储器可见；任何路径 MUST NOT 越过提交点写内存。 | 越过提交点的写操作 MUST 0 次；提交前 store 对总线可见 MUST 0 次 | sim + review |
| REQ-OOO-041 | load 越过更老的 store 时 MUST 做地址与年龄检查。 | 命中更老 store 的 load MUST 前递或阻塞；读到错误数据 MUST 0 例 | sim |
| REQ-OOO-042 | 地址翻译 MUST 支持 BARE 与 Sv39 两档，并 MUST 复用既有 MMU 的翻译语义。 | BARE 档 I 侧同拍、D 侧 ≤1 拍；Sv39 档翻译结果与既有 MMU 逐条一致 | sim + review |
| REQ-OOO-043 | 非对齐访问与内存属性 MUST 按所在地址区属性处理。 | 非对齐用例 MUST 100% 按 PMA 拆分；NC 区 MUST 写穿，其余 MUST write-back | sim |
| REQ-OOO-044 | 本核 MUST 支持缺失期命中（hit-under-miss）与同地址缺失合并。 | 缺失期命中用例 100% 命中；同地址重复缺失 MUST 合并为 1 次下游请求 | sim |
| REQ-OOO-045 | 缺失状态项 MUST 满足并发缺失下限。 | 数据侧缺失状态项 ≥16、指令侧 ≥8；耗尽时 MUST 只回压对应端口 | sim |

### 2.6 特权、异常、CSR 与扩展

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-046 | 中断 MUST 只在提交点采样，被中断的指令 MUST NOT 提交。 | `mepc` = 相邻未提交指令 PC；被中断指令提交 MUST 0 条 | sim |
| REQ-OOO-047 | CSR 指令 MUST 在退休点执行，MUST NOT 投机读或投机写。 | 投机读写 CSR MUST 0 次；非法访问 MUST 在提交边界上报 | sim |
| REQ-OOO-048 | 串行化指令 MUST 在提交边界串行执行。 | `fence` / `sfence.vma` / `fence.i` / `xret` / `wfi` MUST 100% 串行；跨屏障的投机可见效果 MUST 0 例 | sim |
| REQ-OOO-049 | XThead 扩展 MUST 实现完整语义。 | rd 累积、未选位保留、indexed 基址回写、双目的写回四类用例 MUST 100% MATCH | sim |
| REQ-OOO-050 | 缓存维护类指令 MUST 至少在提交边界形成屏障，MUST NOT 被静默丢弃。 | 屏障语义覆盖 100%；丢弃或乱序完成 MUST 0 例 | review + sim |
| REQ-OOO-051 | 调试与触发器 MUST 复用既有语义：断点在提交组逐条比较，访存地址断点 MUST 在地址生成点比较。 | 触发命中 MUST 100% 进入调试异常；漏触发 MUST 0 例 | sim |
| REQ-OOO-052 | PMU 与 LPM MUST 保持既有事件语义不变，并 MUST 可新增本核事件。 | 既有事件编号与含义不变；新增事件 ≥3（同时发射 lane 数、缺失期命中、重放） | sim |

### 2.7 总线与外围

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-053 | 本核 MUST 原样透传一致性面、DVM、CMO、snoop 与共享 L2 接口，MUST NOT 改变其语义。 | 透传信号语义差异 MUST 为 0；新增旁路 MUST 0 条 | sim |
| REQ-OOO-054 | 主接口 MUST 支持 AXI4 与 ACE 两种形态，数据宽度 ≥128 bit，地址位宽档 MUST 覆盖 40/44/48 位。 | 三档地址位宽均可用；DCP 与 LLP MUST 可选配置 | sim |
| REQ-OOO-055 | 中断与安全域隔离 MUST 复用既有的中断控制器与 Zone 语义。 | 中断源 ≤1023；Zone 隔离 MUST NOT 引入新增旁路或越权路径 | sim |

## 3. 性能要求

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-056 | 本核 MUST 在所声明的工艺与频率下达到 CoreMark/MHz ≥7.0。 | 同 hex、i10 负载：cycles_total ≤1,428,571（@2 GHz） | sim |
| REQ-OOO-057 | 本核 MUST 达到稳态 IPC ≥2.66。 | 稳态区间退休率平均 ≥2.66 条/拍、突发 ≤6 条/拍 | sim |
| REQ-OOO-058 | 本核 MUST 以 6 宽配置下 ≤44.3% 的发射宽度占用率达成吞吐门。 | 宽度占用率 = IPC / 发射宽度 ≤44.3%；每 1 万拍内只有 2 条/拍的窗口占比 MUST ≤5% | sim |
| REQ-OOO-059 | 高并发发射与提交 MUST 可观测，用于证明宽度被真实利用。 | 「≥3 条同拍发射」「≥5 条同拍发射」「≥4 条同拍提交」「4 个整数口同拍全忙」四类计数 MUST 均 >0，且每 1 万拍各 ≥1 次 | sim |
| REQ-OOO-060 | 条件分支方向预测精度 MUST 达到稳态门限。 | 稳态方向错误率 ≤4%；任一 1 万拍窗口 MUST ≤6% | sim |
| REQ-OOO-061 | 访存子系统 MUST 支撑每拍 2 条 load 且命中延迟达标。 | load-use ≤4 拍；load ≥2 条/拍；同 bank 冲突重放率 ≤3% | sim |
| REQ-OOO-062 | 前端 MUST 持续供给后端。 | 块交付率 ≥1.9 块/拍；组交付率 ≥1 组/拍 | sim |
| REQ-OOO-063 | 本核 MUST 按六级性能门逐级收敛，不得跳级宣称达标。 | i10 cycles_total 依次 ≤6.0M / 4.0M / 3.0M / 2.2M / 1.8M / 1,428,571 | sim |
| REQ-OOO-064 | 计分口径 MUST 唯一且可复现，不同口径的数据 MUST NOT 混用。 | 同 hex、同编译选项、留 objdump 证据；口径混用 MUST 0 例 | review |
| REQ-OOO-065 | 本核 MUST NOT 通过降低架构合规或削减回归覆盖来换取性能数字。 | 性能门通过时，§6 全部判据 MUST 同时为绿 | review |

## 4. 接口要求

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-066 | 外部端口 MUST 覆盖全部规定功能分组。 | 199 端口（output 105 / input 94）覆盖时钟复位、DFT、imem/dmem、中断、LPM、ECC、退休观测、调试、一致性面、CMO、AMO、LR/SC、DVM、共享 L2、中断控制器与协处理器；缺组 MUST 0 个 | review |
| REQ-OOO-067 | 端口一致性 MUST 可机器校验。 | 端口名、方向、elaborated 位宽逐条相同，校验 rc=0 | sim |
| REQ-OOO-068 | 时钟与复位结构 MUST 与按序核一致。 | 时钟域 = 2（CPU 主时钟 + 系统时钟）；异步置位、同步释放；`rst_n` 低有效 | review |
| REQ-OOO-069 | 跨时钟比 MUST 在 1:1~1:8 与 1:N（N≤8）范围内可靠工作。 | 全部合法比值下跨域信号 MUST 经两级同步或异步 FIFO；亚稳态逃逸 MUST 0 例 | review + sim |
| REQ-OOO-070 | 复位期间与复位释放首拍 MUST NOT 产生对外副作用。 | 复位期间输出 MUST 为确定电平（无 X）；释放首拍 MUST 无写事务、无中断置起 | sim |
| REQ-OOO-071 | 本核 MUST NOT 引入对外契约之外的端口或旁路接口。 | 规定分组之外的端口 MUST 0 个 | review |

## 5. 配置参数

参数属产品可配置项，取值一列是实现必须满足的配置门限。

| 参数 | 取值门限 | 说明 |
|---|---|---|
| `RENAME_W` / `DECODE_W` / `DISPATCH_W` | 6 / 6 / 6（≥4） | 低于 4 即判禁退（REQ-OOO-073） |
| `ALU_PORTS` / `MD_PORTS` / `MEM_PORTS` | 4 / 1 / 2 | 合计 7 个发射口 |
| `ROB_DEPTH` / `PRF_DEPTH` | ≥192 / ≥192 | 提交窗与在飞窗口同量级 |
| `PRF_INT_N` / `PRF_FP_N` / `PRF_VEC_N` | ≥192 / ≥96 / ≥64 | ptag 按类分段 |
| `CHECKPOINTS` / `CP_POOL` | ≥6 / ≥64（32 为回退档） | 最低档 / 目标档 |
| `LDQ_DEPTH` / `STQ_DEPTH` / `WBUF_DEPTH` | ≥48 / ≥32 / ≥32 | 2 load/拍 × 往返延迟 |
| `L1I_MSHR` / `L1D_MSHR` | ≥8 / ≥16 | demand + 预取 |
| `BTB_ENTRIES` / `UBTB_ENTRIES` | ≥2048 / ≥512 | 4 路 / 直连 |
| `TAGE_TABLES` / `RAS_DEPTH` | 4~6 / ≥32 | 起步 4 表 |
| `FETCH_BLOCKS` / `IB_DEPTH` / `FTQ_DEPTH` | 2 / ≥32 / ≥64 | 每拍 2×32 B |
| `COMMIT_W` / `TRC_DEPTH` | 6 / ≥16 | 提交宽度 + 观测重放 |

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-072 | 全部几何参数 MUST 有单一真源，模块内 MUST NOT 重定义。 | 参数定义点 = 1；重复定义 MUST 0 处；派生位宽 MUST 由深度推导 | review |
| REQ-OOO-073 | 关键宽度 MUST NOT 低于禁退下限。 | `ALU_PORTS` ≥4、`MEM_PORTS` = 2、`MD_PORTS` = 1、换名/译码/提交宽 ≥4；低于下限即判不合格 | review |
| REQ-OOO-074 | 参数回退 MUST 只允许向更保守方向进行，且 MUST NOT 改动判据。 | 允许档位见上表；判据参数与档位 MUST 解耦，随档位变更判据 MUST 0 次 | review |
| REQ-OOO-075 | 交付配置 MUST NOT 含调试、强制或旁路开关。 | 交付配置下诊断与旁路开关计数 MUST 为 0 | review |

## 6. 验收与交付判据

| REQ ID | 需求陈述 | 指标/取值 | 验证方法 |
|---|---|---|---|
| REQ-OOO-076 | 静态检查 MUST 0 违例。 | 新核文件 lint 0 error / 0 warning | lint |
| REQ-OOO-077 | 端口机检 MUST 通过。 | 199/199 端口一致，rc=0 | sim |
| REQ-OOO-078 | 本核 MUST 可综合出网表。 | DC 综合 0 error 出网表；无 latch、无组合环、无 `initial` 功能逻辑 | synth |
| REQ-OOO-079 | 单元级验证 MUST 覆盖规定断言类别。 | 每切片 正常 / 边界 / 背压 / 复位中后 / 异常响应 5 类断言 MUST 100% PASS | sim |
| REQ-OOO-080 | 定向回归 MUST 全通过。 | directed ≥100 例 0 FAIL；vendor reference TB 例 全 PASS；迭代 smoke ≥14 例 全 PASS | sim |
| REQ-OOO-081 | 架构合规 MUST 逐条对拍一致。 | ACT 子集与 ISS 逐条 MATCH；含 XThead 全语义逐条用例 100% MATCH | sim |
| REQ-OOO-082 | 覆盖率 MUST 达标。 | 功能覆盖率 100%；line 100%；branch ≥95%；toggle ≥90% | URG |
| REQ-OOO-083 | 本核交付 MUST NOT 使按序核回退。 | 按序核 lint 不回退、14 例 PASS 且 signature MATCH | sim |

### 6.1 交付过程约束（非产品需求，随交付流程执行）

| 编号 | 约束 | 判定 |
|---|---|---|
| P-01 | 新增 RTL MUST 全部落在本核独立目录内；既有按序核与存储器子系统的源文件 MUST 保持零改动。 | 改动文件清单中既有源文件数 = 0 |
| P-02 | 每次合并前，按序核 MUST 能独立完成 lint、综合与回归（本核进度不得阻塞其交付）。 | 按序核单独跑通 rc=0 |
| P-03 | 每次收片 MUST 留存 `logs/ooo/summary.tsv`，记录用例结果与可复现的 RTL 指纹。 | 记录缺失即视为未收片 |
| P-04 | 交付配置 MUST 与 §5 参数表一致，诊断/旁路开关 MUST 在提交前移除。 | 与 REQ-OOO-075 同判据 |

## 7. 约束与未决项

以下是**尚未关闭**的约束与风险（编号见 `docs/design/ooo_refactor/assumptions_ooo.md`）；已关闭项不在此列。

| 编号 | 风险/未决约束 | 影响 | 处置 |
|---|---|---|---|
| D-01 | 取指侧地址翻译尚未接入 ASID 与特权级输入（A-OOO-31） | S 模式翻译结果可能不正确 | 从 CSR 侧注入后方可放开 S 模式用例；在此之前只跑 M 模式定向用例 |
| D-02 | 缓存维护类指令仅提供屏障语义，尚无刷数据通路（A-OOO-32） | 依赖该指令刷数据的软件行为不完整 | 接入维护通路后升级；在此之前须在接口文档明写该边界 |
| D-03 | 复用的一致性互连在复位后首笔缓存维护请求可能取到上一笔地址（A-OOO-33） | 首笔请求可能落到地址 0 | 一致性阶段前复核；责任不在本核源文件范围 |
| D-04 | store 地址异常尚无写回通路（A-OOO-38） | 已完成地址生成的 store 若地址异常，提交侧可能漏记异常 | 记为 spec 缺口，接入 store 异常通路时补齐 |
| D-05 | 每级 ≤14 FO4 尚未综合签核（A-OOO-04） | 可能需加级或拆逻辑，进而改动分支惩罚预算 | 收片前跑一次 DC 综合取 WNS |
| D-06 | 快照池与重排序窗口的单表项面积仍为估算（A-OOO-07/08/14） | 可能压 SRAM 与面积预算 | 取 32 项中间档；压缩快照中的 PC 字段 |
| D-07 | 条件分支方向错误率 ≤4% 属经验门限（A-OOO-19） | 未达则稳态吞吐门出现缺口 | 先修预测器、不得回退宽度；必要时加表 |
| D-08 | 5 条阻塞性假设尚未验证（A-OOO-01/06/09/13/25） | 回滚正确性、迟到写、观测丢指令、机检有效性、组率口径 | 收片前逐条验证并更新状态 |

## 8. 需求边界（本核实例 vs 项目其余交付项）

> 本节只界定**本核（单 hart、单实例）的需求边界**，不改变项目既有交付项。
> 下面每条被排除的能力，其交付责任仍由**既有 M1–M4 阶梯、`spec/ip/scope.md` 与对应 DoD** 承接；本节不得被引用为缩减既有交付范围的依据。

| 能力 | 本核是否承载 | 交付责任归属 |
|---|---|---|
| 多核 / 一致性协议 / cluster 拓扑 | 否（本核按单 hart 交付） | 由 M4 阶梯与 cluster 级 DoD 承接 |
| SoC 级集成与 smoke | 否 | 由 M4 与 SoC 集成验收承接 |
| Linux 启动到 init | 否（本核收片判据见 §6） | 维持既有状态与既有决策，不在本核范围内新增或撤销 |
| 存储器子系统 / 一致性互连 / CSR 子系统 / 地址翻译单元的重写 | 否（只接线与适配，见 REQ-OOO-005） | 由各子系统的既有 spec 与 owner 承接 |
| SMT / 共享前端 / VLEN>128 | 否 | 未列入任何里程碑，不属既有交付项 |
| memory renaming / store-to-load 预测 / 队列压缩 | 否 | 未列入任何里程碑，不属既有交付项 |
| PD 与时序收敛 | 否（仅保证结构可综合，见 REQ-OOO-078） | 由 PD 阶段与 signoff 判据承接 |
| 「参数 6 宽、实际 4 宽」的降级实现 | 否（REQ-OOO-073 / REQ-OOO-075 禁止） | 属禁退对象，见 `plan/ongoing/no_revert.tsv` |
