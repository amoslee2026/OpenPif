#=============================================================================
# m3_xt_memidx.S —— XTheadMemIdx 的 UR 族（索引 zero_extend）定向用例
#
# 覆盖（2026-11-13 第三波，ISA_IMAC 定位的缺口）：
#   7 条 load ：th.lurb / lurh / lurw / lurd / lurbu / lurhu / lurwu
#   4 条 store：th.surb / surh / surw / surd
#   每条 × imm2 ∈ {0,1,3}：addr = rs1 + (zero_extend(rs2) << imm2)
#   合计 33 个检查（signature w0 = 33 表示全部命中）。
#
# 关键判据（与 LR*/SR* 的唯一区别）：索引操作数取 **zero_extend(rs2)**。
# 用例把 rs2 高 32 位置 1（0xFFFF_FFFF_0000_0010）：若实现按完整 64 bit
# 参与地址计算，地址会飞到 0xFFFF_FFFF_xxxx，全部检查失败（负向证据内生）。
#
# 寄存器约定（**tp / sp 不得被写**：tp 是 signature 指针）：
#   a0(x10) 基址 = BASE；s1(x9) 索引；t1(x6) load 目的 / store 源；
#   t0(x5)、t2(x7) 比较用；s0(x8) 已通过检查数；s2(x18) trap 计数。
#   被测指令的 rs1 槽位在 x8..x15 内（本用例取 a0），rd/rs2 槽位自由。
#
# 内存映射：0x8000_0000 程序；0x80002000 signature（8×64 bit）；
#           0x80001000 tohost；0x8000_8000 数据区（本用例）。
#
# 门控：mxstatus.CUSTISAEE=bit22（A-31 位号推定）必须先置 1。
#
# @spec-ref: thead-extension-spec §9.1.34/§9.1.35/§9.1.41~§9.1.44
# @spec-ref: spec/ip/isa.md §2.11（XTheadMemIdx 表）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ BASE,     0x80008000
    .equ BASE2,    0x80008100      # IA/IB load 区
    .equ BASE3,    0x80008400      # IA/IB store 区
    .equ BASE4,    0x80008600      # FMemIdx 数据区

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s0, 0                   # 已通过的检查数（失败时进 FAILCODE）
    li      s2, 0                   # trap 计数
    li      t0, 0x400000            # mxstatus.CUSTISAEE=bit22
    csrs    0x7c0, t0
    li      s1, 0xffffffff00000010      # 索引（高 32 位全 1，低 32 位 = 0x10）
    li      a0, BASE

# ---- 0) 数据区预置：三条 imm2 的落点各放 8 字节图案 ----
    li      t0, 0xffffffff8000ff80
    li      t2, BASE + 0x10
    sd      t0, 0(t2)
    li      t0, 0xffffffff8000ff80
    li      t2, BASE + 0x20
    sd      t0, 0(t2)
    li      t0, 0xffffffff8000ff80
    li      t2, BASE + 0x80
    sd      t0, 0(t2)

# ---- 1) load 族：x6 = load(a0 + (zext(s1) << imm2)) ----
    .4byte  0x1095430b   # th.lurb x6, (a0), s1, 0
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x1295430b   # th.lurb x6, (a0), s1, 1
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x1695430b   # th.lurb x6, (a0), s1, 3
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x3095430b   # th.lurh x6, (a0), s1, 0
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x3295430b   # th.lurh x6, (a0), s1, 1
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x3695430b   # th.lurh x6, (a0), s1, 3
    li      t0, 0xffffffffffffff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x5095430b   # th.lurw x6, (a0), s1, 0
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x5295430b   # th.lurw x6, (a0), s1, 1
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x5695430b   # th.lurw x6, (a0), s1, 3
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x7095430b   # th.lurd x6, (a0), s1, 0
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x7295430b   # th.lurd x6, (a0), s1, 1
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x7695430b   # th.lurd x6, (a0), s1, 3
    li      t0, 0xffffffff8000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x9095430b   # th.lurbu x6, (a0), s1, 0
    li      t0, 0x0000000000000080
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x9295430b   # th.lurbu x6, (a0), s1, 1
    li      t0, 0x0000000000000080
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0x9695430b   # th.lurbu x6, (a0), s1, 3
    li      t0, 0x0000000000000080
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xb095430b   # th.lurhu x6, (a0), s1, 0
    li      t0, 0x000000000000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xb295430b   # th.lurhu x6, (a0), s1, 1
    li      t0, 0x000000000000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xb695430b   # th.lurhu x6, (a0), s1, 3
    li      t0, 0x000000000000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xd095430b   # th.lurwu x6, (a0), s1, 0
    li      t0, 0x000000008000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xd295430b   # th.lurwu x6, (a0), s1, 1
    li      t0, 0x000000008000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1
    .4byte  0xd695430b   # th.lurwu x6, (a0), s1, 3
    li      t0, 0x000000008000ff80
    bne     x6, t0, .Lfail
    addi    s0, s0, 1

# ---- 2) store 族：mem[a0 + (zext(s1) << imm2)] = x6（被存值在 rd 槽位）----
    li      x6, 0x1122334455667788
    .4byte  0x1095530b   # th.surb x6, (a0), s1, 0
    li      t2, BASE + 0x10
    lbu     t0, 0(t2)
    li      t2, 0x88
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x1295530b   # th.surb x6, (a0), s1, 1
    li      t2, BASE + 0x20
    lbu     t0, 0(t2)
    li      t2, 0x88
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x1695530b   # th.surb x6, (a0), s1, 3
    li      t2, BASE + 0x80
    lbu     t0, 0(t2)
    li      t2, 0x88
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x3095530b   # th.surh x6, (a0), s1, 0
    li      t2, BASE + 0x10
    lhu     t0, 0(t2)
    li      t2, 0x7788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x3295530b   # th.surh x6, (a0), s1, 1
    li      t2, BASE + 0x20
    lhu     t0, 0(t2)
    li      t2, 0x7788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x3695530b   # th.surh x6, (a0), s1, 3
    li      t2, BASE + 0x80
    lhu     t0, 0(t2)
    li      t2, 0x7788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x5095530b   # th.surw x6, (a0), s1, 0
    li      t2, BASE + 0x10
    lwu     t0, 0(t2)
    li      t2, 0x55667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x5295530b   # th.surw x6, (a0), s1, 1
    li      t2, BASE + 0x20
    lwu     t0, 0(t2)
    li      t2, 0x55667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x5695530b   # th.surw x6, (a0), s1, 3
    li      t2, BASE + 0x80
    lwu     t0, 0(t2)
    li      t2, 0x55667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x7095530b   # th.surd x6, (a0), s1, 0
    li      t2, BASE + 0x10
    ld      t0, 0(t2)
    li      t2, 0x1122334455667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x7295530b   # th.surd x6, (a0), s1, 1
    li      t2, BASE + 0x20
    ld      t0, 0(t2)
    li      t2, 0x1122334455667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1
    .4byte  0x7695530b   # th.surd x6, (a0), s1, 3
    li      t2, BASE + 0x80
    ld      t0, 0(t2)
    li      t2, 0x1122334455667788
    bne     t0, t2, .Lfail
    addi    s0, s0, 1

#=============================================================================
# IA/IB 形式（2026-11-13 第四波；ISA_THEAD 缺口 22 条）
#   IA：访问 mem[rs1] 后 rs1 ← rs1 + (sext(imm5) << imm2)
#   IB：先 rs1 ← rs1 + (sext(imm5) << imm2)，再访问 mem[rs1]
#   规格：thead-extension-spec §9.1.1～§9.1.22。**imm5 是 bits24:20 的 5 bit
#   有符号立即数（-16..15）**、imm2 是 bits26:25 的移位量 —— 本段取 imm5=8、
#   imm2=1 → delta = +16（对齐到 8 B）。编码由脚本按位域拼出，并与 厂商 A
#   binutils 2.35 objdump 逐条核对（见 spec/ip/isa.md §2.9）。
#=============================================================================
# ---- 预置：loads 落点 BASE2 / BASE2+0x10，stores 区 BASE3 / +0x10 清零 ----
    li      t0, 0x1122334455667788
    li      t2, BASE2
    sd      t0, 0(t2)
    li      t0, 0x8877665544332211
    sd      t0, 16(t2)
    li      t2, BASE3
    sd      zero, 0(t2)
    sd      zero, 8(t2)
    li      s3, 0                   # IA/IB 已通过检查数

# ---- load 族 14 条：IA 访问 BASE2，IB 访问 BASE2+0x10 ----
    li      a1, BASE2
    .4byte  0x0a85c30b   # th.lbib t1, (a1), 8, 1
    li      t0, 17
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x1a85c30b   # th.lbia t1, (a1), 8, 1
    li      t0, -120
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x2a85c30b   # th.lhib t1, (a1), 8, 1
    li      t0, 8721
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x3a85c30b   # th.lhia t1, (a1), 8, 1
    li      t0, 30600
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x4a85c30b   # th.lwib t1, (a1), 8, 1
    li      t0, 1144201745
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x5a85c30b   # th.lwia t1, (a1), 8, 1
    li      t0, 1432778632
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x6a85c30b   # th.ldib t1, (a1), 8, 1
    li      t0, 0x8877665544332211
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x7a85c30b   # th.ldia t1, (a1), 8, 1
    li      t0, 0x1122334455667788
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x8a85c30b   # th.lbuib t1, (a1), 8, 1
    li      t0, 0x11
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x9a85c30b   # th.lbuia t1, (a1), 8, 1
    li      t0, 0x88
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0xaa85c30b   # th.lhuib t1, (a1), 8, 1
    li      t0, 0x2211
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0xba85c30b   # th.lhuia t1, (a1), 8, 1
    li      t0, 0x7788
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0xca85c30b   # th.lwuib t1, (a1), 8, 1
    li      t0, 0x44332211
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0xda85c30b   # th.lwuia t1, (a1), 8, 1
    li      t0, 0x55667788
    bne     t1, t0, .Lfail
    li      t0, BASE2 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1

# ---- store 族 8 条：被存值在 rd（t1）；IA 回读 BASE3，IB 回读 BASE3+0x10 ----
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x0a85d30b   # th.sbib t1, (a1), 8, 1
    li      t2, BASE3 + 0x10
    lbu     t0, 0(t2)
    li      t2, 0x88
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x1a85d30b   # th.sbia t1, (a1), 8, 1
    li      t2, BASE3
    lbu     t0, 0(t2)
    li      t2, 0x88
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x2a85d30b   # th.shib t1, (a1), 8, 1
    li      t2, BASE3 + 0x10
    lhu     t0, 0(t2)
    li      t2, 0x7788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x3a85d30b   # th.shia t1, (a1), 8, 1
    li      t2, BASE3
    lhu     t0, 0(t2)
    li      t2, 0x7788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x4a85d30b   # th.swib t1, (a1), 8, 1
    li      t2, BASE3 + 0x10
    lwu     t0, 0(t2)
    li      t2, 0x55667788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x5a85d30b   # th.swia t1, (a1), 8, 1
    li      t2, BASE3
    lwu     t0, 0(t2)
    li      t2, 0x55667788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x6a85d30b   # th.sdib t1, (a1), 8, 1
    li      t2, BASE3 + 0x10
    ld      t0, 0(t2)
    li      t2, 0x1122334455667788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1
    li      a1, BASE3
    li      t1, 0x1122334455667788
    .4byte  0x7a85d30b   # th.sdia t1, (a1), 8, 1
    li      t2, BASE3
    ld      t0, 0(t2)
    li      t2, 0x1122334455667788
    bne     t0, t2, .Lfail
    li      t0, BASE3 + 0x10
    bne     a1, t0, .Lfail        # 基址回写
    addi    s3, s3, 1

# ---- imm2 / 负 imm5 覆盖（lbuib）：imm5=8 × imm2∈{1,2,3} 与 imm5=-8, imm2=2 ----
    li      t0, 0xaa
    li      t2, BASE2 + 0x10
    sd      t0, 0(t2)
    li      t0, 0xbb
    li      t2, BASE2 + 0x20
    sd      t0, 0(t2)
    li      t0, 0xcc
    li      t2, BASE2 + 0x40
    sd      t0, 0(t2)
    li      t0, 0xdd
    li      t2, BASE2 - 0x20
    sd      t0, 0(t2)
    li      a1, BASE2
    .4byte  0x8a85c30b   # th.lbuib t1, (a1), 8, 1   （delta +0x10）
    li      t0, 0xaa
    bne     t1, t0, .Lfail
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x8c85c30b   # th.lbuib t1, (a1), 8, 2   （delta +0x20）
    li      t0, 0xbb
    bne     t1, t0, .Lfail
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x8e85c30b   # th.lbuib t1, (a1), 8, 3   （delta +0x40）
    li      t0, 0xcc
    bne     t1, t0, .Lfail
    addi    s3, s3, 1
    li      a1, BASE2
    .4byte  0x8d85c30b   # th.lbuib t1, (a1), -8, 2   （imm5=-8、delta -0x20）
    li      t0, 0xdd
    bne     t1, t0, .Lfail
    addi    s3, s3, 1


#=============================================================================
# FMemIdx（浮点索引访存）8 条（2026-11-13 最后一族）
#   th.flrw/flrd/flurw/flurd（load → FPR[rd]）与 fsrw/fsrd/fsurw/fsurd（store ← FPR[rd]）。
#   地址 = rs1 + (idx << imm2)；索引在 rs2、**数据/目的在 rd 槽位**（与 fsw 不同）。
#   编码取证：厂商 A objdump（flrw=0x4001e78b 等），掩码 0xf800_707f。
#=============================================================================
    li      t0, 0x2000            # mstatus.FS = 01（Initial）→ FP 指令可执行
    csrs    0x300, t0
    li      t0, 0x1122334411223344
    li      t2, BASE4
    sd      t0, 0x20(t2)
    li      t0, 0xfeedfacecafebabe
    sd      t0, 0x40(t2)
    li      a2, 8                 # 索引（低 32 位 = 8）
    mv      s9, s3                # 冻结 IA/IB 段的检查数（s3 继续累加 FMemIdx）
    li      a1, BASE4
    .word   0x44c5e50b          # th.flrw f10, (a1), a2, 2
    fmv.x.d t0, f10
    li      t1, 0xffffffff11223344
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a1, BASE4
    .word   0x66c5e50b          # th.flrd f10, (a1), a2, 3
    fmv.x.d t0, f10
    li      t1, 0xfeedfacecafebabe
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a2, 0xffffffff00000008
    li      a1, BASE4
    .word   0x54c5e50b          # th.flurw f10, (a1), a2, 2（zext 索引）
    fmv.x.d t0, f10
    li      t1, 0xffffffff11223344
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a1, BASE4
    .word   0x76c5e50b          # th.flurd f10, (a1), a2, 3（zext 索引）
    fmv.x.d t0, f10
    li      t1, 0xfeedfacecafebabe
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      t2, BASE4
    sd      zero, 0x20(t2)
    sd      zero, 0x40(t2)
    li      a2, 8
    li      t0, 0xdeadbeeff00dface
    fmv.d.x f10, t0
    li      a1, BASE4
    .word   0x44c5f50b          # th.fsrw f10, (a1), a2, 2（写低 32 位）
    li      t2, BASE4 + 0x20
    lwu     t0, 0(t2)
    li      t1, 0xf00dface
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a1, BASE4
    .word   0x66c5f50b          # th.fsrd f10, (a1), a2, 3（写 64 位）
    li      t2, BASE4 + 0x40
    ld      t0, 0(t2)
    li      t1, 0xdeadbeeff00dface
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a2, 0xffffffff00000008
    li      t2, BASE4
    sd      zero, 0x20(t2)
    sd      zero, 0x40(t2)
    li      a1, BASE4
    .word   0x54c5f50b          # th.fsurw f10, (a1), a2, 2
    li      t2, BASE4 + 0x20
    lwu     t0, 0(t2)
    li      t1, 0xf00dface
    bne     t0, t1, .Lfail
    addi    s3, s3, 1
    li      a1, BASE4
    .word   0x76c5f50b          # th.fsurd f10, (a1), a2, 3
    li      t2, BASE4 + 0x40
    ld      t0, 0(t2)
    li      t1, 0xdeadbeeff00dface
    bne     t0, t1, .Lfail
    addi    s3, s3, 1

# ---- 结果 → signature ----
    sd      s0, 0(tp)               # w0 = 33
    sd      s1, 8(tp)               # w1 = 索引值
    li      t2, BASE + 0x80
    ld      t2, 0(t2)
    sd      t2, 16(tp)              # w2 = imm2=3 落点（8 字节 store）
    sd      s2, 24(tp)              # w3 = trap 数（应为 0）
    sd      s9, 32(tp)              # w4 = IA/IB 检查数（26）
    sd      s3, 40(tp)              # w5 = IA/IB + FMemIdx 合计检查数（26 + 8 = 34）

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b

.Lfail:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s0              # FAILCODE = 已通过的检查数
    sd      t1, 0(t0)
8:  j       8b

m_trap:
    addi    s2, s2, 1
    csrr    t0, mepc
    addi    t0, t0, 4
    csrw    mepc, t0
    mret

