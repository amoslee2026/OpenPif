---
title: OpenPif（原 OPENPIF）访存子系统微架构规格（LSU、MMU/PMP、L1 I/D Cache）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-12
audience: both
direction: output
tags: [mas, lsu, mmu, pmp, epmp, tlb, l1i, l1d, cache, openpif]
related_docs:
  - architecture.md
  - ../spec/cache_mmu.md
  - ../spec/memory_model.md
  - ../spec/sram_list.md
  - ../spec/exceptions.md
  - ../spec/csr.md
  - assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）访存子系统微架构规格

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件展开 `spec/design/architecture.md` §2 中四个 block 的微架构：`openpif_lsu`（`rtl/lsu/`）、`openpif_mmu`（`rtl/mmu/`，含 PMP/ePMP）、`openpif_l1i` / `openpif_l1d`（`rtl/cache/`）。
块边界、命名与冻结参数以 **as-built** 为准（`rtl/**`）：L1I/L1D 为 **64 KB、8 路、64 B 行**；ITLB 32 / DTLB 48 全相联、jTLB **1024 项 8 路**；PMP 16 项（G=10）；PA40（`OPENPIF_PA48` 可配）；单时钟域。`@spec-ref rtl/common/openpif_params_pkg.sv:124-136,189-193`

**取证约定**：用户手册 = R3S1（442 页），写作 `R3S1 §x.y（PDF pNN / printed PP）`，printed = PDF − 27。
标 **（推导）** 的数值由手册结构参数算术得出，算式写在同行；手册未写处标 **UNKNOWN** 并给本地编号（§9）。
标 **【设计选择】** 的条目是手册未规定、由本 MAS 定案并需在验证中固化的实现取舍（同样登记在 §9）。
手册已有断言**逐条带页码**；本文件不与 `spec/ip/cache_mmu.md`、`spec/ip/memory_model.md`、`spec/ip/sram_list.md` 冲突，冲突处以 spec 为准。

| 我需要… | 章节 |
|---|---|
| 看四个 block 的结构、数据流与参数总表 | §1 |
| 查 LSU 队列深度、双发射、流水级与发射/退休接口 | §2.1–§2.3 |
| 查非对齐、写合并、写缓冲与原子/LR/SC | §2.4–§2.7 |
| 查 8 通道 stride 预取与缺失处理（MSHR） | §2.8–§2.9 |
| 查 LSU 与 L2/总线的接口与 outstanding | §2.10 |
| 查 MMU 的 CSR 配置接口、写生效时刻与 `sfence.vma` 顺序点 | §3.0 |
| 查 uTLB/jTLB、PTW 状态机与命中时序 | §3.1–§3.3 |
| 查权限检查顺序与页错误优先级 | §3.4 |
| 查 A/D 更新、Svnapot/Svpbmt/Svinval、TLB 失效 | §3.5–§3.7 |
| 查 PMP/ePMP（TOR/NA4/NAPOT、锁定、MML） | §3.8 |
| 查 L1 I-Cache（VIPT、路预测、FIFO、Parity、RAMID） | §4 |
| 查 L1 D-Cache（PIPT、256bit 写、MSHR、MESI、ECC、LR/SC） | §5 |
| 查 Cache 操作指令与 CSR 交互 | §6 |
| 查可测验收点 | §7 |
| 查 UNKNOWN 与本地假设 | §9 |

## 1 结构、参数与时钟复位

### 1.1 结构与数据流

```mermaid
flowchart LR
  subgraph CORE["openpif 核内"]
    IDU["openpif_idu<br/>发射 2 标量访存"] --> LSU["openpif_lsu<br/>LQ/SQ · AGU · 非对齐拆分<br/>写合并 · 8ch 预取 · MSHR"]
    VU["openpif_vu<br/>1 矢量访存/拍"] --> LSU
    RTU["openpif_rtu<br/>退休/冲刷"] --- LSU
    IFU["openpif_ifu<br/>取指 16B/拍"] --> L1I["openpif_l1i<br/>32K/2way/64B VIPT<br/>路预测 · 预取缓冲 · Parity"]
    LSU --> MMUD["openpif_mmu D-uTLB<br/>16 项全相联"]
    IFU --> MMUI["openpif_mmu I-uTLB<br/>16 项全相联"]
    MMUD --> JTLB["jTLB 4 路组相联<br/>默认 64 项"]
    MMUI --> JTLB
    JTLB --> PTW["PTW 硬件走查<br/>Sv39 3 级 / Sv48 4 级"]
    PTW --> PMP["PMP/ePMP 16 项<br/>TOR/NA4/NAPOT + Smepmp"]
    LSU --> L1D["openpif_l1d<br/>32K/2way/64B PIPT<br/>MSHR(8) · WBUF(8) · ECC"]
    PTW -->|PTE 读写| L1D
  end
  L1I --> L2["openpif_l2 / openpif_ciu<br/>16 路 · 256K · 严格 Inclusive"]
  L1D --> L2
  L2 --> CIU["openpif_ciu<br/>MESI snoop · DVM 广播"]
  CIU --> L1D
  L2 --> BUS["openpif_busif<br/>AXI/ACE 128bit<br/>（外部唯一出口）"]
```

- 访存类事务（load/store/AMO/LR/SC/PTE 访问）统一经 `openpif_l1d` 的端口进入；属性由 SYSMAP/PBMT 判定（`R3S1 §6.1.1`，PDF p76 / printed 49；§6.2.3，PDF p81 / printed 54），非 cacheable 事务在 L1D 内旁路到 `l1d_l2_*`（§2.10 的分层口径），**不直连外部总线**；外部唯一出口是 `openpif_l2 → openpif_busif`（另有 M1 直通模式，见 §4.5/§5.1 的 `ICACHE_EN=0`/`MHCR.DE=0`）。
- 取指只经 `openpif_l1i`；I-Cache 不含一致性，靠 `fence.i`/DVM 广播失效（`R3S1 §7.2.1`，PDF p88 / printed 61；§7.6.3，PDF p97 / printed 70）。
- 单时钟 `clk`、单复位 `rst_n`（异步置位、同步释放，`architecture.md` §4）。SRAM 无复位端（`sram_list.md` §1.1），复位值只由硬件 invalidate 建立（`R3S1 §6.2.2`，PDF p79 / printed 52；§7.6，PDF p96 / printed 69）。

### 1.2 参数总表

| 参数 | 默认 | 可选 | 依据 |
|---|---|---|---|
| `XLEN` / `VLEN` | 64 / 128 | 冻结 | R3S1 表 1.1（PDF p30 / printed 3）；§2.2.4（PDF p38 / printed 11） |
| `PA_W` | 40 | 40 / 48 | R3S1 表 1.1（PDF p30 / printed 3）；A-23 |
| `L1_KB` | 64 | 固定（无容量宏） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:124-136` |
| `L1_WAYS` / `L1_LINE` | 8 / 64B | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:125,132` |
| `L1_SETS`（推导） | 128 | 固定（64KB ÷ (8 × 64B) = 128） | 同上 |
| `MSHR_NUM` | D 16 / I 8 | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:95-96` |
| `IFU_MSHR` | 4 | 2 / 4 | 【设计选择】M-C-02（I 侧回填 1 行/拍 + 预取 1 行） |
| `WBUF_DEPTH` | 8 | 4 / 8 | A-34；R3S1 §1.2.2（PDF p29 / printed 2）「读写各 8 路并发」 |
| `LQ_DEPTH` / `SQ_DEPTH` | 128 / 96 | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:93-94` |
| `LD_PIPE_NUM` / `VEC_PIPE_NUM` | 2 / 1 | 冻结 | R3S1 §2.2.4（PDF p38 / printed 11） |
| `PREFETCH_CH` | 8 | 冻结 | R3S1 §1.2.2（PDF p29 / printed 2）；§7.5.2（PDF p95 / printed 68） |
| `PREFETCH_STRIDE_MAX` | 32 行 | 冻结 | R3S1 §7.5.2（PDF p95 / printed 68） |
| `UTLB_ENTRIES`（I/D 各） | I 32 / D 48 | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:189-190` |
| `JTLB_WAYS` | 8 | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:191`、`@spec-ref rtl/mmu/openpif_mmu_pkg.sv:39-41` |
| `JTLB_ENTRIES` | 1024（8 路） | 固定 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:191`、`@spec-ref rtl/mmu/openpif_mmu_pkg.sv:39-41` |
| `PMP_ENTRIES` | 16 | 8/16/32/64 | R3S1 表 1.1（PDF p30 / printed 3）；§6.4.1（PDF p84 / printed 57） |
| `EPMP_EN` | 1 | 0 / 1 | R3S1 表 1.1（PDF p32 / printed 5，Smepmp 为可选项）；§19.1.4.2（PDF p375 / printed 348） |
| `SV48_EN` | 0（W0 = SV39） | 0 / 1 | R3S1 表 1.1（PDF p30 / printed 3） |
| `ROB_ID_W` | 7（ROB=128） | 由 `openpif_idu` 定义 | A-01；`mas_frontend.md` §7.4（`rob_idx` 7 bit） |

### 1.3 位宽自洽核对表

本表的用途：把所有**跨 block 位宽**的断言集中一处，任一改动必须同步本表。表中「依据」列写对端文档章节或手册页；「核对」列写算术。

| # | 检查项 | 声明位宽 | 自洽性核对 | 依据 |
|---|---|---|---|---|
| W-1 | `uop` bundle | **448** | 64(`pc`)+32(`insn`)+1(`len`)+10(`op`)+8(`rd_ptag`)+8(`rs1_ptag`)+8(`rs2_ptag`)+8(`rs3_ptag`)+64(`src1`)+64(`src2`)+64(`src3`)+64(`imm`)+7(`rob`)+5(`sq`)+3(`rm`)+8(`tag`)+17(`vcfg`)+6(`flags`) = 441，+7(预留) = **448** | §2.3；`mas_frontend.md` §7.4（唯一字段集）；Main D-19（两拍承载矢量操作数） |
| W-2 | `uop_src1/2/3`（每拍） | 64 / 64 / 64 | VLEN=128，**两拍拼装**：第 0 拍 = 低 64、第 1 拍 = 高 64（`uop_imm` 同拍承载 `v0[63:0]` / `v0[127:64]`）；两拍 `pc/rob_idx/tag` 相同，末拍由既有 `uop_flags.is_grp_last` 标识 | §2.3、§2.7；Main D-19 |
| W-3 | `lsu_idu_wb_data` | 128 | = `vu_idu_wb_data` 128（`vu`/`lsu` 两路同宽）；标量 load 用低 64 bit、高 64 bit 驱 0。**写回侧不随 D-19 收窄**（uop 走两拍，写回仍一拍 128 bit） | `mas_frontend.md` §7.4；Main D-19 |
| W-4 | `lsu_l1d_req_wdata` / `req_wstrb` | 256 / 32 | `wstrb` 每 bit 掩 1 字节 → 32 bit 掩码覆盖 32 B = 256 bit，与「写最大 256 bit、任意字节组合」一致；有效位数由 `req_size` 决定（§2.9 编码表） | §7.3.1（PDF p91 / printed 64）；`sram_list.md` U-12 |
| W-5 | `lsu_l1d_resp_rdata` | 128 | 读最大 128 bit（B/H/W/D/Q + 16B 向量块）→ 读请求 `req_size` 只允许 ≤16B（编码表见 §2.9） | §7.2.1（PDF p88）、§7.3.1（PDF p91） |
| W-6 | `lsu_l1d_req_attr` | 4 | `{SO, C, PBMT[1:0]}` = 1+1+2；`PBMT` 2 bit 取自表 6.4 的 4 个编码 | 表 6.4（PDF p81 / printed 54） |
| W-7 | `lsu_l1d_req_pa` / `dtlb_resp_pa` / `l1d_bus_*_addr` | `PA_W`(40) | 三处同一参数；PA48 配置下同为 48 | 表 1.1（PDF p30 / printed 3）；A-23 |
| W-8 | `cause` | 5 | 需容纳 1/5/7/12/13/15 → ⌈log2(16)⌉ = 4，取 5 bit 与 `lsu_idu_wb_cause`/`itlb_resp_cause` 同宽；中断位不在此总线（由 IDU 的 `trap_cause` 拼） | 表 5.1（PDF p72 / printed 45）；`mas_frontend.md` §7.4 |
| W-9 | `csr_mmu_satp` | 64 | MODE 4 + ASID 16 + PPN 44 = 64 | 图 6.4（PDF p83 / printed 56） |
| W-10 | `csr_mmu_pmpcfg` | 128 = 16×8 | 每项 8 bit（`L`+2 保留+`A[1:0]`+`X`+`W`+`R`）；16 项 = `pmpcfg0`(项 0–7) + `pmpcfg2`(项 8–15) 各 64 bit | 表 4.3（PDF p63 / printed 36）；表 6.7（PDF p85） |
| W-11 | `csr_mmu_pmpaddr` | 608 = 16×38 | `pmpaddr = pa[PA_W-1:2]` → 40−2 = 38 bit；NAPOT 解码只用 `[37:9]`（`[8:0]` 忽略）→ 落在 38 bit 内 | §6.4.2.2（PDF p87 / printed 60）；表 6.8（PDF p85–p86）；`memory_model.md` M-U8 |
| W-12 | `csr_mmu_mseccfg` | 3 | `{RLB, MMWP, MML}` = 3，与图 19.8 的 bit2/1/0 一一对应 | 图 19.8（PDF p375 / printed 348） |
| W-13 | `itlb_req_asid` / `dtlb_req_asid` | 16 / 16 | 两侧同宽且同源 = `satp.ASID`（16 bit，W-9） | 图 6.4（PDF p83）；`mas_frontend.md` §7.1 |
| W-14 | `itlb_req_priv` / `dtlb_req_priv` / `csr_mmu_priv(_eff)` | 2 / 2 / 2 | 编码 U=0/S=1/M=3、2 保留 → 2 bit 足够；`dtlb_req_priv` = `csr_mmu_priv_eff`（MPRV 生效后），`itlb_req_priv` = `csr_mmu_priv` | `mas_frontend.md` §7.1；PDF p367 / printed 340；`mas_backend.md` §8.8 |
| W-15 | `dtlb_resp_perm` / `itlb_resp_perm` | 4 / 3 | D 侧 `{R,W,X,U}` 四位；I 侧 `{X,R,W}`（无 U 位，U 位只参与 §3.4 的 U/SUM 判定，不外送） | 表 6.3（PDF p80–p81） |
| W-16 | `l1i_resp_data` / `l1i_l2_refill_data` | 128 / 128 | 取指 16B/拍 → 128 bit；行填充 4 拍 × 128 = 512 bit = 64B | 表 1.1；`mas_frontend.md` §7.1 |
| W-17 | `l1d_bus_r_data` / `w_data` / `w_strb` | 128 / 128 / 16 | 外部总线 128 bit（W-4 的 16B/拍）= 16 字节掩码 → `wstrb` 16 bit；64B 行 = 4 拍 | §11.1.1（PDF p127 / printed 100）；§11.1.3（PDF p128 / printed 101） |
| W-18 | `l1d_l2_req_wdata` / `wstrb` / `rsp_rdata` | 128×2 / 16×2 / 128×2 | 每 bank 128 bit（`PA[6]` 选 bank），双 bank 并行 = 256 bit/拍；单行填充 4 拍/行；2 bank 可同填 2 行。L2 侧对应 `l2_ciu_*`，同宽 | §2.3.2（PDF p39 / printed 12，L2 1024 bit/拍）；`mas_backend.md` §5.7 |
| W-19 | `uop_sq_idx` / `uop_rob_idx` / `lsu_l1d_req_id` | 5 / 7 / 6 | LQ/SQ=32 → 5 bit；ROB=128 → 7 bit；请求 ID 需覆盖 LQ+SQ+MSHR 的在飞项（≤64）→ 6 bit | §1.2、§2.1 |
| W-20 | `lsu_lrsc_mon_size` / `lsu_l1d_req_size` | 3 / 3 | 复用同一 size 编码；LR/SC/AMO 只允许 4B/8B（`010`/`011`） | §2.7、§2.9 |
| W-21 | `l1i_err_index` / `l1d_err_index` | 8（`IDX_W`） | 32KB → 256 set = 8 bit；64KB 配置 → 512 set = 9 bit，故端口宽度为参数 `IDX_W`，W0 例化 8 | §4.1、§5.1 |


## 2 LSU（`openpif_lsu`）

### 2.1 队列与职责

| 结构 | 深度 | 职责 | 依据 / 说明 |
|---|---|---|---|
| LQ（load queue） | 32（推导） | 记录在飞 load：VA/PA、size、符号、ROB 标签、完成位 | 【设计选择】M-L-01：双发射 × 退休窗口约 16 拍的在飞量留 2× 余量 |
| SQ（store queue） | 32（推导） | 记录已发射未退休 store 的数据与地址，退休后转 drain | 同上；`R3S1 §2.2.4`（PDF p38 / printed 11）「全乱序执行」 |
| SQ drain 指针 | — | 按程序序把已退休 store 送入 L1D | `R3S1 §7.3.1`（PDF p91 / printed 64）写回 + 写分配 |
| 写合并逻辑 | 每拍 ≤2 组合并 | 同拍/相邻同块 store 合并为 ≤256 bit 单次写（字节掩码） | `R3S1 §7.3.1`（PDF p91 / printed 64）「每次写最大 256 bit，任意字节组合」；§1.2.2（PDF p29 / printed 2）「支持写合并」 |
| 预取引擎 | 8 通道 | stride 检测 + 预取请求 | `R3S1 §7.5.2`（PDF p95 / printed 68） |
| 地址属性缓存 | 8 项 | sysmap 段号/PBMT 的 PA→(SO,C) 小缓存 | `R3S1 §6.1.1`（PDF p76 / printed 49）；§6.1.3（PDF p77–p79 / printed 50–52） |
| 异常生成 | — | cause 4/5/6/7/13/15 与 `mtval`（12 为取指页面错误，由 IFU 侧产生，不经 LSU） | R3S1 表 5.1/5.2（PDF p72–p73 / printed 45–46） |

### 2.2 发射与流水级

标量 load/store **双发射**、矢量 load/store **单发射**、全部访存**全乱序执行**（`R3S1 §2.2.4`，PDF p38 / printed 11）；数据吞吐「一个周期存取一个数据」（同上）。

| 级 | 名称 | 动作 | 备注 |
|---|---|---|---|
| L0 | DIS | 从 `idu_lsu0/1` 接收（最多 2 条/拍）；矢量访存复用同一对端口、单发射 | 满则 `idu_lsu0/1_rdy_o=0` |
| L1 | AG | 逐端口独立 AGU 算 VA；同时把 VA 送 D-uTLB | D-uTLB 命中当拍得 PA（`R3S1 §6.2.2`，PDF p79 / printed 52） |
| L2 | IDX | PA 送 L1D 索引与 tag 读（PIPT） | `R3S1 §7.3.1`（PDF p91 / printed 64） |
| L3 | DAT | SRAM `Q` 当拍有效（1 cycle latency，`sram_list.md` §1.1） | 路选择需 tag 比较结果 |
| L4 | FMT | ECC 校验/纠错、窄化、符号/零扩展、对齐、写回 | `R3S1 §7.3.1`（PDF p91 / printed 64）读宽度 ≤128 bit |

- **load 命中延迟 = 4 拍**（L1→L4），此后进入写回仲裁；写回走 `lsu_idu_wb_*` **单通道**（`mas_frontend.md` §7.4），两端口同拍完成时按端口 0 → 端口 1 分两拍送（【设计选择】M-L-04）。
- **store 不产生 WB**，退休点只提交「store 已入 SQ」；数据可见性由 SQ drain 保证（`R3S1 §7.3.1`，PDF p91 / printed 64）。
- **同地址保序**：LSU 对同地址的 load/store 保序（`R3S1 §6.1.2`，PDF p77 / printed 50），不同地址可乱序（同上）；实现用 SQ 的 age 比较做依赖检测。
- **store-to-load 转发**：完全覆盖（同地址且字节全包含）当拍转发；部分重叠时该 load 停顿至更老 store 落入 L1D 后重放（【设计选择】M-L-04；手册未定义重叠转发粒度）。

### 2.3 发射/退休/冲刷接口（`openpif_lsu` ↔ `openpif_idu`/`openpif_rtu`）

**契约来源**：字段名与字段集**逐字**取 `mas_frontend.md` §7.4 的唯一集（C-1/D-11：前端短名 + `uop_` 前缀；含 `uop_rs3_ptag`/`uop_rm`，本块不使用但必须存在）；bundle 位宽按 **Main D-19 裁决 = 448 bit、矢量操作数两拍承载**（覆盖 C-8 的 512 bit/128 bit `src3` 单拍方案，`mas_backend.md` `D-MAS-BE-22` 同记录）。

- **矢量 uop 两拍承载（Main D-19）**：矢量运算与矢量访存 uop 在 `idu_lsu0/1` 上占**连续 2 拍**。第 0 拍：`src1..3` = 低 64 bit 切片、`imm` = `v0[63:0]`；第 1 拍：`src1..3` = 高 64 bit 切片、`imm` = `v0[127:64]`（`vm=1` 时第 1 拍 `imm` 忽略）。两拍的 `pc`/`rob_idx`/`tag`/`vcfg`/`uop_op` 相同；**不新增 beat 字段**，第 2 拍由既有 `uop_flags.is_grp_last` 标识。LSU 在 L0 级缓冲第 1 拍，拼成 128 bit 后**单发射**（§2.7）：第 2 拍被接收前 `idu_lsu0/1_rdy_o` 不得拉高；唯一可中断两拍的是 `idu_lsu_flush_vld_o`（丢弃缓冲并释放）。
- **PRF 位置（C-2 裁决）**：PRF 位于 IDU/RTU 侧（`R3S1 §2.2.5`，PDF p38 / printed 11），`uop` 的 `uop_src1/2/3` **携带操作数数据**；LSU **没有 PRF 读口**，任何情况下不回读寄存器堆，只按 ptag 回送写回结果。
- **发射端口（C-3 裁决）**：全核共 **10** 个执行端口 `alu0/alu1/mul/div/bru/falu/fma/fdiv/lsu0/lsu1`（**无 ALU2**，与 `R3S1 §1.2.2` PDF p29 / printed 2 的「10 执行端口」一致）；LSU 占 **p8 = lsu0、p9 = lsu1**，矢量访存复用这两个端口但只允许单发射（§2.7）。
- 名字后缀按 `mas_frontend.md` 的约定（`_o`/`_i` 相对 **IDU**）；下表「方向」列按 **LSU 视角**给出。

每端口 3 条信号：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `idu_lsu0_vld_i` / `idu_lsu1_vld_i` | I | 1 / 1 | `clk` | 0 | 发射有效（p8 / p9） |
| `idu_lsu0_rdy_o` / `idu_lsu1_rdy_o` | O | 1 / 1 | `clk` | —（组合） | LSU 可接收；LQ/SQ 满、MSHR 满或依赖未解时拉低 |
| `idu_lsu0_uop_i` / `idu_lsu1_uop_i` | I | 448 / 448 | `clk` | 0 | uop bundle（下表，位宽合计见 §1.3 W-1）；矢量 uop 占该端口连续 2 拍 |

`uop` 字段（位宽取自 `mas_frontend.md` §7.4；本块使用部分）：

| 字段 | 宽 | LSU 用途 |
|---|---|---|
| `uop_pc` | 64 | 指令 PC（异常时 `mepc`） |
| `uop_insn` | 32 | 规范编码（压缩已展开）：解出 size、符号扩展、AMO 类型 |
| `uop_len` | 1 | 0=16 bit、1=32 bit |
| `uop_op` | 10 | 微操作：LD / ST / AMO / LR / SC / 向量访存 / fence / SYNC / cache 操作 |
| `uop_rd_ptag` | 8 | load 目的 ptag；0 = 不写回 |
| `uop_rs1_ptag` / `uop_rs2_ptag` / `uop_rs3_ptag` | 8 / 8 / 8 | 源 ptag（仅用于记分牌释放，不产生读口）；`rs3_ptag` 本块不使用，但随 bundle 在位 |
| `uop_src1` / `uop_src2` | 64 / 64 | **操作数数据**：基址 / 标量 store 数据；矢量时 = 本拍的 `vs1`/`vs2` 64 bit 片段 |
| `uop_src3` | 64 | 第三源（每拍 64 bit）：矢量 `vd`/`vs3` 的本拍片段，两拍拼成 128 bit（Main D-19） |
| `uop_imm` | 64 | 已符号扩展/移位的立即数；`is_vec=1` 时第 0 拍承载 `v0[63:0]`、第 1 拍承载 `v0[127:64]`（`vm=1` 时第 1 拍该字段忽略） |
| `uop_rob_idx` | 7 | ROB 项号（ROB=128）；两拍相同 |
| `uop_sq_idx` | 5 | 访存队列槽号（与 LQ/SQ=32 对齐，§2.1）；两拍相同 |
| `uop_rm` | 3 | 浮点舍入模式；本块不使用（随 bundle 透传） |
| `uop_tag` | 8 | 分支/异常恢复标签，即冲刷界（与 `idu_lsu_flush_tag_o` 比对）；两拍相同 |
| `uop_vcfg` | 17 | `{vsew[2:0], vlmul[2:0], vl[7:0], vta, vma, vm}`（矢量访存）；两拍相同 |
| `uop_flags` | 6 | `{is_vec, is_fp, is_cop, is_atomic, is_grp_last, serial}`；`is_grp_last=1` 标矢量 uop 的第 2 拍（沿用既有字段，不新增 beat 位） |
| 预留 | 7 | 本块不消费；M2 起不得改宽度。字段合计 64+32+1+10+8+8+8+8+64+64+64+64+7+5+3+8+17+6 = 441，+7 预留 = **448**（§1.3 W-1，与 `mas_frontend.md` §7.4 逐字一致） |

写回通道（LSU → IDU）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `lsu_idu_wb_vld_i` | O | 1 | `clk` | 0 | load 写回有效 |
| `lsu_idu_wb_ptag_i` | O | 8 | `clk` | 0 | 目的 ptag |
| `lsu_idu_wb_data_i` | O | 128 | `clk` | 0 | load 数据（已对齐/扩展）：向量/段式 load 用完整 128 bit（VLEN=128），标量 load 只用 `[63:0]`、`[127:64]` 驱 0；与 `vu_idu_wb_data_i` 同宽（§1.3 W-3；uop 两拍但写回仍单拍 128 bit，Main D-19） |
| `lsu_idu_wb_rob_i` | O | 7 | `clk` | 0 | ROB 项号 |
| `lsu_idu_wb_exc_i` | O | 1 | `clk` | 0 | 异常标记（cause 见下两行） |
| `lsu_idu_wb_cause_i` | O | 5 | `clk` | 0 | cause 4/5/6/7/13/15（12 = 取指页面错误不由 LSU 产生）；D-15 已由 `mas_frontend.md` §7.4 收录（5 bit） |
| `lsu_idu_wb_tval_i` | O | 64 | `clk` | 0 | `mtval` = 访问 VA（表 5.2，PDF p73 / printed 46）；D-15 同上 |
| `lsu_idu_wb_vstart_i` | O | 8 | `clk` | 0 | 逐元素访存异常时的 `vstart`（`vl` ≤ 256，8 bit）；与 `wb_exc/wb_cause` 同拍，`wb_vstart_vld` 为 1 时有效。BLK-01 后向量访存只走 LSU，`vstart` 由本块上报（`mas_backend.md` §8.8、`mas_frontend.md` §7.4 的 `vu_idu_wb_vstart_i` 同宽） |
| `lsu_idu_wb_vstart_vld_i` | O | 1 | `clk` | 0 | `vstart` 有效（仅 `is_vec=1` 的异常写回） |

递交、流控与屏障：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `lsu_idu_store_done_i` | O | 1 | `clk` | 0 | store 可退休（数据已进 SQ/WBUF） |
| `idu_lsu_store_commit_o` | I | 1 | `clk` | 0 | store 退休确认（SQ 出队条件） |
| `idu_lsu_sq_full_i` | O | 1 | `clk` | 0 | 队列满 → 停重命名/发射（IDU 的输入，LSU 输出） |
| `lsu_idu_idle_i` | O | 1 | `clk` | 1 | 无在途访存（`SYNC`/`fence` 顺序点） |
| `idu_lsu_drain_o` | I | 1 | `clk` | 0 | 异常/中断入口前排空 |
| `idu_lsu_fence_vld_o` | I | 1 | `clk` | 0 | `fence`/`fence.i`/`sfence` 退休确认（`R3S1 §6.1.2`，PDF p77 / printed 50） |
| `idu_lsu_fence_type_o` | I | 2 | `clk` | 0 | 0=`fence`、1=`fence.i`、2=`sfence.vma`、3=`sync.is` |
| `lsu_idu_fence_done_i` | O | 1 | `clk` | 0 | 屏障完成（SQ 空 + 在飞请求全部完成） |
| `idu_lsu_flush_vld_o` / `idu_lsu_flush_tag_o` | I | 1 / 8 | `clk` | 0 / 0 | 冲刷：丢弃 `uop_tag` 之后的 LQ/SQ 项；D-16 已由 `mas_frontend.md` §7.4 收录 |
| `lsu_satp_asid` | I | 16 | `clk` | 0 | `satp.ASID` 直连 → `dtlb_req_asid`（§3.2） |
| `lsu_priv_eff` | I | 2 | `clk` | 2'b11 | `csr_mmu_priv_eff`（MPRV 生效后的有效特权级，CSR 一处算出，§3.0）直连 → `dtlb_req_priv`；LSU **不做** MPRV 换算 |

- **特权级/权限判定的归属（BM-3 的 D 侧说明）**：LSU **只**把 `lsu_priv_eff`（= `csr_mmu_priv_eff`）与 `lsu_satp_asid` 直连成 `dtlb_req_priv`/`dtlb_req_asid`，**不做**任何特权级换算；`MPRV`/`SUM`/`MXR`/`TVM` 与页级权限判定全在 CSR/MMU（§3.0、§3.4）。LSU 侧不设 mstatus 位级端口（旧名 `lsu_priv_mprv`/`_sum`/`_mxr` 已删除；MPRV 已并入 CSR 的 `csr_mmu_priv_eff`，`mas_backend.md` §8.8 是唯一生产方）。
- 冲刷计数与 spec-fail 统计分别对应 `LSU SQ Discard Counter`(0x19)、`LSU SQ Data Discard Counter`(0x1A)、`LSU Spec Fail Counter`(0xA)（R3S1 表 15.9，PDF p167 / printed 140）。
- `SYNC`（`SYNC.IS/.I/.S/SYNC`）在 LSU 内执行：等待 `lsu_idu_idle_i` 与 SQ 排空后置 `lsu_idu_fence_done_i`；`.IS`/`.I` 额外请求清流水线重取（`R3S1 §6.1.2`，PDF p77 / printed 50）。

### 2.4 非对齐访问

| 情形 | 行为 | 依据 |
|---|---|---|
| `mxstatus.MM=1`（OPENPIFV3 默认 1）且属性 `SO=0` | 硬件拆分：按 8B 边界拆成 2 次访问（必要时跨 64B 行拆 2 次），load 拼接、store 分成两笔带字节掩码的写 | `R3S1 §19.4.1.1`（PDF p393 / printed 366） |
| `mxstatus.MM=1` 但属性 `SO=1`（Device） | **规格口径**：非对齐不支持（load → cause 4，store/AMO → cause 6），`mtval` = 访问 VA。**as-built（A-150）**：A-150 之后 SO 段的数据访问不再被 LSU 拦截成 access fault（走 NC 强序旁路，见下），而 RTL 的拆分判据只看 `mxstatus.MM` 与 AMO/LR/SC、**不看 PMA 属性** → SO 段的非对齐数据访问在 RTL 里同样被拆分（每片走旁路）；ISS 的 `unalignedAllowed` 仍要求每字节落在 RAM，因此这一组合（非对齐 + SO）两侧口径不同、目前无对拍用例（现有 `m3_misalign`/`m3_mem` 都在 RAM 段） | 同上；表 5.1/5.2（PDF p72–p73 / printed 45–46） |
| `mxstatus.MM=0` | 任何非对齐访问都产生 cause 4/6 | `R3S1 §19.4.1.1`（PDF p393 / printed 366） |
| 跨 4KB 页边界 | 两段分别翻译；任一页失败按 §3.4 的优先级报错 | `R3S1 §6.2.3`（PDF p82 / printed 55）；PMU 事件 `LSU Cross 4K Stall Counter`(0x17)（表 15.9，PDF p167 / printed 140） |
| 矢量非对齐 | 手册声明「性能优化的非对齐内存访问」，按元素/128 bit 分块处理 | `R3S1 §1.2.3`（PDF p30 / printed 3） |

- **异常优先级【设计选择】M-L-03**：跨页非对齐访问两段都出错时，**低地址段**的错误先报；同一段内 page fault 优先于 access fault（§3.4 顺序）。
- 非对齐拆分**不改变**体系结构可见的原子性要求：`AMO`/`LR`/`SC` 地址非对齐一律 cause 6，**不做拆分**（`R3S1 表 5.1`，PDF p72 / printed 45）。

**as-built（2026-11-13，A-99 落地）**：`rtl/core/openpif_lsu_m3.sv` 内的**独立拆分子状态机**
（`spl_st`：IDLE/TLB0/TLB1/L1D/RESP/CLEAN/ERR/DONE），与对齐通路的主 FSM 完全并行、
靠 `i_split`（core 在 EX 级算 `mxstatus.MM && !AMO/LR/SC`，随 MEM 级流水传递）互斥：

- 分片粒度是**贪心自然对齐分解**（1/2/4/8 B），不是文档原句的「按 8B 边界拆 2 次」：
  后者在 `sd @%8=5` 这类输入上会产生「跨界片」，而 L1D 要求一笔请求不跨 64 B 行。
  贪心分解的每一片都落在一个对齐的 8 B 容器内，因此不跨行，且分片数 ≤ 4。
- 跨 4 KB 页界：`SPL_TLB0` 翻译起始页、`SPL_TLB1` 翻译末字节所在页，**两页检查都在
  任何数据访问之前完成** → 异常时不存在部分写入（单测 T12 断言「零 L1D 请求」）。
- store 每个分片写后各做一次单行 clean（`SPL_CLEAN`），因此落盘顺序 = 分片顺序；
  `SO`（Device/强序）段的数据访问按 **A-150** 走「强序旁路（NC）」：不 cache、
  **不报 access fault**（每片经 L1D 旁路队列 → L2 NC 线性通路 → AXI）。
  **取指与 PTW 的 PTE 读仍按 SO 拒绝**（M-M-12，见 §4）。
- 保留集：拆分 store 一律清空保留（保守；清空只可能让后续 SC 失败，架构允许）。
- 周期：`uTLB` 命中 + cacheable 时，对齐 load 5–7 拍；拆分 load 每多一片 +~4 拍，
  跨页再多一次翻译（~2 拍）。

### 2.5 写合并与写缓冲

| 项 | 规格 | 依据 |
|---|---|---|
| 合并粒度 | 同一 32B 块内的多个 store 合并为一笔 ≤256 bit 写，字节掩码精确到 bit 组 | `R3S1 §7.3.1`（PDF p91 / printed 64）写最大 256 bit、任意字节组合 |
| 合并窗口 | 同拍发射的 2 条 + SQ drain 队列中相邻同块项 | `R3S1 §1.2.2`（PDF p29 / printed 2）「支持写合并」 |
| 反例（不合并） | `SO=1`（Device/强序）访问不合并；`SO=0` 但 `C=0`（NC）允许合并（总线侧 wstrb 可任意，`AxSIZE` 固定 4） | `R3S1 §11.3.3`（PDF p143 / printed 116） |
| 冲刷点 | `fence`/`SYNC`、cache 操作指令、`sfence.vma`、异常/中断、SQ 空、块地址变化 | `R3S1 §6.1.2`（PDF p77 / printed 50）；§18.4（PDF p317 / printed 290） |
| 写缓冲深度 | `WBUF_DEPTH=8` | A-34；`R3S1 §1.2.2`（PDF p29 / printed 2）写 8 路并发 |
| 自适应写分配 | `MHINT.AMR=1` 时连续多行 store 后关闭该页写分配，cache 无效/清除期间冻结 | `R3S1 §7.5.3`（PDF p96 / printed 69） |

- **与 `cache_mmu.md` U-01 的一致性**：W0 **不实现**独立的 non-cacheable 写合并缓冲（深度 >1），写合并只发生在「同拍/SQ 相邻 store → 一笔 ≤256 bit cache 写」这条通路上；对应 256 bit 写通路即 `R3S1 §7.3.1`（PDF p91 / printed 64）的最大写宽度。若后续要求独立 WC 缓冲，按 §9 升级为新的 A-NN。

### 2.6 8 通道 stride 预取

| 项 | 规格 | 依据 |
|---|---|---|
| 通道数 | 8（每通道记录 stride、方向、有效性） | `R3S1 §1.2.2`（PDF p29 / printed 2）；§7.5.2（PDF p95 / printed 68） |
| 触发 | load 缺失 + 连续两次同 stride 命中某通道 → 建立/推进该通道 | `R3S1 §7.5.2`（PDF p95 / printed 68） |
| stride 范围 | stride 绝对值 ≤ 32 行（64B），支持负 stride（反向预取） | 同上 |
| 预取条数 | `MHINT.D_DIS`：0→2 行、1→4 行、2→8 行、3→16 行（默认 0） | `R3S1 §19.4.1.6`（PDF p402 / printed 375） |
| 使能 | `MHINT.DPLD` 开关预取；`MHINT.D_DIS` 决定每次预取条数（见上一行） | `R3S1 §7.5.2`（PDF p95 / printed 68）；§19.4.1.6（PDF p402 / printed 375） |
| 边界 | 跨 4KB 页即停止；**不跨页** | `R3S1 §7.5.4`（PDF p96 / printed 69）以 4KB 为边界（L2 同规则，L1 沿用） |
| 冻结条件 | D-Cache 无效/清除期间停止预取 | `R3S1 §7.5.2`（PDF p95 / printed 68） |
| 预取对象 | 只预取到 L1D；请求可丢弃、低优先级，占用独立预取缓冲（2 项/通道） | 【设计选择】M-L-05 |

- 预取请求与 load 缺失共用 MSHR 名额时，**load 优先**；MSHR 满时预取请求直接丢弃（不重试）。
- 预取不产生异常：若 4KB 边界以外或属性 `SO=1`，直接放弃（`R3S1 §7.5.2`，PDF p95 / printed 68 的同页/安全语义）。

### 2.7 原子、LR/SC 与向量访存

| 项 | 规格 | 依据 |
|---|---|---|
| AMO | `AMOSWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU.{W,D}` 在 LSU 内完成 read-modify-write；地址非对齐 → cause 6 | R3S1 表 5.1（PDF p72 / printed 45） |
| LR/SC | LR 置局部监测器（L1D 内，IDLE/EXCLUSIVE + 地址 + size）；SC 比对状态/地址/size 全匹配才写成功 | `R3S1 §7.3.3`（PDF p91–p92 / printed 64–65） |
| SC 失败条件 | 状态非 EXCLUSIVE、地址/Size 不匹配、D-Cache 未使能、他核写命中同 cacheline、进程切换 | 同上 |
| non-cacheable 页 | LR 同时置局部与全局监测器（全局在 L2）；SC 需两者都通过 | `R3S1 §7.3.3`（PDF p92 / printed 65） |
| 向量 | uop 两拍（每拍 64 bit 操作数）+ 单发射一次 128 bit 数据访问；支持 segment load/store 与 strided/indexed；支持 EEW 8/16/32/64 | `R3S1 §2.2.4`（PDF p38 / printed 11）；§1.2.3（PDF p30 / printed 3）；Main D-19 |
| 向量跨行 | 由 ADD 结果判断，按 64B 行边界拆分为多次 | `R3S1 §7.3.1`（PDF p91 / printed 64） |

**跨核 AMO 原子性（C2-2e，as-built）**：单核内 AMO 仍是「`LS_L1D` 读 → `openpif_amo_apply`
→ `LS_L1D` 写 → `LS_CLEAN`」的阻塞式 RMW；**多 hart 的串行化不在 LSU 内**，而是由 cluster
的 `openpif_coh_l2` 发一个**全局 AMO 令牌**（拓扑/握手/死锁分析见 `mas_cluster.md §4.7`）。
LSU 侧只加一个状态与两个动作：

* `i_amo_seq_en`（= 本核 `MSMPR.SMPEN`）为 1 且本笔是 9 类 RMW AMO 时，翻译通过后先进
  `LS_AMO_ACQ`：拉高 `o_amo_req_vld` / 给出 `o_amo_req_pa`，**不访问 L1D**，等
  `i_amo_gnt` 才进读相位（= 「拿到独占授权后再做本地 RMW」）；
* 令牌持有期 = `LS_AMO_ACQ` 起到 `o_done`（`LS_CLEAN` 完成或 `LS_ERR`）：L1D 拷回新值并
  clean 之后，`o_amo_req_vld` 才落下；异常路径同拍发 `o_amo_abort` 让序列器立即放令牌。

不变量（`mas_cluster.md §4.7` 的 @spec-invariant）：`N` 个 `SMPEN=1` 的 hart 各做 `M` 次
`amoadd` 同一地址 ⇒ 终值 `N*M*inc`，且旧值多重集恰为 `{0..N*M-1}`。`i_amo_seq_en=0`
（复位默认、单核、`m2_amo`）时**不进 `LS_AMO_ACQ`**，状态/拍数与 as-built 逐拍相同。

- **向量 128 bit 由两拍 uop 拼装（Main D-19）**：一条矢量访存 uop 占 `idu_lsu0/1` 连续 2 拍（§2.3）。L0 级把两拍切开的部分拼回 128 bit：数据侧 `{beat1.srcN, beat0.srcN}`（N=1/2/3），掩码侧 `v0[127:0] = {beat1.imm, beat0.imm}`（`vm=1` 时第 1 拍 `imm` 忽略、`v0` 取全 1）。拼装完成后**单发射**一笔 `lsu_l1d_req_size=3'b100`（16B）请求：`lsu_l1d_req_wdata[127:0]` 或 `lsu_l1d_resp_rdata[127:0]` 即该 16B 切片。
- **元素排列**：切片内元素按 `uop_vcfg.vsew` 自然排列（vsew=8 → 16 个、16 → 8 个、32 → 4 个、64 → 2 个），**不做跨元素重排**（元素顺序 = 内存字节序低位在前）。末元素不足 16B 时按 `vl` 算有效字节：读回后由 L4 的窄化/扩展路径掩码，写则用 `wstrb` 精确到字节。`v0` 掩码按元素位序取低 `vl` 位。
- **向量写**：`{beat1,beat0}` 的 `src1/2/3` 拼出本拍 16B 数据后驱动 `lsu_l1d_req_wdata[127:0]`，高 128 bit 驱 0；单条向量 store **不使用** 256 bit 写通路（256 bit 只属于 §2.5 的写合并）。
- **向量 load 写回**：`lsu_idu_wb_data_i[127:0]` 承载整个 16B 切片（元素在切片内的位置即架构可见的位置），一条向量 load 的多个 16B 切片按 §2.2 的写回通道逐拍送出；标量 load 只用 `[63:0]`、`[127:64]` 驱 0。

### 2.8 缺失处理（MSHR）

| 项 | 规格 | 依据 |
|---|---|---|
| MSHR 数 | 8（参数 `MSHR_NUM`） | A-34；`R3S1 §11.1.2`（PDF p127 / printed 100）42 个全局 cacheable 读 |
| 合并 | 同 64B 行的多个缺失合并到同一 MSHR；部分行内数据可先用字节掩码返回 | `R3S1 §2.2.4`（PDF p38 / printed 11）「非阻塞访问 / 总线并行访问」 |
| 回填顺序 | 临界字优先（critical-word-first）；内部 `l1d_l2_*` 通路每 bank 128 bit/拍，**4 拍完成 64B 行**（双 bank 可同时填 2 行，合计 256 bit/拍） | `R3S1 §2.3.3`（PDF p39 / printed 12）「关键字优先」；§2.3.2（PDF p39 / printed 12，L2 1024 bit/拍） |
| 写回缓冲 | `WBUF_DEPTH=8`，脏行淘汰先入 WBUF 再出总线 | A-34 |
| 阻塞边界 | MSHR 满 → `idu_lsu0/1_rdy_o` 拉低（load 停顿）；store 可继续入 SQ | 【设计选择】M-L-02 |

```mermaid
stateDiagram-v2
  [*] --> IDLE
  IDLE --> LOOKUP : load_vld 且发出 L1D 索引
  LOOKUP --> HIT : tag 命中
  LOOKUP --> ALLOC : tag 缺失
  HIT --> IDLE : 数据经 ECC 校验后写回
  ALLOC --> MERGE : 同行 MSHR 已存在
  ALLOC --> BUSREQ : 分配到空闲 MSHR
  MERGE --> IDLE : 挂起项等待 MSHR 完成
  BUSREQ --> REFILL : 向 L2 发读 128 bit ×4 拍
  REFILL --> WBACK : 行内数据到齐
  WBACK --> FILL : 需淘汰脏行并入 WBUF
  WBACK --> DONE : 无需淘汰
  FILL --> DONE : 写回完成
  DONE --> IDLE : 释放 MSHR 并唤醒挂起项
  BUSREQ --> ERR : L2 返回 SLVERR 或 DECERR
  ERR --> DONE : 记 access fault cause 5/7
```

### 2.9 LSU 与 L1D 接口（`openpif_lsu` ↔ `openpif_l1d`）

**请求握手契约（`openpif_core` MEM 级 ↔ `openpif_lsu_m3`，2026-11-13 钉死）**

| 项 | 规则 |
|---|---|
| ready | **接口没有 `i_ready`**：`i_req` 是电平/脉冲输入，LSU 不反压 |
| 受理点 | **只有空闲态受理**：主通路 `st_q == LS_IDLE`（`i_req && !o_misaligned`）、拆分通路 `spl_st == SPL_IDLE`（`i_req && i_split`）。其余状态（TLB/L1D/RESP/CLEAN/ERR）**一律不受理** |
| 忙期脉冲 | 忙期到达的 `i_req` 脉冲被**直接丢弃**：不排队、不延后执行、也不报错 |
| 调用方义务 | 上游 **MUST** 等 `o_done`（或观测 `o_idle` 确认回到 IDLE）之后再发下一笔；core 由 MEM 级的 stall/`mem_busy` 保证这一点 |
| `o_idle` | 纯观测端口（只给单元 TB 做门控），**不得**参与控制逻辑 |
| 踩坑记录 | `tb_openpif_lsu_pma` 曾因 `run_mem` 在上一笔收尾拍打第二个 `i_req` 而永久挂死（脉冲被丢弃 → 永远等不到 `o_done`）；TB 已改为「等 idle → 拉 req 1 拍 → 等 `o_done` → 连空 2 拍」 |

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `lsu_l1d_req_vld` | O | 1 | `clk` | 0 | 访存请求有效 |
| `lsu_l1d_req_rdy` | I | 1 | `clk` | —（组合） | L1D 可接收（与 PTW 端口仲裁后） |
| `lsu_l1d_req_pa` | O | `PA_W` | `clk` | 0 | 物理地址（已由 D-uTLB 翻译） |
| `lsu_l1d_req_op` | O | 2 | `clk` | 0 | 00=读, 01=写, 10=AMO/RMW, 11=LR/SC |
| `lsu_l1d_req_size` | O | 3 | `clk` | 0 | 传输字节数编码（下表）；**读/RMW 只允许 `000`–`100`**，`101` 仅用于写合并 |
| `lsu_l1d_req_wdata` | O | 256 | `clk` | 0 | 写数据（只写 `req_size` 对应的低 `8×2^size` 位有效；合并写用满 256 bit，标量/向量写只用 `[127:0]`） |
| `lsu_l1d_req_wstrb` | O | 32 | `clk` | 0 | 字节掩码（每 bit 掩 1 字节，`sram_list.md` U-12）；有效位数 = `2^req_size`，其余位恒 0 |
| `lsu_l1d_req_attr` | O | 4 | `clk` | 0 | `attr[3]=SO`、`attr[2]=C`、`attr[1:0]=PBMT`（0=PMA/1=NC/2=IO/3=保留，表 6.4）；`PBMT` 由 MMU 按 `menvcfg.PBMTE` 覆盖后给出（§3.6） |
| `lsu_l1d_req_bypass` | O | 1 | `clk` | 0 | 1 = 非 cacheable，旁路到总线；**恒等于** `~attr[2] \| (attr[1:0]!=0)`（L1D 侧同时按 attr 复核，不一致触发断言） |
| `lsu_l1d_req_id` | O | 6 | `clk` | 0 | LQ/SQ 项编号（响应匹配） |
| `lsu_l1d_resp_vld` | I | 1 | `clk` | 0 | 读数据/写完成返回 |
| `lsu_l1d_resp_rdata` | I | 128 | `clk` | UNKNOWN | 读数据：低 `8×2^size` 位有效，其余位 UNKNOWN；因读/RMW 的 `size≤16B`，128 bit 恒够（§1.3 W-5） |
| `lsu_l1d_resp_way` | I | 1 | `clk` | 0 | 命中路 |
| `lsu_l1d_resp_hit` | I | 1 | `clk` | 0 | 1 = 命中（0 = 走了缺失/旁路通路） |
| `lsu_l1d_resp_err` | I | 2 | `clk` | 0 | 00=无, 01=1bit 已纠, 10=2bit（触发中断 16）, 11=保留 |
| `lsu_l1d_resp_id` | I | 6 | `clk` | 0 | 对应请求编号 |
| `lsu_l1d_miss_vld` / `lsu_l1d_miss_row` | I | 1/`PA_W` | `clk` | 0/0 | 行缺失与所属行号（供预取引擎） |
| `lsu_lrsc_mon_req` | O | 2 | `clk` | 0 | 00=清, 01=LR 置位, 10=SC 检查 |
| `lsu_lrsc_mon_addr` / `lsu_lrsc_mon_size` | O | `PA_W`/3 | `clk` | 0/0 | 监测器地址与大小；`size` 复用下表的 `req_size` 编码，LR/SC/AMO **只允许** `010`（4B）/`011`（8B） |
| `lsu_lrsc_mon_ok` | I | 1 | `clk` | 0 | SC 检查结果 / LR 置位确认 |
| `lsu_amo_req_vld` | O | 1 | `clk` | 0 | **C2-2e**：AMO 令牌请求电平（`LS_AMO_ACQ` 起到该笔 `o_done`），见 §2.7 |
| `lsu_amo_req_pa` | O | `PA_W` | `clk` | 0 | **C2-2e**：AMO 的 PA（对齐访问，比较用 `[PA_W-1:6]`） |
| `lsu_amo_req_cach` | O | 1 | `clk` | 0 | **C2-2e**：本笔 AMO 的写会产生 store 广播（`pbmt==0 && !pma_nc && pma_sh`，与 CIU 的 `o_ciu_st_vld` 判定同源），序列器据此决定是否等尾判据 |
| `lsu_amo_abort` | O | 1 | `clk` | 0 | **C2-2e**：1 拍放弃脉冲（RMW 在持有令牌期间遇访问错误） |
| `lsu_amo_gnt` | I | 1 | `clk` | 0 | **C2-2e**：独占授权电平；`SMPEN=0` 时上游恒 1 |

**`lsu_l1d_req_size` 编码表（BM-4）**

| `req_size` | 字节数 | 允许的 `req_op` | `wdata` 有效位 | `wstrb` 有效位 | `resp_rdata` 有效位 |
|---|---|---|---|---|---|
| `000` | 1 | 读/写 | `[7:0]` | `[0]` | `[7:0]` |
| `001` | 2 | 读/写 | `[15:0]` | `[1:0]` | `[15:0]` |
| `010` | 4 | 读/写/AMO/LR/SC | `[31:0]` | `[3:0]` | `[31:0]` |
| `011` | 8 | 读/写/AMO/LR/SC | `[63:0]` | `[7:0]` | `[63:0]` |
| `100` | 16 | 读（含向量块）/写 | `[127:0]` | `[15:0]` | `[127:0]` |
| `101` | 32 | **仅写**（§2.5 的写合并） | `[255:0]` | `[31:0]` | 不使用（无读回） |
| `110`/`111` | — | 保留 | — | — | 协议违规：不发出，L1D 侧断言捕获 |

- **口径**：`req_size` 是**本次线上传输的字节数**，不是指令宽度。非对齐访问按 §2.4 拆成多笔后，除「末笔」外每笔的 size 都取拆分边界处的自然对齐宽度。

**成对访存（XTheadMemPair：`th.ldd/lwd/lwud/sdd/swd`）的 LSU 口径**

| 项 | 规则 | 依据 |
|---|---|---|
| 拆法 | 一条指令 = **两笔相邻访问**（相距 `size`），在 core 的 MEM 级顺序发出（复用同一 LSU 口，`i_req` 保持到第二笔完成） | R3S1 表 3.8「拆分为两条 load/store」 |
| 地址 | 第 1 笔 `rs1 + (imm2<<shift)`，第 2 笔 `+size`；`shift = log2(2*size)`（64 位对 4、字对 3） | thead-extension-spec 第 10 章 |
| `req_size` | 64 位对 = `011`(8B)、`lwd` = `010`(4B, 符号扩展)、`lwud` = `010`(4B, 零扩展) | §2.5 的扩展口径 |
| 对齐 | 两笔地址同余（相距 = size），只判起始地址：64 位对需 8B、字对需 4B 对齐 | §2.4 |
| 原子性 | **不要求**：两笔之间可被中断/异常打断的前提不成立——本核 `mem_busy=1` 期间 `ex_hold=1`，`intr_take` 被抑制，因此中断只会在**两笔都完成之后**响应（对软件等价于原子且更强） | R3S1 表 3.8（不承诺原子） |
| 异常 | 第一笔失败 → 一笔都不发（`mtval = 起始 VA`）；load 对任一笔失败 → 两个目的寄存器都不写；store 对第二笔失败 → 第一笔**已落盘**（等价两条独立 store），`mtval = addr+size` | 「两条对应 load/store」语义 |
| 写回 | load 对需要**两个 GPR 写口**（`rd1`=bits11:7、`rd2`=bits24:20，同拍写不同表项）；retire trace 只报一个 `rd/wdata`，口径 = ISS 的「最后一次 `SetReg`」= `rd2`（`rd2=x0` 时退化为 `rd1`） | `iss_contract.md §4` |
| 延迟 | `2 ×` 单笔延迟；store 对每笔后各做一次单行 clean（每次 +≈4 拍） | §2.9 的 store→clean |

上述规则已在 ISS 落地并由 `verification/testcases/directed/m3_xt_pair` 的对拍口径固定；RTL 落地的逐处补丁见 `设计计划文档（）`。
- 读、AMO/RMW、LR/SC **不得**出现 `req_size=101`（否则 128 bit 的 `resp_rdata` 无法承载 —— 这正是 BM-4 关闭的位宽缺口）；该约束在 LSU 侧与 L1D 侧各设一条断言（A-LSU-11）。

### 2.10 与 L2/总线接口与 outstanding

| 项 | 数值 | 依据 |
|---|---|---|
| 每核 NC/Device 读 outstanding | 7 | R3S1 表 11.1（PDF p127 / printed 100） |
| 每核 NC/Device 写 outstanding | 12（其中 Device ≤8） | 同上 |
| 全局 cacheable 读 outstanding | 42（28 读/写数据+TLB+取指回填/L2 预取；14 写数据回填 L2） | `R3S1 §11.1.2`（PDF p127 / printed 100） |
| 全局 cacheable 写 outstanding | 32 | 同上 |
| 每核读写并发 | 读 8 / 写 8 | `R3S1 §1.2.2`（PDF p29 / printed 2） |
| ARID/AWID | 按 `R3S1` 表 11.2/11.3 编码；SoC 不得依赖具体 ID 值 | `R3S1 §11.1.2`（PDF p128 / printed 101） |
| 非 cacheable normal memory 写 | 允许写 merge，`wstrb` 任意、`AxSIZE` 固定 4 | `R3S1 §11.3.3`（PDF p143 / printed 116） |

**分层口径（BM-5）**：本文件涉及三条物理通路，宽度不同、**不得混用信号名**。外部总线一律 128 bit（`R3S1 §11.1.1`，PDF p127 / printed 100「支持 128 位总线宽度」），L1↔L2 内部通路按 bank 组织（128 bit/拍/bank，双 bank 合计 256 bit/拍，对齐 `mas_backend.md` §5.7 的 `l2_req_*`/`l2_rsp_*`）。

| 通路 | 信号前缀 | 数据宽度 | 64B 行填充拍数 | 依据 |
|---|---|---|---|---|
| 外部总线（`openpif_l1d`→`openpif_busif`→ACE/AXI 主口） | `l1d_bus_*` | 128 bit（`wstrb` 16 bit） | 4 拍（`AxLEN=3`，枚举值 4；`AxSIZE=4`=16B/拍） | §11.1.1（PDF p127）、§11.1.3（PDF p128 / printed 101「LEN 支持 1 或 4」「SIZE 支持四字…」） |
| L1D ↔ L2 内部（经 CIU 一致性通路） | `l1d_l2_*` | 128 bit × 2 bank（`PA[6]` 选 bank） | 每 bank 4 拍/行，2 bank 可并行填 2 行 | §2.3.2（PDF p39 / printed 12，L2 1024 bit/拍）；`mas_backend.md` §5.7 |
| L1I ↔ L2 内部 | `l1i_l2_refill_*` | 128 bit | 4 拍（§4.5） | 同上；`mas_frontend.md` §7.1 |

- **拓扑归属（C-01）不在本文件裁决**：本文件只冻结**通路的宽度、命名与拍数**（上表），L1↔L2 与 L1→总线 的归属以 `architecture.md`/`mas_backend.md` 的 C-01 裁决为准。当前的宽度前提是：L1 缺失一律进 L2（严格 Inclusive，`R3S1 §7.4.1` PDF p92 / printed 65），L2 的请求/响应按 `PA[6]` 分 2 bank、每 bank 128 bit（`mas_backend.md` §5.7 的 `l2_req_*`/`l2_rsp_*`）；外部总线恒 128 bit（PDF p127）。若 C-01 最终把 NC/Device 旁路改为 L1D 直连总线，则只需把该笔请求的落点从 `l1d_l2_*` 改为 `l1d_bus_*`，**宽度与拍数不变**（两者同为 128 bit/拍、4 拍/行）。M1 直通模式（L1 关闭）下 `l1d_bus_*` 直接对外，同宽度。

外部总线（AXI/ACE 类，128 bit）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `l1d_bus_ar_vld` / `l1d_bus_ar_rdy` | O/I | 1/1 | `clk` | 0/—（组合） | 读地址通道 |
| `l1d_bus_ar_addr` | O | `PA_W` | `clk` | 0 | 行地址或 NC 访问地址（16B 对齐） |
| `l1d_bus_ar_id` | O | 8 | `clk` | 0 | 按表 11.2 编码（cacheable/NC/SO/抢锁） |
| `l1d_bus_ar_len` | O | 8 | `clk` | 0 | cacheable 行填充 INCR：`AxLEN=3`（4 拍 × 128 bit = 64B，手册记作「LEN=4」）；NC 单拍 `AxLEN=0` |
| `l1d_bus_ar_size` | O | 3 | `clk` | 4（常量） | 固定 `3'b100`（16B/拍）；与 `wstrb` 任意字节组合的 NC 写规则并存（§11.3.3，PDF p143 / printed 116） |
| `l1d_bus_r_vld` / `l1d_bus_r_rdy` | I/O | 1/1 | `clk` | 0/—（组合） | 读数据通道（**128 bit/拍**，4 拍/行） |
| `l1d_bus_r_data` / `l1d_bus_r_resp` / `l1d_bus_r_last` | I | 128/2/1 | `clk` | UNKNOWN/0/0 | 数据、响应（OKAY/SLVERR/DECERR）、行末拍 |
| `l1d_bus_aw_vld` / `l1d_bus_aw_rdy` | O/I | 1/1 | `clk` | 0/—（组合） | 写地址通道 |
| `l1d_bus_aw_addr` / `l1d_bus_aw_id` | O | `PA_W`/8 | `clk` | 0/0 | 写地址与 ID（表 11.3） |
| `l1d_bus_aw_len` | O | 8 | `clk` | 0 | 脏行写回 `AxLEN=3`（4 拍），NC 单拍 `AxLEN=0` |
| `l1d_bus_w_vld` / `l1d_bus_w_rdy` | O/I | 1/1 | `clk` | 0/—（组合） | 写数据通道 |
| `l1d_bus_w_data` / `l1d_bus_w_strb` / `l1d_bus_w_last` | O | 128/16/1 | `clk` | 0/0/0 | 写数据、16 字节掩码、末拍 |
| `l1d_bus_b_vld` / `l1d_bus_b_resp` | I | 1/2 | `clk` | 0/0 | 写响应 |

L1D ↔ L2 内部通路（256 bit/拍聚合，2 bank）：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `l1d_l2_req_vld` / `l1d_l2_req_rdy` | O/I | 2/2 | `clk` | 0/—（组合） | 每 bank 一个独立请求（`PA[6]` 选 bank） |
| `l1d_l2_req_pa` | O | 2×`PA_W` | `clk` | 0 | 该 bank 的行地址/NC 地址 |
| `l1d_l2_req_type` | O | 2×3 | `clk` | 0 | 0=取行填充、1=脏行写回、2=NC/Device 旁路读/写、3=CMO、4=预取、5=PTW PTE 访问 |
| `l1d_l2_req_wdata` / `l1d_l2_req_wstrb` | O | 2×128 / 2×16 | `clk` | 0 | 写数据与字节掩码（每 bank 16B） |
| `l1d_l2_rsp_vld` / `l1d_l2_rsp_last` | I | 2/2 | `clk` | 0 | 响应有效、行末（4 拍/行） |
| `l1d_l2_rsp_rdata` | I | 2×128 | `clk` | UNKNOWN | 回填/读数据（关键块优先，拍序由 `rsp_last` 收尾） |
| `l1d_l2_rsp_state` / `l1d_l2_rsp_err` | I | 2×2 / 2 | `clk` | 0 | MESI 状态（§5.4）、错误（映射到 cause 5/7） |
| `l1d_ciu_snoop_*` | — | 见 §5.4 | — | — | 一致性监听从 CIU 进 L1D（不经 L2 的 bank 通路）；位宽已冻结为 `req_type` 2 bit、`data` 256 bit（BLK-02 关闭） |

- **`T_WB` 的拍编码与 `st_vld` 契约（2026-11-13 修正）**：脏行写回在本通路上是**整行 4 拍**。
  `l1d_l2_req_pa[5:4]` 是**拍号**（`openpif_l1d` 的 `bk_beat`，0..3），`[3:0]` 恒 0；
  `wstrb` 恒 `16'hFFFF`、`wdata` 每拍右移 128 bit（`{bk_beat, 7'b0}` 位）⇒
  **4 拍 × 16 B = 64 B 行**。因此「整行数据已在 L2 落盘」这一事件 = **末拍**
  （`pa[5:4] == 2'd3`）那次握手。
  CIU 给出的 store 观测脉冲 `o_ciu_st_vld`/`o_ciu_st_pa` MUST 是**每笔 `T_WB` 一个
  单拍脉冲、取末拍**（`o_ciu_st_pa` 仍按 `pa[PAW-1:6]` 对齐）；消费方
  （`openpif_coh` / `openpif_coh_l2` 的一致性序列器）按「一笔 store = 一个事件」使用。
  历史缺陷：实现曾按「`req_vld && req_rdy && type==T_WB`」在**每拍**置位 ⇒ 一笔 store
  出 4 个事件，序列器深度 4 的 store 队列被一笔灌满、后续事件被 `sq_overflow` 丢弃，
  且每笔 store 被**冗余广播 4 次**。修法在上游（CIU），不在消费方。
- 总线返回 `SLVERR/DECERR` → 该访问产生 access fault（cause 5/7/1，`mtval` = **虚拟地址**，R3S1 表 5.2 修订 06，PDF p73 / printed 46；`exceptions.md` §2.6）。
- 总线并发不得超过上表数值；实现用**信用计数**（credit）保证 42/32 上限（A-34 的断言项）。
- **与 L2 侧命名的对应**：本表是 **L1D 视角**的端点名（BM-5 要求内部通路另起 `l1d_l2_*`），L2 侧同一链路的端点名为 `l2_ciu_*`（`mas_backend.md` §5.7）；两侧**一一对应、不得并存第二条通路**：`l1d_l2_req_vld/rdy` ↔ `l2_ciu_req_valid/ready`(2)、`req_type[2:0]`(3 bit/bank，6 编码 + 2 保留)、`req_wdata[127:0]`、`req_wstrb[15:0]`、`rsp_rdata[127:0]`、`rsp_last`。位宽已在两侧对齐为 3 bit/bank（原 `4×2` 装不下 6 编码的缺口已关闭，§9 M-L-07）。

## 3 MMU 与 PMP（`openpif_mmu`）

### 3.0 MMU CSR 配置接口

`openpif_mmu` **不内含任何体系结构状态**：`satp`、PMP/ePMP、`menvcfg` 与 `mstatus` 的访存相关位全部由 `openpif_csr` 持有并单向广播（`mas_backend.md` §5.7；BLK-05 的 CSR 输出面）。本表是 MMU 的**全部**配置输入；除此之外 MMU 只有 §3.2 的请求/响应/失效/DVM 四组端口。

命名与时钟：单时钟 `clk`（`architecture.md` §4），CSR 与 MMU 同域、无 CDC；本表用基名，`openpif_csr` 侧同名加 `_o`（`mas_frontend.md` §7.4 的 `_i/_o` 约定）。`2'b10` 特权级编码保留（U=0/S=1/M=3）。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 消费点 / CSR 映射 |
|---|---|---|---|---|---|
| `csr_mmu_satp` | I | 64 | `clk` | 0（`Mode=Bare`） | `{MODE[63:60], ASID[59:44], PPN[43:0]}`（图 6.4，PDF p83 / printed 56）；§3.6 模式译码、§3.3 根页表基址、uTLB/jTLB 的 `ASID` 字段 |
| `csr_mmu_pmpcfg` | I | 128 = `PMP_ENTRIES`(16) × 8 | `clk` | 0 | 每项 `{L, rsv(2), A[1:0], X, W, R}`；项 `i` 占 `csr_mmu_pmpcfg[8i+7:8i]`，项 0–7 来自 `pmpcfg0`、8–15 来自 `pmpcfg2`（RV64 只有偶号 `pmpcfg`；表 4.3，PDF p63 / printed 36；字段见表 6.7，PDF p85 / printed 58）。§3.8 |
| `csr_mmu_pmpaddr` | I | 608 = 16 × `PA_W-2`(38) | `clk` | 0 | CSR 原生值 `pmpaddr(i) = pa[PA_W-1:2]`（`R3S1 §6.4.2.2`，PDF p87 / printed 60；手册样例 `csrw pmpaddr0, addr>>2`，PDF p85 汇编示例）；NAPOT 解码只用 `pmpaddr(i)[PA_W-3:9]` = `[37:9]`，`[8:0]` 忽略（表 6.8，PDF p85–p86；`memory_model.md` M-U8）。PA48 配置为 16×46 = 736 |
| `csr_mmu_mseccfg` | I | 3 | `clk` | 0 | `{RLB, MMWP, MML}` = bit2/bit1/bit0（图 19.8，PDF p375 / printed 348）；`EPMP_EN=0` 时恒 0 且不消费。§3.8 的 MML 权限函数与一次性锁定 |
| `csr_mmu_pbmte` | I | 1 | `clk` | 0 | `menvcfg.PBMTE`（bit62）的展开：0 → 忽略 PTE 的 `PBMT`、按 PMA；1 → 按表 6.4 生效（图 19.7，PDF p374 / printed 347；表 6.4，PDF p81 / printed 54） |
| `csr_mmu_priv_eff` | I | 2 | `clk` | `2'b11` | **有效特权级** = `(mprv && priv==M) ? mpp : priv`，由 CSR 一处算出（`mas_backend.md` §8.8）；数据访存直接使用，取指不使用（MPRV 不作用于取指） |
| `csr_mmu_mprv` | I | 1 | `clk` | 0 | `mstatus.MPRV`（PDF p367 / printed 340）；**消费点仅 §7 A-MMU-13 的复核断言**——有效特权级已由 `csr_mmu_priv_eff` 给出，MMU **MUST NOT** 二次施加 MPRV |
| `csr_mmu_sum` | I | 1 | `clk` | 0 | §3.4 第 5 级：`SUM=1` 才允许 S 态访问 U 页；**对取指同样生效**（PDF p367 / printed 340 原文「加载、存储和取指请求」） |
| `csr_mmu_mxr` | I | 1 | `clk` | 0 | §3.4 第 6 级：load 需 `R`，`MXR=1` 时 `X` 亦可（PDF p367 / printed 340） |
| `csr_mmu_tvm` | I | 1 | `clk` | 0 | 仅作 §3.7 失效通路的防御性门控（非法指令由 IDU 译码级产生，见下「写生效时刻」第 5 条） |
| `csr_mmu_priv` | I | 2 | `clk` | `2'b11` | 当前特权级（U=0/S=1/M=3）；§3.4 的请求缺省特权级、§3.7 的 TVM 门控 |

- **独占性**：`csr_mmu_*` 是这些 CSR 字段在核内的**唯一**消费者集合（`openpif_csr` 为唯一生产者）。LSU 持有的 `lsu_satp_asid` 与 IFU 持有的 `itlb_req_asid`/`itlb_req_priv` 都是同一组 CSR 状态的**只读直连**（D-14 口径），任何一方都不打拍保存副本后独立演进。
- **有效特权级（唯一施加点 = CSR）**：`csr_mmu_priv_eff` 由 `openpif_csr` 一处算出（`mprv && priv==M ? mpp : priv`），数据访问的 `dtlb_req_priv`（§3.2）= 该值直连；取指 `itlb_req_priv` = `csr_mmu_priv` 直连（MPRV 不作用于取指，PDF p367 / printed 340）。因此 LSU 与 MMU 都**不**施加 MPRV：MMU 只按请求携带的特权级判定，并用 `csr_mmu_mprv`/`priv`/`priv_eff` 做一致性断言（`ASSERT_EN=1`）。
- **不在 MMU 端口上的同批 CSR 输出**：`csr_mmu_mm`（`mxstatus.MM`，非对齐访存控制）只送 `openpif_lsu`（§2.4），不接 MMU。
- **位宽合计核对**：`pmpcfg` 16×8 = 128；`pmpaddr` 16×38 = 608（PA40）——见 §1.3 W-10/W-11，端口宽度按参数例化，**不得**写死字面值。

**写生效时刻（与 `sfence.vma` 顺序点对齐）**

| 配置 | 生效时刻 | 对在飞请求的处理 |
|---|---|---|
| `pmpcfg` / `pmpaddr` / `mseccfg` / `pbmte` / `mprv` / `priv` / `priv_eff` / `sum` / `mxr` / `tvm` | 写入 CSR 的**同拍末**（`openpif_csr` 输出寄存器在 `clk` 上升沿更新，MMU 组合消费） | 在飞请求用**采样拍**（I 侧 `itlb_req_vld & itlb_req_rdy`；D 侧 `dtlb_req_vld` 有效拍、§3.2）采样的特权级、ASID 与配置快照判定，不中途换配置；进行中的 PTW 用 `PTW_START` 拍锁存的 `satp`/`PBMTE`/`mseccfg` 快照走完，回填的 jTLB 项按该快照打标 |
| `satp`（`Mode`/`ASID`/`PPN`） | 写入后的**下一个**翻译请求；`satp` 写**不是**顺序点，也**不**自动失效 TLB | 已有 uTLB/jTLB 项继续命中（架构要求软件 `sfence.vma`）；`satp.Mode` 的保留值（1–7、10–15）写入不生效、读回原值（WARL，M-M-08） |
| `ASID`（`csr_mmu_satp[59:44]`、`itlb_req_asid`、`dtlb_req_asid`） | 同上；前端/LSU 不缓存 ASID | ASID 变化后同一 VA 必须重新发起翻译（前端在 `satp` 写/特权级变化的冲刷里强制重译，`mas_frontend.md` §7.1） |

1. `sfence.vma` 在 LSU 内执行（`idu_lsu_fence_type_o=2`，§2.3），**先**等 `lsu_idu_idle_i=1`（SQ 排空 + 在飞访存完成）与 `ifu_itlb_idle=1`（前端无在飞翻译）。
2. 满足后 LSU 置 `mmu_tlb_flush_vld`；MMU 按本表**当前值**执行 §3.7 的失效引擎。
3. **顺序点 = `mmu_tlb_flush_done` 置位拍**：在此之前任何请求都不得观察到失效后的 TLB 状态；在此之后的第一个请求必须用当前 `csr_mmu_satp` 与当前内存中的 PTE 重新翻译。LSU 收到 `done` 后才置 `lsu_idu_fence_done_i`，IDU 才允许后续指令退休（`csr_mmu_satp` 的写指令本身的退休由 §3.2 的 CSR 写握手保证）。
4. 失效执行期间（`flush_vld` 到 `done`），MMU 对 I 侧拉低 `itlb_req_rdy`、对 D 侧按 §3.2 的 `dtlb_req_vld` 不采样（该期间 D 侧无新请求，由第 1 条排空保证；违反则按 miss 处理并丢弃结果，断言捕获）。
5. `csr_mmu_priv==S && csr_mmu_tvm==1` 时收到 `mmu_tlb_flush_vld`：体系结构上该 `sfence` 已在 IDU 译码级被判非法指令（PDF p367–p368 / printed 340–341；`mas_backend.md` §5.7 的 `csr_idu_tvm_i`），MMU 只做防御——**不执行**失效、当拍回 `done`，并触发断言（`ASSERT_EN=0` 综合时无逻辑）。`sinval.vma` 同规则。
6. `menvcfg.PBMTE`、`mseccfg`、页表内容的改变**不**隐含任何 TLB 失效：软件须自行 `sfence.vma`（RISC-V 标准语义；手册只规定 TVM 门控，未给自动失效，PDF p367 / printed 340）。

### 3.1 TLB 组织与参数

| 结构 | 组织 | 表项 | 命中延迟 | 存储 | 依据 |
|---|---|---|---|---|---|
| I-uTLB | **32 项全相联** | 32 | 当拍（与取指同拍） | 寄存器堆，每项 1 bit Parity | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:189` |
| D-uTLB | **48 项全相联** | 48 | 当拍（与 AG 同拍） | 同上 | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:190` |
| jTLB | **8 路组相联** | **1024**（`JTLB_ENTRIES`） | uTLB 缺失后最快 3 拍 | SRAM-14 tag / SRAM-15 data，1 bit Parity | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:191` |
| 页大小 | 4K / 2M / 1G 混合；+ 64KiB NAPOT | — | — | 表项含 size 编码 | `R3S1 §6.2.3` 表 6.3（PDF p80–p81 / printed 53–54） |

表项字段（I/D uTLB 与 jTLB 同构）：

| 字段 | 位宽 | 说明 |
|---|---|---|
| `V` | 1 | 有效；复位后全部清 0（`R3S1 §6.2.2`，PDF p79 / printed 52） |
| `G` | 1 | 全局（G=1 的项不被按 ASID 的 `sfence.vma` 清） |
| `ASID` | 16 | `satp.ASID`（图 6.4，PDF p83 / printed 56） |
| `VPN/SIZE` | `PA_W-12` + 2 | 页尺寸掩码后的 VPN 与 4K/64K/2M/1G 编码 |
| `PPN` | `PA_W-12` | 物理页号 |
| `PERM` | 4 | `{R,W,X,U}`，与 PTE 同源 |
| `A` / `D` | 1 / 1 | 访问位与脏位快照；`A=0` 需回填前置位，`D` 不缓存、store 命中时按需补写（§3.5） |
| `PBMT` | 2 | 0=PMA / 1=NC / 2=IO / 3=保留（`R3S1 表 6.4`，PDF p81 / printed 54） |
| `PAR` | 1 | 奇偶校验位（`sram_list.md` SRAM-12~15） |

- **jTLB set 索引【设计选择】M-M-02**：`set = VA[33:30]`（4 bit → 16 set）。该取法对 4K/2M/1G 三种页都**页内不变**（1G 页偏移为 `VA[29:0]`、2M 为 `VA[20:0]`、4K 为 `VA[11:0]`），因此大页表项能被同页内任意地址命中；tag 用**页尺寸掩码后的 VPN** 比较。
- **替换策略【设计选择】M-M-03**：jTLB 每 set 内 FIFO（与 L1 I/D 的 FIFO 一致，`R3S1 §7.2.1`/§7.3.1，PDF p88/p91 / printed 61/64）；uTLB 全相联 FIFO（16 项循环指针）。手册未规定 TLB 替换策略（UNKNOWN）。
- uTLB 每次 jTLB 命中或 PTW 回填后插入。D-uTLB 每拍 3 路查询（2 标量 + 1 矢量/PTW，§3.2），I-uTLB 每拍 1 路（IFU）；每个 uTLB 用 16 组全并行比较器，命中当拍出结果（`R3S1 §6.2.2`，PDF p79 / printed 52）。
- 复位：uTLB/jTLB 有效位由硬件 invalidate 清 0（`R3S1 §6.2.2`，PDF p79 / printed 52），SRAM 内容本身为 UNKNOWN（`sram_list.md` §1.1）。

### 3.2 转换接口（LSU/IFU ↔ MMU）

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `dtlb_req_vld[2:0]` | I | 3 | `clk` | 0 | D 侧三路并发查询：2 个标量端口 + 1 路（矢量或 PTW）。D 侧**无独立 `rdy`**：MMU 在 `vld` 有效拍采样并当拍给出 uTLB 命中结果，缺失时在 MMU 内部 hold，LSU 侧等到 `dtlb_resp_vld`（uTLB/jTLB 全相联或 4 路组相联，无需请求侧重发） |
| `dtlb_req_va[2:0][63:0]` | I | 3×64 | `clk` | 0 | 虚拟地址 |
| `dtlb_req_asid` | I | 16 | `clk` | 0 | 当前 ASID（= `csr_mmu_satp[59:44]` 直连；`Mode=Bare` 时驱动 0），在 `dtlb_req_vld` 有效拍采样 |
| `dtlb_req_priv` | I | 2 | `clk` | `2'b11` | **有效**特权级（U=0/S=1/M=3，2 保留）= `csr_mmu_priv_eff` 直连（MPRV 已在 CSR 内施加，§3.0）；该值即 §3.4 使用的特权级，MMU 不再施加 MPRV |
| `dtlb_req_acc[2:0]` | I | 3×2 | `clk` | 0 | 每路独立：00=load, 01=store/AMO, 10=PTW, 11=保留（取指走 `itlb_*`） |
| `dtlb_req_addr_misalign[2:0]` | I | 3 | `clk` | 0 | 每路非对齐标记（用于跨页拆分） |
| `dtlb_resp_vld[2:0]` | O | 3 | `clk` | 0 | 结果有效 |
| `dtlb_resp_pa[2:0]` | O | 3×`PA_W` | `clk` | UNKNOWN | 物理地址（无效时 UNKNOWN） |
| `dtlb_resp_perm[2:0]` | O | 3×4 | `clk` | 0 | `{R,W,X,U}`（`G` 在 MMU 内部使用，不外送） |
| `dtlb_resp_pbmt[2:0]` | O | 3×2 | `clk` | 0 | 页级内存类型 |
| `dtlb_resp_size[2:0]` | O | 3×2 | `clk` | 0 | 00=4K, 01=64K(NAPOT), 10=2M, 11=1G |
| `dtlb_resp_exc[2:0]` | O | 3 | `clk` | 0 | 1 = 有异常 |
| `dtlb_resp_cause[2:0]` | O | 3×5 | `clk` | 0 | 5/7/13/15（D 侧不产生 1/12；PTW 走查失败按原访问类型报 5 或 7） |
| `itlb_req_vld` | I | 1 | `clk` | 0 | I 侧翻译请求（IFU） |
| `itlb_req_va` | I | 64 | `clk` | 0 | 虚拟地址（16 bit 对齐） |
| `itlb_req_asid` | I | 16 | `clk` | 0 | 取指路径的当前 ASID（`satp.ASID` 直连；`Mode=Bare` 时驱动 0）；与 `itlb_req_vld/va` 同拍有效（BM-3，`mas_frontend.md` §7.1） |
| `itlb_req_priv` | I | 2 | `clk` | `2'b11` | 取指特权级 U=0/S=1/M=3、2 保留；`mstatus.MPRV` **不**作用于取指（BM-3，同上） |
| `itlb_req_rdy` | O | 1 | `clk` | —（组合） | MMU 可接收（C-4 新增；对齐 `mas_frontend.md` §7.2） |
| `itlb_resp_vld` | O | 1 | `clk` | 0 | 翻译结果有效 |
| `itlb_resp_pa` | O | `PA_W` | `clk` | UNKNOWN | 物理地址（无效时 UNKNOWN） |
| `itlb_resp_exc` | O | 1 | `clk` | 0 | 取指页面错误/访问错误根标志 |
| `itlb_resp_cause` | O | 5 | `clk` | 0 | 1=取指访问错误、12=取指页面错误（表 5.1，PDF p72 / printed 45；C-4 新增） |
| `itlb_resp_pbmt` | O | 2 | `clk` | 0 | 页属性 0=PMA/1=NC/2=IO/3=保留（表 6.4，PDF p81 / printed 54；C-4 新增） |
| `itlb_resp_perm` | O | 3 | `clk` | 0 | `{X,R,W}`，取指只校验 X（C-4 新增） |
| `ifu_itlb_idle` | I | 1 | `clk` | 1 | 前端无在飞翻译，供 `sfence.vma` 完成判定（C-4 新增，方向按 `mas_frontend.md` §7.2） |
| `mmu_tlb_flush_vld` | I | 1 | `clk` | 0 | `sfence.vma`/`sinval.vma` 触发 |
| `mmu_tlb_flush_va` / `mmu_tlb_flush_asid` | I | 64/16 | `clk` | 0/0 | `rs1`/`rs2`（x0 表示「全部」） |
| `mmu_tlb_flush_kind` | I | 2 | `clk` | 0 | 00=sfence.vma, 01=sinval.vma, 10=sfence.w.inval, 11=sfence.inval.ir |
| `mmu_tlb_flush_done` | O | 1 | `clk` | 0 | 失效完成（`sfence.vma` 的顺序点） |
| `mmu_dvm_req_vld` / `mmu_dvm_req_op` | I/O | 1/2 | `clk` | 0/0 | 多核 TLB/ICache 失效广播（CIU） |
| `mmu_dvm_req_va` / `_asid` | I | 64/16 | `clk` | 0/0 | 广播载荷 |
| `mmu_dvm_ack` | O | 1 | `clk` | 0 | 广播应答 |

**特权级与 ASID 的产生方（BM-3 / 同源声明 D-14）**

| 字段 | 产生方 | 生成方式 | 采样点 |
|---|---|---|---|
| `dtlb_req_asid` | `openpif_lsu` | `lsu_satp_asid`（`csr_mmu_satp[59:44]`）直连，不寄存 | `dtlb_req_vld` 被接收拍 |
| `dtlb_req_priv` | `openpif_lsu` | `lsu_priv_eff`（= `csr_mmu_priv_eff`，MPRV 已由 CSR 施加）直连，不寄存（§2.3、`mas_backend.md` §8.8） | 同上 |
| `itlb_req_asid` | `openpif_ifu` | `satp.ASID` 直连（`mas_frontend.md` §7.1），不寄存 | `itlb_req_vld & itlb_req_rdy` |
| `itlb_req_priv` | `openpif_ifu` | `csr_mmu_priv` 直连（取指不用 `priv_eff`，MPRV 不作用于取指，PDF p367 / printed 340） | 同上 |

- 四条通道同源于 `openpif_csr` 的同一组状态；IFU/LSU/MMU 只读，**MUST NOT** 各自打拍保存副本后独立演进（D-14）。`MPRV`/`SUM`/`MXR`/`TVM` 不随请求下发（MPRV 已在 CSR 内并入 `priv_eff`）——权限判定完全在 MMU 内（§3.4），请求侧只提供「特权级 + ASID + 访问类型」。
- `satp.Mode=0`（Bare）时 MMU **不比较 ASID**（所有表项按 `G=1` 命中），与 `sfence.vma` 的 asid 匹配规则无关（§3.7）。
- 同一 VA 在 `priv`/`asid` 变化后必须重新发起翻译：前端在特权级切换/`satp` 写的冲刷后强制重译；LSU 侧该场景必伴 `sfence.vma`（§3.0 顺序点），故无需额外机制。

- **命中时序**：AG 同拍启动 D-uTLB → 命中当拍给 PA（`R3S1 §6.2.2`，PDF p79 / printed 52）；uTLB 缺失 → jTLB 查（1 拍锁存 + 4 路 tag 比较 + data 读），**最快 3 拍**返回（同上）；jTLB 缺失 → 启动 PTW（§3.3）。
- 页级 `PBMT` 与 SYSMAP 的优先级：PBMT 未覆盖的属性沿用物理地址 PMA，强制覆盖项以 PBMT 为准（`R3S1 §6.2.3`，PDF p81 / printed 54）。

### 3.3 PTW 状态机与时序

```mermaid
stateDiagram-v2
  [*] --> IDLE
  IDLE --> VA_CHK : walk_req
  VA_CHK --> ALLOC : VA 合法且选出受害表项
  VA_CHK --> FAULT : UXL=32 且高 32 位非 0 或 satp.Mode 保留
  ALLOC --> PMP_CHK : 生成 PTE 地址
  PMP_CHK --> FAULT : PMP 读权限拒绝
  PMP_CHK --> MEM_RD : 允许则发 L1D 读
  MEM_RD --> PTE_CHK : PTE 返回或总线 Error
  PTE_CHK --> FAULT : V=0 或保留编码或非叶子到底
  PTE_CHK --> NEXT : 非叶子则 ppn 换级
  NEXT --> PMP_CHK : 下一级 Sv39 至 3 级 Sv48 至 4 级
  PTE_CHK --> AD : 叶子且权限通过
  AD --> FILL : A 与 D 已置位
  AD --> AD_WR : A=0 或 store 且 D=0
  AD_WR --> FILL : 写回并回读确认
  AD_WR --> FAULT : 写失败或冲突重试超过 2 次
  FILL --> DONE : 回填 jTLB 与 uTLB
  FAULT --> DONE : 返回 cause 1/5/7/12/13/15
  DONE --> IDLE
```

| 阶段 | 拍数 | 动作 |
|---|---|---|
| 1 级 PTE 取 | 4（L1D 命中）/ 4+α（L1D 缺失） | `{satp.ppn, vpn[max], 3'b0}`，8B 对齐（`R3S1 §6.2.3`，PDF p82 / printed 55） |
| 逐级 | 每级同上 | Sv39 ≤3 级、Sv48 ≤4 级（`R3S1 §6.2.3`，PDF p79 / printed 52） |
| A/D 更新 | +2（写 1 + 回读 1） | 硬件置位（§3.5） |
| 回填 | 1 | 同时写 jTLB 与 uTLB |
| 最小延迟（Sv39 全命中 L1D） | ≈12 拍 | 3×4 拍取 PTE |

- PTW 只有 **1 个** walker；同时多缺页时按 **I 侧优先 → D 侧 FIFO** 排队（【设计选择】M-M-06）。
- PTE 访问走 L1D 的专用端口（§5.6），并**逐级做 PMP 读检查**（`R3S1 §6.2.3` 第 1 步，PDF p82 / printed 55；`memory_model.md` §3.5）。隐式访问的 PMP/PMA 检查按 **S 特权**判定（与发起请求的 U/S 无关；【设计选择】M-M-14）——手册只写「检查地址是否具有 PMP 读权限」，未规定所用特权级。
- `SO=1` 区域不能存放页表（`R3S1 §6.1.1`，PDF p76 / printed 49）：PTW 若算出 PTE 地址属性为 `SO=1`，按 access fault 处理（【设计选择】M-M-12）。
- 手册提到「扩展了软件回填方式」但无入口/触发条件（`R3S1 §2.2.6`，PDF p39 / printed 12；`memory_model.md` M-U15）→ **W0 不实现软件回填**，只实现硬件 walk（§9 M-M-13）。

### 3.4 权限检查顺序与页错误优先级

一条访问的判定顺序（高 → 低），每步命中即终止：

```mermaid
flowchart TD
  A["收到 VA 与访问类型"] --> B{"UXL=32 且高位非 0?"}
  B -->|是| F1["page fault 12/13/15"]
  B -->|否| C{"PTW 的 PTE 读通过 PMP 与 PMA?"}
  C -->|否| F2["access fault 1/5/7"]
  C -->|是| D{"PTE.V=0 或非叶子走到底?"}
  D -->|是| F1
  D -->|否| E{"保留 XWR 或 NAPOT 非法或大页未对齐?"}
  E -->|是| F1
  E -->|否| G{"U 位与特权匹配且 SUM 生效?"}
  G -->|否| F1
  G -->|是| H{"访问类型权限 X R W 通过?"}
  H -->|否| F1
  H -->|是| I{"A=0 或 store 且 D=0?"}
  I -->|是| J["硬件置 A 与 D 成功则继续"]
  I -->|否| K{"最终 min PMP 与 PTE 通过?"}
  J --> K
  K -->|否| F3["access fault 5/7 取指为 1"]
  K -->|是| OK["发起物理访问"]
```

| 优先级 | 检查项 | 结果 | 依据 |
|---|---|---|---|
| 1 | UXL=32 且 `VA[63:32]≠0` | page fault（12/13/15） | `R3S1 §6.2.1`（PDF p79 / printed 52） |
| 2 | PTW 各级 PTE 读的 PMP/PMA | access fault（1/5/7） | `R3S1 §6.2.3` 第 1/4 步（PDF p82 / printed 55） |
| 3 | `V=0` 或非叶子走到 `VPN[min]` 仍非叶子 | page fault | `R3S1 §6.2.3` 第 7 步（PDF p82 / printed 55）；表 6.5（PDF p82 / printed 55） |
| 4 | 保留 XWR 组合（`W=1,R=0`）、NAPOT 非法组合、PBMT=3、大页 PPN 未按尺寸对齐 | page fault | `R3S1 表 6.5`（PDF p82 / printed 55）；表 6.3（PDF p80–p81）；表 6.4（PDF p81）；§6.2.3 第 6 步（PDF p82） |
| 5 | U 页在 S 模式且 `sstatus.SUM=0`；非 U 页在 U 模式 | page fault | RISC-V 特权规范语义；手册以「U 设置」表述（`R3S1 §6.2.3` 第 5 步，PDF p82 / printed 55） |
| 6 | 取指需 `X`；load 需 `R`（`MXR=1` 时 `X` 可替代 `R`）；store/AMO 需 `W` | page fault | 同上 |
| 7 | `A=0` 或 store 且 `D=0` | 硬件置位（不产生 page fault） | 【设计选择】M-M-04；`memory_model.md` §4.9 建议假设（M-U17） |
| 8 | 最终权限 `min(PMP, PTE)` 不通过 | access fault（load 5 / store 7 / 取指 1） | `R3S1 §6.5` 场景 2（PDF p87 / printed 60） |

- **【设计选择】M-M-07**：PTE 权限类错误（第 3–6 项）**先于**最终 PMP access fault 报出，与 `R3S1 §6.5` 的「PTE → PMP → 访问」顺序一致（PDF p87 / printed 60）。
- **【设计选择】M-M-16（2026-11-13 新增）非叶 PTE 的 `A/D/U/N/PBMT` 一律忽略**：第 3 级只判 `V=0` 与「走到 `VPN[min]` 仍非叶」，**不再**把非叶表项上的 `A/D/U/N/PBMT=1` 当保留位报 page fault。依据：RISC-V 特权规范 §4.3.2 对非叶表项的这几个位只写「软件 MUST 清零」，未要求硬件报错；本仓参照模型 `models/iss/internal/cpu/mmu.go::walk` 与真实硅片都忽略（厂商 `smoke_bus` 用例源码的中间级 PTE 写 `0xC1` = `V|A|D`，在 OpenPif 上可正常走查（[INFERENCE]：该用例属厂商官方 smoke 集））。**缺陷 D-MMU-NLAD**：RTL 曾按保留位判错，导致 official `smoke_bus` 在 `mret` 进 S 态后的**首条取指**报 `mcause=12`；取证用例 `verification/testcases/directed/m3_smode_fetch`（修前 FAIL `mcause=12`、修后 PASS + lockstep MATCH）。RTL 落点：`rtl/mmu/openpif_mmu.sv::walk_check` 的非叶分支。
- `mtval`：cause 12/13/15 填访问 VA，cause 1/5/7 填访问 VA（修订 06 后，`R3S1 表 5.2`，PDF p73 / printed 46）。
- 大页判据：Sv39 三级下「leaf 出现在少于 3 次索引后」为大页；Sv48 四级下对应「少于 4 次」（`R3S1 §6.2.3` 第 6 步，PDF p82 / printed 55；`memory_model.md` M-U7）。

### 3.5 A/D 位硬件更新

| 项 | 规格 | 依据 |
|---|---|---|
| 触发 | `A=0`（任何访问）或 `D=0`（store/AMO 且 `A=1`） | 【设计选择】M-M-04；`R3S1 §6.2.3` 第 5 步（PDF p82 / printed 55） |
| 动作 | 以 PTW 端口对 PTE 地址发 8B 写：置 `A=1`，store 时同时置 `D=1`，其余位保持 | 同上 |
| 冲突处理 | 写后回读 PTE；若他核已置位则接受并继续；若 PTE 被改成不兼容值则重走 walk，**重试上限 2 次**，超限按 page fault | 【设计选择】M-M-04 |
| 失败 | 写返回 Error 或 PMP 写拒绝 → access fault（cause 5/7） | `R3S1 §6.2.3` 第 4 步（PDF p82 / printed 55） |
| TLB 内容 | 回填的表项带 `A=1`；`D` 的后续置位在 store 命中时由硬件按需补写 | 同上 |

- 硬件 A/D 更新与「软件 A/D 管理」互斥：W0 固定硬件方式，**不**产生 A/D page fault（`memory_model.md` §4.9 建议假设）。

### 3.6 Sv39/Sv48、Svnapot、Svpbmt、Svinval

| 扩展 | W0 实现要点 | 依据 |
|---|---|---|
| Sv39 | `satp.Mode=8`，3 级页表、9 bit VPN 切片 | `R3S1 §6.2.1`（PDF p79 / printed 52）；表 6.6（PDF p83 / printed 56） |
| Sv48 | `SV48_EN=1` 时 `satp.Mode=9`，4 级；同配置下仍支持 `Mode=8` | 同上；表 1.1（PDF p30 / printed 3） |
| Bare | `Mode=0`，不做翻译与保护 | `R3S1 表 6.6`（PDF p83 / printed 56） |
| 保留 Mode（1–7、10–15） | 写 `satp` 时保留值不生效（WARL，读回原值） | 表 6.6（PDF p83 / printed 56）；【设计选择】M-M-08 |
| Svnapot | 只支持 64KiB：`N=1` 且 `pte.ppn[0]` 形如 `xxxx1000`（napot bits=4）；其他组合 page fault | 表 6.3（PDF p80–p81 / printed 53–54）；`cache_mmu.md` §3.2 |
| Svnapot 使能 | 无独立使能位，`N=1` 即生效 | `memory_model.md` M-U5（建议假设） |
| Svpbmt | `menvcfg.PBMTE=1` 时生效；0=PMA、1=NC、2=IO、3=保留（→ page fault） | 表 6.4（PDF p81 / printed 54）；§19.2.4（PDF p352 / printed 325）；【设计选择】M-M-06 |
| Svinval | 实现 `SINVAL.VMA` / `SFENCE.W.INVAL` / `SFENCE.INVAL.IR` 的等价语义，与 `SFENCE.VMA` 可对照 | A-36；`R3S1 表 1.3`（PDF p33 / printed 6） |
| `sfence.vma` 广播 | `MHINT.TLB_BROAD_DIS=0` 时经 CIU 广播；单核该位不存在 | §19.4.1.6（PDF p403 / printed 376） |

- `mstatus.TVM=1` 时 S 模式读写 `satp`／执行 `sfence` 产生非法指令异常（`R3S1 §19.1.2.1`，PDF p367–p368 / printed 340–341）。
- `SINVAL.VMA` 不保证顺序：必须由 `SFENCE.W.INVAL` … `SINVAL.VMA` … `SFENCE.INVAL.IR` 包裹才与 `SFENCE.VMA` 等价（A-36）。

### 3.7 TLB 失效（sfence.vma / sinval.vma）

| `rs1` | `rs2` | 失效范围 | 依据 |
|---|---|---|---|
| `x0` | `x0` | 全部表项（含 `G=1`，并清非叶子 PTE 缓存） | RISC-V 特权规范语义；`R3S1 §20.2.3`（PDF p421 / printed 394）、§17.1.39（PDF p199 起） |
| ≠`x0` | `x0` | 所有 ASID 中匹配该 VA 的表项 | 同上 |
| `x0` | ≠`x0` | 该 ASID 的全部非全局表项 | 同上 |
| ≠`x0` | ≠`x0` | 该 ASID 且匹配该 VA 的表项 | 同上 |

- **VA 匹配要按页尺寸掩码**：NAPOT 64KiB 与大页表项命中其覆盖范围内的任意 VA（`R3S1 表 6.3`，PDF p80–p81 / printed 53–54）。
- **顺序**：`sfence.vma` 必须等 SQ 排空（`lsu_idu_idle_i=1` 且 SQ 空）与在飞翻译完成；失效完成后才允许后续取指/访存（`R3S1 §6.1.2` 的 `SYNC` 类顺序语义，PDF p77 / printed 50）。`sinval.vma` 不做该等待（A-36）。
- **失效引擎**：整体失效 = jTLB 每拍清 1 个 set（16 set → 16 拍）+ uTLB 16 位有效向量一次清（1 拍）；选择性失效逐项比较（I-uTLB 16 + D-uTLB 16 + jTLB 64 = 96 项，≤96 拍）。`mmu_tlb_flush_done` 在完成后 1 拍置位。
- 多核：广播到其他核的 uTLB/jTLB（`R3S1 §2.3.1`，PDF p39 / printed 12）；`TLB_BROAD_DIS=1` 或单核时不广播（§19.4.1.6，PDF p403 / printed 376）。

### 3.8 PMP / ePMP

| 项 | 规格 | 依据 |
|---|---|---|
| 表项数 | 16（W0，参数 8/16/32/64） | R3S1 表 1.1（PDF p30 / printed 3）；§6.4.1（PDF p84 / printed 57） |
| 地址模式 | OFF / TOR / NAPOT；**NA4 不支持** | §6.4.1（PDF p84 / printed 57）；表 6.7（PDF p85 / printed 58） |
| 最小粒度 | 4KB（`mxstatus.PMP4K` 无效） | §6.4.1（PDF p84）；§19.4.1.1（PDF p393 / printed 366） |
| `pmpaddr` | CSR 存放 `address[PA_W-1:2]`（WARL）→ PA40 为 38 bit；NAPOT 解码只在 `pmpaddr[PA_W-3:9]`（PA40 → `[37:9]`，PA48 → `[45:9]`，与表 6.8 一致）上进行，`pmpaddr[8:0]` 忽略 | §6.4.2.2 图 6.7（PDF p87 / printed 60，手册样例 `csrw pmpaddr0, addr>>2`）；表 6.8（PDF p85–p86 / printed 58–59）；`memory_model.md` M-U8 |
| 访问权限 | `pmpcfg*`/`pmpaddr*` 只能 M 态访问，其他模式非法指令异常 | §6.4.2（PDF p84 / printed 57） |
| 匹配优先级 | 编号最小者胜出；无匹配时 M 允许（`MMWP=0`）、S/U 拒绝 | RISC-V 特权规范；`mseccfg`（PDF p375 / printed 348） |
| 锁定 | `L=1` 表项不可改，所有模式都按 R/W/X 判定；TOR 下前一项 `pmpaddr` 同锁 | 表 6.7（PDF p85 / printed 58） |
| 锁定的落地（WARL） | `openpif_pmp` 只派生判据（`cfg_locked` / `addr_locked` / `mseccfg_locked`），`openpif_csr` 的写路径按判据**忽略写入**（不报异常）：已锁表项的 `pmpcfg` 字节与 `pmpaddr` 保持旧值；`mseccfg.MML`/`MMWP` 置 1 后粘滞（只能硬复位）；`RLB=0` 且存在任一 `L=1` 时**整个 `mseccfg` 冻结**（RLB 也不能再置位）；`RLB=1` 时已锁表项可满足条件重配 | 表 6.7；§6.4.2.1（PDF p85）；§19.1.4.2（PDF p375–p376）；与 `models/iss/internal/cpu/pmp.go::filterCfgWrite/filterAddrWrite/filterMseccfgWrite` 同口径 |
| 最终权限 | `min(PMP, PTE)` | §6.5 场景 2（PDF p87 / printed 60） |

**匹配逻辑（组合，4 个检查端口：取指 / load / store / PTW）**

| 模式 | 命中条件 | 依据 |
|---|---|---|
| OFF（`A=00`） | 不匹配 | 表 6.7（PDF p85 / printed 58） |
| TOR（`A=01`） | `pmpaddr(i-1) <= pa[PA-1:12] < pmpaddr(i)`；i=0 下界为 0 | §6.4.2.1（PDF p85 / printed 58） |
| NAPOT（`A=11`） | 把 `pmpaddr[PA_W-3:9]` 视为有效地址位，令 `k` = 其末尾连续 1 的个数；保护区大小 = `2^(k+12)` 字节（k=0→4KB、1→8KB、2→16KB…），基址 = 把最低 `k+1` 位置 0 后左移 2 得到 `pmpaddr` 值（对应物理地址左移 2）；`pmpaddr[8:0]` 不参与 | 表 6.8（PDF p85–p86 / printed 58–59）；§6.4.2.2（PDF p87）；`memory_model.md` M-U8 |
| NA4（`A=10`） | **不支持**：写入归一到 OFF（读回 `00`） | §6.4.1（PDF p84）；【设计选择】M-M-09 |

**Smepmp（`mseccfg`）**

| 字段 | 语义 | 依据 |
|---|---|---|
| `MML` | 置 1 后锁定至硬复位；PMP 按表 19.1 的 16 种 `L/R/W/X` 组合解释 | §19.1.4.2 表 19.1（PDF p375–p376 / printed 348–349） |
| `MMWP` | 置 1 后锁定；M 态也受 PMP 约束，表外访问一律拒绝 | 同上 |
| `RLB` | =1 允许编辑 `L=1` 表项；=0 且存在 `L=1` 时 `RLB` 自身锁定 | 同上 |

**MML=1 的权限矩阵（`R3S1 表 19.1` 的逐行抄录）**

| L | R | W | X | M 模式 | S/U 模式 |
|---|---|---|---|---|---|
| 0 | 0 | 0 | 0 | access exception | access exception |
| 0 | 0 | 0 | 1 | access exception | 仅可执行 |
| 0 | 0 | 1 | 0 | 可读可写 | 只读 |
| 0 | 0 | 1 | 1 | 可读可写 | 可读可写 |
| 0 | 1 | 0 | 0 | access exception | 只读 |
| 0 | 1 | 0 | 1 | access exception | 可读可执行 |
| 0 | 1 | 1 | 0 | access exception | 可读可写 |
| 0 | 1 | 1 | 1 | access exception | 可读可写可执行 |
| 1 | 0 | 0 | 0 | 锁定不可访问 | access exception |
| 1 | 0 | 0 | 1 | 锁定仅可执行 | access exception |
| 1 | 0 | 1 | 0 | 锁定共享代码段：M 与 S/U 都只可执行 | 同左 |
| 1 | 0 | 1 | 1 | 锁定共享代码段：M 可读可执行 | 仅可执行 |
| 1 | 1 | 0 | 0 | 锁定只读 | access exception |
| 1 | 1 | 0 | 1 | 锁定可读可执行 | access exception |
| 1 | 1 | 1 | 0 | 锁定可读可写 | access exception |
| 1 | 1 | 1 | 1 | 锁定共享数据段：M 与 S/U 都只读 | 同左 |

依据：`R3S1 表 19.1`（PDF p375–p376 / printed 348–349）；本表与
`spec/ip/memory_model.md §4.5`、`models/iss/internal/cpu/pmp.go::smepmpTable` 逐行一致。

- **实现口径（2026-11-13 缺陷 D-A 后定案）**：RTL 必须**逐行查表**
  （`rtl/mmu/openpif_pmp.sv::f_smepmp_perm` 的 16 个 case 字面量），**禁止**改写成
  逻辑公式或做代数化简。曾经的公式版（`M.r = R&(W|~X)`、`SU.x = X&(R^W)` 等）
  在行 `0011/0110/0111/1010/1011/1101` 上与表不符，而「8+8 行逐行验证」验证的
  恰是该公式本身（自证），导致 RTL 与手册/ISS 长期分歧。
- 验证：`verification/tb/unit/tb_openpif_pmp.sv::f_tab19` 是同一张表的独立抄录，16 行逐行断言
  （行 `1011`/`1101` 另有显式断言）；`m3_mmu_cov` 段 M3 在真机（S 态→M 态）上
  走这两行的 M 读与 store 拒绝路径，并由 RTL↔ISS lockstep 校验两侧一致。

- `EPMP_EN=0` 时 `mseccfg` 与表 19.1 规则不存在，PMP 退化为标准语义（`R3S1 表 1.1`，PDF p32 / printed 5）。
- `pmpcfg[6:5]` 保留位读回值手册未列（`memory_model.md` M-U9）→ **【设计选择】M-M-10**：硬连 0，写入忽略。
- 表项数配 8/16/32 时越界 CSR（`memory_model.md` M-U10）→ 这些地址不在实现集（`f_is_pmpcfg`/`f_is_pmpaddr` 截断）⇒ 读写都投递**非法指令异常**（`csr.md` A-217；2026-11-13 前为「A-30 哑寄存器：读 0、写忽略、不抛异常」）。


#### 3.9 实现回填（2026-11-13，MMU/PMP RTL 落地后的接口增量）

实现 (`rtl/mmu/openpif_mmu.sv` / `openpif_pmp.sv`) 相对 §3.2/§3.8 的增量，均已 lint 0/0 且单测覆盖：

| 增量 | 原因 | 集成方要求 |
|---|---|---|
| `mmu_tlb_flush_va_vld` / `mmu_tlb_flush_asid_vld` | §3.2 用「rs1/rs2=x0 → va/asid=0」编码，与合法 VA=0 不可区分 | **LSU 必须驱动这两位**，标志「本次 flush 是否带 va/asid」 |
| `mmu_ram_err_vld` / `mmu_ram_err_ramid[2:0]` | §6.3 要求 jTLB 奇偶错上报 RAMID 4/5，但 §3.2 无端口 | 接 MCER 上报路径 |
| PMP 查询端口 **5 路**（fetch + 3 D lane + PTW），非 §3.8 的 4 路 | 三个 D lane 可同拍各命中 uTLB 并同拍查询 | 无额外面积（两个 `openpif_pmp` 实例：4 路请求侧 + 1 路 walker），同时断开组合环 |
| `dtlb_resp_size` 仍 2 bit；Sv48 512GiB 叶内部按 PSZ_512G 算，端口饱和为 `2'b11` | W0=Sv39 不会触发 | 无功能缺口 |
| `dtlb_req_addr_misalign` 接收但不消费 | 跨页拆分归 LSU（M-L-03） | LSU 负责拆分 |
| **M-M-12 的 PMA/SYSMAP 检查在 L1D 侧**：`SO=1` 区域的 PTE 地址 → `ptw_l1d_resp_err` → access fault | PMA 不在 MMU 边界内 | **M3Cache 需在 L1D 实现 PMA 并回 `ptw_l1d_resp_err`** |
| MMU 新增 3 个锁定派生输出 `pmp_cfg_locked_o[15:0]` / `pmp_addr_locked_o[15:0]` / `pmp_mseccfg_locked_o[2:0]`（来自请求侧 `openpif_pmp` 实例） | §3.8 的 `L` / `RLB` / `MML` / `MMWP` WARL 需要由 CSR 写路径落地（原实现三个信号悬空 → 缺陷 D-B） | 顶层已接线到 `openpif_csr.i_pmp_*_locked`；新集成方 MUST 同样接线，否则锁定语义失效 |
| **`itlb_req_rdy` 在「失效请求已受理、尚未开跑」（`fl_req_q=1`）期间同样拉低** | 原式只看 `flush_busy`：当一次 walk 刚结束、`MM_FLUSH` 尚未开跑的那一拍，rdy 会短暂回高。核心用 `itlb_req_rdy` 的 0→1 判 `sfence.vma` 完成（`openpif_core.sv` 的 `sfence_low_q`/`sfence_busy_q`），因此该拍会让 sfence **提前完成**，旧 TLB 条目存活到 `satp` 切换之后（stale-TLB，表现为 sv39 打开后取指翻译成错误权限/地址） | 请求方仍按「rdy 0→1 = 失效完成」消费即可，不必改协议；**MUST NOT** 在 rdy=0 期间假定失效已完成。回归：`verification/tb/unit/tb_openpif_satp_enable.sv` T12（回退该行即 FAIL） |

## 4 L1 I-Cache（`openpif_l1i`）

### 4.1 组织与 VIPT

| 项 | 规格 | 依据 |
|---|---|---|
| 容量 / 相联 / 行 | 32KB（可配 64KB）/ 2 路 / 64B | `R3S1 §7.2.1`（PDF p88 / printed 61）；表 1.1（PDF p30 / printed 3） |
| set 数 | 256（64KB → 512）（推导） | 32KB ÷ (2×64B) = 256 |
| 索引方式 | **VIPT**：索引取 VA，tag 比较用 PA | `R3S1 §7.2.1`（PDF p88 / printed 61） |
| 索引位 | `VA[13:6]`（32KB，8 bit → 256 set）；64KB 时 `VA[14:6]`（9 bit → 512 set）；offset `VA[5:0]` | 同上；`cache_mmu.md` §4.3 |
| tag 位宽 | `PA[PA_W-1:12]` = 28 bit（PA40），**含 `PA[13:12]`** | `sram_list.md` SRAM-01「tag 粒度 28 bit」；【设计选择】M-C-01 |
| 读宽度 | 128 bit/拍（16B） | `R3S1 §7.2.1`（PDF p88 / printed 61） |
| 替换 | 每 set FIFO（2 项，1 bit 指针） | `R3S1 §7.2.1`（PDF p88 / printed 61） |
| 校验 | 奇偶：tag 28 bit/路 1 bit、data 32 bit/1 bit | §7.7.1（PDF p98 / printed 71）；`sram_list.md` SRAM-01/02 |
| 存储 | SRAM-01（256×59，Parity 版 61）、SRAM-02（1024×32`_nobw` ×8） | `sram_list.md` §2.1 |
| 复位 | 硬件 invalidate 清有效位；SRAM 无复位端 | §7.6（PDF p96 / printed 69）；`sram_list.md` §1.1 |

- **【设计选择】M-C-01 的理由**：若 tag 只存 `PA[PA_W-1:14]`，则同一 set 内 `PA[13:12]` 不同的行会**误命中**（VA 索引与 PA 索引不一致）。tag 包含 `PA[13:12]` 后最多出现「同一 PA 在 2 个 set 各有一份」，只浪费容量、不产生错误命中；该 PA 副本对 I-Cache 无害（I-Cache 非一致，靠 `fence.i` 维护）。
- `MHCR.IE=0` 时 I-Cache 关闭（复位默认关闭），关闭时取指直取总线（`R3S1 §7.6`，PDF p96 / printed 69；`MHCR.IE` PDF p395 / printed 368）。

### 4.2 路预测

| 项 | 规格 | 依据 |
|---|---|---|
| 每 set 预测信息 | 1 bit（指向下一拍应访问的 way） | `R3S1 §7.2.2`（PDF p88–p89 / printed 61–62）；SRAM-01 位宽 59 = 2×28 + V×2 + 1（推导） |
| 两类预测 | 顺序访问（沿用上次命中路）、跳转访问（分支目标取指时随目标带路预测信息） | `R3S1 §7.2.2`（PDF p88–p89 / printed 61–62） |
| 使能 | `MHINT.IWPE` | §19.4.1.6（PDF p402 / printed 375） |
| 预测有效时 | 未预测路 `CEN*` 拉高（不访问） | `R3S1 §7.2.2`（PDF p88–p89 / printed 61–62）；`cache_mmu.md` §4.3 |
| 预测失败 | 下一拍访问另一路；命中后修正预测位；**不产生体系结构可见影响** | 【设计选择】M-C-03 |
| 维护 | BTB 维护路预测信息 | `R3S1 §7.2.5`（PDF p89 / printed 62） |

### 4.3 缺失/回填与预取

```mermaid
stateDiagram-v2
  [*] --> IDLE
  IDLE --> LOOKUP : fetch_req
  LOOKUP --> HIT : tag 命中 预测路或双路
  LOOKUP --> MISS : 两路均不命中
  HIT --> IDLE : 128 bit 数据加 parity 检查
  MISS --> REQ : 分配 MSHR 共 4 项
  REQ --> REFILL : 向 L2 发读 关键字优先
  REFILL --> VALID : 写 data tag 与有效位
  VALID --> IDLE : 唤醒请求者
  REFILL --> ERR : 总线 Error 或 parity 错
  ERR --> REQ : 无效该行并重取 最多 2 次
  ERR --> IDLE : 超限则取指 access fault cause 1
```

| 项 | 规格 | 依据 |
|---|---|---|
| 缺失处理 | 分配 MSHR（`IFU_MSHR=4`，推导：与 I 侧 1 行/拍回填 + 预取 1 行匹配）；向 L2 请求整行 | `R3S1 §7.2.1`（PDF p88 / printed 61）；§11.1.2（PDF p127 / printed 100） |
| 回填宽度/拍数 | 内部 `l1i_l2_refill_*` 128 bit/拍，**4 拍完成 64B 行**（`l1i_l2_refill_last` 收尾）；与外部总线的 4 拍/LEN=4 同拍数 | `R3S1 §2.3.3`（PDF p39 / printed 12）；§11.1.3（PDF p128 / printed 101） |
| 回填顺序 | 关键字优先（critical-word-first） | `R3S1 §2.3.3`（PDF p39 / printed 12） |
| 指令预取 | `MHINT.IPLD=1` 时缺失后预取**下一条连续行**到预取缓冲；命中缓冲直接回填 | `R3S1 §7.5.1`（PDF p95 / printed 68） |
| 预取约束 | 预取行须与当前行**同页**；读敏感外设地址不得进入指令空间 | 同上 |
| 预取缓冲 | 2 项（64B/项），FIFO | 【设计选择】M-C-02 |
| 缺失可 snoop D-Cache | I-Cache 缺失时可用开关位允许 snoop D-Cache | `R3S1 §7.2.1`（PDF p88 / printed 61）（开关位号 UNKNOWN，`cache_mmu.md` U-05） |
| 关闭状态 | `MHCR.IE=0` 时直取总线，不做分配 | `R3S1 §7.6`（PDF p96 / printed 69） |

### 4.4 校验、错误与 RAMID

| 项 | 规格 | 依据 |
|---|---|---|
| 校验使能 | `MHINT` bit 19 统一使能 I/D 两侧 | §7.7.1（PDF p98 / printed 71） |
| 1 bit 错（tag 或 data） | 检测到 → 无效该行、重新向总线取指回填；记 `MCER/SCER` 的路/索引；不报中断 | 同上 |
| 2 bit 及以上 | 无法检测 | 表 7.6（PDF p98 / printed 71） |
| `RAMID` | tag=0、data=1；注入 `MEICR` | `sram_list.md` §3.1；§19.4.1.9（PDF p405 / printed 378）；§19.4.3.4（PDF p413 / printed 386） |
| 清除 | 仅 M 态写 0 可清 `MCER` | §7.7.1（PDF p98 / printed 71） |

### 4.5 L1I 接口（`openpif_ifu` ↔ `openpif_l1i` ↔ L2/CIU）

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `l1i_req_vld` / `l1i_req_rdy` | I/O | 1/1 | `clk` | 0/—（组合） | 取指请求（16B/拍） |
| `l1i_req_va` | I | 64 | `clk` | 0 | 虚拟地址（offset 用于选 16B） |
| `l1i_req_way_pred` | I | 2 | `clk` | 0 | `{有效, way}`；无效（`2'b0?`）时双路读 |
| `l1i_resp_vld` / `l1i_resp_rdy` | O/I | 1/1 | `clk` | 0/0 | 数据节拍有效 / IFU 可接收；握手判据恒为 `l1i_resp_vld & l1i_resp_rdy`（BM-2，hold-until-accept，与 `mas_frontend.md` §7.1 的 `l1i_resp_rdy_o` 同一端口） |
| `l1i_resp_data` | O | 128 | `clk` | UNKNOWN | 指令数据（≤16B 有效） |
| `l1i_resp_hit` / `l1i_resp_way` | O | 1/1 | `clk` | 0/0 | 命中与命中路 |
| `l1i_resp_parity_err` | O | 1 | `clk` | 0 | 奇偶错（触发重取） |
| `l1i_req_pa` | I | `PA_W` | `clk` | 0 | I-uTLB 翻译结果（tag 比较用） |
| `l1i_miss_vld` / `l1i_miss_line` | O | 1/`PA_W` | `clk` | 0/0 | 行缺失（供 IFU 停顿） |
| `l1i_l2_refill_vld` / `l1i_l2_refill_data` | I | 1/128 | `clk` | 0/UNKNOWN | 自 L2 回填（**128 bit/拍**，4 拍/行；内部通路命名见 §2.10 的分层口径） |
| `l1i_l2_refill_last` | I | 1 | `clk` | 0 | 行末拍（第 4 拍） |
| `l1i_dvm_inval_vld` / `_op` | I | 1/2 | `clk` | 0/0 | `ICACHE.IALLS`/`fence.i` 广播 |
| `l1i_cacheop_vld` | I | 1 | `clk` | 0 | 前端在**退休点**发起的 I-cache 操作（C-5） |
| `l1i_cacheop_op` | I | 3 | `clk` | 0 | 0=IALL、1=IALLS、2=IPA、3=IVA、4=`fence.i` 单行 |
| `l1i_cacheop_va` | I | 64 | `clk` | 0 | IPA/IVA 的操作地址 |
| `l1i_cacheop_done` | O | 1 | `clk` | 0 | 操作完成，放行取指（C-4 新增） |
| `l1i_cfg_ie` / `l1i_cfg_iwpe` / `l1i_cfg_ipld` | I | 1/1/1 | `clk` | 0/0/0 | `MHCR.IE`、`MHINT.IWPE/IPLD` |
| `l1i_err_vld` / `l1i_err_way` / `l1i_err_index` | O | 1/1/`IDX_W`(8) | `clk` | 0/0/0 | 送 `MCER`（RAMID=0/1）；`IDX_W = log2(L1_SETS)`，64KB 配置为 9（§1.3 W-21） |
| `l1i_pmu_access` / `l1i_pmu_miss` | O | 1/1 | `clk` | 0/0 | 事件 0x1/0x2（表 15.9，PDF p167 / printed 140） |

- **响应通道（BM-2）**：`l1i_resp_*` 采用 hold-until-accept —— `l1i_resp_vld=1` 表示有节拍待接收，`l1i_resp_rdy=0` 时 L1I **保持** `vld/data/hit/way/parity_err` 不变，直到握手成功；一次 64B 行回填隐含「连续 4 拍 × 16B、同一行内地址递增」，故不需要 `resp_last`（与 `mas_frontend.md` §7.1 的冻结结论一致）。
- **I-cache 操作指令的所有权（C-5 裁决）**：`ICACHE.IALL/IALLS/IPA/IVA` 与 `fence.i` 由**前端在退休点**发起（`mas_frontend.md` §2.6、§7.1），L1I **不做指令译码、不做权限判定**，只执行「整表/按地址/单行失效」并在完成后回 `l1i_cacheop_done`；前端收到 done 后才放行取指。
- 失效粒度：`IALL/IALLS` 清全部有效位（按 set 逐拍清，16 拍完成，与 §3.7 的 jTLB 整体失效同款）；`IPA/IVA` 按 PA/VA 逐 set 比较查找（≤256 拍）；`fence.i` 只失效当前行。DVM 广播失效由 CIU 经 `l1i_dvm_inval_*` 驱动，不经前端（`R3S1 §2.3.1`，PDF p39 / printed 12）。
- M1 直通模式（`ICACHE_EN=0`）下 `l1i_cacheop_*` 恒 0、`l1i_cacheop_done` 恒 1（无可失效内容，与 `mas_frontend.md` §7.1 的 M1 变体一致）。

## 5 L1 D-Cache（`openpif_l1d`）

### 5.1 组织与 PIPT

| 项 | 规格 | 依据 |
|---|---|---|
| 容量 / 相联 / 行 | 32KB（可配 64KB）/ 2 路 / 64B | `R3S1 §7.3.1`（PDF p91 / printed 64）；表 1.1（PDF p30 / printed 3） |
| set 数 | 256（64KB → 512）（推导） | 32KB ÷ (2 × 64B) = 256 |
| 索引 / tag | **PIPT**：索引 `PA[13:6]`、tag `PA[PA_W-1:12]`（28 bit）+ V | 同上 |
| 读宽度 | ≤128 bit；支持 B/H/W/D/Q | `R3S1 §7.3.1`（PDF p91 / printed 64） |
| 写宽度 | ≤256 bit，任意字节组合（由 LSU 合并后给） | 同上；§2.5 |
| 写策略 | 写回 + 写分配 / 写不分配（`MHCR.WA`）；写回固定（`MHCR.WB` 恒 1） | `R3S1 §7.3.1`（PDF p91）；（`MHCR` PDF p395 / printed 368） |
| 替换 | 每 set FIFO | `R3S1 §7.3.1`（PDF p91 / printed 64） |
| 校验 | tag 29 bit + 7 bit ECC；data 32 bit + 7 bit ECC | §7.7.2 表 7.7（PDF p99 / printed 72）；`sram_list.md` SRAM-03/04 |
| 存储 | SRAM-03（256 set × 2 way，位宽 ≥36）、SRAM-04（行 64B，每 32 bit 配 7 bit ECC） | `sram_list.md` §2.1 |
| 复位 | 硬件 invalidate；`MHCR.DE=0` 默认关闭 | §7.6（PDF p96 / printed 69） |

- 路选择：两路并行读（D-Cache 无路预测），tag 比较后二选一。
- `MHCR.DE=0` 时所有访问旁路到总线（`R3S1 §7.6`，PDF p96 / printed 69）。

### 5.2 写通路与写合并

| 项 | 规格 | 依据 |
|---|---|---|
| 写数据通路 | 256 bit 数据 + 32 bit 字节掩码；不足 32B 的写按掩码写入 | `R3S1 §7.3.1`（PDF p91 / printed 64）；SRAM 位写使能（`sram_list.md` §1.1） |
| 阵列内写形态 | **整行写**：部分写（B/H/W/≤32B）先读回旧行、按掩码合并、再整行写回（64B + 16×7 bit ECC 一次重算），见 §5.10 | 【设计选择】SRAM-MAP-01（`sram_map.md` §6）：宏无 byte-write-enable 时部分写无效，且部分写无法重算 ECC |
| 写分配 | `MHCR.WA=1`：缺失时先取行再写；`WA=0`：直写 L2 不分配 | `R3S1 §7.3.1`（PDF p91 / printed 64）；`MHCR.WA`（PDF p395 / printed 368） |
| 合并来源 | LSU 同拍 2 条 + SQ drain 的相邻同块项 | §2.5；`R3S1 §1.2.2`（PDF p29 / printed 2） |
| 自适应关闭 | `MHINT.AMR=1` 时连续多行 store 后关闭该页写分配；cache 操作期间冻结 | `R3S1 §7.5.3`（PDF p96 / printed 69） |
| 脏行淘汰 | 进 `WBUF`（8 项）后按序出总线 | A-34 |
| WBUF 内容 | **整行快照**（`wb_pa`/`wb_bank`/`wb_data[511:0]`），来源两处：脏受害行 EVICT 提交、cacheop clean（`op=3`，LSU 每笔 store 后发一次） | 【设计选择】A-34；L2-U-07 |
| WBUF 分配规则 | ① **同址快照合并**：同一行（`PA[39:6]`）已有有效 entry 且该 entry **不在出队中** → 复用该 entry（旧快照被新快照整行覆盖，省一笔写回）；② 该 entry 正在出队（`bk_st==BK_REQ` 且 `bk_wb` 指向它，正逐拍读 `wb_data`）→ **不覆写**，改分配其它空号；③ 同拍 evict 提交与 cacheop clean 不争同一空号（clean 停 1 拍）；④ 否则取最小空闲号 | 【设计选择】L2-U-07（原「最小 entry 号出队 + 最小空号分配」在低号 entry 先释放再重分配时会反转同址两份快照，旧值覆盖新值） |
| WBUF 出队规则 | 每 bank 一台引擎，**同一时刻只推进一笔写回**：从该 bank 的有效 entry 里按 entry 号取最小者，4 拍 × 128 bit 顺序发完才取下一笔（`bk_st`：IDLE→REQ→…，末拍释放 entry）；同 bank 内 WB 优先于回填/旁路。同一行的两份快照必然同 bank（`bank = set[0] = PA[6]`），故「旧快照整行写完才写新快照」由 bank 串行性保证 | 【设计选择】L2-U-07；`R3S1 §1.2.2`（PDF p29 / printed 2）写 8 路并发 |
| 阻塞边界 | WBUF 满（且无法同址合并）→ 缺失分配等待（`wb_free_ok=0` → `ev_commit` 保持、不推进 MSHR） | 【设计选择】A-34 |

### 5.3 缺失、MSHR 与写回

| 项 | 规格 | 依据 |
|---|---|---|
| MSHR | 8 项（`MSHR_NUM`），同行合并 | A-34；`R3S1 §2.2.4`（PDF p38 / printed 11） |
| 在飞读上限 | 与全局 42 个 cacheable 读共享信用计数 | `R3S1 §11.1.2`（PDF p127 / printed 100） |
| 回填 | 内部 `l1d_l2_*` 每 bank 128 bit/拍、**4 拍完成 64B 行**（双 bank 可并行填 2 行），关键字优先 | `R3S1 §2.3.3`（PDF p39 / printed 12）；§2.3.2（PDF p39）；§2.10 |
| 写回 | 脏行 + 被 snoop 命中 → 数据经 CIU/L2 | `R3S1 §7.4.1`（PDF p92 / printed 65）严格 Inclusive |
| 处理式缺失（miss-under-miss） | 支持：不同行可并行（非阻塞） | `R3S1 §2.2.4`（PDF p38 / printed 11） |
| 缺失与 CPU 访问冲突 | 同 set 的后续访问等待该 MSHR 完成（阻塞点仅此一处） | 【设计选择】M-C-05 |

```mermaid
stateDiagram-v2
  [*] --> IDLE
  IDLE --> LOOKUP : lsu 或 ptw 请求
  LOOKUP --> HIT : tag 命中且 ECC 通过
  LOOKUP --> MISS : 未命中
  HIT --> IDLE : 数据返回 1bit 错已纠
  HIT --> ECCERR : 2bit 错
  ECCERR --> IDLE : 返回原数据 中断 16 与 MCER
  MISS --> ALLOC : MSHR 分配或合并
  ALLOC --> WB_CHECK : 检查受害行
  WB_CHECK --> WBUF : 脏行入 WBUF
  WB_CHECK --> BUSREQ : 干净
  WBUF --> BUSREQ : WBUF 有空间
  BUSREQ --> REFILL : 发 L2 读
  REFILL --> INSTALL : 128 bit ×4 拍到齐
  INSTALL --> IDLE : 写 data tag 有效位并唤醒
  BUSREQ --> ERR : Error 响应
  ERR --> IDLE : access fault cause 5/7
```

### 5.4 MESI 一致性钩子

| 项 | 规格 | 依据 |
|---|---|---|
| 状态 | M（UniqueDirty）/ E（UniqueClean）/ S（ShareClean）/ I（Invalid） | `R3S1 §7.3.2`（PDF p91 / printed 64） |
| 维护范围 | 页属性 shareable 且 cacheable 时硬件维护；non-shareable 不维护 | 同上 |
| 局部监测器 | 每核 1 个（LR/SC），状态机 IDLE/EXCLUSIVE + 地址 + Size | `R3S1 §7.3.3`（PDF p91 / printed 64） |
| 全局监测器 | 每核 1 个（在 L2），只用于 non-cacheable 页的 LR/SC | 同上（PDF p92 / printed 65） |
| snoop 缓冲 | CIU 侧 2 路监听缓冲，可并行处理多个监听请求 | `R3S1 §2.3.1`（PDF p39 / printed 12） |
| 监听命中 M 态 | 按 snoop 类型（Shared/Unique/Clean/Invalidate）供数并迁移状态 | `R3S1 §7.3.2`（PDF p91 / printed 64） |
| DVM | `sfence.vma`/`ICACHE.IALLS` 广播经 CIU 送达各核 | `R3S1 §2.3.1`（PDF p39 / printed 12）；§19.4.1.6（PDF p403 / printed 376） |

L1D ↔ CIU 信号：

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `l1d_ciu_snoop_req_vld` / `_req_rdy` | I/O | 1/1 | `clk` | 0/—（组合） | 监听请求握手：`vld` 由 CIU 来、`rdy` 由 L1D 给（CIU 侧 2 路监听缓冲，可并行） |
| `l1d_ciu_snoop_req_addr` | I | `PA_W` | `clk` | 0 | 监听物理地址（行地址） |
| `l1d_ciu_snoop_req_type` | I | 2 | `clk` | 0 | 00=Shared、01=Unique、10=Clean、11=Invalidate |
| `l1d_ciu_snoop_rsp_vld` / `_rsp_rdy` | O/I | 1/1 | `clk` | 0/—（组合） | 响应握手：`vld` L1D 输出、`rdy` CIU 输入 |
| `l1d_ciu_snoop_rsp_hit` | O | 1 | `clk` | 0 | 命中（0 = 本核不持有该行） |
| `l1d_ciu_snoop_rsp_state` | O | 2 | `clk` | 0 | 迁移后的 MESI 状态：00=I、01=S、10=E、11=M |
| `l1d_ciu_snoop_data_vld` / `_data_rdy` | O/I | 1/1 | `clk` | 0/—（组合） | 供数通道握手：`vld` L1D 输出、`rdy` CIU 输入 |
| `l1d_ciu_snoop_data` | O | 256 | `clk` | UNKNOWN | 供数：32B/拍 × 2 拍 = 整行（CIU 侧再按 ACE CD 拆 4 拍 × 128 bit 发出） |
| `l1d_ciu_snoop_data_last` | O | 1 | `clk` | 0 | 供数末拍（第 2 拍） |
| `l1d_snoop_block` | O | 1 | `clk` | 0 | 1 = 正在处理原子/RMW，暂缓监听（握手可被无限延迟） |
| `dvm_inval_vld` / `dvm_inval_va` | I | 1/64 | `clk` | 0/0 | DVM：I-Cache/TLB 失效广播 |

### 5.5 校验与 `RAMID`

| 项 | 规格 | 依据 |
|---|---|---|
| tag ECC | 29 bit + 7 bit；1 bit 自动纠正并返回正确数据；2 bit 检出 → 中断（向量 16），需软件按 `MCER` 无效该行 | §7.7.2 表 7.7（PDF p99 / printed 72） |
| data ECC | 32 bit + 7 bit，行为同上 | 同上 |
| 使能 | `MHINT` bit 19 | §7.7.2（PDF p99 / printed 72）；§19.4.1.6（PDF p402 / printed 375） |
| `RAMID` | tag=2、data=3；注入 `MEICR` | `sram_list.md` §3.1；§19.4.1.9（PDF p405 / printed 378） |
| 记录 | `MCER/SCER`：`ERR_VLD`/`ECC_FATAL`/`FIX_CNT`/`RAMID`/`ERR_WAY`/`ERR_INDEX`，M 态写 0 清除 | `sram_list.md` §3.1；§7.7.2（PDF p99 / printed 72） |
| 中断 | 2 bit 错经 `MCIP` 触发核内向量 **16** | §7.7.2（PDF p99 / printed 72） |
| 校验关闭 | 数据通路位宽与延迟不变（旁路），错误不报 | `sram_list.md` §3.4 |

### 5.6 L1D 接口（`openpif_lsu`/PTW ↔ `openpif_l1d` ↔ L2/CIU）

LSU 侧信号见 §2.9（`lsu_l1d_*`），L1D↔L2 内部通路见 §2.10（`l1d_l2_*`，128 bit × 2 bank），到外部总线的 128 bit 通路见 §2.10 的 `l1d_bus_*`。PTW 与 cache 操作用同一组端口的两个独立请求者，仲裁固定优先级 **LSU > PTW > cacheop**（【设计选择】M-C-05）。

| 信号 | 方向 | 位宽 | 时钟域 | 复位值 | 说明 |
|---|---|---|---|---|---|
| `ptw_l1d_req_vld` / `_rdy` | I/O | 1/1 | `clk` | 0/—（组合） | PTW 的 PTE 读写请求 |
| `ptw_l1d_req_pa` / `_op` | I | `PA_W`/2 | `clk` | 0/0 | 00=读 8B，01=写 8B（A/D 更新） |
| `ptw_l1d_req_wdata` | I | 64 | `clk` | 0 | 更新后的 PTE 值 |
| `ptw_l1d_resp_vld` / `_rdata` / `_err` | O | 1/64/1 | `clk` | 0/UNKNOWN/0 | PTE 数据与总线错误 |
| `cacheop_req_vld` / `_op` / `_addr` | I | 1/3/`PA_W` | `clk` | 0/0/0 | `DCACHE.*` 遍历（§6）。op 编码（as-built）：0=全表 clean+inv、1=单 set/way clean+inv、2=按 PA 单行 clean+inv、3=按 PA 单行 clean、4=全表 inv、5=按 PA 单行 inv、**6=单 set/way clean（`th.dcache.csw`）、7=单 set/way inv（`th.dcache.isw`）**；set/way 寻址用 `_addr[13:6]=set`、`_addr[0]=way`（32 KB/256 set 配置），core 在发 `csw/cisw/isw` 前把 `rs1[31]`（way）搬到 bit0 |
| `l1d_cfg_de` / `_wa` / `_amr` | I | 1/1/1 | `clk` | 0/0/0 | `MHCR.DE/WA`、`MHINT.AMR` |
| `l1d_cfg_ecc_en` | I | 1 | `clk` | 0 | `MHINT` bit 19 |
| `l1d_err_vld` / `_fatal` / `_way` / `_index` | O | 1/1/1/`IDX_W`(8) | `clk` | 0/0/0/0 | 送 `MCER`（RAMID=2/3）；`IDX_W = log2(L1_SETS)`，64KB 配置为 9（§1.3 W-21） |
| `l1d_pmu_ld_access` / `_ld_miss` / `_st_access` / `_st_miss` | O | 1/1/1/1 | `clk` | 0 | 事件 0xC/0xD/0xE/0xF（表 15.9，PDF p167 / printed 140） |
| `l1d_lrsc_state` | O | 1 | `clk` | 0 | 局部监测器 IDLE/EXCLUSIVE（送 LSU） |

### 5.9 实现回填（2026-11-13，M3 集成暴露的 6 个上游缺陷）

M3 接线（7 个 directed 用例 + `m3_mem` lockstep）通过后，集成侧在 `rtl/cache/openpif_l1d.sv`
与 `rtl/mmu/openpif_mmu.sv` 中定位到 5 个**真实上游缺陷**；缺陷 6（PTW 的 PMA 错误驻留 →
整机死锁）是覆盖率补洞用例 `m3_cov` 暴露后新增的第 6 条。表中给出现象、根因、修法与
新增的回归断言（每条断言在修复前的 RTL 上都会 FAIL，已做反向验证）。

| # | 位置 | 现象（修复前） | 根因 | 修法 | 回归断言 |
|---|---|---|---|---|---|
| 1 | `openpif_l1d.sv` `f_sz_mask(size)` | 旁路/NC 写被截断：`size=0`（byte store）整笔被掩成空写（L2 按 `wstrb==0` 判成 **NC 读**，写丢失）；`size=1/2/3` 分别只给 1/3/7 字节 | 实现用 `(1<<size)-1`，注释要求的语义是「**2^size** 个 1」→ 每档少 1 字节 | 逐档显式赋值 `1/3/F/FF/FFFF/FFFF_FFFF`（`101`=32B；`110/111` 未定义按整窗） | `tb_openpif_l1d` T10b：`size=000`、`pa[3:0]=5` 的单字节 store 必须以写形式到达 L2（`ncw_cnt+1`） |
| 2 | `openpif_l1d.sv` NC 请求的 `l1d_l2_req_wdata/_wstrb` | `pa[3:0]≠0` 的 NC 写**落错位**（数据/掩码落在 −`pa[3:0]` 处），且窄写掩码被移空后变成读 | 旁路队列的 lane0 = `pa` 所指字节，而 L2 窗口起点是 `pa & ~0xF`，必须**左**移 `pa[3:0]`；原实现用了右移（与 `l1d_bus_*` 通路的方向相反） | `DW'(bp_wdata << {pa[3:0],3'b0})` / `16'(bp_wstrb << pa[3:0])`；读通路保持右移（从窗口里取出 `pa` 起始的字节） | T10b：`pa[3:0]=5` 的 8B store → `wstrb=16'h1FE0`、`wdata = 64'h…<<40`；单字节 store → offset 5 命中、offset 0 为 0 |
| 3 | `openpif_l1d.sv` `p0_bypass_go` | `cfg_wa=0` 或 `cfg_amr=1`（写不分配）下的 **store miss 被静默丢弃**：没有任何存储器访问，请求永不响应 | `p0_bypass_go` 只置 `p0_done`（撤销 p0），**没有**把请求写进旁路队列；`bp_alloc_ok` 已具备却未使用 | 新增「3b」时序块：`p0_bypass_go` 当拍把 `p0_*` 写入 `free_bp`（`bp_store=req_is_store`、`bp_len3=0`）；同时把收请求的 `*_rdy`（旁路分支）与 `!p0_bypass_go` 相与，避免两个写者抢同一 `free_bp` | T13：`cfg_wa=0` / `cfg_amr=1` 的 store miss 必须产生 1 笔 NC 写（地址 16B 对齐 + 数据/掩码落位正确），且不分配行（`l2_fill_cnt` 不变），随后同地址 load 仍 miss |
| 4 | `openpif_mmu.sv` `mmu_tlb_flush_done` | 第二次 `sfence.vma` 起 `done` 可能恒 1 / 重复脉冲，请求方无法按脉冲判序（核心因此改用 `itlb_req_rdy` 先降后升的绕法） | 完成信号缺少「一次请求只答复一次」的受理状态：`mmu_tlb_flush_vld` 只要仍为高，失效引擎结束后会被当成**新请求**重新登记（`kind=10/11` 与 TVM 防御路径则逐拍重复置位） | 增加 `fl_act_q`（本次断言已受理）：仅在 `!fl_act_q` 时登记/答复一次，`vld` 撤销即清；`done` 由默认清零 + 单次置位构成**严格 1 拍脉冲**，请求方即使保持 `vld` 也不会重复失效/重复 done | `tb_openpif_mmu` T22：连续 3 次 sfence（两次 1 拍 `vld`、一次 `vld` 保持到 `done` 之后）各只允许 **1 个 1 拍脉冲**（修复前第 3 次给 8 个脉冲），且失效后必须重新走查 |
| 5 | `openpif_mmu.sv` `dtlb_req_acc` 端口文档 | 端口/常量注释按取指口径写成「00=fetch / 01=read / 10=write」，与实现 `ACC_LOAD=00 / ACC_STORE=01` 冲突，LSU 侧只能靠猜 | 该编码与 **PMP** 的 `chk_type_i`（00=fetch/01=read/10=write）是两套不同编码，注释串了口径 | 统一为实现的编码并在端口与 `ACC_*` 常量处写明：`00=load`、`01=store/AMO`、`10/11=保留`；取指走 `itlb_*`，**不得**用 00 表示 fetch（同时注明 PMP 是另一套） | `tb_openpif_mmu` T23：同一 `D=0` 叶上 `acc=00` 不产生 A/D 写、`acc=01` 必写 D；PMP 仅给 W 权限时 `acc=00` 被拒（AF 5）、`acc=01` 放行（编码整体互换会让 T5/T10/T13/T23 同时 FAIL） |

| 6 | `openpif_l1d.sv` `perr_pend`（PTW 的 PMA 错误响应） | 第一次「PTW 的 PTE 地址落在 **PMA-SO=1（Device）段**」之后：`ptw_l1d_req_rdy` 恒 0、`ptw_l1d_resp_vld` 恒 1（`resp_err` 也恒 1）→ 该次走查永不返回、后续每一笔走查都被这个**伪错误**打断，**整机死锁**（跑满 `--max-cycles`，trace 停在发起访存的前一条；ISS 侧正常报 access fault） | 错误被实现成**驻留标志**：`perr_pend` 只有复位清零、没有消费路径（置位在受理分支，而 `req_rdy`/`resp_vld`/`resp_err` 都直接读它）。但 §5.6 的 PTW 响应通道**没有 ready**，错误只属于「刚受理的那一笔请求」——驻留既无用（没有任何一拍需要它继续为 1）又会让第二笔请求永远等不到 `rdy` | 改成**一次性响应脉冲** `perr_rsp`：每个非复位拍默认清零，只在「受理 Device 区 PTE 请求」的分支置 1（= 受理后一拍给出 `resp_vld=1 / resp_err=1 / rdata=UNKNOWN`）；Device 分支的 `req_rdy` 改为 `!perr_rsp`（脉冲在飞的当拍不再收第二笔，两笔响应不会并成同拍）。PTW 是**单 outstanding**（`ptw_acc_q`），必在受理后一拍采样响应 → 错误**不需要驻留**，也不允许驻留 | `tb_openpif_l1d` T11 / T11b / T11c / T11d：Device PTE 必须回**一拍** `resp_err=1` 且**下一拍 `resp_vld` 归零**（不驻留）；随后段 0 的 cacheable PTE 读必须完成、`err=0`、数据正确；**第二次** Device PTE 请求必须重新被受理。端到端 `verification/testcases/directed/m3_fault` T4：两笔 Device 段页表走查都回 access fault 5，之后正常翻译仍成功——旧 RTL 在第二笔就 `FAILCODE=5`（负向自检：把 `perr_rsp <= 1'b0;` 默认清零删掉再跑，T11b/T11c/T11d 依次 FAIL） |

集成侧已知影响：核心在缺陷 4 修复前用 `itlb_req_rdy` 背压判定 sfence 完成，属**保守但正确**的
绕法，修复后仍然成立（`itlb_req_rdy` 在失效期间必为 0）。缺陷 6 的端到端症状曾被记成
「同一 VA 先 store 页错误、再取指页错误后不再退休」（`verification/testcases/directed/m3_cov/README.md` §4 第 3 条）；
复核结论是**同一根因的另一处触发点**，与「同一 VA」无关——详见 `mas_frontend.md` §5.4.1。

### 5.10 实现回填（2026-11-13，SRAM 宏化：L1I/L1D 切 wrapper + SRAM-MAP-01）

L1I/L1D 的 4 类阵列全部改为例化 `openpif_sram_macro`（此前直接例化 `openpif_sram_beh`），
并修掉宏化的唯一阻塞项 **SRAM-MAP-01**（部分写无法重算 ECC）。

**(a) 阵列 → 宏（与 `sram_map.md` §2.2 逐行一致）**

| 阵列 | 参数 | `MEM_W` | KIND | 片/way | 片数（2 way） |
|---|---|---|---|---|---|
| L1I TAG（SRAM-01） | 256×28，Parity 28 | 29 | 0（512×128，WEM） | 1 | 2 |
| L1I DATA（SRAM-02） | 256×512，Parity 32 | 528 | 0 | 5 | 10 |
| L1D TAG（SRAM-03） | 256×29，SEC-DED 29 | 36 | 0 | 1 | 2 |
| L1D DATA（SRAM-04） | 256×512，SEC-DED 32 | 624 | 0 | 5 | 10 |

两个 cache 合计 **24 片 KIND 0**（全部 `DS=1`，`WS` 见上表）。
实现选择：RTL 侧只有行为模型（`rtl/mem/openpif_sram_model.sv`）＋每阵列 `(* blackbox *)`
端口壳（`utils/synth/gen_sram_blackbox.py` → `logs/synth/sram_blackbox/`）；真宏替换在
DC/PD 侧完成（壳 → 工艺库宏，面积/`clk→Q` 取 Liberty）。RTL 不提供 `IMPL_MACRO` 参数，
`+define+OPENPIF_RAM_MACRO` 仅为流程兼容保留，仿真与综合的 RTL 源完全相同。
**L1I 无部分写**（tag/data 都是整字/整行写），宏化对它零代价。

**(b) SRAM-MAP-01：L1D 的部分写改成「读旧行 → 合并 → 整行写」（RMW）**

原实现把 `f_sh_mask(p0_wstrb)` 直接当位写使能发给数据阵列：仿真（beh）会做组合
读-改-写并**重算该组的 ECC**，但站点宏没有这个能力——`w0`（无 WEM）宏对部分掩码
直接不写，`w1`（KIND 0，有 WEM）宏只写数据位，被写组的 7 bit ECC 保持旧值 → 后续读
报 1/2 bit 错（`sram_map.md` §6 原文）。现在 L1D **不再向数据阵列发任何部分写掩码**：

| 拍 | 动作 |
|---|---|
| t | 写端口仲裁选中 `WR_PD`/`WR_SW` 且掩码非全 1 → **用读口读目标行**（`wr_way`/`wr_set`），锁存掩码/数据/来源 |
| t+1 | `dat_q` 有效 → 锁存旧行（本拍不发写，端口让给读：`wr_owner=WR_NONE`） |
| t+2 | 整行写回 `(old & ~mask) \| (data & mask)`，`wen_n` 全 0 → 16 个 ECC 码字全部重算 |

- 整行写（安装 `WR_INST`，掩码天然全 1）**不走** RMW，仍是 1 拍。
- 逻辑字是整行写，但**物理切片**仍可能部分：`MEM_W` = 528（L1I）/624（L1D）按 128 bit
  切 5 片，第 5 片只有 16 / 112 位有效、其余补齐位掩码为 0。这类「切片内部分写」必须由
  **带 WEM** 的宏承接 —— 这正是 L1 四类阵列全部选 KIND 0（`512×128 w1`）的原因
  （`sram_map.md` §2.2/§4.3），校验位本身的完整性不受影响（校验组仍在有效位内）。
- 只允许 1 笔 RMW 在飞（`rmw_st`）；RMW 的整行写回在写端口仲裁里**最高优先**，
  避免被安装/补写饿死；`RMW_CAP` 拍强制 `wr_owner=WR_NONE`，保证旧行读回的
  `dat_q` 不被同拍写掩盖。
- 不破坏 p0 比较：RMW 读的下一拍 `dat_q` 是本行数据，若与 p0 比较同拍会让
  `hit_data` 取错行 → RMW 读只在 `!p0_issued \|\| p0_done` 时发起（p0 在飞时写请求
  多等 1 拍，不引入死锁：p0 的推进不依赖写端口）。
- 对外契约不变：`lsu_l1d_req_rdy`/`ptw_l1d_req_rdy` 语义、`resp_*` 每笔恰好一笔、
  `l1d_snoop_block` 只**变长** 2 拍；ECC/Parity 语义（单 bit 纠+报、双 bit 报）
  由 wrapper 的整行写保证，与 beh 逐位一致。

**(c) 实测时序代价**（本机 Verilator；`regress.sh` 与 `verification/tb/unit/run_m3_cache_unit.sh`，其中 `regress.sh` 属本地流程脚本，）

| 指标 | 修复前 | 修复后 | Δ |
|---|---|---|---|
| 命中 store 的阵列写（相对比较拍） | +1 拍 | +3 拍 | **+2 拍** |
| 命中 store 的响应（相对比较拍） | +2 拍 | +4 拍 | +2 拍 |
| `tb_openpif_l1d` 总拍数 | 577 | 585 | +8（用例内 4 次部分写） |
| `tb_openpif_l1i` 总拍数 | 267 | 267 | 0 |
| `m3_mem` / `m3_xt` / `m3_cov` 拍数 | 6265 / 7822 / 8351 | 6321 / 7880 / 8401 | +0.9% / +0.7% / +0.6% |
| `m3_fault` / `m2_fp` / `m2_nanbox` / `m1_boot` | 2382 / 1283 / 933 / 1685 | 2396 / 1287 / 943 / 1687 | +14 / +4 / +10 / +2 |
| `m1_csr_trap` / `m2_trap_su` | 775 / 2071 | 775 / 2071 | 0 |

即：**每笔部分写固定 +2 拍**，整机 directed 用例 +0~0.9%，无功能/签名变化
（9/9 PASS + signature MATCH）。若后续要把这 2 拍压回 1 拍，只能把 SRAM `Q`
组合进写数据（Q→D 单拍路径，宏 `Tcq` 已占周期的 32–95%，不建议）。

**(d) 为什么不用「按组对齐写」**：L1D 的 ECC 粒度是 32 bit，一个 8B store 就跨 2 组、
一个 4B store 恰好 1 组但起始偏移任意（`pa[2:0]` 非对齐时跨组）。要让掩码恒按组对齐，
需要把非对齐写拆成 2 笔以上，反而比 1 笔 RMW 更贵，且拆写破坏「一笔请求一行内一次写」
的原子观感。

**(e) 验证**（本机 Verilator）

| 检查 | 命令 | 结果 |
|---|---|---|
| BEH 路径单测 | `bash verification/tb/unit/run_m3_cache_unit.sh all beh` | l1i **PASS 267 拍** / l1d **PASS 585 拍** |
| 宏路径单测（功能） | `bash verification/tb/unit/run_m3_cache_unit.sh all macro` | 同上，**逐拍相同**；T6/T7 的 ECC 单/双 bit 断言在「WEM + 校验位同字」语义下通过 |
| 宏路径 elaborate | `verilator --lint-only -DOPENPIF_RAM_MACRO`（或 `-GIMPL_MACRO=1`） | 各 **12 片** KIND 0（`DS=1`），0 warning |
| 全芯片回归 | `bash regress.sh --jobs 2`（本地流程脚本，） | **9/9 PASS + signature MATCH**（`m3_cov` 的 w2 是字节写语义的可失败断言） |
| lint | `bash rtl_lint.sh --path rtl` | **warnings=0 errors=0** |
| 行覆盖率（不得下降） | `rtl_coverage.sh --clean --jobs 2`（均为本地流程脚本，同一棵树，仅回退 `rtl/cache/openpif_l1{d,i}.sv` 再跑一次作对照） | 总 **88.48% → 88.65%**（2150/2430 → 2188/2468，E-4 门限 85% PASS）；`rtl/cache` 80.29% → **81.73%**；l1d 75.87% → **78.27%**（点数 344 → 382，**新增 38 点全部被 directed 用例覆盖**，即 RMW 每条语句都跑到）；l1i 91.30% 不变（例化替换不产生可执行行） |

### 5.11 复位 invalidate：清扫拍数与覆盖范围（2026-11-13 修复）

SRAM 无复位端（`sram_list.md` §1.1），L1D 的 tag 阵列只能靠 `rst_n` 之后的**清
扫引擎**建立复位值：`init_busy` 期间每拍由写端口 owner `WR_INIT` 写一个 set。

| 项 | 规格 | 备注 |
|---|---|---|
| 清扫拍数 | **`SETS` = 256 拍**（不变） | 旧实现也是 256 拍，但每拍只写 **way 0** |
| 每拍写入 | **全部 `WAYS` 路的 tag 阵列同时整字写** | 每路 tag 是独立 SRAM 实例，同拍写不同实例合法；写数据恒 0 |
| 覆盖行数 | `WAYS × SETS` = 2 × 256 = **512 个 tag 逻辑字** | {V=0, tag=0}，29 bit + ECC 同字重算 → 复位值确定 |
| 复位窗口 | `init_busy=1` 的 256 拍 | 期间 `pipe_block=1` → `lsu_l1d_req_rdy` / `ptw_l1d_req_rdy` = 0；`l1d_ciu_snoop_req_rdy=0`；cacheop 不受理 |
| 替代方案（未采用） | 每拍写一路，跑 `SETS × WAYS` = 512 拍 | 会让 `rdy=0` 窗口从 256 拍翻倍到 512 拍（~+256 cycle 的复位延迟）；并发写全路**零代价**，故不采用 |
| data 阵列 | **不清扫** | 数据阵列的每个读口/校验口都被 `tag_match_v`（含 V 位）门控，未安装行不可能被命中；任何有效行都由**整行写**建立（16×7 bit ECC 随整行重算） |

**缺陷（已修）**：旧 `init_busy` 分支把 `wr_way` 固定为 `1'b0`，只跑 256 拍 →
way 1 的 tag/valid/ECC 从未写过。行为模型里未写的 SRAM 字是 X，于是 4-state 仿真
（VCS）中 way1 的 `tag_q` 全 X ⇒ `tag_match_v[1]`/`hit_any`/`p0_done` 全 X ⇒
`pd_vld` 变 X ⇒ LSU 在 `LS_RESP` 里等一个永不成立的握手，**第一次数据访存永久挂死**
（Verilator 是 2-state，默认 0，所以本机回归一直是绿的）。

**修法**：`WR_INIT` 分支在 SRAM 控制块里单独处理，每拍对 `WAYS` 路的 tag 端口
`cen_n=0 / wen_n=全 0 / a=set / d=0` 并发整形（整字写，ECC 随之重算）。`wr_way`
对清扫不再有意义（只作写字段占位）。

**守卫**：`verification/tb/unit/tb_openpif_l1d.sv` 的 `check_reset_sweep()`（T0）在复位后直接遍历
2 × 256 个 tag 逻辑字，断言「无 X ∧ V=0 ∧ `init_busy` 已释放」；并在随后 4 拍断言
`ev_commit`/`ev_takes_free`/`cp_slot_ok`/`cp_wb_stall` 全部非 X（T0(b)，覆盖上面
第二处缺陷）。两条在 4-state 下对旧实现必失败；Verilator 是 2-state，此时 (a) 的
「V=0」与 (b) 的「非 X」恒真（vacuous），所以**该断言的真判据在 VCS**。

**第二处缺陷（同波发现并修）**：`ev_commit`（EVICT→WBUF 的提交标志）是唯一
没有复位值的 flop（`rst_n` 分支漏写）。4-state 下它是 X ⇒ `ev_takes_free`
（`ev_commit && ev_slot_ok && !ev_dup_vld`）为 X ⇒ `cp_slot_ok` 为 X ⇒
`cp_wb_stall` 为 X；而 cacheop 的 `CP_ACT` 分支是 `if (cp_rd_d && !cp_wb_stall)`，
条件为 X 时既不推进也不回 `CP_RD`（`cp_rd_d` 在 `CP_ACT` 拍被 `cop_gnt=0` 清掉）
⇒ **cacheop 永久卡在 `CP_ACT`**，LSU 的 store 停在 `LS_CLEAN` 等 `cacheop_done`，
整机挂死（`m1_boot` 的第 57 条指令之后）。修法：复位值补 `ev_commit <= 1'b0`。
**逐目录结论**：L1D 的 flop 现在全部有复位（`mesi_q`/`fifo_q`/`m_*`/`pd_*`/
`cp_*`/`sn_*`/`wb_*`/`bk_*`/`bs_*`/`bp_*`/`ev_commit`）；L1I 的 12 个状态变量也
全部在 `rst_n` 分支里（`vld_q`/`wpr_q` 复位即全表 invalidate，故 L1I 不需要清扫
引擎）。tag/data 阵列是唯一的「无复位端」存储，只能靠清扫或读侧门控。

**L1I 的对应结论**：`openpif_l1i` 的 V 位是触发器（`vld_q`，复位一次清全部
`WAYS × SETS`），tag/parity 阵列不做清扫也不需要；但**校验错采集**必须用
`vld_q[w][idx] ∧ tag 匹配` 门控（同波一并修），否则复位后未初始化行的 parity 输出
X 会经 `err_pulse` → `l1i_err_vld` 误报 ECC/中断。

### 5.11.1 复位确定性清单（4-state 审查口径）

「SRAM 无复位端、FF 有复位」是本模块复位确定性的唯一来源，审查时按下表逐项核对：

| 存储 | 类型 | 复位方式 | 违反时的症状 / 守卫 |
|---|---|---|---|
| L1D tag 阵列（`WAYS`×`SETS`，{V,tag}+ECC 同字） | SRAM | 清扫引擎：`SETS`=256 拍，**每拍并发整字写全部 way**（`WR_INIT`） | 漏 way ⇒ V/tag/ECC 为 X ⇒ `hit_any`/`p0_done` X ⇒ LSU 永久等握手。守卫：`tb_openpif_l1d` T0(a)（逐字 `$isunknown` + V=0） |
| L1D data 阵列（512 bit + 16×7 ECC） | SRAM | **不清扫**（见 §5.11 末行的门控论证）；有效行必由整行写建立 | 若哪天有通路不经 V 就消费 `dat_q`/`dat_chk_*`，会重新引入 X |
| L1D `mesi_q`/`fifo_q` + 全部状态 FF | FF | `rst_n` 分支 | `ev_commit` 曾漏复位（§5.11 第二处缺陷）。守卫：T0(b) 复位后 4 拍 `ev_commit`/`ev_takes_free`/`cp_slot_ok`/`cp_wb_stall` MUST 非 X |
| L1I `vld_q`/`wpr_q`/`fifo_q` | FF | `rst_n` 一次清 `WAYS`×`SETS` ⇒ 无需清扫引擎 | 若把 V 挪进 SRAM，必须补清扫引擎 |
| L1I tag/data 阵列（tag 无 V 位） | SRAM | **不清扫**；tag/parity 只在 `vld_q[w][idx] ∧ tag 匹配` 时采信 | 未门控 ⇒ 未初始化行 parity X ⇒ `err_pulse` X ⇒ 误报 ECC/中断（本波已修） |
| L2 的 37 个状态 FF | FF | `rst_n`（同口径逐名核对，本波无缺） | 阵列读侧门控未在本波核对 |

**VCS 严格 4-state 实测（无任何 init plusarg，`utils/rtl_sim_vcs.sh` 默认）**：
`m1_boot` PASS **1687** + MATCH、`m3_mem` PASS 6321 + MATCH、`m3_xt` PASS 7900 + MATCH、
`m3_xt_pair` PASS 6459 + MATCH；`m1_boot --xinit`（旧绕过）同样是 **1687** —— 周期逐拍
一致，证明绕过已无作用。修前（way0-only + `ev_commit` 无复位）同一命令 FAIL 1000000/200000
（跑满上限，signature 仍 MATCH）。

## 6 Cache 操作指令与 CSR 交互

| 项 | 规格 | 依据 |
|---|---|---|
| 指令集 | 18 条 `ICACHE.*` / `DCACHE.*`（IALL/IALLS/IPA/IVA/CIALL/CIPA/CISW/CIVA/CALL/CPA/CPAL1/CVA/CVAL1/CSW/ISW/…） | `R3S1 §7.6.3 表 7.5`（PDF p97 / printed 70）；§3.2.4 表 3.9（PDF p54 / printed 27） |
| 作用域 | 带 `L1` 后缀仅作用 L1；无后缀含 L2；`DCACHE.CALL` 阻塞执行 | 表 3.9（PDF p54 / printed 27）；§18.4.1（PDF p318 / printed 291） |
| 参数 | set/way 取自 `rs1` 位域、`rs2` 承载 way（32K → `rs1[13:6]`，64K → `rs1[14:6]`） | §3.2.4（PDF p54 / printed 27）；§18.4（PDF p319 / printed 292） |
| 权限 | 执行权限 M/S；U 态非法（`MXSTATUS.UCME=0`）；`CUSTISAEE=0` 且 `COPINSTEE=0` 时非法 | §18.4（PDF p317 / printed 290）；§19.4.1.1（PDF p393–p394 / printed 366–367） |
| 发起者（I 侧） | `ICACHE.*` 与 `fence.i` 由**前端在退休点**发起，L1I 只做失效 + `l1i_cacheop_done` 回执（C-5）；不经 LSU | §4.5；`mas_frontend.md` §2.6、§7.1 |
| 遍历引擎（D 侧） | `DCACHE.*` 由 LSU 译码后在 L1D 内遍历：全部/set-way/单地址三种；每条 1 行/拍；期间冻结预取与自适应写分配 | `R3S1 §7.5.2`（PDF p95 / printed 68）；§7.5.3（PDF p96 / printed 69）；§4.5（I 侧仅失效） |
| `CBCF=1` | Clear 类指令附带 Invalidate（flush） | `MHINT.CBCF`（PDF p402 / printed 375） |
| 广播 | `*ALLS`、`fence.i` 走 DVM；`MHCR.FENCEI_BROAD_DIS` 可关闭 | §19.4.1.6（PDF p403 / printed 376） |
| 复位默认 | L1 I/D 硬件 invalidate 且默认关闭；L2 自动开启且不可关闭；L1 关闭时 L2 缺失仍回填 | §7.6（PDF p96 / printed 69） |

- CSR 交互清单（供 `openpif_csr` 例化本块时的端口对齐）：`MHCR{IE,DE,WA,WB}`（PDF p395 / printed 368）、`MCOR{BHT_INV,BTB_INV,脏表项清除}`（PDF p396 / printed 369）、`MHINT{DPLD,D_DIS,AMR,AMR2,IPLD,LPE,IWPE,ECC,L2PLD,L2_DIS,TLB_BROAD_DIS,FENCEI_BROAD_DIS,CORR_DIS,TLBPLD,CBCF}`（PDF p401–p403 / printed 374–376）、`MCCR2{ECCEN,DLTNCY,DSETUP,TLTNCY,TSETUP,IPRF,TPRF,PAE,L2EN,RFE}`（PDF p397–p399 / printed 370–372）、`MCER/SCER`、`MEICR`（PDF p405/p413 / printed 378/386）、`MCINS/MCINDEX/MCDATA0/1`（§19.4.3，PDF p409 起 / printed 382 起）。
- 复位值参考：`MHCR=0x11FF`、`MHINT=0x31EA32C`、`MXSTATUS=0x638000`（`R3S1 §16.1`，PDF p172 / printed 145）。

## 7 验收点

每条给出**可观测判据**与出处；验证在这四条 block 的 TB 上执行。

### 7.1 LSU

| 编号 | 验收判据 | 依据 |
|---|---|---|
| A-LSU-1 | 两路标量访存同拍发射、1 条/拍数据吞吐；矢量单发射 128 bit/拍 | §2.2；`R3S1 §2.2.4`（PDF p38 / printed 11） |
| A-LSU-2 | load 命中固定 4 拍返回，ECC 纠错后数据正确 | §2.2；§7.3.1（PDF p91 / printed 64） |
| A-LSU-3 | `MM=1` 的非对齐 load/store 正确拆分并拼接（A-99；RTL 判据不看 PMA 属性）；`MM=0` 时产生 cause 4/6 且 `mtval`=VA；**A-150 起 `SO=1` 不再单独产生 cause 4/6**（规格口径的差异见 §2.4） | §2.4；`MXSTATUS.MM`（PDF p393 / printed 366）；表 5.2（PDF p73 / printed 46） |
| A-LSU-4 | 跨 4KB 的非对齐访问两段分别翻译；任一段 page fault 时按「低地址优先」报错；`LSU Cross 4K` 事件递增 | §2.4；事件 0x17（PDF p167 / printed 140） |
| A-LSU-5 | 同拍 2 条相邻 store 合并为一笔 ≤256 bit 写且字节掩码正确；`SO=1` 不合并 | §2.5；§7.3.1（PDF p91 / printed 64） |
| A-LSU-6 | 8 通道 stride（含负 stride、stride 绝对值 ≤32 行）建立/推进正确；`D_DIS`=0/1/2/3 时预取 2/4/8/16 行；跨 4KB 停止；cache 操作期间冻结 | §2.6；§7.5.2（PDF p95 / printed 68）；`MHINT.D_DIS`（PDF p402 / printed 375） |
| A-LSU-7 | 8 个 MSHR 全占用时 `idu_lsu0/1_rdy_o` 拉低；同行多缺失合并为 1 个 MSHR；回填后全部唤醒 | §2.8；A-34 |
| A-LSU-8 | 冲刷后 younger LQ/SQ 项被丢弃，`SQ Discard`/`SQ Data Discard` 计数正确，无体系结构可见副作用 | §2.3；事件 0x19/0x1A（PDF p167–p168 / printed 140–141） |
| A-LSU-9 | LR/SC：地址/Size 不匹配、他核写同线、进程切换、D-Cache 关闭时 SC 全部失败；`AMO` 非对齐产生 cause 6 | §2.7；§7.3.3（PDF p91–p92 / printed 64–65） |
| A-LSU-10 | 总线 outstanding 不超 7/12（每核 NC）与 42/32（全局 cacheable）；`SLVERR/DECERR` 产生 access fault 且 `mtval`=VA | §2.10；§11.1.2（PDF p127–p128 / printed 100–101）；表 5.2（PDF p73 / printed 46） |
| A-LSU-11 | `req_size`/`req_attr`/`req_wstrb` 编码闭合：读/RMW/LR/SC 永不出现 `size=101`；`size=101` 只在写合并注入；`wstrb` 有效位数 = `2^size`；`attr` 4 bit 与 `req_bypass` 恒满足 §2.9 的关系式（LSU 侧与 L1D 侧断言同时通过） | §2.9；§1.3 W-4/W-5/W-6 |
| A-LSU-12 | 两拍矢量 uop 拼装正确：`{beat1,beat0}` 的 `src1/2/3` 与 `v0`（`vm=1` 时第 1 拍 `imm` 忽略）拼出 128 bit 后单发射一笔 16B 请求，`rdy` 在末拍被接收前不拉高，冲刷可中途丢弃；写回 `lsu_idu_wb_data[127:0]` 与内存字节序一致（vsew=8/16/32/64、含 `vl` 尾元素），标量 `[127:64]` 恒 0，向量 store 不误用 256 bit 通路 | §2.3、§2.7；Main D-19；`mas_frontend.md` §7.4 |

### 7.2 MMU / PMP

| 编号 | 验收判据 | 依据 |
|---|---|---|
| A-MMU-1 | D-uTLB/I-uTLB 命中当拍出 PA；uTLB 缺失、jTLB 命中 ≤3 拍；`itlb_req_rdy` 能背压 IFU；`itlb_resp_cause/pbmt/perm` 与 PTE 一致；复位后全部无效且无需软件初始化 | §3.1、§3.2；`R3S1 §6.2.2`（PDF p79 / printed 52） |
| A-MMU-2 | Sv39 三级、Sv48 四级遍历；4K/2M/1G 叶子均可在 jTLB 中命中（含 `VA[33:30]` 索引不改写大页命中） | §3.1、§3.3；`R3S1 §6.2.3`（PDF p79/p82 / printed 52/55） |
| A-MMU-3 | 大页 PPN 未对齐 → page fault；非叶子走到底 → page fault；保留 XWR `W=1,R=0` → page fault | §3.4；表 6.5（PDF p82 / printed 55）；§6.2.3 第 6/7 步 |
| A-MMU-4 | 页错误优先级按 §3.4 的 8 级顺序判定，`mtval`=VA，cause 12/13/15 正确 | §3.4；表 5.1/5.2（PDF p72–p73 / printed 45–46） |
| A-MMU-5 | PTW 每级 PTE 读都做 PMP 检查；不可读 → access fault（对应 cause 1/5/7） | §3.3；§6.2.3 第 1/4 步（PDF p82 / printed 55）；§6.5（PDF p87 / printed 60） |
| A-MMU-6 | `A=0`/store 且 `D=0` 时硬件置位并回填；写冲突重试 ≤2 次后按 page fault | §3.5 |
| A-MMU-7 | Svnapot 64KiB 命中覆盖 64KiB；其他 `N=1` 组合 page fault；无独立使能位 | §3.6；表 6.3（PDF p80–p81 / printed 53–54） |
| A-MMU-8 | Svpbmt：`PBMTE=1` 时 0/1/2 生效、3 → page fault；`PBMTE=0` 时 `PBMT` 为保留字段，非零（叶子/非叶）→ page fault，厂商 A 遗留 MT 编码（`bit60` 同现）豁免（X-01） | §3.6；表 6.4（PDF p81 / printed 54）；Priv spec Svpbmt |
| A-MMU-9 | `sfence.vma` 四种 `rs1/rs2` 组合的失效范围正确（含 G 位与大页/NAPOT 掩码匹配）；完成判定等 `ifu_itlb_idle` 与 SQ 排空；`TLB_BROAD_DIS` 控制广播；单核该位不存在 | §3.7；§19.4.1.6（PDF p403 / printed 376） |
| A-MMU-10 | `sinval.vma`+`sfence.w.inval`/`sfence.inval.ir` 序列与 `sfence.vma` 结果等价 | §3.6、§3.7；A-36 |
| A-MMU-11 | jTLB tag/data 注入 1 bit Parity 错 → 上报（RAMID 4/5）、无效该行、本次按 miss 重填 | §3.1；`R3S1 §6.3`（PDF p83 / printed 56）；`sram_list.md` §3.1 |
| A-MMU-12 | UXL=32 且 `VA[63:32]≠0` → page fault；`mstatus.TVM=1` 时 S 模式访问 `satp`/`sfence` → 非法指令 | §3.4、§3.6；§6.2.1（PDF p79 / printed 52）；§19.1.2.1（PDF p367–p368） |
| A-MMU-13 | CSR 配置面闭合：§3.0 逐字段注入后行为按表变化——`satp.Mode` 0/8/9 与保留值（WARL 读回）；`PBMTE=0/1` 时 `PBMT` 忽略/生效；`mseccfg` 三位的锁定；`SUM`/`MXR` 对 load 与取指的作用差异；`csr_mmu_priv_eff` 与 `mprv/priv` 的一致性断言（MPRV 双施加或漏施加时触发）；`priv==S && tvm==1` 时失效请求被拒且不挂起（回 `done`）；`dev` 上 `itlb_req_asid/priv` 缺失时断言触发 | §3.0、§3.4、§3.7 |
| A-MMU-14 | `sfence.vma` 顺序点：失效期间 I 侧被背压（`itlb_req_rdy=0`）、D 侧无新请求；`done` 前不得观察到新翻译、`done` 后第一个请求必须重新查页表；`satp` 写本身不失效 TLB（旧项仍命中，直到 `sfence.vma`） | §3.0、§3.7 |

### 7.3 PMP / ePMP

| 编号 | 验收判据 | 依据 |
|---|---|---|
| A-PMP-1 | OFF/TOR/NAPOT 命中区间正确（TOR 0 号项下界为 0）；编号最小者优先；无匹配时 M 允许、S/U 拒绝 | §3.8；§6.4.2.1（PDF p85 / printed 58） |
| A-PMP-2 | `L=1` 后 M/S/U 全部按 R/W/X 判定；TOR 下前一项 `pmpaddr` 同锁；`RLB` 语义与一次性锁定正确（**写被忽略**的 WARL 行为：`tb_openpif_csr_pmp.sv` 的 L1–L6 + `m3_mmu_cov` 段 M4） | §3.8；表 6.7（PDF p85 / printed 58）；§19.1.4.2（PDF p375 / printed 348） |
| A-PMP-3 | `MML=1` 的 16 种 `L/R/W/X` 组合逐行与表 19.1 一致（**期望值直接抄表**，不经过任何公式；`tb_openpif_pmp.sv::f_tab19` + 行 1011/1101 显式断言 + `m3_mmu_cov` 段 M3 真机路径） | §3.8；表 19.1（PDF p375–p376 / printed 348–349） |
| A-PMP-4 | `MMWP=1` 后 M 态也受 PMP 约束、表外访问拒绝；`EPMP_EN=0` 时 `mseccfg` 与表 19.1 不存在 | §3.8；`R3S1 表 1.1`（PDF p32 / printed 5） |
| A-PMP-5 | NAPOT 4KB–256TB 各档边界正确；`A=10`（NA4）写入读回 `00`（OFF）；`pmpaddr[8:0]` 被忽略 | §3.8；表 6.8（PDF p85–p86 / printed 58–59） |
| A-PMP-6 | PMP 与 PTE 取最小权限：PTE 允许但 PMP 拒绝 → access fault；两者都允许才放行 | §3.4、§3.8；§6.5 场景 2（PDF p87 / printed 60） |

### 7.4 L1 I/D Cache

| 编号 | 验收判据 | 依据 |
|---|---|---|
| A-C-1 | 32KB/64KB 两种配置下 2 路 × 256/512 set 的 tag 命中与 FIFO 替换顺序可观测 | §4.1、§5.1；`sram_list.md` §2.2 |
| A-C-2 | I-Cache VIPT：同 set 不同 `PA[13:12]` 的地址不产生误命中；D-Cache PIPT 无虚拟别名 | §4.1；【设计选择】M-C-01 |
| A-C-3 | `IWPE=1` 时未预测路 `CEN*` 无效；预测失败只多 1 拍且不改变结果 | §4.2；`R3S1 §7.2.2`（PDF p88–p89 / printed 61–62） |
| A-C-4 | `IPLD=1` 时缺失后预取下一条同页行；跨页/外设地址不预取；`IPLD=0` 无预取 | §4.3；§7.5.1（PDF p95 / printed 68） |
| A-C-5 | D-Cache 256 bit 写 + 32 bit 掩码写入任意字节组合后回读正确；`WA=0` 时不分配 | §5.2；§7.3.1（PDF p91 / printed 64） |
| A-C-6 | 8 个 MSHR 支持 miss-under-miss；同行缺失合并；脏行淘汰经 WBUF 按序写回 | §5.3；A-34 |
| A-C-7 | MESI：两核读写同一 shareable 行时 M/E/S/I 迁移与 snoop 供数正确；non-shareable 页无硬件一致性动作 | §5.4；§7.3.2（PDF p91 / printed 64） |
| A-C-8 | LR/SC 局部监测器：他核写同线清 IDLE；D-Cache 关闭时 SC 必失败 | §5.4；§7.3.3（PDF p92 / printed 65） |
| A-C-9 | 逐 `RAMID` 注入：I-Cache 1 bit（0/1）→ 重取；D-Cache 1 bit（2/3）→ 纠正；2 bit → 中断 16 且 `ERR_WAY/ERR_INDEX` 可读 | §4.4、§5.5；表 7.6/7.7（PDF p98–p99 / printed 71–72） |
| A-C-10 | 18 条 Cache 操作指令逐条验证作用域（带 `L1` 后缀不动 L2）；I 侧由前端退休点发起、L1I 只回 `l1i_cacheop_done` 且 done 前不放行取指；U 态/`UCME=0`/`CUSTISAEE=0` 时非法 | §6；表 7.5（PDF p97 / printed 70）；表 3.9（PDF p54 / printed 27） |
| A-C-11 | 复位后 L1 默认关闭、L2 自动开启；L1 关闭期间 L2 缺失仍回填；`DE=0` 时访问旁路总线 | §5.1；§7.6（PDF p96 / printed 69） |
| A-C-12 | 通路口径：`l1d_l2_*` 每 bank 128 bit、4 拍填满 64B 行且双 bank 并行时聚合 256 bit/拍；`l1d_bus_*` 恒 128 bit、`AxLEN=3`（4 拍）、`AxSIZE=4`、`wstrb` 16 bit；`l1i_l2_refill_*` 4 拍/行 | §2.10、§4.5；§11.1.1（PDF p127 / printed 100）、§11.1.3（PDF p128 / printed 101） |

## 8 追溯表（spec → MAS）

| spec 条目 | MAS 章节 |
|---|---|
| `cache_mmu.md` §1.1（L1 结构参数） | §4.1、§5.1 |
| `cache_mmu.md` §1.2（路预测/循环缓存/BPU） | §4.2（BPU 属 IFU，不在本件） |
| `cache_mmu.md` §1.3（MESI/LR-SC/非阻塞） | §5.4、§2.7、§2.8 |
| `cache_mmu.md` §2.1–§2.3（L2） | §1.1、§2.10（L2 本体不在本件） |
| `cache_mmu.md` §3.1–§3.2（TLB、Svnapot/Svpbmt/Svinval） | §3.1、§3.6 |
| `cache_mmu.md` §3.3（校验能力） | §4.4、§5.5、§3.1 |
| `cache_mmu.md` §4.1（18 条 Cache 操作） | §6 |
| `memory_model.md` §3.3–§3.5（PTE/流程/权限） | §3.3、§3.4 |
| `memory_model.md` §3.6（`satp`） | §3.6 |
| `memory_model.md` §3.7（MMU 奇偶） | §3.1 |
| `memory_model.md` §4.1–§4.6（PMP/ePMP/访问顺序） | §3.8、§3.4 |
| `sram_list.md` SRAM-01…05/12…15、§3.1 `RAMID` | §1.2、§4.4、§5.5、§3.1 |
| `sram_list.md` §1.1（宏接口/无复位） | §1.1、§4.1、§5.1 |
| `exceptions.md` 表 5.1/5.2 | §2.3、§2.4、§3.4 |
| `csr.md` §3.1–§3.3（`satp`/`mstatus` 访存位/PMP/`mseccfg`） | §3.0、§3.8 |
| `mas_backend.md` §5.7（L2 端口 128 bit × 2 bank） | §2.10 |
| `mas_backend.md` §8.8（CSR→MMU/PMP/LSU 输出面）、§6.6（L1D↔CIU snoop） | §3.0、§3.2、§5.4 |
| `mas_frontend.md` §7.1（`itlb_req_asid/priv`、`l1i_resp_rdy`） | §3.2、§4.5 |
| `architecture.md` §2–§4 | §1 |

## 9 UNKNOWN 与本地假设

手册未定义、需在 `spec/design/assumptions.md` 续编（编号待主代理统一分配；本文件只给本地编号）。

| 本地编号 | 内容 | 依据 / 取值 | 影响 | 验证 |
|---|---|---|---|---|
| M-L-01 | LQ/SQ 深度 32、写合并逻辑每拍 2 组 | 手册只给「全乱序、双发射」 | LSU 面积、停顿点 | 参数扫描 + 满队列定向用例 |
| M-L-02 | MSHR 满时 load 停顿、store 继续入 SQ | A-34 的上限约束下的取舍 | 吞吐 | A-LSU-7 |
| M-L-03 | 跨页非对齐访问两段都错时报低地址段错误 | 手册未定义（`R3S1 §6.2.3`，PDF p82） | 异常返回值 | A-LSU-4 |
| M-L-04 | 部分重叠 store-to-load 不转发、重放；load 命中 4 拍；写回单通道按端口序分拍 | 手册未给转发规则 | 性能 | A-LSU-2、定向用例 |
| M-L-05 | 预取缓冲 2 项/通道；两次同 stride 触发；load 优先占 MSHR | `R3S1 §7.5.2`（PDF p95）只给通道数与 stride 上限 | 预取效率 | A-LSU-6 |
| M-M-01 | jTLB 表项数取 64（4 路 × 16 set） | `sram_list.md` U-04 建议 64 | TLB 容量 | A-MMU-1/2 |
| M-M-02 | jTLB set 索引 = `VA[33:30]` | 三种页尺寸下页内不变（推导） | 大页命中 | A-MMU-2 |
| M-M-03 | jTLB 每 set FIFO、uTLB 全相联 FIFO | 手册未给 TLB 替换策略 | 命中率 | 定向用例 |
| M-M-04 | A/D 由硬件置位；冲突重试上限 2 次 | `memory_model.md` M-U17 建议假设 | 页表写入 | A-MMU-6 |
| M-M-05 | D-uTLB 每拍 3 路、I-uTLB 每拍 1 路并发查询 | 双发射 + 取指/PTW 需求 | 时序 | A-MMU-1 |
| M-M-06 | PBMT=3 → page fault；PTW 单 walker，I 侧优先 | 表 6.4 只写「保留」 | 异常路径 | A-MMU-8 |
| M-M-07 | PTE 权限错误先于最终 PMP access fault | `R3S1 §6.5` 的检查顺序 | 异常 cause | A-MMU-4、A-PMP-6 |
| M-M-08 | `satp` 保留 Mode 写入不生效（WARL） | 表 6.6 只列 0/8/9 | 配置健壮性 | 定向用例 |
| M-M-09 | `pmpcfg.A=10`（NA4）写入归一到 OFF | `R3S1 §6.4.1` 称不支持 NA4 | PMP 行为 | A-PMP-5 |
| M-M-10 | `pmpcfg[6:5]` 硬连 0；表项数不足时越界 CSR 走**非法指令**（A-217） | `memory_model.md` M-U9/M-U10 + A-217 | CSR 读回/异常 | A-PMP-4 |
| M-M-11 | Sv48 大页判据「少于级数」（4 级 → 4） | `memory_model.md` M-U7 建议 | 大页识别 | A-MMU-2 |
| M-M-12 | PTW 算出 `SO=1` 的 PTE 地址 → access fault | `R3S1 §6.1.1`「SO 区域不能存放页表」（PDF p76） | 安全 | 定向用例 |
| M-M-13 | 不实现「软件回填」路径 | `R3S1 §2.2.6` 只提及扩展（PDF p39）；`memory_model.md` M-U15 | MMU 功能面 | 范围评审 |
| M-M-14 | PTW 隐式 PTE 访问的 PMP/PMA 检查按 **S 特权**判定（与发起请求的 U/S/M 无关） | 手册只写「检查地址是否具有 PMP 读权限」（§6.2.3 第 1 步，PDF p82 / printed 55），未给所用特权级 | PTE 可读性 | A-MMU-5、定向用例（U 态缺页时的 PTE 读） |
| M-M-15 | `csr_mmu_satp` 复位值取 0（`Mode=Bare`）；`mseccfg`/`pbmte`/`pmpcfg`/`pmpaddr` 复位值取 0 | `menvcfg`/`mseccfg` 图 19.7/19.8 的 Reset 列为全 0（PDF p374–p375）；`satp` 复位值手册未给 | 复位后地址翻译关闭、无 PMP 保护 | A-MMU-13 |
| M-M-16 | **非叶 PTE 上的 `A/D/U/N/PBMT` 一律忽略**：走查只判 `V=0`、保留 XWR `W=1,R=0`、以及「走到 `VPN[min]` 仍非叶」 | 特权规范 §4.3.2 对非叶表项的这几位只要求**软件** MUST 清零，未要求硬件报错；`models/iss/internal/cpu/mmu.go::walk` 同口径 | 中间级走查不误报 page fault | D-MMU-NLAD；`verification/testcases/directed/m3_smode_fetch`（official `smoke_bus` 的 `mcause=12`） |
| M-C-01 | I-Cache tag 含 `PA[13:12]`（28 bit），容忍同一 PA 双份 | VIPT 索引与 PA 索引不一致（推导） | 容量、无错命中 | A-C-2 |
| M-C-02 | I-Cache 预取缓冲 2 项；MSHR 4 项 | 手册未给深度 | 面积 | A-C-4 |
| M-C-03 | 路预测失败只多 1 拍、命中后修正 | `R3S1 §7.2.2` 未给修正规则 | 性能 | A-C-3 |
| M-C-04 | 回填 critical-word-first，内部通路 128 bit/拍 ×4（bus 侧同拍数，LEN=4） | `R3S1 §2.3.3`（PDF p39）；§11.1.3（PDF p128） | 延迟 | A-C-6 |
| M-C-05 | L1D 端口仲裁 LSU > PTW > cacheop；同 set 冲突等 MSHR | 手册未给仲裁 | 时序 | A-C-6、A-C-10 |
| M-C-06 | ECC 2 bit 错返回原始数据并置中断（不自造数据） | `R3S1 §7.7.2`（PDF p99） | 数据正确性 | A-C-9 |
| M-L-06 | `req_size=101`（32B）定义为**写专用**编码；读/RMW/LR/SC 上限 16B | `R3S1 §7.3.1`（PDF p91）读 ≤128 bit、写 ≤256 bit，两条上限不同（BM-4 的位宽闭合） | L1D 读口宽度、断言 | A-LSU-11 |
| M-L-07 | ~~跨文件待对齐：`l2_req_type` 位宽、监听通道位宽~~ → **已关闭**：两侧均取 3 bit/bank（本文 `l1d_l2_req_type` / 对端 `l2_ciu_req_type`）；监听按 BLK-02 冻结为 `l1d_ciu_snoop_*`（2 bit 类型 + 256 bit 供数）。仅余命名视角差（L1D 侧 `l1d_l2_*` / L2 侧 `l2_ciu_*`，一一对应） | 与 `mas_backend.md` §5.7/§6.6 对表完成 | — | A-C-12 |

**已知 UNKNOWN（沿用 spec，不重复登记）**：`sram_list.md` U-01…U-13、`cache_mmu.md` U-01…U-05、`memory_model.md` M-U1…M-U17。其中与本次 MAS 直接相关的是：L1D tag/data 宏尺寸（U-01）、jTLB 项数（U-04）、uTLB 介质（U-05）、`MHINT` 位号（U-05）、写合并缓冲（U-01）——本文件已分别给出 W0 取值（§1.2、§2.5、§3.1）。

## 10 需求表（REQ）

编号 = `REQ-` + 族前缀 `MEM` + block 短名 + 两位序号（block 取 §1.1 的模块短名 `LSU`/`MMU`/`L1I`/`L1D`）。
**一条 REQ = 一条可独立验证的能力断言**，不是「一个信号/一个字段一条」；`block` 列是承担该
能力的模块，`验收点` 列指向 §11 的 AC 表（每条 REQ 至少一条 AC）。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-MEM-LSU-01 | 发射与吞吐：标量访存每拍最多接收 2 条（`idu_lsu0/1`），稳态数据吞吐 1 条/拍；矢量访存复用同一对端口但**单发射**、128 bit/拍；全部访存全乱序执行；load 命中固定 4 拍返回（L1→L4），写回经 `lsu_idu_wb_*` **单通道**，两端口同拍完成时按端口 0→1 分两拍送出 | LSU | AC-MEM-01 |
| REQ-MEM-LSU-02 | 非对齐与跨页：`mxstatus.MM=1` 时按自然对齐贪心拆分（1/2/4/8 B，分片数 ≤4、不跨 64 B 行）并由 LSU 拼接/拆写，`MM=0` 时产生 cause 4（load）/6（store/AMO）且 `mtval`=VA；跨 4 KB 页时两段各自翻译、**两页检查均在任何数据访问之前完成**（异常时零 L1D 请求），两段都错时按低地址段报错；`AMO`/`LR`/`SC` 一律不拆分、非对齐直接 cause 6 | LSU | AC-MEM-02 |
| REQ-MEM-LSU-03 | 原子与保留：9 类 AMO（`SWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU.{W,D}`）在 LSU 内完成 read-modify-write；LR 置 L1D 局部监测器（状态 + 地址 + size），SC 仅当状态为 EXCLUSIVE、地址/size 全匹配、D-Cache 使能、无他核写同线、无进程切换时才成功；NC 页的 SC 需局部与全局监测器**都**通过；`MSMPR.SMPEN=1` 时 AMO 须先取得全局令牌（`LS_AMO_ACQ`）才进入本地 RMW，异常路径同拍发 abort | LSU | AC-MEM-03 |
| REQ-MEM-LSU-04 | 写合并与写缓冲：同一 32 B 块内多个 store 合并为一笔 ≤256 bit 写、字节掩码逐位精确（`wstrb` 32 bit），`req_size=101` 只出现在这条通路；`SO=1` 不合并、`SO=0 且 C=0` 允许合并；转发边界为 `fence`/`SYNC`/cache 操作/`sfence.vma`/异常/中断/SQ 空/块地址变化；`WBUF_DEPTH=8`；`MHINT.AMR=1` 时连续多行 store 后关闭该页写分配并在 cache 操作期间冻结 | LSU | AC-MEM-04 |
| REQ-MEM-LSU-05 | 预取：8 个 stride 通道，连续两次同 stride 命中某通道即建立/推进；stride 绝对值 ≤32 行、支持负 stride（反向）；每次预取条数由 `MHINT.D_DIS` 选 2/4/8/16 行、`MHINT.DPLD` 总开关；跨 4 KB 即停止、`SO=1` 直接放弃、不产生异常；D-Cache 无效/清除期间冻结；与 load 缺失争 MSHR 时 load 优先、MSHR 满时预取请求直接丢弃不重试 | LSU | AC-MEM-05 |
| REQ-MEM-LSU-06 | 缺失与错误：8 个 MSHR，同 64 B 行的多个缺失合并为 1 项，回填后唤醒全部挂起项；MSHR 全占用时 `idu_lsu0/1_rdy_o` 拉低（load 停顿）而 store 仍可入 SQ；`SLVERR/DECERR` 产生 access fault（cause 5/7，`mtval`=**虚拟地址**）；总线 outstanding 用信用计数保证不超 NC 读 7 / NC 写 12（Device ≤8）/ 全局 cacheable 读 42 / 写 32，每核读写并发 8/8 | LSU | AC-MEM-06 |
| REQ-MEM-LSU-07 | 冲刷与顺序点：`idu_lsu_flush_vld/tag` 到达时丢弃 `uop_tag` 之后的 LQ/SQ 项且不产生体系结构可见副作用，`SQ Discard`(0x19)/`SQ Data Discard`(0x1A)/`Spec Fail`(0xA) 计数正确；`fence`/`fence.i`/`sfence.vma`/`sync.is` 的完成判据 = SQ 排空 + 在飞请求全部完成（`sfence` 另需 `ifu_itlb_idle`）；`SYNC.IS/.I` 额外请求清流水线重取 | LSU | AC-MEM-07 |
| REQ-MEM-LSU-08 | 请求编码闭合：`size/op/attr/bypass` 四者关系恒成立——读/RMW/LR/SC 只允许 `req_size` `000`–`100`（永不 `101`，因 `resp_rdata` 仅 128 bit），`110/111` 视为协议违规由断言捕获；`wstrb` 有效位数 = `2^size`、其余位为 0；`req_bypass ≡ ~attr[2] \| (attr[1:0]!=0)`（LSU 侧与 L1D 侧各一条断言）；成对访存（`th.ldd/lwd/lwud/sdd/swd`）拆成两笔相距 `size` 的访问（64 位对 `size=011`、字对 `010`），只判起始地址对齐、不承诺两笔原子 | LSU | AC-MEM-08 |
| REQ-MEM-LSU-09 | 向量访存：一条矢量访存 uop 占 `idu_lsu0/1` 连续 2 拍（`{beat1,beat0}` 拼 128 bit，`vm=1` 时第 1 拍 `imm` 忽略），拼装后**单发射**一笔 16 B 请求（`size=100`），第 2 拍被接收前 `rdy` 不得拉高、冲刷可中途丢弃；元素按 `vsew` 自然排列不重排，末元素按 `vl` 用 `wstrb` 精确到字节；`lsu_idu_wb_data[127:0]` 与内存字节序一致，标量 load 只用 `[63:0]`（高位驱 0），向量 store 不使用 256 bit 通路 | LSU | AC-MEM-09 |
| REQ-MEM-MMU-01 | TLB 组织：I/D 各 16 项**全相联** uTLB，命中**当拍**出 PA（D 侧与 AG 同拍、I 侧与取指同拍）；jTLB 4 路组相联、64 项，uTLB 缺失后最快 3 拍返回；jTLB set 索引 = `VA[33:30]`，对 4K/2M/1G 三种页均页内不变（大页表项能被页内任意 VA 命中），tag 用页尺寸掩码后的 VPN 比较；替换 jTLB 每 set FIFO、uTLB 全相联 FIFO；复位后 uTLB/jTLB 有效位由硬件 invalidate 清 0 且**无需软件初始化**；表项 1 bit Parity 错时上报该 RAMID、无效该行、本次按 miss 重填。**as-built：I 32 / D 48 全相联、jTLB 1024 项 8 路（容量/相联度不同，语义与命中拍不变）** `@spec-ref rtl/common/openpif_params_pkg.sv:189-191` | MMU | AC-MEM-10 |
| REQ-MEM-MMU-02 | 页表遍历与页尺寸：`satp.Mode=8` 时 Sv39 三级、`SV48_EN=1` 且 `Mode=9` 时 Sv48 四级，同配置下仍支持 `Mode=8`；`Mode=0`（Bare）不做翻译与保护；4 K/2 M/1 G 叶子均可在 jTLB 中命中；Svnapot 只支持 64 KiB（`N=1` 且 `pte.ppn[0]` 形如 `xxxx1000`），其他 `N=1` 组合 page fault；`satp.Mode` 保留值（1–7、10–15）写入不生效、读回原值（WARL） | MMU | AC-MEM-11 |
| REQ-MEM-MMU-03 | 权限与异常优先级：判定顺序为「UXL=32 且 `VA[63:32]≠0` → PTW 各级 PTE 读的 PMP/PMA → `V=0`/非叶走到底 → 保留 XWR（`W=1,R=0`）/NAPOT 非法/PBMT=3/大页 PPN 未对齐 → U 位与 `SUM` → 访问类型权限（取指 X、load R（`MXR=1` 时 X 可替 R）、store/AMO W）→ A/D 硬件置位 → `min(PMP,PTE)`」，每步命中即终止；PTE 类错误（page fault）**先于**最终 PMP access fault；`mtval` 恒填访问 VA；cause 取值闭合于 1/5/7/12/13/15 | MMU | AC-MEM-12 |
| REQ-MEM-MMU-04 | A/D 硬件更新：`A=0`（任何访问）或 store/AMO 且 `D=0` 时由 PTW 端口对 PTE 地址发 8 B 写置位（其余位保持）、写后回读确认，**不产生 A/D page fault**；他核已置位则接受并继续，PTE 被改成不兼容值则重走 walk、重试上限 2 次、超限按 page fault；写返回 Error 或 PMP 写拒绝 → access fault（cause 5/7）；回填的 jTLB 项带 `A=1`，`D` 在后续 store 命中时按需补写 | MMU | AC-MEM-13 |
| REQ-MEM-MMU-05 | 页级内存类型：`menvcfg.PBMTE=1` 时 PTE 的 `PBMT` 生效（0=PMA、1=NC、2=IO、3=保留→page fault），`PBMTE=0` 时 `PBMT` 是保留字段、非零（叶子/非叶）→ page fault（cause 12/13/15；厂商 A 遗留 MT 编码豁免）；页级 `PBMT` 与 SYSMAP 的优先级为「未覆盖的属性沿用物理地址 PMA，强制覆盖项以 PBMT 为准」；`dtlb_resp_pbmt`/`itlb_resp_pbmt` 与判定结果一致 | MMU | AC-MEM-14 |
| REQ-MEM-MMU-06 | 失效与顺序点：`sfence.vma` 的四种 `rs1/rs2` 组合（x0/x0、≠x0/x0、x0/≠x0、≠x0/≠x0）失效范围正确，VA 匹配按页尺寸掩码（含 64 KiB NAPOT 与大页覆盖范围）与 `G` 位处理；整体失效 = jTLB 每拍 1 个 set（16 拍）+ uTLB 有效向量 1 拍清，`done` 为**严格 1 拍脉冲**（保持 `vld` 也不重复失效/重复应答）；顺序点 = `done` 置位拍：之前不得观察到失效后状态、之后第一个请求必须重新查页表，期间 I 侧 `itlb_req_rdy=0`、D 侧不采样；`satp` 写本身**不**失效 TLB；`sinval.vma`+`sfence.w.inval`/`sfence.inval.ir` 与 `sfence.vma` 等价；`TLB_BROAD_DIS=0` 时经 CIU 广播，单核不广播 | MMU | AC-MEM-15 |
| REQ-MEM-MMU-07 | PMP/ePMP：16 项表项（4 个组合检查端口：取指/load/store/PTW）；OFF/TOR/NAPOT 命中区间正确（TOR 0 号项下界为 0）、NA4 不支持（写入归一为 OFF、读回 `00`）、`pmpaddr[8:0]` 忽略、最小粒度 4 KB；编号最小者优先，无匹配时 M 允许（`MMWP=0`）/S/U 拒绝；`L=1` 后 M/S/U 全部按 R/W/X 判定且 TOR 下前一项 `pmpaddr` 同锁；`MML=1` 后按表 19.1 的 16 种 `L/R/W/X` 组合逐行解释；`MMWP=1` 后 M 态也受约束、表外访问拒绝；锁定以 WARL 落地（写被**忽略**、不报异常，`MML`/`MMWP` 粘滞至硬复位、`RLB=0` 且有 `L=1` 时整个 `mseccfg` 冻结、`RLB=1` 可满足条件重配）；最终权限 = `min(PMP, PTE)` | MMU | AC-MEM-16 |
| REQ-MEM-MMU-08 | PTW 与转换接口：单 walker，多缺页按 I 侧优先 → D 侧 FIFO 排队；每级 PTE 读都做 PMP/PMA 检查（无读权限 → access fault 1/5/7），`SO=1` 区域不能存放页表（PTE 地址属性 `SO=1` → access fault）；D 侧 3 路并发查询（2 标量 + 1 矢量/PTW）、**无独立 `rdy`**（`vld` 拍采样并当拍出 uTLB 结果，缺失在 MMU 内部 hold 直到 `resp_vld`）；I 侧有 `itlb_req_rdy` 可背压 IFU，`cause` 只取 1/12 且 `perm/pbmt` 与 PTE 一致；`dtlb_req_priv/ASID` 与 `itlb_req_priv/ASID` 是 CSR 状态的只读直连（不打拍保存副本） | MMU | AC-MEM-17 |
| REQ-MEM-L1I-01 | 组织与索引：32 KB（可配 64 KB）/ 2 路 / 64 B 行、set 数 256（64 KB → 512）；**VIPT**：索引取 `VA[13:6]`（64 KB 时 `VA[14:6]`）、tag 比较用 `PA[PA_W-1:12]` 且**含 `PA[13:12]`**，同 set 不同 `PA[13:12]` 的地址不得误命中；每 set FIFO 替换（2 项、1 bit 指针）；复位由硬件 invalidate 清有效位（SRAM 无复位端）；`MHCR.IE=0` 时（复位默认）不分配、取指直取总线 | L1I | AC-MEM-18 |
| REQ-MEM-L1I-02 | 路预测：每 set 1 bit 预测信息（顺序访问沿用上次命中路、跳转访问随目标带预测信息），`MHINT.IWPE=1` 时未预测路 `CEN*` 无效、只读预测路；预测失败下一拍访问另一路、命中后修正预测位，**只多 1 拍且不产生体系结构可见影响**；`IWPE=0` 时双路读、预测位不参与 | L1I | AC-MEM-19 |
| REQ-MEM-L1I-03 | 缺失、回填与预取：4 项 MSHR（`IFU_MSHR`），向 L2 请求整行；`l1i_l2_refill_*` 128 bit/拍、**4 拍完成 64 B 行**、关键字优先、`refill_last` 收尾；总线 Error 或 parity 错 → 无效该行并重取，最多 2 次，超限报取指 access fault（cause 1）；`MHINT.IPLD=1` 时缺失后预取下一条**同页**连续行到 2 项预取缓冲（FIFO），跨页或读敏感外设地址不预取；`l1i_resp_*` 为 hold-until-accept（`rdy=0` 时保持 `vld/data/hit/way/parity_err` 不变） | L1I | AC-MEM-20 |
| REQ-MEM-L1I-04 | 校验：`MHINT` bit 19 统一使能 I/D 两侧；tag 28 bit/路 1 bit、data 32 bit/1 bit Parity；检测到 1 bit 错 → 无效该行、重新回填，记 `MCER/SCER` 的路/索引（`RAMID` tag=0、data=1），**不报中断**；2 bit 及以上无法检测；`MCER` 只能由 M 态写 0 清除 | L1I | AC-MEM-21 |
| REQ-MEM-L1I-05 | Cache 操作与广播：前端在**退休点**发起的 5 类操作（`IALL`/`IALLS`/`IPA`/`IVA`/`fence.i` 单行）在 L1I 内执行且 L1I 不做译码与权限判定，完成后回 `l1i_cacheop_done`，**done 前不放行取指**；粒度：`IALL/IALLS` 逐 set 清（16 拍）、`IPA/IVA` 逐 set 比较（≤256 拍）、`fence.i` 只失效当前行；DVM 广播失效由 CIU 经 `l1i_dvm_inval_*` 驱动、不经前端；M1 直通模式（`ICACHE_EN=0`）下 `l1i_cacheop_*` 恒 0、`l1i_cacheop_done` 恒 1 | L1I | AC-MEM-22 |
| REQ-MEM-L1D-01 | 组织与写策略：32 KB（可配 64 KB）/ 2 路 / 64 B 行、set 数 256（64 KB → 512）；**PIPT**：索引 `PA[13:6]`、tag `PA[PA_W-1:12]` + V，无虚拟别名；读 ≤128 bit（B/H/W/D/Q）、写 ≤256 bit 任意字节组合；写回固定（`MHCR.WB` 恒 1）+ 写分配/写不分配由 `MHCR.WA` 选；每 set FIFO 替换、两路并行读无路预测；`MHCR.DE=0`（复位默认）时全部访问旁路到总线且不做分配 | L1D | AC-MEM-23 |
| REQ-MEM-L1D-02 | 部分写与 ECC 一致：不足 32 B 的写必须按「读旧行 → 按掩码合并 → 整行写回（16 组 ECC 一并重算）」落盘，阵列上**不出现部分写掩码**（宏无 byte-write-enable 时部分写无效且无法重算 ECC）；整行写（安装）不走 RMW、仍 1 拍；只允许 1 笔 RMW 在飞、RMW 整行写在写端口仲裁里最高优先、`RMW_CAP` 拍强制让出写口；RMW 读只在 `!p0_issued \|\| p0_done` 时发起以保证 p0 比较取到本行数据；beh 与 macro 两条路径**逐拍相同**，对外契约（`rdy`/每笔恰一笔响应/`l1d_snoop_block` 仅变长 2 拍）不变 | L1D | AC-MEM-24 |
| REQ-MEM-L1D-03 | 缺失与回填：8 项 MSHR（`MSHR_NUM`）、同 64 B 行缺失合并、支持 miss-under-miss（不同行并行非阻塞）；仅「同 set 的后续访问」需等该 MSHR 完成；回填经 `l1d_l2_*` 每 bank 128 bit/拍、4 拍完成 64 B 行（双 bank 可并行填 2 行、聚合 256 bit/拍）、关键字优先；脏受害者先入 WBUF 再出总线；在飞读与全局 42 个 cacheable 读共享信用计数 | L1D | AC-MEM-25 |
| REQ-MEM-L1D-04 | 写回缓冲：`WBUF_DEPTH=8`，内容为整行快照（`wb_pa`/`wb_bank`/`wb_data[511:0]`），来源为脏受害行提交与 cacheop clean；分配遵循「同址（`PA[39:6]`）快照合并且不在出队中则复用；正在出队的 entry 不覆写而改分配其它空号；同拍 evict 提交与 cacheop clean 不争同一空号；否则取最小空闲号」；每 bank 一台引擎、同一时刻只推进一笔写回（按 entry 号最小者，4 拍 ×128 bit 发完才取下一笔），同 bank 内 WB 优先于回填/旁路；WBUF 满且无法合并时缺失分配等待（`wb_free_ok=0`） | L1D | AC-MEM-26 |
| REQ-MEM-L1D-05 | 一致性钩子与保留：MESI 四态 M/E/S/I；页属性 shareable 且 cacheable 时硬件维护，non-shareable 时**无硬件一致性动作**；监听按 4 种类型（Shared/Unique/Clean/Invalidate）供数并迁移状态，`l1d_ciu_snoop_data` 256 bit ×2 拍供整行；每核 1 个局部 LR/SC 监测器（IDLE/EXCLUSIVE + 地址 + size），他核写同线清 IDLE，D-Cache 关闭时 SC 必失败；`l1d_snoop_block=1` 期间暂缓监听（握手可被无限延迟） | L1D | AC-MEM-27 |
| REQ-MEM-L1D-06 | 端口仲裁与 cacheop：LSU/PTW/cacheop 三个请求者共用 L1D 端口，固定优先级 **LSU > PTW > cacheop**；cacheop 支持 8 个 op 编码（0=全表 clean+inv、1=单 set/way clean+inv、2=按 PA 单行 clean+inv、3=按 PA 单行 clean、4=全表 inv、5=按 PA 单行 inv、6=单 set/way clean、7=单 set/way inv），set/way 寻址为 `_addr[13:6]=set`、`_addr[0]=way`；PTW 端口 `op` 只取 00=读 8 B / 01=写 8 B（A/D 更新）；`resp_*` 对每笔请求恰好一笔响应 | L1D | AC-MEM-28 |
| REQ-MEM-L1D-07 | 数据校验与复位：tag 29 bit+7 bit、data 32 bit+7 bit SEC-DED；1 bit 错自动纠正并返回正确数据，2 bit 错返回原始数据（不自造数据）、置 `MCER` 的 `ECC_FATAL` 并发核内向量 16 中断；`RAMID` tag=2、data=3，`ERR_WAY`/`ERR_INDEX` 可读且 M 态写 0 清除；校验关闭时数据通路位宽与延迟不变（旁路）、错误不报；复位由 256 拍清扫引擎每拍对**全部路**的 tag 阵列整字写 0 建立 invalidate（覆盖 `WAYS×SETS`=512 个逻辑字），清扫期间 `lsu_l1d_req_rdy`/`ptw_l1d_req_rdy`/`l1d_ciu_snoop_req_rdy` 均为 0 且不受理 cacheop，data 阵列不清扫 | L1D | AC-MEM-29 |
| REQ-MEM-L1D-08 | 旁路通路与事件：NC/旁路写的字节掩码必须是 `2^size` 个 1（`000`→1、`001`→3、`010`→F、`011`→FF、`100`→FFFF、`101`→FFFF_FFFF），且 `PA[3:0]≠0` 时数据/掩码按 `pa[3:0]` **左移**落到 16 B 窗口（读通路保持右移）；`MHCR.WA=0` 或 `MHINT.AMR=1` 下的 store miss 必须产生 1 笔 NC 写而不是被丢弃、且不分配行；PMU 事件 0xC/0xD/0xE/0xF（load access/miss、store access/miss）逐笔正确 | L1D | AC-MEM-30 |
| REQ-MEM-LSU-10 | store 提交与有序排空：store 发射后只写 SQ（深度 32）且**不产生写回**；`idu_lsu_store_commit_o`（退休确认）到达后由 SQ drain 指针**按程序序**把已退休 store 送入 L1D；同址最终值 = 程序序最后一条 store 的值，drain 序与程序序一致（同拍多条退休按分配序号发起） | LSU | AC-MEM-31 |
| REQ-MEM-LSU-11 | SQ 满背压：SQ 占用达 32 项时 `idu_lsu0_rdy_o`/`idu_lsu1_rdy_o` 拉低、`idu_lsu_sq_full_i` 置 1 反压重命名级不再分配新访存 uop；已入队 uop 继续推进；SQ 出队释放 1 项的那一拍 `rdy`/`sq_full` 同拍撤销并可立即接收新 store | LSU | AC-MEM-32 |
| REQ-MEM-LSU-12 | store→load 转发与依赖：年轻 load 与更老 store 同地址且字节全包含时，当拍把 SQ 数据转发给该 load（该拍不发 L1D 读请求）；部分重叠（无全包含）时不转发，该 load 停顿至更老 store 落入 L1D 后重放；两种情况下 load 结果均等于程序序语义值，无错误前递 | LSU | AC-MEM-33 |
| REQ-MEM-MMU-09 | TVM 门控的防御性失效：`csr_mmu_priv==S && csr_mmu_tvm==1` 时收到 `mmu_tlb_flush_vld`（`sfence.vma` 或 `sinval.vma`）**不执行**任何失效、当拍回 `done`（严格 1 拍脉冲）、不产生挂起；断言触发（`ASSERT_EN=0` 综合时无逻辑）；旧 TLB 项仍可命中，非法指令例外由 IDU 译码级报出 | MMU | AC-MEM-34 |

## 11 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-MEM-01 | LSU 发射与吞吐 | 连续同类指令流下每拍接收 ≤2 条标量访存、稳态每拍 1 条数据完成；矢量访存只占 1 次发射但每次 16 B；load 从 AG 到写回恰 4 拍；两端口同拍完成时 `lsu_idu_wb_*` 上出现 2 个连续节拍且端口 0 在前 | MAS §2.1、§2.2；`R3S1 §2.2.4`（PDF p38 / printed 11） |
| AC-MEM-02 | 非对齐与跨页 | `MM=1` 的非对齐 load/store 正确拼接/拆写且分片不跨 64 B 行；`MM=0` 时 cause 4/6 且 `mtval`=VA；跨 4 KB 时两段各一次翻译、任一页错时报错且异常前 L1D 请求计数为 0；两段都错时 `mtval` 取低地址段；`AMO`/`LR`/`SC` 非对齐恒 cause 6 且无拆分请求；`LSU Cross 4K` 事件递增 | MAS §2.4；`R3S1 §19.4.1.1`（PDF p393 / printed 366）；表 5.1/5.2（PDF p72–p73 / printed 45–46）；表 15.9（PDF p167 / printed 140） |
| AC-MEM-03 | AMO/LR/SC | 9 类 AMO × W/D 的读-改-写结果正确；SC 在「状态非 EXCLUSIVE / 地址或 size 不匹配 / D-Cache 未使能 / 他核写同线 / 进程切换」五种情形下全部失败；NC 页 SC 需两个监测器都通过；`SMPEN=1` 时 `N` hart × `M` 次 `amoadd` 同一地址的终值为 `N*M*inc` 且旧值多重集恰为 `{0..N*M-1}`；异常路径同拍 `o_amo_abort` | MAS §2.7；`R3S1 §7.3.3`（PDF p91–p92 / printed 64–65）；`mas_cluster.md §4.7` |
| AC-MEM-04 | 写合并与写缓冲 | 同拍 2 条相邻 store 合并为一笔 ≤256 bit 且 `wstrb` 逐位正确；`SO=1` 不合并、`SO=0&&C=0` 可合并；各冲刷点后合并窗清空；WBUF 有效项不超过 8；`AMR=1` 时连续多行 store 后该页不再分配、cache 操作期间不推进 | MAS §2.5；`R3S1 §7.3.1`（PDF p91 / printed 64）；§11.3.3（PDF p143 / printed 116）；§7.5.3（PDF p96 / printed 69） |
| AC-MEM-05 | stride 预取 | 8 通道各自建立/推进/失效正确；`D_DIS`=0/1/2/3 时每次预取 2/4/8/16 行；stride 绝对值 ≤32 行的访问命中、超出不建立；负 stride 反向推进；跨 4 KB 立即停止；D-Cache 无效期间不产生预取请求；MSHR 满时预取被丢弃且 load 不受影响 | MAS §2.6；`R3S1 §7.5.2`（PDF p95 / printed 68）；§19.4.1.6（PDF p402 / printed 375）；§7.5.4（PDF p96 / printed 69） |
| AC-MEM-06 | 缺失与错误上报 | 8 个 MSHR 全占用时 `idu_lsu0/1_rdy_o`=0；同行多缺失只占 1 项并在回填后全部唤醒；`SLVERR/DECERR` → cause 5/7 且 `mtval`=VA；信用计数在任意指令流下不越过 7/12/42/32，每核读 8 / 写 8 并发 | MAS §2.8、§2.10；`R3S1 §11.1.2`（PDF p127–p128 / printed 100–101）；表 5.2（PDF p73 / printed 46） |
| AC-MEM-07 | 冲刷与屏障 | 冲刷后 younger LQ/SQ 项被丢弃、`0x19`/`0x1A`/`0xA` 计数与丢弃笔数一致、无体系结构可见副作用；`fence`/`SYNC`/`fence.i`/`sfence.vma` 的 `lsu_idu_fence_done_i` 只在 SQ 空且在飞全完成后拉高；`SYNC.IS/.I` 后取指重新开始 | MAS §2.3；`R3S1 §6.1.2`（PDF p77 / printed 50）；表 15.9（PDF p167–p168 / printed 140–141） |
| AC-MEM-08 | 编码闭合与成对访存 | 读/RMW/LR/SC 永不出现 `size=101`（两侧断言常开）、`110/111` 不发出；`wstrb` 有效位数 = `2^size`；`req_bypass` 与 `attr` 的关系式在两处同时成立；`th.ldd/sdd` 拆两笔且只判起始地址对齐（未对齐 → cause 4/6）、第一笔失败时第二笔不发 | MAS §2.9；`R3S1 §7.3.1`（PDF p91 / printed 64）；表 3.8；§1.3 W-4/W-5/W-6 |
| AC-MEM-09 | 向量访存拼装 | 两拍 uop（`{beat1,beat0}` 的 `src1/2/3` 与 `v0`）拼出 128 bit 后只发一笔 16 B 请求；第 2 拍被接收前 `rdy`=0；冲刷可中途丢弃且无写回；vsew=8/16/32/64 与 `vl` 尾元素下写回数据与内存字节序一致；标量 `[127:64]` 恒 0；向量 store 不出现 `size=101` | MAS §2.3、§2.7；Main D-19；`mas_frontend.md` §7.4 |
| AC-MEM-10 | TLB 组织与命中 | D-uTLB 命中当拍出 PA、uTLB 缺失 jTLB 命中 ≤3 拍；`itlb_req_rdy` 能背压 IFU；大页表项被页内任意（含不同 `VA[33:30]`）VA 命中；FIFO 顺序可观测；复位后全部无效且无需软件初始化即可翻译；注入 1 bit Parity 错 → 上报对应 RAMID、该行无效、本次按 miss 重填 | MAS §3.1、§3.2；`R3S1 §6.2.2`（PDF p79 / printed 52）；§6.3（PDF p83 / printed 56）；`sram_list.md` §3.1 |
| AC-MEM-11 | 页表遍历与页尺寸 | Sv39 三级、Sv48 四级走查的 PTE 地址序列正确（8 B 对齐 `{ppn, vpn, 0}`）；4 K/2 M/1 G 叶子均命中；`N=1` 的 `xxxx1000` 组合覆盖 64 KiB、其他组合 page fault；`Mode=0` 无翻译；`Mode` 保留值写后读回原值 | MAS §3.1、§3.3、§3.6；`R3S1 §6.2.1`（PDF p79 / printed 52）；表 6.3（PDF p80–p81 / printed 53–54）；表 6.6（PDF p83 / printed 56） |
| AC-MEM-12 | 权限与异常优先级 | 按 8 级顺序逐级构造违例，每级报出的 cause 与 `mtval` 正确（12/13/15 与 1/5/7）；同一访问同时违两条时按高优先级报（PTE 类先于 PMP）；`SUM`/`MXR` 对 load 与取指的作用差异正确；UXL=32 且高 32 位非 0 → page fault；非叶 PTE 的 `A/D/U/N/PBMT` 一律忽略 | MAS §3.4；表 6.5（PDF p82 / printed 55）；`R3S1 §6.5`（PDF p87 / printed 60）；§6.2.1（PDF p79 / printed 52） |
| AC-MEM-13 | A/D 硬件更新 | `A=0` 的 load 触发一次 8 B 写且回读后该行命中；store 且 `D=0` 时 `A` 与 `D` 同时置位；他核已置位不报错；PTE 被改成不兼容值后重走 walk，第 3 次冲突起报 page fault；写失败 → access fault；整个过程不产生 A/D page fault | MAS §3.5；`R3S1 §6.2.3` 第 5 步（PDF p82 / printed 55） |
| AC-MEM-14 | PBMT | `PBMTE=1` 时 `PBMT`=0/1/2 分别表现为 PMA/NC/IO、=3 → page fault；`PBMTE=0` 时 `PBMT` 非 0（叶子/非叶）→ page fault（cause 12/13/15），厂商 A 遗留 MT 编码（`bit60` 同现）不 fault；`dtlb_resp_pbmt`/`itlb_resp_pbmt` 与行为一致 | MAS §3.6；表 6.4（PDF p81 / printed 54）；§19.2.4（PDF p352 / printed 325）；Priv spec Svpbmt |
| AC-MEM-15 | 失效范围与顺序点 | 四种 `rs1/rs2` 组合的失效集合精确（含 `G` 位、大页/NAPOT 掩码匹配）；连续 3 次 `sfence.vma`（含 `vld` 保持到 `done` 之后）各只产生 1 个 1 拍 `done` 脉冲；`done` 前 I 侧 `itlb_req_rdy=0`、D 侧无新采样，`done` 后首个请求必重新查页表；`satp` 写后旧项仍命中；Svinval 三段序列结果与 `sfence.vma` 等价；`BROAD_DIS`/单核时不广播 | MAS §3.0、§3.7；`R3S1 §20.2.3`（PDF p421 / printed 394）、§17.1.39（PDF p199 起）；§19.4.1.6（PDF p403 / printed 376）；A-36 |
| AC-MEM-16 | PMP/ePMP | OFF/TOR/NAPOT 边界（含 TOR 0 号下界、4 KB–256 TB 各 NAPOT 档）正确；编号最小者胜出；`A=10` 写后读回 `00`；`pmpaddr[8:0]` 不影响匹配；`L=1` 后各模式权限与表 6.7 一致、TOR 前项同锁；`MML=1` 的 16 行期望值直接抄表 19.1 并逐行断言；`MMWP=1` 后 M 态表外访问拒绝；锁定写入被忽略（`pmpcfg`/`pmpaddr` 保旧值，`mseccfg` 冻结/粘滞）；`min(PMP, PTE)` 拒绝时报 access fault | MAS §3.8；表 6.7（PDF p85 / printed 58）、表 6.8（PDF p85–p86 / printed 58–59）、表 19.1（PDF p375–p376 / printed 348–349）；§6.5（PDF p87 / printed 60） |
| AC-MEM-17 | PTW 与转换接口 | 每级 PTE 读都被 PMP 检查（不可读 → 1/5/7）；`SO=1` 段上的 PTE 地址 → access fault；多缺页时 I 侧优先、D 侧 FIFO；D 侧 3 路同拍查询各自得到结果、uTLB 缺失时响应被内部 hold 而非丢请求；I 侧 `cause` 只出现 1/12、`perm/pbmt` 与 PTE 一致；`dtlb_req_priv`/`itlb_req_priv` 与 `csr_mmu_priv_eff`/`csr_mmu_priv` 逐拍一致（无寄存副本） | MAS §3.2、§3.3；`R3S1 §6.2.3`（PDF p82 / printed 55）；§6.1.1（PDF p76 / printed 49）；§6.5（PDF p87 / printed 60） |
| AC-MEM-18 | L1I 组织 | 32 KB/64 KB 两种配置下 set 数与 tag 位宽正确；同 set 不同 `PA[13:12]` 的地址不误命中；FIFO 替换顺序可观测（3 次缺失后受害者顺序正确）；`IE=0` 时不分配且取指来自总线；复位后所有行无效 | MAS §4.1；`R3S1 §7.2.1`（PDF p88 / printed 61）；§7.6（PDF p96 / printed 69）；`sram_list.md` §2.1 |
| AC-MEM-19 | 路预测 | `IWPE=1` 时未预测路 `CEN*` 无效（阵列无访问）；预测正确时命中延迟不变；预测失败只多 1 拍、结果正确、预测位被修正；`IWPE=0` 时双路读且预测位不参与 | MAS §4.2；`R3S1 §7.2.2`（PDF p88–p89 / printed 61–62）；§19.4.1.6（PDF p402 / printed 375） |
| AC-MEM-20 | L1I 缺失与预取 | 4 个 MSHR、同行缺失合并；回填 4 拍/行、首拍为 `PA[5:4]` 指向的 16 B 块；连续 parity/总线错时最多重取 2 次后报 cause 1；`IPLD=1` 时下一条同页行进入 2 项预取缓冲且在缓冲命中时直接回填，跨页/外设地址不预取；`rdy=0` 期间 `vld/data/hit/way/parity_err` 保持不变 | MAS §4.3、§4.5；`R3S1 §2.3.3`（PDF p39 / printed 12）；§7.5.1（PDF p95 / printed 68） |
| AC-MEM-21 | L1I 校验 | 逐 `RAMID`（0 tag / 1 data）注入 1 bit 错 → 该行被无效并重新回填、`MCER` 的 way/index/RAMID 正确、无中断；校验关闭时数据与延迟不变；2 bit 错不报（不可检）；M 态写 0 可清 `MCER` | MAS §4.4；§7.7.1（PDF p98 / printed 71）；`sram_list.md` §3.1 |
| AC-MEM-22 | L1I cacheop 与 DVM | 5 类操作逐条验证作用域与粒度拍数（`IALL` 16 拍、`IPA/IVA` ≤256 拍、`fence.i` 单行）；`l1i_cacheop_done` 之前取指不放行；U 态/`UCME=0`/`CUSTISAEE=0` 时非法；DVM 失效只经 CIU 生效、前端不参与；M1 模式下 `cacheop_*`=0 且 `done`=1 | MAS §4.5、§6；表 7.5（PDF p97 / printed 70）；表 3.9（PDF p54 / printed 27）；`mas_frontend.md` §2.6 |
| AC-MEM-23 | L1D 组织与写策略 | 32 KB/64 KB 下索引与 tag 正确、无虚拟别名（同 PA 不同 VA 必命中同一行）；读 ≤128 bit、写 ≤256 bit 任意字节组合后回读正确；`WA=1` 时缺失先取行再写、`WA=0` 时不分配；FIFO 替换顺序可观测；`DE=0` 时全部访问旁路且不分配 | MAS §5.1、§5.2；`R3S1 §7.3.1`（PDF p91 / printed 64）；§7.6（PDF p96 / printed 69） |
| AC-MEM-24 | 部分写 RMW | 任意 `wstrb` 组合（含 1 B/4 B/跨 32 bit ECC 组/非对齐）写入后回读全行正确、16 组 ECC 全部重算（后续无误报）；写端口上从不出现部分写掩码；整行写仍 1 拍；beh 与 macro 路径总拍数与数据逐拍相同 | MAS §5.2、§5.10；SRAM-MAP-01（`sram_map.md` §6）；`sram_list.md` §1.1 |
| AC-MEM-25 | L1D 缺失与回填 | 8 个 MSHR、同行缺失合并、不同行可并行（miss-under-miss）；同 set 后续访问等待；回填 4 拍/行、双 bank 并行时 256 bit/拍、关键字优先；`SLVERR/DECERR` → cause 5/7；读信用计数不越过 42 | MAS §5.3；`R3S1 §2.3.3`（PDF p39 / printed 12）；§11.1.2（PDF p127 / printed 100）；A-34 |
| AC-MEM-26 | WBUF | 8 项容量；同址快照合并（旧快照被整行覆盖）、出队中的 entry 不被覆写；每 bank 同一时刻只有一笔写回、4 拍发完才换下一笔；同 bank 内 WB 优先；WBUF 满且不可合并时缺失分配等待；T14 型慢写通道下「3 份 pending + 新快照」落盘内容为新值 | MAS §5.2；A-34；`mas_l2.md §11`（L2-U-07） |
| AC-MEM-27 | MESI 与保留 | 两核读写同一 shareable 行的 M/E/S/I 迁移与 snoop 供数正确、`rsp_state` 编码与迁移后状态一致；non-shareable 页无任何硬件一致性动作；他核写同线后局部监测器回 IDLE、SC 必失败；D-Cache 关闭时 SC 必失败；`snoop_block=1` 期间监听握手被延迟而不丢 | MAS §5.4；`R3S1 §7.3.2`（PDF p91 / printed 64）；§7.3.3（PDF p91–p92 / printed 64–65）；§2.3.1（PDF p39 / printed 12） |
| AC-MEM-28 | 仲裁与 cacheop 编码 | LSU 与 PTW 同拍请求时 LSU 先被受理、PTW 次之、cacheop 最后；8 个 op 编码各自作用域正确（含 `csw/cisw/isw` 的 set/way 寻址，`way` 在 bit0）；PTW 的 00/01 只产生 8 B 读写；每笔请求恰好一笔响应（不多不少） | MAS §5.6；M-C-05；§6 表 |
| AC-MEM-29 | L1D ECC 与复位 | 逐 `RAMID`（2 tag / 3 data）注入：1 bit 错被纠正且返回正确数据、`FIX_CNT` 递增；2 bit 错返回原始数据、置 `ECC_FATAL` 并发向量 16 中断、`ERR_WAY/ERR_INDEX/RAMID` 可读；校验关闭时位宽/延迟不变；复位窗口恰 256 拍、`WAYS×SETS` 全部 tag 逻辑字被写 0、期间三个 `rdy` 为 0 且不受理 cacheop；4-state 仿真下任一路无 X | MAS §5.5、§5.11；表 7.7（PDF p99 / printed 72）；§7.6（PDF p96 / printed 69）；`sram_list.md` §1.1/§3.4 |
| AC-MEM-30 | 旁路掩码与事件 | 6 档 `size` 的掩码分别为 1/3/F/FF/FFFF/FFFF_FFFF；`pa[3:0]=5` 的单字节 store 以写形式到达 L2（`wstrb` 落在 offset 5）、8 B store 的 `wstrb=16'h1FE0` 且数据左移 40 位；`WA=0`/`AMR=1` 的 store miss 产生 1 笔 NC 写且不分配行、随后同址 load 仍 miss；`0xC`–`0xF` 事件计数与访问/miss 笔数一致 | MAS §5.9、§5.6；`R3S1 §7.3.1`（PDF p91 / printed 64）；表 15.9（PDF p167 / printed 140） |
| AC-MEM-31 | store 提交与有序排空 | 连发 N 条同地址 store（散布在 ROB 不同位置、乱序执行）：SQ 占用逐条增加且写回通道无活动；退休前 L1D 侧看不到该地址的写请求；退休后按程序序 drain，逐笔地址/数据可与程序序序号对齐，最终回读值 = 最后一条 store 的值；同拍 3 条退休时 drain 顺序 = 分配序号顺序 | MAS §2.1、§2.2、§2.3 |
| AC-MEM-32 | SQ 满反压与恢复 | 持续 store 直到 SQ=32：`idu_lsu_sq_full_i=1`、两端口 `rdy=0`、不再接收新的访存 uop（`REQ-MEM-LSU-10` 的提交通路不受影响、已入队 uop 继续推进）；SQ 出队 1 项的那一拍 `rdy`/`sq_full` 同拍撤销并被下一笔 store 立即接受 | MAS §2.3；MAS §5.2（`idu_lsu_sq_full_i` 反压 RN） |
| AC-MEM-33 | 转发与重放 | ①全包含：store 后紧跟同地址 load（store 未退休）→ load 当拍拿到转发数据且该拍 L1D 无读请求；②部分重叠（更老 store 写低 4 B、年轻 load 读跨该 4 B 的上半）→ 不转发、load 停顿至更老 store 落入 L1D 后重放，重放前 L1D 无该 load 请求；③随机重叠对 ≥1000 组与 ISS signature 一致（无错误前递） | MAS §2.2（M-L-04）；R3S1 §6.1.2（PDF p77） |
| AC-MEM-34 | TVM 下的失效门控 | `csr_mmu_priv=S`、`mstatus.TVM=1` 时执行 `sfence.vma`：`mmu_tlb_flush_vld` 到 `done` 恰 1 拍、随后同一 VA 仍命中（无失效）、无挂起；`ASSERT_EN=1` 仿真下断言触发；对照组 `TVM=0` 同指令使该 VA 失效 | MAS §3.7 第 5 条；R3S1 PDF p367–p368 |

### 未决（不进 REQ）

| 项 | 出处 | 为什么不能成为需求 |
|---|---|---|
| 软件回填 TLB 的路径 | §3.3；M-M-13；`R3S1 §2.2.6`（PDF p39） | 手册只写「扩展了软件回填方式」，没有入口、触发条件或 CSR 字段；无法给出可判定的验收判据，W0 明确不实现，故不写成 REQ |
| PTW 隐式 PTE 访问所用的特权级 | §3.3；M-M-14 | 手册只写「检查地址是否具有 PMP 读权限」，未规定用哪一级特权判定；W0 取 S 特权属本地假设，缺少手册依据不能作为需求断言 |
| 跨页非对齐两段都出错时的报错顺序 | §2.4；M-L-03 | 手册未定义；W0 取低地址段优先，属可换的实现取舍，写成 REQ 会把假设固化成规格 |
| jTLB 表项数、uTLB 存储介质、TLB 替换策略 | §1.2、§3.1；M-M-01/M-M-03、`sram_list.md` U-04/U-05 | 手册只给「16 项全相联 / 4 路组相联」，容量与替换策略是 UNKNOWN；REQ 只断言「大页命中」等与容量无关的行为（AC-MEM-10） |
| I-Cache 缺失时 snoop D-Cache 的开关位 | §4.3；`cache_mmu.md` U-05 | 手册提到该能力但开关位号 UNKNOWN；没有位号就无法定义配置面与判据 |
| 非 cacheable 独立写合并缓冲（深度 >1） | §2.5；`cache_mmu.md` U-01 | 手册未给结构，W0 不实现；只有「同拍/SQ 相邻 store 合并」进入 REQ（REQ-MEM-LSU-04） |
| 向量非对齐访问的「性能优化」程度 | §2.4；`R3S1 §1.2.3`（PDF p30 / printed 3） | 手册只给定性表述，无量化指标（拍数/带宽），无法验收 |
| `MHINT`/`MCER` 的部分位号与 `MCCR2` 字段边界 | §6、§9 | 位号未冻结（`MHINT` U-05、`MCCR2` 见 `mas_l2.md` L2-U-01）；REQ 只断言使能后的行为，不断言位号本身 |
