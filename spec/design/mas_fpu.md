---
title: openpif_fpu 端口契约与扩展接线（含 XTheadFMemIdx 的接入点）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, fpu, fp, bf16, fxcr, xthead, fmemidx]
related_docs:
  - mas_backend.md
  - mas_frontend.md
  - assumptions.md
  - ../spec/isa.md
---

# openpif_fpu 端口契约与扩展接线

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件只登记 **FPU 与外部（IDU/LSU/CSR）之间的端口事实**，以及与「想加浮点相关指令」的人
直接相关的接线结论。FP 语义本身（格式、装箱、NaN、fflags）在 `mas_backend.md` §3；偏差与
取证在 `mas_backend.md` §3.2.1 与 `assumptions.md#A-145`。

## 1 现有端口（唯一事实来源：`rtl/fpu/openpif_fpu.sv` 的 module 头）

| 方向 | 端口 | 说明 |
|---|---|---|
| 入 | `clk` / `rst_n` | 单时钟域（`clk_core`），异步复位低有效 |
| 入 | `idu_falu_vld_i` / `idu_falu_rdy_o` / `idu_falu_uop_i[447:0]` | p5：FADD/FSUB、FSGNJ*、FMIN/MAX、比较、FCLASS、FMV.*、FCVT 全族、FLI、FROUND |
| 入 | `idu_fma_vld_i` / `idu_fma_rdy_o` / `idu_fma_uop_i[447:0]` | p6：FMUL、FMADD/FMSUB/FNMSUB/FNMADD |
| 入 | `idu_fdiv_vld_i` / `idu_fdiv_rdy_o` / `idu_fdiv_uop_i[447:0]` | p7：FDIV、FSQRT（单飞） |
| 出 | `fpu_idu_wb_vld_o` / `_ptag_o[7:0]` / `_data_o[63:0]` / `_rob_o[6:0]` / `_fflags_o[4:0]` / `_exc_o` / `_cause_o[4:0]` / `_tval_o[63:0]` | 写回（**FPR 结果已装箱**；写 GPR 的结果不装箱） |
| 出 | `fpu_done_bcast_vld_o` / `_ptag_o[7:0]` | FDSU 完成广播（仅唤醒，不带数据） |
| 入 | `csr_frm_i[2:0]` | rm=dyn 时的动态舍入模式 |
| 入 | `i_fmt_bf16` | FXCR.BP16（bit31）：1 = 16 bit 按 bfloat16 解释（D-MAS-BE-23） |

**关键事实：FPU 没有 FPR 读写口。** 浮点物理寄存器在 IDU 的 PRF（C-2 裁决），操作数随 uop
的 `uop_src1/2/3`（各 64 bit）下发，结果按 `uop_rd_ptag` 回送。因此：

- 任何「读一个 FP 寄存器当源」的指令，都由 **IDU** 完成读口，不需要 FPU 参与；
- 任何「写一个 FP 寄存器」的结果，都经 `fpu_idu_wb_*` 或（load 类）由 LSU 直接按 ptag 写回，
  写回前用 `fpu_box_fmt()` 装箱。

## 2 XTheadFMemIdx（`flrw/flrd/flurw/flurd/fsrw/fsrd/fsurw/fsurd`）的接入结论

结论：**不需要新增 FPU 端口**，也不需要改 FPU。这 8 条与 `FLW/FLH/FLD`、`FSW/FSH/FSD`
同属「LSU 执行的访存」，唯一新增的是**索引操作数来自浮点寄存器**（且按整数语义使用，不做
NaN-boxing 检查、不做格式解释）。

需要的接线（三处，均不在 `rtl/fpu`）：

1. **IDU 的 FP 源读口**（`rtl/core/openpif_core.sv` 的 `ex_fp_src1/2/3`，即 `fp_src` 那条路）：
   - **data 操作数**（store 的浮点数据、load 的浮点目的由写回侧装箱）：与现有 `fsw/flw`
     同口径 —— store 数据源按 `fpu_unbox_fmt/efmt` 语义取（与 `fsw` 一致）；
   - **index 操作数**：MUST 走**原始低位**（等同 `FMV.X.H` 的「不解释、不检查装箱」），
     即 `fpReadRaw` 语义；不得套 `fpu_unbox_*`，否则装箱违规的索引会被替换成规范 qNaN
     再当整数用（official `ISA_THEAD` 的 FMemIdx 段即用裸位型做索引）。
   - `uop_src1/2/3` 已提供 3 个 64 bit 操作数，`fsr w/fsur w` 的「base(GPR) + data(FP) +
     index(FP)」正好够用，**bundle 位宽不用改**。
2. **LSU 的地址计算**：`addr = X[rs1] + index`，其中 index 的宽度按助记符后缀取
   —— `*w` 取 index 的 **低 32 位符号扩展**，`*d` 取 **完整 64 位**（编码与语义由
   XTheadMemIdx/FMemIdx 的取证负责，见 `spec/ip/isa.md` 的 XTheadMemIdx 小节）。
3. **写回/装箱**：
   - FP 目的（`fl*w/fl*d/flur*`）：与 `flw/flh` 同口径，WB 级用 `fpu_box_fmt()`（`fmv.w.x`
     形式的「写 64 位、高 32 位补 1」装箱）；
   - FP 源（`fs*`）：从 PRF 原始位型取低位写内存（与 `fsw/fsh` 一致，不检查装箱）；
   - 不做 `fflags` 影响：这 8 条不产生浮点异常标志。

## 3 stub（`rtl/common/openpif_fpu_dw_stub.sv`）的 MAC 保真度

本地 Verilator/VCS 默认走行为级 stub（`OPENPIF_USE_DW_REAL` 未定义）；官方 TB 与
`utils/regress.sh --sim vcs` 的 **VCS** 链路目前也走 stub，因此 stub 的算术保真度直接
决定本地/官方用例能否通过。

### 3.1 `openpif_dw_fp_mac` 是**单次舍入**的融合乘加

`beh_mac()` 是唯一实现，**不是** `beh_mult` + `beh_addsub` 的组合（后者会把乘积先舍入
一次 = 双舍入：乘积下溢成 ±0 时符号/量级全丢，official `ISA_FP` 的
`fmadd.h ft8,fs6,fs7,fa0,rne → -0.0` 就是这么错的）。实现要点：

1. 乘积用 128 bit 精确算（`ma × mb`，`sigw ≤ 52` → ≤ 106 bit 有效）；
2. 与加数在**同一个小指数基**上对齐（跨距超窗口时小项只留 sticky，且基指数取**被保留那一项**的指数）；
3. 幅值域加减得到精确和；被丢掉的是**反号**项时，在 guard 位上退 1（1/8 个目标 ulp），
   使「值略小于可表示点」在定向舍入下也是对的；
4. 做 **round-to-odd** 到 `sigw+4` bit 后交给 `beh_pack` 做最终舍入（Boldo-Melquiond：
   在目标精度 +≥2 bit 上 round-to-odd 再舍入，与直接舍入等价，不会再引入二次舍入）；
5. inf/NaN/零的符号按 IEEE 754-2019 §6.3/§7.4（`0×inf`→NV、`inf-inf`→NV、零和符号规则）。

### 3.2 与真 DW 宏的等价性边界（本地验证口径）

- 已对拍：`beh_mac` 与 **Fraction 精确 oracle** 在 4 格式 × 5 舍入模式、1955 条随机向量
  （含零/次正规/大跨距指数）上**逐位一致**，标志位（NX/UF/OF/NV）一致；
  `beh_addsub`（非融合加减）另做了 7950 条同类对拍，全部一致。
- 单测锁死：`verification/tb/unit/tb_openpif_fpu` **T48** 是双舍入陷阱（`a=b=1+2^-10`、
  `c=-(1+2^-9)` → 精确和 `2^-20`）：融合实现给 `0x0010`，旧的 `mult→addsub` 给 `0x0000`。
- **已知差异（不影响 RTL，只影响 ISS 对拍）**：ISS 的 `fpFMABits` 在 double 上会出现
  1~2 ulp 偏差（用 Fraction 精确值复核，RTL 正确、ISS 偏大）；现有定向用例的 D-FMA
  向量不触发。该项登记在 `assumptions.md#A-149`。
- 仍以 <EDA_NODE> `.pvl` 真宏为签核口径：stub 只是本地/官方用例的**仿真替代**，端口与
  `DW_fp_*` 一一对应。

## 4 若将来需要「FPU 直接读写 FPR」

当前架构不需要；如果出现「FPU 内部要跨 uop 保存浮点状态」的需求（例如把 FROUND 做成多周期、
或引入 FP 寄存器堆旁路），MUST 先改 C-2（PRF 归属）与 `mas_frontend.md` §7.4 的 uop 契约，
不能只在 FPU 上加口 —— 否则会出现两份 FPR 事实来源。

## 5 相关验收

- BF16/FXCR：`verification/tb/unit/tb_openpif_fpu` T36–T48（两条负向自检）、`verification/testcases/directed/m2_bf16`、
  official `ISA_FP` 的 `BP16_INST*`；
- 现有 FP 定向：`m2_fp`、`m2_fp_d`、`m2_nanbox`、`m3_fp_cov`、`m3_fp_zfa`、`m3_fcsr_rm`。

## 6 需求表（REQ）

编号空间：`REQ-FPU-<BLK>-<NN>`，`BLK ∈ {FPU, FMA, FMIDX}`（`openpif_fpu` 端口/控制面、
`rtl/common/openpif_fpu_dw_stub.sv` 的 MAC 实现、XTheadFMemIdx 的接线面）。AC 用 `AC-FPU-*`，
**不复用 `mas_backend.md` 的 `AC-FP-*`**。FP 格式集（`REQ-BE-FP-01`）、装箱与 NaN（`REQ-BE-FP-02`）、
`fflags` 累积与退休提交（`REQ-BE-FP-03`）是 block 级需求，本节只给**端口边界与算术实现**级断言。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-FPU-FPU-01` | 三个发射口分工固定：p5 `idu_falu_*`（FADD/FSUB、FSGNJ*、FMIN/MAX、比较、FCLASS、FMV.*、FCVT 全族、FLI、FROUND）、p6 `idu_fma_*`（FMUL、FMADD/FMSUB/FNMSUB/FNMADD）、p7 `idu_fdiv_*`（FDIV/FSQRT，单飞）；每口 `vld/rdy` 握手 + 448 bit `uop` | FPU | `AC-FPU-01` |
| `REQ-FPU-FPU-02` | 写回口字段固定：`vld`/`ptag[7:0]`/`data[63:0]`/`rob[6:0]`/`fflags[4:0]`/`exc`/`cause[4:0]`/`tval[63:0]`，异常码与 `tval` 逐 uop 上报，`fflags` 随同一 uop 送出 | FPU | `AC-FPU-02` |
| `REQ-FPU-FPU-03` | **无 FPR 读写口**：源操作数随 `uop_src1..3`（各 64 bit）下发、结果按 `uop_rd_ptag` 回送；写 FPR 的结果已装箱、写 GPR 的结果不装箱（两条路径在同一写回口上可区分） | FPU | `AC-FPU-03` |
| `REQ-FPU-FPU-04` | FDSU 完成广播 `fpu_done_bcast_vld_o`/`_ptag_o[7:0]` **只唤醒记分牌、不携带数据**；FDIV/FSQRT 单飞，每拍至多 1 个 ptag | FPU | `AC-FPU-04` |
| `REQ-FPU-FPU-05` | 舍入模式：`rm=dyn` 时用 `csr_frm_i[2:0]`；FPU **不持有 fcsr**，`fflags` 只随写回送出，由 RTU 在退休边界合并到 CSR | FPU | `AC-FPU-05` |
| `REQ-FPU-FPU-06` | `i_fmt_bf16`（FXCR.BP16, bit31）= 1 时 16 bit 操作数按 **bfloat16** 解释，= 0 时按 IEEE binary16；切换只影响 16 bit 格式的译码语义，不改端口 | FPU | `AC-FPU-06` |
| `REQ-FPU-FMA-01` | FMA 是**单次舍入**的融合乘加：128 bit 精确积 → 与加数在同指数基对齐（跨距超窗只留 sticky）→ 幅值域加减 → round-to-odd 到 `sigw+4` bit → 一次 `beh_pack`；禁止实现成「先舍入乘积再加」（双舍入） | FMA | `AC-FPU-07` |
| `REQ-FPU-FMA-02` | 特殊值口径：inf/NaN/零按 IEEE 754-2019 §6.3/§7.4（`0×inf`→NV、`inf−inf`→NV、零和符号规则），标志 NX/UF/OF/NV 与数值结果一致 | FMA | `AC-FPU-08` |
| `REQ-FPU-FMIDX-01` | XTheadFMemIdx 8 条（`flrw/flrd/flurw/flurd/fsrw/fsrd/fsurw/fsurd`）**不新增 FPU 端口、不改 FPU**；index 操作数取 FP 寄存器**原始低位**（不 unbox、不做装箱检查），`*w` 取低 32 位符号扩展、`*d` 取完整 64 位 | FMIDX | `AC-FPU-09` |
| `REQ-FPU-FMIDX-02` | FMemIdx 的 data 操作数与 `flw/fsw` 同口径（load 目的写回装箱、store 取原始低 SEW 位写内存），且这 8 条**不产生 `fflags`** | FMIDX | `AC-FPU-10` |

## 7 验收条件（AC）

来源列只引用本文件与 `mas_backend.md` 已在册的出处（手册 PDF p61 装箱、`A-145`/`A-149`、
IEEE 754-2019 条款），不新增页码。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-FPU-01` | 三口分工 | `tb_openpif_fpu` 逐口定向：每类指令只从指定口进入且结果正确；错口喂入不产生写回；`uop` 448 bit 与 frontend §7.4 逐字段同宽 | MAS §1（`openpif_fpu.sv` module 头） |
| `AC-FPU-02` | 写回字段 | 写回波形断言：`ptag`/`rob` 与发 uop 相同；`flags` 类指令 `data[4:0]` 即 `fflags`；异常 uop 的 `cause`/`tval` 与参考模型一致 | MAS §1 + mas_backend.md §3.2.1 |
| `AC-FPU-03` | 无 FPR 口 | 模块端口表中不存在 FPR 读/写口（`rtl/fpu/openpif_fpu.sv` module 头清单）；`m2_nanbox` 验证 FPR 结果高位置 1、GPR 结果不装箱 | mas_backend.md §3（PDF p61 高位置 1）+ `A-145` |
| `AC-FPU-04` | done_bcast | 波形断言：`done_bcast_vld` 与 `wb_vld` 同拍或早 1 拍、`ptag` 一致；连续两条 FDIV 的 `done_bcast` 不重叠（单飞） | MAS §1 + mas_backend.md §11.3 `D-MAS-BE-15` |
| `AC-FPU-05` | 舍入与 fflags | `m3_fcsr_rm`：`rm=dyn` 跟随 `csr_frm_i` 五种取值结果不同；FPU 内无 `fcsr` 状态（端口表无读写口）；`fflags` 只经 `fpu_idu_wb_fflags_o` 送出 | mas_backend.md §3.2.1、§11.3 `D-MAS-BE-14` |
| `AC-FPU-06` | BF16 | `tb_openpif_fpu` T36–T48 与 `m2_bf16`：同一 16 bit 位型在 `i_fmt_bf16=0/1` 下解释不同且各自与参考一致；official `ISA_FP` `BP16_INST*` PASS | 手册 BF16/FXCR 声明（见 `assumptions.md` A-145）+ MAS §5 |
| `AC-FPU-07` | 单次舍入 | T48 双舍入陷阱（`a=b=1+2^-10`、`c=-(1+2^-9)` → 融合给 `0x0010`、`mult→addsub` 给 `0x0000`）；`beh_mac` 对 Fraction 精确 oracle 在 4 格式 × 5 舍入模式 × 1955 向量逐位一致 | MAS §3.1 |
| `AC-FPU-08` | 特殊值 | `beh_mac`/`beh_addsub` 对 oracle 的 NV 标志一致；`fmadd.h ft8,fs6,fs7,fa0,rne → -0.0` 定向向量 PASS；`0×inf`、`inf−inf` 定向用例置 NV | MAS §3.1（IEEE 754-2019 §6.3/§7.4）+ MAS §3.2 |
| `AC-FPU-09` | FMemIdx index 宽度 | 非法装箱的 index 位型经 `flrw/flrd` 参与地址计算后不被替换为规范 qNaN；`*w` 与 `*d` 的地址在 index 高 32 位非零时结果不同，与 `spec/ip/isa.md` 的 XTheadMemIdx 语义一致 | MAS §2（`ISA_THEAD` 的 FMemIdx 段）+ `spec/ip/isa.md` |
| `AC-FPU-10` | FMemIdx 数据与 fflags | `m2_fp`/`m2_nanbox` 的 `fl*w/fl*d` 写回高位置 1；`fs*` 写出的内存数据等于 PRF 原始低位（不装箱）；这 8 条执行后 `fcsr.fflags` 不变 | MAS §2 + mas_backend.md §3 |

### 共享条目（与 `mas_backend.md` 重合，不另立 REQ）

| 共享对象 | 关系 |
|---|---|
| `REQ-BE-FP-01` | block 级「F + D + Zfh + Zfa 格式集」由 `AC-FP-01`/`AC-FP-02`/`AC-FP-06` 覆盖；本文不重复列指令族清单，只在 `REQ-FPU-FPU-01` 里约束「格式族落到哪个发射口」 |
| `REQ-BE-FP-02` | block 级「装箱（高位置 1）与 NaN」；本文 `REQ-FPU-FPU-03` 只保留**端口级**差异（装箱发生在写回、写 GPR 不装箱），装箱规则本身仍以 backend 为唯一来源 |
| `REQ-BE-FP-03` | block 级「`fflags` 累积与退休提交」；本文 `REQ-FPU-FPU-05` 只约束 FPU 侧边界（不持有 `fcsr`、随写回送出），累积/合并归 RTU+CSR |
| `AC-FP-01`–`AC-FP-10` | backend 的 FP 验收项保持唯一来源，本文 AC 只做下钻（端口、FMA 实现、FMemIdx 接线），不复用其编号 |

### 未决（不进 REQ）

- **真 DW 宏 vs 行为级 stub**：本地与官方 VCS 链路都走 `openpif_fpu_dw_stub.sv`，签核口径是 <EDA_NODE>
  的 `.pvl` 真宏；「与真宏逐位等价」当前无本地判据，只能验「stub 与 Fraction oracle 等价」
  （`AC-FPU-07`），故真宏等价性不进 REQ。
- **ISS 的 `fpFMABits` 1~2 ulp 偏差（`A-149`）**：是 ISS 侧偏差、RTL 正确，无 RTL 判据可写。
- **FPU 直接读写 FPR**：当前架构**不需要**（§4）；若引入须先改 C-2（PRF 归属）与 frontend §7.4
  的 uop 契约，属未裁决的架构变更，不进 REQ。
- **FROUND 多周期化 / FPR 旁路**：§4 明确「若需要须先改契约」，方案未定，无 RTL 可验。
- **向量浮点是否更新 `fflags`（`UNV-BE-06`）**：未裁定，且 VFP 通路未接（`mas_vector.md` §8）。
- **同一 uop 既写 FPR 又写 GPR 的装箱组合**（如 `FMV.X.W` 之外的 `FCVT` 双写类）在本文件端口表
  中只体现为「写 GPR 不装箱」一条；具体哪些 opcode 走哪条路径由 IDU 的 `uop_rd_class` 决定，
  FPU 侧不作保证，故不拆成独立需求。
