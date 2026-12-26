---
title: openpif_vu 向量单元接口契约与实现说明（RVV 1.0 整型主体）
type: composite
purpose: mas
status: consumed
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, vu, rvv, vector]
related_docs:
  - architecture.md
  - mas_backend.md
  - mas_frontend.md
  - assumptions.md
  - ../spec/isa.md
  - ../spec/memory_model.md
---

# openpif_vu 向量单元（RVV 1.0 整型主体）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

> **范围**：本文件是 `rtl/vector/openpif_vu.sv` 的**接口契约 + 时序 + as-built 覆盖**。
> **as-built 注意（2026-12-11）**：数据类整型向量指令的实际执行路径已迁到
> `openpif_vu_exec`（发射门/记分板/归约状态机/访存）+ `openpif_vec_top`（片序、tail/mask、
> 写回）+ `openpif_vec_alu`（逐元素语义，唯一出处 `openpif_vec_alu_pkg`）。§6 的覆盖
> 按这条路径维护；`openpif_vu.sv` 的旧 body 划分仅作历史需求追溯。
> 本波（Wave B / M4）只做 **RVV 1.0 整型主体**；向量浮点（VFPU）**占位报 illegal**，
> 下波接 `openpif_fpu` 的 D/S 通路（§8 表）。
> 与 `mas_backend.md` §4 的差异**逐条列出**（§9），不静默改写既有冻结项。
> **状态**：as-built（2026-11-13，Wave B）——本文即 RTL 现状描述，已由
> `verification/tb/unit/tb_openpif_vu.sv` 71 项断言与 lint 0/0 支撑（§10）。

## 0. 快速导航

| 我需要… | 看 |
|---|---|
| 端口表（每根信号的宽度/方向/复位值） | §2 |
| 与 `iq_vec` / IDU 的握手（2 拍打包） | §3.1 |
| 向量访存 8B 通道（beat / 拆分 / 异常） | §3.3 |
| 每类指令的拍数（周期表） | §5 |
| 哪些指令已实现 / 哪些是 UNKNOWN | §6、§8 |
| 与 `mas_backend.md` §4 的偏离 | §9 |

## 1. 模块与文件

| 文件 | 内容 |
|---|---|
| `rtl/vector/openpif_vu_defs_pkg.sv` | `vu_op_e`（10 bit 微操作码）、`vu_uop_t`（448 bit 发射 bundle）、`vu_vtype_t`（9 bit）、`vu_vcfg_t`（17 bit）、元素读写、`vu_alu1`、`vu_red_step`、`vu_round_u/s`、`vu_setvl_calc` |
| `rtl/vector/openpif_vu.sv` | `openpif_vu` 顶层（状态机 + VP0 运算流水 + 访存 beat 生成 + 除法迭代器） |
| `rtl/vector/openpif_vu_adapter.sv` | **core 侧接线**：`openpif_vu_adapter`（译码 + 2 拍打包 + 握手 + CSR 旁路）与 `openpif_vu_mem_arb`（`lsu/spl/vu` 三方 round-robin，A-142 参照实现） |
| `verification/tb/unit/tb_openpif_vu.sv` | 单元 TB（23 组，76 项断言，含负向自检） |
| `verification/tb/unit/run_vu_unit.sh` | 一键运行（Verilator 5.x） |
| `verification/tb/unit/tb_openpif_vu_adapter.sv` / `run_vu_adapter_unit.sh` | adapter + 三方仲裁单测（A1–A17，含译码/CSR/续算/非法/拍数） |

- **VLEN=128 固定**，VLENB=16；单个 128 bit 切片最多 16 个元素（SEW=8）。
- 目录：`architecture.md` §2 的目标目录写 `rtl/vu/`，本波按任务书落在 **`rtl/vector/`**。
  **已裁决（Main 2026-11-13）**：保留 `rtl/vector/`，与 `rtl/pic`、`rtl/dm`、`rtl/dtm` 的语义命名一致；
  `architecture.md` 的 `rtl/vu/` 由 main 统一改。`utils/gen_filelist.sh` 已把 `rtl/vector/*.sv` 纳入
  `designs/openpif/code/design/filelist/openpif_rtl.f`（`scripts/pd/pdflow check inputs` PASS）。
- VU **无本地 VR 寄存器堆**（VR 的物理寄存器在 IDU PRF，C-2）：操作数随 uop 下发，结果按 ptag 回送。
- VU **无访存流水**（`mas_backend.md` §4.1 `D-MAS-BE-16`）；本波按任务书额外提供 §3.3 的 8B 旁路口，供独立验证与后续集成选型。

## 2. 端口表

时钟域 `clk_core`，异步复位 `rst_n`（低有效）。所有输出在 `clk_core` 上升沿更新。

### 2.1 时钟/复位/冲刷

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `clk_core` | 入 | 1 | — | 核心时钟 |
| `rst_n` | 入 | 1 | — | 异步复位，低有效 |
| `flush_i` | 入 | 1 | — | 前端冲刷：丢弃在途 uop，**不写回**、不写 CSR |

### 2.2 发射口（`iq_vec` → p5/p6/p7 之一）

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `iq_vu_vld_i` | 入 | 1 | 0 | uop 有效；**连续 2 拍**（第 0 拍低 64 bit，第 1 拍高 64 bit） |
| `iq_vu_rdy_o` | 出 | 1 | 1 | `st_q ∈ {ST_IDLE, ST_B1}` 时恒 1（2 拍占口契约，frontend §5.1 ①） |
| `iq_vu_uop_i` | 入 | 448 | 0 | frontend §7.4 冻结 bundle（字段名/宽度逐字段相同，见 §3.1） |
| `iq_vu_grp_slice_i` | 入 | 3 | 0 | **组内片号**（0..LMUL−1）：本 pass 处理寄存器组的第几片；`LMUL=1`/分数 LMUL 恒 0。与 `iq_vu_uop_i` 同拍有效，2 拍打包期间保持（§3.5） |

### 2.3 CSR（vtype/vl/vstart/vxrm/vxsat）

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `csr_vtype_i` | 入 | 9 | 0 | `{vill, vma, vta, vsew[2:0], vlmul[2:0]}`（位序同规范 `vtype[8:0]`） |
| `csr_vl_i` | 入 | 8 | 0 | 当前 `vl` |
| `csr_vstart_i` | 入 | 8 | 0 | 起始元素号 |
| `csr_vxrm_i` | 入 | 2 | 0 | 定点舍入（RNU/RNE/RDN/ROD） |
| `csr_vxsat_i` | 入 | 1 | 0 | `vxsat.bit0` 的当前值（VU 做累积或） |
| `csr_vstart_zero_req_i` | 入 | 1 | 0 | =1 时运算类要求 `vstart==0`，否则 illegal（AC-VU-05） |
| `vu_csr_vtype_we_o` / `_wdata_o` | 出 | 1 / 9 | 0 | `vsetvl` 族写 `vtype`（含 `vill`） |
| `vu_csr_vl_we_o` / `_wdata_o` | 出 | 1 / 8 | 0 | `vsetvl` 族写 `vl` |
| `vu_csr_vstart_we_o` / `_wdata_o` | 出 | 1 / 8 | 0 | 每条矢量指令完成后写 0（清零 `vstart`） |
| `vu_csr_vxsat_o` | 出 | 1 | 0 | `csr_vxsat_i | 本指令发生定点溢出`（电平，CSR 侧做 sticky） |

### 2.4 写回

| 信号 | 方向 | 位宽 | 复位值 | 说明 |
|---|---|---|---|---|
| `vu_idu_wb_vld_o` | 出 | 1 | 0 | 写回有效，单拍 |
| `vu_idu_wb_ptag_o` | 出 | 8 | 0 | 目的 ptag（取自发 uop） |
| `vu_idu_wb_data_o` | 出 | 128 | 0 | 向量数据；`vsetvl` 时低 64 bit 为 `vl`、高 64 bit 为 0 |
| `vu_idu_wb_rob_o` | 出 | 7 | 0 | ROB 项号 |
| `vu_idu_wb_vstart_o` | 出 | 8 | 0 | 逐元素异常的元素号；正常完成恒 0 |
| `vu_idu_wb_exc_o` | 出 | 1 | 0 | 异常标记（本波仅 illegal-cause 2 与向量 load 逐元素 fault-cause 5） |
| `vu_idu_wb_cause_o` | 出 | 5 | 0 | 2 = illegal instruction；5 = load access fault |
| `vu_idu_wb_tval_o` | 出 | 64 | 0 | illegal → 指令编码；fault → 触发地址 |
| `vu_idu_wb_slice_o` | 出 | 3 | 0 | **写回目标片号**：常规 = 本 pass 片号；归约与比较类恒 0（架构目的只有组内寄存器 0，§3.5） |
| `vu_idu_wb_lane0_o` | 出 | 1 | 0 | =1 时只有元素 0（低 SEW bit）是架构结果，其余 lane 保持旧值（归约的 tail） |
| `vu_done_bcast_vld_o` / `_ptag_o` | 出 | 1 / 8 | 0 | 完成广播（`wb_vld && !exc`），仅唤醒记分牌 |

### 2.5 向量访存 8B 通道（见 §3.3 的 BLK-01 说明）

| 信号 | 方向 | 位宽 | 说明 |
|---|---|---|---|
| `vu_mem_req_vld_o` | 出 | 1 | 请求有效（`st_q==ST_MEMREQ`，保持到 `rdy`） |
| `vu_mem_req_rdy_i` | 入 | 1 | 对端可接收 |
| `vu_mem_req_we_o` | 出 | 1 | 1 = store |
| `vu_mem_req_addr_o` | 出 | 64 | beat 起始地址（**保证不跨 64B 行、不跨 4KB 页**） |
| `vu_mem_req_wdata_o` | 出 | 64 | store 数据，右对齐到 beat 起始 |
| `vu_mem_req_wmask_o` | 出 | 8 | 字节写使能（已按 `bytes` 与 `beat_off` 对齐） |
| `vu_mem_req_bytes_o` | 出 | 4 | 本 beat 字节数（1..8） |
| `vu_mem_req_elem_o` | 出 | 8 | 当前元素号（load fault 时作 `vstart`） |
| `vu_mem_req_split_o` | 出 | 1 | 本 beat 是某元素的**拆分片段**（跨行/跨页） |
| `vu_mem_rsp_vld_i` | 入 | 1 | load 数据有效（store 可接可不接，DUT 不等） |
| `vu_mem_rsp_data_i` | 入 | 64 | load 数据，低 `bytes` 字节即该 beat 的数据 |
| `vu_mem_rsp_err_i` | 入 | 1 | 该元素访问故障 → `cause=5`、`vstart=元素号`、`tval=地址`，丢弃已读数据 |

### 2.6 PMU

| 信号 | 方向 | 位宽 | 说明 |
|---|---|---|---|
| `pmu_vu_evt_o` | 出 | 32 | 成功完成的矢量指令计数（不含 `vsetvl` 族与异常指令） |

## 3. 接口契约

### 3.1 与 `iq_vec` / IDU 的 2 拍打包（BM-6）

- `uop_flags.is_vec=1` 的 uop 在所选端口（p5 `falu` / p6 `fma` / p7 `fdiv`）**连续占 2 拍**；
  `rdy` 在 `ST_IDLE` 与 `ST_B1` 两个状态**全程为 1**（IDU 据此做 2 拍仲裁，frontend §5.1 ①）。
- 两拍字段同位：第 0 拍 = 低 64 bit（`src1/2/3`）与 `v0[63:0]`（`imm`），第 1 拍 = 高 64 bit 与 `v0[127:64]`。
  两拍的 `pc`/`tag`/`rob_idx` 相同；VU 用 `ST_IDLE/ST_B1` 状态本身归并两拍，不需要额外 beat 位。
- 操作数映射：`src1` = `vs1`（`.vx`/`.vi` 时为标量，取低 64 bit；**`.vf` 时为
  FPR 读值**，由 core 按 `VFORM_VF` 送 FPR 堆，见 VF-F08b）；`src2` = `vs2`；
  `src3` = `vd` 旧值（`vmacc/vmadd/vslide*/vmerge` 的第三源；`vse` 的存储数据；
  **比较类 = 目标掩码寄存器的旧值**，逐 pass 累积）；
  `imm` 两拍 = `v0`（**整个掩码寄存器**，RVV 1.0 §4.6：掩码只占一个寄存器，与 SEW/LMUL 无关）。
- `.vv/.vx/.vi` **不占操作码位**：VU 从 `uop_insn[14:12]` 自行解出（与 ratified 编码一致）；
  `uop_op` 只标识指令族。`vsetvl` 族的 `vtype` 立即数取 `uop_insn[30:20]`、AVL 取 `uop_insn[19:15]`
  （`rs1=x0` → AVL = 全 1）。
- `uop_vcfg.vl` 是 IDU 抓取的快照；**非 0 时优先**，为 0 时退回 `csr_vl_i`（二者在体系结构上是同一个 `vl`）。

### 3.2 写回

- 单拍 `wb_vld`；128 bit 数据覆盖**整个 VR 切片**（含 tail/mask 填充后的值），前缀填充分在 §4。
  落的片子由 `vu_idu_wb_slice_o` 指定（常规 = 本 pass 片号）；`vu_idu_wb_lane0_o=1`
  时上游只把**元素 0**（低 SEW bit）并入目的寄存器（归约，§3.5）。
- 运算类完成后必然伴随 `vu_csr_vstart_we`（写 0），实现 RVV「每条矢量指令后 `vstart` 清零」。
- 异常：`wb_exc=1` 时不写 VR（`data=0`），`vstart` 上报逐元素故障的元素号。

### 3.3 向量访存接口（**偏离** BLK-01 冻结项）

`mas_backend.md` §4.6 的 `BLK-01`/`D-MAS-BE-16` 规定：矢量 load/store 的 uop 由 IDU 直接送 p8/p9，
**VU 与 LSU 之间没有任何信号**，地址序列与跨行拆分在 LSU 内完成。

本波按任务书把 `vle/vse`（单位步长 8/16/32/64）做成可独立验证的 RTL，因此 `openpif_vu` 暴露 §2.5 的
8B 通道。

**已裁决（Main 2026-11-13）**：**保留 8B 旁路、不按 BLK-01 退役**。集成接法为
「**LSU 端口仲裁**」：`vu_mem_req_*` 与 `lsu`、`spl`（非对齐拆分）三方在 LSU 入口一起仲裁，
`vu_mem_*` 作为与 AMO/拆分引擎同级的一条访存流对待。理由：没有向量访存就没有完整的 RVV。

- 若将来**仍要**退役 `VLE/VSE`（例如改回 BLK-01 语义），MUST 同时把 `VOP_VLE`/`VOP_VSE` 判为非法
  （`dec_illegal` 命中），否则 `vu_mem_req_rdy_i` 恒 0 会让 VU 永久停在 `ST_MEMREQ`（停等死锁）。
- 本波**不改 `rtl/core/**`**：例化与三方仲裁由 core owner 在下一波接入（§11）。

> 登记 `assumptions.md#A-142`（状态：已裁决 2026-11-13）。

### 3.4 beat 拆分规则（跨行/跨页）

对元素 `e`：`addr = base + e*SEW/8`。每个 beat：

```text
bytes = min(SEW/8 − beat_off, 8, 64 − addr[5:0], 4096 − addr[11:0])
```

即**任何 beat 都不跨 64B cache 行、也不跨 4KB 页**；一个元素最多 3 个 beat（SEW=64 且
起始偏移 60 时同时切行与页）。`split` 标志用于区分「元素被拆分」与「元素自然一个 beat」。
- store：`wdata` 右对齐到 beat 起始，`wmask[bytes-1:0] << beat_off`；
- load：`rsp_data` 的低 `bytes` 字节按 `beat_off` 拼进元素，元素拼满后写入 `vd`。

### 3.5 跨寄存器组（`LMUL>1`）逐片 pass 契约（VF-F02，as-built 2026-11-15）

VU 的端口一次只承载**一个 128 bit 寄存器片**（BM-6 的 2 拍 bundle、写回 128 bit）。
因此 `LMUL=1/2/4/8` 的跨组执行由**上游按片迭代**实现：上游把一条向量指令拆成
`N = vu_grp_nslices(vlmul)` 个 pass（整数 LMUL → 1/2/4/8；分数 LMUL 与保留编码 → 1），
逐个 pass 走既有 128 bit 通路。VU 侧只按片号收敛「组内元素窗口」，**不**持有整组状态。

#### 3.5.1 新增信号（接口面变更，core↔VU）

| 信号 | 方向 | 位宽 | 语义 |
|---|---|---|---|
| `vu_req_grp_slice_i`（adapter 请求口） | 入 | 3 | 本 pass 的组内片号；与 `vu_req_*` 同拍、接收后锁存 |
| `iq_vu_grp_slice_i`（VU 口） | 入 | 3 | 同上；与 `iq_vu_uop_i` 同拍，2 拍期间保持 |
| `vu_wb_slice_o`（adapter 写回口）/ `vu_idu_wb_slice_o`（VU 口） | 出 | 3 | 写回目标片号（常规 = 本 pass；归约/比较类 = 0） |
| `vu_wb_lane0_o`（adapter 写回口）/ `vu_idu_wb_lane0_o`（VU 口） | 出 | 1 | =1：只把元素 0（低 SEW bit）并入目的寄存器（归约） |

`vu_req_grp_slice_i` 与 `iq_vu_grp_slice_i` 的命名对称：前者是 core→adapter 的请求
字段，后者是 adapter→VU 的转发（adapter 在接收拍锁存，随后 2 拍打包期间不变）。

#### 3.5.2 时序与背压（「一 pass 多拍」而不是「一拍一片」）

- 一个 pass = 一次完整的 VU 指令拍数（2 拍打包 + 4 拍前缀 + `elems` 拍，见 §5），
  `elems = min(vl − 片首, VLEN/SEW)`。
- 背压关系不变：`vu_req_rdy_o`（= `A_IDLE`）只在 adapter 空闲时为 1；一个 pass 的写回
  那一拍之后 adapter 才回到 `A_IDLE`，**下一个 pass 才能握手**。VU 侧
  `iq_vu_rdy_o` 仍在 `ST_IDLE/ST_B1` 双拍顶住（BM-6 不因多 pass 改变）。
- 总拍数 ≈ `N × (4 + elems_pass)`；`flush_i` 中途冲刷 ⇒ 当前 pass 放弃、后续 pass 不再发出
  （上游在冲刷拍清 pass 计数，本文档的上游契约见 §11）。

#### 3.5.3 片号取值

| vtype.vlmul | `N` | 片号序列 |
|---|---|---|
| `000`(m1) | 1 | 0 |
| `001/010/011`(m2/m4/m8) | 2/4/8 | 0,1,2,… |
| `101/110/111`(mf8/mf4/mf2) | 1 | **0**（分数 LMUL 只有一片，VLMAX < VLEN/SEW） |
| `100`（保留） | 1 | 0（VU 以 illegal 结束，不重复循环） |

上游对每组寄存器取 `(基址号 + 片号) mod 32`（RVV §4.3 的组回卷）。访存的基址按片抬升
`片号 × VLEN/8` 字节（`vu_slice_byte_off()`，单位步长组内布局），VU 的故障 `tval`
因此是真实地址、`vu_idu_wb_vstart_o` 是**组内全局**元素号（片首 + 片内号）。

#### 3.5.4 归约（`vred*`）的写回纪律

归约是严格的顺序折叠（RVV §12.1：初值 = `vs1[0]`，即组内元素 0），MUST 跨片累积：

1. `片号 = 0` 的 pass 用 `vs1[0]` 作初值；`片号 > 0` 的 pass **保留**上一 pass 的累加器；
2. 每个 pass 的写回都报 `slice = 0` + `lane0 = 1`，数据低 SEW bit = 当前累加值；
3. 上游每 pass 把该值并入**组内寄存器 0** 的元素 0（其余 lane/slices 保持旧值），
   最后一个 pass 落库的即为架构结果；`vl = 0` 时上游不写（寄存器原样）。
4. 空窗口的 pass（`vl` 已在本片耗尽）把累加器透到元素 0，保证「最后一片的写回 =
   架构结果」，上游无需自己判定哪片非空。

比较类（`vmseq` 等）同样恒报 `slice = 0`，但 `lane0 = 0`（整个掩码寄存器有效）。

## 4. tail / mask 策略

| 条件 | `vta`/`vma` = 0（undisturbed） | = 1（agnostic） |
|---|---|---|
| `e ≥ vl`（tail） | 保留旧 `vd` 元素 | 该元素填全 1 |
| `vm=0` 且 `v0[e]=0` | 保留旧 `vd` 元素 | 该元素填全 1 |
| `e < vstart` | **恒保留旧 `vd`**（不论 vta/vma，续算语义） | 同左 |
| 掩码类指令（`vmseq` 等，`vd` 是位图） | 上述规则的**位粒度**版本 | 同左 |

- 旧 `vd` 来自 `uop.src3`（BM-6 第三源），因此 undisturbed 无需 VU 本地存储。
- 归约类：`vd[0]` 写结果，`vd[1..]` 按 tail 策略；`vstart` 以下元素保持旧值。
- **掩码是单个寄存器，不是寄存器组**（RVV 1.0 §4.6 "Mask Register Layout"：
  「A vector mask occupies only one vector register regardless of SEW and LMUL.
  The mask bit for element _i_ is located in bit _i_ of the mask register」）：
  - 掩码**源**：组内元素号 `i = 片首 + lane` 就是 `v0` 的 bit 号（`mask_bit_idx`），
    因此 `LMUL>1` 时每个 pass 收到的是**同一个** `v0`；
  - 掩码**目的**（比较类）：结果 bit 也按扁平元素号写入，VD 恒为**同一个**寄存器，
    `LMUL>1` 的多个 pass 用 `src3`（旧掩码值）把 bit 累加进去，写回
    `vu_idu_wb_slice_o=0`。tail（`i ≥ vl`）与掩码关闭位的取值按 agnostic 语义，
    本实现取 undisturbed（规范允许）。

## 5. 周期表（as-built，`verification/tb/unit/tb_openpif_vu.sv` T21 断言）

固定前缀 **4 拍** = 2（两拍占口）+ 1（`ST_DEC` 译码/初始化）+ 1（`ST_WB` 写回）。
`elems = min(vl − 片首, VLEN/SEW)`（单切片最多 16 元素；`LMUL>1` 时一条指令 =
`N` 个 pass，每 pass 走一遍本表，见 §3.5）。

**覆盖映射**：T1/T2 → `vsetvl` 族与 `vill`；T3/T4 → tail agnostic/undisturbed；T5/T6 → 算术/逻辑/移位；
T7 → 乘除（含除零、`INT_MIN/-1`）；T8 → 乘加；T9 → 比较与进位链；T10 → min/max/饱和（`vxsat`）；
T11 → 搬移/合并；T12 → 元素掩码 + mask agnostic；T13 → 归约；T14 → 滑移/置换；T15/T16 → `vstart`；
T17–T20 → 向量访存（跨行/跨页/写回/逐元素 fault）；T21 → 拍数；T22 → 负向自检；T23 → `flush_i` 与 PMU。

| 类别 | 拍数 | 实测（TB） |
|---|---|---|
| `vsetvli/vsetivli/vsetvl` | 4 | 4（vl=4/AVL=4） |
| 元素运算（add/sub/logic/shift/mul/cmp/min-max/sat/merge/slide/gather/red） | `4 + elems` | 8（SEW=8, vl=4） |
| `vdiv/vdivu/vrem/vremu` | `4 + elems × (SEW+1)` | 24（SEW=8, vl=2） |
| `vle` | `4 + Σ_e (1 + 3×beats(e))` | 12（SEW=32, vl=2，各 1 beat） |
| `vse` | `4 + Σ_e (1 + 2×beats(e))` | 10（SEW=32, vl=2，各 1 beat） |
| `vle` 跨 64B 行（0x103E，SEW=32，vl=4） | 4 + (1+3×2) + 3×(1+3×1) = 23 | 5 beats / 1 split（T17 断言 beat/split 计数） |

- 1 元素/拍；`vdiv` 的每元素 = 1（装填）+ SEW（迭代）+ 0（在同一拍判完收尾，见 `ST_DIV`）＝ SEW+1。
- 除法器为恢复余数法（1 商位/拍）：**VU 内部**仍是 radix-2（标量 `openpif_exu_div` 已于 G-12 换基 16 / 每拍 4 商位，见 `A-139`、`mas_exu.md` §2；VU 未跟随，因为逐元素除的拍数已由元素数主导）。
- 已知性能取舍：`MDIV`/`VDIV` 峰值吞吐 ≈ 1/(SEW+1) 元素/拍，记入 `mas_backend.md` 的性能缺口清单（本波不优化）。

## 6. as-built 覆盖（整型主体）

| 族 | 已实现（RTL + 单测） |
|---|---|
| 配置 | `vsetvli` / `vsetivli` / `vsetvl`；`vl` 三条规则（`avl≤VLMAX`、`avl≥2·VLMAX`、`ceil(avl/2)`）；`vill` |
| 单位步长访存 | `vle8/16/32/64.v`、`vse8/16/32/64.v`（跨行/跨页拆分、逐元素 fault） |
| 算术/逻辑 | `vadd` `vsub` `vrsub` `vand` `vor` `vxor` `vsll` `vsrl` `vsra`（`.vv/.vx/.vi`） |
| 乘除 | `vmul` `vmulh` `vmulhu` `vmulhsu`（`.vv/.vx`，FV-09 落地）；`vdiv` `vdivu` `vrem` `vremu` **未实现（仍报 illegal）** |
| 乘加 | `vmacc` `vnmsac` `vmadd` `vnmsub`（第三源 = 旧 `vd`） |
| 比较 | `vmseq` `vmsne` `vmslt(u)` `vmsle(u)` `vmsgt(u)`（结果写 `vd` 位图） |
| 进位链 | `vadc`（`.vvm/.vxm/.vim`）`vsbc`（`.vvm/.vxm`）`vmadc`（`.vv/.vvm/.vx/.vxm/.vi/.vim`）`vmsbc`（`.vv/.vvm/.vx/.vxm`）：进位入 = `v0`（`vm=1` 时为 0）；`vmadc/vmsbc` 的进位/借位出写 **`vd` 的掩码位**且 `vm=0` 时**不做元素掩码**；进/借位在 SEW 边界判定 |
| min/max | `vmin(u)` `vmax(u)` |
| 定点 | `vsaddu` `vssubu`（饱和 + `vxsat` 脉冲）、`vaadd(u)` `vsmul`（`vxrm` 4 种舍入 + 饱和）。as-built（2026-12-11）：`core_top` 已把 `vec_ctrl.o_vxrm` 接到 `vu_exec.i_vxrm`，并把 `vu_exec.o_vxsat` 在合法完成拍折入 `vxsat` sticky；单元与核级 TB 覆盖 4 种舍入/饱和 |
| 搬移/合并 | `vmv.v.v/.x/.i`、`vmerge.vvm`、`vid.v`（`vd[k] = 组内扁平元素号 k`，按 SEW 截断） |
| 归约 | `vredsum` `vredand` `vredor` `vredxor` `vredmin(u)` `vredmax(u)`（8 个子码全通；初值 = `vs1[0]`，掩码关闭元素不参与，结果只写 `vd[0]`；算子选择 = 指令 `funct6[2:0]`，编码位 `imm[51:49]`） |
| 置换 | `vslideup` `vslidedown` `vslide1up` `vslide1down` `vrgather.vv/.vx` |

## 7. 每类指令的语义要点（易错处）

| 项 | 口径 |
|---|---|
| 移位量 | 取 `vs1`/标量的低 `log2(SEW)` 位（`bm & (SEW-1)`） |
| 乘法高位 | `vmulh` 有符号×有符号、`vmulhu` 无符号、`vmulhsu` 有符号×无符号（rs1 有符号） |
| 除法边界 | 除零：商 = 全 1、余数 = 被除数；`INT_MIN / -1` 自然得 `INT_MIN`、余 0 |
| `vadc/vsbc` 进位 | 在 **SEW 边界**判定（不是 64 bit 边界）：`a+b+cin > SEWmax`、`a < b+cin` |
| `vmadc/vmsbc` | 同上，结果写掩码位；`vm=0` 时 `v0` 提供进位入，此时**不做元素掩码** |
| `vmerge` | 元素全部参与（掩码为 0 取 `vs2`），不受 `vma` 影响 |
| `vslideup` | `e < offset` 的元素保持旧 `vd`（与 `vta` 无关） |
| `vslidedown` | `e + offset ≥ vl` 的元素恒 0 |
| `vslide1down` | 末元素（`e = vl-1`）移入标量 |
| `vrgather` | 索引 `≥ VLMAX` → 0 |
| 归约 | 初值 = `vs1[0]`；掩码关闭的元素不参与；结果写 `vd[0]` |

## 8. UNKNOWN / 未实现（含依赖项）

| 项 | 状态 | 依赖 |
|---|---|---|
| 向量浮点（`vfadd/vfsub/vfmul/vfdiv/vfsqrt/vfmacc/vfcvt`、FP 比较/分类） | **UNKNOWN（占位报 illegal, cause 2）** | `openpif_fpu` 的 D/S 通路复用（下波）；`VOP_VF_ILLEGAL` |
| `BF16/FP16` 定宽向量浮点 | UNKNOWN | 同上 + 手册 §8.2 的 BF16/FP16 声明（`UNV-BE-05`） |
| 加宽/窄化（`vwadd(u)` `vwredsum` `vnclip` `vnsrl` `vzext` `vsext`） | UNKNOWN | ELEN=64 的 2×SEW 中间结果需第二遍写回通路 |
| 除法/取余 `vdiv` `vdivu` `vrem` `vremu` | **未实现（illegal）** | 串行除法器（每元素 SEW+1 拍）未接入 `vec_top`；保持译码非法而不是给出错值 |
| `vsadd` `vssub` `vasub(u)` | **未实现（illegal）** | FV-09 只落地 `vsaddu/vssubu` 与 `vaadd(u)/vsmul`；有符号饱和加减留待下波（编码保持 reserved） |
| `vxrm/vxsat` 的 CSR 可见性 | **已接线（2026-12-11）** | `core_top` 把 `vec_ctrl.o_vxrm` 接到 `vu_exec.i_vxrm`；`vu_exec.o_vxsat` 在合法完成拍折入 `vec_ctrl` 的 `vxsat` sticky（`vu_wb_valid && !exc && !flush`） |
| `vcompress` | UNKNOWN | 需要写指针归约（串行索引），下波 |
| `vcpop.m` / `vfirst.m` / `viota.m` | UNKNOWN | 标量写回（`rd`=GPR）与掩码前缀和；与 `vsetvl` 共用标量写回通路，下波 |
| `vmsbf/vmsif/vmsof`、`viota` 派生掩码 | UNKNOWN | 掩码前缀扫描 |
| segment（`vlse/vsse/vluxei/vsuxei/vlseg/vsseg`） | **不在 VU**（BLK-01） | LSU §2.7 |
| `vsetvl` 之外的 CSR 视图（`vcsr` 的 RMW 语义） | 由 `openpif_csr` 实现 | CSR owner |
| `mstatus.VS` 的 dirty 置位 | UNKNOWN（由 CSR/IDU 侧处理） | `csr.md` |
| LMUL>1 的**跨寄存器组**单 uop 执行 | UNKNOWN（本波：上游按 ⌈LMUL⌉ 切片，每片 ≤16 元素） | IDU 序列器 / `A-143` |
| 向量浮点 `fflags` 更新 | UNKNOWN（RVV 1.0 不更新 `fflags`，`UNV-BE-06`） | — |

## 9. 与 `mas_backend.md` §4 的差异登记

| # | `mas_backend.md` 原文 | 本实现 | 理由/登记 |
|---|---|---|---|
| 1 | §4.6 `csr_vtype` 端口 17 bit | **9 bit**（`{vill,vma,vta,vsew,vlmul}`） | 同节给出的组成式是 9 bit；17 bit 与 `uop_vcfg` 混淆。记 `A-140` |
| 2 | §4.6 无 VU↔LSU 信号（BLK-01） | 增加 §2.5 的 8B 旁路 | 任务书要求本波实现 `vle/vse`；**已裁决保留**（Main 2026-11-13，`A-142`） |
| 3 | §4.4 运算流水「单周期开始元素、按 lane 展开」 | **1 元素/拍**（非全 lane 并行） | 面积/时序先保守；`vl` 展开周期见 §5 |
| 4 | §4.2「VU 无异常出口（`vu_idu_wb_exc` 恒 0）」 | illegal(cause 2) 与 load fault(cause 5) 走 `wb_exc` | AC-VU-01/05 要求 `mcause=2`；记 `A-141` |
| 5 | §4.2 `vstart≠0` 对运算类「非法」 | 由 `csr_vstart_zero_req_i` 控制：=1 时非法，=0 时按续算执行 | 硬件同时支持续算（中断恢复路径）与 AC-VU-05，记 `A-141` |
| 6 | §4.5 `vrgather` 用「桶形移位 + 整寄存器读」 | 用元素粒度 mux（`VLEN/SEW` 选 1），未做 128 bit 桶形移位 | 16 元素的 mux 已满足 1 元素/拍；后续可替换 |
| 7 | （原实现偏差，本波修正）`vlmul` 用 RVV 0.9 的 log2 偏置编码（`011=m1`、`111=保留`） | **改为 ratified 1.0 编码**：`000=m1、001=m2、010=m4、011=m8、100=保留、101=m1/8、110=m1/4、111=m1/2` | 原编码让 `e32,m1`（vlmul=000）被当成 1/8 → VLMAX 差 8 倍，与 ISS/工具链不符；`LMUL=1` 在旧编码下是 011、新编码下是 000，故只跑 `m1` 的单测在原编码下也能通过（掩盖了问题） |
| 8 | （原实现偏差，本波修正）`vsetvl` 的 vtype 取 `insn[30:20]`（即 rs2 **字段**） | 取 `rs2` 的**值**（`src2` 低 64 bit）；`vsetivli` 取 `insn[29:20]`（10 bit zimm） | RVV §6.4；回归判据见 `tb_openpif_vu_adapter` A3 |
| 9 | （原实现偏差，本波修正）`.vi` 立即数一律符号扩展 5 bit | `vslideup/vslidedown/vrgather` 改为 **uimm5 零扩展**，其余仍符号扩展 | RVV §12.5 |
| 10 | `vtype` 内部 9 bit（`bit8=vill`） | 架构读值按 RVV 把 vill 放 **bit63**、`bit10:8` 读 0；`vill=1` 时其余位清零（与 ISS `VType.Encode()` 逐位一致） | core/CSR 侧映射见 `plan/wiring_req/vu.md` §2.1 |
| 11 | `vle/vse` 是否接受 `vstart≠0` | **接受**（load-fault 续算与手册 §8.3 的 vstore 续算）；运算类要求 `vstart==0`，否则 illegal | 由 adapter 按译码结果驱动 `csr_vstart_zero_req_i` |

## 10. 验收证据

| 项 | 命令 | 结果 |
|---|---|---|
| lint（本目录） | `bash utils/rtl_lint.sh --path rtl/vector` | 0 warning / 0 error |
| lint（整树，含本模块） | `bash utils/rtl_lint.sh --path rtl` | 0 warning / 0 error |
| 单测 | `bash verification/tb/unit/run_vu_unit.sh` | `RESULT PASS (157 checks)`（T1–T30：含 T27 跨片 e8/m8·e32/m2·e64/m2、T28 跨片归约、T29 置换类 LMUL>1 判非法、T30 `VF_SCALAR_EN` 门控） |
| adapter 单测 | `bash verification/tb/unit/run_vu_adapter_unit.sh` | `RESULT PASS (62 checks)`（A1–A18：译码/CSR/续算/非法/拍数/三方仲裁/片号透传与 `.vf` 标量） |
| 核级用例（m1） | `bash utils/regress.sh --sim vcs --case m5_rvv` | `RESULT m5_rvv PASS 3155` + `signature: MATCH`（golden = ISS） |
| 核级用例（LMUL>1，临时取证） | `utils/regress.sh --sim vcs --case tmp_w9_lmul` | `PASS 9469` + `MATCH`：e32/m2 vle→vadd→vse、e32/m2 掩码（扁平 mask）、e64/m2、e8/m8（128 元素跨 8 片）、e32/m2 跨片归约；golden = ISS |

## 11. core 接线（as-built，2026-11-13）

`rtl/core/**` 由 core owner 改动；本单元只提供 `openpif_vu_adapter` 与
`plan/wiring_req/vu.md` 的接线契约。落地形态：

1. **译码**：`openpif_vu_defs_pkg::vu_decode_insn(insn)` 是唯一真源（138 条编码、
   63 个操作码，逐条由 `models/iss/internal/isa/tables_gen.go` 的 Match/Mask 生成）。
   调用方只判 `is_vec`：向量编码空间发给 adapter（不合法也发，由 VU 报 cause 2），
   其余走标量通路（`flh/flw/fld` 不属向量空间）。
2. **发射**：与 FPU 同款「EX 级阻塞」——`vu_req_vld & vu_req_rdy` 接收后 EX 原地
   保持，直到 `vu_wb_vld`。adapter 内部把一次请求展开成 VU 需要的 2 拍 bundle，
   core 侧没有「两拍占口」状态机。
3. **写回**：`vu_wb_*` 单拍、带 `ptag`；`vu_wb_is_setvl` 区分「写标量 rd(=vl)」与
   「写 VR 切片」。
4. **CSR**：`vtype/vl/vstart/vxrm/vxsat` 由 `openpif_csr` 持有，adapter 只做
   `o_*_we/_wdata` 旁路与 `o_vxsat` 电平；`vtype` 的 64 bit 读值映射（vill→bit63）
   见 `wiring_req/vu.md §2.1`。`mstatus.VS` 在向量指令退休拍置 Dirty。
5. **向量访存（as-built）**：`vu_mem_*` 8 B 通道经 core 的 **beat 引擎**进入
   **LSU 入口**（A-142 的「标量优先、VU 次之」单发射实现）：`bytes∈{1,2,4,8}`
   直接交 LSU（非对齐由 LSU 的 `i_split` 子引擎完成），其它长度按「最大对齐
   2 的幂」拆段；VU 的 store 不等响应，故 `vec_mem_busy_q` 把 EX 顶到写完为止
   （退休 ⇒ 副作用可见），store 访问故障由 core 在 EX 级提交 cause 7。
   `openpif_vu_mem_arb` 在单发射下**未例化**（三路不会同拍竞争，见 A-142「标量优先、VU 次之」的仲裁口径）；
   多发射分支合并时再启用。
6. **验收**：`m5_rvv`（vsetvl 族 / vle / vse / vadd.vv / vadd.vx / vmv / vredsum /
   `vstart≠0` 续算 / 非法 vtype → cause 2 / `misa.V` 自检）双口径 PASS+MATCH；
   单测 `run_vu_unit.sh` 与 `run_vu_adapter_unit.sh` 不退化。
7. **跨寄存器组（VF-F02，2026-11-15 落地）**：core 的 EX 在接收拍从 `vtype.vlmul`
   锁存片数 `N`（`vu_grp_nslices`），按 §3.5 逐片 pass：
   - 操作数取 `(基址号 + pass) mod 32`；掩码 `v0` 与比较类目的 `vd` 是**单个**寄存器
     （每 pass 同一个索引），`src3` 取目标寄存器旧值以累积掩码 bit；
   - 写回按 `vu_wb_slice_o` 落片、`vu_wb_lane0_o` 做元素 0 并集；
   - 访存基址由 adapter 按片抬升 `片号 × VLEN/8`；
   - **`.vf` 的标量源**：译码用 `vu_form()==VFORM_VF` 判 `.vf`，`d_fp_rs1_fpr=1`
     ⇒ `src1` 取 FPR 读值（`.vx` 仍走 GPR），adapter 例化点 `VF_SCALAR_EN=1`。
     参数为 0 时 VU **显式**把 `.vf` 判 illegal（绝不静默把 GPR 位型当浮点算）。
   - 置换类（`vslide*`/`vrgather`）的元素可取自**邻片**，单片端口无法正确执行 ⇒
     `LMUL>1` 时 `dec_illegal` 判 illegal（`vu_op_is_grp_perm`）；`LMUL=1` 不受影响。

## 12. 需求表（REQ）

编号空间：`REQ-VEC-VU-<NN>`（本文件主体 `openpif_vu` / `openpif_vu_adapter`）。
AC 编号用 `AC-VEC-*`，**刻意避开 `mas_backend.md` 已占用的 `AC-VU-*` / `AC-FP-*`**。
`mas_backend.md` §11.1 的 `REQ-BE-VU-01..03` 是 block 级能力（SEW/LMUL、流水与访存归属、
精确异常与 `vstart`）；本节只收敛**单元级可判据**（2 拍占口、逐元素拍数、beat 拆分公式、
tail/mask 位粒度规则），不重复 block 级描述。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-VEC-VU-01` | 2 拍占口下发：`iq_vu_vld_i` 连续 2 拍有效，`iq_vu_rdy_o` 在 `ST_IDLE`/`ST_B1` 两态恒 1；两拍 `pc/tag/rob_idx` 相同，第 0 拍承载低 64 bit、第 1 拍承载高 64 bit，不设 beat 位 | VU | `AC-VEC-01` |
| `REQ-VEC-VU-02` | 操作数映射固定：`src1`=vs1（`.vx/.vi` 取低 64 bit 标量）、`src2`=vs2、`src3`=旧 `vd`（`vmacc/vmadd/vslide*/vmerge` 第三源、`vse` 存储数据）、`imm` 两拍 = `v0[63:0]`/`v0[127:64]` 掩码 | VU | `AC-VEC-02` |
| `REQ-VEC-VU-03` | `.vv/.vx/.vi` 由 `uop_insn[14:12]` 自行解出、不占 `uop_op` 位；`vsetvl` 族 `vtype` 取 `insn[30:20]`（`vsetivli` 取 `insn[29:20]` 的 10 bit zimm）、AVL 取 `rs1` **值**（`rs1=x0` → AVL = 全 1） | VU | `AC-VEC-03` |
| `REQ-VEC-VU-04` | `vsetvl` 族三条 `vl` 规则与 `vill`：`avl ≤ VLMAX` → `vl=avl`；`avl ≥ 2·VLMAX` → `vl=VLMAX`；否则 `vl=ceil(avl/2)`；非法 `vtype` → `vill=1` 且 `vl=0` | VU | `AC-VEC-04` |
| `REQ-VEC-VU-05` | 拍数可预测：固定前缀 4 拍（2 占口 + `ST_DEC` + `ST_WB`）；元素运算 `4+elems`；`vdiv/vdivu/vrem/vremu` `4+elems×(SEW+1)`；`elems = min(vl, VLMAX, 16)`，吞吐 1 元素/拍 | VU | `AC-VEC-05` |
| `REQ-VEC-VU-06` | tail/mask 策略按 `vta/vma` 二分：=0 保留旧 `vd` 元素、=1 该元素填全 1；`e < vstart` **恒**保留旧 `vd`（不论 `vta/vma`，续算语义）；掩码类指令（`vmseq` 等）按**位粒度**套用同一规则 | VU | `AC-VEC-06` |
| `REQ-VEC-VU-07` | 写回契约：单拍 `wb_vld`，128 bit 数据覆盖整个 VR 切片（含 tail/mask 填充后的值）；运算类完成必伴随 `vstart` 写 0；`wb_exc=1` 时不写 VR（`data=0`）并上报 `vstart`=故障元素号 | VU | `AC-VEC-07` |
| `REQ-VEC-VU-08` | 访存 beat 拆分闭式规则：`bytes = min(SEW/8 − beat_off, 8, 64 − addr[5:0], 4096 − addr[11:0])`，任何 beat 不跨 64B cache 行、不跨 4KB 页；单元素最多 3 beat；`split` 标志区分「元素被拆分」与「元素自然一 beat」 | VU | `AC-VEC-08` |
| `REQ-VEC-VU-09` | 逐元素访问故障精确上报：`rsp_err=1` → `cause=5`、`vstart`=出错元素号、`tval`=该元素地址，并丢弃本指令已读数据（不写 `vd`） | VU | `AC-VEC-09` |
| `REQ-VEC-VU-10` | 未实现的向量编码一律**报错不静默**：向量浮点、加宽/窄化、`vcompress`、`vcpop/vfirst/viota`、`vmsbf/vmsif/vmsof` 均报 `cause=2`（illegal），`tval`=指令编码 | VU | `AC-VEC-10` |
| `REQ-VEC-VU-11` | 定点/饱和副作用可观测：`vxrm` 4 种舍入模式在 `vaadd(u)/vsmul` 生效；`vsaddu/vssubu` 溢出置饱和结果并把 `vxsat` 以电平输出（CSR 侧 sticky） | VU | `AC-VEC-11` |
| `REQ-VEC-VU-12` | 元素级边界语义：移位量取 `vs1`/标量低 `log2(SEW)` 位；除零商全 1、余数=被除数，`INT_MIN/−1` 得 `INT_MIN`、余 0；`vadc/vsbc/vmadc/vmsbc` 进位在 **SEW 边界**判定；`vrgather` 索引 ≥ VLMAX → 0；`vslidedown` 越界元素 → 0；`vslideup` `e < offset` 保留旧 `vd`；归约初值 = `vs1[0]`、结果写 `vd[0]` | VU | `AC-VEC-12` |
| `REQ-VEC-VU-13` | `flush_i` 丢弃在途 uop：不写回、不写 CSR（`vstart/vxsat` 均不动）；`pmu_vu_evt_o` 只统计成功完成的矢量指令（不含 `vsetvl` 族与异常指令） | VU | `AC-VEC-13` |

## 13. 验收条件（AC）

来源列只引用本文件已在册的出处（RVV 1.0 条款、`MAS §x`、`A-14x` 登记项），不新增页码。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-VEC-01` | 2 拍占口 | `tb_openpif_vu_adapter` 的拍数/握手断言：`vld` 连续 2 拍、`rdy` 在两态全 1；两拍 `pc/tag/rob_idx` 相等；TP 计数 = 2 | MAS §3.1（BM-6）、§10 |
| `AC-VEC-02` | 操作数映射 | 消耗第三源的指令（`vmacc/vmadd/vslide*/vmerge/vse`）结果依赖 `src3`；`.vx/.vi` 用标量低 64 bit；`vm=0` 时掩码来自 `imm` 两拍拼接的 `v0` | MAS §3.1、§4 |
| `AC-VEC-03` | 助记符/立即数解析 | `tb_openpif_vu_adapter` A3：`vsetvl` 用 `rs2` 值、`vsetivli` 用 `insn[29:20]`、`.vv/.vx/.vi` 三形态结果不同且与 ISS 一致；`rs1=x0` 时 `vl=VLMAX` | RVV 1.0 §6.4 + MAS §9 第 8 项 |
| `AC-VEC-04` | `vl` 规则与 `vill` | `vsetvl` 定向用例覆盖三条分支（`avl≤VLMAX`、`avl≥2·VLMAX`、其余）与非法 `vtype`（如 `vsew=111`）→ `vill=1`、`vl=0`；`tb_openpif_vu` T1/T2 | RVV 1.0 §6.4 + MAS §6、§10 |
| `AC-VEC-05` | 拍数 | `tb_openpif_vu` T21 断言逐类实测：`vsetvl`=4；元素运算 `4+elems`；`vdiv` `4+elems×(SEW+1)`；`vle/vse` 按 beat 公式；1 元素/拍 | MAS §5 |
| `AC-VEC-06` | tail/mask | T3/T4（`vta/vma` 四种组合）、T12（元素掩码 + mask agnostic）、T15/T16（`vstart` 以下保持旧值）逐元素比对旧 `vd`/全 1 | RVV 1.0 §5.4 + MAS §4 |
| `AC-VEC-07` | 写回 | T13/T20：128 bit 整切片写回；每条运算类后继一拍 `vstart_we=1`、`wdata=0`；异常路径 `wb_exc=1` 且 `wb_data=0` | RVV 1.0 §5.5 + MAS §3.2 |
| `AC-VEC-08` | beat 拆分 | T17（0x103E、SEW=32、vl=4）：5 beat / 1 split，地址由 `bytes` 公式复算逐 beat 相符；任何 beat 的 `addr[5:0]+bytes ≤ 64` 且 `addr[11:0]+bytes ≤ 4096` | MAS §3.4、§5 |
| `AC-VEC-09` | 逐元素 fault | T19/T20：注入 `rsp_err` 于第 k 个元素 → `cause=5`、`vstart=k`、`tval`=该元素地址、`vd` 未被写 | MAS §2.5、§3.2 |
| `AC-VEC-10` | 未实现编码报非法 | T22 负向自检：向量浮点等未实现操作码 → `wb_exc=1`、`cause=2`、`tval`=指令编码；不产生 `done_bcast` | MAS §8、`A-141` |
| `AC-VEC-11` | `vxrm`/`vxsat` | T10：`vxrm` 四种模式在 `vaadd/vsmul` 结果不同；`vsaddu/vssubu` 溢出置 `vxsat` 电平且结果饱和；`vxsat_we` 后 CSR 读回 sticky | RVV 1.0 §4.3 + MAS §6 |
| `AC-VEC-12` | 元素边界语义 | T5–T9/T14 + `m5_rvv` 的 `vredsum/vslide/vrgather` 用例：移位掩码、除零/溢出、SEW 边界进位、越界索引归 0 全部与 ISS golden `MATCH` | RVV 1.0 §11–§12 + MAS §7 |
| `AC-VEC-13` | flush 与 PMU | T23：`flush_i` 中途拉高 → 无 `wb_vld`、无 `vstart/vxsat` 写；`pmu` 计数只在成功完成时 +1，`vsetvl` 与异常指令不计 | MAS §2.1、§2.6、§3.2 |

### 共享条目（与 `mas_backend.md` 重合，不另立 REQ）

| 共享对象 | 关系 |
|---|---|
| `REQ-BE-VU-01` | block 级「VLEN=128、RVV 1.0、SEW/LMUL」；本文 `REQ-VEC-VU-03/04` 细化到 `vtype` 位序与 `vl` 计算，`vlmul` 的 ratified 1.0 编码修正见 §9 第 7 项 |
| `REQ-BE-VU-02` | block 级「运算流水 + 访存经 LSU」；本文 `REQ-VEC-VU-05/08/09` 是 as-built 的单元级细化（1 元素/拍、beat 公式、逐元素 fault），8B 旁路的偏离已在 §3.3 登记（`A-142`） |
| `REQ-BE-VU-03` | block 级「精确异常与 `vstart`」；本文 `REQ-VEC-VU-07/09` 细化到「`wb_exc` 时 `data=0` 且 `vstart`=故障元素号」 |
| `AC-VU-01`–`AC-VU-09` | backend 的 VU 验收项保持唯一来源，本文 AC 只做下钻，不复用其编号 |

### 未决（不进 REQ）

- **向量浮点（VFPU）**：`vfadd/vfsub/vfmul/vfdiv/vfsqrt/vfmacc/vfcvt` 及 FP 比较/分类目前**占位报
  illegal**（§8），语义与拍数均未定义 →「向量浮点正确实现」写不成需求；只有「未实现必须报
  `cause=2`」是已冻结行为（`REQ-VEC-VU-10`）。
- **加宽/窄化、`vcompress`、`vcpop/vfirst/viota`、`vmsbf/vmsif/vmsof`**：同上，功能未落地，
  只能验证「报非法」，不能验证「算得对」。
- **LMUL>1 跨寄存器组单 uop 执行**：本波约定上游按 ⌈LMUL⌉ 切片、每片 ≤16 元素（`A-143`），
  「单 uop 内跨组执行」的拍数与写回带宽未定，不进 REQ。
- **`mstatus.VS` dirty 置位与 `vcsr` 的 RMW 语义**：归属 `openpif_csr`（§8），VU 侧无判据。
- **`UNV-BE-06`（向量浮点是否更新 `fflags`）**：未裁定且 VFP 未实现，双重未决。
- **`vdiv` 用 radix-2 的性能取舍**：1/(SEW+1) 元素/拍的吞吐是**已接受**的设计取舍（§5 末条），
  不写成需求；若将来跟进基 16 需另立拍数需求。
- **8B 旁路是否退役 / 多发射下 `openpif_vu_mem_arb` 是否例化**：`A-142` 已裁决本波保留并单发射
  不例化；退役或启用三方仲裁属集成期决策，现无 RTL 判据。
