---
title: "RVV 1.0 向量单元微架构（P1 配置层）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-12-02"
updated: "2026-12-02"
audience: both
direction: output
tags: [microarch, rvv, vector, vsetvl, vtype]
section_meta: []
---

# RVV 1.0 向量单元微架构 —— P1（配置层）

## 快速导航

| 想知道 | 看 |
|---|---|
| VLEN/ELEN/LMUL 定案 | §1 |
| P1 交付了什么（vset 族/CSR/misa.V/非法口径） | §2 |
| 与旧草案的差异与依据 | §3 |
| P1 证据（TB/lint 数值） | §4 |
| P2/P3/P4 要谁改什么（VR 堆、uop、执行槽、CSR 接入） | 附录 A |

> 上位：`fpu_vector.md` §5 是向量单元的**总纲**（数据通路/lane/访存）。本文件只写
> **P1 切片**（vset 族 + 向量 CSR + 参数定案）与 **P2/P3/P4 的接口需求**（附录 A），
> 落地代码 = `rtl/vector/openpif_vec_defs_pkg.sv` + `rtl/vector/openpif_vec_ctrl.sv`，
> 单元证据 = `verification/tb/unit/vector/`（218 checks）+ `verification/tb/unit/decode` 的 RVV 组。

## 1 参数定案

| 参数 | 值 | 出处 / 依据 |
|---|---|---|
| `VLEN` | **128 bit** | `params_pkg::VLEN`；`spec/ip/csr.md:72`（VR = 32 × 128 bit，R3S1 §4.5/§19.3.3.7） |
| `ELEN` | **64 bit** | `params_pkg::ELEN`；`spec/ip/csr.md:72`（元素位宽 8/16/32/64） |
| `SEW` | 8 / 16 / 32 / 64（`vsew` = 000/001/010/011） | RVV 1.0 §6.2；其他值 → `vill` |
| `LMUL` | **1/8 … 8 全量**（`vlmul` = 000/001/010/011 = m1/m2/m4/m8；101/110/111 = mf8/mf4/mf2；100 保留） | ratified 编码；分数 LMUL 是 as-built 行为（`spec/ip/isa.md §2.6.1` 第 4 条：分数 LMUL 只在 `VLMAX==0` 时 `vill`） |
| `vlenb` | 16 B（`VLEN/8`） | `spec/ip/csr.md:305` |
| `vl` 宽度 | 8 bit（0…128） | `VLMAX` 上界 = `(VLEN/8)×8 = 128` |
| `vstart` 宽度 | 7 bit（0…127） | `spec/ip/csr.md:305`（低 7 位有效） |
| `VEC_VREG` / `VEC_LMUL_MAX` | 32 / 8 | `params_pkg`（P2 起使用） |

`VLMAX = VLEN/SEW × LMUL`（正 LMUL 左移、分数右移）。边界值：`e8,m8=128`、`e32,m1=4`、
`e64,m1=2`、`e64,m8=16`、`e8,mf8=2`、`e32,mf8=0`、`e64,mf4=0`（后两者 ⇒ `vill`）。

> **[INFERRED]** 手册第 8 章（RVV 实现约束）尚未抽取，`VLEN=128/ELEN=64` 取自
> `spec/ip/csr.md`（R3S1 §4.5/§19.3.3.7 的 VR 描述）与 as-built 老核口径，非第 8 章正文。

## 2 P1 交付面（"能识别、能正确报错"）

| 项 | 行为 | 代码 |
|---|---|---|
| `vsetvli/vsetvl/vsetivli` 识别 | opcode `0x57` funct3=111 的三种形态精确切分；**识别与合法性解耦**（非法指令也保留族标记） | `decode_pkg::dec_vset_kind`（细类现算）→ `dec_info_t.is_vset` → `uop_t.is_vset` |
| 其余向量编码 | `0x57` 全部 + `0x07/0x27` 的 funct3 ∈ {000,101,110,111} ⇒ 判**非法**（cause 2、`mtval`=原始编码、无副作用），不静默 | `decode_pkg::dec_vec_space` + `dec32` 的 OP-V 分支 |
| vset 语义 | vtype 解析（保留位/vsew/vlmul/VLMAX）、`§6.3` vl 三条规则、`rs1=x0 ⇒ AVL=VLMAX`、`rd=x0 ⇒ 不写 GPR 但仍更新状态`、`vstart` 清零 | `openpif_vec_ctrl` + `openpif_vec_defs_pkg` |
| `vill` | 非法 vtype ⇒ `vill=1`、`vl=0`、vtype 其余位读 0，**不陷入**（RVV 1.0 §6.4，与 golden ISS 同口径） | 同上 |
| 向量 CSR | `vstart(0x008)/vxsat(0x009)/vxrm(0x00A)/vcsr(0x00F)` RW；`vl(0xC20)/vtype(0xC21)/vlenb(0xC22)` RO（写 ⇒ cause 2） | `openpif_vec_ctrl` 的 CSR 读/写口 |
| `misa.V` | **bit21 = `ENABLE_RVV`**；P1 期间 `ENABLE_RVV=0` ⇒ **misa.V=0**（P2 数据通路落地后才置 1） | `params_pkg::MISA = MISA_BASE | (ENABLE_RVV ? bit21 : 0)` |

### 2.1 状态与 CSR 视图

| 状态 | 复位 | 读视图 | 写语义 |
|---|---|---|---|
| `vtype` | 0（e8,m1、不置 vill） | 64 bit：`bit63=vill`、`bit7:6=vma/vta`、`bit5:3=vsew`、`bit2:0=vlmul`、其余读 0 | 只读（`vset*` 写） |
| `vl` | 0 | 零扩展 | 只读 |
| `vstart` | 0 | 低 7 位 | RW，写按 7 bit 截断 |
| `vxsat` | 0 | bit0 | RW，只留 bit0 |
| `vxrm` | 0 | bit1:0 | RW，只留 2 bit |
| `vcsr` | 0 | `{vxrm[2:1], vxsat[0]}` | RW，写回拆到 `vxrm/vxsat`（同一份状态） |
| `vlenb` | — | 16 | 只读 |

### 2.2 时序与契约

- CSR 写口 `i_csr_wdata` 宽度 = **7 bit**（`VEC_VSTART_W`，架构有效位）；上游截断即可，
  高位写值按 WARL 丢弃（RVV 1.0 §11）。

- `openpif_vec_ctrl` 的配置口**同拍出结果**（`o_set_rd` = 新 vl），状态在上升沿落库；
  `o_set_ready` 恒 1。上游 MUST 只在**非投机、不可回滚**的指令上拉 `i_set_valid`
  （与 CSR 写同款串行化点）。
- `o_state_dirty` 在该拍拉高 ⇒ `mstatus.VS` 合成脏位（接线见附录 A-4）。
- **`vxsat` 的置位在提交拍折入，不在完成拍**（与 `fflags` 同构）：数据类向量指令的
  饱和事件在 `core_top` 挂成 pending（tag），只有该项**提交**的那一拍才给
  `openpif_vec_ctrl.i_vxsat_set`；项被 flush/出窗时 pending 丢弃。理由：`vxsat` 是
  sticky（只能由 CSR 写清零），拿完成广播当置位源会让被 squash 的项永久污染架构状态。
  同拍并存 `csrw vxsat/vcsr` 时按组内程序序合并（CSR 写是串行项 ⇒ 恒更年轻 ⇒ 写值覆盖），
  由 `i_vxsat_set_last` 表达。
- 译码侧：`ENABLE_RVV=0`（当前）+ `VEC_EXEC_READY=0` ⇒ vset 族**判非法**，`is_vset=1` 只作族标记。
  原因：`FU_VEC` 尚无执行槽，若判合法，uop 会落进 `IQ_P_MEM` 而不完成（ROB 挂死）。
  接线完成后把 `VEC_EXEC_READY` 置 1 ⇒ vset 族即合法（`fu=FU_VEC`、`serializing=1`）。

## 3 与既有规格的差异（已收敛）

| # | 差异 | 采用 | 依据 |
|---|---|---|---|
| D-RVV-01 | `fpu_vector.md §5.1` 草案写 `vlmul∈{100..111} ⇒ vill`（不做分数 LMUL） | **支持分数 LMUL**（100 保留、101/110/111 = mf8/mf4/mf2） | ratified 编码 + `spec/ip/isa.md §2.6.1` 第 4 条 + golden `models/iss/internal/cpu/vstate.go::ParseVType`；m5_rvv 的 `e8,mf8 ⇒ vl=2` 用例 |
| D-RVV-02 | 手册 `csr.md:243` 写「VSEW 非法 ⇒ 执行矢量指令产生非法指令异常」 | **vset* 只置 `vill`、不陷入**；随后的向量指令因 `vill` 报 cause 2 | RVV 1.0 §6.2/§6.4；golden `exec_rvv_vset.go` 与 `exec_rvv_vset_test.go::TestVecSetVill`（不取异常） |
| D-RVV-03 | `misa.V` 何时置 1 | **P1 期间 `ENABLE_RVV=0` ⇒ `misa.V=0`**；只有 P2 数据通路（VR 堆 + 整型 ALU/访存）落地后才置 1 | RVV 1.0 §2/§4：声明 V 就必须执行全部 V 指令；「`misa.V=1` 而只有 vset 可执行、其余 trap」= 违反 V spec（Main 2026-12-02 裁决，`ccde23fab`）。golden ISS 的 misa 含 V 是 ISS 侧口径，不代表 RTL 可声明 |

回滚条件：若第 8 章抽取结果与 D-RVV-01/02 冲突，改 `VEC_LMUL_FRAC`/`vec_vtype_parse`
并以第 8 章正文为准（单元 TB 的 SEW×LMUL 表随之更新）。

## 4 证据

| 项 | 结果 |
|---|---|
| `verification/tb/unit/vector/run.sh` | `PASS tb_vec_ctrl [checks=218 PASS=218 FAIL=0]`（SEW×LMUL 28 组、vl 三规则 13 例、vill 7 例、CSR 全 7 条 + 写只读、vstart 截断/清零、`o_state_dirty`） |
| `verification/tb/unit/decode/run.sh` | `PASS 249203, FAIL 0`（新增 RVV 组：3 条 vset 识别 + 3 条未实现向量 + 3 条向量访存/flw 归属） |
| `verification/tb/unit/csr/run.sh tb_csr` | `PASS 935, FAIL 0`（`misa.V === ENABLE_RVV` 断言，参数化） |
| `utils/rtl_lint.sh` | 269 files / 0 error / **51 warning**（与基线同数，`rtl/vector/` 零新增） |
| `utils/run_vendor_tb.sh --local` | **19/0/0**（Verilator；VCS 双档待合并树按编排跑） |

## 附录 A P2/P3/P4 接口需求（1 页）

### A-1 向量寄存器堆（P2，`rtl/vector/openpif_vregfile.sv`）
- 32 × `VLEN`=128 的物理阵列；**不重命名**（`fpu_vector.md §5.2`：LMUL 组目的无法用
  `dst_preg[2:0]` 表达）。
- 读口：`vs1/vs2/vs3`（3 × 128）+ 掩码 `v0`；写口：结果 + 掩码结果（2 × 128）。
  端口 MUST 按 `vreg[4:0]` 索引，LMUL 组内连续寄存器由**访问器**按 `vtype.vlmul` 展开
  （`idx_next = (idx+1) % 32`，组对齐检查由执行侧做）。
- `mstatus.VS`：复位 0（Off）；首次写 VR 或 `vset*` 后由 `openpif_vec_ctrl.o_state_dirty`
  + VR 写脉冲置 **Dirty(11)**（`spec/ip/csr.md:305`：VS=Off **不**门控向量指令，A-202）。

### A-2 uop 表示（rename/issue，需 `rename`/`issue` owner 配合）
- `uop_t` 已有 `is_vset`（P1 加）、`is_vec`（dispatch 的 RVV 门控位）、`vec_ctl`
  （`{vm,lmul,sew,nf,mop,vill,vstart}`）。P2 需要：
  1. `int_part`/`fp_part` 之外增加 **`IQ_P_VEC`** 分区（或复用 `IQ_P_MEM` 的向量槽），
     使 `fu=FU_VEC` 有消费者；
  2. `vec_ctl.sew/lmul` 由**执行槽**在发射拍从 `openpif_vec_ctrl` 的状态快照填入
     （译码期只知道 `vm/nf/mop`，SEW/LMUL 来自 CSR）；
  3. `vstart` 只在 `fu=FU_VEC` 的 uop 上由执行槽填快照，其余恒 0。
- **dispatch 的 `is_vec` 门控**（`openpif_dispatch.sv:307/351`）当前把 `is_vec=1` 的
  lane 判违例（整组停发）。P2 接线时 MUST 改成「按 `IQ_P_VEC` 余量判违例」，否则向量
  指令永远派发不出去。

### A-3 执行槽（P3，`exec` owner）
- `openpif_vec_ctrl` 的配置口接在**阻塞执行槽**上（与 `FU_CSR` 同边界）：`i_set_valid` /
  `i_set_vtype`（`dec_vtypei(uop.inst, kind)` 或 `GPR[rs2]`）/ `i_set_avl`（`GPR[rs1]`，
  IVLI 用 `uop.imm`）/ `i_set_avl_vlmax`（`rs1==x0`）/ `i_set_rd_x0`；
  输出 `o_set_rd` 走整数写回，`o_set_wr_rd=0` 时丢弃。
- 非配置类向量指令在发射前 MUST 检查 `o_vill`：`vill=1` ⇒ cause 2、`mtval`=编码
  （`spec/ip/csr.md:243` 的口径，等价于 golden 的 `vecBegin` 校验）。

### A-4 CSR 文件接入（`rtl/csr` owner，P1 已备好端口）
- 地址集合命中 ⇒ `o_csr_hit=1`；`o_csr_ro=1` 的写 MUST 并入 `illegal`（cause 2）。
  接法（最小改动）：`f_csr_exists()` 加 `|| vec_csr_hit`；`rdata_c` 的 `case` 加
  `default: if (vec_csr_hit) rdata_c = vec_csr_rdata;`；提交写口把 `i_commit_addr /
  i_commit_wdata` 接 `openpif_vec_ctrl` 的 CSR 写口（wdata 用 CSR 文件已合并的
  `wdata_eff`，**只接低 7 位**：向量 CSR 的架构有效位 = vstart 7 / vxrm 2 / vxsat 1 /
  vcsr 3，高位是 WARL 丢弃位；端口就按 7 bit 定义，避免未用端口位），
  `o_csr_wr_illegal` 并入 `illegal`。
- `mstatus.VS`：取 `openpif_vec_ctrl.o_state_dirty` 与 VR 写脉冲的或，置 2'b11；
  **不**用 VS 门控向量指令（A-202）。

### A-5b 已知限制（P2b 2a 交付时的边界，2026-12-02）

> 原则：**宁可窄也不假绿**——未验证的能力一律在此列明，不写成"已支持"。

| 能力 | 当前状态 | 下一步 |
|---|---|---|
| 比较类（`vmseq/vmslt/…`）的掩码写回 | 只写 `v0` 的 **bit0 字节**（≤8 元素/片）；`e8` 一片 16 元素需要 2 字节 | 2b 扩到 `ceil(elems/8)` 字节并补 TB（我试扩过但用例未过，已回退，不保留未验证代码） |
| 乘/除/取余、归约、置换、浮点、加宽/窄化 | **未实现** | P2b/P3/P4（见 §2 分档） |
| 向量访存（unit-stride/strided/indexed/segment） | **未实现**；`vstart≠0` 的续算语义只在 store 侧有意义 | P3（需 LSU 例外） |
| 在飞指令数 | 向量执行核**单条在飞**（`o_req_ready` 只在 idle 为 1） | P2b 接第 9 口后仍保持 1 条 |
| 元素级异常（`vstart=k` 重入） | 未实现（`vec_top` 无异常端口） | P3 与访存一起做 |
| 分数 LMUL | `vec_top` 按整数 LMUL 切片；分数 LMUL 的合法性由 `vec_ctrl`/decode 判（`VLMAX==0` 才 vill） | 若启用分数 LMUL，切片器需按 `den` 折半（未做） |

### A-6 P2a 已落地契约（2026-12-02，`exp/rvv-p2a` `54d3e2048`）

A-1/A-2 的**具体决策与落码**（A-1 的“3R+1R 掩码 + 2W”在本阶段收敛为 **4R1W + 字节掩码**，
第二写口留到 P3 的掩码写/多写回再开）：

| 项 | 定案 | 落点 |
|---|---|---|
| VR 阵列 | 32×128 FF、**4R1W**、**字节掩码写**（16 bit）、**无复位**（RVV 复位后向量状态不可用，4 096 FF 不挂复位）；LMUL 组读由**消费方逐片**发起，阵列内不做第二份 LMUL 解码 | `rtl/vector/openpif_vregfile.sv` |
| 写后读 | **发射级**拦（向量 IQ 出队判据），不是 E1：`!busy[vs1] && !busy[vs2] && !busy[vd]`（LMUL>1 按整组） | `openpif_vreg_scoreboard.sv` |
| busy 时序 | **发射(grant)置位 → VR 写回清除**（不是退休拍）；与 ROB 回收**解耦**（退休只做 `minstret`/异常/`VS`） | 同上 |
| flush | 只清**年轻** set，`keep_mask` 保住 ROB-head 那条仍存活的在飞写（漏掉 ⇒ 读者读到旧值） | 同上 |
| rename 侧（`FtqLedger` 确认） | `alloc_int/alloc_int2/alloc_fp` **三处**同层并 `!is_vec`；`dst_int/fp/int2_en` 同；`dst_preg[0]/[1]=0`、**`old_preg[0]/[1]=0`**（否则 free 未分配 preg ⇒ 双写者，`I-635` 同型）、`dst_arch[1]=0` | `rtl/rename/**`（owner 落） |
| SQ | **向量 store 占 1 个 SQ 项**（bulk 描述符，同一 `sq_avail_vec`，`sq_idx` 随向量 IQ 下发）⇒ F1 的 `pop_n = disp_fire && is_store` **自然计入、不得排除** | `rtl/rename/**` |
| 时序 | 对 rename 437 / bpu 330 / st_fwd 290 **0 级**；VR 读出**先寄存一级再进 ALU**（R→R→ALU，+1 拍启动），故 32:1 mux 不进 issue 关键锥（IQ 只用 `busy[32]` 的 1 bit） | —— |

证据：`verification/tb/unit/vector/tb_vreg.sv` **136 checks PASS**、`tb_vec_ctrl` **218 PASS**（既有未回归）、
`utils/rtl_lint.sh` **271 文件 / 0 error / 51 warning**（= 基线）。

> **P1 执行槽的口径**：`vec_ctrl` 的配置口（`i_set_*`）在 **P3 阻塞槽**上驱动（A-3），
> 由 `fu=FU_VEC && is_vset` 进入；`VEC_EXEC_READY=1` 前 decode 判非法（现状）。

### A-5 验证钩子（P2+）
- `vstart` 续算、逐元素 fault（cause 13/15）、`vill ⇒ cause 2`（mtval=编码）、
  `rd=x0` 不写回、CSR 只读写非法 —— 本文件 §4 的 P1 用例已覆盖配置面，
  P2 只需在 core 级复跑 `verification/testcases/legacy/directed/m5_rvv*`。
