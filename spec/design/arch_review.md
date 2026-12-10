---
title: OpenPif（原 OPENPIF）架构规格评审（P2 gate）
type: composite
purpose: adr
status: review
version: 0.1.0
created: 2026-11-12
audience: both
direction: output
tags: [design, review, gate, p2]
related_docs:
  - architecture.md
  - mas_frontend.md
  - mas_memory.md
  - mas_backend.md
  - ../spec/scope.md
section_meta: []
---

# 架构规格评审（P2 gate）

评审对象：`architecture.md` + `mas_frontend.md` + `mas_memory.md` + `mas_backend.md`。
评审口径（AGENTS.md P2 gate）：接口冻结（信号名/位宽/时钟域/复位值写清、跨模块握手无歧义）、无未决接口、覆盖 `scope.md` 全部 in-scope block、断言可回溯到手册页、UNKNOWN 有处置。

结论状态：**第 1 轮 = BLOCK / FAIL**。三路汇总：顶层 6 BLOCKER（已修 5）、后端 7 BLOCKER/22 MAJOR/13 MINOR（全未修）、frontend+memory 6 BLOCKER/19 MAJOR/16 MINOR（全未修）。合计 **13 个未关闭 BLOCKER**。按 D-18，这是本轮 loop 的收敛起点，不是冻结仪式。

> **迭代策略（D-18，用户 2026-11-12）**：不提前 freeze。评审是每轮 loop 的收敛闸门，不是「一次性冻结仪式」——BLOCKER 修完即进入下一轮，继续迭代。

## 1. 已知阻塞项（评审前即存在，无需等待评审）

| ID | 阻塞项 | 证据 | 处置 |
|---|---|---|---|
| ~~B-01~~ | ~~RTL 在 spec 未 freeze 时启动~~ → **不再是问题**（D-18：不提前 freeze，并行推进是正常状态） | 用户 2026-11-12 决策 | 关闭；RTL 在 BLOCKER 修复后即可继续 |
| B-02 | `rtl/core/openpif_core.sv` elaboration 失败（11 处 enum-before-declaration） | `make -C tb lint` → errors=11（`logs/lint/rtl_lint_20261112_215617.log`） | 已派 owner 修；未修前 M1 boot 不可跑 |
| ~~B-03~~ | ~~`scope.md` 仍 draft~~ → **预期状态**（living 文档，交付前才 freeze） | D-18 | 关闭 |

## 2. 评审维度与检查项

| 维度 | 检查项 | 状态 |
|---|---|---|
| 完整性 | 15 个 block 是否与 `scope.md §2` 一一对应 | 待评审 |
| 一致性 | 三份 MAS 的交叉引用信号是否都存在、命名/位宽是否一致 | 待评审 |
| 可实现性 | 每个 block 是否给全参数、FSM、接口表 | 待评审 |
| 可回溯 | 抽查断言是否能在 R3S1 转写对应页找到原文 | 待评审 |
| 验证覆盖 | 每个 block 是否有可观测验收点 | 待评审 |
| 约束遵守 | A-17（无 D）、D-09～D-17（裁决）、DW FPU（D-17） | 待评审 |


## 3. Findings（第 1 轮评审，2026-11-12）

### 3.1 顶层一致性（`architecture.md` + 跨三份 MAS）— **BLOCK**

| # | 位置 | 问题 | 严重级 |
|---|---|---|---|
| 1 | architecture §2 | `scope.md` 第十章（CLINT/PLIC）与第十三章（调试）在 scope in-scope 且 `ip_list` 判 in-CPU，但 architecture 无对应 block | BLOCKER → **已修**（新增 `openpif_pic`/`openpif_dm`/`openpif_dtm`） |
| 2 | architecture §2/§4 | 「单时钟域 + 唯一 `rst_n`」与 mas_backend §0.2 的五域（`clk_core/clk_l2/clk_sys/clk_pic/tclk`）四复位源矛盾 | BLOCKER → **已修**（§4 改为五域表，M1 单域、其余 M2/M4 引入） |
| 3 | mas_memory §2.10/§4.5 vs mas_backend §5.7/§6.6 | L1↔L2 拓扑冲突：memory 侧 L1D 直连 busif、L1I 自 L2 回填；backend 侧 L2 无 L1 端口 | BLOCKER → **待修（C-01）** |
| 4 | architecture §2 | `openpif_csr` 里程碑写 M2，但 M1 的 boot 需要最小 CSR/trap | BLOCKER → **已修**（M1 最小→M2 完整→M4 debug/PMU） |
| 5 | architecture §2 | RV64A 与厂商扩展无 block/里程碑归属（wbs M2 要 IMAFC、isa gate 有 A/XA/XB/XM） | BLOCKER → **已修**（IU/LSU 行补 M2 A、M3 XThead） |
| 6 | mas_frontend §7.4 vs mas_memory §2.3 | `idu_lsu0_*` 方向后缀相反（`_o/_i` vs `_i/_o`）；uop 字段三套命名；IU 写回 1 组 vs 3 组 | MAJOR → **待修（C-02..C-04）** |

### 3.2 后端可实现性（`mas_backend.md`）— **FAIL（P2 gate 不通过）**

统计：BLOCKER 7 / MAJOR 22 / MINOR 13。逐 block 判定：IU、FPU、busif「部分可实现」；VU、L2、CIU、CSR（集成点）、cop、cluster「不可实现」。

| # | BLOCKER | 说明 |
|---|---|---|
| BLK-01 | VU 自建 `vu_lsu_*` 端口与 LSU/frontend 的 uop 访存通路冲突 | 需二选一并删另一套 |
| BLK-02 | CIU↔L1D snoop 类型 4 vs 2 bit、数据 128 vs 256 bit | 位宽冻结 |
| BLK-03 | L2 三套命名 + 响应 32B/拍 vs 声明 1024 bit/拍（差 4×） | 带宽自洽 |
| BLK-04 | COP 无发射端口/操作数来源；退休后 ptag 复用与 resp 迟回写冲突 | 回写信用模型 |
| BLK-05 | CSR 缺 `satp/pmpcfg/pmpaddr/mseccfg/menvcfg/MPRV/SUM/MXR/mxstatus.MM` 输出面 | CSR→各 block 配置接口 |
| BLK-06 | UNV-BE-12/13/14（写回/2 拍打包/fflags）未与前端冻结 | 违反「无未决接口」 |
| BLK-07 | 顶层 pad 错：`awsnoop` 应 3 bit（写成 4）、`csysreq/csysack` 方向反（表 11.5 PDF p133） | 手册比对错误 |

不可实现风险 top3：**CIU**（无 per-line MESI 迁移表/并发仲裁，snoop filter 与 LR-SC 双归属）、**VU**（vcfg 快照与 CSR 双来源、2 拍打包未冻结、访存通路冲突）、**cluster**（无端口表、上下电缺隔离/钳位/power-switch 与跨域时序、`tdt_mp_top`/`pic_top` 无 block 归属）。

CSR/trap 部分：与 `csr.md`/`exceptions.md` 一致项 6 条（中断向量与优先级、`medeleg[15:0]`、M 态三源不可委托、`misa` 常量、`menvcfg/mseccfg/stimecmp/mrmr`、`muhpmcounter3..18`）；缺口含 mret/sret 的 A-37/A-38 语义、FS/VS dirty 来源、ECC 中断落地、异常向量入口措辞。


### 3.4 frontend + memory（`mas_frontend.md` + `mas_memory.md`）— **不通过（可收敛）**

统计：BLOCKER 6 / MAJOR 19 / MINOR 16；抽查 12 条断言回溯：8 通过 / 1 部分 / 3 不通过。

| # | BLOCKER | 证据 | 修复方向 |
|---|---|---|---|
| BM-1 | **MMU 没有任何 CSR 配置端口**（`satp`/`pmpcfg`/`pmpaddr`/`mseccfg`/`menvcfg`/`mstatus.MPRV·SUM·MXR·TVM`/当前特权级），而 §3.3/§3.4/§3.8 全部依赖 | `mas_memory.md` §3.2 只有 dtlb/itlb/flush/dvm 四组；backend 全文无 `satp\|pmpcfg\|mmu_` | 新增 §3.0「CSR 配置接口」表 + 写→生效时刻（与 `sfence` 顺序点对齐） |
| BM-2 | 取指响应通道只有 `resp_vld`，无 `resp_rdy`/`resp_last`；64B 行 4 拍回填时 IFU 停顿会丢/重拍 | `mas_frontend.md` §7.1；`mas_memory.md` §4.5 | 加 `resp_rdy`+`resp_last`，或冻结 hold-until-accept 约束 |
| BM-3 | I-uTLB 缺 `asid`/`priv`（D 侧有）；SUM 对取指生效（手册 p367），PMP 取指检查也需特权级 | `mas_memory.md` §3.2/§3.4 第 5 项 | I 侧补 `itlb_req_asid/priv` |
| BM-4 | 位宽不闭合：`lsu_l1d_req_attr` 3 bit 装 4 bit 内容；`req_size` 允许 32B 但返回仅 128 bit；无编码表 | §2.9（L294/297/301） | 属性改 4 bit 或拆信号；size 去掉 32B 或 data 改 256 bit |
| BM-5 | L1D 总线 256 bit 与手册 p127「128 位总线」+ architecture §3 冲突（LEN=4 才是 64B 行） | §2.10、§1.1；R3S1 p127 §11.1.1 | 总线侧统一 128 bit、4 拍填行；内部 256 bit 另起 `l1d_l2_*` |
| BM-6 | 向量数据通路被截断到 64 bit（`lsu_idu_wb_data` 64 / `uop_src3` 仅 vd 低 64），与 VLEN=128 矛盾 | §2.3、§2.7、frontend §7.4 | 向量操作数/写回 128 bit，标量保持 64 bit（分字段） |

MAJOR 代表项：MMU 缺 `dtlb_req_priv` 产生方、IFU 状态机缺 `FLUSH` 边（MISS/BUSY/QUEUE/HOLD→FLUSH、F2 无 `rdy=0` 自环）、IDU/ROB 无冲刷边、`uop` 字段三套命名、IU 写回 1 vs 3 组、`cause` 宽度 4 vs 5。

### 3.3 处理顺序（下一轮 loop）

1. **P0**：BLK-01/02/03（拓扑与带宽）→ BLK-06（前端写回/打包冻结）→ BLK-04（COP 回写）→ BLK-05（CSR 输出面）→ BLK-07（pad 方向/位宽）
2. **P1**：MJ-01/02/03、MJ-17/18（CIU/ACE/DVM）、MJ-09/10/08（L2）、MJ-12/13/14
3. **P2**：其余 MAJOR/MINOR
4. 顶层 C-01..C-04（L1↔L2 拓扑、方向后缀、uop 命名、写回组数）与本清单并行


## 4. 结论与放行条件

- 进入下一轮的条件：① 本轮 findings 中的 **BLOCKER 全部修复**；② 回归（ISS riscv-tests + RTL lint）不退化；③ 变更记 变更记录。
- 不在本轮修完的 MAJOR/MINOR 进入下一轮队列，不阻塞迭代。
- **整体 freeze 只在交付前一次性执行**（用户批准）。

## 5. 第 1 轮 BLOCKER 关闭情况（loop-2 修复）

| 来源 | BLOCKER | 状态 | 证据 |
|---|---|---|---|
| 顶层 B-1..B-6 | 6 | **5 关闭**（block 归属/时钟域/CSR 里程碑/A/XThead 归属）；B-「L1↔L2 拓扑」由 mas_memory §2.10 + backend §5.7 对表关闭 | architecture.md §2/§4；两份 MAS 的 `l1d_l2_*`↔`l2_ciu_*` 一一对应 |
| frontend BM-2/3/6 | 3 | **关闭** | `l1i_resp_rdy_o`+hold-until-accept、`itlb_req_asid/priv`、向量两拍 128 bit、`lsu_idu_wb_data` 128 |
| memory BM-1/4/5 | 3 | **关闭** | 新增 §3.0 CSR 配置接口（12 行）、`req_attr` 4 bit + size 编码表、总线 128 bit 三层口径 |
| backend BLK-01..07 | 7 | **关闭** | VU 走 p8/p9、snoop 2bit/256bit、L2 命名合一+带宽分层、COP txn 信用、CSR 输出面、UNV 转冻结、pad 按表 11.5 |
| 交叉 | uop 宽度 | **裁决 448 bit + 两拍**（C-8 作废） | frontend §7.4 / backend §0.3 已一致；memory 待回退 |

机器核对（本地流程工具 `check_mas_names.py`，）：三份 MAS 的信号位宽冲突 **0 处**（frontend 184 / memory 200 / backend 231 个信号名）。

**结论：第 1 轮 13 个 BLOCKER 全部关闭或已裁决**；剩 memory 侧 448 回退（in-flight）与 Sail oracle 安装，均不构成 BLOCKER。

## 6 已知 RTL 约束：DC（`dc_shell`）与 Verilator 的语法口径差异

本仓的「快检」链路是 Verilator（本地工具 `rtl_lint.sh` + `regress.sh`，），签核链路是
`dc_shell` V-2023.12（由 vendored PD 流程脚本 `pdflow run synth --mode link|full` 驱动，）。**Verilator 全绿不代表 DC 能 analyze**：
两者对「模块内声明顺序」和「表达式语法」的容忍度不同。2026-11-13 首次满顶层 link 时，
analyze 因下面两类写法报了 24 处 Error（core 20 处 + FPU 4 处），全部已修；后续新增 RTL MUST 遵守。

| # | 写法 | Verilator | DC | 约束（MUST） |
|---|---|---|---|---|
| 1 | 模块内**前向引用**：`assign`/例化端口先用，`logic` 声明在后 | 接受（SystemVerilog LRM 不要求声明顺序） | `VER-956 The symbol 'x' is not defined`，连带 `VER-954` 重复定义 | 信号**先声明后使用**；同一模块的声明集中在模块头部「声明区」，新增信号不要贴着使用点就地声明 |
| 2 | 对**函数调用结果**直接位选：`x = f(a)[31:0];` | 接受 | `VER-294 Syntax error at or near token '['` | 先赋给临时变量再位选：`tmp = f(a); x = tmp[31:0];`（`tmp` 高位未用时的 `UNUSEDSIGNAL` 用 `/* verilator lint_off UNUSEDSIGNAL */` 局部豁免） |
| 3 | beh SRAM 的 `parameter string` 类型 | 接受 | `VER-700 'string' is not supported in synthesis` | 已由 SRAM 宏化轨处理（`设计计划文档 sram_map（）`）；beh 模型参数去类型 |

已修的清单（便于追溯）：

- `rtl/core/openpif_core.sv`：把 20 个前向引用声明搬到模块声明区头部（第一条 `always_ff` 之前）
  —— `ex_fp_resp_vld` / `ex_fp_result`、`ex_exc`、`mem_exc_take`、`ex_advance`、`front_flush`、
  `csr_mmu_{satp,priv,priv_eff,mprv,sum,mxr,pmpcfg,pmpaddr,mseccfg,pbmte,tvm}`、`mhcr_ie` / `mhcr_wa`、`if_issue`。
- `rtl/fpu/openpif_fpu.sv`：`div_complete` / `dsu_calc` / `dsu_exc_res` 前移到 FDSU 状态机段之前；
  `nan_op = fpu_canonical_nan(alu_head.half)[31:0]` 拆成 `nan_wide = fpu_canonical_nan(...)` +
  `nan_op = nan_wide[31:0]`（行为不变）。
- flow 侧（同批，供回溯）：`link_test.tcl` 补 `set TOP`（原先只认 `$TOP` 却从未定义，
  `elaborate $TOP` 报 `can't read "TOP"`）；`submit_dc.sh` 生成的 `run.sh` 补 `export PD_TOP`
  （否则 `TOP` 回退成 `DESIGN=openpif`，`elaborate` 报 `Cannot find the design 'openpif'`）。

自检口径（每次改 RTL 后按序跑，任一不过不要提交签核；下列脚本由完整工作区提供，）：

```bash
bash rtl_lint.sh --path rtl                 # 必须 warnings=0 errors=0
bash regress.sh --jobs 4                    # 9 个 directed 用例全 PASS + signature MATCH
timeout 2400 pdflow run synth --mode link   # vendored PD 流程脚本；analyze 0 Error + elaborate/link 通过
```

前向引用可以机器扫描（提交签核前自查，别等 DC）：本地脚本 `rtl_fwdref_scan.py rtl`（）
（去块注释/行注释后按「首次代码引用行 < 声明行」判定，退出码 0/1；2026-11-13 用它把 core 的
20 处收敛到 0，当前 30 个 RTL 文件 0 处）。

## 7 复盘：规格自证（2026-11-13，PMP/Smepmp）

**现象**：`mas_memory.md §3.8` 把手册表 19.1 写成了一组「权限函数」
（`M.r = R&(W|~X)`、`M.x = X&~(R&W)`、`SU.r = R&W&X`、`SU.x = X&(R^W)`、
`M.{r,w} = {W,W}`），并声称「8+8 行逐行验证见 §7 A-PMP-3」。RTL 照这组公式实现，
而 `memory_model.md §4.5`（手册表 19.1 的抄录）与 ISS `pmp.go::smepmpTable` 都是
逐行照表 —— 结果 RTL 在 **6 行**上与手册/ISS 不符（`0011/0110/0111/1010/1011/1101`），
且「逐行验证」验证的是公式自身，属**自证**：验证通过只证明实现与公式一致，
不证明公式与手册一致。

**根因**：①表格类规格被「压缩」成看似等价的逻辑表达式，压缩过程无逐行对账；
②验证的 oracle 取自同一份规格推导，缺少与手册/ISS 的**独立**第二来源。

**处置（已落地）**：①`§3.8` / `memory_model §4.5` / ISS / RTL / 单测五处同源为表 19.1
的逐行抄录，RTL 用 16 个 case 字面量、单测用独立的 `f_tab19`，并禁止公式化简；
③对表 19.1 这类「行为矩阵」类规格，A-PMP 条目的判据改为「期望值直接抄表」，
oracle MUST 有手册之外的第二来源（本项目为 ISS + 手册抄录）。
同类自证风险清单（后续评审复用）：`mstatus` 权限矩阵、异常优先级链、CSR WARL 位域。


## 8 工具双边禁忌：SystemVerilog **保留字**作标识符（2026-11-13 实测）

**事件**：`rtl/coproc/openpif_cop_defs_pkg.sv` 的 struct 成员写成 `logic [1:0] class;`，
Verilator 5.054 直接 `syntax error, unexpected class`；**整树 lint/regress 编不过**（所有 agent 的验证同时被挡）。
VCS 严格档同样报（`Token 'class' should be a valid type`）。这类错误不是「告警」而是**解析失败**，
定级与 §6 的 DC 语法差异同类：新增 RTL MUST 在提交前自查。

### 8.1 保留字表（可作标识符的全部是**非**保留字；下表禁止用作信号/端口/参数/struct 成员/枚举名）

```
alias always always_comb always_ff always_latch and assert assign assume automatic before
begin bind bins binsof bit break buf bufif0 bufif1 byte case casex casez cell chandle
checker class clocking cmos config const constraint context continue cover covergroup
coverpoint cross deassign default defparam design disable dist do edge else end endcase
endchecker endclass endclocking endconfig endfunction endgenerate endgroup endinterface
endmodule endpackage endprimitive endprogram endproperty endspecify endsequence endtable
endtask enum event eventually expect export extends extern final first_match for force
foreach forever fork forkjoin function generate genvar global highz0 highz1 if iff ifnone
ignore_bins illegal_bins implements implies import incdir include initial inout input
inside instance int integer interconnect interface intersect join join_any join_none large
let liblist library local localparam logic longint macromodule matches medium modport
module nand negedge nettype new nexttime nmos nor noshowcancelled not notif0 notif1 null
or output package packed parameter pmos posedge primitive priority program property
protected pull0 pull1 pulldown pullup pulsestyle_ondetect pulsestyle_onevent pure rand
randc randcase randsequence rcmos real realtime ref reg reject_on release repeat restrict
return rnmos rpmos rtran rtranif0 rtranif1 s_always s_eventually s_nexttime s_until
s_until_with scalared sequence shortint shortreal showcancelled signed small soft solve
specify specparam static string strong strong0 strong1 struct super supply0 supply1
sync_accept_on sync_reject_on table tagged task this throughout time timeprecision
timeunit tran tranif0 tranif1 tri tri0 tri1 triand trior trireg type typedef union unique
unique0 unsigned until until_with untyped use uwire var vectored virtual void wait
wait_order wand weak weak0 weak1 while wildcard wire with within wor xnor xor
```

### 8.2 一键自查（新增/修改 RTL 后 MUST 跑，命中即改）

```bash
# 只在「标识符位置」报错：去掉注释后匹配（行首/分号/括号/逗号后出现的保留字）
rg -n '\b(class|type|virtual|local|static|rand|randc|ref|with|inside|unique|priority|pure|context|const|var|alias|struct|union|enum|typedef|signed|unsigned|packed|input|output|inout|module|package|interface|program|task|function|begin|end)\b\s*;' rtl/
```

真正的判据是编译器：`bash utils/rtl_lint.sh --path rtl`（0 error 才算过）。
本仓已踩过的两处：`class`（struct 成员，2026-11-13）、`type`（同名局部变量）。

### 8.3 共同禁忌清单（与 §6 合并执行）

| # | 禁忌 | 症状 | 规避 |
|---|---|---|---|
| 1 | 保留字作标识符 | 解析失败（Verilator + VCS 双边） | 改名（`class`→`cls`、`type`→`kind`）；跑 §8.2 |
| 2 | 前向引用 | Verilator 过、DC `VER-956` | 声明集中在模块头（§6 #1） |
| 3 | 函数结果直接位选 | DC `VER-294` | 先赋临时变量（§6 #2） |
| 4 | 同名信号跨层（VARHIDDEN） | lint 告警、易误读 | 局部常量加前缀（如 `MXSTATUS_MM_BIT` 在 csr 内改名） |

