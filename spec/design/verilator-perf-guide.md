---
title: "Verilator 仿真提速指南（OPENPIF 实测）"
type: narrative
purpose: guide
audience: both
direction: output
status: review
version: "1.0.0"
created: 2026-11-17
related_docs:
  - ../wbs-flow.md
  - ../../utils/README.md
section_meta: "@meta"
---

| 我需要… | 章节 |
|---|---|
| 先看该动哪里 | §2 收益阶梯 |
| 按 workload 取值 | §3 标定表 |
| 命令怎么写 | §4 推荐命令 |
| 为什么这么快/这么慢 | §5 RTL 侧做法 |
| 单跑并行到顶后换维度 | §6 |
| 构建缓存与踩坑 | §7 |
| 怎么量才可信 | §8 |
| 排障 | §9 |

# Verilator 仿真提速指南（OPENPIF 实测）

## 1 概述

- 目标读者：要让 OPENPIF RTL 仿真跑得更快的会话/工程师。
- 一句话原则：**量级收益来自 RTL 建模方式与 workload 和 mtask 的匹配；flags 只能给 1.3–1.6×，建模能给 40–67×。**
- 读完能做的事：给任意 workload 选出正确配置，并能判断「是模型慢」还是「是参数没调对」。

## 2 收益阶梯（从大到小，均为本项目实测）

| 措施 | 实测收益 | 代价 / 前提 |
|---|---|---|
| RTL 行为模型改生成期展开（ECC 编解码） | coremark i1 **1.0k → 66.8k 拍/s（≈67×）**；boot 上「ECC 全开 vs 关 L2 ECC」的差距从 **×62.7 降到 1.2–2.1×** | 改 RTL；接口不变、行为逐位一致 |
| `--threads 4`（相对 1） | boot **+33%**；coremark t4 +42%、t8 +63% | 编译 +9 s；t8 以上对 boot 反而变慢 |
| 不加 `--public-flat-rw`（只在需要 probes 时加） | 18.5k → **123k 拍/s** | 该开关会禁用信号合并/内联 |
| `-O3 -march=native`（默认已开） | 相对 `-Os` **+57%** | 只能本机跑（`.so`/二进制不可迁移） |
| `--vl-define OPENPIF_ECC_L2_OFF`（boot 通道） | **+26%~51%** | 关掉 L2 ECC 检查，功能验证口径需注明 |
| gcc 反馈式 PGO（`-fprofile-use -fprofile-correction`） | +2.3% | 需要两轮编译（gen 轮加 `-LDFLAGS -lgcov`） |
| `--compiler clang`（12.x） | +1.7% | 与 gcc 差异在噪声边缘 |
| 剩余 12 个旋钮（`--x-assign`、`--output-split`、`-CFLAGS -O2` 等） | ±1.5%，**无收益** | — |
| `--jobs N`（12/32/64 = 87.5/80.8/82.2 s） | 只影响**编译**时间，对运行时无效 | Verilate 段单线程是天花板 |
| `-flto`、`--prof-pgo` | 不可用（实测失败） | — |

## 3 标定表（本机 192 核，Verilator 5.054，gcc-toolset-13）

| workload | 窗口 | threads | 拍/秒 |
|---|---|---|---|
| Linux boot（banner 前） | `--stage opensbi`，4M 拍 | 1 / 2 / **4** / 8 | 58.5k / 61.4k / **77.6k** / 59.6k |
| Linux boot（跑到 banner 4 925 643 拍） | 全段 | 4 | **78.1k** |
| Linux boot，ECC 全开 | 4M 拍 | 4 | 36–67k（共享机竞争，区间） |
| coremark i1（ECC 关） | 200k 拍 | 1 / 2 / 4 / 8 / 16 | **51 269** / 58 292（×1.14）/ 72 701（×1.42）/ **83 647（×1.63）** / 41 641（×0.81） |

要点：**最优 `--threads` 与 workload 相关**（boot 甜点是 4，coremark 一路到 8）。`util=` 只能当下界判据：`util≈100%` 说明线程没干活（多半是二进制与 `--threads` 不匹配）；反过来 `util>100%` **不代表更快**——mtask 屏障上的空转同样计入 CPU（boot t8 实测 `util=798.6%` 却比 t4 慢 23%）。唯一判据是同一 workload 的拍/s。

## 4 推荐命令

```bash
# boot（core 顶层，脚本默认 threads=4）
bash utils/run_boot_verilator.sh --stage opensbi --max-cycles 12000000 \
    --idle-cycles 0 --progress 4000000 --vl-define OPENPIF_ECC_L2_OFF

# 裸机用例（coremark 等，指标解析靠 RESULT）
OPENPIF_SIM_THREADS=8 bash utils/rtl_sim.sh --case m5_coremark_i1

# 需要 pc/mcause 探针时（明确接受 ~6.7× 变慢）
bash utils/run_boot_verilator.sh --stage kernel --probes
```

## 5 RTL 侧做法（可迁移到别的行为模型）

1. **把运行期循环改成构造期常量**：ECC 的 `encode`/`decode` 原来是变长位循环，改成 `PMASK[j]` 常量掩码（`^(data & pmask)`）+ syndrome→位号常量表 `DI_TAB[syn]`，用「扁平打包向量 + 逐项 generate 常量驱动」构造。
2. **不要用 `localparam <unpacked array> = f()`**：Verilator 5.054 会**静默清 0**（做错过一次，症状是随机错位但不报错）。
3. **不要为了门控编码器去扩端口**：加 `i_enc_en`/`i_dec_en` 只换来 ±2%，却要改 13 个例化点，并触碰 DC 的 VER-721（input 端口无默认值）。
4. 结果检查：`perf stat` 看「主机指令/仿真拍」（ECC 案例：6.32M vs 关 ECC 的 145k）；`perf annotate` 找最热的 `nba_comb__*`（ECC 案例占 93%，其中 L2 ECC 又占 96%）。

## 6 单跑并行到顶后：换并行维度

单次仿真的每拍并行度受 mtask 图限制（§9.1）。要再快只能换维度，共三种，含义与代价不同：

| 维度 | 做法 | 缩短「单个长跑」？ | 提高「批量吞吐」？ | 关键约束 |
|---|---|---|---|---|
| 实例扇出 | N 个独立进程各跑一份（不同用例/参数/段） | 否 | 是 | 内存带宽会折减，需实测 `speedup` 基准；`boot_parallel.sh --cold --jobs N` 直接调 `boot_sim` 二进制 |
| 时间片切分 | System.map 符号处分段 + checkpoint/resume，各段并行 | **是** | 是 | 段边界 MUST 是符号；每段用 `qemu_ckpt.py` 的黄金态起跑，段末 `state_hash` 必须与 QEMU 一致 |
| 时间轴压缩 | `OPENPIF_MTIME_DIV=N` 让 tick 变稀，内核用更少拍完成同样的工作 | **是** | — | DTB `timebase-frequency` MUST 保持 1 MHz（一起除会相消）；N 取错会 tick 活锁 |

要点：

- 扇出要带 `OPENPIF_ALLOW_CONCURRENT_STAGE=1`：`run_boot_verilator.sh` 默认按 `--stage` 全进程互斥（cmdline 匹配，不看 `--out-dir`，也不因 `--resume` 豁免），多个同 stage worker 会互相判死。该 env 只跳过这层 PID 判定，**log_dir 级 `.run.lock` 仍生效**，所以每个 worker MUST 有独立 `--out-dir`/`OPENPIF_RUN_DIR`。`utils/boot_parallel.sh` 已自动导出它；`--cold` 模式则根本不经 wrapper，直接调 `boot_sim`。
- `--threads` 是**构建期**属性：远端/另一台机跑必须与本地构建一致，否则 Verilator 直接 abort。
- 分段并行的正确性判据是「段起点状态 = 前段终点状态」+「段末 `state_hash` = QEMU 参考值」，不是「跑完了没报错」；预算不足被截断的段用 `boot_parallel_retry.sh` 加预算重跑，别混进结论。
- 扇出的实际并发上限由内存带宽决定，不是核数：先用小规模（`--jobs 8/16`）量折减率，再按 `jobs × 折减率` 估算总吞吐。

## 7 构建缓存与踩坑

- obj 目录按**构建指纹**命名（含 `--threads`、`--vl-define`、`-CFLAGS`、RTL/harness 内容）：改这些会自动重编，**首次变慢属正常**。
- 复用错二进制的典型症状：以为在跑 t4，`util` 只有 99.8%（跑了 t1 的模型）。
- `--probes` 需要 `--public-flat-rw`，是**另一个构建**；等价性验收不要带 probes。
- `run_boot_verilator.sh` 的「同一 stage 已在跑」检查是**全局**的（跨树、不看 `--out-dir`）⇒ 并行跑 boot 会互相挡住。
- `--march=native` 生成的二进制不可跨机，需要远端跑就只能推源码重建或用 LSF 通道。
- 长跑用后台 + 日志文件，别用 `sleep` 轮询；日志过滤别把 `RESULT`/`perf wall=` 行吃掉。

## 8 测量纪律（结论可信的前提）

- 固定窗口（boot：`--max-cycles 4000000 --idle-cycles 0`），`拍/秒 = 拍数 ÷ 仿真墙钟`；**编译时间单列**，不要倒推。
- 同一样本 ≥2 次取中位；本机多租户，同配置可差 ±20%（ECC 全开尤其敏感——同 md5 二进制，差异纯来自外部带宽竞争）。
- 只比同树同镜像同 hex；不同 RTL 快照的数字不具可比性。
- 报结论给区间与排序，别报单点。
- 注意 workload 代表性：挂死的 core 每拍照样跑但不访存，同样 4M 窗口会**偏高 2.8×**（VCS 54.3k vs 真 boot 19.8k）。

### 8.1 长跑进度可见性（不用等进程结束）

- 心跳行：`[boot] progress cyc=… retire=… pc=0x… priv=… traps=… uart=… dmem_rd=… dmem_wr=…`，节奏 = `--progress N`（默认 1 000 000 拍）。**每条心跳立即 `fflush`**（2026-11-17 起；此前只有每 1e6 拍的周期 flush，stdout 经 `tee` 是块缓冲，`--progress` 调小也看不到细节）。
- `uart.log` 同节奏 flush（同一分支里 `fflush(ufd)`）⇒ guest 的串口输出在跑的过程中就能读。实测：`--stage kernel --progress 500000` 跑到 `cyc=4 999 999`（进程仍在跑）时 `uart.log` 已 90 B（banner + 后续 printk），`cyc=5 499 999` 时 314 B。
- 取用方式：后台任务直接看管道（omp 的 `proc://<id>/streams`）；或读文件 `tail -c 2000 logs/boot/<out>/sim.log`、`rg -c '\[boot\] progress' <sim.log>`。
- 判读三条：`retire` 增长 = 在干活；`retire`/`pc` 长时间不变 = 挂死（不是慢，常见于 RTL 回归，见 `slice-boot-hang-bisect.md`）；`uart=` 增长 = guest 已开始打印。
- 需要秒级粒度就 `--progress 100000`（≈78k 拍/s 下约 1.3 s 一条）；想提前收尾用 `--idle-cycles N`（无退休 N 拍即停），别等满 `--max-cycles`。

## 9 排障

| 症状 | 诊断 | 处置 |
|---|---|---|
| 线程加了但不变快 | `util≈100%` 只说明线程没干活（下界判据）；`util>100%` 不代表更快（屏障空转计入 CPU：boot t8 `util 798.6%` 仍 −23%）。`UNOPTTHREADS` 说明有 mtask 切不开，但**不能单独当判据**（coremark t8 带该警告仍最快 ×1.63） | 以同一 workload 的拍/s 为准逐 workload 定；boot 用 4，coremark 用 8 |
| 某段突然变慢 | `perf annotate` 找热函数；多数是某个 `nba_comb__*` | 改对应行为模型，不要先调 flags |
| 编译 90 s 以上 | 生成 `.cpp` 行数暴涨 | 精简热模块（ECC 案例：991 627 → 647 814 行） |
| `RESULT` 消失 | 日志过滤/`max-cycles` 截断 | 保留 harness 输出行；区分「阶段失败」与「窗口截断」 |

### 9.1 `UNOPTTHREADS` 的含义与查法

原文：`%Warning-UNOPTTHREADS: Thread scheduler is unable to provide requested parallelism; suggest asking for fewer threads.`

- Verilator 在**构建期**把 `always`/`assign` 逻辑切成 mtask，运行期按依赖图调度；mtask 之间必须有「时钟沿/寄存器」边界才能并行。请求的 `--threads` 超过图里可用的并行度时，多出的线程只能等——这就是该警告。
- 查结构：看 `<Mdir>/V<top>__ExecGraph__Slow.cpp`。boot 模型实测（`openpif_core`，t4 与 t8 构建各一份）：

| 指标 | 值 |
|---|---|
| mtask 数 | 54（t4）/ 67（t8） |
| 总 cost | 602 642 / 610 840 |
| 最大单 mtask | **55 017（占总 9.0–9.1%）**，t4/t8 完全相同 |
| 代价 | t4 77.6k 拍/s → t8 59.6k（−23%）：线程变多但依赖链不变，只多了同步与 cache 抖动 |

- 处置顺序：① 先把 `--threads` 降到实测拐点（boot=4）；② 仍有警告就查最大 mtask 落在哪个模块，把它内部的**跨寄存器组合链**断开（或把阵列操作拆成独立状态边界），mtask 才切得开；③ `--output-split*` 只切文件、不改 mtask 结构，别指望它；④ 单时钟域强耦合的核，天花板就是「独立工作单元数」——上不去就改用多实例/时间段并行，不要指望单次仿真的每拍并行。

## 10 延伸阅读

- `utils/README.md`（`rtl_sim.sh` / `run_boot_verilator.sh` 的完整参数与语义）
- `testSim/reports/boot-engine-comparison.md`、`testSim/reports/engine-perf-summary.md`（与 VCS 的对比、样本方差）
