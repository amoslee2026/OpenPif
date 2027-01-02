#!/usr/bin/env python3
"""
Traceability wrapper — project-owned adapter over upstream traceability tools.

上游实现（共享工具，只读，不修改）：
    xSkills/scripts/generate_traceability_matrix.py
    xSkills/scripts/validate_traceability.py

上游按上游约定布局读 `<root>/Spec/{arch_spec,impl_spec,test_plan}` 与 `<root>/src/`。
本项目布局是 `spec/ip/`、`spec/design/`、`rtl/`，故本 wrapper 建一个 tmp staging
root（`temp/trace-root/`，内含指向真实目录的相对符号链接）交给上游解析，自身不复制内容。

用法：
    uv run scripts/babel_traceability.py <phase|validate|merge|sdc> [--strict] [--require-phases a,b,c]
    phases: prd arch impl src test sdc

路径映射（staging root → 真实目录）：
    Spec/arch_spec/functional_specification.md → spec/ip/functional_specification.md
    Spec/impl_spec                             → spec/design/        (**/MAS.md)
    Spec/test_plan/test_cases_spec.md          → spec/ip/test_cases_spec.md
    src                                        → rtl/
"""

import csv
import importlib.util
import logging
import os
import re
import sys
from pathlib import Path

PROJECT_ROOT = Path(
    os.environ.get("TRACEABILITY_PROJECT_ROOT") or Path(__file__).resolve().parent.parent
)
TRACEABILITY_DIR = PROJECT_ROOT / "traceability"
STAGING_ROOT = PROJECT_ROOT / "temp" / "trace-root"
LANG = "verilog"

UPSTREAM_DIRS = [
    Path(os.environ["AGENT_TOOLS_TRACEABILITY_DIR"]) if os.environ.get("AGENT_TOOLS_TRACEABILITY_DIR") else None,
    Path(os.path.expanduser(os.environ.get("AGENT_TOOLS_DIR", "~/.local/share/agent-tools"))) / "xSkills" / "scripts",
    Path(os.path.expanduser(os.environ.get("AGENT_TOOLS_DIR", "~/.local/share/agent-tools"))) / "scripts",
]
UPSTREAM_DIRS = [d for d in UPSTREAM_DIRS if d is not None]

PHASES = ["prd", "arch", "impl", "src", "test", "sdc"]

# staging 内的相对链接：link → 相对 staging root 的目标
STAGING_LINKS = {
    "Spec/arch_spec/functional_specification.md": "spec/ip/functional_specification.md",
    "Spec/impl_spec": "spec/design",
    "Spec/test_plan/test_cases_spec.md": "spec/ip/test_cases_spec.md",
    "src": "rtl",
}

# prd 与 arch 读同一份功能规格（本项目把 PRD/ARCH 合并进 spec/ip），仅 CSV 名不同
PHASE_TO_PARSER = {
    "prd": ("parse_arch_spec", "requirements.prd.csv"),
    "arch": ("parse_arch_spec", "requirements.arch.csv"),
    "impl": ("parse_impl_spec", "requirements.impl.csv"),
    "src": ("scan_source_code", "requirements.src.csv"),
    "test": ("parse_test_plan", "requirements.test.csv"),
}


def _find_upstream(filename: str) -> Path | None:
    for d in UPSTREAM_DIRS:
        p = d / filename
        if p.is_file():
            return p
    return None


def _load_module(name: str, filename: str):
    path = _find_upstream(filename)
    if path is None:
        print(
            f"Error: upstream script not found: {filename}\n"
            f"  searched: {', '.join(str(d) for d in UPSTREAM_DIRS)}\n"
            f"  override with AGENT_TOOLS_TRACEABILITY_DIR",
            file=sys.stderr,
        )
        return None
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def ensure_traceability_dir() -> None:
    TRACEABILITY_DIR.mkdir(parents=True, exist_ok=True)


def build_staging_root() -> Path:
    """建 staging root：符号链接到真实目录；目标缺失时链接悬空，上游按 exists() 跳过。"""
    for link, target in STAGING_LINKS.items():
        link_path = STAGING_ROOT / link
        link_path.parent.mkdir(parents=True, exist_ok=True)
        # symlink 目标按 link 所在目录解析，故用相对 link 父目录的路径
        resolved = os.path.relpath(PROJECT_ROOT / target, link_path.parent)
        if link_path.is_symlink():
            if os.readlink(link_path) == resolved:
                continue
            link_path.unlink()
        elif link_path.exists():
            print(f"Warning: staging path exists and is not a symlink: {link_path}", file=sys.stderr)
            continue
        link_path.symlink_to(resolved)
    return STAGING_ROOT


def generate_phase_csv(phase: str) -> int:
    gen = _load_module("trace_generate", "generate_traceability_matrix.py")
    if gen is None:
        return 1

    parser_name, csv_name = PHASE_TO_PARSER[phase]
    parse = getattr(gen, parser_name)
    rows = parse(STAGING_ROOT, LANG) if parser_name == "scan_source_code" else parse(STAGING_ROOT)

    headers = {
        "parse_arch_spec": gen.ARCH_HEADERS,
        "parse_impl_spec": gen.IMPL_HEADERS,
        "parse_test_plan": gen.TEST_HEADERS,
        "scan_source_code": gen.SRC_HEADERS,
    }[parser_name]

    ensure_traceability_dir()
    out_csv = TRACEABILITY_DIR / csv_name
    gen.write_phase_csv(rows, headers, out_csv)
    print(f"OK: {out_csv} ({len(rows)} rows)")
    if phase == "prd" and not rows:
        print("  hint: prd 与 arch 同源（spec/ip/functional_specification.md）")
    return 0


def merge_phase_csvs(required: list[str] | None = None) -> int:
    gen = _load_module("trace_generate", "generate_traceability_matrix.py")
    if gen is None:
        return 1
    ensure_traceability_dir()
    try:
        merged = gen.merge_csvs(TRACEABILITY_DIR, required_phases=required)
    except FileNotFoundError as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
    print(f"OK: {TRACEABILITY_DIR / 'requirements_matrix.csv'} ({len(merged)} requirements)")
    return 0


def validate(strict: bool = False) -> int:
    val = _load_module("trace_validate", "validate_traceability.py")
    if val is None:
        return 1
    ensure_traceability_dir()
    matrix_path = TRACEABILITY_DIR / "requirements_matrix.csv"
    if not matrix_path.exists():
        print(f"Error: {matrix_path} missing; run phases then `merge` first", file=sys.stderr)
        return 1
    issues, exit_code = val.run_validation(matrix_path, STAGING_ROOT, LANG, strict)
    for i in sorted(issues, key=lambda x: (x.severity, x.category)):
        print(f"  [{i.severity:8s}] {i.category:16s} {i.message}")
    print(f"  total issues: {len(issues)} (exit {exit_code})")
    return exit_code


def generate_sdc_matrix() -> int:
    """扫描 designs/ 下 SDC 的 @requirement 标注（本地实现，不依赖上游）。"""
    ensure_traceability_dir()
    output_csv = TRACEABILITY_DIR / "requirements_matrix.sdc.csv"

    sdc_commands = [
        "create_clock", "set_input_delay", "set_output_delay",
        "set_false_path", "set_multicycle_path", "set_clock_groups",
        "set_max_delay", "set_min_delay", "set_clock_latency",
    ]

    rows = []
    designs_dir = PROJECT_ROOT / "designs"
    if not designs_dir.exists():
        print(f"Warning: designs directory not found: {designs_dir}")
        return 0

    for sdc_file in sorted(designs_dir.rglob("*.sdc")):
        lines = sdc_file.read_text(encoding="utf-8").splitlines()
        design_name = sdc_file.parent.parent.name

        for i, line in enumerate(lines):
            stripped = line.strip()
            if stripped.startswith("#") or not stripped:
                continue
            for cmd in sdc_commands:
                if cmd not in stripped:
                    continue
                context = "\n".join(lines[max(0, i - 5):i])
                req_match = re.findall(r"@requirement\s+([\w-]+(?:\s*,\s*[\w-]+)*)", context)
                spec_match = re.search(r"@spec_ref\s+(\S+)", context)
                req_ids: list[str] = []
                for m in req_match:
                    req_ids.extend([r.strip() for r in m.split(",")])
                rows.append({
                    "req_id": ";".join(req_ids) if req_ids else "UNANNOTATED",
                    "source_file": str(sdc_file.relative_to(PROJECT_ROOT)),
                    "source_line": i + 1,
                    "sdc_command": cmd,
                    "sdc_line": stripped[:120],
                    "spec_ref": spec_match.group(1) if spec_match else "",
                    "design": design_name,
                    "status": "implemented" if req_ids else "missing_annotation",
                })

    fieldnames = ["req_id", "source_file", "source_line", "sdc_command",
                  "sdc_line", "spec_ref", "design", "status"]
    with open(output_csv, "w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    annotated = sum(1 for r in rows if r["status"] == "implemented")
    total = len(rows)
    print(f"OK: {output_csv}")
    if total:
        print(f"  SDC commands: {total}, annotated: {annotated}, coverage: {annotated / total * 100:.1f}%")
    else:
        print("  no SDC commands found")
    return 0


def main() -> int:
    logging.basicConfig(level=logging.WARNING, format="%(levelname)s: %(message)s")

    if len(sys.argv) < 2:
        print("Usage: babel_traceability.py <phase|validate|merge|sdc> [--strict] [--require-phases a,b,c]")
        print(f"Phases: {PHASES}")
        return 1

    command = sys.argv[1]
    args = sys.argv[2:]
    build_staging_root()

    if command == "validate":
        return validate(strict="--strict" in args)
    if command == "merge":
        required = None
        if "--require-phases" in args:
            idx = args.index("--require-phases")
            if idx + 1 < len(args):
                required = [p.strip() for p in args[idx + 1].split(",") if p.strip()]
        return merge_phase_csvs(required)
    if command == "sdc":
        return generate_sdc_matrix()
    if command in PHASE_TO_PARSER:
        return generate_phase_csv(command)

    print(f"Error: Unknown command '{command}'")
    print(f"Valid commands: {PHASES} | validate | merge")
    return 1


if __name__ == "__main__":
    sys.exit(main())
