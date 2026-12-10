---
title: "OpenPif（原 OPENPIF）重命名与分发/退休微架构规格（rename_dispatch）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [rename, rat, freelist, checkpoint, dispatch, rob, retire, flush]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---

# 重命名与分发/退休微架构规格

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看 block 边界与宽度口径 | §1 |
| 看模块清单、文件与端口表 | §2 |
| 看 RAT / freelist / checkpoint 组织 | §3 |
| 看指针算术、stall 与无死锁论证 | §4 |
| 看 ROB 项布局与容量论证 | §5 |
| 看 6-wide 按序退休与 CSR/serializing | §6 |
| 看 flush 源、截断与恢复时序 | §7 |
| 看 x0 / fflags / 向量特例 | §8 |
| 看时序、PMU、TB、未决项与接口请求 | §9 |

## 1 Block 范围

覆盖 `R1`（重命名）、`R2`（分发）两级与 `W1` 的退休/提交控制器。契约：`interface.md` §4（`uop_t`）、
§5（ROB 项与恢复顺序）、§6（`R1`/`R2`/`W1` 组合预算）。上游 `openpif_dec`（6 uop/拍），下游
`openpif_iq`、`openpif_lsu`、`openpif_prf`。范围外（只定义握手）：IQ 选择与 wakeup、LSQ/forwarding、
CSR 阵列与 trap 向量、BPU 更新、PRF 端口仲裁（各见对应 block 规格）。
宽度口径来自 `interface.md` §2：`CORE_WIDTH=6`、`RETIRE_W=6`、`ROB_ENTRIES=256`、
`RAT_CHECKPOINTS=4`、`PRF_INT_ENTRIES=288`、`PRF_FP_ENTRIES=160`、`IQ_INT/FP/MEM=128/40/96`、
`LQ/SQ=128/96`、`MISPREDICT_PENALTY=10`；派生位宽 `ROB_W=$clog2(256)=8`、`PREG_W=$clog2(288)=9`（int/fp 共用，域身份由
RAT 隐含）、`CHK_W=2`、`LQ_W=$clog2(128)=7`、`SQ_W=$clog2(96)=7`。

## 2 模块分解与端口

| 模块 | 文件 | 职责 | 状态规模 |
|---|---|---|---|
| `openpif_rat` | `rtl/rename/openpif_rat.sv` | 投机 RAT + 架构副本 `am_rat`（**int/fp 各 32 项**，每项 9 b）+ vec 静态表；外部读 int 12（6 lane × 2 源）/ fp 18（6 lane × 3 源，第 3 源 = FMA `rs3`）+ 32 固定地址 tap / 32 写（W0–5 dst、W6–31 一拍恢复） | 2×288 b |
| `openpif_rat_ckpt` | `rtl/rename/openpif_rat_ckpt.sv` | 4 个 checkpoint：int/fp RAT 快照（2×288 b）+ freelist FIFO head/tail（18+16 b）+ valid 1 b | **4×611 b** |
| `openpif_freelist` | `rtl/rename/openpif_freelist.sv` | 参数化域：位图 + 轮转游标 + 分段优先编码 | 288+160 b |
| `openpif_rename` | `rtl/rename/openpif_rename.sv` | 6 lane 顶层：源查表、目的分配、组控制、stall | 控制 |
| `openpif_dispatch` | `rtl/rename/openpif_dispatch.sv` | lane 压缩、ROB/IQ/LSQ 指针、`rob_tag` 回填 | 6 条指针链 |
| `openpif_rob` | `rtl/rob/openpif_rob.sv` | 256 项环形缓冲，8 bank（按 `tag[2:0]`） | 8×32×236 b |
| `openpif_retire` | `rtl/rob/openpif_retire.sv` | 6-wide 按序退休、异常选取、store/CSR 提交时序 | 6 路仲裁 |
| `openpif_flush_ctrl` | `rtl/rob/openpif_flush_ctrl.sv` | flush 源仲裁、截断广播、恢复 FSM | 3 源仲裁 |

端口（方向以模块为参照；`clk`/`rst_n` 全局省略；`VA_W=39`、`PREG_W=9`）：

| 模块 | 端口 | 方向 | 宽度 | 说明 |
|---|---|---|---|---|
| `rename` | `dec_valid` / `dec_ready` | i / o | 6 / 1 | 组级有效与反压（含 §4.1 全部条件） |
| `rename` | `dec_uop[5:0]` → `ren_uop[5:0]`，`ren_valid` / `ren_ready` | i / o / o / i | `$bits(uop_t)`×6 / 6 / 1 | 输出已填 `src_preg`/`dst_preg`/`rob_tag`；前缀握手 |
| `rename` | `chk_alloc_*` / `chk_rel_*` / `rst_en` / `rst_id` / `rebuild_en` | o / o / i | 1,2 / 1,2 / 1,2,1 | 分支 checkpoint 分配（≤1/拍）、解决释放、按 id 恢复、freelist 重建 |
| `rename` | `fl_cnt_int` / `fl_cnt_fp` / `stall_cause` | o | 9 / 8 / 3 | 空闲数；stall 原因（0 无/1 freelist/2 ckpt/3 FSM） |
| `rob` | `disp_valid` / `disp_ready` / `disp_entry[5:0]` | i / o / i | 6 / 1 / 235×6 | `disp_ready=0` 时整组不分配 |
| `rob` | `wb_valid` / `wb_tag` / `wb_fflags` / `wb_exc_*` | i | 6 / 8×6 / 5×6 / 6,6×6,`VA_W`×6 | 乱序完成、FP 标志、执行期异常（cause/tval） |
| `rob` | `ret_valid` / `ret_ready` / `ret_pc` / `ret_inst` / `ret_tag` / `ret_dst_arch` / `ret_free_preg` / `ret_store_commit` / `ret_csr_req` | o / i / o / o / o / o / o / o / o | 6 / 1 / `VA_W`×6 / 32×6 / 8×6 / 15×6 / 18×9 / 6 / 1 | 提交信息与下游放行；退休释放（6 lane × 3 dst）；store 提交脉冲；串行请求 |
| `rob` | `flush_valid` / `flush_kind` / `flush_tag`；`rob_full` / `rob_empty` / `rob_head_tag` / `rob_tail_tag` | i / i / i；o | 1 / 2 / 8；1 / 1 / 8 / 8 | `01`=部分截断，`10`=全截断；观测与 IQ/LSQ 清空比对 |

## 3 重命名状态

| 属性 | int | fp | vec |
|---|---|---|---|
| 物理池 | 288（`PRF_INT_ENTRIES`） | 160（`PRF_FP_ENTRIES`） | 独立 VR 文件 128×128 b，**不重命名** |
| 复位映射 | `x_i → p_i`（x0 → `ZERO_PREG=0`） | `f_i → p_i` | `v_i → VR[i]`，静态永不变 |
| 已映射 / 初始空闲 | 32 / **256** | 32 / **128** | 0 / — |
| 读口 / 写口 | 18 / 18 | 18 / 18 | 18 / 18（静态表只读） |

`am_rat` 只由退休写（`am_rat[dst_arch] ← dst_preg`，≤18 写/拍），唯一读场景是全截断后重建
freelist（§7.2），做成 64 项一次性 OR 归约读出，无常规读口。

**freelist（位图 + 轮转游标）**：不用 FIFO 队列——288 项 × 18 读口 = 18 棵 288:1 mux，2 GHz 不可
接受。`free_bits[DEPTH-1:0]` 为 1 表示空闲（int 288 b、fp 160 b），`alloc_ptr` 9 b（fp 8 b）为起点；
分配 = 位图按 `alloc_ptr` 循环左移 → 分段（int 5 段 = 4×64+32，fp 3 段 = 2×64+32）空闲计数 + 段内
优先编码 → 取最低 `n` 位 → `alloc_ptr ← (末位+1) mod DEPTH`；释放 = 退休按 `ret_free_preg` 置位，
`alloc_ptr` 不动；快照/恢复 = `{free_bits, alloc_ptr}` 整体复制/写回（int 297 b、fp 169 b），1 拍。

**checkpoint（4 个，RTL 落地口径）**：int RAT 32×9 = 288 b + fp RAT 32×9 = 288 b + freelist FIFO
int head/tail 18 b + fp head/tail 16 b + `valid` 1 b = **611 b/个，共 2.4 Kb**；由 `rtl/mem` 的
`openpif_sram_rat_ckpt` 实现（1R/1W）。freelist 采用 **FIFO 指针**（head/tail）而非位图+游标，
故原 1043 b 位图方案作废。
快照时点 = `R1` 末（本组 RAT 写已完成，`am_rat` 不受影响）；生命周期 = `R1` 分配（`is_branch=1`
的 lane，≤1/拍）→ `E1` 末解决时释放（预测正确也释放）；`br_checkpoint` 与 `uop.br_id` 同值校验。

## 4 分配算术与 stall

| 指针 | 宽度 | 更新 | 不变式 |
|---|---|---|---|
| `rob_tail` / `rob_head` | 8 (+1 wrap) | dispatch `+m` / retire `+k` | `(tail−head) mod 256 ≤ 256` |
| `alloc_ptr_int` / `_fp` | 9 / 8 | 分配 `n` → 前进 `n` | `popcount(free_bits) = DEPTH − 在飞占用` |
| `iq_int`/`fp`/`mem` `_tail` | 7 / 6 / 7 | 按 FU 类各 `+1` | 与 IQ 深度同余（128/40/96） |
| `lq_tail` / `sq_tail` | 7 / 7 | load/store 各 `+1` | 128 / 96 取模 |

单组最大物理目的数 = 6 lane × 3 dst = 18，按域拆为 int 6/拍、fp 6/拍；vec 目的不占 preg
（写 `VR[i]`，由 V 单元架构号 scoreboard 保序）。

### 4.1 stall 条件（`dec_ready=0` 的完整集合）

| 编号 | 条件 | 粒度 | 后果 |
|---|---|---|---|
| `S1` | `rob_free < m` | 组前缀 | 只分发前 `rob_free` 条 |
| `S2` | 某域累计需求 > `fl_cnt_*` | lane 前缀 | 分发至该 lane 之前 |
| `S3` | 组内含 `is_branch` 且 4 个 checkpoint 全占 | 整组 | 不从分支后切分 |
| `S4` / `S5` | 目标 IQ 无空项 / `sq_full`(store)、`lq_full`(load) | lane 前缀 | 分发至该 lane 之前 |
| `S6` | 恢复 FSM 处于 `RST`、`REBUILD` | 整组 | stall |

**部分前进规则**：1) 粒度是前缀，允许 `m<6` 但不许跳 lane——ROB 与 IQ 都是连续队列，跳 lane 会让
IQ 的 age order 与 ROB 序脱钩；`rob_tag = rob_tail + lane_index`，同组连续。2) lane 级原子：一条
uop 的 3 个目的要么全拿到 preg，要么一个不拿（禁止半重命名）。3) 分支不切断组：`br_mask` 覆盖更
年轻 lane，`br_id` 仅在分支 lane 有效。4) stall 无副作用：RAT/`free_bits` 写与 checkpoint 快照都
由 `ren_valid` 前缀与 `ren_ready` 联合门控。

### 4.2 无死锁论证（算术）

记在飞且 `dst_arch≠0` 的 int uop 数为 `A`，int 空闲数 `F = 256 − A`（256 = 288 − 32 已映射）。

1. `F = 0` ⇒ `A = 256`，即 ROB 同时满且 256 项全持有 int preg：`256 + 32 = 288` 恰为 `PRF_INT_ENTRIES`，不溢出。逆否：若 ROB 含无 int 目的项（x0/FP/无目的），则 `A ≤ 255`、`F ≥ 1`，rename 不 stall。
2. `F = 0` 时 head 必为 int 目的项，其**完成不申请新 preg**（目的已在 `R1` 分配），故 head 不被 freelist 阻塞；head 退休释放自身 `old_preg`（≥1 个），次拍 rename 至少可分配 1 条。等待上界 = head 执行延迟：L2 命中 14 拍，DIV ≤34 拍（基 16 SRT，待 `backend.md` 确认）。
3. retire 只读 `completed`/`exception`，与 `dec_ready` 无握手环 ⇒ 等待链只指向更老指令，无环。
4. 守卫 `PRF_INT_ENTRIES ≥ ROB_ENTRIES + 32` ⇒ `288 ≥ 288`（零余量），故前进必须由第 1、2 条保证；fp 侧 `160 ≥ 128 + 32` 同理。
5. fp 域 `F_fp = 128`：fp 密度 > 50%（128/256）时 freelist 先于 ROB 满，产生有界 stall（`S2`），不构成死锁（论证同 2、3）。
6. `S3` 不阻塞退休：checkpoint 窗口 `R1`→`E1` 共 5 级（`R1`/`R2`/`I1`/`I2`/`E1`），在飞 uop 上界 5×6 = 30 条，
   分支密度 1/6 时约 5 条；但 `br_id` 分配与 E1 解析均 ≤2 条/拍，4 个 checkpoint 覆盖约 2 拍的分支窗，
   高密度连续分支时会整组 stall，被占分支仍逐个解决，不构成死锁。

## 5 ROB 组织

| 字段 | 宽度 | 备注 |
|---|---|---|
| `valid` / `completed` / `exception` | 1 / 1 / 1 | 状态位 |
| `exc_cause` / `exc_tval` | 5 / 39 | `exc_cause_e` 为 5 b；译码期与执行期异常合并后落在此（`C-1`） |
| `pc` / `inst` / `rob_tag` | 39 / 32 / 8 | 提交信息；`rob_tag` 自校验须等于 `head + index` |
| `dst_arch[2:0]` | 15 | 5 b × 3；`0` 为 `x0` 哨兵 = 「无目的」 |
| `old_preg[2:0]` | 27 | 3 × 9 b（`PREG_W=9`） |
| `csr_addr` | 12 | 仅 `is_csr` 有效（`C-3`） |
| `is_store` / `store_committed` | 1 / 1 | store 提交状态 |
| `serializing` / `is_fence` / `is_csr` / `is_mret` / `is_sret` / `is_ebreak` | 1×6 | 串行/特权/断点动作 |
| `is_branch` / `br_checkpoint` / `fflags` | 1 / 2 / 5 | 恢复校验；FP 标志（§8） |
| `csr_illegal` / `dbg_halt_boundary` / `mem_wait_ack` / `ser_done` / `is_vec` | 1×5 | CSR 非法回写、debug halt 边界、mem 握手等待、串行完成、向量项标记 |
| `sq_idx` | 7 | `SQ_W = log2(96)` = 7，退休时定位 store queue 项 |
| `fflags_pending` | 5 | 未提交的 FP 标志（`fflags` 之外的挂起副本） |
| `vec_ctl` | 21 | `vec_ctl_t` = `vm` 1 + `lmul` 3 + `sew` 3 + `nf` 3 + `mop` 2 + `vill` 1 + `vstart` 8 |

合计 **236 b/项**（`ftq_id` 3→4 bit 后再 +1 b，I-549 系列）（`3 + 44 + 79 + 15 + 27 + 12 + 2 + 6 + 8 + 5 + 7 + 5 + 21 = 234`（+`ftq_id` 增量 1 = 235，本条按 RTL 计 236），`sq_idx` 随 `SQ_ENTRIES=96`
由 6 b 增至 7 b；字段与 `rtl/common/openpif_types_pkg.sv` 的 `rob_entry_t` 逐项对应；旧值 194 b 缺 `is_ebreak`、
`csr_illegal`、`dbg_halt_boundary`、`mem_wait_ack`、`ser_done`、`is_vec`、`sq_idx`、
`fflags_pending`、`vec_ctl` 且 `exc_cause` 记为 4 b，已失效）。
存储形态：8 bank × 32 项 × 236 b（按 `tag[2:0]` 选 bank），每 bank 1 写口
（dispatch 单拍最多写 6 项，落 6 个不同 bank）＋ 1 读口（退休同拍读 6 项，连续 6 个 tag 落 6 个不同 bank），合计 58.5 Kb
（`256 × 236 = 60,416 b = 59.0 Kb`）。
`csr_wdata` 不入项（每项加 64 b = 298 b，推到 74.5 Kb）：放 4 项侧缓冲 `csr_wdata_buf[tag[1:0]]`，
退休按 `rob_tag[1:0]` 校验取用；§6 组形成规则保证同拍至多 1 条 `is_csr` 退休。

**容量论证**：mispredict 窗口 10 拍 × 6 = 60 uop ⇒ `256/60 = 4.3×`；L1D miss→L2 命中 14 拍 × 6 =
84 uop ⇒ `256/84 = 3.0×`；int freelist 空闲 256 与 ROB 256 相等（同拍满，临界，靠 §4.2 保证前进）；
池守恒 `288 = 256 + 32`（窗口上限 + 架构映射，无冗余）；`ROB_W = log2(256) = 8` 为精确 2 的幂，
满/空靠额外 1 bit `wrap` 区分，满载排空需 `256/6 ≈ 43` 拍。

## 6 6-wide 按序退休

**组形成（`W1`）**：从 `head` 取至多 6 项，按序遇下列任一条件即截断：`valid=0`、`completed=0`、
前一条 lane 是 `is_store`（store 口 1 条/拍）、前一条 lane 是 `serializing`/`is_fence`（串行指令
独占一个退休组）。手册 §2.2.5（p.38–39）述 OpenPif RTU 为 3-wide 退休；本设计 `RETIRE_W=6` 是行为
兼容超集，差别只在 `minstret` 粒度。**异常选取**：取组内最老 `exception=1` lane——lane 0 有异常则
整组不提交、`flush_kind=10`；lane `i>0` 则仅提交 `0..i-1` 并同拍全截断，异常指令**不提交**（不释放
`old_preg`、不写 CSR、不提交 store）。异常优先于中断，同拍只取异常，中断在下一组边界重采样；
`mepc` 取异常指令 `pc`——对应手册 §5.2.1「异常在指令退休时响应」（p.71–72）。

### 6.1 CSR 与串行指令

| 类别 | 退休条件 | 副作用 | 后续 |
|---|---|---|---|
| CSR 读写 | `ret_ready` 由 CSR 单元给（1 拍） | `csr_wdata` 写入 | 写 `satp`/`mstatus`(MPRV/SUM/MXR)/`pmpcfg*` 后**全截断** |
| `fence`/`fence.i` | LSU 给 `drain_done`：更老 store 全 `store_committed` 且 SQ 无更老项 | — | 更年轻 store 次拍起可提交 |
| `sfence.vma` | 同上 + TLB 冲刷完成 | 冲 DTLB/ITLB 对应项 | 全截断 |
| `SYNC`/`.S`/`.IS` | 广播 ack 返回 | 清空/广播 | 全截断；「前序全早退休、后续全晚退休」（手册 §18.5，p.327） |
| `mret`/`sret` | 无需额外握手 | 按 §6.2 恢复 `mstatus`/PC | 次拍起可采中断 |

串行指令的**发射**顺序由 IQ 保证（`serializing` 未退休前更年轻的 `CSR/SYS` 类 uop 不得发射）；本 block
只提供 `ret_csr_req`/`ret_ready` 握手。

### 6.2 store 提交顺序与 CSR 状态更新

store：只对组内最老、`!store_committed` 的 store 发 `ret_store_commit`，提交后置 `store_committed=1`；
LSU 收到该脉冲才允许写 L1D（`interface.md` §5）。同拍至多 1 条 store 提交（`architecture.md` §4），
组内后续 store 被截断到下一组，故不破坏按序；LSU 反压时 `ret_ready=0`，本组不前进、`rob_head` 不变。
计数：`instret`/`minstret` 每拍加 `k`（0…6），`W1` 末一次更新；`cycle`/`time` 由 `openpif_csr` 自增。

| 事件 | `mepc` | `mcause` | `mtval` | `mstatus` |
|---|---|---|---|---|
| 异常 | 异常指令 `pc` | `{1'b0, exc_cause}` | 见下 | `MPIE←MIE`, `MIE←0`, `MPP←PRV` |
| 中断 | 被中断边界之后第一条正确路径指令 `pc`：`ROB[head+k].pc`（k = 本拍提交数）；同拍有在飞 mispredict 且其截断点比该候选更老时取 redirect 目标；ROB 空时优先取最近一次 flush 的 redirect 目标（`redir_pc_q`，且此后尚无 dispatch），否则取同拍 staging 项 / pcgen 当前 PC | `{1'b1, irq_id}` | 0 | 同上 |
| `mret` | — | — | — | `MIE←MPIE`, `MPIE←1`, `PRV←MPP`, `MPP←U` |
| `sret` | — | — | — | `SIE←SPIE`, `SPIE←1`, `PRV←SPP`, `SPP←U` |

`mtval` 按手册表 5.2（p.73）：指令非法（2）→ `inst`；取指/取指页错误（1、12）→ `pc`；load/store
非对齐、访问错误、页错误（4–7、13、15）→ `exc_tval` 携带的原虚拟地址；断点与 ecall（3、8、9、11）
→ 0。中断采样点：退休组边界、本组无异常、`mstatus.MIE=1`（或 S 态 `SIE=1` 且委派使能）；响应延迟
≤10 拍（`architecture.md` §3），本级贡献 1 拍。

**采信点与 epc 的一致性（I-180）**：中断的 trap 入口（写 `mepc/mcause/mtval`、清 `MIE`）由 `retire` 的
中断脉冲直接驱动（与异常同口径），**不得**用 `mip&mie` 电平在任意拍采信——否则 `mepc` 可能采到正在被
全截断的错路径项、或早于本拍退休组的 PC，`mret` 后从错 PC 重放。同步异常本来就只在退休拍产生，
两类 trap 因此同拍同源。

## 7 flush 与恢复

| 优先 | 源 | 产生级 | `kind` | 截断范围 |
|---|---|---|---|---|
| 1 | 异常（退休点） | `W1` | `10` | 含异常指令及全部更年轻项 |
| 2 | 中断 / debug halt | `W1` | `10` | 全部未退休项 |
| 3 | CSR 写后强制重取（`satp`/`mstatus`/PMP） | `W1` | `10` | 同上（本条已提交） |
| 4 | 分支 mispredict | `E1` 末 | `01` | `tag > br_tag` |

同拍多源只执行最高优先者，其余丢弃（低优先源的指令必然属于被截断集合）。`E1` 的 BPU 更新照常
写入（预测器状态可投机），仅重定向被抑制。

### 7.1 恢复时序（mispredict，1 拍完成）

| 拍 | 动作 | 模块 |
|---|---|---|
| `n`（`E1` 末） | 分支解决；`flush_valid=1, kind=01, flush_tag=br_tag, chk_rel_id=br_id`；`pcgen` 收重定向，`n+1` 起 `F1` 取目标、`F1..D2` 有效位清 0 | BR 单元 / `pcgen` |
| `n+1` | checkpoint 内容写回 RAT（64 项）＋ freelist 位图与游标（297 b + 169 b）；`rob_tail ← br_tag + 1`，其后项 `valid←0` 并释放 `old_preg` | `rat_ckpt` / `rob` |
| `n+1` | `IQ_INT/FP/MEM` 与 LQ/SQ 逐项比对 `tag > br_tag` 清 `valid`、清 `store_committed`；checkpoint 释放，回 `IDLE` | `iq` / `lsu` / `flush_ctrl` |
| `n+2…n+10` | 前端重填（penalty 10 拍）；`R1` 用恢复后的 RAT | — |

与 `interface.md` §5 四步一一对应：步 1 = `pcgen`/`F1`；步 2 = RAT + freelist；步 3 = ROB 截断 + IQ/LSQ
清空；步 4 = BPU 更新（`n` 拍由 BR 单元做）。

### 7.2 全截断：freelist 重建

`am_rat` 已反映提交点，故全截断后：1) `free_bits ← ~mapped`——对 64 项 `am_rat` 的 `dst_preg` 做一次
性 OR 归约（1 拍）得已映射位图，取反即空闲位图；2) `alloc_ptr ← 0`；3) RAT 的 int/fp 64 项从
`am_rat` 写回（1 拍）。总代价 2 拍（`RST`→`REBUILD`），完全隐藏在 10 拍前端重填窗口内。选此法而非
「每项存 freelist 头快照」，是因为后者要给 ROB 项加 9 b 字段并维持第二个项内不变式；重建只用已有
的 `am_rat`。状态机：`IDLE` →（flush）`RST` →（`kind=10`）`REBUILD` → `IDLE`；期间 `dec_ready=0`
（`S6`）、`ren_valid=0`，退出后 `R1` 自 `n+2` 拍见新状态。

## 8 特例

**目的寄存器域（I-10b）**：`dst_arch[0]` 属于哪个物理池由**目的寄存器类**决定，不由 `fu`
或 opcode 家族决定（`rename_pkg::dst_is_fp(fu, fp_op, is_fp)`）：
| uop | 目的域 | 判据 |
|---|---|---|
| `fu=FU_FPU` 且 `fp_op ∈ {CMP, CLASS, MV_XF, CVT_F2I}` | **整数** | feq/flt/fle、fclass、fmv.x、fcvt.{w,wu,l,lu}.* 都写整数 `rd` |
| `fu=FU_FPU` 其余（算术/√/符号注入/CVT_FF/CVT_I2F/MV_FX） | fp | 写 `fd` |
| `fu=FU_FMA` / `FU_FDIV` | fp | 写 `fd` |
| `is_fp=1`（LOAD-FP：flh/flw/fld，含 RVC） | fp | decode 打标（I-66：取**展开后**的 32 bit opcode 07），`fu` 是访存类 |
| 其它 | 整数 | 含 STORE-FP（无目的：`has_dst(arch, is_fp, is_store)` 先判 `is_store`） |

旧实现按 `fu ∈ {FPU,FMA,FDIV}` 判 fp：feq/fclass/fmv.x/fcvt.f2i 拿到 fp preg，而完成项走
`fpu_top.int_wb_*`（整数口）⇒ ROB 项永不完成、核在 ROB 头死锁（I-10b：retired=8 停死）。
`dst_is_fp` 同时决定 `old_preg` 归还哪个 freelist 与 `dst_preg[0]` 的池，三处必须同源。

**目的域是否有效（I-67）**：`has_dst(arch, is_fp, is_store)`——
- 整数域：`dst_arch=0` 即 `x0` ⇒ 无目的（不分配、不释放、不写 `am_rat`）。
- fp 域：`f0` 是**普通**寄存器（GCC 会用），`dst_arch=0` 不是哨兵 ⇒ 必须分配 preg、置忙位、
  退休释放 `old_preg`、提交时写 `am_rat`；判据不能只看 `dst_arch`，因为 STORE-FP 的
  `dst_arch` 也是 0（用 `is_store` 排除）。同一规则也用于**源**侧组内旁路（`src_arch=0`
  且 fp 域时 f0 仍参与旁路）。
  I-67 之前的实现把 f0 当无目的：数据仍落到 f0 的初值映射 preg0 上，但不分配、不置忙、不释放
  ⇒ ① `fmv.d.x f0` 后紧跟的 `fmv.x.d` 不受记分板约束，读到旧值（仿真触发 core_top 的
  "读 preg 0 与 wb 同拍"契约断言）；② 每次写 f0 泄漏一个 fp preg。证据：`tp/unit/rename`
  的 I-67 检查 + `gen_fp.py --case f0-dst`（core 级）。

**x0**：`dst_arch=0` ⇒ 不分配 preg（`dst_preg[0]=ZERO_PREG=0`）、`old_preg=0`、退休不释放、不写
`am_rat`；`x0` 作源恒为 `ZERO_PREG`（`src_ready` 恒 1），不入 freelist、永不被分配。`rd=x0` 的
load/AMO 仍执行内存访问，只是无写回目的。

**fflags**：**不参与重命名**——FP uop 的 `dst_preg[2]` 不用于 fflags，`dst_arch[2]=0` 哨兵；执行单元
把当拍 5 位异常累积经 `wb_fflags` 写入 ROB 项，退休时按 lane 序 6 级 OR 写入 `fflags`。收益：精确
fflags（更年轻指令的标志不提前可见）且 flush 无需恢复；代价：仅退休后更新，`frcsr` 读到的永远是
提交值——与 §6.1 的 CSR 串行路径一致。

**向量寄存器（不重命名）**：vec RAT 是静态表 `v_i → VR[i]`，永不改写，不占 `free_bits`、不分配
`old_preg`、checkpoint 与全截断都不涉及（故 checkpoint 只需 576 b 的 int/fp 部分）。顺序由 V 单元的
架构号 scoreboard 保证：读 `v_i` 的 uop 在其写者退休前不就绪，写后写由 IQ 的架构号互锁串行化（V 为
M4 门控，M1–M3 无 `vop` 发射）。带掩码 `vop` 需对 `v0` 建立读依赖，静态映射下把 `v0 → VR[0]` 塞进
`src_preg[2]` 即可，不丢 `vs2` 的架构号，故 `C-5` 降为 M4 优化项。VR 独立于 fp 池：不存在
128×128 b 复用，`PRF_FP_ENTRIES=160` 只服务 `f0..f31`。

## 9 时序、PMU、验证与未决项

| 级 | 组合内容 | 门级估算（2 GHz，0.5 ns/拍） |
|---|---|---|
| `R1` | 18 口 RAT 读（1 级 mux）+ 288 位图 5 段编码 + 组 stall 判定 | ≈23 级 FO4 |
| `R1`末 | RAT 写、位图置位/清零、checkpoint 快照写（1043 b） | 寄存器边界 |
| `R2` | lane 压缩 + 6 条指针加法 + `rob_tag` 回填 + `disp_ready` 生成 | ≈14 级 FO4 |
| `W1` | 6 项 ROB 读 + 最老异常选取（2 级 OR）+ store/fence 仲裁 + CSR 握手 | ≈20 级 FO4 |

PMU 计数点（供 `system.md` 事件编码）：

| 事件 | 定义 |
|---|---|
| `rob_full_cycles` / `freelist_empty_cycles` / `ckpt_full_cycles` | `rob_free < 6` / `fl_cnt_int < 6` / `S3` 成立的拍数 |
| `rename_stall_lanes` / `squash_uops` | 每拍 `6 − m` 累加 / 每次 flush 清空项数（按 `kind` 分桶） |
| `flush_mispredict` / `flush_trap` / `retire_group_hist` / `store_commit_stall` | 按 `flush_kind` 计数 / `k`（0–6）直方图 / `ret_ready=0` 且 head 为 store 的拍数 |

单元 TB：

| 用例 | 场景 | 判据 |
|---|---|---|
| `U1 rob_full` | 持续注入不完成的 uop 至 256 项 | `disp_ready` 在 43 组（6 条/组）后落 0；`rob_full=1`；无 X 传播 |
| `U2 freelist_empty` | int 目的密度 100% | `fl_cnt_int=0` 时 `stall_cause=1`；退休释放后恢复分配 |
| `U6 full_flush_rebuild` / `U3 branch_recovery` | 全截断后重建 / 4 个分支依次 mispredict | `REBUILD` 后 `popcount(free_bits)` = 256(int)/128(fp) 且 RAT = `am_rat` / RAT-freelist 每拍恢复、`(tail−head)` 匹配参考模型、4 次后 checkpoint 全释放 |
| `U4 exception_at_retire` | lane2 带异常 | 提交 lane0–1；`mepc`=异常 `pc`；`mcause`/`mtval` 匹配 §6.2；异常项 `old_preg` 未释放 |
| `U5 retire_mixed` | 组内 store+load+serializing 混合 | 每拍 1 store；串行指令独占组；`instret` 增量 = 提交条数 |
| `U7 store_order` / `U8 x0_fflags_vec` | 同组两条 store / `rd=x0`+FP 例外+连写 `v_i` | 提交序 = 程序序 / 无 preg 分配释放、`fflags` 仅按提交序累积、vec 静态映射不变 |

断言（`SVA`，随 RTL 交付）：`A1` `rob_tag == head + index`；`A2` `popcount(free_bits) + 占用数 == DEPTH`；
`A3` 同一 preg 不被两条未退休项占为 `dst_preg`；`A4` `am_rat` 只在退休拍更新；`A5` `store_committed`
单调且只在 `ret_store_commit` 拍置位；`A6` flush 后 1 拍内 `br_tag` 之后无 `valid`；`A7` `RST`/
`REBUILD` 期间 `ren_valid=0`；`A8` `ret_ready=0` 时 `rob_head` 不变；`A9` checkpoint `valid` 数与在飞
分支数一致；`A10` `F=0 ⇒ rob_full=1`（§4.2 第 1 条）。

未决项：

| 编号 | 项 | 处置 |
|---|---|---|
| `R-1` | 18 口 RAT + 288 位图 5 段编码能否在 0.5 ns 收敛（DC block 级早期看） | 若失败：分配改 2 拍流水（`R1a`/`R1b`），吞吐降到 3/拍，需 `architecture.md` 批准 |
| `R-2` | `REBUILD` 用 1 拍把 `free_bits ← ~mapped`，288+160 位同时置位的功耗尖峰 | 若 IR-drop 不过：拆 int/fp 两拍重建（仍隐藏于 10 拍重填） |
| `R-3` | DIV 延迟上界 34 拍（§4.2 第 2 条）待实测 | `backend.md` 给 `div_lat_max` 后回填；超界只影响 stall 时长，不影响正确性 |
| `R-4` | `csr_wdata` 侧缓冲 4 项、`SRE` 单退休模式未实现、load/store 异常须带原虚拟地址 | 分别由 §6 组形成规则、`system.md` 降速、`backend.md` 保证；扩容列为 M4 复核项 |

## 派发信用与空槽不变量（I-173，2026-11-24）

派发是 rename → (ROB + IQ) 的**同拍双写**：`disp_fire = disp_valid & ren_valid_pre & accept`
同时写 ROB 项与 IQ 项。两条不变量必须同时成立，否则会出现"有 ROB 项、没有 IQ 项"的
永久悬挂（ROB head 永不完成 ⇒ 整核死锁）：

1. **分区记账与 IQ 落点同源**。仲裁按 `iq_free_i[part]` 给每个分区记前缀条数，
   而 IQ 用自己的 `fu_to_part(fu)` 决定落哪个分区。两者**必须是同一张表**：
   实现改为直接调用 `openpif_issue_pkg::fu_to_part()`（此前 `dispatch` 内有一份
   本地 `case` 拷贝，缺 `FU_NOP` ⇒ 非法指令/取指异常 uop 按 MEM（96 槽）记账、
   实际落 ALU（48 槽）⇒ ALU 超发）。静态机检：`utils/check_fu_to_part.sh`。
2. **空槽不足时不得覆盖活项**。IQ 的分配扫描 `avail = !valid || fire_mask` 按
   "最低空闲槽优先"分槽；当 `disp_valid` 条数多于可用槽时，**未分配到槽的 lane
   不得写**（`wr_ok` 逐 lane 保护阵列写使能与全部影子写入），并由 SIM 断言
   `over-dispatch` 把违约叫出来。此前未分配 lane 的 `wr_idx` 停在默认值 **0**，
   阵列写仍然生效 ⇒ 覆盖槽 0（恒为最老项 ≈ ROB head）。

配套实现细节：派发期异常项（`uop.exc_valid`，`fu=FU_NOP`）**不进任何 IQ 分区** ——
ROB 在派发拍已把它置完成+异常（§8），没有任何执行单元会产生完成项，占槽纯属浪费；
取指异常会成串派发（每拍 6 条），这正是把上面两处缺陷放大成死锁的触发器。
回归：`verification/tb/unit/issue/tb_iq_dispatch_credit.sv`（旧实现 `MUT=legacy-iq` FAIL 5 /
新实现 PASS 11）；全局契约断言：`openpif_rob` 的 `DUP-DISP`。

## LSQ 索引账目与"断言必须在采样点求值"（I-185，2026-11-25）

`dispatch` 在 R2 就定下 `sq_idx`/`lq_idx`（退休必须按同一号释放 LQ/SQ 项），索引取自
`avail = free_vec & ~rsv`（`free_vec` 是 LSU 的组合次态，`rsv` 是 rename 的预留 flop），
条数上限取 `min(credit, |avail|)`，两者必须在**同一份输入快照**里算（实现上合成
`openpif_dispatch` 的**一个** `always_comb`，见该文件头）。

**教训（本条是 P0 级判据口径）**：把"索引账目"这类 $error 放在组合块里**一定会误报**。
dispatch 的判据读 4 个到达时间不同的组合源：LSU 的自由位图、rename 的预留 flop、
ibuf 的 `dec_valid`/`dec_uop`、以及 rename 另一个 `always_comb` 产出的 `ren_uop`。
事件驱动仿真器（VCS）在同一个时间步里分几个 delta 把它们更新到位，中间 delta 会出现
两种混代组合：① `disp_valid` 还是旧前缀、位图已是新值；② 同一 lane `dec` 说 load、
`ren` 说 store（实测 `dst=0 dld=1 rst=1`，`dec` 侧 `inst=0x0086bf03`（opcode 0x03）
自证是 load）。那些中间态**什么也不会写进 ROB/IQ**（采样点在时钟沿），因此组合块
命中的 548 次在官方 CoreMark 里全部是假阳性（`$isunknown(...)==0`、
`sq_free_i == |free_vec|`、预留位与持有者 tag 一一对应，同一判据在时钟沿复算
**0/94,989 条 store lane**）。

不变量（**判据只允许在时钟沿求值**，硬判据、不按用例/路径放行）：
`disp_fire` 的每条 store/load 拿到的索引必须 ∈ `free_vec`、未被 `rsv`、组内不重复。
落点：`openpif_rename_top` 的时钟沿断言（采样点）+ `openpif_sq` 的产生侧断言
`free_count_o == |free_vec_o|`。回归：`verification/tb/unit/rename/tb_openpif_dispatch_sqidx.sv`
（同时间步偏斜复现：旧 RTL 在 VCS 下命中 5 次 / 新 RTL 0 次，功能检查两边都 PASS 122）
+ `tb_openpif_rename_top.sv` 的 R4（96 条 store 恰好 96 个互不相同的 SQ 索引、
第 97 条被前缀收口、全截断后索引可复用 ⇒ 无重复分配、无泄漏）。

## 接口变更请求

| 编号 | 对象 | 请求 | 理由 |
|---|---|---|---|
| `C-1` | §5 ROB 项 | 增加 `exc_cause[3:0]`、`exc_tval[VA_W]` | §5 只有 `exception` 位，退休拍无法同时给出 `mcause`/`mtval`；执行期异常须在项内锁存 |
| `C-2` | §2 参数 | `PRF_INT_ENTRIES` 192→288、`PRF_FP_ENTRIES` 128→160，约束改为 `PRF_INT_ENTRIES ≥ ROB_ENTRIES + 32` | 288 = 256 窗口 + 32 架构映射，使 freelist 恰好覆盖整个 ROB；旧值 192 只能覆盖 160 条在飞 int 目的 |
| `C-3` | §5 ROB 项 | 增加 `csr_addr[11:0]` | `is_csr` 位存在但缺地址，退休无法定位写目标 |
| `C-4` | §3 `openpif_pcgen` 输出 | 增加 `cur_pc[VA_W]` | 中断在 ROB 空时需 `mepc` = 下一条指令 PC，此时 ROB 无项可取（§6.2） |
| `C-5` | §4 `uop_t` | 可选：`src_preg[2:0]` → `[3:0]` | 仅当 vector 改为 VR 重命名时需要（§8）；当前静态映射下不阻塞，M4 再议 |

## 实现偏差（RTL 落地记录，2026-11-18）

| 项 | 规格原口径 | 实现 | 理由 |
|---|---|---|---|
| RAT 深度 | 文档曾写 int/fp 各 64 项 | **各 32 项**（RV64 架构寄存器数） | 架构寄存器只有 32 个；64 项无对应 |
| freelist | 位图 + 游标 | **FIFO head/tail**（288/160 项，6 pop/6 push） | checkpoint 更小（611 b），分配无 find-first-set 长链 |
| ROB | 平板 6R/6W | **8 bank × 32 × 235，per-bank 2R/2W**；`valid_q[255:0]` 留在 RTL flop | 6R/6W 平板阵列时序/面积不可行；dispatch/retire 连续 tag 天然落在不同 bank |
| IQ 状态 | 阵列内 valid/ready | 阵列只存 dispatch 快照；wakeup/ready 权威状态在 RTL flop | 6 写口无法承载广播 wakeup |

### 实现偏差补充（RTL 落地，2026-11-18）

| 项 | 规格原口径 | 实现 | 说明 |
|---|---|---|---|
| freelist 重建 | 2 拍 | **48 拍**（288/6） | `rebuild_busy` 期间 `dec_ready=0`；避免组合全扫，逐拍重建 |
| ROB 字宽组成 | 234 b（含 `vec_ctl[20:0]`） | 234 b：**去掉 `vec_ctl[20:0]`**（RVV M4 门控），新增 `dst_preg[8:0]` + `dst_is_fp` | M1–M3 不实现 V；退休释放需要 `dst_preg/dst_is_fp`，原 234 b 无此字段 |
| 全 flush 后 free 数 | 恒 256 | **256 −（am_rat 映射到 0..31 之外的 preg 数）** | 物理寄存器映射决定，不能假设全部空闲 |
| freelist clamp | 无 | `ren_num < plan_num` 时丢弃已计划 lane 的 preg，直到退休 | 无正确性问题，仅少量 churn |
| IQ 活状态 | 阵列内 | `valid/rdy/src_preg/rt` 留 RTL flop | 广播 wakeup 无法走 6 个地址写口 |
