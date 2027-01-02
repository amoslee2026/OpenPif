---
title: OpenPif（原 OPENPIF）总线接口微架构（主口 / DCP / LLP）
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, bus, axi, dcp, llp, busif]
related_docs:
  - mas_backend.md
  - mas_l2.md
  - ../spec/interrupt_bus.md
  - assumptions.md
  - provenance.md
section_meta: []
---

# OpenPif（原 OPENPIF）总线接口微架构（主口 / DCP / LLP）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

| 章节 | 内容 |
|---|---|
| §1 | 需求映射（手册 §11.1–§11.3 → RTL 落点） |
| §2 | `openpif_axi_master`：主设备接口引擎（WRAP4/lock/flopped/1:N） |
| §3 | `openpif_axi_mst`：通用 AXI4 主口引擎（多 ID、乱序、全 size） |
| §4 | `openpif_dcp`：设备一致性从口（合法性判据、`slvif_clk_en`） |
| §5 | `openpif_llp`：低延时外设主口（LEN=0、非对齐、merge、ID 编码） |
| §6 | `openpif_busif` 扩展（关键字优先回填、低功耗握手、分频） |
| §7 | 不实现项与理由 |
| §8 | 验证（单元测试 / 回归） |
| §9 | 遗留与依赖 |

> 本文是 R3S1 第 11 章（总线接口，PDF p127–143）在 `rtl/bus/` 的落地说明与验收口径。
> 覆盖模块：`openpif_axi_master`（主设备接口引擎）、`openpif_axi_mst`（通用 AXI4 主口
> 引擎）、`openpif_ace_master`（ACE 主口：5 通道 + AC/CR/CD + DVM，`ACE_EN` 默认 0）、
> `openpif_dcp` / `openpif_dcp_top`（设备一致性从口，`DCP_EN` 默认 0）、
> `openpif_llp` / `openpif_llp_top`（低延时外设主口，`LLP_EN` 默认 0），以及
> `openpif_busif` 的相应扩展。ACE/DCP/LLP 的集成接线见 `plan/ongoing/wiring/TrackC.md`。
> 编码常量（ARSNOOP/AWSNOOP/ACSNOOP/CRRESP/AxDOMAIN/AxBAR/DVM 报文头）集中在
> `rtl/bus/openpif_bus_defs_pkg.sv`。
>
> 【设计选择】标注本文冻结、手册未写死的取值。

## 1 需求映射（手册 → RTL）

| 手册条目 | 要求 | RTL 落点 | 状态 |
|---|---|---|---|
| §11.1.1（p127） | AMBA4 ACE/AXI、128 bit | `openpif_bus_axi_master`（`BUS_BUSTYPE=1` 默认 ACE-lite，`QY_BUS_AXI4` 切 AXI4）；**无独立 ACE 主口/AC/CR/CD** `@spec-ref rtl/common/openpif_params_pkg.sv:335-340` | ⚠️ 部分 |
| §11.1.1 | 系统时钟与 CPU 主时钟不同频率比（1:N，N≤8） | `openpif_axi_master.clk_en` + `openpif_busif.sys_clk_div`；`openpif_axi_mst.clk_en`；`openpif_llp.clk_div` | ✅ |
| §11.1.1 | 所有输出信号 flopped out | AR/AW 一级输出寄存器、W 一级 skid、`RREADY`/`BREADY` 寄存器 | ✅ |
| §11.1.2（p127–128） | 读 7n+42、写 12n+32（Device 写 ≤8） | as-built 每核读 **8**、写 **8**（`BUS_RD_OSTD`/`BUS_WR_OSTD`，同 ID 串行） `@spec-ref rtl/common/openpif_params_pkg.sv:342-343`、`@spec-ref rtl/bus/openpif_bus_axi_master.sv:5-7` | ⚠️ 数值不同 |
| §11.1.2 表 11.2/11.3 | ARID/AWID 编码（cacheable/NC/抢锁/强序） | 主口用「槽号」编码（等价语义，手册允许不依赖 ID 值）；LLP 按表 11.15/11.16 | ✅ |
| §11.1.3（p128–129） | BURST 支持 INCR 与 WRAP4 | `rd_req_burst`（`01`/`10`）+ `openpif_busif.l2_biu_fill_crit` 关键字优先回填 | ✅ |
| §11.1.3 | LEN 1 或 4 | 主口 refill/写回 LEN=0/3；`rd_req_len` 超集（0..15，4 KB 内自动分段） | ✅（超集） |
| §11.1.3 | 支持独占式访问 | `ARLOCK`/`AWLOCK` + `EXOKAY` 原样透传 | ✅ |
| §11.1.3 | SIZE 1/2/4/8/16 B | 主口固定 16 B（NC 单拍由 L2 侧保证）；LLP 000..100 | ✅ |
| §11.1.4/11.1.5（p129） | OKAY/EXOKAY/SLVERR/DECERR 与异常行为 | 2 bit 响应原样保留；读错误 → access fault，写错误忽略（`busif` 现有路径） | ✅ |
| §11.2（p137–140） | DCP：AXI4 从口、128 bit、读写各 8 并发、输出 flopped out / 输入 flopped in | `openpif_dcp`（`N_OUT=8`、`*_d1` 输入寄存器、`slvif_pad_*` 全寄存器输出） | ✅ |
| §11.2.2 | INCR、LEN 0/3、CACHE ∈ {1111,1011,0111}、SIZE=100、无 exclusive、5 bit AxID、对齐约束、WSTRB 规则 | `openpif_dcp` 的 `xfer_ok()` 判据 → SLVERR | ✅ |
| §11.2.3 | ARCACHE/AWCACHE 决定 L2 分配行为 | DCP 把 `cache` 原样透传到一致性目标端口（分配逻辑在 L2 侧） | ✅（透传） |
| §11.2.4/11.2.5 | 响应仅 OKAY/SLVERR | `RESP_OKAY`/`RESP_SLVERR` | ✅ |
| §11.2.6 表 11.13 | `pad_slvif_*`/`slvif_pad_*` 信号名与位宽 | 端口名逐一对应 | ✅ |
| §11.3.1（p141） | LLP：128 bit、40/48 地址、7n/12n、1:N（N≤8）、全响应、非对齐 | **not-implemented**：RTL 无 LLP 端口，`LLP_RD/WR_OSTD` 未被消费 `@spec-ref rtl/soc/openpif_soc.sv:29` | ❌ |
| §11.3.2 表 11.14/11.15/11.16 | outstanding 与 ARID/AWID 编码 | **not-implemented**（同上） | ❌ |
| §11.3.3（p142） | 仅 INCR、LEN=0、支持 exclusive、NC normal/device、非对齐、SIZE 0..4、NC 写 merge | **not-implemented**（同上） | ❌ |
| §11.3.4 | OKAY/EXOKAY/SLVERR/DECERR | 4 类透传 | ✅ |
| §2.3.3（p39） | 主设备接口「关键字优先」 | `openpif_busif.l2_biu_fill_crit` → WRAP4 回填 + `rd_rsp_idx` 落位 | ✅ |

## 2 `openpif_axi_master`（主设备接口引擎）

### 2.1 请求/响应契约

* 读：`N_RD`（默认 2）个请求槽。每槽一次一笔在飞突发；ARID = 槽号，R 通道按 `RID`
  回收到对应槽的 `FIFO_D`（默认 4）项响应 FIFO。
* 写：单槽。`AW → W 流 → B 计数`；遇 4 KB 边界或 16 拍上限自动拆成多个突发，
  拆分后地址连续、顺序保持。
* 新增（本次）：
  * `rd_req_burst[i]`：`2'b01` INCR / `2'b10` WRAP。WRAP 不分段（窗口 = 拍数 × 16 B
    ≤ 64 B，天然落在 4 KB 内），`AxADDR` = 首拍地址；每拍「窗口内序号」
    `(start_off + beat) mod 拍数` 由 `rd_rsp_idx[i]` 给出。
  * `rd_req_lock[i]` / `wr_req_lock`：直接上 `ARLOCK`/`AWLOCK`。
  * 突发编码归一：模块只支持 INCR/WRAP（§11.1.3），`rd_req_burst` 的 `2'b00`
    （FIXED）与 `2'b11`（保留）**归一为 INCR** 后才上总线，避免客户端漏接该
    端口时把非法 BURST 送上总线（`openpif_axi_mst` 的 AR/AW 同样处理）。
  * `clk_en`：CPU 域节拍；客户端侧握手只在节拍上发生（1:N，N ≤ 8）。
  * `biu_pad_arlock` / `biu_pad_awlock` 输出。

### 2.2 输出寄存

| 通道 | 实现 |
|---|---|
| AR | `arq_*` 一级输出寄存器；`ARVALID` = `arq_vld`；握手后清 `arq_vld` |
| AW | `awq_*` 一级输出寄存器（含多分段的下一段装载） |
| W | `wq_*` 一级 skid（客户端 1 拍缓冲，与 `WREADY` 解耦） |
| R/B | `rr_q` / `br_q` 寄存器化 `RREADY`/`BREADY` |

因此 pad 上每个输出都是触发器 Q 端（或 1 级译码），满足 §11.1.1。
【设计选择】代价是 AR/AW 每笔突发至少 2 拍（装载 + 握手），对 L2 refill/写回
（4 拍数据）不构成瓶颈。

### 2.3 outstanding 取值

主口按 L2 侧的缓冲规模取 `N_RD=2`（refill + NC 并行）、写单槽（写回引擎串行）。
手册的 `7n+42`/`12n+32` 是全芯片（含 LLP 与外设）的能力上限，其中 cacheable 部分
受 L2 缓冲约束；`openpif_llp` 单独提供 7n/12n。见 `mas_backend.md §7.3`。

## 3 `openpif_axi_mst`（通用主口引擎）

* 多槽（`NRS`/`NWS`），每槽独立 ID、`AxSIZE`（0..4）、`AxBURST`（INCR/WRAP）、
  `AxLOCK`，读响应按 `RID` 回收 → **不同 ID 可乱序返回**；同一 ID 由「同 ID 槽互斥」
  （`*_req_rdy` 挡住）保证保序。
* INCR 自动分段（4 KB + 16 拍上限）；WRAP 不分段；`rd_rsp_idx`/`wr_dat_idx` 给出
  窗口内序号，客户端无需自己推 wrap 回绕。
* 写：AW/W 串行（AXI4 无 WID，W 数据必须与 AW 同序），B 按 `BID` 匹配最早一笔
  「AW+W 完成」的同 ID 写；每槽 `wr_rsp_vld/_resp`。写数据由客户端按
  `wr_dat_slot`/`wr_dat_idx` 组合给出（本模块不做数据存储）。
* 输出全部寄存器化（AR/AW/W/RREADY/BREADY）。
* 客户端契约：写请求拍数 ≤ 16 且不跨 4 KB（分段是调用方职责——主口自带分段、
  LLP 只发 LEN=0）。

## 4 `openpif_dcp`（设备一致性接口）

### 4.1 结构与并发

```text
pad_slvif_* ──► 输入寄存器(_d1) ──► 合法性检查 ──► AR 队列(8) ──┐
                                                 └► AW 队列(8) ──┤
                                                                 ├─► 读引擎 ─► o_dcp_rd_req_*
                                   W 数据收集(512 bit) ──────────┘   (单笔)    ◄─ i_dcp_rd_data_*
                                                                     写引擎 ─► o_dcp_wr_req_*/data
                                                                               ◄─ i_dcp_wr_done
slvif_pad_* ◄── 全寄存器输出（R/B 数据、ID、响应、ready）
```

* 读写各 8 个请求槽（`N_OUT`），AR/AW 可连续受理进队列；内部一致性引擎按 FIFO 顺序
  逐笔执行（同 ID 保序、不同 ID 允许乱序返回）。
* 读/写引擎独立，可同时有一笔读与一笔写在进行。
* 【设计选择】一致性目标端口是**单笔请求 + 按序数据流**的客户端接口（无 tag）。
  并发能力体现在「8 笔已在队列/在飞」，吞吐由上层的 L2 端口决定。

### 4.2 合法性判据（`xfer_ok()`）

`AxBURST=01` ∧ `AxLEN ∈ {0,3}` ∧ `AxSIZE=100` ∧ `AxLOCK=0` ∧
`AxCACHE ∈ {1111,1011,0111}` ∧ 对齐（LEN=0 → 16 B；LEN=3 → 64 B）。
任一不满足 → 该笔回 SLVERR 且**不访问一致性目标**；读仍按 `LEN` 回对应拍数（数据 0），
写仍吞掉全部 W 拍再回 B。
LEN=3 的写若任一拍 `WSTRB ≠ 0xFFFF` → SLVERR。

### 4.3 `slvif_clk_en`

`clk_div[2:0]` = N-1（0 = 1:1）。模块内自由计数器产生节拍 `ce`，每个 tick 输出
`slvif_clk_en` 高 1 拍；一致性引擎（取请求、发往 L2）只在 tick 上推进，AXI 侧每拍全速。
SoC 可用它把外设侧逻辑对齐到「引擎节拍」或做低功耗门控。

## 5 `openpif_llp`（低延时外设接口）

* 独立数据通路：不经过 L2/BUSIF，直接由 `openpif_axi_mst` 实例驱动 pad。
* 每笔请求 = 一拍（`AxLEN=0`），`AxSIZE` 由客户端给出（0..4）；`llp_req_merge=1` 时按
  §11.3.3 的 NC 写 merge 规则固定 `AxSIZE=100`（`WSTRB` 任意）。
* 非对齐：地址原样发出，写数据/选通按 `addr[3:0]` 左移到真实字节 lane；读整拍返回，
  客户端按 `addr[3:0]` 取字节。
* exclusive：`llp_req_lock` → `ARLOCK`/`AWLOCK`，`EXOKAY`（`01`）原样回传。
* 响应：`llp_rsp_resp`/`llp_wr_rsp_resp` 4 类全透传。
* outstanding：as-built 主口 8/8（`BUS_RD_OSTD`/`BUS_WR_OSTD`）；**LLP 不存在**，`NRS=7`/`NWS=12` 仅为未实现需求 `@spec-ref rtl/common/openpif_params_pkg.sv:344-345`。
* ID 编码（表 11.15/11.16）：NC 弱序读 `{1'b0, coreid, 5'b00???}`（低位=槽号）、
  NC 弱序写 `{2'b00, coreid[0], 1'b0, 槽号[3:0]}`、取指 `...5'h10`、抢锁 `...5'h1e`、
  强序 `...5'h1d`。手册注明 SoC 不应依赖具体 ID 值，此处编码是本设计的落地取值，与表 11.15/11.16 一致。
* 1:N：`clk_div[2:0]` = N-1，客户端侧握手按 tick。

## 6 `openpif_busif` 的相应扩展

| 端口/行为 | 语义 | 未接线时的默认行为 |
|---|---|---|
| `sys_clk_div[2:0]` | CPU/系统节拍比 N-1（0 = 1:1） | 0 → 与 1:1 完全一致 |
| `l2_biu_fill_crit[1:0]` | refill 首拍（16 B 块）序号；非 0 → `WRAP4` 关键字优先 | 0 → INCR 顺序回填（原行为） |
| `l2_biu_nc_lock` | NC 访问置 `ARLOCK`/`AWLOCK` | 0 → normal（原行为） |
| `biu_pad_arlock`/`awlock` | 上总线 | — |
| `pad_biu_csysreq` / `biu_pad_csysack` | 低功耗请求/响应（§11.1.6） | req=0 → ack 恒 1（原行为） |

关键字优先回填：`l2_biu_fill_crit=k` 时，`ARADDR = 行首 + k×16`、`ARBURST=WRAP4`、
`ARLEN=3`；返回拍按 `rd_rsp_idx`（窗口内序号）落位到 64 B 行缓冲，因此**首拍即被请求的
16 B 块**，其余三拍随后补齐。`crit=0` 时保持 INCR 顺序回填。

## 7 不实现项与理由

| 手册条目 | 决定 | 理由 |
|---|---|---|
| §11.1.6 ACE 扩展信号（`ar*bar/domain/snoop`、`ac/cr/cd`、`rack/wack`） | **已实现**（`ACE_EN=1`） | `openpif_ace_master`：属性与地址同批寄存上台；AC/CR/CD 接 CIU 监听口；RACK/WACK 按 C3.4/C3.5 逐事务 1 周期。默认 0 时 pad 恒 0 |
| §11.1.7 Coherency Transaction（ARSNOOP 11 类 / AWSNOOP 4 类 / DVM） | **已实现**（`ACE_EN=1`） | 编码见 `openpif_bus_defs_pkg`（IHI 0022E 表 C3-7/C3-8/C3-20/C3-22）；DVM 报文按表 11.7–11.11 拼装，收侧转 CIU 失效口并自发 DVM Complete |
| 44/48 bit 地址变体 | 由 `PAW` 参数给出（默认 40） | 参数已贯通；48 位需同时改 MMU/PA 参数，属另一改动 |
| 主口 `7n+42` / `12n+32` 全量槽位 | 主口取 2 读槽 + 1 写槽，LLP 提供 7n/12n | L2 侧缓冲规模决定；手册的能力上限由「主口 + LLP」合计达成 |

## 8 验证

| 覆盖 | 位置 |
|---|---|
| INCR / WRAP4 读 / **WRAP4 写** / exclusive（EXOKAY）/ 按 ID 乱序 / 输出 flopped / 1:N clk_en | `verification/tb/unit/tb_openpif_axi_full.sv`（A 组，`openpif_axi_mst`） |
| 主口 WRAP4 关键字优先、`ARLOCK`/`AWLOCK`、flopped 输出 | 同上 B 组（`openpif_axi_master`） |
| DCP 合法/非法传输、WSTRB 规则、`slvif_clk_en`、8 笔并发受理 | 同上 C 组 |
| LLP 单拍、非对齐 lane 移位、merge 写、EXOKAY/DECERR、ID 编码 | 同上 D 组 |
| ACE 主口：属性/exclusive/RACK·WACK/AC→CR/CD/DVM 收发/关闭档 | `verification/tb/unit/tb_openpif_ace.sv`（`bash verification/tb/unit/run_ace_unit.sh`，57 项检查） |
| 本 track 定向用例入口 | `bash verification/testcases/directed/m5_ace/run_m5_ace.sh`（ACE + AXI/DCP/LLP 两组） |
| SoC 级回归 | `utils/regress.sh` 45 例（主口路径每例都在跑） |

运行：`bash verification/tb/unit/run_axi_full_unit.sh`（74 项检查）。

## 9 遗留与依赖

1. **DCP/LLP 尚未在 SoC 顶层例化**：`openpif_core`/`openpif_cluster` 的接线请求见
   `plan/wiring_req/bus.md`（DCP 的一致性目标端口需要 L2 侧实现访问通路，
   属 C2-2「共享 L2」的同一改动面）。
2. 主口 ARID/AWID 仍为槽号编码，与手册表 11.2/11.3 的位模式不同；手册允许 SoC 不依赖
   具体 ID 值，且现有 L2/BUSIF 按槽号回收。若后续要与手册逐位对齐，只需改
   `biu_pad_arid/awid` 的编码函数，不动协议。
3. `openpif_llp` 的客户端侧（LSU 的 device/NC 分流）尚未落地：目前 NC 访问仍走
   L2 → BUSIF → 主口。

---

## 10 需求表（REQ）

> 编号：本文件占用 `REQ-BUS-*` 与 `AC-BUS-*` 两个族（与 `mas_backend.md` 的 `REQ-BE-*` /
> `AC-BIU-*`/`AC-CIU-*`/`AC-CL-*`/`AC-L2-*` 不重号）。
> 一条 REQ = 一条可独立验证的能力断言；「内容」列 = 做什么 + 判定视角，可量化约束取自
> §1–§6 的 as-built 描述。与 `mas_backend.md` 的 BUSIF/CIU 条目**语义等价**的能力
> 不再新建 REQ（表中以「参见」标注，直接引用 backend 的 REQ/AC）。手册未定义、本阶段
> 不实现的项不进本表，见 §11 末尾的「未决（不进 REQ）」。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-BUS-AXIMASTER-01` | 主设备接口引擎只发出 INCR/WRAP：`rd_req_burst=2'b01/2'b10` 原样上总线，FIXED(`00`)/保留(`11`) 归一为 INCR 后才输出（判据：pad 上 `AxBURST` 永不出现 `00`/`11`）；WRAP 不分段、窗口 = 拍数×16 B ≤ 64 B | AXIMASTER | `AC-BUS-01` |
| `REQ-BUS-AXIMASTER-02` | 读 `N_RD`（默认 2）个请求槽、每槽一笔在飞，响应按 `RID` 回收到对应槽的响应 FIFO；写单槽，遇 4 KB 边界或 16 拍上限自动分段且分段后地址连续、顺序保持 | AXIMASTER | `AC-BUS-02` |
| `REQ-BUS-AXIMASTER-03` | 独占式访问：`rd_req_lock`/`wr_req_lock` 直上 `ARLOCK`/`AWLOCK`，从设备的 `EXOKAY` 原样回传客户端（不被吞成 OKAY） | AXIMASTER | `AC-BUS-03` |
| `REQ-BUS-AXIMST-01` | 通用主口多槽（`NRS`/`NWS`），每槽独立 `AxID`/`AxSIZE`(0..4)/`AxBURST`/`AxLOCK`；不同 ID 可乱序返回，同一 ID 由「同 ID 槽互斥」保证保序 | AXIMST | `AC-BUS-04` |
| `REQ-BUS-AXIMST-02` | INCR 自动分段（4 KB + 16 拍上限）、WRAP 不分段；`rd_rsp_idx`/`wr_dat_idx` 给出窗口内序号，客户端无需自行推 wrap 回绕 | AXIMST | `AC-BUS-05` |
| `REQ-BUS-AXIMST-03` | 写通道 AW/W 串行发出（AXI4 无 WID），`B` 按 `BID` 匹配最早一笔「AW+W 完成」的同 ID 写，每槽独立 `wr_rsp_vld/_resp` | AXIMST | `AC-BUS-06` |
| `REQ-BUS-AXIMST-04` | 客户端写约束被强制执行：单笔写请求 ≤16 拍且不跨 4 KB，越界由主口分段而非透传 | AXIMST | `AC-BUS-07` |
| `REQ-BUS-DCP-01` | 设备一致性从口是 AXI4 128 bit 从口，读/写各 8 个请求槽可连续受理后排队执行；输入经 `*_d1` 寄存、输出 `slvif_pad_*` 全寄存器（flopped in / flopped out），读写引擎独立、可各有一笔在飞 | DCP | `AC-BUS-08` |
| `REQ-BUS-DCP-02` | 合法性判据 `xfer_ok()`：`AxBURST=01` ∧ `AxLEN∈{0,3}` ∧ `AxSIZE=100` ∧ `AxLOCK=0` ∧ `AxCACHE∈{1111,1011,0111}` ∧ 对齐（LEN=0→16 B、LEN=3→64 B）；任一不满足 ⇒ 该笔回 `SLVERR` 且不访问一致性目标 | DCP | `AC-BUS-09` |
| `REQ-BUS-DCP-03` | 非法传输的排空语义：读仍按 `LEN` 回对应拍数（数据 0），写仍吞掉全部 W 拍后才回 B（不得提前回响应或残留 W 拍） | DCP | `AC-BUS-10` |
| `REQ-BUS-DCP-04` | LEN=3 的写若任一拍 `WSTRB ≠ 全 1`，该笔回 `SLVERR` | DCP | `AC-BUS-11` |
| `REQ-BUS-DCP-05` | 响应编码只出现 OKAY/SLVERR 两类（无 EXOKAY/DECERR 产生路径） | DCP | `AC-BUS-12` |
| `REQ-BUS-DCP-06` | `slvif_clk_en` 由 `clk_div[2:0]=N-1` 自由计数器产生，每 tick 高 1 拍；一致性引擎只在 tick 上推进、AXI 侧每拍全速 | DCP | `AC-BUS-13` |
| `REQ-BUS-LLP-01` | 低延时外设口每笔请求一拍（`AxLEN=0`），`AxSIZE` 由客户端给出（0..4）；`llp_req_merge=1` 时按 NC 写 merge 规则固定 `AxSIZE=100` 且 `WSTRB` 任意 | LLP | `AC-BUS-14` |
| `REQ-BUS-LLP-02` | 非对齐语义：地址原样发出，写数据/选通按 `addr[3:0]` 左移到真实字节 lane，读整拍返回、客户端按 `addr[3:0]` 取字节 | LLP | `AC-BUS-15` |
| `REQ-BUS-BUSIF-01` | 关键字优先回填：`l2_biu_fill_crit=k` 时 `ARADDR = 行首 + k×16`、`ARBURST=WRAP4`、`ARLEN=3`，返回拍按 `rd_rsp_idx` 落位到 64 B 行缓冲，首拍即被请求的 16 B 块；`k=0` 保持 INCR | BUSIF | `AC-BUS-16` |
| `REQ-BUS-BUSIF-02` | 扩展端口不接线时与扩展前逐拍等价：`sys_clk_div=0`（1:1）、`l2_biu_fill_crit=0`（INCR 顺序回填）、`l2_biu_nc_lock=0`（normal）、`pad_biu_csysreq=0`（`csysack` 恒 1） | BUSIF | `AC-BUS-17` |
| 参见 `REQ-BE-BIU-01` | ACE/AXI 主口、ARID/AWID 编码与 outstanding 上限（主口 42/32、LLP 每核 7/12）——与 backend 语义等价，不再新建 REQ；本文 §5 的 LLP ID 编码（本设计落地取值）与表 11.15/11.16 的一致性由该条验收 | BUSIF | `AC-BIU-01`、`AC-BIU-03` |
| 参见 `REQ-BE-BIU-02` | 总线响应与异常语义（读 SLVERR/DECERR → access fault、写错误忽略）——本文 §1/§6 只是同一能力的落点说明 | BUSIF | `AC-BIU-04` |
| 参见 `REQ-BE-BIU-03` | DVM 报文（表 11.7–11.11）拼装/解析与 DVM Complete——`openpif_ace_master` 与 CIU 共同实现，能力和验收归 backend | BUSIF | `AC-BIU-05`、`AC-BIU-06` |
| 参见 `REQ-BE-BIU-06` | 时钟比（主口 1:1…1:8、LLP 1:N）与全输出 flopped——本文 §2.2/§4.3/§5 的 `clk_en`/`slvif_clk_en` 是该能力的分模块落点 | BUSIF | `AC-BIU-10`、`AC-BIU-11`、`AC-BIU-12` |
| `REQ-BUS-ACE-01` | ACE 关闭档与 AXI 等价：`ACE_EN=0`（默认）时 ACE 专有 pad 输出（`arbar[1:0]`/`ardomain[1:0]`/`arsnoop[3:0]`/`awbar`/`awdomain`/`awsnoop[2:0]`、`ac*`/`cr*`/`cd*`、`rack`/`wack`）恒 0；AXI 通道（AR/R/AW/W/B）功能与该参数引入前的基线逐拍一致 | BUSIF | `AC-BUS-18` |
| `REQ-BUS-ACE-02` | ACE 开启档事务语义：`ACE_EN=1` 时属性（bar/domain/snoop）与地址同批寄存后上台；`arsnoop` 11 类 / `awsnoop` 4 类的编码取自 `openpif_bus_defs_pkg`（IHI 0022E 表 C3-7/C3-8）；AC 通道请求经 CIU 监听口返回 CR/CD（含末拍标记）；`rack`/`wack` 对每笔需该响应的事务恰好 1 个周期 | BUSIF | `AC-BUS-19` |

## 11 验收条件（AC）

> 「来源」列只引用本文 §1 已登记的手册出处（R3S1 第 11 章，PDF p127–143，含 §2.3.3 的
> PDF p39）或本文自身章节；手册无对应条目、只写在 §8 验证表里的判据记为 `MAS §8`。

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-BUS-01` | 突发编码归一 | 驱动 `rd_req_burst=2'b00` 与 `2'b11` 各一笔，pad 上 `AxBURST` 观测到 `2'b01`；驱动 `2'b10` 时观测到 `2'b10` 且 `AxLEN=3`、不分段 | R3S1 §11.1.3（PDF p128–129） |
| `AC-BUS-02` | 多槽回收与写分段 | 两笔并发读（不同槽）按 `RID` 分别落入各自槽的响应 FIFO；单笔跨 4 KB 的写被拆成 ≥2 个突发，`AxADDR` 连续且发出顺序与拆分顺序一致 | R3S1 §11.1.1（PDF p127）、MAS §2.1 |
| `AC-BUS-03` | 独占透传 | `rd_req_lock=1` 时 `ARLOCK=1`；从设备回 `EXOKAY`（`2'b01`）时客户端观察到相同编码 | R3S1 §11.1.3（PDF p128–129） |
| `AC-BUS-04` | 多 ID 乱序、同 ID 保序 | 两笔不同 ID 的读由从设备逆序返回，两槽均收到正确 `rdata`；同一 ID 的第二笔在首笔响应前不被受理（`req_rdy=0`） | R3S1 §11.1.2（PDF p127–128）、MAS §3 |
| `AC-BUS-05` | 自动分段与窗口序号 | INCR 跨 4 KB 的读被拆成多段且每段 ≤16 拍；WRAP 单段；`rd_rsp_idx` 序列覆盖 `0..LEN` 全排列一次 | R3S1 §11.1.3（PDF p128–129）、MAS §3 |
| `AC-BUS-06` | B 通道按 BID 匹配 | 两笔不同 ID 的写，`BID` 分别回投到发起槽；同 ID 的第二笔 B 在首笔 B 之后才出现 | R3S1 §11.1.2（PDF p127–128） |
| `AC-BUS-07` | 写约束 | 客户端发起 >16 拍或跨 4 KB 的写，pad 上观测到多个连续突发而非单笔超限突发 | MAS §3 |
| `AC-BUS-08` | 并发受理与寄存器边界 | 连发 8 笔读与 8 笔写全部被 `ARREADY`/`AWREADY` 受理后排队执行；pad 输入在 `_d1` 后使用，`slvif_pad_*` 输出相对内部状态晚 1 拍；读引擎与写引擎可同拍各有一笔在飞 | R3S1 §11.2（PDF p137–140）、MAS §4.1 |
| `AC-BUS-09` | 合法/非法判据 | 六条判据全部满足的读/写正常访问一致性目标端口并回 `OKAY`；分别违反 BURST/LEN/SIZE/LOCK/CACHE/对齐各一次，该笔回 `SLVERR` 且一致性目标端口无请求产生 | R3S1 §11.2.2（PDF p137–140）、MAS §4.2 |
| `AC-BUS-10` | 非法传输的拍数排空 | 非法读仍回 `LEN` 对应拍数（`RDATA=0`）后才 `RLAST`；非法写把全部 W 拍吃掉后才回 B，B 之后无残留 W 拍 | R3S1 §11.2.2（PDF p137–140）、MAS §4.2 |
| `AC-BUS-11` | WSTRB 规则 | LEN=3 写中某一拍 `WSTRB` 非全 1 ⇒ 该笔 `SLVERR`；全部拍全 1 ⇒ `OKAY` | R3S1 §11.2.2（PDF p137–140） |
| `AC-BUS-12` | 响应编码集合 | 遍历合法/非法/异常注入场景，`RRESP`/`BRESP` 只出现 `2'b00`（OKAY）与 `2'b10`（SLVERR） | R3S1 §11.2.4/§11.2.5（PDF p137–140） |
| `AC-BUS-13` | 引擎节拍 | `clk_div=N-1` 时 `slvif_clk_en` 每 N 拍高 1 拍；一致性引擎的请求在非 tick 拍不推进，AXI 侧 `ARREADY/AWREADY` 每拍可用 | MAS §4.3 |
| `AC-BUS-14` | 单拍请求与 merge | 任意请求 `AxLEN=0`；`llp_req_merge=1` 时 `AxSIZE=2'b100` 且 `WSTRB` 与客户端给值无关；`merge=0` 时 `AxSIZE` 等于客户端值（0..4） | R3S1 §11.3.3（PDF p142） |
| `AC-BUS-15` | 非对齐 lane 移位 | `addr[3:0]=0x3` 的写，pad 上 `WSTRB` 与数据左移 3 个字节 lane；同地址的读整拍返回，客户端取该 lane 得正确字节 | R3S1 §11.3.3（PDF p142） |
| `AC-BUS-16` | 关键字优先回填 | `l2_biu_fill_crit=2` 时 `ARADDR = 行首 + 32`、`ARBURST=WRAP4`、`ARLEN=3`；响应首拍写入行缓冲第三块（`rd_rsp_idx=2`），四拍齐后整行可用 | R3S1 §2.3.3（PDF p39）、MAS §6 |
| `AC-BUS-17` | 扩展端口默认值等价 | 把 `sys_clk_div`/`l2_biu_fill_crit`/`l2_biu_nc_lock` 钉 0、`pad_biu_csysreq` 钉 0 后，既有 AXI/DCP/LLP 用例逐拍不变且 `biu_pad_csysack` 恒 1 | R3S1 §11.1.6（PDF p129–130）、MAS §6 |
| `AC-BUS-18` | 关闭档输出恒 0 | `ACE_EN=0`：跑既有 AXI/DCP/LLP 三组用例，ACE 专有 pad 逐拍全部为 0（含 `rack`/`wack`/`ac*`/`cr*`/`cd*`）；`AR/R/AW/W/B` 的 trace 与该参数引入前的基线逐拍一致 | MAS §7 第 1 行、MAS §8 |
| `AC-BUS-19` | ACE 编码与 RACK/WACK | `verification/tb/unit/tb_openpif_ace.sv` 57 项全过：11 类 ARSNOOP 与 4 类 AWSNOOP 的 pad 编码与 IHI 0022E 表 C3-7/C3-8 一致；AC 请求后 CR/CD 顺序与末拍标记正确；每笔需 RACK/WACK 的事务上 `rack`/`wack` 恰好 1 拍（不重不漏） | MAS §7 第 1–2 行、MAS §8 |

### 未决（不进 REQ）

| 项 | 为什么不能成为需求 |
|---|---|
| DCP/LLP 尚未在 `openpif_core`/`openpif_cluster` 顶层例化（§9 第 1 条） | 顶层无实例 ⇒ 对外不可观测，无法写出可通过的端到端验收判据；接线请求见 `plan/wiring_req/bus.md`，落地后再补系统级 AC |
| 主口 ARID/AWID 采用「槽号」编码，与手册表 11.2/11.3 位模式不同（§9 第 2 条） | 手册明确 SoC 不应依赖具体 ID 值（§1）；位模式本身不可作为判据，只验收「按 ID 回收」与「ID 空间划分」能力（后者归 `REQ-BE-BIU-01`） |
| 主口槽位取 2 读 + 1 写，未达手册 `7n+42`/`12n+32` 全量（§7 末行） | 手册给的是全芯片能力上限，由「主口 + LLP」合计达成；单模块的全量槽数受 L2 缓冲规模约束，不是可判定的单条能力（上限判据归 `AC-BIU-03`） |
| 44/48 bit 地址变体（§7） | 仅由 `PAW` 参数贯通，48 位需同改 MMU/PA 参数（另一改动面）；本阶段无验收对象 |
| LLP 的客户端侧分流（LSU 的 device/NC 分流）未落地（§9 第 3 条） | 模块存在但无驱动方 ⇒ 端到端能力不可观测，只能验收单元级（§8 D 组），已由 `AC-BUS-14/15` 覆盖 |
| `pad_slvif_awuser` 宽度与语义（`mas_backend.md` §11.2 的 `UNV-BE-09`） | 手册未定义、当前 1 bit 占位，语义随集成确认；无判据可写 |
| 与 backend 的重叠关系 | 本文件与 `mas_backend.md` 共享 BUSIF 外设面：ID/outstanding（`REQ-BE-BIU-01`）、响应与异常（`REQ-BE-BIU-02`）、DVM 报文（`REQ-BE-BIU-03`）、时钟比与 flopped 输出（`REQ-BE-BIU-06`）**不在本文件重复建 REQ**。DCP 与 LLP 的**总纲**条目是 `REQ-BE-BIU-04`/`REQ-BE-BIU-05`（判据 `AC-BIU-07/08/09`，覆盖合法性、L2 分配与基址译码）；本文的 `REQ-BUS-DCP-*`/`REQ-BUS-LLP-*` 是这两个总纲在模块级（`xfer_ok()` 六判据、8 槽并发、响应集合、`slvif_clk_en`、单拍 LEN=0 与 merge、非对齐 lane）的**细化分解**，不引入新能力；其余 `REQ-BUS-*`（WRAP4 关键字优先回填、扩展端口默认值等价）backend 无对应条目 |

