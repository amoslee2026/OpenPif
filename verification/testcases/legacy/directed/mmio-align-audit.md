---
title: "MMIO 访问对齐审计（ex_mem_split PMA 修复的影响面）"
type: reference
purpose: "guide"
status: "approved"
version: "1.0.0"
created: "2026-11-14"
section_meta: []
audience: "both"
direction: "output"
tags: [testcase, mmio, alignment, pma, audit]
related_docs:
  - m4_smp_basic/README.md
  - ../../plan/ongoing/gap_master.md
---

# MMIO 访问对齐审计（`ex_mem_split` PMA 修复的影响面）

**背景**：2026-11-14 修复 `rtl/core/openpif_core.sv` 的 `ex_mem_split`，把 **PMA 可达性**并入
拆分判据（设备/强序段的非对齐访问一律报 address-misaligned，与 ISS `unalignedAllowed()` 同口径）。
此前这类访问会被**拆分**并在设备上「凑巧能读回」，因此**任何依赖该缺陷的用例都会在修复后变红**。

本文件是该修复的**影响面清单**（可复算）：方法 + 全部命中 + 逐条处置。

## 1 判据与扫描命令（可复算）

一个访问需要处置 ⇔ **两个条件同时成立**：

1. **宽度与地址不自然对齐**：`ld/sd` 要求 `addr % 8 == 0`；`lw/sw` 要求 `%4`；`lh/lhu/sh` 要求 `%2`；
2. **基址落在设备窗**（下表；RAM/低段 SRAM 不算 —— 那些拆分是**预期行为**）。

|设备窗口|基址|来源|
|---|---|---|
|CLINT / MSIP|`0x4004_0000`|`openpif_smp_arb` 的 PIC 窗口译码|
|APB / 设备|`0x1000_0000`|同上|
|PLIC|`0x0c00_0000`|同上|
|debug PB|`0x1f00_5000`|`verification/tb/harness` 白名单|
|APB dummy|`0x0800_0000`|同上|

扫描（在仓根执行；`DEV_RE` 是上面五个基址）：

```python
# 1) 每个用例文件：收集 `li/la_abs <reg>, <device 基址>` 的寄存器集合
# 2) 扫 `(ld|sd|lw|sw|lh|lhu|sh) rd, imm(base)`；按上面宽度判 %W != 0
# 3) 基址寄存器在 (1) 的集合里 ⇒ device 命中，需处置
```

> 2026-11-14 实测（全 `verification/testcases/directed/*/*.S`）：`ld/sd/lw/sw/lh/lhu/sh` 共 **1927** 条，
> 不自然对齐 **32** 条；其中**落在设备窗的 = 1 个用例 3 条**（`m4_smp_basic`，已修）。
> 其余 29 条全部作用在 **RAM 基址**（`BUF_BASE=0x8000_8000` / `mis_area` / `0x8000_3000` / `zero+3`），
> 是**刻意的非对齐 RAM 测试**（`m3_misalign`/`m1_store_mix` 等的判据本身），拆分是预期行为，**不处置**。

## 2 命中清单（设备窗）

| case | 行 | 原指令 | 地址表达式 | 是否 device 段 | `%8` | 处置 |
|---|---|---|---|---|---|---|
| `m4_smp_basic` | 97 | `ld a4, 4(t5)` | `CLINT_BASE + 4`（`t5=0x4004_0000`） | **是** | 4 | **提案改 `lw`**（待定案；见 `m4_smp_basic/README.md`） |
| `m4_smp_basic` | 98 | `ld a5, 8(t5)` | `CLINT_BASE + 8` | **是** | 0 → 但 8B 读 32 位寄存器 | **提案改 `lw`**（同上） |
| `m4_smp_basic` | 99 | `ld a6, 12(t5)` | `CLINT_BASE + 12` | **是** | 4 | **提案改 `lw`** |

> 第 98 行虽然地址 `%8 == 0`（不触发 PMA 事件），但**用 8 字节读 32 位 MSIP 寄存器**在规范层面
> 就是错的（会把相邻寄存器一起读），与本条同族 ⇒ 一并改 `lw`。

**提案执行后**：`.S` 三条 `ld → lw`；`.hex` 对应三个指令字的 `funct3` 由 `3`（LD）改 `2`（LW）
（无 riscv 工具链时的等价改法；字地址见 `m4_smp_basic.hex` 第 44–46 行）。
`expected.txt` 由 RTL 重跑固化（本用例的 golden **本来就不由 ISS 生成**——单核 ISS 无法表达
「4 hart + CLINT MSIP 唤醒」，见 `m4_smp_basic/build.sh` 头注；判据是**程序内自检** + signature 防变）。

**预期周期变化**（若提案获批）：`1351 → 1306`。**变的是用例（读回 32 位而不是 64 位垃圾），不是 RTL**。

## 3 未命中的同类检查（避免遗漏）

| 检查 | 结果 |
|---|---|
| `ld/sd` 落在 device 基址且 `%8 == 0`（合法 8B MMIO） | 除 `m4:98` 外**无**（该行按语义纠错一并改） |
| `lw/sw` 落在 device 基址且 `%4 != 0` | **无** |
| `lh/lhu/sh` 落在 device 基址且 `%2 != 0` | **无** |
| `verification/testcases/riscv/src/rv64ui/{ld,sd}.S`（`ld x5,11(x1)`） | 属上游 ISA 测试源，运行在 **RAM**（`sp` 初始化段），且由 riscof/ISS 侧处理；**不属于本仓 directed 回归**，不处置 |
| `m1_csr_trap:72`（`ld s4,3(zero)`） | `0x3` 在段 0（SRAM，`pma_so=0`）⇒ 仍拆分；该行是**刻意**的非对齐例外测试（且显式 `csrc mxstatus, MM`） |
| `m1_store_mix` / `m3_misalign` / `m3_fault_cov` | 全部 RAM 基址（`BUF_BASE=0x8000_8000`、`mis_area`、`0x8000_3000`）⇒ 预期拆分 |

## 4 回归要求（改完后 MUST 跑）

| 判据 | 期望 |
|---|---|
| `m2_xpma` | **PASS + MATCH**（本类缺陷的守门用例） |
| `m4_smp_basic` | **PASS**（若改用例：新基线 **1306**，signature 由 RTL 重固化；若定案为「非缺陷」则保持 1351） |
| `m1_boot` | **PASS 1747 + MATCH**（不受影响） |
| 全 78 例（VCS） | **除本清单内用例（仅 `m4_smp_basic`）外，逐例 cycles 不变** |

> 最后一条由整合门（G-I）在 <EDA_NODE> 上跑；本文件只保证「影响面已枚举完、清单内已处置、清单外无同类」。

## 5 状态（2026-11-14）

本节表格的「处置」对 `m4_smp_basic` 仍标 **提案**：是否采用取决于 main 侧
`m4_smp_basic` 的二值定案（FAIL 807 ⇒ 采用；PASS 1351 ⇒ 该用例不属本缺陷面、提案作废）。
扫描结论本身（**设备窗命中仅 m4 那 3 条**）与定案无关，可直接引用。
