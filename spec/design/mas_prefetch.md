---
title: OpenPif（原 OPENPIF）预取 / 自适应写分配 / L2 配置微架构规格（as-built）
type: composite
purpose: mas
status: pending
version: "0.1.0"
created: 2026-11-13
updated: 2026-11-13
audience: both
direction: output
tags: [mas, prefetch, amr, l2, mccr2, mhint, cache]
related_docs:
  - mas_memory.md
  - mas_l2.md
  - mas_backend.md
  - assumptions.md
  - bitfield_ocr.md
  - ../spec/cache_mmu.md
  - ../spec/sram_list.md
  - ../plan/manual_gap_audit/part-B.md
section_meta: []
---

# OpenPif（原 OPENPIF）预取 / 自适应写分配 / L2 配置微架构规格（as-built）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件是手册缺口 **B-06**（L1D 8 通道预取、L1 自适应写分配 AMR、L2 指令/TLB 预取、
`MCCR2`）与 **B-07**（L2 RAM 延时 setup+latency，latency≥2 时 RAM 时钟二分频）的
微架构落地记录。对应实现：

| 模块 | 文件 | 角色 |
|---|---|---|
| `openpif_l1d_pf` | `rtl/cache/openpif_l1d_pf.sv` | L1D 8 通道 stride 数据预取器 |
| `openpif_l1d_amr` | `rtl/cache/openpif_l1d_pf.sv` | L1 自适应写分配（AMR）检测器 |
| `openpif_l2_cfg` | `rtl/l2/openpif_l2_cfg.sv` | `MCCR2` 译码、RAM 延时/时钟、L2 预取发生器 |
| 单测 | `verification/tb/unit/tb_openpif_prefetch.sv` + `verification/tb/unit/run_prefetch_unit.sh` | 3 组 DUT、60+ 检查 |
| directed | `verification/testcases/directed/m5_prefetch/` | 预取/AMR 不改变功能可见性 |

| 我需要… | 章节 |
|---|---|
| 查 B-06/B-07 落地了哪些模块、是否接线 | §0、§6 |
| 查 L1D 8 通道预取器的接口与 stride 算法 | §1 |
| 查 AMR 的按页判据与与现有 `cfg_amr` 的关系 | §2 |
| 查 `MCCR2` 位表与位序取证 | §3.1 |
| 查 RAM 延时表 7.3/7.4 与 2 分频时钟 | §3.2、§3.3 |
| 查 L2 指令/TLB 预取的行为 | §4 |
| 复跑单测 / directed / 回归 / lint | §5 |
| 查仍未闭环的接线项 | §6、§7 |

**接线状态（重要）**：三个 RTL 模块都是**独立叶子**，尚未接入 `openpif_core` / `openpif_l1d` /
`openpif_l2`。接线请求见 `plan/wiring_req/l1d_pf.md`（L1D 侧）与
`plan/wiring_req/l2_cfg.md`（L2/CSR 侧）。**未接线时它们是死代码**：不影响
现有回归、不改变任何架构可见行为（`m5_prefetch` 的 golden 因此对有/无接线都成立）。

## 0. 手册依据

| 项 | 手册 | 位置 |
|---|---|---|
| L1D 最多 8 通道、连续/间隔（stride ≤ 32 行）、正/反向预取、cache 无效/清除期间停止、`MHINT.DPLD`/`D_DIS` | R3S1 §7.5.2 | PDF p95–p96 / printed p68–p69 |
| L1 自适应写分配（连续写 → 按页关闭，cacheop 期间关闭、完成后重新检测，`MHINT.AMR`） | R3S1 §7.5.3 | PDF p96 / printed p69 |
| L2 指令预取 0/1/2/3 行、TLB 预取固定 1 行、4KB 边界停止、`MCCR2` 配置 | R3S1 §7.5.4 | PDF p96 / printed p69 |
| `MCCR2` 字段（`IPRF/TPRF/TLTNCY/TSETUP/DLTNCY/DSETUP/ECCEN/L2EN/RFE/pae`） | R3S1 §19.4.1.4 图 19.31 | PDF p397–p399 / printed p370–p372 |
| RAM 延时表 7.2 / 有效延迟表 7.3（TAG，≤5）/ 表 7.4（DATA，≤9）；latency≥2 → RAM 时钟 2 分频 | R3S1 §7.4.4 | PDF p93–p95 / printed p66–p68 |
| `MHINT` 字段（`DPLD/D_DIS/AMR/IPLD/TPRF` 等） | R3S1 §19.4.1.6 图 19.33 | PDF p401–p403 / printed p374–p376 |

## 1. L1D 8 通道 stride 预取器（`openpif_l1d_pf`）

### 1.1 接口

| 信号 | 方向 | 位宽 | 说明 |
|---|---|---|---|
| `cfg_dpld` | I | 1 | `MHINT.DPLD`：0 = 预取关闭（同时清空通道与在飞作业） |
| `cfg_d_dis[1:0]` | I | 2 | `MHINT.D_DIS`：0→2 行、1→4 行、2→8 行、3→16 行 |
| `cfg_freeze` | I | 1 | D-Cache 无效/清除操作进行中：期间不发请求并清空通道 |
| `kill` | I | 1 | 失效/flush 脉冲（与 `cfg_freeze` 同效，供 cacheop 起始拍使用） |
| `miss_vld` | I | 1 | 来自 L1D 的 `lsu_l1d_miss_vld`（行缺失分配） |
| `miss_row` | I | `PA_W` | 来自 L1D 的 `lsu_l1d_miss_row`（64B 对齐行地址，低 6 位不用） |
| `miss_ld` | I | 1 | 1 = load 缺失（只有读缺失参与 stride 学习） |
| `miss_bypass` | I | 1 | 1 = 该缺失属 NC/SO/PBMT（`attr[3] \| !attr[2] \| attr[1:0]!=0`），不预取 |
| `pf_req_vld/rdy` | O/I | 1 | 预取请求（**可丢弃**、无重试、不产生异常） |
| `pf_req_pa` | O | `PA_W` | 预取行地址（64B 对齐） |
| `ch_vld_o[7:0]` | O | 8 | 通道有效位（观测/PMU） |
| `pf_lines_o` | O | 5 | 本次预取行数（2/4/8/16，由 `D_DIS` 译码） |

### 1.2 算法（每个通道 `{valid, tag(行号), stride(有符号, 行)}`）

缺失事件（`miss_vld && miss_ld && !miss_bypass && dpld && !freeze`）时，对
`L = miss_row[PA_W-1:6]` 与全部通道并行做差：

```text
delta[i] = L - ch_tag[i]            // 有符号，行单位
stride_hit[i] = ch_v[i] && ch_st[i] != 0 && delta[i] == ch_st[i] && |delta[i]| <= 32
cand[i]       = ch_v[i] && delta[i] != 0 && |delta[i]| <= 32
```

优先级：

1. **`stride_hit`（通道已建立）**：更新 `ch_tag`，按 `D_DIS` 起作业预取
   `L + stride, L + 2·stride, …`；
2. 否则 **`cand`（新 stride）**：`ch_st = delta`、`ch_tag = L`，本次**不预取**
   —— 下一次同 stride 缺失才会命中 `stride_hit`（「连续两次同 stride 才建立」，
   对应手册「匹配出固定的访问模式后」）；
3. 否则分配空闲通道（从 `rr_ptr` 轮转），`stride = 0`；
4. 通道全满 → 覆盖 `rr_ptr` 指向的通道。

`stride = 0` 的通道永不触发 `stride_hit`，因此「同一行重复缺失」不会预取。

### 1.3 作业与背压

- 单个在飞的预取作业：`{j_ln, j_st, j_pg, j_rem, j_wait}`；每拍产出一条请求，
  地址 = `j_ln + j_st`（模 2^34 加法，支持负 stride）。
- **4KB 边界**：每一步比较目标行页号与 `j_pg`，不等即终止作业（手册 §7.5.4 的
  4KB 口径，L1 沿用；手册未在 §7.5.2 写死，按 §7.5.4 统一）。
- **可丢弃**：`pf_req_rdy` 连续 `PF_RETRY=8` 拍为 0 → 放弃整个作业（预取不反压
  主通路、不重试；MSHR 满时 load 优先）。
- 新缺失事件会覆盖未完成作业（预取天然可丢）。
- `!dpld` / `cfg_freeze` / `kill`：清空通道、作业与等待计数。

### 1.4 断言（`ifndef SYNTHESIS`）

| 断言 | 语义 |
|---|---|
| `!cfg_dpld && pf_req_vld` → error | **禁用位生效**（验收项） |
| `cfg_freeze && pf_req_vld` → error | cacheop 期间不预取 |
| `pf_req_pa[5:0] != 0` → error | 请求按行对齐 |
| `j_st == 0` / `\|j_st\| > 32` → error | stride 非法 |
| `pf_req_pa[PA_W-1:12] != j_pg` → error | 跨页预取 |
| `CH_NUM > 8` → error | 通道数不超过手册上限 |

## 2. L1 自适应写分配 AMR（`openpif_l1d_amr`）

### 2.1 算法

- 输入：`store_vld`（cacheable store）、`store_pa`、`cfg_amr`（`MHINT.AMR`）、`cfg_freeze`。
- 状态：`{page_q, ln_q, have_prev, run_cnt, off_vld_q, off_pg_q}`。
- 同一 4KB 页内 store 行号**逐行 +1** 时 `run_cnt++`；达到 `DETECT_LINES=4`
  （本地取舍 M-P-02：手册只说「连续多条缓存行」，未给条数）→ 登记该页为
  「写不分配」。
- 同一行重复 store：计数不变；跨页或非连续行：`run_cnt = 1`。
- `cfg_freeze` / `!cfg_amr`：清空登记与计数（手册「cacheop 关闭、完成后重新检测」）。
- 输出 `page_off_vld/page_off`（供 L1D 按页判写分配）+ 组合 `wa_off`
  （当前 store 命中登记页时 = 1）；触发那一条 store 本身仍按正常策略处理。

### 2.2 与 L1D 现有 `cfg_amr` 的关系

`rtl/cache/openpif_l1d.sv` 当前的 `cfg_amr=1` 语义是**整体关闭写分配**（保守实现，
该文件 §caution 8 自陈未实现手册启发式）。本模块提供**按页**判据：接线后
`l1d_cfg_amr` 应改为「`MHINT.AMR` 使能」，而「是否跳过本笔写分配」由
`wa_off` 决定（见 `plan/wiring_req/l1d_pf.md`）。

## 3. L2 配置（`openpif_l2_cfg`）

### 3.1 `MCCR2` 位表（图 19.31，OCR 抽取 + 正文交叉验证）

| 位 | 字段 | 宽度 | 读写 | 本实现 |
|---|---|---|---|---|
| 0 | `L2EN` | 1 | RW | L1 关闭时是否允许分配 L2 |
| 1 | `ECCEN` | 1 | RO（镜像） | 手册 §7.7.3 明文「MCCR2 bit1 使能 L2 ECC」→ 位号一致；本实现为 `params_pkg::ECC_L2_EN && ECC_L2_IMPL` 的只读镜像（写忽略，WARL） |
| 2 | — | 1 | RO 0 | 保留 |
| 3 | `RFE` | 1 | RO 1 | 严格 inclusive（OpenPifV3 固定 1）；本模块用 `RFE_HW` 覆盖写入 |
| 16 | `TPRF` | 1 | RW | TLB 预取使能 |
| 19 | `DSETUP` | 1 | RO | DATA RAM 额外 setup 拍，取 `params_pkg::L2_DATA_SETUP_FLOP` |
| 22:20 | `DLTNCY` | 3 | RW | DATA RAM 访问周期 1..8 |
| 24 | `TSETUP` | 1 | RO | TAG RAM 额外 setup 拍，取 `params_pkg::L2_TAG_SETUP_FLOP` |
| 27:25 | `TLTNCY` | 3 | RW | TAG RAM 访问周期：`000→1 … 011→4`、`1xx→5` |
| 29:28 | — | 2 | RO 0 | 保留（厂商推荐值 `0xE249_000B` 在此写 `0b10`，本实现忽略） |
| 31:30 | `IPRF` | 2 | RW | L2 指令预取行数 0/1/2/3 |
| 32 | `PAE` | 1 | RW | partition 访问使能 |
| 63:33 | — | — | RO 0 | 保留 |

位序取证：`spec/design/bitfield_ocr.md` 图 19.31 的 OCR 行
`| 63 | 33 | 32 | pae |`、`3130 … 2928 … 26 25 … 24 … 22212019 … 18/16 … 3 2 1 0`
与字段名 `IPRF / TLTNCY / DLTNCY / TPRF / TSETUP / DSETUP / L2EN / RFE / ECCEN`；
与手册正文一致的三处硬约束：① bit1 = ECCEN（§7.7.3）；② `RFE` 固定 1（§7.4.1 严格
inclusive）；③ 厂商推荐值 `0xE249_000B` 解出 `IPRF=3`（最优性能开满指令预取）、
`TPRF=1`、`DLTNCY=100→5 拍`、`TLTNCY=001→2 拍`、`DSETUP=1`、`L2EN=1`、`ECCEN=1`、
`RFE=1`、`PAE=0` —— 全部落在合理取值域内。

> **第二证据与分歧**：同一张图 19.31 的另一路视觉识别给出
> `TPRF=31 / IPRF=[30:29] / TLTNCY=[20:18] / DLTNCY=[17:16] / L2EN=2 / ECCEN=1 / RFE=0`。
> 两种读法对厂商推荐值 `0xE249_000B` **都自洽**（bit31/16、bit30:29/31:30 都能解出
> 「TPRF=1、IPRF=3」）。本实现取上表（文本 OCR 版），差异集中在
> `TPRF/IPRF/TLTNCY/DLTNCY` 的 ±4 位偏移与低 4 位的 `L2EN/RFE` 互换；**接线前
> MUST 对照 PDF 图 19.31 逐位确认**（`plan/wiring_req/l2_cfg.md` §1.1 同步标注）。
> 风险面有限：位序错只会导致「配置值不如预期」，不会有功能/一致性风险。

> **与 A-106 的冲突**：`spec/design/mas_l2.md` A-106 记 `MCCR2[0]=PAE`。图 19.31
> 明确 `pae` 在 bit32、bit0 是 `L2EN`。本模块对两者都支持：架构值按图 19.31；
> 另导出 `mccr2_for_l2`，其中 **bit0 被重写为 `pae`**，供 `openpif_l2.csr_l2_mccr2`
> 端口（按 A-106 只消费 bit0 当 PAE）直接使用。**`mccr2_for_l2` 不是架构值**。

### 3.2 有效访问延迟（表 7.3 / 7.4）

```text
tag_lat_n  = (TLTNCY >= 4) ? 5 : TLTNCY + 1          // 1..5
data_lat_n = DLTNCY + 1                              // 1..8
tag_cycles  = min(tag_lat_n  + TSETUP, 5)            // 表 7.3：1xx 且 setup=1 仍 5
data_cycles = data_lat_n + DSETUP                    // 表 7.4：1..9
```

`TSETUP/DSETUP` 为只读：译码一律取硬件参数 `TAG_SETUP_HW`/`DATA_SETUP_HW`，
写这两位无效果。

**参数单一真源**：模块参数默认值全部取自 `openpif_params_pkg`
（`L2_TAG_LAT` / `L2_DATA_LAT` / `L2_TAG_SETUP_FLOP` / `L2_DATA_SETUP_FLOP` /
`ECC_L2_EN && ECC_L2_IMPL`），SoC 侧改配置走 `OPENPIF_CFG_W0` 并在例化时覆盖参数，避免
「设计期参数 vs 运行期寄存器」分叉。复位值由 `mccr2_reset` 输出给出：
当前 pkg 默认（`ECC_L2_IMPL=0`、latency 1/1、setup 0）下为
`64'h0000_0000_0000_0009`（L2EN/RFE，ECCEN=0）；S7 把 `ECC_L2_IMPL` 置 1 后为
`0xB`（L2EN/ECCEN/RFE）。

> `ECCEN = ECC_L2_EN && ECC_L2_IMPL`：`ECC_L2_EN` 是设计意图，`ECC_L2_IMPL` 是
> 「`rtl/l2/` 是否已有 SECDED 消费方」（A-104；C2-2 S7 之前为 0）。默认配置下
> 读回 `ECCEN=0`，S7 落地后把 `ECC_L2_IMPL` 置 1 才对外可见。

### 3.3 RAM 时钟

- `ram_div2 = (tag_lat_n >= 2) || (data_lat_n >= 2)`（手册「latency 硬件配置值
  ≥ 2」按**配置 latency** 判，setup 不计入）。
- `ram_div2=1`：`div_q` 每拍翻转，`ram_clk = div_q`（50% 占空比、`clk/2`），
  `ram_clk_en = ~div_q`（每个 RAM 拍一次有效电平）。
- `ram_div2=0`：`ram_clk = clk`，`ram_clk_en = 1`。
- 集成口径：`ram_clk` 送 SRAM 时钟端，**必须**经 DFT 的 `pad_yy_dft_mcp_hold`
  关断（`mas_backend.md` §9）；STA 按 generated clock 约束（周期 = 2×`clk`）。

### 3.4 `MHINT` 相关字段（图 19.33，供 CSR owner 实现）

预取/AMR 的使能位在 `MHINT`（0x7C5）。图 19.33 的位图经两次独立视觉识别并与厂商
推荐值 `MHINT=0x031E_A32C`（§16.1 最优性能配置）交叉验证，得到**自洽**的读数
（推荐值把这些字段全部打开，且 D_DIS/L2_DIS 的条数编码落在合理档位）：

| 位 | 字段 | 本波用途 | 置信度 |
|---|---|---|---|
| 2 | `DPLD` | L1D 预取使能（→ `openpif_l1d_pf.cfg_dpld`） | 高（推荐值 bit2=1） |
| 3 | `AMR` | L1 自适应写分配使能（→ `openpif_l1d_amr.cfg_amr`） | 高（推荐值 bit3=1） |
| 5 | `AMR2` | L2 自适应写分配（未实现） | 中 |
| 7:6 | — | 保留 | — |
| 8 | `IPLD` | L1I 指令预取使能（→ `openpif_l1i.cfg_ipld`，已存在） | 高（推荐值 bit8=1） |
| 14:13 | `D_DIS` | L1D 每次预取行数 0/1/2/3 → 2/4/8/16 | 高（推荐值 = 01 → 4 行） |
| 17:16 | `L2_DIS` | L2 预取行数（当前由 `MCCR2.IPRF` 承担，本波不用） | 中（推荐值 = 01 → 16 行） |
| 19 | `ECC` | L1 校验使能（手册 §7.7.1/§7.7.2 明文「bit 19」） | 高 |
| 其余 | `LPE/IWPE/SRE/NO_SPEC/L2PLD/TPRF/TLBPLD/…` | 不在本波范围 | UNKNOWN |

> 只在 `MHINT` 实现后这些位才有软件入口；未实现时 `cfg_*` 恒 0（预取/AMR 关闭），
> 行为与今日完全一致。

### 3.5 `PAE` 安全门

`PAE_EN=0`（默认）时 `pae` 只读 0。原因：`openpif_l2` 的 `way_mask` 是
`!PAE || MLLWP[...]`，而 core 目前把 `csr_l2_mllwp` tie 0 —— `PAE=1` 会让
`way_mask` 全 0、L2 无法分配。PAE 的使能必须与 MLLWP 一起接（M4 的 partition 波次）。

## 4. L2 预取发生器（`openpif_l2_cfg` 内）

| 项 | 行为 | 依据 |
|---|---|---|
| 指令预取 | `ifu_miss_vld` 且 `IPRF!=0` → 预取 `IPRF` 条**后续连续行**，全部回填 L2 | §7.5.4 第 1 条 |
| TLB 预取 | `tlb_miss_vld` 且 `TPRF=1` → 固定 1 条后续行，`pf_req_tlb=1` | §7.5.4 第 2 条 |
| 4KB 边界 | 每步比较页号，跨页立即停止 | §7.5.4 第 3 条 |
| 背压 | 与 L1D 同款：`pf_req_rdy` 连续 8 拍为 0 → 放弃 | 【设计选择】M-P-03 |
| flush | `cfg_flush=1`（L2 整表 CMO/flush 引擎忙）期间不发请求并清作业 | 一致性安全 |
| 仲裁 | 单作业；`IPRF` 事件优先于 `TPRF`；作业在飞时新事件被忽略（预取可丢） | M-P-03 |

## 5. 验证

| 层 | 命令 | 判据 |
|---|---|---|
| 单元 | `bash verification/tb/unit/run_prefetch_unit.sh` | `RESULT PASS: tb_openpif_prefetch`（60+ 检查，A/B/C 三组） |
| directed（关闭态） | `bash utils/rtl_sim.sh --case m5_prefetch` | `RESULT m5_prefetch PASS` + `signature: MATCH`（as-built 23574 拍） |
| directed（打开态） | `bash utils/rtl_sim.sh --case m5_prefetch_on` | `RESULT m5_prefetch_on PASS` + `signature: MATCH`；写 `MHINT=0x400C` 并读回 |
| 回归 | `bash utils/regress.sh --jobs 3` | 全绿；`m5_prefetch`/`m5_prefetch_on`/`m1_prefetch`/`m3_mem`/`m3_cmo`/`m3_l2_cov` 均 PASS+MATCH |
| lint | `bash utils/rtl_lint.sh --path rtl` | 0 warning / 0 error |
| 商用 | `bash utils/rtl_vcs_compile.sh` | exit=0（全 rtl 编译通过） |
| 商用仿真 | `bash utils/regress.sh --sim vcs --jobs 1 --case m5_prefetch(_on)` | VCS V-2023.12-SP2 @ <EDA_NODE>：`m5_prefetch` PASS 23574 / `m5_prefetch_on` PASS 17767，均 MATCH |

「功能可见性」的成对判据：`m5_prefetch`（MHINT 复位值）与 `m5_prefetch_on`
（DPLD/AMR 打开）跑同一套访问模式，golden 都由 ISS 生成 —— 打开性能特性后
signature 必须不变。手工附加检查：把 `m5_prefetch_on` 的 `csrs 0x7c5,a4`
改成 `nop` 再跑，除 `w6`（MHINT 读回）外 signature 必须逐字相同。

单元测试覆盖面（`verification/tb/unit/tb_openpif_prefetch.sv`）：

- A1 复位 / A2 `DPLD=0` 全静默 / A3 `stride=+1` + `D_DIS=0`→2 行 / A4 `stride=+4` /
  A5 负 stride / A6 跨 4KB 只发 1 条 / A7 `D_DIS=2`→8 行 / A8 冻结清空+重新检测 /
  A9 旁路门控 / A10 store 缺失不学习 / A11 `rdy=0` 超时放弃 / A12 通道轮转；
- B1 4 行触发 / B2 跨页隔离 / B3 同行重复写 / B4 `AMR=0` / B5 cacheop 后重新检测；
- C1 复位值（`0x9`）/ C2 latency 1/2/3 三档 + setup 极值档的有效延迟 /
  C3 latency≥2 的 2 分频波形 / C4 `IPRF`/`TPRF` 译码与预取条数 /
  C5 跨 4KB 停止 / C6 flush 期间不预取。

## 6. 未闭环项

| # | 项 | 影响 | 处置 |
|---|---|---|---|
| 1 | `openpif_l1d_pf` / `openpif_l1d_amr` 已在 `openpif_core.sv` 例化（`u_l1d_pf` / `u_l1d_amr`），`openpif_l2_cfg` **尚未**例化 | 预取/AMR 可配，但 L2 延时仍不可配 | `plan/wiring_req/l2_cfg.md`（CoreWiring/CohC2） |
| 2 | ~~`MHINT`（0x7C5）CSR 未实现~~ → 已实现（`openpif_csr.mhint_q`，`csrr` 读回写入值；`m5_prefetch_on` 校验 `w6=0x400C`） | — | 位号仍按图 19.33 OCR，待 PDF 复核 |
| 3 | `MCCR2`（0x7C3）CSR 未实现（`core` 内 `csr_l2_mccr2` 仍接 `64'b0`） | L2 延时/预取不可配 | wiring req §1 |
| 4 | L2 流水延时未参数化（`openpif_l2.sv` 固定 3 拍命中） | B-07 的「有效延迟=表 7.3/7.4」只在 cfg 侧可观测 | wiring req §3（CohC2） |
| 5 | `MHINT.AMR2`（L2 侧自适应写分配）未实现 | 手册提及但 B-06 未列 | 记为后续项 |
| 6 | 预取效率/覆盖率无 PMU 计数 | 只影响性能评估 | 端口已留（`ch_vld_o`/`pf_lines_o`） |
| 7 | ~~`lsu_l1d_miss_row` 是 4KB 页对齐~~ → 已改为 64B 行对齐（CmoSem）。实测：16 次 stride=4 缺失分别报 `0x80006000/6100/6200…`，预取器学到 stride=+4，`pf_req_vld` 发出并 `rdy=1` 受理 | — | 修复后 `m5_prefetch_on` 仍 PASS+MATCH |
| 8 | ~~AMR `store_pa` 接 VA~~ → 已改为 `lsu_l1d_req_pa`（物理地址） | — | 已闭环 |
| 10 | **预取借 p0 唯一请求槽 ⇒ 紧循环内净收益为 0**（一次预取缺失与被省掉的 demand 缺失占同一流水） | 预取只在「核里有其它可重叠工作」时缩短关键路径；压力测试的拍数不会因 DPLD 变化 | 这是 §1.3 背压方案的直接后果，属已知设计取舍；若要收益需独立预取端口/第二个 MSHR 槽（成本更高） |
| 9 | VCS 不接受模块体内的 `import openpif_params_pkg::*`（`PAGE_SHIFT` 未声明） | 两个新文件已全部改为全限定名且无 `import`；`utils/rtl_vcs_compile.sh` exit=0 | 新增 RTL 一律全限定 |

## 7. 本地假设

| 编号 | 假设 | 依据 | 影响面 |
|---|---|---|---|
| M-P-01 | 4KB 边界口径统一按 §7.5.4（L1 预取也遵守） | 手册 §7.5.2 未写边界，§7.5.4 只写 L2 | 预取范围 |
| M-P-02 | AMR 的「连续多条」取 4 行（256B） | 手册未给条数 | 写不分配时机 |
| M-P-03 | 单预取作业、超时 8 拍丢弃、`IPRF` 优先于 `TPRF` | 手册未给仲裁/背压 | 预取效率 |
| M-P-04 | `TLTNCY` 在 bit27:25、`DLTNCY` 在 bit22:20、`IPRF` 在 bit31:30、`TPRF` 在 bit16 | 图 19.31 文本 OCR + 视觉识别 + 厂商推荐值 `0xE249_000B` 反解；视觉另给出 `TPRF=31/IPRF=[30:29]/L2EN=2/RFE=0` 的读法，两种读法对推荐值都自洽，故取本表 | `MCCR2` 兼容性 |
| M-P-07 | `MHINT`：`DPLD=2`、`AMR=3`、`IPLD=8`、`D_DIS=[14:13]`，`ECC=19` | 图 19.33 视觉识别 + 推荐值 `0x31E_A32C` 交叉验证 | 使能位 |
| M-P-05 | `ram_div2` 判据用配置 latency（不含 setup） | 手册原文「latency 硬件配置值 ≥ 2」 | RAM 时钟 |
| M-P-06 | 预取请求按 `valid/ready` 丢弃式握手（不占 MSHR 保底名额） | 手册只说「硬件自动预取」，未给背压 | 与 MSHR 的耦合 |

## 8 需求表（REQ）

> 每条 = 一条可独立验证的能力断言，内容取自本文件 §1–§4 的既有条文。**接线状态**（§6 第 1 项）
> 不作为需求：三个模块当前是独立叶子，本节断言的是「模块级可验证行为」，不是「core 已集成」。
> L2 延时/预取条数/4KB 的验收与 `mas_backend.md` 已有条目语义等价，按共享面**只引用**其 AC，不新建。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-PF-L1DPF-01 | L1D 预取器维护最多 8 个通道（`{valid, tag 行号, stride}`），stride 以 64B 行为单位、绝对值 ≤32，支持正负方向；通道分配按 `rr_ptr` 轮转，全满时覆盖 `rr_ptr` 指向的通道 | L1DPF | AC-PF-L1DPF-01 |
| REQ-PF-L1DPF-02 | 只有 `miss_vld && miss_ld && !miss_bypass && cfg_dpld && !cfg_freeze` 的缺失参与学习：store 缺失与 NC/SO/PBMT 旁路缺失既不更新通道也不发预取 | L1DPF | AC-PF-L1DPF-02 |
| REQ-PF-L1DPF-03 | 「连续两次同 stride 才建立」：首次出现的新 stride 只登记为候选（不预取），下一次同 stride 缺失命中该通道时才起预取作业；`stride=0` 的通道永不命中，同行重复缺失不预取 | L1DPF | AC-PF-L1DPF-03 |
| REQ-PF-L1DPF-04 | 预取行数由 `cfg_d_dis[1:0]` 译码：0→2 行、1→4 行、2→8 行、3→16 行，`pf_lines_o` 与译码一致 | L1DPF | AC-PF-L1DPF-04 |
| REQ-PF-L1DPF-05 | 同时只有 1 个在飞作业，每拍最多发出 1 条预取请求；地址为 `j_ln + j_st`（按行号模加，支持负 stride）且 64B 对齐 | L1DPF | AC-PF-L1DPF-05 |
| REQ-PF-L1DPF-06 | 预取每一步都检查页号：目标行与作业起始行不同 4KB 页时立即终止作业（跨页不发请求） | L1DPF | AC-PF-L1DPF-06 |
| REQ-PF-L1DPF-07 | 预取请求为可丢弃握手：`pf_req_rdy` 连续 `PF_RETRY=8` 拍为 0 即放弃整个作业，不反压主通路、不重试、不产生异常 | L1DPF | AC-PF-L1DPF-07 |
| REQ-PF-L1DPF-08 | `cfg_dpld=0`、`cfg_freeze=1` 或 `kill=1` 时清空全部通道、在飞作业与等待计数，且期间不发任何预取请求 | L1DPF | AC-PF-L1DPF-08 |
| REQ-PF-L1DAMR-01 | 同一 4KB 页内 store 行号逐行 +1 连续出现达 `DETECT_LINES=4` 行时，把该页登记为「写不分配」并输出 `page_off_vld`/`page_off` | L1DAMR | AC-PF-L1DAMR-01 |
| REQ-PF-L1DAMR-02 | 同一行重复 store 不推进计数；跨页或非连续行把 `run_cnt` 重置为 1（不跨页合并连续写） | L1DAMR | AC-PF-L1DAMR-02 |
| REQ-PF-L1DAMR-03 | `cfg_amr=0` 或 `cfg_freeze=1` 时清空登记与计数，冻结解除后从零重新检测 | L1DAMR | AC-PF-L1DAMR-03 |
| REQ-PF-L1DAMR-04 | 组合输出 `wa_off` 仅在当前 store 命中已登记页时为 1，且触发登记的那一条 store 本身仍按正常写分配策略处理（不自我否定） | L1DAMR | AC-PF-L1DAMR-04 |
| REQ-PF-L2CFG-01 | `MCCR2` 按图 19.31 位表译码：`L2EN`(0)、`ECCEN`(1)、`RFE`(3)、`TPRF`(16)、`DSETUP`(19)、`DLTNCY`(22:20)、`TSETUP`(24)、`TLTNCY`(27:25)、`IPRF`(31:30)、`PAE`(32)；保留位读 0，只读位写入无效果 | L2CFG | AC-PF-L2CFG-01 |
| REQ-PF-L2CFG-02 | 只读字段取值来自硬件参数：`ECCEN = ECC_L2_EN && ECC_L2_IMPL`、`RFE` 由 `RFE_HW` 覆盖、`TSETUP/DSETUP` 取 `L2_TAG_SETUP_FLOP`/`L2_DATA_SETUP_FLOP`，不受软件写入影响 | L2CFG | AC-PF-L2CFG-02 |
| REQ-PF-L2CFG-03 | 复位值 `mccr2_reset` 由 `openpif_params_pkg` 默认值算出（当前 `ECC_L2_IMPL=0`、latency 1/1、setup 0 → `0x9`），与 CSR 侧 `o_mccr2` 复位值一致 | L2CFG | AC-PF-L2CFG-03 |
| REQ-PF-L2CFG-04 | 有效访问延迟按表 7.3/7.4 计算：`tag_lat_n = (TLTNCY>=4) ? 5 : TLTNCY+1`、`data_lat_n = DLTNCY+1`、`tag_cycles = min(tag_lat_n+TSETUP,5)`、`data_cycles = data_lat_n+DSETUP` | L2CFG | AC-L2-03 |
| REQ-PF-L2CFG-05 | 配置 latency ≥2 时 `ram_div2=1`：`ram_clk` 为 `clk` 二分频且 50% 占空比，`ram_clk_en` 每个 RAM 拍给一次有效电平；latency <2 时 `ram_clk=clk`、`ram_clk_en=1` | L2CFG | AC-L2-04 |
| REQ-PF-L2CFG-06 | L2 指令预取在 `ifu_miss_vld` 且 `IPRF!=0` 时预取 `IPRF` 条后续连续行并回填 L2；TLB 预取在 `tlb_miss_vld` 且 `TPRF=1` 时固定预取 1 行；两者都跨 4KB 页即停止 | L2CFG | AC-L2-09 |
| REQ-PF-L2CFG-07 | 预取发生器为单作业：`IPRF` 事件优先于 `TPRF`，作业在飞时新事件被忽略；`pf_req_rdy` 连续 8 拍为 0 则放弃该作业 | L2CFG | AC-PF-L2CFG-04 |
| REQ-PF-L2CFG-08 | `cfg_flush=1`（L2 整表 CMO/flush 忙）期间不发预取请求并清空作业 | L2CFG | AC-PF-L2CFG-05 |
| REQ-PF-L2CFG-09 | `PAE_EN=0`（默认）时 `pae` 字段只读 0；`mccr2_for_l2` 把 bit0 重写为 `pae` 供 `openpif_l2` 使用，且该值**不是**架构读回值 | L2CFG | AC-PF-L2CFG-06 |
| REQ-PF-L2CFG-10 | 预取/AMR 等性能特性开关只影响性能：同一访问模式在 `DPLD/AMR` 关闭与打开两种配置下，退休签名逐字相同 | L2CFG | AC-PF-L2CFG-07 |

## 9 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-PF-L1DPF-01 | 通道组织与轮转 | 8 个通道各建立不同 stride 后 `ch_vld_o=8'b1111_1111`；第 9 个 stride 覆盖 `rr_ptr` 指向通道（观测被覆盖通道的 tag 变化）；stride 绝对值 >32 不建立 | R3S1 §7.5.2（PDF p95–p96）；MAS §1.2 |
| AC-PF-L1DPF-02 | 学习事件门控 | `miss_bypass=1` 或 `miss_ld=0` 时不改变通道状态；`cfg_dpld=0`/`cfg_freeze=1` 时不学习也不发请求 | R3S1 §7.5.2（PDF p95–p96）；MAS §1.2 |
| AC-PF-L1DPF-03 | 两次同 stride 才建立 | 第 1 次缺失无 `pf_req_vld`、第 2 次同 stride 才起作业；同一行重复缺失（stride=0）永不预取 | MAS §1.2 |
| AC-PF-L1DPF-04 | `D_DIS` 译码 | `D_DIS=0/1/2/3` 分别产生 2/4/8/16 条请求，`pf_lines_o` 与之一致 | R3S1 §19.4.1.6 图 19.33（PDF p401–p403）；MAS §1.1 |
| AC-PF-L1DPF-05 | 作业与地址 | 每次作业每拍 ≤1 条请求；`pf_req_pa[5:0]==0`；负 stride 作业地址按行号递减且无上溢下溢 | MAS §1.3；MAS §1.4（断言） |
| AC-PF-L1DPF-06 | 4KB 边界 | 起始行距页尾仅 1 行时，作业只发 1 条请求即终止（A6 用例） | R3S1 §7.5.4（PDF p96）；MAS §1.3（M-P-01） |
| AC-PF-L1DPF-07 | 背压放弃 | `pf_req_rdy=0` 连续 8 拍后作业被放弃、不再发请求，主通路取指/访存无额外停顿（A11 用例） | MAS §1.3（M-P-03/M-P-06） |
| AC-PF-L1DPF-08 | 关闭与冻结 | `DPLD=0` 全程无 `pf_req_vld`；`cfg_freeze`/`kill` 当拍清空 `ch_vld_o` 与作业；`A2`/`A8` 用例通过 | R3S1 §7.5.2（PDF p95–p96）；MAS §1.3（SVA：`!cfg_dpld && pf_req_vld` → error） |
| AC-PF-L1DAMR-01 | 连续 4 行触发 | 同页 4 条连续行 store 后 `page_off_vld=1` 且 `page_off` = 该页；第 3 条时仍为 0（B1 用例） | R3S1 §7.5.3（PDF p96）；MAS §2.1 |
| AC-PF-L1DAMR-02 | 重复与跨页 | 同一行重复 store 不推进计数；跨页的连续行不合并（`run_cnt` 回到 1，B2/B3 用例） | R3S1 §7.5.3（PDF p96）；MAS §2.1 |
| AC-PF-L1DAMR-03 | cacheop 后重新检测 | `AMR=0` 或 `cfg_freeze=1` 后登记与计数清零；解除后需重新累计 4 行才再次登记（B4/B5 用例） | R3S1 §7.5.3（PDF p96）；MAS §2.1 |
| AC-PF-L1DAMR-04 | `wa_off` 时序 | 未登记页 `wa_off=0`；登记页的后续 store `wa_off=1`；触发登记的那条 store 自身按原策略处理（观测写分配行为不变） | MAS §2.1；MAS §2.2 |
| AC-PF-L2CFG-01 | MCCR2 译码与只读 | 逐字段写入/读回：RW 位按 `MCCR2_WMASK`（L2EN/TPRF/DLTNCY/TLTNCY/IPRF/PAE）保存，只读位（ECCEN/RFE/TSETUP/DSETUP）写忽略，保留位读 0 | R3S1 §19.4.1.4 图 19.31（PDF p397–p399）；MAS §3.1 |
| AC-PF-L2CFG-02 | 硬件参数单一真源 | 改 `OPENPIF_CFG_W0`/例化参数后复位值与有效延迟随之变化，且软件写 `TSETUP/DSETUP` 不改变任何时序 | MAS §3.2；MAS §3.1 |
| AC-PF-L2CFG-03 | 复位值 | 默认参数下 `mccr2_reset == 64'h9`；`ECC_L2_IMPL=1` 后为 `0xB`（C1 用例） | R3S1 §19.4.1.4 图 19.31（PDF p397–p399）；MAS §3.2 |
| AC-PF-L2CFG-04 | 预取仲裁与背压 | 单作业：`IPRF` 与 `TPRF` 同拍事件时 `IPRF` 胜出；作业在飞时新事件被忽略；`rdy=0` 连续 8 拍放弃（C4 用例） | R3S1 §7.5.4（PDF p96）；MAS §4（M-P-03） |
| AC-PF-L2CFG-05 | flush 期间静默 | `cfg_flush=1` 期间无 `pf_req_vld`，作业被清空；解除后可重新起作业（C6 用例） | MAS §4（一致性安全） |
| AC-PF-L2CFG-06 | PAE 安全门 | `PAE_EN=0` 时读回 `pae=0` 且写无效；`mccr2_for_l2[0]` 跟随 `pae` 而架构读回 `MCCR2[0]` 仍为 `L2EN` | R3S1 §19.4.1.4（PDF p399）；MAS §3.5 |
| AC-PF-L2CFG-07 | 功能可见性 | `m5_prefetch`（MHINT 复位值）与 `m5_prefetch_on`（`DPLD/AMR` 打开）同激励下 `signature: MATCH` 且逐字相同；把 `m5_prefetch_on` 的 `csrs 0x7c5` 换成 `nop` 后除 `w6` 外签名不变 | R3S1 §7.5.2（PDF p95–p96）；MAS §5 |

### 未决（不进 REQ）

以下条目在本文件里是未接线/位序未定/未实现，缺稳定判据，**不能**写成需求：

- §6 第 1 项接线状态：`openpif_l1d_pf`/`openpif_l1d_amr` 已在 core 例化，`openpif_l2_cfg` 尚未例化。**未接线时模块是死代码**，因此「core 级可观测的 L2 延时配置」不能作为需求；本节的 L2CFG 需求只约束模块端口级行为。
- §3.1 第二证据与分歧：图 19.31 的另一路视觉识别给出 `TPRF=31 / IPRF=[30:29] / TLTNCY=[20:18] / DLTNCY=[17:16] / L2EN=2 / RFE=0`，与本文取用的读法对厂商推荐值 `0xE249_000B` 都自洽。**位序冻结前**字段位置不可作为验收判据（`M-P-04`）；AC-PF-L2CFG-01 验的是「按本文位表的一致实现」，真正对齐 PDF 需另行逐位复核。
- §3.4 / `M-P-07`：`MHINT` 的 `DPLD(2)/AMR(3)/IPLD(8)/D_DIS(14:13)/ECC(19)` 同为 OCR 结论，其中 `AMR2`、`L2_DIS` 标注为「中」置信度；位号本身不进需求。
- §3.3 集成口径：`ram_clk` 必须经 `pad_yy_dft_mcp_hold` 关断并由 STA 按 generated clock 约束——属后端/DFT 交付物，不在模块级需求内。
- §6 第 4 项：`openpif_l2` 流水延时未参数化（固定 3 拍命中），B-07 的「有效延迟=表 7.3/7.4」目前只在 cfg 侧可观测；因此不能写成「L2 命中延迟可配」的需求。
- §6 第 5 项：`MHINT.AMR2`（L2 侧自适应写分配）未实现，手册提及但 B-06 未列，属后续项。
- §6 第 6 项：预取效率无 PMU 计数（`ch_vld_o`/`pf_lines_o` 已留端口），缺少可量化判据。
- §6 第 10 项：预取借 p0 唯一请求槽，紧循环内净收益为 0——这是背压方案的直接后果，属已知设计取舍；「预取带来加速」不能作为需求判据。
- 与 `mas_backend.md` 共享验收面的三条不另立命名空间：L2 有效延迟引用 `AC-L2-03`（`REQ-BE-L2-02`）、`ram_clk` 二分频引用 `AC-L2-04`（`REQ-BE-L2-02`）、L2 预取条数与 4KB 停止引用 `AC-L2-09`；本节只保留模块端口级判据。
