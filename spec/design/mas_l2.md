---
title: OpenPif（原 OPENPIF）L2 Cache 微架构（M3-L2）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, l2, busif, ciu, axi, cmo]
related_docs:
  - mas_backend.md
  - ../spec/cache_mmu.md
  - ../spec/sram_list.md
  - ../spec/interrupt_bus.md
  - assumptions.md
  - provenance.md
section_meta: []
---

# OpenPif（原 OPENPIF）L2 Cache 微架构（M3-L2）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

> 本文是 M3-L2 轨道的微架构规格：`rtl/l2/openpif_l2.sv`、`rtl/bus/openpif_axi_master.sv`、
> `rtl/bus/openpif_busif.sv`、`rtl/bus/openpif_axi8_ram_bridge.sv`、`rtl/ciu/openpif_ciu.sv`
> 的实现依据与验收口径。**它不修改** `rtl/core/`、`rtl/cache/`、`rtl/mmu/`；
> **替换 `openpif_core_l2_shim` 的接线已落地**（CIU+L2+BUSIF+AXI→8 B 桥），as-built 接线、
> 与草案的差异、harness 侧改动与遗留 UNKNOWN 见 §9。
>
> 术语：`@spec-ref` 指向既定规格原文；【设计选择】标注本文冻结、手册未写死的实现取值，
> 对应 §8 的假设编号（`spec/design/assumptions.md` 续编，A-100 起）。

## 0 范围与边界

| 项 | 本文范围 | 不在范围 |
|---|---|---|
| L2 阵列与流水 | 16 路 / **1 MB** / 64 B 行 / 写回写分配 / **FIFO（5 bit 环形 age）** / 按行 refill / CMO | 多核 MESI 目录、snoop filter、旁路网 |
| 总线 | AXI4 128 bit 主口（AR/R/AW/W/B、outstanding、4 KB 拆分）+ AXI→8 B 桥 | ACE 监听通道、DVM 报文拼装、DCP、LLP |
| CIU | as-built：L2 `ciu_*` 口承载核内 CMO（clean/flush/invalidate all + 单行）；外部 AC/CR/CD 为 Phase-1（`COH_EN=0`），无 DVM 报文 | 多核目录、LR/SC 全局监视器、旁路供数 |
| ECC | as-built：默认开启（`MCCR2.ECCEN=1`），1 bit 纠错/2 bit 检错，TAG/DATA/Dirty 分别编码 | `@spec-ref rtl/common/openpif_params_pkg.sv:321` |

依据：
- `@spec-ref spec/design/mas_backend.md#5-openpif_l2`（§5.1 组织、§5.2 分块与流水、§5.7 接口、§5.8 缺失 FSM）
- `@spec-ref spec/design/mas_backend.md#6-openpif_ciu`（§6.1/§6.2/§6.6）
- `@spec-ref spec/design/mas_backend.md#7-openpif_busif`（§7.1–§7.4）
- `@spec-ref spec/ip/cache_mmu.md#2-l2-cache`（容量/16 路/64 B/`PA[6]` 分 bank/延迟编码）
- `@spec-ref spec/ip/sram_list.md#21-清单表（SRAM-01～SRAM-18-宏级）`（SRAM-05/06/07）
- `@spec-ref spec/ip/interrupt_bus.md`（AXI 128 bit、INCR、4 KB 约束）
- `@spec-ref spec/design/provenance.md`（不引用厂商交付 RTL）

## 1 参数与地址分解

| 项 | 取值 | 出处 |
|---|---|---|
| 容量 | **1 MB**（固定；无容量宏） | as-built `@spec-ref rtl/common/openpif_params_pkg.sv:182-184` |
| 相联度 / 行 | 16 路组相联，64 B 行 | 同上 |
| set 数 | `1M / (16 × 64B) = 1024`，按 `PA[6]` 分 2 bank → 每 bank 512 set | as-built `@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:107-113` |
| 地址分解 | bank = `PA[6]`；bank 内索引 = `PA[13:7]`（7 bit）；行内偏移 = `PA[5:0]`；tag = `PA[39:14]`（26 bit） | 推导（`@spec-ref spec/ip/cache_mmu.md#2-l2-cache` 的 set 数与 `PA[6]` 分块） |
| 索引方式 | PIPT（请求已带 PA） | `@spec-ref spec/design/mas_backend.md#51-职责与组织` |
| 访问宽度 | 阵列口 2 bank × 4 × 128 bit（=1024 bit/拍）；对外端口 128 bit/拍 | `@spec-ref spec/design/mas_backend.md#52-分块与流水` |

地址分解冻结（【设计选择】A-110：阵列按 way-parallel 组织，索引/标签切分与 §5.2 一致）：

```
PA[39:14] tag(26) │ PA[13:7] index(7) │ PA[6] bank │ PA[5:0] offset(6)
```

## 2 阵列与 SRAM 映射

| 结构 | 逻辑几何 | 实例数（as built） | 深度 × 位宽 | 对应宏 | 说明 |
|---|---|---|---|---|---|
| TAG | 每 bank 16 way × 28 bit | **2**（每 bank 1 片合并字） | **128 × 448**（16 way × {tag 26, MESI 2}） | SRAM-05 | 单口 1RW，`BIT_WEN=1`，`Q_HOLD=1`，无复位端；SRAM-MAP-03 合并布局，见下 |
| DATA | 每 bank×way 一整行 | 2 bank × 16 way = 32 | 128 × 512（整行 64 B） | SRAM-06 | `BIT_WEN=1` 支持 16 B/整行字节掩码写 |
| DIRTY | 并入 TAG 的 MESI 位 | — | 2 bit/行 | SRAM-07 | M 即脏；W0 不单独建 dirty RAM（A-110） |
| 替换状态 | 每 set 15 bit 二叉树 | — | 2 × 128 × 15 = 3840 bit | —（触发器） | tree-PLRU（A-117） |

### 2.1 TAG 合并布局（SRAM-MAP-03，`rtl/l2/openpif_l2.sv`）

**为什么合并**：16 路本来就是**同一索引并行读**（way-parallel），按 `bank×way` 各建一片
128×28 时每片宏只装 3584 bit（宏利用率 5.5%）。合并成每 bank 一片 **128×448** 后
宏利用率 21.9%，宏数 32 → 8、面积 0.387 → 0.097 mm²（省 290 338 µm²，全 L2 1.936 → 1.645 mm²）。

**字内布局**：`tag_word[w*28 +: 28] = {tag[25:0], MESI[1:0]}`，`w = 0..15`（way 号）。

**读**：所有 way 同拍读同一 set 索引 → 一次读给出 448 bit，命中比较按字段切片
（`tag_q[b][w]`），与合并前逐位等价；**读延迟仍为 1 拍**。§3 的 T0/T1/T2 流水按
as-built 命中延迟 **10 拍**（accept→rsp；`L2_TAG_LAT=2`/`L2_DATA_LAT=3`/setup=1，RTL 固定流水）；宏路径与 beh 路径逐拍相同。`@spec-ref rtl/l2/pkg/openpif_l2_pkg.sv:91-97`

**写**：写永远只落在同一拍的一个 way 字段上（`S_WBW` 装 `{tag,M}`、`S_INST` 装 `{tag,E}`、
`S_CMO_T`/`F_INV` 只改 2 bit MESI、复位后 invalidate 是 16 路同写 0），因此
448 bit 拼接写数据按 way 字段 OR 合并是安全的；位掩码 `~wen_n` 逐位生效。
`ifndef SYNTHESIS` 下有护栏：同一拍出现两个 way 写**不同**数据时 `$error`。

**宏切片**：`MAC_KIND=0`（512×128，唯一带 WEM 的型号）→ `WS = ⌈448/128⌉ = 4`，
`DS = 1`（128 ≤ 512）。第 4 片覆盖 bit 384..511，其中 384..447 有效（way 13 的尾部 + way 14/15），
448..511 是补零掩码（`MEM_PAD = WS×128 = 512`）；
**28 bit 的 way 字段可以横跨 128 bit 切片边界**（如 way 4 = bit 112..139），靠 WEM 逐位写保证正确；
L2 无校验位（`CHK_MODE=0`），不存在 SRAM-MAP-01 式的「部分写使校验过期」问题。

### 2.2 MESI 位的合法取值（W0 单核）

TAG 里的 `MESI[1:0]` 在全芯片口径是 MESI，但 **W0 单核没有共享者**，存储阵列里
只会出现三个值：

| 值 | 编码 | 何时写入 |
|---|---|---|
| I | `2'b00` | 复位后硬件 invalidate、CMO invalidate、`S_CMO_T` 的 `cmo_tgt` |
| E | `2'b10` | 回填完成（`S_INST`）、CMO clean 后置 E |
| M | `2'b11` | WB 命中/分配（`S_WBW`） |

**跨 bank 同 `(set, way)` 不得同拍改写**：flush-all 引擎按 `(set, way)` 逐项扫描、
**先 bank0 后 bank1**，`F_INV` 只允许改写**本拍检查的那个 bank**（`b == f_bank`）。
若两个 bank 同拍写 `I`，bank1 的同 `(set, way)` 表项会在它自己被检查前就被清掉，
随后判为 `I` → 它的脏行被跳过写回（数据丢失）。该门控是 flush-all 数据正确性的前提，
由 `verification/tb/unit/tb_openpif_l2.sv` T4（两 bank 各一条脏行）与 `verification/testcases/directed/m3_cmo`
双重看护（根因与修法见 §11 L2-U-10）。

**`S`（`2'b01`）不会出现在 TAG 阵列里**，它是留给多核+I/O 一致性的保留编码：
W0 只在 `l2_ciu_rsp_state`（给 L1D 判定可写性）用 `MESI_E`/`MESI_M` 表达，NC 通路回
`MESI_S` 只是响应编码，不落阵列。后续接多核 / snoop（A-105 解除）时，若要真正使用 `S`，
MUST 先补 snoop 状态机与目录，并按 §3 时序复核；其余任何取值组合视为 **UNKNOWN**。

- `@spec-ref spec/design/mas_backend.md#51-职责与组织`：TAG/DATA 均按 `PA[6]` 分 2 bank，每 bank 4 个 128 bit micro-block 并行出一整行。
  W0 的行为级等价实现是「每 way 一整行 512 bit、16 路同拍读出后按命中路选择」
  （A-110）；真宏映射时按 `sram_list.md §2.6.5` 拆成 4 × 128 bit micro-block。
- `@spec-ref spec/ip/sram_list.md#21-清单表（SRAM-01～SRAM-18-宏级）`：TAG/DATA 无复位端，
  复位后由硬件 invalidate 清扫（§7）。
- ECC 位宽（TAG 7 bit / DATA 8 bit per 64 bit / DIRTY 5 bit）已按 T-B03-1 实现
  （2026-11-14）：`openpif_l2` 的新参数 `L2_ECC_EN` **默认 0**，=1 时 TAG 合字每 way
  追加 12 bit（7 TAG + 5 DIRTY）、DATA 阵列走 `CHK_MODE=2`（grain 64 + 8），S1–S4
  四段（写生成 / 读纠检 / 分类定位 / 事件上报）见 §12；默认档（=0）阵列几何与
  逐拍行为与 A-104 时期完全一致。A-104 因此只保留「默认关」这一半语义。

### 2.3 阵列读延时（表 7.2–7.4）

`openpif_l2` 的 `TAG_LAT`(1..5) / `DATA_LAT`(1..8) 直接透传给两个阵列的 `LATENCY`，
流水在「发读」与「用 Q」之间插入 `max(TAG_LAT,DATA_LAT)-1` 个等待拍
（引擎 `S_LOOK.lk_wait`、flush 引擎 `F_WAIT`）；Q_HOLD=1 保证短延时那一路的 Q
在等待期间保持。默认 1/1 ⇒ §3 的 3 拍命中延迟与逐拍行为不变。2 分频 `ram_clk`
的接线（T-B07-2）尚未落地：阵列时钟目前仍接 `clk`，属结构/STA 项。

## 3 流水与 L1 接口时序

`@spec-ref spec/design/mas_backend.md#53-ram-延时配置与时钟` 给出默认配置（setup=0、latency=1）的
T0–T4 参考流水。W0 按下面的固定 3 拍命中延迟实现（默认 `TAG_LAT=DATA_LAT=1`；
`MCCR2` 的 2 分频时钟属 T-B07-2，见 §2.3；其余延时档按 §2.3 插入等待拍）：

| 周期 | 动作 | 实现位置 |
|---|---|---|
| T0 | `l2_ciu_req_ready[b]` 有效且握手；**同拍**用输入端口地址发起 16 路 TAG+DATA 读 | `S_IDLE` + SRAM 控制组合块 |
| T1 | TAG 比较、way 掩码、命中/受害判决、PLRU 更新 | `S_LOOK` |
| T2–T5 | 命中：4 拍 × 128 bit 响应（**关键字优先**，首拍 = `PA[5:4]` 指向的 16 B 块）；缺失：见 §5 | `S_RESP` |

**与 L1 的时序契约**（`rtl/cache/openpif_l1d.sv` / `openpif_l1i.sv` 在等待态无 ready 直接消费）：

1. 请求握手后 **至少 2 拍**才可出首个响应拍（W0 固定 3 拍）。
2. 响应拍一旦开始就**连续**：整行 4 拍（`rsp_last` 在第 4 拍）或单笔 1 拍（`rsp_last=1`）。
3. `l2_ciu_rsp_ready` 在 W0 必须恒 1（A-119）；`l2_ciu_rsp_state` 在行末拍给出 MESI 状态。
4. FILL 与 PF 都回 4 拍（A-120，与已退役的最小 L2 shim（`openpif_l2_ifill`，见 §9.5）行为一致，
   否则 L1I 的 MSHR 会挂住）。
5. 回填数据顺序：`chunk(crit), chunk(crit+1), chunk(crit+2), chunk(crit+3)`（mod 4），
   `crit = req_pa[5:4]`；L1 侧按 `crit` 反向旋转后安装。
   `@spec-ref spec/design/mas_memory.md#4-l1-i-cacheopenpif_l1i`（§4.5 关键字优先）
6. **响应拍数（as-built，2026-11-14 修订；新消费者必读）**：
   * **响应拍数 = 4**，命中与「缺失 + 安装」一致（`rsp_last` 都在第 4 拍）。
   * **历史（已修，2026-11-14）**：此前「缺失 + 安装」是 **5 拍** —— `S_IDLE` 的
     `resp_go` 分支在 `it_inst=1` 时同时预置 `rsp_on/rsp_cnt`，下一拍 `S_INST` 又把它
     清 0，导致首拍重复（拍序 `cc, cc, c+1, c+2, c+3`）。那是**缺陷**，不是契约：
     `verification/tb/unit/tb_openpif_l2` 的 `T1 rsp_last sequence` 就是它，修复后
     `RESULT PASS: tb_openpif_l2 (27417 cycles)`，`m1_boot` 仍 1747 MATCH。
     修法：`it_inst=1` 时只跳 `S_INST`（由它启动排空），`it_inst=0` 路径逐拍不变。
   * ⇒ **任何 `l2_ciu_rsp_*` 的新消费者（CIU 的 `type=4` 预取排空等）MUST 按
     `rsp_last` 记账，禁止写死拍数**——理由不是「缺失是 5 拍」，而是
     `TAG_LAT/DATA_LAT` **参数化**（1..5 / 1..8，见 §7 表 7.4）后每笔响应的拍数可变，
     且后续流水改造还会再变。

请求 `type`（`l2_ciu_req_type` 3 bit/bank，`@spec-ref spec/design/mas_memory.md#210-与-l2总线接口与-outstanding`）：

| type | 含义 | W0 行为 |
|---|---|---|
| 0 | FILL | 4 拍（命中/缺失+安装一致；见 §3 第 6 条） |
| 1 | WB（脏行写回，16 B/拍） | 命中合并；缺失直接分配（A-103）；无响应 |
| 2 | NC/Device 旁路 | 1 拍读响应或写受理即完成（§6） |
| 3 | CMO | 子操作在 `req_wstrb[1:0]`（A-102），1 拍响应（§7） |
| 4 | 预取 | 与 FILL 同（4 拍，命中/缺失一致；A-120 + §3 第 6 条） |
| 5 | PTW（PTE 访问） | 走 NC 单拍（A-120） |

## 4 替换

- **tree-PLRU**（A-117）：每 set 15 bit 二叉树，命中时把路径上「远离命中路」的方向置位，
  受害时沿 PLRU 位向下取路；`plru[idx][node]` 中 node 序 0→14，路号按 4 bit 逐层拼接。
- 受害选择顺序：① 掩码内**首个无效行**（`state==I`）；② 否则 PLRU 指向的行；
  ③ 若 PLRU 行不在掩码内，退化为掩码内最小路号。
- way 掩码（partition，A-35：8 group × 2 way）：
  `way_mask[w] = !MCCR2.PAE || MLLWP[(w/2)*8 + PID]`，`PID = req_pid!=0 ? req_pid : MLLCPID`。
  `@spec-ref spec/design/mas_backend.md#55-partitiona-35`
- 【设计选择】手册 §5.1 写「FIFO」，本文用 PLRU（等代价、命中率更好）；
  若后续要求逐字对齐手册，只需把 §4 的受害选择换成每 set 4 bit 轮转指针（A-117 给出切换点）。

## 5 写回、缺失与 FSM

每 bank 一台独立引擎，状态机（`rtl/l2/openpif_l2.sv`）：

```
S_IDLE ──req──► S_LOOK ──hit(read)──► S_RESP ──4/1 拍──► S_IDLE
                  │  ├─miss(read)──► [S_WBST 受害者写回] ──► S_FILL ──rlast──► S_INST ──► S_RESP
                  │  ├─WB hit──────► S_WBW（16 B 合并 + 置 M）──► S_IDLE
                  │  ├─WB miss─────► [S_WBST] ──► S_WBW（分配 + 置 M）
                  │  ├─CMO clean/inval/clean+inval ──► [S_WBST] ──► S_CMO_T ──► S_RESP
                  │  ├─CMO flush-all ──► S_CMO_W（等全局 flush 引擎）
                  │  └─NC/PTW ──► S_NCQ ──► S_NCR（读）──► 单拍响应
                  └─另一 bank 正在回填同一行 ──► S_HOLD（等它完成再比较）
```

| 阶段 | 动作 | 出处 |
|---|---|---|
| 缺失 | 分配 way（§4）、脏受害者先写回 | `@spec-ref spec/design/mas_backend.md#58-缺失处理-fsm` |
| 写回 | 4 拍 × 128 bit 经 `l2_biu_wb_*` 送 busif；地址 = 行地址（含 `PA[6]`） | 同上 |
| 回填 | 4 拍 × 128 bit 从 `l2_biu_fill_*` 收整行到**该行的 512 bit 缓冲**，`rlast` 时整行写阵列 | 同上 |
| 回填归位（G1） | 请求侧带 `l2_biu_fill_tag`（= `{bank, 项号}`），busif 原样在数据侧回 `l2_biu_fill_rtag`；回填拍**组合**分发到 `{bank, 项号}` 对应的事务项缓冲（同一拍 `rvalid/rdata/rlast/err`，不寄存） | `mas_backend.md` §7.3.4 |
| 安装 | 整行写 DATA（全掩码）+ TAG 写 `{tag, E}`；随后按 §3 顺序响应 | 同上 |
| 合并 | 同 bank 内同一行的在飞回填由 `S_HOLD` 串行化；跨 bank 由 `line_busy/line_pa` 互查 | A-116 |

- **WB 缺失**（A-103）：直接分配 way 并把该 16 B 合入新行、TAG 置 M。前提是 L1D 的脏行写回
  总是整行 4 个连续 16 B 拍（`rtl/cache/openpif_l1d.sv` 的 `BK_WB` 引擎），中途不读同一行。
- **MESI**：refill 后 `E`；写命中/写分配后 `M`；命中回填给 L1 时 `M→E`、`E→E`、`S→S`
  （A-107：单核无共享者，L1 直接拿到可写状态）。回应状态编码 00=I、01=S、10=E、11=M
  （与 `openpif_l1d.sv` 的 `MSI_*` 一致）。
- **在飞深度（G1 起，取代 A-116）**：
  * 每 bank 一个**事务项数组**（MSHR）：`L2_OST` 项/bank（默认由 `openpif_params_pkg::L2_OST`
    决定，提交 A = 1 = 旧行为；8 路并发档 = 4，2 bank × 4 = 8 笔在飞）；
  * **出队严格按受理序**（`I-L2-RSP-ORDER`）：响应数据的 `it_hd` 项与
    `l2_ciu_rsp_*` 一一对应，因此上游接口**不需要 tag**，`openpif_l2_arb` 的每 bank
    源 FIFO 按受理序回投 hart；
  * 「完成」与「出队」解耦：无响应的完成（NC 写、WB 缺失）只置 `it_done + it_noresp`，
    由**队头**统一释放 —— 任何「非队头释放」都会饿死更早的在飞项（实测死锁）；
  * 同 set 保守阻塞：在飞项所在 set 被占用时新请求等待（TAG/DATA 端口与受害行不冲突）；
  * refill 并发由 `BUSIF` 的读 tag / 行缓冲决定（`mas_backend.md` §7.3.1/§7.3.2），
    L2 侧 `l2_biu_fill_ready` 只表「有空 tag 且有空行缓冲」。

## 6 NC / Device 线性通路

- 请求 `type=2`：`req_wstrb != 0` 为写、`== 0` 为读；窗口 = `req_pa & ~15`（16 B）。
- L2 **不分配**、不查阵列；经 `l2_biu_nc_*` 直送 busif（A-101：`mas_backend.md` §5.7 表未列
  该通路，属接口补充）。
- 读：busif 回 1 拍 `nc_rvalid` + 16 B 数据，L2 用它产生单拍响应（`rsp_last=1`）。
- 写：请求被 busif 受理即完成（无响应）；`wstrb` 逐字节透传到存储器。
- AXI 属性：`AxCACHE=4'b0000`（Device/nGnRnE，A-114）、`AxSIZE=16 B`、`INCR`、`LEN=0`。
  注意 `AxADDR` 是**原始字节地址**（`req_pa`，不做 16 B 对齐），因此下游桥 MUST 服务
  任意 `AxADDR[3:0]`，见 §6.1。

### 6.1 桥的 size/对齐服务矩阵与 SLVERR 条件（`rtl/bus/openpif_axi8_ram_bridge.sv`）

桥把 AXI4 128 bit 从口接到 M1 的 8 B 存储器通道。**任何** `AxSIZE`（1/2/4/8/16 B）
与**任何** `AxADDR` 对齐都必须可服务；只有 AXI 硬约束才回 SLVERR。

窗口定义：`base = AxADDR & ~(size-1)`（AXI 的 size 对齐窗口起点）。因此
`size=16 B` 且地址未对齐时，窗口 = **包含该地址的 16 B 对齐窗口**（16 个字节全有效）——
这正是 `rtl/cache/openpif_l1d.sv` 对 NC 响应做的 `rsp >> pa[3:0]*8` 所要求的。

| `AxSIZE` | 字节数 | 服务 | 每拍 8 B beat | R 通道数据位置 |
|---|---|---|---|---|
| `3'd0` | 1 | ✅ | 1（`base[2:0]+1 ≤ 8`） | `rdata[7:0]`，高位 0 |
| `3'd1` | 2 | ✅ | 1 | `rdata[15:0]`，高位 0 |
| `3'd2` | 4 | ✅ | 1 | `rdata[31:0]`，高位 0 |
| `3'd3` | 8 | ✅ | 1 | `rdata[63:0]`，高位 0 |
| `3'd4` | 16 | ✅ | 2（`base[2:0]+16 > 8`，跨 8 B 边界） | 16 B 对齐窗口全 16 字节 |
| `3'd5`–`3'd7` | 32/64/128 | ❌ SLVERR（code=1） | 0（不碰存储器） | 0 |

| 条件 | 行为 |
|---|---|
| `AxADDR[3:0] ≠ 0`、含 `size` 未对齐（如 `size=2 B` @offset 5） | ✅ 服务（旧判据下是 SLVERR，见下「为什么改」） |
| `AxBURST=INCR`，`AxLEN` 0..15（1～16 拍） | ✅ 服务，拍地址 = `base + n*size` |
| `AxBURST≠INCR`（FIXED/WRAP） | ❌ SLVERR（code=2） |
| 一笔 burst 覆盖区间跨 4 KB | ❌ SLVERR（code=3），不碰存储器 |
| 跨 4 KB 的 **拆分** | 桥不做；由 AXI 主口 `openpif_axi_master` 拆（单测 `tb_openpif_l2` T8 验 2 个 AR） |

- **写**：WSTRB lane k ↔ 字节 `base + k`（`base[2:0]` 决定落哪个 lane/偏移），
  `wstrb=0` 的字节不写；`size` 之外的 lane 即使 WSTRB=1 也不写（`wstrb & size-mask`）。
  跨 8 B 边界时拆成 2 笔 8 B 写（第二笔只带高 8 B 的选通）。
- **响应码来源（不变量，MUST）**：`RRESP`/`BRESP` MUST 取**握手拍锁存**的
  `ar_bad_q`/`aw_bad_q`，NEVER 用当拍 `s_axi_ar*`/`s_axi_aw*` 的组合判据——AXI 允许
  master 在握手后的下一拍就换下一笔地址，用当拍值会让**合法请求**在 R/B 拍上偶发
  SLVERR（Linux boot 现场：`[axi] cyc=31459163 AR addr=0x1001e000 size=4 len=0 burst=1
  bad=0`，8 拍后 L1D 仍拿到 fatal；这也是「同一 UART 读成功 1200+ 次后偶发失败」的
  第二层原因）。**放宽 size/对齐判据时不得改回组合判据**。单测 T9 覆盖
  （`rd_resp_latch_case`/`wr_resp_latch_case`：合法 AR/AW 握手 → 下一拍 master 把
  `Ax*` 换成非法值 → R/B 拍仍 MUST OKAY）；负向自检：把响应码改回组合值 ⇒ T9 FAIL
  （`logs/unit/axi8_bridge/negative_resp_latch.txt`）。
- **响应**：非法请求读按 beats 全 SLVERR 且 `RDATA=0`；写照常吞掉全部 W 拍后回 1 拍
  SLVERR（`WSTRB=0` 的空写语义不变，A-123）。原因码只出现在仿真日志：
  `[openpif_axi8_ram_bridge] {AR,AW} → SLVERR code=N`（1=size>16 B，2=burst≠INCR，3=跨 4 KB）；
  协议侧只有 SLVERR，L2 侧以 `l2_biu_nc_err` 上报 L1D/LSU（`mcause=5` 的来源）。
- **验证**：`verification/tb/unit/tb_openpif_axi8_bridge.sv` + `bash verification/tb/unit/run_axi8_bridge_unit.sh`
  （size×对齐矩阵、跨 8 B、跨 4 KB、部分 WSTRB、非法 size/burst），整链另有
  `verification/tb/unit/tb_openpif_l2.sv`。**负向自检**：把判据改回「只收 16 B 且 16 B 对齐」后，
  该 TB 必 FAIL（229 条，含 `T1-UART: RRESP MUST OKAY (addr=0x1E005 size=1 B)`），
  日志 `logs/unit/axi8_bridge/negative_check.txt`；把响应码改回当拍组合值后
  T9 必 FAIL（3 条，`logs/unit/axi8_bridge/negative_resp_latch.txt`）。
- **为什么改**（A-112 修订）：旧判据把「`size≠16 B` 或 `AxADDR[3:0]≠0`」判成 SLVERR，
  而 NC 通路按原始字节地址发单拍 16 B 请求 ⇒ OpenSBI 读 UART LSR（`lb a5,0(a5)`，
  `PA=0x1001_E005`）拿到 SLVERR → `l1d.bp_err` → `l2_biu_nc_err` → `mcause=5`
  （Linux boot M2 卡点，见 `plan/ongoing/linux_boot_smoke.md` §4.2）。

## 7 CMO

CMO 请求 = `type=3` + `req_wstrb[1:0]` 子操作 + `req_pa` 行地址（A-102）：

| op | 名称 | 动作 | 响应 |
|---|---|---|---|
| 0 | clean | 命中且 `M` → 写回该行，TAG 置 `E`；否则不改 | 1 拍 |
| 1 | invalidate | 命中 → TAG 置 `I`（**不回写**脏数据，A-108） | 1 拍 |
| 2 | clean+invalidate | 命中且 `M` → 写回，TAG 置 `I`；命中非 `M` → 直接置 `I` | 1 拍 |
| 3 | flush-all | 全局引擎遍历 2 bank × 128 set × 16 way（**按 (set,way) 先 bank0 后 bank1**）：`M` 行写回后置 `I`，其余置 `I`；`F_INV` 只改写本拍检查的 bank（§2.2） | 完成后 1 拍 |

- flush-all 期间 `l2_ciu_req_ready = 0`（两个 bank 都被占用），完成后恢复。
- **请求方握手约束**（A-126，两个实现点都已落地）：flush 的 `req_ready` 依赖**另一 bank
  当拍空闲**（`is_flush_in`/`other_idle_in`），会随另一 bank 的写回队列抖动；因此
  请求方 MUST 先把 `type`/`wstrb` 摆好（`valid=0`）、观察 `ready` **连续 3 拍为高**
  再拉 `valid`，否则请求会在 ready 抖动的那一拍被丢弃（core 的 CMO FSM 与 L2 单测的
  `do_cmo` 都用这个 3 拍稳定窗）。单行 CMO 无此限制。
- 请求方还 MUST 先排空 L1D 的写回队列（core：单行操作先做 L1D cacheop 再等
  `l1d_l2_req_vld` 静默 2 拍），否则「先清洗 L1D、再动 L2」的顺序会被写回反超。
  `@spec-ref spec/design/mas_backend.md#63-mesi-事务与监听`（CMO 逐核广播 + 上行 ACE 的多核部分不在 W0）
- 实测耗时：TB 里一次 flush-all ≈ 12 k 拍（128 × 16 × 2 × 约 3 拍/项），见 §10。

## 8 假设清单（A-100 起；全文见 `spec/design/assumptions.md`）

| 编号 | 假设 | 依据 | 影响 | 验证 |
|---|---|---|---|---|
| A-100 | W0 L2 = 256 KB / 16 路 / 64 B，set 数 256，`PA[6]` 分 bank，索引 `PA[13:7]`、tag `PA[39:14]` | `cache_mmu.md` §2 + `mas_backend.md` §5.2 推导 | 容量、命中 | `AC-L2-01` 等价检查（TB T1/T2） |
| A-101 | L2↔BUSIF 增加 NC 线性通路 `l2_biu_nc_*`（§5.7 表未列） | NC 需要出口而 §7.8 只有 fill/wb；不建直连总线 | 接口 | TB T3 |
| A-102 | CMO 子操作编码在 `req_wstrb[1:0]`；`type=3` | 手册/RTL 未定义 L2 侧 CMO 请求编码 | CMO 语义 | TB T4 |
| A-103 | WB 缺失直接分配（不先 refill） | L1D 整行 4×16 B 连续写回 | 写路径 | TB T2 |
| A-104 | ~~W0 不实现 L2 ECC~~ → **已由 T-B03-1 关闭（2026-11-14）**：S1–S4 落地，`L2_ECC_EN` 默认 0（=1 时真实编解码 + 事件上报） | `sram_list.md` SRAM-05/06 的 ECC 位宽已用上；默认档不变 | 错误上报 | `verification/tb/unit/tb_openpif_l2_ecc.sv` 四档 |
| A-105 | W0 单核：无 snoop filter、无 MESI 目录、无旁路网；CIU 的 snoop 通道空闲 | `CORE_NUM=1` | 一致性 | §11/§12 说明 |
| A-106 | `MCCR2[0] = PAE`；`MLLWP[(w/2)*8+PID]` 选 way；请求 `pid==0` 时用 `MLLCPID` | `mas_backend.md` §5.5 只给字段名 | partition | 未测（W1） |
| A-107 | 回填给 L1 的 MESI：`M/E→E`、`S→S` | 单核独占 | L1 可写性 | TB T1（state=E） |
| A-108 | `invalidate` 不回写脏行 | `cbo.inval` 语义 | 数据丢失风险由软件承担 | TB T4 |
| A-109 | refill 增加 `l2_biu_fill_rvalid`（§5.7 表无 valid） | 无 valid 无法区分「未到」与「数据为 0」 | 接口 | TB T5 背压 |
| A-110 | 阵列 way-parallel（16 路同拍读）+ 每 way 一整行 SRAM；DIRTY 并入 MESI | SRAM-06 的 micro-block 在行为级等价 | 面积/延迟 | lint + TB |
| A-111 | busif/AXI 与 L2 同频（1:1）；1:N 留 M4 CDC | `mas_backend.md` §7.1 允许 1:1…1:8 | 时序 | TB |
| A-112 | 桥服务**任意** `AxSIZE`(1/2/4/8/16 B) 与任意 `AxADDR` 对齐（按字节选通/零扩展），只对 AXI 硬约束回 SLVERR：`AxSIZE>16 B`、`AxBURST≠INCR`、一笔 burst 跨 4 KB；跨 4 KB 的拆分由 AXI 主口做（§6.1，2026-11-13 修订：旧判据「只收 16 B 且 16 B 对齐」是 Linux boot M2 卡点） | M1 8 B 通道能力 | TB 环境 | lint + `tb_openpif_axi8_bridge` |
| A-113 | AXI 主口读槽 `N_RD=2`、每槽 FIFO 4 拍；`rready` 保守（所有在飞槽有空位才拉高） | `mas_backend.md` §7.3 的 42 信用在 W0 大幅缩水 | 带宽 | TB T8 |
| A-114 | NC 事务 `AxCACHE=4'b0000`，cacheable 用 `4'b1111` | `mas_backend.md` §7.4 | 属性 | TB T3 |
| A-115 | CIU 的 L1I 端口命名 `l1i_ciu_*`（§6.6 只列 L1D） | L1I 必须接入 L2 | 接口 | TB T7 |
| A-116 | 在飞深度：每 bank 1 笔、全局 1 refill / 1 wb / 1 NC | §5.8 的 MSHR 8 留 W1 | 带宽 | TB |
| A-117 | 替换 = tree-PLRU（手册 §5.1 写 FIFO） | 命中率 | 替换顺序 | TB T2 |
| A-118 | 复位后硬件 invalidate = 128 拍逐 set 清 TAG；不支持 `pad_cpu_l2cache_init_disable` | `sram_list.md` SRAM-05「无复位端，复位后自动 invalidate」 | 复位时序 | TB T0/T6 |
| A-119 | L1 侧响应无 ready，`rsp_ready` 恒 1，响应拍连续 | `openpif_l1d.sv`/`openpif_l1i.sv` 的等待态消费 | 接口 | TB 全用例 |
| A-120 | PF 与 FILL 同样回 4 拍；PTW/保留 type 走 NC 单拍 | 与 `openpif_l2_ifill` 的最小 L2 行为一致 | 接口 | TB T7 |
| A-121 | verification 观测窗口 `[0x8000_1000, 0x8000_3000)`（`openpif_params_pkg::TEST_OBS_BASE/END`）是 **NC（可访问但不可缓存）** 窗口：LSU 对该窗口置 `l1d_req_bypass` → L1D 旁路队列 → L2 `l2_biu_nc_*` → AXI → 8 B 桥直达存储器 | 裸机 harness 只能观察存储器；写回式 cache 会让 signature/tohost 不可见 | 窗口内 store/load 不走 cache（数据区行为不变，写回/写分配策略不被改写） | 9 个 directed + lockstep + DC link |
| A-122 | 唯一存储器通路：取指与数据共用「AXI 主口 → 8 B 桥 → dmem」；`o_imem_*` 恒 0、`i_imem_*` 不消费 | harness 只提供一条 8 B 通道，imem/dmem 后端是同一块 RAM | 顶层端口形态（M4 再拆双桥） | 9 个 directed |
| A-123 | harness 忽略 `WSTRB=0` 的 8 B 写；退休 trace 在 tohost 命中时截断到最后一笔 store | 桥对未选通 lane 发空写；M3-L2 后 tohost 写晚于 store 退休 | 仅 TB（判据不变） | lockstep MATCH |
| A-124 | **不采用**「CIU↔L2 之间注入 CMO 单行 clean 让写回写穿到存储器」的方案（原型已实现并跑通，因把仿真专用的强制 clean 写进可综合路径而撤回） | 写回式 L2 在真机上不会因软件 store 就写存储器；把可见性交给 A-121 的 NC 窗口，cache 策略保持原样 | —（方案记录，避免重复设计） | mas_l2.md §9.3 记录取舍 |
| A-125 | L2 阵列宏化在综合/PD 侧完成：RTL 只保留行为模型＋每阵列 `(* blackbox *)` 端口壳，DC/PD 把壳映射到工艺库宏（RTL 不引入 `IMPL_MACRO` 参数）；TAG 合并为每 bank 1 片 128×448（SRAM-MAP-03），**同一拍只允许写一个 way 字段** | 16 路同索引并行读天然适合合并；单 way 写是既有 FSM 的不变量；宏替换留在流程侧可避免仿真/综合双源 | 读延迟仍 1 拍（§3 不变）；宏数 160 → 136，面积 −290 338 µm² | L2 单测 beh 路径 + `sram_inventory.json` 宏面积核算；`ifndef SYNTHESIS` 护栏 |

## 9 接线落地（`rtl/core/openpif_core.sv` 已替换最小 L2 shim）

状态：**已落地并回归通过**。本节是原「接线草案」的验收回填；与草案的差异见 §9.2，
**没有任何仿真专用逻辑进入可综合路径**（见 §9.3）。

### 9.1 结构（as built）

```
openpif_l1i ─┐  l1i_l2_*(=l1i_ciu_*)   ┌────────────┐            ┌───────────────┐
           ├───────────────────────►│ openpif_ciu  │──l2_req_*─►│  openpif_l2     │
openpif_l1d ─┘  l1d_l2_*(=l1d_ciu_*)   │(单核直通)   │◄─l2_rsp_*──│ 256K/16w/64B  │
                                     └────────────┘            └───────┬───────┘
                                                       l2_biu_*（fill/wb/nc）│
                                                       ┌───────────────▼─────────┐
                                                       │ openpif_busif (+axi_master)│
                                                       └───────────────┬─────────┘
                                                          AXI4 128 bit │
                                                       ┌───────────────▼─────────┐
                                                       │ openpif_axi8_ram_bridge   │
                                                       └───────────────┬─────────┘
                                              M1 8 B 通道（harness 的 dmem）│
```

实例（全部在 `openpif_core.sv` 内直接例化，无中间胶合模块）：

| 实例 | 模块 | 文件 |
|---|---|---|
| `u_ciu` | `openpif_ciu` | `rtl/ciu/openpif_ciu.sv` |
| `u_l2` | `openpif_l2` | `rtl/l2/openpif_l2.sv` |
| `u_busif` | `openpif_busif`（内含 `openpif_axi_master`） | `rtl/bus/openpif_busif.sv` |
| `u_axi8` | `openpif_axi8_ram_bridge` | `rtl/bus/openpif_axi8_ram_bridge.sv` |

端口接线要点：

1. **L1D 侧**：CIU 的 `l1d_ciu_*` 与 `openpif_l1d` 的 `l1d_l2_*` 同名同宽（2 bank / 6 bit type /
   256 bit wdata / 32 bit wstrb / 256 bit rdata / `rsp_last` / `rsp_state` / `rsp_err`），
   直接一一对接，**零适配**。
2. **L1I 侧**：`openpif_l1i` 的 `l1i_l2_req_{vld,rdy,pa,op}` + `l1i_l2_refill_*` 接 CIU 的
   `l1i_ciu_*`（A-115）。`op`→L2 `type` 的映射在 CIU 内部完成（`0→FILL`、`2→NC`、
   其它→`PF`），`core` 侧不做转换。
3. **CIU 的 L2 口直连 `openpif_l2`**（无中间模块），`l2_ciu_req_pid` 连 0。
4. **`o_imem_*` 恒 0、`i_imem_*` 不消费**（A-122）：整条链只有一个 AXI 主口；取指与数据
   共用 8 B 通道（harness 的 imem/dmem 后端是同一块 RAM）。`o_imem_*` 保留端口形态，
   `i_imem_*` 用局部 `lint_off UNUSEDSIGNAL` 标注理由。
5. **CSR**：`csr_l2_mccr2/mllwp/mllcpid` 本波接常量 0（PAE=0 → 全 16 路可用；A-106 的
   partition 字段留 W1）；`l2_csr_irq_ecc` 由阵列 ECC 驱动（T-B03-1，见 §12）。
6. **监听/DVM**：CIU 的 `l1d_ciu_snoop_*`/`ciu_snoop_*`/`ciu_dvm_*` 输出保持空接、
   输入接常量（`csr_ciu_smpen=1`、`ciu_snoop_req_vld=0`）。`openpif_l1d`/`openpif_l1i` 的
   snoop/DVM 端口仍是原 tied-off，未改动（A-105：W0 无监听源）。
7. **8 B 通道**：`u_axi8` 的 `o_mem_*`/`i_mem_*` 直接驱动 `openpif_core` 的
   `o_dmem_*`/`i_dmem_*`（harness 契约不变：单 outstanding、读响应固定 1 拍后回）。

### 9.2 与草案（v0.1.0）的差异

| # | 草案 | 实际落地 | 原因 |
|---|---|---|---|
| D-1 | 未提观测窗口 | **NC 观测窗口**（A-121）：`openpif_params_pkg::TEST_OBS_BASE/END` + `openpif_core_defs_pkg::openpif_pma_nc()`，LSU 对该窗口强制旁路 | 写回式 L1D/L2 不会因软件 store 就更新存储器，而裸机 harness 只看存储器（§9.3） |
| D-2 | `l1i_l2_req_op` 在 core 内映射 0/1/2→0/4/2 | 映射在 CIU 内部 | CIU 已实现；core 直连 `l1i_ciu_req_op` |
| D-3 | 未提 harness 侧改动 | harness 两处改动（§9.4） | 桥对未选通 lane 发空写；tohost 写晚于 store 退休 |
| D-4 | snoop/DVM “可直连” | 保持常量/空接 | W0 无源，避免改动 L1D/L1I 的 tied-off 端口 |
| D-5 | shim 文件“最后一次回归通过再 mv” | 已 `mv temp/deleted/`（§9.5） | 回归通过后按纪律清理 |

### 9.3 A-121：NC 观测窗口（本波新增，唯一的架构侧取舍）

**问题**：`openpif_lsu_m3` 在每笔 **cacheable** store 之后发一次「按 PA 单行 clean」
（`cacheop op=3`），把脏行送到 L1D 的写回缓冲。没有 L2 时这 4 拍 × 16 B 的写回直接落到
存储器通道，signature/tohost 因此可见；换上真实 L2 后这些拍只落在 **L2 阵列**里，而
`verification/tb/harness` 只能观察存储器 → signature 读回 0、tohost 永远不出现（用例挂到 max-cycles）。
同理，像 m3_mem T6 / m3_cov C2 那样「cacheable 写一个页，再用 NC 别名读同一个 PA」的
检查也会读到旧值。

**做法（架构侧，不碰 cache 策略）**：把这些「环境要观察」的地址定义成一个 **NC
（uncached but accessible）窗口**，而不是去改造 cache 的写回行为：

- `rtl/common/openpif_params_pkg.sv`：`TEST_OBS_BASE = 40'h00_8000_1000`、
  `TEST_OBS_END = 40'h00_8000_3000`（sig 0x1000-0x107F、m2_trap_su 的 trap 向量
  0x1800/0x1900、tohost 0x2000 / fromhost 0x2008）。
- `rtl/core/pkg/openpif_core_defs_pkg.sv`：`openpif_pma_nc(pa)`（与 `openpif_pma_so()` 的
  8 段属性正交：SO 段仍前置拦截为 access fault）。
- `rtl/core/openpif_lsu_m3.sv`：`l1d_req_bypass = (pbmt != 0) || openpif_pma_nc(pa)`；
  窗口内的 store 不再触发单行 clean（它本来就直写存储器）。
- 通路：L1D 旁路队列（`bp_*`）→ `type=2` → L2 的 `l2_biu_nc_*` 线性通路 → AXI → 8 B 桥。
  L1D/L2 **都不分配**该窗口的行，因此窗口内读写始终一致，且数据区仍走完整的
  写回/写分配/替换路径（m3_mem 的 cache 测试从 `0x8000_3000` 起，不受影响）。

窗口地址是**存储器映射的属性**（等价于真机的 device/uncached 窗口），不含任何
「if 仿真」分支；DC link 的网表与 `mas_backend.md`/`cache_mmu.md` 的写回设计一致。

**被否决的方案（A-124，记录以备复查）**：在 CIU↔L2 之间插一个模块，每看到一行 4 拍
写回就给该行补一笔 L2 CMO clean，把数据写穿到存储器。原型跑通了 9/9 用例与 lockstep，
但 review 指出它把「仿真专用的强制 clean」写进了可综合路径（等价于对每笔 store 强制
写穿），也改变了 L2 的写回/背靠背写回行为，故整体撤回（模块与 core 内例化已删除）。

**同一方案顺带暴露的上游缺陷**：给 L2 多加一次 CMO clean 会把每笔 store 的写回组拉长到
≥21 拍，超过 LSU 的 `store→clean` 间隔（≈16 拍），于是 `openpif_l1d` 的 WBUF 里会出现同一行
的 2 份快照；而 WBUF 按「最小 entry 号」出队、「最小空闲号」分配，低号 entry 提前释放后
重分配会让旧快照后写、覆盖新数据（`m1_csr_trap` 签名尾部归零）。撤回胶合后写回组回到
≤12 拍：实测 `m3_mem`（新增 T0 后 store 最密集）与 `m3_cov` 全程 L1D WBUF **同时最多
1 项有效、0 拍出现同址两份快照**，directed 用例不再触发。

**已修（2026-11-13，§11 L2-U-07 关闭）**：`openpif_l1d` 的 WBUF 分配改为「同址快照合并」
—— 同一行（PA[39:6]）已有快照且不在出队中就直接复用该 entry（旧快照被新快照整行覆盖），
正在出队的 entry 不覆写（同 bank 串行出队 ⇒ 旧快照先落盘）；因此「新快照落低号 entry」
这一反转条件在结构上不再成立。回归分两层：
- 单元级（确定性）：`tb_openpif_l1d` **T14** 用 L2 慢写通道（`wb_gap_k` 每接受一拍 WB 停
  12 拍 → 写回组 3 拍/beat 拉长到 15 拍/beat）构造「3 份 pending + 新快照落最低空号」，
  断言落盘内容为新值；修前 FAIL（`x_snapshots=2`、落盘 chunk0 = 旧值）、修后 PASS。
- 端到端（语义检查）：`verification/testcases/directed/m3_wbuf` 两笔同线不同偏移 + 中间一次 L2 miss，
  把被测行挤出 L1D 后回填读 L2 副本，逐轮比对 A/B 并从 signature 复核。
  实测该用例在**修前也 PASS**：`WBALLOC/WBMAX` 探针显示整机 WBUF 同时有效项**恒 ≤1**
  （LSU 的 store→clean ≈35–103 拍 ≫ 写回组 ≈12 拍），即该缺陷在本核的 LSU 时序下不可达 ——
  §9.3 的「余量而非保证」结论得到确认；端到端用例因此定位为「语义 + 防退化」，
  真正的复现判据是单元级 T14。

### 9.4 Harness 侧改动（`verification/tb/harness/openpif_sim_main.cpp`）

| 项 | 改动 | 原因 |
|---|---|---|
| tohost 写监控 | 只认 `wstrb != 0` 的写事务 | `openpif_axi8_ram_bridge` 把 AXI 16 B 写拆成两个 8 B lane，**未选通的 lane 也发一拍 WSTRB=0 的空写**（原 shim 直接跳过未选通 lane）。`sd x,8(TOHOST)`（m3_cov 的预热 store，故意不落在 tohost 的 8 B 窗口）因此会在 0x2000 产生一拍空写；空写不改任何字节、语义上不是一次写，MUST 忽略，否则被误判成 `tohost=0` |
| 退休 trace 收尾 | tohost 命中时**截断到最后一笔 store 记录**（opcode `0b0100011`），取消旧的「多跑 1 条 retire」drain | ISS 在 tohost store **执行时**停止；RTL 的 tohost 写要经 LSU→L2 的 NC 通路→AXI→桥才出现在存储器上（store 退休之后），期间 RTL 已多退休若干退出自跳指令 → 旧 drain 只能靠“恰好赶上”，实测 m3_mem/m3_cov 各多出 1–3 条 |

顶层端口契约（`o_dmem_*`/`i_dmem_*`）**未变**：`o_imem_*` 恒 0、`i_imem_*` 仍由 harness
驱动但 DUT 不再消费。

**testcase 侧（A-121 的连带）**：`m3_mem` T6 与 `m3_cov` C0/C2/C8 里，NC 页的初值原先用
cacheable store 写、再用 NC 别名读，隐含「cacheable 写会立刻到存储器」——这在没有软件
clean 的写回式 cache 上不成立。两处初值改为**经 NC 别名写**（写回式 cache 下 NC 窗口与
NC 页都只看存储器），其它检查（同 set 冲突、非恒等映射、A/D 置位、页错误、Device 区）
一律不变，cache 行为测试没有削弱；ISS 的 `expected.txt` 逐字不变（ISS 无 cache 模型）。

### 9.5 停用的旧文件

已 `mv temp/deleted/`（禁止 `rm`）。`rtl/` 的编译/lint 文件表由本地流程脚本 `rtl_sim.sh` /
`rtl_lint.sh`（）自动列举；DC 流程侧 filelist `openpif_rtl.f`（工作区配置，）
已同步（删 4 个 shim、加 `rtl/bus`(3)、`rtl/ciu`(1)、`rtl/l2`(1)）。

| 文件 | 说明 |
|---|---|
| `rtl/core/openpif_core_l2_shim.sv` | 最小 L2（ifill + dbank + arb 的包装） |
| `rtl/core/openpif_l2_ifill.sv` | 取指 8 B 通道引擎 |
| `rtl/core/openpif_l2_dbank.sv` | 数据 bank 8 B 通道引擎 |
| `rtl/core/openpif_mem_port_arb.sv` | 双 bank 8 B 通道仲裁 |
| `rtl/core/openpif_l2_cmo_clean.sv` | A-124 的被否决方案（本波内建成又撤回，文件已退役） |

### 9.6 遗留 UNKNOWN（本波新增）

- **L2-U-07（已关闭，2026-11-13）**：`openpif_l1d` 的 WBUF 同址多快照出队顺序（§9.3 末段）。
  修法 = 分配时「同址快照合并」（同线快照复用 entry；正在出队的 entry 不覆写，靠同 bank
  串行出队保序）+ 同拍 evict commit/cacheop clean 不再争同一空号。回归：单元级 T14
  （确定性，修前 FAIL）+ `m3_wbuf`（端到端语义/防退化）。端到端口径实测不可达
  （WBUF 同时有效项 ≤1），故不设端到端失败判据。
- **L2-U-08**：NC 观测窗口是验证环境口径（A-121）。真机 SoC 集成时该窗口应换成
  device/uncached 段或由调试模块提供，`TEST_OBS_BASE/END` 需要随存储器映射复核。
- **L2-U-09**：`o_imem_*`/`i_imem_*` 已成遗留端口形态（A-122）。M4 SoC 集成若需要独立取指
  通路，应在 AXI 侧加地址译码 + 第二个桥，而不是恢复 imem 8 B 通道。

## 10 验证

> 本节的验证命令一律需在**完整工作区**执行：其中的 `rtl_lint.sh`、`rtl_sim.sh`、`regress.sh`、`lockstep_case.sh`、`rtl_coverage.sh` 属本地流程工具/脚本（），`pdflow` 属 vendored PD 流程脚本（）；快照内只记命令语义与结果数值。

### 10.1 已执行

| 项 | 命令 | 结果 |
|---|---|---|
| 全量 lint | `bash rtl_lint.sh --path rtl` | `warnings=0 errors=0`（30 文件，Verilator 5.050） |
| L2 单元测试 | `bash verification/tb/unit/run_l2_unit.sh` | `RESULT PASS: tb_openpif_l2 (14598 cycles)` |

单元测试覆盖（`verification/tb/unit/tb_openpif_l2.sv`，整条链路 CIU→L2→BUSIF→AXI→桥→8 B 存储器）：

| 用例 | 覆盖点 | 关键断言 |
|---|---|---|
| T0 | 复位 + 硬件 invalidate | 清扫 ≥100 拍；无伪造响应 |
| T1 | 缺失/回填/命中、关键字优先 | 回填数据 == 存储器；命中不访存；`state=E` |
| T2 | 写回 + 16 路替换 + 驱逐写回 | 16 行全脏 → 第 17 行驱逐后 16 行中恰 1 行写回，且就是缺失的那行；其余 15 行仍驻留 |
| T3 | NC 读窗口 / 字节掩码写 / 不分配 | 读回窗口 == 存储器；写只改选中字节；随后 FILL 仍缺失 |
| T4 | CMO clean / invalidate / clean+inval / flush-all | clean 写回且行保留；invalidate 行失效；flush-all 两条脏行都写回且全体失效 |
| T5 | 存储器背压 | stall 期间 20 拍无响应且 `req_rdy=0`；恢复后数据正确 |
| T6 | 复位后 | 复位前驻留的行复位后缺失且数据正确 |
| T7 | L1I 通路 | 整行回填关键字优先；PF 也回 4 拍；BYP 单拍 16 B |
| T8 | 4 KB 边界拆分 | 跨 4 KB 的 4 拍读拆成 2 个 AR，数据按序拼回 |

### 10.1.1 集成回归（`rtl/core` 已换成 CIU+L2+BUSIF+AXI+桥，2026-11-13）

| 项 | 命令 | 结果 |
|---|---|---|
| lint | `bash rtl_lint.sh --path rtl` | `warnings=0 errors=0`（26 文件，5 个退役文件已移出） |
| directed 回归 | `bash regress.sh --jobs 4` | **9/9 PASS + signature MATCH**：m1_boot 1685 / m1_csr_trap 775 / m2_fp 1283 / m2_nanbox 933 / m2_trap_su 2071 / m3_cov 8351 / m3_fault 2382 / m3_mem 6265 / m3_xt 7822 |
| lockstep | `bash lockstep_case.sh m3_mem` | MATCH：595 条逐条一致（ignore-trap 丢弃 6 条） |
| lockstep | `bash lockstep_case.sh m3_cov` | MATCH：761 条逐条一致（ignore-trap 丢弃 18 条） |
| L2 单元测试 | `bash verification/tb/unit/run_l2_unit.sh` | `PASS`（CIU→L2→BUSIF→AXI→桥 整链，14598 拍） |
| 覆盖率 | `bash rtl_coverage.sh` | TOTAL line **88.40%**（2141/2422），E-4 门限 85% PASS；**覆盖行数 1971→2141（+170）**，比例 91.08%→88.40% 的下降全在分母侧，归因见下 |
| DC link | `pdflow run synth --mode link` | **analyze/elaborate/link/read_sdc 0 Error**（`link_test.log` 末尾 `LINK TEST: PASS`，analyze/elaborate/link 报告均无 Error 行；`openpif_rtl.f` 已同步：删 4 个 shim、加 bus(3)/ciu(1)/l2(1)） |

**覆盖率口径说明（比例下降 = 分母变大 + W0 构造性不可达，不是回归）**

1. 接线前 91.08%（1971/2164）：`rtl/l2`/`rtl/bus`/`rtl/ciu` **没有被例化**，Verilator 不插
   point；接线后这三块进入 elaborate，分母 +258 行、覆盖行 +170 行 → 88.40%。
2. `rtl/l2` 的 81 行未覆盖**在集成口径下不可达**：`type=3`（CMO clean/inval/clean+inval/
   flush-all）与 flush 引擎（`F_*` 状态、`S_CMO_W`、`f_wb_*` 端口复用）只有 CMO 请求方
   才能触发，而 W0 的 CIU/L1D 都不发 `type=3`（L1D 的 `cacheop` 在本地完成）；
   这些行的功能覆盖由 L2 单元 TB 的 T4（CMO clean/inval/clean+inval/flush-all）承担。
3. 其余未覆盖行是 W0 不可构造的模式：`MCCR2` latency/setup 档位与 2 分频、`MLLWP`
   partition 掩码、ECC 注入、snoop、主动预取、`AC-L2-02` 同拍双请求（§10.2）。
4. 已补一处可达但原先未构造的路径：`m3_mem` 新增 T0「17 行同 set 冲突」，强制 L2 驱逐
   **脏**受害者（L2 的 `S_WBST` 写回 + busif 写回引擎），随后逐行读回校验；该步让
   `rtl/bus` 76 行中覆盖 67→71 行、`rtl/l2` +2 行（+6 行覆盖）。

### 10.1.2 SRAM-MAP-03（TAG 合并）+ 宏化（2026-11-13）

| 项 | 命令 | 结果 |
|---|---|---|
| L2 单测（BEH 路径，TAG 已合并） | `bash verification/tb/unit/run_l2_unit.sh` | `RESULT PASS: tb_openpif_l2 (14598 cycles)`（T0–T8 全过） |
| L2 单测（**MACRO 路径**） | `IMPL_MACRO=1 bash verification/tb/unit/run_l2_unit.sh`（= `+define+OPENPIF_RAM_MACRO=1` + `verification/tb/unit/sram_macro_cells_beh.sv` 宏单元替身，本机无站点 `.v`） | `PASS 14598 cycles`，与 BEH **逐拍相同** → 合并 TAG 不增加拍数；`+macrodump` 实测 **136 个宏实例**（`u_tag` 8 + `u_dat` 128），全 `D=128` |
| RTL lint | `bash rtl_lint.sh --path rtl` | `warnings=0 errors=0`（26 文件，top = `openpif_core`） |
| directed 回归 | `bash regress.sh --jobs 4` | **9/9 PASS + signature MATCH**：m1_boot 1687 / m1_csr_trap 775 / m2_fp 1287 / m2_nanbox 943 / m2_trap_su 2071 / m3_cov 8401 / m3_fault 2396 / m3_mem 6321 / m3_xt 7880 |
| 行覆盖率（`rtl/l2` 文件） | `bash rtl_coverage.sh` | 115/194 = 59.28% → **131/209 = 62.68%**，未覆盖行 79 → **78**（新增的合并逻辑全部被执行；`ifndef SYNTHESIS` 护栏用 `coverage_off` 排除）。全芯片 TOTAL 的同轮对比受 L1 轨并发改动干扰，明细与隔离方法见 `设计计划文档 sram_map（）` §7 |

### 10.1.3 桥的 size/对齐放宽 + 响应码锁存（2026-11-13，Linux boot M2 卡点）

| 项 | 命令 | 结果 |
|---|---|---|
| 桥单元测试（**新增** `verification/tb/unit/tb_openpif_axi8_bridge.sv`） | `bash verification/tb/unit/run_axi8_bridge_unit.sh` | `RESULT PASS`（T1 size×对齐 5×6 矩阵、T2 多拍、T3 跨 8 B、T4 跨 4 KB + 贴边、T5 size>16 B、T6 burst≠INCR、T7 写矩阵 + 部分 WSTRB、T8 非法写、**T9 响应码取握手拍锁存**） |
| 负向自检①：旧判据（只收 16 B 且 16 B 对齐） | 同上（回退 RTL） | FAIL **229** 条（`logs/unit/axi8_bridge/negative_check.txt`）；UART LSR 那笔 `size=1 B @0x1E005` 即 SLVERR |
| 负向自检②：`rresp/bresp` 改回当拍组合值 | 同上（只回退响应码） | T9 FAIL **3** 条（`logs/unit/axi8_bridge/negative_resp_latch.txt`） |
| L2 整链单测（BEH / MACRO） | `bash verification/tb/unit/run_l2_unit.sh`、`IMPL_MACRO=1 …` | 两条路径均 `RESULT PASS: tb_openpif_l2` |
| lint | `utils/rtl_lint.sh --path rtl` | `warnings=0 errors=0` |
| VCS | `utils/regress.sh --sim vcs --case m1_boot --case m3_mem` | `m1_boot` PASS 1687 + MATCH、`m3_mem` PASS 6335 + MATCH |
| VCS 编译 | `utils/rtl_vcs_compile.sh` | `exit=0` |
| directed 回归（桥相关项） | `utils/regress.sh --jobs 2` | `m1_boot` 1687 / `m3_mem` 6335 / `m3_l2_cov` 50230 / `m3_cmo` 79492 / `m3_cov` 8405 / `m3_mem`/`m3_l2_cov2` 等 **28/34 PASS + MATCH**；剩 `m2_bf16`、`m3_xt*` 共 6 例在本轮**无法 build**（`rtl/core/openpif_core.sv:3699` 引用未定义变量 `mem_xt_idx_ia_q`，属并行的 prefetch 波次在改 `rtl/core`），与桥无关 |

未覆盖（转到后续）：`AxSIZE<16 B` 且 `AxLEN>0` 的**多拍**组合在整链里没有真实触发方
（AXI 主口只发 `LEN=0` 单拍 NC 与 `LEN=3` 的 16 B 突发），目前只有桥单测 T2 的 `size=4/len=3`
一条构造；`AxID` 多笔 outstanding 仍为 1（A-113/A-116 口径不变）。

### 10.1.4 C2-2 共享 L2（严格 inclusive + 单一致性点，2026-11-13）

C2-2 把「每核一个私有 L2、存储器为一致性点」改成「4 核共享 1 个 L2、L2 为唯一一致性点」
（`plan/m4_plan.md §5.5.2`）。L2 侧的改动只有**记账与反标**，替换/写回策略语义不变：

| 项 | 实现 |
|---|---|
| 参数 | `openpif_l2 #(.INCL_EN(...))`，默认 `0`（= 逐拍不变，单核/私有形态）；共享形态由 `openpif_cluster #(.SHARED_L2(1))` 显式给 `1` |
| 反标端口 | `l2_inc_evict_vld[1:0]` / `l2_inc_evict_pa[2*PAW-1:0]` / `l2_inc_evict_dirty[1:0]` / `l2_inc_evict_ack[1:0]`（**每 bank 一条独立通道**，两 bank 可同时停在反标里互不干扰） |
| 触发点 | 两条缺失分配路径（FILL/PF 与 WB 的写分配）：算出原目标状态 `nst` 后，若 `INCL_EN && victim 有效` → 记录 `inc_pa/inc_dirty/inc_nxt_st` 并进新状态 `S_INCD(12)`，否则直接进 `nst` |
| 完成 | `S_INCD`：`if (!INCL_EN || l2_inc_evict_ack[b]) st <= inc_nxt_st;` —— 反标必须在**新行落盘之前**完成（严格 inclusive 的分发顺序） |
| 语义 | 反标 = 通知序列器 `openpif_coh_l2` 对**该受害行的持有者**广播失效；`dirty` 位让序列器知道存储器已有新值（本实现 L2 写回走自身 WB 通道，反标只是「不再有人持有」） |
| `INCL_EN=0` | 端口恒 0，`S_INCD` 不可达，逐拍行为与 C2-1 完全一致（这是 `SHARED_L2=0` 回退路径的保证） |

**同时修掉一个真实 RTL 缺陷（refill 令牌双授予）**：
`assign fill_acc = l2_biu_fill_req && l2_biu_fill_ready;` 少了 `&& !fill_own_vld`。
`l2_biu_fill_ready` 只表示下游**当前能收请求**，不是「通道空闲」；两个 bank 同时缺失时，
第二笔的 refill 令牌会在第一笔的**末拍同拍**被授予，覆盖 `fill_own/fill_own_vld`，
旧 bank 的 `rlast` 被吞、`fill_go[旧 bank]` 永不清 ⇒ 该 bank 卡死 `S_FILL`。
复现：`verification/tb/unit/tb_openpif_coh_l2.sv` T1（两 hart 同时取同 bank 的两行）；修前 hang，修后 PASS。

**验证（本波）**

| 项 | 命令 | 结果 |
|---|---|---|
| 共享 L2 + 序列器单元 | `bash verification/tb/unit/run_coh_l2_unit.sh` | `RESULT PASS checks=15`（T1a..T7b：同 bank 双缺失、写前失效按 presence 精确发 snoop、inclusive 反标 + ack 后恢复、跨核清保留、DVM 广播/1 拍 ack/`BROAD_DIS` 门控、写者冻结到广播完成） |
| 故障注入自检 | `bash verification/tb/unit/run_coh_l2_unit.sh --negative` | 3/3 注入（`no_snoop_ack` / `no_dvm_done` / `no_evict_ack`）全部变红 |
| 旧路径不退化 | `bash utils/unit_all.sh --only coh,coh_l2 --jobs 2` | 两者 PASS |

### 10.2 未覆盖（W1 及以上）

- `AC-L2-02` 双请求同拍并行（W0 每 bank 一台引擎，可并行但 TB 未构造同拍双请求）。
- `AC-L2-03/04` `MCCR2` latency/setup 档位与 2 分频时钟（W0 固定 latency=1）。
- `AC-L2-05/06` partition 掩码（`MCCR2.PAE`/`MLLWP` 端口已就绪，TB 只接 0）。
- `AC-L2-08` ECC 注入与 `MCER2`（A-104）→ **T-B03-1 已实现**，证据见 §12.5。
- `AC-L2-09` 预取条数（`IPRF`）：W0 只实现「PF 请求回填」，不主动发预取。
- `AC-L2-10` snoop filter（A-105）。
- AXI outstanding > 2、写 outstanding、1:N 时钟比（A-111/A-113）。

**CMO 覆盖状态（2026-11-13，决策 1-02 闭环）**

| 项 | 变更前 | 变更后 |
|---|---|---|
| CMO 请求方 | 无（W0 的 CIU/L1D 都不发 `type=3`）→ flush 引擎与 `S_CMO_*` 在集成口径不可达 | core 的 XThead CMO 6 条经 CIU 的 L1D 口发 `type=3`（A-126），`verification/testcases/directed/m3_cmo` 覆盖 4 个子操作 |
| 4 个子操作 | 只有 L2 单元 TB T4 覆盖 | directed（`m3_cmo`）+ 单元 TB T4（另加「两 bank 各有脏行」的跨 bank 回归）双覆盖 |
| `rtl/l2` 行覆盖率 | 124 / 202 = 61.39%（81 行不可达） | **191 / 202 = 94.55%**（13 用例合并；**`m3_cmo` 单用例即 173/202 = 85.64%**）。只剩 11 行：466（partition way 掩码的非全掩码路径，`PAE=0` 不可达）、537-541/625/651（`S_HOLD`：两 bank 同拍请求同一行，W0 单核未构造）、747（`WR_ALLOC`：WB 缺失驱逐脏受害者）、816/961（两个 FSM 的 `default`）。|

## 11 UNKNOWN 与后续

| 编号 | UNKNOWN | 现状 | 下一步 |
|---|---|---|---|
| L2-U-01 | `MCCR2` 的 `PAE/ECC_EN` 精确位序 | 只用到 bit0=PAE（A-106） | 与 `spec/ip/csr.md` 的 `MCCR2` 字段表对齐 |
| L2-U-02 | `MLLWP` 的 group↔way 映射（手册未写 16 way ÷ 8 group） | 2 way/group（A-35） | 手册补页或实测 |
| L2-U-03 | L2 侧 CMO 请求编码 | A-102 自定 | L1D 实现 cacheop 时统一 |
| L2-U-04 | refill 关键字顺序的第二种定义（32 B 优先 vs 16 B 优先） | 16 B 块优先（与 L1 现有引擎一致） | `AC-L2-02` 时复核 |
| L2-U-05 | `pad_cpu_l2cache_init_disable` | 未实现（A-118） | 顶层集成时加 |
| L2-U-06 | LR/SC 全局监视器归属 | **已闭环（2026-11-13，C2-2）**：监视器在 cluster 的 `openpif_coh_l2`（行粒度 `PA[PAW-1:6]`），LSU 的 `o_core_rsv_set_vld/o_core_rsv_pa` → 置位，`o_rsv_clr` → 核 `i_core_rsv_clr_ext` → 清保留；单测 T4a/T4b，用例 `verification/testcases/directed/m4_coh_lrsc` | 保留区间跨行（>64 B）时退化为「整行」粒度，与 L1D 口径一致 |
| L2-U-07 | L1D WBUF 同址多快照的出队顺序（按 entry 号出队 + 最小空号分配，低号提前释放后重分配会反转） | **已修（2026-11-13）**：分配时「同址快照合并」——同一行（PA[39:6]）已有快照且**不在出队中** → 复用该 entry（旧快照被新快照整体覆盖）；正在出队（`bk_st==BK_REQ` 且 `bk_wb` 命中）→ 不覆写，改分配其它空号，由同 bank 串行出队保证旧快照先落盘。同拍 evict commit 与 cacheop clean 不再争同一个空号（clean 停 1 拍）。回归：`verification/tb/unit/tb_openpif_l1d.sv` T14（`L2 慢写通道 wb_gap_k` 复现 3 份 pending + 新快照落低号 → 落盘内容必须为新值），修前 FAIL / 修后 PASS；`verification/testcases/directed/m3_wbuf`（两笔同线不同偏移 + 中间一次 L2 miss，回填读 L2 副本）PASS + MATCH | 已关闭。端到端口径**不可达**（见 §9.3 末段实测），保留单元级回归防退化 |
| L2-U-08 | NC 观测窗口（A-121）是验证环境口径，`TEST_OBS_BASE/END` 与真机存储器映射无关 | 窗口 = 0x8000_1000..0x8000_2FFF，LSU 强制旁路 | SoC 集成时换成 device/uncached 段或调试模块提供，并复核窗口不覆盖被测数据 |
| L2-U-09 | `o_imem_*`/`i_imem_*` 成为遗留端口（A-122） | 端到端只走一条 AXI/8 B 通路 | M4 SoC 集成时按地址译码加第二个桥 |
| L2-U-10 | L2 的 CMO（`type=3`）与 flush 引擎在集成口径下不可达（W0 无 CMO 请求方） | **已闭环（2026-11-13，决策 1-02）**：core 新增 XThead CMO 6 条（`th.dcache.cpa/ipa/cipa`、`th.l2cache.call/iall/ciall`），经 CIU 的 L1D 口发 `type=3`（A-126），ISS 同步实现（功能级 no-op，golden 不变）；新 directed 用例 `verification/testcases/directed/m3_cmo` 覆盖 4 个子操作 + 脏行写回/失效后回填校验，`rtl/l2` 行覆盖率 124/202 = 61.39% → **191/202 = 94.55%**（`m3_cmo` 单用例 173/202，见 §10.2）。**同时修掉一个数据丢失级缺陷**：flush 引擎 `F_INV` 原本对两个 bank 同拍写 `MESI=I`，而扫描按 `(set,way)` 先 bank0 后 bank1 → bank1 的同 `(set,way)` 表项被提前清掉、其脏行跳过写回。修法：`if (b == int'(f_bank))` 只失效本拍检查的 bank（`rtl/l2/openpif_l2.sv` 的 SRAM 控制块，5 行）。证据：修前 `m3_cmo` signature MISMATCH（`w0=0x14`，flush 段两条脏行只写回了一条）/ 修后 MATCH；L2 单测 T4 新增「两 bank 各一条脏行」子用例，修前 `[FAIL] T4 flush-all writes back bank1 dirty line` / 修后 PASS | 剩余未覆盖行（`MCCR2` 延迟档、partition 掩码、ECC 注入、snoop、同拍双请求）按 §10.2 归 W1+ |

## 12 阵列 SECDED（T-B03-1，2026-11-14）

`@spec-ref spec/ip/ecc.md#1-校验能力与-ramid-映射`
`@spec-ref spec/ip/sram_list.md#32-行为级模型`

### 12.1 开关与几何

| 参数 | 默认 | 含义 |
|---|---|---|
| `L2_ECC_EN` | **0** | 0 = 阵列无校验位、无事件、无注错（与 A-104 时期逐拍一致）；1 = S1–S4 全开 |
| `TAG_LAT` | `pkg::L2_TAG_LAT`=1 | TAG 阵列 `LATENCY`（1..5） |
| `DATA_LAT` | `pkg::L2_DATA_LAT`=1 | DATA 阵列 `LATENCY`（1..8） |

几何（R3S1 §7.7.3 / §19.4.1.5）：DATA 64 bit + 8、TAG 26 bit + 7（手册 grain 23–27
内的本几何取值）、DIRTY 8 bit + 5（本实现无独立 dirty 阵列，按 way 把 MESI 拼 0 扩展成
8 bit 字）。TAG 合字一 way 一 entry = `{DIRTY_ECC[4:0], TAG_ECC[6:0], tag[25:0], MESI[1:0]}`
= 40 bit；`L2_ECC_EN=1` 时合字 640 bit（每 bank 5 个 128 bit 宏 slice），DATA 576 bit
（5 slice）——默认档仍是 448/512（136 宏），ECC 档 170 宏。

### 12.2 S1 写路径

* DATA：wrapper `CHK_MODE=2`（grain 64）在写时按组重算 8 bit；L2 的 WB 合并写是
  **整 16 B 块**掩码 ⇒ 恰好覆盖 2 个完整 64 bit 组，MACRO 路径不会出现「组内部分写
  使校验过期」（SRAM-MAP-01 不适用于 L2）。
* TAG/DIRTY：`openpif_ecc` 编码器（每 bank 每 way 一个）从待写字段算出校验位，写掩码
  与 way 字段同拍；全字段写（init / `S_WBW` / `S_INST`）与「只写 MESI + DIRTY ECC」
  （`F_INV` / `S_CMO_T` / DBE 无效化）两类掩码。

### 12.3 S2 读路径

* DATA：wrapper 输出**纠错后**数据，`o_chk_single/double_err` 随 `LATENCY` 对齐。
* TAG/DIRTY：16 路逐路解码，`tag_c`/`mesi_c`（纠后值）参与命中比较、受害选择、
  写回地址拼装；单 bit 纠正后照常命中/写回。
* 双 bit：响应置 `l2_ciu_rsp_err`，命中行按 `WM_MESI` 写回 `MESI=I`（手册「返回错误
  数据并无效掉出错行」）；受害行（缺失路径）只上报、不改写。

### 12.4 S3/S4 上报与注错

端口与 `wiring_req/l2_ecc.md §2` 一致：`l2_ecc_sbe/dbe`（单拍脉冲）、
`l2_ecc_ramid`(0 TAG/1 DATA/2 DIRTY)/`way`/`idx`/`pa`（与脉冲同拍）、
`l2_inj_en/fatal/ramid`（MEICR2）。优先级：DATA > TAG > DIRTY（同一行多处错时），
双 bit 压过单 bit；两 bank 同拍出错按 bank0 上报。`l2_csr_irq_ecc` = 双 bit 粘滞电平
（L2 无 CSR，架构上的清除在核内 `MCER2` 写 0 侧 ⇒ PLIC 源 1 用
`openpif_ecc_report.o_l2_ecc_irq`）。

### 12.5 验证

`verification/tb/unit/tb_openpif_l2_ecc.sv` + `verification/tb/unit/run_l2_ecc_unit.sh`，四档：`L2_ECC_EN=0`（8 checks，
证明默认档无 ECC 行为）、`=1 LAT=1`（53）、`=1 LAT=2`（53）、`=1 LAT=5/8`（50）。
逐拍等价与延时参数化的直接证据（同一组「缺失回填 + 命中」热身拍数）：
`ECC=0 LAT=1` = 13/6（fill/hit）、`ECC=1 LAT=1` = 13/6（**相同** ⇒ ECC 不引入流水拍）、
`LAT=2` = 14/7、`LAT=5/8` = 20/13（= 基线 + `max(TAG,DATA)-1`）。
覆盖：S1 校验字段逐位比对、DATA/TAG/DIRTY 单比特纠正、同粒度双比特 DBE + 行无效化 +
`rsp_err`、RAMID/WAY/INDEX 归属、MEICR2 三路 one-shot 注错、整表 CMO flush 在
ECC + 等待拍下仍正确。

## 13 需求表（REQ）

编号 = `REQ-` + 族前缀 `L2` + block 短名 `L2` + 两位序号。**一条 REQ = 一条可独立验证的能力断言**；
`验收点` 指向 §14 的 AC 表。AC 编号用独立族前缀 `AC-L2M-*`，**不占用** backend 的 `AC-L2-*`
（后者已定义于 `mas_backend.md` §11.1）。

**与 backend 已覆盖条目的分工（不重复登记）**

| 语义 | 已由谁覆盖 | 本文件的做法 |
|---|---|---|
| 16 路 / 64 B / `PA[6]` 分 bank / 端口带宽 | `REQ-BE-L2-01`（`AC-L2-01`、`AC-L2-02`） | 只引用；本文件只补「W0 固定 3 拍 + 与 L1 的响应契约」（`REQ-L2-L2-01`） |
| `MCCR2` latency/setup 档与 2 分频 | `REQ-BE-L2-02`（`AC-L2-03`、`AC-L2-04`） | 不新建 REQ；W0 固定 `latency=1`，档位属 T-B07-2（见 §14 未决） |
| partition（A-35） | `REQ-BE-L2-03`（`AC-L2-05`、`AC-L2-06`） | 不新建 REQ；`REQ-L2-L2-03` 只断言替换算法与受害者顺序，掩码语义直接引 `AC-L2-05` |
| Inclusive 语义主体 | `REQ-BE-L2-04`（`AC-L2-07`） | 不新建 REQ；`REQ-L2-L2-08` 只断言 as-built 反标的**时序**与 `INCL_EN=0` 回退等价 |
| ECC 的事件/中断级行为 | `REQ-BE-L2-05`（`AC-L2-08`） | 不新建 REQ；`REQ-L2-L2-09` 只断言阵列几何、纠错路径与默认档等价 |
| MESI 目录、snoop、DVM、AXI ID/outstanding | `REQ-BE-CIU-01..03`、`REQ-BE-BIU-01..06` | 不新建 REQ（W0 单核无人监听，§11 已记） |

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-L2-L2-01 | 命中时序与 L1 契约：请求握手拍（T0）**同拍**用输入端口地址发起 16 路 TAG+DATA 读，T1 比较/way 掩码/受害判决/PLRU 更新，命中固定 3 拍出首拍数据（关键字优先，首拍 = `PA[5:4]` 指向的 16 B 块）；握手后 **≥2 拍**才可出首个响应拍，响应拍一旦开始即连续；`l2_ciu_rsp_ready` 恒 1（L1 侧无 ready、等待态直接消费）；响应拍数 MUST 按 `rsp_last` 记账**禁止写死**（命中与「缺失+安装」同为 4 拍） | L2 | AC-L2M-01 |
| REQ-L2-L2-02 | 请求类型语义：`l2_ciu_req_type`（3 bit/bank）六种编码闭合——0=FILL（4 拍）、1=WB（无响应）、2=NC/Device（1 拍读响应，写受理即完成）、3=CMO（1 拍）、4=PF（与 FILL 同为 4 拍）、5=PTW（走 NC 单拍）；`110/111` 保留、不产生响应；L1I 侧 `op`→`type` 的映射（0→FILL、2→NC、其它→PF）在 CIU 内部完成 | L2 | AC-L2M-02 |
| REQ-L2-L2-03 | 替换与受害者：每 set 15 bit 二叉树 tree-PLRU，命中把「远离命中路」方向的节点置位、受害时沿 PLRU 位向下取路；受害选择顺序为「way 掩码内首个无效行 → PLRU 指向的行 → 掩码内最小路号」；`way_mask[w] = !MCCR2.PAE \|\| MLLWP[(w/2)*8 + PID]`，`PID = req_pid!=0 ? req_pid : MLLCPID`；`PAE=0` 时 16 路全可用 | L2 | AC-L2M-03 |
| REQ-L2-L2-04 | 缺失/写回/回填数据路径：缺失先写回脏受害者（4 拍 ×128 bit 经 `l2_biu_wb_*`，地址 = 行地址含 `PA[6]`）再回填（4 拍 ×128 bit 收入该行 512 bit 缓冲，`rlast` 时**整行**写阵列 + TAG 写 `{tag,E}`，随后按 §3 顺序响应）；WB 缺失**直接分配**并把该 16 B 合入新行、TAG 置 `M`（不先 refill），写命中/写分配后 `M`，命中回填给 L1 时 `M→E`、`E→E`、`S→S`，回应状态编码 00=I/01=S/10=E/11=M；同 bank 同行的在飞回填由 `S_HOLD` 串行化，跨 bank 由 `line_busy/line_pa` 互查 | L2 | AC-L2M-04 |
| REQ-L2-L2-05 | 在飞记账与顺序：每 bank 一个事务项数组（`L2_OST` 项/bank，默认 1 = 旧行为）；**出队严格按受理序**，响应数据与 `l2_ciu_rsp_*` 一一对应（上游无需 tag）；「完成」与「出队」解耦——无响应完成（NC 写、WB 缺失）只置 `it_done + it_noresp`、由**队头**统一释放，禁止非队头释放；在飞项占用的 set 使新请求等待；refill 受理判据必须含「通道空闲」（`fill_acc` 需 `!fill_own_vld`），否则同一 bank 的 refill 令牌会在自己末拍被另一笔覆盖而卡死 `S_FILL` | L2 | AC-L2M-05 |
| REQ-L2-L2-06 | NC/Device 线性通路与桥：`type=2` 时 `req_wstrb≠0` 为写、`==0` 为读，窗口 = `req_pa & ~15`，L2 **不分配、不查阵列**；NC 写 `wstrb` 逐字节透传、读回 1 拍 16 B 并产生单拍响应（`rsp_last=1`）；NC 事务 `AxCACHE=4'b0000`、`AxSIZE=16 B`、`INCR`、`LEN=0`，`AxADDR` 为**原始字节地址**（不做 16 B 对齐）；桥必须服务任意 `AxSIZE`（1/2/4/8/16 B）与任意 `AxADDR` 对齐（按字节选通/零扩展），只对 `AxSIZE>16 B`、`AxBURST≠INCR`、一笔 burst 跨 4 KB 三种硬约束回 SLVERR，跨 4 KB 的拆分由 AXI 主口做；`RRESP/BRESP` MUST 取握手拍锁存的判定值（NEVER 用当拍 `Ax*` 组合值） | L2 | AC-L2M-06 |
| REQ-L2-L2-07 | CMO：`type=3` + `req_wstrb[1:0]` 的四个子操作——clean（`M`→写回→`E`，否则不改）、invalidate（命中→`I`，**不回写**脏数据）、clean+invalidate（`M`→写回→`I`，非 `M`→`I`）、flush-all（遍历 2 bank ×128 set ×16 way，`M` 行写回后置 `I`、其余置 `I`）；flush 引擎的 `F_INV` 只允许改写**本拍检查的那个 bank**（同 `(set,way)` 的另一 bank 脏行不得被提前清掉而跳过写回）；flush 期间 `req_ready=0`、完成后 1 拍响应；请求方 MUST 观察 `ready` 连续 3 拍为高再拉 `valid`，并先排空 L1D 写回队列 | L2 | AC-L2M-07 |
| REQ-L2-L2-08 | 严格 Inclusive 反标时序：`INCL_EN=1` 时两条缺失分配路径算出目标状态后进 `S_INCD`，等 `l2_inc_evict_ack[b]` 才推进——反标必须在**新行落盘之前**完成；每 bank 一条独立反标通道（两 bank 可同时停在反标里互不干扰）；反标携带受害行 `pa` 与 `dirty`；`INCL_EN=0` 时端口恒 0、`S_INCD` 不可达、逐拍行为与私有 L2 形态完全一致 | L2 | AC-L2M-08 |
| REQ-L2-L2-09 | 阵列校验开关与路径：`L2_ECC_EN=0`（默认）时阵列无校验位、无事件、无注错，几何与逐拍行为与无 ECC 实现相同；`=1` 时 DATA 64 bit+8、TAG 26 bit+7、DIRTY 8 bit+5，写路径按组重算校验、读路径输出**纠后**数据且纠后 tag/MESI 参与命中比较/受害选择/写回地址拼装；双 bit 置 `l2_ciu_rsp_err` 并把命中行按 `WM_MESI` 写回 `MESI=I`（受害行只上报不改写）；上报优先级 DATA > TAG > DIRTY、双 bit 压单 bit、两 bank 同拍按 bank0；`l2_csr_irq_ecc` 为双 bit 粘滞电平 | L2 | AC-L2M-09 |
| REQ-L2-L2-10 | TAG 合并布局与写唯一性：每 bank TAG 合并为一片 128×448，`tag_word[w*28 +: 28] = {tag[25:0], MESI[1:0]}`；16 路同拍读同一 set 后按字段切片比较，**读延迟仍 1 拍**；写只落在同一拍的**一个** way 字段（拼装按 way 字段 OR 合并 + 位掩码），同一拍出现两个 way 写不同数据时由 `ifndef SYNTHESIS` 护栏 `$error`；宏切片 `WS=⌈448/128⌉=4`、`DS=1`，28 bit 的 way 字段允许横跨 128 bit 切片边界（靠 WEM 逐位写）；宏路径与 beh 路径逐拍相同 | L2 | AC-L2M-10 |
| REQ-L2-L2-11 | 复位：复位后由硬件 invalidate 逐 set 清 TAG（不依赖 SRAM 复位端、不支持 `pad_cpu_l2cache_init_disable`）；复位窗口内不对外产生任何响应，也不得把未初始化行判为命中；复位前驻留的行复位后必缺失且重新回填的数据正确 | L2 | AC-L2M-11 |

## 14 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-L2M-01 | 命中延迟与响应契约 | T0 握手当拍即见阵列读使能；命中从握手到首拍数据恰 3 拍；首拍数据 = `PA[5:4]` 指向的 16 B 块；响应拍连续且 `rsp_last` 落在第 4 拍（命中/缺失一致）；`rsp_ready` 恒 1；不存在「5 拍」的重复首拍序列 | MAS §3；`mas_backend.md §5.3`（T0–T4 参考流水）；`R3S1 §7.4.1` |
| AC-L2M-02 | 请求类型语义 | 六种 `type` 逐条构造：FILL 4 拍、WB 无响应、NC 单拍、CMO 1 拍、PF 4 拍、PTW 单拍；`110/111` 无响应且不破坏后续请求；L1I 的 `op` 映射在 CIU 内部完成（core 不做转换） | MAS §3 请求 `type` 表；`mas_memory.md §2.10`；`mas_backend.md §5.7` |
| AC-L2M-03 | 替换与受害者顺序 | 16 路填满后第 17 行驱逐的受害者与 tree-PLRU 预测一致；存在无效行时优先选无效行；PLRU 指向行不在掩码内时退化为掩码内最小路号；`PAE=0` 时 16 路全可用；`PAE=1` 时只能落在 `MLLWP` 允许的 way（掩码语义本身按 `AC-L2-05`/`AC-L2-06`） | MAS §4；`mas_backend.md §5.5`（A-35）；`AC-L2-05`、`AC-L2-06` |
| AC-L2M-04 | 缺失/写回/回填 | 脏受害者先写回再回填（写回 4 拍整行、地址含 `PA[6]`）；WB 缺失不读存储器直接分配且 TAG=`M`；refill 后 TAG=`E`；命中回填给 L1 的 `rsp_state` 为 `E`（`M`/`E` 输入）；同 bank 同行 `S_HOLD` 串行、跨 bank 同时缺失互不干扰 | MAS §5；`mas_backend.md §5.8`；A-103、A-107、A-116 |
| AC-L2M-05 | 在飞与顺序 | 在飞项按受理序出队、响应与请求一一对应（上游无 tag 也能归位）；无响应完成只由队头释放，不出队则后续项不饿死；在飞 set 冲突时新请求等待；两 bank 同时缺失时各自 `rlast` 都被消费、无 bank 卡在 `S_FILL`（T1 型用例） | MAS §5「在飞深度」；A-116；`mas_backend.md §7.3` |
| AC-L2M-06 | NC 通路与桥 | NC 读回 == 存储器、写只改选中字节且随后 FILL 仍缺失（不分配）；`AxCACHE=0000`、`AxADDR` 保持原始字节地址；桥的 size×对齐矩阵（1/2/4/8/16 B × 6 种偏移）全部可服务，仅 `size>16 B`/`burst≠INCR`/跨 4 KB 回 SLVERR；`size=1 B @0x1E005` 的读必须 OKAY；master 在握手后立即换非法地址时 R/B 拍仍 OKAY（响应码锁存） | MAS §6、§6.1；A-112、A-114；`mas_backend.md §7.4`；`interrupt_bus.md` |
| AC-L2M-07 | CMO 四子操作 | clean 写回且行保留（`E`）；invalidate 行失效且**不**写回脏数据；clean+inval 按命中状态分流；flush-all 把两条同 `(set,way)` 不同 bank 的脏行**都**写回后全体失效（修前只写回一条即判 FAIL）；flush 期间 `req_ready=0`、`ready` 抖动拍丢请求可被 3 拍稳定窗规避 | MAS §7、§2.2；A-102、A-108、A-126；`mas_backend.md §6.3` |
| AC-L2M-08 | Inclusive 反标时序 | `INCL_EN=1` 时受害行反标先发、`ack` 到达前新行不落盘（`S_INCD` 期间无 `S_INST` 写）；两个 bank 可同时停在 `S_INCD` 各自等 `ack`；`dirty` 位与实际脏状态一致；`INCL_EN=0` 时端口恒 0 且逐拍与 C2-1 行为相同 | MAS §10.1.4；`AC-L2-07`（语义主体）；A-105 |
| AC-L2M-09 | 阵列 ECC | `L2_ECC_EN=0` 的 8 项检查证明无 ECC 行为；`=1` 时逐位比对校验字段、单 bit 纠正后数据/TAG/MESI 正确、双 bit 置 `rsp_err` 且行被无效化、RAMID/WAY/INDEX 归属正确、MEICR2 三路注错各 one-shot；`ECC=1 LAT=1` 的 fill/hit 拍数与 `ECC=0 LAT=1` 相同（ECC 不引入流水拍） | MAS §12.1–§12.5；`R3S1 §7.7.3`、§19.4.1.5；`ecc.md §1`；`AC-L2-08` |
| AC-L2M-10 | TAG 合并与写唯一性 | 合并前后命中/回填/替换行为逐位等价（读延迟 1 拍不变）；同一拍对两个 way 写不同数据时仿真报错（护栏生效）；宏实例数 = 136（默认档 8 TAG + 128 DATA）、`+macrodump` 全部 `D=128`；beh 与 macro 两条路径总拍数相同 | MAS §2.1、§10.1.2；SRAM-MAP-03；`sram_list.md §2.6` |
| AC-L2M-11 | 复位 invalidate | 复位后清扫逐 set 进行（≥100 拍量级）、期间无伪造响应；复位前驻留的行复位后必缺失、回填数据 == 存储器；不依赖 SRAM 复位端、不使用 `pad_cpu_l2cache_init_disable` | MAS §2、§10.1（T0/T6）；A-118；`sram_list.md` SRAM-05 |

### 未决（不进 REQ）

| 项 | 出处 | 为什么不能成为需求 |
|---|---|---|
| NC 观测窗口（`TEST_OBS_BASE/END`，A-121） | §9.3；L2-U-08 | 它是**验证环境口径**（裸机 harness 只能观察存储器），真机应换成 device/uncached 段；写成 REQ 会把测试台约束固化进芯片规格 |
| `MCCR2` 的 `PAE`/`ECC_EN` 精确位序、`MLLWP` 的 group↔way 映射 | §11 L2-U-01/U-02；A-106、A-35 | 手册未给位序与「16 way ÷ 8 group」的映射；W0 只用 bit0=PAE 且 2 way/group（假设），无法用手册页做判据 |
| `MCCR2` latency/setup 各档与 2 分频时钟（T-B07-2） | §2.3、§11；A-111 | 属 backend 的 `REQ-BE-L2-02`（`AC-L2-03`/`AC-L2-04`），且 W0 固定 `TAG_LAT=DATA_LAT=1`；本文件不重复登记，避免同一能力两条 REQ |
| L2 侧 CMO 请求编码（`type=3` + `req_wstrb[1:0]`） | §7；A-102、L2-U-03 | 手册与 RTL 均未定义 L2 侧 CMO 编码，属自定接口；`REQ-L2-L2-07` 只断言四个子操作的**行为**，不断言编码本身是规格 |
| refill 关键字顺序的第二种定义（32 B 优先 vs 16 B 优先） | §11 L2-U-04 | 手册只写「关键字优先」，未定义关键字粒度；W0 取 16 B 块优先（与 L1 一致），换粒度不改变可验行为 |
| `pad_cpu_l2cache_init_disable` | §11 L2-U-05；A-118 | 手册有该引脚描述但 W0 未实现；没有实现就没有可观测行为，不能成为需求 |
| 多核 MESI 目录、snoop filter、`S` 态落地、旁路供数 | §2.2、§11；A-105 | W0 单核无共享者，阵列里不会出现 `S`（仅保留编码）；语义主体在 `REQ-BE-CIU-01..03`/`REQ-BE-L2-04`，本文件不重复登记 |
| AXI outstanding >2、写 outstanding、1:N 时钟比 | §10.2；A-111、A-113 | 手册给的是 42/32 全局信用，W0 大幅缩水（2 读槽）；能力主体属 `REQ-BE-BIU-01`（`AC-BIU-03`），本文件只记未覆盖 |
| `o_imem_*`/`i_imem_*` 遗留端口形态 | §9.6 L2-U-09；A-122 | 顶层端口形态由 M1 harness 决定，M4 SoC 集成时会改；不是稳定的能力断言 |
