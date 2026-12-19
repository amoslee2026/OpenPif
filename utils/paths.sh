# utils/paths.sh — 脚本路径配置的唯一出处（source-only，不直接执行；**不是密钥文件**，可入库）。
#
# 规则：
#   - 脚本 MUST `source` 本文件后只读下列变量，MUST NOT 再写死 `/home/...`、`/tmp/...` 之类的绝对路径；
#   - 每项都可用同名环境变量覆盖（CI、其他机器只改环境，不改脚本）；
#   - 本文件不产生目录，也不校验存在性；缺失由各脚本按自己的退出码报错。
#
# 用法（bash）:
#   ROOT=$(cd "$(dirname "$0")/.." && pwd)
#   . "$ROOT/utils/paths.sh"

# `QY_REPO_ROOT`：仓根。本文件被不同 cwd 的脚本 source ⇒ **不依赖调用者的 `$ROOT`**
# （曾因 $ROOT 未定义得到 `/testcases/...` 这种坏路径，2026-12-02 实测）。
: "${QY_REPO_ROOT:=${OPENPIF_HOME:-${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}}}"
: "${QY_TMP:=${TMPDIR:-/tmp}/newtest}"                                            # 临时/构建根（不入库）
# DC 并发闸门槽位根/日志（I-504，席位打满事故）：**所有参与者必须同值**，故固定为字面量，
# 禁止从 TMPDIR/QY_TMP 派生——不同 agent 的 TMPDIR 不同会把闸门劈成两套。临时换根只允许
# 显式 DC_SLOT_ROOT=/DC_SLOT_LOG= 且所有参与者同值。使用者：utils/dc_run.sh、utils/dc_synth.sh。
: "${QY_DC_SLOT_ROOT:=/tmp/openpif_dc_slots}"
: "${QY_DC_SLOT_LOG:=${QY_DC_SLOT_ROOT}.log}"
: "${QY_REFS:=${OPENPIF_REFS:-${HOME}/thead/refs_tools}}"                                          # 外部参考仓与工具链根
: "${QY_TOOLCHAIN:=$QY_REFS/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}"
: "${QY_ACT_REPO:=$QY_REFS/tools/repos/riscv-arch-test}"
: "${QY_RISCV_TESTS:=$QY_REFS/tools/repos/riscv-tests}"
: "${QY_SAIL016:=$QY_TMP/sail-build}"
# 2026-12-02 计分 ELF 必须用**正确编译器**（xpack GCC 15.2）的产物，且不得放在 /tmp
# （重启即失）。固定为仓内路径；旧 `$QY_TMP/coremark-hp10/coremark.elf`（sha 50f3828b，厂商 A 10.4）
# 降为历史对照，不再作计分源。
: "${QY_COREMARK_ELF:=${QY_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/testbenchs/coremark-xpack-i10/coremark.elf}"
: "${QY_XPACK_TOOLCHAIN:=${HOME}/thead/openpif_emulation/tools/bin}"
: "${QY_IPGEN:=${HOME}/wrk/ipgen}"                                                # 基础 IP 生成器仓
: "${QY_SAIL_OPAMROOT:=${HOME}/.opam-sail}"                                       # 用户态 Sail 的 opam root
: "${QY_N6_LIB:=/pdk/vippdk/tsmc/TSMCN6/N6/tcbn06_bwph240l8p57cpd_base_svt_100a}"  # 远端节点侧 N6 库根（远端路径）

export QY_TMP QY_REFS QY_TOOLCHAIN QY_ACT_REPO QY_RISCV_TESTS QY_SAIL016 QY_COREMARK_ELF QY_XPACK_TOOLCHAIN
: "${OPENPIF_HOME:=$QY_REPO_ROOT}"   # 与 OPENPIF_* 互认：脚本里两套名字并存，任一环境变量都可覆盖
: "${OPENPIF_REFS:=$QY_REFS}"
export QY_IPGEN QY_SAIL_OPAMROOT QY_N6_LIB QY_DC_SLOT_ROOT QY_DC_SLOT_LOG
export OPENPIF_HOME OPENPIF_REFS

# ---- 产物路径归一（2026-12-02）-----------------------------------------------
# 规则：调用方给的工具/运行产物目录 MUST 经 `qy_path` 落仓内，禁止按调用方 cwd 展开：
#   - 裸名（`mc_smoke`、`TIMING-c2`）⇒ $QY_ROOT/temp/dc/<name>（`/` 与非法字符都换成 `_`）；
#   - **可写根**只有 temp/ designs/ logs/ reports/ ⇒ 按仓相对路径 $QY_ROOT/<raw>；
#     其余顶层目录（synth/ spec/ docs/ designs/sdc/ inputs_docs/ verification/testcases/ ...）是交付/只读树，
#     一律不接收工具产物，按裸名处理落到 temp/dc/；
#   - 绝对路径必须位于 $QY_ROOT 之内，否则 stderr 报错并 return 2。
# 本段仍只定义变量/函数：不 cd、不 mkdir、不校验存在性。
QY_ROOT=$(realpath -m "$(dirname "${BASH_SOURCE[0]:-$0}")/..")
_QY_PATH_DIRS=" temp designs logs reports "

qy_path() {
  local _raw="${1:-}" _def="${2:-}" _out _comp
  if [ -z "$_raw" ]; then
    if [ -n "$_def" ]; then
      printf '%s\n' "$QY_ROOT/${_def#./}"
    else
      printf '%s\n' "$QY_ROOT/temp/dc/run"
    fi
    return 0
  fi
  case "$_raw" in
    /*)
      _out=$(realpath -m -- "$_raw" 2>/dev/null) || _out=""
      case "$_out" in
        "$QY_ROOT"/*) printf '%s\n' "$_out"; return 0 ;;
      esac
      printf 'qy_path: 绝对路径必须在仓库内：%s（repo=%s）\n' "$_raw" "$QY_ROOT" >&2
      return 2
      ;;
  esac
  while :; do case "$_raw" in ./*) _raw=${_raw#./} ;; *) break ;; esac; done
  _comp=${_raw%%/*}
  case "$_QY_PATH_DIRS" in
    *" $_comp "*) printf '%s\n' "$QY_ROOT/$_raw"; return 0 ;;
  esac
  _out=$(printf '%s' "$_raw" | sed -E 's#[^A-Za-z0-9._-]#_#g')
  case "$_out" in
    ""|.|..)
      printf 'qy_path: 不是合法产物目录：%s（裸名请给具体名字）\n' "$_raw" >&2
      return 2
      ;;
  esac
  printf '%s\n' "$QY_ROOT/temp/dc/$_out"
}
