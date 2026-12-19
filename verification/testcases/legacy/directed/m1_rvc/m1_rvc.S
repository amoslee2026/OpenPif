#=============================================================================
# m1_rvc.S —— OPENPIF RV64C（压缩指令）定向用例
#
# 目的：验证 RTL 的 RVC 实现（spec/ip/isa.md §2.5、mas_frontend.md §3 D2）：
#   1) 取指：PC 按 2 字节粒度推进，16/32 位混合流顺序正确；
#   2) 跨 8B **和** 跨 16B 块边界的 32 位指令（后者触发取指的「续取」路径）；
#   3) ID 级展开：每条 C 指令的语义与其 32 位等价指令**逐条对拍**；
#   4) RV64 专用族：c.addiw / c.ld / c.sd / c.subw / c.addw / c.ldsp / c.sdsp；
#   5) 保留/不支持编码（含 C.FLD/C.FSD/C.FLDSP/C.FSDSP，A-17 无 D 扩展）→
#      非法指令（cause 2），且 mtval = 零扩展的**原始 16 位编码**、mepc = 指令地址；
#   6) 控制流：c.j / c.beqz / c.bnez / c.jr / c.jalr（含 IALIGN=16 下 jalr 的
#      bit0 屏蔽）与 c.ebreak（cause 3）。
#
# 对比方法：参考侧一律用 `.option norvc` 强制生成 32 位指令，C 侧用
# `.option rvc`（宏 C_ON / C_OFF）显式标注；两侧结果用 CHECK 断言相等。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序（本镜像 ≤ 0x8000_0800，build.sh 断言）
#   0x8000_0800  数据区（DATA）
#   0x8000_0c00  栈（STACK）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；失败写 (1<<16)|检查号）
#
# 编译/生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m1_rvc && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.5（RV64C 压缩指令范围）
# @spec-ref: spec/design/mas_frontend.md#3（D2 压缩展开）、#9（M1 取指取舍）
# @spec-ref: spec/design/assumptions.md#A-17（无 D 扩展）、#A-135（RVC 取指口径）
#=============================================================================

    .section .text
    .globl _start
    .option norvc                 # 默认 32 位：参考侧一律不压缩

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ DATA,     0x80004000     # 数据区（镜像 < 0x80002000，留足 A0 节的代码增长）
    .equ STACK,    0x80004400
    .equ DATA2,    0x80004800     # C.LD/C.SD 立即数覆盖用的 scratch（A0 节）
    .equ DATA3,    0x80004a00

# 打开/关闭压缩生成（用例显式标注哪一侧是 C 指令）
.macro C_ON
    .option rvc
.endm
.macro C_OFF
    .option norvc
.endm

# 断言 ra == rb；不等则以检查号 n 上报 FAILCODE 后死循环
.macro CHECK ra, rb, n
    li      s7, \n
    bne     \ra, \rb, fail
.endm

# 放一条非法 16 位编码，trap 返回后校验 mcause=2 / mtval=原始编码 / mepc=地址
.macro NEG16 enc
    la      s0, .Lneg\@
    li      s2, 0
.Lneg\@:
    .2byte  \enc
    li      s3, 2
    bne     t5, s3, fail          # mcause == 2（非法指令）
    li      s3, \enc
    bne     t4, s3, fail          # mtval == 原始 16 bit 编码
    la      s3, .Lneg\@
    bne     t6, s3, fail          # mepc == 故障指令地址
    addi    s8, s8, 1             # 计数（signature 末字 = 12 表示全部命中）
.endm

_start:
    la      t0, trap_handler
    csrw    mtvec, t0             # mtvec 直连模式
    li      sp, STACK
    li      tp, SIG_BASE
    li      s8, 0                 # 负向用例计数

#=============================================================================
# A0. C.LD / C.SD 的 uimm 位域（uimm[7:6]=h[6:5]、uimm[5:3]=h[12:10]）
#   覆盖 0x00 / 0x38 / 0x40 / 0x88 / 0xF8（含 ≥64 的大偏移与 0xF8 上限）。
#   早期实现误用 C.LW 的排布（uimm[2]=h[6]、uimm[6]=h[5]）：0x00/0x38 恰好
#   一致，≥0x40 会读到错误地址，旧回归因此测不出来（M3 Linux boot 定位）。
#   地址用 DATA2/DATA3 两个独立 scratch，避免与 A 节的 DATA 互相踩。
#=============================================================================
    li      s0, DATA2
    li      t0, 0x0102030405060708
    sd      t0, 0x00(s0)
    li      t0, 0x1112131415161718
    sd      t0, 0x38(s0)
    li      t0, 0x2122232425262728
    sd      t0, 0x40(s0)
    li      t0, 0x3132333435363738
    sd      t0, 0x88(s0)
    li      t0, 0x4142434445464748
    sd      t0, 0xF8(s0)

    C_ON
    c.ld    a2, 0x00(s0)
    c.ld    a3, 0x38(s0)
    c.ld    a4, 0x40(s0)
    c.ld    a5, 0x88(s0)
    c.ld    a0, 0xF8(s0)
    C_OFF
    li      t1, 0x0102030405060708
    CHECK   a2, t1, 40            # C.LD uimm=0x00
    li      t1, 0x1112131415161718
    CHECK   a3, t1, 41            # C.LD uimm=0x38
    li      t1, 0x2122232425262728
    CHECK   a4, t1, 42            # C.LD uimm=0x40
    li      t1, 0x3132333435363738
    CHECK   a5, t1, 43            # C.LD uimm=0x88
    li      t1, 0x4142434445464748
    CHECK   a0, t1, 44            # C.LD uimm=0xF8

    li      s1, DATA3
    C_ON
    c.sd    a2, 0x00(s1)
    c.sd    a3, 0x38(s1)
    c.sd    a4, 0x40(s1)
    c.sd    a5, 0x88(s1)
    c.sd    a0, 0xF8(s1)
    C_OFF
    ld      t1, 0x00(s1)
    CHECK   a2, t1, 45            # C.SD uimm=0x00
    ld      t1, 0x38(s1)
    CHECK   a3, t1, 46            # C.SD uimm=0x38
    ld      t1, 0x40(s1)
    CHECK   a4, t1, 47            # C.SD uimm=0x40
    ld      t1, 0x88(s1)
    CHECK   a5, t1, 48            # C.SD uimm=0x88
    ld      t1, 0xF8(s1)
    CHECK   a0, t1, 49            # C.SD uimm=0xF8

#=============================================================================
# A. Quadrant 0：C.ADDI4SPN / C.LW / C.LD / C.SW / C.SD
#=============================================================================
    li      s0, DATA              # s0 = x8：rs1'/rs2' 只能用 x8..x15
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)
    li      t0, 0xdeadbeef
    sw      t0, 8(s0)

    C_ON
    c.addi4spn a0, sp, 64         # a0 = sp + 64
    C_OFF
    addi    a1, sp, 64
    CHECK   a0, a1, 1             # C.ADDI4SPN

    C_ON
    c.lw    a2, 8(s0)             # C.LW：0xdeadbeef 符号扩展
    C_OFF
    lw      a3, 8(s0)
    CHECK   a2, a3, 2

    C_ON
    c.ld    a4, 0(s0)             # C.LD
    C_OFF
    ld      a5, 0(s0)
    CHECK   a4, a5, 3

    C_ON
    c.sw    a2, 16(s0)            # C.SW（写回验证）
    c.sd    a4, 24(s0)            # C.SD
    C_OFF
    lw      a0, 16(s0)
    CHECK   a0, a2, 4
    ld      a1, 24(s0)
    CHECK   a1, a4, 5

#=============================================================================
# B. Quadrant 1：立即数族（C.LI / C.LUI / C.ADDI / C.ADDIW / C.ADDI16SP）
#=============================================================================
    C_ON
    c.li    a0, -5
    C_OFF
    addi    a1, zero, -5
    CHECK   a0, a1, 6             # C.LI

    C_ON
    c.lui   a0, 0x10
    C_OFF
    lui     a1, 0x10
    CHECK   a0, a1, 7             # C.LUI

    li      a0, -6
    mv      a1, a0
    C_ON
    c.addi  a0, 7
    C_OFF
    addi    a1, a1, 7
    CHECK   a0, a1, 8             # C.ADDI

    li      a0, 0x7fffffff
    mv      a1, a0
    C_ON
    c.addiw a0, 1                 # RV64：32 bit 结果符号扩展到 64 bit
    C_OFF
    addiw   a1, a1, 1
    CHECK   a0, a1, 9             # C.ADDIW

    mv      s1, sp
    C_ON
    c.addi16sp sp, -64
    C_OFF
    addi    a0, s1, -64
    CHECK   sp, a0, 10            # C.ADDI16SP
    C_ON
    c.addi16sp sp, 64
    C_OFF
    CHECK   sp, s1, 11

    C_ON
    c.nop                         # C.NOP
    C_OFF
    CHECK   sp, s1, 12

#=============================================================================
# C. Quadrant 1：移位/逻辑族（C.SRLI / C.SRAI / C.ANDI / C.SUB / C.XOR /
#    C.OR / C.AND / C.SUBW / C.ADDW）—— 操作数只能用 x8..x15
#=============================================================================
    li      s1, -256
    mv      a1, s1
    C_ON
    c.srli  s1, 4
    C_OFF
    srli    a1, a1, 4
    CHECK   s1, a1, 13            # C.SRLI

    li      s1, -256
    mv      a1, s1
    C_ON
    c.srai  s1, 4
    C_OFF
    srai    a1, a1, 4
    CHECK   s1, a1, 14            # C.SRAI

    li      s1, 0x12345678
    mv      a1, s1
    C_ON
    c.andi  s1, 0x1f
    C_OFF
    andi    a1, a1, 0x1f
    CHECK   s1, a1, 15            # C.ANDI

    li      a2, 0x0f0f0f0f
    li      a3, 0x00110011
    mv      s1, a2
    C_ON
    c.sub   s1, a3
    C_OFF
    sub     a2, a2, a3
    CHECK   s1, a2, 16            # C.SUB

    li      a2, 0x0f0f0f0f
    li      a3, 0x00ff00ff
    mv      s1, a2
    C_ON
    c.xor   s1, a3
    C_OFF
    xor     a2, a2, a3
    CHECK   s1, a2, 17            # C.XOR

    li      a2, 0x0f0f0f0f
    li      a3, 0x00ff00ff
    mv      s1, a2
    C_ON
    c.or    s1, a3
    C_OFF
    or      a2, a2, a3
    CHECK   s1, a2, 18            # C.OR

    li      a2, 0x0f0f0f0f
    li      a3, 0x00ff00ff
    mv      s1, a2
    C_ON
    c.and   s1, a3
    C_OFF
    and     a2, a2, a3
    CHECK   s1, a2, 19            # C.AND

    li      a2, 0x7fffffff
    li      a3, 0x00000001
    mv      s1, a2
    C_ON
    c.subw  s1, a3                # RV64：32 bit 结果符号扩展
    C_OFF
    subw    a2, a2, a3
    CHECK   s1, a2, 20            # C.SUBW

    li      a2, 0x7fffffff
    li      a3, 0x00000001
    mv      s1, a2
    C_ON
    c.addw  s1, a3
    C_OFF
    addw    a2, a2, a3
    CHECK   s1, a2, 21            # C.ADDW

#=============================================================================
# D. Quadrant 2：C.SLLI / C.LWSP / C.LDSP / C.SWSP / C.SDSP / C.MV / C.ADD
#=============================================================================
    li      a0, 1
    mv      a1, a0
    C_ON
    c.slli  a0, 40
    C_OFF
    slli    a1, a1, 40
    CHECK   a0, a1, 22            # C.SLLI

    li      t0, 0x0123456789abcdef
    C_ON
    c.sdsp  t0, 8(sp)             # C.SDSP
    c.ldsp  a0, 8(sp)             # C.LDSP
    C_OFF
    CHECK   a0, t0, 23

    li      t0, 0x0badcafe
    C_ON
    c.swsp  t0, 4(sp)             # C.SWSP
    c.lwsp  a1, 4(sp)             # C.LWSP
    C_OFF
    li      a2, 0x0badcafe
    CHECK   a1, a2, 24

    li      a0, 0x1111
    C_ON
    c.mv    a1, a0                # C.MV
    C_OFF
    CHECK   a1, a0, 25

    li      a0, 0x2222
    li      a2, 0x1111
    C_ON
    c.add   a2, a0                # C.ADD
    C_OFF
    li      a3, 0x3333
    CHECK   a2, a3, 26

#=============================================================================
# E. 控制流：C.J / C.BEQZ / C.BNEZ / C.JR / C.JALR（含 IALIGN=16 的 bit0 屏蔽）
#=============================================================================
    li      a0, 0
    C_ON
    c.j     1f
    C_OFF
    addi    a0, a0, 100           # 不应执行
1:
    addi    a0, a0, 1
    li      a1, 0
    C_ON
    c.beqz  a0, 2f                # a0 != 0 → 不跳
    C_OFF
    addi    a0, a0, 2
2:
    C_ON
    c.beqz  a1, 3f                # a1 == 0 → 跳
    C_OFF
    addi    a0, a0, 100           # 不应执行
3:
    C_ON
    c.bnez  a1, 4f                # a1 == 0 → 不跳
    C_OFF
    addi    a0, a0, 4
4:
    C_ON
    c.bnez  a0, 5f                # a0 != 0 → 跳
    C_OFF
    addi    a0, a0, 100           # 不应执行
5:
    li      a1, 7
    CHECK   a0, a1, 27            # C.J / C.BEQZ / C.BNEZ 控制流

    # C.JALR：链接地址 = PC+2；子程序用 C.JR 返回
    li      a6, 0
    la      a4, jalr_sub
    la      a5, 6f
    C_ON
    c.jalr  a4
    C_OFF
6:
    CHECK   ra, a5, 28            # C.JALR 的链接地址（PC+2）
    li      a1, 1
    CHECK   a6, a1, 29            # 子程序确实执行过

    # IALIGN=16：c.jalr 的目标 bit0 被屏蔽（不产生 cause 0）
    li      a7, 0
    la      a4, even_target
    ori     a4, a4, 1             # 奇地址
    C_ON
    c.jalr  a4
    C_OFF
7:
    li      a1, 1
    CHECK   a7, a1, 30            # 落在偶数地址并返回

    # C.EBREAK（cause 3）：handler 记录 mcause 并按 2 字节跳过
    C_ON
    c.ebreak
    C_OFF
    li      a1, 3
    CHECK   t5, a1, 31

#=============================================================================
# F. 取指边界：32 位指令跨 8B / 跨 16B 块，及块尾 16 位指令
#    build.sh 用 nm 断言这些标签的地址偏移（x8c&7=6、x16c&15=14 …）
#=============================================================================
    .balign 8
    C_ON
    c.nop
    c.nop
    c.nop
    C_OFF
x8c:                              # (addr & 7) == 6：32 位指令跨 8B 边界
    lui     s5, 0x12345
    addi    s5, s5, 0x678
    li      a0, 0x12345678
    CHECK   s5, a0, 32

    .balign 16
    C_ON
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    C_OFF
x16c:                             # (addr & 15) == 14：32 位指令跨 16B 块（续取）
    lui     s6, 0x7654                # 选正数常量：lui 的位 19=0，不触发符号扩展
    addi    s6, s6, 0x321
    li      a0, 0x7654321
    CHECK   s6, a0, 33

    .balign 16
    C_ON
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    c.nop
    C_OFF
x16t:                             # (addr & 15) == 14：16 位指令在块尾（不跨块）
    C_ON
    c.li    a3, 20
    C_OFF
    li      a1, 20
    CHECK   a3, a1, 34

    .balign 16
    C_ON
    c.nop
    c.nop
    c.nop
    C_OFF
x16o6:                            # (addr & 15) == 6：跨 8B 但不跨 16B
    lui     s4, 0x5555
    li      a0, 0x5555000
    CHECK   s4, a0, 35

#=============================================================================
# G. 16/32 位混合流（顺序执行累积值）
#=============================================================================
    li      a0, 0
    C_ON
    c.addi  a0, 1
    C_OFF
    addi    a0, a0, 10
    C_ON
    c.addi  a0, 2
    C_OFF
    addi    a0, a0, 20
    C_ON
    c.addi  a0, 3
    C_OFF
    slli    a1, a0, 1
    C_ON
    c.addi  a1, 4
    C_OFF
    addi    a1, a1, 40
    li      a2, 116               # ((1+10+2+20+3)*2 + 4 + 40) = 116
    CHECK   a1, a2, 36

#=============================================================================
# H. 负向：保留/不支持编码 → 非法指令（cause 2，mtval = 原始编码）
#    ISS 侧同样判非法（models/iss/internal/isa/compressed.go），两侧逐条一致。
#=============================================================================
    NEG16   0x0000                # C.ADDI4SPN nzuimm=0
    # 注：C.FLD(0x2000)/C.FSD(0xa000)/C.FSDSP(0xa002) 自 A-17b（D 已实现）起
    #     不再是保留编码，改由 m2_fp_d 做正向覆盖；这里只留仍保留的 C.FLDSP rd=0。
    NEG16   0x9000                # Q0 funct3=100 [12:10]=1xx（Zcmp/保留；Zcb 下 0x8000=C.LBU 合法）
    NEG16   0x2001                # C.ADDIW rd=0
    NEG16   0x6101                # C.ADDI16SP nzimm=0
    NEG16   0x6281                # C.LUI imm=0
    NEG16   0x9c79                # q1 C.MISC-ALU [12]=1 [6:5]=11 [4:2]=110（Zcb 一元保留）
    NEG16   0x9c7d                # q1 C.MISC-ALU [12]=1 [6:5]=11 [4:2]=111（Zcb 一元保留）
    # C.FLDSP 的 rd 是 fregidx（SAIL `C_FLDSP : fregidx`，无 `rd != zreg`；
    # 对照 `C_LWSP` 的 `when rd != zreg`）⇒ **f0 合法**，0x2002 不再是保留编码
    # （R3S1 §17.5.13；厂商 sleep 例的 ELF 里 binutils 生成 72 处 `c.fldsp rd=0`）。
    # 保留编码改测 C.LUI rd=0（RTL `decode_pkg` 的 `rd==0 → r.ok=0`，ISS 同判），
    # 等长 2 B ⇒ 布局/`build.sh` 断言/signature 与负向计数（11）全不变。
    NEG16   0x6001                # C.LUI rd=0（保留）
    NEG16   0x8002                # C.JR rs1=0
    NEG16   0x4002                # C.LWSP rd=0
    NEG16   0x6002                # C.LDSP rd=0
    li      a1, 11
    CHECK   s8, a1, 37            # 11 条负向用例全部命中

#=============================================================================
# 结果 → signature（16 字）
#=============================================================================
    sd      a2,    0(tp)          # w0 : 混合流累积值
    sd      s8,    8(tp)          # w1 : 负向用例计数（=14）
    sd      s5,   16(tp)          # w2 : 跨 8B 的 lui+addi 结果
    sd      s6,   24(tp)          # w3 : 跨 16B 的 lui+addi 结果
    sd      s4,   32(tp)          # w4 : 跨 8B（16B 块内偏移 6）结果
    sd      a0,   40(tp)          # w5 : 混合流中间值
    sd      a4,   48(tp)          # w6 : c.jalr 的子程序入口地址
    sd      a5,   56(tp)          # w7 : c.jalr 的链接地址
    sd      ra,   64(tp)          # w8 : c.jr 返回后的 ra
    sd      sp,   72(tp)          # w9 : c.addi16sp 往返后的 sp
    sd      s1,   80(tp)          # w10: 最后一次 ALU 结果（c.addw）
    sd      a1,   88(tp)          # w11: 最后一条 CHECK 的期望值
    sd      a3,   96(tp)          # w12: 块尾 16 位 c.li 的结果（=20）
    sd      a6,  104(tp)          # w13: c.jalr 子程序执行标记
    sd      a7,  112(tp)          # w14: 奇地址 c.jalr 的目标标记
    sd      t6,  120(tp)          # w15: 最后一条非法指令的 mepc（确定性）

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b

# 失败：(1<<16) | 检查号（harness 的 FAILCODE 上报，便于定位）
fail:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s7
    sd      t1, 0(t0)
8:  j       8b

# ---------------------------------------------------------------------------
# 子程序：c.jalr 目标（置 a6 标记后 c.jr 返回）
# ---------------------------------------------------------------------------
jalr_sub:
    li      a6, 1
    C_ON
    c.jr    ra
    C_OFF

even_target:
    li      a7, 1
    C_ON
    c.jr    ra
    C_OFF

# ---------------------------------------------------------------------------
# trap handler：记录 mcause/mepc/mtval，按 mepc 处指令长度（16/32）跳过。
# 结果经 t5/t4/t6/t3 返回主流程（定向用例约定，不保存 GPR）。
# ---------------------------------------------------------------------------
    # 注：本工具链的 `.balign` 在代码段不可靠（实测按 N-4 字节填充），
    # 因此 mtvec 指向的入口用**独立段** + link.ld 的 ALIGN(4) 对齐；
    # 其原因与「ISS 把 mtvec[1] 清零」的口径差异见 README「已知差异」。
    .section .trap, "ax"
    .globl trap_handler
trap_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    csrr    t3, mstatus
    lhu     s10, 0(t6)            # 故障指令的首个半字
    andi    s10, s10, 3
    li      s9, 3
    bne     s10, s9, 1f
    addi    s11, t6, 4            # 32 位指令：+4
    j       2f
1:
    addi    s11, t6, 2            # 16 位压缩指令：+2
2:
    csrw    mepc, s11
    mret
