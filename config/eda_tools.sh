# =============================================================================
# config/eda_tools.sh — 本仓 EDA 工具路径 / module 名 / 可执行名的**唯一来源**
#
#   用法（bash）:  source "$REPO_ROOT/config/eda_tools.sh"
#   用法（Tcl）:   $::env(EDA_*)（由外层 sh source 后导出；Tcl 不直接 source 本文件）
#
#   路径键分三类，别混用：
#     HOME        本机（agent 侧）home；本文件不改写，只保证非空
#     REMOTE_HOME 远端（远端节点）home，值为未展开的 `~`，由执行节点 shell 展开
#     REMOTE_ROOT 远端工作区根（缺省 `$REMOTE_HOME/Thead`）；submit_* 用它派生 workdir
#     EDA_REMOTE_ENV_SH 远端 PD 环境包装脚本（module + LSF + 许可），与工作区根解耦
#     EDA_*       工具自身的绝对路径 / module 名 / 可执行名（站点安装位置，与 home 无关）
#
#   规则：
#   1) 脚本、skill、flow 目录里**不得**再出现 EDA 工具的绝对路径或 module 名，
#      一律引用本文件的变量（见 AGENTS.md §7 第 11 条）。
#   2) 路径按**执行节点**解析：`$HOME` 由 远端节点 展开，不要在本地渲染时展开成本机 home。
#   3) 站点升级版本只改这里；改完跑 `bash .omp/skills/check_eda_tools.sh` 校验。
#   4) 文件名用 .sh 而非 *.env：本文件不含任何凭据（*.env 被 write-guard 拦作密钥文件）。
# =============================================================================

# ---- 本机 / 远端路径基准 ------------------------------------------------------
# HOME       本机（agent 侧）home：取当前进程的 $HOME，缺失时才用 passwd 兜底。
#            本文件**不 export 改写 HOME**（改写会破坏运行环境），只保证它有值。
# REMOTE_HOME 远端（远端节点）home：存 `~` 字面量，由执行节点的 shell 展开。
# REMOTE_ROOT 远端工作区根：$REMOTE_HOME/Thead（设计工程、PR workdir 都在其下）。
#   @spec-why 2026-11-12 远端节点 上**所有 EDA 运行**必须落在这个专用目录，
#     不得用 `~/pd` 或 `~/wrk/...`（`~/pd` 只保留站点环境脚本 `bin/pd-env.sh`，见下一键）。
# @spec-why 远端三个键必须保留 `~` 未展开：本地编排进程若展开成 $HOME，渲染出的远端
#   脚本会指向不存在的路径（pr.env.example 早已警告过同一坑）。
HOME="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
EDA_REMOTE_HOST=${EDA_REMOTE_HOST:-远端节点}
# @spec-why `~` 必须转义：bash 在赋值语境会做波浪线展开，`REMOTE_HOME=${REMOTE_HOME:-~}`
#   会变成本机 $HOME（实测），远端路径随即错位。
REMOTE_HOME=${REMOTE_HOME:-\~}
REMOTE_ROOT=${REMOTE_ROOT:-$REMOTE_HOME/Thead}
# 远端 PD 环境包装脚本（module load + LSF profile + 许可）：站点既有安装位置，**不是运行目录**。
# @spec-why 与 REMOTE_ROOT 解耦：工作区根迁到 ~/Thead 不该迫使环境脚本跟着搬；
#   站点升级/换位置时只改这一键。
EDA_REMOTE_ENV_SH=${EDA_REMOTE_ENV_SH:-\~/pd/bin/pd-env.sh}

# ---- 站点基础环境（module 命令、license 变量）--------------------------------
EDA_SITE_ENV=${EDA_SITE_ENV:-/eda_tools/bashrc_sample}

# ---- LSF --------------------------------------------------------------------
EDA_LSF_ENVDIR=${EDA_LSF_ENVDIR:-/eda_tools/lsf/conf}
EDA_LSF_PROFILE=${EDA_LSF_PROFILE:-/eda_tools/lsf/conf/profile.lsf}

# ---- 运行期兼容库（计算节点缺 libssl.so.10 等）--------------------------------
EDA_COMPAT_LIBS=${EDA_COMPAT_LIBS:-/eda_tools/common/flexnoc56_te_compat}

# ---- 综合（Design Compiler）--------------------------------------------------
EDA_CORE_MODULE=${EDA_CORE_MODULE:-coreConsultant/U-2023.06}   # 前置模块，导出 SNPSLMD_LICENSE_FILE
EDA_DC_MODULE=${EDA_DC_MODULE:-dc/V-2023.12-SP5}
EDA_DC_BIN=${EDA_DC_BIN:-dc_shell-xg-t}

# ---- 综合后端选择：offline offline（缺省） vs 站点 module ----------------------
# offline 树 = $EDA_TOOLS/dc（568M，site toolchain = 40 B / 9 站点），入口
# `linux64/syn/bin/common_shell_exec -64bit -shell dc_shell -r <root>`，由 run_dc_local.sh 包装。
# VERIFIED 2026-11-11：launcher -f 脚本 → DC_OFFLINE_OK + "Version V-2023.12 for linux64"；
# launcher 会**覆盖**外层 SNPSLMD_LICENSE_FILE（缺省 127.0.0.1 proxy，无人监听也照起）。
# 回退站点 module：EDA_DC_BACKEND=module（此时才加载 coreConsultant + dc/V-*）。
EDA_DC_BACKEND=${EDA_DC_BACKEND:-offline}                            # offline | module
EDA_DC_LOCAL_ROOT_REL=${EDA_DC_LOCAL_ROOT_REL:-edatools/dc}      # 相对 $REMOTE_HOME
EDA_DC_LOCAL_LAUNCHER_REL=${EDA_DC_LOCAL_LAUNCHER_REL:-$EDA_DC_LOCAL_ROOT_REL/run_dc_local.sh}
EDA_DC_LOCAL_LICENSE=${EDA_DC_LOCAL_LICENSE:-27000@127.0.0.1:2700@127.0.0.1}

# 站点 FlexLM：高级特性（-gate_clock / -retime / -scan / set_host_options -max_cores /
# report_power / compile_ultra -incremental）**必须** checkout 它才能跑。
# @spec-why site toolchain 只覆盖本体（Design Compiler + any_technology + DC Ultra）。实测
#   （tool notes (not published) §2/§3）：离线（无 license server）本体 compile_ultra 真 N6
#   映射 659 cells / area 85.240082 与 stock dc/V-2023.12-SP5 逐位一致；同一分支加
#   `-gate_clock` 等立刻 SEC-12 并把网表落成未映射 GTECH（area 0、QoR 全假）。改指站点
#   FlexLM 后上述特性全部 PASS 且与 stock 逐位相同 ⇒ 卡点是 license 通路，不是补丁能力。
# @spec-why 不能用 `SNPSLMD_LICENSE_FILE=` 传：launcher 写死
#   `SNPSLMD_LICENSE_FILE="${DC_LICENSE:-...}"`，只有 DC_LICENSE 能穿透。
EDA_DC_SITE_LICENSE=${EDA_DC_SITE_LICENSE:-27000@${EDA_LIC_SERVER:-lic-a}:2700@${EDA_LIC_SERVER2:-lic-b}:2700@${EDA_LIC_SERVER3:-lic-c}}

# 远端 offline DC 启动器绝对路径（~ 由执行节点展开，调用方用双引号包住即可）
eda_dc_launcher() { printf '%s/%s\n' "$REMOTE_HOME" "$EDA_DC_LOCAL_LAUNCHER_REL"; }

# ---- 仿真（VCS）-------------------------------------------------------------
# 后端：site = 远端节点 module 版（站点 FlexLM，缺省）；local = 本机迁置树（本机 SCL）。
# @spec-why 本机树是 **stock 迁置副本，不是 offline**：linux64/bin/vcs1、libucapi.so、urg1
#   与 远端节点 站点 md5 相同（tool notes (not published) §1）；`bin/vcs` 只强制 `-full64`
#   （缺省会按 VCS_ARCH=linux 找不存在的 linux/bin/vcs1）。本机可用性来自本地 snpslmd
#   （27010），不是二进制补丁。
# @spec-why 本机 `urg` 崩在 `covdb_get_license`（rc=1，拿到 license 之后才崩；同一 vdb 在
#   远端节点 出报告，vcs-test §4）⇒ 覆盖率采集可留本机，**报告必须借 远端节点**。
# @spec-why FSDB 需 Verdi PLI：本机两棵 VCS 树都缺 share/PLI，已从 远端节点 Verdi 取到
#   `$HOME/$EDA_VERDI_PLI_ROOT_REL`（vcs-test §10）；用时 VERDI_HOME 指该根 + 编译加
#   `-P $VERDI_HOME/share/PLI/VCS/linux64/novas.tab .../pli.a`。本机仍无 Verdi GUI。
EDA_VCS_BACKEND=${EDA_VCS_BACKEND:-site}                                    # site | local
EDA_VCS_MODULE=${EDA_VCS_MODULE:-vcs/V-2023.12-SP2}
EDA_VCS_LOCAL_HOME_REL=${EDA_VCS_LOCAL_HOME_REL:-edaTools/vcs/V-2023.12-SP2}
EDA_VCS_LOCAL_LAUNCHER_REL=${EDA_VCS_LOCAL_LAUNCHER_REL:-edaTools/bin/vcs}
EDA_VCS_LOCAL_LICENSE=${EDA_VCS_LOCAL_LICENSE:-27010@127.0.0.1}
EDA_VERDI_PLI_ROOT_REL=${EDA_VERDI_PLI_ROOT_REL:-edaTools/verdi-pli}

# 本机 VCS 入口绝对路径：与 eda_invs_launcher 同规矩——source 时**不展开**，
# 因为本地编排进程与真正执行节点的 $HOME 可能不同。需要绝对路径时调用本函数。
eda_vcs_launcher() {
    printf '%s\n' "${EDA_VCS_LOCAL_LAUNCHER:-$HOME/$EDA_VCS_LOCAL_LAUNCHER_REL}"
}

# DC 附属库根（dw_foundation.sldb、hdlin_dwroot）；安装目录版本号与 module 版本号不必相同
EDA_SYN_LIB_ROOT=${EDA_SYN_LIB_ROOT:-/eda_tools/synopsys/syn/V-2023.12}

# ---- 形式验证（Formality）----------------------------------------------------
EDA_FM_MODULE=${EDA_FM_MODULE:-fm/V-2023.12-SP5}
EDA_FM_BIN=${EDA_FM_BIN:-fm_shell}

# ---- 布局布线（Innovus）------------------------------------------------------
# 后端：offline = 远端节点 $HOME 下 site launcher；module = 站点 module 版
EDA_INVS_BACKEND=${EDA_INVS_BACKEND:-offline}
# $HOME 下的相对路径（不要在本地展开）：需要绝对路径时用 `eda_invs_launcher`
EDA_INVS_LAUNCHER_REL=${EDA_INVS_LAUNCHER_REL:-edatools/innovas/run_innovus_offline.sh}
EDA_INVS_MODULE=${EDA_INVS_MODULE:-innovus/25.12}
EDA_INVS_BIN=${EDA_INVS_BIN:-innovus}
EDA_INVS_EXPECT_VER=${EDA_INVS_EXPECT_VER:-25.12}

# site launcher 用 `exec env -i` + 前缀白名单重建 Innovus 的环境（见 launcher 头注释）。
# @spec-why launcher 缺省白名单只有 `PR_ DQC_ PG_ GDS_`；design_setup.tcl 现在按
#   $::env(PD_PROJECT)/PD_FLOW_SUBDIR 取设计名（换项目只改 project.sh），若 PD_* 被 env -i
#   清掉，Tcl 侧回落到 d2d_hipi_top，随后去读 netlist/synth/d2d_hipi_top.vg。
#   2026-11-12 实测（job 446357）：init 报 `网表 不存在: .../netlist/synth/d2d_hipi_top.vg`；
#   探针 tcl 在同一 bsub 作业里 `info exists ::env(PD_PROJECT)` 为 0，即 env -i 丢的。
#   这里把 PD_ 并入白名单（只影响 site launcher，不改工具行为）。
INNOVUS_PASS_ENV=${INNOVUS_PASS_ENV:-PD_ PR_ DQC_ PG_ GDS_}
export INNOVUS_PASS_ENV

# launcher 的绝对路径：显式 EDA_INVS_LAUNCHER 优先，否则按**执行节点**的 $HOME 解析。
# @spec-why 值不能在 source 时展开：本地编排进程与计算节点的 $HOME 不同，提前展开会把本机路径
#   渲染进远端脚本（远端节点 上不存在）。因此保存相对形式，使用点调用本函数。
eda_invs_launcher() {
    printf '%s\n' "${EDA_INVS_LAUNCHER:-$HOME/$EDA_INVS_LAUNCHER_REL}"
}

# ---- DRC/LVS（Calibre）-------------------------------------------------------
# 缺省 2019.3 = 站点基线版本（历史注记：旧 SRD 12SFe 1P13M deck 只认 2019.3；2026-11-12 复测
#   2024.x 启动即 VCO 拒跑、export VCO=aoj 无效）。本项目工艺为 TSMC N6，N6 签核用哪个版本未验证
#   → 按需显式传 EDA_CALIBRE_MODULE，不在此写死工艺相关默认。
EDA_CALIBRE_MODULE=${EDA_CALIBRE_MODULE:-calibre/2019.3_25.15}
EDA_CALIBRE_BIN=${EDA_CALIBRE_BIN:-calibre}

# ---- 综合替代（Genus，仅对照实验）---------------------------------------------
EDA_GENUS_MODULE=${EDA_GENUS_MODULE:-genus/211_ISR5}
EDA_GENUS_BIN=${EDA_GENUS_BIN:-genus}
# 站点另有 DDI251S 安装（不在 module 体系内），走绝对路径时的可执行文件
EDA_GENUS_EXE=${EDA_GENUS_EXE:-/eda_tools/cadence/DDI251S/GENUS251/bin/genus}

# ---- 签核（SSV：Tempus / Voltus）----------------------------------------------
EDA_SSV_ROOT=${EDA_SSV_ROOT:-/eda_tools/cadence/SSV22.24-s063}
EDA_TEMPUS_BIN=${EDA_TEMPUS_BIN:-$EDA_SSV_ROOT/bin/tempus}
EDA_VOLTUS_BIN=${EDA_VOLTUS_BIN:-$EDA_SSV_ROOT/bin/voltus}

# ---- 时序签核（Synopsys PrimeTime）--------------------------------------------
# VERIFIED 2026-11-10：module prime/V-2023.12-SP5 → /eda_tools/synopsys/prime/V-2023.12-SP5/bin/pt_shell
EDA_PT_MODULE=${EDA_PT_MODULE:-prime/V-2023.12-SP5}
EDA_PT_BIN=${EDA_PT_BIN:-pt_shell}

# ---- 寄生提取（Synopsys StarRC）------------------------------------------------
# VERIFIED 2026-11-10：module starrc/V-2023.12-SP5 → .../linux64_starrc/bin/StarXtract
EDA_STARRC_MODULE=${EDA_STARRC_MODULE:-starrc/V-2023.12-SP5}
EDA_STARRC_BIN=${EDA_STARRC_BIN:-StarXtract}
EDA_STARRC_ROOT=${EDA_STARRC_ROOT:-/eda_tools/synopsys/starrc/V-2023.12-SP5}

# ---- IR/EM（Ansys RedHawk）----------------------------------------------------
# 实况（VERIFIED 2026-11-10）：redhawk_sc -version → exit 0，banner "Version: 2024_R1.2"（RHEL7 构建）。
# 缺的是**流程脚本**不是安装：仓内暂无 IR/EM stage 脚本 → `pdtool_status ir` = tool-only。
# 首次真跑前先确认许可能 checkout（AGENTS §10 记 lic-a:27500 端口不通；-version 不 check out feature）。
EDA_REDHAWK_ROOT=${EDA_REDHAWK_ROOT:-/eda_tools/ansys/redhawk_2024_R1.2/2024_R1.2/linux_x86_64_rhel7_ece}
EDA_REDHAWK_BIN=${EDA_REDHAWK_BIN:-$EDA_REDHAWK_ROOT/bin/redhawk_sc}
EDA_REDHAWK_LICENSE=${EDA_REDHAWK_LICENSE:-}          # 空 = 用站点既有 LM_LICENSE_FILE

# ---- DFT（Tessent / Modus）-----------------------------------------------------
EDA_TESSENT_MODULE=${EDA_TESSENT_MODULE:-tessent/2024.2}
EDA_TESSENT_BIN=${EDA_TESSENT_BIN:-tessent}
EDA_MODUS_MODULE=${EDA_MODUS_MODULE:-modus/21.11}
EDA_MODUS_BIN=${EDA_MODUS_BIN:-modus}

# ---- Lint/CDC（SpyGlass）------------------------------------------------------
EDA_SPYGLASS_MODULE=${EDA_SPYGLASS_MODULE:-spyglass/V-2023.12-SP2}
EDA_SPYGLASS_BIN=${EDA_SPYGLASS_BIN:-spyglass}

export EDA_REMOTE_HOST REMOTE_HOME REMOTE_ROOT EDA_REMOTE_ENV_SH \
       EDA_SITE_ENV EDA_LSF_ENVDIR EDA_LSF_PROFILE EDA_COMPAT_LIBS \
       EDA_CORE_MODULE EDA_DC_MODULE EDA_DC_BIN EDA_SYN_LIB_ROOT \
       EDA_DC_BACKEND EDA_DC_LOCAL_ROOT_REL EDA_DC_LOCAL_LAUNCHER_REL EDA_DC_LOCAL_LICENSE \
       EDA_DC_SITE_LICENSE \
       EDA_VCS_BACKEND EDA_VCS_MODULE EDA_VCS_LOCAL_HOME_REL EDA_VCS_LOCAL_LAUNCHER_REL \
       EDA_VCS_LOCAL_LICENSE EDA_VERDI_PLI_ROOT_REL \
       EDA_FM_MODULE EDA_FM_BIN \
       EDA_INVS_BACKEND EDA_INVS_LAUNCHER_REL EDA_INVS_MODULE EDA_INVS_BIN EDA_INVS_EXPECT_VER \
       EDA_CALIBRE_MODULE EDA_CALIBRE_BIN \
       EDA_GENUS_MODULE EDA_GENUS_BIN EDA_GENUS_EXE \
       EDA_SSV_ROOT EDA_TEMPUS_BIN EDA_VOLTUS_BIN \
       EDA_PT_MODULE EDA_PT_BIN EDA_STARRC_MODULE EDA_STARRC_BIN EDA_STARRC_ROOT \
       EDA_REDHAWK_ROOT EDA_REDHAWK_BIN EDA_REDHAWK_LICENSE \
       EDA_TESSENT_MODULE EDA_TESSENT_BIN EDA_MODUS_MODULE EDA_MODUS_BIN \
       EDA_SPYGLASS_MODULE EDA_SPYGLASS_BIN
