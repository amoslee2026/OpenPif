#=============================================================================
# m1_boot.S —— OPENPIF M1 最小 boot 定向用例
#
# 目的：在单 hart / RV64I / 直连 memory 的 M1 核上验证
#   1) 复位后从 0x8000_0000 正确取指执行；
#   2) 算术/逻辑/移位/立即数（含 addiw、lui、auipc）指令语义；
#   3) 64-bit load/store 与内存写-读一致；
#   4) 分支 + jal/jalr 控制流；
#   5) 16 个结果写入 signature 区（供本地仿真脚本与 expected.txt 比对）；
#   6) 64-bit 校验和自检通过后写 tohost = 1（PASS）；失败写 (1<<16)|code。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；非 1 = FAIL，code 见下）
#
# 覆盖点：M1 gate G-FE-1（spec/design/mas_frontend.md §10）
# 期望结果：signature 16 字 + 校验和自检（见 expected.txt 与文件头注释）
# 手册/ISA 依据：RISC-V User 2.2（RV64I）、AGENTS.md「TB / testcase 规范」
#
# 编译/生成 hex（本机 user-mode toolchain 可用时）：
#   cd verification/testcases/directed/m1_boot && ./build.sh
#   —— 生成 m1_boot.hex（32-bit 字，每行一个）与 expected.txt；
#      工具链缺失时直接使用仓内已提交的 hex/expected（二者由 build.sh 生成）。
#
# @spec-ref: spec/design/mas_frontend.md#91-m1-目标与取舍
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,   0x80002000
    .equ TOHOST,     0x80001000
    .equ FAIL_CODE,  (1 << 16) | 1
    .equ CHECKSUM,   0x100000005fd12df5

_start:
    # ---------- 16 个算术/逻辑结果 → signature ----------
    li      t0, SIG_BASE            # x5  = signature 基址
    li      t1, 0x1234              # x6
    li      t2, -0x1000             # x7 = 0xffff_ffff_ffff_f000

    add     t3, t1, t2              # x28
    sd      t3, 0(t0)
    sub     t4, t1, t2              # x29
    sd      t4, 8(t0)
    and     t5, t1, t2              # x30
    sd      t5, 16(t0)
    or      t6, t1, t2              # x31
    sd      t6, 24(t0)
    xor     a0, t1, t2              # x10
    sd      a0, 32(t0)
    sll     a1, t1, t2              # x11（移位量取低 6 位）
    sd      a1, 40(t0)
    srl     a2, t1, t2              # x12
    sd      a2, 48(t0)
    sra     a3, t2, t1              # x13
    sd      a3, 56(t0)
    slt     a4, t1, t2              # x14
    sd      a4, 64(t0)
    sltu    a5, t1, t2              # x15
    sd      a5, 72(t0)
    slli    s0, t1, 12              # x8
    sd      s0, 80(t0)
    srli    s1, t2, 4               # x9
    sd      s1, 88(t0)
    srai    s2, t2, 4               # x18
    sd      s2, 96(t0)
    addiw   s3, t1, -7              # x19（32-bit 符号扩展）
    sd      s3, 104(t0)
    lui     s4, 0xdeadb             # x20 = 0xdeadb000 符号扩展
    sd      s4, 112(t0)
    auipc   s5, 0                   # x21 = 当前 PC（链接地址相关，确定性）
    sd      s5, 120(t0)

    # ---------- 控制流：jal 进入，jalr 返回 ----------
    jal     ra, subr                # ra = 返回点（下一条）
    addi    s10, s10, 1             # 返回后：42 + 1
    jal     x0, cf_done
subr:
    addi    s10, x0, 42
    jalr    x0, 0(ra)
cf_done:
    li      s11, 43
    bne     s10, s11, fail

    # ---------- 内存写-读一致 ----------
    li      a0, 0x80000800
    li      a1, 0x1122334455667788
    sd      a1, 0(a0)
    ld      a2, 0(a0)
    bne     a1, a2, fail

    # ---------- signature 64-bit 校验和自检 ----------
    li      a0, 16                  # 剩余字数
    li      a1, 0                   # 字节偏移
    li      a2, 0                   # 累加和
1:
    add     a3, t0, a1
    ld      a4, 0(a3)
    add     a2, a2, a4
    addi    a1, a1, 8
    addi    a0, a0, -1
    bne     a0, x0, 1b

    li      a5, CHECKSUM
    bne     a2, a5, fail

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
2:  j       2b

fail:
    li      t0, TOHOST
    li      t1, FAIL_CODE
    sd      t1, 0(t0)
3:  j       3b
