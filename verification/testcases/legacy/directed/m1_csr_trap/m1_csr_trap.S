#=============================================================================
# m1_csr_trap.S —— OPENPIF M1 CSR / trap / mret 定向用例
#
# 目的：验证 M1 最小 CSR 集与精确异常路径：
#   csrrw / csrrs / csrrc / csrrwi / csrrsi / csrrci（读改写与旧值语义）；
#   ecall（cause 11）、ebreak（cause 3）、非法指令（cause 2，mtval=指令）；
#   非对齐 load（cause 4，mtval=地址）；
#   mstatus.MIE/MPIE/MPP 在 trap 进入与 mret 返回时的翻转；
#   mtvec 直连模式（mode=0）的 trap 入口，handler 用 mepc+4 跳过故障指令。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（15 × 64 bit = 120 B，尾部 8 B 保持 0）
#   0x80001000  tohost（写 1 = PASS）
#
# 覆盖点 / 期望（逐项见 expected.txt 与 README.md）：
#   mscratch 读改写旧值、mstatus 翻转、mcause/mepc/mtval、mret 恢复现场。
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m1_csr_trap && ./build.sh
#
# @spec-ref: spec/ip/csr.md#2.1（M 模式最小 CSR 集）
# @spec-ref: spec/ip/exceptions.md#1.3（cause 编码）、#2.1–§2.5（trap 五步）
# @spec-ref: spec/design/mas_backend.md §8.4（trap 进入/返回）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

_start:
    la      t0, trap_handler        # mtvec 直连模式（mode = 0）
    csrw    mtvec, t0

    li      tp, SIG_BASE            # x4 = signature 基址

    # ---------- CSR 读改写：旧值 / 写入 / 立即数变体 ----------
    li      t1, 0x234
    csrrw   t2, mscratch, t1        # t2 = 旧值 (0)，mscratch = 0x234
    csrr    s0, mscratch            # s0 = 0x234
    csrrwi  s1, mscratch, 21        # s1 = 0x234，mscratch = 21
    csrrsi  a0, mscratch, 2         # a0 = 21，mscratch = 23
    csrrci  a1, mscratch, 2         # a1 = 23，mscratch = 21
    csrr    a2, mscratch            # a2 = 21

    # ---------- trap 1：ecall（cause 11） ----------
    li      a3, 8
    csrs    mstatus, a3             # MIE = 1
    ecall
    mv      a4, t5                  # mcause
    mv      a5, t6                  # mepc
    mv      a6, t3                  # trap 后的 mstatus（MPIE/MPP）

    # ---------- trap 2：ebreak（cause 3） ----------
    ebreak
    mv      a7, t5                  # mcause

    # ---------- trap 3：非法指令（cause 2，mtval = 0xffffffff） ----------
    .word   0xffffffff
    mv      s2, t5                  # mcause
    mv      s3, t4                  # mtval

    # ---------- trap 4：非对齐 load（cause 4，mtval = 3） ----------
    # 2026-11-13（A-99 落地）后 `mxstatus.MM` 复位为 1：此时普通 load/store 的
    # 非对齐访问由硬件**拆分**完成、不再报 cause 4。本段要验证的是「MM=0 时仍报
    # cause 4」，因此显式清掉 MM（bit15，图 19.28/18.27 双图定案），执行完再恢复，
    # 避免改变后续段的语义。
    li      t6, 0x8000
    csrc    mxstatus, t6
    ld      s4, 3(zero)
    csrs    mxstatus, t6
    mv      s5, t5                  # mcause
    mv      s6, t4                  # mtval
    csrr    s7, mstatus             # mret 之后的 mstatus

    # ---------- 结果写入 signature ----------
    sd      t2,   0(tp)
    sd      s0,   8(tp)
    sd      s1,  16(tp)
    sd      a0,  24(tp)
    sd      a1,  32(tp)
    sd      a2,  40(tp)
    sd      a4,  48(tp)
    sd      a5,  56(tp)
    sd      a6,  64(tp)
    sd      a7,  72(tp)
    sd      s2,  80(tp)
    sd      s3,  88(tp)
    sd      s5,  96(tp)
    sd      s6, 104(tp)
    sd      s7, 112(tp)

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# trap handler：记录现场，mepc+4 跳过故障指令后 mret。
# 结果经 t3/t4/t5/t6 返回主流程（M1 handler 不保存 GPR，属定向用例约定）。
# ---------------------------------------------------------------------------
trap_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    csrr    t3, mstatus
    addi    s11, t6, 4
    csrw    mepc, s11
    mret
