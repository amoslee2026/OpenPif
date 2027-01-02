---
title: "OpenPif（原 OPENPIF）浮点与矢量单元微架构（fpu_vector）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [fpu, fma, fdsu, fflags, rvv, vector, vstart, lmul, microarch]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---

# 浮点与矢量单元微架构

本文件定义 M2 标量 F/D 通路与 M4 RVV 1.0 向量单元：模块、端口、流水时序、冒险、异常与验证钩子。
参数名取自 `openpif_params_pkg.sv`；跨 block 字段以 `interface.md` 为准，本文件只细化不重定义。
M4 由 `ENABLE_RVV` 门控，M2 交付不含 `rtl/vector/`。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 看 M2/M4 范围与参数 | §1 |
| 看模块与端口 | §2 |
| 看 FMA/FALU/FDSU 通路与 fflags | §3 |
| 看 fp PRF 与重命名 | §4 |
| 看向量 CSR、lane、访存、vstart | §5 |
| 看延迟/吞吐与冒险矩阵 | §6 §7 |
| 看边界、异常、PMU、验证、未决、接口变更 | §8–§12 |

## 1 范围与参数绑定

| 项 | M2（标量 F/D） | M4（RVV 1.0） |
|---|---|---|
| ISA | RV64F + RV64D（`ENABLE_D=1`）与 `fflags/frm/fcsr` | V + Zve64d，`misa.V=1` |
| 发射/执行 | 占 `ISSUE_PORTS` 的 1 个 `FPU/FMA` 端口；`openpif_fpu_top` | 复用同一端口；`openpif_vec_top` 复用 `openpif_fma` 的 64-bit 尾数核心 |
| 门控 | 常开 | `ENABLE_RVV` + `OPENPIF_RVV` 宏；=0 时 `rtl/vector/` 不例化 |
| 寄存器 | fp PRF 160×64（128 在飞 + 32 架构），重命名 | VR 32×128 独立阵列，不重命名（§5.2） |
| CSR | `fflags(0x001)`、`frm(0x002)`、`fcsr(0x003)` | 加 `vstart(0x008)/vxsat(0x009)/vxrm(0x00A)/vcsr(0x00F)/vl(0xC20)/vtype(0xC21)/vlenb(0xC22)` |

| 参数 | 默认 | 说明 |
|---|---|---|
| `ENABLE_D` / `ENABLE_RVV` | 1 / 0（M4 交付为 1） | 关闭时 D 类或全部向量指令非法（cause 2），向量 CSR 不存在 |
| `VLEN` / `ELEN` | 128 / 64 | `VLENB=16`（手册 §19.3.3.7，PDF p392）；SEW ∈ {8,16,32,64}（表 19.2） |
| `VEC_LMUL_MAX` | 8 | LMUL ∈ {1,2,4,8}；手册另支持 1/8–1/2，本设计不支持（§11） |
| `VEC_VREG` | 32 × 128-bit | 4 KB，4R2W |
| `PRF_FP_ENTRIES` | 160 | 128 在飞 + 32 架构（64-bit/项），4R2W；4 个读口 = fs1/fs2/fs3/FP store 数据 |
| `FDSU_ITERS_S/D` | 7 / 15 | radix-16 SRT，2 bit 冗余 |

## 2 模块划分与端口

### 2.1 `rtl/fpu/`

| 文件 | 职责 | 关键端口 |
|---|---|---|
| `openpif_fpu_top.sv` | 端口仲裁、pipe valid、FDSU busy、WB 汇聚、flush 取消 | `req_i`（`fp_req_t`，见 §2.1.1）、`frm_i[2:0]`、`flush_i`/`flush_tag_i[7:0]`（I-68，见 §3.5）、`fp_wb_*`、`int_wb_valid/data/rob/fflags/preg`、`illegal_*`、`fs_dirty_o`、`fdsu_busy_o`、`fp_ld_*`/`fp_wb1_*`/`fp_st_*` |
| `openpif_fp_unpack.sv` / `_fma.sv` | 解包与分类（NaN/Inf/0/subnormal、NaN-box）；53×53 乘、三输入对齐、LZA、规格化 | `i_fmt[1:0]`、`i_data[63:0]`、`o_sign/o_exp[10:0]/o_mant[52:0]/o_cls[9:0]`；`i_a/b/c`、`o_sum`、`o_sticky` |
| `openpif_falu.sv` | FADD/FSUB/FMIN/FMAX/FEQ/FLT/FLE/FSGNJ/FCLASS/FMV | `i_op[3:0]`、`o_fp_res[63:0]`、`o_cmp` |
| `openpif_fp_cvt.sv` | int↔FP、S↔D、饱和与非法判断 | `i_op[3:0]`、`o_int_res[63:0]`、`o_fp_res[63:0]`、`o_nv` |
| `openpif_fp_round.sv` | 5 种舍入 + 动态 `frm`、NaN 规范化、`fflags` | `i_rm[2:0]`、`i_guard/sticky`、`o_data`、`o_flags[4:0]` |
| `openpif_fdsu.sv` | 除法/开方定序、开方初值、余数回代 | `i_start`、`i_op`、`o_done`、`o_result`、`o_flags` |
| `openpif_fp_prf.sv` | 160×64 fp PRF，4R2W（r0=fs1、r1=fs2、r2=FMA rs3、r3=FP store 数据） | 见 §4 |

#### 2.1.1 `fp_req_t`：FP 请求旁带（I-10）

`openpif_fpu_top` 的唯一请求口是 `req_i : fp_req_t`（228 b）。其中**执行期选择子**
不由 FPU 从 `fp_op` 反推，而是逐位来自 `uop_t`：decode 按指令编码产出 →
rename/dispatch 透传 → IQ 的 FP 分区 side-band 承载（`IQ_SEL_W_FP = 16`）→
`core_top` 逐字段赋值。位宽只在 `openpif_types_pkg` 定义一次
（`UOP_FP_CMP_SEL_W = 2`、`UOP_FP_INT_W_W = 2`），`uop_t`/`issue_pkg`/`fpu_pkg`
三处同源，改一处即三处同步。

| `fp_req_t` 字段 | 宽 | `uop_t` 字段 | decode 来源（RISC-V 编码） | FPU 消费点 |
|---|---|---|---|---|
| `op` | 5 | `fp_op` | OP-FP funct7+funct3 / FMA opcode | 5 条 pipe 分流（`fpu_top`） |
| `fmt` / `dst_fmt` | 2 / 2 | `fp_fmt` / `dst_fmt` | 指令 `fmt`、`fcvt` 的 `rs2` | 格式选择与装箱 |
| `cmp_sel` | 2 | `fp_cmp_sel` | `f3`：000 feq / 001 flt / 010 fle | `fp_add_lane` 的 `FP_CMP` 结果 |
| `int_signed` | 1 | `fp_int_signed` | `fcvt` 的 `rs2[0]` 取反（0 = 有符号） | `fp_i2f_lane`/`fp_f2i_lane` 饱和 |
| `int_w` | 2 | `fp_int_w` | `fcvt` 的 `rs2[1]`（0 = W 32 b / 1 = L 64 b） | 同上 |
| `neg_prod` | 1 | `fp_neg_prod` | FMA opcode[3]（fnmsub/fnmadd） | `fp_fma_lane` 乘积符号 |
| `neg_add` | 1 | `fp_neg_add` | FMA opcode[2]（fmsub/fnmadd） | `fp_fma_lane` 加数符号 |
| `rm` | 3 | `fp_rm` | OP-FP/FMA 的 `f3`（111 = 动态取 `frm`） | `fpu_top` 的 rm 解析/非法判定 |
| `src1` / `src2` / `src3` | 64×3 | `src_preg[0..2]` | `rs1` / `rs2` / FMA 的 `rs3 = inst[31:27]` | 算术操作数（`src3` 仅 FMA） |
| `dst_preg` / `rob_tag` | 9 / 8 | `dst_preg[0]` / `rob_tag` | rename / dispatch | 写回路由（`dst_preg` 取 `PREG_W=9`：FP 目的是 fp preg 的低 8 b，整数目的是完整 9 b） |

集成契约（`core_top` 侧已按此落地，本表是唯一口径）：

1. 五个旁带字段各一行赋值，不得再按 `inst` 反推：
   `fpu_req.cmp_sel = issue_uop[5].fp_cmp_sel;`（`int_signed`/`int_w`/`neg_prod`/
   `neg_add` 同形）。漏接任一行的症状是「同一条微操作对所有谓词/变体给同一结果」。
2. fp PRF 读口 = **4**（`exec_pkg::PRF_FP_RD_PORTS = 4`，阵列 `PRF_FP ports.r=4`）：
   r0 = P5 的 `fs1`、r1 = P5 的 `fs2`、r2 = P5 的 `fs3`（仅 `fu=FU_FMA` 时读）、
   r3 = FP store 数据（P6/P7 的 `fs2`）。**不能**把 store 数据与 `fs2` 复用一个口：
   `issue_top` 是**单 IQ 8 grant**（`rtl/issue/openpif_issue_top.sv:49-56`），P5(FP) 与
   P6/P7(MEM) 同拍可发 FP uop + FP store，复用会读到 store 数据。
   源域的判定按**每个源**（`rename_pkg::src_is_fp()`）：`FSH/FSW/FSD` 的 `rs1`（base）
   在整数域、`rs2`（数据）在 fp 域；`FLH/FLW/FLD` 的 `rs1` 在整数域；`fcvt.*.{w,wu,l,lu}`
   与 `fmv.*.x` 的 `rs1` 在整数域；其余 FPU/FMA/FDIV 源在 fp 域。只按"目的域"判会
   把 FP store 的数据源当整数换名（读到整数 PRF，r3 也就成了整数号）。
2b. 整数源读口（I-10d）：`fcvt.*.{w,wu,l,lu}` 与 `fmv.*.x` 的 `rs1` 在**整数** PRF，
   P5 原有的 7 个双源读组（`rp0..rp6` ← P0..P4/P6/P7）里没有 P5 的组。故 int PRF
   增加第 8 个双源读组（`exec_pkg::PRF_RD_GROUPS 7→8`、`PRF_INT_RD_PORTS 14→16`、
   阵列 `PRF_INT ports.r=16`），只用 **s0**（`s1` 固定 `rd_en=0`），读地址 =
   `issue_uop[5].src_preg[0]`。`core_top` 在 `fu=FU_FPU` 且
   `fp_op ∈ {FP_CVT_I2F, FP_MV_FX}` 时把 `fpu_req.src1` 切到该读口数据，并同时
   关掉 `fp_rd_en[0]`/`fp_rd_en[1]`（该 uop 没有 fp 源，读一个 int 号只会白读）。
   `fp_cvt_pipe` 的 `FP_CVT_I2F` 与 `fp_add_lane` 的 `FP_MV_FX` 都取 `src1`，
   所以只需一个口、且不需要 `src2`。

3. `src3`（FMA 的 `rs3`）换名链：`uop_t.src_preg[2]` 在 D2 填 `inst[31:27]` 的架构号
   → rename 用 RAT_FP 的**第 3 源读口**换物理号（`RAT_FP` 外部读口 12→18 = 6 lane × 3 源）
   并把 `src_ready[2]` 取 `fp_rdy_eff`（非 FMA 固定 `src_preg[2]=0`、`src_ready[2]=1`，
   否则 IQ 的 `rdy2` 会永远等待一个不存在的源）→ dispatch/IQ 表项透传 → 发射口
   `issue_uop[5].src_preg[2]` 送上 r2 读出 → `fpu_req.src3`。
4. FP 访存判型（I-10c）：`uop_t` 新增 `is_fp`（LOAD-FP/STORE-FP，opcode 0x07/0x27），
   MEM 分区 side-band 16→17 b 承载（`IQ_SEL_W_MEM`；96 项 ×1 b），LSU 用它决定
   写回域（fw1）与 store 数据来源（fp PRF 读口 3）。**不能**在 LSU 用 `inst[6:0]`
   判型：`inst` 只在 BR/FP 分区的 `iq_sb_t` 里，MEM 分区发射口恒 0（实测 FP load
   会走整数写回、FP store 取整数数据）。
   FP-load 完成项（I-10f）：LSU 两条 M1 lane 都可能给出 FP load，而同拍可能叠加
   一条 FPU 结果 ⇒ 最坏 3 条 fp 域完成项/拍，但 fp PRF 只有 2 个写口（`fw0`/`fw1`）、
   ROB 只有 8 条完成 lane（6 int + 2 fp）、IQ 只有 2 个 fp 唤醒口。因此
   `core_top` 在 LSU 与 `fpu_top` 之间放一个 **8 深 FP-load 完成 FIFO**
   （`{rob_tag, fp_preg, data}`）：两 lane 都可压入（≤2/拍），每拍只弹出 1 条到
   `fw1`，并把 FIFO 余量并入 `lsu_wb_accept_ok`（`cnt ≤ 3` 时暂停新的 MEM 发射；
   在途 ≤ 2 lane × 3 级 + 1 个 nc 保持寄存器 = 7 条，`4 + 7 − 3 = 8` 恒不溢出，
   SIM 侧有溢出断言兜底）。fld 的完成项因此**不会丢**，只可能晚 1 拍。
   FP store 仍是**单口**（`fpu_top` 单 `fp_st_*` + fp PRF 第 4 读口）：同拍两条 FP store
   由 `core_top` 对 MEM lane1 的 `issue_ready` 做反压（不是 `$error` 丢弃），
   第 2 条留在 IQ 下一拍再发。

4b. 写回口的域分配（I-10b）：目的域由**目的寄存器类**决定，不由 `fu`/opcode 决定。
   `rename_pkg::dst_is_fp(inst)`：`LOAD-FP`（0x07）→ fp；`OP-FP`（0x53）里
   `f5 = inst[31:27] ∈ {0x14 feq/flt/fle, 0x18 fcvt.f2i/f2u, 0x1c fmv.x/fclass}` → **整数**目的，
   其余 → fp；其它 opcode → 整数。于是 `feq/flt/fle/fclass/fmv.x/fcvt.f2i` 拿到
   **整数 preg**，其完成项走整数写回口：`fpu_top.int_wb_*`（含新增的
   `int_wb_preg_o[PREG_W-1:0]`）在 `core_top` 里抢 **LSU 的 int 写回 lane（`w5`）**
   —— 优先级高于 LSU FIFO 头（FIFO 不弹出、下一拍重放，无损）。这样：
   `w5` 走的是 `exec_top` 的既有整数写口（自带同拍 `rd_fwd_hit` 前递与
   `flush` 复门控）、`wb_arb` 的既有 lane（ROB 完成/唤醒/`flush_mask` 同源）、
   `rename_top.wb_int_wr_i[5]` 的既有就绪置位，不需要新增 lane/端口/唤醒口。
   `fpu_top` 的 `fp_occ`/`int_occ` 两张预约表也因此正好对应两条**不同**的完成 lane。
5. 面积影响 [INFERENCE]：fp PRF 每多 1 个 160×64 读口 ≈ 160×64 个 2:1 mux 的扇入
   （flop 阵列，约 +1.2 K 等效门 / 口；2→4 读口合计 ~+2.5 K 等效门，相对 160×64
   = 10 Kb 阵列本体是可接受量级；改真宏时按 memory compiler 复制份数重算）；
   RAT_FP 每多 1 个 32×9 读口 ≈ 32×9 的 2:1 mux（12→18 共 +6 口 ≈ +1.7 K 等效门）。
6. 集成后必须重跑 `bash verification/tb/unit/fpu/run.sh`（含 `tb_fp_req_sideband` 的字段
   来源检查）与 `utils/rtl_lint.sh`；core 级用 `verification/tb/core/selftest/gen_fp.py`
   `--case fp`（fld 常量 → fadd/fmul/四个 FMA 变体 → fsd/ld → tohost）、
   `--case cmp`（I-10b：feq/flt/fle/fclass/fmv.x/fcvt.f2i）、
   `--case i2f`（I-10d：fcvt.d.{w,wu,l,lu}/fmv.d.x）、
   `--case dual-fld`（I-10f：同拍两条 fld）、
   `--case rvc-fp`（I-66：c.fld/c.fsd + FP 消费者）、
   `--case f0-dst`（I-67：写 f0 后立刻读回 + x0 零语义）、
   `--case flush`（I-68：mispredict 跨过在飞的 fdiv.d，复用被释放的 preg）
   做 A/B，并配 `--iss-check` 对拍 ISS。

### 2.2 `rtl/vector/`（M4）

| 文件 | 职责 |
|---|---|
| `openpif_vec_top.sv` | 指令接收、元素定序、写回、`vstart` 捕获 |
| `openpif_vec_ctrl.sv` / `_vec_dec.sv` | `vtype/vl/vstart/vxrm/vxsat` 与三条 `vsetvl*` 规则；uop → 每拍元素组、tail/mask 计划、`nf`/`mop` 展开 |
| `openpif_vregfile.sv` | 32×128-bit，4R2W，按 LMUL 组读 |
| `openpif_vec_alu.sv` / `_vec_mul.sv` | 加/减/逻辑/移位/比较/饱和（4×32 lane，跨 lane 进位）；VMUL/VMACC（4×32 或 2×64） |
| `openpif_vec_perm.sv` / `_vec_redu.sv` | `vslide/vrgather/vcompress/vmerge/vmv`；128→1 归约树 `vredsum/vredmax/...` |
| `openpif_vec_fp.sv` | VFALU/VFMAU/VFDSU：4×FP32 或 2×FP64 lane，复用 `openpif_fma` 尾数核心 |
| `openpif_vec_mask.sv` / `_vec_fault.sv` | `v0` 掩码展开、`vcpop/vfirst/vmsbf/vmsof`、`vma`；元素号 → `vstart`、fault-only-first 的 `vl` 截断 |
| `openpif_vec_mem.sv` | unit-stride/strided/segment/indexed 地址序列与 LSU 元素组请求 |

`openpif_vec_top` 顶层端口（节选，方向以 core 为参照）：

| 端口 | 宽 | 含义 |
|---|---|---|
| `i_vu_valid` / `o_vu_ready` | 1/1 | 向量 uop 接收（fp IQ 的 `fu=VEC`） |
| `i_vu_uop` | — | `uop_t` + `vec_ctl_t`（§12 请求新增） |
| `i_src1/2/3` | 128 | VR 读数据，LMUL 组按拍推进 |
| `i_v0_mask[127:0]` | 128 | 掩码位（每元素 1 bit） |
| `o_vu_wb_vld/data[127:0]/tag` | 1/128/`ROB_W` | 写回 VR + ROB 完成 |
| `o_vu_fflags[4:0]` | 5 | 向量 FP 标志，随指令退休合并 |
| `o_mem_req_*` / `i_mem_rsp_*` | — | 元素组请求（`vaddr/size/wdata/wmask/is_store/tag`）；返回数据与 `fault`（cause 13/15）、`vstart` 元素号 |
| `i_flush` | 1 | 来自 `W1`/`E1`，清向量流水与未提交写 |

## 3 标量 FPU 数据通路

### 3.1 流水与延迟（I1 发射为第 1 拍）

| 类 | 级 | 延迟（I1→消费者 I1） | 启动间隔 | 说明 |
|---|---|---|---|---|
| FADD/FSUB | I2 读 → **共享迭代单元 10 步**（S_CMP…S_PACK）→ 早写回 | **11** | 11 | 1-05 共享迭代数据通路（`openpif_fp_add_pipe`）：单条在飞、每步一次宽操作；不再与手册 `FADD.S=3` 对齐（偏差见 §3.3 偏差表） |
| FMIN/FMAX/FSGNJ/FCLASS/FEQ/FLT/FLE/FMV | I2 读 → S_CMP → S_HEAD（结果即完备）→ 早写回 | **4** | 4 | 同一迭代单元的非算术分支（`FP_LAT_ADD_FAST`）；比较仍走 M1 int WB |
| FMADD/FMSUB/FNMADD/FNMSUB | I2 → E1 乘 → E2 加/规格化/舍入 | 4 | 1 | 手册 `FMADD.S=4` |
| FCVT.S.W/WU/L/LU（int→FP） / FMV.X/W、FCVT.W/WU/L/LU.S、FCVT.S.D/D.S | int→FP：E1 转换 → E2 舍入（3）；FP→int 与格式转换：E1 抽取/装箱 → E2 舍入 → M1 int WB（4） | 3–4 | 1 | 手册 `FCVT.S.W=3`、FP→int「3+1」；FMV「1+1」不含流水级 |
| FDIV（S） | 每拍 2 位商的恢复式迭代 13 pass + 舍入（400 ps 波次：原 9 pass × 3 位） | 13 | 13 | 手册 `FDIV.S=8-14`；2.5 GHz 拆级代价 +4 拍（见 §3.2） |
| FSQRT（H/BF/S/D） | 多拍 restoring 开方核 `openpif_fp_sqrt_seq`：预归约 1 + 每拍 2 个根位 ceil((SIG+2)/2) + 舍入 1（H 6 / BF 5 / S 13 / D 27 拍迭代） | **7 / 6 / 14 / 28** | 同延迟 | 400 ps 波次把 ipgen `Pif_piped_fp_sqrt_dr` 的组合核（整条 SIG+2 级单拍锥，实测 fpu 块 491 lv / −4.26 ns）换成时序核；结果与原核逐位相同 |
| FDIV（D） | 每拍 2 位商的恢复式迭代 28 pass + 舍入（原 19 pass × 3 位） | 28 | 28 | 手册 D 表缺失（§11 U-1）；2.5 GHz 拆级代价 +9 拍（见 §3.2） |

FLW/FLD、FSW/FSD 走 LSU（load-to-use 4），不经 FPU。实现要点：53×53 乘法器 E1 单拍完成
（radix-4 Booth + 3:2 CSA），E2 做三输入对齐、LZA、规格化与舍入；S 操作数解包时扩展到 53-bit 尾数，
写回时 NaN-box。全部 S/D 运算支持 subnormal、不做 FTZ/DAZ；FPR 不做格式检测（手册 §4.4.2，PDF p62），
`FMV.X.W` 取 S 值低 32 位且未 NaN-box 时不置 `NV`；FP→int 的 NaN/Inf/越界由 `fp_cvt` 饱和并置 `NV`。

### 3.2 FDSU 状态机

```text
IDLE --start--> UNPACK(1) --> ITER(0..n-1) --> ROUND(1) --> WB(1) --> IDLE   // sqrt 在 UNPACK 查表取初值
```

- 除法 radix-16 SRT：每拍 4 位商，数字集 `{-8..7}`，2 bit 冗余，余数 carry-save；开方查 8-bit 初值，
  两次 Newton 迭代后进入 SRT 主循环，末拍余数符号修正。
- `o_fdsu_busy` 期间同 tag 依赖由 IQ wakeup 抑制；FDSU 非流水，第二条 FDSU 指令在 IQ 等待。
- `DZ/NV/OF/UF/NX` 在 ROUND 拍由余数、商位与指数范围产生（`0/∞` 特例在 UNPACK 短路）。
- 实现延迟（accept → 写回拍，实测于 `openpif_fpu_top` 端口，非表值推测）：
  FDIV.H = 7、FDIV.S = 13、FDIV.D = 28；FSQRT.H = 7、FSQRT.BF = 6、FSQRT.S = 14、FSQRT.D = 28。
  开方自 400 ps 波次起**不再是 ipgen 的 `Pif_piped_fp_sqrt_dr`**（其 core `Pif_fp_sqrt_dr_*`
  无 clk，SIG+2 级 restoring 全在单拍组合里；外层 8 级只是输出 skid ⇒ fpu 块 0.400 ns 实测
  491 lv / −4.26 ns），改用本仓 `rtl/fpu/openpif_fp_sqrt_seq.sv`：预归约 1 拍 → 每拍 2 个
  根位 → 舍入/装箱 1 拍 → `ready`，与组合核**逐位同结果**（400k 随机/边界案例 × 4 格式对拍 0 差异）。
  （400 ps 波次：S/D 内层核每 pass 由 3 位商降为 2 位（`S=2`），并把「归一化 + 桶移位」
  寄存器化（`PRE_REG`）、把指数/移位量/`dpp` 在启动后第 2 拍寄存（`OUT_PRE`）；
  H/BF 只做后两项 ⇒ 延迟不变。启动间隔 = 延迟。）
  与 §3.1/§3.4 的 13 / 28 实测相比：H(7) 比手册下界少 1 拍
  （生成核 `CYCLES_PER_OP=7` 即收敛，更紧、无功能影响；启动间隔 = 延迟）。
  `fpu_pkg` 的 `FP_FDSU_*`/`FP_SQRT_LAT_{H,BF,S,D}` 是单测与唤醒的计分口径（= 写回拍 + 2，
  与 FMA=4 同一口径），改任一处置都要同步重跑 FPU 单测。
- 加法类（1-05，`openpif_fp_add_pipe`）：`FP_LAT_ADD = 11`（ADD/SUB，10 步迭代）、
  `FP_LAT_ADD_FAST = 4`（MIN/MAX/SGNJ/CMP/CLASS/FMV，结果在 S_HEAD 完备）。
  逐段 levels 与"为什么非算术族必须短"见 `reports/experiment/fpu-iter-add-20261126.md`。
- 生成核收敛缺陷（FPU-IP-1，**已修复**）：`Pif_fp_div_seq_dr` 的内层定序计数器位宽
  曾按 `clog2(CYCLES_PER_OP)` 生成（厂商公式为 `clog2(CYCLES_PER_OP-3)+2`），
  H（`SIG_WIDTH=10`）与 D（52）配置迭代深度不足、商未收敛就拉高 `ready`（S 配置恰好够用），
  表现为 `fdiv.h/fdiv.d` 商值错 1–2 个 ulp 级（例：`1.5/1.0` H 得 `0x3D80` 而非 `0x3E00`）。
  2026-11-18 由 ipgen 在生成器层修复并重新生成 `rtl/gen/Pif_fp_div_seq_dr/{h,s,d}`
  与 `Pif_div_seq/w64`，实例参数不变；`verification/tb/unit/fpu` 全表回归 DIV.H/DIV.D 数据面 0 失效。
  **证据范围**：D 配置只有 `rtl/gen` 自身实例可比，无厂商 52-bit 参考实例，属
  self-reference only（不作独立硅前证据）；H/S 另有 Fraction 精确参考模型
  `verification/tb/unit/fpu/fp_ref.py`。

### 3.3 舍入与 fflags

| 项 | 实现 |
|---|---|
| 静态 / 动态 `rm` | `000 RNE / 001 RTZ / 010 RDN / 011 RUP / 100 RMM`；`111` 在 I2 读 `fcsr.frm`（CSR 串行，`frm` 无需重命名） |
| RMM（rm=4，I-153 + A-227） | **全类已真 tie-away**。转换类（f2i / i2f / f2f，含 half/bf16）：生成核无 GRS 观测点，但转换的源是精确值 ⇒ `f2i` 用 RTZ 核结果 + 源位型 GRS 判「小数≥0.5」，`i2f`/`f2f` 用手工精确舍入。**算术类（add/mul/fma/div/sqrt）已由 `A-227` 的 3-bit 核接管**：本仓对 ipgen 模板的受控偏离（`utils/ipgen/0002-a227-rmm3-3bit-rnd-mode.patch`）把 `rnd_mode` 2→3 bit 并给各模板 `case (RND_MODE)` 加 `3'd4: inc/up = guard`（G=1 ⇔ 丢弃 ≥ 半 ulp，tie 也进），重生成 5 组件 × 4 变体 = 20 个 `rtl/gen` 文件（`fp_fp2fp`/`fp2fxp`/`fxp2fp` 端口保持 2-bit，转换类不走核的 RMM）。验证：每组件 400 向量（含 rnd=4）+ 非 RMM 对照全 PASS、`ISA_FP` PASS、CoreMark 2,748,438（0% 偏差） |
| 保留 `rm=101/110` | 译码即 `exc_valid=1, cause=2`，不进入执行 |
| 标志与合并 | `NV(4) DZ(3) OF(2) UF(1) NX(0)` 随结果以 5-bit `fflags` 进 ROB（`wb_pkt_t.fflags`）；`W1` 按序 OR 进 `fcsr.fflags`，被 flush 的 uop 不改标志 |
| 精确性 | FP 异常不陷入；「精确」= 标志只在退休边界可见；唯一陷入为非法指令（cause 2）与 `FS=00`（`W1` 用当前 `mstatus.FS` 判定） |
| 延迟（对厂商手册的受控偏离） | `FADD.S` 手册 3 拍 ⇒ 本实现 **11 拍**（1-05 共享迭代：10 步 × 单宽操作，单条在飞/吞吐 1/11）；`FMUL.{h,bf,s,d}` 3 拍 ⇒ **14/13/21/35 拍**（2-01 同构：radix-4 Booth 每位一拍 + 尾段 7 步，`FP_LAT_MUL_{H,BF,S,D}` = `FP_MUL_ND_*` + 8）；`FMIN/FMAX/FSGNJ/FCLASS/FEQ/FLT/FLE/FMV` **4 拍**。指令语义、`fflags`、退休顺序不变（ROB 按 tag），只有延迟/吞吐变；`FP_LAT_ADD*`/`FP_LAT_MUL_*` 是写口预约与单测的唯一口径。代价：FP 密集负载吞吐 1/11～1/35；收益：块级 0.5 ns 可达（add 见 `reports/experiment/fpu-iter-add-20261126.md`，mul 见 `reports/experiment/fpu-iter-mul-20261126.md`） |
| NaN | 输入 sNaN 置 `NV`；输出统一 qNaN `0x7fc00000`/`0x7ff8000000000000`；FMIN/FMAX 的 NaN/±0 按 IEEE-754-2019；bf16（`FXCR.BP16=1`）的规范 qNaN 是 `0x7fc0`，见 §3.6 |

### 3.4 Zfh 半精度（binary16，决策 5-03，M2）

| 项 | 实现 |
|---|---|
| 范围 | 全量 Zfh（含 Zfhmin）：`flh/fsh`、`fmv.x.h/fmv.h.x`、`fcvt.{w,wu,l,lu}.h` 与反向、`fcvt.{s,d}.h` 与反向、`fadd/fsub/fmul/fdiv/fsqrt.h`、`fsgnj{,n,jx}.h`、`fmin/fmax.h`、`feq/flt/fle.h`、`fclass.h`、`fmadd/fmsub/fnmsub/fnmadd.h` |
| 参数 | `ENABLE_ZFH=1` 默认开启；为 0 时上述编码在译码期 `exc_valid=1, cause=2` |
| 数据通路 | 复用 F 单元、**单一舍入**：I2 解包 half 到 11-bit 有效尾数 + 8-bit 指数域，E1/E2 内以足够宽的内部格式（尾数 + guard/round/sticky）做对齐、乘加与规格化，仅在末级按舍入模式做**一次** RNE 舍入到 10-bit 尾数/5-bit 指数；不得经过 float32 中间表示（会二次舍入）。FMA 复用 53×53 阵列，低位对齐后按 half 精度舍入；写回 NaN-box（高 48 位全 1） |
| 延迟 | 与 S 同构：FADD 11 拍（迭代单元）、比较/转换 4 拍、FMA 4 拍、FDIV/FSQRT.H 8–14 拍（启动间隔 8）；`flh`/`fsh` 走 LSU，load-to-use 4 |
| 舍入/标志 | `frm` 全 5 种模式；`NV/DZ/OF/UF/NX` 与 S 同源；half 溢出→±Inf、下溢→subnormal 或零（不做 FTZ）；sNaN 输入置 `NV`，输出 quiet NaN 统一 `0x7e00`（boxed） |
| 装箱规则 | 任何 Zfh 结果写入低 16 位并把高 48 位置 1；读 half 操作数时若高 48 位非全 1，按 canonical NaN 处理（Zfh §3.1 boxing）。**`FXCR.BP16=1` 时同一 16 bit 容器按 bfloat16 解释（8/7、规范 qNaN `0x7fc0`），见 §3.6** |
| 验证 | `models/model_v2/isa/zfh_test.go`（decode 全表 + 值向量，含 5 种舍入、subnormal/Inf/NaN/fflags/`fclass` 全 10 类）；`tests/zfh/` 的 `_Float16` 端到端（`utils/toolchain_check.sh` 第三 case） |

### 3.5 flush 取消（I-68）

redirect 广播只有一拍（`flush_ctrl` 的 `flush_valid`/`flush_tag`，与 `wb_arb` 的
`wb8_flush_mask` 同源同口径），而 FP 结果晚 3–19 拍才到写回口。**只靠写回当拍的
`flush_mask` 不够**：固定延迟流水/FDSU 里还在飞的项会在之后几拍无条件写回，落到
已被 checkpoint 恢复释放、又被重新分配的 preg 上（并完成一个可能已重分配的 ROB tag）。

| 项 | 实现 |
|---|---|
| 端口 | `flush_i`、`flush_tag_i[ROB_W-1:0]`（接到 `fpu_top`，再分发给 4 条固定延迟流水与 FDSU） |
| 判龄 | `fpu_pkg::fp_tag_younger(a,b)`：8 位环绕差非零且最高位 0，只杀**严格年轻**于 flush 点的项（触发重定向的分支/系统指令自身必须完成） |
| 固定延迟流水 | 每个级寄存器（add/mul 的 s1·s2、FMA 的 s1·s2·s3、cvt 的 s1·p3·p4）按该级 `rob_tag` 清 `valid`；写回当拍的 flush 仍由 `wb_arb` 的 `flush_mask` 屏蔽 |
| 接收口 | `flush_i` 当拍 `req_ready_o=0`（不接收新项）；IQ 同拍看 `issue_flush_valid` 撤销请求/清年轻项，故不会丢指令 |
| FDSU | 新增 `kill_q`：flush 拍只取消**写回**（`wb_o.valid = done && !kill_q`），`busy` 仍按原游标走到自然完成拍才释放。**不能**提前 start 下一条：生成核没有 abort 口，商/余数内部迭代寄存器会串台 |
| 之后新发射 | 不受影响：它们的 tag 虽然更年轻，但不在 flush 拍的在飞集合里（不是"按 tag 开窗口"实现） |

证据（I-68）：`verification/tb/unit/fpu` 的 `t_flush_kill`（老项保留 / 年轻 FMA+FDIV 取消 / FDSU 释放 /
flush 后新项写回 4 组检查）；core 级 `gen_fp.py --case flush`（冷分支 mispredict 跨过在飞的
`fdiv.d`，被释放的 preg 立刻被 `fadd.d` 复用：修复前回读到被冲刷 FDIV 的 1.0，修复后 2.0）。
core 级实测（`+qy_lat` 探针）：FDIV 在 cycle 54 进入 FDSU（dst preg 33），redirect 后同一 preg
33 在 cycle 64 分配给 `fadd.d` —— 正是必须被 tag 取消覆盖的窗口。

### 3.6 bf16（FXCR.BP16）as-built（2026-11-24，I-109 切片 A）

`FXCR`（0x800）**bit31 = BP16**：置 1 后 16 bit 浮点按 **bfloat16** 解释（exp 8 / frac 7 /
bias 127，位型 = fp32 高 16 位；D-MAS-BE-23 / A-145，厂商 `ISA_FP` 的 `FPUBP16SET 1` 段）。
S/D 路径逐位不受影响；译码仍发 `fmt=H`，由 `openpif_fpu_top` 的 `fmt_bf16_i` 经
`fpu_pkg::fp_efmt()` **一次定型**成 `FMT_BF`，`fp_req_t` 的 `fmt` 与 `dst_fmt` 都过这一关
（`fcvt.h.s` 的目的是 16 bit），下游 pipe/lane 只认一个 fmt。

| 项 | as-built |
|---|---|
| 枚举/几何 | `fp_fmt_e` 追加 `FMT_BF = 2'd3`（只追加，不改旧值）；`fp_sig_w=7`、`fp_exp_w=8`、`fp_width=16`、`fp_canon_nan(BF)=0x7FC0`、`fp_box(BF)` = H 同规则（高 48 位全 1） |
| NaN 口径 | 规范 qNaN `0x7FC0`；`0x7FA0` = sNaN（quiet 位 = frac[6] = 0）→ NV；`0x7FF8` = qNaN → 不置 NV；未装箱（高 48 位非全 1）按 **bf16 规范 qNaN** 读，不置 NV |
| 四条流水 | 每条 pipe 在原有 S/H/D lane 旁**再并行例化一套 bf16 lane**，按 `s1.fmt` 选择：add（FADD/FSUB/FMIN/FMAX/FSGNJ*/FCMP/FCLASS/FMV）、mul、fma、cvt（F2F 4 向 + I2F + F2I）。延迟与同格式族一致（add/mul 3、fma 4、cvt 3/4），bf16 不是"旁路"，是第 4 套实例 |
| 生成核 | `Pif_fp_add_dr_7_8_1_1_0`、`Pif_fp_cmp_7_8_1`、`Pif_fp_max2_7_8`、`Pif_fp_mult_dr_7_8_1_1_0`、`Pif_fp_madd_dr_7_8_1_1_0`、`Pif_fp_fxp2fp_dr_64_0_1_7_8_1`、`Pif_fp_fp2fxp_dr_7_8_1_64_0`、`Pif_fp_fp2fp_dr_{7_8_1_52_11_1_0, 23_8_1_7_8_1_0, 52_11_1_7_8_1_0}`、`Pif_fp_div_seq_dr_7_8_1_5_0_1_1_0_0`、`Pif_piped_fp_sqrt_dr_7_8_1_1_8_0`（`rtl/gen/*/bf*`，生成脚本 的表是唯一真源） |
| FDSU 延迟 | **fdiv.bf16 = 7 拍**（`CYCLES_PER_OP=5`，完成游标 `DIV_CYC_BF=6` ⇒ 写回 = 5；计分口径 `FP_FDSU_BF=7`）；**fsqrt.bf16 = 8 拍**（多拍核 NR=9 ⇒ 5 拍迭代、写回 = 6；计分 `FP_SQRT_LAT_BF=8`）。参数级说明：SIG=7 只有 `CYCLES_PER_OP∈{4,5,10}` 满足内层 `used=Q-(P-1)S≥0`，取 5（I-147） |
| bf2s 偏差 | bf16→fp32 是**精确**变换（同 bias，fp32 次正规粒度细 2^16），位型就是 `{a[15:0], 16'h0}` ⇒ `fp_f2f_lane` 用纯移位，**不生成也不引用** `Pif_fp_fp2fp_dr_7_8_1_23_8_1_0`：该几何在 AS<ZS 且输出次正规时模板 `sh = AS+1-ZS-ew` 为负、被当无符号移位，把 bf16 次正规 flush 成 0（I-146） |
| 端口 | `openpif_fpu_top` 新增 `fmt_bf16_i`，**带默认值 `1'b0`**：`core_top` 接线前等价"bf16 关"，Verilator/VCS 都不会因悬空 Z 让 `fp_efmt` 的三目出 X。接线见 §12 第 9 条 |
| 验证 | `verification/tb/unit/fpu`：`gen_vectors.py` 的 fmt/dst 码 3 = bf16（TB 翻成「译码侧 H + `fmt_bf16_i=1`」，与真实路径一致），1624 条 `fmt=3` + 142 条经目的格式，覆盖 18 个 opcode；bf16 随机流独立，h/s/d 的 4135 行向量与引入前**逐字节相同**；官方 `ct_fpu_smoke.s` BP16 段前 15 条（INST0–INST14）逐条复现且 data 与厂商期望一致 |

关键判据（单测实测）：`0x7FA0+0x7FA0 → 0x7FC0`+NV；`0x7FF8+0x7FA0 → 0x7FC0`+NV；
`inf + (−inf) → 0x7FC0`+NV；`0x0001+0x0001 → 0x0002`（次正规，无标志）；
`0x0001+0x3F00 → 0x3F00`+NX；未装箱源 `→ 0x7FC0` 且无 NV；`fcvt.h.s(0x7E00_0000) = 0x7E00`；
`fcvt.s.h(0x7FA0) = 0x7FC0_0000`+NV。端到端判据（`m2_bf16`、official `ISA_FP`）待
`csr.fxcr[31] → core_top → fmt_bf16_i` 接线后收口。

## 4 寄存器堆与重命名交互
| 项 | 值 |
|---|---|
| fp PRF | 160 项 × 64-bit = 128 在飞（重命名窗口，覆盖 `ROB_ENTRIES=256` 的 FP 份额）+ 32 架构项，4R2W（r0/r1/r2 = fs1/fs2/fs3，r3 = FP store 数据） |
| 写口/唤醒 | FALU E1 末、FMA E2 末、FDSU WB 拍写；独立 fp 写口，不占 `M1` 的 6 个整数写口；同拍广播 `(tag, latency)`，I2 有 E1/E2→I2 bypass |
| 读口冲突 | 单 FP 发射口保证每拍至多 1 条 FP uop；加上 P6/P7 的 FP store 数据共 4 个读口，**同拍 FP uop + FP store 也不冲突**（P5 与 MEM 口可同拍发射） |
| 重命名/释放 | `RAT_FP` + `freelist_fp`（128 项），`dst_preg[1]` 存结果；分支 checkpoint 恢复；`W1` 归还 `freelist_fp`。`fflags` 不重命名、不分配物理寄存器，5-bit payload 随 ROB 传递（§12） |

32 个架构项固定映射到 `preg[159:128]`，仅供 `FS=00` 边界、调试与上下文切换读写；正常执行只用
`preg[127:0]` 的在飞窗口。向量寄存器不复用该阵列（§5.2）。

## 5 向量单元（M4）

### 5.1 vtype/vl/vstart 与 vsetvl

| 字段 | 位 | 行为 |
|---|---|---|
| `vtype.vill` | XLEN-1 | 非法 SEW/LMUL 置 1（手册 §19.3.3.6，PDF p392）；`vill=1` 时其余位读 0 |
| `vtype.vma/vta` | 7/6 | 均按 undisturbed 实现（`vma=1` 也允许 undisturbed），免去目的读改写 |
| `vtype.vsew` | 5:3 | {8,16,32,64}；其他 → `vill=1`（表 19.2） |
| `vtype.vlmul` | 2:0 | ratified 编码 `000/001/010/011` = m1/m2/m4/m8；`101/110/111` = mf8/mf4/mf2（**分数 LMUL 支持**，仅在 `VLMAX==0` 时 `vill`）；`100` 保留 ⇒ `vill`。P1 定案与依据见 `rvv.md §1/§3`（D-RVV-01） |
| `vl` / `vstart` | 64 | `vsetvl*` 按 AVL/VLMAX 计算；`vstart` 每条指令后清零，运算类要求 `vstart==0` 否则 cause 2（手册 §8.3，PDF p102） |
| `vxrm/vxsat` | 2/1 | 定点舍入（4 模式）与饱和（手册 §8.3）。`vxsat` 是 sticky：饱和事件在**提交拍**折入（`core_top` 的 pending + 退休侧脉冲，与 `fflags` 同构；见 `rvv.md §2.2`），被 squash 的项不置位；只能由 CSR 写清零 |

`VLMAX = VLEN/SEW × LMUL`：`e8,m8=128`、`e32,m1=4`、`e64,m1=2`、`e64,m8=16`。`vsetvl*` 在 `vec_ctrl`
执行、`W1` 提交（与 CSR 同边界），向量指令按程序序进入向量单元，故 `vtype/vl` 无重命名问题。

### 5.2 VR 组织与 lane 划分

- 32 个架构寄存器各 128 bit；`vregfile` 为物理阵列，**不重命名**：向量指令在 `vec_top` 内按序执行，
  32 个 busy 位做记分板（WAW/WAR 由串行化消解）。理由：LMUL 组目的需 LMUL 个连续 chunk，
  `uop_t.dst_preg[2:0]` 无法表达 8 个 tag，且长指令乱序收益低于面积/验证成本。
- 读口：每拍 2×128（`vs1/vs2`）+ 1×128（`vs3`，FMA）+ 1×128（掩码/store 数据）；写口 2×128
  （结果 + 掩码结果）；LMUL=8 按 chunk 轮转，每拍读 1 chunk。
- lane 划分（单条 128-bit 数据通路）：

| SEW | lane 组织 | 元素/拍 | 备注 |
|---|---|---|---|
| 8 / 16 | 16×8 / 8×16 | 16 / 8 | 乘、移位按子 lane 分组 |
| 32 | 4×32 | 4 | 跨 lane 进位链仅加法/比较开启 |
| 64 | 2×64 | 2 | 64-bit 乘分解为 2 拍 |

- 单元分配：ALU/移位/比较 → `vec_alu`；乘/乘累加 → `vec_mul`；FP → `vec_fp`（4×FP32 或 2×FP64，
  例化 2 份 `fma` 尾数核心，SEW=32 每核双 lane 时分复用）；置换 → `vec_perm`；归约 → `vec_redu`
  （复用加法树，结果写 `vd[0]`）。同一拍只有一个单元工作，由 `vec_ctrl` 元素调度器选通。
- **as-built（2026-12-11，FV-09）**：上表的独立单元没有各自成模块，实际形态是
  `openpif_vec_top` 一个 128-bit 片通路 + `openpif_vec_alu` 的组合逐元素语义
  （唯一出处 `openpif_vec_alu_pkg::vec_alu_eval`）：
  * 乘/乘加（`vmul/mulh/mulhu/mulhsu`、`vmacc/vnmsac/vmadd/vnmsub`）在 `vec_alu` 内**逐元素并行**
    实例化（SEW=64 时 2 个 64×64 乘法器；面积换吞吐，未做串行复用——后续按 PD 结果再切）；
  * 进位链（`vadc/vsbc/vmadc/vmsbc`）在 `vec_alu` 内按 SEW 边界判定，进位入逐元素来自 `v0`
    （`i_cin[15:0]`）；`vmadc/vmsbc` 走「掩码形写回」路径（写 `vd` 的位，不做元素掩码）；
  * 饱和/定点（`vsaddu/vssubu/vaadd(u)/vsmul`）在 `vec_alu` 内完成（`vxrm` 入、饱和标志出），
    `vec_top` 逐片 OR 成 `o_vxsat`；
  * 归约（`vred*` 8 算子）在 `vu_exec` 的串行状态机里折叠（`vec_red_combine`），初值 = `vs1[0]`，
    结果只写 `vd[0]`；
  * `vid.v` 在 `vec_top` 的写综合里按组内扁平元素号生成。
  * **待接线**：`vxrm`（`vec_ctrl.o_vxrm → vu_exec.i_vxrm`）与 `vxsat`
    （`vu_exec.o_vxsat → vxsat` sticky）在 `core_top` 尚未连通，核级目前恒 RNU 且 CSR 不可见；
    单元 TB（`tb_vec_alu`/`tb_vec_top`/`tb_vu_exec`）已按 4 种舍入与饱和标志验证。

### 5.3 向量访存接口（LSU）

| 项 | 实现 |
|---|---|
| 请求粒度 | 每拍至多 128-bit（对齐时 1 个元素组；跨 64 B 行或 4 KB 页时拆为 64/32-bit 多次） |
| 地址生成 | `vec_mem` 维护元素号与基址：unit-stride 步长 `EEW/8`，strided 用 `rs2`，segment 按 `nf` 循环，indexed 用 `vs2` 元素作偏移 |
| LSU 连接 | 复用 `IQ_MEM` 向量槽：AGU 只算首元素地址，其余为 `vec_mem` 内部序列；LSU 每拍收 1 个元素组 |
| 顺序 | 向量 load 可投机执行；向量 store 在 `W1` 成为最老指令后才排空到 L1D（不投机写内存） |
| 掩码/非对齐 | 关闭元素不发请求但地址仍按元素号推进；元素跨行/跨页拆分不改变元素序号 |

### 5.4 掩码、异常与 `vstart` 重启

- 掩码源恒为 `v0`：`vec_mask` 按 SEW 取 bit，`vm=1` 时全 1；掩码关闭元素写回旧值（undisturbed）。
- 元素故障（load cause 13、store cause 15）时 `vec_fault` 记录元素号 → `vstart=k`，丢弃 `k` 之后的请求，
  `mepc` 指向该指令，软件以 `vstart=k` 重入；已写回元素保持（RVV 1.0 允许）；fault-only-first 时
  `vl=k`、不陷入、`vstart=k`。
- 手册 §8.4（PDF p103）称向量 load 异常时「丢弃已读数据、`vstart=0`」，与本实现冲突：本实现取 RVV
  标准语义，差异登记 §11 U-2。向量运算不产生异常；`vill=1` 在执行前判 cause 2 且不改 `vl/vstart`。
- 中断在指令边界响应（`W1` 提交当前向量指令后取中断），不打断元素循环（手册 §8.4）。

### 5.5 向量 FP 编码与执行 as-built（S5，2026-12-03）

**编码口径（工具链 objdump 实测 36 条 + RVV 1.0 `inst-table.adoc` 双源核对）**：

| 项 | 规则 |
|---|---|
| 形式类 | `.vv`/`.vf` 只收 `funct3∈{001,101}`；`funct6` 两者**相同**（仅 funct3 区分）。`funct3=011` 是整数 OPIVI（`vmerge.vim`/`vmv.v.i`），FP 译码**不得接收**——S5 首版曾误收该 `funct6=010111`，整数向量移动被译成无消费者的 `OP_VF`，核级 `m4_alu` 死锁（修复键：`dec_vf_data` 入口守卫只收 `{001,101}`；回归钩子 `tb_decode_vf` D0 反证） |
| `.vv` funct6 | vfadd 000000 / vfsub 000010 / vfmin 000100 / vfmax 000110 / vfsgnj 001000 / vfsgnjn 001001 / vfsgnjx 001010 / vfmul 100100 / vfdiv 100000 / vfsqrt 010011 / vfcvt 010010（vs1 子码）/ 比较 eq 011000 ne 011001 lt 011011 le 011100 |
| `.vf` funct6 | 同 `.vv`，另加 vfrsub 100111 / vfrdiv 100001 / vmfgt 011111 / vmfge 011101；`vfmerge.vfm`/`vfmv.v.f` = **OPFVF** `funct6=010111`（bit25=1 且 vs2=0 为 vfmv.v.f） |
| FMA 8 形 | 101100 vfmacc / 101101 vfnmacc / 101110 vfmsac / 101111 vfnmsac（乘积 vs1×vs2、加数 vd）；101000 vfmadd / 101001 vfnmadd / 101010 vfmsub / 101011 vfnmsub（**add 族：乘积 vd×vs1、加数 vs2**，`imm[UOP_VEC_FMA_ADD_BIT]` 让执行侧交换源路由） |

**执行口径**：`.vf` 标量源 = `f[rs1]`，rename 走 FP 域（`uop_t.fp_op = UOP_FP_VF_SCALAR` 哨兵，既有 rename 零结构改动）+ FP PRF **第 5 读口**（单拍读，无发射后旁路；§4 的 4R 表按此扩展为 5R）；`vu_scalar_o` 在该口与整数 `.vx` 标量同线。`vfmerge.vfm`/`vfmv.v.f` 为纯选择路径（不进 FP 管道）。

**as-built 偏差**：FP 元素串行吞吐（§6 的 4 元素/拍留后续提速）；`vfw*`/`vfcvt.ff`/`vfclass` 显式非法（cause 2 + mtval，不静默）。

**验证钩子**：`tb_vec_fp_vf`（10 checks，含 frm 证伪锚点：`vfadd.vf 1.0 + 3×2^-24(0x34400000)` → RNE `0x3F800002` / RTZ `0x3F800001`）；`tb_vec_fp` 17 checks；decode 定向 249235/0。

**2026-12-09 状态修正（ISA 缺口定性）**：整族 **OPFVV/OPFVF 在 decode 由 `VEC_FP_READY=0` 判非法**
（cause 2 + `mtval`=原始编码，无任何架构副作用）。原因：本节的执行单元只是 FALU/MUL/FMA 切片，
未接 `openpif_fpu` 的完整舍入/异常/`fflags` 通路，核级实测「合法但不产生结果」——比显式非法危险。
上面的编码表与 `rtl/vector/openpif_vec_fp.sv` 保留（单元 TB 仍全绿），但**核级不可达**；放开前提 =
接完 FPU 通路 + `tb_vec_fp*` 对拍 + 翻转 `VEC_FP_READY`。状态口径唯一出处：`spec/ip/isa.md §2.6.3`。

## 6 延迟/吞吐表

标量见 §3.1。向量（`n = vl - vstart`，EPC = 元素/拍）：

| 类 | 启动开销 | 稳态吞吐 | 指令延迟 | 说明 |
|---|---|---|---|---|
| `vsetvli/vsetivli/vsetvl` | — | 1/拍 | 1 | `W1` 提交，串行化向量流 |
| 整数 ALU/逻辑/比较/移位 | 2 | EPC/拍 | `3 + ceil(n/EPC) + 1` | SEW=32 时 4 元素/拍 |
| 乘/乘累加 | 2 | EPC/2 拍（SEW≤32）；EPC/4（SEW=64） | `4 + 2·ceil(n/EPC)` | 64-bit 乘分解 |
| 整数除/余 | 2 | 1 元素/4 拍 | `6 + 4n` | 复用标量 DIV 迭代器 |
| 置换（slide/gather） | 3 | 1 chunk/拍 | `4 + LMUL·ceil(n/EPC)` | 跨 chunk 需重读 |
| 归约 | 2 | EPC/拍 | `3 + ceil(n/EPC) + log2(EPC)` | 结果写 `vd[0]` |
| 向量 FP ALU/FMA | 3 | 4 元素/拍（FP32）、2（FP64） | `5 + ceil(n/4)` / `5 + ceil(n/2)` | 2 份 FMA 核心时分 |
| 向量 FP div/sqrt | 3 | 1 元素/8 拍（S）、/16 拍（D） | `9 + 8n` / `17 + 16n` | VFDSU 复用 `fdsu` 定序器（实测定序见 §3.2） |
| unit-stride load/store | 2 | 128 bit/拍（LSU 允许时） | `3 + ceil(n·EEW/128)` | 跨行/页拆分另计 |
| strided/indexed | 3 | 1 元素/拍 | `4 + n` | 每元素独立地址 |
| segment（nf 字段） | 3 | 1 元素/拍 | `4 + nf·n` | 地址按字段跳跃 |

## 7 冒险矩阵

| 生产者 → 消费者 | 机制 | 惩罚 |
|---|---|---|
| FALU → FALU/FMA | 写口广播 + bypass，延迟 3 | 0（背靠背可发） |
| FMA → 任意 FP | 延迟 4，E2 写口旁路 | 0 |
| FDSU → 任意 FP | `fdsu_busy` + tag 唤醒，延迟 8–29 | 依赖者等至完成 |
| FP → int / int → FP | 前者走 `M1` int WB（+1 拍）；后者 I2 从 int PRF 读，无跨域旁路 | 依赖整数结果时加 int WB 延迟 |
| FP load → FP op / FP op → FSW | load 在 `M1` 写 fp PRF 并旁路到 I2（load-to-use 4）；store 在 I2 读第 4 读口 | 0（与 FP 发射口可同拍，4R 天然满足） |
| 任意 FP → `fcsr` 读 | CSR 串行（`serializing`），退休后可见 | 流水排空 |
| 向量 → 向量（同 VR） | 32-bit busy 记分板 + 按序执行 | 等待整条指令完成 |
| 向量 load → 向量 op | `vu_wb` 后置 ready | 同 VR 依赖 |
| 标量访存 ↔ 向量访存 | LSU 统一排序；向量 store 退休后排空 | 可能阻塞退休 |
| `vsetvl*` → 向量指令 / 标量↔向量搬运 | 程序序提交；搬运经 int/FP WB 转发 | 0 / 1–2 拍 |

## 8 边界与异常

| 场景 | 行为 | 责任单元 / 用例 |
|---|---|---|
| sNaN / qNaN 输入 | 置 `NV`，输出规范 qNaN | `fp_unpack`+`fp_round`，TC-FP-01 |
| ±0 运算 | RDN 下 `-0 + -0 = -0`；`x - x` 在 RDN 为 `-0` | `falu`，TC-FP-02 |
| subnormal / 溢出 | 全程支持，UF 与 NX 同置；按 rm 输出 ±∞ 或 ±MAX 并置 OF+NX | `fma`/`fp_round`，TC-FP-03/04 |
| 除零、0/0、∞/∞、sqrt(-x) | 除零 → ±∞ + `DZ`；其余 → qNaN + `NV` | `fdsu`，TC-FP-05/06/07 |
| FP→int 越界/NaN | 饱和 + `NV` | `fp_cvt`，TC-FP-08 |
| `rm=101/110`、`FS=00`、FMA 中间积 | cause 2 且无架构副作用；FMA 单次舍入（无中间舍入） | `dec`/`fpu_top`/`fma`，TC-FP-09/10/11 |
| `vill=1` 后执行向量运算 | cause 2，`vl/vstart` 不变 | `vec_ctrl`，TC-V-01 |
| 运算类 `vstart≠0` | cause 2（手册 §8.3） | `vec_ctrl`，TC-V-02 |
| 向量 load 第 k 元素页错 | `vstart=k`、`mepc`=该指令、重入正确 | `vec_fault`，TC-V-03 |
| fault-only-first 第 k 元素错 | `vl=k`、无陷入、`vstart=k` | `vec_fault`，TC-V-04 |
| 向量 store 页错 | cause 15、`vstart=k`、已写元素保持 | `vec_mem`+`vec_fault`，TC-V-05 |
| LMUL=8 且 `vl=VLMAX` | 8 个 chunk 不串位，尾部不受影响 | `vregfile`+`vec_ctrl`，TC-V-06 |
| 掩码关闭元素 | 旧值保持，`vta/vma` 任意组合 | `vec_mask`，TC-V-07 |
| 跨 4 KB 页 unit-stride | 拆请求，元素号连续、不重不漏 | `vec_mem`，TC-V-08 |

## 9 PMU 接入

| 事件号 | 事件 | 本单元脉冲 |
|---|---|---|
| `0x2A` | Floating Point | `fp_wb_vld && instret`（退休计） |
| `0x1F` / `0x28` | Vector SIMD / Stalled Cycles Backend | 向量指令退休脉冲（按指令，不按元素）；`fdsu_busy | vec_busy` 合并计入 |
| 新增（待 PMU owner 分配） | FDSU 占用拍、`vec_elem_retired`、访存拆分、`fflags` 写 | `o_evt_pulse[63:0]`，见 §12；元素计数用 32-bit 饱和计数器，与 `minstret` 区分 |

## 10 验证钩子（unit TB）

| ID | 用例 | 判据 |
|---|---|---|
| TB-FP-01 | FMA 随机 20k vs 参考模型（sNaN/qNaN/±0/±∞/subnormal） | 位精确 + `fflags` 精确 |
| TB-FP-02 | 5 舍入 × 5 标志定向矩阵 | 结果与 flags 逐条匹配 |
| TB-FP-03 | 最小 subnormal、最大有限、1 ulp 边界 | OF/UF/NX 精确 |
| TB-FP-04 | FDSU 商/余数逐拍自检、8–29 拍窗口 | `done` 唯一、余数符号正确 |
| TB-FP-05 | FMA 单次 vs 双次舍入差异用例 | 仅单次舍入结果通过 |
| TB-FP-06 | 非法 `rm`、`FS=00`、D 关闭 | cause 2、无副作用 |
| TB-FP-07 | FP 读口/FP store 同拍、flush 中断 FP 指令 | `fflags` 不被 flush 指令修改 |
| TB-FP-08 | I-10 请求旁带：5 个比较谓词（feq/flt/fle + 交换操作数的 fgt/fge）× 5 类操作数（lt/gt/eq/unordered/±0）、fcvt 的 5 种 `rm` × 4 种 `{宽,符号}`、FMA 4 个取负变体 × 5 种 `rm`、Zfh 次正规/中点（`verification/tb/unit/fpu/gen_vectors.py` 的 I-10 定向块，**4152** checks） | 结果与 `fflags` 逐条匹配：`cmp_sel`/`int_signed`/`int_w`/`neg_prod`/`neg_add` 任一位接错即失败 |
| TB-FP-09 | 旁带来源（`tb_fp_req_sideband`）：`dec32` 对每个 FP 家族的字段取值、非法编码复位、IQ FP side-band 打包/还原位序、`src_preg[2]` 经队列表项往返、三处位宽同源 + RVC FP load/store 的源域（c.fld/c.fsd，**635** checks） | 字段值与打点位序逐位相等 |
| TB-FP-10 | flush 取消（`tb_fpu_top.t_flush_kill`）：flush 点老的 FMA 保留、年轻 FMA+FDIV 取消、FDSU 在自然完成拍释放、flush 后新发射项照常写回 | 被取消项 0 条写回；新项数据/fflags 正确 |
| TB-FP-11 | RVC FP 类型（`tb_decode` 结构检查 + `gen_fp.py --case rvc-fp`）：c.fld/c.fsd 的 `is_fp`/`mem_size`/`dst_arch` 与 core 级回读 | `is_fp=1`、位型逐条相等 |
| TB-V-01 | `vsetvl*` 全 AVL×VLMAX 组合、`vill` 负向 | `vl/vtype` 与 ISS 一致 |
| TB-V-02 | LMUL 1/2/4/8 × SEW 8/16/32/64 的 ALU/乘/置换/归约 | 每元素位精确 |
| TB-V-03 | load 第 k 元素错后重入；运算类 `vstart≠0` | `vstart=k`、结果一致 |
| TB-V-04 | unit-stride/strided/segment/indexed 跨行、跨页、非对齐 | 地址序列与数据一致 |
| TB-V-05 | `vl<VLMAX`、`vm=0`、`vta/vma` 组合 | 未写元素保持旧值 |
| TB-V-06 | 向量 store 退休后排空、与标量 load 顺序 | 无投机写可见 |
| TB-V-07 | SVA：`vu_wb` tag 不重复、`vstart<=vl`、`vill` 时不执行、`fdsu_busy` 互斥 | 仿真与 lint 同源 |

## 11 未决项

| ID | 问题 | 处置 |
|---|---|---|
| U-1 | 手册只给 S/H 除开方延时，D 表缺失（PDF p47–p49） | 取 16–20，实测回填 |
| U-2 | 手册 §8.4 称向量 load 异常丢弃数据并 `vstart=0` | 暂按 RVV（`vstart=k`），待用户裁定 |
| U-3 | 手册称向量 store 不产生异常 | 仍报 store 页错（cause 15），否则 MMU 失效 |
| U-4 | OpenPif 支持分数 LMUL 与 FP16/BF16 | M4 只做 LMUL 1–8、FP32/64；`ENABLE_ZVFH` 后评估 |
| U-5 | OpenPif 两条向量流水 | 本设计单 128-bit 流水，峰值算力低于手册 256 GFLOPs(FP16) |
| U-6 | VR 不重命名导致长依赖串行 | busy 记分板 + 乱序标量掩盖；实测 IPC 后再定 |

## 12 接口变更请求

1. `uop_t` 新增 `vec_ctl_t`：`vm`(1)、`lmul`(3)、`sew`(3)、`nf`(3)、`mop`(2)、`vill`(1)、`vstart`(8)。
2. `ROB` 项新增 `fflags[4:0]`（本指令产生的标志）、`vec_ctl` 快照、`is_vec`；`W1` 按序 OR 进 `fcsr.fflags`。
3. 澄清 `dst_preg[2:0]` 中「fflags」不是重命名目的：FP 指令只用 1 项，标志随 payload 退休。
4. `PRF_FP_ENTRIES` 由 128 改为 **160**（128 在飞 + 32 架构），4R2W；向量寄存器**不复用**该阵列，
   另有 VR 32×128（§5.2），`architecture.md` §4「V 扩展时 128×128-bit 复用」一句需删除。
5. 新增参数 `ENABLE_RVV`、`VLEN`、`ELEN`、`VEC_LMUL_MAX`、`VEC_VREG`、`FDSU_ITERS_S/D`；
   `ENABLE_RVV=0` 时 `misa.V=0`、向量 CSR 读 0/非法。
6. `ISSUE_PORTS=6` 不新增向量端口（向量复用 `FPU/FMA`）；若要 2 条向量流水需提到 7 并加 VEC 端口（U-5）。
7. PMU 事件号分配：FDSU 占用、向量元素退休、访存拆分、`fflags` 写（≥0x2B 目前未定义）。
8. **`openpif_fpu_top` 新增 `flush_i` + `flush_tag_i[ROB_W-1:0]`（I-68）**：`interface.md`
   的 `openpif_fpu_top` 端口表没有 flush 口，而 FPU 必须按 tag 取消在飞项。`core_top`
   把已有的 `flush_valid`/`flush_tag`（`flush_ctrl` 广播）接上，不新增广播源；
   `flush_tag_i` 宽度 = `ROB_W`，语义与 `wb8_flush_mask` 的判龄一致（只杀严格年轻项）。
   见 §3.5 与本次交付的 `interface.md` diff（Delta: 端口 +2，语义 1 段）。
9. **`openpif_fpu_top` 新增 `fmt_bf16_i`（I-109 切片 A，带默认值 `1'b0`）**：`FXCR`（0x800）
   **bit31 = BP16** 选中 16 bit 的 bfloat16 解释（D-MAS-BE-23 / A-145）。`core_top` 把
   `u_csr` 新增的 `o_fxcr_bp16`（= `fxcr_q[31]`）接到本端口；端口默认值保证接线前 FPU 等价于
   "bf16 关"（Verilator 的 PINMISSING 只告警，而 VCS 悬空为 Z 会让 `fp_efmt` 的三目出 X）。
   ⚠ 该位必须在 **FP uop 派遣拍**可见 ⇒ `csrw fxcr` 需走 IQ 的 `serializing` 门控。见 §3.6。
