#=============================================================================
# m3_xt_pair.S —— OPENPIF XTheadMemPair（双寄存器访存）定向用例
#
# 指令族（R3S1 §18.3.13/18.3.34/18.3.37/18.3.42/18.3.57；
# thead-extension-spec 第 10 章）：
#   th.ldd  rd1, rd2, (rs1), imm2, 4   addr = rs1 + (imm2 << 4)；读两个 64 bit
#   th.lwd  rd1, rd2, (rs1), imm2, 3   addr = rs1 + (imm2 << 3)；读两个有符号 32 bit
#   th.lwud rd1, rd2, (rs1), imm2, 3   同上，零扩展
#   th.sdd  rd1, rd2, (rs1), imm2, 4   写两个 64 bit（rd1 在低地址）
#   th.swd  rd1, rd2, (rs1), imm2, 3   写两个低 32 bit
#   （`th.swud` 在 厂商 A 公开规范与 R3S1 表 3.8 中都不存在，store 无语义差异，
#     因此不构造该编码。）
#
# 覆盖点：
#   1) 门控关闭（mxstatus.CUSTISAEE=0，复位值）：5 条 MemPair + 2 条新增的
#      整表 D-cache CMO（th.dcache.call/ciall）逐条 → 非法指令（cause 2，
#      mtval = 原始编码）；同时证明 7 条编码都被译码器识别（而非「未定义」）。
#   2) 地址计算：imm2 = 0..3 的四个 16 B（ldd）/ 8 B（32 位对）块，逐块比对；
#      rd1 取低地址、rd2 取高地址（+size）。
#   3) 符号/零扩展：lwd 逐字符号扩展、lwud 逐字零扩展。
#   4) 存储宽度：sdd 写 16 B；swd 只写两个 4 B，同一 8 B 块的高半保持原值。
#   5) 异常顺序（MM=0，与 ISS 一致的口径）：
#        · 起始地址非对齐 → cause 4/6、mtval = 起始 VA、**不写任何寄存器/内存**；
#        · 这是「两条对应 load/store」语义的第一笔失败形态（第二笔失败的
#          形态需要跨页/越界，harness 的 RAM 越界会直接判 FAIL，故此处不构造，
#          由 ISS 单测 TestXTheadMemPairFaults 覆盖）。
#   6) 特权：U 态 th.dcache.call → 非法指令（R3S1 §18.4）。
#   7) M 态 th.dcache.call / th.dcache.ciall 正常退休，且数据不丢（clean 类
#      在本核是「写回已被每笔 store 的 clean 覆盖」的 no-op，架构可见效果为空）。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；任何非预期 trap 写 0xDEAD）
#
# signature（golden 由 ISS 生成，expected.txt）：
#   w0  数据校验错误位图（0 = 全过；bit i = 第 i 项失败）
#   w1  折叠校验和（全部装载值/回读值的 ror5-xor）
#   w2  全程 trap 总数（7 + 1 + 1 + 1 = 10）
#   w3  门控开启后 mxstatus 读回（0x408000 = MM(bit15)|CUSTISAEE(bit22)）
#   w4  最近一次 mcause
#   w5  门控关闭 sweep 的失败位图（0 = 7 条全部按 cause2/mtval 对齐）
#   w6  门控关闭 sweep 的 trap 计数（7）
#   w7  非对齐 th.ldd：(mcause<<16)|(trap_delta<<8)|(tval==start && 寄存器未变)
#   w8  非对齐 th.swd：(mcause<<16)|(trap_delta<<8)|(内存未被改写)
#   w9  U 态 th.dcache.call：(mcause<<8)|trap_delta
#   w10 M 态 dcache.call/ciall：(trap_delta<<8)|(数据未丢)
#   w11..w15  未使用（0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# riscv64-unknown-elf-gcc）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_xt_pair && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.9（内存访问类，MemPair 五条）、#2.10（Cache 指令）
# @spec-ref: spec/design/mas_memory.md#29（LSU 接口与成对访问）
# @spec-ref: R3S1 §18.3.13/§18.3.34/§18.3.37/§18.3.42/§18.3.57（PDF p297–p312）
# @spec-ref: R3S1 §18.4.1/§18.4.2（dcache.call / dcache.ciall）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MX_MM,    0x8000          # mxstatus.MM（bit15，双图定案）
    .equ MX_XT,    0x400000        # mxstatus.CUSTISAEE（bit22，A-31 推定）

    # --------------------------------------------------------------------
    # XTheadMemPair 编码（custom-0 = 0x0b）：
    #   bits31:27 = 操作码，bits26:25 = imm2（位移量），bits24:20 = rd2，
    #   bits19:15 = rs1，funct3 = 100(load)/101(store)，bits11:7 = rd1。
    #   与 rtl/core/openpif_core_defs_pkg.sv::openpif_xt_decode、ISS
    #   models/iss/internal/cpu/exec_cust_ext.go 的条目三处同源。
    # --------------------------------------------------------------------
    .macro TH_PAIR funct3, top5, rd1, rs1, rd2, imm2
    .word (0x0b | ((\rd1) << 7) | ((\funct3) << 12) | ((\rs1) << 15) | \
           ((\rd2) << 20) | ((\imm2) << 25) | ((\top5) << 27))
    .endm

    .equ P_LDD,  0x1f
    .equ P_LWD,  0x1c
    .equ P_LWUD, 0x1e
    .equ P_SDD,  0x1f
    .equ P_SWD,  0x1c

    # XTheadCmo 整表 D 操作：funct3=0，bits31:20 = 操作号，rd=rs1=0
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .equ C_DCACHE_CALL,  0x001
    .equ C_DCACHE_CIALL, 0x003

    # 校验：reg != 立即数 → 置 s4 的 bit idx
    .macro CHK reg, imm, idx
    li    x15, \imm
    beq   \reg, x15, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验：ra != rb → 置 s4 的 bit idx（x15 作暂存）
    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验和折叠：acc = ror(acc, 5) ^ val（暂存 x14/x15）
    .macro FOLD acc, val
    slli  x14, \acc, 5
    srli  x15, \acc, 59
    or    x14, x14, x15
    xor   \acc, x14, \val
    .endm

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
    li      s4, 0                   # 数据校验错误位图
    li      s5, 0                   # 折叠校验和
    li      s8, 0                   # 门控关闭 sweep 失败位图
    la      s3, abort               # 默认：非预期 trap 一律干净 FAIL
    la      s10, xtbuf              # 单指令执行缓冲

    # ---------------------------------------------------------------------
    # 0) 门控关闭（复位值）：5 条 MemPair + dcache.call/ciall 逐条 → 非法
    #    每条：装进 xtbuf → fence.i → jalr 执行 → 核对 cause=2 / mtval=编码
    # ---------------------------------------------------------------------
    la      x5, xt_pair_sweep
    la      x6, xt_pair_sweep_end
    sub     x6, x6, x5
    srli    x6, x6, 2               # 条目数（自动跟随表长度）
    mv      s6, x6
    li      s7, 0                   # 索引
sweep_loop:
    lwu     x6, 0(x5)               # 编码（mtval 是 32 bit 零扩展值）
    sw      x6, 0(s10)
    fence.i
    la      s3, sweep_resume
    jalr    ra, 0(s10)              # 门控关闭 → 非法指令
sweep_resume:
    li      x7, 2
    bne     s1, x7, sweep_bad       # mcause != 2
    bne     s2, x6, sweep_bad       # mtval != 编码
    j       sweep_next
sweep_bad:
    li      x7, 1
    sll     x7, x7, s7
    or      s8, s8, x7
sweep_next:
    addi    x5, x5, 4
    addi    s7, s7, 1
    blt     s7, s6, sweep_loop

    la      s3, abort               # sweep 结束：之后非预期 trap 一律 abort
    sd      s8, 40(tp)              # w5 = sweep 失败位图（期望 0）
    sd      s6, 48(tp)              # w6 = 7

    # ---------------------------------------------------------------------
    # 1) 打开厂商门控（mxstatus.CUSTISAEE = bit22，A-31 位号推定）
    # ---------------------------------------------------------------------
    li      x14, MX_XT
    csrs    mxstatus, x14
    csrr    x15, mxstatus
    sd      x15, 24(tp)             # w3 = 0x408000（MM|CUSTISAEE）

    # ---------------------------------------------------------------------
    # 2) th.ldd：imm2 = 0..3 的四个 16 B 块（pairbuf，64 B 对齐）
    #    期望：rd1 = 块低 8 B，rd2 = 块高 8 B
    # ---------------------------------------------------------------------
    la      x11, pairbuf
    TH_PAIR 4, P_LDD, 28, 11, 29, 0
    li      x7, 0x1111111111111111
    li      x6, 0x2222222222222222
    CHKR    x28, x7, 0
    CHKR    x29, x6, 1
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LDD, 28, 11, 29, 1
    li      x7, 0x3333333333333333
    li      x6, 0x4444444444444444
    CHKR    x28, x7, 2
    CHKR    x29, x6, 3
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LDD, 28, 11, 29, 2
    li      x7, 0x5555555555555555
    li      x6, 0x6666666666666666
    CHKR    x28, x7, 4
    CHKR    x29, x6, 5
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LDD, 28, 11, 29, 3
    li      x7, 0x7777777777777777
    li      x6, 0x8888888888888888
    CHKR    x28, x7, 6
    CHKR    x29, x6, 7
    FOLD    s5, x28
    FOLD    s5, x29

    # ---------------------------------------------------------------------
    # 3) th.lwd / th.lwud：imm2 = 0..3 的四个 8 B 块（wordbuf）
    #    wordbuf 每个 8 B 块 = {高 4 B, 低 4 B}（小端：低地址是低 4 B）
    #      blk0: 低 0x00000080  高 0x8000ff80
    #      blk1: 低 0xffffffff  高 0x00000001
    #      blk2: 低 0x80000000  高 0x7fffffff
    #      blk3: 低 0x0000c0de  高 0x00000000
    # ---------------------------------------------------------------------
    la      x11, wordbuf

    TH_PAIR 4, P_LWD, 28, 11, 29, 0
    CHK     x28, 0x80, 8
    li      x7, 0xffffffff8000ff80
    CHKR    x29, x7, 9
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWUD, 28, 11, 29, 0
    CHK     x28, 0x80, 10
    li      x7, 0x8000ff80
    CHKR    x29, x7, 11
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWD, 28, 11, 29, 1
    li      x7, 0xffffffffffffffff
    CHKR    x28, x7, 12
    CHK     x29, 1, 13
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWUD, 28, 11, 29, 1
    li      x7, 0x00000000ffffffff
    CHKR    x28, x7, 14
    CHK     x29, 1, 15
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWD, 28, 11, 29, 2
    li      x7, 0xffffffff80000000
    CHKR    x28, x7, 16
    li      x7, 0x7fffffff
    CHKR    x29, x7, 17
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWUD, 28, 11, 29, 2
    li      x7, 0x80000000
    CHKR    x28, x7, 18
    li      x7, 0x7fffffff
    CHKR    x29, x7, 19
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWD, 28, 11, 29, 3
    CHK     x28, 0xc0de, 20
    CHK     x29, 0, 21
    FOLD    s5, x28
    FOLD    s5, x29

    TH_PAIR 4, P_LWUD, 28, 11, 29, 3
    CHK     x28, 0xc0de, 22
    CHK     x29, 0, 23
    FOLD    s5, x28
    FOLD    s5, x29

    # ---------------------------------------------------------------------
    # 4) th.sdd：rd1 → 低地址，rd2 → 高地址（imm2=1 → +16）
    # ---------------------------------------------------------------------
    la      x11, sdstor
    li      x28, 0x0123456789abcdef
    li      x29, 0xfedcba9876543210
    TH_PAIR 5, P_SDD, 28, 11, 29, 1
    ld      x7, 16(x11)
    ld      x6, 24(x11)
    CHKR    x7, x28, 24
    CHKR    x6, x29, 25
    FOLD    s5, x7
    FOLD    s5, x6

    # ---------------------------------------------------------------------
    # 5) th.swd：只写两个 4 B（imm2=2 → +16）；同 8 B 块的高半/后面的 8 B
    #    必须保持 0xAAAA...（预填值），这是「宽度 = 4 B」的直接证据。
    # ---------------------------------------------------------------------
    la      x11, swstor
    li      x28, 0x1122334455667788
    li      x29, 0x99aabbccddeeff00
    TH_PAIR 5, P_SWD, 28, 11, 29, 2
    lwu     x7, 16(x11)             # = 0x55667788
    lwu     x6, 20(x11)             # = 0xddeeff00
    li      x15, 0x55667788
    CHKR    x7, x15, 26
    li      x15, 0xddeeff00
    CHKR    x6, x15, 27
    ld      x7, 8(x11)              # +8..+15 未被写：0xAAAA...
    li      x15, 0xaaaaaaaaaaaaaaaa
    CHKR    x7, x15, 28
    ld      x7, 24(x11)             # +24..+31 未被写
    CHKR    x7, x15, 29
    FOLD    s5, x6

    # ---------------------------------------------------------------------
    # 5b) th.ldd/lwd/lwud 的 **rd2 = x0**（规范：高半丢弃，rd1 仍取**低**半）
    #   规范（thead-extension-spec 第 10 章）：th.ldd rd1, rd2, (rs1), imm2, 4
    #   的 Operation 是 rd1 := mem[addr]（低 8 B）、rd2 := mem[addr+8]（高 8 B）；
    #   rd2 = x0 只是「高 8 B 丢弃」，rd1 MUST 仍是**低**半。
    #   2026-11-13 修复的 RTL 缺陷：WB 主目的取「当前 beat」而不是 mem_ret_*，
    #   于是 rd2=x0 时把**高** 8 B 写进了 rd1（本段位 30/31/32 即该回归的守卫）。
    # ---------------------------------------------------------------------
    la      x11, pairbuf
    TH_PAIR 4, P_LDD, 5, 11, 0, 0   # th.ldd x5, x0, (x11), 0, 4
    li      x7, 0x1111111111111111  # 低 8 B（pairbuf[0]）
    CHKR    x5, x7, 30
    FOLD    s5, x5

    la      x11, pairbuf
    TH_PAIR 4, P_LWD, 5, 11, 0, 0   # th.lwd x5, x0, (x11), 0, 3（有符号 32 bit）
    li      x7, 0xffffffff8000ff80  # 低 4 B 符号扩展后的值
    CHKR    x5, x7, 31
    FOLD    s5, x5

    la      x11, pairbuf
    TH_PAIR 4, P_LWUD, 5, 11, 0, 0  # th.lwud x5, x0, (x11), 0, 3（零扩展 32 bit）
    li      x7, 0x000000008000ff80
    CHKR    x5, x7, 32
    FOLD    s5, x5

    # 交叉验证：rd2 != 0 时两个目的仍是「低→rd1、高→rd2」（防止修相位时把
    # 另一侧弄反）：rd1=x28, rd2=x29, imm2=1 → 块 1（0x3333.. / 0x4444..）
    la      x11, pairbuf
    TH_PAIR 4, P_LDD, 28, 11, 29, 1
    li      x7, 0x3333333333333333
    CHKR    x28, x7, 33
    li      x7, 0x4444444444444444
    CHKR    x29, x7, 34
    FOLD    s5, x28
    FOLD    s5, x29

    # ---------------------------------------------------------------------
    # 6) 非对齐（MM=0）：th.ldd 起始地址 +1 → cause 4、mtval = 起始 VA、
    #    rd1/rd2 不变（两个哨兵都不许被写）。
    # ---------------------------------------------------------------------
    li      x14, MX_MM
    csrc    mxstatus, x14           # 关闭硬件非对齐拆分
    mv      x5, s0                  # trap 基线
    la      x11, pairbuf
    addi    x11, x11, 1
    li      x28, 0x5a5a5a5a5a5a5a5a
    li      x29, 0xa5a5a5a5a5a5a5a5
    la      s3, mis_ldd_done
    TH_PAIR 4, P_LDD, 28, 11, 29, 0
mis_ldd_done:
    sub     x6, s0, x5              # 期望 1 次 trap
    andi    x6, x6, 0xff
    li      x7, 4
    bne     s1, x7, mis_ldd_pack    # mcause == 4
    la      x7, pairbuf
    addi    x7, x7, 1
    bne     s2, x7, mis_ldd_pack    # mtval == 起始 VA
    li      x7, 0x5a5a5a5a5a5a5a5a
    bne     x28, x7, mis_ldd_pack   # rd1 未被写
    li      x7, 0xa5a5a5a5a5a5a5a5
    bne     x29, x7, mis_ldd_pack   # rd2 未被写
    ori     x6, x6, 1               # bit0 = 全部检查通过
mis_ldd_pack:
    li      x7, 4
    slli    x7, x7, 16              # bit[23:16] = mcause
    or      x6, x6, x7
    sd      x6, 56(tp)              # w7
    li      x14, MX_MM
    csrs    mxstatus, x14           # 恢复 MM=1

    # ---------------------------------------------------------------------
    # 7) 非对齐（MM=0）：th.swd 起始地址 +2 → cause 6，内存一个字节都不动
    # ---------------------------------------------------------------------
    la      x11, swstor2
    li      x28, 0x1122334455667788
    li      x29, 0x99aabbccddeeff00
    li      x14, MX_MM
    csrc    mxstatus, x14
    mv      x5, s0
    addi    x11, x11, 2
    la      s3, mis_swd_done
    TH_PAIR 5, P_SWD, 28, 11, 29, 0
mis_swd_done:
    li      x14, MX_MM
    csrs    mxstatus, x14           # 恢复 MM=1
    sub     x6, s0, x5              # 期望 1 次 trap
    andi    x6, x6, 0xff
    li      x7, 6
    bne     s1, x7, mis_swd_pack    # mcause == 6
    la      x11, swstor2
    ld      x7, 0(x11)              # 必须仍是预填的 0xAAAA...
    li      x15, 0xaaaaaaaaaaaaaaaa
    bne     x7, x15, mis_swd_pack
    ld      x7, 8(x11)
    bne     x7, x15, mis_swd_pack
    ori     x6, x6, 1
mis_swd_pack:
    li      x7, 6
    slli    x7, x7, 16              # bit[23:16] = mcause
    or      x6, x6, x7
    sd      x6, 64(tp)              # w8

    # ---------------------------------------------------------------------
    # 8) U 态 th.dcache.call → 非法（R3S1 §18.4）
    #    先按 §6.4 配 PMP entry1 = TOR|RWX 覆盖全地址空间（ISS 带 PMP 模型，
    #    不配的话 U 态取指就报 cause 1，两侧无法对拍）。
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
    TH_CMO  C_DCACHE_CALL           # U 态 → cause 2
    ecall                           # 不应到达（到达也能回 M）
m_after_u:
    sub     x6, s0, x5
    andi    x6, x6, 0xff
    li      x7, 2
    slli    x7, x7, 8
    or      x6, x6, x7
    sd      x6, 72(tp)              # w9 = 0x0201
    la      s3, abort

    # ---------------------------------------------------------------------
    # 9) M 态 th.dcache.call / th.dcache.ciall：正常退休且数据不丢
    #    （本核 L1D 每笔 store 后都做一次单行 clean，因此 clean 类指令的
    #     架构可见效果为空；这里用「执行前后数据一致 + 无 trap」证明它可执行。）
    # ---------------------------------------------------------------------
    mv      x5, s0
    la      s3, call_done
    TH_CMO  C_DCACHE_CALL
call_done:
    la      s3, ciall_done
    TH_CMO  C_DCACHE_CIALL
ciall_done:
    la      s3, abort
    sub     x6, s0, x5              # 期望 0 次 trap
    andi    x6, x6, 0xff
    slli    x6, x6, 8
    la      x11, pairbuf
    ld      x7, 0(x11)              # clean/ciall 后数据仍在（clean 不丢数据）
    li      x15, 0x1111111111111111
    bne     x7, x15, call_data_bad
    ld      x7, 56(x11)
    li      x15, 0x8888888888888888
    bne     x7, x15, call_data_bad
    ori     x6, x6, 1
    j       call_out
call_data_bad:
    j       call_out
call_out:
    sd      x6, 80(tp)              # w10
    FOLD    s5, x7

    # ---------------------------------------------------------------------
    # 10) 签名
    # ---------------------------------------------------------------------
    sd      s4, 0(tp)               # w0 = 校验位图
    sd      s5, 8(tp)               # w1 = 折叠校验和
    sd      s0, 16(tp)              # w2 = trap 总数
    sd      s1, 32(tp)              # w4 = 最近 mcause

    # ---- 完成：tohost ← 1 ----
    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# ---------------------------------------------------------------------------
# 失败出口（abort）：任何**非预期** trap 都落到此处（s3 指向这里）。
#   写 tohost = 0xDEAD 后自旋：harness 判 FAIL（FAILCODE 0xdead）、ISS 停机。
#   失败因此永远是有限拍内的干净 FAIL，不会表现为 hang。
# ---------------------------------------------------------------------------
abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 跳到主流程预设的恢复点（s3）
#   MPP 强制设为 M：U 态陷阱返回后必须回到 M。
#   只使用 x14/x15（主流程的暂存），不得改动 x5/x6/x7 等活值。
# ---------------------------------------------------------------------------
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

# 门控关闭段清单（5 条 MemPair + 2 条整表 D-cache CMO）
xt_pair_sweep:
    TH_PAIR 4, P_LDD,  5, 11, 12, 1   # th.ldd
    TH_PAIR 4, P_LWD,  5, 11, 12, 1   # th.lwd
    TH_PAIR 4, P_LWUD, 5, 11, 12, 1   # th.lwud
    TH_PAIR 5, P_SDD,  5, 11, 12, 1   # th.sdd
    TH_PAIR 5, P_SWD,  5, 11, 12, 1   # th.swd
    TH_CMO  C_DCACHE_CALL             # th.dcache.call
    TH_CMO  C_DCACHE_CIALL            # th.dcache.ciall
xt_pair_sweep_end:

    .balign 8
xtbuf:
    .word   0, 0                    # 装一条指令执行（另一字做间隔）

    .balign 64
pairbuf:                            # 4 个 16 B 块（th.ldd imm2 = 0..3）
    .dword 0x1111111111111111, 0x2222222222222222
    .dword 0x3333333333333333, 0x4444444444444444
    .dword 0x5555555555555555, 0x6666666666666666
    .dword 0x7777777777777777, 0x8888888888888888

    .balign 64
wordbuf:                            # 4 个 8 B 块（th.lwd/lwud imm2 = 0..3）
    .dword 0x8000ff8000000080
    .dword 0x00000001ffffffff
    .dword 0x7fffffff80000000
    .dword 0x000000000000c0de

    .balign 64
sdstor:                             # th.sdd 的落盘区（全 0）
    .dword 0, 0, 0, 0

    .balign 64
swstor:                             # th.swd 的落盘区（预填 0xAA）
    .dword 0xaaaaaaaaaaaaaaaa, 0xaaaaaaaaaaaaaaaa
    .dword 0xaaaaaaaaaaaaaaaa, 0xaaaaaaaaaaaaaaaa

    .balign 64
swstor2:                            # 非对齐 th.swd 的落盘区（预填 0xAA）
    .dword 0xaaaaaaaaaaaaaaaa, 0xaaaaaaaaaaaaaaaa
