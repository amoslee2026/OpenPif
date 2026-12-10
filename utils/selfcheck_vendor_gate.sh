#!/usr/bin/env bash
# 官方判据自检夹具（改 vendor_err_scan.py / run_vendor_tb.sh 的 err 扫描或 summary 判据
# **之前**必须跑这个）。两天内该判据自带过两次 bug（note 被覆盖、err_rc 跨用例泄漏），
# 两次都产出了错误的 PASS/FAIL 集合；门本身必须有回归。
#
# 期望：clean → rc=0；allowlisted(t=0 伪影) → rc=0；unregistered(真实命中) → rc=1
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd)
D="$ROOT/utils/tests/err_scan"
fail=0
check() { # name expected_rc
  python3 "$ROOT/utils/vendor_err_scan.py" "$D/$1.simlog" >/tmp/errscan_$1.out 2>&1
  rc=$?
  if [ "$rc" = "$2" ]; then
    printf 'ok   %-14s rc=%s\n' "$1" "$rc"
  else
    printf 'FAIL %-14s rc=%s (want %s)\n' "$1" "$rc" "$2"
    sed 's/^/     /' /tmp/errscan_$1.out | head -4
    fail=1
  fi
}
check clean 0
check allowlisted_t0 0
check unregistered 1
if [ "$fail" = 0 ]; then echo "selfcheck_vendor_gate: PASS"; else echo "selfcheck_vendor_gate: FAIL"; exit 1; fi
