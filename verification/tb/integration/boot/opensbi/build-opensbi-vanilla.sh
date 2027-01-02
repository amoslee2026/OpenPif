#!/usr/bin/env bash
# build-opensbi-vanilla.sh — 从 PifSim 的 f1 OpenSBI 树派生「vanilla + DBCN 探针/修复」固件
#
# 背景（I-BOOT-KERNEL）：
#   * f1 固件在 `firmware/fw_base.S` 里加了 SMPEN(`csrw 0x7f3`) 的相干窗口，current main
#     的 RTL 未实现该自定义 CSR ⇒ S 态内核入口前 `mcause=2`（0x8000_0424）。vanilla 用
#     `fw_base.S.orig-f1` 回退。
#   * 内核用 SBI DBCN（ext 0x10）作为早期控制台；OpenSBI 的
#     `sbi_ecall_dbcn_register_extensions()` 在 console 未初始化时直接 return 0 ⇒ 整条扩展
#     不注册 ⇒ 内核每个 DBCN ecall 都拿 NOT_SUPPORTED、零输出。改为始终注册（handler 内
#     再按 console 是否存在决定行为）。
#
# 用法： bash verification/tb/integration/boot/opensbi/build-opensbi-vanilla.sh [src_tree] [out_dir]
#   默认 src_tree=${OPENPIF_SIM:-$HOME/thead/PifSim}/temp/opensbi-f1/opensbi（只读，不改）
#   产物：<out>/fw_dynamic.elf（供 utils/run_boot_verilator.sh --img 使用）
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-${OPENPIF_SIM:-$HOME/thead/PifSim}/temp/opensbi-f1/opensbi}
WORK=${2:-$TMPDIR/OpenPif/opensbi-vanilla}
TC=${OPENSBI_TC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V3.0.1/bin/riscv64-unknown-elf-}

if [ ! -d "$WORK" ]; then
  cp -a "$SRC" "$WORK"
fi
cp -f "$WORK/firmware/fw_base.S.orig-f1" "$WORK/firmware/fw_base.S"
# DBCN：始终注册 + 探针（幂等：已打过则跳过）
python3 - "$WORK/lib/sbi/sbi_ecall_dbcn.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """	if (!sbi_console_get_device())
		return 0;

	return sbi_ecall_register_extension(&ecall_dbcn);"""
new = """	/* I-BOOT-KERNEL：注册早于 console 初始化时原判断会让整条 DBCN 扩展不注册 */
	return sbi_ecall_register_extension(&ecall_dbcn);"""
if old in s:
    s = s.replace(old, new, 1)
    open(p, "w").write(s)
    print("dbcn always-register: offline")
else:
    print("dbcn always-register: already offline or pattern missing")
PY
# 03：sbi_ecall_handler 探针（前 32 次 extid/funcid/a0-a2/mepc 与返回值）——幂等
if patch -d "$WORK" -p1 -N -s --dry-run -i "$HERE/03-ecall-trace.patch" >/dev/null 2>&1; then
  patch -d "$WORK" -p1 -N -s -i "$HERE/03-ecall-trace.patch"
  echo "[opensbi] ecall trace: offline"
else
  echo "[opensbi] ecall trace: already applied (skip)"
fi
# 复制来的源树可能带上一轮 build/ 的 .o（fw_base.o 仍是 f1 的 SMPEN 版本）；
# make 只看时间戳，cp -f 后仍可能判定对象"未过期" ⇒ 必须清场重建，否则
# 产出的 fw_dynamic.elf 里 `csrw msmpr` 仍在、SMPEN 非法指令陷阱复现。
make -C "$WORK" clean >/dev/null 2>&1 || true
make -C "$WORK" CROSS_COMPILE="$TC" PLATFORM=generic PLATFORM_RISCV_ISA=rv64imafdc \
     FW_DYNAMIC=y -j "$(nproc)" 
echo "[opensbi] fw_dynamic.elf = $WORK/build/platform/generic/firmware/fw_dynamic.elf"
