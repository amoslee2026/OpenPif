#!/usr/bin/env python3
"""wbs_log.py — WBS 日志路径的唯一解析器（一 agent 一文件，同子目录）。

规范出处：`docs/wbs-flow-graph/02-goal-ledger.md` §4.5
（并行 subagent 禁止写同一个日志文件；`docs/wbs-flow-graph/06-omp-checks.md` §11.2 派发规则 6）。

解析规则（唯一实现，脚本 MUST 调用本文件，不得自拼 logs/ 路径）
    输入（环境变量）:
      WBS_LOG_DIR    显式目录，优先级最高（整目录覆盖）
      WBS_LOG_ROOT   日志根，默认 <repo>/logs
      WBS_LOG_SCOPE  子目录名 = 派发批次/wave（如 W3、autopilot-7）
      WBS_LOG_ID     该片唯一标识（如 T-FE、K-AUTO-SC-1-11-1）；只有设了它才算「子代理」
    输出:
      dir  = $WBS_LOG_DIR | ($WBS_LOG_ID ? $WBS_LOG_ROOT/<domain>/<$scope|shared>
                                          : $WBS_LOG_ROOT/<domain>/latest)
      file = dir/<name>[-<id>]<ext>      # 单文件日志：同一子目录、多个独立文件、互不覆盖
      dir --per-agent                    # 一组派生产物（ELF/JSON 树）：<scope>/<id>/ 独占

    `latest/` 只归主 session（编排者）收口发布，是 `plan/goal.tsv` 里 `check_cmd`
    唯一读取点；子代理写 `latest/` 即违反 §4.5（`check-dispatch` 会拦）。
    不安全组合 `WBS_LOG_SCOPE` 有值而 `WBS_LOG_ID` 为空 ⇒ rc=2 直接报错，
    绝不静默退回共享 `latest/`。

    路径输出：默认 repo-relative（`logs/...`），不输出机器绝对路径；
    `WBS_LOG_ROOT` / `WBS_LOG_DIR` 显式给绝对路径时原样返回，给相对路径时按仓根解析。

用法:
    python3 utils/wbs_log.py dir lint                       # -> logs/lint/W3 或 logs/lint/latest
    python3 utils/wbs_log.py dir timing --per-agent         # -> logs/timing/W3/T-FE（多产物独占目录）
    python3 utils/wbs_log.py file lint lint --ext .log      # -> logs/lint/W3/lint-T-FE.log
    python3 utils/wbs_log.py check-dispatch plan/ongoing/dispatch-W3.md
        rc=0 = 派发文本合规；rc=1 = 出现 latest/ 共享点或缺 WBS_LOG_ID；rc=2 = 用法/文件错误
        （含「不得/禁止/MUST NOT」的告警行不计违规）
    python3 utils/wbs_log.py publish lint lint.log logs/lint/W3/lint-T-FE.log
        主 session 收口：临时文件 + rename 原子发布进 logs/lint/latest/lint.log；
        设了 WBS_LOG_ID/WBS_LOG_SCOPE 时拒绝执行（rc=2）

兼容性：本仓库默认 python3 为 3.6，不使用 PEP 585/604 与 `capture_output`。
"""

import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_UNSAFE = re.compile(r"[^A-Za-z0-9._-]+")
LATEST_RE = re.compile(r"logs/[^\s`'\")]*?/latest")
# 禁止句不算违规：派发文本常写「不得写 logs/<domain>/latest/」来提醒，正则不能把它判红
NEGATION_RE = re.compile(r"不得|禁止|禁写|勿写|不要写|MUST NOT|must not|do not|don't", re.IGNORECASE)


def _safe(value):
    cleaned = _UNSAFE.sub("-", value.strip()).strip("-")
    return cleaned or "x"


def _abort(message):
    print("[wbs_log] " + message, file=sys.stderr)
    raise SystemExit(2)


def _root():
    # 默认 repo-relative（脚本在仓根运行）；WBS_LOG_ROOT 显式给绝对路径时原样使用
    return os.environ.get("WBS_LOG_ROOT") or "logs"


def _abs(path):
    """内部 I/O 用：相对路径按仓根解析，不依赖调用者 cwd。"""
    return path if os.path.isabs(path) else os.path.join(ROOT, path)


def _rel(path):
    """对外输出用：仓内路径一律 repo-relative。"""
    if not os.path.isabs(path):
        return path
    rel = os.path.relpath(path, ROOT)
    return path if rel.startswith("..") else rel


def log_dir(domain, per_agent=False):
    explicit = os.environ.get("WBS_LOG_DIR")
    if explicit:
        return os.path.normpath(explicit)
    base = os.path.join(_root(), _safe(domain))
    lid = os.environ.get("WBS_LOG_ID")
    scope_raw = os.environ.get("WBS_LOG_SCOPE")
    if scope_raw and not lid:
        # 不安全组合：给了批次目录却没给 agent 标识 ⇒ 会退回共享 latest；宁可报错
        _abort("WBS_LOG_SCOPE=%r set without WBS_LOG_ID; refusing to fall back to latest/ "
               "(set WBS_LOG_ID, or unset WBS_LOG_SCOPE and WBS_LOG_DIR)" % scope_raw)
    if lid:
        scope = _safe(scope_raw or "shared")
        base = os.path.join(base, scope)
        if per_agent:
            base = os.path.join(base, _safe(lid))
        return base
    return os.path.join(base, "latest")


def log_file(domain, name, ext=".log"):
    if ext and not ext.startswith("."):
        ext = "." + ext
    lid = os.environ.get("WBS_LOG_ID")
    stem = name + ("-" + _safe(lid) if lid else "")
    return os.path.join(log_dir(domain), stem + ext)


def check_dispatch(path):
    """派发文本检查：子代理不得被指到 latest/，且必须携带 WBS_LOG_ID。

    含禁止词的告警行（「不得写 logs/<domain>/latest/」）不算违规。
    """
    with open(path, encoding="utf-8", errors="ignore") as f:
        text = f.read()
    problems = []
    for line_no, line in enumerate(text.splitlines(), 1):
        if LATEST_RE.search(line) and not NEGATION_RE.search(line):
            problems.append("SUBAGENT-LOG-LATEST %s:%d %s" % (path, line_no, line.strip()))
    if "WBS_LOG_ID" not in text:
        problems.append("SUBAGENT-LOG-ID-MISSING %s" % path)
    for item in problems:
        print(item)
    return 1 if problems else 0


def publish(domain, target, src):
    """主 session 收口：把选定证据原子地发布进 logs/<domain>/latest/<target>。"""
    if os.environ.get("WBS_LOG_ID") or os.environ.get("WBS_LOG_SCOPE"):
        _abort("publish is main-session only; unset WBS_LOG_ID/WBS_LOG_SCOPE")
    src_abs = _abs(src)
    if not os.path.isfile(src_abs):
        _abort("source not found: %s" % src)
    dst_dir = _abs(log_dir(domain))
    os.makedirs(dst_dir, exist_ok=True)
    dst = os.path.join(dst_dir, target)
    tmp = "%s.tmp-%d" % (dst, os.getpid())
    with open(src_abs, "rb") as fin, open(tmp, "wb") as fout:
        fout.write(fin.read())
    os.replace(tmp, dst)
    print("published %s -> %s" % (src, _rel(dst)))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="WBS log path resolver (single source of truth)")
    sub = parser.add_subparsers(dest="cmd")

    p_dir = sub.add_parser("dir", help="print the log directory for a domain")
    p_dir.add_argument("domain")
    p_dir.add_argument("--per-agent", action="store_true",
                       help="append <id> when WBS_LOG_ID is set (multi-artifact scripts)")

    p_file = sub.add_parser("file", help="print a per-agent log file path")
    p_file.add_argument("domain")
    p_file.add_argument("name")
    p_file.add_argument("--ext", default=".log")

    p_chk = sub.add_parser("check-dispatch", help="reject dispatch text that shares a log file")
    p_chk.add_argument("paths", nargs="+")

    p_pub = sub.add_parser("publish", help="main session: atomically copy evidence into latest/")
    p_pub.add_argument("domain")
    p_pub.add_argument("target", help="file name under latest/ (e.g. lint.log)")
    p_pub.add_argument("src", help="evidence file produced by a subagent")

    args = parser.parse_args(argv)
    if args.cmd == "dir":
        print(log_dir(args.domain, per_agent=args.per_agent))
        return 0
    if args.cmd == "file":
        print(log_file(args.domain, args.name, args.ext))
        return 0
    if args.cmd == "publish":
        return publish(args.domain, args.target, args.src)
    if args.cmd == "check-dispatch":
        rc = 0
        for path in args.paths:
            if not os.path.isfile(path):
                print("SUBAGENT-LOG-DISPATCH-MISSING %s" % path, file=sys.stderr)
                rc = max(rc, 2)
                continue
            rc = max(rc, check_dispatch(path))
        return rc
    parser.print_help(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
