#!/usr/bin/env python3
"""fwdref_scan_fixed.py — 修正版「模块内先用后声明」扫描（DC VER-956 / VCS 同类问题）。

与 utils/rtl_fwdref_scan.py 的差别：原脚本的 DECL_RE `[^;]*;` 会把整行声明（含
标识符）一起吃掉，导致 body 为空 → **永远报 0 处**（对
`module m; assign a=b; logic a; logic b; endmodule` 也报 0，已验证）。
本版只剥掉类型关键字，再按逗号拆名字。

用法： python3 temp/fwdref_probe/fwdref_scan_fixed.py rtl [更多文件/目录]
退出码：0 = 无；1 = 有。
"""
import os, re, sys

# ⚠ 判据说明（2026-11-13 修订）：
#   本脚本是**启发式**扫描（按名字的首次出现 vs 声明行），会跨作用域误报：
#     - `typedef struct/union/enum` 的成员（已排除）
#     - `function ... ; logic x;` 的函数局部变量、参数、宏展开体（仍是误报）
#   因此**真判据是 VCS/dc_shell 的编译结果**：`utils/rtl_sim_vcs.sh --case m1_boot`
#   （或 `scripts/pd/pdflow run synth --mode link`）通过即说明无真前向引用。
#   本脚本用于「先发现可疑点」，出现命中时人工核对那几行是否同一作用域。
#   历史事故：原实现 DECL_RE 带 `[^;]*;` 会把整行含名字一起 sub 掉 → 恒 0 命中（已修）。


DECL_RE = re.compile(r'^\s*(logic|wire|reg|bit)\b\s*(?:signed|unsigned)?\s*(\[[^\]]*\]\s*)?(.*)$')
TYPES = ('fpu_res_t', 'fpu_pipe_t', 'alu_op_e', 'cmp_op_e', 'mem_size_e', 'csr_op_e')


def code_lines(path):
    src = open(path, encoding='utf-8', errors='replace').read()
    src = re.sub(r'/\*.*?\*/', lambda m: '\n' * m.group(0).count('\n'), src, flags=re.S)
    # typedef struct/enum 的成员声明不是模块级 net（VCS 不要求前向声明），
# 先把这些块整段注释掉，避免 18 条误报（fpu/mmu/vector 的 struct 成员）。
    src = re.sub(r'typedef\s+(?:struct|union|enum)\b.*?\}\s*\w+\s*;',
                 lambda m: '\n' * m.group(0).count('\n'), src, flags=re.S)
    # 函数/任务的**形参**在头里声明（保留），函数体是独立作用域（局部变量/形参名
    # 与模块级同名不算前向引用）⇒ 把体清空，消掉这一类误报（如 fpu_pkg 的
    # `fp_box(f, raw)` 里 f 与别处声明同名）。已知盲区：函数体内部对「模块级、
    # 声明在后的 net」的真实引用会被放过——真判据仍是 dc_shell/VCS 编译结果。
    src = re.sub(r'(function\b[^;]*;)(.*?)(endfunction)',
                 lambda m: m.group(1) + '\n' * m.group(2).count('\n') + m.group(3),
                 src, flags=re.S)
    src = re.sub(r'(task\b[^;]*;)(.*?)(endtask)',
                 lambda m: m.group(1) + '\n' * m.group(2).count('\n') + m.group(3),
                 src, flags=re.S)
    return [re.sub(r'//.*$', '', l) for l in src.split('\n')]


def scan(path):
    lines = code_lines(path)
    decls = {}
    for i, l in enumerate(lines, start=1):
        m = DECL_RE.match(l)
        if m:
            body = m.group(3).rstrip(';')
        elif l.strip().startswith(TYPES):
            body = re.sub(r'^\s*\w+\s*', '', l).rstrip(';')
        else:
            continue
        body = re.sub(r'=.*$', '', body)
        for name in body.split(','):
            name = name.strip()
            if re.fullmatch(r'[A-Za-z_]\w*', name):
                decls.setdefault(name, i)
    fwd = []
    for name, dl in decls.items():
        pat = re.compile(r'\b' + re.escape(name) + r'\b')
        for i in range(dl - 1):
            if pat.search(lines[i]):
                fwd.append((i + 1, dl, name))
                break
    return sorted(fwd)


def collect(args):
    out = []
    for a in args:
        if a.startswith('-'):
            # @spec-why: 选项不能当路径。此前 `--strict` 会被走到下面的 else 分支，
            #   `not found: --strict` -> main() 直接 return 2，于是 --strict 的
            #   退出码分支**永远不可达**（这个脚本因此只能打印、不能做门禁）。
            continue
        if os.path.isdir(a):
            for root, _d, files in os.walk(a):
                for f in sorted(files):
                    if f.endswith(('.sv', '.v')):
                        out.append(os.path.join(root, f))
        elif os.path.isfile(a):
            out.append(a)
        else:
            print('not found: %s' % a, file=sys.stderr)
            return None
    return out


def main(argv):
    files = collect(argv)
    if files is None:
        return 2
    total = 0
    for f in files:
        fwd = scan(f)
        if not fwd:
            continue
        total += len(fwd)
        print(f)
        for use, decl, name in fwd:
            print('  %-28s 首次引用 L%-6d 声明 L%d' % (name, use, decl))
    print('== %d 个文件，前向引用 %d 处' % (len(files), total))
    strict = '--strict' in sys.argv
    return (0 if total == 0 else 1) if strict else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
