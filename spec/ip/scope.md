---
title: OpenPif（原 OPENPIF）设计范围（scope）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-12
audience: both
direction: both
tags: [spec, scope, baseline]
related_docs:
  - 变更记录.md
section_meta: []
---

# 设计范围（scope）

## 快速导航

| 我需要… | 章节 |
|---|---|
| 查规格基线与版本 | §1 |
| 查 In-scope 章节与里程碑 | §2、§2.1 |
| 查 Out-of-scope 与多核一致性现状 | §3、§3.1、§3.1.1 |
| 查迭代收敛条件 | §4 |
| 查规格文档索引 | §5 |

> 5 个顶级章节按 doc-format-guard §6.1 触发「拆子目录」建议，**不采纳**：
> 基线 → 范围 → 排除项 → 收敛条件 → 索引是一条必须连读的链，拆开会在每节重复前置定义。

`status: draft` —— **本清单是 living 文档，不提前 freeze**（D-18）：随 loop 迭代调整，每次增删记 `变更记录.md`；整体 freeze 仅在交付时由用户批准。

## 1. 规格基线

| 项 | 值 |
|---|---|
| 唯一规格基线 | 厂商 R3S1 用户手册（PDF，），Rev.11 / 2025-11-05 / 442 页 / A4 / SHA256 `f4d25164…` |
| 转写产物 | R3S1 用户手册机器转写（页锚点 `<!-- page: N -->`，N = PDF 页序） |
| 集成手册 | 厂商 R2S1 集成手册（PDF，82 页；）—— **R3S1 集成手册无公开件**，见 A-16 |
| 版本对照 | R2S1 用户手册转写（superseded，不引页码） |
| 批准 | D-06（基线切换）、D-07（协处理器接口进 M4），见 `spec/design/provenance.md` §2.1 |

## 2. In-scope（按 R3S1 章节组织）

| 章节 | 内容 | 里程碑 | 备注 |
|---|---|---|---|
| 第一章 概述 | 可配置选项、版本表、命名规则 | M1 | 参数取值的唯一来源（表 1.1） |
| 第二章 处理器简介 | 核内子系统、多核/多 cluster 子系统、接口概览 | M1–M4 | 结构框图为主 |
| 第三章 指令集 | RV64I/M/A/F/C/V + 厂商扩展指令 + 协处理器扩展指令 | M1（I）、M2（M/A/F/C）、M3（V/厂商扩展） | **不含 RV64D**（见 §3） |
| 第四章 处理器模式与寄存器 | M/S/U 三态、CSR 全表 | M2 | 含附录 C 全部寄存器 |
| 第五章 异常与中断 | 异常编码、`mtval` 更新规则、中断路径 | M2 | |
| 第六章 内存模型 | 地址属性、SYNC、分页（SV39/SV48、Svnapot、Svpbmt、Svinval）、PMP/ePMP | M3 | |
| 第七章 内存子系统 | L1 I/D cache、L2、TLB、预取、ECC/Parity、§7.5 Cache 操作指令 | M3 | |
| 第八章 矢量计算 | RVV 1.0 实现约束、VLEN | M2–M3 | |
| 第九章 安全设计 | Zone、PMP/IOPMP 隔离、中断分发规则、TEE | M2–M3 | |
| 第十章 中断控制器 | CLINT、PLIC 寄存器与地址映射 | M2 | |
| 第十一章 总线接口 | AXI/ACE Master、LLP、DCP、Outstanding/ID 编码、总线异常 | M4 | |
| 第十二章 协处理器接口 | 指令接口、`cpx0~10`/`vcpx0~10`/`fcpx0~6`、译码、互联场景 | **M4（D-07 附加目标）** | 转写规格见 `coprocessor_interface.md` §9（as-built）；RTL `rtl/coproc/**` 已实现并经单测/定向用例验证，**core 侧未接线**（`COPINSTEE` 位号 UNKNOWN，A-31），接线契约 `plan/wiring_req/coproc.md` |
| 第十三章 调试 | RISC-V debug、§13.3 同步/异步调试、§13.4 厂商扩展调试寄存器（ITR/CUSTOMCS/CUSTOMCMD/COMPID） | M4 | |
| 第十四章 功耗管理 | Power domain、下电流程 | M4 | |
| 第十五章 性能监测单元 | 计数器、`mcountinhibit`/`mcounterwen`/`scountinhibit`、事件表、Ssnpmf | M2（CSR）→ M3（事件） | |
| 第十六章 程序示例 | 启动与同步示例 | M1–M4 | 仅作 TB 参考，不实现 |
| 附录 A/B | 标准/厂商扩展指令术语 | — | 支撑材料（指令语义参照） |
| 附录 C | 系统控制寄存器全表 | — | 支撑材料（CSR 面） |
| 附录 D | 参考实现 多核同步指令与实现 | M4 | |

### 2.1 `misa` 声明 vs 实现（ACT 证据，2026-11-14）

`openpif_core_defs_pkg.sv:53` 的 **依据列的规矩（2026-11-14 教训）**：每一行必须指向**测试结果或 RTL 事实**，不得只引用注释——
注释是二手证据（D 位就曾被过时注释误导，与 `m2_fp_d PASS 1718` 相反）。

`MISA_VALUE = 0x8000_0000_00b4_112d` 原为**手册复位值**（A-32）的忠实照抄，
按用户决策 1-02（2026-11-17）**仅清 bit1（B）**，其余位仍与手册复位值逐位一致；
它不等同于「本轮认证承诺的扩展集合」。两者差额按下表逐位落定
（**B / X 已从「未验证」落为二选一**，依据：RTL 译码走查）：

| 扩展 | misa 位 | 实现状态 | 依据 |
|---|---|---|---|
| A | 0 | **实现** | ACT `rv64i_m/A` 全 MATCH；`openpif_core.sv` OPCODE_AMO |
| B | 1 | **不实现（misa.B 已清 0）** | 全仓检索无 `sh1add/andn/orn/xnor/clz/ctz/cpop/min/max/rol/ror/bset/bclr/binv/bext/bcompress` 译码（仅 AMO 的 MIN/MAX 与矢量 VMIN/MAX 命中检索式）；用户决策 1-02（2026-11-17）：清 `MISA_VALUE` bit1（`0x…112f`→`0x…112d`），避免「声明支持 B、指令却非法」的虚报 |
| C | 2 | **实现** | ACT `rv64i_m/C` 全 MATCH |
| D | 3 | **实现，未认证** | **硬证据**：`verification/testcases/directed/m2_fp_d/`（A-17b，PASS 1718 MATCH）+ `rtl/fpu/openpif_fpu.sv` 的 `FPU_FMT_D` 9 处 + `openpif_fpu_defs_pkg.sv` 6 处；`core_defs_pkg.sv:52` 旧注释「D 位仅信息性」已于 2026-11-14 订正为事实 |
| F | 5 | **实现，未认证** | `rtl/fpu/**` 存在；本轮 ACT 未跑 F 类（yaml 未声明 F） |
| I | 8 | **实现** | ACT `rv64i_m/I` 全 MATCH |
| M | 12 | **实现** | ACT `rv64i_m/M` 全 MATCH |
| Q | 16 | **不实现** | 无 quad-precision FP |
| S / U | 18 / 20 | **实现，未认证** | MMU/S 态与 U 态用例存在；本轮 ACT 未覆盖特权态 |
| V | 21 | **实现（门控）** | VU 适配器接入；`core.sv` 的 `g_misa_v_err` 断言要求 bit21 与 VU 同生共死（G-1）；本轮 ACT 无 V 类通过记录 |
| X | 23 | **实现** | 厂商扩展统一走 custom-0（`OPCODE_CUSTOM0 = 7'h0b`，26+ 条指令，`openpif_core_defs_pkg.sv:457`）；X 位即「存在厂商自定义指令」 |

> 处置约定：**除 B 位外不改 `MISA_VALUE`**（其余位保持手册复位值）。
> 例外：bit1（B）已按用户决策 1-02（2026-11-17，见 A-226）清 0——本实现无
> Zba/Zbb/Zbs 译码，保留置位即「声明支持 B、指令却非法」的虚报。
> 上表「不实现/未认证」的扩展在
> `verification/testcases/riscv/act4/openpif/openpif_isa.yaml` 的 `ISA` 字段不声明（= 不申请认证），
> 差额由 ACT 报告的「未实现及理由」节与 `verification/testcases/riscv/waivers.md` W-02 承载。

## 3. Out-of-scope

> **2026-11-14 取消全部「不需要补」判定**（详见 `变更记录.md` 同日条目）。
> 原先列在本节的 ACE / DCP / LLP / TEE / power domain / ICG / DFT / 多发射 / multi-cluster / APB 调试总线 /
> AXI outstanding / 1:N 时钟分频 / 观测信号 / 端口契约缺项**全部转为 in-scope 待实现项**，
> 工作化清单见 `plan/ongoing/gap_items_{A,B,C}.md` 与 `plan/ongoing/gap_master.md`。
> **TEE 更正**：§2 第 42 行原本就把「第九章 安全设计（Zone、PMP/IOPMP 隔离、中断分发规则、TEE）」列为
> **in-scope M2–M3**；此前台账中给它的「不阻塞」是优先级标签被误读为「不实现」，现纠正为 **M3 阻塞项**。
>
> **2026-11-14 用户补充指令（明确排除）**：**GUI、代码生成器、IP 打包结构 不需要实现**
> （它们属交付工具链，不是 RTL 功能）。本节排除项 = 输入边界（厂商包、第三方仓）+ 手册已删除的 RV64D
> + 这三类工具链产物。
>
> 本节仅保留**非实现选择**的三类排除：

| 项 | 理由 |
|---|---|
| RV64D 双精度浮点 | **已实现且保留**（用户 2026-11-14 明确：「RV64D 如果已经实现就不要删除了」）。实现依据 A-17b（`fmt=01` 26 条 + `FLD/FSD` + S/H↔D 转换）；`m2_fp_d` PASS 1718 MATCH。**不再投入新工作、不列为缺口**；此前「保持不实现」的表述按本条覆盖 |
| OPENPIF 厂商交付包 `R2S1P6_release1112.tar.gz` | 输入边界排除（D-02） |
| 第三方实现仓 | 输入边界排除（D-02） |
| R2S1 独有内容（如 `ShareBus`、`MSECCFGH`、`MSCONTEXT`） | 已在新基线删除，不实现 |
| 手册未覆盖的实现细节（微架构资源、编码细节） | 写入 `spec/design/assumptions.md`，不得凭空补全 |

### 3.1 多核一致性 as-built 状态（2026-11-14 原表；2026-12-05 更正）

> [!WARNING]
> **2026-12-05 更正（`I-SOC-FEAT`）**：以下表格取自**多核变体载荷**（OPENPIF
> `newtest@c2a587ef`）的落盘产物，**本树没有对应 RTL**。逐项核实（VERIFIED，2026-12-05）：
> `rtl/cluster/openpif_coh_l2.sv`、`rtl/cluster/openpif_coh.sv`、`rtl/cluster/openpif_cluster_ace.sv`、
> `rtl/cluster/openpif_ace_snoop_arb.sv`、`rtl/ciu/openpif_ciu.sv`、`rtl/tee/**` 均**不存在**；
> `git log -- rtl/cluster/openpif_coh_l2.sv` 为空（该路径在本仓历史中从未出现）。
> 因此原表的「已实现」对本树不成立，**不得作为 as-built 引用**；保留原文只为不丢失
> 多核变体的历史证据链。当前 as-built 见 §3.1.1，分阶段目标见 `ace.md` §3。

#### 3.1.1 本树 as-built（2026-12-05）

| 能力 | 本树 as-built | 证据 |
|---|---|---|
| 多 hart 结构 | 1–4 hart 可配；cluster 例化 `N_CORES` 个核，共用单时钟 | `rtl/cluster/openpif_cluster.sv` 文件头、`N_CORES` 参数 |
| L2 归属 | **每核私有** L2（非共享） | `rtl/core/openpif_core_top.sv:3694`（`u_l2_top`） |
| 核间一致性硬件 | **无**：无 snoop 接收（AC/CR/CD）、无 DVM、无全局监视器、无 `MSMPR` | `ace.md` §2.4、§3.1 |
| ACE 出向 | ACE-lite 主口（`AxSNOOP`/`AxDOMAIN`/`AxBAR`），逐核引出 | `rtl/cluster/openpif_cluster.sv:89`–`:130`、`ace.md` §2.2 |
| 多 hart 验证面 | 2-hart AMP（各跑各的镜像）已验证（审计结论 `I-SOC-FEAT`）；**无 SMP 一致性用例** | `verification/testcases/directed/` 无 `m4_coh_*`（该批用例不在本树） |
| 原 C2-2 设计（共享 L2/snoop filter/DVM/AMO 令牌） | **planned**，仅存在于 `../../spec/design/mas_cluster.md` §4.6/§4.7 | `ace.md` §3.2 |
| IOPMP | 已随 main 并入（合并提交 `26c975c40`，当前 main `6bd59cefe`；`rtl/soc/iopmp/*` + `verification/tb/unit/iopmp`，63 checks）；SoC 顶层未例化 | `iopmp.md` §1.1 |
| 文件清单漂移 | `designs/openpif/code/design/filelist/openpif_rtl.f:53`–`:70` 仍列 `rtl/ciu/*`、`openpif_coh_l2*` 等不存在的文件（样例载荷残留） | `ace.md` §3.2 |

> 以下为 2026-11-14 原表（多核变体口径），已按上条更正作废「已实现」判定。


> [!IMPORTANT]
> **scope change 已获批准（`D-M4-01`，用户决策 `1-03`，2026-11-13）**；C1 交付
> non-shareable-only，硬件一致性由 **C2** 补齐（见 M4 计划文档§5.5）。
> **C2-2 主体已于 2026-11-13/14 落地**（共享 L2、严格 inclusive 反标、snoop filter
> presence、跨核 LR/SC 全局监视器、DVM 的 TLB-ALL + PICI 广播、簇级 AMO 令牌
> `C2-2e`），逐行证据见下表 ⇒ **M4 的一致性判据的「功能面」部分已满足**。
> **完整 PASS 尚待门禁项收口**：C2-9（lint 零未豁免）与 C2-10（official `--all` 19/19）
> 以及本节表末 4 项缺口见「结论口径」段；在这些项与全量回归（89 例）转绿之前，
> 一致性判据记为 **CONDITIONAL**，转 PASS 的判据写在同一段。仍未覆盖的项在
> 表末「C2-8」行与本节「结论口径」段逐条列出（`SMPEN=0` 端到端用例、ACE 跨
> cluster、L2 ECC）。变更前/后、影响面与回滚方式见 `变更记录.md` 第五波的
> 「scope change `D-M4-01`」条目。

> 本节是**答案性表格**：任何「哪些一致性功能没实现」的问题，以此表为准（as-built，
> 带证据）。C2-1 已于 2026-11-13 落地（见 `变更记录.md` 第六波）。

| 项 | 状态 | as-built 说明（含证据） |
|---|---|---|
| **L1D 跨核写后失效**（广播 snoop-inval，不回数据） | **已实现（C2-1 路径；默认 `SHARED_L2=1` 时由 C2-2 的 `openpif_coh_l2` 承担）** | 默认 `SHARED_L2=1` 时由 `openpif_coh_l2` 的写前/写后失效（presence ∩ SMPEN，见下面各行）承担；`SHARED_L2=0` 回退路径保留 `rtl/cluster/openpif_coh.sv`（单飞序列：本核 L2 `T_CMO FLUSH` → 各目标 L2 FLUSH → 各目标 L1D `snoop(Invalidate)` → 全 ack 释放）+ `rtl/ciu/openpif_ciu.sv` 真转发 + `MSMPR.SMPEN` 门控（复位 0，R3S1 p157）。证据（Verilator，`signature: MATCH`）：`m4_coh_sb` PASS 1394、`m4_coh_mp` PASS 2645（`logs/sim/m4_coh_sb/sim.log`、`logs/sim/m4_coh_mp/sim.log`）；单测 `verification/tb/unit/tb_openpif_coh.sv` 的 C1–C6 + 负向注入 `+inject=no_ack` / `no_cmo_done` / `always_bcast`（必须变红） **【2026-11-14 更正】本条的 C2-1 分支当前无任何现行证据**：现行流程（`utils/rtl_sim.sh --top openpif_cluster`）**不下发** `-GSHARED_L2=0`，而 `openpif_coh` 位于 `openpif_cluster.sv:996` 的 `else begin : g_coh_priv`（`if (SHARED_L2)` 在 `:659`，默认 `SHARED_L2=1'b1`，`:85`）⇒ C2-1 配置**零 elaborate、零覆盖**。此处引用的 `m4_coh_sb`/`m4_coh_mp` 是**机制无关的 litmus**（C2-1 只作动机，见 `verification/testcases/directed/m4_coh_sb/README.md`），不带 `-GSHARED_L2=0` 时只可能测到 C2-2，故这些 PASS **不能算作 C2-1 分支的证据**（也不宜反过来说它们「属于切换前历史」——用例本身无法区分）。处置：解冻后用 `OPENPIF_EXTRA_VARGS="-GSHARED_L2=0"` 重跑该 litmus（机制无关故两种配置都适用）+ `m1_boot` 冒烟。 |
| **共享数据语义** | **已实现（限 PMA shareable 窗口）** | `openpif_core_defs_pkg::openpif_pma_sh()`，窗口 `openpif_params_pkg::SHARE_BASE/SHARE_END` = `0x8000_0000..0x87FF_FFFF`（A-154，手册未给编码来源 ⇒ UNKNOWN，按段 0 cacheable DRAM 区推定）。参与广播的判据 = `pma_sh && !pma_nc && !pma_so`（三者皆既有语义）。窗口外的页保持 C1 行为（软件维护） |
| **L2 归属** | **已实现（C2-2）** | `rtl/cluster/openpif_cluster.sv` 的 `g_coh_shared`（`:659`）实例化**唯一**的 `openpif_l2 #(.INCL_EN(1'b1))`（`:754`–`:756`）：4 × CIU L2 口 → `openpif_l2_arb` → 共享 2 bank L2 → `openpif_busif` → AXI4，符合 R3S1 p88「4 核共享一个 L2」。拓扑与事务契约见 `../design/mas_cluster.md` §4.6/§4.6.1。证据：`m4_coh_mp` PASS 2645 + MATCH、`m4_coh_lrsc` PASS 2880 + MATCH、`m5_cmo_mp_conc` PASS 10419 + MATCH（4 hart 并发整表 CMO 不死锁） |
| **L1D ↔ L2 严格 inclusive / snoop filter presence** | **已实现（C2-2）** | `openpif_l2 #(.INCL_EN(1))` 在缺失分配前经 `l2_inc_evict_*` 反标受害者；`openpif_coh_l2` 的 `i_evict_vld/o_evict_ack`（`rtl/cluster/openpif_coh_l2.sv:115`–`:117`）把持有者全部失效后才放行 L2（R3S1 p92）。snoop filter = presence 影子目录（64 项，`openpif_coh_l2.sv:184`；`N_PRES=64`，只允许保守超集，容量不足退化为全广播）。证据：`m4_coh_evict` PASS 32909 + MATCH（L2 set 冲突驱逐后读者必须看到脏行写回值；负向：把驱逐换成 `th.dcache.iva` → FAIL 33078） |
| **跨核 LR/SC（全局 exclusive monitor）** | **已实现（C2-2）** | `openpif_coh_l2` 的全局监视器（行粒度 `PA[PAW-1:6]`：`i_rsv_set_*` `:131` / `o_rsv_clr` `:133`）→ core 的 `i_core_rsv_clr_ext`（R3S1 p92）。证据：`m4_coh_lrsc` PASS 2880 + MATCH（VCS PASS 2876，`logs/sim/vcs/m4_coh_lrsc__cohc22/`，`sig.diff` 空）：P1 跨核写打断保留 ⇒ `sc.d` 必须失败；P2 无干扰 ⇒ 必须成功 |
| **`sfence.vma` / `fence.i` 的 DVM 广播** | **已实现（C2-2d）** | `openpif_coh_l2` 的 DVM 五入五出（`openpif_coh_l2.sv:120`–`:125`）：TLB-ALL / PICI / SYNC 广播给 `~initiator`，聚合 `i_dvm_done` 后回 1 拍 `o_dvm_ack`；`MHINT.*_BROAD_DIS` 只清空目标但仍回 ack；核侧接线 `openpif_cluster.sv:243`–`:246`、`:433`–`:440`、`:947`–`:949`（R3S1 p135）。证据：`m4_coh_dvm` PASS 5702 + MATCH（VCS PASS 5789，`logs/sim/vcs/m4_coh_dvm__cohc22/`，`sig.diff` 空）：P3 远端 `sfence.vma` 迫使本核重走查、P5 远端 `fence.i` 迫使本核重新取指 |
| **跨核 AMO 全局原子性**（`amoadd.*`） | **已实现（C2-2e）** | 簇级 AMO 令牌：`openpif_coh_l2` 的 `i_amo_req_vld/i_amo_req_pa`（`:141`–`:142`）→ `o_amo_gnt`（`:147`；**电平**授权，`SMPEN=0` 的 hart 组合直通＝退化 as-built），尾判据 `amo_line_pend()`（`:285`）要求「本 hart 对该行的在飞写广播完成」才放行；LSU 侧新增 `LS_AMO_ACQ` 状态（`rtl/core/openpif_lsu_m3.sv`）。不变量（N hart × M 次同址 `amoadd` ⇒ `N·M`）与握手见 `../design/mas_cluster.md` §4.7（R3S1 p91–92「cacheable 锁由硬件保证」）。证据：`m4_amo_coh` PASS 22629 + MATCH（**4 hart** × 100 次 `amoadd.w`：X=400、4 hart 旧值和=79800=0+…+399、旧值平方和=21253400、4 hart 全员 done 后回读均 400）；负向注入两条（令牌永远 grant → 117/23661/117、位图 0xF，FAIL 11045；去尾判据 → 252/42949/252、位图 0xF，FAIL 17550） |
| **CMO 的跨核作用域（按行，L2CACHE 作用域）** | **已实现（C2-2）** | `th.dcache.cva/civa/iva` = L1D 单行 cacheop + L2 子操作 0/1/2（`../spec/cmo.md` §3/§4；R3S1 §18.4.5/§18.4.8/§18.4.9）；整表 flush 的簇级互斥见 `../design/mas_cluster.md` §4.6。证据：`m4_coh_cmo` PASS 3732 + MATCH（clean→invalidate 之后回读必须来自存储器；负向删 clean → FAIL 3685）；整表 `dcache.ciall/call` 面由 `m5_cmo` PASS 27149 + MATCH、`m5_cmo_mp` PASS 25845 + MATCH、`m5_cmo_mp_conc` PASS 10419 + MATCH 覆盖。S 态许可/陷阱面见 `m4_smode_fence_cmo` PASS 7965 + MATCH |
| **`SMPEN=0` 屏蔽监听**（核不被 snoop、数据可能陈旧但**不崩**） | **已实现，缺 hart 级定向用例（C2-8）** | RTL 门在 `openpif_coh_l2` 的 `i_smpen`（`:98`；广播目标 = presence ∩ SMPEN）与 CIU 发送侧掩码（R3S1 p157）。确定性覆盖只有单测 `verification/tb/unit/tb_openpif_coh.sv`：C1（全 0 ⇒ 完全不广播）、C3（目标里 SMPEN=0 的核被跳过）、负向 `+inject=always_bcast`（C1 必须红）。**缺口**：真实 cluster 上「4 hart 中 1 个 `SMPEN=0`，其余照跑且不崩」的端到端用例未建（`../../plan/m4_plan.md` C2-8 记「未建用例」），owner 待指派 |
| **ACE coherency 事务**（`ARSNOOP/AWSNOOP/AC/CR/CD`） | **明确 out-of-scope（暂）** | 手册 R3S1 p133–135 列出事务类型；**跨 cluster** 一致性不在本仓当前阶段范围（`§1` 的输入边界），C2-2 只做簇内共享 L2 + snoop/DVM |

**结论口径（2026-11-14 as-built）**：**C2-2 主体已落地**，下列性质「已由硬件保证」并有
用例证据（用例 + 拍数 + MATCH 见上表逐行）：

1. 同一条 shareable 行上的跨核写→读（含 CMO 之后的重取）；
2. 共享 L2 为唯一一致性点（`SHARED_L2=1` 默认）+ L2 驱逐反标所有 L1D 副本（严格 inclusive）；
3. 跨核 LR/SC（全局监视器）与**跨核 AMO**（簇级令牌，C2-2e）；
4. `sfence.vma`（TLB-ALL）/ `fence.i`（PICI）/ `sync` 的 DVM 广播。

因此 **M4 的一致性判据记为 CONDITIONAL**（功能面已满足：`m4_coh_sb` / `m4_coh_mp` /
`m4_coh_lrsc` / `m4_coh_dvm` / `m4_coh_cmo` / `m4_coh_evict` / `m4_smode_fence_cmo` /
`m4_amo_coh` 全 PASS + `signature: MATCH`）。

**转 PASS 的判据（三项全绿才改这一句）**：① 全量回归：`utils/regress.sh` 枚举到的 **directed 全例**全部 PASS（以 `regress.sh --list` 的实际集合为准，**不写死数字**——2026-11-14 实测 73 例，`logs/regress/regress_20261113T170222Z` 为 72/72 PASS，差额为当时尚未构建 hex 的新例）；
② C2-9 lint 零未豁免；③ C2-10 official `--all` 19/19。

**仍不覆盖（显式清单，逐条给缺口与归属）**：

| # | 缺口 | 现状 | owner / 归属 |
|---|---|---|---|
| 1 | `SMPEN=0` 的**端到端**用例（C2-8） | RTL 门已实现；只有单测 `tb_openpif_coh` C1/C3 + `always_bcast` 反向注入 | 待指派（`../../plan/m4_plan.md` C2-8「未建用例」） |
| 2 | ACE coherency 事务 / 跨 cluster 一致性 | 未实现 | **out-of-scope**（`§1` 输入边界；只在簇内做共享 L2 + snoop/DVM） |
| 3 | L2 ECC 编解码与 ECC→PLIC 源 1 | 未实现 | GC-07（S7） |
| 4 | cache-to-cache 数据供给（失效方回数据） | 未做（每次经存储器往返） | 已批准简化，只损性能 |
| 5 | C2-9 lint 豁免 / C2-10 official 回归 | 见 `../../plan/m4_plan.md` C2-9/C2-10 各自状态 | `CohC2` |

详细序列与边界见 `../design/mas_cluster.md` §4.5（C2-1 回退路径）/ §4.6（C2-2 共享 L2）/
§4.7（C2-2e AMO 令牌）/ §8.2（G-C1-1）。

## 4. 迭代收敛条件（替代原「冻结条件」）

每轮 loop 结束时检查；不满足则下一轮继续迭代，不做 freeze：

1. 上表 in-scope 每条有手册章节出处；UNKNOWN 有处置（assumption 或 out-of-scope）。
2. Out-of-scope 每条有理由且已登记。
3. 本轮 `spec/design/arch_review.md` 无 BLOCKER。
4. 回归（ISS riscv-tests + RTL lint/sim）相对上一轮无退化。
5. 变更全部记入 。

**整体 freeze**（交付前，一次）：用户确认 `status: approved` 后进入交付冻结。

## 5. 规格文档索引（P1 抽取产物）

| 文档 | 覆盖 | 状态 |
|---|---|---|
| `isa.md` | R3S1 第 3 章：13 个扩展的支持程度、门控、实现要点、gate 清单 | draft |
| `csr.md` | 第 4 章：模式/寄存器组织、CSR 分类、访问权限与 WARL | draft |
| `exceptions.md` | 第 5 章：cause 编码、优先级、mtval、委托、xret | draft |
| `memory_model.md` | 第 6 章：SYSMAP 地址属性、SYNC、页表、PMP/ePMP | draft |
| `cache_mmu.md` | 第 7 章：L1/L2、TLB、校验、Cache 操作指令 | draft |
| `interrupt_bus.md` | 第 10/11 章：CLINT/PLIC、AXI/ACE、LLP、DCP、中断路由 | draft |
| `ace.md` | 第 11 章 §11.1.7：ACE/ACE-lite 通道、`AxSNOOP`/`AxDOMAIN` as-built、snoop/一致性分阶段目标 | draft |
| `iopmp.md` | 第 9 章 §9.3.1：IOPMP 1.0 子集（SoC 侧总线主设备保护）与 PMP 的层级关系 | draft |
| `zone.md` | 第 9 章 §9.2–§9.3.4：Zone/TEE（`mzoneid`、TEE pad、安全调试、安全中断分组） | draft |
| `debug.md` | 第 13 章：RISC-V Debug 0.13.2 DM/DTM/DMI、APB 调试总线、SoC 集成与复位语义 | draft |
| `coprocessor_interface.md` | 第 12 章 + 附录 B-7 | draft |
| `sram_list.md` | SRAM 清单 20 项 + RAMID 映射 + 行为模型计划 | draft |
| `ip_list.md` | 通用 IP 清单 29 项 + ipgen 可用性结论 | draft |
| `../design/iss_matrix*.md` | ISS I0 矩阵：指令 337 / CSR 126 / 内存映射 | draft |

假设登记：`spec/design/assumptions.md` A-16～A-36（含手册矛盾 A-19/A-20、D 扩展 A-17）。
