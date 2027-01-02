---
title: OpenPif（原 OPENPIF）ISS I0 索引入口（指令 / CSR / 内存映射）
type: list
purpose: coverage
status: draft
version: "1.0.0"
created: 2026-11-12
audience: both
direction: output
tags: [iss, i0, index, openpif]
related_docs:
  - iss_contract.md
  - iss_matrix_isa.md
  - iss_matrix_csr.md
  - iss_matrix_mem.md
  - assumptions.md
section_meta: []
---

# ISS I0 索引入口

I0 产出 = 三张逐行带 PDF 页锚点的清单，供 Go ISS 各实现任务（CORE / CSR / MMU / MA / FP / VEC / XT）消费。本页只做索引、统计与缺口汇总，明细在下列三份文件；包布局、类型与命名以 `iss_contract.md` 为准，本组文件不新增任何代码契约。

| 我需要... | 去哪里 |
|---|---|
| 某条指令是否在范围内、表号与页码 | `iss_matrix_isa.md` §1、§2 |
| 某个 CSR 的地址、权限、位域要点 | `iss_matrix_csr.md` §1、§2 |
| 地址属性段、CLINT/PLIC 偏移、异常向量 | `iss_matrix_mem.md` §1–§4 |
| 不实现项的理由 | 各文件末节 |
| 手册缺口（UNKNOWN） | 各文件末节 + 本页 §3 |

## 1 三张表摘要

| 表 | 文件 | 规模 | READY | NEEDS_SPEC | OUT_OF_SCOPE |
|---|---|---|---|---|---|
| 指令矩阵 | `iss_matrix_isa.md` | 337 条（基础 RV 165 + 厂商 129 + RVV 14 族 + 协处理器 29） | 226 | 78 | 33 |
| CSR 矩阵 | `iss_matrix_csr.md` | 126 个地址（M 78 + S/U 48） | 60 | 11 | 55 |
| 内存映射 | `iss_matrix_mem.md` | SYSMAP 8 段 + CLINT 10 项 + PLIC 9 类 + 向量 23 条 | — | — | — |

状态口径：`READY` = 手册已给编码与语义，可直接实现；`NEEDS_SPEC` = 在范围内但手册缺编码/位号/细则，实现前须补证；`OUT_OF_SCOPE` = 不建模，理由见各文件末节。每行均带 PDF 页序锚点（`PDF pNNN`），术语条目另给附录 A/B 页。

## 2 与 `iss_contract.md` 的对齐检查

| 契约项 | 本组结论 | 处置 |
|---|---|---|
| ISA = RV64GCV + 厂商扩展（契约开头） | 手册声明 RV64GCV（PDF p30、p50）；R3S1 全文无 RV64D 条目、附录 A 跳过 A-5；RVV 为 1.0-rc1-20210608（PDF p101） | **2026-11-13 集成方裁决 X-02=2-01 实现 RV64D（A-17b）**：ISS 由 `tables_d.go`/`exec_rv64d.go`/`fmtD` 补齐，本矩阵按 R3S1 取证故未逐行列 D；`exec_rv64d.go` 行已回填契约 |
| `isa.Entries` 的 `Ext` 字段取值 | 使用 `RV64I/RV64M/RV64A/RV64F/RV64C/RV64V/XTheadArith/XTheadBit/XTheadMem/XTheadCache/XTheadSync/XTheadFp16/XTheadCop` | 与契约 `Entry.Ext` 为自由字符串兼容；`XTheadCop` 条目全部 OUT_OF_SCOPE，不进 `Entries` |
| 门控位名 `MXSTATUS.CUSTISAEE` | R3S1 手册名为 `CUSTISAEE`（PDF p394），语义同位 | 实现常量建议 `MXStatusTheadISAEE`，注释标注 R3S1 名；位号 UNKNOWN → NEEDS_SPEC |
| `csr_defs.go` 覆盖范围 | 第 4 章 + 附录 C 全量 126 个地址已登记 | OUT_OF_SCOPE 者仍登记为哑寄存器，避免非法指令异常 |
| `mem.Bus` 区间来源 | SYSMAP 8 段存在边界冲突（`iss_matrix_mem.md` §1.1） | ISS 按 ELF/测试地址建区间，不硬编码 SYSMAP |

## 3 UNKNOWN 汇总

| # | 项 | 影响 | 取证 |
|---|---|---|---|
| 1 | `mxstatus` 位号（`CUSTISAEE`/`COPINSTEE`/`MM`/`CLINTEE`）仅存位图 | 厂商扩展门控、非对齐访问、S 态 CLINT 中断 | PDF p392–395 |
| 2 | 附录 B 中 55 条厂商指令的「指令格式」为图片；另有 3 条无编码 | 55+3 条指令的译码表 | PDF p282–350 |
| 3 | RV64V 无逐条指令表，转引 RVV 1.0-rc1 | VEC 任务的 `tables_gen.go` 需 riscv-opcodes 生成 | PDF p50、p101 |
| 4 | `stval`、`shint`、`shint2`、`scountovf` 无附录细则 | CSR 位定义 | PDF p65、p68、p384 |
| 5 | SYSMAP 段 4/5/7 边界数值互相矛盾 | 物理地址属性断言 | PDF p78–79 |
| 6 | 中断 13/16 对应的 `mideleg` 位序未给 | PMU/ECC 降级路径 | PDF p369 |
| 7 | `MULHS` 应为 `MULHSU`；`C.FSDSP` 描述笔误；`FCPX5/FCPX6` 同格 | 译码表与文档一致性 | PDF p45、p50、p58 |

以上 1、2、5 项会阻塞对应实现任务，须由集成方补证（核对原 PDF 图元或裁决实现选择）后才能从 NEEDS_SPEC 升为 READY。
