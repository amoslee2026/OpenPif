#!/usr/bin/env python3
"""远端节点 远端 scratch 回收执行体（由 utils/eda_node_cleanup.sh 推送到远端运行）。

keep-list 从 stdin 读（每行一个 `jobs/` 下的目录名）；命中即跳过。
默认 dry-run（APPLY != 1 只打印）。真动作 = `shutil.move` 到 ${TMP_ROOT}/eda_trash/，
跨 fs 搬运 ⇒ 真正释放 /home，同时保留可恢复副本。
"""
import os
import shutil
import sys
import time

apply_ = os.environ.get("APPLY") == "1"
min_age = float(os.environ.get("MIN_AGE_DAYS", "3")) * 86400
max_free_mb = int(os.environ.get("MAX_FREE_GB", "200")) * 1024
_root = os.environ.get("ROOT")
if not _root:
    _proj = os.environ.get("EDA_PROJ_DIR")
    if not _proj:
        raise SystemExit("eda_node_cleanup: 需要 EDA_PROJ_DIR 或 ROOT")
    _root = f"Thead/{_proj}/jobs"
root = os.path.expanduser("~/" + _root)
trash = os.environ.get("TRASH", os.path.join(os.environ.get("TMP_ROOT","/tmp"), "eda_trash"))
jobs = set(x for x in os.environ.get("JOBS", "").split() if x)

keep = set(line.strip() for line in sys.stdin if line.strip())
print(f"[remote] root={root} apply={apply_} min_age_d={int(min_age / 86400)} "
      f"keep={len(keep)} jobs={len(jobs)}")


def free_mb(path):
    s = os.statvfs(path)
    return (s.f_bavail * s.f_frsize) // (1024 * 1024)


def dir_mb(p, cap_entries=4000, cap_bytes=8 * 1024 ** 3):
    """目录体积（带上限，避免在全盘树上走太久）。"""
    total, entries = 0, 0
    for dirpath, _dirs, files in os.walk(p):
        for f in files:
            try:
                total += os.lstat(os.path.join(dirpath, f)).st_size
            except OSError:
                pass
        entries += 1
        if entries > cap_entries or total > cap_bytes:
            break
    return total // (1024 * 1024)


home = os.path.expanduser("~")
print(f"[remote] /home free={free_mb(home)} MB  /tmp free={free_mb('/tmp')} MB")

now = time.time()
cands, skipped = [], 0
for name in sorted(os.listdir(root)):
    p = os.path.join(root, name)
    if not os.path.isdir(p) or os.path.islink(p):
        continue
    try:
        mtime = os.path.getmtime(p)
    except OSError:
        continue
    if now - mtime < min_age or name in keep or name in jobs:
        skipped += 1
        continue
    cands.append((mtime, name, p))
cands.sort()
print(f"[remote] candidates={len(cands)} skipped={skipped}")

budget_tmp = max(0, free_mb("/tmp") - 1024)  # /tmp 留 1 GB
moved, moved_mb = 0, 0
for mtime, name, p in cands:
    size_mb = dir_mb(p)
    if not apply_:
        print(f"[dry] {time.strftime('%m-%d %H:%M', time.localtime(mtime))} "
              f"{size_mb:>7d} MB {name}")
        moved += 1
        if moved >= 40:
            print("[dry] ... (只列前 40 条)")
            break
        continue
    if moved_mb + size_mb > budget_tmp:
        print(f"[stop] /tmp 预算用尽（已搬 {moved_mb} MB / 预算 {budget_tmp} MB）")
        break
    os.makedirs(trash, exist_ok=True)
    dst = os.path.join(trash, name)
    if os.path.exists(dst):
        dst += f".dup{int(time.time())}"
    try:
        shutil.move(p, dst)
    except OSError as exc:
        print(f"ERR {name}: {exc}")
        break
    moved += 1
    moved_mb += size_mb
    if moved % 50 == 0:
        print(f"[mv] {moved} dirs {moved_mb} MB, /home free={free_mb(home)} MB", flush=True)
    if moved_mb >= max_free_mb:
        print(f"[stop] 达到 MAX_FREE_GB={max_free_mb // 1024}")
        break

print(f"[done] moved={moved} ({moved_mb} MB) /home free={free_mb(home)} MB "
      f"/tmp free={free_mb('/tmp')} MB")
