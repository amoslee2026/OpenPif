---
title: 指令集规格（R3S1 第 3 章）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, isa, rv64, xthead, coprocessor]
related_docs:
  - scope.md
  - coprocessor_interface.md
  - ../design/iss_matrix_isa.md
  - ../design/iss_matrix_mem.md
  - ../design/assumptions.md
  - 变更记录.md
section_meta: []
---

# 指令集规格（R3S1 第 3 章，PDF p42–p58）

来源：R3S1 用户手册（Rev.11，442 页，）。本文件只取证 **第 3 章（PDF p42–p58 = 印刷 p15–p31）**；页码一律 PDF 页序（printed = PDF − 27）。跨章事实标「跨章（本文件不取证）」并只给承接文档指针，不当成本文件的证据。

逐条指令清单不在此重抄：助记符、表号、PDF 页、附录术语页、`READY`/`NEEDS_SPEC`/`OUT_OF_SCOPE` 状态见 `../design/iss_matrix_isa.md` §1–§3。本文件回答四件事：各扩展支持到什么程度、特权/异常交互、手册特别声明、RTL 译码与执行面要求及可测验收点。

| 我需要… | 章节 |
|---|---|
| 看各扩展支持程度、条数与总览 | §1 |
| 看某个扩展的规则、声明与 RTL 要求 | §2 |
| 看门控、译码、异常等横切要求 | §3 |
| 看未决项与建议新增假设 | §4 |

## 1 支持范围与总览

### 1.1 手册声明的扩展组合

- OPENPIFV3 声明支持 **RV64GCV**，并在其上扩展：算术运算类、位操作类、内存访问类、Cache 指令子集、多核同步指令子集、半精度浮点指令集、厂商协处理器扩展指令（R3S1 §3.2 开篇，PDF p50 / printed 23）。
- 手册措辞中的 `G` 含 `D`，但 R3S1 已删除 RV64D（附录 A 无 A-5 节）。**用户 2026-11-13 决策 X-02=2-01：RV64D MUST 实现**（`../design/assumptions.md#A-17b`，原 A-17 作废）→ 实现为 **RV64IMAFD(C)V**；RV64C 中的 `C.FLD/C.FSD/C.FLDSP/C.FSDSP` 同属 D 档，**已按 A-17b 实现**（见 §2.5；旧「不在本波次」表述作废，`assumptions.md#A-165`）。
- RV64V 无指令表，正文只有一句「参考 RISC-V “V” Vector Extension, Version 1.0」（R3S1 §3.1.6，PDF p50 / printed 23）。
- 跨章边界：非对齐访存与分页在第 6 章、Cache 微架构在第 7 章、RVV 实现约束在第 8 章、门控位在附录 C、协处理器时钟级接口在第 12 章（该章已由 `coprocessor_interface.md` 承接）。本文件不取证这些章节。

### 1.2 扩展总表

| 扩展 | 手册位置 | PDF 页 | 条数 | 支持程度 |
|---|---|---|---|---|
| RV64I | §3.1.1 表 3.1 | 42–45 | 63 | 全实现 |
| RV64M | §3.1.2 表 3.2 | 45 | 13 | 全实现（命名差异见 §2.2） |
| RV64A | §3.1.3 表 3.3 | 46 | 22 | 全实现（拆分执行） |
| RV64F | §3.1.4 表 3.4 | 46–48 | 30 | 全实现 |
| RV64D | 手册未列（G 隐含） | — | 30 | **全实现**（2026-11-13，A-17b，见 §2.4.1） |
| RV64C | §3.1.5 表 3.5 | 48–50 | 37 | **全实现**（33 条 + 4 条 D 类压缩，2026-11-13，A-17b，见 §2.5） |
| RV64V | §3.1.6 | 50 | 未给表 | 声明支持，细节待第 8 章；数据类为**部分实现**，向量浮点（OPFVV/OPFVF）**not-implemented**（显式非法，见 §2.6.3） |
| 算术运算类 | §3.2.1 表 3.6 | 50–51 | 11 | 受门控（§1.3） |
| 位操作类 | §3.2.2 表 3.7 | 51 | 8 | 受门控 |
| 内存访问类 | §3.2.3 表 3.8 | 52–53 | 56 | 受门控 |
| Cache 指令子集 | §3.2.4 表 3.9 | 54 | 18 | 双选门控 |
| 多核同步子集 | §3.2.5 表 3.10 | 54–55 | 4 | **全实现**（单核语义，2026-11-13，见 §2.11） |
| 半精度浮点 | §3.2.6 表 3.11 | 55–56 | 32 | **无门控**，直接可用 |
| 协处理器扩展 | §3.2.7 表 3.12 | 56–58 | 29 | 受门控；详规见 `coprocessor_interface.md` |
| Zicbop（`prefetch.i/r/w`，手册未列、工具链 `-march` 口径） | — | — | 3 | **全实现为 NOP**（基础 ISA，无门控，见 §2.14） |
| Zawrs 1.0（`wrs.nto`/`wrs.sto`，手册 §1.5 声明、第 3 章无条目） | — | — | 2 | **partial**（2026-12-09：两条均译码并执行，但为「立即完成、不驻留」的退化实现（§13.1.1 允许），见 §2.6.3） |
| Svinval 1.0（`sinval.vma`/`sfence.w.inval`/`sfence.inval.ir`） | — | — | 3 | **partial**：`sinval.vma`=SFENCE.VMA 全量超集；后两条按架构允许的 NOP（次序由 SINVAL 握手覆盖），见 §2.6.3 |
| XTheadVdot（`th.vmaqa*`，厂商 A 独立规范；手册第 3 章**未列**） | —（仅工具链 `-march` 出现，§2.14） | — | 14（7 助记符 × 掩码/非掩码） | **OUT_OF_SCOPE**：需先有 RVV（本树 `misa.V=0`）；14 条编码已冻结并判非法（非静默），见 §2.16 |

条数之和 165（RV 基础，含 D 压缩 4 条）+ 129（厂商扩展）+ 29（协处理器）= 323 条具名指令，另加 RVV 14 个指令族 → 337，与 `../design/iss_matrix_isa.md` 的矩阵总行数一致。**XTheadVdot 的 14 条不在本计数内**（手册第 3 章未列，属独立的 厂商 A 规范，见 §2.16）。

### 1.3 门控矩阵（`MXSTATUS`）

| 指令组 | `CUSTISAEE` | `COPINSTEE` | 判定 | 不满足时 |
|---|---|---|---|---|
| 算术运算、位操作、内存访问（开篇还点名「AI 扩展指令」，第 3 章无对应表，见 U-ISA-10） | 1 | 0 | 两者同时满足 | 非法指令异常 |
| Cache 指令子集、多核同步子集 | 1 | 0 | 或 0 / 1（恰一为 1） | 其余组合 → 非法指令异常 |
| 厂商协处理器扩展 | 0 | 1 | 两者同时满足 | 非法指令异常 |
| 半精度浮点 | 不检查 | 不检查 | 不判定 | 无（直接可用） |

取证：R3S1 §3.2 开篇（PDF p50 / printed 23）、§3.2.7.2（PDF p57 / printed 30）。表中「二者恰一为 1」是对手册「A=1,B=0 或 A=0,B=1」的直接改写；`(1,1)` 与 `(0,0)` 两种组合手册未列举，按非法处理（本地草稿 `ISA-P-9`）。`CUSTISAEE`/`COPINSTEE` 的 bit 位置第 3 章未给（U-ISA-1）。

## 2 各扩展规格

### 2.1 RV64I 整型（§3.1.1，表 3.1，PDF p42–45 / printed 15–18）

- 支持程度：63 条 —— 加减 6、逻辑 6、移位 12、比较 4、数据传输 2、分支跳转 8、内存存取 11、控制寄存器 6、低功耗 1、异常返回 2、特殊功能 5。
- 手册声明的延时：算术/逻辑/移位/比较/分支/跳转/`ECALL`/`EBREAK` = 1；访存「WEAK ORDER：LOAD ≥3、STORE 1；STRONG ORDER：不定周期」；`CSR*`、`MRET`/`SRET`、`SFENCE.VMA`、`FENCE.I` = 阻塞执行、不定周期；`FENCE` 不定周期；`WFI` 不定周期。
- 特权/异常：表内列出 6 条 CSR 指令 → Zicsr 面必须实现；`FENCE.I`/`SFENCE.VMA`/`MRET`/`SRET`/`WFI` 的权限检查与异常编号在第 4/5/6 章（跨章，本文件不取证）。
- 手册特别声明：只给「阻塞执行/不定周期」的定性描述，未给同期退休数、FENCE 覆盖粒度、WFI 唤醒条件。
- 实现要点（RTL）：主译码表覆盖 63 条并对保留编码给出 `illegal_instr` 出口；`JALR` 目标须清 bit0，`rd=x0` 不写回；`FENCE.I` 必须清空前端取指队列并无效 I-cache，且不早于更老 store 全局可见；阻塞类指令（CSR/MRET/SRET）需「更老指令全退休 + 在途访存全应答」的进入条件。
- 验收（gate）：`G-ISA-I-1` 63 条逐条定向 + 保留编码 → illegal（rv64ui 全 pass）；`G-ISA-I-2` `JALR` 奇地址清位、`x0` 目标不写回；`G-ISA-I-3` 自修改代码 store → `FENCE.I` → 取到新指令（弱序/强序各 1 例）；`G-ISA-I-4` CSR 写后紧随同址读，观察值一致（无乱序穿透）。

### 2.2 RV64M 乘除（§3.1.2，表 3.2，PDF p45 / printed 18）

- 支持程度：13 条。延时（手册 p45 表 3.2，表内 `MULHS` 为 `MULHSU` 笔误，见下条）：`MUL`/`MULW`/`MULH`/`MULHSU`/`MULHU` = 4；`DIV`/`DIVU`/`REM`/`REMU` = 3–20；`DIVW`/`DIVUW`/`REMW`/`REMUW` = 3–12。
- 手册命名差异：表 3.2 写 `MULHS`，附录 A-2 与 RISC-V 标准为 `MULHSU`，按 `MULHSU` 实现（该差异登记于 `../design/iss_matrix_isa.md` §3.3，处置见 `../design/assumptions.md#A-159`）。
- 特权/异常：除零与有符号溢出不产生异常、只返回规定值（RISC-V M 扩展定义；第 3 章未声明，见 U-ISA-7）。
- 实现要点（RTL）：乘用单周期乘法器 + 流水寄存（对外 4 周期）；除用迭代阵列/序列，支持 3 周期下界提前结束；`W` 形式结果按 32 位符号扩展；`MULHSU` 需 128 位中间积的有符号/无符号混合。
- 验收（gate）：`G-ISA-M-1` rv64um 全 pass，含除零、`INT_MIN/-1` 溢出的寄存器值；`G-ISA-M-2` 延迟承诺（性能计数器测 MUL=4、DIV ≥3），只做一致性检查不作功能判据；`G-ISA-M-3` `MULHSU` 四种符号组合的 128 位高位。
- 实现状态（as-built，2026-11-13，M2）：**13 条全部实现**（`misa.M=1`）。译码在 `rtl/core/openpif_core.sv` 的 OP/OP-32 `funct7=0x01` 分支，未实现编码（OP-32 的 funct3=001/010/011）判非法（cause 2）；乘法体 `rtl/core/openpif_exu_mul.sv`（组合 64×64→128，1 级流水内写回），除法/取余体 `rtl/core/openpif_exu_div.sv`（基 16 移位减，每拍 4 商位 + 前导零跳过；64 位 3–17 拍、`*W` 3–9 拍，期间 EX 阻塞、ID/F 冻结）。延迟相对手册「MUL 4 / DIV 3–20 / *W 3–12」：MUL 更短（组合出结果），DIV 落在标称区间内（G-12 已消除此前的固定 65 拍偏差；见 `../design/assumptions.md#A-139`、`../design/mas_exu.md` §2）。证据：`verification/testcases/directed/m2_muldiv`（13 条 × 符号/零/溢出边界 + 随机 32 组）PASS + signature MATCH + lockstep MATCH；`verification/tb/unit/tb_openpif_muldiv.sv` PASS；`verification/tb/unit/run_div_unit.sh`（G-12 除法：旧实现 + 主机 golden + 延时三方逐笔比对，含 1e6 组随机）PASS；修复前同一用例首条 `mul` 触发 cause=2（RTL 判非法）的证据见该用例 README。

### 2.3 RV64A 原子（§3.1.3，表 3.3，PDF p46 / printed 19）

- 支持程度：22 条 —— `LR.W/D`、`SC.W/D` 加 9 类 AMO × 2 宽度。
- 手册特别声明：延时列整表合并为一句「拆分为多条原子指令执行。可能拆分出阻塞执行，指令延时不可预期」→ 允许微架构拆成多条微操作，但**对外原子性**与 RISC-V A 语义不变（架构推论；拆分方式本身未声明，U-ISA-8）。
- 特权/异常：非对齐的 `SC`/AMO 归入存储/原子非对齐异常（跨章：第 5 章异常向量，PDF p73；证据见 `../design/iss_matrix_mem.md` §4 的异常表）。
- 实现要点（RTL）：reservation set 按 (hart, 物理地址) 记录，`SC` 成功条件为地址命中且保留区间内无其它写；AMO 在 L1D miss 时上送 L2/总线完成读改写，旧值写 `rd`；拆分执行时中间状态不得对外可见，异常记在第一条微操作上。
- 验收（gate）：`G-ISA-A-1` `LR`→`SC` 成功、`LR`→他人写→`SC` 失败（`rd`=1）；`G-ISA-A-2` 9 类 AMO × 2 宽度的旧值/新值矩阵；`G-ISA-A-3` 非对齐 AMO/SC 触发异常且无内存副作用；`G-ISA-A-4` 多 hart 竞争同一字，结果等价于某个串行序。

#### 2.3.1 实现状态（as-built，2026-11-13，RV64A 接入）

**22 条全部实现**（`misa.A=1`，常量 `0x8000_0000_00b4_112d` 的 bit0 已置位，
见 `csr.md` §2.1 / A-32）。译码在 `rtl/core/openpif_core.sv` 的 `OPCODE_AMO`（`0x2f`）
分支，编码唯一真源是 `openpif_core_defs_pkg::openpif_amo_decode(funct5, funct3)`
（`funct3`：`010`=`.W`、`011`=`.D`；其余非法 → cause 2、mtval = 原始编码）。
`aq`/`rl`（bit26/25）在单 hart、无并发观察者的 W0 实现里**译码后忽略**
（与 ISS 一致；官方 `ISA_AMO` 用例的 `.aq/.rl/.aqrl` 变体据此通过）。

| 项 | as-built | 说明 |
|---|---|---|
| 执行方式 | **阻塞式读-改-写**（`rtl/core/openpif_lsu_m3.sv`）：L1D 读 → `openpif_amo_apply` 算新值 → L1D 写 → 单行 clean | 手册表 3.3 的「拆分为多条原子指令执行，延时不可预期」允许这种拆分；拆分区间内 MEM 级单 outstanding + 唯一请求者，故对外原子性成立 |
| 旧值写回 | AMO 与 `LR` 的旧值经 load 通路写 `rd`；**`.W` 形式按低 32 位符号扩展** | 与 ISS `execAMO`/`execLR` 的 `sext32` 一致 |
| `SC` 成功条件 | 存在保留，且 SC 要写的字节区间 ⊆ 保留区间（`LR.W`→`SC.D` **必失败**） | Unpriv 2.1 §8.2；ISS 侧同步改为「地址 + 字节数」区间模型（`Core.ReservationSize`） |
| `SC` 失败 | `rd`=1、**零内存访问**（不发 L1D 请求）；无论成败都清空保留 | 失败路径在翻译之后判定，因此与 ISS「失败即不访存」只在「未映射地址上的必败 SC」这一非可观察场景有差异（见下） |
| 保留集 | 本模块内一份寄存器（`rsv_addr_q`/`rsv_len_q`/`rsv_vld_q`），按**物理地址 + 字节数**记录 | L1D 的 `lsu_lrsc_mon_*` 监测器在本波**未启用**（core 侧仍按 0 驱动），避免两份状态不一致；W0 无 snoop/DVM |
| 保留失效事件 | ① 本 hart 任何 store/AMO/SC 的写区间与保留区间相交；② SC 执行（成败都清）；③ 取异常/中断、`mret`/`sret` | ③ 由 core 的 `rsv_clr = trap_req \|\| csr_xret_en` 送入；ISS 同步在 `Trap`/`takeInterrupt`/`execMRET`/`execSRET`/`storeMem` 加同名钩子 |
| 对齐口径 | **不做非对齐拆分**（`MXSTATUS.MM` 不放宽原子）：`LR` 未对齐 → cause 4；`SC`/AMO 未对齐 → cause 6（tval = 地址） | 与 ISS `execLR`（loadMemStrict）/`execSC`、`execAMO`（显式 cause 6）逐条一致；不拆分也就不会破坏 SC 原子性 |
| 异常与精确性 | AMO 读相位异常（页错误/PMP/PMA/L1D 致命 ECC/总线错）→ 不进入写相位、无部分写入、cause 5；**写相位**异常 → cause 7 且 `o_done`/`o_exc` 同拍（`LS_ERR`），`rd` 不写 | `mtval` 沿用既有惯例（翻译/访存异常 = VA，非对齐 = 地址） |
| 周期（as-built，uTLB 命中、cacheable） | load ≈ 5–7 拍、store ≈ 9–11 拍（含单行 clean）、**AMO ≈ 11–13 拍**（TLB 1 + 读段 4 + 写段 4 + clean 2–4）、`LR` ≈ 5–7 拍、`SC` 命中 ≈ 9–11 拍、`SC` 失败 ≈ 2–3 拍 | 与手册「不可预期」不冲突；VCS/Verilator 的周期数见 `m2_amo` 回归日志 |
| 单核语义边界 | 无总线 LOCK、无 snoop/独占状态；多 hart 场景（`G-ISA-A-4`）不在 W0 范围 | 保留集不含跨 hart 失效源；L2/CIU 的 snoop 口在 W0 恒空 |

**证据**：`verification/testcases/directed/m2_amo`（29 组 AMO 定向矩阵 + `.W` 半字槽 + `LR/SC`
10 种成功/失败路径 + 5 条非对齐异常 + 18 组随机；ISS golden + lockstep 1482 条
逐条 MATCH）；`verification/tb/unit/tb_openpif_amo.sv`（P1「AMO 期间访问被阻塞」/P2「SC 失败不写」/
P3「异常时无部分写入」，三条都用变异体证明可判失败，见
`logs/evidence/amo_unit_mutants.md`）。官方 `ISA_AMO` 用例原先在
`0x6d8 amoswap.d` 处以 `mcause=2` 失败（vendor_tb 计划文档 §5 的 RTL-A 行，该文档）；
本波后该编码已被合法译码并执行，`.aq/.rl/.aqrl` 变体按上表忽略 aq/rl，**官方用例
的重跑不在本波验收内**（需 <EDA_NODE> VCS + `--recompile`）。

### 2.4 RV64F 单精度（§3.1.4，表 3.4，PDF p46–48 / printed 19–21）

- 支持程度：30 条 —— 运算 9、符号注入 3、数据传输 2、比较 5、类型转换 8、内存存储 2、分类 1。
- 手册声明的延时：算术/符号注入/`FMIN`/`FMAX` = 3；FMA 类 = 4；`FDIV`/`FSQRT` = 8–14；`FMV.X.W`、`FEQ`/`FLT`/`FLE` = 拆分 1+1；`FCLASS.S` = 1+1；`FCVT.W/WU/L/LU.S` = 拆分 3+1；`FCVT.S.W/WU/L/LU` = 不拆分 3；`FLW`/`FSW` 同整型访存规则。
- 特权/异常：`mstatus.FS` 门控、`fcsr` 的舍入模式与异常标志在第 4 章 §4.4（PDF p61–62，跨章，本文件不取证）；第 3 章只给延时。
- 手册特别声明：`FMV.W.X`「不拆分，3」而 `FMV.X.W`「拆分 1+1」，方向性差异明确；`FCVT.*.S`（FP→整型）拆 3+1 与 `FCVT.S.*`（整型→FP）不拆 3 也不对称。
- 实现要点（RTL）：单精度 FMA 单次舍入；规范 NaN 0x7fc0_0000 与 NaN 装箱（高 32 位全 1）；`rm` 动态舍入；`fflags` 累积 NV/DZ/OF/UF/NX；FP→GPR 结果多 1 周期（对应「1+1」「3+1」，原因属推断），需与整型写回端口仲裁。
- 验收（gate）：`G-ISA-F-1` rv64uf 全 pass；`G-ISA-F-2` 5 个 `fflags` 位逐位置位/清除；`G-ISA-F-3` 静态 `rm` 4 种加 `dyn`（读 `fcsr`）；`G-ISA-F-4` NaN 传播、非规格化数不 flush-to-zero（按标准，U-ISA-7）。

#### 2.4.1 RV64D 双精度（as-built，2026-11-13，X-02=2-01 / A-17b）

- **范围**：OP-FP `fmt=01` 全部 26 条 + `FLD/FSD` + S/H↔D 转换 4 条 = 30 条
  （`rtl/fpu/openpif_fpu_defs_pkg.sv::fpu_decode` 单一编码表；`models/iss/internal/isa/tables_d.go`
  逐条对照 riscv-opcodes）。
- **数据通路**：每类运算各一份 `sig_width=52 / exp_width=11` 的 DW 例化（addsub / mult /
  mac / cmp / flt2i / i2flt / div_seq / sqrt），由译码出的 `fmt` 选择，不与 S/H 时间复用
  （见 `../design/mas_backend.md` §3.2）。
- **装箱口径**：D 是 64 bit 原生值，**不装箱**（`fpu_box_fmt` 对 D 恒等）；`FMV.X.D` 原样搬
  64 位，`FMV.D.X` 写入原值。S/H 与 D 混用时按寄存器**位型**解释（S 指令读 D 值 → 非装箱
  → 规范 qNaN；D 指令读装箱 S 值 → 按 binary64 位型解释），与 RISC-V F 规范 §11.3 一致。
- **转换**：`FCVT.{S,D,H}.{S,D,H}` 六方向共用一份位级实现（宽化精确、窄化按 `rm` 舍入并出
  NV/NX/OF/UF）；`FCVT.{W,WU,L,LU}.D` 与 `FCVT.D.{W,WU,L,LU}` 走 DW `flt2i`/`i2flt`。
  越界转换按 F 规范 §11.6 **饱和**到目标边界值，只置 NV（无效操作优先，不置 NX）。
- **周期**（`clk_core` 域，从 `vld&rdy` 被接收算起）：FALU 3、FMAU 4、FSQRT 8（1 号口迭代计数）、
  FDIV `num_cyc=14`（D 档；S/H 仍为 8）。`FLD/FSD` 同整型访存（弱序 load ≥3）。
- **fflags**：D 与 F/H 共用同一 `fflags` 提交路径（NV/DZ/OF/UF/NX 粘滞，退休点提交）。
- **证据**：`verification/testcases/directed/m2_fp_d` PASS + signature MATCH + lockstep MATCH（ISS golden）；
  `verification/tb/unit/tb_openpif_fpu` T22–T34 逐条断言（含负向自检 `-DOPENPIF_TB_FPU_NEG` 必须失败）；
  RTL lint 脚本（）0/0（含 `-DOPENPIF_USE_DW_REAL -DOPENPIF_FPU_DW_LINT_BBOX` 轨）。
- **不在本波次**：Zfa 的 `FCVTMOD.W.D`；
  RTL 已实现 `FLI.D`/`FMINM.D`/`FMAXM.D`/`FLEQ.D`/`FLTQ.D`，但 ISS 侧无 Zfa 译码，
  golden 不覆盖这些编码（定向用例未使用）。
- **压缩 D 档（已实现，2026-11-13，A-17b）**：`C.FLD/C.FSD/C.FLDSP/C.FSDSP` 已在
  `openpif_rvc_expand` 展开为 `OPCODE_LOAD_FP/STORE_FP`（`funct3=011`），正向覆盖在
  `verification/testcases/directed/m2_fp_d` 第 6 节；原「不在本波次」表述作废（`assumptions.md#A-165`）。

### 2.5 RV64C 压缩（§3.1.5，表 3.5，PDF p48–50 / printed 21–23）

- 支持程度：表 3.5 共 37 条 —— 加减 6、SP 专用 2、逻辑 4、移位 3、数据传输 3、分支跳转 5、立即数偏移存取 12、特殊 2。
- 其中 `C.FLD`/`C.FSD`/`C.FLDSP`/`C.FSDSP` 属 D 扩展；D 本体已实现（§2.4.1），**这 4 条压缩 D 档亦已实现**（`openpif_rvc_expand` 的 Q0 `funct3=001/101`、Q2 `funct3=001/101` 分支，A-17b）→ 表 3.5 的 **37 条全部实现**（原「33 条在范围内 + 4 条判非法」表述作废，`../design/assumptions.md#A-165`）。
- 手册笔误：`C.FSDSP` 描述写「双精度堆栈加载指令」（应为存储），以助记符语义为准（同见 `../design/iss_matrix_isa.md` §3.3）。
- 特权/异常：16 位全零编码为非法指令（RISC-V C 定义；第 3 章未声明，U-ISA-7）；`C.EBREAK` 的异常路径同 `EBREAK`。
- 实现要点（RTL）：取指支持 16/32 位混合，PC 步进 2 字节；压缩译码在译码级展开成等价 32 位微操作、与 32 位共用执行器；`C.JR`（`rs1=0`）与 `C.ADDI4SPN`（立即数为 0）等保留编码须判非法（按 RISC-V C 定义，第 3 章未声明）。**注意 `C.FLD/C.FSD` 的 uimm 排布与 `C.LD/C.SD` 同形、与 `C.LW/C.SW` 不同形**（混抄会把 ≥0x40 的偏移读错地址）。
- 验收（gate）：`G-ISA-C-1` rv64uc 全 pass；`G-ISA-C-2` 37 条逐条正向（含 4 条 D 类压缩，`m2_fp_d` 第 6 节覆盖 `C.FLD/C.FSD/C.FLDSP/C.FSDSP` 的正向语义）；`G-ISA-C-3` 展开等价性：随机 1e5 条 C 指令与手写 32 位等价序列 signature 一致。
- 实现状态（as-built，2026-11-13）：**37 条全部实现**（`misa.C=1`、IALIGN=16），展开表在 `rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_rvc_expand`（与 ISS `isa.ExpandCompressed` 逐编码等价）；4 条 D 类压缩指令按 **A-17b** 展开为 `OPCODE_LOAD_FP/STORE_FP`（原按 A-17 判非法的口径作废）。取指/展开/对齐口径见 `../design/mas_frontend.md` §9.5 与 `../design/assumptions.md#A-135`～`#A-137`。证据：`verification/testcases/directed/m1_rvc`（33 族语义对拍 + 跨 8B/16B 边界 + 11 条**仍保留**编码的 cause/mtval/mepc，其中 D 类只剩 `C.FLDSP rd=0` 一条保留编码）PASS/signature MATCH、`m2_fp_d` 第 6 节压缩 D 正向 PASS、lockstep 比对（本地脚本，）MATCH、65536 条 16 位编码的 RTL↔ISS 穷举对照 0 差异。

### 2.6 RV64V 向量（§3.1.6，PDF p50 / printed 23）

- 支持程度：本章无指令表、无参数表，仅声明按 RVV 1.0 实现；`../design/iss_matrix_isa.md` §3.1 按 14 个指令族登记为 `NEEDS_SPEC`。
- 版本口径：§3.1.6 写 `Version 1.0`，而矩阵按第 8 章 §8.1（PDF p101，跨章）记 `1.0-rc1-20210608` → 冲突见 U-ISA-2。
- 特权/异常：`vtype`/`vl`/`vstart` 的合法组合、非法 SEW/LMUL 的判定、`vstart≠0` 的非法条件均在第 8 章（跨章，本文件不取证）。
- 手册特别声明：第 3 章对 RVV 无任何附加约束（含定点、浮点、掩码各族），只以「V 1.0」泛称覆盖；`VLEN`、`ELEN` 等参数第 3 章不给。
- 实现要点（RTL）：向量寄存器堆按 VLEN 参数化，支持逐元素精确异常（异常元素号写回 `vstart`）；掩码寄存器 `v0`；`vsetvli`/`vsetivli`/`vsetvl` 产生 `vl`/`vtype`；SEW=8/16/32/64 与 LMUL 组合的行宽换算。
- 验收（gate）：`G-ISA-V-1` 定向子集（`vsetvli`/`vle`/`vse`/`vadd`）通过；`G-ISA-V-2` 第 k 元素 faults-only-first 后 `vstart`=k 且重入正确；`G-ISA-V-3` 非法 `vtype` 组合 → illegal 且向量状态不变。
- **实现状态（as-built，2026-11-13，Wave B）**：RVV 整型主体已落地为 `rtl/vector/openpif_vu.sv`
  （VLEN=128、ELEN=64、SEW=8/16/32/64、LMUL 由 `vtype` 解码；单运算流水 VP0，1 元素/拍）。
  **已实现**：`vsetvli/vsetivli/vsetvl`（`vl` 三条规则 + `vill`）、`vle/vse` 的 8/16/32/64 单位步长
  （跨 64B 行/跨 4KB 页拆分、逐元素 fault → `vstart`=k）、`vadd/vsub/vrsub/vand/vor/vxor`、
  `vsll/vsrl/vsra`、`vmul/vmulh/vmulhu/vmulhsu/vdiv(u)/vrem(u)`、`vmacc/vnmsac/vmadd/vnmsub`、
  `vmseq/vmsne/vmslt(u)/vmsle(u)/vmsgt(u)`、`vadc/vsbc/vmadc/vmsbc`、`vmin(u)/vmax(u)`、
  `vsaddu/vssubu/vxsat`、`vaadd(u)/vsmul`（`vxrm` 4 种舍入）、`vmv/vmerge/vid`、
  `vredsum/max(u)/min(u)/and/or/xor`、`vslideup/down/1up/1down`、`vrgather.vv/.vx`。
  **占位（UNKNOWN，报 illegal）**：全部向量浮点（`vf*`/`vfcvt`，待接 `openpif_fpu` 的 D/S 通路；
  HP 树自 2026-12-09 起定型为 **not-implemented = 显式非法**，见 §2.6.3）、
  加宽/窄化族、`vcompress`、segment/strided/indexed（按 BLK-01 归 LSU）。
  接口契约、每类指令拍数、与 `mas_backend.md` §4 的差异：`../design/mas_vector.md`；
  取舍编号 `../design/assumptions.md#A-140`～`#A-143`。
  证据：`verification/tb/unit/run_vu_unit.sh` → `RESULT PASS (71 checks)`（T1–T22 含负向自检）、
  RTL lint 脚本（）0 warning/0 error。
#### 2.6.1 核级接线（as-built，2026-11-13）

- **接线形态**：`rtl/vector/openpif_vu_adapter.sv`（core 侧译码 + 2 拍打包 + 握手 +
  CSR 旁路）+ `openpif_vu`，由 `openpif_core` 在 EX 级以「阻塞式发射」例化（与 FPU 同款）：
  `vu_req_vld & vu_req_rdy` 接收后 EX 原地保持到 `vu_wb_vld`。VR 32×128 在 core 内，
  操作数随 uop 下发（VU 无本地 VR 堆）。
- **译码真源**：`openpif_vu_defs_pkg::vu_decode_insn()`，138 条编码 / 63 个操作码，
  逐条由 ISS 的 `Match/Mask` 表生成（RTL 与 golden 口径一致）。向量编码空间
  = `opcode 0x57` 全部 + `0x07/0x27` 且 `funct3∈{000,101,110,111}`（`flh/flw/fld`
  的 001/010/011 不属向量空间）。
- **CSR 视图**：`vstart(0x008)/vxsat(0x009)/vxrm(0x00A)/vcsr(0x00F)/vl(0xC20)/
  vtype(0xC21)/vlenb(0xC22)`；`vtype` 的 64 bit 读值把 **vill 放 bit63**
  （RVV 1.0 §6.2），`bit10:8` 读 0；`vill=1` 时其余位清零。`mstatus.VS` 在向量
  指令退休拍置 Dirty，但 **`VS=00` 不门控矢量指令**：R3S1 §19.3.3.6 只把
  `VILL=1` 列为「依赖 vtype 的矢量指令」的非法条件，core 不复制 VU 的判据
  （A-202；m5_rvv 的 T9 即按此口径）。
- **`misa.V` 一致性**：`MISA_VALUE` 的 bit21 自此与实现相符；`m5_rvv` 的 signature
  `w2` 直接读 `misa` 的该位做自检。
- **本波修正的编码口径**（原实现与 ratified 1.0 / ISS 不符）：
  1. `vlmul` 改用 ratified 编码（`000=m1`、`001=m2`、`010=m4`、`011=m8`、
     `100=保留`、`101=m1/8`、`110=m1/4`、`111=m1/2`）；原实现是 0.9 的 log2 偏置
     编码（`011=m1`），会让 `e32,m1` 的 VLMAX 差 8 倍。
  2. `vsetvl` 的 vtype 取 **rs2 的值**（原实现误取 rs2 字段）；`vsetivli` 的 zimm
     为 `insn[29:20]`、AVL 为 `insn[19:15]`。
  3. `.vi` 立即数：`vslideup/vslidedown/vrgather` 为 **uimm5 零扩展**，其余符号扩展。
  4. 分数 LMUL 下 `VLMAX==0`（如 `e64,mf4`）按 **vill** 处理（与 ISS 同口径）。
- **`vstart≠0`**：`vle/vse` 接受（load-fault 续算、手册 §8.3 的 vstore 续算，
  地址随元素号前移）；运算类要求 `vstart==0`，否则 illegal(cause 2)。每条向量
  指令完成后 `vstart` 自动清零。
- **向量访存**：8 B 旁路（A-142）直连 LSU 入口（单发射下 VU 执行期间标量 MEM
  已排空）；多路并发配置可用 `openpif_vu_mem_arb` 做 `lsu/spl/vu` 同级 round-robin。
- **验收证据**：`verification/testcases/directed/m5_rvv/`（vsetvl 族 / vle / vse / vadd.vv /
  vadd.vx / vmv / vredsum / `vstart≠0` 续算 / 非法 vtype → cause 2 / `misa.V`），
  golden 由 ISS 生成（Verilator 侧实测 `RESULT m5_rvv PASS 2987` + `signature MATCH`）；
  `verification/tb/unit/run_vu_adapter_unit.sh`（A1–A17，53 checks）。
  接口/时序细节见 `../design/mas_vector.md` §11 与 `../../plan/wiring_req/vu.md`。

#### 2.6.2 HP 树 as-built：RVV P1（配置层，2026-12-02）

`§2.6/§2.6.1` 记的是 **OPENPIF（非 HP）** 的整型向量单元；HP 树 `rtl/vector/` 自 P1 起重新落地，
**不含任何向量数据通路**，只交付「能识别、能正确报错」的配置层：

- **参数定案**：`VLEN=128`、`ELEN=64`、SEW∈{8,16,32,64}、LMUL 全量（含分数 mf2/mf4/mf8）、
  `vlenb=16`、`vstart` 低 7 位 —— 依据 `../design/microarch/rvv.md §1`（第 8 章未抽取处标 `[INFERRED]`）。
- **已实现**：`vsetvli/vsetivli/vsetvl` 的完整架构语义（vtype 解析、§6.3 的 vl 三规则、
  `rs1=x0 ⇒ AVL=VLMAX`、`rd=x0` 不写回但仍更新状态、`vstart` 清零、非法 vtype ⇒ `vill` 不陷入）
  + 7 条向量 CSR（`vstart/vxsat/vxrm/vcsr` RW，`vl/vtype/vlenb` RO）。
  **`misa.V` 在 P1 期间保持 0**（`ENABLE_RVV=0`）：声明 V 却只有 vset 可执行 = 违反 V spec，
  待 P2 数据通路落地后由参数置 1。代码：`rtl/vector/openpif_vec_defs_pkg.sv`、
  `rtl/vector/openpif_vec_ctrl.sv`；译码标记：`decode_pkg::dec_vset_kind/dec_vec_space`
  → `uop_t.is_vset`。
- **未实现（显式非法，cause 2 + `mtval`=原始编码，不静默）**：全部向量运算/访存/浮点/掩码族
  与 XTheadVdot 14 条。放开条件与接线清单见 `../design/microarch/rvv.md 附录 A`
  （`VEC_EXEC_READY` 由 0 置 1 时 vset 族才合法）。
- **证据**：`verification/tb/unit/vector/run.sh`（218 checks）、`verification/tb/unit/decode`（RVV 组，含未实现向量/
  向量访存非法与 flw 归属）、`tb_csr` 935、`utils/rtl_lint.sh` 0 error / 51 warning（无新增）；
  编码由 xPack 15.2 汇编器实测。

#### 2.6.3 HP 树 ISA 缺口定性（2026-12-09：Zawrs / Svinval / OPFVV-OPFVF）

单核功能补全波次把三处 ISA 侧缺口钉成显式状态（`implemented` / `partial` / `not-implemented`），
原则是**不允许「合法但静默不执行」**：没有完整语义的编码一律 cause 2 + `mtval`=原始编码。

| 指令 | 状态 | 实现口径 | 代码锚点 |
|---|---|---|---|
| `wrs.nto` / `wrs.sto`（Zawrs 1.0） | **partial** | 译码合法（`imm12`=0x00D/0x01D，`rd`/`rs1` 是保留位，非 0 ⇒ 非法）；执行按 `FU_SYS` **立即完成、不驻留**。Zawrs §13.1.1「Hart execution *may* be stalled …」「permitted to … complete execution for any reason」⇒ 不等待是合法退化实现；软件本就按「完成后重查」循环。由此：**无挂死**（不需要超时计数器）、`TW`/U 态都不产生非法（只有「未在有界时间内完成」才 trap）、全特权级可用。`sto` 的 short-timeout 语义退化后与 `nto` 同形 | `rtl/decode/openpif_decode_pkg.sv`（SYSTEM f3=000，imm12 0x00D/0x01D） |
| `sinval.vma`（Svinval 1.0） | **implemented** | 与 `SFENCE.VMA` 走**同一** retire 动作：MMU 全量失效握手（入队前等 SQ 排空）+ 前端重取；特权口径逐位一致（U 态恒非法 / `TVM=1` 的 S 态非法，cause 2 + `mtval`=编码）。Svinval 允许把 `sinval.vma` 实现为 `sfence.vma` 的等价物（更强的全量失效是合法超集），故不区分 va/asid 粒度（core_top 侧 `sfence_va/asid` 当前接 0 = 全量） | `rtl/decode/openpif_decode_pkg.sv`（f7=0x0B）；`rtl/core/openpif_retire.sv::sel_sfence_vma`（funct7 ∈ {0x09,0x0B}） |
| `sfence.w.inval` / `sfence.inval.ir`（Svinval 1.0） | **implemented（NOP 形态）** | 只承担次序：前者「先前 store → 后续 `sinval.vma`」，后者「先前 `sinval.vma` → 后续隐式页表读」。本核 `sinval.vma` 的 MMU 握手在入失效队列前等 `sq_bar_ok`（store 对走查可见）且握手完成后才退休 ⇒ 两条的次序要求已被更强实现覆盖，按架构允许的 NOP 执行（仍带 `serializing=1`，不产生任何失效动作）。**编码口径（2026-12-09 修正）**：`sfence.w.inval`=0x1800_0073（funct7=0x0C, rs2=0）、`sfence.inval.ir`=0x1810_0073（funct7=0x0C, **rs2=1**）—— 旧译码按 funct7=0x0C/0x0D 切分，误放行不存在的 0x1A00_0073 并拒绝真正的 `sfence.inval.ir` | `rtl/decode/openpif_decode_pkg.sv`（f7=0x0C，rs2∈{0,1}，rs1=rd=0） |
| OPFVV / OPFVF（全部向量浮点：`vfadd…vfnmsub`、`vmf*`、`vfsqrt`、`vfcvt`、`vfmerge`、`vfmv.v.f`） | **not-implemented** | 译码期整族判非法：`VEC_FP_READY=0`（`rtl/decode/openpif_decode_pkg.sv` 的编译期门）⇒ cause 2 + `mtval`=原始编码，且非法后不携带任何源/目的/向量副作用。原因：`rtl/vector/openpif_vec_fp.sv` 只是 FALU/MUL/FMA 切片，未接 `openpif_fpu` 的完整舍入/异常/`fflags` 通路，实测「合法但不产生结果」（读回 0）——比非法危险。放开前提：`tb_vec_fp*` 对拍全绿 + 本行改 `implemented` 后翻转 `VEC_FP_READY` | `rtl/decode/openpif_decode_pkg.sv::VEC_FP_READY`（0）；编码表 `dec_vf_data` 保留但不参与 legal |

- **证据**：`verification/testcases/directed/zawrs_svinval`（Zawrs 两条正/负向、S 态 Zawrs、
  `sinval.vma` 后**旧映射失效**（改叶子 PTE 后同 VA 读到新页）、`TVM=1` 的 S 态 `sinval.vma` ⇒ cause 2）、
  `verification/testcases/directed/vf_illegal`（4 条代表编码 ⇒ cause 2 / `mtval`=编码 / 无向量副作用，
  且整数向量仍正确）、`verification/tb/unit/vector/tb_decode_vf.sv`（`-DOPENPIF_RVV` 下整族非法）、
  `verification/tb/unit/decode/directed_vectors.txt`（`wrs.nto`/`wrs.sto` 合法 + 3 条保留编码非法）。
- **未覆盖（明确非本波次）**：`wrs` 的真实驻留/唤醒（需要多核或外部 agent 写 reservation set，
  超出单核范围）；`sinval.vma` 的 va/asid 粒度失效（全量失效是合法超集）。

### 2.7 算术运算类（§3.2.1，表 3.6，PDF p50–51 / printed 23–24）

- 支持程度：11 条 —— `ADDSL`；`MULA`/`MULS`/`MULAW`/`MULSW`/`MULAH`/`MULSH`；`SRRI`/`SRRIW`；`MVEQZ`/`MVNEZ`。
- 手册声明的延时：`ADDSL`/`SRRI`/`SRRIW`/`MVEQZ`/`MVNEZ` = 1；`MULA`/`MULS`「非累加数相关性 4、累加数相关性 1」；`MULAW`/`MULSW`/`MULAH`/`MULSH` 只给「累加数相关性 1」。
- 特权/异常：受 §1.3 门控，不满足 → 非法指令（R3S1 §3.2 开篇，PDF p50）。
- 手册特别声明：延时按「累加数相关性」分档，即同一累加寄存器背靠背依赖时 1 周期、否则 4 周期，属对转发/旁路的承诺。
- 实现要点（RTL）：`MULA`/`MULS` 复用 M 乘法器并加累加通路（`rd` 作累加源时旁路）；`MULAH`/`MULSH` 取操作数低 16 位；`ADDSL` = 移位 + 加；`MVEQZ`/`MVNEZ` 在发射级做条件选择；门控检查在译码末级、命中前不得读 GPR 或写任何状态。
- 验收（gate）：`G-ISA-XA-1` 11 条各 1 定向用例；`G-ISA-XA-2` 累加相关/非相关的周期差（性能计数器）；`G-ISA-XA-3` 门控关闭时 11 条全 illegal 且不产生副作用。

- **乘累加 6 条（XTheadMac）的编码与语义（编码已冻结）**：编码取证 = 厂商 A 公开扩展规范
  第 12 章（XTheadMac，PDF 位图）**与** binutils `include/opcode/riscv-opc.h` 的
  `MATCH_TH_MULA/MULS/MULAW/MULSW/MULAH/MULSH`（掩码 `0xfe00_707f`）逐位一致，
  两处来源互相印证，不再是 NEEDS_SPEC。布局：`custom-0`（`0x0b`）、`funct3=001`、
  `bits31:25` 选操作、`rs2=bits24:20`、`rs1=bits19:15`、`rd=bits11:7`。

  | 指令 | 编码（bits31:25） | 语义（规范 Operation） |
  |---|---|---|
  | `th.mula  rd, rs1, rs2` | `0010000`（`0x2000_100b`） | `rd = rd + (rs1 × rs2)[63:0]` |
  | `th.muls  rd, rs1, rs2` | `0010001`（`0x2200_100b`） | `rd = rd - (rs1 × rs2)[63:0]` |
  | `th.mulaw rd, rs1, rs2` | `0010010`（`0x2400_100b`） | `M = sext.w(rs1) × sext.w(rs2)`；`rd = sext.w(rd ± M)` |
  | `th.mulsw rd, rs1, rs2` | `0010011`（`0x2600_100b`） | 同上（减） |
  | `th.mulah rd, rs1, rs2` | `0010100`（`0x2800_100b`） | `M = sext.h(rs1[15:0]) × sext.h(rs2[15:0])`；`rd = sext.w(rd ± M)` |
  | `th.mulsh rd, rs1, rs2` | `0010101`（`0x2a00_100b`） | 同上（减） |

  语义要点：**`rd` 同时是累积源**（与普通 R-type 不同，需第三个读口 + 相应冒险判定）；
  字/半字口径的截断点是「先算 `rd ± M` 的低 32 位，再 `sext.w`」——半字口径的操作数
  MUST 先符号扩展到 32 位再相乘（直接对 16 位无符号数相乘会在 `0xFFFF × 2` 这类
  输入上给出不同的低 32 位）。特权：对所有特权级开放（R3S1 §18.4 的「执行权限」栏
  对 XTheadMac 无 M/S 限制），但仍受 `MXSTATUS.CUSTISAEE` 门控（§1.3）。
  `spec/design/iss_matrix_isa.md` 表 3.6 里 `MULS`/`MULAH`/`MULSH` 标 NEEDS_SPEC 的
  状态按本表更新为 READY（编码由上述两处证据冻结）。

  as-built（2026-11-13）：RTL `openpif_xt` 组合执行体（`prod_d/prod_w/prod_h` 三套口径，
  1 拍出结果）、译码在 `openpif_xt_decode`、`rd` 槽位经 `d_rd_data` 读取并在 EX 级锁存
  （`ex_xt_rd_q`）；ISS 执行器 `xtMac`（`models/iss/internal/cpu/exec_cust_ext.go`）。
  验证：`verification/testcases/directed/m3_xt_arith`（6 条语义 + 门控关闭 sweep + U 态可执行 +
  「rd 是累积源」连乘）、`verification/tb/unit/tb_openpif_xt.sv` 的 T10（含独立参考模型交叉核对与
  负向自检）、ISS `TestXTheadMac`。手册给的是「累加数相关性 1 周期 / 否则 4 周期」，
  本核为 1 拍组合实现（比手册更快，属允许的实现选择）。

- **XTheadBa：`th.addsl`（2026-11-13 as-built；coremark 的唯一红点）**：编码取证 =
  `thead_xthead_v2_1_0.pdf` §5.1.1 的位图 + 厂商 A objdump 双向核对
  （`addsl t5,t1,t5,2` = `0x05e3_1f0b`，正是 coremark 的失败现场）。

  | 指令 | 编码 / 掩码 | 语义（§5.1.1 Operation） |
  |---|---|---|
  | `th.addsl rd, rs1, rs2, imm2` | match `0x0000_100b` / mask **`0xf800_707f`**（custom-0、funct3=001、bits31:27=`00000`、**imm2 = bits26:25**） | `reg[rd] := reg[rs1] + (reg[rs2] << imm2)` |

  要点：① `imm2` 在 `bits26:25`，**必须落在掩码之外** —— 若沿用「mask `0xfe00_707f` +
  match `0x0400_100b`」就把 `imm2` 固定成 2，只能命中 `addsl …,2` 一种形态（`imm2=0/1/3`
  会全部漏成非法指令）；② 无进位/溢出标志、不触发任何异常、全特权级可执行，
  `rd == rs1` / `rd == rs2` 合法（先取源再写回）；③ 64 位算术自然回绕。
  as-built：RTL `openpif_xt` 的 `XT_ADDSL` 分支（imm2 由 `{i_imm1[0], i_imm2[5]}` 取，
  因为端口把 `insn[31:26]`/`insn[25:20]` 分开送进来）+ `openpif_xt_decode` 的掩码项；
  ISS `execThAddsl`。门控 `CUSTISAEE`；周期 1 拍。
  验证：`m3_xt_arith` 的 5c 段（`imm2`∈{0,1,3}、正负操作数、`rd==rs1`、`rd==rs1==rs2`、
  回绕、以及 **coremark 的原始字 `0x05e31f0b`**；signature 位 20–26）PASS + signature MATCH。
- **XTheadArith 仍缺 2 条（清单）**：`th.srri rd, rs1, imm6`（循环右移；
  match `0x1000_100b` / mask `0xfc00_707f`，imm6 = bits25:20）与
  `th.srriw rd, rs1, imm5`（32 位循环右移；match `0x1400_100b` / mask `0xfe00_707f`，
  imm5 = bits24:20）—— 二者在本仓的 directed 用例与厂商 `ISA_THEAD`/`coremark` 里
  **均未出现**，故未实现；`thead_xthead_v2_1_0.pdf` §6.1.1/§6.1.2 的 Operation 只写
  `(data >> imm5) | (data << (32 - imm5))`，**未给 `sext.w` 截断**（`srriw` 的高 32 位
  语义需与规范 owner 冻结后再落，属 U-ISA 级待决项）。
- **XTheadCondMov 2 条（`th.mveqz` / `th.mvnez`，2026-11-13 as-built）**：编码取证 =
  厂商 A-900-gcc V2.8.1 / binutils 2.35 的 `as` + `objdump` 双向核对
  （`mveqz x7,x6,x3` = `0x4033_138b`、`mvnez` = `0x4233_138b`），与 `thead_xthead_v2_1_0.pdf`
  §8.1.1/§8.1.2 的编码位图逐位一致。

  | 指令 | 编码 / 掩码 | 语义（规范 Operation 原文） |
  |---|---|---|
  | `th.mveqz rd, rs1, rs2` | `0x4000_100b` / `0xfe00_707f`（custom-0、funct3=001、bits31:25=`0100000`） | `if (reg[rs2] == 0) reg[rd] := reg[rs1]`；**否则 rd 不变** |
  | `th.mvnez rd, rs1, rs2` | `0x4200_100b` / `0xfe00_707f`（bits31:25=`0100001`） | `if (reg[rs2] != 0) reg[rd] := reg[rs1]`；**否则 rd 不变** |

  要点：条件不成立时 **rd 保持不变**（规范原文 "the value of rd does not change"），
  **不是写 0** —— 厂商标定用例 `C906_THEAD_ISA_EXTENSION.s` 的 `mveqz x7,x8,x4`（x4 非零）
  之后断言 `x7` 仍是旧值，写 0 会失败。as-built 实现为「rd 无条件写回 `cond ? rs1 : rd`」
  （架构等价，且 RTL/ISS 的 retire trace 口径一致）：`openpif_xt` 的两个 case +
  `d_xt_uses_rd`（rd 同时是兜底源）；ISS `xtCondMov`。特权：全特权级可执行；门控：
  `MXSTATUS.CUSTISAEE`（§1.3）；周期：1 拍。验证：`m3_xt_arith` 的 5b 段
  （4 种「成立/不成立」× 2 条 + `rd==rs2` 形态，signature 位 14–19）。

### 2.8 位操作类（§3.2.2，表 3.7，PDF p51 / printed 24）

- 支持程度：8 条 —— `TST`/`TSTNBZ`/`REV`/`REVW`/`FF0`/`FF1`/`EXT`/`EXTU`，全部 1 周期。
- 特权/异常：受 §1.3 门控。
- 手册特别声明：`EXT`/`EXTU` 为「寄存器连续位提取（符号/零扩展）」，位宽与起始位来自指令字段，第 3 章不给编码（附录 B-2 术语页 PDF p287–291，页码取自 `../design/iss_matrix_isa.md`；编码状态见该文件 §3.1）。
- 实现要点（RTL）：`FF1`/`FF0` 用 64 位优先编码器（末位 0 / 末位 1 计数），无匹配时的返回值待附录 B-2 术语取证后冻结（U-ISA-14）；`REV`/`REVW` 字节倒序（`REVW` 只对低 32 位并符号扩展）；`TSTNBZ` 输出「存在 0 字节」标志；`EXT` 生成 mask 后取符号位。
- 验收（gate）：`G-ISA-XB-1` 8 条各 1 定向 + 边界（操作数 = 0 / 全 1 / 单 bit，期望值待 U-ISA-14 冻结）；`G-ISA-XB-2` 门 控关闭 illegal。

- **XTheadBb 的循环右移 2 条（`th.srri` / `th.srriw`，2026-11-13 as-built）**：

  | 指令 | 编码 / 掩码 | 语义（as-built） |
  |---|---|---|
  | `th.srri rd, rs1, imm6` | match `0x1000_100b` / mask `0xfc00_707f`（bits31:26=`000100`、imm6 = bits25:20） | `rd = (rs1 >> imm6) \| (rs1 << (64-imm6))`（RV64 循环右移；imm6=0 → 原值） |
  | `th.srriw rd, rs1, imm5` | match `0x1400_100b` / mask `0xfe00_707f`（bits31:26=`000101`、bit25=0、imm5 = bits24:20） | `rd = sext.w(ror32(rs1[31:0], imm5))`（**高 32 位语义 UNKNOWN，见下**） |

  取证：厂商 A `as`+`objdump` 双向（`srri x7,x6,13` = `0x10d3138b`、`srriw` = `0x14d3138b`），
  且与扩展空间的位域布局一致（`bits31:26=000100` / `000101`）。**U-ISA-15（`srriw` 的高 32 位）**：§6.1.2 的 Operation 写
  `data := zext.w(rs1); reg[rd] := (data >> imm5) | (data << (32 - imm5))`，按字面在 64 位
  寄存器上求值会污染高 32 位（imm5=0 时 `data<<32`），规范未给 `sext.w`；本核取
  「32 位循环右移后 **sext.w**」（与其它 `*W` 运算口径一致）。厂商 A gcc 生成后总用
  `extu rd,rd,31,0` 掩回 32 位（实测 `-O2` 的 `unsigned f(unsigned)`)
  ⇒ 该选择对编译器生成代码**不可观测**；若将来厂商用例给出反例，改动点只有 `openpif_xt`
  的 `XT_SRRIW` 一行与 ISS `xtSrri(word=true)` 一处。
  验证：`m3_xt_arith` 的 5d 段（srri imm6∈{0,13,63}；srriw imm5∈{0,1,13} 含负数 sext，
  signature 位 27–33）PASS + MATCH。
- **编码与语义（as-built，2026-11-13；编码已冻结）**：编码取证 = 厂商 A-900-gcc
  V2.8.1 / binutils 2.35 的 `as` + `objdump` 双向核对（`ext x14,x12,5,3` → 0x1436_270b、
  `extu` → 0x1436_370b、`ff0` → 0x8403_138b、`ff1` → 0x8603_138b、`rev` → 0x8203_138b、
  `revw` → 0x9003_138b、`tstnbz` → 0x8003_138b、`tst x7,x6,13` → 0x88d3_138b），
  与 binutils `MATCH_TH_*`/`MASK_TH_*` 一致。全部 `opcode = custom-0 (0x0b)`。

  | 指令 | 掩码（RTL 同 ISS） | 语义（as-built） |
  |---|---|---|
  | `th.ext  rd,rs1,imm1,imm2` | `0x0000_707f == 0x0000_200b` | `rd = sext(rs1[imm1:imm2])`；`imm1<imm2`（空位段）→ 0 |
  | `th.extu rd,rs1,imm1,imm2` | `0x0000_707f == 0x0000_300b` | `rd = zext(rs1[imm1:imm2])`；`imm1<imm2` → 0 |
  | `th.ff0  rd,rs1` | `0xfff0_707f == 0x8400_100b` | 从 bit63 起连续 1 的个数（全 1 → 64） |
  | `th.ff1  rd,rs1` | `0xfff0_707f == 0x8600_100b` | 从 bit63 起连续 0 的个数（全 0 → 64） |
  | `th.rev  rd,rs1` | `0xfff0_707f == 0x8200_100b` | 64 bit 字节序反转 |
  | `th.revw rd,rs1` | `0xfff0_707f == 0x9000_100b` | `rs1[31:0]` 字节反转后**符号扩展**到 64（isa.md §1.3 口径） |
  | `th.tst  rd,rs1,imm6` | `0xfc00_707f == 0x8800_100b` | `rd = (rs1 >> imm6) & 1`，`imm6 = insn[25:20]`（0..63） |
  | `th.tstnbz rd,rs1` | `0xfff0_707f == 0x8000_100b` | 逐字节：源字节为 0 → 结果对应字节 `0xff`，否则 `0x00` |

  位段字段：`imm1 = insn[31:26]`（高位号）、`imm2 = insn[25:20]`（低位号）。
  特权/门控：受 `MXSTATUS.CUSTISAEE` 门控（§1.3），M/S/U 全开；周期：8 条都是
  `openpif_xt` 组合逻辑 1 拍出结果。as-built 实现：RTL `openpif_xt_decode`（唯一编码表）
  + `rtl/core/openpif_xt.sv`；ISS `exec_cust_ext.go` 的 `execTh*`。
  验证：`verification/testcases/directed/m3_xt`（8 条功能 + 门控关闭 26 条 sweep）、
  `verification/tb/unit/tb_openpif_xt.sv`、ISS `TestXTheadBits`。U-ISA-14 的「无匹配返回值」
  （`ff0` 全 1 / `ff1` 全 0 的 64、`ext` 空位段的 0）已在实现中冻结。

### 2.9 内存访问类（§3.2.3，表 3.8，PDF p52–53 / printed 25–26）

- 支持程度：56 条，四族 —— 位移寻址（`LRB..LRWU`、`LURB..LURWU`、`SRB/SRW/SRD`、`SURB..SURD`、`FLRD/FLRW/FLURD/FLURW`、`FSRD/FSRW/FSURD/FSURW`）、基地址自增（`LxIA/LxIB` 14 条、`SxIA/SxIB` 8 条）、双寄存器（`LDD`/`LWD`/`LWUD`、`SDD`/`SWD`）。
- 手册声明的延时：load 弱序 ≥3、store 弱序 1、强序不定周期（与表 3.1 访存同栏）；`LxIA`/`SxIA`/`LDD`/`SDD` 明确「拆分为 load/store 指令和 alu 指令」或「拆分为两条 load/store」。
- 手册特别声明：表 3.8 表头写「存储指令」但含加载指令（笔误）；`LxIA/LxIB` 的「基地址自增」即 segment 式连续访存，第 3 章**未给**自增步长、基址回写时机、跨页与非对齐边界语义（U-ISA-3、U-ISA-9）；表 3.8 无 `SRH` 但有 `SURH`（U-ISA-11）。
- 特权/异常：非对齐与跨页在第 6/7 章（跨章，本文件不取证）；`IA` 形式「拆分执行」时 load 故障是否回写基址需先冻结（本地草稿 `ISA-P-3`）。
- 实现要点（RTL）：`IA/IB` 译成 load/store + ALU 两条微操作，基址回写必须晚于访存成功；双寄存器形式需 (rd, rd+1)、(rs2, rs2+1) 两路读/写端口；「低 32 位移位」族（`LUR*`/`SUR*`/`FLUR*`/`FSUR*`）的地址截断与移位宽度第 3 章未定义（U-ISA-13），实现前须冻结；门控同 §1.3。
- 验收（gate）：`G-ISA-XM-1` 四族各 1 定向 + 56 条全执行一遍；`G-ISA-XM-2` `IA` 自增后的基址寄存器值；`G-ISA-XM-3` load 异常时基址不变（`ISA-P-3` 冻结后启用）；`G-ISA-XM-4` 门控关闭 illegal。
- 双寄存器族（XTheadMemPair）的编码与语义（thead-extension-spec 第 10 章 = R3S1 §18.3.13/§18.3.34/§18.3.37/§18.3.42/§18.3.57）：

  | 指令 | bits31:27 | funct3 | 地址 | 语义 |
  |---|---|---|---|---|
  | `th.ldd  rd1, rd2, (rs1), imm2, 4` | `11111` | `100` | `rs1 + (imm2<<4)` | `rd1 ← mem[a+7:a]`，`rd2 ← mem[a+15:a+8]` |
  | `th.lwd  rd1, rd2, (rs1), imm2, 3` | `11100` | `100` | `rs1 + (imm2<<3)` | 两个有符号 32 bit → 符号扩展 |
  | `th.lwud rd1, rd2, (rs1), imm2, 3` | `11110` | `100` | `rs1 + (imm2<<3)` | 两个 32 bit → 零扩展 |
  | `th.sdd  rd1, rd2, (rs1), imm2, 4` | `11111` | `101` | `rs1 + (imm2<<4)` | 写两个 64 bit（`rd1` 在低地址） |
  | `th.swd  rd1, rd2, (rs1), imm2, 3` | `11100` | `101` | `rs1 + (imm2<<3)` | 写两个低 32 bit |

  `imm2`（bits26:25）是**位移量**（不是 MemIdx 的移位次数），位移量取「一对的总字节数」的 log2：
  64 位对 `<<4`、字对 `<<3`；`rd2` 在 bits24:20、`rd1` 在 bits11:7。`th.swud` **不存在**
  （第 10 章与表 3.8 都只有 `SDD`/`SWD`；store 无符号性），本仓不分配该编码。
  语义要点：两笔访问**不要求原子**（表 3.8 明确「拆分为两条 load/store」）；`rd1`/`rd2`/`rs1`
  互不相等是规范约束（违反 = UNPREDICTABLE，本仓不判非法）；异常按「两条对应 load/store」
  记在出错那一笔上（`mtval` = 该笔 VA）。
  **`rd2 = x0` 是合法形态**（不属 PREDICTABLE 禁区）：规范 Operation 是
  `rd1 := mem[addr]`（低半）**然后** `rd2 := mem[addr+size]`（高半），写 x0 只是丢弃高半 ——
  因此 `th.ldd x5, x0, (a0), 0, 4` 之后 **`x5` MUST 是低 8 B**（`lwd/lwud` 同：低 4 B
  符号/零扩展）。as-built（2026-11-13 修复）：RTL 的 WB 主目的必须取 `mem_ret_data`
  （按 rd2 选择低/高相位），不能用「当前 beat」的 `mem_load_data` —— 后者在 `rd2=x0`
  时会把**高**半写进 `rd1`（m3_xt_pair 的位 30/31/32 即该回归的守卫，回退修复即 signature
  MISMATCH）。ISS `xtMemPairLoad` 的 `SetReg(rd1)`→`SetReg(rd2)` 顺序天然正确。
- 位移寻址族的 **UR 形式**（索引 `zero_extend(rs2)`）编码与语义（thead-extension-spec
  §9.1.34/§9.1.35/§9.1.41~§9.1.44；2026-11-13 第三波 as-built）：

  | 指令 | 编码（掩码 `0xf800_707f`） | funct3 | 地址 / 语义 |
  |---|---|---|---|
  | `th.lurb / lurh / lurw / lurd` | `0x1000_400b / 0x3000_400b / 0x5000_400b / 0x7000_400b` | `100` | `addr = rs1 + (zero_extend(rs2) << imm2)`；按宽度符号扩展 |
  | `th.lurbu / lurhu / lurwu` | `0x9000_400b / 0xb000_400b / 0xd000_400b` | `100` | 同上，零扩展 |
  | `th.surb / surh / surw / surd` | `0x1000_500b / 0x3000_500b / 0x5000_500b / 0x7000_500b` | `101` | 同上，被存值在 `rd` 槽位 |

  **与 `LR*`/`SR*` 的唯一差别**：索引操作数只取 `rs2[31:0]`（`zext.w`）——
  规范原文「equivalent to a `zext.w rs2, rs2` followed by a `th.lrb`」。选择子 =
  `LR*`/`SR*` 的 bits31:27 + 2（即 bit28=1），其余位域完全一致；`imm2` 仍是
  bits26:25 的移位次数。取证：`ISA_IMAC` 二进制里的 `.insn 0x1252540b`
  （= `surb x8,x4,x5,1`）与规范 PDF 位图逐位一致。
  RTL：`openpif_xt_decode` 的同一张表 + `openpif_xt_idx_zext()`，地址在 EX 级按
  `{32'b0, rs2[31:0]} << imm2` 计算；ISS：`xtIndexedLoad/Store` 的 `zidx` 参数。
  验证：`verification/testcases/directed/m3_xt_memidx`（33 个检查：11 条 × imm2∈{0,1,3}，
  索引高 32 位全 1 以区分 zext/sext）+ ISS `TestXTheadIndexedUR`（含非 UR 对照）。
- **IA/IB 形式 22 条（base-update，2026-11-13 as-built；ISA_THEAD 用例缺口）**：
  规格 = `thead_xthead_v2_1_0.pdf` 第 9 章 §9.1.1～§9.1.22（= R3S1 附录 B 同名条目），
  编码 = 厂商 A binutils 2.35 汇编 + objdump 双向核对（如 `lbia t2,(tp),8,1` = `0x1a82_438b`、
  `sdia t0,(tp),-8,2` = `0x7d82_528b`）。

  位域：`bits31:27` 选择子、`bits26:25` = `imm2`（移位量）、
  **`bits24:20` = `imm5`（5 bit **有符号**立即数，-16..15）**、`bits19:15` = `rs1`、
  `funct3` = `100`(load)/`101`(store)、`bits11:7` = `rd`。
  选择子 = 同宽度 `LR*`/`SR*` 的选择子 **+1（IB）/ +3（IA）**（即 1..27 的全部奇数；
  `+2` 是 UR 族）。本族**没有** UR 变体 —— 索引是立即数 `imm5`，与 `rs2` 无关（社区
  常见的「IB 用 rs2 且零扩展」说法与本规范不符，勿沿用）。

  | 形式 | 语义（规范 Operation） | 门控 | 周期 |
  |---|---|---|---|
  | `IA`（increment after，`…ia`） | `rd := ext(mem[rs1])`；**之后** `rs1 := rs1 + (sext(imm5) << imm2)`（store 为 `mem[rs1] := rd` 后更新） | `CUSTISAEE=1` | load 同 `LB/LH/LW/LD`（≈5–7 拍）、store 同 `SB..SD`（≈9–11 拍） |
  | `IB`（increment before，`…ib`） | 先 `rs1 := rs1 + (sext(imm5) << imm2)`，再访问**新** `rs1` | 同上 | 同上 |

  覆盖：14 条 load（`lb/lh/lw/ld/lbu/lhu/lwu` × ia/ib）+ 8 条 store（`sb/sh/sw/sd` × ia/ib）。
  RTL as-built：`openpif_xt_decode` 的 22 条掩码项 + `openpif_xt_idx_upd()`/`openpif_xt_idx_is_ia()`；
  ALU 直接算 `rs1 + (sext5(imm5) << imm2)`（= IB 的访问地址 = IA 的回写值），IA 的**访问
  地址**取旧 `rs1`（`ex_mem_addr` 选择）；回写走 WB 的第二目的（与 MemPair 的 `wb2` 同一条
  双写口，`mem_xt_idx_upd_q`/`mem_xt_upd_val_q`），并且**紧跟其后的消费者按第二个 GPR
  生产者入冒险判定**。ISS：`xtIdxLoad`/`xtIdxStore`（按规范语句顺序 SetReg，使 retire
  trace 的 `rd/wdata` 与 RTL 一致：IA→主目的 rs1、IB load→主目的 rd）。
  `rd == rs1` 是规范禁止的编码（UNPREDICTABLE），本核不判非法、按「只写主目的」退化。
  验证：`verification/testcases/directed/m3_xt_memidx` 的 IA/IB 段（22 条 × 1 组 + `imm2`∈{1,2,3} 与
  `imm5=-8` 的增量边界，共 26 个检查；含「基址回写值」与「访问地址」两组独立断言，
  signature w4=26）PASS + signature MATCH。
- **浮点索引访存（FMemIdx）8 条（2026-11-13 as-built；ISA_THEAD 最后一族）**：
  `th.flrw/flrd/flurw/flurd`（load → FPR）与 `th.fsrw/fsrd/fsurw/fsurd`（store ← FPR）。
  位域与整数 `LR*`/`UR` 同构：`bits31:27` 选择子（rw=8 / urw=10 / rd=12 / urd=14）、
  `bits26:25 = imm2`、`bits24:20 = rs2`（索引）、`bits19:15 = rs1`（基址）、
  `funct3 = 110`(load)/`111`(store)、**`bits11:7 = rd` = FPR 号**（store 时是被存数据源 ——
  与 `fsw` 的「数据在 rs2 槽位」不同）。地址 `= rs1 + (idx << imm2)`，UR 族
  `idx = zero_extend(rs2)`。编码取证：`ISA_THEAD` 反汇编 `flrw = 0x4001_e78b` /
  `flurw = 0x5041_e78b` / `flrd = 0x6001_e78b` / `flurd = 0x7041_e78b`（掩码 `0xf800_707f`）。
  语义：`flrw` 结果按 FP32 装箱、`flrd` 原生 64 bit；store 侧不检查 NaN-boxing（同 `fsw`）；
  `mstatus.FS=Off` → 非法指令；受 `CUSTISAEE` 门控。RTL：`openpif_xt_decode` 8 条 +
  core 的**第三路 FPR 读口**（`d_fpr_rd_data = fpr_q[d_rd]` + WB 旁路）；ISS：
  `xtFpIdxLoad/xtFpIdxStore`。两个接线要点（索引走 GPR rs2 通路、浮点数据只在
  `ex_st_data_q` 选择；`openpif_xt_idx_zext` 必须包含 4 条 UR 变体）详见
  FMemIdx 计划文档（）§4。验证：`m3_xt_memidx` 的 FMemIdx 段 8 个检查
  （signature w5 = 34 = IA/IB 26 + FMemIdx 8）PASS + signature MATCH。
- 实现状态（as-built，2026-11-13）：RV64I 63 条 + 索引寻址 22 条
  （`lrb..lrwu`/`srb..srd` 11 条 + `lurb..lurwu`/`surb..surd` 11 条，后 11 条为 UR 形式）已实现；
  **双寄存器 5 条（`ldd/lwd/lwud/sdd/swd`）的 ISS 执行器与定向用例已落地**
  （`models/iss/internal/cpu/exec_cust_ext.go` 的 `xtMemPair*`、`verification/testcases/directed/m3_xt_pair`），
  **RTL 侧译码/发射/双写口/MEM 两次访问 FSM 待接线**（补丁 + 逐处说明见
  `设计计划文档（）`，该补丁已在独立 worktree 上验证：`m3_xt_pair` PASS/signature
  MATCH、`m3_cmo` PASS/MATCH、RTL lint 0/0，见其 §5b）。`IA/IB` 形式与其余宽度
  变体仍未实现（U-ISA-3/9/13）。

### 2.10 Cache 指令（§3.2.4，表 3.9，PDF p54 / printed 27）

- 支持程度：18 条 —— DCACHE 14（`CALL`/`CIALL`/`CIPA`/`CISW`/`CIVA`/`CPA`/`CPAL1`/`CSW`/`CVA`/`CVAL1`/`IPA`/`ISW`/`IVA`/`IALL`）+ ICACHE 4（`IALL`/`IALLS`/`IPA`/`IVA`）；延时列「阻塞执行 / 不定周期」。
- 作用域：`CIPA`/`CIVA`/`CPA`/`CVA`/`IPA`/`IVA` 标注「作用域包含 L2CACHE」；`CPAL1`/`CVAL1` 仅 L1D；`ICACHE.IALLS` 为「广播无效」。
- 特权/异常：双选门控（§1.3）；物理地址类与虚拟地址类的操作数来源、特权级、与 `TVM` 的交互第 3 章未给（U-ISA-5、本地草稿 `ISA-P-5`）。
- 手册特别声明：表 3.9 表头「执行延时（LMUL=1）」中的 LMUL 属向量概念，与 Cache 指令无关 → 判为笔误（U-ISA-12）；`CALL` 与 `CIALL` 的差别在描述层只是「是否顺带 invalidate」。
- 逐条语义（附录 B-4，§18.4.1–§18.4.18，PDF p317–p326 / printed 290–299，本文件只记手册确有的条目）：
  - **按 set/way 的三条**（`DCACHE.CSW`/`ISW`/`CISW`）的 `rs1` 位域：`rs1[31]` 为 way 编码、`rs1[w:6]` 为 set 编码，D-Cache 32K 时 `w=13`、64K 时 `w=14`（§18.4.4/§18.4.11/§18.4.18）。
  - **执行权限**：全部 18 条为 M/S 态；其中 `DCACHE.CIVA`/`DCACHE.CVA`/`DCACHE.CVAL1` 与 `ICACHE.IVA` 在 `MXSTATUS.UCME=1` 时 U 态可执行，`UCME=0` 时 U 态非法（§18.4.5/§18.4.8/§18.4.9/§18.4.17）；其余 14 条 U 态一律非法。
  - **异常**：物理地址类只报非法指令异常；虚拟地址类（`*IVA`/`*CVA`/`*CVAL1`）另可报加载指令页面错误异常（§18.4.5 等）。
  - **作用域补充**：`DCACHE.CALL` 明确「仅操作当前核」（§18.4.1）；`ICACHE.IALLS` 广播到其他核（§18.4.15）。
  - 编码：附录 B-4 的「指令格式」在转写中为位图（OCR 不可靠，与 U-ISA-1 同类），本仓的 Match/Mask 取 厂商 A 公开规范与 binutils `MATCH_TH_*` 冻结（见 `../design/iss_matrix_isa.md` §3.1）。
  - **手册未收录的 L2 整表 CMO**：附录 B-4 止于 `DCACHE.CSW`/`ICACHE.IPA`，**没有** `th.l2cache.call/iall/ciall`；其编码按扩展空间同布局推定（`11'b0_10101/10110/10111_00000`，即 `{inst[25]=有 rs1, inst[24:20]=操作号, inst[19:15]=rs1}`，与本表其余条目同布局）；手册无依据 ⇒ 相对手册标记 UNKNOWN，取值以本仓冻结编码 + A-125 directed 用例为准。M3 已实现这三条（A-125），未定义细节按 A-125 记为「复用 flush-all 引擎」。
- 实现要点（RTL）：clean 类必须把脏行写到 L2/内存后才允许退休；invalidate 与在途访存/snoop 互锁；`ISW`/`CSW` 需 set/way 遍历状态机（遍历期间阻塞新访存或允许但按序）；`IALLS` 需跨 hart 广播通道；虚拟地址类先做地址翻译。**作用域含 L2 的 6 条**（`CIPA`/`CIVA`/`CPA`/`CVA`/`IPA`/`IVA`）与 `l2cache.*` 还要把 CMO 送到 L2（`type=3` + `wstrb[1:0]` 子操作，A-102/A-126），序列化点同 `FENCE.I`：冻结前端 → 等在飞访存排空 → 先做 L1D 侧 clean/invalidate → 再发 L2 CMO → 等完成才允许退休。
- 验收（gate）：`G-ISA-XC-1` clean 后数据在 L2/内存可见（旁路一致）；`G-ISA-XC-2` set/way 遍历覆盖全部 set/way（覆盖率断言）；`G-ISA-XC-3` `IALLS` 广播到 1/2/4 hart；`G-ISA-XC-4` 两种使能组合各 1 例，全关时 illegal。
- 整表 D-cache 维护两条（L1 本地，作用域**不含** L2）的编码与语义（thead-extension-spec §3.1.1/§3.1.2 = R3S1 §18.4.1/§18.4.2）：

  | 指令 | 编码（rd=rs1=0） | 语义 | 特权 | 异常 |
  |---|---|---|---|---|
  | `th.dcache.call` | `0x0010_000b`（bits24:20=`00001`） | clean 全表（脏行写回下一级，**保留行有效**） | M/S | 无（U 态 → 非法指令） |
  | `th.dcache.ciall` | `0x0030_000b`（bits24:20=`00011`） | clean + invalidate 全表 | M/S | 无（U 态 → 非法指令） |

  两者作用域只有本级 D-cache（表 3.9 的作用域列无 `L2CACHE` 标注），因此**不向 L2 发 CMO**，
  与 `cpa/ipa/cipa`（作用域含 L2CACHE、走 `type=3`）区分开。
  同一编码族的第三条 `th.dcache.iall`（`0x0020_000b`，bits24:20=`00010`，invalidate all）
  已于 2026-11-13 补齐（见下方「补齐的三条」）。

  措辞差异：R3S1 §18.4.1 写「clear 所有 L1 dcache 表项，将所有 dirty 表项写回下一级存储」，
  而 thead-extension-spec §3.1.1 的 synopsis 是「Clean all D-cache」（脏行写回、行仍有效）。
  本仓按**公开规范**实现（clean 保留有效）；由于本核 L1D 是写穿等价（每笔 store 后补单行 clean），
  两种解释的架构可见效果相同，差异只在性能（是否丢有效行）。
- **补齐的三条（2026-11-13 as-built）**：`th.dcache.cva` / `th.dcache.iall` /
  `th.icache.ialls`，编码与 RTL/ISS 行为如下（编码取证：binutils
  `include/opcode/riscv-opc.h` 的 `MATCH_DCACHE_CVA`/`MATCH_DCACHE_IALL`/
  `MATCH_ICACHE_IALLS`（上游 XTheadCmo 补丁，与 official 流程脚本（）的
  `official_compat.h` 宏逐值一致）；XThead 缺口计划文档（）§3.2 写的
  `dcache.iall = 0x0040_000b` 与上述两处证据不符，正确值是 `0x0020_000b`）：

  | 指令 | 编码 | 语义（表 3.9 / 附录 B-4） | RTL 行为（as-built） | ISS |
  |---|---|---|---|---|
  | `th.dcache.cva` | `0x0250_000b` / mask `0xfff0_7fff`（bits24:20=`00101`，rs1 自由） | 按 **VA** 单行 clean，作用域含 L2CACHE | 复用 CMO 序列化 FSM：**仅当「有效地址==物理地址」**（M 态未置 MPRV，或 `satp.MODE=Bare`）时做 L1D 单行 clean（cacheop op=3）+ L2 子操作 0=clean；分页使能时与 `civa/iva/cpal1/cval1` 同口径无架构可见动作（CMO 路径不实现 VA→PA 翻译，U-ISA-5/`ISA-P-5` 遗留） | no-op（功能级无 Cache） |
  | `th.dcache.iall` | `0x0020_000b`（精确匹配，rd=rs1=0） | L1D 整表 invalidate，不写回，作用域仅 L1D | CMO FSM 的 DRAIN → L1REQ（L1D cacheop op=4 全表 invalidate，`cp_wb_need` 对 op=4 为 0）→ L1RUN 直接回 IDLE（无 L2 相位，`cmo_no_l2_q`） | no-op |
  | `th.icache.ialls` | `0x0110_000b`（精确匹配） | I 侧整表 invalidate + 广播（单核等价 `icache.iall`） | 复用 `fence.i` 的序列化点（冻结前端 → 等在飞取指排空 → L1I cacheop **op=1=IALLS** → 等 done）；`fencei_op_q` 区分 0=IALL / 1=IALLS | no-op（`fence.i` 语义对齐） |

  三条都是 M/S 态指令（U 态非法），门控同其余 Cache 类（`CUSTISAEE=1`）。
  验证：`verification/testcases/directed/m3_cmo` 第 8/9/10 段（cva：clean→`dcache.ipa` 后读回
  必须来自存储器；iall：整表失效后 L1D 空、数据仍在 L2，再 `l2cache.ciall/iall`
  后读回来自存储器；ialls：自修改代码「旧指令已进 I-cache → 改写 → IALLS → 新指令
  生效」），ISS golden 与 RTL signature 逐字一致。
- **补齐的五条（2026-11-13 第二波 as-built）**：`th.dcache.csw/cisw/isw`（按 set/way）、
  `th.dcache.iva`（按 VA 单行失效）、`th.icache.ipa`（按 PA 单行失效）。至此
  表 3.9 的 18 条 Cache 指令**全部实现**（RTL 译码 + ISS 执行器）。

  | 指令 | 编码 / 掩码 | `rs1` 语义（§18.4） | RTL 行为（as-built） | ISS |
  |---|---|---|---|---|
  | `th.dcache.csw` | `0x0210_000b`，mask `0xfff0_7fff`（bits24:20=`00001`，bits31:25=`0000001`） | `{way=rs1[31], set=rs1[13:6]}` | CMO FSM：DRAIN → L1D cacheop **op=6**（单 set/way **clean**，脏行写回、行保留并转 S）→ 直接退休（无 L2 相位，§18.4.18「仅操作当前核」） | no-op（功能级无 Cache） |
  | `th.dcache.cisw` | `0x0230_000b`（bits24:20=`00011`） | 同上 | 同 FSM，L1D cacheop **op=1**（单 set/way clean+invalidate） | no-op |
  | `th.dcache.isw` | `0x0220_000b`（bits24:20=`00010`） | 同上 | 同 FSM，L1D cacheop **op=7**（单 set/way invalidate，不写回） | no-op |
  | `th.dcache.iva` | `0x0260_000b`（bits24:20=`00110`） | `rs1` = VA | 同 `cva` 的地址口径：**仅当「有效地址==物理地址」**（M 态未置 MPRV 或 `satp.MODE=Bare`）时做 L1D cacheop **op=5**（按 PA 单行 invalidate）+ L2 子操作 1=invalidate；分页使能时无架构可见动作 | no-op |
  | `th.icache.ipa` | `0x0380_000b`（bits24:20=`11000`） | `rs1` = PA | 复用 `fence.i` 序列化点：冻结前端 → 等在飞取指排空 → L1I cacheop **op=2=IPA**（用完整 PA tag 比较，只失效命中行，`l1i_cacheop_va` 载入 rs1）→ 等 done | no-op |

  编码取证：official 流程脚本（）的 `official_compat.h`（`TH_CMO_LINE` 宏：
  `.insn r 0x0b, 0, 1, x0, rs1, sel`，即 `bits31:25=0000001`、`bits24:20=sel`，
  sel = 1/2/3/6/0x18）与 official 用例 ELF 的实际编码逐字一致
  （`0x0215_000b`/`0x0225_000b`/`0x0235_000b`/`0x0265_000b`/`0x0385_000b`，rs1=x5）；
  布局 `{inst[25]=有 rs1, inst[24:20]=操作号, inst[19:15]=rs1}` 与其余 CMO 同构。选 set/way 的操作数位域按 §18.4.4/§18.4.11/§18.4.18：
  32 KB D-cache 时 `w=13`（即 `set = rs1[13:6]`，本核 L1D 为 256 set × 2 way）；
  `rs1` 的其余位（`[30:14]` 等）本核不看，属**实现选择**（手册只规定 way 与 set 两段）。

  语义边界（诚实记录）：本核 L1D 是「每笔 store 后补一次单行 clean」的写穿等价实现
  （A-125），因此**脏行只存在于极短窗口**，`csw/cisw/isw` 的架构可见效果为空；
  `iva`/`ipa` 的失效效果在「先 clean 再 invalidate」的合法用法下同样不可从数据值观测
  （`ipa` 例外：它可以从**自修改代码的取指结果**观测，见 `m3_cmo` 第 12b 段）。
  set/way 三条与 `iva` 的可观测断言放在 L1D 单元测试（MESI/有效位直接可见）与
  `m3_cmo` 第 12a 段（正常退休 + 数据不丢）两处。

- 实现状态（as-built，2026-11-13，第二波）：表 3.9 的 18 条全部有 RTL 译码、ISS 条目
  与执行器；`iss_matrix_isa.md` 中 `CSW/CISW/ISW/IVA/IPA` 的 NEEDS_SPEC 标记按本表
  更新为 READY。验证：`verification/testcases/directed/m3_cmo` 第 12 段（5 条各 1 段 / 其中
  `icache.ipa` 用两段代码桩的自修改取指验证「按 PA 单行」）。
- 实现状态（as-built，2026-11-13）：`th.dcache.ciall` 早已实现；`th.dcache.call` 本波补齐
  **ISS 执行器与用例**，RTL 侧只差一条译码（`0x0010_000b` → `XT_CACHE`，见
  `设计计划文档（）` §3.2，已在 worktree 验证）。RTL 侧两者都是「L1 本地、
  架构可见效果为空」的 no-op —— 本核 L1D 每笔 store 后补一次单行 clean，写穿等价，
  clean-all 无额外架构效果、invalidate-all 不丢数据。证据：`verification/testcases/directed/m3_cmo`
  第 5b 段（M 态正常退休、数据不丢）与 `m3_xt_pair` 第 8/9 段（U 态非法、M 态可执行）。
- **实现状态（as-built，2026-12-02，G1：整表 dcache CMO 的真实执行面）**：OpenPif 上
  `th.dcache.call` / `th.dcache.ciall` / `th.dcache.iall` 已从「SYNC 屏障（空操作）」
  改为真实执行（`rtl/l1d/openpif_l1d_inval_all.sv` + LSU 三态序列）：
  - `call` = clean 全表：脏行经既有 clean-all 写回通路落到下一级，**行保持有效**；
  - `ciall` = clean 段完成后（严格串行）再整表 invalidate；
  - `iall` = 整表 invalidate，**不写回**（逐 set 把 8 way 同拍写 INVALID）。
  - **注记（勿"修"）**：OpenPif 的 L1D 是 **write-back**，不是上文旧核 as-built 的
    「每笔 store 补单行 clean」写穿等价。因此 `iall` 会**丢弃脏行**（spec 允许，
    这是 `iall` 的定义）；软件若需要保留数据 MUST 先 `call`（clean）再 `iall`。
    `verification/testcases/directed/m3_cmo` §9 的 `sd → dcache.iall → ld` 依赖旧核隐式写回，
    在新核上第二次回读会读到 store 前的旧值（signature `s4` bit 14 置位）；该用例的
    legacy gate 只判 `tohost==1`，故仍 PASS。**不改官方语料、不改 harness**；
    如需签名级一致，应在 `m3_cmo` §9 的 `iall` 前补一条 `dcache.call`。
  - 证据：`verification/tb/unit/lsu/tb_l1d_cmo.sv`（69 检查：iall 后 miss / call 脏行回写 /
    ciall 两段顺序 / CMO 期间 load·store 互锁与恢复）；`reports/experiment/cmo-exec-20261202.md`。
  - 未覆盖（另单）：`icache.*` 的 L1I 失效（I-593）、`l2cache.*` 的 CIU/L2 通道
    （I-594）、按行 dcache CMO（I-595）仍为屏障/空接。
- **实现状态（as-built，2026-12-02，I-593：icache 4 条的真实执行面）**：OpenPif 上
  `th.icache.iall`（`0x0100_000b`）/ `th.icache.ialls`（`0x0110_000b`）/
  `th.icache.ipa`（`inst[31:20]=0x038`）/ `th.icache.iva`（`inst[31:20]=0x030`）
  已从「SYNC 屏障（空接）」改为真实执行，复用 `fence.i` 的既有序列（**无第二套
  FSM**）：
  - 整表两条（iall/ialls，单核等价）：与 `fence.i` 完全同路径 —— ex_sys 走 fence
    通道（SQ 空 + L1D clean + 排空），retire 脉冲经 flush_ctrl 触发
    `openpif_l1i_inval` 的既有 1024 lane 整表 sweep；as-built 原文设想的
    `fencei_op_q` 在本核落地为 flush_ctrl 的 `fi_line_q` 子类位（0=整表 / 1=行类）。
  - 行类两条（ipa/iva）：ex_sys 在 fence 通道 ack（含 L1D clean）后向同一引擎发
    **单行 cacheop**（`cmo_req`/`cmo_op=2'b10`/`cmo_va`=rs1 电平握手），引擎读
    目标 set 的 8 lane tag 做**完整 PA tag 比较**、只对命中 way 写 INVALID，done
    后才放行退休；retire 脉冲保留 squash/重取但抑制整表 sweep。iva 按「有效地址
    ==物理地址」口径直用 rs1（M 态未置 MPRV / satp.MODE=Bare），分页使能时无翻译
    —— 与 `dcache.cva/iva` 同口径（U-ISA-5/`ISA-P-5` 遗留）。
  - 译码操作号唯一口径 = `openpif_decode_pkg::xth_icmo_op`（01=整表、10=行类、
    00=非 I 侧），与既有 `xth_cmo_legal`/`xth_cmo_kind` 正交不改。
  - 证据：`verification/tb/unit/frontend/tb_fence_inval.sv` G/H 段（66 检查：单行 SMC「重取执行
    新指令」、只清命中行——同 set 邻 way 与非目标行保持 hit、行类 epoch 旧 fill
    丢弃、整表 1024 lane 全覆盖与 iall≡ialls）；decode 定向表 4 条 icache 行样
    无回归（249203 检查 PASS）；Verilator lint 51 warning 与基线持平、0 新增。
- **实现状态（as-built，2026-12-02，I-594：l2cache 3 条的真实执行面）**：
  `th.l2cache.call`（`0x0150_000b`）/ `th.l2cache.iall`（`0x0160_000b`）/
  `th.l2cache.ciall`（`0x0170_000b`）从「SYNC 屏障（空接）」改为真实执行，通道
  = CIU 口（此前悬空）接通，**不造第二套协议**：
  - 序列化点 = fence 类屏障（SYNC 通道：SQ 空 + LSU 排空 ack），ack 后 ex_sys 经
    CIU 口发 `L2_CIU_SELF_CMO_ALL`（新编码）→ `L2_OP_CMO_SETWAY` 走 L2 既有 scan
    引擎（两 bank 并行扫 512 组 × way，arb 的 `whole_cmo` 独占受理扩展到 CIU 源），
    CIU 完成响应脉冲放行退休（`l2cmo_req_o` 电平 / `l2cmo_done_i` 脉冲，core_top
    以 sent 位收口）。
  - 子操作沿用 wstrb[1:0] 口径（`decode_pkg::xth_l2cmo_subop`，0=clean 保留行 /
    1=flush / 2=invalidate）：scan 引擎按子操作分档 —— clean-all 保留 tag、行转 S、
    清 dirty；flush 先写回脏行再置 INVALID；invalidate 不写回直接置 I（与 l1d iall
    同口径，脏数据丢弃按 spec 允许）。子操作随请求锁存（`scan_subop_q`），另一
    bank 不经过槽位、从这里统一取。
  - fence 类通道在 cacheop 窗口内撤回屏障请求（`fence_req_o` 门控
    `icmo_req_q/l2cmo_req_q`）：排空已在首个 ack 拍达成，避免长 scan 期间 LSU 每
    2 拍重 arm 屏障、反复空转 clean-all。
  - 核级竞争修复（m3_cmo A/B 实测暴露，无让位版 $stop）：scan **每 8 组让位一拍**
    （`scan_resume_q/hold`，B_IDLE 优先级 = 槽位 > miss 响应交付 > scan 续跑；
    让位/续跑拍 bank_ready 与 arb `whole_cmo && !scan_busy` 协同防第二笔 SETWAY
    重启扫描）；scan 完成响应上下文随受理锁存（`scan_rsp_port/id_q`，让位窗口的
    普通请求会改写 c_port/c_id）；l2cache 序列化**不触发 L2→总线 sync**
    （core_top `sync_req` 掩掉 l2cmo——总线 sync 排空语义与 scan 写回互锁死锁）；
    连带修掉两个被本负载暴露的存量缺陷：①数据读管线 owner 跟随复制改同构移位
    （wb 读后紧跟 FSM 读时 rd_data_valid 被冒名顶替，WB_WAIT 永挂）；②wb 队列
    深度计数闸（cnt==QN 满时拒绝 push，杜绝 tail 包回 head 在飞槽覆写有效项）。
  - 证据：`verification/tb/unit/l2/tb_l2_cmo_scan.sv`（70 检查：iall 后整表 miss、读回来自
    backing 镜像、脏行不写回；call 保留行 + 写回落盘（`wr_mem` 判据）；ciall 两段
    顺序——同一笔先写回后失效，读回+落盘双证；**T4 scan 中并发 refill 146 拍内
    交付**）；`tb_l1d_cmo` 69/0 不回归；decode 249203/0；l2/bus 全套
    （tb_l2_hit/miss/nc/evict/ecc…）ALL PASS；**m3_cmo 核级 PASS（A/B：无修复
    FAIL、有修复 PASS）**；Verilator lint 51 warning 基线持平；
    `check_use_before_decl` / `check_comb_asserts` rc=0。

- **实现状态（as-built，2026-12-02，I-595：按行 dcache CMO 8 条的真实执行面）**：
  `th.dcache.cpa`（`0x0290_000b`）/ `th.dcache.cva`（`0x0250_000b`）/
  `th.dcache.ipa`（`0x02a0_000b`）/ `th.dcache.iva`（`0x0260_000b`）及同族
  `cpal1`（`0x0280_000b`）/ `cval1`（`0x0240_000b`）/ `cipa`（`0x02b0_000b`）/
  `civa`（`0x0270_000b`）从「SYNC 屏障（空接）」改为真实执行，序列化点 = fence
  类屏障（SYNC 通道），两段式：
  - ① L1D 单行引擎 `rtl/l1d/openpif_l1d_cmo_line.sv`（ex_sys 的 `dcmo_req_o`
    电平 req，经 LSU 透传直达 L1D）：等 `array_quiet` → 借 tag 读口（arb 末位
    `grant_line`）做 8 way **完整 PA tag 比较**（`28'(PA>>12)`，PA[39:12]，与命中
    比较同口径）→ 只对命中 way 动作：clean（op=00）脏行走 CLN 引擎**单行模式**
    TAG→TAGW→RD→WR 写回（行保留、清脏、`cln_line_taken_q` 防 done 窗口重复装载、
    4 拍 `line_settle_q` 消费余量与整表 `cln_all_done` 同口径）；invalidate
    （op=01）单拍写 INVALID（脏数据丢弃）；clean+inval（op=10）先写回后失效
    （`$error` 断言 INV 不早于写回完成）。行缺失 ⇒ 无 L1D 相位立即 done。期间
    `cmo_blk` 扩展覆盖按行 req（整表与按行同一互锁锥：load/store/probe 不授予）。
  - ② l2_en 的 6 条（cpa/cva/ipa/iva/cipa/civa，作用域含 L2CACHE）在 ① done 后经
    CIU 口发 `L2_CIU_SELF_CMO`（按行，addr=rs1 截 PA_W，子操作 `ciu_req_subop_i`：
    clean=0 / flush=1 / invalidate=2 —— 自本票起 SELF_CMO 行子操作不再硬编 2）；
    `cpal1/cval1` 仅 L1、无 ②。done 脉冲与整表 l2cmo 共用同一 sent 位收口
    （两类分属不同序列化指令，ex_sys 保证不同时在飞）。
  - VA 类地址口径 = 「有效地址==物理地址」直用 rs1（M 态未置 MPRV /
    satp.MODE=Bare），分页使能时无翻译 —— 与 `icache.iva` 同注记
    （U-ISA-5/`ISA-P-5` 遗留）；本核定向语料均在 Bare 下运行。
  - 译码操作号唯一口径 = `openpif_decode_pkg::xth_dcmo_line`，返回
    `{valid, l2_en, l2_subop[1:0], l1d_op[1:0]}`（6 bit，显式拼接 —— 缩位字面量
    `7'b1_1_10_01` 只有 6 位数字、MSB 补 0 会使 valid 错位成 is_dcmo 恒 0 的
    静默退化，已避坑）；与 `xth_cmo_legal`/`xth_cmo_kind`/`xth_icmo_op`/
    `xth_l2cmo_subop` 正交不改。
  - 证据：`verification/tb/unit/lsu/tb_l1d_cmo.sv` P 段（+45 检查 → 114/0：ipa 只清命中行——
    同 set 邻行保持 hit、脏数据丢弃读回 memory 旧值；cpa 写回 4 拍 + memory 更新
    + 行保留；cipa 先写回后失效两段顺序；cpal1 单行 clean 保留）；l1d 92/0、
    decode 249203/0、l2 全套 ALL PASS（tb_l2_miss 161/0 含 SELF_CMO 子操作=2
    失效用例）、**m3_cmo 核级 PASS**（tohost=1；cycles 73141→72852，A/B 证明
    按行路径真实生效）；Verilator lint 57 warning 与 HEAD 基线持平、0 新增；
    `check_use_before_decl` / `check_comb_asserts` rc=0；filelist 重生成
    （`--check` rc=0）。

### 2.11 多核同步（§3.2.5，表 3.10，PDF p54–55 / printed 27–28）

- 支持程度：4 条 —— `SYNC`/`SYNC.S`/`SYNC.I`/`SYNC.IS`；表内只有一句描述（同步 / 同步广播 / 同步清空 / 同步清空广播），**无延时列**。
- 特权/异常：双选门控（§1.3）。
- 手册特别声明：第 3 章不给语义（屏障范围、是否带 invalidate、广播域）；术语出处为附录 B-5（PDF p327–328，页码取自 `../design/iss_matrix_isa.md`；本文件不取证其正文）→ U-ISA-6。
- 实现要点（RTL）：cluster 内 barrier + 广播网络；`.S` 后缀映射为跨 hart 广播；`SYNC.I/IS` 的「清空」对象（store buffer / L1D / L1I）第 3 章未定义，须等 U-ISA-6 闭环后固化。
- 验收（gate）：`G-ISA-XS-1` 2/4 hart 屏障：store → `SYNC` → 对端 load 可见；`G-ISA-XS-2` 门控关闭 illegal。两条 gate 的判据在 U-ISA-6 冻结后细化。

- **编码与语义（2026-11-13 冻结；单核实现）**：编码取证 = 厂商 A-900-gcc V2.8.1 /
  binutils 2.35 的 `as` + `objdump` **双向**核对（汇编 `sync`/`sync.s`/`sync.i`/`sync.is`
  → 0x0180_000b / 0x0190_000b / 0x01a0_000b / 0x01b0_000b，反汇编逐字回到同一助记符）。
  布局：`opcode = custom-0 (0x0b)`、`funct3 = 000`、`bits31:25 = 0000000`、
  `rd = 0`、`rs1 = 0`，**`bits24:20` 是操作选择子**（24/25/26/27）——该位段虽是 `rs2`
  的位置，但**不编码寄存器**，因此四条指令整条编码全固定（32 bit 精确匹配）。

  | 指令 | 编码 | 语义（本仓 as-built） | 门控 | 周期 |
  |---|---|---|---|---|
  | `sync   ` | `0x0180_000b` | 全序屏障（≈ `fence iorw,iorw`）：更老访存全部完成后才允许更年轻的访存与取指观察 | `CUSTISAEE=1` | 顺序点，drain 成立后 1 拍退休 |
  | `sync.s ` | `0x0190_000b` | store 序屏障（≈ `fence ow,ow`） | 同上 | 同上 |
  | `sync.i ` | `0x01a0_000b` | 指令同步：≈ `fence.i`（后续取指 MUST 看到最新存储内容） | 同上 | 顺序点 + **复用 fence.i 的 L1I 整表失效序列**（不新增 FSM） |
  | `sync.is` | `0x01b0_000b` | 指令 + store 同步（`fence.i` 与 `ow,ow` 的合取） | 同上 | 同 `sync.i` |

  实现取舍（可复现）：本核 L1D 是写穿等价实现（每笔 store 后补单行 clean）、访存
  「单 outstanding + 顺序退休」，因此 `sync`/`sync.s` 的**架构可见效果为空**——它们只需要
  作为顺序点存在（并入 `ex_is_sys`）。`sync.i`/`sync.is` 的「指令可见性」是真需求：
  它们并入 `openpif_core` 的 **CMO FSM** 的「指令同步」相位：`CMO_DRAIN → CMO_L1REQ/
  L1RUN`（L1D **op=8 整表 clean**）`→ CMO_QUIET`（等写回排空）`→ CMO_ICOP`（L1I
  `cacheop`）→ 退休 —— 与 `fence.i`、`th.icache.iall/ialls/ipa/iva` 是**同一条**序列，
  **没有第二套 FSM**（2026-11-13：早期那条独立的 `fencei_*` FSM 已删除；只失效 L1I
  会读到还在 L1D 脏行里的旧指令，见 `spec/ip/cmo.md` §3）。特权：sync 族对 M/S/U 全开（不属「Cache 维护类」那条 U 态非法
  限制），只受 `MXSTATUS.CUSTISAEE` 门控。
- as-built（2026-11-13）：RTL 译码 `openpif_xt_decode` 的四条精确匹配 + `openpif_core` 的
  `OPCODE_CUSTOM0` 分支；顺序点并入 `ex_is_sys`；ISS `exec_cust_ext.go` 的四条
  `xtEnt`（`Mask=^0`）+ `execThSync`（功能级 ISS 无乱序/无 I-cache ⇒ nop，与
  `fence`/`fence.i` 同款），门控用 `RegisterGated(..., CustExtEnabled)` 与 RTL 同判据。
  验证：`verification/testcases/directed/m3_xt_sync`（门控关闭 4 条逐条 cause 2 + mtval、门控打开
  4 条正常退休、U 态合法、**自修改代码 + `sync.i`/`sync.is` 取到新指令**）；
  `RESULT PASS` + `signature MATCH`（golden = ISS），Verilator 2303 拍；ISS 单测
  `TestXTheadSync`。
- 未闭环：多 hart 的屏障范围与 `.S` 广播域仍按 U-ISA-6（M4 的 DVM 通道）；本波只保证
  **单核**的顺序语义（手册「多核同步」的跨核部分不在 M3 出口判据内）。
- as-built 复核（2026-12-01）：译码面的**门控全矩阵**已由 `verification/tb/unit/decode/tb_decode.sv`
  的 `I-134` 组钉死（4 编码 × 4 门控组合）：`(ee,cop)=(1,0)/(0,1)` ⇒ `legal`、
  `fu=FU_SYS`、`serializing=1`、`sync.i/is` 置 `fence_i`、不读任何寄存器；
  `(0,0)/(1,1)` ⇒ `illegal`（cause 2、`mtval`=原始编码、无副作用）。
  实跑 `PASS 249134, FAIL 0`（含 ISS 交叉语料 4430 向量）。执行面（屏障排空 +
  自修改代码取到新指令）的既有证据 `m3_xt_sync` PASS 不变。

### 2.12 半精度浮点（§3.2.6，表 3.11，PDF p55–56 / printed 28–29）

- 支持程度：32 条 —— 运算 9、符号注入 3、数据传输 2、比较 5、类型转换 10、内存存储 2、分类 1。
- 手册声明的延时：算术 3；FMA 类 4；`FDIV.H`/`FSQRT.H` = 8–11；`FMV.X.H`、`FEQ`/`FLT`/`FLE` = 拆分 1+1；`FCVT.*.H`（FP→整型）拆 3+1；`FCVT.H.*`（整型→FP）不拆 3；`FCLASS.H` = 1+1；`FLH`/`FSH` 同访存规则。
- 特权/异常：**不需要门控** —— 手册明确「半精度浮点指令集可以直接使用」（R3S1 §3.2 开篇，PDF p50），是唯一不依赖 `MXSTATUS` 的厂商子集。
- 手册特别声明：`FCLASS.H` 描述写「单精度浮点分类指令」，按半精度实现（笔误；同见 `../design/iss_matrix_isa.md` §3.3）。
- 实现要点（RTL）：H 与 S 共用 FMA 通路（SEW=16），FP16 单次舍入；FPR 采用 NaN 装箱（高 48 位全 1，值在低 16 位）；整型→H 需 16→64 位装箱；H↔S 转换注意双重舍入；`fflags` 与 S 共用 `fcsr`。
- 验收（gate）：`G-ISA-XH-1` 32 条各 1 定向；`G-ISA-XH-2` 与 S 共用通路时 `fflags` 位独立且不串扰；`G-ISA-XH-3` 在 `CUSTISAEE=0`、`COPINSTEE=0` 下仍可执行（无门控反证）。

**同一批 16 bit 操作数还有第二种解释：bfloat16（FXCR.BP16，2026-11-13 落地）**

- 控制位：`fxcr`（0x800）**bit31 = BP16**（厂商 official `ISA_FP` 的 `FPUBP16SET` 宏；图 19.50 的 OCR 把 BF16 画在 bit6，与用例冲突 → 以用例为准，bit6 仅保留存储）。置 1 后 **16 bit 操作数按 bfloat16 解释**（exp 8 / frac 7 / bias 127，位型即 fp32 高 16 位），置 0 为 IEEE binary16；S/D 不受影响。
- 判据（与 `ISA_FP` 的 `BP16_INST*` 段一一对应）：bf16 规范 qNaN = `0x7FC0`；`0x7FA0` 是 sNaN（quiet 位 = frac[6] = 0，置 NV）、`0x7FF8` 是 qNaN（不置 NV）；`fcvt.h.s(0x7E00_0000) = 0x7E00`（half 会溢出成 `0x7C00`+OF）；`fdiv.h(+inf,+0) = +inf` 且**不置 DZ**（IEEE §7.3 只在有限非零被除数时置 DZ）。
- 实现：`openpif_fpu` 的 `i_fmt_bf16`（来自 `fxcr` bit31）+ 包内 `fpu_efmt()/fpu_e_*()` 取宽层；bf16 是第 4 套 DW 实例（sig 7 / exp 8），不复用 S/H 通路以避免二次舍入；装箱规则与 half 相同（高 48 位全 1）。
- 取证链与偏差登记：`../design/assumptions.md#A-145`、`../design/mas_backend.md` §3.2.1（D-MAS-BE-23）。
- 验收（gate）：`verification/tb/unit/tb_openpif_fpu` T36–T48（含两条负向自检）；定向用例 `verification/testcases/directed/m2_bf16`；official `ISA_FP` 的 `BP16_INST*`。
- **FCVT 的舍入方向**：`FCVT.{S,D,H}.{S,D,H}` 与 `FCVT.*→int` 的 `rm` 字段为 `111`（DYN）时取 `frm`（`fcsr[7:5]`），`frm` 又可经 `fxcr[26:24]` 写穿；**固定 `rm=000` 的指令不受 `frm` 影响**。溢出分支因此四档可区分：RNE/RMM→±inf，RTZ→最大有限值，RDN→正 max/负 inf，RUP→正 inf/负 max。RTL 与 ISS 已用 `fcvt.h.s(1e30)` 的 RTL↔ISS 对拍逐档锁死（见 `../design/assumptions.md#A-153`）。

### 2.13 协处理器扩展（§3.2.7，PDF p56–58 / printed 29–31）

- 编码：`custom-1`（`inst[6:5]=01`、`inst[4:2]=010`），见 p56 图 3.1 的 RISC-V base opcode map；CSR 侧自定义空间为 `0x800–0x8FF`（自定义读写）与 `0xCC0–0xCFF`（自定义只读），见 p57 图 3.2。两图均为位图，行列标签的 OCR 结果不可靠，编码取值以原 PDF 目视为准。
- 预定义 29 条（表 3.12，PDF p56–58）：`CPX0–CPX10`（整型）、`VCPX0–VCPX10`（vector）、`FCPX0–FCPX6`（浮点）。
- 特权：需 `CUSTISAEE==0` 且 `COPINSTEE==1`，否则非法指令（PDF p50、§3.2.7.2 PDF p57）。
- **as-built（2026-12-11，FC-07 / IC-06）：custom-1 整空间显式保留非法。** 本核不实现任何 CPX 语义（无 `cop_index` 消费者、无 `coprocessor_interface.md` 的握手/发送时序），`openpif_decode_pkg` 的 `7'h2b` 是**显式**译码分支（不是落到 `default` 兜底）：任意 `funct3`/`funct7`/`rs1`/`rs2`/`rd` 组合均 `legal=0` ⇒ `exc_cause=2`、`mtval` = 原始 32 bit 编码、无 CSR 写、无 GPR 写、不进入执行单元（`fu=FU_NOP`、选择子复位）。该裁决与 `MXSTATUS.CUSTISAEE`/`COPINSTEE` 门控无关——即使门控满足手册要求（`CUSTISAEE=0` 且 `COPINSTEE=1`），因无消费者仍判非法。**若未来落地 CPX，须先在本节新增语义与译码判据（`cop_index` 映射、`coprocessor_interface.md` 时序），再替换该分支；不得删除分支让它从 `default` 静默转正。**
- 手册特别声明：预定义指令「仅为示例」，功能由用户定义；本章只约定编码域，握手与发送时序见 `coprocessor_interface.md`（该文件取证第 12 章 p144–p147，本文件不重复）。
- 实现要点（RTL）：译码产出 `cop_index`（≤5 bit）、`illegal`、`fp|vec` 类型标记；`req` 只在非投机确认后按序发送；`resp` 回写占用物理寄存器直至返回；不回写指令不得占用写端口。
- 验收（gate）：`G-ISA-XP-1` 门控 4 种组合下的 illegal 判定（含 `(1,1)`/`(0,0)`）；`G-ISA-XP-2` 32 个 `index` 译码 + 越界处理；`G-ISA-XP-3` 错误预测路径上零请求（见 `coprocessor_interface.md` §8）。**as-built 门（CPX 未实现）：** 上述 XP 门随 CPX 落地才启用；当前由 `verification/tb/unit/decode/tb_decode.sv` 穷举 custom-1 的 8 funct3 × 128 funct7 子编码（逐条 `cause=2`、`mtval`=编码、无副作用）与定向用例 `verification/testcases/directed/csr_illegal`（真机 `mtval` 判据）覆盖。

### 2.14 Zicbop 预取提示（`prefetch.i` / `prefetch.r` / `prefetch.w`）

- 定位：**不是** R3S1 手册的厂商扩展条目，而是 RISC-V 基础 ISA 的 `Zicbop` 提示指令族。
  它们出现在厂商用例里（`stress_inst.s`：`max_power_*` / `didt_*`
  大量使用 `prefetch.w`，用例集）与工具链 `-march` 口径（official 流程脚本（）的
  `rv64imafdc_zfh_zicbop_xtheadc_xtheadvdot`）中，因此必须在译码面显式覆盖。
- 规范语义：三条都是**提示**，实现**允许**当 NOP（不写 GPR、不产生异常、不改变任何架构
  状态、不改变访存序）。本核按 NOP 退休（不真的发起 cache/L2 预取）。
- 编码与判定（as-built，2026-11-13）：按**形状**判定 —— `opcode = ORI (0x13)`、
  `funct3 = 110`、`rd = x0`。**不判** `imm[11:5]`/`imm[4:0]`（选择子与偏移），理由是两种
  字段布局都落在同一格子里、且整族架构可见效果相同：
  - 厂商 A-900-gcc V2.8.1 / binutils 2.35（`-march=…zicbop`）布局：`imm[11:5] = offset[11:5]`、
    `imm[1:0] = 选择子`（i=0 / r=1 / w=3）。取证（`as` + `objdump` 双向）：
    `prefetch.i 0(x5)` = `0x0002e013`、`prefetch.r 0(x5)` = `0x0012e013`、
    `prefetch.w 0(x5)` = `0x0032e013`、`prefetch.i 64(x5)` = `0x0402e013`、
    `prefetch.r 192(x10)` = `0x0c156013`、`prefetch.w 448(x11)` = `0x1c35e013`。
    该工具链要求 `offset` 是 64 的倍数（否则 `improper prefetch offset`）——这是
    汇编器约束，不影响 RTL。
  - 其它 Zicbop 修订把选择子放在 `imm[11:5]`、偏移放在 `imm[4:0]`：同样是
    `(ORI, funct3=110, rd=x0)` 形状，因此上面的形状判定一并覆盖。

  | 指令 | 判定（RTL 函数 / ISS） | 架构效果 | 门控 | 周期 |
  |---|---|---|---|---|
  | `prefetch.i offset(rs1)` | `openpif_is_prefetch()`：`insn[6:0]==0x13 && insn[14:12]==3'b110 && insn[11:7]==0` | 无（NOP 退休；不写 x0，不访存，不抛异常） | **无**（Zicbop 属基础 ISA，不看 `CUSTISAEE`） | 1 拍（与整数 ALU 指令同级） |
  | `prefetch.r offset(rs1)` | 同上 | 同上 | 同上 | 同上 |
  | `prefetch.w offset(rs1)` | 同上 | 同上 | 同上 | 同上 |

- as-built（RTL）：`rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_is_prefetch` 做形状判定，
  `openpif_core.sv` 的 `OPCODE_OP_IMM` / `funct3=110` 分支用它把 `d_rd_we` 清 0（NOP 退休）；
  不进 `ex_is_sys`（预取**不是**顺序点），不碰 LSU/L1D/L2，也不产生任何 cache 请求。
- as-built（ISS）：不需要独立译码条目 —— 三条与 `ori x0, rs1, imm` 同格，`SetReg(0, …)`
  直接丢弃写回，因此天然是「NOP 退休」；单测 `TestPrefetchRetiresAsNOP`（M/S/U × 10 种编码，
  断言无异常 / 无状态变化 / instret+1）把这一等价关系钉死。
- **⚠ 风险点（后人必读）**：本核**没有**为 `prefetch.*` 设立独立的译码条目或独立执行体。
  NOP 语义是「`ORI` 族 + `rd = x0` + 不申请写回」这三件事凑出来的：
  ① 译码面只有 `openpif_is_prefetch()` 这个**形状判定**（它唯一的动作是把 `d_rd_we` 清 0）；
  ② 执行面走的就是 `ori` 的 ALU 通路（`ALU_OR`），结果因 `rd == x0` 天然被丢弃。
  因此**一旦有人把 `rd == x0` 的 ORI 做优化/旁路/特判**（例如加「无写回就不发射」「x0 写
  直接跳过 ALU」的门控，或让 `d_rd_we=0` 的指令不进 WB），prefetch 就会从「NOP」变成
  「不发射 / 不退休 / 卡流水」。改动 `ori` 或 `rd==x0` 相关通路时 MUST 回归
  `verification/testcases/directed/m1_prefetch`（它对 10 个编码 × 3 种布局断言「退休 + 无异常 +
  无状态变化 + 紧随的依赖运算正确」）。
- 验证：`verification/testcases/directed/m1_prefetch`（3 条 × 偏移/基址/imm 布局变体共 10 个编码 +
  门控关闭 + 越界基址 + 紧随其后的依赖运算；`RESULT PASS` + `signature MATCH`，
  Verilator 856 拍）；RTL lint 脚本（）0/0。
- 残留：预取**不**真正发起 L2 预取（性能特性，不是架构要求）；若后续要做成真提示，
  接入点应是 L1D/L2 的 hint 请求口（`mem` 侧 `type=2`），与 `prefetch` 的架构语义无关。

### 2.16 XTheadVdot 点积累加（`vmaqa*`，14 条）

- 支持程度：**14 条** = `.vv` 3 变体 × {掩码, 非掩码} + `.vx` 4 变体 × {掩码, 非掩码}。
  **`vmaqaus.vv` 不存在**（工具链拒绝该助记符）。
- 编码取证（**工具链实测**，`riscv64-unknown-elf-as -march=rv64gcv_xtheadvdot`，非手推）：
  `opcode = 0x0b`（CUSTOM-0）、`funct3 = 110`、`bit25 = vm`；`funct6 = insn[31:26]`：

  | 指令 | funct6 | 实测编码（未掩码 / `v0.t`） |
  |---|---|---|
  | `vmaqa.vv` | `100000` | `0x8231608b` / `0x8031608b` |
  | `vmaqau.vv` | `100010` | `0x8a31608b` / `0x8831608b` |
  | `vmaqasu.vv` | `100100` | `0x9231608b` / `0x9031608b` |
  | `vmaqa.vx` | `100001` | `0x8625608b` / `0x8425608b` |
  | `vmaqau.vx` | `100011` | `0x8e25608b` / `0x8c25608b` |
  | `vmaqasu.vx` | `100101` | `0x9625608b` / `0x9425608b` |
  | `vmaqaus.vx` | `100111` | `0x9e25608b` / `0x9c25608b` |

  另：汇编语法为 `vmaqa.vx vd, rs1, vs2[, v0.t]`（**标量在中间**，实测）。
- 语义：`vd.dst32 += Σ_elem (vs1[elem] op vs2[elem])`；元素宽度 `e8/e16`（`vtype.vsew`），
  每个 S32 目的 lane 汇总 `32/SEW` 个元素；变体决定符号：`vmaqa` s×s、`vmaqau` u×u、
  `vmaqasu` s×u、`vmaqaus` u×s。**饱和语义 UNKNOWN**（实现按 S32 环绕）。
- 实现状态（as-built，2026-12-02，G2a）：`rtl/vector/openpif_vdot{,_pkg}.sv`（算术核）+
  `rtl/decode` 的 `xth_is_vdot()`（并入既有 `7'h0b` 分支）；**默认 `ENABLE_RVV=0` /
  `VEC_EXEC_READY=0` 时判非法（cause 2、`mtval`=编码）**——`vd` 是架构可见累加目的，
  不得退化为静默 NOP。接线（第 9 发射口）属 G2b。
- 验收：`verification/tb/unit/vector/tb_vdot.sv`（35 checks，4 变体×2 SEW×掩码×.vv/.vx，独立参考模型）、
  `tb_vdot_dec.sv`（34 checks，14 条逐条 + 默认非法 + 近邻负例 + `th.sync` 不被吞）。

### 2.15 计数器与 PMU CSR（跨章：§15.1 p159、§19.1.6/§19.3.2 p377–p390）

本条不是第 3 章的扩展条目，而是**本文件记录「in-scope 声明 ↔ as-built」对齐**的地方：第 3 章只列
`CSR*` 6 条（§2.1），计数器的寄存器面在第 15 章与附录 C，易被误读成「已实现」。

- **in-scope 声明**：`../spec/scope.md` §2 第 15 章列为 **M2（CSR 面）→ M3（事件面）**；
  `../spec/csr.md` §2.1/§2.3 登记 `mcycle`/`minstret`/`mcounteren`/`scounteren`/`time`，
  以及 `mhpmcounter3…18`/`mhpmevent3…18`/`mcountinhibit`（M 侧）与 `hpmcounter3…18`（U 侧只读
  映射 0xC03–0xC12，§19.3.2.4）。**编号 19–31 不存在**（§15.1 p159）。
- **as-built（2026-11-13，证据 = `rtl/core/openpif_csr.sv` 的读路径与 `f_csr_impl`）**：只有
  `mcycle`(0xB00)/`minstret`(0xB02)/`mcounteren`(0x306)/`scounteren`(0x106)/`time`(0xC01) 与
  U 侧 `cycle`/`instret` 存在真实计数行为；**`mhpmcounter3…18`、`mhpmevent3…18`、`mcountinhibit`、
  `hpmcounter3…18`、`scountovf`、`stimecmp`、`mhpmcr`/`shpmcr`/`mhpmsr`/`mhpmer` 的功能未实现，
  但其地址由 `openpif_pmu` claim 应答（读 0/读回写入值、写无效果、**不陷入** = A-30 哑寄存器；
  地址属实现集，不受 A-217 的「未实现地址 → 非法指令」约束）**。PMU 事件源（`l1i_pmu_*`/`l1d_pmu_*`）在 L1 侧已生成但**悬空未接**。
- **口径修正**：`../spec/csr.md` §3.4 旧句「PMU 只实现 `mhpmcounter3…18`…」是**目标口径**而非
  as-built，已在本波改为「未实现 + 目标 3…18」（`assumptions.md#A-165` 同批）。
- **责任与判据**：见 `../../plan/gap_closure.md` GC-05（owner `PmuFull`）。完成判据 =
  `hpmcounter3..18` 回读非 0 且受 `mcountinhibit` 门控、溢出按 cause 13 上报并置 `scountovf`；
  在此之前**不得**在对外能力声明里写「支持 PMU」。
- 相关矛盾：`mcounteren[31:19]` 的回读定值见 `csr.md` U-12；`MHPMEVENT` 位图 OCR 错位见
  `assumptions.md#A-187`；`STIMECMP` 复位值见 `assumptions.md#A-188`。

### 2.16 XTheadVdot（`th.vmaqa*`，厂商 A 独立规范；R3S1 第 3 章**未列**）

- **手册口径**：R3S1 第 3 章没有 vdot 指令表或条目（因此 §1.2 的「扩展总表」把它单列、
  不计入 337 条）。它只在两处出现：① 厂商官方流程脚本的 `-march=…_xtheadvdot`
  （§2.14 的取证）；② 本仓工具链等价替换（`../design/assumptions.md#A-134`：xPack 15.2
  拒绝该扩展名）。语义/编码的唯一出处是 厂商 A 独立发布的 XTheadVdot 规范
  （与 binutils 2.45 / LLVM 同源）。
- **条数与编码（14 条 = 7 助记符 × {非掩码, `v0.t` 掩码}）**：`opcode = custom-0 (0x0b)`、
  `funct3 = 110`、`bits31:27` 是操作选择子且 **bit4 = 1**（与 FMemIdx 的
  `f3=110 ∧ f5[4]=0` 分支、MemPair/MemIdx 的 `f3=100/101` 分支都互斥）。
  取证 = LLVM `llvm/test/MC/RISCV/XTHeadVdot-valid.s` 的 `CHECK-ENCODING`（字节序已转成
  32 bit 字；`v8` = vd、`v20` = vs1、`v4` = vs2、`a0` = 标量源）：

  | 助记符 | 非掩码编码 | 掩码（`v0.t`）编码 |
  |---|---|---|
  | `th.vmaqau.vv v8,v20,v4` | `0x8a4a_640b` | `0x884a_640b` |
  | `th.vmaqau.vx v8,a0,v4`  | `0x8e45_640b` | `0x8c45_640b` |
  | `th.vmaqa.vv`            | `0x824a_640b` | `0x804a_640b` |
  | `th.vmaqa.vx`            | `0x8645_640b` | `0x8445_640b` |
  | `th.vmaqasu.vv`          | `0x924a_640b` | `0x904a_640b` |
  | `th.vmaqasu.vx`          | `0x9645_640b` | `0x9445_640b` |
  | `th.vmaqaus.vx`          | `0x9e45_640b` | `0x9c45_640b` |

- **实现判定：`OUT_OF_SCOPE`（状态 = `NEEDS_RVV`）**。这些指令读写**向量寄存器**
  （`vd` 是点积累加目的，`vs1`/`vs2`/`v0` 是向量源与掩码）。本树 `misa.V = 0`
  （`rtl/common/openpif_params_pkg.sv` 的 `MISA` 常量 bit21=0），`rtl/vector/` **为空**
  （`spec/ip/isa.md` §2.6 记录的 `rtl/vector/openpif_vu.sv` 属旧 `openpif` 核，已随 newtest
  同名负载导入移入 `temp/deleted/pre-newtest-sync-20261119-2153/rtl/vector/`，不在编译列表）⇒
  没有可落地的架构状态，**不能**退化为「合法 no-op」（会静默丢掉 `vd` 的写入）。
  因此译码面的判定是**非法指令**（cause 2、`mtval` = 原始编码、无任何副作用、`fu=FU_NOP`），
  并由 `verification/tb/unit/decode/tb_decode.sv` 的 `XTheadVdot(未实现)` 组以 **14 条 × 4 门控组合**
  钉死 —— 既证明「不是静默误译成其它厂商指令」，也让补实现时的判据可反向切换。
- **实现依赖清单（补齐顺序）**：
  1. **向量寄存器堆**：32 × VLEN（RVV 1.0，VLEN ≥ 128）与 `v0` 掩码寄存器；
     `mstatus.VS` 的 Dirty/Off 语义；
  2. **向量控制状态**：`vtype`（SEW/LMUL/`vill`）、`vl`、`vstart`、`vxrm`/`vxsat`
     及非法 SEW/LMUL 组合的判定（vdot 的元素宽固定、累加宽 32 bit）；
  3. **元素语义**：8-bit 点积累加（4 乘积和 → 32 bit），`vmaqa*` 的符号/饱和变体
     （`u`/`su`/`us` 后缀的精确语义待 厂商 A 规范正文取证，**UNKNOWN**）；
  4. **精确异常**：逐元素 fault → `vstart` = k 且可从 k 重入；
  5. **声明面**：向量目的写口 + `misa.V`/`-march=…_xtheadvdot` 与实现一致开启
     （当前 `misa.V=0`，工具链已按 A-134 去掉该扩展名）。
- **验收（补实现后的 gate）**：`G-ISA-VD-1` 14 条编码 RTL↔ISS 逐元素对拍；
  `G-ISA-VD-2` 饱和/非饱和边界；`G-ISA-VD-3` `vstart` 续算。当前**不满足**任何一条。
- 与 §2.6 的关系：vdot 不是 RVV 1.0 的一部分，但复用同一套 VR/`vtype`/`vl` 基础设施；
  RVV 主体落地后依赖 1–4 可直接复用（接口/时序参考旧核记录 `../design/mas_vector.md`，
  `openpif` 尚无向量单元，需重新评估 VLEN 与发射耦合）。

### 2.17 自研扩展 `th.fma.acc`（FMA 累加早唤醒提示，用户批准 1-01）

- **性质**：本仓自研（**不是**厂商手册指令）。需求依据 =
  `reports/experiment/asm-perf-eval-20261202.md` §2.3 提案 2（FP 版 I-584）；实现口径登记为
  `../design/assumptions.md#A-232`。
- **编码**（与全部既有扩展无碰撞；取证 = 逐 opcode/funct 空间审计）：
  - `opcode = 7'h5b`（CUSTOM-2）。**全仓此前未使用**：custom-0（`0x0b`）属 XThead /
    XTheadVdot；custom-1（`0x2b`）与 custom-3（`0x7b`）归并行自研的 `th.crcu8`；
    custom-2 空闲（RTL 译码、ISS 表均无 `0x5b` 条目）。
  - `bits[26:25]` = 格式：`00` = S、`01` = D、`10` = H、`11` = 保留（非法）。
  - `funct3[14:12]` = `rm`（与 F 扩展同编码：000 RNE / 001 RTZ / 010 RDN / 011 RUP /
    100 RMM / 111 DYN；101/110 保留）。DYN 取 `fcsr.frm`。
  - 操作数布局 = R4 型：`rd = inst[11:7]`、`rs1 = inst[19:15]`、`rs2 = inst[24:20]`、
    `rs3 = inst[31:27]`。

  | 助记符 | Match | Mask | 说明 |
  |---|---|---|---|
  | `th.fma.acc.s` | `0x0000_005b` | `0x0600_007f` | S 格式 |
  | `th.fma.acc.d` | `0x0200_005b` | `0x0600_007f` | D 格式 |
  | `th.fma.acc.h` | `0x0400_005b` | `0x0600_007f` | H 格式（`ENABLE_ZFH=1` 才合法） |

  匹配只看 opcode + `bits[26:25]`（`rm` 在译码后处理里按 `fp_insn_rm_legal()` 判非法，
  与 `fadd/fmadd` 逐位同一判据）。
- **语义**：与 `fmadd.{s,d,h}` **逐位相同**（单次舍入、`fflags`、NaN/Inf/次正规、
  `mstatus.FS` 门控、`rm` 非法判据全同）：`F[rd] = F[rs1] × F[rs2] + F[rs3]`。
  **提示部分不改变任何架构状态**：它告诉硬件「`rs3` 是同一条 FMA 链上的累加数」，
  实现可利用这一点缩短累加相关延迟；不保证、也不要求在无提示时改变结果或周期。
- **实现（as-built，2026-12-02）**：
  - RTL：`openpif_decode_pkg` 的 `7'h5b` 分支 → `UOP_FP_FMA_ACC`；
    `openpif_fpu_top` 按 FMA 同延迟（`FP_LAT_FMA`）分发；`openpif_fp_fma_pipe`
    在 E5 加数对齐级增加**晚到加数旁路**（5 拍写回历史 CAM，按 `src3_preg` 命中）；
    `openpif_issue_top` 对 P5 **被 FPU 接收**的 FMA 做**接收后 7 拍**的累加数早唤醒
    （只置 `th.fma.acc` 条目的第三源）。链式 `th.fma.acc` 的发射间隔从
    「等写回下一拍」的 13 拍降到 8 拍，结果与 `fmadd` 链逐位一致。
  - ISS：`models/iss/internal/cpu/exec_fma_acc.go` 复用 `fpFMA`（与 `fmadd` 同一执行器），
    单测逐位对拍结果与 `fflags`。
  - 译码验收：`verification/tb/unit/decode/tb_decode.sv` 逐条钉死 3 条合法编码 + `fmt=11` 非法 +
    `rm=101/110` 非法 + 近邻负例。
- **风险**：只有「生产者是 FMA 且消费者的第三源由它写出」时走早唤醒；其余情况退化为
  普通 FMA 时序（结果不变）。取消/重定向仍由逐级 `rob_tag` 与写回 `flush_mask` 门控，
  旁路历史只参与**同 preg** 命中，不产生跨代值。

### 2.18 自研 `th.crcu8`（CRC-16 字节单步，custom-3；2026-12-02）

- **定位**：**本仓自研扩展**，不是 R3S1 手册条目，也不是 厂商 A 已发布规范。出处 =
  `reports/experiment/asm-perf-eval-20261202.md` §2.3 提案 1（P1），编码/语义由本条目定案；
  假设登记 `../design/assumptions.md#A-237`。工具链没有该助记符（用 `.insn r` 或 `.word` 发射）。
- **指令格式**：R 型，`th.crcu8 rd, rs1, rs2`。
- **编码（唯一出处）**：`opcode = custom-3 = 0x7B`（`inst[6:0] = 1111011`）、
  `funct3 = 000`、`funct7 = 0000000`；`rd = inst[11:7]`、`rs1 = inst[19:15]`、
  `rs2 = inst[24:20]`。匹配式：

  | 项 | 值 |
  |---|---|
  | `match` | `32'h0000_007B`（rd/rs1/rs2 为 0 时的整字） |
  | `mask`  | `32'hFE00_707F`（funct7 + funct3 + opcode） |
  | 判定 | `(inst & 32'hFE00_707F) == 32'h0000_007B` |

- **碰撞结论（同批全仓检查）**：
  - `custom-0 (0x0B)` 已由 XTheadBs/CMO/Sync/MemIdx/Vdot 使用（§2.7/§2.11/§2.16），不复用；
  - `custom-1 (0x2B)` 是 R3S1 第 12 章协处理器 CPX0–CPX10 的固定空间（§2.13；as-built 未实现、
    恒非法），**不复用**，避免与未来协处理器落地互斥；
  - `custom-2 (0x5B)` 已由并行落地的自研 `th.fma.acc`（§2.17 / A-232）占用，**不复用**；
    `custom-3 (0x7B)` 在 `rtl/decode/**`、`models/model_v2/isa/**` 与手册编码表里**均无使用者**。
    取 `custom-3`，同 opcode 下仅 funct3=000 且 funct7=0000000 一个格；
    其余格仍是非法指令（cause 2、`mtval` = 原始编码）。
- **语义（64 位口径，逐字）**：

  ```text
  x = rs1[7:0] ^ rs2[7:0]
  l = {8'd0, x}                     // 16 bit
  repeat 8:
      l = l[0] ? ((l >> 1) ^ 16'hA001) : (l >> 1)
  rd = (rs1 >> 8) ^ {48'd0, l}
  ```

  即反射 CRC-16（poly `0x8005`，反射常数 `0xA001`）的单字节步进；与 CoreMark
  `crcu8(data, crc)` 的逐位循环等价：`crcu8(d,c) = (c>>8) ^ T[(c^d) & 0xff]`，
  `T[x]` 就是上式 8 步 LFSR。**注意上位透传**：`(rs1>>8)` 是 64 位移位，
  `rs1[63:16]` 原样进入 `rd[55:8]`，不做 16 位截断——软件侧应保证 CRC 值零扩展。
  `rd = x0` 是合法 HINT（写回丢弃），`rs1/rs2` 任意（`x0` 读 0）。
- **门控/权限**：**无**。自研基础运算指令不依赖 `MXSTATUS.CUSTISAEE/COPINSTEE`，
  也不依赖 `ENABLE_RVV`；复位后默认合法。
- **as-built（2026-12-02，t/crcu8）**：
  - 译码 `rtl/decode/openpif_decode_pkg.sv` 的 `7'h7b` 分支 → `fu=FU_ALU`、
    `alu_op=UOP_ALU_CRCU8`（6'd58）、`lat_class=LAT_FIX1`/`pred_lat=PL_FIX1`；
  - 执行 `rtl/exec/openpif_alu.sv` 的 `ALU_CRCU8`：`crc8_tab()` 8 级 16 bit
    条件移位 XOR 树，与既有 ALU 结果同拍出（1 拍），写回/旁路/退休全复用；
  - ISS 镜像 `models/model_v2/isa`（`ClassCrcu8`，同编码同语义）。
- **验收**：
  - `verification/tb/unit/decode/tb_decode.sv` 的 `th.crcu8` 段：合法编码字段/选择子 + 保留格
    （funct3≠0 / funct7≠0）非法（cause 2、`mtval`=编码）；
  - `verification/tb/unit/exec/tb_crcu8.sv`：全 256 个 `T[x]` 对参考表、`(rs1,rs2)` 采样、
    `crc=0xFFFF/0x0000`、`byte=0x00/0xFF`、高 16 位透传边界；
  - ISS 单测：全 2^16 CRC 值 × 采样字节与查表参考实现逐位一致；
  - 定向用例 `verification/testcases/legacy/directed/m4_crcu8`（tohost PASS + CRC 值签名）；
  - 性能：CoreMark 计分 ELF 口径 asm10（CRC 段换 `th.crcu8`）vs asm9 实测 Δ%。

## 3 跨扩展实现要求

### 3.1 译码面

- 统一 32 位主译码 + 16 位压缩展开（§2.5），展开后与 32 位共用执行器；取指地址按 2 字节粒度推进（C 扩展要求）。
- 门控在译码末级实现为两组使能位（§1.3）的四组比较，判定为非法时不得读 GPR/FPR/CSR、不得写任何架构状态。
- 拆分指令（A 的 `LR`/`SC`/AMO、`LxIA/SxIA`、`LDD/SDD`、F/H 的 `FMV.X.*` 与 `FCVT.*`）在发射级展开成微操作序列；异常记在第一条微操作上，避免同一指令重复报异常。
- 编码状态为 `NEEDS_SPEC` 的指令（`MULS`/`MVEQZ`/`REVW` 等，以及附录 B 位图里的全部厂商编码）不得靠推测实现，清单以 `../design/iss_matrix_isa.md` §3.1 为唯一出处。
- **未实现扩展的编码必须显式判非法**，且不得静默并入已实现的厂商分支：当前 = XTheadVdot 14 条（§2.16）。判据 = `cause 2` + `mtval` = 原始编码 + 无副作用，并由 `verification/tb/unit/decode/tb_decode.sv` 逐编码钉死。

### 3.2 执行面与异常

- 阻塞类（`CSR*`、`MRET`/`SRET`、`FENCE.I`、`SFENCE.VMA`、Cache 指令、多核同步）以「更老指令全退休 + 在途访存全应答」为进入条件（表 3.1 的「阻塞执行」，PDF p44–45；表 3.9，PDF p54）。
- 弱序/强序差别（表 3.1、表 3.8 的延时栏）决定 store buffer 是否允许越过：强序下 store 必须等应答才退休。
- 精确异常：分支误预测、拆分指令的中间态、Cache 指令半完成状态都不得留下架构可见副作用；`mepc`/`mtval` 的取值规则见第 5 章（跨章，本文件不取证）。
- 浮点/向量状态（`fcsr`、`vtype`/`vl`/`vstart`）的保存恢复依赖 `mstatus.FS`/`VS`，属第 4 章（跨章）。

### 3.3 gate 编号与里程碑映射

| gate 前缀 | 覆盖 | 里程碑 |
|---|---|---|
| `G-ISA-I` | RV64I + Zicsr + Zifencei | M1 |
| `G-ISA-M`、`G-ISA-A` | RV64M、RV64A | M2 |
| `G-ISA-F`、`G-ISA-XH` | RV64F、半精度 | M2 |
| `G-ISA-C` | RV64C | M2 |
| `G-ISA-XA`、`G-ISA-XB`、`G-ISA-XM` | 厂商算术/位操作/访存 | M3 |
| `G-ISA-XC`、`G-ISA-XS` | Cache 指令、多核同步 | M3（单核）/ M4（广播） |
| `G-ISA-V` | RVV 1.0 | M2–M3 |
| `G-ISA-XP` | 协处理器扩展 | M4 |

gate 只写判据，不写实现手段；判定数据由 arch-test / directed 用例 / 性能计数器 / 覆盖率报告提供，汇总口径见 `scope.md` 的里程碑表。

## 4 UNKNOWN 与建议新增假设

### 4.1 UNKNOWN 清单

| 编号 | 未决项 | 手册只给了什么 | 取证 |
|---|---|---|---|
| U-ISA-1 | `MXSTATUS.CUSTISAEE`/`COPINSTEE` 的 bit 位置与复位值 | 只有位名；附录 C 仅位图（`../design/iss_matrix.md` 缺口表第 1 行） | PDF p50、p57 |
| U-ISA-2 | RVV 版本：`1.0` vs `1.0-rc1-20210608` | §3.1.6 一句「Version 1.0」；矩阵取自第 8 章 §8.1（跨章） | PDF p50 |
| U-ISA-3 | `LxIA/LxIB/SxIA/SxIB` 的自增步长、基址回写时机、访存异常时是否回写 | 只有「基地址自增」与「拆分为 load/store + alu」 | PDF p52–53 |
| U-ISA-4 | `LDD/LWD/LWUD/SDD/SWD` 的寄存器对约定（是否 `rd+1`/`rs2+1`、奇数号与 `x31` 边界） | 只有「双寄存器」名称与「拆分为两条」 | PDF p53 |
| U-ISA-5 | Cache 指令的操作数来源（`rs1` 是 VA/PA/set-way）、特权级、与 `TVM` 的交互 | 只有中文描述，无操作数定义 | PDF p54 |
| U-ISA-6 | `SYNC/SYNC.S/SYNC.I/SYNC.IS` 的语义与广播域 | 只有 4 个名称 + 一句话 | PDF p54–55 |
| U-ISA-7 | 除零/溢出返回值、NaN 装箱、非规格化数、16 位全零编码的处置 | 第 3 章只给延时 | PDF p45–48、p50、p55–56 |
| U-ISA-8 | 表 3.3「拆分为多条原子指令执行」的具体拆分方式与原子性边界 | 一句合并描述 | PDF p46 |
| U-ISA-9 | 非对齐访存支持范围（宽度/地址）与 segment 跨页行为 | 第 3 章只有访存延时栏 | PDF p44、p52–53 |
| U-ISA-10 | §3.2 开篇点名的「AI 扩展指令」在第 3 章无对应指令表 | 仅出现在门控句 | PDF p50 |
| U-ISA-11 | 表 3.8 无 `SRH`（却有 `SURH`），是否为遗漏 | 表内无该行 | PDF p52–53 |
| U-ISA-12 | 表 3.9 表头「执行延时（LMUL=1）」与 Cache 指令无关（是否有向量 Cache 指令） | 只有表头 | PDF p54 |
| U-ISA-13 | 「低 32 位移位」族（`LUR*`/`SUR*`/`FLUR*`/`FSUR*`）的地址截断宽度与移位宽度 | 只有描述里的「低 32 位移位」 | PDF p52–53 |
| U-ISA-14 | `FF0`/`FF1` 无匹配（全 0/全 1）时的返回值；`EXT`/`EXTU` 的字段编码 | 第 3 章只有一句描述与 1 周期延时 | PDF p51 |

### 4.2 建议新增假设

本节编号是**本文件内的草稿编号 `ISA-P-1…ISA-P-9`**，不是 `../design/assumptions.md` 的 `A-NN`。
（2026-11-13 之前本节曾写作 A-24～A-32，与 `assumptions.md` 里正式分配的 A-24～A-32 撞号，容易把两套条目混为一谈，故改用独立前缀。**正式编号以 `assumptions.md` 为准**；本节条目多数已落地为 A-29/A-30/A-31/A-46/A-48/A-155… 等，缺口审计波次的 43 条登记见 `../design/assumptions.md#A-155`～`#A-197`。）

| 编号 | 建议假设 | 依据 | 影响范围 | 验证方式 |
|---|---|---|---|---|
| ISA-P-1 | `MXSTATUS` 门控位暂按名字参数化，位号待第 4 章/附录 C 抽取后冻结；复位值取 0（门控全关） | 第 3 章只给位名（PDF p50、p57） | 译码门控、复位向量 | 位号冻结后补定向；当前以参数开关跑两组配置 |
| ISA-P-2 | RVV 按官方 1.0 ratified 实现，`1.0-rc1-20210608` 与 `1.0` 的差异视为无效，冲突以第 8 章为准 | PDF p50 措辞 | 向量单元、ISS | 版本冻结后跑 RVV arch-test 子集 |
| ISA-P-3 | `LxIA/SxIA` 按「访存成功后才把基址加立即数」实现；访存异常时基址不回写 | PDF p52–53 的拆分描述未给顺序 | 厂商访存译码、基址回写通路 | `G-ISA-XM-2`/`G-ISA-XM-3` |
| ISA-P-4 | 双寄存器形式固定为 `(rd, rd+1)`、`(rs2, rs2+1)`；奇数号合法，第二寄存器落到 `x0` 时丢弃写入 | PDF p53 只给名称 | 双寄存器读写端口、译码 | 奇数号/`x31` 边界定向用例 |
| ISA-P-5 | Cache 指令：`CVA/CIVA/CVAL1` 取 `rs1` 为虚拟地址，`CPA/CIPA/CPAL1` 取 `rs1` 为物理地址，`CSW/CISW/ISW` 取 `rs1` 为 set/way 编码；M 态可执行，S 态受 `mstatus.TVM` 约束 | PDF p54 的中文描述 | Cache 维护状态机、地址翻译 | `G-ISA-XC-1`~`G-ISA-XC-4` |
| ISA-P-6 | `SYNC*` 按「等本 hart 全部在途访存完成并广播到 cluster 内所有 hart」实现；`.I` 额外无效本 hart I-cache，`.S` 表示跨 hart 广播 | PDF p54–55 只有名称与一句话 | 多核屏障、广播网络 | `G-ISA-XS-1`；U-ISA-6 冻结后细化 |
| ISA-P-7 | 浮点（F/H）的异常标志、NaN 装箱、非规格化数不做 flush-to-zero，一律按 RISC-V F/H 标准 | 第 3 章只给延时（PDF p46–48、p55–56） | FP 单元、`fcsr`、FPR 装箱 | `G-ISA-F-2`/`F-4`、`G-ISA-XH-2` |
| ISA-P-8 | `SRH` 不实现（表 3.8 未列即视为不提供）；若后续证明为遗漏，按 `SURH` 的 64 位形式补齐 | PDF p52–53 | 厂商访存译码 | 与 U-ISA-11 合并复核 |
| ISA-P-9 | Cache/多核同步的双选门控按「二者恰一为 1」实现，`(0,0)` 与 `(1,1)` 均判非法 | PDF p50 只列举两个合法组合 | 译码门控 | `G-ISA-XC-4`、`G-ISA-XP-1` |

### 4.3 与其它文档的边界

`../design/iss_matrix_isa.md` 是逐条指令的唯一矩阵（含 `NEEDS_SPEC`/`OUT_OF_SCOPE` 判定）；`../design/iss_matrix_mem.md` 承接异常向量与地址属性；`coprocessor_interface.md` 承接第 12 章的协处理器时钟级接口；A-17b（D 已实现，取代原 A-17）在 `../design/assumptions.md` 已登记，本文件只引用不重复。第 6/7/8 章抽取完成后，U-ISA-3、U-ISA-9、U-ISA-2 应回填本文件并 bump 版本；第 4 章/附录 C 抽取完成后回填 U-ISA-1。
