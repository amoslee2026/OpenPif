---
title: "ECC / 奇偶校验错误上报（L1I / L1D / jTLB / L2）"
type: composite
purpose: spec
status: draft
version: 0.1.0
audience: both
direction: output
created: 2026-11-13
tags: [spec, ecc, mcer, mcer2, meicr, msbepa, mcip, plic, ch7, ch19, g-7, b-03]
related_docs:
  - ./sram_list.md
  - ./exceptions.md
  - ./interrupt_bus.md
  - ./csr.md
  - ../design/mas_memory.md
  - ../design/mas_l2.md
  - ../../plan/manual_gap_audit/part-A.md
  - ../../plan/manual_gap_audit/part-B.md
  - ../../plan/wiring_req/ecc_report_core.md
  - ../../plan/wiring_req/l2_ecc.md
section_meta: []
---

# ECC / 奇偶校验错误上报

## 快速导航

| 我需要... | 章节 |
|---|---|
| 查 8 个寄存器的地址与位域 | §2 |
| 查「1 bit / 2 bit 错误各落到哪一位、拉不拉中断」 | §3 |
| 查 `ERR_VLD` 的清除语义（W0C）与冻结规则 | §4 |
| 查注入接口（`MEICR/MEICR2`）怎么用 | §5 |
| 查验证矩阵与证据 | §6 |
| 查与手册的口径差异 / UNKNOWN | §7 |

**实现位置**：`rtl/core/openpif_ecc_report.sv`（唯一 owner：ECC 上报轨）；
L1I/L1D/jTLB/L2 的**校验本体**在各自有模块（`openpif_sram_macro` 的 `CHK_MODE`）。
手册出处：R3S1 §7.7.1–§7.7.3（PDF p98–p100 / printed 71–73）、
§19.4.1.5（p399–400）、§19.4.1.9（p404–406）、§19.4.2.8/§19.4.2.9（p408）、
§19.4.3.4/§19.4.3.5（p413–414）、§19.5.1.3/§19.5.1.4（p417）。

---

## 1. 校验能力与 RAMID 映射

| 单元 | 校验 | 1 bit | 2 bit | 上报寄存器 | RAMID |
|---|---|---|---|---|---|
| L1 I-Cache TAG | 奇偶（28 bit 粒度） | 检测 → 无效该行 + 重取 | 不可检测 | `MCER` | 0 |
| L1 I-Cache DATA | 奇偶（32 bit 粒度） | 同上 | 不可检测 | `MCER` | 1 |
| L1 D-Cache TAG | SEC-DED ECC（29+7） | 纠正并返回正确数据 | 检测 → **中断 16** | `MCER` | 2 |
| L1 D-Cache DATA | SEC-DED ECC（32+7） | 纠正并返回正确数据 | 检测 → **中断 16** | `MCER` | 3 |
| jTLB TAG | 奇偶 | 检测 → 该表项无效 + 当 miss 重填 | 不可检测 | `MCER` | 4 |
| jTLB DATA | 奇偶 | 同上 | 不可检测 | `MCER` | 5 |
| L2 TAG | ECC（23–27 + 7） | 纠正 | 检测 → **PLIC 源 1** | `MCER2` | 0 |
| L2 DATA | ECC（64 + 8） | 纠正 | 检测 → PLIC 源 1 | `MCER2` | 1 |
| L2 DIRTY | ECC（8 + 5） | 纠正 | 检测 → PLIC 源 1 | `MCER2` | 2 |
| L2 SNOOP FILTER core0–3 | ECC | 纠正 | 检测 → PLIC 源 1 | `MCER2` | 3 / 4 / 5 / 6 |

使能：`MHINT[19]` 使能 L1 校验、`MCCR2[1]` 使能 L2 ECC（本波两者由 cache/L2 的
`l1i_cfg_*`/`l1d_cfg_ecc_en` 与 L2 内部参数体现，MHINT/MCCR2 的寄存器面属 G-8）。

---

## 2. 寄存器与位域

> 八条 CSR 全部由 `openpif_ecc_report` 持有；`csr.sv` 只按地址 `claim` 委派读值
> （见 `wiring_req/ecc_report_core.md` §2）。S 态地址（0x5C2/0x5C3）读出**同一份**
> 状态，写 → 非法指令。

| CSR | 地址 | 权限 | 说明 |
|---|---|---|---|
| `mcer` | 0x7C8 | M-RW | L1/jTLB 错误状态 |
| `scer` | 0x5C3 | S-RO | `mcer` 只读镜像 |
| `mcer2` | 0x7C4 | M-RW | L2 错误状态 |
| `scer2` | 0x5C2 | S-RO | `mcer2` 只读镜像 |
| `msbepa` | 0x7FB | M-RW | L1 单 bit 错误物理地址 |
| `msbepa2` | 0x7FC | M-RW | L2 单 bit 错误物理地址 |
| `meicr` | 0x7D6 | M-RW | L1 错误注入 |
| `meicr2` | 0x7D7 | M-RW | L2 错误注入 |

### 2.1 MCER（0x7C8）

位域来自图 19.36 的**逐像素复核**（drawio 栅格线 47|76|104.5|273.5|357.5|
413.5|472.5 px，并以更清晰的 R2S1 同名图交叉验证；见 §7 E-U1）。

| 位 | 字段 | 语义 |
|---|---|---|
| 63:62 | `ECC_ERR[1:0]` | 发生过 ECC/奇偶错误（`ERR_VLD`=1 时有效）；实现只置 `[62]`，`[63]` 读 0 |
| 61:60 | `BUS_ERR[1:0]` | 发生过 ld 总线异常；实现只置 `[60]`，`[61]` 读 0 |
| 59:32 | — | 保留（读 0） |
| 31 | `ERR_VLD` | 有错误被记录（粘滞，**写 0 清除**，不可写 1） |
| 30 | `ERR_FATAL` | 发生过 2 bit 错误（只能随 `ERR_VLD` 清） |
| 29:24 | `FIX_CNT[5:0]` | 已纠正错误数（饱和不回绕，随 `ERR_VLD` 清） |
| 23:21 | `RAMID[2:0]` | 出错 RAM ID（0–5，见 §1） |
| 20 | — | 保留（读 0） |
| 19:17 | `ERR_WAY[2:0]` | 出错路号 |
| 16:0 | `ERR_INDEX[16:0]` | 出错 set 索引 |

### 2.2 MCER2（0x7C4）

| 位 | 字段 | 语义 |
|---|---|---|
位域来自图 19.32 的逐像素复核（栅格线 71|99.5|127|266|350.5|377.5|406 px）。

| 位 | 字段 | 语义 |
|---|---|---|
| 63 | `ERR_VLD` | 有 L2 错误被记录（粘滞，写 0 清除） |
| 62 | `ECC_FATAL` | 发生过 2 bit 错误 |
| 61 | — | 保留 |
| 60:56 | `FIX_CNT[4:0]` | 已纠正错误数（饱和，随 `ERR_VLD` 清） |
| 55:53 | `RAMID[2:0]` | 0=TAG 1=DATA 2=DIRTY 3–6=SNOOP FILTER core0–3 |
| 52:51 | — | 保留 |
| 50:32 | — | 保留 |
| 31:26 | — | 保留 |
| 25:21 | `ERR_WAY[4:0]` | 出错路号 |
| 20:0 | `ERR_INDEX[20:0]` | 出错 set 索引 |

### 2.3 MSBEPA / MSBEPA2（0x7FB / 0x7FC）

| 位 | 字段 | 语义 |
|---|---|---|
| 63:40 | — | 保留 |
| 39:0 | `SBE_PA[39:0]` | 最近一次**可纠正**错误的物理地址；随 `ERR_VLD` 清除一并归零 |

### 2.4 MEICR（0x7D6）/ MEICR2（0x7D7）

| 位 | 字段 | 语义 |
|---|---|---|
| 63:32 | — | 保留 |
| 31:29 | `RAMID` / `L2_RAMID` | 注错目标（L1：0–5；L2：0–2） |
| 28:2 | — | 保留 |
| 1 | `FATAL_INJ` | 1 = 注入 2 bit 错误；0 = 注入 1 bit |
| 0 | `INJ_EN` / `L2_INJ_EN` | 注错使能 |

---

## 3. 错误 → 状态 / 中断的映射

| 事件 | `ERR_VLD` | `ECC_ERR`/`BUS_ERR` | `ERR_FATAL`/`ECC_FATAL` | `FIX_CNT` | 中断 |
|---|---|---|---|---|---|
| L1 单 bit（RAMID 0–5） | 置 1 | `ECC_ERR`=1 | 不变 | +1（饱和） | 无 |
| L1 双 bit（RAMID 2/3） | 置 1 | `ECC_ERR`=1 | 置 1 | 不变 | **MCIP（cause 16）** |
| L1 ld 总线错误 | 置 1 | `BUS_ERR`=1 | 不变 | 不变 | 无 |
| L2 单 bit | `MCER2.ERR_VLD`=1 | — | 不变 | +1 | 无 |
| L2 双 bit | `MCER2.ERR_VLD`=1 | — | 置 1 | 不变 | **PLIC 源 1**（电平） |

- `o_mcip = MCER.ERR_VLD & MCER.ERR_FATAL` → `mip[16]`（cause 16）。
- `o_l2_ecc_irq = MCER2.ERR_VLD & MCER2.ECC_FATAL` → PLIC 源 1，**电平源**
  （`i_src_cfg[1]=0`）：软件清 `MCER2.ERR_VLD` 后自动落。
- 中断仲裁优先级（`csr` 侧已有）：MCI(16) 最高，见 `exceptions.md` §1.4。

---

## 4. 清除与冻结语义

1. **W0C（写 0 清除）**：对 `MCER` 写一次且 `wdata[31]==0` → 清 `ERR_VLD`、
   `ERR_FATAL`、`ECC_ERR`、`BUS_ERR`、`FIX_CNT`、`RAMID`、`ERR_WAY`、
   `ERR_INDEX`、`MSBEPA`。写 1 **不能**置位（读回保持原值）。
   `MCER2` 同理（判据位 `wdata[63]`）。
2. **冻结**：一旦某侧记录过 FATAL，该侧的 `RAMID/ERR_WAY/ERR_INDEX` 不再更新
   （手册：「发生 FATAL ERR 时，此域将不再更新」）；`FIX_CNT` 仍继续统计
   后续可纠正错误，直到 `ERR_VLD` 被清。
3. **同拍「清除 + 新错误」**：清除先做、记录后做 ⇒ 新错误不丢（下一拍可见
   新值），避免中断边界上丢事件。
4. `SCER/SCER2` 只读镜像；写 → 非法指令异常。

---

## 5. 注入接口

```text
MEICR  ──► o_inj_l1_{en,fatal,ramid[2:0]} ──┬─► L1I  (RAMID 0/1，奇偶：只有 1 bit 有架构效果)
                                            ├─► L1D  (RAMID 2/3，SEC-DED)
                                            └─► jTLB (RAMID 4/5，奇偶)
MEICR2 ──► o_inj_l2_{en,fatal,ramid[2:0]} ────► L2   (RAMID 0/1/2)
```

- 共用的读路径注错单元是 `rtl/common/openpif_ecc.sv` 的 `i_inj_en`/`i_inj_fatal`：
  **不写坏存储**，在解码出口翻位并强制错误标志（1 bit → `o_single_err` 且
  出口数据翻 1 位；2 bit → `o_double_err` 且翻 2 位）。SRAM wrapper
  （`openpif_sram_beh`/`openpif_sram_macro`）只需把 wrapper 级端口透传给每个 ECC 实例。
- L1I 是奇偶校验：`FATAL_INJ` 对 RAMID 0/1 **无架构效果**（手册：1 bit 以上
  无法检测）；L1I 的注错在 `openpif_l1i.sv` 内部按 RAMID 直接注入校验错，
  且**同时作废该行并重取**（与真实奇偶错一致）。
- L1D 的注错（`l1d_inj_en/_fatal/_ramid`）只改 `l1d_err_vld/_fatal/_ramid`
  三件套，**不改 `resp_err` 与返回数据** ⇒ 注入不会产生 access fault；
  真实 2 bit 硬错仍走 `resp_err=2'b10` → cause 5，两条路径互不覆盖。
- 注入只在「该阵列被命中读」时生效（与真实翻转一致），因此软件必须让被测行
  重新被读到（`icache.iall` / `dcache.cpa`+回读 / 重新查表）。
- 注入是 **one-shot**（`l1i_inj_en`/`l1d_inj_en` 撤销后重新武装）：电平注入
  下出错行被无效→重取→再报错会自锁，软件无法恢复。

---

## 6. 验证矩阵与证据

| 编号 | 覆盖 | 手段 | 状态 |
|---|---|---|---|
| E1 | 单 bit → `ERR_VLD`/`ECC_ERR`/`FIX_CNT`/`RAMID`/`WAY`/`INDEX`/`MSBEPA`，无中断 | `verification/tb/unit/tb_openpif_ecc_report.sv` T2/T3 | PASS |
| E2 | 双 bit → `ERR_FATAL` + `MCIP` | T4 | PASS |
| E3 | FATAL 后位置域冻结、`FIX_CNT` 继续计数 | T5 | PASS |
| E4 | W0C 清除 + 写 1 不能置位 + `MCIP` 落 | T6 | PASS |
| E5 | 总线错误 → `BUS_ERR`（不拉 MCIP） | T7 | PASS |
| E6 | L2 单 bit / 双 bit → `MCER2`，双 bit 拉 PLIC 源 1 | T8/T9/T13 | PASS |
| E7 | `SCER/SCER2` 只读镜像 + 写非法 | T10 | PASS |
| E8 | `MEICR/MEICR2` 字段与注错输出 | T11 | PASS |
| E9 | `MSBEPA/MSBEPA2` 可读写 | T12 | PASS |
| E10 | PLIC 源 1 全链：IRQ → claim=1 → complete → 清 `MCER2` 后落 | T13 | PASS |
| E11 | `openpif_ecc` 读路径注错（1/2 bit） | T14 | PASS |
| E12 | 核级「注入 → MCIP → 中断 16 → W1C 清除」整链（L1D 2 bit + L1I 1 bit） | `verification/testcases/directed/m5_ecc` | PASS（Verilator 与 VCS 均 `PASS 1330` + `signature: MATCH`）|

复现：`bash verification/tb/unit/run_ecc_unit.sh all`（`RESULT tb_openpif_ecc_report PASS 80`，
`RESULT PASS: tb_openpif_ecc`）。

> VCS 口径：18:3x 的全局 `MEMERR dmem address out of RAM 0x0`（远端 simv 陈旧 +
> 前向引用，已由 CoreWiring 修复）之后，`m5_ecc` 在 <EDA_NODE> VCS 上通过：
> `RESULT m5_ecc PASS 1330` + `signature: MATCH`（与 Verilator 产物**逐字相同**）。
> 同轮全量回归：VCS 50/58 PASS、Verilator 43/60 PASS（`m5_ecc` 两条链路均 PASS+MATCH）；
> 失败项全部为他轨进行中的 C2-2 一致性/覆盖率/XThead/PMP 用例，与本轨无关。

### 6.1 核级用例 `m5_ecc`

程序（`verification/testcases/directed/m5_ecc/m5_ecc.S`）：
1. A 段 `csrw meicr`（`INJ_EN=1`、`FATAL_INJ=1`、`RAMID=3`=D-DATA）→ 先 store
   分配该行、再两次 `ld` 命中读阵列触发注入；
2. 期望：`MCER.ERR_VLD=1`、`ERR_FATAL=1`、`ECC_ERR=1`、`RAMID=3`、`MCIP=1`；
   `mie.MCIE`+`mstatus.MIE` 后进入 `mtvec` 向量 16（`mcause=0x8000_0000_0010`）；
   handler 读 `MCER`/`mip` → 写 0 清 `MCER` → `MCIP` 落 → `mret`；
3. B 段 `csrw meicr`（`RAMID=1`=I-DATA、`FATAL_INJ=0`）→ 取指命中触发奇偶错，
   期望 `MCER.ERR_VLD=1`、`ERR_FATAL=0`、`RAMID=1`、`MCIP=0`、无陷阱；
4. signature 16 × 64 bit（`0x8000_1000..0x8000_107F`），golden 由 RTL 首版
   产物固化（本仓 ISS 不建模 ECC 面，与 `m3_pic_core` 同一口径）。
5. 注入口径下不产生 access fault（见 §5）；用例里若真进同步异常会记数并
   FAIL（`sig[0x30]`），不静默跳过。

---

## 7. 与手册的口径差异 / UNKNOWN

| 编号 | 内容 | 现状 | 处置 |
|---|---|---|---|
| E-U1 | 图 19.36/19.32 的位标 OCR 残缺 | **已闭合（2026-11-13）**：PNG 栅格线检测 + drawio 文本几何 + R2S1 同名图交叉验证，得到 MCER `ECC_ERR[63:62]`/`BUS_ERR[61:60]`/`ERR_WAY[19:17]`、MCER2 `FIX_CNT[60:56]`/`RAMID[55:53]`/`ERR_WAY[25:21]`/`ERR_INDEX[20:0]`（旧实现按 `[63:62]→单 bit`、`[19:18]`、`[59:55]` 等估计值，已按新边界改正，`tb_openpif_ecc_report` 增 5 条位域边界断言） | 位域常量集中在 `openpif_ecc_report.sv` 文件头；若拿到更权威位图只需改 localparam + §2 表格。MCER/SCER 的 `[63]`、`BUS_ERR[1]` 等 MSB 读 0（字段按「有/无」语义只置 LSB）。ISS 侧 `mcer/mcer2` 仍是哑寄存器（OUT_OF_SCOPE），不参与 signature 比对。 |
| E-U2 | `MCER.FIX_CNT` 位宽 | **已闭合**：图 19.36 栅格线 273.5→357.5 px = 6 bit ⇒ `[29:24]`（MCER2 为 `[60:56]` = 5 bit） | 饱和不回绕；常量 `MCER_FIX_CNT_W=6` |
| E-U3 | `MSBEPA` 的读写属性：手册图 19.40 未标；`iss_matrix_csr.md` 记 M-RW | 实现为 RW，硬件记录优先 | 若确认只读，改 `o_csr_illegal` 条件即可 |
| E-U4 | L2 ECC 的 `SBE_PA`（`MSBEPA2`）来源 | 复用 `i_l1_sbe_pa` 口（L2 侧暂无独立地址面） | `l2_ecc.md` §2 要求 L2 提供 `l2_err_pa` 后改接 |
| E-U5 | L1I 奇偶错的 `MSBEPA` 与 `ERR_WAY/INDEX` 语义 | 已给 way/index（`l1i_err_way/_index`），无 PA | 位域保留；如需要 PA，由 L1I 增 `l1i_err_pa` |
| E-U6 | `MHINT[19]`/`MCCR2[1]` 使能位 | 未实现（G-8 的寄存器面缺失），校验使能由各 block 的 `cfg_*` 体现 | 与 G-8 一起收口；本波「关闭使能后不报错」由 block 内部 `cfg` 保证 |
| E-U7 | `MCER` 的「2 bit 以上错误」检测能力 | SEC-DED 只能可靠检 2 bit；3 bit 可能误判为 1 bit | 与手册「2 bit 以上不能准确检测」一致，不做额外保证 |

### 7.1 已知缺口（不静默）

| 缺口 | 影响 | 归属 |
|---|---|---|
| L2 ECC 本体未实现（`l2_csr_irq_ecc` 恒 0，`rtl/l2` 无校验位） | MCER2/SCER2/PLIC 源 1 无真实事件源（只有 MEICR2 注错可达） | ClusterC1（`wiring_req/l2_ecc.md`），排期 **S7**（C2-2 之后）；口径 (a) 奇偶 / (b) SECDED 待复裁 |
| cluster 的 PLIC 源 1 / `o_ciu_async_abort_int` 未接 | 系统级看不到 L2 ECC 中断 | CohC2（`rtl/cluster/**`；依赖核顶层 `o_l2_ecc_irq`，该端口已落） |
| jTLB 无 way/index 输出 | MCER 的 way/index 记 0 | MMU 轨（可后续补） |
| `BUS_ERR` 无驱动 | `MCER.BUS_ERR` 恒 0 | LSU/L1D 总线错误面 |
| L2 的 `MSBEPA2` 复用 `i_l1_sbe_pa` | L2 地址面口径（E-U4） | S7 时接 `l2_err_pa` |
