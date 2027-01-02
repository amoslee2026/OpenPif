#!/usr/bin/env python3
"""ip_reuse.py — provenance-gated auto-reuse / incremental key for ip_bottomup.sh.

Key principles:
  * leaf reuse requires identical logical inputs: per-node RTL dependency closure hash
    (so unrelated module edits do NOT invalidate this node), SRAM blackbox inputs hash,
    wrapper hash (for same-param wrapper), SDC sha256, period/effort/VT/sram-view,
    IN/OUT/IO_MIN delays, setup/hold uncertainty, defines, compile strategy.
  * exact key match + valid candidate artifacts -> reuse (exit 0).
  * RTL/wrapper/base config match but only constraint fields differ -> incremental seed
    eligible (exit 10), caller may run dc_synth --stage incr_ddc --seed-ddc.
  * legacy candidates without reuse_meta.json fall back to dc_qor provenance with the
    global RTL fingerprint (conservative; no incremental eligibility).
  * glue nodes key on child ddc sha256 + bu_top template sha + wrapper/sdc/period/...
"""
import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ip_reuse_rtl import (  # noqa: E402
    ROOT,
    global_rtl_fp,
    hash_files,
    rtl_scope_files,
    sram_inputs,
)

SCHEMA = 3


def die(msg, rc=2):
    print(f"ip_reuse: {msg}", file=sys.stderr)
    raise SystemExit(rc)


def sha_file(path):
    p = Path(path)
    if not p.is_file():
        return None
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def norm_num(x):
    try:
        return f"{float(x):.9g}"
    except Exception:
        return str(x)


def norm_defines(s):
    return " ".join(str(s or "").split())



COMMON_ATTRS = (
    "period_ns", "effort", "dc_use_vt", "sram_view",
    "in_delay_ns", "out_delay_ns", "io_min_ns",
    "unc_setup_ns", "unc_hold_ns", "defines", "sdc_sha256",
    "compile_strategy",
)
LEAF_BASE_ATTRS = (
    "node", "kind", "wd", "synth_top", "ddc_top",
    "rtl_scope_sha256", "sram_inputs_sha256", "wrapper_sha256",
    "period_ns", "effort", "dc_use_vt", "sram_view", "defines",
    "compile_strategy",
)
CONSTRAINT_ATTRS = (
    "sdc_sha256", "in_delay_ns", "out_delay_ns", "io_min_ns",
    "unc_setup_ns", "unc_hold_ns",
)
GLUE_ATTRS = (
    "node", "kind", "synth_top", "wrapper_sha256", "bu_top_sha256",
    "children", *COMMON_ATTRS,
)


def build_key(kind, node, synth_top, sdc, period, effort, vt, sram_view,
              in_delay, out_delay, io_min, unc_setup, unc_hold, defines,
              wd=None, ddc_top=None, rtl=None, wrapper=None, children=None,
              bu_top=None, with_global=False, compile_strategy="legacy"):
    sdc_path = Path(sdc)
    if not sdc_path.is_absolute():
        sdc_path = ROOT / sdc_path
    if not sdc_path.is_file():
        die(f"SDC missing: {sdc}")
    wrapper_sha = None
    if wrapper:
        wp = Path(wrapper)
        if not wp.is_absolute():
            wp = ROOT / wp
        if not wp.is_file():
            die(f"wrapper missing: {wrapper}")
        wrapper_sha = sha_file(wp)
    key = {
        "schema": SCHEMA,
        "kind": kind,
        "node": node,
        "synth_top": synth_top,
        "period_ns": norm_num(period),
        "effort": str(effort),
        "dc_use_vt": norm_num(vt),
        "sram_view": str(sram_view),
        "in_delay_ns": norm_num(in_delay),
        "out_delay_ns": norm_num(out_delay),
        "io_min_ns": norm_num(io_min),
        "unc_setup_ns": norm_num(unc_setup),
        "unc_hold_ns": norm_num(unc_hold),
        "defines": norm_defines(defines),
        "sdc_sha256": sha_file(sdc_path),
        "wrapper_sha256": wrapper_sha,
        "compile_strategy": str(compile_strategy),
    }
    if kind == "leaf":
        if not rtl:
            die("leaf key needs --rtl")
        scope = rtl_scope_files(rtl)
        sram_sha, sram_n = sram_inputs()
        key.update({
            "wd": wd,
            "ddc_top": ddc_top,
            "rtl_scope_sha256": hash_files(scope),
            "rtl_scope_files": len(scope),
            "sram_inputs_sha256": sram_sha,
            "sram_input_files": sram_n,
        })
        if with_global:
            key["rtl_fp_global"] = global_rtl_fp()
    elif kind == "glue":
        key["wd"] = "top_link"
        key["ddc_top"] = synth_top
        bt = Path(bu_top) if bu_top else (ROOT / "utils/synth/bu_top.tcl.in")
        if not bt.is_absolute():
            bt = ROOT / bt
        key["bu_top_sha256"] = sha_file(bt)
        child_hashes = {}
        for name, path in sorted((children or {}).items()):
            p = Path(path)
            if not p.is_absolute():
                p = ROOT / p
            h = sha_file(p)
            if h is None:
                die(f"glue child ddc missing: {name}={path}")
            child_hashes[name] = h
        key["children"] = child_hashes
    else:
        die(f"bad kind: {kind}")
    return key


def load_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return None


def diff_attrs(a, b, attrs):
    out = []
    for k in attrs:
        if a.get(k) != b.get(k):
            out.append(k)
    return out


def leaf_outputs_ok(cand, key, require_qor_valid=True):
    cand = Path(cand)
    wd, ddc_top = key.get("wd"), key.get("ddc_top")
    if not wd or not ddc_top:
        return False, "missing wd/ddc_top"
    ddc = cand / wd / "netlist" / f"{ddc_top}.ddc"
    qrep = cand / wd / "report" / "qor.rpt"
    if not ddc.is_file() or ddc.stat().st_size <= 0:
        return False, f"ddc_missing:{ddc}"
    if not qrep.is_file() or qrep.stat().st_size <= 0:
        return False, f"qor_rpt_missing:{qrep}"
    q = load_json(cand / "dc_qor.json")
    if not isinstance(q, dict):
        return False, "dc_qor_missing"
    if q.get("stage") not in ("blocks", "incr_ddc"):
        return False, f"stage={q.get('stage')}"
    run = q.get("run")
    if q.get("stage") == "blocks" and run not in (None, wd):
        return False, f"run={run}!={wd}"
    if q.get("stage") == "incr_ddc" and run not in (None, wd, "top_incr_ddc"):
        return False, f"run={run}!={wd}"
    if require_qor_valid:
        if not q.get("valid"):
            return False, "qor_invalid:" + ",".join(q.get("warnings") or [])
        if q.get("rc") != 0:
            return False, f"rc={q.get('rc')}"
        if q.get("errors"):
            return False, f"errors={len(q.get('errors'))}"
        if q.get("loops_opt150") not in (0, None) or q.get("loops_opt314") not in (0, None):
            return False, "loops"
        if q.get("disk_error"):
            return False, "disk_error"
    # timing closure is a hard reuse gate: never reuse a block with setup violations
    try:
        wns = float(q.get("wns_ns"))
    except Exception:
        wns = None
    if wns is None or wns < -1e-9:
        return False, f"timing_wns={q.get('wns_ns')}"
    try:
        viol = int(q.get("viol"))
    except Exception:
        viol = None
    if viol != 0:
        return False, f"timing_viol={q.get('viol')}"
    return True, "ok"


def glue_outputs_ok(cand, key):
    cand = Path(cand)
    top = key.get("synth_top")
    ddc = cand / "top_link" / "netlist" / f"{top}.ddc"
    syn = cand / "top_link" / "netlist" / f"{top}.syn.v"
    qrep = cand / "top_link" / "report" / "qor.rpt"
    for label, p in (("ddc", ddc), ("syn", syn), ("qor_rpt", qrep)):
        if not p.is_file() or p.stat().st_size <= 0:
            return False, f"{label}_missing"
    # P0-3：glue 复用的 provenance 必须自证——拒 null/mismatch/non-canonical sdc_sha256/sdc_file，
    # 绝不把历史 null 产物（lsu/sq glue）传下去。key 的 sdc_sha256 来自调用方当前 SDC。
    q = load_json(cand / "dc_qor.json")
    if not isinstance(q, dict):
        return False, "dc_qor_missing"
    pv = q.get("provenance") or {}
    want = key.get("sdc_sha256")
    if not want:
        return False, "key_sdc_sha256_missing"
    got = pv.get("sdc_sha256")
    if not got:
        return False, "sdc_sha256_null"
    if got != want:
        return False, "sdc_sha_mismatch"
    sf = pv.get("sdc_file")
    if not sf:
        return False, "sdc_file_null"
    sp = str(sf)
    if sp.startswith("/") or ".." in Path(sp).parts or str(Path(sp)) != sp:
        return False, "sdc_file_not_canonical"
    return True, "ok"


def legacy_leaf_ok(cand, key):
    cand = Path(cand)
    ok, why = leaf_outputs_ok(cand, key, require_qor_valid=False)
    if not ok:
        return False, why
    q = load_json(cand / "dc_qor.json") or {}
    if not q.get("valid") or q.get("rc") != 0 or q.get("errors"):
        return False, "legacy_qor_not_valid"
    if q.get("loops_opt150") not in (0, None) or q.get("loops_opt314") not in (0, None):
        return False, "legacy_loops"
    if q.get("disk_error"):
        return False, "legacy_disk_error"
    pv = q.get("provenance") or {}
    if pv.get("rtl_fp") != key.get("rtl_fp_global"):
        return False, "rtl_fp_mismatch"
    if pv.get("constraint_track") != "sdc":
        return False, f"constraint_track={pv.get('constraint_track')}"
    if pv.get("sdc_sha256") != key.get("sdc_sha256"):
        return False, "sdc_sha_mismatch"
    for field, kname in (("period_ns", "period_ns"), ("in_delay_ns", "in_delay_ns"),
                         ("out_delay_ns", "out_delay_ns"), ("io_min_ns", "io_min_ns")):
        if norm_num(pv.get(field)) != key.get(kname):
            return False, f"{field}_mismatch"
    if str(pv.get("effort")) != key.get("effort"):
        return False, "effort_mismatch"
    if norm_num(pv.get("dc_use_vt")) != key.get("dc_use_vt"):
        return False, "vt_mismatch"
    if pv.get("sram_view") != key.get("sram_view"):
        return False, "sram_view_mismatch"
    if norm_defines(pv.get("defines")) != key.get("defines"):
        return False, "defines_mismatch"
    if pv.get("extra_opts"):
        return False, "extra_opts_nonempty"
    if (pv.get("compile_strategy") or "legacy") != key.get("compile_strategy"):
        return False, "compile_strategy_mismatch"
    unc = pv.get("unc_ns") or []
    if len(unc) < 2 or norm_num(unc[0]) != key.get("unc_setup_ns") or norm_num(unc[1]) != key.get("unc_hold_ns"):
        return False, "unc_mismatch"
    if key.get("wrapper_sha256"):
        old_root = cand.parent.parent
        old_wrap = old_root / "wrappers" / f"openpif_sf_wrap_{key.get('node')}.sv"
        if sha_file(old_wrap) != key.get("wrapper_sha256"):
            return False, "legacy_wrapper_mismatch"
    return True, "ok"


def cmd_make_key(args):
    children = {}
    for item in (args.child or []):
        if "=" not in item:
            die(f"bad --child {item!r} (need NAME=PATH)")
        n, p = item.split("=", 1)
        children[n] = p
    key = build_key(
        args.kind, args.node, args.synth_top, args.sdc, args.period, args.effort,
        args.vt, args.sram_view, args.in_delay, args.out_delay, args.io_min,
        args.unc_setup, args.unc_hold, args.defines,
        wd=args.wd, ddc_top=args.ddc_top, rtl=args.rtl, wrapper=args.wrapper,
        children=children, bu_top=args.bu_top, with_global=(args.kind == "leaf"),
        compile_strategy=args.compile_strategy,
    )
    out = Path(args.key_out)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_name(out.name + f".tmp.{os.getpid()}")
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(key, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, out)
    print(f"KEY {out} scope_files={key.get('rtl_scope_files', len(key.get('children', {})))}")
    return 0


def cmd_check(args):
    key = load_json(args.key)
    if not isinstance(key, dict) or key.get("schema") != SCHEMA:
        print("REJECT bad_key")
        return 1
    cand = Path(args.cand)
    if not cand.is_dir():
        print(f"REJECT no_cand:{cand}")
        return 1
    meta = load_json(cand / "reuse_meta.json")
    if isinstance(meta, dict) and meta.get("schema") == SCHEMA and meta.get("kind") == key.get("kind"):
        if key["kind"] == "leaf":
            diff = diff_attrs(meta, key, tuple(LEAF_BASE_ATTRS) + tuple(CONSTRAINT_ATTRS))
            if not diff:
                ok, why = leaf_outputs_ok(cand, key)
                print(("REUSE" if ok else f"REJECT {why}"))
                return 0 if ok else 1
            base = diff_attrs(meta, key, LEAF_BASE_ATTRS)
            cdiff = diff_attrs(meta, key, CONSTRAINT_ATTRS)
            if not base and cdiff:
                ok, why = leaf_outputs_ok(cand, key)
                if ok:
                    print(f"INCR diff={','.join(cdiff)}")
                    return 10
                print(f"REJECT {why}")
                return 1
            print(f"REJECT meta_diff={','.join(diff)}")
            return 1
        else:
            diff = diff_attrs(meta, key, GLUE_ATTRS)
            if diff:
                print(f"REJECT meta_diff={','.join(diff)}")
                return 1
            ok, why = glue_outputs_ok(cand, key)
            print(("REUSE" if ok else f"REJECT {why}"))
            return 0 if ok else 1
    # legacy: only leaf
    if key.get("kind") == "leaf":
        ok, why = legacy_leaf_ok(cand, key)
        print(("REUSE legacy" if ok else f"REJECT legacy:{why}"))
        return 0 if ok else 1
    print("REJECT no_meta")
    return 1


def _node_src(d, t):
    p = ROOT / "rtl" / d / f"{t}.sv"
    if p.is_file():
        return p.relative_to(ROOT).as_posix()
    g = sorted((ROOT / "rtl" / d).glob(f"*/{t}.sv"))
    return g[0].relative_to(ROOT).as_posix() if g else None


def cmd_backfill(args):
    out = Path(args.out)
    rows, order = [], {}
    with open(args.manifest, encoding="utf-8") as fh:
        for line in fh:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            p = [x.strip() for x in line.rstrip("\n").split("|")]
            if len(p) < 5:
                continue
            row = {"name": p[0], "dir": p[1], "top": p[2], "inst": p[3],
                   "parent": p[4], "ov": p[5] if len(p) > 5 else "-"}
            rows.append(row)
            order[row["name"]] = row
    kids = {}
    for r in rows:
        kids.setdefault(r["parent"], []).append(r["name"])
    parents = {r["name"] for r in rows if r["name"] in kids}
    top = "openpif_core_top"

    def wrap_of(n):
        r = order[n]
        ov = r["ov"]
        if ov and ov != "-":
            return f"openpif_sf_wrap_{n}"
        return r["top"]

    def leaf_paths(n):
        r = order[n]
        syn = wrap_of(n)
        short = syn[len("openpif_"):] if syn.startswith("openpif_") else syn
        wd = f"blk_{r['dir']}_{short}"
        nd = out / "nodes" / n
        return nd, wd, syn, nd / wd / "netlist" / f"{syn}.ddc"

    def glue_paths(n):
        syn = wrap_of(n) if n in order else top
        nd = out / "nodes" / n
        return nd, syn, nd / "top_link" / "netlist" / f"{syn}.ddc"

    def child_ddc(n):
        if n in parents:
            return glue_paths(n)[2]
        return leaf_paths(n)[3]

    common = dict(
        period=args.period, effort=args.effort, vt=args.vt,
        sram_view=args.sram_view, in_delay=args.in_delay, out_delay=args.out_delay,
        io_min=args.io_min, unc_setup=args.unc_setup, unc_hold=args.unc_hold,
        defines=args.defines, compile_strategy=args.compile_strategy,
    )
    done = []
    for r in rows:
        n = r["name"]
        if n in parents:
            nd, syn, ddc = glue_paths(n)
            if not ddc.is_file() or ddc.stat().st_size <= 0:
                continue
            synv = nd / "top_link" / "netlist" / f"{syn}.syn.v"
            if not synv.is_file() or synv.stat().st_size <= 0:
                continue
            children = {c: str(out / "nodes" / c / (("top_link/netlist/" + f"{wrap_of(c)}.ddc") if c in parents else (f"{leaf_paths(c)[1]}/netlist/{leaf_paths(c)[2]}.ddc"))) for c in kids.get(n, [])}
            wrap = out / "wrappers" / f"openpif_sf_wrap_{n}.sv"
            key = build_key(
                "glue", n, syn, args.sdc_block, children=children,
                wrapper=str(wrap) if wrap.is_file() else None,
                **common,
            )
            with open(nd / "reuse_meta.json", "w", encoding="utf-8") as fh:
                json.dump(key, fh, indent=2, sort_keys=True); fh.write("\n")
            done.append(n)
        else:
            nd, wd, syn, ddc = leaf_paths(n)
            if not ddc.is_file() or ddc.stat().st_size <= 0:
                continue
            if not (nd / "dc_qor.json").is_file():
                continue
            src = _node_src(r["dir"], r["top"])
            if not src:
                continue
            wrap = out / "wrappers" / f"openpif_sf_wrap_{n}.sv"
            key = build_key(
                "leaf", n, syn, args.sdc_block, wd=wd, ddc_top=syn, rtl=src,
                wrapper=str(wrap) if (r["ov"] not in ("", "-") and wrap.is_file()) else None,
                with_global=True, **common,
            )
            with open(nd / "reuse_meta.json", "w", encoding="utf-8") as fh:
                json.dump(key, fh, indent=2, sort_keys=True); fh.write("\n")
            done.append(n)
    # top glue
    if top in kids:
        nd, syn, ddc = glue_paths("top")
        if ddc.is_file() and ddc.stat().st_size > 0:
            synv = nd / "top_link" / "netlist" / f"{syn}.syn.v"
            if synv.is_file() and synv.stat().st_size > 0:
                children = {}
                for c in kids[top]:
                    if c in parents:
                        children[c] = str(child_ddc(c))
                    else:
                        children[c] = str(child_ddc(c))
                key = build_key(
                    "glue", "top", syn, args.sdc_top, children=children,
                    wrapper=None, **common,
                )
                with open(nd / "reuse_meta.json", "w", encoding="utf-8") as fh:
                    json.dump(key, fh, indent=2, sort_keys=True); fh.write("\n")
                done.append("top")
    print("BACKFILL " + " ".join(done))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description="provenance-gated reuse helper")
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common_opts(p):
        p.add_argument("--period", required=True)
        p.add_argument("--effort", default="full")
        p.add_argument("--vt", default="1")
        p.add_argument("--sram-view", default="blackbox")
        p.add_argument("--in-delay", default="0.030")
        p.add_argument("--out-delay", default="0.040")
        p.add_argument("--io-min", required=True)
        p.add_argument("--unc-setup", default="0.05")
        p.add_argument("--unc-hold", default="0.03")
        p.add_argument("--defines", default="SYNTHESIS")
        p.add_argument("--compile-strategy", choices=["legacy", "area_min"], default="legacy")

    p = sub.add_parser("make-key")
    p.add_argument("--key-out", required=True)
    p.add_argument("--kind", choices=["leaf", "glue"], required=True)
    p.add_argument("--node", required=True)
    p.add_argument("--synth-top", required=True)
    p.add_argument("--wd")
    p.add_argument("--ddc-top")
    p.add_argument("--rtl")
    p.add_argument("--wrapper")
    p.add_argument("--child", action="append", default=[])
    p.add_argument("--bu-top")
    p.add_argument("--sdc", required=True)
    common_opts(p)
    p.set_defaults(func=cmd_make_key)

    p = sub.add_parser("check")
    p.add_argument("--key", required=True)
    p.add_argument("--cand", required=True)
    p.set_defaults(func=cmd_check)

    p = sub.add_parser("backfill")
    p.add_argument("--out", required=True)
    p.add_argument("--manifest", default="synth/bottomup/blocks.tsv")
    p.add_argument("--sdc-block", required=True)
    p.add_argument("--sdc-top", required=True)
    common_opts(p)
    p.set_defaults(func=cmd_backfill)

    args = ap.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
