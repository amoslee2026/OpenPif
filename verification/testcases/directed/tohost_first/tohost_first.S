# tohost_first.S — 定向回归：tohost 必须是"首次写获胜"
#
# 现场（asm10/h16 布局假 FAIL，2026-12-04）：portable_fini 的 `sw a4,0(t1)`
# （a4=11、t1=0x8000_1000）在 cycle 1,288,257 正常发出 AXI W（data=0xb、
# wstrb=0x000f），RTL 没有任何丢写；但 coremark main 返回后 crt0 的失败路径
# 又写了一次 tohost=0。两次写相隔 3 拍，第二次落进 TB `do_report()` 前的
# 8 拍窗口 ⇒ 旧的"每拍覆盖"捕获把 0xb 改写成 0，整轮被误判 FAIL。
#
# 本用例把这两次写压到背靠背（第二条写紧接第一条），任何"首写获胜"语义缺失
# 的实现都会把捕获值改成 0。判据：TB 必须报 tohost=11（不是 0）。
#
# Build / run：bash verification/testcases/directed/tohost_first/run.sh
    .section .text.init
    .globl _start
_start:
    li   t0, 0x80001000
    li   a4, 11
    sw   a4, 0(t0)          /* 第一次写：结果 11（必须被捕获） */
    li   a5, 0
    sw   a5, 0(t0)          /* 紧随的第二次写：0（旧实现会覆盖捕获值） */
    li   t1, 0
    sw   t1, 0(t0)          /* 再补一拍，确保覆盖窗口必然命中 */
1:  j    1b
