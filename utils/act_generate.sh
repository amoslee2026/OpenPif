#!/bin/bash
# act_generate.sh — generate ACT4 test ELFs for OPENPIF inside the ACT4 container.
#
# The ACT4 framework needs UDB (Ruby gem) + Sail.  The pullable image
# ghcr.io/riscv/act4:4.1.0 ships gcc 16.1.0, Ruby 3.4 (via mise) and Sail
# 0.13.1; this DUT config requires Sail >= 0.16, so a 0.16 build is bind-mounted
# from SAIL016_DIR when present.
#
# Output: $ELF_OUT/*.elf (flattened) consumed by utils/act_run.sh (suite "act4").
#
# Environment:
#   ACT_REPO     riscv-arch-test checkout        (default refs_tools copy)
#   ACT_CORE     config dir name under config/cores (default openpif)
#   SAIL016_DIR  dir containing bin/sail_riscv_sim v0.16
#   ELF_OUT      destination for the generated ELFs
#   ACT_EXTENSIONS  comma separated extension list (see below)
#   ACT_JOBS     parallel build jobs (default 8)
#   ACT_KEEP_GOING  1 = keep building after a failing test (default 0)
#   ACT_CACHE    persistent container cache (mise/uv/bundler), default under
#                logs/act/work/act-cache.  Without it every run re-downloads
#                Ruby and rebuilds the udb gem's native extensions.
#   ACT_GEM_MIRROR  RubyGems source mirror for the udb gem bundle (default a
#                TUNA mirror; the Gemfile's bundler cooldown forces a fetch of
#                the multi-MB compact index, and rubygems.org through the site
#                proxy crawls at ~10 kB/s).  Set to "" to use rubygems.org.
#   ACT_LOG      container stdout/stderr log (default resolved by
#                utils/wbs_log.py: logs/act/latest/act-gen.log for the main
#                session, logs/act/<scope>/act-gen-<id>.log for a subagent)
#   ACT_IMAGE    container image (default local act4.Containerfile build)
#
# ACT_EXTENSIONS selects test *directories* under tests/, not just ISA strings:
# `generate_test_dict` globs `tests/*/<ext>/*.S`, so a priv suite is only picked
# up when its directory name (Sv, Svade, Svbare, PMP, ...) is listed.  Whether a
# test is kept after that is decided against config/cores/$ACT_CORE/$ACT_CORE
# .yaml, so listing a suite we do not implement (e.g. Svpbmt) selects nothing.
# The Sv39 paging tests live in `Sv/`; they require I+Sv39, and Sv39 comes from
# the UDB config, not from this list.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
cd "$ROOT"                  # utils/wbs_log.py 输出 repo-relative 路径，统一在仓根解析
ACT_REPO="${ACT_REPO:-$QY_ACT_REPO}"
ACT_CORE="${ACT_CORE:-openpif}"
SAIL016_DIR="${SAIL016_DIR:-$QY_SAIL016}"
ELF_OUT="${ELF_OUT:-$ROOT/logs/act/work/act-elfs}"
ACT_EXTENSIONS="${ACT_EXTENSIONS:-I,M,A,C,Zba,Zbb,Zbc,Zbs,Zicond,Zicsr,Zifencei,Zicntr,S,U,Sv,Svade,Svbare,PMP}"
ACT_CACHE="${ACT_CACHE:-$ROOT/logs/act/work/act-cache}"
ACT_GEM_MIRROR="${ACT_GEM_MIRROR-https://mirrors.tuna.tsinghua.edu.cn/rubygems}"
ACT_IMAGE="${ACT_IMAGE:-localhost/openpif-act4:4.1.0}"
if [ -z "${ACT_LOG:-}" ]; then
  ACT_LOG=$(python3 "$ROOT/utils/wbs_log.py" file act act-gen) || exit 2
fi
ACT_KEEP_GOING="${ACT_KEEP_GOING:-0}"
WORKDIR_NAME="work/$ACT_CORE"
SRC_CONFIG="$ROOT/config/act/cores/$ACT_CORE"
DST_CONFIG="$ACT_REPO/config/cores/$ACT_CORE"

if [ ! -d "$SRC_CONFIG" ]; then
  echo "[act-gen] ERROR: $SRC_CONFIG missing" >&2
  exit 2
fi
if ! command -v podman >/dev/null 2>&1; then
  echo "[act-gen] ERROR: podman not available" >&2
  exit 2
fi

# The tracked config is the single source of truth: copy it into the ACT
# checkout so a stale copy there cannot generate tests against an old
# sail.json / UDB config.
mkdir -p "$DST_CONFIG"
rsync -a --delete "$SRC_CONFIG/" "$DST_CONFIG/"

# 镜像布局变体（ACT_LINK_VARIANT）：把 tracked 的 linker 模板覆盖到 ACT 检查里，
# 使 SC-1-04 的 RTL 证据可以从仓内复现。默认 4k 变体（.text.rvtest 从 0x8000_2000 起，
# 0x8000_1000 这 4 KB 只留给 tohost —— OPENPIF 的 sysmap 段 0 把该页定为 IO/NC，
# 代码落在那里会让 fence.i 自改码失效，见 verification/testcases/riscv/act4/link.rvtest4k.ld 头注释）。
ACT_LINK_VARIANT="${ACT_LINK_VARIANT-$ROOT/verification/testcases/riscv/act4/link.rvtest4k.ld}"
if [ -n "$ACT_LINK_VARIANT" ] && [ -f "$ACT_LINK_VARIANT" ]; then
  cp "$ACT_LINK_VARIANT" "$DST_CONFIG/$ACT_CORE/link.ld"
  echo "[act-gen] link variant: $ACT_LINK_VARIANT -> $DST_CONFIG/$ACT_CORE/link.ld"
elif [ -n "$ACT_LINK_VARIANT" ]; then
  echo "[act-gen] ERROR: ACT_LINK_VARIANT not found: $ACT_LINK_VARIANT" >&2
  exit 2
fi

mounts=(-v "$ACT_REPO:/work")
if [ -x "$SAIL016_DIR/bin/sail_riscv_sim" ]; then
  mounts+=(-v "$SAIL016_DIR:/sail016:ro")
  sail_path='export PATH=/sail016/bin:$PATH;'
else
  sail_path=''
  echo "[act-gen] WARNING: no Sail 0.16 at $SAIL016_DIR; ACT4 requires 0.16" >&2
fi

keep_going=''
[ "$ACT_KEEP_GOING" = 1 ] && keep_going='--keep-going'

mkdir -p "$ELF_OUT" "$ACT_CACHE/mise" "$ACT_CACHE/uv" "$ACT_CACHE/bundle" "$ACT_CACHE/home" "$(dirname "$ACT_LOG")"
mounts+=(-v "$ACT_CACHE:/cache")
# ACT4 的 run_cmd（config/act/.../run-openpif.sh）在容器内执行：ISS 必须挂进来并显式注入，
# 否则容器里既看不到宿主 logs/act/work，也没有可执行的 ISS。
mkdir -p "$ROOT/logs/act/work"
mounts+=(-v "$ROOT/logs/act/work:/act-work:ro")

# --user 0 --security-opt label=disable: rootless podman maps container root to
# the invoking user, which is the only way this bind mount is read/writable.
podman run --rm --user 0 --security-opt label=disable --network=host \
  "${mounts[@]}" -w /work \
  -e HOME=/cache/home \
  -e MISE_DATA_DIR=/cache/mise \
  -e MISE_CACHE_DIR=/cache/mise/cache \
  -e MISE_GLOBAL_CONFIG_FILE=/cache/mise/config.toml \
  -e MISE_RUBY_GITHUB_ATTESTATIONS=false \
  -e BUNDLE_PATH=/cache/bundle \
  -e UV_CACHE_DIR=/cache/uv \
  -e UV_PYTHON_INSTALL_DIR=/cache/uv/python \
  -e UV_PROJECT_ENVIRONMENT=/cache/venv \
  -e HTTPS_PROXY="${HTTPS_PROXY:-http://${EDA_PROXY:-proxy.example.com}:7898}" \
  -e HTTP_PROXY="${HTTP_PROXY:-http://${EDA_PROXY:-proxy.example.com}:7898}" \
  -e NO_PROXY="${NO_PROXY:-localhost,127.0.0.1}" \
  -e UV_HTTP_TIMEOUT=300 \
  -e ISS="${ISS:-/act-work/iss}" \
  "$ACT_IMAGE" \
  bash -c "$sail_path"'
    # The udb gem and pyjson5 both compile native extensions: gcc alone is not
    # enough (pyjson5 runs `c++`), and apt only reaches the mirrors over https
    # through this proxy.  The local act4.Containerfile image ships the whole
    # toolchain, so this branch only runs against the upstream image.
    if ! command -v gcc >/dev/null || ! command -v g++ >/dev/null || ! command -v c++ >/dev/null; then
      sed -i "s|http://archive.ubuntu.com|https://archive.ubuntu.com|g; \
              s|http://security.ubuntu.com|https://security.ubuntu.com|g" \
          /etc/apt/sources.list.d/ubuntu.sources
      apt-get update -qq && DEBIAN_FRONTEND=noninteractive \
        apt-get install -y --no-install-recommends gcc g++ libc6-dev make >/dev/null
    fi
    mise use -g ruby@3.4.12 >/dev/null 2>&1
    mise use -g uv@0.11.33 >/dev/null 2>&1
    # The udb Gemfile pins `source "https://rubygems.org", cooldown: 7`; the
    # cooldown makes bundler download the whole multi-MB compact index, which
    # crawls through the site proxy.  A mirror keeps `bundle install` to minutes
    # and its cache lives in the persistent HOME.
    if [ -n '"$ACT_GEM_MIRROR"' ]; then
      mise exec -- bundle config set --global mirror.https://rubygems.org '"$ACT_GEM_MIRROR"'
    fi
    mise exec -- uv run act config/cores/'"$ACT_CORE"'/'"$ACT_CORE"'/test_config.yaml \
      --workdir '"$WORKDIR_NAME"' --test-dir tests --jobs "${ACT_JOBS:-8}" \
      '"$keep_going"' \
      --extensions '"$ACT_EXTENSIONS" >"$ACT_LOG" 2>&1
rc=$?
tail -25 "$ACT_LOG"
if [ "$rc" -ne 0 ]; then
  echo "[act-gen] ERROR: act exited $rc (full log: $ACT_LOG; per-test logs under $ACT_REPO/$WORKDIR_NAME/$ACT_CORE)" >&2
  awk '/error:|ERROR|failed/ {print; n++} n>=20 {exit}' "$ACT_LOG" >&2
  echo "[act-gen] publishing the ELFs that were produced before the failure" >&2
fi

src="$ACT_REPO/$WORKDIR_NAME/$ACT_CORE/elfs"
if [ ! -d "$src" ]; then
  echo "[act-gen] ERROR: no ELF directory at $src" >&2
  exit 2
fi

# ACT4 mirrors the tests/ hierarchy under elfs/ (elfs/rv64i/I/*.elf), but
# utils/act_run.sh wants one flat directory.  Basenames are unique per test;
# refuse to flatten if that ever stops being true rather than dropping an ELF.
dups=$(find "$src" -name '*.elf' -printf '%f\n' | sort | uniq -d)
if [ -n "$dups" ]; then
  echo "[act-gen] ERROR: duplicate ELF basenames, cannot flatten:" >&2
  echo "$dups" >&2
  exit 2
fi

# ELF_OUT is a generated directory: drop the previous set so tests that are no
# longer selected cannot inflate the counts in utils/act_run.sh.
rm -f "$ELF_OUT"/*.elf
find "$src" -name '*.elf' -exec cp -f {} "$ELF_OUT/" \;

n=$(( $(find "$ELF_OUT" -maxdepth 1 -name '*.elf' | wc -l) ))
sv39=$(( $(find "$ELF_OUT" -maxdepth 1 -iname '*sv39*.elf' | wc -l) ))
echo "[act-gen] $n ELFs in $ELF_OUT ($sv39 sv39)"
[ "$rc" -eq 0 ] || exit "$rc"
[ "$n" -gt 0 ] || exit 2
