# m3_cmo_addr.S — CMO 按行/单点维护的「地址是否真的送达」定向用例（G1）
#
# 背景：decode 把 th.*cache.* 的 `r.rs1` 清 0（老实现是空操作）。按行 CMO 改为
#   真实执行后，ex_sys 的 `src_i` 取自 PRF 的 rs1 读口 ⇒ 地址恒为 0，所有
#   带 rs1 的维护都作用在 PA 0。本用例用**架构可见的数据结果**判别地址是否
#   送达，不依赖内部探针：
#     T1 th.dcache.cpa rs1   ：dirty 行先 clean 到 L2 → dcache.iall 丢掉 L1D
#                              → ld 必须读回 store 的值（clean 落在目标行）。
#     T2 th.dcache.ipa rs1   ：dirty 行 invalidate（不写回）→ ld 必须读回存储器
#                              的旧值 0（脏数据被丢弃）。若地址错，ld 命中 L1D
#                              的脏行 → 读回 store 值 → FAIL。
#     T3 th.dcache.cval1 rs1 ：仅 L1 的 clean（无 L2 相位）+ iall → 读回新值。
#     T4 th.dcache.cva rs1   ：VA 类 clean（VA==PA 口径）+ iall → 读回新值。
#     T5 th.icache.ipa rs1   ：自修改代码，只对桩所在 I 行做 PA 单行失效 →
#                              第二次执行必须取到新指令。地址错则命中旧 I 行。
#     T6 th.icache.iall      ：对照组（无 rs1 的整表失效）——同一自修改流程。
#     T7 th.dcache.csw rs1   ：set/way 选对行（clean → iall → 读回新值）。
#     T8 th.dcache.isw rs1   ：set/way invalidate 丢弃脏行（读回旧值 0）。
#     T9 th.dcache.cisw rs1  ：set/way clean+invalidate（先写回后失效）。
#     T10 th.dcache.call     ：整表 clean 保行（写回可见：call→iall 后读回新值）。
#     T11 th.dcache.ciall    ：clean→invalidate 两段顺序（失效后重取到写回值）。
#   set/way 三条的行在哪个 way 由回填策略决定，软件对同一 set 的 way0/way1 各发一次；
#   未占用的 way 是 INVALID（无动作），被占用的 way 生效。
#
# 判据：全过 → tohost = 1；任一失败 → tohost = 0xDEAD（harness 判 FAIL）。
# 依赖：M 态 + mxstatus.XUANTIEISAEE=1（与 m3_cmo 同口径）。
# @spec-ref spec/ip/isa.md §2.10（按行 dcache/icache CMO 的地址语义）

    .option norvc

    .equ TOHOST, 0x80001000

    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CALL,  0x001   # 整表 clean（行保留）
    .equ C_DCACHE_IALL,  0x002
    .equ C_ICACHE_IALL,  0x010
    .equ C_DCACHE_CVAL1, 0x024   # 仅 L1：clean（保留行）
    .equ C_DCACHE_CVA,   0x025   # L1 clean + L2 clean
    .equ C_DCACHE_CPA,   0x029   # 按 PA clean（含 L2）
    .equ C_DCACHE_IPA,   0x02a   # 按 PA invalidate（不写回，含 L2）
    .equ C_DCACHE_CSW,   0x021   # set/way clean（行保留）
    .equ C_DCACHE_ISW,   0x022   # set/way invalidate（不写回）
    .equ C_DCACHE_CISW,  0x023   # set/way clean+invalidate
    .equ C_DCACHE_CIALL, 0x003   # 整表 clean + invalidate
    .equ C_ICACHE_IPA,   0x038   # 按 PA 单行 I 失效

#=============================================================================
    .section .text
    .globl _start
_start:
    # 玄铁门控：mxstatus.XUANTIEISAEE (bit22) = 1，COPINSTEE (bit24) = 0
    li      x14, 0x400000
    csrs    mxstatus, x14

    # ---- T1: cpa 的地址必须送达（clean → iall → 读回新值）---------------
    la      x5, area1
    ld      x7, 0(x5)              # 先回填，保证 store 命中并置 dirty
    li      x13, 0x1122334455667788
    sd      x13, 0(x5)
    TH_CMO_RS1 C_DCACHE_CPA, 5
    TH_CMO  C_DCACHE_IALL
    # 顺序钉：本核的 serializing 只保证**退休**顺序，不阻止更年轻的 load 提前
    # 发射（已单独立项）。用 CSR 读结果做地址依赖，迫使下面的 ld 只能在 CMO
    # 退休之后执行 —— 这样测的是 CMO 的架构效果，而不是乱序窗口。
    csrr    x6, mscratch            # mscratch 复位为 0
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x13, fail1

    # ---- T2: ipa 的地址必须送达（脏行丢弃 → 读回存储器旧值 0）-----------
    la      x5, area2
    ld      x7, 0(x5)              # 先回填，保证 store 命中并置 dirty
    li      x13, 0x2233445566778899
    sd      x13, 0(x5)
    TH_CMO_RS1 C_DCACHE_IPA, 5
    # 顺序钉：本核的 serializing 只保证**退休**顺序，不阻止更年轻的 load 提前
    # 发射（已单独立项）。用 CSR 读结果做地址依赖，迫使下面的 ld 只能在 CMO
    # 退休之后执行 —— 这样测的是 CMO 的架构效果，而不是乱序窗口。
    csrr    x6, mscratch            # mscratch 复位为 0
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x0, fail2

    # ---- T3: cval1（仅 L1）地址 ----------------------------------------
    la      x5, area3
    ld      x7, 0(x5)              # 先回填，保证 store 命中并置 dirty
    li      x13, 0x33445566778899aa
    sd      x13, 0(x5)
    TH_CMO_RS1 C_DCACHE_CVAL1, 5
    TH_CMO  C_DCACHE_IALL
    # 顺序钉：本核的 serializing 只保证**退休**顺序，不阻止更年轻的 load 提前
    # 发射（已单独立项）。用 CSR 读结果做地址依赖，迫使下面的 ld 只能在 CMO
    # 退休之后执行 —— 这样测的是 CMO 的架构效果，而不是乱序窗口。
    csrr    x6, mscratch            # mscratch 复位为 0
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x13, fail3

    # ---- T4: cva（VA==PA 口径）地址 ------------------------------------
    la      x5, area4
    ld      x7, 0(x5)              # 先回填，保证 store 命中并置 dirty
    li      x13, 0x445566778899aabb
    sd      x13, 0(x5)
    TH_CMO_RS1 C_DCACHE_CVA, 5
    TH_CMO  C_DCACHE_IALL
    # 顺序钉：本核的 serializing 只保证**退休**顺序，不阻止更年轻的 load 提前
    # 发射（已单独立项）。用 CSR 读结果做地址依赖，迫使下面的 ld 只能在 CMO
    # 退休之后执行 —— 这样测的是 CMO 的架构效果，而不是乱序窗口。
    csrr    x6, mscratch            # mscratch 复位为 0
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x13, fail4

    # ---- T5: icache.ipa 按 PA 单行失效（自修改代码）---------------------
    la      x31, code_buf
    jalr    ra, 0(x31)              # 第一次执行：x5 = 0x111
    li      x15, 0x111
    bne     x5, x15, fail5
    li      x14, 0x44400293         # addi x5, x0, 0x444
    sw      x14, 0(x31)
    TH_CMO_RS1 C_ICACHE_IPA, 31     # 只失效该桩所在 I 行
    jalr    ra, 0(x31)              # 第二次：必须取到新指令
    li      x15, 0x444
    bne     x5, x15, fail6

    # ---- T6: icache.iall 对照组（整表失效，无 rs1）-----------------------
    la      x31, code_buf2
    jalr    ra, 0(x31)              # 第一次：x5 = 0x222
    li      x15, 0x222
    bne     x5, x15, fail7
    li      x14, 0x55500293         # addi x5, x0, 0x555
    sw      x14, 0(x31)
    TH_CMO  C_ICACHE_IALL
    jalr    ra, 0(x31)
    li      x15, 0x555
    bne     x5, x15, fail8

    # ---- T7: csw 的 set/way 必须选对行（clean → iall → 读回新值）--------
    la      x5, area5
    ld      x7, 0(x5)
    li      x13, 0x5566778899aabbcc
    sd      x13, 0(x5)
    srli    x6, x5, 6
    andi    x6, x6, 0xff
    slli    x6, x6, 6               # rs1 = set<<6（way=0）
    TH_CMO_RS1 C_DCACHE_CSW, 6
    li      x14, 0x80000000         # way=1
    or      x6, x6, x14
    TH_CMO_RS1 C_DCACHE_CSW, 6
    TH_CMO  C_DCACHE_IALL
    csrr    x6, mscratch
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x13, fail9

    # ---- T8: isw 的 set/way（脏行丢弃 → 读回 memory 旧值 0）-------------
    la      x5, area6
    ld      x7, 0(x5)
    li      x13, 0x66778899aabbccdd
    sd      x13, 0(x5)
    srli    x6, x5, 6
    andi    x6, x6, 0xff
    slli    x6, x6, 6
    TH_CMO_RS1 C_DCACHE_ISW, 6
    li      x14, 0x80000000
    or      x6, x6, x14
    TH_CMO_RS1 C_DCACHE_ISW, 6
    csrr    x6, mscratch
    add     x5, x5, x6
    ld      x7, 0(x5)
    bne     x7, x0, fail10

    # ---- T9: cisw 的 set/way（先写回后失效）-----------------------------
    la      x5, area7
    ld      x7, 0(x5)
    li      x13, 0x778899aabbccddee
    sd      x13, 0(x5)
    srli    x6, x5, 6
    andi    x6, x6, 0xff
    slli    x6, x6, 6
    TH_CMO_RS1 C_DCACHE_CISW, 6
    li      x14, 0x80000000
    or      x6, x6, x14
    TH_CMO_RS1 C_DCACHE_CISW, 6
    csrr    x6, mscratch
    add     x5, x5, x6
    ld      x7, 0(x5)               # cisw 已失效 ⇒ 必 miss，从 L2 取写回值
    bne     x7, x13, fail11

    # ---- T10: dcache.call（整表 clean，行保留；写回可见）-----------------
    la      x5, area8
    ld      x7, 0(x5)
    li      x13, 0x8899aabbccddeeff
    sd      x13, 0(x5)
    TH_CMO  C_DCACHE_CALL
    csrr    x6, mscratch
    add     x5, x5, x6
    ld      x7, 0(x5)               # call 保留行 ⇒ 仍命中且值不变
    bne     x7, x13, fail12
    TH_CMO  C_DCACHE_IALL           # 判别 clean 是否真的写回：
    csrr    x6, mscratch            #   call 若只置「不脏」而不写回，iall 丢行后读回旧值
    add     x5, x5, x6
    ld      x7, 0(x5)               # 干净行被 iall 丢掉 ⇒ 从 L2 取写回值
    bne     x7, x13, fail12

    # ---- T11: dcache.ciall（clean → invalidate，两段顺序）---------------
    la      x5, area9
    ld      x7, 0(x5)
    li      x13, 0x99aabbccddeeff00
    sd      x13, 0(x5)
    TH_CMO  C_DCACHE_CIALL
    csrr    x6, mscratch
    add     x5, x5, x6
    ld      x7, 0(x5)               # 已整体失效 ⇒ 必 miss，从 L2 取写回值
    bne     x7, x13, fail13

    # ---- 全过 -----------------------------------------------------------
    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# 失败出口：tohost = 0xDEAD0N（N = 失败步骤号）后自旋（绝不依赖超时判定）
fail1:
    li      x14, TOHOST
    li      x15, 0xDEAD01
    sd      x15, 0(x14)
    j       fail_spin
fail2:
    li      x14, TOHOST
    li      x15, 0xDEAD02
    sd      x15, 0(x14)
    j       fail_spin
fail3:
    li      x14, TOHOST
    li      x15, 0xDEAD03
    sd      x15, 0(x14)
    j       fail_spin
fail4:
    li      x14, TOHOST
    li      x15, 0xDEAD04
    sd      x15, 0(x14)
    j       fail_spin
fail5:
    li      x14, TOHOST
    li      x15, 0xDEAD05
    sd      x15, 0(x14)
    j       fail_spin
fail6:
    li      x14, TOHOST
    li      x15, 0xDEAD06
    sd      x15, 0(x14)
    j       fail_spin
fail7:
    li      x14, TOHOST
    li      x15, 0xDEAD07
    sd      x15, 0(x14)
    j       fail_spin
fail8:
    li      x14, TOHOST
    li      x15, 0xDEAD08
    sd      x15, 0(x14)
    j       fail_spin
fail9:
    li      x14, TOHOST
    li      x15, 0xDEAD09
    sd      x15, 0(x14)
    j       fail_spin
fail10:
    li      x14, TOHOST
    li      x15, 0xDEAD10
    sd      x15, 0(x14)
    j       fail_spin
fail11:
    li      x14, TOHOST
    li      x15, 0xDEAD11
    sd      x15, 0(x14)
    j       fail_spin
fail12:
    li      x14, TOHOST
    li      x15, 0xDEAD12
    sd      x15, 0(x14)
    j       fail_spin
fail13:
    li      x14, TOHOST
    li      x15, 0xDEAD13
    sd      x15, 0(x14)
    j       fail_spin
fail_spin:
    j       fail_spin

#=============================================================================
# 数据区：4 条独立的 64 B 目标行（初值 0 = 存储器旧值），2 个代码桩
#=============================================================================
    .section .data
    .balign 64
area1:
    .space 64, 0
    .balign 64
area2:
    .space 64, 0
    .balign 64
area3:
    .space 64, 0
    .balign 64
area4:
    .space 64, 0

    .balign 64
area8:
    .space 64, 0
    .balign 64
area9:
    .space 64, 0
    .balign 64
area5:
    .space 64, 0
    .balign 64
area6:
    .space 64, 0
    .balign 64
area7:
    .space 64, 0

    # 自修改代码桩：第 1 条被 sw 改写，第 2 条 jalr 返回
    .balign 64
code_buf:
    .word 0x11100293                # addi x5, x0, 0x111
    .word 0x00008067                # jalr x0, 0(ra)
    .balign 64
code_buf2:
    .word 0x22200293                # addi x5, x0, 0x222
    .word 0x00008067
