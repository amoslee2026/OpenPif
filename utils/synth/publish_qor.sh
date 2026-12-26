# publish_qor.sh — dc_qor.json 发布函数（从 dc_synth.sh 抽出，2026-12-20）。
#
# 为什么单独成文件：dc_synth.sh 的 publish_qor 之前内嵌在脚本里，只能在跑完整条
# compile→submit→poll→collect 流程后才可达；当驱动/巡检在远端作业结束后退出、产物已经
# collect 回本地时，无法再调它 ⇒ 只能人工从 report 拼 dc_qor 字段（manual bridge）。
# 抽到本文件后：
#   * dc_synth.sh 在 compile 流程前 source 它，正常发布路径不变；
#   * `--republish --out <已收集目录> --stage <S> --top <T>` 让它对**已收集的产物**
#     单独重跑 publish_qor，无需手工桥接字段。
# 约定（source 方需提供）：log()、PUBLISH_FAIL 可空、WD_COMPILE/WD_HIER/TOP/STAGE/OUT、
# 以及 publish_qor python 读的一组 RTL_FP_GLOBAL/FILELIST_SHA/... 环境变量。
#
# SDC provenance 契约（P0-3，2026-12-25）：
#   * provenance.sdc_file 必须是 canonical 仓库相对路径；sdc_sha256 必须是完整 64-hex；
#   * provenance.sdc_provenance ∈ {ok, missing, mismatch, invalid}，永不 silent null；
#     与 run.log 的 BU_SDC 行（rel=/sha256=）交叉校验，不一致 ⇒ mismatch；
#   * constraint_track 口径不变：early（EARLY_TCL_EFFECTIVE；含 early-tcl + --early-sdc）
#     | sdc（--sdc / SDC_FILE_EFFECTIVE）| inline；glue/top 仍保持 early 以便与历史对比；
#   * stage=link 新跑（DC_SDC_CONTRACT=1）缺/错 SDC provenance ⇒ valid=false（fail-closed）；
#   * --republish 历史 null glue（lsu/sq）不伪造哈希：保持 sdc_file=null + 显式
#     sdc_provenance=missing / republish_historical_missing，原 valid 不变，需重跑才有证明。
publish_qor(){
  local w wd="" nl="" stage_dir
  for w in "$WD_COMPILE" "$WD_HIER" top_compile top_incr top_incr_ddc top_link top_hier; do
    [ -f "$OUT/$w/run.log" ] && { wd=$w; break; }
  done
  if [ -z "$wd" ]; then
    for w in "$OUT"/blk_*/; do
      [ -f "$w/run.log" ] && { wd=$(basename "$w"); break; }
    done
  fi
  [ -n "$wd" ] || { log "ERROR: publish: $OUT 下没有任何 run.log ⇒ 不产出 dc_qor.json"; PUBLISH_FAIL=1; return 0; }
  stage_dir=$OUT/$wd
  # 网表发布口径（2026-12-20 修）：
  #  * 非 blocks：照旧发布 $OUT/netlist.v 作跨 stage 的统一入口。
  #  * blocks：曾整体跳过 ⇒ netlist 字段恒 null + netlist_not_published warn（可实际网表就在
  #    <wd>/netlist/）。改为也发布（取本 wd 的 <top>.syn.v），使 netlist/netlist_bytes 指向真实
  #    文件；多块时本函数本就只取一个代表 wd（与 dc_qor 的 run/top 字段同口径），其余块的
  #    逐块网表仍在各 <wd>/netlist/ 下，不丢。
  #  * link+early-tcl（glue）路径：bu_top 只写 <wd>/netlist/<top>.syn.v、从不写 netlist.v，
  #    旧实现没有这一步 ⇒ no_netlist 恒 invalid。这里补上同一份发布。
  for nl in "$stage_dir"/netlist/*.syn.v "$stage_dir"/netlist/*.v; do
    [ -s "$nl" ] && { cp -f "$nl" "$OUT/netlist.v"; break; }
  done
  python3 - "$OUT" "$wd" "$TOP" "$STAGE" <<'PY'
import glob, json, os, re, sys, time
out, wd, top, stage = sys.argv[1:5]
d = os.path.join(out, wd)
log = os.path.join(d, "run.log")
def rd(p):
    return open(p, encoding="utf-8", errors="replace").read() if os.path.isfile(p) else ""

def _sha(path):
    # 脚本自身 sha（用于检测"运行期被就地改写"⇒ 该结果作废）
    import hashlib
    try:
        return hashlib.sha256(open(path, "rb").read()).hexdigest()
    except Exception:
        return None

txt = rd(log)
rep = ""
# link 阶段只写 *_precompile.rpt（area/timing 的 compile 版不存在）⇒ 必须一起读，
# 否则 stage=link 的 area/cells/loops 全是 None（2026-12-08 实测：l2 link 出 area=None）。
for r in ("area.rpt", "area_hier.rpt", "timing.rpt", "qor.rpt",
          "area_precompile.rpt", "area_hier_precompile.rpt", "timing_precompile.rpt"):
    rep += rd(os.path.join(d, "report", r))
all_txt = txt + "\n" + rep
rc = None
m = re.findall(r"^RC=(\d+)\s*$", txt, re.M)
if m:
    rc = int(m[-1])
# 错误行分级（2026-12-20 修）：errs 只数「真错」。CMD-013 `expected floating-point number
# but got ""` 来自 bu_top 末尾的 area 属性查询（dc_area_safe.tcl → get_attribute area；属性不存在
# 先报 UID-101 warning，随后的浮点解析再报 CMD-013）。它是 area 提取的副产物、出现在 BU_DONE
# 之前且不毁网表/QoR——按「Error: 行 + 下一行恰为 `…(CMD-013)` 浮点解析」判 benign，只豁免这一种
# 组合；其余 Error:/VER-/ELAB-/UID-/LINK- 行仍算真错（不掩盖）。benign 行收进 _benign_errs 仅供
# 报表，不参与 errors= 判定。
_ERR_RE = re.compile(r"^(Error:|%Error|VER-\d+:|ELAB-\d+:|UID-\d+:|LINK-\d+:)")
_BENIGN_CONT = re.compile(r"^\s*Use error_info for more info\.\s*\(CMD-013\)\s*$")
_lines = txt.splitlines()
errs, _benign_errs = [], []
for _i, _l in enumerate(_lines):
    _ls = _l.strip()
    if not _ERR_RE.match(_ls):
        continue
    _nx = _lines[_i + 1] if _i + 1 < len(_lines) else ""
    if _BENIGN_CONT.match(_nx):
        _benign_errs.append(_ls)
    else:
        errs.append(_ls)
# I-203：DC 判出的组合环计数（判据要求 0/0）。必须用带括号的精确串，
# 否则 `Information: ... maximum of 8 cores. (OPT-1500)` 会被算成 OPT-150。
loops150 = len(re.findall(r"\(OPT-150\)", txt))
loops314 = len(re.findall(r"\(OPT-314\)", txt))
# 实际生效的核数（run.log 里 INFO-MC 行；与 -n/DC_MC 分开记录，便于核对归一代）
_mc = re.findall(r"max_cores=(\d+)", txt)
dc_mc_eff = int(_mc[-1]) if _mc else None
area = None
m = re.search(r"Total cell area:\s+([0-9.]+)", all_txt)
if m:
    area = float(m.group(1))
cells = None
m = re.search(r"Number of cells:\s+([0-9]+)", all_txt)
if m:
    cells = int(m.group(1))
# WNS 口径（2026-11-25 修）：只从**一份**权威 timing 报告取，避免把 run.log / 其它报告里
# 的局部 slack（例如未约束 I/O 或别的 path group）混进 min，造成 `dc_qor.wns=-2.83` 与
# `report_timing` 的 "MET 0.62 / 0 违规" 自相矛盾。
#   优先 report/timing.rpt（compile 后 -max_paths 20 -nworst 3），否则 report/timing_precompile.rpt；
#   并记录来源文件、clock 名与 path group，便于人工核对。
# reg->reg 最差 slack（2026-11-25）：分块综合无 I/O 边界约束，整份报告的最小 slack 常来自
# 未约束输入路径；真正对流水线有意义的是**寄存器到寄存器**的路径。这里从同一份
# report_timing 输出里按 path block 解析 Startpoint/Endpoint 类型，只在两端都是
# flip-flop/latch 的 block 里取 min，并记录起点/终点名，便于定位。
wns_r2r = None
r2r_from = None
r2r_to = None
r2r_src = None
for _f in ("report/timing.rpt", "report/timing_precompile.rpt"):
    _p = os.path.join(out, wd, _f)
    if not os.path.isfile(_p):
        continue
    _lines = open(_p, errors="replace").read().splitlines()
    _i = 0
    while _i < len(_lines):
        if _lines[_i].strip().startswith("Startpoint:"):
            _start = _lines[_i].split(":", 1)[1].strip()
            _stype = _lines[_i + 1] if _i + 1 < len(_lines) else ""
            _end = _to = _etype = ""
            _sl = None
            _j = _i + 1
            while _j < len(_lines) and _j < _i + 2000:
                _l = _lines[_j]
                if _l.strip().startswith("Endpoint:"):
                    _end = _l.split(":", 1)[1].strip()
                    _etype = _lines[_j + 1] if _j + 1 < len(_lines) else ""
                _m = re.search(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _l)
                if _m:
                    _sl = float(_m.group(1))
                    break
                if _l.strip().startswith("Startpoint:") and _j > _i + 1:
                    break
                _j += 1
            if _sl is not None and ("flip-flop" in _stype or "latch" in _stype) and \
               ("flip-flop" in _etype or "latch" in _etype):
                if wns_r2r is None or _sl < wns_r2r:
                    wns_r2r, r2r_from, r2r_to, r2r_src = _sl, _start, _end, _f
            _i = _j + 1
        else:
            _i += 1
    if wns_r2r is not None:
        break

wns = None
wns_src = None
wns_clock = None
wns_group = None
for _f in ("report/timing.rpt", "report/timing_precompile.rpt"):
    _p = os.path.join(out, wd, _f)
    if not os.path.isfile(_p):
        continue
    _t = open(_p, errors="replace").read()
    _sl = [float(x) for x in re.findall(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _t)]
    if _sl:
        wns = min(_sl)
        wns_src = _f
        _m = re.search(r"^\s*(?:Clock|clock)\s*[:=]?\s*(\S+)", _t, re.M)
        wns_clock = _m.group(1) if _m else None
        _m = re.search(r"Path Group:\s*(\S+)", _t)
        wns_group = _m.group(1) if _m else None
        break
# report_qor 的权威汇总行（比 timing.rpt 顶 20 条路径完整）：Design WNS/TNS/viol；
# Levels of Logic 取各 path group 的最大值（最深组合级数）；编译 wall/cpu 直接取 DC 自报。
# TNS 符号（2026-12-20 修）：V-2023.12 的 `Design` 汇总行把 TNS 打成**无符号幅度**
#   （`Design  WNS: 0.0517  TNS: 0.4519`，同行 WNS 也丢了符号，真值 -0.0517），而同一份
#   qor.rpt 的 per-path-group `Total Negative Slack` 行带正确符号（IN2REG -0.3453、
#   REG2OUT -0.1066，合计 -0.4519）。dc_qor.json 之前直接吃 Design 行的 +0.4519 ⇒ 与
#   report.sh / timing.rpt 的负号 TNS 口径冲突（GlueVal 843750：reported +0.4519 vs
#   qor.rpt -0.3453/-0.1066）。改为：有 path-group TNS 就用其带符号和；否则回退 Design 行
#   并对齐 WNS 符号（TNS 恒负）；Design 行只继续兜底 viol 与（wns 未定时）wns。
tns = None
viol = None
levels = None
compile_wall_s = None
compile_cpu_s = None
_q = rd(os.path.join(d, "report", "qor.rpt"))
_m = re.search(r"Design\s+WNS:\s+(-?[0-9.]+)\s+TNS:\s+(-?[0-9.]+)\s+Number of Violating Paths:\s+([0-9]+)", _q)
if _m:
    _tns_design = float(_m.group(2))
    viol = int(_m.group(3))
    if wns is None:
        wns = float(_m.group(1)); wns_src = "report/qor.rpt"
# per-path-group setup TNS（`Total Negative Slack`，带符号）之和；Hold 段不参与
#   （Hold 段另有 `Total Hold Violation` 行，不会被本正则匹配）。
_tns_pg = [float(x) for x in re.findall(r"^\s*Total Negative Slack:\s+(-?[0-9.]+)\s*$", _q, re.M)]
if _tns_pg:
    _s = sum(_tns_pg)
    # path-group 段自带符号；仅当求和意外为正而 Design 行为负时取负对齐。
    tns = _s if _s <= 0 else (-_s if (_m and _m.group(2).startswith("-")) else abs(_s))
elif _m:
    tns = -abs(_tns_design)  # 无 path-group 段时按 TNS 恒负兜底
_lv = [float(x) for x in re.findall(r"Levels of Logic:\s+([0-9.]+)", _q)]
if _lv:
    levels = max(_lv)
_m = re.search(r"Overall Compile Wall Clock Time:\s+([0-9.]+)", _q)
if _m:
    compile_wall_s = float(_m.group(1))
_m = re.search(r"Overall Compile Time:\s+([0-9.]+)", _q)
if _m:
    compile_cpu_s = float(_m.group(1))
families = {}
for ffr in sorted(glob.glob(os.path.join(d, "report", "family_*.rpt"))):
    fname = os.path.basename(ffr)[len("family_"):-len(".rpt")]
    _t = rd(ffr)
    _a = [float(x) for x in re.findall(r"data arrival time\s+(-?[0-9.]+)\s*$", _t, re.M)]
    _s = [float(x) for x in re.findall(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _t)]
    if _a:
        families[fname] = {"arrival_ns": min(_a), "slack_ns": (min(_s) if _s else None),
                           "paths": len(_a), "report": "report/family_%s.rpt" % fname}
netlist = os.path.join(out, "netlist.v")
# 块级网表（<wd>/netlist/*.syn.v）无条件收集一次：既供 blocks 的 has_nl 判定，也让
# netlist/netlist_bytes 字段在 netlist.v 缺失时能指回真实文件（见下方字段段）。
_blk_nl = sorted(glob.glob(os.path.join(out, "blk_*", "netlist", "*.syn.v")))
if stage == "blocks":
    # 块级不产顶层 netlist.v（产物在 <wd>/netlist/*.syn.v）⇒ 恒判 no_netlist 会让
    # 所有块级时序数字带 valid=False（r6c/r6e 都中招）。改为逐块检查。
    # 2026-12-20 修：旧 glob 找 $OUT/run/*/netlist/*.v——collect() 把产物收进 $OUT/<wd>/
    # （无 run/ 子目录），run/ 只是远端路径 ⇒ 本地恒空 ⇒ 有网表也判 netlist_not_published。
    # 现在收集 <wd>/netlist/*.syn.v（任一 wd 有网表即算发布成功）；旧 run/ 布局仅作回退。
    if not _blk_nl:
        _blk_nl = sorted(glob.glob(os.path.join(out, "run", "*", "netlist", "*.v")))
    has_nl = bool(_blk_nl) and all(os.path.getsize(p) > 0 for p in _blk_nl)
else:
    has_nl = os.path.isfile(netlist) and os.path.getsize(netlist) > 0
# I-395：共享盘满时 DC 仍 rc=0、netlist 也写得出，但 report/qor.rpt 写失败（CMD-015）
# ⇒ 产物无 QoR 却曾判 valid=True。这里把「无 qor 报告」与「盘满迹象」显式判无效。
_qor_rpt = os.path.join(out, wd, "report", "qor.rpt")
has_qor = os.path.isfile(_qor_rpt) and os.path.getsize(_qor_rpt) > 0
disk_err = bool(re.search(r"CMD-015|could not open output redirect file|No space left on device", all_txt))
_bad = []
_warn = []
# P0-3 SDC provenance contract：canonical 仓库相对路径 + 完整 sha256 + BU_SDC 日志自证。
# 显式状态 sdc_provenance ∈ {ok, missing, mismatch, invalid}，绝不再 silent null。
def _canon_sdc(p):
    if not p:
        return None
    p = str(p).strip()
    if not p or os.path.isabs(p):
        return None
    n = os.path.normpath(p)
    if n in (".", "..") or n.startswith("../"):
        return None
    return n
_sdc_raw = os.environ.get("SDC_FILE_EFFECTIVE") or ""
_sdc_sha_raw = (os.environ.get("SDC_SHA") or "").strip()
_sdc_file = _canon_sdc(_sdc_raw)
_sdc_sha = _sdc_sha_raw if re.fullmatch(r"[0-9a-f]{64}", _sdc_sha_raw) else None
_bu_sdc = re.search(r"^BU_SDC:\s*source\s+(\S+)(?:\s+rel=(\S+))?(?:\s+sha256=([0-9a-fA-F]{64}))?", txt, re.M)
_bu_rel = _bu_sdc.group(2) if _bu_sdc else None
_bu_sha = (_bu_sdc.group(3).lower() if (_bu_sdc and _bu_sdc.group(3)) else None)
_sdc_detail = []
_sdc_status = "ok"
if not _sdc_raw and not _sdc_sha_raw:
    _sdc_status = "missing"
    _sdc_detail.append("no_driver_sdc_env")
elif not _sdc_file:
    _sdc_status = "invalid"
    _sdc_detail.append("sdc_file_not_canonical:%r" % (_sdc_raw,))
elif not _sdc_sha:
    _sdc_status = "invalid" if _sdc_sha_raw else "missing"
    _sdc_detail.append("sdc_sha256_missing_or_malformed")
if _sdc_status == "ok" and _bu_sdc:
    if _bu_rel and _bu_rel != _sdc_file:
        _sdc_status = "mismatch"
        _sdc_detail.append("bu_sdc_rel=%s!=%s" % (_bu_rel, _sdc_file))
    if _bu_sha and _bu_sha != _sdc_sha:
        _sdc_status = "mismatch"
        _sdc_detail.append("bu_sdc_sha256_mismatch")
if _sdc_status == "missing" and (_bu_rel or _bu_sha):
    _sdc_detail.append("bu_sdc_present_but_driver_env_missing")
if _sdc_status != "ok":
    _warn.append("sdc_provenance_%s" % _sdc_status)
    if os.environ.get("DC_REPUBLISH") == "1":
        _warn.append("sdc_provenance_historical_unrepairable")
if rc != 0:      _bad.append("rc=%s" % rc)
if errs:         _bad.append("errors=%d" % len(errs))
# @spec-why blocks 阶段本来就不写 `netlist.v`（写盘未接），拿它当 valid 条件会让**所有块级时序数**恒
# 标 valid=False（r6c/r6e/rnstruct/fpu 全中招，facts 无法引用）。块级的映射证据是
# `report/qor.rpt`（含 DW 分配记录）+ `cells>0 && area>0`；网表未发布降为 **warn**（单独字段）。
if stage == "blocks":
    if not has_nl:
        _warn.append("netlist_not_published")
    # 映射成功的正证据：有真 area/cells（未映射 GTECH 时 area≈0）
    if not (cells and cells > 0 and area and area > 0):
        _bad.append("unmapped(cells/area=0)")
else:
    if not has_nl:   _bad.append("no_netlist")
if not has_qor:  _bad.append("no_qor_report")
if disk_err:     _bad.append("disk_full(CMD-015/ENOSPC)")
# 良性错误行只降级为 warn（见上方 errs 分级）；保留在 dc_qor 里便于审计，不参与 valid。
if _benign_errs:
    _warn.append("benign_errors=%d" % len(_benign_errs))
# 有 qor、无 timing 不得算 valid：report_timing 被 catch 吞掉（无时钟/无路径/盘满）时
# 旧实现仍 valid=true + wns_ns=null，而下游 timing_budget_check 对 None 直接跳过
# ⇒「无时序数据」表现为「不超预算」。link（glue）本就在该集合外（它的 wns 来自 timing.rpt
# 而非 qor.rpt 的 Design WNS 行），保持 link 不查 no_timing。
if stage in ("compile", "incr", "incr_ddc", "hier", "blocks") and wns is None:
    _bad.append("no_timing")
# link（glue 自底向上顶层 link）与 blocks 一样是有效产物：netlist.v（publish_qor 已从
# wd/netlist/*.syn.v 发布）+ report/qor.rpt + timing.rpt 俱全。此前只允许
# compile/incr/incr_ddc/hier/blocks ⇒ 所有 glue dc_qor 恒 valid=False（stage=link）。
if stage not in ("compile", "incr", "incr_ddc", "hier", "blocks", "link"): _bad.append("stage=%s" % stage)
if (os.environ.get("SELF_PATH") and os.environ.get("SELF_SHA")
        and _sha(os.environ.get("SELF_PATH")) not in (None, os.environ.get("SELF_SHA"))):
    _bad.append("script_changed")   # 运行期脚本被改写 ⇒ 撕裂读风险，判无效
    _warn.append("dc_synth.sh changed during run: provenance 不可信")
# 新跑（DC_SDC_CONTRACT=1）的 stage=link（glue/top）缺 SDC / 不匹配 / 路径非法 ⇒ fail-closed。
# 显式 SDC_PROVENANCE_STRICT=1 对任意 stage 生效；--republish 历史产物走
# SDC_PROVENANCE_ALLOW_MISSING=1（保留原 valid，仅显式标 missing，不伪造哈希）。
_sdc_strict = (os.environ.get("SDC_PROVENANCE_STRICT") == "1" or
               (stage == "link" and os.environ.get("DC_SDC_CONTRACT") == "1"
                and os.environ.get("SDC_PROVENANCE_ALLOW_MISSING") != "1"))
if _sdc_status != "ok" and _sdc_strict and ("sdc_provenance_%s" % _sdc_status) not in _bad:
    _bad.append("sdc_provenance_%s" % _sdc_status)
valid = not _bad
invalid_reason = ",".join(_bad) or None
q = {
    "valid": valid,
    "warnings": _warn,
    "provenance": {
        "rtl_fp": os.environ.get("RTL_FP") or None,
        # worktree 根 rtl/ 全树指纹（ip_reuse.py rtl_fp_global 同口径）。blocks/glue 的
        # dc_qor 此前只有 rtl_fp（rtl_fingerprint.sh 口径），无法与 reuse key 的
        # rtl_fp_global 对齐；这里同算一次随 provenance 发布。
        "rtl_fp_global": os.environ.get("RTL_FP_GLOBAL") or None,
        "filelist_sha256": os.environ.get("FILELIST_SHA") or None,
        "dc_rroot": os.environ.get("DC_RROOT_EXPORT") or os.environ.get("DC_RROOT") or None,
        "host": os.environ.get("DC_HOST_EFFECTIVE") or None,
        "job_id": (open(os.path.join(out, "jobs.txt")).read().split()[0]
                   if os.path.isfile(os.path.join(out, "jobs.txt")) and open(os.path.join(out, "jobs.txt")).read().split() else None),
        "agent_tag": os.environ.get("AGENT_TAG") or None,
        "defines": os.environ.get("SYN_DEFINES") or "",
        "extra_opts": os.environ.get("DC_EXTRA_OPTS") or "", "compile_strategy": "area_min" if os.environ.get("DC_AREA_OPT") == "1" else "legacy", "area_opt": os.environ.get("DC_AREA_OPT") or "0",
        "sdc_file": _sdc_file,
        "sdc_sha256": _sdc_sha,
        "sdc_provenance": _sdc_status,
        "sdc_provenance_detail": ";".join(_sdc_detail) or None,
        "sdc_provenance_source": (
            "republish_recovered" if (os.environ.get("DC_REPUBLISH") == "1" and _sdc_status == "ok") else
            "driver_env" if _sdc_status == "ok" else
            "republish_historical_missing" if os.environ.get("DC_REPUBLISH") == "1" else
            "none"),
        "sdc_provenance_note": ("historical artifact: SDC provenance unrecoverable; rerun required"
                                if (os.environ.get("DC_REPUBLISH") == "1" and _sdc_status != "ok") else None),
        # 约束轨道：early（bu_top 自建并 exit，此后的 user.sdc/内联 BF 报告都不执行）|
        # sdc（--sdc user.sdc）| inline（只有 dc.tcl 自带约束）。两份产物比较 QoR 前先比这个。
        "constraint_track": "early" if os.environ.get("EARLY_TCL_EFFECTIVE") else (
            "sdc" if os.environ.get("SDC_FILE_EFFECTIVE") else "inline"),
        # SRAM 文件表视图：flop（wrapper+黑盒桩）| blackbox（阵列整体黑盒）。area/WNS 只有
        # 同视图才可比。
        "sram_view": os.environ.get("SRAM_VIEW") or "flop",
        "in_delay_ns": os.environ.get("IN_DELAY") or None,
        "out_delay_ns": os.environ.get("OUT_DELAY") or None,
        "io_min_ns": os.environ.get("IO_MIN") or None,
        "unc_ns": [os.environ.get("UNC_NS") or None, os.environ.get("UNC_HOLD_NS") or None],
        # min 库（hold）：非 null 才说明 set_min_library 生效；null ⇒ hold 用 max 库，不可签核。
        "min_lib": os.environ.get("DC_MIN_DB") or None,
        "effort": os.environ.get("EFFORT") or None,
        "dc_mc": os.environ.get("DC_MC") or "0",
        "dc_use_vt": os.environ.get("DC_USE_VT") or "",
        "lib_target": os.environ.get("DC_DB") or "",
        "lib_lvt": os.environ.get("DC_LVT") or "",
        "lib_ulvt": os.environ.get("DC_ULVT") or "",
        "dc_mc_effective": dc_mc_eff,
        "period_ns": os.environ.get("PERIOD") or None,
        "script_sha256_at_submit": os.environ.get("SELF_SHA") or None,
        "script_sha256_at_publish": (_sha(os.environ.get("SELF_PATH")) if os.environ.get("SELF_PATH") else None),
        "script_changed": (_sha(os.environ.get("SELF_PATH")) != os.environ.get("SELF_SHA")
                           if (os.environ.get("SELF_PATH") and os.environ.get("SELF_SHA")) else None),
    },
    "stage": stage,
    "top": top,
    "run": wd,
    "rc": rc,
    "errors": errs[:20],
    "error_count": len(errs),
    "benign_errors": _benign_errs[:20],
    "benign_error_count": len(_benign_errs),
    "loops_opt150": loops150,
    "loops_opt314": loops314,
    "families": families,
    "area_um2": area,
    "cells": cells,
    "wns_ns": wns,
    "tns_ns": tns,
    "viol": viol,
    "levels": levels,
    "compile_wall_s": compile_wall_s, "total_wall_s": round(time.time() - float(os.environ.get("T0") or time.time()), 1),
    "compile_cpu_s": compile_cpu_s,
    "wns_source": wns_src,
    "wns_clock": wns_clock,
    "wns_path_group": wns_group,
    "wns_reg2reg_ns": wns_r2r,
    "wns_reg2reg_from": r2r_from,
    "wns_reg2reg_to": r2r_to,
    "wns_reg2reg_source": r2r_src,
    "qor_report": has_qor,
    "svf": ("netlist/%s.svf" % top if os.path.isfile(os.path.join(d, "netlist", top + ".svf")) else None),
    "disk_error": disk_err,
    "invalid_reason": invalid_reason,
    # 网表字段口径（2026-12-20 修）：publish_qor 已对 blocks 也发布 netlist.v（取本 wd 的
    # <top>.syn.v），故不再按 stage 硬置 null。netlist 指回该 wd 的真实网表（相对 $OUT 的
    # 路径），netlist_bytes 取真实大小；缺/空网表时才落回 None/0（保留安全行为）。
    "netlist": (("netlist.v") if (os.path.isfile(netlist) and os.path.getsize(netlist) > 0)
                else (os.path.relpath(_blk_nl[0], out) if (_blk_nl and stage == "blocks") else None)),
    "netlist_bytes": (os.path.getsize(netlist) if os.path.isfile(netlist) and os.path.getsize(netlist) > 0
                      else (os.path.getsize(_blk_nl[0]) if (_blk_nl and stage == "blocks") else 0)),
    "run_log": os.path.join(wd, "run.log"),
}
json.dump(q, open(os.path.join(out, "dc_qor.json"), "w"), indent=2)
print("[dc_synth] dc_qor.json: valid=%s rc=%s area=%s um^2 wns=%s ns loops(OPT-150/314)=%s/%s reason=%s" %
      (valid, rc, area, wns, loops150, loops314, invalid_reason))
PY
}
