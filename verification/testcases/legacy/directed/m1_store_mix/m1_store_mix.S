# =============================================================================
# m1_store_mix.S —— 「store 末尾 2 字节被重复写」定向最小复现
#
# 背景：RTL 跑内核 from-reset boot 时，__log_buf 里每条 log 记录的文本
#   「最后 2 个字节被写了两遍」（例：`...detecteded\n`、`...openpif,virtrt\n`、
#   `...hartid 0 0\n`）。形态指向 store 路径把某笔 2 字节 store 执行了两次
#   （store buffer 重放 / LSU 末拍重复 / 写回未去重），因此本用例逐条覆盖窄宽度
#   store、混合宽度重叠写、非对齐拆分写与 store→load 立即回读，并把每条缓冲区
#   的**全部 32 字节**（含 0xAA 护栏）与期望逐字节比对。
#
# 环境：M 态、无页表、单 hart、直连 RAM；hex 由 harness 直接装入（不走核的
#   store 路径），因此期望数据本身不受被测缺陷影响。复位桩在 0x8000_0000、
#   主体在 0x8000_3000、期望数组在 .data（0x8000_5000），均避开 signature/tohost 页。
#
# 激励（40 个 16B 对齐缓冲区，起点 0x8000_8000，步长 0x40，各 32 字节）：
#   #0..#5   sb 逐字节拷贝，长度 5/6/7/8/9/13
#   #6..#8   sh 半字拷贝，长度 4/6/8
#   #9..#12  sh/sw 拷贝 + 末尾 sb（长度 5/7/9）
#   #13,#14  sd + sh / sd + sw + sb（长度 10/13）
#   #15      sd/sh/sb/sw/sh/sd 混用重叠写同一缓冲区
#   #16,#17  printk 形态：8B/4B/2B(/1B) 拼字符串 + 末尾 '\n'
#   #18,#19  sb×8 / sh×4 连续紧凑循环
#   #20      sh 与 sb 交错
#   #21      每次 sb 后插 fence
#   #22      同一地址 sh 写两次，再 sb
#   #23      sh 落在 8B 边界的 6..7 与 14..15
#   #24..#31 非对齐 store（sh@1/7/15、sw@3/5、sd@1/7、sd@3+sb）——
#            mxstatus.MM=1（复位值）下由 LSU 拆成自然对齐分片
#   #32..#39 store 后**立即** load 回读（sb/sh/sw/sd 与非对齐/non-forwarding
#            组合，含 fence），回读值与写入值直接比较（w12/w13/w14 记录）
#
# 判据：任一缓冲区任一字节不符，或任一立即回读不符 → FAIL
#   （tohost = (1<<16)|2）；首个不符的缓冲区号/offset/expected/actual 写进
#   signature 供外部诊断。
#
# signature（0x80002000，32-bit 字；harness 结束时 dump，也可用
#   `--sig-base 0x80008000 --sig-size 0xA00` 直接看 RAM 原字节）：
#   w0 状态（1=PASS，0xBAD=FAIL）  w1 总不符字节数
#   w2 首个不符缓冲区号+1          w3 首个不符 offset+1
#   w4 首个不符 expected 字节      w5 首个不符 actual 字节
#   w7..#w11 分组不符计数          w12 立即回读不符次数
#   w13 首个回读不符缓冲区号+1     w14 首个回读不符 offset+1
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|2 → FAIL。
#
# 实测结论（2026-11-13）：
#   本用例在 RTL（Verilator, openpif_core）上 PASS（94449 拍，signature w0=1，
#   全 40 个缓冲区逐字节相符、8 笔立即回读相符），在 Go ISS 上同样 PASS。
#   ⇒ 窄宽度 / 非对齐拆分 / 混合重叠 / store→load 回读路径**均无「重复写」**。
#   针对 `__log_buf` 的「末尾 2 字节重复」另做了对照实验：把同一份内核镜像
#   在 QEMU 上启动并 dump 同一 PA（0x81c5ac00），前两条记录与 RTL **逐字节相同**
#   （含 `Booting Linux on hartid 0 0\n`、`... CST 202626`）——该形态是 printk
#   `printk_sprint()` 里 `memmove(text, text + prefix_len, text_len)`（剥掉
#   "\0016" 前缀、左移 2 字节）留下的**残留字节**，属软件正常行为，不是 store
#   缺陷。本用例保留为 store 路径的回归护栏。
# =============================================================================

    .section .text.start
    .globl _start
_start:
    j    real_start             # 复位桩：0x8000_0000 只放这条（见 link.ld）

    .section .text
real_start:

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ BUF_BASE, 0x80008000
    .equ NBUF,     40

    # ---------- 全部 40×32 字节填 0xAA 护栏（sd）----------
    li   s1, BUF_BASE
    li   t0, 0xAAAAAAAAAAAAAAAA
    li   t1, 0
1:  slli t2, t1, 6
    add  t3, s1, t2
    sd   t0, 0(t3)
    sd   t0, 8(t3)
    sd   t0, 16(t3)
    sd   t0, 24(t3)
    addi t1, t1, 1
    li   t2, NBUF
    bne  t1, t2, 1b

    li   s4, 0                  # 逐字节比对不符总数
    li   s5, 0                  # 首个比对不符已记录
    li   s6, 0                  # 立即回读不符次数
    li   s7, 0                  # 首个回读不符已记录

    # ================= 激励 =================
    # ---- buffer 0 ----
    li   a0, BUF_BASE + 0
    la   a1, alpha
    nop
    li   a2, 5
    call cp_sb
    # ---- buffer 1 ----
    li   a0, BUF_BASE + 64
    la   a1, alpha
    nop
    li   a2, 6
    call cp_sb
    # ---- buffer 2 ----
    li   a0, BUF_BASE + 128
    la   a1, alpha
    nop
    li   a2, 7
    call cp_sb
    # ---- buffer 3 ----
    li   a0, BUF_BASE + 192
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sb
    # ---- buffer 4 ----
    li   a0, BUF_BASE + 256
    la   a1, alpha
    nop
    li   a2, 9
    call cp_sb
    # ---- buffer 5 ----
    li   a0, BUF_BASE + 320
    la   a1, alpha
    nop
    li   a2, 13
    call cp_sb
    # ---- buffer 6 ----
    li   a0, BUF_BASE + 384
    la   a1, alpha
    nop
    li   a2, 4
    call cp_sh
    # ---- buffer 7 ----
    li   a0, BUF_BASE + 448
    la   a1, alpha
    nop
    li   a2, 6
    call cp_sh
    # ---- buffer 8 ----
    li   a0, BUF_BASE + 512
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sh
    # ---- buffer 9 ----
    li   a0, BUF_BASE + 576
    la   a1, alpha
    nop
    li   a2, 4
    call cp_sh
    li   a0, BUF_BASE + 576
    li   t5, 0x45
    sb   t5, 4(a0)
    # ---- buffer 10 ----
    li   a0, BUF_BASE + 640
    la   a1, alpha
    nop
    li   a2, 6
    call cp_sh
    li   a0, BUF_BASE + 640
    li   t5, 0x47
    sb   t5, 6(a0)
    # ---- buffer 11 ----
    li   a0, BUF_BASE + 704
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sw
    li   a0, BUF_BASE + 704
    li   t5, 0x49
    sb   t5, 8(a0)
    # ---- buffer 12 ----
    li   a0, BUF_BASE + 768
    la   a1, alpha
    nop
    li   a2, 12
    call cp_sw
    # ---- buffer 13 ----
    li   a0, BUF_BASE + 832
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sd
    li   a0, BUF_BASE + 832
    la   a1, alpha
    lhu  t5, 8(a1)
    sh   t5, 8(a0)
    # ---- buffer 14 ----
    li   a0, BUF_BASE + 896
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sd
    li   a0, BUF_BASE + 896
    la   a1, alpha
    lwu  t5, 8(a1)
    sw   t5, 8(a0)
    li   t5, 0x4d
    sb   t5, 12(a0)
    # ---- buffer 15 ----
    li   a0, BUF_BASE + 960
    la   a1, alpha
    ld   t5, 0(a1)
    sd   t5, 0(a0)
    li   t5, 0x5a5a
    sh   t5, 4(a0)
    li   t5, 0x58
    sb   t5, 6(a0)
    la   a1, alpha
    lwu  t5, 8(a1)
    sw   t5, 8(a0)
    lhu  t5, 12(a1)
    sh   t5, 12(a0)
    ld   t5, 14(a1)
    sd   t5, 16(a0)
    # ---- buffer 16 ----
    li   a0, BUF_BASE + 1024
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sd
    li   a0, BUF_BASE + 1024
    la   a1, alpha
    lwu  t5, 8(a1)
    sw   t5, 8(a0)
    lhu  t5, 12(a1)
    sh   t5, 12(a0)
    li   t5, 0x0a
    sb   t5, 14(a0)
    # ---- buffer 17 ----
    li   a0, BUF_BASE + 1088
    la   a1, alpha
    nop
    li   a2, 8
    call cp_sd
    li   a0, BUF_BASE + 1088
    la   a1, alpha
    lwu  t5, 8(a1)
    sw   t5, 8(a0)
    lhu  t5, 12(a1)
    sh   t5, 12(a0)
    li   t5, 0x4f
    sb   t5, 14(a0)
    li   t5, 0x0a
    sb   t5, 15(a0)
    # ---- buffer 18 ----
    li   a0, BUF_BASE + 1152
    la   a1, lower
    li   a2, 8
    call cp_sb
    # ---- buffer 19 ----
    li   a0, BUF_BASE + 1216
    la   a1, lower
    li   a2, 16
    call cp_sh
    # ---- buffer 20 ----
    li   a0, BUF_BASE + 1280
    la   a1, alpha
    lhu  t5, 4(a1)
    sh   t5, 4(a0)
    li   t5, 0x41
    sb   t5, 0(a0)
    li   t5, 0x42
    sb   t5, 1(a0)
    li   t5, 0x43
    sb   t5, 2(a0)
    li   t5, 0x44
    sb   t5, 3(a0)
    lhu  t5, 6(a1)
    sh   t5, 6(a0)
    li   t5, 0x49
    sb   t5, 8(a0)
    # ---- buffer 21 ----
    li   a0, BUF_BASE + 1344
    la   a1, alpha
    li   a2, 7
    call cp_sb_fence
    # ---- buffer 22 ----
    li   a0, BUF_BASE + 1408
    li   t5, 0x4241
    sh   t5, 0(a0)
    sh   t5, 0(a0)
    li   t5, 0x58
    sb   t5, 2(a0)
    # ---- buffer 23 ----
    li   a0, BUF_BASE + 1472
    la   a1, alpha
    lhu  t5, 0(a1)
    sh   t5, 0(a0)
    lhu  t5, 2(a1)
    sh   t5, 2(a0)
    lhu  t5, 4(a1)
    sh   t5, 6(a0)
    lhu  t5, 6(a1)
    sh   t5, 14(a0)
    # ---- buffer 24 ----
    li   a0, BUF_BASE + 1536
    la   a1, alpha
    nop
    lhu   t5, 0(a1)
    sh   t5, 1(a0)
    # ---- buffer 25 ----
    li   a0, BUF_BASE + 1600
    la   a1, alpha
    nop
    lhu   t5, 0(a1)
    sh   t5, 7(a0)
    # ---- buffer 26 ----
    li   a0, BUF_BASE + 1664
    la   a1, alpha
    nop
    lhu   t5, 0(a1)
    sh   t5, 15(a0)
    # ---- buffer 27 ----
    li   a0, BUF_BASE + 1728
    la   a1, alpha
    nop
    lwu   t5, 0(a1)
    sw   t5, 3(a0)
    # ---- buffer 28 ----
    li   a0, BUF_BASE + 1792
    la   a1, alpha
    nop
    lwu   t5, 0(a1)
    sw   t5, 5(a0)
    # ---- buffer 29 ----
    li   a0, BUF_BASE + 1856
    la   a1, alpha
    nop
    ld   t5, 0(a1)
    sd   t5, 1(a0)
    # ---- buffer 30 ----
    li   a0, BUF_BASE + 1920
    la   a1, alpha
    nop
    ld   t5, 0(a1)
    sd   t5, 7(a0)
    # ---- buffer 31 ----
    li   a0, BUF_BASE + 1984
    la   a1, alpha
    nop
    ld   t5, 0(a1)
    sd   t5, 3(a0)
    li   t5, 0x0a
    sb   t5, 11(a0)
    # ---- buffer 32 ----
    li   a0, BUF_BASE + 2048
    li   t5, 0x4241
    sh   t5, 0(a0)
    lhu  t6, 0(a0)
    li   a4, 33
    li   a5, 0
    call chk_rb
    li   t5, 0x4443
    sh   t5, 2(a0)
    lhu  t6, 2(a0)
    li   a4, 33
    li   a5, 2
    call chk_rb
    li   t5, 0x58
    sb   t5, 4(a0)
    lbu  t6, 4(a0)
    li   a4, 33
    li   a5, 4
    call chk_rb
    # ---- buffer 33 ----
    li   a0, BUF_BASE + 2112
    li   t5, 0x44434241
    sw   t5, 0(a0)
    lwu  t6, 0(a0)
    li   a4, 34
    li   a5, 0
    call chk_rb
    li   t5, 0x0a
    sb   t5, 4(a0)
    lbu  t6, 4(a0)
    li   a4, 34
    li   a5, 4
    call chk_rb
    # ---- buffer 34 ----
    li   a0, BUF_BASE + 2176
    li   t5, 0x4847464544434241
    sd   t5, 1(a0)
    ld   t6, 1(a0)
    li   a4, 35
    li   a5, 0
    call chk_rb
    # ---- buffer 35 ----
    li   a0, BUF_BASE + 2240
    li   t5, 0x41
    sb   t5, 0(a0)
    lbu  t6, 0(a0)
    li   a4, 36
    li   a5, 0
    call chk_rb
    li   t5, 0x4342
    sh   t5, 1(a0)
    lhu  t6, 1(a0)
    li   a4, 36
    li   a5, 1
    call chk_rb
    # ---- buffer 36 ----
    li   a0, BUF_BASE + 2304
    li   t5, 0x4241
    sh   t5, 7(a0)
    lhu  t6, 7(a0)
    li   a4, 37
    li   a5, 7
    call chk_rb
    # ---- buffer 37 ----
    li   a0, BUF_BASE + 2368
    li   t5, 0x4241
    sh   t5, 0(a0)
    li   t5, 0x4443
    sh   t5, 2(a0)
    ld   t6, 0(a0)
    li   t5, 0xAAAAAAAA44434241
    li   a4, 38
    li   a5, 0
    call chk_rb
    # ---- buffer 38 ----
    li   a0, BUF_BASE + 2432
    li   t5, 0x4241
    sh   t5, 4(a0)
    ld   t6, 0(a0)
    li   t5, 0xAAAA4241AAAAAAAA
    li   a4, 39
    li   a5, 4
    call chk_rb
    # ---- buffer 39 ----
    li   a0, BUF_BASE + 2496
    li   t5, 0x4241
    sh   t5, 6(a0)
    fence
    ld   t6, 0(a0)
    li   t5, 0x4241AAAAAAAAAAAA
    li   a4, 40
    li   a5, 6
    call chk_rb

    # ================= 逐字节比对 =================
    # buffer 0
    li   a0, BUF_BASE + 0
    la   a1, exp_0
    li   a2, 32
    li   a4, 1
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg0_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg0_0:
    # buffer 1
    li   a0, BUF_BASE + 64
    la   a1, exp_1
    li   a2, 32
    li   a4, 2
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg1_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg1_0:
    # buffer 2
    li   a0, BUF_BASE + 128
    la   a1, exp_2
    li   a2, 32
    li   a4, 3
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg2_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg2_0:
    # buffer 3
    li   a0, BUF_BASE + 192
    la   a1, exp_3
    li   a2, 32
    li   a4, 4
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg3_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg3_0:
    # buffer 4
    li   a0, BUF_BASE + 256
    la   a1, exp_4
    li   a2, 32
    li   a4, 5
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg4_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg4_0:
    # buffer 5
    li   a0, BUF_BASE + 320
    la   a1, exp_5
    li   a2, 32
    li   a4, 6
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg5_0
    li   t0, SIG_BASE
    lw   t1, 28(t0)
    add  t1, t1, a3
    sw   t1, 28(t0)
.Lg5_0:
    # buffer 6
    li   a0, BUF_BASE + 384
    la   a1, exp_6
    li   a2, 32
    li   a4, 7
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg6_1
    li   t0, SIG_BASE
    lw   t1, 32(t0)
    add  t1, t1, a3
    sw   t1, 32(t0)
.Lg6_1:
    # buffer 7
    li   a0, BUF_BASE + 448
    la   a1, exp_7
    li   a2, 32
    li   a4, 8
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg7_1
    li   t0, SIG_BASE
    lw   t1, 32(t0)
    add  t1, t1, a3
    sw   t1, 32(t0)
.Lg7_1:
    # buffer 8
    li   a0, BUF_BASE + 512
    la   a1, exp_8
    li   a2, 32
    li   a4, 9
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg8_1
    li   t0, SIG_BASE
    lw   t1, 32(t0)
    add  t1, t1, a3
    sw   t1, 32(t0)
.Lg8_1:
    # buffer 9
    li   a0, BUF_BASE + 576
    la   a1, exp_9
    li   a2, 32
    li   a4, 10
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg9_1
    li   t0, SIG_BASE
    lw   t1, 32(t0)
    add  t1, t1, a3
    sw   t1, 32(t0)
.Lg9_1:
    # buffer 10
    li   a0, BUF_BASE + 640
    la   a1, exp_10
    li   a2, 32
    li   a4, 11
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg10_1
    li   t0, SIG_BASE
    lw   t1, 32(t0)
    add  t1, t1, a3
    sw   t1, 32(t0)
.Lg10_1:
    # buffer 11
    li   a0, BUF_BASE + 704
    la   a1, exp_11
    li   a2, 32
    li   a4, 12
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg11_2
    li   t0, SIG_BASE
    lw   t1, 36(t0)
    add  t1, t1, a3
    sw   t1, 36(t0)
.Lg11_2:
    # buffer 12
    li   a0, BUF_BASE + 768
    la   a1, exp_12
    li   a2, 32
    li   a4, 13
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg12_2
    li   t0, SIG_BASE
    lw   t1, 36(t0)
    add  t1, t1, a3
    sw   t1, 36(t0)
.Lg12_2:
    # buffer 13
    li   a0, BUF_BASE + 832
    la   a1, exp_13
    li   a2, 32
    li   a4, 14
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg13_3
    li   t0, SIG_BASE
    lw   t1, 40(t0)
    add  t1, t1, a3
    sw   t1, 40(t0)
.Lg13_3:
    # buffer 14
    li   a0, BUF_BASE + 896
    la   a1, exp_14
    li   a2, 32
    li   a4, 15
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg14_3
    li   t0, SIG_BASE
    lw   t1, 40(t0)
    add  t1, t1, a3
    sw   t1, 40(t0)
.Lg14_3:
    # buffer 15
    li   a0, BUF_BASE + 960
    la   a1, exp_15
    li   a2, 32
    li   a4, 16
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg15_3
    li   t0, SIG_BASE
    lw   t1, 40(t0)
    add  t1, t1, a3
    sw   t1, 40(t0)
.Lg15_3:
    # buffer 16
    li   a0, BUF_BASE + 1024
    la   a1, exp_16
    li   a2, 32
    li   a4, 17
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg16_3
    li   t0, SIG_BASE
    lw   t1, 40(t0)
    add  t1, t1, a3
    sw   t1, 40(t0)
.Lg16_3:
    # buffer 17
    li   a0, BUF_BASE + 1088
    la   a1, exp_17
    li   a2, 32
    li   a4, 18
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg17_3
    li   t0, SIG_BASE
    lw   t1, 40(t0)
    add  t1, t1, a3
    sw   t1, 40(t0)
.Lg17_3:
    # buffer 18
    li   a0, BUF_BASE + 1152
    la   a1, exp_18
    li   a2, 32
    li   a4, 19
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg18_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg18_4:
    # buffer 19
    li   a0, BUF_BASE + 1216
    la   a1, exp_19
    li   a2, 32
    li   a4, 20
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg19_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg19_4:
    # buffer 20
    li   a0, BUF_BASE + 1280
    la   a1, exp_20
    li   a2, 32
    li   a4, 21
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg20_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg20_4:
    # buffer 21
    li   a0, BUF_BASE + 1344
    la   a1, exp_21
    li   a2, 32
    li   a4, 22
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg21_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg21_4:
    # buffer 22
    li   a0, BUF_BASE + 1408
    la   a1, exp_22
    li   a2, 32
    li   a4, 23
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg22_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg22_4:
    # buffer 23
    li   a0, BUF_BASE + 1472
    la   a1, exp_23
    li   a2, 32
    li   a4, 24
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg23_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg23_4:
    # buffer 24
    li   a0, BUF_BASE + 1536
    la   a1, exp_24
    li   a2, 32
    li   a4, 25
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg24_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg24_4:
    # buffer 25
    li   a0, BUF_BASE + 1600
    la   a1, exp_25
    li   a2, 32
    li   a4, 26
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg25_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg25_4:
    # buffer 26
    li   a0, BUF_BASE + 1664
    la   a1, exp_26
    li   a2, 32
    li   a4, 27
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg26_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg26_4:
    # buffer 27
    li   a0, BUF_BASE + 1728
    la   a1, exp_27
    li   a2, 32
    li   a4, 28
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg27_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg27_4:
    # buffer 28
    li   a0, BUF_BASE + 1792
    la   a1, exp_28
    li   a2, 32
    li   a4, 29
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg28_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg28_4:
    # buffer 29
    li   a0, BUF_BASE + 1856
    la   a1, exp_29
    li   a2, 32
    li   a4, 30
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg29_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg29_4:
    # buffer 30
    li   a0, BUF_BASE + 1920
    la   a1, exp_30
    li   a2, 32
    li   a4, 31
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg30_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg30_4:
    # buffer 31
    li   a0, BUF_BASE + 1984
    la   a1, exp_31
    li   a2, 32
    li   a4, 32
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg31_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg31_4:
    # buffer 32
    li   a0, BUF_BASE + 2048
    la   a1, exp_32
    li   a2, 32
    li   a4, 33
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg32_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg32_4:
    # buffer 33
    li   a0, BUF_BASE + 2112
    la   a1, exp_33
    li   a2, 32
    li   a4, 34
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg33_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg33_4:
    # buffer 34
    li   a0, BUF_BASE + 2176
    la   a1, exp_34
    li   a2, 32
    li   a4, 35
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg34_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg34_4:
    # buffer 35
    li   a0, BUF_BASE + 2240
    la   a1, exp_35
    li   a2, 32
    li   a4, 36
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg35_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg35_4:
    # buffer 36
    li   a0, BUF_BASE + 2304
    la   a1, exp_36
    li   a2, 32
    li   a4, 37
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg36_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg36_4:
    # buffer 37
    li   a0, BUF_BASE + 2368
    la   a1, exp_37
    li   a2, 32
    li   a4, 38
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg37_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg37_4:
    # buffer 38
    li   a0, BUF_BASE + 2432
    la   a1, exp_38
    li   a2, 32
    li   a4, 39
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg38_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg38_4:
    # buffer 39
    li   a0, BUF_BASE + 2496
    la   a1, exp_39
    li   a2, 32
    li   a4, 40
    call cmp32
    add  s4, s4, a3
    beqz a3, .Lg39_4
    li   t0, SIG_BASE
    lw   t1, 44(t0)
    add  t1, t1, a3
    sw   t1, 44(t0)
.Lg39_4:

    # ================= 结论 =================
    li   t0, SIG_BASE
    sw   s4, 4(t0)
    sw   s6, 48(t0)
    bnez s4, fail
    bnez s6, fail
    li   t1, 1
    sw   t1, 0(t0)
    li   t0, TOHOST
    li   t1, 1
    sd   t1, 0(t0)
1:  j    1b

fail:
    li   t1, 0xBAD
    sw   t1, 0(t0)
    li   t0, TOHOST
    li   t1, (1 << 16) | 2
    sd   t1, 0(t0)
2:  j    2b


# ---------- 拷贝/比较子程序 ----------
# cp_sb: a0=dst a1=src a2=len（逐字节）
cp_sb:
    beqz a2, 2f
1:  lbu  t5, 0(a1)
    sb   t5, 0(a0)
    addi a0, a0, 1
    addi a1, a1, 1
    addi a2, a2, -1
    bnez a2, 1b
2:  ret

# cp_sb_fence: 同 cp_sb，但每笔 sb 后一条 fence
cp_sb_fence:
    beqz a2, 2f
1:  lbu  t5, 0(a1)
    sb   t5, 0(a0)
    fence
    addi a0, a0, 1
    addi a1, a1, 1
    addi a2, a2, -1
    bnez a2, 1b
2:  ret

# cp_sh: 半字拷贝（len 为偶数）
cp_sh:
1:  lhu  t5, 0(a1)
    sh   t5, 0(a0)
    addi a0, a0, 2
    addi a1, a1, 2
    addi a2, a2, -2
    bnez a2, 1b
    ret

# cp_sw: 字拷贝（len 为 4 的倍数）
cp_sw:
1:  lwu  t5, 0(a1)
    sw   t5, 0(a0)
    addi a0, a0, 4
    addi a1, a1, 4
    addi a2, a2, -4
    bnez a2, 1b
    ret

# cp_sd: 双字拷贝（len 为 8 的倍数）
cp_sd:
1:  ld   t5, 0(a1)
    sd   t5, 0(a0)
    addi a0, a0, 8
    addi a1, a1, 8
    addi a2, a2, -8
    bnez a2, 1b
    ret

# cmp32: a0=buf a1=exp a2=32 a4=bufid+1 → a3=不符字节数；记录首个不符到 signature
cmp32:
    li   a3, 0
    li   t0, 0
1:  add  t1, a0, t0
    lbu  t2, 0(t1)              # actual
    add  t3, a1, t0
    lbu  t4, 0(t3)              # expected
    beq  t2, t4, 3f
    addi a3, a3, 1
    bnez s5, 3f
    li   s5, 1
    li   t5, SIG_BASE
    sw   a4, 8(t5)
    addi t6, t0, 1
    sw   t6, 12(t5)
    sw   t4, 16(t5)
    sw   t2, 20(t5)
3:  addi t0, t0, 1
    li   t6, 32
    blt  t0, t6, 1b
    ret

# chk_rb: t5=写入值 t6=立即回读值 a4=bufid+1 a5=offset
chk_rb:
    beq  t5, t6, 1f
    addi s6, s6, 1
    bnez s7, 1f
    li   s7, 1
    li   t0, SIG_BASE
    sw   a4, 52(t0)
    addi t1, a5, 1
    sw   t1, 56(t0)
1:  ret


    .section .data
    .balign 8
alpha:  .ascii "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
lower:  .ascii "abcdefghijklmnop"

    .balign 8
exp_0:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDE..........................."
    .balign 8
exp_1:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEF.........................."
    .balign 8
exp_2:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFG........................."
    .balign 8
exp_3:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGH........................"
    .balign 8
exp_4:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHI......................."
    .balign 8
exp_5:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJKLM..................."
    .balign 8
exp_6:
    .byte 0x41, 0x42, 0x43, 0x44, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCD............................"
    .balign 8
exp_7:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEF.........................."
    .balign 8
exp_8:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGH........................"
    .balign 8
exp_9:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDE..........................."
    .balign 8
exp_10:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFG........................."
    .balign 8
exp_11:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHI......................."
    .balign 8
exp_12:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJKL...................."
    .balign 8
exp_13:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJ......................"
    .balign 8
exp_14:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJKLM..................."
    .balign 8
exp_15:
    .byte 0x41, 0x42, 0x43, 0x44, 0x5a, 0x5a, 0x58, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0xaa, 0xaa
    .byte 0x4f, 0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDZZXHIJKLMN..OPQRSTUV........"
    .balign 8
exp_16:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x0a, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJKLMN.................."
    .balign 8
exp_17:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x0a
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHIJKLMNO................."
    .balign 8
exp_18:
    .byte 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "abcdefgh........................"
    .balign 8
exp_19:
    .byte 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68
    .byte 0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "abcdefghijklmnop................"
    .balign 8
exp_20:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    .byte 0x49, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFGHI......................."
    .balign 8
exp_21:
    .byte 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDEFG........................."
    .balign 8
exp_22:
    .byte 0x41, 0x42, 0x58, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABX............................."
    .balign 8
exp_23:
    .byte 0x41, 0x42, 0x43, 0x44, 0xaa, 0xaa, 0x45, 0x46
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x47, 0x48
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCD..EF......GH................"
    .balign 8
exp_24:
    .byte 0xaa, 0x41, 0x42, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".AB............................."
    .balign 8
exp_25:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41
    .byte 0x42, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".......AB......................."
    .balign 8
exp_26:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41
    .byte 0x42, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "...............AB..............."
    .balign 8
exp_27:
    .byte 0xaa, 0xaa, 0xaa, 0x41, 0x42, 0x43, 0x44, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "...ABCD........................."
    .balign 8
exp_28:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41, 0x42, 0x43
    .byte 0x44, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".....ABCD......................."
    .balign 8
exp_29:
    .byte 0xaa, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47
    .byte 0x48, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".ABCDEFGH......................."
    .balign 8
exp_30:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41
    .byte 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".......ABCDEFGH................."
    .balign 8
exp_31:
    .byte 0xaa, 0xaa, 0xaa, 0x41, 0x42, 0x43, 0x44, 0x45
    .byte 0x46, 0x47, 0x48, 0x0a, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "...ABCDEFGH....................."
    .balign 8
exp_32:
    .byte 0x41, 0x42, 0x43, 0x44, 0x58, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCDX..........................."
    .balign 8
exp_33:
    .byte 0x41, 0x42, 0x43, 0x44, 0x0a, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCD............................"
    .balign 8
exp_34:
    .byte 0xaa, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47
    .byte 0x48, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".ABCDEFGH......................."
    .balign 8
exp_35:
    .byte 0x41, 0x42, 0x43, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABC............................."
    .balign 8
exp_36:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41
    .byte 0x42, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # ".......AB......................."
    .balign 8
exp_37:
    .byte 0x41, 0x42, 0x43, 0x44, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "ABCD............................"
    .balign 8
exp_38:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0x41, 0x42, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "....AB.........................."
    .balign 8
exp_39:
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0x41, 0x42
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    .byte 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa
    # "......AB........................"
