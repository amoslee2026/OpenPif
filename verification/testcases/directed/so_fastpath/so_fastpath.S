# so_fastpath.S — SO_FASTPATH（STORE_ORDER 保守门 → I1 精确别名判定）对抗用例
#
# 结构（每个变体都相同）：一条"地址已知、数据未就绪"的更老 store 留在 MEM IQ，
# 后面跟一条就绪的年轻 load。
#   * store 的 base 早就绪（dispatch 时 src_ready[0]=1）⇒ 早期地址（EAD）可写；
#   * store 的 data 挂在一条 48 级依赖 ALU 链后面 ⇒ dispatch 后 ~40 拍才就绪，
#     store 在 IQ 里活足够久，EAD 有充分的可见窗口；
#   * 年轻 load 只依赖 base ⇒ 本拍就绪。
# **无分支**（8 次展开、累加后一次比较）：分支重定向会 flush 清掉 SQ 的早期地址
#   影子（D-1 既有语义）⇒ 有分支的版本会把 EAD 窗口打断，放行计数恒 0。
#
# 判据（由 run.sh 机检；2026-12-07 修订——默认 SO_FASTPATH 已翻 1，两档同值）：
#   ① 值正确：两棵树 tohost 都必须 = 0x5A5A（8 次累加等于 8×期望值）；
#   ② 别名变体（VAR 0..7）：两棵树 `[soface] rel_items == 0` —— 不允许越过
#      "更老且区间相交"的 store 放行（`alias_blk` 为观察量：被精确判定挡住的次数，
#      至少一树 > 0 才算精确判定在工作）；
#   ③ 不重叠变体（VAR 8）：`rel_items` **只记录不判定**（旧门不产生错值，而默认构建
#      已无“旧门”可对照）；只要求至少一树 > 0，证明精确放行路径存在。
#
# 变体（-DVAR=n）：
#   0 同地址、等宽：       sd 8B@0   / ld 8B@0        ⇒ 必须挡（值 = store 数据）
#   1 部分重叠·前向：      sd 8B@0   / lw 4B@4        ⇒ 必须挡（值 = store 高 32）
#   2 部分重叠·后向：      sw 4B@4   / ld 8B@0        ⇒ 必须挡（store 落在 load 内）
#   3 宽度不等 a：         sb 1B@0   / lw 4B@0        ⇒ 必须挡（1 字节覆盖 load 的 1 字节）
#   4 宽度不等 b：         sd 8B@0   / lhu 2B@4       ⇒ 必须挡（8B 覆盖 2B）
#   5 跨 4 KiB store：     sd 8B@4092 / lwu 4B@4096   ⇒ xpage ⇒ 必须挡（下一页页首）
#   6 跨 4 KiB 非对齐：    sw 4B@4093 / lbu 1B@4096   ⇒ xpage ⇒ 必须挡
#   7 页边界两侧（不跨）： sw 4B@4092 / lhu 2B@4094   ⇒ 必须挡（页内偏移比较的最右端）
#   8 不重叠对照：         sd 8B@0   / ld 8B@64       ⇒ 必须**放行**（值 = 内存旧值）
#
# 地址口径：.data 里的 `cold`/`buf` 在 0x8000_0000 页（可缓存 DRAM）；跨页用例的
#   base 用硬编码 0x8030_0000（DRAM 页首、RAM 初值 0）。**不要**用 `.align 12` 顶
#   .data：那会把整个 .data 挪到 0x8000_1000 —— sysmap 的 NC/Device 页，load 会走
#   单笔 nc 通路，判据被结构性挡住。
#ifndef VAR
#define VAR 0
#endif

    .section .text.init
    .globl _start
_start:
    la   s0, buf                 # store 的 base（可缓存 DRAM）
    li   s2, 0x80300000          # 跨页用例的页对齐 base（DRAM 页首，初值 0）
    li   t4, 0x80300FFC          # 页内偏移 4092（12 b 立即数装不下 ⇒ 用绝对地址）
    li   t5, 0x80301000          # 下一页页首（偏移 0）
    la   a0, cold
    # `la s0`/`li s2` 与 store 之间隔 ≥4 拍（6 宽 in-order dispatch）：base 早已写回，
    #   `src_ready[0]=1` 才会触发早期地址写（`g_so_ead`）。
    li   s3, -32
    .rept 24
    addi s3, s3, 1
    .endr
    ld   s1, 0(a0)               # s1 = 0x1122334455667788（冷 load）
    # 48 级依赖链：值不变（addi +0），只把 store 数据源的就绪时间推后 ~40 拍。
    .rept 48
    addi s1, s1, 0
    .endr
    li   s4, 0                   # 累加器

    .rept 8
#if VAR == 0
      sd   s1, 0(s0)             # store 8B @0
      ld   t0, 0(s0)             # 同地址 8B load
#elif VAR == 1
      sd   s1, 0(s0)             # store 8B @0
      lw   t0, 4(s0)             # load 落在 store 之内
#elif VAR == 2
      sw   s1, 4(s0)             # store 4B @4（落在 load 之内）
      ld   t0, 0(s0)             # load 8B 包住 store
#elif VAR == 3
      sb   s1, 0(s0)             # store 1B @0
      lw   t0, 0(s0)             # load 4B @0（只被覆盖 1 字节）
#elif VAR == 4
      sd   s1, 0(s0)             # store 8B @0
      lhu  t0, 4(s0)             # load 2B @4
#elif VAR == 5
      sd   s1, 0(t4)             # store 8B 跨 4 KiB（4092+8 = 4100 > 4096）
      lwu  t0, 0(t5)             # 下一页页首（= store 的高半）
#elif VAR == 6
      li   t3, 0xAAAAAAAA
      sw   t3, 1(t4)             # store 4B 非对齐、跨 4 KiB（4093+4 = 4097 > 4096）
      lbu  t0, 0(t5)             # 下一页页首的 1 字节 = store 的最高字节
#elif VAR == 7
      sw   s1, 0(t4)             # store 4B 恰好到页尾（4092+4 = 4096，不跨页）
      lhu  t0, 2(t4)             # 非对齐 load 2B，仍在本页内、与 store 重叠
#elif VAR == 8
      sd   s1, 0(s0)             # store 8B @0（与 load 不重叠）
      ld   t0, 64(s0)            # 年轻 load 8B @64：必须被**放行**
#endif
      add  s4, s4, t0            # 8 次累加（无分支 ⇒ 不打断 EAD 窗口）
    .endr

    # 期望值 = 8 × 单次 load 的期望（左移 3 位 = ×8，溢出按 64 位模运算，两侧同口径）
#if VAR == 0
    slli t1, s1, 3               # 8 × s1
#elif VAR == 1
    srli t1, s1, 32              # store 高 32 位
    slli t1, t1, 3
#elif VAR == 2
    li   t1, 0xDEADBEEF          # 低 32 位是内存旧值（见 .data 的 VAR==2 初值）
    slli t2, s1, 32              # store 写入的是 s1 的**低** 32 位 ⇒ 高半 = s1[31:0]
    srli t2, t2, 32
    slli t2, t2, 32
    or   t1, t1, t2
    slli t1, t1, 3
#elif VAR == 3
    andi t1, s1, 0xff            # 内存旧值(0) 的低 3 字节 + store 的低 1 字节
    slli t1, t1, 3
#elif VAR == 4
    srli t1, s1, 32
    slli t1, t1, 48
    srli t1, t1, 48              # s1[47:32]
    slli t1, t1, 3
#elif VAR == 5
    srli t1, s1, 32              # 下一页页首 4B = s1 高 32 位
    slli t1, t1, 3
#elif VAR == 6
    li   t1, 0xAA                # store 的最高字节
    slli t1, t1, 3
#elif VAR == 7
    srli t1, s1, 16
    slli t1, t1, 48
    srli t1, t1, 48              # s1[31:16]
    slli t1, t1, 3
#elif VAR == 8
    li   t1, 0                   # 内存旧值 = 0
#endif
    bne  s4, t1, fail

    li   t0, 0x80001000
    li   t1, 0x5A5A
    sd   t1, 0(t0)               # 全部正确
1:  j    1b

fail:
    li   t2, 0x80001000
    li   t3, 0xBAD0
    ori  t3, t3, VAR
    sd   t3, 0(t2)
2:  j    2b

    .section .data
    .align 3
cold:   .dword 0x1122334455667788
buf:
#if VAR == 2
    .dword 0x00000000DEADBEEF    # VAR2：load 的低 32 位取这里的旧值
#else
    .dword 0
#endif
    .zero 64                     # 到 71 字节（VAR8 的 load @64 读 0）
