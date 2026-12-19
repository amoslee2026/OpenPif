#!/usr/bin/env python3
"""elf2hex.py — ELF64 (RISC-V bare-metal) → $readmemh 稀疏字节镜像

用法: elf2hex.py <elf> <out.hex> [--base 0x80000000] [--json out.json]

输出格式（Verilog $readmemh，目标数组是 `logic [7:0] mem [0:MEM_BYTES-1]`）：
    @<hex 字节偏移>
    <b0> <b1> ... （每行 16 字节）
    ...
`@addr` 中的地址是**相对 DRAM 基址的字节偏移**，即 PA - base。
同时写 sidecar JSON（entry/base/字节数/段表），供 runner 取 boot_pc 与统计。
"""
import json
import struct
import sys


def parse_elf(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise SystemExit(f"{path}: not a little-endian ELF64")
    e_entry, e_phoff = struct.unpack_from("<QQ", data, 0x18)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 0x36)
    segs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, _ = \
            struct.unpack_from("<IIQQQQQQ", data, off)
        if p_type == 1 and p_filesz:          # PT_LOAD
            segs.append((p_vaddr, data[p_offset:p_offset + p_filesz], p_memsz))
    return e_entry, segs


def main(argv):
    if len(argv) < 3:
        raise SystemExit(__doc__)
    elf, out = argv[1], argv[2]
    base = 0x8000_0000
    jout = None
    i = 3
    while i < len(argv):
        if argv[i] == "--base":
            base = int(argv[i + 1], 0); i += 2
        elif argv[i] == "--json":
            jout = argv[i + 1]; i += 2
        else:
            raise SystemExit(f"unknown arg {argv[i]}")
    entry, segs = parse_elf(elf)
    # 选择镜像基址：优先用传入值；若段低于 base，报错（说明链接脚本没换）
    lo = min(v for v, _, _ in segs)
    if lo < base:
        raise SystemExit(f"{elf}: segment vaddr {lo:#x} below base {base:#x}")
    with open(out, "w") as f:
        for vaddr, blob, memsz in sorted(segs):
            f.write(f"@{vaddr - base:x}\n")
            for k in range(0, len(blob), 16):
                f.write(" ".join(f"{b:02x}" for b in blob[k:k + 16]) + "\n")
            zero = memsz - len(blob)
            if zero > 0:
                # .bss 之类：显式写 0（DRAM 未初始化字节在 Verilator 里是 x）
                pos = vaddr + len(blob)
                while zero > 0:
                    n = min(16, zero)
                    f.write(f"@{pos - base:x}\n")
                    f.write(" ".join(["00"] * n) + "\n")
                    pos += n; zero -= n
    meta = {
        "elf": elf,
        "entry": entry,
        "base": base,
        "bytes": sum(len(b) for _, b, _ in segs),
        "mem_bytes": sum(m for _, _, m in segs),
        "segments": [{"vaddr": v, "filesz": len(b), "memsz": m} for v, b, m in segs],
    }
    if jout:
        with open(jout, "w") as f:
            json.dump(meta, f, indent=2)
    print(f"elf2hex: {elf} entry={entry:#x} base={base:#x} "
          f"bytes={meta['bytes']} mem={meta['mem_bytes']} -> {out}")


if __name__ == "__main__":
    main(sys.argv)
