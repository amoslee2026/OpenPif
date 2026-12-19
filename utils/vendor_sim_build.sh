#!/usr/bin/env bash
# vendor_sim_build.sh — vendor TB（tb_vendor_core）Verilator 二进制的唯一构建入口
#
# 为什么单独成文件：本机 PASS 判据（run_vendor_tb.sh --local）与定向用例
# （utils/run_directed_case.sh）必须跑**同一份**二进制；否则「定向 PASS」不代
# 表 coverage 通道（VCS + 同一 TB）看到的行为。源码指纹没变就复用，变了就重编
# （I-484：拒绝用旧二进制冒充当前树的结果）。
#
# 用法（source）:
#   . utils/vendor_sim_build.sh
#   sim=$(vendor_sim_build <builddir> <logfile>) || exit 3
#
# 环境变量（与 run_vendor_tb.sh 同口径）:
#   XINIT=1            4 态 X 近似构建（分目录 vsim_x/）
#   QY_RTL_DEFINES     RTL 宏注入串（分目录 vsim_d<hash>/）
#   VX_CFLAGS          模型优化级（默认 -O3）
#   OFFICIAL_VERILATOR_JOBS  verilator -j（默认 8）
# 退出码: 0 = 二进制可用且与当前源码同源；3 = 编译失败/指纹不符。
vendor_sim_build() {
    local builddir=${1:?builddir} logf=${2:?logfile}
    local xinit=${XINIT:-0}
    local vx_cflags=${VX_CFLAGS:--O3}
    local jobs=${OFFICIAL_VERILATOR_JOBS:-8}
    local root; root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    local -a vxopts=()
    local simbin files fhdr vb_srcs vfp vfpf need_build

    simbin=$builddir/vsim/vendor_sim
    if [ "$xinit" = "1" ]; then
        simbin=$builddir/vsim_x/vendor_sim
        vxopts=(--x-assign unique --x-initial unique --x-initial-edge)
    fi
    [ -n "$vx_cflags" ] && vxopts+=(-CFLAGS "$vx_cflags")
    if [ -n "${QY_RTL_DEFINES:-}" ]; then
        local -a qydefs=()
        read -r -a qydefs <<< "$QY_RTL_DEFINES"
        vxopts+=("${qydefs[@]}")
        local dh; dh=$(printf '%s' "$QY_RTL_DEFINES" | md5sum | cut -c1-8)
        simbin=$builddir/vsim_d$dh/vendor_sim
    fi

    files="$(cd "$root" && find rtl -name '*_pkg.sv' | sort) $(cd "$root" && find rtl -name '*.sv' ! -name '*_pkg.sv' | sort)"
    fhdr="$(cd "$root" && find rtl -name '*.svh' | sort)"
    vb_srcs="verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $files"
    vfp=$( { cd "$root" && for f in $vb_srcs $fhdr; do stat -c '%n %s %Y' "$f"; done; printf '%s\n' "${vxopts[@]:-}"; } | md5sum | cut -d' ' -f1 )
    vfpf=$(dirname "$simbin")/.src_fp
    need_build=0
    [ -x "$simbin" ] || need_build=1
    if [ -f "$vfpf" ] && [ "$(< "$vfpf")" = "$vfp" ]; then :; else need_build=1; fi
    # 并发互斥（2026-12-08）：directed 用例并行跑时多个进程同时编译同一 simbin，
    # Verilator/g++ 会互相写坏 PCH 与对象（观测为"轮换假红"）。按 simbin 目录加 flock：
    # 先拿锁再判 need_build（等锁期间别人可能已编好 ⇒ 直接复用）。
    mkdir -p "$(dirname "$logf")" 2>/dev/null || true
    local _lockf="$root/temp/locks/vendor_sim_$(printf '%s' "$(dirname "$simbin")" | md5sum | cut -c1-8).lock"
    mkdir -p "$(dirname "$_lockf")" 2>/dev/null || true
    exec 7>"$_lockf"
    flock -w "${OFFICIAL_BUILD_LOCK_WAIT:-1800}" 7 || { printf '[vendor_sim_build] ERROR: build lock timeout\n' >&2; return 3; }
    need_build=0
    [ -x "$simbin" ] || need_build=1
    if [ -f "$vfpf" ] && [ "$(< "$vfpf")" = "$vfp" ]; then :; else need_build=1; fi
    if [ "$need_build" -eq 1 ]; then
        mkdir -p "$(dirname "$simbin")" "$(dirname "$logf")"
        printf '[vendor_sim_build] Verilator 编译 vendor TB -> %s（源码指纹变化或二进制缺失，XINIT=%s）\n' \
            "$(dirname "$simbin")" "$xinit" >&2
        # 原子发布（2026-12-08）：先编到 vendor_sim.new，成功后 mv -f 替换，
        # 避免重编期间写正在执行的 vendor_sim（ETXTBSY / 结果被破坏）。
        local _newname=vendor_sim.new
        ( cd "$root" && verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
            "${vxopts[@]}" --top-module tb_vendor_core -j "$jobs" \
            -Mdir "$(dirname "$simbin")" -o "$_newname" \
            verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $files ) \
            > "$logf" 2>&1 \
            || { printf '[vendor_sim_build] FATAL: Verilator 编译失败（%s）\n' "$logf" >&2; rm -f "$(dirname "$simbin")/$_newname" 2>/dev/null; return 3; }
        mv -f "$(dirname "$simbin")/$_newname" "$simbin" \
            || { printf '[vendor_sim_build] FATAL: 原子发布失败（%s）\n' "$simbin" >&2; return 3; }
        printf '%s\n' "$vfp" > "$vfpf"
    fi
    if ! { [ -f "$vfpf" ] && [ "$(< "$vfpf")" = "$vfp" ]; }; then
        printf '[vendor_sim_build] FATAL: %s 与当前源码指纹不符；拒绝出结果（I-484）\n' "$simbin" >&2
        return 3
    fi
    printf '%s' "$simbin"
    return 0
}
