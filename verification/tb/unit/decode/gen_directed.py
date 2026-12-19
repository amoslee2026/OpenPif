#!/usr/bin/env python3
"""
为 verification/tb/unit/decode/directed_vectors.txt 生成定向语料（本脚本不参与 run.sh：
run.sh 只消费仓库内的 directed_vectors.txt，保证无 python 依赖也确定性）。

这里自带一份按 ISA 手册写的 RVC 展开与译码规则（第二实现），所以 RTL 的位域
错误会体现为测试失败，而不是两边一起错。改完必须重新生成并让文件保持可复现：

    python3 verification/tb/unit/decode/gen_directed.py verification/tb/unit/decode/directed_vectors.txt

行格式（42 token，`#` 之后是助记符）：
inst fu valid rd rs1 rs2 imm imm_chk is_load is_store mem_size mem_unsigned
amo_op amo_aq amo_rl csr_addr csr_op is_branch is_indirect is_call is_ret btype
fp_rm rvc len serializing is_wfi is_ebreak is_dret is_cmo cbo_op fence_i
fence_tso lat_class pred_lat
alu_op alu_b_sel br_op mdu_op fp_op fp_fmt dst_fmt
后 7 列是执行期操作选择子（编码见 openpif_types_pkg 的 UOP_* 表）。
"""
import sys

FU = dict(ALU=0, BR=1, MUL=2, DIV=3, LSU=4, AMO=5, FPU=6, FMA=7, FDIV=8,
          CSR=9, SYS=10, NOP=12)
MEM = dict(B=0, H=1, W=2, D=3)
AMO = dict(NONE=0, LR=1, SC=2, SWAP=3, ADD=4, XOR=5, AND=6, OR=7,
           MIN=8, MAX=9, MINU=10, MAXU=11)
CSR = dict(NOP=0, RW=1, RS=2, RC=3)
BT = dict(NONE=0, COND=1, JAL=2, JALR=3, RET=4)
LAT = dict(FIX1=0, MUL=1, VARLD=2, VARDIV=3, FIXFP=4, FDIV=5, SER=6)
# 执行期选择子编码（= openpif_types_pkg 的 UOP_* 表；interface.md §4.1）
ALU = dict(ADD=0, SUB=1, SLL=2, SRL=3, SRA=4, AND=5, OR=6, XOR=7, SLT=8,
           SLTU=9, LUI=10, AUIPC=11, ADDW=12, SUBW=13, SLLW=14, SRLW=15,
           SRAW=16, SH1ADD=17, SH2ADD=18, SH3ADD=19, ADD_UW=20, SLLI_UW=21,
           SH1ADD_UW=22, SH2ADD_UW=23, SH3ADD_UW=24, ANDN=25, ORN=26,
           XNOR=27, MIN=28, MAX=29, MINU=30, MAXU=31, ZEXT_H=32, SEXT_B=33,
           SEXT_H=34, CPOP=35, CPOPW=36, CTZ=37, CTZW=38, CLZ=39, CLZW=40,
           REV8=41, ORC_B=42, ROL=43, ROLW=44, ROR=45, RORW=46, BSET=47,
           BCLR=48, BINV=49, BEXT=50, CZERO_EQZ=51, CZERO_NEZ=52,
           REV8W=53, FF0=54, EXT=55, EXTU=56, TSTNBZ=57)
MDUE = dict(MUL=0, MULH=1, MULHSU=2, MULHU=3, MULW=4, DIV=5, DIVU=6,
            REM=7, REMU=8, DIVW=9, DIVUW=10, REMW=11, REMUW=12,
            CLMUL=13, CLMULH=14, CLMULR=15,
            # I-129/I-132：mdu_op_e 加宽到 5 bit 后追加的 16..23
            MULA=16, MULS=17, MULAW=18, MULSW=19, MULAH=20, MULSH=21,
            CMOVEQZ=22, CMOVNEZ=23)
BRE = dict(NONE=0, BEQ=1, BNE=2, BLT=3, BGE=4, BLTU=5, BGEU=6, JAL=7, JALR=8)
FPO = dict(ADD=0, SUB=1, MIN=2, MAX=3, SGNJ=4, SGNJN=5, SGNJX=6, MUL=7,
           FMA=8, DIV=9, SQRT=10, CMP=11, CLASS=12, MV_XF=13, MV_FX=14,
           CVT_FF=15, CVT_I2F=16, CVT_F2I=17)
FMT = dict(H=0, S=1, D=2)
# fcvt.fp.fp 的 rs2 源格式码（0=S 1=D 2=H）→ fp_fmt_e
RS2FMT = {0: FMT['S'], 1: FMT['D'], 2: FMT['H']}


def dec_fmt(code):
    """指令 fmt 码（0=S 1=D 2=H）→ fp_fmt_e 数值（H=0 S=1 D=2）。"""
    return RS2FMT[code]
BR_F3 = {0: 'BEQ', 1: 'BNE', 4: 'BLT', 5: 'BGE', 6: 'BLTU', 7: 'BGEU'}


def sext(v, bits):
    v &= (1 << bits) - 1
    if v & (1 << (bits - 1)):
        v -= 1 << bits
    return v & 0xFFFFFFFFFFFFFFFF


# ---------------------------------------------------------------- encoders
def I(op, rd, f3, rs1, imm):
    return op | rd << 7 | f3 << 12 | rs1 << 15 | (imm & 0xFFF) << 20


def R(op, rd, f3, rs1, rs2, f7):
    return op | rd << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 | f7 << 25


def S(op, f3, rs1, rs2, imm):
    return (op | (imm & 0x1F) << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 |
            ((imm >> 5) & 0x7F) << 25)


def B(op, f3, rs1, rs2, imm):
    return (op | ((imm >> 11) & 1) << 7 | ((imm >> 1) & 0xF) << 8 | f3 << 12 |
            rs1 << 15 | rs2 << 20 | ((imm >> 5) & 0x3F) << 25 |
            ((imm >> 12) & 1) << 31)


def U(op, rd, imm):
    return op | rd << 7 | (imm & 0xFFFFF000)


def J(op, rd, imm):
    return (op | rd << 7 | ((imm >> 12) & 0xFF) << 12 |
            ((imm >> 11) & 1) << 20 | ((imm >> 1) & 0x3FF) << 21 |
            ((imm >> 20) & 1) << 31)


def FP(f5, rd, f3, rs1, rs2, fmt):
    return (0x53 | rd << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 |
            f5 << 27 | fmt << 25)


def FMA(opc, rd, f3, rs1, rs2, rs3, fmt):
    return (opc | rd << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 | fmt << 25 |
            rs3 << 27)


# ------------------------------------------------------- RVC expansion (Zca)
def rvc(h):
    """Return (expanded32, ok). Independent of the RTL implementation."""
    q = h & 3
    f3 = (h >> 13) & 7
    rd = (h >> 7) & 0x1F
    rs2 = (h >> 2) & 0x1F
    rdp = 8 + ((h >> 2) & 7)
    rs1p = 8 + ((h >> 7) & 7)
    ci = sext((h >> 12 & 1) << 5 | (h >> 2 & 0x1F), 6)
    if q == 0:
        if f3 == 0:                                   # C.ADDI4SPN
            nz = (((h >> 11) & 3) << 4 | ((h >> 7) & 0xF) << 6 |
                  ((h >> 6) & 1) << 2 | ((h >> 5) & 1) << 3)
            if h == 0 or nz == 0:
                return 0, False
            return I(0x13, rdp, 0, 2, nz), True
        if f3 == 1:                                   # C.FLD
            u = ((h >> 10) & 7) << 3 | ((h >> 5) & 3) << 6
            return I(0x07, rdp, 3, rs1p, u), True
        if f3 == 2:                                   # C.LW
            u = ((h >> 10) & 7) << 3 | ((h >> 6) & 1) << 2 | ((h >> 5) & 1) << 6
            return I(0x03, rdp, 2, rs1p, u), True
        if f3 == 3:                                   # C.LD
            u = ((h >> 10) & 7) << 3 | ((h >> 5) & 3) << 6
            return I(0x03, rdp, 3, rs1p, u), True
        if f3 == 5:                                   # C.FSD
            u = ((h >> 10) & 7) << 3 | ((h >> 5) & 3) << 6
            return S(0x27, 3, rs1p, rdp, u), True
        if f3 == 6:                                   # C.SW
            u = ((h >> 10) & 7) << 3 | ((h >> 6) & 1) << 2 | ((h >> 5) & 1) << 6
            return S(0x23, 2, rs1p, rdp, u), True
        if f3 == 7:                                   # C.SD
            u = ((h >> 10) & 7) << 3 | ((h >> 5) & 3) << 6
            return S(0x23, 3, rs1p, rdp, u), True
        if f3 == 4:                                   # Zcb load/store（默认 ENABLE_ZC=1）
            sub = (h >> 10) & 7
            uimm = (((h >> 5) & 1) << 1) | ((h >> 6) & 1)
            if sub == 0:                              # C.LBU
                return I(0x03, rdp, 4, rs1p, uimm), True
            if sub == 1:                              # C.LHU（h[6]=0）/ C.LH（h[6]=1）
                fld = 1 if (h >> 6) & 1 else 5
                return I(0x03, rdp, fld, rs1p, uimm & 2), True
            if sub == 2:                              # C.SB
                return S(0x23, 0, rs1p, rdp, uimm), True
            if sub == 3:                              # C.SH（h[6] 保留位必须为 0）
                if (h >> 6) & 1:
                    return 0, False
                return S(0x23, 1, rs1p, rdp, uimm & 2), True
            return 0, False                           # [12:10]=1xx 保留
        return 0, False
    if q == 1:
        if f3 == 0:                                   # C.NOP / C.ADDI
            if rd == 0:
                return 0x00000013, True
            return I(0x13, rd, 0, rd, ci), True
        if f3 == 1:                                   # C.ADDIW
            return (0, False) if rd == 0 else (I(0x1b, rd, 0, rd, ci), True)
        if f3 == 2:                                   # C.LI
            return I(0x13, rd, 0, 0, ci), True
        if f3 == 3:                                   # C.LUI / C.ADDI16SP
            if rd == 2:
                nz = ((h >> 12 & 1) << 9 | (h >> 6 & 1) << 4 |
                      (h >> 5 & 1) << 6 | (h >> 3 & 3) << 7 | (h >> 2 & 1) << 5)
                if nz == 0:
                    return 0, False
                return I(0x13, 2, 0, 2, sext(nz, 10)), True
            if rd == 0:
                return 0, False
            if (h >> 12 & 1) == 0 and (h >> 2 & 0x1F) == 0:
                return 0, False                       # C.LUI imm=0
            lui = ((((h >> 12) & 1) << 17) | ((h >> 2) & 0x1F) << 12)
            return U(0x37, rd, sext(lui, 18)), True
        if f3 == 4:                                   # C.MISC-ALU
            sr = (h >> 12 & 1) << 5 | (h >> 2 & 0x1F)
            f2 = (h >> 10) & 3
            if f2 == 0:
                return I(0x13, rs1p, 5, rs1p, sr), True
            if f2 == 1:
                return I(0x13, rs1p, 5, rs1p, sr | 0x400), True
            if f2 == 2:
                return I(0x13, rs1p, 7, rs1p, ci), True
            sub = (h >> 5) & 3
            if (h >> 12 & 1) == 0:
                f3v = {0: 0, 1: 4, 2: 6, 3: 7}[sub]
                f7v = 0x20 if f3v == 0 else 0
                return R(0x33, rs1p, f3v, rs1p, rdp, f7v), True
            if sub == 0:
                return R(0x3b, rs1p, 0, rs1p, rdp, 0x20), True
            if sub == 1:
                return R(0x3b, rs1p, 0, rs1p, rdp, 0x00), True
            if sub == 2:                              # Zcb C.MUL
                return R(0x33, rs1p, 0, rs1p, rdp, 0x01), True
            if sub == 3:                              # Zcb 一元（[4:2] 选 op）
                op = (h >> 2) & 7
                zc = {0: I(0x13, rs1p, 7, rs1p, 0x0FF),   # C.ZEXT.B
                      1: I(0x13, rs1p, 1, rs1p, 0x604),   # C.SEXT.B
                      2: R(0x3b, rs1p, 4, rs1p, 0, 0x04), # C.ZEXT.H
                      3: I(0x13, rs1p, 1, rs1p, 0x605),   # C.SEXT.H
                      4: R(0x3b, rs1p, 0, rs1p, 0, 0x04), # C.ZEXT.W (add.uw)
                      5: I(0x13, rs1p, 4, rs1p, 0xFFF)}   # C.NOT (xori -1)
                return (zc[op], True) if op in zc else (0, False)
            return 0, False
        if f3 == 5:                                   # C.J
            off = (((h >> 12) & 1) << 11 | ((h >> 11) & 1) << 4 |
                   ((h >> 9) & 3) << 8 | ((h >> 8) & 1) << 10 |
                   ((h >> 7) & 1) << 6 | ((h >> 6) & 1) << 7 |
                   ((h >> 3) & 7) << 1 | ((h >> 2) & 1) << 5)
            return J(0x6f, 0, sext(off, 12)), True
        if f3 in (6, 7):                              # C.BEQZ / C.BNEZ
            off = (((h >> 12) & 1) << 8 | ((h >> 10) & 3) << 3 |
                   ((h >> 5) & 3) << 6 | ((h >> 3) & 3) << 1 |
                   ((h >> 2) & 1) << 5)
            return B(0x63, 0 if f3 == 6 else 1, rs1p, 0, sext(off, 9)), True
        return 0, False
    if q == 2:
        if f3 == 0:                                   # C.SLLI
            return (I(0x13, rd, 1, rd,
                     (h >> 12 & 1) << 5 | (h >> 2 & 0x1F)), True)
        if f3 == 1:                                   # C.FLDSP（rd 是 fregidx：f0 合法，I-154）
            u = ((h >> 2) & 7) << 6 | ((h >> 12) & 1) << 5 | ((h >> 5) & 3) << 3
            return I(0x07, rd, 3, 2, u), True
        if f3 == 2:                                   # C.LWSP
            u = ((h >> 2) & 3) << 6 | ((h >> 12) & 1) << 5 | ((h >> 4) & 7) << 2
            return (0, False) if rd == 0 else (I(0x03, rd, 2, 2, u), True)
        if f3 == 3:                                   # C.LDSP
            u = ((h >> 2) & 7) << 6 | ((h >> 12) & 1) << 5 | ((h >> 5) & 3) << 3
            return (0, False) if rd == 0 else (I(0x03, rd, 3, 2, u), True)
        if f3 == 4:
            if (h >> 12 & 1) == 0:
                if rs2 == 0:
                    return (0, False) if rd == 0 else (I(0x67, 0, 0, rd, 0), True)
                return R(0x33, rd, 0, 0, rs2, 0), True
            if rd == 0 and rs2 == 0:
                return 0x00100073, True               # C.EBREAK
            if rs2 == 0:
                return (0, False) if rd == 0 else (I(0x67, 1, 0, rd, 0), True)
            return (R(0x33, rd, 0, rd, rs2, 0), True)
        if f3 == 5:                                   # C.FSDSP
            u = ((h >> 10) & 7) << 3 | ((h >> 7) & 7) << 6
            return S(0x27, 3, 2, rs2, u), True
        if f3 == 6:                                   # C.SWSP
            u = ((h >> 9) & 0xF) << 2 | ((h >> 7) & 3) << 6
            return S(0x23, 2, 2, rs2, u), True
        if f3 == 7:                                   # C.SDSP
            u = ((h >> 10) & 7) << 3 | ((h >> 7) & 7) << 6
            return S(0x23, 3, 2, rs2, u), True
    return 0, False


# ------------------------------------------------------------- decode rules
def imm_i(w):
    return sext(w >> 20, 12)


def imm_s(w):
    return sext(((w >> 25) << 5) | ((w >> 7) & 0x1F), 12)


def imm_b(w):
    return sext((((w >> 31) & 1) << 12 | ((w >> 7) & 1) << 11 |
                 ((w >> 25) & 0x3F) << 5 | ((w >> 8) & 0xF) << 1), 13)


def imm_u(w):
    return sext(w & 0xFFFFF000, 32)


def imm_j(w):
    return sext((((w >> 31) & 1) << 20 | ((w >> 12) & 0xFF) << 12 |
                 ((w >> 20) & 1) << 11 | ((w >> 21) & 0x3FF) << 1), 21)


class E:
    def __init__(self):
        self.fu = FU['NOP']
        self.valid = 0
        self.rd = self.rs1 = self.rs2 = 0
        self.imm = 0
        self.immchk = 1
        self.ld = self.st = 0
        self.sz = MEM['B']
        self.uns = 0
        self.amo = AMO['NONE']
        self.aq = self.rl = 0
        self.csra = 0
        self.csrop = CSR['NOP']
        self.br = self.ind = self.call = self.ret = 0
        self.bt = BT['NONE']
        self.rm = 0
        self.rvc = 0
        self.len = 0
        self.ser = 0
        self.wfi = self.ebrk = self.dret = 0
        self.cmo = 0
        self.cbo = 0
        self.fi = self.tso = 0
        self.lat = LAT['FIX1']
        self.pl = 1
        # 执行期选择子（默认与 RTL 非法/非相关指令的复位口径一致）
        self.alu_op = ALU['ADD']
        self.bsel = 0
        self.brop = BRE['NONE']
        self.mduop = MDUE['MUL']
        self.fpop = FPO['ADD']
        self.fpfmt = FMT['D']
        self.dstfmt = FMT['D']


def xth_cmo_legal(f12, rs1):
    """XTheadCmo 编码合法性（isa.md 表 3.9 / cmo.md §2，独立抄自规格表）。

    bit25=1 ⇒ 携带 rs1（按行/按 set-way）；bit25=0 ⇒ rs1 必须为 0。
    """
    if (f12 >> 6) != 0:                 # bits31:26 保留 0
        return False
    op, has_rs1 = f12 & 0x1F, (f12 >> 5) & 1
    if op in (0x01, 0x02, 0x03, 0x10):  # (c/i)all 与 (c/is)w / icache.iall|iva
        return bool(has_rs1) or rs1 == 0
    if op in (0x11, 0x15, 0x16, 0x17):  # icache.ialls / l2cache.*
        return not has_rs1 and rs1 == 0
    if op in (0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x18):
        return bool(has_rs1)        # 按行 / 按 set-way
    return False


def decode(w):
    """RTL decode rules, written from the ISA manual."""
    e = E()
    opc = w & 0x7F
    f3 = (w >> 12) & 7
    f7 = w >> 25
    f6 = w >> 26
    f5 = w >> 27
    rd = (w >> 7) & 0x1F
    rs1 = (w >> 15) & 0x1F
    rs2 = (w >> 20) & 0x1F
    e.valid = 1
    e.fu = FU['ALU']

    def alu(lat=LAT['FIX1'], pl=1):
        e.lat, e.pl = lat, pl

    if opc in (0x37, 0x17):                     # LUI / AUIPC
        e.imm = imm_u(w)
        e.rd = rd
    elif opc == 0x6F:                           # JAL
        e.fu, e.imm, e.rd = FU['BR'], imm_j(w), rd
        e.br, e.bt = 1, BT['JAL']
        e.call = 1 if rd in (1, 5) else 0
    elif opc == 0x67:                           # JALR
        e.fu, e.imm, e.rd, e.rs1 = FU['BR'], imm_i(w), rd, rs1
        e.br, e.ind = 1, 1
        e.call = 1 if rd in (1, 5) else 0
        e.ret = 1 if (rd == 0 and rs1 in (1, 5)) else 0
        e.bt = BT['RET'] if e.ret else BT['JALR']
    elif opc == 0x63:                           # BRANCH
        e.fu, e.imm, e.rs1, e.rs2 = FU['BR'], imm_b(w), rs1, rs2
        e.br, e.bt = 1, BT['COND']
    elif opc == 0x03:                           # LOAD
        e.fu, e.imm, e.rd, e.rs1 = FU['LSU'], imm_i(w), rd, rs1
        e.ld = 1
        e.sz = [MEM['B'], MEM['H'], MEM['W'], MEM['D'],
                MEM['B'], MEM['H'], MEM['W']][f3]
        e.uns = 1 if f3 >= 4 else 0
        e.lat, e.pl = LAT['VARLD'], 4
    elif opc == 0x23:                           # STORE
        e.fu, e.imm, e.rs1, e.rs2 = FU['LSU'], imm_s(w), rs1, rs2
        e.st = 1
        e.sz = [MEM['B'], MEM['H'], MEM['W'], MEM['D']][f3]
    elif opc == 0x13:                           # OP-IMM
        e.rd, e.rs1 = rd, rs1
        if f3 in (0, 2, 3, 4, 6, 7):
            e.imm = imm_i(w)
        elif f3 == 1:
            if f6 == 0x00:
                e.imm = w >> 20 & 0x3F
            elif f6 == 0x18:
                e.imm, e.immchk = 0, 0
            else:
                e.imm = w >> 20 & 0x3F
        else:
            if f6 in (0x00, 0x10, 0x18, 0x12):
                e.imm = w >> 20 & 0x3F
            else:
                e.imm, e.immchk = 0, 0
        alu()
    elif opc == 0x33:                           # OP
        e.rd, e.rs1, e.rs2 = rd, rs1, rs2
        if f7 == 0x01:
            if f3 <= 3:
                e.fu, e.lat, e.pl = FU['MUL'], LAT['MUL'], 4
            else:
                e.fu, e.lat, e.pl = FU['DIV'], LAT['VARDIV'], 15
        elif f7 == 0x05 and 1 <= f3 <= 3:
            e.fu, e.lat, e.pl = FU['MUL'], LAT['MUL'], 4
        else:
            alu()
    elif opc == 0x1B:                           # OP-IMM-32
        e.rd, e.rs1 = rd, rs1
        if f3 == 0:
            e.imm = imm_i(w)
        elif f3 == 1 and f6 == 0x18:
            e.imm = w >> 20 & 0x1F          # clzw/ctzw/cpopw 的选择子
        elif f3 == 1 and f6 == 0x02:
            e.imm = w >> 20 & 0x3F
        else:
            e.imm = w >> 20 & 0x1F
        alu()
    elif opc == 0x3B:                           # OP-32
        e.rd, e.rs1, e.rs2 = rd, rs1, rs2
        if f7 == 0x01:
            if f3 == 0:
                e.fu, e.lat, e.pl = FU['MUL'], LAT['MUL'], 4
            else:
                e.fu, e.lat, e.pl = FU['DIV'], LAT['VARDIV'], 12
        else:
            alu()
    elif opc == 0x2F:                           # AMO
        e.fu, e.rd, e.rs1 = FU['AMO'], rd, rs1
        e.sz = MEM['D'] if f3 == 3 else MEM['W']
        e.aq, e.rl = (w >> 26) & 1, (w >> 25) & 1
        e.amo = {2: AMO['LR'], 3: AMO['SC'], 1: AMO['SWAP'], 0: AMO['ADD'],
                 4: AMO['XOR'], 0xC: AMO['AND'], 8: AMO['OR'],
                 0x10: AMO['MIN'], 0x14: AMO['MAX'], 0x18: AMO['MINU'],
                 0x1C: AMO['MAXU']}[f5]
        if e.amo == AMO['LR']:
            e.ld = 1
        elif e.amo == AMO['SC']:
            e.st = 1
        else:
            e.ld = e.st = 1
            e.rs2 = rs2
        if e.amo != AMO['LR']:
            e.rs2 = rs2
        e.lat, e.pl = LAT['VARLD'], 4
    elif opc == 0x0F:                           # FENCE / FENCE.I / CBO
        e.fu, e.ser = FU['SYS'], 1
        e.lat, e.pl = LAT['SER'], 0
        if f3 == 0 and (w >> 28) == 8:
            e.tso = 1
        if f3 == 1:
            e.fi = 1
        if f3 == 2:
            e.cmo, e.rs1 = 1, rs1
            e.cbo = {0x000: 0, 0x001: 1, 0x002: 2, 0x004: 4}[w >> 20]
    elif opc == 0x07:                           # LOAD-FP
        e.fu, e.imm, e.rd, e.rs1 = FU['LSU'], imm_i(w), rd, rs1
        e.ld = 1
        e.sz = {1: MEM['H'], 2: MEM['W'], 3: MEM['D']}[f3]
        e.lat, e.pl = LAT['VARLD'], 4
    elif opc == 0x27:                           # STORE-FP
        e.fu, e.imm, e.rs1, e.rs2 = FU['LSU'], imm_s(w), rs1, rs2
        e.st = 1
        e.sz = {1: MEM['H'], 2: MEM['W'], 3: MEM['D']}[f3]
    elif opc in (0x43, 0x47, 0x4B, 0x4F):       # FMA
        e.fu, e.rd, e.rs1, e.rs2 = FU['FMA'], rd, rs1, rs2
        e.rm, e.lat, e.pl = f3, LAT['FIXFP'], 4
    elif opc == 0x53:                           # OP-FP
        e.rd, e.rs1 = rd, rs1
        if f5 not in (0x1C, 0x1E):
            e.rs2 = rs2
        e.lat, e.pl = LAT['FIXFP'], 3
        if f5 in (0x00, 0x01, 0x02, 0x03, 0x08, 0x0B, 0x18, 0x1A):
            e.rm = f3
        e.fu = FU['FDIV'] if f5 in (0x03, 0x0B) else FU['FPU']
        if e.fu == FU['FDIV']:
            e.lat, e.pl = LAT['FDIV'], 8
    elif opc == 0x73:                           # SYSTEM
        e.ser, e.lat, e.pl = 1, LAT['SER'], 0
        if f3 == 0:
            e.fu = FU['SYS']
            imm12 = w >> 20
            e.wfi = 1 if imm12 == 0x105 else 0
            e.ebrk = 1 if imm12 == 0x001 else 0
            e.dret = 1 if imm12 == 0x7B2 else 0
            if imm12 not in (0x000, 0x001, 0x302, 0x102, 0x7B2, 0x105):
                e.rs1, e.rs2 = rs1, rs2      # sfence 家族
        else:
            e.fu, e.rd, e.csra = FU['CSR'], rd, w >> 20
            e.csrop = {1: CSR['RW'], 2: CSR['RS'], 3: CSR['RC'],
                       5: CSR['RW'], 6: CSR['RS'], 7: CSR['RC']}[f3]
            if f3 >= 5:
                e.imm, e.rs2 = rs1, 0
            else:
                e.rs1 = rs1
    elif opc == 0x0B:                           # custom-0：XTheadBs / XTheadCmo
        # 编码布局（isa.md §2.8/§2.10）：rev/revw = {f12, f3=001}；CMO =
        # {bit31:26=0, bit25=携带 rs1, bits24:20=操作号, f3=0, rd=0}。
        f12 = w >> 20
        f6 = w >> 26
        if w in (0x0180000B, 0x0190000B, 0x01A0000B, 0x01B0000B):
            # XTheadSync（I-134）：32 bit 精确匹配；屏障/指令同步 ⇒ 串行化 SYS
            e.fu, e.ser = FU['SYS'], 1
            e.lat, e.pl = LAT['SER'], 0
            e.fi = 1 if w in (0x01A0000B, 0x01B0000B) else 0
        elif f3 == 1 and (w >> 27) == 0:          # th.addsl（I-131 前身，A/B 口对调）
            e.rd = rd
            e.rs1, e.rs2 = rs2, rs1             # dec_info 的 A/B 槽位口径
        elif f3 == 1 and f12 in (0x820, 0x900, 0x840, 0x860, 0x800):
            # rev/revw/ff0/ff1/tstnbz：f3=001 + f12 精确匹配，B 口不读 rs2
            e.rd, e.rs1 = rd, rs1
        elif f3 == 1 and f6 == 0x22:            # th.tst rd,rs1,imm6
            e.rd, e.rs1 = rd, rs1
            e.imm = (w >> 20) & 0x3F
        elif f3 == 1 and f6 == 0x04:            # th.srri（64 位循环右移）
            e.rd, e.rs1 = rd, rs1
            e.imm = (w >> 20) & 0x3F
        elif f3 == 1 and f6 == 0x05 and ((w >> 25) & 1) == 0:
            e.rd, e.rs1 = rd, rs1              # th.srriw（bit25 必须为 0）
            e.imm = (w >> 20) & 0x1F
        elif f3 == 1 and f6 in (0x08, 0x09, 0x0A):
            # XTheadMac（I-132，isa.md §2.7）：rd = rd ± (rs1 × rs2)
            #   bits31:26 选宽度口径 {D,W,H}、bit25 选 ±；rd 同时是第三源。
            e.fu, e.rd, e.rs1, e.rs2 = FU['MUL'], rd, rs1, rs2
            e.lat, e.pl = LAT['MUL'], 4
        elif f3 == 1 and f6 == 0x10:
            # XTheadCondMov（I-129）：rd = cond ? rs1 : rd_old（条件源 = rs2）
            e.fu, e.rd, e.rs1, e.rs2 = FU['MUL'], rd, rs1, rs2
            e.lat, e.pl = LAT['MUL'], 4
        elif f3 in (2, 3):                      # th.ext / th.extu
            e.rd, e.rs1 = rd, rs1
            e.imm = (((w >> 26) & 0x3F) << 6) | ((w >> 20) & 0x3F)
        elif f3 == 0 and rd == 0 and xth_cmo_legal(f12, rs1):
            # 本核退化为「串行化空操作」：不做 cacheop，只排空后退休。
            # is_cmo 自 2026-11-29 起是「CMO 类指令族（cbo.* ∪ th.*cache.* 21 条）」
            # 的标记（A-169 的 S 态 SPER 门控在 ex_sys 里消费它），这里随 RTL 置 1。
            e.fu, e.ser = FU['SYS'], 1
            e.lat, e.pl = LAT['SER'], 0
            e.cmo = 1
            if f12 & 0x20:              # bit25=1 的按行/按 set-way 形态读 rs1
                e.rs1 = rs1
        else:
            e.valid, e.fu = 0, FU['NOP']
    else:
        raise ValueError("no rule for opcode %#x" % opc)
    return e


def selectors(w, e):
    """执行期选择子（与 RTL dec32 的赋值逐项同口径，独立写在 ISA 手册上）。"""
    if not e.valid or e.fu == FU['NOP']:
        return
    opc = w & 0x7F
    f3 = (w >> 12) & 7
    f7 = w >> 25
    f6 = w >> 26
    f5 = w >> 27
    rs2 = (w >> 20) & 0x1F
    fmt = (w >> 25) & 3
    if opc in (0x37, 0x17):                         # LUI / AUIPC
        e.alu_op = ALU['LUI'] if opc == 0x37 else ALU['AUIPC']
        e.bsel = 1
    elif opc == 0x0B:                               # custom-0（XTheadBs/Ba）
        f12 = w >> 20
        if f3 == 1:
            if f6 in (0x08, 0x09, 0x0A):
                # XTheadMac：{D,W,H} × {+,-}
                e.mduop = MDUE[{(0x08, 0): 'MULA', (0x08, 1): 'MULS',
                                (0x09, 0): 'MULAW', (0x09, 1): 'MULSW',
                                (0x0A, 0): 'MULAH', (0x0A, 1): 'MULSH'}[(f6, (w >> 25) & 1)]]
            elif f6 == 0x10:
                # XTheadCondMov：bit25 选 eqz/nez
                e.mduop = MDUE['CMOVNEZ' if ((w >> 25) & 1) else 'CMOVEQZ']
            elif (w >> 27) == 0:
                # th.addsl：imm2=0 → ADD，1/2/3 → SH1ADD/SH2ADD/SH3ADD（A/B 已对调）
                e.alu_op = (ALU['ADD'], ALU['SH1ADD'],
                            ALU['SH2ADD'], ALU['SH3ADD'])[(w >> 25) & 3]
            elif f12 == 0x820:
                e.alu_op = ALU['REV8']
            elif f12 == 0x900:
                e.alu_op = ALU['REV8W']
            elif f12 == 0x840:
                e.alu_op = ALU['FF0']
            elif f12 == 0x860:
                e.alu_op = ALU['CLZ']           # ff1 = 连续 0 的个数 = clz
            elif f12 == 0x800:
                e.alu_op = ALU['TSTNBZ']
            elif f6 == 0x22:
                e.alu_op, e.bsel = ALU['BEXT'], 1
            elif f6 == 0x04:
                e.alu_op, e.bsel = ALU['ROR'], 1
            elif f6 == 0x05:
                e.alu_op, e.bsel = ALU['RORW'], 1
        elif f3 in (2, 3):
            e.alu_op = ALU['EXT'] if f3 == 2 else ALU['EXTU']
            e.bsel = 1
    elif opc == 0x6F:
        e.brop = BRE['JAL']
    elif opc == 0x67:
        e.brop = BRE['JALR']
    elif opc == 0x63:
        e.brop = BRE[BR_F3[f3]]
    elif opc == 0x13:                               # OP-IMM
        e.bsel = 1
        if f3 in (0, 2, 3, 4, 6, 7):
            e.alu_op = {0: 'ADD', 2: 'SLT', 3: 'SLTU', 4: 'XOR',
                        6: 'OR', 7: 'AND'}[f3]
        elif f3 == 1:
            e.alu_op = ({0x00: 'SLL', 0x0A: 'BSET', 0x12: 'BCLR',
                         0x1A: 'BINV'}.get(f6) or
                        {0: 'CLZ', 1: 'CTZ', 2: 'CPOP',
                         4: 'SEXT_B', 5: 'SEXT_H'}[rs2])
        else:
            e.alu_op = ({0x00: 'SRL', 0x10: 'SRA', 0x18: 'ROR',
                         0x0A: 'ORC_B', 0x12: 'BEXT', 0x1A: 'REV8'}[f6])
    elif opc == 0x33:                               # OP
        if f7 == 0x00:
            e.alu_op = ['ADD', 'SLL', 'SLT', 'SLTU', 'XOR', 'SRL', 'OR',
                        'AND'][f3]
        elif f7 == 0x20:
            e.alu_op = {0: 'SUB', 4: 'XNOR', 5: 'SRA', 6: 'ORN',
                        7: 'ANDN'}[f3]
        elif f7 == 0x01:
            e.mduop = MDUE[['MUL', 'MULH', 'MULHSU', 'MULHU', 'DIV', 'DIVU',
                            'REM', 'REMU'][f3]]
        elif f7 == 0x10:
            e.alu_op = {2: 'SH1ADD', 4: 'SH2ADD', 6: 'SH3ADD'}[f3]
        elif f7 == 0x05:
            if f3 in (1, 2, 3):
                e.mduop = MDUE[{1: 'CLMUL', 2: 'CLMULR', 3: 'CLMULH'}[f3]]
            else:
                e.alu_op = {4: 'MIN', 5: 'MINU', 6: 'MAX', 7: 'MAXU'}[f3]
        elif f7 == 0x30:
            e.alu_op = {1: 'ROL', 5: 'ROR'}[f3]
        elif f7 == 0x14:
            e.alu_op = 'BSET'
        elif f7 == 0x24:
            e.alu_op = {1: 'BCLR', 5: 'BEXT'}[f3]
        elif f7 == 0x34:
            e.alu_op = 'BINV'
        elif f7 == 0x07:
            e.alu_op = {5: 'CZERO_EQZ', 7: 'CZERO_NEZ'}[f3]
    elif opc == 0x1B:                               # OP-IMM-32
        e.bsel = 1
        if f3 == 0:
            e.alu_op = ALU['ADDW']
        elif f3 == 1:
            if f6 == 0x00:
                e.alu_op = ALU['SLLW']
            elif f6 == 0x02:
                e.alu_op = ALU['SLLI_UW']
            else:
                e.alu_op = ALU[{0: 'CLZW', 1: 'CTZW', 2: 'CPOPW'}[rs2]]
        else:
            e.alu_op = ALU[{0x00: 'SRLW', 0x10: 'SRAW', 0x18: 'RORW'}[f6]]
    elif opc == 0x3B:                               # OP-32
        if f7 == 0x00:
            e.alu_op = ALU[{0: 'ADDW', 1: 'SLLW', 5: 'SRLW'}[f3]]
        elif f7 == 0x20:
            e.alu_op = ALU[{0: 'SUBW', 5: 'SRAW'}[f3]]
        elif f7 == 0x30:
            e.alu_op = ALU[{1: 'ROLW', 5: 'RORW'}[f3]]
        elif f7 == 0x01:
            e.mduop = MDUE[('MULW' if f3 == 0 else
                            {4: 'DIVW', 5: 'DIVUW', 6: 'REMW',
                             7: 'REMUW'}[f3])]
        elif f7 == 0x04:
            e.alu_op = ALU['ADD_UW'] if f3 == 0 else ALU['ZEXT_H']
        elif f7 == 0x10:
            e.alu_op = ALU[('SH1ADD_UW' if f3 == 2 else
                            'SH2ADD_UW' if f3 == 4 else 'SH3ADD_UW')]
    elif opc in (0x07, 0x27):                       # LOAD-FP / STORE-FP
        f = {1: 'H', 2: 'S', 3: 'D'}[f3]
        e.fpfmt = FMT[f]
        e.dstfmt = FMT[f]
    elif opc in (0x43, 0x47, 0x4B, 0x4F):           # FMA
        e.fpop = FPO['FMA']
        e.fpfmt = dec_fmt(fmt)
        e.dstfmt = e.fpfmt
    elif opc == 0x53:                               # OP-FP
        e.fpfmt = dec_fmt(fmt)
        e.dstfmt = e.fpfmt
        if f5 in (0x00, 0x01, 0x02):
            e.fpop = FPO[{0x00: 'ADD', 0x01: 'SUB', 0x02: 'MUL'}[f5]]
        elif f5 == 0x03:
            e.fpop = FPO['DIV']
        elif f5 == 0x04:
            e.fpop = FPO[{0: 'SGNJ', 1: 'SGNJN', 2: 'SGNJX'}[f3]]
        elif f5 == 0x05:
            e.fpop = FPO[{0: 'MIN', 1: 'MAX'}[f3]]
        elif f5 == 0x08:                            # fmt = 目的，rs2 = 源
            e.fpop = FPO['CVT_FF']
            e.fpfmt = RS2FMT[rs2]                  # rs2 = 源格式码
            e.dstfmt = dec_fmt(fmt)                # fmt = 目的格式码
        elif f5 == 0x0B:
            e.fpop = FPO['SQRT']
        elif f5 == 0x14:
            e.fpop = FPO['CMP']                    # cmp_sel 不在选择子里
        elif f5 == 0x18:
            e.fpop = FPO['CVT_F2I']
        elif f5 == 0x1A:
            e.fpop = FPO['CVT_I2F']
        elif f5 == 0x1C:
            e.fpop = FPO['MV_XF'] if f3 == 0 else FPO['CLASS']
        elif f5 == 0x1E:
            e.fpop = FPO['MV_FX']
    if isinstance(e.alu_op, str):
        e.alu_op = ALU[e.alu_op]


def row(mnem, w, ln=0, pred=0, illegal=False, force_rs2=None):
    e = E()
    if ln:
        e.rvc = 1
    e.len = 2 if ln else 0
    if illegal:
        e.valid = 0
        e.fu = FU['NOP']
    else:
        src = w & 0xFFFF if ln else w
        if ln:
            src, _ok = rvc(w & 0xFFFF)
        e = decode(src)
        if ln:
            e.rvc, e.len = 1, 2
        if force_rs2 is not None:
            e.rs2 = force_rs2
        selectors(src, e)
    fields = [
        "%08x" % w, e.fu, e.valid, e.rd, e.rs1, e.rs2, "%016x" % e.imm,
        e.immchk, e.ld, e.st, e.sz, e.uns, e.amo, e.aq, e.rl, "%03x" % e.csra,
        e.csrop, e.br, e.ind, e.call, e.ret, e.bt, e.rm, e.rvc, e.len, e.ser,
        e.wfi, e.ebrk, e.dret, e.cmo, e.cbo, e.fi, e.tso, e.lat, e.pl,
        e.alu_op, e.bsel, e.brop, e.mduop, e.fpop, e.fpfmt, e.dstfmt,
    ]
    return " ".join(str(x) for x in fields) + "  # " + mnem


rows = []


# ------------------------------------------------- compressed encoders (Zca)
def c_ci(f3, rd, imm6, op=1):
    """CI 格式：C.ADDI/ADDIW/LI/LUI/SLLI（imm6 为 6 bit 有符号值）."""
    return (op | f3 << 13 | ((imm6 >> 5) & 1) << 12 | rd << 7 |
            (imm6 & 0x1F) << 2)


def c_cl(f3, rd, rs1p, uimm, isw=False):
    """CL 格式：C.LW/LD/FLD（rd、rs1p 为完整寄存器号 8..15）.

    isw=True 选择 C.LW/C.SW 的 uimm 位分配（uimm[2] 在 h[6]，uimm[6] 在 h[5]）。
    """
    if isw:
        ubits = ((uimm >> 6) & 1) << 5 | ((uimm >> 2) & 1) << 6
    else:
        ubits = ((uimm >> 6) & 3) << 5
    return (f3 << 13 | ((uimm >> 3) & 7) << 10 | (rs1p - 8) << 7 |
            ubits | (rd - 8) << 2)


def c_cs(f3, rs2p, rs1p, uimm, isw=False):
    """CS 格式（quadrant 0 的 store）：C.SW/SD/FSD."""
    if isw:
        ubits = ((uimm >> 6) & 1) << 5 | ((uimm >> 2) & 1) << 6
    else:
        ubits = ((uimm >> 6) & 3) << 5
    return (f3 << 13 | ((uimm >> 3) & 7) << 10 | (rs1p - 8) << 7 |
            ubits | (rs2p - 8) << 2)


def c_addi4spn(rd, nz):
    return (((nz >> 4) & 3) << 11 | ((nz >> 6) & 0xF) << 7 |
            ((nz >> 2) & 1) << 6 | ((nz >> 3) & 1) << 5 | (rd - 8) << 2)


def c_css(f3, rs2, uimm):
    """CSS 格式（quadrant 2 的 store）：C.SWSP/SDSP/FSDSP."""
    return (2 << 14 | 2 | f3 << 13 | ((uimm >> 3) & 7) << 10 |
            ((uimm >> 6) & 7) << 7 | rs2 << 2)


def c_swsp(rs2, uimm):
    return (6 << 13 | 2 | ((uimm >> 2) & 0xF) << 9 | ((uimm >> 6) & 3) << 7 |
            rs2 << 2)


def c_lwsp(rd, uimm):
    return (2 << 13 | 2 | ((uimm >> 5) & 1) << 12 | ((uimm >> 2) & 7) << 4 |
            ((uimm >> 6) & 3) << 2 | rd << 7)


def c_ldsp(f3, rd, uimm):
    return (f3 << 13 | 2 | ((uimm >> 5) & 1) << 12 | ((uimm >> 3) & 3) << 5 |
            ((uimm >> 6) & 7) << 2 | rd << 7)


def c_ca(bit12, rd, rs2):
    """C.MV/C.ADD（quadrant 2, f3=100）：bit12=0 -> MV, 1 -> ADD."""
    return 4 << 13 | 2 | bit12 << 12 | rd << 7 | rs2 << 2


def c_misc_imm(f2, r1p, imm6):
    """C.SRLI/SRAI/ANDI：imm6 的 bit5 落在 h[12]。"""
    return (4 << 13 | 1 | ((imm6 >> 5) & 1) << 12 | f2 << 10 |
            (r1p - 8) << 7 | (imm6 & 0x1F) << 2)


def c_misc_reg(bit12, sel, r1p, rs2p):
    """C.SUB/XOR/OR/AND（bit12=0）与 C.SUBW/ADDW（bit12=1）。"""
    return (4 << 13 | 1 | bit12 << 12 | 3 << 10 | sel << 5 |
            (r1p - 8) << 7 | (rs2p - 8) << 2)


def c_cj(off):
    h = 5 << 13 | 1
    for src, dst in ((11, 12), (4, 11), (9, 10), (8, 9), (10, 8), (6, 7),
                     (7, 6), (3, 5), (2, 4), (1, 3), (5, 2)):
        h |= ((off >> src) & 1) << dst
    return h


def c_cb(f3, rs1p, off):
    h = f3 << 13 | 1
    for src, dst in ((8, 12), (4, 11), (3, 10), (7, 6), (6, 5), (2, 4),
                     (1, 3), (5, 2)):
        h |= ((off >> src) & 1) << dst
    return h | (rs1p - 8) << 7


def c_addi16sp(nz):
    h = 3 << 13 | 2 << 7 | 1
    for src, dst in ((9, 12), (4, 6), (6, 5), (8, 4), (7, 3), (5, 2)):
        h |= ((nz >> src) & 1) << dst
    return h


def c_lui(rd, imm18):
    h = 3 << 13 | rd << 7 | 1
    h |= ((imm18 >> 17) & 1) << 12
    h |= ((imm18 >> 12) & 0x1F) << 2
    return h


def add(mnem, w, ln=0, illegal=False, force_rs2=None):
    rows.append(row(mnem, w, ln, illegal=illegal, force_rs2=force_rs2))


def addc(mnem, h, illegal=None):
    w, ok = rvc(h & 0xFFFF)
    if illegal is None:
        illegal = not ok
    rows.append(row("%s [0x%04x]" % (mnem, h & 0xFFFF), h & 0xFFFF,
                    ln=2, illegal=illegal))


# ---- U 型 ----
add("lui x5,0x12345", U(0x37, 5, 0x12345000))
add("lui x5,0xfffff000", U(0x37, 5, 0xFFFFF000))
add("auipc x1,0x800", U(0x17, 1, 0x800))
# ---- 跳转 ----
add("jal x1,+8", J(0x6F, 1, 8))
add("jal x0,-8", J(0x6F, 0, 0xFFFFF8))
add("jal x5,+0x7fffe", J(0x6F, 5, 0x7FFFE))
add("jalr x1,12(x2)", I(0x67, 1, 0, 2, 12))
add("jalr x0,0(x1)", I(0x67, 0, 0, 1, 0))
add("jalr x0,0(x5)", I(0x67, 0, 0, 5, 0))
add("jalr x3,-4(x4)", I(0x67, 3, 0, 4, 0xFFC))
# ---- 条件分支 ----
for name, f3 in (("beq", 0), ("bne", 1), ("blt", 4), ("bge", 5), ("bltu", 6),
                 ("bgeu", 7)):
    add("%s x1,x2,+16" % name, B(0x63, f3, 1, 2, 16))
add("bgeu x3,x4,-2048", B(0x63, 7, 3, 4, 0x800))
# ---- load / store ----
for name, f3 in (("lb", 0), ("lh", 1), ("lw", 2), ("ld", 3), ("lbu", 4),
                 ("lhu", 5), ("lwu", 6)):
    add("%s x7,-8(x8)" % name, I(0x03, 7, f3, 8, 0xFF8))
for name, f3 in (("sb", 0), ("sh", 1), ("sw", 2), ("sd", 3)):
    add("%s x9,32(x10)" % name, S(0x23, f3, 10, 9, 32))
# ---- OP ----
for name, f3, f7 in (("add", 0, 0), ("sll", 1, 0), ("slt", 2, 0), ("sltu", 3, 0),
                     ("xor", 4, 0), ("srl", 5, 0), ("or", 6, 0), ("and", 7, 0),
                     ("sub", 0, 0x20), ("sra", 5, 0x20), ("orn", 6, 0x20),
                     ("andn", 7, 0x20), ("xnor", 4, 0x20), ("min", 4, 0x05),
                     ("minu", 5, 0x05), ("max", 6, 0x05), ("maxu", 7, 0x05),
                     ("rol", 1, 0x30), ("ror", 5, 0x30), ("bset", 1, 0x14),
                     ("bclr", 1, 0x24), ("bext", 5, 0x24), ("binv", 1, 0x34),
                     ("czero.eqz", 5, 0x07), ("czero.nez", 7, 0x07),
                     ("sh1add", 2, 0x10), ("sh2add", 4, 0x10),
                     ("sh3add", 6, 0x10)):
    add("%s x11,x12,x13" % name, R(0x33, 11, f3, 12, 13, f7))
for name, f3 in (("clmul", 1), ("clmulr", 2), ("clmulh", 3)):
    add("%s x11,x12,x13" % name, R(0x33, 11, f3, 12, 13, 0x05))
for name, f3 in (("mul", 0), ("mulh", 1), ("mulhsu", 2), ("mulhu", 3)):
    add("%s x11,x12,x13" % name, R(0x33, 11, f3, 12, 13, 0x01))
for name, f3 in (("div", 4), ("divu", 5), ("rem", 6), ("remu", 7)):
    add("%s x11,x12,x13" % name, R(0x33, 11, f3, 12, 13, 0x01))
# ---- OP-IMM ----
for name, f3 in (("addi", 0), ("slti", 2), ("sltiu", 3), ("xori", 4),
                 ("ori", 6), ("andi", 7)):
    add("%s x11,x12,-1" % name, I(0x13, 11, f3, 12, 0xFFF))
add("slli x11,x12,63", I(0x13, 11, 1, 12, 63))
add("srli x11,x12,32", I(0x13, 11, 5, 12, 32))
add("srai x11,x12,63", I(0x13, 11, 5, 12, 0x400 | 63))
add("rori x11,x12,17", I(0x13, 11, 5, 12, 0x600 | 17))
add("bseti x11,x12,40", I(0x13, 11, 1, 12, 0x280 | 40))
add("bclri x11,x12,9", I(0x13, 11, 1, 12, 0x480 | 9))
add("binvi x11,x12,33", I(0x13, 11, 1, 12, 0x680 | 33))
add("bexti x11,x12,5", I(0x13, 11, 5, 12, 0x480 | 5))
for name, f3, imm in (("clz", 1, 0x600), ("ctz", 1, 0x601), ("cpop", 1, 0x602),
                      ("sext.b", 1, 0x604), ("sext.h", 1, 0x605),
                      ("orc.b", 5, 0x287), ("rev8", 5, 0x6B8)):
    add("%s x11,x12" % name, I(0x13, 11, f3, 12, imm))
# ---- custom-0：XTheadBs rev/revw + XTheadCmo（I-101）----
add("th.rev x7,x6", 0x8203138B)          # act4/ledger 取证编码
add("th.rev x0,x0", 0x8200100B)
add("th.revw x7,x6", 0x9003138B)
add("th.revw x31,x1", 0x90009F8B)
# ---- custom-0：XTheadBs ff0/ff1/ext/extu/tst/tstnbz/srri/srriw（I-115）----
add("th.ff0 x7,x6", 0x8403138B)
add("th.ff1 x7,x6", 0x8603138B)
add("th.tstnbz x7,x6", 0x8003138B)


def xth_f12(rd, rs1, f12):
    return ((f12 & 0xFFF) << 20) | (1 << 12) | (rd << 7) | (rs1 << 15) | 0x0B


def xth_imm6(rd, rs1, f6, imm, bits=6):
    return (((f6 & 0x3F) << 26) | ((imm & ((1 << bits) - 1)) << 20) |
            (1 << 12) | (rd << 7) | (rs1 << 15) | 0x0B)


def xth_ext(rd, rs1, hi, lo, u=False):
    return (((hi & 0x3F) << 26) | ((lo & 0x3F) << 20) |
            ((3 if u else 2) << 12) | (rd << 7) | (rs1 << 15) | 0x0B)


add("th.ff0 x31,x1", xth_f12(31, 1, 0x840))
add("th.ff1 x0,x31", xth_f12(0, 31, 0x860))
add("th.tstnbz x1,x31", xth_f12(1, 31, 0x800))
# tst：imm6 边界 0 / 63
add("th.tst x7,x6,0", xth_imm6(7, 6, 0x22, 0))
add("th.tst x7,x6,63", xth_imm6(7, 6, 0x22, 63))
add("th.tst x7,x6,13", 0x88D3138B)       # 规格取证编码
# srri / srriw：imm 边界 0 / 中间 / 最大
add("th.srri x7,x6,0", xth_imm6(7, 6, 0x04, 0))
add("th.srri x7,x6,13", 0x10D3138B)      # 规格取证编码
add("th.srri x7,x6,63", xth_imm6(7, 6, 0x04, 63))
add("th.srriw x7,x6,0", xth_imm6(7, 6, 0x05, 0, 5))
add("th.srriw x7,x6,13", 0x14D3138B)     # 规格取证编码
add("th.srriw x7,x6,31", xth_imm6(7, 6, 0x05, 31, 5))
# ext / extu：位段边界（1 bit / 3 bit / 全宽 / 空位段）
add("th.ext x14,x12,0,0", xth_ext(14, 12, 0, 0))
add("th.ext x14,x12,5,3", 0x1436270B)    # 规格取证编码
add("th.ext x14,x12,63,0", xth_ext(14, 12, 63, 0))
add("th.ext x14,x12,3,5", xth_ext(14, 12, 3, 5))       # 空位段 → 0
add("th.extu x14,x12,0,0", xth_ext(14, 12, 0, 0, u=True))
add("th.extu x14,x12,5,3", 0x1436370B)   # 规格取证编码
add("th.extu x14,x12,63,0", xth_ext(14, 12, 63, 0, u=True))
add("th.extu x14,x12,3,5", xth_ext(14, 12, 3, 5, u=True))
add("illegal: th.srriw bit25=1", xth_imm6(7, 6, 0x05, 0x20 | 3, 6), illegal=True)
# ---- custom-0：XTheadBa addsl（I-131 前身；mask 0xf800_707f ⇒ 0x0000_100b）----
def xth_addsl(rd, rs1, rs2, imm2):
    return (0x0B | (1 << 12) | (rd << 7) | (rs1 << 15) | (rs2 << 20) |
            ((imm2 & 3) << 25))


for _i in range(4):
    add("th.addsl x7,x6,x5,%d" % _i, xth_addsl(7, 6, 5, _i))
add("th.addsl x7,x6,x7,2", xth_addsl(7, 6, 7, 2))   # rd==rs2（被移位者即目的）
add("th.addsl x7,x7,x5,3", xth_addsl(7, 7, 5, 3))   # rd==rs1（加数即目的）
add("th.addsl x7,x7,x7,1", xth_addsl(7, 7, 7, 1))   # 三源同寄存器
add("th.addsl t5,t1,t5,2", 0x05E31F0B)             # coremark 原始字取证
# ---- custom-0：XTheadSync 4 条（I-134，32 bit 精确匹配）----
add("sync", 0x0180000B)
add("sync.s", 0x0190000B)
add("sync.i", 0x01A0000B)
add("sync.is", 0x01B0000B)
# ---- custom-0：XTheadMac 6 条 + XTheadCondMov 2 条（I-129/I-132）----
# bits31:26 选宽度口径 {D,W,H}（0x08/0x09/0x0a）× bit25 选 ±；CMOV 的 bits31:26=0x10。
def xth_mac(rd, rs1, rs2, f6, sub):
    return (0x0B | (1 << 12) | (rd << 7) | (rs1 << 15) | (rs2 << 20) |
            (f6 << 26) | (int(bool(sub)) << 25))


for _mn, _f6, _sub in (("th.mula", 0x08, 0), ("th.muls", 0x08, 1),
                       ("th.mulaw", 0x09, 0), ("th.mulsw", 0x09, 1),
                       ("th.mulah", 0x0A, 0), ("th.mulsh", 0x0A, 1)):
    add("%s x7,x6,x5" % _mn, xth_mac(7, 6, 5, _f6, _sub))       # 三寄存器互异
    add("%s x7,x7,x5" % _mn, xth_mac(7, 7, 5, _f6, _sub))       # rd==rs1
    add("%s x7,x6,x7" % _mn, xth_mac(7, 6, 7, _f6, _sub))       # rd==rs2
    add("%s x0,x6,x5" % _mn, xth_mac(0, 6, 5, _f6, _sub))       # rd==x0（丢弃）
add("th.muls x5,x11,x12", 0x22C5928B)                            # 取证编码位图
add("th.mulaw x5,x11,x12", 0x24C5928B)
add("th.mulsw x5,x11,x12", 0x26C5928B)
add("th.mulah x5,x11,x12", 0x28C5928B)
add("th.mulsh x5,x11,x12", 0x2AC5928B)


def xth_cmov(rd, rs1, rs2, nez):
    return (0x0B | (1 << 12) | (rd << 7) | (rs1 << 15) | (rs2 << 20) |
            (0x10 << 26) | (int(bool(nez)) << 25))


add("th.mveqz x7,x6,x3", 0x4033138B)     # 规格取证编码（binutils 双向核对）
add("th.mvnez x7,x6,x3", 0x4233138B)     # 规格取证编码
add("th.mveqz x7,x6,x7", xth_cmov(7, 6, 7, 0))   # rd==rs2（条件源即目的）
add("th.mveqz x7,x7,x5", xth_cmov(7, 7, 5, 0))   # rd==rs1（搬移源即目的）
add("th.mvnez x7,x6,x0", xth_cmov(7, 6, 0, 1))   # 条件源 = x0（恒不成立）
add("th.mveqz x0,x6,x5", xth_cmov(0, 6, 5, 0))   # rd==x0
add("th.mveqz x5,x11,x12", 0x40C5928B)
add("th.mvnez x5,x11,x12", 0x42C5928B)
# f3=100 现在是 XTheadMemIdx（IA/UR/LR* 已实现）；「无符号 64 位」选择子
# （bits31:27 = 11100）在 I-110 之后**有归属**（`th.lwd`）—— 见下面的 MemPair 向量；
# 仍未分配的 11101（0x1D）继续做非法样本。
add("illegal: MemIdx selector=11101 (unassigned)",
    ((0x1D) << 27) | (5 << 20) | (6 << 15) | (4 << 12) | (7 << 7) | 0x0B,
    illegal=True)


# XTheadMemPair（I-110）的**字段级**期望写在 tb_decode.sv 的内联定向段里
# （`chke()` 逐字段），这里不重复造第二份 Python 译码实现：本文件的向量按
# `decode()/selectors()` 的模型出字段，模型不含 MemPair ⇒ 混进来会产出错误的
# 期望值。非法样本（11101 / swud）仍在这里，因为非法形态只需要"默认字段"。


def cmo(mnem, f12, rs1=0):
    add(mnem, (f12 << 20) | (rs1 << 15) | 0x0B)


for _mn, _f12 in (("th.dcache.call", 0x001), ("th.dcache.iall", 0x002),
                  ("th.dcache.ciall", 0x003), ("th.icache.iall", 0x010),
                  ("th.icache.ialls", 0x011), ("th.l2cache.call", 0x015),
                  ("th.l2cache.iall", 0x016), ("th.l2cache.ciall", 0x017)):
    cmo(_mn, _f12)
for _mn, _f12 in (("th.dcache.csw", 0x021), ("th.dcache.isw", 0x022),
                  ("th.dcache.cisw", 0x023), ("th.dcache.cval1", 0x024),
                  ("th.dcache.cva", 0x025), ("th.dcache.iva", 0x026),
                  ("th.dcache.civa", 0x027), ("th.dcache.cpal1", 0x028),
                  ("th.dcache.cpa", 0x029), ("th.dcache.ipa", 0x02a),
                  ("th.dcache.cipa", 0x02b), ("th.icache.iva", 0x030),
                  ("th.icache.ipa", 0x038)):
    cmo(_mn + " x6", _f12, rs1=6)
add("illegal: custom-0 op 0x004", 0x0040000B, illegal=True)
# RVV 访存 lumop/sumop：whole-register(0x08)/mask(0x0B) 仍未实现 ⇒ 非法；
# FFO（lumop=0x10）自 2026-12-04 起**只**在 unit-stride load 上合法（§7.5），
# store 的 sumop=0x10 仍是非法编码（负例锚点）。
add("illegal: vse32.v sumop=0x10 (FFO 只定义于 load)", 0x030562A7, illegal=True)
add("illegal: vl1re8.v lumop=0x08", 0x02850287, illegal=True)
add("illegal: vsm.v sumop=0x0B", 0x02B502A7, illegal=True)
add("illegal: vs1r.v sumop=0x08", 0x028502A7, illegal=True)
add("illegal: custom-0 op 0x01c", 0x01C0000B, illegal=True)
add("illegal: th.dcache.call rs1!=0", 0x0013000B, illegal=True)
add("illegal: th.icache.ialls rs1!=0", 0x0113000B, illegal=True)
add("illegal: th.rev f3=0", 0x8200100B & ~0x7000, illegal=True)
# ---- OP-32 ----
for name, f3, f7 in (("addw", 0, 0), ("sllw", 1, 0), ("srlw", 5, 0),
                     ("subw", 0, 0x20), ("sraw", 5, 0x20), ("rolw", 1, 0x30),
                     ("rorw", 5, 0x30), ("add.uw", 0, 0x04),
                     ("sh1add.uw", 2, 0x10), ("sh2add.uw", 4, 0x10),
                     ("sh3add.uw", 6, 0x10)):
    add("%s x11,x12,x13" % name, R(0x3B, 11, f3, 12, 13, f7))
add("zext.h x11,x12", R(0x3B, 11, 4, 12, 0, 0x04))
add("mulw x11,x12,x13", R(0x3B, 11, 0, 12, 13, 0x01))
for name, f3 in (("divw", 4), ("divuw", 5), ("remw", 6), ("remuw", 7)):
    add("%s x11,x12,x13" % name, R(0x3B, 11, f3, 12, 13, 0x01))
# ---- OP-IMM-32 ----
add("addiw x11,x12,-2048", I(0x1B, 11, 0, 12, 0x800))
add("slliw x11,x12,31", I(0x1B, 11, 1, 12, 31))
add("srliw x11,x12,7", I(0x1B, 11, 5, 12, 7))
add("sraiw x11,x12,31", I(0x1B, 11, 5, 12, 0x400 | 31))
add("roriw x11,x12,3", I(0x1B, 11, 5, 12, 0x600 | 3))
add("slli.uw x11,x12,32", I(0x1B, 11, 1, 12, 0x080 | 32))
add("clzw x11,x12", I(0x1B, 11, 1, 12, 0x600))
add("ctzw x11,x12", I(0x1B, 11, 1, 12, 0x601))
add("cpopw x11,x12", I(0x1B, 11, 1, 12, 0x602))
# ---- AMO ----
add("amoadd.w.aqrl x11,x13,(x12)",
    R(0x2F, 11, 2, 12, 13, 0x00 << 2) | 3 << 25)
add("amoswap.d x11,x13,(x12)", R(0x2F, 11, 3, 12, 13, 0x01 << 2))
add("amomaxu.w x11,x13,(x12)", R(0x2F, 11, 2, 12, 13, 0x1C << 2))
add("lr.w x11,(x12)", R(0x2F, 11, 2, 12, 0, 0x02 << 2))
add("sc.d x11,x13,(x12)", R(0x2F, 11, 3, 12, 13, 0x03 << 2))
# ---- FENCE / CBO ----
add("fence iorw,iorw", 0x0FF0000F)
add("fence.tso", 0x8330000F)
add("fence w,r", 0x0220000F)
# fm 是保留字段：base 实现 MUST 忽略（不得因 fm!=0 判非法），按普通 FENCE 执行。
# 0x1330000F（fm=1）即 ACT4 I-fence-00 的编码。
for fm in (1, 2, 4, 7):
    add("fence fm=%d reserved -> normal fence" % fm,
        0x0000000F | (fm << 28) | 0x03300000)
add("pause", 0x0100000F)
add("fence.i", 0x0000100F)
for name, imm in (("cbo.inval", 0x000), ("cbo.clean", 0x001),
                  ("cbo.flush", 0x002), ("cbo.zero", 0x004)):
    add("%s (x12)" % name, 0x0000200F | imm << 20 | 12 << 15)
# ---- SYSTEM ----
add("ecall", 0x00000073)
add("ebreak", 0x00100073)
add("mret", 0x30200073)
add("sret", 0x10200073)
add("dret", 0x7B200073)
add("wfi", 0x10500073)
add("sfence.vma x1,x2", R(0x73, 0, 0, 1, 2, 0x09))
add("sinval.vma x1,x2", R(0x73, 0, 0, 1, 2, 0x0B))
add("sfence.w.inval", R(0x73, 0, 0, 0, 0, 0x0C))
add("sfence.inval.ir", R(0x73, 0, 0, 0, 0, 0x0D))
# ---- CSR ----
for name, f3 in (("csrrw", 1), ("csrrs", 2), ("csrrc", 3)):
    add("%s x5,mstatus,x6" % name, I(0x73, 5, f3, 6, 0x300))
for name, f3 in (("csrrwi", 5), ("csrrsi", 6), ("csrrci", 7)):
    add("%s x5,mepc,9" % name, I(0x73, 5, f3, 9, 0x341))
# ---- FP load/store ----
for name, f3 in (("flh", 1), ("flw", 2), ("fld", 3)):
    add("%s f5,24(x12)" % name, I(0x07, 5, f3, 12, 24))
for name, f3 in (("fsh", 1), ("fsw", 2), ("fsd", 3)):
    add("%s f5,-32(x12)" % name, S(0x27, f3, 12, 5, 0xFE0))
# ---- OP-FP ----
add("fadd.s f5,f6,f7", FP(0x00, 5, 0, 6, 7, 0))
add("fadd.d f5,f6,f7,rtz", FP(0x00, 5, 1, 6, 7, 1))
add("fsub.h f5,f6,f7,dyn", FP(0x01, 5, 7, 6, 7, 2))
add("fmul.s f5,f6,f7", FP(0x02, 5, 0, 6, 7, 0))
add("fdiv.s f5,f6,f7", FP(0x03, 5, 0, 6, 7, 0))
add("fdiv.d f5,f6,f7", FP(0x03, 5, 1, 6, 7, 1))
add("fsqrt.d f5,f6", FP(0x0B, 5, 1, 6, 0, 1))
add("fsgnj.s f5,f6,f7", FP(0x04, 5, 0, 6, 7, 0))
add("fsgnjx.d f5,f6,f7", FP(0x04, 5, 2, 6, 7, 1))
add("fmin.s f5,f6,f7", FP(0x05, 5, 0, 6, 7, 0))
add("fmax.h f5,f6,f7", FP(0x05, 5, 1, 6, 7, 2))
add("fcvt.s.d f5,f6", FP(0x08, 5, 0, 6, 1, 0))   # fmt=目的 S，rs2=源 D
add("fcvt.d.h f5,f6", FP(0x08, 5, 1, 6, 2, 1))   # fmt=目的 D，rs2=源 H
add("fcvt.h.s f5,f6", FP(0x08, 5, 0, 6, 0, 2))   # fmt=目的 H，rs2=源 S
add("fcvt.w.s x5,f6", FP(0x18, 5, 0, 6, 0, 0))
add("fcvt.lu.d x5,f6,rtz", FP(0x18, 5, 1, 6, 3, 1))
add("fcvt.h.wu f5,x6,dyn", FP(0x1A, 5, 7, 6, 1, 2))
add("fcvt.s.l f5,x6", FP(0x1A, 5, 0, 6, 2, 0))
add("fmv.x.w x5,f6", FP(0x1C, 5, 0, 6, 0, 0))
add("fclass.d x5,f6", FP(0x1C, 5, 1, 6, 0, 1))
add("fmv.w.x f5,x6", FP(0x1E, 5, 0, 6, 0, 0))
add("feq.s x5,f6,f7", FP(0x14, 5, 2, 6, 7, 0))
add("flt.d x5,f6,f7", FP(0x14, 5, 1, 6, 7, 1))
add("fle.h x5,f6,f7", FP(0x14, 5, 0, 6, 7, 2))
# ---- FMA ----
add("fmadd.s f5,f6,f7,f8", FMA(0x43, 5, 0, 6, 7, 8, 0))
add("fmsub.d f5,f6,f7,f8,rtz", FMA(0x47, 5, 1, 6, 7, 8, 1))
add("fnmsub.h f5,f6,f7,f8,dyn", FMA(0x4B, 5, 7, 6, 7, 8, 2))
add("fnmadd.d f5,f6,f7,f8", FMA(0x4F, 5, 0, 6, 7, 8, 1))
# ---- RVC ----
addc("c.addi4spn x8,sp,8", c_addi4spn(8, 8))
addc("c.lw x9,4(x10)", c_cl(2, 9, 10, 4, isw=True))
addc("c.ld x11,8(x12)", c_cl(3, 11, 12, 8))
addc("c.sw x9,4(x10)", c_cs(6, 9, 10, 4, isw=True))
addc("c.sd x11,8(x12)", c_cs(7, 11, 12, 8))
addc("c.fld f9,16(x10)", c_cl(1, 9, 10, 16))
addc("c.fsd f11,24(x12)", c_cs(5, 11, 12, 24))
addc("c.nop", c_ci(0, 0, 0))
addc("c.addi x5,-1", c_ci(0, 5, -1))
addc("c.addiw x5,1", c_ci(1, 5, 1))
addc("c.li x6,-2", c_ci(2, 6, -2))
addc("c.lui x7,-0x1000", c_lui(7, 0x3FFE0))
addc("c.addi16sp sp,-16", c_addi16sp(-16))
addc("c.srli x8,3", c_misc_imm(0, 8, 3))
addc("c.srai x8,63", c_misc_imm(1, 8, 63))
addc("c.andi x8,-1", c_misc_imm(2, 8, -1))
addc("c.sub x8,x8,x9", c_misc_reg(0, 0, 8, 9))
addc("c.xor x8,x8,x9", c_misc_reg(0, 1, 8, 9))
addc("c.or x8,x8,x9", c_misc_reg(0, 2, 8, 9))
addc("c.and x8,x8,x9", c_misc_reg(0, 3, 8, 9))
addc("c.subw x8,x8,x9", c_misc_reg(1, 0, 8, 9))
addc("c.addw x8,x8,x9", c_misc_reg(1, 1, 8, 9))
addc("c.j -2", c_cj(-2))
addc("c.beqz x8,-4", c_cb(6, 8, -4))
addc("c.bnez x8,+4", c_cb(7, 8, 4))
addc("c.slli x5,1", c_ci(0, 5, 1, op=2))
addc("c.fldsp f5,8(sp)", c_ldsp(1, 5, 8))
addc("c.lwsp x6,4(sp)", c_lwsp(6, 4))
addc("c.ldsp x7,8(sp)", c_ldsp(3, 7, 8))
addc("c.jr x1", c_ca(0, 1, 0))
addc("c.jalr x5", c_ca(1, 5, 0))
addc("c.mv x5,x6", c_ca(0, 5, 6))
addc("c.add x5,x6", c_ca(1, 5, 6))
addc("c.ebreak", c_ca(1, 0, 0))
addc("c.swsp x6,4(sp)", c_swsp(6, 4))
addc("c.sdsp x7,8(sp)", c_css(7, 7, 8))
addc("c.fsdsp f6,8(sp)", c_css(5, 6, 8))
# ---- Zcb（ENABLE_ZC 默认 1；编码逐一核对 xpack binutils 2.45 的汇编输出）----
addc("c.lbu x8,0(x8)", 0x8000)
addc("c.lbu x10,0(x11)", 0x8188)
addc("c.lbu x10,1(x11)", 0x81C8)
addc("c.lbu x10,2(x11)", 0x81A8)
addc("c.lbu x10,3(x11)", 0x81E8)
addc("c.lhu x10,0(x11)", 0x8588)
addc("c.lhu x10,2(x11)", 0x85A8)
addc("c.lh x10,0(x11)", 0x85C8)
addc("c.lh x10,2(x11)", 0x85E8)
addc("c.sb x10,0(x11)", 0x8988)
addc("c.sb x10,1(x11)", 0x89C8)
addc("c.sb x10,2(x11)", 0x89A8)
addc("c.sb x10,3(x11)", 0x89E8)
addc("c.sh x10,0(x11)", 0x8D88)
addc("c.sh x10,2(x11)", 0x8DA8)
addc("c.zext.b x10", 0x9D61)
addc("c.zext.b x12", 0x9E61)
addc("c.sext.b x10", 0x9D65)
addc("c.zext.h x10", 0x9D69)
addc("c.sext.h x10", 0x9D6D)
addc("c.zext.w x10", 0x9D71)
addc("c.not x10", 0x9D75)
addc("c.not x15", 0x9FF5)
addc("c.mul x10,x11", 0x9D4D)
addc("c.mul x11,x10", 0x9DC9)
# ---- 非法编码 ----
add("illegal: lb funct3=7", I(0x03, 5, 7, 6, 0), illegal=True)
add("illegal: sb funct3=4", S(0x23, 4, 6, 5, 0), illegal=True)
add("illegal: branch funct3=2", B(0x63, 2, 1, 2, 8), illegal=True)
add("illegal: branch funct3=3", B(0x63, 3, 1, 2, 8), illegal=True)
add("illegal: OP funct7=0x02", R(0x33, 5, 0, 6, 7, 0x02), illegal=True)
add("illegal: OP funct7=0x20 f3=2", R(0x33, 5, 2, 6, 7, 0x20), illegal=True)
add("illegal: OP funct7=0x20 f3=3", R(0x33, 5, 3, 6, 7, 0x20), illegal=True)
add("illegal: OP-32 funct7=1 f3=2", R(0x3B, 5, 2, 6, 7, 0x01), illegal=True)
add("illegal: opcode 0x7f", 0x0000007F, illegal=True)
add("illegal: OP-FP fmt=Q", FP(0x00, 5, 0, 6, 7, 3), illegal=True)
add("illegal: OP-FP funct5=0x1f", FP(0x1F, 5, 0, 6, 7, 0), illegal=True)
add("illegal: fcvt.d.d", FP(0x08, 5, 0, 6, 1, 1), illegal=True)
add("illegal: fma rm=5", FMA(0x43, 5, 5, 6, 7, 8, 0), illegal=True)
add("illegal: AMO funct3=0", R(0x2F, 5, 0, 6, 7, 0x00 << 2), illegal=True)
add("illegal: AMO funct5=5", R(0x2F, 5, 2, 6, 7, 0x05 << 2), illegal=True)
add("illegal: sfence.vma rd!=0", R(0x73, 5, 0, 1, 2, 0x09), illegal=True)
add("illegal: cbo rd!=0", 0x0000200F | 0x001 << 20 | 12 << 15 | 5 << 7,
    illegal=True)
add("illegal: HLV (f3=100)", I(0x73, 5, 4, 6, 0x600), illegal=True)
addc("illegal: c.addi4spn 0", 0x0000)
addc("illegal: c.lui imm=0", c_lui(5, 0))
addc("illegal: c.jr x0 (Zcmt)", c_ca(0, 0, 0))
addc("c.slli x0 (HINT)", c_ci(0, 0, 1, op=2))
addc("c.add x0,x6 (HINT)", c_ca(1, 0, 6))
addc("c.addi x0,5 (HINT)", c_ci(0, 0, 5))
addc("c.li x0,-1 (HINT)", c_ci(2, 0, -1))
addc("c.mv x0,x6 (HINT)", c_ca(0, 0, 6))
addc("illegal: Zcb q0 [12:10]=100 (Zcmp/保留)", 0x9000)
addc("illegal: Zcb q0 [12:10]=101", 0x9400)
addc("illegal: Zcb C.SH h[6]=1", 0x8DC8)
addc("illegal: Zcb unary op=110", 0x9D79)
addc("illegal: Zcb unary op=111", 0x9D7D)
addc("illegal: Zcb q0 [12:10]=110", 0x9800)
addc("illegal: Zcb q0 [12:10]=111", 0x9C00)
addc("illegal: c.addiw x0", c_ci(1, 0, 1))
addc("illegal: c.lwsp x0", c_lwsp(0, 4))
addc("c.fldsp f0,8(sp)", c_ldsp(1, 0, 8))   # I-154：f0 是合法目的（rd!=x0 只约束整数 C.LWSP/C.LDSP）
addc("illegal: c.addi16sp 0", c_addi16sp(0))

out = sys.argv[1] if len(sys.argv) > 1 else "verification/tb/unit/decode/directed_vectors.txt"
with open(out, "w") as f:
    f.write("# 定向译码语料：42 token/行 + 助记符注释（格式见 gen_directed.py 头）\n")
    for r in rows:
        f.write(r + "\n")
print("directed rows:", len(rows))
