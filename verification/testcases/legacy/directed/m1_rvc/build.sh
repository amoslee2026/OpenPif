#!/usr/bin/env bash
# m1_rvc 构建脚本：.S → ELF → 32-bit hex（Verilator/VCS harness 装载），并用
# 本仓 Go ISS 生成 golden signature（expected.txt）。
#
# 与 m1_csr_trap/build.sh 的差别只有两处：
#   1) -march=rv64imac_zicsr —— 必须打开 C 扩展（用例本身用 `c.*` 助记符）；
#   2) 构建期断言：取指边界标签的地址偏移（跨 8B / 跨 16B 块）与镜像不越界
#      （DATA/STACK 区）。这两条是「取指边界覆盖」能否成立的**证据**，不靠
#      人工数偏移。
#
# 用法：
#   ./build.sh              # 重新生成 m1_rvc.hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-* → RISCV_PREFIX 指定的工具链。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m1_rvc.elf"
bin="$here/m1_rvc.bin"
hex="$here/m1_rvc.hex"
sig="$here/expected.txt"
src="$here/m1_rvc.S"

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
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 m1_rvc.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

assemble() {
    "${prefix}gcc" -march=rv64imac_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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

# 构建期断言（取指边界覆盖的证据 + 镜像不踩数据/栈区）
check_layout() {
    local nm="${prefix}nm"
    local -A want=( [x8c]=7:6 [x16c]=15:14 [x16t]=15:14 [x16o6]=15:6 )
    local sym addr mask val
    for sym in "${!want[@]}"; do
        addr="$("$nm" "$elf" | awk -v s="$sym" '$3 == s { print "0x" $1 }')"
        if [[ -z "$addr" ]]; then
            echo "error: 缺少取指边界符号 $sym（用例改动后需同步 build.sh）" >&2
            return 1
        fi
        mask="${want[$sym]%%:*}"
        val="${want[$sym]##*:}"
        if (( (addr & mask) != val )); then
            echo "error: $sym 的地址偏移不符：addr=0x$(printf %x "$addr")" \
                 "（& $mask 应为 $val）" >&2
            return 1
        fi
        printf 'layout: %-7s @ 0x%x（& %d == %d）\n' "$sym" "$addr" "$mask" "$val"
    done

    local end
    end="$("$nm" "$elf" | awk '$3 == "_end" { print "0x" $1 }')"
    # 数据区起点 0x8000_4000（见 m1_rvc.S 的 .equ DATA）；镜像与 signature
    # （0x80002000）之间留 12 KiB 余量，A0 节（C.LD/C.SD 立即数覆盖）已占 ~1.2 KiB。
    if [[ -n "$end" ]] && (( end > 0x80004000 )); then
        echo "error: 镜像越界到数据区：_end=0x$(printf %x "$end") > 0x80004000" >&2
        return 1
    fi
    printf 'layout: _end @ %s（< 0x80004000）\n' "${end:-n/a}"
}

# ISS 先写到临时文件：只有 ISS 正常结束时才用它覆盖 expected.txt，
# 避免超时/崩溃污染 golden。`go -C` 避免切目录。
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
check_layout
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
