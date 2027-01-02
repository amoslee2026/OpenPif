#!/usr/bin/env python3
# val_diff.py — RTL retire trace 与 ISS stream（`iss --trace-stream`）的值级对拍
#
# 与 trace_diff.py 的区别：这里比较**写回值**，并且把 load/store 的地址与数据
# 也纳入比较（RTL 侧来自 `+lsu_trace=FILE`）。
#
# 输入
#   RTL  trace.log        pc=%016x inst=%08x rd=%02d wdata=%016x ... cyc=%0d
#   RTL  retire_tag.log   pc=%016x inst=%08x rd=%02d tag=%0d        （可选，--rtl-tag）
#   RTL  lsu.log          S/L/X pc=... pa=... n=... data=... tag=... t=...
#   ISS  stream.log       R <n> pc=... inst=... rd=.. wdata=... / L/S <n> ...
#
# 比较口径
#   * R 记录按序号逐条比较 pc/inst/rd/wdata；rd==0 的行不比 wdata。
#   * **计数器类 CSR** 的写回值不比：ISS 把 mcycle 建模成"指令数"，RTL 是真实
#     周期，二者按构造就不同（CoreMark 用它测时间）。屏蔽集合见
#     COUNTER_CSRS（cycle/time/instret 及其 h 版本、mcycle/minstret、HPM 计数器）。
#     其余 CPU 状态（mstatus/mepc/mcause/...）照常比较。
#   * 由计数器派生的值同样不可比（"时间戳"）：rdcycle → mv/addi → 存回内存 →
#     再读出来比较，这一整条链上的值都带时间戳。脚本按程序序做一次保守污点
#     传播（--no-taint 可关）：
#       - 计数器 CSR 读到 rd ⇒ 污点；
#       - 运算/搬运类指令的任一源被污染 ⇒ 目的被污染（load 除外：结果来自内存）；
#       - store 的数据或地址被污染 ⇒ 该地址的内存被记为污染（load 侧据此屏蔽数据）；
#       - 其余指令写 rd ⇒ 清除该 rd 的污点。
#     污点只影响"值"的比较：pc/inst/rd 序列、地址、宽度仍然逐条比较，普通
#     load/store/ALU 结果不受影响。
#   * 给了 --rtl-tag 与 --rtl-lsu 时，额外把两条侧按 rob_tag 关联：retire 行
#     (pc, tag) ↔ LSU 记录 (pc, tag)，再与 ISS 的 L/S 记录比较 addr/data/size。
#
# 退出码：0 = 全部一致；1 = 有不一致；2 = 输入/参数错误。
import argparse
import re
import sys

SYSTEM_OPCODE = 0x73
RTL_RE = re.compile(
    r"^pc=([0-9a-f]+) inst=([0-9a-f]+) rd=(\d+) wdata=([0-9a-f]+)"
    r"(?:.*?cyc=(\d+))?")
RTLTAG_RE = re.compile(
    r"^pc=([0-9a-f]+) inst=([0-9a-f]+) rd=(\d+) tag=(\d+)")
ISS_R_RE = re.compile(
    r"^R (\d+) pc=([0-9a-f]+) inst=([0-9a-f]+) rd=(\d+) wdata=([0-9a-f]+)")
ISS_MEM_RE = re.compile(
    r"^([LS]) (\d+) pc=([0-9a-f]+) addr=([0-9a-f]+) size=(\d+) data=([0-9a-f]+)")
LSUR_RE = re.compile(
    r"^([SLX]) pc=([0-9a-f]+) va=([0-9a-f]+) pa=([0-9a-f]+) n=(\d+) "
    r"data=([0-9a-f]+)")
LSUR_TAG_RE = re.compile(r"tag=(\d+)")


def read_rtl(path):
    out = []
    with open(path, errors="replace") as f:
        for ln, line in enumerate(f, 1):
            m = RTL_RE.match(line.rstrip("\n"))
            if m:
                out.append(dict(pc=int(m.group(1), 16), inst=int(m.group(2), 16),
                                rd=int(m.group(3)), wdata=int(m.group(4), 16),
                                cyc=int(m.group(5)) if m.group(5) else None, ln=ln))
    return out


def read_rtl_tag(path):
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            m = RTLTAG_RE.match(line.rstrip("\n"))
            if m:
                out.append(dict(pc=int(m.group(1), 16), inst=int(m.group(2), 16),
                                rd=int(m.group(3)), tag=int(m.group(4))))
    return out


def read_iss(path):
    inst, mem = [], []
    with open(path, errors="replace") as f:
        for ln, line in enumerate(f, 1):
            line = line.rstrip("\n")
            m = ISS_R_RE.match(line)
            if m:
                inst.append(dict(n=int(m.group(1)), pc=int(m.group(2), 16),
                                 inst=int(m.group(3), 16), rd=int(m.group(4)),
                                 wdata=int(m.group(5), 16), ln=ln))
                continue
            m = ISS_MEM_RE.match(line)
            if m:
                mem.append(dict(kind=m.group(1), n=int(m.group(2)),
                                pc=int(m.group(3), 16), addr=int(m.group(4), 16),
                                size=int(m.group(5)), data=int(m.group(6), 16)))
    return inst, mem


def read_lsu(path):
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            m = LSUR_RE.match(line)
            if not m or m.group(1) == "X":
                continue
            t = LSUR_TAG_RE.search(line)
            out.append(dict(kind=m.group(1), pc=int(m.group(2), 16),
                            pa=int(m.group(4), 16), size=int(m.group(5)),
                            data=int(m.group(6), 16),
                            tag=int(t.group(1)) if t else None))
    return out


def _f3(inst):
    return (inst >> 12) & 0x7


def _rs1(inst):
    return (inst >> 15) & 0x1F


def _rs2(inst):
    return (inst >> 20) & 0x1F


def _rd(inst):
    return (inst >> 7) & 0x1F


def _csr_addr(inst):
    return (inst >> 20) & 0xFFF


# 计数器类 CSR：这些值由"已经跑过的周期/指令数"决定，ISS 的模型与 RTL 的实现
# 按构造不同（ISS 把 mcycle 当指令数），因此写回值不可比。
#   C00/C01/C02 + C80/C81/C82  cycle/time/instret 与 h 版本
#   C03..C1F + C83..C9F        hpmcounter3..31 的 U 视图与 h 版本
#   B00/B02 + B80/B82          mcycle/minstret 与 h 版本
#   B03..B1F + B83..B9F        mhpmcounter3..31 与 h 版本（事件计数）
#   5E0/5E2 + 5E3..5FF         scycle/sinstret 与 shpmcounter3..31（OPENPIF
#                             定义的 S 视图，见 rtl/csr/pkg 的 CSR_SCYCLE 等）
# 整段区间一律屏蔽：priv 规范允许把未实现的计数器硬连 0，将来扩到 31 个也不漏。
COUNTER_CSRS = (
    set(range(0xC00, 0xC20)) | set(range(0xC80, 0xCA0))
    | set(range(0xB00, 0xB20)) | set(range(0xB80, 0xBA0))
    | set(range(0x5E0, 0x600))
)


def is_csr_inst(inst):
    """CSR 类 SYSTEM 指令（csrrw/s/c[i]）。

    funct3=0 是 ECALL/EBREAK/xRET/SFENCE，没有 CSR 地址；funct3=4 保留。其余
    funct3 都把 imm[11:0] 当 CSR 地址（含 rdcycle/rdinstret 这些只读伪指令）。
    """
    return (inst & 0x7F) == SYSTEM_OPCODE and _f3(inst) not in (0, 4)


def _csr_write_effect(inst):
    """CSR 指令是否真的改 CSR 文件：csrrs/csrrc(i) 的源为 0 时只是读。"""
    f3 = _f3(inst)
    if f3 in (1, 5):                  # csrrw / csrrwi 恒写
        return True
    return _rs1(inst) != 0


def is_counter_csr(inst):
    return is_csr_inst(inst) and _csr_addr(inst) in COUNTER_CSRS


def _rvc(inst):
    """RVC（16 位）指令的数据流：返回 (srcs, dst, from_mem)。

    RTL/ISS 的 trace 里 RVC 是零扩展的 16 位原码（低 2 位 != 11），因此这里按
    quadrant 解码。只要漏掉一类压缩指令，污点链就会在那里断掉（时间戳重新变成
    "可比"），所以宁可保守也不能漏。
    """
    q = inst & 3
    f3 = (inst >> 13) & 7
    rdp = 8 + ((inst >> 2) & 7)          # bits[4:2] + 8（rd' 或 rs2'）
    rs1p = 8 + ((inst >> 7) & 7)         # bits[9:7] + 8（rd'/rs1'）
    if q == 0:
        if f3 == 0:                       # C.ADDI4SPN
            return ([2], rdp, False)
        if f3 == 1:                       # C.FLD（fp 目的，不进整数污点表）
            return ([rs1p], None, True)
        if f3 in (2, 3):                  # C.LW / C.LD (RV64)
            return ([rs1p], rdp, True)
        if f3 == 5:                       # C.FSD（fp 数据源）
            return ([rs1p], None, False)
        if f3 in (6, 7):                  # C.SW / C.SD (RV64)
            return ([rs1p, rdp], None, False)
        return ([], None, False)          # 保留编码
    if q == 1:
        rd = (inst >> 7) & 0x1F
        if f3 == 0:                       # C.NOP / C.ADDI
            return ([rd], rd, False)
        if f3 == 1:                       # C.ADDIW
            return ([rd], rd, False)
        if f3 == 2:                       # C.LI
            return ([], rd, False)
        if f3 == 3:                       # C.LUI / C.ADDI16SP
            if rd == 2:
                return ([2], 2, False)
            return ([], rd, False)
        if f3 == 4:                       # 算术/逻辑类：rd'/rs1' = bits[9:7]+8
            op = (inst >> 10) & 3
            if op in (0, 1, 2):           # C.SRLI / C.SRAI / C.ANDI
                return ([rs1p], rs1p, False)
            return ([rs1p, rdp], rs1p, False)   # C.SUB/XOR/OR/AND(+W)
        if f3 == 5:                       # C.J
            return ([], None, False)
        return ([rs1p], None, False)      # C.BEQZ / C.BNEZ
    if q == 2:
        rd = (inst >> 7) & 0x1F
        rs2 = (inst >> 2) & 0x1F
        if f3 == 0:                       # C.SLLI
            return ([rd], rd, False)
        if f3 == 1:                       # C.FLDSP（fp 目的）
            return ([2], None, True)
        if f3 in (2, 3):                  # C.LWSP / C.LDSP
            return ([2], rd, True)
        if f3 == 4:
            if ((inst >> 12) & 1) == 0:
                if rs2 == 0:              # C.JR
                    return ([rd], None, False)
                return ([rs2], rd, False)  # C.MV
            if rs2 == 0 and rd == 0:      # C.EBREAK
                return ([], None, False)
            return ([rd], 1, False)       # C.JALR（链接寄存器 = x1）
        if f3 == 5:                       # C.FSDSP（fp 数据源）
            return ([2], None, False)
        return ([2, rs2], None, False)    # C.SWSP / C.SDSP
    return ([], None, False)              # 32 位指令不会走到这里


def dataflow(inst):
    """一条指令的整数数据流：返回 (srcs, dst, from_mem, dst_low)。

    dst 为 None 表示不写整数寄存器；from_mem=True 表示目的是内存数据（污点由
    内存表决定，不继承地址算术的污点）。
    """
    if (inst & 3) != 3:                   # RVC
        return _rvc(inst)
    opc = inst & 0x7F
    if opc in (0x33, 0x3B):               # OP / OP-32
        return [_rs1(inst), _rs2(inst)], _rd(inst), False
    if opc in (0x13, 0x1B):               # OP-IMM / OP-IMM-32
        return [_rs1(inst)], _rd(inst), False
    if opc == 0x03:                       # LOAD
        return [_rs1(inst)], _rd(inst), True
    if opc == 0x07:                       # FP-LOAD（fp 目的）
        return [_rs1(inst)], None, True
    if opc == 0x23:                       # STORE
        return [_rs1(inst), _rs2(inst)], None, False
    if opc == 0x27:                       # FP-STORE（fp 数据源）
        return [_rs1(inst)], None, False
    if opc == 0x63:                       # BRANCH
        return [_rs1(inst), _rs2(inst)], None, False
    if opc == 0x6F:                       # JAL
        return [], _rd(inst), False
    if opc == 0x67:                       # JALR
        return [_rs1(inst)], _rd(inst), False
    if opc in (0x37, 0x17):               # LUI / AUIPC
        return [], _rd(inst), False
    if opc == SYSTEM_OPCODE:
        if not is_csr_inst(inst):
            return [], None, False        # ECALL/EBREAK/xRET/SFENCE/WFI
        f3 = _f3(inst)
        # csrrsi/csrrci 的 rs1 字段是 zimm（立即数），不是寄存器读
        srcs = [_rs1(inst)] if f3 in (1, 2, 3) else []
        return srcs, _rd(inst), False
    return [], None, False                # FENCE / FP 运算（fp 寄存器不在本表）


def is_store_inst(inst):
    if (inst & 3) != 3:
        q = inst & 3
        f3 = (inst >> 13) & 7
        return (q == 0 and f3 in (5, 6, 7)) or (q == 2 and f3 in (5, 6, 7))
    return (inst & 0x7F) in (0x23, 0x27)


def is_load_inst(inst):
    if (inst & 3) != 3:
        q = inst & 3
        f3 = (inst >> 13) & 7
        return (q == 0 and f3 in (1, 2, 3)) or (q == 2 and f3 in (1, 2, 3))
    return (inst & 0x7F) in (0x03, 0x07)


def main():
    ap = argparse.ArgumentParser(description="value-level RTL vs ISS diff")
    ap.add_argument("--rtl", required=True)
    ap.add_argument("--iss", required=True)
    ap.add_argument("--rtl-tag")
    ap.add_argument("--rtl-lsu")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--context", type=int, default=6)
    ap.add_argument("--no-taint", dest="taint", action="store_false",
                    help="只屏蔽计数器 CSR 的目的值本身，不做时间戳派生传播"
                         "（严格模式；时间戳流进内存/寄存器时会报 MISMATCH）")
    ap.add_argument("--show-masked", type=int, default=0, metavar="N",
                    help="额外打印前 N 条被屏蔽的比较（含两侧数值），便于人工复核"
                         "屏蔽是否掩盖了真问题")
    ap.set_defaults(taint=True)
    args = ap.parse_args()

    rtl = read_rtl(args.rtl)
    iss, iss_mem = read_iss(args.iss)
    if not rtl or not iss:
        print("val_diff: 输入为空（rtl=%d iss=%d）" % (len(rtl), len(iss)), file=sys.stderr)
        return 2

    n = min(len(rtl), len(iss))
    if args.limit:
        n = min(n, args.limit)

    def show(i):
        for j in range(max(0, i - args.context), min(n, i + args.context + 1)):
            r, s = rtl[j], iss[j]
            print("  #%d cyc=%s RTL %016x %08x rd=%02d w=%016x | ISS %016x %08x rd=%02d w=%016x"
                  % (j + 1, r["cyc"], r["pc"], r["inst"], r["rd"], r["wdata"],
                     s["pc"], s["inst"], s["rd"], s["wdata"]))

    # ISS 侧每条内存记录（按退休序号 n）的地址：值比较阶段用它把 store 的数据
    # 落进 mem_taint、把 load 的地址查出来，从而屏蔽"时间戳写进内存再读回"的链。
    addr_by_n = {}
    for m in iss_mem:
        addr_by_n.setdefault(m["n"], m["addr"])

    csr_skipped = 0
    taint_skipped = 0
    shown = 0
    mem_masked = 0
    tainted = set()                 # 值由计数器派生的架构寄存器
    csr_taint = {}                  # CSR 地址 -> 该 CSR 存的是时间戳（保守布尔）
    mem_taint = {}                  # 物理地址 -> 该地址内容是时间戳（保守布尔）
    # 每条退休指令给内存侧用的快照：(数据被污染, 地址被污染, 是 store, 是 load)
    mem_mask = [None] * n

    for i in range(n):
        r, s = rtl[i], iss[i]
        if (r["pc"], r["inst"], r["rd"]) != (s["pc"], s["inst"], s["rd"]):
            print("MISMATCH #%d: pc/inst/rd" % (i + 1))
            show(i)
            return 1

        inst = r["inst"]
        rd = r["rd"]
        counter = is_counter_csr(inst)
        srcs, dst_r, from_mem = dataflow(inst)
        srcs_tainted = any(sr in tainted and sr != 0 for sr in srcs)
        base_t = (srcs[0] in tainted) and (srcs[0] != 0) if srcs else False

        # ---- 内存污点 / 本条指令的内存快照（用**本条之前**的寄存器污点）------
        mem_t = False
        if is_store_inst(inst):
            a = addr_by_n.get(s["n"])
            if a is not None:
                mem_taint[a] = srcs_tainted
            mem_t = srcs_tainted
            mem_mask[i] = (srcs_tainted, base_t, True, False)
        elif is_load_inst(inst):
            a = addr_by_n.get(s["n"])
            mem_t = srcs_tainted or (a is not None and mem_taint.get(a, False))
            mem_mask[i] = (False, srcs_tainted, False, True)
        else:
            mem_mask[i] = (False, False, False, False)

        # ---- 本条**写入值**是否带时间戳（"不可比"）--------------------------
        #   计数器 CSR 读：读回来的是周期/指令数 ⇒ 不可比；
        #   其余 CSR 读：值来自 CSR 本体（由 csr_taint 追）；
        #   load：值来自内存（由 mem_taint 追，地址算术的污点不传播到数据）；
        #   其余：任一源被污染 ⇒ 结果被污染。
        csr_t = False
        if counter:
            csr_t = True
        elif is_csr_inst(inst):
            csr_t = csr_taint.get(_csr_addr(inst), False)
        if counter or (is_csr_inst(inst) and rd != 0):
            val_t = csr_t
        elif from_mem:
            val_t = mem_t
        else:
            val_t = srcs_tainted
        if is_csr_inst(inst) and _csr_write_effect(inst):
            csr_taint[_csr_addr(inst)] = srcs_tainted

        # ---- 本条指令的值比较判决（用**本条之前**的污点状态）---------------
        if rd != 0:
            if counter:
                csr_skipped += 1
                if shown < args.show_masked:
                    shown += 1
                    print("MASKED #%d pc=%016x inst=%08x rd=%d rtl=%016x iss=%016x "
                          "(counter csr 0x%03x)" % (i + 1, r["pc"], inst, rd,
                                                    r["wdata"], s["wdata"],
                                                    _csr_addr(inst)))
            elif args.taint and val_t:
                if from_mem and not srcs_tainted:
                    mem_masked += 1
                else:
                    taint_skipped += 1
                if shown < args.show_masked:
                    shown += 1
                    print("MASKED #%d pc=%016x inst=%08x rd=%d rtl=%016x iss=%016x "
                          "(timestamp%s)" % (i + 1, r["pc"], inst, rd,
                                             r["wdata"], s["wdata"],
                                             ", from-mem" if from_mem else ""))
            elif r["wdata"] != s["wdata"]:
                print("MISMATCH #%d: wdata pc=%016x inst=%08x rd=%d rtl=%016x iss=%016x"
                      % (i + 1, r["pc"], r["inst"], r["rd"], r["wdata"], s["wdata"]))
                show(i)
                return 1

        # ---- 寄存器污点推进 -----------------------------------------------
        if dst_r is not None and dst_r != 0:
            if val_t:
                tainted.add(dst_r)
            else:
                tainted.discard(dst_r)

    print("VALUE MATCH %d instructions (masked: counter-csr=%d timestamp-reg=%d "
          "timestamp-mem=%d)" % (n, csr_skipped, taint_skipped, mem_masked))

    if not (args.rtl_tag and args.rtl_lsu):
        return 0

    tags = read_rtl_tag(args.rtl_tag)
    lsu = read_lsu(args.rtl_lsu)
    if not tags or not lsu:
        print("val_diff: --rtl-tag/--rtl-lsu 为空", file=sys.stderr)
        return 2

    # LSU 记录按**文件顺序**（= 进入 LSU 的程序序）逐个消费，退休行按程序序
    # 一一对应。不能按 rob_tag 建队列：8 位 tag 在长循环里会与同一 pc 一起复用
    # （循环体长度是 256 的倍数时尤其明显），(pc, tag) 并不唯一；早期实现会把
    # 上一轮已被冲刷的实例配给本轮退休行（实测 #4247 的 store 配到了 0x46f0）。
    recs = [r for r in lsu if r["kind"] in ("L", "S")]
    iss_by_idx = {}
    for m in iss_mem:
        iss_by_idx.setdefault(m["n"], []).append(m)

    # (pc, tag) -> 记录下标（升序）。tag 在 256 条之后会与同一 pc 复用，所以还要
    # 用"离游标最近"来消歧：正确的那条实例一定在退休序位置附近（同 pc+tag 的
    # 更早实例属于上一轮/被冲刷的投机路径，记录里会有，但不会退休）。
    by_pt = {}
    for idx, r in enumerate(recs):
        if r["tag"] is not None:
            by_pt.setdefault((r["pc"], r["tag"]), []).append(idx)
    used = [False] * len(recs)
    WINDOW = 512

    def pick(key, cur):
        """取离 cur 最近、尚未消费的记录下标；没有则 None。"""
        lst = by_pt.get(key)
        if not lst:
            return None
        import bisect
        p = bisect.bisect_left(lst, cur)
        best = None
        k = p
        while k < len(lst) and (lst[k] - cur) <= WINDOW:
            if not used[lst[k]]:
                best = lst[k]
                break
            k += 1
        k = p - 1
        while k >= 0 and (cur - lst[k]) <= WINDOW:
            if not used[lst[k]]:
                if best is None or (cur - lst[k]) < (best - cur):
                    best = lst[k]
                break
            k -= 1
        return best

    checked = 0
    masked = 0
    masked_addr = 0
    skipped = 0
    missing = 0
    j = 0                        # LSU 记录游标（文件顺序）
    resync_cur = 0               # 最近一次命中的记录下标（供 pick 选"最近实例"）
    for i in range(min(len(tags), len(iss))):
        t, s = tags[i], iss[i]
        if t["pc"] != s["pc"] or t["inst"] != s["inst"]:
            break
        want = iss_by_idx.get(s["n"], [])
        if not want:
            continue
        k = pick((t["pc"], t["tag"]), resync_cur)
        if k is None:
            missing += 1
            continue
        used[k] = True
        resync_cur = k
        skipped += max(0, k - j)
        j = k + 1
        rec = recs[k]
        exp = want[0]
        kind = "L" if exp["kind"] == "L" else "S"
        if rec["kind"] != kind:
            print("MEM MISMATCH #%d: kind rtl=%s iss=%s pc=%016x"
                  % (i + 1, rec["kind"], kind, t["pc"]))
            return 1
        # 地址本身也可能由时间戳派生（例如"周期数→表索引→指针"）：这种地址与
        # ISS 按构造不同，屏蔽地址比较（宽度/记录类型仍然比）。
        addr_masked = False
        if args.taint and i < n and mem_mask[i] is not None:
            addr_masked = mem_mask[i][1]
        if addr_masked:
            masked_addr += 1
            if masked_addr <= args.show_masked:
                print("MASKED-MEM-ADDR #%d pc=%016x tag=%d rtl=%s pa=%016x | iss addr=%016x"
                      " (timestamp address)"
                      % (i + 1, t["pc"], t["tag"], rec["kind"], rec["pa"], exp["addr"]))
        elif rec["pa"] != exp["addr"] or rec["size"] != exp["size"]:
            print("MEM MISMATCH #%d pc=%016x tag=%d: RTL %s pa=%016x n=%d data=%016x"
                  " | ISS %s addr=%016x n=%d data=%016x"
                  % (i + 1, t["pc"], t["tag"], rec["kind"], rec["pa"], rec["size"],
                     rec["data"], exp["kind"], exp["addr"], exp["size"], exp["data"]))
            return 1
        # 数据比较：时间戳（计数器派生）落进内存后再读出来，ISS 与 RTL 必然不同。
        # 这里只屏蔽**数据**，地址/宽度/记录类型照旧逐条比较。
        data_masked = False
        if args.taint and i < n and mem_mask[i] is not None:
            data_t, addr_t, is_st, is_ld = mem_mask[i]
            if is_st:
                mem_taint[exp["addr"]] = data_t
                data_masked = data_t or addr_t
            elif is_ld:
                data_masked = mem_taint.get(exp["addr"], False) or addr_t
        if not data_masked and rec["data"] != exp["data"]:
            print("MEM MISMATCH #%d pc=%016x tag=%d: RTL %s pa=%016x n=%d data=%016x"
                  " | ISS %s addr=%016x n=%d data=%016x"
                  % (i + 1, t["pc"], t["tag"], rec["kind"], rec["pa"], rec["size"],
                     rec["data"], exp["kind"], exp["addr"], exp["size"], exp["data"]))
            return 1
        if data_masked:
            masked += 1
            if masked <= args.show_masked:
                print("MASKED-MEM #%d pc=%016x tag=%d rtl=%s pa=%016x data=%016x "
                      "| iss data=%016x (timestamp)"
                      % (i + 1, t["pc"], t["tag"], rec["kind"], rec["pa"],
                         rec["data"], exp["data"]))
        checked += 1

    print("MEM MATCH %d load/store records (data masked: %d, addr masked: %d, "
          "resynced-skip: %d, rtl-record missing: %d)"
          % (checked, masked, masked_addr, skipped, missing))
    return 0


if __name__ == "__main__":
    sys.exit(main())
