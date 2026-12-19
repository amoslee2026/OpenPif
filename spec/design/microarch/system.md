---
title: "OpenPif（原 OPENPIF）系统与特权微架构（system）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [microarch, csr, trap, pmp, pmu, debug, wfi, privilege]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---

# 系统与特权微架构（system）

把 `architecture.md` §5 的 `CSR / Trap / PMP / PMU / Debug` block 展开到可实现粒度。页码为 R3S1 用户手册 PDF 页序（印刷页 = PDF 页 − 27）。

## 快速导航

| 我需要… | 章节 |
|---|---|
| block 边界、模块/文件/端口 | §1–§2 |
| CSR 分组、`mstatus`/`misa`/`mxstatus`/`mhint`/`mcor`、计数器授权 | §3 |
| CSR 访问时序、非法条件、串行化分级 | §4 |
| trap 进入/退出、委托、`mtval`、中断、WFI | §5–§6 |
| PMP/ePMP、PMU 事件与溢出、调试 | §7–§9 |
| 复位、功耗钩子、冒险、TB、未决项 | §10–§13 |

## 1 范围与边界

| 在范围内（本文件） | 不在范围内（归属） |
|---|---|
| CSR 文件/译码/WARL、trap 进入退出、中断采样与 WFI | `satp` 翻译与 page walk（`memory.md`）；各单元内部异常检测 |
| PMP 16 项三端口检查、PMU 计数与事件汇聚 | CLINT/PLIC 本体（SoC，§10.1 p113、§10.2 p119） |
| 调试 hart 侧 halt/abstract/ITR/trigger/step | JTAG TAP 与 DM 寄存器堆（`rtl/dm`、`rtl/dtm`） |
| 向量 CSR 的地址与权限 | `vstart/vl/vtype` 语义（`fpvec.md`） |

固定参数：`RETIRE_W=4`、`PMP_ENTRIES=16`、`PMU_COUNTERS=8`（`mhpmcounter3..10`，见 §3/§8）、`N_TRIG=4`、`PA_W=40`、`MXL=2`（RV64，`misa[63:62]`）。CSR 副作用一律在 `W1` 退休边界生效（`architecture.md` D-12）。

## 2 模块分解

| 模块 | 文件 | 职责 |
|---|---|---|
| `openpif_csr_pkg` | `rtl/common/openpif_csr_pkg.sv` | CSR 地址、位域、cause、事件号 localparam（~180 行） |
| `openpif_csr` | `rtl/csr/openpif_csr.sv` | CSR 存储、译码、WARL、读写端口（~700 行） |
| `openpif_trap` | `rtl/csr/openpif_trap.sv` | 异常/中断仲裁、`mepc/mcause/mtval`、委托、xret（~320 行） |
| `openpif_intc` | `rtl/csr/openpif_intc.sv` | `mip/mie` 合并、优先级、WFI、`stimecmp` 比较（~220 行） |
| `openpif_pmp` | `rtl/csr/openpif_pmp.sv` | 16 项配置、三端口匹配、ePMP（~380 行） |
| `openpif_pmu` | `rtl/csr/openpif_pmu.sv` | 8 个 HPM（`PMU_COUNTERS=8`，n=3…10）+ `mcycle`/`minstret`、溢出（~300 行） |
| `openpif_trigger` | `rtl/csr/openpif_trigger.sv` | 4 个 `mcontrol`、匹配与动作（~260 行） |
| `openpif_dbg_hart` | `rtl/csr/openpif_dbg_hart.sv` | halt FSM、`dcsr/dpc`、abstract/ITR 注入（~340 行） |

主要端口（`interface.md` §1：`<block>_<name>_<i/o>`、`*_q` 寄存、`*_comb` 组合）：

| 模块 | 端口 | 方向/宽 | 说明 |
|---|---|---|---|
| csr | `commit_csr_valid/addr/op/wdata`、`commit_rd_is_x0`、`commit_prv` | in / 1·12·2·64·1·2 | `W1` 退休槽；`op: 00=rw 01=rs 10=rc` |
| csr | `csr_rdata`、`csr_illegal`、`squash_younger`、`csr_state_o` | out / 64·1·1·结构体 | 读值、非法、flush 回滚、`mstatus/satp/mxstatus/mhint` 消费面 |
| trap | `exc_valid`/`exc_cause`/`exc_tval`、`irq_valid`/`irq_code` | in | 4 条退休槽异常（每槽最老）+ 已仲裁中断 |
| trap | `trap_taken`/`trap_vector`/`trap_priv`/`trap_flush`、`xret_redirect`/`xret_pc` | out | 入口、全局 flush、`mret/sret/dret` 目标 |
| intc | `sw_irq_m/s`、`ext_irq_m/s`、`mtip`、`mtime`、`lcofi`、`ecc_irq`；`mip`/`irq_to_s` | in·out | 中断源与合并结果（§6） |
| pmp | `if_pa/req`（`F2`）、`ld_pa/req/size`、`st_pa/req/size`（`E2`）；`deny_if/ld/st` | in·out | 有效特权 = `MPRV ? MPP : PRV`；拒绝同拍有效 |
| pmu | `evt_pulse[63:0]`、`retire_valid`/`retire_num`；`lcofi` | in·out | `bit[n]`=事件号 n 单拍发生；溢出脉冲。0x38..0x3E 为前端 FE 事件流（`pmu_fe_evt_{valid,id}`，`frontend.md` §11）扩展位 |
| dbg | `haltreq`/`resumereq`/`async_req`、`abstract_*`、`itr_valid/itr_inst` | in | DM 侧控制与注入 |
| dbg | `halted`/`dpc`/`dcsr`/`haltcause`、`dbg_instr_valid`/`dbg_instr`/`dbg_pc` | out | 状态回读与 `F1` 注入流 |

## 3 CSR 组织

| 组 | 数量 | 地址 | 说明 | 出处 |
|---|---|---|---|---|
| M 信息+异常（配置/处理） | 14+5 | 0xF11–0xF15、0x300–0x306、0x30A、0x340–0x344、0x747 | `mstatus/misa/medeleg/mideleg/mie/mtvec/mcounteren/menvcfg/mseccfg`、`mscratch/mepc/mcause/mtval/mip` | 表 4.3 p63–64 |
| M PMP | 18 | 0x3A0/0x3A2、0x3B0–0x3BF | 16 项；`0x3A4–0x3AE` 与奇地址 `0x3A1/0x3A3…` 不实现 | 表 6.7 p84–85 |
| M 计数器（+配置） | 10+9 | 0xB00、0xB02、0xB03–0xB0A；0x320、0x323–0x32A | 计数器 = `mcycle`+`minstret`+`mhpmcounter3..10` = 1+1+`PMU_COUNTERS`(8) = 10；配置 = `mcountinhibit`+`mhpmevent3..10` = 1+8 = 9；`mhpmcounter11..31` 不存在 | §15.1 p159、表 15.10 p169、表 15.2 p161 |
| 调试/追踪 + XThead M | 9+34 | 0x7A0–0x7A8、0x7B0–0x7B3；0x7C0–0x7C9、0x7D2–0x7D9、0x7E0–0x7E1、0x7F0–0x7F7、0x7FB–0x7FC、0xFC0–0xFC3、0xFE0–0xFE3 | 触发器组、`dcsr/dpc/dscratch0..1`；`mxstatus/mhcr/mcor/mhint/mcounterwen/mhpmevent0,2` | 表 4.3 p64、表 4.6 p66–67、§19.1.8–9 p378–383 |
| S 标准 + 扩展 | 15+17 | 0x100–0x180、0x14D、0x5A8、0xDA0；0x5C0–0x5CD、0x5D0–0x5D2、0x5E0、0x5E2、0x5E3–0x5EA | `satp/stimecmp/scountovf`；`shpmcounter3..10`（0x5E3–0x5EA = `0x5E0+n`，n=3…10）与 M 视图同源 | 表 4.4 p64–65、表 4.7 p67–68 |
| U | 15 | 0x001–0x003、0xC00–0xC0A、0x800 | 3（`fflags/frm/fcsr`）+ 3（`cycle/time/instret`）+ 8（`hpmcounter3..10`，`PMU_COUNTERS=8`）+ 1（`fxcr`）= 15 | 表 4.5 p65–66、表 4.8 p68 |

实现集规则：地址在集内而位未建模 → 哑寄存器（读 0/读回写入值、写忽略、不陷入）；地址不在集内 → 读写都投 `cause=2`、`mtval`=指令码（依据 Priv Zicsr；手册无总则，`[INFERENCE]`，见 O-6）。`mrmr`(0x7C6) 例外：读 0、写无效、不陷入（§19.4.1.7 p403）。

`mstatus` 常驻字段（§19.1.2.1 p366–368，括号内为复位值）：`SIE`(1,0) `MIE`(3,0) `SPIE`(5,0) `MPIE`(7,0) `SPP`(8,1) `MPP`(12:11,11；写 `10` WARL→`11`) `FS`(14:13,0) `XS`(恒 0) `MPRV`(17,0) `SUM`(18,0) `MXR`(19,0) `TVM`(20,0) `TW`(21,0) `TSR`(22,0) `VS`(10:9,恒 0) `UXL/SXL`(恒 `10`) `SD`(63,派生 `FS==11||VS==11`)。`sstatus`(0x100) 为其子集映射，M-only 位在 S 视图读 0 写无效（§19.2.1.1 p383）。

`misa` 只读常量、写无效不报错（§19.1.2.2 p368），取值 = `openpif_params_pkg.sv` 的 `MISA`：
`0x8000_0000_0014_112f` = `0x8000_0000_0000_0000`(`MXL=2`) + `0x0000_0000_0014_0000`(bit18 `S` = 0x4_0000、bit20 `U` = 0x10_0000)
+ `0x0000_0000_0000_112f`(bit0 `A`、bit1 `B`、bit2 `C`、bit3 `D`、bit5 `F`、bit8 `I` = 0x100、bit12 `M` = 0x1000)。
逐位里程碑：`I`(8) = M1；`A`(0)/`C`(2)/`D`(3)/`F`(5)/`M`(12)/`S`(18)/`U`(20) = M2；`B`(1) 在 M2 且仅在
`Zba+Zbb+Zbc+Zbs` 全部交付后置 1（`architecture.md` §2.2；`Zb*` 不单列 `misa` 位，`Zicond/Zicbom/Zicboz` 同样不占
`misa` 位，靠 `mxstatus` 译码使能）；`H`(7) = M3、`V`(21) = M4（`ENABLE_RVV=0` 期间为 0）、`X`(23) = M4（XThead
子集未交付前为 0）——三者在本阶段恒 0，故 `misa` 不声明任何门控特性。译码使能靠 `mxstatus` 而非 `misa`。

| CSR | 关键位 | 语义与消费方 | 出处 |
|---|---|---|---|
| `mxstatus` 0x7C0 | `PM`(31:30) | 当前特权镜像 → `intc`/`pmp` | p395 |
| | `COPINSTEE`(24)/`CUSTISAEE`(22)/`ZKTE`(23) | 前两者互斥、同置 1 保持原值 → decode；`ZKTE` 恒 1 | p394 |
| | `INSDE`(19)/`CLINTEE`(17)/`UCME`(16)/`MM`(15) | I-miss 不 snoop D / CLINT S 中断使能 / U 态 cache 指令 / 非对齐使能 | p393–394 |
| | `PMDM·PMDS·PMDU`(13/11/10)、`SPCE`(9)、`OFINT`(8) | 分态停计数 / L2 partition / cycle·instret 溢出中断 | p393 |
| `mhint` 0x7C5 | `IPLD`/`DPLD`/`L2PLD`、`*_DIS`、`IWPE`/`LPE`/`AMR`/`AMR2`/`SRE`/`ECC`(19) | 预取与行数、路预测、循环加速、写分配、单退休、ECC | 图 19.33 p401–402 |
| `mcor` 0x7C2 | `CACHESEL`(1:0)/`INV`/`CLR`/`BHT_INV`/`BTB_INV`/`IBP_INV` | cache 无效化与回写、BPU 三表无效化 | p396–397 |

复位：`mxstatus=0xC080_8000`（`PM=11`、`ZKTE=1`、`MM=1`）；`mhint=mcor=mhcr=0`（手册未给，`[INF]`）。计数器授权：`mcounteren`(0x306) 授权 S 访问（表 15.1 p160）、`scounteren`(0x106) 授权 U（p384）；`mcounterwen`(0x7C9) 授权 S 写，须与 `mcounteren` 同位同为 1（§15.3.4 p163）；`mcountinhibit`(0x320) `[0]=MCY [2]=MIR [10:3]=MHPM_3..MHPM_10`、bit1 与 `[31:11]` 保留读 0（`PMU_COUNTERS=8`，超出部分为 0）、复位 0`[INF]`（表 15.2 p161）；`scountinhibit`(0x5C8) 是同一存储的 S 视图，受 `mhpmcr.SCE`(62) 门控（§15.3.6 p164）。计数禁止不影响 `time`（CLINT mtime 只读映射，表 15.12 p170）。

## 4 CSR 访问时序与串行化

CSR uop 在 `R2` 进入 **CSRQ（深度 4，按序）**，仅 ROB head 项可发射（`issue_ok = csrq_head_valid && rob_head_is_csrq_head`），故发射时无更老未退休 CSR 写，`E1` 读值即最终值。

| 拍 | 动作 | 约束 |
|---|---|---|
| `E1` | 译码、合法性、读 mux、`csr_wakeup` | 组合 ≤14 FO4；依赖者最早 `E1+2` 取值 |
| `E2` | 读值随 uop 等退休 | 无副作用 |
| `W1` | 提交写、`csr_illegal` 判决、`rd` 经 WB 口写 PRF | 非法则不写 CSR，改投 `cause=2` |
| `W1+1` | flush 类：`squash_younger`+`trap_flush`+重取 | 16 拍级惩罚 |

`csrrw rd=x0` 抑制读。非法条件（`cause=2`，`mtval`=指令码）：特权不足（表 4.3–4.5 p63–66）、只读 CSR 被写（p365–366）、地址不在实现集（`[INFERENCE]`）、`TVM=1` 时 S 访 `satp`/`sfence`（p367–368）、`TW=1` 时 S 执行 `wfi`（p368）、`TSR=1` 时 S 执行 `sret`（p368）、计数器未授权（表 15.1 p160）、S 写计数器但 `mcounterwen` 同位为 0（p163）、`stimecmp` 无 `STCE`/`TM` 授权（p165）、触发器 `DEMODE=1` 时非 D 访问（p378–380）。

**判决时机（`E1` vs `W1`）**：`openpif_csr` 只有一个地址入口，`ex_sys` 的读查询必须用
`CSR_NOP` 探针（探针写入会在 `E1` 产生副作用）。探针因此能判"未实现地址 / 特权不足 /
TVM / 计数器读授权"，判不了依赖真实写操作的"只读 CSR 被写 / 计数器写授权"。后者
MUST 在 `E1` 由 `ex_sys` 用 ISA 通用规则补齐（`csr[11:10]==2'b11` ⇒ 只读，
priv spec §2.1），与本核 `f_csr_ro` 对已实现集合逐地址等价：

| 判据 | 判点 | 原因 |
|---|---|---|
| 未实现 / 特权 / TVM / 计数器读授权 | `E1`（`i_csr_hit`/`i_csr_illegal` 探针） | 探针可见 |
| 只读 CSR 被写（`csr[11:10]=11`） | `E1`（`ex_sys.ro_write_c`） | 探针 `wr_is_write=0` 看不到 |
| 计数器写授权 | `W1`（`wr_en` 门控，写被丢弃） | 依赖 `mcounteren` 真实写路径；当前 `i_mcounterwen=0` |
| 最终写值/写使能 | `W1`（`retire` 提交口，`CSR_RW`） | 精确提交点 |

只读写的判决**必须在 `E1`**：`W1` 才发现已经来不及——ROB 会把该 lane 当普通项提交，
非法指令的 `rd` 会进入架构映射（`am_rat`），trap 返回后读到错值。`E1` 判决走与译码期
非法指令相同的路径：`wb_pkt.exception` → ROB `exception_q` → 组形成在该 lane 截断，
不提交、`mepc` = 该指令 PC。`csr` 侧 `wr_en` 的 `illegal_c` 仍是第二道闸（同拍不落写）。

**只读访问不写 CSR**：`csrr rd, csr` / `csrrs rd, csr, x0` 的 `csr_write_o=0`，ROB 侧表
不分配写数据项，`retire` 因此**不发起写提交**（提交口固定 `CSR_RW`，若对只读访问发
提交会用未命中的 0 覆盖该 CSR——实测 `csrr t6,mepc` 把 mepc 清 0、`csrr t3,mstatus`
把 mstatus 清 0，随后 `mret` 跳到 0）。C2 类 CSR（`mstatus/sstatus/satp/menvcfg/
senvcfg/pmpcfg*`）的**访问**（读或写）仍触发强制重取：写要让新状态立刻生效，读则
保守地让后续取指基于"读过该 CSR 之后"的状态。非 C2 CSR（如 `mscratch`）的只读访问
既不写、也不重取。

### 4.1 例外通道（执行级 → ROB）

所有非译码期异常都经 `wb_pkt_t.exception/exc_cause/exc_tval` 在**完成拍**写进 ROB 的
`exception_q` 与全相联异常侧表，由 `W1` 的组形成截断 + `retire` 报 trap。来源：

| 来源 | 判点 | cause | mtval |
|---|---|---|---|
| 译码非法 | `dec_lane`（`exc_valid` 进 uop） | 2 | 指令码 |
| 未实现/特权 CSR、只读 CSR 写 | `ex_sys`（`E1`） | 2 | 指令码 |
| `ebreak` / `c.ebreak` | `ex_sys` | 3 | 该 PC |
| `ecall` | `ex_sys`（cause 按执行时特权级） | 8/9/11 | 0 |
| `mret/sret/wfi` 特权违例 | `ex_sys` | 2 | 指令码 |
| 分支/跳转非对齐 | `branch` | 0 | 目标 PC |
| load/store 故障 | LSU | 4/5/6/7/13/15 | 有效地址 |

`uop_t` 的 `is_wfi/is_ebreak/is_dret` 与 `fence_i/fence_tso` **不随 IQ 表项透传**
（`iq_entry_t` 203 b 与 `iq_sb_t` 50 b 都不含这些位），发射口重建的 uop 上恒 0。
`SYSTEM` 子类因此 MUST 用架构编码从 `uop.inst` 恢复（`openpif_exec_pkg::sys_is_*`，
与 dispatch 的 `dec_mret/dec_sret` 同法、同一口径）；`ecall` 由 `ex_sys` 的
`is_ecall_i` 送入。直接把 uop 位当判据会让 `ecall/ebreak` 静默 NOP、`wfi/dret` 被误当
`fence`（要求 LSU 排空）。

| 级 | 对象 | 动作 |
|---|---|---|
| C0 无串行 | 计数器、`mepc/mcause/mtval/mscratch/sscratch`、`dcsr` 读 | 提交即完成 |
| C1 提交点有序 | `mie/mip` 写、`mcounteren`、`mhpmcr`、`mhpmevent*` | 只影响之后的采样 |
| C2 flush 类 | `satp`、`pmpcfg*`、`pmpaddr*`、`mseccfg`、`mstatus`、`mxstatus`、`mhint`、`mcor`、`misa`（写无效仍保守） | 清 `W1` 之后 uop + `F1..M1`，从 `PC+4` 重取 |
| C3 排空 | `fence`、`fence.i`、`SYNC*`、`sfence.vma`、`mret/sret/dret` | fence queue 排空后提交 |

## 5 trap 进入与退出

`W1` 判定顺序：最老异常（同槽按 cause 小者）> 调试 halt 边界 > 已仲裁中断 > 正常退休（`minstret += retire_num`）。异常 `mepc` = 异常指令 PC（§5.2.1 p73）；中断 `mepc` = 下一条指令 PC（§5.3.2 p74）。

| 事件 | 可否委托 | 目标 | 出处 |
|---|---|---|---|
| 异常 1–9、12、13、15 | 可，`medeleg[cause]` | `sepc/scause/stval` | §19.1.2.3 p368 |
| 异常 3、11（M `ecall`） | 否 | M | §5.1 p72 |
| 中断 3/7/11（MSI/MTI/MEI） | 否，`mideleg` 位硬连 0 | M | §5.1 p72 |
| 中断 1/5/9、13（LCOFI）、16（L1D ECC） | 可，`mideleg[bit]` | `sip/sie/stvec` | §5.1 p72、§19.1.2.4 p369 |

`to_s = (cur_prv != M) && (is_intr ? mideleg[code] : medeleg[code])`；M 态事件一律进 M，M 态不取 S 中断。

| 事件 | `W1` | `W1+1` | 代价 |
|---|---|---|---|
| 异常进入 | 写 `mepc/mcause/mtval`、清 `MIE`、写 `MPP` | `F1` 取 `mtvec.Base` | 1 拍重定向，首条 handler `F1+12` 退休 |
| 中断进入 | 同上、`mtval←0`、`MODE=1` 时 `Base+4×code` | 同上 | 采样到重定向 ≤1 拍（满足 §3 的 ≤10 拍） |
| `mret` | `PC←mepc`、`MIE←MPIE`、`MPIE←1`、`prv←MPP`、`MPP←U` | `F1` 取 `mepc` | 1 拍 |
| `sret`/`dret` | `PC←sepc/dpc`、`SIE←SPIE`/退出 Debug | 同上 | 1 拍 |

`mtvec.MODE` 只对中断生效，异常恒用 `Base`（§19.1.2.6 p371），`MODE=2/3` 按 0 处理`[INF]`。`mtval`（表 5.2 p73）：cause 1/12=取指 VA、2=指令码、3/8/9/11=0、4/5/13=load VA、6/7/15=store VA、任意中断=0。PMP 拒绝是访问错误而非 page fault：取指 1、load 5、store 7，`mtval`=访问 VA。

## 6 中断与 WFI

| 位 | 名称（可写性） | 源 |
|---|---|---|
| 1 / 3 | `SSIP`（M 可写，委托后 S 可写）/ `MSIP`（只读） | CLINT 软件中断 |
| 5 / 7 | `STIP`（M 可写）/ `MTIP`（只读） | `stimecmp` 比较或 CLINT；CLINT MTIMECMP 引脚 |
| 9 / 11 | `SEIP`（M 可写）/ `MEIP`（只读） | PLIC |
| 13 / 16 | `LCOFIP`（只读，写 `mhpmevent` OF 清）/ `MCIP`（只读，写 `mcer` 清） | PMU 溢出 / L1D ECC 2-bit 错误 |

出处：图 19.6 p372–374、表 15.8 p166。`sie`/`sip` 是 `mie`/`mip` 的逐位掩码视图，写权限由 `mideleg` 决定；`mxstatus.CLINTEE=0` 屏蔽 CLINT 的 S 软/计时器中断（p394）。优先级（§5.3.1 p74，高→低）：L1 ECC(16) → MEI(11) → MSI(3) → MTI(7) → SEI(9) → SSI(1) → STI(5) → LCOFI(13) → 后五项各自的「降级」版本；RTL 为 13 项固定优先级编码器，未降级项排在所有降级项之前。

WFI：`wfi` 退休后等待，任一 `mip & mie` 待决（含未授权给当前模式的）、调试请求、NMI、复位均唤醒（§14.3 p153–154）；`TW=1` 且 S 态投 `cause=2`（p368），M 态与 Debug Mode 恒合法（Debug 下按 nop`[INF]`）。`W1` 退休同拍若检测到待决中断则不 sleep。

进入条件（as-built：`rtl/core/openpif_retire.sv` + `rtl/csr/openpif_trap.sv` + `rtl/core/openpif_core_top.sv`）：唯一触发是 **`wfi` 的 W1 提交脉冲** `retire.wfi_commit_o`（提交窗口 `l < commit_num` 内 `inst == 0x1050_0073`）。E1 的 `ex_sys.wfi_o` 是**推测**完成脉冲（错误路径上的 `wfi` 也会拉高），不得作为进入条件；`wfi` 译码期置 `serializing=1`，ROB 组形成在它之后截断，故该脉冲与「`wfi` 退休」同义且同拍无更年轻的提交。

睡眠期行为：`sleep = wfi_state_q && !irq_pending_any && !dbg_req`，它是 `core_sleep_o`（§10）与 pad `lpmd_b=00` 的唯一来源；同一拍它把 ROB 的 `ret_ready_i` 拉低 ⇒ `commit_n=0`，睡眠期间**不提交任何指令**（instret / CSR 写 / store 提交 / load 提交通知 / W1 flush 源全为 0）。流水线**不 flush、不冻结取指**：`wfi` 之后的指令保持「已取指、未退休」，唤醒后从 ROB head 继续执行，不丢指令；睡眠期 ROB 满则 dispatch 自然停顿（无死锁——推进只依赖唤醒事件，而唤醒事件是外部电平/中断，不依赖提交）。

唤醒：中断待决（`mip & mie`）、调试请求（`dbg_req` / DM 的 `haltreq` / `resethaltreq`，三者都过 TEE 鉴权 `dbg_sec_en`）、复位三者**同拍**撤除 `core_sleep_o`（`wfi_q` 在下一拍清 0），并同拍解除退休冻结；若待决中断已被使能，则该拍在退休边界采信，`mepc` = 该边界的架构下一 PC（`wfi` 之后最先未退休的指令；睡眠期间组恒空，故即 `wfi+len`）。`TW=1` 的 S 态 `wfi` 由执行级记 `cause=2` 异常、不进 ROB 提交组 ⇒ 不会睡眠。

时钟门控（SYS-11/FC-02 已实现）：`clk_en_o[3:0]` = `[0]` 前端 FE / `[1]` 后端 BE / `[2]` LSU / `[3]` CSR 四域门控请求，高有效，复位值 `4'b1111`。as-built：正常运行 `4'b1111`；`trap_sleep`（= `core_sleep_o`）当拍起 `4'b0000`；唤醒（`trap_sleep` 1→0）后先保持 `4'b0000` 整两拍（唤醒去抖，覆盖「唤醒到 F1 有效 2 拍」），第 3 拍起恢复 `4'b1111`。`clk_en_o` 是纯输出钩子，不反馈进任何功能路径（本模块内部时钟不受它门控）；集成层按位插 ICG，并负责对唤醒事件（`core_sleep_o` 的撤除沿、调试请求）做旁路，使唤醒检测逻辑在去抖窗口内仍有时钟。

## 7 PMP / ePMP

| 项 | 实现 | 出处 |
|---|---|---|
| 表项 | 16（可配 8/32/64），最小粒度 4 KB，`A=NA4(10)` 按 WARL 收敛到 OFF | 表 6.7 p85、§2.2.7 p39 |
| 寄存器 | `pmpcfg0`(0x3A0)、`pmpcfg2`(0x3A2)、`pmpaddr0..15`(0x3B0–0x3BF)，存 `PA[39:2]` | 表 4.3 p63–64、图 6.7 p87 |
| 匹配 | `00` OFF、`01` TOR（`pmpaddr[i-1] <= A < pmpaddr[i]`，i=0 下界 0）、`11` NAPOT | 表 6.7 p85、表 6.8 p85–86 |
| 锁定 / ePMP | `L=1` 后表项不可改、TOR 前一项 `pmpaddr` 同锁；`mseccfg.MML/MMWP/RLB`，`MML=1` 按表 19.1 的 16 种 L/R/W/X 解释 | 表 6.7 p85、§19.1.4.2 p375–376 |
| 复合 | 有效权限 = PMP 与 PTE 取最小 | §6.5 p87 |

检查算法（每端口组合 1 拍）：(1) `eff_prv = (MPRV && !ifetch) ? MPP : PRV`；(2) 升序匹配取最低编号命中项；(3) 无命中时 `eff_prv==M && !MMWP` 允许，否则拒绝；(4) 命中按 R/W/X 判定（`MML=1` 用表 19.1），`L=1` 时 M 同受检；(5) 跨 4 KB 的非对齐访问由 `lsu` 拆两次检查（事件 0x17 计数），两个区域都需允许。`deny_*` 同拍有效，在 `F2`/`E2` 进异常通道。

`pmpcfg*/pmpaddr*/mseccfg` 写属 C2：提交后 `pmp_epoch++`，更年轻的 fetch/load/store 全部重放；epoch 不匹配的 TLB 项按 miss 处理。

## 8 PMU

事件号（`mhpmevent_n[7:0]`，表 15.9 p167–168；共 37 个有定义事件、35 个有源，其余为 0x10–0x13、0x26、≥0x2B 未定义）：

| ID / 事件 | ID / 事件 | ID / 事件 | ID / 事件 |
|---|---|---|---|
| 0x01 L1I access | 0x02 L1I miss | 0x03 I-UTLB miss | 0x04 D-UTLB miss |
| 0x05 JTLB miss | 0x06 条件分支误预测 | 0x07 条件分支 | 0x08 间接跳转误预测 |
| 0x09 间接跳转 | 0x0A LSU spec fail（恒 0） | 0x0B store 指令 | 0x0C L1D load access |
| 0x0D L1D load miss | 0x0E L1D store access | 0x0F L1D store miss | 0x14 RF launch fail |
| 0x15 RF reg launch fail | 0x16 RF 指令数 | 0x17 LSU 跨 4K stall | 0x18 LSU 其它 stall |
| 0x19 LSU SQ discard | 0x1A LSU SQ data discard | 0x1B IFU 分支目标误预测 | 0x1C IFU 分支目标指令数 |
| 0x1D ALU 指令 | 0x1E LDST 指令 | 0x1F 向量 SIMD（M4 前 0） | 0x20 CSR 指令 |
| 0x21 Sync 指令 | 0x22 LDST 非对齐访问 | 0x23 中断次数 | 0x24 关中断周期 |
| 0x25 环境调用 | 0x26 LongJump（未实现） | 0x27 前端 stall 周期 | 0x28 后端 stall 周期 |
| 0x29 Sync stall | 0x2A 浮点指令 | — | — |

源 block：`l1i`(01,02)、`mmu`(03–05)、`bpu`(06–09,1B,1C)、`l1d`(0C–0F)、`rename`(14–16)、`lsu`(0A,17–1A,22)、`retire`(0B,1D–21,25,2A)、`intc`(23)、`csr`(24)、`frontend`(27)、`rob`(28)、fence queue(29)；事件号 0 = 不使能（表 15.8 p166–167）。

计数器 n（0→`mcycle`、2→`minstret`、3…10→`mhpmcounter_n`，`PMU_COUNTERS=8`）本拍加一当且仅当 `evt_hit(n) && !mcountinhibit[n] && !PMD<模式> && trig_active && !INH<模式>`：`evt_hit` = 事件号非 0 且 `evt_pulse[事件号]`；`mcycle` 的事件是每拍、`minstret` 是 `retire_valid`（+`retire_num`）；`PMD*` 来自 `mhpmcr`（`mxstatus` 映射，表 15.3 p161–162）、`INH*` 来自 `mhpmevent_n[62:60]`（表 15.8 p166）；`trig_active` 由 `mhpmcr.TME` 与 `mhpmsr/mhpmer` 决定：`00` 恒 1、`01` 看 `TS`、`10` 看退休 PC 是否在闭区间、`11` 恒 0（§15.3.3 p162、§15.5 p170）。

溢出：全 1→0 那拍若 `mhpmevent_n[63]=0` 则置 OF 并输出单拍 `lcofi`，OF 已 1 时只 wrap 不重报；`cycle/instret` 的溢出仅在 `mxstatus.OFINT=1` 时成立（p393、§15.3.11 p168–169）。`scountovf`(0xDA0) 是 OF 位只读映射并与 `mcounteren[n]` 逐位相与（§15.3.9 p165–166）；`scycle/sinstret/shpmcounter3..10` 为只读映射（表 15.11 p170、表 15.12 p170）。

## 9 调试（hart 侧）

| 状态 | 进入 | 行为 | 退出 |
|---|---|---|---|
| `RUN` | 复位 / resume | 正常执行 | `haltreq`/trigger/step/ebreak/nmi → `DRAIN` |
| `DRAIN` | 上述任一 | `F1` 停取指，已取指令继续退休至 ROB 空 | ROB 空 → `HALTED` |
| `HALTED` | 排空完成 | `halted=1`；`dpc`=最老未退休 PC；abstract/ITR 可用 | `resumereq` → `RESUME` |
| `RESUME` | `resumereq` | 清 `halted`，`F1` 从 `dpc` 取指，装单步令牌 | 1 拍 → `RUN` |
| `FORCE` | `async_req` 且 `DRAIN` 超 64 拍 | flush `F1..M1`，`dpc`=被打断指令 PC | → `HALTED` |

`dcsr.cause`：1=`ebreak`、2=trigger、3=haltreq、4=step、5=复位后进调试（§19.1.9 p382）；`dpc` 指向尚未执行的指令，resume 时重新执行`[INF]`；`dcsr` 复位 `xdebugver=4`、`prv=M`、其余 0（p381–382）。

| 进入点 | 条件 | 出处 |
|---|---|---|
| `ebreak` | `dcsr.ebreakm/s/u` 对应位为 1 | p382 |
| 触发器 | `mcontrol` 命中且 `action=1` | §13.1 p149、§19.1.8 p378–380 |
| `haltreq` / 异步 | DM `dmcontrol.haltreq`（指令边界）/ `CUSTOMCMD.type=0` 或 NMI（`FORCE`） | §13.3.1–2 p150 |
| 单步 / 复位后进调试 | `dcsr.step=1` 且一条退休；`resethaltreq` 置位时复位释放 | p382、§13.1 p149 |

| 面 | 实现 | 限制 |
|---|---|---|
| abstract CSR/GPR | `regno 0x0000–0x0FFF`（8/16/32/64 bit、`aarpostincrement`，经 `abstract_*` 端口绕过流水线）；`0x1000–0x101F` 经 PRF 调试端口 | 其它 regno → `cmderr=2` |
| ITR | 写 DMI 0x1F 注入 `F1` 执行 1 条指令（`PC=dpc`），执行完回 `HALTED` | 非法指令 → `cmderr=3`（表 13.2 p151） |
| Program buffer | 2 条（`progbufsize=2`），按 ITR 语义逐条执行 | — |
| `CUSTOMCS`(0x70) | 只读：`coredbginfo=0x0003`、`cuscmdbusy`、`cuscmderr` | 表 13.3 p151 |
| `CUSTOMCMD`(0x71) | type 0=异步 halt、2=pc sample、3=context sample | 其它 → `cuscmderr=2`；busy 时写 → 1（表 13.4 p152） |
| 触发器 | 4 个 `mcontrol`，`TYPE=2`、`match=0/1/4/5`、`action=0/1`、`tinfo=0x100` | 无 chain（§19.1.8.5 p380） |

单步：`RESUME` 装入 `step_armed_q`，此后第一条指令在 `W1` 退休即转 `DRAIN`（`cause=4`）；`dcsr.stepie=0` 时单步期间不响应中断（p382）。

## 10 复位、启动与功耗钩子

| 项 | 值 / 行为 | 出处 |
|---|---|---|
| 复位向量 | `mrvbr`(0x7C7, MRO) = 引脚 `rvba[39:1]`；复位 PC = `{rvba,1'b0}`，M 态。RTL：`openpif_core_top.boot_pc_i[63:0]` 即该引脚（低 `VA_W` 位有效、bit0 必须 0），经 `fetch_top` 进 `pc_gen` 复位值；tie 0 时回落参数 `BOOT_PC_DFLT`（缺省 `RESET_VEC`=0x8000_0000） | §19.4.1.8 p404、§4.1 p59 |
| `mstatus` | `MPP=11`、`SPP=1`、使能位 0、`FS/VS=0`、`MPRV=0` | §19.1.2.1 p366–368 |
| `mtvec`/`stvec` | `Base=0`、`MODE=0` | 图 19.4 p371 |
| `medeleg/mideleg/mie/mip` | 0`[INF]`（手册未给） | — |
| `misa` | `MISA` = `0x8000_0000_0014_112f`（`H/V/X` 三位为 0，见 §3） | §19.1.2.2 p368 |
| `mxstatus` / PMP / 计数器 | `0xC080_8000`；PMP 与 `mseccfg` 全 0（S/U 全拒、M 全放行）；计数器全 0、`mcountinhibit=0` | 图 19.28 p393–395、表 6.7 p85、表 15.10 p169 |
| L1I/L1D/L2、TLB | 复位自动无效化；L1 默认关闭、L2 自动开启 | R3S1 §7、§6.2.2 |

| 钩子 | 方向 | 语义 |
|---|---|---|
| `core_sleep_o` | out | `wfi` 等待时请求关闭本核 ICG（§14.3 p153–154）。as-built：`openpif_core_top.core_sleep_o = wfi_state_q && !irq_pending_any && !dbg_req`，见 §6；`HALTED`（调试）不置位（调试寄存器访问需要核时钟，ICG 由集成层对调试请求 bypass） |
| `clk_en_o[3:0]` | out | 前端/后端/LSU/CSR 四域门控，高有效；`[0]`=FE、`[1]`=BE、`[2]`=LSU、`[3]`=CSR，集成层按位插 ICG。as-built：正常 `4'b1111`、复位值 `4'b1111`；`trap_sleep`（= `core_sleep_o`）当拍起 `4'b0000`；唤醒后保持两拍 `4'b0000` 去抖，第 3 拍恢复 `4'b1111`（§6）。纯输出钩子，不反馈进功能路径；**集成层责任**：ICG 插在四域时钟根上，并对唤醒源（`core_sleep_o` 撤除沿、调试请求）旁路取时钟，去抖窗口内仍需推进唤醒检测（`openpif_core_top.clk_en_o`） |
| `pmu_stopcount_i` | in | 外部强制停计数；`dcsr.stopcount/stoptime` 走内部（p382） |

## 11 边界情况与冒险

| 场景 | 处理 |
|---|---|
| CSR 写与 trap 同拍 | trap 优先，CSR 副作用不提交，`mepc` 指向该 CSR，重放 |
| 同拍 4 槽全 CSR | CSRQ 深度 4，逐拍提交（第 2 个起每拍 1 个），`RETIRE_W` 不变 |
| `mret` 目标页被 PMP 拒 | 取指 `deny_if` → `cause=1`，`mepc`=目标 PC |
| trap 嵌套 | `MPIE←MIE`、`MPP←cur`；handler 未开 `MIE` 前不重入；`mcause` 覆盖为最新 |
| 异常与中断同拍 / `wfi` 与中断同拍 | 异常优先；`wfi` 不 sleep、正常进 trap |
| Debug halt 与中断同拍 | halt 优先；中断保持 pending，resume 后响应 |
| `mip` 写与硬件置位同拍 | 硬件置位优先 |
| `pmpcfg.L` 已锁后再写 / 计数授权单边为 1 | 丢弃不报异常（WARL）；无写权限（p163） |
| FP 写回（fw0/fw1）与消费者发射同拍 | 整数 / 浮点物理号是**两个独立编号空间**：只有同域才做同拍冲突判定。FP 消费者**没有**同拍旁路 ⇒ 同域同 preg 同拍仍必须报错（只有 w5 的 LSU 整数写回有旁路豁免）。core_top 的检查器按 `src_is_fp()` + `wb_lane_matches_domain()` 判域，`verification/tb/unit/core/tb_openpif_wake_domain.sv` 守这条真值表。 |
| `fence.i` 的 fetch flush 与重定向同拍 | 重定向胜出：`fence.i` 只丢 F1 组（幂等重取），但同拍到达的 trap/E1 重定向是单拍脉冲，目标 MUST 当拍进 F2，否则永久丢失（`pc_gen` 按 `any_redirect` 保持 F1 有效）。 |

## 12 验证钩子

单元 TB（`verification/tb/unit/tb_openpif_<module>.sv`）：

| 用例 | 激励 | 判据 |
|---|---|---|
| T1 委托 + 嵌套 trap | `medeleg=0xFFFF` 下 S 态 load page fault；M handler 内再触发异常 | 进 S 且 `sepc/scause/stval` 正确、`SPP=1`；`MPIE/MPP` 与 `mepc` 链正确 |
| T2 `mtvec` 矢量 | `MODE=1`，MEI+MTI 并发 | 入口 `Base+4×code`，code 按 §6 优先级 |
| T3 WFI 唤醒/屏蔽 | `wfi` 后置 `mtip`；另一轮 `wfi` 同拍 `MSIP` 且 `MIE=0` | `sleep_o` ≤2 拍拉低、`mepc`=`wfi` 下一条；屏蔽时不 sleep 不 trap |
| T4 PMP 拒绝 | 16 项配置，M/S/U × 三端口 | `deny_*` 与 cause 1/5/7 一一对应 |
| T5 ePMP | `MML=1` 遍历 16 种 L/R/W/X | 与表 19.1 p375–376 一致 |
| T6 计数器溢出 | `mhpmevent3`=0x01，初值全 1 | OF=1、`lcofi` 单拍、cause 13；OF=1 后不重报 |
| T7 计数器门控 | 逐一置 `mcountinhibit`/`PMD*`/`INH*` | 停止计数，`scountovf` 映射正确 |
| T8 调试 halt + 单步 | `haltreq`→`HALTED`；abstract CSR/GPR；`step=1` 后 resume | `halted`/`dpc`/`cmderr=0`，非法 regno → 2；一条指令后回 `HALTED`、`cause=4` |
| T9 触发器 | 4 个 `mcontrol`，eq/掩码 | `action=1` 进调试；`action=0` 投 cause 3 |
| T10 WFI 睡眠闭环（core 级） | 真核跑 `wfi`：先无唤醒（观察 200 拍）→ 注入 MSIP 唤醒 → 再 `wfi` → `haltreq` 唤醒并 resume | `core_sleep_o`/`lpmd_b=00` 置位且睡眠期 `retire_valid=0`；唤醒 ≤2 拍撤除、`mcause`=MSI、`wfi` 之后指令的 store 落内存；调试唤醒后 `dpc` ≥ `wfi+4`、resume 后程序继续。TB：`verification/tb/unit/core/tb_core_wfi_sleep.sv` |

断言：`trap_taken |-> ##1 trap_flush`；`csr_illegal |-> !csr_write_en`；`halted |-> !trap_taken`；`mstatus.MPP != 2'b10`；`wfi_state_q && irq_pending_any |-> ##[1:2] !wfi_state_q`；`evt_pulse` 单热；`pmu_overflow |-> mhpmevent[63]==0`；`mip.MSIP/MTIP/MEIP` 无软件写路径。SYS-10（`openpif_core_top` 常开断言，**只列可失败项**）：`core_sleep_o === (u_trap.wfi_q && !irq_pending_any && !dbg_req)`（独立参考的等价断言：右边取 `u_trap` 的寄存器与入口，不经 `trap_sleep` 这级 assign ⇒ 门控被改成别的条件即红）；`core_sleep_o |-> !retire_commit_valid`（睡眠期无提交）；`core_sleep_o |-> witnessed(committed wfi)`（只能由已提交的 wfi 进入）；`$fell(core_sleep_o) |-> ##[1:4096] (retire_commit_valid || trap_valid || fc_flush_valid)`（唤醒不丢指令）。**已删除**三条同义反复：`core_sleep_o |-> wfi_state_q && !irq_pending_any && !dbg_req`、`core_sleep_o |-> !wfi_state_q` 类与 `wfi_state_q && !core_sleep_o |-> irq || dbg` —— 它们都是 `trap_sleep ≡ wfi_q && !irq && !dbg` 这条定义的重述，代数上恒真（CodeReview M2 假绿）。覆盖目标：委托矩阵（5 类事件 × 3 特权）、8 个 `mip` 位独立与两两并发、16 项 PMP × 3 端口、37 个事件号命中、`dcsr.cause` 全 5 值、`mtvec.MODE` 2 值。

## 13 未决项

| ID | 问题 | 现状 | 处置 |
|---|---|---|---|
| O-1 | NMI 无架构寄存器（手册只给 `dcsr.nmip`） | 按异步调试事件实现：`FORCE` + `cause=3` + `mhaltcause` 自定义码 | 若需 Smrnmi 须新增 `mnscratch/mnepc/mncause` |
| O-2 | `mhint/mhcr/mcer`、`mcountinhibit` 复位值未给 | 取 0 | M1 与 OpenPif 行为对拍 |
| O-3 | 计数器数量：§15.1 说 19–31 不存在，表 4.3 列到 31 | 取 8（3…10，`PMU_COUNTERS=8`；`requirements.md` R-06「8 个 programmable」），低于手册的 16（3…18） | 探测 11–31 报 `cause=2`；若后续抬到 16 需同步改 `PMU_COUNTERS` 与 §3 的 CSR 清单 |
| O-4 | 触发器链与 8 个触发器 | 4 个、无链 | M3 按需扩 |
| O-5 | 未实现 CSR 地址行为手册无总则 | 报 `cause=2` | 与 ISS 对齐后补定向用例 |
| O-6 | 非精确异常（§5.2.3 p74） | 不建模为正常路径；L1D ECC 走 cause 16 中断 | 验证中不作缺陷判定 |
| O-7 | PTE 的 A/D 硬件置位（`menvcfg.ADUE=1`，Svadu） | PTW 的 A/D 更新用 `mem_req_amo_o` 请求"把掩码并进 PTE"，而 LSU 只读 probe 口没有写回通路 ⇒ 走查读能完成、A/D 位**不落内存**。ADUE 复位为 0（`menvcfg` 复位 0），需要 A/D 时 PTW 直接报 page fault，故该路径在 ADUE=1 之前不可达；`core_top` 在 SIM 下对该请求 `$error`（不静默丢更新） | 若要支持 ADUE=1：probe 口加写回（或 PTW 走一次 NC 读-改-写），并补 A/D 位持久化的定向用例 |

## 接口变更请求

| # | 对象 | 请求 | 理由 |
|---|---|---|---|
| 1 | `uop_t`（`interface.md` §4） | 增加 `is_wfi`、`is_ebreak`、`is_dret` | 现只有 `is_mret/sret`，三者无法在 `W1` 识别 |
| 1a | `iq_sb_t`（`interface.md` §3.2 / `iq_entry_t`） | 增加 `is_ecall/is_ebreak/is_wfi/is_dret/fence_i/fence_tso` 6 b | 这些 `uop_t` 位不进 IQ 表项与 side-band，发射口恒 0；当前用 `uop.inst` 的架构编码恢复（见 §4.1），接口补齐后可去掉编码判定。`uop_t` 已有对应字段，缺的只是 IQ 透传位。 |
| 2 | ROB 项（§5） | 增加 `csr_illegal`、`dbg_halt_boundary` | trap 判决需要 |
| 3 | `openpif_rob` 端口（§3） | 导出 `o_rob_empty` | `DRAIN → HALTED` 判据 |
| 4 | 全局（§1） | 定义 `evt_pulse[63:0]` 单热事件总线 | PMU 汇聚口当前无契约 |
| 5 | `openpif_csr`（§3） | 在 `openpif_types_pkg.sv` 定义 `csr_state_t` | 多 block 消费 `mstatus/satp/mxstatus/mhint` |
| 6 | `openpif_lsu`（`interface.md` §3） | 增加只读 probe 口 `ptw_probe_{req_valid,req_addr,req_ready,rsp_valid,rsp_data,rsp_err}` | PTE 走查必须与 L1D 一致（脏行即最新值）；直接打 L2 会读到旧 PTE。语义见 `memory.md` §5.1（L1D 任意状态命中直接返回行内 64 b；未命中以独立 id 转 L2 NC 读；核心优先、PTW 可被无限等待、不丢请求） |
