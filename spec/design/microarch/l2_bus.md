---
title: "OpenPif（原 OPENPIF）L2 / CIU / 总线微架构规格（l2_bus）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [l2, ciu, mesi, ace, axi, dcp, llp, ecc, bus]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---

# OpenPif（原 OPENPIF）L2 / CIU / 总线微架构规格

细化 `architecture.md` `D-07`（L2 1 MB 16-way 非包含、sliced、双请求/拍）与 `interface.md` §3 的
`openpif_l2`、`openpif_bus`，并给出 `rtl/cluster/` 下 CIU 的单核实现边界。OpenPif 事实取自手册 §2.3（p.39–40）、
§7.4（p.92–95）、§7.7.3（p.100）、§11.1–11.3（p.127–143）、§19.4.1.4（MCCR2，p.398）。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 范围、参数、不变量与已知偏离 | §1 |
| 模块清单、文件路径、端口表 | §2、§3 |
| 存储组织、地址映射、ECC 布局 | §4 |
| 流水级、RAM 延时、命中延迟表 | §5 |
| 请求 FSM、MSHR、outstanding/ID 表 | §6 |
| 填充/写回/替换/CMO/预取/exclusive | §7 |
| MESI、snoop buffer、L1D probe、DVM | §8 |
| ACE/AXI、DCP、LLP、时钟桥 | §9 |
| 错误与 mcause、复位、PMU | §10、§11、§12 |
| TB、断言、未决项、接口变更请求 | §13、§14、§15 |

## 1 范围、参数与不变量

**范围内**：L2 阵列与控制器、L1D/L1I 请求与回填、L2 miss 的 refill/writeback、单核 CIU MESI 点（2 项
snoop buffer）、DCP 从端口、LLP 主端口、ACE/AXI 主端口、时钟比桥、错误映射。**范围外**：L1D/L1I 内部
（`memory.md`）、MMU/PTW（`system.md`）、PLIC（`system.md`）、多核 snoop filter 的 RTL（M4）。

| 不变量 | 值 | 依据 |
|---|---|---|
| 容量/相联/行 | 1 MB / 16-way / 64 B | `architecture.md` §4 |
| 组数 / bank | 1024（`SET=PA[15:6]`）/ 2（`BANK=PA[6]`） | 手册 §7.4.3（p.93） |
| 每 bank 组×路 | 512 × 16（bank 只保留 `PA[6]` 相同的一半组） | 1 MB ÷ (16×64 B) |
| 峰值请求 / 数据通路 | 2 line/cycle（异 bank）/ 1024 bit = 2×512 bit（每 bank 4×128 bit 微块） | 手册 §2.3.2、§7.4.3 |
| L1D 写 L2 粒度 / MSHR / snoop buffer / 替换 | 32 B/拍（256 bit）/ 32 项（`L2_MSHR`）/ 2 项（`L2_SNOOP_BUF`）/ 每组 4-bit 环形 victim 指针（FIFO 语义） | `memory.md`、§6.2、手册 §2.3.1、§7.4.1 |
| 一致性 / 包含关系 | 64 B line MESI / **非包含**（L2 不跟踪 L1D 内容） | 手册 §7.4.2、`D-07`；偏离见 §14 |

**单核简化（显式声明）**：M2 的 CIU 只服务 1 个 L1D agent + 1 个 DCP agent，snoop filter 简化为“L2 tag 即
目录”：`M/E` 时唯一副本在 L2，`S` 时 L1D 可能有副本，`I` 时无。跨核 snoop、snoop filter RAM、跨核 DVM
广播、4 核 directory 属 M4；本文件只留状态机接口与扩展点，**不声称已实现多核一致性**。

| 参数（`openpif_params_pkg.sv`） | 默认 | 范围 | 说明 |
|---|---|---|---|
| `L2_KB`/`L2_WAYS`/`BLK_N`/bank 数 | 1024/16/64/2 | 256…8192/16/64/2 | 几何；行宽 = `BLK_N`，组数 = `L2_KB×1024 ÷ (BLK_N×L2_WAYS)` = 1024 |
| `L2_TAG_LAT`/`L2_DATA_LAT`/`L2_TAG_SETUP_FLOP`/`L2_DATA_SETUP_FLOP` | 2/3/1/1 | 1…5/1…8/0…1/0…1 | ≙ `MCCR2.TLTNCY/DLTNCY`+1（`TLTNCY=L2_TAG_LAT-1`、`DLTNCY=L2_DATA_LAT-1`）；默认命中 10 拍见 §5 |
| `L2_MSHR`/`L2_SNOOP_BUF`/`L2_ECC_EN` | 32/2/1 | 32/2/0…1 | MSHR 32 项；ECC 复位值取硬件配置，`MCCR2.ECCEN` 可改 |
| `BUS_ID_W`/`BUS_RD_OSTD`/`BUS_WR_OSTD`/`BUS_CLK_RATIO`/`DCP_ID_W`/`LLP_RD_OSTD`/`LLP_WR_OSTD` | 4/8/8/1/5/4/4 | 4/8/8/1…8/5/≤7/≤12 | ACE-lite 主口读/写各 8 并发、`AxID` 4 bit（`requirements.md` §1.2）；DCP **slave** 端口 5 bit（手册 §11.2 p137–140、`ip_list.md` IP-05，外部端口宽度按 OpenPif 兼容要求，非 4-bit 主口约束）；`SYS:CPU=1:N`；LLP 手册上限 7/12，单核取 4/4 |

## 2 模块划分

| 模块（`rtl/`） | 文件 | 职责 |
|---|---|---|
| `openpif_l2_top`/`_arb` | `l2/openpif_l2_{top,arb}.sv` | 端口汇聚、复位序列、PMU tap；5 源仲裁、bank 冲突、重放 |
| `openpif_l2_tag_bank`/`_data_bank` | `l2/openpif_l2_{tag,data}_bank.sv` | TAG+Dirty RAM、16 路比较；4×128 bit 微块、byte strobe |
| `openpif_l2_mshr`/`_evict`/`_wb`/`_fill` | `l2/openpif_l2_{mshr,evict,wb,fill}.sv` | 32 项 MSHR（`L2_MSHR`）、错误归属；victim 指针；写回队列 4 项（`MSHR_WB`）；refill 写阵列 |
| `openpif_l2_ecc`/`_prefetch`/`_cmo` | `l2/openpif_l2_{ecc,prefetch,cmo}.sv` | SEC-DED 编解码；IPRF/TPRF/L2PLD；`cbo.*`/`DCACHE.*` |
| `openpif_bus_top`/`_axi_master`/`_cdc`/`_llp`/`_dcp` | `bus/openpif_bus_{top,axi_master,cdc,llp,dcp}.sv` | 三端口汇聚、错误汇聚；ACE/AXI 五通道 + tracker；1:N 时钟桥；LLP 主口；DCP 从口属性检查与 SLVERR |
| `openpif_ciu_top`/`_snoop`/`_mesi`/`_dvm` | `cluster/openpif_ciu_{top,snoop,mesi,dvm}.sv` | MESI 点与 DCP/L1D 归并；2 项 snoop buffer；状态迁移与 exclusive monitor；本地 DVM 广播 |

依赖方向固定：`l1d/l1i → l2 → bus → ciu`，`dcp → bus_dcp → ciu → {l2 tag, l1d probe}`；`l2` 不直接驱动引脚。

## 3 端口表

命名按 `interface.md` §1；`PA_W=40`（`OPENPIF_PA48` 时 48）。**L1D → L2（`l2_l1d_*`）**：`valid/ready`
（置位后不回撤）、`op[2:0]`=`RD/WR/CMO_ADDR/CMO_SETWAY/PROBE_RSP`、`addr[PA_W-1:0]`、`wdata[255:0]`、
`wstrb[31:0]`、`id[3:0]`（L1D MSHR 索引）、回程 `rsp_valid/rsp_ready`、`rsp_rdata[511:0]`（64 B 单 bank
半宽）、`rsp_err`、`rsp_id[3:0]`。**L1I → L2（`l2_l1i_*`）**：`valid/ready`、`addr[PA_W-1:6]`、`id[2:0]`、
`rsp_valid`、`rsp_rdata[511:0]`、`rsp_err`、`rsp_id[2:0]`；只读，无写数据通道。

**写端口粒度契约（I-83）**：cacheable 写（`WR`）按 **32 B 半区**组织——`addr[5]` 选高/低半区，
`wstrb[31:0]` 的位号是「**半区内的字节号**」，`wdata[255:0]` 的低/高 128 bit 分别是半区低/高 16 B
（`l2_merge_line/l2_merge_strb` 直接按位合并）。L1D 的写回通道每拍只给 **一个 16 B beat**（128 bit +
16 B 全 1 掩码），所以源侧必须按 `addr[4]` 把数据与掩码放进半区的高/低 16 B：`addr[4]=1` 时
`wdata={data,128'b0}`、`wstrb=0xFFFF_0000`。只按 `addr[5]` 定位会让 0x..10/0x..30 两个 beat 落到
0x..00/0x..20 上，把同一条脏行先前写入的 16 B 覆盖掉（`core_top` 的 `l2_l1d_req_wdata/wstrb` 生成，
回归 `m3_fencei_selfmod`）。

| 端口组 | 信号（宽） |
|---|---|
| `bus_axi_*`（ACE/AXI 主口） | `ar{id[BUS_ID_W-1:0],addr[PA_W-1:0],len[7:0],size[2:0],burst[1:0],lock,cache[3:0],prot[2:0],domain[1:0],snoop[3:0],valid,ready}`、`r{id[BUS_ID_W-1:0],data[127:0],resp[3:0],last,valid,ready}`、`aw{…同 ar}`、`w{data[127:0],strb[15:0],last,valid,ready}`、`b{id[BUS_ID_W-1:0],resp[1:0],valid,ready}`；`BUS_ID_W=4`；输出经 `bus_cdc` 打拍（手册 §11.1.1） |
| `dcp_*`（AXI4 slave） | `ar{id[DCP_ID_W-1:0],addr,len,size,burst,cache[3:0],lock,valid,ready}`、`r{id[DCP_ID_W-1:0],data[127:0],resp[1:0],last,valid,ready}`、`aw/w/b` 对称；`DCP_ID_W=5`（手册 §11.2 / `ip_list.md` IP-05 的 5-bit `AxID`，与主口 `BUS_ID_W=4` 无关）；属性非法回 `SLVERR` |
| `llp_*`（AXI4 master） | `ar{id[7:0],addr,len=0,size[2:0],burst=INCR,lock,valid,ready}`、`r`、`aw/w/b` 对称；`llp_r_err/llp_b_err` → `bus_err_map`。LLP 的 8 bit ID 是手册 §11.3.2 的 `{coreid, class}` 编码，独立于 `BUS_ID_W`（见 §9.3） |
| `ciu_probe_*`（CIU→L1D） | `req_valid/req_ready`、`cmd[2:0]`=`SnpShared/SnpClean/SnpCleanInvalid/SnpMakeInvalid/SnpUnique`、`addr[PA_W-1:0]`、`tag[3:0]`、`rsp_valid`、`rsp_state[1:0]`（`I/S/E/M`）、`rsp_data[511:0]`、`rsp_dirty` |
| `ciu_l2_*`（CIU→L2） | `req{op[1:0]=SNOOP_FILL/SELF_CMO, addr, state_in[1:0]}`、`rsp{state_out[1:0], hit, data[511:0]}`；L2 tag 是单核 MESI 的唯一目录载体 |

## 4 存储组织、地址映射与 ECC 布局

```text
PA[5:0] line offset (64 B) | PA[15:6] SET (10 bit, 1024 组) | PA[6] BANK (bank0=偶行, bank1=奇行) | PA[39:16] TAG (24 b @PA40, 40 b @PA48)
```

| 阵列 | 组织 | 校验（声明） | M2 实现 |
|---|---|---|---|
| TAG RAM | 每 bank 512×16×24 b | 24 b→7 b ECC（手册 表 7.8，p.100） | SEC-DED 编解码 |
| Dirty RAM | 每 bank 512×16×{state,dirty} | 8 b 粒度→5 b ECC | 仅 dirty 位复制，无 ECC |
| DATA RAM | 每 bank 512×16×512 b（4×128 b） | 64 b→8 b ECC | SEC-DED 编解码 |
| Snoop filter | M4 | 手册 RAMID 3…6 | 未实现（单核不需要） |

- 单 bank 拍读 4×128 bit = 64 B；两 bank 同拍 = 1024 bit。ECC：**1 bit 纠正并返回正确数据、2 bit 检测**，
  2 bit 使命中行无效并上报 PLIC ID=1（手册 §7.7.3），数据带 `poison` 但 M2 不转 `mcause`（§14）；
  `L2_ECC_EN=0` 时不写/不检查校验位。声明但 M2 不做：Dirty/Snoop-filter ECC、`MEICR2` 注入、
  `MCER2.FIX_CNT/RAMID` 统计。

## 5 流水线与 RAM 延时

| 级 | 名称 | 工作 | 拍数 |
|---|---|---|---|
| `L0` | ARB | 5 源仲裁、bank 冲突检测、发请求 | 1（冲突入重放寄存器） |
| `L1`–`L3` | TSETUP/TACC/CMP | 可选输入打拍；TAG RAM 访问；16 路比较、状态读出、hit/miss | `L2_TAG_SETUP_FLOP`(0/1) + `L2_TAG_LAT`(1…5；≥2 时 RAM 时钟 2 分频，手册 §7.4.4) + 1 |
| `L4` | DACC | DATA RAM 访问（仅 hit，way 已选定） | `L2_DATA_SETUP_FLOP`+`L2_DATA_LAT` |
| `L5` | CHK/RESP | ECC、对齐、格式化 512 b；回填 L1 或响应（检错与响应同拍） | 1 |

命中延迟 = `1(L0 ARB) + TSETUP + TLTNCY + 1(CMP) + DSETUP + DLTNCY + 1(CHK/RESP)` = `3 + TSETUP + TLTNCY + DSETUP + DLTNCY`：

| 配置 | TSETUP | TLTNCY | DSETUP | DLTNCY | L2 hit | L1 miss→refill（+2） |
|---|---|---|---|---|---|---|
| 最小 | 0 | 1 | 0 | 1 | 5 | 7 |
| **默认** | 1 | 2 | 1 | 3 | **10** | **12** |
| 中 | 1 | 3 | 1 | 4 | 12 | 14 |
| 最大 | 1 | 5 | 1 | 8 | 18 | 20 |

默认行 = `params_pkg` 的 `L2_TAG_SETUP_FLOP=1`、`L2_TAG_LAT=2`、`L2_DATA_SETUP_FLOP=1`、`L2_DATA_LAT=3`，
故 L2 hit = `3 + 1 + 2 + 1 + 3 = 10`、L1 miss→refill = `10 + 2 = 12`；10 拍落在 `architecture.md` §3 的
`L2 hit +10~14` 下限，与 `model_spec.md` 的 10 拍模型一致。中档 `3+1+3+1+4 = 12` 也在区间内；最小档 5 拍
低于区间（仅单元 TB 快速模型用，不代表可综合 RAM 时序）；最大档 18 拍超预算，仅用于慢 SRAM（§14）。手册
有效上限 TAG 5 拍、DATA 9 拍（含 setup，表 7.3/7.4）。数据 RAM 只在 `L3` 选定 way 后启动（16 路全读需
16×64 B，不做）；miss 时 `L3`→分配 MSHR→发总线，refill 由 `l2_fill` 写 DATA RAM 并旁路到 `RESP`；同拍两
请求必须 `PA[6]` 不同，同 bank 时低优先级在 `L0` 重放、相对顺序不变。

## 6 请求/响应 FSM、MSHR 与 outstanding

### 6.1 主请求 FSM（每 bank 一份）

| 状态 | 动作 | 迁移 |
|---|---|---|
| `IDLE`→`ARB` | 等 `L0` 请求；检查 bank/way/写口 | `TAG` 或回 `IDLE`（重放） |
| `TAG`→`CMP` | 等 `TLTNCY`；16 路比较 | hit→`DATA`；miss→`MISS`；CMO 命中→`UPD`（更新 dirty/状态/ECC 后回 `IDLE`） |
| `DATA`→`RESP` | 读 4 微块、ECC/对齐、单拍输出（`L5` 的检错与响应同拍） | `RESP` 等 `rsp_ready`→`IDLE` |
| `MISS`→`WB_WAIT`→`BUS_REQ` | 分配 MSHR/写回槽（失败→`STALL`）；等 victim 腾槽；发 AR/AW 登记 ID | `IDLE`（响应由 MSHR 处理） |

### 6.2 MSHR 与写回

MSHR 32 项（`L2_MSHR`；项索引 `$clog2(L2_MSHR)` = 5 bit），字段 `valid, addr[PA_W-1:6], state{DATA,ERR,DONE},
rsp_id[3:0], rsp_port[1:0], beat_cnt[2:0], buf[4][127:0]`；同拍次级 miss 到同一行合并入已存在项，`rsp_port`
记等待者（L1D 4 / L1I 2 / PF 1 / DCP 1）；满且无同地址项时 `L0` 停等（PMU `L2_MSHR_FULL`）。32 项中同一
时刻最多 `BUS_RD_OSTD=8` 项已发 AR 并占用读槽（§6.3），其余项停在“等 victim 腾槽/待发 AR”，故 MSHR
深度 32 ≠ 32 笔并发总线读；32 = `L2_MSHR` 由 `params_pkg` 给定。写回/替换：`IDLE→PICK(victim 指针)→DIRTY?→{WB_ALLOC
等队列槽→WB_SEND→WB_DONE}→FILL_WAIT→WRITE_LINE(TAG+DATA+ECC)→IDLE`；clean 行跳过 `WB_*`，victim 指针
每替换 +1（FIFO 环形）；写回队列深度 `MSHR_WB=4`（与写类 `00_xx` 的 4 槽一一对应，§6.3）。

**MSHR 归属与“请求比对”判定（I-27）**：tag 比较结果 `cmp_valid` 只表示“4 拍前的 tag 读比完了”，
并不表示它属于当前请求——`RETAG` 重试与整表 CMO 扫描（每组的 tag 读）也会在之后给出 cmp。因此
**分配 MSHR / 启动数据读 / 判定 hit-miss / 触发 victim 写回都只在 bank 仍停在 `TAG`（等本笔请求的
比较结果）时生效**；扫描的组比较（tag=0，必然 miss）不得分配 MSHR（旧实现不过滤，会用上一笔请求的
`op/addr` 误分配，留下 `is_wr=1` 的项）。写项（`is_wr`，写 miss / ProbeRsp 响应）的合并数据只在
分配它的 bank 的上下文里，只能由该 bank 走完 `MISS→DATA→WMERGE→RESP` 交付后释放，**不参与 `MRSP`
重放**；`DONE` 读项则在任一 bank 回到 `IDLE` 时按 `addr[6]` 归属经 `MRSP` 重放。“`DONE` + 无 bank
认领 + （写项 或不可被 `MRSP` 捡起）”即孤儿（永久占位→`L2_MSHR_FULL` 卡死全部请求）：RTL 有其 SIM
断言（`[l2] mshr orphan`）兜底，`verification/tb/unit/l2/tb_l2_miss` 用例 16（写 miss 与整表 CMO 扫描并发）覆盖。

**分配原子性（I-86）**：MSHR 分配必须与 bank 进入“miss 等待”状态**同拍原子**——分配条件里显式包含
victim 写回槽可用（`!victim_dirty || wb_push_ready`），bank 只有在 `mshr_alloc_ok && alloc_bank==b`
时才从 `TAG` 进 `PENDW`，否则回 `RETAG` 且**不分配**。旧实现先无条件分配、失败再 `RETAG`，会留下
“已分配但无人认领”的孤儿：写项被 `MRSP` 排除，后续同址写请求又在 `wr_hazard` 上无限 `RETAG`
（`bank_ready` 恒 0、无 AXI、最终 `L2_MSHR_FULL` 卡死全 L2）。RTL SIM 断言
`[l2] mshr alloc not claimed atomically` 检查“分配后下一拍该 bank 必须停在 `PENDW` 且 `c_midx`
就是被分配项”；`verification/tb/unit/l2/tb_l2_miss` 用例 17 用 `force wb_push_ready=0` 直接覆盖该路径
（变异：恢复旧的非原子分配 ⇒ 断言立即报错）。`PENDW` 还兜底检查项是否已被释放（`!mshr_valid`
→ `RETAG`），任何情况下都不在已消失的事务上等待。另设 SIM 看门狗：bank 连续 >4K 拍 `ready=0`
且总线上无任何事务（扫描期间除外）即 `$error("[l2-stall] ...")` 并转储 `bst/slot/mrsp/scan/op/addr`
等全部授权项，防止同类“静默挂死”再次逃过回归。

### 6.3 ACE/AXI 主端口 ID 与 outstanding

`AxID = {class[1:0], slot[1:0]}`（`BUS_ID_W=4`；`requirements.md` §1.2 的 4-bit ID）：

| `AxID[3:0]` | 通道 | 用途 | 槽位 | 上限 |
|---|---|---|---|---|
| `00_00`…`00_11` | 读 | L1D 行 refill | 0…3 | 4 |
| `01_00`/`01_01` | 读 | L1I / TLB 回填 | 0…1 | 2 |
| `10_00` | 读 | L2 预取 | 0 | 1 |
| `11_00` | 读 | DCP allocate 读 | 0 | 1 |
| `00_00`…`00_11` | 写 | L2 脏行替换写回 | 0…3 | 4 |
| `01_00`/`01_01` | 写 | L1D 脏写回 / CMO Clean | 0…1 | 2 |
| `10_00` | 写 | DCP write-allocate | 0 | 1 |
| `11_00` | 写 | DCP no-allocate 写 | 0 | 1 |
| **合计** | 读 / 写 | — | — | **8 / 8** |

- 读类上限和 = `4+2+1+1 = 8` = `BUS_RD_OSTD`，写类上限和 = `4+2+1+1 = 8` = `BUS_WR_OSTD`；4 bit 提供 16 个码，
  每方向只用 8 个。AXI 的 AR/R 与 AW/W/B 是各自独立的排序域，故同一 4-bit 码可同时在 AR 与 AW 上在飞；
  “ID 不复用”按**每通道方向**成立（`requirements.md` R-09）。
- 本表只描述**ACE-lite 主口**的 `AxID`（`BUS_ID_W=4`）；其中“DCP allocate 读/写”是主口代表 DCP 发起的事务，仍用主口 4-bit 码。
  DCP **slave 端口**自身的 `AxID` 宽 5 bit（`DCP_ID_W`，手册 §11.2 / `ip_list.md` IP-05），两套编号互不复用，不可混同。
- 单槽位类（`10_00`/`11_00`）内部串行复用同一 ID；`slot` 在 tracker 中唯一标识在飞事务；写回队列 `MSHR_WB=4`
  项与写类 `00_xx` 的 4 槽一一对应（满即停 `WB_ALLOC`）；每 ID 最多 1 个未完成 burst（`AxLEN=3` 的 4 拍同一
  ID，`last` 释放）。non-cacheable/device 走 LLP（§9.3），不占 8+8 槽，故本表可静态验证“和 = 8”。

## 7 填充、写回、替换、CMO、预取、exclusive

- **填充**：128 bit×4 拍 = 64 B；按 `[1:0]` 选 4 微块，`last` 拍置 `VALID`；L1D 回填可先于阵列写，L1I 晚一拍。
  **错误口径**：任一拍 `RRESP` 非 OKAY 的 refill（按突发累积，不只看 last 拍）**不写数据阵列**，与「不建立
  tag」同生同死 —— 否则被替换行的旧 tag 仍在，数据却已被错误 beat 覆盖，之后命中该行会读到垃圾
  （I-L2-WB-LOSS）。
  **写策略**：write-back + write-allocate；整行写直接建行（`MakeUnique`）；32 B 与任意字节 strobe 用 DATA RAM
  byte-enable 原地合并，不做 read-modify-write。**写回**：dirty victim ⇒ `AWID[3:2]=2'b00`（写类 `00_xx`）、`AWLEN=3`、`WSTRB`
  全 1、ACE `WriteBack`（`AWDOMAIN=2'b01, AWSNOOP=WriteBack`，手册 表 11.6）；clean ⇒ `Evict`。
- **CMO**：`cbo.clean/flush/inval`、`dcache.cva/cpa/civa/cipa`、`icache.ipa/iva/iall` → 下游 ACE
  `CleanShared/CleanInvalid/MakeInvalid` 或本地行状态更新；set/way 式按 bank 并行遍历 16 路，全量 flush
  512 组/2 bank 并行 × 16 路 = 4096 拍。**预取**：`IPRF` 0…3 行、`TPRF` 1 行、`L2PLD` 8/16/32 行（MCCR2）；
  4 KB 页边界内，跨页停止；`ARID[3:2]=2'b10`（读类 `10_00`），命中即丢弃，不置 dirty。
- **exclusive/atomic**：LR/SC 保留集在 L1D，L2 只维护 CIU 级 exclusive monitor（单核 1 个地址 granule）；
  L2 miss 的 AMO 由 L1D 发 `ReadUnique` 后本地完成，L2 不做 AMO；`AWATOMIC` 不使用；非缓存 AMO/LR/SC 走
  LLP 的 `lock=1`（手册 §11.3.3）。
- **替换选择实现（T-06，2026-11-25）**：策略语义不变（无效路优先 → 最低路号；否则选最老行；新行
  `age = max_age+1`），但结构从「三遍 16 深度串行扫描」改为**三条互不依赖的平衡归约树**
  （`openpif_l2_evict`：无效优先树 / 最大 age 树 / 最老行树，各 4 级），并且 `states_i` 改由
  `tag_bank.states_now_o`（**组合**状态字，与 16 路比较同拍）驱动，选择结果在下一拍与 `cmp_*`
  一起寄存 —— **不增流水级**（L0 槽位、10 拍 miss 预算、bank FSM 都不变）。tag 侧的 16 路比较
  与 MSHR 的 32 项「同址匹配 / 最低空项 / AR 选择」也同步改为平衡树；并列 tie-break（多路同时
  命中取最低路号、age 并列取最低路号）与原串行扫描逐位等价。


## 8 一致性：CIU 单核 MESI、snoop buffer、L1D probe

行状态（L2 tag 2 bit）：`I` 无效、`S` 可能共享且干净、`E` 唯一干净、`M` 唯一脏。

| 事件 | 当前 | 动作 | 新状态 |
|---|---|---|---|
| L1D `ReadShared`/`ReadUnique` miss | I | 总线 `ReadNotSharedDirty`/`ReadUnique` + 分配 | `E`/`M` |
| L1D 整行写 | S/E | 本地升级（单核无竞争者） | `M` |
| DCP 读命中 M / E/S | M / E,S | probe L1D `SnpClean` 合并脏数据后返回 / 直接返回 | `S` |
| DCP 写命中 M / S | M / S | probe `SnpCleanInvalid` 取脏数据 / `SnpMakeInvalid` | `I`（写后按策略回填 `M`） |
| 自 CMO flush / 替换 | M | 写回后无效 / `WriteBack` 后填新行 | `I` / 新行 `E/M` |

- **snoop buffer 2 项**：每项 `{valid, addr, cmd, tag, state, wait_mask}`；两项并行服务两笔 DCP 事务，第三笔
  反压（拉低 `arready/awready`），同地址按项序串行。**probe 生命周期**：CIU 发 probe → L1D 在 `E2/M1` 边界
  响应（`memory.md` 的探针端口）→ CIU 汇总数据/状态 → 更新 L2 行 → 完成 DCP 响应；probe 期间该行的 L1D
  新请求由 L1D 停等。**DVM**：单核时 `icache.iall*/iva/ipa`、`sfence.vma` 由 `ciu_dvm` 直接广播给 L1I 与
  MMU（零总线事务），多核 M4 改走 ACE `DVM Message`+`DVM Complete`。**内存序**：`AxDOMAIN` 只发 `2'b01`
  （inner shareable）与 `2'b11`（system）；`ARSNOOP` 按手册 表 11.6 选型。

## 9 总线：ACE/AXI 主端口、DCP、LLP、时钟桥

**9.1 ACE/AXI 主端口**：地址宽 `PA40`→`[39:0]`、`PA48`→`[47:0]`、ACE+Sv48+PA40→`[43:0]`（手册 §11.1.6
表 11.5）；数据 128 bit；`AxLEN ∈ {0,3}`；`ARBURST ∈ {INCR, WRAP4}`，写只用 INCR；`AxSIZE ∈ {0…4}`；
`AxCACHE[3:0]` 按手册 §11.1.6 置 Other Allocate/Allocate/Modifiable/Bufferable；只发 AXI 子集（手册
§11.1.3），SoC 集成不得依赖具体 ID 或传输类型。ACE 选型：allocate 读→`ReadNotSharedDirty`；no-allocate
读→`ReadOnce`；miss 写→`ReadUnique`；S 态部分写→`CleanUnique`；整行写→`MakeUnique`；CMO→`CleanShared/
CleanInvalid/MakeInvalid`；脏行替换→`WriteBack`，clean→`Evict`。`AxPROT` 由 PMP/权限推导。

**9.2 DCP 从端口（AXI4 slave，128 bit，5 bit ID = `DCP_ID_W`）**，准入检查不满足即 `SLVERR`（手册 §11.2.2）：

| 检查 | 合法值 |
|---|---|
| `AxBURST` / `AxLEN` | `INCR` / 0 或 3 |
| `AxCACHE[3:0]` | `4'b1111`、`4'b1011`、`4'b0111` |
| `AxSIZE[2:0]` / `AxLOCK` | `3'b100`（16 B）/ 必须 0（不支持独占） |
| 对齐 / `WSTRB` | LEN=0 →16 B、LEN=3 →64 B；LEN=3 时全 1 |

- 分配行为（手册 §11.2.3）：读 `CACHE=1111/0111` 且 L1D/L2 均 miss 时分配 L2（可触发替换），`1011` 不影响
  L1/L2；写 `1111/1011` 完成后更新/分配 L2，`0111` 命中写 L2、miss 直接出总线。读写各最多 8 并发
  （手册 §11.2.1），由 `dcp` 侧 `id[DCP_ID_W-1:0]`（5 bit，32 个码 ≫ 8 并发，按 `ip_list.md` IP-05 的端口宽度）tracker 保证，超出反压。

**9.3 LLP（AXI4 master，128 bit）**：仅 `INCR`、`LEN=0`、`SIZE=0…4`，支持非对齐与独占，不支持
`FIXED/WRAP`（手册 §11.3.3）；单核 4 读/4 写 outstanding（手册上限 7/12，不取满，`LLP_*_OSTD` 可配但不得
超限）。`ARID = {1'b0, 2'b00(coreid), 5'hXX}`：`00…01` NC weak 读、`10` NC 取指、`1d` strong 读、`1e`
抢锁；`AWID` 同构；同一 ID 不同时出现在主端口与 LLP（手册 §11.3.2 注）。**ID 宽度**：LLP 的 8 bit 是手册
`{coreid, class}` 编码（位宽不是可配参数，也不是 `BUS_ID_W`），与 9.1/9.2 的 4-bit ACE-lite ID 分属不同端口，
不参与 §6.3 的 8+8 槽表。用途：non-cacheable normal
memory、device、CLINT/PLIC/UART，绕开主端口带宽。

**9.4 时钟比桥（`bus_cdc`）**：`SYS:CPU = 1:N`，`N∈{1…8}` 同步整数比，`N=1` 时整条桥由 `generate` 旁路；
每通道深度 8 异步 FIFO（AR/AW 8×~72 b、W 8×128 b、R 8×~140 b、B 8×~10 b），gray 指针 + 两级同步器，
`valid` 入 FIFO 后不回撤、满则反压 CPU 侧；两侧 `rst_n` 各自同步释放，FIFO 指针在两侧均释放后清零。

**9.5 SYNC 通道（as-built，I-125）**：CPU 侧 `sync_req_i` 是**电平**请求（LSU 一直保持到本地
barrier 排空，直到 `sq/lq/nc/pipe` 全空），总线侧 `bus_sync_req_o`/`bus_sync_ack_i` 是**单次握手**。
两者的匹配规则（`rtl/l2/openpif_l2.sv`）：

- `sync_seen_q`：发出一次总线 sync 时置 1，**只在 `sync_req_i` 回低时清 0**；受理条件为
  `!sync_pend_q && !sync_seen_q && sync_req_i && l2_quiet`。即"一个请求电平最多一次总线 sync"。
- `l2_quiet` = `mshr_valid=='0 && !wb_busy && rsp_vld=='0 && nc_req_ready`。**必须包含 NC 旁路
  引擎**：NC 事务在等 AW/AR 时仍是本地在飞事务，漏掉它会让 L2 先发总线 sync。
- 与主口门控的关系：`openpif_bus_axi_master` 的 `aw_ok/ar_ok` 含 `!sync_active_q && !sync_req_i`
  （`rtl/bus/openpif_bus_axi_master.sv:133/135`）。因此若 L2 在 `sync_req_i` 仍为高时反复重发
  `bus_sync_req_o`，总线侧 `sync_active` 长期有效 ⇒ **AW 永不受理** ⇒ NC 写拿不到 B、SQ 排不空、
  barrier 永不完成（i100_unalign / plic_int 的 printf 第 2 笔起无 B 的活锁）。
- 时序：ack 后 `sync_ack_o` 是单拍脉冲；CPU 侧不消费它（barrier 完成由 LSU 本地 drain 判定），
  L2 的 `sync_pend_q` 只用于保证总线侧确实排空，并在 ack 后自清。
- 判据：`verification/tb/unit/l2/l2_sync_check.sv` 以 `bind` 常驻在 `openpif_l2` 上——
  `l2_sync_one_per_level`（同一 `sync_req_i` 电平内 `bus_sync_req_o` 只允许一个上升沿，只看外部
  握手，不引用 `sync_seen_q`，删掉 seen 位也会红）与 `l2_sync_pend_bounded`（`sync_pend_q` 必须
  在 4096 拍内被 ack 清掉）。

**9.6 NC 旁路读地址（as-built，I-126）**：`openpif_l2_nc` 的**读** ARADDR 直发**精确字节地址**
（不做 16 B 对齐下压），16 B beat 不变（主口 `AxSIZE=3'b100`，从端返回含该访问的窗口，8 B lane
仍按 `addr[3]` 选择）。原因：设备/MMIO 寄存器的副作用按精确地址译码（PLIC claim `+0x0020_0004`、
timer read-clear、UART）；下压成 `+0x0020_0000` 会把 claim 读当成 threshold 读 ⇒ claim 计数为 0、
pending 清不掉、MEIP 永久保持（`plic_int` 表现为中断重入 + `irq_not_delivered`）。**写**的 AWADDR
仍保持 16 B 对齐，字节由 `WSTRB` 选通（§9.2 的窄传输规则；I-94 的 strobe 生成不变）。

## 10 错误响应与 mcause 映射

| 来源 | 响应 | 行为 | mcause |
|---|---|---|---|
| 主端口读 L1D / L1I refill | `SLVERR`/`DECERR` | 不分配行（不写 tag，也不写数据阵列 ⇒ 被替换行内容不变）；`rsp_err` 沿 MSHR 归属回 L1D / 丢弃行并向 L1I 报错 | 5 `Load access fault` / 1 `Instruction access fault` |
| 主端口读 PTW/TLB、预取 | 同上 | PTW 报错（`system.md`）/ 静默丢弃只计 PMU | 5 或 7 / 无 |
| 主端口写 写回/CMO | 同上 | **忽略**（手册 表 11.4，p.129） | 无 |
| exclusive 读 `OKAY`/`EXOKAY`；exclusive 写 `OKAY` | 不支持 exclusive / 成功；抢锁失败 | 读：报访问错误 / 正常；写：`SC` 写 rd=1，不报异常 | 5 或 7 / — / 无 |
| DCP 属性非法 / LLP 读 / LLP 写 | `SLVERR`/`DECERR` | 不分配且不触碰 L1D / 报访问错误 / 忽略 | 无 / 5 / 无 |
| L2 ECC 2 bit | 行无效 + PLIC ID=1 | 不产生 `mcause`（M2） | 无 |

- 投递路径：L2 只置 `rsp_err`，L1D 按 MSHR 归属把错误挂到发起 load/store 的 uop，`W1` 精确提交（`D-12`），
  `mtval` = 该访问的虚拟地址；写错误不可精确报告（写已退休），只计 `L2_WB_ERR` 并发总线/ECC 错误中断。

## 11 复位与初始化

1. `rst_n` 释放后进入 `INIT`：每拍对两 bank 各无效化一个 way 项（`WAY_CNT[3:0]`、`SET_CNT[8:0]`），清
   `VALID/DIRTY` 并写回 ECC；总拍数 = 512 组 × 16 路 = **8192 拍**（@2 GHz ≈ 4.1 µs）。
2. `INIT` 期间 `l2_mode=BYPASS`：请求直通总线且不分配，保证 boot 取指可用（呼应手册 §7.6 复位自动无效化）。
3. `INIT_DONE` 后 `l2_mode=NORMAL`；L2 不可软件关闭（手册 §7.6），`L2EN` 只控制“L1 关闭时是否允许分配”。
4. `MCCR2` 复位值取硬件配置：`TLTNCY/DLTNCY/TSETUP/DSETUP` 由 `L2_TAG_LAT-1`/`L2_DATA_LAT-1`/
   `L2_TAG_SETUP_FLOP`/`L2_DATA_SETUP_FLOP` 生成（默认 1/2/1/1，见 §5），`TSETUP/DSETUP` 只读；`ECCEN` =
   `L2_ECC_EN`；`IPRF/TPRF/L2PLD = 0`；`RFE` 只读 0（非包含，见 §14）。`ciu_mesi` 复位清 exclusive
   monitor 与 snoop buffer；`bus_top` 在 `init_done` 前不接受事务，`arvalid/awvalid` 保持 0。

### 11.1 as-built：INIT 扫描与真实流量的隔离（I-144）

**现状（RTL 实现）**：第 2 条的"`INIT` 期间 BYPASS、不分配"**未实现**。RTL 在 `init_done` 之前照常受理
请求并分配/填充（`bypass_o = !init_done_o` 只作为状态输出，没有消费方）。因此复位扫描（8192 拍）与真实
流量**并发**：扫描指针按 `{set, way}` 单调走，而真实流量会在指针**之后**的组/路建立行。旧实现无条件
盲写 INVALID，于是把真实行抹掉——若该行是脏行（例如 L1D `fence.i` clean-all 刚合并进 L2、或 victim
写回刚落地），数据只存在于 L2 ⇒ **永久丢失**。实测（`m3_xt`）：clean-all 在 cycle 356..386 把
`PA 0x8000_0500` 的脏行（含 `0x1c45a28b`）正确合并进 L2，扫描指针 cycle 391 把该行清零（无写回），
随后预取以 AXI 旧值整行覆盖，L1I 冷回填读到 0 ⇒ fence.i 首触可见性丢失（w1 bit0=1）。

**实现**：每个 bank 一份 512 bit `set_touched_q`。任何真正落到数据阵列的写（fill / merge / scrub，
`dat_wr_en && wr_strb != 0`）把该组置位；INIT 扫描遇到已置位的组**整组跳过**（`init_skip_set`，一个
脉冲推进到下一组），不清、不覆盖。零时序/零拍数代价（不 stall 核、不加 boot latency）。

**残留风险（已裁决接受，需登记）**：被跳过的组里，**从未被真实写过的 way** 可能保留上电垃圾；若该垃圾
的 tag 恰好与后续访问相等（概率 ≈ 2^-`L2_TAG_W` / way），会出现假命中。缓解：(a) tag 阵列有 SEC-DED，
多数垃圾被判不可纠错（`cmp_uncorr` → 视为无效/走 refill）；(b) 未被真实流量碰过的组仍走完整扫描。
**升级路径**（若后续判定该风险不可接受）：把 `set_touched_q` 从"每 bank 512 bit"扩为 **per-(set,way)
8192 bit/bank**：块选无需新增 mux 树（扫描指针本身就是 `{set,way}`，直接索引一位），只增
2 × 8192 = **16 Kb flop（≈2 KB，约为现版的 16 倍）** + 写口多一路 `dat_wr_way` 索引；扫描语义变为
"只跳过被真实写过的 way"，其余 way 照常清扫，可完全消除假命中风险。**推荐**：先在 VCS 4 态确认无 X
垃圾命中；若出现 X/假命中相关失败，再升到 per-way（改动局部，`init_skip_set` 换成
`init_skip_way = set_touched_q[b][{init_set[b], init_way[b]}]` 即可）。
**不采用**的选项：核启动前等 `init_done`（+8192 拍 boot latency，会移动 CoreMark 基线）。

## 12 PMU 事件

| 编号 | 事件（tap 点） |
|---|---|
| 0–8 | `L2_ACCESS`（`l0_arb` 接受数）/ `L2_HIT`、`L2_MISS`（`L3`）/ `L2_BANK_CONFLICT`（同 bank 重放拍）/ `L2_MSHR_FULL`（停等拍）/ `L2_REFILL`（按 ARID 分类）/ `L2_WB_DIRTY`（`WB_SEND`）/ `L2_WB_ERR`（写回错误）/ `L2_SNOOP`（`ciu_snoop` 接受项） |
| 9–17 | `L2_SNOOP_HIT_L1D`（probe 非 `I`）/ `L2_ECC_CORR` / `L2_ECC_UNCORR` / `L2_PF_ISSUE` / `L2_PF_USEFUL`（256 拍内被用）/ `BUS_RD_OSTD_MAX` / `BUS_WR_OSTD_MAX`（tracker 高水位）/ `LLP_RD` / `LLP_WR` |

## 13 验证钩子

| 用例（`verification/testcases/unit/l2/`） | 施加 | 判定 |
|---|---|---|
| `l2_bank_par` / `l2_bank_conflict` / `l2_row_conflict` | 同拍两请求异 bank / 同 bank / 连续两拍到同 bank 不同组 | 两行 ≤12 拍回填（默认 L1 miss→refill，§5）且 `L2_HIT=2` / 第二笔延后 1 拍、顺序不变、`L2_BANK_CONFLICT≥1` / 背靠背流水无气泡 |
| `l2_evict_dirty` / `_clean` | 填满 16 路后第 17 行 | 发 1 笔 `AWID[3:2]=2'b00` 4 拍写回、victim=指针指路 / 发 `Evict` 且少 ≥4 拍 |
| `l2_snoop_hit_m` / `l2_snoop_2buf` | DCP 读命中 L2 `M` 且 L1D 有脏副本 / 两笔不同行并发 | probe→`SnpClean`、DCP 收到 L1D 数据、行转 `S` / 两项同时推进，第 3 笔 `dcp_arready` 拉低 |
| `l2_err_load` / `_write` | refill `SLVERR` / 写回 `DECERR` | 行不分配 + `rsp_err` + `mcause=5`、`mtval`=VA / 无异常且 `L2_WB_ERR+1` |
| `l2_excl_sc` / `l2_dcp_illegal` / `l2_cdc_ratio` / `l2_init` | `EXOKAY` 与 `OKAY`；`CACHE=0000` 或 `SIZE=011`；`N=1/2/3/5/8`；复位后立即取指 | 前者 `SC` 成功、后者 rd=1 无异常；`SLVERR` 且 L2 无状态变化；每配置 1000 笔读写全匹配；8192 拍内 bypass 可服务、`init_done` 后首行可分配 |

**断言（SVA，随 RTL 交付）**：`l2_req_onehot`/`l2_bank_excl`（`L0` 每拍 ≤2 请求且两者 `addr[6]` 互异）；
`l2_rsp_stable`（`rsp_valid` 后 `rsp_rdata/rsp_id/rsp_err` 冻结至 `rsp_ready`）；`l2_mshr_unique`（无两个
`valid` 且 `addr` 相同的项）；`l2_ostd_rd`/`l2_ostd_wr`（在飞 ≤8 且按 class ≤4/2/1/1）；`l2_wb_slot`
（写类 `AWID[3:2]==2'b00` 在飞 ≤4 且 ≤ 写回队列占用）；`l2_no_alloc_on_err`（`rsp_err` 的行不得 `valid=1`）；
`l2_snoop_resp`（probe 64 拍内响应，否则 `ciu_snoop_timeout`）；`l2_cdc_no_drop`（两侧计数差 ≤ FIFO 深度）。

**SYNC 常驻断言（I-125，`verification/tb/unit/l2/l2_sync_check.sv`，`bind` 到 `openpif_l2`，随 unit 全套加载）**：
`l2_sync_one_per_level`（同一 `sync_req_i` 电平内 `bus_sync_req_o` 至多一个上升沿；违例 `$fatal`，
run.sh 以非零/缺 RESULT 判 FAIL）；`l2_sync_pend_bounded`（`sync_pend_q` 4096 拍内被 ack 清掉）。
判别力证据：同一 TB 在修复前 RTL 上 A1 触发（`PASS 32, FAIL 9`），修复后 `PASS 39, FAIL 0`。

## 14 未决项与风险

| 项 | 状态 | 处置 |
|---|---|---|
| 包含性冲突：手册 §7.4.1 要求 L1D-L2 严格包含（`RFE` 固定 1），本设计按 `D-07` 非包含 | 已决策，偏离已记录 | 一致性全依赖 §8 的 DCP probe 与 CMO；若改严格包含需在 L2 增加“L1D 行存在”位并改 `D-07` |
| 非包含下 `MCCR2.RFE` 语义 | UNKNOWN | 本设计 `RFE` 只读 0，字段是否保留待 `system.md`/CSR 组确认 |
| 最大配置（TAG 5/DATA 8 + setup 1/1 = 18 拍，§5）超出 §3 的 10~14 拍预算 | 风险 | 默认固定 `L2_TAG_LAT=2`/`L2_DATA_LAT=3`/`L2_TAG_SETUP_FLOP=1`/`L2_DATA_SETUP_FLOP=1`（10 拍）；DC 后只在“中”档（12 拍）以内调整 |
| 环形 victim 指针 vs 手册 FIFO 的等价性；LLP outstanding 取 4/4（手册 7/12） | INFERRED / 已缩水 | 16 路满相联组上行为一致，由 `l2_evict_*` 确认；LLP 只影响外设带宽，M3 外设密集时抬到 7/12 |
| 多核 snoop filter、跨核 DVM、4 核 directory | M4，未实现 | 只保留 `ciu_*` 接口；M4 新增 `ciu_dir` 与 ACE DVM 通道 |
| 2 bit ECC 的 poison 传播到 L1D/load；`MEICR2` 注入、`MCER2.FIX_CNT/RAMID`；1:8 时钟比写回带宽 | M2 不做 / M3 / 未测 | 现仅无效行 + 中断；注入用 `force` 替代；`l2_cdc_ratio` 量化，必要时写回队列扩到 8 |

## 15 接口变更请求

| 目标 | 变更 | 理由 |
|---|---|---|
| `interface.md` §2 | 新增 `L2_TAG_SETUP_FLOP`、`L2_DATA_SETUP_FLOP`、`L2_TAG_LAT`、`L2_DATA_LAT`、`L2_MSHR`、`L2_SNOOP_BUF`、`L2_ECC_EN`、`BUS_ID_W`、`ACE_ID_W`、`DCP_ID_W`、`BUS_RD_OSTD`、`BUS_WR_OSTD`、`LLP_RD_OSTD`、`LLP_WR_OSTD`、`BUS_CLK_RATIO`、`MSHR_WB` | §2 参数表只到 `L2_KB`，总线侧参数无归属；LLP 的 8 bit ID 属手册 `{coreid, class}` 编码，不引入参数 |
| `interface.md` §3 | 为 `openpif_l2` 登记 `l2_l1d_*`、`l2_l1i_*`、`ciu_l2_*`、`ciu_probe_*` 端口字段语义（`op`、`id`、`rsp_err` 等）；为 `openpif_bus` 登记 `bus_axi_*`、`dcp_*`、`llp_*` 端口与 `AxID`/outstanding 编码约束 | 本文件 §3 的跨 block 字段需先入契约，`memory.md` 才可引用；现文仅写“ACE/AXI 端口” |
| `interface.md` §1 | 增加跨时钟域约定：`rtl/bus/**` 内部为 `SYS` 域，`BUS_CLK_RATIO` 只允许 1…8 整数比 | 现文只说 core 内部不跨时钟域，未定义 SYS 域边界 |
