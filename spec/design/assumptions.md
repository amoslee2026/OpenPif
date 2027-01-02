---
title: OpenPif（原 OPENPIF）设计假设清单
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [design, assumptions]
related_docs:
  - ../spec/scope.md
section_meta: []
---

## 快速导航

| 意图 | 章节 |
|---|---|
| 查通用设计假设（top 接口、参数冲突、异常、MMU 等，A-16～A-48） | §1 设计假设清单主表 |
| 查 MAS 局部决策 | §MAS 局部决策（mas_memory.md）/ §前端/译码 MAS 局部决策 / §L2 / BUSIF / CIU MAS 局部决策（mas_l2.md） |
| 查参考语料与溯源边界（厂商官方 TB、外部实现引用禁令） | §参考语料边界（A-127 起） |
| 查 RVC（RV64C）取指/展开/对齐口径（A-135～A-137） | §RVC（RV64C）实现口径（A-135 起） |
| 查 RVV 向量单元 as-built（端口宽度、异常出口、访存旁路、拍数；A-140～A-144） | §RVV 向量单元实现口径（A-140 起） |
| 查手册逐章审计发现的矛盾/UNKNOWN 处置（43 条，A-155～A-197） | §手册缺口审计波次（A-155 起） |

# 设计假设清单

手册未覆盖或手册自相矛盾处的处置记录。每条：编号、内容、依据、影响范围、验证方式。RTL 与 spec 中引用假设时写 `@spec-ref: spec/design/assumptions.md#A-NN`。

**编号唯一分配点**：A-NN 只能由主会话（集成方）分配并回填；子 agent 只写「待编号假设 + 内容 + 依据」。

**编号分区**：A-01～A-15 已在 `idea/assumptions.md` 登记（ROB 深度、分支预测索引、A-12 = RVV 1.0 判定等），本文件只续编 A-16 起，避免重号。该文件随 P1 抽取并入本文件时统一重排。

**UNKNOWN 处置（ST1，2026-11-16）**：手册缺口不构成停工理由。缺信息时按「最可能值 → 参数化/开关隔离 → 同一轮跑一次最小复现」推进；A-NN 的**记录动作与实现动作在同一轮完成**，不设「先写全假设再动代码」。仅当「已跑过最小复现仍未知」才允许把该项标为 UNKNOWN 并留在本表；`验证方式` 列必须写可跑的命令或可机检判据，禁止「后续确认」这类无判据条目。

| ID | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-16 | 集成手册仅有 R2S1 版（82 页），R3S1 集成手册无公开件；top 端口、参数、复位与 memory/ICG 替换规则一律取证自 R2S1 集成手册，并在每条断言标注版本 | 公开渠道未找到 R3S1 集成手册；R2S1 集成手册在仓内 | top 层接口、参数、复位策略 | 接口冻结时逐条标注取证页码；与 R3S1 用户手册冲突处以用户手册为准 |
| A-17 | ~~不实现 RV64D~~ **已作废（2026-11-13，被 A-17b 取代）**：原判据是 R3S1 删除该扩展，但 official 用例源码（`ISA_FP`/`ISA_IMAC`/`max_power_multicore_novec`）手写 `fmv.d.x/fsd/fld/fadd.d/feq.d`，不带 D 时汇编阶段即失败 | X-02=2-01（用户 2026-11-13 决策） | 全集 | 保留本行仅作历史索引；实现口径见 A-17b |
| A-18 | 协处理器接口的握手时序、背压、异常上报细节以 R3S1 第十二章文本为准；手册未给出的实现选择按最小实现并在 MAS 记录。**2026-11-13 冻结**：①图 12.3 只给字段名 ⇒ 位号按 R 型布局取 `index[31:27]/func[26:25]/rs2[24:20]/rs1[19:15]/funct3[14:12]/rd[11:7]/custom[6:0]`；②`funct3[1:0]`=类（00 整型/01 浮点/10 向量/11 保留）、`funct3[2]`=we（0 时 rd 域作第三源）；③队列 8 项、事务槽 8、每 index 信用 8、回写挂账 8；④`we=0` 的响应也占一个事务槽（接口无其它完成通道）；⑤手册未给信号名/位宽 ⇒ 端口名与位宽见 `spec/ip/coprocessor_interface.md` §9 | D-07 决策；R3S1 第十二章（PDF p144–p147）、图 12.3（PDF p146） | M4 协处理器接口 block | 接口断言与定向用例；`verification/tb/unit/run_coproc_unit.sh` 正/负向；`m5_coproc` PASS+MATCH；MAS §9.7 逐条列出偏差 |
| A-19 | CLINT/PLIC 地址窗口尺寸按手册措辞矛盾处理：CLINT 写「占据 64KB」但寄存器偏移已到 `0x400f_ffc`，PLIC 写「64MB」而同段要求低 27 位地址映射 → 按**寄存器偏移**建模，APB 窗口取 2^27=128MB；64KB/64MB 措辞记为手册笔误 | R3S1 §10.1.1（PDF p113）、§10.2.4（PDF p120）；集成手册 §4 表 4.7（PDF p44）要求 `pad_cpu_apb_base[26:0]` 为零 | CLINT/PLIC 模型与地址译码、SoC 地址图 | 地址图与手册偏移逐项比对；窗口边界定向用例 |
| A-20 | LLP 读 outstanding 取 **7/核**（R3S1）而非集成手册的 8/核；参数化保留 8 的可能 | R3S1 §11.3.1（PDF p141）、表 11.14；集成手册 §6.4.1（PDF p65） | LLP 主设备接口、性能建模 | 参数化 + 断言；冲突点已在 U-02 记档 |
| A-21 | `tdt_dmi_top` 的 SYSAPB 地址宽度二选一（`[11:0]` / `[17:0]`）→ 参数化，默认 `[17:0]` | 集成手册 表 8.4（PDF p73） | 调试转换桥 RTL 端口宽度 | 参数化编译 + 两种宽度仿真 |
| A-22 | `pic_top` 中断源数取 ≤1023 且 32 对齐（手册 64–1024 step 32 与 PLIC 1023 源冲突） | R3S1 表 1.1（PDF p31）、§10.2（PDF p119） | pic_top 配置与中断路由 | 配置冻结时定值；越界中断号用例 |
| A-23 | DCP 地址宽度随 PA40/PA48 参数化，默认 40 bit（集成手册只写 40，R3S1 写 40/48 可配） | 集成手册 表 4.6（PDF p41）；R3S1 §11.2.6（PDF p139） | DCP 接口端口宽度 | 两种配置 elaborate + lint |
| A-24 | LLP 地址宽度随 PA40/PA48 参数化，默认 40 bit | 集成手册 表（PDF p65–p67）；R3S1 §11（PDF p141） | LLP 接口端口 | 两种配置 elaborate + lint |
| A-25 | 系统计时器频率由 SoC 提供（`pad_pic_sys_cnt`），CPU 内的 MTIME/STIME 只做比较与计数转发 | R3S1 §10.1（PDF p113–p116）、集成手册 端口表 | CLINT 模型、timer 中断 | 定向用例：注入已知频率计数，验证 mtimecmp 比较 |
| A-26 | DCP 并发按全局 8 读 / 8 写建模 | R3S1 §11.2.6（PDF p139）、集成手册 表 4.6 | DCP 接口 outstanding | 参数化 + 背压用例 |
| A-27 | `hart_id` 采用 cluster-major 连续编号（cluster_base + core_index） | 集成手册（多 cluster 端口表）、R3S1 §10.2 | 中断路由、调试 hart 选择 | 多核中断定向用例 |
| A-28 | MTIMECMP/STIMECMP 高低 32 位写非原子；软件须先写高再写低 | R3S1 §10.1（PDF p114–p115） | timer 比较逻辑 | 定向用例：跨 32 位边界的写序列 |
| A-29 | 位图缺失位号的标准 CSR（`mstatus`/`mie`/`mip`/`mideleg`）按 RISC-V Priv 规范标准位分配建模；`medeleg` 仅低 16 位有效 | R3S1 图 19.1/19.2/19.3/19.6 为位图（PDF p366–p374） | CSR 模型、异常/中断路径 | 与手册位图逐位人工核对；各中断位定向用例 |
| A-30 | **实现集内**地址的未建模位/功能按哑寄存器（读 0 或读回写入值、写忽略未知位、**不陷入**）；**地址不在实现集**（`f_csr_impl()` 未列且非 PMU/ECC/触发器 claim）→ 读写都投递非法指令异常（`mcause=2`，由 A-217 规定）。**2026-11-13 口径变更**：原表述「未实现 CSR 地址：读 0、写忽略、不抛异常」已将「未实现地址」部分移交 A-217，本条只保留哑寄存器部分 | 手册无总则（`spec/ip/csr.md` U-3）；A-217 | CSR 译码默认分支 | 哑地址读写用例（`verification/testcases/directed/wt_csr_unimpl`）：实现集内地址不产生 `mcause=2`，实现集外地址必产生 |
| A-31 | **2026-11-14 关闭**：`mxstatus` 位号已逐格还原（`spec/ip/mxstatus_bitmap.md`）——`COPINSTEE=24`、`ZKTE=23`、`CUSTISAEE=22`、`INSDE=19`，均由 `openpif_core_defs_pkg.sv` 的 `MXSTATUS_*_BIT` 常量与 `openpif_csr.sv` 建模（含互斥写 WARL / ZKTE 只读恒 1）；`COPINSTEE` 复位 0。以下为关闭前的旧口径：`mxstatus` 位号在图 19.28 位图转录核准前不建模（**MM 位号已由双图交叉验证定案 = 15**）；`COPINSTEE` 默认 0（协处理器指令非法）。**OCR 文本层证据见 `spec/design/bitfield_ocr.md#图-19.28`（需人工核对 PDF p392–395）** | R3S1 §19.4.1.1（PDF p393）；`spec/ip/coprocessor_interface.md` | 协处理器使能、Cache/CLINT 扩展开关 | 位图转录比对；协处理器定向用例 |
| A-17b | **RV64D 已实现（2026-11-13，X-02=2-01）**：OP-FP `fmt=01` 26 条 + `FLD/FSD` + S/H↔D 转换 4 条；每类运算各一份 52/11 的 DW 例化（不与 S/H 时间复用）；D **不装箱**；`FCVT.{S,D,H}.{S,D,H}` 六方向共用一份位级实现；越界整数转换按 F §11.6 饱和且只置 NV；`DIV_NUM_CYC_D=14`。**仍不在本波次**：`C.FLD/C.FSD/C.FLDSP/C.FSDSP`（压缩 D）、`FCVTMOD.W.D`；ISS 侧无 Zfa 译码，故 Zfa-D 编码（`FLI.D` 等）有 RTL 实现但无 golden | official 用例源码的 D 指令（汇编阶段硬需求）+ RISC-V Unpriv F §11.3/§11.6 | 浮点执行单元、译码、压缩展开表、ISS、test plan | `m2_fp_d` PASS+MATCH+lockstep；`verification/tb/unit/tb_openpif_fpu` T22–T34（含负向自检必须失败）；F/Half/Zfa 用例不退化；lint 0/0 |
| A-32 | `misa` 作只读常量实现手册复位值（含 D 位），`misa` 是信息性字段而非使能依据。**2026-11-13 起 `misa.D=1` 与实现一致（A-17b），原「手册缺陷」标注作废** | R3S1 §19.1.2.2（PDF p368） | 译码、`misa` CSR | `misa` 回读断言 |
| A-33 | 计数器授权违规按非法指令异常处理（Priv 规范语义；手册未明写） | R3S1 §19.1.2.7（PDF p371）、§19.2.1.4（PDF p384） | 计数器访问路径 | U 态访问未授权计数器的定向用例 |
| A-34 | L1/L2 MSHR 数与 refill 缓冲深度参数化，默认 8 | R3S1 §11.1.2（42 个 cacheable 读 outstanding）、8 通道预取 | L1/L2 微架构、总线 outstanding | 参数扫描 + outstanding 上限断言 |
| A-35 | L2 partition 按 2 way/group 建模（16 way ÷ 8 group） | `MLLWP` 8 个 group 字段、16 路相联 | L2 partition 逻辑 | 8 个 PID 的 way 掩码定向用例 |
| A-36 | Svinval 行为按 RISC-V 1.0 标准实现（手册仅在表 1.3 声明支持） | R3S1 表 1.3（PDF p32–p33） | MMU/TLB 失效路径 | `sinval.vma`/`sfence.w.inval` 与 `sfence.vma` 等价性对照 |
| A-37 | `mret` 按 RISC-V 规范语义实现：`MPP ← U`、`MPRV ← 0` **仅当返回特权级低于 M**、`mepc[0]` 恒 0（手册 §17.1.34 操作列表未列此步） | R3S1 §3.4 两处描述不一致；Priv 1.12 §3.3.2（xRET 的 MPRV 条件清除，与 Spike 一致） | trap 返回路径 | mret 后特权态/MPRV 断言用例（`TestMRETSemantics` 覆盖 MPP=M 保留 / MPP≠M 清除两分支） |
| A-38 | `sret` 按规范实现：`SPP → 特权态`、`SPP ← 0`、`SIE ← SPIE`、`SPIE ← 1`，受 `TSR` 拦截 | R3S1 §3.5；Priv 规范 | S 模式 trap 路径 | sret 用例 + TSR=1 时非法 |
| A-39 | `mideleg` 位号取标准布局（1/5/9/13/16），M 态三源位只读 0；`medeleg[11]` 只读 0 | R3S1 图 19.3 位图（U-E4/U-E5） | 委托逻辑 | 逐位委托用例 |
| A-40 | `mtvec.MODE ∈ {2'b10, 2'b11}` 视为保留，按「取 BASE」最小实现 | R3S1 §2.2（U-E2） | trap 入口 | MODE=2/3 定向用例 |
| A-41 | 触发器命中在 `dmode=0` 时产生 cause 3 断点异常（与 ebreak 同路径） | R3S1 §13（U-E8） | 调试单元接口 | 断点触发用例 |
| A-42 | SYSMAP 段边界以宏 `SYSMAP_BASE_ADDRi << 12` 为唯一可计算来源：段 4 `[0xB000_0000,0xFFFF_F000)`、段 5 上界取段 6 下界 `0x40_0000_0000`、段 7 上界截到 `0x100_0000_0000`；段 5 宏溢出 40 位记为笔误 | R3S1 §6.1.3（PDF p78–p79，M-U1） | 地址译码、PMA | 段边界定向用例 |
| A-43 | PA48 下 `SYSMAP_BASE_ADDRi` 仍只覆盖 `PA[39:12]`；`PA[47:40] ≠ 0` 按 Device（`SO=1`）处理 | M-U2 | PA48 属性判定 | PA48 配置用例 |
| A-44 | `FLG=2'b11` 与 `SO=1,C=1` 均按 Device 处理 | M-U3 | sysmap 译码 | 属性表用例 |
| A-45 | PA40 配置下 PTE 采用 PA48 布局的低 40 位有效（`PPN[3]` 高位忽略） | M-U4；与 A-23 一致 | MMU PPN 位宽 | PA40/PA48 双配置 elaborate |
| A-46 | `pmpaddr` NAPOT 按表 6.8 解释（`bit9` 参与匹配，`bit[8:0]` 忽略） | M-U8 | PMP 匹配 | NAPOT 边界用例 |
| A-47 | Svnapot 无独立使能位，PTE `N=1` 即按表 6.3 解释；`menvcfg.PBMTE=0` 时 PTE `PBMT≠0` 是保留编码 ⇒ **page fault**（叶子与非叶同判，cause 12/13/15）；厂商 A 遗留 MT 编码（`bit60` 同现）豁免 | M-U5/M-U14；Priv spec Svpbmt；X-01（2026-12-07） | 页表属性译码 | `verification/testcases/directed/pbmt_rsv`、ACT `Sv_sv39_svpbmt_disabled_Smode` |
| A-48 | PTE `A`/`D` 由硬件置位，不产生 page fault | M-U17 | MMU 回写通路 | A/D 置位用例 |

## MAS 局部决策（mas_memory.md，编号 A-49 起）

| 编号 | 假设 | 依据 | 影响 | 验证 |
|---|---|---|---|---|
| A-49 | LQ/SQ 深度 32、写合并逻辑每拍 2 组（MAS `M-L-01`） | 手册只给「全乱序、双发射」 | LSU 面积、停顿点 | 参数扫描 + 满队列定向用例 |
| A-50 | MSHR 满时 load 停顿、store 继续入 SQ（MAS `M-L-02`） | A-34 的上限约束下的取舍 | 吞吐 | A-LSU-7 |
| A-51 | 跨页非对齐访问两段都错时报低地址段错误（MAS `M-L-03`） | 手册未定义（`R3S1 §6.2.3`，PDF p82） | 异常返回值 | A-LSU-4 |
| A-52 | 部分重叠 store-to-load 不转发、重放；load 命中 4 拍（MAS `M-L-04`） | 手册未给转发规则 | 性能 | A-LSU-2、定向用例 |
| A-53 | 预取缓冲 2 项/通道；两次同 stride 触发；load 优先占 MSHR（MAS `M-L-05`） | `R3S1 §7.5.2`（PDF p95）只给通道数与 stride 上限 | 预取效率 | A-LSU-6 |
| A-54 | jTLB 表项数取 64（4 路 × 16 set）（MAS `M-M-01`） | `sram_list.md` U-04 建议 64 | TLB 容量 | A-MMU-1/2 |
| A-55 | jTLB set 索引 = `VA[33:30]`（MAS `M-M-02`） | 三种页尺寸下页内不变（推导） | 大页命中 | A-MMU-2 |
| A-56 | jTLB 每 set FIFO、uTLB 全相联 FIFO（MAS `M-M-03`） | 手册未给 TLB 替换策略 | 命中率 | 定向用例 |
| A-57 | A/D 由硬件置位；冲突重试上限 2 次（MAS `M-M-04`） | `memory_model.md` M-U17 建议假设 | 页表写入 | A-MMU-6 |
| A-58 | D-uTLB 每拍 3 路、I-uTLB 每拍 1 路并发查询（MAS `M-M-05`） | 双发射 + 取指/PTW 需求 | 时序 | A-MMU-1 |
| A-59 | PBMT=3 → page fault；PTW 单 walker，I 侧优先（MAS `M-M-06`） | 表 6.4 只写「保留」 | 异常路径 | A-MMU-8 |
| A-60 | PTE 权限错误先于最终 PMP access fault（MAS `M-M-07`） | `R3S1 §6.5` 的检查顺序 | 异常 cause | A-MMU-4、A-PMP-6 |
| A-61 | `satp` 保留 Mode 写入不生效（WARL）（MAS `M-M-08`） | 表 6.6 只列 0/8/9 | 配置健壮性 | 定向用例 |
| A-62 | `pmpcfg.A=10`（NA4）写入归一到 OFF（MAS `M-M-09`） | `R3S1 §6.4.1` 称不支持 NA4 | PMP 行为 | A-PMP-5 |
| A-63 | `pmpcfg[6:5]` 硬连 0；表项数不足时越界 CSR（`pmpcfg` 无效字/奇地址、`pmpaddr` ≥ `PMP_ENTRIES`）**不在实现集 → 读写都投递非法指令异常**（A-217；2026-11-13 前为「走哑寄存器读 0/写忽略」）（MAS `M-M-10`） | `memory_model.md` M-U9/M-U10 + A-217 | CSR 读回/异常 | A-PMP-4 + 越界地址 cause 2 用例 |
| A-64 | Sv48 大页判据「少于级数」（4 级 → 4）（MAS `M-M-11`） | `memory_model.md` M-U7 建议 | 大页识别 | A-MMU-2 |
| A-65 | PTW 算出 `SO=1` 的 PTE 地址 → access fault（MAS `M-M-12`） | `R3S1 §6.1.1`「SO 区域不能存放页表」（PDF p76） | 安全 | 定向用例 |
| A-66 | 不实现「软件回填」路径（MAS `M-M-13`） | `R3S1 §2.2.6` 只提及扩展（PDF p39）；`memory_model.md` M-U15 | MMU 功能面 | 范围评审 |
| A-67 | I-Cache tag 含 `PA[13:12]`（28 bit），容忍同一 PA 双份（MAS `M-C-01`） | VIPT 索引与 PA 索引不一致（推导） | 容量、无错命中 | A-C-2 |
| A-68 | I-Cache 预取缓冲 2 项；MSHR 4 项（MAS `M-C-02`） | 手册未给深度 | 面积 | A-C-4 |
| A-69 | 路预测失败只多 1 拍、命中后修正（MAS `M-C-03`） | `R3S1 §7.2.2` 未给修正规则 | 性能 | A-C-3 |
| A-70 | 回填 critical-word-first，32B/拍 ×2（MAS `M-C-04`） | `R3S1 §2.3.3`（PDF p39） | 延迟 | A-C-6 |
| A-71 | L1D 端口仲裁 LSU > PTW > cacheop；同 set 冲突等 MSHR（MAS `M-C-05`） | 手册未给仲裁 | 时序 | A-C-6、A-C-10 |
| A-72 | ECC 2 bit 错返回原始数据并置中断（不自造数据）（MAS `M-C-06`） | `R3S1 §7.7.2`（PDF p99） | 数据正确性 | A-C-9 |
| A-73 | R3S1 自身对 RVV 版本自相矛盾：表 1.3 写 `Version 1.0`（PDF p32 / printed 5），§8.1 正文写 `1.0-rc1-20210608`（PDF p101 / printed 74）。判定：**实现与测试按 RVV 1.0**，rc1 行视为过期摘要（与 R2S1 时代的 A-12 同结论，页码已按 R3S1 重述） | R3S1 表 1.3（PDF p32）、§8.1（PDF p101）、§3.1.6（PDF p50） | ISS 向量、RTL VU、arch-test V 子集 | RVV 1.0 定向用例；`vsetvli`/`vlenb` 语义比对 |

## 前端/译码 MAS 局部决策（mas_frontend.md，编号 A-74 起）

| 编号 | 假设 | 依据 | 影响 | 验证 |
|---|---|---|---|---|
| A-74 | 指令暂存器 = 8 组队列（每组 ≤8 条 + 元数据）（MAS `MAS-A-FE-01`） | U-FE-1；吸收 8 条/拍取指与 4 条/拍译码速率差 | 取指抖动 | `G-FE-2` + 看门狗 |
| A-75 | 取指组在首个预测跳转处截断，组最多 2 个 64B 行（MAS `MAS-A-FE-02`） | §7.2.4 每拍 1 条方向预测 | 组打包 | `G-FE-2` |
| A-76 | 跨 4KB 页的 32 位指令拆成两次翻译请求（MAS `MAS-A-FE-03`） | I-uTLB 一次翻一个 VA（PDF p79） | 边界取指 | `G-FE-3` |
| A-77 | L0BTB = 4 项全相联（地址 + 目标 + 有效）（MAS `MAS-A-FE-04`） | U-FE-9 | 第一级加速 | `G-FE-6` 变体 |
| A-78 | BHT 索引 = `PC[12:2] ^ GHR[10:0]`，GHR 16 位（MAS `MAS-A-FE-05`） | U-FE-4；容量固定 64Kb | 准确率 | `G-FE-4` |
| A-79 | BTB 表项 = `{tag[19:0], target[23:0]}`（44 bit）+ `{valid, way_pred, is_call, is_ret, 部分 tag}`（22 bit）（MAS `MAS-A-FE-06`） | U-FE-5；由 SRAM-17 宏宽度反推 | 目标范围 | `G-FE-6` |
| A-80 | 循环缓存装入判据：32B 内向后跳转被连续命中 2 次即装入，直接映射 1 项（MAS `MAS-A-FE-07`） | U-FE-7 | 功耗与命中 | `G-FE-5` |
| A-81 | 预取判定与预取缓冲归 `openpif_l1i`（前端不建预取端口）；同页约束由 L1I 执行，缓冲深度 W0 取 1 行（MAS `MAS-A-FE-08`） | U-FE-8；§7.5.1 同页约束 | 取指延迟 | `G-FE-8` |
| A-82 | IBP 索引 = `{GHR[7:0] ^ PC[11:4]}`，表项 = 23 bit 部分目标（MAS `MAS-A-FE-09`） | U-FE-6 | 间接分支 | `G-FE-6` |
| A-83 | 命中路 ≠ 预测路时用命中路更新顺序路预测表（MAS `MAS-A-FE-10`） | U-FE-10 | 功耗 | `G-FE-4` |
| A-84 | 同拍多条 call/ret 时 RAS 按组内顺序串行更新（MAS `MAS-A-FE-11`） | §7.2.7 只描述单条 | 返回预测 | `G-FE-7` |
| A-85 | BPU 只在退休提交点更新（1 条/拍），投机路径不更新（MAS `MAS-A-FE-12`） | U-FE-12；避免污染，正确性无关 | 训练延迟 | `G-FE-6` |
| A-86 | `fence.i` 等无效化完成后才放行取指，且在飞取指全部丢弃（MAS `MAS-A-FE-13`） | U-FE-13 | 自修改代码 | `G-FE-10` |
| A-87 | PRF = INT 96 / FP 64 / VEC 64（ptag 8 bit，0 为 x0，共 225 个编码）（MAS `MAS-A-ID-01`） | U-ID-1；旧 A-01 的 160（int96/fp-v64）按 RVV 拆分 | 面积/IPC | `G-ID-2` |
| A-88 | 无 checkpoint：ROB 存 `old_ptag`，冲刷时反向归还并回滚 RAT（MAS `MAS-A-ID-02`） | U-ID-2 | 恢复延迟 | `G-ID-2` |
| A-89 | 向量 uop 拆分粒度 = 128 bit/VSEW 向上取整；段式 load/store 按 field 拆（MAS `MAS-A-ID-03`） | §1.2.3（VLEN=128、segment）；手册未给粒度 | 向量吞吐 | `G-ID-4` |
| A-90 | 10 端口 = `alu0/alu1/mul/div/bru/falu/fma/fdiv/lsu0/lsu1`；矢量复用 falu/fma/fdiv（MAS `MAS-A-ID-04`） | U-FE-3；§2.2.3 矢量在 FPU 上扩展、§1.2.3 两条矢量流水线 | 全表映射 | `G-ID-8` |
| A-91 | 队列深度：int32/mul12/div8/bru16/falu12/fma12/fdiv8/lsu24/vec16（MAS `MAS-A-ID-05`） | U-ID-1；沿用旧 A-02「每类 32」并按 10 端口细分 | 面积/IPC | `G-ID-8` |
| A-92 | RN 分配前检查 ROB 与目标队列容量，二者同时满足才分配（MAS `MAS-A-ID-06`） | 防死锁 | 吞吐 | `G-ID-8` |
| A-93 | ROB = 128（M1 8 项 FIFO）（MAS `MAS-A-ID-07`） | U-ID-1；沿用旧 A-01 | 吞吐 | `G-ID-3` |
| A-94 | 冲刷界用 8 bit `tag`，同一 tag 在 256 条 uop 窗口内唯一（MAS `MAS-A-ID-08`） | 无手册依据；工程要求 | 冲刷正确性 | `G-ID-7` |
| A-95 | 拆分 uop 共享 `rob_idx` 组，异常只记组内最老 uop，退休按组边界对齐（MAS `MAS-A-ID-09`） | U-ID-3；保证精确异常 | 精确异常 | `G-ID-6` |
| A-96 | 协处理器 uop 只在退休确认后发送，且不进发射队列（走独立的 COP 退休通路）（MAS `MAS-A-ID-10`） | §12.2.1（PDF p145）「确认不在错误路径后才按序发送」 | COP 语义 | `G-ID-4` |
| A-97 | `mstatus.SPP` 复位值取 **1**（手册 R3S1 §19.1.2.1 p367 明示），偏离 RISC-V 规范默认 0；Spike/Sail 在该位不适用，差分按 waiver 忽略 | 手册 p367 原文「该位会被 reset 置 1'b1」 | RTL 复位、ISS 复位、差分判据 | m1_csr_trap 与 RTL 双方一致；difftest `--allow-spp` |
| A-98 | 未实现 CSR 地址（RV64 下不存在 RV32 高半影子，如 `0x343` 就是 `mtval` 本身；非实现集地址按 A-217 **读写都投递非法指令**）。**2026-11-13 口径变更**：原「读 0、写忽略、不抛异常」作废（RTL 侧已改）；ISS 一直按规范投递 illegal，故两侧现已收敛，Spike 差分仅在「Spike 对非实现地址返回内部值」的 oracle 侧仍记差异 | A-217；`spec/ip/csr.md` U-3 | CSR 译码默认分支 | `verification/testcases/directed/m3_csr_ext` C.4 + `wt_csr_unimpl`（cause 2 + `mtval` 逐条比对） |
| A-99 | 非对齐 vs 访问错误判决次序：`mxstatus.MM=1` 时非对齐访问按字节拆分，任一字节未映射/PMP 拒绝即报 **access fault 5/7**（`mtval`=原始 VA）；`MM=0` 或 Device 区域仍报 cause 4/6。跨页两段都错按低地址段优先。**AMO/LR/SC 不放宽**（仍要求自然对齐） | `R3S1 §6.5`（PDF p87）、`mxstatus.MM`（PDF p393）；手册未给优先级原文 | ISS/RTL 异常路径 | **已落地（2026-11-13）**：ISS 拆分 + RTL `openpif_lsu_m3` 拆分子状态机（跨页两页先翻译，异常时无部分写入）；`m3_misalign`（两方共跑）+ `tb_openpif_lsu_pma` T8–T12（含负向自检）；口径见 `../spec/memory_model.md` §4.6.1 与 `../spec/exceptions.md` §2.7 |

## L2 / BUSIF / CIU MAS 局部决策（mas_l2.md，编号 A-100 起）

> 编号按 M3-L2 任务的指派从现有最大号（A-99）续编；如主会话统一重编号，只需同步
> `spec/design/mas_l2.md §8` 与 `rtl/l2`、`rtl/bus`、`rtl/ciu` 的 `@agent-caution` 引用。

| 编号 | 假设 | 依据 | 影响 | 验证 |
|---|---|---|---|---|
| A-100 | W0 L2 = 256 KB / 16 路 / 64 B，set 数 256，`PA[6]` 分 bank，bank 内索引 `PA[13:7]`、tag `PA[39:14]` | `cache_mmu.md` §2 + `mas_backend.md` §5.2 推导 | 容量、命中 | 单测 T1/T2 |
| A-101 | L2↔BUSIF 增加 NC 线性通路 `l2_biu_nc_*`（`mas_backend.md` §5.7 表未列） | NC 需要出口，§7.8 只有 fill/wb | 接口 | 单测 T3 |
| A-102 | L2 侧 CMO 请求编码：`type=3` + 子操作在 `req_wstrb[1:0]` | 手册/RTL 未定义 | CMO 语义 | 单测 T4 |
| A-103 | WB 缺失时直接分配并把 16 B 合入新行（不先 refill） | L1D 整行 4×16 B 连续写回 | 写路径 | 单测 T2 |
| A-104 | W0 不实现 L2 ECC（`l2_csr_irq_ecc` 恒 0） | 本波无错误注入路径 | 错误上报 | lint + 单测末检 |
| A-105 | W0 单核：无 snoop filter / MESI 目录 / 旁路网；CIU snoop 通道空闲 | `CORE_NUM=1` | 一致性 | 文档 §11 |
| A-106 | `MCCR2[0]=PAE`；`MLLWP[(w/2)*8+PID]` 选 way；请求 `pid==0` 时用 `MLLCPID` | §5.5 只给字段名 | partition | 未测（W1） |
| A-107 | 回填给 L1 的 MESI：`M/E→E`、`S→S` | 单核独占 | L1 可写性 | 单测 T1 |
| A-108 | CMO `invalidate` 不回写脏行 | cbo.inval 语义 | 数据丢失风险由软件承担 | 单测 T4 |
| A-109 | refill 增加 `l2_biu_fill_rvalid`（§5.7 表无 valid） | 无 valid 无法区分「未到」与「数据为 0」 | 接口 | 单测 T5 |
| A-110 | 阵列 way-parallel（16 路同拍读）+ 每 way 一整行 SRAM；DIRTY 并入 MESI | SRAM-06 micro-block 的行为级等价 | 面积/延迟 | lint + 单测 |
| A-111 | BUSIF/AXI 与 L2 同频（1:1）；1:N 留 M4 CDC | §7.1 允许 1:1…1:8 | 时序 | 单测 |
| A-112 | 桥服务**任意** `AxSIZE`(1/2/4/8/16 B) 与任意 `AxADDR` 对齐（按字节选通/零扩展），只对 AXI 硬约束回 SLVERR：`AxSIZE>16 B`、`AxBURST≠INCR`、一笔 burst 跨 4 KB；跨 4 KB 的拆分由 AXI 主口做（§6.1，2026-11-13 修订：旧判据「只收 16 B 且 16 B 对齐」是 Linux boot M2 卡点） | M1 8 B 通道能力 | TB 环境 | lint + `tb_openpif_axi8_bridge` |
| A-113 | AXI 主口读槽 `N_RD=2`、每槽 FIFO 4 拍；`rready` 保守 | §7.3 的 42 信用在 W0 缩水 | 带宽 | 单测 T8 |
| A-114 | NC 事务 `AxCACHE=4'b0000`，cacheable 用 `4'b1111` | §7.4 | 属性 | 单测 T3 |
| A-115 | CIU 的 L1I 端口命名 `l1i_ciu_*`（§6.6 只列 L1D） | L1I 必须接入 L2 | 接口 | 单测 T7 |
| A-116 | 在飞深度：每 bank 1 笔、全局 1 refill / 1 wb / 1 NC（§5.8 的 MSHR 8 留 W1） | miss 全阻塞集成口径 | 带宽 | 单测 |
| A-117 | 替换 = tree-PLRU（手册 §5.1 写 FIFO） | 命中率 | 替换顺序 | 单测 T2 |
| A-118 | 复位后硬件 invalidate = 128 拍逐 set 清 TAG；不支持 `pad_cpu_l2cache_init_disable` | SRAM-05 无复位端 | 复位时序 | 单测 T0/T6 |
| A-119 | L1 侧响应无 ready，`rsp_ready` 恒 1，响应拍连续 | L1D/L1I 等待态直接消费 | 接口 | 全用例 |
| A-120 | PF 与 FILL 同样回 4 拍；PTW/保留 type 走 NC 单拍 | 与 `openpif_l2_ifill` 的最小 L2 行为一致 | 接口 | 单测 T7 |
| A-121 | verification 观测窗口 `[0x8000_1000, 0x8000_3000)`（`openpif_params_pkg::TEST_OBS_BASE/END`）是 **NC（可访问但不可缓存）** 窗口：LSU 对该窗口置 `l1d_req_bypass` → L1D 旁路队列 → L2 `l2_biu_nc_*` → AXI → 8 B 桥直达存储器 | 裸机 harness 只能观察存储器；写回式 cache 会让 signature/tohost 不可见 | 窗口内 store/load 不走 cache（数据区行为不变，写回/写分配策略不被改写） | 9 个 directed + lockstep + DC link |
| A-122 | 唯一存储器通路：取指与数据共用「AXI 主口 → 8 B 桥 → dmem」；`o_imem_*` 恒 0、`i_imem_*` 不消费 | harness 只提供一条 8 B 通道，imem/dmem 后端是同一块 RAM | 顶层端口形态（M4 再拆双桥） | 9 个 directed |
| A-123 | harness 忽略 `WSTRB=0` 的 8 B 写；退休 trace 在 tohost 命中时截断到最后一笔 store | 桥对未选通 lane 发空写；M3-L2 后 tohost 写晚于 store 退休 | 仅 TB（判据不变） | lockstep MATCH |
| A-124 | **不采用**「CIU↔L2 之间注入 CMO 单行 clean 让写回写穿到存储器」的方案（原型已实现并跑通，因把仿真专用的强制 clean 写进可综合路径而撤回） | 写回式 L2 在真机上不会因软件 store 就写存储器；把可见性交给 A-121 的 NC 窗口，cache 策略保持原样 | —（方案记录，避免重复设计） | mas_l2.md §9.3 记录取舍 |
| A-125 | `th.l2cache.call`（整表 clean）与 `th.l2cache.iall`（整表 invalidate）**复用 flush-all 引擎**：L2 侧只有 4 个 CMO 子操作编码（clean/invalidate/clean+invalidate 单行 + flush-all），没有「只 clean 全部」「只 invalidate 全部」。因此 `call` 实际执行 clean+invalidate（多失效，数据安全）、`iall` 实际执行 clean+invalidate（多写回，数据安全） | L2 子操作编码只有 4 个（A-102）；编码取值见本仓冻结编码表（`spec/ip/isa.md §2.10`），手册附录 B-4 未收录 ⇒ 相对手册标记 UNKNOWN | 只影响 CMO 指令的「强度」，不影响架构可见数据（后续访问按 miss 回填） | `m3_cmo`（`th.l2cache.call/iall` 段读回校验 + signature MATCH） |
| A-126 | core 的 CMO 请求方握手：CMO 走 CIU 的 **L1D 口**（`type=3`、子操作在 `wstrb[1:0]`），且 MUST ①先摆好 `type`/`wstrb`（`valid=0`）观察 `req_ready` **连续 3 拍为高**再拉 `valid`（flush 的 ready 依赖另一 bank 当拍空闲，会抖动）；②单行操作先做 L1D cacheop 并等 L1D 写回队列静默 2 拍，再发 L2 的 CMO | `openpif_l2` 的 `is_flush_in`/`other_idle_in` 只看「当拍」bank 状态；`l1d_l2_req_*` 是唯一到 L2 的请求口 | core 的 CMO FSM、CIU 的 L1D 口复用（L1D 与 CMO 二选一 + 响应按 `cmo_ciu_own` 分流） | `m3_cmo` 全用例（4 次 flush-all）+ `verification/tb/unit/tb_openpif_l2.sv` T4 的 flush 子用例 |

## 参考语料边界（编号 A-127 起）

| 编号 | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-127 | 厂商官方 TB（厂商 SMART testbench + testcases 副本，197 文件 / 4.7 MB）仅作**只读用例语料与行为参考**，不作设计输入、不作 `spec/ip/` 溯源、不进 `rtl/`/`verification/tb/`/`verification/testcases/` 交付物；其中 `tb.v` 硬绑厂商层次名（`x_ct_top_0.x_ct_core.x_ct_cp0_top...`、`core0_pad_retire*`）且 `tb.fl` 依赖站点标准单元库，故**不是**可直接挂载的 TB，只取 case 源码、crt0 退出/打印协议、地址映射与看门狗策略 | 用户 2026-11-13 指令（D-25）；提取记录见 `spec/design/provenance.md` §3.1.2、厂商官方 TB 说明 | 验证策略与 TB 结构（只取行为约定，不可拷）；DoD-5 溯源声明仍成立，因无厂商 RTL 进入交付物 | 厂商官方 TB内无 `ct_top`/`ct_core`/`cia_*` 模块（全目录检索，VERIFIED）；该语料已 gitignore 且不在 index/HEAD |

| A-128 | `official` 模式的核复位向量取 **0**（`verification/tb/vcs/tb_official.sv` 用 `openpif_core #(.RESET_PC(0))` 参数覆盖），`inst.pat` 落 `0x0`、`data.pat` 落 `0x4_0000`，**不做**「整幅镜像 +0x8000_0000 平移」 | 厂商 `tests/lib/linker.lcf`（text@0x0/data@0x40000/`__kernel_stack`@0xee000）与 `tb.v` 的装载方式；镜像内存在大量**绝对地址**（手写 asm 的 `li` 常量、`core_init.h` 的 MMIO 常量、C 侧 `(int*)0x...`），只有 PC 相对访问会随平移自洽。厂商 TB 参考 | TB 例化参数与装载映射；internal directed 用例仍用 `0x8000_0000`，两链路互不影响 | 本地流程脚本 `run_vendor_tb.sh --case <C>`全 18 例；`smoke_bus`/`ISA_IMAC` 的取指与数据访问地址落在 0 段 |
| A-129 | 厂商退出协议：退休（或写回）数据出现 `0x444333222` → **TEST PASS**，`0x2382348720` → **TEST FAIL**。仓内厂商官方 TB 说明把两者写反了，以 `logical/tb/tb.v` + `tests/lib/crt0.s`（`__exit`/`__fail`）为准 | 厂商 TB 参考（`tb.v` Part 3.1、`crt0.s` PART 5） | `tb_official.sv` 的判据；结果文件 `run_case.report` 文本 | `smoke_bus`/`ISA_ACO` 等 case 的 `run_case.report` 与日志 `RESULT` 行一致 |
| A-130 | 判据采样点是「退休指令写回数据」（`o_retire_vld && o_retire_has_rd && o_retire_wdata == magic`）**或**「`dmem` 写数据 == magic」（覆盖 `clib/vtimer.c: sim_end()` 写 `0xA001FF48` 的退出路径）；单发射下等于厂商「任一 pipe 的 wb data」 | 厂商 `tb.v` 比对 `rbus_pipe0/1_wb_data`、`ld_wb_preg_data_sign_extend`；本核单发射只有一个 `o_retire_*` 口 | TB 判据 | 同上 + 一次 `__fail` 负向（`crt0` 异常入口） |
| A-131 | printf 窗口 = `[0x01FF_FFF0, 0x01FF_FFFF]`（厂商 `tb.v` 的 `32'h01ff_fff0` 与 `clib/fputc.c` 的 `C9xx_LOG_PRINT_ADDR` 同值）；TB 对落在该窗口内的每个被 `wstrb` 选中的字节按地址升序 `$write("%c", byte)`，**不写入存储** | 厂商 TB 参考 | TB 的 MMIO 旁路；不做地址重定位 | `hello_world`（printf）日志中的 `[print]` 段 |
| A-132 | 双看门狗与厂商一致：总周期上限 `MAX_RUN_TIME = 0x3000000`（50,331,648）拍；每 `LAST_CYCLE = 50000` 拍检查「窗口内零退休」，任一触发 → TEST FAIL。两者可用 `+max_cycles/+idle_cycles` 覆盖（回归提速用，默认值不变） | 厂商 TB 参考（`tb.v` PART 2） | TB 终止条件 | FAIL 用例的 `REASON` 行 |
| A-133 | `.pat` 格式 = `Srec2vmem` 输出：`@<word_index>` 行首 + 4 个 **大端字节序** 32-bit 字；装载时 `w[31:24]` 写最低地址。`inst.pat` 基址 0x0、`data.pat` 基址 0x4_0000（`data.pat` 内 `@` 从 0 重新计数） | 厂商 TB 参考（`tb.v` PART 1 的 `ram0..ram15` 逐字节展开）；实测 `inst.pat` 首行 `b7014000` = `li x3,0x400000` 的 lui 编码 `0x004001b7` | TB 的 pat 解析器；本地流程脚本 `run_vendor_tb.sh`的编译产物 | 18 例全部能跑过 crt0 的 `li/csrs` 序列 |
| A-134a | **默认 `-march` 不带 `d`**（`rv64imafc_zicsr_zifencei_zfh` + `-mabi=lp64f`）：本条依赖已作废的 A-17。**2026-11-13 起 RV64D 已实现（A-17b）**，official 用例副本的 `-march` MUST 补 `d`（`rv64imafdc_...`，ABI 仍可留 `lp64f`，纯汇编用例不受影响）；`ISA_FP`/`ISA_IMAC`/`max_power_multicore_novec` 的 D 指令不再被汇编器拒绝 | 用户 2026-11-13 裁决（编译口径）+ X-02=2-01 | official 用例的编译副本 | `本地脚本 --all` 全量重跑（19 项）|
| A-134 | 工具链等价替换（不改厂商文件）：`tests/lib/Makefile` 里 `riscv64-unknown-elf-*` 用编译日志目录（`logs/`，属外部参考的厂商官方 TB 语料）下 `toolchain_shim/` 的符号链接指向 xPack `riscv-none-elf-*`；`-march` 去掉 `xtheadc/xtheadvdot`（xPack 15.2 拒绝），`-mtune=openpif` 删除；汇编兼容头把 厂商 A CSR 名（`mxstatus=0x7c0` … `msmpr=0x7f3`）、`sync/sync.i/sync.s/sync.is`、XTheadCmo 22 条、XTheadMemIdx（含 `lur*/sur*`）映射为**数值等价编码**；`clib/uart.c` 与 `clib/uart_A280.c` 同名符号冲突时保留 `uart.c` | 实测编译日志（`logs/<case>/build.log`）；厂商 A XTheadCmo/XTheadMemIdx 公开规范编码与 `rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_xt_decode` 逐值核对 | 仅 `logs/` 下的编译副本；厂商官方 TB 语料只读 | 18 例编译结果（`--list`） |

## RVC（RV64C）实现口径（编号 A-135 起）

| 编号 | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-135 | **RVC 的取指与展开口径**（as-built，2026-11-13）：① 取指数据面从「IFU 按 `va[3]` 选 8 B 双字」改为「IFU 回送请求地址所在的**整个 16 B 块**，core 按 `pc[3:0]` 切 2 字节对齐窗口」——RVC 的 32 位指令可能从块内偏移 14 起，需要跨块的两个半字，IFU 侧的 8 B 选择会丢掉它；② 32 位指令落在 16 B 块最后 2 字节时，core 保存低半字并发起**一次续取**（对下一块再走一遍 ITLB+L1I，代价约 4–8 拍，仅该情形发生）；③ 展开在 **ID 级**由 `openpif_core_defs_pkg::openpif_rvc_expand` 唯一给出（16→32 bit 等价编码，与 ISS `isa.ExpandCompressed` **逐编码等价**），展开后与 32 位共用主译码表/执行器；④ 保留/不支持编码 → 非法指令（cause 2），`mtval` = **零扩展的原始 16 bit 编码**，`mepc` = 该指令地址；⑤ 退休观测 `o_retire_len` 输出 log2(字节数)：`2'b01`=2 B、`2'b10`=4 B，`o_retire_insn` 在 RVC 时是低 16 位有效的原始半字 | `spec/ip/isa.md` §2.5（RV64C 范围与 gate）；`rtl/core/openpif_core_ifu_l1i.sv`（16 B 回送）；ISS `models/iss/internal/isa/compressed.go`（展开真源，638 条 16 位编码）与 `models/iss/internal/cpu/core.go:Step`（`pc & 1` 判据、`faultTrap` 的 mtval 口径） | IFU↔core 数据口宽度（64→128 bit）；IF 状态机新增续取路径（`if_straddle_q`/`if_lo16_q`）；ID 展开与 EX 的 `ex_orig_q`/`ex_len_q` 通路；退休 trace 的 len 字段 | `verification/testcases/directed/m1_rvc`（37 条断言：每族语义对拍 + 跨 8 B/跨 16 B 边界 + 14 条非法编码的 cause/mtval/mepc）+ 本地流程脚本 `lockstep_case.sh m1_rvc`MATCH；`openpif_rvc_expand` 与 ISS 的 **65536 条编码穷举对照**（0 差异，脚本产物 `temp/rvc_equiv/`） |
| A-136 | **跳转目标对齐口径 = IALIGN = 16**：`jal/branch/jalr` 只检查目标 `bit0`（cause 0）。因此 RV64C 下这三类指令**实际不会**产生指令地址非对齐异常（32 位编码的偏移恒为偶数；`jalr` 的 bit0 已被硬件屏蔽），与 ISS 的「取指时 `pc & 1`」判据一致。`mepc/sepc` 写入口本来就只清 bit0（`openpif_csr` 既有实现），不再改动 | Priv 1.12 §3.1.6.2（IALIGN=16 时 JALR 不因 bit1 报 cause 0）；`spec/design/mas_frontend.md` §9.2 的 IALIGN 口径；ISS `core.go:Step` | EX 级 `ex_jump_misaligned` 从 `[1:0] != 0` 改为 `[0]`；`exceptions.md` 的 cause 0 触发条件 | `m1_rvc`（`c.jalr` 到奇地址不产生 cause 0 且落在偶数地址）；既有 21 个用例回归（原 4 字节对齐代码不受影响） |
| A-137 | **`mtvec[1]` 的口径差异（未收敛项）**：RTL 的 `f_tvec_wr` 保留 `mtvec[63:2]`（IALIGN=16 下 2 字节对齐的向量基址合法），而本仓 ISS 在取 trap 向量时把 `mtvec[1]` 清零（`trap.go` 按 4 字节对齐口径）。因此「2 字节对齐的 `mtvec` 基址」在两侧行为不同。**用例规避**：`verification/testcases/directed/m1_rvc` 的 `trap_handler` 用独立段 + `link.ld` 的 `ALIGN(4)` 保证 4 字节对齐，回归用例均如此 | RISC-V Priv 1.12 §3.1.7（仅当 IALIGN=32 时 `mtvec[1]` 被屏蔽）；`rtl/core/openpif_csr.sv::f_tvec_wr`；ISS `models/iss/internal/cpu/trap.go` | 仅影响 2 字节对齐的 trap 向量基址（现有全部用例与 directed 用例都不用）；如需统一，改 ISS 或 RTL 的 `f_tvec_wr` 任一侧即可 | 全量 lockstep（`m1_rvc` 及既有用例）MATCH；差异本身由本条目登记，未在 RTL 侧改口径 |

## PMA NC（可访问不可缓存）窗口（编号 A-138 起）

| 编号 | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-138 | **PMA NC 窗口集合与优先级**（as-built，2026-11-13）：NC = 可访问但强制旁路 cache；**NC 优先于 SO** —— LSU 的拦截判据从 `pma_so(pa)` 改为 `pma_so(pa) && !pma_nc(pa)`，SO 段内除下列窗口外的地址仍拦截为 access fault（cause 5/7）。窗口：① `[0x8000_1000, 0x8000_2FFF)`（signature/tohost，A-121，值取 `openpif_params_pkg::TEST_OBS_BASE/END`）；② `[0x01FF_FFF0, 0x01FF_FFFF]`（厂商 printf，与 A-131 的 `32'h01ff_fff0`、`clib/fputc.c` 的 `C9xx_LOG_PRINT_ADDR` 同值）；③ `[0xB000_0000, 0xB03F_FFFF]`（PLIC 寄存器块，4 MiB；覆盖 vendor_tb `int_smoke.s` 的 `PLICBASE_M=0xb0000000` 与 `INTCLAIM = 基址 + 0x20_0004`（context 1 的 claim/complete，越出原 64 KiB 窗口）、`sleep_test.c` 的 `PLIC_BASEADDR`、`vtimer` 退出路径；4 MiB 上界按 PLIC 规范「每 context 间隔 `0x1000`、`0x20_0000` 偏移 = 512 个 context」取）；④ `[0x4004_0000, 0x4004_FFFF]`（CLINT 64 KiB；**2026-11-13 由 4 KiB 扩窗**，因 `openpif_clint` 的 MTIMECMP 在窗口内偏移 +0x4000）；依据 `clib/vtimer.c` 与 `sleep_test.c` 的 msip/mtip 访问；PMA 段 2 = APB/SO）；⑤ `[0x1001_0000, 0x1001_FFFF]`（APB 定时器 `SMART_TIMER_BASE`，64 KiB；依据 `clib/timer.h`）；⑥ `[0x1F00_5000, 0x1F00_5FFF]`（Debug Module program buffer，4 KiB；依据 `JTAG_DRV.vh` 的 progbuf 区）。④⑤⑥ 均落在 PMA 段 2/4（SO=1），修复前一律被前置拦截为 access fault（vendor_tb 的 `plic_int`/`dynamic_freq`/`sleep` 因此失败）。**不使用**交接里字面写的 `0x0B00_0000`：那个地址落在 APB 段 2 且没有任何 crt0/clib/official 用例访问，真正的 PLIC 基址是 `0xB000_0000`（少一个 hex 位）。RTL：`openpif_core_defs_pkg::openpif_pma_nc()`；`openpif_lsu_m3` 的 `LS_TLB` 拦截判据；l1d 的 `f_pma_so` 不改（它只用于强制旁路，NC 请求已由 LSU 置 `l1d_req_bypass`） | `厂商官方 TB:3`、`tests/cases/interrupt/int_smoke/ct_plic_int_smoke.s:20`、`tests/cases/sleep/sleep_test.c:4`；`设计计划文档` 第 2/17 行的 mcause=7 归因；`spec/ip/isa.md` §1.3 PMA 段表 | PMA 段 1（0x0100_0000–0x0200_0000）与段 4（0xB000_0000–0xFFFF_F000）的可访问性；official 用例 `hello_world`/`plic_int`/`dynamic_freq` 的 store 不再被前置拦截。**不影响** directed 回归（现有用例全部使用 RAM 与 signature 窗口） | `verification/tb/unit/tb_openpif_lsu_pma.sv`（2026-11-13 扩为六窗口）：T0 逐窗口边界取值（含 0xB03F_FFFF/0xB040_0000、0x4004_FFF8/0x4005_0000、0x1001_FFFF/0x1002_0000、0x1F00_5FFF/0x1F00_6000）；T1/T2/T3/T3a..T3d 的 store/load 在 printf、PLIC 基址与 claim 地址、CLINT（含 MTIMECMP[0] `0x4004_3FF8` 与 64 KiB 末 8 B `0x4004_FFF8`）、APB 定时器、Debug progbuf 上都真正发出 L1D 请求（bypass=1）且无例外、零 clean；T4/T4a..T4d 的段 1 其余地址与四个窗口外沿仍 `o_exc`=1/cause=7 且零 L1D 请求；T6 cacheable 地址 0x8000_4000 走正常路径（bypass=0）。回归：`utils/regress.sh --jobs 2` 全绿 |

## RV64M 乘除实现口径（编号 A-139 起）

| 编号 | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-139 | **RV64M 的 as-built 延迟（2026-11-13，M2；G-12 重写后更新）**：手册表 3.2 标称 `MUL` 类 4 周期、`DIV/REM` 3–20 周期、`*W` 3–12 周期（R3S1 §2.2.3 的基 16 SRT 微架构）。as-built：乘法为**组合 64×64→128，1 级流水内出结果**（比标称短）；除法/取余为**基 16 移位减**（每拍 4 商位 + 前导零跳过），**64 位 3–17 拍、`*W` 3–9 拍**（`1 + clamp(有效 nibble 数,2,m_max)`），**落在标称区间内** —— G-12 已消除此前的固定 65 拍偏差（M-11）；除零无快路径、与普通除法同拍数，语义（商全 1 / 余数 = 被除数 / `INT_MIN/-1` 溢出）不变。端口契约（rdy/busy/done + EX 阻塞）与操作码枚举未变。RTL：`rtl/core/openpif_exu_div.sv`（`nib_left_q`）、`rtl/core/openpif_exu_mul.sv`；MAS：`spec/design/mas_exu.md` §2、`spec/design/mas_backend.md` §2.4.1 | `spec/ip/isa.md` §2.2 的标称延迟；`spec/design/mas_backend.md` §2.4（目标微架构）；RISC-V 规范不规定 M 扩展周期 | 性能/周期计数（DIV 3–17、`*W` 3–9）；不影响功能判据与 lockstep（lockstep 比退休指令序列与写回值，不比周期） | `verification/tb/unit/run_div_unit.sh`（旧实现 + 主机 golden + 延时的三方逐笔比对）、`verification/tb/unit/tb_openpif_muldiv.sv` T10（基 16 拍数）；`m2_muldiv` 的 `RESULT ... PASS <cycles>` |

## RVV 向量单元实现口径（编号 A-140 起）

| 编号 | 假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| A-140 | **VU 的 CSR `vtype` 端口取 9 bit**（`{vill, vma, vta, vsew[2:0], vlmul[2:0]}`），而非 `mas_backend.md` §4.6 表格写的 17 bit。依据：同节给出的组成式就是 9 bit，17 bit 与 frontend §7.4 的 `uop_vcfg` 混淆；两者语义相同（`uop_vcfg` 额外含 `vl` 与 `vm`）。RTL：`rtl/vector/openpif_vu_defs_pkg.sv::vu_vtype_t`；文档：`mas_vector.md` §2.3/§9 | `mas_backend.md` §4.6 自相矛盾；frontend §7.4 的 `uop_vcfg` 为 17 bit | CSR ↔ VU 的端口宽度；core owner 集成时按 9 bit 接 | `verification/tb/unit/tb_openpif_vu.sv` T1/T2（`vill`/`vsew`/`vlmul` 全字段比对） |
| A-141 | **VU 有异常出口**：`vu_idu_wb_exc/cause/tval` 在两种情形非 0 —— ① illegal instruction（`cause=2`，`tval`=指令编码；触发条件：未知/VFPU 操作码、非法 `vtype`、`vill=1`、`vstart≠0` 且 `csr_vstart_zero_req_i=1`）；② 向量 load 逐元素 fault（`cause=5`，`tval`=地址，`vstart`=元素号）。同时 **`vstart≠0` 的运算类续算在硬件上真实存在**（由 `csr_vstart_zero_req_i` 选择「非法」还是「续算」），因为中断恢复路径需要它 | `mas_backend.md` §4.2/§4.6 原写「VU 无异常出口、`exc` 恒 0」「运算类 `vstart≠0` 一律非法」，与 `AC-VU-01`（非法 `vsew` → `mcause=2`）、`AC-VU-05`、`G-ISA-V-2`（faults-only-first 后 `vstart`=k 且重入正确）冲突 | IDU 的写回包解码（`exc/cause/tval` 统一处理）；CSR 的 `vstart` RMW | T2/T15/T16/T20；`mas_vector.md` §4/§9 |
| A-142 | **向量访存旁路（取代 BLK-01 的「VU 无访存口」部分）**：`openpif_vu` 暴露 8B 通道 `vu_mem_req_*/vu_mem_rsp_*`，实现 `vle/vse` 单位步长（含跨 64B 行、跨 4KB 页拆分与逐元素 fault），用于本波独立验证。`mas_backend.md` §4.6 的 `BLK-01`（VU 与 LSU 之间无信号、矢量访存全在 LSU）在本波**被 A-142 的裁决取代**：`vu_mem_*` 保留为一条与 `lsu`/`spl` 同级的访存流（见「依据」列） | 任务书（Wave B）要求本波把 `vle/vse` 做成可验证 RTL；与 BLK-01 冻结项直接冲突。**已裁决（Main 2026-11-13）：保留旁路、按「LSU 端口仲裁」接入（`vu_mem_*` 与 `lsu`/`spl` 三方同级仲裁）；不退役。若将来退役 MUST 同时把 `VOP_VLE/VSE` 判非法，否则 `req_rdy=0` 会停等** | `rtl/core/**` 集成（本波未改）；LSU 侧三方仲裁 | T17/T18/T19/T20（beat/split 计数、跨行/跨页、写回、fault）；`mas_vector.md` §3.3 |
| A-143 | **LMUL>1 按寄存器组切片执行**：VU 单个 128 bit 切片最多 16 元素，`vl > 16` 或 LMUL>1 时由上游（IDU 序列器）按 ⌈LMUL⌉ 片拆分，每片最多 16 元素；VU 侧**无跨片状态**（切片号、逐片 `vstart` 推进在上游）。`vsetvl` 的 `VLMAX`/`vl` 计算仍按完整 LMUL（如 SEW=8,LMUL=8 → VLMAX=128） | `mas_backend.md` §4.4「LMUL>1 时按寄存器组分批」；VU 无本地 VR 堆（C-2），单 uop 只承载 128 bit 操作数（BM-6） | IDU 序列器；向量指令的 uop 数 = ⌈LMUL⌉ | T1（`VLMAX` 计算覆盖 LMUL=1 与 SEW=16 的 8 元素）；跨片序列器属下一波（`mas_vector.md` §8） |
| A-144 | **VU 的 as-built 拍数**（2026-11-13，Wave B）：固定前缀 4 拍（2 拍占口 + 1 译码 + 1 写回）；元素运算 `4+elems`、除/余 `4+elems×(SEW+1)`、`vle` `4+Σ(1+3×beats)`、`vse` `4+Σ(1+2×beats)`，1 元素/拍、除法 1 商位/拍。**不承诺**与手册标称的矢量吞吐（§1.2.3「两条矢量流水」）一致 | 本波以「语义正确 + DV 可验证 + lint 0/0」为先；除法为 1 商位/拍（与标量 G-12 *之前*的取舍同源；标量已于 G-12 换基 16，见 `A-139`） | 性能计数/PPA 评估；后续可把 VP0 扩到 4 lane/拍或换 SRT 除法 | `verification/tb/unit/tb_openpif_vu.sv` T21（5 类指令的拍数硬断言）；`mas_vector.md` §5 |
| A-145 | **16 bit 浮点有两种解释：Zfh 的 half 与 FXCR.BP16 选中的 bfloat16（2026-11-13）**。`FXCR`（0x800）**bit31 = BP16**：置 1 后 16 bit 操作数按 bfloat16 解释（exp 8 / frac 7 / bias 127，位型即 fp32 高 16 位），置 0 为 IEEE binary16。判别证据（official `ISA_FP` 源码 `logs/vendor_tb/ISA_FP/build/ct_fpu_smoke.s`）：① 首句 `FPUBP16SET 1` 写 fxcr bit31，`:1700` 才 `FPUBP16SET 0`；② `BP16_INST98` `fcvt.h.s(0x7E000000)` 期望 `0x7E00`（bf16 取高 16 位；half 必上溢 `0x7C00`+OF）；③ `BP16_INST99` `fcvt.s.h(0x7FA0)` 期望 NV（bf16 下 quiet 位=frac[6]=0 → sNaN；half 下是 qNaN，不该置 NV）；④ `BP16_INST36/37` `fmax.h(0x7FA0,-0.0)` 置 NV vs `fmax.h(0x7FF8,-0.0)` 不置 NV（只有 bf16 的 quiet 位能区分）；⑤ 反证：切回 half 后 `:1704` 起 `ADDS_H(HpsNaN=0x7C01, 0x5000)` 期望 `HpqNaN=0x7E00`。因此 `ISA_FP` 期望的 `0xFFFF_FFFF_FFFF_7FC0` 是 **bf16 规范 qNaN**，不是「Zfh 不做 NaN 规范化」；本核的 Zfh 保持 IEEE（`0x7E00`）。**位号裁决**：图 19.50 的 OCR 给 RM=[31:30]、BF16=bit6，与厂商用例（bit31=BP16、bit23=QNANCH、RM 写 bit24）冲突 → 以用例为行为基准，RTL 取 **bit31 为 BP16 真存储**并接到 `openpif_fpu.i_fmt_bf16`；bit6 保留存储、不驱动语义（图 19.50 该单元格记为**存疑**）；RM 仍只由 `fcsr.frm` 承载。**未定项**：① `QNANCH`（bit23，0=ck860 兼容 / 1=IEEE-754）本核未建模——bf16 段的期望在纯 IEEE bf16 下已自洽（规范 qNaN `0x7FC0`），但若出现依赖 ck860 NaN 载荷行为的向量需重判；② bf16 下的 Zfa `FLI` 无用例覆盖，实现取「fp32 常量高 16 位」（Zfa 常量在 bf16 上均可精确表示，仍记 [INFERENCE]）；③ bf16 下的 `FROUND`/`FROUNDNX` 走 bf16 的 flt2i→i2flt（阈值 bias+frac=134），无用例，按同一规则实现| 厂商官方 TB 用例源码（只读语料，A-127）、R3S1 §19.6.1.1（PDF p419–p421：BF16 位「置高后按 BFloat16 解释」）、图 19.50；`mas_backend.md` §3.2/§3.2.1/§3.3（D-MAS-BE-23）| `openpif_fpu` 的 `i_fmt_bf16` 端口与 4 套 DW 实例、`openpif_fpu_defs_pkg` 的 `fpu_efmt/fpu_e_*`、`rtl/core` 的 FXCR bit31 与 `fpu_unbox_efmt` 读口、ISS 的 `fmtBF` 与 `fxcr` 模型| `verification/tb/unit/tb_openpif_fpu` T36–T45（`-DOPENPIF_TB_FPU_NEG_ZFHNAN` 证明 Zfh 断言锁 0x7E00、`-DOPENPIF_TB_FPU_NEG_BF16` 证明 bf16 断言真在测模式位）；`utils/regress.sh --jobs 2` 全量；official `ISA_FP` 的 `BP16_INST*` |
| A-149 | **本地 FPU stub 与真 DW 宏的等价性边界（2026-11-13）**：`rtl/common/openpif_fpu_dw_stub.sv` 是本地 Verilator/VCS（含官方 TB）的仿真替代，端口与 `DW_fp_*` 一一对应。① `openpif_dw_fp_mac` 已改为**单次舍入的融合乘加**（`beh_mac`：128 bit 精确乘积 + 同基对齐 + round-to-odd + 一次 `beh_pack`），不再是 `beh_mult`+`beh_addsub` 的双舍入（后者在乘积下溢成 ±0 时丢符号，official `ISA_FP` 的 `fmadd.h ... → -0.0` 即此因）；② 对拍口径：`beh_mac` 与 Fraction 精确 oracle 在 4 格式 × 5 舍入模式 1955 条随机向量上逐位 + 标志一致，`beh_addsub` 另 7950 条一致；负向锁死为 `tb_openpif_fpu` **T48**（双舍入陷阱 `2^-20`：融合给 `0x0010`，旧双舍入给 `0x0000`）；③ **已知差异**：ISS 的 `fpFMABits` 在 binary64 上有 1–2 ulp 偏差（Fraction 复核显示 RTL 正确），现有 D-FMA 定向向量未触发，如需 D-FMA lockstep 覆盖须先修 ISS；④ 签核仍以 <EDA_NODE> `.pvl` 真宏为准，stub 结果不替代真宏验证| `ISA_FP` 的 FMA 段失败取证（乘积下溢丢符号）；Boldo-Melquiond 的 round-to-odd 正确性；`spec/design/mas_fpu.md` §3| stub 的所有消费者（本地 Verilator 回归、`--sim vcs`、official TB）；ISS 的 FMA 精度待修| `temp/ab` 下的向量对拍（收尾后随仓删除）；`tb_openpif_fpu` T48；`utils/run_vendor_tb.sh --case ISA_FP` |
| A-146 | **PMP 的 NAPOT `pmpaddr` 全 1 = 覆盖整个物理地址空间**（base=0、size=2^PA_W），**不是**「保留编码、不匹配任何地址」。依据：priv spec 的 NAPOT 定义使 size=2^(ones+3) 超过实现位宽；OpenSBI `lib/sbi/riscv_asm.c::pmp_set(log2len=XLEN)` 正是写 `pmpaddr=-1` 给 domain 开整空间 RWX（boot 现场实证：`pmpaddr[3]=0x3fff_ffff_ff cfg=0x1f`，若判不匹配则 S 态内核入口 `0x8020_0000` 取指被拒，`mcause=1/mtval=PA`）。**修订 A-46 的「表 6.8 末档 = 保留」读法**：手册表未列该档，按 priv spec 原文补全 | `spec/ip/memory_model.md` 表 6.8 未列全 1 档；A-46 早期读法为「保留」 | PMP 匹配（RTL `rtl/mmu/openpif_pmp.sv::f_hit`、ISS `napotRange`）；M/S/U 态鉴权 | RTL：`m3_pmp`/S 态取指用例；ISS：`TestPMPNapotGranules`（全 1 → 覆盖 0 / mmuTestBase / 2^39）；boot：OpenSBI 交棒内核；定向用例 `verification/testcases/directed/m3_pmp_napot_full`（正例 S 态取指/远端 load-store 放行、负例 cfg=0x18/0x19 分别报 mcause=1/7、对照 4 KB NAPOT 窗口外必 fault；改回旧读法该用例必 FAIL） |
| A-147 | **APB 子区 `0x0800_0000..0x08FF_FFFF` 为可写哑区（NC、写忽略）**（2026-11-13）。依据：厂商 stress 用例（`max_power_*`/`didt_*`）对 `0x0822_1068` 做 `sd`，该地址落在 PMA 段 2（APB、SO=1）；我们的口径是「SO 段除已开 NC 窗口外一律 access fault」，与厂商标定平台不符。若硅片实测该区报错，应把该窗口收回 | 段 2 的窗口尺寸按 A-19；厂商标定平台该区行为手册未写 | `openpif_pma_nc()`；SO/fault 判据 | RTL：PMA 单测（窗口内 8B store bypass=1 无例外、窗口外仍 fault）；official `max_power_*`/`didt_*` |
| A-148 | **XThead 的 IA/IB 与 CondMov 语义以 `thead_xthead_v2_1_0.pdf` 原文为准**（2026-11-13）。① `th.<l|s>…{ia,ib} rd,(rs1),imm5,imm2`：`bits26:25=imm2`、**`bits24:20=imm5`（5 bit 有符号立即数 -16..15，不是 rs2）**；IA 先访问 `mem[rs1]` 再 `rs1 += sext(imm5)<<imm2`，IB 先加后访问（§9.1.1～§9.1.22）。② `th.mveqz/mvnez rd,rs1,rs2`：条件不成立时 **rd 保持不变**（原文 "the value of rd does not change"），**不是写 0**（§8.1.1/§8.1.2）。若与早期社区二手描述（如「IB 用 rs2 且零扩展」「CondMov 否则写 0」）冲突，MUST 以本表与 `spec/ip/isa.md` §2.7/§2.9 的 as-built 表为准 | 规范 PDF 原文 + 厂商标定用例 `C906_THEAD_ISA_EXTENSION.s`（`mveqz x7,x8,x4` 之后断言 `x7` 仍是旧值） | XT 轨（RTL + ISS + 用例） | 已落地：`openpif_xt_decode` 22 + 2 条、ISS `xtIdxLoad/xtIdxStore/xtCondMov`、`m3_xt_memidx`（IA/IB 26 检查）与 `m3_xt_arith`（CondMov 5b 段）PASS + MATCH |
| A-150 | **SO（Device）段的数据访问改为「强序旁路」（NC、不 cache、不 fault），取指与 PTW 仍按 SO 拒绝**（2026-11-13）。依据：手册把段 1（print 等特殊函数写）/段 2（APB）描述为「strong order 保证访问一定从 core 发出到总线」，**未规定数据访问 access fault**；厂商用例依赖设备写可达——`ISA_FP` 写 `0x1000_0000`（段 1，`sd ra,0(gp)`）、`didt_wfi_novec` 写 `0xB400_D000`（段 4）。实现：`openpif_pma_nc()` 增加 `in_so_dev = openpif_pma_so(pa)`，于是 LSU 的 `so && !nc` 拦截判据对数据访问不再触发；IFU（`openpif_core_ifu_l1i.sv`）与 PTW（`L1D` 的 PTE 判据，M-M-12）直接调 `openpif_pma_so()`，不受影响。**A-146/A-147 的窗口成为本条的显式子集，保留作历史与回归锚点** | 手册对 SO 的语义（strong order）与「是否可访问」未分开描述；A-138 的 NC 窗口枚举是逐个 case 补的，已不经济 | LSU 数据通路、TB 的设备模型、`m3_fault`/`m3_cov` 的 SO 断言 | RTL：`m3_fault`（PTW 在 Device 段仍 fault）PASS 2397 MATCH、`m3_cov` PASS 8405 MATCH、`verification/tb/unit/tb_openpif_lsu_pma.sv` T0/T4f/T4g；official：`ISA_FP`/`didt_wfi_novec` |
| A-151 | **official 用例的 M2 判据工具链口径**（2026-11-13）：official `ISA_*` 的 M2 判据按「**任一已执行工具链列 PASS 即算 PASS**」，且报告必须同时列出三列（`default`=xpack 无 D、`D_on`=xpack+D、`xuantie`=厂商 A V2.8.1，**签核口径**），并打印「实际命中列」。理由：厂商 全量例是功能验收语料，`ISA_THEAD` 依赖 厂商 A 助记符（`mula`/`ldd`/`sdd`/`prefetch.w`），xpack 汇编器**没有**这些助记符 → `BLOCKED`（无法构建），**不是功能失败**；厂商 A 口径下 19/19 PASS。**被拒方案**：① 只用 xpack 列 → `ISA_THEAD` 永为 BLOCKED、M2 与「功能是否实现」脱钩；② 报告里人工挑列 → 不可复现。落地：`utils/report.py::official_isa_all_pass()`（按列取最优 + `OFFICIAL_COL_LABEL` 列标签）、`plan/vendor_tb.md §5.1`；证据 `logs/vendor_tb/summary_xuantie.txt`（19/19 PASS）与 `summary_D_on.txt`/`summary.tsv` | 功能验收 vs 工具链能力区分 | 报告 §3 三列表与 §6 的 M2 行 |
| A-152 | **`rdtime` 的 TB/ISS 建模与「不参与 lockstep 比对」约束**（2026-11-13）：`time`（0xC01）按 A-25 取 **CLINT mtime**。RTL：`openpif_core` 新增输入 `i_mtime[63:0]`（无默认值，VER-721），`USE_RTL_PIC=1` 时内部取 `openpif_pic_top` 的 mtime（与 MTIMECMP 同源），否则取该端口；`openpif_csr` 的 `CSR_TIME` 直接读它。TB：harness 用每拍 +1 的 64 bit 计数器（`--mtime-step` 可配，默认 1），`tb_boot`/`tb_official` 接 `tb_official_mmio.o_mtime`（CLINT 模型的 mtime，保证内核 `rdtime` 与 MTIMECMP 同源），`tb_openpif_core`/`tb_openpif_core_dbg` 用本地周期计数器。ISS：`csr_defs.go` 的 `time` 返回 `c.Cycles`（与 `cycle` 同源），单测 `TestCSRTimeAdvances` 只断言「单调递增 + 首读非 0」。**约束**：`rdtime` 的**值不参与 lockstep 比对**（两侧计数器不同源，数值本就不同步；见 `plan/lockstep.md`）；定向用例只可断言「同一次运行内单调递增」（`m2_trap_su` 的 T-rdtime，反证：`i_mtime` 接 0 时必红） | R3S1 §19.3.2；A-25；lockstep 契约 | `m2_trap_su` PASS/MATCH（含负向自证）、`TestCSRTimeAdvances` |
| A-153 | **ISS 的 `fcsr` 别名写曾清掉 `frm`（2026-11-13，已修）**：`models/iss/internal/cpu/csr_defs.go` 里 `fflags` 的写钩子写成 `f&^mask|in&mask`。Go 的 `|`、`&`、`&^`、`<<` **同优先级、左结合**，实际算成 `((f &^ mask) | in) & mask` → `csrw fflags, 0` 会把整条 `fcsr`（含 `frm`）清掉。症状：`csrw frm,1` 后紧跟 `csrw fflags,0`，`frm` 读回 0，于是 `rm=DYN` 的指令全退回 RNE（RTL 侧本来正确）。**取证**：定向探针 `temp/frm_probe`（`fcvt.h.s(1e30)` 溢出 + `rm=111`）：修复前 ISS 四个 `frm` 全给 `0x7C00`、RTL 给 `0x7BFF`（RTZ/RDN）；修复后 RTL 与 ISS **signature MATCH**（w0=0x7C00、w4=0x7BFF、w6=0x7C00〔指令固定 rm=000，`frm` 不生效〕、w8=0x7C00、w10=0x7BFF、flags=0x05）。**结论**：这是 ISS 单侧缺陷，RTL 无缺陷；FCVT 溢出分支 `rm=2/3` 是**可覆盖**路径（用 `rm=111` 编码即可）| Go 运算符优先级（`|`/`&` 同级）；定向探针 `temp/frm_probe` 的 RTL↔ISS 对拍 | ISS 的 `fflags`/`frm`/`fcsr` 别名写；覆盖率归因（CovOwner 曾报『frm 没传到 CVT』）| `models/iss/internal/cpu/csr_frm_cvt_test.go`（frm=RNE/RTZ/RDN/RUP 四档 + 固定 rm=000 对照）；`utils/rtl_sim.sh --case temp/frm_probe` 的 signature MATCH |
| A-154 | **shareable 判定来源 = PMA 窗口（不是 PTE）**（2026-11-13，`D-M4-01` / 用户决策 `1-03`）。RISC-V 把 shareability 定义在 **PMA** 层；R3S1 p91「shareable && cacheable 页由硬件维护一致性」正是指 PMA 属性，而 PTE 里没有（也不该有）shareable 编码。手册未给该属性的编码来源 ⇒ **UNKNOWN**：本仓按「段 0 cacheable DRAM 区」推定，窗口参数 `openpif_params_pkg::SHARE_BASE/SHARE_END`（默认 `0x8000_0000..0x87FF_FFFF`，128 MiB），判定函数 `openpif_core_defs_pkg::openpif_pma_sh(pa)`。**参与一致性广播的完整判据是三条件**：`pma_sh(pa) && !pma_nc(pa) && !pma_so(pa)`（三者都是既有语义，不新增一条）。被拒方案：用 PTE `RSW[1]` 当 shareable（是本仓发明、偏离 PMA 口径、且要改 `rtl/core/openpif_lsu_m3.sv` 的 DTLB 出位）。 | 手册与 RISC-V 特权规范对 shareability 的定位（PMA）；R3S1 p91 | 多核一致性广播的触发条件（cluster `openpif_coh`）；不参与广播的地址保持 C1 行为 | `spec/design/mas_cluster.md §4.5/§8`；用例 `m4_coh_mp`/`m4_coh_sb`/`m4_coh_iriw`/`m4_coh_smpen` |
| A-CL1-01 | **M4-C1 的一致性范围 = 仅 non-shareable 页（软件维护）**（2026-11-13）。C1 的 cluster 是「每核私有 L2、无 L1 一致性」的过渡态：跨 hart 共享数据 MUST 落在 `openpif_pma_nc()` 的 NC 窗口（如 `0x8000_1000..0x8000_2FFF`），由软件保证顺序与可见性。手册要求 4 核共享 1 个 L2（R3S1 p88）并硬件维护 shareable 页一致性（p91），**C1 明确不符**，C2 消除。 | 手册 p88/p91 与 p91「non-shareable && cacheable 由软件维护」的组合口径；`plan/m4_plan.md` §8.1 D-1 | cluster 的一致性行为；任何依赖硬件一致性的软件在 C1 上静默出错 | `spec/ip/scope.md §3.1`（范围声明）、`spec/design/mas_cluster.md` §8.2 G-C1-1；`verification/testcases/directed/m4_smp_basic`（共享数据全部落在 NC 窗口） |
| A-CL1-02 | **`mip` 外部中断引脚的位号按 RISC-V 特权规范 §3.1.9 修正**（2026-11-13）：SSIP=1 / MSIP=3 / STIP=5 / MTIP=7 / SEIP=9 / MEIP=11，bit0 保留。as-built 的 `openpif_csr::mip_ext` 曾整体右移一位（`msip`→bit2、`meip`→bit10），而仲裁侧 `pending[IRQ_*]`、`MIE_MASK`、`MIP_WMASK` 一直是规范位号 ⇒ 6 根 `i_irq_*` **永远无法被仲裁到**；单核用例把引脚全接 0，故历史上未暴露。修正后 cluster 的 CLINT MSIP 唤醒才成立。 | 本仓既有 `IRQ_MSI=3/IRQ_MTI=7/IRQ_MEI=11` 常量与 `MIP_WMASK=0x2222`；RISC-V 特权规范 §3.1.9 | 全部中断路径（外部引脚 → mip → 仲裁） | `verification/testcases/directed/m4_smp_basic`（MSIP 唤醒 3 个从核）、 第五波 |

## 手册缺口审计波次（编号 A-155 起，2026-11-13）

三份逐章缺口审计（`../plan/manual_gap_audit/part-A.md` §4/§5 前的矛盾表、`part-B.md` §3、`part-C.md` §5）
中的手册自相矛盾、手册↔实现冲突与 UNKNOWN 在此逐条登记。**编号规则**：按 part-A（U1–U4、
M-2–M-15）→ part-B（C-01–C-12）→ part-C（U-C-1–U-C-13）顺序连续分配 A-155…A-197，共 43 条，
无空号无重号；「原始编号」列是审计件里的行号，便于反向检索。

缺口**排期**不在本表，见 `../plan/gap_closure.md`（GC-01…GC-32）；本表只回答「手册怎么说、
本仓怎么定、影响什么、怎么验」。

| ID | 原始编号 | 手册页 / 取值冲突 | 本仓决策 | 影响范围 | 验证方式 |
|---|---|---|---|---|---|
| A-155 | part-A U1 | p46 表 3.3 要求 RISC-V 原子语义（含 aq/rl），未给 SMP 下的可观测性判据；RTL `openpif_amo_decode`/`lsu_m3` 把 aq/rl 正确译码后忽略 | 单 hart 且无乱序存储时忽略 aq/rl 不可观测 ⇒ **保留现状**；SMP 原子性承诺冻结为「未保证」，C2-2 落地前不得宣称（`../spec/scope.md` §3.1） | RVWMO 可观测性、`m2_amo` 判据 | C2-2（GC-03）落地后跑 litmus（MP+amo、跨核 lrsc）；在此之前 `m2_amo` 只作单核判据 |
| A-156 | part-A U2 | p50/p368：`MISA` 复位值 bit21(V)=1，但 core 无 OP-V 译码 | `misa` 仍按只读常量输出**手册值**（A-32：信息性字段，不作使能依据）；修法是补齐 VU（GC-01），不是改写 `misa` | `misa` 回读、对外能力声明 | GC-01 完成前：`vsetvli` 报 cause 2 与 `misa.V=1` 并存，登记为已知偏差；完成后断言二者一致 |
| A-157 | part-A U3 | PMP 条目数：表 4.3（p63–64）列 64 项 vs 图 6.5（p84）只到 entry15 | **16 项**（`PMP_ENTRIES=16`，ch6 为准）；`pmpaddr16…63`（`0x3C0–0x3EF`）、`pmpcfg4…14`（`0x3A4–0x3AE`）**不在实现集 → 读写都报 cause 2**（A-217；2026-11-13 前为「A-30 读 0/写忽略」）；`-DOPENPIF_PMP_64` 时上述地址全部合法 | `openpif_pmp`、CSR 解码、OpenSBI 配置 | `m3_pmp_napot_full` + 越界地址 cause 2 用例（0x3C0 读写、0x3A4 读写）；16 项满足 OpenSBI/domain 配置 |
| A-158 | part-A U4 | 图 19.50（p419）只描述 `FXCR.BF16`(bit6)，RTL 另有 `BP16`(bit31) 且两者都真实存储 | **BP16 驱动 FPU 的 16 bit 解释**（1=bfloat16、0=IEEE binary16，A-145）；`BF16` 位保留存储但不变更数据通路 | `fxcr` 回读、FPU `i_fmt_bf16`、`m2_bf16` | `m2_bf16`、`m3_fp_bf16_cov` PASS；原厂位图确认后若冲突只改位映射不改数据通路 |
| A-159 | part-A M-2 | p45 表 3.2 写 `MULHS`，附录 A-2 写 `MULHSU`（同一指令两个名字） | 按标准 RV64M 的 **`MULHSU`** 实现（RTL/ISS 已如此），`MULHS` 记手册笔误；`../spec/isa.md` §2.2 措辞已改（本波） | 译码表、`m2_muldiv` | `m2_muldiv` 四符号组合 + rv64um 全 pass |
| A-160 | part-A M-3 | p54 表 3.9 表头「执行延时（LMUL=1）」出现在 Cache 指令表（LMUL 是向量概念） | 记手册笔误：Cache 指令延时按「阻塞/不定周期」处理；不存在「向量 Cache 指令」 | `../spec/isa.md` §2.10 延时口径 | 文档 review（`rg 'LMUL' spec/ip/isa.md` 仅命中说明句） |
| A-161 | part-A M-4 | p54–55 表 3.10 只给 SYNC/SYNC.S/SYNC.I/SYNC.IS 四个名称，无广播域/延时定义 | 编码取 厂商 A 公开语料（`0x0180_000b`…`0x01b0_000b`）；语义 = 单 hart 顺序点，`.i/.is` 复用 `fence.i` 整表失效；跨 hart 广播归 GC-03 | `openpif_xt`、FENCE 顺序点 | `m3_xt_sync` PASS；GC-03 落地后补跨核用例 |
| A-162 | part-A M-5 | p57–58 表 3.12 声明 29 条协处理器指令「功能由用户定义」，同时要求 `CUSTISAEE`/`COPINSTEE` 硬件阻止同时为 1 | `COPINSTEE` 位号未知 ⇒ 不建模（A-31），门控只按 `CUSTISAEE`；指令族整体未实现（GC-04） | 门控矩阵、COP 译码 | GC-04 落地时先冻结位号，再补 `(A=0,B=1)` 门控用例 |
| A-163 | part-A M-6 | p68 表 4.7 列 `shint`(0x5C6)/`shint2`(0x5C7)，附录 C-5 的 19.5.1 组 16 条没有它们 | 功能**不建模**（附录 C 为准）；**但地址已在实现集内**（`f_csr_impl()` 含 `CSR_SHINT`/`CSR_SHINT2`，全宽存储）⇒ 读回写入值/写忽略、**不陷入**（A-217 只作用于实现集外地址）。2026-11-13 前的「按 A-30 读 0/写忽略」表述已作废 | S 态扩展 CSR 面 | `m3_csr_ext` 中 0x5C6/0x5C7 读写不产生 cause 2；原厂确认后再议功能 |
| A-164 | part-A M-7 | 表 4.3/4.4/4.5 的 `pmpcfg0,2…14` + `pmpaddr0…63` 与图 6.5 的 16 项冲突 | 与 A-157 同一处置（16 项，ch6 优先）；本条只登记**手册侧**矛盾，不重复实现口径 | 同 A-157 | 同 A-157 |
| A-165 | part-A M-8 | 文档↔RTL 冲突：`../spec/isa.md` §2.5、`openpif_core_defs_pkg.sv` 头注释、`models/iss/internal/isa/compressed.go` 头注释都写「C.FLD/C.FSD/C.FLDSP/C.FSDSP 不实现（A-17）」，但展开表已实现（A-17b） | **以 as-built 为准**（A-17b）。本波已修 `../spec/isa.md` §1.1/§1.2/§2.4.1/§2.5；RTL pkg 注释与 ISS 注释的清理**不在本波**，须由对应 owner（`CoreWiring` / ISS 维护方）清理 | 文档一致性、RV64C 条数口径（37 而非 33） | 4 条编码正向执行（`m2_fp_d` 第 6 节）；`rg 'C.FLD' spec/ip` 只剩「已实现」表述 |
| A-166 | part-A M-9 | p46 表 3.3 的 RISC-V 原子语义（aq/rl 生效）vs RTL「正确译码后忽略」 | 同 A-155（单 hart 不可观测、SMP 未保证）；本条登记为**实现偏差**而非手册错误 | AMO 执行体、内存序 | 同 A-155 |
| A-167 | part-A M-10 | p393 `UCME` + 附录 B-4：`UCME=1` 时 U 态可执行 `dcache.civa/cva/cval1`、`icache.iva`；RTL 对 U 态 cache 维护一律非法且无 `UCME` 位 | 保留「U 态一律非法」（更严格方向）；`UCME` 随 GC-11 补，补齐后放开这 4 条 | 译码特权判据、`../spec/isa.md` §2.10 | `m3_cmo` 负向（U 态 → cause 2）；GC-11 后补 4 条正向 |
| A-168 | part-A M-11 | p45 表 3.2 延时列 DIV 3–20 / DIVW 3–12 vs RTL 固定 65 拍（1 商位/拍） | **已闭合（G-12，2026-11-13）**：除法器重写为基 16 移位减，64 位 3–17 拍、`*W` 3–9 拍，落在标称区间；语义逐位不变（旧实现三方比对 1e6 组）。见 A-139、`spec/design/mas_exu.md` §2 | 性能契约、功耗模型 | `verification/tb/unit/run_div_unit.sh`（延时可逐笔核对）；`verification/tb/unit/tb_openpif_muldiv.sv` T10 |
| A-169 | part-A M-12 | p54 表 3.9（18 条 cache 指令）vs p415 表 19.5（`MCPER.SPER` 只列 8 条） | `MCPER.SPER` 的权限范围按**全部 18 条**实现（GC-08） | `MCPER` 门控、S 态 cache 指令权限 | GC-08 落地时 18 条 × SPER=0/1 逐条门控用例 |
| A-170 | part-A M-13 | 图 19.50（p419）的 `BF16`(bit6) 与 RTL 的 `BP16`(bit31) 位号/优先级不明 | 同 A-158（BP16 为准） | 同 A-158 | 同 A-158 |
| A-171 | part-A M-14 | p72/p74 给了 cause 13(PMU)/16(ECC) 的优先级与向量号，但本配置下两个源都未接 | 优先级表**保留表项**，源未接期间不触发；接通归 GC-05/GC-07 | `mip`/`mie` 仲裁、异常向量 | GC-05/GC-07 完成后：PMU 溢出→cause 13、ECC→cause 16 各 1 例且优先级次序与表一致 |
| A-172 | part-A M-15 | p389 在 `FCSR` 字段说明里列出 `VXSAT`/`VXRM`（按 RVV 规范属 `vcsr`） | `fcsr` 只实现 [7:0]（`FCSR_WMASK=0xFF`）；`vxrm/vxsat` 归 `vcsr`(0x00A)，随 GC-01 实现 | `fcsr` 回读、浮点舍入 | `m3_fcsr_rm` PASS；`fcsr` 高 56 位读 0 |
| A-173 | part-B C-01 | p96 §7.6「复位后默认关闭 cache」vs `MHCR_RESET=0x11FF` 使 IE=DE=1（默认开）；ISS 侧注释还记 0（三方不一致） | 保留 RTL 的「复位即开」（回归不必先开 cache）；ISS 与 RTL 同取 IE=DE=1；手册值记为已知偏差 | 复位可见寄存器面、`mhcr` 回读 | `m1_boot`/CSR 回读断言；手册/RTL/ISS 三方差值在 `../spec/cache_mmu.md` 显式标注 |
| A-174 | part-B C-02 | p125 表 10.2 `PLIC_CTRL` 初始 0（S_PER=0）vs `plic.sv` 复位 `s_per_q=1`（注释称与 TB 一致）。**原结论（2026-11-13）：以 RTL/TB 自洽为准（S_PER=1），偏差登记；是否改 RTL 归 GC-18。** **已按手册改判（2026-11-13，GC-18）：`rtl/pic/openpif_plic.sv` 的 `s_per_q` 复位改 0，与表 10.2 / p125 一致**（复位后 S 态只能访问 STH/SCLAIM，M 态需先写 `PLIC_CTRL.S_PER=1` 才放开 S 态 PRIO/IP/IE） | p125 表 10.2、图 10.11（复位 0）；§10.2.8 权限语义 | S 态可见 PLIC 寄存器、依赖 S_PER 的软件初始化顺序 | 单元 TB 复位回读：`verification/tb/unit/tb_openpif_plic.sv` T1/T7/T8 与 `verification/tb/unit/tb_openpif_pic.sv` T1/T2（`S_PER` 复位 0）；ISS 未建模 PLIC（`rg -in plic models/iss/` 仅命中 "implicit" 两处注释），无须同步 |
| A-175 | part-B C-03 | p124 §10.2.6「`PLIC_IP` 可由内存存储指令置 1」vs RTL 只实现 W1C。**原结论：按常见 PLIC 语义实现 W1C。已按手册改判（2026-11-13，GC-17）**：`PLIC_IP` 写取**直写**语义——写 1 置位、写 0 清位（`sw_pend_q`），并与硬件挂起（电平/脉冲锁存）取或；原来「写 1 清脉冲锁存」的 W1C 路径**保留**。手册同段既允许置 1 又允许清 0，W1C 无法同时满足，故取直写为唯一自洽解；软件写 0 **不能**清掉硬件挂起，声称（claim）时两路一起清 | p124 §10.2.6；`spec/ip/interrupt_bus.md` §1.5（「可由 store 置 1/清 0，响应时由 PLIC 清 0」）；厂商 `core_plic.s` 的 `lw`/`or`/`sw` 置位序列 | PLIC 软件可见行为、中断源软件注入 | `verification/tb/unit/tb_openpif_plic.sv` T2–T6（置位/W1C/电平交互/claim 清位）；`verification/tb/unit/tb_openpif_pic.sv` T8 |
| A-176 | part-B C-04 | p92 §7.3.3「本核的写不影响局部监测器」vs RISC-V A 要求任何 hart 写保留集都使 SC 失败；RTL 与 ISS 都按 RISC-V | **按 RISC-V A 实现**（本核写即清保留），手册表述记冲突 | `lsu_m3` 保留寄存器、ISS `exec_rv64a` | `m2_amo` 的 lr→本核 store→sc 必须失败；跨核留 GC-03 litmus |
| A-177 | part-B C-05 | p87 §6.4.2.2「`bit[9:0]` 不参与鉴权」vs 表 6.8 的 `pmpaddr[45:9]` 编码；RTL NAPOT 用 bit9、TOR 用全宽 | 保留 NAPOT bit9 参与（4K 粒度必需）、TOR 全宽比较；记偏差 | `openpif_pmp` 匹配逻辑 | `m3_pmp_napot_full` + TOR 边界用例（低位非 0 的 pmpaddr） |
| A-178 | part-B C-06 | p89/p95 用 `MHINT.IWPE/LPE/IPLD/DPLD/AMR` 作使能，但第 19 章只给地址、无位号/复位值（位图 OCR 残缺） | **不实现 `MHINT`**（读 0/写忽略）；依赖它的 B-04/B-06 判据随之记「缺使能位」。**状态更新（2026-11-14，复核 `verify-part-B.md`）：本条已被 A-203/A-210 取代 —— as-built 中 `MHINT` 地址与 4 个位（DPLD/AMR/IPLD/D_DIS）已实现并有消费者（`openpif_csr.sv:794,873-876,1330`）；仅 `IWPE/LPE` 两个位号仍 UNKNOWN，按 B-04 的 T-B04-3 待补** | 路预测、预取、AMR 的可配性 | 哑地址用例；位号冻结后随 GC-14/GC-15 补 |
| A-179 | part-B C-07 | p92 §7.4.1 L2「先进先出」替换 vs RTL tree-PLRU | 保留 tree-PLRU（A-117），非架构可见 | 命中率/性能 | 单测 T2 命中率统计；性能验收要求 FIFO 时再重写 |
| A-180 | part-B C-08 | p77–79 §6.1.3 段 4/5/7 的正文区间与宏值互斥（区间反转、宏溢出 40 位） | 见 A-42（宏左移 12 位为唯一可计算来源）；本表只作页码索引 | PMA 段译码 | 段边界定向用例 |
| A-181 | part-B C-09 | p100 §7.7.3「L2 ECC 中断 PLIC ID 固定为 1」vs p113 §10.2 未把 ID 1 保留给 ECC | 本仓无 L2 ECC（A-104），ID 1 当前未被占用；GC-07 启用前须先在 PIC 源表仲裁 | PLIC 源分配 | GC-07 落地时 `openpif_plic` 源表 + 集成文档同步 |
| A-182 | part-B C-10 | p113 CLINT「64KB」、p120 PLIC「64MB + 低 27 位映射」，但表 10.2 最大偏移 ≈0x3FE004 | 见 A-19（按寄存器偏移建模，APB 窗口取 2^27）；RTL 取 4 MiB 覆盖 256 context | CLINT/PLIC 地址译码 | 地址图逐项比对 + 窗口边界用例 |
| A-183 | part-B C-11 | p101 §8.1 只写「兼容 1.0-rc1」，未给与 ratified 1.0 的差异面（`vstart`/`vtype` 编码） | 按 ratified 1.0 实现（超集），差异用例未覆盖 | RVV 译码、ISS | GC-01 完成后跑 RVV arch-test 子集；需 rc1 差异再补定向 |
| A-184 | part-B C-12 | p90 表 7.1 的 RAS 动作表与正文 call/ret 定义重叠（`C.JALR` 两侧都有） | 做 BPU 时按表 7.1 的 `link/rd` 规则消歧（A-84）；当前无 RAS，无实现动作 | 返回地址预测（GC-14） | GC-14 落地时 RAS 用例覆盖 `C.JALR` 双身份 |
| A-185 | part-C U-C-1 | p33 表 1.3 的 `Zca/Zcd/Zcb` 与 `Zcmp/Zcmt/Zcmpe` 三处集合不一致 | 按 `../spec/isa.md`（RV64C 37 条全实现，无 Zcb/Zcmp）；表 1.3 记 UNKNOWN | C 扩展条数口径、`misa.C` | `m1_rvc` + Zcb 编码非法用例 |
| A-186 | part-C U-C-2 | p32–33 表 1.3 声明支持 `Zawrs`/`ZiCond`/`Zihintntl`/`Zihintpause`，但第 3 章与附录 A 无对应条目 | 视为「声明但无规格」，**不实现**（编码落非法或由基础 ISA HINT 语义兜底） | 译码、`misa` 扩展位 | 对应编码的非法/HINT 用例；后才补规格 |
| A-187 | part-C U-C-3 | p168 图 15.9 `MHPMEVENT3~31` 的 OCR 位图与表 15.8「59~8 Reserved / 7~0 Event」冲突 | 以表 15.8 为准（Event=[7:0]）；19–31 不存在（同 csr.md U-12） | PMU 事件编码（GC-05） | 实现前核对 PDF 原图；GC-05 事件表逐位回读 |
| A-188 | part-C U-C-4 | p165 §15.3.8 `STIMECMP` 复位值 OCR 作 `64'hf_f_f_f`（应为全 1） | 采纳**全 1** 复位；`STCE=0` 时走 CLINT 内存映射作为 stip 源（A-25） | S 态定时器（GC-10）、PIC 同源约束 | `m3_pic_core` + `stimecmp` 复位回读全 1 |
| A-189 | part-C U-C-5 | p151/p144 `CUSTOMCS.coredbginfo` 复位应为 `16'h0003`（bit2=0、bit1 pcfifo=1）vs RTL `customcs_q<=0` | 记 RTL 缺口，随 GC-26 收口；不复述为「已实现」 | DM 调试可见寄存器 | `tb_openpif_dm` 回读 0x0003 |
| A-190 | part-C U-C-6 | p152 表 13.5 标题写「CUSTOMCMD 寄存器描述」，内容却是 COMPID 字段 | 按**内容**实现（version/comptype/vendorID），标题记笔误；COMPID=`0xB6F0_0001` 随 GC-26 落地 | DM 常量 | `tb_openpif_dm` COMPID 回读 |
| A-191 | part-C U-C-7 | p81 表 12.1「可缓存外设 SO=1 C=0」与「不可缓存外设 SO=1 C=0」两行相同，且缺 SO=1,C=1 组合 | 以 RTL 的 SO/NC 双函数为准（A-150），不实现「可缓存外设」独立类 | PMA 译码、地址属性 | PMA 单测（8 段 + NC 窗口）；表 12.1 记手册笔误 |
| A-192 | part-C U-C-8 | p128 表 11.1 读 7n+42 / 写 12n+32（Device ≤8）vs INT p58 表 6.1 的 7n+7n+42 / 8n+12n+32 | 实现目标取**用户手册 UM**（GC-22/GC-23）；as-built 2 读 1 写（A-113）不变 | DCP/LLP outstanding、性能 | GC-22/GC-23 单测按 UM 数值断言；差异在集成文档登记 |
| A-193 | part-C U-C-9 | p141 LLP 读 7n（4 核 28）、地址 40/48 vs INT p65 的 8n（4 核 32）、地址 40 | 取 UM（7n；地址随 PA40/48 参数化，A-24） | LLP 主口（GC-23） | GC-23 单测 + 参数两档 elaboration |
| A-194 | part-C U-C-10 | p29「9~12 级流水」vs p38 §2.2 的 4 译码 10 执行；as-built 5 级单发射 | 不属手册矛盾，记**实现降级**（GC-28 性能项）；不据此改规格口径 | 性能目标 E-5 | GC-28 达标后重标；当前报告只引用 as-built 拍数 |
| A-195 | part-C U-C-11 | p52 `misa` 的 V 位声明与 core 能力不符 | 同 A-156（保留手册值，修法是 GC-01） | `misa` 回读 | 同 A-156 |
| A-196 | part-C U-C-12 | `dmstatus.hasresethaltreq=1` 但 `dmcontrol` 缺 `setresethaltreq`(bit6)/`clrresethaltreq`(bit7)（RTL 内部矛盾，非手册矛盾） | GC-26 实现 reset-halt 时补这两位；在此之前 `hasresethaltreq` 应改 0——**声明位与实现位不得长期不一致** | DM 寄存器面、调试器行为 | `tb_openpif_dm` 位一致检查（声明位 ↔ 实现位） |
| A-197 | part-C U-C-13 | p38 §2.2.4「支持字节、半字、字、双字和四字的存储/载入指令」 | 按 **1/2/4/8 B**（RV64 标量）实现；「四字（128 bit）」记手册笔误，仅矢量存在 | LSU 宽度、译码 | `m3_mem` 宽度用例；128 bit 标量编码不存在，无负向用例 |
| A-198 | part-A G-11 / A19-065 | 图 19.28（MXSTATUS）是位图、OCR 合并了字段名，无法直接读出全部位号 | **位号定准（2026-11-14 双图交叉验证复核）**：`PM=[31:30]`、`CUSTISAEE=22`、**`MM=15`**（图 19.28 与图 18.27 逐格转录一致，见 `spec/ip/mxstatus_bitmap.md#双图交叉验证`；厂商 `core_mmu.s` 的 `MXSTATUS_MM` 宏同样取 `0x8000`）、`CLINTEE=17`、`UCME=16`、`PMP4K=14`、`PMDM=13`、`PMDS=11`、`PMDU=10`、`SPCE=9`、`OFINT=8`；**bit21 是 `MAEE`（另一字段），本核不建模**（判据补强 2026-11-14：厂商 official 用例 `vendor_tb/tests/cases/MMU/ct_mmu_basic.s:232-240` 自己定义 `MXSTATUS_MAEE=0x200000` 并 `slli x10,x10,21` 写入 ⇒ **厂商硬件确有该位**；但 R3S1 与 R2S1 两本手册正文/字段表**均无 `MAEE` 词条**（`rg -i maee` 零命中）⇒ 语义无手册依据，本核读作 0、不门控任何行为。风险：软件若清 `MM` 同时置 `MAEE` 期望 M 态非对齐中断，行为将不同；当前所有用例在 `MM=1` 默认下通过，故不影响判据）。证据：① 手册 §16.1「MXSTATUS = 0x638000」（= bit22|21|17|16|15）；② §3.2 正文「配置 n[9]（即 SPCE 位）」；③ 外部 cp0 RTL 语料的 `mxstatus` 拼接顺序（按位展开后 `maee=21`、`mm=15`，与两图一致）。**复位值 `0x0000_8000`（只置 MM=bit15）**：`0x638000` 会把 `CUSTISAEE` 复位成 1，推翻 A-31 的「扩展默认关闭」安全口径与既有定向用例（m1_prefetch/m3_csr_cov），且 `0x638000` 会把 `CUSTISAEE` 复位成 1 → 复位值切换仍为 open 项。**2026-11-14 位号已定案并建模**（`spec/ip/mxstatus_bitmap.md` 逐格还原）：`COPINSTEE=24`（真实位 + 与 `CUSTISAEE` 互斥写，同置 1 保持原值）、`ZKTE=23`（**只读恒 1**，手册 p394）、`INSDE=19`（可写，消费者：`rtl/cache/openpif_l1i_dcsnoop.sv`，默认 `SNOOP_EN=0` 直通）。**已知基线偏差**：`mxstatus` 读值 bit23 由 0 变 1，ISS golden 需同步。 | MXSTATUS 读写、CLINTEE/UCME 门控、`sxstatus` 映射 | `m3_csr_cov` 的 mxstatus 读回；`m5_lpm`（CLINTEE 门控）；后续 `m5_illegal`（UCME） |
| A-199 | part-A G-1 / A19-058…064 | 手册 §19.3.3 的 V CSR 位图（图 19.26/19.27）OCR 不可用；`vcsr` 只写「VXRM/VXSAT 为对应寄存器镜像」 | RTL/ISS 同口径实现：**`vtype` 的架构读值把 `vill` 放在 bit63**（其余位 `{vma,vta,vsew,vlmul}`，bit10:8 读 0）、`vl` 读 8 bit、`vstart` 低 7 bit 有效（VLEN=128）、`vlenb=16`；**`vcsr` 取 `[2:1]=vxrm`、`[0]=vxsat`**（与 ISS `csr_defs.go` 同源；与 RVV 1.0 规范文本的 `vcsr[3]=vxsat` 不同，属手册口径优先）。RTL 与 ISS 必须同时改，否则 lockstep 分叉。 | V CSR 读值、`m5_rvv` 的 w10–w14、lockstep | `m5_rvv`（w11 vtype=0xD0、w14 vill=1、w10 vlenb=16）；ISS 单测 `TestCSRVtype/Vl/Vstart` |
| A-200 | part-A G-9 / A19-001~003/072/091~093 | 平台 ID 类 CSR：手册给了地址但 `marchid/mimpid/mcpuid/mapbaddr` 的具体值标「产品决定」 | `mvendorid=0x5B7`（手册给出的 JEDEC 厂商号）、`marchid=mimpid=0`、`mconfigptr=0`（无配置数据结构，PDF p366）、`mcpuid/mapbaddr/mapbaddr2=0`（型号编码与片上基址由集成层/原厂给出，A-30 口径）、`mrvbr=RESET_PC[39:0]`（复位向量基址）、`mrmr` 读 0/写忽略（R1S4+ 已删除） | 平台识别（U-Boot/earlycon）、`misa` 之外的只读常量面 | `m5_platform_id`（`csrr` 逐条回读） |
| A-201 | part-A G-10 | `STIMECMP` 的归属 | 由 **openpif_pmu** 持有（含 `o_stip` 比较器）；`openpif_core` 在 `csr_menvcfg_stce=1` 时把 `pmu_stip` 选作 `i_irq_stip` 源、否则用 PIC/CLINT 的 stip（`core_irq_stip_pmu`）。`MCOUNTEREN.TM`/`STCE` 的授权判据在 PMU 内。CSR 侧不复制 `stimecmp`。 | STIP 源、`m5_lpm`/`m3_pic_core` | `m5_pmu` 的 stimecmp 比较；`m3_pic_core` 不退化 |
| A-202 | part-A G-1 / A19-006 | `mstatus.VS=Off` 是否门控矢量指令 | **不门控**：R3S1 §19.3.3.6 只把 `VILL=1` 列为「依赖 vtype 的矢量指令」的非法条件，未要求 VS≠Off；VU 的 `vu_decode_insn()` 是唯一非法判据（core 不复制）。`mstatus.VS` 仍按「矢量指令退休 → Dirty」维护（`i_vec_retire`）。 | RVV 译码门控、`m5_rvv` T9 | `m5_rvv`（vsetvli 在 VS=00 下正常执行；vill 后 vadd.vv → cause 2） |
| A-203 | part-A G-8 / A19-066~090 | 手册附录 C-4 的扩展配置/ECC/分区 CSR（`MCOR/MCCR2/MHINT/MCINS/MCINDEX/MCDATA0-1/MZONEID/MLLCPID/MLLWP/MCPER/SHINT/SHINT2/SENVCFG` 等）位图未转录 | **地址与存储面已实现**（这些地址都在实现集内 ⇒ 读回写入值、写忽略未知位、**不陷入** = A-30 哑寄存器口径；A-217 只作用于实现集外地址）；`MCCR2/MHINT` 复位取手册 §16.1 的最优配置值（`0xE249000B` / `0x031EA32C`），`MCPER.SPER`(bit0) 复位 1（保持既有 S 态 cache 指令行为，图 19.44 位号为推定），`SENVCFG` 按 Priv 1.12 标准位号（FIOM=0、CBIE=[5:4]、CBCFE=6、CBZE=7）。**功能位（预取/路预测/AMR/ECC 上报/分区生效/缓存调试读）待原厂位图**后随对应模块接线；`MCINS/MCDATA` 的 RAM 读通路亦然。 | 扩展 CSR 读写、后续 GC-14/15/07 接线 | 哑读回用例；位号冻结后按模块补 |
| A-204 | part-C ch14 / INT 表 9.1 | WFI 停核在「整核单时钟」缺失时怎么等效 | **冻结前端**（`lpm_front_stall` 进 `front_stall`）等效停核：EX 仍能排空、中断/调试/snoop 都能看见；唤醒用**原始中断待决**（不经 `mie/MIE`）——否则 `m5_lpm`（全程 `mie=0`）会停死。`o_core_lpmd_b` 按 INT 表 9.1：2'b11 Normal / 2'b00 WFI。真 ICG 插入属综合/物理阶段。 | WFI/低功耗、cluster `no_op`/`clk_gate_ok` | `verification/tb/unit/run_lpm_unit.sh`（57 项）、`m5_lpm` |
| A-205 | part-C ch15 / A19-024 | PMU 的存储边界 | `mhpmcounter*/mcountinhibit/mcounterwen/mhpmcr/mhpmsr/mhpmer/mhpmevent*/stimecmp/scountovf` 全部在 **openpif_pmu**；`mcycle/minstret` 仍在 `openpif_csr`（被 `time/cycle/instret` 与既有 45 例依赖），PMU 只出「本拍 +1」门控与 S 态授权写。事件总线按表 15.9：本核只有 L1I/L1D 的 6 个事件有源（bit1/2/0xC/0xD/0xE/0xF），其余事件号恒 0。`mxstatus.OFINT` 由 PMU 的 `mhpmcr` 判定、`mip.LCOFIP` 由 PMU 溢出脉冲置位。 | PMU 计数、`m5_pmu`、lx perf | `verification/tb/unit/run_pmu_unit.sh`；`m5_pmu` |
| A-206 | part-A G-7 / A19-069/073/082/083/087/088/089/100/101/109/110 | 手册 §7.7 的 ECC 上报面（`MCER/SCER/MCER2/SCER2/MSBEPA/MSBEPA2/MEICR/MEICR2/MBEADDR` + `MIP.MCIP`）位图未转录 | **上报面 owner = `openpif_ecc_report`**（状态机/W0C/FATAL 冻结/FIX_CNT 只此一份）；`openpif_csr` 只做三件事：把 `MIP.MCIP(16)` 当第 7 根中断输入（不可写）、转发 ECC 域的 CSR 读、把 `SCER/SCER2` 的写判成非法。**后者在 csr 就地判定**——若改用 ecc 的 `o_csr_illegal`（依赖退休限定 `i_csr_wr_en`）会形成 `ex_exc → ex_hold → ex_advance → csr_wr_en → ecc_illegal → ex_exc` 的组合环（Verilator UNOPTFLAT）。L1D 的 `err_ramid/err_pa` 已由 cache 侧提供；**L2 ECC 未实现（A-104）**，`o_l2_ecc_irq` 暂为 0。`SSBEPA/SSBEPA2/SBEADDR`（S 视图）尚未接（读 0），随 L1 SBE 上报通路补齐。 | ECC 中断上报、`m5_ecc` | `verification/tb/unit/run_ecc_unit.sh all`、`m5_ecc`、`m3_*` 不退化 |
| A-207 | part-C ch13 / wiring_req/trigger.md | 触发器/SRER 与 DVM 的时序口径 | **触发器 CSR 的写使能取「译码级 is_write」而不是退休限定 `csr_wr_en`**：触发器模块的 `o_csr_err` 依赖写使能，用 `csr_wr_en` 会形成 `ex_exc → ex_hold → ex_advance → csr_wr_en → err → ex_exc` 的组合环（Verilator UNOPTFLAT / VCS 也能复现）。安全性：CSR 指令是顺序点（`is_sys → drain_ok`），同拍无其它异常来源；tinfo 的只读写与越界索引在触发器内部都不落库。同理 ECC 的 `SCER/SCER2` 写非法改在 `openpif_csr` 就地判。DVM 的发送口在 `DVM_EN=0` 时完全关闭（单核/TB 逐拍不变）；`i_core_dvm_done` 是对端回执（`wiring_req/coh_c2.md` 批次 B 的端口表漏了这根，已补）。 | 触发器/ECC/DVM 接线 | `m5_trig`、`m5_ecc`、`m5_cmo` 双口径 PASS+MATCH；lint 0/0 |
| A-208 | part-C ch4/ch10 / wiring_req/dft_obs.md | DFT 12 个 pad 与 `openpif_pma_cfg` 的核级接入 | 本波只接**观测口**（`openpif_obs` → `o_pad_retire/retire_pc/mstatus/cpu_debug_port`；`no_retire_threshold` 内部接 0 = 阈值关闭）。**DFT pad 与 PMA 表改口暂缓**：pad 是 SoC 顶层信号，直接加到 `openpif_core` 会让所有 TB 的未驱动输入变 X（VCS 4-state 下会经 `rst_sync_bypass` 选中扫描路径），必须与 verification/tb/harness/cluster 的 tie 同批落地；`openpif_pma_cfg` 与旧 `openpif_pma_*()` 函数逐值等价（1.45M 点已对拍），保持旧函数不改口不影响交付。 | DFT/低功耗交付项、SoC 换表 | 接线时：core + 4 个 TB + cluster 同批改，跑 `m5_dft_cfg` 与全量回归 |
| A-209 | wiring_req/dft_obs.md §4.2 / params.md §3 | 核级 PMP 8/16/32/64 的寄存器结构 | **CSR 侧改为 `PMP_ENTRIES` 参数化**：`pmpcfg_q[PMP_ENTRIES/8]`（每字 8 项）+ `pmpaddr_q[PMP_ENTRIES]`（每项 `PA_W-2` bit），地址译码按「有效表项数」截断（`f_is_pmpcfg`/`f_is_pmpaddr`；**超出实现集 → 读写都报 cause 2，A-217**；2026-11-13 前为「A-30 读 0/写忽略」）。参数默认 `openpif_params_pkg::PMP_ENTRIES`（`-DOPENPIF_PMP_8|32|64` 选择），与 `openpif_mmu`/`openpif_pmp` 同源；16 项时与旧实现逐位等价。**注**：`pmpaddr{i}` 的标准编址是 0x3B0+i（不是按 16 项分页），下标 = `addr - 0x3B0`。 | PMP 鉴权配置面、`-G PMP_ENTRIES=8/64` 编译 | 三档 `rtl_lint.sh` 0/0（16/8/32/64）；`m1_boot`/`m3_mem` PASS+MATCH |
| A-210 | wiring_req/l2_cfg.md §1–§2 | `MCCR2`（0x7C3）的复位值与只读位归属 | **单一真源在 `openpif_l2_cfg`**：`openpif_csr` 只存 RW 位（L2EN/TPRF/DLTNCY/TLTNCY/IPRF/PAE，`MCCR2_WMASK`），复位值取 `u_l2_cfg.mccr2_reset`（当前 `0x9` = L2EN+RFE；`ECC_L2_IMPL=0` 故 ECCEN 读 0），只读位 RFE(3)/TSETUP(19)/DSETUP(24)/ECCEN(1) 由 `i_mccr2_ro` 覆盖、写无效，保留位读 0。**这取代 A-203 记录的复位值 `0xE249_000B`**（那是最优配置值，不是复位值；§16.1 的表格列与复位列被旧记录混用）。`openpif_l2.csr_l2_mccr2` 改接 `l2_cfg.mccr2_for_l2`（bit0 归一为 PAE；`PAE_EN=0` ⇒ 恒 0 ⇒ `way_mask` 全 1，m3_l2_cov2 逐拍不变）。 | MCCR2 回读、L2 分区/延时/预取使能 | `m3_mem`/`m1_boot` PASS+MATCH；`m3_l2_cov2` 与改前逐字一致 |
| A-211 | wiring_req/l2_cfg.md §3–§4 | L2 预取注入与 L2 流水延时参数化 | **本波不注入**：`u_l2_cfg.pf_req_rdy` 恒 0（发生器 8 拍超时丢弃），缺失事件源已接（`l1i_l2_req_*` 的握手拍、`ptw_l1d_req_*` 握手拍、`cfg_flush=cmo_ciu_own`）。原因：注入点会给同一 bank 新增一条 `type=4` 响应，而 `openpif_ciu` 按「每 bank 单 outstanding + 请求顺序」记账响应，未实现 type=4 排空时 PF 响应会被误认成 L1D 的响应（`rtl/ciu` 非本期改动面）。同理 `tag_cycles/data_cycles/ram_div2/ram_clk(_en)`/`iprf`/`tprf` 已译码但无消费者（L2 本体 T0–T4 参数化属 B-07 后续波次），一律归约到 `unused_l2_cfg`。 | L2 预取、L2 RAM 时钟 | `verification/tb/unit/run_prefetch_unit.sh` 已覆盖模块级行为；核级注入待 CIU 改口后开 |
| A-212 | wiring_req/dft_obs.md §1 / INT 表 4.11 | DFT 12 个 pad 的核级接入与复位网络 | **已接**：`openpif_core` 新增 12 个 `pad_yy_*` 输入 + `openpif_dft` 实例；复位链改为 `core_rst_n_o → openpif_reset_sync → rst_n_int`，`rst_sync_bypass_o` 旁路同步器（功能模式恒 0 ⇒ 逐拍不变）。功能模式 12 pad MUST 全 0，已同批 tie 到 `tb_openpif_core.sv`/`tb_boot.sv`/`tb_official.sv`/`tb_openpif_core_pic.sv` 与 `verification/tb/harness/*.cpp`。**未接**：`openpif_sram_cs_hold` 的 RAM 片选门（实例在 `rtl/cache/**`、`rtl/l2/**`、`rtl/mmu/**`，非本期改动面 → 见 A-208 的接线请求）；`icg_scan_en/core_clk_en/clkdiv_rst_n/l2_ram_clk(_en)/mbist_*` 无 ICG/分频器/EDA 落点，归约到 `unused_dft`。**cluster 的 `openpif_core` 实例需要把 12 pad 接 0**（`rtl/cluster` 非本期改动面，已通知 cluster owner）。 | DFT/扫描、低功耗 | `m5_dft_cfg`、`m1_boot`/`m3_mem` PASS+MATCH（证明功能态未变） |
| A-213 | wiring_req/ciu_cmo_err.md | CIU 的 CMO「有界放弃」错误脉冲（F2）在核内的落点 | `openpif_csr` 无关；`openpif_core` 增加顶层输出 `o_core_cmo_err`（1 拍，直连 `openpif_ciu.o_ciu_cmo_err`），并在 CMO 序列器里**消费**它：`CMO_L2REQ`/`CMO_L2RUN` 收到 err 即回 `CMO_IDLE` 且清 `cmo_busy_q`（CIU 放弃后不会再给 `o_ciu_cmo_done`，否则核会永久冻在 L2REQ/L2RUN、`flush_hold` 不释放）。err 不产生 `o_core_cmo_done`：上游一致性广播（`openpif_coh`）收到 err 自行放弃本笔。 | CMO 序列器、cluster 一致性广播 | `m3_cmo`/`m5_cmo`/`m1_boot`/`m3_mem` PASS+MATCH（err 在功能态不可达）；cluster 侧 `i_cmo_err` 由 CohC2 接真信号 |

## A-214 CMO 与取指的隔离 MUST 落在响应侧

（2026-11-13，来源 `ClusterC1`；证据 `m5_cmo_mp` 前 20000 拍超时 + `[coh] state=0 busy=0`。
代码注释里写的 `A-213` 即本条，编号在合并时统一为 A-214 —— A-213 已被 `o_core_cmo_err` 占用。）

`openpif_ciu` 早期为防「CMO 的响应被 L1I 回填通路吃掉」，把 CMO 目标 bank 的 **L1I 请求**一并封住。
但 CMO 只在 `!l1d_busy[b] && !pend_l1i[b]` 时被受理，因此它飞行期间该 bank 没有 L1I 事务在飞，
`pend_l1i[b]` 恒 0 ⇒ `l1i_ciu_refill_vld` 天然取不走 CMO 的响应（响应侧本来就已隔离）。封请求侧的代价是致命的：
`cmo_pend_q` 只在 `cmo_vld && l2_ciu_req_ready[b]` 才清，一旦 L2/仲裁长时间不给该 bank ready，
取指被永久挡死 ⇒ `if_busy_q` 不清 ⇒ 后续 CMO 永远停在 `CMO_DRAIN`。

判据：任何「互斥/隔离」改动，先问「影响的是响应投递还是请求发起」；只影响投递的，在响应/回投路径加掩码。
封请求会引入与上游进度耦合的死锁。F1 落地后 `m3_cmo` 81611 / `m5_cmo` 24055 仍 PASS+MATCH。

## A-215 satp 的 WARL 钳制与 sstatus 的 VS 位

（2026-11-13，来源 Main + `ResumeInject` 的 V1 对拍）

1. `satp` 只实现 MODE ∈ {0(关闭), 8(Sv39), 9(Sv48，`SV48_EN` 时)}；其余（含 QEMU 默认的 Sv57=10）**整笔写忽略**。
   原实现直通存储，导致「satp 读到 10 但 `paging_on=0`」的静默态（MMU 侧不翻译、CPU 把 VA 当 PA）。
2. `sstatus` 的 `VS`(10:9) 原先既不在 `SSTATUS_WMASK` 也不在 `SSTATUS_RMASK`，
   使 `csrw sstatus,0` 清不掉向量状态（`ResumeInject` 用 QEMU 对拍发现 `mstatus` 差异恰为 VS+SD）。
   现两掩码均补 VS；`m3_csr_cov` 4233、`m5_rvv` 2987、`m1_boot` 1709 复跑 PASS+MATCH。


## A-216 ISA 串 MUST 声明 `svpbmt`（boot 环境口径，2026-11-13）

**依据**：用户手册图 6.3 / 表 6.4 只定义 Svpbmt 编码（`N | PBMT[62:61] | Reserved[60:54]`，PBMT=3 保留），
表 6.1 列 Svpbmt 1.0 为支持扩展；手册**没有** 厂商 A 遗留内存类型编码（bits[63:59]）。

**现象**：DT 的 `riscv,isa-extensions` 未声明 `svpbmt` 时，Linux 通过 `ALT_SVPBMT` 选用 厂商 A 编码
（`arch/riscv/include/asm/pgtable-64.h:174`，`_PAGE_PMA_CUST = bits[62:60]=0b111`）。本核按手册把
PBMT=3 判为保留 ⇒ `pte_fault`，`csrw satp` 后首条取指即 instruction page fault（cause 12），
请求被丢弃后无限重试（`retire` 恒 5,190,662、`pc` 恒 `0x80201048`）。

**处置（2026-11-13 修订，两次迭代）**：

1. 第一版只改 boot 环境：`utils/boot_art.py` 在 `riscv,isa-extensions` 中加入 `svpbmt`。
   **实测不足以解冻**（`logs/boot/kernel/svpbmt`：仍冻在 `retire=5,190,902 / pc=0x80201048`）。
   原因：Linux 的 `trampoline_pg_dir` 由 `setup_vm()` 在 **alternatives patching 之前**建立，
   `ALT_SVPBMT` 的未打补丁默认就是 厂商 A 编码 ⇒ 这批 PTE 无论 DT 怎么声明都带 `bits[62:60]=111`。
2. 第二版（定案）：**RTL 与 ISS 都接受 PBMT=3**，按 PMA 处理，不报 page fault。
   - `rtl/mmu/openpif_mmu.sv`：删掉 `walk_pbmte && pte_pbmt==2'b11 ⇒ pte_fault`，`leaf_pbmt` 对 3 取 0；
   - `models/iss/internal/cpu/mmu.go`：`pbmt==3` 不再返回 page fault，`t.PBMT` 保持 0；
   - 依据：手册表 6.4 只写「保留，未来定义」，**未要求 fault**；而 厂商 A 遗留 `_PAGE_PMA_CUST`
     恰好落在本字段，且真实硅片必须能跑自家内核。
   - DT 的 `svpbmt` 声明保留（后续 NC/IO 页走标准编码，D 侧 PBMT 旁路才有意义）。

**后续（2026-11-14）**：同一类「XT 遗留编码与规范编码同位」的问题在 **bit63 vs Svnapot N 位**上又出现一次，
处置口径见 **A-220**（`pte_n` 只在 bits[62:60]==0 时成立）。

**影响范围**：boot 环境（DTB 生成）；RTL 无改动。**验证方式**：`logs/boot/kernel/svpbmt/sim.log` 越过冻结点并出现
`Linux version`；`m3_mmu_cov`（S4 子用例已改为「PBMT=3 翻译成功」）PASS 7888 + MATCH；`iss: go test ./internal/cpu` 全绿。

**已知缺口（声明能力 > 实现能力）**：PBMT 只在 D 侧生效——取指侧未接：
`rtl/core/openpif_core.sv:4056` `.itlb_resp_pbmt ()` **悬空**，`rtl/cache/openpif_l1i.sv` 无 PBMT 输入，
因此把可执行页映射为 NC/IO（PBMT=1/2）时取指**不会**做无缓存旁路（D 侧 `l1d_req_bypass`/`pbmt_q` 有）。
当前 boot 路径把 text 映射为 PMA（PBMT=0）故不咬；若将来需要可执行 NC 页（如 XIP/DMA 一致窗），必须补 I 侧通路。

**附带纠正**：`verification/tb/harness` 心跳行里的 `traps`/`satp` 在**非 `--probes` 构建下是硬编码 0**（`probe_mcause()`/`probe_satp()`），
此前据此得出的「traps=0」「satp=0」结论作废；可信读数需 `--probes`（`--public-flat-rw`，eval 6.7× 代价）。

## A-220 bit63 与 XT 遗留内存类型编码共存时不算 Svnapot 的 N 位（2026-11-14）

- **依据**：手册表 6.3/6.4 只定义 `N | PBMT[62:61] | Reserved[60:54]` 的 Svnapot/Svpbmt 编码，
  **没有** 厂商 A 遗留内存类型编码（`_PAGE_IO_CUST=(1<<63)|(1<<60)`、`_PAGE_NOCACHE_CUST=(1<<61)|(1<<60)`、
  `_PAGE_PMA_CUST=(1<<62)|(1<<61)|(1<<60)`）。而这三者都把 bit63 当内存类型位用，与 Svnapot 的 N 位**同位**。
  手册未说明二者共存时以谁为准 ⇒ 本条是**手册未覆盖处的实现假设**，与 A-216（接受 PBMT=3）同构：
  真实硅片必须能跑自家（厂商 A 风格）Linux。
- **现象（VERIFIED，2026-11-14）**：本核 `MVENDORID_VALUE=0x5B7`（`rtl/core/pkg/openpif_core_defs_pkg.sv:151`）⇒
  Linux 的 `ERRATA_THEAD_MAE` 生效 ⇒ `_PAGE_IO` 被打成 `bits 63|60`（运行时 text 里
  `addi rd,0,0x12; slli rd,59` 共 26 处、`0x06` 11 处；`ALT_THEAD_PMA` 站点 PA `0x8021c3f0` 由 7×nop 变为
  `nop×4;addi t3,0,14;slli t3,59;or a2,a2,t3`）。`set_fixmap_io` 写下的 UART 固定映射 PTE 因此是
  `0x9000_0000_0000_00E7 | PPN<<10`，PPN[3:0]=0xE。旧规则把 bit63 一律当 N 位 ⇒ `napot_ok=0` ⇒ `pte_fault`
  ⇒ 内核第一次 `sb` 就 store page fault（cause 15、`stval`=fixmap VA）——即本次 boot panic 的根因。
- **处置**：`pte_n` 只在 bits[62:60]==0 时才为 1（XT 遗留 MT 编码位非零 ⇒ bit63 是遗留位，不参与 NAPOT 判定）：
  - `rtl/mmu/openpif_mmu.sv:777`：`assign pte_n = pte_q[63] && (pte_q[62:60] == 3'b000);`
    （`psz_now`/`napot_ok`/`align_ok` 均以 `pte_n` 为门，自动落到普通 4 KiB 叶子路径）；
  - `models/iss/internal/cpu/mmu.go`：新增 `xtMTMask = 0x7<<60`，NAPOT 分支改为 `pte&pteN != 0 && pte&xtMTMask == 0`；
    单测 `TestMMUXtMTCompat`（`models/iss/internal/cpu/mmu_test.go`）覆盖 XT IO/XT NOCACHE 按 4 KiB 叶子、
    非法 NAPOT 仍 fault、合法 NAPOT 仍 64 KiB 四个方向。
- **语义边界（重要）**：本条只保证「不 fault、按普通 4 KiB 叶子翻译」，**不实现** XT 的 UNCACHED/IO 语义——
  XT IO 编码的 `bits[62:61]=00`，本核仍按 PBMT=0（cacheable）处理，与 A-216 把 `bits[62:60]=111` 当 PMA
  的口径一致。若将来要让 UART 这类设备页真正无缓存旁路，必须让内核走标准 `svpbmt` 编码（bit62），
  或另立假设实现 XT MT 编码的完整语义。
- **影响范围**：`rtl/mmu/openpif_mmu.sv`（`pte_n`）、`models/iss/internal/cpu/mmu.go`（`leaf` 的 NAPOT 分支）、
  `verification/testcases/directed/m3_pte_visibility`（S11 = 「bit63 单独出现 + 非法 NAPOT ⇒ fault 13」，
  S12 = 「bits 63|60 ⇒ 不 fault 且可读写」）、boot 首访 UART。
- **验证方式**：`bash utils/rtl_sim.sh --case m3_pte_visibility` → PASS 6610 + signature MATCH；
  判别力自检：把 `pte_n` 改回 `pte_q[63]` 后该用例必红（红在 S12，`stval=0xffffffc4febf9008`）；
  `go -C models/iss test ./internal/cpu` 全绿；`m3_mmu_cov`/`m3_mmu_cov2`/`m3_smmio`/`m3_csr_ext` 不回归。

## A-217 访问「地址未实现的 CSR」必须报非法指令异常（手册未覆盖，2026-11-13）

- **依据**：`inputs_docs/` 的两本手册只规定**已实现** CSR 的特权级别、只读属性与 WARL 行为
  （`spec/ip/csr.md` §3.1–§3.3 逐条都有 PDF 页号），**没有任何章节说明「访问一个地址上不存在的 CSR」会怎样**。
  该行为按 RISC-V Unprivileged Spec §Zicsr 补齐：CSR 地址不存在时读写都应引发非法指令异常
  （`mcause=2`，`mtval` = 触发指令编码）。这不是手册的直译，属**手册未覆盖处的实现假设**。
- **影响范围**：
  1. `rtl/core/openpif_csr.sv` 的 `o_csr_access_illegal`：原实现只覆盖五类（特权/RO 写/TVM/计数器门控/触发器），
     **缺「地址未实现」项** ⇒ 未实现地址读回 0 且不陷入（`verification/testcases/directed/m3_csr_ext` 实测，登记为 W-CSR-EXT-6）。
     **已修**：新增 `csr_unimpl = !trig_sel && !i_pmu_claim && !i_ecc_claim && !f_csr_impl(i_csr_addr)` 并入该项（commit `0418ab89`，rebase 前的 `424c0c8f`）。
  2. `verification/testcases/directed/m3_csr_ext` 的 waiver W-CSR-EXT-1…7 与 `expected.txt`：**已改**——只删 W-CSR-EXT-6
     （其余六条是 ISS `registerDumbRange` 哑寄存器模型与 RTL 的**实现集内**分叉，改 RTL 消不掉，MUST 保留），
     并增补 C.4（`csrr a2,0x7FF` → cause 2）；ISS golden 重新生成。
  3. `verification/testcases/directed/m3_csr_cov`：**无需改动**（其地址都在实现集内），PASS + `signature: MATCH`。
  4. 与 ISS 的关系：`models/iss/` 一直按规范投递 illegal，**RTL 才是分叉方**，故本条落地后两侧收敛，不改 ISS。
- **口径分界（易混点）**：本条只管**地址**。地址在实现集内（`f_csr_impl()`、PMU/ECC/触发器 claim）但**位/功能未建模**
  （如 `shint/shint2`、`mhpmcounter3…18`、`mcpuid` 读 0）仍是 A-30 的哑寄存器：读 0/读回写入值、写忽略、**不陷入**。
- **实现判据**：`addr` 不在本核实现的地址集合内 && 不属于本核声明的厂商扩展地址（如 `0x7c0` 一类）&& 未被
  上表的特权/RO 规则覆盖 ⇒ illegal。实现地址集合与 DM 抽象访问用的 `f_csr_impl()` 必须同源。
- **验证方式**：① `verification/testcases/directed/m3_csr_ext` 去掉 waiver 后 PASS + `signature: MATCH`（ISS 为 golden）；
  ② boot 级对照：worktree `wt/csr-trap-test` 加上该项后，from-reset 运行越过基线在 89.9 M 拍的 `vpanic`
  并持续推进（`plan/boot_parallel_ckpt.md` §12.8）；③ 记录 `uart`/`STAGE`/`RESULT` 三项，不能只用「越过某个拍数」判成立。
- **状态**：**RTL 与文档口径均已落地**，代码在 `wt/csr-trap-test` 分支（已 rebase 到 main；待主 session 合并）。
  boot 对照已证伪「本条是 panic 根因」：加该项后跑满 200 M 拍仍在 `vpanic`（`plan/boot_parallel_ckpt.md` §12.8 勘误），
  故本条按**独立合规修复**合入，不承担 boot 判据。验证：`m3_csr_ext` PASS + MATCH、`m3_csr_cov` PASS + MATCH、
  `wt_csr_unimpl`（合法地址不误判 + `0x3FF/0x7FF/0xFFF` 读写全 cause 2 + `mtval` 逐条比对）PASS + MATCH。

## A-218 跨核 AMO 原子性的范围与三条边界（as-built 2026-11-13，来源 C2-2e）

- **已保证（@spec-invariant）**：`N` 个 `MSMPR.SMPEN=1` 的 hart 对**同一** cacheable+shareable
  地址各执行 `M` 次 `amoadd.{w,d} x, inc` ⇒ 终值 `= N*M*inc`，且把各 hart 观察到的旧值
  收集成多重集，它**恰为** `{0, 1, …, N*M-1}`（无重复、无丢失）。
- **机制**（`spec/design/mas_cluster.md` §4.7、`rtl/cluster/openpif_coh_l2.sv` 的令牌）：
  簇级单令牌串行化「读相位 → 写相位 → **写广播完成**」；授予只看「序列器 IDLE + 本 hart
  没有同行的在飞 store」，释放 = 请求方撤销 **且** 本笔写广播 `C_FIN`（尾判据用 CIU 的
  `o_ciu_st_vld` = `T_WB` 被 L2 受理拍，**不是** LSU 的 `o_done` —— 后者只表示 clean 拿到
  了 WBUF 槽）。`SMPEN=0` 的核不进令牌，路径与 as-built 逐拍相同。
- **三条边界（有意不覆盖）**：

  | # | 边界 | 依据 | 影响范围 | 验证 |
  |---|---|---|---|---|
  | 1 | **AMO 与同址普通 store 并发不保证线性化**（普通 store 落在 AMO 读/写相位之间时，其效果被 AMO 的新值覆盖而 AMO 未观察到它） | 本设计的一致性口径是「L2 唯一一致性点 + L1D 写穿 + 失效」，**无行所有权状态**（MESI/目录锁）；AMO 的独占只作用于别的 AMO。手册 p91–92 只要求 shareable+cacheable 页由硬件维护一致性，未给 AMO-vs-store 的原子性口径 | 所有 `SMPEN=1` 的核；`spec/ip/memory_model.md` §2.1.1 同步登记为残留风险 | **无用例覆盖**。`m4_amo_coh` 只测 AMO-vs-AMO。彻底解决需 C2-3 的 MESI/目录形态 |
  | 2 | **NC/Device 段 AMO 不串行化到「写落地」** | 令牌会把两笔 NC AMO 串行化，但 `expect_wb=0` ⇒ 释放只看请求撤销；NC 写经 L1D 旁路队列异步出总线、无 `T_WB` 事件 ⇒ 读-改-写之间仍可能被插入。`R3S1 §6.5` 只规定物理访问顺序，未要求 I/O 区 AMO 原子 | 全部 NC/Device 段的 `amoadd` 等 9 类 RMW | 无用例（现有 AMO 用例都在 RAM 段）；口径见 `spec/ip/isa.md` §2.3 |
  | 3 | **`SMPEN` 混用破坏原子性**（同一共享内存域内 `SMPEN=0` 与 `SMPEN=1` 混用） | `SMPEN=0` 的核不进令牌、也不收监听（R3S1 p157，复位 0）⇒ 它与别人的 AMO 并发即丢失更新。该位的前提是「一致性域内一致」 | 多核软件配置；硬件**不检测** | 无用例；`m4_amo_coh` 在进入 AMO 前由软件把参与核的 `SMPEN` 置 1（用例内 `csrrsi zero, 0x7f3, 1`） |

- **软件约束**：一致性域内所有参与核 MUST 同时置 `MSMPR.SMPEN=1`；不得依赖 AMO 与普通
  store 的原子性（需要 RMW 语义时，两端都用 AMO）。

## A-219 Zicbom/Zicboz 的 ISS 与 RTL 分叉（本核不实现 `cbo.*`，2026-11-14）

- **现象**：`models/iss/internal/isa/tables_gen.go` 里仍带 `cbo.clean`/`cbo.flush`/`cbo.inval`（及 `cbo.zero`），
  而 RTL 的 MISC-MEM 分支把 `cbo.*` 一律投 `d_illegal`。含 `cbo.*` 的 ELF 在两栈上会分叉（ISS 执行，RTL 报非法）。
- **依据**：本核实现的缓存管理走 XTheadCmo 等价指令（`th.dcache.cva`/`civa`/`iva`/`iall`，R3S1 §18.4、
  `spec/ip/isa.md` §2.10），手册未声明 Zicbom 扩展。
- **影响范围**：`verification/testcases/directed/m4_coh_cmo`、`m5_cmo*` 全部按 XTheadCmo 编写（已在 README 注明映射）；
  ISS golden 生成侧若用含 `cbo.*` 的镜像会得到与 RTL 不同的结果。
- **处置**：① 用例与 golden 一律使用 XTheadCmo；② ISS 的 `cbo.*` 表项待 ISS owner 决定是否删除或改为
  unimplemented（`models/iss/internal/isa/tables_gen.go`）；③ 在这之前，任何含 `cbo.*` 的镜像**不得**作为 RTL/ISS 差分依据。
- **状态**：RTL 侧行为为准（illegal），ISS 侧待收敛。登记人：主 session；发现者：`CohGc03`。

## A-221 LLP `base_mask` 采用高位掩码 `~(size-1)`（判据式，2026-11-14）

> 编号说明：主 session 指派为「A-201」，但 **A-201 已被 `STIMECMP` 归属占用**（见上表），故按序取 A-221。

- **依据**：集成手册 R2S1 §6.4.5 表 6.10（**PDF p67**）给的是命中判据
  `(current_addr & pad_llp_base_mask) == (pad_llp_base_addr & pad_llp_base_mask)` 与
  「LLP 分配的地址空间大小需要设置为 2 的次幂」，**没有**规定「掩码」是窗口内的低位掩码
  还是窗口外的高位掩码。按判据本身，只有**高位掩码**（`mask = ~(size-1)`，高位 1、低位 0）
  才是「2 的幂次窗口」的正确译码：低位掩码（`mask = size-1`）只比较窗口内的偏移，
  会让任意一个 `size` 对齐的块都命中。
- **判据（本仓口径）**：
  - `mask = ~(size-1)`；`size = ~mask + 1` MUST 是 2 的幂次（仿真期校验，与
    `rtl/bus/llp/openpif_llp_top.sv:216-221` 的断言同源）；
  - `size = 0`（`mask` 全 0）= 整个地址空间 ⇒ **恒命中**；`mask` 全 1 = 1 B 窗口
    ⇒ 仅 `pa == base_addr` 命中；
  - 命中判据仍是手册原式，不改。
- **作废口径**：`plan/wiring/TrackC.md` §6.2 原文的「`mask` MUST 是 2 的幂次窗口的掩码
  （`(mask+1) & mask == 0`）」是**低位掩码**写法，与 `openpif_llp_top` 的实现/断言互斥，
  已于 2026-11-14 按本条更正（主 session，`10e7f9c3`）。
- **影响范围**：cluster 顶层 `llp_base_mask` 端口（S1 接线）、`openpif_llp_top.llp_base_mask`
  与其仿真期断言、`rtl/lsu/openpif_lsu_llp_split.sv` 的 `i_llp_base_mask`（本地译码必须与
  `openpif_llp_top.llp_hit` 逐值一致，否则不分流 + `$error`）。
- **验证方式**：`bash verification/tb/unit/run_lsu_llp_split_unit.sh`（T5a：`mask` 全 0 ⇒ 恒命中且
  分流；T5b：`mask` 全 1 ⇒ 仅 `pa == base` 分流、`base+8` 回 L1D），正常档
  `[split-tb] PASS: 69 checks, 0 errors`。
- **状态**：已落地（RTL 与文档同步）；登记人：主 session 指派，执行 `ProdLsuLlp`。



## A-222 非对齐与地址翻译的判定顺序由实现定义（EX 先判对齐 `cause 4`；2026-11-14）

- **事实**：同一条指令同时具备「非对齐」与「页错」时，本核在 **EX 级先判对齐**
  （`rtl/core/openpif_core.sv:3011` 附近）⇒ 报 `cause 4 load address misaligned`；
  参考模型 ISS（`models/iss/internal/cpu/core.go` 的 `loadMem`）**先翻译** ⇒ 报 `cause 13 load page fault`。
- **依据**：RISC-V 特权规范对「非对齐异常与页错的优先级」**未规定**，允许实现选择，两种都合法。
  旁证：ACT 的非对齐用例必须给 Spike 配 `--enable-misaligned`/`_zicclsm` 才能与 DUT 对齐
  （见 `verification/testcases/riscv/SOURCES.md §4` 与 `§8.1`）。
- **影响范围**：仅「**未映射地址上的非对齐访问**」这一交叉场景；已映射地址两侧一致。
  `verification/testcases/directed/m2_mtval/` 的非对齐子项**故意使用已映射页**让两侧一致，
  该分歧只记录不断言，避免把实现定义差异当缺陷。
- **验证方式**：`m2_mtval` 非对齐子项（`cause 4` + `mtval`=有效地址，页已映射，两侧 MATCH）；
  交叉场景行为由本条固定，不进回归判据。
- **状态**：已落地（仅文档）；编号由用户核准（决策 `1-01`，2026-11-14）。

## 待登记假设（候选，编号待 owner 分配；2026-11-14）

> 本清单只收「已知需要一条 A-NN、但编号与表述尚未经 owner 核准」的条目。
> **不要**在此处自行编 A 号；owner 核准后移入上面的正式条目并删除本行。

| 候选 | 现象 | 触发条件 / 何时必须补 | 影响 | 建议验证 |
|---|---|---|---|---|
| **DTM/TAP 的 TB 替身** | official TB 用 **DMI 直驱**替代 JTAG TAP：RTL 里 `openpif_dtm` / `openpif_dtm_dmi_cdc` / `openpif_dbg_apb` 均无实例化点（`plan/ongoing/unwired_audit.md` §3），`verification/tb/vcs/tb_official_dtm.sv` 直接在 TB 侧驱动 DMI | 任何以 official TB 的 `debug`/halt/resume 结果论证「调试面已验证」时；或 `W-02`/`W-03` 开工前 | 调试证据只在 **DMI 层**成立，JTAG TAP→DMI 物理链路未验；`tb_official_dtm.sv:19` 头注释引用的 `A-135` 实为 **RVC 取指口径**（文档引用错误） | 真 JTAG 时序用例（需 pad 层）；在此之前调试面结论一律注明「DMI 直驱替身」 |
| A-223 | code-cluster C-19B（CLINT 权限） | 手册 §1.1（PDF p116–p118）规定 S 态「只能读写自己的 SSIP/STIMECMP」，但 CLINT 的 APB 端口不带请求者 hart 索引、手册也未定义该信号名。**决策（2026-11-15）**：给 `openpif_clint` 与 `openpif_pic_top` 增加 `i_req_hart`（`$clog2(N_HART)` 位，SoC/CIU 驱动；默认档 `N_HART=1` 等价于现状）；S 态访问非本 hart 的 SSIP/STIMECMP 按 APB `pslverr` 拒绝。**影响范围**：`openpif_clint`、`openpif_pic_top`、`openpif_core`（`USE_RTL_PIC=1` 时）、`openpif_cluster`。**落地时点**：W8（当前 `core.sv`/`cluster.sv` 被 T-W7-1/T-W7-6 持有）。**验证方式**：unit TB 断言「S 态 hart0 访问 hart1 的 SSIP → err=1，访问自己的 → err=0」 |
| A-224（**2026-11-15 裁决 1-02：取 R3S1 Device**） | code-cluster C-14 / VF-F14（PMA 段外默认属性） | **两份手册冲突（VERIFIED）**：集成手册 R2S1 §12（`integration_manual_r2s1.md:2193`）写「不在 8 段区间内的地址属性默认为 **cacheable**」；用户手册 R3S1 §1.2（`user_manual_r3s1.md:1832`）写同一句但默认 **Device（SO=1）**。当前 RTL（`openpif_pma_cfg.sv:60-72` + `core_defs_pkg.sv:1909-1911`）实现 cacheable，`spec/ip/memory_model.md:64`/M-V2 写 Device（按 R3S1）。**已裁决（用户 2026-11-15，决策 1-02）**：取用户手册 R3S1 的 **Device（SO=1, C=0）**；已改 `openpif_params_pkg::openpif_sysmap_so/c` 与 `core_defs_pkg::openpif_pma_so` 的段外分支，`spec/ip/memory_model.md` 无需改动（原本即 Device）。验证：`verification/testcases/directed/m5_dft_cfg` 的 `tb_m5_pma`（两条实现逐点比对）。**影响范围**：`rtl/common/openpif_pma_cfg.sv`、`spec/ip/memory_model.md`、`verification/testcases/directed/m5_pma`。 |
| A-225 | 决策 2-02（PRED_EN 默认档） | `openpif_core_ifu_l1i.PRED_EN` 默认由 `1'b0` 改为 **`1'b1`**（用户 2026-11-15 决策 2-02）：BPU 进默认网表、分支预测默认生效。**影响**：五基线拍数重定（m1_boot 1869→1874、m3_csr_cov 4485→4490、m5_bus_mlp_cap 4571→4596；m2_amo/m4_smp_basic 不变），signature 全部不变；`PRED_EN=0` 仍可显式关闭，用作「无预测基线」对照。**已知未闭环**：MHCR/MHINT 的逐项门控位尚未引出（`FE-F1b`），预测器默认恒开。 |

## A-226 `misa.B`（bit1）清 0：如实反映 B 扩展未实现（用户决策 1-02，2026-11-17）

- **事实**：`rtl/core/pkg/openpif_core_defs_pkg.sv` 的 `MISA_VALUE` 原为 `64'h8000_0000_00b4_112f`，
  逐位照抄 R3S1 手册复位值（A-32），其中 bit1（B）为 1。但全仓检索
  `rtl/core/openpif_dec.sv` 对 Zba/Zbb/Zbs 家族（`sh1add/slli.uw/add.uw/andn/orn/xnor/clmul/
  clz/ctz/cpop/min/max/rol/ror/bset/bclr/binv/bext/orc.b/rev8/zext.h` 等 34 条）**零命中**
  （仅 AMO 的 MIN/MAX 与矢量 VMIN/MAX 命中同名检索式）⇒ 软件读到的 `misa.B=1` 属虚报。
- **依据**：用户决策 1-02（2026-11-17，批准清 bit1）+ 上述译码检索事实；
  `spec/ip/scope.md §2.1` 的 B 行、`plan/ongoing/ledger_front.tsv` FE-F4、
  `internal design-review records` F4 均记录同一缺口。
  特权规范允许 `misa` 的扩展位为 WARL 式只读常量，清位不违反规范。
- **决策**：`MISA_VALUE` 由 `64'h8000_0000_00b4_112f` 改为 `64'h8000_0000_00b4_112d`
  （仅 bit1 变化，bit21（V）等其余位不动，`g_misa_v_err` 断言不受影响）；
  ISS `models/iss/internal/cpu/csr_defs.go::misaValue` 同步为同一常量。
- **影响范围**：`MISA_VALUE`（RTL 与 ISS 两份常量）、`spec/ip/scope.md §2.1`、
  ；`verification/testcases/riscv/act4/openpif/openpif_isa.yaml` 的注释口径
  （`ISA` 字段不变，仍为 `RV64IMACZicsr_Zifencei`）；整字比较 `misa` 的 directed 用例
  `m3_csr_ext`、`m3_csr_cov`、`m2_trap_su` 及其 `expected.txt`
  （signature 字由 `0x00b4112f` 变 `0x00b4112d`）；任何读 `misa` 判 B 位的软件/ACT 用例
  将从「疑似支持」变为「明确不支持」。
- **验证方式**：本机 `utils/rtl_lint.sh --path rtl`（0 error/0 warning）；
  `utils/rtl_sim.sh --case m3_csr_ext`（`RESULT … PASS` + signature MATCH）；
  `go test ./internal/cpu/`（`iss` 侧常量同步）。
- **风险**：`MISA_VALUE` 与手册复位值**不再逐位一致**，属**有意偏离**（仅 bit1），
  必须在 ACT 报告的「未实现及理由」节列出；若将来实现 Zba/Zbb/Zbs，须把 bit1 置回 1
  并同步本常量与全部整字比较用例。

## A-227 ipgen 模板加 3-bit 舍入编码（RMM 真实现），属本仓受控偏离（2026-11-24）

**背景**：RISC-V F/D 的 RMM(rm=4) 是必选模式，厂商 DW 生成核只接受 2-bit `rnd_mode`（RNE/RTZ/RDN/RUP），把 RMM 近似成 RNE 属 ISA 不合规（`I-153`）。转换类已用「RTZ + 手工余数比较」在 `rtl/fpu/**` 内真实现；算术类（fadd/fmul/fmadd/fdiv/fsqrt + f2f/f2xp/fxp2f）必须看 GRS，而核不暴露 ⇒ 唯一精确路线是把模板 `rnd_mode` 加宽到 3 bit 并新增 `3'd4: inc/up = guard`。

**决策**：在 `ipgen/ips/*.py` 做本仓私有补丁（非厂商原始配置），重生成 `rtl/gen/Pif_fp_*`。**影响范围**：`rtl/gen/**`（全部 FP 生成物模块名与端口位宽变化）、`synth/openpif_core_top/filelist/*.f`、`spec/design/rtl_hierarchy.json`；`equiv_shipped` 基线整体作废，需以新生成物重建。**执行约束**：在 `wt/rmm3` 分支做；旧生成件 `mv temp/deleted/gen_rmm2/` 保留；非 RMM 路径必须逐字节/逐位等价（h/s/d 现有 4135 行向量对比，不只靠单测）。**验证**：`verification/tb/unit/fpu` 全绿（含算术 RMM tie 向量）、`ISA_FP` 越过 `INST146@0x8000aa3c`、CoreMark 2,748,438（±0.3%）、`m2` 19/19、ACT 64/64。**落地时点**：由主 session 合并（分支 `feat/rmm3`）。**状态（2026-11-24，持续）**：5 组件 × 4 变体 = **20 个 `rtl/gen` 文件已重生成**（add/mult/madd/div_seq/piped_fp_sqrt，`rnd_mode` 2→3 bit，模块名/文件名不变）；`fp_fp2fp`/`fp2fxp`/`fxp2fp` 端口**保持 2-bit**（转换类走 `rtl/fpu` 的手工精确路径），blast radius 收窄到 20 文件。A/B：`ipgen sim` 每组件 400 向量（rnd 0–3 对照 + 含 rnd 4）全 PASS；`ISA_FP` PASS（94654 拍）；CoreMark 2,748,438（0% 偏差）；`verification/tb/unit/fpu` 6678 checks 全绿；参考 TB 全量例 Verilator PASS=10（含 ISA_FP），与基线持平。旧生成件在 `temp/deleted/gen_rmm2/`。

## A-228 `didt_wfi_novec` 记 known-fragile，保留 LSU 3 级流水（用户决策，2026-11-24）

- **决策**：以 CoreMark 分数为优化目标的指令下，选择合入 LSU 三级 load 流水（i10 2,490,969 → 2,098,051，score 4.7663），
  接受官方 `didt_wfi_novec` 从 PASS 翻 FAIL（官方 VCS 18/0/1 → 17/1/1）。台账 `I-176`。
- **依据**：DIDT 定时器 `time+500` 为固定拍数；核加快后同样 500 拍多退休 3 条，中断落点位移；
  厂商 handler `__asychronous_sint` 用 `sd` 存、`lw` 取（32 位截断）⇒ 值 0x5555_5555_AAAA_AAAA 被恢复成
  0xFFFF_FFFF_AAAA_AAAA ⇒ 12 条 `feq.d` 全假。单例 A/B：纯净 35,400 PASS / +A 35,225 PASS / +A+B 28,794 FAIL。
  两种中断落点都是架构合法点，故不是 RTL 缺陷。
- **未采纳的路径**：① 不合 B（保住 18/0/1，放弃 −9.50%）；② 按场景（miss/DIDT）回退一拍 = 故意降速，
  且需 replay 网络；③ 修改厂商 handler 为 `ld`（改动官方用例语料，需另行批准）。
- **影响面**：`SC-1-03` 的 `PASS=19` 目标当前实际 17；A 单独交付档为 18/0/1（2,318,398 拍）可作回退。

## A-229 官方 TB 模型修正：PLIC gateway in-service/claim 掩码 + stuck-self-loop 判据收窄（2026-11-25）

- **改动对象**：`verification/tb/vendor/vendor_axi_ram.sv`、`verification/tb/vendor/tb_vendor_core.sv`（厂商 TB 转写件，外部事实源的本地模型）。
- **改了什么（与原版并排，见 `git log -p -- verification/tb/vendor/`）**：
  1. PLIC `pend_q` 的 claim 清除掩码：旧实现把 `plic_best_m/s`（**源号**）直接当位掩码用
     （claim 16 ⇒ 清 bit4），claim 从不清 pending；改为 `32'd1 << plic_best`。
  2. 补 gateway `in_service_q`：claim 置位、complete（`0x200004`/`0x201004` 写源号）清零；
     电平撤销时自满足条件（应对“claim 读被 flush 作废后重发”的形状）。
  3. `stuck self-loop` 判据加 `n_lane == 1`：真正的 `j .` 自环每拍只退休 1 条；旧的“只比最年轻 lane”
     在 6-wide 紧循环（`c.nop/addiw/bnez` 达 3 条/拍）上 8 拍即误报。
- **为什么不改就必挂**：修正 `I-180`（中断只在退休边界采信 + `mret` 恢复 MIE 生效）后，PLIC 缺 in-service
  会让电平源在 claim 当拍重新锁存 ⇒ `sleep` 风暴式重入 handler、永不结束；而不修 `stuck self-loop`
  会把 6-wide 紧循环误判为死循环。
- **没有放宽任何 PASS 判据**：`report=TEST PASS` 的判定条件、`+require_claim`、`max_cycles` 与中断注入时序
  全部未动；仅第 3 条把一条**本地自加的启发式 FAIL** 收窄（厂商 `tb.v` 本身没有该判据，只有
  `MAX_RUN_TIME` 与 `LAST_CYCLE 无退休`）。
- **验证**：`sleep`(51,644) / `plic_int`(2,174) / `didt_wfi_novec`(32,770) 三例在**改后 TB** 上仍 PASS，
  且 `plic_int`/`sleep` 必须看到 `PLIC_CLAIMS ≥1`（非空判）；官方 VCS 全量 全量例 18/0/1。

## A-230 跨段超级页按「基址段」PMA 属性（用户决策 X-02，2026-11-27）

- **手册事实**：PMA 按 4 KB 段（`sys_base/sys_mask` 命中）逐段定义；一个 2 MB/1 GB 叶页的 VA 范围可以
  跨过段边界，此时同一页内不同 4 KB 子页本应取不同属性。手册未定义跨段时的取值（属本仓 UNKNOWN）。
- **本仓决定（用户批准 `X-02`）**：跨段超级页**统一采用基址所在段的属性**（fill 时按基地址算一次，
  存入 TLB 项的 `attr` 字段）。命中断路径因此不再做逐拍 PMA 比较。
- **动机**：`io_out` 是 2.5 GHz（0.4 ns）的真 blocker —— 现实现 `pend_valid_q → dtlb_resp_attr_o`
  实测 0.5116（纯输出预算 0.35）。PMA 锥（≈0.19）与 PA 同源于 CAM 选中项、不可 hoist；结果寄存会让
  attr 晚 1 拍而 LSU 在 E2 同拍消费（CoreMark +30~40%，CPI 死刑）。跨段按基址段是唯一能同时保住
  语义可解释性与 CPI 的选项。
- **影响面**：仅「跨段超级页」这一情形；4 KB 页、非跨段超级页的属性均与手册一致。
  CoreMark/ACT 语料以 4 KB 页为主 ⇒ 预期零可见差异，但**必须实测**。
- **验证要求（合并前强制）**：① 定向用例构造「2 MB 叶跨段」并断言取**基址段**属性（记录为期望行为）；
  ② m3（cache/TLB/分页）与 ACT 246 的 FAIL 集合与基线一致；③ legacy 81/15 不变；④ i10 逐位 1,666,740。
- **回退路径**：若某真实场景需要逐 4 KB 精确属性，回到「跨段超级页 3 拍慢速路径」（`I-330` 设计已留档：
  beat0 锁项/VA → beat1 锁 PA → beat2 PMA → beat3 resp，代价只在罕见事件）。

## A-231 BPU 的 call/ret 分类载体：FTB 槽零宽度码点 + `jalr` call 残余缺口（2026-11-27）

- **问题**：`bpu.md` §5.5/§7 要求 F3 按 `is_call`/`is_ret` 产生 RAS push/pop，但 F3 只能看到 FTB 槽的
  **2 位 btype + 1 位 cond**，看不到指令本身——`is_call`/`is_ret` 只存在于 decode 后的 uop 上，fetch 管线
  里没有 rd/rs1（`i_e1_call_ret` 只到 ibuf 的预测 sideband）。把分类位送进 F3 需要新增 fetch→BPU 端口
  或加宽 FTB 槽。
- **本仓决定**：既不新增端口也不加宽 FTB 槽（45→46 bit 会让 `rtl/mem` 生成物与 `sram_inventory` 失效，
  且 +1.74% 面积）。改用**零宽度编码**：`(cond=0, btype=2'd0)` 在槽内是空闲码点（cond=1 时 btype 无意义），
  用它表示 `JAL-call`（`rd∈{x1,x5}` 的 `JAL`/`C.J`）。uBTB 保持 4 码语义（JAL-call 按 JAL 记），
  故 F1 与软失效口径逐位不变；`bpu2ftbtype`/`ftbtype2bpu` 是唯一的编解码入口。
  **实测（S1，2026-11-27）**：该编码已实现并跑通（i1 上 `push:call` 15.9 → 5.0），但 **discard**：
  F3 投机 RAS 无检查点 ⇒ 栈深在 0/32 两端来回撞（i10 `cyc@32` 53.6%），`ret_tgt` 14,158 → 18,697、
  i10 +0.60%。RTL 已回退，patch/实测见 `reports/experiment/ret-ras-20261127.md` §10。编解码函数
  `bpu2ftbtype`/`ftbtype2bpu` 随 patch 一起归档，可原样复用。
- **残余缺口（规格未闭合）**：`jalr`/`c.jalr` 的 call（`rd∈{x1,x5}` 且非 ret）没有第 5 个码点，
  仍按 JALR/RET 处理 ⇒ **不 push**（规格口径下应 push）。本负载（CoreMark hp10）该类静态站点 6 个。
- **结构性缺口（另一层）**：RAS 的 `i_chk_valid` 恒 0 且 `BPU_V2_RAS_KEEP=1` ⇒ 错误路径上的 push/pop
  **不可撤销**，栈被重定向路径的幽灵 push 单调推满（实测 150k 拍内 net +24.8k push，88% 的拍栈深贴 32）。
  需要的检查点接口（`ck_alloc`/`ck_restore` 语义、位宽、时机、rename 需给出什么）见
  `reports/experiment/ret-ras-20261127.md` §9。
- **不变量**：同一 PC 的 btype 在 uBTB（4 码，call 记 JAL）与 FTB 槽（5 码，call 记 `(0,00)`）里的语义差异
  **只体现在 push 判定**；目标与方向判定完全一致。

## A-232 自研扩展 `th.fma.acc`：FMA 累加早唤醒提示（用户批准 1-01，2026-12-02）

- **性质**：本仓**自研指令**，不是 R3S1 手册条目；需求出处 =
  `reports/experiment/asm-perf-eval-20261202.md` §2.3 提案 2（I-584 的 FP 镜像）。
- **编码**：CUSTOM-2（`opcode 0x5b`），`bits[26:25]` 选格式（00=S / 01=D / 10=H / 11 非法），
  `funct3` = `rm`。三条编码 `th.fma.acc.{s,d,h}`，Match/Mask 见 `spec/ip/isa.md` §2.17。
  选 custom-2 是因为 custom-0（0x0b）已被 XThead/XTheadVdot 占用、custom-1/custom-3
  分给并行自研的 `th.crcu8`，custom-2 在 RTL 与 ISS 译码表中均为空。
- **语义**：与 `fmadd.{s,d,h}` 逐位相同（单次舍入 / `fflags` / FS 门控 / rm 合法性）。
  额外信息只是「`rs3` 是同一条 FMA 链上的累加数」的**性能提示**，不改变架构状态；
  硬件可以忽略它而不影响结果。
- **实现边界**：RTL 的早唤醒 = P5 被 FPU 接收的 FMA 在接收后 7 拍广播 dst preg，只把
  `th.fma.acc` 条目的 `src3` 置就绪；`openpif_fp_fma_pipe` 在 E5 用 5 拍写回历史
  CAM 按 `src3_preg` 替换加数。生产者不是 FMA / 距离不匹配时自然回落到普通写回唤醒。
- **不变量**：提示不放松任何正确性检查；`th.fma.acc` 与 `fmadd` 在相同输入下
  结果与 `fflags` 必须逐位一致（ISS 单测 + FPU/core 定向用例）。

## A-233 `openpif_pic_top`：AXI4 从口取代手册 APB 主口（2026-12-02）

- **手册事实**：集成手册 §4.6/§7 给的是 `ciu_pic_*` APB 主口（`paddr[31:0]`、
  `pprot[1:0]`、`psel/penable/pwrite/pwdata`）；R3S1 §10 只定义寄存器偏移。
- **本仓决定**：PIC 作为独立 IP 模块实现，寄存器窗口走**一个 32 bit AXI4 从口**
  （`rtl/pic/openpif_pic_top.sv`），SoC 把 PLIC/CLINT 窗口路由到它。这是
  `spec/ip/interrupt_bus.md` §2.4 P-1 方案 A 的简化版；原 APB 的 `pprot`
  特权语义由 `AxUSER[1:0]` 承载（`2'b11=M / 2'b01=S / 其余=U`），参数
  `USE_AXUSER=0` 时一律按 M 处理（本仓 core 的 AXI 主口没有 user 位）。
- **窗口**：`PLIC_BASE`/`CLINT_BASE` 是参数（缺省 `0x0C00_0000` / `0x0200_0000`，
  与本仓 sysmap 复位地图一致），子模块只译码窗口内偏移（A-19）。PLIC 4 MB、
  CLINT 64 KB；窗口外回 DECERR、非 4 B/非字对齐回 SLVERR（U-10 的 AXI 等价物）。
- **claim 精确性**：只有偏移恰为 `+0x0020_0004`（M）/`+0x0020_1004`（S）的读才
  产生 claim 副作用；读 TH 不会顺手 claim（A-19）。
- **验证**：`verification/tb/unit/pic`（AXI 直驱）；`verification/tb/integration/soc_smoke`（core 主口经
  地址 shim 访问 PIC）。

## A-234 `PLIC_IP` 写：置位语义与 W1C 并存（2026-12-02）

- **手册事实**：p124 §10.2.6 允许 store 置 1/清 0；A-175 已按「直写软件 pending
  （1 置位 / 0 清位）」落地，并**保留**写 1 清脉冲锁存的 W1C 路径。
- **本仓决定（`openpif_pic_plic`）**：每个 IP bit 同时提供两条路径——
  写 1 → 置 `sw_pend_q` **且** 清该源的硬件脉冲锁存 `pulse_q`（W1C）；
  写 0 → 只清 `sw_pend_q`。硬件电平挂起（同步后的电平）不受任何软件写影响；
  claim 同时清 `sw_pend_q` 与 `pulse_q`。
- **可观测性**：脉冲源 pending → 写 1（IP 仍读 1，软件位已置）→ 写 0（读 0），
  两条语义各自可测（单元 TB T6）；电平源写 0 后 pending 仍为 1（T4）。
- **影响面**：只影响 `PLIC_IP` 写；PRIO/IE/TH/CLAIM 不变。

## A-235 `irq_o` 位序契约与 cluster 接线（2026-12-02，与 ClusterTop 对齐）

- **契约**：`openpif_pic_top.irq_o[6*N_CORES-1:0]`，每核 6 位
  `{st, ss, se, mt, ms, me}`（MSB→LSB），即
  `bit[6c+0]=me, +1=ms, +2=mt, +3=se, +4=ss, +5=st`；top 用**显式逐位赋值**，
  不依赖拼接顺序。
- **cluster 侧**（`rtl/cluster/openpif_cluster.sv`）：每信号独立向量
  `pad_core_{me,ms,mt,se,ss,st}_int[N_CORES-1:0]`，内部映射 mip 位
  me→11、ms→3、mt→7、se→9、ss→1、st→5。SoC 侧逐位直连：
  `irq_o[6*c+0]→pad_core_me_int[c]`，其余同理；**不需要 RTL 重映射**。
- **验证**：单元 TB T10 对 6 个中断分别做 one-hot（只允许对应位为 1）并断言
  另一核的 `irq_o[11:6]` 不受影响。

## A-236 CLINT 的 S 态 own-hart 判定缺省关闭（2026-12-02）

- **手册事实**：p116–p118 规定 S 态「只能读写自己的 SSIP/STIMECMP」；但
  A-223 的 `i_req_hart` 前提是 APB 口能唯一确定 requester hart。
- **本仓决定**：`openpif_pic_top` 是 SoC 级单 AXI 从口（多核共享），没有
  requester hart，故 `openpif_pic_clint` **不判 own-hart**：S 态可访问任一
  hart 的 SSIP/STIMECMP（其余 S 态权限仍按 §1.1：MSIP/MTIMECMP/MTIME/STIME
  拒绝）。这是与 A-223 的已知差异；如后续需要，可在 top 增加
  `i_req_hart`/按 AXI ID 映射后打开。
- **MTIME 来源**：缺省取 `sys_cnt_i`（SoC 预同步，A-25）；`MTIME_INTERNAL=1`
  时用模块内自由运行计数器，仅供自包含 TB。

## A-237 自研指令 `th.crcu8` 的编码与语义（用户批准 1-01，2026-12-02）

- **背景**：`reports/experiment/asm-perf-eval-20261202.md` §2.3 提案 1。CoreMark 的 CRC-16
  字节步进在 asm9 里是「查表 load + xor」，占用 load-use 链；改为单条 ALU 指令可缩短该链。
- **决策**：新增 R 型指令 `th.crcu8 rd, rs1, rs2`，编码 = `custom-3 (0x7B)` + `funct3=000`
  + `funct7=0000000`（match `0x0000_007B`、mask `0xFE00_707F`）；语义
  `rd = (rs1 >> 8) ^ zext16(lfsr8(rs1[7:0] ^ rs2[7:0]))`，lfsr8 = 反射 poly `0xA001` 的
  8 步条件移位（等价 CoreMark `crcu8`）。1 拍 ALU、无 `MXSTATUS` 门控。
  **`rs1[63:16]` 经 `(rs1>>8)` 原样透传**（不做 16 位截断），软件保证 CRC 零扩展。
- **为什么不复用 custom-0/1**：custom-0 已被 XThead 五族占满；custom-1 是手册第 12 章
  协处理器 CPX 的固定空间（未实现、恒非法），复用会让未来协处理器无法落地。
  custom-2 已被并行自研的 `th.fma.acc`（A-232）占用；custom-3 在全仓（RTL/ISS/手册）
  无使用者，取 custom-3。
- **依据**：手工编码定案（本仓自研，非手册指令）；CoreMark `core_util.c::crcu8` 的逐位
  循环给出语义金标准。
- **影响范围**：`rtl/decode/openpif_decode_pkg.sv`（7'h7b 分支）、
  `rtl/exec/openpif_alu.sv`（ALU_CRCU8）、`rtl/common/openpif_types_pkg.sv` +
  `rtl/exec/pkg/openpif_exec_pkg.sv`（新增 6'd58 追加码）、`models/model_v2/isa`（ISS 镜像）。
  旧的「custom-1/2/3 恒 illegal」表述在 custom-3 的这一个格上失效，其余格不变。
- **验证方式**：`bash verification/tb/unit/decode/run.sh`（合法/保留格）、`bash verification/tb/unit/exec/run.sh tb_crcu8`
  （全 256 表值 + 边界）、ISS 单测（2^16 CRC × 字节采样）、
  `verification/testcases/legacy/directed/m4_crcu8`（tohost PASS + signature）、asm10 vs asm9 实测。
