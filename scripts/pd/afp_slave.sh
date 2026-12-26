#!/bin/bash
# afp_slave.sh — AmazeME-FP 的 LSF slave 包装
#   作用：以 eda_flowtest 组身份运行 amazefp（/eda_flow_fortest 仅组可读；
#   本账号的 supplementary group 被截断到 8 个，登录 shell 里没有 eda_flowtest，
#   必须经 setuid 的 sg 切组）。
#   由 me.tcl 的 submit_command 调用：bsub ... -- $HOME/pd/scripts/pd/afp_slave.sh <tool cmd...>
set -euo pipefail
exec sg eda_flowtest -c "$(printf '%q ' "$@")"
