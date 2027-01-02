#=============================================================================
# m5_llp_win.S —— F-23：LLP 分流窗口的**内核视角**定向用例（cluster 顶层）
#
# 拓扑（`verification/tb/unit/tb_openpif_cluster_llp.sv`，N_HART=2）:
#   `openpif_cluster` 参数 `LLP_EN=1`、`LLP_BASE_ADDR=0x0800_0000`、
#   `LLP_BASE_MASK=~0xFFFF`（上方位掩码，64 KiB 窗口
#   [0x0800_0000, 0x0800_FFFF]），运行期端口 `i_llp_base_{addr,mask}` 由 TB
#   驱动成**同一组值**（窗口同源，§2d-3 守卫不触发）。
#   两个 hart 跑同一份镜像，按 `mhartid` 分流：hart0 做访存与自检，hart1 只写
#   一个 alive 标记后自旋（验证两核共享同一 LLP 设备口时互不干扰）。
#
# 为什么用 cluster 顶层的 unit TB 而不是 regress 的 directed 路径:
#   1) `utils/regress.sh` 的 harness 固定例化 `openpif_core`（单核、无 LLP pad），
#      无法表达 `LLP_EN=1` 的 cluster 顶层与 `o_llp_*` AXI4 pad；
#   2) 本用例的**观测点**就是 cluster 顶层的 `llp_pad_*` / `pad_llp_*` 与
#      存储器通道（成员各自走哪条通路），软件只能看到数据，看不到通路。
#   故用例是「程序自检 + TB 侧通路判据」双判据，TB 在 `verification/testcases/directed/
#   m5_llp_win/run_m5_llp_win.sh` 里被调用。
#
# 地址选择（`openpif_params_pkg::SYSMAP_W0` / `SYSMAP_NC_W0`）:
#   * 0x0800_0000..0x08FF_FFFF 是 NC 窗口 ⑦（APB 哑写区）且属 SO 段 2
#     ⇒ `lsu_req_bypass=1`（拆分判据要求的 NC/Device 属性）；
#     其中 0x0800_0000..0x0800_FFFF 落在本用例的 LLP 窗口内 ⇒ 走 LLP pad；
#     0x0808_0000 在 LLP 窗口外 ⇒ 必须回 L1D/L2 NC 线性通路（TB 的哑设备）。
#   * signature 0x80002000 是 NC 窗口 ①（跨核可见，C1 无 L1 一致性）。
#
# 判据（程序内自检；不通过即写 tohost 失败码）:
#   T1 窗口内 NC load 的返回值 = TB 在 LLP 从设备预置的 16 B 行低 8 B
#      （0x1122_3344_5566_7788）⇒ 数据确实来自 LLP pad，而不是 L1D；
#   T2 窗口内 NC store → load 回读 = 写入值（0xAABB_CCDD_EEFF_0011）
#      ⇒ 写通道（AW/W/B）也走了 LLP pad；
#   T3 窗口外 NC store → load 回读 = 0（哑设备写丢弃、读恒 0）
#      ⇒ 该访问**没有**被误分流到 LLP pad（若误分流，TB 从设备会把写入值
#      原样回读，自检失败）；
#   T4 hart1 的 alive 标记（0x1234）可见 ⇒ 两核共享的 LLP 汇聚口不串数据。
#   全通过：sig[3]=0xF、tohost=1；任一失败：tohost=0xDEAD。
#
# 存储器映射（与 verification/tb/vcs/tb_openpif_cluster.sv 一致）:
#   0x8000_0000  程序/数据 RAM（1 MiB）
#   0x80002000  signature 区（32 × 32 bit）
#   0x80001000  tohost（写 1 = PASS）
#   0x0800_0000  NC/Device 窗口（LLP 窗口 = 前 64 KiB）
#
# 编译 / 生成 hex：
#   cd verification/testcases/directed/m5_llp_win && ./build.sh   # 需 $RISCV_PREFIX 或 PATH 中的 riscv64-unknown-elf-gcc
#
# @spec-ref: 集成手册 R2S1 §6.4.5 / 表 6.10（LLP 基址译码与客户端分流）
# @spec-ref: plan/ongoing/ledger_busl2.tsv 缺口 F-23
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ LLP_RD,   0x08000100          # 窗口内（64 KiB 窗口的低 256 B）
    .equ LLP_WR,   0x08000200          # 窗口内
    .equ NC_OUT,   0x08080000          # NC 窗口 ⑦ 内、**LLP 窗口外**

    .equ LLP_RD_DATA, 0x1122334455667788
    .equ LLP_WR_DATA, 0xAABBCCDDEEFF0011
    .equ NC_OUT_DATA, 0x5A5A5A5A5A5A5A5A
    .equ HART1_MARK,  0x1234

_start:
    csrr    s0, mhartid             # s0 = 本 hart 的 id
    li      t0, 2                   # 本 TB 是 N_HART=2
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000          # mhartid 越界：配置错误
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
2:  j       2b

1:
    li      t2, SIG_BASE
    bnez    s0, worker              # 非主核

# ---------------------------------------------------------------------------
# hart0：主核 —— 三条通路判据
# ---------------------------------------------------------------------------
    # ---- T1：窗口内 NC load（应来自 LLP pad）----
    li      t1, LLP_RD
    ld      a0, 0(t1)
    sd      a0, 0(t2)               # sig[0..1] = load 返回值
    li      a1, LLP_RD_DATA
    bne     a0, a1, fail

    # ---- T2：窗口内 NC store → load 回读（AW/W/B + AR/R 都过 LLP pad）----
    li      t1, LLP_WR
    li      a2, LLP_WR_DATA
    sd      a2, 0(t1)
    ld      a3, 0(t1)
    sd      a3, 8(t2)               # sig[2..3] = 回读值
    bne     a3, a2, fail

    # ---- T3：窗口外 NC store → load 回读（必须回 L1D 通路，读回 0）----
    li      t1, NC_OUT
    li      t3, NC_OUT_DATA
    sd      t3, 0(t1)
    ld      a4, 0(t1)
    sd      a4, 16(t2)              # sig[4..5] = 窗口外回读值（应为 0）
    bnez    a4, fail

    # ---- T4：hart1 alive 标记（跨核经 NC 窗口可见）----
    ld      a5, 32(t2)              # sig[8]
    li      a6, HART1_MARK
    bne     a5, a6, fail

    li      a0, 0xF
    sd      a0, 24(t2)              # sig[6] = 0xF：全部自检通过
    li      t1, TOHOST
    li      t0, 1
    sd      t0, 0(t1)
3:  j       3b

# ---------------------------------------------------------------------------
# hart1：从核 —— 只写 alive 标记后自旋
# ---------------------------------------------------------------------------
worker:
    li      t1, HART1_MARK
    sd      t1, 32(t2)              # sig[8] = 0x1234
4:  j       4b

# ---------------------------------------------------------------------------
# 失败出口：tohost = 0xDEAD
# ---------------------------------------------------------------------------
fail:
    li      t1, TOHOST
    li      t0, 0xDEAD
    sd      t0, 0(t1)
5:  j       5b
