---
title: MMU 保留位口径与“合规 ACT 模式”提案（非交付配置）
type: composite
purpose: adr
status: draft
version: "0.1.0"
created: 2026-11-26
audience: both
direction: output
tags: [mmu, sv39, pte, reserved-bits, svnapot, act, waiver]
section_meta: "@meta"
related_docs:
  - ../spec/memory_model.md
  - mas_memory.md
---
# MMU 保留位口径与“合规 ACT 模式”提案
## 1. 结论摘要
- **2026-12-04 裁决（`I-ACT-SV39-BUG`）——交付态转为规范口径**：
  `MMU_NONLEAF_AD_FAULT=1`、非叶 `PTE[63]`(N) 与 `PTE[62:61]`(PBMT) 非 0 ⇒ **page fault**；
  `MMU_SVNAPOT=1`（`X-03-02`）。叶子 `menvcfg.PBMTE=0` 时 PBMT 非 0 **仍按 A-47 忽略**
  （Linux `PAGE_KERNEL_IO` 兼容）⇒ 本项叶子/非叶**分开判**（`r_pbmt_rsv` 内置 `!r_leaf`）。
  原“忽略非叶保留位”的 waiver（`I-283`）**作废**；`I-208` 的 3 条 waiver 项同时撤销。
- ACT 三例（`nleaf_pte_DAU_Smode`/`_Umode`、`nleaf_pte_reserved_Smode`）**已转绿**
  （sv39 子集 39 pass/17 fail → **42/14**）；官方 `smoke_bus` 的红法用**厂商语料补丁**消解
  （`verification/tb/vendor/patches/nonleaf-pte-ad.patch`：建表宏非叶 `0xc1`→`0x1`），official **19/19 PASS**。
- 落地：`rtl/mmu/openpif_mmu_pkg.sv` + `openpif_ptw.sv`（提交 `675bf7028`，分支 `t/acttrue`）；
  回归钉 `verification/testcases/legacy/directed/m6_mmu_nonleaf_ad` 已翻转为“非叶 `A/D` ⇒ 页错误 13”，
  中间级仍写 `0xC1` 的 `m3_smode_fetch` / `m3_sum_udata` 同步改为仅 `V`。
- 下文 §2–§4 保留原提案与 A/B 作为演进记录；正文中标注“旧”的条目已作废。
## 2. 口径差异与受影响用例
### 2.1 两套语义
**2026-12-04 起本项目取右列（Sail/规范）口径**；唯一例外：`PTE[62:61]` 的**叶子**在
`menvcfg.PBMTE=0` 时仍取左列（A-47/M-U14，忽略并按 PMA 处理）。

| 位置 | 旧基线（Priv 1.10 / 厂商手册） | ACT（Sail，更新版语义）= 现交付 |
|---|---|---|
| 非叶 `D/A` | §4.3.2 只要求**软件** MUST 清零，不要求硬件报错；手册 §6.2.3 第 2 步未列为保留位 | 视为保留位，置位 ⇒ page fault |
| 非叶 `U` | 同上 | 同上 |
| `PTE[63]`（`N`） | 手册表 1.3 称 Svnapot 1.0 支持；**签核契约未声明** ⇒ 未实现即保留位 | 非叶 `N=1` ⇒ page fault（叶子按 NAPOT 编码判定） |
| `PTE[62:61]`（PBMT） | 需 `menvcfg.PBMTE=1`；`=0` 时按 PMA 处理（**忽略 PBMT**，A-47/M-U14 已决） | 非叶非 0 ⇒ page fault；**叶子仍取左列**（A-47 保留） |
### 2.2 现状实现（as-built，提交 `675bf7028`）
`rtl/mmu/openpif_mmu_pkg.sv` + `rtl/mmu/openpif_ptw.sv`：

| 项 | 门控值 | 行为 |
|---|---|---|
| `MMU_SVNAPOT` | 1 | 叶子 `N=1` 且 level 0 / `ppn[3:0]=1000b` ⇒ 生效（64 KiB）；其它 NAPOT 编码 ⇒ page fault（`r_napot_err`） |
| `MMU_NONLEAF_AD_FAULT` | **1** | 非叶 `A/D` 任一置位 ⇒ page fault（`r_nonleaf_ad`）；置 0 只用于历史 A/B |
| 非叶 `U` | 1 | `r_nonleaf_u` ⇒ page fault（`MMU_NONLEAF_U_FAULT`） |
| 非叶 `PBMT`（bits 62:61） | 判 | 非 0 ⇒ page fault（`r_pbmt_rsv` 的 `!r_leaf` 项；非叶无内存类型语义） |
| 叶子 `PBMT`（`PBMTE=0`） | 忽略 | 按 PA 的 PMA 处理（A-47）；`PBMTE=1` 且 `PBMT=3` ⇒ page fault（`r_pbmt_rsv`） |
| 非叶 `PTE[63]`（`N`） | 判 | `r_nonleaf_n` ⇒ page fault；XT 遗留 MT 编码（bit60 同现）由 `r_xt_mt` 豁免 |
| `bits 60:54` 非 0 | 判 | page fault（`r_reserved_err`，`r_xt_mt` 豁免） |
### 2.3 受影响的 ACT 例（4k 语料实测）
| 例 | 旧观测（归因） | 现状态（`675bf7028`） |
|---|---|---|
| `nleaf_pte_DAU_Smode` / `_Umode` | store 未报错落盘（`x8/x9 bad=0x810`，归因：非叶 `D/A` 忽略） | **PASS**（`tohost=1`，S: retired 3657 / cycles 17315） |
| `nleaf_pte_reserved_Smode` | test8（非叶 bit61）起误放行（`x14 bad=0x880`，归因：非叶 PBMT/`N` 忽略） | **PASS**（全 20 test） |
| `svpbmt_disabled_Smode` | test1_load `x15=0x810`（叶子 PBMT 且 `PBMTE=0`） | 仍红：A-47 叶子口径（本页 §2.1 例外项），非缺陷 |
`I-208` 的 3 条 waiver 项（DAU×2、reserved×1）已随本裁决撤销；`canonical_{S,U}mode` 属
`I-206`（`VA_W=39` 截断），与本口径无关。
## 3. 为什么不做成交付态默认（参考 TB 全量例 A/B）
> **旧记录（2026-11-30 之前的依据，已被 §1 取代）**：本节说明当时为何把 strict 放在
> `QY_MMU_ACT_STRICT` 后面。2026-12-04 改用“厂商语料补丁 + strict 交付”后，参考 TB 19/19 仍 PASS。
### 3.1 实测（`--local --jobs 8`，私有 worktree，厂商件与主树同源）
| `MMU_NONLEAF_AD_FAULT` | 参考 TB 全量例 | 关键现场 |
|---|---|---|
| 0（交付态） | **19 PASS / 0 FAIL** | `smoke_bus PASS`、`MMU PASS 2484` |
| 1（实验） | **18 / 1** | **`smoke_bus` FAIL 12212**：`crt0 __fail ← trap cause=0xc @0x27f8` |
### 3.2 依据
`smoke_bus` 的红法即历史缺陷 **D-MMU-NLAD**：厂商镜像的中间级表项写 `0xc1`（V|A|D，
`vendor_tb/tests/cases/MMU/ct_mmu_basic.s:97`），`mret` 进 S 态后首条取指即报
`mcause=12`。非叶 `PTE[63]` 若判错，同理会与厂商 `_PAGE_IO_CUST`（bits 63|60）一类镜像
的兼容预期冲突（该组合已被 `r_reserved_err` 的 bit60 检查拦下，风险较低）。
## 4. 提案：编译期“合规 ACT 模式”
> **2026-12-04：本节提案作废** —— §4.1 的子项已并入交付态（§1/§2.2），
> `QY_MMU_ACT_STRICT` 不再需要；保留本节仅作演进与回滚依据。
### 4.1 开关与语义
```text
+define+QY_MMU_ACT_STRICT=1     # 仅评估/合规分支；交付镜像禁止
```
| 子项 | 实现要点 | 现状 |
|---|---|---|
| 非叶 `A/D` ⇒ page fault | `r_nonleaf_ad` 已存在，受 `MMU_NONLEAF_AD_FAULT` 门控 | 已有（`QY_MMU_NLAD_FAULT`） |
| 非叶 `PTE[63]` ⇒ page fault（未实现 Svnapot 时） | `r_page_fault |= !r_leaf && !MMU_SVNAPOT && r[63]` | **本提案新增（约 1 行）** |
| 叶子 `PTE[63]` ⇒ page fault | `r_napot_err`（`MMU_SVNAPOT=0`） | 已有（交付态即生效） |
### 4.2 使用约定
1. `QY_MMU_ACT_STRICT` 只允许在评估/合规分支打开，交付镜像禁止；
2. 打开后必须重跑参考 TB 全量例，并接受 `smoke_bus` 变红，或改用中间级 PTE 不带 `A/D` 的镜像；
3. 打开后 `nleaf_pte_DAU_{S,U}`、`nleaf_pte_reserved_S` 三例转绿（`_Umode` 两例另需
   `I-215` 的前端 trap 归属修复，已由 `I-214` 覆盖后转绿）；
4. 与 `MMU_SVNAPOT` 正交：声明 Svnapot 的构建不受 strict 影响（strict 只作用于“未声明”的构建）；
5. 影响面：纯组合判断，无时序/面积影响，只在收尾 `r_page_fault` 汇总处多一项或门。
### 4.3 后续
- 若 R3S1 手册或客户要求“严格保留位”，把 §4.1 子项并入交付态，并同步收敛
  `spec/ip/memory_model.md` §4.8 的 M-U 未决项、更新 `I-208` 台账状态。
- 若后续声明 Svnapot/Svpbmt 扩展（`implemented_extensions` 增加），需同时改
  `MMU_SVNAPOT` 门控与 `spec/ip/memory_model.md` §3.4。
