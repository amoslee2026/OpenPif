// dual_core.S — 多 hart 可行性微基准（两个入口，跑在两颗 openpif_core_top 上）
//
// 由 `verification/tb/integration/cluster/run.sh` 汇编/链接；两个入口由 TB 的 `boot_pc_i` 选择：
//   hart0 → 0x8000_0000 (`_start0`)
//   hart1 → 0x8000_2000 (`_start1`)
//
// 观测槽全部落在 nc 窗口（PA 0x0000_0000 起 64 KiB，sysmap seg4 = ATTR_NC）：
// 那里 LSU 走 nc 旁路，store 直接到平台存储，TB 能回读；可缓存行（0x8001_0200 /
// 0x8001_0400）故意用来证明"写回 + 私有 L1D/L2 ⇒ TB 与另一个核都读不到"。
//
// 槽位表（与 tb_cluster_2hart.sv 的报告段逐条对应）：
//   0x040 / 0x048            hart0 / hart1 的 mhartid 回读（本单 SI-A1）
//   0x020 / 0x030            hart0 / hart1 进度
//   0x100 / 0x108            T1：两核各写各的（11 / 22）
//   0x200 / 0x210 / 0x208    T2a：hart0 写 A5 / hart1 读回 / hart1 确认
//   0x300 / 0x2F8 / 0x310    T2b：hart1 已缓存该行 / hart0 已写 / hart1 首读
//   0x308 / 0x320 / 0x330    T2b：hart1 二读 / hart0 自读 / hart1 二读完成
//   0x400 / 0x410 / 0x418    T3a：nc 页 AMO 目标 / 两核 rd
//   0x420 / 0x428            T3b：可缓存页 AMO 的两核 rd
//   0x500 / 0x510 / 0x518 / 0x520   T4：目标 / 请求他核写 / 他核已写 / SC 结果
//
// @spec-ref spec/design/microarch/memory.md §8（LR/SC 本地保留集语义）

    .option norvc
    .section .text0, "ax", @progbits
    .globl _start0
_start0:
    li      s0, 0x0
    csrr    t0, mhartid
    sd      t0, 0x40(s0)            # SI-A1：mhartid 回读 = 0
    li      s1, 0x80010200          # 可缓存行（T2b）
    li      s2, 0x80010400          # 可缓存 AMO 目标（T3b）

    li      t0, 1
    sd      t0, 0x20(s0)            # progress 1

    # ---- T1：无竞争，各写各的 ----
    li      t0, 0x11
    sd      t0, 0x100(s0)

    # ---- T2a：生产者（nc，幂等、可被另一核看见）----
    li      t0, 0xA5
    fence   rw, rw
    sd      t0, 0x200(s0)

1:  ld      t1, 0x208(s0)           # 等 hart1 的消费确认
    beqz    t1, 1b

    # ---- T2b：等 hart1 把该行读进自己的 L1D，再写自己那份 ----
2:  ld      t1, 0x300(s0)
    beqz    t1, 2b
    li      t0, 0x5A
    sd      t0, 0(s1)               # write-allocate 落在 core0 私有 L1D（脏）
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x2F8(s0)           # 8 B 对齐槽（0x304 会触发非对齐异常）

3:  ld      t1, 0x330(s0)           # 等 hart1 的二次读完成
    beqz    t1, 3b
    ld      t1, 0(s1)               # 自己读：应得 0x5A
    sd      t1, 0x320(s0)

    # ---- T3a：nc 页上的 AMO（两核同址）----
    li      t0, 0x400
    add     a0, s0, t0
    li      t0, 1
    amoadd.d t1, t0, (a0)
    sd      t1, 0x410(s0)

    # ---- T3b：可缓存页上的 AMO（两核同址）----
    li      t0, 1
    amoadd.d t1, t0, (s2)
    sd      t1, 0x420(s0)

    # ---- T3c：并发 AMO 竞争（共同起跑，两核各 64 次）----
    li      t0, 1
    sd      t0, 0x438(s0)           # ready0
    fence   rw, rw
10: ld      t1, 0x440(s0)           # 等 ready1
    beqz    t1, 10b
    fence   rw, rw
    li      t0, 8
    li      a5, 0x8F0
    add     a5, s0, a5
    sd      t0, 0(a5)               # 冲突注入：接下来 8 次独占写失败（验证 AMO 重试）
    li      t0, 1
    sd      t0, 0x430(s0)           # go（同一时刻起跑）
    li      a1, 0x600
    add     a1, s0, a1
    li      a2, 64
11: li      t0, 1
    amoadd.d t1, t0, (a1)
    addi    a2, a2, -1
    bnez    a2, 11b
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x450(s0)           # done0
12: ld      t1, 0x448(s0)           # 等 done1
    beqz    t1, 12b

    # ---- T4：LR → 他核 store → SC ----
    li      t0, 0x500
    add     a0, s0, t0
    lr.d    t1, (a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x510(s0)           # 请求 hart1 写同一地址
4:  ld      t2, 0x518(s0)           # 等 hart1 写完
    beqz    t2, 4b
    li      t0, 0x77
    sc.d    t3, t0, (a0)            # rd=0 成功 / 1 失败
    sd      t3, 0x520(s0)

    # ---- T5：同核紧邻 LR/SC（nc 页）——本地监测器基线 ----
    li      t0, 0x700
    add     a0, s0, t0
    lr.d    t1, (a0)
    li      t0, 1
    sc.d    t3, t0, (a0)
    sd      t3, 0x708(s0)           # 0 = 成功

    # ---- T6：同核紧邻 LR/SC（可缓存页）——本地监测器基线 ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    li      t0, 1
    sc.d    t3, t0, (a0)
    sd      t3, 0x710(s0)           # 0 = 成功

    # ---- T7：可缓存页 LR → 他核 store（同址） → SC ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x720(s0)           # 请求他核写
13: ld      t2, 0x728(s0)
    beqz    t2, 13b
    li      t0, 2
    sc.d    t3, t0, (a0)            # ISA：他核写过 ⇒ 必须失败（rd=1）
    sd      t3, 0x730(s0)

    # ---- T8：LR → fence → SC（不夹他核写）——fence 是否清保留位 ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    fence   rw, rw
    li      t0, 3
    sc.d    t3, t0, (a0)
    sd      t3, 0x738(s0)           # 0 = fence 不清保留位

    # ---- T9：LR → 本核 nc store（异址） → SC ——store drain 是否清保留位 ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    li      t0, 1
    sd      t0, 0x740(s0)
    li      t0, 4
    sc.d    t3, t0, (a0)
    sd      t3, 0x748(s0)           # 0 = 异址 store 不清保留位

    # ---- T10：他核只回执（不写同址）——隔离"spin/flag 清保留位" ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x750(s0)
15: ld      t2, 0x758(s0)
    beqz    t2, 15b
    li      t0, 5
    sc.d    t3, t0, (a0)
    sd      t3, 0x760(s0)           # 0 = 保留位仍在（则 T7 的失败来自他核写）

    # ---- T11：他核写同 DRAM 的另一行 —— 同址才是清保留位的条件 ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x768(s0)
16: ld      t2, 0x770(s0)
    beqz    t2, 16b
    li      t0, 6
    sc.d    t3, t0, (a0)
    sd      t3, 0x778(s0)           # 0 = 异行他核写不清保留位

    # ---- T12：LR → 若干 nc load（无分支/无 store） → SC ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    ld      a3, 0x400(s0)
    ld      a3, 0x408(s0)
    ld      a3, 0x410(s0)
    ld      a3, 0x418(s0)
    li      t0, 7
    sc.d    t3, t0, (a0)
    sd      t3, 0x780(s0)           # 0 = nc load 不清保留位

    # ---- T13：LR → 一个短分支环（无访存） → SC ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    li      a2, 2
19: addi    a2, a2, -1
    bnez    a2, 19b
    li      t0, 8
    sc.d    t3, t0, (a0)
    sd      t3, 0x788(s0)           # 0 = 分支（含退出误预测）不清保留位

    # ---- T14：LR → 同行 load（可缓存命中） → SC ----
    li      a0, 0x80010600
    lr.d    t1, (a0)
    ld      a3, 0(a0)
    li      t0, 9
    sc.d    t3, t0, (a0)
    sd      t3, 0x790(s0)           # 0 = 同行 load 不清保留位

    # ---- T15：他核写（LR 之后、SC 之前，本核不再有 store）----
    #   LR 之前的 store 先落地（fence），LR 之后只有 load 与 SC，
    #   因此若 SC 失败只能是"他核写清了本核保留位"（全局监测器存在）。
    li      t0, 1
    sd      t0, 0x7a0(s0)           # 请求他核写（在 LR 之前）
    fence   rw, rw
    li      a0, 0x80010800
    lr.d    t1, (a0)
20: ld      t2, 0x7a8(s0)           # 等他核写完（只有 load）
    beqz    t2, 20b
    li      t0, 10
    sc.d    t3, t0, (a0)
    sd      t3, 0x7b0(s0)           # 1 = 他核写清了保留位（全局监测器存在）
                                    # 0 = 看不到他核写（ISA 违例，缺全局监测器）

    # ---- T17：LR → 异址 store → 若干 nc load（逼 store 落地） → SC ----
    li      a0, 0x80010a00
    lr.d    t1, (a0)
    li      t0, 1
    sd      t0, 0x7c8(s0)           # 异址 nc store
    ld      a3, 0x7d0(s0)           # 后续 nc 访问迫使 store 先完成
    ld      a3, 0x7d8(s0)
    ld      a3, 0x7e0(s0)
    li      t0, 11
    sc.d    t3, t0, (a0)
    sd      t3, 0x7e8(s0)           # 0 = 异址 store 落地后保留位仍在

    # ---- T18：LR → 长整数环（300 次、无访存） → SC ----
    li      a0, 0x80010a00
    lr.d    t1, (a0)
    li      a2, 300
22: addi    a2, a2, -1
    bnez    a2, 22b
    li      t0, 12
    sc.d    t3, t0, (a0)
    sd      t3, 0x7f0(s0)           # 0 = 长整数环不清保留位

    # ---- T19：LR → 长 nc load 环（60 次） → SC ----
    li      a0, 0x80010a00
    lr.d    t1, (a0)
    li      a2, 60
23: ld      a3, 0x400(s0)
    addi    a2, a2, -1
    bnez    a2, 23b
    li      t0, 13
    sc.d    t3, t0, (a0)
    sd      t3, 0x7f8(s0)           # 0 = 长 nc load 环不清保留位

    # ---- T20：保留位寿命阈值（纯整数环 8/16/32/200 次）----
    li      a0, 0x80010c00
    lr.d    t1, (a0)
    li      a2, 8
24: addi    a2, a2, -1
    bnez    a2, 24b
    li      t0, 1
    sc.d    t3, t0, (a0)
    li      a4, 0x810
    add     a4, s0, a4
    sd      t3, 0(a4)               # 0 = 保留位在（8 次整数环后）
    li      a0, 0x80010c00
    lr.d    t1, (a0)
    li      a2, 16
24: addi    a2, a2, -1
    bnez    a2, 24b
    li      t0, 1
    sc.d    t3, t0, (a0)
    li      a4, 0x818
    add     a4, s0, a4
    sd      t3, 0(a4)               # 0 = 保留位在（16 次整数环后）
    li      a0, 0x80010c00
    lr.d    t1, (a0)
    li      a2, 32
24: addi    a2, a2, -1
    bnez    a2, 24b
    li      t0, 1
    sc.d    t3, t0, (a0)
    li      a4, 0x820
    add     a4, s0, a4
    sd      t3, 0(a4)               # 0 = 保留位在（32 次整数环后）
    li      a0, 0x80010c00
    lr.d    t1, (a0)
    li      a2, 200
24: addi    a2, a2, -1
    bnez    a2, 24b
    li      t0, 1
    sc.d    t3, t0, (a0)
    li      a4, 0x828
    add     a4, s0, a4
    sd      t3, 0(a4)               # 0 = 保留位在（200 次整数环后）

    # ---- T21：无 LR 的 SC 必须失败（rd=1）----
    li      a0, 0x80010e00
    li      t0, 1
    sc.d    t3, t0, (a0)
    li      a4, 0x830
    add     a4, s0, a4
    sd      t3, 0(a4)               # 1 = 失败

    # ---- T22：LR → 同址 store → SC 必须失败 ----
    li      a0, 0x80010e00
    lr.d    t1, (a0)
    li      t0, 0x55
    sd      t0, 0(a0)               # 同 8 B 粒度、比 LR 年轻的 store
    li      t0, 2
    sc.d    t3, t0, (a0)
    li      a4, 0x838
    add     a4, s0, a4
    sd      t3, 0(a4)               # 1 = 失败

    # ---- T23：LR → 同组 10 行写入（把 LR 行挤出 L1D）→ SC 仍须成功 ----
    li      a0, 0x80010e00
    lr.d    t1, (a0)
    li      a2, 10
    li      a3, 0x80020000
    li      t2, 0x2000
33: li      t0, 0x66
    sd      t0, 0(a3)
    add     a3, a3, t2
    addi    a2, a2, -1
    bnez    a2, 33b
    li      t0, 3
    sc.d    t3, t0, (a0)
    li      a4, 0x840
    add     a4, s0, a4
    sd      t3, 0(a4)               # 0 = cache 驱逐/异址 store 不清保留位

    # ---- T24：64 次 LR/SC 循环（无中断）----
    li      a0, 0x80010e00
    li      a2, 64
34: lr.d    t1, (a0)
    li      t0, 0x77
    sc.d    t3, t0, (a0)
    bnez    t3, 34b                 # 失败重试
    addi    a2, a2, -1
    bnez    a2, 34b
    li      a4, 0x848
    add     a4, s0, a4
    sd      zero, 0(a4)             # 0 = 64 次全部成功

    # ---- T25：中断打断 LR/SC 循环（trap 允许 SC 失败，但必须能重试完成）----
    la      t0, trap_handler
    csrw    mtvec, t0
    li      t0, 0x80
    csrs    mie, t0                 # MTIE（bit7）
    csrsi   mstatus, 8              # MIE
    li      t0, 0x8E0
    li      t1, 1
    sd      t1, 0(t0)               # 请求 TB 拉起 mt_int[0]
    li      a0, 0x80010e00
    li      a2, 64
35: lr.d    t1, (a0)
    li      t0, 0x88
    sc.d    t3, t0, (a0)
    bnez    t3, 35b
    addi    a2, a2, -1
    bnez    a2, 35b
    li      a4, 0x850
    add     a4, s0, a4
    sd      zero, 0(a4)             # 0 = 被打断的循环仍然完成
    csrci   mstatus, 8
    li      a4, 0x858
    add     a4, s0, a4
    li      t0, 0x8D0
    ld      t1, 0(t0)
    sd      t1, 0(a4)               # 中断处理次数（>0 = 确实被打断过）

    li      t0, 2
    sd      t0, 0x20(s0)            # progress 2（结束）
    li      t0, 0x80001000          # tohost（sysmap seg0 = ATTR_IO）
    sd      zero, 0(t0)
5:  j       5b

    # ---- M-mode 定时器中断处理（T25）：只加计数，保存/恢复 t0/t1 ----
    .align 2
trap_handler:
    csrrw   t0, mscratch, t0        # t0 暂存进 mscratch
    li      t0, 0x8C0
    sd      t1, 0(t0)               # t1 暂存进 nc 内存
    li      t0, 0x8D0
    ld      t1, 0(t0)
    addi    t1, t1, 1
    sd      t1, 0(t0)
    li      t0, 0x8C0
    ld      t1, 0(t0)
    csrrw   t0, mscratch, t0        # 恢复 t0
    mret

    .section .text1, "ax", @progbits
    .globl _start1
_start1:
    li      s0, 0x0
    csrr    t0, mhartid
    sd      t0, 0x48(s0)            # SI-A1：mhartid 回读 = 1
    li      s1, 0x80010200
    li      s2, 0x80010400

    li      t0, 1
    sd      t0, 0x30(s0)            # progress 1

    # ---- T1：写另一个地址 ----
    li      t0, 0x22
    sd      t0, 0x108(s0)

    # ---- T2a：消费者 ----
6:  ld      t1, 0x200(s0)
    beqz    t1, 6b
    sd      t1, 0x210(s0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x208(s0)

    # ---- T2b：先把可缓存行读进自己的 L1D，再等对端写，再读 ----
    ld      t1, 0(s1)               # 首读：从平台存储填充（0）
    sd      t1, 0x310(s0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x300(s0)           # "我已缓存该行"
7:  ld      t1, 0x2F8(s0)           # 等 hart0 写（8 B 对齐）
    beqz    t1, 7b
    ld      t1, 0(s1)               # 二读：自己的 L1D 命中（若一致则应为 0x5A）
    sd      t1, 0x308(s0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x330(s0)

    # ---- T3a ----
    li      t0, 0x400
    add     a0, s0, t0
    li      t0, 1
    amoadd.d t1, t0, (a0)
    sd      t1, 0x418(s0)

    # ---- T3b ----
    li      t0, 1
    amoadd.d t1, t0, (s2)
    sd      t1, 0x428(s0)

    # ---- T3c：并发 AMO 竞争 ----
    li      t0, 1
    sd      t0, 0x440(s0)           # ready1
    fence   rw, rw
10: ld      t1, 0x430(s0)           # 等 go
    beqz    t1, 10b
    li      a1, 0x600
    add     a1, s0, a1
    li      a2, 64
11: li      t0, 1
    amoadd.d t1, t0, (a1)
    addi    a2, a2, -1
    bnez    a2, 11b
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x448(s0)           # done1

    # ---- T4：等他核 LR 完成，写同一地址，回执 ----
8:  ld      t1, 0x510(s0)
    beqz    t1, 8b
    li      t0, 0x77
    li      a0, 0x500
    add     a0, s0, a0
    sd      t0, 0(a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x518(s0)

    # ---- T7：响应他核 LR（写同一 cacheable 行）----
14: ld      t1, 0x720(s0)
    beqz    t1, 14b
    li      a0, 0x80010600
    li      t0, 0x99
    sd      t0, 0(a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x728(s0)

    # ---- T10/T11 响应 ----
17: ld      t1, 0x750(s0)
    beqz    t1, 17b
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x758(s0)
18: ld      t1, 0x768(s0)
    beqz    t1, 18b
    li      a0, 0x80010700
    li      t0, 0x77
    sd      t0, 0(a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x770(s0)

    # ---- T15 响应：写 cacheable 行（无 ack 之外的其它动作）----
21: ld      t1, 0x7a0(s0)
    beqz    t1, 21b
    li      a0, 0x80010800
    li      t0, 0x99
    sd      t0, 0(a0)
    fence   rw, rw
    li      t0, 1
    sd      t0, 0x7a8(s0)

    li      t0, 2
    sd      t0, 0x30(s0)
    li      t0, 0x80001000
    sd      zero, 0(t0)
9:  j       9b
