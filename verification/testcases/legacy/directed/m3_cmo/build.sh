#!/usr/bin/env bash
# m3_cmo 构建脚本：.S → ELF → 32-bit hex（供 Verilator harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 与 m1_csr_trap/build.sh 的唯一差别：用例名与源文件（-march 仍为
# rv64i_zicsr —— 厂商指令在 .S 里用 .word 编码宏写出，不依赖 binutils 认识
# th.* 助记符；binutils 2.35 不支持 XThead）。
#
# 用法：
#   ./build.sh              # 重新生成 m3_cmo.hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-* → RISCV_PREFIX 指定的工具链。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m3_cmo.elf"
bin="$here/m3_cmo.bin"
hex="$here/m3_cmo.hex"
sig="$here/expected.txt"
src="$here/m3_cmo.S"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then
        echo "$RISCV_PREFIX"
        return
    fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        echo "riscv64-unknown-elf-"
        return
    fi
    echo ""
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 m3_cmo.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH：
#   站点 GCC 10.2.0 的 cc1 依赖 libmpfr.so.6，系统里没有，只有
#   `<toolchain>/compat/mpfr-4.2.1/lib` 与 xPack 的 `libexec/` 下有。
#   解析顺序：① $RISCV_PREFIX 的**绝对路径**推到 toolchain 根（`bin/` 的上一级）；
#            ② 从 PATH 里实际解析到的 gcc 反推同样的两级；③ 已知的站点绝对路径。
#   三者都不存在时保持原环境（交给用户自己 export）。
resolve_compat_lib() {
    local p="$1" gccbin
    if [[ -n "$p" ]]; then
        if [[ "$p" != /* ]]; then
            gccbin="$(command -v "${p}gcc" 2>/dev/null || true)"
            [[ -n "$gccbin" ]] && p="$gccbin"
        fi
        for cand in "$(dirname "$p")/../compat/mpfr-4.2.1/lib" \
                    "$(dirname "$p")/../libexec"; do
            [[ -d "$cand" && -f "$cand/libmpfr.so.6" ]] && { echo "$cand"; return; }
        done
    fi
    for cand in ${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/compat/mpfr-4.2.1/lib \
                ${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/libexec; do
        [[ -d "$cand" && -f "$cand/libmpfr.so.6" ]] && { echo "$cand"; return; }
    done
}
compat_lib="$(resolve_compat_lib "$prefix")"
if [[ -n "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

assemble() {
    "${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
        -T "$here/link.ld" -o "$elf" "$src"
}

gen_hex() {
    "${prefix}objcopy" -O binary "$elf" "$bin"
    python3 - "$bin" "$hex" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
out = ["@80000000"]
for i in range(0, len(data), 4):
    out.append("%08x" % int.from_bytes(data[i:i + 4], "little"))
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY
}

# ISS 先写到临时文件：只有 ISS 正常结束时才用它覆盖 expected.txt，
# 避免超时/崩溃/回归中的 ISS 输出污染 golden。`go -C` 避免切目录。
iss_rc=0
iss_sig=0
run_iss() {
    local rc=0
    timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
        --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
        --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
        --max-insn 100000 --sig "$sig.tmp" --quiet || rc=$?
    [[ -f "$sig.tmp" ]] && iss_sig=1
    return $rc
}

assemble
gen_hex

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (ISS skipped)"
    exit 0
fi

run_iss; iss_rc=$?
if (( iss_rc == 0 )) && (( iss_sig == 1 )); then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex, $sig"
    exit 0
fi

if (( iss_sig == 0 || iss_rc == 124 )) || [[ ! -f "$sig" ]]; then
    echo "warning: ISS 不可用或首个 golden 尚未生成；保留既有 expected.txt（若存在）" >&2
    echo "built $hex（未更新 expected.txt）"
    exit 0
fi

echo "warning: ISS 运行结果为 FAIL（可能是 ISS 回归，非用例问题）；保留既有 expected.txt" >&2
echo "built $hex（未更新 expected.txt）"
exit 1
