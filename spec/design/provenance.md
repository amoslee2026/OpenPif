---
title: 输入边界与来源记录
type: composite
purpose: adr
status: draft
version: "0.3.0"
created: 2026-11-12
audience: both
direction: output
tags: [provenance, input-boundary, openpif]
section_meta: "@meta"
---

# 输入边界与来源记录

## 快速导航

| 我需要... | 章节 |
|---|---|
| 看已核实的输入事实与证据 | §1.2 |
| 比较基线版本方案 | §1.4 |
| 看哪些决策已生效、哪些待批 | §2 |
| 查材料登记与排除清单 | §3.1 |
| 看交付包路径清点证据 | §3.1.1 |
| 查历史文档与现状的冲突点 | §3.2 |

## 1. 背景与驱动因素

### 1.1 待决问题

P1 规格抽取前的核心问题——**以哪一套手册为唯一设计基线**——已于 2026-11-12 定案：**R3S1 用户手册 Rev.11（442 页）为唯一规格基线**（D-06，决策 1-02 采纳 V-3），R2S1 用户手册转写降为版本对照；集成手册仍只有 R2S1 版（F-05），缺口按 A-16 处理。以下 §1.2 事实表保留多轮取证记录（含 R2S1 时期结论），历史条目不改写。

### 1.2 已核实事实

| ID | 事实 | 证据 |
|---|---|---|
| F-01 | 仓内输入为 R2S1 两册：用户手册 439 页 / 744 目录项，集成手册 82 页 / 105 目录项 | `pdfinfo`；两册手册的目录转写（TOC 清单，） |
| F-02 | 两册已转写为 Markdown 与插图，可由本地转写脚本 `pdf2md.py --index`重建 | 转写说明：转写产物按手册 slug 分目录存放，仓内不再保留转写脚本目录 |
| F-03 | 外部参考根存在且已布置：`supplemental/manuals/` 有 R3S1 用户手册 442 页（2025-11-05），`supplemental/datasheets/` 有产品页与 C 系列对比，`isa/` 有 riscv-spec 与 PLIC/ACLINT/debug 规范，`tools/repos/` 有 9 个仓，`tools/toolchain/` 有 xpack gcc 15.2.0-1 | 目录清点 2026-11-12；`pdfinfo` |
| F-04 | R3S1 手册与仓内 R2S1 用户手册不同文件（md5 `781abeb2…` vs `913d6784…`） | `md5sum` |
| F-05 | 外部参考根无 OPENPIF 集成手册；集成手册只有 R2S1 版本 | 目录清点 |
| F-06 | 外部参考根 mtime 落在本次检查前 4–19 分钟，内容与 `design_doc.md` 工具链清单逐一对应（xpack 15.2.0-1、riscv-arch-test/tests/dv/formal/cocotb） | 目录清点；`design_doc.md` 第 224–231 行 |
| F-07 | `design_doc.md` 写的 `manuals/…` 实际位于外部参考语料的 `supplemental/manuals/…`，少一层目录 | 同上 |
| F-08 | `design_doc.md` 的风险项 R-01「无集成手册」在本仓不成立 | F-01 |
| F-09 | 厂商交付包 `R2S1P6_release1112.tar.gz`（678 471 087 B，md5 `a722f491…`）原位保留于项目输入目录；解包树在**外部**的外部参考语料目录 `R2S1P6_release1112/`（826 MB / 892 文件），仓内无解包副本。解包范围与内容读取边界见 F-11。压缩包曾于 18:11 被移到外部语料目录（当时名为 `refs_cpu/`，该目录已于 2026-11-12 更名为外部参考语料根，非本 session 操作），已 `mv` 回输入目录，md5 未变 | `tar -xzf` exit 0；`du -sh`；`md5sum` |
| F-10 | 交付包路径清单 1118 条目 / 6 组件：`OPENPIF_MP_RTL_FACTORY`（97，含 `ct_top.v`/`ct_mp_top.v` 与 TSMC SRAM/lib 模型）、`OPENPIF_SMART_FACTORY`（327，SoC 侧 apb/gpio/uart/axi/ahb/mem IP RTL）、`OPENPIF_PIC_FACTORY`（57）、`RV_DEBUG_FACTORY`（54）、`smart_run`（581，预编译 `*.o`、Verdi log、`.c/.s` 测试）、`readme.md`；扩展名 `.v` 172 / `.c` 114 / `.s` 86 / `.o` 55 | `tar tzf` 全量清单，0.9 s，exit 0（清单采集时未解包；解包后的读取边界见 F-11） |
| F-11 | EX-01 解包后的内容读取边界：仅解包 + 归档级清点（组件体积、文件数、扩展名分布，源清单 `$TMPDIR/openpif/tarlist.txt`）。期间曾打开 `gen_rtl/RTL/ct_top.v` 文件头并抽取其 module 声明列表、读取 `setup/cpu_cfg_user.yml` 的参数取值；**这批提取物已作废**，未写入任何 `spec/ip`/`spec/design` 交付文档，block 划分与参数面一律改由手册章节地图推导 | 本次 session 操作记录；作废处置见 §3.1.1 |
| F-12 | 仓内曾出现第二份解包（项目输入目录下的同名解包树，826 MB / 892 文件，非本 session 操作，来源未知），与外部解包逐字节相同（`diff -rq` 无输出）。2026-11-12 按用户决策 1-02 移到外部的外部参考语料目录 `R2S1P6_release1112/`，仓内已无解包副本；本 session 在 `$TMPDIR/openpif/release1112/` 的副本随即退役到 `$TMPDIR/openpif/deleted/20261112-dup-vendor-extract/`，外部参考语料目录下只留一份权威副本。其内容始终属 EX-01 排除范围，不构成设计输入 | `du -sh`；`diff -rq`；移动后输入目录顶层清点（`find -maxdepth 1`） |
| F-13 | **GC-28 结构取值的 as-built 记录（自研，无外部 RTL 输入）**：LSU 的双发射/在飞/clean 结论全部由「手册页 + 缓冲/带宽预算」推导，落 `spec/design/gc28_refs/lsu_dual_issue.md`；每条结论按**结构条目**命名（`§结构-在飞跟踪`、`§结构-消歧八情形`…），带手册页（§2.2.5 PDF p38、§11.1.2 p127、§11.3.2 表 11.14）或预算算式（如 2 lane × 4 笔 × 拆 2 半 = LQ 16；8 × 16 B = 128 B ≈ 2 行 WMB）。仓内与外部工作目录均不保留任何外部 RTL 副本 | 域内检索 0 命中（命令与回包见 §3.2）；`spec/design/gc28_refs/lsu_dual_issue.md §8 结构复核清单` |
| F-14 | **GC-28 总线/后端取值的 as-built 记录（自研，无外部 RTL 输入）**：`bus_outstanding.md` 的 tag 表、ID 编码、仲裁、`csysreq` 判据由手册 §7.4.3（PDF p93）、§11.1.2（PDF p127）、§11.3.2 表 11.14 + 带宽预算（2 深 AR 解耦 = 往返 1 拍 + 组合 1 拍；24 = 16 CA + 8 NC）推导；`ooo_backend.md` 的参数（128 ROB、10 队列、9 写/14 读 PRF）由 D-23、手册 §1.2.2（PDF p29）与窗口预算推导。三份笔记都不含 `路径:行` 形式的外部锚点 | `spec/design/gc28_refs/*.md` 的「依据」列与 §结构复核清单；域内检索 0 命中（§3.2） |
| F-15 | OPENPIF RTL 端到端仿真在本机跑通（verilator 5.050 + 厂商 A GCC 10.2.0）：elaborate 526 模块 → 193 个 C++ 文件、75 s、2.2 GB，`work/obj_dir/Vtop` 21 MB；`make buildcase CASE=hello_world` 生成 `work/hello_world.{hex,obj}`，`./obj_dir/Vtop` 输出 `!!! PASS !!! ... simulation finished successfully`。三项覆盖必需：`SIMULATOR_OPT="-O2 -x-assign 0 -Wno-fatal --threads 8 --no-timing"`（5.x 删 `-Os` 且强制声明 timing）、`${CODE_BASE_PATH}` 展开后的 filelist（verilator 不展开环境变量）、`SIM_FILELIST` 补回 `-cc --exe --top-module top` | `work/hello_world_build.case.log`；`obj_dir/Vtop` 运行输出；命令见外部参考语料目录的 README |
| F-17 | R3S1（Rev.11 / 2025-11-05 / 442 页 / A4 / SHA256 `f4d25164…`）与 R2S1 用户手册（Rev.10 / 439 页 / letter / `90303049…`）的差异已全量比对：19 章 → 20 章（新增第十二章 协处理器接口，其后章号 +1）；命名 OPENPIFMP → OPENPIFV3；ISA User 2.2 → 20191213 Ratified（RVA23 profile）、Priv 1.10 → 20211203、V 1.0-rc1 → 1.0，新增 Zfh/Zfa/Zawrs/Zicb*/Svpbmt/Svinval/Sstc/Sscofpmf/Smepmp/Zc 等；附录 A 指令术语 197 → 165 条（-32 恰为被删的附录 A-5 D 指令术语整节，编号 A-5 空缺未重排）；删除 RV64D 支持（§1.2.2 浮点改为"半精度、单精度"）；译码/执行 3 译码 8 执行 → 4 译码 10 执行；附录 B 新增 B-7 厂商协处理器扩展指令术语 29 条；附录 C 寄存器改名 ML2PID/ML2WP/SL2CPID/SL2WP → MLLCPID/MLLWP/SLLCPID/SLLWP，新增 scountinhibit/SSBEPA/SSBEPA2，删除 MSECCFGH/MSCONTEXT/SHPMINHIBIT；新增 13.3 同步/异步调试与 13.4 厂商扩展调试寄存器（ITR/CUSTOMCS/CUSTOMCMD/COMPID）；新增 7.5 L1 Cache 操作指令；可配置项新增 BTB Entry、L2 RAM 延时、PA40/PA48、Co-Processor Interface，删除 ShareBus。**手册内部矛盾（UNKNOWN）**：表 1.3 Zc 行仍列 Zcd、RV64C 表仍列 C.FLD/C.FSD，与 D 扩展删除冲突 | `pdftotext -layout` 全文比对；附录分节编号与指令术语条目计数（正文页计数）；CSR 名录集合 diff |
| F-18 | **as-built 记录（自研，无外部 RTL 输入）**：五条 skill（lint / simulation / coverage / synthesis / PD）的冒烟载具与 file_list 一律只引用本仓自研 RTL；任何 smoke 工作区（外部）不再保留外部 RTL 副本，也不引入第三方许可文件。`PA_WIDTH` 由本仓 `rtl/pmp_pa_width.v`（file_list 首行）提供；冒烟目录不进 `rtl/`、不作 OPENPIF 规格溯源、不参与 M1-M4 判据 | 仓内 `file_list` 的源文件路径清单（全部落在 `rtl/`）；本仓 RTL 文件数 = `git ls-files rtl | wc -l` |
| F-19 | **GC-28 微架构取证（as-built，自研）**（用户 2026-11-14 指令「GC-28 必须实现」）：四份结论件只依据 `inputs_docs/` R3S1 手册与缓冲/带宽预算——`spec/design/gc28_refs/lsu_dual_issue.md`（LSU 双发射/在飞/clean）、`bus_outstanding.md`（tag 表/ID/仲裁/静默）、`ooo_backend.md`（ROB/RAT/PRF/IQ/SQ 缺口）、`spec/design/research/microarch_techniques.md`（13 级/6 宽选型）。每条取值带手册页或 `DERIVED` 算式；结论按结构条目命名（`§结构-…`）供 MAS 引用，`MUST NOT` 出现外部实现的文件或行号。本仓 `wt/waveb-missue` 已有 ROB/RAT/PRF/IQ/SQ 实现，故这些笔记只用于查漏，不用于选型 | 四份文件的「依据」列与 §结构复核清单；域内检索 0 命中（§3.2） |

### 1.3 驱动因素

- 单一基线：规格抽取、RTL `@spec-ref`、验证判据必须指向同一份手册的同一版本，否则 DoD 第 5 条（溯源闭环）无法成立。
- 输入边界：项目 AGENTS.md 规定唯一允许输入为项目输入目录内的手册，外部目录默认不是设计输入。
- 集成手册不可替代：top 端口、参数、复位与 memory/ICG 替换规则只在集成手册里有，用户手册不覆盖。

### 1.4 备选方案

| 方案 | 内容 | 代价与风险 |
|---|---|---|
| V-1 | 以仓内 R2S1 两册为唯一基线，`design_doc.md` 按 R2S1 重写 | 放弃 R3S1 的修订内容；两册同 release 自洽，接口与功能章节可对齐 |
| V-2 | 用外部 R3S1 用户手册 + 仓内 R2S1 集成手册 | 版本错配，接口章节可能对不上，溯源须双版本标注 |
| V-3 | 复制 R3S1 手册进项目输入目录，按 R3S1 单版本推进 | 集成手册仍缺，接口层继续靠 assumptions；且需重跑转写 |
| V-4 | 不决，直接进 P1 | 抽取结果版本混用，DoD 第 5 条失效 |

## 2. 决策结果

### 2.1 已生效

| ID | 决策 | 依据 |
|---|---|---|
| D-01 | 输入事实以 §1.2 的 F-01～F-10 为准，不接受其他来源的口径 | 均有命令级证据 |
| D-02 | 排除 OPENPIF 厂商交付包与任何第三方实现仓，不作任何引用；设计输入只有项目输入目录内的手册。GC-28 的结构取值一律由手册 + 缓冲/带宽预算推导（D-05 修订） | AGENTS.md 输入边界（2026-11-12 按 3-01b 修订；2026-12-03 GC-28 判据收紧） |
| D-03 | ~~`design_doc.md` 在 §2.2 定案前保持原样，不修改、不作为 P1 基线~~ → 已由 D-04 取代：`design_doc.md` 已按 R2S1 重写为 v2.0 | 其上游版本已定案 |
| D-04 | ~~决策 1-01 采纳 V-1：仓内 R2S1 两册为唯一基线，R3S1 仅作版本对照、不引页码~~ → **已由 D-06 取代** | 2026-11-12 用户回复「1-01a」批准；`idea/design_doc.md` §11 |
| D-05 | 决策 3-01b **修订（2026-12-03）**：GC-28 的结构取值只允许两种依据——**手册页** 与 **缓冲/带宽预算算式**；不引入外部 RTL 结构，不留 `路径:行` 锚点，不做「A 实现取 X、我们抄 X」式对照。原「公开仓可阅读作结构取证」的安排作废；OPENPIF 厂商交付包仍按 D-02 排除 | 用户 2026-12-03 判据（域内 0 命中）；§3.2 的检索回包 |
| D-06 | 决策 1-02 采纳 **V-3**：R3S1 用户手册（Rev.11 / 2025-11-05 / 442 页）复制进项目输入目录并作为**唯一规格基线**，重跑转写；R2S1 用户手册转写保留为版本对照（slug `user_manual_r2s1`，标 superseded）。集成手册仍只有 R2S1 版（F-05），缺口按 assumptions 处理 | 2026-11-12 用户回复「1-02」批准；差异依据见 F-17 |
| D-07 | 决策 2-02：**协处理器接口（R3S1 第 12 章 + 附录 B-7）纳入 M4** 附加目标，实现与验证以 R3S1 手册为准；M1–M3 不受影响 | 2026-11-12 用户回复「2-02」批准 |

| D-08 | 工艺目标：**TSMC N6**（`/pdk/vippdk/tsmc/TSMCN6`）。~~原 D-08（2026-11-12）：SMIC 12SFe~~ → **2026-12-04 撤销**：PD 与设计工艺一律 N6（历史注记：2026-11-12 曾同日先改 N6 再改 SMIC12、最终定 SMIC 12SFe；该裁决现作废，仅存于 `reports/experiments/**` 历史数据） | 用户 2026-12-04 裁决；`docs/eda_resource.md` §3；AGENTS.md PD 段 |

| D-09 | PRF 归属裁决：PRF 在 RTU/IDU 侧（手册 §2.2.5，PDF p38），uop 携带操作数数据；后端不再自带 PRF 读口（mas_frontend C-2） | `mas_frontend.md` §5/§7、`mas_backend.md` §0.3 冲突 | RTL 后端/前端接口 | 接口冻结评审 |
| D-10 | 发射端口数裁为 **10**（alu0/alu1/mul/div/bru/falu/fma/fdiv/lsu0/lsu1），删除后端 ALU2（mas_frontend C-3） | R3S1 §1.2.2（PDF p29）「4 译码 10 执行」 | IDU 发射、IU 端口 | 端口表评审 |
| D-11 | uop 线上形态：采用一对字段名 + mas_frontend 的位宽（C-1） | 两份 MAS 的位宽已对齐，仅打包方式不同 | 所有 block 接口 | 接口冻结评审 |
| D-12 | 前端必需的 ITLB 响应信号（`itlb_req_rdy`/`resp_cause`/`resp_pbmt`/`resp_perm`）与 `l1i_cacheop_done` 纳入 L1I/MMU 接口（C-4） | `mas_frontend.md` §7 需求 | L1I/MMU RTL | 接口冻结评审 |
| D-13 | I-cache 操作指令由前端在退休点发起，L1I 只实现完成握手（C-5） | `mas_frontend.md` 冻结项 | LSU/L1I 分工 | 功能用例 |

| D-14 | M1/M2 门禁用 **riscv-tests + 自写 directed** 兜底；arch-test（ACT4）推迟到 M3（其门槛 sail 0.16 / ruby≥3.2 / GCC≥15，本机 GCC 10.2 不满足）。`design_doc` G-02 的「arch-test 862421d 为 M2 判据」需相应改判 | 用户 2026-11-12 回复「1-01」；`设计计划文档 arch_test` 实测阻断 |

| D-15 | LSU→IDU 写回通道增加 `lsu_idu_wb_cause[4:0]` 与 `lsu_idu_wb_tval[63:0]`（仅 1 bit `exc_i` 无法承载精确异常载荷） | mas_memory 回填报告 | LSU/IDU 接口、CSR 异常入口 | 接口冻结评审 |
| D-16 | IDU→LSU 增加冲刷口 `idu_lsu_flush_vld_o` / `idu_lsu_flush_tag_o[7:0]`（OoO LSU 需按 tag 丢弃 younger LQ/SQ） | mas_memory 回填报告 | LSU 冲刷逻辑、ROB 重定向 | 重定向用例 |

| D-17 | **浮点执行单元不手写数据通路**：用 DesignWare（`DW_fp_addsub`/`DW_fp_mult`/`DW_fp_mac`/`DW_fp_div_seq`/`DW_fp_sqrt`/`DW_fp_cmp`/`DW_fp_i2flt`/`DW_fp_flt2i`、以及 `Pif_div` 一类 IPgen 组件）例化封装；仓内只写 wrapper、流水控制、fflags 与装箱规则；本地 verilator 用行为级 blackbox 模型，正式仿真/综合用 <EDA_NODE> 上的 .pvl 受保护库 | 用户 2026-11-12 指令；库位置为站点侧 DesignWare 安装的 `dw/dw02/lib/dw02/`（Synopsys fc_Y-2026.03-SP2，59 个 .pvl + 84 .mr） | FPU block（M2）、综合库引用 | <EDA_NODE> VCS/DC 跑通 + 本地 blackbox 模型功能比对 |

| D-18 | **不提前 freeze，loop 迭代收敛**：`spec/ip/`、`spec/design/`、RTL 同步演进；每轮门槛 = arch_review 无 BLOCKER + 回归不退化 + 变更记 变更记录；整体 freeze 仅在交付时一次性由用户批准。原「scope freeze 后才可进 P2」规则作废 | 用户 2026-11-12 指令「先不做 freeze，设计质量需要通过整个 loop 循环迭代逐渐完善和收敛，过早 freeze 反而成为后续迭代的障碍」 |

| D-19b | **Sail oracle 已可用（VERIFIED 2026-11-13）**：`sail` 编译器 0.20.3（opam + OCaml 5.1.1）+ `sail_riscv_sim`（外部参考语料 sail-riscv 仓的 `build/c_emulator/`，cmake 构建，模型生成需 z3 → 用 pip `z3-solver` 因预编译 z3 要求 glibc≥2.35）。`difftest.py --sail` 已接入：4/4 用例逐条一致 |
| D-19a | oracle 版本约束（VERIFIED 2026-11-12）：Spike HEAD（`020edce`）需 **C++20 `<concepts>`**，本机/<EDA_NODE> 只有 GCC 8.5/9.2 → 构建失败；改用 **Spike v1.1.0**（`530af85`）建 oracle，版本差异记入差分报告。Sail 走 opam+OCaml 独立工具链 | 实测编译错误 `fatal error: concepts: No such file or directory`；`git ls-remote --tags` |
| D-19 | **ISS 必须与 Sail、Spike 差分对齐**：以 Spike（外部参考语料 `spike` 仓，外部参考，`--log-commits`）与 Sail（外部参考语料 `sail-riscv` 仓，外部参考，`sail_riscv_sim`）为 oracle，逐指令比对 pc/insn/整数写回；`models/iss/scripts/difftest.py` 为唯一入口；二者不可用时不作为门禁，但每条 FAIL/PASS 结论须注明是否经过差分 | 用户 2026-11-12 指令「ISS 需要和 sail and spike 对齐」 | ISS 验证策略、M2 gate | Spike/Sail 可跑后的差分报告 |

| D-20 | 差分 oracle 使用边界：**riscv-tests 套件**用 Spike 逐指令差分（已 5/5 用例一致）；**本仓 directed 用例**不以 Spike 为 golden——它们探测手册特有行为（如 `mstatus.SPP` 复位=1，R3S1 p367 明示，Spike 按规范=0；以及 RV64 上读 `mcauseh`），差异属**手册偏差**而非缺陷。directed 的 golden 由 ISS 生成并在 README 标注来源，同时用 difftest `--allow-spp` 做可用范围内的交叉核对 | 实测 difftest 分歧点 0x800000d0/0x800000cc；手册 p367 |

| D-21 | **NaN-boxing 输入检查必须实现**（不能只记 README 偏差）：F 规范要求 FP 源操作数 `[63:32]`(single) / `[63:16]`(half) 非全 1 时按规范 qNaN 处理；ISS 与 RTL 双侧同改，并加 directed `m2_nanbox`（`fld` 非装箱图案 → `fadd.s` → `0x7fc00000` 且 NV=0）。输出装箱逻辑不变 | RISC-V F 规范；`m2_fp` 目前只写正确装箱值故未暴露 |

### 2.2 待用户决策

| 编号 | 选项 | 结果 |
|---|---|---|
| ~~1-01~~ | ~~采纳 V-1~~ → 曾定案（D-04） | 已被 1-02 取代 |
| 1-02 | 采纳 V-2（R3S1 用户手册 + R2S1 集成手册混版） | 未采纳 |
| 1-03 | 采纳 V-3（R3S1 单版本推进） | **已批准（D-06）** |
| 1-04 | 采纳 V-4（不决） | 未采纳 |

编号沿用上一轮对话的「1-」序号，但与上一轮 1-01～1-03 的语义不同，以本表为准。基线已定案（D-06）：`spec/ip/scope.md` 的基线章节按 R3S1 写，§3.1 的 IN 表状态已同步。
| D-22 | **SRAM 硬宏 `.db` 不入仓**：站点 `/pdk/vippdk/s12/s12/SRAM_views/` 只提供 `.lib/.lvlib/.v`（无 `.db`），DC 需 `.db`。做法 = 仓内只留 DC 流程侧的 `sram_lc.tcl`（流程配置，`lc_shell` 把 5 个宏 `.lib` 转 `.db`，32 s），产物放站点侧 `hardip/sram/`，不入 git | 二进制 `.db` 单颗数 MB、随 PDK 版本漂移，入库既污染仓库又不可能随版本同步；可复现性由脚本保证 |
| D-23 | **M2 判据采用 3-02：M2 必须含多发射**（4 译码 / 10 发射端口 / ROB 128 / 乱序发射、按序退休）。按 `mas_frontend.md §4–§5` 的接口实现；在此之前 M2 记「未过」，M1/M3 的功能证据（cache/MMU/L2/XThead）仍然有效 | 用户 2026-11-13 决策（3-02）；手册 §1.2.2（PDF p29）「4 译码 10 执行」+ §2.2.2（PDF p38）重命名/ROB |
| D-26 | **292 行不可达行豁免获批准**（D-24 台账）：用户 2026-11-13 决策 1-01 一次性批准 `设计计划文档 coverage_waivers的豁免台账` 全部条目；line coverage 由原始 92.30% 变为 3898/3906 = **99.80%**，D-24 门禁 PASS。豁免类别：参数门控（`SV48_EN=0`）、常量接 0 端口（snoop/DVM/`i_irq_*`）、`ifndef SYNTHESIS` 断言、FSM `default`、`Q_HOLD`/`LATENCY` 参数分支、无注错后门（ECC/parity）、死分支与单 outstanding 不可并发 | 用户决策 1-01；台账与 `logs/cov/vcs/uncovered.tsv` 双向差集为空（292=292）。**回收条件**：补上 SRAM 注错后门或 TB+ISS 中断注入后，相应用例必须重新计入分母 |
| D-24 | **验证门禁：line coverage ≥99%**（取代 loop 内 85%）。口径：VCS `-cm line` + URG 的 line 覆盖率；被证明不可达的行（宏行为替身、DFT 预留、`ifdef` 分支、物理不可达的错误注入路径）必须进 `设计计划文档 coverage_waivers` 逐条列出理由与证据，并经用户确认后才可从分母剔除；禁止用「跑一遍」型用例刷数字 | 用户 2026-11-13 指令 |

## 3. 后果

- 基线为 **R3S1 用户手册 Rev.11（442 页，PDF 2025-11-05）**：`spec/ip/` 每条断言必须带该版本 PDF 页序；再换版本需整表复核。
- 集成手册只有 R2S1 版（F-05），用户手册为 R3S1 → 接口/参数类断言跨版本，必须逐条写进 `spec/design/assumptions.md` 并标注取证自哪一册哪一页。
- 外部参考根 `isa/`、`tools/` 只作工具与规范来源，不提供微架构依据，不得被引为设计断言。
- P1 入口条件（scope freeze）仍未满足，当前进度为 P0 完成。

### 3.1 材料登记

| ID | 材料 | 载体 | 规模 | 状态 |
|---|---|---|---|---|
| IN-01 | ~~R2S1 用户手册~~（superseded by IN-03，2026-11-12） | R2S1 用户手册 PDF；转写件 slug `user_manual_r2s1`（均） | 439 页 / 744 目录项 / 429 插图 | 已被 IN-03 取代，仅版本对照 |
| IN-02 | R2S1 集成手册 | R2S1 集成手册 PDF；转写件 slug `integration_manual_r2s1`（均） | 82 页 / 105 目录项 / 31 插图 | 已转写（R3S1 集成手册无公开件，见 A-16） |
| IN-03 | **R3S1 用户手册（规格基线）** | R3S1 用户手册 PDF（复制自外部参考语料 `supplemental/manuals/`，源文件保留）；转写件 slug `user_manual_r3s1`（均） | 442 页 / A4 / 15 694 732 B / SHA256 `f4d25164f8bbc78ff239dd1bdbbde77fd6a4617281d779d9ec990745a22630c4` | **基线（D-06）**：`spec/ip/` 页码一律引本册 PDF 页序 |
| F-13 | 2026-11-13 用户决策 **1-02 → 修订**：`smart_run/tests/cases/`（厂商交付包外部解包树的 bare-metal C/asm，18 个用例目录 / 46 个源文件）**已按拷入仓内** `verification/testcases/vendor/smart_run/tests/`（2.4 MB，`bin/` 未拷）。用途限定：本机 Verilator 兼容性验证 + 与自写 `verification/testcases/directed/**` 交叉对照；**不作 spec 溯源依据、不作设计输入、不改 gate 判据**（判据仍只认仓内 directed + ISS golden） | `fd | wc -l`=60 源文件；`reports/verification/smart_run_compat-<date>.md` |
| EX-01 | 厂商交付包 `R2S1P6_release1112.tar.gz` | 包体存于项目输入目录；解包于外部的外部参考语料目录 `R2S1P6_release1112/`，仓内无解包副本（F-12） | 826 MB / 892 文件；归档级清点（§3.1.1） | 排除（内容不采纳，见 F-11） |
| EX-02 | 第三方实现仓（含任何公开核心 RTL） | 未获取；仓内与外部工作目录均无副本 | 0 个文件 | 排除 |
| EX-03 | 早期资料 | — | 未采纳 | 排除 |
| RF-01 | ~~R3S1 用户手册（外部副本）~~ → 已复制进仓，登记为 **IN-03 基线** | 外部参考语料 `supplemental/manuals/R3S1 用户手册原件`（源文件保留；仓内副本即 IN-03 的 PDF，均） | 442 页，15 694 732 B，SHA256 `f4d25164…` | 已采纳为基线（D-06），条目并入 IN-03 |
| RF-02 | ISA 规范与工具链 | 外部参考语料根下的 `isa/`、`tools/` 两个子目录 | riscv-spec、PLIC/ACLINT/debug 规范、9 仓、xpack gcc | 仅工具/规范来源 |
| RF-03 | as-built 结构记录 · LSU（自研） | `spec/design/gc28_refs/lsu_dual_issue.md` | 2 发射口 / 4 级流水 / 8 张在飞表（LQ 16、SQ 12、LFB 8+2、WMB 8+CE、RB 8+8+8、VB 2+3）；容量算式见 §2.2 | 设计输入（手册 §2.2.5 p38、§11.1.2 p127、§11.3.2 表 11.14 + 预算） |
| RF-04 | as-built 结构记录 · 总线 outstanding（自研） | `spec/design/gc28_refs/bus_outstanding.md` | 9 读 tag（8 refill + 1 NC）/ 每 tag 64 B 行缓冲 / 24 项互联侧 tag 表 / `csysreq` 穷举判据 | 设计输入（手册 §7.4.3 p93、§11.1.2 p127、表 11.15/11.16 + 预算） |
| RF-05 | as-built 结构记录 · 乱序后端缺口（自研） | `spec/design/gc28_refs/ooo_backend.md` | 128 项 ROB / 4-3 分配退休 / 10 条 IQ / 9 写 14 读 PRF / 16 项 SQ；缺口 4 条必须补 | 设计输入（D-23、手册 §1.2.2 p29、§2.2.5 p38 + 窗口预算） |
| RF-06 | ISA 核对模型 · Spike | 外部参考语料 `spike` 仓（`riscv-software-src/riscv-isa-sim`，`--depth 1`，commit `020edce6` 2026-11-10，克隆日 2026-11-12，）；submodule `berkeley-softfloat-3` 已 `--init --depth 1`（commit `07ebd29d`） | 14 MB；外部参考语料目录已入 `.gitignore` | 参考：**ISA 核对模型**（逐指令差分），不拷贝、不作微架构依据、不作 spec 溯源 |
| RF-07 | ISA 核对模型 · Sail RISC-V 形式化模型 | 外部参考语料 `sail-riscv` 仓（`riscv/sail-riscv`，`--depth 1`，commit `bebe427b` 2026-11-12，克隆日 2026-11-12，） | 5.4 MB；`model/` 180 个 `.sail`，入口 `riscv.sail_project`；依赖为 CMake `FetchContent`（asio 1.36.0 / CLI11 / elfio / jsoncons / softfloat，build 时联网下载），无 git submodule | 同 RF-06（ISA 核对模型） |
| RF-08 | FPU 结构方案（自含论证） | 本仓设计笔记（无外部代码、无外部 RTL 引用） | 结构选择：FMA 的 3 个操作数进 CSA 3:2 归约 + 末级单 CPA；加法 far/near 路径拆分（近路免宽移位、远路小移位 + sticky 压缩）；SRT radix-8 + QDS 表 + 冗余余数；banked/分段移位器 | 依据为算法推导与 DW IPgen 的接口口径；影响文件 `rtl/fpu/openpif_fp_mul_pipe.sv`（radix-4 Booth 迭代 + 单 CPA）、`openpif_fp_add_pipe.sv`（分段移位/sticky 压缩）、`openpif_fp_fma_pipe.sv`（CSA 归约）。接口/参数体系按本仓 Pif/ipgen 生成流，未照搬任何外部实现 |
| RF-09 | 结构候选 · RAT 快照恢复（自研，未采纳） | `spec/design/gc28_refs/ooo_backend.md §2.1` | 方案 B：committed RAT 32 项 × 7 bit = 224 bit 全表广播，flush 一拍重写全部 RAT 项；无 checkpoint 阵列 | 未采纳：面积 5.4 Kbit + 写口 ×13 对 CoreMark 不划算；采用 checkpoint + walk（§2.1 表） |
| RF-10 | 结构候选 · Bi-Mode BHT（自研，未采纳） | `spec/design/research/microarch_techniques.md §1.2` | 64 Kbit = 2 × 1024 × 64 pre array（16 半字 × 4 bit 双模式计数）+ 128×16 sel array；索引 = PC ⊕ 22-bit 历史折叠 | 未采纳：同面积下 TAGE-SC-L 的精度-容量模型更优（§1.2）；BHT 仅作 T0 兜底 |
| RF-11 | 结构候选 · 小循环缓冲（自研，取舍见 §1.4） | `spec/design/research/microarch_techniques.md §1.4` | 16 entry（6 状态机，记录前后向分支）+ ibuf 32 entry（指针对预生成） | 取舍：CoreMark 循环体 ≥32 uop ⇒ 16 entry 命中率不足，取 64 uop / 64 条 |
| RF-12 | 结构候选 · RF 级内前递（自研，部分采纳） | `spec/design/research/microarch_techniques.md §3.5` | RF 级内合并「PRF 读 + 固定前递源」（ALU E1、MUL E2/E3、load **DA**/WB）⇒ load 数据在 DA 级即可前递 | 采纳 ≤3 源旁路；**不做** load→AGU 旁路（跨级会把 AG 组合路径拉长 1 级） |
| RF-13 | 结构候选 · 分区小 IQ（自研，未采纳） | `spec/design/research/microarch_techniques.md §3.1` | aiq0/aiq1 各 8 项、lsiq 12、biq 12；3 级 launch-ready 流水 | 未采纳：8 项队列在 6 宽发射下驻留仅 1.3 拍 ⇒ 取 ALU 2×24 / LD 24 / ST 16 |
| RF-14 | 结构候选 · ROB 项瘦身（自研，可选 0.2-5） | `spec/design/gc28_refs/ooo_backend.md §2.2` | ROB 项只存 40 bit 控制/完成/异常状态；rename 与退休信息走另一套读口（不存 pc、不存目的/旧 preg） | 可选：现 `qy_uop_t` ≈ 450 bit × 128 项 ≈ 5.7 万触发器；瘦身在面积吃紧时做 |

### 3.1.1 EX-01 内容清点

`tar tzf ...` → 1118 条目，0.9 s，exit 0；`tar -xzf` → 892 文件 / 826 MB，解包树最终落在**外部**的外部参考语料目录 `R2S1P6_release1112/`（F-12 记录了从仓内移出的过程），仓内无解包副本。清点只到归档级：组件体积、文件数、扩展名分布。根目录 `R2S1P6_release1112/`：

| 组件 | 条目 | 体积 | 证据路径名 | 判定 |
|---|---|---|---|---|
| `OPENPIF_MP_RTL_FACTORY/` | 97 | 24 M | `gen_rtl/RTL/*.v`、`gen_rtl/{INST_LIB,LIB}/*`、`setup/{release_cpu.pl,gen_cpu_cfig_h.pl,cpu_cfg_user.yml}` | 厂商 A CPU RTL 与配置生成器 → 排除 |
| `OPENPIF_SMART_FACTORY/` | 327 | 5.2 M | `logical/{apb,gpio,uart,axi,ahb,mem,pmu,common}/*.v`、`impl/{sdc,upf,MBIF,waive_file,memlist}`、`tests/{lib,cases,regress,bin}` | 厂商 SoC 侧 IP RTL 与测试 → 排除 |
| `OPENPIF_PIC_FACTORY/` | 57 | 776 K | `gen_rtl/RTL/pic_top.v`、`setup/` | 排除 |
| `RV_DEBUG_FACTORY/` | 54 | 592 K | `gen_rtl/RTL/tdt_dmi_top.v`、`setup/` | 排除 |
| `smart_run/` | 581 | 796 M | `work/`（`*.o`、`simv.daidir/`、fsdb 波形）、`work_tmp/`、`verdiLog/`、`logical/`、`tests/`、`Makefile` | 生成器工作区 + 预编译仿真环境 → 排除 |
| `readme.md` | 1 | 1.8 K | — | 生成流程说明，未采纳 |

体积构成：约 600 M 为两段 fsdb 波形、约 190 M 为 VCS 编译中间产物，源码约 30 M。

扩展名：`.v` 172、`.pm` 116、`.c` 114、`.s` 86、`.o` 55、`.h` 44、`.log` 40、`.tcl` 24、`.db` 23、`.pl` 17。

结论：包内只有 厂商 A RTL、SoC IP RTL、预编译仿真环境与厂商测试，**无新增规格文档**，不提供 P1 输入价值。

**读取边界（F-11）与作废处置**：本次解包清点过程中，曾打开 `gen_rtl/RTL/ct_top.v` 文件头、抽取其 module 声明名并读取 `setup/cpu_cfg_user.yml` 的参数取值。这些内容属架构与参数面信息，按 AGENTS.md「唯一允许的设计输入」不得采纳，已全部作废，未写入 `spec/ip/`、`spec/design/` 任何正文，输入目录说明文件里的清点表也已剔除。后续 block 划分、参数面、接口一律由手册转写件的章节地图与手册原文推导（转写件）；包内文件不得再打开。原始路径清单留存 `$TMPDIR/openpif/tarlist.txt`（scratch，非交付物）。

### 3.1.2 厂商官方 TB 导入（D-25，2026-11-13）

厂商参考 testbench 与 testcases 作为**只读参考语料**维护。执行事实（VERIFIED）：

- 源：厂商交付包解包树的外部参考语料副本 `R2S1P6_release1112/smart_run/`（生成后实例）；`rsync -a` 原样复制，未改内容，196 文件 / 4.7 MB，加该语料目录的 README 后 197。
- 覆盖：`logical/`（tb.v、int_mnt.v、SoC/外设 BFM、filelists）、`tests/`（cases 60 / lib 48 / regress / bin）、`impl/{mem_icg_test,memlist,sdc,upf,waive_file}`、`setup/`（除 `lib/` 的 vendored Perl）、根 `Makefile`。
- 排除：`work/`（496 MB）、`work_tmp/`（294 MB）、`verdiLog/`、`novas.*`。
- 不含 厂商 A CPU 核 RTL：该语料目录内无 `ct_top`/`ct_core`/`cia_*` 模块（README 记录 module 清单）。
- 边界不放宽：厂商官方 TB 语料**不作** `spec/ip/` 溯源依据、不得拷贝进 `rtl/`、`verification/tb/`、`verification/testcases/`；采纳任何行为约定须转写 A-NN 假设。仓内不含该参考语料的副本；EX-01 的「仓内无解包副本」专指无 **RTL** 解包副本。



### 3.1.2 FPU 结构方案登记（设计级，非代码）

2026-11-26：FPU 设计按分段流水与「归约 + 单次舍入」结构落地。此处登记**采纳的结构 + 依据 + 影响的 RTL**：

- **只取结构模式**（近/远路拆分、3:2 CSA 归约 + 末级 CPA、SRT radix-4/8 + QDS 表、分段/分级移位器），**代码全部自写**并保持基础 IP 生成链路；
- **禁止逐字/逐块移植**（第三方 RTL 另有许可义务；本仓输入边界亦不允许第三方 RTL 入库）；
- 每次结构登记在下表占一行（结构、性质、影响的 RTL 文件），并在对应族报告里写“采纳了哪种结构 + 为何这样切”。

| ID | 结构方案（文档级） | 性质 | 影响的 RTL 文件 | 登记日期 |
|---|---|---|---|---|
| R-01 | FPU 分段结构与归约方案（公开文档与论文，结构级；**未取源码、未拷贝**）。登记展开见 `spec/design/fpu_structure_ref.md`：已采纳 **S-1 far/near 双路加法**、**S-2 3:2 CSA + 末级单 CPA**、**S-3 SRT + QDS**；其余细节（各族拍数 / SRT 基值 / LZA / 旁路粒度）记 `UNKNOWN`，取证方式与影响文件见该文 §3 | 结构登记（无代码拷贝） | `rtl/fpu/openpif_fp_mul_pipe.sv`、`rtl/fpu/openpif_fpu_add*.sv`、`rtl/fpu/openpif_fp_div_seq_dr*`（重建中） | 2026-11-26 |

### 3.2 历史文档不一致清单

`idea/design_doc.md`（v1.0，draft）与现状的差异：

| 项 | 文档声明 | 现状 |
|---|---|---|
| 上游文件 | `manuals/R3S1 用户手册原件` | 实际在外部参考语料的 `supplemental/manuals/`（F-07；） |
| 版本基线 | R3S1 / OPENPIFV3 | 仓内输入是 R2S1（F-01） |
| 集成手册 | 缺失（R-01、决策 1-01） | 存在，82 页（F-08） |
| 参考根 | 外部参考语料根目录 | 存在且已布置（F-03） |

可沿用：KPI 表结构、里程碑映射、风险分类格式。不可沿用：R-01 及其派生的接口缺口处理、全部路径引用。

### 3.3 变更规则

新增或替换材料先在本文件 §3.1 登记（ID、载体、规模、状态），再进入 `spec/ip/` 抽取；旧条目标 `superseded by`，不删除历史。

## 综合宏口径（2026-11-15 定，勿回退）

| 宏 | 综合 filelist（`openpif_macro.f` / `openpif_macro_dw.f`） | 仿真 filelist（`openpif_rtl.f`） |
|---|---|---|
`SYNTHESIS` | **MUST 定义**（`+define+SYNTHESIS`） | **MUST NOT 定义** |
`OPENPIF_RAM_MACRO` | 由 `openpif_macro.f` 打开（真 SRAM 宏） | 不定义（走 `openpif_sram_beh.sv`） |

理由：此前全仓（filelist / `dc.tcl` / `rtl2syn-dc` 脚本）**都没有定义 `SYNTHESIS`** ⇒ 所有
`` `ifndef SYNTHESIS `` 的断言、监视器、调试计数器一直进 DC elaborate，违反「仿真专用逻辑不得进
可综合路径」。定义后必须配一条门禁：`-DSYNTHESIS` 的 elaborate 必须 rc=0（抓「功能代码被误包进
ifndef 块」——2026-11-15 真实发生过：误删配对 `endif` 使 `openpif_csr` 实例被包进 `ifndef SYNTHESIS`，
综合会静默丢掉整个 CSR）。

实测（VERIFIED，`rtl_lint` 之外单跑）：

```
verilator --lint-only -DSYNTHESIS -Wall … --top-module openpif_core  <86 个 rtl/*.sv>
  → rc=0, errors=0

verilator --lint-only -DSYNTHESIS -DOPENPIF_RAM_MACRO … --top-module openpif_core
  → rc=1, Error-MODMISSING 'sadcls0…'（SRAM 宏行为模型由 PDK 提供，不在 RTL 树内）
  ⇒ 该组合只能在 <EDA_NODE> + PDK 库路径下 elaborate，本机不做判据。
```

**为何三份都要带**（VERIFIED）：`flow/openpif/dc/dc.tcl:105` 只解析**顶层** filelist 的 `+define+`
（`regexp {^\+define\+(\S+)}`，**不递归** `-f`），而 `flow/openpif/dc/run.sh:10` 默认
`PD_FILELIST=""` ⇒ dc.tcl 回退到 `${DESIGN}.f` = `openpif.f`。只在 macro 变体里加 define 会让
**默认 DC 链路悄悄拿不到 `SYNTHESIS`**；命令行 `verilator -DSYNTHESIS` 检查发现不了这一点。
顶层 define 实测扫描（模拟 dc.tcl 解析）：

```
openpif.f              +define+SYNTHESIS
openpif_macro.f        +define+OPENPIF_RAM_MACRO +define+SYNTHESIS
openpif_macro_dw.f     +define+OPENPIF_RAM_MACRO +define+OPENPIF_USE_DW_REAL +define+SYNTHESIS
openpif_rtl.f          （空 —— 仿真侧不定义，正确）
```

- **2026-11-25**：删除仓库根 `microarch/`（与 `spec/design/microarch/` 重复且已漂移），副本移入 `temp/deleted/20261125-microarch-duplicate/`；**唯一真源 = `spec/design/microarch/`**。本次 `I-180` 的 `rename_dispatch.md` 改动已同步到真源侧。

## 参考体（vendor 实例）接入登记（2026-11-28）

- **依据**：用户 2026-11-28 指令「参考 `../test920/`，优化性能和时序」。`${OPENPIF_TEST920:-$HOME/thead/test920}/` 是 **OpenPif R2S1P6 厂商交付包**的落地工作区（RTL 暂存于 `test920/synth/ct_top*`，报告在 `test920/reports/`）。
- **边界**：该指令**仅授权"读来取思想"**——参数对照、综合口径（库变体 / uncertainty / derate）、脚本方法。**不得逐字移植其 RTL 进本仓 `rtl/`**；`spec/**` 与 `spec/ip/**` 的溯源仍只能引手册或"由参数对照得出"的结论，**不得**把 vendor RTL 当规格出处。
- **已取用（截至 2026-11-28）**：
  1. **综合配方**：`test920/synth/dc_common.tcl:25-52` 的**多 Vt 映射**（SVT base + LVT + ULVT，`dont_use` 最慢的 SVT-D1，library-qualified 匹配）与 `run_synth.sh` 的 P-vt 变体口径（unc 0.10、no retime、保层次）⇒ 已落到 `utils/dc_synth.sh`（`DC_USE_VT=1`，commit `ea17318f3`）。
  2. **性能标尺**：vendor CoreMark/MHz **6.373364**（156,903 拍/迭代）与 @2.5 GHz **MET**（`arrival 0.28 = required 0.28`、87,468 µm²、derated 2.70 GHz）作为对照基准，不写入 `spec/`。
- **未取用**：vendor RTL 代码、`spec/` 条目、testbench 结构（本仓 TB 自建）。
