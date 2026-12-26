#!/usr/bin/env python3
"""gen_block_wrapper.py — bottom-up 块综合的「同参 wrapper」生成器。

为什么需要（E2 实验结论，见 reports/experiment/ledger/SynthFlow.md）：
  顶层 openpif_core_top 以参数覆盖例化块（如 openpif_l2_top #(.BUSTYPE(BUS_BUSTYPE)…)），
  elaborate 后的 design 名是 `openpif_l2_top_1_1_1_0_128_411242`，且参数表带具体值。
  块级独立 `elaborate openpif_l2_top` 得到的是无覆盖的 plain design；顶层 read_ddc 时
  LINK-17「同名不同参」把它改名成 _1，实际绑到重新 elaborate 的 GTECH 版本。
  ⇒ 块级必须按**与顶层逐字相同**的参数覆盖编译，ddc 里才会出现同名同参的 mangled design，
  read_ddc 后 link 才能直接绑定（实测 wrapper ddc：BU_BIND plain，无 LINK-17）。

用法：
  python3 utils/synth/gen_block_wrapper.py \
    --rtl rtl/l2/openpif_l2_top.sv --module openpif_l2_top \
    --wrap-name openpif_sf_wrap_l2_top --out rtl/l2/openpif_sf_wrap_l2_top.sv \
    --overrides "BUSTYPE=BUS_BUSTYPE RATIO=BUS_CLK_RATIO ECC_EN=L2_ECC_EN!=0 CMO_EN=1'b1 DCP_ENABLE=DCP_EN DCP_DATA_WIDTH=DCP_DATA_W"

生成的 wrapper 与被 wrap 模块端口同宽同名，端口逐个同名连接；参数列表原样复制
（端口位宽可能引用模块参数），实例只给顶层同样的覆盖集合。
"""
import argparse
import re
import sys


def strip_comments(s: str) -> str:
    """把 // 与 /* */ 注释、字符串字面量替换成空格（保留换行与长度）。

    端口表/参数表的括号匹配必须忽略注释里的括号：rename_top 的端口注释含
    `[X, tail);` 这类文本，按裸字符匹配会提前收尾 ⇒ 生成的 wrapper 少一个 `)`
    （2026-12-08 实测 VER-294）。保留长度 ⇒ 索引仍可用于原始 src 切片。
    """
    out = list(s)
    i, n = 0, len(s)
    while i < n:
        if s.startswith("//", i):
            j = s.find("\n", i)
            j = n if j == -1 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif s.startswith("/*", i):
            j = s.find("*/", i + 2)
            j = n if j == -1 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif s[i] == '"':
            i += 1
            while i < n and s[i] != '"':
                if s[i] == "\\":
                    i += 1
                i += 1
            i += 1
        else:
            i += 1
    return "".join(out)


def balanced(s: str, start: int, open_ch: str = "(", close_ch: str = ")") -> int:
    depth = 0
    for i in range(start, len(s)):
        c = s[i]
        if c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return i
    raise ValueError("unbalanced %s at %d" % (open_ch, start))


def set_param_default(param_txt: str, name: str, value: str) -> str:
    """把 wrapper 自己的参数默认值改成与顶层实例一致的覆盖值。

    wrapper 的端口位宽引用参数（如 `[WB_N_P-1:0]`）。若 wrapper 默认 WB_N_P=8 而实例
    覆盖成 9，则 wrapper 端口 8 bit、子设计端口 9 bit ⇒ LINK-3 宽度不匹配
    （2026-12-08 实测 rename）。默认值与覆盖值必须同源。

    参数表里允许 `ifdef/`else/`endif 包住参数声明（issue_top 的 MUL_ACC_WAKE /
    REPLAY_SRC 就是这种形态，逗号在 `endif` 之后）。旧实现扫描到逗号/`)` 才停，
    会把 `else`/`endif` 连同另一分支一起吞掉 ⇒ 生成未闭合 `ifdef。这里把值边界
    限定在未配对括号内，depth==0 遇到换行/逗号/`)` 即停，并更新所有同名分支。
    """
    scan = strip_comments(param_txt)
    pat = re.compile(r"\bparameter\b[^\n=;]*\b" + re.escape(name) + r"\s*=\s*")
    spans = []
    pos = 0
    while True:
        m = pat.search(scan, pos)
        if not m:
            break
        i, depth = m.end(), 0
        start = i
        while i < len(scan):
            c = scan[i]
            if c in "([{":
                depth += 1
            elif c in ")]}":
                if depth == 0:
                    break
                depth -= 1
            elif depth == 0 and c in ",\r\n":
                break
            i += 1
        spans.append((start, i))
        pos = i if i > m.end() else m.end()
    out = param_txt
    for s, e in reversed(spans):
        out = out[:s] + value + out[e:]
    return out


def port_entries(port_txt: str):
    """把 ANSI 端口表拆成 [(directives, name)]，directives 是端口前后的 `ifdef/`endif 等行。

    端口表里可以有预处理条件（rename_top 的 sq_rel_vld_i/sq_rel_idx_i 在
    `ifdef OPENPIF_CFG_TIMING 里）。**连接表必须继承同样的条件**：否则不定义该宏的
    构建里声明与连接不一致 ⇒ LINK-1 / VER-936（2026-12-08 实测）。
    """
    body = port_txt[1:-1]
    scan = strip_comments(body)
    segs, depth, start = [], 0, 0
    for i, ch in enumerate(scan):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "," and depth == 0:
            segs.append(body[start:i])
            start = i + 1
    segs.append(body[start:])
    out = []
    for seg in segs:
        directives, rest = [], []
        for line in seg.splitlines():
            if re.match(r"\s*`\w+", line):
                directives.append(line.strip())
            else:
                rest.append(line)
        txt = re.sub(r"/\*.*?\*/", "", "\n".join(rest), flags=re.S)
        m = re.findall(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*$", txt.strip())
        if m:
            out.append((directives, m[-1]))
    return out


def port_names(port_txt: str):
    return [n for _d, n in port_entries(port_txt)]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--rtl", required=True, help="被 wrap 模块的 RTL 文件")
    ap.add_argument("--module", required=True, help="被 wrap 模块名（如 openpif_l2_top）")
    ap.add_argument("--wrap-name", required=True, help="生成的 wrapper 模块名（openpif_* 前缀）")
    ap.add_argument("--out", required=True)
    ap.add_argument("--pkg", default="openpif_params_pkg", help="import 的常量包")
    ap.add_argument("--overrides", default="",
                    help="与顶层逐字相同的参数覆盖，空格分隔 NAME=EXPR（表达式在 wrapper 作用域求值）")
    args = ap.parse_args(argv)

    src = open(args.rtl, encoding="utf-8").read()
    m = re.search(r"\bmodule\s+" + re.escape(args.module) + r"\b", src)
    if not m:
        sys.exit("module %s not found in %s" % (args.module, args.rtl))
    i = m.end()
    scan = strip_comments(src)          # 括号匹配只看去注释视图（长度/索引与 src 一致）
    hashpos = scan.find("#(", i)
    paren = scan.find("(", i)
    # 端口表里可能有 **未加包名** 的类型（如 `uop_t`），它们靠被 wrap 模块自己的 import
    # 解析；wrapper 必须原样继承这些 import，否则 ELAB 报未知类型。
    imp_end = min(x for x in (hashpos, paren) if x != -1)
    imports = src[i:imp_end].strip()
    if not imports:
        imports = "  import %s::*;" % args.pkg
    param_txt = ""
    if hashpos != -1 and (paren == -1 or hashpos < paren):
        p_open = scan.find("(", hashpos)
        p_close = balanced(scan, p_open)
        param_txt = "#" + src[p_open:p_close + 1]
        i = p_close + 1
    port_open = scan.find("(", i)
    port_close = balanced(scan, port_open)
    port_txt = src[port_open:port_close + 1]
    names = port_names(port_txt)
    if not names:
        sys.exit("no ports parsed")

    ov = []
    for item in args.overrides.split():
        if "=" not in item:
            sys.exit("bad override %r (need NAME=EXPR)" % item)
        k, v = item.split("=", 1)
        ov.append("      .%s(%s)" % (k, v))
        param_txt = set_param_default(param_txt, k, v)   # wrapper 端口位宽与子设计同源
    ov_txt = ",\n".join(ov)
    entries = port_entries(port_txt)
    tokens = []                                  # (is_conn, text)
    for directives, n in entries:
        for d in directives:
            tokens.append((False, d))
        tokens.append((True, ".%s(%s)" % (n, n)))
    last = max(i for i, (is_conn, _t) in enumerate(tokens) if is_conn)
    conns = "\n".join(
        ("  " + t) if not is_conn else ("    " + t + ("," if i != last else ""))
        for i, (is_conn, t) in enumerate(tokens)
    )
    out = """// AUTO-GENERATED by utils/synth/gen_block_wrapper.py — do not edit.
// bottom-up 同参 wrapper：块级 ddc 里产生与顶层实例一致的参数化 design 名/参数表。
module %s
%s
%s
%s;
  %s #(
%s
  ) u_blk (%s);
endmodule
""" % (args.wrap_name, imports, param_txt, port_txt, args.module, ov_txt, conns)
    open(args.out, "w", encoding="utf-8").write(out)
    print("gen_block_wrapper: %s (%d ports) -> %s" % (args.wrap_name, len(names), args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
