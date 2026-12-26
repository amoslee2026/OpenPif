#!/usr/bin/env bash
# RTL 指纹（唯一口径）：与 utils/run_coremark.sh 的 `rtl_fingerprint` 完全同算法——
# 对 rtl/ 下全部 *.sv，按路径排序后逐文件 update(path, NUL, sha256(content))，取整体 sha256。
#
# 用途：把「性能/验证证据」与「冻结快照」挂到同一版本上（报告脚注、goal.tsv evidence）。
# 注意：另一种 `sha256sum ... | sha256sum` 聚合得到的是**不同**的值，不要混用。
#
# 用法：
#   bash utils/rtl_fingerprint.sh            # 打印指纹
#   bash utils/rtl_fingerprint.sh --files    # 附加文件数与 calc 代码位置
#   RTL_DIR=/path/to/rtl bash utils/rtl_fingerprint.sh   # 对别的 RTL 树计
#   bash utils/rtl_fingerprint.sh --rev <commit>         # 对历史提交树计（证据长期可复算）
set -euo pipefail

# ROOT 的选取：**以调用者所在工作树为准**（`git rev-parse --show-toplevel`），
# 否则从别的 worktree 里执行 `<main>/utils/rtl_fingerprint.sh` 会去哈希 main 的树，
# 得到与当前 worktree 无关的指纹（2026-11-27 实测：integ 树被报成 main 的 `2c3aa9f6`）。
# 非 git 目录（如 `--rev` 导出临时树）回退到脚本自身位置。
SRC=${BASH_SOURCE[0]:-$0}
if ROOT=$(git rev-parse --show-toplevel 2>/dev/null) && [ -d "$ROOT/rtl" ]; then
  :
else
  ROOT=$(cd "$(dirname "$SRC")/.." && pwd)
fi
cd "$ROOT"
# @spec-why 把"实际哈希的是哪棵树"打到 stderr：口径是**调用者所在工作树**；从别处用绝对路径调用本脚本
# 会静默哈希当前工作目录的树（2026-11-28 实测两次：以为在算 main-doc，实际算的是根 checkout 的
# `61c7f208`，真值 `afe18bf2`）。有 stderr 时一眼可见，`| tail -1` 取指纹不受影响。
echo "[rtl_fingerprint] root=$ROOT rtl=$ROOT/${RTL_DIR:-rtl}" >&2

RTL_DIR=${RTL_DIR:-rtl}
if [[ "${1:-}" == "--rev" ]]; then
  rev=${2:?用法: rtl_fingerprint.sh --rev <commit>}
  tmp=$(mktemp -d)                      # /tmp 临时导出（退出时由 trap 清理）
  trap 'mv "$tmp" "${TMPDIR:-/tmp}/deleted-$$" 2>/dev/null || true' EXIT
  git archive "$rev" rtl | tar -x -C "$tmp"
  # 哈希含路径 => 必须在导出根下用相对路径 "rtl"，与工作树口径一致
  cd "$tmp"
  RTL_DIR=rtl
fi
[[ -d "$RTL_DIR" ]] || { echo "ERR: 缺 $RTL_DIR" >&2; exit 2; }

exec python3 - "$RTL_DIR" "${1:-}" <<'PY'
import hashlib, os, sys

rtldir, mode = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "")
files = []
_BASE = os.path.dirname(os.path.abspath(rtldir))
# @spec-why 键归一化成 "rtl/<relpath>"：早期直接把 rtldir 前缀原样入键，用 --rtl-dir / RTL_DIR 传绝对路径
# 时同一棵树得到不同 fp（2026-11-28 实测同内容 b565523a vs 6fb0fa3f）。默认 rtldir=rtl 时值不变。
# 清单用 os.walk（含未跟踪的新 .sv）：漏掉新增模块会让 A/B 假 bit-exact；宁可让生成物扰动 fp。
for root, _dirs, names in os.walk(rtldir):
    for n in names:
        if n.endswith((".sv", ".svh", ".vh")):
            files.append(os.path.join(root, n))
h = hashlib.sha256()
# @spec-why 键归一化成 "rtl/<relpath>"：早期直接把 rtldir 前缀原样入键，用 --rtl-dir / RTL_DIR 传绝对路径
# 时同一棵树得到不同 fp（2026-11-28 实测同内容 b565523a vs 6fb0fa3f）。默认 rtldir=rtl 时值不变。
for p in sorted(files):
    rel = os.path.relpath(os.path.abspath(p), _BASE).replace(os.sep, "/")
    h.update(rel.encode()); h.update(b"\0")
    h.update(hashlib.sha256(open(p, "rb").read()).digest())
fp = h.hexdigest()
print(fp)
if mode == "--files":
    print(f"files={len(files)} method=path+NUL+sha256(content) per file, overall sha256 "
          f"(same as utils/run_coremark.sh:145-160)", file=sys.stderr)
PY
