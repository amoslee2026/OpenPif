# =============================================================================
# debug_dm.s — Debug Mode 全链路（JTAG → DTM → DMI → DM → hart）自检载体
#
# 覆盖的参考 TB 全量例域：`debug`（调试模式：halt/resume、dcsr/dpc、GPR 与
#   progbuf 访问、抽象命令）。官方 `debug` 例的程序本体就是 `c.j LOOP` 自环，
#   PASS/FAIL 由 TB 的调试序列给出；本用例用**自研镜像**承担同一角色，并把
#   判据收敛到 TB 侧同名检查表（tb_vendor_core.sv 的 dbg_check 序列）。
#
# 判据（由 TB 的调试序列判定，args.txt 打开 +dbg_case / +dbg_pb_mem）
#   · 程序必须退休到 `LOOP: c.j LOOP`（编码 0xA001）——TB 的 wait_loop 检这一点；
#   · DTMCS/IDCODE/BYPASS、dmstatus/dmcontrol、hartinfo、abstractcs、command、
#     abstractauto、sbcs、compid、halt→GPR 读写→resume 等逐项由 TB 校验；
#   · 程序本身不写 tohost、不退出：halt 后被 DM 反复访问，最后 resume 回自环。
#
# 为什么这里不写 tohost=1：调试入口必须由 DM 的 haltreq 触发（软件 ebreak 走
#   的是异常路径，不是 Debug Mode）；PASS 只能由 TB 观察到 DM 交互序列得出。
#
# @spec-ref spec/ip/debug.md（DM/DTM/DMI 寄存器与抽象命令）
# @spec-ref spec/design/mas_debug.md §7.5（调试壳接线与自检序列）
# =============================================================================
  .text
  .global main
main:
  # 进入不可退出的自环：c.j 到自身（offset 0 ⇒ 0xA001），TB 的 wait_loop 认这条。
  # 不用 nop 填充，避免退休流里出现非 0xA001 的指令干扰 "程序到达 LOOP" 判据。
  .align 2
LOOP:
  c.j     LOOP
