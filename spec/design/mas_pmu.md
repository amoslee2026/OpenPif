---
title: PMU 微架构（openpif_pmu）
type: composite
purpose: mas
status: draft
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, pmu, hpm, sscofpmf, ch15]
related_docs:
  - ../spec/pmu.md
  - ../plan/wiring_req/pmu.md
  - ../spec/csr.md
  - assumptions.md
section_meta: []
---

# PMU 微架构（`rtl/core/openpif_pmu.sv`）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道模块边界与「谁存什么」 | §1–§2 |
| 看数据通路与每拍动作 | §3 |
| 查组合路径/扇出与代价 | §4 |
| 知道与 csr/core 的接口契约 | §5 |
| 知道为什么这么切（替代方案被否的理由） | §6 |
| 知道验证策略与负向自检 | §7 |
| 知道遗留风险 | §8 |

## 1. 职责边界

```text
                ┌───────────── openpif_csr（既有，CoreWiring 持有）─────────────┐
                │ mcycle/minstret 存储 · mcounteren/scounteren · menvcfg.STCE │
                │ mxstatus（OFINT/PMD 视图）· mip.LCOFIP · CSR 译码/权限总入口 │
                └───────▲────────────────────────────▲───────────────────────┘
       o_mcycle_en/     │ i_mcycle/i_minstret/       │ i_pmu_claim/rdata/illegal
       o_minstret_en    │ i_mcounteren/i_scounteren  │ i_csr_*（同一 CSR 端口）
       o_scycle_we...   │ i_ofint/i_stce             │
                ┌───────┴────────────────────────────┴───────────────────────┐
                │                      openpif_pmu                              │
                │ 29×mhpmcounter(64b) · mhpmevent0/2/3..31 · mcountinhibit     │
                │ mcounterwen · mhpmcr · mhpmsr/mhpmer · stimecmp · 触发状态机 │
                └───────▲────────────────────────────▲───────────────────────┘
      i_evt_pulse[63:0] │                            │ o_lcofi / o_stip / o_pmd_*
      （L1I 2 + L1D 4） └──── core 的组合事件总线 ────┘
```

**唯一存储原则**：`mcycle`/`minstret` 只有一份（在 csr），PMU 用「门控 + 读值」
协作；其余 ch15 状态只有一份（在 PMU）。任何一侧复制另一侧的状态都会导致
「软件写 A、硬件看 B」的发散。

## 2. 状态清单

| 状态 | 位宽 | 复位 | 说明 |
|---|---|---|---|
| `hpm_q[8]` | 8×64b | 0 | `mhpmcounter3..10`（索引 = 计数器号 − 3）；11..31 读 0 `@spec-ref rtl/common/openpif_params_pkg.sv:280` |
| `ev_q[32]` | 32×64b，实际有效 32b/项 | 0 | `{OF,MINH,SINH,UINH}` + 事件号；0/1/2 槽位只用高 4 位 |
| `mcountinhibit_q` | 32b | 0 | bit1 恒 0（WARL） |
| `mcounterwen_q` | 32b | 0 | bit1 恒 0（WARL） |
| `mhpmsr_q`/`mhpmer_q` | 2×64b | 0 | 触发 PC |
| `stimecmp_q` | 64b | 全 1 | Sstc |
| `ts_q`/`sce_q`/`pmd{m,s,u}_q`/`tme_q` | 7b | 0 | `mhpmcr` 字段 |

合计 ≈ 2.5 kb 触发器（29×64 计数器占绝大部分），无 SRAM、无多周期通路。

## 3. 每拍动作

```text
组合：
  claim/illegal/rdata   ← 地址译码 + 权限门控（[9:8] 特权、[11:10] 只读、
                          SCE 门控、mcounteren/mcounterwen 门控、STCE/TM）
  ev_ctl[n]/ev_sel[n]   ← ev_q[n]，n=0/2 时被 i_ofint 门控
  cnt_pulse[n]          ← cnt_ok && !inhibit[n] && !模式禁止 && 事件命中（n≥3）
  cyc_wrap/inst_wrap    ← o_mcycle_en && i_mcycle==全1（instret 另加 i_retire）
  trig_active           ← TME 译码（00 恒 1 / 01 TS / 10 PC 闭区间 / 11 恒 0）
  o_lcofi               ← 各 wrap 与「OF==0」的与或（单拍脉冲）
  o_stip                ← i_stce && (i_mtime >= stimecmp_q)
时序（clk 上升沿）：
  1) 触发状态：TME=01 时按退休 PC 置/清 ts_q（停止优先）
  2) 计数器 +1 与 OF 置位（OF==1 时只 wrap 不置位）
  3) cycle/instret 的 OF 置位（仅 OFINT=1）
  4) CSR 写（**放在最后 → 同拍写优先于加一**）
```

## 4. 关键路径与代价

| 路径 | 深度 | 说明 |
|---|---|---|
| `i_csr_addr` → `o_csr_rdata` | 1 级 32:1 阵列读 + 少量门控 | 与 csr 的读路径同拍，EX 级组合返回 |
| `i_evt_pulse` → 计数器 D | 1 级 64:1 mux（每计数器一份）+ 与门 | 29 份事件 mux，是主要面积项 |
| `i_retire_pc` → `trig_active` | 2×64b 比较 + 与 | 只在 TME=10 时进入计数使能 |
| `i_mtime` → `o_stip` | 64b 比较 | 与 PIC 的 stip 在 core 顶层二选一 |

无反馈环：`o_mcycle_en` 只依赖寄存器与输入，不依赖 `i_mcycle` 的比较结果
（`cyc_wrap` 只进 OF/中断，不回头改使能）。

## 5. 接口契约

| 方向 | 信号 | 契约 |
|---|---|---|
| ← csr | `i_csr_addr/is_write/wr_en/wdata` | 与 csr 的 CSR 指令端口**同一组**信号（同一拍、同一退休条件） |
| → csr | `o_csr_claim` | 高 = 该地址由 PMU 应答；csr 的读 mux 与 illegal 必须无条件采纳 |
| ← csr | `i_priv` | **当前特权**（不是 CSR 的目标特权）；同时用于 CSR 权限与计数模式门控 |
| ← csr | `i_mcounteren/i_scounteren` | 授权链权威值（同一拍可见，组合） |
| ↔ csr | `i_mcycle/i_minstret` / `o_mcycle_en/o_minstret_en` | 计数器存储归 csr；`_en` 在加一拍的**同一拍**有效 |
| → csr | `o_scycle_we/o_scycle_wdata`、`o_sinstret_we/o_sinstret_wdata` | 单拍写请求，csr 在**同一** clk 沿落库（写优先于加一） |
| → csr | `o_lcofi` | 单拍脉冲；csr 侧 OR 进 `mip[13]`（软件写 mip 清零） |
| ← core | `i_evt_pulse[63:0]` | `bit[n]` = 事件号 n 本拍一次；无源事件恒 0 |
| → core | `o_stip` | `STCE=1` 时作为 `i_irq_stip` 源；`STCE=0` 时 core 用原 PIC 源 |

## 6. 取舍

| 决策 | 备选 | 否掉的理由 |
|---|---|---|
| PMU 不进 `mcycle`/`minstret` 存储 | PMU 全权持有，csr 只做读 mux | 需要改 `openpif_csr` 的读路径/复位/`time` 依赖，回归面 45 例；收益仅是省 2 个端口 |
| 事件用「号即总线的 bit 位」 | 事件号→计数器号的 CAM 表 | bit 位索引 = 0 逻辑（每计数器一个 64:1 mux），且扩展新事件只改 core 的 OR |
| 事件总线的宽度参数化（默认 64） | 固定 32（`pmu_vu_evt_o` 的宽度） | 事件号到 0x2A，且 8 bit 事件域要能表达「越界不计数」；64 位留出余量 |
| `mhpmevent` 只存 `{63:60,7:0}` | 全 64 位存储 | 手册标 [59:8] 保留；全宽存储会让 WARL 语义与 ISS 的「哑寄存器」不可区分（定向用例无法定位差异） |
| 溢出判定用「加一前的值 == 全 1」 | 在 PMU 里维护一份影子计数器 | 影子会与 csr 发散（A-PMU-8） |
| 触发比较用**退休 PC** | 用取指/执行级 PC | 计数器以「退休」为语义基准（`minstret` 同源）；取指级会重复计数被冲刷的指令 |

## 7. 验证策略

| 层 | 内容 | 状态 |
|---|---|---|
| 单元（`verification/tb/unit/tb_openpif_pmu.sv`） | 10 组、约 90 个断言：复位/claim 正负/WARL 掩码/计数与逐模式门控/OF 与中断/触发/cycle-instret/stimecmp/S 视图与授权链/同拍写优先 | PASS |
| 负向自检 | ① 去 `mcountinhibit` 门控 → 3 FAIL；② 去 `SCE` 门控 → 5 FAIL；③ `scountinhibit` 未授权写改成「写 0」→ 2 FAIL | 三处均红 |
| 定向（`verification/testcases/directed/m5_pmu`） | 与 ISS 语义一致的观测点（`../spec/pmu.md` §7 的 5 条约束） | Verilator PASS 1564 + MATCH |
| VCS（<EDA_NODE>，模块单 top） | `vcs -top tb_openpif_pmu` 编译 + `simv` 运行 | exit 0 + `RESULT PASS` |
| lint | `verilator --lint-only -Wall`：0 error / 0 warning | 已核 |

## 8. 遗留风险

1. **A-PMU-4（OFINT=bit8）**：若后续从 PDF 位图核准出不同位号，只需改
   `plan/wiring_req/pmu.md` §2.5 的一行与 core 的连线，模块本身不变
   （`i_ofint` 是端口）。
2. **`mcounterwen[0]/[2]`**：`scycle`/`sinstret` 的实际落库在 csr；若
   CoreWiring 未接 `o_scycle_we`/`o_sinstret_we`，S 态写会被允许但**不生效**
   （单元 TB 覆盖了转发信号本身，端到端由 `m5_pmu` 覆盖）。
3. **事件源覆盖**：29 个事件里只有 6 个有源（A-PMU-9）。这不是本模块缺陷，
   但会让「按手册配事件号却不计数」的现场看起来像 bug → 用例 README 必须写明。
4. **同拍写优先**：依赖「CSR 写只在退休拍有效」（core 的 `csr_wr_en = csr_wr_req
   && ex_advance`）。若将来改成非阻塞 CSR 写，需重新核对 §3 的第 4 步顺序。

---

## 9 需求表（REQ）

> 只列**本模块冻结、可独立验证**的能力断言（判据见 §10）。计数/溢出/触发的**语义**
> 已由 `mas_backend.md` 的 `REQ-BE-CSR-03`（`AC-CSR-09`…`AC-CSR-11`）覆盖、
> `stimecmp`/权限由 `REQ-BE-CSR-02`/`REQ-BE-CSR-01` 覆盖，本文不重复建条目（见 §10.1）。
> 标准化不确定项（A-PMU-4 位号、19–31 存在性）不进本表。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-PMU-PMU-01` | 事件寄存器 `mhpmevent3..31` 为 WARL：只保存 `{OF[63],MINH[62],SINH[61],UINH[60],Event[7:0]}`，`[59:8]` 读恒 0，写越界事件号不产生计数 | PMU | `AC-PMU-01` |
| `REQ-PMU-PMU-02` | 计数抑制链：`mcountinhibit[n]` 与 `mcounterwen[n]` 逐位关断/放通计数脉冲；两者 bit1 恒 0（`minstret` 不可停、不可写） | PMU | `AC-PMU-02` |
| `REQ-PMU-PMU-03` | 授权链：由 `i_priv` 选 `mcounteren/scounteren` 对应位，S/U 态访问未授权计数器 → `o_csr_illegal=1`（不读数据、不写入） | PMU | `AC-PMU-03`、`AC-CSR-01` |
| `REQ-PMU-PMU-04` | 模式禁止：每计数器 `MINH/SINH/UINH` 在当前 `i_priv` 下禁止计数；禁止期间计数器保持且 `OF` 不变 | PMU | `AC-PMU-04` |
| `REQ-PMU-PMU-05` | 溢出与中断：`OF==0` 且计数器为全 1 时置 `OF` 并出 `o_lcofi` **单拍脉冲**；`OF==1` 后只 wrap 不重复置位；`mhpmevent0/2` 的可见性由 `OFINT` 门控 | PMU | `AC-PMU-05`、`AC-CSR-10` |
| `REQ-PMU-PMU-06` | `mcycle/minstret` 单一存储（在 csr）：PMU 只出 `o_mcycle_en/o_minstret_en`（与加一**同拍**有效）与 wrap 判定，不复制计数器值 | PMU | `AC-PMU-06` |
| `REQ-PMU-PMU-07` | S 影子写转发：`o_scycle_we/o_scycle_wdata`、`o_sinstret_we/o_sinstret_wdata` 为单拍写请求且**写优先于本拍加一** | PMU | `AC-PMU-07` |
| `REQ-PMU-PMU-08` | 状态复位值与 WARL 掩码：`hpm/ev/mcountinhibit/mcounterwen/mhpmsr/mhpmer` 复位 0、`stimecmp` 复位全 1 | PMU | `AC-PMU-08` |
| `REQ-PMU-PMU-09` | 事件总线参数化（默认 64）：`i_evt_pulse[n]` 单拍脉冲计一次；无源事件恒 0；越界事件号不计数 | PMU | `AC-PMU-09` |
| `REQ-PMU-PMU-10` | 触发状态机：`TME` 四种译码（00 恒计数/01 TS/10 PC 闭区间/11 恒 0），比较用**退休 PC**，停止优先于启动 | PMU | `AC-PMU-10`、`AC-CSR-11` |
| `REQ-PMU-PMU-11` | PMD 视图：`mhpmcr` 的 `pmd{m,s,u}`、`ts`、`sce`、`tme` 字段可写可读，并以 `o_pmd_*` 输出给 core | PMU | `AC-PMU-11` |
| `REQ-PMU-PMU-12` | 同拍写优先：CSR 写与计数加一落在同一 clk 沿时，写入值覆盖加一（§3 时序第 4 步最后执行） | PMU | `AC-PMU-12` |
| `REQ-PMU-PMU-13` | CSR 端口契约：命中地址 `o_csr_claim=1` 且 csr 的读 mux/illegal 无条件采纳；`i_csr_*` 与 CSR 指令端口同拍、同一退休条件 | PMU | `AC-PMU-13`、`AC-CSR-02` |

## 10 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-PMU-01` | `mhpmevent` WARL | 写 `{OF,MINH,SINH,UINH,Event}` 后逐位读回；写 `[59:8]` 全 1 后读回 0；`Event=0` 时该计数器不增 | MAS §2 |
| `AC-PMU-02` | 抑制链 | `mcountinhibit[n]=1` 或 `mcounterwen[n]=0` 时计数器不变；两寄存器 bit1 读回恒 0（写 1 无效） | MAS §2、§3 |
| `AC-PMU-03` | 授权链 | U 态读 `hpmcounterN` 且 `scounteren[N]=0` → `o_csr_illegal=1`；置 1 后同址可读且回真实值；S 态同理用 `mcounteren` | MAS §3、§5 |
| `AC-PMU-04` | 模式禁止 | `MINH=1` 时 M 态计数脉冲被抑制；`SINH/UINH` 分别对 S/U 生效；禁止期间计数器与 `OF` 均保持，恢复后继续累加 | MAS §3 |
| `AC-PMU-05` | 溢出脉冲 | `OF=0` 且计数到全 1 的下一拍 `OF=1`、`o_lcofi` 恰 1 拍高；`OF=1` 时溢出只 wrap、`o_lcofi` 不再拉高；`OFINT=0` 时 `mhpmevent0/2` 不可写 | MAS §3、§5 |
| `AC-PMU-06` | cycle/instret 分工 | `o_mcycle_en` 在加一当拍为 1，`i_mcycle` 全 1 当拍产生 wrap；`minstret` 另需 `i_retire`；PMU 内部无 `mcycle` 影子寄存器（写 `mcycle` 后下一拍读到新值 +1） | MAS §1、§3、§5 |
| `AC-PMU-07` | S 写转发 | 写 `scycle/sinstret` 时 `o_scycle_we`/`o_sinstret_we` 单拍为 1 且 `wdata` 正确；同拍计数加一时最终值为写入值（不加一） | MAS §3、§5 |
| `AC-PMU-08` | 复位与 WARL | 复位后 `hpm/ev/mcountinhibit/mcounterwen/mhpmsr/mhpmer` 全 0；`stimecmp` 全 1 | MAS §2 |
| `AC-PMU-09` | 事件脉冲与宽度 | 每拍 `i_evt_pulse[n]` 为 1 时对应计数器 +1（一次一拍）；`i_evt_pulse` 恒 0 的事件号对应计数器不变；`n >= EVT_W` 不产生计数 | MAS §1、§3 |
| `AC-PMU-10` | 触发区间 | `TME=01` 时 `ts` 由退休 PC 置/清（停止优先）；`TME=10` 时 PC 落在 `[mhpmsr,mhpmer]` 闭区间才计数；`TME=11` 恒不计数 | MAS §3 |
| `AC-PMU-11` | PMD/TME 字段 | 写 `mhpmcr` 的 `pmd{m,s,u}`/`ts`/`sce`/`tme` 后读回一致，`o_pmd_*`/`o_tme` 同拍反映新值 | MAS §2、§3 |
| `AC-PMU-12` | 同拍写优先 | 同一拍既有 CSR 写又有事件脉冲：计数器最终值 = 写入值（非写入值 +1） | MAS §3、§5 |
| `AC-PMU-13` | claim/同拍契约 | `i_csr_addr` 命中任一 PMU 寄存器时 `o_csr_claim=1`（其余地址为 0）；`i_csr_wr_en` 与 `i_csr_wdata` 同拍生效、无跨拍延迟 | MAS §5 |

### 10.1 未决（不进 REQ）

1. **`mhpmcounter19..31` 的存在性口径冲突**：`mas_backend.md` 的 `AC-CSR-09`/`UNV-BE-08` 记「3..18 存在、19–31 不存在」，而本文 §2 的阵列是 29×64b（3..31）。两处判据互斥（写成 REQ 会出现「存在」与「不存在」两条相反验收），故 `REQ-PMU-PMU-01`/`AC-PMU-01` 只约束**实现集内**索引的读写与事件映射，存在性待 CSR 线裁定后补。
2. **计数/溢出/触发的语义**已由 `mas_backend.md` 的 `REQ-BE-CSR-03`（`AC-CSR-09`：每事件号可计数、`Event=0` 不计数；`AC-CSR-10`：`OF=0` 溢出中断、`OF=1` 冻结；`AC-CSR-11`：两种触发模式的计数区间）覆盖 —— 本文只在 `REQ-PMU-PMU-05`/`REQ-PMU-PMU-10` 补「脉冲宽度、`OFINT` 门控、退休 PC 比较」等模块级细节，语义本身不重复建 REQ。
3. **`stimecmp`/`o_stip`**：`STCE`/`TM` 门控与非法条件已由 `REQ-BE-CSR-02`/`AC-CSR-08` 覆盖；`o_stip` 与 PIC 的 `stip` 在 core 顶层二选一（§5），属接线选择，不构成本模块需求。
4. **权限与未实现地址**：`AC-CSR-01`（权限矩阵）/`AC-CSR-02`（A-217 未实现地址投递非法指令）已覆盖总入口；本文 `REQ-PMU-PMU-03`/`REQ-PMU-PMU-13` 只覆盖 `mcounteren/scounteren` 授权位与 claim 契约。
5. **A-PMU-4（`OFINT` 位号 = bit8）**：位号来自位图转录，若核准出不同位号只改 `../plan/wiring_req/pmu.md` §2.5 与 core 连线（`i_ofint` 是端口），故位号不进 REQ。
6. **`mcounterwen[0]/[2]` 的端到端落库**：实际写在 csr（`o_scycle_we`/`o_sinstret_we`），是否接线属 CoreWiring（§8 风险 2）；本文只保证转发信号本身（`AC-PMU-07`）。
7. **事件源覆盖**：29 个事件号只有 6 个在 core 侧有线（A-PMU-9），「按手册配事件号却不计数」不是本模块缺陷；哪些事件号有源属 core 侧需求，不进本表。
