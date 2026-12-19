---
title: 设计/验证工具链清点（只读探测）
type: list
purpose: checklist
status: draft
version: 1.0.0
updated: 2026-11-18
audience: llm
direction: output
tags: [toolchain, verilator, vcs, xcelium, genus, spike, act4, license, gap]
section_meta: []
---
# 设计/验证工具链清点（2026-11-18，只读探测）

## 快速导航

| 我需要 | 去哪看 |
|---|---|
| 知道哪些仿真器能真跑 | §1、§8 |
| 判断能不能综合/P&R | §2、§9 |
| 找交叉编译器 | §3 |
| 找 ISA 核对模型 / ACT4 / 工具语料 | §4、§6 |
| 管 license、看波形与覆盖率 | §5、§7 |
| 补齐缺口 | §9 |

机况：本地构建机，Xeon 8558P 48C×4（192 threads），1.5 TB RAM，RHEL 8.10 / kernel 4.18.0-553，`/home` 卷 22 TB 余 16 TB。
方法：`command -v` / `--version` / 最小 SV 设计与 bare-metal ELF smoke；**未安装、未改配置**。
标记：**VERIFIED**=本次实测（命令与输出见「证据」）；**UNKNOWN**=存在但未验证或依赖缺失；**MISSING**=本机不存在。license 只记变量名与端口，不记 key/hostid。

## 1 仿真器

| 工具 | 版本 / 位置 | 本次实测证据（VERIFIED 项） | 状态 |
|---|---|---|---|
| Verilator | 5.054 2026-11-01 rev v5.054；`~/.local/bin/verilator` | `--lint-only -Wall` 1 模块 0 error；`--binary --timing` + 时钟 tb 跑到 `$finish`（4 cycle）；同目录有 `verilator_coverage`/`verilator_profcfunc` | VERIFIED |
| VCS | V-2023.12-SP2_Full64（Build 2024-06-02）；`${OPENPIF_EDA_HOME:-/data${OPENPIF_TOOLS_HOME:-$HOME/tools}}/vcs/V-2023.12-SP2` | `vcs -full64 -ID` → `Compiler version = VCS V-2023.12-SP2_Full64`；最小 tb 编译+链接+`simv` 跑通（`$finish at 45000 ps`）；附带 `dve`、`urg` | VERIFIED（需 `VCS_HOME` + license，见 §7） |
| Xcelium | 26.03-a081；wrapper `/usr/local/bin/xrun` → `/data/eda_tools/z_cadence/xcelium/.../26.03.081` | `xrun -sv t.sv -elaborate` 通过（analyze+elaborate+snapshot），**但** `xrun ... -R` 时 `xmsim: *F,NOLICN` 全部 `Xcelium_*` checkout 失败（LMC-01902）；`xrun -hal` 同样 `*F,NOLICF` | 仅 front-end 编译/elaborate 可用；**仿真 UNKNOWN（license 阻断）** |
| iverilog / Questa / Vivado / Riviera | — | `command -v` 全部空 | MISSING |

## 2 综合 / 后端 / 形式 / 等价性

| 工具 | 版本 | 证据 | 状态 |
|---|---|---|---|
| Genus | 25.12-s067_1（`/data/eda_tools/z_cadence/genus/25.12-s067_1`） | 必须设 `CDN_SYNTH_ROOT`，否则 `CDN_SYNTH_ROOT is not set`；设后 `genus -version` → `Genus(TM) Synthesis Solution, Version: 25.12-s067_1`；`read_hdl/elaborate` 前 license checkout 失败（`The license server search path is defined as <none>`，LMC-01902） | 二进制 VERIFIED，**综合 UNKNOWN（license 阻断）** |
| Design Compiler | — | 全机仅 VCS+SCL，无 `dc_shell`/synopsys 安装树 | MISSING |
| Yosys | — | 无二进制、无 rpm（`yum` 未装 verilator/yosys/gtkwave） | MISSING |
| Innovus / Conformal(lec) / JasperGold(jg) / Modus / Joules / Sigrity | v25.12-s079_1 / 25.20-s200 / 2026.03 / 25.10.000 / 26.03-a081 / 25.1.2 | `command -v` 命中（source `env.sh` 后） | 二进制在；license 同 Cadence（UNKNOWN，按 §7 推断不可用 `[INFERENCE]`） |
| 标准单元库 | — | 全机 `.lib` 仅命中无关 sqlite；`.lef`/`.gds` 只有 `fake.gds` | **MISSING（无 PDK，任何综合/P&R 都无法落地）** |

## 3 交叉编译与宿主工具

| 工具 | 版本 | 证据 | 状态 |
|---|---|---|---|
| 厂商 A elf-newlib GCC | V2.8.1 B-20240115（gcc 10.4.0），`refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1/bin/riscv64-unknown-elf-gcc` | `-march=rv64gcv -mabi=lp64d -c` 通过；同目录 `riscv64-unknown-elf-gdb` 10.0.50 | VERIFIED（推荐主用） |
| 厂商 A elf-newlib GCC（旧） | gcc 10.2.0，`.../xuantie-900-gcc-elf-newlib-x86_64-V2.8.1/` | `--version` | VERIFIED（备选） |
| xPack `riscv-none-elf-gcc` | 15.2.0 | `-march=rv64gc -mabi=lp64d -c` 通过；含 `riscv-none-elf-gdb` | VERIFIED |
| riscv64 **Linux** glibc/musl 工具链 | — | 全机无 `riscv64-linux-gnu-gcc` / `-linux-musl-gcc`（`find /` maxdepth 5 无命中） | MISSING（Linux boot 阻断项） |
| 宿主 | gcc/g++ 8.5.0（C++17 编译通过）、clang 12.0.1、make 4.2.1、cmake 3.20.2、git 2.55.0、flex/bison/autoconf、perl、jq、`dtc` 1.8.1(`~/.local`) | 逐项 `--version` | VERIFIED |
| Python | 系统 `python3` 3.6.8；`uv` 0.12.7（可离线用 cpython 3.13.15 / 3.15.0rc1） | `--version`、`uv python list` | VERIFIED（3.6 太旧，需 uv venv） |
| ninja / meson / mise / fusesoc / edalize | — | `command -v` 空 | MISSING |

## 4 ISA 参考模型与验证框架

| 项目 | 版本/rev | 证据 | 状态 |
|---|---|---|---|
| Spike | 1.1.0，`~/.local/spike/bin/spike`（208 MB） | `spike --help` 正常；但运行最小 bare-metal ELF（`_start: j .`，链接 0x80000000）→ `terminate called after throwing an instance of 'trap_store_access_fault'`，`-m128/-m0x80000000:0x10000000/--priv=m/--pc=` 均同 | **BROKEN（不可用作 ref model，需重编）** |
| `actbin` 里的 ref 二进制 | `/data/tmp/actbin/{spike,sail_riscv_sim}` | 两者均为 17 字节 `#!/bin/sh` + `exit 0` 桩 | **STUB（假通过，禁止依赖）** |
| Sail RISC-V model | — | 无 `sail`/`sail_riscv_sim` 真二进制，`refs_tools/tools/repos/` 无 `sail-riscv`，无 opam/ocaml | MISSING |
| QEMU | — | 无 `qemu-system-riscv64`/`qemu-riscv64`，仅有历史 `qemu.log`；无 ninja/meson 构建前置 | MISSING |
| OpenOCD | — | `command -v` 空 | MISSING（debug spec 源码与 `riscv64-unknown-elf-gdb` 已有） |
| ACT4 (`riscv-arch-test`) | rev 862421d（2026-11-12） | `.venv/bin/act --help` 正常（无 `--version` 选项）；`config/cores/<公开核>/test_config.yaml` 提供 `compiler_exe/ref_model_exe: sail_riscv_sim/link.ld` 模板 | CLI VERIFIED；端到端 **UNKNOWN**（ref model 坏 + `mise` MISSING） |
| RISCOF / riscv_isac / riscv_ctg | — | 系统 python3.6 `import` → `ModuleNotFoundError` | MISSING |
| riscv-dv | rev f557b89（2026-10-28） | 仓内有 `vcs.compile.option.f`、`target/rv64gc`；python `vsc` 未装 | 骨架 VERIFIED，运行 **UNKNOWN** |
| riscv-formal | rev c992aa6 | 目录齐全；无 yosys/z3/boolector | **UNKNOWN（依赖缺失）** |
| riscv-tests | rev 3df703c（2026-10-19） | `isa/` 下 0 个已编译 `rv64*-p-*` | 源码 VERIFIED、未构建 |
| cocotb | rev b6c6a32（2026-11-10） | 系统 python 无 `cocotb` | 源码 VERIFIED、未安装 |
| CoreMark | EEMBC 官方源（`coremark.h` 含 EEMBC 许可证声明；版本串未在头文件出现→版本 UNKNOWN） | `/data/tmp/trackB_iso/vendor_tb/tests/cases/coremark/`，9 个文件（`core_main.c`/`core_portme.*`/`core_list_join.c` 等） | 源在但**出处是历史工作区**，建议从 GitHub 重新取 |

## 5 波形 / 调试

| 工具 | 版本 | 状态 |
|---|---|---|
| Verdi | — | MISSING（VCS 内仅 `etc/verdi` 配置目录，无二进制；`VERDI_HOME`/`NOVAS_HOME` 未设） |
| DVE（VCS 自带） | V-2023.12-SP2 | VERIFIED（`.../vcs/V-2023.12-SP2/bin/dve`）；只能看 VPD |
| Verisium Debug `indago` | 26.03.081-a | 二进制 VERIFIED；license UNKNOWN（与 Cadence 同一套） |
| gtkwave | — | MISSING，且无 GTK 开发头（`gtk-3.0` 缺失）→ 自建受限 `[INFERENCE]` |
| Verilator VCD/FST + `verilator_coverage` | 5.054 | VERIFIED（可产出波形/覆盖率数据），需上述 viewer 打开 |

## 6 ISA 核对模型与工具语料（`${OPENPIF_ROOT:-$HOME/thead}/refs*`）

> 本表只登记**工具、规范与 ISA 核对模型**；按输入边界（D-02/D-05）它们既不作设计输入，也不作 spec 溯源依据。任何实现类语料不在此登记，也不作参考。

| 条目 | rev / 版本 | 内容 | 用途 |
|---|---|---|---|
| `refs_tools/tools/repos/riscv-isa-sim` | 020edce（2026-11-10） | spike 源码（未构建，仅 `arch_test_target/spike`） | 重编 ref model 的源 |
| `.../riscv-arch-test` | 862421d（2026-11-12） | ACT4 框架 + `.venv`(3.15) + `config/cores/*` | ACT4 主框架 |
| `.../riscv-dv` | f557b89（2026-10-28） | 随机指令生成器（VCS/Xcelium/Questa 后端） | 随机回归 |
| `.../riscv-formal` | c992aa6（2026-07-16） | 形式检查器（需 yosys） | 形式验证 |
| `.../riscv-tests` | 3df703c（2026-10-19） | `isa/`、`benchmarks/`、`env/`（未编译） | ISA 冒烟 |
| `.../cocotb` | b6c6a32（2026-11-10） | Python TB 框架 | 可选 |
| `.../riscv-opcodes` | f24ac23（2026-10-14） | `encoding.h` 生成器（带 `.venv`） | 译码表生成 |
| `.../riscv-isa-manual` / `riscv-profiles` | 2713ba1 / e030b70 | 规范源 | 语义核对 |
| `refs_tools/isa/*` | `riscv-spec.pdf` 8.5 MB、`norm-rules.json` 1.1 MB、debug/plic/aclint 源码 | 规范与机器可读规则 | 一致性检查 |
| `refs_tools/tools/toolchain/*` | xpack 15.2.0（含 `.tar.gz`+官方 `.sha`）、厂商 A 10.4.0 / 10.2.0、`compat/mpfr-4.2.1` | 交叉工具链实体 | 见 §3 |
| `refs_tools/supplemental/*` | OpenPif R3S1 手册 PDF、C 系列对比 PDF | 版本对照（不作为设计依据） | 背景 |

## 7 license / 环境变量（只记名与端口）

| 变量/文件 | 何时必需 | 当前状态 | 证据 |
|---|---|---|---|
| `VCS_HOME` | `vcs` 启动 | 未设在默认 shell；需 `export VCS_HOME=${OPENPIF_EDA_HOME:-/data${OPENPIF_TOOLS_HOME:-$HOME/tools}}/vcs/V-2023.12-SP2` + 加 `$VCS_HOME/bin` 到 PATH | 不设时报 `Cannot find 'vcsMsgReport' script in /bin`；设后 VERIFIED |
| `SNPSLMD_LICENSE_FILE` | VCS 编译/仿真 checkout | 未设；可用值 `27010@localhost` | `lmgrd`(pid 1061) 以本地 license 数据文件起 `snpslmd`，日志 `lmgrd tcp-port 27010`；带该值编译+仿真 VERIFIED |
| `CDS_LIC_FILE` | Genus / `xmsim` / HAL / 其余 Cadence | 未设（`env` 无该变量，无 5280 监听） | Genus：`license server search path is defined as <none>`；xmsim：6 个 `Xcelium_*` feature 全 -902 |
| `CDN_SYNTH_ROOT` | `genus` 启动 | 未设；需指向 `.../genus/25.12-s067_1` | 不设即 `CDN_SYNTH_ROOT is not set`（`-version` 无输出） |
| `/data/eda_tools/License_27288_*.txt` | Cadence 授权文件（`SERVER ... 5280` / `USE_SERVER`，hostid 已脱敏） | 文件在，但无进程按 5280 提供服务 | 文件头 3 行（值已遮蔽）；无 `cdslmd` 进程 |
| `/data/eda_tools/z_cadence/env.sh` | 一次性配好 `GENUS_HOME/XCELIUM_HOME/JG_HOME/...` + PATH | 可用；**副作用**：会 `unset`/重设 `ANTHROPIC_*` 等 LLM 变量 | 源码阅读 VERIFIED |
| `HTTPS_PROXY` | 外网取源 | 需求：`<EDA_PROXY_ALT>:7898`（备 `<EDA_PROXY>:7898`）；当前 shell 未设 | 本文件不依赖外网 |

## 8 可用能力矩阵

| 验证活动 | 工具 + 版本 | 一键入口（指针） | 状态 |
|---|---|---|---|
| 单元仿真 | Verilator 5.054 | `verilator --binary --timing -j N -Mdir <dir> --top <m> <files>` 后跑 `<dir>/V<m>` | VERIFIED |
| 单元/整核仿真（双仿真） | VCS V-2023.12-SP2（license 通） | `export VCS_HOME=...; export SNPSLMD_LICENSE_FILE=27010@localhost; vcs -full64 -sverilog -f filelist.f -top tb -o simv; ./simv -no_save`（ASLR 需 `-no_save`） | VERIFIED（最小 tb）；整核 UNKNOWN（尚无 RTL） |
| 第三仿真交叉检查 | Xcelium 26.03-a081 | `xrun -64bit -sv -f filelist.f -elaborate`（仅编译检查）；`-R` 需 license | **UNKNOWN（license 阻断仿真）** |
| Linux boot | 无 | 需 `qemu-system-riscv64` + `riscv64-linux-gnu-gcc` + OpenSBI/Image 构建链 | **MISSING** |
| ACT4 | ACT4 `act`（riscv-arch-test 862421d）+ spike（坏）/sail（无） | `CONFIG_FILES=config/cores/<dut>/test_config.yaml make`（需 `mise`+ref model） | **UNKNOWN**（框架在，ref model 与 mise 缺） |
| Lint | Verilator 5.054 | `verilator --lint-only -Wall -Wno-fatal --top <m> -f filelist.f` | VERIFIED；Cadence HAL/VC SpyGlass 不可用（license/未装） |
| 综合 | Genus 25.12（license 缺）/ Yosys（未装）/ DC（未装） | `genus -no_gui -files syn.tcl`（需 `CDN_SYNTH_ROOT`+`CDS_LIC_FILE`+PDK） | **UNKNOWN（license+PDK 双缺）** |
| 性能测量（CoreMark/MHz） | Verilator 5.054 或 VCS + CoreMark 源 + `mcycle` CSR 读 | 编译 `core_*.c` 到 rv64 ELF（厂商 A gcc），TB 读 `mcycle` 前后差值 | 工具链 VERIFIED，**端到端 UNKNOWN（无核、无 harness、CoreMark 出处待换）** |
| ISA 参考模型（lockstep/对拍） | Spike 1.1.0（坏）；Sail（无） | `spike --isa=rv64gc <elf>` | **UNKNOWN（spike 抛 `trap_store_access_fault`；需用 `refs_tools/.../riscv-isa-sim@020edce` 重编）** |
| 覆盖率 | `verilator_coverage` 5.054 / VCS `urg` | `verilator_coverage --write-info`；`urg -dir simv.vdb` | VERIFIED（工具在）；流程未跑 |

## 9 缺口与获取建议

| 缺口 | 阻塞的验收项 | 获取方式（按优先级） | 用户态可行？ |
|---|---|---|---|
| Spike 重编 | ISA 对拍、ACT4 ref model | `riscv-isa-sim@020edce` 源码 + 厂商 A gcc；`./configure --prefix=$HOME/.local/newspike && make -j` | 是（无需 root，约 5–10 min） |
| Cadence license（`CDS_LIC_FILE`） | Xcelium 仿真、Genus 综合、HAL lint、indago | 向管理员索取 `port@server`；本机 license 文件存在但无服务进程 | 是（只需环境变量，不需 root） |
| PDK / 标准单元 `.lib`+`.lef` | 综合、P&R、时序/面积/功耗报告 | sky130（SkyWater，Apache/PDK 许可，GitHub `google/skywater-pdk-libs-sky130_fd_sc_hd`）或管理员提供的商用库；经代理下载 | 是（纯文件，无 root） |
| Yosys（开源综合兜底） | 综合、riscv-formal | 源码 `YosysHQ/yosys`（需 bison/flex/readline，本机齐备）或 `oss-cad-suite` 预编包 解压到 `~` | 是 |
| `qemu-system-riscv64` | Linux boot 冒烟（sim-only 侧） | 源码构建（glib/pixman 头齐备；需 `uv pip install meson ninja`）或预编 tarball；`--target-list=riscv64-softmmu --disable-gtk --disable-sdl` | 是（无 root，需 ninja/meson 用户态） |
| `riscv64-linux-gnu-gcc` | Linux kernel/OpenSBI/rootfs 构建 | Bootlin 预编 tarball（`toolchains.bootlin.com`，riscv64--glibc--stable）解压到 `~` | 是 |
| `mise` | ACT4 的 `make tests` 生成阶段 | `curl https://mise.run | sh` 装到 `~/.local/bin`（需代理） | 是 |
| python 验证包：`vsc`/`cocotb` 等 | riscv-dv、cocotb | `uv venv --python 3.13 && uv pip install -r riscv-dv/requirements.txt`（系统 python3.6 不可用） | 是 |
| OpenOCD + JTAG 桥 | 调试（Linux boot 的 debug gate） | 源码 `openocd-org/openocd --enable-ftdi --enable-remote-bitbang`；或先用 spike 的 `--rbb-port` 远程 bitbang 代替 | 是（自建，需 libftdi/usb 头 `[INFERENCE]`） |
| gtkwave / Verdi | 波形可视化 | 波形用 VCS `dve`（VPD）或 Verisium `indago`；gtkwave 需 GTK 头（缺）→ 建议放弃自建 | 部分（Verdi 需商用 license） |
| CoreMark 官方源 | CoreMark/MHz 报数可复现性 | 从 `eembc/coremark` 取 v1.01 到 `third_party/`，不要复用 `/data/tmp/trackB_iso` 的历史副本 | 是 |
