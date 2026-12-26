---
title: OpenPif（原 OPENPIF）调试子系统 MAS（JTAG TAP/DTM + DMI + DM 单 hart 最小集合）
type: composite
purpose: mas
status: pending
version: 1.0.0
created: 2026-11-24
audience: both
direction: output
tags: [design, mas, debug, dm, dtm, jtag, dmi, halt, resume, abstract-command]
related_docs:
  - mas_dm.md
  - ../spec/debug.md
  - ../spec/csr.md
  - ../spec/exceptions.md
  - assumptions.md
section_meta: []
---

# OpenPif（原 OPENPIF）调试子系统 MAS（I-167）

> **as-built 对齐（2026-12-08）**：`rtl/**` 为唯一事实源。本文数值若与 RTL 冲突，以
> `rtl/common/openpif_params_pkg.sv` 与 `spec/design/architecture.md` 的 as-built 表为准
> （`@spec-ref rtl/common/openpif_params_pkg.sv:23-96,124-202,280-281,311-312,322-352`）；
> 当前逐 block 的权威规格是 `spec/design/microarch/*.md`。未随 RTL 重写的旧 block 划分/手册口径
> 保留作需求追溯，差异由 `plan/ongoing/doc_chain_gap.tsv` 跟踪。

本文件是台账 `I-167`（"补齐官方 `debug` 例可达的两块缺失能力"中的 **JTAG/DTM + Debug Module**
一块）的设计基线 + as-built 记录。它与既有 `mas_dm.md`（M4 cluster 版契约，`status: pending`）
的关系见 §10.1：**hook 端口名/宽度沿用 `mas_dm.md` §4，但本波只做单 hart、目录落在
`rtl/debug/`**（任务文件域），多 hart/APB/SBA/trigger 不在本波。

> 目录事实（先纠偏）：`spec/ip/debug.md` §1 与 `mas_dm.md` §0 把 `rtl/dm/**`、`rtl/dtm/**`
> 记为"已实现"，但**这两个目录在本仓不存在**（`rtl/debug/` 亦为空）。本波以
> `rtl/debug/**` 从零落地，文档与 RTL 的差异逐条记在 §10。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 交付文件清单（合并口径） | §0 |
| 手册章节 → 本实现的映射 | §1 |
| DM 寄存器面（DMI 地址逐条、位域、复位值） | §2 |
| JTAG TAP / IR / DR / DMI 帧 | §3 |
| abstract command 的最小子集与错误语义 | §4 |
| halt / resume / step / reset-halt 语义（含 resume 的 PC 语义） | §5 |
| core 侧 hook 契约与**当前核心缺什么** | §6 |
| 官方 `debug` 例：厂商 BFM 要什么、我们差什么、patch 草案 | §7 |
| 验证矩阵与 as-built 数字 | §8 |
| 非目标 / 偏离 / 假设 | §9 / §10 |

## 0 交付清单（分支 `feat/debug-dtm`，worktree `wt/debug-dtm`）

| 文件 | 行数量级 | 内容 |
|---|---|---|
| `rtl/debug/openpif_dm_pkg.sv` | 126 | DMI 地址 / IR / DTMCS / op / cmderr / regno 分区 常量 + `aarsize_mask/byteen` |
| `rtl/debug/openpif_dtm.sv` | 217 | TAP 16 态 + IR(5)/DR(32/44) 移位 + DMI 帧 + dmistat |
| `rtl/debug/openpif_dtm_dmi_cdc.sv` | 133 | tclk⇄clk 4 相握手 |
| `rtl/debug/openpif_dm.sv` | 501 | DM 寄存器组 + 抽象命令 FSM + halt/resume/step + PB/ITR + customcmd |
| `rtl/debug/openpif_dbg_top.sv` | 201 | 调试壳：JTAG 引脚 → DTM → CDC → DM → hart hook + `o_hart_unmatched` |
| `verification/tb/unit/debug/tb_openpif_debug.sv` | 557 | 引脚级 JTAG 驱动 + T1..T17（65 项判据） |
| `verification/tb/unit/debug/openpif_dbg_hart_model.sv` | 326 | 行为级 hart 替身（迷你 ISA + 3 拍排空） |
| `verification/tb/unit/debug/run.sh` | 121 | Verilator 单元回归 + `--negative` 自检 |
| `spec/design/mas_debug.md` | 本文件 | 设计基线 + as-built + patch 草案 |

**阶段 1（分支 `feat/dbg-core`，worktree `wt/dbg-core`）**：core 侧调试面拆成两个
**可独立验证、尚未接 `core_top`** 的模块。原因是硬约束：给 `openpif_csr` /
`openpif_fetch_top` 加端口而在 `core_top` 不驱动，会产生 PINMISSING（约束 C-1
要求所有输入显式驱动），本阶段禁止改 `core_top`。因此做成"片/级"，phase 2 只做
接线（清单见 §7.5）。

| 文件 | 行数量级 | 内容 |
|---|---|---|
| `rtl/csr/openpif_dbg_csr.sv` | 227 | `dcsr(0x7B0)/dpc(0x7B1)/dscratch0-1(0x7B2-3)` 的 decode/读写/WARL、Debug-only 访问判决、进入调试写 `cause/prv/dpc`、`o_ebreak_en/o_prv/o_step*/o_mem_prv` |
| `rtl/csr/pkg/openpif_csr_pkg.sv` | +55 | 四个地址、`DC_*` 位号/`DCSR_WMASK/RO/RESET`、`DCSR_CAUSE_*`、`PB_BASE`/`PB_IDX_ITR/LAST` |
| `rtl/frontend/openpif_dbg_pb.sv` | 274 | PB/ITR 的 D1 取指注入：offer/ack（单条在飞）、idx 自增（4'hF=ITR）、halt/step 打断、注入优先于正常流、无访存/BPU 副作用 |
| `verification/tb/unit/csr/tb_dbg_csr.sv` | 305 行 / 75 checks | 复位/地址认领/Debug-only 非法/字段 WARL/进入事件/csrrs-csrrc/rd=x0/o_mem_prv |
| `verification/tb/unit/frontend/tb_dbg_pb.sv` | 394 行 / 152 checks | 透传/冻结/单条 PC/流 PC/idx 饱和/ITR/反压/halt 打断/优先级/复位 |
| `verification/tb/unit/csr/run.sh`、`verification/tb/unit/frontend/run.sh` | — | 两个新 TB 加入自包含 runner（`ALL_TB`） |

**合并注意**：`utils/synth/gen_filelist.py` 是**扁平清单**，会把 `rtl/debug/*.sv` 加进官方 TB
的编译单元（已在 worktree 实测：编译通过、全量例结果与冻结基线一致）。合并前需按决策 **1-03**
先解冻指纹（`9e382684…` → 新值），否则 `plan/**` 的一致性检查会报指纹失配。

---

## 1 手册与代号映射（`inputs_docs/` 唯一 spec 源）

| 手册位置（R3S1） | 内容 | 本实现落点 |
|---|---|---|
| §2.4.3（p40）调试系统 | 5 线 JTAG 对外接口、调试代理/调试器拓扑 | §3（TAP 5 线，`tclk/trst_n/tms/tdi/tdo`） |
| §13.1（p148）Debug 单元功能 | 兼容 RISC-V Debug 0.13.2；**abstract command 只支持 CSR/GPR**；内存用 program buffer / SBA；单步；复位后进调试 | §2、§4、§5 |
| §13.2（p149）调试资源配置 | Min 1 / Typical 3 / Max 8 硬断点、4 类 trigger、6 种匹配 | **非目标**（trigger 属 `plan/wiring_req/trigger.md`） |
| §13.3.1（p150）同步调试 | 写 `dmcontrol.haltreq`，等当前指令退休后进调试 | §5.1 |
| §13.3.2（p150）异步调试 | 写 `customcmd.type=0` 立即进调试（CPU 卡死时的兜底） | §2.7（`CUSTOMCMD` type=0） |
| §13.4.1（p150）表 13.2 ITR | DMI `0x1F`：写入即送 IFU 执行 | §2.6 |
| §13.4.2/13.4.3/13.4.4（p151-152） | `CUSTOMCS 0x70` / `CUSTOMCMD 0x71` / `COMPID 0x7F` | §2.7 |
| §19.1.8（p378-380） | `tselect/tdata1..3/tinfo/tcontrol/mcontext` | **非目标** |
| §19.1.9（p381-383） | `dcsr`（xdebugver=4/ebreakm/s/u/stepie/stopcount/stoptime/cause/mprven/nmip/step/prv）、`dpc`（**下一条指令地址**；resume 从 dpc 取指）、`dscratch0/1` | §5.2（DM 侧）+ §6（core 侧缺项） |
| §19.4.5.1（p416）`MHALTCAUSE` | 1 ebreak / 2 trigger / 3 同步 / 4 单步 / 5 复位 / 8 异步 | §2.8（4 bit 编码，`8` 装不进 3 bit） |
| §9.3.4（p112）安全调试 | `sec_dbg_en=0` 时同步/异步 halt 都不下发 | §5.4 |

**厂商 TB 侧事实**（`vendor_tb/`，只读参考，不逐字移植）：

| 事实 | 证据（文件:行） |
|---|---|
| BFM 用 **5 线 JTAG**、**5 bit IR**（`ir_value[0..4]`，LSB 先出） | `vendor_tb/tests/cases/debug/JTAG_DRV.vh:597-671` |
| IR 编码 `BYPASS=0x00 / IDCODE=0x01 / DMIACC=0x02 / DTMCS=0x10 / DMI=0x11 / BYPASS1=0x1f` | 同上 `:454-459` |
| DTMCS 要求 `version=1`、`abits=10`（⇒ DMI 帧 44 bit）；`idle` 被当作额外空闲拍数 | 同上 `:1075-1097` |
| DMI 帧 `{addr[9:0], data[31:0], op[1:0]}`，**op 先出**；op=0 成功 / 1 读 / 2 写 / 3 进行中 | 同上 `:1111-1133` |
| 每次访问 = 1 次提交扫描 + ≥1 次 NOP 轮询扫描；**回 `op=2` 会被记为 TB 错误** | 同上 `:1135-1157` |
| 复位值断言：`dmstatus.version=2`、`hartinfo.nscratch=2/dataaccess=0`、`abstractcs.progbufsize=2/datacount=2`、`sbcs=0`（无 SBA） | `OpenPif_DEBUG_PATTERN.v:47-200` |
| PB 可执行窗口 = 2（`TDT_DM_PB_SIZE=2`）；`aarsize=3`（RV64） | 同上 `:1-8` |
| 用例指令面：abstract 读写 GPR `0x1006/0x1007/0x1008`、CSR `0x341(mepc)`；ITR 执行 `csrw/csrr/addiw/slli/div`；PB 执行 `lw/sw + ebreak`；`customcmd` type 2/3 | 同上 `:200-429`、`:1291-1420`、`:1695-2140` |
| **厂商 `tb.v` 自身不驱动 JTAG**：`assign jtg_tdi = 1'b0;`，`debug_stim` 例化被注释 | `vendor_tb/logical/tb/tb.v:354`、`:374` |

> 结论（决定 §7 的适配口径）：厂商 `debug` 例的 PASS **不来自核的退休流**，而来自 BFM 自己的
> `trigger_tb_pass_finish()`（写 `run_case.report`）。因此该例在我们这套以"退休 magic"判据的
> TB 里，**必须由 TB 侧显式转译 BFM 的 PASS/FAIL**（patch 草案 P7-3）。

---

## 2 DM 寄存器面

### 2.1 DMI 地址表（10 bit，低 7 bit 解码；未实现地址一律读 0 / 写忽略 / `op=00` 成功）

| 地址 | 名称 | 属性 | as-built 行为 |
|---|---|---|---|
| `0x04-0x0f` | `data0..11` | RW | 复位 0；`abstractcs.datacount=2`（RV64 只用 data0/1，其余照存） |
| `0x10` | `dmcontrol` | RW/W1 | bit0 `dmactive`、bit1 `ndmreset`（有输出 `o_ndmreset`）、bit6 `setresethaltreq`(W1 置)/bit7 `clrresethaltreq`(W1 清)、bit16-25 `hartsel`（单 hart 读 0）、bit26 `hasel`（读 0）、bit28 `ackhavereset`(W1)、bit29 `hartreset`（**仅存储，未接 core**）、bit30 `resumereq`(W1 脉冲)、bit31 `haltreq`（halted 后自清） |
| `0x11` | `dmstatus` | RO | `version=2`、`hasresethaltreq=1`、`any/allhalted`（**与 `dmactive` 相与**）、`any/allresumeack`、`any/allhavereset=0`（core 无 dcsr，见 §6） |
| `0x12` | `hartinfo` | RO | `nscratch=2`、`dataaccess=0`、`datasize=0`、`dataaddr=0` ⇒ `0x0020_0000` |
| `0x14/0x15` | `hawindowsel/hawindow` | RO | 0（`hasel=1` 未实现） |
| `0x16` | `abstractcs` | RO/W1C | `datacount=2`、`progbufsize=2`、`busy`、`cmderr`（写 1 清） |
| `0x17` | `command` | RW | `cmdtype/aarsize/aarpostincrement/postexec/transfer/write/regno`；`busy=1` 时写 → `cmderr=1` 且丢弃 |
| `0x18` | `abstractauto` | RW | `autoexecdata[11:0]`/`autoexecprogbuf[31:16]`（写 dataN/progbufN 命中即执行 current command） |
| `0x1d` | `nextdm` | RO | 0（单 DM） |
| `0x1f` | **ITR** | RW | 写入即执行 1 条 32 bit 指令；执行期 `busy=1`；异常 → `cmderr=3` |
| `0x20-0x2f` | `progbuf0..15` | RW | 复位 0；**可执行窗口 = 2**（其余可读写不执行） |
| `0x38-0x3f` | `sbcs/sbaddress*/sbdata*` | RO | 0（**无 SBA**，UM §13.1 的可选配置） |
| `0x40` | `haltsum0` | RO | `{31'd0, halted & dmactive}` |
| `0x70` | `CUSTOMCS` | RO | `coredbginfo=16'h0003`、`cuscmdbusy=0`、`cusbufcnt=0`、`cuscmderr[31:29]` |
| `0x71` | `CUSTOMCMD` | W | type 0 = 异步 halt；2 = pc sample（`data0/1` ← `dpc`）；3 = context sample → **`cuscmderr=2`**（无 context hook，不伪造 0）；其它 → `cuscmderr=2` |
| `0x7f` | `COMPID` | RO | `0xB6F0_0001`（version=1 / comptype=0 / vendorID=`0xB6F`，UM 表 13.5，参数可覆盖） |

**关键设计选择**

1. **未实现地址回 `op=00`（成功）**：BFM 把响应 `op=10` 当错误累加 `error_num` 并最终判 FAIL
   （`JTAG_DRV.vh:1128-1132`），真错误只走 `abstractcs.cmderr`。
2. `dmactive=0` **只清 haltreq 并屏蔽 halted 视图**，其余寄存器保持（§10 假设 A-DBG-2）。
3. `hasel=1`/`hartsel>=1`：单 hart 实现读回 0（WARL），不报错（§10 偏离 D-3）。

### 2.2 `dmstatus` 位域（0.13.2；`version=2`）

| 位 | 字段 | 值 |
|---|---|---|
| 3:0 | version | 2 |
| 5 | hasresethaltreq | 1（支持 `setresethaltreq` 电平输出） |
| 7 | authenticated | 0 |
| 8 / 9 | anyhalted / allhalted | `i_hart_halted & dmactive` |
| 16 / 17 | anyresumeack / allresumeack | `resumeack`（resume 受理且 hart 已撤 halted） |
| 18-21 | nonexistent/unavail | 0（单 hart 全存在/可用） |
| 22 / 23 | anyhavereset / allhavereset | 0（**core 无 dcsr**，见 §6/§7） |

---

## 3 JTAG TAP / DTM（`rtl/debug/openpif_dtm.sv`，全部 tclk 域）

### 3.1 为什么是 5 线 JTAG TAP，而不是"只做 DMI-only 模型"

| 依据 | 说明 |
|---|---|
| 手册 §13.1（p148） | OpenPifV3 对外**只支持 5 线 JTAG**；没有任何 DMI 引脚级接口 |
| 厂商 BFM | 引脚级驱动 `jtag_rst/write_ir/shift_dr`（`:565-745`），`JTAG_DRV.vh:23-30` 明确绑定 `tb.jclk/jrst_b/jtg_tdi/jtg_tms/jtg_tdo`；DMI 帧必须经 TAP 出入 |
| 工程代价 | TAP 只有 16 态 FSM + 3 个移位寄存器（IR 5 bit / DR 44 bit / DTMCS 32 bit），≈250 行 RTL；DMI-only 反而要另造一套与厂商 TB 不兼容的激励 |

**结论**：实现标准 TAP（`Test-Logic-Reset … Update-IR`），IR = 5 bit，
`BYPASS(0x00)/IDCODE(0x01)/DMIACC(0x02 按 BYPASS)/DTMCS(0x10)/DMI(0x11)/BYPASS1(0x1f)`。
`trst_n` 只复位 DTM（异步），**不进 clk 域**（DM 归 `rst_n`）。

### 3.2 时序约定（与本仓 TB/厂商 BFM 对齐）

- 上升沿采样 TMS/TDI 并更新 TAP 与移位寄存器；TDO 在**下降沿**更新 ⇒ BFM 在上升沿采到的
  正是"下一位"。
- DR/IR 移位方向：**LSB 先出**，`sr <= {tdi, sr[W-1:1]}`，输出 `sr[0]`；收齐后
  `sr` 的位序天然等于被移入的数值（无需位反转）。
- DTMCS 读值：`{16'd0, bit15=0, idle[14:12]=0, dmistat[11], bit10=0, abits[9:4]=10, version[3:0]=1}`
  = `0x0000_00A1`（dmistat=0 时）。

### 3.3 DMI 帧语义（44 bit = `{op[1:0], data[31:0], addr[9:0]}` 的**位序**：op 先出）

- Capture-DR 装载 `{回显 addr, 响应 data, 状态 op}`；`req_pend_q|i_dmi_busy` 时状态位为
  `2'b11`（进行中），否则为上一次响应的 op（成功 `00`）。
- Update-DR 提交新请求；上一条未完成时**丢弃**新请求并置 `dmistat=2`（粘滞，写 1 清）。
- `dmi_cmd` 的两次扫描模型：第 1 次扫描提交（回的是上一条状态），第 2 次（NOP/重发）回
  `op=0 + 数据`。DM 在 clk 域 1 拍响应，CDC ≈4 clk + 4 tclk，远小于一次 44 bit 扫描
  （tclk:clk=1:4 时 ≈176 clk），因此轮询一次即完成。

### 3.4 DMI 跨时钟域（`rtl/debug/openpif_dtm_dmi_cdc.sv`）

4 相（toggle + 稳定载荷）：tclk 侧翻转 `req_tog` 后保持 `op/addr/data` 直到 ack；
clk 侧 2 级同步后检测翻转、寄存载荷、产生 1 拍 `o_req_vld`；响应侧对称，`ack_tog` 经寄存
一级再跨域（`ack_tog_clk`），保证响应载荷在 ack 到达前已稳定 ≥1 clk。两侧各自复位，
复位后 toggle 相位一致，不会误判出新事务。

---

## 4 abstract command（`command` DMI 0x17 与 ITR 0x1f）

**支持子集**：`cmdtype=0`（access register）。

| 字段 | 行为 |
|---|---|
| `aarsize[22:20]` | 0/1/2/3 = 8/16/32/64 bit；写数据按大小掩码（`openpif_dm_pkg::aarsize_mask`）；4..7 → `cmderr=2` |
| `regno[15:0]` | `0x000-0xFFF` CSR（进 core 时 `addr={4'd0,regno[11:0]}`）；`0x1000-0x101F` GPR（进 core 时**已剥基址** `addr[4:0]`）；其它（含 FPR `0x1020+`）→ `cmderr=2` |
| `transfer[17]` | 1 = 先做一次 hart 寄存器访问（读或写） |
| `write[16]` | 1 写 / 0 读；读结果落 `data0`(低 32)/`data1`(高 32) |
| `aarpostincrement[19]` | 传输完成后 `regno += 1` |
| `postexec[18]` | 传输完成后启动 PB 窗口（`progbuf0..PROGBUF_SIZE-1` + 隐式 `ebreak`） |
| 两者都为 0 | 空命令（只存 `command`，不 busy） |

**执行时序（4 态 FSM）**：`IDLE → REG_ISSUE(1 拍 vld) → REG_WAIT(等 rsp 1 拍) → PB_ISSUE → PB_WAIT(等 done) → FIN`。

**`cmderr` 语义（粘滞，写 1 清）**

| 值 | 触发 |
|---|---|
| 0 | 正常 |
| 1 | `busy=1` 时写 `command`/`ITR`（写入丢弃） |
| 2 | 不支持的 `cmdtype`/`aarsize`/regno 分区（含 FPR） |
| 3 | hart 报 `i_hart_reg_err` 或 `i_hart_pb_err`（非法/只读/低特权 CSR、非法 GPR、PB 执行异常） |
| 7 | **超时**（`CMD_TIMEOUT`=1024 clk 无回执）——防调试器永久挂死 |

---

## 5 halt / resume / step

### 5.1 halt（同步）

`dmcontrol.haltreq`（W1）→ DM 输出 `o_hart_halt_req`（**电平**，`dmactive & ~halted & ~dbg_mode`）→
core 排空流水后回 `i_hart_halted=1` → DM 自清 `haltreq`、置 `dmstatus.any/allhalted`、
`haltsum0[0]`。`dmstatus` 的 halted 视图**与 `dmactive` 相与**（`dmactive=0` 时调试器看不到 halted）。

### 5.2 resume 与 PC 语义

`dmcontrol.resumereq`（W1）→ 1 拍 `o_hart_resume_req` 脉冲 → core 必须**从 `dpc` 重定向取指**
（UM §19.1.9.2："退出调试时处理器从 DPC 内保存的地址开始取指"），并把 `dcsr.prv` 恢复为
进调试时保存的特权级。DM 侧把 `i_hart_halted` 撤销解释为 resume 完成，置
`dmstatus.any/allresumeack`（内部 `resume_pend` 保证"受理即 pend、真正撤 halted 才 ack"）。
**`dpc` 的写入时机在 core**：进调试那拍把"下一条指令地址"写入 `dpc`（不是当前 pc）。

### 5.3 step

`o_hart_step` = `i_hart_dcsr_step`（透传 `dcsr.step`）。单步**语义**在 core：
`dbg3` 起已闭环 —— resume 后进 `DBG_STEP0`（只放 **1 条**指令过 rename：`du_valid`
掩码到 lane0），该条退休即回 `DBG_DRAIN`/`HALTED`，写 `dcsr.cause=4`、`dpc` = 该条的
下一条 PC；`dcsr.stepie=0` 时单步期间屏蔽中断（`dbg_irq_mask` → `u_retire.irq_valid_i`）。
证据：`tb_core_dbg` D8（`minstret` 恰好 +1、`dpc` 前进 1 条、cause=4）。

### 5.4 reset-halt 与安全调试

- `setresethaltreq`(W1 置)/`clrresethaltreq`(W1 清) → `o_hart_resethaltreq` 电平；
  core 在复位释放时据此进调试（`dcsr.cause=5`、`mhaltcause=5`）。**core 侧未接（§6）**。
- 安全调试（UM §9.3.4）：`SEC_DBG_EN=0` 时 `haltreq` 与 `customcmd type=0` 都不下发到 hart
  （参数化，默认 1）。

---

## 6 DM ↔ core hook 契约（沿用 `mas_dm.md` §4，单 hart）

| 信号（`openpif_dbg_top` 端口：DM 视角） | 宽 | 方向 | core 侧语义（必须在 core 落地） |
|---|---|---|---|
| `o_hart_halt_req` | 1 | out | 电平。core 排空流水（front stall + 等在飞访存静默）后置 `i_hart_halted`，并采样 `dpc`（下一条指令）、`dcsr.prv`、`dcsr.cause=3` |
| `o_hart_resume_req` | 1 | out | 1 拍脉冲。core 从 `dpc` 重定向取指并撤 `halted` |
| `o_hart_step` | 1 | out | `dcsr.step` 透传 |
| `o_hart_resethaltreq` | 1 | out | 复位后进调试（core 在复位释放时采样） |
| `o_hart_reg_vld/wr/is_csr/addr/wdata/size` | 1/1/1/16/64/2 | out | 抽象寄存器访问：**1 拍发、1 拍回**；`addr` 已剥基址（CSR `regno[11:0]` / GPR `regno[4:0]`） |
| `i_hart_reg_rsp_vld/err/rdata` | 1/1/64 | in | 读到 `rdata`；非法/只读/低特权 → `err`（DM 置 `cmderr=3`） |
| `o_hart_pb_vld/insn/itr` | 1/32/1 | out | PB 取指窗口：core 用 `pb_idx` 选 `progbuf[idx]`（`itr=1` 时为 ITR 单条，执行完即结束） |
| `i_hart_pb_idx/done/err` | 4/1/1 | in | `idx`：0..PROGBUF_SIZE-1，`4'hF` = ITR；命中 `ebreak`/ITR 退休 → `done`（1 拍）；异常 → `err` |
| `i_hart_halted/dbg_mode/halt_cause/dpc/dcsr_prv/dcsr_step` | 1/1/4/64/2/1 | in | 状态回灌（`halt_cause` 4 bit：1/2/3/4/5/8） |

### 6.1 当前 core 的实际能力

**phase 1 时的现状（VERIFIED，2026-11-24，保留作缺口记录）**

| 能力 | `openpif_core_top` 当时 | 结论 |
|---|---|---|
| debug 请求 | `dbg_req_i` 只接 `openpif_trap.sv:52` 的 WFI 唤醒 | ✅ 可用作"唤醒"，**不是** halt |
| debug halt | `dbg_halt_i` 进 `unused_bits8`，**没有任何逻辑使用** | ❌ 空桩 |
| halted 状态 | `halted_o = trap_sleep`（WFI 睡眠） | ❌ 语义不同 |
| `dcsr/dpc/dscratch0-1` | `openpif_csr.sv` 无这三个 CSR | ❌ 缺 |
| 抽象 GPR/CSR 访问口 | 无（csr 只有提交口 `i_commit_*`，single-entry） | ❌ 缺 |
| PB/ITR 取指注入 | 前端无注入口 | ❌ 缺 |
| 暂停/恢复 | 无全局"冻结取指"输入 | ❌ 缺 |

**phase 2 步骤 1 之后（as-built，2026-11-25，`feat/dbg3`）**

| 能力 | as-built | 证据 |
|---|---|---|
| debug halt | `dbg_halt_req_i` → 退休边界采信 → 全截断 + `DBG_DRAIN`/`HALTED` | `tb_core_dbg` D1/D10 |
| halted 状态 | `halted_o = dbg_mode_q`（**调试 halted**，WFI 睡眠不再冒充） | `tb_core_dbg` D0/D1 |
| `dcsr/dpc/dscratch0-1` | `u_dbg_csr` 已并入 `openpif_csr`，`i_dbg_mode/entry/pc/cause/prv` 全接 | `tb_core_dbg` D2/D8 |
| 抽象 GPR 读写 | **PB 微序列**（读 1 条 / 写 2 或 10 条），不新增 PRF/RAT 口 | `tb_core_dbg` D3/D4/D5 |
| 抽象 CSR 读写 | `u_csr` 提交口的 `NOP` 读探针 / `CSR_RW` 写（`pmp/sysmap` 同源） | `tb_core_dbg` D2/D8/D9 |
| PB/ITR 取指注入 | `u_dbg_pb` 插在 `fetch_top.dec_*` 与 decode 之间（**未改 `fetch_pipe`**） | `tb_core_dbg` D6/D7 + `tb_dbg_pb` 152 |
| 暂停/恢复 | `dbg_front_stop`（停 FTQ alloc + ibuf 不弹 + `du_valid` 掩码）+ `dpc` 重定向 | `tb_core_dbg` D1/D8/D9 |
| 中断/单步交互 | 调试态屏蔽中断（csr 片）、`stepie=0` 时单步期间屏蔽（`dbg_irq_mask`） | `tb_core_dbg` D8（单步只退休 1 条） |
| 未接（明确留给后续） | `dcsr.mprven`/`o_dbg_mem_prv` 未接 LSU 的"调试访存特权"口；`minstret` 仍计调试期注入 | §10.3 U-DBG-7 |

### 6.2 core 侧 phase 1 交付的模块端口（可独立验证，phase 2 接线）

两个模块**不改变任何既有模块的端口**（避免 PINMISSING），端口名/位宽在此冻结。

**A. `openpif_dbg_csr`（`rtl/csr/openpif_dbg_csr.sv`）** — 调试模式 CSR 片

| 端口 | 宽 | 方向 | 语义 |
|---|---|---|---|
| `i_commit_valid/addr/op/wdata/rd_is_x0` | 1/12/2/64/1 | in | 与 `openpif_csr` 的 W1 提交口同形（phase 2 并联同一组信号） |
| `i_prv` | 2 | in | 当前特权（仅用于 `o_ebreak_en` 选 ebreakm/s/u） |
| `i_dbg_mode` | 1 | in | 处于 Debug Mode（halt FSM 排空后置位） |
| `i_dbg_entry` | 1 | in | 1 拍：本拍进入调试（ebreak/trigger/haltreq/step/resethaltreq） |
| `i_dbg_entry_cause` | 4 | in | 1/2/3/4/5（§19.1.9.1 CAUSE）、8=异步 halt（A-DBG-3；`dcsr.cause` 只有 3 bit ⇒ 8 记作 3）；0 禁止 |
| `i_dbg_entry_pc` | `VA_W` | in | **下一条指令地址** → `dpc`（bit0 清 0，bit1 保留） |
| `i_dbg_entry_prv` | 2 | in | 进入时特权 → `dcsr.prv`（2 收敛 3） |
| `i_mstatus` | 64 | in | 只取 MPRV/MPP 派生 `o_mem_prv`（不改写 mstatus） |
| `o_hit` | 1 | out | 地址属于 0x7B0–0x7B3 |
| `o_rdata` | 64 | out | 读值（`csrrw rd=x0` 时抑制为 0） |
| `o_illegal/o_ill_kind` | 1/3 | out | 非 Debug Mode 访问 → `ILL_PRIV`；无字段级非法 |
| `o_dcsr/o_dpc/o_dscratch0/o_dscratch1` | 64×4 | out | 状态导出（`o_dcsr` 含 xdebugver=4、nmip=0） |
| `o_ebreak_en` | 1 | out | 当前 `i_prv` 下 ebreak 进调试（ex_sys/core_top 在退役点用） |
| `o_prv/o_step/o_stepie/o_stopcount/o_mprven` | 2/1/1/1/1 | out | dcsr 字段导出 |
| `o_mem_prv` | 2 | out | 调试模式访存特权：`mprven & MPRV ? MPP : M` |

时序：提交写与 `openpif_csr` 相同（组合读、`clk` 正沿写）；`i_dbg_entry` 优先于
同拍提交写。**不写 mepc/mcause/mtval**——ebreak 进调试是异常的替代路径。

`dpc` 与 `mepc` 的关系（Debug 0.13.2 §4.1）：两者是**独立存储、互不同步**。
- ebreak 且 `dcsr.ebreakm=1`：进调试（本模块写 `dcsr.cause=1` 与 `dpc`），
  `mepc/mcause/mtval` **不变**；同一条 ebreak 在 `ebreakm=0` 时走 `i_trap_valid`
  通路写 `mepc/mcause=3`，`dpc` 不变——二者互斥，由 core_top 在退役点选择。
- trigger / haltreq / step / resethaltreq：只写 `dcsr.cause`（2/3/4/5）、`dcsr.prv`、
  `dpc`；`mepc` 保持上一次异常的值。
- 退出调试时从 `dpc` 重定向取指、按 `dcsr.prv` 恢复特权；`mepc` 仍只由
  trap/mret 语义驱动。
- 抽象 CSR 访问 `mepc` 走 `openpif_csr` 的既有提交口（不经本模块）；
  抽象访问 `dpc` 走本模块（Debug-only）。

**B. `openpif_dbg_pb`（`rtl/frontend/openpif_dbg_pb.sv`）** — PB/ITR 取指注入级

| 端口 | 宽 | 方向 | 语义 |
|---|---|---|---|
| `fe_valid/pc/inst/len/uop_cnt/ftq_id/pred/pred_taken/pred_target/exc_valid/exc_cause` | 同 `fetch_top.dec_*` | in | 正常 D1 流（phase 2 由 `u_fetch_top` 的 `dec_*` 接入） |
| `fe_loop_hit` | 1 | in | 同上（loop 命中旁路） |
| `i_dec_ready` / `i_dec_acc_num` | 1 / 3 | in | rename 握手（与 `fetch_top` 同口径） |
| `dec_*` / `loop_hit_o` | 同 `fetch_top.dec_*` | out | 交给 decode 的最终 D1 流（phase 2 原消费者接线不变） |
| `dbg_halted_i` | 1 | in | Debug Mode：正常流冻结，只允许注入交付 |
| `dbg_halt_req_i` | 1 | in | 异步 halt：丢弃已接收未交付的注入（1 拍 `pb_abort`） |
| `pb_start_i` / `pb_itr_i` | 1 / 1 | in | 打开窗口（postexec）；`itr=1` 为单条 ITR |
| `pb_end_i` | 1 | in | 退役侧结束窗口（ebreak 退休/异常）→ 透传 `pb_done` |
| `pb_vld_i` / `pb_insn_i` | 1 / 32 | in | DM 提供的 `progbuf[idx]` / ITR 指令 |
| `pb_addr_i` | `VA_W` | in | 该指令 PC = `PB_BASE + 4*idx`（ITR：`PB_BASE+4*15`） |
| `pb_ftq_id_i` | 3 | in | 注入条目的 ftq_id（调试期 FTQ 冻结，取常量即可） |
| `pb_idx_o` | 4 | out | 请求 DM 提供 `progbuf[idx]`；`4'hF` = ITR；自增饱和 `4'hE` |
| `pb_ready_o` / `pb_ack_o` | 1 / 1 | out | 可接收 / 已接收（1 拍，DM 据此推进） |
| `pb_done_o` / `pb_abort_o` / `pb_busy_o` | 1 / 1 / 1 | out | 窗口结束 / 注入被 halt 丢弃 / 窗口打开 |

时序：negde 给 `pb_vld`、posedge 锁存（`pb_ack`）；至多 1 条在飞（`pb_ready=0`
直到交付）。交付条件 = `i_dec_ready && i_dec_acc_num!=0`（被 rename 真正接收）。
注入条目的 `uop_cnt/pred` 由 `inst/len` 用 `fe_uop_count/fe_predecode_bits` 重算，
`pred_taken=0`、`exc=0`；**不访问 L1I/ITLB/MSHR/BPU，不写 ibuf**。

`PB_BASE = 64'h0000_0000_1F00_0000`（`openpif_csr_pkg`），只作 PC 归属、不访存。

---

## 7 官方 `debug` 例：现状、缺口与 patch 草案

### 7.1 用例做了什么（VERIFIED）

`OpenPif_DEBUG_PATTERN.s`（镜像主体）：`csrrsi mstatus,8` / `csrci mhcr,0x3` / `LOOP: c.j LOOP`。
`OpenPif_DEBUG_PATTERN.v`（BFM，SystemVerilog class `ext_debug`）走完：

1. `jtag_rst(10)` → `initDTM`（DTMCS version/abits）→ BYPASS/IDCODE 扫描；
2. 逐寄存器复位值断言（dmcontrol/dmstatus/hartinfo/hawindowsel/abstractcs/command/abstractauto/sbcs）；
3. `dmactive=1` → `haltreq=1` → 轮询 `haltsum0` → `dmstatus.anyhalted`；
4. abstract 写 `x8`（经 `data0/1`）→ ITR `csrw mepc,s0` → abstract 读 CSR `0x341` → 比对；
5. abstract 写 `mepc` → ITR `csrr s0,mepc` → abstract 读 `x8` 比对（期望 `0xA5A5A5A4`，低 32 位）；
6. ITR 做 `addiw/slli/li/div` 四连 → abstract 读 `x6`（64 bit）比对 `0x8000_0000_0000_0000`；
7. **PB 访存**：`progbuf0=lw x7,0(x6)`/`progbuf1=ebreak`（或 `sw`）→ abstract 写 `x6` → postexec
   启动 PB → abstract 读 `x7` → 比对 `0x12345678`（地址 `0x1F00_5000`）；
8. `resumereq` → 轮询 `anyresumeack` → **BFM 自己** `trigger_tb_pass_finish()` 写
   `run_case.report = "TEST PASS"` 并 `$finish`。

### 7.2 缺口清单（精确到"谁缺什么"）

| # | 缺口 | 归属 | 现状证据 |
|---|---|---|---|
| G-1 | 厂商 `tb.v` **不驱动 JTAG**（TDI tie 0、`debug_stim` 注释掉），且用 `run_case.report` 判 PASS | **TB 侧**（`verification/tb/vendor/**` patch P7-1/P7-3） | `vendor_tb/logical/tb/tb.v:354,374` |
| G-2 | 我们的 `tb_vendor_core.sv` 没有 JTAG 引脚、DUT 是 `openpif_core_top`（无调试口），且 PASS 判据是"退休 magic" | **TB 侧**（P7-1/P7-2/P7-3） | `verification/tb/vendor/tb_vendor_core.sv:196-206` |
| G-3 | core 无 halt/dcsr/dpc/抽象寄存器/PB 注入 | **RTL 侧**（P7-4..P7-9） | §6.1 |
| G-4 | PB 访存地址 `0x1F00_5000` 不在我们 TB 的 RAM 窗口（`DRAM_BASE=0x8000_0000`，16 MB），也非 PMA 可写区 | **TB 侧**（P7-2b：给 RAM 加一段 `0x1F00_0000` 别名或用 `+pb_mem_base` plusarg 重定位） | `verification/tb/vendor/tb_vendor_core.sv:47-49`、`vendor_axi_ram.sv` |
| G-5 | `mhcr`（`csrci mhcr`）与 `csrsi mstatus` 在用例开头执行，本核已支持（17 例 PASS 含 mhcr） | 已闭合 | — |
| G-6 | BFM 的 PASS 语义（`run_case.report`）与我们 TB 的 PASS（退休 magic）互斥 | **TB 侧**（P7-3：`+dbg_bfm_pass` 模式，BFM 写文件后 TB 采信） | 同 G-1 |

> **口径**：G-3 属"RTL 缺项"，不是 TB 能糊过去的；G-1/G-2/G-4/G-6 属"TB 侧适配点"。
> 在 G-3 闭合前，把 `debug` 从 `n/a` 改成"可跑"只会把 n/a 变成 FAIL（BFM 在
> `haltsum0` 轮询 30 轮后 `tb_fatal`），**不是**我们的目标。
>
> **状态（phase 2 步骤 2，`feat/dbg4`）：全部闭合，`debug` 例已转 PASS。**
> G-3 由 `feat/dbg3` 闭合（core 的 halt/resume FSM、dcsr/dpc、GPR 抽象访问、PB 注入）；
> G-1/G-2/G-4/G-6 在本步闭合。与 §7.3 草案的三处实现差异：
> (a) **不自带厂商 `JTAG_DRV.vh`**：TAP 状态机与 DMI 访问从
> `verification/tb/unit/debug/tb_openpif_debug.sv` 裁出、内联在 `tb_vendor_core.sv`（厂商 BFM 绑定的
> `tb.x_soc.*` 层次名在本 TB 不存在）；
> (b) **判据 = `dbg_pass`**（47 条具名检查，见 §8.1.4），不是"读回 BFM 写的
> `run_case.report`"——本仓 TB 自己写该文件，`TEST PASS/FAIL` 语义不变；
> (c) **PB 访存窗口 = `0x1F00_5000` 起 4 KB 页**（不是 `0x1F00_0000`）：DM 的 progbuf
> `lw/sw` 用的就是这个地址；`+dbg_pb_mem` 打开，其余 18 例的地址译码逐字节不变。

### 7.3 patch 草案：`verification/tb/vendor/**`（**已实施：`feat/dbg4`，与草案的差异见 §7.2 状态段**）

> 下面保留草案原文作为对照；实际落地在 `verification/tb/vendor/tb_vendor_core.sv` 的
> 「调试序列」段 + `vendor_axi_ram.sv` 的 `pbmem` 窗口 + `utils/run_vendor_tb.sh`
> 的 `CASE_ARGS[debug]`（`+dbg_case=1 +dbg_pb_mem=1`）。P7-4 的"新文件
> `verification/tb/vendor/dbg_jtag_bfm.sv`"没有创建：驱动以 task 形式内联在 TB 里，省掉跨文件
> 的引脚/时钟接线。

**P7-1** `verification/tb/vendor/tb_vendor_core.sv`（DUT 例化处 `:196-206`）

```diff
-  openpif_core_top #(.BOOT_PC_DFLT(64'd0)) u_dut (
+  // debug 例：把调试壳与核并排例化（壳不改变核端口），核的 dbg 桩由 DM 驱动
+  logic jtag_tclk, jtag_tms, jtag_tdi, jtag_tdo, jtag_trst_n;
+  logic dbg_halt_req, dbg_resume_req;
+  openpif_dbg_top u_dbg (
+      .tclk(jtag_tclk), .trst_n(jtag_trst_n), .tms(jtag_tms), .tdi(jtag_tdi), .tdo(jtag_tdo),
+      .clk(clk), .rst_n(rst_n),
+      /* 其余 hook 见数据库 mas_debug.md §6；未接的按 0/1 tie 并保留 o_hart_unmatched 计数 */
+      ...);
   openpif_core_top #(.BOOT_PC_DFLT(64'd0)) u_dut (
       ...
-      .dbg_req_i         (1'b0),
-      .dbg_halt_i        (1'b0),
+      .dbg_req_i         (dbg_req_w),
+      .dbg_halt_i        (dbg_halt_w),
```

**P7-2** 同一文件（`:47-49` 附近）给 RAM 增加 PB 访存窗口
```diff
+  // 厂商 debug 例的 PB 访存地址（OpenPif_DEBUG_PATTERN.v：0x1F00_5000）
+  // 低 4 KB 别名到 RAM 的同一张 mem，仅 debug 例使用（+dbg_pb_mem=1 开关）
+  logic [39:0] ram_addr_eff;
+  assign ram_addr_eff = dbg_pb_mem ? {ram_addr[39:12] | 40'h0, ram_addr[11:0]} : ram_addr;
```
（实现上更简单：把 `vendor_axi_ram` 的地址比较改成 `addr[39:12] == base[39:12] || addr[39:12] == 40'h1F005`；
按 4 KB 页比较，只要低 12 bit 命中即可。）

**P7-3** 同一文件（结果判定处）：把 BFM 的 PASS/FAIL 纳入判据
```diff
+  // BFM 走的是厂商 tb.v 的 run_case.report 协议；debug 例不在退休流里出 magic
+  initial begin
+    if ($test$plusargs("dbg_bfm_pass")) begin
+      wait (bfm_done);                       // OpenPif_DEBUG_PATTERN 的 finish 前拉高
+      done = 1'b1; pass = bfm_pass; reason = bfm_pass ? "BFM TEST PASS" : "BFM TEST FAIL";
+    end
+  end
```

**P7-4** 新增 `verification/tb/vendor/dbg_jtag_bfm.sv`（仓内自写，不 copy 厂商 `JTAG_DRV.vh`）：
按 §3.2 的时序提供 `jtag_rst/write_ir/shift_dr` + `dmi_read/dmi_write`，再按 §7.1 的 8 步复现
用例（`verification/tb/unit/debug/tb_openpif_debug.sv` 已经是这份驱动的原型，可直接裁剪复用）。
若坚持用厂商 `JTAG_DRV.vh`，需要重定义它绑定的层次名（`:23-30`、`:38-48`）：
`jtag_tclk→jtag_tclk`、`jtag_trst_b→jtag_trst_n`、`jtag_tdi/tms_i/tdo`、`core0_cpu_retire_pc`、
`mstatus`，并例化 `OpenPif_DEBUG_PATTERN`（**它引用的 `tb.x_soc...` 层次名不存在于我们的 TB**）。

### 7.4 patch 草案：core 侧（**未改，交主会话解冻后应用**）

| # | 文件:行 | 改动 | 必需性 |
|---|---|---|---|
| P7-5 | `rtl/csr/pkg/openpif_csr_pkg.sv`（CSR 常量表） + `rtl/csr/openpif_csr.sv`（读/写/合法性三处 `unique case`） | 新增 `dcsr(0x7B0)/dpc(0x7B1)/dscratch0(0x7B2)/dscratch1(0x7B3)`；`dcsr`：`xdebugver[31:28]=4`、`ebreakm[15]`、`step[2]`、`prv[1:0]`、`cause[8:6]`（UM 图 19.16） | **已完成（phase 2 第一步，`feat/dbg2`）**：`openpif_dbg_csr` 已并入 `openpif_csr`（端口 + `u_dbg_csr` 并联提交口 + 三处判决 + Debug Mode 屏蔽中断），`verification/tb/unit/csr` 全绿（tb_csr 929 checks）。core_top 只做常量关断，halt FSM 等见 §7.5 A.7 |
| P7-6 | `rtl/core/openpif_core_top.sv:126-127`（端口）+ 新增内部逻辑 | 新增 `dbg_halt_req_i/dbg_resume_i` 之外，把 §6 的 hook 全部引到 core_top 端口；`halted_o` 改为"调试 halted"（现为 `trap_sleep`，`:3652`） | **必需**（phase 2；端口清单见 §7.5 B） |
| P7-7 | `rtl/frontend/openpif_fetch_top.sv` / `fetch_pipe.sv` | 新增 `i_dbg_halted`（暂停取指）+ `i_dbg_pb_vld/i_dbg_pb_insn/o_dbg_pb_idx`：halted 期间 `f_insn = pb_insn`、`pc = PB_BASE + 4*idx`；命中 `ebreak` 或 ITR 退休 → `o_pb_done` | **phase 1 已交付**：`rtl/frontend/openpif_dbg_pb.sv`（D1 注入级，152 checks，不访存/无 BPU 副作用）；phase 2 在 core_top 里插在 `fetch_top.dec_*` 与 decode 之间（§7.5 C） |
| P7-8 | `rtl/rename/openpif_rename_top.sv` + `rtl/core/openpif_rob.sv` | halt 时排空并冻结 rename/ROB；resume 时用 `dpc` 重定向（复用 `mret` 的 flush 通路） | **必需**（phase 2；与 `GhrSpecBug` 的 `rtl/rename/**` 改动同一文件域，需串行） |
| P7-9 | `rtl/core/openpif_core_top.sv`（新增 32×64 影子寄存器组） | 架构 GPR 读：用已有的 `retire_valid_o/retire_rd_o/retire_wdata_o` 维护 32 项影子 → `dbg_gpr_rdata`；架构 GPR 写：**必须走注入**（把写做成一条隐式 `addi rd,x0,imm` 进 PB 窗口），不要直接改影子（会与 RAT/PRF 不一致） | **必需**（phase 2；抽象 GPR 读写） |
| P7-10 | `rtl/csr/openpif_trap.sv:52` | `i_dbg_req` 现只做 WFI 唤醒；保持不动（halt 走 P7-6/P7-8） | 无需改 |

> **澄清（phase 1 之后）**：P7-5/P7-7 的"core 侧计算部件"已在本单交付为可独立验证的
> 模块（`openpif_dbg_csr` / `openpif_dbg_pb`），但**尚未接线**；剩下的 P7-6/P7-8/P7-9
> 与两者的接线统一在 phase 2 做（最小改动集见 §7.5）。core_top 本单**一字未动**
> （`git -C wt/dbg-core status --porcelain rtl` 只有 csr/frontend 的新增与 pkg 增量）。

### 7.5 phase 2 最小改动集（core 接线清单）

> 前置：`I-70`（`GhrSpecBug` 的 BPU/rename 检查点回滚）合入 main 后，再在
> `rtl/core/openpif_core_top.sv` + `rtl/rename/**` + `rtl/core/openpif_rob.sv` 上做。
> 改动全部是"接线 + 端口"，不引入新算法。
>
> **进度（2026-11-25，`feat/dbg2`）**：A 已完成（CSR 侧并入 + 单测），B–E 未做；
> core_top 只做了"常量关断"级接线（见 A.6），halt/resume FSM、PB 注入、
> rename/ROB 冻结、GPR 影子全部留到下一单（清单见 A.7）。
>
> **进度（2026-11-25，`feat/dbg3`，phase 2 步骤 1）**：**B–E 全部落地**，as-built 与
> 口径修正见下面 B/E 两节与 §8.1.3。三条与草案不同、但更强的选择：
>
> 1. **不需要"等 ROB 排空"**：halt 采信点与中断完全同一处（退休边界
>    `retire_commit_num != 0`，或机器本就空 `rob_count == 0`），采信当拍发一条
>    `kind=FULL` 全截断广播（`flush_ctrl` 新增 `dbg_valid_i/tag_i/pc_i`，最高优先），
>    把在飞项清成"从未执行"，流水下次从 `dpc` 重启。`dpc` 直接取 `ret_next_pc`
>    （= ROB 的中断 epc 口径：本拍提交后最老未退休项的 PC；全提交完时取
>    dispatch/redirect/pcgen 回落）。于是 `DRAIN` 只有 1 拍，且与异常/中断的精确
>    重启逐条同构 —— 未退休指令的 store/CSR/异常本来只在退休点写，清掉不丢状态。
> 2. **GPR 抽象访问不新增 PRF/RAT 口**（原 E 节的"32×64 退休影子"作废）：
>    `retire_wdata_o` 在综合视图里恒 0（只有 `ifndef SYNTHESIS` 的 trace 影子有值），
>    拿它维护影子等于综合后功能缺失。改为 **PB 微序列**：读 = 注入一条
>    `csrw dscratch0, xN` 后从 `o_dscratch0` 读回；写 = `lui+addi`（值等于
>    sext32(w[31:0]) 时 2 条）或 10 条 64 bit 构造（`lui/addi/slli32/srli32/
>    csrrw(ds1)/lui/addi/slli32/csrrs(ds1,x0)/csrrw(rd,ds1,x0)`），由**真实流水
>    执行后退休**（RAT/PRF 一致，与 store/load 同路径）。代价：`dscratch0`
>    （GPR 读）与 `dscratch1`（64 bit GPR 写）被覆盖 —— 两者都是 `hartinfo.
>    nscratch=2` 声明的调试器 scratch（A-DBG-9）。
> 3. **FTQ 冻结用"停 alloc"而不是改 rename 账目**：`ftq_alloc_valid/ready` 在前端
>    冻结期门控为 0（`f1_hold`），halt 的全截断把窗口清空 ⇒ 注入条目带 `ftq_id=0`
>    只让 `cnt[0]` 进/出 ROB 各加减一次，`sum(cnt)==0 ⇔ ROB 空`（I-184 断言）逐拍
>    成立；resume 的全截断再清一次。`verification/tb/unit/rename`（983 checks）零改动全绿。

**A. CSR 片并入 `rtl/csr/openpif_csr.sv`**（P7-5 收尾）— **已完成**

1. **端口**（已加，`rtl/csr/openpif_csr.sv:80-89 / 137-150`）：输入 `i_dbg_mode`、
   `i_dbg_entry`、`i_dbg_entry_cause[3:0]`、`i_dbg_entry_pc[VA_W-1:0]`、
   `i_dbg_entry_prv[1:0]`、`i_mstatus[63:0]`；输出 `o_dcsr/o_dpc/o_dscratch0/o_dscratch1/
   o_ebreak_en/o_dbg_prv/o_dbg_step/o_dbg_stepie/o_dbg_stopcount/o_dbg_mprven/o_dbg_mem_prv`。
   端口**不带默认值**（DC 的 SV parser 报 VER-721，见 `spec/design/rtl_coding_constraints.md`），
   因此宿主必须显式驱动（core_top 已接）。
2. **例化**：`openpif_dbg_csr u_dbg_csr`，同一个提交口（`i_commit_*`/`i_prv`）并联；片内部
   自己持 `dcsr/dpc/dscratch0-1` 存储与"是否 Debug Mode"的合法性判决。
3. **三处并入**：`f_csr_exists()` 增 0x7B0–0x7B3；读 `unique case` 增 4 条
   （`rdata_c = u_dbg_rdata`，地址不重叠）；合法性 `if (u_dbg_hit)` **先于** `ILL_UNIMPL`
   与通用 M-only 特权分支；`wr_en` 增 `&& !u_dbg_hit`（片的写自己生效，主模块写 case 不碰它们）。
   `o_csr_hit` 增 `|| u_dbg_hit`（防御性：即使将来把 4 个地址从 `f_csr_exists` 摘掉也仍认领）。
4. **中断仲裁**：`if (i_dbg_mode)` → `o_irq_valid=0`、`o_irq_code=0`、`o_irq_to_s=0`；
   `o_irq_pending` **保留**（挂起位仍如实上报）。`dcsr.stepie` 的单步屏蔽仍在 core_top
   （`o_dbg_step & ~o_dbg_stepie`），不在本模块做。
5. **`i_dbg_entry` 不走 `i_trap_valid`**：片在进入拍只写 `dcsr.cause/prv` 与 `dpc`，
   **不**写 `mepc/mcause/mtval`（UT 已断言）；`o_ebreak_en && trap_cause==EXC_BREAKPOINT`
   的转换属 core_top/trap 判决处，`openpif_trap.sv` 不改（P7-10）。
6. **core_top 只做常量关断**（`rtl/core/openpif_core_top.sv` 的 `u_csr` 例化处）：
   `i_dbg_mode/i_dbg_entry/i_dbg_entry_cause/i_dbg_entry_pc/i_dbg_entry_prv` 接常量
   （`1'b0`/`4'd0`/`'0`/`2'd0`）、`i_mstatus` 接已有的 `csr_mstatus`（只派生 `o_dbg_mem_prv`，
   无组合环）；11 个导出接 `csr_dbg_*` 线并进第 17 节的 `unused_bits10` 汇聚。
   ⇒ core_top 行为与 phase 1 **逐拍一致**（`dcsr` 复位值也使这些导出恒为"未进入调试"态），
   Verilator lint 保持 `warnings=12`（无 PINCONNECTEMPTY/PINMISSING 新增）。
7. **剩余接线（下一单，按依赖顺序）**：

   | 位置 | 还需要什么 |
   |---|---|
   | `core_top` | ① `dbg` FSM（`RUN → DRAIN → HALTED → RESUME`）：halt 请求进 `front_stall` + 排空判据 → 拉 `i_dbg_mode` 并在同一拍给 `i_dbg_entry`（cause=3、pc=`pc_q`、prv=`trap_prv`）；resume 用 `o_dpc/o_dbg_prv` 走 `mret` 的 flush 重定向。② `i_pmu_stop` 由 `1'b0` 改接 `o_dbg_stopcount`（`dcsr.stopcount`）。③ `csr_irq_take` 增门控 `o_dbg_step & ~o_dbg_stepie`（单步期间屏蔽中断）。④ 抽象访问/`dbg_*` 端口（B 节表）与 `halted_o` 改为"调试 halted"。⑤ `o_dbg_mprven/o_dbg_mem_prv` 接 LSU 的调试访存特权。⑥ 第 17 节的 `csr_dbg_*` 从 `unused_bits10` 摘出改接真实消费者。 |
   | `rtl/rename/**` + `rtl/core/openpif_rob.sv` | `i_dbg_freeze`：halt 后不接新 lane、不推进 retire、ROB 头保持；resume 用 `dpc` 重定向（D 节）。**必须与 `GhrSpecBug` 的同文件改动串行。** |
   | `rtl/frontend/openpif_dbg_pb.sv` 接线 | 把 `u_fetch_top` 的 `dec_*` 改名 `fe_*_raw`，插 `u_dbg_pb`（C 节）；`pb_start_i` 来自 DM 的 postexec，`pb_end_i` 来自退役侧 `ebreak`/异常。 |
   | `core_top`（GPR 影子） | `dbg_gpr_q[32]` + 抽象写走 PB 注入（E 节）。 |
   | `verification/tb/vendor/**` | P7-1..P7-4：`CASES_NA` 去掉 `debug`；TB 需按厂商 `tb.v` 的 BFM 时序驱动 JTAG（当前 TB 不驱 JTAG，PASS 全靠 BFM 自报）——即 phase 2 的验收点是把 `debug` 从 n/a 变成真 PASS。 |

**B. `core_top` 端口（P7-6）** — 与 `openpif_dbg_top` 的 §6 hook 一一对应：

| core_top 端口 | 宽 | 方向 | 来源/去向 |
|---|---|---|---|
| `dbg_halt_req_i` | 1 | in | `o_hart_halt_req`（电平） |
| `dbg_resume_req_i` | 1 | in | `o_hart_resume_req`（脉冲） |
| `dbg_resethaltreq_i` | 1 | in | `o_hart_resethaltreq` |
| `dbg_step_i` | 1 | in | `o_hart_step`（与 `dcsr.step` 同源，可省） |
| `dbg_reg_vld_i/wr_i/is_csr_i/addr_i[15:0]/wdata_i[63:0]/size_i[1:0]` | — | in | `o_hart_reg_*` → 抽象访问 |
| `dbg_reg_rsp_vld_o/err_o/rdata_o[63:0]` | — | out | `i_hart_reg_rsp_*` |
| `dbg_pb_vld_i/insn_i[31:0]/itr_i` | — | in | DM 的 `i_hart_pb_*`（postexec 窗口提供的 `progbuf[idx]`） |
| `dbg_pb_idx_o[3:0]/done_o/err_o` | — | out | DM 的 `o_hart_pb_*`（core 请求 idx、报窗口结束/异常） |
| `dbg_halted_o` | 1 | out | `i_hart_halted`（= 调试 halted，**替换现 `halted_o=trap_sleep`**，`:3652`） |
| `dbg_mode_o` | 1 | out | `i_hart_dbg_mode` |
| `dbg_halt_cause_o[3:0]` | 4 | out | `i_hart_halt_cause` = `dcsr.cause` |
| `dbg_dpc_o[63:0]` | 64 | out | `i_hart_dpc`（= `u_dbg_csr.o_dpc`） |
| `dbg_dcsr_prv_o[1:0]` / `dbg_dcsr_step_o` | 2/1 | out | `i_hart_dcsr_prv/step` |

> 方向口径：上表 **B 段按 `openpif_core_top` 自己的视角命名**（草案里 `dbg_pb_idx_i`/
> `dbg_pb_vld_o` 是 DM 侧的名字，接进核里方向相反）。as-built 的 `dbg_pb_*` 方向：
> core **输出** `idx/done/err`、**输入** `vld/insn/itr`。
>
> as-built 实现（`feat/dbg3`）与草案的两点差异：①"排空"不用等，采信当拍发
> `kind=FULL` 全截断广播把在飞项清成"从未执行"、`dpc = ret_next_pc`（见 §7.5 进度段
> 与 §8.1.3）；②`dcsr.step` 的判定取 `dbg_step_i | csr_dbg_step`（两者在真实系统同源，
> 取或以免集成方漏接回环）。`dcsr.prv` 的恢复是**隐式**的：进/出调试都不改 `trap_prv`
> （调试进入不是异常），所以 resume 后特权自然等于进入时的特权；只有"调试器改写过
> dcsr.prv"这种情形需要显式恢复（UNKNOWN U-DBG-6）。

内部新增 `dbg` FSM（`DBG_RUN → DBG_DRAIN → DBG_HALTED → DBG_RESUME`，另有单步的
`DBG_STEP0/1`）：
`dbg_halt_req_i` → 并入 `front_stall` + 判 `drain_ok && !f_valid && !id_valid && !ex_valid &&
!mem_busy && MSHR/WBUF 静默` → 拉 `i_dbg_mode` 并在同一拍给 `u_dbg_csr` 一个
`i_dbg_entry`（cause=3、pc=`pc_q`、prv=`trap_prv`）；`dbg_resume_req_i` → 用
`o_dbg_prv`/`o_dpc` 走 `mret` 的 flush 通路重定向（`trap_redirect_valid/pc` 或
`fe_redirect_*` 二选一，优先复用 `trap_redirect_*`）；`dbg_step_i` 与 resume 组合成
"执行 1 条后重新 halt（cause=4）"，且 `dcsr.stepie=0`（复位值）时单步期间屏蔽中断：
core_top 用 `o_dbg_step & ~o_dbg_stepie` 门控 `csr_irq_take`（spec/debug.md §5.2）。

**C. 注入级接入（P7-7 收尾）**：把 `u_fetch_top` 的 `dec_*` 输出改名为 `fe_*_raw`，
例化 `openpif_dbg_pb u_dbg_pb`，其 `dec_*` 接原 decode 消费者；`fe_loop_hit →
loop_hit`。`i_dec_ready/i_dec_acc_num` 接原 rename 握手。`pb_start_i` 由 DM 的
postexec 触发（`openpif_dm.sv` 已有 `o_hart_pb_vld/insn/itr`），`pb_end_i` 由
退役侧 `ebreak`（`trap_cause==EXC_BREAKPOINT && dbg_mode`）或异常给 1 拍。
`pb_ftq_id_i` 在调试期取常量（FTQ 冻结，见 D）。**不要**改 `fetch_pipe.sv`：
注入发生在 ibuf 之后（D1），不改取指流水。

**D. rename/rob 排空与冻结（P7-8）**：`rtl/rename/openpif_rename_top.sv` 与
`rtl/core/openpif_rob.sv` 增加 `i_dbg_freeze`（halt 后不再接收新 lane、不推进 retire、
ROB 头保持不变）；resume 时用 `dpc` 重定向。FTQ 在调试期停 alloc/release（`freeze`），
否则注入条目的 `ftq_id` 会与真实窗口错位。**与 `GhrSpecBug` 的同文件改动必须串行**。

**E. 架构 GPR 抽象访问（P7-9）— as-built 改为纯 PB 微序列**：**不建 32×64 影子**。
理由：`retire_wdata_o` 只在 `ifndef SYNTHESIS` 的 trace 影子里有值（综合视图恒 0），
影子方案在综合后功能缺失；加 PRF/RAT 读写口又会进关键路径。as-built：
- **读**（`!wr && !is_csr`）：注入 1 条 `csrrw x0, dscratch0, xN`，退役后 2 拍从
  `u_dbg_csr.o_dscratch0` 读回；`x0` 读恒 0（直接回执）。
- **写**：把常量构到目标寄存器里，按 `aarsize` 先**符号扩展**到 XLEN，再选路径：
  - 短路径（值 == `sext32(w[31:0])`）：`lui rd, hi20` + `addi rd, rd, lo12`
    （`hi20 = (imm32 + 0x800) >> 12`，否则 lo12 的符号位会差 0x1000）；
  - 长路径（任意 64 bit，用 `dscratch1` 当暂存，10 条）：
    `lui/addi/slli32/srli32` 造 `zext(lo32)` → `csrrw x0, ds1, rd` →
    `lui/addi/slli32` 造 `hi32<<32` → `csrrs x0, ds1, rd`（ds1 = 全值）→
    `csrrw rd, ds1, x0`（rd = 全值，ds1 清 0）。
  每条都由真实流水执行后退休 ⇒ RAT/PRF 一致（与 store/load 同路径），无需任何影子。
- **CSR**（`is_csr`）：读 = 在 `u_csr` 的提交口上打一拍 `valid+op=NOP` 的纯读探针
  （`o_rdata/o_illegal` 同拍有效），写 = `op=CSR_RW`；`pmp_csr_*`/`sysmap` 同源插同一
  探针（PMP/PMA CSR 的抽象访问也要被认领）。1 拍后回执。
- 回执时序：CSR/x0 = 1 拍；GPR 读 1 条 + GPR 写 2/10 条 = 由退役决定（DM 侧
  `CMD_TIMEOUT=1024` 覆盖得住，实测 64 bit 写约 200 拍）。

**F. 不改**：`rtl/csr/openpif_trap.sv`（P7-10）、`rtl/frontend/openpif_fetch_pipe.sv`、
`rtl/frontend/openpif_pc_gen.sv`、`rtl/debug/**`（DM 侧已完成）。

> **phase 1 时这 6 条全部未做**（`rtl/frontend|l2|lsu|rename|issue|decode|fpu|mmu` 与
> `verification/tb/vendor/**` 属只出 patch 草案的冻结域；core_top 单独改无法形成可运行的 halt/PB 通路）。
> **phase 2 第一步（`feat/dbg2`）只收口了 A**：CSR 侧并入 + 6 个单元 TB 全绿 + core_top 的
> 常量关断（行为零变化、lint 不新增）。B–E 仍未做，因为单独任何一条都不产生可观测的
> `debug` 例进展；完整验收点写在 A.7 的清单里。

---

## 8 验证（as-built）

### 8.1 单元 TB：`verification/tb/unit/debug/tb_openpif_debug.sv` + `run.sh`

驱动方式与厂商 BFM **逐拍一致**（tclk 下降沿驱动 TMS/TDI、上升沿采 TDO、IR 5 bit LSB 先出、
DMI 44 bit、每次访问"提交扫描 + NOP 轮询"）。hart 侧挂 `openpif_dbg_hart_model.sv`
（迷你 ISA + 3 拍排空），使 DM 的每个 hook 都有真实对端。

| # | 覆盖 | 判据 |
|---|---|---|
| T1 | DTMCS | version=1、abits=10、idle=0、dmistat=0 |
| T2 | IDCODE | `0x1C92_06DB` |
| T3 | BYPASS | 32 bit 扫描回 0 |
| T4 | DM 复位值逐字段 | version=2 / anyhalted=0 / hasresethaltreq=1 / hartinfo{nscratch=2,dataaccess=0,datasize=0,dataaddr=0} / hawindowsel=0 / abstractcs{progbufsize=2,datacount=2,busy=0,cmderr=0} / command=0 / abstractauto=0 / sbcs=0 / compid |
| T5 | 未实现地址 | `0x3f`、`0x1e` 读 0 且不报错 |
| T6 | halt | `dmactive` 后仍 running → `haltreq` → `haltsum0[0]=1`、any/allhalted=1、`haltreq` 自清、`halt_cause=3` |
| T7 | 抽象 GPR/CSR | `x8=0xDEADBEEF_1234_5678` 写读一致；`mepc` 写读一致；`aarpostincrement` 不报错 |
| T8 | 错误路径 | FPR→`cmderr=2`；不存在 CSR→`cmderr=3`；`aarsize=4`→`cmderr=2`；W1C 清零 |
| T9 | ITR | `addi x5,x0,7` → x5=7、`cmderr=0` |
| T10 | PB + postexec | `addi x6,x0,0x11` + `ebreak` → x6=0x11 |
| T11 | step 透传 | 写 `dcsr.step=1` → `o_hart_step=1`；清零 → 0 |
| T12 | ITR div 序列（用例同款） | x6=`0x8000_0000_0000_0000` |
| T13 | PB 访存（`sw`/`lw` + ebreak，用例同序） | store 地址/数据 = `0x1F00_5000`/`0x1234_5678`；load 回读一致 |
| T14 | `customcmd` pc sample | `data0/1` = `dpc` 低/高 32；`customcs.coredbginfo=3` |
| T15 | `dmactive=0` | `haltsum0=0`、anyhalted=0 |
| T16 | resume | `anyresumeack=1`、hart 撤 halted、`dbg_req` 不常高 |
| T17 | `trst_n` 域隔离 | 复位后 IR 缺省 = IDCODE（TAP 16 态复位正确）；`progbuf0` 保持（**DM 未被复位**）；DM 仍可访问 |

**结果**：`RESULT: ALL PASS`，`PASS 65, FAIL 0`。
**负向自检**：`bash verification/tb/unit/debug/run.sh --negative`（把 DTMCS.version 的期望改成 2）→
`PASS 64, FAIL 1 -> negative self-check OK`（证明判据不是恒真）。

### 8.1.1 phase 1 新增单元 TB（`feat/dbg-core`）

| TB | 命令 | 结果 | 覆盖要点 |
|---|---|---|---|
| `verification/tb/unit/csr/tb_dbg_csr.sv` | `bash verification/tb/unit/csr/run.sh tb_dbg_csr` | **PASS 75, FAIL 0** | 复位值（dcsr=0x4000_0000/prv=0）、0x7B0–0x7B3 认领且 0x7B4 不认领、非 Debug Mode 读写 M/S/U 全非法且状态不变、dcsr 可写掩码（xdebugver/nmip 只读）、prv WARL 2→3、cause 可写、ebreakm/s/u 选择、csrrs/csrrc/csrrw-rd=x0、dpc bit0=0&bit1 保留、dscratch 全宽、进入事件 cause 1..5/8(异步→3) + prv/dpc 写入 + 同拍写冲突时进入优先、`o_mem_prv`（mprven&MPRV→MPP） |
| `verification/tb/unit/frontend/tb_dbg_pb.sv` | `bash verification/tb/unit/frontend/run.sh tb_dbg_pb` | **PASS 152, FAIL 0** | 非调试透传（逐字段）、halt 冻结正常流、单条注入 PC/len/uop/pred/ftq、注入流 PC=PB_BASE+4*idx、idx 饱和 4'hE、ITR（idx=4'hF 且只收一条）、反压保持 pending、halt 请求 1 拍 abort 且不交付、退出调试丢弃 pending 并立即恢复透传、注入优先于正常流/重定向预测（其余 lane 全 0，target 不泄漏）、复位清状态 |

三套单元回归合计：`verification/tb/unit/csr`（tb_csr 816 + tb_dbg_csr 75 + trap 50 + pmp 52 +
sfence 25 = 1018 checks）、`verification/tb/unit/frontend`（18 个 TB，含新 tb_dbg_pb 152）、
`verification/tb/unit/debug`（65 checks）全部 `FAIL 0`。全树 lint 仍为 `errors=1 warnings=12`
（12 条全部落在既有文件，两个新模块 0 条）。

### 8.1.2 phase 2 第一步（`feat/dbg2`）：调试 CSR 并入 `openpif_csr`

改动面：`rtl/csr/openpif_csr.sv`（端口 + `u_dbg_csr` 例化 + 三处判决 + 中断屏蔽）、
`rtl/csr/openpif_dbg_csr.sv`（两条 UNUSEDSIGNAL 就地收口）、
`rtl/core/openpif_core_top.sv`（`u_csr` 的 6 个新输入显式驱动 = 常量关断 + `i_mstatus`；
11 个新输出进 `unused_bits10`）、`verification/tb/unit/csr/{run.sh,tb_csr.sv}`。

| 检查 | 命令 | 结果 |
|---|---|---|
| CSR 单元 TB | `bash verification/tb/unit/csr/run.sh` | **`tb_csr: PASS 929, FAIL 0`**（新增 113 checks：dcsr/dpc/dscratch0-1 复位值、4 笔认领 + 0x7B4 `ILL_UNIMPL`、非调试模式 M/S/U 读写全 `ILL_PRIV` 且状态不变、dcsr 写掩码 / prv WARL 2→3 / cause 可写、csrrs/csrrc 合并、csrrw rd=x0 读抑制、dpc bit0=0&bit1 可写、dscratch 全宽、进入调试 cause 1/2/4/5/8→3 + prv/dpc 写入 + 同拍提交写让位 + 不写 mepc/mcause、`o_ebreak_en`/`o_dbg_mem_prv` 导出、Debug Mode 屏蔽中断且 pending 保留）；`tb_dbg_csr 75 / tb_trap 50 / tb_pmp 52 / tb_sfence 25` 全 `FAIL 0`（合计 **1131 checks**） |
| 全树 Verilator lint | `bash utils/rtl_lint.sh` | `files=254 errors=1 warnings=12 rc=1` —— 与基线**逐条相同**。并入后 `openpif_dbg_csr` 首次被 `core_top` 实例化，暴露 2 条 UNUSEDSIGNAL（`i_dbg_entry_pc[0]`、`dcsr_wval[63:16]`），已在片内消掉（entry pc 用整向量再 `& ~64'd1`；`dcsr_wval` 收窄为 16 bit），因此**无新增** |
| 全树 VCS 编译 | `bash utils/vcs_compile.sh`（<EDA_NODE> job 472833） | **`rc=0`、`Error-=0`、`WARNCHECK=PASS fatal=0 suspicious=12 allowed=0 errors=0`**；filelist 211 个 rtl 文件（含 `rtl/csr/openpif_dbg_csr.sv`） |
| CoreMark i10（Verilator 真核） | `bash utils/run_coremark.sh --dut rtl --iters 10 --allow-dirty` | **`cycles=1,836,547 retired=2,992,052 score=5.4450 crc_ok=True`** —— 与基线**逐位相同**（csr 片只加常量关断的组合逻辑，不在取指/执行关键路径） |
| 参考 TB 全量例（VCS @ <EDA_NODE>） | `bash utils/run_vendor_tb.sh`（job 472834，280 s） | **`PASS=18 FAIL=0 BLOCKED=0 n/a=1`**，唯一 n/a 仍是 `debug`；逐例与基线一致、零回退（详见 §8.3） |

### 8.1.3 phase 2 第二步（`feat/dbg3`）：core 侧 halt/resume/PB/GPR 全接线

改动面（**不碰** `rtl/rename/**`、`rtl/core/openpif_rob.sv`、`rtl/frontend/openpif_fetch_pipe.sv`、
`rtl/csr/openpif_trap.sv`、`rtl/debug/**`）：

| 文件 | 改动 |
|---|---|
| `rtl/core/openpif_core_top.sv` | 新增 §7.5 B 的 25 个调试端口（无默认值）；`DBG_RUN/DRAIN/HALTED/RESUME/STEP0/STEP1` FSM；抽象访问 + PB 微序列；`fe_dec_*_raw → u_dbg_pb → dec_*`；`halted_o=dbg_mode_q`；`i_pmu_stop=stopcount&dbg_mode`；`u_csr.i_dbg_*` 全接、11 个导出接真实消费者；`u_trap` 的 exc/irq/ebreak 在调试重定向拍门控；`u_retire.irq_valid_i` 加 `stepie` 门控；`csr_commit_*`/`pmp_csr_*` 插调试探针；新增 4 条常开断言（采信点 / dpc / 调试期隔离 / GPR 走注入） |
| `rtl/core/openpif_flush_ctrl.sv` | 新增 `dbg_valid_i/dbg_tag_i/dbg_pc_i`，放在 W1 仲裁**最高优先**；源编码复用 `SRC_INTR`（扇出集合与中断完全一致：全截断 + `fe_trap_redirect` + `bpu_trap_flush` + `ren_flush_ext_valid`） |
| `rtl/frontend/openpif_dbg_pb.sv` | **交付握手修正**：注入条目的 `dec_valid_o[0]` 改为由在飞状态（`pend_q`）驱动、**不再**由 `i_dec_acc_num` 派生 —— 否则和 decode/rename 构成组合环（Verilator `UNOPTFLAT`）。接收判据仍是 `i_dec_ready && acc_num!=0`，只用来清 pending。契约从"one-shot 交付"变为标准"valid 保持到被接收"（`tb_dbg_pb` 的 5 条反压检查同步改为"lane0 valid 保持"，检查数不变 152） |
| `verification/tb/unit/core/tb_core_dbg.sv`（新） | 全核定向 TB（38 checks，见下） |
| `verification/tb/unit/core/{run.sh}` / `verification/tb/unit/frontend/tb_dbg_pb.sv` / `verification/tb/core/openpif_core_dut_rtl.sv` / `verification/tb/vendor/tb_vendor_core.sv` | 新增 `tb_core_dbg`（全 RTL + `openpif_core_axi_ram`，`-DSIM`）；两个例化点补新端口的 tie-off；`tb_dbg_pb` 契约同步 |

| 检查 | 命令 | 结果 |
|---|---|---|
| 全核调试定向 TB | `bash verification/tb/unit/core/run.sh tb_core_dbg` | **`TB core_dbg: PASS 38, FAIL 0`**（D0 正常退休；D1 haltreq → `dbg_halted_o`/`halted_o`/`cause=3`/`dpc` 在指令边界 + halted 期 30 拍零退休；D2 dcsr(xdebugver=4,cause=3)/dpc/mepc 抽象读；D3/D4 64 bit GPR 写→读 = `0xDEAD_BEEF_1234_5678`；D5 32 bit 写符号扩展 = `0xFFFF_FFFF_FFFF_FFFB`；D6 PB `addi+ebreak` → done + `x7=0x11`；D7 PB `sw/lw` 到 `0x1F00_5000` 真落 RAM；D8 单步：`minstret` +1、cause=4、dpc 前进 1 条；D9 resume 后恢复退休；D10 二次 halt） |
| core 单元套件 | `bash verification/tb/unit/core/run.sh` | 7 个 TB 全 `FAIL 0`（ftq 119 / suq 46 / wb_arb 62 / wake_domain 36 / retire 154 / flush_ctrl **133**（新增 dbg 优先于 exc/intr/misp 的 12 条）/ core_dbg 38） |
| csr | `bash verification/tb/unit/csr/run.sh` | `tb_csr 929 / tb_dbg_csr 75 / tb_trap 50 / tb_pmp 52 / tb_sfence 25` 全 `FAIL 0` |
| rename | `bash verification/tb/unit/rename/run.sh` | `dispatch_sqidx 128 / freelist 48 / rat 356 / rename_top 272 / rob 179` 全 `FAIL 0`（**零改动**） |
| frontend | `bash verification/tb/unit/frontend/run.sh` | 18 个 TB 全 `FAIL 0`（含 `tb_dbg_pb 152`、`tb_align_equiv 1,000,000`） |
| 全树 Verilator lint | `bash utils/rtl_lint.sh` | `files=255 errors=1 warnings=12 rc=1` —— 与基线**逐条相同**（12 条全在既有文件；新增的 `fire_pred` 未用位在 `dbg_pb` 内收口） |
| 全树 VCS 编译 | `bash utils/vcs_compile.sh`（<EDA_NODE> job 473130） | **`rc=0`、`Error` 行 0、`WARNCHECK=PASS`（fatal 0 / suspicious 12 / 允许 0）** |
| CoreMark i10（Verilator 真核） | `bash utils/run_coremark.sh --dut rtl --iters 10 --allow-dirty` | **`cycles=1,836,547 retired=2,992,052 score=5.4450 ipc=1.6292 crc_ok=True`** —— 与基线**逐位相同** |
| 参考 TB 全量例（VCS @ <EDA_NODE>，job 473134，290 s） | `bash utils/run_vendor_tb.sh` | **`PASS=18 FAIL=0 BLOCKED=0 n/a=1`** —— 逐例与基线一致（`hello_world 4497` / `coremark 386936` / `sleep 34337` …），唯一 n/a 仍是 `debug`（TB 适配属步骤 2）；`WARNCHECK=PASS fatal=0 suspicious=12` |

### 8.1.4 phase 2 步骤 2（`feat/dbg4`）：`verification/tb/vendor` 接调试壳 —— `debug` 例转 PASS

改动面（**`rtl/**` 零改动**，`git diff --stat rtl` 为空）：

| 文件 | 改动 |
|---|---|
| `verification/tb/vendor/tb_vendor_core.sv` | 例化 `openpif_dbg_top`（DTM+DMI+CDC+DM），把 25 个 `dbg_*` 钩子接到 `openpif_core_top`（替换步骤 1 的 tie-off）；新增 JTAG 5 线（`tclk` = `clk`/4 = 25 MHz）；内联 TAP 状态机 / `dmi_read/write` / `abscmd` / ITR / GPR 读写 task；47 条具名检查的调试序列与入口（`+dbg_case`）。`+dbg_case` 时：关 `stuck self-loop`（用例主体就是 `c.j LOOP`）、调试期间不判 `idle_cycles`（一次 DMI 访问 ~800 拍）、PASS/FAIL 由 `dbg_pass` 决定 |
| `verification/tb/vendor/vendor_axi_ram.sv` | 新增 DM probe buffer 窗口 **`0x1F00_5000` + 4 KB**（`pbmem`，`+dbg_pb_mem` 才开）。地址图说明（`rd8`/写路径各加一条 `in_pb_mem` 分支）；未开时所有既有窗口的命中顺序与结果逐字节不变 |
| `utils/run_vendor_tb.sh` | `debug` 从 `CASES_NA` 移除（表清空）；`CASE_ARGS[debug]="+dbg_case=1 +dbg_pb_mem=1"`；远端 filelist 生成加 `--include-debug` |
| `utils/synth/gen_filelist.py` | `--include-debug` 此前只被 `sys.argv` 探测、argparse 未登记（**实际不可用**）⇒ 补参数（`rtl/debug/**` 进文件表且 pkg 排在模块段之前） |
| `spec/design/mas_debug.md` | §7.2 缺口状态、§7.3 实施说明、本节 |

调试序列（对齐厂商 BFM `OpenPif_DEBUG_PATTERN.v` 与 §7.1；FPU 段是厂商 `ifdef FPU`，§7.1 未列，不做）：
DTMCS/IDCODE/BYPASS → DM 复位值 13 项 → `dmactive` → `haltreq`（haltsum0/any/allhalted/cause=3/`haltreq` 自清）→
抽象写 x8 + ITR `csrw mepc,s0` + 抽象读 `mepc`(=0x5A5A5A5A) → 抽象写 `mepc` + ITR `csrr s0,mepc` + 抽象读 x8(=0xA5A5A5A4) →
ITR div 四连 + 64 bit 读 x6(=0x8000_0000_0000_0000) → PB `sw`/`lw` 到 `0x1F00_5000`（含 RAM 别名逐字节核对 + PB 回读）→
resume（`anyresumeack`、`dbg_halted_o` 撤销、恢复后连续退休 +95 条）。

| 检查 | 命令 | 结果 |
|---|---|---|
| 单元：调试子系统 | `bash verification/tb/unit/debug/run.sh` | **`PASS 65, FAIL 0`**（本步未改该 TB/RTL） |
| 本机 Verilator（`debug`） | `bash utils/run_vendor_tb.sh --local --cases debug` | **`RESULT debug PASS 38422`**，47/47 checks，0 FAIL |
| 参考 TB 全量例（VCS @ <EDA_NODE>，job 473201，276 s） | `bash utils/run_vendor_tb.sh` | **`PASS=19 FAIL=0 BLOCKED=0 n/a=0`**；`debug` = `RESULT debug PASS 38422`（47 checks）；`WARNCHECK=PASS fatal=0 suspicious=12 allowed=0 errors=0`；四类告警（`FTQ ledger`/`ftq: release`/`PRF0X`/`dispatch:230`）**0**、`%Error` **0**、19/19 `[PRF0X] valid_uop_with_x=0` |
| 全树 Verilator lint | `bash utils/rtl_lint.sh` | `files=255 errors=1 warnings=12` —— 与基线**逐条相同**（`rtl/**` 未改） |
| 全树 VCS 编译 | `bash utils/vcs_compile.sh`（<EDA_NODE> job 473225） | `rc=0`、`Error-=0`、`WARNCHECK=PASS fatal=0 suspicious=12` |
| CoreMark i10（Verilator 真核） | `bash utils/run_coremark.sh --dut rtl --iters 10 --allow-dirty` | **`cycles=1,836,547 retired=2,992,052 score=5.4450 crc_ok=True`** —— 与基线**逐位相同** |
| TB 改动对非 debug 例的周期中性（A/B） | 同 RTL、同新鲜构建 ELF（`md5 87f9f66a…`），`OFFICIAL_BUILD=<新目录> bash utils/run_vendor_tb.sh --local --cases hello_world,csr`；一棵树用步骤 1 的 TB（`wt/dbg4-base @ de1891ce2`），另一棵用本步 TB | 基线 `hello_world 3953 / csr 1200` vs 本步 `3953 / 1200` —— **逐拍相同** |

> **`build_case.sh` 的构建不可复现（本步发现，未修，属既有缺陷）**：同一 `--out` 目录**第二次**
> 构建同一用例会给出**不同的 ELF**（实测 `hello_world.elf`：首次 `md5 87f9f66a…`，同目录重建
> `md5 849ed3ea…`，反汇编差 3,243 行，链接进 libc 的对象集合不同）；换新目录重建则稳定复现
> `87f9f66a…`。原因：`logs/vendor_tb/build/<case>/work` 不清空，`cp -f` 的秒级 mtime 与上一轮
> `.o` 打平后 make 跳过重编，随后链接到上一轮的对象。**影响**：跨 run 的 `cycles` 列不可直接比较
> （历史上 386936→431767 的漂移即此），A/B 必须用**新鲜**构建目录。本步的 全量例来自本 worktree
> 首次构建，A/B 用的是新鲜目录（见上表）。修复（每次构建前清 `work/`）会再次改变所有历史 cycles，
> 需主会话决策，故本步只留证。

> 注：跑 `utils/run_vendor_tb.sh` 的 shell 若没有**真正的** `rg` 可执行文件（本机 `rg`
> 只是交互 shell 的 builtin），结果解析会退化：`RESULT` 行读不到 ⇒ 全例被记 `BLOCKED`
> （仿真本身是 PASS 的，见各例 `sim.log`）。绕法：给 PATH 放一个 `-o/-q/-n` 垫片
> （`temp/rgshim/rg`，python 实现），再跑脚本。

### 8.2 RTL lint 与 VCS

`verilator --lint-only -Wall -Wno-UNUSEDPARAM --language 1800-2017 --top openpif_dbg_top rtl/debug/*.sv`
→ **0 error / 0 warning**。全树 `bash utils/rtl_lint.sh` 为 `errors=1 warnings=12`，
12 条全部落在**既有文件**（`lsu/rename/bpu/exec/pkg/core_top` 的 UNUSEDSIGNAL 与
`rst_n` SYNCASYNCNET），`rtl/debug/**` **0 条**（该基线与冻结 HEAD 一致，非本波引入）。

**VCS（V-2023.12-SP2，<EDA_NODE>）**：

| 步骤 | 命令 | 结果 |
|---|---|---|
| 编译 | `vcs -sverilog -full64 -timescale=1ns/1ps -top tb_openpif_debug -o simv_dbg …`（5 个 RTL 文件 + 模型 + TB） | **rc=0**（`VCS_COMPILE_RC=0`，0 Error） |
| 仿真 | `./simv_dbg` | **`PASS 65, FAIL 0`**（4 态下与 Verilator 一致） |

**可移植性注记（VCS 比 Verilator 严的两处，已在代码里修掉）**：

1. 带 `output` 端口的函数**不能**出现在连续赋值右侧（`Error-[SVA-FOPURCA]`）
   ⇒ 抽 CSR 读的 helper 改为在 `always_comb` 里调用。
2. 关联数组（`longint` 索引）**不能**出现在非阻塞赋值左侧
   ⇒ 单元 TB 的影子内存改成定长数组 + 低 12 bit 索引（TB 侧，非 RTL）。

**phase 1（`feat/dbg-core`）实测**：

| 检查 | 命令 | 结果 |
|---|---|---|
| 全树 Verilator lint | `bash utils/rtl_lint.sh` | `files=254 errors=1 warnings=12 rc=1` —— 与基线**逐条相同**，两个新模块 0 warning（新增文件不增加 PINMISSING：它们不是 `core_top` 的子模块） |
| 全树 VCS 编译 | `bash utils/vcs_compile.sh`（<EDA_NODE> job 472332） | `rc=0 Error-=0`、`WARNCHECK=PASS fatal=0 errors=0`；filelist 211 个 rtl 文件含 `rtl/csr/openpif_dbg_csr.sv` 与 `rtl/frontend/openpif_dbg_pb.sv` |

### 8.3 官方回归（两条通道，均在含 `rtl/debug/` 的 worktree 上跑）

- `gen_filelist.py` 是**扁平清单**（不是层次遍历），因此 `rtl/debug/*.sv` 会进入官方 TB 的
  编译单元列表（实测它在 VCS/Verilator 两侧都能编过）。
- **VCS 通道**（`bash utils/run_vendor_tb.sh --jobs 8`，<EDA_NODE> job 472253，278 s）：
  **`PASS=17 FAIL=0 BLOCKED=0 n/a=2`**，`WARNCHECK=PASS fatal=0 errors=0`。
  17 PASS 与冻结基线一致；n/a = `debug` + `max_power_multicore_novec`。⇒ **零回退**。
- **本机 Verilator 通道**（`bash utils/run_vendor_tb.sh --local --jobs 8`）：
  `PASS=16 FAIL=1 BLOCKED=0 n/a=2`，唯一 FAIL 是冻结基线上**既有**的 `didt_wfi_novec`
  （"stuck self-loop"，Verilator 行为差异；VCS 通道该例 PASS）。⇒ 与基线逐例一致。
- 附加观察：把 `CASES_NA[debug]` 临时绕过后，该例在我们的 TB 上并非"挂死"而是
  `RESULT debug FAIL 589`（`pc=0x8000_063e inst=0x0000_a001` = `c.j` 自环，触发 TB 的
  STUCK 快速判失败）——即**缺口是"没有 JTAG 驱动 + 没有调试通路"，不是"用例跑不动"**。

**phase 1（`feat/dbg-core`，本机 Verilator）**：`bash utils/run_vendor_tb.sh --local`
→ **`PASS=17 FAIL=1 BLOCKED=0 n/a=1`**。唯一 FAIL 仍是既有的 `didt_wfi_novec`
（Verilator 行为差异，VCS 通道 PASS）；n/a 只剩 `debug`（phase 2 接线前不转 PASS）。
与冻结基线的 `16/1/2` 相比**逐例不回退**（`max_power_multicore_novec` 在本 worktree 的
Verilator 通道上 PASS）。**注意**：本 worktree 需要 `vendor_tb/`（厂商用例语料，
外部符号链接）才能编译用例；它被 `.gitignore` 忽略，不进入提交。

**phase 2 第一步（`feat/dbg2`，VCS 通道）**：`bash utils/run_vendor_tb.sh`
（<EDA_NODE> job 472834，280 s）→ **`PASS=18 FAIL=0 BLOCKED=0 n/a=1`**，
`WARNCHECK=PASS fatal=0 suspicious=12 allowed=0 errors=0`。唯一 n/a 仍是 `debug`
（本步只做 CSR 侧并入，core_top 的 halt FSM 未接，§7.5 A.7）；**逐例与基线一致、零回退**。
证据：`logs/vendor_tb/dbg2/run-20261125T080352Z/latest/summary.md`。
（本 worktree 必须先 `ln -s <主树>/vendor_tb vendor_tb` 才能编译用例；
否则 全量例全 `BLOCKED`——`make: No rule to make target '<case>.c.elf'`。）

**phase 2 步骤 2（`feat/dbg4`，VCS 通道 + 本机 Verilator）**：`bash utils/run_vendor_tb.sh`
（<EDA_NODE> job 473201，276 s）→ **`PASS=19 FAIL=0 BLOCKED=0 n/a=0`**（`CASES_NA` 已清空），
`debug` 例 **`RESULT debug PASS 38422`**（47 条 `DBG ok`、0 FAIL）；本机
`--local --cases debug` 同值同结论。`WARNCHECK=PASS fatal=0 suspicious=12 allowed=0 errors=0`；
四类断言告警 0、`%Error` 0、19/19 `[PRF0X] valid_uop_with_x=0`。
证据：`logs/vendor_tb/run-20261125T142417Z/latest/summary.md`（`debug` 检查明细见
`run/debug/sim.log`）。跨 run 的 `cycles` 列**不可直接比较**（原因见 §8.1.4 注：
`build_case.sh` 同目录重建不可复现）；本步用新鲜构建目录做了 TB 改动的逐拍 A/B（§8.1.4）。

### 8.4 需求（REQ）与验收点（AC）

| 需求 | 内容 | AC（可失败的判据） |
|---|---|---|
| `REQ-DBG-01` | DMI 低 7 bit 解码；未实现地址读 0/写忽略/回 `op=00` | UT T5 |
| `REQ-DBG-02` | DM 寄存器复位值逐字段（dmstatus/hartinfo/abstractcs/command/abstractauto/sbcs/compid） | UT T4 |
| `REQ-DBG-03` | `haltreq→haltsum0→anyhalted`、`haltreq` 自清、`resumereq→anyresumeack` | UT T6/T16 |
| `REQ-DBG-04` | 抽象 CSR/GPR 读写、`aarpostincrement`、64 bit 读回 | UT T7 |
| `REQ-DBG-05` | `cmderr`：1 busy / 2 不支持 / 3 执行异常 / 7 超时；W1C 清零 | UT T8（1/7 为参数化分支） |
| `REQ-DBG-06` | ITR 写即执行一条，`busy` 期间可轮询，异常 → `cmderr=3` | UT T9/T12 |
| `REQ-DBG-07` | `postexec` 跑 progbuf 窗口（`ebreak` 收尾）；PB 可 `lw/sw` | UT T10/T13 |
| `REQ-DBG-08` | `dcsr.step` 透传到 `o_hart_step` | UT T11 |
| `REQ-DBG-09` | `customcmd` type0/2/其它；`customcs.coredbginfo=3`；`compid` | UT T14 |
| `REQ-DBG-10` | `dmactive=0` → haltreq 清、halted 视图 0、寄存器保持 | UT T15 |
| `REQ-DBG-11` | TAP 16 态 + IR 5 bit + DTMCS(version=1,abits=10) + IDCODE + BYPASS | UT T1-T3 |
| `REQ-DBG-12` | `trst_n` 只复位 DTM，DM 状态保持 | UT T17 |
| `REQ-DBG-13` | DMI 4 相 CDC：tclk:clk = 1:4 下全功能正确 | UT 全套（1:1/1:7 属 UNKNOWN U-DBG-4） |
| `REQ-DBG-14` | hart hook 端口集合 = §6 表（名字/宽度冻结，供 core 接线） | `rtl/debug/openpif_dbg_top.sv` 端口表 + lint |

---

## 9 非目标（明确不做，避免"能写但静默无效"）

1. **SBA**（`sbcs/sbaddress*/sbdata*`）：`sbcs` 读 0（UM §13.1 可选配置；用例 NO-SBA 分支）。
2. **trigger**（`tselect/tdata*/tinfo/tcontrol`、4 类/6 匹配/触发链）：属 `plan/wiring_req/trigger.md`。
3. **FPR 抽象访问**（`regno 0x1020+`）：`cmderr=2`（用例不带 `-DFPU`，`OpenPif_DEBUG_PATTERN.v:330`）。
4. ~~**单步闭环**、**reset-halt 的 core 侧**~~ —— **`feat/dbg3` 起已实现**（单步 =
   `DBG_STEP0/1` 只放 1 条、cause=4；reset-halt = 复位后首个退休边界采信、
   cause=5、`dpc` = 复位向量）。仍不做的是**触发步进**（`icount` 触发器，无 trigger）。
5. **多 hart / hart array 窗口（`hasel`）/ APB 调试总线（`tdt_dmi_top`）/ 多 cluster `nextdm` 链**。
6. **context sample**（`customcmd type=3`）：无 hook → `cuscmderr=2`（不返回假 0）。
7. **安全调试的完整语义**：只有 `SEC_DBG_EN=0` 的门控参数，没有认证/挑战-应答流程。

---

## 10 偏离、假设与待编号项

### 10.1 与 `mas_dm.md` / `spec/ip/debug.md` 的偏离（文档曾声称"已实现"，实仓为空）

| # | 文档口径 | as-built | 理由 |
|---|---|---|---|
| D-1 | `rtl/dm/**` + `rtl/dtm/**` 双目录 | **`rtl/debug/**` 单目录**，模块名沿用 `openpif_dm/openpif_dtm/openpif_dtm_dmi_cdc/openpif_dm_pkg` | 任务文件域；模块名不变 ⇒ 将来 `git mv` 即可对齐 `architecture.md §2` |
| D-2 | `HART_NUM=4` 默认、hart array | **单 hart**（`dmstatus.anynonexistent=0`，`hartsel` 读 0） | 目标核是单 hart（`openpif_core_top` 单 retire 通道） |
| D-3 | `hasel=1` → `cmderr=4` | `hasel` 读 0（WARL，未实现的寄存器位读 0） | 0.13.2 允许；避免"写了有效果"的假象 |
| D-4 | `rtl/dm/openpif_dm_hart_if.sv` 独立模块 | 不设该文件：单 hart 下 hook 直接铺在 `openpif_dbg_top` 端口上 | 单 hart 的"绑定层"没有内容可绑 |
| D-5 | `abstractauto` "只断言复位 0" | **实现了** `autoexecdata/autoexecprogbuf` 触发（写 dataN/progbufN 命中即执行 current command） | 避免"能写但静默无效" |
| D-6 | `o_hart_prv` 由 DM 从 core 透传 | 同（`i_hart_dcsr_prv → o_hart_prv`） | — |
| D-7 | DMI `dmistat` 编码 | 丢弃请求置 `dmistat=2'b10`（bit11），W1C 清 | 0.13.2 §6.1 |

### 10.2 待编号假设（建议 A-DBG-1 起，由主会话分配）

| 提议 | 假设 | 依据 | 验证 |
|---|---|---|---|
| A-DBG-1 | 未实现 DMI 地址回 `op=00`（成功），不回 `op=10` | BFM 把 `op=10` 当错误（`JTAG_DRV.vh:1128`） | UT T5 |
| A-DBG-2 | `dmactive=0` 只清 haltreq 并屏蔽 halted 视图，其余寄存器保持 | 规范允许两种，取更保守 | UT T15 |
| A-DBG-3 | `halt cause` 用 **4 bit**（编码含 8=异步） | UM §19.4.5.1 | 端口宽度 + UT T6 |
| A-DBG-4 | 抽象命令/PB 超时 1024 clk → `cmderr=7` | 防调试器永久挂死 | FSM 参数 |
| A-DBG-5 | `progbufsize=2`，但 16 条都可读写（后 14 条不可执行） | 厂商 `TDT_DM_PB_SIZE=2` | UT T10 |
| A-DBG-6 | TDO 在 `tclk` 下降沿更新，移位寄存器 LSB 先出 | IEEE 1149.1 允许；BFM 在 posedge 采样 | UT T1-T3 |
| A-DBG-7 | DTM 的 DR 宽度按 IR 固定（BYPASS/IDCODE/DTMCS=32、DMI=44） | 与 BFM `dtm_reg_jtaglen_map` 一致 | UT T1-T3 |
| A-DBG-8 | `hartsel` 在一条抽象命令/PB 窗口期间必须保持不变（DM 不做保护） | 规范要求调试器自保证 | 文档约束 |
| A-DBG-9 | 抽象 GPR 读会覆盖 `dscratch0`、64 bit GPR 写会覆盖 `dscratch1`（读写完成后 ds1 清 0） | `hartinfo.nscratch=2` 声明这两笔是调试器 scratch；不新增 PRF/RAT 口是硬约束 | `tb_core_dbg` D4/D5 |
| A-DBG-10 | "drain"= 退休边界处 `kind=FULL` 全截断（在飞项清成"从未执行"）+ `dpc=ret_next_pc` | 与 I-180 的中断采信点/epc 同一口径；未退休项的 store/CSR/异常本来只在退休点写 | `tb_core_dbg` D1（halted 期零退休）+ RTL 断言 1/2 |
| A-DBG-11 | `dcsr.prv` 的恢复是隐式的：进/出调试都不改 `trap_prv` | 调试进入不是异常（不写 mepc/prv）；只有"调试器改写 dcsr.prv"需要显式恢复 | `tb_core_dbg` D1/D9（prv=M 保持） |

### 10.3 UNKNOWN（依赖别处落地）

| # | 项 | 依赖 | 确认方法 |
|---|---|---|---|
| ~~U-DBG-1~~ | halt 的排空条件 —— **已闭合（A-DBG-10）**：不做"等排空"，采信当拍全截断 | — | `tb_core_dbg` D1 |
| ~~U-DBG-2~~ | `dpc` 的精确取值 —— **已闭合**：`dpc = ret_next_pc`（ROB 的中断 epc 口径），`tb_core_dbg` D1/D2/D8 逐值核对 | — | `tb_core_dbg` D1/D2/D8 |
| ~~U-DBG-3~~ | PB 执行期间的中断屏蔽/`stepie` —— **已闭合**：调试态由 `u_dbg_csr` 清 `o_irq_valid`；单步期由 `dbg_irq_mask`（`stepie=0`）门控 `u_retire.irq_valid_i` | — | `tb_core_dbg` D8 |
| U-DBG-6 | 调试器改写 `dcsr.prv` 后的显式特权恢复（需要 `u_trap` 一个 prv 强制口） | core owner（`openpif_trap.sv`） | 抽象写 dcsr.prv=S/U + resume 后读 `o_prv` |
| U-DBG-7 | `dcsr.mprven`/`o_dbg_mem_prv` 接 LSU 的"调试访存特权"；调试期 `minstret` 是否应停计 | core owner（LSU/csr） | PB 在 MPRV=1 下的访存用例 |
| U-DBG-4 | `tclk:clk` 真实频率比边界（1:1…1:8） | STA/CDC 签核 | 单元 TB 已扫 1:4；建议扫 1:1/1:7/1:8 |
| U-DBG-5 | `customcmd` context sample 的数据源（UM 未定义寄存器） | core owner（`mcontext`?） | 与 UM 核对后再实现 |

---

## 11 后续口径（建议给主会话）

1. ~~**`debug` 例仍记 n/a**~~ → **已转 PASS（`feat/dbg4`，phase 2 步骤 2）**：`CASES_NA` 清空，
   参考 TB 全量例 **`PASS=19 FAIL=0 BLOCKED=0 n/a=0`**，`debug` = `RESULT debug PASS 38422`
   （47 条调试序列检查），见 §8.1.4。RTL 侧零改动。
2. 解冻顺序建议：`csr(dcsr/dpc)` → `core_top(front stall + dm hooks)` → `fetch(pb 注入)` →
   `rename/rob(drain/redirect)` → `verification/tb/vendor(P7-1..P7-4)`，每步跑 `--local` 全量守 17 PASS。
   **进度**：第 1 步已完成（`feat/dbg2`，CSR 片并入 + 113 个新单测；core_top 仅常量关断，
   行为与基线逐拍一致：官方 VCS 18 PASS / CoreMark i10 1,836,547 未变）。
   第 2–4 步已完成（`feat/dbg3`，phase 2 步骤 1）：core_top 的 halt/resume FSM、PB 注入
   接线、rename/ROB 冻结（`ftq alloc` 停 + `du_valid` 掩码）、GPR 抽象访问全部落地，
   新 `tb_core_dbg` 38 checks + 四套单元全绿，官方 18 例零回退、i10 逐位不变（§8.1.3）。
   **第 5 步已完成（`feat/dbg4`，phase 2 步骤 2）**：`verification/tb/vendor` 例化 `openpif_dbg_top` 接
   `dbg_*` 钩子、RAM 加 `0x1F00_5000` 4 KB 别名、自写 JTAG/DMI 驱动 + 47 条检查的调试序列、
   `CASES_NA[debug]` 去掉；参考 TB 19/0/0、i10 1,836,547、lint 12、VCS 编译 rc=0、单元 65 checks
   全绿（§8.1.4）。**遗留（交主会话决策）**：`build_case.sh` 同目录重建不可复现（§8.1.4 注）。
3. 单元 TB 与 lint 命令进 CI：
   ```bash
   bash verification/tb/unit/debug/run.sh && bash verification/tb/unit/debug/run.sh --negative
   verilator --lint-only -Wall -Wno-UNUSEDPARAM --language 1800-2017 \
       --top openpif_dbg_top rtl/debug/*.sv
   ```
