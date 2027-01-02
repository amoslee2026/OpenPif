#!/usr/bin/env bash
# report.sh —— 从现有日志生成 `reports/verification/report-<YYYYMMDD>.md`
#
# DoD #4 的交付物入口：报告里的每个数字都由 utils/report.py 从日志/产物读出，
# 不写人工结论；缺日志时显式标「缺失（原因）」。
#
# 用法：
#   bash utils/report.sh                       # 生成/覆盖当天的报告
#   bash utils/report.sh --out-dir reports/verification
#   bash utils/report.sh --logs logs           # 换日志根（如归档目录）
#
# 读取的日志（全部可选，缺则标缺失）：
#   logs/lint/rtl_lint_*.log                    Verilator 快检
#   logs/commercial_lint/**                     VC Static / SpyGlass（远端节点）
#   logs/regress/regress_*/regress.md           directed 回归（Verilator / VCS 各取最新）
#   logs/vendor_tb/summary.tsv|summary_D_on.txt|summary_xuantie.txt   official 三口径
#   logs/cov/vcs/{urgReport/dashboard.txt,summary.env,uncovered.tsv}   覆盖率
#   plan/ongoing/coverage_waivers.tsv、spec/ip/scope.md、spec/design/assumptions.md  偏差
#
# 幂等：同输入同输出（仅末尾生成时间不同）。
# 退出码：0 = 已生成（允许部分日志缺失）；2 = 环境/参数错误。
#
# @spec-ref: AGENTS.md「P4 集成验证 / P5 报告」「里程碑阶梯」
# @spec-ref: plan/ongoing/coverage_waivers.md（D-24 的 line ≥ 99% 口径）
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v uv >/dev/null 2>&1; then
    echo "[report] error: 需要 uv（本机 uv 在 ~/.local/bin）；或直接跑 python3 utils/report.py" >&2
    exit 2
fi

exec uv run --no-project python "$root/utils/report.py" --root "$root" "$@"
