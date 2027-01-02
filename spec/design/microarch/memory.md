---
title: "OpenPif（原 OPENPIF）访存子系统微架构（memory）"
type: composite
purpose: spec
status: draft
version: "0.1.0"
created: "2026-11-18"
audience: both
direction: output
tags: [lsu, l1d, lsq, mshr, mmu, tlb, ptw, pmp, pma, rvwmo, cmo, prefetch, spec]
related_docs:
  - ../architecture.md
  - interface.md
section_meta: []
---
# 访存子系统微架构

覆盖 `rtl/lsu/**` 与 `rtl/mmu/**`；参数以 `architecture.md` §4 为唯一来源，本文件只细化，不改语义。

## 快速导航

| 我需要… | 章节 | 我需要… | 章节 |
|---|---|---|---|
| 边界、参数、模块、端口 | §1 §2 | 地址生成与时序 | §4 |
| LSQ 字段与分配/提交 | §3 | MSHR/refill FSM | §6 |
| L1D 几何/VIPT/ECC | §5 | forwarding 与 replay | §7 |
| 依赖预测、AMO/LR/SC | §8 | fence/SYNC/RVWMO | §9 |
| Zicbom/zicboz、维护指令 | §10 | 异常与 `mtval` | §11 |
| TLB/PTW/A-D/Sv* | §12 | PMA/PMP | §13 |
| stride 预取、L1D↔L2 | §14 §15 | PMU、验证、未决 | §16 §17 §18 |

## 1 范围与参数

范围：`dispatch` 之后的全部访存行为（LSQ、AGU、翻译、L1D、缺失、写回、异常、串行化、预取、CMO）；不含 L2 阵列与一致性（`SpecL2Bus`）、PMP CSR 与 trap 提交（`SpecSystem`）、Mem IQ 内部（`SpecBackend`）。

| 参数 | 值 | 依据 |
|---|---|---|
| 发射 / 写回 | **入口 2 load + 2 store；实测受理 load ≤1/cycle、store ≤0.25/cycle**（`D-27`，2026-11-25 能力微基准；与手册 1 store/cycle 口径差异） | §4、`D-05`、`D-27` |
| LQ/SQ | 64 / 48 项，按 `rob_tag` 分配 | `LQ_ENTRIES`/`SQ_ENTRIES` |
| L1D | 64 KB，8-way，64 B line，128 sets；2 读×16 B + 1 写×16 B + 1 fill×16 B | `L1D_KB`、手册 §7.3.1 |
| MSHR | 16 项 + 4 writeback buffer + 2 AMO lock slot | `MSHR_D` |
| TLB | ITLB 32、DTLB 48 全相联；L2 TLB 1024（8-way×128）；2 个并行 PTW | §4 |
| 预取 | 8 流 stride，\|stride\|≤32 line，正/反向 | 手册 §7.5.2 |
| 地址 / 页 | VA 39/48、PA 40（`OPENPIF_PA48` 时 48）；4 KB/64 KB(N)/2 MB/1 GB | `VA_W`/`PA_W`、手册表 6.3 |

## 2 模块与端口

| 模块 | 文件 | 职责 |
|---|---|---|
| `openpif_lsu_top` | `rtl/lsu/lsu_top.sv` | 发射仲裁、LSQ 顶层、异常汇总、`fence_barrier` |
| `openpif_agu` ×2 | `rtl/lsu/agu.sv` | `va=rs1+imm`（两独立加法器）、非对齐判定、16 B 窗口拆分 |
| `openpif_lq`/`_sq` | `rtl/lsu/{lq,sq}.sv` | 64 项 load queue（含 8 项 replay 队列）/ 48 项 store queue |
| `openpif_st_fwd`/`_mdp` | `rtl/lsu/{st_fwd,mdp}.sv` | 48×16 B CAM + 字节级 mux；store-set 预测（256 项） |
| `openpif_l1d`/`_ecc` | `rtl/lsu/{l1d,l1d_ecc}.sv` | tag/data 阵列、伪 LRU、别名探测；SEC-DED |
| `openpif_mshr`/`_amo` | `rtl/lsu/{mshr,amo}.sv` | 16 项 miss 与 waiter 归并；AMO RMW、LR/SC 监测器 |
| `openpif_cmo`/`_pf_stride` | `rtl/lsu/{cmo,pf_stride}.sv` | CMO 引擎；8 流表 + 4 项预取队列；`lsu_pmu` 计数 |
| `openpif_mmu_top` | `rtl/mmu/mmu_top.sv` | ITLB/DTLB/L2TLB/PTW 汇聚 |
| `openpif_itlb`/`_dtlb` | `rtl/mmu/{i,d}tlb.sv` | 32 / 48 项全相联 CAM（含 N/PBMT/ASID/AD） |
| `openpif_l2tlb` | `rtl/mmu/l2tlb.sv` | 1024 项 8-way，1 查 + 1 填/拍 |
| `openpif_ptw` ×2 | `rtl/mmu/ptw.sv` | 多级走查、A/D 更新、PTE 回写 |
| `openpif_pma`/`_tlb_inval` | `rtl/mmu/{pma,tlb_inval}.sv` | sysmap 8 段属性译码；sfence/sinval 队列（4 项） |
| `openpif_sysmap` | `rtl/mmu/openpif_sysmap.sv` | sysmap 8 段（base/size/attr）CSR 存储：M 态 0x7C8..0x7CF，WARL 直存；复位默认映射供裸核区分 DRAM/Device |
| `openpif_l2_nc` | `rtl/l2/openpif_l2_nc.sv` | L2 的 NC_LD/NC_ST 旁路通道：单拍 AXI 事务，不分配 tag/MSHR、不碰数据阵列与替换状态 |

`openpif_pmp` 属 `rtl/csr/`（T-SYS）：本 block 只消费 `pmp_check_req{pa,size,op}`→`pmp_ok,pmp_fault`，数据侧 3 口（2 load + 1 store），PTW 独占 1 口。

| 端口 | 方向/宽度 | 说明 |
|---|---|---|
| `lsu_issue_valid/ready[1:0]`、`_uop[1:0]` | in/out 1、in `uop_t` | Mem IQ 发射；含 `mem_size/amo_op/aq/rl` |
| `lsu_store_data[1:0]`、`lsu_wb_valid/tag/data` | in 64、out 1/`ROB_W`/64 | `I2` 读数据（`sd` 复制低 32 位）；`M1` 末写回 |
| `lsu_exc[1:0]`、`lsu_commit_i`、`lsu_flush_i` | out `{v,cause,tval}`、in 4×`sq_idx[5:0]`/`{valid,rob_tag,reason}` | `M1` 异常、退休提交 store、按 tag 清空 |
| `lsu_fence_i`/`_sync_i`/`_cmo_i` | in `{pred,succ,tso,fence_i}`/`{shareable,incl_i}`/`{op,va,pa,is_pa}` | 串行化请求，`lsu_cmo_done_o` 应答 |
| `ld_req/rdata[1:0]`、`ld_hit/way[1:0]`、`st_req`、`fill_req`、`probe_*`、`amo_lock` | in 见 §5 §6 | 2 读口 + 1 写口 + 4 拍填行 + 别名探测/监听 + RMW 禁替换 |

## 3 LSQ

`R2` dispatch 每拍最多分配 4 项（load→LQ、store→SQ），任一满即反压 `R2`，不分配半项。

| 字段 | LQ | SQ | 说明 |
|---|---|---|---|
| `valid/issued/completed` / `committed` / `wb_ack` | ✔ | ✔ | 退休置 `committed`；写 L1D 或总线应答后 `wb_ack` |
| `rob_tag` / `pc` | ✔ / ✔ | ✔ / — | 老化、flush、MDP 索引 |
| `va` / `pa` | ✔ / ✔ | ✔ / ✔ | `E1` / `E2` 产生 |
| `size/unsigned/fp` | ✔ | `size`/`wstrb[15:0]` | 扩展与字节使能 |
| `data` | — | 64 | `I2` 捕获，可被同拍 `I2` bypass 更新 |
| `win`/`shift`/`fwd_sel[6:0]` | ✔ | — | 跨 16 B 窗口 / 对齐偏移 / 转发来源 |
| `replay_cnt[1:0]` / `exc{v,cause,tval}` | ✔ | — | ≥3 转保守 stall；`M1` 后有效 |
| `nc` / `lr/sc/amo` / `merge_of[5:0]` | `nc` | ✔ | 旁路、类型、写合并归属 |

**LQ 阵列：真实同步宏（RDLAT=1，I-62 更新）**：`openpif_sram_lq` 不再是 flop 阵列，按真实同步 SRAM 宏建模 —— **2R2W**、整字写、无校验位、无复位端口、**RDLAT=1**（`clk` 沿采样地址，数据次拍有效；`rd_en=0` 拍 Q 保持）。宏**没有 `all_o`**：128 项一拍全量直通在真实 SRAM 上不存在。

读口 I-1/I-2/I-3：① 读地址取第 T 拍的组合选择 `rpl_sel_idx`，数据在 T+1 拍与寄存的选择 `{rpl_sel_vld_q, rpl_idx_q}` 一起输出（`rd_entry_o`、`rd_*_o`、`rpl_req_idx_o` 同拍同源）；② **不做写数据旁路**（WR_BYPASS=0 宏语义）：选择要求 `vld_q=1`，而 `vld_q` 与分配写同沿置位 ⇒ 被选中项的 payload 已稳定 ≥1 拍，读回永远是正式内容；同时保留 `rd_entry_o → AGU → alloc_* → new_entry → rd_entry_o` 不闭合成环（除非把本拍分配写数据组合并入读值）；③ 阵列只写**分配快照**（≤2 次/拍），`completed/replay_pend/waiting/wait_mshr` 等 live 位全部留在 LQ 的 flop 影子（`vld_q/cmpl_q/rpp_q/rpw_q/...`），因此没有读—改—写，写口数恒 ≤2。

老化/扫描：用每项 `seq`（`seqq_q`）与 `rob_tag`（`robt_q`）的 flop 影子，不读阵列。SIM 白盒断言（I-8）经模型的 `(* public_flat_rd *) mem` 后门直接比对 `seqq_q` 与存储，该数组只在仿真存在（DC 视图是 `(* blackbox *)` 端口壳 + 库宏）。

拍数影响（+1）：replay 的**请求/发射晚 1 拍** —— 第 T 拍选最老可重发项并驱动阵列读地址，第 T+1 拍 `rpl_req_valid_o`/`rpl_req_idx_o`/`rd_entry_o` 才有效，top 在 T+1 拍组装 `rpl_op` 并 `rpl_go`。选择逻辑本身仍在 T 拍，故 back-to-back 重发吞吐不变（1 条/拍，被重发项在发射拍从**下一次**选择中排除，避免多出气泡）。不受影响的接口：`lq_free_o`（`free_count_o`）的非 flush 拍仍是含本拍 alloc/release/flush 的**次态**信用、拍位不变；**flush 拍采用保守信用**（忽略当拍 `fl_n`，`count_q` 仍精确更新并在下一拍恢复精确；`free_vec_o` 当拍仍精确含 flush），flush 拍允许最多 1 拍派发停顿（方案 2，2026-12-18）；IQ 唤醒仍由 L1D 完成广播驱动、与本读口无关。受影响的只有"重放项被选中 → 它重新进 E1"的距离：每条 replay 多 1 拍，因此依赖 replay 才能完成的 load 最多晚 1 拍写回。回归：`tb_lq` 的两个 replay 请求检查各顺延 1 拍（非弱化），新增 `tb_lq_mem`（写后次拍读 / 连续两拍写后读 / Q 保持 / 双写口仲裁）

流程：`R2` 分配 → `I1` 发射（store 地址生成不得晚于其退休拍）→ `W1` 置 `committed` 入 drain 队列 → 按 `sq_commit_ptr` 老化顺序每拍 1 条写 L1D（`D-05`）→ `wb_ack`；LQ 在 `completed&&committed&&!replay` 释放，SQ 在 `committed&&wb_ack` 释放；`flush` 按 `rob_tag` 清年轻项（未提交 store 丢弃，已提交继续 drain）。

## 4 地址生成与时序

| 级 / 事件 | load（×2） | store（×2 发，1 写） | AMO/LR/SC | 延迟 |
|---|---|---|---|---|
| `I1` | 发射选择 + `fence_block` 检查 | 同 load，数据来自 SQ | 独占 store 端口 | — |
| `I2` | PRF 读 | PRF 读（base、data） | 同 store | — |
| `E1` | AGU、非对齐判定、窗口拆分 | AGU、写 `sq.va` | AGU、锁 set/way | — |
| `E2` | DTLB + tag 读比较 + PMP（并行） | 同 load；miss 分配 MSHR | +`amo_lock` | — |
| `M1` | data 读 + 对齐 + ECC + 转发 mux + WB | 写 L1D（仅 `committed`） | data 读并锁存 | 命中总计 4 拍（§3） |
| `M1+1` | — | — | RMW 写回 + WB + 释放 lock | +1 |
| 跨 16 B 窗口 / 跨 4 KB 页 | 第二次 `M1` / 直接 misaligned | 同 | — | +1 / §11 |
| DTLB miss + L2 TLB hit | `E2` 末转 retry，`M1` 空转 | 同 | 同 | +3（手册 §6.2.2 第 53 页） |
| DTLB/L2TLB miss + PTW | walker 返回后重发 | 同 | 同 | 见 §12 |

## 5 L1D

`index=VA[12:6]`、`offset=VA[5:0]`、`tag=PA[PA_W-1:12]`（28 bit @PA40）；tag **必须**含 `PA[12]`，否则 index 取 `VA[12]` 而该位不参与比较，产生假命中。

VIPT 1 alias bit 三件套（缺一不可）：(1) fill 写 `set={PA[12],PA[11:6]}`，lookup 用 `VA[12:6]`；(2) tag 含 `PA[12]`，`VA[12]≠PA[12]` 必在比较处失败；(3) refill 拍同时用 `set^1` 发 `probe_req` 查 synonym，命中则先写回（若脏）再 invalid —— 探测被 4 拍 fill 掩盖，不增命中延迟。

替换 8-way 伪 LRU（3-bit tree），`amo_lock` 与 MSHR 登记 victim 不参与；写回+写分配（可配 no-allocate），`MHINT.AMR` 时关闭连续写分配（手册 §7.5.3）；`cbo.zero` 分配但不取行。

ECC：tag 32 bit + 7 bit SEC-DED；data 每 32 bit 一个码（7 bit，一行 16 码 ×112 bit），对应手册 §7.7.2 表 7.7（TAG 29/7、DATA 32/7；本设计 tag 粒度 32 因含 MESI/lock/poison）；1 bit 错 `M1` 纠正后写回并计 `evt_ecc_corr`，2 bit 错原样写回、置 `poison`、下次命中当 miss refill，并触发核内中断向量 16（手册表 5.1）。

**数据阵列几何（W0 实现，`waySplit=8`）**：`rtl/mem/openpif_sram_l1d_data.sv` 由 **8 片 way 宏**组成，每片
**512 项 × 128 bit 数据 + 28 bit ECC**，项址 `{set[6:0], word[1:0]}`（= 4096 个 16 B 字的按 way 切片，
聚合 8×512×156 = 638,976 bit，与"4096 项 × 156 bit、地址含 way"的旧几何**等位**，bitcell 数不变）。

- **读口地址不含 way**：一次读同时使能 8 片宏，整组 8 way 的数据（1024 bit）+ 校验（224 bit）一起返回，
  way 选择由 `openpif_l1d` 的 8:1 mux 完成。这是"命中延迟 3→2 拍"的存储侧前提（§5.3）。
- **写口仍是 16 B + way 译码**：只有被选 way 的那片宏被写 ⇒ 部分写不会破坏其它 way 的 ECC
  （单颗 1024+224 bit 宽的宏做不到这一点，见 `wrap_l1d_data.sv.tpl` 的 `@agent-caution`）。
- `gen_sram.py --check` 仍 `files=80 交集=0`（几何参数全部来自 `sram_inventory.json` 的 L1D_DATA 行）。
- **代价**：`lsu:openpif_l1d` block 综合面积 **+245.2 µm²（+10.5%，2325.45 → 2570.66）**，全部来自
  8:1 way mux + 读口加宽；该 block 视图把 SRAM 按 flop 展开（`sram view: flop`），**sense-amp/读总线
  的真实代价不含在内**，需带宏 PD 口径复核（详见 `spec/ip/sram_list.md` §2.2 的代价口径段）。

### 5.1 PTW 只读 probe 口（L1D probe）

**问题**：PTW 走查要读 PTE，而 PTE 可能刚被 `sd` 写成 **DIRTY 行但尚未写回**；若走查从 L2 取，会读到旧值（页表更新后"看不见"新 PTE）。因此 L1D 提供一个**只读 probe 口**，在**任意行状态**（CLEAN/DIRTY/LOCK）下直接返回行内 8 B。

端口（`openpif_lsu`，名字与 `core_top` 接线一致）：

| 方向 | 信号 | 含义 |
|---|---|---|
| in | `ptw_probe_req_valid_i` | 请求有效；**保持到 ready** |
| in | `ptw_probe_req_addr_i[PA_W-1:0]` | 8 B 对齐字节地址 |
| out | `ptw_probe_req_ready_o` | **仅在真的受理**（L1D 拿到 tag 口）时给一拍 |
| out | `ptw_probe_rsp_valid_o` | 单拍脉冲：命中（行内读）或 miss（L2 往返）都走它 |
| out | `ptw_probe_rsp_data_o[63:0]` | 该 8 B 的行内值（miss 时是 L2 返回值） |
| out | `ptw_probe_rsp_err_o` | 该 8 B 所在字 2 bit 错（数据无意义） |

**两条路径**

1. **命中（含脏行）**：`A` 拍拿 tag 读口 → `B` 拍比较得 way → 申请数据读口 1 读该 16 B 字 → 下一拍按 `pa[3]` 选高/低 8 B 返回。同字 pending store 的旁路由 `dat_rd_corr_m` 统一处理，所以"store 写入的同拍/相邻拍 probe"也拿到写后值。**不写回、不 fill、不动 MSHR**。
2. **miss**：`B` 拍报 `probe_miss_o`（单拍），LSU 顶层用**独立 NC 读通道**（`u_ptw_nc`，L2 `id=2`、`NC_LD`、nbytes=8）转发 L2，响应回来即返回该 8 B。**不分配 L1D MSHR、不填充行** —— 因此 probe 既不会被核心的 miss 流阻塞，也不会挤占 MSHR/填充带宽。

**仲裁（核心优先、PTW 可等待）**：tag 口顺位为 load lane0/lane1 → store drain → probe；数据读口 1 的顺位为 load/跨窗 lane0 → store RMW → probe（都要 `dat_rd_en[1]` 空闲）；`fill`/脏 victim 写回/store RMW 在途时不接 probe（只看静止的行，避免读到"填充中"的半行）；L2 请求顺位为 L1D fill → 核心 nc → probe nc。每拍至多受理 1 次，且**一次 probe 在途期间不再受理**（`ptw_busy`），请求方保持 valid 即可，**永不丢弃**。

**顺序前提**（软件可见性）：probe 只反映"已经写进 L1D"的内容。PTE 更新后必须由 `fence`/`sfence.vma` 定序（屏障 ack 时所有更老 store 已写入 L1D，见 §9 的 `sq_bar_ok`），之后 PTW 的 probe 才必然看到新 PTE。SQ 里更年轻的未退休 store 不参与（它们既不在 L1D，也不该被走查看到）。

**ECC**：1 bit 错照常纠正并 scrub；tag 2 bit 错按 miss 处理；数据 2 bit 错时数据照常返回但 `rsp_err_o=1`（调用方决定是否当页错误）。

### 5.2 fence.i clean-all（L1D 脏行写回，self-modifying 可见性）

**问题**：L1D 是 write-back，`sw` 只更新脏行；`fence.i` 使 L1I 失效后，L1I 的**回填从 L2 读**。若脏行还没写回 L2，回填会拿到旧行 ⇒ self-modifying code 仍执行旧指令。所以 `fence.i` 的完成必须先做一次 **clean-all**：把 L1D 里所有脏行写回 L2 并排空。

**结构（`openpif_l1d`）**

1. **脏位图** `dirty_q[set][way]`（128×8 = 1024 bit 触发器），与 tag 行的 dirty 位**同源**：唯一写 tag 的点是 `tag_wr_valid`（fill 写 CLEAN、store 合并写 DIRTY、poison 写 INVALID），位图在该点同步更新 ⇒ 扫描不需要抢 tag 读口。
2. **挑选**：`set_dirty_vec[s] = OR_w dirty_q[s][w]`（128 bit），再用两个小优先编码器（128 选 1 的 set + 8 选 1 的 way）取最低的 `{set,way}`，避免 1024 路大 mux。
3. **每行流程**（`CLN_TAG → CLN_TAGW → CLN_RD → CLN_WR`，共 **12 拍**，L2 无背压时）：
   `TAG` 申请 tag 读口（最低顺位 `grant_cln`，永不让核心等它）→ `TAGW` tag 数据落脚并起第 1 个 16 B 读 → `RD` 4 拍读 4 个 16 B 字（用读口 1，取**纠错后**数据）→ `WR` 4 拍 16 B beat 走既有 `l2_wr_*` 写回通道（与脏 victim 写回互斥）。
4. **静止保证**：clean 只在「无 MSHR 在途 / 无 fill / 无 victim 写回」时启动；clean 期间 `alloc_ok` 被禁止 ⇒ 不会再有 fill/victim 写回插进来；LSU 侧只在 `bar_done_base`（更老 store 已写回、流水已空）成立后才拉起 `clean_all_req` ⇒ **clean 期间不会再有 store 制造脏行**，位图只会单调减少。
5. **完成判据** `clean_all_done_o = req && !dirty_any && cln_state==IDLE && !wb_busy && settle==3`：最后一笔写回被 L2 接收后再等 **4 拍**（L2 消费余量）才给 done，保证 fence.i 之后 L1I 的回填一定看到新数据。依赖：L2 对同地址的 `l1d WR` 必须先于其后的 `l1i RD` 生效（跨口次序，L2 侧责任）。

**端口**（`openpif_l1d`，`openpif_lsu` 内部连线；LSU 对外端口不变）

| 方向 | 信号 | 含义 |
|---|---|---|
| in | `clean_all_req_i` | 电平请求，保持到 done |
| out | `clean_all_done_o` | 电平：无脏行 + 写回排空 + 已过消费余量 |
| out | `dirty_any_o` | 仍有脏行（SIM 断言 / PMU 观测） |

**延迟上界**：`T_clean ≤ 12·N_dirty + 4` 拍（`N_dirty ≤ 128 set × 8 way = 1024`）
⇒ **最坏 12,292 拍**（1024 行全脏，L2 每拍接收、无背压）；加上 L2 beat 背压时按 `+Σ wait` 线性增加。
典型 self-modifying patch（1~4 条脏行）**16~52 拍**；L1D 本来就干净时 **4 拍**（只有消费余量）。

**只作用于 fence 通道**：`core_top` 把 `exec_sys_is_fence` 分成 fence / SYNC 两路；clean 只在 fence 路（`fence.i` 与共路的 `fence.tso`）拉起。普通 `fence` 走 SYNC 路，**语义与开销不变**（`sync_done_o` 不含 clean）。若要严格把 `fence.tso` 排除，core_top 加一行限定（`exec_sys_is_fencei`）即可，LSU 端口不用改。

**写回 beat 的定位契约（I-83）**：clean（以及脏 victim 写回）每拍只送**一个 16 B beat**（`l2_wr_data_o` 128 bit + 16 B 全 1 掩码，地址 = 行基址 + `cnt<<4`）。L2 的 cacheable 写端口按 32 B 半区组织，不允许它猜字节位置 ⇒ **源侧（`core_top` 的 `l2_l1d_req_wdata/wstrb`）必须按 `addr[4]` 把数据和掩码放进半区的高/低 16 B**（`addr[4]=1` 时 `wdata={data,128'b0}`、`wstrb=0xFFFF_0000`）。只用 `addr[5]` 会让 0x..10/0x..30 两个 beat 落到 0x..00/0x..20，把同一脏行先前写的 16 B 覆盖掉 —— L1I 失效后从 L2 重取就得到错误指令（`m3_fencei_selfmod` 曾因此非法指令）。细节见 `l2_bus.md` §3「写端口粒度契约」。

**`fence.i` 的前后端契约（I-83）**：LSU 的 clean 只保证「L2 有新指令」；`fence.i` 之后**已取到/已重命名**的旧指令还必须被 squash 并从 `fence_pc+4` 重取。这一步在前端/rename：`retire` 把提交的 `fence.i` 报成低优先级 W1 flush 源（`flush_ctrl` 的 `SRC_FENCEI`，kind=10，pc=`fence_pc+4`），由既有 flush 广播清 issue/exec/LSU/rename 并按 tag 截断 ROB，`pc_gen` 从 `fence_pc+4` 重取；同时保留 `fe_fence_i_flush_o`/`bpu_fence_i_o` 单拍脉冲驱动前端 L1I tag sweep（`frontend.md` §3.1）与 BPU 定向失效。L1D clean → `fence_done` → `fence.i` 退休 → flush 广播 + L1I sweep → 重取，这条次序是 self-modifying code 正确性的完整链。


### 5.3 命中延迟 2 拍（`L1D_FASTHIT`）与 store→load 顺序不变式（I-15）

**两档时序**（`openpif_params_pkg::L1D_FASTHIT`，0 = 3 拍 / **1 = 2 拍**）：

| 档 | A 级（I1） | B 级（E1） | C 级（M1） |
|---|---|---|---|
| `0`（基线，逐拍等价） | 发 tag 读（8 way 常读） | tag 比较得 way → **发数据读**（地址含 way） | 数据到，`ld_rsp_*`，load 完成 |
| `1`（2 拍） | 发 tag 读 **且** 发 lane0 数据读（地址**不含 way**） | tag 比较得 way → **8:1 way mux 出数**，驱动 `ld_e1_*` 快口（同拍唤醒/前递） | 同一条结果打一拍后照旧给 `ld_rsp_*`，load 完成/写回**不变** |

要点：
- **`ld_rsp_*` 的拍位两档都不变**：`L1D_FASTHIT=1` 只是多一条 B 级快口（`ld_e1_valid/hit/off/nbytes/win`），
  load 的 LQ/ROB 完成仍在 `M1` ⇒ 出错面被限制在"提前一拍广播同一条结果"这一条组合路径上。
- **lane0-only 变体**：lane0 的数据读提到 A 级；lane1 保持 3 拍（它是省面积变体：第二读口不跟着加宽 8 倍）。
  全 way 变体在 `rtl/lsu/openpif_l1d.sv` 的 `ld_e1_valid_o[1]` 处留了同构接口。
- **读口 0 的两类用户互斥**：A 级 lane0 读与"lane1 跨 16 B 窗口高半"的 B 级读都要 port0 ⇒ `b_need_port0`
  在那种拍不受理新的 lane0（判据只看 `cmp_*_q` 寄存器，不看 grant ⇒ 不成组合环）。
- 跨 16 B 窗口的 lane0：低半来自 A 级读、高半仍由 B 级 port1 读，两半都在 `M1` 齐 ⇒ 快口对 xwin 关闭。

**I-15（store→load 顺序）在 2 拍档下的重证**：

1. FAST 档 lane0 的数据读在 **I1 的时钟沿**，读到的是该沿**之前**的阵列内容 ⇒ 比 3 拍档早一拍，
   "在 I1 沿之后才写入阵列"的 store 不在数据里（阵列 `WR_BYPASS=0`）。
2. 能 drain 的 store 必须**已提交**；提交要求所有更老指令退休 —— 包括这条仍在 `E1` 的 load
   ⇒ 同拍 drain 的 store 一定**更老**（不存在"更年轻 store 写入需被 load 忽略"的反向情形）。
3. SQ 项要等 `wb_ack`（在阵列写之后 ≥1 拍）才释放 ⇒ 该 store 在 load 的 `E1` 拍必然仍在 SQ 里
   ⇒ 转发 CAM 本拍**必命中**（`fwd_hit_e1`）或**要求重放**（`fwd_rpl_e1`）；两者都让快口不广播，
   而 `M1` 的 `fwd_hit_m1`（= `E1` CAM 的寄存）仍优先于 L1D 数据。
4. 同字写旁路：`E1` 用"上一沿写"、`M1` 用"当沿写"，两者的差异只可能来自同一 cache 行同字的 store
   ⇒ 由 2/3 的 CAM 兜住（所以 `E1` 快口值可以比 `M1` 的 L1D 数据更新一拍，这是**正确**的方向）。
5. 结论：2 拍档不引入新的"读到旧值"窗口；唯一新增的组合路径（tag 比较 → 8:1 mux → ECC → 对齐 →
   唤醒）只影响时序，不影响可见值。

**验证（本节新增项）**

| 项 | 位置 | 断言/检查 |
|---|---|---|
| `I-15` 时钟沿断言 | `rtl/lsu/openpif_lsu.sv`（`i15_hz`，`ifndef SYNTHESIS`） | `store` 的 RMW 整字写拍 ∩ `E1` load 同 cache 行同字**同字节** ⇒ `fwd_hit_e1 \|\| fwd_rpl_e1` 必须为 1；否则 `$error`。载体信号 `st_wr_pulse_o/st_wr_sw_o/st_wr_be_o/st_wr_tag_o` 由 L1D 提供（断言/PMU 用，无时序负载） |
| `[e1]` 快口监控 | `verification/tb/unit/lsu/tb_lsu_top.sv` | 逐拍机检：① 排除类（转发命中/需重放/跨页/成对/nc/FP/AMO/store/无数据/目的 preg=0）绝不置位；② 本拍广播的 `{tag,preg,data}` 必须在**下一拍**被该 lane 的 `M1` 完成项逐位复现（打印 `fires` / 逐位复现成功数 / `bad`） |
| TE1 定向用例 | 同上 | 同址 8 B store → 提交 → 等 `l1d_st_r` 后**紧跟**一条同址 load（把 load 的 A 级读压在 store 整字写的前一拍），断数据必须等于新值；并断言 `i15_hz` 计数 **>0**，证明真压到最紧窗口而不是"碰巧躲开" |
| 逐拍等价 | `run_coremark.sh --dut rtl --iters 10` | `L1D_FASTHIT=0` 时 i10/crc/score 与分支点**逐位相同**（1,836,547 / `0xfcaf` / 5.4450） |
| 性能 | 同上 | `L1D_FASTHIT=1`：i10 **1,771,384（−3.55%）**、`crc 0xfcaf`、`retired` 不变；`[lu] gap_hist` 众数 **2→1**（`gap1=268,947`，基线 `gap2=270,285`） |

## 6 MSHR 与 refill

字段：`valid,id[3:0],pa_tag[PA_W-1:6],set[6:0],victim_way[2:0],state[2:0],waiter_vec[63:0],is_store,merge_pending,wb_pending,pf,amo_lock,retry[1:0]`；hit-under-miss 恒开，MSHR 满只在 `E2` 末 stall 该 LQ 项（不阻塞其它 hit）并计 `evt_mshr_full`。

| 状态 | 动作 | 出口 |
|---|---|---|
| `IDLE` | 等待分配 | `ALLOC`（同拍写 set/victim/pa_tag） |
| `ALLOC` | 脏 victim 压 writeback buffer；发 `probe`（别名） | `REQ` |
| `REQ` | 向 L2 发读（§15 仲裁） | `WAIT` |
| `WAIT` | 等同 `pa_tag` 的新 miss 合并进 `waiter_vec` | `FILL` |
| `FILL` | 4 拍写 data 阵列（`word_idx` 0..3），同拍写 tag+ECC | `MERGE`/`WAKE` |
| `MERGE` | store miss：SQ 中该行有效字节（≤4 条）合并入 fill | `WAKE` |
| `WAKE` | 广播 `waiter_vec`（1 拍），清 LQ `replay`，唤醒 IQ | `IDLE` |

writeback buffer 4 项经 `l1d_l2_wr` 每 2 拍吐 1 行（4×16 B beat），全满则 `ALLOC` 阻塞；AMO 目标 miss 时先 `REQ→FILL` 再在 `amo_lock` 下 RMW，避免“边取边改”。

## 7 Store-to-load forwarding

`st_fwd` 在 `E2` 对 48 项 `pa[PA_W-1:4]` 做 CAM（与 tag 比较并行），命中数据在 `M1` 经字节级 mux 与 L1D 数据共用对齐器，**零额外延迟**；转发条件全满足：同 16 B 窗口、`addr_valid&&data_valid`、`load_bytes ⊆ store_bytes`（字节粒度、不要求同宽）、store 老于 load、store 非 `sc`、PMA 允许（`nc=0`）。
> **程序序规则**：转发源必须是**最年轻的重叠 store**；若存在比所选覆盖项更年轻且与 load 有字节重叠的 store，则抑制转发并 replay（等待最年轻的阻塞 store），不得用较老覆盖项的数据。
>
> **`@spec-invariant`（I-172，程序序序号的半窗）**：老化比较 `lsu_is_older(a,b)` 用
> `(b−a)` 的模差判方向，只在真实距离 `< 2^(SEQ_W−1)` 时正确。LSU 里两个受约束的量：
> 1. **未退休项之间**：head/tail 都在 ROB 窗口内 ⇒ 距离 `≤ ROB_INFLIGHT_MAX = 128`；
> 2. **LQ 项 ↔ 新 store**：LQ 项必未退休 ⇒ 距离同上有界（128）；
> 3. **SQ 项 ↔ 新 load**：**没有 ROB 上界** —— committed 但未 drain 的 store 已退出
>    ROB，seq 冻结，而 head 继续前进（MMIO/慢写/写在 miss 后面的 store 可滞留任意久）。
>    实测 CoreMark i1（默认配置）该距离最大 **577**，旧 `SEQ_W=10`（半窗 512）因此把
>    本该转发的 store 判成"更年轻"，load 直读 L1D 旧值 ⇒ 首个架构分歧
>    `pc=0x8000022a`，CRC 错。
> 取值推导：`SEQ_W=16` ⇒ 半窗 32768。第 3 条本身无界，故另加**年龄护栏**：当
> `po_base − oldest_undrained_sq_seq ≥ 3/4·半窗（24576）` 时，LSU 禁止任何 load 在 M1
> 完成/转发（改为 replay 等该 store）并禁止注入 AMO；释放条件 = 该 store drain 完成
> 或换到更年轻的 drain 候选（年龄回落）。于是被采信的任意比较满足
> `distance ≤ 24576 + 128 = 24704 < 32768`。改 `SEQ_W` 必须同步：① 本不变量；②
> `openpif_lsu_pkg` 的 `@spec-invariant(I-172)`；③ `openpif_lsu.sv` 的 `PO_EP_W`
> （epoch 覆盖 ROB head 9 bit 之外的进位）。


| store\load | 1 B | 2 B | 4 B | 8 B | 非对齐 load / 跨两条 store |
|---|---|---|---|---|---|
| 1 B | F | R | R | R | R |
| 2 B | F | F | R | R | R |
| 4 B | F | F | F | R | R |
| 8 B | F | F | F | F | R |

`F`=同拍转发；`R`=replay：`M1` 不写回，置 `replay` 与 `wait_sq_idx`，待该 store `wb_ack` 后从 8 项队列重发；`replay_cnt≥3` 改为 IQ 处阻塞至该 store 提交（防活锁）；`nc`/Device 不转发，直连总线并串行化。

## 8 依赖预测与原子指令

MDP：256 项，`index=hash(load_pc)`，项 `{valid,set_mask[7:0],conf[1:0],conservative}`；store 在 `E1` 解析地址时登记 `set=hash(store_pc)&7`（32 项环形缓冲）并回填相关 load 项；发射时若 `set_mask ∩ 更老未解析 store 集合 ≠∅` 则不早发；`conservative=1`（冷启动/逐出/溢出/`mhint.NO_SPEC=0`）→ `set_mask=0xFF`，等全部更老 store 地址解析（保守回退：宁少投机、不产错值）。

预测失败（store 地址解析 CAM 命中 LQ 中更年轻的已完成 load）→ 置 `evt_mem_violation`，从该 load 的 `rob_tag` 起走 `E1` flush（与 mispredict 共用 9 拍恢复）并训练；同一 load 连续 2 次失败 → `conservative=1` 保持 4096 拍。

> **RTL 现状（2026-11-19 审计，RtlAlignCandB；2026-11-21 补 I-82）**：MDP 尚未落地，当前由 **IQ MEM 分区
> 的保守门**（`rtl/issue/openpif_iq.sv` `STORE_ORDER=1`）保证正确性：**读旧值型访存**
> （`load` 以及 `AMO/LR/SC` 的读）不得越过"仍在 IQ 里、尚未发射的 store"；谓词
> `block(i) = ∃j(valid_j ∧ store_j ∧ po_j < po_i) ∧ (¬store_i ∨ amo_i)`，`po` 为 dispatch
> 16 bit 顺序键。AMO 在 decode 里 `is_store=1`（写侧），旧门只挡 `!is_store` 时年轻 AMO 的
> 读旧值会越过尚未进 SQ 的更老 store（I-82：`amoswap.w` 读到 0 而非 `0x80000000`）。
> 已进 SQ 的 store 地址在发射拍由 AGU 算好，lsu 的
> load→SQ CAM 负责转发/重发（`openpif_st_fwd`）。
> 要按本节实现 MDP，缺三块结构（缺一不可）：
> 1) **store→LQ 反向 CAM**：lsu 只有 load→SQ 的转发 CAM，没有"store 发射时找更年轻
>    已发射/已完成 load"的比较器（需要 LQ 地址+seq+size 的并行视图与年龄比较）；
> 2) **从 load `rob_tag` 起的 flush 源**：`openpif_lq` 的 replay 只在 load **未完成**
>    时有效（I-2/I-4：completed 的项不再重发），已写回的 load 只能靠 flush 重放；
>    lsu 目前只有 `flush_*_i` 输入，没有输出 mem-violation 重定向；
> 3) **MDP 预测器**（256 项 `{valid,set_mask,conf,conservative}` + 32 项 store 环）与
>    `mhint.NO_SPEC` 门控；现在保守门是常量 1，不随冷启动/连续失败变化。
> `MDP_EN` 不能只靠关掉 `STORE_ORDER` 实现：load 可能在更老 store 发射前就已写回，
> 没有 (1)(2) 就会静默读到旧值（i1 的 I-30 实测过 0x800034c0 读到 0x4b8a 而非 0x4bac）。

AMO 在 `openpif_amo` 内完成 RMW，占写口 2 拍（`M1` 读、`M1+1` 写），必须独占发射；可缓存页在 L1D 内 RMW（`amo_lock` 防逐出），不可缓存/Device 或 `pbmt=IO` → 读-算-写三段总线事务，原子性由 CIU exclusive 通道保证（手册 §7.3.3），期间阻塞 LSU 不再发射。

> **as-built（2026-11-24，I-156 排查）**：上面这条"不可缓存/Device AMO 走 CIU exclusive 三段事务"**尚未实现**
> （见 `rtl/lsu/openpif_lsu.sv` 的 `@agent-caution`）：nc 页的 AMO 目前按普通 nc store 路径把 `sdata`（rs2）
> 写出去、不做 RMW；`rd` 仍拿到 nc 读回的旧值。因此**显式标成 IO/NC 的地址不能当作 AMO 目标**（ISA 语义
> 要求的三段总线事务属后续 wave）。
> **排查记录（`ISA_IMAC` / `check_amomaxu_w`）**：历史 4729 拍失败是"AMO 回读 ≠ max/min 结果"。在**当前树**上
> 无法复现：RTL 的 `.W` 无符号 RMW 与写回通路在三个层次都验证正确——(a) `verification/tb/unit/lsu/tb_amo` 的
> `AMO.MAXU/MINU.W` 有/无符号对照（把 `MAXU` 写成有符号比较 → 3 条红）；(b) `tb_lsu_top` T8b/T8c 端到端
> （rd 旧值 + 内存回读；同样变异 → 1 条红）；(c) 在官方 TB 上用测试**自己的地址/取值**（scratch `0x102F0`、
> `0x7391bd71` vs `0x48ecbbf1`）跑定向 ELF：`a3`（旧值）与 `a4`（回读）都等于旧值。该用例当前停点已前移到
> `srb`（XTheadMemIdx store，`0x8000_293c`，cause=2，属 I-135 未实现部分），AMO 判据不再可达。

| 操作 | 语义 |
|---|---|
| `LR` | 本地监测器置 `EXCLUSIVE`，记录 LR 访问的**字节集合** `{8 B 粒度, 粒度内偏移, size}`；同时向 CIU 登记全局监测器 |
| `SC` | 本地 `EXCLUSIVE` 且 `SC 字节集合 ⊆ LR 字节集合`（同一 8 B 粒度）→ 写 L1D、`rd=0`；否则不写、`rd=1`（不算异常） |
| 清除 | `SC`（成败均清）、**比该 LR 更年轻**的同 hart 同 8 B 粒度 store、他核同 line 写（监听）、trap/`xret`、`sfence.vma`、写 `satp`、`fence.i`；**分支误预测不清**（非架构事件，清了会让合法 LR/SC 序列随机伪失败） |
| 不可缓存页 | 需本地+全局监测器同时通过 |

**保留位的年龄门（I-83，实现约束）**：同 hart 的 store 清保留时必须带**程序序比较**——
`sdc(老) ; lr.d ; … ; sc.d` 是合法序列，`sd` 已退休、要等 drain 完成后才真正写 L1D，
其写回**晚于** LR 的 `M1`；若无条件按"同 8 B 粒度"清位，就会把更年轻 LR 的保留清掉，
SC 必失败（实测 `m2_amo` 的 L1 序列：`sd retire cyc1133 / lr.d cyc1134`，drain 晚到）。

- 实现：`openpif_amo` 保留 `resv_seq_q`（置位那条 LR 的 `seq`），清位条件改为
  `st_wr_valid && gran_hit_st && lsu_is_older(resv_seq_q, st_wr_seq_i)` —— 只有**更年轻**
  的写才清；更老/等 seq 不清。`st_wr_seq_i` 由 LSU 用**被写那条 SQ 项的 `seq`** 给出
  （`st_done_own` 与 `dr_nc_ack` 都要求匹配当前 drain 项，故 `sq_dr_entry.seq` 在此刻可信；
  不匹配任何 drain 项的迟到 nc 完成不参与）。
- 优先级：`resv_clear`（SC 成败/trap/sfence）> `resv_set`（LR）> store 清位。同拍
  set + store 时**置位优先**：正在 M1 的 LR 一定比任何 drain 中的 store 年轻
  （drain 项已退休，LR 尚未），那次 store 不可能清掉它的保留。
- 单元：`verification/tb/unit/lsu/tb_amo.sv` "T-age"（更老不清 / 更年轻清 / 异粒度不清 / 同拍
  set+更老 store 保留存活）；去掉年龄比较（变异）后 2 条变红。

**保留位的"中间 store 可见性"（I-83b）**：ISA 要求 LR 与 SC 之间只要出现**同 8 B 粒度**
的 store（普通 store / AMO 都算），SC 就失败。但这些 store 的"实际写"要等提交后 drain，
比 SC 的 `M1` 检查晚 ⇒ 只看 `st_wr_valid`（drain 应答）不够。实现：LSU 侧保留 LR 的
`{pa[PA_W-1:3], seq}` 影子，SC 的 `M1` 再看 SQ CAM —— 存在「比 LR 年轻、比本 SC 老、
同粒度」的有效项就作废命中（`resv_hit_eff = resv_hit && !sc_iv_st`；SC 自己的项 seq 相等，
`lsu_is_older` 为 0，不会自废）。单元：`tb_lsu_top` T43a（普通 store）/T43b（AMO）。

**SC 之后紧邻的同地址 load（I-83c）**：SC 的 SQ payload 是**操作数**，新值/成败在 LSU
覆盖表里 ⇒ `openpif_st_fwd` 不能让 SC 项做数据转发；但也不能把它排除在候选外（那会
"既无转发也无 replay" ⇒ 直读 L1D 旧值）。实现：SC 项进 `cand`/`overlap` 但**不进**
`covered`，于是强制 replay 等该 SC 项 `wb_ack` 后从 L1D 重读。单元：`tb_lsu_top` T42c；
变异（还原 `!sq_sc_i` 排除）后该条变红并读到旧值。

**重放等待的活性（I-15，已修）**：LQ 的重放等待原来是"等到 store `wb_ack` 或 fill 事件
才清"，一旦**等待目标的 ack 事件发生在登记之前**就会永久等待：load 在 `E1` 从 SQ CAM
看到覆盖它的 store（`wsq_q=K`），但 `wb_ack` 可能在 `E1` 与 `M1` 之间就完成（实测
`X … wait_sq=4` 而同 idx 的 `W` 早 3 拍发生），此后事件不再出现 ⇒ 该项卡到 ROB 头、
退休停摆。三条修法（都在本 wave 落地）：

1. **登记时的"目标已消失"检查**：LSU 在 `M1` 登记 store-wait 时看 `sq_cam_v[wsq]`；
   目标已不在 ⇒ 通过新端口 `rpl_set_nowait_i` 只置 `replay_pend`、不置 `waiting`，
   下一拍立刻重发重新判定（`tb_lq` T-nowait 覆盖）；
2. **flush 清等待**：flush 之后**存活项**（比 flush tag 更老）的等待目标可能已被杀
   （它等的 SQ 项未 drain 就消失），统一清 `rpw/rpb`，让其回到可重发状态；
3. **两条 SIM 活性断言**：I-14（`blk_o` 不得 >4K 拍常高）与 I-15（任一 `replay_pend &&
   waiting` 项必须在 8K 拍内被满足或被清除，超时报错并指出"目标的 ack 已经发生过"）。

**保留集 = 字节集合（LSU-05，已修）**：ISA 的保留是 LR 访问的**字节集合**，不是宽度。
`openpif_amo` 记录 LR 的 `{8 B 粒度, 粒度内偏移 resv_off_q, size}`，SC 命中判据

```text
resv_hit = resv_valid && 同 8 B 粒度 && sc_lo >= lr_lo && sc_hi <= lr_hi
```

于是 `LR.D(8 B) → SC.W(4 B)` 同地址成功、`LR.W → SC.D` 同地址失败、`LR.W @+0 → SC.W @+4`
（不同地址）失败。单元：`tb_amo` 的 ①..⑦ 矩阵 + `tb_lsu_top` T44a（子集成功）/T44b
（超集失败）/T44c（异粒度失败）；回收宽判据（变异回"尺寸一致"）后 T44a/`tb_amo` 多条变红。

**清除条件只认架构事件（LSU-05b，已修）**：`resv_clear` 原来直接取 `flush_valid_i`，
把**分支误预测**也算了进去。实测 `m2_amo_ext` E5（`lr.d.rl … sc.w.rl`）在两次 redirect
之间被清掉保留位 ⇒ SC 伪失败（tohost=0x50001）。现判据：

- `flush_arch`：冲刷点在 6 项退休窗口内（`flush_tag - rob_head < 6`）——W1 侧的
  trap/中断/`xret`/CSR/`sfence`/`fence.i` 都是 retire 期重定向，被冲刷指令必在窗口内；
- `flush_kill_lr`：`flush 点比 LR 老`（LR 自己被冲刷）⇒ 保留位必须作废，防止错误路径
  的 LR 泄漏到架构路径；
- `sc_chk_v`：SC 自身成败（且被同拍 flush 杀掉的 SC 不参与）。

单元：`tb_lsu_top` T44d（误预测式 flush 不清 ⇒ SC 成功）/ T44e（窗口内冲刷点清 ⇒ SC 失败）。

**L9 停摆的根因（原判"exec/scoreboard 丢失唤醒"不成立）**：字节集合判据打开后
`m2_amo` 的停摆点其实是 **ROB 头 `ld` 已发射但永远拿不到数据**，有两条独立成因，都在
LSU 侧：

1. **异常 AMO 被压进 `amo_q`**：非对齐 AMO 在 AGU 当拍就判 fault，架构效果只有陷阱，
   但旧实现无条件入队；trap flush 的 tag 就是它自己，`lsu_tag_younger` 是严格小于 ⇒
   不清自身。该项带着 `wait_sq` 永久重放，`amo_busy` 从此刻挡住**所有**新访存发射，
   ROB 头的 load 发不出去（实测 `[lsu-amo-stuck] pc=0x80000f4c`）。修法：
   `amo_push = accept && rmw && !cand.fault`。
2. **异常 store 留在 SQ 转发 CAM 里**：同一颗 misaligned `amoswap.d @+4` 的 SQ 项
   覆盖 `0x3000..0x3007`，其后 `ld 0(DATA_BASE)` 与它部分重叠 ⇒ `st_fwd` 置 replay、
   等它的 `wb_ack`；而异常 store 永不 drain、它的 SQ 项又因同 tag 的 trap flush 不被
   清（严格更年轻比较）⇒ load 永久 `waiting`（实测 tag=187 pc=0x80000f5c 连续 3 次
   replay 后进入 `replay_blk`）。修法：SQ 的 CAM 视图 `cam_valid = valid && !fault`
   （异常 store 既不做转发源，也不做 replay 等待目标）。

两条都修后 `m2_amo` PASS（cycles=2591, retired=1522）、`m2_amo_ext` PASS（581/227）。
结构性兜底：`openpif_rob.sv` 新增 SIM 断言"**ROB 头就绪项必须在 4096 拍内退休**"
（只看头项已就绪，不用"退休数不涨"，避免低 IPC 误报）；LSU 侧另有 `+lsu_wd` 打开的
`amo_q`/发射口长期不动的现场打印（正常回归不带该 plusarg，不打印）。

**NC 同址 store→load 保序（I-93，已修）**：`st_fwd` 原来把 nc store（`!sq_nc_i`）与
nc load（整块 `!ld_nc_i` 门控）都排除，于是 nc 同址写后读完全没有约束：nc load 直接
读 L2，可能早于更老的 nc store 的 `WN` ⇒ 读到旧值（`m5_axi_full` tohost=0x30001
ERR_ORDER）。现按 PMA 域隔离比较：nc load 只与 nc store 比（可缓存的仍只看可缓存
store），重叠即 replay、等该 nc store 的 `wb_ack`（`WN` 已被 L2 接受）后重发读总线；
nc load 永不做 SQ 数据转发。单元：`tb_st_fwd` 11b/11c/11d。

## 9 内存序

| 规则 | 强制机制 |
|---|---|
| 同地址 RAR/RAW/WAR/WAW | 每 PA 唯一映射到一个 `set/way`；L1D 单写口按序更新；MESI 所有权在 CIU 串行化 |
| 不同地址 store→store | SQ 按 `sq_commit_ptr` 老化、每拍 1 条写 L1D，天然保序 |
| 不同地址 store→load | RVWMO 允许重排，仅 `rl`/`fence` 禁止 |
| `fence pred,succ` | `fence_barrier` 计数器（4 项）：(a) `I1` 拦住更年轻 mem op；(b) 等更老 store `wb_ack`（L2/CIU 已响应＝达 point of coherence）；(c) 等更老 load `completed`；三者齐备才放行 |
| `fence.tso` / `fence.i` | 同 `fence rw,rw` 但 `succ` 只等 store 秩，允许 W→R / 等全部 store `wb_ack` → **L1D clean-all（§5.2：全部脏行写回 L2 并排空）** → L1I 按 PA 范围无效（不可判定则全无效）→ 清 `ibuf`/loop buffer → 重取。缺 clean-all 时 L1I 回填会从 L2 读到旧行（self-modifying 用例取回旧指令） |
| `aq`/`rl`（AMO/LR/SC） | `rl` 在该 op 前插单侧 barrier；`aq` 在其 `wb_ack` 前不放行更年轻 mem op；复用同一计数器 |
| `SYNC` / `SYNC.S` | 分别：等更老 store `wb_ack`+load 完成、不广播 / 额外向 CIU 发 `sync_req` 等 `sync_ack`（手册表 6.2） |
| `SYNC.I` / `SYNC.IS` | 分别为 `SYNC` / `SYNC.S` + L1I 全无效 + 流水线重取 |

队列满时 `W1` 不提交新的 fence/SYNC，已提交指令的退休不受阻。

**排空判据（实现约束，I-12）**：屏障只等**更老的**访问。「更老」= 屏障位于 ROB 头时
已经退休的项——因为退休严格按程序序，任何 `committed` 的 store 必然老于屏障。RTL 判据
`sq_bar_ok = !sq_dr_v && !st_if_q`（`sq_dr_v` = SQ 中存在 `valid && committed && !wb_ack`
的最老项；`st_if_q` = L1D 写口有在途请求），并要求 `lq_all_done && !pipe_busy &&
!nc_busy && !ncwb_vld && !ncld_pend && !l1d_mshr_full`。

**不能用「SQ 全空」**：屏障自己是 ROB 头时，SQ 里必然可能留着**更年轻的未退休 store**
（它们不能 drain——只有 `committed` 项才写 L1D；而要提交又必须先等屏障退休）⇒
`sq_empty` 永远不成立，形成死锁（实测 `m1_store_mix` 的 `sb; fence` 循环：屏障状态停在
`sq_cnt=1 dr_v=0 lq_done=1 pipe=000`，退休冻结 1227）。`sq_empty_o` 导出给 `ex_sys` 的
`drain_ok_c` 与 `bar_done` 是**同一判据**，两者不得分叉。SIM 侧有 I-12a（ack 拍不得仍有
已退休未写回项）与 I-12b（屏障 >64K 拍的活性看门狗）。回归用例：
`verification/tb/unit/lsu/tb_lsu_top.sv` T37（store 在途时屏障 ack，含 store 到新行的 fill+重试）与
T38（更年轻未退休 store 不得阻塞屏障）。

## 10 CMO 与 cache 维护

`openpif_cmo` 为串行化引擎：执行前 drain SQ（§9），**停止 stride 预取**（手册 §7.5.2），完成后重新训练；`cbo.*` 受 `menvcfg.CBZE/CBCFE/CBIE` 门控，权限不足 → 非法指令（cause 2）。

| 操作 | L1D | CIU/L2 |
|---|---|---|
| `cbo.clean` / `cbo.flush` / `cbo.inval` | 写回保持 clean / 写回后 invalid / invalid（丢脏） | `CleanShared` / `CleanInvalid` / `MakeInvalid`（`ARDOMAIN=01,ARLEN=3`） |
| `cbo.zero` | 分配（no-fetch）+ 写 64 B 零 | 仅在其后写回时 |
| `dcache.cpal1/cval1` / `icache.*` | 仅 L1 作用域 / 转发 `openpif_l1i` inval 口 | 无 / 需要时广播 `IALLS` |

**行类 CMO 的地址口径（review M8，2026-12-12）**：`th.dcache.cpal1/cpa/ipa/cipa` 的 rs1
按定义是 **PA**，`th.dcache.cval1/cva/iva/civa` 是 **VA 类**（`spec/ip/cmo.md` §2「地址」
列），MUST 先做 VA→PA 翻译再动作。本核没有 CMO 的翻译通路（§1.2 的 `openpif_cmo_va`
不存在，MMU 也没有与 LSU 并行的空闲翻译口）⇒ `openpif_ex_sys` 在**分页真的生效**时
（`satp.MODE != Bare` 且当前特权 != M；M 态不受 satp 约束）把这 4 条（以及 I 侧
`icache.iva`，见 `frontend.md` §3.2）判**非法指令**（cause 2，`mtval` = 编码），并且
**不发起 L1D/CIU 单行操作、也不排空**。PA 类与 set/way（`csw/cisw/isw`）在分页下行为
不变。缺陷条目 = `DEF-M8-CMO-VA-PA`（`reports/review/m8-cmo-pa-20261212.md`）：
代价 = VA 类行 CMO 在分页下不可用，收益 = 不再"清错物理行 + 误清同数值 PA 的在飞项"
还宣称成功。

## 11 异常

优先级链：`misaligned` → `page fault` → `PMP access fault` → 总线 `access fault`（页错时尚无 PA，PMP 无法求值）。

| 场景 | cause | `mtval` |
|---|---|---|
| load 非对齐 / access fault / page fault | 4 / 5 / 13 | 故障 VA |
| store、AMO 非对齐 / access fault / page fault | 6 / 7 / 15 | 故障 VA |
| 取指侧（ITLB/PTW）page fault / access fault | 12 / 1 | 故障 VA |

非对齐：由 `mxstatus.MM`(bit15) 门控——`MM=1`（复位值）硬件拆成两个 16 B 窗口访问（≤8 B 且不跨窗口单次），`MM=0` 一律 cause 4/6（`spec/ip/csr.md:157`：MM 是非对齐访问**使能**）；跨 4 KB 直接 cause 4/6（不拆页，避免双翻译与权限歧义）；**AMO（RMW）/SC 非对齐一律 cause 6，LR 是取数型原子访问 ⇒ cause 4**（m2_amo M4/M5 向 ISS 对拍的口径）；拆分访问不保证原子（RVWMO 允许）。`mtval` 一律写 VA（手册表 5.2），PTE 走查中的 PMP 失败按原请求类型报 5/7/1；L2 在退休后才返回 error 时按手册 §5.2.3 走非精确路径（`mip` 上报，不加长 SQ 占用）。

**NC/Device 访问必须自然对齐**：`nc_path` 的 beat 只有**一个自然对齐的 8 B 块**（§15），无法像可缓存 load 那样拆两拍再重组，所以 `pa[2:0] + nbytes > 8` 的 NC 访问在**发射口**就按 cause 4/6 报（`mtval` = VA；实现见 `rtl/lsu/openpif_lsu.sv` 的 `cand_nc_blk_f`，重放路径同口径重算），**绝不静默零填充**。整数 size 只有 1/2/4/8，`pa[2:0] < nbytes` 恰是"自然对齐"且 `off+nbytes ≤ 8`，故「`pa[2:0] + nbytes > 8`」与「跨自然 8 B 块 / 非自然对齐」互为**充要**——不存在 `off+nbytes == 8` 却非自然对齐的整数访问（`4+4`、`2+2+…` 都要求 off 是 nbytes 的倍数）。这与既有「NC 跨 4 KB 直接 cause 4/6（不拆页）」同一口径；`mxstatus.MM` **不影响**该判定（`MM=1` 的拆分承诺只覆盖 `c=1` 的可缓存整数访问，手册对 Device 的非对齐访问本身允许 trap）。

## 12 MMU

```text
LSU(入口 2 load/1 store；实测 load 1/cycle、store 1/4cycle) ─┬─ DTLB 48 全相联 ─┐
L1I fetch           ─┴─ ITLB 32 全相联 ─┴─ L2 TLB 1024(8-way×128) ─ 2×PTW ─ L1D/L2 ─ 内存
```

权限合成 `final = min(PTE.RWXU, PMP.RWX)`（手册 §6.2.3 步骤 3）；`M` 态忽略 PTE 权限位但仍需 `V`；`Bare` 直走 PMA；`SUM/MXR/MPRV` 按标准。Svnapot：`pte.N=1` 且 `ppn[3:0]=…1000` → 64 KB 连续区（手册表 6.3），TLB 项存 `napot`、CAM 对 `vpn[3:0]` 屏蔽比较，其他 `N` 编码 → 13/15。Svpbmt：0=PMA(sysmap)、1=NC（不缓存/幂等/弱序）、2=IO（不缓存/非幂等/强序）、3=保留→page fault，仅 `menvcfg.PBMTE=1` 生效。Svinval：`sinval/hinval.vma/gvma` 入 4 项队列按 `{va,asid,vmid,global}` 失效三级 TLB，`sfence.w.inval` 排空，`sfence.inval.ir` 额外要求指令侧完成。

**翻译使能**：`translate_en = (satp.MODE ≠ Bare) && (eff_priv ≠ M)`。`eff_priv = MPRV ? MPP : prv`，所以 M 态 + `MPRV=1` + `MPP=S` 的数据访问**仍翻译**（MPRV 的定义），而普通 M 态的取指与访存一律直通物理地址（M 态只有 PMA/PMP，没有页表）。判据在 `openpif_itlb`（用真实 `prv`：取指不受 MPRV 影响）与 `openpif_dtlb`（用 `eff_priv`）各一份，`M` 态漏判会让「M 态写 satp」立刻把取指推进 page walk（代码页通常没有 M 态的页表映射）。

**数据侧另有两处必须与 `translate_en` 同源**（取指侧仍用真实 `prv`）：

1. **Sv39 canonical 判定**（`openpif_agu.canon_fault` → cause 13/15）：只能用 `eff_priv`。用真实 `prv` 时，M 态 + `MPRV=1` + `MPP=S` 的非 canonical 数据 VA 会被截断成 39 位当作合法 VA 翻译（读回错误数据、不报 13/15）。
2. **跨 4 KiB 拆分资格的 VA 侧 PMA 判定**（`openpif_lsu` 的 `cand_nc_va`）：只在 Bare 下有意义。分页时 `agu_va` 不属于物理地址空间、永远落不进 sysmap 段（默认 Device）⇒ 若仍用它判「不可拆」，**所有分页下的跨页访问**都会被误报 cause 4/6，而实际应拆成两笔（两半各自翻译，可落在不同 PA）。分页生效时 nc/mmio 由翻译后 PA 的属性（DTLB attr + `pa_pma_*` 复核）决定。

| 层级 | 延迟（cycle） | 依据 |
|---|---|---|
| ITLB/DTLB 命中 | 0 额外（同拍 PA+属性） | 全相联 CAM 在 `E2` 内完成 |
| L2 TLB 命中 | 3 | 手册 §6.2.2（第 53 页） |
| PTW 单级（PTE 在 L1D / L2 命中 / 到 DRAM） | 5 / 13 / 13+L2 miss 等待 | `E1` 发+`E2` tag+`M1` data+2 拍 FSM；L2 命中取 12（§3 +10~14）；DRAM 与 load miss 共享 MSHR |
| Sv39 / Sv48 冷启动 | 3×13+5≈44 / 4×13+5≈57 | [INFERENCE] 以 L2 命中 12 为设计点 |

L2 的 tag/data latency 由 `mccr2` 配置（手册 §7.4.4：tag 1~5、data 1~9），表中取 tag=2、data=4；`l2_bus` 以 `l2_lat_i` 参数化、仿真 `+l2_lat=` 覆盖；PTW 仲裁 `dtlb` 优先，其余 round-robin。

A/D 采用硬件置位（`menvcfg.ADUE=1`，等价 `Svade=0`）：叶子 PTE 的 `A=0`（任意访问）或 `D=0`（写/AMO/SC）时先对 PTE 地址执行 `AMO.OR` 置 `A|D`（单原子操作避免丢位），经 `ptw.pte_wr` 走 L1D AMO 通路；成功则 TLB 项按 `A=1,D=1` 填写并继续，失败按原请求报 5/7（`mtval`=原 VA）；`ADUE=0` 时不置位、直接报 13/15。TLB 命中不再检查 A/D，故清位须伴随 `sfence.vma`（标准语义）。

## 13 PMA / PMP

PMA：`openpif_pma` 输出 `{c,so,shareable,idempotent,r,w,x,wa,io}`，源为 sysmap 8 段（4 KB 对齐，区间外默认 Device `so=1`，手册 §6.1.1/§6.1.3），可被 `pte.pbmt` 覆盖。

| 属性 | LSU 行为 |
|---|---|
| `c=1,so=0` | 进 L1D，可预取/投机/转发 |
| `c=0,so=0` | 旁路 L1D（`nc`），不预取不转发，load 可投机 |
| `so=1`（Device/强序） | 旁路，逐条串行（1 outstanding），不投机、不预取；不可放指令/页表（手册 §6.1.1） |
| `idempotent=0` | 禁止 `cbo.zero` 与任何推测性读 |

PMP：16 项（可配 8/32/64），OFF/TOR/NAPOT，粒度 4 KB，无 NA4（手册 §6.4.1）；检查点 `E2`（与 tag 并行）与 PTW 每级 PTE 读（手册 §6.2.3 步骤 1）；无匹配项时 `M` 放行、`S/U` 报 access fault，`L` 锁定项对 `M` 同样生效；PMP 违规与总线 error 共用 cause 5/7，来源记入核内错误寄存器供 `mcer` 区分。

预算登记（I-60）：本节新登记两个模块——`openpif_sysmap`（8 段 CSR + NAPOT mask + 8:1 读 mux，260 ps / 8 级，继承其消费者 `openpif_mmu_pma` 的口径）与 `openpif_l2_nc`（L2 单拍 NC 旁路，180 ps / 7 级，继承 `openpif_l2_arb` 的 L0 口径），均在 `spec/design/timing_budget.json`。

## 14 8 流 stride 预取

| 事件 | 条件 |
|---|---|
| 触发 / 训练 | L1D load miss 且与已有流同 4 KB 页但 stride 不同 → 新流（表满替换最旧）；连续 2 次同 stride → `conf=2`，一次不符 `conf-1`，到 0 关闭 |
| 发射 | `conf=2` 且 `\|stride\|≤32` line（手册 §7.5.2）；每次 `degree` 条（`MHINT.D_DIS` 2/4/8/16，默认 4） |
| 节流 | MSHR ≥12/16 暂停；预取队列 4 项满丢最旧；L2 请求背压 2 拍暂停该流 |
| 丢弃 | 跨 4 KB（手册 §7.5.4）；非 cacheable/Device；CMO 期间全停（§10）；`sfence.vma`/写 `satp` 清表；被需求访问命中（absorb，计 `evt_pf_useful`） |
| 关闭 | `mhint.DPLD=0` |

预取走 MSHR `pf=1` 槽位，不占 LQ、不产生异常（响应错误静默丢弃）。

## 15 L1D ↔ L2 接口

| 通道 | 宽度 | 协议 |
|---|---|---|
| `l1d_l2_req` | `{valid,type[2:0],pa[PA_W-1:6],id[3:0],attr[2:0],cacheable}` | valid/ready，1 条/拍（与 L1I 共 2 条/拍由 `SpecL2Bus` 仲裁） |
| `l1d_l2_rsp` / `l1d_l2_wr`+`_wr_ack` | `{valid,id,data[511:0],ecc_ok,err[1:0]}` / `{valid,pa,data,be[63:0],type}`+`{id}` | 整行单拍返回，`err`=总线错误；4×16 B 吐写回，ack 即 `wb_ack` |
| `l1d_l2_sync` / `_cmo` / `l1d_l1i_inval` | `{valid,shareable,ack}` / `{valid,op[1:0],pa,ack}` / `{valid,pa_range}` | `SYNC.S`/`SYNC.IS` 定序；CMO 广播；`fence.i`/`icache.*` 转发 |

`type`：`RD_FILL/WR_WB/AMO/CMO/SYNC/NC_LD/NC_ST`；id 空间 16 与 MSHR 一一对应（写回复用高 2 bit），严格按 id 配对、禁止跨 id 乱序（`SpecL2Bus` 保证同 id 顺序）。

**id 划分（LSU 侧固定）**：`0` = L1D `RD_FILL`（L2 从端回同 id）；`1` = 核心 NC_LD/NC_ST（`openpif_lsu_nc_path` 的 `NC_ID` 默认值）；`2` = **PTW probe 的 NC 读**（`u_ptw_nc`，`NC_ID=2`）。三条请求在 LSU 内按 `L1D fill > 核心 nc > probe nc` 仲裁，共用同一 `l1d_l2_req` 口；响应按 id 唯一回投（`l1d_l2_rsp` 的 id 字段必须原样回显，§5.1 依赖它）。probe 的 NC 读**不分配 L1D MSHR、不填充行**。

**NC beat 的宽度口径**：`NC_LD`/`NC_ST` 一拍承载**一个自然对齐的 8 B 块**（`pa[3]` 落在 16 B 窗口的哪半由 L2 选 lane，块内偏移 = `pa[2:0]`），因此 NC 访问**不得跨 8 B 边界**——跨块/非自然对齐的 NC 访问在发射口即 cause 4/6（§11），`nc_path` 收不到这种请求（其 SIM 护栏 A3「NC 访问不得越出 8 B 块」因此是被硬件强制的不变量，而非依赖运气成立）。

## 16 PMU

| 事件 | # | 计数点 | 事件 | # | 计数点 |
|---|---|---|---|---|---|
| load-use stall | 3 | `I1` 源未就绪拍 | DTLB/ITLB/L2TLB miss | 9/10/11 | miss 判定拍 |
| L1D load/store miss | 4/5 | `ALLOC` 拍 | PTW busy | 12 | walker 非 `IDLE` |
| MSHR full / 转发失败 replay | 6/7 | `E2` 无空 MSHR stall / `replay` 置位 | 预取发出/有用、CMO busy | 13/14/15 | `pf_req`、absorb、`cmo_done=0` |
| mem violation flush / SC 失败 | 8/16 | `evt_mem_violation` / `sc_succ=0` | fence/SYNC stall、ECC 18/19 | 17/18/19 | `fence_barrier` 非空、`M1` 纠正/poison |

## 17 单元验证

TB（`verification/testcases/unit/lsu/**`、`verification/testcases/unit/mmu/**`，参考模型 `lsu_ref.py`）：

| ID | 用例 | 观测点 |
|---|---|---|
| U-01/02 | 双 load 同拍不同 set；forwarding 4×4 尺寸×4 对齐 | 数据独立正确；`fwd_hit`/`replay` 与模型一致 |
| U-03/04 | 非对齐（跨 16 B/跨 4 KB/AMO）；16 miss 后 hit-under-miss | cause 4/6 与 `mtval`；`evt_mshr_full` |
| U-05/06 | store miss + 2/4 条 store 合并入 fill；AMO 9 类×W/D 与 LR/SC 成败 | 行内容逐字节一致；`rd`、`amo_lock` 释放 |
| U-07/08 | fence rw,rw / r,r / w,w / tso；SYNC 4 变体 | 监视器记录的到达顺序；`sync_ack` 握手 |
| U-09/10 | cbo 四类 + dcache.cva/cpal1；Sv39/Sv48 走查与大页未对齐 | 行状态、CIU 请求类型；`pa`/cause/级数 |
| U-11/12 | A/D 硬件置位（两 hart 并发 AMO.OR）；Svnapot 64 KB、PBMT NC/IO/3 | PTE 无丢位；`attr` 与旁路行为 |
| U-13/14 | PMP 16/64 项、TOR 边界、L 位、M 态；sfence/sinval 次序 | `pmp_ok`/cause；TLB 命中集合 |
| U-15/16 | 2 walker 并发（DTLB 优先）；ECC 注入 1/2 bit | 走查完成顺序；数据/`mip`/poison refill |
| U-17/18 | VIPT 别名（`VA[12]≠PA[12]`）；预取 8 流正负 stride 与跨页 | 无假命中、synonym 失效；`pf_req` 不越 4 KB |
| U-19 | L1D↔L2 握手：背压、id 复用、写回 buffer 满 | 无丢请求、无重复 fill |
| U-20 | PTW probe 命中：**脏行**（刚 store 未写回）直接读行内新值；同线另一 8 B 各自独立 | `verification/tb/unit/lsu/tb_l1d.sv` T10、`tb_lsu_top.sv` T39a：新值正确、**0 次 L2 请求 / 0 次写回 / 0 次 fill** |
| U-22 | fence.i clean-all：多行写脏 → 全部写回（地址/数据逐拍核对）、干净行不写回、done 后 `dirty_any=0`、无脏行时 ≤4 拍；SYNC 通道不触发 clean | `verification/tb/unit/lsu/tb_l1d.sv` T12、`tb_lsu_top.sv` T40a/b；变异（去掉 clean 项 / 去掉 done 的排空条件）分别让 T40b(3 条)/T12(6 条) 变红 |
| U-21 | PTW probe miss：转 L2 的 `NC_LD` 用**独立 id=2** 返回 8 B；不占 MSHR/不 fill；命中/miss 都可被等待不丢弃 | `verification/tb/unit/lsu/tb_l1d.sv` T11（miss 后核心 load 仍能正常 refill）、`tb_lsu_top.sv` T39b/c（`l2 id=2` + `NC_LD` + 数据逐字节正确 + `nc_ld_cnt` 不变） |

SVA（内嵌各模块）：A-01 LQ/SQ 分配顺序与 `rob_tag` 单调；A-02 store 仅 `committed` 后写 L1D；A-03 MSHR id 唯一且 fill 只写登记的 `{set,way}`；A-04 `fwd_hit` 数据等于 store 写入后的 L1D 值；A-05 `fence_barrier` 非空期间无更年轻 mem op 到 L1D；A-06 `nc`/Device 不产生 L1D 分配；A-07 同一 PA 最多一个有效 way；A-08 `sc_succ` 当且仅当监测器 `EXCLUSIVE` 且地址匹配；A-09 单 bit 注入纠正后写回值等于原值；A-10 trap/flush 后监测器回 `IDLE`。

## SRAM wrapper 生成链的位宽不变量（I-172 同源，2026-11-24 补）

`rtl/mem/*` 的 wrapper 全部由 `utils/gen_sram.py` + `rtl/mem/sram_inventory.json`
**生成**（`rtl/mem/tmpl/*.sv.tpl` 是唯一手写源）。除行宽/掩码外，本轮补一条同类不变量：

- **地址位宽必须由 `depth_per_bank` 推导，不得在模板里写死。**
  `gen_sram.py` 现为每个宏提供 `%(addr_msb)s` / `%(addr_n)s`（= `$clog2(depth_per_bank)`）
  与 `%(w_msb)s`（= `width-1`）；模板一律用占位符。
  事故（I-178）：`wrap_bpu_ubtb.sv.tpl` 曾把 `rd_addr_i/wr_addr_i` 写死 `[5:0]`（深度 64），
  把清单 `depth_per_bank` 改成 128 后**第 7 位被端口静默截断** ⇒ uBTB 每 64 项别名一次
  ⇒ `fe_stream_check` 的 `uop-stream` 不变量在 cycle ≈2981 违例（拿到邻块目标改道）。
  修法即上面两条占位符 + `openpif_ubtb.sv` 的 L0BTB_INV 扫掠计数器按 `IDX_W` 切片。
- **改几何只允许**：改 `sram_inventory.json`（`depth/depth_per_bank/width/write_mask_granularity_bits/size_bits`）
  → `python3 utils/gen_sram.py` → `python3 utils/gen_sram.py --check`（判据：`files=80`、
  `sim.f/synth.f` 交集 0、无禁用 token）。**禁手改生成物。**
- 现有 uBTB 行（512 项档，已合）：`depth 512 / depth_per_bank 128 / width 72 /
  write_mask_granularity_bits 72 / size_bits 36864`；256 项档为 `256/64/73/73/18688`（历史口径）。
- **口数由宽度参数派生（as-built，2026-11-25 已合入主树）**：
  落地内容：`sram_inventory.json` 的 `ports.r/w` 支持**符号引用**（`params_snapshot` 里的参数名，
  由 `gen_sram.py: resolve_ports()` 解析）；`rtl/mem/tmpl/wrap_{fe_ibuf,fe_loopbuf,freelist_int,
  freelist_fp,rat_int,rat_fp}.sv.tpl` 的端口维度改用 `%(rd_msb)s`/`%(wr_msb)s`/`%(addr_msb)s`/
  `%(w_msb)s`/`%(rd_ext_msb)s`；新增清单字段 `tap_reads`（RAT 的 32 个固定地址 tap）。
  `python3 utils/gen_sram.py --check` 在 6 宽与 8 宽两档均 `OK files=80 交集=0`。
  已核对主树：`sram_inventory.json` 的 `FE_IBUF.ports.r` 已是 `"CORE_WIDTH"`、`FE_LOOPBUF.ports.w` 亦为 `"CORE_WIDTH"`。下列阵列口径：
  `FE_IBUF`（读口 = `CORE_WIDTH`）、`FE_LOOPBUF`（写口 = `CORE_WIDTH`）、
  `FREELIST_INT/FP`（读/写口 = `CORE_WIDTH`）、`RAT_INT/RAT_FP`（`r` = 32 tap + 2/3×`CORE_WIDTH`，
  用 `tap_reads: 32` 让生成器推外部口数）、`IQ_*`（写口 = `DISP_W`）；
  引擎位宽（I-cache/L2/PRF/ROB/LQ/SQ 行宽）与宽度无关，仍按各自几何口径。
  改宽度档 = `params_pkg` + 清单 `params_snapshot` + `gen_sram.py` **同一批**，
  否则 RTL 端口与 wrapper 端口错位，工具只会静默截断。

## 18 未决项

| 项 | 状态 | 处置 |
|---|---|---|
| L1D 8-way VIPT 与手册 OpenPif 的 2-way PIPT 不同 | 已决策（`architecture.md` §4） | 保持；对软件不可见 |
| PMP 违规 `mtval`：手册表 5.2 写 VA，RISC-V 亦允许 PA | 已决策 | 写 VA；与 `SpecSystem` 对齐后回写 interface |
| `mhint.D_DIS` 默认 degree | 暂定 4 line/次 | M1 用 CoreMark 扫 2/4/8 |
| PMU 事件号 3~19 与 `SpecSystem` 的 `mhpmevent` 分配 | 待对齐 | 冲突以 `SpecSystem` 为准，本文只定语义 |
| NC/Device AMO 三段事务原子性 | 依赖 CIU exclusive | M2 与 `SpecL2Bus` 联合验证 |
| 跨 4 KB 非对齐访问选择 / `sinval` 队列深度 4 | 暂定 | 前者若 ACT4 要求拆分则改双翻译双访问；后者不足扩到 8（接口不变） |

## 19 向量访存（RVV S3）

> 落地：`rtl/lsu/openpif_lsu_vec_mem.sv`（组引擎）、`rtl/lsu/openpif_lsu_vec_intf.sv`
> （元素→组适配）、`rtl/mmu/openpif_lsu_dtlb_ports.sv`（DTLB 共享口）、
> `rtl/lsu/openpif_lsu_vmem.svh`（接线与阻塞）。默认 `ENABLE_RVV=0` 时整条通路
> 无请求（`vec_blk` 恒 0），标量路径逐位不变。

### 19.1 请求通路

```
vle/vse（定序器 openpif_vec_mem，元素粒度、单飞）
   → openpif_lsu_vec_intf（元素→组：be=(1<<EEW)-1、wdata 低位）
   → openpif_lsu 的向量组口（≤VEC_MEM_GROUP_BYTES=16 B + be[15:0]）
   → openpif_lsu_vec_mem（组表 FIFO → DTLB 共享口 → L1D 读/写口）
```

组口（`openpif_lsu` 端口，valid/ready 握手）：`vec_req_we_i`、
`vec_req_va_i[VA_W]`、`vec_req_nbytes_i[4:0]`（1..16）、`vec_req_wdata_i[127:0]`、
`vec_req_be_i[15:0]`、`vec_req_elem_idx_i[7:0]`；响应 `vec_rsp_valid_o` /
`vec_rsp_ready_i`（每受理一次**恰好**回一次）：`vec_rsp_rdata_o[127:0]`、
`vec_rsp_be_o[15:0]`、`vec_rsp_elem_idx_o[7:0]`、`vec_rsp_fault_o`、
`vec_rsp_cause_o[4:0]`、`vec_rsp_tval_o[VA_W]`、`vec_rsp_fault_boff_o[3:0]`
（组内首个出错字节偏移，定序器据此算 `vstart = elem_idx + boff/EEW`）。

### 19.2 DTLB：共享端口 2（不加第 4 口）

向量翻译复用 DTLB 的 store/AMO 端口（端口 2），优先级
**scalar 在途 > scalar 本拍 store > 向量**；向量在途用独立的 `vec_os_*` 记录
（按 `resp_tval` 归属），并在**响应拍撤掉 `req_valid`**（DTLB I-5），避免
"pend 已清 + ready=1"造成同 VA 重复查找。选择共享而非第 4 口的理由：面积/时序
最省（无新 CAM 阵列），且向量访问本来就串行化在标量静默窗口内；代价是标量
store 与向量翻译互斥（性能，非正确性）。

### 19.3 组表 / 拆拍 / 顺序

- **按组分配，不逐元素分配 LQ/SQ 项**：组表深度 `VEC_MEM_GROUPS`（缺省 2），
  一条向量访存指令的元素计数留在定序器；表项在其响应被取走后复用。
- 每次组访问拆成 **≤2 拍**：分界 = min(组尾, 16 B 窗口边界, 4 KiB 页边界)；
  第二拍必为窗口对齐地址，跨页时单独再翻译一次（最多 2 次翻译/组）。
- 组按程序序串行处理（FIFO、单飞）；受理拍要求标量访存子系统静默
  （`vec_env_idle`：无 E1/M1 在飞、无 nc/AMO 窗口、SQ 无已退休未写回项、
  无在途写口/CMO），受理到响应之间 `vec_blk` 阻塞新标量发射与 LQ 重放。
  调用方契约：该向量访存指令已是程序序最老（ROB 头），因此不存在"更老的
  未提交 store"需要转发；更年轻的标量访存在窗口内被挡住。
- L1D 端口：load 只用 **lane0 读口**、store 用唯一写口；标量优先，
  向量只在标量本拍没有该口请求时占用。miss/ECC 不可纠错沿用标量的
  `fill_done` 唤醒后重发（同一 PA，不再翻译）。

### 19.4 异常与 vstart

| 情形 | 响应 |
|---|---|
| DTLB 页故障 / 访问故障 | `fault=1`，`cause` = DTLB 给的 13/15（load/store page），`tval` = 故障 VA |
| 首拍故障 | `be=0`、`boff=0`（组起点即故障元素） |
| 第二拍故障 | 前缀字节照常回传（`rdata`/`be` 只含已成功字节），`boff=首拍长度` |
| nc/IO 页（PMA cacheable=0） | access fault：load 5 / store 7（见 19.6） |

前缀数据回传是"fault→vstart 重入"的前提：fault 元素之前的元素必须保持已写回，
重新执行从 `vstart` 开始，不得重做已完成的元素。

### 19.5 参数（`rtl/common/openpif_params_pkg.sv`）

| 参数 | 值 | 含义 |
|---|---|---|
| `VEC_MEM_GROUP_BYTES` | 16 | 组口宽度（= VLEN/8）；组内不跨 16 B 窗口 |
| `VEC_MEM_MAX_ELEMS` | 128 | `vl` 上界（VLEN/SEW × LMUL 的最小 SEW 情形） |
| `VEC_MEM_GROUPS` | 2 | 组表深度（≥2，保证 enq/deq 同拍不撞同一项） |

### 19.6 限制

- 只支持 **可缓存**（PMA cacheable=1）页；nc/IO 的向量访问报 access fault
  （与标量 AMO 在 nc 上未实现 RMW 同口径，见 §8 末注）。Device 向量的完整支持
  待 PMA 侧统一口径。
- 对齐：任意对齐均支持（内部拆拍）；RVV 允许非对齐访存，本实现不为此报 cause 4/6。
- 指令级（vle/vse/slide/gather）的译码/派发与 `openpif_vec_mem` 接线属
  RvvM4Impl 的 S3/S5 集成；本节的 LSU 侧以元素组口为边界。

### 19.7 验证

| 用例 | 内容 |
|---|---|
| `verification/tb/unit/lsu/tb_lsu_vec.sv` | 组引擎 + DTLB 共享口（L1D 行为模型）：对齐/跨窗/跨页、掩码 store、首拍/次拍页故障（前缀 + boff）、nc fault、miss→fill 重发、响应背压与组表排队/反压、DTLB 端口抢占、3 拍翻译在途保持、恰好一次响应 |
| `verification/tb/unit/lsu/tb_lsu_top.sv` VEC1..VEC4 | 真 LSU + L1D + L2 模型：冷行填充后组读、掩码写后回读、跨窗、向量在飞时标量 `issue_ready=0` 且完成后恢复 |
| `verification/tb/unit/core/tb_core_vmem.sv` | 真核（L1D/L2/DTLB/PTW + AXI RAM）：cacheable 组读、掩码写回读、跨窗、非映射地址 → access fault 5/7 + tval/boff、fault 后恢复、恰好一次响应、在飞时标量发射阻塞 |
| 等价性 | `ENABLE_RVV=0`（默认）：组口请求恒 0、`vec_blk=0` ⇒ 参考 TB 全量例逐例 cycles 不变 |

## 接口变更请求

1. `uop_t` 增补 `amo_aq`/`amo_rl`（1+1）、`fence_pred[1:0]`/`fence_succ[1:0]`（2+2）、`fence_tso`/`fence_i`（1+1）、`is_cmo`/`cbo_op[2:0]`（1+3）：`serializing` 单比特无法区分 fence 的 pred/succ 集合与 CMO 子类型，LSU 无法在 `I1` 正确设置 barrier。
2. `interface.md` §2 参数表补充 `ITLB_ENTRIES=32`、`DTLB_ENTRIES=48`、`L2TLB_ENTRIES=1024`、`PTW_NUM=2`、`L1D_ASSOC=8`、`PREFETCH_STREAMS=8`、`MSHR_WB=4`、`REPLAY_Q=8`。
3. `ROB` 项增加 `sq_idx[5:0]`（store 提交定位）与 `mem_wait_ack`（fence/SYNC 完成判据）。

## 实现偏差（LSU AMO/LR/SC，2026-11-18）

| 项 | 规格 | 实现 | 说明 |
|---|---|---|---|
| AMO 新值写入 SQ | SQ 原地更新 | **top 侧覆盖表**（≤ROB_W 项：idx/data/skip，SQ 项离队时释放） | SQ 阵列仅 2 个写口且分配时一次写入；覆盖表在 drain/forward 读取时替换 data/skip。牺牲一个 E1→E2 mux，换取零 SQ 端口扩张 |
| LR 状态 | LQ 项内 | LQ wrapper 外 1-bit `lr_q` 影子（分配置位、flush 清零），`rd_is_lr_o` 输出 | 保持 LQ 打包宽度 161 b 不变 |
| nc/Device AMO | 需 CIU 独占事务 | **未实现**（走 nc store 路径，无 RMW），已在 `openpif_lsu.sv` `@agent-caution` 与计划 W4-E 记录 | 需单独波次或 PMA trap |
| SC 失败 | 返回 1、不写 | M1 判定 `rd=~resv_hit`，drain 写/跳过；8 B 粒度 + 字节集合包含（LSU-05），同粒度且年轻于 LR 的 store 失效；架构 flush（trap/xret/sfence/satp/fence.i）清、分支误预测不清 | TB T9/T9b/T13/T44 覆盖 |

> **as-built（2026-12-12，取代 I-121 的「退化实现」记录）**：XTheadCmo 21 条已具备真实
> 执行面 —— 整表 `dcache.call/ciall/iall` 走 L1D 维护引擎（op 8/0/4），`th.l2cache.*`
> 走 CIU 整表 CMO，行类 `dcache.cpa/cva/ipa/iva/cipa/civa/cpal1/cval1` 走 L1D 单行引擎
> （含 L2 子操作），`icache.iall/ialls/ipa/iva` 复用 `fence.i` 的序列化点做 L1I 单行/
> 整表失效，`csw/cisw/isw` 走 set/way 引擎。**唯一未闭合的语义点**是 VA 类行 CMO 的
> 翻译（`DEF-M8-CMO-VA-PA`：分页生效时判非法指令，见 §10 的「行类 CMO 的地址口径」）。
> `i101_cmo`/`m3_cmo` 仍只证明译码合法与数据不破坏；真实执行面的判据是 `cmo_addr`
> （地址送达）、`l2cmo` 与 `m3_xt_sync`。

> **屏障 load 侧判据（2026-11-24，I-141）**：`fence`/`sync` 的 load 侧完成条件 = **更老的 load** 完成（屏障只在 ROB 头完成，故更老指令必已退休），「等未退休 store 的 `wb_ack`」那类重放项**不属于**屏障依赖（`bar_exempt`），否则必然自环；`all_done_o`（AMO release 用）语义不放宽。
