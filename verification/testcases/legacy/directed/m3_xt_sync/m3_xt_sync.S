#=============================================================================
# m3_xt_sync.S —— OPENPIF XTheadSync 四条屏障定向用例
#                （th.sync / th.sync.s / th.sync.i / th.sync.is）
#
# 目的（把「sync 未译码 → crt0 退出路径非法指令」这类缺陷钉死）：
#   1) 门控关闭（mxstatus.CUSTISAEE=0）时 4 条**逐条非法**：cause 2、
#      mtval = 原始编码、不写任何寄存器；
#   2) 门控打开后 4 条正常退休（无 trap、1 拍顺序点），随后的依赖运算正确；
#   3) **不是 Cache 维护类**：U 态执行 sync 合法（只有 ecall 会进 trap），
#      证明它没有继承「Cache 指令 U 态非法」那条限制；
#   4) sync.i / sync.is 的**指令同步语义**：自修改代码（sw 改写代码桩）后
#      必须取到新指令 —— 证明它们复用了 fence.i 的 L1I 整表失效，
#      而不是只当一个空 nop；
#   5) 全程与 ISS 逐条对拍：ISS 是严格顺序执行且无 I-cache，四条都是 no-op，
#      signature 与 RTL 一致（golden 由 ISS 生成）。
#
# 编码（厂商 A-900-gcc V2.8.1 / binutils 2.35 汇编 + objdump 双向取证）：
#   th.sync    = 0x0180000b   （rs2=24）
#   th.sync.s  = 0x0190000b   （rs2=25，store 序）
#   th.sync.i  = 0x01a0000b   （rs2=26，指令同步 = fence.i 语义）
#   th.sync.is = 0x01b0000b   （rs2=27，指令 + store 同步）
#   布局：opcode=custom-0、funct3=000、rd=0、rs1=0、bits31:25=0、
#         **rs2（bits24:20）是操作选择子**。详见 spec/ip/isa.md §2.11。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；0xDEAD = FAIL）
#
# signature 期望（golden 由 ISS 生成 expected.txt，RTL 逐字比对）：
#   w0   门控关闭段失败位图（0 = 4 条全部 cause=2 且 mtval 匹配）
#   w1   门控关闭段扫描条数（4）
#   w2   门控打开段失败位图（0 = 4 条无 trap 且依赖运算正确）
#   w3   mxstatus 读回（0x408000 = MM(bit15)|CUSTISAEE(bit22)）
#   w4   U 态段：bit0=1 trap、bit1=mcause=8（ecall，说明 sync 本身没 trap）、
#        bit2=mtval=0 → 期望 0x7
#   w5   自修改代码：改造前的桩执行结果（0x111）
#   w6   sync.i 之后的桩执行结果（0x222，必须取到新指令）
#   w7   sync.is 之后的桩执行结果（0x333）
#   w8   全程 trap 总数（4 条门控 + 1 条 ecall = 5）
#   w9   最近一次 mcause（8 = ecall 的 cause）
#   w10..w15  未使用（保持 0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_xt_sync && ./build.sh
#
# @spec-ref: spec/ip/isa.md#211（XTheadSync as-built）
# @spec-ref: R3S1 §3.2 / 附录 B（厂商扩展编码与门控）
# @spec-ref: spec/ip/exceptions.md#1.3（cause 2 / 8）
#=============================================================================

    # 编码宏（.word 直写，不依赖 binutils 认识 th.* 助记符）
    .macro TH_SYNC enc
    .word   \enc
    .endm

    # 校验：reg != imm → 置 s4 的 bit idx（x15 暂存）
    .macro CHK reg, imm, idx
    li      x15, \imm
    beq     \reg, x15, 9f
    li      x15, (1 << \idx)
    or      s4, s4, x15
9:
    .endm

    # 校验：ra != rb → 置 s4 的 bit idx（x15 作暂存）
    .macro CHKR ra, rb, idx
    beq     \ra, \rb, 9f
    li      x15, (1 << \idx)
    or      s4, s4, x15
9:
    .endm

    .equ SIG_BASE,     0x80002000
    .equ TOHOST,       0x80001000
    .equ MX_XT,        0x400000         # mxstatus.CUSTISAEE（bit22，A-31）
    .equ MX_MM,        0x8000           # mxstatus.MM（bit15）

    .equ S_SYNC,       0x0180000b
    .equ S_SYNC_S,     0x0190000b
    .equ S_SYNC_I,     0x01a0000b
    .equ S_SYNC_IS,    0x01b0000b

#=============================================================================
    .section .text
    .globl _start
_start:
    li      tp, SIG_BASE
    la      x6, m_trap
    csrw    mtvec, x6               # MODE=0（direct）
    li      s0, 0                   # trap 计数
    li      s1, 0                   # 最近一次 mcause
    li      s2, 0                   # 最近一次 mtval
    li      s4, 0                   # 校验错误位图
    la      s3, abort               # 默认：非预期 trap 一律干净 FAIL
    la      s10, xtbuf              # 单指令执行缓冲

    # ---------------------------------------------------------------------
    # 0) 门控关闭（复位值）：4 条逐条执行 → 非法（cause 2、mtval = 编码）
    #    每条：装进 xtbuf → fence.i → jalr 执行 → 核对 mcause/mtval
    # ---------------------------------------------------------------------
    la      x5, sync_sweep
    la      x6, sync_sweep_end
    sub     x6, x6, x5
    srli    x6, x6, 2               # 条目数（自动跟随表长度 = 4）
    mv      s6, x6
    li      s7, 0                   # 索引
    li      s8, 0                   # 失败位图
sweep_loop:
    lwu     x7, 0(x5)               # 编码（mtval 是 32 bit 零扩展值）
    sw      x7, 0(s10)
    fence.i
    la      s3, sweep_resume
    jalr    ra, 0(s10)              # 门控关闭 → 非法指令
sweep_resume:
    li      x14, 2
    bne     s1, x14, sweep_bad      # mcause != 2
    bne     s2, x7, sweep_bad       # mtval != 编码
    j       sweep_next
sweep_bad:
    li      x14, 1
    sll     x14, x14, s7
    or      s8, s8, x14
sweep_next:
    addi    x5, x5, 4
    addi    s7, s7, 1
    blt     s7, s6, sweep_loop
    la      s3, abort               # sweep 结束：之后非预期 trap 一律 abort
    sd      s8, 0(tp)               # w0 = 失败位图（期望 0）
    sd      s6, 8(tp)               # w1 = 扫描条数（4）

    # ---------------------------------------------------------------------
    # 1) 打开厂商门控（mxstatus.CUSTISAEE = bit22）
    # ---------------------------------------------------------------------
    li      x14, MX_XT
    csrs    0x7c0, x14
    csrr    x15, 0x7c0
    sd      x15, 24(tp)             # w3 = 0x408000（MM|CUSTISAEE）

    # ---------------------------------------------------------------------
    # 2) 门控打开：4 条逐条正常退休（无 trap），并验证**顺序点不破坏数据通路**
    #    每条之后做一次依赖运算；失败位图 s4 的 bit i 对应第 i 条。
    # ---------------------------------------------------------------------
    mv      x5, s0                  # trap 基线

    TH_SYNC    S_SYNC
    li         x6, 0x1000
    li         x7, 0x234
    add        x6, x6, x7           # 0x1234
    CHK        x6, 0x1234, 0

    TH_SYNC    S_SYNC_S
    slli       x6, x6, 4            # 0x12340
    CHK        x6, 0x12340, 1

    TH_SYNC    S_SYNC_I
    addi       x6, x6, 1            # 0x12341
    CHK        x6, 0x12341, 2

    TH_SYNC    S_SYNC_IS
    addi       x6, x6, 1            # 0x12342
    CHK        x6, 0x12342, 3

    sub        x6, s0, x5           # 期望 0 次 trap
    beq        x6, x0, sync_ok
    li         x15, (1 << 4)
    or         s4, s4, x15
sync_ok:
    sd         s4, 16(tp)           # w2 = 失败位图（期望 0）
    li         s4, 0                # 清位图，供后续段复用

    # ---------------------------------------------------------------------
    # 3) U 态执行 sync：合法（不是 Cache 维护类，不继承 U 态非法）
    #    判据：进 U 态执行 1 条 sync 后，靠 ecall 回 M；因此
    #      · trap 数增 1，
    #      · 最近一次 mcause = 8（ecall，说明 sync 自己没 trap），
    #      · mtval = 0（ecall 不写 mtval）。
    #    若 sync 在 U 态非法，第一次 trap 的 cause 会是 2 且 mtval = 编码，
    #    随后直接回到 m_after_u（ecall 不会执行），届时 mcause/mtval 不符。
    #    PMP：按 §6.4 配 entry1 = TOR|RWX 覆盖全地址空间，否则 U 态取指
    #    会先报 cause 1（ISS 带 PMP 模型，不配会出现锁步分歧）。
    # ---------------------------------------------------------------------
    li      x14, 0
    csrw    pmpaddr0, x14
    li      x14, 0x3fffffff
    csrw    pmpaddr1, x14
    li      x14, 0xf00              # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, x14

    mv      x5, s0
    la      x14, u_code
    csrw    mepc, x14
    la      s3, m_after_u
    li      x15, 0x1800
    csrc    mstatus, x15            # MPP = 00（U）
    mret
u_code:
    TH_SYNC    S_SYNC               # U 态：合法
    ecall                           # 回 M（cause 8）
m_after_u:
    sub     x6, s0, x5              # 期望 1 次 trap
    li      x7, 0
    li      x14, 1
    bne     x6, x14, u_pack_bad
    li      x7, 1                   # bit0：trap 数 = 1
    li      x14, 8
    bne     s1, x14, u_pack_bad
    ori     x7, x7, 2               # bit1：mcause = 8（ecall）
    bne     s2, x0, u_pack_bad
    ori     x7, x7, 4               # bit2：mtval = 0
u_pack_bad:
    sd      x7, 32(tp)              # w4（期望 0x7）
    la      s3, abort

    # ---------------------------------------------------------------------
    # 4) sync.i / sync.is 的指令同步语义（自修改代码）
    #    code_buf = { addi x5,x0,0x111 ; jalr x0,0(ra) }
    #    ① 直接执行一次 → x5 = 0x111（旧指令进 I-cache 的可能路径）
    #    ② 用 sw 把第 1 条改成 addi x5,x0,0x222 → sync.i → 再执行
    #       必须取到新指令（x5 = 0x222）。若 sync.i 没做 L1I 失效，
    #       取指命中旧行 → x5 仍是 0x111。
    #    ③ 同样把第 1 条改成 0x333 → sync.is → 再执行 → x5 = 0x333。
    #    ISS 无 I-cache，三条结果一致（signature MATCH）。
    # ---------------------------------------------------------------------
    la      x31, code_buf
    jalr    ra, 0(x31)              # ① 旧桩：x5 = 0x111
    sd      x5, 40(tp)              # w5 = 0x111

    li      x14, 0x22200293         # addi x5, x0, 0x222
    sw      x14, 0(x31)
    TH_SYNC    S_SYNC_I             # 指令同步（= fence.i 语义）
    jalr    ra, 0(x31)              # ② 必须看到新指令
    sd      x5, 48(tp)              # w6 = 0x222

    li      x14, 0x33300293         # addi x5, x0, 0x333
    sw      x14, 0(x31)
    TH_SYNC    S_SYNC_IS            # 指令 + store 同步
    jalr    ra, 0(x31)              # ③ 必须看到新指令
    sd      x5, 56(tp)              # w7 = 0x333

    # ---------------------------------------------------------------------
    # 5) 签名与退出
    # ---------------------------------------------------------------------
    sd      s0, 64(tp)              # w8 = trap 总数（5）
    sd      s1, 72(tp)              # w9 = 最近 mcause（8）

    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# ---------------------------------------------------------------------------
# 失败出口（abort）：任何**非预期** trap 都落到此处（s3 指向这里）。
#   写 tohost = 0xDEAD 后自旋：harness 判 FAIL、ISS 停机 —— 永远是有限拍内的
#   干净 FAIL，不会表现为 hang。
# ---------------------------------------------------------------------------
abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 跳到主流程预设的恢复点（s3）
#   MPP 强制设为 M；只用 x14/x15（暂存），不得改动主流程活值。
# ---------------------------------------------------------------------------
    .balign 4
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14            # MPP = 11（M）
    mret

#=============================================================================
# 数据
#=============================================================================
    .section .data
    .balign 8

# 门控关闭段清单（4 条 XTheadSync）
sync_sweep:
    .word   S_SYNC
    .word   S_SYNC_S
    .word   S_SYNC_I
    .word   S_SYNC_IS
sync_sweep_end:

    .balign 8
xtbuf:
    .word   0, 0                    # 装一条指令执行（另一字做间隔）

# 自修改代码桩：第 1 条被 sw 反复改写，第 2 条 jalr 返回
    .balign 8
code_buf:
    .word   0x11100293              # addi x5, x0, 0x111
    .word   0x00008067              # jalr x0, 0(ra)
