---
title: ACE 一致性接口冻结（Phase-2：CIU 目录 / snoop / L1D 端口）
type: composite
purpose: spec
status: review
version: 1.1.0
created: 2026-12-07
audience: both
direction: both
tags: [spec, ace, coherency, ciu, snoop, directory, msi, interface]
related_docs:
  - ../ip/ace.md
  - ../ip/cache_mmu.md
  - microarch/memory.md
  - microarch/l2_bus.md
section_meta: []
---

# ACE 一致性接口冻结（Phase-2）

> 状态：接口 **v1.1.0**（v1.0.0 冻结面上的**增量扩展**：本地 DVM 广播、CD 通道接线、
> MSI 消息观测口）。v1.1.0 不修改 v1.0.0 的任何握手方向/单拍语义，只新增端口与编码；
> `status: review` 表示文档评审态。
>
> 变更记录：v1.1.0（2026-12-07，AceMsi 第二波）新增 §2.4 `ciu_dvm_op_e`、§5.5 DVM
> 扇出、§10 DVM 端口（CIU 侧 `dvm_req_*`/`rn_dvm_*`、L1D 侧 `dvm_*`）、§7 CD 通道
> 接线与 `msi_msg_o` 观测口；AC 的 `1111`（DVM）**仍**按 v1.0.0 回 `error=1`。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看文件/层次 | §1 |
| 查状态/操作/参数编码 | §2 |
| 查目录端口 | §3 |
| 查 L1D 写许可 / snoop 拍级语义 | §4 |
| 查 CIU 的 fill/wb/own/snoop 端口 | §5 |
| 查 L2 端口与排序 | §6 |
| 查外部 AC/CR/CD 与 ACSNOOP 译码 | §7 |
| 查 DVM 消息/广播端口（v1.1.0） | §2.4 §5.5 §10 |
| 查对 AceMsi 的冻结约束 | §8 |
| 查验证锚点 | §9 |

本文冻结 `rtl/ciu/` 与 `rtl/lsu/openpif_l1d.sv` 的一致性相关端口、编码与拍级语义。
**AceMsi 及后续 MSI/DVM 实现直接以本文为接口契约**；协议动机、状态机论证与死锁
证明见 `../ip/ace.md` §4–§6。改动本文任一端口/编码 = 接口版本 bump，且必须同步
`rtl/ciu/openpif_ciu_pkg.sv`、`verification/tb/unit/ciu/tb_ciu.sv` 与 `../ip/ace.md`。

## 1 文件与层次

| 文件 | 层次 | 职责 |
|---|---|---|
| `rtl/ciu/pkg/openpif_ciu_pkg.sv` | 包 | 目录状态/snoop 操作/事务种类编码 |
| `rtl/ciu/openpif_ciu_dir.sv` | 叶 | 目录阵列（256 组 × 4 路，snoop filter） |
| `rtl/ciu/openpif_ciu_snoop.sv` | 叶 | 一组并行 L1D 探针的序列器 |
| `rtl/ciu/openpif_ciu_top.sv` | 顶 | 事务 FSM、RN/L2/AC 端口、写回通道、DVM 广播 |
| `rtl/ciu/openpif_ciu_dvm.sv` | 叶 | `sfence.vma` → DVM 消息编码器（S 态本核广播出口） |
| `rtl/lsu/openpif_l1d.sv` | 叶 | 按行 CMO 引擎复用为 snoop 接收端 + store 独占令牌 |
| `rtl/lsu/openpif_l1d_coh.svh` | 切片 | 上述 L1D 一致性逻辑（`COH_EN` 生成分支） |

例化约束：CIU 是**共享 L2 侧**的一致性点（每核 L1D 的 `l2_*` 侧端口接 CIU 的 RN
端口，CIU 的 `mem_*` 接共享 L2）。LSU 集成层（`openpif_lsu_sub.svh`）把 L1D 的
一致性端口 tie-off（`COH_EN=0`）。

## 2 类型与参数

### 2.1 目录状态 `ciu_state_e`

| 编码 | 名 | 语义 |
|---|---|---|
| `2'd0` | `CIU_ST_I` | 无 L1D 副本 |
| `2'd1` | `CIU_ST_S` | 1..N 个 clean 副本（共享者位图给出） |
| `2'd2` | `CIU_ST_M` | 恰 1 个副本，可能为脏（写独占已授予） |

`2'd3` 保留（未来 E/O 态），当前不可出现在稳定状态。

### 2.2 snoop 操作 `ciu_snp_op_e`（L1D `snp_op_i`）

| 编码 | 名 | L1D 动作 | 用于 |
|---|---|---|---|
| `2'd0` | `CIU_SNP_INVAL` | 行失效，不写回 | 目标副本已确认 clean |
| `2'd1` | `CIU_SNP_CLEAN` | 脏行写回 L2，行保留（→Shared） | 读共享探针（AC 读类） |
| `2'd2` | `CIU_SNP_CLEAN_INVAL` | 脏行写回 L2，随后失效 | 独占授予 / 失效类 AC |

`2'd3` 保留。L1D 内部把它映射到按行引擎的 `00=clean / 01=inval / 10=clean+inval`
（映射表见 `openpif_l1d_coh.svh`，冻结）。

### 2.3 参数

| 参数 | 缺省 | 位置 | 说明 |
|---|---|---|---|
| `COH_EN` | `1'b0` | `openpif_l1d` | 0：端口 tie-off、行为与 Phase-1 逐位一致 |
| `HART_N` | `4` | `openpif_ciu_top/dir/snoop` | RN 数（1–4）；共享者位图宽度 |
| `DIR_SETS` | `256` | `openpif_ciu_top` | 目录组数（index = PA[13:6]） |
| `DIR_WAYS` | `4` | `openpif_ciu_top` | 目录路数 |
| CD/写回拍宽 | `128` | CIU/L1D 端口 | `BUS_ACE_DATA_W`，与主口同宽 |
| `BUS_ACE_RESP_W` | `5` | `openpif_bus_pkg` | CRRESP |

### 2.4 DVM 消息编码 `ciu_dvm_op_e`（v1.1.0）

| 编码 | 名 | 语义（`sfence.vma` 操作数） |
|---|---|---|
| `2'd0` | `CIU_DVM_ALL` | `rs1=x0, rs2=x0`：整地址空间 |
| `2'd1` | `CIU_DVM_ASID` | `rs2≠x0`：按 ASID |
| `2'd2` | `CIU_DVM_VA` | `rs1≠x0`：按 VA |
| `2'd3` | 保留 | — |

**粒度落地口径（本阶段）**：L1D 的 tag 行没有 ASID/VA 字段（`{tag[27:0], state,
dirty, lock}`），三种粒度一律执行**整表 clean + invalidate**（脏行先写回 L2，再
逐 set 整组写 INVALID）。这是保守超集（绝不漏刷），代价是 ASID/VA 粒度不省时间。
ASID/VA 仍原样广播到 `rn_dvm_asid_o`/`rn_dvm_va_o` 供后续实现过滤与观测。

**为什么选 clean+invalidate 而不是纯 invalidate**：`sfence.vma` 是地址翻译屏障，
不是数据作废；直接丢脏行会丢数据。clean 段复用 L1D 的 clean-all 引擎（与 `fence.i`
同一通路），invalidate 段复用 `openpif_l1d_inval_all` 的扫表（与 `th.dcache.iall`
同一通路）。

## 3 目录端口（`openpif_ciu_dir`）

```text
lk_addr_i[PA_W-1:0] ──> lk_hit_o / lk_way_o / lk_state_o / lk_sharers_o
                    └─> victim_way_o / victim_valid_o / victim_state_o /
                        victim_sharers_o / victim_addr_o
wr_en_i, wr_addr_i, wr_way_i, wr_valid_i, wr_state_i, wr_sharers_i  (1 拍写)
```

拍级语义：

| 项 | 语义 |
|---|---|
| 查表 | **纯组合**；`lk_addr_i` 的低 6 bit 忽略（行对齐）。同一拍给出命中/状态/位图 |
| 置换候选 | 同 set 首個 invalid way，否则 `rr_q[set]`（round-robin，写口推进） |
| 写 | `wr_en_i` 当拍采样；`wr_valid_i=0` 表示清行（状态记 I、位图清 0） |
| 写可见 | 下一拍查表可见 |
| 复位 | 异步低有效；全部 valid=0 |

`victim_addr_o = {tag, set, 6'b0}` 供 CIU 置换前对旧行做探针。

## 4 L1D 一致性端口（`openpif_l1d`，`COH_EN=1`）

### 4.1 写独占令牌（store permit）

```text
st_valid_i ──┐ (LSU 保持请求)
             ▼
coh_own_req_o ──────────────► CIU（rn_own_valid_i，地址 coh_own_addr_o）
coh_own_gnt_i ◄────────────── CIU（rn_own_gnt_o，单拍）
             │
             ▼ 置 own_vld_q / own_line_q
st_ready_o  ── 仅在 own_vld_q && own_line_q==st_pa_i[PA_W-1:6] 时可能为 1
```

| 项 | 契约 |
|---|---|
| `coh_own_req_o` | 电平；L1D 在首次需要该行写许可时置起，收到 grant 后撤销 |
| `coh_own_addr_o` | 行地址（PA[5:0]=0）；只在 req 有效期间稳定 |
| `coh_own_gnt_i` | 单拍；与在飞 req 配对（CIU 已锁存地址，不回送地址） |
| `st_ready_o` | 上表条件的**必要条件**（还要过 tag 口仲裁/CMO 互锁等原有条件） |
| 令牌清除 | snoop 受理、按行/整表 CMO 请求、`miss_any`（新分配）|
| `COH_EN=0` | `coh_own_req_o=0`、`coh_own_addr_o=0`、`st_ready_o` 不含本条件 |

### 4.2 snoop 接收

```text
snp_valid_i ──┐（CIU 保持到 ready；地址/op 在 ready 拍采样）
snp_ready_o ◄─┘  (SNP_IDLE)
        │
        ▼ 受理 → 请求按行引擎（owner=SNP），等 done
snp_done_o  ── 单拍（引擎 done 同拍）
snp_hit_o   ── 与 done 同拍；命中原行才为 1
```

| 项 | 契约 |
|---|---|
| 受理条件 | `snp_ready_o=1` 且无在飞 snoop；**可被本地 fill/写回短暂阻塞**，请求方必须保持 valid |
| 地址 | `snp_addr_i` 行对齐；低 6 bit 可任意（引擎按 tag/set 解码，忽略低 6 bit） |
| 操作 | `snp_op_i` 见 §2.2 |
| 完成 | `snp_done_o` 单拍；同一拍 `snp_hit_o` 有效 |
| 副作用 | 命中且 op 含 clean 时经 L1D 的 `l2_wr_*` 写回 L2（4 × 128 bit） |
| 并发 | 受理后到 done 之前 `snp_ready_o=0`；单 outstanding |
| `COH_EN=0` | 全输出 0；输入忽略 |

**关键节奏（D-2 死锁排除）**：snoop 路径的阵列静止条件用
`array_quiet_base`（不含 `!ms_valid_q`）。因此本 L1D **有一个在飞 miss（尚未收到
fill 数据）时仍能服务探针**；否则会出现「CIU 等本核探针、本核等 CIU 发 fill」的环。

## 5 CIU RN 端口

每个 hart（`i`）一组，位宽见 §2.3。

### 5.1 读填充（fill）

| 信号 | 方向 | 语义 |
|---|---|---|
| `rn_fill_req_valid_i[i]` | in | 电平，保持到 ready（L1D `l2_req_valid_o`） |
| `rn_fill_req_ready_o[i]` | out | 在 CIU 选中该请求的拍为 1；该拍采样地址 |
| `rn_fill_req_addr_i[i]` | in | 行对齐地址 |
| `rn_fill_rsp_valid_o[i]` | out | **单拍**；L1D 无 rsp ready，靠其 `ms_valid` 窗口保证接收 |
| `rn_fill_rsp_data_o[i]` | out | 512 bit 整行 |
| `rn_fill_rsp_err_o[i]` | out | L2 错误的 2 bit 直通 |

拍级：`valid&&ready` 之后 CIU 串行完成「snoop → 静默窗 → L2 读 → 目录写 → 响应」。
响应拍 = 目录写完成后的下一拍。

### 5.2 写回（writeback）

| 信号 | 方向 | 语义 |
|---|---|---|
| `rn_wb_valid_i[i]` | in | 4 × 128 bit beat 流（地址含 `[5:4]` beat 偏移） |
| `rn_wb_ready_o[i]` | out | 本 hart 被写口仲裁选中且 L2 接收 |
| `rn_wb_addr_i/data_i` | in | 直通 L2；**不反标目录**（多记安全，见 ace.md §4.3） |

写回通道独立于事务 FSM，任一拍都可被接收（仲裁为 round-robin）。

### 5.3 写独占（own）

| 信号 | 方向 | 语义 |
|---|---|---|
| `rn_own_valid_i[i]` | in | 电平，保持到 grant |
| `rn_own_addr_i[i]` | in | 行地址 |
| `rn_own_gnt_o[i]` | out | 单拍；该拍起目录已置 `M{ i }` |

### 5.4 snoop 扇出

| 信号 | 方向 | 语义 |
|---|---|---|
| `rn_snp_valid_o[i]` | out | 按 mask 独立握手；保持到 ready |
| `rn_snp_ready_i[i]` | in | L1D `snp_ready_o` |
| `rn_snp_addr_o` / `rn_snp_op_o` | out | 共享地址/操作（同组探针一致） |
| `rn_snp_done_i[i]` / `rn_snp_hit_i[i]` | in | L1D `snp_done_o`/`snp_hit_o` |
| `snp_hit_o[i]` | out | 最近一组探针的命中聚合（观测） |

一组探针内各 hart 并行；组完成（全部 done）才回事务 FSM。

### 5.5 DVM 广播（v1.1.0）

| 信号 | 方向 | 语义 |
|---|---|---|
| `dvm_req_valid_i` | in | 电平，保持到 `dvm_req_ready_o`（CIU 空闲拍受理） |
| `dvm_req_ready_o` | out | `st_q==C_IDLE`；**DVM 优先于 RN/AC**（同一拍 fill ready 与 ac_ready 被门掉） |
| `dvm_op_i[1:0]` / `dvm_asid_i[15:0]` / `dvm_va_i[PA_W-1:0]` | in | 受理拍采样（`ciu_dvm_op_e`） |
| `rn_dvm_valid_o[i]` | out | 按 hart 独立握手；保持到 `rn_dvm_ready_i[i]` |
| `rn_dvm_ready_i[i]` | in | L1D `dvm_ready_o`（本核无 snoop/整表维护/在飞 CMO 时为 1） |
| `rn_dvm_op_o` / `rn_dvm_asid_o` / `rn_dvm_va_o` | out | 全 hart 共享的广播载荷 |
| `rn_dvm_done_i[i]` | in | L1D 单拍完成（整表 clean+invalidate 已排空） |
| `dvm_done_o` | out | 单拍：全部 hart 完成（编码器据此释放 sfence） |

排序：DVM 是独立事务种类 `CIU_TXN_DVM`，与 FILL/OWN/AC 共用「单事务在飞」
（O-1），但**不查目录、不访问 L2、不写目录**（O-8）。

## 6 L2 端口

| 信号 | 方向 | 语义 |
|---|---|---|
| `mem_rd_valid_o` / `mem_rd_ready_i` / `mem_rd_addr_o` | out/in/out | 行读请求（单 outstanding） |
| `mem_rsp_valid_i` / `mem_rsp_data_i` / `mem_rsp_err_i` | in | 整行响应（1 拍） |
| `mem_wr_valid_o` / `mem_wr_ready_i` / `mem_wr_addr_o` / `mem_wr_data_o` | out | 写回 beat（独立通道） |

排序：FILL 的 `mem_rd_valid_o` 只在「全部 snoop 完成 + 写回静默窗（最后一拍写回
握手后 4 拍）」之后发出（ace.md §5.2 R3/R5）。

## 7 外部 AC / CR / CD

| 信号 | 方向 | 语义 |
|---|---|---|
| `ac_valid_i` / `ac_ready_o` | in/out | 行地址 + `ac_snoop_i`（ACE ACSNOOP 编码）；`ac_ready_o` 只在 CIU 空闲且无 RN 请求时 |
| `cr_valid_o` / `cr_ready_i` / `cr_resp_o` | out/in/out | `{rsvd4,data,error,pass_dirty,shared}`；`valid` 保持到 ready |
| CD | out/in | **本阶段恒空但已接线**（v1.1.0）：`cd_valid_o=0`、`cd_data_o=0`、`cd_last_o=0`，`cd_ready_i` 不参与行为。数据只经 L2 汇聚 |
| `msi_msg_o[3:0]` | out | 当前事务的内部 MSI 消息（`openpif_bus_pkg::coh_msg_e`），观测/断言用，不接线到总线 |

ACSNOOP 译码（`openpif_ciu_top` 的组合译码，冻结）：

| ACSNOOP | snoop op | 目录结果 | CRRESP.shared | 备注 |
|---|---|---|---|---|
| `0001` ReadShared / `0011` ReadNotSharedDirty / `0010` ReadClean / `0000` ReadOnce / `0101` CleanShared | `CLEAN`（仅 M 时） | M→S，共享者不变 | 1 | |
| `0110` CleanInvalid / `1000` MakeUnique / `1001` CleanUnique / `0100` ReadUnique / `1010` Evict | M→`CLEAN_INVAL`，否则 `INVAL` | 清行 | 0 | |
| `0111` MakeInvalid | 同上 | 清行 | 0 | |
| `1111` DVM | 无 | 无 | 0 | `CRRESP.error=1`（本阶段不支持） |
| 其它 | 无 | 无 | 0 | `CRRESP.error=1` |

**AC 端口的适用范围（Phase-2）**：本簇的出向访问不经 ACE（CIU 是簇内一致性终点），
外部 master 的副本**不在本簇目录内**。因此 AC 端口只保证「入向探针按 ACE 语义处理
本簇副本、脏数据先落到 L2」；Phase-3 集成必须把本簇的 fill/写接到互连的 ACE 通道，
或由互连侧 snoop filter 跟踪外部副本，否则外部副本会与本簇失去一致性。`CRRESP.shared`
在该前提下是**建议位**，不代表本簇能担保外部副本的一致性。TB 的 T4/T5 只验证入向语义。

## 8 冻结条款（给 AceMsi）

1. **可扩展**：`ciu_snp_op_e` 的 `2'd3`、`ciu_state_e` 的 `2'd3`、`coh_msg_e` 的
   未用编码留给 MSI/DVM；新增消息不得改变既有编码语义。
2. **不可改**：§4 的握手方向/单拍语义、§2.2 的三个操作编码、§5 的 `fill_rsp` 单拍
   无 ready 契约、§7 的 CRRESP 位定义。
3. **顺序**：MSI 消息层只能加在 CIU 内部（目录事务 FSM 与 snoop 引擎之间），不得
   绕过「单目录事务在飞」与「WB 独立通道」两条不变量。
4. **DVM**：`sfence.vma` 的**簇内广播**已由 `openpif_ciu_dvm` → `CIU_TXN_DVM` →
   L1D `dvm_*` 实现（§10，v1.1.0）；AC 的 `1111`（外部 DVM 报文）**仍**按 §7 表
   回 `CRRESP.error=1`——它是"本簇不解析外部 DVM 载荷"的明确语义，不是静默丢弃，
   Phase-3 接入互连 DVM 编解码时再扩展。

## 9 验证锚点

| 锚点 | 位置 | 覆盖 |
|---|---|---|
| `verification/tb/unit/ciu/tb_ciu.sv` | 3 × L1D + CIU + DVM 编码器 + L2 模型 | T1 写→读、T2 共享→升级、T3 第三核、T4 AC clean-invalid、T5 AC DVM error、T6 驱逐写回、**T8 双核交替写同一行、T9 写→读转发抑制、T10 脏行升级、T11 AC MakeUnique**、**T12/T13/T14 DVM ALL/ASID/VA、T15 DVM 与在飞 fill 并发、T16 DVM 与并发整表 CMO**、T7 40 轮伪随机：**201 检查** |
| `verification/tb/unit/lsu/tb_l1d.sv` | 单 L1D（`COH_EN=0`） | 119 检查：零回归 |
| `verification/tb/unit/lsu/tb_l1d_cmo.sv` | 单 L1D 按行 CMO | 156 检查：EXT owner 路径零回归 |
| `verification/tb/unit/lsu/tb_l1d_ecc.sv` | 单 L1D ECC | 362388 检查：零回归 |

运行：`bash verification/tb/unit/ciu/run.sh`、`bash verification/tb/unit/lsu/run.sh`。

## 10 DVM 端口（v1.1.0，sfence.vma 广播）

### 10.1 L1D 接收端（`openpif_l1d`，`COH_EN=1`）

```text
dvm_valid_i ──┐（CIU 保持到 ready；地址/粒度在受理拍采样）
dvm_ready_o ◄─┘  = DVM_IDLE && SNP_IDLE && !snp_pend && lo_q==LO_NONE
                  && !line_cmo_req_i && !cmo_req_i && !snp_valid_i
        │
        ▼ 受理 → 整表序列器 kind=10（clean → 逐 set 整组 INVALID）→ 单拍 done
dvm_done_o  ── 单拍（序列器 done 同拍后的 QUIET 拍）
dvm_op_i / dvm_asid_i / dvm_va_i  ── 观测（本阶段不过滤，见 §2.4）
```

| 项 | 契约 |
|---|---|
| 受理条件 | 与 snoop / 按行 CMO / 整表 CMO **互斥**（同一个阵列与整表序列器） |
| 执行 | `kind=10`：脏行先经 clean-all 引擎写回 L2，再扫表整组写 INVALID（不丢数据） |
| 静止条件 | `array_quiet_base`（**不含** `!ms_valid_q`）：允许本核有在飞 miss，否则「CIU 等 DVM、DVM 等 CIU 发 fill」成环（ace.md §6.4 D-5） |
| 令牌 | DVM 在飞期间清除 store 行独占令牌（`own_clear`） |
| MSHR | DVM 在飞期间 `mshr_full_o=1`（新 miss 由 LSU 等待后重发） |
| `COH_EN=0` | `dvm_ready_o=0`、`dvm_done_o=0`，输入忽略；整表序列器请求口直通 `cmo_req_i`（逐位等价） |

### 10.2 sfence.vma 编码器（`openpif_ciu_dvm`）

| 信号 | 方向 | 语义 |
|---|---|---|
| `sf_valid_i` / `sf_ready_o` | in/out | 核内 flush 握手（保持到 ready）；`sf_ready_o` 只在 IDLE |
| `sf_all_i` / `sf_asid_i[15:0]` / `sf_va_i` | in | `sfence.vma` 操作数（rs1/rs2 的 x0 判定由核内产生 `sf_all_i`） |
| `sf_prv_i[1:0]` | in | 特权级：`00=U` 被**防御性**拒绝（`prv_err_o` 单拍，不刷缓存） |
| `dvm_valid_o` / `dvm_ready_i` / `dvm_done_i` | out/in/in | 与 CIU `dvm_req_*`/`dvm_done_o` 对接 |
| `dvm_op_o` / `dvm_asid_o` / `dvm_va_o` | out | `ciu_dvm_op_e` + 载荷 |
| `busy_o` / `prv_err_o` | out | 观测 |

不变量：单 outstanding（一次 sfence 从受理到完成之间 `sf_ready_o=0`），
`dvm_valid_o` 为电平（CIU 忙时不得丢失），QUIET 一拍后才接受下一条。
