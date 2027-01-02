#=============================================================================
# m5_coproc.S —— 协处理器接口「未使能即非法」定向用例（R3S1 第 12 章）
#
# 目的（把 ch12 的软件可见语义钉死）：
#   1) MXSTATUS.COPINSTEE=0（复位值，A-31）时，custom0–3 **全部**产生
#      非法指令异常（cause 2），且 mtval = 原始 32 bit 编码；
#   2) 非法指令**不写**目的寄存器：第 5 条把 rd 域指向 x5，全程 x5 必须保持
#      哨兵值 0x1234；
#   3) 厂商扩展使能（CUSTISAEE=1）**不能**放行协处理器指令：它与 COPINSTEE
#      互斥（手册 §19.4.1.1，PDF p394），协处理器指令要求 COPINSTEE=1 且
#      CUSTISAEE=0，所以打开 CUSTISAEE 后 custom1/2 仍然非法；
#   4) custom0 与厂商扩展的编码重合（th.ext = 0x0000_200b、索引寻址族）在
#      CUSTISAEE=0 时同样判非法（手册 §12.2.3 第 1 条：MUST NOT 重合，
#      重合处不得被当作协处理器指令执行）。
#
# 为什么这个用例能同时被 RTL 与 ISS 执行：
#   本核的协处理器接口默认**关闭**（COPINSTEE 位号 UNKNOWN，A-31 复位 0），
#   因此 RTL 侧这些指令只走「非法指令」路径；ISS 对所有 custom 编码同样报
#   cause 2。两侧语义一致 ⇒ signature 可逐字比对（MATCH）。
#   使能后的 req/resp 握手与回写语义由 `verification/tb/unit/run_coproc_unit.sh` 的
#   正/负向单测覆盖；实现级契约见 `spec/design/mas_backend.md` §9（openpif_cop）。
#   注意：COPINSTEE 位号未定（A-31），`rtl/coproc/` 当前只在 unit TB 实例化，
#   core 侧未接线——本用例因此只钉「未使能即非法」这一支。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM
#   0x80002000  signature（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望：
#   w0 失败位图（0 = 全部通过）：
#      bit0 = 有 trap 的 mcause != 2
#      bit1 = 有 trap 的 mtval != 该地址上的指令字
#      bit2 = x5 哨兵被改写（非法指令产生了写回）
#   w1 观测到的 trap 总数（期望 12）
#   w2 最后一次 mcause（期望 2）
#   w3 最后一次 mtval（期望 = 最后一条 .word）
#   w4 x5 哨兵（期望 0x1234）
#
# 构建：
#   cd verification/testcases/directed/m5_coproc && ./build.sh            # 重建 bin/hex/ELF + expected.txt
#   cd verification/testcases/directed/m5_coproc && ./build.sh --hex-only # 只重新汇编
#   （build.sh 调 `gen_hex.py` 这个**最小汇编器**产出 bin/hex/ELF，再由仓内 Go ISS
#     生成 expected.txt；utils/regress.sh 用它与 RTL signature 逐字比对判 MATCH）
#
# @spec-ref: R3S1 §12.1（PDF p144）、§12.2.3（PDF p146–147）、§19.4.1.1（PDF p394）
# @spec-ref: spec/ip/coprocessor_interface.md §1/§3/§8
# @spec-ref: spec/design/assumptions.md#A-18、#A-31
#=============================================================================

    .section .text
    .globl _start
_start:
    la    t0, trap
    csrw  mtvec, t0
    li    s0, 0x80002000        # signature 基址
    li    s1, 0x1234            # x5 哨兵（第 5 条把 rd 指向 x5）
    li    s2, 0                # trap 计数
    li    s3, 0                # 失败位图
    li    s4, 0                # 最后一次 mcause
    li    s5, 0                # 最后一次 mtval

    # ---- 第 1 组：COPINSTEE=0（复位值）-------------------------------------
    # [1] custom0 上的**空闲**编码（funct3=110 未被厂商表占用）
    .balign 4                       # 陷阱处理程序用 lwu 读回指令字：定制指令必须 4 B 对齐
    .word 0x1262e38b
    # [2] custom1：scalar 整型、we=0
    .word 0x0031022b
    # [3] custom2：scalar 浮点
    .word 0x0ca4945b
    # [4] custom3：vector，index 取满 31
    .word 0xffffaffb
    # [5] custom1，rd 域 = x5（we=1）：非法指令不得写回
    .word 0x1a63c2ab
    # [6] custom1，index=31、rd=0
    .word 0xf800002b
    # [7] custom2，funct3=011（保留类别）
    .word 0x061130db
    # [8] custom3，vector + we
    .word 0x7c84e17b
    # [9] custom0 与 th.ext 完全重合（funct3=010, rs1=rd=0）
    .word 0x0000200b
    # [10] custom0 与厂商索引寻址族重合（funct3=100）
    .word 0x0011418b

    # ---- 第 2 组：打开 CUSTISAEE，协处理器指令仍必须非法 -----------------
    li    t0, 0x400000          # MXSTATUS.CUSTISAEE（bit22，A-31 推定）
    csrw  mxstatus, t0
    .word 0x2a41832b            # [11] custom1
    .word 0xa508d95b            # [12] custom2
    li    t0, 0
    csrw  mxstatus, t0

    # ---- 检查 x5 哨兵 + 写 signature --------------------------------------
    li    t0, 0x1234
    beq   s1, t0, x5_ok
    ori   s3, s3, 4
x5_ok:
    sw    s3, 0(s0)
    sw    zero, 4(s0)
    sw    s2, 8(s0)
    sw    zero, 12(s0)
    sw    s4, 16(s0)
    sw    zero, 20(s0)
    sw    s5, 24(s0)
    sw    zero, 28(s0)
    sw    s1, 32(s0)
    sw    zero, 36(s0)

    li    t0, 0x80001000
    li    t1, 1
    sw    t1, 0(t0)             # tohost = 1 → PASS
done:
    j     done

#-----------------------------------------------------------------------------
# 非法指令 trap 处理：校验 cause/mtval，跳过该指令
#-----------------------------------------------------------------------------
    .balign 4                       # mtvec 低 2 位是 MODE：归纳基址必须 4 B 对齐
trap:
    csrr  s4, mcause
    csrr  s5, mtval
    csrr  t2, mepc
    lwu   t3, 0(t2)             # 取回该地址上的指令字（mtval 零扩展 ⇒ 用 lwu）
    addi  s2, s2, 1
    li    t4, 2
    beq   s4, t4, cause_ok
    ori   s3, s3, 1
cause_ok:
    beq   s5, t3, tval_ok
    ori   s3, s3, 2
tval_ok:
    addi  t2, t2, 4
    csrw  mepc, t2
    mret
