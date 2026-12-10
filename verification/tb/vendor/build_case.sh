#!/usr/bin/env bash
# build_case.sh — 用厂商 tests/lib/Makefile + 厂商 A 工具链编译 vendor_tb 的 19 个用例
#
# 与厂商 `make buildcase CASE=xxx` 的差异（逐条对应 spec/design/assumptions.md A-134）：
#   1) TOOL_EXTENSION 指向仓外 厂商 A-900 gcc（厂商脚本里的 仓根/<repo>/.../ 不可用）；
#   2) 追加 `-mcmodel=medany`：镜像链在 0x8000_0000，medlow 的 lui/addi 会截断；
#   3) 链接脚本换成 verification/tb/vendor/linker_hp.lcf（整幅镜像 +0x8000_0000，见该文件头）；
#      `--link=low`（或 LINK_LOW_CASES 里的用例）改用 verification/tb/vendor/linker_hp_low.lcf：
#      厂商地址图（.text 0x0 / 栈 0xee000）。理由见 verification/tb/vendor/linker_hp_low.lcf 头注释；
#      该模式下 ELF 的 entry/base 由 <case>.json 交给 runner 传 +boot_pc/+hex_base。
#   4) 启动文件默认用 verification/tb/vendor/crt0_hp.s（去掉 4 个本核未实现的厂商 CSR 写）；
#      `--crt0=vendor` 可切回厂商 crt0.s，用于留证；
#   5) 不生成 .pat（Srec2vmem 未随仓分发）：直接留 ELF，由 elf2hex.py 展开成 TB 的
#      稀疏字节 hex；因此不构建 .pat 目标。
#
# 用法:
#   bash verification/tb/vendor/build_case.sh <case> [--crt0=vendor|hp] [--link=auto|low|high] [--out=DIR]
#   bash verification/tb/vendor/build_case.sh --list            # 19 个厂商用例
#   bash verification/tb/vendor/build_case.sh --list-probes     # 台账探针（I-99 / I-101）
#
# 产物: <out>/<case>.elf、<out>/<case>.hex、<out>/<case>.json、<out>/build.log
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/../../.." && pwd) || exit 2
VENDOR=$ROOT/vendor_tb
# 工作树里没有 vendor_tb/（不入库）：回落到主 checkout 的同一棵树，否则 全量例全 BLOCKED
if [ ! -d "$VENDOR/tests/lib" ]; then
  _main_wt=$(git -C "$ROOT" worktree list --porcelain 2>/dev/null | awk 'NR==1{sub(/^worktree +/,""); print}')
  if [ -n "${_main_wt:-}" ] && [ -d "$_main_wt/vendor_tb/tests/lib" ]; then
    VENDOR=$_main_wt/vendor_tb
    echo "[build_case] 注意: $ROOT/vendor_tb 不存在，回落主 checkout 的 $VENDOR" >&2
  fi
fi
[ -d "$VENDOR/tests/lib" ] || { echo "[build_case] 错误: 找不到厂商树 vendor_tb/tests/lib（主 checkout 也没有）" >&2; exit 2; }
LIB=$VENDOR/tests/lib
OFF=$ROOT/verification/tb/vendor
. "$ROOT/utils/paths.sh" 2>/dev/null || true

# I-274（2026-12-02）：厂商 `didt_wfi_novec` 的 ISR `INTS5_BEGIN` 用 `csrr x1, sip`
#   借用 `ra`(x1) 且不保存；中断落进调用方 `jal x1, FUNC … ret` 窗口时，`ret` 会用
#   x1=sip(=0) 跳到 0（单指令自环，official TB 报 stuck self-loop）。
#   补丁入库在 `verification/tb/vendor/patches/`，构建前**幂等**应用；应用失败即硬错误——不允许
#   悄悄退回未打补丁的语料（撤销/`.orig` 备份见该目录 README）。
_apply_vendor_patches() {
  local p="$OFF/patches/I-274-didt-wfi-ra.patch"
  local f="$VENDOR/tests/cases/DIDT/didt_wfi_novec/didt1core_wfi_novec.s"
  [ -f "$p" ] && [ -f "$f" ] || return 0
  if grep -q 'csrr[[:space:]]*x8, sip' "$f"; then return 0; fi   # 已打（幂等）
  patch -s -p1 -d "$VENDOR" < "$p" || {
    echo "[build_case] 错误: I-274 语料补丁应用失败（$p -> $f）" >&2; exit 3; }
}

# 非叶 PTE 的 A/D（2026-12-04）：厂商 Sv39 建表宏把**非叶** PTE 写成 `0xc1`
#   （V|A|D）。非叶 A/D 是特权规范 1.12 §4.3.2 的保留位（Sail/ACT 判 page fault）；
#   RTL 交付态 `MMU_NONLEAF_AD_FAULT=1` ⇒ 不打补丁时 smoke_bus 在第一次取指/访存
#   就吃 page fault（实测 FAIL 11,608 拍）。补丁只把非叶 PTE 的 `0xc1` 改成 `0x1`；
#   叶子 PTE 用 `\FLAG`，不受影响。幂等：已无 `0xc1` 立即返回。
_apply_vendor_patch_nonleaf_ad() {
  local p="$OFF/patches/nonleaf-pte-ad.patch"
  local f="$VENDOR/tests/lib/core_mmu.s"
  [ -f "$p" ] || return 0
  [ -f "$f" ] || return 0
  if ! grep -qE '^[[:space:]]*li[[:space:]]+x13,[[:space:]]*0xc1' "$f"; then return 0; fi
  patch -s -p1 -d "$VENDOR" < "$p" || {
    echo "[build_case] 错误: 非叶 PTE A/D 语料补丁应用失败（$p）" >&2; exit 3; }
}
_apply_vendor_patches
_apply_vendor_patch_nonleaf_ad


# 工具链路径唯一来源：utils/paths.sh 的 QY_TOOLCHAIN（换机只改那一处）
TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }

# case -> "子目录|FILE|需要 clib+newlib(yes/no)|额外 CFLAGS"
declare -A CASES=(
  [max_power_novec]="max_power/max_power_novec|max1core_novec.s|no|"
  [dynamic_freq]="dynamic_freq|dynamic_freq|yes|"
  [ISA_AMO]="ISA/ISA_AMO|ct_lsu_amo_basic_smart.s|no|"
  [smoke_bus]="smoke/bus_smoke|ct_bus_smoke.s|no|"
  [debug]="debug|OpenPif_DEBUG_PATTERN.s|no|"
  [ISA_THEAD]="ISA/ISA_THEAD|isa_thead_smoke.s|no|"
  [max_power_multicore_novec]="max_power/max_power_multicore_novec|max_power_multicore_novec.s|no|"
  [cache_op]="cache/idcache_oper|ct_idcache_oper.s|no|"
  [ISA_FP]="ISA/ISA_FP|ct_fpu_smoke.s|no|"
  [ISA_IMAC]="ISA/ISA_IMAC|ct_imac_smoke.s|no|"
  [coremark]="coremark|core_main.c|yes|-O3 -static -funroll-all-loops -finline-limit=500 -fgcse-sm -fno-schedule-insns -DITERATIONS=10000"
  [didt_wfi_novec]="DIDT/didt_wfi_novec|didt1core_wfi_novec.s|no|"
  [hello_world]="hello_world|hello_world.c|yes|"
  [MMU]="MMU|ct_mmu_basic.s|no|"
  [csr]="csr|ct_csr_operate.s|no|"
  [ISA_BARRIER]="ISA/ISA_BARRIER|ct_lsu_barrier_smart.s|no|"
  [plic_int]="interrupt/int_smoke|ct_plic_int_smoke.s|no|"
  [didt_nop_novec]="DIDT/didt_nop_novec|didt1core_nop_novec.s|no|"
  [sleep]="sleep|sleep_test.c|yes|"
  # ---- 台账探针（不属于 全量例官方语料；源码在 verification/tb/vendor/cases，前缀 @）----
  [i99_csr_ext]="@i99_csr_ext|i99_csr_ext.s|no|"
  [i106_csr_dbg]="@i106_csr_dbg|i106_csr_dbg.s|no|"
  [i101_rev]="@i101_rev|i101_rev.s|no|"
  [i101_cmo]="@i101_cmo|i101_cmo.s|no|"
  [i100_unalign]="@i100_unalign|i100_unalign.s|no|"
)
# 探针清单（`--list-probes`）
PROBE_ORDER=(i99_csr_ext i106_csr_dbg i101_rev i101_cmo i100_unalign)
# 编译 profile：plain = 不含 xthead*（C 用例；gcc 不会生成 MemIdx/addsl 等
# 本核未实现的编码，且自动选 rv64imafdc/lp64d 的普通 libc）；xthead = 厂商原
# -march（asm 用例需要 `sync`/`th.*`/`dcache.call` 才能汇编）
declare -A PROFILE=(
  [hello_world]=plain
  [coremark]=plain
  [dynamic_freq]=plain
  [i99_csr_ext]=plain
  [i106_csr_dbg]=plain
  [i100_unalign]=plain
)

# 稳定顺序（与 setup/smart_cfg.mk CASE_LIST 一致）
CASE_ORDER=(max_power_novec dynamic_freq ISA_AMO smoke_bus debug ISA_THEAD
            max_power_multicore_novec cache_op ISA_FP ISA_IMAC coremark
            didt_wfi_novec hello_world MMU csr ISA_BARRIER plic_int
            didt_nop_novec sleep)

# 必须按**厂商地址图**（低地址）链接的用例。
#   判据：用例自己构造页表/依赖自身链接地址落在它写的映射里，且**不写**镜像 PC 所在的
#   高地址映射。现有两条（都只是把镜像放回厂商 ORIGIN；不改用例源码、不预置 PTE、不放宽权限）：
#   * MMU：只写 `MMU_PTW_1G 0x0,0x0,0xef,0x0`（VPN2=0 的 1G 叶 root[0]），随后 mret 到 S 态
#     继续取指；只有镜像落在 [0,1 GiB) 内它自己的页表才覆盖自己的 PC。厂商
#     `tests/lib/linker.lcf:3` 就是 ORIGIN=0x0。
#   * smoke_bus：运行期用 `MMU_PTW_4K 0x0..0x1f / 0x100..0x107` 自建 4 KB 页表（只覆盖
#     VPN2=0；厂商镜像里 `CPU0_S` 在 0x21b8~0x27f8），随后 mret 进 S 态继续取指/访存，
#     S 段数据 VA 也是厂商低 PA 语义（0x100000..0x107xxx）。高地址链接（默认 +0x8000_0000）
#     下 `CPU0_S=0x800027f8` 的 VPN2=2 无映射 ⇒ S 态首取指即 cause=0xc。
#     证据链（PTW 读回、L2/BUS 计数、厂商 linker 直接对照）见 `verification/tb/vendor/TRIAGE.md`。
declare -A LINK_LOW_CASES=( [MMU]=1 [smoke_bus]=1 )

usage() { sed -n '2,22p' "$SELF" | sed 's/^# \{0,1\}//'; }

CASE=""; CRTC0="hp"; OUT=""; LINK="auto"
while [ $# -gt 0 ]; do
  case "$1" in
    --list) printf '%s\n' "${CASE_ORDER[@]}"; exit 0 ;;
    --list-probes) printf '%s\n' "${PROBE_ORDER[@]}"; exit 0 ;;
    --crt0=*) CRTC0=${1#--crt0=} ;;
    --link=*) LINK=${1#--link=} ;;
    --out=*)  OUT=${1#--out=} ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown arg $1" >&2; exit 2 ;;
    *) CASE=$1 ;;
  esac
  shift
done
[ -z "$CASE" ] && { usage; exit 2; }
[ -z "${CASES[$CASE]+x}" ] && { echo "unknown case '$CASE' (try --list)" >&2; exit 2; }
[ -x "$TC/bin/riscv64-unknown-elf-gcc" ] || { echo "toolchain not found: $TC" >&2; exit 3; }

IFS='|' read -r SUB FILE NEEDLIB EXTRA <<< "${CASES[$CASE]}"
PROF=${PROFILE[$CASE]+${PROFILE[$CASE]}}; PROF=${PROF:-xthead}
# 地址图：auto 时按 LINK_LOW_CASES 表（见上）
if [ "$LINK" = "auto" ]; then
  if [ -n "${LINK_LOW_CASES[$CASE]+x}" ]; then LINK=low; else LINK=high; fi
fi
case "$LINK" in
  low)  LCF="$OFF/linker_hp_low.lcf"; IMG_BASE=0 ;;
  high) LCF="$OFF/linker_hp.lcf";     IMG_BASE=0x80000000 ;;
  *) echo "bad --link=$LINK (auto|low|high)" >&2; exit 2 ;;
esac
[ -z "$OUT" ] && OUT=$ROOT/logs/vendor_tb/build/$CASE
mkdir -p "$OUT"
W=$OUT/work
mkdir -p "$W"

# ---- 用例源码 + tests/lib（厂商 buildcase 的同款拷贝规则）-------------------
if [ "${SUB#@}" != "$SUB" ]; then
  # 台账探针：源码在 verification/tb/vendor/cases/<name>/
  cp -f "$OFF/cases/${SUB#@}"/* "$W"/ 2>/dev/null
else
  cp -f "$VENDOR/tests/cases/$SUB"/* "$W"/ 2>/dev/null
fi
cp -f "$LIB"/*.s "$LIB"/*.S "$LIB"/*.h "$LIB"/Makefile "$W"/ 2>/dev/null
# I-517 密封：厂商 Makefile 的 `OBJECTS = $(SSRC…)$(sSRC…)$(CSRC…)` 顺序来自 `$(wildcard)`，
# 即**目录项顺序** ⇒ `work/` 复用后链接顺序漂移 ⇒ `.text` 布局漂移 ⇒ 同程序 ELF 拍数差 ±9%
# （实测 hello_world 3888 / 4244 / 4348）。在这里把顺序固定为字典序（$(sort) 只排序、不改集合，
# 不会引入重复 .o；外部传 `OBJECTS=`/`CSRC=` 反而会与 Makefile 自身推导叠加成重复定义）。
if [ -f "$W/Makefile" ] && ! grep -q 'OBJECTS = $(sort ' "$W/Makefile"; then
  sed -i 's|^OBJECTS = \(.*\)$|OBJECTS = $(sort \1)|' "$W/Makefile"
fi
if [ "$NEEDLIB" = "yes" ]; then
  cp -f "$LIB"/clib/*.c "$LIB"/clib/*.h "$W"/ 2>/dev/null
  # 厂商 clib 同时带 uart.c 与 uart_A280.c（同名符号）；本核平台走 uart.c（A-134）
  [ -f "$W/uart_A280.c" ] && mv -f "$W/uart_A280.c" "$W/uart_A280.c.off"
  [ -f "$W/uart_A280.h" ] && mv -f "$W/uart_A280.h" "$W/uart_A280.h.off"
  [ -f "$W/config_A280.h" ] && mv -f "$W/config_A280.h" "$W/config_A280.h.off"
  cp -f "$LIB"/newlib_wrap/*.c "$LIB"/newlib_wrap/*.h "$W"/ 2>/dev/null
fi

# ---- 启动文件 / 链接脚本 ---------------------------------------------------
case "$CRTC0" in
  hp)     cp -f "$OFF/crt0_hp.s" "$W/crt0.s" ;;
  vendor) cp -f "$LIB/crt0.s"    "$W/crt0.s" ;;
  *) echo "bad --crt0=$CRTC0 (hp|vendor)" >&2; exit 2 ;;
esac
# XTheadCmo 的 `sync` 家族（opcode 0x0b 的 0x0180_000b / 0x0190_000b / ...）本核
# 译码未实现（rtl/decode 只有 SYSTEM 域屏障），而厂商 `sync` 是**全屏障**语义。
# 按 A-134 的「数值等价编码」口径，在拷进 work/ 的汇编源里把 mnemonic 映射成
# 本核已实现的等价屏障：sync.i→fence.i、其它 sync*→fence（单 hart 下 fence 强于
# sync.s）。只改 work/ 里的副本，厂商语料本身不动。
for f in "$W"/*.c; do
  # C 里的内联汇编字符串（`asm("sync\n\t")`）同样要映射；只匹配字符串字面量里的
  # `sync` + 转义换行，避免误伤 C 标识符
  [ -f "$f" ] || continue
  sed -i -E 's/\bsync(\\n)/fence\1/g' "$f"
done
for f in "$W"/*.s "$W"/*.S "$W"/*.h; do
  [ -f "$f" ] || continue
  sed -i -E \
    -e 's/\bsync\.is\b/@QYSYNCIS@/g' \
    -e 's/\bsync\.i\b/@QYSYNCI@/g' \
    -e 's/\bsync\.s\b/@QYSYNCS@/g' \
    -e 's/\bsync\b/@QYSYNC@/g' \
    -e 's/@QYSYNCIS@/fence.i ; fence/g' \
    -e 's/@QYSYNCI@/fence.i/g' \
    -e 's/@QYSYNCS@/fence/g' \
    -e 's/@QYSYNC@/fence/g' "$f"
done
cp -f "$LCF" "$W/linker.lcf"

# ---- 编译（厂商 Makefile，参数等价替换）-----------------------------------
# -march 与 OPENPIF as-built ISA 对齐（差异逐条见 spec/design/assumptions.md A-134）：
#   plain profile：不带 xthead*，也不带 zfh/zfa/zcb —— gcc 因此不会生成
#     XTheadMemIdx(`lbuib`/`lurbu`)/CondMov/`addsl`/Zcb(`c.lbu`) 等本核未实现的编码
#     （ENABLE_ZC=1 已默认开启，c.lbu 等 Zcb 合法；x thead 编码 rtl/decode
#     未实现），并自动选中 rv64imafdc/lp64d 的普通 libc（厂商 multilib
#     rv64imafdcv_zfh_xtheadc/lp64d 的 libc 本身带 MemIdx）。
#   xthead profile：厂商 `-mtune=c920` 删除、`_zcb` 删除，其余扩展原样（asm 用例
#     必须能汇编 `sync`/`th.*`/`dcache.call`），再用 `-mno-*` 关掉 gcc 主动生成
#     的 厂商 A 专用编码；libc 显式指向普通 multilib。
MARCH_PLAIN="-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64d -mcmodel=medany"
MARCH_XT="-mno-ldi -mno-ldd -mno-ldr -mno-condmv -mno-ext -mno-rev -mno-mula \
 -mno-addsl -mno-addsluw -mno-srri -mno-srriw -mno-ipush -mno-fldr -mno-fclass \
 -mno-fmvhw32 -march=rv64imafdcv_zicbom_zicbop_zicboz_zicond1p0_zihintntl0p2_zihintpause_zawrs_zfa0p1_zfbfmin0p8_zfh_zca_zcd_zba_zbb_zbc_zbs_zvfbfmin0p8_zvfbfwma0p8_svinval_svpbmt_xtheadc_xtheadvdot -mabi=lp64d -mcmodel=medany"
if [ "$PROF" = "plain" ]; then MARCH=$MARCH_PLAIN; else MARCH=$MARCH_XT; fi
CFLAGS="$MARCH -c ${EXTRA:--O2} --specs=nano.specs"
LINKFLAGS="-Tlinker.lcf -nostartfiles $MARCH"
[ "$PROF" = "xthead" ] && LINKFLAGS="$LINKFLAGS -L$TC/riscv64-unknown-elf/lib/rv64imafdc/lp64d"
# I-517（2026-11-29）：厂商 Makefile 用 `$(wildcard *.c)` 决定链接顺序，wildcard 返回
# **目录项顺序**（非字典序），`work/` 又多轮复用 ⇒ `.text` 布局漂移 ⇒ 同程序不同 ELF 的
# 拍数差 ±9%（实测 hello_world 3888/4244/4348）。
# ⚠ 2026-11-29 尝试过两种"外面传排序变量"的封法，**都失败**：传 `OBJECTS=` 或传
# `SSRC/sSRC/CSRC` 都会让链路里出现重复 .o（ld 报
# `multiple definition of ck_uart_putc; uart.o ... first defined here`），因为厂商 clib 与
# newlib_wrap 里有多个同名对象参与，外部覆盖与 Makefile 自身的推导叠加。
# ⇒ 封法改为**在拷进来的 Makefile 副本上把 OBJECTS 加 $(sort)**（见下方 sed），
# 这样推导权仍在 Makefile、只是把顺序确定下来。
(
  cd "$W" || exit 1
  make -s "$FILE.elf" \
       CPU_ARCH_FLAG_0=c920 ENDIAN_MODE=little-endian \
       CASENAME="$CASE" FILE="$FILE" \
       TOOL_EXTENSION="$TC/bin/" \
       CFLAGS="$CFLAGS" LINKFLAGS="$LINKFLAGS"
) > "$OUT/build.log" 2>&1
rc=$?
[ -f "$W/$FILE.elf" ] || { echo "BUILD FAIL $CASE (rc=$rc, see $OUT/build.log)" >&2; exit 1; }
mv -f "$W/$FILE.elf" "$OUT/$CASE.elf"
# --base 与链接地址同源；--json 把 entry/base 交给 runner 生成 +boot_pc/+hex_base。
python3 "$OFF/elf2hex.py" "$OUT/$CASE.elf" "$OUT/$CASE.hex" \
    --base "$IMG_BASE" --json "$OUT/$CASE.json" >> "$OUT/build.log" 2>&1 || {
  echo "ELF2HEX FAIL $CASE" >&2; exit 1; }
echo "BUILD OK $CASE (link=$LINK base=$IMG_BASE) -> $OUT/$CASE.elf"
