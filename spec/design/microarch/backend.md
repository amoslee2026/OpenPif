---
title: "OpenPif（原 OPENPIF）后端发射与执行单元微架构（backend）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [issue, iq, prf, bypass, alu, mul, div, wakeup, replay]
related_docs:
  - ../architecture.md
  - interface.md
  - rename_dispatch.md
  - memory.md
  - system.md
section_meta: []
---

# 后端发射与执行单元微架构

| 我需要… | 章节 |
|---|---|
| block 边界与量化目标 | §1 |
| 模块、文件路径与端口 | §2 |
| IQ 分区、表项、age matrix、8 口选择、PRF 读口与 bypass | §3–§4 |
| ALU/BR/AGU、MUL、DIV、FPU/FMA/FDSU | §5 |
| 唤醒时序与 replay、分支重定向 | §6–§7 |
| CSR/fence/AMO 串行执行 | §8 |
| 异常字段 / 结构冒险 / PMU / 验证 | §9–§12 |
| 未决项与契约变更 | §13、文末 |

## 1 Block 范围

输入 `R2` dispatch 的 6 uop/拍（`uop_t` 见 interface.md §4）；输出 `M1` 末 8 写口 WB（6 int + 2 fp）、`E1` 末重定向、`W1` 退休所需的 `completed`/`exc_*`。
本 block 独占 `I1`（选择/唤醒）、`I2`（PRF 读 + bypass）、`E1`/`E2`/`M1`（执行与广播）；退休与异常提交属 ROB/system。

| 量化项 | 值 | 依据 |
|---|---|---|
| 发射端口 | 8：3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU/FMA + 2 AGU；8 槽/拍，受 `CORE_WIDTH=6` 限制 ≤6 uop/拍 | architecture §4（`ISSUE_PORTS=8`） |
| IQ | int 128（ALU 48/MUL-DIV 16/BR 64）、fp 40、mem 96（2 lane × 48） | architecture §4 |
| PRF | int 288×64（**8 个双源读组/16 读口**：rp0–rp6 服务 P0–P4/P6/P7，第 8 组 s0 = P5 的整数源（`fcvt.*.{w,wu,lu,l}`/`fmv.*.x`，I-10d）；8 写口：`w0`–`w5` 使用、`w6`/`w7` 预留）、fp 160×64（4 读口：fs1/fs2/fs3/FP store 数据、2 写口） | architecture §4 / `PRF_INT_ENTRIES=288`、`PRF_FP_ENTRIES=160` |
| WB | 8（int `w0`–`w5`：3 ALU + ALU/BR + MUL/DIV + load 数据；fp `fw0`/`fw1`） | architecture §3 |
| 分支重定向 / load-to-use | 10 cycles / 4 cycles | architecture §3 |

选择原则：`I1` 只做「最老就绪优先」纯选择，不做延迟修正；延迟正确性由 §6 的 wakeup/replay 契约保证。
每个可变延迟单元 MUST 在 §5 声明 flush/replay 契约。

## 2 模块划分、文件路径与端口

| 模块 | 文件（相对 `rtl/`） | 职责 | 关键参数 |
|---|---|---|---|
| `openpif_iq_int` / `_iq_fp` / `_iq_mem` | `issue/openpif_iq_{int,fp,mem}.sv` | int 三子队列（48/16/64）、fp 队列（FMA/转换/除法共享）、mem 队列（2 lane 组发射），含 age matrix 与 wakeup 匹配 | 128 / 40 / 96 项 × 204 bit |
| `openpif_issue_sel` | `issue/openpif_issue_sel.sv` | 8 口选择树、PRF 读组仲裁、`port_deny` | 8 grant/拍 |
| `openpif_wakeup_bus` | `issue/openpif_wakeup_bus.sv` | 8 广播（6 int + 2 fp）、deadline 检查、`replay` 脉冲 | 8 条/拍 |
| `openpif_prf_int` / `_prf_fp` | `exec/openpif_prf_int.sv`, `exec/openpif_prf_fp.sv` | 物理寄存器堆，写优先读 | 288×64 / 160×64 |
| `openpif_bypass` | `exec/openpif_bypass.sv` | `I2` 末每操作数 8 源 mux + `E1` 入口 3 源直通 | 8 端口（6 int + 2 fp） |
| `openpif_ex_alu` / `_branch` / `_agu` | `exec/openpif_ex_{alu,branch,agu}.sv` | 整数运算、分支条件与目标、2 lane 地址 | 均 1 级 |
| `openpif_ex_mul` | `exec/openpif_ex_mul.sv` | 64×64 Booth + Wallace | 3 级，1/拍 |
| `openpif_ex_div` | `exec/openpif_ex_div.sv` | 基 16 SRT，1..16 拍迭代 | 1 条在飞 |
| `openpif_ex_fpu` | `exec/openpif_ex_fpu.sv` | FALU + FMAU + 转换/比较/符号注入 | 3–4 级 |
| `openpif_ex_fdsu` | `exec/openpif_ex_fdsu.sv` | FDIV/FSQRT 迭代 | 1 条在飞 |
| `openpif_ex_sys` | `exec/openpif_ex_sys.sv` | CSR 读写、fence/fence.i/SYNC、mret/sret | 串行 |
| `openpif_redirect` | `exec/openpif_redirect.sv` | 最老 mispredict 仲裁、`flush` 辐射 | 1 条/拍 |

端口契约（`i` 输入 / `o` 输出；位宽见 `openpif_params_pkg.sv`）：

| 模块 | 端口 |
|---|---|
| `iq_*` | i: `disp_valid[5:0]`, `disp_uop[5:0]`, `wakeup_tag[7:0]`, `wakeup_cyc[7:0]`, `wakeup_ok[7:0]`, `grant_ack[7:0]`, `flush`; o: `entry_ready_vec`, `full[2:0]`, `credit[2:0]`, `age_vec` |
| `issue_sel` | i: `ready_vec[263:0]`, `prf_rd_busy`, `lsu_port_free[1:0]`, `amo_slot_free`, `flush`; o: `grant[7:0]`, `grant_tag[7:0]`, `port_deny[7:0]`, `replay[7:0]` |
| `wakeup_bus` | i: `wb_valid[7:0]`, `wb_tag[7:0]`, `ex_done[7:0]`, `wb_cyc[7:0]`, `flush`; o: `wakeup_tag[7:0]`, `wakeup_cyc[7:0]`, `cancel_mask[263:0]`, `replay_pulse[7:0]`。**as-built**：cancel/replay 不做 264 bit 掩码，而是**单 tag 广播**（`cxl_ok/cxl_tag`、`pulse_ok/pulse_tag`，tag = 目的 preg），由每个分区按 `src_preg` 自带比较——下表的 `cancel_mask`/`replay_pulse[7:0]` 是这层语义的逻辑等价物（§6.3.1） |
| `prf_int` / `prf_fp` | i: `rd_en[6:0]`/`rd_en[1:0]`, `rd_preg[.][1:0]`, `wr_en[5:0]`/`wr_en[1:0]`, `wr_preg`, `wr_data`, `wr_fflags`; o: `rd_data[.][1:0]`, `wr_busy`, `rd_fflags[1:0]` |
| `bypass` | i: `rd_data[6:0][1:0]`, `wb_valid[7:0]`, `wb_tag[7:0]`, `wb_data[7:0]`, `e1_result[3:0]`, `src_preg[2:0]`; o: `operand_a/b[7:0]`, `bypass_hit[7:0]` |
| `ex_mul` / `ex_div` | i: `op_valid`, `op_a/op_b[63:0]`, `op[2:0]`, `kill`; o: `res_valid`, `res[63:0]`, `iter_cnt[4:0]`, `pipe_busy` |
| `ex_fpu` / `ex_fdsu` | i: `op_valid`, `op_a/op_b/op_c[63:0]`, `rm[2:0]`, `op[4:0]`, `kill`; o: `res_valid`, `res[63:0]`, `fflags[4:0]`, `busy` |
| `ex_agu` / `ex_sys` / `redirect` | i: `op_valid[1:0]`, `base/offset[63:0]`, `is_store[1:0]`, `csr_addr[11:0]`, `csr_op[1:0]`, `src[63:0]`, `is_rob_head`, `sq_empty`, `br_misp`, `br_id[1:0]`, `br_target[38:0]`, `br_rob_tag[7:0]`; o: `addr_valid[1:0]`, `vaddr[63:0]`, `cross4k[1:0]`, `csr_rdata/csr_wdata[63:0]`, `ser_req`, `ser_done`, `fence_req`, `fence_ack`, `redirect_valid`, `redirect_pc`, `redirect_br_id`, `flush_mask[263:0]` |

## 3 IQ 分区、表项与选择逻辑

**3.1 分区与端口映射**

| 端口 | FU | IQ 源 | PRF 读组 | WB 口 |
|---|---|---|---|---|
| `P0` / `P1` / `P2` | ALU0 / ALU1 / ALU2 | int-IQ ALU 48 | `rp0` / `rp1` / `rp2` | `w0` / `w1` / `w2` |
| `P3` | ALU/BR + CSR/SYS | int-IQ BR 64（CSR/SYS 共享） | `rp3` | `w3` |
| `P4` | MUL/DIV | int-IQ MUL-DIV 16 | `rp4` | `w4` |
| `P5` | FPU/FMA/FDSU | fp-IQ 40 | `fp0`/`fp1`/`fp2`（= `fs1`/`fs2`/`fs3`；`fs3` 仅 FMA）+ `rp7.s0`（整数源，仅 `fcvt.*.{w,wu,l,lu}`/`fmv.*.x`） | `fw0`（FP 目的）/ `w5`（整数目的：feq/flt/fle、fclass、fmv.x、fcvt.f2i/f2u，与 LSU 仲裁） |
| `P6` / `P7` | AGU lane0 / lane1 | mem-IQ 96（2 lane × 48） | `rp5` / `rp6` | `w5`（LSU 驱动，两 lane 合 1） |

`P6`/`P7` 双 lane 使 LSU 每拍接收 ≤2 mem uop（lane0 优先 load，lane1 接受 load/store）；配合 `1 store/cycle` 提交级，实现 architecture §4/D-05 的「2 load + 2 store 发射」＝2 拍内 2 load + 2 store，稳态 2 mem uop/拍。
`P5` 每拍只服务 1 个 fp uop，`FDSU` 占用期 `P5` 阻塞（§5.5）。
FP store（`P6`/`P7`，`fu=LSU`）的数据源读第 4 个 fp 读口 `fp3`；因为 `P5`(FP) 与 `P6`/`P7`(MEM)
可同拍发射（`issue_top` 单 IQ 8 grant），`fp3` 不能与 `fs2` 复用。

**P5 的两条完成 lane（I-10b / I-10f）**：`P5` 的 uop 按**目的寄存器类**分两条 lane 写回，
`fpu_top` 的 `fp_occ`/`int_occ` 两张写口预约表一一对应：
| 完成源 | lane | PRF 写口 | 说明 |
|---|---|---|---|
| FP 目的结果（fadd/fmul/fma/fdiv/fsqrt/fcvt.i2f/f2f/mv.fx） | `fw0` | fp `w0` | 固定延迟，`fpu_top` 预约 |
| 整数目的结果（feq/flt/fle、fclass、fmv.x、fcvt.f2i/f2u） | `w5` | int `w5` | 抢 LSU 的 int lane；LSU 完成项留在 FIFO 头不弹出，下一拍重放（无损） |
| FP load（`P6`/`P7` 的 `fld/flw`） | `fw1` | fp `w1` | 两 lane 的 FP load 先入 8 深完成 FIFO，再每拍 1 条出队 ⇒ 同拍两条 `fld` 不丢 |
`w5` 被 `fpu_top.int_wb_*` 抢占的拍不消耗 LSU FIFO 信用（`lsu_fifo_pop` 门控），
FP-load FIFO 的余量并入 `lsu_wb_accept_ok`，所以两条路径都**没有静默丢弃**。
FP store 仍单口（`fpu_top` 单 `fp_st_*`）：同拍第二条 FP store 由 MEM lane1 的
`issue_ready` 反压回 IQ，不靠断言兜底。

**3.2 表项布局（每项 204 bit；`ftq_id` 3→4 bit 后 +1 b）**

| 字段 | 宽 | 说明 |
|---|---|---|
| `valid` / `rob_tag` | 1 / 8 | 占用位；`flush` 比较 |
| `fu` / `iq_tag` | 4 / 6 | ALU/MUL/DIV/BR/FPU/FMA/FDSU/LSU/CSR/SYS/AMO；分区内索引 |
| `src_preg[2:0]` / `src_ready` / `src_cyc[2:0]` | 3×9 / 3 / 3×3 | 物理源号（`x0` 固定零寄存器）；影子就绪位；deadline 低 3 位 |
| `dst_preg` / `imm` | 9 / 64 | 广播标签；立即数或分支偏移（fp 项复用低 32 bit） |
| `pc` / `pred_lat` / `replay_pri` | 39 / 4 / 1 | `VA_W`；dispatch 按 `fu` 填的预测延迟；1 = 视为最老 |
| `is_load` / `is_store` / `amo_op` / `mem_size` / `unsigned` | 1/1/5/2/1 | mem 分区与 LSU 译码复用 |
| `br_mask` / `br_id` | 16 / 3 | 32 B 组内半字 taken 掩码 / checkpoint 标签（`BR_ID_W=3`，8 个 checkpoint，CKPT 4→8 后 +1 b） |

容量：int 128×204 b = 26,112 b ≈ 25.5 Kb，fp 40×204 b = 8,160 b ≈ 8.0 Kb，mem 96×204 b = 19,584 b ≈ 19.1 Kb，合计 53,856 b ≈ 52.6 Kb（项宽 204 = 203 + `ftq_id` 增量 1）。

**3.3 age matrix vs FIFO + collapse**

| 维度 | age matrix（选中） | FIFO + collapse |
|---|---|---|
| 选择 / 唤醒后重排 / 附加状态 | 每拍全比较；只置 `src_ready`，不移动；age 位 = n(n−1)/2（int 128 ⇒ 8,128 b、fp 40 ⇒ 780 b、mem 96 ⇒ 4,560 b，合计 13,468 b + 段间矩阵 46 b = 13,514 b ≈ 13.2 Kb） | 头部可见；需有序插入或允许乱序；无附加状态 |
| `flush` / replay 优先 | 清 `valid` 1 拍；`replay_pri` O(1) 插队 | 指针回退需断链；插回头部破坏 FIFO |
| 时序 | 段内 4 级 NAND × 8 轮 peel ≈ 26 级 | 128 项组合移位 ≈ 30+ 级 |

决策：**age matrix + 16 项分段**（int 8 段、fp 3 段、mem 6 段；段间二级矩阵按各队列段数取 C(n,2) ⇒ 28/3/15 b）。就绪位是「推测置位、可清零」，collapse 会反复搬移；`replay_pri` 需 O(1) 插队；深度 ≈26 级满足 interface.md §6 的 `I1` 预算。

**3.4 选择逻辑与仲裁**（8 轮 peel，纯组合）

```text
ready_vec[i] = valid[i] && &src_ready[i] && (deadline_ok[i] || !spec[i])
for k in 0..7: w = oldest(ready_vec & ~granted)      # 段内前缀编码 → 段间二级编码
              grant[k] = !port_conflict(w,k); port_deny[k] = port_conflict(w,k)
```

1. `replay_pri` 项全局绝对优先（等价最老）；分区内最老优先；`P0`–`P4`、`P6`/`P7` 各用独立读组（`rp0`–`rp6`），跨端口无 PRF 冲突。
2. `P4` 上 MUL 与 DIV 共用 1 个发射口且 DIV 单条在飞：`pipe_busy` 期间 `P4` 不再接受新的 MUL/DIV，项留在 IQ，不计 `replay`（非冲突拒绝）。
3. `P6`/`P7` 同拍两请求：lane0 取最老 load，lane1 取次老项（可为 store）；`lsu_port_free!=2'b11` 时多出项 `port_deny`，不 replay。
4. **保守内存序（无 MDP，仅 MEM 分区 `STORE_ORDER=1`）**：若 IQ 里存在**更老**的、尚未发射的 store，则"读旧值型"访存不参与选择 —— 谓词为
   `block(i) = ∃j(valid_j ∧ store_j ∧ po_j < po_i) ∧ (¬store_i ∨ amo_i)`
   （`po` = dispatch 16 bit 顺序键；`amo` = `amo_op != AMO_NONE`，AMO/LR/SC 在 decode 里 `is_store=1`，但读旧值同样必须等更老 store 进 SQ）。见 memory.md §8。
5. **NC 同拍仲裁（I-74，`openpif_issue_nc_arb`）**：LSU 的 nc 通路一次只受理一笔事务
   （`nc_req_v` 单口 + `ncld_pend_q` 只存一条），而 nc 属性要到**发射拍**才由 AGU
   地址 + sysmap PMA 译出，IQ 自己看不见。若 IQ 按"最老优先"选出的两条 mem 候选
   都落 nc，它们会同拍进 E1/E2/M1，M1 只发 lane0 的请求 ⇒ lane1 静默丢弃、其 ROB
   项永不完成（实测 m5_axi_full 挂死）。故在 `core_top` 的 `lsu_issue_mask[1]`
   上加一条与 LSU `cand.nc` 同源的判据：
   `lane1_ok = ¬(valid[0] ∧ nc(0) ∧ valid[1] ∧ nc(1))`，`nc(l) = ¬pma.c ∨ pma.so`
   （地址 = base + imm 截 `VA_W`，PMA 用同一份 sysmap 表）。
   更年轻的 lane1 留在 IQ，下一拍成为 lane0 的老大项；此刻 `nc_gate` 已被 lane0
   的 nc op 拉起，它自然等 nc 通路排空 —— 即"**最老 nc op 先独占 nc 通路**"。
   只有一条是 nc 时不压（保持 2 mem/cycle：两条 cacheable、或 cacheable+nc 同拍都发）。
   单元用例：`verification/tb/unit/issue/tb_iq_nc_order.sv`（`MUT=no-nc-arb` 必须 FAIL）。

## 4 PRF 读口与 bypass 网络

| 资源 | 物理实现 | 服务对象 / 冲突规则 |
|---|---|---|
| `rp0..rp4` | 各 2 个 64-bit 读口 | `P0`–`P4`（3 ALU + ALU/BR + MUL/DIV），专用不共享 |
| `rp5` / `rp6` | 各 2 个 64-bit 读口 | AGU lane0 / lane1，互不共享 |
| `rp7` | 2 个 64-bit 读口（只用 s0） | `P5` 的整数源（`fcvt.*.{w,wu,l,lu}`/`fmv.*.x` 的 `rs1`）；s1 恒 `rd_en=0`，留给未来第二整数源 |
| `fp0` / `fp1` / `fp2` | 各 1 个 64-bit 读口 | `P5` 的 `fs1` / `fs2` / `fs3`（FMA 第三源，非 FMA 不读） |
| `fp3` | 1 个 64-bit 读口 | FP store 数据（`P6`/`P7` 的 `fs2`），与 `P5` 同拍无冲突 |
| `w0..w5` | 8 个 int 写口（`w6`/`w7` 预留） | `P0`–`P3` 结果（`w0`–`w3`）；`w4` = MUL/DIV；`w5` = LSU load/AMO 数据 ∪ `P5` 整数目的结果（FPU 优先，LSU 留在 FIFO） |
| `fw0` / `fw1` | 2 个 fp 写口 | `P5` fp 目的结果（含 `fflags` side-band）；FP-load 完成 FIFO 的出队项 |

「8 int 读口」指 8 个**逻辑双源读组**，物理为 16 个 64-bit 读口（`src0/src1` 同拍读出；
第 8 组 `rp7` 只接 `P5` 的整数源，s1 空置）；写口 6 int（在用的 `w0`–`w5`）+ 2 fp = 8，
与 architecture §3 的「WB 8 写口」一致（architecture §4 的读口口径见 §13）。
`w5` 是同一条 int 写总线的**两个来源**（LSU / FPU 整数目的），由 `core_top` 按
"FPU 有结果就让路"仲裁，LSU 侧无损失（FIFO 不弹出）。
`I2` bypass 单拍完成、不新增流水级：

| 源 | 覆盖 | 用途 |
|---|---|---|
| `wb_int[5:0]` | `M1` 末广播的 6 个 int 结果 | ALU/MUL/DIV/CSR/load 通用转发 |
| `wb_fp[1:0]` | `M1` 末广播的 2 个 fp 结果 | FP 链、fp store 数据 |
| `e1_res[3:0]` | 当拍 `E1` 组合结果（`P0`–`P3`） | ALU 1 拍背靠背（`FIX-1`） |

`e1_res` 直通是最紧路径（ALU 输出 → bypass mux → 操作数寄存器 ≈18 级门），仅覆盖 `FIX-1`，不扩展到 MUL/FP 结果。

预算登记（I-60）：SIM-only 的 `openpif_prf_shadow`（镜像上述真实写口做陈旧操作数与同拍读写检查，整段在 `ifndef SYNTHESIS` 内）在 `spec/design/timing_budget.json` 登记为 0 ps / 0 级、`closed=true`，不进综合网表。
**同拍消费约束（w0..w4 vs w5）与适用范围（2026-11-24 更新）**：上面这些旁路进的是
**发射口操作数**（`rd_data_o`）。同拍"就绪"的唯一来源是 `w5`（LSU 整数写回拍，
`issue_top` 的 `wake_early`），`exec_top` 的 I-7 把 `int_wr_data[5]` 覆盖进 `rd_data_o`
（`rd_fwd_hit` 与 `int_wr_en[5]` 同源）。

* **允许的分区**：`ALU` / `MULDIV` / `MEM`（整数消费者全体）。此前文档写的
  "另一个源可能正被 `w0..w4` 写入 ⇒ 读到旧值"**在结构上不会发生**：某源的寄存
  `rdy` 为 1 ⇒ 该 preg 的生产者已在 **≤ T-1** 拍写回（preg 在飞唯一，rename 的
  就绪表按 wb 广播置位），因此 T 拍的 PRF 读一定拿到已落盘的值；`prf_shadow` 的
  `STALE-READ`/`BYPASS-MISMATCH` 校验在三份整核仿真（CoreMark i1/i4/i10、
  参考 TB 全量例）中 0 次，`wb_dead_tag`/flush 掩码与 IQ 早唤醒同源（`int_wr_en[5]`）。
* **禁止的分区**：`BR`（含 `CSR/SYS`）。本核分支在**发射拍**解析并直接产生 flush，
  而 lane5 的写使能又受 `flush_i` 门控 ⇒ 若 P3 也能被同拍唤醒/前递，就形成真实
  组合环 `int_wr_en[5] → rd_data[3] → 分支结果 → flush → int_wr_en[5]`。故
  `u_br` 的 `EARLY_WAKE` 恒 0，且 `exec_top` 的前递显式排除 P3 组
  （`rd_fwd_hit[g][s]` 的 `g != 3`）。分支消费者回到"写回下一拍发射"。
* **掩码宽度**：同拍唤醒只需 1 bit（`wake_early_i`）。此前是 8 bit 掩码
  `wake_early_ok_i[7:0]`，其中 7 位恒 0、却要对每个 IQ 项做 8 组比较；收窄后
  省 7 组比较器，也把整条写回向量从选择逻辑的组合图里摘掉。
* **代价/收口**：`wake_early` 与选择逻辑互为因果，Verilator 会报一条 `UNOPTFLAT`
  （经 core `alu_a`/`wb8_valid`/`rob_wb_valid` 与 `wb_arb` `eff` 的宽向量合并形成）。
  已实测无效的替代（`split_var` 六处、去重链摘除）见 `rtl/issue/openpif_issue_top.sv`
  的局部豁免注释；该豁免**待 DC link `check_design.rpt` 复核**，若报
  `combinational loop` 则必须改为结构拆分。

**历史 A/B（口径：2026-11-20 F4 树 + LB，保留作 provenance）**：当时把同拍就绪放开到
ALU/MD/BR 后 hp10 CRC `0x5b73`（golden `0xfcaf`），`+qy_probe` 证明 load 的 base 值
正确、出错的是"另一个源"；当时的实现**没有**现在的三条前提（① BR 不参与、② 前递
排除 P3、③ `w1` 同拍唤醒的下游契约），也没有 I-173 的两处修复，故该结论不适用于
当前实现。当时的 MEM-only 实测与 F4+BTB2 基线完全相同（i1 333,701 / hp10 2,818,810 /
score 3.5475，CRC `0xe714`/`0xfcaf`），据此曾把 `LD_USE_BYPASS` 默认关掉。

> 数据口径（provenance）：上段 `2,818,810 / 3.5475` 与 `2,850,211 / 3.5085` 都是
> **那两棵树**的绝对拍数。当前主线（`5f7a82bd8` + 本波补丁）实测见
> `logs/perf/rtl/ipfix3-i10/coremark.json`（`2,098,051 拍 / score 4.7663 / CRC 0xfcaf`）。

**I-173（同拍唤醒放大的既有死锁）**：把 load 写回提前一拍后，任何"取指异常 uop 成串
派发"都会命中两处既有缺陷并**确定性死锁**（ROB head 的 IQ 项被覆盖）：
① `dispatch` 的分区记账曾是一份 `fu_to_part` 的本地拷贝、缺 `FU_NOP`（按 MEM 记账
却落 ALU 分区）；② IQ 分配扫描在"派发条数 > 空槽数"时把未分配 lane 写到默认槽 0。
修法见 `rename_dispatch.md` §"派发信用与空槽不变量"（异常 uop 不进 IQ、`fu_to_part`
单一真源、`wr_ok` 保护 + 断言）。
> 数据口径（provenance）：上段是 **2026-11-20 F4 树**的历史 A/B，`2,818,810 / 3.5475`
> 是**那棵树（= 上游基线）**的绝对拍数，不是当前 RTL 值。当前 HEAD（`573566c3e`）为
> `2,850,211 拍 / score 3.5085 / IPC 1.0498`，见 `reports/experiment/openpif-perf-20261124.md`
> 与 `logs/perf/rtl/latest/coremark.json`；两档相对结论（同拍数、无增量收益）不变。

## 5 执行单元

**5.1 延迟表**（issue-to-issue 距离 = 生产者 `I1` 拍号到消费者 `I1` 拍号）

| 操作类 | 阶段 | 距离 | 手册 §3.1.2 | 结果来源 |
|---|---|---|---|---|
| ALU/移位/比较/LUI/AUIPC、BR/JAL/JALR、AGU 地址 | `E1` | 1 | — | `e1_res` 直通 |
| load（L1D hit） | `E1`/`E2`/`M1` | 4 | —（architecture §3 = 4） | `w5` |
| MUL/MULH/MULHSU/MULHU/MULW | `E1`/`E2`/`M1` | 4 | 4（p.45） | `w4` |
| DIV/DIVU；DIVW/DIVUW | `E1..E20`；`E1..E12` | 3–20；3–12 | 3–20；3–12（p.45） | `w4` |
| CSR 读（CSRRW/S/C）；AMO（不含 miss） | `E1`/`E2`/`M1` | 4；4 | — | `w3`；`w5` |
| FADD/FSUB | `I2`+共享迭代 10 步 | **11**（吞吐 1/11） | 手册 3（p.47）— **受控偏离** | 1-05 迭代通路；偏离表见 `fpu_vector.md §3.3` |
| FMUL（h/bf/s/d） | `I2`+radix-4 Booth 每位一拍+尾段 7 步 | **14/13/21/35** | 手册 3（p.47）— **受控偏离** | 同上 |
| FSGNJ/FMIN/FMAX/转换/比较/FMV | `E1`/`E2`/`M1` | 4 | 3（p.47） | `w5`（as-built 4 拍） |
| FMA/FMSUB/FNMADD/FNMSUB | `E1`/`E2`/`M1` | 4 | 4（p.47） | `fw0` |
| FDIV.S/FSQRT.S；FDIV.H/FSQRT.H；FDIV.D/FSQRT.D | `E1..E14`；`E1..E11`；`E1..E24` | 8–14；8–11；16–24 | 8–14、8–11（p.47/p.55）；D 未列 [INFERENCE] | `fw0` |
| fence/fence.i/SYNC/mret/sret | `E1` + drain | §8 | — | 不写 PRF |

**5.2 ALU / BR / AGU（`E1`，1 拍）**
`ex_alu` 做 64-bit 加减/逻辑/移位/比较/`LUI`/`AUIPC`；`ex_branch` 做条件与目标加法，同拍产出 `br_misp`/`br_target`/`br_id`；`ex_agu` 双 lane 做 `base+offset` 与 `cross4k`（跨 4 KB 由 LSU 拆两次访问，计入手册 p.167 事件 0x17）。
flush 契约：结果寄存后若同拍 `flush` 且 `rob_tag` 在辐射范围内，写口与广播一起取消（`flush_mask` 门控写使能）；PRF 不需回滚，目的物理寄存器尚未架构可见。

**5.3 MUL（3 级流水，1/拍吞吐，距离 4，无 replay）**
`E1` Booth 基 4 编码 + 17 个部分积；`E2` Wallace 4:2 压缩到 2 个 128-bit 操作数；`M1` 128-bit CPA、`MULW` 截断、写 `w4` 并广播。
支持 16×16／32×32／64×64（OpenPif §2.2.3，p.38）：窄乘在 `E1` 完成部分积、`E2` 高位填 0，**延迟不变**。
flush 契约：只清 `E2`/`M1` 的 `valid`，无内部状态，1 拍排空。

CLMUL（Zbc，I-60）：`openpif_clmul` 在 `E1` 组合给出完整 128 bit 无进位积（64 行掩码 + 6 级 XOR 归约，无进位链），由 `openpif_mul` 在 `E1` 末打拍，`clmul/clmulh/clmulr` 分别取 `P[63:0]`/`P[127:64]`/`P[126:63]`，延迟随 MUL 不变；预算 400 ps / 10 级已登记在 `spec/design/timing_budget.json`，DC 需确认它与 Booth 部分积折叠路径叠加后仍满足 `E1`。

**XTheadMac 的累加数晚旁路（I-584，2026-12-02 as-built，`D-MDU-01`）**：`mula/muls/mulaw/mulsw/mulah/mulsh` 的累加数（第三源 `issue_c_i`）不再要求发射拍就读到新值。`openpif_mul` 用 `issue_c_preg_i`（= `uop_t.src_preg[2]`，换名后是链上的 `P_{k-1}`，**不是**消费者自己的 `dst_preg`）在 **E2 捕获**与 **M1 累加输入**两处与 w4 寄存器 `wb_q.dst_preg` 比较，命中即用 `wb_q.data` 替换累加数（`+18` FF、两级 64 b 2:1 mux，**不加拍**、`wb_o.valid` 拍号与 `issue_ready_o` 均不变）。由此累加相关消费者的发射间隔可到 **1 拍**（间隔 2 拍命中 E2 窗口，≥3 拍走发射口 w4 前递 / PRF），兑现手册「累加数相关性 1 周期」（`spec/ip/isa.md §2.7`）。CMOV 的第三源在 `E1` 组合选择里就要用，**不接**晚旁路。回退宏 `QY_MAC_NO_LATE_ACC`（`-D` 后与改动前逐位相同）。核级可见还需 IQ 对 `src_preg[2]` 提前唤醒（本仓挂账，见 `reports/experiment/mac-accum-1cyc-20261202.md` §6）。

**5.4 DIV（基 16 SRT，可变延迟，可 flush）**
`iter = clamp(ceil((64-clz|dividend|)/4), 1, 16)`（32 位操作 `iter ≤ 8`），每拍 4 位商；距离 = `iter + 4`（setup 1 + 递推 + 终结 2 + pack 1），DIV/DIVU 落在 3–20、DIVW/DIVUW 落在 3–12，与手册 p.45 一致。
1 条在飞；`busy` 期 `P4` 的 DIV 项不可发射，MUL 亦需等 `P4` 空出（共用 `P4`，故互斥发射）。除零 → `0xFFFF_FFFF_FFFF_FFFF`，溢出 → `0x8000_0000_0000_0000`，**不产生异常**（手册 §17.2）。
flush 契约：`kill` 在迭代边界生效，最多浪费 1 拍；被 kill 的 DIV 不广播不写 PRF，消费者随 `flush_mask` 清除。
replay 契约：实际 `iter` 超过 `iter_est`（`pred_lat = iter_est + 4`）时结果晚于 deadline → `cancel` + `replay_pulse[4]`，重播项 `replay_pri=1` 再发射，代价 1 拍 + 1 发射槽。

**5.4 as-built（2026-12-07，`MDU-DIV-400`）**：实装沿用生成核 `Pif_div_seq`，**固定延迟、无 VAR-DIV**——`CYCLES_PER_OP=33` 时每次 pass 2 位商（radix-4，32 次迭代），端到端 **36 拍**（2 拍 start + 32 迭代 + 1 拍 WB，`MDU_DIV_LAT=36`），稳态吞吐 1 条/35 拍，`pred_lat` 只随 uop 携带、issue 不消费（`PL_DIV` 仍是 4 bit 上界 15，饱和）。选 radix-4 是因为块级 0.400 收敛：radix-16（`CYCLES_PER_OP=17`，4 级 66 bit restore 加法器串接）在 `openpif_mdu_top` 块级实测 **arrival 0.4436 / slack −0.1047（required 0.35 = 0.4 − 0.05 uncertainty）**，radix-4 的 2 级条件减把锥收进预算内。kill 只撤 WB、`busy_o` 保持到迭代结束（生成核无 abort 输入）。

**5.5 FPU / FMAU / FDSU**
`ex_fpu`：`E1` unpack + 乘法阵列，`E2` 对阶 + 加法，`M1` normalize/round/pack；FMA 把 `E2` 拆成「乘加低段 + 高段进位」，距离 4。舍入模式随 uop 的 `fp_rm`；`fflags` 随 `fw0` 作 side-band 写入 ROB，**`W1` 才提交**。
`ex_fdsu`：基 16 SRT 迭代（与整数除法共用商选择表，尾数宽按 H/S/D 配置），`iter ≤ 14`；1 条在飞，`busy` 期 `P5` 阻塞（fp 队列只取非 FDSU 项）。
单元忙只让 IQ 项保持 `valid` 不被 `grant`、`credit` 不减——只向上游 dispatch 施压，不阻塞已发射项完成，无死锁。
flush 契约：`kill` 在迭代边界生效（≤1 拍），不写 `fw0`、不改 `fflags`；replay 契约名义上同 §5.4（`pred_lat` = 最快完成拍，`FDIV.S` 为 8），但 `FU_FDIV` **不在** §6.3.1 跟踪表的 `track_uop` 判据内——本期不接 `cancel`/`replay`，唤醒权威是 FP 写回（`fw0`），见 §6.1 的 `VAR-FDIV` 行与 §6.3.1 的"VAR-FDIV 不入表"。

## 6 唤醒时序与 replay 策略

**6.1 唤醒类**

| 类 | 单元 | `pred_lat` | deadline 检查点 | 未达成处理 |
|---|---|---|---|---|
| `FIX-1` / `MUL` | ALU/BR/AGU；MUL | 1；4 | 无（固定） | 不可能 |
| `FIX-FP` | FALU/FMA | 3 / 4 | 无（固定） | 不可能 |
| `VAR-LD` | L1D | 4 | `E2` tag + `M1` data valid | 未命中 → `cancel`，refill 后重播 |
| `VAR-DIV` / `VAR-FDIV` | DIV；FDSU | `iter_est+4`；最快值 | 迭代结束拍 | DIV：慢于预测 → `cancel` + `replay`（as-built：生成核固定 36 拍 > `PL_DIV`=15 ⇒ 每次都能看到这对事件，见 §6.3.1）；FDIV/FSQRT：本期**不接** `cancel`/`replay`——源的跟踪判据是 `is_load` 或 `fu == FU_DIV`（int div），`FU_FDIV` 不入表，且 FP 分区的唤醒权威就是 FP 写回（`fw0`/lane6–7），没有可撤的推测就绪（§6.3.1） |
| `SER` | CSR/SYS | 0（不推测） | — | 只在 `M1` 实测广播 |

**6.2 时序（`S`=`I1` 选择，`R`=`I2` 读，`W`=写 PRF + 广播）**

```text
cycle            n   n+1  n+2  n+3  n+4  n+5  n+6
ALU  A           S    R   E1
ALU  B(dep A)         S    R   E1                    # 距离 1，e1_res 直通
MUL  M           S    R   E1   E2   M1/W             # 距离 4
MUL  N(dep M)                        S    R   E1     # n+4 由 M1 广播唤醒
LD   L           S    R   E1   E2   M1/W             # E2 tag、M1 data
LD   P(dep L)                        S    R   E1     # 距离 4，走 PRF
DIV  D           S    R   E1   E2  ...  E9   M1/W    # pred_lat = iter+4
DIV  Q(dep D)                            S(cancel)   # deadline 未达成 → 撤 grant
DIV  Q'                                     S    R   E1   # replay 后
```

**6.3 三级 replay**
1. **`cancel`（0 代价）**：deadline 拍 `done` 未到 → 清 `src_ready`，项留在 IQ；若同拍已 `grant` 则 `grant_ack=0` 撤回，不占 `I2`。
2. **`replay`（1 槽 + 1 拍）**：项已离队而操作数被证伪（`E2` 才知 miss、DIV 慢 1 拍）→ `replay_pulse` 重插原分区，`replay_pri=1` 下拍优先获端口。只用于操作数无效，**不用于分支错误**。
3. **重播（refill 广播）**：load miss 在数据返回拍由 LSU 拉 `wb_valid[5]`（LSU 整数写回口）重新广播 `dst_preg`，等待项一次唤醒；`MSHR_D=16` 支持 16 个 miss 在飞。

不变量：未 `grant` 前可被 `cancel` 任意次；一旦 `grant_ack=1` 离队，操作数 MUST 在 `E1` 有效，否则走第 2 级。

### 6.3.1 产生源（as-built，BE-03）：`rtl/issue/openpif_replay_ctl.sv`

第 1/2 级的两对广播（`cxl_ok/cxl_tag`、`pulse_ok/pulse_tag`）由发射域的
`openpif_replay_ctl` 产生，装在 `openpif_issue_top` 内；它只消费**已有**的发射口与
完成广播，不新增跨块端口。core_top 的 `replay_pulse_*` / `replay_cxl_*` 四个常量
`assign` 保留为**外部（exec 侧）源**的口子（本设计的 exec 不产生 replay，
`openpif_exec_top` I-4：分支错误只走 flush），合并口径 = **外部优先**。

只跟踪**可变延迟**生产者（固定延迟类的完成拍由构造决定，不可能违约）——即 §6.1
表里 `VAR-LD` / `VAR-DIV` 两行；`VAR-FDIV`（FDIV/FSQRT）在 §6.1 有同名行但本期
**不入表**（理由见下方"VAR-FDIV 不入表"），两处口径自此一致：

| 类 | 判定（uop 字段） | `pred_lat` | deadline | 完成广播（命中口径） |
|---|---|---|---|---|
| `VAR-LD` | `is_load`（含 AMO/LR/SC；`dst_preg[0] != 0`） | `PL_LOAD`=4 | 发射拍+`pred_lat`+3 | `wb_valid[5]`（写 PRF 那拍；**不含** `e2_wb_*`，见下） |
| `VAR-DIV` | `fu == FU_DIV`（含 DIVW/REM*） | `PL_DIV`=15 / `PL_DIVW`=12 | 同上 | `wb_valid[4]`（MDU 写回） |

判定（每项各一次）：

- **超期（deadline 到点仍未见完成广播）⇒ `cancel`**：tag = 该项的目的 `preg`。
  它还没产出真值 ⇒ 任何"已就绪"的消费者都是推测落空，撤销其 `src_ready`；
  同拍被 grant 的口压住 fire（`grant_ack=0`）。
- **超期项日后终于写回（完成广播命中）⇒ `pulse`**：tag 同源。命中的消费者
  `rdy*=1` 且 `pri_q<=1`（下拍绝对优先抢端口）——这批项已等过整个 miss，
  是分区里最该先走的。
- **没超期就完成的项不发 pulse**（§6.3-3 的 refill 广播本身就是权威唤醒；
  pulse 只承载"优先级提示"）。
- **完成口径刻意不含 `e2_wb_*`**：E2 是"当拍 + 前递数据"的同拍唤醒源（IQ 的
  `ely`），**不是 PRF 写事件**。把 E2 当完成会把超期项的"重醒"提前一拍落成
  **寄存 rdy**，消费者下一拍读 PRF 时数据还没写进去 ⇒ 读到陈旧值（2026-12-11
  实测：`cache_pressure` 的 4 KiB 步长回读段因此 `bad_stride`）。E2 晚于
  deadline 的项由随后的 `wb_valid[5]` 兜住。

**as-built 说明（VAR-DIV）**：当前生成核 `Pif_div_seq` 是**固定 36 拍**，而
`PL_DIV` 上界为 15 ⇒ 每条 DIV 必然走"`cancel` + 晚到 `pulse`"。这是本树
`pred_lat` 与实现的既定差距，不是缺陷：cancel 对 DIV 消费者是无害 clamp
（数据未到时它们不可能 ready），pulse 在写回拍把消费者插到队首。换成可变延迟
除法核时 RTL 不需要改动，事件数会自动下降。

**VAR-FDIV 不入表（M4 收口，2026-12-12）**：§6.1 与本节此前自相矛盾——§6.1 的
`VAR-FDIV` 行声称走 cancel/replay，本节表格只列 `VAR-LD`/`VAR-DIV` 两行。定为
**本期不接**（评审选项 (a)），三条理由：

- ① **判据**：入表判定即 `track_uop`——`u.is_load || (u.fu == FU_DIV)`。FDIV/
  FSQRT 译码为 `fu = FU_FDIV`（不是 `FU_DIV`）且 `is_load = 0` ⇒ 不入跟踪表。
- ② **要接先动结构**：fp 完成广播在 lane6/7（`fw0`/`fw1`），tag 是 fp 号段零扩
  9 b、与 int 号段会碰撞（本模块头注同款理由），IQ 侧 cancel/pulse 又只命中 int
  源 ⇒ 需扩 tag 或加域位才谈得上匹配。
- ③ **不接也无害**：FP 分区不带 E2/写总线一类的同拍唤醒源，消费者的 `rdy` 只能
  由**真实 FP 写回**广播（按域匹配）置位——唤醒权威就是 FP 写回本身，超期不
  产生"推测落空的就绪"可撤。代价仅是 FP 消费者拿不到 `pri_q` 提速提示，正确性
  无损。将来若接，走评审选项 (b)：`track_uop` 扩到 `lat_class == LAT_FDIV` 并给
  fp 完成口扩 tag/域位。


**不作为源**：`lsu_replay_valid/tag`。LSU **确实**驱动它们
（`rtl/lsu/openpif_lsu_l2.svh:107-108`：`replay_valid_o = lq_rpl_v`、
`replay_tag_o = lq_rd_entry.rob_tag`），但本设计**刻意不消费**：它是 LQ 的重发
**请求**，比数据返回早若干拍；直接当 pulse 会提前唤醒消费者并以 `replay_pri`
抢端口（实测 l2cmo 在 crt0 停摆，984/39376 拍）。
第 3 级由 `wb_valid[5]` 的数据返回拍承载，不占这两对口。

### 6.3.2 同拍多请求仲裁（规范性）

- `cancel` 口与 `pulse` 口**相互独立**，可同拍各出一条；IQ 侧先写 cancel 再写 pulse
  （`openpif_iq_part` 的 3d/3e 段），故同 tag 时 pulse 胜出。
- 同一项不可能同拍既 `cancel` 又 `pulse`：cancel 要求本拍**没有**完成广播，
  pulse 要求本拍**有**。
- 同一个口有多条候选时：**`rob_tag` 最老优先**（程序序，8 b 环绕差
  `$signed(a-b) < 0`，与 IQ 的 `older()`、exec 的 `rob_younger()` 同口径）；
  同龄（同一 `rob_tag` 不可能有两条在飞项）退化为**最低槽号**。
- 到点的项每拍都可作为 cancel 候选：同拍到点两条时只有最老的抢到口，落选项
  **下一拍补发**（`cxl` 每项只发一次）。同拍完成两条时只有最老的拿 pulse 口，
  落选项当场出表（它的唤醒已由同拍完成广播给出）。

### 6.3.3 边界与丢弃（只丢提示，不影响正确性）

- 目的为 `x0`（`preg == 0`）的项不入表：tag 0 会命中"源恒就绪"的表项，撤成
  not-ready 后再无唤醒 ⇒ 死锁。tag 恒非 0 由 SIM 断言守。
- `flush` 清项：`rob_tag` **不更老于** `flush_tag` 的项（本项就是被重定向那条，
  或比它年轻）⇒ 该项永不写回，同步丢弃；也保证不会有陈旧 tag 的晚脉冲。
- 表深 `PEND_D`=16（= `MSHR_D`）满时新项不入表（`evt_ovf`），超期后既无写回也
  无 flush 的残留项在 `LIFE_MAX`=120 拍后兜底淘汰（`evt_drop`）。两种丢弃都只丢
  优先级提示：完成广播本身才是唤醒的权威通道。**为什么不是 56**（2026-12-12
  对齐 RTL）：`cache_pressure` 实测 L1D miss 的 refill 常超过 56 拍（L2/BIU 排队），
  56 会把大量**仍会写回**的项提前丢掉（实测 drop 54 / cancel 76，见 RTL 参数
  注释）；上界必须 < 128——deadline 的"到点"判据用 8 b 环绕有符号差，可用区间
  [-128, 127]。`LIFE_MAX` 与 `PEND_D`/`DL_MARGIN` 一样按 **spec 派生常量**对待：
  单一真源是本 spec，RTL 侧由 spec 常量注入 `#(...)` 参数，而不是在模块默认值里
  自定（当前 as-built 的 120 与本条一致）；此后改值只改这里，再传导到 RTL。
- 对照/归因构建（三个编译期开关，全部只影响 `openpif_replay_ctl`）：
  `-DQY_RPL_NO_SRC`（`REPLAY_SRC=0`，源整体关掉，四个广播回到恒 0）、
  `-DQY_RPL_NO_CANCEL`（只留 pulse）、`-DQY_RPL_NO_PULSE`（只留 cancel）。
  2026-12-11 用它们把 `cache_pressure` 的 `bad_stride` 定位到"E2 早写回被当完成"
  （见 §6.3.1 的完成口径），修法是把 `e2_wb_*` 从完成集里摘掉。

### 6.3.4 SIM 断言（`openpif_replay_ctl` 的 `ifndef SYNTHESIS` 段 + `tb_replay_ctl`）

| 编号 | 断言 | 含义 |
|---|---|---|
| A1 | `pulse_ok` ⇔ 存在"已 cancel ∧ 本拍完成"的项 | pulse 与 replay 条件一一对应 |
| A2 | 无 cancel 过的项 ⇒ 无 pulse；无到点项 ⇒ 无 cancel | 无 replay 时 pulse=0 |
| A3 | 被选中的 tag 不得有更老的候选（cancel / pulse 各一套） | 同拍多请求按 §6.3.2 优先级 |
| A4 | 同一 tag 同拍不得既 cancel 又 pulse；两端口 tag 恒非 0 | 同拍互斥 + x0 保护 |
| A5 | cancel 项本拍不得同时有完成广播 / 已被 flush | cancel 只对"超期且仍未完成"的项 |
| — | `tb_replay_ctl`（`verification/tb/unit/issue/`）13 个场景 | 命中不发、超期发一次、DIV、同拍两条、flush 两侧、x0、固定延迟类、表满 |


**6.4 「已完成却不退休」的归因纪律（m2_amo L9 实测）**：当 ROB 头项的操作数看起来已就绪
却长期不退休时，**先看它有没有 issue**，不要把现象直接归给唤醒。m2_amo 的停摆（retired 冻结
955、ROB 头是 `lr.w.rl` 之后的 `bne`/`ld`）最终证明是 LSU 侧 `amo_busy` 被一颗 misaligned
AMO 的残留队列项永久拉高 ⇒ ROB 头的 load 根本没发出去；`lr` 的写回/唤醒本身没有丢
（其目的 `preg` 的 PRF 值正确、IQ 侧无 `nordy`）。取证手段：`+qy_dbg_stuck`（per-tag
`issued`/`wbseen`/`cmpl`）、LSU 的 `+lsu_wd`（`amo_q`/发射口阻塞组成）。结构性兜底由
`openpif_rob.sv` 的 SIM 断言"**ROB 头就绪项必须在 4096 拍内退休**"给出（只看头项已就绪，
不用"退休数不涨"，避免低 IPC 误报）。

## 7 分支解析与重定向

`P3`/`ex_branch` 在 `E1` 完成条件判断与目标计算（`JALR` 用 rs1+imm，`e1_res` 直通，距离 1），产出 `br_misp`/`br_target`/`br_id`/`br_rob_tag`。
乱序解析 + 单点重定向：`redirect` 只接受 `br_rob_tag` 最老的 mispredict，同拍与后续更年轻的分支由 `br_mask` 抑制（interface.md §5 第 3 步）。
`flush_mask` = IQ/LSQ 中 `rob_tag > br_rob_tag` 的全部项；ROB 从该分支后截断；rename 用 `br_id` 恢复 RAT checkpoint 与 freelist 快照。

**As-built（FC-08 / SC-ILEN）：链接值长度由原始指令字派生。** `JAL`/`JALR` 的链接值 =
`pc + len`，`len` 由 `core_top` 从 IQ BR sideband 的原始 `inst[1:0]` 派生（`!= 2'b11` ⇔
2 B）后送 `br_len_i`；`uop_t.len` 有意不过 IQ（`interface.md` §4、`frontend.md` §7）。
`exec_top` 内部按 `{{(64-VA_W){pc[VA_W-1]}}, pc} + len` 符号扩展后再相加。契约由
`core_top` 的 SC-ILEN (b)/(c) 常开断言钉住（`ebr_len` 与 sideband `inst` 一致、退休时
ra = `pc+2/4`）；`bpu_recovery` 的 `c.jalr` 段覆盖 2 mod 4 返回点。

**不变量：ROB 在飞 ≤ `ROB_INFLIGHT_MAX` = 128**。`rob_tag` 只有 `ROB_W=8` 位，上面
所有"更年轻"判定都是 8 位有符号年龄比较（`$signed(a-b)>0` / `tag_younger`），
只有当任意两条在飞 uop 的 tag 距离 < 128 时才是单值。超过 128 条在飞时同一差值
既可能是更年轻也可能是更老 ⇒ 写回被 flush 门控误杀、或错误路径项漏冲刷，出现
"ROB 头部永远不完成"的停摆（I-51 实测：hp10 `rob=141`、head tag 完成位=0、
`iq_empty=1`）。派发侧由 `rename.accept` 消费该上限（`rob_full_o` 之前无人使用）；
PRF 条目数（128 in-flight + 32 arch）本来就按这个上限设计。要恢复 256 条在飞，
必须同时把 tag 宽度或年龄比较改成"以 ROB head 为基准的 9 位差"。
penalty 10 拍（architecture §3，`MISPREDICT_PENALTY`）：`E1` 末重定向 → `F1` 次拍重启 → 新指令最早在重定向后第 9 个时钟边界进 `I1`（`F1`…`R2` 共 8 级）。契约：分支错误**只走 `flush`，不走 replay**；`redirect_valid` 期间 `I1` 不产生新 `grant`。

## 8 CSR / 系统指令与 AMO（串行执行）

CSR 类 uop（`fu=CSR`）经 `P3` 发射，条件 `rob_tag == rob_head` 且 `ser_req` 被 system block 接受；`E1` 做特权/只读检查并向 `openpif_csr` 发读写，`E2` 返回读值并旁路写数据，`M1` 写 `w3` 并广播，**架构可见副作用在 `W1` 提交**（architecture D-12）。
`fence`/`fence.i`/`SYNC`：`ser_req` 后等 `sq_empty && fence_ack`（LSU 排空 store buffer + 一致性 ack），期间占住 `P3` 且不唤醒后续串行项；`fence.i` 的 I-cache 刷新由前端执行，本 block 只负责排序与 `ser_done`。
`mret/sret`：`E1` 检查特权与 `mstatus`，`W1` 提交时驱动重定向。串行项 `pred_lat=0`：不参与推测唤醒，消费者只在其 `M1` 实测广播后转就绪，因此**无需 replay**；`W1` 前被 `flush` 则撤回 `ser_req`，CSR 写未生效无需回滚。
AMO/LR/SC：走 AGU（`P6`），`E1` 生成地址，`E2` 把 `amo_req`（地址 + `amo_op` + `aq/rl`）打入 LSU，`amo_ack` 同拍返回数据后 `M1` 写 `w5`；`aq/rl` 由 LSU 转 fence 语义，与 `fence` 共用 `ser_done`。`P6` 每拍最多 1 个 AMO 且要求 `amo_slot_free`，否则 `port_deny` 不 replay。`SC` 的 0/1 是架构语义而非推测错误，失败**不 replay**、不写内存。被 `flush` 的 AMO 由 `kill` 撤销（与 load/store kill 同一信号，见 `memory.md`），`W1` 前无可见效果。

## 9 异常生成字段

| 来源 | 事件 | 字段 | 提交点 |
|---|---|---|---|
| `ex_agu` | 地址非对齐、跨 4 KB | `exc_valid`, `exc_cause`(misaligned), `exc_tval`=vaddr | `W1` |
| LSU（`w5` 返回） | page fault、access fault、PMP deny | `exc_cause`, `exc_tval`=vaddr | `W1` |
| `ex_fpu`/`ex_fdsu` | 无 trap，`fflags` 累积 | `fflags[4:0]` | `W1` 写 `fcsr` |
| `ex_sys` / `ex_branch` | illegal CSR、特权违例、`ebreak`、`ecall`；`JALR` 目标 bit1=1 | `exc_cause`, `exc_tval`=inst / target | `W1` |

`exc_valid` 在 `E1`/`E2` 置位即锁存进 ROB，后续 `flush` 不得清除已提交项；同 uop 多异常按手册 §5 优先级取最严重者（instruction > load/store > 其他）。`ex_mul`/`ex_div` 不产生异常。

## 10 结构冒险、边界条件与背压

| 冒险/边界 | 检测器 | 动作 | 代价 |
|---|---|---|---|
| `P4` 单发射口 + DIV 单条在飞 | `ex_div.pipe_busy` | `P4` 的 MUL/DIV 项不 `grant` | 0（项留 IQ，不计 `replay`） |
| IQ 满（分区独立） | `iq_*.full[2:0]` | 只阻塞对应 lane 的 dispatch | 0（µop 留在 `R2`） |
| LSU 端口冲突 | `lsu_port_free[1:0]`、`amo_slot_free` | 多余项 `port_deny`，留在 mem-IQ | 1 拍 |
| store queue 满 | `sq_full`（LSU 上报） | store 项不 grant，load 不受影响 | 至 SQ 排空 |
| 串行项占位 | `ser_req` 未 ack | `P3` 只发该串行项 | 至 `ser_done` |
| 保守内存序门（无 MDP） | MEM 分区 `STORE_ORDER=1` + dispatch 顺序键 | 更老 store 仍在 IQ 时，load **与 AMO/LR/SC 的读旧值** 都不 grant（`block(i)=∃j(store_j∧po_j<po_i)∧(¬store_i∨amo_i)`） | store 操作数晚就绪时损失 MLP；MDP 落地后删除 |
| 同拍读写同 `preg` / 写 `x0` / 多异常并存 | 写口优先；`dst_preg` 判零；§9 优先级 | 读数据取写数据**仅限 `w5`**（exec_top 的 I-7 旁路）；`w0..w4` 不允许同拍消费（§4）；抑制 `x0` 写使能；取最严重 cause | 0 |

背压方向：`W1`（ROB 满）→ dispatch → `R2` → IQ 满 → 上游。本 block 所有 stall 都是局部的：分区满不阻塞其他分区，`P5` 被 FDSU 占用不阻塞 int 端口。

## 11 PMU 探点

| 事件 | 源 | 语义 | 对齐 OpenPif 计数器 |
|---|---|---|---|
| `issue_empty[2:0]` | 三个分区 | 分区非空但整拍无 `grant` 的拍数 | 0x28 Stalled Cycles Backend（p.167） |
| `port_util[7:0]` | `issue_sel.grant` | 各端口 `grant` 拍数（8×32 位） | 0x1D ALU / 0x2A FP Instruction（p.168） |
| `replay_cnt[2:0]` | `wakeup_bus.replay_pulse` | 按 `cancel`/`replay`/`port_deny` 分类 | 0x14 RF Launch Fail（p.167） |
| `wakeup_cancel` | `cancel_mask` popcount | 推测唤醒撤销次数 | 0x15 RF Reg Launch Fail（p.167） |
| `iq_full_cyc[2:0]` / `mul/div/fdsu_busy` | `iq_*.full`、单元 `busy` | 分区满拍数；单元占用率 | 自定义 `mhpmevent` |

计数使能受 `mcountinhibit` 与 `mhpmevent` 选择（手册 §15，p.167–168）；超出手册事件表的部分映射到自定义 `mhpmevent` 编码。

## 12 验证 hooks

| unit TB | 内容 | 判据 |
|---|---|---|
| `ex_wakeup_chain` | ALU→ALU 1 拍链×20、MUL→MUL 4 拍链、load→ALU 4 拍链 | 无多等/少等拍，结果与 ISS 一致 |
| `ex_mul_b2b` | 连续 64×64、`MULH`、`MULW`、有/无符号边界 | 1/拍吞吐、距离恒 4、`MULW` 符号扩展正确 |
| `ex_div_flush` | 20 拍长除法中途 `flush`；除零/溢出 | ≤1 拍排空，无 PRF 写，语义同手册 §17.2 |
| `ex_port_arb` | `P6`/`P7` 双 lane load+store、`amo_slot_free`、SQ 满 | 多出项 `port_deny` 1 拍，10k 拍窗口内必有进展 |
| `ex_replay` | 构造 DIV 慢于 `pred_lat`、load miss 后依赖项 | `cancel` 后项仍在 IQ；`replay` 后 1 拍内重发；结果正确。源侧门：`verification/tb/unit/issue/tb_replay_ctl`（13 场景 / 33 checks，含同拍两条的仲裁与 flush 两侧）+ `tb_iq_replay_pri`（消费者侧 5 场景） |
| `ex_csr_serial` / `ex_redirect` | 乱序流中的 CSR/`fence`/`mret`；同拍两个 mispredict | 串行项前序全部 `completed`；只按最老分支重定向 |

断言（SVA，随 RTL 交付）：`a_grant_onehot`（每端口每拍 ≤1 `grant`，`grant_ack` 同拍）；`a_no_issue_in_flight`（`flush` 拍无 `grant`）；`a_fixed_lat`（`FIX-1`/`MUL` 的 `wb_valid` 相对 `grant` 拍差恒为 `pred_lat`）；`a_wakeup_tag_once`（同一 `dst_preg` 两次广播间隔 ≥ `pred_lat`）；`a_src_ready_monotone`（无 wakeup 不得置位，只能被 `cancel` 清零）；`a_prf_write_once`（同一 `dst_preg` 每拍 ≤1 写）；`a_ser_exclusive`（`ser_req` 期间 `P3` 的 `grant` 只属该串行项）；`a_div_single_inflight`。

## 13 未决与风险

| 项 | 状态 | 处置 |
|---|---|---|
| `M1` 末 FP normalize+pack 直接进 bypass（距离 3） | INFERRED 可行 | DC 早期跑 `ex_fpu`；不满足则退回 PRF 读（距离 4，比手册慢 1 拍） |
| `rp0`–`rp6` 读组时序（14 个 64-bit 读口）；`iter_est` 预测精度 | UNKNOWN | M1 后用 `port_util`/`replay_cnt` 回填 `perf_model.md`；`clz` 估算的误差只影响 replay 频率，不影响正确性 |
| 基 16 SRT 商选择表面积/周期 | INFERRED 16 iter | 综合后按关键路径决定是否退基 8（距离翻倍，需改 §5.4） |
| 8 写口（6 int + 2 fp）vs V 扩展 128-bit 写口 | 待 M4 范围确认 | int 6 写口已全部分配（`w0`–`w5`）；V 复用 fp PRF 时重评 `fw0`/`fw1` 宽度与口数 |

## 接口变更请求

1. `uop_t` 新增 `lat_class[1:0]`、`pred_lat[4:0]`、`iq_part[1:0]`、`replay_pri`（dispatch 填充，IQ/`issue_sel` 消费）——§6 的推测唤醒需要「预测延迟 + deadline」状态，interface.md §4 无对应字段。
2. `uop_t.exc_cause` 由 4 bit 增至 5 bit——执行期 cause 超过 15 种（page fault、access fault、misaligned、illegal CSR、`ecall`/`ebreak`，手册 §5）。
3. ROB 项新增 `fflags_pending[4:0]` 与 `ser_done`——§5.5 的 FP 副作用与 §8 的串行完成需在 `W1` 统一提交（D-12），现有 ROB 字段表达不了。
4. exec ↔ LSU 增显式端口 `amo_req`/`amo_ack`/`amo_slot_free`、`sq_empty`/`fence_ack`、`lsu_port_free[1:0]`——§8/§10 的发射约束与 fence 排空依赖这些握手，interface.md §3 只列了 AGU 请求/store 数据/load 数据/miss/异常。
5. 澄清 architecture §4 的「int PRF 6 读」口径：6-wide 下 8 个发射端口中 7 个读 int PRF（`P0`–`P4`、`P6`/`P7`），
   按双源读组计为 7 组 / 14 个 64-bit 读口，与「6 读」不一致；本节按 7 组落地，请 `architecture.md` §4 同步该行。
