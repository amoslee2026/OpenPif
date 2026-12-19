#!/usr/bin/env python3
"""Convert an ISS `--trace-stream` file into compact golden streams for the TB.

Two record kinds (+gold / +sgold in tb_openpif_core.sv):

  retire  24 B/条：u64 pc | u32 inst | u8 rd | u8 flags | u16 rsvd | u64 wdata
          flags bit0 = 写回值由计数器（mcycle/instret/HPM）派生 ⇒ ISS 的
          "指令数"模型与 RTL 真周期不同源，值不可比（TB 跳过 wdata 比较）。
  store   32 B/条：u64 pc | u64 addr | u32 size | u32 flags | u64 data
          flags bit0 = 地址或数据由计数器派生 ⇒ 不可比。

taint 模型（为什么需要）
  ISS 把 mcycle 当指令数、RTL 是真周期 ⇒ `bm_cycle()`（rdcycle）及其派生值
  （时间戳、`time(ns)=` 的算术）在两侧必然不同。对这类值做值级比较会产生
  假分歧。这里按程序序做一次保守 taint：计数器 CSR 读置位，算术/搬运按源
  传播，load 清除（值来自内存），store 的地址/数据源任一被污染 ⇒ 该 S 记录
  标 flags=1。

用法
  python3 verification/tb/core/iss_gold.py retire <iss.stream> <out.gold>
  python3 verification/tb/core/iss_gold.py store  <iss.stream> <out.sgold>
"""
import struct
import sys

COUNTER_CSRS = {0xC00, 0xC01, 0xC02, 0xC80, 0xC81, 0xC82, 0xB00, 0xB02}
COUNTER_CSRS |= set(range(0xB03, 0xB20))
COUNTER_CSRS |= set(range(0xC03, 0xC20))
COUNTER_CSRS |= set(range(0xC83, 0xCA0))


def fields(inst):
    """Instruction → integer data-flow description (see rtl decode for the ISA)."""
    if (inst & 3) != 3:                       # compressed
        q = inst & 3
        f3 = (inst >> 13) & 7
        rd = (inst >> 7) & 0x1f
        rs2 = (inst >> 2) & 0x1f
        rdp = 8 + ((inst >> 2) & 7)
        rs1p = 8 + ((inst >> 7) & 7)
        rs2p = 8 + ((inst >> 2) & 7)
        if q == 0:
            if f3 in (2, 3):                  # c.lw / c.ld
                return ('load', rdp, rs1p, 0, 0)
            if f3 in (1, 5):                  # c.fld / c.fsd
                return ('none', 0, 0, 0, 0) if f3 == 1 else ('store', 0, rs1p, rs2p, 1)
            if f3 == 0:                       # c.addi4spn
                return ('imm', rdp, 0, 0, 0)
            if f3 in (6, 7):                  # c.sw / c.sd
                return ('store', 0, rs1p, rs2p, 1)
            return ('none', 0, 0, 0, 0)
        if q == 1:
            if f3 in (0, 1):                  # c.addi / c.addiw
                return ('imm', rd, rd, 0, 0)
            if f3 in (2, 3):                  # c.li / c.lui / c.addi16sp
                return ('imm', (rd if not (f3 == 3 and rd == 2) else 0), 0, 0, 0)
            if f3 == 4:                       # c.srli/srai/andi/sub/xor/or/and/addw/subw
                op = (inst >> 10) & 3
                b12 = (inst >> 12) & 1
                if op in (0, 1) or (op == 2 and b12 == 0):
                    return ('imm', rs1p, rs1p, 0, 0)
                return ('alu', rs1p, rs1p, rs2p, 0)
            return ('none', 0, 0, 0, 0)
        if f3 == 0:                           # c.slli
            return ('imm', rd, rd, 0, 0)
        if f3 in (2, 3):                      # c.lwsp / c.ldsp
            return ('load', rd, 2, 0, 0)
        if f3 == 1:                           # c.fldsp
            return ('none', 0, 0, 0, 0)
        if f3 == 4:                           # c.mv / c.add / c.jr / c.jalr
            b12 = (inst >> 12) & 1
            if rs2 == 0:
                return ('none', 0, 0, 0, 0)
            if b12 == 0:
                return ('alu', rd, 0, rs2, 0)
            return ('alu', rd, rd, rs2, 0)
        if f3 in (5, 7):                      # c.fsdsp / c.sdsp
            return ('store', 0, 2, (inst >> 2) & 0x1f, 1)
        return ('none', 0, 0, 0, 0)

    opc = inst & 0x7f
    rd = (inst >> 7) & 0x1f
    rs1 = (inst >> 15) & 0x1f
    rs2 = (inst >> 20) & 0x1f
    f3 = (inst >> 12) & 7
    if opc == 0x03:
        return ('load', rd, rs1, 0, 0)
    if opc == 0x07:
        return ('none', 0, 0, 0, 0)
    if opc in (0x23, 0x27):
        return ('store', 0, rs1, rs2, 1)
    if opc == 0x2f:                           # AMO: rd=old, mem=op(rs2)
        return ('load', rd, rs1, rs2, 1)
    if opc == 0x73:
        if f3 == 0:
            return ('none', 0, 0, 0, 0)
        csr = (inst >> 20) & 0xfff
        return ('csr', rd, rs1, 0, int(csr in COUNTER_CSRS))
    if opc in (0x13, 0x1b):
        return ('imm', rd, rs1, 0, 0)
    if opc in (0x33, 0x3b):
        return ('alu', rd, rs1, rs2, 0)
    return ('imm', rd, 0, 0, 0)               # lui/auipc/jal/jalr/fence/...


class Taint:
    def __init__(self):
        self.tx = [0] * 32

    def step(self, inst, rd=None):
        kind, frd, rs1, rs2, aux = fields(inst)
        if rd is None:
            rd = frd
        if kind == 'csr':
            self.tx[rd] = aux
            wd = aux
        elif kind == 'load':
            self.tx[rd] = 0
            wd = 0
        elif kind in ('alu', 'imm'):
            wd = self.tx[rs1] | self.tx[rs2]
            if rd:
                self.tx[rd] = wd
        else:
            wd = 0
        st = (self.tx[rs1] | self.tx[rs2]) & 1 if aux and kind != 'csr' else 0
        return (wd & 1 if rd else 0), st


def convert_retire(src, dst):
    """R records + memory taint（计数器派生值经内存往返仍然不可比）。

    计数器派生值先写进内存（时间戳全局）、再被 load 读回时，load 的值同样是
    "不可比"的。这里维护按字节的 memory taint：store 的地址/数据源被污染 ⇒
    写入的字节置位；load 读到的字节任一被污染 ⇒ 该 load 的写回值标 flags=1，
    寄存器 taint 同步更新（下游派生值继续跳过）。
    """
    tn = Taint()
    mem = {}                      # addr -> 1 (counter-derived byte)
    pend = None                   # 未落盘的 R 记录（load 等 L 记录补 taint）
    pend_st = 0                   # 上一条 R 的 store taint（供其 S 记录使用）
    n = 0
    with open(src, 'rb') as fi, open(dst, 'wb') as fo:
        def emit(rec, extra):
            fo.write(struct.pack('<QIBBHQ', rec[0], rec[1], rec[2],
                                 (rec[3] | extra) & 1, 0, rec[4]))

        for line in fi:
            tag = line[0:2]
            if tag == b'R ':
                if pend is not None:
                    emit(pend, 0)
                    pend = None
                p = line.split()
                if len(p) < 6:
                    continue
                pc = int(p[2][3:], 16)
                inst = int(p[3][5:], 16)
                rd = int(p[4][3:], 10)
                wdata = int(p[5][6:], 16)
                wd_t, pend_st = tn.step(inst, rd)
                pend = (pc, inst, rd, wd_t, wdata)
                n += 1
            elif tag == b'L ':
                p = line.split()
                if len(p) < 6:
                    continue
                addr = int(p[3][5:], 16)
                sz = int(p[4][5:])
                lt = 1 if any(mem.get(addr + k, 0) for k in range(sz)) else 0
                if pend is not None:
                    if pend[2]:
                        tn.tx[pend[2]] = lt
                    emit(pend, lt)
                    pend = None
            elif tag == b'S ':
                p = line.split()
                if len(p) < 6:
                    continue
                addr = int(p[3][5:], 16)
                sz = int(p[4][5:])
                for k in range(sz):
                    mem[addr + k] = pend_st & 1
        if pend is not None:
            emit(pend, 0)
    print(f'{n} retire records -> {dst}')


def convert_store(src, dst):
    """S records + 与 retire 相同的寄存器/内存 taint。

    store 的 data 若来自"load 自被污染内存"（时间戳经全局往返），寄存器 taint
    必须在 L 记录处按内存 taint 更新，否则会误报（sha-ver 的 0x80010e08）。
    """
    tn = Taint()
    mem = {}
    last_rd = 0                   # 最近一条 R 的 rd（其 L 记录据此更新 taint）
    pend_st = 0
    n = 0
    with open(src, 'rb') as fi, open(dst, 'wb') as fo:
        for line in fi:
            tag = line[0:2]
            if tag == b'R ':
                p = line.split()
                if len(p) < 5:
                    continue
                inst = int(p[3][5:], 16)
                rd = int(p[4][3:], 10)
                _, pend_st = tn.step(inst, rd)
                last_rd = rd
            elif tag == b'L ':
                p = line.split()
                if len(p) < 6:
                    continue
                addr = int(p[3][5:], 16)
                sz = int(p[4][5:])
                lt = 1 if any(mem.get(addr + k, 0) for k in range(sz)) else 0
                if lt and last_rd:
                    tn.tx[last_rd] = 1
            elif tag == b'S ':
                p = line.split()
                if len(p) < 6:
                    continue
                pc = int(p[2][3:], 16)
                addr = int(p[3][5:], 16)
                size = int(p[4][5:])
                data = int(p[5][5:], 16)
                fo.write(struct.pack('<QQIIQ', pc, addr, size, pend_st & 1, data))
                for k in range(size):
                    mem[addr + k] = pend_st & 1
                pend_st = 0
                n += 1
    print(f'{n} store records -> {dst}')


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ('retire', 'store'):
        sys.stderr.write(__doc__)
        return 2
    mode, src, dst = sys.argv[1:]
    (convert_retire if mode == 'retire' else convert_store)(src, dst)
    return 0


sys.exit(main())
