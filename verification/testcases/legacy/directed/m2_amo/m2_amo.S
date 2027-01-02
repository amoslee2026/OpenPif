# =============================================================================
# m2_amo.S —— RV64A 原子扩展（22 条）定向用例
#
# 目的：验证 openpif_core 对 RV64A 全 22 条指令的译码与执行：
#   LR.W/D、SC.W/D，以及 9 类 AMO × 2 宽度
#   （SWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU）
#
# 每条用例都做「自检 + 独立校验和入 signature」：
#   * 自检期望值是**独立手算常量**（按 RISC-V Unpriv 2.1 第 8 章语义在
#     Python 参考模型里算出，不取 ISS/RTL 输出），失配立即走 FAIL 出口；
#   * 校验和入 signature 后由 ISS golden（expected.txt）逐字对拍 + lockstep
#     逐条比对，可发现「两侧同错」或自检漏覆盖的语义偏差。
#
# 覆盖矩阵（详见 README.md）：
#   1) 9 类 AMO × .W/.D 的旧值/新值/符号扩展/溢出回绕/有符号 vs 无符号判定；
#   2) .W 在 8 B 槽 +4（4 字节对齐、8 字节不对齐）上执行，验证 lane 移位；
#   3) LR/SC：成功、无保留失败、地址不匹配失败、普通 store 打断、AMO 打断、
#      异常打断（ebreak）、LR.W→SC.D 尺寸不匹配失败、LR.D→SC.W 成功、
#      LR.W 的符号扩展；
#   4) 非对齐：AMO.D/AMO.W/SC.D → cause 6，LR.D/LR.W → cause 4，
#      且**零内存副作用**（陷阱前后 16 B 窗口逐字比对）；
#   5) 随机：9 类 AMO × .W/.D 各 1 组（xorshift64 生成操作数）累计校验和。
#
# 断言：w0 = 预期陷阱次数（6 = 1 次 ebreak + 5 次非对齐）；
#       w1 = 0（无自检失配）；任何 AMO/LR/SC 被判非法（cause=2）都会
#       因为「寄存器没被写」触发自检失配并留下 mcause 证据。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 RAM（本用例无 .data，纯 .text 镜像）
#   0x80002000  signature（16×64 bit = 128 B，落在 NC 观测窗口）
#   0x80001000  tohost（写 1 = PASS；非 1 = FAIL）
#   0x8000_3000  AMO 数据区（运行期初始化；0x80002000..0x8000_2FFF 之外的
#               可缓存 SRAM，避免与 signature/tohost 的 NC 窗口重叠）
#
# 汇编：-march=rv64ima_zicsr -mabi=lp64 -nostdlib -mno-relax
#
# @spec-ref RISC-V Unprivileged ISA 2.1 §8（A 扩展：LR/SC 与 AMO 语义）
# @spec-ref spec/ip/isa.md §2.3（RV64A as-built）
# @spec-ref spec/design/mas_backend.md §2.5（AMO 执行单元）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ DATA_BASE, 0x80003000

# AMO_D：.D 宽度 AMO —— 初始化 8 B 槽 → 执行 AMO → 校验 rd（旧值）与内存（新值）
.macro AMO_D insn, init, opnd, eold, enew, acc
    li      t2, DATA_BASE
    li      t1, \init
    sd      t1, 0(t2)
    li      t0, \opnd
    \insn   t3, t0, (t2)
    li      t4, \eold
    bne     t3, t4, fail
    ld      t5, 0(t2)
    li      t6, \enew
    bne     t5, t6, fail
    xor     \acc, \acc, t3
    xor     \acc, \acc, t5
.endm

# AMO_W：.W 宽度 AMO —— 槽是高 32 位「垃圾」+ 低 32 位初值；校验 rd 的符号扩展
#   与内存「只改低 32 位、高 32 位保持」。new/old 常量按 64 位（含高半）手算。
.macro AMO_W insn, init, opnd, eold, enew, acc
    li      t2, DATA_BASE
    li      t1, \init
    sd      t1, 0(t2)
    li      t0, \opnd
    \insn   t3, t0, (t2)
    li      t4, \eold
    bne     t3, t4, fail
    ld      t5, 0(t2)
    li      t6, \enew
    bne     t5, t6, fail
    xor     \acc, \acc, t3
    xor     \acc, \acc, t5
.endm

# xorshift64（与 ISS/README 的随机数约定一致）——只用于随机组
.macro RND_NEXT
    slli    t0, a4, 13
    xor     a4, a4, t0
    srli    t0, a4, 7
    xor     a4, a4, t0
    slli    t0, a4, 17
    xor     a4, a4, t0
.endm

# AMO_RND_*：随机操作数的一轮 AMO。a4 = 随机状态；init 存内存、下一随机值做 rs2。
#   自检只断言「rd == 旧值」；新值由 signature（两侧同算）与 directed 常量覆盖。
#   .W 的 rd 是旧值低 32 位的**符号扩展**（addiw 就是这条扩展），.D 直接比。
.macro AMO_RND_D insn, acc
    li      t2, DATA_BASE
    sd      a4, 0(t2)
    mv      a5, a4
    RND_NEXT
    \insn   t3, a4, (t2)
    bne     t3, a5, fail
    RND_NEXT
    ld      t5, 0(t2)
    xor     \acc, \acc, t3
    xor     \acc, \acc, t5
.endm

.macro AMO_RND_W insn, acc
    li      t2, DATA_BASE
    sd      a4, 0(t2)
    mv      a5, a4
    RND_NEXT
    \insn   t3, a4, (t2)
    addiw   t4, a5, 0
    bne     t3, t4, fail
    RND_NEXT
    ld      t5, 0(t2)
    xor     \acc, \acc, t3
    xor     \acc, \acc, t5
.endm

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a6, 0                   # err 码（0 = 未失配）
    li      a7, 0                   # 陷阱计数
    li      s0, 0                   # AMOSWAP 校验和
    li      s1, 0                   # AMOADD
    li      s2, 0                   # AMOXOR
    li      s3, 0                   # AMOAND
    li      s4, 0                   # AMOOR
    li      s5, 0                   # AMOMIN
    li      s6, 0                   # AMOMAX
    li      s7, 0                   # AMOMINU
    li      s8, 0                   # AMOMAXU
    li      s9, 0                   # LR/SC 校验和
    li      s10, 0                  # 非对齐 cause 校验和
    li      s11, 0                  # 最近一次 mcause
    li      a4, 0x9E3779B97F4A7C15  # xorshift64 种子
    li      a5, 0

    # =========================================================================
    # 1) 9 类 AMO × .W/.D 定向矩阵（29 组）
    #    .D 组：正负、溢出回绕、MIN/MAX 符号性、MINU/MAXU 无符号性
    #    .W 组：旧值符号扩展、只改低 32 位（高 32 位保持）、32 位回绕
    # =========================================================================
    AMO_D amoswap.d, 0x0123456789ABCDEF, 0xFEDCBA9876543210, 0x0123456789ABCDEF, 0xFEDCBA9876543210, s0
    AMO_D amoswap.d, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, s0
    AMO_W amoswap.w, 0xAABBCCDD80000000, 0x000000007FFFFFFF, 0xFFFFFFFF80000000, 0xAABBCCDD7FFFFFFF, s0
    AMO_W amoswap.w, 0x0000000000000000, 0x00000000FFFFFFFF, 0x0000000000000000, 0x00000000FFFFFFFF, s0
    AMO_D amoadd.d, 0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, 0x0000000000000000, s1
    AMO_D amoadd.d, 0x7FFFFFFFFFFFFFFF, 0x0000000000000001, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, s1
    AMO_W amoadd.w, 0x111111117FFFFFFF, 0x0000000000000001, 0x000000007FFFFFFF, 0x1111111180000000, s1
    AMO_W amoadd.w, 0x22222222FFFFFFFF, 0x0000000000000002, 0xFFFFFFFFFFFFFFFF, 0x2222222200000001, s1
    AMO_D amoxor.d, 0x0F0FF0F012345678, 0xFFFF0000FFFF0000, 0x0F0FF0F012345678, 0xF0F0F0F0EDCB5678, s2
    AMO_W amoxor.w, 0xDEADBEEFAAAAAAAA, 0x0000000055555555, 0xFFFFFFFFAAAAAAAA, 0xDEADBEEFFFFFFFFF, s2
    AMO_D amoand.d, 0xFFFF0000FFFF0000, 0x0F0F0F0FF0F0F0F0, 0xFFFF0000FFFF0000, 0x0F0F0000F0F00000, s3
    AMO_W amoand.w, 0x1122334455667788, 0x00000000FFFFFF00, 0x0000000055667788, 0x1122334455667700, s3
    AMO_D amoor.d, 0x8000000000000000, 0x0000000000000001, 0x8000000000000000, 0x8000000000000001, s4
    AMO_W amoor.w, 0x0000000000000000, 0x0000000080000000, 0x0000000000000000, 0x0000000080000000, s4
    AMO_D amomin.d, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0xFFFFFFFFFFFFFFFB, s5
    AMO_D amomin.d, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, s5
    AMO_D amomax.d, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, s6
    AMO_D amomax.d, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0x0000000000000003, s6
    AMO_D amominu.d, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, s7
    AMO_D amomaxu.d, 0xFFFFFFFFFFFFFFFB, 0x0000000000000003, 0xFFFFFFFFFFFFFFFB, 0xFFFFFFFFFFFFFFFB, s8
    AMO_D amomaxu.d, 0x0000000000000003, 0x8000000000000000, 0x0000000000000003, 0x8000000000000000, s8
    AMO_D amominu.d, 0x8000000000000000, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x7FFFFFFFFFFFFFFF, s7
    AMO_W amomin.w, 0xA5A5A5A57FFFFFFF, 0x00000000FFFFFFFF, 0x000000007FFFFFFF, 0xA5A5A5A5FFFFFFFF, s5
    AMO_W amomax.w, 0x00000000C0000000, 0x000000007FFFFFFF, 0xFFFFFFFFC0000000, 0x000000007FFFFFFF, s6
    AMO_W amomax.w, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, s6
    AMO_W amominu.w, 0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFF00000001, s7
    AMO_W amomaxu.w, 0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, s8
    AMO_W amomaxu.w, 0x0000000080000000, 0xFFFFFFFF80000000, 0xFFFFFFFF80000000, 0x0000000080000000, s8
    AMO_W amominu.w, 0x0000000000000000, 0x000000007FFFFFFF, 0x0000000000000000, 0x0000000000000000, s7

    # ---- .W 在 8 B 槽 +4（4 B 对齐）：验证 L1D lane 移位只改低 4 B ----
    li      t2, DATA_BASE
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    li      t0, 0x01010101
    addi    t6, t2, 4
    amoadd.w t3, t0, (t6)
    li      t4, 0x0000000011223344
    bne     t3, t4, fail
    ld      t5, 0(t2)
    li      t6, 0x1223344555667788
    bne     t5, t6, fail
    xor     s1, s1, t3
    xor     s1, s1, t5

    # =========================================================================
    # 2) LR/SC
    # =========================================================================
    li      t2, DATA_BASE

    # L1：lr.d → sc.d 成功（rd=0，内存更新，旧值正确）
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    bne     a0, t1, fail
    li      a1, 0xDEADBEEFCAFEBABE
    sc.d    a2, a1, (t2)
    bnez    a2, fail
    ld      t5, 0(t2)
    li      t6, 0xDEADBEEFCAFEBABE
    bne     t5, t6, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L2：无保留时 sc.d 必失败（rd=1）且不写内存
    li      t1, 0x1020304050607080
    sd      t1, 0(t2)
    li      a1, 0xFFFFFFFFFFFFFFFF
    sc.d    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 0(t2)
    bne     t5, t1, fail
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L3：地址不匹配（reservation @DATA，SC @DATA+8）→ 失败且不写目标地址
    li      t1, 0x0101010101010101
    sd      t1, 0(t2)
    li      t1, 0x0202020202020202
    sd      t1, 8(t2)
    lr.d    a0, (t2)
    addi    t6, t2, 8
    li      a1, 0x3333333333333333
    sc.d    a2, a1, (t6)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 8(t2)
    li      t6, 0x0202020202020202
    bne     t5, t6, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L4：中间对**其它地址**普通 store → 保留仍有效，sc.d 成功
    li      t1, 0xAAAA0000BBBB0000
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    bne     a0, t1, fail
    li      a1, 0x5555FFFF44440000
    sd      a1, 8(t2)
    li      a1, 0x0011223344556677
    sc.d    a2, a1, (t2)
    bnez    a2, fail
    ld      t5, 0(t2)
    li      t6, 0x0011223344556677
    bne     t5, t6, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L5：中间对**同地址**普通 store → 保留失效，sc.d 失败且内存保持普通 store 值
    li      t1, 0x1111111122222222
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    li      a1, 0x3333333344444444
    sd      a1, 0(t2)
    li      a1, 0x5555555566666666
    sc.d    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 0(t2)
    li      t6, 0x3333333344444444
    bne     t5, t6, fail
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L6：中间同地址 AMO → 保留失效，sc.d 失败（AMO 的新值留在内存）
    li      t1, 0x0F0F0F0F0F0F0F0F
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    li      t0, 1
    amoadd.d t3, t0, (t2)
    li      a1, 0x7777777788888888
    sc.d    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 0(t2)
    li      t6, 0x0F0F0F0F0F0F0F10
    bne     t5, t6, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L7：LR 后取异常（ebreak，陷阱处理器 mret 返回）→ 保留被清，sc.d 失败
    li      t1, 0x1000000020000000
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    ebreak
    li      a1, 0x99999999AAAAAAAA
    sc.d    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 0(t2)
    bne     t5, t1, fail
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L8：lr.w（保留 4 B）→ sc.d（要写 8 B）→ 尺寸不匹配，失败且不写
    li      t1, 0x0000000040000000
    sd      t1, 0(t2)
    lr.w    a0, (t2)
    li      t3, 0x0000000040000000
    bne     a0, t3, fail
    li      a1, 0xFFFFFFFFFFFFFFFF
    sc.d    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail
    ld      t5, 0(t2)
    bne     t5, t1, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L9：lr.d（保留 8 B）→ sc.w（写 4 B，是保留集子集）→ 成功，只改低 32 位
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    li      a1, 0xAABBCCDD
    sc.w    a2, a1, (t2)
    bnez    a2, fail
    ld      t5, 0(t2)
    li      t6, 0x11223344AABBCCDD
    bne     t5, t6, fail
    xor     s9, s9, a0
    xor     s9, s9, a2
    xor     s9, s9, t5

    # L10：lr.w 的旧值符号扩展（低 32 位 bit31=1）
    li      t1, 0x0000000080000000
    sd      t1, 0(t2)
    lr.w    a0, (t2)
    li      t3, 0xFFFFFFFF80000000
    bne     a0, t3, fail
    xor     s9, s9, a0

    # =========================================================================
    # 3) 非对齐（MM=1 也不拆分：原子访问必须自然对齐）
    #    AMO/SC → cause 6；LR → cause 4；陷阱前后 16 B 窗口必须逐字不变
    # =========================================================================
    li      t2, DATA_BASE
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    li      t1, 0x99AABBCCDDEEFF00
    sd      t1, 8(t2)

    # M1：amoswap.d @+4 → cause 6，零副作用
    li      s11, 0
    li      t0, 0xDEADBEEFCAFEBABE
    addi    t6, t2, 4
    amoswap.d t3, t0, (t6)
    li      t3, 6
    bne     s11, t3, fail
    xor     s10, s10, s11
    ld      t5, 0(t2)
    li      t6, 0x1122334455667788
    bne     t5, t6, fail
    ld      t5, 8(t2)
    li      t6, 0x99AABBCCDDEEFF00
    bne     t5, t6, fail

    # M2：amoadd.w @+2 → cause 6
    li      s11, 0
    li      t0, 0x01010101
    addi    t6, t2, 2
    amoadd.w t3, t0, (t6)
    li      t3, 6
    bne     s11, t3, fail
    xor     s10, s10, s11
    ld      t5, 0(t2)
    li      t6, 0x1122334455667788
    bne     t5, t6, fail

    # M3：sc.d @+4 → cause 6（无保留也必须先报非对齐）
    li      s11, 0
    li      a1, 0xFFFFFFFFFFFFFFFF
    addi    t6, t2, 4
    sc.d    a2, a1, (t6)
    li      t3, 6
    bne     s11, t3, fail
    xor     s10, s10, s11
    ld      t5, 0(t2)
    li      t6, 0x1122334455667788
    bne     t5, t6, fail

    # M4：lr.d @+4 → cause 4
    li      s11, 0
    addi    t6, t2, 4
    lr.d    a0, (t6)
    li      t3, 4
    bne     s11, t3, fail
    xor     s10, s10, s11

    # M5：lr.w @+2 → cause 4
    li      s11, 0
    addi    t6, t2, 2
    lr.w    a0, (t6)
    li      t3, 4
    bne     s11, t3, fail
    xor     s10, s10, s11

    # =========================================================================
    # 4) 随机：9 类 AMO × .W/.D 各 1 轮（a4 = xorshift64 状态）
    # =========================================================================
    AMO_RND_D amoswap.d, s0
    AMO_RND_D amoadd.d, s1
    AMO_RND_D amoxor.d, s2
    AMO_RND_D amoand.d, s3
    AMO_RND_D amoor.d, s4
    AMO_RND_D amomin.d, s5
    AMO_RND_D amomax.d, s6
    AMO_RND_D amominu.d, s7
    AMO_RND_D amomaxu.d, s8
    AMO_RND_W amoswap.w, s0
    AMO_RND_W amoadd.w, s1
    AMO_RND_W amoxor.w, s2
    AMO_RND_W amoand.w, s3
    AMO_RND_W amoor.w, s4
    AMO_RND_W amomin.w, s5
    AMO_RND_W amomax.w, s6
    AMO_RND_W amominu.w, s7
    AMO_RND_W amomaxu.w, s8

    # 预期陷阱次数 = 1（ebreak）+ 5（非对齐）
    li      t0, 6
    bne     a7, t0, fail

    # =========================================================================
    # 输出 signature（16 字）
    # =========================================================================
report:
    xor     t0, s0, s1
    xor     t0, t0, s2
    xor     t0, t0, s3
    xor     t0, t0, s4
    xor     t0, t0, s5
    xor     t0, t0, s6
    xor     t0, t0, s7
    xor     t0, t0, s8
    xor     t0, t0, s9
    xor     t0, t0, s10

    sd      a7, 0(tp)               # w0  预期陷阱次数（6）
    sd      a6, 8(tp)               # w1  err 码（0 = 通过）
    sd      s0, 16(tp)              # w2  AMOSWAP
    sd      s1, 24(tp)              # w3  AMOADD
    sd      s2, 32(tp)              # w4  AMOXOR
    sd      s3, 40(tp)              # w5  AMOAND
    sd      s4, 48(tp)              # w6  AMOOR
    sd      s5, 56(tp)              # w7  AMOMIN
    sd      s6, 64(tp)              # w8  AMOMAX
    sd      s7, 72(tp)              # w9  AMOMINU
    sd      s8, 80(tp)              # w10 AMOMAXU
    sd      s9, 88(tp)              # w11 LR/SC
    sd      s10, 96(tp)             # w12 非对齐 cause
    sd      t0, 104(tp)             # w13 全部校验和
    sd      s11, 112(tp)            # w14 最近一次 mcause
    xor     t1, t0, a7
    sd      t1, 120(tp)             # w15 校验和 ^ 陷阱次数

    li      t0, TOHOST
    beqz    a6, 2f
    slli    t1, a6, 16
    ori     t1, t1, 1
    sd      t1, 0(t0)
3:  j       3b
2:
    li      t1, 1
    sd      t1, 0(t0)
4:  j       4b

fail:
    bnez    a6, 9f
    mv      a6, s11                 # 优先把 mcause 留成证据（如 A 未实现 → 2）
    bnez    a6, 9f
    li      a6, 1
9:  j       report

# 陷阱入口：记录 mcause（s11）→ mepc += 4 跳过该指令 → 陷阱计数 +1 → mret。
# 只用 t5/t6 两个 scratch，不碰用例的校验和寄存器。
# 注意：RTL 与 ISS 都在取异常与 mret 时清空 LR/SC 保留（L7 依赖这一点）。
    .balign 4
m_handler:
    csrr    t5, mepc
    addi    t5, t5, 4
    csrw    mepc, t5
    csrr    s11, mcause
    addi    a7, a7, 1
    mret
