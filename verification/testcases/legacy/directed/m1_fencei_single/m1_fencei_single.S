// =============================================================================
// m1_fencei_single.S —— fence.i 最小语义用例（**单 hart**）
//
// 为什么有它：`m1_fencei_basic` 是 2-hart 会合形态（`.equ NHART,2`，hart0 自旋等
//   `DONE[1]`），只能在多 hart cluster/VCS 通道跑；`ooo_gate.sh`（单实例单 hart 的
//   Verilator harness，内存模型不共享）里它永远差一个 `DONE[1]`，到不了 tohost=1。
//   本用例保留同一族判据（`fence.i` + 屏障后立刻换 PC 取指），去掉 hart 会合，
//   并**加强**为两段可自检的执行：
//
//   sig[0]=1 → fence.i → `jr` 到 stage1 → 计算 5+4+3+2+1 并断言 ==15 → sig[1]=2
//            → fence.i → `jr` 到 stage2 → 同一段算式再算一遍并断言 ==15 → sig[2]=3
//            → tohost=1
//
//   判据（全部 MUST，任一不满足就写 FAILCODE 死循环）：
//     1) `fence.i` 之后 `jr` 能正确换 PC 取指（屏障不挂死、不丢指令）；
//     2) 屏障**之后**执行的代码仍取到正确指令（失效后必须能重新取回/重填；
//        若 L1I 被清空后再也填不回来，会挂死；若取到脏数据，断言会红）；
//     3) 连做两次屏障（第二次时 stage1/stage2 的代码行早已被失效过）仍得到同样
//        结果 —— 覆盖「失效后重填」与「重复失效」；
//     4) 只依赖 `sd` 写 signature/tohost 与普通 ALU 运算，不用 load/store 前递、
//        不用多 hart，故失败必然指向 fence.i/前端而不是 LSU 或一致性。
//
// 失败上报：tohost = (1<<16) | 检查号（1 = stage1 断言，2 = stage2 断言）。
//
// 常量构造（**关键**）：RV64 的 `lui` 把结果**符号扩展**到 64 位，故
//   `lui t0, 0x80001` 得到 0xFFFF_FFFF_8000_1000 而不是 0x80002000（实测会把
//   store 打到 0xff80_001000 上、被 harness 判 out-of-RAM）。本用例统一用
//   `lui + addiw + slli`（= 各用例的 `li` 展开同式）构造 64 位常量：
//     SIG_BASE 0x80002000：lui t0,0x80 → 0x80000；addiw 1 → 0x80001；slli 12
//     TOHOST   0x80001000：同上，addiw 2
//   为让 `.S` 与 `gen_hex.py`（本机无工具链时的 hex 真源）都只看得到**已展开**的
//   指令，这里不使用 `.macro`（避免两个解析器的宏语义漂移）。
//
// 内存映射与 harness 一致：程序 0x8000_0000、signature 0x80002000、
//   tohost 0x80001000。
//
// @spec-ref: spec/ip/isa.md（FENCE.I 语义）
// @spec-ref: spec/design/ooo_refactor/interface.md#3.6（fetch 的 restore）
// @spec-ref: verification/testcases/directed/m1_fencei_basic/README.md（2-hart 形态的由来）
// =============================================================================

    .section .text
    .globl _start
    .option norvc                 // 全 32 位：本用例只测屏障，不混 RVC 取指

_start:
    lui     t0, 0x80                   // 0x80000
    addiw   t0, t0, 2                  // 0x80001
    slli    t0, t0, 12                 // t0 = 0x80002000（SIG_BASE）
    addi    t1, zero, 1
    sd      t1, 0(t0)                  // sig[0] = 1（过屏障之前）

    fence.i                            // <-- 被测指令

    la      t2, stage1
    jr      t2                         // 屏障后立刻换 PC：前端必须从新地址取到真指令

stage1:
    addi    a0, zero, 0
    addi    a1, zero, 5
1:
    add     a0, a0, a1                 // a0 = 5+4+3+2+1 = 15
    addi    a1, a1, -1
    bne     a1, zero, 1b
    addi    t1, zero, 15
    bne     a0, t1, fail1

    lui     t0, 0x80                   // SIG_BASE（同上）
    addiw   t0, t0, 2
    slli    t0, t0, 12
    addi    t1, zero, 2
    sd      t1, 8(t0)                  // sig[1] = 2（屏障之后）

    fence.i                            // 第二次屏障：本段代码此时已在 L1I 里，必须能失效+重填
    la      t2, stage2
    jr      t2

stage2:
    addi    a0, zero, 0
    addi    a1, zero, 5
2:
    add     a0, a0, a1                 // 同一算式再算一遍
    addi    a1, a1, -1
    bne     a1, zero, 2b
    addi    t1, zero, 15
    bne     a0, t1, fail2

    lui     t0, 0x80                   // SIG_BASE（同上）
    addiw   t0, t0, 2
    slli    t0, t0, 12
    addi    t1, zero, 3
    sd      t1, 16(t0)                 // sig[2] = 3

    lui     t0, 0x80                   // TOHOST = 0x80001000
    addiw   t0, t0, 1
    slli    t0, t0, 12
    addi    t1, zero, 1
    sd      t1, 0(t0)                  // tohost = 1 ⇒ PASS

9:
    jal     zero, 9b                   // 退出用的自跳环（harness 命中 tohost 即停）

fail1:
    lui     t0, 0x80                   // TOHOST
    addiw   t0, t0, 1
    slli    t0, t0, 12
    lui     t1, 0x10                   // 0x10000
    addi    t1, t1, 1
    sd      t1, 0(t0)                  // FAILCODE = (1<<16) | 1
    jal     zero, 9b

fail2:
    lui     t0, 0x80                   // TOHOST
    addiw   t0, t0, 1
    slli    t0, t0, 12
    lui     t1, 0x10
    addi    t1, t1, 2
    sd      t1, 0(t0)                  // FAILCODE = (1<<16) | 2
    jal     zero, 9b
