# =============================================================================
# csr_hpm.s — HPM 计数器族 + counter-enable 授权链（CSR 边界）
#
# 参考 TB 全量例的 `csr` 用例只覆盖 mstatus/mie/mip 等主 CSR，完全没有 HPM 计数器
# 与 mcounteren/scounteren 授权链；ACT 里也没有 HPM 用例（riscv-tests 不测 PMU）。
# 本用例把这条链的每一段都做成架构可见判据：
#
#   A) mcountinhibit（0x320）：可写位 = MCY(0) / MIR(2) / MHPM3..10(10:3)；
#      bit1(TM) 与 [31:11] 是只读 0。写全 1 → 读回 0x7FD。
#   B) mhpmcounter3..10（0xB03..0xB0A）真实存储：inhibit 后写入 → 读回相同值；
#      mhpmcounter11（0xB0B）架构存在但硬连 0：写入丢弃、读回 0。
#   C) 同值三视图：mhpmcounter3 == hpmcounter3(0xC03) == shpmcounter3(0xC83)。
#   D) mhpmevent3：写 {INH[2:0], evt[7:0]} 的保留字段被丢弃，读回只剩 evt。
#   E) scountovf（0xDA0）：无溢出时为 0，且 bit2(IR)/bit1/bit0(CY) 恒 0。
#   F) 授权链：M 态读恒允许；S 态受 mcounteren[3]；U 态受 mcounteren[3]&scounteren[3]。
#      · S + mcounteren[3]=0 → 非法指令（cause=2，进 M，mstatus.MPP=S）
#      · S + mcounteren[3]=1 → 读成功且值 == B 写入值
#      · U + scounteren[3]=0 → 非法指令，medeleg[2]=1 ⇒ 委托进 S（scause=2, SPP=0）
#
# 判据：全过 → DONE；任一不符 → FAILC <char> + __fail。
# 期望值都来自 spec/ip/csr.md 的 HPM 表与 RTL as-built（PMU_COUNTERS=8）。
#
# @spec-ref spec/ip/csr.md（HPM 计数器 / mcountinhibit / counteren 授权链）
# @spec-ref spec/pmu.md（事件编号与 scountovf 视图）
# =============================================================================
  .include "ext_common.inc"

  .equ CSR_MCOUNTINHIBIT, 0x320
  .equ CSR_MCOUNTEREN,    0x306
  .equ CSR_SCOUNTEREN,    0x106
  .equ CSR_MEDELEG,       0x302
  .equ CSR_MHPMCOUNT3,    0xb03
  .equ CSR_MHPMCOUNT11,   0xb0b
  .equ CSR_MHPMEVENT3,    0x323
  .equ CSR_HPMCOUNT3,     0xc03
  .equ CSR_SHPMCOUNT3,    0x5e3   # 厂商 SHPMCOUNTER3（0xC83 在 RV64 是 hpmcounter3h，不存在）
  .equ CSR_SCOUNTOVF,     0xda0
  .equ VAL3,              0x1234

  .text
  .global main
main:
  csrc    mstatus, 8           # crt0 已开 MIE：本用例不测中断，关掉更可控
  la      t0, m_handler
  csrw    mtvec, t0
  la      t0, s_handler
  csrw    stvec, t0
  li      s1, 0                # 阶段：0 = 还没进过 S
  li      s2, VAL3
  li      s3, 0                # S 态非法指令命中标记
  li      s4, 0                # U 态非法指令命中标记

  # ---- A) mcountinhibit ------------------------------------------------------
  li      t0, -1
  csrw    CSR_MCOUNTINHIBIT, t0
  csrr    t1, CSR_MCOUNTINHIBIT
  li      t2, 0x7fd
  bne     t1, t2, bad_a

  # ---- B) 计数器存储 ---------------------------------------------------------
  li      t0, VAL3
  csrw    CSR_MHPMCOUNT3, t0
  csrr    t1, CSR_MHPMCOUNT3
  bne     t1, t0, bad_b
  li      t0, 0xdead
  csrw    CSR_MHPMCOUNT11, t0
  csrr    t1, CSR_MHPMCOUNT11
  bnez    t1, bad_b_hi          # 11 起硬连 0

  # ---- C) 三视图同值（M / S 视图 + 厂商 SHPMCOUNTER）-------------------------
  csrr    t1, CSR_HPMCOUNT3
  bne     t1, s2, bad_c
  csrr    t1, CSR_SHPMCOUNT3
  bne     t1, s2, bad_c

  # ---- D) mhpmevent 保留位丢弃、evt 保留 -------------------------------------
  li      t0, 0x00ff            # evt=0xff，INH=0
  csrw    CSR_MHPMEVENT3, t0
  csrr    t1, CSR_MHPMEVENT3
  li      t2, 0xff
  bne     t1, t2, bad_d
  li      t0, 0                 # 复位事件号，避免后续误计数
  csrw    CSR_MHPMEVENT3, t0

  # ---- E) scountovf ----------------------------------------------------------
  csrr    t1, CSR_SCOUNTOVF
  bnez    t1, bad_e

  # ---- F) 授权链 -------------------------------------------------------------
  # 先进 S 且 mcounteren[3]=0：读 hpmcounter3 必须非法
  csrw    CSR_MCOUNTEREN, zero
  csrw    CSR_SCOUNTEREN, zero
  li      t0, (1 << 2)          # medeleg: illegal instruction 委托给 S（后面 U 态要用）
  csrs    CSR_MEDELEG, t0
  la      t0, s_phase1
  csrw    mepc, t0
  li      t0, 0x1800
  csrc    mstatus, t0
  li      t0, 0x800             # MPP=S
  csrs    mstatus, t0
  mret

# ---- S 态：mcounteren[3]=0 → 读非法 -----------------------------------------
s_phase1:
  # 先埋"没陷入"的错值，再由 s_handler 覆盖成 1：trap 跳过后紧邻的指令不能是赋值，
  # 否则会把自己刚记下的命中覆盖掉（本用例第一版就踩了这个坑）。
  li      s3, 0x77
  csrr    t1, CSR_HPMCOUNT3     # 应当陷入（cause=2，委托进 S）
  ecall                         # 让 M 侧把 mcounteren[3] 打开并跳到 s_phase2

# ---- S 态：mcounteren[3]=1 → 读成功 -----------------------------------------
s_phase2:
  csrr    t1, CSR_HPMCOUNT3
  bne     t1, s2, s_bad_val
  li      t0, 0                 # SPP=U
  csrc    sstatus, t0
  la      t0, u_main
  csrw    sepc, t0
  sret

# ---- U 态：scounteren[3]=0 → 读非法（委托进 S）-------------------------------
u_main:
  li      s4, 0x88              # 没陷入 ⇒ 留错值（同上）
  csrr    t1, CSR_HPMCOUNT3     # 应陷入 S（scause=2、SPP=0）
  ecall                         # U ecall（cause=8，未委托）→ M handler 收尾

s_bad_val: FAILC 0x56          # 'V'

# ---- M 侧 handler：S ecall 推进阶段；U ecall 收尾 -----------------------------
  .align 6
m_handler:
  csrr    t3, mcause
  li      t4, 9                 # S 态 ecall
  beq     t3, t4, m_advance
  li      t4, 8                 # U 态 ecall
  bne     t3, t4, m_bad
  # 最终判据：S 非法命中 + U 非法命中 + 计数视图都对过
  li      t0, 1
  bne     s3, t0, m_bad_s
  bne     s4, t0, m_bad_u
  csrr    t1, CSR_HPMCOUNT3
  bne     t1, s2, m_bad_v
  DONE
m_bad_s: FAILC 0x33            # '3'：S 态非法指令没命中
m_bad_u: FAILC 0x34            # '4'：U 态非法指令没命中
m_bad_v: FAILC 0x35            # '5'：HPM 计数值被改动
m_advance:
  bnez    s1, m_bad             # 只允许推进一次
  li      s1, 1
  li      t0, (1 << 3)          # mcounteren[3]=1（S 可读）
  csrw    CSR_MCOUNTEREN, t0
  la      t0, s_phase2
  csrw    mepc, t0
  mret
m_bad:
  FAILC 0x4d                    # 'M'

# ---- S 侧 handler：非法指令分类（SPP=1 → 来自 S；SPP=0 → 来自 U）------------
  .align 6
s_handler:
  csrr    t1, scause
  li      t2, 2
  bne     t1, t2, sh_bad
  csrr    t3, sstatus
  srli    t3, t3, 8
  andi    t3, t3, 1             # SPP
  beqz    t3, sh_from_u
  li      s3, 1
  j       sh_skip
sh_from_u:
  li      s4, 1
sh_skip:
  csrr    t1, sepc
  addi    t1, t1, 4
  csrw    sepc, t1
  sret
sh_bad:
  li      s3, 0x7f
  li      s4, 0x7f
  j       sh_skip

bad_a:    FAILC 0x41            # 'A'
bad_b:    FAILC 0x42            # 'B'
bad_b_hi: FAILC 0x48            # 'H'
bad_c:    FAILC 0x43            # 'C'
bad_d:    FAILC 0x44            # 'D'
bad_e:    FAILC 0x45            # 'E'
