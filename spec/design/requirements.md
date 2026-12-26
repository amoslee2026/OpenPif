---
title: "OpenPif（原 OPENPIF）需求基线（requirements）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [requirements, isa, performance, ppa, acceptance, riscv]
related_docs:
  - architecture.md
  - model_spec.md
  - microarch/interface.md
  - （原 `research/baseline_archive.md` 已于 2026-12-04 归档，见 `temp/deleted/20261204-openpif-baseline/`）
  - ../../plan/goal.md
section_meta: []
---

# OpenPif（原 OPENPIF）需求基线

本文件把 `plan/goal.md` 转成可判定、可取证的基线：每条数值给出公式或估算方法，每条验收
给出检查与证据产物。架构参数见 `architecture.md`，实现细节见 `microarch/*.md`。

| 我需要… | 章节 |
|---|---|
| 看产品边界、ISA 与特权裁剪 | §1–§2 |
| 看 CoreMark/频率双轴与 PPA 预算 | §3–§4 |
| 看 R-01..R-12 可测量验收条款 | §5 |
| 看假设、证据边界与开放项 | §6 |

## 1 产品意图与边界

### 1.1 产品定位

OpenPif（原 OPENPIF）是面向 SoC 集成商的高性能 RISC-V CPU IP 核：交付可综合 RTL、参数包、Go 性能
模型、验证资产与文档。软件可见行为覆盖 OpenPif 档：RV64GC、M/S/U 三态、标准
中断/异常/MMU/PMP/调试接口，不做私有 ABI 绑定。

| 维度 | 定位 | 依据 |
|---|---|---|
| 交付物 | `openpif_core` RTL、`openpif_params_pkg.sv`、Go 模型、TB、文档 | `architecture.md` §4/§5 |
| 软件可见性 | RV64GC + M/S/U + Sv39/Sv48 + PMP + 标准 debug | §2 |
| 性能定位 | **SC-1-17 性能硬门：asm10 ELF CoreMark/MHz ≥ 7.2（i10 cycles ≤ 1,388,889，CRC ok；2026-12-06 用户裁决）**；**2.5 GHz 典型（2026-12-03 用户裁定；`required_D ≈ 328.5 ps`）**；legacy S-ELF ≥9.0 门（决策 10 / SC-1-11）已 waived，仅作历史参考；1.5 GHz 档（决策 15-01）= 历史名义点，2.0 GHz 为中间里程碑 | §3、`plan/goal.md`、`plan/ongoing/timing_2p5g.md` |
| 工艺与总线 | **TSMC N6**（CLN06FF，std cell `tcbn06_bwph240l{8,11}p57cpd_*_100a`）；ACE-lite master（AXI4 子集 + CMO 所需 ARSNOOP）；库在 <EDA_NODE> 可用 | §4、§6 |

### 1.2 范围

| 项 | 边界 | 状态 |
|---|---|---|
| 流水线 | 14 级 `F1..W1`（决策 8），6-wide decode/rename/dispatch/retire，8 issue ports | in-scope |
| 前端 | 64 B/cycle 取指（4×16 B bank，12 条/拍入 ibuf 48 条/72 uop）、64 KB 8-way L1I、uBTB 256/BTB 4096/TAGE 4 表 + ITTAGE + RAS 32、loop buffer 512 B/128 uop | in-scope |
| 后端 | ROB 256、int PRF 288（6 读/8 写口）、fp PRF 160、int/fp/mem IQ 128/40/96（ALU 48 / MUL-DIV 16 / BR 64，mem 2 lane × 48）、LQ 128 / SQ 96、2 load + 2 store 发射 | in-scope |
| 存储 | 64 KB 8-way L1D、1 MB 16-way L2、ITLB 32/DTLB 48/JTLB 1024、2 walker | in-scope |
| 系统 | M/S/U、CSR/trap、PMP 16、PMU 8 计数器、debug DM | in-scope |
| 总线 | ACE-lite master，读/写各 8 outstanding、4-bit ID | in-scope |
| 片级一致性 | snoop/DVM/跨簇 ACE 由 cluster CIU 承担，core 只保证 ACE-lite 与 RVWMO | out-of-scope |
| PCIe/NoC/PHY | SoC 互连与物理层，不在本 IP | out-of-scope |
| DFT 实现 | 不插入 scan/MBIST/边界扫描；只保证 RTL 无组合环、无不可控时钟 | out-of-scope |
| GUI/生成器/软件栈 | 交付工具链与 bare-metal 验证，不交付 GUI、生成器、驱动或 BSP | out-of-scope |

> 边界口径：`architecture.md` §3 总线行已同口径写成「核级 ACE-lite（AXI 可配），8 outstanding/ID；
> 完整 ACE 由 cluster CIU 提供」，与本需求一致——核级契约是 ACE-lite，完整 ACE 一致性归 cluster
> 交付。原开放项 O-04（该口径缺口）已关闭，见 §6.2。

## 2 ISA 与特权裁剪

### 2.1 状态定义

`supported` = 默认配置实现并进入合规验证，`misa` 对应位置 1；`supported-but-default-off` = 已实现并进入合规验证集合、但**没有独立 `misa` 位**，默认配置由编译参数关闭，关闭时该扩展编码按非法指令（cause 2）处理，且不影响其所属基础位（**当前无实例**：`Zc*` 与 `V` 均已于 2026-12-04 改为默认开启，归 `supported`）；`gated` = 代码存在但由宏/里程碑门控，默认关闭且关闭时指令非法、`misa` 位为 0；`not-supported` = 不实现，访问触发 illegal instruction、`misa` 位为 0。

### 2.2 扩展与特权逐项状态

| 类别 | 项 | 状态 | 里程碑 | 说明 |
|---|---|---|---|---|
| 基础 | RV64I + Zicsr + Zifencei + Zicntr | supported | M1 | 64-bit 整数、CSR、`fence.i`、计数器 |
| 整数/原子 | M + A | supported | M2 | MUL/MULH/DIV/REM；LR/SC、AMO（含 AQ/RL） |
| 浮点 | F + D | supported | M2 | 单/双精度、FMA、异常标志 |
| 浮点 | Zfh（含 Zfhmin，binary16） | supported | M2 | 决策 5-03：`ENABLE_ZFH=1` 默认开启；复用 F 单元数据通路，`flh/fsh`、搬运/转换、`fadd.h`…`fsqrt.h`、比较/分类、`fflags` |
| 压缩 | C | supported | M2 | 16-bit 指令，译码期展开 |
| 位操作 | Zba + Zbb + Zbc + Zbs | supported | M2 | `sh*add`、`clz/cpop/rol`、`clmul`、`bset/bext` |
| 计数器 | Zihpm | supported | M2 | 8 个 programmable HPM counter |
| 压缩 | Zc*（Zca/Zcb/Zcd 已实现；Zcf/Zcmp/Zcmt 不实现） | supported（默认开启） | M3 | 参数 `ENABLE_ZC=1`（默认）；置 0 时 Zcb 编码按非法指令（cause 2）处理，`misa.C` 不受影响 |
| 分页 | Sv39 | supported | M2 | 39-bit VA，3 级页表 |
| 分页 | Sv48 | gated | M2 | 宏 `OPENPIF_SV48`，需 `PA_W=48`，默认关闭 |
| 分页 | Svnapot + Svpbmt + Svinval | supported | M2 | NAPOT PTE、PBMT 透传、`sinval.vma` 家族 |
| 保护 | PMP 16 项（8/32/64 可配）+ ePMP | supported | M2 | NA4/NAPOT/TOR，lock 语义 |
| 特权 | M/S/U | supported | M2 | 三态切换、delegation、`sret/mret` |
| 调试 | Debug 0.13.2 DM | supported | M3 | halt/resume、abstract command、program buffer、单步 |
| 缓存维护 | Zicbom + Zicboz | supported | M3 | `cbo.clean/flush/inval/zero`，与 CMO 共引擎 |
| 虚拟化 | H（hypervisor） | gated | M3 | M1/M2 不实现；开启前 `misa.H=0` |
| 矢量 | V（RVV 1.0，VLEN=128） | supported（默认开启） | M4 | as-built `ENABLE_RVV=1`（2026-12-04 决策 1-02），LMUL 1–8、ELEN=64；vset 族与数据通路已落地 `@spec-ref rtl/common/openpif_params_pkg.sv:219-249` |
| 厂商 | XThead 子集 + `cpx0..10` 接口 | 子集 supported / `cpx` **not-implemented** | M4 | 6 子集已实现（`th.*` 24 条助记符），`misa.X=0`；CPX0–CPX10（custom-1）保持非法 `@spec-ref rtl/decode/openpif_decode_pkg.sv:2152-2158`、`@spec-ref rtl/common/openpif_params_pkg.sv:303-312` |

### 2.2.1 高性能指令集默认档（MUST，禁止保守裁剪）

性能目标 **SC-1-17（asm10 CoreMark/MHz ≥7.2）** 依赖高性能指令集，**默认配置 MUST 开启**：`F/D`（RV64GC）、
`Zba/Zbb/Zbc/Zbs`（B）、`Zicond`（条件运算，减少分支）、`Zicbom/Zicboz`（缓存块维护/清零）、
`Zicntr/Zihpm`；`Zfh`（半精度，决策 5-03）默认开启但不参与性能门。仅允许门控 `H`（M3）、`V`（M4）与厂商扩展；`Zc*`（代码密度，M3）按 §2.1 的
默认开启（`ENABLE_ZC=1`，不影响 `misa.C`）；
不得以面积/功耗为由关闭 F/D/B/Zicond/Zicbo*。验证要求：至少一组基准用
`-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei` 编译并在 RTL 上跑通，证明扩展真实可用。

### 2.3 明确 not-supported

| 项 | 理由 |
|---|---|
| RV32I/RV32E、RV64E | 产品定位 64-bit，不做 32-bit 数据通路 |
| Sv57、Sv64 | 不投入更多 page walk 级数；PA 上限 48 |
| H（M1/M2 阶段） | 虚拟化按 M3 门控；之前 `misa.H=0`、H 指令非法 |
| Q、N、Sstc/Sscof、Zvk*/Zvbc | 未列入基线；相关 CSR/指令访问非法 |

### 2.4 `misa` 纪律与系统可见面

`misa` 复位值由**实际使能集合**推导，不照抄参考手册，且**只有基础位、没有子扩展伪位**：
`misa.B`（bit 1，单一基础位）在 RV64 下表示 B 的并集，仅当 Zba/Zbb/Zbc/Zbs 四个子扩展全部实现时
置 1；RTL 只在 bit1 写 1（注释 `// B: Zba|Zbb|Zbc|Zbs`），不写任何 `misa.Zb*` 伪位。V/H/X 位与门控宏
同生共死；`Zc*` 没有 `misa` 位（其状态见 §2.1）。任何「声明支持但译码非法」的组合视为需求缺陷。

CSR 面覆盖 `mstatus/misa/mtvec/mepc/mcause/mtval/medeleg/mideleg/mie/mip/mcounteren/
mcountinhibit/mhpmcounter*/mhpmevent*`、`satp`、`pmpcfg*/pmpaddr*`、debug CSRs，以及 S 态
对应寄存器。中断输入为 M/S 各外部/软件/计时器共 6 根；CLINT/PLIC 属 cluster/SoC。

### 2.5 厂商工具链兼容面

| 项 | 兼容范围 | 依据 / 证据 |
|---|---|---|
| 工具链版本 | 厂商 A V2.8.1（大写 X 目录）：GCC 10.4.0、binutils 2.35、newlib 3.2.0 | 实测 `--version`；`temp/deleted/20261203-refdocs/reports/research/toolchain/vendor-a-flow.md` §2.1/§3（归档稿） |
| 默认 multilib | `rv64imafdc/lp64d`（V2.8.1 默认 `-march=rv64gc_zfh_xtheadc`，其 libc 内实测无 `th.*`、无 zfh 指令，故 `rv64imafdc` 硬件可直接运行） | `utils/toolchain_check.sh` `default_rv64imafdc` case；libc.a 反汇编扫描 |
| 高性能档 | `rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d`（默认开启，见 §2.2.1） | `utils/toolchain_check.sh` `hp_default_on` case |
| 裸机/ Linux | 裸机 newlib 流程（`-nostartfiles` + 链接脚本）为 M1–M3 门禁；glibc/Linux 用户态在 M4 后按 `riscv64-unknown-linux-gnu-` 另验 | R-12 |
| `-mcpu=c920/c920v2` | **不兼容**（选中 RVV 0.7.1 / RVV 1.0 镜像）；M4 前 MUST 用显式 `-march`，避免链接到带 V 的 `libc.a`/`libgcc.a` | 调研文档 §2.2/§3 |
| Zfh（binary16） | **M2 支持（已实现，决策 5-03）**：`ENABLE_ZFH=1`，含 Zfhmin 与全部 half 算术（含 FMA/除/开方、5 种舍入、fflags、NaN-box、fclass 10 类）；`-march=..._zfh` 的 `_Float16` 可直接运行 | 单测 18 组（含 65536 全模式穷举）；`tests/zfh/run.sh` E2E checksum `0x2323c11de328a5b4`；`utils/toolchain_check.sh` 第三 case |
| F/D 的 libc 路径 | **工具链默认 multilib 的 newlib 用 F/D 编译**；ISS 当前只实现 Zfh + H/S/D 转换，F/D 算术按 cause 2 trap（ISS-GAP，非 ISA bug）。因此 **M1–M3 的 ISS 兼容性只保证整数 + Zfh**；F/D 的兼容性由 RTL 实现后在同一矩阵门禁中验证（`printf("%f")`/`strtod`/`sqrt` 用例） | `utils/toolchain_check.sh` 的 F/D case（预期红直到 ISS/RTL 实现 F/D）；O-08 |
| XTheadC（`xtheadc`） | **不在 M1–M3 实现**；默认 libc 实测 0 条 `th.*`，显式 `-march` 工程可运行；xtheadc intrinsic 会触发 illegal（cause 2）。需要时按 `X-NN` 单独立项 | `utils/toolchain_check.sh`；O-07 |
| XIE（`th.ext`/`th.lwuia`/`th.mveqz`…） | M1–M3 not-supported；V2.8.1 也不能汇编，需要 `.insn` 或 V3.0.1 | 调研文档 §2.5/§3 第 4 条 |

## 3 性能目标双轴

### 3.1 口径与公式

性能以 `plan/goal.md` 的 CoreMark 归一化分数为唯一判据，不使用 DMIPS 或厂商标称值：
`score = ITERS × 1e6 / cycles_total = 1e6 / C`，`IPC = N / C`，故 `score = 1e6 × IPC / N`。
其中 `C = cycles_total / ITERS` 为每 iteration 周期数，`N` 为每 iteration 动态退休指令数；
score 只对 `C` 敏感，`ITERS` 必须在模型与 RTL 两侧取相同值。

### 3.2 `N`、IPC 与 cycles 下限

`N` 是逐 ELF 的常量，不能跨 ELF 借用：**F-ELF** `N = 337,123`（功能基线 + openpiflike 校准，**VERIFIED**：
由 CoreMark 运行的 `g_stop_instret - g_start_instret` 实测，CRC 为 crclist `0xe714`、crcmatrix `0x1fd7`、
crcstate `0x8e3a`，报告 `Correct operation validated`。旧值 275,907 来自有译码缺陷且 CRC 失败的运行，
已废弃）；**asm10 评分 ELF** `N = 211,694`（当前 SC-1-17 判据；`logs/perf/rtl/asm10-main-20261206/coremark.json`：
i10 retired 2,116,940，CRC ok，SHA256 a48a8b01…，**VERIFIED**）；**S-ELF（历史）** `N = 295,737`
（旧 SC-1-11/决策 10 口径，已随 SC-1-11 waived，仅作历史对照）。换 ELF 必须重新基线化，不得沿用旧 `N` 报分。

| 量 | 要求 | 推导 |
|---|---|---|
| CoreMark/MHz（唯一硬门，SC-1-17 / 2026-12-06 用户裁决） | ≥ 7.2 | `plan/goal.md`、`SC-1-17`；asm10 ELF |
| IPC（asm10 当前评分口径） | ≥ 1.5242 | `7.2 × 211,694 / 1e6 = 1.52420` |
| cycles/iteration（asm10） | ≤ 138,889 | `1e6 / 7.2 = 138,888.9`（与 `N` 无关） |
| i10 cycles（asm10） | ≤ 1,388,889 | `10 × 138,888.9`；`SC-1-17` check_cmd |
| 每 iteration 时间 @2.5 GHz（目标，2026-12-03） | ≤ 55.56 µs | `138,889 / 2.5e9 = 55.56 µs`；legacy 1.5 GHz 档历史、2.0 GHz 里程碑另算 |

只有**一个**性能硬门：`SC-1-17`（asm10 `score ≥ 7.2`，i10 `cycles ≤ 1,388,889`，CRC ok，ELF SHA256 固定）。
legacy S-ELF `score ≥ 9.0` / `SC-1-11` 已 waived，不得作为交付门或与 asm10 分数混用；F-ELF 只作
`openpiflike` 校准锚点（`7.2 ±10 %`），不计分、不设 IPC 门槛。6-wide 峰值 IPC = 6（决策 8：
`CORE_WIDTH=6`、`RETIRE_W=6`），7.2 门对应 `1.5242 / 6 = 25.4%` 的峰值利用率；口径变化时按
`score = 1e6 × IPC / N` 重算 IPC 与该百分比。

### 3.2.1 ELF 职责（当前评分必须用 asm10 ELF）

| ELF | 用途 | toolchain / flags | `N` | 证据 |
|---|---|---|---|---|
| `F-ELF` | 功能基线、CRC 回归、模型退休数对齐，**以及 openpiflike 校准（与 OpenPif 公开 7.2 同口径）** | 厂商 A GCC 10.4.0，`-march=rv64imac_zicsr_zifencei -mabi=lp64 -O2 -funroll-all-loops -finline-functions` | 337,123（VERIFIED） | `logs/iss/latest_coremark_iss.json` |
| **`asm10` 评分 ELF（当前唯一 SC-1-17 判据）** | CoreMark 性能硬门与交付性能签字 | `-march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O3 -static -funroll-all-loops -finline-limit=500 -fno-schedule-insns` | 211,694（VERIFIED，i10 retired 2,116,940） | `testbenchs/coremark-asm10/coremark-10.elf`，SHA256 `a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0`；证据 `logs/perf/rtl/asm10-main-20261206/coremark.json` |
| `S-ELF`（历史） | 旧决策 10 评分口径（**SC-1-11 已 waived**），仅作历史对照，不得与 asm10 混用 | 厂商 A GCC 10.4.0，`-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -O2 -funroll-all-loops -finline-functions` | 295,737（VERIFIED） | SHA256 `7a2ef842…da0a643`，`logs/iss/latest_coremark_hp_iss.json` |

规则：**当前产品性能门只有一个**——`SC-1-17`：`asm10` ELF `score ≥ 7.2`（i10 `cycles ≤ 1,388,889`，CRC ok，
`elf_sha256` 必须等于上表完整值）。`openpiflike` 的 `7.2 ±10 %` 是**模型校准锚点**，MUST 用 F-ELF，不是产品门、
不计分；S-ELF/9.0 是已 waived 的历史口径；不同 ELF 的 `N`/分数不可比或混用。
证据 `coremark.json` MUST 携带 `elf_sha256`、`isa`、`cflags`、`iters`、`crc_ok`、`cycles`；SC-1-17 同时校验
ELF SHA256、i10 cycles、CRC 与 iters≥10。ELF 未通过 CRC 前，任何分数不得引用。

宽度不是可调项：`D-13` 的"宽度只定一次"已由决策 8 收口为 6-wide；模型未达标时按
`verification_plan.md` §4.4 的顺序迭代（BPU → 前端 → LSU），不得回退 4-wide，也不得用
调低 `MISPREDICT_PENALTY` 的方式凑分——该参数现由 `F1..F4` 前端深度导出（§3.3）。

### 3.3 频率轴（目标 2.5 GHz；signoff SDC / PT 标准）

频率目标按**用户 2026-12-03 裁定**取 **2.5 GHz / 400 ps**（`required_D ≈ 328.5 ps`），配 14 级流水时序预算；legacy 1.5 GHz 档（决策 15-01，历史）与 2.0 GHz（中间里程碑）仅作对照
（`timing_n6.md`：legacy 1.5 GHz 档下现结构 block 级 derate 后 1.54–1.55 GHz，`issue_select` 0.50 GHz、`rename_alloc` 0.51 GHz，差 2× 以上，属结构问题；2.5 GHz 差量≈267 ps，见 `plan/ongoing/timing_2p5g.md`）。

**时序 signoff 标准（2026-12-19 固化，唯一执行口径；细节以 SDC/脚本为准）**：
- **约束源**：`designs/sdc/openpif_core_signoff_0p4.sdc`；`sdc_period=0.400 ns`（2.5 GHz），`sdc_corner ∈ {tt,ss,ss_lv,ff,ff_hv}`，库映射按 `utils/sta/n6_corners.tcl`、PT 驱动 `synth/hier/pt_hier_sta.tcl` / `utils/synth/hier_signoff.sh`。
- **Corner / 不确定度（SDC §0/§4，setup / hold）**：
  - `tt` 0.75 V / 25 °C typical（QoR / 常规对照）：setup 50 ps / hold 30 ps；
  - `ss` 0.675 V / -40 °C cworst（**setup 主签核**）：setup 55 ps / hold 25 ps；
  - `ss_lv` 0.585 V / 125 °C cworst（**setup 额外低压高温档**）：setup 60 ps / hold 20 ps；
  - `ff` 0.825 V / -40 °C cbest（**hold 主签核**）：setup 45 ps / hold 40 ps；
  - `ff_hv` 0.935 V / 0 °C cbest（**额外 hold 最紧档**）：setup 40 ps / hold 45 ps。
  IO 约束 in 30 / out 40 ps、input min 5 ps；`clk<->sys_clk` 同相残余 10 ps。PDK 无 AOCV/POCV/LVF 表 ⇒ OCV 已折进 uncertainty，`sdc_derate_setup/hold` 默认 0；若下游启用 derate，`sdc_unc_ocv` MUST 置 0 避免重复计入，且 derate 开关 MUST 进证据。
- **Leaf/block 门**：各 block DC 综合无 Error、`dc_qor.json valid=true`，适用组 `IN2OUT/IN2REG/REG2OUT/clk` 均 `WNS ≥ 0 / TNS = 0 / viol = 0`；pre-layout block-only 结果只用于定位，不是 final signoff。
- **Top/glue/PT 门**：`utils/synth/hier_signoff.sh --corners "ss ss_lv ff ff_hv"`（`tt` 可作 QoR 对照）必须覆盖 setup 主/额外角 `ss`、`ss_lv` 与 hold 主/额外角 `ff`、`ff_hv`；每角 `logs/synth/hier/sta-*/<corner>/summary.tsv` 四组 `in2reg/reg2reg/reg2out/in2out` 均 `WNS ≥ 0 / TNS = 0 / viol_endpoints = 0`，`PT_EXIT=0`，`PT_SUMMARY` 中 `hold_viol=0`，且 `check_timing.rpt` 无真实逻辑的 unconstrained endpoint/port、no-clock 或 loop 违例（SRAM 黑盒引脚必须单列判读，不得算作通过）；`violators.rpt` 无非黑盒违例。
- **预布局边界与 SRAM caveat**：DC pre-layout 与 PT 层级网表均无 SPEF/版图寄生，**不得作为 final foundry signoff**，不得自动 `false_path`；当前 SRAM 阵列在综合/STA 中为 `openpif_sram_*` blackbox/dummy 视图（无真宏 `.db/.lib` 时序弧，SDC `sdc_sram_dont_touch=1`），其黑盒输入脚负 slack 不是签核违例，但 **SRAM 读侧时序只有在接入真实 N6 SRAM 宏库后才成立**（写侧由库 setup 检查覆盖）；全角 PT 证据、真宏时序与绝对 PPA 未闭环前保持 OPEN（O-03），不得宣称全 foundry signoff。
- **证据绑定**：commit + `rtl_fingerprint` + frozen netlist + SDC sha256 + PT 库/corner + 完整 `summary.tsv`/`pt.log`/`check_timing.rpt`/`violators.rpt`；瞬态 SSH/LSF/load/collect 失败按 `INFRA_BLOCKED`/`COLLECT_INCOMPLETE` 处理，不作 RTL/QoR 失败。
- **工程回归 guard（服务 SC-1-10/SC-1-17，不新增 SC）**：候选 1-iter 代理 MUST exact `default 151534 / timing 161327`、CRC ok 且绑定同 worktree/commit `rtl_fingerprint`，无 CPI 回退。

| 项 | 目标 | 状态 |
|---|---|---|
| 典型频率 | **2.5 GHz（2026-12-03 用户裁定，`required_D ≈ 328.5 ps`）**，`tt` 0.75 V/25 °C 作 QoR/常规对照，暂不计 SRAM 宏；legacy 1.5 GHz 档：N6 block 级 derate 首轮 1.54–1.55 GHz（历史） | 目标 + 当前 0.400 ns signoff SDC 已定义；块级收敛按 gate 执行 |
| signoff 频率 | `openpif_core_signoff_0p4.sdc` 0.400 ns；五角定义 `tt/ss/ss_lv/ff/ff_hv`，setup 主/额外=`ss`/`ss_lv`、hold 主/额外=`ff`/`ff_hv`；PT 四组 `summary.tsv` + `PT_EXIT=0` + `hold_viol=0` + `check_timing` 审查；全角证据/真 SRAM 宏/绝对 PPA 待闭环（OPEN O-03） | 标准已定义；closure UNVERIFIED |
| 流水级数与预算 | 14 级 `F1..W1`；**2.5 GHz → 400 ps**（`required_D ≈ 328.5 ps` = 400 − 50 uncertainty − 21.5 库 setup；组合约 336 ps 按 0.84 比例 INFERRED）；legacy 1.5 GHz 档 → 667 ps（组合约 560 ps）、1.8 GHz → 556 ps、2.0 GHz → 500 ps（历史/里程碑档） | 级数与 `openpif_params_pkg.sv`/`architecture.md` §3 一致；时序预算按 signoff SDC 执行 |
| 关键级 | `R1`（RAT/freelist）、`I1`（8 端口 IQ 选择）、`I2`（PRF 读 + bypass） | `microarch/interface.md` §6 |
| 分支惩罚 | **5 拍**（as-built `MISPREDICT_PENALTY=5`）| `@spec-ref rtl/common/openpif_params_pkg.sv:41` |

as-built 口径：`E1` 末重定向、目标在 p50=4 / p90=5 拍内进入 `E1` 发射（RTL 参数注释的实测分布）。
0.2.0 及以前「10 拍 = F1..I2 十级结构算式」已过时：交付 RTL 压掉了 `F3→ibuf` 直写、`ibuf` 写→读直通
与 `D1/D2` 合并三拍，前端深度不再是 4 级。penalty 由 `R-FE-01`（`verification_plan.md` §2.1）逐级计数核对；
任何改动仍须以 RTL 实测分布为准，不得按旧结构算式改回 10。

产品能力按 **IPC × frequency** 表述：SC-1-17 7.2 分（asm10 `IPC ≥ 1.5242`）在 **2.5 GHz 目标（2026-12-03）** 下
对应 `1.5242 × 2.5 = 3.81 G inst/s`；legacy S-ELF 9.0/1.5 GHz 档（历史、SC-1-11 waived）仅作对照。
频率跌破 2.5 GHz 必须用更高 IPC 补回 SC-1-17 周期门（`cycles ≤ 1,388,889`；或按 ST9 报，不得静默降档）。

### 3.4 SPECint 定性目标与测量条件

SPECint 只作架构取向，不作签字指标：要求同频单线程 SPECint 能力不低于 OpenPif 档 4-wide
乱序核，且不出现「为 CoreMark 牺牲通用整数/访存」的结构性退化。因无授权 benchmark 与
可信硅前模型，本基线**不写 SPECint 数值**，也不以估算值对外承诺。

测量条件：同一 ELF、`ITERS`、内存配置、toolchain 与 flags；报告附编译器版本、flags、ELF SHA256 与 CRC；禁止改 flags/跳过指令/缩小工作集/按 benchmark 特判，模型与 RTL 必须同 ELF（§5 R-11）。

## 4 PPA 预算

所有数字为**预算（target）**，不是签核值：本地无 PDK、无 DC，方法见 §4.1，不确定度按
±35%–40% 记录，待 DC/PD 报告回填（§6 O-03）。

### 4.1 面积预算（core excluding L2）

密度假设：N6 HD SRAM bitcell 0.027 µm²/bit（vendor 数据待取，暂按 ASSUMPTION）（1 MB = 8.39 Mbit → 0.226 mm² 阵列），
取 **0.6 mm²/MB** 作为含外围、ECC、冗余与高速化的单端口口径（约 2.65× 裸阵列）。L1 因
双端口/双 bank、tag、parity 再乘 2.0；L2 因 16-way tag、ECC、sliced bank 乘 1.4。

| 项 | 估算 (mm²) | 预算上限 (mm²) | 方法 |
|---|---|---|---|
| L1I + L1D 128 KB | 0.15 | 0.17 | `0.125 MB × 0.6 × 2.0 = 0.150` |
| BPU（~120 Kb + 比较逻辑 + loop buffer 512 B） | 0.15 | 0.15 | SRAM/CAM 6× 阵列密度 + 逻辑；较 64 uop 版 +0.037，TAGE 12→4 表 −0.025（`0.17 − 0.025 = 0.145`，表内向上圆整到 0.15） |
| int/fp PRF（288 + 160 项 × 64-bit，6 读/8 写口） | 0.14 | 0.11 | 多端口 flop 阵列 + bypass mux；端口 12→14 计 `0.14 = (0.10+0.04)` |
| ROB 256 / IQ 264 / LQ 128 + SQ 96 / rename | 0.75 | 0.36 | 逐项 flop + age matrix；IQ 128→264 计 +0.237、LSQ 21,024→42,048 b 计 +0.190、ROB 项宽 233→234 b 计 +0.001，合计 `0.32 + 0.428 ≈ 0.75` |
| 执行单元（ALU×3、MUL/DIV、FPU、AGU×2） | 1.00 | 1.12 | 数据通路位宽 × 单元数 |
| MMU/PTW/PMP | 0.27 | 0.30 | TLB CAM + 2 walker + 16 PMP |
| 系统与总线（CSR/PMU/debug/ACE-lite） | 0.31 | 0.35 | 寄存器表 + 8+8 outstanding |
| 时钟树/ICG/胶合 | 0.40 | 0.44 | 动态的 25% + CTS/buffer 预留 |
| **合计（excl. L2）** | **3.17** | **3.55（target，决策 13-01）/ 4.00（hard cap）** | 估算和 `0.15+0.15+0.14+0.75+1.00+0.27+0.31+0.40 = 3.17`；上限和 `0.17+0.15+0.11+0.36+1.12+0.30+0.35+0.44 = 3.00`；target 3.55 比上限和多留 0.55 |

三条各有来源，互不替代：**点估计 3.17 mm²** 是 8 项估算逐行相加（`0.15+0.15 = 0.30`、
`+0.14 = 0.44`、`+0.75 = 1.19`、`+1.00 = 2.19`、`+0.27 = 2.46`、`+0.31 = 2.77`、`+0.40 = 3.17`；
BPU 行的 0.15 由 `0.17 − 0.025`（TAGE 12→4 表）向上圆整而来）；
**8 项预算上限之和 = 3.00 mm²**（`0.17+0.15 = 0.32`、`+0.11 = 0.43`、`+0.36 = 0.79`、`+1.12 = 1.91`、
`+0.30 = 2.21`、`+0.35 = 2.56`、`+0.44 = 3.00`）；**core-excl-L2 target = 3.55 mm²**
（`requirements` 交付预算，由**用户决策 13-01** 定于 2026-11-18，前值 3.20 由 9-01 定）。
target 比 8 项上限之和高 `3.55 − 3.00 = 0.55 mm²`，这 0.55 是**给的余量**：
13-01 的裁决理由是本轮 6-wide 队列（IQ 128/96、LQ 128/SQ 96、loop buffer 512 B）与预测器重构，
以及 `area_power.md` 的 bottom-up 3.448 已超 9-01 的 3.20。逐项上限仍逐字保持上表数值、仍加起来
3.00，**3.55 不能由任何上限反推**；**不得**把"上调 target"读成"重算上限"或"提高密度假设"。
**hard cap 4.00 mm² / L2 1.00–3.50 mm² / TDP 5 W 均不变**。余量：对 cap，点估计
`4.00 − 3.17 = 0.83 mm²`（20.8%）、按 target `3.55 − 3.17 = 0.38 mm²`（10.7%）。

结构加宽（决策 8 的 6-wide + 本轮 IQ/LSQ/loop buffer 扩窗）的增量都能追溯到参数包与
`area_power.md` §2：

| 增量来源 | 参数（`openpif_params_pkg.sv`） | 位/端口增量 | 本节计费 |
|---|---|---|---|
| IQ 条目 | `IQ_INT=128`（原 64；ALU 48 / MUL-DIV 16 / BR 64）、`IQ_FP=40`（原 32）、`IQ_MEM=96`（原 32） | 项数 128 → 264，`+136×203 = 27,608 b`（每项 203 b，见 `microarch/backend.md` §3.2） | `+0.236 mm²`（IQ 行 0.222 → 0.458，按 `area_power.md` §2 整行等比） |
| LQ / SQ | `LQ_ENTRIES=128`（原 64）、`SQ_ENTRIES=96`（原 48） | `+64×192 + 48×182 = +21,024 b`（`memory.md` §3 逐项 192/182 b） | `+0.190 mm²` |
| loop buffer | `LOOP_BUF_BYTES=512` / `LOOP_BUF_UOPS=128`（原 64 uop） | `+64×198 = +12,672 b` | `+0.037 mm²`（计入 BPU 行 0.13→0.17） |
| PRF 端口 | `ISSUE_PORTS=8` ⇒ 8 写口；`CORE_WIDTH=6` ⇒ 6 读口 | 端口总数 12（6W+6R）→ 14（8W+6R），`14/12 = 1.167` | `+0.04 mm²`（0.10→0.14） |

增量合计 `0.236 + 0.190 + 0.037 + 0.04 = 0.503 mm²`，再减 4 表预测器 0.025（计入 BPU 行），
点估计从 2.68 升到 **3.17 mm²**（`2.68 + 0.503 − 0.025 = 3.158`，表内按 0.15 的 BPU 行取 3.17）。
逐项上限在加宽时**没有**跟着上调（8 项仍合计 3.00）：**9-01** 先把 core target 定为
3.20 mm²、**13-01** 再上调到 3.55 mm²，上限表本身始终不改——否则宽度决策就变成了自动扩上限。
**注意上表 ROB/IQ/LSQ 行的 0.75 已超过其逐项上限 0.36**：这是加宽的既定代价，按 §3 的规则不能靠
"某项还没超 cap"掩盖，判定以 bottom-up 为准。

target 与 bottom-up 在 13-01 之后**重新对上**：`area_power.md` 的逐结构 bottom-up 给出 core 含 L1
**3.448 mm²**（`3.394`（各行 logic）+ `0.054`（SRAM），已含 TAGE 12→4 表的 −0.025），占 target 3.55 的
`3.448/3.55 = 97.1%`（余 0.102 mm²），比点估计 3.17 高 0.278。判定分开写：

| 判定 | 数字 | 结论 |
|---|---|---|
| 点估计 vs target | `3.17 / 3.55 = 89.3%` | PASS（余 0.38 mm²） |
| bottom-up vs target | `3.448 / 3.55 = 97.1%` | **PASS**（余 `3.55 − 3.448 = 0.102 mm²`，2.9%） |
| bottom-up vs hard cap | `3.448 / 4.00 = 86.2%` | PASS（余 `4.00 − 3.448 = 0.552 mm²`，13.8%） |
| core + L2 vs target 之和 | `4.426 / 4.55 = 97.3%` | PASS（余 0.124 mm²） |

`SC-1-13` 的 `check_cmd` 只判 `core_excl_l2_mm2 ≤ 4.0`、`l2_mm2 ≤ 3.5`、`tdp_w ≤ 5`，本来就不判 target，
13-01 **不改这条**——target 侧的结论由本节与 `area_power.md` §3 共同承担。13-01 关掉了此前"target
不成立"的缺口：不再需要按 `area_power.md` §5.3 砍本轮窗口，也不需要 `plan/goal.tsv` 记 waiver。
**但余量 0.102 mm² 只是 target 的 2.9%**，小于 ±35% 的估算误差带：`area_power.md` §2 记录的
**前端 64 B/14 级增量（+0.03–0.05 mm²，INFERRED）尚未计入 bottom-up**，计入后 core 3.478–3.498
（98.0–98.5%），余量收窄到 **0.052–0.072 mm²**——仍 PASS，但若回填值 >0.102 mm²，target 再次失守，
须按 §5.3 砍配或回 13-01 重议，不得自行再抬。

本节只有这一个 target：`area_power.md` 与 `plan/done/20261118-phase1_microarch_plan.md` 的「面积天花板」行
引用的「目标 3.55」即此值（决策 13-01；历史 3.20 见 9-01）；点估计 3.17 不得被当作 target，
target 也不得被当作估算。

若按 10 mm²/MB 的极保守口算，128 KB = `0.125 MB × 10 = 1.25 mm²`，点估计变
`3.17 − 0.15 + 1.25 = 4.27 mm²`：**同时超 hard cap 4.00（超 0.27）与 target 3.55（超 0.72）**。
本预算不采用该口径，因为其与 0.027 µm²/bit 的 N6 bitcell 密度假设不符。
全部估算 ±35%。
`area_power.md` 的逐结构 bottom-up 里 L2 为 0.451 mm²（bitcell 口径）；两表分组不同（本节 L1 记
0.15，bottom-up 的 L1I+L1D 记 `0.077 + 0.095 = 0.172`），逐项对账见 `area_power.md` §3。前端
从 32 B 到 64 B（4 bank）、12→14 级的面积增量本轮**未单独计**，由 `microarch/frontend.md` owner 回填
（`area_power.md` §2 记为待补项，初估 +0.03–0.05 mm²，INFERRED）；它是当前 0.102 mm² 余量的最大
威胁（计入后余 0.052–0.072），但不改变 PASS 的符号。

L2 独立核算，不占 core 4.0 mm²：1 MB 阵列 0.60 + tag/ECC/repair 0.24 + 逻辑/仲裁 0.16
≈ **1.00 mm²**（预算上限 1.00，硬上限 **3.5 mm²**）。3.5 mm² 只覆盖 1 MB 默认配置；
8 MB 选项约 4.8 mm² 阵列，超出上限，需单独批准。

### 4.2 功耗预算

| 项 | 预算 (W) | 方法/假设 |
|---|---|---|
| 核心逻辑 + 时钟树 | 3.80 | 0.75 V、**legacy 1.5 GHz 名义（决策 15-01，历史档）**、典型 activity；14 级 + 8 写口/6 读口（6-wide） |
| L1 阵列动态 | 0.45 | 每拍 2 load + 2 store 发射、取指 64 B/拍 |
| 漏电 | 0.75 | ≤15% TDP，TT/25 °C |
| **TDP** | **5.00** | legacy 1.5 GHz 名义（历史档）、单核、不含 L2；目标 2.5 GHz 下按 P∝f 的折算待重推（`plan/ongoing/timing_2p5g.md`），上限不随频率下调（`SC-1-13` 判据不变） |

结构加宽的功耗增量（`area_power.md` §4.1/§4.3）：IQ 条目 128→264、LQ/SQ 64/48→128/96、
loop buffer 64→128 uop、PRF 端口 12→14 使 bottom-up 从 1.497 W 升到 **1.823 W**，
按 `e_gate=0.25 µW/gate` 校准的保守值从 2.94 W 升到 **3.23 W**（两者均为 2.0 GHz 参考口径）。
两值都仍在「核心逻辑 + 时钟树 3.80 W」的分配内（1.823 − 0.08 漏电 = 1.743 W 对 3.80；3.23 对
`3.80 + 0.45 = 4.25`），故 TDP 5.00 W 与三项分配都不改，仅记录增量。`L1 阵列动态 0.45` 按 64 B/拍
取指复核：fetch 阵列读能量较 32 B/拍翻倍（约 +0.10 W），仍在 0.45 内。

**频率口径**：目标 **2.5 GHz / 400 ps（2026-12-03 用户裁定）**，本节数值全部是 **legacy 1.5 GHz 档（决策 15-01，历史）**，2.5 GHz 折算待重推（`plan/ongoing/timing_2p5g.md`）。折算假设是**动态功耗 ∝ f、时钟树功率随 f 等比、漏电近似恒定**，电压不动
（0.75 V）。legacy 1.5 GHz 档下 bottom-up `(1.823 − 0.08) × 1.5/2.0 + 0.08 = 1.387 W`；同模型校准到
0.25 µW/gate（`area_power.md` §4.3，动态+时钟 2.934 W）后 `2.934 × 0.75 + 0.30 = 2.50 W`。
**2.0 GHz 参考行（保守口径，对应 upside 目标）** 为 1.823 W / 3.23 W。两行都 ≤ TDP 5.00 W
（legacy 1.5 GHz 档：27.7% / 50.0%；2.0 GHz 里程碑：36.5% / 64.7%），即 **2.0 GHz 参考行本身也已 PASS**，
降频只增加余量、不改任何判定符号。但**不能**把 2.0 GHz 参考行当已取证事实引用（无 PDK/DC，§3.3，
`area_power.md` §4.4/§6 同一口径）。

L2 单独预算 ≤1.5 W（1 MB、双请求/拍）；矢量域关闭时不计。漏电在 SS/125 °C 按 2× 典型
估计（≤1.5 W），仅作封装/电源输入，不作签字值；全部数字 ±40%。

### 4.3 DVFS 域

| 域 | 电压范围 | 频率范围 | 内容 | 备注 |
|---|---|---|---|---|
| `VDD_CORE` | 0.60–0.85 V | 0.8–2.5 GHz（目标上限 2.5 GHz，2026-12-03 裁定；legacy 1.5 GHz 名义上限=决策 15-01，历史档） | 前端/后端/L1/BPU/系统 | 与 L2 可异步分频 |
| `VDD_L2` | 0.60–0.85 V | 0.8–2.5 GHz（同 core 目标上限；legacy 1.5 GHz 档为历史） | L2 阵列与逻辑 | 可低于 core 频率 |
| `VDD_VEC` | 0.65–0.85 V | 0.8–2.5 GHz（legacy 1.5 GHz 档为历史） | RVV 单元（M4 可选） | 关闭时域下电 |

域间为同源时钟分频，core 内部不引入异步跨域；`VDD_AO`（debug/always-on）固定 0.75 V，不随 DVFS 关闭。电压/频率对在无 PDK 条件下为设计目标。

## 5 可测量验收条款

每条在交付 tag 上必须为 pass，证据缺失等同 fail；R-01/R-02/R-05/R-11 不得静默降档
（ST9），确需 waiver 时按 X-NN 报。

| ID | 需求（可判定陈述） | 可测量检查 | 证据产物 | owner |
|---|---|---|---|---|
| R-01 | CoreMark/MHz ≥ 7.2 且结果正确（**SC-1-17**；asm10 ELF，`N = 211,694` ⇒ `IPC ≥ 1.5242`、i10 `cycles ≤ 1,388,889`、CRC ok；legacy S-ELF ≥9.0/SC-1-11 waived） | 同一 asm10 ELF 跑 `ITERS=10`，`score = ITERS×1e6/cycles ≥ 7.2`，CRC 通过、`total_errors=0`、ELF SHA256=`a48a8b01…`；`jq -e '.cycles<=1388889 and .iters>=10 and .crc_ok==true and .elf_sha256=="a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0"'` | `logs/perf/rtl/asm10-main-20261206/coremark.json` | PERF |
| R-02 | RV64GC + M/S/U 功能合规 | ACT4 `rv64i_m` MATCH ≥165；I/M/A/F/D/C 与特权态定向 FAIL=0；报告列未认证项 | `logs/act4/latest/report.html` | DV |
| R-03 | Sv39 与 Sv48 翻译正确 | 3/4 级 walk；4 KB/2 MB/1 GB 页；权限/ASID/global/`satp` 切换/`sfence.vma`；Sv48 用 `OPENPIF_SV48=1` 重编译跑同套 | `logs/sim/sv39/`、`logs/sim/sv48/` | MMU |
| R-04 | PMP 16 项在 M/S/U 生效 | NA4/NAPOT/TOR 边界；lock 后不可写；S/U 越权 fault；cache hit 与 PTW 每级过 PMP；ePMP | `logs/sim/pmp/` | SYS |
| R-05 | 异常与中断精确 | 全部已实现 cause；`mtval` 规则；delegation；vectored；M/S 外部/软件/计时器中断与 `WFI`；`mepc` 精确 | `logs/sim/trap/` | SYS |
| R-06 | PMU 计数与事件选择正确 | 8 个 programmable + `mcycle/minstret`；`mcountinhibit/mcounteren/scounteren`；溢出；定向循环与 ISS 偏差 = 0 | `logs/sim/pmu/` | SYS |
| R-07 | Debug 0.13.2 DM 可用 | JTAG DTM halt/resume；abstract command 读写 GPR/CSR；program buffer；单步；硬件断点 | `logs/debug/openocd.log` | SYS/DV |
| R-08 | Cache 维护语义正确 | `cbo.clean/flush/inval/zero`、`cva/civa/iva`、`fence.i`；回读与 cache 状态符合定义；非法 CMO 异常 | `logs/sim/cmo/` | MEM |
| R-09 | ACE-lite master 协议合规 | 握手/排序/4 KB 边界/`WLAST`/outstanding ≤8/ID 不复用；SVA + 随机压力 0 error、无 X/Z | `logs/sim/bus/` | BUS |
| R-10 | Verilator lint 干净 | lint 流程 errors=0；warning 分类入报告，无未豁免 latch/多驱动/位宽截断 | `logs/lint/latest/report.md` | DV |
| R-11 | RTL 与模型 cycles 一致（≤5% 通过；5–15% 校准；>15% 失效） | 同 ELF、同参数：`abs(cycles_rtl-cycles_model)/cycles_rtl ≤ 0.05` 通过；`5% < 偏差 ≤ 15%` 校准模型并逐窗口归因签字；`>15%` 判模型失效（`SC-1-14` 非零退出）；`jq -e '.within_band==true'` | `logs/rtl_model/latest/compare.json` | PERF |
| R-12 | 纯 RTL 启动 Linux 到 init | 无 ISS/行为模型辅助；UART 输出到 init，退出码 0，标记 `BOOT_LINUX_OK` | `logs/sim/linux_boot/uart.log` | DV/SW |
| R-13 | 厂商工具链兼容 | 厂商 A V2.8.1（GCC 10.4.0 / binutils 2.35 / newlib 3.2.0）构建的 CoreMark MUST 在 `rv64imafdc/lp64d` 与 `rv64gc_zba_zbb_zbc_zbs_zicond/lp64d` 两种 `-march` 下 `crc_ok=true`、`traps=0`；`-mcpu=c920v2`（含 V）在 M4 满足条件前不在兼容范围，用户程序 MUST 用显式 `-march`；XIE（`th.*`）不在 M1–M3 范围，需 `.insn` 或 V3.0.1 工具链时另立需求 | `bash utils/toolchain_check.sh`；`jq -e '.verdict=="PASS"' logs/toolchain/latest/report.json`（两 case 均 `crc_ok` 且 `traps==0`） | `logs/toolchain/latest/report.json` | SW |

判定细则：

1. R-01 的 cycles 取核内 `mcycle` 或 TB 周期计数，二者必须一致；R-03 的 Sv48 与 Sv39 共用页表生成器，只改级数与 `satp.MODE`。
2. R-11 偏差带（与 `verification_plan.md` §2.1/§4.2 同一条）：偏差 ≤5% 通过；`5% < 偏差 ≤ 15%` 校准模型并记 before/after；
   偏差 >15% 按 `architecture.md`
   §8 判模型失效，阻断签字。证据落 `logs/rtl_model/latest/compare.json`，须带 ELF SHA256、RTL git rev、参数配置哈希。

### 5.1 as-built 状态（RTL 为唯一事实源，2026-12-08）

需求**不删除**；下表只记录 `rtl/**` 当前实现状态与证据。`status: not-implemented` 的条目保留需求追溯，处置见 `plan/ongoing/doc_chain_gap.tsv`。

| ID | as-built 状态 | RTL 证据 |
|---|---|---|
| R-01 | **SC-1-17 target-met（asm10）**：i10 cycles=1,293,342、score=7.7319、CRC ok、ELF SHA a48a8b01…；legacy S-ELF 9.0 门已 waived；2.5 GHz 时序签核另按 §3.3 | `logs/perf/rtl/asm10-main-20261206/coremark.json` |
| R-02 | implemented：RV64IMAFDC+Zicsr/Zifencei/Zicntr/Zba/Zbb/Zbc/Zbs；ACT 结论以回归日志为准 | `@spec-ref rtl/common/openpif_params_pkg.sv:311-312` |
| R-03 | implemented：Sv39/Sv48 编译宏、4 KB/2 MB/1 GB、Svnapot 64 KiB | `@spec-ref rtl/mmu/openpif_mmu_pkg.sv:31-54` |
| R-04 | implemented：PMP 16 项、G=10、NA4 收敛 OFF、mseccfg/ePMP | `@spec-ref rtl/csr/openpif_pmp.sv:48,94-97` |
| R-05 | implemented：14 类同步异常 + 8 类中断、delegation/vectored/mtval | `@spec-ref rtl/csr/openpif_trap.sv:129-179` |
| R-06 | implemented（8 个 programmable，3..10）；`scountinhibit` 不存在 | `@spec-ref rtl/common/openpif_params_pkg.sv:280` |
| R-07 | **not-implemented（硬件断点部分）**：DM/ITR/PB/单步可用，`N_TRIG=4` 仅寄存器面、无 trigger 引擎 | `@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:414-420` |
| R-08 | implemented：`cbo.*` + `th.*cache.*` 18 条真实执行 | `@spec-ref rtl/decode/openpif_decode_pkg.sv:1449-1455` |
| R-09 | implemented：ACE-lite 128 bit、读/写各 8 outstanding、ID 4 bit | `@spec-ref rtl/common/openpif_params_pkg.sv:322,342-343` |
| R-10 | implemented：Verilator `errors=0`（本日 lint 319 文件） | `logs/lint/latest/report.md` |
| R-11 | target（模型/回归工作，非 RTL 能力） | `plan/goal.md` SC-1-14 |
| R-12 | target（Linux boot smoke，非 RTL 结构项） | `verification/` |
| R-13 | partial：整数/F/D/B 工具链 case 可跑；ISS F/D 与 XTheadC 仍 OPEN（O-08/O-07） | `utils/toolchain_check.sh` |

## 6 假设与开放项

### 6.1 假设

| ID | 假设 | 影响 | 状态 |
|---|---|---|---|
| A-01 | 本地无 PDK/DC；**<EDA_NODE> 有 TSMC N6 std cell/PDK/SRAM 库与 DC/PTX/ICC2，license 可达**；目标工艺固定为 N6 TT/0.75 V/25 °C，SRAM 宏时序暂不纳入 | 频率/面积/功耗以 N6 block 级测算为准 | 条件已具备（2026-11-18 盘点） |
| A-02 | 密度 0.027 µm²/bit、0.6 mm²/MB；功耗按 0.75 V 典型 activity | PPA 估算 ±35%–40% | 估算口径 |
| A-03 | CoreMark 使用固定 F-ELF（功能/校准，`N=337,123`）、固定 asm10 评分 ELF（`testbenchs/coremark-asm10/coremark-10.elf`，`N=211,694`，SHA256 `a48a8b01…`）；历史 S-ELF（`N=295,737`）仅对照；换 ELF/flags 必须重新基线化并更新 SHA256 | 分数可比、SC-1-17 周期门可复算 | F-ELF/asm10 VERIFIED；旧 S-ELF 历史 |
| A-04 | 核边界为 ACE-lite master；簇内一致性由 CIU 承担。as-built：CIU 模块存在（`rtl/ciu/`，目录 256×4）但 `openpif_cluster` **未例化**，每核为私有 L2；多核一致性属未实现项 | 接口与验证范围 | 部分不成立（`@spec-ref rtl/cluster/openpif_cluster.sv:122-162`） |
| A-05 | H 门控（RTL 未实现，`misa.H=0`）；V **默认开启**（`ENABLE_RVV=1`，2026-12-04 决策 1-02） | `misa` 与面积/验证矩阵 | as-built（`@spec-ref rtl/common/openpif_params_pkg.sv:303-312`） |
| A-06 | 面积口径不含 L2、pad、ESD、封装；历史无原厂 TB；本地无 PDK/DC（N6 DC/PT 在 `<EDA_NODE>`，见 A-01），冻结 QoR/PT 证据前全量 signoff 不可宣称 | 4.0 mm² 只比较 core；证据边界 | 见 O-01/O-02/O-03 |

### 6.2 开放项

状态口径：`OPEN` = 仍需或外部输入；`RESOLVED` = 已在文档内收口，保留行号以便追溯，不删行。

| ID | 开放项 | 影响 | 状态 / 处置 |
|---|---|---|---|
| O-01 | **RESOLVED（2026-12-08 用户裁决）**：原厂 official_tb 仅参考；自研等价回归（directed GATE_CASES 当前 22 例 + ACT act-elfs-v3 + legacy）作为 SC-1-03 判据 | 原厂 vendor_tb 19 条不再作为 blocking gap | 维持自研等价回归全绿；如采购原厂包仅作补充参考 |
| O-02 | DC/PT 已可在 `<EDA_NODE>` 运行；SC-1-10 全树 `compile` + 有效 `dc_qor.json`/`netlist.v` 证据仍待收口 | 面积/时序签核与 `dc_qor.json` 缺失（link 已过） | OPEN：完成全树/分层 compile + PT 签核并落 frozen 证据；禁止无证据宣称 signoff |
| O-03 | 频率/面积/功耗 signoff 流程与工艺档 | 2.5 GHz 五角 SDC（0.400 ns）+ block DC + hier/PT 门已定义；全角 PT 证据、真 N6 SRAM 宏时序与绝对 PPA 仍未闭环 | 部分收口：标准见 §3.3/`designs/sdc/openpif_core_signoff_0p4.sdc`/`utils/sta/n6_corners.tcl`；全角 closure/PPA 回填仍 OPEN，不得宣称全 foundry signoff |
| O-04 | **RESOLVED**：原记缺口为「§2 未列 Zbc、未写 H 的 M3、§4 写 ACE、§6/§8 仍写 `N` UNKNOWN/`I≈350k`」。四项已全部对齐：Zbc 已列（`architecture.md:63`）、H 已写 M3 门控（`:72`）、`misa.B` 已写成单一基础位且无 `misa.Zb*` 伪位（`:75-77`）、总线已写「核级 ACE-lite」且完整 ACE 归 CIU（`:143`、`:268`）、`N = 337,123` 已标 VERIFIED（`:185-186`、`:206`、`:263`） | 接口、性能与里程碑追溯已无缺口 | RESOLVED 2026-11-18（行号为本轮写入时的快照，锚点同时给出小节与原文）：不再需要 architecture owner 增补；任一口径回退则重开 |
| O-06 | **RESOLVED（决策 5-03）**：Zfh 列入 M2，`ENABLE_ZFH=1` 默认开启；ISS decode/exec + 单测 + 工具链 `_Float16` 端到端为验收证据 | 半精度代码可直接运行 | RESOLVED 2026-11-18 |
| O-08 | ISS 未实现 F/D 算术（`misa.F/D=0`、`mstatus.FS=0`、`flw/fsw/fld/fsd` 与 `fmv` 亦缺）；CoreMark 全整数，故不影响 SC-1-17（asm10 ≥7.2）门禁 | 工具链默认 libc 的 F/D 路径、`printf("%f")`/`strtod`/`sqrt` 无法在 ISS 上验证 | OPEN：随 RTL FPU 实现 ISS F/D，并在 `toolchain_check` F/D case 转绿后关闭 |
| O-07 | XTheadC（`xtheadc`）未实现；默认 `-march` 含该名字，但 libc 与常规代码不生成 `th.*` | 默认参数字符串与实际指令集的差异 | OPEN：如需零改动运行 xtheadc 源码，按 `X-NN`（4-03 类）立项 |
| O-05 | **RESOLVED**：原记「R-11 的 5% 与 `architecture.md` §8 的 15% 校准带不同」。实测两处同义——本文件 §5 判定细则 2 与 `architecture.md` §8「模型保真度 vs RTL」行（`:265`）都是「≤5% 通过 / 5–15% 校准并记 before/after / >15% 判模型失效」，与 `verification_plan.md` §2.1/§4.2、`SC-1-14` 同一三带；5% 是验收门、15% 是模型失效门，不是两个竞争阈值 | 验收口径已唯一，无被误读空间 | RESOLVED 2026-11-18：证据见左；日后再调的带值必须两处同时改，否则重开 |

在 O-02/O-03 关闭前，项目可以完成 RTL/模型级验收，但不能宣称 `plan/goal.md` 的全量 signoff（含 2.5 GHz 五角 PT/SRAM 真宏时序与绝对 PPA）。
