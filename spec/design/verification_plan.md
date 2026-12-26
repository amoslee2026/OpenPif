---
title: "OpenPif（原 OPENPIF）验证计划（verification plan）"
type: composite
purpose: test-plan
status: draft
version: "0.1.0"
created: "2026-11-18"
updated: "2026-11-18"
audience: both
direction: output
tags: [verification, test-plan, coverage, coremark, signoff]
related_docs:
  - architecture.md
  - model_spec.md
  - perf_model.md
  - microarch/interface.md
  - ../../plan/goal.md
  - ../../plan/goal.tsv
section_meta: []
---

# OpenPif（原 OPENPIF）验证计划

| 我需要… | 章节 |
|---|---|
| 看验证分几层、每层用什么工具与判据 | §1 |
| 查某条架构/微架构承诺由哪个 TB 检查 | §2.1 |
| 查 19 条 `SC` 判据的证据入口 | §2.2 |
| 看各 tier 的覆盖率目标与采集方式 | §3 |
| 看 CoreMark 怎么跑、性能怎么判 | §4 |
| 看本地工具缺口如何影响判据 | §5 |
| 看 RTL 冻结与性能签字前必须为真的事 | §6 |

判据唯一来源 `plan/goal.md` + `plan/goal.tsv`；承诺来源 `architecture.md`、`model_spec.md`
与 `microarch/*.md`。本文件只做一件事：**把每条承诺落到一个可执行的检查**。任何映射行若 check 为空
或文件不可定位，视为未验证，必须进 `plan/ongoing/ledger_*.tsv`。

路径约定：SV 单元 TB 在 `verification/tb/unit/<block>/`，激励与参考模型在 `verification/testcases/unit/<block>/`；core 级与
system 级 TB 在 `verification/tb/harness/`；ELF 用例在 `verification/testcases/directed/**` 与 `verification/testcases/riscv/**`。
`microarch/*.md` 中偶见的 `verification/testcases/unit/<block>/tb_*.sv` 写法按本约定归一，语义不变。

## 1 验证层次

六级，自下而上：低层失败不进高层，高层失败必须能回落到具体 `L2` TB。

| 层 | 对象与工具 | 入口 | 通过判据 | 单次量级 |
|---|---|---|---|---|
| `L0` ISA 功能 | `models/model_v2/isa` Go ISS；`go test ./isa ./mem ./elf` | `go test ./...`；`go run ./cmd/iss --elf <elf>` | 每指令类参考向量 0 mismatch；CoreMark `total_errors==0` 且 `retired` 与 tohost 自洽 | <1e6 inst，秒级 |
| `L1` 时序模型 | `models/model_v2/core` Go cycle-accurate；`cfg default`（`openpif`，14 级/6-wide）/ `cfg openpiflike`（12 级 OpenPif 校准档，见 `model_spec.md` §3.4） | `go run ./cmd/coremark --elf <elf> --iters <N> --cfg default` | 同参重复 3 次 JSON 逐字节一致；`openpiflike`+F-ELF 落 `7.2±10%`（校准锚点，不计分）；**RTL 性能硬门以 SC-1-17 asm10 ≥7.2 为准（legacy S-ELF ≥9.0/SC-1-11 waived）** | 1e7–1e8 cycles，10 s–2 min |
| `L2` 单元 TB | 每 block 一个 SV TB + Python/Go 参考模型；Verilator 5.054 `--binary --timing --assert` | `bash verification/tb/unit/run_all.sh [--block <name>]` | scoreboard 逐拍 0 mismatch；内嵌 SVA 0 fire；`logs/unit/latest/summary.txt` 该套件 PASS | 1e3–1e5 cycles，秒–分钟 |
| `L3` core 定向 | `verification/tb/harness/tb_openpif_core.sv` + 定向 asm/ELF，Verilator | `bash utils/regress.sh` | `tohost==0`，签名区逐字匹配，`logs/regress/latest/regress.md` 无非 PASS 行 | 1e5–1e6 cycles，1–10 min |
| `L4` 系统 / CoreMark | `verification/tb/harness/tb_openpif_soc.sv`（L2 + 内存模型 + CLINT/PLIC + UART）+ ELF | `bash utils/run_coremark.sh --elf testbenchs/coremark-asm10/coremark-10.elf --iters 10 --no-trace`；`bash utils/run_boot.sh` | **SC-1-17**：asm10 `crc_ok==true`、i10 `cycles≤1,388,889`（`score≥7.2`）、ELF SHA256=`a48a8b01…`；`BOOT_LINUX_OK` | 1e7–1e9 cycles，10 min–小时 |
| `L5` RTL↔模型 | 同一评分 ELF 双跑，按 1000 拍窗口比 cycles 与事件计数 | `python3 utils/rtl_vs_model.py --elf testbenchs/coremark-asm10/coremark-10.elf --window 1000` | 三带连续：偏差 ≤5% 通过；5%<偏差≤15% 校准模型后复跑并逐窗口归因签字；>15% 判模型失效（`SC-1-14` 当前 waived，仅历史参考），证据 `logs/rtl_model/latest/compare.json` 的 `within_band==true`；首个偏离窗口可定位到 block | 1e6 cycles 双边，分钟级 |

仿真器策略：Verilator 为主（唯一可稳定跑全树的路径），VCS 作二次确认（`SC-1-07` 编译门、SVA 与
覆盖率交叉核对）。两套仿真器跑同一 TB 源码，禁止分叉；`run_all.sh` 用 `SIM=verilator|vcs` 选择。

参考模型策略：功能语义以 Go ISS（`L0`）为准；单元级用 Python 逐拍模型（`*_ref.py`），仅在**无法
用 ISS 表达时序**时使用；BPU 额外用 `verification/tb/unit/bpu/bpu_ref_model.py` 对拍 `o_f1_*`/`o_f2_*`。

失败归类：任何 FAIL 先进 `ledger`，判定 ∈ {已修, by-design, waived, FALSE, STALE, SPEC-CONFLICT}；
"重跑一次就好了" 不是结论。

## 2 需求到验证映射

编号规则：`R-<域>-<序号>` 为本文件定义的验证需求号，域取 `ISA/PRIV/MMU/MEM/FE/BE/PERF`。
`spec/design/requirements.md` 落地后以其编号在表尾追加别名，不改本表结论。

### 2.1 架构与微架构承诺

| ID | 承诺 | 来源 | 层 | 测试 / TB（计划路径） | 检查 | 覆盖度量 | owner |
|---|---|---|---|---|---|---|---|
| `R-ISA-01` | RV64I 整数、控制流、load/store 全类语义 | arch §2 | L0/L2 | `models/model_v2/isa`；`verification/tb/unit/exec/` | ISS 差分 0 mismatch；每类 ≥1 参考向量 | 指令类 100% | T-MODEL/T-EX |
| `R-ISA-02` | C 扩展：16 bit 边界、32 bit 跨 0xC/0xE、跨页拼接 | arch §2 | L2/L3 | `verification/tb/unit/frontend/tb_rvc_straddle.sv` | 展开后 `pc/len/uop` 正确；`FE_RVC_STITCH` 计数 | quadrant × opcode 全命中 | T-FE |
| `R-ISA-03` | M：1/拍吞吐、固定 4 拍距离、除零/溢出语义 | arch §2 | L2 | `verification/tb/unit/exec/tb_ex_mul_b2b.sv`、`tb_ex_div_flush.sv` | 结果与 ISS 一致；`MULW` 符号扩展 | expr 100% | T-EX |
| `R-ISA-04` | A：9 类 AMO × W/D、LR/SC 成败、AQ/RL | arch §2 | L2 | `verification/tb/unit/lsu/tb_lsu_amo.sv` | `rd` 值、`amo_lock` 释放、顺序 | 9×2 矩阵全过 | T-MEM |
| `R-ISA-05` | F/D：FMA、转换、5 舍入模式、`fflags` | arch §2 | L2 | `verification/tb/unit/fpu/tb_fp_*.sv`（TB-FP-01..07） | 位精确 + flags 精确（20k 随机） | 5 rm × 5 flag | T-FPV |
| `R-ISA-06` | Zba/Zbb/Zbs；`misa.B` 仅在全集实现后置 1 | arch §2 | L0/L3 | `verification/testcases/directed/isa/zb*.S` | ISS 差分；`misa` 位图快照 | 每指令 ≥1 向量 | T-VER |
| `R-ISA-07` | Zicsr/Zifencei/Zicntr 读写、只读位、非法访问 | arch §2 | L2/L3 | `verification/tb/unit/csr/tb_csr_access.sv` | 读回值 / `cause=2` / 无写副作用 | CSR 地址全扫 | T-SYS |
| `R-ISA-08` | XThead 子集 + `cpx0~10`（M4 门控） | arch §2 | L3 | `verification/testcases/directed/xthead/` | 按 R3S1 手册语义；ISS 差分 | 指令清单 100% | T-VER |
| `R-ISA-09` | RVV 1.0 VLEN=128、ELEN=64、LMUL 1–8（M4 门控） | arch §2 | L2 | `verification/tb/unit/vector/`（TB-V-01..07） | 每元素位精确；`vill` 不执行 | SEW × LMUL 矩阵 | T-FPV |
| `R-ISA-10` | 非对齐 / 访问异常 cause 4/5/6/7 与 `mtval` | arch §2 | L2/L3 | `verification/tb/unit/lsu/tb_misalign.sv` | cause、`mtval`、无副作用 | 宽度 × 跨界矩阵 | T-MEM |
| `R-PRIV-01` | M/S/U 三态与 `mret/sret/ecall` 转换 | system §6 | L2 | `verification/tb/unit/csr/tb_trap_priv.sv`（T1） | `MPP/SPP/MPIE` 链、`mepc` | 5 事件 × 3 特权 | T-SYS |
| `R-PRIV-02` | trap 委托与嵌套（`medeleg/mideleg`） | system §6 | L2 | 同上 T1 | `sepc/scause/stval`、`SPP=1` | 委托矩阵 | T-SYS |
| `R-PRIV-03` | 中断 MTIP/MEIP/STIP/SEIP + CLINT timer，响应 ≤10 拍 | system §5 | L2/L3 | `tb_trap_irq.sv`（T2）；`verification/testcases/directed/irq/` | `Base+4×code`、优先级、重定向 ≤1 拍 | 8 个 `mip` 位独立 + 两两并发 | T-SYS |
| `R-PRIV-04` | WFI 唤醒/屏蔽（屏蔽时不 sleep、不 trap） | system §12 | L2 | 同上 T3 | `sleep_o` ≤2 拍、`mepc` = 下一条 | 2 场景 | T-SYS |
| `R-PRIV-05` | 未实现 CSR → `cause=2` 且无写副作用 | system O-5 | L2/L3 | `tb_csr_illegal.sv` | cause、`rd` 不变、`mcycle` 不跳 | 未实现地址全扫 | T-SYS |
| `R-PRIV-06` | PMU 8 计数器（`mhpmcounter3..10`，`PMU_COUNTERS=8`；11..31 不存在）、37 事件号、溢出与门控 | system §PMU | L2 | `tb_pmu.sv`（T6/T7） | OF/`lcofi`/`scountovf`、`evt_pulse` 单热；读 `mhpmcounter11..31` → illegal | 37 事件号各 ≥1 | T-SYS |
| `R-PRIV-07` | debug halt/resume、单步、4 个触发器 | system §12 | L2 | `tb_debug.sv`（T8/T9） | `dpc`、`cmderr`、`dcsr.cause` | cause 全 5 值 | T-SYS |
| `R-PRIV-08` | PMP 16/64 项、ePMP、L 位、TOR 边界 | system §12 | L2 | `tb_pmp.sv`（T4/T5）；`u_mmu` U-13/14 | `deny_*` 与 cause 1/5/7 一一对应 | 16 项 × 3 端口 × 16 组合 | T-SYS/T-MEM |
| `R-MMU-01` | Sv39 三级 walk + R/W/X/U 权限判定 | arch §2 | L2 | `verification/tb/unit/mmu/tb_ptw_sv39.sv` | `pa`、cause、`mtval` | 页表层级 × 权限 | T-MEM |
| `R-MMU-02` | Sv48 可配、大页、Svnapot、Svpbmt | arch §2 | L2 | `tb_ptw_sv48.sv` | 级数、`attr`、NC/IO 旁路 | 4 级 × 3 特权 | T-MEM |
| `R-MMU-03` | TLB 32/48/1024 + 2 walker 并发（DTLB 优先） | arch §4 | L2 | `U-15` | walk 完成顺序、无重复 fill | 命中集合 | T-MEM |
| `R-MMU-04` | A/D 硬件置位、PTE 无丢位（并发 AMO） | memory §17 | L2 | `U-11` | 回写 PTE 逐位一致 | 两 hart 并发 | T-MEM |
| `R-MMU-05` | `satp`/`sfence.vma`/`sinval` 次序 + ITLB alias | memory §17 | L2 | `U-13/14`；`verification/tb/unit/frontend/tb_alias_bit.sv` | TLB 命中集合、无假命中 | 失效粒度 | T-MEM/T-FE |
| `R-MEM-01` | 双 load 发射 + 1 store/cycle 提交 | arch §4 | L2 | `verification/tb/unit/lsu/tb_lsu_dual.sv`（U-01） | 两路数据独立正确 | 4 尺寸 × 4 对齐 | T-MEM |
| `R-MEM-02` | store-to-load forwarding 4×4 尺寸 × 对齐 | arch §4 | L2 | `U-01/02` + SVA A-04 | 转发值逐字节等于 L1D 值 | 16 组合 | T-MEM |
| `R-MEM-03` | MSHR 16/8 非阻塞、hit-under-miss、背压 | arch §4 | L2 | `U-03/04` | `evt_mshr_full`、无丢/重复 fill | 16 项压满 | T-MEM |
| `R-MEM-04` | L1D 64K 8-way VIPT、SEC-DED、alias 处理 | arch §4 | L2 | `U-15/16`、`U-17/18` | 1/2 bit 注入行为、同 PA 唯一 way | 别名 × 纠正 | T-MEM |
| `R-MEM-05` | 8 流 stride + L2 stream 预取，不越 4 KB | arch §4 | L2 | `U-17/18` | `pf_req` 地址序列与步长 | 正/负 stride × 跨页 | T-MEM |
| `R-MEM-06` | fence / fence.i / fence.tso / SYNC 4 变体次序 | arch §2 | L2/L3 | `U-07/08` | 监视器记录到达顺序、`sync_ack` | 4×4 pred/succ | T-MEM |
| `R-MEM-07` | CMO：Zicbom/Zicboz、4 类 `cbo.*`、`dcache.cva/cpal1` | arch §2 | L2 | `U-09/10` | 行状态、CIU 请求类型 | 4 类 + 2 维护指令 | T-MEM |
| `R-MEM-08` | L2 1 MB 16-way、双 bank、双请求/拍、替换 | arch §4 | L2 | `verification/tb/unit/l2/tb_l2_bank.sv` | ≤8 拍回填、顺序不变、脏写回 | bank/row 冲突 | T-L2 |
| `R-MEM-09` | L2 `SLVERR/DECERR` 与 exclusive 语义 | l2_bus §13 | L2 | `tb_l2_err.sv`、`tb_l2_excl.sv` | `mcause=5`、`SC` 成败、错误行不分配 | 错误注入 × 4 | T-L2 |
| `R-MEM-10` | ACE-lite/AXI 握手、8/8 outstanding、`AxID` | l2_bus §3 | L2 | `verification/tb/unit/bus/tb_axi_handshake.sv` | 无丢/重复；`valid` 不回撤；在飞 ≤8 | 每 ID 深度 | T-L2 |
| `R-MEM-11` | 总线时钟比 1..8 无丢请求 | l2_bus §13 | L2 | `tb_l2_cdc_ratio.sv` | 每配置 1000 笔读写全匹配 | N = 1/2/3/5/8 | T-L2 |
| `R-FE-01` | 14 级 `F1..W1`、每级 `valid/flush`、mispredict 10 拍 | arch §3 | L2/L3 | `tb_redirect_penalty.sv` | 计数 10；无陈旧 uop 进 `R1` | 级数结构检查 | T-FE |
| `R-FE-02` | 64 B/cycle 取指（4×16 B bank）、ibuf 48 条/72 uop、无泄漏 | arch §4 | L2 | `tb_ibuf_full.sv` | 入出水差 = 占用；恢复后 PC 连续 | — | T-FE |
| `R-FE-03` | L1I 64K 8-way、路预测、parity、8 MSHR 非阻塞 | arch §4 | L2 | `tb_way_mispred.sv`、`tb_icache_miss.sv` | 1 拍重放；refill 期间继续供数 | — | T-FE |
| `R-FE-04` | loop buffer 512 B / 128 uop 旁路（读 8 uop/拍），`fence.i`/trap 立即失效 | arch §4 | L2 | `tb_loopbuf_hit.sv` | 命中后无 L1I/BPU 访问；128 uop 容量与 32 B 块边界各 ≥1 例 | — | T-FE |
| `R-FE-05` | uBTB 256 / FTB 4096 / TAGE 4 表（历史 8/16/32/64，`T0`+`T1..T4` 共 122,880 b）/ ITTAGE 256 / RAS 32 | arch §4 | L2 | `verification/tb/unit/bpu/tb_openpif_bpu.sv`（T1–T10） | 与 `bpu_ref_model.py` 逐拍 0 mismatch | T1–T10 全过 | T-BPU |
| `R-FE-06` | 分支恢复顺序：F1 → RAT → ROB → IQ/LSQ → BPU | interface §5 | L2/L3 | BPU T8；`tb_redirect_penalty.sv` | `seq>S` 项作废、GHR 回滚、AL 清对应目标 | — | T-BPU/T-REN |
| `R-FE-07` | `mcor` 5 类无效化；`fence.i` 不清方向预测器 | bpu §8 | L2 | T10 | 对应表 `valid` 全 0；`BTB_INV` 期间 `o_busy` 1024 拍 | 5 张表 | T-BPU |
| `R-FE-08` | `f2id ≤ 1.5`（前端结构指标） | arch §6 | L4 | PMU `FE_F2ID` | 计数落 `coremark.json` | — | T-FE |
| `R-FE-09` | 64 B/拍取指通路：4×16 B bank 选通、跨 bank/跨页拼接、12 条/拍入 ibuf | arch §3/§4 | L2 | `verification/tb/unit/frontend/tb_fetch_64b_bank.sv`（新建） | 每拍 0/16/32/48/64 B 五种边界各 ≥1 例，`pc/len/uop` 与 ISS 一致；单 bank 命中不读其他 3 bank（门控计数） | 银行组合 × 对齐 × 跨页 | T-FE |
| `R-FE-10` | 14 级 `F1..F4` 前端分级：tag（`F2`）与 data（`F3`）分离、TAGE 16 bank 读在 `F2`、比较/选择在 `F3` | arch §3 | L2 | `tb_redirect_penalty.sv` + `verification/tb/unit/frontend/tb_f1f4_pipe.sv`（新建） | `F1..F4` 每级 `valid/flush` 逐拍一致；`F2` 出 tag miss 时 `F3`/`F4` 清零；前端 4 级深度 = 10 拍 penalty 的结构前提 | 4 级 × 5 事件 | T-FE |
| `R-FE-11` | `F1..F4` 各级重定向：任一前端级被 `flush` 后不得向 ibuf 写入陈旧 uop，`F4` 后 ibuf 内容与重定向点一致 | arch §3、interface §5 | L2/L3 | `tb_redirect_penalty.sv`（新建 case R-01..R-05） | 连续 2 拍重定向 0 泄漏；`bpu` 的 `GHR/AL` 回滚到重定向点；重填 10 拍后首条 uop 落在新 PC | 每级 × 前后背靠背 | T-FE |
| `R-BE-01` | 6-wide rename/dispatch/retire | arch §4 | L2 | `verification/tb/unit/rename/tb_rename_dispatch.sv`（U1–U8） | 与参考模型逐拍一致 | lane 0–5 组合 | T-REN |
| `R-BE-02` | RAT checkpoint 4 个，1 拍内恢复 | arch D-03 | L2 | 同上 U3 | RAT/freelist 每拍恢复、4 次后 checkpoint 全释放 | 4 次连续 mispredict | T-REN |
| `R-BE-03` | ROB 256 / PRF 288 / 160（6 读/8 写口），A1–A10 不变量 | arch §4 | L2 | 同上 U1/U2/U6 | SVA 0 fire；`popcount` 守恒；同拍 8 写口地址不冲突 | — | T-REN |
| `R-BE-04` | IQ 128/40/96（264 项；ALU 48 / MUL-DIV 16 / BR 64，mem 2 lane × 48）、8 发射端口单热仲裁 | arch §4 | L2 | `verification/tb/unit/issue/tb_ex_port_arb.sv` | 1 拍 deny；10k 拍窗口内必有进展；8 端口同拍全 grant 不掉项；分区计数和 = 264 | — | T-EX |
| `R-BE-05` | 唤醒/replay 延迟与 `pred_lat` 一致 | backend §6 | L2 | `tb_ex_wakeup_chain.sv`、`tb_ex_replay.sv` | 无多等/少等拍 | 1/3/4 拍链 | T-EX |
| `R-BE-06` | DIV 可变延迟、flush 后 ≤1 拍排空 | backend §12 | L2 | `tb_ex_div_flush.sv` | 无 PRF 写、语义同手册 §17.2 | — | T-EX |
| `R-BE-07` | `W1` 精确异常 + lane 部分提交 | interface §5 | L2 | 同上 U4 | `mepc/mcause/mtval`；异常项 `old_preg` 不释放 | 每 lane | T-REN |
| `R-BE-08` | 串行指令（CSR/fence/mret）独占且不 replay | backend §8 | L2 | `tb_ex_csr_serial.sv` | 前序全部 `completed` 才发 `ser_req` | — | T-EX |
| `R-PERF-01` | CoreMark 功能正确：CRC + `total_errors==0` | model_spec §4 | L0/L1/L4 | `models/model_v2/cmd/iss`；`logs/perf/latest/coremark.json` | `crc_ok==true`，tohost = `iters+1` | — | T-VER |
| `R-PERF-02` | 模型性能跟踪（legacy S-ELF ≥9.0/SC-1-11 已 waived，仅历史参考；模型校准锚点为 F-ELF 7.2±10%） | model_spec §5 | L1 | `models/model_v2/cmd/coremark --cfg openpiflike --elf /tmp/newtest/coremark/coremark.elf` | 校准 `6.48 ≤ score ≤ 7.92`；同参 3 次确定性一致 | — | T-MODEL |
| `R-PERF-03` | openpiflike 校准落 `7.2±10%`（校准锚点，**F-ELF**，不计分、不是产品门） | model_spec §5 | L1 | `models/model_v2/cfg/ 校准配置` + F-ELF | `6.48 ≤ score ≤ 7.92` | 同一 ELF | T-MODEL |
| `R-PERF-04` | RTL **SC-1-17**：asm10 `cm_per_mhz ≥ 7.2`、i10 `cycles ≤ 1,388,889`、CRC ok | SC-1-17 | L4 | `utils/run_coremark.sh --dut rtl --iters 10 --no-trace --elf testbenchs/coremark-asm10/coremark-10.elf` | `jq -e '.cycles<=1388889 and .iters>=10 and .crc_ok==true and .elf_sha256=="a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0"' logs/perf/rtl/asm10-main-20261206/coremark.json` | — | T-VER |
| `R-PERF-05` | RTL 与模型 `cycles/iteration` 偏差三带连续：≤5% 通过 / 5–15% 校准 / >15% 失效 | arch §8、requirements R-11 | L5 | `utils/rtl_vs_model.py`（同一评分 ELF 双边；SC-1-14 waived 历史） | `logs/rtl_model/latest/compare.json` 中 `within_band==true`（band 判定见 §4.2）；5–15% 需逐窗口归因；首个偏离窗口定位到 block | — | T-VER |
| `R-PERF-06` | 6 类 stall 计数可解释性能差 | model_spec §3.3 | L1/L4 | PMU + `coremark.json` | 差值逐项归因，无"其他"残差 >1% | — | T-MODEL/T-VER |

### 2.2 `SC` 判据映射

`check_cmd` 与 `evidence` 以 `plan/goal.tsv` 为准；本表只补验证层与失败回退点。

| SC | 判据 | 层 | 证据路径 | 失败回退到 |
|---|---|---|---|---|
| `SC-1-01` | 最新 `regress.md` case ≥96 且 FAIL 行 = 0 | L3 | `logs/regress/latest/regress.md` | 对应用例的 `L2` block TB |
| `SC-1-02` | unit 套件全 PASS、套件数 ≥51 | L2 | `logs/unit/latest/summary.txt` | 该 block TB 的 SVA/scoreboard |
| `SC-1-03` | 自研等价回归全绿（2026-12-08 用户裁决：原厂 official_tb 仅参考，不作判据）：directed GATE_CASES（当前 22 例）PASS、ACT act-elfs-v3 ≥228、legacy FAIL=0 | L3 | `logs/directed/`（最新 `run-*`）；`bash verification/testcases/directed/run_all.sh --jobs 4` | 对应用例 `L2` block TB；缺口按 `doc_chain_gap` |
| `SC-1-04` | ACT4 `sv39_in_scope ≥41`、`rv64i_m ≥165` | L3 | `logs/act/latest/summary.json` | 缺口（§5 G-3），先修 ref model |
| `SC-1-04A` | ISA 整数核心（riscv-tests fallback）：ISA-BUG=0、fail=0 | `utils/act_run.sh` | `logs/act/latest/summary.json` |
| `SC-1-04B` | Sv39（RTL 侧，决策 16-02）：4 KB/2 MB/1 GB、PTE A/D、权限 fault、`sfence.vma`；ACT-on-RTL 打通后以 `sv39_in_scope>=41` 补充 | `verification/tb/unit/mmu/run.sh` | `logs/mmu/latest/sv39.json` |
| `SC-1-05` | 纯 RTL 启动 Linux 到 init | L4 | `logs/boot/latest/BOOT_LINUX_OK` | 缺口（§5 G-5） |
| `SC-1-06` | `rtl_lint` errors=0 | 静态 | `logs/lint/latest/report.md` | 逐模块 lint + `interface.md` §6 预算 |
| `SC-1-07` | 全树 VCS 编译 rc=0、无 `Error-` | 静态 | `logs/vcs_compile/latest/compile.log` + `rc` | 全树 Verilator `--lint-only` 先挡 |
| `SC-1-08` | 覆盖率报告可生成（无数值门） | 全部 | `reports/coverage/latest/index.html` | — |
| `SC-1-09` | `ledger_*.tsv` 未闭环行 = 0 | 流程 | `plan/ongoing/ledger_*.tsv` | 每个未闭环行挂一条 `R-xx` |
| `SC-1-10` | DC 综合全树无 Error，`valid=true` | PD | `logs/synth/latest/dc_qor.json` + `netlist.v` | 缺口（§5 G-1） |
| `SC-1-11` | **已 waived（2026-12-02，历史 9.0/xpack S-ELF 跟踪口径）**；当前性能硬门为 `SC-1-17` | 历史 | — | 不再作为签核门 |
| `SC-1-16` | legacy 1.5 GHz 墙上时间跟踪口径（现行 check 阈值 1,689,043；非 2.5 GHz 硬门） | L4 | `logs/perf/rtl/rev-*/coremark.json` | 历史跟踪，不作 2.5 GHz 硬门 |
| `SC-1-17` | **性能硬门**：asm10 ELF `CoreMark/MHz ≥7.2` ⇒ i10 `cycles≤1,388,889`、CRC ok、ELF SHA=`a48a8b01…` | L4 | `logs/perf/rtl/asm10-main-20261206/coremark.json` | 归因到 block → §4.4 迭代；不得降门限/换 ELF |
| `SC-1-12` | 第一阶段规格基线评审结论 `verdict=="PASS"`（blob 落盘 `spec_review.md` + `.json`） | 流程 | `logs/design/spec_review.json` | 按 `spec_review` 缺陷表逐条回改 |
| `SC-1-13` | 面积/功耗一阶估算落 hard cap（core excl. L2 ≤4.0 mm²、L2 1 MB ≤3.5 mm²、TDP ≤5 W，目标 **2.5 GHz / 400 ps**（2026-12-03 裁定），面积/功耗预算按 2.5 GHz 重新核算；legacy 1.5 GHz 档数值为 `area_power.md` 历史行）；target 3.55（决策 13-01）由 `requirements.md` §4.1 单独判定，不进本 `check_cmd` | 估算 | `logs/design/area_power.json` | 回改 `params_pkg` 参数并复算 |
| `SC-1-15` | 厂商工具链兼容：V2.8.1 两种 `-march` 下 CoreMark `crc_ok`、`traps=0` | `utils/toolchain_check.sh` | `logs/toolchain/latest/report.json` |
| `SC-1-14` | RTL↔模型性能一致：`compare.json` 的 `within_band==true`（≤5% 通过；5–15% 校准；>15% 失效） | L5 | `logs/rtl_model/latest/compare.json` | 定位首个偏离窗口 → 回 `L2` block TB 或修模型（`model_spec` §3.2） |

## 3 覆盖目标

### 3.1 分 tier 目标

覆盖率是报告质量指标（`SC-1-08` 不设数值门），但**门禁判据**按 tier 执行；未达标项必须写明原因
并进 ledger，不能用"总体覆盖率"掩盖。

| tier | block | line | branch | toggle | FSM state/arc | 说明 |
|---|---|---|---|---|---|---|
| A | `rename`、`rob`、`issue`、`lsu`、`mmu`、`csr`、`trap`、`pmp`、`bpu` | ≥95% | ≥90% | ≥85% | 100% / ≥95% | 控制与提交正确性，任何未覆盖分支都可能是静默错误 |
| B | `frontend`、`l1d`、`l1i`、`l2`、`bus`、`ciu`、`exec`、`prefetch` | ≥90% | ≥85% | ≥80% | 100% / ≥90% | datapath 与协议；toggle 反映位宽路径 |
| C | `fpu`、`vector`、`xthead`、`cpx`、`debug` | ≥85% | ≥80% | ≥75% | 100% / ≥85% | M2/M4 门控，面积小但语义密集 |
| D | `common`（package/类型/宏组合） | ≥98% | — | — | — | 参数组合用 lint 矩阵覆盖 |

### 3.2 采集方式与限制

- 采集：Verilator `--coverage-line --coverage-toggle --coverage-branch --coverage-expr --coverage-fsm
  --coverage-user`，`verilator_coverage --write-info` 汇总，`utils/coverage_report.sh` 生成
  `reports/coverage/latest/index.html`。跨用例合并按 block 粒度，禁止只报单用例数字。
- 分支/表达式覆盖由 Verilator 5.054 原生支持（`--coverage-branch`、`--coverage-expr`），**但**
  `--coverage-expr-max` 会截断大 case 语句；被截断的表达式必须在报告里列出，不得计入分母。
- **没有功能覆盖率数据库**：本机无 `urg` 可用的 covergroup 流程（UCDB 合并、cross 覆盖不可得），
  功能点用 `--coverage-user` 标记 + SVA + PMU 事件计数三者替代。任何"covergroup 已收敛"的说法
  在本项目不成立，签字只认 §3.1 的结构指标与 §2 的检查通过。
- 断言：`--assert` 打开；SVA 与 lint 同源（`interface.md` §1）。断言 fire 一律按 FAIL 处理，不设
  "已知断言"白名单。

### 3.3 by-construction 未覆盖项

| 项 | 原因 | 处置 |
|---|---|---|
| 时序/面积/功耗 | 历史环境缺口已变：DC/PT 与 N6 库在 `<EDA_NODE>` 可用（§5 G-1 更新） | 走 `designs/sdc/openpif_core_signoff_0p4.sdc` 的 block DC + hier/PT 签核门（§6.4）；未出 frozen QoR/PT 前仅标 target，不声称 signoff |
| 电气/IR-drop/DFT scan | 无后端工具与库 | 列为 M4 遗留，不进本计划判据 |
| 多核一致性与 4-hart 目录 | M4 未实现（仅保留 `ciu_*` 接口） | ACE/DVM 只验证单核 master + snoop 响应 |
| RVV / XThead / cpx | M4 门控，`ENABLE_RVV=0` 默认 | tier C 目标只在 M4 配置下生效 |
| Linux 启动路径 | 工具链缺失（§5 G-5） | `SC-1-05` 记 blocked，不用 QEMU 结果替代 RTL 证据 |
| JTAG/OpenOCD 物理链路 | 无硬件与 OpenOCD | debug 只验 TB 内 JTAG BFM 驱动的 DMI 事务 |
| 原厂 `vendor_tb` 19 条 | 2026-12-08 用户裁决：official_tb 仅参考，不作判据 | 用自研等价回归（directed GATE_CASES + ACT + legacy）作为 SC-1-03 证据；official_equiv 仅补充映射 |

## 4 性能验证计划

### 4.1 运行契约

- ELF（两个二进制，优化开关相同、只差 ISA 串；永不混用）：`models/model_v2/cmd/coremark/build_coremark.sh`
  产出，链接 `0x8000_0000`，`tohost` 在 `0x8000_1000`；同一判据内模型与 RTL 用**同一个** ELF
  文件（sha256 记录在 `coremark.json`）。
  - **asm10 = 当前唯一评分/signoff ELF（SC-1-17）**：`testbenchs/coremark-asm10/coremark-10.elf`，
    SHA256 `a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0`，
    `-march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O3 -static -funroll-all-loops -finline-limit=500 -fno-schedule-insns`，
    `N = 211,694`（`logs/perf/rtl/asm10-main-20261206/coremark.json`：retired 2,116,940 / 10，VERIFIED）。
    硬门 `7.2` 对应 `IPC ≥ 7.2 × 211,694 / 1e6 = 1.5242`、`cycles/iteration ≤ 1e6/7.2 = 138,889`、
    i10 `cycles ≤ 1,388,889`；CRC ok、ELF SHA 固定。legacy S-ELF ≥9.0/SC-1-11 已 waived（历史对照，不得混用）。
  - **F-ELF = 功能 + OpenPif 校准，仅此**：默认 `-march=rv64imac_zicsr_zifencei -mabi=lp64`，
    输出 `/tmp/newtest/coremark/coremark.elf`，`N = 337,123`（与 S-ELF 同优化开关
    `-O2 -funroll-all-loops -finline-functions`；只做 `openpiflike` 的 `7.2 ±10%` 校准锚点，
    不设 IPC 门槛、不折算成 S-ELF 门槛）。F-ELF 的 `score` 不得写进任何 signoff 行。
- **S-ELF（历史）**：`-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d`，
  `N = 295,737`，旧决策 10/SC-1-11 评分口径（已 waived），只保留历史对照。
- `ITERS`：SC-1-17 交付口径固定 `--iters 10`；编译期常量与 CLI 不一致直接报错退出。
- 测量点：`start_time()` 写 `0x8000_2000`、`stop_time()` 写 `0x8000_2004`；TB/模型在这两点快照
  `mcycle` 与 PMU。计分窗口 = 两次写入之间，**排除** crt0、`portable_init`、CRC 缓冲初始化与结果打印。
- 预热：计分窗口本身不做预热剔除（这就是交付口径，冷 BPU/TLB 计入）。另跑一次"热"窗口
  （连续第二次 `start/stop`）只用于归因，不参与判据。
- 重复：3 次取中位数；模型必须逐字节确定（同参 3 次 JSON 相同）；RTL 3 次 cycles 极差 ≤1%。

### 4.2 门

| 门 | 判据 | 证据 | 失败动作 |
|---|---|---|---|
| 功能 | CRC 正确、`total_errors==0`、`retired` 与 ISS 差 0 | `coremark.json.crc_ok` | 回 `L0`/`L3` 定位，不调参数 |
| 模型校准（硬） | openpiflike + **F-ELF** 落 `6.48 ≤ score ≤ 7.92`（7.2±10%），不计分、不是产品门 | `cfg/` 校准配置输出 | 先修模型保真度，**禁止**用参数调分 |
| RTL 性能（SC-1-17） | asm10 `score ≥7.2`、i10 `cycles ≤1,388,889`、CRC ok、ELF SHA256=`a48a8b01…`；结果与运行时库一致 | `logs/perf/rtl/asm10-main-20261206/coremark.json` | 归因到 block，回 `L2` 复现；不得换 ELF/降门限 |
| 模型↔RTL（SC-1-14 waived） | 三带连续（同 ELF、同 ITERS、同测量点）：偏差 ≤5% → PASS；`5% < 偏差 ≤ 15%` → 校准模型、逐窗口归因并签字；偏差 >15% → FAIL（模型失效）。`compare.json.within_band` 只在 ≤15% 时为 `true` | `utils/rtl_vs_model.py` → `logs/rtl_model/latest/compare.json` | ≤15% 定位首个偏离窗口；>15% 停签（当前仅历史参考） |
| 结构指标 | `f2id ≤ 1.5`、mispredict 率 ≤3% | PMU 计数 | 进 BPU/前端迭代 |

openpiflike 配置固定为：`CoreWidth=4`、`RetireWidth=3`、`MispredictPenalty=9`、`TageTables=0`、
`BTBEntries=1024`、`RasEntries=12`、`L1IKB=64`、`L1Ways=2`、`L2KB=512`；任何字段改动都要在
`models/model_v2/cfg/ 校准配置` 注释里给出依据并重跑校准。

RTL↔模型对比的**唯一证据文件**是 `logs/rtl_model/latest/compare.json`（`SC-1-14` 的 `check_cmd`
直接判 `.within_band==true`）；本文件所有引用该比较的行（§1 `L5`、§2.1 `R-PERF-05`、§2.2
`SC-1-14`、此处）统一用它。`requirements.md` 的 `R-11` 行若仍指向 `logs/perf/` 下的旧文件，
以本节与 `goal.tsv` 的 `check_cmd` 为准，该旧路径作废。
级数口径（12 级 OpenPif 校准档 vs 14 级 OpenPif，以及模型当前不逐级计费的事实）见
`model_spec.md` §3.4——校准门的读法必须带这条 caveat。OpenPif 的交货参数是
**6-wide / 14 级 / 8 issue 端口 / IQ 128-40-96（LQ 128、SQ 96）/ penalty 10**（决策 8），与之对应的规格检查是
`R-FE-01`（级数与 penalty）与 `R-BE-01`/`R-BE-04`（宽度与端口）；`openpiflike` 的
`CoreWidth=4`/`MispredictPenalty=9` 只是**被校准对象的**属性，不得据此推出 OpenPif 的设计值。

### 4.3 必须记录的计数器

| 计数器 | 用途 |
|---|---|
| `cycles`、`retired`、`ipc` | 主指标与自洽检查（`ipc = retired/cycles`） |
| `mispredicts`、`branches` | MPKI 与方向/目标错误拆分 |
| `fetch_stall_cycles`（icache miss / ibuf full / redirect 三分） | 前端气泡归因 |
| `load_use_stalls` | LSU 暴露 |
| `l1d_miss`、`l2_miss`（含 miss rate） | 存储层次 |
| `iq_empty_cycles`（按 ALU/MUL/BR/FP/MEM 分区） | 后端供给不足 |
| `rob_full_cycles`、`freelist_empty_cycles` | 窗口/端口约束 |
| `f2id`、`squash_uops`（按 `flush_kind`） | 前端结构与恢复代价 |

### 4.4 迭代纪律

RTL 未达 SC-1-17（asm10 `score <7.2` / i10 `cycles >1,388,889`）时按固定顺序改，每轮记录 before/after 计数：BPU（表规模/历史长度，目标误预测 ≤3%）
→ 前端（fetch 带宽、taken 1 拍重定向、loop buffer）→ LSU（双 load、load-to-use 4 拍、STLF）。
宽度由决策 8 定为 **6-wide（14 级、8 端口）**，不再是待决提案：模型未达标时只在上述三项内迭代，
**不得**回退 4-wide、不得降低 `LoadUseLat`、不得改小 `MISPEDICT_PENALTY`（它由 `F1..F4` 深度导出）。
若三项用尽仍 `<7.2`（SC-1-17），报，不默认继续加宽，也不静默降门限/换 ELF。每次改动必须双候选竞速，
报告里给两条曲线，不给单点结论。

## 5 缺口与风险

| ID | 缺口 | 影响 | 缓解 | 归属判据 |
|---|---|---|---|---|
| `G-1` | DC/PT 环境已在 `<EDA_NODE>` 具备（N6 库）；全树 compile/分层签核证据仍待收口（见 `plan/ongoing/compile_inflight.md`） | 未产出 frozen `dc_qor.json`/`netlist.v`/五角 PT `summary.tsv`/`check_timing` 前无法宣称 SC-1-10 或 2.5 GHz signoff | 按 §6.4 执行 block DC → top/glue → PT（ss/ss_lv setup + ff/ff_hv hold，加 `hold_viol=0`/`check_timing`）；pre-layout block 只作定位，不作 final signoff；SRAM 真宏/绝对 PPA 仍 OPEN | `SC-1-10` / §6.4 |
| `G-2` | 原厂 `vendor_tb` 19 条无发包 | 已由 2026-12-08 用户裁决消解：official_tb 仅参考，SC-1-03 改判自研等价回归 | directed GATE_CASES（22 例）+ ACT act-elfs-v3 + legacy 全绿；`official_equiv` 仅补充映射 | `SC-1-03` |
| `G-3` | ACT4 不可用：Spike 1.1.0 跑 bare-metal 抛 `trap_store_access_fault`；`actbin` 的 spike/sail 是 17 字节 `exit 0` 桩；`mise` 缺失 | `SC-1-04` 无 ref model，MATCH 数不可信（桩会假通过） | 用 `refs_tools/tools/repos/riscv-isa-sim@020edce` 重编 spike（5–10 min，无 root）；`mise` 用离线安装；在修复前**禁止**引用任何 ACT 数字 | `SC-1-04` |
| `G-4` | 无功能覆盖率数据库（无 UCDB/covergroup 合并） | 无法声称功能覆盖收敛 | 用 `--coverage-user` 功能点 + SVA + PMU 计数替代；报告显式声明该限制 | `SC-1-08` |
| `G-5` | 无 `riscv64-linux-gnu-gcc`、无 QEMU、无 OpenSBI/Image 构建链 | `SC-1-05` 无法产生 `BOOT_LINUX_OK` | 装 Bootlin 预编工具链 + 构建 qemu-system-riscv64；在此之前 Linux 启动记 blocked，不用仿真器旁路冒充 RTL 证据 | `SC-1-05` |
| `G-6` | 无 OpenOCD/JTAG 硬件 | debug 只能验 DMI 事务，验不了物理链路 | TB 内 JTAG BFM 驱动 `dtm`；物理链路留 M4 | `R-PRIV-07` |
| `G-7` | Verilator 与 VCS 语义差异（X 传播、`--timing`） | 单元 TB 在 Verilator 过、VCS 可能不过 | 关键 tier A block 双跑；X 检查用 `--x-assign unique --x-initial unique`；差异进 ledger 判定 | `SC-1-02`/`SC-1-07` |

## 6 放行条件

### 6.1 RTL 冻结前（功能门）

1. 架构冻结：`openpif_params_pkg.sv` 与 `interface.md` §2 逐项一致，用脚本比对（无手抄）。
2. `L1`：模型 openpiflike + **F-ELF** 校准落 `7.2±10%`（校准锚点，不计分）；性能硬门为 RTL `SC-1-17`（asm10 ≥7.2，见 §6.2）；同参 3 次确定性一致。
3. `SC-1-02`：unit ≥51 套件全 PASS，SVA 0 fire；tier A block 双仿真器通过。
4. `SC-1-01`：定向回归 ≥96 例、FAIL 行 = 0，且每个 `SC`/`R-xx` 至少被一例引用。
5. `SC-1-06`/`SC-1-07`：lint errors=0；VCS 全树编译 rc=0（或记录 waiver 与原因）。
6. `SC-1-04`：`sv39_in_scope ≥41`、`rv64i_m ≥165`（ref model 修好后）。
7. `SC-1-05`：`BOOT_LINUX_OK`（工具链到位后）。
8. `SC-1-08`：覆盖率报告可生成，tier A/B 达标或逐项写明例外。
9. `SC-1-09`：ledger 未闭环行 = 0。
10. `SC-1-10`：DC/PT 在 `<EDA_NODE>` 执行并落 frozen 证据；任何直流估算（`INFERRED`）不得替代签核，未闭环前不得宣称 signoff。

### 6.2 性能签字前

1. 同一 **asm10 评分 ELF**（SHA256 `a48a8b013076317dc5167235032d9f58ebcef24607ee6063162d246c2dafaff0`）、同一 `ITERS=10`、同一测量点（`0x8000_2000`/`0x8000_2004`）；F-ELF 只用于 OpenPif 校准，不参与签字；历史 S-ELF 不再作为门禁。
2. RTL 3 次运行 cycles 极差 ≤1%，取中位数算分；CRC ok、`total_errors==0`。
3. **SC-1-17**：i10 `cycles ≤ 1,388,889`（`score ≥7.2`，asm10 `N = 211,694` ⇒ `IPC ≥1.5242`、`cycles/iteration ≤138,889`）；`f2id ≤ 1.5`；mispredict 率 ≤3%。
4. 模型↔RTL `cycles/iteration` 偏差三带连续：≤5% 通过；`5% < 偏差 ≤ 15%` 校准模型并给出逐窗口归因、在报告签名；**>15% 判定模型失效**（`SC-1-14` 当前已 waived，仅作参考，不得替代 SC-1-17）。
5. §4.3 全部计数器入 `coremark.json`；性能差能用计数器解释，残差 ≤1%。
6. 证据 `evidence_rev` 等于交付 tag；`SC-1-17` 的 `check_cmd` 在冻结 tag 上重跑通过。
7. **2.5 GHz 时序签核门**（requirements §3.3、goal.md）：SDC `designs/sdc/openpif_core_signoff_0p4.sdc`（0.400 ns）；五角 `tt/ss/ss_lv/ff/ff_hv`（setup 主/额外=`ss`/`ss_lv`，hold 主/额外=`ff`/`ff_hv`，uncertainty 见 SDC §4：TT 50/30、ss 55/25、ss_lv 60/20、ff 45/40、ff_hv 40/45 ps）；block DC 四组 WNS≥0/TNS=0/viol=0 + `valid=true`；top/glue/PT 每角 `logs/synth/hier/sta-*/<corner>/summary.tsv` 四组 WNS≥0/TNS=0/viol_endpoints=0 + `PT_EXIT=0` + `PT_SUMMARY hold_viol=0` + `check_timing.rpt` 审查（SRAM 黑盒引脚单列）；pre-layout 无 SPEF 不得作 final signoff；全角 PT/真 N6 SRAM 宏/绝对 PPA 未闭环前不得宣称全 foundry signoff。

### 6.3 可执行性自检（防孤儿映射）

- 本文件每条 `R-xx` 行的"测试/TB"列必须指向存在或已建 issue 的路径；`SC` 行必须有 `check_cmd`。
- 机械检查（计划脚本 `utils/verif_trace.py`，M1 起纳入 CI）：解析本表与 `goal.tsv`，输出
  「无 check 的需求」「无需求引用的 SC」「路径不存在的 TB」三张清单，任一非空则门禁失败。
- 规格变更（`interface.md` 字段/参数）必须在同一 wave 内新增或更新对应定向用例，否则按
  `interface.md` §7 拒绝合并。

### 6.4 时序/综合签核标准（2026-12-19 修订）

- 约束源：`designs/sdc/openpif_core_signoff_0p4.sdc`（0.400 ns / 2.5 GHz）；`sdc_corner ∈ {tt,ss,ss_lv,ff,ff_hv}` 与 `utils/sta/n6_corners.tcl` 库映射一一对应；IO in 30 / out 40 ps、input min 5 ps；`clk<->sys_clk` 同相残余 10 ps。
- Corner/uncertainty：`tt` 0.75 V/25 °C（QoR 对照）setup 50/hold 30 ps；`ss` 0.675 V/-40 °C（setup 主签核）55/25 ps；`ss_lv` 0.585 V/125 °C（setup 额外低压高温档）60/20 ps；`ff` 0.825 V/-40 °C（hold 主签核）45/40 ps；`ff_hv` 0.935 V/0 °C（额外 hold 最紧档）40/45 ps。PDK 无 AOCV/POCV/LVF ⇒ OCV 已折入 uncertainty；`sdc_derate_*` 默认 0，若启用 derate 必须同时 `sdc_unc_ocv=0` 并把开关写入证据。
- block：DC 无 Error、`dc_qor.json valid=true`、适用组 `IN2OUT/IN2REG/REG2OUT/clk` WNS≥0/TNS=0/viol=0；必跑 `check_timing` 无非预期 unconstrained endpoint/loop；1-iter 代理 exact `151534/161327` CRC ok 且绑定同 `rtl_fingerprint`。
- top/glue/PT：`utils/synth/hier_signoff.sh --corners "ss ss_lv ff ff_hv"`（`tt` 可作 QoR 对照）驱动 `synth/hier/pt_hier_sta.tcl`；每角 `summary.tsv` 四组 `in2reg/reg2reg/reg2out/in2out` WNS≥0/TNS=0/viol_endpoints=0、`PT_EXIT=0`、`PT_SUMMARY ... hold_viol=0`；`check_timing.rpt` 无真实逻辑的 unconstrained/no-clock/loop（SRAM 黑盒引脚单列判读，不得静默算通过），`violators.rpt` 无非黑盒违例。
- SRAM/预布局边界：当前 `openpif_sram_*` 为 blackbox/dummy 视图（无真宏 `.db/.lib` 时序弧，`sdc_sram_dont_touch=1`）；黑盒输入脚负 slack 非签核违例，但读侧时序只有接入真实 N6 SRAM 宏库后才成立（写侧由库 setup 检查）；DC pre-layout 与 PT 层级网表均无 SPEF/版图寄生，不作 final signoff，不自动 `false_path`。
- 证据：绑定 commit + `rtl_fingerprint` + frozen netlist + SDC sha256 + PT 库/corner + `summary.tsv`/`pt.log`/`check_timing.rpt`/`violators.rpt`；瞬态 SSH/LLS/LSF/load/collect 失败按 `INFRA_BLOCKED`/`COLLECT_INCOMPLETE` 处理，不作 RTL/QoR 失败；全角 closure、真宏时序与绝对 PPA 闭环前列为 OPEN。
