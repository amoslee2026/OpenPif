---
title: "Logic Implementation Guideline（RTL 编码流程与规范）"
type: narrative
purpose: guide
audience: both
direction: output
status: draft
version: "1.2.0"
created: "2026-11-18"
updated: "2026-11-18"
tags: [rtl, verilog, systemverilog, coding-standard, lint, review, flow]
section_meta: []
related_docs:
  - "../../rtl/mem/sram_inventory.json"
related_roles:
  - "架构规格"
  - "接口规格"
  - "总线与存储层次规格"
  - "时序预算表"
  - "基础 IP 清单"
---

# Logic Implementation Guideline（RTL 编码流程与规范）

## 快速导航

| 我需要... | 章节 |
|---|---|
| 目录、命名、所有权与**文件规模（≤600 行）** | §1 |
| 时钟/复位与流水约定 | §2 |
| 分层开发、timing budget、IP 化顺序 | §2.1 / §2.2 |
| 编码规则（可综合子集） | §3 |
| 工具指令（DC/VCS/Verilator） | §3.1 |
| 参数、类型与位宽 | §4 |
| 接口/握手/flush | §5 |
| 存储器与阵列 | §6 |
| 注释与检索标签 | §7 |
| 基础 IP 与 SRAM 专用生成（ipgen / gen_sram） | §8 |
| Lint/格式/清单门禁 | §9 |
| 验证钩子与 DoD | §10 |
| 禁止清单 | §11 |
| 综合脚本、SDC 模板与已知坑 | §12 |

本文件是 RTL 编码的强制规范。与「架构规格」、「微架构规格」、`params_pkg`/`types_pkg` 冲突时，以规格与参数包为准，并按 §10 的冲突流程处理。

> 生效条件：评审修复项关闭并经规格 owner 批准后置为 `approved` 生效；生效前作为 RTL 编码的对照基线执行。

## 1 目录、命名、所有权与文件规模

```text
rtl/common/     参数包、类型包、通用单元（唯一公共来源）
rtl/gen/        ipgen 生成的 Pif 基础 IP（只读，不改生成物）
rtl/frontend/   取指、ibuf、loop buffer、对齐
rtl/bpu/        TAGE/BTB/uBTB/ITTAGE/RAS/快速跳转
rtl/rename/     RAT、freelist、ROB、checkpoint
rtl/issue/      IQ、age matrix、发射选择、wakeup
rtl/exec/       ALU/branch/AGU/MUL/DIV/FPU/PRF
rtl/lsu/        load/store、forward、replay
rtl/mmu/        ITLB/DTLB/L2 TLB、page walker
rtl/l2/         L2 tag/data、MSHR、替换
rtl/bus/        ACE-lite/AXI、CMO
rtl/csr/        CSR、trap、PMP、debug
rtl/core/       顶层与互连
rtl/mem/        SRAM 包装与行为模型
tb/unit/        单元 TB 与 runner（run_all.sh 汇总）
tb/core/        bundle/系统 TB
```

- 文件名与模块名一致，统一前缀 `openpif_`，`snake_case`；一个文件一个 module（package 除外）。
- **文件规模（强制）**：单个手写代码文件 MUST ≤**600 行**（含注释与空行；口径同 `wc -l`）。本条目对 RTL（`rtl/**`、`tb/**`）、Go 模型（`model/**`）与脚本（`utils/**`）同规；生成物（`rtl/gen/**`、`rtl/mem/**` 生成的 SRAM 双视图、Verilator 构建产物）与上游移植代码（`model/cmd/coremark/port/`）不计。超限必须按职责拆分（拆 submodule、拆 TB 用例文件、拆状态机/数据通路、拆生成器阶段），MUST NOT 删注释或压缩格式来凑行数；拆分只在一条变更内完成，不得留下半拆状态。存量超限文件登记于 「超大文件登记表」（file / baseline_lines / owner / split_plan），只允许持平或下降，实质性修改该文件时 MUST 先拆分。
- 信号与端口命名细则以 本文 §7 摘要为唯一来源（摘要）：端口方向用**后缀** `_i`/`_o`（禁止 `i_`/`o_` 前缀）；端口带流水级时 stage 前置（`f1_pc_i`）；时钟 `clk_i`、复位 `rst_n_i`（集成层网名才是 `clk`/`rst_n`）；内部信号 `<subject>[_<qualifier>]_<stage>_q`（次态 `_d`），组合取 `<subject>_<stage>`，无流水级的组合中间量用 `_comb`；流水级 token 为 本文 §7.1 的 14 个（`f1..f4/d1/d2/r1/r2/i1/i2/e1/e2/m1/w1`），与「接口规格」的命名与时钟约定一致。
- 参数：`UPPER_SNAKE`；类型：`_t`；枚举值 `UPPER_SNAKE`。
- 所有权：每个目录同一时刻只归一个 owner；owner 注册表由规格 owner 建档（目录 → owner；新增目录必须同时登记）。跨目录改动必须先由 owner 确认接口，不允许两人同时改同一文件。

## 2 时钟、复位与流水约定

- 单核时钟域（「接口规格」的命名与时钟约定：单时钟 `clk`，core 内部不跨时钟域）；L2/总线可同源分频（`L2_TAG_LAT>=2` 时 RAM 时钟二分频，「总线与存储层次规格」的分频规则；`SYS:CPU=1:N` 整数比）。跨域只允许出现在以下封闭边界，RTL 内不得新增隐式 CDC：`rtl/bus/**` 内 bus_cdc 异步 FIFO（gray 指针 + 两级同步器，「总线与存储层次规格」的 CDC 小节；SYS 域属 `rtl/bus` 内部，不算 core 内跨域）、复位同步器（下条）、集成层 ICG 插入点（下条）。CDC 约定的登记处为「接口规格」的命名与时钟约定；其 CDC 小节建立前（见「总线与存储层次规格」的开放变更），以本条为唯一编码口径。
- 复位：异步置位、同步释放（`rst_n` 经两级同步后使用）；复位值必须显式；数据通路 flop 可不复位但必须可被 valid 位屏蔽。
- 时钟门控在 RTL 侧只允许通过 `clk_en` 契约信号表达（如 `core_clk_en_o`），由集成层插 ICG（`system.md` §ICG；「IP 参数规格」：本仓 `rtl/` 无 `gated_clk_cell`）；禁止 `always @(posedge gated_clk)` 或组合门控时钟。若未来 RTL 需例化 ICG 单元，必须先在 `rtl/common` 提供行为模型与综合映射并登记。
- 流水级命名与「架构规格」的流水级表一致（F1..F4/D1/D2/R1/R2/I1/I2/E1/E2/M1/W1）；模块边界必须寄存，跨模块组合路径必须在规格中声明并列入时序审查。
- `rtl/gen/**` 的生成 IP 不写手工 timing budget：其时序证据为生成器特征化 + `ipgen sim` + 生成站点 `vendor-check`/`lec`（`rtl/gen/<ip>/README.md`），由 `timing_budget_check.py` 显式豁免；block/core 级综合仍覆盖它们。
- 每条流水寄存器组必须有 `valid` 与 `kill/flush` 语义；flush 优先级高于 valid 更新。

### 2.1 分层开发与 timing budgeting（强制）

多层级功能模块开发 MUST 先划分模块、再做 timing budgeting，禁止边写边估：

1. **模块划分**：按「架构规格」的 block 与目录 §1 划分到可独立验证的粒度；每个模块必须只有一个职责和一组明确端口。
2. **timing budget**：在写 RTL 之前，为每个模块定义并登记（「时序预算表」，按模块名索引）：
   - 目标周期 `period_ps`（目标 2.5 GHz ⇒ 400 ps，required_D ≈ 328.5 ps；legacy 1.5 GHz / 667 ps 见 `plan/ongoing/timing_2p5g.md`）与所属流水级；
   - 模块内允许的组合延迟预算 `comb_budget_ps`（= period − setup/skew/clock uncertainty − 接口寄存开销）；
   - 输入到达窗口 `input_arrival_ps`、输出要求 `output_required_ps`；
   - 跨模块组合路径（若有）单独列预算并注明来源与终点；
   - 预估级数/面积/端口数，以及最坏路径的描述。
3. **预算闭合**：模块 RTL 完成后必须用 block 级综合（DC + N6）核对实际 arrival ≤ budget；超预算时先改结构（拆级/重排/预编码），不得靠放宽频率或改约束。
4. **变更纪律**：任何端口/延迟/流水级变化 MUST 同步更新 budget 与「接口规格」，并在 commit 说明里给出 before/after。

### 2.2 自底向上的 IP 化开发顺序（强制）

底层模块必须先作为**独立 IP** 开发与验证，再逐层向上集成：

1. 叶子层：`rtl/common` 公共单元、`rtl/gen` 生成 IP、`rtl/mem` SRAM 模型、ALU/PRF/乘法器等；
2. 单元层：IQ/ROB/RAT/TLB/BPU 子结构；
3. block 层：frontend、rename、issue、exec、lsu、l2、csr；
4. core 顶层与互连。

每层的 IP 化 DoD（缺一不可）：独立规格/端口表、独立 unit TB（定向+随机）、lint 0 error、「模块清单（manifest）」 条目、timing budget 闭合记录（`rtl/gen/` 生成 IP 按 §2 豁免手工 budget，以生成器特征化 + `vendor-check`/`lec` 证据替代）；上一层集成只能使用已通过 DoD 的下一层 IP，禁止把未验证的叶子直接接进 core。

## 3 编码规则（可综合子集）

- 语言：SystemVerilog-2017 的**可综合子集**；端口用 ANSI 风格；禁止 class/interface/动态数组/队列/字符串作为可综合逻辑。
- 组合逻辑用 `always_comb`，时序逻辑用 `always_ff @(posedge clk or negedge rst_n)`；`always_comb` 内禁止 `#`、`@`、`wait`。
- 时序块内只用非阻塞赋值，组合块内只用阻塞赋值；禁止在同一变量上混用两种赋值。
- 每个 `always_comb` 必须给所有输出默认赋值（防 latch）；`if/case` 必须覆盖全部条件；`case` 用 `unique case`，分支互斥且显式枚举完备，`default` 仅用于 trap/安全值填充并注释原因，不得用 `default` 掩盖漏项。`unique case` 的完备性检查只在仿真生效、综合侧退化为普通 case，功能正确性不得依赖该检查。
- **Latch 策略**：处理器内核与其他**性能/面积敏感数据通路模块可评估使用 latch**（相对 flop 降低面积与功耗；register array 的阵列级策略见 §6——默认 flop，payload 字段满足条件后方可 latch），但不允许意外 latch；有意使用必须同时满足全部条件。有意 latch 的信号/实例必须显式以 `*_lat` 命名，并在块注释里给出使能（透明）条件：
  1. 单时钟；无组合反馈环；输入在开放窗口内保证稳定，且**显式写明**透明/保持窗口；
  2. 不依赖 X/未初始化值——首拍行为有定义；
  3. lint 豁免为实例局部 `/* verilator lint_off LATCH */ ... /* verilator lint_on LATCH */` 并注明原因，禁止全局开关；豁免登记在 「latch 豁免清单」（列：文件、实例/信号、owner、原因、评审日期；§9 逐实例核对）；
  4. 块注释同时写 `@spec-why`（为什么用 latch 而非 flop）与 `@spec-invariant`（透明/保持窗口），并写明时序借用假设；
  5. STA 在同一时钟约束下检查该项；电平敏感借用时间必须在 STA 报告中量化并登记于第 3 条的豁免清单；
  6. **任何理由都不允许**：控制路径、flush/kill、`valid/ready` 握手中的 latch（会破坏单拍语义）。
- 禁止 `initial`（仅限非综合的仿真行为模型或 `ifdef SIM` 初始化块）、`#delay`、`force/release`、`$display` 于可综合代码、`tri`/多驱动。条件编译宏只允许使用 §3.1 宏清单中的封闭集合。
- 位宽：所有赋值两侧位宽一致；截断/扩展必须显式（`{}`/`$signed`），禁止依赖隐式规则；比较两操作数类型一致。
- 算术：有符号运算显式 `$signed`；禁止对 X 乐观（`casez` 仅用于明确的 don't-care 位并在注释说明）。
- 常量：`localparam` 由参数推导，不写字面魔法数；`$clog2` 用于索引宽度。
- 每个模块最多一个 clock，除明确的多时钟模块（L2/总线）外。

### 3.1 工具指令（Design Compiler / VCS / Verilator）

允许在 RTL 中使用工具指令，但必须可审计、不改变语义：

| 允许 | 用法 | 约束 |
|---|---|---|
| `// synopsys translate_off` / `translate_on` | 仅包住仿真专用代码（初始化、断言、调试打印） | 综合侧必须完全移除；块内不得含可综合逻辑；lint 需识别并不报误 |
| `(* keep *)` / `(* dont_touch *)` | 保护关键层次/寄存器（如 CDC 同步器、扫描链旁路） | 必须注释原因；不得用于掩盖时序问题 |
| `// synopsys preserve` | 保留指定寄存器/信号 | 同上，逐条说明 |
| `// synopsys dc_script_begin` / `dc_script_end` | 生成 IP 的局部综合脚本片段 | **仅限 `rtl/gen/` 生成物**，由生成器模板注入 |
| `ifdef SYNTHESIS` | 预留：仅 vendor 流程需要时使用（综合命令行注入，见下方宏清单） | 不得用于存储器双视图（§6）或任何综合/仿真语义分叉；当前仓内未使用，启用前须评审 |

条件编译宏清单（封闭集合，新增宏须评审并登记于此）：

| 宏 | 定义方 | 语义 |
|---|---|---|
| `SIM` | 仿真流程注入（仿真 filelist / VCS `+define+` / Verilator `-DSIM`） | 启用仿真预置与行为增强分支；综合视图不可见 |
| `SYNTHESIS` | 预留：仅 vendor 流程需要时由综合命令行注入 | 当前仓内未使用；启用前须评审 |
| `OPENPIF_PA48` / `OPENPIF_SV48` | 参数口径（`params_pkg`） | PA/VA 位宽配置，仿真/综合一致注入 |

lint 不注入任何宏：`SIM`/`SYNTHESIS` 分支不参与 lint 检查，`SIM` 分支的代码变更必须由仿真编译（含 `+define+SIM`）覆盖；禁止为通过 lint 而在 lint 命令上追加宏。

禁止/限制：

- 禁止 `full_case` / `parallel_case`（会改变 X 语义）；确需使用时必须评审并在注释说明覆盖性证明。
- 禁止在 RTL 中写死 `set_dont_touch`、ungroup、retime、compile 选项等**流程指令**——它们属于 `utils/dc_synth.sh` 与其 TCL 片段（`link`/`compile`/`incr` 三阶段、SRAM blackbox、`--extra-tcl` 注入点），见 §12。
- 禁止任何依赖特定工具语义才正确的功能逻辑；RTL 必须在 Verilator/VCS/DC 下语义一致（工具指令只能是注释或标准 SV attribute）。
- 生成 IP（`rtl/gen/`）的指令只能通过生成器模板注入，不手改；生成 README 列出所用指令及理由。

## 4 参数、类型与位宽

- 唯一来源：`rtl/common/openpif_params_pkg.sv` 与 `openpif_types_pkg.sv`；模块内不得重复定义同名位宽。
- 模块参数默认值必须引用 pkg 常量或由 pkg 推导；禁止在实例化处覆盖成与规格不同的值（实验用 `ifdef` 例外）。
- 载波结构（`uop_t`/`rob_entry_t`/`lsq_entry_t`/`fetch_pkt_t`/`wb_pkt_t`）只从 types pkg 取；新增字段先改 pkg 与「接口规格」，再改 RTL。
- 位宽变更后必须跑 `python3 utils/spec_width_check.py`，0 error 才允许提交。

## 5 接口、握手与 flush

- `valid/ready`：valid 不得依赖 ready（不得形成组合环）；ready 可依赖 valid；每级必须有 skid/elastic buffer 或明确的背压规则。
- 跨模块 payload 在 valid 保持期间必须稳定；cancel/kill 不得改变已握手事务的语义。
- flush/kill：按 `rob_tag`/`br_id` 比较，younger 清除；flush 与正常推进同拍时 flush 优先；flush 后一拍内不得有陈旧 uop 进入下一级（写入断言）。
- 任何跨模块组合路径（如 redirect → fetch PC）必须在 「时序预算表」 登记独立条目（`cross_module_path=true`，注明 source/dest 寄存器），并在「接口规格」的对应模块小节声明；未登记的组合路径视为缺陷。
- CSR/异常：只有 W1 可产生架构可见副作用；推测路径不得写 CSR/L1D。

## 6 存储器与阵列

- 阵列二分，禁止在 block RTL 手写推断大阵列：
  - **SRAM 宏阵列**（将被 vendor SRAM 宏替换：cache tag/data、TLB、预测器大表等，单阵列 ≥1 Kbit（1024 bit））：必须实例化 `rtl/mem/` 的 SRAM wrapper，综合视图为 blackbox（`synth.f`）；
  - **register array**（PRF、IQ、ROB、LQ/SQ、uBTB/T0/ITTAGE 等 flop/latch 阵列）：同样必须由 `rtl/mem` 生成器生成并在 `sram_inventory.json` 登记，`type` 字段标注 `sram_macro` / `flop_array` / `latch_array`；无对应 vendor 宏的 register array，其综合展开方式（blackbox 保持或生成 flop/latch RTL）必须在清单 `notes` 显式登记。
- register array 默认 flop 实现；仅当 §2.1 budget 证明 latch 收益且生成器提供 latch 模板后，**数据 payload 字段**方可改 latch array（须同时满足 §3 latch 全部条件）。字段级边界（强制）：`valid`/busy/flush/kill 状态位与任何参与 `valid/ready` 单拍握手的控制位必须 flop，不得 latch。使用 flop 数组时在 §2.1 budget 登记面积/时序理由。任何阵列都必须显式复位或用 valid 位保证首拍有效。
- 存储器 wrapper 参数（深度/宽度/端口/延迟/字节写/ECC）来自 `rtl/mem/sram_inventory.json`；新增存储器必须先更新清单再写 wrapper。清单 `params_snapshot` 必须与 `params_pkg` 一致（§9 对账）。
- 存储器读延迟必须显式建模（`RDLAT`），消费方用 valid 流水对齐，禁止假设 0 延迟。
- **行为模型不要求可综合**：仿真功能模型可用 `initial`、`$readmemh`、时序检查、X 传播、断言等，只要能在 Verilator/VCS 下正常工作。
- **综合视图单列**：每个存储器必须同时提供 synthesizable 的 blackbox（`*_bb.sv`）与行为模型两个**文件**视图，端口一致；双视图只允许通过两份互斥 filelist 选择（见下），禁止用 `ifdef SYNTHESIS` 分支实现（§3.1/§11）；综合 filelist 只包含 blackbox 视图，有 vendor 宏的阵列在宏到位后替换为厂商 wrapper。
- 两个视图共享同一接口契约与参数（深度/宽度/端口/延迟）；不得让仿真模型决定综合结构。
- filelist 必须互斥：`rtl/mem/filelists/sim.f` 只含功能模型，`rtl/mem/filelists/synth.f` 只含 blackbox/综合 wrapper；任何文件同时出现在两份清单即失败。DC 只读 `synth.f`（行为模型被读入会推断出巨量 flop、污染面积/时序）。
- 读写同址冲突、字节写掩码、ECC/parity 钩子的行为在 wrapper 注释中写清。

## 7 注释与检索标签

- 模块头必须写：职责、时钟/复位、参数含义、关键不变量、所属规格段（`@spec-ref`）。
- 每个 `always`/`assign` 组写块注释：解决什么问题、前置条件、边界条件；不写逐行复述。
- `@spec-invariant` 记录「故意不做的事」；`@agent-caution` 记录改动风险；`@last-changed` 仅在语义变更时更新。
- 注释与代码不一致视为缺陷；修改代码必须同步更新块注释与标签。

## 8 基础 IP 与 SRAM 的专用生成流程

- **基础 IP 与 SRAM MUST 由专用程序生成，禁止手写替代**：
  - 数据通路基础 IP：`$TOOLS`（Pif 生成器）；
  - SRAM/register array：`rtl/mem` 的 SRAM 生成器（由 `rtl/mem/sram_inventory.json` 驱动），输出 wrapper + 行为模型；
  - 生成器参数与版本必须记录在生成物 README 中，可一键复现。
- `rtl/gen/` 下文件只读；需要不同参数时重新生成，不手改。
- 每个生成 IP 必须附：生成命令与参数、`ipgen sim` 结果、生成站点 `vendor-check` 与 `lec` 结果（放 `rtl/gen/<ip>/README.md`；生成站点 = 远端综合/验证节点，`vendor-check`/`lec` 为 ipgen 子命令，命令与证据格式见各 IP 的 README）。
- 手写 wrapper 负责位宽/时序/复位适配，wrapper 也要有模块头注释与断言。
- 生成 IP 的参数必须与 `params_pkg` 中的配置一致；不一致时以规格为准并重新生成。`sram_inventory.json` 的 `params_snapshot` ↔ `params_pkg` 对账为 §9 门禁项（`gen_sram --check` 第 5 判据；判据合入前为提交前人工核对项）。
- 生成器模板可注入 DC/VCS 指令（见 §3.1），但必须以注释/标准 attribute 形式存在，且记录在生成 README；禁止在生成物上手工追加指令。

> EDA 长作业（DC/PT/PR/VCS）看护规则：禁止死等，日志+CPU 双指标，30 min 停滞即处理。

## 9 Lint、格式与清单门禁

提交前必须全部通过：

```bash
bash utils/rtl_lint.sh                    # verilator -Wall，errors=0；warning 分类入报告
python3 utils/spec_width_check.py         # 文档/类型位宽对账，errors=0
bash utils/rtl_manifest.sh                # 生成模块清单（manifest）
bash utils/gen_sram.sh --check            # rtl/mem 生成物漂移、filelist 互斥、synth 侧禁用 token
python3 utils/timing_budget_check.py      # timing_budget.json 登记/字段/闭合检查
python3 utils/goal_check.py --verify      # goal 台账与证据存在性（聚合 width+budget 两项子检查）
python3 utils/code_size_check.py          # 文件规模门：手写代码文件 ≤600 行、存量超限文件未增长
```

- lint warning 必须在报告里逐条分类（真问题/工具误报/已豁免），不得静默 `-Wno-*`。
- **latch 告警逐实例分类**：有意为之（符合 §3 latch 策略）→ 在 「latch 豁免清单」 登记并随 PR 提交（与 §3 第 3 条同一清单），并在代码处使用实例局部 `lint_off/lint_on`；未登记或意外产生的 latch → **error**，必须修掉，不得用全局 `-Wno-LATCH` 掩盖。
- 「模块清单（manifest）」必须与源码同步（模块/实例/端口变化后重跑）；未同步视为失败。
- 所有 RTL 文件必须能被 `verilator --lint-only --language 1800-2017` 解析。

## 10 开发循环与 DoD

单个模块的固定循环：

1. 读规格（「微架构规格」的 `<block>` 篇、「接口规格」）并列出端口/参数/不变量；
2. 登记 timing budget（§2.1）与 IP 边界，确认输入到达/输出要求；
3. 写骨架（端口 + 注释 + 断言占位）→ lint 0 error；
4. 写数据通路/控制 → 单元 TB（定向 + 随机）；
5. 与 ISS/参考模型对拍（该模块可独立仿真的部分）；
6. 更新「模块清单（manifest）」；
7. 提交（owner 一个文件集），在 PR/commit 说明里附 lint/unit/manifest 结果。

模块 DoD：lint 0 error、unit TB 全过、接口与 JSON 同步、注释/标签完整、无未声明的跨模块组合路径、**timing budget 已登记且 block 级综合闭合**、作为独立 IP 可单独例化与回归。

**评审卷宗 DoD**：`plan/ongoing/ledger_review.tsv` 中 `status=open` 的 blocker 必须为 0；所有 major 必须有台账行（owner + 复现 TB/证据），修复后回写 `fixed` 并附证据路径。未入台账的评审缺陷视为未修复。

**冲突处理**：RTL 与 `@spec-ref` 不符时停止，给出「代码现状 vs 规格原文」短对照，由规格 owner（注册表见 §1 `plan/ongoing/owners.tsv`）裁决；不得自行改规格迁就代码。

## 11 禁止清单

- 禁止**未声明/意外**的 latch（有意 latch 仅按 §3 的命名/注释/实例局部 waiver/时序评审规则放行，且控制路径与握手路径一律禁止）、组合环、门控时钟、隐式 CDC、`initial`（仿真初始化除外）、`#delay`、`force/release`。
- 禁止在 RTL 中推断大 SRAM/大 CAM；禁止绕过 `rtl/mem/` 直接写阵列。
- 禁止修改 `rtl/gen/` 生成物；禁止手改 `types_pkg` 字段而不改「接口规格」。
- 禁止用 `ifdef` 做「综合/仿真语义不同」的逻辑；禁止按测试名/地址特判。
- 禁止把实验性参数覆盖提交进主线；实验走 `ifdef` + 单独 evidence。

## 12 综合脚本与 SDC（模板与已知坑）

综合是「可综合性 + 时序可实现性」的唯一证据来源。脚本写错，报告会给出看起来很好但毫无意义的数字。

### 12.1 运行方式

- 只在远端综合站点执行，统一走 `utils/dc_synth.sh`：
  - 三阶段 `link` / `compile` / `incr`；`link` 分钟级回答「可综合性」。
  - 内建 SRAM blackbox、`compile_ultra -no_autoungroup`、多核与 LSF 提交。
  - 参数：`PERIOD`（周期目标）、`TOP`、`OUT`、`N`、`MEM`、`--blocks` 分块并行。
  - **约束注入点**：`--extra-tcl <file>`，脚本按文本把内容追加到生成的 `dc.tcl` 末尾。
  - **注入片段的执行环境**：远端 `run.sh` 只 `export DC_DB`，工作目录是该 run 的 `run/<wd>/`；`PERIOD`/`top` 在生成时已作为文本写死进 `dc.tcl`，**没有**同名环境变量，也没有 `$OUT`。片段里用 `$env(...)` 会直接报 can't read env。报告写 `report/*.rpt`，网表写 `netlist/`。
- 产物落 `logs/synth/run-<ts>/{top_*,blk_*}/{report,netlist,run.log}`，`latest` 由主会话发布。
- 登录节点禁止直跑 `dc_shell`；本地只做脚本编辑与结果解析。
- 退出码即结论：`0` 成功、`2` 用法错误、`3` 环境/提交失败、`4` DC 失败。CI 只认退出码，不解析日志文本。

### 12.2 脚本编写规则

| 规则 | 要点 |
|---|---|
| 单一入口 + 变量化 | `PERIOD / TOP / OUT / LIB / N` 全部走环境变量或命令行；不写死绝对路径 |
| fail-fast | 每步检查返回码；`set -uo pipefail`；错误不许被 `|| true` 吞掉 |
| 独立输出目录 | 每次 run 带时间戳目录；`latest` 只由主会话发布，并行任务互不覆盖 |
| 阶段可重入 | `link` 结论缓存、`incr` 复用 ddc；除显式增量，重复执行必须得到同样结果 |
| 日志与报告分离 | `run.log` 记录命令与告警，`area/timing/qor` 各自独立文件 |
| 分块并行 | 分块综合的边界未约束，只能用于「这一块能不能综合」的初筛，不能当签核 |

### 12.3 SDC 编写规则

- **时钟**：`create_clock` 明确 period 与 waveform；分频/门控输出用 `create_generated_clock`；IO 用虚拟时钟。
- **IO**：`set_input_delay` / `set_output_delay` 相对虚拟时钟给出，且要**成对覆盖所有端口**（含未使用的旁路端口，宁可用保守值也别漏）；没设就是乐观，报告不可信。
- **例外**：`set_false_path` 只用于真异步或静态信号；跨域组合用 `set_max_delay` 而不是 false path。
- **多周期**：`set_multicycle_path <N> -setup` 必须配 `set_multicycle_path <N-1> -hold`，否则 hold 会按原单拍检查而在后端炸出来；每条例外都要写理由与 owner。
- **异步**：用 `set_clock_groups -asynchronous`；不要用一堆 false path 代替时钟组。
- **环境**：`set_driving_cell`、`set_load`、`set_clock_uncertainty`、`set_clock_transition` 都要显式给出，不依赖库默认。
- **derate**：`set_timing_derate` 分 cell/net 设置，报告同时给 raw 与 derated 两套数。
- **单位**：约束文件内统一单位（ns/ps、pF/fF），与库一致；混写单位是经典事故。
- **命名**：时钟与端口名必须与 RTL 一致；脚本顶部集中定义名字变量，正文不散落字符串。

### 12.4 已知坑

| 坑 | 现象 | 规避 |
|---|---|---|
| 时钟名写错 | 全设计 unconstrained，报告却「零违例」 | 出报告前 `report_clock` 核对数量与名字 |
| 忘设 IO delay | 边界时序假乐观，后端才炸 | IO 约束写进模板，缺一项即脚本报错 |
| `set_false_path` 一刀切 | 真实路径被吞，WNS 假好 | 例外逐条登记 owner + 理由，评审时逐条看 |
| 未做 derate | 数字与站点结论不可比 | 默认开 derate，raw 与 derated 都出 |
| 多 corner 混库 | 时序数字失真 | 每次 run 固定 corner 并在报告头写明 |
| SRAM 用行为模型进综合 | 推断出巨量 flop，面积与时序崩 | 综合 filelist 只含 blackbox 视图 |
| 生成 IP 被优化改写 | 与 `vendor-check` 结论对不上 | 对 `rtl/gen/**` 设 `dont_touch` |
| 分块结论当签核 | 边界无约束，乐观 | 签核只用全核综合 |
| 并行任务共目录 | 互相覆盖，结果来源不明 | 每 job 独立 work 与输出目录 |
| 日志重定向丢告警 | 失败原因查不到 | 日志落盘且保留 DC 原话 |
| 单位混写 | 差几个数量级 | 单位统一，模板固定 |
| 未跑 `check_timing` | 悬空 endpoint 未知 | 作为门禁项，非空即失败 |

### 12.5 出报告前检查清单

1. `check_timing` 报告无 `no_clock` / `unconstrained_endpoint` 段落，unconstrained 端点计数作为硬门禁（调用侧对报告计数，非零即失败，不是「看一眼」）。
2. `report_clock` 的时钟数量与名称符合预期（含 generated clock）。
3. false path / multicycle 列表逐条有 owner 与理由。
4. WNS 给 raw 与 derated 两套，附约束文件 hash。
5. 面积报告含层次，黑盒（SRAM）单列。
6. netlist、约束、日志、报告一并归档到本次 run 目录。

### 12.6 模板

`utils/dc_synth.sh` 已经负责：库/环境加载、`analyze`/`elaborate`、`create_clock`、`compile_ultra -no_autoungroup`、报告与产物。你只需要提供两段片段：

1. **`extra.dc.tcl`** —— 通过 `--extra-tcl` 注入，追加在脚本生成的 `dc.tcl` 末尾，用于补充环境、例外登记与额外报告。
2. **`constraints.sdc`** —— 可独立评审的约束文件，由 `extra.dc.tcl` 里 `source` 进去。

`extra.dc.tcl`（注入片段；远端无环境变量，勿重复 `create_clock`）：

```tcl
# extra.dc.tcl — 由 utils/dc_synth.sh --extra-tcl 追加到远端 run 目录的 dc.tcl
# 远端只有 DC_DB 一个环境变量；工作目录 = run/<wd>/；报告写 report/
set CLK      clk
set SDC_FILE constraints.sdc

# 环境：从主时钟派生周期，避免与 dc.tcl 里的 create_clock 不一致
set PERIOD [get_attribute [get_clocks $CLK] period]
set_load 0.05 [all_outputs]   ;# 负载按站点实际取值，不要由周期推导
set_clock_uncertainty 0.05 [get_clocks *]
set_clock_transition  0.05 [get_clocks *]

# 约束与例外
source $SDC_FILE

# 收尾检查（文件写在本次 run 的 report/ 下）
check_timing -verbose > report/check_timing_extra.rpt
report_qor            > report/qor_extra.rpt
```

`constraints.sdc`（与 `extra.dc.tcl` 同目录，需一并同步到远端 run 目录）：

```tcl
# constraints.sdc — IO、多周期、异步组、derate
# 主时钟已在 dc.tcl 建好；这里只补边界与例外
set PERIOD [get_attribute [get_clocks clk] period]
create_clock -name vclk -period $PERIOD
set_input_delay  0.1 -clock vclk [all_inputs]
set_output_delay 0.1 -clock vclk [all_outputs]

# 多周期：setup N 必须配 hold N-1
# set_multicycle_path 2 -setup -from [get_pins ...] -to [get_pins ...]
# set_multicycle_path 1 -hold  -from [get_pins ...] -to [get_pins ...]

# 异步域：用 clock group，不用 false path
# set_clock_groups -asynchronous -group [get_clocks clk] -group [get_clocks sysclk]

# derate 与 uncertainty 分开设
set_timing_derate -cell_delay 1.05
set_timing_derate -net_delay  1.15
```

要点：

- 模板只写「结构与顺序」，站点库路径、operating condition、blackbox filelist 由脚本注入。
- `constraints.sdc` 不会被脚本自动同步：先 `rsync` 到远端 run 目录，或在 `extra.dc.tcl` 里用绝对路径引用。
- 每条例外（false path / multicycle / max_delay）在文件里留一行注释：路径、理由、owner；评审逐条看。
- 先读脚本生成的 `dc.tcl`：它已建主时钟、设了 `search_path`/`WORK`、并对复位端口加了 false path；片段里重复定义会冲突。

