// lpm_tee.S — SoC 场景 3：SI-B5/B6/B7 低功耗 / TEE pad 冒烟（M 态 bare-metal）
//
// 用 CLINT 定时器作为唯一唤醒源（PLIC 源 1 在本 TB 是常高脉冲源，不能用于
// 「先睡着再唤醒」的观察）：
//   1) mtimecmp = mtime + 50_000，mie.MTIE=1、mstatus.MIE=1；
//   2) tohost=0xABCD 通知 TB；执行 WFI → 睡眠（core_pad_lpmd_b=00）；
//   3) 定时器到期 → MTIP trap：关 MTIE，首次唤醒写 mzoneid=5
//      （core_pad_zoneid=5）、tohost=0x1234、重新装定时器并开 MTIE，mret
//      回到 WFI 再次睡眠；
//   4) TB 在第二次睡眠时发 pad_cpu_l2cache_flush_req → 等 done → 拉低；
//   5) 定时器再次到期 → 第二次 MTIP：关 MTIE，tohost=1（PASS）。
//
// 地址：CLINT 0x0200_0000（mtimecmp 0x0200_4000），tohost 0x8000_1000。
// @spec-ref spec/design/soc_integration.md §3 SI-B5/B6/B7
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §9.2.4 p76
    .section .text.init, "ax"
    .globl _start
    .align 2
_start:
    la      sp, _stack_top
    la      t0, trap_entry
    csrw    mtvec, t0

    // ---- mtimecmp = mtime + 50000 ---------------------------------------
    li      t0, 0x0200BFF8
    lw      t1, 0(t0)
    li      t2, 50000
    add     t1, t1, t2
    li      t0, 0x02004000
    sw      t1, 0(t0)
    li      t0, 0x02004004
    sw      zero, 0(t0)

    // ---- mie.MTIE + mstatus.MIE -----------------------------------------
    li      t0, 0x80
    csrs    mie, t0
    csrsi   mstatus, 8

    li      s0, 0                   # 唤醒计数

    // ---- 通知 TB：进入第一次 WFI ----------------------------------------
    li      t0, 0x80001000
    li      t1, 0xABCD
    sw      t1, 0(t0)

1:  wfi
    j       1b

    // -----------------------------------------------------------------------
    // trap 入口（直接模式）
    // -----------------------------------------------------------------------
    .align 2
trap_entry:
    csrr    t0, mcause
    li      t1, 0x8000000000000007   # MTIP
    bne     t0, t1, fail

    // 关 MTIE：清 pending 条件，允许再次 WFI 睡眠
    li      t0, 0x80
    csrc    mie, t0

    addi    s0, s0, 1
    li      t3, 1
    beq     s0, t3, first_wake

    // 第二次唤醒：PASS
    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
    j       done

first_wake:
    // mzoneid = 5（单核 zoneid 状态输出）
    li      t1, 5
    csrw    0x7F5, t1

    // 重新装定时器（mtime + 50000）并为第二次唤醒开 MTIE
    li      t0, 0x0200BFF8
    lw      t1, 0(t0)
    li      t2, 50000
    add     t1, t1, t2
    li      t0, 0x02004000
    sw      t1, 0(t0)
    li      t0, 0x02004004
    sw      zero, 0(t0)
    li      t0, 0x80
    csrs    mie, t0

    li      t0, 0x80001000
    li      t1, 0x1234
    sw      t1, 0(t0)
    mret

fail:
    li      t0, 0x80001000
    li      t1, 0xDEAD
    sw      t1, 0(t0)

done:
    j       done
