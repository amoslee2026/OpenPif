// pic_smoke.S — SoC 级 PIC 中断冒烟程序（M 态 bare-metal）
//
// 流程:
//   1) 配置 PLIC：源 1 优先级 5、hart0 M 目标使能源 1、阈值 0；
//   2) mstatus.MIE=1、mie.MEIE=1；向 tohost 写 0xABCD 通知 TB 打一个源 1 脉冲；
//   3) WFI → MEIP trap（mcause=0x800000000000000B）→ 读 CLAIM（期望 1）→
//      写 COMPLETE → 设 MTIMECMP=mtime+500、mie.MTIE=1 → mret；
//   4) WFI → MTIP trap（mcause=0x8000000000000007）→ 清 MTIE → tohost=1（PASS）。
//   任一期望不满足 → tohost=0xDEAD（FAIL）。
//
// 地址（本仓 sysmap 复位地图）：PLIC 0x0C00_0000，CLINT 0x0200_0000，
//   tohost 0x8000_1000。
// @spec-ref spec/ip/interrupt_bus.md §1.4 §3.1
// @spec-ref spec/design/assumptions.md#A-204（WFI 用原始 pending 唤醒）

    .section .text.init, "ax"
    .globl _start
    .align 2
_start:
    la      sp, _stack_top
    la      t0, trap_entry
    csrw    mtvec, t0

    // ---- PLIC: PRIO[1] = 5 ------------------------------------------------
    li      t0, 0x0C000004
    li      t1, 5
    sw      t1, 0(t0)

    // ---- PLIC: hart0 M 目标使能源 1（IE word0 bit1）----------------------
    li      t0, 0x0C002000
    li      t1, 2
    sw      t1, 0(t0)

    // ---- PLIC: hart0 M 阈值 = 0 ------------------------------------------
    li      t0, 0x0C200000
    sw      zero, 0(t0)

    // ---- mie.MEIE + mstatus.MIE -----------------------------------------
    li      t0, 0x800
    csrs    mie, t0
    csrsi   mstatus, 8

    // ---- 通知 TB：已就绪 ------------------------------------------------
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
    li      t1, 0x800000000000000B
    beq     t0, t1, meip_handler
    li      t1, 0x8000000000000007
    beq     t0, t1, mtip_handler
    j       fail

meip_handler:
    // claim
    li      t0, 0x0C200004
    lw      t1, 0(t0)
    li      t2, 1
    bne     t1, t2, fail
    // complete
    sw      t1, 0(t0)

    // mtimecmp = mtime + 500（先读低字；测试期间不会回绕）
    li      t0, 0x0200BFF8
    lw      t1, 0(t0)
    addi    t1, t1, 500
    li      t0, 0x02004000
    sw      t1, 0(t0)
    li      t0, 0x02004004
    sw      zero, 0(t0)

    // mie.MTIE = 1
    li      t0, 0x80
    csrs    mie, t0
    mret

mtip_handler:
    li      t0, 0x80
    csrc    mie, t0
    li      t0, 0x80001000
    li      t1, 1
    sw      t1, 0(t0)
    j       done

fail:
    li      t0, 0x80001000
    li      t1, 0xDEAD
    sw      t1, 0(t0)

done:
    j       done
