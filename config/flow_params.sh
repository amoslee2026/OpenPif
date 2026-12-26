# =============================================================================
# config/flow_params.sh — 项目级**流程参数与 signoff 目标**的唯一赋值点
#
#   用法（bash）:  source "$REPO_ROOT/config/flow_params.sh"
#   用法（Tcl）:   不 source 本文件；run_stage.sh 在启动 innovus 前把 PR_* 导出，
#                  Tcl 侧读 $::env(PR_*)（映射见第 4 节）
#
#   覆盖优先级：命令行/环境给定值 > 本文件缺省（文件内一律 ${VAR:-default}，
#               因此 `PR_ROUTE_DRC_MAX=5 bash submit_pr.sh ...` 依然生效）
#
#   边界（避免与配置打架）：
#     - **工具路径 / module 名**：`config/eda_tools.sh`（本文件不重复）
#     - **设计事实**（库文件、LEF、QRC、电源网、单元名、MMMC 视图）：`syn2pr-invs/config/design_setup.tcl`
#       与 `rtl2syn-dc/config/lib_list.tcl`。它们是"设计长什么样"，不是"要判成什么样"
#     - **调度参数**（QUEUE/CORES/MEM/PR_CPUS）：各 skill 的 `*.env`（`submit_*` 已透传）
#
#   本文件只回答两件事：**目标是多少**（第 1 节）、**门闩怎么判**（第 2–3 节）。
#   signoff 判定入口：`.omp/skills/syn2pr-invs/scripts/check_signoff.sh`
# =============================================================================

# ---- 1. signoff 目标（判定口径，单位已标注）-----------------------------------
# @spec-why 目标值集中在此：SKILL.md 的 Gate 判据只描述"判什么"，不重复具体数字，
#   否则改目标要同时改文档、脚本、体检表三处（2026-11-10 收敛，见 AGENTS.md §7 第 10 条）。
FLOW_SIGNOFF_SETUP_WNS_MIN=${FLOW_SIGNOFF_SETUP_WNS_MIN:-0.0}     # ns；postroute setup WNS 需 ≥ 此值（负值=允许的裕量赤字）
FLOW_SIGNOFF_SETUP_TNS_MIN=${FLOW_SIGNOFF_SETUP_TNS_MIN:-0.0}     # ns；postroute setup TNS 需 ≥ 此值
FLOW_SIGNOFF_HOLD_WNS_MIN=${FLOW_SIGNOFF_HOLD_WNS_MIN:-0.0}       # ns；postroute hold WNS 需 ≥ 此值
FLOW_SIGNOFF_DRC_MAX=${FLOW_SIGNOFF_DRC_MAX:-0}                   # 条；Innovus verify_drc 与 Calibre DRC 共用
FLOW_SIGNOFF_MAX_TRANS_VIOL=${FLOW_SIGNOFF_MAX_TRANS_VIOL:-0}     # 条；postroute max_transition 违例
FLOW_SIGNOFF_DENSITY_MAX=${FLOW_SIGNOFF_DENSITY_MAX:-85}          # %；postroute 单元密度上限
FLOW_SIGNOFF_UTIL_MAX=${FLOW_SIGNOFF_UTIL_MAX:-80}                # %；floorplan 标准单元利用率上限
FLOW_SIGNOFF_UNROUTED_MAX=${FLOW_SIGNOFF_UNROUTED_MAX:-0}         # 条；route open/unrouted net
FLOW_SIGNOFF_ANTENNA_MAX=${FLOW_SIGNOFF_ANTENNA_MAX:-0}           # 条；route 天线违例 net
FLOW_SIGNOFF_ENFORCE=${FLOW_SIGNOFF_ENFORCE:-0}               # 1 = dataout 后 signoff 未达标即判阶段失败
                                                                  # 0 = 只写 rpt/signoff.txt（bring-up 期缺省）

# ---- 2. 阶段门闩（PR）--------------------------------------------------------
# 阶段门闩：缺省**空值 = 只记录不阻断**（bring-up 期 DRC/antenna 仍远高于 0，收紧会直接卡死流程）；
# 终判口径用第 1 节的 FLOW_SIGNOFF_*（由 check_signoff.sh 在 postroute/dataout 之后判）。
# 需要中途收紧时显式给值：PR_ROUTE_DRC_MAX=100 bash submit_pr.sh ...
FLOW_PR_ROUTE_DRC_MAX=${FLOW_PR_ROUTE_DRC_MAX-}                  # 条；route verify_drc 上限（空=记录）
FLOW_PR_ROUTE_ANTENNA_MAX=${FLOW_PR_ROUTE_ANTENNA_MAX-}          # 条；route 天线违例上限（空=记录）
FLOW_PR_POSTROUTE_DRC_MAX=${FLOW_PR_POSTROUTE_DRC_MAX-}          # 条；postroute verify_drc 上限（空=记录）
FLOW_PR_UNROUTED_MAX=${FLOW_PR_UNROUTED_MAX:-$FLOW_SIGNOFF_UNROUTED_MAX}       # 条；route open_connects 上限
FLOW_PR_WNS_DROP_MAX=${FLOW_PR_WNS_DROP_MAX:-10}                  # ns；相邻阶段 setup WNS 恶化上限
FLOW_PR_DRC_LIMIT=${FLOW_PR_DRC_LIMIT:-20000}                     # 条；verify_drc 报告行数上限（工具侧）
FLOW_PR_ROUTE_MAX_ITER=${FLOW_PR_ROUTE_MAX_ITER:-20}              # 次；NanoRoute detail iteration 上限

# 判定开关：1 = 放行并在 report 里标 WAIVED，0 = 严格判死（缺省严格）
FLOW_PR_ALLOW_UNPLACED_PINS=${FLOW_PR_ALLOW_UNPLACED_PINS:-0}
FLOW_PR_ROUTE_ALLOW_UNROUTED=${FLOW_PR_ROUTE_ALLOW_UNROUTED:-0}
FLOW_PR_QOR_ALLOW_REGRESS=${FLOW_PR_QOR_ALLOW_REGRESS:-0}
FLOW_PR_GDS_STRICT=${FLOW_PR_GDS_STRICT:-0}

# ---- 3. 物理/实现参数（PR）----------------------------------------------------
FLOW_PR_PLACE_PINS=${FLOW_PR_PLACE_PINS:-1}                       # 1 = fp 摆顶层 port（0.2.10 定版：9998 legal；0 = 不摆，fp 门闩必 fail；legacy = 旧均分版）
FLOW_PR_PIN_LAYER=${FLOW_PR_PIN_LAYER:-M5}                        # 信号口所在层
FLOW_PR_PIN_CLK_LAYER=${FLOW_PR_PIN_CLK_LAYER:-M6}                # 时钟/复位口所在层
FLOW_PR_PIN_SPACING=${FLOW_PR_PIN_SPACING:-0.20}                  # µm；相邻口最小间距
FLOW_PR_MAX_ROUTING_LAYER=${FLOW_PR_MAX_ROUTING_LAYER:-M7}        # 信号布线顶层，对齐设计缺省与决策 2-09-01（2-10 A/B 实验显式传 M6）
FLOW_PR_RIGHT_BAND=${FLOW_PR_RIGHT_BAND:-900.0}                   # µm；die 右侧走线/通道预留宽度
FLOW_PR_ROUTE_PIN_ACCESS=${FLOW_PR_ROUTE_PIN_ACCESS:-1}           # 1 = routeWithViaInPin/drouteOnGridOnly
FLOW_PR_POSTROUTE_DRV=${FLOW_PR_POSTROUTE_DRV:-0}                 # 1 = optDesign -postRoute -drv
FLOW_PR_ML_PLACE=${FLOW_PR_ML_PLACE:-0}                           # 1 = place 阶段 init_ml
FLOW_PR_METAL_FILL=${FLOW_PR_METAL_FILL:-0}                       # 1 = dataout 前 addMetalFill/addViaFill
FLOW_PR_CALIBRE_DRC=${FLOW_PR_CALIBRE_DRC:-0}                     # 1 = dataout 后自动跑 Calibre DRC
FLOW_PR_CALIBRE_TURBO=${FLOW_PR_CALIBRE_TURBO:-4}                 # Calibre -turbo 并行度

# ---- 4. 映射到工具侧读取的名字并导出 ------------------------------------------
# @spec-why 保留 PR_* 作为对外名：Tcl 脚本（05_route/06_postroute/07_dataout/design_setup）
#   已按 $::env(PR_*) 读取，改名要同步改十几个消费点且易漏；用一层映射即可单一来源。
PR_ROUTE_DRC_MAX=${PR_ROUTE_DRC_MAX:-$FLOW_PR_ROUTE_DRC_MAX}
PR_ROUTE_ANTENNA_MAX=${PR_ROUTE_ANTENNA_MAX:-$FLOW_PR_ROUTE_ANTENNA_MAX}
PR_DRC_MAX_VIOL=${PR_DRC_MAX_VIOL:-$FLOW_PR_POSTROUTE_DRC_MAX}
PR_DRC_LIMIT=${PR_DRC_LIMIT:-$FLOW_PR_DRC_LIMIT}
PR_ROUTE_MAX_ITER=${PR_ROUTE_MAX_ITER:-$FLOW_PR_ROUTE_MAX_ITER}
PR_WNS_DROP_MAX=${PR_WNS_DROP_MAX:-$FLOW_PR_WNS_DROP_MAX}
PR_ALLOW_UNPLACED_PINS=${PR_ALLOW_UNPLACED_PINS:-$FLOW_PR_ALLOW_UNPLACED_PINS}
PR_ROUTE_ALLOW_UNROUTED=${PR_ROUTE_ALLOW_UNROUTED:-$FLOW_PR_ROUTE_ALLOW_UNROUTED}
PR_QOR_ALLOW_REGRESS=${PR_QOR_ALLOW_REGRESS:-$FLOW_PR_QOR_ALLOW_REGRESS}
PR_GDS_STRICT=${PR_GDS_STRICT:-$FLOW_PR_GDS_STRICT}
PR_PLACE_PINS=${PR_PLACE_PINS:-$FLOW_PR_PLACE_PINS}
PR_PIN_LAYER=${PR_PIN_LAYER:-$FLOW_PR_PIN_LAYER}
PR_PIN_CLK_LAYER=${PR_PIN_CLK_LAYER:-$FLOW_PR_PIN_CLK_LAYER}
PR_PIN_SPACING=${PR_PIN_SPACING:-$FLOW_PR_PIN_SPACING}
PR_MAX_ROUTING_LAYER=${PR_MAX_ROUTING_LAYER:-$FLOW_PR_MAX_ROUTING_LAYER}
PR_RIGHT_BAND=${PR_RIGHT_BAND:-$FLOW_PR_RIGHT_BAND}
PR_ROUTE_PIN_ACCESS=${PR_ROUTE_PIN_ACCESS:-$FLOW_PR_ROUTE_PIN_ACCESS}
PR_POSTROUTE_DRV=${PR_POSTROUTE_DRV:-$FLOW_PR_POSTROUTE_DRV}
PR_ML_PLACE=${PR_ML_PLACE:-$FLOW_PR_ML_PLACE}
PR_METAL_FILL=${PR_METAL_FILL:-$FLOW_PR_METAL_FILL}
PR_CALIBRE_DRC=${PR_CALIBRE_DRC:-$FLOW_PR_CALIBRE_DRC}
PR_CALIBRE_TURBO=${PR_CALIBRE_TURBO:-$FLOW_PR_CALIBRE_TURBO}

export FLOW_SIGNOFF_SETUP_WNS_MIN FLOW_SIGNOFF_SETUP_TNS_MIN FLOW_SIGNOFF_HOLD_WNS_MIN \
       FLOW_SIGNOFF_ENFORCE \
       FLOW_SIGNOFF_DRC_MAX FLOW_SIGNOFF_MAX_TRANS_VIOL FLOW_SIGNOFF_DENSITY_MAX \
       FLOW_SIGNOFF_UTIL_MAX FLOW_SIGNOFF_UNROUTED_MAX FLOW_SIGNOFF_ANTENNA_MAX \
       FLOW_PR_ROUTE_DRC_MAX FLOW_PR_ROUTE_ANTENNA_MAX FLOW_PR_POSTROUTE_DRC_MAX \
       FLOW_PR_UNROUTED_MAX FLOW_PR_WNS_DROP_MAX FLOW_PR_DRC_LIMIT FLOW_PR_ROUTE_MAX_ITER \
       FLOW_PR_ALLOW_UNPLACED_PINS FLOW_PR_ROUTE_ALLOW_UNROUTED FLOW_PR_QOR_ALLOW_REGRESS \
       FLOW_PR_GDS_STRICT FLOW_PR_PLACE_PINS FLOW_PR_PIN_LAYER FLOW_PR_PIN_CLK_LAYER \
       FLOW_PR_PIN_SPACING FLOW_PR_MAX_ROUTING_LAYER FLOW_PR_RIGHT_BAND \
       FLOW_PR_ROUTE_PIN_ACCESS FLOW_PR_POSTROUTE_DRV FLOW_PR_ML_PLACE FLOW_PR_METAL_FILL \
       FLOW_PR_CALIBRE_DRC FLOW_PR_CALIBRE_TURBO \
       PR_ROUTE_DRC_MAX PR_ROUTE_ANTENNA_MAX PR_DRC_MAX_VIOL PR_DRC_LIMIT PR_ROUTE_MAX_ITER \
       PR_WNS_DROP_MAX PR_ALLOW_UNPLACED_PINS PR_ROUTE_ALLOW_UNROUTED PR_QOR_ALLOW_REGRESS \
       PR_GDS_STRICT PR_PLACE_PINS PR_PIN_LAYER PR_PIN_CLK_LAYER PR_PIN_SPACING \
       PR_MAX_ROUTING_LAYER PR_RIGHT_BAND PR_ROUTE_PIN_ACCESS PR_POSTROUTE_DRV \
       PR_ML_PLACE PR_METAL_FILL PR_CALIBRE_DRC PR_CALIBRE_TURBO
