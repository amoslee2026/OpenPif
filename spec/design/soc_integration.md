---
title: "OpenPif（原 OPENPIF）SoC 集成规格（IP 集成契约 + 缺口表 + 实施波次）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-12-02"
updated: "2026-12-02"
audience: both
direction: output
tags: [soc-integration, ip-contract, gap-analysis, pic, cluster, dft]
section_meta: []
---

## 快速导航

| 节 | 内容 |
|---|---|
| §1 | IP 集成契约（按信号类逐表：时钟复位/AXI-ACE/DCP/LLP/中断/调试/低功耗/TEE/DFT/观测） |
| §2 | 地址/中断/复位映射（mip 位、sysmap 8 段、PIC 窗口） |
| §3 | 缺口表（W1 阻断 4 / W2 功能 12 / W3 验证 8） |
| §4 | 与既有 spec 差异、手册承诺 vs as-built 冻结（D-1..D-15） |
| §5 | 实施波次 |
| §6 | 状态跟踪表 |

# OpenPif（原 OPENPIF）SoC 集成规格

本文把《厂商 OpenPifR2S1 集成手册》§4–§13（PDF p33–p82）的集成要求，对照本仓
`openpif` RTL 的 as-built 端口与模块，冻结为「IP 集成契约 + 缺口表 + 实施波次」。
只描述集成面（引脚、地址、中断、复位、功耗、DFT），不重述核内微架构
（见 `microarch/*.md`）。

## 0 阅读约定

| 项 | 规则 |
|---|---|
| 引用 | `集 §x（PDF pNN）` = 集成手册 R2S1 章节与 PDF 页序（印刷页 = PDF 页 − 6）。R3S1 集成手册无公开件，按 `spec/design/assumptions.md#A-16` 取 R2S1 口径 |
| 状态四态 | **已实现**（有 rtl `file:line` 证据）/ **部分**（给了可用的子集，写清缺哪半）/ **缺失**（手册要求、仓内无对应逻辑）/ **out-of-scope**（流程/工具链，非 RTL） |
| 证据 | 一律 `rg` 实测的 `rtl/**` 行号；本波只写规格，不改 RTL |
| 冲突 | 手册承诺与 as-built 冲突单列 §4.2；与既有 spec 冲突列 §4.3；不静默取一侧 |

---

## 1 IP 集成契约

### 1.1 契约总表

| 类 | 手册章节 | as-built 模块/端口 | 结论 |
|---|---|---|---|
| 时钟/复位 | §4.3 p37–p38、§5 | `openpif_core_top` 的 `clk_i`/`sys_clk_i`/`rst_n` | 部分（无 pad 层、无 clk_en、无 sys_apb） |
| AXI/ACE 主口 | §4.4 p38–p41、§6.1–6.2 | `m_ar*/m_r*/m_aw*/m_w*/m_b*` | 部分（ACE-lite 子集，INCR only，4-bit ID） |
| DCP 从口 | §4.5 p41–p43、§6.3 | 无 | 缺失（仅 `DCP_ID_W` 参数与 L2 ID 类） |
| LLP 主口 | §6.4 p65–p68 | 无 | 缺失（仅 `LLP_*_OSTD` 参数） |
| 中断/计时 | §4.6 p44、§7 p69–p71 | `irq_src_i[16:0]`、`mtime_i[63:0]` | 部分（无 PIC，无 6 路 pin） |
| 调试 | §4.7 p45、§8 p72–p73 | `openpif_dbg_top`（DTM/DM/CDC）+ core `dbg_*` hook | 部分（无 APB/SYSAPB，单 cluster） |
| 低功耗 | §4.8 p46、§9 p74–p77 | 仅内部 `trap_sleep` | 缺失（无 lpmd/no_op/flush/iso） |
| TEE | §4.9 p46、§7.3 p70 | `mzoneid` CSR | 部分（无 mdbgen/zdbgen/zoneid/par_violation 端口） |
| DFT | §4.10 p46–p48、§10 p78–p79 | 无 | 缺失（无 scan/mbist，RTL 无 ICG） |
| 观测 | §4.11 p48、§11 p80 | 6 lane retire + instret/mcause/PMU | 部分（缺 mstatus 镜像/阈值） |
| 其他 | §4.12 p49 | 无 | 缺失（`mem_cfg_in`） |

### 1.2 时钟与复位（集 §4.3 p37–p38、§5 p50–p56）

| 信号 | 方向 | 位宽 | 时钟域 | 极性/复位 | 依据 | as-built 状态 |
|---|---|---|---|---|---|---|
| `pll_cpu_clk` | I | 1 | CPU | 高有效 | 集 §4.3 表 4.2（p37） | 已实现：`clk_i`（`rtl/core/openpif_core_top.sv:117`） |
| `pad_cpu_rst_b` | I | 1 | ASYNC | 低有效 | 集 §4.3（p37） | 部分：`rst_n`（`:119`）；无内部同步释放（模块头注「同步释放由顶层负责」，如 `rtl/bpu/openpif_bpu_top.sv:9`） |
| `pad_core(x)_rst_b[N-1:0]` | I | 1/核 | ASYNC | 低有效 | 集 §4.3（p37） | 缺失：单核无数组；TB 用同一 `rst_n`（`verification/tb/integration/cluster/tb_cluster_2hart.sv:152-163`） |
| `pad_core(x)_rvba[39:0]` | I | 40/核 | CPU | 静态，bit0=0 | 集 §4.3（p37）、§5.5.3（p56） | 已实现（等效）：`boot_pc_i[63:0]`（`rtl/core/openpif_core_top.sv:123`），`BOOT_PC_DFLT=RESET_VEC`（`:110-114`、`:229-230`） |
| `sys_apb_clk` / `sys_apb_rst_b` | I | 1 | APB | 高有效 / 低有效 | 集 §4.3 表 4.3/4.4（p38） | 缺失：DM 用 `clk`（`rtl/debug/openpif_dbg_top.sv:36-37`） |
| `pic_clk` / `pic_rst_b` | I | 1 | PIC | 高有效 / 低有效 | 集 §4.3 表 4.3（p38）、§5.2（p51） | 缺失：无 PIC IP |
| `clusterx_clk[N-1:0]` / `clusterx_rst_b[N-1:0]` | I | 1/cluster | CLUSTER | 高有效 / 低有效 | 集 §4.3 表 4.3（p38） | 缺失：无 PIC |
| `pad_tdt_dtm_tclk` / `pad_tdt_dtm_trst_b` | I | 1 | JTAG/ASYNC | 高有效 / 低有效 | 集 §4.3 表 4.4（p38） | 已实现：`tclk`/`trst_n`（`rtl/debug/openpif_dbg_top.sv:32-33`） |
| `tdt_dm_pad_ndmreset_n` | O | 1 | APB | 低有效，复位 1 | 集 §4.3（p37） | 部分：`o_ndmreset` 存在（`dbg_top:47`），无消费者 |
| `tdt_dm_pad_hartreset_n[N-1:0]` | O | 1/核 | APB | 低有效 | 集 §4.3（p37） | 缺失 |
| `pad_cpu_l2cache_init_disable` | I | 1 | — | 高有效，复位前稳定 | 集 §4.3（p37） | 缺失（L2 只有参数化 INIT，`rtl/l2/openpif_l2_top.sv:49-51` 出 `init_done/bypass`） |
| `axim_clk_en` | I | 1 | CPU | 高有效，领先 SYS 沿 1 拍 | 集 §5.2/§5.3（p51–p52） | 缺失；替代物 = `openpif_bus_cdc` 的 `RATIO` 旁路/异步 FIFO（`rtl/bus/openpif_bus_cdc.sv:5-20`） |
| `slvif_clk_en` | I | 1 | CPU | 同上 | 集 §4.5（p41）、§5.2（p51） | 缺失（无 DCP） |

**SoC pad 层实例化（SI-A4，W1 已实现）** — `rtl/soc/openpif_soc.sv`

| pad 端口 | 方向 | 映射 |
|---|---|---|
| `pll_cpu_clk` | I | 全 SoC 单时钟（cluster / PIC / fabric 同域） |
| `pad_cpu_rst_b` | I | cluster 内部 2 级同步释放；fabric/PIC 经 `openpif_rst_sync`（2 级，异步置位） |
| `pad_core(x)_rst_b[N-1:0]` | I | cluster 每核独立复位（异步置位、同步释放；先全局后逐核） |
| `pad_core(x)_rvba[N-1:0][39:0]` | I | 核 `boot_pc_i`（bit0=0，SoC/cluster SVA 守护） |
| `pad_core(x)_hartid[N-1:0][7:0]` | I | strap 校验：SoC SVA 要求 `= HART_BASE+x`；cluster 由参数推导 mhartid（SI-B12 改为直连） |
| `pad_yy_scan_mode` / `pad_yy_scan_rst_b` | I | `openpif_rst_sync` 的 scan 旁路（scan 模式复位直通 `scan_rst_b`） |
| `pad_tdt_dtm_*` | I/O | 无 dbg 子系统：输入 tie、`tdo/tdo_en` 常 0（见 §1.8 tie 表） |
| `tdt_dm_pad_ndmreset_n` / `_hartreset_n[N-1:0]` | O | 无 DM：恒 1（无效电平） |

注：cluster 自身的复位同步链（SI-A1）不含 scan 旁路；SoC 级 scan 旁路覆盖
fabric/PIC 域，cluster 侧 scan 复位选择留作簇内改造（不在本单）。

> FPGA 档的 IP 侧落地（单 `rst_n` 合并、4 KiB boot strap 断言、参数缩减、ACE 关闭、
> retire trace 开关）逐 REQ 见 `spec/design/ip_fpga_reqs.md`；本文定义的 pad 契约不变。

### 1.3 AXI/ACE 主口（集 §4.4 p38–p41、§6.1–§6.2 p57–p63）

方向按 core 视角；位宽为 PA40 缺省（`PA_W=40`，`rtl/common/openpif_params_pkg.sv:9`）。
复位值取自 RTL 行为：`valid` 复位 0；`ready` 组合自 L2（`bus_axi_master.sv:181/189`）。

| 通道 | 信号（RTL 名） | 方向 | 位宽 | 时钟域 | 复位值 | 依据 |
|---|---|---|---|---|---|---|
| AR | `m_arid` | O | 4 | SYS | 0 | 集 表 4.5（p38）；`core_top:163` |
| AR | `m_araddr` | O | 40 | SYS | 0 | 集 表 4.5（p38） |
| AR | `m_arlen` | O | 8 | SYS | 0 | 集 表 4.5（p39）；仅 0/3（`rtl/l2/openpif_l2.sv:1637`） |
| AR | `m_arsize` | O | 3 | SYS | — | 集 表 4.5（p39）；L2 固定 `100`（128 bit） |
| AR | `m_arburst` | O | 2 | SYS | 恒 `01`(INCR) | 集 表 4.5（p38）；`bus_axi_master.sv:153` |
| AR | `m_arlock` | O | 1 | SYS | 恒 0 | 集 表 4.5（p39）；`bus_axi_master.sv:154` |
| AR | `m_arcache` | O | 4 | SYS | 0 | 集 表 4.5（p38） |
| AR | `m_arprot` | O | 3 | SYS | `3'b010` | 集 表 4.5（p39）；`rtl/bus/pkg/openpif_bus_pkg.sv` `BUS_PROT_DEFAULT` |
| AR | `m_ardomain` | O | 2 | SYS | `01`(Inner) | 集 表 4.5 ACE 段（p40）；`bus_axi_master.sv:157` |
| AR | `m_arsnoop` | O | 4 | SYS | 来自 L2 | 集 表 4.5（p40）；`bus_axi_master.sv:158` |
| AR | `m_arvalid` / `m_arready` | O/I | 1 | SYS | 0 / L2 决定 | 集 表 4.5（p38–39） |
| R | `m_rid` / `m_rdata` / `m_rresp` / `m_rlast` / `m_rvalid` | I | 4/128/4/1/1 | SYS | — | 集 表 4.5（p39）；`rresp[3:0]` 与手册一致（`core_top:177`） |
| R | `m_rready` | O | 1 | SYS | 组合自 L2 | 集 表 4.5（p39）；`bus_axi_master.sv:189`（`core_top:180`） |
| AW | `m_awid`/`m_awaddr`/`m_awlen`/`m_awsize`/`m_awburst`/`m_awlock`/`m_awcache`/`m_awprot` | O | 4/40/8/3/2/1/4/3 | SYS | 同 AR | 集 表 4.5（p39–40）；`m_awburst=01`（`bus_axi_master.sv:166`） |
| AW | `m_awbar` | O | **3** | SYS | 0 | 集 表 4.5（p40 写 `2` 位）；`core_top:190` → **位宽偏差**（§4.2 D-2） |
| AW | `m_awdomain` / `m_awsnoop` | O | 2/4 | SYS | `01`/来自 L2 | 集 表 4.5（p40）；`core_top:191`、`bus_axi_master.sv:170-171` |
| AW | `m_awvalid` / `m_awready` | O/I | 1 | SYS | 0 / L2 | 集 表 4.5（p39） |
| W | `m_wdata`/`m_wstrb`/`m_wlast`/`m_wvalid`/`m_wready` | O/O/O/O/I | 128/16/1/1/1 | SYS | 0 | 集 表 4.5（p40） |
| B | `m_bid`/`m_bresp`/`m_bvalid`/`m_bready` | I/I/I/O | 4/2/1/1 | SYS | — / 组合自 L2 | 集 表 4.5（p40）；`bresp[1:0]`（`core_top:201`） |
| LP | `pad_biu_csysreq` / `biu_pad_csysack` / `biu_pad_cactive` | I/O/O | 1 | SYS | —/1/1 | 集 表 4.5（p40）→ **缺失**（`rg cactive/csysreq rtl` 无命中） |
| ACE | AC/CR/CD（`acaddr/acprot/acsnoop/acvalid/acready`、`crresp/crvalid/crready`、`cddata/cdlast/cdvalid/cdready`） | I/O | 见手册 | SYS | — | 集 表 4.5（p41）→ **缺失**（仅 ACE-lite，见 SI-B2） |

关键 as-built 约束（SoC 默认档必须遵守）：`AxID` 默认 4 bit（`BUS_ID_W=8` 可配）、`AxBURST` 默认 INCR（`BUS_WRAP4_EN=1` 时 4 拍读可为 WRAP4）、`AxLEN∈{0,3}`、
`AxLOCK` 默认 0（只有 NC AMO/LR-SC 请求拍驱动，I-170/I-171）、每方向 8 笔 outstanding（`params_pkg.sv:271-273`；
`microarch/l2_bus.md §6.3`）。SoC 侧**不得**依赖具体 ID 值（集 §6.4.2 注，p66）。

> 非一致性档（FPGA）：`BUS_BUSTYPE=0`（编译期 `-DQY_BUS_AXI4`）时，上述 ACE 专属
> `arsnoop/awsnoop/ardomain/awdomain` 与 `arlock/awlock` 由 RTL 驱动为确定常量 0，
> `awbar` 恒 0；断言与验证证据见 `spec/design/ip_fpga_reqs.md` §1/§4。
>
> **NC 原子/独占 as-built（I-170/I-171，2026-12-03）**：非缓存 AMO 与跨 hart
> LR/SC 的全局原子性由 AXI exclusive 实现：`rd_lock_i/wr_lock_i` →
> `m_arlock/m_awlock`，R 通道 `EXOKAY` 回传。**AXI4 档（BUSTYPE=0）与 ACE-lite 档
> （BUSTYPE=1）都支持**——独占是 AXI 层语义（AxLOCK + EXOKAY），与 ACE-only 的
> snoop/domain 属性正交（后者在 AXI4 档恒 0）。系统侧要求不变：互连/Slave 必须
> 实现 exclusive monitor（R3S1 §7.3.3）。`BUS_OUT_REG=1` 时 AR/AW 出栈寄存器
> 同步暂存 lock（`ar_stg_lock_q/aw_stg_lock_q`），避免锁属性错拍。

### 1.4 DCP 从口（集 §4.5 p41–p43 表 4.6、§6.3 p63 表 6.6）— RTL 已实现（W2，需 core_top pad 接线）

| 组 | 手册信号 | 方向 | 位宽 | 时钟域 | 依据 |
|---|---|---|---|---|---|
| 时钟 | `slvif_clk_en` | I | 1 | CPU | 集 表 4.6（p41） |
| AR | `pad_slvif_araddr/arburst/arcache/arid/arlen/arlock/arprot/arsize/aruser/arvalid` | I | 40/2/4/5/8/1/3/3/1/1 | SYS | 集 表 4.6（p41–42） |
| R | `slvif_pad_rdata/rid/rresp/rlast/rvalid`、`pad_slvif_rready` | O | 128/5/2/1/1；I 1 | SYS | 集 表 4.6（p42） |
| AW | `pad_slvif_aw*`（含 `awuser`） | I | 同 AR 组 | SYS | 集 表 4.6（p42–43） |
| W/B | `pad_slvif_wdata/wstrb/wlast/wvalid/bready`；`slvif_pad_bid/bresp/bvalid` | I/O | 128/16/1/1/1；5/2/1 | SYS | 集 表 4.6（p43） |

as-built：仅 `DCP_ID_W=5`（`params_pkg.sv:277`）、L2 ID 类 `L2_ID_CLASS_DCP`
（`rtl/l2/pkg/openpif_l2_pkg.sv:99`）与设计文字（`microarch/l2_bus.md §9.2`）；
`openpif_l2_top` 无 `dcp_*`/`slvif_*` 端口（`:20-130`，只有 CMO 用的 `ciu_*`）。

### 1.5 LLP 主口（集 §6.4 p65–p68 表 6.10）— 缺失

| 组 | 手册信号 | 方向 | 位宽 | 时钟域 | 依据 |
|---|---|---|---|---|---|
| 译码 | `pad_llp_base_addr[39:0]` / `pad_llp_base_mask[39:0]` | I | 40 | — | 集 表 6.10（p67） |
| 时钟 | `llp_clk_en` | I | 1 | CPU | 集 表 6.10（p67） |
| AR/R | `llp_pad_ar*`（40/2/4/8/8/1/3/3/1/1）+ `pad_llp_r*`（128/8/1/4/1；`llp_pad_rready`） | O/I | — | LLP | 集 表 6.10（p67–68） |
| AW/W/B | `llp_pad_aw*`、`llp_pad_wdata/wlast/wstrb/wvalid`、`pad_llp_b*` | O/I | — | LLP | 集 表 6.10（p68） |

as-built：仅 `LLP_RD_OSTD=4`/`LLP_WR_OSTD=4`（`params_pkg.sv:274-275`），无模块/端口。
**读 outstanding 口径冲突**：集 §6.4.1（p65）8/核 vs R3S1 7/核 → 见 `spec/design/assumptions.md#A-20`。

### 1.6 中断与计时（集 §4.6 p44 表 4.7、§7.1 p69 表 7.1、§7.5 p71 表 7.5）

| 信号 | 方向 | 位宽 | 时钟域 | 极性 | 依据 | as-built |
|---|---|---|---|---|---|---|
| `pad_core(x)_{me,ms,mt,se,ss,st}_int` | I | 1×6/核 | ASYNC | 高有效 | 集 表 4.7（p44） | 缺失：合并为 `irq_src_i[16:0]`（`core_top:126`），位序 = `mip` 位 |
| `pad_cpu_apb_base[39:0]` / `base2[39:0]` | I | 40 | SYS | 静态（低 27 位 0） | 集 表 4.7（p44） | 缺失（PIC 基址由 sysmap/参数定） |
| `pad_cpu_sys_cnt[63:0]` | I | 64 | SYS→PIC | 计数 | 集 表 4.7（p44）、表 7.5（p71） | 已实现（等价）：`mtime_i[63:0]`（`core_top:127`）；SoC 负责预同步 |
| `ciu_pic_{paddr[31:0],penable,psel,pprot[1:0],pwdata[31:0],pwrite}` | O | 见手册 | CPU | — | 集 表 4.7（p44） | 缺失：RTL 无 APB 主口 |
| `pic_ciu_{prdata[31:0],pready,pslverr}` | I | 见手册 | CPU | — | 集 表 4.7（p44） | 缺失 |
| `ciu_pad_async_abort_int` | O | 1 | SYS | 高有效（建议接 PLIC 源 1） | 集 表 4.7（p44） | 部分：L2 ECC 中断内部有（`ecc_report.sv:73/329`），未出端口（`core_top:4715` 无消费者） |

`irq_src_i` 位映射（实现真相，等于 `mip` 位号）：
`1`=SSIP、`3`=MSIP、`5`=STIP、`7`=MTIP、`9`=SEIP、`11`=MEIP、`13`=LCOFIP、`16`=MCIP
（`rtl/csr/pkg/openpif_csr_pkg.sv:450-457`；MCIP 在 `core_top:4462` 与硬件位 OR）。

**SoC 侧接线（SI-A4，W1 已实现）** — `rtl/soc/openpif_soc.sv` + `_fabric`

| 项 | 实现 |
|---|---|
| PIC 6 路/核 → cluster | `irq_o[6*c+k]` 逐位直连 `pad_core_{me,ms,mt,se,ss,st}_int[c]`（k=0..5 → me/ms/mt/se/ss/st） |
| 系统计数 `pad_cpu_sys_cnt[63:0]` | 直连 PIC `sys_cnt_i` 与 cluster `mtime_i`（单时钟域，无需二次同步） |
| 外部中断源 | `irq_src_i[1023:0]` / `irq_src_pulse_i[1023:0]` 为 SoC 输入（未用位接 0） |
| L2 ECC 预留 | 源 1 预留给 `ciu_pad_async_abort_int`（SI-B10 RTL 侧待出端口；SoC 侧接线已就绪） |
| CLINTEE / STCE | fabric 内 `clint_ee_i=1`、`stce_i=0`（CSR 直连属后续项） |
| PIC 窗口命中 | 每核 `openpif_soc_port` 按 `PLIC_BASE`/`CLINT_BASE` + size 译码；NC 读写转 32 bit AXI 从口（claim 读保留精确字节地址） |

### 1.7 调试（集 §4.7 p45 表 4.8、§8 p72–p73）

| 信号 | 方向 | 位宽 | 时钟域 | 极性/复位 | 依据 | as-built |
|---|---|---|---|---|---|---|
| `pad_tdt_dtm_tclk`/`trst_b`/`tms_i`/`tdi`/`tdt_dtm_pad_tdo`/`tdo_en` | I/O | 1 | JTAG/ASYNC | — | 集 表 8.2（p72） | 部分：`tclk/trst_n/tms/tdi/tdo`（`dbg_top:32-35`）；缺 `tap_en`、`tdo_en` |
| `sys_apb_clk/rst_b` | I | 1 | APB | 高/低 | 集 表 8.1（p72） | 缺失 |
| `tdt_dmi_{psel,penable,pwrite,paddr[11:0],pwdata[31:0]}` / `{pready,pslverr,prdata[31:0]}` | O/I | 见手册 | APB | — | 集 表 8.3（p73） | 缺失：DTM→CDC→DM 直连 DMI（`dbg_top:99-160`） |
| `pad_tdt_sysapb_en` + `pad_tdt_dmi_*`（Slave） | I | 1 | APB | — | 集 表 8.4（p73） | 缺失 |
| `pad_core(x)_hartid[7:0]` | I | 8 | — | 静态 | 集 表 4.8（p45） | 缺失：`HART_ID_W=4` 无端口（`params_pkg.sv:241`）；`mhartid` 读 0（`csr.sv:630`） |
| `core(x)_pad_halted` | O | 1 | SYS | 高有效 | 集 表 4.8（p45） | 已实现：`dbg_halted_o`/`halted_o`（`core_top:155/217`，`:3874` 取 `dbg_mode_q`） |
| `pad_tdt_dm_core_unavail[N-1:0]` | I | 1/核 | ASYNC | 高=不可调试 | 集 表 4.8（p45） | 缺失 |
| `pad_tdt_dm_nextdm_base[31:0]` | I | 32 | — | 1KB 对齐 | 集 表 4.8（p45） | 缺失：DM `NEXTDM` 读 0（`rtl/debug/openpif_dm.sv:194`） |
| `pad/tdt_dm_{halt,resume}_req` 跨 cluster | I/O | 1 | SYS | 高有效 | 集 表 4.8（p45） | 缺失（单 cluster 不需要） |

调试功能面 as-built 限制（非集成端口，登记备查）：无 SBA（`openpif_dm.sv:13`）、
触发器只有寄存器面（`rtl/csr/pkg/openpif_csr_pkg.sv:409`）、`dcsr/dpc` 已有
（`rtl/csr/openpif_dbg_csr.sv:1`）、PB/ITR 注入在 core_top（`:148-153`）。

### 1.8 低功耗（集 §4.8 p46 表 4.9、§9 p74–p77）

| 信号 | 方向 | 位宽 | 时钟域 | 初值 | 依据 | as-built |
|---|---|---|---|---|---|---|
| `core(x)_pad_lpmd_b[1:0]` | O | 2/核 | SYS AXIM | `2'b11` | 集 表 4.9（p46）、表 9.1（p74） | **已实现**（t/w2pwr `af77763e00` + core_top 补丁）：cluster `core_pad_lpmd_b`；`LPM_EN=0`（默认）恒 `2'b11` |
| `cpu_pad_no_op` | O | 1 | SYS AXIM | 0 | 集 表 4.9（p46） | **已实现**：`= LPM_EN && 全核 lpmd==00 && 全核 !l2_busy`（`core_top` 补丁出 `l2_busy_o`） |
| `pad_cpu_l2cache_flush_req` / `cpu_pad_l2cache_flush_done` | I/O | 1 | SYS AXIM | 0 | 集 表 4.9（p46）、§9.2.4（p76） | **已实现**：core_top flush FSM → L2 `CMO_ALL/子操作=flush`；`done = cmo_done`（排空由 `no_op` 指示，与 §9.2.4 第 4/5 步一致）；req 拉低后下一拍落低 |
| `pad_core(x)_iso_en` | I | 1 | — | — | 集 表 4.9（p46） | **已实现**：cluster 接收并汇聚到 unused（手册：CPU 内无逻辑，SoC 预留） |

**SoC 顶层 tie-off 表（SI-A4，W1 已实现）** — `rtl/soc/openpif_soc.sv`

| 组 | 信号 | tie / 映射 | 理由 |
|---|---|---|---|
| DFT scan | `pad_yy_scan_enable`、`_icg_scan_en`、`_dft_clk_rst_b`、`_dft_clk_disable`、`_dft_ram_hold`、`_dft_mcp_hold`、`_dft_clk_sel` | 0 | 本波无 ICG/MBIST 对象（§1.10） |
| MBIST | `pad_yy_mbist_mode`、`_mbist_req`、`_mbist_rst_b` | 0 | 手册：MBIST 由 EDA 工具完成 |
| JTAG ICG | `pad_tdt_icg_scan_en` | 0 | 同上 |
| L2 init | `pad_cpu_l2cache_init_disable` | 0（接到 L2 `INIT_DISABLE`/`init_disable_i`） | SI-B6：置 1 跳过上电 INIT 扫描 |
| JTAG/DTM 输入 | `pad_tdt_dtm_tclk`、`_trst_b`、`_tms`、`_tdi` | 0 / 1（trst_b） | 无 DM/DTM 消费者 |
| JTAG/DTM 输出 | `pad_tdt_dtm_tdo`、`_tdo_en` | 0 | 同上 |
| DM 复位输出 | `tdt_dm_pad_ndmreset_n`、`_hartreset_n[N-1:0]` | 1 | 无 DM，保持无效电平 |
| DCP 输入 | `pad_slvif_*` | 0 | core 无 DCP 端口（§1.4）；SoC 顶层不引出 |
| LLP 输入 | `pad_llp_*` | 0 | core 无 LLP 端口（§1.5）；SoC 顶层不引出 |
| 低功耗 | `core(x)_pad_lpmd_b`、`cpu_pad_no_op`、`pad_core(x)_iso_en` | 已引出 | SI-B5（`LPM_EN` 默认 0，输出为既有常量） |
| TEE | `pad_cpu_mdbgen`、`pad_cpu_zdbgen`、`core(x)_pad_zoneid`、`_par_violation` | 已引出 | SI-B7（`TEE_EN` 默认 0，mdbgen=1/zdbgen=FFFF 全放行） |
| 观测 | `core(x)_pad_retire{0..5}`、`core(x)_pad_halted` | 已引出（6 lane superset） | §1.11 |

说明：上表 0/1 是功能模式下的 pad ring 常值；`pad_yy_scan_mode` 与
`pad_yy_scan_rst_b` 不是 tie 项，已接到复位同步器的 scan 旁路。

### 1.9 TEE（集 §4.9 p46 表 4.10、§7.3 p70 表 7.3）

| 信号 | 方向 | 位宽 | 时钟域 | 依据 | as-built |
|---|---|---|---|---|---|
| `pad_cpu_mdbgen` | I | 1 | SYS | 集 表 4.10（p46） | **已实现**（t/w2pwr `af77763e00` + core_top 补丁）：门控 halt/resume/step 与抽象 CSR/GPR/PB 访问；`TEE_EN=0` 恒放行 |
| `pad_cpu_zdbgen[15:0]` | I | 16 | SYS | 集 表 4.10（p46） | **已实现**：按 `mzoneid[3:0]` 选位；`TEE_EN=0` 恒 `16'hFFFF` |
| `core(x)_pad_zoneid[3:0]` | O | 4 | SYS | 集 表 4.10（p46） | **已实现**：core_top 镜像 `mzoneid[3:0]`（retire DM 写经同一 CSR 提交口）；SoC mode3 TB 写 0x7F5=5 后观测到 5 |
| `core(x)_pad_par_violation[4:0]` | O | 5 | SYS | 集 表 4.10（p46）、表 7.3（p70） | **已实现**：bit0 整数(L1D `lsu_parity_err`)、bit2 TLB(`mmu_parity_err`)、bit4 L1I(`fe_cer_valid`)；CSR/BPU 无奇偶源 tie 0 |

### 1.10 DFT（集 §4.10 p46–p48 表 4.11、§10 p78–p79 表 10.1、§7.4 p70、§8.1.4 p73）— 缺失

11 个输入全部无端口（`rg 'scan_en|scan_mode|icg_scan|dft_clk|ram_hold|mcp_hold|mbist' rtl` 无命中）：

| 信号 | 位宽 | 极性/功能模式 | 依据 |
|---|---|---|---|
| `pad_yy_scan_enable` | 1 | 高=扫描；不用接 0 | 集 表 10.1（p78） |
| `pad_yy_scan_mode` | 1 | 高=扫描模式；不用接 0 | 集 表 10.1（p78） |
| `pad_yy_icg_scan_en` | 1 | 功能模式接 0 | 集 表 10.1（p78） |
| `pad_yy_scan_rst_b` | 1 | 低有效 scan reset | 集 表 10.1（p78） |
| `pad_yy_dft_clk_rst_b` | 1 | 低有效，接 Power-Up Reset | 集 表 10.1（p78） |
| `pad_yy_dft_clk_disable` | 1 | 高=关闭 CPU/L2 相关 ICG | 集 表 10.1（p78） |
| `pad_yy_dft_ram_hold` | 1 | 高=shift，拉低 RAM CS | 集 表 10.1（p78） |
| `pad_yy_dft_mcp_hold` | 1 | 高=关 L2 RAM 分频时钟 | 集 表 10.1（p78）、（p79） |
| `pad_yy_dft_clk_sel` | 1 | 选分频/原始时钟 | 集 表 10.1（p79） |
| `pad_yy_mbist_mode` / `_req` / `_rst_b` | 1 | MBIST 模式/请求/复位 | 集 表 10.1（p79） |
| `pad_tdt_icg_scan_en` | 1 | tdt_dmi_top 的 ICG scan（功能 0，mbist 置 1） | 集 表 8.5（p73）、表 7.4（p70） |

注：RTL **无 ICG 单元**（`rg -i 'icg|gated_clk' rtl` 仅一处注释），`icg_scan_en` 当前无对象；
手册亦声明「RTL 不集成 MBIST，由 EDA 工具完成」（集 p78）。

### 1.11 观测与其他（集 §4.11 p48、§11 p80、§4.12 p49）

| 手册信号 | 方向 | 位宽 | 依据 | as-built |
|---|---|---|---|---|
| `core(x)_pad_retire{0,1,2}` + `_pc[39:0]` | O | 1/40 | 集 表 4.12（p48）、表 11.1（p80） | 已实现（超集）：6 lane（`core_top:209-214`）；手册 3 lane 只占前 3 |
| `core(x)_pad_mstatus[63:0]` | O | 64 | 集 表 4.12（p48） | 缺失：`csr_mstatus` 为内部信号（`core_top:4493` 接 CSR `o_mstatus`） |
| `pad_cpu_no_retire_threshold[63:0]` | I | 64 | 集 表 4.12（p48） | 缺失 |
| `cpu_debug_port` | O | 1 | 集 表 4.12（p48） | 缺失 |
| `pad_core[x]_mem_cfg_in[12:0]` / `pad_cpu_mem_cfg_in[12:0]` | I | 13 | 集 表 4.13（p49） | 缺失（SRAM 为参数化 `rtl/mem/openpif_sram_bb.sv`，无配置口） |
| 附加（本仓 superset） | O | — | — | `instret_o`/`mcause_o`/`halted_o`/`o_pmu_evt_pulse[63:0]`（`core_top:215-219`） |

---

## 2 地址 / 中断 / 复位映射

### 2.1 复位与启动

| 项 | as-built | 依据 |
|---|---|---|
| 复位方式 | 异步置位、低有效 `rst_n`；各模块头注「同步释放由顶层负责」，**顶层无同步器** → SoC 责任 | `core_top:119`、`rtl/bpu/openpif_bpu_top.sv:9` |
| 复位 PC | `boot_pc_i[63:0]`；tie 0 回落 `BOOT_PC_DFLT=RESET_VEC=0x8000_0000`；有效位 `VA_W=39`、bit0 必须 0 | `core_top:110-114,123,229-230`；`rtl/frontend/openpif_pc_gen.sv:66-67` |
| `mrvbr` | 0x7C7 只读镜像 = `rvba[39:1]` | `microarch/system.md:278` |
| 多核启动顺序 | 手册：先释放 `pad_cpu_rst_b`，再逐核释放 `pad_core(x)_rst_b`；本仓单核，顺序由 cluster 层保证（W1） | 集 §5.5.1/§5.5.2（p54） |
| `ndmreset`/`hartreset` | DM 有 `o_ndmreset`，无消费者 | `dbg_top:47` |

### 2.2 地址属性（集 §12 p81–p82）

as-built 用 **CSR 化的 8 段 base/size/attr（NAPOT）**，不是手册的编译期 `sysmap.h`：

| 段 | 用途 | base | size | 属性 | 证据 |
|---|---|---|---|---|---|
| 0 | tohost | `0x8000_1000` | 4 KB | IO/uncached | `rtl/mmu/openpif_sysmap.sv:22,135` |
| 1 | UART | `0x1000_0000` | 64 KB | IO/uncached（CSR 不可写，0x7C9 让给 `mcounterwen`） | `:23,8-12` |
| 2 | CLINT | `0x0200_0000` | 64 KB | IO/uncached | `:25,135` |
| 3 | PLIC | `0x0C00_0000` | 4 MB | IO/uncached | `:26,138` |
| 4 | BOOTROM | `0x0000_0000` | 64 KB | NC + idempotent | `:27` |
| 5 | DRAM | `0x8000_0000` | **128 MB** | cacheable/shareable | `:28,147-149` |
| 6/7 | 备用 IO | `0x4000_0000` / `0x5000_0000` | 64 KB | IO | `:29` |

- CSR 窗口：0x7C8–0x7CF（M 态，每段 64 bit，`[8:0]` attr、`[14:9]` size、`[42:15]` base），
  段 CSR 重写触发全 TLB flush（`:44-72`）。
- **无命中默认 Device**（`rtl/mmu/openpif_mmu_pma.sv:24`），手册写「不在 8 段内默认可缓存」（集 p81）
  → 语义相反，见 SI-B9。
- 已知地址冲突：`MCER`(0x7C8) 与 sysmap 段 0 同址（`rtl/csr/openpif_ecc_report.sv:16-20`，I-248）。
- 粒度：段边界 4 KB（`size` 指数 0 = 4 KB），与手册「高 28 位、4 KB 对齐」等价（集 p81）。

### 2.3 中断源与路由

| `mip` 位 | 源 | CPU 侧入口 | 生产方（目标态） | 依据 |
|---|---|---|---|---|
| 1 | SSIP | `irq_src_i[1]` | CLINT `ss_int`（S 模式可写） | 集 表 7.1（p69） |
| 3 | MSIP | `irq_src_i[3]` | CLINT `ms_int`（只读） | 集 表 7.1（p69） |
| 5 | STIP | `irq_src_i[5]` | `stimecmp` 比较或 CLINT `st_int` | 集 表 7.1（p69）；`csr.sv:226-231` |
| 7 | MTIP | `irq_src_i[7]` | CLINT `mt_int` | 集 表 7.1（p69） |
| 9 | SEIP | `irq_src_i[9]` | PLIC `se_int` | 集 表 7.1（p69） |
| 11 | MEIP | `irq_src_i[11]` | PLIC `me_int` | 集 表 7.1（p69） |
| 13 | LCOFIP | `irq_src_i[13]` | PMU 溢出（`mhpmevent` OF） | `system.md:194-206` |
| 16 | MCIP | `irq_src_i[16]` OR `ecc_mcip` | L1D ECC fatal | `core_top:4462`；`ecc_report.sv:328` |

优先级（高→低）：MCIP(16) → MEI(11) → MSI(3) → MTI(7) → SEI(9) → SSI(1) → STI(5) →
LCOFI(13) 及各降级版本（`microarch/system.md:194-206`）。

`mtime_i` 是**已同步**的 64 bit 系统计数（手册 `pad_cpu_sys_cnt`，集 p44/p71），本核
只做 `time` CSR 读与 `stimecmp` 比较（`csr.sv:636`、`:226-231`），不生成 MTIP。
L2 ECC 致命错误按手册建议接 PLIC 源 1（集 表 4.7 p44），当前 `ecc_l2_irq` 未接线（SI-B10）。

### 2.4 PIC 寄存器窗口（目标态）

| 项 | 目标 | 依据/理由 |
|---|---|---|
| 窗口基址 | `pad_cpu_apb_base[39:0]`，低 27 位为 0（128 MB 对齐） | 集 表 4.7（p44） |
| CLINT | 64 KB 窗口（寄存器偏移到 `0x400f_ffc`，窗口按 A-19 取 128 MB 内的偏移式） | A-19；`spec/ip/interrupt_bus.md §1.1` |
| PLIC | 4 MB–128 MB 窗口，claim 读必须精确到 `+0x0020_0004` | A-19；`microarch/l2_bus.md §9.6`（I-126） |
| 访问通路（待决 P-1） | 方案 A：PIC 作为 AXI4/LLP 从设备挂在系统总线（复用 NC 路径）；方案 B：新增 CPU 侧 `ciu_pic_*` APB 主口 | 当前 RTL 无 APB 主口；NC 读已支持精确字节地址（`l2.sv` I-126） |

---

## 3 缺口表

统计：**24 项 = 阻断 4 / 影响功能 12 / 仅验证 8**。
「实现方案」只给模块/端口/参数落点，不含代码。

### 3.1 阻断 SoC 集成（4）

| ID | 需求（页码） | 当前状态（证据） | 缺口说明 | 实现方案 | 验证方法 |
|---|---|---|---|---|---|
| SI-A1 | 集 §4.2.1–4.2.3 单/双 cluster（p34–p36）、§4.6 `hartid[7:0]`（p45）、§5.5.1 多核启动（p54） | 部分：仅单 hart `openpif_core_top`（`rtl/core/openpif_core_top.sv:97,117-219`）；`rtl/cluster/` 为空；`mhartid` 恒 0（`rtl/csr/openpif_csr.sv:630`）；无 hartid 端口，`HART_ID_W=4`（`params_pkg.sv:241`）；多 hart 仅 TB 两实例（`verification/tb/integration/cluster/tb_cluster_2hart.sv:152-163`） | 无 cluster 顶层；核无法区分自身 ID → PLIC/CLINT/DM 选核全错 | 新增 `rtl/cluster/openpif_cluster.sv`（`N_CORES`、`HART_BASE`、`RVBA[N-1:0][39:0]`、每核 `rst_b`、irq 聚合）；`core_top` 增 `hartid_i[HART_ID_W-1:0]` → `mhartid`；`HART_ID_W` 缺省 4→8 | 扩展 `tb_cluster_2hart`（mhartid 回读/不同 boot_pc/独立复位）；`m4_mhartid`、`m4_smp_basic` 回归；lint 门禁 |
| SI-A2 | 集 §4.6（p44）、§7 全章（p69–p71）、§5.1–5.2（p50–p51） | 缺失：`rtl/` 无 `*pic*/*plic*/*clint*` 模块（`rg '^module .*(pic\|plic\|clint)'` 无命中）；仅 17 位 `irq_src_i`（`core_top:126`）；无 APB 主口；L2 ECC 源未接（`ecc_report.sv:73` 产出，`core_top:4715` 悬空） | 无中断控制器 → 无 timer/外部中断/IPI，OS 不可用 | 新增 `rtl/pic/openpif_pic_top.sv`：PLIC（1023 源/32 级/claim）+ CLINT（MSIP/MTIMECMP/STIMECMP，256 核），按 `spec/ip/interrupt_bus.md §4.1` 拆 `plic_gw/arb/target`、`clint`、`pic_sync`；输出 6 路/核 → SoC 汇总进 `irq_src_i` 位；寄存器窗口走系统总线（P-1 方案 A） | regmap 断言（表 10.1/10.2）+ claim/threshold/优先级/电平脉冲用例 + mtime 比较用例；`plic_int`/`didt_wfi_novec` 官方用例；中断重入 SVA |
| SI-A3 | 集 §4.3（p37–p38）、§5.2–§5.5（p51–p56） | 部分：仅 `clk_i`/`sys_clk_i`/`rst_n`（`core_top:117-119`）；`sys_clk_i` 只进总线桥（`:3230`；`rtl/bus/openpif_bus_cdc.sv:5-20` 的 RATIO 旁路/异步 FIFO）；无 `axim_clk_en`/`slvif_clk_en`；无 `sys_apb_clk/rst_b`；顶层无复位同步器；无 scan 复位选择 | 分频总线/独立 APB 域无法按手册接入；复位亚稳态责任无归属 | cluster pad 层实现 2/3 级异步复位同步释放；`openpif_bus_cdc` 增 `axim_clk_en_i`（RATIO=1 旁路，>1 用 clk_en 采样）；`dbg_top` 增 `sys_apb_clk/rst_b` 并改 DM 时钟；`scan_mode` 时复位选 `scan_rst_b` | 复位顺序 TB（cluster 先于 core 释放；同步器无 X）；`l2_cdc_ratio` N=1/2/3/5/8 扩展 clk_en 模式；SVA：core 释放时 cluster 复位已为 1 |
| SI-A4 | 集 §4.1 命名（p33）、§4.3–§4.12（p37–p49） | **已实现（W1）**：`rtl/soc/openpif_soc.sv` 用手册 pad 命名 + `_fabric`/`_port`/`_axim_merge`；命名映射与 tie 表见 §1.2/§1.6/§1.8；`pad_core_hartid` 作 strap 校验（cluster 参数推导）；`pad_cpu_l2cache_init_disable` 接受但 L2 仍无端口 | 遗留：`pad_slvif_*`/`pad_llp_*` 无 core 端口；L2 init_disable、多核 hartid 直连属 SI-B3/B4/B6/B12 | （原方案）cluster pad 层 + tie 表 + l2cache_init_disable | `verification/tb/integration/soc` 三场景（hello/PLIC 唤醒/双核 rvba）全绿 + SoC lint 0 error |

### 3.2 影响功能（12）

| ID | 需求（页码） | 当前状态（证据） | 缺口说明 | 实现方案 | 验证方法 |
|---|---|---|---|---|---|
| SI-B1 | 集 §6.1（p57）、§6.2.1.1（p58）、§6.2.2.1（p59）、§4.4 LP 通道（p40） | **已实现（W2，默认档逐位不变）**：`BUS_ID_W` 主口全链路参数化（pkg 默认 4、可配 8；bus/master/cdc/l2/l2_top 端口全用 `ID_W`，L2 内部 4-bit ID 码在边界零扩展）；`BUS_WRAP4_EN=0` 默认，开启后 4 拍行填充读发 WRAP4（单拍强制 INCR、写恒 INCR）；`BUS_OUT_REG=0` 默认，开启后 AR/AW 各 1 级出栈寄存器；`BUS_LP_CHAN_EN=0` 默认（csysack/cactive 恒 1），开启后 `csysreq` 为排空请求、总线空闲同拍 `csysack`、`cactive=~idle` | 仍为手册子集：无 exclusive/FIXED；outstanding 8/8（手册 7n+7n+42 是系统级上限，单核不取满） | (1) 冻结子集契约；(2) 参数化 ID/WRAP4/低功耗通道/出栈寄存器 | `verification/tb/unit/l2/tb_l2_bus_axi_feat`（73 checks，ID_W=8 + 全开关）+ 参考 TB 全量例 cycles 不变 |
| SI-B2 | 集 §6.1（p57）、§4.4 ACE 段（p40–p41） | 部分：有 `ardomain/arsnoop/awbar/awdomain/awsnoop`（`core_top:171-191`；`bus_axi_master.sv:157-171`；编码表 `bus_pkg.sv:37-59`）；无 AC/CR/CD/rack/wack（`rg` 无命中）；DVM 未实现（`microarch/l2_bus.md §14`） | 只能 ACE-lite，无系统级一致性参与能力 | 单 cluster 保持 ACE-lite；多 cluster 在 `bus_axi_master` 增 AC/CR/CD + snoop 响应状态机，DVM 与目录按 `l2_bus.md §14` M4 项 | ACE VIP snoop 场景（ReadShared/ReadUnique/MakeInvalid/CMO）+ 双 cluster litmus；先做编码断言 |
| SI-B3 | 集 §4.5 表 4.6（p41–p43）、§6.3 表 6.6（p63） | **已实现（W2）**：`rtl/bus/openpif_dcp_slave.sv`（AXI4 从口，`DATA_W=32/64/128`、5-bit ID、每方向 8/8 outstanding、INCR、`LEN∈{0,3}`、`SIZE=100`、`CACHE∈{1111,1011,0111}`、`LOCK=0`、对齐与 LEN=3 WSTRB 全 1 检查→SLVERR；后端 32 B 写/64 B 行读）；`openpif_l2_top` 增 `pad_slvif_*`/`slvif_pad_*` 与 LP 端口，CIU 前置 owner 仲裁把 core CMO 与 DCP 分时复用到 L2 CIU 并按 owner 分流响应；`DCP_EN=0`（pkg 默认）时不例化、端口常量 | core_top/SoC 顶层 pad 接线需应用 W2 的 `core_top` unified diff；DCP 按同步 1:1 时钟集成（RATIO>1 的 DCP CDC 未实现）；CACHE 分配策略未细分（`1011/0111` 与 `1111` 同路径）；L2 refill 错误无 CIU err 位，DCP RRESP 仅反映准入检查 | (1) AXI4 从口 + 准入检查 + ID/outstanding tracker；(2) 挂 L2 CIU 请求/响应通道；(3) `DCP_EN` 默认 0 | `verification/tb/unit/l2/tb_l2_dcp{,_w64,_w32}`（188/156/140 checks）+ `tb_l2_dcp_l2`（56 checks：非法 CACHE→SLVERR、8/8、ID 隔离、与 L1D 并发） |
| SI-B4 | 集 §6.4（p65–p68 表 6.10） | 缺失：仅 `LLP_RD/WR_OSTD=4`（`params_pkg.sv:274-275`），无模块/端口 | 外设只能走主口 NC 路径，无 base/mask 译码与低延时通道 | 新增 `rtl/bus/openpif_llp_master.sv`：AXI4 master、`LEN=0`、`SIZE=0..4`、8-bit ID（`{coreid,class}`）、`base/mask` 命中、1:N `llp_clk_en`；L2 NC 路径按命中分流 | AXI VIP + outstanding 计数 + base/mask 边界 + 与主口 ID 不重叠断言 |
| SI-B5 | 集 §4.8 表 4.9（p46）、§9（p74–p77） | **RTL 已实现**（t/w2pwr `af77763e00` + `spec/design/patches/si-b5-b6-b7-core-top.patch`）：cluster `core_pad_lpmd_b`/`cpu_pad_no_op`/flush/iso 全部引出；core_top 补丁接 `trap_sleep`（WFI 退休 → `wfi_q`）出 `lpmd_b`、出 `l2_busy`；`LPM_EN=0` 默认逐位不变。TB：`verification/tb/unit/lpm_tee` 35 checks + SoC mode3（WFI→00、定时器唤醒→11）。ICG 仍由综合/DFT 插入。原缺失证据：无端口、`busy_o` 进 unused | SoC 无法做 clock/power gating 决策与握手 | `core_top` 出 `core_lpmd_b[1:0]`（sleep→00，否则 11）；cluster 出 `cpu_no_op`（全核 00 且 `!l2_busy`）、`l2cache_flush_req/done`（复用 CMO_ALL）、`iso_en` 直通；ICG 由综合/DFT 插入 | WFI 唤醒（中断/调试/snoop）+ lpmd 时序断言；UPF/门级用例（集 §3.2.5 p25） |
| SI-B6 | 集 §4.3 `l2cache_init_disable`（p37）、§9.1（p74）、§9.2.4（p76） | **RTL 已实现**：L2 `INIT_DISABLE` 参数（默认 0）+ 补丁的 `init_disable_i` 引脚（SoC pad 直通）；cluster flush_req → core_top FSM → L2 `CMO_ALL` 子操作=flush，done 在 CMO 完成拍（排空由 `cpu_pad_no_op` 单独指示，符合手册第 4/5 步）；SoC mode3 实测 req→done→req 拉低→done 落低 | 下电前无法确认 L2 已清空；不能跳过上电 INIT 扫描 | cluster 把 flush_req 接 L2 `CMO(flush, ALL)`（`L2_CIU_SELF_CMO_ALL`，`l2_pkg.sv:52`），`flush_done = cmo_done && !busy`；`init_disable` 参数跳过 INIT | flush 后 `busy=0` + 后门确认无旧行；req→done 时序断言 |
| SI-B7 | 集 §4.9 表 4.10（p46）、§7.3（p70） | **RTL 已实现**：cluster TEE pad 引出；core_top 补丁门控 DM/CSR/PB 调试访问（mdbgen 或 zdbgen[zoneid]）、镜像 `mzoneid[3:0]` 出 zoneid、5 位 par_violation（整数/TLB/L1I 有源）。TB：`tb_core_tee_pwr` 10 checks（mdbgen=0 拒绝）、SoC mode3 zoneid=5。`TEE_EN=0` 默认全放行 | 无法上报 zone/篡改；安全调试不可动态门控 | `core_top` 增 `mdbgen_i`/`zdbgen_i[15:0]` → DM/CSR 鉴权；出 `zoneid_o[3:0]`、`par_violation_o[4:0]`（整数/CSR/TLB/BPU/L1I 分类）；cluster 层 OR 汇总 | mzoneid 读写 + TEE 越权 + 注错触发 par_violation；DM 鉴权用例 |
| SI-B8 | 集 §4.7 表 4.8（p45）、§8（p72–p73） | 部分：DTM→CDC→DM→hook 已实现（`dbg_top:32-47,99-160`；`core_top:129-166`）；`halted`=`dbg_mode`（`core_top:3874`）；缺 `sys_apb_*`、`tap_en`、`tdo_en`、DMI APB、SYSAPB、`core_unavail`、`nextdm_base`、跨 cluster halt；`o_ndmreset` 无消费；无 SBA（`openpif_dm.sv:13`） | 单 cluster JTAG 可用；APB 拓扑/多 cluster/复位请求/SYSAPB 不可用 | `dbg_top` 增 `sys_apb_clk/rst_b`、`tap_en`、`tdo_en`；新增 `openpif_dmi_apb_master`（`psel[N-1:0]`/`pready[N-1:0]`）与 `openpif_sysapb_slave`（可选）；`core_unavail_i` 门控 halt；`nextdm_base_i` 接 DM NEXTDM；`hartreset_n/ndmreset_n` 进 cluster 复位 | TAP/DMI 序列回归（`verification/tb/unit/core/tb_core_dbg.sv`）+ 多 cluster psel 路由 + core_unavail 拒 halt 断言 |
| SI-B9 | 集 §12（p81–p82） | 部分：`openpif_sysmap` 8 段 CSR（`rtl/mmu/openpif_sysmap.sv:74-78,135-146`）、`mmu_pma` 组合译码（`rtl/mmu/openpif_mmu_pma.sv:33-60`）；默认 DRAM 128 MB（2^15，`:149`）；无命中默认 **Device**（`:24`）而手册默认 cacheable（p81）；段 1 不可写（`:8-12`）；0x7C8 MCER 冲突（`ecc_report.sv:16-20`） | 大镜像落 Device 慢路径；手册默认语义相反；无 `sysmap.h` 生成器；MCER 回读不可用 | ~~扩大默认 DRAM 段到实际内存窗口~~ **已实现**（2^11→2^15，`1bc3a1ead`，随 t/bootfix 并入 `4db3af8ab`）；提供 `utils/gen_sysmap.py` 从 `SYSMAP_BASE_ADDRi/FLAGi` 生成段初值；解决 0x7C8 归属（改段 0 base 或 MCER 地址） | 每段上下界 ±4 KB 属性用例 + 默认段外访问断言 + 生成器 diff；`m5_ecc` MCER 回读 |
| SI-B10 | 集 §4.6（p44，L2 ECC 建议接 PLIC 源 1）、§7.1（p69） | 部分：MCIP 已并 `irq_src_i[16]`（`core_top:4462`）；`ecc_l2_irq` 产出（`ecc_report.sv:73,329`）但悬空（`core_top:4715`） | L2 ECC 致命错误无法作为中断上报 | PIC 落地后接源 1；在此之前提供 `o_l2_ecc_irq` 观测口；`irq_src_i` 保留位给 SoC 自定义 | L2 ECC 注入→PLIC 源 1 pending→claim 用例；MCIP/L2 IRQ 位隔离断言 |
| SI-B11 | 集 §4.12 表 4.13（p49） | 缺失：`rg mem_cfg rtl` 无命中；SRAM 为参数化 `rtl/mem/openpif_sram_bb.sv`（无配置口） | SoC 无法向 SRAM wrapper 注入测试/修复位 | 增 `MEM_CFG_IN[12:0]` 参数 + 端口，透传到 `openpif_sram_bb` 新增的 `mem_cfg_i`（bit 映射见 `spec/ip/params.md §7.1`） | 两档 elaborate + wrapper 引脚波形断言 + 功能模式全 0 等价性回归 |
| SI-B12 | 集 §4.3 `rvba[39:0]`（p37）、§5.5.3（p56） | 已实现（单核）：`boot_pc_i`（`core_top:123`）、tie0 回落（`:229-230`）、bit0 约束（`pc_gen.sv:66-67`）；缺 cluster 数组与 SoC 侧检查 | 多核各自启动地址无法表达；bit0 非法无端口级告警 | cluster 增 `rvba[N-1:0][39:0]`，映射 `boot_pc_i={24'b0,rvba}`（rvba 本身为 bit0=0 的字节地址；`mrvbr=rvba[39:1]`，system.md §10 / IM p37）；SoC 断言 `rvba[0]==0`；文档化「tie0 回落参数」非手册行为。**已实现**：`rtl/cluster/openpif_cluster.sv`（t/cluster `507eb2d7`，双核 TB 6/6） | 双核不同 rvba 启动 + tie0 回落 + 非法 rvba 断言/告警 |

### 3.3 仅验证 / 签核（8）

| ID | 需求（页码） | 当前状态（证据） | 缺口说明 | 实现方案 | 验证方法 |
|---|---|---|---|---|---|
| SI-C1 | 集 §4.10（p46–p48）、§10（p78–p79）、§7.4（p70）、§8.1.4（p73） | 缺失：11 个 DFT 端口无（`rg` 无命中）；RTL 无 ICG（仅注释 `rtl/mmu/openpif_l2tlb.sv:358`） | 无法做扫描插入/ATPG 对接 | pad 层加 11 端口；`scan_mode/rst_b` 进复位选择；`ram_hold/mcp_hold` 接 `openpif_sram_bb` 的 cen/时钟旁路；`mbist_*` 只做端口与 tie（EDA 集成） | DFT 模式 smoke（scan_mode=1 走 scan_rst_b、RAM 不选中）+ 门级 ATPG 接口检查 |
| SI-C2 | 集 §4.11 表 4.12（p48）、§11 表 11.1（p80） | 部分（超集）：6 lane retire + instret/mcause/halted/PMU（`core_top:209-219`）；缺 `mstatus[63:0]` 镜像（内部 `csr_mstatus`，`:4493`）、`no_retire_threshold`/`cpu_debug_port` | SoC 观测缺 mstatus 与「长期无退休」标志 | `core_top` 出 `o_mstatus`（直连 `csr_mstatus`）、`no_retire_threshold_i[63:0]`、`debug_port_o`（`>=` 判据，0=关闭）；cluster 层按手册改 `retire0..2` 名（取前 3 lane） | 观测 TB（阈值拉高/关闭）+ mstatus 与 CSR 读回一致断言 |
| SI-C3 | 集 §13/§13.1（p82） | out-of-scope：无门级流程/库；`spec/ip/params.md §6-7` 列的 `openpif_obs/dft/pma_cfg/sram_macro` 在 openpif 树不存在 | 门级 X 传播无流程 | 在 PD/门级流程文档补「标准单元 Q 初值 deposit」步骤（非 RTL）；用 `openpif_sram_bb` 的 `INIT_ZERO`（`:26`）抑 X | 门级 smoke（复位后无 X）+ 与 RTL 对拍前 10k 拍 |
| SI-C4 | 集 §5.4.2（p53–p54） | 部分：L2 延时参数化（`params_pkg.sv:264-267`；`l2_bus.md §5`）；无 CCR2 运行期配置；SDC 是否含 multicycle = UNKNOWN | 大 L2/省电档下的多周期路径未约束 | 需要时补 `create_generated_clock` + `set_multicycle_path`（按手册示例）；CCR2 延时字段或参数固定 | STA 路径检查 + `L2_DATA_LAT` 2/3 档回归 |
| SI-C5 | 集 §5.2/§5.3（p51–p52）、§5.4（p53） | 部分：`BUS_CLK_RATIO=1` 缺省（`params_pkg.sv:276`）；`bus_cdc` 支持旁路/FIFO（`bus_cdc.sv:5-20`）；`l2_cdc_ratio` 用例记 N=1/2/3/5/8（`l2_bus.md §13`） | 1..8 全档与 clk_en 模式未纳入常态回归 | 全档回归 + CDC 结构检查（gray 指针/两级同步） | `l2_cdc_ratio` 全档 + CDC lint/结构断言 |
| SI-C6 | 集 §4.4（p38–p41）、§12 表 12.1（p81）、§4.5 vs §6.3、§8.1.3 表 8.4（p73） | 手册内部不自洽（rresp[3:0] vs bresp[1:0]；表 12.1「可缓存/不可缓存外设」同 SO/C；DCP 两表不一致；SYSAPB paddr 二选一）；已在 `spec/design/assumptions.md` A-19/A-21/A-23 记档 | 口径不冻结会在集成评审反复 | 本 spec §4.2 逐条冻结 as-built 口径 | 文档一致性检查（引用核对）+ 对应用例只测 as-built |
| SI-C7 | 集 §13.1（p82）、§10 表 10.1（p78） | `openpif_sram_bb` 无复位口（`:12-14`）；`INIT_ZERO` 控制 SIM 初值（`:26`）；无 hold 口 | 门级 X 传播/scan shift 期间 RAM 输出污染 | 随 C1 增 `ram_hold/mcp_hold`；SIM `INIT_ZERO=1`、门级缺省 0 | 门级 X 检查 + hold 期间 `cen=0` 断言 |
| SI-C8 | 集 §4.1（p33）、§6.1（p57）、§5.5（p54） | 缺 SoC 级 pad 检查：现有 TB 只到 core/cluster 内部（`verification/tb/integration/cluster/`） | 集成级协议/复位顺序/tie-off 无门 | 扩 `verification/tb/integration`：AXI VIP 协议检查、复位顺序 SVA、未用输入 tie 检查、DCP/LLP VIP 冒烟 | `verification/tb/integration/cluster` 扩展 + lint gate |

---

## 4 与现有 spec 的差异与待决项

### 4.1 取证口径

- **A-16**：R3S1 集成手册无公开件，本文全部页码取证自 R2S1（82 页）；与 R3S1 用户手册
  冲突处以用户手册为准（`spec/design/assumptions.md#A-16`）。
- 页码换算：印刷页 = PDF 页 − 6（例：§4.3 = PDF p37 = 印刷 p31）。

### 4.2 手册承诺 vs as-built（逐条冻结）

| # | 手册条目（页码） | as-built | 处置 |
|---|---|---|---|
| D-1 | ACE 模式含 AC/CR/CD、rack/wack（p40–p41） | 仅 ACE-lite（`core_top:171-191`） | 单 cluster 接受；多 cluster 列 SI-B2/W3 |
| D-2 | 主口 `awbar[1:0]`（p40） | `m_awbar[2:0]`（`core_top:190`、`l2_top:115`） | 保留 3 bit（ACE5 编码）；SoC 高位绑 0，登记差异 |
| D-3 | 主口支持 WRAP4/exclusive（p57） | WRAP4 已可选（`BUS_WRAP4_EN=1`，单拍/写仍 INCR）；exclusive 用于 NC AMO/LR-SC（`arlock/awlock` 由 LSU 锁口驱动，I-170/I-171），AXI4 与 ACE-lite 两档均可用（AxLOCK + EXOKAY；`g_axi4_attr_chk` 只查 ACE 专属 snoop/domain，不查 lock） | 接受子集；SoC 需保证互连/Slave 有 exclusive monitor | SI-B1 已落地 WRAP4 参数；SI-B2/I-170 已落地 exclusive 用法 |
| D-4 | outstanding 7n+7n+42 / 8n+12n+32（p58–p59） | 8 读/8 写（`BUS_RD_OSTD/BUS_WR_OSTD`，主口 `AxID` 每通道 8 码） | 单核取 8/8；手册系统级上限不适用 | 维持；SI-B1 已核对 ID 表 |
| D-5 | ARID/AWID 8 bit（p58–p59） | 默认 4 bit；`BUS_ID_W=8` 可配（bus/master/cdc/l2/l2_top 全链路 `ID_W`，L2 内部码零扩展） | 默认保持 4 bit 以逐位等价；8-bit 档需重建 SoC 端口宽度 | SI-B1 已参数化 |
| D-6 | `csysreq/csysack/cactive` 低功耗通道（p40） | 已实现：`BUS_LP_CHAN_EN=0` 时 csysack/cactive 恒 1（手册复位值），=1 时 csysreq 排空请求、空闲同拍 ack、`cactive=~idle` | 手册方向为 SoC 输入 csysreq；core_top/SoC pad 需应用 W2 diff | SI-B1 已实现 |
| D-7 | `pic_clk` = `pll_cpu_clk` 二分频，与 `clusterx_clk` 异步（p51） | 无 PIC | SI-A2/W1，由 `pic_sync` 实现 |
| D-8 | 时钟同步靠 `axim_clk_en/slvif_clk_en` 采样（p51–p53） | 异步 FIFO 桥（`bus_cdc.sv:5-20`），RATIO=1 旁路 | 保留 FIFO（已验 `l2_cdc_ratio`）；clk_en 作为可选输入（SI-A3），差异记 A-xx 待登记 |
| D-9 | 复位三级同步、scan 旁路（p54） | 无顶层同步器；各模块「同步释放由顶层负责」 | SI-A3（W1） |
| D-10 | `sysmap.h` 编译期 8 段、区间外默认 cacheable（p81） | CSR 8 段、区间外默认 Device（`mmu_pma.sv:24`） | SI-B9/W2；生成器转换口径 |
| D-11 | `pad_cpu_apb_base` 低 27 位 0、`base2` 静态（p44） | 无 strap；PIC 基址由 sysmap/参数 | SI-A2/W1 |
| D-12 | 观测 retire0..2 + mstatus（p48/p80） | 6 lane 超集；无 mstatus | SI-C2/W3 |
| D-13 | DFT 11 信号、ICG scan（p46–p48/p78–p79） | 无端口、无 ICG | SI-C1/W2；ICG 由综合插入 |
| D-14 | 门级无复位寄存器 deposit（p82） | 无门级流程 | SI-C3/W3（流程项） |
| D-15 | TEE `zdbgen[15:0]` 的 16 zone（p46） | `mzoneid[43:0]` 只存 ID，无 zone 数组 | SI-B7/W3；zone 数待 P-5 定 |
### 4.3 与现有 spec 的差异（补充）

| 现有文档 | 其表述 | 本 spec/as-built | 处置 |
|---|---|---|---|
| `spec/ip/interrupt_bus.md` | 中断源/PLIC 寄存器映射 | 与本 spec §2.3/§2.4 一致 | 以 interrupt_bus.md 为寄存器准绳 |
| `spec/ip/csr.md` | `mtime` 由集成层提供（A-152） | 与 `mtime_i` 一致 | 无冲突 |
| `microarch/l2_bus.md §9` | AXI 子集（INCR/ID4/LEN∈{0,3}） | 与本 spec §1.3 一致 | 以 l2_bus.md 为总线行为准绳 |
| `spec/ip/debug.md` | DM/DTM 功能面 | 本 spec §1.7 为端口面 | 互补 |
| `spec/design/assumptions.md` A-16/A-19/A-21/A-23 | 手册冲突口径 | 本 spec §4.2 D-1..D-15 逐条冻结 | 新增条目时同步登记 |

## 5 实施波次

| 波次 | 项 | 说明 | 判据 |
|---|---|---|---|
| **W1（阻断）** | SI-A1 cluster 顶层 + hartid/rvba | `rtl/cluster/openpif_cluster.sv`：N_CORES、HART_BASE、RVBA[N]、每核 rst_b；`core_top` 增 `hartid_i`（HART_ID_W 4→8 缺省兼容）；双核 TB | 单核等价（参考 TB 19）+ 双核 TB 全绿 + lint 0 新增 |
| W1 | SI-A2 PIC（PLIC+CLINT） | `rtl/pic/openpif_pic_top.sv`：PLIC 1024 源/2N 上下文 + CLINT（msip/mtimecmp/mtime）+ AXI4 slave 寄存器窗口 + 每核 6 路中断；pending 写 1 置位 + W1C；claim 精确偏移 | 寄存器/优先级/claim/CLINT 用例全绿 + 中断唤醒冒烟 |
| W1 | SI-A3 复位同步/clk_en/sys_apb | `rtl/common/openpif_rst_sync.sv`（异步置位/同步释放/scan 旁路）；`bus_cdc` 增 `axim_clk_en`（RATIO=1 旁路、USE_CLK_EN 可选）；`dbg_top` sys_apb 域（USE_SYSAPB 缺省 0 等价） | 参考 TB 19 + 新 TB + 缺省路径逐位等价 |
| W1 | SI-A4 pad 层命名与 tie-off | **已实现**：`rtl/soc/` 顶层 pad 命名映射、tie-off 表（§1.8）、PIC 窗口译码/多核合并；`l2cache_init_disable` 端口仍缺（SI-B6） | `verification/tb/integration/soc` 三场景全绿 + SoC lint 0 error |
| **W2（功能）** | SI-B1..B12 | AXI 特性（8-bit ID/WRAP/exclusive/cactive）、ACE 全协议、DCP 从口、LLP 主口、低功耗（lpmd/no_op/flush/iso）、TEE 端口、调试 APB/DMI/SYSAPB、sysmap 默认语义、L2 ECC 中断、mem_cfg、多核 rvba 数组 | 各项：AXI/ACE VIP 协议检查 + 用例 + 断言 |
| **W3（验证/签核）** | SI-C1..C8 | DFT 11 信号+scan 复位选择、观测（mstatus/阈值）、门级 deposit、CDC 全档回归、手册矛盾冻结、pad 级集成检查 | 门级 smoke + 全档回归 + 文档一致性 |

## 6 实施状态跟踪

实施状态以 `plan/ongoing/soc_integration.tsv`（按 SI-ID 一行：id / status / commit / evidence）为准；本文件只定义契约与判据。状态词：`open` / `in-progress` / `done` / `blocked` / `na`。
