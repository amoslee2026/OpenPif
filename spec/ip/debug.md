---
title: OpenPif 调试子系统规格（RISC-V Debug 0.13.2 / JTAG-DMI / SoC 集成）
type: composite
purpose: spec
status: draft
version: 0.2.0
created: 2026-11-13
updated: 2026-12-05
audience: both
direction: both
tags: [spec, debug, dm, dtm, jtag, dmi, apb, dcsr, trigger, tee]
related_docs:
  - zone.md
  - csr.md
  - exceptions.md
  - ../../spec/design/soc_integration.md
  - ../../spec/design/mas_debug.md
  - ../../spec/design/mas_dm.md
section_meta: []
---

# OpenPif 调试子系统规格

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看能力矩阵（as-built / planned / not-supported） | §1.1 |
| 查参数与文件位置 | §1.2 |
| 查 JTAG TAP / DTM / DMI 帧格式 | §2.1 |
| 查 DM 寄存器映射与抽象命令 | §2.2 §2.3 |
| 查厂商扩展寄存器（ITR/CUSTOMCS/CUSTOMCMD/COMPID） | §2.4 |
| 查 DMI 跨域与 APB 调试总线 | §2.5 |
| 查 SoC 引脚、tie 表、cluster hook | §3.1 §3.2 |
| 查复位语义（`ndmreset`/`hartreset`/reset-halt/`rvba`） | §3.3 |
| 查缺口与未决项 | §3.4 §3.5 |
| 查安全调试与 Zone 鉴权 | §2.6 |
| 查触发器/单步现状 | §2.7 |

## 1 范围与状态

### 1.1 能力矩阵

| 能力 | 状态 | 说明 |
|---|---|---|
| JTAG 5 线 TAP / IR / DR | **as-built** | `rtl/debug/openpif_dtm.sv` |
| DTMCS / DMI 44 bit 帧 | **as-built** | 同上；`abits=10`、`version=1` |
| DMI 跨时钟域（tclk ⇄ 核时钟） | **as-built** | `rtl/debug/openpif_dtm_dmi_cdc.sv`（4 相 toggle） |
| DM 标准寄存器 + 抽象命令（CSR/GPR） | **as-built** | `rtl/debug/openpif_dm.sv`，单 hart |
| 厂商扩展 DM 寄存器（ITR/CUSTOMCS/CUSTOMCMD/COMPID） | **as-built** | 同上（手册表 13.1） |
| 调试模式 CSR（`dcsr`/`dpc`/`dscratch0-1`） | **as-built** | `rtl/csr/openpif_dbg_csr.sv`，仅 Debug Mode 可访问 |
| 硬件触发器引擎（断点/watchpoint/触发链） | **not-supported** | 只有 CSR 寄存器面（`tselect`/`tdata1-3`/`tcontrol` 全宽存储），无比较引擎 |
| SBA（System Bus Access） | **not-supported** | `sbcs` 读 0、写忽略（手册 13.1 列为可选配置） |
| hart array（多 hart 窗口） | **not-supported** | 单 hart DM；`hartsel`/`hasel` 不存储（读 0、写入忽略） |
| DMI→APB 调试总线（多 cluster 拓扑） | **as-built（可选）** | `DMI_APB_EN=1` 时 `rtl/debug/openpif_dmi_apb.sv` 接管 DMI |
| SoC 顶层 JTAG/DM 集成 | **not-supported（当前 SoC）** | `openpif_soc` 把 JTAG 输入 tie 0、TDO 常 0、DM 复位输出常无效；`openpif_dbg_top` **未例化** |
| cluster 调试 hook | **not-supported（当前 cluster）** | `openpif_cluster` 把全部 `dbg_*` 输入 tie 0、输出悬空 |
| cluster 内集成调试壳（`DEBUG_EN`/`DBG_HARTS`） | **planned** | 契约见 §3.2；分支 `t/debuginteg`，落地前 SoC/cluster 行为不变 |
| 安全调试（`mdbgen`/`zdbgen`/zoneid） | **as-built** | core 侧 `dbg_sec_en`（见 `zone.md` §2.3） |

**核心事实**：调试子系统在**核级/单元级完整**，并有全链路 TB 覆盖（`verification/tb/vendor/tb_vendor_core.sv:250`
例化 `openpif_dbg_top` 并接全部 hook；`:705`–`:1054` 是 JTAG→DMI→DM→hart 的全链路序列），
但**没有集成进 `openpif_soc`**。因此「芯片级 JTAG 可用」是 planned，不是 as-built。

### 1.2 文件与参数

| 文件 | 职责 |
|---|---|
| `rtl/debug/openpif_dm_pkg.sv` | DMI 地址、IR 编码、DTMCS 位域、`cmderr` 等常量的唯一出处 |
| `rtl/debug/openpif_dtm.sv` | TAP 16 态 FSM + IR + DR 复用 + DMI 帧 |
| `rtl/debug/openpif_dtm_dmi_cdc.sv` | DMI 请求/响应跨域桥 |
| `rtl/debug/openpif_dm.sv` | DM 寄存器组 + 抽象命令 + PB/ITR + halt/resume 状态机 |
| `rtl/debug/openpif_dmi_apb.sv` | DMI → APB Master（多端口） |
| `rtl/debug/openpif_dbg_top.sv` | 调试壳顶层：JTAG 引脚 → DTM → CDC → DM 或 APB |
| `rtl/csr/openpif_dbg_csr.sv` | `dcsr`/`dpc`/`dscratch0-1` |
| `rtl/core/openpif_core_top.sv:150`–`:182` | hart 侧 hook 端口 |
| `rtl/cluster/openpif_cluster.sv:275`–`:315` | hook tie 0（当前） |
| `rtl/soc/openpif_soc.sv:71`–`:79`、`:378`–`:383` | JTAG/DM pad 与 tie |

| 参数 | 模块 | 默认 | 含义 |
|---|---|---|---|
| `PROGBUF_SIZE` | `openpif_dm` | 2 | `abstractcs.progbufsize`（可执行窗口条数） |
| `COMPID` | `openpif_dm` | `0xB6F0_0001` | `compid` 读值（手册表 13.5） |
| `CMD_TIMEOUT` | `openpif_dm` | 1024 | 抽象命令/PB 超时拍数 |
| `SEC_DBG_EN` | `openpif_dm` | 1 | 安全调试**编译期**总开关（运行期还有 Zone 门控，见 §2.6） |
| `IDCODE` | `openpif_dtm` | `0x1C92_06DB` | JTAG IDCODE（BFM 不校验内容） |
| `UNMATCH_W` | `openpif_dbg_top` | 32 | `o_hart_unmatched` 计数宽度（halt 未被响应的拍数） |
| `USE_SYSAPB` | `openpif_dbg_top` | 0 | 1 = DM 改挂 `sys_apb_clk/rst_n` |
| `DMI_APB_EN` | `openpif_dbg_top` | 0 | 1 = DMI 转 APB Master（外部 cluster DM） |
| `DMI_APB_PORTS` | `openpif_dbg_top` | 1 | APB 端口数（1–32，`addr[9:7]` 选前 8 个） |

## 2 DTM / DMI / DM

### 2.1 JTAG TAP 与 DMI 帧

IR 5 bit（`openpif_dtm.sv:4`–`:10`、`openpif_dm_pkg.sv`）：

| IR | 寄存器 | 宽 | 行为 |
|---|---|---|---|
| `0x00` | BYPASS | 32 | 扫描出 0 |
| `0x01` | IDCODE | 32 | 参数 `IDCODE` |
| `0x02` | DMIACC | — | 厂商预留，按 BYPASS |
| `0x10` | DTMCS | 32 | `version=1`、`abits=10`、`dmistat`、`idle=0` |
| `0x11` | DMI | 44 | `{op[1:0], data[31:0], addr[9:0]}`，LSB 先出 |
| `0x1F` | BYPASS1 | 32 | 同 BYPASS |

时序：BFM 在 `tclk` 下降沿驱动 TMS/TDI、上升沿采样 TDO；本模块上升沿采样、
下降沿更新 TDO（`openpif_dtm.sv:12`–`:15`）。

DMI 帧语义（0.13.2 §6.1）：

- Capture-DR 装载上一笔响应的 `{op, data, addr}`；上一笔未完成则 `op=2'b11`（进行中）；
- Update-DR 提交新请求；忙时新请求**丢弃**并把 `dmistat` 置 1（粘滞，写 1 清）；
- 本 DTM **永不回 `op=2'b10`（失败）**：未实现地址读 0、写忽略；真错误只经
  `abstractcs.cmderr` 上报（厂商 BFM 把 DMI failed 当错误累加）。

### 2.2 DM 寄存器映射（单 hart）

| DMI 地址 | 名称 | 属性 | as-built 行为 |
|---|---|---|---|
| `0x04`–`0x0F` | `data0..11` | RW | `datacount=2`（RV64 只用 data0/1） |
| `0x10` | `dmcontrol` | RW | 见下 |
| `0x11` | `dmstatus` | RO | `version=2`、`hasresethaltreq=1`、halted/resumeack；`havereset`/`unavail` 恒 0（未建模） |
| `0x12` | `hartinfo` | RO | `nscratch=2`、`dataaccess=0`（不提供抽象内存访问） |
| `0x14`/`0x15` | `hawindowsel`/`hawindow` | RO | 0（hart array 未实现） |
| `0x16` | `abstractcs` | RO/W1C | `datacount=2`、`progbufsize=2`、`busy`、`cmderr` |
| `0x17` | `command` | RW | `cmdtype/aarsize/aarpostincrement/postexec/transfer/write/regno` |
| `0x18` | `abstractauto` | RW | `autoexecdata/autoexecprogbuf` |
| `0x1D` | `nextdm` | RO | 0（单 DM） |
| `0x1F` | **ITR**（厂商扩展） | W | 写入即执行 1 条 32 bit 指令 |
| `0x20`–`0x2F` | `progbuf0..15` | RW | 可执行窗口 = `PROGBUF_SIZE` 条 |
| `0x38` | `sbcs` | RO | **恒 0**（无 SBA） |
| `0x39`–`0x3F` | `sbaddress*`/`sbdata*` | — | 读 0、写忽略（无 SBA） |
| `0x40` | `haltsum0` | RO | bit0 = 本 hart halted |
| `0x70` | **CUSTOMCS**（厂商扩展） | RO | 见 §2.4 |
| `0x71` | **CUSTOMCMD**（厂商扩展） | W | 见 §2.4 |
| `0x7F` | **COMPID**（厂商扩展） | RO | `0xB6F0_0001` |

`dmcontrol` 位域（as-built）：`dmactive[0]`、`ndmreset[1]`、`resethaltreq[6]`（读回状态）、
`clrresethaltreq[7]`（W1，读 0）、`hartsel[25:16]`、`ackhavereset[28]`、`hartreset[29]`、
`resumereq[30]`、`haltreq[31]`。

- `haltreq` 在 `dmactive && !halted && !dbg_mode && SEC_DBG_EN` 时下发
  （`openpif_dm.sv:246`–`:247`）；
- `resumereq` 产生 1 拍 `o_hart_resume_req`；
- `ndmreset` 电平输出 `o_ndmreset`；
- `hartsel[25:16]`/`hasel[26]`/`ackhavereset[28]` **只读 0、写入忽略**（单 hart 固化）；
- `hartreset` **只有存储与读回，没有输出端口**（`o_hart_reset` 不存在）⇒ 缺口 D-4。

### 2.3 抽象命令与 PB/ITR

- `cmdtype=0`（access register）：CSR `0x000–0xFFF`、GPR `0x1000–0x101F`，
  8/16/32/64 bit 读写，支持 `aarpostincrement` 与 `postexec`；
- FPR（`0x1020+`）与保留分区 → `cmderr=2`（not supported）；
- `cmderr` 粘滞、写 1 清；`busy=1` 时写 `command` → `cmderr=1` 且丢弃；
- PB/ITR 走同一 hook：`o_hart_pb_vld/o_hart_pb_insn/o_hart_pb_itr` +
  `i_hart_pb_idx/i_hart_pb_done/pb_err`；ITR 的语义是「写即执行一条指令」。

### 2.4 厂商扩展 DM 寄存器（手册 §13.4）

| 寄存器 | 地址 | as-built |
|---|---|---|
| ITR | `0x1F` | 32 bit 指令直接送 IFU 执行；busy 时写 → `cmderr=1` |
| CUSTOMCS | `0x70` | 读值 = `{cuscmderr[31:29], 0…, 16'h0003}`：`coredbginfo=0x0003`（bit0 debuginfo、bit1 pcfifo、bit2 pipelineinfo=0）；`cuscmdbusy` 恒 0；`cusbufcnt=0` |
| CUSTOMCMD | `0x71` | `type[31:24]`：0 = 异步 halt（`SEC_DBG_EN && dmactive` 时置 `haltreq`）；2 = pc sample（`data0/1 ← dpc`）；3 = context sample → `cmderr=2`（无 context hook）；其余 → `cmderr=2`。**读恒 0** |
| COMPID | `0x7F` | `vendorID[31:20]=12'hB6F`、`comptype=0`、`version=1` |

手册对 `CUSTOMCMD type=3`（context sample）有定义，本仓未实现（无 context hook），
按 `cmderr=2` 显式上报而不是静默成功。

### 2.5 DMI 跨域与 APB 调试总线

**CDC**（`openpif_dtm_dmi_cdc.sv`）：请求方向 tclk→clk、响应方向 clk→tclk，
两侧各 2 级同步 + toggle，载荷准静态（翻转前不变）；两个 toggle 复位值 0，
复位后不会误判成新事务。DMI 天然单 outstanding，不用异步 FIFO。

**APB Master**（`openpif_dmi_apb.sv`，`DMI_APB_EN=1` 时启用）：

| 项 | 值 |
|---|---|
| 地址映射 | `paddr[11:0] = {dmi_addr[9:0], 2'b00}`（DM 占 4 KB） |
| 事务 | 标准 APB 两相；`pready` 可拉长任意拍 |
| 错误 | `pslverr=1` → DMI `op=2'b10`（failed）；NOP 不发起 APB，立即成功 |
| 多端口 | `psel/pready/pslverr/prdata` 按 `N_PORTS` 展开；端口号 = `dmi_addr[9:7]` |
| 越界端口 | `port_idx >= N_PORTS` → 不驱动 `psel`，直接回 failed |
| outstanding | 1（上游 DTM/CDC 保证） |

`DMI_APB_EN=0`（默认）时 DMI 直接进片内 DM，APB 端口恒 0；两种模式的硬化路径
由 `verification/tb/unit/debug/tb_openpif_dmi_apb.sv` 覆盖。

### 2.6 安全调试（两层）

| 层 | 条件 | 结果 |
|---|---|---|
| DM 编译期 | `SEC_DBG_EN=1`（默认） | 只影响 `haltreq` 的下发；等于 0 时 DM 永不请求 halt |
| core 运行期 | `dbg_sec_en = mdbgen_i \| zdbgen_i[zoneid_q]` | 全部调试动作（halt/resume/step/resethaltreq/抽象访问/PB/ITR/`dbg_req`）被门控；失败时抽象访问回 err |

手册要求（PDF p112 §9.3.4）：安全调试关闭时忽略同步/异步/硬件断点请求，
且 `EBREAK` 当 nop。本仓实现了前三项；`EBREAK` 的 nop 语义**未实现**
（`dbg_sec_en` 未参与 EBREAK 处理）⇒ 缺口 D-3。

### 2.7 触发器与单步

| 项 | as-built |
|---|---|
| 触发器 CSR | `tselect`(0x7A0)、`tdata1-3`(0x7A1-0x7A3)、`tcontrol`(0x7A5)、`mcontext`(0x7A8)、`scontext`(0x5A8) |
| 存储语义 | `tselect` 只存 `SELECT[4:0]`；`tdata1-3`/`tcontrol` **全宽存储**，不做 TYPE 硬连、无比较引擎 |
| 只读面 | `tinfo`、`mcdata0/1` 读 0 |
| 后果 | 写 `tdata1` 不会产生断点/watchpoint/触发；调试器只能观察到寄存器回读 |
| 单步 | `dcsr.step` 经 DM 透传到 core；core 侧 `DBG_CAUSE_STEP=4` 的进入路径已实现 |

因此手册 §13.2 的「1/3/8 个硬断点、触发链」在本仓是 **not-supported**，
厂商 `debug` 官方例依赖的是 PB/ITR 与断点指令路径，不是硬件触发器。

## 3 SoC / cluster 集成

### 3.1 SoC 引脚与 tie 表（as-built）

| 引脚 | 方向 | 当前接线 | 手册 |
|---|---|---|---|
| `pad_tdt_dtm_tclk` | I | **tie 0（进 `unused_pads`）** | INT 表 8.2（p72） |
| `pad_tdt_dtm_trst_b` | I | tie 0 | 同上（正常应置 1） |
| `pad_tdt_dtm_tms`/`_tdi` | I | tie 0 | 同上 |
| `pad_tdt_dtm_tdo`/`_tdo_en` | O | 常 0 | 同上 |
| `tdt_dm_pad_ndmreset_n` | O | 常 1（无效） | INT §4.7（p37） |
| `tdt_dm_pad_hartreset_n[N-1:0]` | O | 常 1（无效） | 同上 |
| `pad_tdt_dm_core_unavail` | I | **端口不存在** | INT 表 4.8（p45） |
| `pad_tdt_dtm_tap_en` | I | **端口不存在** | INT 表 8.2（p72，建议绑 1） |

证据：`rtl/soc/openpif_soc.sv:71`–`:79`（端口）、`:378`–`:383`（tie）、
`:395`–`:402`（输入汇入 `unused_pads`）。

### 3.2 cluster hook：现状与集成契约

`openpif_cluster.sv:275`–`:315` 把所有 hart 侧调试输入 tie 0：

| 组 | 信号 | 当前 |
|---|---|---|
| 控制 | `dbg_halt_req`/`dbg_resume_req`/`dbg_resethaltreq`/`dbg_step` | `1'b0` |
| 抽象访问 | `dbg_reg_vld/wr/is_csr/addr/wdata/size` | 0 |
| PB/ITR | `dbg_pb_vld/insn/itr` | 0 |
| 状态回读 | `dbg_reg_rsp_*`、`dbg_pb_*_o`、`dbg_halted_o`、`dbg_mode_o`、`dbg_halt_cause_o`、`dbg_dpc_o`、`dbg_dcsr_*_o` | 悬空 |
| 旧桩 | `dbg_req_i`/`dbg_halt_i` | `1'b0` |

**集成路径（planned）**：在 `openpif_cluster` 内例化**一个** `openpif_dbg_top`（不是 SoC 顶层、
也不是 core_top）；SoC 顶层只做 pad 透传与复位分发。以下 §3.2.1–§3.2.4 为 debug 集成线
（分支 `t/debuginteg`，基于 `ee4586eb0`）拍板的接口契约，**落地前是 planned**。

#### 3.2.1 参数（两处同名，SoC 透传给 cluster）

| 名 | 类型 | 默认 | 语义 |
|---|---|---|---|
| `DEBUG_EN` | bit | 1 | 1 = 例化 DTM/DM 并接 hook；0 = 整块不例化（TDO=0、ndmreset=0、hartreset_n=全 1、hook 全 0），与未集成前逐位等价 |
| `DBG_HARTS` | int unsigned | 1 | 调试组 hart 数，须 ∈ `[1, N_CORES]`；越界在 elaboration 期 `$fatal` |

#### 3.2.2 cluster 端口

```systemverilog
input  logic        jtag_tclk_i, jtag_trst_n_i, jtag_tms_i, jtag_tdi_i;
output logic        jtag_tdo_o;
output logic        dm_ndmreset_o;                 // 高有效 = dmcontrol.ndmreset
output logic [N_CORES-1:0] dm_hartreset_n_o;       // 低有效 = ~dmcontrol.hartreset，逐核
```

SoC 顶层映射：`pad_tdt_dtm_{tclk,trst_b,tms,tdi}` → cluster；`jtag_tdo_o` → `pad_tdt_dtm_tdo`；
`pad_tdt_dtm_tdo_en = DEBUG_EN`（TDO 为专用脚，不复用）；
`tdt_dm_pad_ndmreset_n = ~dm_ndmreset_o`；`tdt_dm_pad_hartreset_n = dm_hartreset_n_o`。

cluster 内 `u_dbg_top.trst_n` 接 **`jtag_trst_n_i & pad_cpu_rst_b`**（TAP 复位 = JTAG TRST 并芯片 POR）：
集成方把 TRST 常 1 又不给 TCK 时（不跑调试的用例 / FPGA 顶层），TAP 触发器在 4 态仿真中停在 X
并把 X 灌进 DMI；并入 POR 后上电即 Test-Logic-Reset（IEEE 1149.1 允许 TRST 或上电复位把 TAP 带入 TLR）。
DM 域复位仍只由 `pad_cpu_rst_b` 决定，与 ndmreset 无关。

DM 需新增一个输出 `o_hartreset = hartreset_q & dmactive_q`（`openpif_dbg_top.o_hartreset`
同名透传）——当前 DM 没有该端口，这是 D-4 的修法。

#### 3.2.3 hook 组（25 个，cluster 直连每核）

沿用 `spec/design/mas_dm.md` §4 的名字与宽度：

| 组 | 信号 |
|---|---|
| 控制 | `dbg_halt_req_i`、`dbg_resume_req_i`、`dbg_resethaltreq_i`、`dbg_step_i` |
| 抽象访问 | `dbg_reg_{vld,wr,is_csr,addr[15:0],wdata[63:0],size[1:0]}_i` → `dbg_reg_{rsp_vld,err,rdata[63:0]}_o` |
| PB/ITR | `dbg_pb_{vld,insn[31:0],itr}_i` → `dbg_pb_{idx[3:0],done,err}_o` |
| 状态 | `dbg_{halted,mode,dpc[63:0],halt_cause[3:0],dcsr_prv[1:0],dcsr_step}_o` |
| 旧桩 | `dbg_req_i`（= halt\|resume，WFI 唤醒）、`dbg_halt_i`（= halt_req） |

#### 3.2.4 多 hart 口径（不得宣称「多 hart 调试已支持」）

DM 是 0.13.2 **单 hart**（`hasel=0`/`hartsel=0` 固定、`nextdm=0`）：

- hart0 = 选中 hart：抽象寄存器访问、PB/ITR 注入、`dmstatus` 状态回灌（all/anyhalted、
  `dpc`、`dcsr.prv/step`、cause）只对 hart0；
- hart0..`DBG_HARTS-1` 一起接受 halt/resume/reset-halt 广播与 hartreset（同步停机组）；
- `dcsr.step` 是 hart 私有位，只回 hart0；hart ≥ `DBG_HARTS` 的 hook 全 tie 0；
- 按 hart 选择的调试（真正 `hartsel`）需 DM 侧扩展，属后续项（U-D-1）。

### 3.3 复位语义

| 复位 | 来源 | 语义 | 本仓行为 |
|---|---|---|---|
| `pad_cpu_rst_b` | SoC 引脚 | 全局复位，低有效、异步置位；**也是 DM 域的复位** | cluster 内 2 级同步释放；未释放时任何核不释放 |
| `pad_core(x)_rst_b` | SoC 引脚 | 每核独立复位（手册 §14.7.1：MRMR 已删除，改由该脚控制） | 各自 2 级同步释放 |
| `trst_n` | JTAG 引脚 | 只复位 TAP/DTM 域（`tclk` 域） | as-built：SoC tie 0；planned：cluster 内 `trst_n = jtag_trst_n_i & pad_cpu_rst_b`（并入 POR，避免 TRST/TCK 静止时 TAP 停在 X） |
| `dmcontrol.ndmreset` | 调试器 | 复位除调试逻辑外的系统；**DM 自身不被它复位** | as-built：DM 有 `o_ndmreset`，SoC 未消费；planned：叠加到 SoC 复位分发与各核异步复位源，释放走各自 2 级同步链 |
| `dmcontrol.hartreset` | 调试器 | 复位调试组内的核 | as-built：仅存储、无输出端口（D-4）；planned：`hartreset & dmactive` → `~dm_hartreset_n_o` |
| reset-halt | `dmcontrol.setresethaltreq` | 复位释放后直接进调试（`dcsr.cause=5`） | DM 输出电平，core 侧 `DBG_CAUSE_RESETHALT=5` 已实现 |

planned 的核复位合成（cluster 内）：
`core_rst_async_n[i] = pad_cpu_rst_b & pad_core_rst_b[i] & ~ndmreset & ~(hartreset & (i < DBG_HARTS))`；
`dmactive=0` 时不驱动 hartreset（避免关掉 DM 反而把核按在复位里）。

复位向量：`mrvbr`（0x7C7）是 `RESET_PC[39:0]` 的只读镜像，`boot_pc` 来自
`pad_core(x)_rvba[39:0]`（bit0 必须为 0）；`mrmr`（0x7C6）读 0、写无效、不陷入。
证据：`rtl/csr/pkg/openpif_csr_pkg.sv:54`/`:83`、`rtl/cluster/openpif_cluster.sv`
的 strap 段、手册 §14.7.1（PDF p157）。

调试复位与系统复位的关系（as-built）：`dcsr`/`dpc`/`dscratch` 挂在核时钟域、随
`rst_n` 复位；`trst_n` 只清 TAP，不清 DM 状态。所以「TAP 复位但 DM 保留」是设计
意图（0.13.2 §6.1 允许），但当前 SoC 不接 JTAG，二者差异不可观测。


### 3.4 缺口清单

| # | 缺口 | 证据 | 影响 | 归属 |
|---|---|---|---|---|
| D-1 | `openpif_soc` 未例化 `openpif_dbg_top`，JTAG 输入 tie 0 | `rtl/soc/openpif_soc.sv:378`–`:402` | 芯片级 JTAG 不可用 | SoC 集成 |
| D-2 | `openpif_cluster` 调试 hook 全 tie 0 | `rtl/cluster/openpif_cluster.sv:275`–`:315` | 片内 DM 无法驱动 hart | cluster 集成 |
| D-3 | 安全调试关闭时 `EBREAK` 未当 nop | core 无该判据 | 与手册 p112 不符 | core 属主 |
| D-4 | `dmcontrol.hartreset` 无输出端口 | `openpif_dm.sv:91`/`:349` 仅存储 | 调试器无法单独复位 hart | DM 属主；planned 修法 `o_hartreset`（§3.2.2） |
| D-5 | 无硬件触发器引擎 | `openpif_csr.sv` 只存寄存器 | 断点/watchpoint 依赖软件 | 后续波次 |
| D-6 | 无 SBA | `openpif_dm.sv:13` | 调试器不能经系统总线读内存 | 手册允许可选，暂不做 |
| D-7 | 无 hart array / `core_unavail` / `nextdm` | `dmstatus` 相关位恒 0；`nextdm=0` | 多 cluster 拓扑不可用 | 多 cluster 波次 |
| D-8 | `pad_tdt_dtm_tap_en` 缺失 | SoC 端口表 | 与 INT 表 8.2 不一致 | SoC 集成 |
| D-9 | `hartsel`/`hasel`/`ackhavereset` 未实现 | `openpif_dm.sv:149` 硬编码 0 | 多 hart 调试不可用 | 随 U-D-1 |

### 3.5 未决项

| # | 项 | 现状 | 处置 |
|---|---|---|---|
| U-D-1 | 多核 DM 形态（每核一个 DM vs hart array） | 单 hart DM | 与多 cluster 波次一并定 |
| U-D-2 | `tinfo` INFO 位图与「bit[n]=1 ⇔ 支持 type n」矛盾 | 按手册字面值不实现（读 0） | 若上触发器引擎，按 0.13.2 语义重定 |
| U-D-3 | `CUSTOMCMD` 采样结果落地寄存器（手册未写） | 本仓用 `data0/1` | 保持，BFM 同源 |
| U-D-4 | `dcsr.cause=2`（触发器进调试） | 无引擎，路径不可达 | 随 D-5 |
| U-D-5 | APB 拓扑的 `nextdm` 链 | 未实现（`nextdm=0`） | 多 cluster 时补 |
| U-D-6 | 安全调试关闭时 `EBREAK` 的精确语义（nop vs 异常） | 未实现 nop | 与 D-3 合并处理 |
