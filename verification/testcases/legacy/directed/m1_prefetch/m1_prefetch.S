#=============================================================================
# m1_prefetch.S —— OPENPIF Zicbop 预取提示（prefetch.i / prefetch.r / prefetch.w）
#                   「NOP 退休」定向用例
#
# 目的（把「预取提示被当非法指令」这类缺陷钉死在 M1 出口）：
#   1) 三条预取在**门控关闭**（mxstatus.CUSTISAEE = 0，复位值）时也合法
#      —— Zicbop 属基础 ISA，不是厂商扩展，不受厂商门控；
#   2) 不产生任何异常（cause 2 也不允许）：装 mtvec 后全程 trap 计数必须为 0；
#   3) 不改架构状态：执行前后 5 个通用寄存器的哨兵值逐位相同，x0 仍为 0；
#   4) 不真的访存：基址取「必然越界/未映射」的值（0x0123_4567_89ab_cdef、
#      0xdead_beef_cafe_babe），若实现把提示变成真实 load/预取请求就会触发
#      访问错误（cause 5/7），本用例直接 FAIL；
#   5) 只按**形状**判定：opcode=0x13、funct3=110、rd=x0 的任意 imm12 都退休为
#      NOP（含 imm[11:5] 非零、imm12 为负的各种布局），偏移/选择子字段不参与
#      判定（两种 Zicbop 字段布局都覆盖）；
#   6) 预取**不是顺序点**：紧随其后的依赖运算必须正常执行（不 hang、不错序）。
#
# 说明：本核按规范把预取实现为完全 NOP（不发起 cache 预取请求），周期 1 拍、
# 与普通整数 ALU 指令同级；ISS 侧同样是 NOP，故 golden 由 ISS 直接生成。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；非 1 = FAIL）
#
# signature 期望（golden 由 ISS 生成 expected.txt，RTL 逐字比对）：
#   w0  哨兵校验和（0 = 5 个寄存器全部未变）
#   w1  紧随预取之后的依赖运算结果（0x0001_3574）
#   w2  trap 计数（0；任何 trap 都走 handler → 直接 FAIL，故恒为 0）
#   w3  x0 读回值（0）
#   w4..w15  未使用（保持 0）
#
# 编码取证（2026-11-13，厂商 A-900-gcc V2.8.1 / binutils 2.35，
#   `-march=rv64imafdc_zicbop_zfh_…`；汇编 + objdump 双向验证）：
#     prefetch.i 0(x5)     = 0x0002e013
#     prefetch.r 0(x5)     = 0x0012e013
#     prefetch.w 0(x5)     = 0x0032e013
#     prefetch.i 64(x5)    = 0x0402e013
#     prefetch.r 192(x10)  = 0x0c156013
#     prefetch.w 448(x11)  = 0x1c35e013
#   即该工具链把 offset 放在 imm[11:5]、把 i/r/w 选择子放在 imm[1:0]
#   （i=0 / r=1 / w=3）。详见 spec/ip/isa.md §1.6。
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m1_prefetch && ./build.sh
#
# @spec-ref: spec/ip/isa.md#16（Zicbop 预取 as-built）
# @spec-ref: RISC-V Unprivileged ISA 2.2（Zicbop：提示指令，可实现为 NOP）
# @spec-ref: spec/ip/exceptions.md#1.3（cause 2 / 5 / 7）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ FAIL_TRAP, ((1 << 16) | 2)     # 预取触发了异常：本用例判 FAIL

_start:
    la      t0, trap_handler            # mtvec 直连模式（mode = 0）
    csrw    mtvec, t0
    li      tp, SIG_BASE                # x4 = signature 基址

    # ---------- 哨兵：预取前后必须逐位不变 ----------
    li      x5,  0x0123456789abcdef     # 也是 prefetch 的基址寄存器
    li      x6,  0xfedcba9876543210
    li      x7,  -1
    li      a0,  0xdeadbeefcafebabe     # x10：prefetch.r 192(x10) 的基址
    li      a1,  0x800000000000         # x11：prefetch.w 448(x11) 的基址

    # ---------- 1) 三种预取（offset = 0；厂商 A 布局）----------
    .word   0x0002e013                  # prefetch.i 0(x5)
    .word   0x0012e013                  # prefetch.r 0(x5)
    .word   0x0032e013                  # prefetch.w 0(x5)

    # ---------- 2) 非零 offset + 不同基址（offset[11:5] 取值覆盖）----------
    .word   0x0402e013                  # prefetch.i 64(x5)
    .word   0x0c156013                  # prefetch.r 192(x10)
    .word   0x1c35e013                  # prefetch.w 448(x11)

    # ---------- 3) imm12 任意取值仍是 NOP（形状判定，不依赖字段布局）----------
    .word   0x0c02e013                  # imm[11:5] = 0b0000110（另一布局的字段位置）
    .word   0x7ff2e013                  # imm12 = 0x7ff（最大正偏移）
    .word   0x8002e013                  # imm12 = 0x800（符号位为 1）
    .word   0x00006013                  # prefetch.i 0(x0)：零地址也不得抛异常

    # ---------- 4) 紧随预取的依赖运算：证明按序退休、流水无副作用 ----------
    li      t3, 0x1000
    li      t4, 0x234
    add     t3, t3, t4                  # 0x1234
    slli    t4, t3, 4                   # 0x12340
    add     t3, t3, t4                  # 0x13574

    # ---------- 5) 哨兵校验：xor 累加后归一成 0/1 ----------
    li      a4, 0x0123456789abcdef
    xor     a4, a4, x5
    li      a5, 0xfedcba9876543210
    xor     a5, a5, x6
    or      a4, a4, a5
    li      a5, -1
    xor     a5, a5, x7
    or      a4, a4, a5
    li      a5, 0xdeadbeefcafebabe
    xor     a5, a5, x10
    or      a4, a4, a5
    li      a5, 0x800000000000
    xor     a5, a5, x11
    or      a4, a4, a5
    sltu    a4, zero, a4                # 0 = 全部未变

    # ---------- 6) 结果写入 signature ----------
    sd      a4,   0(tp)                 # w0：哨兵校验和
    sd      t3,   8(tp)                 # w1：依赖运算结果 0x13574
    sd      zero, 16(tp)                # w2：trap 计数恒为 0（有 trap 就 FAIL）
    mv      a5, zero                    # x0 读回
    sd      a5,  24(tp)                 # w3：x0 = 0

    # ---------- PASS ----------
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# trap handler：预取触发任何异常都说明「提示被当成了会出错的操作」→ 直接 FAIL。
#   只写 tohost 后自旋，不返回主流程（避免在错误现场继续跑）。
# ---------------------------------------------------------------------------
    .balign 4
trap_handler:
    li      t0, TOHOST
    li      t1, FAIL_TRAP
    sd      t1, 0(t0)
2:  j       2b
