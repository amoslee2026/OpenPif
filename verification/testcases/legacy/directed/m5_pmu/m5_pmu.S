# =============================================================================
# m5_pmu.S —— 手册 ch15 PMU（PDF p159–p171）CSR 面定向用例
#
# 判据：signature（0x80002000 起，16 × 64 bit = 128 B，与 harness 的
#       --sig-size 默认值一致）由 ISS 生成 golden（expected.txt），RTL 逐字比对。
#
# **只取 RTL 与 ISS 语义一致的观测点**：ISS 把 PMU 控制面登记为哑寄存器
# （写什么读什么、计数器不自增、不按 SCE/mcounterwen 报非法），因此本用例
#   ①只写定义位（WARL 掩码之外的位不碰）；
#   ②全程序保持 `mcountinhibit = 0xFFFF_FFFD`（所有计数器禁止计数），
#     使 mhpmcounter 的值只由软件写决定（ISS 不自增，RTL 也不加一）；
#   ③不制造真实溢出（ISS 不置 OF）；
#   ④不碰 S 视图（0x5C8–0x5CB / 0x5E0–0x5FF）：ISS 侧是哑寄存器且没有
#     SCE/mcounterwen 门控，语义必然分歧 —— 那部分由单元 TB 覆盖
#     （verification/tb/unit/tb_openpif_pmu.sv 的 T7/T8）。
#
# 为了在 16 个槽位里覆盖 30+ 个观测点，w12–w14 用「自校验累加器」：
# 程序内对若干 CSR 读回值与期望值做 xor 并 OR 累加，**全对时为 0**。
# 任何一处语义不同都会让该字非 0 → signature MISMATCH（与直接回读等价）。
#
# signature 语义（64 bit，小端拆两条 32 bit 行写入 expected.txt）：
#   w0  = mcountinhibit 复位值（期望 0）
#   w1  = mcountinhibit 写全 1 后读回（0xFFFF_FFFD，bit1 保留 → 表 15.2）
#   w2  = mcounterwen 写 0xFFFF_FFFD 后读回（表 15.4）
#   w3  = mhpmcr 写 TS|SCE 后读回（0xC000_0000_0000_0000 → 表 15.3）
#   w4  = mhpmcounter3 写 0x0123_4567_89AB_CDEF 后读回（MRW，表 15.10）
#   w5  = mhpmcounter31 写 0xDEAD_BEEF_CAFE_F00D 后读回
#   w6  = mhpmevent3 写 0xF000_0000_0000_0001 后读回（OF|MINH|SINH|UINH+事件号）
#   w7  = mhpmsr 写 0x8000_1234 后读回（表 15.13）
#   w8  = mhpmer 写 0x8000_5678 后读回
#   w9  = stimecmp 写 0x500 后读回（menvcfg.STCE=1，§15.3.8）
#   w10 = hpmcounter3（0xC03）读 → 等于 mhpmcounter3
#   w11 = scountovf（mcounteren 全 1、无溢出 → 0，§15.3.9）
#   w12 = accA：mcountinhibit 写 0x18 读回 / mhpmevent4 / mhpmevent18 /
#         mhpmevent31 / mhpmcounter18 的五处 xor-OR（期望 0）
#   w13 = accB：hpmcounter31 / hpmcounter18 / mcountinhibit 终值 /
#         mcounterwen 终值 / mhpmcr 复位值的 xor-OR（期望 0）
#   w14 = accC：stimecmp 高 32 位通路 / scountovf(mcounteren=0) 的 xor-OR（期望 0）
#   w15 = 0x0000_0000_F1F1_F1F1 收尾标记
#
# 退出协议：tohost = 1 → PASS。
#
# @spec-ref spec/ip/pmu.md（逐位表 + 页码；§7 与 ISS 的差异约束）
# @spec-ref R3S1 §15.3.2/§15.3.3/§15.3.4/§15.3.8/§15.3.9/§15.3.10/§15.4
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,      0x80002000
    .equ TOHOST,   0x80001000

    # CSR 号（表 4.3/4.4/4.5）
    .equ CSR_MENVCFG,        0x30A
    .equ CSR_MCOUNTEREN,     0x306
    .equ CSR_MCOUNTINHIBIT,  0x320
    .equ CSR_MCOUNTERWEN,    0x7C9
    .equ CSR_MHPMEVENT3,     0x323
    .equ CSR_MHPMEVENT4,     0x324
    .equ CSR_MHPMEVENT18,    0x332
    .equ CSR_MHPMEVENT31,    0x33F
    .equ CSR_MHPMCR,         0x7F0
    .equ CSR_MHPMSR,         0x7F1
    .equ CSR_MHPMER,         0x7F2
    .equ CSR_MHPMCOUNTER3,   0xB03
    .equ CSR_MHPMCOUNTER18,  0xB12
    .equ CSR_MHPMCOUNTER31,  0xB1F
    .equ CSR_HPMCOUNTER3,    0xC03
    .equ CSR_HPMCOUNTER18,   0xC12
    .equ CSR_HPMCOUNTER31,   0xC1F
    .equ CSR_SCOUNTOVF,      0xDA0
    .equ CSR_STIMECMP,       0x14D

    .equ C3_VAL,   0x0123456789ABCDEF
    .equ C18_VAL,  0x0FEDCBA987654321
    .equ C31_VAL,  0xDEADBEEFCAFEF00D

_start:
    li      tp, SIG
    li      t2, 0                       # accA
    li      t3, 0                       # accB
    li      t4, 0                       # accC

# --- w0：mcountinhibit 复位值 -------------------------------------------------
    csrr    t0, CSR_MCOUNTINHIBIT
    sd      t0, 0(tp)                   # w0

# --- w1：写全 1 → WARL 掩码（bit1 保留） --------------------------------------
    li      t0, -1
    csrw    CSR_MCOUNTINHIBIT, t0       # 全程保持「全部禁止计数」
    csrr    t0, CSR_MCOUNTINHIBIT
    sd      t0, 8(tp)                   # w1 = 0xFFFF_FFFD

# --- accA-1：写 0x18 读回；随后恢复全禁止 -----------------------------------
    li      t0, 0x18
    csrw    CSR_MCOUNTINHIBIT, t0
    csrr    t1, CSR_MCOUNTINHIBIT
    xor     t1, t1, t0
    or      t2, t2, t1
    li      t0, -1
    csrw    CSR_MCOUNTINHIBIT, t0

# --- w2：mcounterwen --------------------------------------------------------
    li      t0, 0xFFFFFFFD
    csrw    CSR_MCOUNTERWEN, t0
    csrr    t0, CSR_MCOUNTERWEN
    sd      t0, 16(tp)                  # w2

# --- accB-1：mhpmcr 复位值 --------------------------------------------------
    csrr    t0, CSR_MHPMCR
    xor     t1, t0, x0                  # 复位值应为 0
    or      t3, t3, t1

# --- w3：mhpmcr.TS|SCE ------------------------------------------------------
    li      t0, 0xC000000000000000
    csrw    CSR_MHPMCR, t0
    csrr    t0, CSR_MHPMCR
    sd      t0, 24(tp)                  # w3

# --- w4/w5：机器计数器（MRW；禁止计数 → 值只由软件写决定） -------------------
    li      t0, C3_VAL
    csrw    CSR_MHPMCOUNTER3, t0
    csrr    t0, CSR_MHPMCOUNTER3
    sd      t0, 32(tp)                  # w4
    li      t0, C31_VAL
    csrw    CSR_MHPMCOUNTER31, t0
    csrr    t0, CSR_MHPMCOUNTER31
    sd      t0, 40(tp)                  # w5

# --- accA-2：mhpmcounter18 + 事件选择寄存器 ---------------------------------
    li      t0, C18_VAL
    csrw    CSR_MHPMCOUNTER18, t0
    csrr    t1, CSR_MHPMCOUNTER18
    xor     t1, t1, t0
    or      t2, t2, t1

    li      t0, 2
    csrw    CSR_MHPMEVENT4, t0
    csrr    t1, CSR_MHPMEVENT4
    xor     t1, t1, t0
    or      t2, t2, t1

    li      t0, 0xF
    csrw    CSR_MHPMEVENT18, t0
    csrr    t1, CSR_MHPMEVENT18
    xor     t1, t1, t0
    or      t2, t2, t1

    li      t0, 0x2A
    csrw    CSR_MHPMEVENT31, t0
    csrr    t1, CSR_MHPMEVENT31
    xor     t1, t1, t0
    or      t2, t2, t1

# --- w6：mhpmevent3 四位控制字 + 事件号 --------------------------------------
    li      t0, 0xF000000000000001
    csrw    CSR_MHPMEVENT3, t0
    csrr    t0, CSR_MHPMEVENT3
    sd      t0, 48(tp)                  # w6
    li      t0, 1
    csrw    CSR_MHPMEVENT3, t0          # 清 OF（w11 的 scountovf 判据）

# --- w7/w8：触发寄存器 ------------------------------------------------------
    li      t0, 0x80001234
    csrw    CSR_MHPMSR, t0
    csrr    t0, CSR_MHPMSR
    sd      t0, 56(tp)                  # w7
    li      t0, 0x80005678
    csrw    CSR_MHPMER, t0
    csrr    t0, CSR_MHPMER
    sd      t0, 64(tp)                  # w8

# --- w9：stimecmp 低 32 位（STCE=1 且 mcounteren.TM=1） ----------------------
    li      t0, 0x8000000000000000
    csrw    CSR_MENVCFG, t0             # menvcfg.STCE = bit63（§15.3.8）
    li      t0, -1
    csrw    CSR_MCOUNTEREN, t0          # TM=1
    li      t0, 0x500
    csrw    CSR_STIMECMP, t0
    csrr    t0, CSR_STIMECMP
    sd      t0, 72(tp)                  # w9

# --- w10：U 视图 0xC03 在 M 态可读，等于 mhpmcounter3 -----------------------
    csrr    t0, CSR_HPMCOUNTER3
    sd      t0, 80(tp)                  # w10

# --- w11：scountovf（mcounteren 全 1、无溢出） ------------------------------
    csrr    t0, CSR_SCOUNTOVF
    sd      t0, 88(tp)                  # w11

# --- accC：stimecmp 高 32 位 + scountovf(mcounteren=0) ---------------------
    li      t0, 0x100000000
    csrw    CSR_STIMECMP, t0
    csrr    t1, CSR_STIMECMP
    xor     t1, t1, t0
    or      t4, t4, t1

    csrw    CSR_MCOUNTEREN, x0
    csrr    t1, CSR_SCOUNTOVF
    or      t4, t4, t1                  # 期望 0

# --- accB：U 视图 0xC1F/0xC12 + 终值 ---------------------------------------
    csrr    t1, CSR_HPMCOUNTER31
    li      t0, C31_VAL
    xor     t1, t1, t0
    or      t3, t3, t1

    csrr    t1, CSR_HPMCOUNTER18
    li      t0, C18_VAL
    xor     t1, t1, t0
    or      t3, t3, t1

    csrr    t1, CSR_MCOUNTINHIBIT
    li      t0, 0xFFFFFFFD              # 零扩展的 WARL 掩码值（bit1 = 0）
    xor     t1, t1, t0
    or      t3, t3, t1

    csrr    t1, CSR_MCOUNTERWEN
    li      t0, 0xFFFFFFFD
    xor     t1, t1, t0
    or      t3, t3, t1

    sd      t2, 96(tp)                  # w12 = accA（期望 0）
    sd      t3, 104(tp)                 # w13 = accB（期望 0）
    sd      t4, 112(tp)                 # w14 = accC（期望 0）

# --- w15：收尾标记 ---------------------------------------------------------
    li      t0, 0xF1F1F1F1
    sd      t0, 120(tp)                 # w15

    li      t0, 1
    li      t1, TOHOST
    sw      t0, 0(t1)
1:  j       1b
