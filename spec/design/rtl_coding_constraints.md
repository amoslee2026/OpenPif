---
title: 可综合 RTL 编码约束（DC / VCS 工具链）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-24
audience: both
direction: both
tags: [spec, rtl, synthesis, dc, verilator, coding-constraint]
related_docs:
  - params.md
  - memory_model.md
  - 变更记录.md
section_meta: []
---

# 可综合 RTL 编码约束

本文件记录**工具实测**得出的硬约束。凡与本文冲突的写法，一律以本文为准；
新增 RTL 前请先对照本节条目。

## C-1 `default input port value` 禁止使用

**约束**：可综合 RTL 的 `input` 端口**不允许**写具名默认值，例如

```systemverilog
input logic       mm_i        = 1'b0,   // ✗ 禁止
input logic [4:0] i_fp_flags  = 5'd0,   // ✗ 禁止
```

即使端口在模块内部另有保守语义（`0` = 关闭某特性），也只能在
**例化点**显式驱动常量或真实信号，不得写在端口声明上。

**依据**：Design Compiler `V-2023.12-SP5` 的 SystemVerilog parser 在
`hdlin_sverilog_std` = 2005 / 2009 / 2012 / 2017 **全部**语法档位下都不支持
该构造，analyze 直接报：

```text
Error: <file>:<line>: The construct 'default input port value' is not supported. (VER-721)
```

后果是 analyze 失败 → elaborate/link 落 `UID-4` / `ELAB-320`，**任何 top
都综合不出网表**（I-163）。

**历史**：这些默认值最初是为了「未接线的实例在 VCS 4 态下不引入 X」。删掉后
的前提是**所有例化点显式驱动**；`utils/vcs_compile.sh` 的
`PINMISSING=0` 检查即用于保证这一点（`-debug_access+all` 下的
PINMISSING 告警数为 0）。当前受影响的端口：

| 模块 | 端口 | 显式驱动来源 |
| --- | --- | --- |
| `openpif_lsu` | `issue_sidx_i` | `core_top`（第三读口 rp7.s1）、`tb_lsu_top` |
| `openpif_lsu` | `mm_i` | `core_top`（`csr_mxstatus[15]`）、`tb_lsu_top` |
| `openpif_csr` | `i_fp_flags_we` / `i_fp_flags` | `core_top`（`fp_flags_we`/`fp_flags`）、`tb_csr` |
| `openpif_fpu_top` | `fmt_bf16_i` | `core_top`（`csr_fxcr_bp16`）、`tb_fpu_top` |

## C-2 其余已验证通过的写法

- 参数默认值（`parameter`/`localparam`）不受影响，可正常使用。
- 输出端口不得带默认值（无意义，也会触发同一 parser 路径）。
- Verilator 与 VCS 对上述约束的接受度更宽（会静默按 0 处理），因此
  **不能**用 Verilator/VCS 通过来证明 DC 可解析；判据是
  `bash utils/dc_synth.sh --stage link`。
