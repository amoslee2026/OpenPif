---
title: "CoreMark-Pro 裸机 RTL Trial — 发现与证据"
type: composite
purpose: readme
status: draft
version: "0.1.0"
created: "2026-12-02"
updated: "2026-12-02"
audience: both
direction: output
tags: [coremark-pro, rtl, iss, ledger-leak, i184]
related_docs:
  - upstream/docs/Application Note CMP01-Porting CoreMark-PRO to Bare-Metal.pdf
  - ../../plan/ongoing/ledger_review.tsv
section_meta: []
---

# CoreMark-Pro 裸机 RTL Trial — 发现与证据

## 快速导航

| 我需要… | 看哪节 |
|---|---|
| sha 负载触发的 ledger-leak 断言（I-184 域） | 发现 F-1 |
| parser 负载 RTL↔ISS 分歧（LSU 方向） | 发现 F-2 |
| ISS 无单精度 FP 执行的口径 | 附带事实 |
| 各 workload ISS/RTL 现状总表 | workload 现状 |

状态：trial 进行中（ISS 验证完成；RTL 长跑并行中）。上游 @4832cc6（浅克隆，见 `upstream/`），
port 见 `port/`（CMP01 官方裸机路径：MITH + 适配层最小改动）。

## 发现 F-3：sha-ver 全程跑完但 digest 判负 + newlib 堆断言（静默访存数据破坏家族；F-2 的更早复现点）

- 现象：sha-ver（`-v1`）**全量跑完**：retired=51,568,953（ISS 51,568,693，仅 +260 =
  错误路径开销；计算期**控制流零分歧**）、cycles=30,365,662、IPC 1.6983；verify 比对
  32 字节 digest 逐字节不等 ⇒ 打印 `SHA256 ERROR in validation!` + 错误 digest，
  `-- sha-test:ERRORS=1`；随后结果打印 `%e` 进入 newlib `_dtoa_r` → `Balloc` 返回
  NULL → 断言（`mprec.c:783`）→ `abort()` → `_exit(1)` → `bm_exit(1)` ⇒ tohost=3
  （**注意：该 tohost=3 来自 newlib abort 路径，不是 MITH th_exit(THE_FAILURE)**）。
  UART 里空 `expect,` 是上游 printf bug（`shabench.c:185`
  `th_printf("expect,%s\n")` 漏传 `digest_string`），与 RTL 无关。
- 判读：数据集 preset[0] = 1 MiB（`shabench.c:20`，`define_params_sha` 取 idx=0），
  14 MiB 堆不可能耗尽 ⇒ `Balloc`/malloc 返回 NULL 只能是**堆 arena 元数据被改坏**；
  与 digest 错值同源 ⇒ 计算期即发生**静默 store/load 数据破坏**（值级，控制流不变）。
  同 F-2 家族、且是**更早/更省的可复现点**（51.5M 指令全量跑完、仅在末尾 260 条
  走错误路径）。独立于 F-1（rename 账本，布局敏感——sha-perf 同 compute 不同布局
  在 9.67M 拍触发 miskill 断言，未走到 verify）。IPC 1.6983 数量级可信但被污染，
  不得作为 sha 正式性能数字。
- 证据指针：`logs/rtl_core/shared/cmp-sha-ver/`（result.json uart 全文、sim.log）；
  ELF sha256 `34e4611ee69aaf2863c4660d670485b7561e296125504a3eb37170e2973e3056`。

## 发现 F-1：sha 负载触发 rename/FTQ 账本域 ledger-leak 断言（I-184 域残余缺口证据）

- 断言：`rtl/rename/openpif_rename_top.sv:1706`
  `rename: kill range zeroes id 1 cnt=11 but 11 uop(s) survive truncation at tag 48 - ledger leak (miskill)`
- 触发点：sha-perf 进入计时区（`al_signal_start` 后不久），cycle ≈ 9.67M；sha-ver 同 ELF 同路径，
  最后日志在 cycle ≈ 9,651,956（同区间，预期同样 abort，通知未落）。
- 对照（同一 ELF，ISS `temp/cmpro-iss`）：**PASS** —— retired=51,568,693、tohost=1、traps=0、
  `fails=0`、`-- Done:sha-test=1050863061`。功能正确性与 RTL 前段执行（>9.6M 拍）均无分歧。
- 归因：**I-184 账本域**（`plan/ongoing/ledger_review.tsv` I-186 critical in-progress：FTQ 归还账目
 不符；I-196 critical：`rename_top:1066` 同签名 ledger-leak，ftq_squash_from_o 边界误杀）。
  A2 验收口径「CoreMark miskill=0/leak=0」未覆盖本负载图案；CoreMark（i1/i10）从不触发。
- 定位：trial 范围**不修** `rtl/rename`（DoD-0 禁动区）；建议由 I-184 域 owner 在
  `ledger_review.tsv` 补一行残余缺口证据。
- 证据指针：
  - sim.log：`logs/rtl_core/shared/cmp-sha-perf/sim.log`（断言原文 + `Info: Starting Run...` 前后文）
  - ELF：`testbenchs/coremark-pro/build/sha-perf.elf`，
    sha256 `357af0b2b93aa8ac2d7b44fff6b8bf7d832b929dde833fef22296822718c7898`
  - 构建：真核 wrapper `verification/tb/core/openpif_core_dut_rtl.sv`，fp `67975b6ece6a6ba2f7de3ac01e7758e9`
    （`--threads 8`），`+no_shadow_prf`，`--max-cycles 130000000`
- 复现：
  ```bash
  bash testbenchs/coremark-pro/port/run_workload.sh rtl \
       testbenchs/coremark-pro/build/sha-perf.elf 130000000
  ```

## 发现 F-2：parser 负载 RTL↔ISS 分歧（整数负载，真核功能 bug 候选，指向 LSU/访存）

- 现象：par-ver RTL 跑到 **retired=136,651,129 / cycles=64,926,795（IPC 2.1047）** 后
  `th_exit(THE_BAD_PTR)`（tohost=5 ⇒ code=2），UART 报 **"Bad data"**
  （`benchmarks/darkmark/parser/parser.c:254`：`ezxml_child(person,"data")` 返回 NULL
  ⇒ ezxml 解析出的 XML 树内容已损坏）。
- 对照（同一 ELF，ISS）：PASS，retired=180,769,789、fails=0、tohost=1。**退休数不等**
  （136.65M vs 180.77M，-24%）⇒ 两侧执行流分叉；parser 为纯整数负载，无 ISS SP 缺口借口。
- 佐证（par-perf，`-i1 -v0`）：同样在 **retired=136,933,415 / cycle=65,404,030** 进入
  **DEADLOCK**（rob_count=37 冻结 20000 拍、instret 不涨、halted=0/mcause=0），且
  FTQ `seen=239 cnt=31200792039685`（垃圾值）与 `ftq_count=8` —— 账本已坏；AXI
  addr-0 warn 簇恰在停滞起点（cycle=65,384,030）前重现（`tb_openpif_core.sv:964`
  DEADLOCK 断言，tail 已写 `.tail`）。两模式分歧点一致（~136.7M retired），
  表现不同（-v1 THE_BAD_PTR 退出 / -v0 后端死锁）⇒ 分歧可复现、后果路径分支。
- **证据口径警示**：`[tb] WARN: AXI 访问越界` 打印的是当拍 `m_araddr/m_awaddr`
  **总线现值**（TB 时钟块显示），不是 RAM 模型登记的出错地址（`w_addr/r_addr`），
  且读写越界共用 `err_o`、均不中止仿真——本 trial 仅将其作**时间相关标记**，
  不得据此判定「核心访问了地址 0」或「LSU 越界写」；如需作为 F-2 线索，须先改
  TB 打印模型内捕获地址并区分读/写源（TB 为共享设施，未在本 trial 改动）。
- 判读：真核功能 bug 候选（首疑 LSU/访存正确性——parser 为堆密集 + 字节级拷贝负载；
  注意 `wt/LsuRework` 工作树正在重构 LSU，本证据高度相关）。分歧首点未定位
  （本轮 `--no-trace`；定位需 RTL retire trace ↔ ISS `--trace-stream` 值级对拍，
  1.3 亿条指令量级，建议由 LSU/验证 owner 用 `verification/tb/core/val_diff.py` 流程接手）。
- 判读红线：**IPC 2.1047 是分歧后状态，不得作为 parser 性能数字引用。**
- **根因判别（shadow 判别器，2026-12-02）**：`QY_CMPRO_STRICT_SHADOW=1`（影子 PRF 全开，
  `logs/rtl_core/shared/cmp-par-ver-shadow/`）重跑 **逐拍复现同一分歧**（retired/cycles/
  tohost 与关影子 run 完全一致）且无 `STALE-READ`/`MISMATCH` ⇒ **PRF/bypass 读值类根因
  排除**；F-2 指向非 PRF 数据通路（值级访存破坏或 ISS/TB 内存模型差异）。
- 证据指针：
  - `logs/rtl_core/shared/cmp-par-ver/`（result.json + sim.log）
  - ELF sha256 `a055c4446325af1a6c493a18b28a99ce4b5f83feefc7c504e426a206c9babf10`
  - 构建 fp `67975b6ece6a6ba2f7de3ac01e7758e9`、`+no_shadow_prf`、cap 450M、threads 8
- 复现：
  ```bash
  bash testbenchs/coremark-pro/port/run_workload.sh rtl \
       testbenchs/coremark-pro/build/par-ver.elf 450000000
  ```

## 附带事实（非本仓 bug）

- ISS（`models/model_v2/cmd/iss`）不支持单精度 FP 算术执行：`models/model_v2/isa/decode.go` F[N]MADD 的
  fmt 门只收 D/H，OP-FP 的 S 分支除两条 fcvt 外全部 illegal（本 trial 实测 `0xa0e79853`
  = FMAX.S 在 linpack-SP 首个 FP 区即 trap）。SP 负载只能 RTL 自校验；DP 变体（lin64）
  ISS 可对拍（61.08M retired，fails=0）。

## 各 workload 现状

| workload | ISS（正确性） | RTL |
|---|---|---|
| sha-ver | PASS 51,568,693 retired | **F-3**：全量跑完（51,568,953，IPC 1.70）但 digest 判负 ERRORS=1 + newlib Balloc 断言（静默数据破坏） |
| sha-perf | 同 ELF 不同布局 | **F-1**：miskill 断言 @cycle≈9.67M（I-184 域，布局敏感） |
| lin64-ver / lin64-perf | PASS 61.08M retired | **双双 RTL PASS**（ver 61.08M 逐指令对齐 ISS / perf 61.02M，IPC 0.335，182.2-182.3M cycles） |
| lin-ver / lin-perf (SP) | ISS 无 SP 执行，不可跑 | **双双 RTL PASS**（ver 60.98M / perf 60.93M retired，IPC 0.379，fp=67975b6e 修复前基线档） |
| par-ver | PASS 180.77M retired | **F-2 分歧**：136.65M retired 后 THE_BAD_PTR（IPC 2.10 为分歧后状态，无效性能数字） |
| par-perf | 预期同 par-ver | **F-2 佐证**：136.93M retired 后 DEADLOCK（rob=37 冻结 20000 拍，FTQ 账本垃圾值） |

参考基线：CoreMark i10 RTL = 2,992,052 retired / 1,591,936 cycles（IPC 1.88，
`logs/rtl_core/rvv_final/`）。linpack 实测窗口 IPC≈0.384（bg_6 诊断，30M 拍窗口）。

## 发现 F-4：I-594 L2 whole-CMO scan 核级饿死 L1D 补线（已退回 agent 修复）

- 现象：m3_cmo（含 §9 `dcache.iall`→`ld` 序列）在含 I-594 的 t/cmpro 上 FAIL：
  L1D 补线请求 `src_rdy=0 bank_rdy=0` 恒定（L2 `whole_cmo` scan 占 bank，8192 拍
  零受理）→ `rtl/lsu/openpif_lq.sv:621` LQ replay 等待 >8K 断言 → $stop。
- 干净 A/B：无 I-594 树 PASS（同用例同语料）；agent 的 tb_l2_cmo_scan（独立
  harness）测不到与 L1D refill/NC 流的核级竞争——单元绿 ≠ 核级绿。
- 修复方向已派（arb scan 逐组让位 / 或等价），复验判据：tb_l2_cmo_scan 62/0
  不回归 + **m3_cmo 核级 PASS**（本轮起加入 I-594 判据）。

## 移交与复验路径

- **I-593 实现与验收（2026-12-02，t/cmpro `5291ed1a2`/`44cee23f5`）**：icache.iall/
  ialls/ipa/iva 真实执行面（扩展既有 `rtl/frontend/openpif_l1i_inval.sv` 单行模式
  + decode `xth_icmo_op` + ex_sys/retire/flush_ctrl 的 fencei 序列化接线）。
  正向：tb_fence_inval 扩展后 **125/0**（单行 SMC「重取执行新指令」+ 只清命中行
  [同 set 邻 way/非目标行保持 hit] + epoch 丢 fill + 整表 1024 lane 覆盖 +
  iall≡ialls）、frontend 全套 ALL PASS、decode 定向 **249203/0**、lint 0/51 逐条
  一致。核级：m3_cmo PASS（tohost=1，retired=381）。
- **判别力口径（负向对照已实测，勿误读）**：m3_cmo 在 main `d80bd1040`（无 I-593，
  icache 走 fence.i barrier，而 barrier 本就含 L1I sweep——`openpif_l1i_inval`
  即 fence.i 的清扫引擎）**同样 PASS** ⇒ m3_cmo **不具判别力**（单核 Bare 下
  barrier 与真实执行的架构可见效果一致）。I-593 的判别性证据 = tb_fence_inval 的
  only-hit-line/epoch 用例（对 tag 阵列状态直接断言，barrier 全表 sweep 无法满足
  「只清命中行」）；R-1 反向（**行为变异已实测**）：把引擎 op=2'b10 单行分支临时
  退化为整表 sweep（TB 不变）⇒ tb_fence_inval **FAIL**（only-hit-line 用例全数命中），
  还原后复跑 **125/0** ⇒ 断言具判别力。**I-593 的剩余价值 = 精度/性能**（ipa/iva
  单行 vs 全表 sweep、sync done 语义），由引擎单测覆盖，不冒充架构正确性修复。
- 剩余：I-594（l2cache CIU）、I-595（按行 dcache）复用同款 `cmo_req/op/va/done`
  原语。
- **参考 TB 19 全量集成正式证据（2026-12-02，t/cmpro `01f0fdd92`）**：**PASS 19 / FAIL
  0 / BLOCKED 0**（job 547543，run-20261202T141435Z），**WARNCHECK=PASS fatal=0**
  （suspicious=8 = 已知 TBIFASL 族）。覆盖 I-274 补丁 + I-593 + I-594 修复 +
  I-595 全部集成。三票交付：I-593（icache 4 条）/ I-594（l2cache 整表 3 条 +
  CIU 通道 + scan 让位 + 3 个连带缺陷）/ I-595（按行 dcache 8 条 + 译码装配 bug
  修复）。证据：`logs/vendor_tb/run-20261202T141435Z/`、
  `logs/vcs_compile/run-i595c/`、`logs/regress/legacy_20261202T061259Z/`。
  **欠账**：双档之 TIMING 档（上轮 全量例 BLOCKED 的解析 bug 为独立问题）未跑，
  handoff §3.2 解冻条件还差这一档；main 分支推进待收口方 `git merge t/cmpro`。
- **CoreMark 同树计分矩阵（fp a7ea8619，i10，2026-12-02）**：xpack 计分 ELF
  1,402,293 / **7.1312**（IPC 1.71，crc ok）＝合并前单点拍数完全一致（零回退零增益，
  SC-1-17 仍差 13,404 拍）；**asm9（实验口径，CRC 查表内联，非 EEMBC 合规）
  1,338,962 / 7.4685**——与旧树 fp 991f1c6c 基线逐位一致 ⇒ 集成树零扰动，且实验
  口径已超 7.2 目标（差距在算法/编译侧，非核侧）。证据：`logs/perf/rtl/rev-a7ea86199eb63d7f/`。

- 修复大概率**已在飞**：`git worktree list` 显示 9 个 exp/* 并行工作树，其中
  `wt/FtqLedger`（exp/ftq-ledger）对应 F-1 的 I-184 账本域、`wt/LsuRework`
  （exp/lsu-rework）对应 F-2/F-3 的 LSU 方向（当前正有自己的 core_sim 在跑）。
- 正确动作是**证据转交 + 在修复分支上复跑验证**，而不是在 main checkout 改 `rtl/`：
  main 树的实质风险是**共享构建树污染**（未提交 RTL 会静默进入他人 fingerprint，
  `run_coremark.sh` 的 dirty-guard 即为此设；exp/* 合回 main 时还会语义冲突）。
- 复验时**不得借用他人活跃 worktree**（wt/LsuRework 的 build/ 与日志目录正在被
  占用）；应从目标修复分支开**新 worktree**（仓内惯例 `wt/<name>` + `exp/<name>`）
  跑本目录 `build/*.elf`，判据沿用 FINDINGS 各 F 条（tohost=1、fails=0、retired 对齐 ISS）。
- 改 `rtl/` 属红线动作，按项目约定**先回报确认**再动手。
