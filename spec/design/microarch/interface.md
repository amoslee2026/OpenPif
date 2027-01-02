---
title: "OpenPif（原 OPENPIF）微架构接口契约（interface）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [interface, uop, rob, module-partition, handshake]
related_docs:
  - ../architecture.md
  - frontend.md
  - bpu.md
  - rename_dispatch.md
  - backend.md
  - memory.md
  - l2_bus.md
  - system.md
section_meta: []
---

# 微架构接口契约

| 我需要… | 章节 |
|---|---|
| 看时钟/复位/握手/命名约定 | §1 |
| 看参数名与默认值 | §2 |
| 看模块划分与端口级输入输出 | §3 |
| 看 uop 字段契约 | §4 |
| 看 ROB 项与分支恢复顺序 | §5 |
| 看每级组合逻辑预算 | §6 |
| 看接口变更流程 | §7 |

本文件是并行 RTL 开发的**唯一跨 block 契约**：模块边界、握手、uop/ROB/LSQ 字段、参数名。
各 block 规格可细化本文件，但改字段名或语义 MUST 先改本文件并通知所有 owner。

## 1 全局约定

| 项 | 约定 |
|---|---|
| 时钟 | 单时钟 `clk`；总线时钟比在 `rtl/bus/**` 内处理，core 内部不跨时钟域 |
| 复位 | `rst_n` 异步置位、同步释放；复位值：PC = `boot_pc_i`（引脚 `rvba`；tie 0 时参数 `BOOT_PC_DFLT` = `RESET_VEC`），CSR 按手册复位值 |
| 握手 | `valid/ready` 单向流；`valid` 置位后不得回撤，数据在 `valid&ready` 拍传输 |
| 命名 | 端口 `<name>_i` / `<name>_o`（后缀；带流水级时 stage 前置 `<stage>_<name>_i`）；内部信号 `<subject>_<stage>_q` / `_d`，组合 `<subject>_<stage>`，无流水级用 `*_comb`；细则见 `spec/design/guidelines/rtl_naming_guideline.md` |
| 流水控制 | 每级 `*_valid_q`；全局 `flush` 只来自 `W1`（异常/中断）与 `E1`（mispredict）。`flush_valid`/`flush_tag[7:0]` 同时送到按 tag 判龄的 block（rename/IQ/LSU/**FPU**，I-68）：只杀**严格年轻**于 flush 点的在飞项，flush 点自身必须完成 |
| 结构体 | 定义在 `rtl/common/openpif_types_pkg.sv`；位宽由 `openpif_params_pkg.sv` 推导 |
| 断言 | 每 block 顶层端口带 `SVA` 握手/互斥断言，仿真与 lint 同源 |
| PMU 事件 | `evt_pulse[63:0]` 单热脉冲总线；事件号定义见 `system.md` §PMU |

## 2 参数（`openpif_params_pkg.sv`）

| 参数 | 默认 | 合法范围 | 消费方 |
|---|---|---|---|
| `FETCH_W` | 64 | 64 | 取指字节/拍（4×16 B bank） |
| `FETCH_INST` | 12 | 12 | 每拍写入 instruction buffer 的指令数 |
| `CORE_WIDTH` | 6 | 6 | decode/rename/dispatch |
| `ISSUE_PORTS` | 8 | 8 | IQ/PRF 读口：3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU/FMA + 2 AGU |
| `RETIRE_W` | 6 | 6 | ROB/CSR 提交 |
| `MISPREDICT_PENALTY` | 10 | 10 | `E1` 末重定向到新指令进 `E1`（由 `F1..F4` 前端深度导出） |
| `LOAD_USE_LAT` | 3 | 3 | `I1` 发射 → `E1` 数据/前递 → `M1` 写回 PRF（同拍唤醒使消费者最小 gap = 1 拍；miss/跨 4 KiB/成对/nc/FP/AMO/replay 形态仍 3 拍） |
| `ROB_ENTRIES` | 256 | 128/256/320 | rename/dispatch/retire |
| `PRF_INT_ENTRIES` | 288 | ≥ `ROB_ENTRIES+32` | rename/PRF |
| `PRF_FP_ENTRIES` | 160 | ≥ 128 in-flight + 32 | FPU |
| `PRF_VEC_ENTRIES` | 32 | 32 | VR 架构寄存器，不 rename（scoreboard） |
| `IQ_INT_ENTRIES` | 128 | — | issue（ALU 48 / MUL-DIV 16 / BR 64） |
| `IQ_FP_ENTRIES` | 40 | — | issue（FMA/转换/除法共享） |
| `IQ_MEM_ENTRIES` | 96 | — | issue（2 lane × 48） |
| `LQ_ENTRIES` / `SQ_ENTRIES` | 128 / 96 | — | LSU |
| `MSHR_D` / `MSHR_I` | 16 / 8 | — | L1D / L1I |
| `L1I_KB` / `L1D_KB` | 64 / 64 | 32, 64 | cache |
| `L2_KB` | 1024 | 256…8192 | L2 |
| `PA_W` / `VA_W` | 40 / 39 | 48 / 48 | MMU/bus |
| `RAT_CHECKPOINTS` | 4 | 2…8 | rename |
| `ITLB_ENTRIES` / `DTLB_ENTRIES` / `JTLB_ENTRIES` | 32 / 48 / 1024 | — | MMU |
| `PTW_NUM` | 2 | 1, 2, 4 | MMU |
| `PREFETCH_STREAMS` | 8 | 0…8 | LSU |
| `MSHR_WB` / `REPLAY_Q` | 4 / 8 | — | LSU |
| `L2_TAG_LAT` / `L2_DATA_LAT` | 2 / 3 | 1…5 / 1…8 | L2 |
| `ENABLE_ZFH` | 1 | 0 / 1 | Zfh 半精度（含 Zfhmin）；0 时相关编码非法（cause 2） |
| `ENABLE_ZC` | 1 | 0 / 1 | 默认开启 Zcb（Zca/Zcd 属基础 C/C+D 恒实现）；0 = Zcb 编码非法（`misa.C` 不受影响） |
| `L2_MSHR` / `L2_SNOOP_BUF` | 32 / 2 | — | L2 |
| `BUS_RD_OSTD` / `BUS_WR_OSTD` | 8 / 8 | — | bus |
| `LLP_RD_OSTD` / `LLP_WR_OSTD` | 4 / 4 | — | bus |
| `BUS_CLK_RATIO` | 1 | 1…8 | bus |
| `ENABLE_RVV` / `VLEN` / `ELEN` | 0 / 128 / 64 | V 门控 | vector |
| `TAGE_TABLES` | 4（与 `openpif_params_pkg::TAGE_TABLES`/bpu pkg 同值；每表 2048 项 × 14 b：10 位 tag、3 位 ctr、1 位 u；历史 8/16/32/64） | — | BPU：4×2048×14 b + `T0` 4096×2 = 122,880 b |

编译宏只用于改变**位宽**（`OPENPIF_PA48`、`OPENPIF_SV48`），几何用 package localparam。

## 3 模块划分与端口级契约

| 模块 | 文件 | 输入 | 输出 | Owner |
|---|---|---|---|---|
| `openpif_pcgen` | `rtl/frontend/` | `boot_pc_i`（`VA_W`，复位向量）、redirect、BPU 分支 PC/target、`f3` 反馈 | fetch req（pc、way pred、ftq id） | T-FE |
| `openpif_bpu` | `rtl/bpu/` | fetch pc、分支结果、`i_e1_meta[1:0]`（106 b `bpu_meta_t`）、`i_chk_valid/i_chk_br_id` | 方向/目标预测、RAS 动作、`o_dbg[127:0]` | T-BPU |
| `openpif_l1i` | `rtl/frontend/` | fetch req | 64 B/cycle data（4×16 B bank）、miss | T-FE |
| `openpif_ibuf` | `rtl/frontend/` | 取指 bundle | 12 条/拍写入、6 条/拍给 decode | T-FE |
| `openpif_decode` | `rtl/decode/` | 指令 bundle | `uop_t[5:0]` | T-FE |
| `openpif_rat` / `_freelist` | `rtl/rename/` | 6 uop、checkpoint、restore | 重命名后 `uop_t`、分配失败 stall | T-REN |
| `openpif_rob` | `rtl/rename/` | dispatch 项、WB tag | 退休项、flush、精确异常 | T-REN |
| `openpif_iq` | `rtl/issue/` | dispatch 项、wakeup | issue 选择 | T-EX |
| `openpif_prf` | `rtl/exec/` | 读端口、WB | 操作数、读口冲突 | T-EX |
| `openpif_ex_*` | `rtl/exec/` | 操作数、uop | 结果、分支解析、异常 | T-EX |
| `openpif_lsu` / `_l1d` / `_tlb` | `rtl/lsu/`, `rtl/mmu/` | AGU 请求、store 数据、`amo_req`、`fence_ack` | load 数据、miss、异常、`amo_ack`、`amo_slot_free`、`sq_empty`、`lsu_port_free` | T-MEM |
| `openpif_l2` | `rtl/l2/` | L1 miss/写回 | refill、写响应 | T-L2 |
| `openpif_csr` / `_trap` / `_pmp` | `rtl/csr/` | 退休 CSR 写、异常 | CSR 读值、trap 请求、中断 | T-SYS |
| `openpif_bus` | `rtl/bus/` | L2 请求、`llp_*`、`dcp_*` | ACE/AXI 端口（`BUS_RD/WR_OSTD`、`AxID`） | T-L2 |
| `openpif_ciu` | `rtl/cluster/` | L1D probe、L2 请求 | snoop 响应、MESI 状态 | T-L2 |

## 4 `uop_t` 字段（概念契约）

| 字段 | 宽度 | 含义 |
|---|---|---|
| `valid` | 1 | uop 有效 |
| `pc` | `VA_W` | 指令地址（C 扩展为半字地址） |
| `inst` | 32 | 原始指令 |
| `rvc` / `len` | 1 / 2 | 压缩标志与字节长度（`len`：`2'd0`=4 B、`2'd2`=2 B）。唯一来源是 `D1` `openpif_dec_ilen`（按 `inst[1:0]` 判长）；`rvc` 决定 `D2` 的 RVC 展开。二者**有意不随 IQ 表项传递**（FC-08 / SC-ILEN as-built，非缺口）：长度是原始指令字的纯函数（`inst[1:0] != 2'b11` ⇔ 16 b；`uop.inst` 保留取指原文、RVC 不展开），派发后一律由 `inst[1:0]` 派生。全部架构相关消费者：分支链接值/顺序后继（`core_top` 的 `ebr_len`）、ROB 串行指令的 arch next-PC（中断 epc 与 CSR/`fence.i` 重取，`openpif_rob` 的 `epc_ser_pc`）、debug `ebreak` 的 `dpc`（`core_top` 的 `dbg_ebreak_next_pc`）、BPU 训练 RVC 位；`fence.i` 的重取 PC 硬编码 `pc+4`（`fence.i` 无 16 b 编码）。契约由 `core_top` 的 SC-ILEN (a)–(d) 常开断言钉住，见 frontend.md §7 |
| `uop_idx` / `uop_cnt` | 2 / 2 | 多 uop 指令拆分；当前实现中 `uop_cnt` 仅用于 ibuf credit 预留（AMO/SD=2），rename 不做拆分（`uop_idx` 恒 0） |
| `fu` | 4 | `ALU/MUL/DIV/BR/FPU/FMA/LSU/CSR/SYS/AMO/VEC` |
| `alu_op` | 6 | ALU 微操作。0–16 与 `exec_pkg::alu_op_e` 逐值相同；17–52 为 B 扩展追加值（§4.1） |
| `alu_b_sel` | 1 | ALU B 口选择：0 = `rs2`，1 = `imm`（OP-IMM/OP-IMM-32/LUI/AUIPC） |
| `br_op` | 4 | 分支条件/跳转，数值 = `exec_pkg::br_op_e`（`NONE/BEQ/BNE/BLT/BGE/BLTU/BGEU/JAL/JALR`） |
| `mdu_op` | 5 | MUL/DIV/CLMUL，低 4 位 = `mdu_pkg::mdu_op_e`，13–15 = `clmul/clmulh/clmulr` |
| `fp_op` | 5 | FPU 微操作，数值 = `fpu_pkg::fp_op_e` |
| `fp_fmt` / `dst_fmt` | 2 / 2 | FP 源/目的格式，数值 = `fpu_pkg::fp_fmt_e`（0=H 1=S 2=D）；LOAD-FP/STORE-FP 也用 `fp_fmt` 带访问宽度 |
| `is_fp` | 1 | LOAD-FP/STORE-FP 判型，取**展开后**的 opcode（0x07/0x27；RVC 的 `c.fld/c.fsd` 由 `dec_rvc` 展开后判定，I-66）。`uop.inst` 仍是 16 b 原文，下游（rename 源域、IQ 唤醒域）一律用 `is_fp`/`is_store` 判域。MEM 分区拿不到 `inst`，LSU 用它决定写回域（fw1）与 store 数据来源（FP PRF 第 4 读口）；decode 产出、MEM IQ side-band 透传 |
| `src_preg[2:0]` | `PREG_W`×3 | 物理源寄存器（`x0` 用固定零寄存器） |
| `src_ready` | 3 | 发射时有效位 |
| `dst_preg[2:0]` | `PREG_W`×3 | 物理目的（最多 rd/fflags/vec） |
| `dst_arch[2:0]` | 5×3 | 架构目的号（退休释放用） |
| `imm` | 64 | 立即数/分支偏移 |
| `is_load` / `is_store` | 1 / 1 | LSU 分类 |
| `mem_size` / `mem_unsigned` | 2 / 1 | 访问宽度与扩展 |
| `amo_op` | 5 | AMO/LR/SC 子类型 |
| `lq_idx` | `LQ_W` (7) | load 的 LQ 项索引。R2 dispatch 按 `lq_free_vec_i` 最低空闲优先分配（组内 load 依次取下一个），LSU **不得**自行分配；非 load 恒 0 |
| `sq_idx` | `SQ_W` (7) | store 的 SQ 项索引。R2 dispatch 按 `sq_free_vec_i` 最低空闲优先分配，同时写 ROB 项供退休释放；非 store 恒 0 |
| `csr_addr` / `csr_op` | 12 / 2 | CSR 访问 |
| `is_branch` / `is_indirect` / `is_call` / `is_ret` | 1×4 | BPU 更新与 RAS |
| `btype[2:0]` / `ftq_id[3:0]` | 3 / 4 | 分支类型（cond/jal/jalr/ret）与所属取指组（`FTQ_ENTRIES=8`；4 bit = 深度 3 + epoch 预留 1） |
| `serializing` | 1 | fence/sfence/SYNC/CSR 串行 |
| `exc_valid` / `exc_cause` / `exc_tval` | 1 / 5 / `VA_W` | 译码期异常（`exc_cause` 5 bit，数值见 `openpif_types_pkg.sv` 的 `exc_cause_e`） |
| `fp_rm` | 3 | 浮点舍入模式 |
| `fp_cmp_sel` / `fp_int_signed` / `fp_int_w` / `fp_neg_prod` / `fp_neg_add` | 2 / 1 / 2 / 1 / 1 | FP 请求旁带（I-10）：feq/flt/fle 谓词、fcvt 的整数宽/符号性、FMA 取负变体。decode 产出（IQ FP side-band 透传），`fpu_top` 消费；宽度 = `UOP_FP_CMP_SEL_W`/`UOP_FP_INT_W_W` |
| `rob_tag` | `ROB_W` | dispatch 分配 |
| `br_mask` / `br_id` | 16 / `BR_ID_W` | 32 B 半区内 16 个半字的 taken 掩码（64 B 取指组按 `pc[5]` 选半区，见 `bpu.md` §8）/ checkpoint 标签（4 个 checkpoint ⇒ 2 bit） |
| `is_wfi` / `is_ebreak` / `is_dret` | 3 | 特权/调试指令 |
| `amo_aq` / `amo_rl` | 2 | AMO 顺序位 |
| `fence_pred[1:0]` / `fence_succ[1:0]` | 4 | fence 前驱/后继集合 |
| `fence_tso` / `fence_i` | 2 | fence.tso / fence.i |
| `cbo_op[2:0]` / `is_cmo` | 4 | CMO 子类型 |
| `is_vec` / `vec_ctl` | 1 / 21 | `vm/lmul/sew/nf/mop/vill/vstart` 快照 |
| `lat_class[2:0]` / `pred_lat[3:0]` | 7 | 延迟类别与预测延迟（wakeup/replay） |
| `iq_part[1:0]` / `replay_pri[1:0]` | 4 | IQ 分区归属与 replay 优先级 |

### 4.1 操作选择子（`alu_op` / `br_op` / `mdu_op` / `fp_op` / `fp_fmt` / `dst_fmt` / `alu_b_sel`）

译码在 D2 把每条指令翻译成执行期微操作码，`rename`/`dispatch` 原样透传，IQ 用
**触发器 side-band**（203 b 表项不变）分区承载，`issue_top` 还原成完整 `uop_t`。
side-band 按分区裁剪：ALU 7 b、MULDIV 5 b、BR 4 b、FP 16 b、MEM 17 b（`sq_idx[6:0]` +
`lq_idx[6:0]` + `fp_fmt[1:0]`，前者给 FLH/FLW/FLD/FSH/FSW/FSD，后两者给 LSU 定位
LSQ 项 + `is_fp` 1 b），合计 3304 b 触发器（其中 MEM 7+7+2+1 b × 96 = 1632 b；203 b 表项不变）。
执行单元与 `core_top` MUST 直接消费这些字段，**不得**再按 `inst` 重新译码。
数值以 `openpif_types_pkg.sv` 的 `UOP_*` 表为唯一来源（只追加、不改已有值）。

| 字段 | 编码来源 | 说明 |
|---|---|---|
| `alu_op[5:0]` | `UOP_ALU_*` | 0–16 = `exec_pkg::alu_op_e`（ADD…SRAW）；17–52 = Zba/Zbb/Zbs/Zicond 与 `*W` 变体（SH1ADD…CZERO_NEZ）。`exec_pkg::alu_op_e` 已按同一数值扩到 6 bit；`openpif_alu` 的 17–52 运算分支尚未落地（exec owner） |
| `alu_b_sel` | 0/1 | OP-IMM、OP-IMM-32、LUI、AUIPC 为 1；其余 ALU 为 0 |
| `br_op[3:0]` | `UOP_BR_*` | BEQ/BNE/BLT/BGE/BLTU/BGEU/JAL/JALR；非分支 0 |
| `mdu_op[4:0]` | `UOP_MDU_*` | 0–12 = `mdu_pkg::mdu_op_e`；13–15 = CLMUL/CLMULH/CLMULR（`fu=FU_MUL`）。非乘除 0 |
| `fp_op[4:0]` | `UOP_FP_*` | 0–17 = `fpu_pkg::fp_op_e`（ADD…CVT_F2I）；`feq/flt/fle` 同为 `FP_CMP` |
| `fp_fmt[1:0]` | `UOP_FMT_*` | FP 源格式（`fpu_pkg::fp_fmt_e`）。指令 `fmt`/`rs2` 是 0=S/1=D/2=H 的另一套编号，译码必须换算；LOAD-FP/STORE-FP 按 funct3 带宽度 |
| `dst_fmt[1:0]` | `UOP_FMT_*` | FP 目的格式。`fcvt.fp.fp` 的 `fmt` 字段是目的、`rs2` 是源；其余 FP 指令两者相同 |

非相关指令的选择子保持 0（`fp_fmt/dst_fmt` 取 D=2），非法指令一律复位为
`FU_NOP` + 默认选择子，保证不产生执行副作用。**custom-1（opcode `0x2B`）整空间**
（R3S1 §3.2.7 的 CPX0–CPX10）as-built 为显式保留非法：CPX 未实现，`openpif_decode_pkg`
的 `7'h2b` 分支给 `legal=0`、`exc_tval` = 原始编码，`MXSTATUS.CUSTISAEE/COPINSTEE`
门控不放行（见 `frontend.md` §7 与 `spec/ip/isa.md` §2.13）。

FP 请求旁带（I-10，已闭合）：`fp_cmp_sel[1:0]`（←funct3 重映射：`010` feq→0、`001` flt→1、`000` fle→2，即 `{0=eq,1=lt,2=le}`；逐位透传会把 feq 算成 le）、`fp_int_signed`/`fp_int_w[1:0]`
（←rs2={L,U}）、`fp_neg_prod`/`fp_neg_add`（←opcode[3:2]）由 decode 产出，IQ FP 分区
side-band（`IQ_SEL_W_FP=16`，LSB 偏移 0/5/7/9/11/12/14/15）承载、`issue_top` 还原、
`core_top` 逐字段送 `fp_req_t`；FMA 的 `rs3`（`inst[31:27]`）走 `uop_t.src_preg[2]`。
`uop_t` 458→**466 b**（FP 旁带 +5 字段、MEM 判型 +1 b `is_fp`）。

## 5 ROB 项与恢复

| 字段 | 含义 |
|---|---|
| `valid`, `completed`, `exception` | 状态位 |
| `pc`, `inst`, `rob_tag` | 提交信息 |
| `dst_arch[2:0]`, `old_preg[2:0]` | 退休释放物理寄存器 |
| `is_store`, `store_committed` | store 在退休后才能写 L1D |
| `is_branch`, `is_fence`, `is_csr`, `is_mret/sret`, `serializing` | 分支标记与串行/特权动作 |
| `br_checkpoint` | 该指令分配时占用的 RAT checkpoint |
| `csr_illegal` / `dbg_halt_boundary` | CSR 非法判决 / 调试停机边界 |
| `exc_cause` / `exc_tval` | 退休时精确异常信息 |
| `csr_addr` | 退休 CSR 写目标 |
| `sq_idx` | store 提交时定位 SQ 项 |
| `mem_wait_ack` | fence/SYNC 完成判据 |
| `fflags` / `fflags_pending` | 本指令产生的 `fflags`（由 `wb_pkt_t.fflags` 写入）与按序合并位图 |
| `ser_done` | 串行动作（fence/CSR/AMO）完成 |
| `is_vec` / `vec_ctl` | 向量上下文 |

写回契约：整数写回 `wb_pkt_t.fflags` 恒 0；FP 执行单元用同一条写回通道携带 `wr_fflags[4:0]`（side-band，与 `dst_preg` 同拍），`rob_entry_t.fflags` 在 `W1` 按序 OR 进 `fcsr.fflags`。唯一例外：`w5` 上的 FPU 整数目的完成项（feq/flt/fle 的 NV 等）携带的非零 fflags 必须随该 lane 进 ROB；给 `exec_top` 的那份副本仍清零，维持 `w4/w5`「干净 int 写回」契约。

恢复顺序（mispredict，`E1` 末）：

1. `pcgen` 接收重定向（目标 + `br_id`），同拍 `F1` 无效化。
2. `rename` 用 `br_id` 对应 checkpoint 恢复 RAT；freelist 头回滚到快照。
3. `rob` 从该分支之后截断；`IQ/LSQ` 按 `rob_tag` 清空。
4. `BPU` 更新方向/目标（`BR` 单元提供 taken/actual target）。

## 6 时序边界（每级寄存器划分）

| 边界 | 组合逻辑预算 | 备注 |
|---|---|---|
| `F1` | PC mux + uBTB/FTB 读 + TAGE 索引 | 分支目标在 `F1` 末寄存 |
| `F2` | I-cache tag 比较 + ITLB 比较 + 路选择 + TAGE bank 读 | tag、TLB、预测表同拍 |
| `F3` | I-cache data 读（64 B，4×16 B bank）+ TAGE 比较/选择 | 4 bank 并行读 |
| `F4` | 对齐/拼接 + 预译码 + buffer 写 | 12 条/拍入 ibuf |
| `D1` | 长度译码 + 边界 | 6 条/拍 |
| `D2` | 译码表 + 立即数 + 融合 | 6 条并行 |
| `R1` | RAT 读 + freelist 弹出 + 目的分配 | 关键路径，禁乘法 |
| `R2` | ROB/IQ/LSQ 分配 + 端口仲裁 | 分配指针更新 |
| `I1` | IQ 选择树 + wakeup 比较 | 8 端口，int 128 项 age matrix |
| `I2` | PRF 读 + bypass mux | 8 个 int 双源读组（16 读口；`rp7.s0` = P5 的整数源，`rp7.s1` 空置，见 I-10d） |
| `E1` | ALU（3）/ 分支比较（2 条/拍）/ AGU（2） | 分支重定向 |
| `E2` | MUL 部分积 / FMA / L1D tag | 可变延迟握手 |
| `M1` | L1D data / WB 总线 | 8 写口（6 int + 2 fp）；int `w5` 由 LSU 完成项与 FPU 整数目的结果共用（FPU 优先，LSU 项留在 FIFO，见 I-10b） |
| `W1` | 退休仲裁 + CSR 提交 | 6-wide |

## 7 接口变更流程

1. 提出者在 `spec/design/microarch/interface.md` 提 PR 式修改（字段/端口）。
2. 主 session 批准后，同一 wave 内所有消费方同步改端口与断言。
3. 任何字段语义变化 MUST 附一条定向用例（`verification/testcases/directed/if_<name>/`）。
