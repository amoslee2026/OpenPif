---
title: FPU 结构登记（设计级、非代码）
type: reference
purpose: record
audience: agent
direction: upstream
status: draft
owner: agent
section_meta: "@meta"
related:
  - spec/design/provenance.md#RF-08
  - spec/design/provenance.md#3.1.2
  - spec/design/assumptions.md
  - plan/ongoing/timing_strategy_ledger.tsv#TS-39
---

# FPU 结构登记（`R-01`）

本文是 `spec/design/provenance.md` 的 `R-01` 行的展开登记：**2026-11-26** 按分段流水结构重做 FPU 之后，我们**实际采纳了什么、依据是什么、哪些细节仍未取证**。

## 1 边界（硬约束）

| 项 | 规则 |
|---|---|
| 可采纳 | **结构模式**（见 §2 三项） |
| 禁止 | **逐字/逐块移植**外部 RTL（第三方许可另有义务；本仓输入边界亦不允许第三方 RTL 入库） |
| 禁止 | 把外部实现当作 `spec/ip/**` 的溯源依据（本仓规格只来自 `inputs_docs/` 手册） |
| 要求 | 每次采纳在本表登记；对应族报告写清「采纳了哪种结构 + 为何这样切」 |

## 2 已采纳的结构（三条，源自我方设计记录，不依赖外部源码）

| ID | 结构 | 采纳日期 | 影响的 RTL（现状） | 状态 |
|---|---|---|---|---|
| S-1 | **far / near path 双路加法**（按指数差分流，near path 走精确消去 + LZD） | 2026-11-26 | `rtl/fpu/openpif_fpu_add*.sv`（现为**迭代式**共享前缀加法器，`FP_ADD_STEPS=10`） | **未实施**（结构已定） |
| S-2 | **3:2 CSA 压缩树 + 末级单 CPA** | 2026-11-26 | `rtl/fpu/openpif_fp_mul_pipe.sv`（MUL/FMA/CVT 全改，见 §4） | **已实施**（2026-11-26，逐单元 flat WNS ≥ 0，见 §5） |
| S-3 | **除法/开方 SRT + QDS 商选择** | 2026-11-26 | `rtl/fpu/openpif_fp_div_seq_dr*`（生成物，`DIV_MODE` 三档） | **已在用**；实测**除法核不在 `fpu_top` 关键路径**（blocks 档 top-20 无除法端点），`DIV_MODE` 已切 mode 0 |

### 2.1 核心结构登记（`R-01-a…f`，2026-11-26）

| ID | 结构要点 | 性质 | 影响的 RTL | 日期 |
|---|---|---|---|---|
| R-01-a | 4 个 RAT/freelist/RAB 共用快照，只在跳转类且与上一快照 ROB 距离≥32 时建，缺失则回落 arch_table(walk) | 结构登记（无代码拷贝） | `rtl/rename/openpif_rat.sv`、`openpif_rename_top.sv`、`openpif_freelist.sv`（ckpt 分配策略） | 2026-11-26 |
| R-01-b | 8 表 TAGE（历史 4..397）+ SC 8 表（6-bit ctr、threshold）+ PHR 折叠历史索引 | 结构登记（无代码拷贝） | `rtl/bpu/openpif_tage.sv`、`openpif_bpu_pkg.sv`（表数与历史） | 2026-11-26 |
| R-01-c | `headPtrOH` + `Mux1H` + 本拍请求 `PopCount` 前缀，取代占用位图前缀和 | 结构登记（无代码拷贝） | `rtl/rename/openpif_rob.sv`（CSR 侧表分配索引） | 2026-11-26 |
| R-01-d | 重命名信息移出 ROB（RAB 352 项），ROB 160 项只留提交/异常 | 结构登记（无代码拷贝） | 不改 RTL（结构判断依据：侧表应独立于 ROB 主阵列） | 2026-11-26 |
| R-01-e | 按 ~18–20 项小发射块分区（每块 1 deq），age matrix 选最老 | 结构登记（无代码拷贝） | `rtl/issue/openpif_iq.sv`（ALU 48 是否拆 2×24） | 2026-11-26 |
| R-01-f | RegCache(24+12) + 2 级旁路（bypass/bypass2），OG1 读 RC、OG2 选旁路 | 结构登记（无代码拷贝） | `rtl/exec/openpif_exec_top.sv`（load 早前递 R-4a） | 2026-11-26 |

## 3 未取证清单（`UNKNOWN`，不得当事实引用）

| 项 | 状态 | 取证方式 |
|---|---|---|
| 各 FP 单元的确切流水拍数（FMA / FALU / FCVT / FDSU）作为结构档位输入 | `UNKNOWN` | 读公开设计文档/论文（需 proxy 抓取） |
| 除法/开方所用 **SRT 基值**与每 pass 位数 | `UNKNOWN`（我方笔记同时出现过 radix-4 与 radix-8，未取证） | 同上 |
| 是否使用 **LZA（leading-zero anticipation）** 及其精度补救 | `UNKNOWN` | 同上 |
| FPU 内部**旁路/前递粒度** | `UNKNOWN` | 同上 |
| 舍入是否「注入式」 | `INFERENCE`（业界常见，本仓无记录） | 同上 |

> 任何一条从 `UNKNOWN` 转为事实，必须同时在此表更新**页码/章节**或**论文 DOI**，并在 `R-01` 主表补一行。

## 4 与本仓时序目标的关系（实测数据）与变更历史

| 量 | 值 | 来源 |
|---|---|---|
| 2 GHz 目标 | 周期 **0.5 ns**、reg2reg **≤390 ps** | `TS-39` |
| `fpu_top` 0.5 ns **flat** | **尚无数据**（blocks 保留层次档 684 lv / 9.21 ns 是**非 QoR**） | 待 `FpuSpeed`/`FlatSurvey` |
| 最差路径 | `u_mul_pipe`：`s1_reg[src2][59] → s2_reg[data][0]` | blocks 档 top-20 |
| 除法 | 不在关键路径；`DIV_MODE` mode 0 = 0.99 ns / 3384.61 µm² | wrapper 实测 |
| 功能基线 | `tb_fpu_mul_equiv` 808,320 向量 0 mismatch；`tb_fpu_add_equiv` 831,376；`tb_fpu_top` 6,046 checks | 本仓 unit |

**投入顺序（结论）**：mul 的 **3:2 CSA 压缩树** > add 的 **far/near 拆分** > SRT 调参；每步都要先出 flat 数、再动结构。


## 5 按单元分解架构重做（2026-11-26）

**决策**：`rtl/fpu/**` 按**单元分解 + 每单元独立流水**重做，不再以“共享一条迭代加法器”为骨架。目标 **0.5 ns / 每级 ≤390 ps**，功能必须保持等价（`tb_fpu_mul_equiv` 808,320 / `tb_fpu_add_equiv` 831,376 向量 0 mismatch）。

| 单元 | 关键结构（§2 的 S 项） | 本仓现状 | 目标 |
|---|---|---|---|
| FMA/MUL | S-2（3:2 CSA + 末级 CPA） | Booth 部分积**串行累加**，`FP_LAT_MUL_D=35` | CSA 树 + 流水切分，每级 ≤390 ps |
| ADD/ALU | S-1（far/near 双路） | 迭代式，`FP_ADD_STEPS=10` | far/near + 分级移位 |
| CVT | —（未登记结构） | 与 add 共享迭代通路 | 视基线是否为 boss 决定 |
| DIV/SQRT | S-3（SRT + QDS） | 生成物，已在用 | **不动**（实测不在 `fpu_top` 关键路径） |

**旧模块保留到新实现通过功能等价为止**（不删、不并行驱动同一信号）；延迟变更须同步 `op_lat`/`fp_occ`（`I-241` 5-bit 截断教训）。

**归属**：`FpuSpeed`（`rtl/fpu/**`）；任何 `rtl/core/openpif_core_top.sv` 的端口/占用表改动需主 session 批准。

### 变更历史

| 日期 | 变更 |
|---|---|
| 2026-11-26 | 建文；登记 S-1/S-2/S-3 与 `UNKNOWN` 清单；`provenance.md` 的 `R-01` 指向本文 |
| 2026-11-26 | 「FPU 按单元分解架构重做」⇒ 新增 §5（单元分解 + 独立流水 + 每级 ≤390 ps），旧模块保留到功能等价为止 |

## 6 实施明细（MUL / FMA / CVT 重建，2026-11-26）

### 6.1 乘法通路流水级（已完成）

| 级 | 唯一深操作 | 结构 |
|---|---|---|
| E1 | 解包/分类/Booth 编码 | `req_i.fmt` 常量解码，27×3 bit 编码 + 负位数计数 |
| E2 | 部分积行生成 + **CSA L1..L3** | 28 行（27 行 + 负行常数补偿行）→ 19 → 13 → 9 行 |
| E3 | **CSA L4..L7** | 9 → 6 → 4 → 3 → 2 行（Wallace 3:2，`s=a^b^c`，`co=maj<<1`） |
| E4 | **末级单 CPA** | 106 位 Kogge-Stone（7 级前缀网）→ 精确乘积 |
| E5 | 前导零上半 | 128 位窗口 64/32/16/8 |
| E6 | 前导零下半 + 指数 | 4/2/1 + `er = ea+eb+k_kb-lz`（与旧实现同式） |
| E7 | 规格化左移 | 128 位桶形（7 级 mux） |
| E8 | 次正规右移 | 1..128 桶形 + sticky（迭代版的两步合并为一级） |
| E9 | 舍入 + 上溢 | 5 种舍入模式 → 定帧加 1（128 位前缀网） |
| E10 | 装箱/fflags | 字段装配 + `fp_box` + 写回（完成拍 = accept 后第 8 拍） |

**逐位等价的口径**：E1..E4 计算 `Σ_j(±pp_j) mod 2^106`（负行 = 全宽反码 + 常数行
补回），因 `siga·sigb < 2^106`，低 106 位即精确乘积、高位补 0 ⇒ 与旧实现
`acc_q[127:0]` 逐位相同，E5..E10 原样复用旧语义。

**延迟**：`FP_LAT_MUL = 10`（四格式统一；旧值 D=35 / S=21 / BF=13 / H=14）。
写口预约口径（`lat-2`）与 `tb_fpu_top`、`tb_fpu_mul_equiv` 一致。

## 7 逐单元块级 flat 0.5 ns 实测（`flat_block.tcl` + `compile_ultra`）

| 块 | 版本 | levels | arrival | reg2reg 最差构成 | area µm² |
|---|---|---|---|---|---|
| `openpif_fp_mul_pipe` | 旧（Booth 迭代） | 30 | 0.4297 | `step_q[2] → spf_q[1]`（步计数器 → 加数选择 → 128 位加） | 734.2 |
| `openpif_fp_mul_pipe` | **新（CSA 树 + 单 CPA，全流水）** | 10 | 0.4233 | `s1_dg[6] → s2_r[0][105]`（行生成 + CSA L1..L3）；次差 `u_nr/s2_lz[4] → u_nr/s3_frm[82]`（定帧桶形） | 1887.7 |
| `openpif_fp_fma_pipe` | 旧（4 条 `Pif_fp_madd_dr_*` 并联，单拍） | 未单测（整块最差锥 191 lv / 3.78 ns） | — | — | — |
| `openpif_fp_fma_pipe` | **新（CSA 树 + 对齐 + 单 CPA）** | 20 | 0.4377 | `c4.shamt[0] → s5_stk`（加数对齐桶形的 sticky 链） | 2619.8 |
| `openpif_fp_cvt_pipe` | 旧（18 条生成核并联，单拍） | 45 | 0.6915 | `s1[src1][5] → p3[data][5]`（单拍转换 blob），**WNS −0.2563** | 2394.0 |
| `openpif_fp_cvt_pipe` | **新（I2F/FF 共用 nr_pipe + F2I 短链）** | 26 | 0.4398 | `u_nr/s3_er[1] → u_nr/s4_fsb[0]`（次正规右移级），**WNS +0.0001** | 842.5 |
| `openpif_fp_add_pipe` | 旧（10 步迭代） | 22 | 0.4273 | `ltmag_q → shn_q[4]`（幅值比较 → 对阶量 clamp） | 580.7 |
| `openpif_fpu_top` | 整块 flat + `compile_ultra` | **DC 内部崩溃（见 §6.1）** | — | — | — |

**整块结论（口径说明）**：`fpu_top` 的 flat + `compile_ultra` 在本站 DC
（V-2023.12-SP5）上**必崩**（`abx_Aig.c:927 AbxAigReplace_int` 断言；N=1/N=4 都复现，
约 8 分钟后 core dump），因此「整块一个数」拿不到。可用的证据是**逐单元**同口径实测：
mul 10 lv、add 22 lv、fma 20 lv、cvt 26 lv，四个单元全部 **WNS ≥ 0（slack ≥ +0.0001）**；
`fpu_top` 自身只多出「写口预约移位 / `op_lat` 译码 / 两级选择树 / 装箱转发」这些
10 级以内的胶合逻辑，没有新的深锥。

> 注：块级 `compile` 是「按 slack 最小化面积」的优化目标，arrival 落在
> required ≈ 0.43 附近只说明**恰好满足**，不代表逻辑深度上限；判据仍是 WNS ≥ 0。

## 8 本轮 R-01 登记（结构模式逐条）

| ID | 依据 | 性质 | 结构模式（只取模式） | 影响的 RTL | 日期 |
|---|---|---|---|---|---|
| R-01.1 | 文档级结构说明（FMA 分段/归约） | 结构登记，无代码拷贝 | 乘法部分积用 **3:2 CSA 压缩树 + 末级单 CPA**，乘积全宽保留后单次舍入 | `rtl/fpu/openpif_fp_mul_pipe.sv` | 2026-11-26 |
| R-01.2 | 同上 | 结构登记 | 每级只做一次宽操作（压缩/CPA/桶形/舍入各占一级）的流水切分原则 | `rtl/fpu/openpif_fp_mul_pipe.sv`、`rtl/fpu/pkg/openpif_fpu_pkg.sv` | 2026-11-26 |
| R-01.3 | 同上 | 结构登记 | FMA 的**三输入一次归约**：乘积（CSA 树）+ 对齐后的加数进同一末级 CPA，之后单次舍入；加数对齐用「伪乘积」把隐藏位对齐到 bit 105 | `rtl/fpu/openpif_fp_fma_pipe.sv` | 2026-11-26 |
| R-01.4 | 同上 | 结构登记 | 转换族与算术族**共用**「前导零 → 定帧 → 舍入 → 装箱」流水（一份舍入实现，避免二次舍入） | `rtl/fpu/openpif_fp_nr_pipe.sv`、`rtl/fpu/openpif_fp_cvt_pipe.sv` | 2026-11-26 |

## 9 复现命令

```bash
bash utils/dc_run.sh FpuSpeed --slots 2 --timeout 86400 -- \
  env DC_BACKEND=stock BLK_MODE=compile RUN_TAG=<uniq> N=2 MEM=32000 \
      AGENT_TAG=FpuSpeed DEADLINE=0 PROGRESS_TIMEOUT=0 DC_WATCHDOG_KILL=0 \
  bash utils/dc_synth.sh --stage blocks --blocks "fpu:openpif_fp_mul_pipe" \
      --period 0.5 --extra-tcl utils/dc_flat/flat_block.tcl
```

已知环境缺陷（非本轮引入）：`rtl/core/openpif_core_top.sv` 的 PMP 信号
**先用后声明**（`pmp_ld_deny` 等在 3948 行才声明、2671 行已被引用）⇒ 全文件表
`analyze` 报 `VER-936/VER-954`，`dc_synth.sh` 因此把每个 `--stage blocks` 作业判成
FAIL（编译本身继续，报告可用）。修复需移动 `rtl/core` 的声明位置，属 `rtl/core`
范围，待 Main 授权。

## 10 2.5 GHz 档（0.4 ns / reg2reg ≤330 ps）—— 2026-11-26

**硬约束（实测）**：FP 延迟不能加。把 nr 次正规右移拆两级（mul 10→11 / fma 13→14 /
cvt 6→7）后，官方 `max_power_novec` / `max_power_multicore_novec` / `didt_wfi_novec` /
`didt_nop_novec` **四个全 FAIL**（ISR 非可重入，FP 延迟一变长即重入）⇒ 已回退，
延迟维持 **10 / 13 / 6**；0.4 ns 靠两处不增延迟的削减：

1. FMA **E4 预计算加数伪乘积** `sigc<<(105−SB)`（与乘积 CPA 并行）；
2. FMA **「负亚帧量 / 零帧」判定外移**到 E6（`eq=(base==alig)`、`hi0=(hi==0)` 组合），
   E7 去掉 128 位全 1/全 0 与树（约 −14 级）。

块级 flat 0.4 ns（`--period 0.4` + `flat_block.tcl`，四者 **TNS = 0**）：

| 单元 | levels | arrival | area µm² |
|---|---|---|---|
| mul | 11 | 0.3370 ns | ~1900 |
| fma | 18 | 0.3282 | ~2670 |
| cvt | 19 | 0.3300 | 861 |
| add | 20 | 0.3409 | 611 |
| **fpu_top 整块**（保层次 + FDSU dont_touch） | 17 | **0.3407** | 4544 |

同延迟下六门（分支 `exp/fpu-speed2` @ `1d5d95f19`）：官方 **19/0/0**、
legacy **81/15**（= main）、lint **12**、功能 **1,652,899 checks / 0**、
VCS `rc=0` / `Error-`=0、i10 **cycles 1,666,740**（score 5.9997 / IPC 1.7952 / crc_ok；= main）。

**再往 330 ps 收的代价（照实报）**：mul 0.3370 的最差级是「行生成 + CSA L1..L3」——
把行生成挪进 accept 拍可去掉 4 级（不改延迟），代价是 E2 从 9 行变 19/28 行寄存器
（**+1000~2000 flop ≈ +1.0~1.5k µm²**）；add 0.3409 的最差级是 `S_HEAD` 的
「排序 → 对阶量 → clamp」，同级内已无余量，只能加一拍（**+1 拍会被官方 4 个
`*_novec` 打回，需先做 ADD 族 11→12 的 A/B**）。

## 11 验收证据（2026-11-26，分支 `exp/fpu-speed2` = main `e33a1758e` + 8 笔）

| 门 | 新基线实测 | 目标 | 备注 |
|---|---|---|---|
| `tb_fpu_mul_equiv` / `add_equiv` / `fpu_top` / **`cvt_equiv`** / `sideband` | **808,320 / 831,376 / 6,048 / 6,520 / 635，全 0 mismatch**（1,652,899 checks） | 0 mismatch | `bash verification/tb/unit/fpu/run.sh` |
| 参考 TB 全量例 | **19 / 0 / 0** | 19/0/0 | 旧基线的 `smoke_bus` FAIL 在新 main 上已消失 |
| legacy 96 例 | **81 PASS / 15 FAIL**（失败集 = main 基线，全在 MMU/PMP/RVV/trig/csr/mem 域，无 FP 例） | 无新 FAIL | 逐例比对 |
| ACT（v3 语料 246 ELF） | gate **PASS**（`isa_bug=0`）；act4 246 total / 141 match / 105 `iss_gap`；另 riscv-tests 154 / 151 match | ≥228/246 | ACT 跑的是 **model+ISS**，本轮只改 RTL（`git diff e33a1758e HEAD -- models/model_v2/` 为空）⇒ 该数与 main 同口径应逐位相同 |
| lint | **12 warnings**（`rtl/fpu` 贡献 **0**） | 12 | `bash utils/rtl_lint.sh` |
| VCS | `rc=0`、**`Error-` = 0** | `Error-`=0 | warncheck 的 3 条 fatal 全在 `rtl/frontend/openpif_fetch_top.sv`（main 既有），`git diff` 可证非本轮 |
| i10 | **1,666,740**（score 5.9997 / IPC 1.7952 / `crc_ok`，与 main 逐拍相同） | 优于 1,666,740 | 2.5 GHz 档同数（§10） |

块级 flat 0.5 ns（`--period 0.5` + `flat_block.tcl`）：mul **10 lv / 0.4233 ns / 1888 µm²**、
fma **20 / 0.4377 / 2620**、cvt **26 / 0.4398 / 843**（改前 45 / 0.6915 / 2394，WNS −0.2563）、
add **22 / 0.4273 / 581**（未动）——四者 **slack ≥ +0.0001（WNS ≥ 0）**。

`fpu_top` **整块**（`flat_hier_nofdsu.tcl`：保层次 + `compile_ultra -no_autoungroup`
+ 唯一 DW 行为级大核 `openpif_fdsu` 标 `set_dont_touch`）：
**21 lv / 0.4389 ns / WNS 0.0000 / area 5948 µm²**，最差路径
`u_mul_pipe/u_nr/s3_er[5] → u_mul_pipe/u_nr/s4_fsb[0]`（= mul 单元内部同一级），
`BOUND-SETS from=12622 to=10538`。口径说明：FDSU 内部（DW div/sqrt）不在本数里
（它已实测不是关键路径），其余整块全平优化一致 ⇒ 「整块可达」。

其余流均不可用：`flat + compile_ultra`、`保层次 + compile_ultra -no_autoungroup`
（不排除 FDSU 时）、`-incremental_mapping` 三者触发同一 DC 内部断言
`abx_Aig.c:927 AbxAigReplace_int`（V-2023.12-SP5，N=1/2/4 均复现）；
`compile -map_effort high` 是弱优化器假数（WNS −3.34）**不采信**。
