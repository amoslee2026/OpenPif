// openpif_lsu.sv — LSU 顶层：发射仲裁、AGU、LSQ、store 转发/replay、L1D、nc 旁路
//
// 职责
//   1) 2 lane 发射（Mem IQ -> I1），AGU 生成地址并判定跨 16 B 窗口 / 跨 4 KB /
//      AMO 非对齐 / FP 8 B 非对齐；load 进 LQ、store 进 SQ（memory.md §3 §4）；
//   2) load 走 I1（AGU/DTLB + **L1D tag 口请求**）-> E1（forward CAM，对齐 L1D 的
//      B 级 tag 比较/way 选择）-> M1（L1D C 级数据 + 数据选择/扩展/写回/异常）。
//      **三级流水**（原 E2 空级已删除，见 I-14）：L1D 的 A/B/C 三级分别落在
//      I1/E1/M1，因此 load 从受理到写回广播只有 2 拍，load-use 距离 3（原 4）。
//      store 在 SQ 内等退休后每拍 1 条 drain 到 L1D 或 nc 旁路（`D-05`）；
//   3) store-to-load forwarding 命中走 `openpif_st_fwd`；未命中但存在更老重叠 store
//      时 replay（等该 store `wb_ack`）、L1D miss 时等 `fill_done` 后重发；
//      `replay_cnt>=3` 后由 LQ 拉 `blk_o` 在 I1 保守阻塞（memory.md §7）；
//   4) fence/SYNC/CMO：`bar_pending` 期间停发新访存；`sq_bar_ok`（无**已退休**
//      未写回的 store + 写口无在途）&& `lq_bar_ok`（屏障感知的 load 侧判据，见
//      openpif_lq 的 `bar_exempt`）&& !pipe_busy && !mshr_busy 时给出 done
//      （memory.md §9 §10）。不能用"SQ 全空"：更年轻的未退休 store 不参与本次排空。
//   5) L2 端口按 memory.md §15 复用：id 0 = L1D fill，id 1 = NC_LD/NC_ST；
//   6) AMO/LR/SC（memory.md §8 §11）：AMO 类先在 `openpif_amo` 内做 RMW 读出旧值
//      （走 lane0 的 load 数据通路，复用转发/L1D/重发），新值经"覆盖表"在 drain 时
//      写回；LR 置 8 B 粒度 reservation，SC 在 M1 判定命中（rd=~hit）后由 drain
//      决定写或跳过；**LR 是取数型原子访问 ⇒ 非对齐 cause 4**，AMO/SC 报 cause 6；
//      `.aq` 在自身存储写回应答前阻塞更年轻访存发射，`.rl` 等更老 store 写回与所有
//      load 完成。
//   7) PTW 只读 probe 口（memory.md §5.1）：L1D 任意状态（含脏行）行内直读；
//      miss 走专用 NC 读通道（L2 id=2），不占 MSHR/不填充行；核心永远优先，
//      probe 每拍至多 1 次、可被等待、不丢弃；
//   9) RVV S3 向量访存（memory.md §19）：`openpif_lsu_vec_mem` 把定序器的元素组
//      请求转成 L1D 访问（≤2 拍 / 组，跨窗/跨 4 KiB 内部拆），翻译共享 DTLB
//      端口 2（`openpif_lsu_dtlb_ports` 的 vec 口）；受理要求标量内存子系统静默，
//      占用窗口内 `vec_blk` 阻塞新标量发射。默认 `ENABLE_RVV=0` 时无请求。
//   8) FP 访存（fpu_vector.md §4）：`flw/fld` 与整数 load 共用 LQ/重发/L1D/异常通路，
//      区别只在 M1 结果格式（flw 高位全 1 NaN-box）与"不走整数 store 转发"；
//      `fsw/fsd` 与整数 store 共用 SQ/drain 通路，数据取自 `fp_st_data_i`（FP PRF
//      第 4 读口，本拍至多一条 FP store）；FP load 的写回另给 `wb_is_fp_o` +
//      `fp_ld_data_o` 供 wb_arb 路由到 fw0/fw1。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位/同步释放 `rst_n_i`；valid/ready/bar 状态全 flop。
//
// 关键不变量
//   I-1 只有 `valid && ready` 的 lane 才分配 LQ/SQ；结构满则 `issue_ready=0`
//       （不分配半项）。replay 重发不重新分配（`is_replay`）。
//   I-1b LSQ 索引由 rename/dispatch 分配（`issue_lq_idx_i`/`issue_sq_idx_i`，与
//       `cmt_sq_idx_i` 同源）：本模块只按给定索引落位并校验真实空闲，不再自选
//       最低空位，因此退休释放的就是分配的那一项。`lq_free_o`/`sq_free_o`/
//       `sq_free_vec_o` 是次态余量（含本拍分配与释放），供 rename 反压。
//       ready 只在 `issue_valid_i` 有效时看该索引，避免残留索引拖住 ready。
//   I-2 **I1 是唯一可停顿点**（L1D tag 口未授予时 `issue_ready` 拉低，IQ 保持该 op
//       与操作数；nc 通路忙时 E1 保持），E1/M1 每拍前进。因此 L1D 两拍响应与流水
//       固定对齐：请求在 I1 发（L1D A 级）、比较在 E1（B 级）、数据在 M1（C 级），
//       stall 不丢 rsp。见 I-14。
//   I-14 【三级流水】E1→M1 直连（无 E2 空级）。理由：load-use 是当前最大执行级
//       瓶颈（`noissue` 的 90.8% 卡在 in-flight load）。L1D 是 A/B/C 三级固定延迟，
//       把请求前移到 I1 后响应正好落在 M1，M1 的完成/写回/异常判定全部原样保留。
//       代价（权衡过）：① 发射 ready 多了 L1D 授权的组合路径（A 级仲裁）；
//       ② 被 flush 打死的 load 也已在 I1 发出请求（浪费一次 tag 口，不影响正确性：
//       响应拍 m1_vld 为 0 或槽已死即丢弃，与"E1 请求 + E1 被打死"同源）；
//       ③ store 转发 CAM（E1）与 L1D 数据读（B 级）同拍，比原来晚一拍 —— 不变式
//       「SQ 项至少存活到它自己的写回拍」保证仍能转发/重放（见 I-15）。
//   I-15 store→load 顺序：L1D 的 B 级数据读反映的是**本拍开始**的阵列内容，而
//       forward CAM 也在本拍（E1）看 SQ。故"某个更老重叠 store 在 ≥ 本拍才写入"
//       时 CAM 必然仍能看到它的项（SQ 项由 `wb_ack` 释放，而 `wb_ack` 在 L1D 写入
//       之后）⇒ 命中的一律转发、未确认数据的一律 replay，load 不会读到旧值。
//   I-3 只有 `committed` 的 SQ 项才 drain（A-02）；跨 16 B 窗口 store 拆两拍写，
//       第一拍置 `lo_done` 不释放。
//   I-4 nc/Device 同一时刻只有一笔在途（`nc_gate`），保证 MMIO 强序语义
//       （memory.md §13 `so=1` 逐条串行）。
//   I-5 PA 一律来自 `openpif_dtlb`（I-104）：Bare 模式 = 零扩展 VA；分页时 =
//       翻译结果（含页故障映射）。翻译在 I1 组合完成（命中同拍），未命中时
//       发射口保持 valid 直到响应；同拍两条 store 因 DTLB 只有 1 个 store 端口
//       而串行化（`issue_ready_o[1]` 在 lane0 占端口 2 时为 0）。
//   I-6 flush 按 rob_tag 清年轻项，且优先于同拍其它更新。
//   I-7 FP load 绝不走整数 store 转发（`st_fwd` 的 `ld_no_fwd_i`）：存在更老重叠
//       store 时一律 replay 等其 `wb_ack`，之后从 L1D 重读；`is_fp` 随 op 贯穿
//       E1/M1 并由 LQ 的 `fp_q` 影子在重发时恢复（ECC/uncorrectable miss 走同一
//       replay 通路，因此格式与 `is_fp` 都不丢失）。FP store 数据只在发射拍采样
//       `fp_st_data_i`，之后随 SQ payload 不变。
//   I-8 每拍至多一条 FP 访存（单 FP 发射口/FP PRF 读口，fpu_vector.md §4 §5），
//       故 `fp_ld_data_o` 是单总线：`wb_is_fp_o` 至多一位有效。
//   I-9 E1 只有在"空"或"本拍放行（`e1_go`）"时才接受新 op；被 `e1_hold` 停住的
//       op 不得被覆盖（否则 LQ 项悬空）。`e1_free` 必须由 `e1_go` 而非 `e1_hold` 构成。
//   I-10 L1D 写口同一时刻只有 1 笔请求在途（`st_if_q`），`sq_dr_ack` 必须与登记的
//       (SQ 项, 跨窗半字) 一起匹配；L1D 对每个被接受的写请求恰好回 done 或 miss
//       （miss 由 drain 重发），不能用"当前 drain 项 + 任意 done"应答（会重复 ack
//       并吞掉后续 store）。
//   I-11 nc load 在 nc 通路忙时进保持寄存器 `ncld_pend_q`（M1 不停顿），并在其有效
//       期间由 `nc_gate` 挡住新的 nc 发射，保证同一时刻仅 1 笔 nc 事务；`bar_done`
//       也要等它发完。
//   I-13 fence.i 的完成包含 **L1D clean-all**（memory.md §5.2）：fence 通道 ack 之前
//       全部脏行已写回 L2 并排空（`l1d_clean_done`），否则 L1I 失效后的回填会从 L2
//       读到旧行。只在 fence 通道（fence.i / 共路的 fence.tso）拉起，SYNC 不变。
//   I-12 屏障排空只覆盖**更老的**访问：`bar_done` / `sq_empty_o` 用 `sq_bar_ok`
//       =（无 `valid && committed && !wb_ack` 的 SQ 项）&& !st_if_q，**不是** SQ 全空。
//       屏障自己是 ROB 头时 SQ 里可能长期留着更年轻的未退休 store（它们不能 drain，
//       又要先等屏障退休才能提交）——用 sq_empty 会死锁。SIM 侧有 I-12a（ack 拍不得
//       仍有已退休未写回项）与 I-12b（屏障 >64K 拍的活性看门狗）。
//
// @spec-ref spec/design/microarch/memory.md §2 §3 §4 §7 §9 §11 §13 §15
// @spec-ref spec/design/microarch/fpu_vector.md §4（FP load NaN-box、FP store 读口、FP load 不经整数转发）
// @spec-ref spec/design/microarch/interface.md §3
// @agent-caution nc/Device 上的 AMO（CIU exclusive 三相位总线事务，memory.md §8
//   末段）**未实现**：`nc` 页的 AMO 目前按 nc store 路径发出、无 RMW 语义；带
//   pbmt=IO/Device 的 AMO 必须由 PMA/MMU 侧 trap（或在后续 wave 补 nc RMW）。
// @agent-caution AMO/SC 的"新值 / SC 失败标记"不进 SQ 项阵列（项阵列只在分配时写，
//   2 写口全给 2 lane 分配），而由本模块的覆盖表（≤ ROB_W 项）在 drain 与 store
//   转发读项时按索引替换 data/skip；覆盖项在其 SQ 项离开队列（drain 或 flush）时
//   自动释放。因此"已出 M1、未 drain"的 AMO/SC 数量不得超过 ROB 深度。
// @agent-caution `replay_tag_o` 必须与实际重发项一致；`blk_o` 只阻塞 new-issue，
//   不得阻塞 replay，否则活锁。
// @agent-caution 老化用的 `seq` **必须是程序序**：本模块在发射拍按
//   `{ROB 头回卷位, rob_head_ext} + (rob_tag - head_tag)` 生成，不能改回"到达 LSU
//   的序号"——两条 store 可能因操作数就绪时间不同而乱序到达（更老的 store 后到），
//   到达序号会把程序序判反，store 转发与 SQ drain 都会用旧值覆盖新值（I-30）。
//   头计数 9 bit 的回卷在本模块补 1 bit epoch，得到 mod 1024 的键（半窗 512）。
// @agent-caution FP 访存依赖两条集成约定：①`fp_st_data_i` 是本拍**唯一**一条 FP store
//   的数据（FP PRF 只有 1 个 store 读口），同一拍出现两条 FP store 时 lane1 会拿到
//   lane0 的数据；②解码必须按 `LSU_OPC_LOAD_FP/STORE_FP` 置 opcode 且 `mem_size`
//   给出 flw=W/fld=D、`is_load`/`is_store` 置位（本模块用 opcode 判 is_fp）。

module openpif_lsu
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                       clk_i,
    input  logic                       rst_n_i,
    // ---- Mem IQ 发射（2 lane）--------------------------------------------
    input  logic [1:0]                 issue_valid_i,
    output logic [1:0]                 issue_ready_o,
    input  uop_t [1:0]                 issue_uop_i,
    input  logic [1:0][VA_W-1:0]       issue_base_i,
    // ---- I-206 数据侧：非 canonical VA（来自 exec 的 openpif_agu）----------
    //   `agu_canon_fault_i[l]` 已在 AGU 侧按 Sv39 生效（satp.MODE=8）门控（Bare
    //   恒 0），这里只负责**合格性**（本 lane 的候选确实就是本拍新发射的这条
    //   op）与注入 `cand[].fault`。`agu_vaddr_hi_i` = 该 64 位 VA 的 [63:VA_W]。
    //   两根线只驱动 fault/cause/tval（`cand[].va`/`pa`/DTLB 请求一位都不变）。
    input  logic [1:0]                 agu_canon_fault_i,
    input  logic [1:0][63-VA_W:0]      agu_vaddr_hi_i,
    input  logic [1:0][63:0]           issue_sdata_i,
    // CustMemIdx 的 **store 形态**：索引仍走 `issue_sdata_i`（= rs2，喂 AGU 的
    //   `idx_i`），store **数据**（编码里的 rd 域 = rs3）走本口。load 形态不用本口。
    //   见 I-135 / memory.md §8 note：数据与索引不能共用一个通路。
    // I-135 indexed-store 数据（rs3）。**端口不得带默认值**（DC 的 SV parser 报
    //   VER-721，见 spec/design/rtl_coding_constraints.md）；未接该口的实例由例化方
    //   显式接常量为 0。当前所有例化点（core_top / tb_lsu_top）均已连线。
    input  logic [1:0][63:0]           issue_sidx_i,
    input  logic [63:0]                fp_st_data_i,    // FP store 数据（FP PRF 第 4 读口）
    // PBMT 覆盖（memory.md §12：pte.pbmt=NC/IO 时覆盖物理 PMA）。I-104 起 DTLB 的
    // 响应 attr 已经包含 PMA+PBMT 合成结果（`dtlb_resp_attr_i`），本模块用它决定
    // nc/mmio；这两个口保留为**解码侧**的显式覆盖（例如将来直接在 decode 上打
    // PBMT 标记的形态）。
    input  logic [1:0]                 issue_unc_i,     // PBMT: NC
    input  logic [1:0]                 issue_mmio_i,    // PBMT: IO（Device）
    // sysmap 的 PMA 属性表（与 MMU/DTLB 同一份 `openpif_sysmap` 寄存器输出）。
    // I-104 起只用于「跨 4 KiB 拆分资格」的保守判定（见 `cand_nc_va`）；访存的
    // nc/mmio 走 DTLB 的翻译后 attr（分页时 VA/PA 的段属性可以不同）。
    input  logic [7:0][PA_W-13:0]      sysmap_base_i,
    input  logic [7:0][PA_W-13:0]      sysmap_mask_i,
    input  pma_attr_t [7:0]            sysmap_attr_i,
    // dispatch 分配的 LSQ 索引（rename 是分配者；本模块按索引落位并校验真实空闲）。
    // `uop_t` 目前没有这两个字段，先用独立 sideband；rename/issue 把 uop 里的
    // lq_idx/sq_idx 接到这两个口即可。
    input  logic [1:0][LQ_W-1:0]       issue_lq_idx_i,
    input  logic [1:0][SQ_W-1:0]       issue_sq_idx_i,
    // ROB 头扩展计数（9 bit = {wrap, tag}）：发射拍把 rob_tag 映射成程序序号
    // `seq = rob_head_ext + (rob_tag - head_tag)`，供 SQ/LQ 的老化比较使用。
    // 到达 LSU 的顺序不等于程序序（更老的 store 可能因操作数晚就绪而后到），
    // 因此不能用 LSU 自己的到达计数器（I-30：转发/写回都判反了）。
    input  logic [8:0]                 rob_head_ext_i,
    // ---- D-1：store 地址早期写口（dispatch 期；`SO_FASTPATH=0` 时接 0）------
    //   驱动侧 = core_top 的 "借用 PRF 组 7 s0 读口 + 40b 加法器" glue（见
    //   `openpif_core_top.sv` 的 `g_so_ead`）。本模块只把它透传给 `u_sq`。
    input  logic                       ead_wr_valid_i,
    input  logic [SQ_W-1:0]            ead_wr_idx_i,
    input  logic [11:0]                ead_wr_off_i,
    input  logic [4:0]                 ead_wr_nbytes_i,
    // 程序序键**由本模块算**（`po_base` 带 ROB 头回卷 epoch，core_top 无法复现）：
    //   端口只收 rob_tag，避免"两处同一公式"（D-1 第一次死锁就是这类双写）。
    input  logic [ROB_W-1:0]           ead_wr_rt_i,
    // ---- D-1 观测/确认口（core_top 的同源审计 + IQ 影子确认）----------------
    //   `po_base_o`/`ead_seq_o`：观测口 —— core_top 用 `lsu_po_seq(po_base_o, head,
    //   rt)` 算审计拷贝并与 `ead_seq_o` 逐拍对账（公式双写的机检，见 `g_so_ead`）。
    //   `so_ead_ack_*`：SQ 的**确认**（写后一拍）—— IQ 的 `has_ead` 影子改用它置位，
    //   并以 `*_view_o`（确认拍该槽视图位）做收敛断言。
    output logic [SEQ_W-1:0]           po_base_o,
    output logic [SEQ_W-1:0]           ead_seq_o,
    output logic                       so_ead_ack_valid_o,
    output logic [SQ_W-1:0]            so_ead_ack_idx_o,
    output logic                       so_ead_ack_view_o,
    // ---- mxstatus.MM（bit15）---------------------------------------------
    // 1 = 硬件支持非对齐访存：**跨 4 KiB 页**的整数 ld 拆成两拍完成（I-100b）；
    // 0 = 跨 4 KiB 直接 cause 4/6（厂商手册允许的保守实现）。
    // 非跨页的非对齐整数访存在本实现里始终允许（memory.md §11）。
    // 0 = 保守实现。**端口不得带默认值**（DC VER-721，见
    //   spec/design/rtl_coding_constraints.md）：集成侧接 `.mm_i(csr_mxstatus[15])`。
    input  logic                       mm_i,
    // ---- 数据翻译是否生效（satp.MODE=Sv && 有效特权 != M，含 MPRV/MPP）------
    //   只用于**跨 4 KiB 拆分资格**的 VA 侧 PMA 判定（`cand_nc_va`）：分页时 VA
    //   不是物理地址、也不落 sysmap，用 VA 判 nc 会把每个跨页访问都误判成不可拆
    //   （实测 MPRV 下 S 态 VA 的 8 B 跨页 load 报 cause 4）。分页生效时该项失效，
    //   由翻译后的 PA 属性（`pa_pma_*` 复核 / DTLB attr）决定 nc/mmio。
    //   Bare 下必须为 0（保持原有保守口径）。
    input  logic                       translate_en_i,
    // ---- 写回（M1 末）-----------------------------------------------------
    // I-98：`wb_dead_tag_i[t]=1` ⇔ rob_tag t 的当前在飞代已被 flush 作废
    //   （core_top 的 `wb_dead_tag_q`）。完成项必须与它相与，防止死代完成写 PRF/
    //   唤醒/完成 ROB。LSU 侧对 ncwb 保持寄存器路径同样门控（I-98 实测主通道）。
    input  logic [ROB_ENTRIES-1:0]     wb_dead_tag_i,
    output logic [1:0]                 wb_valid_o,
    output logic [1:0][ROB_W-1:0]      wb_tag_o,
    output logic [1:0][63:0]           wb_data_o,
    output logic [1:0]                 wb_is_fp_o,      // 该写回写 FP PRF（fw0/fw1）
    // 完成项的目的 preg：与 `wb_tag_o` 同 lane、同拍有效（M1 或 ncwb 保持寄存器）。
    // 上层 WB 仲裁用它写 PRF；不得由"当前发射中的 uop"推断（LSU 延迟与 replay 都会错）。
    output logic [1:0][PREG_W-1:0]     wb_dst_preg_o,
    // 纯 store 完成项标志（与 wb_valid_o 同 lane 同拍）：上层 WB 仲裁据此不写 PRF
    output logic [1:0]                 wb_is_store_o,
    output logic [63:0]                fp_ld_data_o,    // FP load 结果（flw 已 NaN-box）
    // ---- E2 提前写回（load-use 3→2）---------------------------------------
    //   M1 拍（= L1D 的 C 级响应拍）就给出**可直接消费**的整数 load 结果，
    //   比 `wb_*`（core_top 的 8 深 FIFO → w5）早一拍。上层把它接到 exec 的读口
    //   前递与 IQ 的同拍唤醒，消费者即可在 load 的 M1 拍发射（距离 3→2）。
    //   只有"数据在本拍已确定、且不需要任何补拍"的形态置位：普通 L1D 命中。
    //   miss / ECC(2 bit 错) / 跨页拆分 / 成对 load / store 转发命中 / nc / FP /
    //   AMO·SC / 死槽 / 死代 一律**不**置位 —— 它们继续走 `wb_*` 的原 3 拍通路。
    //   本口**不是**完成项：ROB 完成、PRF 写、LQ 释放仍只由 `wb_*` 表征。
    output logic [1:0]                 e2wb_valid_o,
    output logic [1:0][ROB_W-1:0]      e2wb_tag_o,
    output logic [1:0][63:0]           e2wb_data_o,
    output logic [1:0][PREG_W-1:0]     e2wb_dst_preg_o,
    // ---- 异常（M1）-------------------------------------------------------
    output logic [1:0]                 exc_valid_o,
    output logic [1:0][4:0]            exc_cause_o,
    output logic [1:0][VA_W-1:0]       exc_tval_o,
    // I-206 数据侧：`exc_tval_o` 的**高位**。只有非 canonical VA（cause 13/15）
    //   给精确值；其余异常保持 P3 的口径 = 符号扩展 `{(64-VA_W){exc_tval_o[VA_W-1]}}`。
    output logic [1:0][63-VA_W:0]      exc_tval_hi_o,
    // ---- 提交 / 退休 / flush ---------------------------------------------
    input  logic [3:0]                 cmt_valid_i,
    input  logic [3:0][SQ_W-1:0]       cmt_sq_idx_i,
    input  logic                       ld_cmt_valid_i,
    input  logic [ROB_W-1:0]           ld_cmt_tag_i,
    input  logic                       flush_valid_i,
    input  logic [ROB_W-1:0]           flush_tag_i,
    // flush 类型（`openpif_flush_ctrl.flush_kind`）：01=分支误预测，10=架构事件。
    // I-171：只有架构事件清 LR 保留位。
    input  logic [1:0]                 flush_kind_i,
    // ---- 串行化 -----------------------------------------------------------
    input  logic                       fence_valid_i,
    input  logic                       sync_valid_i,
    input  logic                       cmo_valid_i,
    // CustCmo 整表维护类型（01=call / 10=ciall / 11=iall；只在 cmo_valid_i 有效）
    input  logic [1:0]                 cmo_kind_i,
    // CustCmo 按行维护（I-595：cpa/cva/ipa/iva/cipa/civa/cpal1/cval1 的 L1D 相位）
    //   电平 req/done（ex_sys 序列化点直驱；LSU 只透传到 L1D，不占屏障通道——
    //   调用方已先经 fence/sync 通道排空）。
    input  logic                       line_cmo_req_i,
    input  logic [1:0]                 line_cmo_op_i,   // 00=clean 01=inval 10=clean+inval
    input  logic                       line_cmo_sw_i,   // 1 = set/way（csw/cisw/isw）
    input  logic [PA_W-1:0]            line_cmo_pa_i,
    output logic                       line_cmo_done_o,
    output logic                       fence_done_o,
    output logic                       sync_done_o,
    output logic                       cmo_done_o,
    // 屏障静止：无"已退休未写回"的 store，且读写口无在途项。**不是**"SQ 全空"：
    //   fence/SYNC 是 ROB 头时，SQ 里必然可能还有更年轻的未退休 store（它们不能
    //   drain，也不该被屏障等）。ex_sys 的 `drain_ok_c` 与本模块 `bar_done` 必须
    //   同一判据，否则死锁（见 `bar_done` 处注释与 memory.md §9）。
    output logic                       sq_empty_o,
    output logic                       lsu_port_free_o,
    // ---- PTW 只读 probe 口（memory.md §5.1 / §15 id=2）---------------------
    //   `ptw_probe_req_addr_i` 是 8 B 对齐字节地址；`req_ready_o` 只在**真的受理**
    //   （L1D 拿到 tag 口）时为 1，请求方保持 valid 即可，永不丢弃。
    //   `rsp_valid_o` 是单拍脉冲：命中（L1D 任意状态含脏行）或 miss 经 L2 NC 读
    //   （独立 id=2）返回；`rsp_err_o` 表示该 8 B 所在字不可纠错。
    input  logic                       ptw_probe_req_valid_i,
    input  logic [PA_W-1:0]            ptw_probe_req_addr_i,
    output logic                       ptw_probe_req_ready_o,
    output logic                       ptw_probe_rsp_valid_o,
    output logic [63:0]                ptw_probe_rsp_data_o,
    output logic                       ptw_probe_rsp_err_o,
    // ---- DTLB 翻译（I-104；3 端口，握手契约见 `openpif_dtlb.sv` I-5/I-6）----
    //   端口 0/1 = 两个 load lane，端口 2 = 本拍唯一那条 store/AMO（lane0 优先）。
    //   命中与 `req_valid` 同拍；未命中由 DTLB 保持，本模块逐拍重发。
    //   `resp_perm` 不由 LSU 消费（PMP 合成在 DTLB 内完成），故不引入该端口。
    output logic [2:0]                 dtlb_req_valid_o,
    input  logic [2:0]                 dtlb_req_ready_i,
    output logic [2:0][VA_W-1:0]       dtlb_req_va_o,
    output logic [2:0][1:0]            dtlb_req_acc_o,
    input  logic [2:0]                 dtlb_resp_valid_i,
    input  logic [2:0][PA_W-1:0]       dtlb_resp_pa_i,
    input  logic [2:0][1:0]            dtlb_resp_fault_i,
    input  logic [2:0][4:0]            dtlb_resp_cause_i,
    input  logic [2:0][VA_W-1:0]       dtlb_resp_tval_i,
    input  logic [2:0][5:0]            dtlb_resp_attr_i,
    // ---- PMP 准入（I-216；matcher 在 CSR 侧，状态只有一份）----------------
    //   本模块把 I1 候选的 PA / 宽度 / 访问类别**只读地**送出（源是 `tlb_pa`
    //   与 `issue_uop_i` 的类别位，**不读 `cand`/`i1_op`**，否则「deny → cand.fault
    //   → deny」会在变量粒度上成环）。deny 回来并入 `cand[l].fault`
    //   （与 `cand_nc_blk_f` 同址，PMP 优先级最低）。
    //   `*_chk_req_o` = 本 lane 本拍有该类访问要查（仅新发射；重放不重复查：
    //   LQ 项入队前已查过，且跨 4 KiB 拆分/成对第二遍的字节都含在首查区间内）。
    output logic [1:0]                 pmp_ld_chk_req_o,
    output logic [1:0][PA_W-1:0]       pmp_ld_chk_pa_o,
    output logic [1:0][3:0]            pmp_ld_chk_nbytes_o,
    output logic [1:0]                 pmp_st_chk_req_o,
    output logic [1:0][PA_W-1:0]       pmp_st_chk_pa_o,
    output logic [1:0][3:0]            pmp_st_chk_nbytes_o,
    input  logic [1:0]                 pmp_ld_deny_i,
    input  logic [1:0]                 pmp_st_deny_i,
    // PTW 只读 probe 的 PMP 结果：PTE 读被拒时不访问存储，直接回 err
    input  logic                       pmp_ptw_deny_i,
    // PTE 页的 PMA 结论（core_top 的 `pma_ptw_mem` = `idempotent && !so`）：
    //   1 = PTE 页属**可缓存内存** ⇒ probe 的 L1D-miss 回退必须走 L2 的**可缓存读**
    //       （`L2_RD_FILL`），否则 NC 旁路会读到"脏在 L2"的 PTE 的 DRAM 旧值；
    //   0 = PTE 页在 Device/强序段 ⇒ 保持原 NC 旁路（该段的写本来就不进 cache，
    //       NC 读即最新值；同时保留 PtwCachePath B 档 `pma_ptw_deny` 的 cause 5 口径）。
    input  logic                       pma_ptw_mem_i,
    // ---- LSQ 余量（rename/dispatch 反压信用；含本拍分配/释放的次态效果）----
    output logic [LQ_W:0]              lq_free_o,
    output logic [LQ_ENTRIES-1:0]      lq_free_vec_o,   // 1 = 该项下一拍可分配
    output logic [SQ_W:0]              sq_free_o,
    output logic [SQ_ENTRIES-1:0]      sq_free_vec_o,   // 1 = 该项下一拍可分配
    // ---- I-576：本拍 LQ/SQ **落位事件**（idx + rob_tag）------------------------
    //   `*_av & *_ar` 与 lq/sq 内部的 `mem_wr_en = alloc_valid && alloc_ready` 同源，
    //   即"这一拍真的把 (idx, tag) 写进了队列"。rename 的预留清除（①分句）必须用它
    //   **按 tag 匹配**：只有"落位的正是我预留的那个 uop"才清；旧判据 `!free_vec[i]`
    //   （以及 I-575 的"按索引 consume 证据"）分不清属主 ⇒ 别人的落位会清掉我的活预留
    //   ⇒ 索引被二次分配 ⇒ 同槽两属主（I-563b）。
    output logic [1:0]                 lq_alloc_evt_o,
    output logic [1:0][LQ_W-1:0]       lq_alloc_idx_o,
    output logic [1:0][ROB_W-1:0]      lq_alloc_tag_o,
    output logic [1:0]                 sq_alloc_evt_o,
    output logic [1:0][SQ_W-1:0]       sq_alloc_idx_o,
    output logic [1:0][ROB_W-1:0]      sq_alloc_tag_o,
`ifdef OPENPIF_CFG_TIMING
    // ---- I-640：SQ drain **释放**事件（= SQ 内部 `dr_ack_i && dr_sel_vld`）----
    //   与 `sq_free_vec_o` 的上升沿同源：这一拍该项被写回并腾出，下一拍可再分配。
    //   TIMING 档的 rename 用它给"SQ 空闲索引程序序 FIFO"（F1）入队 —— 少了这条
    //   连线，FIFO 只出不进，容量耗尽后把陈旧槽位当空闲反复分配（I-640）。
    //   PERF 档不编这条端口（保持位图仲裁，逐位不变）。
    output logic                       sq_rel_vld_o,
    output logic [SQ_W-1:0]            sq_rel_idx_o,
`endif
    // ---- replay / 保守阻塞 -----------------------------------------------
    output logic                       replay_valid_o,
    output logic [ROB_W-1:0]           replay_tag_o,
    output logic                       blk_o,
    // ---- L2 ---------------------------------------------------------------
    output logic                       l2_req_valid_o,
    input  logic                       l2_req_ready_i,
    output logic [2:0]                 l2_req_type_o,
    output logic [PA_W-1:0]            l2_req_pa_o,
    output logic [3:0]                 l2_req_id_o,
    // ARLOCK/AWLOCK：非缓存 LR/SC/AMO 的独占访问
    output logic                       l2_req_lock_o,
    output logic [63:0]                l2_nc_wdata_o,
    output logic [7:0]                 l2_nc_wstrb_o,
    input  logic                       l2_rsp_valid_i,
    input  logic [3:0]                 l2_rsp_id_i,
    input  logic [511:0]               l2_rsp_data_i,
    input  logic [1:0]                 l2_rsp_err_i,
    input  logic                       l2_rsp_excl_i,   // 本笔响应带 EXOKAY
    output logic                       l2_wr_valid_o,
    input  logic                       l2_wr_ready_i,
    output logic [PA_W-1:0]            l2_wr_pa_o,
    output logic [127:0]               l2_wr_data_o,
    // ---- PMU / 状态 -------------------------------------------------------
    output logic                       evt_miss_o,
    output logic                       evt_ld_miss_o,   // PMU 0x0D（load 侧 miss 脉冲）
    output logic                       evt_st_miss_o,   // PMU 0x0F（store 侧 miss 脉冲）
    output logic                       evt_replay_o,
    output logic                       evt_mshr_full_o,
    output logic                       parity_err_o,
    // ECC 细粒度（I-582 / B4′，透传 L1D）：致命性 + RAMID（2=TAG / 3=DATA）
    output logic                       ecc_fatal_o,
    output logic [2:0]                 ecc_ramid_o,
    // ---- RVV S3：向量访存组口（元素组 ≤ VEC_MEM_GROUP_BYTES=16 B + 字节掩码）--
    //   定序器（`openpif_vec_mem`，元素粒度）经集成适配层把一组元素合成一条组
    //   请求；本口按程序序串行处理、恰好回一次 `vec_rsp_*`。握手与语义见
    //   `rtl/lsu/openpif_lsu_vec_mem.sv` 头注释（V-1..V-4）。
    input  logic                       vec_req_valid_i,
    output logic                       vec_req_ready_o,
    input  logic                       vec_req_we_i,
    input  logic [VA_W-1:0]            vec_req_va_i,
    input  logic [4:0]                 vec_req_nbytes_i,
    input  logic [127:0]               vec_req_wdata_i,
    input  logic [15:0]                vec_req_be_i,
    input  logic [7:0]                 vec_req_elem_idx_i,
    output logic                       vec_rsp_valid_o,
    input  logic                       vec_rsp_ready_i,
    output logic [127:0]               vec_rsp_rdata_o,
    output logic [15:0]                vec_rsp_be_o,
    output logic [7:0]                 vec_rsp_elem_idx_o,
    output logic                       vec_rsp_fault_o,
    output logic [4:0]                 vec_rsp_cause_o,
    output logic [VA_W-1:0]            vec_rsp_tval_o,
    output logic [3:0]                 vec_rsp_fault_boff_o
);

  `include "rtl/lsu/openpif_lsu_decl.svh"
  `include "rtl/lsu/openpif_lsu_sub.svh"
  `include "rtl/lsu/openpif_lsu_iss.svh"
  `include "rtl/lsu/openpif_lsu_cand.svh"
  `include "rtl/lsu/openpif_lsu_arb.svh"
  `include "rtl/lsu/openpif_lsu_m1.svh"
  `include "rtl/lsu/openpif_lsu_amo.svh"
  `include "rtl/lsu/openpif_lsu_st.svh"
  `include "rtl/lsu/openpif_lsu_ptw.svh"
  `include "rtl/lsu/openpif_lsu_nc.svh"
  `include "rtl/lsu/openpif_lsu_wb.svh"
  `include "rtl/lsu/openpif_lsu_chk.svh"
  `include "rtl/lsu/openpif_lsu_l2.svh"
  `include "rtl/lsu/openpif_lsu_vmem.svh"
  `include "rtl/lsu/openpif_lsu_pipe.svh"
  `include "rtl/lsu/openpif_lsu_sim.svh"

endmodule
