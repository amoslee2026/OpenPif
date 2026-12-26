# i218_illegal_xret.S — I-218 最小复现/回归：特权非法指令是否真的跳到 mtvec
#
# 背景（已 VERIFIED）：`openpif_trap` 对非法 sret/mret 抬 cause=2 并写 mepc/mcause，
# 但 `o_xret_valid` 被 `!trap_taken` 门控成 0；同时 `flush_ctrl` 的 xret 源仍用
# retire 的 `xret_target`（= sepc/mepc）重定向 ⇒ 前端落到 sepc，handler 根本不进。
# 修法（I-218）：`trap.sv` 导出 `o_xret_illegal`（ill_mret||ill_sret），core_top
# 抑制 xret flush 源，并把这次 trap 按**异常源**送进 flush_ctrl（pc=trap_vector，
# 含 medeleg 委托）。本文件是它的最小用例 + 同族对照。
#
# 变体（-DVAR=n，默认 0）：
#   0  M 态 `sret`（sret 仅 S 合法 ⇒ 恒非法）           —— I-218 的靶点（W1 priv_illegal 路径）
#   1  S 态 + mstatus.TSR=1 的 `sret`                    —— 同族（ex_sys 的 E1 异常路径）
#   2  对照：M 态 `ecall`（ROB 异常源）                  —— 证明 mtvec/handler 通路本身正常
#   3  S 态 + mstatus.TW=1 的 `wfi`                      —— ex_sys 的 E1 异常路径
#   4  U 态 `wfi`（TW=0）                                —— I-224：U 态 wfi 恒非法
#   5  S 态 `mret`（mret 仅 M ⇒ 非法）                   —— ex_sys 的 E1 异常路径
#
# 判据（tohost 写到 NC 页 0x8000_1000，TB 监视）
#   0x102 = 进了 handler 且 mcause=2（非法指令）—— 变体 0/1/3/4/5 的正确值
#   0x10B = 进了 handler 且 mcause=11（ecall from M）—— 变体 2 的正确值
#   0x3   = **没进 handler**：被重定向到 sepc（= bug_path）⇒ I-218 复现（M 态 sret）
#   0x4   = 顺序落到被 trap 指令的下一条 ⇒ U 态 wfi 未 trap（I-224 回归）
#
# 前提：setup 里必须给 S/U 一条 PMP allow 项（见 _start 的 TOR 配置）。PMP 无项命中时
#   S/U 取指按标准语义直接 access fault（cause 1 ⇒ 0x101），用例根本到不了要测的那条
#   指令；2026-12-07 实测：补 PMP 前 VAR1/3/4/5 全 0x101，补后全 0x102。
#
# 构建：见同目录 run.sh（一键构建 6 个变体 + 跑真核 + 判据）。
#ifndef VAR
#define VAR 0
#endif

    .section .text.init
    .globl _start
_start:
    la   t0, handler
    csrw mtvec, t0

    # ---- PMP：entry1 = TOR [0x8000_0000, 0xA000_0000) RWX --------------------
    # 必须给：PMP 无项命中时，S/U 取指按标准语义直接 access fault（cause 1），
    # 用例会停在本用例要测的那条 sret/wfi/mret 之前（openpif_pmp.sv 的
    # `!found ⇒ 仅 M 且 !MMWP 放行`）。M 态变体不受影响，但非 M 态变体依赖这一项。
    # 区间覆盖代码（0x8000_0xxx）与 NC tohost 页（0x8000_1000）。
    li   t0, 0x20000000          # pmpaddr0 = 0x8000_0000 >> 2（TOR 下界）
    csrw pmpaddr0, t0
    li   t0, 0x28000000          # pmpaddr1 = 0xA000_0000 >> 2（TOR 上界）
    csrw pmpaddr1, t0
    li   t0, 0x0F00              # entry0 = OFF，entry1 = TOR|RWX
    csrw pmpcfg0, t0

#if VAR == 2
    # ---- 对照：M 态 ecall（cause 11），异常源重定向应指向 mtvec ----
    ecall
    j    fall_through
#else
    # sepc 指向"错误路径"标记：若前端被重定向到 sepc，tohost 会写 0x3
    la   t0, bug_path
    csrw sepc, t0
  #if VAR != 0
    # 进目标特权：用 csrw（不是 csrs）—— 复位 MPP=0b11，csrs 置 bit11 清不掉 bit12。
    #   VAR1: TSR=1 + MPP=S      VAR3: TW=1 + MPP=S
    #   VAR4: MPP=U              VAR5: MPP=S
   #if VAR == 1
    li   t0, (1 << 22) | (1 << 11)
   #elif VAR == 3
    li   t0, (1 << 21) | (1 << 11)
   #elif VAR == 4
    li   t0, 0
   #else
    li   t0, (1 << 11)
   #endif
    csrw mstatus, t0
    la   t0, target
    csrw mepc, t0
    mret                       # -> 目标特权
  #endif
target:
  #if VAR == 0 || VAR == 1
    sret                       # VAR0: M 态 ⇒ 非法；VAR1: S 态 + TSR=1 ⇒ 非法
  #elif VAR == 3 || VAR == 4
    wfi                        # VAR3: S + TW=1 ⇒ 非法；VAR4: U ⇒ 规范恒非法（已知缺口）
  #else
    mret                       # S 态 mret ⇒ 非法
  #endif
    j    fall_through
#endif

fall_through:                  # 被 trap 指令的下一条（VAR4 的当前落点）
    li   t0, 0x80001000
    li   t1, 4
    sd   t1, 0(t0)
1:  j    1b

    .align 2
handler:                       # tohost = 0x100 | mcause（mtvec.BASE[1:0] 恒 0 ⇒ 必须 4 字节对齐）
    csrr t0, mcause
    li   t1, 0x80001000
    ori  t2, t0, 0x100
    sd   t2, 0(t1)
1:  j    1b

    .align 2
bug_path:                      # sepc 落点：重定向错走 sepc 时执行
    li   t0, 0x80001000
    li   t1, 3
    sd   t1, 0(t0)
1:  j    1b
