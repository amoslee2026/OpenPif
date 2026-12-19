---
title: CMO（Cache 维护指令）子操作对照表 —— as-built
type: reference
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-13
audience: llm
direction: output
tags: [spec, cache, cmo, l1d, l1i, l2, ciu]
related_docs:
  - isa.md
  - csr.md
  - ../design/mas_memory.md
  - ../design/mas_l2.md
  - ../../plan/wiring_req/cmo.md
section_meta: []
---

# CMO 子操作对照表（as-built）

## 快速导航

| 我需要... | 章节 |
|---|---|
| 查 L1D cacheop op 编码（0..8）与迭代次数 | §1.1 |
| 查 L1I cacheop op 编码（0..4） | §1.2 |
| 查 L2 `type=3` 子操作（`wstrb[1:0]`）与整表/按行的区别 | §1.3 |
| 查某条 `th.*cache.*` 指令落到哪一级的哪个子操作 | §2 |
| 查 CMO 的三条硬约束（无 L2 相位 / 按行不得用 3 / VA 先翻译） | §2.1 |
| 查顺序点、特权与门控 | §3 |
| 查多核广播的 as-built 边界（哪些还没做） | §4 |
| 查行级 CMO 的**跨核广播**机制（CMO-01：闸门、顺序、presence） | §4.1 |
| 查每条判据由哪个用例覆盖 | §5 |

本文是 `th.icache.*` / `th.dcache.*` / `th.l2cache.*` **每一条指令落到哪一级的哪个
子操作**的唯一对照表。编码与语义的真源是 `spec/ip/isa.md` §2.10（编码）与
R3S1 §18.4（语义）；本文只固定 **RTL 分工**，避免 L1/L2/CIU 三方对「子操作号」
各自解释（2026-11-13 曾出现 `openpif_coh` 把「按行刷新」误接到 L2 的整表
`CMO_FLUSH` 引擎上，导致数据写坏 + 挂死）。

## 1. 三级子操作编码

### 1.1 L1D cacheop（`openpif_l1d.cacheop_req_op`，**4 bit**）

| op | 语义 | 迭代 |
|---|---|---|
| 0 | 整表 clean+invalidate（脏行先写回） | 512 次（256 set × 2 way） |
| 1 | 单 set/way clean+invalidate | 2 次（扫两路，非目标路不动作） |
| 2 | 按 PA 单行 clean+invalidate | 2 次 |
| 3 | 按 PA 单行 clean（**保留行**，转 S） | 2 次 |
| 4 | 整表 invalidate（不写回） | 512 次 |
| 5 | 按 PA 单行 invalidate | 2 次 |
| 6 | 单 set/way clean（保留行） | 2 次 |
| 7 | 单 set/way invalidate | 2 次 |
| 8 | **整表 clean**（写回、**保留行**、转 S） | 512 次 |

* 地址口径：`addr[13:6]=set`、`addr[0]=way`（op 1/6/7）；其余单行 op 用
  `addr[PA_W-1:6]` 与 tag 全比较。
* `cacheop_done` 是 1 拍脉冲；`done` 之前新请求不被受理（`CP_IDLE` 才受理）。
* op8 与 op0 的**数据语义相同**（都写回脏行），差别只有「行是否保留」。
  本核 L1D 是「每笔 store 后补一次单行 clean」的写穿等价实现，所以脏行窗口极短，
  op8 的意义在于 `dcache.call` 后行仍然命中（性能语义），而非数据可见性。

### 1.2 L1I cacheop（`openpif_l1i.l1i_cacheop_op`，3 bit）

| op | 语义 | 拍数 |
|---|---|---|
| 0 | 整表 invalidate（IALL，16 set/拍） | 16 |
| 1 | 整表 invalidate + 同步（IALLS） | 16 |
| 2 | 按 PA 单行 invalidate（全表 tag 扫描） | ≤256 |
| 3 | 按 VA 索引 + 别名位（不翻译的近似） | 1 |
| 4 | 单 set（fence.i 旧路径） | 1 |

* CMO 只用 0/1/2；op3/op4 只留给 DVM 与 fence.i 的旧路径。
* `icache.iva` **MUST** 先做 VA→PA 翻译（`openpif_cmo_va`，MMU lane1），再用 op2，
  不得用 op3（别名映射会漏失效）。

### 1.3 L2 CMO（CIU `type=3`，子操作在 `wstrb[1:0]`，A-102）

| `wstrb[1:0]` | 语义 | 引擎 | 备注 |
|---|---|---|---|
| `2'b00` | 按行 clean | 单行引擎 | 保留行 |
| `2'b01` | 按行 invalidate | 单行引擎 | |
| `2'b10` | 按行 clean+invalidate | 单行引擎 | **按行刷新唯一正确选择** |
| `2'b11` | 整表 flush | `flush_busy` 整表引擎 | 阻塞两个 bank；**禁止**用于按行操作 |

* 整表 flush 要求 `wstrb[15:2]==0`；bank 由 `PA[6]` 选，整表 CMO 无 rs1 ⇒ 恒 bank0。
* `CMO_FLUSH` 与「按行」是**两个不同的引擎**：把单行操作接到 3 会抢走 bank 的
  SRAM 访问并丢写回（2026-11-13 缺陷）。

## 2. 指令 → 子操作对照表

地址类别：`PA` = rs1 直接当物理地址；`VA` = rs1 是虚拟地址，必须先翻译。

| 指令 | 编码 | 地址 | 翻译 | L1D op | L1I op | L2 子操作 | 作用域 |
|---|---|---|---|---|---|---|---|
| `th.icache.iall` | `0x0100_000b` | — | — | — | 0 | — | 本核 L1I |
| `th.icache.ialls` | `0x0110_000b` | — | — | — | 1 | — | 广播（单核退化为本地） |
| `th.icache.ipa` | `0x0380_000b` | PA | — | — | 2 | — | 本核 L1I |
| `th.icache.iva` | `0x0300_000b` | **VA** | **是** | — | 2 | — | 本核 L1I（+共享属性广播，见 §4） |
| `th.dcache.call` | `0x0010_000b` | — | — | **8** | — | — | 本核 L1D |
| `th.dcache.ciall` | `0x0030_000b` | — | — | **0** | — | — | 本核 L1D |
| `th.dcache.iall` | `0x0020_000b` | — | — | 4 | — | — | 本核 L1D |
| `th.dcache.cpal1` | `0x0280_000b` | PA | — | **3** | — | — | 各级 L1D（见 §4） |
| `th.dcache.cval1` | `0x0240_000b` | **VA** | **是** | **3** | — | — | 各级 L1D（见 §4） |
| `th.dcache.cpa` | `0x0290_000b` | PA | — | 3 | — | 0 | 本核 L1D+L2 |
| `th.dcache.ipa` | `0x02a0_000b` | PA | — | 5 | — | 1 | 本核 L1D+L2 |
| `th.dcache.cipa` | `0x02b0_000b` | PA | — | 2 | — | 2 | 本核 L1D+L2 |
| `th.dcache.cva` | `0x0250_000b` | **VA** | **是** | 3 | — | 0 | 本核 L1D+L2 |
| `th.dcache.civa` | `0x0270_000b` | **VA** | **是** | **2** | — | **2** | 本核 L1D+L2 |
| `th.dcache.iva` | `0x0260_000b` | **VA** | **是** | 5 | — | 1 | 本核 L1D+L2 |
| `th.dcache.csw` | `0x0210_000b` | set/way | — | 6 | — | — | 本核 L1D |
| `th.dcache.cisw` | `0x0230_000b` | set/way | — | 1 | — | — | 本核 L1D |
| `th.dcache.isw` | `0x0220_000b` | set/way | — | 7 | — | — | 本核 L1D |
| `th.l2cache.call` | `0x0150_000b` | — | — | — | — | 3 | L2 |
| `th.l2cache.iall` | `0x0160_000b` | — | — | — | — | 3 | L2 |
| `th.l2cache.ciall` | `0x0170_000b` | — | — | — | — | 3 | L2 |

### 2.1 三条硬约束

1. **作用域列不带 `L2CACHE` 的 8 条**（`call/ciall/iall/cpal1/cval1/csw/isw/cisw`）
   **MUST NOT** 向 CIU 发 `type=3`；它们的写回只经 L1D 的 WBUF → 本核 L2 的普通
   写口。
2. **按行操作 MUST 用子操作 0/1/2**；只有 `l2cache.*` 三条整表操作可用 3。
3. **VA 类 5 条**（`icache.iva`、`dcache.cva/civa/iva/cval1`）MUST 先翻译再动作；
   翻译异常（cause 12/13/15 或 1/5/7）时**不得**产生任何 cacheop，只提交精确例外，
   `mtval` = 原始虚拟地址。

## 3. 顺序与异常

* 全部 21 条（18 Cache + 3 L2）都是**阻塞顺序点**：提交点冻结前端 → 等在飞取指
  与访存排空 → 做本核动作 →（若作用域含 L2）发 CIU `type=3` → 等完成 → 退休。
* 特权：M/S 态；`UCME=1` 时 `dcache.civa/cva/cval1` 与 `icache.iva` 可 U 态执行
  （当前 RTL 一律 U 态非法，属 G-11/M-10 遗留，见 `manual_gap_audit`）。
* 门控：`mxstatus.CUSTISAEE=0 且 COPINSTEE=0` → 非法指令（cause 2，
  `mtval` = 原始编码）。
* **`th.sync.i` / `th.sync.is` 走「D 侧 clean + I 侧失效」的复合序列**（手册
  p1859–1860：*Synchronize data and instruction memory*）：
  `CMO_DRAIN`（前端与在飞取指排空）→ `CMO_L1REQ/L1RUN`（L1D **op=8 整表 clean**，
  行保留）→ `CMO_QUIET`（等写回队列真的落到 L2/存储器）→ `CMO_ICOP`（L1I cacheop，
  `cmo_st` 因此 4 bit）→ 退休。
  理由：手册 p1859–1860 要求数据与指令两侧都到达同步点。as-built 澄清（2026-11-13）：
  本核每笔 store 在 retire 前补一次「按 PA 单行 clean」（`openpif_core.sv:4224`），L1D 因此
  是**写穿等价**，`sync.i` 早期只失效 L1I 时 `m3_xt_sync` 的 w6/w7 恒 `0x111` 的真正原因是
  **当时根本没有做 L1I 失效**（`sync.i` 仅为顺序点），不是「只失效 L1I 不够」。所以这条
  clean 是**语义加固**（不依赖写穿等价这一实现细节），代价 = 每次多一条整表 clean。
* **`fence.i` 走完全相同的 clean 路径**（2026-11-13 修，语义加固而非用例修复）：
  RISC-V 规定 `fence.i` 让**本 hart 之前的 store 对随后取指可见**。本核当前 L1D 因
  「每笔 store 后按 PA 单行 clean」而**写穿等价**，所以旧路径（只失效 L1I）在实践中
  也读得到新指令；但那是实现细节，一旦 L1D 改回真 write-back，旧路径就会静默读到
  旧指令。Linux 的 `patch_insn_write()` 恰好只发 `fence.i`
  （`arch/riscv/mm/cacheflush.c`、`kernel/jump_label.c`、`kernel/alternative.c`），
  没有软件侧的 D 侧同步可依赖 ⇒ 这条 clean 作为**与实现细节无关的保证**保留。
  同属「I 侧同步」语义的 4 条（`th.icache.iall/ialls/ipa/iva`）一并走这条路：
  L1I 的 op 由 `openpif_xt_cmo_if_op` 给出（0=IALL / 1=IALLS / 2=按 PA 单行），
  前段仍是 `DRAIN → L1REQ/L1RUN(op=8) → QUIET → ICOP`。
  原先独立的 `fencei_*` FSM（只发 L1I IALL）已删除，不再有第二条并行 FSM。
  用例：`verification/testcases/directed/m3_fencei_selfmod`（`sw` 改写代码桩 → **只有**
  `fence.i` → `jalr` 必须执行到新指令）。⚠ 它是**回归锁**，不是本改动的 witness：
  旧实现（只失效 L1I）同样 PASS（理由同上，写穿等价）。
* L1D 复位初始化的 256 拍内不受理 cacheop（脉冲会被丢弃）：`cmo_go`
  由新端口 `l1d_init_busy` 门控，避免 CMO FSM 永等 `cacheop_done`。

## 4. 单核/多核的 as-built 边界（诚实记录）

> **2026-11-15 更新（CMO-01）**：**行级** CMO（`cpa/cva/cipa/civa/ipa/iva`，
> L2 子操作 0/1/2）已支持**跨核广播**——见 §4.1。仍**未做**的跨核项只剩
> `icache.ialls`/`icache.iva` 的 I 侧广播（走 DVM 的 ICACHE-ALL 整表路径，
> 没有按行形式）与「L1D 供数」(`D-M4-01`：不做 cache-to-cache)。

| 项 | 手册 | 本实现 | 归属 |
|---|---|---|---|
| `icache.ialls` 广播 | 广播到其他 hart | 单核：本地整表失效；多核：DVM 通道（W0 未接） | C2-2 / M4 |
| `cpal1`/`cval1`「操作所有核 L1CACHE」 | 跨核 clean | **已实现（2026-11-15，CMO-01）**：clean 子操作广播为 snoop type=`Clean`(10)，对端脏行先写回、行**保留**为 S | §4.1 |
| `ipa/cipa/iva/civa` 的「按共享属性广播」 | shareable 时广播 | **已实现（CMO-01）**：inv / clean+inv 子操作广播为 snoop type=`Invalidate`(11)；发起核的退休被扣到广播完成之后 | §4.1 |
| **多核同时整表 CMO**（`dcache.ciall`/`call`/`icache.iall`） | 应可并发 | **已修（2026-11-13，C2-2）**：`openpif_l2` 对 flush 类请求的受理条件是「另一 bank 空闲」，两路 flush 互相等 ⇒ 检查板死锁（现象：一核 `cmo_st=CMO_DRAIN` 永久 + `flush_hold=1`、另一核 `mem_busy=1` 永久）。修法：`openpif_cluster` 在进 `openpif_l2_arb` **之前**做**簇级 CMO 授权**——识别 `T_CMO` + `wstrb[1:0]==3`（整表 flush），同拍只放行编号最小的 hart，已被受理者持 `cmo_tok_oh` 直到响应末拍；被挡者只丢请求有效性、**不占 bank**，按既有 backpressure 等待。证据：`verification/testcases/directed/m5_cmo_mp_conc`（**无令牌**、4 hart 直连并发 8 轮 `dcache.ciall`）Verilator `PASS 10419` | 已闭环（as-built 见 `spec/design/mas_cluster.md §4.6`） |
| 整表 CMO 的软件串行化 | — | 修复后**不再需要**；`m5_cmo_mp` 仍保留 NC 令牌（历史形态，覆盖「跨核自修改 + 串行 CMO」），`m5_cmo_mp_conc` 覆盖**并发**形态 | 测试约定 |

### 4.1 行级 CMO 的跨核广播（CMO-01，as-built）

**做什么**：某 hart 对一行做完「本地 L1D 那一半 + 共享 L2 那一半」的按行 CMO 后，
簇把该行在**其它 hart 的 L1D** 里的副本处理掉，并让发起核的退休晚于处理完成。

**机制**（三块，全部在 `rtl/cluster`）：

| 块 | 作用 |
|---|---|
| `openpif_cmo_bcast`（新） | 在 `openpif_l2_arb` 与各核之间。①tap：从**被 L2 受理**的请求里认出「行级 CMO」（`type=3`、`wstrb[15:2]==0`、`wstrb[1:0]∈{0,1,2}`；`wstrb[1:0]==3` 的整表 flush 不在此列）；②**扣住该笔的 L2 响应**（`T_CMO` 恒 1 拍，`it_beats=0`），把请求交给序列器；③收到 ack 后把那一拍重放给核 |
| `openpif_coh_l2` 的 `K_CMO` | 新事务种类（优先级 evict > store > cmo > dvm）：目标 = `SMPEN & ~发起核`，再与 presence 取交（表里查不到 ⇒ 保守广播给全部 SMPEN 核）；snoop type 由子操作定（0 → `Clean`，1/2 → `Invalidate`）；全 ack 后回 1 拍 `o_cmo_ack`，并更新 presence（见下） |
| `openpif_cluster` | 把 `u_l2_arb` 的响应先过闸门再给核；`SHARED_L2=0`（C2-1 私有 L2）不接线，逐拍不变 |

**为什么是「先 L2、后广播」并扣响应**（顺序性的全部理由）：

* 核的 CMO 序列是 `L1D cacheop → CIU 拿 L2 口 → T_CMO → 等 1 拍响应 → 退休`。
  扣住响应 ⇒ 核停在 `CMO_L2RUN` ⇒ 退休（及其后任何访存）必然晚于对端处理完成。
* 反过来若「先广播、后放请求进 L2」，窗口里对端可以重新从 L2 填到该行，而随后的
  L2 invalidate 会把这个刚填的副本**静默丢掉**（invalidate 不回写）⇒ 对端留下比
  存储器更新的副本。先做 L2 则行状态已是终态，之后任何重新填充读到的都是存储器
  值（与发起核一致）。
* `(hart, bank)` 是原子的：只有被 tap 的那一笔所在的那一条通道被扣住，其它
  hart/bank 的响应逐拍直通（零回归）。扣住期间该 `(hart, bank)` 上没有别的在飞
  事务（核停在 `CMO_L2RUN`，CIU 在 `cmo_ciu_own` 期间又屏蔽 L1D 的 ready/响应）。

**presence（snoop filter）的更新**：

* 子操作 0（clean）：对端行**保留**（snoop type=Clean 写回脏行、降 S）⇒ 位图不动；
* 子操作 1/2（inv / clean+inv）：本波 snoop 过的核都丢行、发起核自己也丢（本地
  cacheop）⇒ 位图清空；**但**「波期间重新填进来」的核（`late_fill`/同拍 fill）
  必须留下（否则之后漏 snoop ⇒ 永久陈旧，与 store 广播的 C-01 同一类）。

**顺序性反例阈值（不变量）**：

* 广播未完成时发起核 MUST 停在 `CMO_L2RUN`（`o_cmo_bcast` 的保持寄存器不重放）；
  违反 ⇒ 会出现「发起核已经读到新值、对端仍读到旧值」的跨核不一致。
* 单个 `(hart,bank)` 的 CMO 响应 MUST 是 1 拍（`last=1`）。仿真期对多拍响应报
  `$error`（保持寄存器只有 1 项，静默丢中间拍会变成很难复现的挂死）。
* `SMPEN=0` 的发起核**不广播**、响应立即放行（与 store 广播同口径）⇒ 单核/未开
  SMP 的配置逐拍与引入本特性之前一致。
* 本模块**没有超时**：波的目标核最多被「自己的写回队列排空」挡一段有界时间
  （`l1d_snoop_block`），而 L2 的 bank 不再被本笔占用（L2 那一半已完成）⇒ 无环。

**限制（诚实记录）**：

| 限制 | 说明 |
|---|---|
| 只覆盖 L1D | 行级 CMO 不失效其它核的 **L1I**。I 侧同步仍靠 `fence.i`/`icache.iall`（DVM 的 ICACHE-ALL，整表）。按行 I 失效需要 core 的 L1I cacheop 口，属另一 track |
| 不做供数 | `D-M4-01` 的简化继续成立：失效方不回数据，L2 是唯一一致性点（L1D 对 store 写穿） |
| 单笔在飞 | 每个 hart 一次只允许一笔行级 CMO（核的 CMO 序列器保证，见 `rtl/core/openpif_core.sv` 的 `CMO_L2REQ/CMO_L2RUN`）。两 hart 并发时两波在序列器里串行 |
| 与整表 CMO 的关系 | `th.l2cache.*`（`wstrb[1:0]==3`）作用域本来就是整个 L2，仍由簇级 `cmo_tok` 互斥（§4 末行），不经过本闸门 |

## 5. 验证映射

| 判据 | 用例 / TB | as-built 结果 |
|---|---|---|
| 单核 7 条逐条语义（含 Sv39 gigapage、U/S 态门控） | `verification/testcases/directed/m5_cmo`（ISS golden） | Verilator/VCS `PASS 24055 + MATCH` |
| 自修改代码 `store → dcache.call → icache.iall → 取指` | `m5_cmo` 第 1 段；`m5_cmo_mp` 第 2 段（跨核） | 同左 |
| 多核（cluster，4 hart 跑本地 CMO + 跨核自修改） | `verification/testcases/directed/m5_cmo_mp`（RTL golden） | **Verilator `PASS 26068` + MATCH**（2026-11-13 修三处：①`CMO_L2REQ` 的 valid 等 ready 自锁环；②用例 `local_cmo` 的 `ra` 被内部 `jal ra` 覆盖；③收尾屏障读错槽位。详见该目录 README「历史缺陷与修复」） |
| **4 hart 同时**整表 CMO（无令牌） | `verification/testcases/directed/m5_cmo_mp_conc`（RTL golden） | Verilator `PASS 10419`（簇级 CMO 授权，见 §4） |
| **纯 `fence.i` 的自修改代码**（store → `fence.i` → 取指见新指令） | `verification/testcases/directed/m3_fencei_selfmod`（ISS golden） | Verilator `PASS 3836` + MATCH |
| L1D op 0..8 矩阵（含 **op=8 整表 clean**、整页脏行逐行 clean） | `tb_openpif_l1d` T17 / **T17b** / **T21** | 32K/64K 双档 PASS |
| L1I op 0..4 矩阵（IALL/IALLS/IPA/IVA/fence.i 单行） | `tb_openpif_l1i` | 32K/64K 双档 PASS |
| VA→PA 翻译（Bare/慢路径/页错误/`mmu_rdy` 门控/电平不重复受理） | `tb_openpif_cmo_va` T1..T7 | PASS |
| **行级 CMO 的跨核广播**（扣响应/重放、snoop type、去抖、bank 隔离、并发） | `verification/tb/unit/tb_openpif_cmo_bcast.sv`（`bash verification/tb/unit/run_cmo_bcast_unit.sh`） | Verilator `PASS 14 checks`；负向自检 2/2（`no_ack`/`no_tap` 均变红） |
| **K_CMO 波**（clean 保留 presence、inv 清表项、每持有者恰好一次、并发不互锁） | `verification/tb/unit/tb_openpif_coh_l2.sv` T12/T13 | Verilator `PASS 40 checks` |
| **端到端两核 witness**（hart1 持 V1 → hart0 `ipa` → hart1 复读必须为 0） | `verification/testcases/directed/m4_cmo_x` | 见 §5.1 |
| 一键跑上三支 | `bash verification/tb/unit/run_cmo_unit.sh all` | — |

> 回归命令：`bash utils/regress.sh --case m5_cmo`、`--case m5_cmo_mp`、
> `bash verification/tb/unit/run_cmo_unit.sh all`、`bash utils/rtl_lint.sh --path rtl`（0/0）。
> 多核用例的判据是**程序内自检**（任一位图非 0 → `tohost = 0xC0DE0000|mask`），
> `expected.txt` 由 RTL 固化防变（ISS 是单核模型）。

### 5.1 `m4_cmo_x` 的判别力（CMO-01 的 witness）

`m4_cmo_x` 用四段把「跨核广播」变成可观测的数据：

| 段 | 动作 | 期望（有广播） | 无广播时的表现 |
|---|---|---|---|
| P1 | hart0 写 `X=V1`（只到 L2，存储器仍 0）→ hart1 读回 V1 持有副本 → hart0 `dcache.ipa X`（按行 invalidate，不回写） | hart1 复读 = **0**（副本被 snoop 失效，读到存储器）；发起核读 = 0 | hart1 命中旧副本读回 **V1** ⇒ 两位 hart 读到不同值 |
| P2 | hart1 写 V2 → hart0 `dcache.cipa X`（flush） | 两侧都读到 V2（L2 写回 + 对端副本被失效） | 值相同（该段是回归锁，不单独判别） |
| P3 | hart1 写 V4 → hart0 `dcache.cpa X`（clean，**保留行**） | 对端仍读到 V4（clean 不得顺手失效对端） | 值相同（语义锁：防止把 clean 实现成 flush） |
| P4 | 两 hart **并发**各 8 次 `cipa X`（无软件同步） | 两波串行完成、不互锁；结束两侧读到同一个 V4 | 挂死或数据错 |

判据是程序内自检的 8 bit 位图（`tohost = 0xC0CB0000|bitmap`），`expected.txt`
由 RTL 固化（ISS 是单核模型，无法表达两个 hart 的 CMO 交错）。

**负向证据（2026-11-15 实测）**：把闸门的 `o_cmo_vld` 恒 0（= 没有跨核通路）后
同一镜像 `RESULT FAIL`、位图 `0x03`（bit1 = witness 红）、`SIG[1] = a1a10001`
（hart1 命中自己的旧副本）；恢复广播后 `RESULT PASS`、位图 `0x00`、
`SIG[1] = 0`。⇒ 该用例的判别力来自 P1，不是空转。
