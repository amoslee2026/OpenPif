# =============================================================================
# config/project.sh — 项目模型（flow 与项目解耦的唯一接口）
#
#   换项目 = 改本文件的四个名字（或用环境变量覆盖），不改任何脚本：
#     PD_PROJECT          设计/项目名（同时也用于 JOB 名、netlist 文件名）
#     PD_PROJECT_ROOT     仓内项目根目录名（RTL / hardip / third_ip / flow 都在它下面）
#     PD_FLOW_SUBDIR      项目根下放 flow 的子目录名
#     PD_RTL_SUBDIR       项目根下放 RTL 的子目录名（filelist 里 $HIPINEXT_HOME 指向它）
#
#   例：把 flow 用于另一个设计时
#     PD_PROJECT=my_chip PD_PROJECT_ROOT=myproj bash scripts/pd/pdflow run pr --stages init
#
#   路径派生（本地侧，绝对）：scripts/pd/pdflow 与各 submit_* 计算
#     PD_FLOW_LOCAL = $REPO_ROOT/$PD_PROJECT_ROOT/$PD_FLOW_SUBDIR/$PD_PROJECT
#   远端 workdir（波浪号由执行节点展开）：
#     $REMOTE_ROOT/$PD_PROJECT_ROOT/<wave>/<track>
#
#   本仓取值：openpif / designs/openpif / flow / code —— 即
#     本地 flow = designs/openpif/flow/openpif/，RTL 根 = designs/openpif/code/，
#     远端     = ~/Thead/designs/openpif/<wave>/<track>/designs/openpif/flow/openpif/<stage>/
#   PD_PROJECT_ROOT 允许带一级目录（designs/openpif）：所有消费点都按字符串拼，
#   不假设它是单段名字；filelist 里的 $HIPINEXT_HOME 恒等于 $PD_RTL_REL。
#
#   @spec-why 项目名/目录名集中在此，是为了让 .omp/skills 下的 flow 代码成为"通用程序"：
#     以前 submit_dc/submit_pr/check_inputs 各自硬编码 hipinext/flow/d2d_hipi_top，
#     换项目要改 20+ 处（2026-11-10 盘点：5 个脚本、11 处 derive、12 处 rsync exclude）。
# =============================================================================

# 本仓取值（2026-11-12）；环境变量仍可覆盖以上四项。
PD_PROJECT=${PD_PROJECT:-openpif}
PD_PROJECT_ROOT=${PD_PROJECT_ROOT:-designs/openpif}
# 顶层模块名（elaborate/current_design/fm set_top 的对象）与产物前缀 PD_PROJECT 解耦：
# 本仓产物叫 openpif.*（filelist openpif.f / 网表 openpif.v），RTL 顶层模块是 openpif_core。
# ⚠️ `openpif_core` 在 rtl/ 里**没有对应模块**（现行顶层是 rtl/core/openpif_core_top.sv 的
# `openpif_core_top`；另有 openpif_cluster）。designs/openpif 是历史 pdflow/SMIC 工作区副本
# （1 GHz 旧端口约束、187 条 filelist），**不是交付链路**。scripts/pd/pdflow 会把
# PD_SANDBOX=1 的项目在 `run synth|pr|…` 处拒绝，除非显式 PD_SANDBOX_OK=1。
PD_SANDBOX=${PD_SANDBOX:-1}
PD_TOP=${PD_TOP:-openpif_core}
PD_FLOW_SUBDIR=${PD_FLOW_SUBDIR:-flow}
PD_RTL_SUBDIR=${PD_RTL_SUBDIR:-code}
PD_HARDIP_SUBDIR=${PD_HARDIP_SUBDIR:-hardip}
PD_THIRDPARTY_SUBDIR=${PD_THIRDPARTY_SUBDIR:-third_ip}
PD_NETLIST_SUBDIR=${PD_NETLIST_SUBDIR:-netlist}
# 模拟侧（可选）：无模拟 IP 的设计留空 → check_inputs 跳过 ANA 分支与模拟黑盒 stub 两项。
#   PD_ANA_STUB       相对 $PD_RTL_SUBDIR 的 stub 路径（如 design/rtl_v/top/d2d_ana_top_stub.sv）
#   PD_ANA_TOP_MODULE stub 必须定义的模块名（缺省 HIPI_2D_D2D_PHY_TOP）
# @spec-why 这两项是"设计长什么样"而非"要判成什么样"：openpif 是纯数字 CPU IP，无模拟 PHY，
#   若沿用上游的硬判据，`pdflow check inputs` 会永久 FAIL，把真正的缺件（SDC/库）淹掉。
PD_ANA_STUB=${PD_ANA_STUB-}
PD_ANA_TOP_MODULE=${PD_ANA_TOP_MODULE:-HIPI_2D_D2D_PHY_TOP}

# 相对仓根的项目 flow 路径（rsync exclude/同步都按它拼，避免绝对路径漂移）
PD_FLOW_REL="$PD_PROJECT_ROOT/$PD_FLOW_SUBDIR/$PD_PROJECT"
PD_RTL_REL="$PD_PROJECT_ROOT/$PD_RTL_SUBDIR"

export PD_PROJECT PD_PROJECT_ROOT PD_FLOW_SUBDIR PD_RTL_SUBDIR \
       PD_HARDIP_SUBDIR PD_THIRDPARTY_SUBDIR PD_NETLIST_SUBDIR PD_FLOW_REL PD_RTL_REL \
       PD_ANA_STUB PD_ANA_TOP_MODULE PD_TOP PD_SANDBOX
