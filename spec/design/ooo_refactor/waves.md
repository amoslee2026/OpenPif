---
title: "W9 — 切片细化与可机检验收（施工波次）"
type: composite
purpose: test-plan
status: draft
version: "1.1.0"
created: "2026-11-18"
audience: llm
direction: output
tags: [design, ooo, waves, openpif, w9]
related_docs:
  - architecture.md
  - interface.md
  - assumptions_ooo.md
  - ../../../plan/ongoing/w9_ooo_refactor.md
section_meta: []
---

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道切片编号规则（不新增体系） | §0.1 |
| 拿一张可派发的任务总表（含阈值） | §1 |
| 看单个切片的详细施工要求与机检命令 | §2 |
| 知道哪些能并行、哪些必须单写者 | §3 |
| 查探针定义与 `summary.tsv` 格式 | §4 |
| 查里程碑与切片的对应 | §5 |

# W9 切片细化与可机检验收

本文件把 `plan/ongoing/w9_ooo_refactor.md` §3 的切片细化为可派发任务：每片给出**文件域、
依赖、机检判据（探针名 + 阈值 + 命令）、预期 i10 区间**。

**编号纪律**：切片 ID **只沿用** `w9_ooo_refactor.md` §3/§4 的 `W9.0a…W9.7`。本文只在切片内
加**子槽**（`W9.1a/b/c/d`），不引入第二套编号、不改切片 ID、不新增里程碑（§4 的 `SC-3-0x` 原样引用）。

---

## 0 派发模型

### 0.1 切片与子槽

| 切片（W9 §3 原文 ID） | 子槽 | 主题 | 本文出现处 |
|---|---|---|---|
| W9.0a | — | 参数基线取证 | §2.1 |
| W9.0b | — | 架构蓝图 + 内部接口契约 | §2.2 |
| W9.0c | — | 骨架 + 测量通道 | §2.3 |
| W9.1 | a/b/c/d | 前端：L1I / PCGen+uBTB+RAS / fetch+IB / 6 宽译码 | §2.4–§2.7 |
| W9.2 | a/b | 换名+派发 / ROB+提交 | §2.8–§2.9 |
| W9.3 | a/b/c/d | PRF / IQ+ISS / 4×ALU / MUL-DIV | §2.10–§2.13 |
| W9.4 | a/b | LSQ / L1D | §2.14–§2.15 |
| W9.5 | a/b | CSR+异常适配 / TLB+FP-VEC 接入 | §2.16–§2.17 |
| W9.6 | a/b | TAGE-SC / BTB+RAS 精度收尾 | §2.18–§2.19 |
| W9.7 | — | 性能收尾冲门（单写者） | §2.20 |

### 0.2 所有权三条（违反即返工）

1. **文件域互斥**：一个任务只改 §2 里「文件域」列出的文件。跨域改动先找该域 owner 或 Main。
2. **单写者文件**（§3.2）：`rtl/ooo/openpif_core_ooo.sv`、`rtl/ooo/openpif_ooo_pkg.sv`、
   `rtl/common/openpif_ooo_params_pkg.sv`、`utils/ooo_gate.sh`、`utils/ooo_port_check.py`。
3. **接口变更只走 `interface.md`**：改字段名/位宽/端口 ⇒ 先改 `interface.md`，再同步同一片内
   **全部**使用方（含 top 集成者）。未同步即视为未完成。

### 0.3 每片的「完成」定义（D1–D4 同时成立）

| # | 判据 | 命令 |
|---|---|---|
| D1 | 本模块 `verilator --lint-only -Wall` 零 error、零新增 warning | `utils/ooo_gate.sh --tree W9.x` |
| D2 | 本片**机检表**（§2 每片的「机检」表）全部满足，且 `logs/ooo/summary.tsv` 有对应行 | `utils/ooo_gate.sh --check W9.x` |
| D3 | 边界未破：`git status --porcelain rtl/core rtl/cache rtl/mmu rtl/fpu rtl/dm rtl/l2 rtl/bus rtl/cluster rtl/ciu rtl/pic rtl/tee rtl/coproc rtl/lsu rtl/ifu` 为空 | 同 D2 |
| D4 | 若动了 `rtl/common/**`：老核 14 例全绿 | `utils/perf_gate.sh --no-i10` |
| D5 | 结构写法（INC-07，`interface.md` §0.5）：`rg -n 'qy_ooo_[a-z]+_t\s+\w+\s*\[' rtl/ooo` 零命中；本片 `verilator --lint-only` 规模/耗时与 DC elaborate ≤3 min 记录在 `logs/ooo/elab_<slice>.txt` | 见 `interface.md` §0.5 |

> **不跑全量回归**（W9 §5）。每片只跑：本模块 lint + 本片机检 + 必要时 1–3 个 directed 用例。

### 0.4 测量台架（固定）

| 项 | 值 |
|---|---|
| hex | CoreMark i10 `69fdba640e96380c` |
| `--max-cycles` | 20000000 |
| 通道 | `utils/ooo_gate.sh --i10`（Verilator，`--top-module openpif_core_ooo`） |
| 定稿 | VCS 同 hex 复核（**只对里程碑行**做） |
| 记账 | 每片一行进 `plan/ongoing/baselines.tsv` + `reports/experiment/ledger.md` |

---

## 1 任务总表

阈值写法：`探针 比较符 阈值`（全部由 `utils/ooo_gate.sh --check` 机检）。

| 切片 | 内容 | 文件域 | 依赖 | 机检判据（探针 + 阈值） | 预期 i10 |
|---|---|---|---|---|---|
| W9.0a | 参数基线取证 | `spec/design/ooo_refactor/param_baseline.md` | — | 每条带依据；`rg -c 'TODO'` 与 `rg -c '未决'` 均为 0 | — |
| W9.0b | 本四件套 | `spec/design/ooo_refactor/{architecture,interface,waves,assumptions_ooo}.md` | — | `rg -c '未决'` 与 `rg -c '待定'` 均为 0；结构体字段表 8 类齐 | — |
| W9.0c | 骨架 + 测量通道 | `rtl/ooo/openpif_core_ooo.sv`、`rtl/ooo/openpif_ooo_pkg.sv`、`rtl/common/openpif_ooo_params_pkg.sv`、`verification/tb/harness/openpif_ooo_main.cpp`、`utils/ooo_gate.sh`、`utils/ooo_port_check.py` | W9.0b | `ooo_port_check` 退出码 0（199/16）；`boot_ok == 1`；`summary_rows >= 3` | 12–25M（仅参照） |
| W9.1a | L1I 32KB/4 路/双 tag 口 | `rtl/ooo/frontend/openpif_ooo_l1i.sv` | W9.0c | `l1i_hit_rate >= 0.94`；`fe_blk_cnt_p2 >= 0.60`；`l1i_bank_conflict <= 0.05` | — |
| W9.1b | PCGen + uBTB 512 + RAS 32 | `rtl/ooo/frontend/openpif_ooo_pcgen.sv`、`rtl/ooo/bpu/openpif_ooo_bpu_ubtb.sv`、`rtl/ooo/bpu/openpif_ooo_bpu_ras.sv` | W9.0c | `ubtb_hit >= 0.75`；`pcgen_bubble_cnt <= 0.01`；`fe_redir_cnt <= 0.05` | — |
| W9.1c | fetch 对齐 + IB32 + 组装配 | `rtl/ooo/frontend/openpif_ooo_fetch.sv` | W9.1a, W9.1b | **`fe_blk_cnt >= 1.90`**；`fe_fg_cnt >= 0.85`；`ib_empty_cnt <= 8`；`fe_align_fail_cnt <= 0.001` | — |
| W9.1d | 6 宽译码 | `rtl/ooo/frontend/openpif_ooo_dec.sv` | W9.1c | `dec_uop_per_fg >= 3.2`；`dec_stall <= 5` | 9–14M（1 宽后端） |
| W9.2a | RAT + CP 池 + freelist + disp | `rtl/ooo/rename/openpif_ooo_rat.sv`、`openpif_ooo_freelist.sv`、`openpif_ooo_disp.sv` | W9.1d | `freelist_err == 0`；`cp_full_cnt <= 1`；`rn_stall_sum_err == 0` | — |
| W9.2b | ROB192 + 提交 + trace 重放 | `rtl/ooo/rob/openpif_ooo_rob.sv` | W9.2a | `boot_ok == 1`；`commit_cnt_ge4 > 0`；`trc_in_cnt == trc_out_cnt`；`rob_order_err == 0` | 6.0–8.0M ⇒ SC-3-01 |
| W9.3a | PRF 192/96/64 · 10 写 28 读 | `rtl/ooo/exec/openpif_ooo_prf.sv` | W9.2a | `prf_conflict_err == 0`；stale 写不进阵列 | — |
| W9.3b | IQ ×5 + ISS 7 口 | `rtl/ooo/issue/openpif_ooo_iq.sv`、`openpif_ooo_iss.sv` | W9.3a | `iss_conflict_cnt == 0`；**`iss_lane_cnt_ge3 > 0`**；`iss_empty_cnt` 有归因行 | — |
| W9.3c | 4×ALU + BRU | `rtl/ooo/exec/openpif_ooo_ex_alu.sv` | W9.3b | `br_redir_latency == 1`；`port_alu_busy_all > 0`；`m3_xt_pair == PASS` | 3.6–5.0M ⇒ SC-3-02 |
| W9.3d | MUL/DIV | `rtl/ooo/exec/openpif_ooo_ex_md.sv` | W9.3b | `div_max_latency <= 20`；M 段用例 PASS | — |
| W9.4a | LSQ（LDQ48/STQ32/前递/排空） | `rtl/ooo/lsu/openpif_ooo_lsq.sv` | W9.3b | `ld_st_order_fail == 0`；`ldq_replay_cnt <= 3`；`lsq_idle_lat <= 20` | — |
| W9.4b | L1D 3 级 + WBUF32 + MSHR16 | `rtl/ooo/lsu/openpif_ooo_dcache.sv` | W9.4a | `l1d_hit_under_miss_cnt > 0`；`mshr_full_cnt <= 2`；`wbuf_full_cnt <= 1`；`m3_mem == PASS` | 2.6–3.4M ⇒ SC-3-03 |
| W9.5a | CSR/trap/xret/fence 适配 | `rtl/ooo/csr/openpif_ooo_csr_bridge.sv` | W9.2b, W9.4a | `ser_stall_cnt <= 6`；CSR/异常 directed 子集 PASS | — |
| W9.5b | TLB shim + FP/VEC 适配 | `rtl/ooo/mmu/openpif_ooo_tlb_shim.sv`（+ top 内 adapter） | W9.5a | 14 例全 PASS；`i10 <= 1.05 × 上一档` | 2.4–3.2M |
| W9.6a | TAGE-SC（4 表起步 → 6 表）+ ITTAGE-lite | `rtl/ooo/bpu/openpif_ooo_bpu_tage.sv` | W9.1c | `dir_bad <= 0.06`；`bpu_upd_overflow == 0`；`bpu_upd_stale_cnt == 0` | — |
| W9.6b | BTB 2048/2 路 + RAS 32 收尾 | `rtl/ooo/bpu/openpif_ooo_bpu_btb.sv`、`openpif_ooo_bpu_ras.sv` | W9.6a | **`dir_bad <= 0.04`**；`tgt_bad <= 0.01`；`ras_bad <= 0.02` | 1.9–2.5M ⇒ SC-3-04 |
| W9.7 | 冲门（单写者） | 跨域 | 全部 | `i10 <= 1800000`（SC-3-05）→ `i10 <= 1428571`（SC-3-06） | ≤1.4286M |

---

## 2 切片详细

### 2.1 W9.0a 参数基线取证

**文件域**：`spec/design/ooo_refactor/param_baseline.md`（由并行 agent 产出）。

**要求**：每条参数带**依据**（WBS 章节、本仓推导或手册章节）；给出「与现树差异表」。
本蓝图参数表的最后一列（`基线档`）指向该文件；**在它 VERIFIED 之前任何人不得把
基线档的取值写进 `architecture.md`/`interface.md`**。

**机检**：`rg -c 'TODO|未决|待定' == 0`；每条断言行含 `依据:` 或 `file:line`。

### 2.2 W9.0b 蓝图 + 接口契约（本文件同批）

**文件域**：`spec/design/ooo_refactor/{architecture,interface,waves,assumptions_ooo}.md`。

**机检**：四份文件存在；`rg -c 'TODO|未决|待定' == 0`；`interface.md` 的字段表覆盖 8 类结构
（fetch group / uop / rename / checkpoint / IQ / ROB / LSQ / commit group）；
`architecture.md` 含 mermaid 框图 + 参数表；`rtl/**` 与 `plan/ongoing/goal.tsv` 零改动。

### 2.3 W9.0c 骨架 + 测量通道

**文件域**（新建，不得改 `rtl/core/**`、`rtl/cache/**`）：
`rtl/ooo/openpif_core_ooo.sv`、`rtl/ooo/openpif_ooo_pkg.sv`、`rtl/common/openpif_ooo_params_pkg.sv`、
`verification/tb/harness/openpif_ooo_main.cpp`、`utils/ooo_gate.sh`、`utils/ooo_port_check.py`。

**做什么**：

1. `openpif_ooo_pkg.sv` 逐字落地 `interface.md` §2 的结构体/枚举/常量（含位宽合计注释）。
2. `openpif_ooo_params_pkg.sv` 落地 `architecture.md` §9 参数表（目标值；中间档写注释）。
3. `openpif_core_ooo.sv`：**端口/参数逐条克隆** `openpif_core`；内部先接 **1 宽顺序**骨架：
   - 例化**现有** `openpif_mmu`/`openpif_pmp`/`openpif_l1i`/`openpif_l1d`/`openpif_l2`/`openpif_ciu`/
     `openpif_busif`/`openpif_csr`/`openpif_trigger`/`openpif_pmu`/`openpif_dft`/`openpif_core_lpm`/
     `openpif_pic_top`（**只例化，不改文件**，见 `interface.md` §1.4）—— 第一版就能 boot。
   - 取指单块 16B；译码 1 路；EX 1 ALU；MEM 直连 `openpif_l1d` 单口。
   - 骨架逻辑用 `openpif_ooo_skel_*` 前缀的**内部 always 块**，不占 20 个契约模块名。
4. `openpif_ooo_main.cpp`：`openpif_sim_main.cpp` 的克隆，仅 `Vopenpif_core` → `Vopenpif_core_ooo`。
5. `utils/ooo_gate.sh` 子命令：`build` / `--port` / `--check W9.x` / `--i10` / `--case <name>`。
6. `utils/ooo_port_check.py`：`verilator --cc` 生成 `V<top>.h` 取 (name, dir, width) 比对（主判据，
   已在本机落地）+ `--self-test` 负向自检；`utils/ooo_port_textdiff.py` 做文本交叉核对。

**机检**：

| 判据 | 命令 | 阈值 |
|---|---|---|
| 端口克隆 | `utils/ooo_gate.sh --port` | 退出码 0，输出 `PASS ports=199/199 params=16/16` |
| 负向自检 | `python3 utils/ooo_port_check.py --self-test` | 退出码 0（改宽必须被抓到） |
| lint | `verilator --lint-only -Wall --Wno-fatal` | 0 error |
| boot | `utils/ooo_gate.sh --case m1_boot` | `boot_ok == 1`（`tohost=1`） |
| 测量通道 | `utils/ooo_gate.sh --i10` | `summary_rows >= 3`（`i10`/`instr`/`ipc`） |

**预期 i10**：12–25M（**仅参照**，不设门）。记入 `baselines.tsv` 为 `ooo_skel` 基线。

### 2.4 W9.1a L1I

**文件域**：`rtl/ooo/frontend/openpif_ooo_l1i.sv`。

**做什么**：32KB / 4 路 / 64B 行 / 256 set；**2 份独立 tag 端口** + 2×32B data bank（`PA[5]` 分）；
MSHR 8；`l1i_l2_req_*`/`l1i_l2_refill_*`/DVM/`cacheop`/ECC 端口**逐条沿用**现 `openpif_l1i` 形状
（`interface.md` §3.7），`openpif_ciu` 接线零改动。

**机检**：

| 判据 | 阈值 | 探针/命令 |
|---|---|---|
| 命中率 | `l1i_hit_rate >= 0.94` | 探针 |
| 双块交付 | `fe_blk_cnt_p2 >= 0.60` | 探针 |
| 分 bank 冲突 | `l1i_bank_conflict <= 0.05` | 探针 |
| 双行并发 | 同拍两个不同行请求各在 3 拍内出 32B | directed 用例 |

**竞速（ST2）**：本片与 W9.1c 的「同 64B 行双块（1 tag 口）」候选并行做，按 `fe_blk_cnt` + i10
择优，落选 discard 留台账。

### 2.5 W9.1b PCGen + uBTB + RAS

**文件域**：`rtl/ooo/frontend/openpif_ooo_pcgen.sv`、`rtl/ooo/bpu/openpif_ooo_bpu_ubtb.sv`、
`rtl/ooo/bpu/openpif_ooo_bpu_ras.sv`。

**做什么**：S1 内出「块 A + 块 B」PC；uBTB 512 直连 1 拍；RAS 32 层 + 投机 `sp`（写进 FTQ，
冲刷按 `fg_ras_sp` 回卷，`A-OOO-12`）；`redir_*` 最高优先。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| uBTB 命中 | `ubtb_hit >= 0.75` | `ubtb_hit` |
| 块 B 无气泡 | `pcgen_bubble_cnt <= 0.01`（块 B PC 未与 A 同拍给出） | `pcgen_bubble_cnt` |
| 前端修正率 | `fe_redir_cnt <= 0.05`（每组的修正次数） | `fe_redir_cnt` |

### 2.6 W9.1c fetch / IB / 组装配

**文件域**：`rtl/ooo/frontend/openpif_ooo_fetch.sv`。BTB/TAGE 此片用**桩**（`o_hit=0`），W9.6x 替换；
桩是文件内 `localparam` 开关，不污染接口。

**做什么**：2 块并行请求/响应匹配（32B 对齐 + `way_pred`）；跨块重对齐；RVC 边界；按首个预测
taken 截断成 ≤6 条组；IB 32 项；`fg_hit`/`fg_ghr` 打包；前端修正 `fe_redir_*`。

**机检**：

| 判据 | 阈值 | 说明 |
|---|---|---|
| 块交付率 | **`fe_blk_cnt >= 1.90`** | W9 §3「组率 ≥1.9 组/拍」的落地口径（`A-OOO-01`） |
| 组交付率 | `fe_fg_cnt >= 0.85` | 6 宽 × 0.85 ≈ 5.1 条/拍 ≥ 需要 3.33 |
| IB 空 | `ib_empty_cnt <= 8`（%） | |
| 对齐失败 | `fe_align_fail_cnt <= 0.001`（每千组） | |

### 2.7 W9.1d 6 宽译码

**文件域**：`rtl/ooo/frontend/openpif_ooo_dec.sv`。

**做什么**：1 组/拍 → 6 uop；RVC 展开；拆分表（`mas_frontend.md` §4.3）；非法/门控；端口类绑定；
`is_aged` 标记（CSR/`fence`/`xret`/`wfi`）；`dec_serial`/`dec_fence_type`。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| 组填充 | `dec_uop_per_fg >= 3.2` | `dec_uop_cnt` |
| 译码停顿 | `dec_stall <= 5`（%） | `dec_stall` |
| 非法判定 | 与 `m2_exc` 段逐条一致（不多报不漏报） | directed 用例 |

**预期 i10**（后端仍 1 宽骨架）：**9–14M**。

### 2.8 W9.2a 换名 / CP 池 / freelist / 派发

**文件域**：`rtl/ooo/rename/openpif_ooo_rat.sv`、`openpif_ooo_freelist.sv`、`openpif_ooo_disp.sv`。

**做什么**：① `rat`：3 类 × 32 × 9 bit、6 读 6 写、CP 池 64（SRAM 1024 bit 宽）、组边界恢复 1 拍、
组内走查 ≤5 条；② `freelist`：FIFO 环 + `FL_LOW_WMK=8` + 快照只回卷 `head`（`A-OOO-06`）；
③ `disp`：6 宽入 5 队列、LDQ/STQ **先分配后入队**、串行 uop 派发屏障。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| freelist 守恒 | `freelist_err == 0` | `freelist_err`（`$fatal` 断言同源） |
| 单一 stall 点 | `rn_stall_sum_err == 0`（三原因之和 == S7 停拍） | `rn_stall_cnt` |
| CP 池压力 | `cp_full_cnt <= 1`（%） | `cp_full_cnt` |
| 走查正确 | 组内 1–5 条走查 TB 全过 | `tb_ooo_rename` |

### 2.9 W9.2b ROB192 + 提交 + trace 重放

**文件域**：`rtl/ooo/rob/openpif_ooo_rob.sv`。

**做什么**：192 项（469 bit）；6 写/6 读/4 读/head；`qy_ooo_cm_t` 输出；`flush_vld` +
`cp_id_of_flush`；trace 重放 16 项（≤3 条/拍出口驱动 `o_retire_*`/`o_pad_retire*`）。

**机检**：

| 判据 | 阈值 | 说明 |
|---|---|---|
| 功能 | `boot_ok == 1`；`m2_retire4_exc == PASS` | |
| 提交宽度 | `commit_cnt_ge4 > 0` | 4 宽提交真实发生 |
| trace 恰好一次 | `trc_in_cnt == trc_out_cnt`；逐条 PC/insn 与老核同序 | diff 脚本 |
| 提交序 | `rob_order_err == 0`（`cm_vld` 必须从 lane0 连续；`cm_exc[0]=1` ⇒ `cm_num=0`） | |

**预期 i10**：**6.0–8.0M** ⇒ **SC-3-01（≤6.0M）**。

### 2.10 W9.3a PRF

**文件域**：`rtl/ooo/exec/openpif_ooo_prf.sv`。

**做什么**：INT 192 / FP 96 / VEC 64；10 写（逐口 `epoch` 门控）；28 读（4 bank × 7 口 + 4→1 交叉）；
同 ptag 双写按 `seq` 取年轻者；ptag 0 恒 0 不写。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| 双写仲裁 | `prf_conflict_err == 0` | TB 定向（同 ptag 双写） |
| 冲刷后迟到写 | stale 写不进阵列（`prf_stale_drop_cnt` = 该写笔数） | TB 定向 |
| 28 口并发 | 无污染（逐口读值比对） | TB 定向 |

### 2.11 W9.3b IQ ×5 + ISS

**文件域**：`rtl/ooo/issue/openpif_ooo_iq.sv`、`rtl/ooo/issue/openpif_ooo_iss.sv`。

**做什么**：`iq` 参数化（`N_ENT/N_PUSH/N_PORT`）5 实例；每口 3 候选 + 7 口 `issued` 掩码；
`is_aged` 项只在 `aged_ok` 进候选；两路唤醒广播（S11/S12）。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| 多 lane 发射 | **`iss_lane_cnt_ge3 > 0`**；稳态 `iss_lane_cnt_ge3 >= 0.55`（拍占比） | 探针 |
| 抢同项 | `iss_conflict_cnt == 0` | 探针 |
| 空 IQ 归因 | `iss_empty_cnt` 有分队列归因行 | 探针 |
| 5 lane 峰值 | `iss_lane_cnt_ge5 > 0` | 探针 |

### 2.12 W9.3c 4×ALU + BRU

**文件域**：`rtl/ooo/exec/openpif_ooo_ex_alu.sv`。

**做什么**：ALU + 移位 + 比较 + 位操作 + LUI/AUIPC；BRU 在 S10 用**专用读口**判向/算目标；
`ex2rf` 旁路；`wb_*` 单拍写回。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| 判向延迟 | `br_redir_latency == 1`（S9 发射 → S10 redirect） | 探针 |
| 4 口全忙 | `port_alu_busy_all > 0` | `port_alu_busy[3:0]` |
| 厂商算术/位操作 | `m3_xt_pair == PASS` | directed |

**预期 i10**：**3.6–5.0M** ⇒ **SC-3-02（≤4.0M）**。

### 2.13 W9.3d MUL/DIV

**文件域**：`rtl/ooo/exec/openpif_ooo_ex_md.sv`。

**做什么**：MUL 4 级流水（含 `MULA/MULS` 累加）；DIV/REM 迭代 3–20；`done_bcast` 唤醒。

**机检**：`div_max_latency <= 20`；M 扩展用例（`m3_xt_pair` 的 M 段）PASS；`md_busy_cnt` 有行。

### 2.14 W9.4a LSQ

**文件域**：`rtl/ooo/lsu/openpif_ooo_lsq.sv`。

**做什么**：LDQ 48 / STQ 32；2 load + 2 store 发射；S11 地址生成 + DTLB（2 请求/拍）+ STQ 地址 CAM
（前递）；同 bank replay；store 数据收集；提交 push WBUF；`drain`/`idle`；`flush_seq` 界；
AMO/LR/SC 单飞。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| 顺序正确 | `ld_st_order_fail == 0` | 探针（硬判据） |
| replay 率 | `ldq_replay_cnt <= 3`（% load） | 探针 |
| 排空 | `lsq_idle_lat <= 20`（拍） | 探针 |
| 2 load/拍 | 同拍两 load 写回用例 PASS | directed |

### 2.15 W9.4b L1D

**文件域**：`rtl/ooo/lsu/openpif_ooo_dcache.sv`。

**做什么**：32KB / 4 路 / 3 级；2 读 + 1 写口；WBUF 32；MSHR 16；**miss 期命中服务**；L2 侧/监听/
CMO/ECC 端口沿用现 `openpif_l1d` 形状。

**机检**：

| 判据 | 阈值 | 探针 |
|---|---|---|
| miss 期命中 | `l1d_hit_under_miss_cnt > 0`（专门用例） | 探针 |
| MSHR 压力 | `mshr_full_cnt <= 2`（%） | 探针 |
| WBUF 压力 | `wbuf_full_cnt <= 1`（%） | 探针 |
| 缓存测试 | `m3_mem == PASS` | directed |

**预期 i10**：**2.6–3.4M** ⇒ **SC-3-03（≤3.0M）**。

### 2.16 W9.5a CSR / trap / xret / fence 适配

**文件域**：`rtl/ooo/csr/openpif_ooo_csr_bridge.sv`。

**做什么**：`is_aged` 的头部执行权仲裁；`openpif_csr` 端口直连；trap 单一入口；中断在提交点采样；
`fence`/`fence.i`/`sfence.vma` 的 head 执行 + `drain`；**只写适配，不改语义**。

**机检**：`ser_stall_cnt <= 6`（% CPI）；`m2_exc`/`m3_csr_cov`/`m2_trap_su`/`m3_mem` 全 PASS；
`trap_cnt`/`intr_cnt`/`xret_cnt` 与老核同用例同值。

### 2.17 W9.5b TLB shim + FP/VEC 接入

**文件域**：`rtl/ooo/mmu/openpif_ooo_tlb_shim.sv`（+ top 内 FP/VEC adapter）。

**做什么**：I/D uTLB 请求收敛（各 2/拍）；`sfence.vma` 与 DVM 广播；FP → 现 `openpif_fpu`（单飞）；
VEC → `openpif_vu`（2 拍打包）。

**机检**：**14 例全 PASS**（本片是唯一要求 14 例全绿的切片）；`i10 <= 1.05 × 上一档`（不劣化）；
`m3_fp_cov == PASS`。

**预期 i10**：**2.4–3.2M**。

### 2.18 W9.6a TAGE-SC

**文件域**：`rtl/ooo/bpu/openpif_ooo_bpu_tage.sv`。

**做什么**：1 base bimodal + **4 张 tagged 起步**（历史 `{8,13,32,119}`，量级见
`param_baseline.md` §10.2）+ SC；128 bit GHR 存 FTQ（`fg_ghr`），训练按 `rob_fg_id` 回读；
ITTAGE-lite 3 表 × 64 项；2 查询口；提交训练 1 条/拍 + 误预测投机更新。
**`dir_bad` 未达 0.06 再加第 5/6 表**（历史加 `{4,64}`，本仓自选）。

**机检**：`dir_bad <= 0.06`；`bpu_upd_overflow == 0`；`bpu_upd_stale_cnt == 0`；
`m1_boot`/`m3_cov` PASS。

### 2.19 W9.6b BTB 2048 + RAS 32 收尾

**文件域**：`rtl/ooo/bpu/openpif_ooo_bpu_btb.sv`、`rtl/ooo/bpu/openpif_ooo_bpu_ras.sv`。

**做什么**：BTB 2048 × 2 路（替换 W9.1c 的桩）；RAS 32 + call/ret 修复；目标校验。

**机检**：**`dir_bad <= 0.04`** 且 `tgt_bad <= 0.01` 且 `ras_bad <= 0.02`（三个都要）。

**预期 i10**：**1.9–2.5M** ⇒ **SC-3-04（≤2.2M）**。

### 2.20 W9.7 性能收尾冲门（单写者）

**文件域**：跨切片，单写者。

| 序 | 项 | 机检 |
|---|---|---|
| 1 | IQ 深度/唤醒延迟 −1 拍 | `iss_empty_cnt <= 0.85 × 上一档` |
| 2 | 提交满发路径 | `commit_cnt_ge4 >= 0.60` |
| 3 | L1D 预取接入（沿用 `l1d_pf_*`） | `l1d_miss_cnt <= 0.75 × 上一档` |
| 4 | 面积回收（`rob_pc` → `fg_id+slot`） | i10 不变（±0.5%） |
| 5 | 前端抖动（对齐/loopbuf 可选） | `fe_redir_cnt <= 0.70 × 上一档` |

**机检**：`i10 <= 1800000`（SC-3-05）→ `i10 <= 1428571`（SC-3-06）；VCS 同 hex 复核；
无探针编译复核（两次差 ≤0.5%）。

---

## 3 并行与串行

### 3.1 可并行的三条泳道（文件域不相交）

| 泳道 | 切片 | owner | 说明 |
|---|---|---|---|
| 前端 | W9.1a → W9.1b → W9.1c → W9.1d | 1–2 | W9.1a 与 W9.1b 可同时开；W9.1c 依赖两者 |
| 后端 | W9.2a → W9.2b → W9.3a/b/c/d | 1 | 严格顺序 |
| 访存 | W9.4a → W9.4b | 1 | 与后端并行；W9.4a 的出队口在 W9.3b 后集成 |

**接口冻结是并行的前提**：`interface.md` 已定死结构体/端口/拍位，三条泳道可在不同 worktree 并行施工。

### 3.2 必须串行（单写者）

| 文件/范围 | 为什么 |
|---|---|
| `rtl/ooo/openpif_core_ooo.sv` | 所有泳道都挂线，多写者必冲突 |
| `rtl/ooo/openpif_ooo_pkg.sv` | 全局契约，改一次全树重编 |
| `rtl/common/openpif_ooo_params_pkg.sv` | 单一真源 |
| `utils/ooo_gate.sh`、`utils/ooo_port_check.py` | 判据工具，改坏等于所有验收失效 |
| W9.7 全部 | 跨域调优 + 禁退机检同批 |

### 3.3 依赖图

```mermaid
flowchart LR
  W90c[W9.0c] --> W91a[W9.1a L1I]
  W90c --> W91b[W9.1b PCGen/uBTB/RAS]
  W91a --> W91c[W9.1c fetch/IB]
  W91b --> W91c
  W91c --> W91d[W9.1d dec]
  W91d --> W92a[W9.2a RAT/FL/disp]
  W92a --> W92b[W9.2b ROB/commit]
  W92b --> W93a[W9.3a PRF]
  W93a --> W93b[W9.3b IQ/ISS]
  W93b --> W93c[W9.3c ALU x4]
  W93b --> W93d[W9.3d MUL/DIV]
  W93b --> W94a[W9.4a LSQ]
  W94a --> W94b[W9.4b L1D]
  W92b --> W95a[W9.5a CSR]
  W94a --> W95a
  W95a --> W95b[W9.5b TLB/FP/VEC]
  W91c --> W96a[W9.6a TAGE]
  W96a --> W96b[W9.6b BTB/RAS]
  W93c --> W97[W9.7]
  W94b --> W97
  W95b --> W97
  W96b --> W97
```

**并行窗口**：`{W9.1a, W9.1b, W9.2a, W9.4b 预备}` 可同批开（W9.2a 只依赖 pkg）；
`{W9.3c, W9.3d, W9.4a, W9.6a}` 可同批开；其余按图串行。

---

## 4 探针与 `logs/ooo/summary.tsv`

### 4.1 文件格式

`logs/ooo/summary.tsv`，UTF-8，TAB 分隔：

```text
key<TAB>value<TAB>unit<TAB>slice<TAB>note
i10	1428571	cycles	W9.7	i10 hex 69fdba64
instr	3300272	count	W9.7	[M1W]
ipc	2.31	-	W9.7	instr/i10
cpi_steady	0.376	-	W9.7	扣 188172 启动拍
fe_blk_cnt	1.93	blk/cyc	W9.1c	均值（目标 >=1.90）
fe_fg_cnt	0.88	fg/cyc	W9.1c	均值（目标 >=0.85）
ib_empty_cnt	6.2	percent	W9.1c	目标 <=8
fe_align_fail_cnt	0.0006	per_fg	W9.1c	目标 <=0.001
fe_redir_cnt	0.041	per_fg	W9.1b	目标 <=0.05
ubtb_hit	0.78	ratio	W9.1b	目标 >=0.75
pcgen_bubble_cnt	0.004	ratio	W9.1b	目标 <=0.01
l1i_hit_rate	0.951	ratio	W9.1a	目标 >=0.94
fe_blk_cnt_p2	0.63	ratio	W9.1a	目标 >=0.60
l1i_bank_conflict	0.031	ratio	W9.1a	目标 <=0.05
dec_uop_per_fg	3.35	uop/fg	W9.1d	目标 >=3.2
dec_stall	3.8	percent	W9.1d	目标 <=5
rn_stall_cnt	9.8	percent	W9.2a	
rn_stall_sum_err	0	-	W9.2a	必须 0（单一 stall 点）
cp_full_cnt	0.4	percent	W9.2a	目标 <=1
freelist_err	0	-	W9.2a	必须 0
commit_cnt_ge4	0.55	ratio	W9.2b	目标 >0（稳态 >=0.60 见 W9.7）
trc_in_cnt	3300272	count	W9.2b	必须 == trc_out_cnt
trc_out_cnt	3300272	count	W9.2b	
rob_order_err	0	-	W9.2b	必须 0
prf_conflict_err	0	-	W9.3a	必须 0
iss_lane_cnt_ge3	0.58	ratio	W9.3b	>0；稳态 >=0.55
iss_lane_cnt_ge5	0.07	ratio	W9.3b	>0
iss_conflict_cnt	0	-	W9.3b	必须 0
iss_empty_cnt	11.5	percent	W9.3b	有归因
br_redir_latency	1	cycles	W9.3c	必须 ==1
port_alu_busy_all	0.31	ratio	W9.3c	>0
div_max_latency	18	cycles	W9.3d	<=20
ld_st_order_fail	0	-	W9.4a	必须 0
ldq_replay_cnt	2.1	percent	W9.4a	<=3
lsq_idle_lat	14	cycles	W9.4a	<=20
l1d_hit_under_miss_cnt	1263	count	W9.4b	>0
l1d_miss_cnt	4.8	MPKI	W9.4b	
mshr_full_cnt	0.9	percent	W9.4b	<=2
wbuf_full_cnt	0.4	percent	W9.4b	<=1
ser_stall_cnt	4.1	percent	W9.5a	<=6
dir_bad	0.038	ratio	W9.6b	<=0.04
tgt_bad	0.004	ratio	W9.6b	<=0.01
ras_bad	0.008	ratio	W9.6b	<=0.02
boot_ok	1	flag	W9.0c	tohost=1
```

### 4.2 探针定义（实现按此命名，不得改名）

| 探针 | 语义 | 采样级 | 生产模块 |
|---|---|---|---|
| `fe_blk_cnt` | 每拍交付 32B 块数（0/1/2） | S3 | `fetch` |
| `fe_blk_cnt_p2` | `fe_blk_cnt==2` 的拍占比 | S3 | `fetch` |
| `fe_fg_cnt` | 每拍交付组数 | S4 | `fetch` |
| `fe_redir_cnt` | 前端修正次数 / 组数 | S3/S4 | `fetch` |
| `fe_align_fail_cnt` | 对齐失败 / 组数 | S4 | `fetch` |
| `ib_empty_cnt` | IB 空拍占比 | S5 | `fetch` |
| `ubtb_hit` | uBTB 命中 / 查询 | S1 | `bpu_ubtb` |
| `pcgen_bubble_cnt` | 块 B PC 未同拍给出的比例 | S1 | `pcgen` |
| `ras_bad` | RAS 目标错比例 | S10 | `bpu_ras` + `rob` |
| `l1i_hit_rate` / `l1i_bank_conflict` | 命中率 / bank 冲突率 | S3 | `l1i` |
| `dec_uop_per_fg` / `dec_stall` | 组填充 / 停拍 | S6 | `dec` |
| `rn_stall_cnt` / `rn_stall_sum_err` | S7 停拍（按 `cp_full`/`fl_low`/`rob_full`）/ 归因误差 | S7 | `rat` |
| `cp_full_cnt` / `freelist_err` | CP 池满 / 守恒违例 | S7/RT | `rat`/`freelist` |
| `disp_stall_cnt` | S8 停拍（按队列满细分） | S8 | `disp` |
| `iss_lane_cnt_ge3` / `ge5` | ≥3 / ≥5 条同拍发射拍占比 | S9 | `iss` |
| `iss_empty_cnt` / `iss_conflict_cnt` | 无发射拍 / 两口抢同项 | S9 | `iss` |
| `port_alu_busy[3:0]` / `_all` | 每 ALU 口忙 / 4 口全忙 | S9 | `iss` |
| `br_redir_latency` | 分支发射拍 → redirect 拍 | S10 | `ex_alu` |
| `dir_bad` / `tgt_bad` / `bpu_mispred_cnt` | 误预测率 / 目标错率 / 计数 | S10 | `ex_alu`+`rob` |
| `commit_cnt_ge4` | ≥4 条同拍提交占比 | RT | `rob` |
| `trc_in_cnt` / `trc_out_cnt` | 重放队列进出口（必须相等） | RT | `rob` |
| `rob_order_err` | 提交序违例 | RT | `rob` |
| `prf_conflict_err` / `prf_stale_drop_cnt` | 双写仲裁错 / 迟到写丢弃 | S11 | `prf` |
| `ldq_replay_cnt` / `ld_st_order_fail` / `ld_fwd_cnt` | replay 率 / 顺序违例 / 前递数 | S11 | `lsq` |
| `lsq_idle_lat` | `drain` → `idle` 拍数 | RT | `lsq` |
| `l1d_miss_cnt` / `mshr_full_cnt` / `wbuf_full_cnt` / `l1d_hit_under_miss_cnt` | 缺失与压力 | S11 | `dcache` |
| `ser_stall_cnt` | 串行点停顿占 CPI | RT | `csr_bridge` |
| `boot_ok` | `m1_boot` 的 `tohost==1` | — | `ooo_gate.sh` |

### 4.3 探针纪律（三条）

1. 探针只在 `OPENPIF_OOO_PERF_PROBE` 宏下编译；关闭后逐拍等价（老核 `OPENPIF_NO_PERF_PROBE` 同纪律）。
2. 任何 `_cnt` 不得进入 `rdy`/`vld` 组合路径（不得影响功能）。
3. 里程碑行的 i10 必须用**无探针**编译复测，两次差 ≤0.5%。

---

## 5 里程碑映射（沿用 W9 §4 的 `SC-3-0x`，不新增 ID）

| 里程碑 | 判据 | 达成切片 | 备注 |
|---|---|---|---|
| SC-3-00 | 新核跑通 `m1_boot`（`tohost=1`） | W9.0c | 骨架即达 |
| SC-3-01 | i10 ≤ 6,000,000（1.67） | W9.2b | 6 宽换名/派发/ROB 落地 |
| SC-3-02 | i10 ≤ 4,000,000（2.50） | W9.3c | OoO 发射 + 4 ALU |
| SC-3-03 | i10 ≤ 3,000,000（3.33） | W9.4b | 2 load/拍 + hit-under-miss |
| SC-3-04 | i10 ≤ 2,200,000（4.55） | W9.6b | `dir_bad ≤4%` |
| SC-3-05 | i10 ≤ 1,800,000（5.56） | W9.7（前 3 项） | 收尾第一阶段 |
| SC-3-06 | i10 ≤ 1,428,571（**7.00**） | W9.7（全部） | VCS 复核 + 无探针编译复核 |

**未达标处置**：任何里程碑未达，**不得**下调参数/关闭结构（W9 §1 C4）—— 在该切片原地向前修，
并把「假设 | 预测 | 实测 | keep/discard」记入 `reports/experiment/ledger.md`（ST7）。
