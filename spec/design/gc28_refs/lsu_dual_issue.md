---
title: LSU 双发射 / 多笔在飞 / store 缓冲 结构要点（GC-28 G2 依据）
type: composite
purpose: architecture
status: draft
version: 0.2.0
created: 2026-11-14
audience: both
direction: input
tags: [gc28, lsu, dual-issue, lfb, store-buffer, wmb, sq, lq, as-built]
related_docs:
  - ../mas_memory.md
  - ../mas_cluster.md
  - ../assumptions.md
  - ../provenance.md
  - ../../plan/gc28_perf_plan.md
  - ../../plan/gap_closure.md
section_meta: []
---

# LSU 双发射 / 多笔在飞 / store 缓冲 结构要点

**口径**：本文是 as-built 结构笔记——每个取值只来自两处：`inputs_docs/` 下的 R3S1
用户手册（页码按 PDF 页序）与本仓的**缓冲/带宽预算推导**（预算算式直接写在各表的「依据」列）。
文中项数/位宽是**本设计的取值**。

**服务对象**：GC-28 G2（`plan/gc28_perf_plan.md:113`「LSU 双发射（MEM 级 2 笔在飞）」），
判据见同文件 `:88`。本文结论按**结构条目**组织；`mas_lsu_dual.md` 只引条目名（`§结构-…`），
不引本文行号——行号随编辑漂移，条目名稳定。

| 结构条目 | 看什么 | § |
|---|---|---|
| §结构-双发射-LSU | 2 个发射口 / 4 级流水 / 8 张跟踪表 | §2 |
| §结构-在飞跟踪 | 谁的容量决定「同时在飞几笔」 | §2.2 |
| §结构-入队带宽 | 一拍能入队几笔（别把双发射想成一拍两笔入队） | §2.3 |
| §结构-消歧八情形 | 同址 load-store 的完整判决表 | §3.2 |
| §结构-前递通路 | 数据从哪几路按字节选 | §3.3 |
| §结构-离开方式 | load 的三种出口（写回 / 挂表 / 重发） | §3.4 |
| §结构-年龄向量 | store 单 pop 口按序出队的实现 | §4.1 |
| §结构-NC顺序 | NC/SO/强序如何串行化 | §4.2 |
| §结构-L1D端口 | 端口数、tag/data 组织 | §5.1 |
| §结构-L1D仲裁 | 谁抢谁的端口 | §5.2 |
| §结构-缺失阻塞 | 「不阻塞」到底指什么 | §5.3 |
| §结构-clean时机 | store 后要不要 clean | §5.4 |
| §结构-G2改造-LSU | 模块最小集与字段清单 | §6.1–§6.2 |
| §结构-G2不变量 | 三条不变量的保持方案 | §6.3 |
| §结构-G2-L1D不动 | G2 阶段 L1D 不动的范围 | §6.4 |
| §结构-G2受理前挡 | 顺序核的简化：不做作废重发 | §6.5 |
| §结构-刻意差异 | 哪些复杂结构**不**引入 | §6.6 |
| §结构-在飞窗口分层 | 架构 tag / 存储级在飞 / 总线 outstanding | §6.7 |
| §结构-store两笔在飞 | SQ 侧要加什么 | §6.8 |
| §结构-坑 | 回归用例的取材 | §7 |
| §结构-复核清单 | 每条结论怎么复核（不靠外部行号） | §8 |

## §1 结论摘要

1. **「双发射」在 LSU 的真实含义 = 两条独立的 4 级流水 + 两个入队口，不是「一拍干两件事」。**
   发射口 1 只灌 load 流水（AG/DA/DC/WB），发射口 2 只灌 store 流水
   （AG/DA/DC/WB，并承载 atomic/icc/fence/flush 指令）。两条流水各自每拍最多一笔；
   **同一个 load 指令内部**才允许一拍占 2 个 LQ 槽（跨 16 B 边界拆成两半，两个 create 指针）。
   依据：4 级 = 「地址生成 / 读 tag+选数据 / 消歧 / 写回」四件事各占一拍；tag 侧两套 SRAM 各
   1 读口 ⇒ 每拍各 1 笔（§5.1）。
2. **在飞能力几乎全部由「表」提供，不由流水提供。** 16 项 LQ、12 项 SQ、8 项 LFB 地址 +
   2 项 512 bit 数据、8 项 WMB + 1 级 WMB-CE 合并站、8 项 RB + NC/SO 各一条 8 项 ID-FIFO、
   2 项 VB 地址 + 3 项 VB 数据。流水只有 4 级深，**深度不承担并发**；容量算式见 §2.2。
3. **地址消歧在 DC 一拍内完成，并行比较 LQ(16) / SQ(12) / WMB(8) 三张 CAM**，
   键 = `{PA[PA_W-1:4], bytes_vld[15:0]}`（16 B 粒度）+ `iid` 先后。结论只有三种：
   **forward（字节掩码合并）/ discard（本笔作废重发）/ bypass（从 EX1 的 store data 直送）**
   ——本设计不设「原地等待」这一档（理由见 §3.2）。
4. **store 数据不写阵列，只有 WMB 写阵列。** L1D 数据阵列的写使能只由 LFB（回填）与
   WMB（store 合并）驱动，store 流水自身不写数据。因此「已提交但未落阵列」的 store 数据
   只能靠 **forward 链**：`SQ（未提交）→ WMB（已提交未落盘）→ 阵列`，load 必须同时查 SQ 与 WMB。
5. **L1D 是「1 个数据口 + 2 个 tag 口」，且普通 load 在仲裁里优先级最低。**
   优先级（load 侧，高→低）：serial 状态机 > LFB > VB > SNQ(snoop) > ICC(cacheop) > WMB >
   MCIC(MMU) > 需求 load（store 侧同序，去 MMU）。缺失/回填/受害者/监听/cacheop 都**抢**
   CPU 的 load 口——这是「填充与 clean 优先于取数」的明确取舍（推导见 §5.2）。
6. **本设计的基线模型里没有「store 后 clean」这一拍。** 它是写回 cache：store 命中只置
   dirty（`st_da` 读 tag/dirty 后把 way/dirty 记进 SQ 项；WMB 落地时再更新 dirty），
   clean 只发生在**替换**（VB）与**cacheop**（ICC）。本仓 `openpif_lsu_m3` 现状是
   「store 后单行 clean」，两者是**结构性差异**，也是 G2 必须显式决策的第一件事（见 §6.3）。

---

## §2 结构-双发射-LSU

```mermaid
flowchart LR
  subgraph IDU["发射口"]
    P3["口 1<br/>load / LR / LD-AMO"]
    P4["口 2<br/>store / SC / ST-AMO<br/>icc(cacheop) / fence"]
  end

  subgraph LD["load 流水（4 级）"]
    L1["ld_ag<br/>VA to PA, 16B 拆分"] --> L2["ld_da<br/>读 tag + 前递选择"] --> L3["ld_dc<br/>消歧/重发/建 LQ"] --> L4["ld_wb<br/>写回 load 口"]
  end
  subgraph ST["store 流水（4 级）"]
    S1["st_ag<br/>VA to PA, 读 st-tag"] --> S2["st_da<br/>hit/way/dirty 记进 SQ"] --> S3["st_dc<br/>建 SQ 项"] --> S4["st_wb<br/>完成/异常 store 口"]
  end

  subgraph TBL["在飞跟踪表"]
    LQ["LQ 16<br/>(commit 才 pop)"]
    SQ["SQ 12<br/>(age_vec 顺序出队)"]
    LFB["LFB 8 地址 + 2 数据<br/>(cacheable 缺失)"]
    WMB["WMB-CE 1 + WMB 8<br/>(store 合并到阵列或总线)"]
    RB["RB 8 + NC-FIFO/SO-FIFO 8+8"]
    VB["VB 2+3 (脏行替换)"]
  end

  subgraph L1D["L1D（2 路 / 256 set / 64B）"]
    LT["ld_tag SRAM"]
    STT["st_tag + dirty SRAM"]
    DA["data 8x32b = 32B/拍<br/>写口: 仅 LFB / WMB"]
  end

  P3 --> L1
  P4 --> S1
  L3 --> LQ
  L3 -->|"miss(CA)"| LFB
  L3 -->|"NC / atomic"| RB
  S3 --> SQ
  SQ -->|"每拍 1 笔、按序"| WMB
  WMB -->|"整 16B 满"| DA
  LFB -->|"回填 2 拍"| DA
  VB -->|"脏行写回"| RB
  L2 -.->|"读数据 32B + 字节前递"| DA
  S1 -.->|"tag 比较"| STT
  L2 -.->|"tag 比较"| LT
```

（图中「写口: 仅 LFB / WMB」= 数据阵列写使能的两条来源；SQ 每拍 1 笔按序 =
单 pop 口 + 年龄向量，见 §4.1。）

### 2.1 两个发射口、两条流水

| 端口 | 归属 | 承载指令 | 依据 |
|---|---|---|---|
| 口 1 → `ld_ag` | load 流水 | `inst_ldr`、`atomic`(LR/LD-AMO)、非对齐拆分产生的第 2 半 | 手册 §2.2.5（PDF p38）load/store 分端口执行；一拍 1 笔 = 1 个 AG 加法器 |
| 口 2 → `st_ag` | store 流水 | `inst_str`、`atomic`(SC/ST-AMO)、`icc`(cacheop)、`fence_mode[3:0]`、`inst_flush` | 同上；store 与 cacheop/fence 共用一条流水，因为三者都只碰 tag 侧 |
| EX1 store data | 数据旁路 | `sd_ex1_data` 直送 load 前递（「bypass」档） | 数据在 EX1 就可用，比等 SQ 项落盘省 2 拍（§3.3） |

两条流水各 4 级（AG → DA → DC → WB），写回口各 1 个：load 写回走 load 侧写回通道，
store 完成/异常走 store 侧写回通道。**同一拍可以「1 笔 load 在 DA + 1 笔 store 在 DA」**，
这正是双发射的全部吞吐收益来源。

### 2.2 结构-在飞跟踪

| 结构 | 项数 | 跟踪什么 | 何时释放 | 依据（容量推导） |
| --- | --- | --- | --- | --- |
| **LQ**（load queue） | 16 | 已进 DC 的 load（及其拆分另一半），用于 RAR/RAW 冒险判定 | **commit 命中 iid** 才 pop（不是完成就 pop） | 2 lane × 每 lane 4 笔未完成 load × 拆分 2 半 = 16；commit 才释放 ⇒ 窗口覆盖「已发射未退休」 |
| **SQ**（store queue） | 12 | 已翻译的 store，含地址/字节掩码/数据/dcache 信息/页属性 | 提交 + 数据齐 + `!no_restart` + 已送 WMB-CE | 每 lane 6 项 × 2 lane = 12；与 LQ 16 合计 28 ≈ 退休窗口 32 |
| **LFB**（cacheable 缺失） | 8 地址 + 2×512 bit 数据 | 未完成的整行填充（地址项：`addr_tto4`、`rcl_done/refill_way/dcache_hit/dirty/depd/resp`） | linefill 状态机 2 拍写阵列完成后 pop | 地址项 = L1D 的 PD 深度 8（一项一缺失）；数据项 2 = 64 B/行 ÷ 32 B/拍 = 2 拍回吐 |
| **WMB**（write merge buffer） | 8（每项 16 B 粒度）+ CE 1 | 已提交、待落地/待写出总线的 store 数据（`bytes_vld[15:0]` 可合并成整 16 B） | 整 16 B 满且回填数据到齐 → 写阵列/写总线 | 8 × 16 B = 128 B = 2 行；深度 8 = 「写回 1 笔/拍 × 往返 8 拍」的排空窗口 |
| **WMB-CE** | 1 | SQ 与 WMB 之间的**单拍合并站**（把新 store 合进已有 WMB 项） | 每次 pop 一拍 | 合并是组合比较，1 拍完成；再加一级只增延迟 |
| **RB**（非 cacheable / atomic） | 8 + NC-FIFO 8 + SO-FIFO 8 | NC/SO/AMO 的总线事务与响应（`biu_r_id=24/29/30/31`） | 响应回齐后 pop | 8 = LLP 每核 outstanding 7（NRS=7，手册 §11.3.2 表 11.14）取整 + 1；NC/SO 各一条 8 项 FIFO 保序 |
| **VB**（victim buffer） | 2 地址 + 3 数据 | 脏行替换的读+写回 | 写回完成 | 2 地址 = 同时 2 个脏行待写（对齐 L2 2 请求/拍）；3 数据项 × 16 B 覆盖「AR 到首拍」窗口 |

**结论**：本设计的「多笔在飞」= **8 项 LFB + 8 项 RB 覆盖未命中**，**12+8 项覆盖 store**，
**16 项 LQ 覆盖 load 冒险窗口**；流水本身只有 4 级、每拍 1 笔。

### 2.3 结构-入队带宽

* load：DC 一拍最多 create **2 个 LQ 槽**，但两个指针分别从**低位向上**、**高位向下**
  生长，且第二个只在 `ld_dc_acclr_en`（跨 16 B 的拆分加速）时有效
  （`ld_ag_acclr_en = ld_ag_boundary && …`）。⇒ **一拍最多入队「一条指令的两半」，
  不是两条指令。** 依据：2 个 create 指针 = 2 个写口的代价；两条独立 load 的入队要 2 套
  完整指针 + 2 组冒险判定，而 AG 侧一拍只有 1 个加法器。
* store：`sq_create_ptr` 只有一个，每拍最多 1 笔入 SQ。SQ 满/接口满时 `sq_st_dc_full`
  直接挡在 `st_dc`。依据：store 数据 64 bit/拍（1 个 store 数据口）+ 单 create 指针。
* 出队：SQ → WMB-CE 每拍最多 1 笔（`wmb_sq_pop_to_ce_grnt` 单项），且必须是最老项（§4.1）。
  依据：单写口 + 单合并站。

---

## §3 结构-消歧

### 3.1 时机与宽度

比较发生在 **DC 拍**（tag 已读、数据尚未选取），对所有在飞项**并行**做：

| CAM | 宽度 | 键 | 依据 |
| --- | --- | --- | --- |
| LQ vs 当前 load | 16 × (16 B + mask16) | `addr[PA_W-1:4]` 相等 && `bytes_vld & (bytes_vld)` 非 0，且项比当前 load **新** | 16 B 粒度 = 对齐拆分的自然粒度；16 项 = 16 个比较器组，组合深度 1 级（与或树） |
| LQ vs 当前 store | 16 × (16 B + mask16) | 同上，判 `st_dc` 是否可能写了更老的 load 已读的数据（RAW 投机失败） | 复用同一张 LQ 影子，只换方向位 |
| SQ vs 当前 load | 12 × (16 B + mask16) + `iid` | `addr[PA_W-1:4]` 相等 && 字节掩码相交 | 12 项 = §2.2 的 SQ 深度 |
| WMB vs 当前 load | 8 × (16 B + mask16) | 同上（WMB 项代表「已提交、未落阵列」） | 8 项 = §2.2 的 WMB 深度 |
| LFB/RB/LM vs 当前 load | 8 + 8 + 1 | **只比 index 位**：`addr_tto4[9:2]` vs `ld_da_idx[7:0]`（同 set 即认为冲突，保守） | 省比较器：17 项若做全 tag 比较要 17×40 bit CAM；只比 8 bit set 索引 = 17×8 bit |

注意最后一行：**缺失合并的命中判定用的是 set 索引而不是完整 tag**——同一 set 的另一行也会被当成
「命中」，后续 load 会挂到该 LFB 项上等到它完成。这是为了省比较器，代价是偶尔多等。

### 3.2 结构-消歧八情形

把「load 侧形态 × 地址关系 × 字节掩码关系 × store 数据是否已到」四维穷举，得到 8 条可行组合
（其余组合不可达，或被前一维吸收）：

| # | load 侧 | SQ/WMB 侧 | 地址 | 字节掩码 | store 数据已到 | 处理 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | ld | st | `:4` | 部分重叠 | x | **discard**（load 作废重发） |
| 2 | ld atomic | any | x | x | x | **discard** |
| 3 | ld | atomic | `:4` | 相交 | x | **discard** |
| 4 | ld（拆分第 2 半） | 只有第 1 半的 st | `:4` | 与 bv1 相交 | x | **discard** |
| 5 | ld | st | `:4` | 完全相同 | **0** | **bypass**：直接从 `sd_ex1_data` 转发 |
| 6 | ld | st | `:4` | 完全覆盖 load | **0** | **discard**（等数据到再重发） |
| 7 | ld | st | `:4` | 完全覆盖 load | 1 | **forward**（读 SQ 项数据） |
| 8 | ld（addr1） | st | `:4` | 任意 | x | 取消 cache-buffer 加速路径（`!acclr_en`） |

实现落点：`sq_entry_depd_hit1..8`，合并成 4 根请求线
`discard_req / fwd_bypass_req / data_discard_req / fwd_req`，SQ 顶层再把 12 项 OR 成
对 load 的单一结论。

**关键设计点**：情形 6 选择「作废重发」而不是「等」。原因很实际——store 数据可能还在
RF/EX1 通路上，等它就要在 DC 里挂一个跨模块的握手；而在乱序核里重发最便宜。
本仓是顺序核（无 ROB/重放），**这一档必须改成「受理前挡」而不是「发射后作废」**（见 §6.5）。

### 3.3 结构-前递通路

* 三方数据源按**字节**选择：`sd_ex1` bypass > SQ > WMB > cache 阵列。每一路都先用
  `ld_da_bytes_vld[15:0]` 做字节掩码（`ld_da_fwd_sq_data_am` / `ld_da_fwd_wmb_data_am`），
  再逐字节 mux。依据：64 bit = 8 字节，逐字节 mux = 8 × 4 选 1。
* 多个同址 SQ 项时，用 **`same_addr_newest`**（每个 SQ 项 1 bit）选最新项；
  入队时若已有同址更老项则把老的清零。这是一个 12 bit 的「同址链头」标记，比在读出侧
  比 iid 便宜（12 bit vs 12 × 16 bit 比较树）。
* 命中数组 + 命中 WMB 同时成立时，WMB 只覆盖**它掩码内的字节**，其余仍取数组
  （`ld_da_fwd_vld = sq_vld || sq_bypass_vld || (wmb_vld && dcache_hit)`）。

### 3.4 结构-离开方式

| 出口 | 条件 | 去哪 | 依据 |
| --- | --- | --- | --- |
| 正常写回 | 数据可用（命中或前递） | `ld_wb` → RF | 1 拍 1 笔写回口 |
| 挂 LFB/RB/LM 等唤醒 | miss 或命中在飞填充 | 从流水**撤出**（`hit_idx_discard_grnt`），登记进该 entry 的 12 bit wakeup queue | 撤出 = 释放流水给下一笔；12 bit 覆盖单 entry 最多 12 个等待者（= SQ 深度） |
| 重发 | `utlb_miss` > `depd_st_dc/sq` > `lq_full` | 从 AG 重发 | 优先级 = 「按不可恢复程度排序」：地址缺失最贵，其次数据冒险，最后队列满 |

---

## §4 结构-保序

### 4.1 结构-年龄向量

SQ 每个项带 12 bit `age_vec`：**0 表示最老**，出队指针只能指向 `age_vec==0` 的项；
新项入队时把自己的位置与所有「更老」项置 1。`sq_pop_ptr` 由 `age_vec_zero_ptr` 或
`age_vec_surplus1_ptr` 驱动，配合单一 `wmb_sq_pop_to_ce_grnt` ⇒ **每拍最多 1 笔 store 离开 SQ，
且严格按序**。这一点对 clean 顺序至关重要。

另有 `sq_entry_no_restart`：`st_da` 发现「本笔还需要重发」时置位，**禁止**在重发前 pop。

依据：12 项 × 12 bit = 144 bit；出队判定退化为「找 0」，比「12 路 16 bit seq 比较树」省一半面积。

### 4.2 结构-NC顺序

| 机制 | 作用 | 依据 |
| --- | --- | --- |
| 页属性随项携带 | `page_ca / page_so / page_wa / page_sec / page_buf / page_share` 存在 SQ 项里 | 属性在翻译期已知，随项携带免二次查表 |
| cacheable vs NC 分流 | load：`page_ca` 为 1 才走 LFB（`ld_da_rb_create_lfb = ld_da_page_ca`），否则走 RB | 两条路径完成语义不同：缓存行填充 vs 单笔事务 |
| NC 顺序 | RB 内 **`idfifo_8`**：每笔 NC 事务按分配顺序拿一个 ID，响应按 ID 回原项 | 8 项 = RB 深度，一 ID 一项 |
| SO 顺序 | RB 内**独立的** `idfifo_8`（SO 与 NC 各自一条 FIFO），总线 ID 24=NC / 29=SO / 30=NC-ATOM / 31=SYNC_FENCE | SO 与 NC 的保序域不同；共用一条 FIFO 会把 SO 的严格串行传染给 NC |
| fence / sync | `sync_fence` + `fence_mode[3:0]` 作为 **SQ 项的一种**（与 store 同队列同顺序），pop 后走 WMB → 总线 SYNC_FENCE | 复用年龄向量即得到 fence 的全局序，不必另建队列 |
| load 侧越过保护 | `ld_da_wait_fence` 直接压住 `rb_create_vld`（不允许越过未完成的 fence） | fence 未完成前不得产生后继 NC 事务 |
| AMO | `atomic` 项独占：load 侧见到 atomic 直接 discard（情形 2/3），不做前递 | AMO 的读-改-写必须独占，前递破坏原子性 |

**判据**：可缓存访问按「同地址 + 同 iid 序」消歧；**不可缓存/强序访问不参与消歧**，靠
「单队列 + 顺序 ID-FIFO」整体串行化。两者用页属性分流，而不是用一个全局串行开关。

---

## §5 结构-L1D接口

### 5.1 结构-L1D端口

| 项 | 本设计取值 | 依据 |
| --- | --- | --- |
| 容量/相联/行 | 32 KB / **2 路** / 64 B ⇒ 256 set | 32 KB ÷ (2 × 64 B) = 256 set；2 路 = 「1 路给替换、1 路给顺序流」的最小值；索引 9 bit 以兼容 64 K 配置 |
| tag | **两套独立 SRAM**：`ld_tag`（256×54，只读 + 回填写）与 `st_tag`（256×52，读写） | 两条流水每拍各要 1 次 tag 访问 ⇒ 单 SRAM 会成 2 读口；拆两套 = 2 × 256 × ~53 bit |
| data | 8 bank × 32 bit = **32 B/拍**，单读写口；下标由 `{addr[14:6], cnt, refill_way}` 组成（LFB 回填口径） | 2 load/拍 × 16 B = 32 B/拍（§2.1）；8 bank × 32 bit 恰好铺满一拍 |
| dirty | 7 bit/entry（两路的 `{valid, dirty, share}` 组合 + 1 bit 路选择） | 2 路 × 3 bit + 1 bit 路选择 = 7 |
| 写数据口归属 | **只有 LFB 与 WMB**（`lsu_dcache_ld_data_wen = lfb_sel \| wmb_sel`） | 单一写口 ⇒ 必须有显式优先规则（§5.2） |

⇒ 每拍可做 **1 次 load tag + 1 次 store tag**（两套 SRAM），但**数据阵列只有 1 个访问**；
load 的 data 读与 store 的 data 写/回填写只能分拍。

### 5.2 结构-L1D仲裁

| 侧 | 优先级（高 → 低） | 依据 |
| --- | --- | --- |
| load/ld-tag | serial(LFB 两拍状态机) > LFB > VB > SNQ > ICC > WMB > MCIC(MMU) > **需求 load** | 不可撤销者优先：serial 已占口两拍；LFB/VB 是已承诺的写回；snoop/cacheop 有一致性语义；WMB 是已提交数据；MMU 填充是缺失路径必需；需求 load 是可重发的推测访问，垫底 |
| store/st-tag | serial > LFB > VB > SNQ > WMB > ICC > **需求 store** | 同上，去 MMU 一项（store 不产生填充） |

配套两个机制：
* **borrow**：VB/SNQ/ICC/MCIC 不占独立口，而是「借」DC/DA 或 st_dc/st_ag 的**流水级**
  （`dcache_arb_ld_dc_borrow_*` / `dcache_arb_st_dc_borrow_*`），被借的那一级让出时
  用 `borrow_vld` 通知——所以监听/cacheop/替换会和 CPU 访存**抢流水**，但不需要额外端口。
  依据：加一个物理口 = 一套 tag/data 读口；借流水只加 mux。
* **serial**：LFB 回填读/写两拍必须连续，用 `dcache_arb_serial_*` 锁住仲裁器两拍。

### 5.3 结构-缺失阻塞

**不阻塞**：load miss 在 DA 就把自己「卸载」到 LFB（cacheable）或 RB（NC/atomic）
的 wakeup queue（§3.4），流水继续走下一笔。**但**：
* 同 set 的第二个 miss 受 LFB/PD 项数限制（LFB 8 项）——满了就 `rb_full` 挡在 DA；
* LQ 满（`lq_ld_dc_full/less2`）会重发而不是等待；
* **回填会抢占 load 口**（§5.2），所以「不阻塞」≠「不影响吞吐」。

LFB 的整行回填状态机 2 拍写完 32 B/拍（`cnt` 0/1 选 512 bit 的高/低 256 bit），
期间通过 `serial` 独占数据口。依据：64 B 行 ÷ 32 B/拍 = 2 拍。

### 5.4 结构-clean时机

* **写回**（write-back + write-allocate）。store 命中：`st_da` 读 tag+dirty，把
  `valid/share/dirty/way` 记进 SQ 项——**此时数据还没进阵列**。
* 提交后经 WMB-CE 合并进 WMB；WMB 项在 `bytes_vld` 满 16 B、且（写分配时）行读回数据到齐后，
  才把整块写进阵列并置 dirty。
* **clean 只发生在两处**：脏行被替换（VB 读整行 → 写总线）与 cacheop（ICC 按 set/way/PA）。
  **没有 per-store clean**，所以 store 延迟里不含 clean 拍。
* 这与本仓「store 后单行 clean，且 clean 完成才 `o_done`」是两套模型（见 §6.3 的取舍）。

---

## §6 结构-G2改造-LSU

> 前提：本仓 `openpif_lsu_m3.sv` 现在是「MEM 级单笔在飞 + 单 FSM（`st_q`）+ 独立拆分子 FSM
> （`spl_st`）+ AMO 读/写两相位 + AMO 令牌（`LS_AMO_ACQ`）+ store 后单行 clean」。
> 三条不变量：**① store 后单行 clean（`store_clean_need`，`openpif_lsu_m3.sv:448-449`）；
> ② A-154 一致性广播只取末拍（`o_ciu_st_vld` 单拍）；
> ③ A-218 AMO 尾判据（令牌 + 末拍事件）**。
> 下面的方案以「①②③ 一字不改」为硬约束。

### 6.1 结构改造（模块级，最小集）

| # | 新增/改造 | 作用 | 规模 |
| --- | --- | --- | --- |
| M1 | `openpif_lsu_lane.sv`（把现有 `st_q` + `spl_st` 原样参数化） | 每 lane 一份完整 FSM：`LS_IDLE/TLB/L1D/RESP/ERR/CLEAN/SCFAIL/AMO_ACQ` + `SPL_*` | 2 实例，**语义零改动** |
| M2 | `openpif_lsu_arb.sv` | 受理与**顺序号分配**（`lane0` 恒为更老）、`mem_inflight[1:0]`（探针/`o_idle`）、`o_done/o_exc` 归并 | 新，~150 行 |
| M3 | `openpif_lsu_cam.sv` | 冲突检测与串行化：2 项 lane 影子 + 1 项 `clean_pend` 影子 + 1 项 `rsv` 影子 | 新，~200 行 |
| M4 | `openpif_lsu_rspbuf.sv`（可选） | 两 lane 响应同拍冲突的 skid（1 拍脉冲 ⇒ 每 lane 一组 `{vld,rdata,err,id}`） | 新，~60 行 |
| M5 | `openpif_core.sv` MEM 级 | 允许在第 1 笔未 `o_done` 时发第 2 笔；结果按序退休 | 属 G2 另一子项 |

**不做的事**：不引入 SQ/WMB/LFB 这一整套（见 §6.6），不把 store 数据从 store 流水里拿掉。

### 6.2 结构-G2字段

**(a) 每 lane 新增寄存器**（`openpif_lsu_lane` 内）

| 字段 | 宽度 | 来源/用途 |
| --- | --- | --- |
| `lane_id` | 1 | 固定 |
| `seq` | 1..2 | 分配序（0 = 更老）；决定 `o_done` 合并与结果退休 |
| `pa_q` | `PA_W` | 已有（`openpif_lsu_m3.sv:266`） |
| `nbytes`/`size` | 4 / 3 | 已有（`openpif_lsu_m3.sv:287-288`） |
| `wstrb_q` | 8 | 新增：现有 `l1d_wstrb` 是**宽度掩码**（`lane0 = req_pa` 口径），CAM 与 clean 需要**字节掩码** |
| `pbmt_q` / `nc_q` / `so_q` | 2 / 1 / 1 | 已有 pbmt；`nc/so` 由 PMA 得出并锁存（现有 `pma_nc_main` 为组合，需锁存进 lane） |
| `st_data_q` | 64 | 新增：store 数据锁存（另 lane 的 load 可能要用它做前递/回读一致判定） |
| `written_q` | 1 | 新增：本 lane 的写已落 L1D 阵列（load 可安全读它的字节） |
| `clean_line_q` | `PA_W` | 新增：待 clean 的行基址（`PA[PA_W-1:6]`），`LS_CLEAN` 期间有效 |
| `clean_done_q` | 1 | 扩已有 `clean_sent_q`（`openpif_lsu_m3.sv:267`）为「clean 已收 done」 |
| `done_hold` | 1 | 新增：结果已算出但更老的 lane 未 `o_done`，压住 |
| `blocked_by` | 2 | 新增：被谁挡（bit0=更老 lane，bit1=`clean_pend` 同行，bit2=AMO 独占） |
| `rsv_hit_q` | 1 | 新增：本笔写是否落在保留区间（跨 lane 合并判定） |

**(b) `openpif_lsu_cam` 的 entry 字段**（每项；建议 4 项 = 2 lane + 1 clean + 1 保留）

| 字段 | 宽度 | 说明 |
| --- | --- | --- |
| `vld` | 1 | — |
| `seq` | 2 | 只有 `seq` 更小的项才能挡本笔 |
| `key_byte` | `PA_W-3` | `PA[PA_W-1:3]`（8 B 粒度）——用于「同址回读 / 前递」判定 |
| `key_line` | `PA_W-6` | `PA[PA_W-1:6]`（行粒度）——用于 clean 串行化与 A-154 事件去重 |
| `be` | 8 | 字节掩码（`lane0 = pa` 口径），与 `wstrb_q` 同源 |
| `is_store` / `is_load` | 1 / 1 | 决定冲突方向（load-load 无需串行） |
| `is_amo` / `is_sc` | 1 / 1 | AMO/SC 强制独占（`mem_inflight` 压到 1） |
| `written` | 1 | store 的写已落阵列；未落则同址 load 必须等（顺序核没有重放） |
| `clean_pend` | 1 | 该行有未完成的 clean；同行后笔 store 必须等 |
| `attr_nc` | 1 | NC/SO 访问**不参与** byte/line 消歧（按 §4.2 走串行），只用于「允许并发」判定 |

**(c) 冲突判决表（G2 用，即 §3.2 八情形在顺序核上的归并）**

| 老项 \ 新项 | 新=load | 新=store |
| --- | --- | --- |
| 老=load（未完成） | 允许并发（地址无关，`RAR` 在顺序核无投机问题） | 允许并发 |
| 老=store（`written=0`，字节相交） | **挡**（等老项 `written`；不做前递，见 §6.5） | **挡**（写序） |
| 老=store（`written=1`，字节相交） | 允许（阵列已可见） | 允许，**但**同行则按下一行判 |
| 任一侧 `clean_pend` 且**同行** | 允许（load 读阵列数据已正确） | **挡**（clean 完成前不得再写同行） |
| 老=`is_amo/is_sc` | **挡** | **挡** |
| 任一侧 `attr_nc` | **挡**（NC/SO 串行；本仓 L1D 的 bypass 队列只有 4 项且无排序保证） | **挡** |

### 6.3 结构-G2不变量

**① store 后单行 clean**
* clean 仍是**该 lane 的串行尾巴**（`LS_RESP` → `LS_CLEAN` → `o_done`），不改口径；
* 新增 `clean_pend` 影子：从发 `cacheop_vld` 到 `cacheop_done` 之间，**同行（`PA[PA_W-1:6]`）的后笔
  store 不得发 L1D 请求**。理由：`openpif_l1d` 的 clean 是「整行写回」，若后笔 store 在其间写入，
  两次 clean 的落盘顺序决定内存终值（本仓 `spec/design/mas_memory.md` §5.9 的 L2-U-07 就是
  同址快照乱序的前车之鉴）；
* **不做** per-store clean 的批处理/合并（那会改变「store 后存储器可见」的观测契约）。

**② A-154 末拍广播**
* 广播仍由 clean 完成触发，判据不变；
* **新增断言/约束**：同一 cacheable 行在同一 AMO 令牌窗口内**不得出现两次 clean**；
  若出现两次 `o_ciu_st_vld`，CIU 的深度 4 store 队列会被一笔灌满、AMO 尾判据可能提前匹配
  （`spec/design/mas_cluster.md:469-471` 的实测幽灵波）。⇒ `clean_pend` 的**行级串行化必须在
  「同址两笔 store」上真的挡住**，不能只靠「L1D 端口 1 笔/拍」这个巧合。

**③ A-218 AMO 尾判据**
* AMO/LR/SC 期间 `mem_inflight` **强制 = 1**：受理 AMO 时若 peer lane 忙 → 等；`LS_AMO_ACQ`
  期间 **两个 lane 都不得持有在飞 L1D 事务**（沿用现有「等待者不得持有在飞事务」）；
* **保留集比较必须跨 lane**：现有 `rsv_overlap` 只看本 lane 的 `pa_q`
  （`openpif_lsu_m3.sv:428-433`）；两 lane 下，peer lane 的 store 也 MUST 让保留失效，
  否则 SC 会误成功。做法：`rsv_clear = rsv_overlap(lane0) || rsv_overlap(lane1)`。

### 6.4 结构-G2-L1D不动

| 现状（`rtl/cache/openpif_l1d.sv`） | 对 G2 的影响 | 结论 |
| --- | --- | --- |
| `lsu_l1d_req_rdy = !p0_vld \|\| p0_done`（`:1152`）⇒ 每拍受理 1 笔、可背靠背 | 两 lane 顺序发即可，**够用** | 不改 |
| `pd_vld[8]` 每项带 `pd_id[5:0]`，响应带 `resp_id`（`:447-460,1182`）⇒ 可多笔在飞、按 id 回 | 两 lane 天然可区分 | 不改 |
| 响应口每拍 1 笔（`resp_hn/pd/bp` 三选一，`:1119-1121`） | 两 lane 同拍完成需 skid（M4） | 不改，LSU 侧吸收 |
| `pipe_block = cp_st!=CP_IDLE \|\| sn_st!=SN_IDLE \|\| init_busy \|\| evict_any`（`:1124`） | **cacheop 期间整口阻塞** → clean 会把两 lane 都挡住 | G2 接受（clean 是串行尾巴）；`clean 与 demand 并行` 放 G4 |
| 单 `p0` 决策级 | 两 lane 同拍发请求会丢一笔 | **LSU 必须顺序发**（`arb` 保证） |

> 若 G2 验收要求「两笔在 L1D 里真的同时被受理」，则需在 `openpif_l1d` 加 `p1` 槽（或 2 项
> 请求 skid）+ 响应口仲裁；**这是独立工作量，建议不在 G2 内做**。

### 6.5 结构-G2受理前挡

八情形的 discard 依赖「作废后重发」；本仓 MEM 无 ROB、无重放路径
（`openpif_lsu_m3.sv` 头 caution 7：忙期 `i_req` 被丢弃）。因此 G2 的正确做法是：

1. `arb` 在**受理时**（`i_req && lane_free`）就用 CAM 判一次冲突：
   与更老项字节相交且老项 `written=0` → **不受理**（保持 `i_req` 侧看到 `o_ready=0`），
   而不是受理后作废；
2. `lane` 在发 `l1d_req_vld` 前**再判一次**（老项可能这一拍刚落盘 → 放行）；
3. peer lane 的 store 数据**不做前递**：顺序核下「后笔 load 读到前笔 store 的旧值」是需要挡的
   bug，不是性能问题；等 `written` 即可（代价：store→load 同址串行，约 +3~5 拍）。
   > 如果后续做 `stbuf`（§6.6），再把这里升级成字节前递，与八情形中的情形 7 对齐。

### 6.6 结构-刻意差异

| 本设计**不**引入的做法 | 为什么不引入 | 我们怎么做 |
| --- | --- | --- |
| store 数据只由 WMB 写阵列，load 同时查 SQ+WMB | 引入「已提交未落盘」窗口 + 两级 CAM + 合并站，是三张表联动的复杂度 | G2 保持「store 自己写 L1D」，靠 `written` 位做顺序串行 |
| LQ 16 项 + `same_addr_newest` 链头 | 那是为乱序/投机准备的同址链；顺序核用不上 | 2~4 项 CAM 足够 |
| 缺失合并按 **set index** 判定 | 保守（同 set 异行也等），在 8 项 LFB 下可能放大等待 | 我们 L1D 的 PD 表按 tag 合并，保持不动 |
| 情形 6「作废重发」 | 无重放机制 | 改成受理前挡（§6.5） |
| `no_restart` + `lq_full` 重发 | 需要 AG 级重发表 | 用 `o_ready` 背压代替 |

### 6.7 结构-在飞窗口分层

**分层事实（先定总线侧的预算）**：总线读通道只有 **2 个 AR 解耦缓冲**
（`arready = !buf0_arvalid || !buf1_arvalid`，buf0/buf1 各一套 AR 字段）；
而 LFB 有 **8 项地址 + 2 项数据**。⇒ 「在飞」分三层：
**总线地址在飞 = 2**、**缺失（意图）在飞 = 8**、**回填数据在飞 = 2**。
没有哪一层单独定义窗口：**地址跟踪可以深，数据缓冲必须浅**。

预算推导：AR 端口 1 笔/拍，往返抖动加 ready/valid 组合路径 ⇒ 2 深即可不丢拍；
缺失意图 8 = L1D PD 深度；回填数据 2 = 64 B/行 ÷ 32 B/拍 = 2 拍，2 项覆盖背靠背两行。

**本仓的落法（G2 建议）**：

| 层 | 放什么 | 我们的取值 | 理由 |
| --- | --- | --- | --- |
| `openpif_lsu_m3`（架构 tag） | 每 lane 一份：`{vld, id, pa, wstrb, wdata, is_write, nc/bypass, amo, seq}` + 结果侧 `{done, rdata, err, cause}` | **2 项**（G2）/ 视 MEM 退休宽度（G4） | 例外、`o_done`、LR 保留、AMO 尾判据都是**架构状态**，只能待在 LSU/core |
| `openpif_l1d`（存储级在飞） | MSHR 8 / PD 8（每项带 `pd_id[5:0]`）/ BP 4 | **不动** | `openpif_l1d.sv:447-460,1182` 已经逐笔回 `resp_id`；它是自包含 MSHR，LSU 再建一张表等于**复制合并逻辑**并让两份状态同步 |
| `openpif_busif`/L2 | 总线 outstanding | G1 的 8 tag | 与 LSU 窗口解耦 |

**为什么不在 LSU 里建 8 项 tag 表**：① L1D 的 PD/BP 与 PTW、预取共享，是稀缺资源；LSU 若
承诺 8 项在飞，就必须参与 PD 的分配/回收策略，耦合度陡增；② 响应口每拍只有 1 笔
（`openpif_l1d.sv:1119-1121`），LSU 侧无论如何只能按拍消费，深表只是缓冲；③ 8 项 LFB 地址表
是为「同 set 多缺失 + 预取 + AMO」服务的，我们的 L1D 已经用 MSHR/PD 承担了这件事。
**结论：LSU 只放「一 lane 一 tag」的架构表，存储级窗口留在 L1D。**

必须补的接线：现在 LSU/SQ 都**没有驱 `lsu_l1d_req_id`**（单 outstanding 时不需要）。两笔在飞
必须把 `req_id`（建议 = `{lane, 1'b0}` 或直接 lane 号）接上，并按 `resp_id` 归位——
否则两笔先后完成时 LSU 无法判断是谁的数据（命中路径 1~3 拍、缺失路径经 PD 后可乱序）。

### 6.8 结构-store两笔在飞

**现状**（`wt/waveb-missue/rtl/core/openpif_sq.sv`，16 项）：entry = `{vld, committed, prewritten, written, pa,
data[63:0], size[2:0], bypass, seq[15:0]}`（`:83-93`）；排空 FSM
`D_IDLE→D_REQ→D_RESP→(bypass ? 完成 : D_CP)→D_IDLE`，**严格队头单项**（`:142-150, 236-292`）；
`o_block` 用「存在更老的未排空 store」挡 load（不做同址前递）。

| # | 新增字段/结构 | 宽度 | 作用 |
| --- | --- | --- | --- |
| 1 | `dr_st[1:0]` | 3×2 | 两条排空 lane 的 FSM（替换单 `st_q`） |
| 2 | `cp_sent_q[1:0]` | 1×2 | 每 lane 的 clean 握手（现在单份，`:151`） |
| 3 | `in_drain` | 1/项 | 已被某 lane 占用，防两条 lane 抢同一项 |
| 4 | `drain_lane` | 1/项 | 属于哪条 lane（诊断 + 释放） |
| 5 | `line_pa` | `PAW`（或由 `pa` 派生 `PA[PAW-1:6]`） | 行键，clean 串行化用 |
| 6 | `clean_pend` | 1/行（影子表 2 项足够） | 该行 clean 未完成；同行后项不得发写 |
| 7 | `wr_done` / `cp_done` | 1 + 1（拆现在的 `written`） | 同址判定要看「写已落地」而不是「clean 已完成」；诊断也要分得开 |
| 8 | `attr`（`so`/`nc`/`pbmt`） | 1~4 | 现在只有 `bypass`；要表达「强序写在飞恒 1」需要页属性随项带 |
| 9 | `req_id` / `resp_id` 接线 | 3~4 | 两笔在飞必须按 id 归位（L1D 已提供） |
| 10 | 第二个可排空项指针 | 4 | 现在只有 `cptr_q`；用 `vld & committed & !wr_done` 按 `seq` 优先编码取前两名，得到 `head0/head1` |

**不能并发（硬规则，写进断言）**：

1. **同址/字节相交**（`pa[PAW-1:3]` 相等 && 掩码相交）→ 后笔等前笔 `wr_done`；
2. **同行**（`line_pa` 相等）→ 后笔必须等前笔 **`cp_done`**（两次 clean 的落盘顺序决定终值）；
3. **`bypass=1`（NC，A-150 后覆盖全部 SO 段）** → 在飞恒 1，且不与任何其它 store 并发
   （本仓 L1D 的 BP 队列只有 4 项且**无排序保证**，见 `openpif_l1d.sv` 头注）；
4. **`prewritten`（非对齐拆分 / AMO / SC / MemPair store）** → 在飞恒 1；它的 clean 是
   A-218 尾判据的一部分，不得与第二笔的 clean 交错；
5. **两 lane 都进 `D_CP` 无收益**：`openpif_l1d` 的 `pipe_block` 在 cacheop 期间挡住全部 demand
   （`:1124`），所以并发的价值只在「`D_REQ/D_RESP` 与 `D_CP` 重叠」；
6. **`o_block` 扩展**：load 的阻塞判据从「有更老未排空项」变成「有更老未排空项 **或**
   同行 `clean_pend`」；`o_idle`/`o_cnt` 语义不变（异常入口的 drain 判据不能放宽）。

---

## §7 结构-坑

1. **同址 load-store 竞争**：八情形的「数据未到 → discard」说明**等待是最贵的选项**
   （要跨 DC/EX1 握手）。顺序核里改「受理前挡」时，注意**判定必须用与 clean 相同的
   地址口径**（字节 `PA[PA_W-1:3]` + 8 bit 掩码），否则 `st` 的宽度掩码（lane0 = pa 口径，
   `openpif_lsu_m3.sv` 头 caution 2）与 CAM 的地址掩码会错位，出现「漏挡」。
2. **例外与部分写**：本设计在**建项之前**就做完 PMP/PMA/对齐检查
   （`ld_dc_lq_create_dp_vld` / `st_dc_sq_create_vld` 都带
   `!*_expt_vld_except_access_err`），所以「例外」不进 LQ/SQ，也就不会出现
   「第 2 笔例外影响第 1 笔」。我们已有同样口径（翻译 → 例外 → 再访问），G2 要保证：
   **lane1 例外时 lane0 的 clean 不得丢**（clean 属于 lane0 的完成条件，不能被 lane1 的
   `LS_ERR` 抢掉 `o_done` 通道）。
3. **store 后 clean 的顺序**：这是 G2 最大的新增风险面。两点必须写进断言：
   (a) `clean_pend` 行内不得插后笔 store；(b) 同一行的两次 clean **不得合并、不得重排**——
   合并会让「后笔 store 的数据」被前一笔的 clean 提前刷到存储器（终值错），
   重排会让 CIU 的尾判据匹配到错的波次。
4. **LFB / WMB / PD 满时是重发/挡，不是等**：所有「满」都走 `*_full → 重发`。
   本仓没有重发路径，因此**必须在受理口先查资源**
   （`o_ready = lane_free && !cam_block && l1d_precheck`），否则会出现「受理后无法前进」的死等。
5. **AMO 令牌与在飞事务的互斥**：`LS_AMO_ACQ` 等待期间不得有在飞 L1D 事务，否则令牌静默判据
   与 snoop 互等（`mas_cluster.md` §4.7 的既有结论）。两 lane 化之后，这条从「本笔自觉」
   升级为「**两 lane 全局条件**」：进 `LS_AMO_ACQ` 前必须先让 peer lane 清空
   （或至少在 L1D 里没有未响应请求）。
6. **clean 与 snoop/evict 的共享端口**：本仓 L1D 的 `pipe_block` 把 cacheop 与 snoop 互斥
   （都独占口）。两 lane 化以后，「lane0 在 clean、lane1 在等口」会成为常态化状态，
   **不要**为了「让 lane1 动起来」去放宽 `pipe_block`——那会同时放开 snoop/cacheop/evict
   与 demand 的并发，属于 G4 的口径（要重新论证 A-154/A-218）。
7. **`o_idle` 的语义**：现在是「纯观测，供 TB 门控」（`openpif_lsu_m3.sv` 头 caution 7）。
   两 lane 后必须重定义为「两 lane 都空闲」，否则现有单元 TB 会在 lane1 忙时误判空闲、
   提前发下一笔（正是 `tb_openpif_lsu_pma` 曾经的挂死模式）。
8. **别把「地址深度」当「并发深度」**：LFB 有 8 个地址项但只有 2 个数据项，总线 AR
   也只有 2 深（§6.7）。本仓 `MSHR_NUM=8` 同理只是**地址(意图)**容量，**不等于**「8 笔架构在飞」；
   G2 的「2 笔」必须由 LSU 的 lane 数定义，而不是从 MSHR 项数推断。
9. **`written` 一个位干两件事的隐患**：`wt/waveb-missue` 的 `openpif_sq` 用单个 `written`
   同时表示「写已落 L1D」与「clean 已完成」（`:87, 246-292`）。两笔在飞时这两件事必须分开
   （同址判定看前者、同行 clean 串行看后者），否则会出现「clean 未完成却认为写已完」的漏挡。

---

## §8 结构-复核清单

一条结论要复核时，用「结构判据 + 本仓位置」，不用外部文件行号：

| 结论 | 复核方式 |
| --- | --- |
| 每拍 1 笔 load / 1 笔 store 入流水 | 看 `openpif_lsu_m3` 的受理口与 lane 数（`LSU_LANES`），以及 `openpif_core` MEM 级发射条件 |
| LQ 16 / SQ 12 / WMB 8 / RB 8 / VB 2+3 / LFB 8+2 | 对照 §2.2 的容量算式与本仓实际计数器位宽；G2 只落 2 项架构 tag |
| 一拍最多入队「一条指令的两半」 | 看 `ld_dc` 的 create 数与 `acclr_en` 条件 |
| SQ 单 create 指针 + full 背压 | 看 `st_dc` 的 `sq_create_vld` 与 `sq_st_dc_full` |
| SQ 年龄向量 / 单 pop 口 | 看 `age_vec` 宽度与 `sq_pop_ptr` 的唯一驱动力 |
| 8 情形判决表 | 数 `depd_hit1..8` 与 4 根请求线的与或树 |
| 字节级前递（EX1 > SQ > WMB > 阵列） | 看 `ld_da` 的字节掩码与三路 mux |
| load 卸载到 LFB/RB 的唤醒队列 | 看 wakeup queue 宽度（12 bit） |
| load 重发优先级 | 看 `ld_dc` 的三级判据顺序 |
| LQ 的 RAR / RAW 投机检查 | 看 LQ 影子的两个方向位 |
| LFB 命中只比 set index | 看 LFB 的比较位宽（8 bit 而非 40 bit） |
| LFB 回填 2 拍写 32 B/拍 | 看 `cnt` 位与数据阵列宽度 |
| L1D 2 路 256 set、双 tag + 单 data | 看 `openpif_l1d` 的 SRAM 例化数与 bank 数 |
| 数据口写入只来自 LFB/WMB | 看 `lsu_dcache_ld_data_wen` 的两条来源 |
| 仲裁优先级（load / store 两侧） | 看仲裁与或树的自上而下顺序 |
| NC/SO 双 ID-FIFO 与总线 ID 编码 | 看点 `biu_r_id` 的常量与两条 FIFO |
| WMB 整 16 B 满才写回 | 看 `bytes_vld` 全 1 条件 |
| 总线 AR 只有 2 深解耦 | 看 `arready` 表达式与 buf0/buf1 字段 |
| 本仓 SQ（waveb/missue）entry 与排空 FSM | `wt/waveb-missue/rtl/core/openpif_sq.sv:83-93,142-151,236-292` |
| 本仓 L1D 的 PD/BP 逐笔 id 与单响应口 | `rtl/cache/openpif_l1d.sv:447-460,1119-1121,1182` |
