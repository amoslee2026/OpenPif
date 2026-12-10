# m5_bpu —— 分支预测定向程序（core 级，RV64I，自校验）
#
# 用途：给 `utils/rtl_sim.sh --case m5_bpu` / `utils/regress.sh` 提供一段
# **架构可见**的定向程序，覆盖 BPU 的六类预测来源在真实取指流水上的行为：
#
#   loop:  后向条件分支          → BHT 方向预测 + BTB 目标（§7.2.4/§7.2.5）
#   call:  jal x1, add7          → BTB 的 call/ret 分类 + RAS push（§7.2.7）
#   ret:   jalr x0, 0(x1)        → RAS pop / 可能命中 L0BTB（§7.2.8）
#   ind:   jalr x0, 0(x9)        → IBP（§7.2.6）
#
# 自校验：acc 必须等于 8*(3+7) = 80；通过则 tohost(0x80001000) = 1，
# 否则写 0xDEAD（harness 打印 FAILCODE 0xdead）。
#
# 架构签名（0x80002000，32×32bit，与 `expected.txt` 逐字比对）：
#   sig[0] = acc = 80        —— 预测错/不落地预测会改变它
#   sig[1] = counter = 0     —— 后向分支走满 8 次
#   sig[2] = 0x0000_05a5     —— 「程序确实跑到这里」的标记
#   sig[3..31] = 0
# 分支预测只影响拍数、不影响架构状态，所以 ISS（无视预测器）产出的 golden 与
# RTL 签名必须一致 —— 这正是本用例「预测器不得改变架构结果」的判据。
#
# 构建：`m5_bpu.hex` 由 RISCV 工具链从本文件汇编（build.sh），`gen_hex.py`
# 用同一编码表独立生成一份，build.sh 交叉校验两者逐字节一致。

    .section .text
    .globl _start
_start:
    addi  x8, x0, 0             # acc = 0
    addi  x7, x0, 8             # counter = 8
loop:
    addi  x8, x8, 3             # acc += 3
    jal   x1, add7              # acc += 7，ra ← loop+8
    addi  x7, x7, -1
    bne   x7, x0, loop          # 后向条件分支（BHT/BTB）
    # ---- 间接跳转：跳过 3 条毒化指令 ----
    auipc x9, 0                 # x9 = 本条 PC
    addi  x9, x9, 24            # x9 = after（跳过 3 条 4B 毒化指令）
    jalr  x0, 0(x9)             # 间接跳转（IBP）
    addi  x8, x8, 1000          # poison
    addi  x8, x8, 1000          # poison
    addi  x8, x8, 1000          # poison
after:
    # ---- 自校验：acc == 80 ----
    addi  x6, x0, 80
    bne   x8, x6, fail          # 前向条件分支
    # ---- 架构签名（0x80002000）：写 3 个字，其余保持 0 ----
    lui   x5, 0x80002
    slli  x5, x5, 32
    srli  x5, x5, 32            # x5 = 0x80002000（signature 基址）
    sw    x8, 0(x5)             # sig[0] = acc   = 80
    sw    x7, 4(x5)             # sig[1] = counter = 0
    addi  x6, x0, 0x5a5
    sw    x6, 8(x5)             # sig[2] = 0x5a5（走到这里的标记）
    # RV64 的 lui 结果符号扩展到 64 位：lui 0x80002 = 0xFFFF_FFFF_8000_2000（负），
    # slli/srli 32 把它截成 0x0000_0000_8000_2000 —— RAM 里的 tohost 地址。
    lui   x5, 0x80001
    slli  x5, x5, 32
    srli  x5, x5, 32            # x5 = tohost = 0x80001000
    addi  x6, x0, 1
    sw    x6, 0(x5)             # tohost = 1 → PASS
halt:
    jal   x0, halt              # 自旋（harness 命中 tohost 即收尾）

add7:
    addi  x8, x8, 7
    jalr  x0, 0(x1)             # ret

fail:
    lui   x5, 0x80001
    slli  x5, x5, 32
    srli  x5, x5, 32
    lui   x6, 0xE               # 0xE000
    addi  x6, x6, -0x153        # 0xE000-0x153 = 0xDEAD
    sw    x6, 0(x5)             # tohost = 0xDEAD → FAILCODE
    jal   x0, halt
