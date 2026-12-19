---
title: "W9 — openpif_core_ooo 内部接口与端口契约"
type: composite
purpose: spec
status: draft
version: "1.0.0"
created: "2026-11-18"
audience: llm
direction: output
tags: [design, ooo, interface, openpif, w9]
related_docs:
  - architecture.md
  - waves.md
  - assumptions_ooo.md
  - ../mas_frontend.md
  - ../mas_backend.md
section_meta: []
---

## 快速导航

| 我需要... | 章节 |
|---|---|
| 知道命名/握手/同拍可见性的统一规则 | §0 |
| 找模块与文件路径 | §1 |
| 拿结构体的字段名与位宽（直接抄） | §2 |
| 查某个模块的端口 | §3 |
| 查外部端口契约与机检方法 | §4 |
| 查反压矩阵与死锁禁令 | §5 |

# openpif_core_ooo 内部接口与端口契约

本文件是**唯一接口真源**：模块名、文件名、结构体字段名/位宽、端口方向/位宽/所属拍全部在此冻结。
`architecture.md` 只讲结构与理由。任何实现偏离本文件的字段名或位宽 ⇒ 该切片判不通过。

---

## 0 全局约定

### 0.1 命名

| 面 | 规则 | 例 |
|---|---|---|
| 模块名 | `openpif_ooo_<功能>`（20 个契约名见 §1） | `openpif_ooo_rat` |
| 文件名 | 与模块名同名 `.sv`；顶层例外 `openpif_core_ooo.sv` | `openpif_ooo_rat.sv` |
| 端口方向 | 后缀 `_vld`/`_rdy`/`_v`（valid/ready 通道）、`_o`/`_i` **不用**（块内一律从生产者视角命名） | `dp_iq_vld`, `dp_iq_rdy` |
| 通道名 | `<源>_<目的>_<字段>`；源/目的用 §1 的短名 | `iss_prf_rptag`, `wb_rob_vld` |
| 字段名 | 结构体内统一 `fg_`/`uop_`/`rn_`/`cp_`/`iqe_`/`rob_`/`ldq_`/`stq_`/`cm_` 前缀 | `uop_rd_ptag` |
| 常量 | 全部 `localparam` 落 `openpif_ooo_params_pkg`，模块内不得写字面量宽度 | `PTAG_W` |

> 与 `mas_frontend.md` §7.4 的 `uop_*` 字段名**保持同族**（`uop_pc`/`uop_insn`/`uop_len`/`uop_op`/
> `uop_rd_ptag`/`uop_imm`/`uop_rob_idx`/`uop_flags` 逐字沿用），只把宽度按 9-bit ptag 与 6 宽重定。
> 这样 SDC/探针/文档在旧核与新核之间可以同名对照。

### 0.2 valid/ready 六条规则（逐条机检）

1. **传输 = `vld && rdy` 同拍**。`vld` 不得组合依赖 `rdy`（不得写成 `assign vld = x && rdy`）。
2. `vld=1` 且 `rdy=0` 时，`vld` 与该拍全部字段**保持不变**直到被接收（不允许中途改负载）。
3. `rdy` 可以由接收方组合产生；`rdy=0` 不得导致发送方丢数据。
4. **同拍可见性**：生产者当拍给出的字段与 `vld` **同拍有效**；接收方在 `vld&&rdy` 拍末采样，
   不得要求「下一拍再撤 `vld`」。
5. 一拍内**最多一次传输**（无 beat 内多传输）；多拍协议只允许 `openpif_ooo_l1i` 的 refill
   （沿用现 `openpif_l1i` 的 4×128 bit + `last`）与 FP/VEC adapter（2 拍打包，`is_last` 标记）。
6. 所有 `_vld` 复位值 0；所有 `_rdy` 复位值由实现自然产生（不强制 0），但**不得**在复位期
   拉高后丢弃数据（复位期一律 `rdy=0`）。

### 0.3 时钟/复位

单时钟域 `clk`，异步置位低有效 `rst_n`（同步释放由现 `openpif_reset_sync` 完成）。**禁止**新核
引入第二时钟域；L2 分频（若配）与总线跨域走现 `rtl/common/cdc_*`。

### 0.4 拍标注

端口表的「拍」列用 `architecture.md` §2.1 的级名：`S1..S12`、`RT`（提交）、`*`（跨级/常开）。

### 0.5 结构与阵列的强制写法（INC-07，硬规则）

`plan/ongoing/missue_incidents.tsv` 的 INC-07：`ent_q[128]` 结构体数组 + 每拍整表拷贝 + 用信号索引
取整个结构体再分用 ⇒ DC elaborate 卡死 20+ min。新核的结构体更大（`fg` 624 bit × 32、`rob` 453 bit ×
192、`cp` 995 bit × 64、`iqe` 288 bit × ~200），按旧写法会把综合时间放大到不可用。

1. **禁止结构体数组整体赋值**：`q <= q_next` 形式的整表更新一律不允许，每个字段独立更新。
2. **顺序敏感的大表一律「平行数组 + `vld_vec`」**：`tag_q[i]`、`dst_q[i]`、`…`、`vld_vec[i]`。
   `qy_ooo_*_t` 这类 packed struct **只用于端口/单值寄存器**，不得出现在阵列声明里。
3. **禁止用变量索引整个结构体取值后再分用**（`x = q[idx]; use(x.a, x.b)`）⇒ 改为按字段读
   `a_q[idx]`、`b_q[idx]`，每口只读它需要的字段。
4. 大表读口每口只取本口需要的字段；写口按 lane 展开（不写「先拼一条整记录再赋值」）。
5. **机检（每片 D5）**：`rg -n 'qy_ooo_[a-z]+_t\s+\w+\s*\[' rtl/ooo` 必须为零命中；本片
   `verilator --lint-only` 的对象规模与耗时记 `logs/ooo/elab_<slice>.txt`；**DC elaborate（综合前
   展开）单块 ≤3 min**，超时即认定结构未摊平，回到第 1–4 条改，不得靠拆文件绕过。

---

## 1 模块与文件清单

### 1.1 契约模块（20 个，名字不得改）

| # | 模块 | 文件 | 功能一句 | 每拍吞吐 | 级 | owner 切片 |
|---|---|---|---|---|---|---|
| 1 | `openpif_ooo_pcgen` | `rtl/ooo/frontend/openpif_ooo_pcgen.sv` | PC 选择与 2 个 32B 块指针生成 | 2 块 | S1 | W9.1b |
| 2 | `openpif_ooo_bpu_ubtb` | `rtl/ooo/bpu/openpif_ooo_bpu_ubtb.sv` | 512 项 1 拍取指目标预测 | 2 查 | S1 | W9.1b |
| 3 | `openpif_ooo_bpu_btb` | `rtl/ooo/bpu/openpif_ooo_bpu_btb.sv` | 2048×4 路分支目标缓冲 | 2 查 + 2 训 | S3 | W9.6b |
| 4 | `openpif_ooo_bpu_tage` | `rtl/ooo/bpu/openpif_ooo_bpu_tage.sv` | TAGE-SC 方向 + ITTAGE-lite 间接目标 | 2 查 + 1 训 | S3 | W9.6a |
| 5 | `openpif_ooo_bpu_ras` | `rtl/ooo/bpu/openpif_ooo_bpu_ras.sv` | 32 层返回地址栈（含 checkpoint） | 2 查 + 2 增删 | S1 | W9.1b |
| 6 | `openpif_ooo_fetch` | `rtl/ooo/frontend/openpif_ooo_fetch.sv` | 对齐、IB、组装配、前端重定向 | 2×32B 入 / 1 组出 | S2–S4 | W9.1c |
| 7 | `openpif_ooo_l1i` | `rtl/ooo/frontend/openpif_ooo_l1i.sv` | 32KB/4 路 I-cache，2 独立查 | 2×32B | S2–S3 | W9.1a |
| 8 | `openpif_ooo_dec` | `rtl/ooo/frontend/openpif_ooo_dec.sv` | 6 宽译码/展开/拆分/非法/端口绑定 | 6 uop | S5–S6 | W9.1d |
| 9 | `openpif_ooo_rat` | `rtl/ooo/rename/openpif_ooo_rat.sv` | RAT + checkpoint 池 + 回滚控制 | 6 读 6 写 | S7 | W9.2a |
| 10 | `openpif_ooo_freelist` | `rtl/ooo/rename/openpif_ooo_freelist.sv` | 物理寄存器 FIFO 分配/回收/快照 | 分 6 / 收 12 | S7/RT | W9.2a |
| 11 | `openpif_ooo_disp` | `rtl/ooo/rename/openpif_ooo_disp.sv` | 6 宽按类入 IQ + LSQ 分配 | 6 uop | S8 | W9.2a |
| 12 | `openpif_ooo_iq` | `rtl/ooo/issue/openpif_ooo_iq.sv` | 单类发射队列（参数化 5 实例） | 入 N / 出 P | S8/S9 | W9.3b |
| 13 | `openpif_ooo_iss` | `rtl/ooo/issue/openpif_ooo_iss.sv` | 7 口独立最老-ready 选择 + PRF 读地址 | 7 选 | S9 | W9.3b |
| 14 | `openpif_ooo_ex_alu` | `rtl/ooo/exec/openpif_ooo_ex_alu.sv` | ALU + BRU（S10 判向） | 1 | S10–S11 | W9.3c |
| 15 | `openpif_ooo_ex_md` | `rtl/ooo/exec/openpif_ooo_ex_md.sv` | MUL 4 级 + DIV/REM 迭代 | 1 | S11 | W9.3d |
| 16 | `openpif_ooo_prf` | `rtl/ooo/exec/openpif_ooo_prf.sv` | 物理寄存器堆（INT/FP/VEC） | 10 写 / 28 读 | S10/S12 | W9.3a |
| 17 | `openpif_ooo_rob` | `rtl/ooo/rob/openpif_ooo_rob.sv` | 192 项 ROB + 提交 + trace 重放 + 走查 | 6 入 / 6 出 | RT | W9.2c |
| 18 | `openpif_ooo_lsq` | `rtl/ooo/lsu/openpif_ooo_lsq.sv` | LDQ 48 / STQ 32 / 前递 / 排空 | 2 ld + 2 st | S8–S12 | W9.4a |
| 19 | `openpif_ooo_dcache` | `rtl/ooo/lsu/openpif_ooo_dcache.sv` | L1D 32KB/4 路/3 级 + WBUF 32 + MSHR 16 | 2 读 + 1 写 | S11–S12 | W9.4b |
| 20 | `openpif_ooo_csr_bridge` | `rtl/ooo/csr/openpif_ooo_csr_bridge.sv` | 退休点 CSR/trap/xret/fence 适配 | 1 访问 | RT | W9.5a |

### 1.2 非契约文件（允许，但不属于 20 个模块名）

| 文件 | 内容 | 备注 |
|---|---|---|
| `rtl/common/openpif_ooo_params_pkg.sv` | 全部结构参数（`architecture.md` §9 的参数表） | W9.0c 建立；单一真源 |
| `rtl/ooo/openpif_ooo_pkg.sv` | §2 的结构体/枚举/宽度 | W9.0c 建立 |
| `rtl/ooo/mmu/openpif_ooo_tlb_shim.sv` | uTLB/jTLB 请求收敛、`sfence.vma`/DVM 广播适配 | W9.5b；无状态优先 |
| `rtl/ooo/openpif_core_ooo.sv` | 新 top（端口 = `openpif_core` 逐条克隆） | W9.0c；单写者 |

### 1.3 层次图

```mermaid
flowchart LR
  PCG[openpif_ooo_pcgen] --> L1I[openpif_ooo_l1i]
  PCG --> FET[openpif_ooo_fetch]
  UBTB[openpif_ooo_bpu_ubtb] --> PCG
  RAS[openpif_ooo_bpu_ras] --> PCG
  BTB[openpif_ooo_bpu_btb] --> FET
  TAGE[openpif_ooo_bpu_tage] --> FET
  L1I --> FET
  FET --> DEC[openpif_ooo_dec]
  DEC --> RAT[openpif_ooo_rat]
  RAT --> FL[openpif_ooo_freelist]
  RAT --> DSP[openpif_ooo_disp]
  DSP --> IQ[openpif_ooo_iq x5]
  IQ --> ISS[openpif_ooo_iss]
  ISS --> PRF[openpif_ooo_prf]
  PRF --> ALU[openpif_ooo_ex_alu x4]
  PRF --> MD[openpif_ooo_ex_md]
  PRF --> LSQ[openpif_ooo_lsq]
  LSQ --> DC[openpif_ooo_dcache]
  ALU --> PRF
  MD --> PRF
  DC --> LSQ
  LSQ --> PRF
  ALU --> ROB[openpif_ooo_rob]
  MD --> ROB
  LSQ --> ROB
  ROB --> RAT
  ROB --> FL
  ROB --> CSR[openpif_ooo_csr_bridge]
  ROB --> TRC[trace 重放 16]
```

### 1.4 逐块处置：reuse / adapt / rewrite（施工边界）

**判断依据一句话**：外围块已经被 vendor reference TB 例 / ACT / 一致性用例验证过，**对 IPC 的贡献是 0
或接近 0**；重写它们等于把验证成本再买一遍，而分数一分不涨。所以新核只在「宽度 + 访存并行 +
分支精度」这条链路上重写，其余全部原样复用或只做握手适配。

| 块（文件/目录） | 处置 | 落地方式 | 约束 |
|---|---|---|---|
| `rtl/mmu/openpif_mmu.sv`、`rtl/mmu/openpif_pmp.sv` | **reuse** | `rtl/ooo/openpif_core_ooo.sv` 内原样例化；I/D 请求经 `openpif_ooo_tlb_shim` 收敛（2 req/拍） | 不改文件；端口逐条按现值连接 |
| `rtl/fpu/**`（`openpif_fpu` 及其 defs） | **reuse** | `iq_fp` → adapter（单飞）→ 原端口；写回走 `wb_*` | 不改文件；`mstatus.FS` 门控仍由 `openpif_csr` 提供 |
| `rtl/core/openpif_xt.sv`（厂商算术/位操作） | **reuse** | 由 `openpif_ooo_ex_alu` 的 `uop_fu` 选择后例化调用 | 不改文件 |
| `rtl/core/openpif_trigger.sv` | **reuse** | 提交组探针（≤3 条/拍）+ S11 访存地址比较 | 不改文件；断点语义仍由该块判定 |
| `rtl/dm/**`（`openpif_dm` + DTM/DMI） | **reuse** | 21 根 hook 原样接 | 不改文件 |
| `rtl/tee/**` | **reuse** | `TEE_PAD_EN`/`TEE_EN` 语义不变 | 不改文件 |
| `rtl/pic/**`（PLIC+CLINT） | **reuse** | `USE_RTL_PIC`/`PIC_MTIME_INTERNAL` 语义不变 | 不改文件 |
| `rtl/l2/**` | **reuse** | 原样例化（`SHARED_L2` 语义不变） | 不改文件 |
| `rtl/bus/**`（ACE/DCP/LLP/BUSIF） | **reuse** | 原样例化 | 不改文件 |
| `rtl/cluster/**` | **reuse** | 外部契约不变，cluster glue 零改动 | 不改文件 |
| `rtl/ciu/**` | **reuse** | 原样例化；L1I/L1D 的 L2 侧端口形状**沿用旧核** | 不改文件 |
| `rtl/coproc/**` | **reuse** | `o_cop_*` 恒 0（`COPINSTEE` 复位关，`A-31` 不变） | 不改文件 |
| `rtl/core/openpif_csr.sv` | **adapt** | 新增 `openpif_ooo_csr_bridge` 做**握手适配**（头部执行、trap 单一入口、中断采样点）；CSR/特权语义**一行不改** | 禁止改 `openpif_csr` 的判定逻辑 |
| `openpif_l2` 侧请求/回填端口 | **adapt** | `l1i_l2_req_*`/`l1i_l2_refill_*`、`l1d_l2_req_*`/`l1d_l2_rsp_*` 逐条沿用旧核形状 | 端口名/宽度/时序不改，CIU 接线零改动 |
| `ACE / DCP / LLP 客户端口` | **adapt** | 顶层 `o_llp_cli_*`/一致性面原样前推；LLP 仍用 `openpif_lsu_llp_split` | 不改 `rtl/bus/**`、`rtl/lsu/openpif_lsu_llp_split.sv` |
| 前端（PCGen / uBTB / BTB / TAGE-SC / RAS / fetch / IB / 6 宽译码） | **rewrite** | `rtl/ooo/frontend/**`、`rtl/ooo/bpu/**` 全新写 | 旧 `rtl/ifu/**`、`rtl/core/openpif_bpu.sv` 不动（老核仍用） |
| L1I 取指流水（4 路 / 2×32B / 双 tag 口） | **rewrite** | `rtl/ooo/frontend/openpif_ooo_l1i.sv` | 旧 `rtl/cache/openpif_l1i.sv` 不动 |
| 换名 / 派发 / ROB / 提交 | **rewrite** | `rtl/ooo/rename/**`、`rtl/ooo/rob/**` | 旧 `openpif_rat/prf/rob` 不动 |
| 发射 / 执行 / PRF | **rewrite** | `rtl/ooo/issue/**`、`rtl/ooo/exec/**` | 旧 `openpif_iq/issue_pair` 不动 |
| LSQ / L1D 流水 | **rewrite** | `rtl/ooo/lsu/**` | 旧 `rtl/lsu/**`、`rtl/cache/openpif_l1d.sv` 不动 |

**边界机检**：`git status --porcelain rtl/core rtl/cache rtl/mmu rtl/fpu rtl/dm rtl/l2 rtl/bus
rtl/cluster rtl/ciu rtl/pic rtl/tee rtl/coproc rtl/lsu rtl/ifu` 必须为空（W9.0c 起每任务检查）。
唯一允许的 `rtl/common/**` 新增文件是 `openpif_ooo_params_pkg.sv`。

---

## 2 公共类型与结构体（`rtl/ooo/openpif_ooo_pkg.sv`）

### 2.0 基础常量

```systemverilog
localparam int XLEN      = 64;
localparam int PTAG_W    = 9;    // 0 = 常数 0；1..191 INT；192..287 FP；288..351 VEC
localparam int SEQ_W     = 12;   // 年龄（ROB 分配序），环形差 < 2^11 判更年轻
localparam int ROB_IDX_W = 8;    // ROB_N=192 用模 256
localparam int FG_ID_W   = 6;    // FTQ 64 项
localparam int CP_ID_W   = 6;    // CP 池 64 项；6'h3F 表示「无 checkpoint」
```

### 2.1 `qy_ooo_fg_t` — 取指组（FTQ 项，**624 bit**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `fg_vld` | 1 | 项有效（FTQ 环形，不 pop 只覆盖） |
| `fg_id` | 6 | 组号（0..63） |
| `fg_pc` | 64 | 组首指令 PC |
| `fg_next_pc` | 64 | 组末 PC + 顺序长度（= 下一组的默认 PC） |
| `fg_num` | 3 | 有效指令数 1..6（0 非法） |
| `fg_insn[6]` | 192 | 6 × 32 bit；RVC 存低 16 位（一个 32-bit 槽可承载 2 条 16-bit 的**存储**视图，但 `fg_num` 与译码 lane 一律按**指令**计数） |
| `fg_len[6]` | 6 | 每 lane 1 bit：0 = 16 bit，1 = 32 bit |
| `fg_pred_taken` | 1 | 组内存在预测 taken |
| `fg_pred_target` | 64 | 预测 taken 的目标 |
| `fg_pred_slot` | 3 | 预测 taken 在第几 lane（0..5；7 = 无） |
| `fg_br_type` | 3 | 0=无 1=cond 2=jal 3=jalr 4=ret 5=indirect |
| `fg_hit` | 5 | `{ubtb, btb, tage, ras, ibp}` 命中位 |
| `fg_ghr` | 128 | 该组首的全局历史快照（TAGE 最长表 119 位，故取 128；提交时训练回读用） |
| `fg_btb_idx` | 11 | BTB 索引：`{way[1:0], set[8:0]}`（2048 项 / 4 路 = 512 set） |
| `fg_btb_way` | 1 | BTB 命中路 |
| `fg_epoch` | 2 | 冲刷世代 |
| `fg_exc_vld` | 1 | 组内含取指异常（组内只保留 1 条无效指令） |
| `fg_exc_cause` | 5 | 1 / 12 / 20 / 21 |
| `fg_exc_tval` | 64 | 触发异常的 VA |

> 位宽合计 624 = 1+6+64+64+3+192+6+1+64+3+3+5+128+11+1+2+1+5+64。
> 译码一拍吃一整组（512 bit/拍），因此 `fetch → dec` 是一条 512-bit 通道，不是 6 条独立通道。

### 2.2 `qy_ooo_uop_t` — 译码后 uop（**360 bit**，含 2 bit 预留）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `uop_vld` | 1 | lane 有效 |
| `uop_pc` | 64 | 指令 PC |
| `uop_insn` | 32 | 规范 32 位编码（RVC 已展开） |
| `uop_len` | 1 | 0=16 bit、1=32 bit |
| `uop_op` | 12 | 微操作码（拆分后；编码表由 `openpif_ooo_dec` 与各执行单元共同冻结） |
| `uop_cls` | 4 | `qy_ooo_cls_e` |
| `uop_port` | 3 | `qy_ooo_port_e`（译码绑定，后续不得改） |
| `uop_fu` | 6 | 功能选择（ALU 内 op / FPU op / 访存 op） |
| `uop_rd_arch` | 5 | 架构目的号（0..31） |
| `uop_rs1_arch` / `uop_rs2_arch` | 5 + 5 | 架构源号 |
| `uop_rd_ptag` | 9 | 目的 ptag（0 = 不写回） |
| `uop_rs1_ptag` / `uop_rs2_ptag` / `uop_rs3_ptag` | 9 + 9 + 9 | 物理源号 |
| `uop_imm` | 64 | 立即数（已符号扩展/移位） |
| `uop_fg_id` | 6 | 所属取指组 |
| `uop_slot` | 3 | 组内 lane 号 |
| `uop_rob_idx` | 8 | ROB 项号 |
| `uop_seq` | 12 | 年龄序 |
| `uop_mem_idx` | 6 | 访存槽号：load 用 6 bit（LDQ 48）；store/AMO 用低 5 bit（STQ 32）。W9.2a 前名为 `uop_stq_idx`(5)，因 LDQ 需 6 bit 而扩宽；同时 `uop_rsv` 3→2 |
| `uop_flags` | 8 | `{is_fp, is_vec, is_load, is_store, is_branch, is_csr, is_serial, is_aged}` |
| `uop_rm` | 3 | FP 舍入模式 |
| `uop_bp` | 4 | `{pred_taken, pred_target_vld, btb_hit, ubtb_hit}` |
| `uop_pred_target` | 64 | 预测 taken 的目标（`dec` 从 `fg_pred_target` 搬；供执行级检 `tgt_bad`，见 §3.13） |
| `uop_exc_vld` | 1 | 该 uop 自带异常（译码非法 / 取指异常） |
| `uop_exc_cause` | 5 | cause 码（`mas_frontend.md` 表 5.1 同域） |
| `uop_rsv` | 3 | 预留（W9 内不得使用） |

> 译码 → 换名 → 派发 → IQ → 发射：**全程这一种结构体**，不允许中途出现第二个 uop 类型
> （`mas_frontend.md` D-11「命名唯一集」的同一纪律）。宽度变化只能通过改本文件 + 全量重编。

### 2.2a `uop_op` / `uop_fu` 编码（W9.1d 冻结，2026-11-18）

`uop_op[11:0]` 按 `uop_cls` 解释（同一 12 bit 多义，消费方 MUST 先看 `uop_cls`）：

| cls | 字段切分 |
|---|---|
| `ALU` | `[3:0] alu_op_e`、`[10:4] xt_op_e`、`[11] xt_uses_rd` |
| `BRANCH` | `[2:0] cmp_op_e`、`[3] is_jal`、`[4] is_jalr` |
| `MUL/DIV` | `[3:0] md_op_e` |
| `LD/ST` | `[2:0] mem_size_e`、`[6:3] amo_op_e`、`[11] xt_uses_rd` |
| `CSR` | `[1:0] csr_op_e`、`[2] csr_imm`、`[5:3] ser_kind_e`（CSR 地址在 `uop_imm[11:0]`） |
| `SER` | `[2:0] ser_kind_e`、`[4:3] fence_type`（1=fence、2=fence.i、3=sfence.vma） |
| `FP/VEC` | `[4:0] funct5`、`[7:5] funct3` |

`uop_fu[5:0]`：`[5] rd_we`；`[4:3]` 类属性（ALU: `alu_b_imm`/`alu_a_pc`；LD/ST: `is_atomic`/`is_fp`；FP: `fpu_port`）；`[2:0]` 子功能（ALU `[0]=alu_b_shl`；FP = `rm`）。

**架构号约定**（`uop_t` 无 `use_s1/use_s2` 位，用 0 代「不用」）：`rd_arch==0 ⇔ 不写`、`rs1_arch==0 ⇔ 不读 rs1`、`rs2_arch==0 ⇔ 不读 rs2`；未用槽位由 dec 清零，换名侧必须据此**不分配、不建依赖**（x0 本身也不需要物理寄存器）。

**一条指令 = 一条 uop**（W9 口径，记 `A-OOO-30`）：拆分（`mas_frontend.md` §4.3 的 pair/AMO 子项）不在前端做，AMO/LR/SC 与厂商 pair 语义由执行单元按 `uop_op/uop_fu` 内部展开；要真拆必须先给 `uop_t` 加「子项/第二目的」字段并走本文件的变更纪律。FP FMA 的第三源**从 `uop_insn[31:27]`** 取（`rs3_ptag` 只有物理号，架构号不进 uop）。

**fence 编码统一**：`0=none`、`1=fence`、`2=fence.i`、`3=sfence.vma`（`dec_fence_type` 与 `rob_fence_type` 同域；此前 ROB 侧写的「0=fence」作废，ROB 负责映射）。

### 2.3 `qy_ooo_rn_t` — 换名结果（每 lane 一条，**64 bit**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `rn_vld` | 1 | lane 有效 |
| `rn_lane` | 3 | 0..5 |
| `rn_rd_arch` | 5 | 架构目的 |
| `rn_rd_class` | 2 | 0=INT 1=FP 2=VEC 3=不写 |
| `rn_new_ptag` | 9 | 新分配 ptag（不写回时为 0） |
| `rn_old_ptag` | 9 | 被替换的旧 ptag（退休归还 / 走查用） |
| `rn_alloc` | 1 | 本 lane 真的分配了 ptag |
| `rn_rob_idx` | 8 | 分配的 ROB 项号 |
| `rn_seq` | 12 | 分配序 |
| `rn_cp_id` | 6 | 本组 checkpoint 号（`6'h3F` = 无） |
| `rn_fg_id` | 6 | 组号 |
| `rn_rsv` | 2 | 预留 |

### 2.4 `qy_ooo_cp_t` — checkpoint 快照（CP 池 64 项，**995 bit → SRAM 宽 1024**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `cp_vld` | 1 | 项有效 |
| `cp_id` | 6 | 自身号 |
| `cp_fg_id` | 6 | 对应组 |
| `cp_fg_pc` | 64 | 重取起点 PC |
| `cp_rat_int[32]` | 288 | 32 × 9 bit 架构→物理映射 |
| `cp_rat_fp[32]` | 288 | 同上（FP 域） |
| `cp_rat_vec[32]` | 288 | 同上（VEC 域；W9.5 前可由参数关掉，见 A-OOO-07） |
| `cp_fl_head_int` | 8 | INT free list 读指针（环 256） |
| `cp_fl_head_fp` | 7 | FP（环 128） |
| `cp_fl_head_vec` | 6 | VEC（环 64） |
| `cp_rob_tail` | 8 | ROB 尾指针 |
| `cp_rob_tail_seq` | 12 | 尾 `seq` |
| `cp_ldq_tail` | 6 | LDQ 分配指针（环 64，实体 48） |
| `cp_stq_tail` | 5 | STQ 分配指针（环 32） |
| `cp_epoch` | 2 | 建立时的冲刷世代 |

### 2.5 `qy_ooo_iqe_t` — IQ 项（**288 bit**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `iqe_vld` | 1 | 项占用 |
| `iqe_rdy` | 1 | 自身三源全就位（记分板汇总） |
| `iqe_src1_rdy` / `iqe_src2_rdy` / `iqe_src3_rdy` | 3 | 逐源就绪（唤醒用） |
| `iqe_pc` | 64 | 指令 PC（分支目标计算 / CSR `mepc`） |
| `iqe_op` | 12 | 微操作码（同 `uop_op`） |
| `iqe_fu` | 6 | 功能选择（同 `uop_fu`） |
| `iqe_imm` | 64 | 立即数 |
| `iqe_rd_ptag` | 9 | 目的 ptag |
| `iqe_rs1_ptag` / `iqe_rs2_ptag` / `iqe_rs3_ptag` | 27 | 物理源号（唤醒 CAM 用） |
| `iqe_rob_idx` | 8 | ROB 项号 |
| `iqe_seq` | 12 | 年龄 |
| `iqe_cls` | 4 | 类 |
| `iqe_flags` | 6 | `{is_branch, pred_taken, is_aged, is_load, is_store, is_fp}` |
| `iqe_rm` | 3 | FP 舍入 |
| `iqe_pred_target` | 64 | 预测目标（分支核验用） |
| `iqe_len` | 1 | 0=16 bit、1=32 bit（分支 fall-through 计算用） |
| `iqe_rsv` | 3 | 预留 |

### 2.6 `qy_ooo_rob_t` — ROB 项（192 项，**453 bit**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `rob_vld` | 1 | 项占用 |
| `rob_done` | 1 | 执行完成（可提交） |
| `rob_pc` | 64 | 指令 PC（trace / `mepc`） |
| `rob_insn` | 32 | 规范编码（trace） |
| `rob_len` | 1 | 长度 |
| `rob_rd_arch` | 5 | 架构目的 |
| `rob_rd_ptag` | 9 | 新 ptag（提交后仍供 trace/调试读 PRF） |
| `rob_old_ptag` | 9 | 旧 ptag（走查回滚 + 退休归还） |
| `rob_cls` | 4 | 类 |
| `rob_exc_vld` | 1 | 异常 |
| `rob_exc_cause` | 5 | cause |
| `rob_exc_tval` | 64 | tval |
| `rob_wb_data` | 64 | 执行结果（trace/`o_retire_wdata`/fence 数据） |
| `rob_is_store` | 1 | store（提交时释放 STQ） |
| `rob_stq_idx` | 5 | STQ 槽 |
| `rob_is_branch` | 1 | 分支 |
| `rob_br_taken` | 1 | 实际方向 |
| `rob_br_target` | 64 | 实际目标 |
| `rob_mispred` | 1 | 误预测（提交时训练 + 探针） |
| `rob_btb_idx` | 11 | BTB 索引 |
| `rob_btb_way` | 1 | BTB 路 |
| `rob_tage_hit` | 1 | TAGE 是否给出方向 |
| `rob_is_csr` | 1 | CSR 类 |
| `rob_csr_addr` | 12 | CSR 地址 |
| `rob_csr_wdata` | 64 | CSR 写值（源值在头部执行时填） |
| `rob_csr_wen` | 1 | CSR 写使能 |
| `rob_fflags` | 5 | FP 异常标志（提交时 OR 进 `fflags`） |
| `rob_is_fence` | 1 | 屏障类 |
| `rob_fence_type` | 2 | 0=fence 1=fence.i 2=sfence.vma 3=sync |
| `rob_serial` | 1 | 串行点（含 `xret`/`wfi`/`sfence`） |
| `rob_fg_id` | 6 | 组号 |
| `rob_epoch` | 2 | 冲刷世代 |
| `rob_seq` | 12 | 分配序 |

> **本项不存 GHR**：训练时用 `rob_fg_id` 回读 FTQ 的 `fg_ghr`（省 16 bit × 192）。
> 前提是 FTQ 深度（64 组）≥ ROB 内最老组的存活跨度（192 项 ÷ 组均 3 条 ≈ 55 组），见 `A-OOO-28`。

### 2.7 `qy_ooo_ldq_t` / `qy_ooo_stq_t` — LSQ 项（**151 / 208 bit**）

| LDQ 字段 | 宽 | STQ 字段 | 宽 | 说明 |
|---|---|---|---|---|
| `ldq_vld` | 1 | `stq_vld` | 1 | 项占用 |
| `ldq_addr_rdy` | 1 | `stq_addr_rdy` | 1 | 地址已翻译（PA 有效） |
| — | — | `stq_data_rdy` | 1 | 数据已收集 |
| — | — | `stq_committed` | 1 | 已提交（可进 WBUF） |
| `ldq_va` | 64 | `stq_va` | 64 | 虚拟地址 |
| `ldq_pa` | 40 | `stq_pa` | 40 | 物理地址（`PA_W`） |
| — | — | `stq_data` | 64 | store 数据 |
| `ldq_size` | 3 | `stq_size` | 3 | 字节数编码（1/2/4/8） |
| `ldq_unsigned` | 1 | `stq_attr` | 4 | load 无符号 / store 属性（NC/Device/AMO 类） |
| `ldq_rd_ptag` | 9 | — | — | load 目的 ptag |
| `ldq_rob_idx` | 8 | `stq_rob_idx` | 8 | ROB 项号 |
| `ldq_seq` | 12 | `stq_seq` | 12 | 年龄（顺序检查） |
| `ldq_done` | 1 | — | — | 已写回 |
| `ldq_exc` | 1 | `stq_exc` | 1 | 访存异常 |
| `ldq_exc_cause` | 5 | `stq_exc_cause` | 5 | cause（4/5/6/7/13/15） |
| `ldq_replay` | 1 | `stq_atomic` | 2 | load 重放标记 / AMO 类型 |
| `ldq_fwd` | 1 | — | — | 本拍由 STQ 前递 |
| `ldq_rsv` | 3 | `stq_rsv` | 1 | 预留（LDQ 合计 151、STQ 合计 208） |

### 2.8 `qy_ooo_cm_t` — 提交组（每拍输出，**1172 bit**）

| 字段 | 位宽 | 说明 |
|---|---|---|
| `cm_num` | 3 | 0..6 |
| `cm_vld[6]` | 6 | 逐 lane 有效（必须从 lane0 连续） |
| `cm_pc[6]` | 384 | 逐 lane PC |
| `cm_insn[6]` | 192 | 逐 lane 编码 |
| `cm_len[6]` | 6 | 逐 lane 长度 |
| `cm_rd_we[6]` | 6 | 逐 lane 写回使能 |
| `cm_rd[6]` | 30 | 逐 lane 架构目的号 |
| `cm_wdata[6]` | 384 | 逐 lane 数据 |
| `cm_priv[6]` | 12 | 逐 lane 特权态（trace `o_retire_priv`） |
| `cm_exc[6]` | 6 | 逐 lane 异常（仅 lane0 可能为 1） |
| `cm_is_store[6]` | 6 | 逐 lane store（驱动 STQ 提交） |
| `cm_free_vld[12]` | 12 | 归 free list 的 ptag 使能（每 lane 至多 2） |
| `cm_free_ptag[12]` | 108 | 归还的 ptag |
| `cm_free_class[12]` | 24 | 每 lane 2 个归还 ptag 的 2 bit 类别（0=INT 1=FP 2=VEC）；freelist 直接消费，**单一真源** |
| `cm_fflags` | 5 | 本组 FP 标志（OR 合并后提交） |

### 2.9 枚举

```systemverilog
typedef enum logic [3:0] {
  CLS_ALU = 4'd0, CLS_BR = 4'd1, CLS_MUL = 4'd2, CLS_DIV = 4'd3,
  CLS_LD  = 4'd4, CLS_ST = 4'd5, CLS_CSR = 4'd6, CLS_FP = 4'd7,
  CLS_VEC = 4'd8, CLS_SER = 4'd9
} qy_ooo_cls_e;

typedef enum logic [2:0] {
  PORT_ALU0 = 3'd0, PORT_ALU1 = 3'd1, PORT_ALU2 = 3'd2, PORT_ALU3 = 3'd3,
  PORT_MD   = 3'd4, PORT_MEM0 = 3'd5, PORT_MEM1 = 3'd6
} qy_ooo_port_e;
```

### 2.10 类 → 队列 → 口映射

| `qy_ooo_cls_e` | 队列 | 口 | 深度 |
|---|---|---|---|
| `CLS_ALU` | `iq_alu` | `PORT_ALU0..3` | 24 |
| `CLS_BR` | `iq_alu` | `PORT_ALU0..3`（每口含 BRU） | 24（共用） |
| `CLS_MUL` / `CLS_DIV` | `iq_md` | `PORT_MD` | 8 |
| `CLS_LD` / `CLS_ST` | `iq_mem` | `PORT_MEM0/1` | 24 |
| `CLS_CSR` | `iq_alu` | `PORT_ALU3`（固定口，`is_aged`） | 共用 |
| `CLS_FP` | `iq_fp` | `PORT_MD`（W9.5 前不接） | 12 |
| `CLS_VEC` | `iq_vec` | `PORT_MD`（W9.5 前不接） | 8 |
| `CLS_SER` | `iq_alu` | `PORT_ALU3`（`is_aged` + 派发屏障） | 共用 |

---

## 3 模块端口表

> 所有模块隐含 `input logic clk, input logic rst_n`（下表不再重复）。位宽里的 `P_*` 指
> `openpif_ooo_params_pkg` 的参数名。**表中不含任何未决项**（每个端口的名字/方向/位宽/所属拍
> 都已定死）；未列字段一律走结构体。

### 3.1 `openpif_ooo_pcgen`（S1）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `redir_vld` | in | 1 | S1 | 重定向请求（来自 `rob`/`ex_alu`/`fetch`） |
| `redir_pc` | in | 64 | S1 | 重定向目标 |
| `redir_kind` | in | 2 | S1 | 0=执行级冲刷 1=前端修正 2=trap/xret 3=调试 |
| `redir_epoch` | in | 2 | S1 | 世代（随请求递增） |
| `ubtb_hit` | in | 2 | S1 | 两块的 uBTB 命中 |
| `ubtb_target` | in | 128 | S1 | 2 × 64 bit 目标 |
| `ras_top` | in | 64 | S1 | RAS 栈顶 |
| `ras_hit` | in | 2 | S1 | ret 命中 RAS |
| `fe_stall` | in | 1 | S1 | 冻结（L1I 满 / IB 满 / uTLB miss / LPM / halt） |
| `blk_pc` | out | 128 | S1 | 2 × 64 bit 块 PC（VA） |
| `blk_vld` | out | 2 | S1 | 块有效 |
| `blk_epoch` | out | 2 | S1 | 世代 |
| `fg_pc_next` | out | 64 | S1 | 组级顺序 PC（供 `fetch` 校验） |

**协议**：`blk_pc[0]` 恒为「下一个要取的 32B 块」，`blk_pc[1]` 由 `ubtb`/`ras` 决定；`fe_stall=1`
时 `blk_pc` 保持且 `blk_vld=0`。`redir_vld` 优先于一切预测（同拍覆盖 `blk_pc[0]`）。

### 3.2 `openpif_ooo_bpu_ubtb`（S1）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `s1_pc` | in | 128 | S1 | 2 × 块 PC |
| `s1_vld` | in | 2 | S1 | 查表有效 |
| `o_hit` | out | 2 | S1 | 命中（该块内有 taken 分支且目标已知） |
| `o_target` | out | 128 | S1 | 目标 |
| `o_br_type` | out | 6 | S1 | 2 × 3 bit 分支类型 |
| `upd_vld` | in | 1 | RT | 训练（提交时，1 条/拍） |
| `upd_pc` | in | 64 | RT | 分支 PC |
| `upd_target` | in | 64 | RT | 实际目标 |
| `upd_taken` | in | 1 | RT | 实际方向 |
| `upd_is_call` / `upd_is_ret` | in | 1 + 1 | RT | call/ret 标记 |
| `flush_epoch` | in | 2 | * | 冲刷世代（用于丢弃在飞训练） |

### 3.3 `openpif_ooo_bpu_btb`（S3）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `s3_pc` | in | 128 | S3 | 2 × 块 PC |
| `s3_vld` | in | 2 | S3 | 有效 |
| `o_hit` | out | 2 | S3 | 命中 |
| `o_target` | out | 128 | S3 | 目标 |
| `o_way` | out | 2 | S3 | 命中路 |
| `o_br_type` | out | 6 | S3 | 类型 |
| `o_idx` | out | 22 | S3 | 2 × 11 bit 索引（进 FTQ，训练回写用） |
| `upd_vld` / `upd_pc` / `upd_target` / `upd_taken` | in | 1/64/64/1 | RT | 提交时训练 |
| `upd_is_call` / `upd_is_ret` | in | 1 + 1 | RT | 同上 |
| `flush_epoch` | in | 2 | * | 世代 |

### 3.4 `openpif_ooo_bpu_tage`（S3）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `s3_pc` | in | 128 | S3 | 2 × 块 PC |
| `s3_ghr` | in | 128 | S3 | 全局历史（`fetch` 维护的投机历史） |
| `s3_vld` | in | 2 | S3 | 有效 |
| `o_taken` | out | 2 | S3 | 方向预测 |
| `o_conf` | out | 4 | S3 | 2 × 2 bit 置信度（SC 输入） |
| `o_alt_taken` | out | 2 | S3 | 次优预测（诊断） |
| `o_ind_hit` | out | 2 | S3 | ITTAGE 命中 |
| `o_ind_target` | out | 128 | S3 | 间接目标 |
| `upd_vld` | in | 1 | RT | 训练（1 条/拍） |
| `upd_pc` | in | 64 | RT | 分支 PC |
| `upd_taken` | in | 1 | RT | 实际方向 |
| `upd_ghr` | in | 128 | RT | 该分支的历史快照（按 `rob_fg_id` 回读 FTQ 的 `fg_ghr`） |
| `upd_ind_target` | in | 64 | RT | 间接目标（`jalr`/`ret`） |
| `upd_ind_vld` | in | 1 | RT | 是否为间接 |
| `spec_upd_vld` / `spec_upd_pc` / `spec_upd_taken` | in | 1/64/1 | S10 | 投机更新（误预测时立即纠正，`A-OOO-11`） |
| `flush_epoch` | in | 2 | * | 世代 |

### 3.5 `openpif_ooo_bpu_ras`（S1）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `push_vld` / `push_addr` | in | 1 / 64 | S6 | 译码识别 call（返回地址 = pc+len） |
| `pop_vld` | in | 1 | S6 | 识别 ret |
| `top` | out | 64 | S1 | 栈顶（`ret` 目标） |
| `sp` | out | 6 | S1 | 当前栈深（进 FTQ） |
| `restore_vld` / `restore_sp` | in | 1 / 6 | S1 | 冲刷时按 FTQ 的 `fg_ras_sp` 恢复 |
| `flush_epoch` | in | 2 | * | 世代 |

**协议**：`push`/`pop` 在 S6 发生，但**投机的**：`sp` 随组写进 FTQ（`fg_hit` 的旁路位 +
`cp_ras_sp`，见 `A-OOO-12`）；冲刷时用 `restore_sp` 回卷（不回放内容）。

### 3.6 `openpif_ooo_fetch`（S2–S4）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `blk_pc` / `blk_vld` / `blk_epoch` | in | 128/2/2 | S1 | 来自 `pcgen` |
| `l1i0_req_vld` / `l1i0_req_rdy` | out/in | 1/1 | S2 | 块 A 请求 |
| `l1i1_req_vld` / `l1i1_req_rdy` | out/in | 1/1 | S2 | 块 B 请求 |
| `l1i{0,1}_req_va` / `_pa` / `_way_pred` | out | 64/40/2 | S2 | 地址与路预测 |
| `l1i{0,1}_resp_vld` / `_rdy` | in/out | 1/1 | S3 | 数据返回 |
| `l1i{0,1}_resp_data` | in | 256 | S3 | 32B |
| `l1i{0,1}_resp_hit` / `_way` / `_err` | in | 1/2/2 | S3 | 命中/路/校验错 |
| `itlb_req_vld` / `_rdy` | out/in | 1/1 | S2 | I-uTLB 请求（每次 1 个 PC） |
| `itlb_req_va` / `_asid` / `_priv` | out | 64/16/2 | S2 | 请求字段 |
| `itlb_resp_vld` | in | 1 | S2 | 翻译结果 |
| `itlb_resp_pa` / `_exc` / `_cause` | in | 40/1/5 | S2 | PA/异常 |
| `btb_hit` / `btb_target` / `btb_way` / `btb_idx` / `btb_br_type` | in | 2/128/2/22/6 | S3 | BTB 结果 |
| `tage_taken` / `tage_conf` / `ind_hit` / `ind_target` | in | 2/4/2/128 | S3 | TAGE 结果 |
| `ras_top` / `ras_hit` | in | 64/2 | S1 | RAS |
| `fg_out_vld` / `fg_out_rdy` | out/in | 1/1 | S4 | 组交付（进 `dec`） |
| `fg_out` | out | `qy_ooo_fg_t` | S4 | 整组 624 bit；**跨模块传结构体一律写类型名**，禁止 `logic [N-1:0]` + `'()` 强转 |
| `ib_empty` / `ib_full` | out | 1/1 | S4 | 状态（探针 + 背压） |
| `fe_redir_vld` / `fe_redir_pc` | out | 1/64 | S3/S4 | 前端修正（给 `pcgen`） |
| `restore_vld` / `restore_pc` / `restore_epoch` | in | 1/64/2 | S1 | 全冲刷 |
| `lpm_stall` / `dbg_stall` | in | 1/1 | S1 | LPM / 调试冻结 |
| `fg_ras_sp` | out | 6 | S4 | 组的 RAS 深度（进 FTQ） |

**吞吐**：入 2×32B/拍；出 1 组（≤6 条）/拍。**背压**：`ib_full` 时停 S4 出组，但**不**停
S2/S3 的块入队（IB 有 32 项，吸收 2–4 拍抖动）。

### 3.7 `openpif_ooo_l1i`（S2–S3）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `fe{0,1}_req_vld` / `_rdy` | in/out | 1/1 | S2 | 两路独立请求 |
| `fe{0,1}_req_va` / `_pa` / `_way_pred` | in | 64/40/2 | S2 | 地址 |
| `fe{0,1}_resp_vld` / `_rdy` | out/in | 1/1 | S3 | 响应 |
| `fe{0,1}_resp_data` | out | 256 | S3 | 32B |
| `fe{0,1}_resp_hit` / `_way` / `_err` | out | 1/2/2 | S3 | 命中 |
| `l1i_l2_req_vld` / `_rdy` | out/in | 1/1 | * | 向 L2 申请（沿用现 `openpif_l1i` 端口名/形状） |
| `l1i_l2_req_pa` / `_op` | out | 40/2 | * | op：0=refill 1=prefetch |
| `l1i_l2_refill_vld` / `_data` / `_last` | in | 1/128/1 | * | 4 拍 × 128 bit |
| `l1i_dvm_inval_vld` / `_op` | in | 1/2 | * | DVM 失效 |
| `l1i_cacheop_vld` / `_rdy` / `_op` / `_va` / `_done` | in/out | 1/1/3/64/1 | RT | `fence.i` 全失效 |
| `l1i_cfg_ie` / `_iwpe` / `_ipld` | in | 1/1/1 | * | 配置（同现 `openpif_csr` 输出） |
| `l1i_err_vld` / `_way` / `_index` / `_ramid` / `_fatal` | out | 1/2/9/1/1 | * | ECC/Parity 上报（RAMID 0/1） |

### 3.8 `openpif_ooo_dec`（S5–S6）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `fg_in_vld` / `fg_in_rdy` | in/out | 1/1 | S5 | 组入 |
| `fg_in` | in | `qy_ooo_fg_t` | S5 | 同 `fg_out`；禁止截断/强转 |
| `uop_vld` | out | 6 | S6 | 6 lane 有效 |
| `uop_num` | out | 3 | S6 | 有效 lane 数 |
| `uop` | out | 6×360 | S6 | 6 × `qy_ooo_uop_t` |
| `dec_rdy` | in | 1 | S6 | 下游（`rat`）可接收 |
| `ras_push_vld` / `ras_push_addr` / `ras_pop_vld` | out | 1/64/1 | S6 | RAS 更新 |
| `dec_fence_type` | out | 2 | S6 | 屏障类（0=非屏障） |
| `dec_serial` | out | 1 | S6 | 本组含串行 uop（派发屏障） |
| `dec_exc_vld` | out | 1 | S6 | 组内异常（取指异常/非法） |

**协议**：`dec_rdy=0` 时 `fg_in` 保持（组不拆散）。组内出现串行 uop 时，只放行其**之前**的
lane（`uop_num` 截断），其余留在组内下拍重试（`mas_frontend.md` §4.1 同一规则）。

### 3.9 `openpif_ooo_rat`（S7）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `uop_in_vld` | in | 6 | S7 | 来自 `dec` |
| `uop_in` | in | 6×360 | S7 | 架构源/目的号已填，ptag 未定 |
| `uop_out` | out | 6×360 | S7 | ptag 已填（`uop_rd_ptag`/`uop_rs*_ptag`） |
| `rn_rdy` | out | 1 | S7 | 可接收本组（CP 池/ROB/水位全满足） |
| `rn_out` | out | 6×64 | S7 | 6 × `qy_ooo_rn_t` |
| `cp_alloc_vld` / `cp_alloc_id` | out | 1 / 6 | S7 | 本组建 checkpoint（**每个含分支或写寄存器的组**必建；id 只走 0..62，`6'h3F` 是 `CP_NONE` 哨兵） |
| `cp_free_vld` / `cp_free_id` | in | 1 / 6 | RT | **W9.2a 新增**：提交释放 checkpoint（来自 `rob` 的提交广播）。缺此口时 CP 池退化为 64 项滚动环，`cp_full_cnt` 稳态非 0，waves §2.8 的「≤1%」判据不成立。**W9.7**：`cp_free_id = 6'h3F`（`CP_NONE`）是**整池释放广播**语义（全冲刷时使用；63 从不是合法 id） |
| `cp_restore_vld` / `cp_restore_id` | in | 1 / 6 | S1 | 组边界回滚（1 拍恢复） |
| `rb_vld` / `rb_num` | in | 1 / 3 | S1 | 组内走查（1..6 条） |
| `rb_uop` | in | 6×360 | S1 | 走查回放的 uop（来自 `rob` 的只读口；W9.7 由 5 加宽到 6） |
| `rb_busy` | out | 1 | S7 | 走查期间停 S7 |
| `fl_alloc_vld` / `fl_alloc_class` / `fl_new_ptag` | out/in | 6 / 12 / 108 | S7 | 向 `freelist` 申请（12×9，低 6 lane 有效） |
| `fl_restore_head*` | out | 8+7+6 | S1 | 快照恢复时回卷 `freelist` 读指针 |
| `probe_ptag` / `probe_free` | in/out | 9/1 | * | 取证探针（不改功能） |

**回滚两类（对应 `architecture.md` §4.3）**：`cp_restore_*` = 组边界，1 拍；`rb_*` = 组内，
≤6 条、1–2 拍。两者**不并存**（同一拍只允许一个）。

**W9.7 修订（走查宽度 5 → 6，理由可机检）**：走查窗口必须是「以冲刷点结尾的**整个**
幸存组前缀」= `br` 自己 + 最多 5 条更老的同组 lane（组的最大宽度就是 6）。旧口径 5 条
在「冲刷点在 lane5 的 6 宽组」上会漏掉 lane0：①该 lane 的换名被组首快照抹掉；
②`rat` 的 `n_rb` 少 1 ⇒ `fl_restore_head = 快照 head + n_rb` 少跳过一项 ⇒ 最后一个
前缀 ptag 被判空闲并被再次分配（同一物理寄存器两个在飞写者）。实测 m1_boot t≈764
（组 rob123..128、br 在 lane5）命中，随后 `addi a0,a0,-1` 提交出 `0x80001047` ⇒ 循环
永不退出。

### 3.10 `openpif_ooo_freelist`（S7 / RT）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `alloc_vld` | in | 6 | S7 | 6 lane 申请 |
| `alloc_class` | in | 12 | S7 | 每 lane 2 bit 类别 |
| `alloc_ptag` | out | 108 | S7 | 12 × 9 bit（骨架宽度；W9 只用低 6 lane，高 6 lane 预留给将来的拆分，见 A-OOO-30） |
| `alloc_ok` | out | 1 | S7 | 余量 ≥ `FL_LOW_WMK` |
| `free_vld` | in | 12 | RT | 退休归还（每 lane 至多 2） |
| `free_ptag` | in | 108 | RT | 12 × 9 |
| `free_class` | in | 24 | RT | 12 × 2 |
| `restore_vld` | in | 1 | S1 | 快照恢复 |
| `restore_head_int` / `_fp` / `_vec` | in | 8/7/6 | S1 | 回卷读指针 |
| `cnt_int` / `cnt_fp` / `cnt_vec` | out | 8/7/6 | * | 当前空闲数（探针 + 水位） |
| `empty` / `low` | out | 1/1 | * | 空 / 低于水位 |

**单一不变量（机检 `A-OOO-06`）**：`cnt_* + 在飞已分配数 ≡ PRF_*_N`，由
`utils/ooo_gate.sh` 的 `freelist_conservation` 断言（仿真期 `$fatal`）。

### 3.11 `openpif_ooo_disp`（S8）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `uop_in_vld` / `uop_in` | in | 6 / 6×360 | S8 | 来自 `rat` |
| `disp_rdy` | out | 1 | S8 | 可接收（所有目标队列都有空位） |
| `iq_push_vld[5]` | out | 5 | S8 | 5 个队列的入队请求（**队列级** 1 bit）；top 展开到 lane 时 MUST 与 `iq_push_uop[q][i].uop_vld` 相与，禁止 `{DISPATCH_W{queue_vld}}` 直铺（IQ 的 `push_vld` 是 per-lane，直铺会把 6 条都当有效、多分槽并推入垃圾 lane） |
| `iq_push_rdy[5]` | in | 5 | S8 | 各队列可接收——**仅观测**（喂 `probe_rdy_disagree_cnt`）。MUST NOT 用于 `accept_ok`：它依赖 `push_vld`（= 内容），接回门控会重演「队列满时其它队列已收、重试重复入队」并形成 vld↔rdy 组合环 |
| `iq_push_uop[5]` | out | `qy_ooo_uop_t [5][DISPATCH_W]` | S8 | 每队列 ≤6 条（按 lane 压缩后）；非本队列 lane 的 `uop_vld=0` |
| `ldq_alloc_vld` | out | 2 | S8 | load 分配（≤2/拍）——MUST 与 `iq_push_vld` 同门控（`accept_ok`），否则 LSQ 槽泄漏 |
| `stq_alloc_vld` | out | 2 | S8 | store 分配（≤2/拍） |
| `ldq_alloc_idx` / `stq_alloc_idx` | in | 12 / 10 | S8 | 返回槽号（load 写回 `uop_mem_idx[5:0]`，store 写低 5 bit） |
| `lsq_room` | in | 6+6 | S8 | **容量口径**（W9.2a+）：`{ldq_room, stq_room}`，寄存器态余量；`disp` 用 `need<=room` 判整组可否派发 |
| `iq_push_room` | in | `[IQ_CLASSES][clog2(IQ_ALU_DEPTH+1)]` | S8 | 各 IQ 的**寄存器态**余量（零扩展到统一宽度） |
| `lsq_full` | in | 2 | S8 | `{ldq_full, stq_full}`——**仅观测**，MUST NOT 用于 `accept_ok`（容量判据只用 `lsq_room`）；W9.4 后可删 |
| `ser_barrier` | in | 1 | S8 | 前序串行 uop 未完成 → **整组停**（含访存 lane 也不做部分放行；§4.3） |

**W9.2a 增补（mem 密度）**：一组最多 6 条 LD/ST，而 LSQ 分配口 2/类/拍 ⇒ `disp` MUST 把
mem 条数 >2 的组**按 2 条/拍拆成多拍派发**（组内顺序与组边界不变，`disp_rdy` 拉到 0 等待；
`probe_lsq_over_cnt` 只作为异常取证，正常运行时必须为 0）。串行屏障（`ser_barrier`）含访存 lane 时
**整组停**（不做「只放行非访存 lane」的部分放行）。`alloc_ptag`/`fl_alloc_ptag` 用低 6 lane；
FP FMA 的第三源由 `rat` 从 `uop_insn[31:27]` 取架构号并换名，写 `uop_rs3_ptag`（`uop_t` 不加 rs3 架构字段）。

**协议**：`disp_rdy=0` 时 `rat` 侧整组停（S7 就是全核唯一 stall 点）。队列按类满时**整组停**，
不拆组 —— 拆组会破坏「组内异常只记最老」的精确边界。

### 3.12 `openpif_ooo_iq`（S8 入 / S9 出；5 实例）

参数：`N_ENT`、`N_PUSH`、`N_PORT`、`P_PORT_ID[3]`（该实例服务的口号）。

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `push_vld` | in | `N_PUSH` | S8 | 入队（每 lane 独立） |
| `push_uop` | in | `qy_ooo_uop_t [N_PUSH]` | S8 | 类型化，禁止裸位宽 |
| `push_rdy` | out | `N_PUSH` | S8 | 有空位 |
| `pop_vld` | out | `N_PORT` | S9 | 每口「有可发射项」 |
| `pop_iqe` | out | `N_PORT×288` | S9 | 被选项的 `qy_ooo_iqe_t` |
| `pop_rdy` | in | `N_PORT` | S9 | `iss` 接纳（同拍发射成功） |
| `cand_vld` | out | `N_PORT×3` | S9 | 每口 3 个候选（`iss` 用它避免两口选同项） |
| `cand_iqe` | out | `N_PORT×3×288` | S9 | 候选项 |
| `cand_idx` | out | `N_PORT×3×8` | S9 | 候选槽号（`iss` 回送 `issued` 掩码） |
| `pop_idx` | in | `N_PORT×8` | S9 | 最终选中的槽号（弹队） |
| `wake_vld` | in | 8 | S11 | 8 路唤醒广播：`{4×ALU, MD, 2×MEM, 1 备用}`；每路带 ptag，bitmap 语义（同拍多条完成不得漏唤醒） |
| `push_room` | out | `clog2(N_ENT+1)` | * | **寄存器态**空位数（`N_ENT-occ`）：disp 在拉高 `push_vld` 前判 `need[q] <= push_room[q]`，不依赖 `push_vld/rdy`（否则 vld↔rdy 环） |
| `wake_ptag` | in | 72 | S11 | 8 路 × 9 bit | 2 × 9 bit |
| `flush_vld` | in | 1 | * | 冲刷（清全部） |
| `empty` / `full` | out | 1/1 | * | 状态探针 |

**协议**：`pop_vld`/`cand_vld` 是**组合**输出（S9 内完成选择），`pop_idx` 回送同拍生效；
`is_aged=1` 的项只在 `aged_ok`（`rob` 给的「已到 ROB 头」）为 1 时才出现在候选里。

### 3.13 `openpif_ooo_iss`（S9）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `cand_vld` | in | 7×3 | S9 | 7 口 × 3 候选 |
| `cand_iqe` | in | 7×3×288 | S9 | 候选项 |
| `cand_idx` | in | 7×3×8 | S9 | 候选槽 |
| `pop_idx` | out | 7×8 | S9 | 每口选中槽号（0xFF = 本口不发射） |
| `iss_vld` | out | 7 | S9 | 本拍发射有效 |
| `iss_uop` | out | 7×296 | S9 | 发往执行单元的 uop |
| `prf_rptag` | out | 28×9 | S9 | 28 个读口地址（映射见 §3.16） |
| `prf_raddr_vld` | out | 28 | S9 | 读口有效 |
| `ex2rf_sel` | in | 7 | S10 | 该口是否有 `ex2rf` 旁路可用 |
| `ex2rf_data` | in | 7×64 | S10 | 旁路数据 |
| `aged_ok` | in | 7 | S9 | `is_aged` 项的放行条件（来自 `rob` 的 head 比较） |
| `flush_vld` | in | 1 | * | 冲刷 |

**同拍可见性（关键）**：`iss_uop`/`prf_rptag`/`pop_idx` 全部在 S9 同拍有效；`cand_*` 是 S9 的
组合输入，不是寄存值。**两口不得选同一项**：`iss` 用一张 7×8 的 `issued` 掩码在 S9 内解决，
跨口优先级固定（`ALU0 < ALU1 < ALU2 < ALU3 < MD < MEM0 < MEM1`）。

### 3.14 `openpif_ooo_ex_alu`（4 实例，S10–S11）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `iss_vld` / `iss_uop` | in | 1/296 | S10 | 发射 |
| `src1` / `src2` | in | 64/64 | S10 | PRF 数据或 `ex2rf` 旁路 |
| `br_src1` / `br_src2` | in | 64/64 | S10 | **分支专用读口**的数据 |
| `ex2rf_vld` / `ex2rf_data` | out | 1/64 | S10 | 结果直送（下一条同口 uop 用） |
| `redir_vld` / `redir_pc` / `redir_epoch` | out | 1/64/2 | S10 | 误预测重定向（`jal` 也可能在 S7 由 `dec` 产生） |
| `redir_taken` | out | 1 | S10 | 实际方向（探针/训练） |
| `wb_vld` / `wb_ptag` / `wb_data` | out | 1/9/64 | S11 | 写 PRF |
| `wb_rob_idx` / `wb_seq` | out | 8/12 | S11 | 完成标记 |
| `wb_exc` / `wb_cause` / `wb_tval` | out | 1/5/64 | S11 | 执行期异常 |
| `wb_epoch` | out | 2 | S11 | 世代（丢弃被冲刷的写） |

### 3.15 `openpif_ooo_ex_md`（S11）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `iss_vld` / `iss_uop` | in | 1/296 | S10 | 发射 |
| `src1` / `src2` | in | 64/64 | S10 | 操作数 |
| `mul_busy` / `div_busy` | out | 1/1 | * | 口忙（`iss` 用于候选过滤） |
| `wb_vld` / `wb_ptag` / `wb_data` | out | 1/9/64 | S11 | 写回（DIV 完成后单拍） |
| `wb_rob_idx` / `wb_seq` / `wb_epoch` | out | 8/12/2 | S11 | 完成标记 |
| `done_bcast_vld` / `done_bcast_ptag` | out | 1/9 | S11 | 多周期完成广播（唤醒用，`mas_backend.md` §0.3 同义） |

### 3.16 `openpif_ooo_prf`（S10 读 / S11-S12 写）

参数：`NWR=10`，`NRD=28`。

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `wr_vld` | in | 10 | S11 | 写使能（9 用 + 1 预留） |
| `wr_ptag` | in | 90 | S11 | 10 × 9 |
| `wr_data` | in | 640 | S11 | 10 × 64 |
| `wr_epoch` | in | 10×2 | S11 | 逐口世代（不匹配即丢，`A-OOO-09`） |
| `rd_vld` | in | 28 | S9 | 读口有效 |
| `rd_ptag` | in | 252 | S9 | 28 × 9 |
| `rd_data` | out | 1792 | S10 | 28 × 64（S9 发地址、S10 出数据） |
| `cfg_we` / `cfg_ptag` / `cfg_data` | in | 1/9/64 | * | 调试/调试器直写（DM 抽象命令用） |

**读口分配（28 个，固定映射，不得改）**：

| 口 | 用途 |
|---|---|
| 0..7 | `ALU0..3` 的 `rs1/rs2`（每口 2 个） |
| 8..15 | `ALU0..3` 的**分支专用** `br_rs1/br_rs2` |
| 16..19 | `MEM0/1` 的 `base/rs2`（每口 2 个） |
| 20..21 | `MD` 的 `rs1/rs2` |
| 22..24 | `FP` 的 `rs1/rs2/rs3` |
| 25..27 | `VEC` 的 `rs1/rs2/rs3` |

**实现方式**：4 bank（按 `ptag[1:0]`）× 每 bank 7 读口 + 4→1 交叉开关（每源一路）。
`WR_N=10` 对应 `{ALU0..3, MD, MEM0, MEM1(load 返回), FP, VEC, 预留}`。

### 3.17 `openpif_ooo_rob`（RT）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `alloc_vld` / `alloc_num` | in | 6/3 | S7 | 分配（与 `rat` 同拍） |
| `alloc_uop` | in | `qy_ooo_uop_t [DISPATCH_W]` | S7 | **W9.2b 新增**：分配载荷（`rat.uop_out`，ptag 已填）。ROB 按字段摊平存储；缺此口时提交组只能出 0，`m1_boot` 不可能过 |
| `alloc_old_ptag` | in | `[DISPATCH_W][PTAG_W]` | S7 | 被替换的旧 ptag（来自 `rat.rn_out[i].rn_old_ptag`）；`uop_t` 里没有该字段，走查/归还都要它 |
| `alloc_rob_idx` / `alloc_seq` | out | 6×8 / 6×12 | S7 | 返回项号/序（逐 lane） |
| `rob_alloc_base` / `seq_alloc_base` | out | 8 / 12 | S7 | **W9.2b 新增**：本拍分配组第 0 条的项号/序号（顶层用它给 `uop_rob_idx`/`uop_seq` 灌值，与上一行同源同拍） |
| `alloc_ok` | out | 1 | S7 | **原子性许可**（寄存器态 `ROB_DEPTH - cnt >= alloc_num`）。顶层 MUST 并入 `dec_rdy`：否则空间不足时 ROB 静默丢弃组内后续 lane，而顶层仍按 `base+lane` 灌项号 ⇒ 孤儿项，提交读错 pc/insn |
| `alloc_fg_id` | in | 6×6 | S7 | 组号 |
| `cp_alloc_vld` / `cp_alloc_id` | in | 1 / 6 | S7 | **W9.2b 新增**：本组建 checkpoint（接 `rat.cp_alloc_*`）。ROB 项内不存 cp，按组释放需要它 |
| `cp_free_vld` / `cp_free_id` | out | 1 / 6 | RT | **W9.2b 新增**：cp 释放（CP 池待释放位图最低位优先，1 条/拍，多组同退不丢）；组内最后一条提交时释放。**W9.7**：trap/中断/外部冲刷（ROB 全清）拍发一次 `cp_free_id = CP_NONE` 的整池释放广播，否则被杀组的 cp 永久占槽 |
| `trap_vld` / `trap_cause` / `trap_tval` / `trap_pc` | out | 1 / 5 / 64 / 64 | RT | **W9.2b 新增**：异常/中断 trap 出口（给 `csr_bridge`） |
| `ext_flush_vld` / `ext_flush_pc` | in | 1 / 64 | RT | **W9.2b 新增**：外部冲刷源（调试/`fence.i`/DVM 等非自生事件） |
| `wb_vld` / `wb_rob_idx` / `wb_seq` | in | 6/6×8/6×12 | S11 | 执行完成（6 条/拍） |
| `wb_exc` / `wb_cause` / `wb_tval` | in | 6/6×5/6×64 | S11 | 执行期异常 |
| `wb_data` | in | 6×64 | S11 | 结果 |
| `br_upd_vld` / `br_upd_idx` / `br_upd_taken` / `br_upd_target` | in | 6/6×8/6/6×64 | S10 | 分支实际结果（S10 就到，不等提交） |
| `cm` | out | 1172 | RT | `qy_ooo_cm_t`（提交组） |
| `cm_rdy` | in | 1 | RT | 下游（CSR 写/STQ/WBUF）已接受本拍提交 |
| `flush_vld` / `flush_fg_id` / `flush_epoch` | out | 1/6/2 | S10 | 全冲刷（执行级误预测/trap/xret） |
| `cp_id_of_flush` | out | 6 | S10 | 冲刷点对应的 checkpoint（给 `rat`） |
| `rb_vld` / `rb_num` / `rb_uop` | out | 1/3/6×360 | S1 | 组内走查（给 `rat`；W9.7 由 5 加宽到 6） |
| `head_pc` / `head_rob_idx` / `head_vld` | out | 64/8/1 | S10 | 供 `issued_aged` 判定 |
| `aged_ok` | out | 7 | S9 | 每个 `is_aged` 候选的「已到 head」 |
| `intr_vld` / `intr_cause` | in | 1/64 | RT | 中断待决（来自 `csr_bridge`） |
| `intr_ack` | out | 1 | RT | 中断已接管（清待决） |
| `trace_*` | out | 见 §3.18 | RT | 重放队列出口（外部观测口） |
| `probe_*` | out | 多样 | * | `rob_cnt`/`commit_cnt`/`stall_cnt` 等探针 |
| `flush_epoch` | out | 2 | * | 世代广播 |

**提交不变式**：`cm_vld` 必须从 lane0 连续；`cm_num ≤ COMMIT_W`；出现 `cm_exc[0]` 时
`cm_num=0`（异常项不提交，走 trap 路径）。

### 3.18 trace 重放队列（在 `openpif_ooo_rob` 内，出口对接外部观测口）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `trc_in_vld` / `trc_in` | in | 1/1172 | RT | 提交组入队（16 项 FIFO） |
| `trc_out_vld` / `trc_out_rdy` | out/in | 1/1 | RT | 出口（≤3 条/拍） |
| `trc_out_num` | out | 2 | RT | 0..3 |
| `trc_out_pc` / `_insn` / `_len` | out | 3×64 / 3×32 / 3 | RT | 送 `o_retire_grp_*` / `o_pad_retire*` |
| `trc_out_rd_we` / `_rd` / `_wdata` | out | 3 / 15 / 192 | RT | 同上 |
| `trc_out_priv` / `_has_rd` | out | 6 / 3 | RT | 同上 |
| `trc_out_vld` | out | 1 | RT | 单条口（`o_retire_vld`）= `trc_out_num>0` |

**恰好一次**：每条退休指令在 `trc_out` 出现且仅出现一次，顺序不变。`o_retire_num` =
`min(trc_out_num, 3)`（位宽锁死 2 bit）。

### 3.19 `openpif_ooo_lsq`（S8–S12）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `ldq_alloc_vld` / `_idx` | in/out | 2/12 | S8 | load 分配 |
| `stq_alloc_vld` / `_idx` | in/out | 2/10 | S8 | store 分配 |
| `stq_data_we` / `_idx` / `_data` | in | 2/10/128 | S11 | store 数据收集（执行级写入） |
| `ldq_free_vld` / `_idx` | in | 2/12 | RT | 提交后释放 |
| `stq_commit_vld` / `_idx` | in | 2/10 | RT | 提交（push WBUF） |
| `mem0_iss_vld` / `mem0_iss_uop` / `mem0_src_base` / `mem0_src_data` | in | 1/296/64/64 | S10 | MEM0 发射 |
| `mem1_*` | in | 同上 | S10 | MEM1 发射 |
| `lsq0_req_vld` / `_rdy` | out/in | 1/1 | S11 | L1D 读口 0 |
| `lsq1_req_vld` / `_rdy` | out/in | 1/1 | S11 | L1D 读口 1 |
| `lsq{0,1}_req_pa` / `_size` / `_attr` / `_id` | out | 40/3/4/7 | S11 | 请求字段（`id` = LDQ 槽 + 1 个 replay 位） |
| `lsq{0,1}_resp_vld` / `_data` / `_err` / `_id` | in | 1/128/2/7 | S12 | 响应 |
| `wb_vld` / `wb_ptag` / `wb_data` / `wb_rob_idx` / `wb_seq` | out | 2/18/2×64/16/24 | S12 | load 写回 |
| `wb_exc` / `wb_cause` / `wb_tval` | out | 2/10/128 | S12 | 访存异常 |
| `stb_push_vld` / `_pa` / `_data` / `_size` / `_attr` | out | 1/40/64/3/4 | RT | 提交 push WBUF |
| `stb_rdy` | in | 1 | RT | WBUF 可接收 |
| `drain_req` | in | 1 | RT | 异常/屏障前排空 |
| `idle` | out | 1 | * | 无在途访存（`sfence`/`fence` 判据） |
| `atomic_busy` | out | 1 | * | AMO/LR/SC 单飞占用 |
| `ldq_room` / `stq_room` | out | 6 / 6 | * | **剩余空位**（`LDQ_DEPTH - 在用量` / `STQ_DEPTH - 在用量`；原子单飞期 `stq_room` 再减 1，下溢钳 0）。`disp` 据此判满：某拍 `ldq_alloc_vld` 条数 ≤ `ldq_room` 时 LSQ **必须**全部受理（不得静默丢弃）。W9.4 前名为 `lsq_full[1:0]`（top 侧预留线），方向相反、宽度加 1 位 |
| `flush_vld` / `flush_seq` | in | 1/12 | S10 | 冲刷界（比该 `seq` 年轻的项丢弃） |
| `dtlb_req_vld[2]` / `dtlb_req_va[2]` | out | 2 / 128 | S11 | D 侧翻译请求（每拍 2 条） |
| `dtlb_resp_vld[2]` / `dtlb_resp_pa[2]` | in | 2 / 80 | S11 | 翻译响应（PA 有效随 `vld`） |
| `dtlb_resp_flt[2]` / `dtlb_resp_cause[2]` | in | 2 / 10 | S11 | 页错误与 cause（12/13/15） |

**吞吐**：2 load + 2 store 发射/拍；L1D 访问 2 读 + 1 写/拍；store 提交 push 1/拍（可配 2）。

### 3.20 `openpif_ooo_dcache`（S11–S12）

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `ld0_req_vld` / `_rdy` / `ld0_pa` / `_size` / `_attr` / `_id` | in/out | 1/1/40/3/4/7 | S11 | load 口 0（3 级流水） |
| `ld1_*` | in/out | 同上 | S11 | load 口 1 |
| `ld{0,1}_resp_vld` / `_data` / `_err` / `_id` | out | 1/128/2/7 | S12 | 响应（+2 拍后到，见 §3.19） |
| `st_req_vld` / `_rdy` / `_pa` / `_data` / `_size` / `_attr` | in/out | 1/1/40/64/3/4 | RT | WBUF drain（1/拍，可配 2） |
| `st_resp_done` | out | 1 | RT | 写完成（释放 WBUF 项） |
| `mshr_full` | out | 1 | * | MSHR 满（背压 `iq_mem`） |
| `wbuf_full` | out | 1 | * | WBUF 满（背压提交 push） |
| `l1d_l2_req_vld` / `_rdy` | out/in | 2/2 | * | L2 请求（沿用现 `openpif_l1d` 形状：2 bank） |
| `l1d_l2_req_pa` / `_type` / `_wdata` / `_wstrb` / `_pid` | out | 80/6/256/32/6 | * | 同上 |
| `l1d_l2_rsp_valid` / `_rdata` / `_last` / `_state` / `_err` | in | 2/256/2/4/2 | * | 同上（无 ready，回填拍必收） |
| `l1d_ciu_snoop_req_vld` / `_rdy` / `_addr` / `_type` | in/out | 1/1/40/2 | * | MESI 监听（与现 `openpif_l1d` 同名同宽） |
| `l1d_ciu_snoop_rsp_*` / `_data_*` | out | 同上 | * | 同上 |
| `cacheop_req_vld` / `_op` / `_addr` / `_rdy` / `_done` | in/out | 1/4/40/1/1 | RT | CMO/`fence.i` |
| `l1d_cfg_de` / `_wa` / `_amr` / `_ecc_en` | in | 1/1/1/1 | * | 配置 |
| `l1d_err_vld` / `_way` / `_index` / `_ramid` / `_pa` | out | 1/2/9/3/40 | * | ECC 上报（RAMID 2/3） |
| `l1d_pf_req_*` | in/out | 见现 `openpif_l1d` | * | 预取（沿用原形状） |

**3 级流水**：`A`（tag + 路预测）→ `B`（data 读）→ `C`（ECC + 字节旋转）。同 bank 冲突
（`ld0_pa[5]==ld1_pa[5]` 且不同行）时，`ld1` 的 `_rdy` 拉低 1 拍（replay）。

### 3.21 `openpif_ooo_csr_bridge`（RT）

> **W9.5a 实装版（2026-11-18）**。相对 W9.0c 冻结表的差异只有两类：`csr_op_uop` 方向
> out→**in**；补 9 个输入 + 5 个输出（原因见「接线规则」与各行的说明）。冻结的既有端口
> 名与位宽一字未改。

| 信号 | 方向 | 位宽 | 拍 | 说明 |
|---|---|---|---|---|
| `csr_op_req_vld` / `_rdy` | out/in | 1/1 | S11 | 本模块出「本拍可接收一条串行 uop」（ALU3 的 issue 许可）；`_rdy` 由 `iss` 报「本拍 aged 口有 CSR/SER uop」并同拍给负载 |
| `csr_op_uop` | in | 296 | S11 | 被放行的 CSR/SER uop（W9.5a 修正方向：它只能从发射级流入） |
| `csr_op_src1` / `csr_op_src2` | in | 64/64 | S11 | rs1/rs2 值：CSR 写数据、`sfence.vma` 的 VA/ASID（`uop_imm[11:0]` 已被 CSR 地址占用） |
| `csr_addr` / `csr_wdata` / `csr_wen` / `csr_is_write` | out | 12/64/1/1 | S11 | **直连 `openpif_csr` 同名端口**（`i_csr_addr` 等）；`csr_wen` 已与 `csr_illegal` 相与 |
| `csr_rdata` / `csr_illegal` | in | 64/1 | S11 | 读值与非法（CSRRS/CSRRC 的写数据依赖读值） |
| `rob_trap_vld` / `rob_trap_cause` / `rob_trap_tval` / `rob_trap_pc` | in | 1/5/64/64 | RT | ROB 的同步异常出口（§3.17 的 `trap_*`） |
| `rob_head_vld` / `rob_head_pc` | in | 1/64 | RT | 中断在 head 边界接管：`mepc` = head 的 PC（该指令不退休、返回后重执行） |
| `trap_vld` / `trap_pc` / `trap_cause` / `trap_tval` | out | 1/64/64/64 | RT | 直连 `openpif_csr` 的 trap 进入（`i_trap_*`）；cause bit63=1 表中断 |
| `trap_vector` | in | 64 | RT | 返回向量（`o_trap_vector`），用于 `redir_pc` |
| `mret_vld` / `sret_vld` / `xret_pc` | out/in | 1/1/64 | RT | `openpif_csr` 的 xret 端口（接法见「接线规则」2） |
| `redir_vld` / `redir_pc` / `redir_flush_all` | out | 1/64/1 | RT | 串行点重定向：trap/中断给 `trap_vector`（`flush_all=1`）；xret/CSR 写/fence.i/sfence 给 `xret_pc`/`pc+len`（`=0`，保留 head） |
| `ser_exc_vld` / `ser_exc_cause` | out | 1/5 | RT | mret/sret/wfi/sfence.vma 特权级非法（cause=2），与 `csr_op_uop` 同拍 |
| `irq_pending` | in | 1 | RT | `mip & mie & 使能`（CSR 块算出，= `o_intr_vld`） |
| `irq_cause` | in | 64 | RT | 中断 cause（bit63=1，= `o_intr_cause`） |
| `intr_vld` / `intr_ack` | out/in | 1/1 | RT | 与 `rob` 的中断握手 |
| `fence_vld` / `fence_type` / `fence_done` | out/in | 1/2/1 | RT | `fence/fence.i/sfence` 提交（接 `lsu`/`l1i`/`mmu`）；`fence_vld` 为电平，保持到 `fence_done` |
| `mmu_flush_vld` / `_asid` / `_va` | out | 1/16/64 | RT | `sfence.vma` → `openpif_mmu` |
| `priv` / `mstatus` / `satp` | in | 2/64/64 | * | `openpif_csr` 输出；`priv`/`mstatus` 供串行指令的特权级与 TSR/TW/TVM 门控，`satp` 保留未用（见 spec-gap 3） |
| `trigger_probe_*` | out | 3/192 | RT | 恒 0（见 spec-gap 1） |
| `pmu_evt` | out | 64 | * | 事件位：[0]CSR 访问 [1]trap 进入 [2]中断 ack [3]xret [4]fence issue [5]fence done [6]sfence [7]wfi 进入 [8]wfi 唤醒 |
| `wfi_stall` | out | 1 | * | `wfi` 冻结 S1–S4（接 `lpm_stall`），`irq_pending` 唤醒 |

**协议**：本模块**不含任何特权语义**，只做时序适配；CSR 读写、非法判定、委托与
`mepc`/`mcause`/`mtval`/`mstatus` 搬移全部由 `openpif_csr` 完成。「头部执行」由 `aged_ok`
保证（`rob` 输出），`csr_bridge` 不自建年龄判断。唯一例外是 mret/sret/wfi/sfence.vma 的
**特权级门控**（`priv` 与 `mstatus.TSR/TW/TVM`）——`openpif_csr` 的 xret 端口没有这个检查，
不在这里挡就无人挡。

**接线规则（顶层 MUST，W9.5a 实装约束）**：

1. `csr_op_req_vld` 是 ALU3 串行口（`CLS_CSR`/`CLS_SER`）的 **issue 许可**：只有它为 1 的拍
   才允许弹出该 uop（否则 `fire` 丢指令）。`csr_op_rdy` 由 `iss` 在该拍给出「有 aged 串行
   uop」且负载同拍有效；传输 = `req_vld && rdy`。
2. `openpif_csr.i_xret_en = mret_vld | sret_vld`、`i_xret_sret = sret_vld`。只接 `mret_vld`
   会让 `sret` 完全失效（`openpif_csr` 只有「有 xret」+「是不是 sret」两个口）。
3. 本片尚无 fence 消费者时 `fence_done` MUST 常 1（否则 fence 永久占住串行口）；W9.5b 接入后
   改为「LSU/L1I/MMU 均已排空」的与门。
4. `redir_flush_all=0` 必须实现为「保留 ROB head、只杀更年轻」（`br_upd` 型），**不得**复用
   `ext_flush`（全清会把 CSR/xret 项自己丢掉 ⇒ 不退休、架构计数与 trace 少一条）。
   同一拍若 `fire` 与 `intr_ack` 相撞，模块已用 `!csr_op_rdy` 互斥，顶层无需再处理。
5. `ser_exc_vld/ser_exc_cause` 应并进该 uop 的 ROB 写回异常位（同拍、同 `rob_idx`），走统一的
   `rob.trap_*` → `trap_*` 通路；本模块不自行发 trap（否则会与该 uop 的提交竞争）。

**spec-gap（本片不实现，已登记）**：

1. `trigger_probe_vld/pc` 恒 0：冻结表把它放在本模块，但模块拿不到「最多 3 条/拍」的提交组
   PC；触发器比较仍由 `openpif_trigger` 侧（W9.5b / top）完成，不用假数据填。
2. ECALL/EBREAK 的 cause 依赖执行时 priv（U=8/S=9/M=11）与 `mstatus.TW`，译码只能给
   `SER_ECALL`；冻结表没有「执行级上报异常」的口 ⇒ 该异常由 EX/ROB 侧打 ROB 异常位（与
   `ser_exc` 同型），本片不产生。
3. `satp` 保留未中继：MMU 配置从 `openpif_csr.o_mmu_satp` 直连，本模块不引入第二级组合延迟。

---

## 4 外部端口契约（`openpif_core_ooo`）

### 4.1 声明

> **`openpif_core_ooo` 的外部端口 = `openpif_core` 逐条克隆**：端口名、方向、位宽表达式（含
> `openpif_params_pkg::PA_W`/`RETIRE_W` 等包引用）、声明顺序、参数表（16 个，名字与默认值）
> 全部逐条一致。任何一条不一致 ⇒ 该切片判不通过。

已核实的基线（2026-11-18，`rtl/core/openpif_core.sv`）：

| 项 | 值 |
|---|---|
| 端口总数 | **199**（`output` 105 / `input` 94） |
| 参数个数 | **16**：`RESET_PC`、`USE_RTL_PIC`、`PIC_MTIME_INTERNAL`、`HART_ID_W`、`DBG_TRIG_TO_DEBUG`、`SHARED_L2`、`DVM_EN`、`TEE_PAD_EN`、`NO_RETIRE_PORT_EN`、`IF_BLK_BUF_EN`、`L1I_REFILL_DEPTH`、`L1I_DUAL_BEAT`、`ICG_EN`、`LLP_SPLIT_EN`、`LLP_BASE_ADDR`、`LLP_BASE_MASK` |
| 外部端口组 | LLP 客户端（19）/ clk,rst_n / DFT pads（12）/ hart id / imem（5）/ dmem（7）/ mtime / 6 路中断 / LPM（5）/ L2 ECC irq + 6 输入 / priv / retire 单条（9）/ retire 组（6）/ pad 观测（5）/ TEE pad（3）/ zoneid+par（2）/ DM（21）/ 一致性面（8）/ CMO（6）/ store 观测（2+1）/ AMO（4）/ LR-SC（4）/ DVM（7）/ 共享 L2 CIU（13）/ PIC APB（9）/ 协处理器（20） |

**三个取指遗留参数的处理（`IF_BLK_BUF_EN`、`L1I_REFILL_DEPTH`、`L1I_DUAL_BEAT`）**：新核
**声明同名同默认值**，但语义上恒为「已内建」（新前端本来就是流水化多块在飞、双拍 refill）
⇒ 无论取何值都不改变行为。此约定登记为 `A-OOO-02`，机检只比对声明，不比对行为。

### 4.2 机检方法

**工具现状（VERIFIED，2026-11-18）**：本机 Verilator **5.054** 已移除 `--xml-only`/`--xml-output`
（实测 `%Error: Invalid option`）；取代者 `--json-only` 的 AST dump **不含端口位宽**。唯一同时给出
「elaborated 位宽 + 方向」的稳定产物是 `verilator --cc` 生成的 `V<top>.h`（`VL_IN*/VL_OUT*` 的
`(high, low)` 即最终位宽，packed 多维会被展平）。因此主判据按通道 1 实现，通道 2 作为独立交叉核对。

**通道 1（主判据，已落地）**：`utils/ooo_port_check.py`（W9.0c）。

```bash
uv run --no-project python utils/ooo_port_check.py            # rc=0 通过；1 有差异；2 工具失败
uv run --no-project python utils/ooo_port_check.py --verbose  # 逐端口打印
```

做法：对两个 top 各跑一次 `verilator --cc`（只生成 `V<top>.h`，不编译 C++，秒级），解析出
`(name, dir, width)` 集合后逐条比对。判据：**端口集合完全相同，且每个端口的方向与位宽都相同**。

**通道 2（交叉核对，纯文本零依赖）**：把两个模块的 ANSI 端口列表归一化成
`(dir, width_expr, name)` 三元组序列，同时比对参数表 `(name, type, default)`。它不依赖 Verilator，
用于在通道 1 报错时快速定位「是哪一条声明写错了」：

```python
 #  shebang 略（文件首行 #!/usr/bin/env python3）
 #  utils/ooo_port_textdiff.py —— 通道 2 的规范实现（与通道 1 交叉核对，不入主判据）
import re, sys
R = re.compile(r'^(input|output|inout)\s+(?:logic|wire|reg)?\s*'
               r'((?:\[[^\]]*\]\s*)*)([A-Za-z_]\w*)$')

def ports(path, mod):
    s = open(path).read()
    i = s.index('module ' + mod)
    j = s.index('\n) (', i) + 4
    k = s.index('\n);', j)
    body = re.sub(r'//[^\n]*', '', re.sub(r'/\*.*?\*/', '', s[j:k], flags=re.S))
    out, cur = [], None
    for st in body.split(','):
        st = ' '.join(st.split())
        if not st:
            continue
        m = R.match(st)
        if m:
            out.append((m.group(1), ' '.join(m.group(2).split()), m.group(3)))
            continue
        m = re.match(r'^(input|output|inout)\s*(?:logic|wire)?$', st)
        if m:
            cur = m.group(1)
            continue
        m = re.match(r'^(?:logic|wire)\s*((?:\[[^\]]*\]\s*)*)([A-Za-z_]\w*)$', st)
        if m and cur:
            out.append((cur, ' '.join(m.group(1).split()), m.group(2)))
            continue
        sys.exit('UNPARSED: ' + st)
    return out

def params(path, mod):
    s = open(path).read()
    a = s.index('#(', s.index('module ' + mod))
    b = s.index('\n) (', a)
    body = re.sub(r'//[^\n]*', '', re.sub(r'/\*.*?\*/', '', s[a:b], flags=re.S))
    return re.findall(r'parameter\s+(logic|int\s+unsigned|int|bit)\s*(\([^)]*\)|\[[^\]]*\])?\s*(\w+)', body)

A, B = sys.argv[1], sys.argv[2]
pa, pb = ports(A, 'openpif_core'), ports(B, 'openpif_core_ooo')
ok = True
if len(pa) != len(pb):
    print(f'FAIL port count {len(pa)} vs {len(pb)}'); ok = False
for n, (x, y) in enumerate(zip(pa, pb), 1):
    if x != y:
        print(f'FAIL #{n}: core={x} ooo={y}'); ok = False
qa, qb = params(A, 'openpif_core'), params(B, 'openpif_core_ooo')
if qa != qb:
    print(f'FAIL params: core={qa}\n           ooo={qb}'); ok = False
print('PASS' if ok else 'FAIL', f'ports={len(pa)}/{len(pb)} params={len(qa)}/{len(qb)}')
sys.exit(0 if ok else 1)
```

用法：

```bash
python3 utils/ooo_port_textdiff.py rtl/core/openpif_core.sv rtl/ooo/openpif_core_ooo.sv
 #  期望输出：PASS ports=199/199 params=16/16
```

> 通道 1 与通道 2 **必须都跑**：通道 1 抓「elaborated 位宽/方向」，通道 2 抓「声明文本与参数表」。
> 两者结论不一致时以通道 1 为准，但必须先解释清楚差异（通常是通道 2 的解析器没覆盖某种声明写法）。

**通道 3（elaboration 级，兜住类型/位宽不匹配）**：`utils/ooo_gate.sh --portbind` 生成一个临时
`rtl/ooo/tb/openpif_ooo_portbind.sv`，把两个 top **按名连接**到同一组线网：

```systemverilog
// 自动生成，不提交（W9.0c 的 ooo_gate.sh 每次重写）
module openpif_ooo_portbind;
  logic clk, rst_n;   // ...每端口一条线网，宽度 = openpif_core 的声明
  openpif_core     u_ref (.clk(clk), .rst_n(rst_n), /* .<name>(<name>) 逐条 */);
  openpif_core_ooo u_dut (.clk(clk), .rst_n(rst_n), /* .<name>(<name>) 逐条 */);
endmodule
```

`verilator --lint-only -Wno-fatal openpif_ooo_portbind.sv` 零 error ⇒ 名字/方向/位宽/参数化
全部可绑定。**这条是唯一能抓「同宽不同类型」（如 `logic` vs `wire`、packed vs unpacked）
的检查，MUST 每次 gate 都跑。**

**通道 4（负向自检，必须做一次）**：故意把 `openpif_core_ooo` 的任意一个端口改名/改宽 1 bit，
通道 1、2、3 都必须报错。**不报错 ⇒ 检查器本身失效**，先修检查器。

### 4.3 接线映射（外部口 → 内部模块）

| 外部口组 | 新核内去向 |
|---|---|
| `o_imem_*` / `i_imem_*` | 恒 0 / 无消费者（与老核一致：取指走 L1I→CIU） |
| `o_dmem_*` / `i_dmem_*` | 恒 0 / 无消费者（数据走 L1D→CIU→L2→8B 桥） |
| `o_cop_*` / `i_cop_*` | 恒 0 / 无消费者（`COPINSTEE` 复位关，`A-31` 不变） |
| `i_irq_*` / `i_mtime` | → `openpif_csr` / PIC（经 `csr_bridge`） |
| `i_core_snoop_*` / `o_core_snoop_*` | → `openpif_ooo_dcache` |
| `i_core_cmo_*` / `o_core_cmo_*` / `o_core_st_*` | → `openpif_ooo_dcache` |
| `i_core_amo_gnt` / `o_core_amo_*` | → `openpif_ooo_lsq` |
| `o_core_rsv_*` / `i_core_rsv_clr_ext` | → `openpif_ooo_dcache`（LR/SC 监视） |
| `o_core_dvm_*` / `i_core_dvm_*` | → `openpif_ooo_l1i` + `openpif_ooo_dcache` + `tlb_shim` |
| `o_core_l2_*` / `i_core_l2_*` | → `openpif_ciu`（新核仍例化 `openpif_ciu`/`openpif_l2`/`openpif_busif`，`SHARED_L2` 语义不变） |
| `i_apb_*` / `o_apb_*` / `i_pic_*` | → `openpif_pic_top`（`USE_RTL_PIC` 语义不变） |
| `i_dbg_*` / `o_dbg_*` | → `openpif_dm` hook（21 根，语义见 `mas_dm.md` §4） |
| `o_retire_*` / `o_pad_retire*` | ← trace 重放队列（§3.18） |
| `o_llp_cli_*` / `i_llp_cli_*` | → 复用 `openpif_lsu_llp_split`（新核把它接在 `dcache` 与 CIU 之间） |
| `o_core_lpmd_b/wfi/idle/quiescent` | ← `openpif_core_lpm`（复用） |
| `pad_yy_*`（12） | → `openpif_dft`（复用） |

---

## 5 反压矩阵与死锁禁令

### 5.1 反压矩阵（谁可以停谁）

| 下游满 | 停上游 | 不得停 |
|---|---|---|
| IB 满 | `fetch` S4 出组 | L1I 请求（S2/S3 继续，IB 吸收抖动） |
| `rat` 资源不足（CP/ROB/水位） | `dec`（S6 → S7） | `fetch`（IB 继续填） |
| IQ 类满 / LSQ 满 | `disp`（S8 → 停 S7） | `rat` 之外的任何级 |
| MSHR 满 / WBUF 满 | `iq_mem`（不再发射 load/store） | **前端**（`architecture.md` §7.6 明令） |
| WBUF 满 | 提交侧 store push（`cm_rdy=0`） | 非 store 的提交（允许只退非 store 的前缀？**不允许** —— 提交必须连续，故整拍停） |
| trace 队列满 | 提交（`cm_rdy=0`） | 执行级 |

### 5.2 死锁禁令（三条）

1. **禁止「队列满 → 反压换名 → 换名因该队列分配失败而无法前进」的环**：LSQ/IQ 的槽号在
   S8 **分配成功后才写进 uop**（先分配、后入队），不得「先入队、后在执行时申请槽」。
2. **禁止任何模块在自己的 `rdy=0` 组合路径里依赖下游 `rdy`**（两级 `rdy` 串成环）；只允许
   一级 `rdy` 组合、必要时打拍。
3. **禁止跨模块的「等待对方变空」握手**：所有串行化（`fence`/`sfence`/`drain`）只用
   「电平 + 单向前进」的 FSM，不用互等。

### 5.3 信号完整性机检（`utils/ooo_gate.sh` 必查）

| 检查 | 方法 |
|---|---|
| 端口克隆 | §4.2 通道 2/3/4 |
| 参数禁退 | `grep` `RENAME_W/EX_ALU_N/EX_MEM_N/COMMIT_W` 取值 ≥ 目标下限 |
| 无未驱动输出 | `verilator --lint-only -Wall -Wno-fatal` 中 `UNDRIVEN`/`UNUSEDSIGNAL` 归零（或逐个 `lint_off` 并留注释） |
| 无 latch / 无组合环 | Verilator `LATCH` / `UNOPTFLAT` 零报告 |
| freelist 守恒 | 仿真期 `$fatal` 断言（§3.10） |
| trace 恰好一次 | 计数断言：`trc_in_cnt == trc_out_cnt`（仿真结束检查） |
