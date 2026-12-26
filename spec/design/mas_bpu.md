---
title: OpenPif（原 OPENPIF）分支预测单元微架构规格（BHT / BTB / IBP / RAS / L0BTB / 循环缓存）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [mas, bpu, bht, btb, ibp, ras, l0btb, loopbuf, mhcr, mhint, mcor, openpif]
related_docs:
  - mas_frontend.md
  - architecture.md
  - ../spec/sram_list.md
  - ../plan/wiring_req/bpu.md
  - assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）分支预测单元微架构规格

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

## 快速导航

| 想知道 | 看 |
|---|---|
| 手册怎么规定（§7.2.3–§7.2.8、§19.4.1） | §1 |
| 结构框图与预测优先级 | §2 |
| BHT/BTB/IBP/L0BTB 的索引、位宽、替换策略 | §3 |
| RAS 12 层的 push/pop 与回滚 | §4 |
| 32B 循环加速缓存器 | §5 |
| MHCR/MHINT/MCOR 的位语义 | §6 |
| 什么时候训练、GHR 口径 | §7 |
| 端口清单 | §8 |
| 命中率基线（m5 定向） | §9 |
| 验证与覆盖率口径 | §10 |
| 与其它 MAS 的关系 | §11 |
| 假设与未决项 | §12 |

本文件是 B-04（分支预测全套）的模块级 MAS，展开 `mas_frontend.md` §3 的 BPU
block：`openpif_bpu`（`rtl/core/openpif_bpu.sv`）与 `openpif_loopbuf`
（`rtl/core/openpif_loopbuf.sv`）。块边界与冻结参数**不改动**（`architecture.md`
§2/§3、`openpif_params_pkg` §4）。旧文口径：BHT 64Kb BI-MODE（1024×64 + 128×16）、
as-built：**BTB 4096 项 2 路**、uBTB 256、TAGE（4 张 tagged 表 + T0 基表，~120 Kb）、ITTAGE 256、
**RAS 32 层**、loop buffer **512 B / 128 uop**、fastjump 4 项；无 BI-MODE BHT。`@spec-ref rtl/common/openpif_params_pkg.sv:196-202`
（旧文「BTB 1024/2048、BHT 64Kb、RAS 12、循环缓存 32B」为手册口径，保留作需求追溯。）

**取证约定**：用户手册 = R3S1（442 页），写作 `R3S1 §x.y（PDF pNN）`。
手册未规定处标 **UNKNOWN** 并给编号（§12），实现取舍标 **【设计选择】** 并给
`A-BPU-xx`；与 `spec/ip/sram_list.md`（宏几何）冲突时以 spec 为准。

## 1 手册依据一览

| 结构 | 手册条目 | 手册给出的参数 | 本实现的落地 |
|---|---|---|---|
| BHT（方向） | §7.2.4（p89） | 64Kb、BI-MODE（跳转/非跳转预测器 + 选择器）、1 条/拍、按分支历史 + 当前分支地址索引；覆盖 BEQ/BNE/BLT/BLTU/BGE/BGEU/C.BEQZ/C.BNEZ | §3.1 |
| BTB（目标） | §7.2.5（p89） | 1024/2048 可配、2 路、按低位 PC 替换、维护 I-cache 路预测信息、按部分 PC 索引；覆盖上述 8 条 + JAL/C.J | §3.2 |
| IBP（间接） | §7.2.6（p89–90） | 256 项、按分支历史离散同一间接分支的多个目标；覆盖 JALR（rs1 非 X1/X5）、C.JALR（rs1 非 X5）、C.JR（rs1 非 X1/X5） | §3.3 |
| RAS（返回） | §7.2.7（p90） | 12 层，超出即预测错误但不抛异常；表 7.1 决定 push/pop | §4 |
| L0BTB（快速目标） | §7.2.8（p90） | 取指第一级、记录**连续跳转的第二跳**地址与目标、至少省 1 拍；覆盖 8 条条件分支 + JAL/C.J + 函数返回 | §3.4 |
| 循环缓存 | §7.2.3（p89） | 32B，命中时直接从缓存取指令**与跳转目标**，关闭 I-cache/BHT/BTB 访问；`MHINT.LPE` | §5 |
| 使能/清空 | §19.4.1.2/3/6（p395–402） | `MHCR.{IE,DE,WA,WB,RS,BPE,BTB,IBPE,WBR,L0BTB,SCK}`、`MCOR.*_INV`、`MHINT.{IPLD,LPE,IWPE,SRE,DPLD,AMR,...}` | §6 |

## 2 结构与数据通路

```text
        F 级（指令已取回的那一拍查询，组合出预测）
  PC ──┬──> L0BTB(4)  ─┐
       ├──> loopbuf(32B)─┤
       ├──> RAS(12)      ├──> 优先级选择 ──> pred_taken / pred_target / 命中标志
       ├──> IBP(256×23)  │                     │
       └──> BTB(1024/2048) + BHT(64Kb) ┘        └──> pc_q（转向） + 预测边带
                                                          │
  EX（分支解析）──> 预测校验（不一致则重定向）              │
                 └──> 训练总线（1 条/拍）：BHT 计数器/选择器、BTB 目标、IBP 目标、L0BTB
  退休/取指侧 ──> RAS push/pop（投机，flush 回滚到已提交影子栈）
```

- **一个取指组最多 1 次预测跳转**（§7.2.4「每周期支持一条分支结果预测」）；
  预测 taken 后本组截断、`pc_q` 换向。
- 预测结果随指令带到后端：`pred_taken/pred_target/bht_hit/btb_hit/ibp_hit/ras_hit/
  l0_hit/loop_hit/ghr`（`mas_frontend.md` §3.3 的边带定义；本模块端口同名）。

## 3 结构与索引

### 3.1 BHT（64Kb BI-MODE）

对应 `sram_list.md` SRAM-16 的两片宏。**两片承担不同角色**（手册「由预测器和
选择器两部分组成」）：

| 片 | 几何 | 本实现的用法 |
|---|---|---|
| mem0 | 1024 × 64 | 方向预测器。每 4 bit 一个分支槽，一字 8 槽（高 32 bit 保留）：`{ctr_nt[1:0], ctr_t[1:0]}` |
| mem1 | 128 × 16 | 选择器。每 bit 一个槽（16 槽/字） |

索引（**A-BPU-01**，手册未给位宽）：

```text
mem0: set  = PC[12:3] ^ GHR[9:0]      slot = PC[2:0]
mem1: set  = PC[12:6] ^ GHR[6:0]      slot = PC[5:2]
dir_t = (ctr_t  >= 2)      # 跳转预测器
dir_nt= (ctr_nt >= 2)      # 非跳转预测器
dir   = sel ? dir_nt : dir_t
```

- 计数器初值 `01`（弱 not-taken）；选择器初值 0（先信任跳转预测器）。
- 训练（退休）：taken → `ctr_t+1 / ctr_nt-1`；not-taken → 反之（2 bit 饱和）。
- 选择器只在两个预测器**方向不一致**时改写为「本次正确的那个」，一致时保持
  （避免抖动）；1 bit 无置信度，属手册位图不可读下的最小实现（**A-BPU-01**）。
- 8 槽/字的取法使同一 8B 窗口内的多条分支互不别名；跨 8KB 的 PC 别名。

### 3.2 BTB（1024/2048，2 路）

| 字段 | 位宽 | 说明 |
|---|---|---|
| data | 44 | `{tag[19:0], target[23:0]}`（tag = `PC[23:4]`） |
| cfg | 22 | `[0]`valid `[1]`way_pred `[2]`is_cond `[3]`is_jal `[4]`is_call `[5]`is_ret `[6]`is_indirect `[21:7]`保留 |

- `set = PC[clog2(ENTRIES/2)+1 : 2]`（1024 → `PC[10:2]`，2048 → `PC[11:2]`）。
- 命中 = `valid && (tag == PC[23:4])`；命中后目标 = `{PC[63:24], target[23:0]}`。
- 替换：命中即原地更新 → 否则最低位空 way → 否则按**低位 PC**（`PC[1]`）选
  （§7.2.5「根据分支指令低位 PC 选择替换」）。
- 训练：条件分支 **taken** 与 JAL（恒 taken）在退休点分配/更新（**A-BPU-03**）。
- 目标只存 24 bit 低位：**分支与目标必须同处一个 16MB 区段**，跨区段时预测落空
  （多一次误预测，架构不可见；真值由 EX 校验兜底）。

### 3.3 IBP（间接分支预测器）

- SRAM-18 = 256 × 23，存目标低位 23 bit；另有 256 × （16 bit tag + valid）触发器
  （**A-BPU-02**：宏无位写使能且手册未给 tag 字段，tag/valid 落触发器）。
- `idx = GHR[7:0] ^ PC[11:4]`，`tag = PC[23:8]`；目标 = `{PC[63:23], target[22:0]}`
  （同一 8MB 区段假设）。
- 只对「JALR 且 rs1 非 X1/X5」查询与训练（§7.2.6）；命中即预测 taken。
- 同一间接分支的不同目标靠不同 GHR 落到不同项（§7.2.6 的「离散」语义）。

### 3.4 L0BTB（快速跳转目标预测器）

- 4 项全相联 `{pc, target}` + 轮转替换（项数手册未给，**A-BPU-04**）。
- **装入判据（连续跳转）**：退休侧记录「上一条提交的跳转的目标」`prev_jmp_tgt`；
  当前提交的跳转 PC == `prev_jmp_tgt` 时，把 `{pc, target}` 装入 L0BTB 并把
  `prev_jmp_tgt` 更新为本条目标。这就是 §7.2.8「连续跳转的第二条跳转指令的地址
  和跳转的目标地址」的 as-built。
- 命中时在预测优先级最高位发起转向（「在第一级发起跳转」）。

## 4 RAS（12 层）

表 7.1 的移位实现（`link` = X1/X5）：

| `rd` link | `rs1` link | `rs1 == rd` | 动作（取指侧 decode） |
|---|---|---|---|
| 否 | 否 | — | 无 |
| 否 | 是 | — | pop |
| 是 | 否 | — | push |
| 是 | 是 | 0 | push + pop |
| 是 | 是 | 1 | push |

```text
fe_ras_push = (is_jal || is_jalr) && rd_link
fe_ras_pop  = is_jalr && rs1_link && !(rd_link && rd == rs1)
```

- push 值 = `PC + len`（返回地址）；push+pop 同拍时**先弹后压**（复用刚释放的槽）。
- 第 13 层：不再 push（`ras_sp` 饱和在 12），此后 pop 拿到的仍是第 12 层，
  表现为「目标预测错误」，**不抛异常**（§7.2.7）。
- 空栈 pop：不预测（保持顺序取指），不产生任何异常。
- **投机 + 回滚**（**A-BPU-05**）：push/pop 在取指接收点（`fe_fire`）发生；另维护
  一份已提交栈影子（`ras_cmt_q/ras_cmt_sp_q`，退休点更新），任何重定向
  （`flush_younger`）把投机栈**整体**回滚到影子栈。这样错误路径既不会残留栈项，
  也不会污染已提交项。
- `MHCR.RS=0`：不 push/pop，也不做返回预测（手册：返回栈关闭）。

### 4.1 实现偏差与本轮实测（I-177，2026-11-24）

**RTL 与本节规格的最大偏差：缺 A-BPU-05 的回滚影子栈。**
MAS 要求 push/pop 在取指接收点发生、并用**已提交影子栈**在每次重定向时整体回滚；
RTL 落地的是「32 层 + 4 检查点 + 8 项撤销日志」，而 `core_top` 的
`bpu_chk_valid` 恒 0（I-70 定案）⇒ 检查点从不分配 ⇒ 回滚路径实际不存在。
在此前提上无论把更新放在哪一侧都不成立，实测如下（CoreMark i1，基线
`236,358` 拍 / `ret_tgt hot=1,418/1,418` 全错）：

| 变体 | 做法 | push / pop | `ret_tgt hot` | i1 拍 |
|---|---|---|---|---|
| 现状 | F3 投机 push（仅 JAL）/ F3 pop | 43,166 / **0** | 1,418/1,418 | 236,358 |
| fix1 | 修分类：`is_ret && JALR → BTYPE_RET` | 50,553 / 16,702 | 1,990/1,990 | 236,588 |
| fix2 | fix1 + 更新改回 **E1 解析序** | 2,172 / 2,296（平衡） | 1,858/1,858 | 237,726 |

两条机理（探针 VERIFIED）：
1. **F3 投机 push 无回滚 ⇒ 必然饱和**：`f3_act_vld` 对"被取到但未执行"的块也动作，
   push 50,553 而实际执行 call ≈ 2.2k（**23× 超发**）⇒ 32 层栈立刻满（`ras_ptr=32`，
   栈顶是早期陈旧值 `0x8000002c`），`KEEP_ON_NO_CHK=1` 又关掉了"重定向清栈"。
2. **E1 解析序太晚**：CoreMark 热函数是叶子小函数（`cmp_idx` 3–5 条），ret 在 call
   之后 2–4 拍就被取到，而 push 要等 call 在 E1 解析 ⇒ ret 取指时 `ptr=0`。

**另一个真实缺陷（分类）**：`core_top` 的 `br_op_to_btype()` 只有 COND/JAL/JALR 三档，
而 `ret` 的编码是 `jalr x0,0(x1)` ⇒ 训练侧 `BPU_BTYPE_RET` **从未出现**：uBTB/FTB 把
ret 存成 JALR、ITTAGE 也把 ret 当 JALR 学（`ittage_misp=13,293 ≈ ret_tgt=13,236` 逐值吻合），
RAS 的 pop 条件恒假。

### 4.2 uBTB 容量 vs 覆盖（I-178 实测，2026-11-24）

CoreMark i1 的 **443 个 distinct taken 分支 PC** 超过 uBTB 的 256 集合（别名 141 组），
但**把条目扩到 512 并不提升覆盖**：`taken_without_f1_pred` 仅 26.1% → 26.2%
（8,194/31,317），i10 只快 **0.058%**（2,098,051 → 2,096,829，+18,176 b）。
⇒ 结论：这些 PC 大多**本来就在表里**，是被 `conf` 软失效/别名暂时挤掉后由 F3 兜底；
**容量不是覆盖瓶颈，以后不要再为 uBTB 容量花面积**。真正该做的是 §4.1 的 RAS 语义
（RET）与前端改道策略，不是加表。

**为什么"按 `ret_pc` 的返回目标缓存（2-way）"也不成立**（2,282 个 ret 样本 / 1,435 次误预测）：

| 每个 `ret_pc` 的 distinct 目标数 | `ret_pc` 数 | 样本数 | 误预测 | 占比 |
|---|---|---|---|---|
| 1 | 18 | 456 | 28 | 2.0% |
| 2 | 8 | 352 | 192 | 13.4% |
| **3+** | 11 | 1,474 | **1,215** | **84.7%** |

头部错例：`ret_pc=0x80002d76` distinct=8 / 806 样本 / 701 错；`0x800039a0` distinct=**25** / 264 / 194。
"相邻样本目标切换"= 1,455 ≈ 误预测 1,435 ⇒ **错例本质是"上次目标"在切换点必然错**，
不是缺容量；2-way 的理论上界只有 15.3%，且 set 内无法在不知调用者的情况下选路。

⇒ 结论：**RET 目标只能按"调用深度/上下文"（= RAS 语义）解决，而 RAS 必须补回
A-BPU-05 的回滚影子栈**（或按深度索引重设计）。台账 `I-177`，blocked-by `I-70`。
本轮不合并 fix1/fix2（都是负收益：+230 / +1,368 拍）。

## 5 循环加速缓存器（32B）

- 命中判据：`PC[63:5] == base[63:5]`（32B 区段）+ `MHINT.LPE`。
- 命中输出：`o_insn/o_len`（直接给指令字，16 bit 指令零扩展）、`o_last`（该 PC 是
  回跳分支）、`o_target`（回跳目标）。
- 装入判据手册只说「检测到短循环指令序列」→ **A-BPU-06**：同一 32B 区段被连续
  取全（两次 16B）且区段内出现「向后且目标仍在同一区段」的 taken 分支时装入；
  单项直接映射（深度未给）。
- 失效：`fence.i`、`ICACHE.IALL/IPA`、`MCOR.BHT_INV`（**A-BPU-07**）。
- 预测优先级第二位（§7.2.3：命中时关闭 I-cache/BHT/BTB 访问）。

## 6 配置位与清空

| 位 | 语义 | 消费者 | 位号 |
|---|---|---|---|
| `MHCR.BPE` | 预测跳转总开关（门控整条优先级链） | `i_cfg_bpe` | bit4（**A-BPU-12**） |
| `MHCR.BTB` | 分支目标预测（含 FAST 立即数路径） | `i_cfg_btb` | bit5 |
| `MHCR.IBPE` | 间接分支预测 | `i_cfg_ibpe` | bit6 |
| `MHCR.RS` | 返回地址栈 | `i_cfg_rs` | bit3 |
| `MHCR.L0BTB` | 第一级目标预测 | `i_cfg_l0btb` | bit8 |
| `MHCR.WBR` | 写突发（本模块不消费，固定 1） | — | bit7 |
| `MHINT.LPE` | 循环加速 | `i_cfg_lpe` | bit4（**A-BPU-13**） |
| `MHINT.IWPE` | I-cache 路预测（BPU 输出 `way_pred`） | `i_cfg_iwpe` | bit5 |
| `MCOR.BHT_INV/BTB_INV/IBP_INV/L0BTB_INV` | 写 1 启动清空、完成清 0 | `i_inv_*` → `o_inv_done` | bit3/4/5/6（**A-BPU-13**） |

清空为**单拍完成**（手册说「操作完成时清 0」，未规定扫描粒度）：`o_inv_done`
与置位同拍寄存，CSR 依此把对应位清 0。BHT 清空同时把 GHR 归零。

`MHCR` 复位值 `0x11FF` ⇒ bit0–8 全 1 ⇒ 复位后 IE/DE/WA/RS/BPE/BTB/IBPE/WBR/L0BTB
全部为 1，与本表的位号假设自洽。`MHINT` 复位值手册未给，取 `0`（保守：循环加速/
路预测关闭，行为与无 BPU 版本一致）。

## 7 更新时机

| 事件 | 更新对象 | 时机 | 依据 |
|---|---|---|---|
| 条件分支方向 | BHT 计数器 + 选择器 + GHR | 退休提交点，1 条/拍 | §7.2.4；**A-BPU-08** |
| 分支目标 | BTB 分配/替换（taken 的条件分支与 JAL） | 退休提交点 | §7.2.5 |
| 间接目标 | IBP 项（tag/valid/目标低位） | 退休提交点 | §7.2.6 |
| 连续跳转 | L0BTB 装入（成对） | 退休提交点 | §7.2.8 |
| 调用/返回 | RAS push/pop | 取指接收点（投机）+ 冲刷回滚 | §7.2.7 |
| 路预测 | BTB 表项内 1 bit | 随目标更新（`i_upd_way_pred`） | §7.2.5 |

**GHR 口径（A-BPU-08）**：GHR 16 bit，只在条件分支提交时移位；BHT/IBP 的索引
在「取指查询」与「提交训练」两处都用**当前已提交 GHR**。取指超前于提交时两处
索引可能不同（同一分支被训练到另一项）——这是别名，只影响命中率；本核是单发射
顺序流水，错配窗口很短。真值由 EX 校验兜底，故不影响正确性。

## 8 接口（`openpif_bpu`）

| 组 | 信号 | 方向 | 说明 |
|---|---|---|---|
| 配置 | `i_cfg_bpe/btb/ibpe/rs/l0btb/lpe/iwpe` | I | §6 的 7 个开关 |
| 查询 | `i_fe_vld/pc/insn/len/fire` | I | 指令已取回当拍；`len=2/4`（RVC 由模块内 `openpif_rvc_expand` 归一） |
| 循环 | `i_loop_hit/i_loop_target` | I | 循环缓存命中（模块内做 LPE 门控与优先级） |
| 预测 | `o_pred_taken/target`、`o_*_hit`、`o_pred_is_call/ret/indirect` | O | 组合输出，当拍有效 |
| 路预测 | `o_way_pred/o_way_pred_vld` | O | 受 IWPE 门控；`vld=0` 时调用方送 `2'b00` |
| 观测 | `o_ghr/o_ras_sp` | O | 诊断/覆盖率 |
| 冲刷 | `i_flush_vld` | I | 任意重定向 → 投机栈回滚 |
| 训练 | `i_upd_vld/pc/len/is_cond/is_direct/is_indirect/taken/target/is_call/is_ret/way_pred` | I | 退休点 1 条/拍 |
| 清空 | `i_inv_bht/btb/ibp/l0`、`o_inv_done` | I/O | §6 |

`openpif_loopbuf` 接口见 `wiring_req/bpu.md` §5（查询 + 一次性装入 + 失效）。

## 9 性能模型与基线（命中率）

`verification/testcases/directed/m5_bpu/`（`run_m5_bpu.sh`）用 6 种形态 × 3 配置做同激励对照。
当前基线（2026-11-13，Verilator 5.054）：

| 形态 | 1024+FAST | 1024+无FAST | 2048+FAST |
|---|---|---|---|
| P1 紧凑循环（BHT 方向） | 94.0% | 94.0% | 94.0% |
| P2 嵌套循环 | 85.9% | 85.9% | 85.9% |
| P3 调用链/返回（RAS） | 100% | 50.0% | 100% |
| P4 间接分派（IBP，4 目标） | 78.1% | 78.1% | 78.1% |
| P5 连续跳转链（L0BTB） | 100% | 100% | 100% |
| P6 BTB 冲突压力（1100 站点） | 1024/1100 命中项 | 1024 | **1100** |

读法：
- P3 的 50% 是**对照证据**：无 FAST 时调用目标只能靠 BTB，冷启动正确率减半。
- P6 直接量 `btb_hit`（不是预测正确率）：FAST 路径会用立即数补出目标，只看正确率
  会把容量差异掩盖掉。1024 配置在第 3 项进同一 set 时按低位 PC 替换掉 way0，
  1024/1100 与「512 set × 2 way」的容量算术完全一致。
- 稳态命中率 ≈ BHT 方向预测上限（§7.2.4 单模 2 bit 计数 + 1 bit 选择器）与
  暖机长度共同决定；P1/P2 的 6%/14% 缺口主要在 GHR 轮转的前 2 圈。

## 10 验证

| 层次 | 位置 | 判据 |
|---|---|---|
| 单元 | `verification/tb/unit/tb_openpif_bpu.sv` + `run_bpu_unit.sh` | 12 组正/负向：BHT 索引/别名、BTB tag/2 路/替换、1024 vs 2048、IBP 多目标、RAS LIFO/饱和/flush 回滚/RS=0、L0BTB、MCOR 清空、BPE/BTB/IBPE/LPE/IWPE 门控、循环缓存命中/越界/失效、命中率对照 |
| 定向性能 | `verification/testcases/directed/m5_bpu/{tb_m5_bpu_perf.sv,run_m5_bpu.sh}` | §9 的表格 + 阈值断言（P1≥85%、P3=100%、P6 2048>1024 且 1100/1100） |
| core 级定向 | `verification/testcases/directed/m5_bpu/m5_bpu.hex`（源码 `m5_bpu.S`，工具链汇编 + `gen_hex.py` 交叉校验；golden `expected.txt` 由 ISS 生成） | 后向分支 + call/ret + 间接跳转的自校验程序（67 条退休、实测 683 拍 PASS）：`acc` 必须为 80，签名 `sig[0..2] = {80, 0, 0x5a5}` 与 ISS golden 逐字比对（`signature: MATCH`）；任何「预测被当成架构状态」的错误都会改变 `acc`/签名或跳过毒化指令判据 |
| 集成 | `utils/regress.sh --jobs 3` + `--sim vcs` | 预测对架构不可见 ⇒ 原有 46 例应全绿（本模块接线由 `plan/wiring_req/bpu.md` §4 的 EX 级预测校验保证） |
| Lint | `utils/rtl_lint.sh --path rtl` | 0 error / 0 warning |

覆盖率口径：BHT/BTB/IBP/L0BTB/RAS/loopbuf 的命中分支、清空分支、配置关闭分支
在本模块单测中均已至少命中一次（正+负向成对）。

## 11 与其它 MAS 的关系

- `mas_frontend.md` §3：本文件是其 BPU 章节的**实现级展开**（优先级、索引、训练
  时机、RAS 表与手册一一对应；差异只在本文件 §12 的假设项）。
- `mas_memory.md` §4.5/§7.2.2：`MHINT.IWPE/IPLD` 的 L1I 侧消费方；本模块只提供
  `way_pred` 位（IWPE=1 且 BTB 命中时有效）。
- `mas_backend.md`：`MHCR/MCOR/MHINT` 的 CSR 位号与读写权限（本模块只消费输出）。

## 12 假设与未决项

| 编号 | 内容 | 影响 | 关闭条件 |
|---|---|---|---|
| A-BPU-01 | BHT 索引/slot 划分与选择器 1 bit（手册位宽 UNKNOWN，§11 U-FE-4） | 只影响命中率 | 厂家 RTL 或手册位图可读 |
| A-BPU-02 | IBP 的 tag/valid 落触发器（SRAM-18 只有 23 bit 数据） | 面积略增 | 同 U-13 |
| A-BPU-03 | BTB 只在 taken 时分配（not-taken 分支不占项） | 冷启动 miss 多一次 | 性能调优时可改 |
| A-BPU-04 | L0BTB 4 项全相联 + 轮转替换（项数 UNKNOWN，§11 U-FE-9） | 同上 | 同上 |
| A-BPU-05 | RAS 投机 + 已提交影子栈（manual 未给回滚机制） | 必须（正确性） | 无需关闭 |
| A-BPU-06 | 循环缓存装入判据（手册只说「检测到短循环」） | LPE 命中率 | 同上 |
| A-BPU-07 | 循环缓存失效源含 `MCOR.BHT_INV` | 保守 | — |
| A-BPU-08 | GHR 只在提交点更新，索引用已提交 GHR | 命中率（别名） | 加 GHR checkpoint 可改 |
| A-BPU-09 | BTB 目标存 24 bit / IBP 目标存 23 bit（宏位宽） | 跨区段分支预测落空 | 宏定制 |
| A-BPU-10 | 循环缓存单项直接映射（深度 UNKNOWN，§11 U-06） | 只装一个循环体 | 手册补充 |
| A-BPU-11 | 32B 区段内的 32 位指令不跨区段（IFU 装入口径） | 装入判据 | — |
| A-BPU-12 | `MHCR` 新增位的位号（bit3 RS / bit4 BPE / bit5 BTB / bit6 IBPE / bit8 L0BTB） | 与复位值 0x11FF 自洽 | 位图可读 |
| A-BPU-13 | `MCOR` 位号（bit3/4/5/6）与 `MHINT.LPE`=bit4、`IWPE`=bit5 | 软件可见 | 位图可读 |
| U-1 | BTB 里 `way_pred` 的训练源（IFU 无「目标行命中路」反馈） | `IWPE=1` 时路预测恒 way0 | L1I 增加 `o_rsp_way` |

## 13 需求表（REQ）

> 每条 = 一条可独立验证的能力断言，内容取自本文件 §3–§7 的既有条文。手册未给位宽/项数的
> 结构（`A-BPU-01/02/04/06/10`）只断言「该结构可被正确索引/训练/清空」，不断言具体位宽等于手册值；
> 手册未规定处见 §14 的「未决（不进 REQ）」。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| REQ-BPU-BPU-01 | 一个取指组最多产生 1 次预测跳转；预测 taken 后本组截断且 `pc_q` 当拍换向 | BPU | AC-BPU-01 |
| REQ-BPU-BPU-02 | 预测优先级固定为「L0BTB > 循环缓存 > RAS > IBP > BTB+BHT > 顺序」，同级只出一个转向 | BPU | AC-BPU-02 |
| REQ-BPU-BPU-03 | BHT 为 64Kb BI-MODE 双片：方向片 1024×64（每字 8 槽、`{ctr_nt,ctr_t}` 各 2 bit）、选择器片 128×16（每 bit 一槽），索引与槽位按 `PC`+`GHR` 展开且同 8B 窗口内多条分支互不别名 | BPU | AC-BPU-03 |
| REQ-BPU-BPU-04 | 方向判定 `dir = sel ? dir_nt : dir_t`（计数器 ≥2 判 taken）；两计数器初值 `01`、2 bit 饱和训练双向增减，选择器初值 0 且仅在两预测器方向不一致时改写为本次正确者 | BPU | AC-BPU-04 |
| REQ-BPU-BPU-05 | BTB 支持 1024 与 2048 两种表项配置、均为 2 路组相联；命中 = valid ∧ tag 相等，目标 = `{PC[63:24], target[23:0]}`，且表项携带 `way_pred`/`is_call`/`is_ret`/`is_indirect` 位 | BPU | AC-BPU-05 |
| REQ-BPU-BPU-06 | BTB 三级替换：命中原地更新 → 有空 way 时用空 way → 否则按低位 PC（`PC[1]`）选择被替换 way | BPU | AC-BPU-06 |
| REQ-BPU-BPU-07 | IBP 为 256 项、只对「JALR 且 rs1∉{X1,X5}、C.JALR、C.JR」查询与训练；同一间接分支的不同目标因 GHR 不同落到不同项，命中即预测 taken | BPU | AC-BPU-07 |
| REQ-BPU-BPU-08 | RAS 深 12 层，按表 7.1 五种 `rd`/`rs1` link 组合执行 push/pop；push 值 = `PC+len`，push+pop 同拍时先弹后压 | BPU | AC-BPU-08 |
| REQ-BPU-BPU-09 | RAS 边界行为：第 13 层不再 push（栈指针饱和在 12），此后 pop 取第 12 层并表现为目标预测错误；空栈 pop 不预测；两种情形均不抛异常 | BPU | AC-BPU-09 |
| REQ-BPU-BPU-10 | RAS 为投机更新：push/pop 在取指接收点发生，并维护已提交影子栈；任意重定向把投机栈整体回滚到影子栈，错误路径不残留也不污染已提交项 | BPU | AC-BPU-10 |
| REQ-BPU-BPU-11 | L0BTB 在预测最高优先级发起转向：退休侧以「上一条提交跳转的目标 == 当前提交跳转 PC」为装入判据成对装入，命中时在第一级给出目标 | BPU | AC-BPU-11 |
| REQ-BPU-BPU-12 | 配置位门控完整：`MHCR.BPE` 关闭整条预测链，`BTB`/`IBPE`/`RS`/`L0BTB` 分别关闭对应结构（关闭后行为等价于该结构永不命中），`MHINT.LPE`/`IWPE` 分别门控循环缓存与路预测输出 | BPU | AC-BPU-12 |
| REQ-BPU-BPU-13 | `MCOR.BHT_INV/BTB_INV/IBP_INV/L0BTB_INV` 写 1 启动清空，清空单拍完成并同拍寄存 `o_inv_done` 供 CSR 清 0；BHT 清空同时把 GHR 归零 | BPU | AC-BPU-13 |
| REQ-BPU-BPU-14 | 训练只在退休提交点发生、1 条/拍；GHR 为 16 bit 且只在条件分支提交时移位，BHT/IBP 的查询与训练共用同一已提交 GHR | BPU | AC-BPU-14 |
| REQ-BPU-BPU-15 | 路预测输出 `o_way_pred`/`o_way_pred_vld` 受 `IWPE` 门控，`vld=0` 时调用方按 `2'b00` 处理；`IWPE=0/1` 功能等价 | BPU | AC-BPU-15 |
| REQ-BPU-BPU-16 | 预测结果对架构不可见：任意误预测（含 BTB 跨 16MB 区段落空、IBP 跨 8MB 区段落空）只增加拍数，不改变退休结果与签名 | BPU | AC-BPU-16 |
| REQ-BPU-BPU-17 | 定向性能基线达标：P1（紧凑循环）≥85%、P3（调用链/返回）在有 FAST 路径时为 100%、P6 在 2048 配置下 `btb_hit` 覆盖 1100/1100 个站点且优于 1024 配置 | BPU | AC-BPU-17 |
| REQ-BPU-LOOPBUF-01 | 32B 循环缓存命中判据为 `PC[63:5] == base[63:5]` 且 `MHINT.LPE=1`；命中时直接输出 `o_insn`/`o_len`（16 位指令零扩展）、`o_last`（该 PC 为回跳分支）与 `o_target` | BPU | AC-BPU-LOOPBUF-01 |
| REQ-BPU-LOOPBUF-02 | 装入判据为「同一 32B 区段被连续取全且区段内出现向后、目标仍在同区段的 taken 分支」，单项直接映射（新装入替换旧项） | BPU | AC-BPU-LOOPBUF-02 |
| REQ-BPU-LOOPBUF-03 | 循环缓存被 `fence.i`、`ICACHE.IALL/IPA`、`MCOR.BHT_INV` 失效，失效后同地址重新按 I-cache 路径取指而不命中 | BPU | AC-BPU-LOOPBUF-03 |

## 14 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| AC-BPU-01 | 组内单次预测与截断 | 同一取指组注入两条 taken 分支：只产生 1 条预测、`pc_q` 当拍换向，组后部不含跳转目标之后的顺序指令（SVA） | R3S1 §7.2.4（PDF p89）；MAS §2 |
| AC-BPU-02 | 预测优先级 | 让多个结构同拍命中（L0BTB+loopbuf+RAS+IBP+BTB），输出转向与优先级表一致；逐级关闭后次高者接管 | R3S1 §7.2.3/§7.2.6/§7.2.8（PDF p89–p90）；MAS §2 |
| AC-BPU-03 | BHT 索引与不别名 | 按 `(PC,GHR)` 网格写入并读回：同 8B 窗口内 8 条不同分支互不干扰；跨 8KB 的 PC 允许别名（与假设一致） | R3S1 §7.2.4（PDF p89）；MAS §3.1（A-BPU-01） |
| AC-BPU-04 | 计数器与选择器状态机 | 冷启动 not-taken 预测（初值 01/0）；连续 taken 至饱和不回绕；两预测器方向不一致时选择器被改写、一致时保持不变 | R3S1 §7.2.4（PDF p89）；MAS §3.1 |
| AC-BPU-05 | BTB 命中与字段 | 定向写入 `{tag,target,cfg}` 后按同 PC 命中并给出目标；tag 不等时不命中；1024 与 2048 两种参数下 set 索引范围各自正确 | R3S1 §7.2.5（PDF p89）；MAS §3.2 |
| AC-BPU-06 | BTB 替换 | 同 set 第三项装入时：先填空 way；两 way 有效后按 `PC[1]` 决定被替换 way（逐 way 观测替换计数） | R3S1 §7.2.5（PDF p89）；MAS §3.2 |
| AC-BPU-07 | IBP 多目标与过滤 | 同一 JALR 站点在 4 个不同 GHR 下预测 4 个不同目标；`rs1 ∈ {X1,X5}` 的 JALR 不查询也不训练 IBP | R3S1 §7.2.6（PDF p89–p90）；MAS §3.3 |
| AC-BPU-08 | RAS 五种联动 | 表 7.1 五种 `rd`/`rs1` 组合各 ≥1 例，push 值 = `PC+len`；push+pop 同拍后栈深不变且栈顶为本次 push 值 | R3S1 §7.2.7（PDF p90）；MAS §4 |
| AC-BPU-09 | RAS 饱和与空栈 | 13 次连续 call 后栈深停在 12、不再 push；随后 pop 取第 12 层且无异常；空栈 pop 后取指顺序继续且无异常 | R3S1 §7.2.7（PDF p90）；MAS §4 |
| AC-BPU-10 | RAS 回滚 | 在 call 之后制造重定向：投机栈回到影子栈（栈深与栈顶与已提交路径一致）；重复 1e4 次随机重定向后无栈项泄漏/污染 | MAS §4（A-BPU-05） |
| AC-BPU-11 | L0BTB 连续跳转装入 | 构造 `A→B→C` 连续跳转：第二次跳转命中 L0BTB 并在第一级给出目标；不相邻的跳转不装入 | R3S1 §7.2.8（PDF p90）；MAS §3.4 |
| AC-BPU-12 | 配置位门控 | `BPE=0` 时无任何 `pred_taken`；`BTB/IBPE/RS/L0BTB` 各自置 0 后仅该结构的 `*_hit` 恒 0；`LPE=0` 时无 `loop_hit`；`IWPE=0` 时 `way_pred_vld=0` | R3S1 §19.4.1.2/§19.4.1.6（PDF p395–p402）；MAS §6 |
| AC-BPU-13 | 清空与 done | 四个 `MCOR.*_INV` 各写 1：当拍完成，`o_inv_done` 单拍有效，随后同结构命中率为冷启动状态；BHT 清空后 `o_ghr==0` | R3S1 §19.4.1.3（PDF p397）；MAS §6 |
| AC-BPU-14 | 训练时机与 GHR | 退休总线 1 条/拍：错误路径分支不改变 BHT/IBP/GHR（先构造误预测再比对表项）；GHR 只在条件分支提交时移位、非分支/JAL 不移位 | MAS §7（A-BPU-08） |
| AC-BPU-15 | 路预测输出门控 | `IWPE=1` 且 BTB 命中时 `o_way_pred_vld=1` 并给出 way；`IWPE=0` 时 `vld=0`；两种配置下 core 级签名一致 | R3S1 §7.2.2（PDF p88–p89）；MAS §8 |
| AC-BPU-16 | 预测对架构不可见 | core 级 `m5_bpu` 自校验程序：67 条退休、`acc=80`、`sig[0..2]={80,0,0x5a5}` 与 ISS golden 逐字一致；跨区段分支场景签名不变（仅拍数变化） | MAS §10；MAS §3.2（A-BPU-09） |
| AC-BPU-17 | 命中率基线 | `run_m5_bpu.sh` 六形态 × 三配置：P1≥85%、P3（有 FAST）=100%、P6 2048 配置 1100/1100 且命中数 > 1024 配置 | MAS §9；MAS §10 |
| AC-BPU-LOOPBUF-01 | 循环缓存命中与门控 | 32B 循环体装入后命中：输出指令字与目标正确、`o_last`/`o_len` 正确，且该拍 I-cache/BHT/BTB 请求数为 0；`LPE=0` 时恒不命中 | R3S1 §7.2.3（PDF p89）；MAS §5 |
| AC-BPU-LOOPBUF-02 | 装入与替换 | 同区段被连续取全且含向后同区段 taken 分支才装入；装入第二个循环后只命中第二个（单项直接映射） | MAS §5（A-BPU-06/A-BPU-10） |
| AC-BPU-LOOPBUF-03 | 失效 | `fence.i`、`ICACHE.IALL/IPA`、`MCOR.BHT_INV` 任一发生后同地址不再命中，且重新取到的指令与内存一致 | R3S1 §3.1.1（PDF p42–p45）；§3.2.4（PDF p54）；MAS §5（A-BPU-07） |

### 未决（不进 REQ）

以下条目在本文件里是 UNKNOWN/工程取舍，缺手册量化依据，**不能**写成需求：

- `A-BPU-01` BHT 索引/Slot 划分与选择器 1 bit：手册位宽 UNKNOWN（`mas_frontend.md` U-FE-4），本文件的索引只保证「自洽 + 不别名」，「等于手册值」不可验证。REQ-BPU-BPU-03 因此只断言结构与互不别名性质。
- `A-BPU-02` IBP 的 tag/valid 落触发器：手册未给 tag 字段，属实现取舍（宏无位写使能）。
- `A-BPU-04` L0BTB 项数 4：手册只给「记录连续跳转的第二跳」，项数 UNKNOWN（U-FE-9）；REQ-BPU-BPU-11 只断言装入判据与第一级转向。
- `A-BPU-06` 循环缓存装入判据：手册只说「检测到短循环指令序列」，判据为本设计取舍；REQ-BPU-LOOPBUF-02 断言的是「所取判据被一致实现」，不是手册合规。
- `A-BPU-08` GHR 抽样口径（只在提交点更新、索引用已提交 GHR）：手册未规定，属命中率取舍；无法用功能判据区分正确/错误实现。
- `A-BPU-10` 循环缓存深度（单项直接映射）：手册 UNKNOWN（U-06）。
- `A-BPU-12`/`A-BPU-13` `MHCR`/`MCOR`/`MHINT` 位号：图为位图、OCR 不可读（U-FE-11），位号本身不可作为验收物；AC-BPU-12/13 只验「位被置位后行为变化」。
- `U-1` BTB 内 `way_pred` 的训练源缺失：IFU 无「目标行命中路」反馈，`IWPE=1` 时路预测恒 way0，属已知缺口，不写成需求。
- `mas_frontend.md` §3 与本文的 BHT 索引差异（`PC[12:2]^GHR[10:0]` vs `PC[12:3]^GHR[9:0]`）：两者都只影响命中率、都属假设，冻结前不能作为验收判据；本文以 §3.1 的实现口径为准，差异待 Main 裁定。
