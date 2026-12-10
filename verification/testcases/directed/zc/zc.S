# zc.S — Zcb 全条 + Zcd（C.FLD/C.FSD）端到端定向回归（OPENPIF，ENABLE_ZC=1）
#
# 覆盖（Zcb 12 条全量 + 立即数变体）：
#   c.lbu  uimm=0/1/2/3          c.lhu uimm=0/2
#   c.lh   uimm=0/2（含符号扩展） c.sb  uimm=0/1/2/3
#   c.sh   uimm=0/2              c.zext.b c.sext.b c.zext.h c.sext.h
#   c.zext.w c.not c.mul
#   Zcd：c.fld f10,0(s0) / c.fsd f10,0(a2)
#
# Zcb 16 bit 编码用 `.2byte` 写死（xpack binutils 2.45 `-march=rv64gc_zcb_zba_zbb`
# 汇编输出逐一核对；编码见每行注释），因此本用例不要求工具链认识 zcb。
# 一元/乘法的 rd'/rs1'/rs2' 都落在 x8-x15（s0/s1/a0/a1/a2）。
#
# 判据：全部检查通过时 tohost = 1；任一检查失败写 tohost = 100+序号 并自环。
# 数据：
#   buf  = 0xFEDCBA98_76543210, 0x01234567_89ABCDEF（小端字节 10 32 54 76 98 BA DC FE ...）
#   buf2 = 0（store 用，初始为 0）
    .section .text.init
    .globl _start

.macro CK reg, expect, code
    li   t1, \expect
    beq  \reg, t1, 1f
    li   t0, 0x80001000
    li   t2, \code
    sw   t2, 0(t0)
0:  j    0b
1:
.endm

_start:
    la   s0, buf
    la   a2, buf2
    addi s1, s0, 6              # s1 = buf+6（c.lh 的符号扩展用例）

    # ---- c.lbu：4 个 uimm ----
    .2byte 0x8008               # c.lbu a0,0(s0)
    CK   a0, 0x10, 101
    .2byte 0x8048               # c.lbu a0,1(s0)
    CK   a0, 0x32, 102
    .2byte 0x8028               # c.lbu a0,2(s0)
    CK   a0, 0x54, 103
    .2byte 0x8068               # c.lbu a0,3(s0)
    CK   a0, 0x76, 104

    # ---- c.lhu：uimm=0/2（零扩展）----
    .2byte 0x8408               # c.lhu a0,0(s0)
    CK   a0, 0x3210, 105
    .2byte 0x8428               # c.lhu a0,2(s0)
    CK   a0, 0x7654, 106

    # ---- c.lh：uimm=0/2（符号扩展）----
    .2byte 0x8448               # c.lh a0,0(s0)
    CK   a0, 0x3210, 107
    .2byte 0x84c8               # c.lh a0,0(s1)   → 0xFEDC 符号扩展到 64 bit
    CK   a0, 0xFFFFFFFFFFFFFEDC, 108

    # ---- c.sb：4 个 uimm（写入 buf2 后整字读回）----
    li   a1, 0x11
    .2byte 0x8a0c               # c.sb a1,0(a2)
    li   a1, 0x22
    .2byte 0x8a4c               # c.sb a1,1(a2)
    li   a1, 0x33
    .2byte 0x8a2c               # c.sb a1,2(a2)
    li   a1, 0x44
    .2byte 0x8a6c               # c.sb a1,3(a2)
    ld   a0, 0(a2)
    CK   a0, 0x44332211, 109

    # ---- c.sh：uimm=0/2 ----
    li   a1, 0xBBAA
    .2byte 0x8e0c               # c.sh a1,0(a2)
    li   a1, 0xDDCC
    .2byte 0x8e2c               # c.sh a1,2(a2)
    ld   a0, 0(a2)
    CK   a0, 0xDDCCBBAA, 110

    # ---- C.ZEXT.B / C.SEXT.B ----
    li   a0, 0xFFFFFFFFFFFFFF12
    .2byte 0x9d61               # c.zext.b a0
    CK   a0, 0x12, 111
    li   a0, 0x80
    .2byte 0x9d65               # c.sext.b a0
    CK   a0, 0xFFFFFFFFFFFFFF80, 112

    # ---- C.ZEXT.H / C.SEXT.H ----
    li   a0, 0xFFFFFFFFFFFF8001
    .2byte 0x9d69               # c.zext.h a0
    CK   a0, 0x8001, 113
    li   a0, 0x8001
    .2byte 0x9d6d               # c.sext.h a0
    CK   a0, 0xFFFFFFFFFFFF8001, 114

    # ---- C.ZEXT.W ----
    li   a0, 0xFFFFFFFF12345678
    .2byte 0x9d71               # c.zext.w a0
    CK   a0, 0x12345678, 115

    # ---- C.NOT ----
    li   a0, 0x0F0F0F0F0F0F0F0F
    .2byte 0x9d75               # c.not a0
    CK   a0, 0xF0F0F0F0F0F0F0F0, 116

    # ---- C.MUL（rd'=rs1'=a0，rs2'=a1）----
    li   a0, 7
    li   a1, 6
    .2byte 0x9d4d               # c.mul a0,a1
    CK   a0, 42, 117

    # ---- Zcd：C.FLD / C.FSD ----
    c.fld  f10, 0(s0)
    fmv.x.d a0, f10
    CK   a0, 0xFEDCBA9876543210, 118
    li   a0, 0x0123456789ABCDEF
    fmv.d.x f10, a0
    c.fsd  f10, 0(a2)
    ld   a0, 0(a2)
    CK   a0, 0x0123456789ABCDEF, 119

    # ---- 全部通过 ----
    li   t0, 0x80001000
    li   t1, 1
    sw   t1, 0(t0)
1:  j    1b

    .section .data
    .align 3
buf:
    .dword 0xFEDCBA9876543210
    .dword 0x0123456789ABCDEF
buf2:
    .dword 0
