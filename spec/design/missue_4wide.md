---
title: 4 发射后端微架构（OPENPIF core as-built，P2-4g）
type: note
purpose: mas
status: as-built
version: 1.0.0
created: 2026-11-16
audience: both
direction: output
tags: [design, mas, issue, backend, core, 4wide]
related_docs:
  - mas_frontend.md
  - mas_backend.md
  - architecture.md
section_meta: []
---

# 4 发射后端（`openpif_core`）微架构 — as-built（P2-4g）

- 状态：**已落地**（分支 `t/p2-4wide-full`，2026-11-16）
- 适用范围：`rtl/core/openpif_core.sv` 的发射/执行/写回/退休四段；其它 block 不变
- 参考：`mas_frontend.md` §18（前端视角）、`mas_backend.md` §12（后端视角）、
  `openpif_iq.sv`（多弹契约）、`openpif_rob.sv`（4 宽退休窗）、`openpif_prf.sv`（4 写口）
- 单一真源（pkg `openpif_core_defs_pkg`，本节不重复定义）：
  `ISSUE_LANES=4`、`IQ_DEPTH=32`、`RETIRE_W=4`、`RETIRE_MAX=3`、`RETIRE_FREE_W=8`

---

## 1 槽位结构

| 槽 | 名字 | 执行体 | 能收什么 | 流水深度 |
|---|---|---|---|---|
| EX0 | 主流水 EX | 既有整条 EX→MEM→WB（`openpif_iu`/`openpif_exu_md`/LSU/CSR/FPU/VEC/COP/XT 全通路） | 任意 uop（含访存、控制流、CSR、浮点/向量/协处理器、厂商扩展） | 多拍（MEM 可停等） |
| EX1..EX3 | 旁路 ALU 槽 | 每槽一份 `openpif_iu`（纯组合）+ 结果寄存器 | **简单 ALU 类**：非访存 / 非 MD / 非控制流 / 非 FP·VEC·COP·XT | 2 拍（发射 → 出结果）+ 写回仲裁等待 |

槽位状态（每槽一份，`SX_N = ISSUE_LANES-1 = 3`）：

```
sx_vld_q[s]   槽内有项
sx_done_q[s]  结果已算出（停放态：等写回仲裁 / 等更老项落地）
sx_uop_q[s]   冻结的 uop（含 ptag / rob_idx / seq / rd / rd_we / alu_op / …）
sx_rs1/2/3_q[s]  发射拍从 rf_q 读出的操作数（不再受后续写回影响）
sx_res_q[s]   结果（出结果那拍锁存）
```

`EX0` 与 `EX1..EX3` **不互相提升**：一条指令进哪个槽由发射那一拍决定，之后不再换槽。
（旧双槽实现的「EX1 停车 → 下一拍提进 EX0」已删除，见 §7。）

---

## 2 发射仲裁

### 2.1 两个队列与多弹契约

- `u_iq_alu0`（`IQ_DEPTH=32`）收非访存 uop，`u_iq_lsu` 收 load/store。
- `openpif_iq` 的契约（`OOO=0`）：
  - `o_cand_uop[0..2]` = **队头起 3 条**（严格按 `seq` 年龄，不看是否就绪）；
  - `o_ready_n` = 队头起**连续就绪**条数（遇第一条未就绪即停、不跳条、上限 3）；
  - `i_pop_n` = 本拍弹几条（内部钳位 `min(i_pop_n, o_ready_n)`）；
  - 就绪判据是**发射拍实时**查 `ptag_pend`（不是寄存的 ready 位），
    所以生产者在任何槽完成都能当拍唤醒消费者。
- 两个队列的队头年龄由 `seq` 比较（`iq_seq_before`，16 bit 环回域，比较窗 32768）。

### 2.2 EX0 收谁

```
ex0_from_lsu  = lsu_head_ready && (lsu_oldest_seq 更老)
ex0_from_alu0 = alu0_head_ready && (alu0_oldest_seq 更老)
ex0_ok        = issue_ok && (ex0_from_lsu || ex0_from_alu0)
```

`*_older` 用的是两队列的**最老项**（`o_oldest_seq`，与 ready 无关）⇒ 老项在等源时
两个判据都假，整拍不发射（严格按序）。这是「操作数在发射拍读 `rf_q`」的前提。

### 2.3 旁路槽收谁（`sx_alloc[0..2]`）

按年龄从 `alu0` 队头起取**前导连续**候选（不许跳条），逐条判：

1. `sx_is_simple(uop)`：`!iq_is_ctrl(u)` && `md_op==MD_NONE` && `!is_load` && `!is_store`；
2. `sx_raw_free(k, ex0_uop)`：候选读的架构寄存器不得被同组更老项（EX0 那条 + 前面
   已接受的候选）写 —— 组内**无转发**，操作数直接读 `rf_q`；
3. `uop.seq` 老于 `lsu` 队头（不得越过还没发射的更老访存项）；
4. 槽位够（上限 = 本拍**真正空闲**的槽数）。

`side_allowed`（本拍能不能放旁路槽项）还要求：

- 本拍无 `flush_younger` / `iq_flush_vld` / `ex_take_trap` / `mem_exc_take` / `ex_redirect`；
- `alu0` 队头是**全局最老**（`iq_alu0_older`）；
- **进 EX0 的那条不是控制流类**（控制流类必须独占该拍）；
- EX0 从 `lsu` 队头取且 `lsu` 里还有 ≥2 项时整拍停。

### 2.4 约束一览（为什么这样写）

| 约束 | 理由 |
|---|---|
| 控制流类独占该拍 | 重定向/flush 在它进 EX 的下一拍才生效；同拍放行的旁路项只会被立即冲掉 |
| 访存只进 EX0、每拍 ≤1 条 | 单一 D 口；同拍 ≥2 条访存 ⇒ 1 发 1 停 |
| 内存严格程序序 | 只有 EX0 发访存，且不允许旁路槽越过 `lsu` 队头 |
| 旁路槽可越过**停住的** EX0 发射 | EX0 停在 load 上时 alu0 队头仍是全局最老的一批；写回顺序由 §3 的门保证 |
| 组内无 RAW | 旁路槽操作数在发射拍直接读 `rf_q`，组内没有转发通路 |
| 弹多少收多少 | `iq_alu0_pop_n = sx_take_n`（含 EX0 那条）；出队却不收 = 静默丢指令 |

> 实测提示：`i_pop_n` 上限是 3（候选窗口 3 条），所以「alu0 出 3 条」时
> `iss=3`；`iss=4` 只在 EX0 取 `lsu` 队头 + alu0 连出 3 条时成立。

---

## 3 写回

### 3.1 完成事件（ROB 侧）

`rob_wb[WB_SRC_N]`（`WB_SRC_N=8`）里本核用到 6 个源：

| 源 | 含义 |
|---|---|
| 0 | WB 级主写回（EX0 流水那条） |
| 1 | EX 级重定向事件（跳转/分支自身记完成） |
| 2 | MemPair 副目的（`wb2`） |
| 3..5 | 旁路槽 EX1..EX3 的完成 |

旁路槽每拍至多一条 `sx_wb_fire`（年龄最大的 done 槽），因此 3..5 里同时只有一个有效。

### 3.2 架构寄存器写口（`rf_q`）

- 主流水 WB 写口：`wb_valid_q && wb_rd_we_q`。
- 旁路槽写口：**单口 + 年龄仲裁**（最老的 done 槽写），避免同拍两个槽写同一 `rd`。
- 写口顺序 = 年龄顺序的**逆序**（先写年轻、后写老，nonblocking 后写者胜），
  保证同拍同 `rd` 时老值留下。

### 3.3 旁路槽写回门

```
sx_wb_fire = (最老的 done 槽) && !older_may_trap && !iq_flush_vld
             && !(EX0 里有更老项) && !(MEM 里有更老项) && !(WB 里有更老项)
```

- `older_may_trap`（既有判据）= EX0 里那条可能 trap || MEM 里那条可能 trap；
- 「更老项」按 `seq` 比较，覆盖了 EX0 每拍前进、旁路项停放多拍的情形；
  只靠 `older_may_trap` 会漏掉「更老的 ALU 项已走完流水但还没写回」的 WAW 反序。

### 3.4 `may_trap` 掩码（4 槽口径）

```
may_trap(EX0) = is_load|is_store|is_csr|illegal|fault|ecall|ebreak|sfence|fence_i|xt|fp|fpu|vec|cop
may_trap(MEM) = is_load|is_store|mem_may_trap
may_trap(EX1..EX3) = 0        // 结构保证：只收简单 ALU
```

年轻槽（旁路槽）`may_trap = 0` ⇒ 允许提前写回，门只在「更老项」上。

### 3.5 物理寄存器堆（PRF）

- `openpif_prf` 的 `NWR = ISSUE_LANES = 4`（4 写口，`(rob_idx, seq)` 双键身份门控 +
  同 ptag 按 `seq` 年龄仲裁），供整机 4 条完成的落地路径使用；
- 本核的**旁路槽不写 PRF**：它们的操作数在发射拍从 `rf_q`（架构堆）读，
  结果也只写 `rf_q` + 清 `ptag_pend` + 记 ROB 完成；因此 4 写口里旁路槽没有独立占用。
  （这是「先跑通 4 发射」的取舍，见 §6 取舍 2。）

---

## 4 trap 源选择

- 只有 **EX0 / MEM** 能产生例外（旁路槽 `may_trap=0`，且 `iq_is_ctrl` 把它们挡在槽外）。
- 例外提交点仍是既有精确路径：`ex_take_trap`（EX 级）/ `mem_exc_take`（MEM 级），
  要求 `drain_ok`；`mepc/mtval/mcause` 全部来自**该条**（EX0 的 `ex_*_q` / MEM 的 `mem_*_q`）。
- 年龄视角的两个「最老 PC」判据改为把旁路槽算进来：

```
intr_epc       = 槽里最老项(旁路槽) ? 它的 pc : ID ? id_pc : F ? f_pc : …
dbg_oldest_pc  = 同上
```

  旧代码用 `ex1_vld_q ? ex1_uop_q.pc : …`，现在用 `sx_busy ? sx_uop_q[sx_oldest_idx].pc : …`。
- 那 3 个「可能被冲掉的项」在冲刷拍按 `iq_flush_seq` **逐槽判**（§5）。

---

## 5 冲刷规则

### 5.0 `pred_cancel`（预测 taken / 实际 not-taken）MUST 冲刷队列与 ROB 尾部

旧实现只在 `flush_younger`（= ID/F + 换名 stash）里清，理由是「按预测路径取进 F/ID 的
指令」在 1 条/拍时代还没走到队列。**4 译码 + 32 深队列后不再成立**：投机路径的指令
会在解析前换名、进队、甚至发射，`flush_younger` 看不见它们 ⇒ 多执行一次。

实测（`m2_issue`，签名字 `a0/a1/a2` 各多一次 `addi`，`a3` 正确）：投机路径的
`addi a0,a0,1`（seq 在分支之后）被发射并写回。修法（两条缺一不可）：

```
rob_flush_vld |= pred_cancel;                       // ROB 尾部作废
rob_flush_idx  = pred_cancel ? ex_rob_q : …          // 界 = 该分支自身（它不丢）
iq_flush_vld  |= pred_cancel;                        // 队列按同一界清
iq_flush_seq   = pred_cancel ? ex_seq_q : …          // 只清 seq > 分支的项
```

只清队列不清 ROB ⇒ 留下永不完成的项（IQ 空、ROB 头不 done，`[ASSERT-IQ-FULL]` 常亮）；
只清 ROB 不清队列 ⇒ 队列里的投机项照样发射。

### 5.1 旁路槽的冲刷口径

```
iq_flush_seq == 16'hFFFF          ⇒ 整槽清空
否则 保留 seq <= 界的项，清掉 seq > 界的项
```

界有两种口径：(a) 重定向 = 跳转自身的 `seq`；(b) 例外/调试入口 = `ex_rob_q-1`
（前一条的 `seq`）。**口径 (b) 下紧挨陷阱的那条可能正停在旁路槽里**，它是合法保留项 ——
无条件清空会把它的完成事件永久丢掉（ROB 头部永不 `done`、RAT 无空表项、整机死锁；
`m1_rvc` / `m3_xt_pair` 实测过）。

`rob_flush_idx` 的兜底分支（无「肇事指令」的整体冲刷）改为 `head_idx - 1`
（`head_idx = rob_alloc_idx - rob_occupancy`）：4 发射后旁路槽可与 EX0 独立退休，
`ex_rob_q` 会**落在 head 之后**，拿它当界会把 ROB 的 `tail` 回退到 `head` 之前
（占用跑成 255、`[ASSERT-OCC]` 常亮）。

---

## 6 退休

- 退休由 ROB 组端口提供：`o_ret_vld[0..3]` / `o_ret_num` / `o_ret[]`，槽 0 = 最老；
- 每拍实退条数上限 `RETIRE_MAX = 3`（`o_retire_num` 仍是 2 bit；`RETIRE_W=4` 是窗宽）；
- 顶层组端口 `o_retire_num / o_retire_grp_*` **恒由 ROB 驱动**（不再受
  `MULTI_ISSUE_EN` 门控）：旁路槽的指令每拍也能完成，组端口必须覆盖它们；
- 8 个单 bit 退休口（`o_retire_vld/pc/insn/rd/wdata/has_rd/priv/len`）保持原语义
  = 主流水 WB 级那一条（ISS trace 契约不变）。

---

## 7 `multi_ex` 指标定义

```
multi_ex_n = 1'(ex_valid_q) + countones(sx_vld_q & ~sx_done_q)
multi_ex   = 全程「multi_ex_n >= 2」的拍数（` [M1W] ` 行的 `multi_ex=` 字段）
```

- `ex_valid_q`：EX0 在执行（被 hold 时也算，它确实占着执行体）；
- `sx_vld_q & ~sx_done_q`：旁路槽里「已入槽、结果还没算出」的槽数，即**真在执行**；
- 不用 `sx_busy`（= `vld|done`）：`done` 是**停放**（等写回仲裁/等更老项落地），
  把停放算进来会把「4 槽都停着」记成多发射。

---

## 8 与旧双槽实现的差异（已删除的中间态）

| 旧 | 新 | 原因 |
|---|---|---|
| `ex1_vld_q/ex1_uop_q/ex1_rs*_q/ex1_done_q/ex1_res_q/ex1_wb_fire` | `sx_*[3]` 数组 | 3 条旁路槽 |
| 「EX1 停车 → 下一拍提进 EX0」 | 发射即定槽、不提升 | 提升会让同一条在 EX1/EX0 各算一次（两次写回），并破坏「EX0 恒最老」 |
| `iq_dual_fire` / `iq_solo_a` / `iq_solo_b` / `iq_ex1_*` | 一套发射计划（`sx_take_n` + `sx_alloc`） | 双发/单发两套判据容易分叉 |
| `ex0_from_rf_q` / `ex1_from_rf_q` | 删除 | 无消费者（发射源已由队列统一表示） |
| `dual_idx`、`unused_iq2` 的 2 槽口径 | 归约到 `unused_iq_uop`（单次 XOR） | 死代码 |
| `ren_stash` 计数器 + 每拍整体移位 | **环形缓冲**（`st_wptr - st_rptr` 导出占用） | 计数器会与指针漂移（ROB `occ` 同类缺陷） |
| 本地 `IQ_DEPTH = 16` | `openpif_core_defs_pkg::IQ_DEPTH`(32) | 本地常量遮住 pkg，4 发射下 2 拍就顶满 |

---

## 9 断言（仿真常驻，`ifndef SYNTHESIS`）

| 断言 | 判据 |
|---|---|
| `[ASSERT-IQ-BUDGET]` | 控制流类独占该拍；旁路槽里永不出现控制流类项 |
| `[ASSERT-ISS-ORDER]` | (a) 同拍入 EX0 的项比同拍入槽的项老；(b) 新入槽项比已有槽内项老 |
| `[ASSERT-EX-WB-SAFE]` | 旁路槽写回时，EX0/MEM/WB 里没有更老项、没有可能 trap 的老项 |
| `[ASSERT-ISS-ACCEPT]` | `pop_n == EX0 收的条数 + 入槽条数`（出队必须有着落） |
| `[ASSERT-IQ-ACCT]` / `[ASSERT-OCC]` | 队列/ROB 占用守恒（既有） |
| `[ASSERT-STASH-OCC]` | 换名 stash 占用 ≤ 深度（环形缓冲） |

> 冲刷与旁路槽**没有同拍判据**可用（冲刷拍看到的 `sx_busy` 是冲刷前状态），
> 其保护是 §5 的逐槽判据；失效形态由 ROB 头部不 `done`（`[ASSERT-OCC]`/超时）暴露。

---

## 10 实测（<EDA_NODE> VCS，4 态，2026-11-16）

| 用例 | cycles | iss_max | multi_ex | ret_max |
|---|---|---|---|---|
| `m1_boot` | 1625 | 3 | 26 | 2 |
| `m1_rvc` | 4486 | 3 | 110 | 2 |
| `m2_exc` | 555 | 2 | 3 | 1 |
| `m3_fault` | 2004 | 3 | 33 | 2 |
| `m3_csr_cov` | 3558 | 3 | 70 | 2 |
| `m3_fp_cov` | 1500 | 2 | 5 | 1 |
| `m3_xt_pair` | 15134 | 3 | 79 | 3 |
| `m2_issue` | 2845 | 3 | 87 | 2 |

全部 `PASS` + 签名 `MATCH`；`[ASSERT-*]` 零行。

**`m5_coremark_i1`（i1 影像，hex sha1 `8339be03e932ab8c`，`--max-cycles 4000000`）：**
根因修复 `d8a8edba`（`rob_flush_idx` 漏 `ex_redirect` 一支 ⇒ 每次重定向把整条在飞流水作废）
之后，实测 **1,657,756 拍跑完**（`ret_tot=355259`、`multi_ex=47261`、`iss_max=3`、`ret_max=3`、
`[ASSERT-*]` 零行），**比单发射基线 2,548,530 拍快 35%** —— 这是 4 发射第一次实测到真实提速。
**已 PASS**：`RESULT m5_coremark_i1 PASS 1,659,877`（写回门精确化为「更老项 + 寄存器冲突」后，
比「队列非空」版的 1,662,319 又快 0.15%；单发射基线 2,548,530）。

> 最后一段是 **TB 观测口径** 的缺陷（不是 RTL）：程序用 `sw 1,0(tohost)`（4 B）收尾，
> 而 TB 的 tohost 判据用 8 B 全等比较、且旧实现「以本次写地址读 8 B + 按本次地址起算
> wstrb」（写落在 `tohost+4` 时必错位）。实测 dmem 侧唯一命中窗口的写是
> `addr=0x80002000 wstrb=0x0F wdata=1`，完全正确。
> 修法（已入 TB）：以 `tohost_addr` 为基址读 8 B、按 `addr-tohost_addr` 平移字节，
> `pass` 只看低 32 位。

**`m5_coremark`（旧影像，`--max-cycles 4000000`）：未通过。** 观测事实（VCS，可复现）：

```
[TLSU] cyc=246955 pa=80100000 op=1 size=1 mempc=80001b1e    # 半字 store
MEMERR dmem address out of RAM 0x80100000                    # 比 RAM 末尾(0x800FFFFF)多 1 字节
RESULT m5_coremark FAIL 246967   （ret_tot=49127, multi_ex=11561, iss_max=3, ret_max=3）
```

笔迹：该地址之前是一串**步长 2 的连续半字 store**（`0x800FFF58/5A/5C` 与
`0x800FFFFC/FFFE/10000`），即某个缓冲区写入循环走到了 RAM 末尾再多一个元素；
2 槽基线跑满 4M 拍**从未**访问 `0x800FFFxx` 以上（`logs/sim/vcs/.../sim.log` 的 DMEM
trace 最大 `0x800FEFF8`），所以差异在**值**而不在访问次数。
排查已排除：L1D/L2 预取器（两个 `pf_vld` 在该拍均为 0，强制 `cfg_dpld=0` 结果不变）、
组退休 pc 端口（`o_retire_grp_pc` 曾因 `o_ret[].uop.pc` 恒 0 而无效，已改接 ROB 专用
输出并补齐 `rob_alloc_uop` 的 pc/insn/orig/len）。**未定位**。

### 旁路槽写回门的第四/第五条（「更老项还在队列里」→ 精确化为 WAW/WAR）

最终形态（`e11d89a5`）：冲突项 MUST **同时**满足 ①老于本项 ②与本项 `rd` 冲突
（`rd` 相同 = WAW，或其源等于本 `rd` = WAR）。
- 漏掉 ①（把更**年轻**的读者也算冲突）会互等：那个年轻项读的正是本项要写的寄存器
  （`ptag_pend` 已挡住它），本项等它离开队列、它等本项写回 ⇒ 全部用例 1M 挂死（实测）。
- 漏掉「寄存器冲突」这一层（改成「队列非空就拦」）虽正确但会串行化：m3_cov 的三条非法
  FP-store 各在 ID 被卡 13 拍；精确化后 m3_smmio 3083→2955、m3_pte_visibility 4985→4799。

### 旁路槽写回门的第四/第五条（原始形态：按队列非空）

`sx_wb` 除 `!older_may_trap` 与 EX0/MEM/WB 三级按 `seq` 的更老项判据外，**还必须有**
「更老项还在 `iq_alu0`/`iq_lsu` 队列里没发射」这两条。理由：旁路槽是「就地执行 + 直接
写架构堆」，它 `done` 后可以停很多拍；这期间一条更老的访存项可能还没发射，此时写 `rf_q`
会让那条更老的读着被年轻值覆盖的源。
实测（m3_smmio，530 拍）：`sw x0,0x40(s0)`@0x74（更老，仍在 LSU 队列）发射时读到
`s0=0x80000`，而更年轻的 `lui s0,0x80`@0x78 已在上一拍从旁路槽写回 ⇒ 地址 0x80004040
变成 0x80040（野地址）。补上这两条后该例与另外 6 例转绿。

### 直通项的 COP 字段 MUST 取 ID 级 `d_*`

`ex_is_cop_q/ex_cop_we_q/ex_cop_class_q/ex_cop_index_q` 若取 `id_ren_q.*`（RAT 换名结果），
因为 RAT 只带 ptag/rd/源、**不带 `is_cop`/`cop_*`**，COP 类直通项进 EX 时 `ex_is_cop_q=0`：
既不进 COP 队列、也不触发 `ex_cop_illegal` 的非法门控 = **静默执行**。
实测 m3_cov：custom-0 `0x0000000b`@0x80000240 非法却从未 trap（非法计数 9→8）。
配套：`d_pass_thru_eff = d_pass_thru && !d_illegal`（illegal 优先于直通），
`ex_pass_thru`/`iq_disp_vld`/`front_stall` 三个消费者统一用它。

### 调试方法论与两个已踩过的坑（2026-11-16）

1. **pc 探针的取源**：`[TEXS]/[TLSU]` 里的 `pc` 取 `ex_pc_q` / `mem_pc_q`，这就是 uop 携带的
   真实 pc（不是探针拼出来的）。核会**从任意 2 字节边界**取指（RVC），所以
   `pc % 4 == 2` 合法，不能据此判「半条指令」。
2. **hex 与 ELF 必须同源**：`m5_coremark` 的 committed `m5_coremark.hex` 与
   `build.sh` 重新编出的 `m5_coremark.elf` 在 `0x80001b1c` 等处**逐字不同**
   （hex `902300b6` / 重建 ELF `0107d79b`）⇒ 用重建 ELF 的 objdump 反推「指令边界」会
   得出错误结论（曾据此误判「从半条指令开始执行」）。**判指令边界只能以生成 hex 的那份
   ELF 为准**，或直接从 hex 按 `@addr` + little-endian 32-bit word 反解（本轮用后者自证）。
3. **tohost 判据 MUST 以 `tohost_addr` 为基址合并、且只看低 32 位**：程序常用
   `sw 1,0(tohost)`（4 B）收尾，8 B 全等比较会把「写得完全正确的 32 bit 收尾」判成
   fail code（i1 CoreMark 实测：dmem 写 `0x80002000 / wstrb=0x0F / wdata=1` 却红）。
4. **`[TRAPC]` 的 `ex_pc_q` 与「实际产生例外的 pc」差一条**（trap 在 EX 级提交时 pc 已被
   下一条占用）⇒ 不能拿「pc 列表」当「哪几条非法编码命中了」的集合判据，要用译码探针
   在 ID 阶段确认。
5. **`m5_coremark` 带 `skip` 文件**：它是性能跑分用例（`ITERATIONS=10`），
   按用例自述「不进 directed 强制回归；性能口径走 `--max-cycles` 加大 与 vendor_tb
   coremark（VCS 签核）」。因此它**不是** directed 硬判据；有 `expected.txt` 的用例
   （含 `m2_issue`）才是。

### 取舍 1：旁路槽只做「简单 ALU」，不复制 MEM/WB

把 4 个槽都做成完整 `EX→MEM→WB`（含 FPU/VEC/COP/XT/访存）需要把 MEM 级 ~45 个状态
字段复制 4 份，且 4 套 LSU/CSR/COP 的状态机必须互相仲裁 —— 一次性改完的风险与代价远超收益。
因此 lane0 保留完整流水，lane1..3 只放「单周期 ALU 类」，**写回单口 + 年龄仲裁**。
代价：`multi_ex` 的上限由「代码里连续的可并行 ALU 项」决定，浮点/向量/访存密集段无增益。

### 取舍 2：旁路槽绕开物理 PRF，直接写架构堆

旁路槽的操作数在发射拍从 `rf_q` 读、结果也只写 `rf_q`（+ 清 `ptag_pend` + 记 ROB 完成），
不占 `openpif_prf` 的 4 个写口。理由：整机的操作数/唤醒判据已经是「`ptag_pend` 清零 +
发射拍读 `rf_q`」，让旁路槽另走 PRF 写口会引入第二套身份门控与第二条唤醒广播。
代价：PRF 的 4 写口在当前接线下只用到主流水/Cop 侧；`ISSUE_LANES=4` 的「4 写口」
是能力储备，不是当前瓶颈。
