---
title: OpenPif（原 OPENPIF）调试模块（DTM + DMI + DM）微架构
type: composite
purpose: mas
status: pending
version: 0.1.0
created: 2026-11-13
audience: both
direction: output
tags: [design, mas, dm, dtm, jtag, dmi, debug]
related_docs:
  - ../plan/m4_cluster_dm.md
  - ../spec/ip_list.md
  - ../spec/csr.md
  - ../spec/exceptions.md
  - architecture.md
  - assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）调试模块（DTM + DMI + DM）微架构

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看范围、文件清单、时钟域结构 | §0 / §1 |
| 查 DM 寄存器映射（DMI 地址逐条） | §2 |
| 查 TAP/IR/DR/DMI 帧与读写语义 | §3 |
| **接 core 的 hook（halt/resume/dcsr/dpc/PB 注入）** | §4（含 §4.5 端口总表） |
| 查拍数与边界约束 | §5 |
| 查 DMI 跨时钟域握手 | §6 |
| 查验证矩阵与 as-built 证据 | §7 |
| 查与 official `debug` 用例的对应 | §8 |
| 查偏离/UNKNOWN/待编号假设 | §9 |

> 本文是 M4-P3「最小 DM」的微架构与接口契约：`rtl/dtm/openpif_dtm.sv`、
> `rtl/dtm/openpif_dtm_dmi_cdc.sv`、`rtl/dm/openpif_dm_pkg.sv`、`rtl/dm/openpif_dm.sv`、
> `rtl/dm/openpif_dm_hart_if.sv` 的实现依据。**本波不改 `rtl/core/**`**：core 侧需要的
> 端口/hook 在 §4 逐条列清（含时序与 width），由 core owner 在集成波接线。
>
> 术语：`@spec-ref` 指向规格原文；【设计选择】= 本文冻结、手册/规范未写死的实现取值，
> 汇总在 §9（待编号假设）；【UNKNOWN】= 需要别处（core/DTM 桥/触发器）落地才能闭合。

## 0 范围与边界

| 项 | 本波（P3）实现 | 不在本波 |
|---|---|---|
| JTAG | TAP 16 态、5 bit IR、BYPASS/IDCODE/DTMCS/DMI、DMI 44 bit 帧 | JTAG2 两线接口、APB 版调试桥（`tdt_dmi_top`）、多 cluster 路由 |
| 跨时钟域 | DMI 请求/响应 4 相 toggle 握手（`tclk ⇄ clk`） | 真正的异步频率比签核（P5；本波已扫 1:4 / 1:1 / 1:7） |
| DM 寄存器 | `data0-11`、`dmcontrol`、`dmstatus`、`hartinfo`、`hawindow(sel)`、`abstractcs`、`command`、`abstractauto`、`nextdm`、`ITR`、`progbuf0-15`、`sbcs`、`haltsum0`、`customcs`、`customcmd`、`compid` | SBA（`sbcs=0`）、触发器（`tselect/tdata*`）、`dmcs2` 的 hart 分组 |
| 抽象命令 | access register（GPR/CSR，8/16/32/64 bit，postincrement）、postexec、abstractauto | FPR 抽象访问（V31：用例不带 `-DFPU`）、memory access（`aarsize` 之外的 `cmdtype=2/3`） |
| hart 控制 | halt（电平）/resume（脉冲）/step（透传）/hartreset/ndmreset、haltsum、hartsel | hart array 窗口（`hasel=1`）、reset-halt 语义（`setresethaltreq`） |
| PB/ITR | progbuf0-1 执行窗口 + ITR 单指令执行（厂商 A 私有 `0x1f`） | PB 深度 >2、PB 里执行内存访问（需要 core 的 PB 取指 + DM 的 progbuf 双向窗） |

**文件布局**（`rtl/dm/` 与 `rtl/dtm/` 两个新目录，都不碰他人文件）：

| 文件 | 说明 |
|---|---|
| `rtl/dm/openpif_dm_pkg.sv` | DMI 地址/位域/IR/DR/op 常量与帧打包函数（**唯一实现**，模块里禁止散落魔法数） |
| `rtl/dm/openpif_dm.sv` | DM 寄存器组 + 抽象命令 FSM + hart array + ITR/PB 发起 + DMI 响应 |
| `rtl/dm/openpif_dm_hart_if.sv` | 每 hart 一份的 hook 绑定（halt/resume/PB 窗口/ha vereset，dcsr.prv 镜像） |
| `rtl/dtm/openpif_dtm.sv` | TAP + IR/DR + DMI 帧收发（**全部 tclk 域**） |
| `rtl/dtm/openpif_dtm_dmi_cdc.sv` | DMI 4 相握手跨域桥 |
| `verification/tb/unit/tb_openpif_dm.sv` / `verification/tb/unit/run_dm_unit.sh` | 单元 TB（JTAG 引脚级驱动 + 1 个 hart 的行为模型） |

**为什么 DTM 不在 `rtl/dm/`**：`spec/design/architecture.md §2` 与计划 V22 已把
`openpif_dm`(`rtl/dm/`)、`openpif_dtm`(`rtl/dtm/`) 的块名与目录**冻结**（与 `ip_list.md`
IP-08/IP-13 的 IP 划分一致）。两个目录都是本波新建，若后续要求合并成单目录，
只需 `git mv`（模块名/端口不变）。

---

## 1 结构与时钟域

```text
 tclk 域                          │ clk 域
 ┌───────────────┐  req/rsp       │   ┌──────────────────────────────────────┐
 │ openpif_dtm     │◀──4 相握手───▶│   │ openpif_dm                             │
 │ TAP/IR/DR/DMI │  (openpif_dtm_  │   │  寄存器组 / 抽象命令 FSM / hart array │
 └───────────────┘   dmi_cdc)     │   │  ├─ openpif_dm_hart_if  (× HART_NUM)   │
   tms/tdi/tdo/trst_b            │   └──────────────┬───────────────────────┘
                                 │                  │ per-hart hook（§4）
                                 │                  ▼  core[0..HART_NUM-1]
```

- **复位**：`trst_b` 只复位 DTM（异步），MUST NOT 进 clk 域；DM 用 `rst_n`。
  `dmcontrol.ndmreset` 才复位 core（电平输出 `o_ndmreset`）。已由单元 TB T14 验证
  （trst_b 脉冲后 `progbuf0` / `dmcontrol.dmactive` 保持）。
- **时钟域之间只有 DMI 一条通路**（`openpif_dtm_dmi_cdc`）。

---

## 2 DM 寄存器映射（DMI 地址 10 bit）

**地址解码口径**【设计选择】：低 7 bit 解码；**未实现地址一律「读 0 / 写忽略 /
DMI `op=0`（成功）」**。理由：official BFM 把返回 `op=2` 当作错误累加
`error_num`（`JTAG_DRV.vh:1111-1133`），最终让 PASS 失效；真错误只走
`abstractcs.cmderr`。

| 地址 | 名称 | 属性 | 本实现取值 / 行为 |
|---|---|---|---|
| `0x04`–`0x0f` | `data0..data11` | RW | 复位 0；`datacount=2`（RV64 只用 data0/1，其余照存不算） |
| `0x10` | `dmcontrol` | RW | bit0 `dmactive`、bit1 `ndmreset`、bit[25:16] `hartsel`、bit26 `hasel`、bit28 `ackhavereset`(W1)、bit29 `hartreset`、bit30 `resumereq`(W1 脉冲)、bit31 `haltreq`(W1，halted 后自清)；其余保留位读 0 |
| `0x11` | `dmstatus` | RO | `version[3:0]=2`、`hasresethaltreq[5]=1`、`authenticated[7]=0`、`anyhalted[8]`、`allhalted[9]`、`anyresumeack[16]`、`allresumeack[17]`、`anynonexistent[20]`、`anyhavereset[22]`、`allhavereset[23]`；其余 0 |
| `0x12` | `hartinfo` | RO | `nscratch[23:20]=2`、`dataaccess[16]=0`、`datasize[15:12]=0`、`dataaddr[11:0]=0`（只走 progbuf，不走 abstract memory access） |
| `0x14` | `hawindowsel` | RO | 0 |
| `0x15` | `hawindow` | RO | 0（`hasel=1` 未实现，见 §5.2） |
| `0x16` | `abstractcs` | RO/W1C | `datacount[3:0]=2`、`progbufsize[28:24]=2`、`busy[12]`、`cmderr[10:8]`（写 1 清） |
| `0x17` | `command` | RW | `cmdtype[31:24]`、`aarsize[22:20]`、`aarpostincrement[19]`、`postexec[18]`、`transfer[17]`、`write[16]`、`regno[15:0]` |
| `0x18` | `abstractauto` | RW | `autoexecdata[11:0]`、`autoexecprogbuf[31:16]`（写 dataN/progbufN 命中时自动执行 current command） |
| `0x1d` | `nextdm` | RO | 0（单 DM） |
| `0x1f` | **`ITR`** | RW | 写入即执行该 32 bit 指令；执行期间 `abstractcs.busy=1`；异常 → `cmderr=3`（厂商 A 私有） |
| `0x20`–`0x2f` | `progbuf0..15` | RW | 复位 0；**可执行窗口 = 2 条**（`progbufsize=2`，对齐 `TDT_DM_PB_SIZE=2`），其余 14 条可读写但不执行 |
| `0x38` | `sbcs` | RO | 0（**无 SBA**） |
| `0x39`–`0x3f` | `sbaddress*/sbdata*` | RO | 0 |
| `0x40` | `haltsum0` | RO | bit h = hart h 处于 halted 且 `dmactive=1` |
| `0x70` | `customcs` | RW | 0（厂商 A 私有，本实现只存储） |
| `0x71` | `customcmd` | RW | bit0=1 → 对选中 hart 发**异步 halt 请求**（与 `haltreq` 等效；`JTAG_DRV.vh:1255-1290` 的 `hart0_async_halt_req`） |
| `0x7f` | `compid` | RO | 0（可用参数 `DM_COMPID` 覆盖） |
| 其它 | — | — | 读 0 / 写忽略 / `op=0` |

**hart array**【设计选择】：`hartsel[9:0]` 只在 `hasel=0` 时直接选 hart（4 hart 版用
`hartsel[1:0]`）；`hartsel >= HART_NUM` → `dmstatus.anynonexistent=1` 且写/命令不作用于任何
hart。`hasel=1`（窗口模式）**未实现**：不选 hart（读 0、写忽略、抽象命令 `cmderr=4`）。

**`dmactive=0`**【设计选择】：只把 `haltreq` 清零、把 `dmstatus.anyhalted/haltsum` 视作 0；
其余寄存器**保持**（规范允许「复位 DM」，但那样会让 `debug` 用例的两次 `dmactive` 写之间
丢状态；用例不依赖该语义，取更保守的一种）。

**抽象命令的 regno 分区**：`0x0000-0x0FFF` CSR（去掉高 4 位后 12 bit 进 core）、
`0x1000-0x101F` GPR（`x0..x31`，进 core 时已剥成 5 bit）、`0x1020-0x103F` FPR
（P3 **不支持** → `cmderr=2`，依据 V31 的关键日志证明用例不带 `-DFPU`）、其余 `cmderr=2`。

---

## 3 JTAG / DTM

### 3.1 TAP

标准 16 态（`Test-Logic-Reset … Update-IR`），`trst_b` 异步复位到 `Test-Logic-Reset`。
**TDO 在 `tclk` 下降沿更新**（IEEE 1149.1 允许；BFM 在 negedge 驱 TMS/TDI、在 posedge 采 TDO）。

### 3.2 IR / DR

| IR | 名称 | DR 长度 | 内容 |
|---|---|---|---|
| `0x00` | BYPASS | 32 | 全 0 直通 |
| `0x01` | IDCODE | 32 | `32'h1C92_06DB` |
| `0x02` | DMIACC | — | 厂商预留：本实现按 BYPASS 处理 |
| `0x10` | DTMCS | 32 | `version[3:0]=1`、`abits[9:4]=10`、`dmistat[11:10]`、`idle[14:12]=0` |
| `0x11` | DMI | 44 | `{op[1:0], data[31:0], addr[9:0]}`，**LSB 先出**（即先 addr 再 data 最后 op） |
| `0x1f` | BYPASS1 | 32 | 同 BYPASS |

`DTMCS.idle=0`：反压靠 `dmistat=2`（busy），不靠空闲拍；BFM 把读回的 `idle` 当后续扫描的
空闲拍数（`JTAG_DRV.vh:1091`），取 0 即「不需要额外空闲拍」。

### 3.3 DMI 帧语义

- `op[1:0]`：`00`=NOP（回上一条响应）、`01`=读、`10`=写。
- **DTM 永不回 `op=2`（失败）**；上一条未完成时回 `op=3`（进行中）且 `dmistat=2`，
  并把在此期间到来的新请求**丢弃**（规范 0.13.2 §6.1 的允许行为；BFM 的
  `rwMemorybyDMIwithCheck` 用 `op=3` 轮询，不会因此挂死）。
- **读的时间线**：第 1 次扫描回 `op=3`（请求在本 scan 的 Update-DR 才提交），第 2 次
  （NOP 或重启读）回 `op=0` + 数据 —— 与 BFM 的 2 次扫描/访问完全一致。
  【设计选择】`dmi_capture` 的 busy 判据是 `i_dmi_busy | i_dmi_rsp_vld`：CDC 的
  busy 撤销与响应拉起同拍，而 DTM 的 `last_rsp_*` 要到该拍**结束**才更新，只判 busy
  会让这 1 拍窗口回上一条的数据（单元 TB 曾因此整体错位一条）。

---

## 4 DM ↔ core hook 清单（core 侧要接的 33 组信号）

每 hart 一组，索引 = hart id（`HART_NUM` 参数，默认 4）。方向以 **DM 为视角**。

### 4.1 控制/状态

| 信号（DM 端口名） | 宽 | 方向 | 时序 / core 侧语义 |
|---|---|---|---|
| `o_hart_halt_req` | 1 | out | **电平**。置位后 core MUST 排空流水（`front_stall` 并入、等 `drain_ok && !f_valid && !id_valid && !ex_valid && !mem_busy && MSHR/WBUF 静默`），然后 `i_hart_halted=1`、写 `dpc`/`dcsr.prv`/`dcsr.cause=3`；DM 看到 halted 后 1 拍撤销 |
| `o_hart_resume_req` | 1 | out | **1 拍脉冲**。core 从 `dpc` 重定向 `pc_q` 并恢复取指；DM 等 `i_hart_halted` 撤销后置 `dmstatus.anyresumeack` |
| `o_hart_step` | 1 | out | P3 恒 0（`dcsr.step` 由 core 的 CSR 自己写，P5 再做单步闭环） |
| `o_hart_dbg_mode` | 1 | out | **1 = 本 hart 当前从 DM 取指**（PB/ITR 执行窗口，`openpif_dm_hart_if` 的 `pb_busy`）。core 在该窗口内 MUST NOT 访存、`pc` 用虚拟地址 `PB_BASE + 4*idx`、`ebreak` 不产生异常而回 halted |
| `o_hart_prv` | 2 | out | `dcsr.prv` 镜像（DM 把 core 自己报上来的 `i_hart_dcsr_prv` 透传回去，供抽象 CSR 访问判定特权） |
| `i_hart_halted` | 1 | in | core 已停住（`dpc`/`dcsr` 已就绪） |
| `i_hart_dbg_mode` | 1 | in | core 正在执行 DM 注入的指令（DM 用它屏蔽 halt/resume，避免执行到一半被冻结） |
| `i_hart_halt_cause` | 4 | in | `mhaltcause` 编码：1=ebreak、2=触发器、3=同步请求、4=单步、5=复位、8=异步（**必须 4 bit**，8 装不进 3 bit，见 §9） |
| `i_hart_dpc` | 64 | in | 进入调试时的 `pc`（仅供观测/TB 层次探针，DM 逻辑不使用） |

### 4.2 抽象寄存器访问（halted 时使用）

| 信号 | 宽 | 方向 | 时序 |
|---|---|---|---|
| `o_hart_reg_vld` | 1 | out | **单拍**（`cmd_state_q==DM_CMD_AR` 时 1 拍） |
| `o_hart_reg_wr` | 1 | out | 1=写、0=读 |
| `o_hart_reg_is_csr` | 1 | out | 1=CSR、0=GPR |
| `o_hart_reg_addr` | 16 | out | CSR：`{4'b0, regno[11:0]}`；GPR：`{11'b0, regno[4:0]}`（**0x1000 基址已剥掉**） |
| `o_hart_reg_wdata` | 64 | out | 已按 `aarsize` 做掩码（高位 0） |
| `o_hart_reg_size` | 2 | out | `aarsize[1:0]`（0=8b、1=16b、2=32b、3=64b），供 core 决定写多少字节 |
| `i_hart_reg_rsp_vld` | 1 | in | **必须在 vld 后 1 拍内有效**（halted 时流水空，规范要求单拍完成） |
| `i_hart_reg_err` | 1 | in | 1=非法/只读/低特权 CSR 或非法 GPR → DM 置 `cmderr=3` |
| `i_hart_reg_rdata` | 64 | in | 读数据（`aarsize` 之外的高位由 DM 填 0） |

### 4.3 PB / ITR 取指注入

| 信号 | 宽 | 方向 | 时序 |
|---|---|---|---|
| `o_hart_pb_vld` | 1 | out | 执行窗口有效（电平，直到 core 报 `pb_done`） |
| `o_hart_pb_insn` | 32 | out | **组合**读：`i_hart_pb_idx` 选 progbuf（0/1），ITR 窗口或 `idx=0xF` 选 ITR |
| `o_hart_pb_itr` | 1 | out | 1 = 本窗口是 **ITR 单条指令**：core 执行完这一条后 MUST 立刻 `i_hart_pb_done`（等效隐式 `ebreak`；ITR 没有 ebreak 结尾） |
| `i_hart_pb_idx` | 4 | in | core 想取第几条：0/1 = progbuf，`4'hF` = ITR（与计划的编码一致） |
| `i_hart_pb_done` | 1 | in | **1 拍脉冲**：PB 命中 `ebreak` 或 ITR 指令退休 + 重新进入 halted |
| `i_hart_pb_err` | 1 | in | 执行期异常（非法指令/访问违例）→ `cmderr=3` |

### 4.4 core 侧最小改动清单（**2026-11-13 as-built：7 条全部接线**）

> **验证边界（2026-11-13，vendor_tb `debug` 用例）**：official TB 用 **DMI 直驱 DM**
> （`verification/tb/vcs/tb_official.sv` 内例化 `openpif_dm`，hart 钩子接 core 的 `i_dbg_*`），
> 覆盖 halt/resume/抽象 CSR(dpc)/抽象 GPR 的调试语义；**不覆盖** DTM 的 JTAG 扫描链与
> DMI 时序、`dcsr.ebreakm`+progbuf `ebreak` 进调试的完整路径（见
> `plan/vendor_tb.md §18`）。真 JTAG→DTM→DM 链路为后续项。

| # | 位置 | 改动 |
|---|---|---|
| 1 | `openpif_csr.sv` | 新增 `dcsr(0x7B0)/dpc(0x7B1)/dscratch0(0x7B2)/dscratch1(0x7B3)`；`dcsr`：`xdebugver[31:28]=4`、`ebreakm[15]=1`、`step[2]`、`prv[1:0]`、`cause[8:6]` |
| 2 | `openpif_core.sv` | `dbg_halt_pend` 并入 `front_stall`，排空条件加 `!mem_busy` + MSHR/WBUF 静默；halt 提交点一次性采样 `pc_q→dpc`、`priv_q→dcsr.prv`、`cause=3`；`dbg_halt_pend` 期间门控 `csr_irq_take` |
| 3 | 同上 | resume：清 halted、从 `dpc` 重定向 `pc_q`（复用 `mret` 的重定向通路） |
| 4 | 同上 | `o_hart_dbg_mode=1` 时 IF 不访存：`f_insn=o_hart_pb_insn`、`pc_o=PB_BASE+4*idx`、驱动 `i_hart_pb_idx`；退休后按 `o_hart_pb_itr`/`ebreak` 发 `i_hart_pb_done` |
| 5 | 同上 | 抽象 GPR 写：直接驱动 WB 写口 `rd/rd_wdata`（halted 时流水空，无需冒险处理）；抽象 CSR 走既有 `csr_wr_en/wdata`，**旁路** `o_csr_access_illegal` |
| 6 | 同上 | 非调试态 `ebreak` 且 `dcsr.ebreakm=1` → 直接进调试（`cause=1`） |
| 7 | `openpif_cluster.sv`（后续波） | 例化 DTM+DM；`o_ndmreset`/`o_hartreset` 经 `openpif_reset_sync` 合成各 core 复位 |

**as-built 状态（2026-11-13，本波）**

| # | 落地位置 | 实现要点 | 验证 |
|---|---|---|---|
| 1 | `openpif_core_defs_pkg` + `openpif_csr` | `dcsr/dpc/dscratch0-1` 四个 CSR；`dcsr` 可写掩码 `0x0000_BFD3`、`xdebugver[31:28]` 恒 4、`nmip` 只读 0、复位 `0x4000_8003`（xdebugver=4/ebreakm=1/prv=M）；`dpc[0]` 恒 0；进入调试时一次性采样 `dpc/dcsr.prv/dcsr.cause` | `m3_debug`（REG/PASS+MATCH）、`tb_openpif_core_dbg` T5/T7 |
| 2 | `openpif_core.sv` 流水控制 | `dbg_halt_pend` 进 `front_stall`（冻结前端与 ID→EX），EX 继续排空；提交条件 `!ex_valid_q && drain_ok && !mem_busy && !flush_hold && !mem_exc_take`；提交拍清 ID/F、`pc_q←dpc`；`dbg_halt_pend/dbg_halted` 期间门控 `intr_take` | T3/T4 |
| 3 | 同上 | resume：`pc_q ← dcsr/dpc`（调试器可改写）+ 清 halted（1 拍后取指恢复） | T10/T11 |
| 4 | 同上 | PB/ITR 窗口：`i_dbg_pb_vld` 期间 `if_issue=0`（不访存）、注入指令直接写 F（`f_insn=i_dbg_pb_insn`、`f_pc=DBG_PB_PC_BASE`）；`o_dbg_pb_idx` 逐槽推进（0/1/F）；注入指令退休后 `pb_done`；ITR 或 `ebreak` 收尾 | T8/T9 |
| 5 | 同上 + `openpif_csr` | 抽象 GPR：直接写 GPR 写口（halt 态流水已空）；抽象 CSR：与 EX 级 CSR 指令**共用同一条写 case**（`csr_wr_en_sel` 复用），读走同一份 `f_csr_read()`；`illegal` 旁路为 `o_dbg_csr_err`（只报 cmderr，不产生异常） | T6/T7 |
| 6 | 同上 | `ebreak` 且 `dcsr.ebreakm=1 && i_dbg_dmactive` → 不 trap、同拍进入调试（`dpc`=该 ebreak 的 PC、`dcsr.cause=1`）；注入指令的 `ebreak` 不产生异常而作为 PB 窗口结束；注入指令的异常改为 `pb_err`（不提交 trap） | T12 |
| 7 | 未做 | `openpif_cluster.sv` 不在本仓当前层次；core 顶层已引出全部 hook（默认值 0 = 不接 DM 时行为不变） | — |

**端口形态**：core 的 `i_dbg_*`/`o_dbg_*` 全部带 SystemVerilog **默认值**（`= 1'b0` 等），
因此既有 harness/官方 TB 的命名例化不接这些端口时，VCS 4-state 下不会出现 z/X 传播；
`openpif_core` 顶部同时引出 PIC 的 APB 端口（`USE_RTL_PIC` 见 `mas_pic.md` §7）。
`i_dbg_reg_size` 由 DM 侧按 `aarsize` 给出，core 侧不再二次掩码（DM 已掩）。

### 4.5 模块端口总表（供集成接线）

> 逐信号语义见 §4.1–§4.3。`HART_NUM` 默认 4；下标 = hart id。

**`rtl/dm/openpif_dm.sv`（clk 域）**

| 端口 | 宽 | 方向 | 说明 |
|---|---|---|---|
| `clk` / `rst_n` | 1/1 | in | clk 域时钟/异步低有效复位 |
| `i_dmi_req_vld` | 1 | in | 1 拍脉冲（来自 CDC） |
| `i_dmi_req_op` / `i_dmi_req_addr` / `i_dmi_req_data` | 2/10/32 | in | DMI 帧字段 |
| `o_dmi_rsp_vld` / `o_dmi_rsp_op` / `o_dmi_rsp_data` | 1/2/32 | out | 固定 1 拍后返回，`op` 恒 0 |
| `o_ndmreset` | 1 | out | 电平（dmcontrol.ndmreset） |
| `o_hartreset` | HART_NUM | out | 每 hart 复位请求（电平） |
| `o_hart_halt_req` / `o_hart_resume_req` / `o_hart_step` / `o_hart_dbg_mode` | HART_NUM ×4 | out | §4.1 |
| `o_hart_prv` | HART_NUM×2 | out | dcsr.prv 镜像 |
| `o_hart_reg_vld/wr/is_csr` | HART_NUM ×3 | out | §4.2 |
| `o_hart_reg_addr` / `o_hart_reg_wdata` / `o_hart_reg_size` | HART_NUM×16 / ×64 / ×2 | out | §4.2（addr 已剥基址） |
| `o_hart_pb_vld` / `o_hart_pb_insn` / `o_hart_pb_itr` | HART_NUM×1 / ×32 / ×1 | out | §4.3 |
| `i_hart_halted` / `i_hart_dbg_mode` | HART_NUM ×2 | in | §4.1 |
| `i_hart_halt_cause` / `i_hart_dpc` | HART_NUM×4 / ×64 | in | §4.1（观测） |
| `i_hart_dcsr_prv` | HART_NUM×2 | in | core 报上来的 `dcsr.prv` |
| `i_hart_reg_rsp_vld/err/rdata` | HART_NUM×1 / ×1 / ×64 | in | §4.2 |
| `i_hart_pb_idx` / `i_hart_pb_done` / `i_hart_pb_err` | HART_NUM×4 / ×1 / ×1 | in | §4.3 |
| `o_hart_halt_cause` / `o_hart_dpc` | HART_NUM×4 / ×64 | out | 观测探针（TB/CLUSTER 顶层用，DM 内部不用） |

**`rtl/dm/openpif_dm_hart_if.sv`（每 hart 一份）**：`i_dmactive/i_halt_req/i_resume_pulse/i_step/i_prv/i_hartreset/i_ackhavereset/i_pb_start/i_pb_insn0/i_pb_insn1/i_itr_insn/i_itr_mode/i_halted/i_dbg_mode/i_pb_idx/i_pb_done` → `o_halt_req/o_resume_req/o_step/o_dbg_mode/o_prv/o_pb_vld/o_pb_insn/o_resumeack/o_havereset`（全部 1 bit，除 `i_pb_insn*/i_itr_insn`=32、`i_prv/o_prv`=2、`i_pb_idx`=4）。

**`rtl/dtm/openpif_dtm.sv`（tclk 域）**

| 端口 | 宽 | 方向 | 说明 |
|---|---|---|---|
| `tclk` / `trst_b` | 1/1 | in | 调试时钟 / 异步低有效复位（**只复位 DTM**） |
| `tms` / `tdi` / `tdo` | 1×3 | in/in/out | JTAG 引脚（TDO 在下降沿更新） |
| `o_dmi_req_vld` / `o_dmi_req_op` / `o_dmi_req_addr` / `o_dmi_req_data` | 1/2/10/32 | out | 到 CDC 的 tclk 侧 |
| `i_dmi_busy` | 1 | in | 事务进行中（CDC 的 `o_busy`） |
| `i_dmi_rsp_vld` / `i_dmi_rsp_op` / `i_dmi_rsp_data` | 1/2/32 | in | 响应到达（1 拍脉冲 + 同拍数据） |
| `IDCODE` 参数 | 32 | — | 默认 `0x1C92_06DB` |

**`rtl/dtm/openpif_dtm_dmi_cdc.sv`**：tclk 侧 `i_req_vld/op/addr/data` + `o_busy/o_rsp_vld/op/data`；clk 侧 `o_req_vld/op/addr/data` + `i_rsp_vld/op/data`，各域一个时钟与复位（`tclk/trst_b`、`clk/rst_n`）。

**`rtl/dm/openpif_dm_pkg.sv`**：无端口（常量与 `openpif_dmi_frame_pack/op/data/addr`、`openpif_aarsize_mask(32)` 三个纯函数）。

---

## 5 时序与拍数

### 5.1 拍数（clk 周期；"core 响应 1 拍" 是 §4.2 的契约）

| 操作 | 拍数 | 说明 |
|---|---|---|
| DMI 请求 → DM 响应（`o_dmi_rsp_vld`） | **1** | 响应寄存器；DM 从不回 `op=2/3` |
| DMI 往返（含 CDC） | ≈ 4 clk + 4 tclk | 4 相握手：2 级同步 ×2 + 数据寄存 ×2 |
| 抽象 CSR/GPR 读（halted） | **4** | launch 1 → AR vld 1 → rsp 1 → 收尾 1 |
| 抽象写 + postexec 起 PB | 4 + PB 执行 | PB 执行 = core 侧退休时间（2 条 + ebreak ≈ 3–4 拍） |
| ITR（一条指令） | **5–6** | write(1) + PB 状态(1) + pb_start(1) + core 执行(1) + done(1) + busy 撤(1) |
| haltreq → anyhalted（DMI 可见） | 3 + core 排空 | DM 侧 3 拍；排空由 core 决定 |
| resumereq → anyresumeack | 3 + core 启动 | 脉冲 1 + core 撤 halted 1 + ack 1 |
| 抽象命令超时 | 1024 | 超 `abstractcs.busy` 后置 `cmderr=7`，保证调试器不挂死 |

### 5.2 边界与约束

1. **hartsel MUST 在一条抽象命令/PB 窗口期间保持不变**（DM 不做 hart 切换保护；切换会让
   同一命令的前后半段落在一个 hart 上——规范也要求调试器自保证）。
2. `hasel=1`（hart array 窗口）**未实现**：不选 hart，抽象命令 `cmderr=4`。
3. **FPR 抽象访问**（`regno 0x1020-0x103F`）→ `cmderr=2`（P3 无 FPR 通路）。
4. `data2..data11` 与 `progbuf2..15` 可读写但不参与执行（`progbufsize=2` 是**可执行窗口**，
   与 BFM 的 `TDT_DM_PB_SIZE=2` 一致）。
5. `cmderr` **粘滞**：只有写 1 才清（0.13.2 §3.6）；写 `command` 时 `busy=1` → `cmderr=1` 且丢弃。

---

## 6 DMI 4 相握手（`openpif_dtm_dmi_cdc`）

| 方向 | 机制 | 关键约束 |
|---|---|---|
| `tclk → clk` | `req_toggle` 翻转 + 载荷保持到 ack | clk 侧 2 级同步后**寄存** `op/addr/data`，产生 1 拍 `o_req_vld` |
| `clk → tclk` | `ack_toggle` 翻转 + `rsp_op/rsp_data` 保持到下一笔请求 | 响应载荷是**准静态**多 bit 跨域（翻转前不变） |
| 复位 | 两侧各用自己的复位；两个 toggle 复位值 0，相位一致 | 复位后不会误判成「有新事务」 |

一次 DMI 事务的跨域延迟 ≈ 2 个目标域时钟 + 2 个源域时钟；**tclk:clk = 1:7 下仍在 BFM 的
30 轮 + 每次扫描 60 个 tclk 的预算内**（单元 TB T15 实测）。

---

## 7 验证

### 7.1 门禁命令

```bash
bash utils/rtl_lint.sh --path rtl            # 0/0（含本波 5 个新文件）
bash verification/tb/unit/run_dm_unit.sh                  # RESULT tb_openpif_dm PASS checks=86
```

### 7.2 用例矩阵（`verification/tb/unit/tb_openpif_dm.sv`）

| # | 覆盖 | 判据（可失败的期望值） |
|---|---|---|
| T1 | DTMCS | `version=1`、`abits=10`、`dmistat=0`、`idle=0` |
| T2 | IDCODE | `0x1C92_06DB` |
| T3 | BYPASS/BYPASS1 | TDO 全 0（32 bit 扫描不挂死） |
| T4 | DM 复位值逐字段 | `dmstatus.version=2`、`anyhalted=0`、`dmcontrol` 保留位全 0、`hartinfo.nscratch=2`/`data*`=0、`hawindowsel=0`、`abstractcs{progbufsize=2,datacount=2,busy=0,cmderr=0}`、`command=0`、`abstractauto=0`、`sbcs=0`、`compid=0` |
| T5 | 未实现地址 `0x3f` | 读 0 且 `op=0`（不是 2） |
| T6 | haltreq | 前 `anyhalted=0` → 后 `anyhalted=1`、`haltsum0[0]=1`、`dmcontrol.haltreq` 自清；`allhalted=0`（只有 hart0 有 core） |
| T7 | 抽象 GPR/CSR | `x8=0xDEADBEEF_1234_5678` 写→读回、`mepc` 写→读回 |
| T8 | 错误路径 | FPR → `cmderr=2`；不存在的 CSR → `cmderr=3`；W1C 清零生效 |
| T9 | ITR | `addi x5,x0,7` → `x5=7`、`busy` 期间为 1、`cmderr=0` |
| T10 | progbuf + postexec | `addi x6,x0,0x11` + `ebreak` → `x6=0x11`、`cmderr=0` |
| T11 | resume | `anyresumeack=1` 且 `anyhalted=0` |
| T12 | hartsel=1（无 core） | 不产生 `anyhalted`、`haltsum0[1]=0`、**halt 请求不外泄到 hart0** |
| T13 | hasel=1 | halt 不生效、抽象命令 `cmderr=4` |
| T14 | `trst_b` 只复位 DTM | 复位后 `progbuf0`/`dmactive` 保持 |
| T15 | tclk:clk = 1:4 / 1:1 / 1:7 | `dmstatus.version=2`、抽象读 `cmderr=0`、`x8` 数值一致 |
| T16 | 负向自检 | 同一比较器喂错误期望必须失配；正确值必须通过；未实现地址读 ≠ 12 |

**负向自检证据**（证明断言不是恒真）：把 `openpif_dm_pkg::DTM_DTMCS_VERSION` 从 1 改成 2
复跑 → `RESULT tb_openpif_dm FAIL errors=2`（T1/T14 各 1 条），已还原。

### 7.3 as-built 证据

| 项 | 结果 |
|---|---|
| `utils/rtl_lint.sh --path rtl` | `warnings=0 errors=0`（38 文件 / top=`openpif_core`） |
| `verification/tb/unit/run_dm_unit.sh` | `RESULT tb_openpif_dm PASS checks=86` |
| `utils/rtl_sim_vcs.sh --case m1_boot`（全量、无 exclude） | `RESULT m1_boot PASS 1687` + `signature: MATCH`；`compile.log` 里 5 个新文件 `Parsing design file` 全过、0 Warning |
| 前向引用（VCS/DC VER-956 口径） | `rtl/dm/**` + `rtl/dtm/**` = 0 处（用修正版扫描器，见 §9.6） |

---

## 8 与 `vendor_tb` 的 `debug` 用例的对应

| BFM 动作（`OpenPif_DEBUG_PATTERN.v` / `JTAG_DRV.vh`） | 本实现 |
|---|---|
| `jtag_rst(10)` → `initDTM` 读 DTMCS 校验 version/abits | §3.2；abits=10、version=1 |
| `rwDTMReg(BYPASS/IDCODE)` | §3.2（IDCODE 32 bit、BYPASS 32 bit） |
| `rwMemorybyDMIwithCheck` 的 2 次扫描/访问 | §3.3（首次 `op=3`，NOP 轮询得结果） |
| 逐寄存器复位值断言（V28） | §2 表 + TB T4 全字段覆盖 |
| `haltreq` → `haltsum0[0]` → `dmstatus.anyhalted` | §4.1 + TB T6 |
| abstract 读写 GPR(`0x1008`)/CSR(`0x341`) | §4.2 + TB T7 |
| `postexec` 跑 progbuf（2 项） | §4.3 + TB T10 |
| `execute_itr`（ITR 单指令 + 轮询 `busy`） | §2 `0x1f` + TB T9 |
| `resumereq` → `anyresumeack` | §4.1 + TB T11 |
| `hart0_async_halt_req`（`customcmd` bit0） | §2 `0x71`（本波实现，用例主流程不经过它） |

**用例里 PB 访问 `0x1f005000`** 依赖 PMA NC 窗口与 TB 侧 scratch（计划 §0 第 4 条 / §5.1），
属于 core/PMA 与 TB 的改动，不在本波。

---

## 9 偏离、UNKNOWN 与假设（待主会话编号）

### 9.1 与 `plan/m4_cluster_dm.md` 的偏离

1. **`dmstatus` bit22/23**：计划表写 `impebreak[22]=1`；但 `version[3:0]=2`（0.13.2）里
   bit22/23 是 `anyhavereset/allhavereset`，`impebreak` 是 1.0 的字段。本实现按 0.13.2：
   bit22/23 = havereset，`hasresethaltreq[5]=1`。BFM 不读这两处。
2. **`halt cause` 宽度**：计划 §4.4 写 3 bit，但编码里 `8=异步请求` 装不进 3 bit；
   本实现用 **4 bit**。
3. **新增 `o_hart_pb_itr`**：计划只定义 `dm_pb_idx=0xF` 表示 ITR，但 core 无法区分
   「这个窗口是 ITR 还是 PB」，而 ITR 需要「执行完这一条就结束」（没有 ebreak）。
   因此增加一根输出。`idx=0xF` 的编码保留且同样生效。
4. **`abstractauto` 实际实现**：计划写「不实现，只断言复位 0」；本实现把
   `autoexecdata/autoexecprogbuf` 的写触发做了（写 dataN/progbufN 命中即执行 current
   command），因为不做就是「能写但静默无效」的陷阱。
5. **DTM 目录**：见 §0（`rtl/dtm/` 是 `architecture.md §2` 的冻结布局）。
6. **前向引用扫描器**：`utils/rtl_fwdref_scan.py` 恒返回 0 处（`DECL_RE` 的 `[^;]*;`
   把标识符一起吃掉，合成用例 `module m; assign a=b; logic a; logic b; endmodule` 也报 0）。
   本波用修正版（`temp/fwdref_probe/fwdref_scan_fixed.py`）自查：`rtl/dm/**`+`rtl/dtm/**`
   = 0 处；全仓真实结果 18 处，分别在 `rtl/fpu/openpif_fpu.sv`、`rtl/fpu/openpif_fpu_defs_pkg.sv`、
   `rtl/mmu/openpif_mmu.sv`、`rtl/vector/openpif_vu.sv`、`rtl/vector/openpif_vu_defs_pkg.sv`
   （不属本波文件，未改）。建议由主会话决定是否把修正版落到 `utils/`。

### 9.2 UNKNOWN（需别处落地）

| # | 项 | 依赖 | 确认方法 |
|---|---|---|---|
| U-1 | halt 的**排空条件**（`drain_ok` + MSHR/WBUF 静默）能否覆盖所有在飞事务（含 AMO/CMO/L2 bank 锁） | core owner（计划 §4.6） | `m4_dbg_halt_busy` 定向用例（halt 打在连续 store 上）+ VCS 回归 |
| U-2 | `dcsr/dpc/dscratch0-1` 与 `ebreak→debug` 的最终位域 | core owner（计划 §4.5） | 抽象读 `0x7B0-0x7B3` 用例 |
| U-3 | 单步（`dcsr.step`）语义 | P5 | 单步用例（本波 `o_hart_step` 恒 0） |
| U-4 | `hasel=1` 的 hart array 窗口、`haltsum1-3`（>32 hart） | 多 cluster / 大 hart 数配置 | 参数化 elaborate + 定向用例 |
| U-5 | SBA（`sbcs`/`sbaddress*`/`sbdata*`） | 需要 core 侧系统总线主口 | SBA 读写用例（本波 `sbcs=0`） |
| U-6 | 触发器模块（`tselect/tdata*`、`mcontrol/itrigger`） | P5 | trigger 用例（本波不做，写忽略/读 0） |
| U-7 | `tdt_dmi_top`（JTAG→APB 调试桥 / 多 cluster 路由 / SYSAPB） | 集成手册第八章 | DMI-over-APB 用例 |
| U-8 | FPR 抽象访问（`regno 0x1020+`） | 与 `rtl/fpu` 的 D/S 通路对接 | D 扩展下的 `fld/fsd` 抽象读写用例（本波 `cmderr=2`） |
| U-9 | `tclk` 与 `clk` 的真实频率比边界（1:1…1:8） | P5 STA/CDC 签核 | 单元 TB 频率比扫描（已扫 1:4/1:1/1:7）+ CDC 约束 |

### 9.3 待编号假设（提议 A-140 起，**由主会话分配**）

| 提议 | 假设 | 依据 | 验证 |
|---|---|---|---|
| A-14x-1 | `dmstatus` 按 0.13.2：bit22/23 = havereset，不实现 1.0 的 `impebreak` | `dmstatus.version=2`；BFM 只校验 version | TB T4 |
| A-14x-2 | 未实现 DMI 地址「读 0 / 写忽略 / `op=0`」 | BFM 把 `op=2` 当错误（V27） | TB T5 |
| A-14x-3 | `dmactive=0` 只清 `haltreq` 与 halted 视图，寄存器保持 | 规范允许两种，取更保守 | TB T14 |
| A-14x-4 | `halt cause` 用 4 bit（编码含 8） | 手册 MHALTCAUSE 编码 | TB 端口宽度 |
| A-14x-5 | 抽象命令/PB 超时 1024 clk → `cmderr=7` | 防调试器永久挂死 | TB（超时分支由参数化配置） |
| A-14x-6 | `progbufsize=2` 但实现 16 条存储（后 14 条不可执行） | `TDT_DM_PB_SIZE=2` | TB T10 |
| A-14x-7 | TDO 在 `tclk` 下降沿更新 | IEEE 1149.1 允许；BFM 采样点在 posedge | TB T1–T3 |
| A-14x-8 | `hartsel` 在命令执行期间必须保持不变（DM 不做切换保护） | 规范要求调试器自保证 | 文档约束 |
| A-14x-9 | ITR 用独立 hook `o_hart_pb_itr` 表达「单条即结束」 | 计划只给 `pb_idx=0xF`，core 无法区分窗口类型 | TB T9 |

---

## 10 硬件触发器（**status: not-implemented**；`rtl/core/openpif_trigger.sv` 不存在）

> as-built：触发器组只做**寄存器面**（`tselect/tdata1-3/tinfo/tcontrol`，`N_TRIG=4`），无
> `mcontrol/itrigger` 匹配引擎、无触发链；`tdata1-3` 仅全宽存储。`@spec-ref rtl/csr/pkg/openpif_csr_pkg.sv:414-420`、
> `@spec-ref rtl/csr/openpif_csr.sv:1026-1031`。本节以下内容保留为需求/规格追溯，不代表已实现。

> 规格（位域/匹配语义/未决项）见 `../spec/debug.md` §3；core 侧接线清单见
> `../plan/wiring_req/trigger.md`。本节只记**实现结构**与验证证据。

### 10.1 结构

```text
        CSR 从口（0x7A0..0x7A5 / 0x7A8 / 0x5A8）
              │  组合读、1 拍写
              ▼
      ┌──────────────────────────────────────────────┐
      │ tselect_q / tdata1..3_q[N] / tcontrol_q      │  N = N_TRIG（默认 4）
      │ mcontext_q / scontext_q                      │
      └───────┬──────────────────────────┬───────────┘
              │ 每单元参数                │ 上下文
              ▼                          ▼
    ┌─────────────────────┐      ┌──────────────┐
    │ 匹配器 ×N           │◀─────│ scontext/asid│
    │ mcontrol/icount/    │      │ mcontext     │
    │ itrigger/etrigger   │      └──────────────┘
    └──────┬──────────────┘
           │ raw_hit[N]
           ▼
    ┌─────────────────────┐   fire[N]   ┌────────────────────┐
    │ 触发链组合（chain） │────────────▶│ 最小命中号 / 动作  │
    └─────────────────────┘             │ o_hit（安全门控后）│
                                        └────────────────────┘
```

- **单元类型分配**【设计选择】：最后一个单元是「可配置」类（type 3/4/5，`tinfo=0x111000`，
  复位 type=5），其余是 mcontrol 类（`tinfo=0x100`）。因此 Min 配置（N=1）仍是 1 个
  硬断点，Max 配置（N=8）能同时给出 7 个 mcontrol + 1 个 trace/icount 触发器。
- **`maskmax` 恒 6**：NAPOT 最大 64 B；读回强制该值（与 0.13.2 的「只读 preset」一致）。
- **`hit` 粘滞位**：`fire[i]` 置 1，写 `tdata1` 清 0；只在 mcontrol 单元的读回里出现。
- **icount** 是 14 bit 递减计数器，命中在「减到 0 的那次退休」；`count=0` 不再重复命中。
- **动作**：`action=1`（直接进调试）在 `DEMODE=0` 时**写时降级**为 0；`action=2/3/4`
  只上报 `o_hit_trace`（Trace 端口未实现）。
- **安全调试**：`i_sec_dbg_en=0` 只屏蔽「进调试」动作，breakpoint 异常保留。
- **调试态屏蔽**：`i_dbg_mode=1` 期间不命中（避免 PB/ITR 注入指令自我触发）。

### 10.2 验证

| 项 | 结果 |
|---|---|
| `bash verification/tb/unit/run_trigger_unit.sh` | `RESULT tb_openpif_trigger PASS checks=80` |
| 负向自检 `run_trigger_unit.sh --negative` | `RESULT … FAIL errors=1`（tinfo 期望改成 0x200）→ 脚本判「negative self-check OK」 |
| 覆盖 | 复位值、4 类 trigger、6 种匹配、触发链、icount/itrigger/etrigger、tdata3 上下文、DEMODE/MTE/安全调试门控、hit 粘滞、非法 type/越界索引 |
| directed | `verification/testcases/directed/m5_trig`（golden 由 ISS 生成，**待 core 接线后才绿**） |

---

## 11 SBA 与 APB 调试总线（2026-11-13 追加）

### 11.1 SBA（`openpif_dm` 的 `SBA_EN` 分支）

- 寄存器：`sbcs/sbaddress0..3/sbdata0..3`（`sbaddress3` 在 0x37，0.13.2 的顺序）。
- 只支持 **32 bit narrow**、1 outstanding、increment-only、无乱序/interleaving/非对齐
  （UM 13.1）；`sbasize=32`、`sbaccess=2`、`sbaccess32=1`。
- 启动条件：写 `sbdata0`（写访问）、写 `sbaddress0` 且 `sbreadonaddr=1`（读）、
  读 `sbdata0` 且 `sbreadondata=1`（下一次读）。
- 错误：`sberror=1` 超时（`DM_SBA_TIMEOUT`）/ `2` SLVERR / `3` 非对齐 / `4` 宽度；
  `sbbusyerror` 在忙时重复发起时置位（访问丢弃）。
- **`SBA_EN` 默认 0**：与官方 BFM 的 NO-SBA 分支兼容（`sbcs` 读 0），
  需 SBA 时由 cluster 顶层传 1，并把 `o_sba_req_*` 接到系统总线 master
  （见 `../plan/wiring_req/dbg_apb.md` §3.1）。

### 11.2 APB 调试总线（`rtl/dm/openpif_dbg_apb.sv`）

- 两个 APB 从口（`tdt_dmi_*` 与 SYSAPB）→ 一个 DMI 请求通道；
  `dmi_addr = paddr[11:2]`；未对齐 → `pslverr`；SYSAPB 关闭 → 口 1 恒 `pslverr`。
- 1 outstanding：忙时来自另一口的请求立即 `pready+pslverr`。
- `nextdm = {NEXTDM_BASE[31:2], 2'b00}`，与 `openpif_dm.NEXTDM_BASE` 同值。
- 验证：`bash verification/tb/unit/run_dbg_apb_unit.sh` → `RESULT tb_openpif_dbg_apb PASS checks=18`。

### 11.3 `dcsr.step` / reset-halt 的 DM 侧

- `i_hart_dcsr_step → o_hart_step`（透传）；单步语义在 core（`../spec/debug.md` §5.2）。
- `dmcontrol.setresethaltreq(6)/clrresethaltreq(7)` → `o_hart_resethaltreq[N]`（电平），
  core 在复位释放时据此进调试（`dcsr.cause=5`）。
- 安全调试：`i_sec_dbg_en=0` 时 `haltreq` 与 `customcmd type=0` 都不下发。
- 验证：`bash verification/tb/unit/run_dm_unit.sh ext` → `RESULT tb_openpif_dm_ext PASS checks=52`。

---

## 12 需求表（REQ）

> 只列**本 MAS 冻结、可独立验证**的能力断言（判据见 §13）。语义已由
> `mas_backend.md` 的 `REQ-BE-CSR-04`（调试扩展寄存器）/`REQ-BE-CL-01` 覆盖的部分不重复建条目，
> 见 §13.1 的共享说明。UNKNOWN/未决项（§9.2 的 U-1…U-9）不进本表。

| 需求 | 内容 | block | 验收点 |
|---|---|---|---|
| `REQ-DM-DM-01` | DMI 地址按低 7 bit 解码；未实现地址一律「读 0、写忽略、回 `op=0` 成功」，不回 `op=2` | DM | `AC-DM-01` |
| `REQ-DM-DM-02` | 寄存器复位值逐字段：`dmstatus.version=2`、`hartinfo{scratch=2,dataaccess=0}`、`abstractcs{progbufsize=2,datacount=2}`、`command/abstractauto/sbcs/compid=0`、保留位读 0 | DM | `AC-DM-02` |
| `REQ-DM-DM-03` | hart 选择：`hasel=0` 时 `hartsel[1:0]` 直选，`hartsel>=HART_NUM` → `anynonexistent=1` 且请求/命令不下发；`hasel=1` 不选 hart 且抽象命令 `cmderr=4` | DM | `AC-DM-03`、`AC-DM-04` |
| `REQ-DM-DM-04` | `haltreq` 为电平请求：core 报 `i_hart_halted=1` 后 1 拍撤销；`dmstatus.anyhalted/allhalted` 与 `haltsum0[h]` 同源一致，`haltreq` 位自清 | DM | `AC-DM-05`、`AC-DM-06` |
| `REQ-DM-DM-05` | `resumereq` 输出 1 拍脉冲；core 撤 `i_hart_halted` 后置 `anyresumeack/allresumeack` | DM | `AC-DM-07` |
| `REQ-DM-DM-06` | 抽象寄存器访问（halted）4 拍完成：`regno 0x0000-0x0FFF` → CSR 12 bit、`0x1000-0x101F` → GPR 5 bit（已剥基址），写数据按 `aarsize` 掩码 | DM | `AC-DM-08` |
| `REQ-DM-DM-07` | `regno 0x1020-0x103F`（FPR）与越界 `regno` → `cmderr=2`，且不向 core 发起访问 | DM | `AC-DM-09` |
| `REQ-DM-DM-08` | `cmderr` 编码 0/1/2/3/4/7 且**粘滞**（只有写 1 清）；`abstractcs.busy=1` 时写 `command` → `cmderr=1` 且命令丢弃 | DM | `AC-DM-10` |
| `REQ-DM-DM-09` | `progbuf` 可执行窗口 = 2 条（`progbufsize=2`，存储 16 条）；`abstractauto` 命中写 `dataN/progbufN` 即自动执行 current command | DM | `AC-DM-11` |
| `REQ-DM-DM-10` | ITR（`0x1f`）写即执行单条 32 bit 指令：执行期 `abstractcs.busy=1`，`o_hart_pb_itr=1` 表达「单条即结束」，执行异常 → `cmderr=3` | DM | `AC-DM-12` |
| `REQ-DM-DM-11` | 抽象命令/PB 窗口超 1024 clk 未完成 → `cmderr=7` 并释放 `busy`（防调试器永挂） | DM | `AC-DM-13` |
| `REQ-DM-DM-12` | `dmactive=0` 只清 `haltreq` 与 halted 视图（`anyhalted`/`haltsum0` 读 0），其余寄存器保持 | DM | `AC-DM-14` |
| `REQ-DM-DM-13` | 安全调试：`i_sec_dbg_en=0` 时 `haltreq` 与 `customcmd type=0` 都不下发（`o_hart_halt_req` 保持 0） | DM | `AC-DM-15` |
| `REQ-DM-DM-14` | 厂商 A 私有扩展：`customcs(0x70)` 只存储；`customcmd(0x71).bit0=1` 对选中 hart 发异步 halt 请求 | DM | `AC-DM-16`、`AC-CSR-12` |
| `REQ-DM-DM-15` | SBA（`SBA_EN=1`）32 bit narrow、1 outstanding、increment-only；`sberror` 1 超时/2 SLVERR/3 非对齐/4 宽度；忙时重复发起置 `sbbusyerror` | DM | `AC-DM-17` |
| `REQ-DM-DM-16` | `o_hart_step` 透传 `i_hart_dcsr_step`；`setresethaltreq/clrresethaltreq` 改每 hart `o_hart_resethaltreq[h]` 电平 | DM | `AC-DM-18` |
| `REQ-DM-DTM-01` | TAP 16 态状态机；`trst_b` 异步回 Test-Logic-Reset，且**只**复位 DTM（DM 寄存器保持） | DTM | `AC-DM-19`、`AC-DM-20` |
| `REQ-DM-DTM-02` | IR/DR：`0x00` BYPASS 32、`0x01` IDCODE 32（`0x1C92_06DB`）、`0x10` DTMCS 32、`0x11` DMI 44、`0x1f` BYPASS1 32 | DTM | `AC-DM-21` |
| `REQ-DM-DTM-03` | DMI 帧 `{op[1:0],data[31:0],addr[9:0]}` LSB 先出；`op` 00 NOP/01 读/10 写；永不回 `op=2`，未完成时回 `op=3` 且 `dmistat=2` | DTM | `AC-DM-22`、`AC-DM-23` |
| `REQ-DM-DTM-04` | 读事务 2 次扫描完成：首次扫描回 `op=3`，第二次（NOP 或重启读）回 `op=0` + 数据 | DTM | `AC-DM-24` |
| `REQ-DM-DTM-05` | tclk⇄clk 4 相 toggle 握手：载荷保持到 ack，两侧各用自己复位，复位后不产生伪事务 | DTM | `AC-DM-25` |
| `REQ-DM-DBGAPB-01` | 双 APB 从口（DTM/SYSAPB）复用到单 DMI 通道：`dmi_addr=paddr[11:2]`；未对齐或 SYSAPB 关闭 → `pslverr` | DBGAPB | `AC-DM-26` |
| `REQ-DM-DBGAPB-02` | 1 outstanding：忙时另一口请求立即 `pready+pslverr`；`nextdm` 与 `openpif_dm.NEXTDM_BASE` 同值 | DBGAPB | `AC-DM-27` |
| `REQ-DM-TRIG-01` | 触发器阵列 4 类（mcontrol/icount/itrigger/etrigger）、`maskmax=6`、最后一个单元可配置（`tinfo=0x111000`，复位 type=5） | TRIG | `AC-DM-28` |
| `REQ-DM-TRIG-02` | mcontrol 6 种匹配与 NAPOT 最大 64 B；`chain` 串联后取最小命中号的动作 | TRIG | `AC-DM-29` |
| `REQ-DM-TRIG-03` | `icount` 14 bit 递减：命中在减到 0 的那次退休，`count=0` 不重复命中；itrigger/etrigger 按地址区间命中 | TRIG | `AC-DM-30` |
| `REQ-DM-TRIG-04` | `hit` 粘滞、写 `tdata1` 清；`action=1` 在 `DEMODE=0` 写时降级为 0；`i_sec_dbg_en=0` 只屏蔽进调试；`i_dbg_mode=1` 期间不命中 | TRIG | `AC-DM-31` |

## 13 验收条件（AC）

| AC-ID | 项 | 判据 | 来源 |
|---|---|---|---|
| `AC-DM-01` | 未实现 DMI 地址 | 读 `0x3f` 返回 0 且 `op=0`（不是 2）；写同地址无副作用、不置 `cmderr` | MAS §2、§3.3 |
| `AC-DM-02` | 复位值逐字段 | `dmstatus.version=2`、`anyhalted=0`、`hartinfo{scratch=2,dataaccess=0,datasize=0}`、`abstractcs{progbufsize=2,datacount=2,busy=0,cmderr=0}`、`command/abstractauto/sbcs/compid=0` | MAS §2 |
| `AC-DM-03` | hart 越界 | `hartsel>=HART_NUM` → `dmstatus.anynonexistent=1`、`haltsum0` 对应位 0，且 `o_hart_halt_req` 不外泄到有效 hart | MAS §2 |
| `AC-DM-04` | `hasel=1` | 不选 hart：寄存器读 0、写忽略；抽象命令 `cmderr=4` | MAS §2、§5.2 |
| `AC-DM-05` | halt 握手 | `haltreq=1` 且 `i_hart_halted=1` → `anyhalted=1`、`haltsum0[h]=1`、`haltreq` 自清；`i_hart_halted` 后恰 1 拍撤 `o_hart_halt_req` | MAS §4.1、§5.1 |
| `AC-DM-06` | `allhalted` | 仅当全部 hart halted 时为 1；只有 hart0 有 core 时 `allhalted=0` 而 `anyhalted=1` | MAS §2、§7.2 |
| `AC-DM-07` | resume | `resumereq` 在 `o_hart_resume_req` 上为 1 拍脉冲；halted 撤销后 `anyresumeack=1` 且 `anyhalted=0` | MAS §4.1、§5.1 |
| `AC-DM-08` | 抽象访问拍数与掩码 | 自 launch 起 4 拍完成；`x8` 写 `0xDEADBEEF_1234_5678` 读回一致；`aarsize=2` 写时高 32 bit 为 0；`mepc` 写后读回一致 | MAS §4.2、§5.1 |
| `AC-DM-09` | `regno` 分区 | `0x1008` → GPR x8；`0x1020` → `cmderr=2` 且 core 无 `o_hart_reg_vld`；越界 `regno` → `cmderr=2` | MAS §2 |
| `AC-DM-10` | `cmderr` 粘滞 | 置 `cmderr=3` 后保持到写 1；`busy=1` 时写 `command` → `cmderr=1` 且 `command` 不生效 | MAS §5.2；0.13.2 §3.6 |
| `AC-DM-11` | progbuf 与 autoexec | `progbufsize` 读回 2；`progbuf0/1` + `ebreak` 经 postexec 执行后 `x6=0x11`、`cmderr=0`；写 `progbufN` 且 `autoexecprogbuf[N]=1` 时该拍自动执行 | MAS §2、§4.3 |
| `AC-DM-12` | ITR | 写 `ITR=addi x5,x0,7` → `x5=7`；执行期 `busy=1`；`cmderr=0`；窗口内 `o_hart_pb_itr=1` 且收尾为单条 `pb_done` | MAS §2、§4.3、§5.1 |
| `AC-DM-13` | 抽象命令超时 | `busy` 持续 1024 clk 未完成 → `cmderr=7` 且 `busy` 撤销（参数化可缩短） | MAS §5.1 |
| `AC-DM-14` | `dmactive=0` | 写 0 后 `anyhalted`/`haltsum0` 读 0、`haltreq` 清 0；`progbuf0`/`command`/`abstractcs` 写值保持 | MAS §2 |
| `AC-DM-15` | 安全调试门控 | `i_sec_dbg_en=0` 时写 `haltreq` 与 `customcmd.bit0` 均不产生 `o_hart_halt_req` 高电平 | MAS §11.3 |
| `AC-DM-16` | `customcs/customcmd` | `customcs` 写后读回一致；`customcmd.bit0=1`（安全调试开）→ 选中 hart 的 `o_hart_halt_req` 置高 | MAS §2、§8 |
| `AC-DM-17` | SBA | `SBA_EN=1` 时 `sbcs{sbasize=32,sbaccess=2,sbaccess32=1}`；写 `sbdata0` 发起 1 笔；`sbbusy=1` 期间再发起置 `sbbusyerror`；非对齐 → `sberror=3` | UM 13.1 |
| `AC-DM-18` | step / reset-halt | `i_hart_dcsr_step` 变化同拍反映到 `o_hart_step`；`setresethaltreq`/`clrresethaltreq` 分别置/清 `o_hart_resethaltreq[h]` | MAS §11.3 |
| `AC-DM-19` | TAP 状态机 | 16 态迁移正确：任一状态下拉 `trst_b` 都回 Test-Logic-Reset；BYPASS 32 bit 扫描不挂死、TDO 为 0 | IEEE 1149.1；MAS §3.1 |
| `AC-DM-20` | `trst_b` 域隔离 | `trst_b` 脉冲后 `progbuf0`/`dmcontrol.dmactive` 保持原值（DM 未被复位） | MAS §1、§3.1 |
| `AC-DM-21` | IR/DR 长度与内容 | `0x01` 回 `0x1C92_06DB`；`0x10` 回 `{version=1,abits=10,dmistat=0,idle=0}`；`0x00`/`0x1f` 32 bit 全 0 | MAS §3.2 |
| `AC-DM-22` | DMI 帧编码 | 44 bit 帧 LSB 先出 = 先 `addr[9:0]`、再 `data[31:0]`、最后 `op[1:0]`；`op` 00/01/10 语义正确；任何输入下响应 `op` 不为 2 | MAS §3.3 |
| `AC-DM-23` | 背压与丢弃 | 上一笔未完成时回 `op=3` 且 `dmistat=2`；期间到来的新请求被丢弃，在飞事务的响应数据不被破坏 | MAS §3.3；0.13.2 §6.1 |
| `AC-DM-24` | 读时间线 | 一次读访问恰 2 次扫描：首次 `op=3`，第二次（NOP 或重启读）`op=0` + 正确数据 | MAS §3.3 |
| `AC-DM-25` | CDC 4 相握手 | `tclk:clk = 1:4 / 1:1 / 1:7` 下 `dmstatus.version=2`、抽象读 `cmderr=0` 且数值一致；两侧复位后无伪事务（首个请求前 `o_req_vld` 恒 0） | MAS §6 |
| `AC-DM-26` | 双 APB 从口 | `dmi_addr=paddr[11:2]`；未对齐访问 → `pslverr`；SYSAPB 关闭时口 1 恒 `pslverr`；两口共用一条 DMI 通道 | MAS §11.2 |
| `AC-DM-27` | outstanding 与 `nextdm` | 忙时另一口的请求在该拍返回 `pready+pslverr`；`nextdm` 读值与 `openpif_dm.NEXTDM_BASE` 一致 | MAS §11.2 |
| `AC-DM-28` | 单元类型与 `tinfo` | N=1 时该单元 `tinfo=0x111000` 且复位 type=5；其余单元 `tinfo=0x100`；`maskmax` 读回恒 6 | MAS §10.1 |
| `AC-DM-29` | 匹配与链 | mcontrol 6 种匹配（含 NAPOT，最大 64 B）均命中；`chain=1` 串联后按「最小命中号」产生单个动作 | MAS §10.1 |
| `AC-DM-30` | icount / itrigger / etrigger | `icount` 14 bit 递减，命中发生在减到 0 的那次退休；`count=0` 不再重复命中；itrigger/etrigger 在地址区间内命中 | MAS §10.1 |
| `AC-DM-31` | hit / action / 门控 | `hit` 置位粘滞、写 `tdata1` 清 0；`DEMODE=0` 时 `action=1` 写后读回 0；`i_sec_dbg_en=0` 时 breakpoint 异常保留但无进调试动作；`i_dbg_mode=1` 期间 `o_hit=0` | MAS §10.1、§10.2 |

### 13.1 未决（不进 REQ）

1. **halt 排空条件的完备性**（§9.2 U-1）：`drain_ok` + MSHR/WBUF 静默是否覆盖 AMO/CMO/L2 bank 锁仍在飞的事务，取决于 core 侧实现；判据无法在本模块内独立成立，故不写成 REQ。
2. **`dcsr/dpc/dscratch0-1` 与 `ebreak→debug` 的最终位域**（§9.2 U-2）：位域归 core owner；本文只冻结 hook 时序，位域变了需求不变。
3. **单步（`dcsr.step`）语义**（§9.2 U-3）：P5 才闭环，本波 `o_hart_step` 只透传（`AC-DM-18`），单步行为本身不进 REQ。
4. **`hasel=1` 的 hart array 窗口与 `haltsum1-3`（>32 hart）**（§9.2 U-4）：只有参数化配置下才有意义，当前 `hasel=1` 的判据是「不选 hart + `cmderr=4`」（`AC-DM-04`），正向功能不进 REQ。
5. **SBA 端到端**（§9.2 U-5）：需要 core 侧系统总线主口，`REQ-DM-DM-15` 只在 `SBA_EN=1` 且总线已接线的配置下成立，默认 `SBA_EN=0` 的 `sbcs=0` 行为由 `AC-DM-02` 覆盖。
6. **trigger 的 trace 动作（`action=2/3/4`）**（§9.2 U-6）：只有 `o_hit_trace` 出口，Trace 端口未落地 ⇒ 无端到端可观测判据。
7. **`tdt_dmi_top`（JTAG→APB 调试桥 / 多 cluster 路由 / SYSAPB）**（§9.2 U-7）：属集成手册第八章，`AC-DM-26` 只覆盖本仓的 `openpif_dbg_apb`。
8. **FPR 抽象访问**（§9.2 U-8）：依赖 `rtl/fpu` 的 D/S 通路，本波判据是「拒绝」（`AC-DM-09`），正向能力不进 REQ。
9. **`tclk:clk` 真实频率比边界 1:1…1:8**（§9.2 U-9）：需 STA/CDC 签核，`AC-DM-25` 只覆盖已扫的 1:4/1:1/1:7。
10. **共享（不重复建条目）**：`customcs/customcmd` 的 CSR 侧语义（`CUSCMDBUSY`、`cuscmderr`）已由 `mas_backend.md` 的 `REQ-BE-CSR-04`/`AC-CSR-12` 覆盖，本文的 `REQ-DM-DM-14` 只覆盖 DM 侧存储与 bit0 异步 halt 下发；下电核的调试屏蔽（`core_unavail`）由 `AC-CL-10` 覆盖。
11. **`dmstatus.impebreak`（1.0 字段）**：本实现按 0.13.2 用 bit22/23 = havereset（§9.1 偏离 1），两种口径互斥且 BFM 不读，故不写成需求。
