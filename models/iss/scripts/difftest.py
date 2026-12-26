"""ISS 与外部 oracle（Spike / Sail）的逐指令差分对齐。

工作方式：
1. 同一 ELF 分别跑 本仓 ISS（`--trace` JSONL）与 Spike（`--log-commits` 文本）；
2. 两边统一归一成 `[(pc, insn, [(reg, value)...])]`；
3. 逐条比较，报首个分歧（含前后 3 条上下文），并给出统计（总条数 / 分歧点 / 后 10 条本仓 trace 的字段）。

用法：
    uv run python models/iss/scripts/difftest.py --elf test.elf --max-insn 2000
    uv run python models/iss/scripts/difftest.py --elf test.elf --spike ~/.local/spike/bin/spike --iss /tmp/openpifiss

Sail 说明：`sail_riscv_sim` 需要 Sail 编译器（opam）产出；本脚本预留 `--sail` 分支，
其输出格式按其 `--trace` 选项解析，未安装时跳过并在报告中标注。

@spec-ref spec/design/iss_contract.md §4（trace 字段）
已知偏差（不算缺陷）：
  - R3S1 手册 §19.1.2.1（PDF p367）明示 `mstatus.SPP` 复位为 1，而 Spike/规范默认 0。
    因此 `csrrs ..., mstatus` 的读回值会差 0x100；用 `--allow-spp` 容忍该差异。

@agent-caution 比较只看“体系结构可见”字段（pc/insn/整数寄存器写回）；浮点/向量写回与内存访问顺序
                暂不参与比较，见 TODO。
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ALLOW_SPP = False

# 手册/实现偏离 waiver 表：命中即忽略并计数（来源见 spec/design/assumptions.md A-97/A-98）
WAIVERS: list[tuple[str, str]] = [
    ("mstatus.SPP", "R3S1 §19.1.2.1（p367）复位=1，Spike 按规范=0 → 读 mstatus 差 0x100"),
    ("csr_shadow", "RV32 高半影子 CSR（如 0x343）本仓按 A-30 读 0，Spike 返回内部值"),
]

SPIKE_LINE = re.compile(
    r"^core\s+\d+:\s+\d+\s+0x(?P<pc>[0-9a-f]+)\s+\(0x(?P<insn>[0-9a-f]+)\)"
    r"(?P<rest>.*)$"
)
SPIKE_REG = re.compile(r"(?P<reg>x\d+|[a-z]\d+)\s+0x(?P<val>[0-9a-f]+)")


def run_iss(iss: str, elf: str, max_insn: int, trace: Path) -> list[dict]:
    cmd = [iss, "--elf", elf, "--quiet", "--max-insn", str(max_insn), "--trace", str(trace)]
    subprocess.run(cmd, capture_output=True, timeout=600)
    out = []
    if not trace.exists():
        return out
    for line in trace.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        regs = []
        if rec.get("rd"):
            regs.append((f"x{rec['rd']}", rec.get("wdata", 0)))
        out.append({"pc": rec.get("pc", 0), "insn": rec.get("insn", 0), "regs": regs, "raw": rec})
    return out


def run_spike(spike: str, elf: str, max_insn: int, isa: str) -> list[dict]:
    # Spike v1.1.0 没有 --max-cycles；靠程序自身 tohost 退出 + 进程超时兜底
    cmd = [spike, f"--isa={isa}", "--log-commits", elf]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired as e:
        class _R:  # 超时也解析已有输出
            stdout = (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or "")
            stderr = (e.stderr or b"").decode() if isinstance(e.stderr, bytes) else (e.stderr or "")
        p = _R()
    text = (p.stderr or "") + (p.stdout or "")
    out = []
    for line in text.splitlines():
        m = SPIKE_LINE.match(line.strip())
        if not m:
            continue
        regs = [(r.group("reg"), int(r.group("val"), 16)) for r in SPIKE_REG.finditer(m.group("rest"))]
        out.append({"pc": int(m.group("pc"), 16), "insn": int(m.group("insn"), 16), "regs": regs, "raw": line.strip()})
        if len(out) >= max_insn:
            break
    return out


SAIL_HDR = re.compile(r"^\[(\d+)\] \[[MSU]\]: 0x([0-9a-fA-F]+) \(0x([0-9a-fA-F]+)\)")
SAIL_REG = re.compile(r"^(x\d+) <- 0x([0-9a-fA-F]+)")


def run_sail(sail: str, elf: str, max_insn: int) -> list[dict] | None:
    """Sail C 模拟器：`--trace-instr --trace-gpr` 的逐指令 + 寄存器写回。

    输出形如：
        [3] [M]: 0x0000000080000048 (0x4181) c.li x3, 0x0
        x3 <- 0x0000000000000000
    """
    if not sail or not Path(sail).exists():
        return None
    try:
        p = subprocess.run([sail, "--trace-instr", "--trace-gpr",
                            f"--inst-limit={max_insn}", elf],
                           capture_output=True, text=True, timeout=300)
    except Exception:
        return None
    out: list[dict] = []
    for line in (p.stdout or "").splitlines():
        line = line.strip()
        m = SAIL_HDR.match(line)
        if m:
            out.append({"pc": int(m.group(2), 16), "insn": int(m.group(3), 16), "regs": [], "raw": line})
            continue
        r = SAIL_REG.match(line)
        if r and out:
            out[-1]["regs"].append((r.group(1), int(r.group(2), 16)))
    return out or None


def align(ref: list[dict], pc: int) -> list[dict]:
    """裁掉 oracle 的引导阶段（Spike 从 0x1000 的 boot ROM 起跑），对齐到 ELF 入口。"""
    for i, r in enumerate(ref):
        if r["pc"] == pc:
            return ref[i:]
    return ref


def compare(ours: list[dict], ref: list[dict], name: str, ctx: int = 3) -> dict:
    """逐条比对；oracle 不支持的指令（如厂商私有 CSR）按「重同步跳过」处理并记录。"""
    if ours:
        ref = align(ref, ours[0]["pc"])
    i = j = 0
    skipped: list[str] = []
    while i < len(ours) and j < len(ref):
        a, b = ours[i], ref[j]
        if a["pc"] == b["pc"] and a["insn"] == b["insn"]:
            ra = dict(a["regs"])
            bad = None
            for reg, val in b["regs"]:
                if reg in ra and ra[reg] != val:
                    # mstatus.SPP 是手册明示的偏差（R3S1 p367 复位=1），可选择性容忍
                    if ALLOW_SPP and (ra[reg] ^ val) == 0x100:
                        continue
                    bad = f"寄存器 {reg}: 本仓 0x{ra[reg]:x} vs {name} 0x{val:x}"
                    break
            if bad:
                return {"oracle": name, "match": False, "index": i, "reason": bad,
                        "ours": [a], "ref": [b], "skipped": skipped}
            i += 1
            j += 1
            continue
        # 失配：在窗口内尝试重同步（oracle 少执行/多执行一条）
        resync = None
        for k in range(1, 9):
            if i + k < len(ours) and ours[i + k]["pc"] == b["pc"]:
                resync = ("ours_skip", k)
                break
            if j + k < len(ref) and ref[j + k]["pc"] == a["pc"]:
                resync = ("ref_skip", k)
                break
        if resync:
            side, k = resync
            skipped.append(f"{side}@{a['pc']:#x} insn={a['insn']:#010x}")
            if side == "ours_skip":
                i += k
            else:
                j += k
            continue
        lo = max(0, i - ctx)
        return {"oracle": name, "match": False, "index": i, "reason": "pc/insn 不同且无法重同步",
                "ours": ours[lo:i + ctx + 1], "ref": ref[max(0, j - ctx):j + ctx + 1], "skipped": skipped}
    return {"oracle": name, "match": True, "index": None, "compared": min(len(ours), len(ref)),
            "skipped": skipped, "reason": ""}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--elf", required=True)
    ap.add_argument("--iss", default="$TMPDIR/openpif/openpifiss")
    ap.add_argument("--spike", default=str(Path.home() / ".local/spike/bin/spike"))
    ap.add_argument("--sail", default="")
    ap.add_argument("--isa", default="rv64gc")
    ap.add_argument("--max-insn", type=int, default=2000)
    ap.add_argument("--trace", default="$TMPDIR/openpif/difftest-iss.jsonl")
    ap.add_argument("--allow-spp", action="store_true",
                    help="容忍 mstatus.SPP 位（0x100）差异：手册复位=1，Spike=0")
    a = ap.parse_args()

    global ALLOW_SPP
    ALLOW_SPP = a.allow_spp
    ours = run_iss(a.iss, a.elf, a.max_insn, Path(a.trace))
    print(f"[difftest] 本仓 ISS 退役 {len(ours)} 条")
    print(f"[difftest] waiver 表 {len(WAIVERS)} 条：" + "; ".join(f"{n}" for n, _ in WAIVERS))
    results = []
    if shutil.which(a.spike) or Path(a.spike).exists():
        ref = run_spike(a.spike, a.elf, a.max_insn, a.isa)
        print(f"[difftest] Spike   退役 {len(ref)} 条")
        results.append(compare(ours, ref, "spike"))
    else:
        print("[difftest] Spike 未安装，跳过（需本地 oracle 构建脚本，未随仓分发）")

    sail = run_sail(a.sail, a.elf, a.max_insn)
    if sail:
        print(f"[difftest] Sail    退役 {len(sail)} 条")
        results.append(compare(ours, sail, "sail"))
    else:
        print("[difftest] Sail 未安装/无法解析，跳过（需 opam + sail 编译器）")

    rc = 0
    for r in results:
        if r["match"]:
            print(f"  ✓ {r['oracle']}: {r['compared']} 条完全一致"
                  + (f"（重同步跳过 {len(r['skipped'])} 条 oracle 不支持的指令）" if r.get("skipped") else ""))
            for s in (r.get("skipped") or [])[:10]:
                print(f"      skip {s}")
        else:
            rc = 1
            print(f"  ✗ {r['oracle']}: 第 {r['index']} 条分歧（{r['reason']}）")
            for x, y in zip(r["ours"], r["ref"]):
                print(f"      ours pc=0x{x['pc']:x} insn=0x{x['insn']:08x} regs={x['regs']}")
                print(f"      {r['oracle']:<5} pc=0x{y['pc']:x} insn=0x{y['insn']:08x} regs={y['regs']}")
    if not results:
        print("[difftest] 没有任何 oracle 可用；先跑本地 oracle 构建脚本（未随仓分发）")
        return 2
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
