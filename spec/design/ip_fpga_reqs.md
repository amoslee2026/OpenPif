---
title: OpenPif（原 OPENPIF）CPU IP — FPGA 需求 IP 侧落地矩阵
type: composite
purpose: spec
audience: both
direction: output
status: implemented（IP 侧；板级项 n/a-board）
created: 2026-12-02
tags: [fpga, requirements, ip, 可观测性, ace]
section_meta: []
---

## 快速导航

| 节 | 内容 |
|---|---|
| §1 | 逐 REQ 落地表（状态/落点/证据） |
| §2 | FPGA 配置参数核对 |
| §3 | 与集成手册 R2S1 的对照 |
| §4 | 验证证据 |
| §5 | 板级 / 跨 owner 待办 |

# OpenPif（原 OPENPIF）CPU IP — FPGA 需求 IP 侧落地矩阵

**范围。** 本文件只覆盖 **IP 侧**（`rtl/`、`verification/tb/`、`spec/`）。板级工程（Vivado 工程、
BSCANE2、ILA 例化、bitstream/USERID、openocd 配置、资源/Fmax 报告）不在本单范围；
对应验收项标 `n/a-board`，不伪造数字。需求源：
`inputs_docs/ip_requirements_fpga.md`（REQ-CLK/RST/BOOT/BUS/IRQ/TIME/DBG/RES/FMAX/OBS/DLV）。

**状态词。** `implemented` = IP 内已落地并有仿真/机检证据；`parameterized` = 能力由参数
提供、配置档由集成方选择；`implemented-existing` = 本单之前已具备、本单只核对并记录证据；
`pending-main` = 改动属其他 owner，diff 已提交、待主线合并；`n/a-board` = 验收只能在
板级/综合报告完成；`out-of-scope` = 本波未实现，FPGA 档不使用。

## 1. 逐 REQ 落地表

| ID | IP 侧状态 | 实现落点 | 证据 |
|---|---|---|---|
| REQ-CLK-01 | implemented（接口） / n/a-board（时序） | 核内 `clk_i`/`sys_clk_i` 同源；`BUS_CLK_RATIO=1` 时 bus CDC 旁路（`rtl/bus/openpif_bus.sv`，`rtl/bus/openpif_bus_cdc.sv`） | 参考 TB 全量例（100 MHz TB）全绿；WNS 属板级 |
| REQ-CLK-02 | implemented | 全 `rtl/` 无器件原语 | `rg -n "MMCME|BUFG|PLLE2|PLL_BASE|PLL_ADV|IBUFG|ODDR|IDDR" rtl/` → 0 命中（VERIFIED）。`pll_cpu_clk` 只是端口名，不是原语实例 |
| REQ-RST-01 | implemented | `openpif_rst_sync`（异步置位/同步释放/scan 旁路，`rtl/common/openpif_rst_sync.sv:24`）；cluster 全局 2 级 + 每核 2 级（`rtl/cluster/openpif_cluster.sv:126-149`）；`boot_pc` 稳定性 SVA（`cluster:317-329`） | tb_soc `--assert` 两档（默认 / `-DQY_BOOT_PC_4K`）0 断言失败 |
| REQ-RST-02 | implemented | 核/SoC 复位不依赖 PS 或外部处理器；纯 PL 逻辑 | 同上；无 PS 引用 |
| REQ-BOOT-01 | implemented（strap+SVA） | `boot_pc_i[63:0]`（`rtl/core/openpif_core_top.sv:123`）→ `pc_gen` 复位采样（`rtl/frontend/openpif_pc_gen.sv:271`）；cluster 断言对齐粒度由 `BOOT_PC_ALIGN_LSB` 参数化（`params_pkg:241-248`，`-DQY_BOOT_PC_4K` ⇒ 12 bit），另断言复位期间 strap 不变（`cluster:317-329`） | `-DQY_BOOT_PC_4K` 档 tb_soc hello PASS；默认档保持 rvba[0]=0 契约 |
| REQ-BOOT-02 | n/a-board | 两种装载路径（BRAM `$readmemh` / SoC 写 DDR 后释放复位）由板级/SoC 工程实现 | 镜像装载协议已有官方 TB（`verification/tb/vendor`），板级不重复 |
| REQ-BUS-01 | implemented（子集） | AXI4 128-bit、PA40、INCR：`rtl/bus/openpif_bus_axi_master.sv:153-171`；ID 4 bit（手册 8 bit 差异见 D-5） | 参考 TB 19 + SoC hello/PLIC/双核均经该主口 |
| REQ-BUS-02 | implemented | `BUS_BUSTYPE=0` 时 `arsnoop/awsnoop/ardomain/awdomain` 恒 0（`bus_axi_master.sv:157-171`）；SVA（`:250-264`） | `tb_l2_bus_axi4`（`-GBUSTYPE=0`）：ACE 属性全运行期恒 0，47 PASS / 0 FAIL（VERIFIED） |
| REQ-BUS-03 | implemented | `awbar` 恒 `3'b000`（`rtl/bus/openpif_bus.sv:374`）；`awlock/arlock` 由 RTL 驱动，无悬空；SVA（`bus.sv:376-383`） | 同上 TB 每拍检查 `m_awbar===0`；`$isunknown` SVA 供 VCS 4 态检查 |
| REQ-BUS-04 | implemented-existing | DCache 地址区间旁路：`rtl/l2/openpif_l2_nc.sv:34`（NC 通道，SoC 的 PIC/UART 窗口走该路径） | SoC PLIC 用例（`verification/tb/integration/soc` mode 1）经 NC 路径访问 PIC |
| REQ-BUS-05 | parameterized | `BUS_RD_OSTD` / `BUS_WR_OSTD`（`params_pkg:306-307`）；FPGA 档建议 4/4，默认 8/8 保持现行为 | 参数存在性核对；资源对比 n/a-board |
| REQ-IRQ-01 | implemented（as-built 接口） | `irq_src_i[16:0]` 为 mip 位向量（电平语义，直接进 `mip`）；cluster 映射 ss/ms/st/mt/se/me（`cluster:180-186`）；SoC 侧 `irq_src_i[N_SRC]` + `irq_src_pulse_i`（`rtl/soc/openpif_soc.sv:78-79`，脉冲源由 PIC/PLIC 侧锁存） | SoC PLIC 用例：源 1 脉冲 → MEIP claim/complete → PASS |
| REQ-TIME-01 | implemented | `mtime_i[63:0]` 由集成方提供，核内不维护计数器：`cluster:63,196`、`soc:225` | SoC hello/PLIC/双核用例均以外部 `sys_cnt_q` 驱动 |
| REQ-DBG-01 | implemented-existing（5 线 DTM） / n/a-board | `rtl/debug/openpif_dbg_top.sv:41-45` 即 `tclk/trst_n/tms/tdi/tdo`；TCK 与核时钟异步（CDC 在 `openpif_dtm_dmi_cdc.sv`） | `verification/tb/unit/debug/tb_openpif_debug.sv`（本单未改，owner DbgApb）；BSCANE2/openocd 属板级 |
| REQ-DBG-02 | implemented-existing | DM APB 端口契约在 `rtl/debug/openpif_dm.sv`/`openpif_dbg_top.sv`（`USE_SYSAPB`）；本单未改 | 同上单元 TB |
| REQ-DBG-03 | implemented-existing | halt/resume/step、GPR/CSR、program buffer、复位即停（`rtl/debug/`） | 同上单元 TB + 官方 `debug` 例 |
| REQ-DBG-04 | n/a-board | openocd 配置片段属板级交付 | — |
| REQ-DBG-05 | implemented-existing | `openpif_dtm_dmi_cdc.sv` 4 相握手；连续 DMI 访问由单元 TB 覆盖 | 同上；10k 次上板属板级 |
| REQ-RES-01 | parameterized | `L2_KB`（`params_pkg:182`）、`L2_ECC_EN`（`:294`）、`PMU_COUNTERS`（`:253`） | 参数存在性核对（见 §2）；资源对比 n/a-board |
| REQ-RES-02 | n/a-board | 需综合报告 | — |
| REQ-RES-03 | implemented-existing | RTL 无 `#delay`/`initial` 逻辑依赖（存储器模型 `initial` 仅仿真模型，`rtl/mem/`） | 既有综合流程证据（`utils/dc_*`）；本单未引入不可综合结构 |
| REQ-FMAX-01 | n/a-board | 需实现后时序报告 | — |
| REQ-OBS-01 | implemented | `OBS_TRACE_EN`（`params_pkg:256-267`）+ cluster 门控（`cluster:290-302`）；`-DQY_OBS_TRACE_OFF` ⇒ trace 端口恒 0，核 retire 输出失去负载（综合可裁） | tb_soc 两档：默认 `OBS_TRACE en=1 seen=1 bad=0`；`-DQY_OBS_TRACE_OFF` 档 `en=0 seen=0 bad=0`，hello PASS（VERIFIED） |
| REQ-OBS-02 | implemented（端口） / n/a-board（ILA） | `mcause_o/halted_o/instret_o` 与 retire PC 引出：`rtl/soc/openpif_soc.sv` 观测端口；ILA 触发条件由板级接 | tb_soc 记录 `mcause0/halted`；ILA 属板级 |
| REQ-OBS-03 | n/a-board | 仿真/上板同 ELF 对拍脚本属板级 | — |
| REQ-DLV-01 | implemented-existing（清单）/ n/a-board（Vivado 脚本） | `utils/gen_rtl_manifest.py`/`utils/rtl_manifest.sh` 维护文件清单；package 先序由 `utils/rtl_lint.sh:30-36` 同款规则表达 | 本单 lint 用同一顺序，0 error |
| REQ-DLV-02 | parameterized | 见 §2 参数表；配置档文件属板级工程（按用户 2026-12-02 指令不新增 `designs/openpif_fpga/**`） | §2 |
| REQ-DLV-03 | implemented-existing | 仿真环境与裸机程序：`verification/tb/vendor`（全量例）、`verification/tb/integration/soc`（hello/PLIC/双核） | 本单回归（§4） |
| REQ-DLV-04 | n/a-board | bitstream USERID 写入/读回属板级 | — |
| REQ-DLV-05 | n/a-board | 综合/实现报告属板级 | — |

## 2. FPGA 配置参数核对（IP 已有能力，`rtl/common/openpif_params_pkg.sv`）

| 参数 | 默认 | FPGA 建议 | 作用 | 备注 |
|---|---|---|---|---|
| `L2_KB` | 1024 | 256 | L2 容量；`L2_SETS = L2_KB*1024/BLK_N/L2_WAYS` | 派生 set/index 位宽，已是唯一数值源 |
| `L2_ECC_EN` | 1 | 0 | L2 ECC 复位值；0 时校验位不写/不检 | `rtl/l2/openpif_l2.sv:32` 消费 |
| `PMU_COUNTERS` | 8 | 4 | hpmcounter3..N 的真实存储数 | `rtl/csr/openpif_csr.sv:235` 消费 |
| `BUS_RD_OSTD` / `BUS_WR_OSTD` | 8 / 8 | 4 / 4 | 主口 outstanding 深度 | `bus_axi_master.sv:110-136` 消费 |
| `BUS_BUSTYPE` | 1 | 0（`-DQY_BUS_AXI4`） | 0 = 纯 AXI4，ACE 专属属性恒 0 | `l2_top`/`bus`/`core_top` 全部参数化（`core_top.sv:3552`） |
| `OBS_TRACE_EN` | 1 | 0（`-DQY_OBS_TRACE_OFF`） | retire trace 资源开关 | 本单新增（`params_pkg:256-267`） |
| `BOOT_PC_ALIGN_LSB` | 1 | 12（`-DQY_BOOT_PC_4K`） | boot strap 对齐断言粒度 | 本单新增（`params_pkg:241-248`）；RTL 行为不变 |

**`core_top` 的 `BUSTYPE` 已参数化（implemented）。** `rtl/core/openpif_core_top.sv:3552`
已为 `.BUSTYPE (BUS_BUSTYPE)`；FPGA 档用 `-DQY_BUS_AXI4` 即可端到端关闭 ACE，默认值 1
保证默认档行为逐位不变（参考 TB 19/ACT 已验）。

## 3. 与集成手册 R2S1（IM-R2S1）的对照

| 手册要求（页码） | FPGA 需求文档表述 | 判定 | 处置 |
|---|---|---|---|
| 复位：`pad_cpu_rst_b` + `pad_core(x)_rst_b` + `sys_apb_clk/rst_b` + `clusterx_rst_b`，并称「内部已做同步」（§4.3，PDF p37） | 仅一个 `rst_n`，异步置位/同步释放 | **收窄/配置档（已满足）** | IP 边界已实现手册的「内部同步」：`openpif_rst_sync`（异步置位/同步释放/scan 旁路）+ cluster 每核两级链。FPGA 档的单 `rst_n` 只是把多根 pad 复位合并为单 strap，释放顺序仍由内部同步链保证；不改 IP 契约 |
| 中断：每核 6 根 `pad_core(x)_{me,ms,mt,se,ss,st}_int` + `pad_cpu_apb_base[39:0]`（低 27 位 0）+ PIC（§4.6，p44） | `irq_src_i[16:0]` | **冲突（A 类）** | FPGA 档采用 as-built 的 17-bit mip 向量接口：cluster 已把 6 根语义展开为 mip[11/3/7/9/1/5]（`cluster:180-186`）。理由：核内中断入口本就是 mip 位，板级 SoC 已有 PLIC/CLINT 输出，直接映射可省一层 6-pin 适配；6-pin 形态由 SoC 顶层保留为可选 pad 层 |
| `pad_cpu_apb_base[39:0]`：PIC 等基址 strap，低 27 位必须为 0（§4.6，p44） | 未提 | **等价参数化** | IP 侧无需新增 strap：`openpif_soc` 的 `PLIC_BASE=0x0C00_0000` / `CLINT_BASE=0x0200_0000`（`rtl/soc/openpif_soc.sv:33-34`）天然满足低 27 位 0；如需运行期 strap 另立 REQ |
| `pad_cpu_apb_base2`：客户自定义寄存器组基址（静态，§4.6 p44） | 未提 | **未实现 / out-of-scope** | 本波无消费者；FPGA 档不使用 |
| 观测：`retire0..2` 三 lane + PC + `mstatus[63:0]`（§4.11 p48、§11 p80） | 6 lane retire | **超集/偏离（A 类）** | FPGA 档采用 as-built 6 lane 超集（手册 3 lane 取前 3）；`mstatus` 镜像仍缺（既有 SI-C2，未在本单扩） |
| 调试：5 线 JTAG + `tdo_en/tap_en` + DMI APB Master + SYSAPB Slave（§8） | 5 线 + APB 契约（`paddr[11:0]`/32-bit/`pready`/`pslverr`/1–32 端口） | **一致（子集）** | `rtl/debug/openpif_dbg_top.sv` 已是 5 线 + 异步 TCK；`tdo_en/tap_en`、DMI APB/SYSAPB 的 SoC 侧接线由 DbgApb owner 落地，属 `pending-integration` |
| 总线：8-bit ID、LEN、ACE AC/CR/CD、`cactive/csysreq/csysack`（§6） | 128-bit AXI4 INCR + ACE-lite 常量 | **收窄** | FPGA 档用 `BUS_BUSTYPE=0` 关闭一致性；as-built ID 4 bit（手册 8 bit，既有差异 D-5）；AC/CR/CD/低功耗通道未实现（SI-B1/B2），FPGA 档不依赖 |
| 低功耗：`lpmd/no_op/l2cache_flush_req/iso_en`（§4.8） | 未提 | **out-of-scope（FPGA 档）** | 未实现（SI-B5）；FPGA 档不使用 |
| TEE：`mdbgen/zdbgen/zoneid/par_violation`（§4.9） | 未提 | **out-of-scope（FPGA 档）** | 未实现；FPGA 档不使用 |
| DFT：11 根扫描/MBIST 信号（§4.10） | 未提 | **out-of-scope（FPGA 档）** | `openpif_soc` pad 层已留 tie 入口（SI-A4），FPGA 档全部常量化 |
| sysmap：8 段地址属性（§12） | 未提 | **out-of-scope（本单）** | SoC 侧参数窗口（PLIC/CLINT）+ 系统主口直通；完整 8 段属 SoC 工程 |

**A 类事实冲突结论。** 仅两项：中断接口（6 pin vs 17-bit mip 向量）与观测 lane 数
（3 vs 6）。两者均选 **FPGA 档采用 as-built 接口**：中断向量的映射已在 cluster 固化且
被 SoC PLIC 用例验证；6 lane 是 3 lane 的严格超集，不改变手册前 3 lane 语义。复位
一项经核对为「手册内部同步已在 IP 边界实现」，降级为收窄/配置档，不构成冲突。

## 4. 验证证据（本机，2026-12-02）

| 项 | 命令 | 结果 |
|---|---|---|
| L2/BUS ACE-lite 基线 | `bash verification/tb/unit/l2/run.sh tb_l2_bus` | PASS 45, FAIL 0（VERIFIED） |
| 非一致性档常量 | `bash verification/tb/unit/l2/run.sh tb_l2_bus_axi4`（`-GBUSTYPE=0`） | PASS 47, FAIL 0（VERIFIED） |
| SoC 三场景 + IP 参数档 | `bash verification/tb/integration/soc/run.sh` | hello / plic / dual / hello_obs0 全 `RESULT tb_soc PASS`；默认档 `OBS_TRACE en=1 seen=1 bad=0`，`-DQY_OBS_TRACE_OFF -DQY_BOOT_PC_4K` 档 `en=0 seen=0 bad=0`（VERIFIED） |
| 参考 TB 全量例 | `bash utils/run_vendor_tb.sh --local` | `PASS=19 FAIL=0 BLOCKED=0 n/a=0`（VERIFIED；最终树重编后复跑） |
| 全树 lint | `bash utils/rtl_lint.sh --out ...` | files=290 errors=0 warnings=77（= 基线 77，无新增；VERIFIED） |
| 器件原语 | `rg -n "MMCME|BUFG|PLLE2|PLL_BASE|PLL_ADV|IBUFG|ODDR|IDDR" rtl/` | 0 命中（VERIFIED） |
| use-before-decl | `python3 utils/check_use_before_decl.py --ratchet` | HIGH=0，ratchet PASS（VERIFIED） |
| 文件规模 | `wc -l` 改动文件 | 最大 487 行（`verification/tb/unit/l2/tb_l2_bus.sv`）≤600 |

## 5. 板级 / 跨 owner 待办（不在本单范围）

1. **板级**：Vivado 工程、`BSCANE2` 把 TCK/TMS/TDI/TDO 接入 `openpif_dbg_top`、ILA
   挂 retire/mcause/halted/PC、bitstream USERID（git sha + 配置 hash）、资源/Fmax 报告、
   openocd `scan_chain` 与断点/单步实测。
2. **SoC 集成（DbgApb owner）**：`openpif_soc` 目前把 `pad_tdt_dtm_*` 输入 tie、
   `tdo/tdo_en` 常 0（`rtl/soc/openpif_soc.sv` tie 表）；DM→core hook 尚未穿到 cluster。
3. **core_top（VectorMem owner）**：`.BUSTYPE (1)` → `.BUSTYPE (BUS_BUSTYPE)`
   （`rtl/core/openpif_core_top.sv:3230`），`pending-main`。
4. **既有缺口（非本单引入）**：mstatus 观测镜像（SI-C2）、6-pin 中断 pad 形态、
   ACE AC/CR/CD、低功耗/TEE/DFT（SI-B1/B2/B5）。
