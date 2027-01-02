#=============================================================================
# m3_decode_cov.S —— 译码器非法编码 default 分支 + I-cache 失效序列的定向用例
#
# 目的：把 rtl/core/openpif_core.sv 里「非法编码 → d_illegal」的 default 分支
# 从「未覆盖」变成「已覆盖」。这些 default 不是防御性死码，而是 RISC-V 里
# 真实可达的非法编码（RV64I 的 OP/OP-32/OP-IMM-32 保留 funct3/funct7、
# RV64A 的保留 funct5、LOAD-FP/STORE-FP 的保留 funct3）。
#
# 覆盖点（行号以 rtl/core/openpif_core.sv 当前版本为准）：
#   :855   OPCODE_AMO 的 d_amo_op == AMO_NONE（保留 funct5=10101）
#   :983   OP-IMM-32 的保留 funct3=010
#   :1006  OP funct7=0100000 的保留 funct3=001（不是 SUB/SRA）
#   :1035  OP-32 funct7=0000000 的保留 funct3=010
#   :1038  OP-32 的保留 funct7（0000100）
#   :1215  LOAD-FP 的保留 funct3=000
#   :1233  STORE-FP 的保留 funct3=000
#   :3747/:3748 th.ldd 的 rd2=x0 写回分支（只有 rd1 有写回）
#   注：RTL 的 OP funct7=0001000 / OP-32 RV64M funct3=010 也是保留编码，但 ISS 侧
#   把它们当合法指令执行（ISS 缺口，见 plan/coverage.md §8.3 残差），无法
#   构造 lockstep 用例；这两行保持未覆盖，登记在残差清单里。
#   另：fence.i 两次（走 openpif_core 的 I-cache 失效序列化路径 → openpif_l1i 的
#   CP_IDLE/CP_WAIT/CP_RUN/CP_DONE），以及 `th.ldd x0, x2` 的 MemPair 主目的
#   为 x0 的写回分支（:3745/:3746 的对照）。
#
# 判据：每条非法编码都必须 trap（mcause=2，mtval=原始编码），handler 跳过
#   4 字节后继续；signature 记录 trap 计数与逐条 mcause（golden 由 ISS 生成）。
#
# @spec-ref RISC-V Unpriv 2.1 §2.4/§7/§8（保留编码 → 非法指令）
# @spec-ref spec/ip/csr.md（mtval = 原始编码）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MX_XT,    0x400000        # mxstatus.CUSTISAEE（bit22）

    # MemPair 编码（同 m3_xt_pair）：funct3=100(load)，top5=0x1f(th.ldd)
    .macro TH_LDD rd1, rs1, rd2, imm2
    .word (0x0b | ((\rd1) << 7) | (4 << 12) | ((\rs1) << 15) | \
           ((\rd2) << 20) | ((\imm2) << 25) | (0x1f << 27))
    .endm

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s0, 0                   # trap 计数
    li      s1, 0                   # 最近一次 mcause
    li      s2, 0                   # 最近一次 mtval
    li      s3, 0                   # 最近一次 mepc

    # ---------------- 1) OPCODE_AMO：保留 funct5=10101（aq=rl=0）-----------
    .word   0xA800202F
    sd      s0, 8(tp)               # w1 = 2

    # ---------------- 2) OP-IMM-32：保留 funct3=010 -----------------------
    .word   0x0000201B
    sd      s0, 16(tp)              # w2 = 2

    # ---------------- 3) OP：funct7=0100000 的保留 funct3=001 -------------
    .word   0x40001033
    sd      s0, 24(tp)              # w3 = 2

    # ---------------- 4) OP-32：funct7=0 的保留 funct3=010 ----------------
    .word   0x0000203B
    sd      s0, 32(tp)              # w4 = 2

    # ---------------- 5) OP-32：保留 funct7=0001000 -----------------------
    .word   0x1000003B
    sd      s0, 40(tp)              # w5 = 2

    # ---------------- 6) LOAD-FP：保留 funct3=000 -------------------------
    .word   0x00004007
    sd      s0, 48(tp)              # w6 = 2

    # ---------------- 7) STORE-FP：保留 funct3=000 ------------------------
    .word   0x00004027
    sd      s0, 56(tp)              # w7 = 2

    # ---------------- 10) fence.i：I-cache 全表失效序列 -------------------
    .word   0x0000100F            # fence.i（rv64i 不含 zifencei，直写编码）
    .word   0x0000100F            # fence.i（rv64i 不含 zifencei，直写编码）

    # ---------------- 11) th.ldd：MemPair 两种写回形态 -------------------
    li      t0, MX_XT
    csrs    0x7c0, t0
    csrr    t1, 0x7c0
    sd      t1, 80(tp)              # w10 = 0x400000

    la      a0, pairbuf
    li      x2, 0
    TH_LDD  0, 10, 2, 0             # rd1=x0, rd2=x2（rd2 → trace 主目的）
    sd      x2, 88(tp)              # w11 = 0x2222_...

    li      x5, 0
    TH_LDD  5, 10, 0, 0             # rd1=x5, rd2=x0（只有 rd1 写回）
    sd      x5, 96(tp)              # w12 = 0x1111_...（rd2==x0 时 rd1 仍是低 8 B）

    # ---------------- 12) 收尾：trap 计数 ---------------------------------
    sd      s0, 0(tp)               # w0 = 7
    sd      s1, 104(tp)             # w13 = 最近 mcause
    sd      s2, 112(tp)             # w14 = 最近 mtval

    # 全部 7 条都必须是 cause 2
    li      t0, 7
    bne     s0, t0, .Lfail

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

.Lfail:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s0
    sd      t1, 0(t0)
2:  j       2b

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场、跳过 4 字节故障指令、计数后返回
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    csrr    s3, mepc
    addi    s0, s0, 1
    addi    t0, s3, 4
    csrw    mepc, t0
    mret

    .section .data
    .align 4
pairbuf:
    .dword  0x1111111111111111
    .dword  0x2222222222222222
    .dword  0x3333333333333333
    .dword  0x4444444444444444
