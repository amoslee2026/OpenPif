#!/usr/bin/env python3
"""utils/report.py —— 从运行日志生成 `reports/verification/report-<YYYYMMDD>.md`。

设计约束（AGENTS.md DoD #4）：
  * **全部数字来自日志/产物**，脚本里不写任何人工结论；缺日志时显式写「缺失（原因）」。
  * 幂等：同输入同输出（只有末尾的生成时间随之不同）。
  * 每条结论都带「读自哪个文件」的相对路径，便于回查。

用法（由 utils/report.sh 调用）：
    uv run python utils/report.py [--root .] [--logs logs] [--out-dir reports/verification]

退出码：0 = 报告已生成（即使部分日志缺失）；2 = 参数/目录错误。
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

BJT = timezone(timedelta(hours=8))

# ---------------------------------------------------------------------------
# 里程碑判据（**照抄 AGENTS.md「里程碑阶梯」的判据映射，不得人工判断**）
#   M1: 单 hart/顺序执行/RV64I+Zicsr 最小 CSR/boot 跑通
#       → 所有 M1 定向用例 PASS 且 signature MATCH
#   M2: M/S/U + 完整 CSR + 异常/中断 + RV64IMAC(F/D 依 scope)
#       → M1 全绿 + 所有 M2 定向用例 PASS/MATCH + official 的 ISA_*（架构合规
#         子集）全部 PASS
#   M3: L1I/L1D + TLB/分页 + 手册声明的性能特性
#       → M2 全绿 + 所有 M3 定向用例 PASS/MATCH + 覆盖率达标（D-24 的
#         line ≥ 99% 口径，见 plan/ongoing/coverage_waivers.md）
#   M4: 多 hart cluster/一致性/L2/L3/总线/中断路由 + SoC smoke
#       → M3 全绿 + `rtl/cluster` 存在 + official 的多核/总线类用例 PASS
# ---------------------------------------------------------------------------
MILESTONE_CRITERIA = {
    "M1": "全部 M1 定向用例 PASS + signature MATCH（AGENTS.md 里程碑阶梯）",
    "M2": "M1 全绿 + 全部 M2 定向用例 PASS/MATCH + official `ISA_*` 全 PASS",
    "M3": "M2 全绿 + 全部 M3 定向用例 PASS/MATCH + 覆盖率 line(waived) ≥ 99%（D-24）",
    "M4": ("M3 全绿 + ①`rtl/cluster` 存在 + ②多核/总线用例 PASS + "
           "③硬件一致性（L1 snoop/ACE）与 SoC 级 smoke（C1 声明 non-shareable-only，故 ③ 未满足 → PARTIAL）"),
}

COVERAGE_LINE_TARGET = 99.0    # D-24：plan/ongoing/coverage_waivers.md
COVERAGE_BRANCH_TARGET = 95.0  # 验证门禁（Main 2026-11-13）
COVERAGE_TOGGLE_TARGET = 90.0  # 验证门禁（Main 2026-11-13）

REL = Path(".")


def rel(p: Path) -> str:
    """把绝对路径渲染成相对仓库根的链接（仓库外路径原样返回）。"""
    try:
        return str(p.resolve().relative_to(REL.resolve()))
    except (ValueError, OSError):
        return str(p)


def read_text(p: Path) -> str | None:
    try:
        return p.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def newest(paths: list[Path]) -> Path | None:
    return max(paths, key=lambda p: p.stat().st_mtime) if paths else None


# ---------------------------------------------------------------------------
# 1) Verilator lint
# ---------------------------------------------------------------------------
@dataclass
class Lint:
    log: Path | None = None
    warnings: int | None = None
    errors: int | None = None
    files: int | None = None
    top: str | None = None
    ver: str | None = None
    rules: list[tuple[str, int]] = field(default_factory=list)


def collect_lint(logs: Path) -> Lint:
    """Verilator 快检结果。

    日志有两种形态：
      a) `utils/rtl_lint.sh` 重定向的**完整输出**（含 `[lint] summary: warnings=W errors=E`）；
      b) 只有 Verilator 自己的 stdout（脚本把汇总打到了终端）→ 从 `%Warning-*` /
         `%Error` 行数自己数。
    取**最新**一个能判定的日志；跳过没跑完的残片（既无 summary 也无 Verilator 头部）。
    """
    out = Lint()
    cand = sorted((logs / "lint").glob("rtl_lint_*.log")) if (logs / "lint").is_dir() else []
    for p in sorted(cand, key=lambda x: x.stat().st_mtime, reverse=True):
        txt = read_text(p) or ""
        has_sum = "[lint] summary:" in txt
        is_verilator = "Verilator" in txt or "%Warning-" in txt or "%Error" in txt
        if not (has_sum or is_verilator):
            continue
        out.log = p
        m = re.search(r"\[lint\] verilator (\S+)\s+files=(\d+)\s+top=(\S+)", txt)
        if m:
            out.ver, out.files, out.top = m.group(1), int(m.group(2)), m.group(3)
        m = re.search(r"\[lint\] summary: warnings=(\d+) errors=(\d+)", txt)
        if m:
            out.warnings, out.errors = int(m.group(1)), int(m.group(2))
        else:
            # 只有 Verilator stdout：按行数统计（与 rtl_lint.sh 的口径一致）
            out.warnings = len(re.findall(r"^%Warning", txt, re.M))
            out.errors = len([ln for ln in re.findall(r"^%Error.*$", txt, re.M)
                              if "Exiting due to" not in ln])
            mv = re.search(r"Verilator (\S+)", txt)
            if mv:
                out.ver = mv.group(1)
        counts: dict[str, int] = {}
        for rule in re.findall(r"%Warning-([A-Z0-9_]+):", txt):
            counts[rule] = counts.get(rule, 0) + 1
        out.rules = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
        break
    return out


# ---------------------------------------------------------------------------
# 2) 商用 lint（VC Static / SpyGlass）：日志目录可能不存在
# ---------------------------------------------------------------------------
@dataclass
class CommercialLint:
    logdir: Path | None = None
    runs: list[tuple[str, str, int, int]] = field(default_factory=list)  # stamp, engine, unwaived, waived
    waivers_total: int | None = None
    waivers_by_engine: dict[str, int] = field(default_factory=dict)
    waiver_json: Path | None = None


def collect_commercial_lint(logs: Path, root: Path) -> CommercialLint:
    out = CommercialLint()
    wj = root / "utils" / "commercial_lint_waivers.json"
    if wj.is_file():
        out.waiver_json = wj
        try:
            data = json.loads(read_text(wj) or "{}")
            ws = data.get("waivers", [])
            out.waivers_total = len(ws)
            for w in ws:
                eng = str(w.get("engine", "?"))
                out.waivers_by_engine[eng] = out.waivers_by_engine.get(eng, 0) + 1
        except (json.JSONDecodeError, AttributeError):
            pass
    d = logs / "commercial_lint"
    if not d.is_dir():
        return out
    out.logdir = d
    for stamp in sorted({p.parent for p in d.glob("*/*")}):
        for eng in ("vc_static", "spyglass"):
            f = stamp / f"{eng}_summary.txt"
            txt = read_text(f) if f.is_file() else None
            if txt is None:
                continue
            m = re.search(r"unwaived[_ ]errors=(\d+).*unwaived[_ ]warnings=(\d+)", txt, re.I | re.S)
            waived = len(re.findall(r"^WAIVED", txt, re.M))
            if m:
                out.runs.append((stamp.name, eng, int(m.group(1)) + int(m.group(2)), waived))
    out.runs.sort()
    return out


# ---------------------------------------------------------------------------
# 3) directed 回归矩阵（Verilator / VCS 各取最新一次）
# ---------------------------------------------------------------------------
@dataclass
class Regress:
    dir: Path | None = None
    md: Path | None = None
    sim: str = ""
    rows: list[tuple[str, str, str, str, str]] = field(default_factory=list)  # case, ms, result, cycles, sig
    total: str = ""
    jobs: str = ""
    repro: str = ""
    stamp: str = ""


def parse_regress_md(md: Path) -> Regress:
    r = Regress(dir=md.parent, md=md)
    txt = read_text(md) or ""
    # stamp 取自 md 头（`# directed 回归 20261113T045540Z`），不要用 mtime：
    # 半成品/被中断的 stamp 也可能有更新的 mtime（会抢在完整运行前面）。
    m = re.search(r"^#\s*directed 回归\s+(\S+)", txt, re.M)
    r.stamp = m.group(1) if m else md.parent.name.replace("regress_", "")
    m = re.search(r"- 仿真器：(.+)", txt)
    if m:
        r.sim = m.group(1).strip()
    m = re.search(r"- 并行度：(\d+)", txt)
    if m:
        r.jobs = m.group(1)
    for line in txt.splitlines():
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) != 5 or cells[0] in ("case", "---") or cells[0].startswith("---"):
            continue
        r.rows.append(tuple(cells))  # type: ignore[arg-type]
    m = re.search(r"合计：(.+)", txt)
    if m:
        r.total = m.group(1).strip()
    m = re.search(r"复现：`(.+?)`", txt)
    if m:
        r.repro = m.group(1)
    return r


def collect_regress(logs: Path, all_cases: set[str],
                    ) -> tuple[dict[str, Regress], dict[str, Regress], dict[str, dict[str, tuple]]]:
    """返回 (最新一次, 最新一次**有效**运行, 跨 run 合并视图)，各按仿真器分类。

    「有效」= 所有行的 cycles>0（构建失败/用例没跑起来的运行会留下 cycles=0 + n/a，
    不该拿来判里程碑；但仍会在 §2 里如实展示）。
    """
    latest: dict[str, Regress] = {}
    valid: dict[str, Regress] = {}
    runs: list[tuple[str, Regress]] = []
    for md in (logs / "regress").glob("regress_*/regress.md"):
        r = parse_regress_md(md)
        kind = "vcs" if ("VCS" in r.sim or "vcs" in r.sim.lower()) else "verilator"
        runs.append((kind, r))

    def newer(a: Regress | None, b: Regress) -> bool:
        if a is None:
            return True
        return b.stamp > a.stamp

    # 「已出现过的用例」：该仿真器历史上任何一次运行里出现过的 case。
    # 口径：新增的用例目录如果**从未跑过**，不能让它把既有全量 run 判成无效
    # （那会把「还没跑」误报成「里程碑 FAIL」）；但它必须在报告里被**点名**为未纳入门禁。
    ever: dict[str, set[str]] = {}
    for kind, r in runs:
        ever.setdefault(kind, set()).update(c for c, _m, _s, _cyc, _sig in r.rows)

    for kind, r in runs:
        if newer(latest.get(kind), r):
            latest[kind] = r
        # 「有效全量运行」= 覆盖该仿真器已出现过的全部用例 + 所有行 cycles>0（无构建失败）
        have = {c for c, _m, _s, _cyc, _sig in r.rows}
        # @spec-why 2026-11-15：带 `skip` 文件的用例（regress.sh 会记 SKIPPED 并单列原因）
        #   不算「必须有行」——否则一次正当的 skip 会让这次 run 不再是「有效全量」，
        #   报告会退回更旧的一轮（实测：m4_cmo_ring 的 skip 让 gate 读回上一轮 FAIL）。
        skip_dirs = {q.parent.name for q in (logs.parent / "verification" / "testcases" / "directed").glob("*/skip")}
        must_have = (all_cases & ever.get(kind, set())) - skip_dirs
        ok = (bool(r.rows) and must_have <= have
              and all(cyc.isdigit() and int(cyc) > 0 for _c, _m, _s, cyc, _sig in r.rows))
        if ok and newer(valid.get(kind), r):
            valid[kind] = r

    # 跨 run 合并视图（按 stamp 升序喂入，后者覆盖前者）：
    #   用例在一次运行里 NOT-BUILT（构建/环境失败）但**更早**的运行里 PASS 过 ⇒ 记 PASS 并标「补齐」，
    #   因为 LSF/网络类环境失败不是用例结论（本轮 VCS 实测：22 例 bsub 环境失败，串行重跑全 PASS）。
    #   反过来，最新一次是 FAIL（实跑失败）⇒ 保持 FAIL，不给「补齐」特赦。
    merged: dict[str, dict[str, tuple]] = {}
    for kind, r in sorted(runs, key=lambda kr: kr[1].stamp):
        bucket = merged.setdefault(kind, {})
        for c, m, st, cyc, sig in r.rows:
            v = case_verdict(st, cyc, sig)
            prev = bucket.get(c)
            if v == "PASS":
                bucket[c] = (c, m, "PASS", cyc, sig, r.stamp, "")
            elif prev is not None and prev[2] == "PASS" and v == "NOT-BUILT":
                bucket[c] = (c, m, "PASS", prev[3], prev[4], prev[5],
                             f"补齐（`{r.stamp}` 为 NOT-BUILT，环境/构建失败）")
            else:
                bucket[c] = (c, m, v, cyc, sig, r.stamp, "")
    return latest, valid, merged


def case_verdict(result: str, cycles: str, sig: str) -> str:
    """四态：PASS / FAIL（实跑失败）/ TIMEOUT（跑了但没收到尾）/ NOT-BUILT（没跑起来）。

    判据（全部来自日志字段，不猜）：
      * `PASS`                        → PASS
      * `cycles==0`                   → NOT-BUILT（构建失败/仿真没起来，**不计功能失败**）
      * `FAIL` + 有 cycles + 无 signature（`n/a`）→ TIMEOUT（真跑了这么多拍但没写出
        signature ⇒ 看门狗/挂死；**这是实跑结果，算失败**，不能当「没构建」放过）
      * 其余 FAIL                     → FAIL"""
    if result == "PASS":
        return "PASS"
    cyc = int(cycles) if cycles.isdigit() else 0
    if cyc == 0:
        return "NOT-BUILT"
    if result == "FAIL" and sig == "n/a":
        return "TIMEOUT"
    return "FAIL"


def case_build_reason(log: Path | None) -> str:
    """从逐例日志里抓构建失败的第一条原因（机器可读，不猜）。"""
    txt = read_text(log) if log and log.is_file() else None
    if not txt:
        return "日志缺失"
    for pat in (r"^\[vcs\] remote orchestration failed:\s*(.+)$",
                r"^%Error: (.+)$",
                r"^Error-\[([A-Z0-9_]+)\].*$",
                r"^.*BUILD FAILED.*$",
                r"(?i)^error: (.+)$",
                r"^sbatch: error: (.+)$",
                r"^make.*\*\*\*.*$"):
        m = re.search(pat, txt, re.M)
        if m:
            line = (m.group(0) if m.lastindex is None else m.group(0)).strip()
            return line[:180]
    skip = re.compile(r"(?i)^(cpu time|wall time|total wall|elapsed|\s*$)")
    tail = [ln.strip() for ln in txt.strip().splitlines()
            if ln.strip() and not skip.match(ln.strip())]
    return (tail[-1][:180] if tail else "日志无错误行")


# ---------------------------------------------------------------------------
# 4) official TB 三口径
# ---------------------------------------------------------------------------
@dataclass
class Official:
    path: Path | None = None
    rows: list[tuple[str, str, str, str]] = field(default_factory=list)  # case, status, cycles, note


def parse_official_tsv(p: Path) -> Official:
    o = Official(path=p)
    txt = read_text(p) or ""
    latest: dict[str, tuple[str, str, str]] = {}
    for line in txt.splitlines():
        cells = line.split("\t")
        if len(cells) < 4 or cells[0] == "case":
            continue
        latest[cells[0]] = (cells[1], cells[2], cells[4] if len(cells) > 4 else "")
    o.rows = [(c, st, cyc, note) for c, (st, cyc, note) in sorted(latest.items())]
    return o


def parse_official_txt_log(p: Path) -> Official:
    """summary_D_on.txt / summary_xuantie.txt 这类纯日志：解析 `RESULT <case> PASS|FAIL <n>`。"""
    o = Official(path=p)
    txt = read_text(p) or ""
    seen: dict[str, tuple[str, str]] = {}
    for m in re.finditer(r"^RESULT (\S+) (PASS|FAIL) (\d+)", txt, re.M):
        seen[m.group(1)] = (m.group(2), m.group(3))
    o.rows = [(c, st, cyc, "") for c, (st, cyc) in sorted(seen.items())]
    return o


# official 三口径的「列 → 工具链」约定（与 utils/run_vendor_tb.sh 的三次调用产物对应；
# 见 plan/ongoing/vendor_tb.md §5 与 assumptions.md#A-151）。日志本身不写工具链，
# 因此按产物文件名固定映射；新增口径时 MUST 在这里补一行并在文档登记。
OFFICIAL_COL_LABEL = {
    "default": "xpack（无 D 口径）",
    "D_on": "xpack + D",
    "xuantie": "厂商 A V2.8.1（签核口径）",
}


def collect_official(logs: Path) -> dict[str, Official]:
    d = logs / "vendor_tb"
    out: dict[str, Official] = {}
    if (d / "summary.tsv").is_file():
        out["default"] = parse_official_tsv(d / "summary.tsv")
    if (d / "summary_D_on.txt").is_file():
        out["D_on"] = parse_official_txt_log(d / "summary_D_on.txt")
    if (d / "summary_xuantie.txt").is_file():
        out["xuantie"] = parse_official_txt_log(d / "summary_xuantie.txt")
    return out


# ---------------------------------------------------------------------------
# 4b) 单元 TB（`logs/sim/<tb>/run.log` / `logs/unit/<x>/run.log`）
#   两种历史格式：
#     `RESULT <name> PASS|FAIL|SKIP ...`（run_*_unit.sh）
#     `RESULT PASS: <name> (<n> cycles)`（logs/unit/**）
#   **SKIP 不计入 PASS**（与 NOT-BUILT 并列单列）。
# ---------------------------------------------------------------------------
@dataclass
class UnitTb:
    name: str
    verdict: str          # PASS / FAIL / SKIP
    detail: str
    log: Path


def collect_unit_tbs(logs: Path) -> list[UnitTb]:
    out: dict[str, UnitTb] = {}

    def add(name: str, verdict: str, detail: str, log: Path) -> None:
        prev = out.get(name)
        if prev is None or log.stat().st_mtime > prev.log.stat().st_mtime:
            out[name] = UnitTb(name, verdict, detail, log)

    for log in sorted(logs.glob("sim/*/run.log")) + sorted(logs.glob("unit/*/run.log")):
        txt = read_text(log) or ""
        m = None
        for m2 in re.finditer(r"^RESULT\s+([A-Za-z0-9_]+)\s+(PASS|FAIL|SKIP|n)\b(.*)$", txt, re.M):
            m = m2
        if m:
            tok = m.group(2)
            verdict = "PASS" if tok == "PASS" else ("FAIL" if tok == "FAIL" else "SKIP")
            add(m.group(1), verdict, m.group(3).strip(), log)
            continue
        m = None
        for m2 in re.finditer(r"^RESULT\s+(PASS|FAIL|SKIP)\s*:\s*([A-Za-z0-9_]+)(.*)$", txt, re.M):
            m = m2
        if m:
            verdict = m.group(1)
            add(m.group(2), verdict, m.group(3).strip(), log)
            continue
        # 第三种格式：`RESULT PASS  (76 checks)`（run_vu_unit.sh 等，无模块名）
        m = None
        for m2 in re.finditer(r"^RESULT\s+(PASS|FAIL|SKIP)\b\s*(.*)$", txt, re.M):
            m = m2
        if m:
            add(log.parent.name, m.group(1), m.group(2).strip(), log)
            continue
        # 有日志但没有 RESULT 行（超时/构建失败/空日志）→ SKIP（不计 PASS）
        add(log.parent.name, "SKIP", "无 RESULT 行（超时/构建失败/空日志）", log)
    # 顶层单文件日志（logs/sim/unit_lsu_pma_run.log 这类）
    for log in sorted(logs.glob("sim/*_run.log")):
        txt = read_text(log) or ""
        for m2 in re.finditer(r"^RESULT\s+([A-Za-z0-9_]+)\s+(PASS|FAIL|SKIP|n)\b(.*)$", txt, re.M):
            tok = m2.group(2)
            verdict = "PASS" if tok == "PASS" else ("FAIL" if tok == "FAIL" else "SKIP")
            add(m2.group(1), verdict, m2.group(3).strip(), log)
    # 归一化去重：`tb_openpif_lsu_pma` 与 `lsu_pma` 是同一个 TB（不同 runner 的日志），
    # 只保留**最新一条**（可能是 SKIP —— 这正是要如实呈现的“最近一次没跑成”）。
    def norm(n: str) -> str:
        return n.lower().replace("tb_openpif_", "").replace("tb_", "")

    dedup: dict[str, UnitTb] = {}
    for u in out.values():
        k = norm(u.name)
        cur = dedup.get(k)
        if cur is None or u.log.stat().st_mtime > cur.log.stat().st_mtime:
            dedup[k] = u
    return sorted(dedup.values(), key=lambda u: u.name)


# ---------------------------------------------------------------------------
# 5) 覆盖率（URG）
# ---------------------------------------------------------------------------
@dataclass
class Coverage:
    dash: Path | None = None
    env: Path | None = None
    uncovered: Path | None = None
    metrics: dict[str, float] = field(default_factory=dict)
    envkv: dict[str, str] = field(default_factory=dict)
    uncovered_rows: int | None = None


def collect_coverage(logs: Path) -> Coverage:
    """覆盖率产物。

    `logs/cov/vcs/` 是**多 agent 共写**目录：单用例 `--case` run 会把全量结果覆盖掉
    （实测：一次 `m3_pic_core` 单例 run 把 `summary.env` 写成 LINE 55.86%）。
    因此全量 run 另写 `.full` 后缀的副本，这里**优先读 `.full`**，缺失才回退到主文件：
      - `urgReport/dashboard.full.txt` → `urgReport/dashboard.txt`
      - `summary.full.env`            → `summary.env`
    """
    c = Coverage()
    base = logs / "cov" / "vcs"
    dash_cands = [base / "urgReport" / "dashboard.full.txt",
                  base / "urgReport" / "dashboard.txt"]
    env_cands = [base / "summary.full.env", base / "summary.env"]
    for p in dash_cands:
        if p.is_file():
            c.dash = p
            txt = read_text(p) or ""
            m = re.search(r"Total Coverage Summary\s*\n\s*SCORE.*\n\s*([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)", txt)
            if m:
                for k, v in zip(("score", "line", "cond", "toggle", "fsm", "branch"), m.groups()):
                    c.metrics[k] = float(v)
            break
    for p in env_cands:
        if p.is_file():
            c.env = p
            for line in (read_text(p) or "").splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    c.envkv[k.strip()] = v.strip()
            break
    if (base / "uncovered.tsv").is_file():
        c.uncovered = base / "uncovered.tsv"
        c.uncovered_rows = max(0, len((read_text(c.uncovered) or "").strip().splitlines()) - 1)
    return c


# ---------------------------------------------------------------------------
# 6) 偏差与未覆盖项
# ---------------------------------------------------------------------------
@dataclass
class Deviations:
    waiver_tsv: Path | None = None
    waiver_by_status: dict[str, int] = field(default_factory=dict)
    scope: Path | None = None
    scope_rows: list[tuple[str, str]] = field(default_factory=list)
    assumptions: Path | None = None
    assumption_count: int | None = None
    unverified: list[str] = field(default_factory=list)


def collect_synth(logs: Path) -> list[dict[str, str]]:
    """读 `logs/synth/<stamp>/summary.tsv`（DC 综合门禁接口，列名契约见 synth_gate.md）。

    每行 = 一次 DC 运行；只解析这个 TSV，不解析 DC 日志（日志格式随版本漂移）。
    可综合性判据 = 至少存在一行 `errors==0` 且 `netlist_bytes>0`，且 top 覆盖
    `openpif_core` 与 `openpif_cluster` 两层（AGENTS.md DoD-1）。
    """
    base = logs / "synth"
    if not base.is_dir():
        return []
    rows: list[dict[str, str]] = []
    for tsv in sorted(base.glob("*/summary.tsv"), reverse=True):
        try:
            lines = tsv.read_text().splitlines()
        except OSError:
            continue
        if not lines:
            continue
        hdr = lines[0].split("\t")
        for ln in lines[1:]:
            if not ln.strip():
                continue
            vals = ln.split("\t")
            r = dict(zip(hdr, vals))
            r["_src"] = rel(tsv)
            rows.append(r)
    return rows


def find_line(path: Path, pattern: str, flags: int = 0) -> int | None:
    """在文件里找第一个匹配行，返回 1-based 行号（找不到返回 None）。用于「机器比对仓库事实」。"""
    txt = read_text(path)
    if txt is None:
        return None
    rx = re.compile(pattern, flags)
    for i, ln in enumerate(txt.splitlines(), 1):
        if rx.search(ln):
            return i
    return None


def collect_known_gaps(root: Path, units: list["UnitTb"]) -> list[dict[str, str]]:
    """已知验证缺口：每条都由「仓库事实谓词」判定，不写人工结论。

    返回 [{id, claim, check, found_at, impact}]：claim 是缺口的**登记来源**（文档/脚本里的
    原句位置），check 是谓词的实际结果，found_at 是 file:line。
    """
    gaps: list[dict[str, str]] = []

    def add(gid: str, claim: str, path: Path, pattern: str, impact: str,
            flags: int = 0, ok_when_found: bool = True) -> None:
        ln = find_line(path, pattern, flags) if path.is_file() else None
        hit = ln is not None
        gaps.append({
            "id": gid,
            "claim": claim,
            "check": ("命中" if hit else "未命中") + ("" if hit == ok_when_found else "（与预期相反）"),
            "found_at": f"{rel(path)}:{ln}" if hit else f"{rel(path)}:—",
            "impact": impact,
        })

    # ① JTAG→DTM→DM 未覆盖（official debug 用 APB/DMI 直驱的「环境替身」）
    add("G1", "official `debug` 是 TB 侧 DM 序列（环境替身），不覆盖 DTM 扫描链与 DMI 时序",
        root / "docs" / "plan" / "vendor_tb.md",
        r"^##\s*18\..*环境替身", 
        "DTM/TAP 的扫描链时序与 DMI 跨域握手只由 `verification/tb/unit/run_dm_unit.sh` 覆盖，"
        "official 用例不证明它们；硅前需另做 JTAG 级用例")

    # ② A-150 不传播设备总线错误
    add("G2", "A-150：SO 段数据访问是「强序旁路」，未映射设备子地址由 TB 吸收（读 0/写忽略），"
              "**不产生 DECERR→access fault**",
        root / "docs" / "design" / "assumptions.md",
        r"^\|\s*A-150\s*\|",
        "与硅片「设备返回错误」的行为有偏差；`m3_mem` 的 T10/T11 由「期望 fault」改为"
        "「不 fault + [mmio] 行」，因此不再覆盖总线错误路径")

    # ③ PMA 单元 TB 为 SKIP
    pma = next((u for u in units if "lsu_pma" in u.name.lower()), None)
    pma_ok = pma is not None and pma.verdict == "SKIP"
    gaps.append({
        "id": "G3",
        "claim": "PMA 单元 TB（`verification/tb/unit/tb_openpif_lsu_pma.sv`）在 Verilator 下不收敛 → 记 SKIP（退出码 77 口径）",
        "check": ("命中（当前 verdict=SKIP）" if pma_ok else
                  f"未命中（当前 verdict={pma.verdict if pma else '缺失'}）"),
        "found_at": "{}:{}".format(
            rel(root / "verification" / "tb" / "unit" / "run_lsu_pma_unit.sh"),
            find_line(root / "verification" / "tb" / "unit" / "run_lsu_pma_unit.sh", r"RESULT \$top SKIP") or "—"),
        "impact": "A-146/A-149/A-150 的主证据 = `m3_mem`/`m3_fault`/`m3_pmp_napot_full` + "
                  "harness/VCS 的 `[mmio]` 日志（最近一次单元日志："
                  + (f"`{rel(pma.log)}`" if pma else "缺失") + "）；恢复该 TB 需先修 `wait_idle` 收敛",
    })

    # ④ 覆盖率三口径
    cov8 = find_line(root / "docs" / "plan" / "coverage.md", r"^###\s*8\.1")
    gaps.append({
        "id": "G4",
        "claim": "M3 门禁当前只用 `line(waived)`；branch/toggle 以 `CovOwner` 本轮重测后的 "
                 "`plan/ongoing/coverage.md §8` 为准",
        "check": "命中（§8.1 存在）" if cov8 else "未命中（`coverage.md §8.1` 不存在）",
        "found_at": f"{rel(root / 'docs' / 'plan' / 'coverage.md')}:{cov8 or '—'}",
        "impact": "报告 §4 同时列 line/branch/toggle 与达标判定；未达标项单列「gate 缺口」",
    })
    return gaps


def collect_deviations(root: Path) -> Deviations:
    d = Deviations()
    w = root / "docs" / "plan" / "coverage_waivers.tsv"
    if w.is_file():
        d.waiver_tsv = w
        for line in (read_text(w) or "").splitlines():
            if line.startswith("#") or not line.strip() or line.startswith("waiver_id"):
                continue
            cells = line.split("\t")
            if len(cells) >= 4:
                d.waiver_by_status[cells[3]] = d.waiver_by_status.get(cells[3], 0) + 1
    sp = root / "docs" / "spec" / "scope.md"
    if sp.is_file():
        d.scope = sp
        in_sec = False
        for line in (read_text(sp) or "").splitlines():
            if line.startswith("## 3."):
                in_sec = True
                continue
            if in_sec and line.startswith("## "):
                break
            if in_sec and line.startswith("|"):
                cells = [c.strip() for c in line.strip().strip("|").split("|")]
                if len(cells) >= 2 and cells[0] not in ("项", "") and not cells[0].startswith("---"):
                    d.scope_rows.append((cells[0], cells[1]))
    a = root / "docs" / "design" / "assumptions.md"
    if a.is_file():
        d.assumptions = a
        txt = read_text(a) or ""
        d.assumption_count = len(re.findall(r"^\|\s*A-[0-9]", txt, re.M))
        for line in txt.splitlines():
            if re.search(r"未验证|待验证|UNKNOWN", line):
                cells = [c.strip() for c in line.strip().strip("|").split("|")]
                if cells and cells[0]:
                    d.unverified.append(cells[0])
    return d


# ---------------------------------------------------------------------------
# 7) 里程碑推导
# ---------------------------------------------------------------------------
def dir_milestone(name: str) -> str:
    if name.startswith("m1"):
        return "M1"
    if name.startswith("m2"):
        return "M2"
    if name.startswith("m3"):
        return "M3"
    if name.startswith("m4"):
        return "M4"
    if name.startswith("m5"):
        return "M5"   # 缺口补齐波次的用例：不属于 M1–M4 任一判据（与 utils/regress.sh 同口径）
    # @spec-why 2026-11-15（评审 G-23 同步）：无 `mN_` 前缀的用例**不再**默认归 M3。
    #   regress.sh 已改为显式 UNCLASSIFIED（带 --milestone 时不计入任何里程碑），
    #   报告若仍按 M3 归集，会把「命名漏前缀」的用例静默算进 M3 门槛（实测 wt_csr_unimpl）。
    #   现在两侧同口径：UNCLASSIFIED 不进 M1..M5 任何一档，仍参与总用例计数。
    return "UNCLASSIFIED"


def derive_milestones(reg: dict[str, Regress], off: dict[str, Official],
                      cov: Coverage, root: Path,
                      all_cases: set[str] | None = None,
                      merged: dict[str, dict[str, tuple]] | None = None) -> list[dict[str, object]]:
    rows: list[dict[str, object]] = []

    def regress_all_green(mss: list[str]) -> tuple[bool, str]:
        """`mss` 是里程碑集合（M1..）；**Verilator 与 VCS 两列都参与判定**。

        口径（2026-11-14 用户决策）：两列各自独立取「最新有效全量 run」（无则回退
        跨 run 合并视图），**两列都达标**才算这一档定向门槛过；任一列有缺口时
        detail 里点名是哪一列。某列**完全没有运行记录**时不参与判定（并在 detail
        里明示），避免没有 VCS 日志的环境凭空判红。

        另外：M1/M2 判据按「目录里的全部 M1/M2 用例」统计（不是只数跑到的），
        并列出该运行**没跑到**的用例。"""
        GATE_SIMS = (("verilator", "Verilator"), ("vcs", "VCS"))

        def per_sim_rows(kind: str):
            """返回 (逐例 dict, 说明后缀) 或 (None, "")：该列无任何运行。"""
            r = reg.get(kind)
            if r is not None:
                return {c: (st, cyc, sig) for c, _ms, st, cyc, sig in r.rows}, ""
            mk = (merged or {}).get(kind) or {}
            if mk:
                return ({c: (v[2], v[3], "MATCH" if v[4] not in ("n/a", "") else v[4])
                         for c, v in mk.items()},
                        "（按**跨 run 合并视图**，无单次全量运行）")
            return None, ""

        def one_sim(kind: str, label: str) -> tuple[bool | None, str]:
            ran, cross = per_sim_rows(kind)
            if ran is None:
                return None, f"{label}：**NOT EVALUATED**（本轮无运行记录，该列不参与判定）"
            fails: list[str] = []
            want = sorted(c for c in (all_cases or set()) if dir_milestone(c) in mss)
            # 「已出现过」的用例（该仿真器任何一次运行里跑过的）：只有这类用例漏跑才算
            # **覆盖缺口**；全新加的用例目录若**从未跑过**，单列为「未纳入门禁」，不把
            # 里程碑判成 FAIL（否则并行的 agent 每加一个用例目录就会把已通过的里程碑打成红）。
            ever = set((merged or {}).get(kind) or {})
            missing = [c for c in want if c in ever and c not in ran]
            never = [c for c in want if c not in ever and c not in ran]
            for c in want:
                if c not in ran:
                    continue
                st, _cyc, sig = ran[c]
                if st != "PASS" or sig == "MISMATCH":
                    fails.append(f"{c}({st}/{sig})")
            detail = (f"{label}：{cross}目录内 {'/'.join(mss)} 共 {len(want)} 例；本次运行覆盖 "
                      f"{len(want) - len(missing) - len(never)} 例")
            if missing:
                detail += f"；**漏跑（已有运行过）**：{', '.join(missing)}"
            if never:
                detail += f"；**未纳入门禁（{label} 从未跑过）**：{', '.join(never)}"
            if fails:
                detail += "；失败：" + ", ".join(sorted(fails))
            elif not missing:
                detail += "，全部 PASS+MATCH"
            return (not fails and not missing), detail

        parts: list[str] = []
        ok = True
        for kind, label in GATE_SIMS:
            ok_k, why_k = one_sim(kind, label)
            parts.append(why_k)
            if ok_k is None:
                continue
            ok = ok and ok_k
        return ok, "；".join(parts)

    def official_isa_all_pass() -> tuple[bool, str]:
        """M2 的 official 判据（A-151）：**任一已执行工具链列 PASS 即算 PASS**。

        厂商用例是功能验收语料，`ISA_THEAD` 依赖 厂商 A 助记符——xpack 汇编器
        没有这些助记符（BLOCKED = 无法构建，不是功能失败），真签核口径是
        厂商 A V2.8.1。BLOCKED 保留原样展示，但不计 FAIL。
        """
        if not off:
            return False, "official summary 产物缺失（logs/vendor_tb/summary*）"
        isa = sorted({c for o in off.values() for c, st, _n, _note in o.rows
                      if c.startswith("ISA_")})
        if not isa:
            return False, "official 矩阵里没有 ISA_* 用例"
        per: dict[str, dict[str, str]] = {}
        for c in isa:
            per[c] = {col: next((st for cc, st, _n, _note in o.rows if cc == c), "—")
                      for col, o in off.items()}
        used = sorted({col for sts in per.values() for col, v in sts.items() if v == "PASS"})
        bad = [f"{c}(" + "/".join(f"{k}={v}" for k, v in sts.items()) + ")"
               for c, sts in per.items() if not any(v == "PASS" for v in sts.values())]
        ok = not bad
        detail = (f"ISA_* {len(isa) - len(bad)}/{len(isa)} PASS"
                  f"（**M2 判据列 = 任一已执行列取最优（A-151），签核口径 = xuantie"
                  f"（厂商 A V2.8.1）**；实际命中列：{', '.join(used) or '无'}）")
        if any(v == "BLOCKED" for sts in per.values() for v in sts.values()):
            detail += "；BLOCKED = 该列工具链缺助记符（不计 FAIL）"
        if bad:
            detail += "；无任何 PASS 列：" + ", ".join(sorted(bad))
        return ok, detail

    def cov_line_ok() -> tuple[bool, str]:
        v = cov.envkv.get("LINE_PCT_WAIVED")
        if v is None:
            return False, "覆盖率产物缺失（logs/cov/vcs/summary.env）"
        try:
            pct = float(v)
        except ValueError:
            return False, f"LINE_PCT_WAIVED 非数值：{v}"
        return pct >= COVERAGE_LINE_TARGET, f"line(waived)={pct}%（目标 ≥{COVERAGE_LINE_TARGET}%）"

    # M1
    ok1, why1 = regress_all_green(["M1"])
    rows.append({"ms": "M1", "pass": ok1, "why": why1, "crit": MILESTONE_CRITERIA["M1"]})
    # M2
    ok2a, why2a = regress_all_green(["M1", "M2"])
    ok2b, why2b = official_isa_all_pass()
    rows.append({"ms": "M2", "pass": ok1 and ok2a and ok2b,
                 "why": f"定向：{why2a}；official ISA：{why2b}", "crit": MILESTONE_CRITERIA["M2"]})
    # M3
    ok3a, why3a = regress_all_green(["M1", "M2", "M3"])
    ok3b, why3b = cov_line_ok()
    rows.append({"ms": "M3", "pass": ok1 and ok2a and ok2b and ok3a and ok3b,
                 "why": f"定向：{why3a}；覆盖率：{why3b}", "crit": MILESTONE_CRITERIA["M3"]})
    # M4 —— 三个子条件分开列（机器推导，不写人工结论）：
    #   ① rtl/cluster 存在；
    #   ② 多核/总线用例 PASS（directed 的 m4_* + official 的 bus/multicore 类，A-151 列口径）；
    #   ③ **硬件一致性 + SoC 级 smoke**：由「rtl/cluster 是否有 snoop/ACE 端口」
    #      与「scope.md 是否声明 non-shareable-only」自动判定；任一不满足即 ③=false。
    cluster_dir = root / "rtl" / "cluster"
    cluster_files = sorted(p.name for p in cluster_dir.glob("*.sv")) if cluster_dir.is_dir() else []
    c1_ok = bool(cluster_files)

    # ② 多核/总线用例：directed 的 m4_*（判据运行 = 两列仿真器各自的全量有效回归，
    #    任一列 PASS 即算该例 PASS，另一列的结论写在证据列）+ official 的 bus/multicore
    mc_rows: list[tuple[str, str, str]] = []   # (case, verdict, 证据)
    mc_sims = []
    _mc_absent: list[str] = []
    for _kind, _label in (("verilator", "Verilator"), ("vcs", "VCS")):
        _r = reg.get(_kind)
        if _r is not None:
            mc_sims.append((_label, {c: (st, sig) for c, _m, st, _cyc, sig in _r.rows}, _r.stamp))
        else:
            _mc_absent.append(f"{_label}=NOT EVALUATED")
    # 缺列的结论**显式写出**（留空会被读成「通过」）
    _mc_note_absent = ("（" + "；".join(_mc_absent) + "）") if _mc_absent else ""
    for c in sorted(all_cases or set()):
        if not c.startswith("m4_"):
            continue
        hits = [(lbl, m.get(c)) for lbl, m, _st in mc_sims]
        if not any(h is not None for _l, h in hits):
            mc_rows.append((c, "未跑", "两列回归均未覆盖" if hits else "无回归运行"))
        elif any(h is not None and h[0] == "PASS" and h[1] != "MISMATCH" for _l, h in hits):
            mc_rows.append((c, "PASS",
                            "；".join(f"{lbl}={h[0]}/{h[1]}" for lbl, h in hits if h is not None)
                            + _mc_note_absent))
        else:
            mc_rows.append((c, "FAIL",
                            "；".join(f"{lbl}={h[0]}/{h[1]}" if h else f"{lbl}=未跑"
                                     for lbl, h in hits) + _mc_note_absent))
    mc_off = sorted({c for o in off.values() for c, _st, _n, _no in o.rows
                     if ("multicore" in c or "bus" in c)})
    for c in mc_off:
        sts = {col: next((st for cc, st, _n, _no in o.rows if cc == c), "—")
               for col, o in off.items()}
        verd = ("PASS" if any(v == "PASS" for v in sts.values())
                else "FAIL" if any(v == "FAIL" for v in sts.values()) else "BLOCKED")
        mc_rows.append((c, verd, "/".join(f"{k}={v}" for k, v in sts.items())))
    # 用例自证口径：max_power_multicore_novec 的源码是单核（n=1），不作为多核证据
    mc_note = ""
    mpsrc = None
    for cand in (root / "vendor_tb" / "tests" / "cases").rglob("max_power_multicore_novec.s"):
        mpsrc = cand
        break
    if mpsrc is not None:
        mtxt = read_text(mpsrc) or ""
        m = re.search(r"\.set\s+n\s*,\s*(\d+)", mtxt)
        if m and m.group(1) == "1":
            mc_note = (f"；`max_power_multicore_novec` 源码 `n={m.group(1)}`"
                       f"（`{rel(mpsrc)}`）→ **不作为多核证据**，仅作 official 不回归")
    c2_ok = bool(mc_rows) and all(v == "PASS" for _c, v, _e in mc_rows)

    # ③ 硬件一致性 + SoC smoke
    snoop_ports = []
    for f in sorted(cluster_dir.glob("*.sv")) if cluster_dir.is_dir() else []:
        t = read_text(f) or ""
        for m in re.finditer(r"^\s*(input|output)\s+logic[^;\n]*\b(snoop\w*|ace_\w*|ac_\w*)", t, re.M):
            snoop_ports.append(f"{f.name}:{m.group(2)}")
    scope_txt = read_text(root / "docs" / "spec" / "scope.md") or ""
    nonshareable = bool(re.search(r"non-shareable", scope_txt, re.I))
    soc_tb = sorted([p.name for p in (root / "verification" / "tb" / "vcs").glob("*cluster*.sv")]
                    + [p.name for p in (root / "verification" / "tb" / "harness").glob("*cluster*")])
    # SoC 级 smoke 是否进「门禁回归」：regress 只跑 core top（utils/rtl_sim.sh --top-module
    # openpif_core），因此 cluster 级 TB 目前不在 C1 gate 内。
    soc_in_gate = any((c.startswith("m4_so") or c.startswith("soc_")) for c in (all_cases or set()))
    c3_ok = bool(snoop_ports) and soc_in_gate
    c3_detail = (f"硬件一致性：snoop/ACE 端口 {'有(' + ', '.join(snoop_ports[:4]) + ')' if snoop_ports else '无'}"
                 f"{'，且 scope.md 已声明 non-shareable-only（A-CL1-01）' if nonshareable else ''}；"
                 f"SoC 级 smoke：{'已进门禁' if soc_in_gate else '未进门禁'}"
                 f"（cluster 级 TB 存在：{', '.join(soc_tb) if soc_tb else '无'}；"
                 f"`utils/regress.sh` 只跑 core top）")

    if c1_ok and c2_ok and c3_ok:
        m4_verdict = "PASS"
    elif c1_ok and c2_ok:
        m4_verdict = "PARTIAL"
    else:
        m4_verdict = "FAIL"
    m4_gap = ("已达 C1（① rtl/cluster + ② 多核/总线用例全绿）；**缺 ③**：硬件一致性"
              f"（{'有 snoop/ACE 端口' if snoop_ports else '无 snoop/ACE 端口'}，"
              f"scope.md {'已声明 non-shareable-only（A-CL1-01）' if nonshareable else '未声明'}）"
              f"与 SoC 级 smoke（{'已进门禁' if soc_in_gate else 'cluster 级 TB 存在但未进 `utils/regress.sh` 门禁'}）")
    rows.append({"ms": "M4",
                 "pass": m4_verdict == "PASS",
                 "verdict": m4_verdict,
                 "gap": m4_gap,
                 "why": (f"①rtl/cluster {'存在' if c1_ok else '不存在'}"
                         f"{'（' + ', '.join(cluster_files) + '）' if cluster_files else ''}；"
                         f"②多核/总线用例 {'PASS' if c2_ok else '未全绿'}："
                         + "；".join(f"`{c}`={v}（{e}）" for c, v, e in mc_rows) + mc_note +
                         f"；③{c3_detail}"),
                 "crit": MILESTONE_CRITERIA["M4"]})
    return rows


# ---------------------------------------------------------------------------
# 报告渲染
# ---------------------------------------------------------------------------
def tbl(head: list[str], rows: list[list[object]]) -> str:
    out = ["| " + " | ".join(head) + " |", "|" + "|".join(["---"] * len(head)) + "|"]
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    return "\n".join(out)


def render(*, root: Path, logs: Path, lint: Lint, clint: CommercialLint,
           reg: dict[str, Regress], reg_valid: dict[str, Regress],
           reg_merged: dict[str, dict[str, tuple]] | None = None,
           off: dict[str, Official], cov: Coverage, units: list[UnitTb],
           dev: Deviations, commit: str,
           all_cases: set[str] | None = None,
           src: dict[str, str] | None = None) -> str:
    now = datetime.now(BJT)
    L: list[str] = []
    A = L.append

    A(f"# OPENPIF 验证报告 {now:%Y-%m-%d}")
    A("")
    A("> 本文件由 `utils/report.sh` 从运行日志**机器生成**，请勿手改；所有数字都附"
      "「读自」路径，可逐条回查。")
    A("")
    # ---- 数据来源树（MUST：读者要能判断这份报告描述的是哪棵树）----
    if src:
        A("### 数据来源树")
        A("")
        A(f"- `logs` = `{src.get('logs', '?')}`")
        A(f"- 树根 = `{src.get('tree', '?')}`，`HEAD` = `{src.get('rev', '?')}`")
        A(f"- `rtl_fp` = `{src.get('rtl_fp', 'n/a')}`"
          "（规范口径 = `plan/ongoing/synth_gate.md §3.1`，经 `utils/rtl_fp.sh`）")
        if src.get("rev_ref") and src.get("rev_ref") != "HEAD":
            A(f"- `rev_ref` = `{src['rev_ref']}`（`--gate` 的判定基准：陈旧判定用该提交时间，"
              f"并要求 `rtl_fp(树 HEAD {src.get('rev', '?')}) == rtl_fp({src['rev_ref']})`）")
        if src.get("rtl_fp_tree") not in (None, "n/a", src.get("rtl_fp")):
            A(f"- ⚠ 树 HEAD 的 `rtl_fp` = `{src.get('rtl_fp_tree')}`，与 `--rev` 的"
              f" `{src.get('rtl_fp')}` **不相等**")
        if src.get("rtl_fp", "n/a") == "n/a":
            A("  - ⚠ 该树没有 `utils/rtl_fp.sh` 且无 git HEAD ⇒ **指纹不可验证，不得作为签核报告**")
        A("")
    A("## 0. 结论速览")
    A("")
    ms = derive_milestones(reg_valid, off, cov, root, all_cases, reg_merged)
    passed = [m["ms"] for m in ms if m["pass"]]
    current = "无（M1 未过）"
    for m in ms:  # 逐级：必须连续通过
        if m["pass"]:
            current = f"已过 {m['ms']}"
        else:
            break
    else:
        current = f"已过 {ms[-1]['ms']}"
    if not passed:
        current = "无已过里程碑"
    nxt = next((m for m in ms if not m["pass"]), None)
    A(f"- **当前进度**：{current}")
    if nxt:
        nv = nxt.get("verdict", "PASS" if nxt["pass"] else "FAIL")
        A(f"- **下一 gate**：{nxt['ms']} = **{nv}** —— {nxt.get('gap', nxt['why'])}")
    else:
        A("- **下一 gate**：无（M1–M4 全过）")
    A("- **lint**：Verilator " + ("日志缺失" if lint.log is None
                                 else f"warnings={lint.warnings} errors={lint.errors}"))
    def _reg_summary(kind: str) -> str:
        """§0 只报「全量有效 run」；更新的单例/半成品 run 另作一句标注，不参与 gate。"""
        rv = reg_valid.get(kind)
        r = reg.get(kind)
        if rv is not None:
            s = f"{rv.total}（`{rv.stamp}`）"
            if r is not None and r.stamp != rv.stamp:
                s += f"；另有更新的**非全量**运行 `{r.stamp}` = {r.total}（不入 gate）"
            return s
        if r is not None:
            return f"{r.total}（`{r.stamp}`，**非全量运行**，不入 gate）"
        return "缺失"

    A("- **directed 回归（全量有效 run）**：" + _reg_summary("verilator") + "（Verilator）"
      + "；" + _reg_summary("vcs") + "（VCS）")
    if all_cases:
        pend = sorted(set(all_cases) - set(reg_merged.get("verilator", {})) ) \
            if reg_merged is not None else []
        if pend:
            A(f"- ⚠ **尚无任何 Verilator 运行的用例目录**（{len(pend)} 个，未纳入任何 gate）："
              + "、".join(f"`{c}`" for c in pend))
    A(f"- **official TB**：{len(off.get('default').rows) if off.get('default') else 0} 例（三口径见 §3）")
    if cov.dash is None:
        A("- **覆盖率**：日志缺失（`logs/cov/vcs/urgReport/dashboard.txt`）")
    else:
        def _ok(v, tgt) -> str:
            try:
                return "达标" if float(v) >= tgt else "**未达标**"
            except (TypeError, ValueError):
                return "缺失"
        lw = cov.envkv.get("LINE_PCT_WAIVED", "缺失")
        br = cov.metrics.get("branch", "n/a")
        tg = cov.metrics.get("toggle", "n/a")
        A(f"- **覆盖率**：line(waived) {lw}%（{_ok(lw, COVERAGE_LINE_TARGET)}，目标 ≥{COVERAGE_LINE_TARGET}）/"
          f"branch {br}%（{_ok(br, COVERAGE_BRANCH_TARGET)}，目标 ≥{COVERAGE_BRANCH_TARGET}）/"
          f"toggle {tg}%（{_ok(tg, COVERAGE_TOGGLE_TARGET)}，目标 ≥{COVERAGE_TOGGLE_TARGET}）")
        if cov.envkv.get("REUSE", "0") not in ("0", "", None):
            A("- ⚠ **覆盖率数据是 `--reuse` 复用产物**（未重新仿真，RTL 指纹不可验证），"
              "上述三项**暂不判**；见 §4 的提示。")
    A("")
    A("## 1. lint 汇总")
    A("")
    A("### 1.1 本机 Verilator（`utils/rtl_lint.sh`）")
    A("")
    if lint.log:
        A(tbl(["项", "值", "读自"],
              [["verilator", lint.ver or "?", f"[{rel(lint.log)}]({rel(lint.log)})"],
               ["files / top", f"{lint.files if lint.files is not None else '—'} / {lint.top or '—'}", "同上"],
               ["warnings", lint.warnings, "同上"],
               ["errors", lint.errors, "同上"]]))
        if lint.rules:
            A("")
            A("告警规则分布（0/0 时为空）：")
            A("")
            A(tbl(["规则", "次数"], [[r, n] for r, n in lint.rules]))
        A("")
        A(f"复现：`bash utils/rtl_lint.sh --path rtl`（日志 `{rel(lint.log)}`）")
    else:
        A("**缺失**：`logs/lint/rtl_lint_*.log` 不存在（原因：尚未跑 `utils/rtl_lint.sh`）。")
    A("")
    A("### 1.2 商用 lint（VC Static / SpyGlass）")
    A("")
    if clint.waiver_json:
        A(f"- waiver 台账：`{rel(clint.waiver_json)}` 共 **{clint.waivers_total}** 条"
          f"（按引擎：{', '.join(f'{k}={v}' for k, v in sorted(clint.waivers_by_engine.items()))}）；"
          "人读版 `[plan/ongoing/commercial_lint_waivers.md](plan/ongoing/commercial_lint_waivers.md)`。")
    if clint.runs:
        A("")
        A(tbl(["stamp", "引擎", "未豁免(error+warn)", "waiver 命中"], [list(r) for r in clint.runs]))
        A("")
        A("复现：`bash utils/run_commercial_lint.sh`（VC Static）/ 加 `--engine spyglass`")
    else:
        A("- **缺失**：`logs/commercial_lint/**` 不存在（原因：本机尚未跑 "
          "`utils/run_commercial_lint.sh`；该脚本在远端节点上跑两引擎）。")
    A("")
    A("## 2. directed 回归矩阵")
    A("")
    for kind in ("verilator", "vcs"):
        r = reg.get(kind)
        A(f"### 2.{1 if kind == 'verilator' else 2} {kind}")
        A("")
        if r is None:
            A(f"**缺失**：`logs/regress/regress_*/regress.md`（{kind}）不存在。")
            A("")
            continue
        A(f"- 合计：**{r.total}**；stamp：`{r.stamp}`；仿真器：{r.sim}；并行度：{r.jobs or '?'}")
        rv = reg_valid.get(kind)
        if rv is not None and rv.stamp != r.stamp:
            A(f"- 判里程碑用**全量有效 run** `{rv.stamp}`（{rv.total}，"
              f"`[{rel(rv.md)}]({rel(rv.md)})`）；本节展示的是更新的单例/半成品运行。")
        mk = (reg_merged or {}).get(kind) or {}
        if mk:
            n_pass = sum(1 for v in mk.values() if v[2] == "PASS")
            filled = sorted(c for c, v in mk.items() if v[6])
            line = (f"- **跨 run 合并视图**（每例按其最新一次有结论的 run，环境类 NOT-BUILT "
                    f"可由更早的 PASS 补齐）：**{n_pass}/{len(mk)} PASS**")
            if filled:
                line += (f"；其中 **{len(filled)}** 例由后续重跑补齐"
                         f"（**不是**用例失败）：{', '.join(filled)}")
            if all_cases and set(mk) >= all_cases:
                line += f"；已覆盖当前全部 {len(all_cases)} 个用例目录"
            A(line)
        verdicts = {(c): case_verdict(st, cyc, sig) for c, _m, st, cyc, sig in r.rows}
        n_nb = sum(1 for v in verdicts.values() if v == "NOT-BUILT")
        n_fail = sum(1 for v in verdicts.values() if v == "FAIL")
        n_to = sum(1 for v in verdicts.values() if v == "TIMEOUT")
        if n_to:
            A(f"- ⚠ **TIMEOUT/未收尾 {n_to} 例**（真跑了但没写出 signature ⇒ 看门狗/挂死，"
              f"**算失败**）：{', '.join(c for c, v in verdicts.items() if v == 'TIMEOUT')}")
            n_fail += n_to
        if n_nb:
            A(f"- ⚠ **NOT-BUILT {n_nb} 例**（构建失败/没跑起来，**不计入 FAIL**）："
              f"{', '.join(c for c, v in verdicts.items() if v == 'NOT-BUILT')}；"
              f"逐例原因见 §2.3，判里程碑不用本次（见 §6）。")
        if n_fail:
            A(f"- FAIL（实跑，含 TIMEOUT/未收尾）："
              f"{', '.join(c for c, v in verdicts.items() if v in ('FAIL', 'TIMEOUT'))}")
        if n_nb == 0 and n_fail == 0:
            A("- 全部用例均实跑且通过。")
        A(f"- 读自：`[{rel(r.md)}]({rel(r.md)})`")
        if r.repro:
            A(f"- 复现：`{r.repro}`")
        A("")
        A(tbl(["case", "milestone", "verdict", "result", "cycles", "signature"],
              [[c, cms, verdicts[c], st, cyc, sig] for c, cms, st, cyc, sig in r.rows]))
        A("")
        # 未构建用例清单（本 stamp）
        nb = [(c, cms, cyc) for c, cms, st, cyc, sig in r.rows
              if verdicts[c] == "NOT-BUILT"]
        if nb:
            A(f"#### {kind} 本 stamp 未构建用例（NOT-BUILT）")
            A("")
            rows_nb: list[list[object]] = []
            for c, cms, _cyc in nb:
                log = r.dir / f"{c}.log" if r.dir else None
                rows_nb.append([c, cms, f"[{rel(log)}]({rel(log)})" if log else "—",
                                case_build_reason(log)])
            A(tbl(["case", "milestone", "逐例日志", "原因（日志首条错误）"], rows_nb))
            A("")
    A("### 2.3 单元 TB（**SKIP 不计入任何 PASS 统计**）")
    A("")
    if not units:
        A("**缺失**：`logs/sim/*/run.log`、`logs/unit/*/run.log` 均不存在。")
        A("")
    else:
        n_pass = sum(1 for u in units if u.verdict == "PASS")
        n_fail = sum(1 for u in units if u.verdict == "FAIL")
        n_skip = sum(1 for u in units if u.verdict == "SKIP")
        A(f"- 合计：**PASS {n_pass} / FAIL {n_fail} / SKIP {n_skip}**"
          f"（共 {len(units)} 个，SKIP 不参与 PASS 计数）")
        A("")
        A(tbl(["单元 TB", "verdict", "detail", "读自"],
              [[u.name, u.verdict, u.detail or "—", f"[{rel(u.log)}]({rel(u.log)})"]
               for u in units]))
        A("")
        skips = [u for u in units if u.verdict == "SKIP"]
        if skips:
            A("#### 2.3.1 SKIP 清单（与 NOT-BUILT 并列，不计 PASS）")
            A("")
            A(tbl(["单元 TB", "原因（日志原文/无 RESULT 行）", "读自"],
                  [[u.name, u.detail or "—", f"[{rel(u.log)}]({rel(u.log)})"]
                   for u in skips]))
            A("")
            A("> `verification/tb/unit/run_lsu_pma_unit.sh` 在 Verilator 下不收敛时按约定打印 "
              "`RESULT ... SKIP wait_idle_added_but_not_converging_local`（退出码 77 口径），"
              "A-146/A-149/A-150 的主证据改用 `m3_mem`/`m3_fault`/`m3_pmp_napot_full` 与 "
              "harness/VCS 的 `[mmio]` 日志。")
            A("")

    A("## 3. official TB 矩阵（三口径对照）")
    A("")
    meta = None
    for cand in (logs / "vendor_tb" / "summary_xuantie.txt.meta",
                 logs / "vendor_tb" / "summary.txt.meta",
                 logs / "vendor_tb" / "summary.tsv.meta"):
        if cand.is_file():
            meta = cand
            break
    if meta is not None:
        kv: dict[str, str] = {}
        for line in (read_text(meta) or "").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                kv[k.strip()] = v.strip()
        if kv:
            A("**计量树**（读自 `" + rel(meta) + "`，由 `utils/run_vendor_tb.sh` 写出）：")
            A("")
            A(tbl(["项", "值"], [[k, v] for k, v in kv.items()]))
            A("")
    if not off:
        A("**缺失**：`logs/vendor_tb/summary*.tsv|txt` 不存在（原因：尚未跑 "
          "`utils/run_vendor_tb.sh`）。")
        A("")
    else:
        base = off.get("default")
        cases: set[str] = set()
        if base:
            cases.update(r[0] for r in base.rows)
        for o in off.values():
            cases.update(r[0] for r in o.rows)
        cases_sorted = sorted(cases)
        matrix: list[list[object]] = []
        for c in cases_sorted:
            row: list[object] = [c]
            for k in ("default", "D_on", "xuantie"):
                o = off.get(k)
                st = ""
                if o:
                    hit = [r for r in o.rows if r[0] == c]
                    st = hit[0][1] if hit else "—"
                row.append(st)
            matrix.append(row)
        A(tbl(["case"] + [f"{k}\n({OFFICIAL_COL_LABEL.get(k, '?')})"
                          for k in ("default", "D_on", "xuantie")], matrix))
        A("")
        for k, o in off.items():
            A(f"- `{k}`：读自 `[{rel(o.path)}]({rel(o.path)})`，{len(o.rows)} 例")
        A("")
        A("复现：`bash utils/run_vendor_tb.sh --all`（详见 `plan/ongoing/vendor_tb.md`）")
        A("")
        # 失败用例的日志注记（原文照抄 summary.tsv 的 note 列，不做归因加工）
        base = off.get("default")
        notes = [(c, n) for c, st, _cyc, n in (base.rows if base else []) if st != "PASS" and n]
        A("> **M2 判据列（A-151）**：official `ISA_*` 按「任一已执行工具链列 PASS 即算 PASS」。"
          "`BLOCKED` = 该列工具链缺助记符（xpack 没有 厂商 A 助记符），不是功能失败；"
          "签核口径为 厂商 A V2.8.1 列。")
        A("")
        if notes:
            A("#### 3.1 失败用例的日志注记（`summary.tsv` 原文，未加工）")
            A("")
            A(tbl(["case", "note"], [list(x) for x in notes]))
            A("")
            A(f"读自 `[{rel(base.path)}]({rel(base.path)})`。归因（哪一处 RTL/模型缺口）"
              "由对应 owner 的文档/issue 记录，本报告只搬运日志原文。")
            A("")
    A("## 4. 覆盖率（URG / VCS `-cm`）")
    A("")
    reuse = cov.envkv.get("REUSE", "0") not in ("0", "", None)
    if cov.dash and reuse:
        A("> ⚠ **本覆盖率来自 `--reuse` 复用产物**（`summary*.env` 的 `REUSE=1`、"
          "`URG_JOB=(reuse)`、`CASES=0`）：**没有重新仿真/合并，RTL 指纹不可验证**。"
          "下面三项门禁只作参考，**不作为本轮结论**；正式判定要等一次真正跑完全量的覆盖率。")
        A("")
    if cov.dash:
        A(tbl(["指标", "值（%）", "读自"],
              [[k, v, f"[{rel(cov.dash)}]({rel(cov.dash)})"]
               for k, v in sorted(cov.metrics.items())]))
        A("")
        # 三项门禁（line 用 waiver 后口径 = D-24；branch/toggle 用 URG 原始口径）
        line_waived = cov.envkv.get("LINE_PCT_WAIVED")
        gate_rows = []
        gaps = []
        for label, val, tgt, src in (
                ("line（waiver 后，D-24）", line_waived, COVERAGE_LINE_TARGET, "summary.env"),
                ("branch", cov.metrics.get("branch"), COVERAGE_BRANCH_TARGET, "URG dashboard"),
                ("toggle", cov.metrics.get("toggle"), COVERAGE_TOGGLE_TARGET, "URG dashboard")):
            try:
                v = float(val) if val is not None else None
            except (TypeError, ValueError):
                v = None
            if v is None:
                gate_rows.append([label, "缺失", f"≥{tgt}", "未知", src])
                gaps.append(f"{label} 无数据")
                continue
            ok = v >= tgt
            gate_rows.append([label, f"{v}", f"≥{tgt}", "达标" if ok else "**未达标**", src])
            if not ok:
                gaps.append(f"{label} {v}% < {tgt}%")
        A("**覆盖率门禁（三项分开判）**")
        A("")
        A(tbl(["指标", "值", "目标", "结论", "口径来源"], gate_rows))
        A("")
        if gaps:
            A(f"- **未达标 gate 缺口**：{'；'.join(gaps)}。branch/toggle 的最终结论以 "
              "`plan/ongoing/coverage.md §8.1` 本轮重测数字为准（本报告只搬运 `logs/cov/vcs/**`）。")
        else:
            A("- 三项均达标（line 用 waiver 后口径；branch/toggle 用 URG 原始口径）。")
        A("")
        if cov.envkv:
            keys = ["LINE_PCT", "LINE_PCT_WAIVED", "LINE_COVERED_WAIVED", "LINE_TOTAL_WAIVED",
                    "WAIVER_LINES_APPROVED", "UNCOVERED_LINES", "UNCOVERED_POINTS_WAIVED"]
            A(tbl(["summary.env 键", "值"],
                  [[k, cov.envkv.get(k, "—")] for k in keys]))
            A("")
            A(f"读自 `[{rel(cov.env)}]({rel(cov.env)})`。")
        if cov.uncovered is not None:
            A(f"- 未覆盖行清单：`[{rel(cov.uncovered)}]({rel(cov.uncovered)})`"
              f"（{cov.uncovered_rows} 行，D-24 已逐条批准见 §5）")
        A("")
        A("复现：`bash utils/rtl_cov_vcs.sh`（远端节点 VCS `-cm` + URG 合并）")
    else:
        A("**缺失**：`logs/cov/vcs/urgReport/dashboard.txt` 不存在"
          "（原因：尚未跑 `utils/rtl_cov_vcs.sh`）。")
    A("")
    A("## 4.5 综合（DC，可综合性判据）")
    A("")
    synth = collect_synth(logs)
    if synth:
        A(tbl(["top", "filelist", "errors", "netlist", "读出"],
              [[r.get("top", "?"), r.get("filelist", "?"), r.get("errors", "?"),
                (f"{r.get('netlist_bytes','?')} B" if r.get("netlist_path") else "**无**"),
                f"`{r['_src']}`"] for r in synth[:12]]))
        A("")
        tops_ok = {r.get("top") for r in synth
                   if r.get("errors") == "0" and r.get("netlist_path")}
        need = {"openpif_core", "openpif_cluster"}
        missing = sorted(need - tops_ok)
        if missing:
            A(f"**未达标**：还缺 {', '.join(f'`{m}`' for m in missing)} 的 0-error 出网表记录"
              "（AGENTS.md DoD-1 要求两层 top 都过）。")
        else:
            A("**达标**：`openpif_core` 与 `openpif_cluster` 均有 0-error 出网表记录（AGENTS.md DoD-1）。")
        A("")
        A("读自 `logs/synth/*/summary.tsv`；判据与复跑命令见 "
          "[plan/ongoing/synth_gate.md](plan/ongoing/synth_gate.md)。")
    else:
        A("**缺失**：`logs/synth/*/summary.tsv` 不存在（原因：尚未跑 DC 综合门禁，"
          "见 `plan/ongoing/synth_gate.md`）。可综合性**未判定**，不得以 lint 代替。")
    A("")
    A("## 5. 偏差与未覆盖项")
    A("")
    A("### 5.1 覆盖率 waiver 台账")
    A("")
    if dev.waiver_tsv:
        A(tbl(["status", "行数"], [[k, v] for k, v in sorted(dev.waiver_by_status.items())]))
        A("")
        A(f"读自 `[{rel(dev.waiver_tsv)}]({rel(dev.waiver_tsv)})`；说明见 "
          "`[plan/ongoing/coverage_waivers.md](plan/ongoing/coverage_waivers.md)`。")
    else:
        A("**缺失**：`plan/ongoing/coverage_waivers.tsv` 不存在。")
    A("")
    A("### 5.2 out-of-scope（`spec/ip/scope.md` §3）")
    A("")
    if dev.scope_rows:
        A(tbl(["项", "理由"], [list(r) for r in dev.scope_rows]))
        A("")
        A(f"读自 `[{rel(dev.scope)}]({rel(dev.scope)})`。")
    else:
        A("**缺失**：`spec/ip/scope.md` §3 表未解析到。")
    A("")
    A("### 5.3 假设中标记「未验证 / UNKNOWN」的条目")
    A("")
    if dev.assumptions:
        A(f"- `spec/design/assumptions.md` 共 **{dev.assumption_count}** 条假设"
          f"（读自 `[{rel(dev.assumptions)}]({rel(dev.assumptions)})`）。")
        if dev.unverified:
            A("")
            A(tbl(["含「未验证/待验证/UNKNOWN」的行首列"],
                  [[x] for x in dev.unverified[:40]]))
            if len(dev.unverified) > 40:
                A("")
                A(f"（其余 {len(dev.unverified) - 40} 条见原文件。）")
        else:
            A("- 未检索到含「未验证/待验证/UNKNOWN」的假设行。")
    else:
        A("**缺失**：`spec/design/assumptions.md` 不存在。")
    A("")
    A("### 5.4 已知验证缺口（机器比对仓库事实；每条给出「登记来源 file:line」与谓词结果）")
    A("")
    gaps = collect_known_gaps(root, units)
    A(tbl(["#", "缺口（登记原句/来源）", "谓词检查", "命中位置", "影响与处置"],
          [[g["id"], g["claim"], g["check"], f"`{g['found_at']}`", g["impact"]] for g in gaps]))
    A("")
    A("> 这一节只做「仓库里是否已登记该缺口 + 当前事实是否一致」的比对；缺口是否可接受由 "
      "`spec/ip/scope.md` 的 out-of-scope 表（§5.2）与 `assumptions.md`（§5.3）裁定。")
    A("")
    A("## 6. 里程碑阶梯（从上面的矩阵**推导**，判据硬编码自 AGENTS.md）")
    A("")
    A(tbl(["里程碑", "判据（AGENTS.md）", "本报告推导", "结论"],
          [[m["ms"], m["crit"], m["why"],
            m.get("verdict", "PASS" if m["pass"] else "FAIL")] for m in ms]))
    A("")
    vr = reg_valid.get("verilator")
    vc = reg_valid.get("vcs")
    A("> 推导口径：M1←M1 定向用例；M2←M1+M2 定向 + official `ISA_*`；"
      f"M3←M1..M3 定向 + 覆盖率 line(waived)≥{COVERAGE_LINE_TARGET}%；"
      "M4←M3 + `rtl/cluster` 存在 + official 多核/总线用例。"
      "**定向门槛 = Verilator 与 VCS 两列都达标**（两列各自独立取最新有效全量 run，"
      "任一侧缺口在上表 `why` 里点名是哪一列；某列无运行记录时不参与判定）。"
      "official `ISA_*` 的列口径见 A-151（任一已执行工具链列 PASS 即 PASS；"
      "`BLOCKED` = 该列工具链缺助记符）。")
    A(">")
    def _onedesc(rv, label: str) -> str:
        return (f"{label} `[{rel(rv.md)}]({rel(rv.md)})`（stamp `{rv.stamp}`，最新一次"
                "**覆盖全部用例目录且无 NOT-BUILT** 的完整运行）") if rv else \
               f"{label} **无单次全量有效运行** ⇒ 回退到 §2 的**跨 run 合并视图**"

    A("> 判定所用回归：" + _onedesc(vr, "Verilator")
      + "；" + (_onedesc(vc, "VCS") if vc or reg.get("vcs") else "VCS 列：**NOT EVALUATED**（本轮无运行记录，该列不参与判定）")
      + "。缺用例时该里程碑如实判 FAIL。")
    A("")
    A("## 7. 复现命令（逐节）")
    A("")
    A("```bash")
    A("# 1) lint")
    A("bash utils/rtl_lint.sh --path rtl")
    A("bash utils/run_commercial_lint.sh            # 远端节点，VC Static")
    A("bash utils/run_commercial_lint.sh --engine spyglass")
    A("# 2) directed 回归")
    A("bash utils/regress.sh --jobs 2                          # Verilator")
    A("bash utils/regress.sh --sim vcs --case m1_boot --case m3_mem")
    A("# 3) official TB")
    A("bash utils/run_vendor_tb.sh --all")
    A("# 4) 覆盖率")
    A("bash utils/rtl_cov_vcs.sh")
    A("# 4.5) 综合门禁（可综合性判据，远端节点）")
    A("PD_PROJECT=openpif bash .omp/skills/rtl2syn-dc/scripts/submit_dc.sh --mode full")
    A("# 5) 本报告")
    A("bash utils/report.sh")
    A("```")
    A("")
    A("---")
    A("")
    A(f"- commit: `{commit}`")
    A(f"- 生成时间：{now:%Y-%m-%d %H:%M:%S %Z}（北京时间）")
    A(f"- 仓库根：`{rel(root)}`；日志根：`{rel(logs)}`")
    A("- 生成命令：`bash utils/report.sh`（内部 `uv run python utils/report.py`）")
    A("")
    return "\n".join(L)


def git_commit(root: Path) -> str:
    try:
        return subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown（git 不可用）"


def _read_env(path: Path) -> dict[str, str]:
    """`KEY=VALUE` 形式的 .env 读成 dict（与 Coverage.envkv 同口径）。"""
    out: dict[str, str] = {}
    txt = read_text(path) if path.is_file() else None
    if not txt:
        return out
    for line in txt.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out[k.strip()] = v.strip().strip('"').strip("'")
    return out


def _tree_of_logs(logs: Path) -> Path:
    """`<tree>/logs` ⇒ `<tree>`；日志不在 `<x>/logs` 形态时退回其父目录。"""
    return logs.parent if logs.name == "logs" else logs.parent


def _git(tree: Path, *argv: str, timeout: int = 30) -> str:
    """在 `tree` 里跑 git，返回 stdout（失败返回空串）。"""
    import subprocess
    try:
        r = subprocess.run(["git", "-C", str(tree), *argv],
                           capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def _tree_head_rev(tree: Path) -> str:
    return _git(tree, "rev-parse", "--short", "HEAD")


def _rtl_fp(tree: Path, script_root: Path, rev: str) -> str:
    """`rtl_fp`（口径 = synth_gate.md §3.1，经 `utils/rtl_fp.sh <rev>`）；失败返回 "n/a"。

    优先用**该树自己**的脚本（脚本与树同版本），否则退回本仓脚本（worktree 共享对象库）。
    """
    import subprocess
    for script in (tree / "utils" / "rtl_fp.sh", script_root / "utils" / "rtl_fp.sh"):
        if not script.is_file():
            continue
        try:
            r = subprocess.run(["bash", str(script), rev],
                               capture_output=True, text=True, timeout=300, cwd=str(tree))
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip().splitlines()[-1]
        except Exception:
            continue
    return "n/a"


def _rtl_dirty(tree: Path) -> bool:
    """该树 `rtl/` 是否有未提交改动（签核不允许）。"""
    return bool(_git(tree, "status", "--porcelain", "--", "rtl"))


def _rev_time(tree: Path, rev: str = "HEAD"):
    """`rev` 指向的**提交**时间（UTC datetime）；取不到返回 None。

    注意：签核基准应是**tag 的提交时间**，不是当前 HEAD —— 否则「跑完回归后补的
    doc commit」会让所有 stamp 看起来都「早于 HEAD」，造成假阳性（2026-11-14 修正）。
    """
    import sys as _sys
    from datetime import datetime as _dt, timezone as _tz
    iso = _git(tree, "log", "-1", "--format=%cI", rev)
    if not iso:
        return None
    try:
        return _dt.fromisoformat(iso).astimezone(_tz.utc)
    except Exception:
        print(f"report: 警告：无法解析 {rev} 的提交时间（{iso!r}）", file=_sys.stderr)
        return None


def _stamp_time(stamp: str):
    """`regress_<YYYYmmddTHHMMSSZ>` 的 stamp ⇒ UTC datetime；解析失败返回 None。"""
    from datetime import datetime as _dt, timezone as _tz
    try:
        return _dt.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=_tz.utc)
    except Exception:
        return None


def _mtime_utc(p: Path):
    from datetime import datetime as _dt, timezone as _tz
    try:
        return _dt.fromtimestamp(p.stat().st_mtime, tz=_tz.utc)
    except Exception:
        return None


def gate_checks(*, reg_valid: dict, reg: dict, off: dict, cov, logs: Path,
                all_cases: set[str], args, root: Path | None = None,
                src: dict | None = None) -> tuple[list[str], list[str]]:
    """发布闸门：返回 (failures, ok_lines)。任一 failure ⇒ 调用方不写报告并 exit 3。

    判定基准 = `--rev`（默认 HEAD）指向的**提交**及其 `rtl_fp`：
      · 指纹相等断言（最强）：`rtl_fp(logs 树) == rtl_fp(--rev)` ⇒ 证据树 ≡ 声明树；
      · 时间陈旧判定：stamp / 文件 mtime 不得早于 `--rev` 的**提交时间**（不是 HEAD 时间，
        否则「跑完回归后补的 doc commit」会造成假阳性）。
    """
    fails: list[str] = []
    ok: list[str] = []
    tree = _tree_of_logs(logs)
    rev_ref = getattr(args, "rev", "HEAD") or "HEAD"
    base_t = _rev_time(tree, rev_ref)

    # (0) 指纹相等断言 + 脏树检查（不依赖时间戳，直接对应「报告描述哪份 RTL」）
    fp_rev = (src or {}).get("rtl_fp", "n/a")
    fp_tree = (src or {}).get("rtl_fp_tree", "n/a")
    if fp_rev != "n/a" and fp_tree != "n/a":
        if fp_rev != fp_tree:
            fails.append(f"树指纹不等：logs 树 {fp_tree}（HEAD={ (src or {}).get('rev', '?') }）"
                         f" != --rev {rev_ref} 的 {fp_rev} ⇒ 报告描述的 RTL 与声明不一致")
        else:
            ok.append(f"rtl_fp 相等：logs 树 == --rev {rev_ref} == {fp_rev} ✅")
    elif getattr(args, "gate", False):
        fails.append("rtl_fp 无法计算（缺 utils/rtl_fp.sh 或无 git HEAD）⇒ 指纹不可验证")
    if _rtl_dirty(tree):
        fails.append(f"logs 树（{tree}）的 `rtl/` 有未提交改动 ⇒ 指纹不对应任何提交，不得签核")

    # (1) vcs 回归：PASS 数 == 总例数 == --expect-cases
    rv = reg_valid.get("vcs") or reg.get("vcs")
    if rv is None:
        fails.append("regress(vcs)：未找到任何 `logs/regress/regress_*/regress.md`"
                     "（若该轮在别的树，请用 `--logs <tree>/logs`）")
    else:
        n_all = len(rv.rows)
        n_pass = sum(1 for row in rv.rows if row[2].upper() == "PASS")
        n_fail = n_all - n_pass
        where = str(rv.md.parent if rv.md else "?")
        detail = f"regress(vcs)：最新 stamp={rv.stamp} 共 {n_all} 例（PASS={n_pass} FAIL={n_fail}），读自 {where}"
        stale = ""
        st = _stamp_time(rv.stamp)
        head_t = base_t
        # @spec-why 2026-11-14：`--gate` 的唯一权威判据是**指纹相等**（`vcs_signoff.md §7`）。
        #   本段原先只看时间，会在「tag 晚于证据几分钟」时把同一棵树的证据判成 stale
        #   （实测：证据 22:27-22:29，tag 22:30 ⇒ 假 FAIL）。指纹相等即视为本轮。
        _fp_same = (fp_rev != "n/a" and fp_tree != "n/a" and fp_rev == fp_tree)
        if (not _fp_same) and st is not None and head_t is not None and st < head_t:
            stale = (f"stamp 早于 --rev {rev_ref} 的提交时间（{head_t:%Y%m%dT%H%M%SZ}）"
                     "⇒ 这轮证据不是该 rev 的轮次")
        if args.expect_stamp and rv.stamp != args.expect_stamp:
            stale = (stale + "；" if stale else "") + f"stamp != --expect-stamp {args.expect_stamp}"
        if stale:
            fails.append(detail + " ⇒ " + stale
                         + "（收官请 `--logs <最终交付树>/logs` 或 `--expect-stamp` 指定本轮）")
        elif n_all != args.expect_cases:
            fails.append(detail + f" ⇒ 例数 {n_all} != --expect-cases {args.expect_cases}"
                         "（该 stamp 可能不是本轮全量；收官请 `--logs <最终树>/logs`）")
        elif n_fail:
            fails.append(detail + f" ⇒ 有 {n_fail} 例非 PASS")
        else:
            ok.append(detail + f" == --expect-cases {args.expect_cases} ✅")

    # (2) official：PASS 数 == --expect-official
    o = off.get("default")
    if o is None:
        fails.append("official：未找到 `logs/vendor_tb/summary.tsv`")
    else:
        n_pass = sum(1 for row in o.rows if row[1].upper() == "PASS")
        detail = f"official：PASS={n_pass}/{len(o.rows)}，读自 {o.path}"
        mt = _mtime_utc(o.path) if o.path else None
        head_t2 = base_t
        # 同上：指纹相等时豁免时间判据
        _fp_same_off = (fp_rev != "n/a" and fp_tree != "n/a" and fp_rev == fp_tree)
        if (not _fp_same_off) and mt is not None and head_t2 is not None and mt < head_t2:
            fails.append(detail + f" ⇒ 文件 mtime {mt:%Y%m%dT%H%M%SZ} 早于 --rev {rev_ref} 的提交时间"
                                  f"（{head_t2:%Y%m%dT%H%M%SZ}）⇒ 不是该 rev 的轮次")
            n_pass = None
        if n_pass is not None and n_pass != args.expect_official:
            fails.append(detail + f" ⇒ PASS {n_pass} != --expect-official {args.expect_official}")
        elif n_pass is not None:
            ok.append(detail + f" == --expect-official {args.expect_official} ✅")

    # (3) 覆盖率：必须新鲜（REUSE 不为 1）且 line(waived) >= --expect-line
    reuse = cov.envkv.get("REUSE", "0")
    cases = cov.envkv.get("CASES", "")
    lw_raw = cov.envkv.get("LINE_PCT_WAIVED", "")
    if reuse not in ("0", "", None):
        fails.append(f"coverage：summary*.env 的 REUSE={reuse}（URG_JOB={cov.envkv.get('URG_JOB', '?')}，"
                     f"CASES={cases or '?'}）⇒ **复用产物，RTL 指纹不可验证**；"
                     "请用 `utils/rtl_cov_vcs.sh`（不加 --reuse）重跑")
    elif not lw_raw:
        fails.append("coverage：`logs/cov/vcs/summary*.env` 缺 LINE_PCT_WAIVED")
    else:
        try:
            lw = float(lw_raw)
        except ValueError:
            fails.append(f"coverage：LINE_PCT_WAIVED 非数值：{lw_raw!r}")
            lw = None
        if lw is not None:
            detail = f"coverage：line(waived)={lw:.2f}%（CASES={cases or '?'}，REUSE={reuse}）"
            # @spec-why 2026-11-14：用户把**验收判据 1** 重定义为「所有已知用例通过」，
            #   代码覆盖率/FCOV 降为报告「质量参考」节（见 plan/ongoing/fcov_plan.md 与
            #   spec/ip/scope.md 的口径）。因此 `--expect-line 0` 表示「只要求新鲜、不设数值门」，
            #   数值仍写进报告；非 0 时按原样判定。
            if args.expect_line and lw < args.expect_line:
                fails.append(detail + f" < --expect-line {args.expect_line:.1f}%")
            elif args.expect_line:
                ok.append(detail + f" >= --expect-line {args.expect_line:.1f}% ✅")
            else:
                ok.append(detail + "（新鲜；按用户口径为**质量参考**，不设数值门）")

    # (4) FCOV：存在才校验
    fcov = _read_env(logs / "cov" / "vcs" / "fcov_summary.env")
    if fcov:
        raw = fcov.get("FCOV_GROUP_PCT", "")
        try:
            pct = float(raw)
        except ValueError:
            fails.append(f"FCOV：fcov_summary.env 的 FCOV_GROUP_PCT 非数值：{raw!r}")
        else:
            detail = f"FCOV：group={pct:.2f}%"
            if pct < args.expect_fcov:
                fails.append(detail + f" < --expect-fcov {args.expect_fcov:.1f}%")
            else:
                ok.append(detail + f" >= --expect-fcov {args.expect_fcov:.1f}% ✅")
    return fails, ok


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", default=".", help="仓库根（默认 .）")
    ap.add_argument("--logs", default="logs",
                    help="日志根（默认 logs）。相对路径按 --root 解析；也可给绝对路径。"
                         "收官时用 `--logs wt/<最终树>/logs` 直接指向**最终交付树**的日志，"
                         "不要拷贝日志（拷贝会丢掉 stamp 与树指纹的对应关系）")
    ap.add_argument("--out-dir", default="reports/verification", help="输出目录")
    # ---- 发布闸门（默认关：日常调试仍要能出「带缺失标注」的报告）----
    ap.add_argument("--gate", action="store_true",
                    help="发布前数字校验：任一不符则**不写报告**并 exit 3")
    ap.add_argument("--expect-cases", type=int, default=78, help="--gate：vcs 回归必须的总例数（默认 78）")
    ap.add_argument("--expect-official", type=int, default=19, help="--gate：official 必须的 PASS 数（默认 19）")
    ap.add_argument("--expect-line", type=float, default=90.0, help="--gate：line(waived) 下限 %%（默认 90.0）")
    ap.add_argument("--expect-fcov", type=float, default=80.0,
                    help="--gate：若存在 fcov_summary.env，FCOV_GROUP_PCT 下限 %%（默认 80.0）")
    ap.add_argument("--expect-stamp", default="",
                    help="--gate：vcs 回归最新的 regress_<stamp> 必须等于该值（空 = 不校验具体 stamp）")
    ap.add_argument("--rev", default="HEAD",
                    help="--gate 的判定基准（tag/sha，默认 HEAD）：陈旧判定用该**提交时间**，"
                         "并与该 rev 的 rtl_fp 做相等断言。收官用 `--rev <最终交付tag>`，"
                         "这样跑完回归后补的 doc commit 不会造成假阳性")
    args = ap.parse_args(argv)

    root = Path(args.root).resolve()
    logs = (root / args.logs).resolve()
    if not root.is_dir():
        print(f"report: root 不存在：{root}", file=sys.stderr)
        return 2
    global REL
    REL = root
    if not logs.is_dir():
        print(f"report: 警告：日志目录不存在（{logs}），全部小节将标「缺失」", file=sys.stderr)

    lint = collect_lint(logs)
    clint = collect_commercial_lint(logs, root)
    # 用例目录口径与 utils/regress.sh 对齐：无 `<case>.hex` 的目录是 cfg/宏矩阵 runner（如 m5_dft_cfg），
    # 不参与 rtl_sim 回归，也就不该让「最近一次全量 run」被判成非全量。
    _dc = root / "testcases" / "directed"
    all_cases = {p.name for p in _dc.iterdir()
                 if p.is_dir() and (p / f"{p.name}.hex").is_file()} if _dc.is_dir() else set()
    reg, reg_valid, reg_merged = collect_regress(logs, all_cases)
    off = collect_official(logs)
    cov = collect_coverage(logs)
    units = collect_unit_tbs(logs)
    dev = collect_deviations(root)
    commit = git_commit(root)

    # ---- 数据来源树（报告头要写明）：logs 所属的树 + 该树的 §3.1 指纹 ----
    #   `rtl_fp`      = `--rev`（声明树）的指纹 —— 签核要证明的是「描述 tag 那一刻的 RTL」；
    #   `rtl_fp_tree` = logs 树 HEAD 的指纹 —— 闸门用它做「证据树 ≡ 声明树」的相等断言。
    tree = _tree_of_logs(logs)
    rev_ref = args.rev or "HEAD"
    rev = _tree_head_rev(tree)
    fp = _rtl_fp(tree, root, rev_ref)
    fp_tree = _rtl_fp(tree, root, rev) if rev else "n/a"
    src = {"logs": str(logs), "tree": str(tree), "rev": rev,
           "rtl_fp": fp, "rtl_fp_tree": fp_tree, "rev_ref": rev_ref}

    # ---- 发布闸门（默认关；`--gate` 时任一不符 ⇒ 不写报告、exit 3）----
    if args.gate:
        fails, oks = gate_checks(reg_valid=reg_valid, reg=reg, off=off, cov=cov,
                                 logs=logs, all_cases=all_cases, args=args,
                                 root=root, src=src)
        for line in oks:
            print(f"[report] gate ok  {line}", file=sys.stderr)
        if fails:
            for line in fails:
                print(f"[report] gate FAIL {line}", file=sys.stderr)
            print(f"[report] GATE FAIL（{len(fails)} 项）⇒ **未写报告**；"
                  f"数据来源树 = {tree}（rev={rev}, rtl_fp={fp}）", file=sys.stderr)
            return 3

    text = render(root=root, logs=logs, lint=lint, clint=clint, reg=reg,
                  reg_valid=reg_valid, reg_merged=reg_merged, off=off, cov=cov, units=units, dev=dev, commit=commit,
                  all_cases=all_cases, src=src)

    out_dir = root / args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)
    out = out_dir / f"report-{datetime.now(BJT):%Y%m%d}.md"
    out.write_text(text, encoding="utf-8")
    lint_s = "缺失" if lint.warnings is None else f"{lint.warnings}/{lint.errors}"
    rv = reg_valid.get("verilator") or reg.get("verilator")
    rc_ = reg_valid.get("vcs") or reg.get("vcs")

    # ---- 证据新鲜度（STALE）：报告里每条 regress 证据都要能看出「多久以前、例数够不够」
    # 动机：2026-11-14 出现「vl=72/72@昨天的 stamp」被当成当前证据展示（当时枚举已 77 例）。
    def _age_h(stamp: str) -> str:
        try:
            t = datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
        except Exception:
            return "?"
        h = (datetime.now(timezone.utc) - t).total_seconds() / 3600.0
        return f"{h:.1f}h"

    def _stale(r, label: str) -> str:
        if r is None:
            return f"{label}=n/a"
        n = len(r.rows)
        flags = []
        if n < len(all_cases):
            flags.append(f"例数{n}<枚举{len(all_cases)}")
        if _age_h(r.stamp) not in ("?",) and float(_age_h(r.stamp).rstrip("h")) > 24:
            flags.append(f"距今{_age_h(r.stamp)}")
        tag = "STALE " if flags else ""
        return f"{tag}{label}={r.total}@{r.stamp}" + (f"({';'.join(flags)})" if flags else "")

    print(f"[report] written {rel(out)} "
          f"(lint={lint_s}, "
          f"{_stale(rv, 'regress(vl)')}, "
          f"{_stale(rc_, 'regress(vcs)')}, "
          f"official={len(off.get('default').rows) if off.get('default') else 0} cases, "
          f"cov_line_waived={cov.envkv.get('LINE_PCT_WAIVED', 'n/a')}, "
          f"logs={logs}, rtl_fp({rev_ref})={fp}, rtl_fp(treeHEAD)={fp_tree})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
