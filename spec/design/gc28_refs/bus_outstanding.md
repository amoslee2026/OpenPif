---
title: 多 outstanding 总线接口结构要点（GC-28 G1 依据）
type: composite
purpose: architecture
status: review
version: 0.2.0
created: 2026-11-14
audience: both
direction: input
tags: [design, bus, axi, outstanding, biu, ebiu, tag-table, gc28, as-built]
related_docs:
  - ../mas_backend.md
  - ../mas_l2.md
  - ../mas_bus.md
  - ../../spec/interrupt_bus.md
section_meta: []
---

# 多 outstanding 总线接口结构要点

> **口径**：本文的每个取值只来自两处——`inputs_docs/` 下的 R3S1 用户手册（页码按 PDF 页序）
> 与**缓冲/带宽预算推导**（算式写进各表「依据」列）。结论用于校验/补强 GC-28 G1 的 tag 表设计，
> 不引入任何外部 RTL 结构。
>
> 【本仓引用口径】对 `rtl/bus/openpif_busif.sv`、`openpif_axi_master.sv`、`rtl/l2/openpif_l2.sv`
> 的引用写于 2026-11-14，对应 `openpif_busif.sv` 的 548 行版本
> （blob `1cb96c06…`，行号已逐条核对）。G1 会改这份实现，**行号会漂移**，
> 故引用一律以**信号名与行为**为准（`l2_biu_fill_ready` / `fill_own_vld` / `csys_st` /
> `sl_iss` 等稳定可检索）。另：主 checkout MUST 随时可 elaborate（boot/SMP 证据链在上面跑），
> 结构性重构应在 `wt/` 的 worktree 里做，不要在主检出上留半成品。

| 快速导航 | 内容 | 对本仓的用处 |
|---|---|---|
| §1 | 结论速览（每条结论 → 本仓落点） | 一眼看懂要加什么 |
| §2 | 读通道并发：三层结构、ID 编码、tag 表字段、返回归位 | 8 refill tag 的结构依据 |
| §3 | 写通道：双源缓冲、写序队列、B 匹配、WSTRB/beat | 写口不动、只补公平性 |
| §4 | 读写互不阻塞与仲裁 | 为什么「读满不挡写」 |
| §5 | 低功耗静默判据（`no_op` 的组合方式） | `csysreq` 判据的写法 |
| §6 | **对 G1 的直接建议**（tag 表 / 编码 / 背压 / 仲裁 / csysreq / L2 改造） | 可执行的改动清单 |
| §7 | 坑清单（时序、耗尽、死锁、饿死） | 回归用例的取材 |
| §8 | 结构复核清单 | 每条结论怎么复核 |

---

## §1 结论速览

| # | 结论 | 依据 | 本仓落点 |
|---|---|---|---|
| A | 并发度**不由总线接口自己定义**，而由「客户端 tag 表 × 接口解耦深度」共同决定：读地址/读数据各只要 **2 深**解耦，ID 全字段透传，真正的在飞窗口是 LSU 的 **8 项 LFB** | 解耦深度 = 往返抖动 1 拍 + ready/valid 组合 1 拍 = 2；缺失意图深度 = L1D PD 8；手册 §11.1.2（PDF p127）全局 42 个 cacheable 读在飞，单核取值落在 8–32 区间 | 我们同理：并发上限 = `N_FILL_TAG`，busif 只负责「按 tag 收发 + 每 tag 一份行缓冲」 |
| B | **tag 号 = AXI ID 的低位**，且 ID 的高位是**类别**：`rid[4:3]==2'b00` → 行填充，`rid==5'b10000/10001` → 取指（refill/prefetch） | 手册表 11.15/11.16 的 ID 分配（类别在高位、槽号在低位），这样「新增一类」不扩 tag 宽度 | ARID 用 `{class, tag}`，NC 用独立 class，**不与 refill 共用 ID** |
| C | 片上互联侧一张 **24 项 SAB tag 表**：每项 75 bit 控制字段 + **528 bit 行数据（512 数据 + 16 WSTRB）**，ID 低 5 位一热解码回项 | 24 = 16 CA + 8 NC（手册表 11.15 的类别划分）；528 bit = 64 B 行 + 16 B WSTRB，一 tag 一份行缓冲 ⇒ 24 × 528 bit ≈ 12.4 Kbit SRAM | 「一个 tag 一份 64 B 行缓冲」是本仓 `BIU_FILL_BUF` 的原型 |
| D | **NC 串行**是显式设计：SO 写按「每核在飞计数」限流（0 或 8），SO 读要等本核 SO 组清空；WO 读写都按 `addr[13:6]` 做地址相关检查 | 手册 §11.3.2（表 11.14）：LLP 每核 outstanding 7/12、SO 组单独计数；地址相关窗口 64 B = 一行 | 我们的 `nc_own_vld` 单笔 + `openpif_pma_nc()` 全覆盖 = 同一思想的更硬版本；**不得放开** |
| E | 读写通道**零耦合**：AR/R 与 AW/W/B 各自独立缓冲，读缓冲满不影响写；跨通道唯一的耦合是写序队列满（`woq_full`） | 两套独立 valid/ready，无共享表项；写序队列是唯一跨通道资源 | 「写回优先」不能写成「写回独占」——见 §4/§7.3 |
| F | 「全静默」= 各子块 `no_op` 的 **AND**，每个 `no_op` = 状态 IDLE ∧ 所有 vld 位图全 0 ∧ FIFO 空 ∧ **未回的 ack 计数为 0** | 位图判空比计数器省一级进位链；ack 未回 = 数据已给客户端但握手未完，必须计入 | `bus_idle` 逐项列出 9 个 tag + 4 个 FIFO + 3 类 pending（§6.5） |

---

## §2 读通道并发

### 2.1 三层结构（谁定义并发、谁只做搬运）

```text
客户端 tag 表            接口解耦              片上互联 tag 表           AXI
LSU LFB 8 项(addr)  →  BIU AR buf 2 深   →   SAB 24 项            →   ARID[7:0]
   LFB 2 项(data)        BIU R buf 2 深        (16 CA + 8 NC)        8 个外部端口(PIU)
```

- **接口只解耦不计数**：`arready = !buf0_vld || !buf1_vld`（注意是 `||`，即「至少一个空」），
  读数据侧同理 `biu_pad_rready = !buf0_rvalid || !buf1_rvalid`。
  也就是说 **2 深缓冲是「抗 1 拍往返抖动」的气囊，不是并发上限**；并发上限完全由 ID/tag 的
  后端决定。
- **ID 全字段直通**：`biu_pad_arid = cur_raddr_buf_arid`，返回时 `biu_lsu_r_id = cur_rdata_buf_rid`。
  接口内的 2 深缓冲**不给请求重新编号**——这一点对本仓很关键：
  `openpif_axi_master` 的 `biu_pad_arid = 8'(arq_slot)` 已经在做「接口自编号」，两者是两种合法策略，
  但**必须二选一**：若总线接口自编号，则客户端（L2）不得再假设 ID 与自己的项号一致。

### 2.2 ID 编码（两级空间）

| 域 | 编码 | 含义 | 依据 |
|---|---|---|---|
| 5 bit（= SAB/客户端的 `sid`） | `{2'b00, idx[2:0]}` | LSU 行填充（LFB 8 项，`idx` 即项号） | 8 项 = §1-A 的缺失意图深度，3 bit 刚好；类别位 00 |
| | `{2'b01, idx[2:0]}` | WMB 普通写/读（写侧 `awid`，读侧 `BIU_R_NORM_ID_T`） | 与 LFB 同宽但类别不同 ⇒ 可与 LFB 并行在飞 |
| | `5'b10000` / `5'b10001` | IFU refill / prefetch（1 bit 客户端 ID 展开成 5 bit） | 取指只有 2 条流（refill/prefetch），1 bit 够 |
| | `5'd24` / `5'd29` / `5'd28` / `5'd25` | NC 写 / SO 写 / CTC 读 / NC 原子 | 手册表 11.15/11.16 的固定槽号；不可与 refill 共用 ⇒ 用独立常量 |
| | `{3'b000, idx[1:0]}` | VB（脏行回写）AW | 2 地址项 = 2 bit |
| 8 bit（外部 AXI） | `{1'b0, ncq_id[6:0]}` | NC 队列（硬件核心号在 `[6:5]`） | 7 bit 队列号 = 8 核 × 16 项 |
| | `{2'b10, snb_id[5:0]}` | SNB（SAB 项）：`[4:0]` = 项号 | 5 bit 项号 = 24 项 + 余量 |
| | `{2'b11, ctc_id[5:0]}` | CTC（设备一致性从口） | 同类独立空间 |

要点（对本仓直接可用）：

1. **类别位在高位、tag 在低位**，解码时先分派再一热——这样「新增一类」不需要扩 tag 宽度。
2. **NC 与 refill 不共用 ID**：NC 走 `{1'b0,…}`、SNB 走 `{2'b10,…}`。若共用一个 ID，
   AXI 的「同 ID 保序」会把设备访问排在若干回填之后（我们的 NC 串行是**顺序载体**，
   一旦被 refill 压在后面，PLIC claim/complete 的可见性时延不可控）。
3. 同一 5 bit 空间在 **AR 与 AW 上是独立的**（例如 LFB 用 `[4:3]==00`、VB 用 `[4:2]==000` 重叠），
   因为 AXI 的 ARID/AWID 各自独立；本仓若要省宽度，也可以在读/写两侧复用 tag 号。

### 2.3 返回归位（tag 表的形状）

- **一热解码**：`entry_sel[23:0] = 24'b1 << pad_ebiu_rid[4:0]`，随 R 拍一起压进 2 深 R FIFO
  （169 bit/拍：128 数据 + idx + resp + rid + 一热位）。
  依据：24 项 → 一热 24 bit，比「逐项比 5 bit ID」省 24×5 bit 的比较树。
- **按 ID 置「已响应」位**：`lfb_biu_r_id_hit = r_vld && (r_id[4:3]==2'b00)`，
  `id_2to0` 一热后与 `lfb_addr_entry_vld` 相与，置 `lfb_addr_entry_resp_set`；数据侧另有
  **2 项 data buffer**，`lfb_data_entry_addr_id_*` 记录每份数据属于哪个 addr 项。
  这就是「地址 tag 8 项 + 数据缓冲 2 项」的组合：**tag 数决定并发，数据缓冲数决定面积**。
- **回吐节流**：`lsu_biu_r_linefill_ready = lfb_data_not_full || lfb_addr_all_resp`——
  注意后半个 `||`：当**所有** addr 项都已拿到响应时，即使 data buffer 满也继续收，
  否则会「数据已经到总线口，但没人接」而把总线卡住。这是背压设计里容易写反的一条。
- **ack 需要自造**：`rack_valid/rack_pending`——异步 PIU 场景下接口自己产生 `rack`，
  `rack_full` 反过来压 `r_vld`。这是「总线侧已收完 ≠ 客户端已消化」的显式记账。

### 2.4 一张 SAB 项的字段清单（本仓 tag 表的对照物）

`create_bus`（75 bit）+ 数据（528 bit）：

| 字段 | 宽 | 用途 |
|---|---|---|
| `CACHE[3:0]` / `SIZE[2:0]` | 4/3 | AXI 属性直通 |
| `ID[4:0]` | 5 | 客户端 ID（写回客户端时用） |
| `LEN[1:0]` / `BURST[1:0]` | 2/2 | 拍数 / INCR-WRAP |
| `SNOOP[3:0]` / `DOMAIN[1:0]` / `BAR[1:0]` | 4/2/2 | 一致性/域/屏障 |
| `ADDR[39:0]` | 40 | 行地址（`arlen==4` 时强制 `addr[5:0]=0` 对齐） |
| `WT` / `MID[2:0]` | 1/3 | 写通标志 / 目的端口号 |
| `agevec[23:0]` | 24 | **年龄矩阵**，用于公平仲裁 |
| `DATA[511:0]` + `WSTRB[15:0]` | 528 | 一整个 64 B 行 + 字节使能 |

控制字段的量级推导：`4+3+5+2+2+4+2+2+34+1+3+24 = 86` bit，其中 `ADDR` 只存 `addr[39:6]`
（34 bit，行内偏移由 `LEN/cnt` 重建）、`agevec` 用 24 bit 一热（非 N×N 矩阵）。
⇒ 落地本仓时按「行基址 34 bit + 拍内计数 2 bit + 24 bit 一热年龄」的口径压到 ~85 bit，
不要按 75 bit 硬抄（差值来自把 `SNOOP/DOMAIN/BAR` 压成 2 bit 类别码）。

同时它也是**同址去重**的载体：`sab_ar_depd_snb_x = (ar_crt_entry_index[6:0] == sab_cont[ADDR_13:ADDR_7]) & vld`
——新请求若与在飞项同 `addr[13:7]`（128 B 窗）则被挡住。本仓对应的是
「同一 L2 set 有在飞项时新请求等待」（`mas_backend.md` §7.3.4），粒度更细（按地址窗而非 set）。

---

## §3 写通道

### 3.1 双源 + 写序队列

- **两个独立 AW 缓冲**：victim（脏行回写，`vict_aw*`）与 store（`st_aw*`）各 **1 深**，
  选择逻辑是「victim 优先」。依据：写并发 = 1，两源共用一个 AW 口，1 深即可背靠背。
- **12 项写序 FIFO**：`W_FIFO_ENTRY=12`，本质是**移位移位寄存器**（bit-shift，`create_ptr`/`pop_ptr`
  单热指针），只存「这拍 W 属于哪个源」（0=wmb / 1=vb），保证 W 拍与 AW 的顺序一一对应。
  **W 不需要自己的 ID**：顺序由这条队列承载。依据：写并发 1、每笔最多 4 拍（`AWLEN=3`），
  队列只需覆盖「AW 尚未回 B 期间可能到达的 W 拍」= 3 笔 × 4 拍 = 12。
- **两个 AW 端口（WS/WNS）**：`aw_ws` 由 `awsnoop∈{WU,WLU} ∧ awdomain==2'b01` 或 `awbar[0]` 决定，
  分别握手 `pad_biu_ws_awready` / `pad_biu_wns_awready`；W 侧同样带 `wns` 位。
  这是「写通/非共享」两条物理通道的复用，不是并发。

### 3.2 三类写、三种 ID 策略

| 类别 | 判据 | ID 来源 | 并发上限 | 依据 |
|---|---|---|---|---|
| SO（强序/Device） | `!awcache[1]` | **沿用队列 ID**（含核号 `[7:5]`），同核同 ID ⇒ 从设备保序 | 每核 1 或每核 8，全局 32 | 手册 §11.3.2 表 11.14（每核 NWS=12，SO 组另计）⇒ 取 1/8 两档 |
| WO（弱序 NC 写） | `awcache[1]` | **NCWT 项号**：`{4'b0, ncwt_create_ptr[3:0]}` | 16（NCWT 项数），且**同址不得并行** | 16 项 = 4 bit 指针 × 2 源（NC/锁写）；地址相关窗口 64 B |
| CA/evict（脏行回写） | 来自 VB 端口 | `{3'b111, cawt_create_ptr[4:0]}` | 32（CAWT 项数），同址不得与读并行 | 32 = 「8 项 VB 地址 × 4 拍/行」的排空窗口 |

工程含义（三点）：

1. **写并发只在「无地址冲突」时才放开**：`ncq_aw_req` 里 `!ncwt_full && !(|nc_wo_wr_dped_ncwt[15:0])`，
   即「WO 写必须既拿到空项、又不与任何在飞 NC 写同址」。
2. **同址检查是 16/32 路并行的与或树**（每项一位 depd，`|(&)` 汇总），不是 CAM 逐拍串行——
   组合深度 = `log2(项数)`，8 项时几乎免费。
3. **RMW/锁写走特例 ID**：`WO_EX_ID=5'b11110`，锁写失败时**合成一个 B**
   （`ncwt_bresp` 直接给 OKAY），不下发总线——避免「没有 B 就永远等不到」的死锁。

### 3.3 B 响应匹配

- 用 **2 深 B FIFO**（`bwidth=10`：`bid[7:0]+bresp[1:0]`），bready 由「FIFO 有空位或本拍能腾出」
  组合决定；同一个公式在 R 侧复用。
- 分类回收：`ncq_b_so = bid[4:0]==SO_ID`、`bvalid_vb = bid[7:5]==3'b111`；
  **SO 的 B 还要受「本核 SO 授权」门控**：`bfifo_pop_en = vld & (!bvalid_so | ncq_ebiu_b_so_grant)`
  ——即 SO 响应**按核串行取走**，与「每核 SO 在飞 ≤1」形成闭环。
- 接口侧更简单：1 深 `cur_bresp_buf`，且 `biu_pad_bready = !back_full`，
  外加 `back_valid/back_pending` 自造 ack。

### 3.4 beat 与 WSTRB

- 总线 128 bit（16 B/拍）。整行写 = `AWLEN=3`、4 拍、`WSTRB=16'hFFFF`
  （本仓 `openpif_busif.sv:377` 写回同样恒 `16'hFFFF`）。
- 单拍写 = `AWLEN=0`，`WSTRB` 直通（NC/Device 任意字节）。W 的 source 关联放在 `woq` 里、
  把 W 的**数据/选通**放在 1 深 `cur_wdata_buf`，**不做部分写合并**。
  依据：NC 的语义是「按序单拍」，合并不减少事务数，只增加一条依赖检查路径。
- 关键约束：`aw_needissue`（本次 AW 是否真发到总线）随 AW 一起记进 `woq`，W 拍按此跳过——
  这是「某些写根本不上总线但仍需产生 B」的记账方式。

---

## §4 读写互不阻塞与仲裁

| 通道对 | 是否有耦合 | 依据 |
|---|---|---|
| AR vs AW | **无**：两套独立缓冲、独立 valid/ready | 无共享表项 |
| R vs B | **无**：各自 ack（`rack` / `back`）独立 | 无共享表项 |
| 读缓冲满 vs 写发起 | **无** | 读写 `*_ready` 只依赖各自缓冲 |
| 读端口内部 | 读侧：LSU 读 **优先于** IFU 读（`ifu_ar_req = ifu_req && !lsu_ar_dp_req`） | 需求填充延迟影响 CPI，预取/取指可等一拍 |
| AR 端口内部 | ncq / snb / ctc **3 路轮转**（`ar_snb_sel[2:0]` 循环移位） | 三类互不阻塞需求，轮转 = 公平上界 |
| AW 端口内部 | NCQ 与 VB **严格轮转**（`ncq_aw_sel = ncq_valid && (!aw_vb_sel \|\| !vb_valid)`） | 脏行回写与 NC 写都要有上界 |
| 写口被谁挡 | 只有 `woq_full`（12 项写序队列满）会同时挡 ncq 与 vb | 写序队列是唯一跨源资源 |

**结论（对 G1 最有用的一条）**：本设计从不给「写回」绝对优先，而是**轮转**。
我们 `openpif_busif.sv:356-364` 是「写回在 ISSUE/PUSH/WAIT 时 NC 排队等」——只要 L2 持续产生脏行淘汰，
NC 写就可能连续多拍/多轮都拿不到端口，而 NC 串行是 PLIC/CLINT 的可见性载体 ⇒ 这是**饿死风险**（见 §7.3）。
建议保留「同拍时写回优先」但加入「NC 已等满 N（如 4）拍则反压写回」的信用机制（轮转是其极限形式）。

---

## §5 低功耗静默判据

「静默」做成**独立信号**并逐块 AND，握手信号本身只是寄存跟随：

| 层级 | 表达式 | 依据 |
|---|---|---|
| 接口 | `biu_yy_xx_no_op = !read_busy && !write_busy` | 两块独立记账，AND 即全局 |
| ↳ `read_busy` | `ar_buf_vld ∨ r_buf_vld ∨ rack_valid ∨ rack_pending` | 四个来源穷举：发起、在收、ack 未回（×2 态） |
| ↳ `write_busy` | `aw_buf_vld ∨ w_buf_vld ∨ b_buf_vld ∨ back_valid ∨ back_pending` | 同上五源 |
| 互联侧 | `ebiu_xx_no_op = write_ch_no_op & snoop_ch_no_op & read_ch_no_op` | 三通道独立 |
| ↳ 写 | `cawt_empty && ncwt_empty && ncq_so_empty && !back_vld` | 三张表 + ack |
| ↳ 读 | `!ar_buf_vld & !rack_vld & rfifo_empty` | 同上 |
| 全局 | `ciu_no_op = AND(8×piu, slvif, snb0/1, ncq, ctcq, ebiu, vb, …)`，并驱动全局 ICG | 穷举所有子块 |
| 握手 | `ebiu_pad_csysack` 只是 `csysreq` 的寄存跟随（不在 ack 里等静默） | ack 是组合响应，静默是判据来源 |

三条可迁移的规则：

1. **位图法**：`empty = !|vld[W-1:0]`，不用计数器（计数器要处理「同拍增减」的边界，位图不会）。
   计数只在「必须比较阈值」处出现（SO 的 1/8、FIFO 的深度）。
2. **必须把「未回的 ack」算进去**：`rack_valid||rack_pending`、`back_valid||back_pending`。
   少了这两项，会出现「数据已经给了客户端、握手还没完成就关时钟」。
3. **握手期间停止受理**：所有 `*_ready` 都含 `csys_st==C_IDLE`（本仓已如此：`openpif_busif.sv:284`、`:300`、`:321`）。

---

## §6 对 G1 的直接建议

### 6.1 tag 表结构（读侧）

把 `openpif_busif` 的三个「引擎状态机」换成「**1 张 tag 表 + 3 个瘦仲裁器**」。
建议参数量：`N_FILL_TAG`（refill tag 数，默认 7 或 8）、`N_NC_TAG = 1`（**固定**），
`BIU_RD_OST = N_FILL_TAG + 1`。

```mermaid
flowchart LR
  L2F["L2 fill_pend&lt;bank&gt;&lt;ost&gt;"] -->|"fill_req + fill_tag"| ARB["AR 仲裁<br/>NC > refill > 轮转"]
  ARB -->|"ARID = {class, tag}"| AXI["AXI4 主口 AR"]
  AXI -.->|"RID  +  rsp_idx"| DEMUX["一热解码<br/>24'b1 &lt;&lt; txid"]
  DEMUX --> TAG["tag 表<br/>t_vld/t_line/t_burst/t_cnt/t_done"]
  DEMUX --> BUF["每 tag 64 B 行缓冲<br/>t_buf[511:0]"]
  BUF -->|"fill_grant_tag + 4 拍"| L2B["L2 每 bank line_buf<br/>（一份，短窗口占用）"]
  TAG -->|"l2_biu_fill_rtag"| L2F
```

| 字段 | 宽 | 写入时机 | 作用 |
|---|---|---|---|
| `t_vld[i]` | 1 | 受理 refill（`fill_req & fill_ready`） | tag 占用；=0 才可复用 |
| `t_line[i]` | PAW-6 | 同上 | 行地址（`addr[PAW-1:6]`），用于同址去重与错误报址 |
| `t_l2tag[i]` | `L2_OST_TAG_W` | 同上 | **回传 L2 的事务项号**（`l2_biu_fill_rtag`），与 ARID 无关 |
| `t_burst[i]` | 2 | 同上 | INCR / WRAP4（`crit!=0` 时 WRAP） |
| `t_soff[i]` | 2 | 同上 | WRAP 起始块号（`crit`），用于拍落位 |
| `t_exp[i]` | 3 | 同上 | 期望拍数（4；NC 为 1） |
| `t_cnt[i]` | 2 | 每收 1 拍 R | 已收拍数 / 下一落位块号 |
| `t_buf[i][511:0]` | 512 | 每拍 `R` | 64 B 行缓冲（读不需要 WSTRB，故 512 而非 528） |
| `t_err[i]` | 1 | `rresp!=OKAY` | 行错误，随 `fill_rlast` 上报 |
| `t_done[i]` | 1 | 收到 `rlast` | 行已齐、可交付；**此位不清 `t_vld`** |
| `t_drain[i]` | 1/2 | L2 取走末拍 | 交付完成，释放 tag 与缓冲 |

bit 预算：`N_FILL_TAG=7` ⇒ 7 × (1+34+3+2+2+3+2+512+1+1+1) ≈ 7 × 562 ≈ 3.9 Kbit 寄存器/缓冲
（行缓冲用 SRAM 则 7 × 512 = 3.5 Kbit）。NC tag 不占行缓冲 ⇒ +1 份控制位。

三条**不变量**（建议在 `ifndef SYNTHESIS` 里断言）：

- `I-TAG-OWN`：`t_vld[i]` 期间，ARID=tag `i` 的读请求**在时间上互斥**——
  前一笔的 `rlast` 到之前不得再发第二笔（否则同 ID 保序也救不了行缓冲写口）。
- `I-TAG-DRAIN`：`t_done[i] && !t_drain[i]` 期间，该 tag 不再接受 R 拍，也**不得**被重新分配。
- `I-TAG-CLASS`：NC tag（`i == N_FILL_TAG`）全局只有一个，且 `nc_own_vld` 与 `t_vld[NC]` 必须同步。

### 6.2 ID 编码（ARID/AWID）

沿用「类别在高位、tag 在低位」，且**读/写各自独立**：

| 通道 | ARID[7:0] | 含义 | 备注 |
|---|---|---|---|
| AR | `{1'b0, 3'b000, tag[3:0]}`，`tag = 0..N_FILL_TAG-1` | cacheable refill | `AxCACHE=4'b1111`；`ARLEN=3`、`ARBURST=INCR`/`WRAP4`（crit≠0） |
| AR | `{1'b1, 7'd0}`（或 `tag = N_FILL_TAG`） | NC / Device 单拍读 | 保留 tag，**唯一**；`AxCACHE=4'b0000`、`ARLEN=0` |
| AW | `{4'b0000, tag[3:0]}` | 脏行回写 | 目前写侧并发 = 1，ID 可恒 0，但**预留编码** |
| AW | `{4'b0001, 4'd0}` | NC 写 | 与回写区分，便于将来加写并发而无需改编码 |

两条硬要求：

- **NC 的 ID 不得与任何 refill 相同**（手册表 11.15/11.16 就是这么分的）。
  即使 tag 数够，也不要「共用 ID + 靠顺序碰运气」。
- **接口自编号**（`biu_pad_arid = tag`）与「透传客户端 ID」只能选一种。
  本仓现状是自编号（`openpif_axi_master.sv:235`），那么 L2 侧的 `fill_tag` 就**必须独立于 ARID**
  单独传（`l2_biu_fill_tag/rtag`，`mas_backend.md` §7.3.4 已如此规定）。

### 6.3 行缓冲与背压

| 规则 | 内容 | 依据 |
|---|---|---|
| 绑定 | 受理 refill 时**原子地**分到 1 个空 tag **和** 1 份空行缓冲；`buf_owner[i]=i` 固定绑定 | 一项一份 512 bit 行缓冲 = 1 次 SRAM 写口，绑定后免仲裁 |
| 数量 | 行缓冲数 `BIU_FILL_BUF` 与 tag 数同值最简；若降为 4，则「tag 数不变、并发被缓冲数压到 4」——**语义不变**，只是 `fill_ready` 更早为 0 | 面积预算：4 × 512 bit = 2 Kbit 可换回 3 份 SRAM |
| 耗尽 | 无空 tag 或无空缓冲 ⇒ `l2_biu_fill_ready = 0`。**不要**把 `fill_ready=1` 解释为「通道空闲」：L2 现有注释（`openpif_l2.sv:897-902`）记载了这条**已踩过的坑**（`fill_own_vld` 被覆盖 ⇒ bank 卡死） | `openpif_l2.sv:895-916` |
| NC | **不占行缓冲**（单拍 16 B 直接寄存器回吐）⇒ NC 不受缓冲耗尽影响，这是 NC 优先级之外的第二重保护 | 单拍无行缓冲需求 |
| 受理原子性 | `fill_ready` 必须在「有空 tag ∧ 有空缓冲 ∧ `csys_st==C_IDLE`」三条同时为真时才拉高 | `openpif_busif.sv:284` 的扩展 |

### 6.4 仲裁

| 竞争者 | 建议规则 | 依据 |
|---|---|---|
| NC 读 vs refill 读 | NC **严格优先**（NC 单笔，最多占 1 个 AR 拍） | NC 是可见性载体，延迟下界决定 PLIC 时延；refill 可重排 |
| refill 之间 | **轮转/年龄**（从上次服务的 tag+1 起找），禁止「最低 tag 优先」 | 最低 tag 优先会让高 tag 饿死；年龄矩阵 `N×N` 位（8 项 = 64 bit） |
| 写回 vs NC 写 | 同拍写回优先 + **NC 等待信用上限**（等满 N 拍强制让位） | 本仓 `openpif_busif.sv:356-364` 需补信用；轮转是其极限 |
| R/B 回吐 | 按 tag 分发，不做全局仲裁（每 tag 自己 `rready`） | 每 tag 独立缓冲，无共享资源 |

年龄矩阵成本：`N` 项需 `N×N` 位（8 项 = 64 位）+ 每拍清零一位。
8 项规模下比「round-robin 计数器 + 跳过无效项」的组合逻辑更省时序；若嫌重，退化为
「3 bit 轮转指针 + 跳过 busy tag」也可接受（24 项规模才值得上矩阵）。

### 6.5 `csysreq` 判据（覆盖全部 outstanding）

`bus_idle` 必须是**按维度穷举**的 AND，任一项漏掉都会出现「已 ack 但还有在飞事务」：

```text
bus_idle =  (&{~t_vld[N_FILL_TAG:0]})            // 0) 9 个读 tag（含 NC）全部空闲
         &  (&{~t_done[N_FILL_TAG:0]})           // 1) 行已齐但未交付的也要排空
         &  (bo_st == BO_IDLE) & ~wb_busy        // 2) 写回引擎空闲（无 AW/W 未发、无 B 未收）
         &  (no_st == NO_IDLE)                   // 3) NC 引擎空闲
         &  ~arvalid & ~awvalid & ~wvalid        // 4) AXI 侧无未握手 valid
         &  ~r_pending & ~b_pending              // 5) 已发但未回完的 R/B（按槽计数）
         &  (csys_st != C_DRAIN || 1'b1);        // （DRAIN 态本身由上面几项决定何时退出）
```

要点：

- **必须含 `t_done` 类「数据已收但未交付」状态**（等价于 `rack_valid/rack_pending`、
  `back_valid/back_pending`）。只有 `t_vld` 是**不够**的。
- **`r_pending/b_pending` 不能只看 `rready/bready`**：我们的 master 里 `biu_pad_rready = |(sl_iss & ff_room)`、
  `biu_pad_bready = (b_pend != 0)`（`openpif_axi_master.sv:312`、`:423`），输入空闲时是 0，
  所以现有 `bus_idle`（`openpif_busif.sv:330-332`）里的 `!biu_pad_rready && !biu_pad_bready` 恰好等价于
  「无在飞」。**扩到 9 槽后要改成显式的 `|sl_iss == 0 && 各槽 FIFO 空`**——依赖输出信号的反相是脆弱的：
  一旦有人把 rready 改成常 1（合法优化），`csysack` 就永不置起（死锁）。
- **`C_DRAIN` 期间必须已停止受理**：`fill_ready/wb_ready/nc_ready` 全部含 `csys_st==C_IDLE`（现状正确），
  否则排空永远不收敛。

### 6.6 L2 侧：`fill_pend` 从 2 扩到 8 要注意什么

现状（`openpif_l2.sv:332-352`、`:894-916`、`:957-980`）：

| 现状 | 改成 | 注意 |
|---|---|---|
| `fill_pend[BANKS]`（每 bank 1 位）、`fill_sel = fill_pend[0]?0:1` | `fill_pend[BANKS][L2_OST]`（每 bank 4 项，共 8） | 选中逻辑从「二选一」变「优先编码 + 轮转」；**禁止固定 bank0 优先** |
| `fill_own_vld` / `fill_own`（单令牌） | `fill_own_vld[L2_OST]` + `fill_own_tag` | 现在就只有一个令牌，扩成 8 个后**「谁的行正在被写进 bank」必须唯一**（`line_buf` 每 bank 只有一份！） |
| `fill_bcnt[1:0]`（每 bank 1 个） | 每 bank 1 个**仍是 1 个**：因为同一时刻只有一个 tag 在向该 bank 的 `line_buf` 灌数据 | 这是最容易写错的地方：8 个 tag 同时「在飞」≠ 8 个 tag 同时「在灌」 |
| `S_FILL` 状态阻塞整个 bank | 拆成 `S_FILL_REQ`（可叠加多笔在飞）与 `S_FILL_ACC`（占用 `line_buf` 的短窗口） | 灌数据窗口要短（4 拍），请求在飞窗口可以长 |
| `line_buf`（每 bank 4×128） | **不变** | 8 × 64 B 行缓冲全部放在 busif；L2 只在「本 bank 轮到某 tag」时，从 busif 的该 tag 缓冲拉 4 拍 |
| `l2_biu_fill_req/addr` | 加 `l2_biu_fill_tag[L2_OST_TAG_W-1:0]`（请求）、`l2_biu_fill_rtag`（数据） | tag 标识 **L2 事务项**，宽度 `clog2(2*L2_OST)=3`，**不要**用 `clog2(BIU_FILL_BUF)` |
| 同 set 冲突 | 分配项时把 `set` 记入 `set_resv`，同 set 新请求等待 | 地址窗去重用 `addr[13:7]`，粒度接近 |
| 响应顺序 | 每 bank 维持「受理序号 vs 出队序号」 | SO 响应按核串行是同一手法：用序号/授权门控恢复顺序 |

**数据通路建议**（避免 8 份 `line_buf` 的 4096 flop 与双口冲突）：
让 busif 的 tag 缓冲**先收齐**（`t_done`），再由 L2 按 bank 逐个「借」——
接口只需 `fill_grant_tag`（L2 → busif：我现在要灌哪个 tag）+ 4 拍 `fill_rdata/rlast`。
这样：

- busif 的 tag 缓冲**写口**（R 拍按 `rid` 落位）与**读口**（灌 L2）**永不同时作用于同一 tag** ⇒ 无双口风险；
- L2 的 `line_buf` 每 bank 一份、`fill_bcnt` 每 bank 一个 ⇒ 改动局限在「谁被授权」，不动数据通路；
- 仍然满足 A-109「4 拍背靠背」（数据已整行在 busif，拉取是纯本地读）。

### 6.7 与 `mas_backend.md` §7.3 的差异（需 Main 决策）

| 项 | `mas_backend.md` §7.3.1/7.3.2（已定） | 本票目标 | 结论 |
|---|---|---|---|
| 读 tag 总数 | 8（7 refill + 1 NC） | 「8 个 refill tag + 1 个 NC 保留 tag」 | **结构同构，只是 `N_FILL_TAG` 取 7 还是 8**：取 8 则 `BIU_RD_OST=9`，`N_RD=9`、`SLW=4`、行缓冲 9 份（或 8 份 + NC 不占）。取 7 则维持 8 槽。建议把 `N_FILL_TAG` 做成参数（默认 7，`-GN_FILL_TAG=8` 可构建），避免二选一改代码 |
| 行缓冲 | 8（可降到 4） | 未指定 | 与 `N_FILL_TAG` 解耦，参数 `BIU_FILL_BUF`，`|vld|` 与 `|buf|` 同时约束 `fill_ready` |
| NC | 1 个保留 tag，恒单笔 | 同 | 一致，不得放宽 |
| 写并发 | 1 | 未要求 | 保持 1；本文 §3.2/§6.2 已给出「将来要扩」的编码预留 |

---

## §7 坑清单

### 7.1 乱序返回 × 行缓冲写口

- **风险**：8 个 tag 的 R 拍任意交错到达；若「边收边灌 L2」，同一 tag 的缓冲要被 R 写口和 L2 读口同时访问。
- **做法**：`t_done` 之前只写不读、之后只读不写（本文 §6.6）。**不要**为了省 1 拍延迟做「半行直通」。
- **另一个坑**：WRAP4 的落位号必须用 `rsp_idx`（窗口内序号），不能用「已收拍数」——
  否则 crit≠0 时首拍会落到错块（本仓 `openpif_busif.sv:427-436` 已用 `rd_rsp_idx` 正确实现，
  但 `openpif_axi_master.sv:276-290` 的 `r_idx_w` 只在 `sl_soff + sl_beat` 回卷处算窗口号，
  扩到多 tag 后 `sl_soff/sl_beat` 都是 per-slot 数组，**逐 tag 检查**这段逻辑是否仍成立）。
- **`rlast` 与 tag 释放**：先 `t_done` 再 `t_drain`。若在 `rlast` 拍就清 `t_vld`，
  同一 tag 可能被立刻复用，而上一笔的最后一拍还在总线上（`rvalid` 已握手但流水线里还有一拍）→ 串行污染。

### 7.2 tag 耗尽时的背压

- `fill_ready` 语义必须是「**现在**能受理一笔」而不是「我有空槽位」：
  `cur_raddr_buf_ready` 同时含 `vld` 与 `pad_ready`，L2 侧也因此不能把 `fill_ready=1`
  当作「通道空闲」（`openpif_l2.sv:897-902` 的血泪注释）。
- **反压不要做成组合环**：`fill_ready` 依赖 tag 空位，tag 空位依赖 `t_drain`，`t_drain` 依赖 L2 的 `fill_racc`，
  若 `fill_racc` 又组合依赖 `fill_ready` ⇒ 成环。必须让「受理」与「交付」走**不同的 ready**（本仓已是
  `fill_ready` / `fill_rvalid` 分离，扩 tag 后保持）。

### 7.3 写回与 refill 的死锁/饿死

- **饿死（真实风险）**：`openpif_busif.sv:356-364` 的「写回优先」没有上界。L2 在多 bank 高缺失率下会持续产出脏行淘汰，
  NC 写（PLIC complete / print）可能长时间拿不到 AW/W 端口。AW 端口的策略应是
  **NCQ 与 VB 严格轮转**。建议：同拍写回优先 + NC 等待 ≥N 拍强制反压写回。
- **死锁（要避免构造）**：若允许 refill 的 AR 依赖「写回 B 到达」、而写回的 B 又依赖 refill 腾出某个表项，
  就是环。用**独立表**（NCWT/CAWT/SAB 三张表互不借项）避免这类环。
  我们的对应约束：**读 tag 池与写 tag 池绝不共享**（即使写并发为 1，也给它独立的 ID 空间）。
- **同址**：refill 与回写理论上不会指向同一行（L2 拥有该行），但 NC 与 refill **可能**同址
  （PMA 分区之外的软错误配置）。用 `addr[13:6]` 地址表硬挡。建议我们在 `nc_req` 受理处加一条
  「NC 地址落在一个在飞 refill 的行内 → 等待」的保守检查（代价：8 路比较器）。

### 7.4 其它

| 坑 | 现象 | 规避 |
|---|---|---|
| 4 KB 边界拆突发 | `openpif_axi_master` 的 `chunk_beats()` 会把长突发拆成多个同 ID AR（`:200-212`）。64 B 对齐行**不会**跨 4 KB（64 是 4096 的因子），NC 单拍也不会 ⇒ 只需断言 `fill_addr[5:0]==0` | elaboration/仿真断言地址对齐 |
| `rready` 反相判静默 | 见 §6.5：`!biu_pad_rready` 语义依赖实现 | 改成显式 `|sl_iss` |
| B 早于 W 完成 | 从设备可先回 B（本仓 `b_pend` 计数允许）。NC 写 `NO_WWAIT` 只看 `wr_done`，若 W 拍因 `w_needissue=0` 被跳过，`wr_done` 仍成立 | 保持「单写事务」即可；扩写并发时必须引入 `bid → 写 tag` 匹配（`bfifo` + `bid[7:5]` 分类） |
| 写序队列 | 若将来允许「多个 AW 在飞」，W 拍必须由写序队列决定归属，否则 W 会串到别的 AW 上 | `wd_order_ENTRY=16` 的量级 |
| `rack/back` 缺一 | 「数据已给客户端、ack 未回」时提前 ack 低功耗 | 见 §5 第 2 条 |

---

## §8 结构复核清单

| 主题 | 复核方式 |
|---|---|
| 读地址/读数据 2 深解耦 | 看 `arready` / `biu_pad_rready` 表达式与 buf0/buf1 字段 |
| 读 ID 分类（IFU / linefill） | 看 ARID 高位的类别常量 |
| 读 ack（rack）与 busy | 看 `rack_valid/rack_pending` 与 `read_busy` 的或项 |
| 写双源 + W 写序 FIFO | 看 `vict_aw*`/`st_aw*` 与 `W_FIFO_ENTRY` 指针 |
| 写 B 通道与 back | 看 `cur_bresp_buf`、`back_valid/back_pending` |
| `no_op` | 看各子块 no_op 的 AND 树与驱动点 |
| LFB 8 地址项 / 2 数据项 / ID 归位 | 看 `lfb_addr_entry_*`、`lfb_data_entry_addr_id_*`、`lfb_addr_all_resp` |
| WMB / VB 的 ID 常量 | 看 `biu_r_id`/`awid` 常量与 VB 地址项宽度 |
| 读 3 路轮转 + 依赖门控 | 看 `ar_*_sel` 循环移位 |
| 读 ID 编码与一热归位 | 看 `1'b1 << rid[4:0]` 与 `entry_sel` 宽度 |
| R/B FIFO 与 rack/back | 看 FIFO 深度与 ack 记账 |
| 写三类与 ID 策略 | 看 SO/WO/CA 判据与 ID 来源 |
| SO 每核在飞计数 | 看 `so_ostd` 计数与授权门控 |
| NCWT / CAWT 项字段与地址依赖 | 看 depd 位图与 `addr[13:6]` 比较 |
| SAB 24 项 tag 表（字段 + 年龄 + 同址去重） | 看 75 bit 控制 + 528 bit 数据、`agevec`、`addr[13:7]` 窗 |
| 全局静默 | 看 `ciu_no_op` 的 AND 树与 ICG 驱动 |
