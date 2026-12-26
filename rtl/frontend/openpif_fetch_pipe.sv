// openpif_fetch_pipe.sv — 取指流水 F1..F4（含 I-cache 宏读、ITLB 查、对齐/预译码）
//
// 职责
//   F1：接收 `pc_gen` 的取指请求，向 tag/data 宏发读地址（同一 set 的四 bank），
//       并在同拍寄存请求元数据。
//   F2：tag 比较 + ITLB 比较（ITLB 当拍请求当拍返回）；路预测错时按 8 路顺序扫描
//       （单 tag 读口的等价"全组比较"），VIPT 别名位不一致时翻转 set 重扫一次。
//   F3：持有 64 B 数据（512 bit）与命中结论，做起点对齐 / RVC 拼接 / 12 条截断 /
//       组内分支截断 / 预译码，并寄存 ibuf 写 bundle。
//   F4：把 F3 寄存下来的写 bundle 交给 ibuf（12 条/拍），携带 `fetch_pkt_t` 契约
//       输出。F4 **直通装载**：F4 正被 ibuf 接收的那一拍就可以装下一组（见下）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。所有流水 valid 都有 flush 通路，
//   flush 优先于 valid 更新（guideline §2）。
//
// 关键不变量
//   - F3 每拍可以消化一组：`f3_ready = (!f4_valid_q || ibuf_wr_ready_i) && !grp_valid_q`。
//     F4 空时是普通装载；F4 正被 ibuf 接收时"写旧组 + 装新组"同拍（直通），稳态
//     1 组/拍 = 64 B/拍（frontend.md §9）。相对时序不变：F4 的内容仍在**装载的
//     下一拍**写 ibuf，`f3_grp_done_q` 仍以装载拍为界，所以 I-51/I-55 的改道
//     keep-set 论证逐条成立。时序代价：ibuf 的 `wr_ready` 进入 F3 的装载使能
//     （以及 F2 的 capture 使能）；`f4_ld` 是这条路径的唯一汇聚点。
//   - F1 发 tag 读地址（仅 set）与 data 读地址（{预测 way, set}）；F2 拿到的 tag 字
//     是**上一拍 set 地址**对应的 8 路整字，data Q 属于 `f2_data_way_q`。
//   - 命中判定只用物理 tag（`pa[PA_W-1:6]`），索引由 VA 生成；8 路比较在 F2 同拍
//     完成，命中 way 由 one-hot 直接编码。tag 命中的 way 与 data Q 所属 way 不一致
//     时只补发一次 data 读（下一拍用新 Q），F3/F4 结构不变。
//   - 别名位 `pa[12]^va[12]` 不一致时翻转 set 重读同一拍 tag 字，数据读同拍改发
//     `{预测 way, 兄弟 set}`（frontend.md §3）。
//   - 一条指令只产生一个 ibuf entry；跨 64 B 边界/跨页的 32 bit 指令由 `stitch_q`
//     在下一拍合并，`pc` 取指令首地址（frontend.md §5）。
//   - 每拍最多 12 条写入 ibuf；超出的后半由 `group_q` 在下一拍消化（同 `ftq_id`）。
//     后半是**同一组**的延续，它占住 F4/grp 期间 F3 里可以已经站着更年轻的组：
//     消化 grp 时不得清 `f3_valid_q`，否则那一组被整组丢弃（O-03）。
//   - F3 的对齐结果有两条落 ibuf 的通路：经 F4 寄存器（常规 + 直通装载），或
//     **直写**（`F4_BYPASS_EN`，只在 F4 空 + 一组自成 + ibuf 有余量时成立）。
//     直写把"重定向/flush 后第一个组"的落 ibuf 时刻提前一拍：F1 发地址 → F2 比较
//     → F3 对齐并同拍写 ibuf（4 拍 refill 变 3 拍）。稳态 F4 每拍都被直通装载占着，
//     直写条件不成立 ⇒ 与旧实现逐拍等价。直写与 loop buffer 的写口互斥
//     （`loop_armed_i`，寄存器态），并靠 ibuf 的条数无关上界 `wr_ready_any_o`
//     剪掉"写条数 → ibuf ready → f1_ready → ftq_alloc → BPU → o_f3_* → 对齐扫描"
//     这条组合环。
//   - `stall_o` 汇总本模块自身反压原因，供 `fe_fetch_stall_o` 与 PMU 归因。
//   - `fence.i` 的 L1I 失效：tag 阵列无 clear 口，`l1i_inval_req_i` 触发
//     `openpif_l1i_inval` 逐 lane 写 `valid=0`（128 set × 8 way = 1024 拍），
//     清扫期间 `f1_ready_o=0` 停取指、宏读口冻结、`l1i_req` 不发；与清扫前的
//     在飞 fill 用 epoch 闸门隔开（`fill_tag_we_eff`，见 openpif_l1i_inval）。
//     代价：每条 `fence.i` 固定 +1024 拍停取指（frontend.md §3/§9.2）。
//   - 组内预测 taken 的截断点是 `f1_branch_pc_i`（**分支 PC**，由 pc_gen 从 BPU
//     块号 + 块内半字号还原，2 B 粒度），分支指令本身是本组最后一条；该分支与
//     截断信息随组后半（`grp_*`）一起保留，所以分支落在 12 条上限之后时，后半
//     仍然在分支处收尾，不会把错误路径指令交付出去（I-17）。
//   - F3 精预测（BPU `o_f3_dir/target/br_mask/br_slots`）在 F3 级定案：采信条件
//     与可信度见「F3 精预测」段。定案 taken 分支替换随组携带的 F1 截断点，并在
//     同拍发出 `f3_redirect_*`：F1 取目标、F2 的年轻组作废，**F3 自己的组保留**
//     （它的前缀是正确路径，且还没写进 ibuf）。因此这条重定向不经过 `flush_i`
//     —— 全清会连 F3 组与 ibuf 里更老的条目一起丢掉。
//
// @spec-ref spec/design/microarch/frontend.md §3（几何/路预测/别名/parity）
// @spec-ref spec/design/microarch/frontend.md §4（ITLB 同拍比较）
// @spec-ref spec/design/microarch/frontend.md §5（F4 对齐/拼接/ibuf 记账）
// @spec-ref spec/design/microarch/frontend.md §9（流水时序与预算）
// @spec-ref spec/design/microarch/l1i_parallel_tag.md §1–§4（并行 tag 字 / 单读口 / 命中编码）
// @spec-invariant 单一 set tag 读口每拍读一个 8 路整字（`openpif_sram_l1i_tagw`），
//   8 路比较与命中 way 编码在 F2 同拍完成；不存在 `f2_way_q` 轮转/`f2_scan_cnt_q`
//   顺序扫描。L1I 单副本不变量保证 8 个 lane 至多一个匹配（SIM 断言）。
//   data 读地址仍由 F1 的 way 提示先发；tag 命中 way 与 data Q 所属 way 不一致时
//   在 F2 补发一次 data 读（下一拍比较/使用），不新增流水级（hit latency 仍为 2）。
// @spec-invariant 命中后不在本模块做替换/预取；`l1i_req_*` 只是行缺失上报，
//   refill 由外部（MSHR/L1I fill）经本模块的宏写口完成。
// @agent-caution F1 与 F2 共用同一对宏读口（tag 单 set 口 + data 单口），F2 未解决时
//   F1 的请求被冻结；必须保持"地址发一拍、Q 下一拍"的对应关系。tag 地址只含 set，
//   data 地址含 way；`f2_data_way_q` 必须始终等于当前 data Q 所属 way，否则会在
//   错 way 的数据上判命中（tag 命中 way 与它不同时先补发 data 读）。
module openpif_fetch_pipe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    // I-52：F3 精预测（TAGE 方向 / FTB 目标 / br_mask / br_slots）的消费开关。
    //   F3 定案拍做两件事：把可采信的 taken 分支当作组内截断点（`al_bt`/
    //   `w_ptaken`），以及与 F1 结论不同时发一次 F3 改道（pc_gen 选目标、FTQ 按 id
    //   作废年轻组）。
    //
    //   I-54 根因（2026-11-19，已修）：ITERS=1 的回归出在**决策锁存器**。`f3_align`
    //   与"本组没有可信 taken 分支"（`f3_sel=0`：TAGE 判 not-taken 或 br_slots=0）
    //   同拍时，旧实现照样把 `f3_sel_pc/f3_sel_tgt`（=0）锁进 `f3_eff_bpc_q`，随后
    //   `f3_eff_valid_c=1` 把 `al_branch_pc` 覆盖成 0：组内截断点永远匹配不上，
    //   整行（含错误路径）照常交付，而 F1 的 PC 已按预测跳到目标 ⇒ 同一段指令交付
    //   两次、行尾跨行拼接指令被挤掉（0x36e0 重复 / 0x367e 丢失）。
    //   修法：① 只有 `f3_sel=1` 才锁存（F3 对截断点"没有意见"时继续沿用 F1 预测）；
    //   ② 对齐扫描的兜底——本 lane 起始 PC 已越过截断点就收尾，绝不整行交付
    //   （截断点落在半条指令里时也不会失效）。定向 TB：
    //   verification/tb/unit/frontend/tb_f3_stitch.sv（T1/T2/T3 在修前分别复现重复交付、
    //   拼接丢失、越过截断点）；永久回归：verification/tb/core/fe_stream_check.sv（修前在
    //   cycle 2411 直接报 chunk-trunc）。
    //
    //   修后 ITERS=1 的第一处分歧曾推迟到 retire #65218——**不是** exec 侧陈旧
    //   操作数，而是 I-55：一行（CoreMark 0x1b00..0x1b38）整组丢失。
    //
    //   I-55 根因（2026-11-19，已修）：改道触发条件用了"上一拍**有组**完成"
    //   （`f3_grp_done_q`），没有区分是哪一组。挂起项属于组 P（F3 里刚对齐），
    //   而当拍完成的是**前一组**的组后半 ⇒ 改道提前一拍触发；此刻 F3 里还是 P
    //   自己（第一块还没进 F4），`f3_kill_id` 指向 P 的 FTQ 条目，于是 P 这一整
    //   行被作废、pc_gen 直接跳到改道目标（取指流 checker 因为目标等于 P 的
    //   预测目标而把它当成合法改道，看不出来）。
    //   修法：给"决策锁存 / 改道挂起 / 完成事件"都加上**组序号**（每组离开 F1
    //   时 +1，模 16——ftq id 只有 3 b、行内回跳会让相邻两组同址，pc 也不唯一）：
    //     * `f3_lat_own`：锁存的截断点只套用在自己那个组上，后继组一律沿用它
    //       随组携带的 F1 预测；
    //     * `f3_done_match`：改道只在挂起项自己的组完成时触发；
    //     * 组号匹配成立时 F4 里正是该组，F3 里必定是更年轻的组 ⇒ `f3_kill_id`
    //       只可能落在错误路径上。SIM 断言（本模块尾部）锁住这三条。
    //   定向 TB：verification/tb/unit/frontend/tb_f3_stitch.sv 的 T4（前驱行 12+4 两拍交付 +
    //   后继行改道：修前 0x5040..0x5048 整组丢失，修后全部交付）。
    //
    //   验证（2026-11-19，`F3_OVERRIDE_EN=1`，同一棵树 A/B）：ITERS=1 →
    //   tohost=2 / CRC 0xe714 / 359295 条 / 483414 拍（关掉时 507658）；hp10 →
    //   tohost=11 / CRC 0xfcaf / 2992051 条 / 5129615 拍（关掉时 5227672）；
    //   hp10 前 200k 拍窗口 IPC 0.6326（关掉时 0.6206）、重定向 7375（关掉时
    //   8430）、tgt_mispred 6169（关掉时 6752）。开关默认打开。
    parameter bit F3_OVERRIDE_EN = 1'b1,
    // 改道（发 f3_redirect_*）可单独关闭，便于定位：截断（ptaken/组尾）与改道
    // 是两条独立通路，只有改道会真正改变 F1 PC 流。
    parameter bit F3_REDIR_EN = 1'b1,
    // I-51：per-set "上次命中路"表（way predictor）开关。开启时 F2 的路扫描从表中
    //   记录的 way 起步（表项无效时退回 `f1_way_pred_i`）；关闭时完全退回端口提示，
    //   便于逐位 A/B。见下方 `wp_q`。
    //
    //   2026-11-19 打开：此前的 ITERS=1 违规来自**改道顺序**（挂起项被更年轻的
    //   错误路径组重挂 + 挂起期 F4 准入未设闸），已在同轮修掉；hp10 的停摆根因
    //   则是 ROB 在飞超过 128 条导致 8 位 tag 年龄比较失真（见 params 的
    //   ROB_INFLIGHT_MAX 与 rename.accept）。两者修完后 i1/hp10 均 PASS。
    parameter bit WAY_PRED_EN = 1'b1,
    // F3→ibuf 直写（跳过 F4 寄存器）。只在"F4 空 + 本拍能整组成组 + ibuf 有最坏
    // 情况余量"时启用：把重定向/flush 之后第一个组写进 ibuf 的时刻从 F3+1 拍提到
    // F3 拍。稳态完全不变（稳态 F4 每拍都被直通装载占着，条件不成立），因此只
    // 影响重定向/排空后的恢复路径。
    // 时序代价：F3 对齐扫描 → 预译码 → ibuf 阵列写口 D 端成为一条组合路径
    // （原实现这条路径终点是 F4 寄存器）。见 frontend.md §9 的时序预算说明。
    // 默认关闭：本模块被若干**逐拍时序**定向 TB 直接实例化（tb_fetch_align /
    // tb_f3_stitch / tb_l1i_tagw …，判据就是"哪一拍出哪个 ibuf 写"）。直写会改变
    // 这些拍序，故由唯一的真实实例（`openpif_fetch_top`）显式打开。
    parameter bit F4_BYPASS_EN = 1'b0,
    // I-189：组内截断点 / 预测-taken lane 的比较改在**行内偏移域**（6 bit）做，
    // 不再走 `al_line_base + al_off` 的 38 bit 加法与比较。默认 0 = 旧行为逐拍等价。
    // 等价性：`al_bt=1` 时分支 PC 必在本 64 B 行内（F1 侧 `bpu_pred_pc_i[..:6]==pc_q[..:6]`
    // 过滤、F3 定案的 `f3_sel_pc` 都以本行基址构造）⇒ `al_ipc > al_branch_pc` ≡
    // `al_off > branch_pc[5:0]`。另保留 `al_br_same_line` 护栏：异构输入时退回旧判据，
    // 因此打开开关不会改变任何行为（只改变综合后的逻辑结构）。
    parameter bit FE_BR_OFF6 = 1'b0,
    // I-189：对齐级实现选择（0 = legacy 串行 12 级；1 = 两遍分解）。
    // 由 fetch_top 显式传入，便于按实例选择（单测默认保持 legacy）。
    parameter bit ALIGN_IMPL_PREFIX = 1'b0,
    // T-05：对齐级两级拆分（F2 拍扫描 + F3 拍发射，见 openpif_fe_scan/emit）。
    // 1 = 交付态；0 = 旧的单拍 `openpif_fe_align`（回退点/对照用，常量折叠）。
    parameter bit ALIGN_TWO_STAGE  = 1'b1,
    // TS-21：对齐级拆档（`FE_ALIGN_STAGES`）。2 = 两级（交付 0.667 档：F2 拍
    //   scan（或 s2 拆级档的 bmap+rank_lo 低半），F3 拍 rank_hi/select + emit）——
    //   **交付默认值**，与旧值 1 语义同一档（所有判据都是 `== 3` 门控）；
    //   3 = 三级（2 GHz 档，严格 opt-in）：F2 = bmap+rank_lo 前缀拍 → s2a 寄存 →
    //   s2b 拍 rank_hi+fe_sel → F3 拍 emit。仅 ALIGN_TWO_STAGE=1 内生效；与 s2 级
    //   （SCAN_SPLIT）正交。实现默认值由本文件的 localparam 给出（见 s2 声明区，
    //   防两轨漂移）；本参数只是对照实例的覆盖点（`OPENPIF_CFG_FE_ALIGN_STAGES=n`
    //   注入，如 `-DOPENPIF_CFG_FE_ALIGN_STAGES=3`）。
    // DC 的 analyze -define 只认裸宏名（不支持 NAME=VALUE 的文本替换），
    // 因此用「存在即 3 级」的独立宏；Verilator/TB 侧也用它。
    `ifdef OPENPIF_CFG_FE_ALIGN_3
    parameter bit [1:0] FE_ALIGN_STAGES = 2'd3
    `else
    parameter bit [1:0] FE_ALIGN_STAGES = 2'd2
    `endif
) (
    input  logic                clk_i,
    input  logic                rst_n_i,

    // ---- F1 请求（pc_gen）--------------------------------------------------
    input  logic                f1_valid_i,
    input  logic [VA_W-1:0]     f1_pc_i,
    input  logic [FTQ_ID_W-1:0]          f1_ftq_id_i,
    input  logic [2:0]          f1_way_pred_i,
    input  logic                f1_loop_hit_i,
    input  logic [6:0]          f1_bytes_valid_i,
    input  logic                f1_branch_taken_i,
    input  logic [VA_W-1:0]     f1_branch_pc_i,
    // I-18：该预测对应的目标（随组下传到 F4，挂到预测 taken 的那条指令上）
    input  logic [VA_W-1:0]     f1_branch_target_i,

    // ---- BPU F3 精预测（F3 定案拍；core_top 用 F2 级打一拍对齐后送入）------
    // BPU 没有 `o_f3_valid`：这里的 `f3_pred_valid_i` 是"产生本次 o_f3_* 的取指组
    // 在 F2 级有效"的一级延迟影子，与 F3 级的组严格同拍（见 core_top 的接线契约）。
    // 本模块再用 `f3_pc_q` 的 64 B 组基址复核，双重限定后才采信。
    input  logic                f3_pred_valid_i,
    input  logic [VA_W-1:0]     f3_pred_pc_i,        // 该快照所属组的 64 B 组基址
    input  logic [3:0]          f3_dir_i,            // 每块定案方向
    input  logic [3:0][VA_W-1:0] f3_target_i,        // 每块定案目标（dir=1 有效）
    // 半字 taken 掩码：半区 0 = 块 A/B，半区 1 = 块 C/D；位号 = (块%2)*8 + off
    input  logic [1:0][15:0]    f3_br_mask_i,
    input  logic [3:0][1:0]     f3_br_slots_i,       // 该块 FTB 槽数（0/1/2）
    input  logic                f3_busy_i,           // BPU 无效化扫描中：不采信 F3
    // BPU_V2_DELIVER_TAKEN2：F1 第二候选侧带（core_top 的 f1_pred_sel 产出，
    // fetch_top 透传）。`f3_pick` 由此在每组里多看见一条 taken 分支（E2 纠错），
    // 不再因块内第二条 taken 被折叠进 F1 改道而吃掉一次 E1 mispredict。
    // 恒 0（开关关闭/无第二候选）时退化为单候选，行为逐位回退。
    input  logic                f3_pred2_valid_i,
    input  logic [VA_W-1:0]     f3_pred2_pc_i,
    input  logic [VA_W-1:0]     f3_pred2_target_i,

    // ---- ITLB（F2 请求，当拍返回）-----------------------------------------
    output logic                itlb_req_valid_o,
    output logic [VA_W-1:0]     itlb_req_va_o,
    input  logic                itlb_req_ready_i,
    input  logic                itlb_resp_valid_i,
    input  logic [PPN_W-1:0]    itlb_resp_ppn_i,
    input  logic [2:0]          itlb_resp_perm_i,
    input  logic [1:0]          itlb_resp_fault_i,
    input  logic [5:0]          itlb_resp_attr_i,
    // ---- PMP 准入（I-216）：取指页 PA 的 X 权限 -----------------------------
    //   源 = ITLB 响应拍的 `itlb_pa`（PA[11:0] 取自本组 PC），deny 直进
    //   `itlb_fault`（cause = EXC_INST_ACCESS、tval = 组 PC），随 F3/F4 的
    //   既有 exc 槽进 ibuf，不延长 ITLB 命中路径之外任何地址锥。
    output logic                pmp_if_chk_req_o,
    output logic [PA_W-1:0]     pmp_if_chk_pa_o,
    input  logic                pmp_if_deny_i,

    // ---- L1I 行请求（MSHR）------------------------------------------------
    output logic                l1i_req_valid_o,
    output logic [PA_W-1:0]     l1i_req_pa_o,
    input  logic                l1i_req_ready_i,

    // ---- L1I 宏写口（fill 路径由 MSHR/L1I fill 驱动）-----------------------
    input  logic                l1i_fill_tag_we_i,
    input  logic [9:0]          l1i_fill_tag_addr_i,
    input  logic [27:0]         l1i_fill_tag_data_i,
    input  logic                l1i_fill_data_we_i,
    input  logic [9:0]          l1i_fill_data_addr_i,
    input  logic [511:0]        l1i_fill_data_i,
    input  logic [63:0]         l1i_fill_data_strb_i,
    // L1I 行 refill 的总线错误（RRESP=SLVERR/DECERR）：该行不可取指 ⇒ 等待中的
    //   组按 instruction access fault（cause 1）交付（tval = 组 PC）。
    input  logic                l1i_fill_err_i,
    input  logic [PA_W-7:0]     l1i_fill_err_pa_i,   // PA[PA_W-1:6]

    // ---- fence.i 的 L1I tag 失效清扫（与 fill 共用 tag 写口）----------------
    input  logic                l1i_inval_req_i,    // fence.i 单拍脉冲（行类 icache CMO 已被抑制）
    output logic                l1i_inval_busy_o,   // 维护中：F1 停取指

    // ---- I-593：icache CMO cacheop（电平握手；ex_sys 的序列化点驱动）--------
    input  logic                l1i_cmo_req_i,      // 电平，保持到 done
    input  logic [1:0]          l1i_cmo_op_i,       // 01=整表(iall/ialls) 10=行(ipa/iva)
    input  logic [63:0]         l1i_cmo_va_i,       // rs1 原值（Bare 口径 PA==VA）
    output logic                l1i_cmo_done_o,     // 电平，仅 req 期间

    // ---- ibuf 写 bundle（F4）---------------------------------------------
    output logic                ibuf_wr_valid_o,
    // 只反映 F4 寄存器的写有效（不含 F3 直写），供 loop 写口仲裁使用。
    output logic                ibuf_wr_reg_valid_o,
    output logic [3:0]          ibuf_wr_cnt_o,
    output logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_pc_o,
    // 零拍锥分解：写组每 lane 的 pc 相对组基址的 8 bit 偏移（mod 256），
    // 只给 loop fill 的连续性判据用；与 ibuf 条目无关（不进阵列）。
    output logic [FETCH_INST-1:0][7:0]      ibuf_wr_ofs_o,
    output logic [FETCH_INST-1:0][31:0]     ibuf_wr_inst_o,
    output logic [FETCH_INST-1:0][1:0]      ibuf_wr_len_o,
    output logic [FETCH_INST-1:0][1:0]      ibuf_wr_uop_cnt_o,
    output logic [FETCH_INST-1:0][FTQ_ID_W-1:0]      ibuf_wr_ftq_id_o,
    output logic [FETCH_INST-1:0][5:0]      ibuf_wr_pred_o,
    // I-18 per-instruction 预测载体：pred_taken 只在"本组预测 taken 的那条分支"上
    // 置 1，同时携带它的目标（2 B 粒度）。其余 lane 恒 0（顺序取指）。
    output logic [FETCH_INST-1:0]           ibuf_wr_ptaken_o,
    output logic [FETCH_INST-1:0][VA_W-1:0] ibuf_wr_ptarget_o,
    // 取指异常随 uop 入队（只可能出现在本组第 0 条：一个 faulting 组只产生一个条目）
    output logic [FETCH_INST-1:0]           ibuf_wr_exc_valid_o,
    output logic [FETCH_INST-1:0][4:0]      ibuf_wr_exc_cause_o,
    // I-230：取指异常的 `mtval` 与 `mepc` 不同源时的那 1 bit——跨行/跨页 32 bit
    //   指令的**高半 parcel 被拒**时，`mepc` = 低半那条指令的 PC、`mtval` = 失败
    //   parcel（= mepc+2）。该位随条目进 ibuf，由 dec_lane 换算成
    //   `exc_tval = pc + (p2 ? 2 : 0)`；其余取指异常恒 0（`mtval = PC`）。
    output logic [FETCH_INST-1:0]           ibuf_wr_exc_p2_o,
    input  logic                ibuf_wr_ready_i,
    // 与条数无关的整批可写（ibuf `wr_ready_any_o`）：F3→ibuf 直写判定用它，
    // 避免"直写决定 wr_cnt_i、wr_ready_o 又依赖 wr_cnt_i"的组合环。
    input  logic                ibuf_room_any_i,
    // loop buffer 已 arm（fetch_top 的 `loop_armed`，寄存器输出）。直写与 loop
    // 写口互斥：loop 命中要独占 ibuf 写口，直写若同拍也想写会让写口仲裁
    // （pipe 优先）吞掉 loop 的写、而 loop 的读指针已前进。用**寄存器**态做
    // 互斥条件，避免把 loop 写口的组合优先级引回对齐扫描（组合环）。
    input  logic                loop_armed_i,

    // ---- F2 级向外暴露（BPU 表索引 / F3 对齐 / FTQ 按 id 作废）------------
    // `f2_hold_o` = 本拍 F2 里的组**留在原地**（既没被 F3 收走、也没被重定向替换）。
    // core_top 据此把 BPU 的 F1 索引流切到 F2 的组：TAGE/ITTAGE 的读在 F1 拍发、
    // F3 拍比较，F2 停顿期间若 F1 索引继续推进，F3 定案的块就属于**别的组**。
    output logic                f2_valid_o,
    output logic [VA_W-1:0]     f2_pc_o,
    output logic                f2_hold_o,
    output logic [FTQ_ID_W-1:0]          f2_ftq_id_o,
    // ---- F3 级向外暴露（FTQ 预测快照回填）--------------------------------
    // `f3_meta_valid_o`：本拍 o_f3_meta 与 F3 里的组对齐（F2 级影子有效 + 组基址
    // 复核通过），core_top 用它按 `f3_ftq_id_o` 回填 FTQ 的预测快照（I-25）。
    output logic                f3_valid_o,
    output logic [FTQ_ID_W-1:0]          f3_ftq_id_o,
    output logic                f3_meta_valid_o,
    // ---- F3 精预测重定向（组内 taken 分支与 F1 不同）---------------------
    // 目标 = F3 定案目标；同拍 `f2_ftq_id_o` 及全部更年轻的组作废。
    output logic                f3_redirect_valid_o,
    output logic [VA_W-1:0]     f3_redirect_pc_o,
    output logic [FTQ_ID_W-1:0]          f3_redirect_ftq_id_o,
    output logic                f3_redirect_ftq_valid_o,

    // ---- 交付契约（fetch_pkt_t）-------------------------------------------
    output fetch_pkt_t          fetch_pkt_o,

    // ---- 取指异常（随组下传，由 D2/W1 精确提交）----------------------------
    output logic                fe_exc_valid_o,
    output logic [4:0]          fe_exc_cause_o,
    output logic [VA_W-1:0]     fe_exc_tval_o,
    output logic [VA_W-1:0]     fe_exc_pc_o,

    // ---- 控制 / 状态 -------------------------------------------------------
    input  logic                flush_i,
    output logic                f1_ready_o,
    // 流水内还有未落 ibuf 的组（F2/F3/F4/组后半）：loop 命中要等它排空，
    // 否则 loop 的条目会越过更老的 pipe 组写进 ibuf（顺序/重复错误）。
    output logic                inflight_o,
    // 在飞组的 ftq_id 掩码（按 FTQ 窗口槽位，I-CMP-CJPEG v2）：F2/F3/F4 各 lane/
    // 组后半/拼接寄存器所携带的组 id 取 OR。`stitch_valid_q` 必须计入 ——
    // 跨行拼接的 uop 其 ftq_id 是**低半所在组**（fe_align 的 I-103 规则），而该组
    // 可能已经离开 F2..F4（只剩拼接寄存器里的半条指令未投递）。
    output logic [FTQ_ENTRIES-1:0] inflight_ftq_mask_o,
    output logic                stall_o,
    output logic [3:0]          stall_code_o,
    output logic                way_replay_o,
    output logic                itlb_miss_o,
    output logic                icache_miss_o,
    output logic                rvc_stitch_o,
    output logic                page_cross_o,
    output logic                fe_cer_valid_o,
    output logic [1:0]          fe_cer_type_o,
    output logic [2:0]          fe_cer_way_o,
    output logic [6:0]          fe_cer_index_o,
    output logic [3:0]          pmu_f2id_o
);

  // ---- 64 B 行号相对关系：{gt, same} ------------------------------------
  // `a` 的行号相对 `b`：same = 同行，gt = a 的行号更大。用于把"分支 PC 相对组
  // 基址"的比较提前到寄存器拍（前端截断判据只剩 6 bit 偏移比较）。
  function automatic logic [1:0] line_rel(input logic [VA_W-7:0] a,
                                          input logic [VA_W-7:0] b);
    line_rel[0] = (a == b);
    line_rel[1] = (a >  b);
  endfunction

  localparam int SET_W = L1I_IDX_W;                 // 7
  // 别名重扫的“兄弟 set”= set 索引最高位（VA[12]）翻转；VA[11:6] 不变。
  // 以前误用 7'd1（翻 VA[6]），fill(PA[12:6]) / 查找(VA[12:6]) / 重扫(VA[12:6]^1)
  // 三者 set 两两不同 ⇒ 该行永不命中，F2 无限重填（ACT sv39 6 例死锁根因）。
  localparam logic [SET_W-1:0] SET_ALIAS_MASK = SET_W'(1) << (SET_W - 1);
  localparam int WAY_W = $clog2(L1I_WAYS);          // 3
  localparam int TAG_ADDR_W = WAY_W + SET_W;        // 10

  localparam logic [3:0] ST_NONE       = 4'd0;
  localparam logic [3:0] ST_IBUF_FULL  = 4'd1;
  localparam logic [3:0] ST_ICACHE_MISS= 4'd2;
  localparam logic [3:0] ST_ITLB_MISS  = 4'd3;
  localparam logic [3:0] ST_WAY_REPLAY = 4'd4;
  localparam logic [3:0] ST_PAGE_CROSS = 4'd5;
  localparam logic [3:0] ST_L1I_INVAL  = 4'd6;   // fence.i tag 清扫期间停取指

  // =========================================================================
  // L1I 宏实例（8-way 并行 tag 字 单读口 + data 四 bank）
  // =========================================================================
  localparam int TAG_LANE_W = L1I_TAG_W + 2;              // {parity, valid, tag} = 29
  localparam int TAG_WORD_W = L1I_WAYS * TAG_LANE_W;      // 232

  logic                         tag_rd_en;
  logic [SET_W-1:0]             tag_rd_addr;              // 仅 set：一次读 8 way
  logic [TAG_WORD_W-1:0]        tag_rd_data;
  logic [L1I_WAYS-1:0]          tag_rd_chk;
  logic [L1I_WAYS-1:0]          tag_rd_par_err;
  logic [L1I_WAYS-1:0][TAG_LANE_W-1:0] tag_lane;
  logic [15:0]    data_chk_rd;
  logic [3:0]     data_chk_err;
  logic           data_rd_en;
  logic [9:0]     data_rd_addr;
  logic [511:0]   data_rd_data;

  // ---- fence.i 的 L1I tag 失效清扫（openpif_l1i_inval）-------------------
  // tag 写口是单口：清扫与 fill 时分复用，清扫拍优先、fill 被丢弃（见
  // openpif_l1i_inval 文件头 I-1..I-4 与 `fill_tag_drop`）。
  logic                       l1i_inval_busy;
  logic                       inval_wr_en;
  logic [TAG_ADDR_W-1:0]      inval_wr_addr;
  logic                       fill_tag_drop;
  logic                       fill_tag_we_eff;
  logic                       fill_data_we_eff;
  logic                       tag_wr_en;
  logic [TAG_ADDR_W-1:0]      tag_wr_addr;
  logic [L1I_TAG_W:0]         tag_wr_data;      // {tag[26:0], valid}
  logic                       l1i_req_fire;
  // I-593：cacheop 单行段借读口（busy 期间 F1 已停，读口让给维护引擎）
  logic                       cmo_rd_en;
  logic [SET_W-1:0]           cmo_rd_set;
  logic                       cmo_done;

  assign fill_tag_we_eff  = l1i_fill_tag_we_i  & ~fill_tag_drop;
  assign fill_data_we_eff = l1i_fill_data_we_i & ~fill_tag_drop;

  // 清扫拍写口归清扫（fill 已在 fill_tag_drop 里被清掉，两者互斥）。
  assign tag_wr_en   = l1i_inval_busy ? inval_wr_en : fill_tag_we_eff;
  assign tag_wr_addr = l1i_inval_busy ? inval_wr_addr : l1i_fill_tag_addr_i;
  assign tag_wr_data = l1i_inval_busy ? '0 : l1i_fill_tag_data_i;

  assign l1i_inval_busy_o = l1i_inval_busy;

  openpif_l1i_inval u_l1i_inval (
      .clk_i       (clk_i),
      .rst_n_i     (rst_n_i),
      .inval_req_i (l1i_inval_req_i),
      .req_fire_i  (l1i_req_fire),
      // I-593：icache CMO cacheop（ex_sys 序列化点驱动；行类只清命中 way）
      .cmo_req_i   (l1i_cmo_req_i),
      .cmo_op_i    (l1i_cmo_op_i),
      .cmo_va_i    (l1i_cmo_va_i),
      .cmo_done_o  (cmo_done),
      .cmo_rd_en_o (cmo_rd_en),
      .cmo_rd_set_o(cmo_rd_set),
      .cmo_tag_rd_data_i (tag_rd_data),
      .busy_o      (l1i_inval_busy),
      .wr_en_o     (inval_wr_en),
      .wr_addr_o   (inval_wr_addr),
      .fill_drop_o (fill_tag_drop)
  );
  assign l1i_cmo_done_o = cmo_done;

  openpif_sram_l1i_tagw u_l1i_tagw (
      .clk_i        (clk_i),
      .rd_en_i      (tag_rd_en),
      .rd_addr_i    (tag_rd_addr),
      .rd_data_o    (tag_rd_data),
      .rd_chk_o     (tag_rd_chk),
      .rd_par_err_o (tag_rd_par_err),
      .bit_flip_i   ('0),
      .wr_en_i      (tag_wr_en),
      .wr_addr_i    (tag_wr_addr[SET_W-1:0]),
      .wr_way_i     (tag_wr_addr[TAG_ADDR_W-1:SET_W]),
      .wr_data_i    (tag_wr_data),
      .wr_strb_i    (1'b1)
  );

  openpif_sram_l1i_data u_l1i_data (
      .clk_i       (clk_i),
      .rd_en_i     (data_rd_en),
      .rd_addr_i   (data_rd_addr),
      .rd_data_o   (data_rd_data),
      .wr_en_i     (fill_data_we_eff),
      .wr_addr_i   (l1i_fill_data_addr_i),
      .wr_data_i   (l1i_fill_data_i),
      .wr_strb_i   (l1i_fill_data_strb_i),
      .chk_rd_o    (data_chk_rd),
      .chk_err_o   (data_chk_err),
      .chk_err_i   (4'd0),
      .bit_flip_i  ('0),
      .chk_wr_i    ('0)
  );

  // =========================================================================
  // F1 / F2：请求寄存器、宏地址、tag 比较、ITLB
  // =========================================================================
  // F3 精预测决策信号前置声明：`rd_from_f1`/`f1_ready_o`/ITLB·L1I 请求门控都在
  // 它们之前出现（DC VER-956 要求先声明后使用）。赋值在 F3 段（见「F3 精预测」）。
  logic                f3_align;        // F3 里的组本拍拿到与它对齐的 BPU F3 快照
  logic                f3_sel;          // 快照里有可采信的 taken 分支（本组窗口内）
  logic                f3_sel_ok;       // f3_sel 且该 PC 上确实是控制转移指令（见校验函数）
  logic [VA_W-1:0]     f3_sel_pc;       // 该分支 PC（2 B 粒度）
  logic [VA_W-1:0]     f3_sel_tgt;      // 该分支定案目标
  logic                f3_need_redir;   // F3 结论与随组携带的 F1 预测不同
  logic                f3_eff_valid_c;  // 本拍生效的 F3 分支决策（对齐拍或已锁存）
  logic [VA_W-1:0]     f3_eff_bpc_c;
  logic [VA_W-1:0]     f3_eff_btgt_c;
  logic                f3_lat_q;        // 本组 F3 决策已锁存（每组只采一次）
  logic [VA_W-1:0]     f3_eff_bpc_q;
  logic [VA_W-1:0]     f3_eff_btgt_q;
  // 锁存的决策属于**哪个组**（I-55）：只有 F3 里的组仍是它时才生效/才可改道。
  // 旧实现只存 bpc/btgt，组被消费后锁存器/挂起项可能残留到后继组上：要么把后继
  // 组按前一组的分支点截断（`al_ipc > al_branch_pc` ⇒ 整组 0 条交付，CoreMark
  // 0x1b00 整行丢失），要么让后继组继承前一组的改道目标，要么改道提前一拍触发
  // 把 F3 里的正确路径组自己作废。
  // 组身份 = 4 b 组序号（每组离开 F1 时 +1，模 16）。不能用 ftq id（只有 3 b，
  // 行内回跳会让相邻两组同址）也不能只用 pc。
  logic [3:0]          f1_seq_q;
  logic [3:0]          f2_seq_q;
  logic [3:0]          f3_seq_q;
  logic [3:0]          grp_seq_q;
  logic [3:0]          f3_lat_seq_q;
  logic                f3_lat_own;      // 锁存的决策就是 F3 当前组的
  logic                f3_redir_req;    // 对齐拍判定：需要改道
  logic                f3_redir_pend_q; // 改道已判定，等本组全部进 F4
  logic [3:0]          f3_pend_seq_q;   // 挂起改道所属组
  logic                f3_grp_done_q;   // 上一拍**某组**的最后一部分进了 F4
  logic [3:0]          f3_done_seq_q;   // 上一拍进 F4 的那个组
  logic                f3_done_match;   // 完成的组 == 挂起改道所属组
  logic [FTQ_ID_W-1:0]          f3_kill_id;      // 改道作废起点（改道拍最老错误组）
  logic                f2_hold_c;       // F2 组本拍留在原地（BPU 索引应跟随它）

  // ---- I-57：F3 快照随组穿越 F2 停顿 --------------------------------------
  // BPU 的 `o_f3_*` 恒描述"两拍前 F1 上的组"（`snap_vld_f3_q`/`f3_blk_pc_q` 是
  // `blk_pc`(=`i_f1_pc`) 的两级延迟）。F1 在组进 F2 的下一拍就前进到后继组，而该
  // 组在 F2 还要停 N 拍（tag 扫描 / ITLB / ICACHE / F4 反压）才进 F3 ⇒ 它的 F3
  // 定案拍上 `f3_pred_pc_i` 已是后继组地址，`f3_align` 恒 0，TAGE/FTB 的定案被
  // 整组丢弃（selftest_loop：959 个 F3 组只有 344 个在定案拍对齐）。
  // 修法：在**快照所属那一拍**把它落进 F2 影子，随后随组带进 F3。
  //   * 归属无需 seq/pc 比对：快照描述的组恒等于"上一拍留在 F2 的那一组"
  //     （`f2_hold_c` 的寄存值）；每组只消费一次窗口，换组即清（`f2_pred_win_q`）。
  //   * 首次 hold 拍恰是快照窗口的最后/唯一一拍；锁存拍能与 F2→F3 传递同拍，
  //     故传递时要把"本拍新锁的"值直接并入 F3 寄存器。
  //   * 只锁"本组最早可采信的 taken 分支"（sel_vld/pc/tgt），不锁整份 per-block
  //     快照：选择判据（组 pc/行基址）在锁存拍与 F3 拍属于同一组、完全相同。
  logic                f2_hold_prev_q;  // 上一拍 F2 组留在原地 ⇒ 本拍是快照窗口
  logic                f2_pred_win_q;   // 该 F2 组的快照窗口已过（每组只认一次）
  logic                f2_pred_sel_q;   // 窗口拍锁到了一条可采信的 taken 分支
  logic [VA_W-1:0]     f2_pred_pc_q;    // 锁存的定案分支 PC
  logic [VA_W-1:0]     f2_pred_tgt_q;   // 锁存的定案分支目标
  logic                f3_snap_vld_q;   // F3 组随组携带的定案分支（来自 F2 期间）
  logic [VA_W-1:0]     f3_snap_pc_q;
  logic [VA_W-1:0]     f3_snap_tgt_q;
  logic                f2_win_hit;      // 本拍正是 F2 组的快照窗口
  logic                f2_pred_lat;     // 窗口拍命中一条可采信 taken 分支
  logic                f2_pred_sel_c;   // 本拍快照里的定案分支（组合，用于锁存）
  logic [VA_W-1:0]     f2_pred_pc_c;
  logic [VA_W-1:0]     f2_pred_tgt_c;
  logic [VA_W-1:0]     f2_pred_pc2_c;   // BPU_V2_DELIVER_TAKEN2：F2 期第二候选（恒 0）
  logic [VA_W-1:0]     f2_pred_tgt2_c;

  logic                f2_valid_q;
  logic [VA_W-1:0]     f2_pc_q;
  logic [FTQ_ID_W-1:0]          f2_ftq_q;
  logic [2:0]          f2_way_pred_q;
  logic [VA_W-1:0]     f2_branch_pc_q;
  logic [VA_W-1:0]     f2_branch_tgt_q;
  logic [6:0]          f2_bytes_q;
  logic                f2_bt_q;
  logic [WAY_W-1:0]    f2_data_way_q;   // 当前 data Q 所属 way（读地址来源）
  logic                f2_alias_q;      // 正在比较兄弟 set 的 tag 字（VIPT 别名）
  logic                f2_alias_done_q;
  logic                f2_miss_q;       // 8 路整字无命中，等 fill 后重读
  logic                f2_miss_err_q;   // 本行 refill 收到总线错误 ⇒ 该组按取指 access fault 交付
  logic                f2_req_sent_q;   // 本轮 miss 行请求已握手
  logic                f2_fill_q;       // fill 后一拍：tag Q 仍是旧值，抑制 miss 判定

  logic             alias_now;          // 本拍判定别名位不一致并翻转 set 重读
  logic             f2_hold_way;        // 已命中/fault，但 F3 本拍收不了
  logic             f2_need_data_replay; // tag 命中 way != 当前 data Q 所属 way
  logic             f2_data_bad;        // 命中 way 的 data Q 校验错 → 按 miss 处理

  // ---- fence.i 清扫期间的 F2 冻结 ----------------------------------------
  // 清扫期间宏读口冻结、tag 内容正在变化：F2 里的组（flush 拍被采进来的重定向目标，
  // 或清扫开始前就停在 F2 的组）此刻的 tag/data Q 不可信，**不能判定/不能采信**。
  // 做法：`f2_eval_ok=0` 期间冻结 F2 的全部判定与状态更新；`busy` 撤销后的第 1 拍
  // （`f2_post_inval`）读口重新按 F2 已寄存的 set/way 发读，第 2 拍 Q 已是清扫后的
  // 新值，判定恢复。这样组不丢（不重采 F1），也不会用清扫中途的半个 tag 字判命中。
  logic             inv_busy_d;         // busy 的一拍延迟：找 1→0 边界
  logic             f2_post_inval;      // busy 撤销后的第 1 拍：只重发读、不判定
  logic             f2_eval_ok;         // F2 可以判定（清扫期间与重读拍为 0）

  assign f2_post_inval = inv_busy_d & ~l1i_inval_busy;
  assign f2_eval_ok    = ~l1i_inval_busy & ~f2_post_inval;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) inv_busy_d <= 1'b0;
    else          inv_busy_d <= l1i_inval_busy;
  end

  // ---- I-51：per-set "上次命中路"表（way predictor）----------------------
  //   128 组 × {valid, way}。并行 tag 下它不再决定扫描起点，只作为 F1 发 data
  //   读的 way 提示（预测对 ⇒ data Q 与 tag 命中同拍可用，无 replay；预测错 ⇒
  //   F2 补发一次 data 读）。F2 命中时回训真实命中路。
  //   表项无效 / `WAY_PRED_EN=0` 时退回端口 `f1_way_pred_i`（重定向 way / BPU）。
  //   索引取**取指 VA 的 set**（与 tag 读口同源），别名场景下一轮仍能从命中路
  //   在兄弟 set 起步。正确性不依赖该表（tag 比较才是判定）。
  logic [L1I_SETS-1:0][WAY_W:0] wp_q;   // [{valid}, way]（每 set）
  logic [WAY_W:0]               wp_rd_entry;
  logic [WAY_W-1:0]             f1_way_start;

  assign wp_rd_entry  = wp_q[f1_pc_i[12:6]];
  assign f1_way_start = (WAY_PRED_EN && wp_rd_entry[WAY_W]) ? wp_rd_entry[WAY_W-1:0]
                                                             : f1_way_pred_i;

  // one-hot → way 号（最低置位优先；单副本不变量下至多一个匹配，优先级只是
  // 防御性兜底）。并行 tag 无 way 轮转状态。
  function automatic logic [WAY_W-1:0] way_enc(input logic [L1I_WAYS-1:0] oh);
    way_enc = '0;
    for (int w = L1I_WAYS-1; w >= 0; w--) if (oh[w]) way_enc = WAY_W'(w);
  endfunction

  // ---- ITLB 比较（当拍请求、当拍返回）----------------------------------
  logic [PA_W-1:0] itlb_pa;
  assign itlb_pa = {itlb_resp_ppn_i, f2_pc_q[11:0]};

  logic [PA_W-1:0] f2_pa;
  assign f2_pa = itlb_pa;

  logic f2_itlb_req_done_q;
  // 注：flush 拍旧 F2 仍发 ITLB 请求，但 itlb_walk_q 在 flush 拍清除（见下），旧页 fault 不再归属新 F2。
  assign itlb_req_valid_o = f2_valid_q & ~f2_itlb_req_done_q & ~f2_miss_q;
  // 握手完成即视为已发出；resp 与本拍请求同拍（frontend.md §4）。
  logic itlb_req_fire;
  assign itlb_req_fire = itlb_req_valid_o && itlb_req_ready_i;
  assign itlb_req_va_o    = f2_pc_q;

  // ---- ITLB 响应归属：只采信「本组这一页」的响应 -------------------------
  // ITLB 是「单端口 + 单笔在途」：命中响应只可能与本拍握手同拍；走查
  // （fill/fault）响应则一定属于 `pend_va_q` 那一页。改道/陷阱把 F2 换成
  // 另一页的组之后，旧页走查完成的响应仍会打在 `resp_valid` 上，且
  // `resp_ppn` 是**旧页**的翻译（无 CAM 命中时甚至是 lane 0 的无关 PPN）。
  // 照单全收会把 `f2_pa` 污染一拍：tag 比较用错 tag、`alias_mismatch` 用错
  // VA[12]，别名重扫被消耗在错误 set 上，随后对**一行已在 cache 里的指令**
  // 误判 miss 再发一次 l1i_req ⇒ 同一 set 两份相同 tag（multitag 桶实测根因：
  // VA_all_ones t≈12871，pc=0x80001230 的 pa 瞬变为 0x230，重扫 set 8 后
  // miss，第二次 fill 落 way5，与 way7 的同 PA 行重复）。
  // 归属判据：
  //   * `itlb_req_ready_i=1` ⇒ ITLB 没有在途走查，`resp_valid` 只可能来自本拍
  //     请求的命中（真实 ITLB：`resp_valid = req_valid && ready && hit_ok`）；
  //   * `ready=0` ⇒ 在途走查完成（fill/fault），只有走查页与本组页（VPN）一致
  //     时才属于本组。同一页内换组不改变翻译，故用页粒度。
  logic             itlb_walk_q;       // 上一次握手未当拍响应 ⇒ 走查在途
  logic [VA_W-13:0] itlb_walk_vpn_q;   // 在途走查的 VPN
  logic             itlb_resp_own;     // 本拍响应属于 F2 当前组
  assign itlb_resp_own = itlb_resp_valid_i &&
                         (itlb_req_ready_i ||
                          (itlb_walk_q &&
                           (itlb_walk_vpn_q == f2_pc_q[VA_W-1:12])));

  // 置 miss 那一拍锁存本行 PA：miss 等待期间 ITLB 可能去服务别的页，`f2_pa`
  // 随之变化；行请求地址与「fill 是否本行」的判定都必须用锁存值。
  logic [PA_W-1:6] f2_miss_pa_q;   // PA[39:6]（低 6 位不参与任何判定）

  // 本拍 fill 是否就是 F2 正在等的那一行（tag + set 拼回 PA[39:6]）。
  // 注意 fill 口的载荷布局是 `{tag[26:0], valid}`（valid 在 bit0，见
  // openpif_sram_l1i_tagw 的"宏载荷"注释），与读回 lane 的
  // `{parity, valid, tag[26:0]}` 不同。
  // 别的行的 fill 不会让本行出现，不能拿来唤醒 miss（否则会重发同一行请求，
  // 正是"同一 set 两份 tag"的另一条入口）。
  logic fill_line_is_miss;
  assign fill_line_is_miss = f2_miss_q && fill_tag_we_eff &&
                             l1i_fill_tag_data_i[0] &&
                             ({l1i_fill_tag_data_i[L1I_TAG_W:1],
                               l1i_fill_tag_addr_i[SET_W-1:0]}
                              == f2_miss_pa_q);

  // 在途走查记账：握手却没有同拍响应 ⇒ 该请求进了走查；任何响应都结束在途。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      itlb_walk_q     <= 1'b0;
      itlb_walk_vpn_q <= '0;
    end else if (flush_i) itlb_walk_q <= 1'b0;
    else if (itlb_resp_valid_i) begin
      itlb_walk_q <= 1'b0;
    end else if (itlb_req_fire) begin
      itlb_walk_q     <= 1'b1;
      itlb_walk_vpn_q <= f2_pc_q[VA_W-1:12];
    end
  end

  logic        itlb_fault;
  logic [4:0]  itlb_fault_cause;
  always_comb begin
    itlb_fault       = 1'b0;
    itlb_fault_cause = EXC_NONE;
    if (itlb_resp_own) begin
      if (itlb_resp_fault_i != 2'd0) begin
        itlb_fault = 1'b1;
        itlb_fault_cause = (itlb_resp_fault_i == 2'd2) ? 5'(EXC_INST_PAGE_FAULT)
                                                        : 5'(EXC_INST_ACCESS);
      end else if (!itlb_resp_perm_i[2]) begin
        itlb_fault = 1'b1;
        itlb_fault_cause = 5'(EXC_INST_PAGE_FAULT);   // X=0
      end else if (pmp_if_deny_i) begin
        // I-216：页级 X 权限已给，但 PMP 拒绝该取指页 ⇒ instruction access fault
        itlb_fault = 1'b1;
        itlb_fault_cause = 5'(EXC_INST_ACCESS);
      end
    end
  end

  // PMP 检查口：只在「本组自己的 ITLB 响应拍」有意义（其余拍 `itlb_pa` 是别的页）
  assign pmp_if_chk_req_o = itlb_resp_own;
  assign pmp_if_chk_pa_o  = itlb_pa;

  logic [L1I_TAG_W-1:0] pa_tag;
  logic                 tag_hit;
  logic [WAY_W-1:0]     hit_way;
  logic [L1I_WAYS-1:0]  tag_raw_match;   // {valid && tag 相等}（parity 前）
  logic [L1I_WAYS-1:0]  tag_match;       // 有效命中：raw && !parity_err
  logic [L1I_WAYS-1:0]  tag_par_err;     // 每 way 校验失配
  assign pa_tag = f2_pa[PA_W-1:BLK_W+L1I_IDX_W];   // PA[39:13]

  // 8 lane 并行比较：lane = {parity, valid, tag[26:0]}，lane 顺序 = way 号。
  // 单副本不变量保证至多一个 raw match；匹配 lane 的 parity 错不产生命中（按
  // miss 走 refill），非匹配 lane 的 parity 错不影响本次命中（仍上报 CER，
  // 上报 way 取最低错误 lane）。
  always_comb begin
    for (int w = 0; w < L1I_WAYS; w++) begin
      tag_lane[w]      = tag_rd_data[w*TAG_LANE_W +: TAG_LANE_W];
      tag_par_err[w]   = tag_rd_par_err[w];
      tag_raw_match[w] = tag_lane[w][L1I_TAG_W] &&                    // valid（bit 27）
                         (tag_lane[w][L1I_TAG_W-1:0] == pa_tag);      // tag[26:0]
      tag_match[w]     = tag_raw_match[w] && !tag_par_err[w];
    end
  end
  assign tag_hit = |tag_match;
  assign hit_way = way_enc(tag_match);

  logic        data_parity_err;
  assign data_parity_err = |data_chk_err;

  // 别名：VA[12] 与 PA[12] 不一致时该行存在兄弟 set 中。
  logic alias_mismatch;
  assign alias_mismatch = (f2_pc_q[12] != f2_pa[12]);

  // tag 命中 way 与当前 data Q 所属 way 不一致：补发一次 data 读（下一拍 Q 生效）。
  // 只在**本组自己的响应**拍判定：否则 tag 比较用的是别的页的 PA。
  assign f2_need_data_replay = itlb_resp_own && !itlb_fault && tag_hit &&
                               (hit_way != f2_data_way_q);
  // 命中 way 的 data 已就位但校验错：按 miss 处理（refill 会重写该行）。
  assign f2_data_bad = itlb_resp_own && !itlb_fault && tag_hit &&
                       (hit_way == f2_data_way_q) && data_parity_err;

  // 命中/失效判定：tag 整字命中 + data Q 属于该 way 且校验通过。
  logic f2_hit;
  assign f2_hit = itlb_resp_own && !itlb_fault && tag_hit &&
                  (hit_way == f2_data_way_q) && !data_parity_err;

  logic f2_faulted;
  logic [4:0] f2_fault_cause;
  // 取指 access fault 的两个来源：ITLB/PMP 的页级拒绝，或 L1I 行 refill 的总线
  //   错误（SLVERR/DECERR，`f2_miss_err_q`）。后者按组 PC 报 cause 1。
  assign f2_faulted = (itlb_resp_own && itlb_fault) || f2_miss_err_q;
  assign f2_fault_cause = f2_miss_err_q ? 5'(EXC_INST_ACCESS) : itlb_fault_cause;

  // 别名重读：本拍就改发 {预测 way, 兄弟 set}，否则命中 way 的 data 要多等两拍。
  // fill 后的旧 Q 拍（f2_fill_q）不判定，避免把旧 tag 的"无命中"当真。
  // `alias_mismatch` 只在 `itlb_resp_own` 拍有意义（f2_pa 其余拍可能是别的页）。
  assign alias_now = f2_valid_q && f2_eval_ok && itlb_resp_own && !itlb_fault &&
                     !tag_hit && alias_mismatch && !f2_alias_done_q && !f2_miss_q &&
                     !f2_fill_q && !fill_tag_we_eff;

  // 解析条件：命中/fault 即结束；未命中由下面的时序块置 miss 等 fill。
  logic f2_resolved;
  assign f2_resolved = f2_hit || f2_faulted;

  // 回训：F2 命中（含别名重读命中）时记下真实命中 way，与 data 预测无关。
  // set 取取指 VA 的 set（别名命中同样记在 VA 组上，下一轮从同一起点预测）。
  logic             wp_we;
  logic [SET_W-1:0] wp_wr_set;
  logic [WAY_W:0]   wp_wr_entry;
  assign wp_we       = f2_valid_q && f2_hit && f2_eval_ok;
  assign wp_wr_set   = f2_pc_q[12:6];
  assign wp_wr_entry = {1'b1, hit_way};

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wp_q <= '0;
    end else if (wp_we) begin
      wp_q[wp_wr_set] <= wp_wr_entry;
    end
  end

  logic f2_capture;
  logic f3_ready;

  // =========================================================================
  // T 轨 2c：F2 拍内 scan|sel 拆一级（`OPENPIF_CFG_F2_SPLIT` 门控；关掉时常量折叠）
  // =========================================================================
  // F2 拍保留 tag 比较 / miss·alias·way FSM / `fe_scan`（位图/秩），结果寄存进 s2；
  // s2 拍跑 `fe_sel`（rank/select）并直接落 `f3_ofs_*`，**同拍**用 BPU 的 `o_f3_*`
  // 影子算好本组的定案分支（`f3_pick`）寄存进 F3 —— 两者都属本组在该拍的判据：
  //   * 影子晚 3 拍（描述 T-3 的组）⇒ 本组进 s2 的第一拍（T+2）它仍停在前驱组，
  //     要等到排空拍（T+3，组进 F3）才追平到本组；故 fresh 定案在**排空拍**采
  //     （`s2_pick_drn`），第一拍只承担 I-57 锁存组/snap 的采样；
  //   * 停顿过的组由 I-57 的 `s2_snap_*` 随组携带，随时可算。
  // 否则插级后 `f3_align` 对所有组恒 0，组内截断与 F3 改道整机丢失。
  localparam bit SCAN_SPLIT = openpif_fe_depth_cfg_pkg::F2_SCAN_SPLIT;
  // FE_ALIGN_STAGES=3 的组合产物（**必须模块作用域声明**：generate 内声明对
  //   块外 always_ff 不可见，Verilator 会静默建成 1 bit 网）：
  //   * s2b_rank_c / s2b_ofs_*_c / s2b_use_b_c —— s2b 拍 rank_hi+fe_sel 产物；
  //   * s2a_gb_c/s2a_lp_c —— F2 前缀拍 rank_lo 低半（随组写 s2a_*_q）。
  /* verilator lint_off UNUSEDSIGNAL */  // FE_ALIGN_STAGES=1 时常量折叠后只写不读
  logic [1:0][31:0][5:0]    s2b_rank_c;
  logic [6:0]               s2b_ofs_A_c [3][13];
  logic                     s2b_ofs4_A_c[3][13];
  logic [6:0]               s2b_ofs_B_c [3][13];
  logic                     s2b_ofs4_B_c[3][13];
  logic [31:0]              s2b_r_bm_c;
  logic [31:0]              s2b_r_bm_s_c;
  logic                     s2b_use_b_c;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */  // FE_ALIGN_STAGES=1 时常量折叠后只写不读
  logic [1:0][3:0][5:0]     s2a_gb_q;
  logic [1:0][31:0][3:0]    s2a_lp_q;
  logic                     s2b_valid_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                s2_valid_q;
  logic [VA_W-1:0]     s2_pc_q, s2_branch_pc_q, s2_branch_tgt_q;
  logic [FTQ_ID_W-1:0] s2_ftq_q;
  logic [3:0]          s2_seq_q;
  logic [511:0]        s2_data_q;
  logic [31:0]         s2_r_bm_q, s2_r_bm_s_q, s2_t4_q;
  // 分层前缀和（2026-12-06）：TIMING 拆级档只把"字节基址 + 字节内前缀"寄存进 s2
  // （`fe_rank_lo` 低半），末级 6 bit 加在 s2 拍做（`fe_rank_hi`），与 `fe_sel` 同拍。
  // 原来整份 32×6×2 = 384 bit 的 rank 不再寄存（避免"寄存 + 重算"双份账）。
  /* verilator lint_off UNUSEDSIGNAL */  // PERF 档（SCAN_SPLIT=0）常量折叠后只写不读
  logic [1:0][3:0][5:0]  s2_gb_q;
  logic [1:0][31:0][3:0] s2_lp_q;
  /* verilator lint_on UNUSEDSIGNAL */
  // TS-21（FE_ALIGN_STAGES=3）：s2a = F2 前缀拍的 rank_lo 低半（gb/lp）；
  //   s2b = s2b 拍的组镜像 + fe_sel 三批 ofs/use_b。s2→F3 排空拍把它们随组
  //   交付 f3_ofs_*（F3 emit 的输入）。组镜像与 s2 同构（pc/ftq/seq/data/
  //   bytes/bt/fault/cause）；grp/batch 镜像字段就是这组（emit 只吃 ofs）。
  logic [VA_W-1:0]       s2b_pc_q;
  logic [FTQ_ID_W-1:0]   s2b_ftq_q;
  logic [3:0]            s2b_seq_q;
  logic [511:0]          s2b_data_q;
  logic [6:0]            s2b_bytes_q;
  logic                  s2b_bt_q, s2b_fault_q;
  logic [4:0]            s2b_cause_q;
  // TS-21: bitmap carried from F2 to s2b for fe_sel in g_s2b_sel.
  logic [31:0]            s2b_r_bm_q, s2b_r_bm_s_q;
  logic [6:0]          s2b_ofs_A [3][13];
  logic                s2b_ofs4_A[3][13];
  logic [6:0]          s2b_ofs_B [3][13];
  logic                  s2b_ofs4_B[3][13];
  logic                  s2b_use_b;
  logic                  s2b_snap_vld_q;
  logic [VA_W-1:0]       s2b_snap_pc_q, s2b_snap_tgt_q;
  logic [VA_W-1:0]       s2b_branch_pc_q, s2b_branch_tgt_q;
  logic [6:0]          s2_bytes_q;
  logic                s2_bt_q, s2_fault_q;
  logic [4:0]          s2_cause_q;
  logic                s2_snap_vld_q;
  logic [VA_W-1:0]     s2_snap_pc_q, s2_snap_tgt_q;
  // s2 的"定案窗口"：BPU 的 `o_f3_*` 影子只在该组 **F2 之后那一拍**有效（= 无停顿
  // 时它在 s2 的第一拍），停顿过的组则由 I-57 的 `s2_snap_*` 随组携带。因此定案
  // 只能在**进 s2 的第一拍**采或取锁存值：s2 被反压时束早已换成后继组，届时再算
  // 会把定案判成"无分支"（tb_f3_snap S1/S3 实测改道 0 次）。
  logic                s2_new_q;                 // 本拍是 s2 组在 s2 的第一拍
  logic                s2_selc_v_q;
  logic [VA_W-1:0]     s2_selc_pc_q, s2_selc_tgt_q;
  logic [VA_W-1:0]     s2_selc2_pc_q, s2_selc2_tgt_q;   // BPU_V2_DELIVER_TAKEN2 第二候选
  // 刀 1（TIMING 档）：`f3_insn_is_ctrl` 校验提前到 s2 拍。组在 s2 时它的
  //   `s2_selc_*`（BPU 影子定的本组分支）与 `s2_data_q`（本组 512 bit 行数据）
  //   都已就位且都是寄存器输出，而 16 bit 指令解码（`line[base +: 2]` 起）不再是
  //   F3 拍 `f3_pc_q`/`f3_data_q` 锥上的一环。身份与 `s2_selc_*_q` 同方案：随组
  //   寄存进 s2、随 s2→F3 换组一起搬进 F3；F3 拍只在组身份匹配（`s2_pick_now`）
  //   时使用，否则回退 F3 拍组合式（非 SCAN_SPLIT 档 `f3_selc_ok_q` 无人写，
  //   但回退分支恒可用 ⇒ 行为逐位相同，寄存器本身被常量折叠）。
  logic                s2_pick_ok_c;             // s2 拍组合：selc ∧ is_ctrl(s2_data)
  logic                s2_pick_ok_q;            // 与 s2_selc_*_q 同拍更新（s2_pick_now）
  logic                s2_pick_now;
  logic                f3_selc_ok_q;            // 与 f3_selc_*_q 同拍更新（s2→F3 块）
  logic [3:0]          f3_selc_ok_seq_q;       // 该校验所属组的组序号（身份匹配用）
  // TmPerfFix-1B：TIMING stage-2（SCAN_SPLIT）1-beat s2。组在 s2 第一拍直接
  //   排空进 F3，F3 拍恰好是 BPU F3R 出口描述本组的拍 → F3 组合 f3_pick 定案；
  //   只有 F2 snap / F3 反压期间影子追平（s2_hit_e）才携带预计算束。
  localparam bit S2_ONE_BEAT = SCAN_SPLIT && (FE_ALIGN_STAGES == 2);
  // 1-beat F3 timing cuts: 32-halfword ctrl bitmap precomputed from s2_data_q
  // (replaces 512-bit instruction select + decode on F3 comb path).
  logic [31:0]         s2_ctrl_map_c;
  logic [31:0]         f3_ctrl_map_q;
  // s2 是否可接纳下一组：空，或本拍正好排空给 F3（同拍排空再填）。
  // PERF 档 s2_ready ≡ f3_ready ⇒ `f2_capture` 与原实现逐位等价。
  // TS-21（3 档）：s2_ready 换成 s2b_ready —— s2b 的有效位是 s2b_valid_q，灌入拍
  //   只有两种：① s2b 空（覆盖写）；② s2 排空拍（s2b 里装的正是被交给 F3 的那一
  //   组，s2b 有效位被同一拍的 `f2_capture` 重写为新组，后写覆盖）。s2b 被占且
  //   灌入 ⇒ 丢组 ⇒ 由 ② 排除。1/2 档 s2b 恒不占，恒等原式。
  logic                s2_drain, s2b_drain, s2_ready, s2b_ready;
  // I-57c 相位修正(2-beat s2,TmPerfFix):组的自身 BPU 影子在它进 F3 的那一拍到达,
  //   比它在 s2 的第一拍晚一拍。1-beat s2（TIMING stage-2）让共享路径直接排空，
  //   由 F3 拍组合消费 F3R 出口；3 档/PERF 保留原 2-beat 相位门。
  assign s2_drain = s2_valid_q && f3_ready && !flush_i && !f3_redirect_valid_o &&
                   (S2_ONE_BEAT || !s2_new_q);
  // I-57c（TIMING 相位修正）：BPU 影子在 TIMING 档是 3 级延迟（`bpu_f3_shadow3_pc_q`），
  //   描述「3 拍前 F1 上的组」。组在 F1 第 T 拍、F2 第 T+1 拍、s2 第 T+2 拍、F3 第 T+3 拍，
  //   所以组的**自身**影子恰好在它进 F3 的那一拍到达 —— 比它在 s2 的第一拍晚一拍。
  //   若在第一拍就采（旧行为），影子还停在**前驱组**上；前驱组与本组同在一条 64 B 行时
  //   （组基址复核只比 `[VA_W-1:6]`，两组的行号可以相同），前驱组的定案分支会被错当成
  //   本组的截断点（实测：组 0x…c48 被前驱 0x…c40 的 0x…c66 截断，整段重复取指，
  //   CoreMark i10 从 1.30 M 涨到 1.72 M 拍）。修正：s2 的定案在**排空拍**
  //   （s2→F3，组进 F3、影子已描述本行）采样；第一拍只作 I-57 锁存组/snap 的采样点，
  //   不再承担「组刚捕获、影子尚未跟上」的组的定案。
  logic                s2_pick_drn;
  // 1-beat：s2 第一拍（s2_new_q=1）影子仍属前驱组，不能在这里采；排空拍由
  //   F3 组合路径定案。s2_pick_drn 只在非 1-beat 档保留（PERF/3 档兼容）。
  assign s2_pick_drn = SCAN_SPLIT && !S2_ONE_BEAT && s2_valid_q && s2_drain &&
                       !s2_snap_vld_q;
  // I-57c 补强（连续流排空拍的定案，TmPerfFix）：连续流下本组进 s2 后**下一拍**
  //   就被后继组捕获灌入（`f2_capture` 恒 1），`s2_new_q` 随之恒 1，原排空定案
  //   `s2_pick_drn` 要求的 `!s2_new_q` 在排空拍永不成立 ⇒ 本组以空定案（`f3_selc_v_q=0`）
  //   进 F3，组内截断/改道全丢，取指以未截断流跑完全程（实测 +419,927 拍 / +32%）。
  //   改为按**影子相位**采样而非排空相位：`s2_hit_e` 是本组在 s2 期间 BPU 影子
  //   （晚 3 拍链）的组基址追平 `s2_pc_q` 的单拍窗。三种情形都只命中一拍：
  //   * 连续流：命中拍 = 排空拍（影子恰好此时追平本组基址），排空拍常同时灌入后继
  //     组（`s2_new_q` 已 1），旧式永不采 —— 新式不受 `s2_new_q` 压制，命中即采；
  //   * F2 停顿过的组（`s2_new_q=0`）：首拍影子即追平本组（晚 3 拍 = 首拍），与旧
  //     直通实现首拍采到同一条影子的值逐位相同；
  //   * `s2_snap_vld_q` 锁存组：由上式 `!s2_snap_vld_q` 排除，维持 snap 优先。
  //   不设 `!s2_new_q`：命中拍若与后继组灌入同拍（`s2_new_q` 已 1），`s2_pick_now`
  //   本就因 `s2_new_q` 为真、`*_c` 用同一组基址复核现算 —— `s2_hit_e` 的价值在
  //   `s2_new_q=0` 而影子已追平的拍（停顿组中途/排空拍无灌入），让束提前就位。
  //   命中拍即排空拍（影子此时追平本组基址、`s2_pc_q` 仍是本组）：随组束在此拍
  //   由 s2→F3 块带走，身份（`f3_selc_ok_seq_q <= s2_seq_q`）与值（`*_e` 取本拍
  //   组合值）天然一致，不需要额外的身份守卫 —— 后继组灌入后 `s2_new_q` 在它自己的
  //   第一拍重新采样（新影子的组基址复核通过才置位），陈旧束自然被新值覆盖。
  logic                s2_hit_e;
  // 1-beat：第一拍（s2_new_q=1）只排空不做 s2 内采样，避免前驱同线组误配；
  //   被 F3 反压留在 s2 的组（s2_new_q=0）才在影子追平拍（s2_hit_e）捕获束。
  assign s2_hit_e = SCAN_SPLIT && s2_valid_q && (!S2_ONE_BEAT || !s2_new_q) &&
                    !s2_snap_vld_q && f3_pred_valid_i && !flush_i &&
                    (f3_pred_pc_i[VA_W-1:6] == s2_pc_q[VA_W-1:6]);
  assign s2_pick_now = s2_valid_q &&
                       (s2_snap_vld_q ||
                        (!S2_ONE_BEAT && (s2_new_q || s2_pick_drn)) ||
                        s2_hit_e);
  // TS-21：!SCAN_SPLIT（PERF 档 3 级）时 s2 不存在，s2b 自己就是排空判据；
  //   SCAN_SPLIT 时沿用 s2 的排空拍（s2b 随 s2 同拍换组）。
  assign s2b_drain = s2b_valid_q && f3_ready && !flush_i && !f3_redirect_valid_o;
  assign s2b_ready = FE_ALIGN_STAGES == 3 &&
                     (!s2b_valid_q || (SCAN_SPLIT ? s2_drain : s2b_drain));
  // 三选一（原式对 1/2 档恒等于 HEAD 的值）：3 档用 s2b_ready（s2b 被占且灌入 ⇒
  //   丢组，由 ② 排除）；1/2 档 + SCAN_SPLIT 用 s2 自己的占位；1/2 档 + !SCAN_SPLIT
  //   （PERF 档）恒等 f3_ready（HEAD 原式）。
  assign s2_ready = (FE_ALIGN_STAGES == 3) ? s2b_ready
                  : (SCAN_SPLIT ? (!s2_valid_q || s2_drain) : f3_ready);


  assign f2_capture = f2_valid_q && f2_resolved && s2_ready && f2_eval_ok;

  // ---- 宏读地址：一次只为"下一拍进入 F2 的内容"发一个地址 ----------------
  // F2 本拍解决（→F3）时读口立刻转给 F1 的组，实现 1 组/拍吞吐（frontend.md §9
  // 的 64 B/拍契约）；flush 拍 F1 上是重定向/陷阱目标，必须当拍发地址，否则
  // 目标组被丢弃、重定向后从 target+64 B 恢复（B1）。
  // tag 地址只含 set（8 way 一个字）；data 地址含 way，见 data_way_issue。
  logic rd_from_f1;
  logic [SET_W-1:0] rd_set_issue;
  logic [WAY_W-1:0] data_way_issue;

  assign rd_from_f1  = flush_i | f3_redirect_valid_o | ~f2_valid_q | f2_capture;
  // 清扫期间读口冻结：F1 不被接收（`f1_ready_o=0`）、流水已空，读出的 Q 无人消费；
  // 冻结同时避免与清扫写同拍打到同一个 set。I-593：busy 期间读口归 cacheop
  // 引擎（单行段读目标 set 的 8 lane tag 做 PA 比较；F1 已停，无冲突）。
  assign tag_rd_en   = l1i_inval_busy ? cmo_rd_en
                     : (rd_from_f1 ? f1_valid_i : f2_valid_q);
  assign rd_set_issue = rd_from_f1
                        ? f1_pc_i[12:6]
                        : (f2_pc_q[12:6] ^ ((f2_alias_q | alias_now) ? SET_ALIAS_MASK : '0));
  assign tag_rd_addr = l1i_inval_busy ? cmo_rd_set : rd_set_issue;

  // data way：F1 用预测 way 先发（预测对时 F2 同拍可判命中）；F2 内命中 way 与
  // 在途 way 不一致时改发命中 way；别名重读同拍改发 {预测 way, 兄弟 set}。
  always_comb begin
    data_way_issue = f1_way_start;
    if (!rd_from_f1) begin
      data_way_issue = f2_data_way_q;
      if (alias_now)                        data_way_issue = f2_way_pred_q;
      else if (!f2_hold_way && f2_need_data_replay && f2_eval_ok)
                                            data_way_issue = hit_way;
    end
  end
  assign data_rd_en   = ~l1i_inval_busy && (rd_from_f1 ? f1_valid_i : f2_valid_q);
  assign data_rd_addr = {data_way_issue, rd_set_issue};

  // =========================================================================
  // F3：对齐 / RVC 拼接 / 预译码
  // =========================================================================
  logic                f3_valid_q;
  logic [VA_W-1:0]     f3_pc_q;
  logic [FTQ_ID_W-1:0]          f3_ftq_q;
  logic [511:0]        f3_data_q;
  logic [VA_W-1:0]     f3_branch_pc_q;
  logic [VA_W-1:0]     f3_branch_tgt_q;
  logic [6:0]          f3_bytes_q;
  logic                f3_bt_q;
  logic                f3_fault_q;
  logic [4:0]          f3_cause_q;

  // =========================================================================
  // TS-21：BPU F3 影子相位补偿（FE_ALIGN_STAGES=3）
  // BPU 的 o_f3_* 恒描述"两拍前 F1 上的组"（core_top 的 2 拍影子链）。2 档时组
  //   也从 F1 经 F2→F3 到达 F3（也是 2 拍），影子与组严格同拍。3 档多了一拍
  //   s2b，组从 F1 到 F3 需要 3 拍，而影子仍是 2 拍 ⇒ 快照比组早到 1 拍，F3 拍
  //   的组基址复核必然失配 ⇒ taken 分支永远不被采信 ⇒ taken_pred / mispredict /
  //   redirect 全面膨胀。补偿：3 档时把 BPU 的 F3 输入各延 1 拍。2 档直通不变。
  // =========================================================================
  logic                bpu_vld_r, bpu_busy_r;
  logic [VA_W-1:0]    bpu_pc_r;
  logic [3:0]         bpu_dir_r;
  logic [3:0][VA_W-1:0] bpu_tgt_r;
  logic [1:0][15:0]   bpu_brm_r;
  logic [3:0][1:0]    bpu_slr_r;
  logic               bpu_p2v_r;
  logic [VA_W-1:0]    bpu_p2pc_r, bpu_p2tgt_r;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      bpu_vld_r <= 1'b0;  bpu_busy_r <= 1'b0;
      bpu_pc_r  <= '0;    bpu_dir_r  <= '0;
      bpu_tgt_r <= '{default: '0};
      bpu_brm_r <= '{default: '0};
      bpu_slr_r <= '{default: '0};
      bpu_p2v_r <= 1'b0;  bpu_p2pc_r <= '0;  bpu_p2tgt_r <= '0;
    end else begin
      bpu_vld_r  <= f3_pred_valid_i;  bpu_busy_r <= f3_busy_i;
      bpu_pc_r   <= f3_pred_pc_i;     bpu_dir_r  <= f3_dir_i;
      bpu_tgt_r  <= f3_target_i;
      bpu_brm_r  <= f3_br_mask_i;
      bpu_slr_r  <= f3_br_slots_i;
      bpu_p2v_r  <= f3_pred2_valid_i;
      bpu_p2pc_r <= f3_pred2_pc_i;
      bpu_p2tgt_r<= f3_pred2_target_i;
    end
  end
  // 有效值：3 档取延迟版，否则直通（2 档影子本已对齐）。
  // 注意：延迟版目前会在部分 ELF 上触发 SC-ILEN（pc 0xd00→0xc5a），
  // 因此**默认不启用**，仅用 `-DOPENPIF_CFG_F3_SHADOW_DLY` 做 A/B 实验。
  // 仅 F3 侧使用延迟版；F2/s2 仍用原版（组在 F1+2 拍，与 BPU 影子同拍）。
  // 3 级档同理不再默认延迟：I-F3R 把 `bpu_f3_pc_i` 换成晚 3 拍影子后，F3 入口拍
  // （F1+3）与影子严格同拍，原版即对齐；再延迟一级反而把定案推到晚 1 拍
  // （靠 `f3_lat_q` 吸收，白耗一拍对齐窗）。延迟版仅 `-DOPENPIF_CFG_F3_SHADOW_DLY`
  // A/B 用。
  `ifdef OPENPIF_CFG_F3_SHADOW_DLY
  localparam bit F3_SHADOW_DLY = 1'b1;
  `else
  localparam bit F3_SHADOW_DLY = 1'b0;
  `endif
  logic                bpu_vld_e, bpu_busy_e;
  logic [VA_W-1:0]    bpu_pc_e;
  logic [3:0]         bpu_dir_e;
  logic [3:0][VA_W-1:0] bpu_tgt_e;
  logic [1:0][15:0]   bpu_brm_e;
  logic [3:0][1:0]    bpu_slr_e;
  logic               bpu_p2v_e;
  logic [VA_W-1:0]    bpu_p2pc_e, bpu_p2tgt_e;
  assign bpu_vld_e   = F3_SHADOW_DLY ? bpu_vld_r   : f3_pred_valid_i;
  assign bpu_busy_e  = F3_SHADOW_DLY ? bpu_busy_r  : f3_busy_i;
  assign bpu_pc_e    = F3_SHADOW_DLY ? bpu_pc_r    : f3_pred_pc_i;
  assign bpu_dir_e   = F3_SHADOW_DLY ? bpu_dir_r   : f3_dir_i;
  assign bpu_tgt_e   = F3_SHADOW_DLY ? bpu_tgt_r   : f3_target_i;
  assign bpu_brm_e   = F3_SHADOW_DLY ? bpu_brm_r   : f3_br_mask_i;
  assign bpu_slr_e   = F3_SHADOW_DLY ? bpu_slr_r   : f3_br_slots_i;
  assign bpu_p2v_e   = F3_SHADOW_DLY ? bpu_p2v_r   : f3_pred2_valid_i;
  assign bpu_p2pc_e  = F3_SHADOW_DLY ? bpu_p2pc_r  : f3_pred2_pc_i;
  assign bpu_p2tgt_e = F3_SHADOW_DLY ? bpu_p2tgt_r : f3_pred2_target_i;

  // =========================================================================
  // F3 精预测：快照对齐 / taken 分支选择 / 重定向
  // =========================================================================
  // 采信条件（缺一不可）：
  //   * `f3_valid_q`：F3 里确实有本组；
  //   * `f3_pred_valid_i`：core_top 送来的 F2 级有效影子——BPU 没有 `o_f3_valid`，
  //     o_f3_* 只在"产生它的组"处于 F2 的下一拍成立；影子由 F2 级打一拍得到。
  //     注意它描述的是**两拍前 F1 上的组**，F2 一停顿就与本模块的 F3 组脱钩，
  //     因此另有 I-57 的 F2 期锁存（见「I-57：F3 快照随组穿越 F2 停顿」段）；
  //   * 快照属于本组：两条来源之一（I-57）——
  //     ① `f3_snap_vld_q`：本组在 F2 停顿期就把自己的快照锁进了影子，随组带进 F3；
  //     ② 组基址复核 `f3_pred_pc_i[..:6] == f3_pc_q[..:6]`：影子与 F3 组同组
  //        （只停 0 拍的组），挡住"F2 换组但 F3 还停着上一组"的错配；
  //   * `!f3_busy_i`：BPU 无效化扫描（BHT/BTB_INV）期间不采信预测（bpu.md §10）；
  //   * 非 fault 组（fault 组没有可信的 512 b 数据），且每组只采一次（`f3_lat_q`）；
  //   * 非改道触发拍（`!f3_redirect_valid_o`）：该拍 F3 里已是更年轻的错误路径组，
  //     它的样本既不该锁存、也不能重挂 pend——否则新一轮 `f3_redir_req` 会用**它的**
  //     目标覆盖锁存目标，形成"一次改道、两次触发"（实测 ITERS=1 重复执行）。
  // 目标可信度：只有 `f3_br_slots != 0`（FTB 槽存在）时才采信 `o_f3_target`。
  // 槽数为 0 时 BPU 的目标回退到 `f1_target_c`（F1 索引的 uBTB 输出，F3 拍指向的
  // 已是**后继组**），不可用；此时保留 F1 预测，交给 E1 校正。
  //
  // 只在 F3 给出**可采信的 taken 分支**时改道：不做"F3 判 not-taken 就延长组"的
  // 反向修正。原因：F3 只对每块 slot0 的方向建模（RTL 的 off/target 都取 slot0），
  // 块内第二槽 taken 不可见；用"无 taken"去覆盖 F1 的 uBTB 快速跳转会误杀正确预测。
  // 快照对齐判据（与改道开关无关：FTQ 的预测快照回填 I-25 也用它）
  // I-57：本组自己的快照可能在 F2 停顿期就已产生并被锁存（`f3_snap_vld_q`），
  // 此时既不需要、也不可能在 F3 拍再看到它——直接采信随组携带的那一条。
  // 两条来源互斥：F2 只停 0 拍的组没有锁存，快照恰好落在它的 F3 定案拍上。
  // @spec-invariant **BPU `o_f3_*` 快照束的相位差上限 = 1 拍**（T-49 与 BpuAccuracy 的接口
  //   契约）：本组进 F3 之后 1 拍内快照必须到齐（`f3_pred_pc` 仍指本组 64 B 基址）。
  //   晚 1 拍由 `f3_lat_q`（对齐拍锁存 + `f3_lat_own` 序号匹配）与 I-57 的
  //   `f3_snap_vld_q`（F2 停顿期影子锁存）吸收；**晚 2 拍即撞 `f3_lat_own` 的组序号窗口**
  //   （`f3_lat_seq_q == f3_seq_q`），会出现"上一组的定案套到下一组头上"（I-54/I-55 类）。
  //   `o_f3_override` 不在本判据里（它没有功能消费者，只喂 `unused_f3` 观测）。
  // 2c：F3 定案（`fe_scan/fe_sel` 之后由 s2 拍算好寄存下来）。声明前置：stock DC/VCS
  // 按序解析 SV，`f3_align` 先用后声明会报 Error-IND。
  logic                f3_selc_v_q;
  logic [VA_W-1:0]     f3_selc_pc_q, f3_selc_tgt_q;
  logic [VA_W-1:0]     f3_selc2_pc_q, f3_selc2_tgt_q;  // BPU_V2_DELIVER_TAKEN2 第二候选
  assign f3_align = f3_valid_q && !f3_lat_own && !f3_redirect_valid_o &&
                    !bpu_busy_e && !f3_fault_q &&
                    (SCAN_SPLIT ? (f3_selc_v_q || f3_snap_vld_q ||
                                   (f3_pred_valid_i &&
                                    (f3_pred_pc_i[VA_W-1:6] == f3_pc_q[VA_W-1:6])))
                                : (f3_snap_vld_q ||
                                   (bpu_vld_e &&
                                    (bpu_pc_e[VA_W-1:6] == f3_pc_q[VA_W-1:6]))));

  // 32 bit 分支必须整条落在本 64 B 行内（与 pc_gen 的 F1 过滤同一保守口径）：
  // 行尾的跨行指令要等下一行 stitch 才能成组，本组到行末就结束。
  function automatic logic [2:0] f3_ctz8(input logic [7:0] m);
    logic [3:0] h;
    logic [1:0] p;
    logic sel_hi, sel_p1, nz;
    nz = |m;
    sel_hi = ~(|m[3:0]);
    h = sel_hi ? m[7:4] : m[3:0];
    sel_p1 = ~(|h[1:0]);
    p = sel_p1 ? h[3:2] : h[1:0];
    return {sel_hi & nz, sel_p1 & nz, p[1] & ~p[0]};
  endfunction

  // F3 快照选中的 taken 分支必须是**真的控制转移指令**（JAL/JALR/BRANCH 或
  // RVC 的 C.J/C.JAL/C.BEQZ/C.BNEZ/C.JR/C.JALR）。
  //   fence.i 只清 uBTB 与快速跳转对（bpu.md §10），**主 FTB/BTB 的 taken 项不清**。
  //   自修改代码把某条 `j`/分支 patch 成 nop 后，主 FTB 仍在该 PC 上给出 taken；
  //   不校验就会把取指改道到旧目标，且被 patch 的 nop 没有解析动作可以纠回。
  //   实测（boot I-BOOT-KERNEL：Linux `apply_boot_alternatives` 把 0x…84194 的
  //   `j +0x80` patch 成 nop 后，F3 仍改道 0x…84214 ⇒ `[SC-ILEN d]` 退休断言）。
  //   校验通过时行为与旧实现逐位相同（良构预测的分支编码必然合法），不引入额外改道。
  function automatic logic f3_insn_is_ctrl(input logic [511:0] line,
                                           input logic [5:0]   off);
    int unsigned base;
    logic [2:0]  f3c;
    base = int'({off, 3'b000});
    if (line[base +: 2] != 2'b11) begin
      f3c = line[base + 13 +: 3];
      // C.J(101) / C.JAL(001，RV32) / C.BEQZ(110) / C.BNEZ(111)
      if ((f3c == 3'b101) || (f3c == 3'b001) ||
          (f3c == 3'b110) || (f3c == 3'b111))
        return 1'b1;
      // C.JR / C.JALR：funct4=1000，bit12=0，rs1(bits[11:7]) != 0
      return (f3c == 3'b100) && (line[base + 12] == 1'b0) &&
             (line[base + 11 +: 5] != 5'd0);
    end
    return (line[base +: 7] == 7'h6f) || (line[base +: 7] == 7'h67) ||
           (line[base +: 7] == 7'h63);
  endfunction

  // 从一份 F3 快照里选"最早可采信的 taken 分支"。判据与原先的内联扫描逐条相同：
  // 块 A→D 顺序（bpu.md §4：组级重定向取最早块）、FTB 槽存在、分支 PC 不早于组
  // pc、32 bit 分支不跨行。`grp_pc` 必须是**该快照所属组**的组起始 pc。
  //
  // BPU_V2_DELIVER_TAKEN2：额外接收 F1 侧的第二候选（pred2_pc/target，来自
  //   f1_pred_sel 的 `taken2_i/off2_i/target2_i`，经 core_top/fetch_top 透传）。
  //   语义：F1 只把**最低合格块**折成本拍一次改道；若 F3 快照里还存在该第二候选
  //   （且它晚于第一候选），则说明 F1 在"块内还有第二条 taken"处被截错了对象——
  //   此时 F3 保持第一候选为**截断点**（sel，与单候选行为逐位相同），以第二候选
  //   为**纠正目标**（sel2），把 E1 mispredict 提前成 F3 定案改道（f3_need_redir
  //   会因 corr 偏离随组携带的 F1 预测而触发）。
  //   仅 F3 定案路径消费（s2/f3 两处调用）；F2 锁存路径不传，保持单候选。
  function automatic logic f3_pick(input logic [VA_W-1:0]      grp_pc,
                                   input logic [3:0]            dir,
                                   input logic [3:0][VA_W-1:0]  tgt,
                                   input logic [1:0][15:0]      bm,
                                   input logic [3:0][1:0]       slots,
                                   output logic [VA_W-1:0]      sel_pc,
                                   output logic [VA_W-1:0]      sel_tgt,
                                   output logic [VA_W-1:0]      sel2_pc,
                                   output logic [VA_W-1:0]      sel2_tgt,
                                   input  logic                 pred2_valid,
                                   input  logic [VA_W-1:0]      pred2_pc,
                                   input  logic [VA_W-1:0]      pred2_tgt);
    // 1-beat timing cut: all candidates live in grp_pc's 64 B line (block*16 +
    // off*2 <= 62), so compare/select in 6-bit byte-offset domain and build
    // sel_pc from {line, offset} instead of 39-bit add/compare paths.
    logic [VA_W-7:0] lb_line;
    logic [5:0]      grp_off, sel_off, boff;
    logic [7:0]      mb;
    logic [2:0]      off;
    lb_line = grp_pc[VA_W-1:6];
    grp_off = grp_pc[5:0];
    f3_pick = 1'b0;
    sel_pc  = '0;
    sel_tgt = '0;
    sel2_pc = '0;
    sel2_tgt = '0;
    sel_off = '0;
    for (int b = 0; b < 4; b++) begin
      mb  = bm[b[1]][(b[0] * 8) +: 8];
      off = f3_ctz8(mb);
      boff = (6'(b) << 4) + {2'b0, off, 1'b0};
      if (!f3_pick && (|mb) && dir[b] && (slots[b] != 2'd0) &&
          (boff >= grp_off) && (boff <= 6'd60)) begin
        f3_pick = 1'b1;
        sel_off = boff;
        sel_tgt = tgt[b];
      end
    end
    if (f3_pick) sel_pc = {lb_line, sel_off};
    // BPU_V2_DELIVER_TAKEN2：sel = 第一候选（截断点，口径同单候选）；sel2 = 第
    //   二候选（纠正目标）。仅在已采到第一候选且第二候选存在且更晚时给出。
    // 同组约束：第二候选必须落在与本组同一 64 B 行（lb）内，且晚于第一候选。
    if (f3_pick && pred2_valid && (pred2_pc[VA_W-1:6] == lb_line) &&
        (pred2_pc[5:0] > sel_off)) begin
      sel2_pc  = pred2_pc;
      sel2_tgt = pred2_tgt;
    end
  endfunction

  // 刀 1（TIMING 档）：把 F3 拍的 `f3_sel_ok`（`f3_sel ∧ f3_insn_is_ctrl`）在
  // **s2 拍**先算一遍。组在 s2 时 `s2_selc_*_c`（本拍刚定的本组分支）与 `s2_data_q`
  // （本组 512 bit 行数据）都已是定值且都在寄存器上，16 bit 指令解码因此可以从
  // F3 拍的 `f3_pc_q/f3_data_q → al_data → 截断锥` 上整体前移一拍。校验函数与本式
  // 完全同一份（`f3_pick` 已保证选中 PC 落在组内、行内偏移 ≤60，故 `s2_data_q`
  // 与 `f3_data_q` 描述同一行），只是早一拍。
  //   `s2_pick_ok_e`：与 `s2_selc_*_e` 同口径 —— 本拍刚采（`s2_pick_now`）取组合值，
  //   否则保持。s2 拍写入 `s2_pick_ok_q`，s2→F3 拍随 `s2_selc_*` 束一起搬进
  //   `f3_selc_ok_q`（见下方 s2 定案窗口 / s2→F3 块）。
  logic                s2_pick_ok_e;
  assign s2_pick_ok_e  = s2_pick_now ? s2_pick_ok_c : s2_pick_ok_q;

  // I-57：锁存拍判据。快照描述的组 = 上一拍留在 F2 的那一组（`f2_hold_c` 寄存值）。
  //   * `f2_win_hit`：本拍就是该组的快照窗口——**无论快照里有没有分支**，窗口只来
  //     一次，必须消费掉；否则后继组的快照会被错挂到本组上。
  //   * `f2_pred_lat`：窗口拍里确实存在可采信的 taken 分支，才把它锁下来。
  //   * 改道/flush 拍换组，窗口作废。
  assign f2_win_hit  = f2_hold_prev_q && !f2_pred_win_q &&
                       !flush_i && !f3_redirect_valid_o;
  // I-57 组归属复核：BPU 的 o_f3_* 快照描述的是「两拍前 F1 上的组」，由
  // `f3_pred_pc_i` 给出组基址。`f2_pred_sel_c` 以 `f2_pc_q` 为 grp_pc 现算一遍，
  // 但若快照其实是**另一个组**的（F1 索引流停在更老的组上），选中的分支就属于
  // 那个老组 —— 锁存后会把它的截断点错挂到本组头上（cycle 0x1239f 实测：
  // f2_pc=0xd00，快照却是 0xcc0 组的 0xc40 分支，锁成 0xd00→0xc5a，令 seq=10 整组
  // 只剩首条 c.mv）。与 s2 拍 `f3_pred_pc_i[VA_W-1:6] == s2_pc_q[VA_W-1:6]`
  // 同口径：只在快照与本组同组时采信。
  assign f2_pred_lat = f2_win_hit && f3_pred_valid_i && !f3_busy_i &&
                       f2_pred_sel_c &&
                       (f3_pred_pc_i[VA_W-1:6] == f2_pc_q[VA_W-1:6]);

  // 锁存值用 F2 组的 pc 计算（与该组日后进 F3 时的 `f3_pc_q` 逐位相同）。
  always_comb begin
    f2_pred_sel_c = f3_pick(f2_pc_q, f3_dir_i, f3_target_i, f3_br_mask_i,
                            f3_br_slots_i, f2_pred_pc_c, f2_pred_tgt_c,
                            f2_pred_pc2_c, f2_pred_tgt2_c,
                            1'b0, '0, '0);
  end

  // F3 定案分支：随组携带（F2 期锁存）优先——它属于本组且不会随后继组的索引
  // 前进而变；否则用当拍直采的对齐快照（只停 0 拍的组走这条）。
  //
  // 2c（TIMING）：整段判据搬到 **s2 拍**并寄存。理由：BPU 的 `o_f3_*` 影子在
  // "产生它的组的 F2 下一拍"有效——插级后那一拍正是组在 s2 的拍，所以 s2 拍读到
  // 的束就是本组的（与 PERF 的 F3 拍同一相位）。这样 F3 拍只剩 emit，`f3_pick`
  // 的 `grp_pc + off` 加法/优先级链不再落在 `f3_pc_q → 写口` 上（实测该段 0.12 ns）。
  logic                s2_selc_v_c;
  logic [VA_W-1:0]     s2_selc_pc_c, s2_selc_tgt_c;
  logic [VA_W-1:0]     s2_selc2_pc_c, s2_selc2_tgt_c;
  // 有效定案值：本拍刚采（第一拍）就用组合值，否则保持值。两者在"进 s2 的同一拍
  // 就排空给 F3"时不同 —— 那时 `s2_selc_*_q` 还是上一组的（off-by-one）。
  logic                s2_selc_v_e;
  logic [VA_W-1:0]     s2_selc_pc_e, s2_selc_tgt_e;
  logic [VA_W-1:0]     s2_selc2_pc_e, s2_selc2_tgt_e;
  assign s2_selc_v_e   = s2_pick_now ? s2_selc_v_c   : s2_selc_v_q;
  assign s2_selc_pc_e  = s2_pick_now ? s2_selc_pc_c  : s2_selc_pc_q;
  assign s2_selc_tgt_e = s2_pick_now ? s2_selc_tgt_c : s2_selc_tgt_q;
  assign s2_selc2_pc_e  = s2_pick_now ? s2_selc2_pc_c  : s2_selc2_pc_q;
  assign s2_selc2_tgt_e = s2_pick_now ? s2_selc2_tgt_c : s2_selc2_tgt_q;
  always_comb begin
    s2_selc_v_c   = 1'b0;
    s2_selc_pc_c  = '0;
    s2_selc_tgt_c = '0;
    s2_selc2_pc_c  = '0;
    s2_selc2_tgt_c = '0;
    s2_pick_ok_c   = 1'b0;
    if (s2_snap_vld_q) begin
      s2_selc_v_c   = 1'b1;
      s2_selc_pc_c  = s2_snap_pc_q;
      s2_selc_tgt_c = s2_snap_tgt_q;
      // 刀 1：与 F3 拍的 `f3_sel` 同口径 —— 快照锁存路径的 `f3_sel` 恒 1。
      s2_pick_ok_c  = f3_insn_is_ctrl(s2_data_q, s2_selc_pc_c[5:0]);
    end else if ((s2_hit_e || (!S2_ONE_BEAT && (s2_new_q || s2_pick_drn))) &&
                 f3_pred_valid_i &&
                 (f3_pred_pc_i[VA_W-1:6] == s2_pc_q[VA_W-1:6])) begin
      s2_selc_v_c = f3_pick(s2_pc_q, f3_dir_i, f3_target_i, f3_br_mask_i,
                            f3_br_slots_i, s2_selc_pc_c, s2_selc_tgt_c,
                            s2_selc2_pc_c, s2_selc2_tgt_c,
                            f3_pred2_valid_i, f3_pred2_pc_i, f3_pred2_target_i);
      // 刀 1：与 F3 拍的 `f3_sel ∧ f3_insn_is_ctrl(al_data, f3_sel_pc[5:0])` 同一式，
      // 只是行数据换成 s2 里的 `s2_data_q`（同组同拍，见上方注释）。
      s2_pick_ok_c  = s2_selc_v_c && f3_insn_is_ctrl(s2_data_q, s2_selc_pc_c[5:0]);
    end
  end

  // 刀 1（TIMING 档）：F3 拍消费侧。`f3_sel_ok` 的判据仍是
  //   `f3_sel ∧ f3_insn_is_ctrl(al_data, f3_sel_pc[5:0])`，但校验来源按组身份二选一：
  //   * SCAN_SPLIT 且本组正带着随组的定案束（`f3_selc_v_q`，它与 `f3_selc_ok_q`
  //     同拍由 s2→F3 块写入）⇒ 校验结果已在 s2 拍随 `f3_selc_*_q` 束算好
  //     （`s2_pick_ok_c` 用的就是同一个 `f3_insn_is_ctrl`，只是行数据取 `s2_data_q`，
  //     与本组 F3 拍用的 `al_data` 是同一条 512 bit 行）⇒ 直接取寄存值 `f3_selc_ok_q`，
  //     16 bit 解码整体退出 F3 拍锥（`f3_pc_q/f3_data_q → 截断锥` 少一段）。
  //   * 其余情形（无定案束：F2 期锁存的快照路径 / 组在 s2 之后被消费 / 非 SCAN_SPLIT）
  //     ⇒ 回退 F3 拍组合式，与旧实现逐位相同。
  //   `f3_corr_valid` 用的也是同一个 `f3_sel_ok`，一并走这条线（两者判据本就相同）。
  //   身份匹配用随组的组序号（`f3_selc_ok_seq_q` 与 `f3_selc_*_q`/`f3_seq_q` 同拍由
  //   s2→F3 块写入）：组被消费/改道换组后不再匹配，自动回退组合式。
  //   组后半（`grp_valid_q=1`）时 `al_data` 是组后半的行数据而不再 `f3_data_q`，
  //   组合式校验的对象随之换成组后半那条行；s2 拍寄存值始终是本组自己的行，两者
  //   可不同 ⇒ 此时也回退组合式（`f3_sel_pc` 恒为本组的，只有 `al_data` 这一支被
  //   组后半覆盖）。
  //   `f3_selc_v_q=0`（本组无定案分支）时寄存值可能还是上一次 pick 的陈值，而
  //   组合式此时恒 0 ⇒ 同样回退，杜绝"陈 ok 盖过无选择"。
  logic f3_sel_ok_c;
  // 1-beat timing cut: ctrl bitmap per halfword from the group's own s2 line.
  always_comb begin
    for (int h = 0; h < 32; h++)
      s2_ctrl_map_c[h] = f3_insn_is_ctrl(s2_data_q, 6'(h * 2));
  end
  // 组合式本体放在 `al_data`/`grp_valid_q` 声明之后（DC 要求先声明后引用），
  // 见 `assign al_data` 之后的 “刀 1 消费点” 段。

  logic [1:0]          f3_brrel_f1_q;   // 声明前置：f3_corr_valid 先在下面引用
  logic [VA_W-1:0]     f3_corr_pc, f3_corr_tgt;
  logic                f3_corr_valid;
  always_comb begin
    f3_sel     = 1'b0;
    f3_sel_pc  = '0;
    f3_sel_tgt = '0;
    f3_corr_pc  = '0;
    f3_corr_tgt = '0;
    if (SCAN_SPLIT && f3_selc_v_q) begin
      f3_sel     = 1'b1;
      f3_sel_pc  = f3_selc_pc_q;
      f3_sel_tgt = f3_selc_tgt_q;
      f3_corr_pc  = f3_selc2_pc_q;
      f3_corr_tgt = f3_selc2_tgt_q;
    end else if (f3_snap_vld_q) begin
      f3_sel     = 1'b1;
      f3_sel_pc  = f3_snap_pc_q;
      f3_sel_tgt = f3_snap_tgt_q;
    end else if (bpu_vld_e &&
                 (bpu_pc_e[VA_W-1:6] == f3_pc_q[VA_W-1:6])) begin
      f3_sel = f3_pick(f3_pc_q, bpu_dir_e, bpu_tgt_e, bpu_brm_e,
                       bpu_slr_e, f3_sel_pc, f3_sel_tgt,
                       f3_corr_pc, f3_corr_tgt,
                       bpu_p2v_e, bpu_p2pc_e, bpu_p2tgt_e);
    end
    // 仅当 F1 随组携带的预测与第一候选不一致（F1 截错了/无预测）时才允许纠正；
    //   F1 已正确携带第一候选时 corr 惰性，第二条 taken 只是后续重定向。
    f3_corr_valid = f3_sel_ok && (f3_corr_pc != '0) &&
                    ((SCAN_SPLIT ? !f3_brrel_f1_q[0] :
                      (f3_branch_pc_q[VA_W-1:6] != f3_pc_q[VA_W-1:6])) ||
                     (f3_branch_pc_q[5:0] != f3_sel_pc[5:0]));
  end

  // F1 随组携带的预测（f3_bt_q/f3_branch_pc_q/f3_branch_tgt_q）与 F3 定案比较。
  // 注意不能用 BPU 的 `o_f3_override`：它在 F3 拍拿**当拍**的 o_f1_*（下一组的
  // uBTB 输出）做比较，只在"F1 索引流仍停在本组"时成立；F2 停顿/流水滞后时
  // 指向别的组，不能作为改道依据（本模块自带同源比较，见下）。
  // BPU_V2_DELIVER_TAKEN2：第二候选存在时，用**纠正目标**（f3_corr_*）做同组
  //   比较——F1 随组携带的预测若本应对着第二条 taken，则 sel 相同、corr 不同即
  //   "F1 截错了对象"，need_redir 触发把 E1 mispredict 提前成 F3 定案改道。
  logic [VA_W-1:0] f3_cpc;
  logic [VA_W-1:0] f3_cgt;
  assign f3_cpc = f3_corr_valid ? f3_corr_pc  : f3_sel_pc;
  assign f3_cgt = f3_corr_valid ? f3_corr_tgt : f3_sel_tgt;
  assign f3_need_redir = !(f3_bt_q && (f3_branch_pc_q == f3_sel_pc) &&
                           (f3_branch_tgt_q == f3_cgt));

  // 锁存的决策只在 F3 里还是"它自己那个组"时生效：组被消费/替换后，后继组必须
  // 沿用它自己随组携带的 F1 预测（`f3_branch_pc_q/f3_bt_q`），不能继承前一组的
  // 截断点或目标（I-55：0x1b00 整组被前一组的分支点截掉）。
  assign f3_lat_own    = f3_lat_q && (f3_lat_seq_q == f3_seq_q);
  // `f3_grp_done_q` 只说明"上一拍有组完成"，不说明是哪一个：改道必须等到**它
  // 自己那个组**完成（`f3_done_match`），否则会在前一组（组后半）完成的那一拍
  // 提前触发，把还没落 ibuf 的组连同它的 FTQ 条目一起作废。
  assign f3_done_match = f3_grp_done_q && (f3_done_seq_q == f3_pend_seq_q);

  // 截断/改道只在开关打开时生效（F3_OVERRIDE_EN 的理由见模块参数注释）
  assign f3_eff_valid_c = F3_OVERRIDE_EN && (f3_lat_own || (f3_align && f3_sel_ok));
  assign f3_eff_bpc_c   = f3_lat_own ? f3_eff_bpc_q  : f3_cpc;
  assign f3_eff_btgt_c  = f3_lat_own ? f3_eff_btgt_q : f3_cgt;
  // 刀 3（并行候选 + 单级 2:1）：旧式 `al_branch_pc` 是两层嵌套 mux（外层
  // `grp_valid_q`，内层 `f3_eff_valid_c`），两级选择串在同一根锥上。改成：
  //   * 三个并行候选 `f3_cpc/f3_eff_bpc_q/f3_branch_pc_q` 并行到达（候选定案
  //     `f3_eff_bpc_c` 保持名字与优先级 `lat_own > 组合定案` 不变）；
  //   * 末级才由**一个** 2:1 选择器在 `f3_eff_valid_c` 上选「F3 侧候选 vs F1
  //     随组预测」，其后唯一一次 2:1 由 `grp_valid_q` 选「组后半 vs 本拍对齐块」。
  // 每次 mux 的锥深都只有 1 级选择、两个选择锥不再共享串行级。`al_bt` 同理：
  // 内层 `f3_eff_valid_c | f3_bt_q` 先并成单 bit，末级才过 `grp_valid_q`。
  // 与旧式逐位相同（同一组选择位、同一优先级序）。`f3_eff_bpc_c/f3_eff_btgt_c`
  // 仍是锁存拍断言③的名字；`al_*_c` 就是 `al_*` 的别名（端口/emit 共用一根线）。
  // 刀 3 的实现在 `al_*` 声明之后（DC 先声明后引用），见 “刀 3 并行候选” 段。

  // ---- 改道延后一拍（关键：打断组合环）------------------------------------
  // BPU 的 o_f3_* 组合依赖 `i_f1_pc`（同一 always_comb 里的 uBTB 回退目标/override），
  // 而 `i_f1_pc` 在 F2 停顿时要跟 F2 的组走（`f2_hold` 依赖 `f2_capture`，后者
  // 依赖 tag 比较，而 tag 读地址又受改道影响）⇒ 同拍改道会形成组合环
  // (`fetch_pipe.f3_redirect_valid_o` ↔ `pc_gen.redirect_pc`)。
  // 因此把"定案改道"寄存：本组**自己的**最后一部分进入 F4 后（`f3_done_match`）
  // 才向 pc_gen 发作废。语义上仍然正确：
  //   * 本组的截断在对齐拍完成，条目带 F3 的 pred_taken/pred_target；
  //   * 改道拍 F4 里正是本组（它在写 ibuf），作废的只有 F3/F2/F1 的更年轻组；
  //   * flush（trap/E1 重定向）任何一拍都优先，且会清掉挂起的改道。
  // `f3_grp_done_q` 本身只表示"上一拍有组完成"（可能是**前一组**的组后半），
  // 故必须用组序号与挂起项匹配，否则改道会提前一拍触发：
  // 本组还没进 F4，F3 里仍是它自己的 id，`f3_kill_id` 就把这个正确路径组作废了
  // （I-55：0x1b00..0x1b38 整组丢失）。
  // 一次只挂一个改道：挂起期间**不允许更年轻的组重挂**（I-51 顺序缺陷的另一半）。
  //   0x3740 这一行（CoreMark fmt_num 补零循环）里，正确路径组 G 的 F3 定案是
  //   "taken @0x37bc → 0x800000f2"，而 F1 猜的是行内分支 0x3796 → 0x379a，于是
  //   F1 另外造出一个行内组 W(0x379a)。W 在 F3 也满足 `f3_align && f3_sel &&
  //   f3_need_redir`（它自己携带的 F1 预测同样与 0x37bc 的分支不符），旧实现
  //   用 W 的序号**覆盖**挂起项 ⇒ 改道等到 W 完成才触发，而"改道保留自己的组"
  //   恰好保住了 W ⇒ W 写进 ibuf，与 G 整行交付的内容重复（fe_chk uop-stream
  //   @0x8000379a）。G 比 W 老、一定会先完成，第一个挂起项就是正确的那个。
  assign f3_redir_req = F3_REDIR_EN && F3_OVERRIDE_EN && f3_align && f3_sel_ok &&
                        f3_need_redir && !f3_redir_pend_q;
  assign f3_redirect_valid_o     = f3_redir_pend_q && f3_done_match && !flush_i;
  assign f3_redirect_pc_o        = f3_eff_btgt_q;
  // 作废起点：改道拍 F3 里是更年轻的组（比 F2 老），F3 空则取 F2 的组。
  // 两者都空时窗口里没有错误路径组（F1 上的组尚未分配 id），不发作废。
  // 组匹配成立时本组已在 F4 里，F3 里不可能还是它（见 SIM 断言）。
  assign f3_redirect_ftq_valid_o = f3_redirect_valid_o && (f3_valid_q || f2_valid_q);
  assign f3_kill_id              = f3_valid_q ? f3_ftq_q : f2_ftq_q;
  assign f3_redirect_ftq_id_o    = f3_kill_id;

  // 改道挂起期间 F4 的准入闸门（I-51 顺序缺陷，2026-11-19）。
  //   改道的 keep-set 约定是"改道拍 F4 里是**改道自己的组**（正在写 ibuf，保留），
  //   F3/F2 里的是错误路径"。该约定只有在"挂起期间没有更年轻的组能进 F4"时成立。
  //   路预测（F2 一拍命中）让 F3 每拍都能换组：完成组最后一块刚离开 F4，F3 里的
  //   更年轻（错误路径）组下一拍就装进 F4，正好在改道拍写进 ibuf ⇒ 同一段指令
  //   交付两次（`fe_chk uop-stream` @0x8000379a / 改道目标 0x800000f2）。
  //   因此挂起期间只放行：① 改道自己的组（seq 匹配）；② 更老组的组后半（grp 里
  //   装的必然是挂起组之前进过 F3 的组——挂起期间 F3 不换组，结构上可证）。
  //   被挡住的组留在 F3/grp，改道拍由 `f3_valid_q <= 0` 一并丢弃。
  // 声明前置（stock DC 按序解析 SV）：下面两处 `assign` 就用到了组后半与对齐选择
  // 的组身份。正式定义仍在各自小节（「分组后半」「对齐输入选择」），此处只把名字
  // 提到首次使用之前，逻辑与位宽不变。
  logic                grp_valid_q;    // 分组后半（>12 条）有效
  logic [3:0]          al_seq;         // 本对齐块所属组的序号（组身份）
  logic f4_load_ok;
  assign f4_load_ok = !f3_redir_pend_q ||
                      (al_seq == f3_pend_seq_q) ||
                      (grp_valid_q && (grp_seq_q != f3_pend_seq_q));

  assign f3_valid_o      = f3_valid_q;
  assign f3_ftq_id_o     = f3_ftq_q;
  // 快照回填拍：F3 组被采信的那一拍。挂起改道期间（本组已定案）不再回填，
  // 改道拍 F3 里已是错误路径组（其 id 同拍被回收给目标组，不能覆盖）。
  assign f3_meta_valid_o = f3_align && !f3_redir_pend_q;

  assign f2_valid_o   = f2_valid_q;
  assign f2_pc_o      = f2_pc_q;
  assign f2_ftq_id_o  = f2_ftq_q;
  assign f2_hold_c    = f2_valid_q && !f2_capture && !flush_i && !f3_redirect_valid_o;
  assign f2_hold_o    = f2_hold_c;


  // 超 12 条的分组后半（同 ftq_id，下一拍继续对齐）
  logic [VA_W-1:0]     grp_pc_q;
  logic [FTQ_ID_W-1:0]          grp_ftq_q;
  logic [511:0]        grp_data_q;
  logic [5:0]          grp_off_q;
  // T-05 两级对齐：整行指令起点位图/秩（F2 拍扫描 → F3 拍发射）+ 组后半镜像
  // （TS-40：位图/秩不再随组寄存 —— 三批偏移已在 F2 拍算好并寄存）
  logic [5:0]          grp_lane_base_q;   // 组后半已经发到第几条（12/24）
  // F2 拍扫描（T-05 两级对齐）的中间量：**必须在模块作用域声明**，否则 generate
  // 块内的声明对块外 always_ff 不可见（Verilator 会隐式建 1 bit 网 ⇒ 静默失效）。
  logic [31:0]         scan_r_bm;
  logic [31:0][5:0]    scan_rank;
  logic [31:0]         scan_r_bm_s;
  logic [31:0][5:0]    scan_rank_s;
  // 分层前缀和的中间量（2026-12-06）：**同样必须在模块作用域声明** ——
  // 捕获它们的 always_ff 在 generate 之外；块内声明会被 Verilator 隐式建成
  // 1 bit 网（静默失效，见本块上方注释的同类事故）。
  logic [1:0][3:0][5:0]  scan_gb;
  logic [1:0][31:0][3:0] scan_lp;
  logic [1:0][31:0][5:0] s2_rank_c;
  // TS-21：s2a 前缀拍的组合低半（F2 拍写 s2a_*_q）；s2a_t4_c/s2b_t4_c 见
  //   g_s2b_* 生成臂（3 档的 t4 源）。
  logic [1:0][3:0][5:0]  s2a_gb_c;
  logic [1:0][31:0][3:0] s2a_lp_c;
  logic [31:0]           s2a_t4_c;
  logic [31:0]           s2b_t4_c;
  // F2 拍 rank/select 的输入：每个半字位置是否为 32 bit 指令头（只读 2 bit）
  logic [31:0]         scan_t4;
  always_comb begin
    for (int h = 0; h < 32; h++) scan_t4[h] = (data_rd_data[16*h +: 2] == 2'b11);
  end
  // TS-40 2 GHz：把 rank/select（原 F3 拍 emit 内的 `fe_sel`）搬到 **F2 拍**，
  // 与 `fe_scan` 同一拍、随 F2→F3 一起寄存。三批（lane_base 0/12/24）一次算好，
  // 组后半不再需要位图/秩镜像（省掉 4 组 224 bit 寄存器），F3 拍只做"打包"
  // （取指 / 预译码 / 截断 / 计数）—— 与 legacy 的单拍实现**流水级数不变**。
  logic [6:0]          scan_ofs_A  [3][13];
  logic                scan_ofs4_A [3][13];
  logic [6:0]          scan_ofs_B  [3][13];
  logic                scan_ofs4_B [3][13];
  logic [6:0]          f3_ofs_A    [3][13];
  logic                f3_ofs4_A   [3][13];
  logic [6:0]          f3_ofs_B    [3][13];
  logic                f3_ofs4_B   [3][13];
  logic [5:0]          al_lane_base;
  logic                grp_use_b_q;      // 该组首块消费了拼接 ⇒ 后续块沿用链 B
  logic                w_use_b;
  logic [31:0]         e_r_bm;
  logic [31:0][5:0]    e_rank;
  logic [31:0]         e_r_bm_s;
  // OFS_IN=0（0.667 档）时 emit 的 ofs_* 输入不参与逻辑：接常量 0（避免悬空告警）

  logic [31:0][5:0]    e_rank_s;
  // ---- TS-47 G/P 落地：组后半批次（1/2）预取寄存器 q1/q2 ----------------
  // 建组拍（batch-0 被 al_consume 消费且 w_more=1）把 batch-1/2 的行内偏移、
  // 4/2 B 长度与 32 bit 原始字按链选择（w_use_b）切好寄存；grp 拍由下方 P 级
  // 用它们 + grp 上下文寄存器重算 base 语义里 emit 会算出的同一批 w_*。
  // 取代旧 `grp_ofs_*` 镜像（判据/身份守恒论证见
  // reports/experiment/fe_gp_split_design.md §6）。
  logic [6:0]          gp_ofs   [2][13];
  logic                gp_l4    [2][12];
  logic [31:0]         gp_inst  [2][12];
  logic                grp_fault_q;
  logic [4:0]          grp_cause_q;
  // 组内预测 taken 的分支（组后半继续用）：I-17 —— 分支可能落在 12 条上限之后，
  // 组后半若丢掉这两项就再也截断不了，会把分支之后的错误路径指令也交付出去。
  logic                grp_bt_q;
  logic [VA_W-1:0]     grp_bpc_q;
  logic [VA_W-1:0]     grp_btgt_q;
  // 分支 PC 与组基址的 64 B 行号关系（{gt, same}），随组寄存。使 F3 emit / P 级
  // 的截断判据只剩 6 bit 偏移比较：33 bit 行号比较不再落在
  // `f3_pc_q → 对齐/发射 → ibuf 写口 / stitch_p2_q` 这条锥上。
  //   f3_brrel_f1_q ：f3_pc_q vs f3_branch_pc_q（随组携带的 F1 预测）
  //   f3_brrel_sel_q：f3_pc_q vs f3_selc_pc_q（F3 定案分支；两寄存器同拍更新，
  //                   故在组停留期间恒保持同一对值的比较结果）
  //   grp_brrel_q   ：al_line_base vs al_branch_pc（建组拍算好，grp 拍直接用）
  logic [1:0]          f3_brrel_sel_q;
  logic [1:0]          grp_brrel_q;
  // 拼接消费判据（`stitch_valid && al_pc == stitch_pc+2`）的寄存版。40 bit 等值比较
  // 曾是 `f3_pc_q → ibuf 写口 / w_stitch_*` 的锥头；在 s2→F3 拍算好随组带入 F3。
  logic                f3_consume_q;

  // 跨 64 B / 跨页的 32 bit 指令前半
  logic                stitch_valid_q;
  logic [VA_W-1:0]     stitch_pc_q;
  // TS-47 刀 1：`stitch_pc+2` 的写拍预算（消费比较 `al_pc == stitch_pc_p2_q`
  // 免掉消费锥尖的 40 bit 常量加法/借位链——全块最差家族的锥尖）。仅
  // `stitch_valid_q=1` 时被采信，无效拍的值不 care。
  logic [VA_W-1:0]     stitch_p2_q;
  logic [15:0]         stitch_hi_q;
  logic [FTQ_ID_W-1:0]          stitch_ftq_q;
  logic                stitch_page_q;

  // F4 写 bundle
  logic                f4_valid_q;
  logic [3:0]          f4_cnt_q;
  fe_ibuf_entry_t      f4_entry_q [FETCH_INST];
  logic                f4_ptaken_q [FETCH_INST];
  logic [VA_W-1:0]     f4_ptgt_q   [FETCH_INST];
  logic                f4_page_cross_q;
  logic                f4_fault_q;
  logic [VA_W-1:0]     f4_base_pc_q;
  logic [511:0]        f4_data_q;
  logic [4:0]          f4_exc_cause_q;
  logic [VA_W-1:0]     f4_exc_tval_q;
  logic [VA_W-1:0]     f4_exc_pc_q;
  // I-230：本组 fault 是"跨行 32 bit 指令的高半 parcel 被拒"⇒ mtval = mepc + 2
  logic                f4_exc_p2_q;

  // ---- 对齐输入选择 ------------------------------------------------------
  logic                al_valid;
  logic [VA_W-1:0]     al_pc;
  logic [FTQ_ID_W-1:0]          al_ftq;
  logic [511:0]        al_data;
  logic [6:0]          al_bytes;
  logic [VA_W-1:0]     al_branch_pc;
  logic [VA_W-1:0]     al_btgt;
  logic                al_bt;
  logic                al_fault;
  logic [4:0]          al_cause;

  assign al_valid     = grp_valid_q ? 1'b1 : f3_valid_q;
  assign al_pc        = grp_valid_q ? grp_pc_q : f3_pc_q;
  // 本对齐块所属组的序号（组后半沿用原组的值）：I-55 的组身份。
  assign al_seq       = grp_valid_q ? grp_seq_q : f3_seq_q;
  assign al_ftq       = grp_valid_q ? grp_ftq_q : f3_ftq_q;
  assign al_data      = grp_valid_q ? grp_data_q : f3_data_q;
  // ---- 刀 1 消费点（组合式本体；见上方声明处注释）------------------------
  always_comb begin
    if (SCAN_SPLIT && !grp_valid_q && f3_selc_v_q && (f3_seq_q == f3_selc_ok_seq_q))
      f3_sel_ok_c = f3_selc_ok_q;
    else if (SCAN_SPLIT && !grp_valid_q)
      f3_sel_ok_c = f3_sel && f3_ctrl_map_q[f3_sel_pc[5:1]];
    else
      f3_sel_ok_c = f3_sel && f3_insn_is_ctrl(al_data, f3_sel_pc[5:0]);
  end
  // ---- 刀 3 并行候选（单级 2:1；见上方注释）-----------------------------
  logic [VA_W-1:0] al_bpc_c, al_btgt_c;
  logic            al_bt_c;
  logic            al_bt_e;
  always_comb begin
    al_bt_e  = f3_eff_valid_c | f3_bt_q;
    al_bpc_c = f3_eff_valid_c ? f3_eff_bpc_c  : f3_branch_pc_q;
    al_btgt_c = f3_eff_valid_c ? f3_eff_btgt_c : f3_branch_tgt_q;
    al_bt_c   = al_bt_e;
  end
  // 刀 3 只在 TIMING/SCAN_SPLIT 档用并行候选 + 单级 2:1；PERF 档恢复原始嵌套式
  //（实测并行式使 PERF 档 Cut C 最差锥 +13 ps）。
  generate
  if (SCAN_SPLIT) begin : g_al_mux_flat
    assign al_branch_pc = grp_valid_q ? grp_bpc_q  : al_bpc_c;
    assign al_btgt      = grp_valid_q ? grp_btgt_q : al_btgt_c;
    assign al_bt        = grp_valid_q ? grp_bt_q   : al_bt_c;
  end else begin : g_al_mux_nest
    assign al_branch_pc = grp_valid_q ? grp_bpc_q
                        : (f3_eff_valid_c ? f3_eff_bpc_c : f3_branch_pc_q);
    assign al_btgt      = grp_valid_q ? grp_btgt_q
                        : (f3_eff_valid_c ? f3_eff_btgt_c : f3_branch_tgt_q);
    assign al_bt        = grp_valid_q ? grp_bt_q : (f3_eff_valid_c | f3_bt_q);
  end
  endgenerate
  // F3 决策校验（见 `f3_insn_is_ctrl`）：`f3_sel` 只有在选中 PC 上真是控制转移
  // 指令时才允许截断/改道。fence.i 不清主 FTB/BTB，自修改代码后陈旧 taken 会
  // 在这里被过滤；良构预测逐位不变。
  // 刀 1：TIMING 档 + 本组带着随组的定案束（`f3_selc_v_q`）时取 s2 拍已校验好的
  //   `f3_selc_ok_q`（与 `f3_selc_*_q` 同拍写入，见 s2→F3 块）；否则回退 F3 拍
  //   组合式。消费点（`f3_corr_valid`/`f3_eff_valid_c`/`f3_redir_req`/锁存拍）全在
  //   下方，按 `f3_sel_ok_c → f3_sel_ok` 同线消费。
  assign f3_sel_ok = f3_sel_ok_c;
  assign al_bytes     = grp_valid_q ? (7'd64 - {1'b0, grp_off_q}) : f3_bytes_q;
  // 组内截断点：F3 定案（可采信 taken 分支）优先于随组携带的 F1 预测。
  //   * 对齐拍用组合的 F3 决策（`f3_eff_*_c` 本拍即生效，F4 空闲时同拍进 F4）；
  //   * F3 被反压时用锁存值 `f3_eff_*_q`，保证晚到的对齐仍按 F3 截断；
  //   * 组后半（grp）用它在 F3 拍就带下来的 `grp_bt_q/grp_bpc_q/grp_btgt_q`。
  // （刀 3：`al_branch_pc/al_btgt/al_bt` 的定义上移到上方「F3 决策」段——
  //  并行候选 + 单级 2:1，见 `al_bpc_c/al_btgt_c/al_bt_c`。）
  // 与 `al_branch_pc` 同源的 {gt, same}：决定用 F3 定案分支还是随组 F1 预测。
  // 两个候选的比较结果都已在 s2→F3 拍寄存（见 s2→F3 块），这里只做 2 bit 选择。
  logic [1:0] f3_brrel_e;
  // 1-beat F3: selected branch is always inside grp_pc's own 64 B line
  // (f3_pick enforces byte offset <= 60), so line_rel = {same=1, gt=0}.
  assign f3_brrel_e = !f3_eff_valid_c
                      ? (SCAN_SPLIT ? f3_brrel_f1_q : line_rel(f3_pc_q[VA_W-1:6], f3_branch_pc_q[VA_W-1:6]))
                      : ((SCAN_SPLIT && !S2_ONE_BEAT) ? f3_brrel_sel_q : 2'b01);
  assign al_fault     = grp_valid_q ? grp_fault_q : f3_fault_q;
  assign al_cause     = grp_valid_q ? grp_cause_q : f3_cause_q;

  // I-230：本拍 fault 是否为"跨行/跨页 32 bit 指令的高半 parcel 被拒"。
  //   判据 = 有挂起的低半（`stitch_valid_q`，其 pc 就是那条指令的 pc）且本组
  //   pc 正好是它 +2（32 bit 指令在 IALIGN=32 下必 4 B 对齐 ⇒ 跨行只剩 +2）。
  //   该情形下 `mepc` = 低半 pc、`mtval` = 本组 pc（失败的 parcel）；否则两者同源。
  logic al_stitch_hi_fault;
  assign al_stitch_hi_fault = al_fault && stitch_valid_q &&
                              (al_pc == stitch_p2_q);

  // F3 只在无分组后半、且 F4 本拍能收时接收新请求。F4 的"能收"= 空，或**正被
  // ibuf 接收**（直通装载：本拍写掉的旧内容已在写口上，F4 可以被新组覆盖）。
  // 旧实现要求 F4 必须空，于是每组固定占 3 拍（F2→F3 传递、F3→F4 装载、F4→ibuf
  // 提交），稳态吞吐只有 64 B / 3 拍。直通后"F4 写旧组"与"F3 装新组"同拍进行，
  // 稳态 1 组/拍（frontend.md §9 的 64 B/拍契约）。相对时序不变：F4 的内容仍然在
  // **装载的下一拍**写 ibuf，改道的挂起/触发（`f3_grp_done_q`）也仍以装载拍为界，
  // 因此 I-51/I-55 的 keep-set 论证与旧实现逐条成立。
  // `ibuf_rdy_f4`（"F4 里的旧组会被 ibuf 收走"）用**与条数无关**的上界
  // `ibuf_room_any_i`（space ≥ 12 且 credit ≥ 24），不用精确的 `ibuf_wr_ready_i`：
  // 直写路径会让 `ibuf_wr_cnt_i` 组合依赖 F3 对齐扫描的输出，而 `ibuf_wr_ready_i`
  // 又依赖 `wr_cnt_i`，两者一接上就形成组合环
  // （wr_cnt → wr_ready → f3_ready/f4_ld → f1_ready → ftq_alloc_fire →
  //  bpu_f1_valid → uBTB → o_f3_* → f3_sel → 对齐扫描 → wr_cnt）。
  // 上界口径更保守（F4 里的组最多 12 条，所以"能收"⇒ 上界成立），代价是
  // ibuf 只剩 0..11 个空位时前端多停一拍——本用例前端有 3× 余量，实测无影响。
  logic ibuf_rdy_f4;
  assign ibuf_rdy_f4 = F4_BYPASS_EN ? ibuf_room_any_i : ibuf_wr_ready_i;
  assign f3_ready = (!f4_valid_q || ibuf_rdy_f4) && !grp_valid_q;

  // 命中/fault 已成立、但 F3 本拍收不了（F4 或组后半占着）⇒ 路扫描与读地址一起
  // 冻结。旧实现只冻结"进 F3"却照常推进 way：下一拍比较 way+1，命中被判成
  // miss，扫完 8 路后置 `f2_miss_q`（假 ICACHE_MISS），该组只能等一个永远不会
  // 到来的 tag fill（行本来就在 cache 里）——CoreMark 上表现为整核停摆。
  // 2c：已解析但本拍走不掉（s2 占着且不排空）。PERF 档 s2_ready ≡ f3_ready ⇒ 等价。
  assign f2_hold_way = f2_valid_q && f2_resolved && !s2_ready;

  // ---- 预译码 ------------------------------------------------------------
  // 实现在 openpif_fe_types_pkg（唯一实现点）：loop buffer 命中侧写回 ibuf 时
  // 没有预译码位可用，必须从 inst 重算同一份结果（N-03/N-04）。
  function automatic fe_pred_t predecode(input logic [31:0] inst, input logic [1:0] len);
    predecode = fe_predecode(inst, len);
  endfunction

  function automatic logic [1:0] uop_count(input logic [31:0] inst, input logic [1:0] len);
    uop_count = fe_uop_count(inst, len);
  endfunction

  // ---- 顺序对齐扫描（I-189 抽取到 openpif_fe_align）-----------------------
  // 语义逐字搬移；`al_line_base` 因为 fetch_pipe 自己也用（f4_base_pc_q/grp_pc_q/
  // fetch_pkt），留在本模块计算并作为输入传下去。
  // 组基址（fetch_pipe 自己也用：f4_base_pc_q / grp_pc_q / fetch_pkt）
  logic [VA_W-1:0] al_line_base;
  assign al_line_base = {al_pc[VA_W-1:6], 6'b0};

  // 对齐结果（`w_*` = 终值：grp 拍取 P 级（pw_*），其余取 `e_*`；见 generate 后的
  // 终值选择）。`e_*` = `openpif_fe_align`/`openpif_fe_emit` 的原始输出——
  // ALIGN_TWO_STAGE=1 时 emit 只描述 batch-0（输入接 f3_* 直连）。
  logic [FETCH_INST-1:0][31:0]     e_inst;
  logic [FETCH_INST-1:0][VA_W-1:0] e_pc;
  logic [FETCH_INST-1:0][7:0]      e_ofs;
  logic [FETCH_INST-1:0][1:0]      e_len;
  logic [FETCH_INST-1:0][1:0]      e_uop;
  logic [FETCH_INST-1:0][5:0]      e_pred;
  logic [FETCH_INST-1:0]           e_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] e_ptgt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] e_ftq;
  logic [3:0]                      e_cnt;
  logic                            e_more;
  logic [5:0]                      e_next_off;
  logic                            e_stitch_valid;
  logic [VA_W-1:0]                 e_stitch_pc;
  logic [15:0]                     e_stitch_hi;
  logic                            e_stitch_page;
  logic                            e_page_cross_hit;
  logic                            e_rvc_stitch_hit;
  logic                            e_use_b;
  logic                            e_lane_valid [FETCH_INST];
  logic [FETCH_INST-1:0][31:0]     w_inst;
  logic [FETCH_INST-1:0][VA_W-1:0] w_pc;
  logic [FETCH_INST-1:0][7:0]      w_ofs;
  logic [FETCH_INST-1:0][1:0]      w_len;
  logic [FETCH_INST-1:0][1:0]      w_uop;
  logic [FETCH_INST-1:0][5:0]      w_pred;
  logic [FETCH_INST-1:0]           w_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] w_ptgt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] w_ftq;
  logic [3:0]                      w_cnt;
  logic                            w_more;
  logic [5:0]                      w_next_off;
  logic                            w_stitch_valid;
  logic [VA_W-1:0]                 w_stitch_pc;
  logic [VA_W-1:0]                 w_stitch_p2;
  logic [15:0]                     w_stitch_hi;
  logic                            w_stitch_page;
  logic                            w_page_cross_hit;
  logic                            w_rvc_stitch_hit;

  generate
  if (!ALIGN_TWO_STAGE) begin : g_align_single
  // ---------------------------------------------------------------------
  // 回退/对照：单拍对齐（T-07 交付态）。`ALIGN_TWO_STAGE=0` 时逐位等价。
  // ---------------------------------------------------------------------
  openpif_fe_align #(
      .FE_BR_OFF6        (FE_BR_OFF6),
      .ALIGN_IMPL_PREFIX (ALIGN_IMPL_PREFIX)
  ) u_align (
      .al_valid       (al_valid),
      .al_pc          (al_pc),
      .al_data        (al_data),
      .al_bytes       (al_bytes),
      .al_bt          (al_bt),
      .al_branch_pc   (al_branch_pc),
      .al_btgt        (al_btgt),
      .al_fault       (al_fault),
      .al_ftq         (al_ftq),
      .al_line_base   (al_line_base),
      .grp_valid_q    (grp_valid_q),
      .grp_off_q      (grp_off_q),
      .f3_pc_lo       (f3_pc_q[5:0]),
      .stitch_valid_q (stitch_valid_q),
      .stitch_pc_q    (stitch_pc_q),
      .stitch_hi_q    (stitch_hi_q),
      .stitch_ftq_q   (stitch_ftq_q),
      .stitch_page_q  (stitch_page_q),
      .w_inst         (e_inst),
      .w_pc           (e_pc),
      .w_ofs          (e_ofs),
      .w_len          (e_len),
      .w_uop          (e_uop),
      .w_pred         (e_pred),
      .w_ptaken       (e_ptaken),
      .w_ptgt         (e_ptgt),
      .w_ftq          (e_ftq),
      .w_cnt          (e_cnt),
      .w_more         (e_more),
      .w_next_off     (e_next_off),
      .w_stitch_valid (e_stitch_valid),
      .w_stitch_pc    (e_stitch_pc),
      .w_stitch_hi    (e_stitch_hi),
      .w_stitch_page  (e_stitch_page),
      .w_page_cross_hit(e_page_cross_hit),
      .w_rvc_stitch_hit(e_rvc_stitch_hit)
  );
  end else begin : g_align_two
  // ---------------------------------------------------------------------
  // T-05：两级拆分（交付态）
  // ---------------------------------------------------------------------
  // 为什么要拆：单拍锥 257 级 / 3.42 ns（`grp_valid_q → u_ibuf/ptgt_q`）。锥里只有
  // 「12 条指令的偏移链」是真串行（12 × (64:1 取 2 bit + 3 bit 加) ≈ 120 级），
  // 其余都在偏移已知后可全并行。于是：
  //   * **F2 拍**（组在 F2、`data_rd_data` 已是本组行数据的那一拍）跑
  //     `openpif_fe_scan`：只读 2 bit/半字，用「位图 + 仿射矩阵前缀积」把整行
  //     最多 32 条指令的起点一次算出（log 深度），随组寄存；
  //   * **F3 拍**跑 `openpif_fe_emit`：用寄存的位图/秩做 rank/select 取本批
  //     12 条，再做取指/预译码/截断/上限切分 —— 这是原对齐级里真正并行的部分。
  // 流水级数与原来完全相同（F2 → F3 → F4 → ibuf），**CPI 不变**；省掉的是
  // F3 里的串行扫描。整行只扫一次：组后半（>12 条）用 `grp_lane_base_q` 从同
  // 一份位图再选一批（+12/+24），语义与原"组后半重扫"逐位相同（起点确定后
  // 偏移链唯一），节拍也不变。
  //
  // 扫描起点/数据取的是**本组**：F2 组的 pc（`f2_pc_q`）与它自己的读数据
  // `data_rd_data`（RDLAT=1 的宏输出，本拍稳定）。`f2_capture` 成立时寄存进
  // F3 级，与 `f3_data_q` 同拍同源。
  // 组后半（grp）与 F3 里的新组**可能同拍并存**（本拍对齐结果产出组后半的同时
  // F2 组被收进 F3），因此位图/秩/基址都要有 grp 镜像（与 grp_data_q 同构）。
  assign al_lane_base = grp_valid_q ? grp_lane_base_q : 6'd0;
  // F3 拍的偏移来自寄存器（F2 拍已算好并寄存）。TS-47 G/P 落地：emit 只描述
  // **batch-0**（ofs 固定取第 0 批、lane_base=0、grp_use_b=0，源接 f3_* 直连）；
  // batch-1/2 的偏移/取字由建组拍预算进 gp_* 寄存器，grp 拍由下方 P 级给出 w_*。
  // 位图/秩只在 F2 拍用（三批偏移已算好），F3 拍不再需要；`e_r_bm` 等保留成常量
  // 供 `fe_emit` 的 OFS_IN=1 分支（它不读这些口）。
  assign e_r_bm   = '0;
  assign e_rank   = '0;
  assign e_r_bm_s = '0;
  assign e_rank_s = '0;

  // ---------------------------------------------------------------------
  // TS-21：F2 拍内部的拆档（`FE_ALIGN_STAGES`）
  //   * 1/2（交付 0.667 档）：F2 整份 scan（或 s2 拆级档的 bmap+rank_lo 低半），
  //     F3 拍 rank_hi/select + emit；
  //   * 3（2 GHz 档）：F2 = bmap + rank_lo（前缀拍，arrival ≈0.16+0.10）→ s2a
  //     寄存 → s2b 拍 rank_hi（末级 6 bit 加）+ fe_sel（≈0.15）→ F3 拍只剩 emit。
  //     位图不再跨拍寄存（fe_sel 只用 rank；t4 由行数据重算 —— 3 档的行数据在
  //     s2b 拍取 s2b_data_q，即本组自己的 512 bit，位图/秩/选择全在同一拍闭合）。
  //     **rank 不整份寄存、也不重算**：低半只算一次（s2a 写拍）、高半只算一次
  //     （s2b 排空拍）。
  //   与 s2 档（SCAN_SPLIT）正交：PERF 档 3 级 = F2→s2→s2b→F3（s2 退化为搬运拍）；
  //   TIMING 档叠加时 s2 承载组数据 + 低半（与本档同构）。
  // ---------------------------------------------------------------------
  if (FE_ALIGN_STAGES == 3) begin : g_scan_a3         // F2 前缀拍：bmap + rank_lo
    openpif_fe_bmap #(.SCAN_POS(32)) u_bmap (
        .start_off      (f2_pc_q[5:0]),
        .line           (data_rd_data),
        .r_bm           (scan_r_bm),
        .r_bm_s         (scan_r_bm_s)
    );
    openpif_fe_rank_lo #(.SCAN_POS(32)) u_rank_lo (
        .rb ({scan_r_bm_s, scan_r_bm}),
        .gb (s2a_gb_c),
        .lp (s2a_lp_c)
    );
    /* verilator lint_off UNUSEDSIGNAL */  // s2a_t4_c：3 档留档（t4 源 = s2b 拍）
    always_comb begin
      for (int h = 0; h < 32; h++)
        s2a_t4_c[h] = (data_rd_data[16*h +: 2] == 2'b11);
    end
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_align_two_old                   // 1/2：两级档（原 g_scan_split/full）
    // 分层前缀和的流水切点（2026-12-06）：TIMING 拆级档 F2 只跑
    //   `fe_bmap`（前缀积，arrival 0.16）→ `fe_rank_lo`（字节计数 + 基址 + 字节内
    //   前缀，约 0.10）；低半随组寄存进 s2，s2 拍跑 `fe_rank_hi`（末级 6 bit 加）
    //   与 `fe_sel`。**rank 不整份寄存、也不重算**：低半只算一次、高半只算一次。
    // PERF 档（!SCAN_SPLIT）仍走 `openpif_fe_scan` 单拍整份（行为逐位不变）。
    if (SCAN_SPLIT) begin : g_scan_split
      openpif_fe_bmap #(.SCAN_POS(32)) u_bmap (
          .start_off      (f2_pc_q[5:0]),
          .line           (data_rd_data),
          .r_bm           (scan_r_bm),
          .r_bm_s         (scan_r_bm_s)
      );
      openpif_fe_rank_lo #(.SCAN_POS(32)) u_rank_lo (
          .rb ({scan_r_bm_s, scan_r_bm}),
          .gb (scan_gb),
          .lp (scan_lp)
      );
      assign scan_rank   = '0;
      assign scan_rank_s = '0;
      openpif_fe_rank_hi #(.SCAN_POS(32)) u_rank_hi (
          .gb     (s2_gb_q),
          .lp     (s2_lp_q),
          .rank   (s2_rank_c[0]),
          .rank_s (s2_rank_c[1])
      );
    end else begin : g_scan_full
      openpif_fe_scan u_scan (
          .start_off      (f2_pc_q[5:0]),
          .line           (data_rd_data),
          .r_bm           (scan_r_bm),
          .rank           (scan_rank),
          .r_bm_s         (scan_r_bm_s),
          .rank_s         (scan_rank_s)
      );
      assign scan_gb    = '0;
      assign scan_lp    = '0;
      assign s2_rank_c  = '0;
    end
  end

  // ---------------------------------------------------------------------
  // s2b 拍（FE_ALIGN_STAGES=3）：rank_hi（s2a 低半 → 秩）+ fe_sel 三批。
  //   fe_sel 不用位图（只用 rank/t4）：rank 来自 s2a 寄存值，t4 从本组行数据
  //   （s2b_data_q）重算 ⇒ 与 F2 拍的 t4 逐位相同（同一行数据）。
  // ---------------------------------------------------------------------
  if (FE_ALIGN_STAGES == 3) begin : g_s2b_sel
    openpif_fe_rank_hi #(.SCAN_POS(32)) u_rank_hi (
        .gb     (s2a_gb_q),
        .lp     (s2a_lp_q),
        .rank   (s2b_rank_c[0]),
        .rank_s (s2b_rank_c[1])
    );
    always_comb begin
      for (int h = 0; h < 32; h++)
        s2b_t4_c[h] = (s2b_data_q[16*h +: 2] == 2'b11);
    end
    for (genvar gb = 0; gb < 3; gb++) begin : g_sel_b3
      openpif_fe_sel #(.NL(12)) u_sel (
          .r_bm     (s2b_r_bm_c),
          .rank     (s2b_rank_c[0]),
          .r_bm_s   (s2b_r_bm_s_c),
          .rank_s   (s2b_rank_c[1]),
          .t4       (s2b_t4_c),
          .lane_base(6'(gb * 12)),
          .oA       (s2b_ofs_A_c[gb]),
          .l4A      (s2b_ofs4_A_c[gb]),
          .oB       (s2b_ofs_B_c[gb]),
          .l4B      (s2b_ofs4_B_c[gb])
      );
    end
  end

  // 2c：`fe_sel` 的输入。1/2 档：PERF = 本拍 scan（F2 拍算完随组寄存）；
  //       TIMING = s2 级寄存的位图 + s2 拍算出的分层秩。3 档：s2b 拍的位图/秩
  //       见 g_s2b_sel（t4 源不同：s2b_data_q）。
  logic [31:0]         sel_r_bm_c, sel_r_bm_s_c, sel_t4_c;
  logic [31:0][5:0]    sel_rank_c, sel_rank_s_c;
  assign sel_r_bm_c   = (SCAN_SPLIT && FE_ALIGN_STAGES != 3) ? s2_r_bm_q   : scan_r_bm;
  assign sel_rank_c   = FE_ALIGN_STAGES == 3 ? s2b_rank_c[0]
                        : (SCAN_SPLIT ? s2_rank_c[0] : scan_rank);
  assign sel_r_bm_s_c = (SCAN_SPLIT && FE_ALIGN_STAGES != 3) ? s2_r_bm_s_q : scan_r_bm_s;
  assign sel_rank_s_c = FE_ALIGN_STAGES == 3 ? s2b_rank_c[1]
                        : (SCAN_SPLIT ? s2_rank_c[1] : scan_rank_s);
  assign sel_t4_c     = (SCAN_SPLIT && FE_ALIGN_STAGES != 3) ? s2_t4_q     : scan_t4;
  // 3 档：fe_sel 吃位图（rank 判据的伴生输入）——s2b 拍的位图必须与组数据
  //   同拍寄存（F2 capture 写入），不能取 scan_r_bm（s2b 拍可能已换组）。
  assign s2b_r_bm_c   = s2b_r_bm_q;
  assign s2b_r_bm_s_c = s2b_r_bm_s_q;

  // 三批 rank/select（1/2 档：PERF = F2 拍组合；TIMING = s2 拍组合；3 档在
  //   g_s2b_sel（s2b 拍）。结果都随排空/捕获拍落 f3_ofs/s2b_ofs；批 1/2 供
  //   建组拍的 gp 预算）
  if (FE_ALIGN_STAGES != 3) begin : g_sel_old
    for (genvar gb = 0; gb < 3; gb++) begin : g_sel
      openpif_fe_sel #(.NL(12)) u_sel (
          .r_bm     (sel_r_bm_c),
          .rank     (sel_rank_c),
          .r_bm_s   (sel_r_bm_s_c),
          .rank_s   (sel_rank_s_c),
          .t4       (sel_t4_c),
          .lane_base(6'(gb * 12)),
          .oA       (scan_ofs_A[gb]),
          .l4A      (scan_ofs4_A[gb]),
          .oB       (scan_ofs_B[gb]),
          .l4B      (scan_ofs4_B[gb])
      );
    end
  end

  // TS-21：s2b 拍组合产物（comb）到排空拍才整体换成新组（s2→F3 块的 s2b_ofs_*
  //   写），所以**不设组合镜像**：comb 产物只经该块的寄存驱动写进 s2b_ofs_*。

  // 3 档：s2b 排空拍 use_b 的链定案来源 —— fe_sel 不输出 use_b，与 1/2 档同式
  //   由下游按"组首条消费拼接"重算不可得（那是 F3 的 e_use_b）⇒ 这里保守取
  //   0：3 档的 grp 拍沿用 1/2 档口径（grp_use_b_q 由建组拍的 e_use_b 写入）。
  assign s2b_use_b_c = 1'b0;

  openpif_fe_emit #(
      .FE_BR_OFF6   (FE_BR_OFF6),
      .OFS_IN       (1'b1),
      // 分支行号关系在 F3 前寄存/由寄存器算好，F3 拍不再有 33 bit 比较器。
      // PERF 档由 f3_brrel_e 从寄存器算行关系；TIMING 档用 s2 拍寄存值。
      .BR_REL_IN    (1'b1),
      // 同上：拼接消费判据（40 bit 等值）也在 s2→F3 拍寄存。
      .CONSUME_IN   (SCAN_SPLIT)
  ) u_emit (
      .r_bm            (e_r_bm),
      .rank            (e_rank),
      .r_bm_s          (e_r_bm_s),
      .rank_s          (e_rank_s),
      .lane_base       (6'd0),
      .grp_use_b       (1'b0),
      .ofs_A           (f3_ofs_A [0]),
      .ofs4_A          (f3_ofs4_A[0]),
      .ofs_B           (f3_ofs_B [0]),
      .ofs4_B          (f3_ofs4_B[0]),
      .al_valid        (f3_valid_q),
      .al_pc           (f3_pc_q),
      .al_data         (f3_data_q),
      .al_bytes        (f3_bytes_q),
      // 刀 3：与 `al_bt/al_branch_pc/al_btgt` 同根线（并行候选 + 单级 2:1，
      // 见上方「F3 决策」段）——emit 永远只看 F3 里的组（`grp_valid_q=0` 侧）。
      .al_bt           (al_bt_c),
      .al_branch_pc    (al_bpc_c),
      .al_btgt         (al_btgt_c),
      .al_fault        (f3_fault_q),
      .al_ftq          (f3_ftq_q),
      .al_line_base    ({f3_pc_q[VA_W-1:6], 6'b0}),
      .br_rel_i        (f3_brrel_e),
      .stitch_valid_q  (stitch_valid_q),
      .stitch_consume_i(f3_consume_q),
      .stitch_pc_p2_i  (stitch_p2_q),
      .stitch_pc_q     (stitch_pc_q),
      .stitch_hi_q     (stitch_hi_q),
      .stitch_ftq_q    (stitch_ftq_q),
      .stitch_page_q   (stitch_page_q),
      .w_inst          (e_inst),
      .w_pc            (e_pc),
      .w_ofs           (e_ofs),
      .w_len           (e_len),
      .w_uop           (e_uop),
      .w_pred          (e_pred),
      .w_ptaken        (e_ptaken),
      .w_ptgt          (e_ptgt),
      .w_ftq           (e_ftq),
      .w_valid_o       (e_lane_valid),
      .w_cnt           (e_cnt),
      .w_more          (e_more),
      .w_next_off      (e_next_off),
      .w_stitch_valid  (e_stitch_valid),
      .w_stitch_pc     (e_stitch_pc),
      .w_stitch_hi     (e_stitch_hi),
      .w_stitch_page   (e_stitch_page),
      .w_page_cross_hit(e_page_cross_hit),
      .w_rvc_stitch_hit(e_rvc_stitch_hit),
      .w_use_b_o       (e_use_b)
  );
  end
  endgenerate

  // =======================================================================
  // TS-47 G/P 落地：P 级（grp 拍）+ `w_*` 终值选择
  // =======================================================================
  // 语义 = base 语义里 emit 在 grp 拍用 grp 源重算出的同一批 w_*（逐位）。
  // 判据输入全部是寄存器：`grp_pc_q/grp_off_q/grp_bt_q/grp_bpc_q/grp_btgt_q/
  // grp_ftq_q/grp_data_q` 与建组拍预算的 `gp_ofs/gp_l4/gp_inst`（q1/q2，按
  // `grp_lane_base_q` 12/24 二选一）。grp 拍的拼接消费判据 `p_stitch_c ≡ 0`
  // （`stitch_pc+2` 是下一行基址、`grp_pc_q` 是本行基址）⇒ 无 lane0 拼接例外、
  // 无 use_shift，链选择已在建组拍定案（`grp_use_b_q`）。守恒论证见
  // reports/experiment/fe_gp_split_design.md §6.1–§6.3。
  logic       gp_use_eff;             // grp 拍（ALIGN_TWO_STAGE=0 时常量折叠为 0）
  logic       gp_sel_q1;              // grp_lane_base_q==12 → q1，否则 q2
  logic [6:0] gp_ofs_s  [13];
  logic       gp_l4_s   [12];
  logic [31:0] gp_inst_s [12];
  // 建组拍侧锥：batch-1/2 两链**平行**切片，再按链选择二选一（选链信号到达晚，
  // 切片先从 f3_data_q/f3_ofs_* 寄存器并行算完，寄存器入口只有一级 2:1）。
  logic [31:0] gp_slice_a [2][12];
  logic [31:0] gp_slice_b [2][12];
  always_comb begin
    for (int bb = 0; bb < 2; bb++)
      for (int ii = 0; ii < 12; ii++) begin
        gp_slice_a[bb][ii] = f3_data_q[{f3_ofs_A[bb+1][ii][5:0], 3'b000} +: 32];
        gp_slice_b[bb][ii] = f3_data_q[{f3_ofs_B[bb+1][ii][5:0], 3'b000} +: 32];
      end
    for (int i = 0; i < 13; i++)
      gp_ofs_s[i] = gp_sel_q1 ? gp_ofs[0][i] : gp_ofs[1][i];
    for (int i = 0; i < 12; i++) begin
      gp_l4_s[i]   = gp_sel_q1 ? gp_l4[0][i]   : gp_l4[1][i];
      gp_inst_s[i] = gp_sel_q1 ? gp_inst[0][i] : gp_inst[1][i];
    end
  end

  // ---- 行内判据（与 fe_emit 同式；窗口终点 64 − grp_off_q + 本批首条偏移）----
  logic       p_atbr   [12];
  logic       p_past   [12];
  logic       p_stradc [12];
  logic       p_term   [12];
  logic       p_strad  [12];
  logic       p_valid  [12];
  logic [2:0] p_lenb   [12];
  logic [VA_W-1:0] p_vpc [12];
  logic [6:0] p_end_off;
  logic [5:0] p_al_off0;
  logic       p_br_same_line;
  logic       p_br_line_gt;
  // （`p_br_off6` 旧名；位段比较已改用 `p_br_61`/`p_br_b0`）
  logic [5:0] p_br_61;      // 刀 2：`p_br_off6[6:1]` = `{1'b0, grp_bpc_q[5:1]}`（bit6 恒 0）
  logic [6:0] p_br_off6;    // PERF 档原始 7 bit 比较用（`{1'b0, grp_bpc_q[5:0]}`）
  logic       p_br_b0;      // 刀 2：`grp_bpc_q[0]`（分支偏移可能为奇：指令中间截断）
  assign gp_use_eff      = ALIGN_TWO_STAGE && grp_valid_q;
  assign gp_sel_q1       = (grp_lane_base_q == 6'd12);
  assign p_al_off0       = gp_ofs_s[0][5:0];
  // 行号关系在建组拍寄存（`grp_brrel_q`，见 grp 捕获处）⇒ grp 拍只剩 6 bit 偏移比较。
  assign p_br_same_line  = grp_brrel_q[0];
  assign p_br_line_gt    = grp_brrel_q[1];
  assign p_br_61         = {1'b0, grp_bpc_q[5:1]};  // = p_br_off6[6:1]（bit6 恒 0）
  assign p_br_off6       = {1'b0, grp_bpc_q[5:0]};  // PERF 档 7 bit 比较
  assign p_br_b0         = grp_bpc_q[0];
  always_comb begin
    p_end_off = (7'd64 - {1'b0, grp_off_q}) + {1'b0, p_al_off0};
    if (p_end_off > 7'd64) p_end_off = 7'd64;
  end
  // ---- 零拍锥头拆分：`p_vpc = grp_pc_q + gp_ofs_s` 的 38 bit 进位链 ----
  // 实测（`feNets`，多 Vt 块级 flat）该锥头 31 级里约 20 级是这条加法（DC 在
  // 面积压力下选了波纹式）；偏移只有 7 bit ⇒ 改成"低位 7 bit 加 + 高位 +1 并行
  // 预算 + 末级 1 级 2:1"，**逐位等价**（同一算术：低位进位正是高位增量）。
  logic [7:0]      p_lo   [12];
  logic [VA_W-8:0] p_hi   [12];
  logic [VA_W-8:0] p_hi_p1[12];
  always_comb begin
    for (int i = 0; i < 12; i++) begin
      p_lo[i]    = {1'b0, grp_pc_q[6:0]} + {1'b0, gp_ofs_s[i]};
      p_hi[i]    = grp_pc_q[VA_W-1:7];
      p_hi_p1[i] = grp_pc_q[VA_W-1:7] + 1'b1;
    end
  end
  always_comb begin
    logic [11:0] cnd, inc;
    for (int i = 0; i < 12; i++) begin
      p_lenb[i]   = gp_l4_s[i] ? 3'd4 : 3'd2;
      p_vpc[i]    = {p_lo[i][7] ? p_hi_p1[i] : p_hi[i], p_lo[i][6:0]};
      if (SCAN_SPLIT) begin
        p_atbr[i]   = grp_bt_q && p_br_same_line &&
                      (gp_ofs_s[i][6:1] == p_br_61) && (gp_ofs_s[i][0] == p_br_b0);
        p_past[i]   = grp_bt_q && (p_br_line_gt ||
                                   (p_br_same_line &&
                                    ((gp_ofs_s[i][6:1] > p_br_61) ||
                                     ((gp_ofs_s[i][6:1] == p_br_61) && (gp_ofs_s[i][0] > p_br_b0)))));
      end else begin
        p_atbr[i]   = grp_bt_q && p_br_same_line && (gp_ofs_s[i] == p_br_off6);
        p_past[i]   = grp_bt_q && (p_br_line_gt ||
                                   (p_br_same_line && (gp_ofs_s[i] > p_br_off6)));
      end
      p_stradc[i] = (gp_ofs_s[i] < p_end_off) &&
                    (gp_ofs_s[i] + {4'd0, p_lenb[i]} > 7'd64) &&
                    (gp_ofs_s[i] < 7'd64);
    end
    // 前缀终止：并行前缀 OR（term[i] = OR_{j<i} cnd[j]，与 fe_emit 同式）
    for (int i = 0; i < 12; i++) cnd[i] = p_past[i] | p_atbr[i] | p_stradc[i];
    inc = cnd;
    for (int s = 0; s < 4; s++)
      for (int i = 11; i >= (1 << s); i--)
        inc[i] = inc[i] | inc[i - (1 << s)];
    p_term[0] = 1'b0;
    for (int i = 1; i < 12; i++) p_term[i] = inc[i-1];
    for (int i = 0; i < 12; i++) begin
      p_strad[i] = p_stradc[i] && !p_term[i];
      p_valid[i] = (gp_ofs_s[i] < p_end_off) && !p_past[i] && !p_term[i] &&
                   !p_strad[i] &&
                   (gp_ofs_s[i] + {4'd0, p_lenb[i]} <= p_end_off);
    end
  end
  // 本批有效条数：平衡 popcount 树（12 → 6 → 3 → 1，与 fe_emit 同式）
  localparam bit IS_TIMING = openpif_fe_depth_cfg_pkg::FE_CFG_IS_TIMING;
  logic [1:0] p_vld_a [6];
  logic [2:0] p_vld_b [3];
  logic [3:0] p_cnt;
  // TIMING 档：前缀计数 tap（`p_valid` 恒为前缀，性质同 fe_emit「前缀性质」段，
  // 已被 `w_lane_valid = i < w_cnt` 的既有依赖锁住）。count 各位由 `p_valid` 的
  // AND-OR 直接给出（≤2 层），比 4 层加法树更浅，在全部 13 个前缀向量上与真
  // popcount 逐位相同（已穷举验证）。PERF 档 IS_TIMING=0 ⇒ 下游折成 tree ⇒
  // 默认网表逐位不变。
  logic [3:0] p_cnt_taps;
  logic       p_more;
  logic [5:0] p_next_off;
  always_comb begin
    for (int g = 0; g < 6; g++) p_vld_a[g] = 2'(p_valid[g]) + 2'(p_valid[g + 6]);
    for (int g = 0; g < 3; g++) p_vld_b[g] = 3'(p_vld_a[2*g]) + 3'(p_vld_a[2*g + 1]);
    p_cnt = 4'(p_vld_b[0]) + 4'(p_vld_b[1]) + 4'(p_vld_b[2]);
    p_cnt_taps[0] = (p_valid[0] & ~p_valid[1]) | (p_valid[2] & ~p_valid[3]) |
                    (p_valid[4] & ~p_valid[5]) | (p_valid[6] & ~p_valid[7]) |
                    (p_valid[8] & ~p_valid[9]) | (p_valid[10] & ~p_valid[11]);
    p_cnt_taps[1] = (p_valid[1] & ~p_valid[3]) | (p_valid[5] & ~p_valid[7]) |
                    (p_valid[9] & ~p_valid[11]);
    p_cnt_taps[2] = (p_valid[3] & ~p_valid[7]) | p_valid[11];
    p_cnt_taps[3] = p_valid[7];
  end
  assign p_more     = p_valid[11] && !p_atbr[11] && (gp_ofs_s[12] < p_end_off);
  assign p_next_off = gp_ofs_s[12][5:0];
  // 行尾跨行拼接：本批内至多一条，且必然是行内偏移 62 的 4 B 指令（指令起点恒
  // 2 B 对齐）。payload 由 `grp_pc_q`（= 行基址）直接给出，与 fe_emit 同式；
  // 不再走 12 路优先级 mux + 取字 mux。
  logic             p_strad_any;
  always_comb begin
    p_strad_any = 1'b0;
    for (int i = 0; i < 12; i++) p_strad_any |= p_strad[i];
  end

  // ---- P 级输出 pw_*（lane 有效才给值，与 fe_emit 的默认 0 + 掩码同式）----
  logic [FETCH_INST-1:0][31:0]     pw_inst;
  logic [FETCH_INST-1:0][VA_W-1:0] pw_pc;
  logic [FETCH_INST-1:0][1:0]      pw_len;
  logic [FETCH_INST-1:0][1:0]      pw_uop;
  logic [FETCH_INST-1:0][5:0]      pw_pred;
  logic [FETCH_INST-1:0]           pw_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] pw_ptgt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] pw_ftq;
  always_comb begin
    for (int i = 0; i < FETCH_INST; i++) begin
      automatic fe_pred_t pd;
      automatic logic [1:0] il;
      pw_inst[i] = '0; pw_pc[i] = '0; pw_len[i] = 2'd2; pw_uop[i] = 2'd0;
      pw_pred[i] = '0; pw_ptaken[i] = 1'b0; pw_ptgt[i] = '0; pw_ftq[i] = '0;
      if (p_valid[i]) begin
        il = gp_l4_s[i] ? 2'd0 : 2'd2;
        pd = fe_predecode(gp_inst_s[i], il);
        // 与 fe_emit 同式：2 B 指令零扩展（原始 32 bit 切片的高半是下一条的半字，
        // 不是指令内容——m1_rvc 实测回归即此处漏了零扩展）。
        pw_inst[i]   = gp_l4_s[i] ? gp_inst_s[i] : {16'b0, gp_inst_s[i][15:0]};
        pw_pc[i]     = p_vpc[i];
        pw_len[i]    = il;
        pw_uop[i]    = fe_uop_count(gp_inst_s[i], il);
        pw_pred[i]   = {pd.is_branch, pd.is_jalr, pd.is_call, pd.is_ret,
                        pd.is_csr, pd.is_fence_i};
        pw_ptaken[i] = p_atbr[i];
        pw_ptgt[i]   = p_atbr[i] ? grp_btgt_q : '0;
        pw_ftq[i]    = grp_ftq_q;   // C1：batch≥1 恒起始组 id（无拼接例外）
      end
    end
  end

  // ---- `w_*` 终值选择：grp 拍取 P 级，其余取 emit/fe_align 原始输出 --------
  // `w_lane_valid`：逐 lane 写掩码（刀 2）——= `i < w_cnt`（前缀性质，见
  // fe_emit 的「前缀性质」段），写口 bypass 掩码与 bypass 选择用它。
  logic w_lane_valid [FETCH_INST];
  always_comb begin
    w_cnt           = gp_use_eff ? (IS_TIMING ? p_cnt_taps : p_cnt) : e_cnt;
    w_more          = gp_use_eff ? p_more           : e_more;
    w_next_off      = gp_use_eff ? p_next_off       : e_next_off;
    w_use_b         = gp_use_eff ? grp_use_b_q      : e_use_b;
    w_stitch_valid  = gp_use_eff ? p_strad_any      : e_stitch_valid;
    w_page_cross_hit= gp_use_eff ? 1'b0             : e_page_cross_hit;
    w_rvc_stitch_hit= gp_use_eff ? 1'b0             : e_rvc_stitch_hit;
    for (int i = 0; i < FETCH_INST; i++) begin
      w_lane_valid[i] = gp_use_eff ? p_valid[i]   : e_lane_valid[i];
      w_inst[i]   = gp_use_eff ? pw_inst[i]   : e_inst[i];
      w_pc[i]     = gp_use_eff ? pw_pc[i]     : e_pc[i];
      // 零拍锥分解（2026-11-28）：pc 相对本拍组基址的 8 bit 偏移，供 loop fill
      // 的连续性判据在偏移域算（组基址在 `pc[i]==pc[pidx]+len` 两边相消）。
      w_ofs[i]    = gp_use_eff ? {1'b0, gp_ofs_s[i]} : e_ofs[i];
      w_len[i]    = gp_use_eff ? pw_len[i]    : e_len[i];
      w_uop[i]    = gp_use_eff ? pw_uop[i]    : e_uop[i];
      w_pred[i]   = gp_use_eff ? pw_pred[i]   : e_pred[i];
      w_ptaken[i] = gp_use_eff ? pw_ptaken[i] : e_ptaken[i];
      w_ptgt[i]   = gp_use_eff ? pw_ptgt[i]   : e_ptgt[i];
      w_ftq[i]    = gp_use_eff ? pw_ftq[i]    : e_ftq[i];
    end
  end
  logic [VA_W-7:0] al_line_next;
  assign al_line_next  = al_pc[VA_W-1:6] + 1'b1;
  assign w_stitch_pc   = {al_pc[VA_W-1:6], 6'd62};
  assign w_stitch_p2   = {al_line_next, 6'd0};
  assign w_stitch_hi   = al_data[511:496];
  assign w_stitch_page = (al_pc[11:6] == 6'h3f);
  /* verilator lint_off UNUSEDSIGNAL */
  logic obs_stitch_unused;
  assign obs_stitch_unused = ^{e_stitch_pc, e_stitch_hi, e_stitch_page};
  /* verilator lint_on UNUSEDSIGNAL */
  // F4 装载（直通）：F4 空，或本拍正被 ibuf 接收（旧内容已被取走，允许同拍覆盖）。
  // 写口（`ibuf_wr_*`）仍由 F4 寄存器驱动，本拍取走的正是**旧**内容，覆盖不影响它。
  // `!f4_bypass`：直写拍同样满足"F4 空 ⇒ 可装载"，若不禁掉就会把同一组既直写
  // 进 ibuf 又装进 F4（下一拍再写一次 ⇒ 该组交付两次）。时序上也必须禁，否则
  // `f4_ld` 与 `f4_bypass` 会组合互相依赖（`f4_bypass` 不含 `f4_ld`，单向）。
  logic f4_bypass;   // 声明前置：VCS 要求先声明后用（Error-[IND]）；assign 留在下方
  logic f4_ld_ready;
  logic f4_ld;
  assign f4_ld_ready = al_valid && f4_load_ok && (!f4_valid_q || ibuf_rdy_f4);
  assign f4_ld = f4_ld_ready && !f4_bypass;

  // ---- F3 → ibuf 直写（跳过 F4 寄存器）----------------------------------
  // 触发面：F4 为空（flush/重定向后、或流水排空后的第一个组）且本拍的对齐结果
  // 自成一组（≤12 条、无组后半、无行尾拼接）且 ibuf 有最坏情况余量。此时把该组
  // 直接写进 ibuf，省掉"装 F4 → 写 ibuf"那一拍。稳态 F4 每拍都被直通装载占着，
  // 条件不成立 ⇒ 吞吐与顺序与旧实现逐拍相同。
  //   * 排除 fault 组：它们的异常侧带由 `f4_*_q` 产出（每组一拍脉冲）。
  //   * 排除 `w_more`/`w_stitch_valid`：组后半与跨行拼接要写 grp/stitch 寄存器。
  //   * `f4_load_ok` 一并带上：挂起改道期间只有"改道自己的组/更老组后半"能进 F4，
  //     直写是更强的承诺（条目直接落 ibuf），必须服从同一闸门。
  assign f4_bypass = F4_BYPASS_EN && !flush_i && !f4_valid_q && f4_load_ok &&
                     ibuf_room_any_i && !loop_armed_i && al_valid && !al_fault &&
                     w_lane_valid[0] && !w_more && !w_stitch_valid;
  // 对齐结果被消费（写 ibuf）的两种方式：经 F4 寄存器，或直写。
  logic al_consume;
  assign al_consume = f4_ld_ready;

  // ---- 拼接消费判据的寄存版（TIMING 档）----------------------------------
  // 下一组进 F3 时 `p_stitch_c = stitch_valid && (al_pc == stitch_pc+2)`。比较的
  // 两端在 F3 拍都是寄存器，但 40 bit 等值 + 其后 o/valid 的链条过长；这里在
  // **s2→F3 拍**（s2 组 = 下一组）算好 1 bit 随组寄存。写拍同拍换新值：
  //   `al_consume` 成立 ⇒ stitch 寄存器本拍写入 `w_stitch_*`，下一组的消费关系
  //   要用**新值**（= w_stitch_pc+2），否则用现存的 `stitch_p2_q`。
  // 两条比较各自独立（选择在 1 bit 结果上做），避免 `al_consume` 进 40 bit 锥。
  logic f3_consume_old_c, f3_consume_new_c, f3_consume_c;
  assign f3_consume_old_c = stitch_valid_q && (s2_pc_q == stitch_p2_q);
  assign f3_consume_new_c = w_stitch_valid && (s2_pc_q == {al_line_next, 6'd0});
  assign f3_consume_c     = al_consume ? f3_consume_new_c : f3_consume_old_c;

  // ---- F4 登记 / ibuf 握手 ----------------------------------------------
  // 写口来源：F4 寄存器（常规 / 直通装载）或 F3 对齐结果（直写，见 `f4_bypass`）。
  // 两者互斥：`f4_bypass` 要求 `!f4_valid_q`，而 `f4_valid_q` 时只会走 F4。
  assign ibuf_wr_valid_o = (f4_valid_q || f4_bypass) && !flush_i;
  // 偏移域的 F4 腿：`f4_entry_q[i].pc` 是装载那批的 pc，基址是 `f4_base_pc_q`
  // （= 该批的 `al_line_base`，见装载处）⇒ 8 bit 相减即得同一基址下的偏移，
  // 不必为每 lane 再存一份偏移寄存器（两者都是寄存器输出，锥短）。
  always_comb begin
    for (int i = 0; i < FETCH_INST; i++)
      ibuf_wr_ofs_o[i] = f4_valid_q ? (f4_entry_q[i].pc[7:0] - f4_base_pc_q[7:0])
                                   : w_ofs[i];
  end
  // 写口"只用 F4 寄存器"的版本：给 fetch_top 的 loop 写口仲裁用（见端口注释）。
  // 直写拍它与 `ibuf_wr_valid_o` 不同，但直写要求 `!loop_armed_i`，而 loop 写
  // 要求 `loop_armed` ⇒ 两者永不同拍成立，仲裁结果与它逐拍一致。
  assign ibuf_wr_reg_valid_o = f4_valid_q && !flush_i;
  // 写口来源判据用 `f4_valid_q`（寄存器）而不是 `f4_bypass`（含 `ibuf_room_any_i`
  // → ibuf 的 `wr_ready_o` 锥）：写口 valid = `(f4_valid_q || f4_bypass) && !flush_i`，
  // 所以"被接受的写"只可能是 (a) f4_valid_q=1 的 F4 腿，或 (b) f4_valid_q=0 的直通腿；
  // 未被接受的拍（wr_fire=0）cnt 不被 ibuf 任何功能逻辑采样（ready 与 cnt 无关，
  // count/信用更新只在 fire 拍取 cnt），故两者逐位同值。
  // 由此 `wr_ready_o → f4_bypass → cnt` 这条回环从 ibuf 计数锥上消失（~0.1 ns）。
  assign ibuf_wr_cnt_o   = f4_valid_q ? f4_cnt_q : w_cnt;
  // @spec-invariant 写口的 lane 字段在 `i >= cnt` 时必须是 **0 而不是 don't-care**：
  //   ibuf 的写侧 uop 求和（`wr_uops` 平衡树）本来要对每 lane 做 `i < wr_cnt_eff` 掩码，
  //   这里提前把无效 lane 清零，掩码就退化成一次 AND（实测这是块级 flat 0.8638 ns 那条
  //   `grp_valid_q → ibuf/wr_uops_pend_q` 的尾巴）。语义不变：无效 lane 不被写、不被计数。
  // TS-47 刀 2：bypass 腿的掩码改用逐 lane `w_lane_valid`（= `i < w_cnt`，前缀性质
  //   逐位同值、深度浅一截）；F4 腿的 `i < f4_cnt_q` 本就是寄存器，不动。
  always_comb begin
    for (int i = 0; i < FETCH_INST; i++) begin
      automatic logic lv;
      lv = f4_valid_q ? (4'(i) < f4_cnt_q) : w_lane_valid[i];
      ibuf_wr_pc_o[i]      = lv ? (f4_valid_q ? f4_entry_q[i].pc     : w_pc[i])     : '0;
      ibuf_wr_inst_o[i]    = lv ? (f4_valid_q ? f4_entry_q[i].inst   : w_inst[i])   : '0;
      ibuf_wr_len_o[i]     = lv ? (f4_valid_q ? f4_entry_q[i].len    : w_len[i])    : '0;
      ibuf_wr_uop_cnt_o[i] = lv ? (f4_valid_q ? f4_entry_q[i].uop_cnt: w_uop[i])    : '0;
      ibuf_wr_ftq_id_o[i]  = f4_valid_q ? f4_entry_q[i].ftq_id : w_ftq[i];
      ibuf_wr_pred_o[i]    = f4_valid_q ? {f4_entry_q[i].pred.is_branch,
                                           f4_entry_q[i].pred.is_jalr,
                                           f4_entry_q[i].pred.is_call,
                                           f4_entry_q[i].pred.is_ret,
                                           f4_entry_q[i].pred.is_csr,
                                           f4_entry_q[i].pred.is_fence_i} : w_pred[i];
      ibuf_wr_ptaken_o[i]  = f4_valid_q ? f4_ptaken_q[i] : w_ptaken[i];
      ibuf_wr_ptarget_o[i] = f4_valid_q ? f4_ptgt_q[i]   : w_ptgt[i];
    end
  end

  assign pmu_f2id_o = ibuf_wr_valid_o ? ibuf_wr_cnt_o : 4'd0;

  // 异常随条目入队（ibuf 按 entry 保存，D1 读出时与 uop 同束给出）。
  always_comb begin
    ibuf_wr_exc_valid_o = '0;
    ibuf_wr_exc_cause_o = '0;
    ibuf_wr_exc_p2_o    = '0;
    if (f4_valid_q && f4_fault_q) begin
      ibuf_wr_exc_valid_o[0] = 1'b1;
      ibuf_wr_exc_cause_o[0] = f4_exc_cause_q;
      // I-230：mepc 与 mtval 不同源时的 1 bit（dec_lane 换算成 exc_tval = pc+2）
      ibuf_wr_exc_p2_o[0]    = f4_exc_p2_q;
    end
  end

  // 侧带脉冲：只在 fault 组**被 ibuf 接收的那一拍**为 1（每组恰好 1 拍）。
  // 不是"F4 上挂着就一直为 1"，因此连续两个 fault 组不会被并成一个宽脉冲；
  // 组归属以 tval/pc 或 in-band 的 exc 条目为准。
  assign fe_exc_valid_o = f4_valid_q && f4_fault_q && ibuf_wr_ready_i && !flush_i;
  assign fe_exc_cause_o = f4_exc_cause_q;
  assign fe_exc_tval_o  = f4_exc_tval_q;
  assign fe_exc_pc_o    = f4_exc_pc_q;

  // ---- fetch_pkt_t 契约输出（F4 交付包）---------------------------------
  always_comb begin
    fetch_pkt_o.valid      = ibuf_wr_valid_o;
    fetch_pkt_o.pc         = f4_valid_q ? f4_base_pc_q     : al_line_base;
    fetch_pkt_o.inst_cnt   = ibuf_wr_cnt_o;
    fetch_pkt_o.ftq_id     = f4_valid_q ? f4_entry_q[0].ftq_id : w_ftq[0];
    fetch_pkt_o.data       = f4_valid_q ? f4_data_q        : al_data;
    fetch_pkt_o.page_cross = f4_valid_q ? f4_page_cross_q  : w_page_cross_hit;
    fetch_pkt_o.fault      = f4_valid_q ? f4_fault_q       : 1'b0;
  end

  // =========================================================================
  // 反压与状态输出
  // =========================================================================
  logic ibuf_blocked;
  assign ibuf_blocked = f4_valid_q && !ibuf_wr_ready_i;
  // F2 本拍把组交给 F3 时 F1 可以同拍进 F2（读口已按 F1 地址发读），
  // 否则每组白白多等一拍、吞吐掉到 32 B/拍（frontend.md §9 要求 64 B/拍）。
  // F3 重定向拍 F2 会被重定向目标整体替换，F1 一定可以离开（同 flush 路径）。
  // fence.i 的 tag 清扫期间必须停取指（`l1i_inval_busy`）：清扫还没走到的 set
  // 里仍是旧行，此时取到的组可能命中旧指令（frontend.md §3「fence.i 失效清扫」）。
  // 停取指 = 不给 pc_gen 推进（`advance_i` 取自 f1_can_accept←本信号），F1 的组
  // 原地保持，清扫结束后再接收。
  assign f1_ready_o = ~l1i_inval_busy &&
                      (!f2_valid_q || f2_capture || f3_redirect_valid_o);
  // 注意不含 F1 自己：命中等它排空的是"已经取走、还没来得及写 ibuf"的组。
  assign inflight_o = f2_valid_q | f3_valid_q | f4_valid_q | grp_valid_q;

  // 在飞组掩码（I-CMP-CJPEG v2）：= 上面 `inflight_o` 的 id 级展开，外加拼接寄存器。
  //   F4 逐 lane 取（同一束可能混两个 id：跨行拼接的那条取低半所在组，其余取本组）。
  always_comb begin
    inflight_ftq_mask_o = '0;
    if (f2_valid_q)     inflight_ftq_mask_o[f2_ftq_q[FTQ_DEPTH_W-1:0]]    = 1'b1;
    if (f3_valid_q)     inflight_ftq_mask_o[f3_ftq_q[FTQ_DEPTH_W-1:0]]    = 1'b1;
    if (grp_valid_q)    inflight_ftq_mask_o[grp_ftq_q[FTQ_DEPTH_W-1:0]]   = 1'b1;
    if (stitch_valid_q) inflight_ftq_mask_o[stitch_ftq_q[FTQ_DEPTH_W-1:0]] = 1'b1;
    if (f4_valid_q) begin
      for (int i = 0; i < FETCH_INST; i++) begin
        if (4'(i) < f4_cnt_q)
          inflight_ftq_mask_o[f4_entry_q[i].ftq_id[FTQ_DEPTH_W-1:0]] = 1'b1;
      end
    end
  end

  always_comb begin
    stall_o      = 1'b0;
    stall_code_o = ST_NONE;
    if (l1i_inval_busy) begin
      // 清扫拍：F1 被反压，PMU 归因为 L1I 失效清扫（不是 ibuf/miss）。
      stall_o      = 1'b1;
      stall_code_o = ST_L1I_INVAL;
    end else if (!flush_i) begin
      if (ibuf_blocked) begin
        stall_o      = 1'b1;
        stall_code_o = ST_IBUF_FULL;
      end else if (f2_valid_q && !f2_resolved) begin
        stall_o      = 1'b1;
        stall_code_o = itlb_resp_own ? ST_WAY_REPLAY : ST_ITLB_MISS;
        if (f2_miss_q) stall_code_o = ST_ICACHE_MISS;
      end
    end
  end

  assign way_replay_o   = f2_valid_q && f2_eval_ok && itlb_resp_own &&
                          !f2_resolved && !f2_miss_q && !f2_fill_q &&
                          f2_need_data_replay;
  assign itlb_miss_o    = f2_valid_q && !itlb_resp_own;
  assign icache_miss_o  = f2_valid_q && f2_miss_q;

  // 清扫期间不发新行请求：该请求的 fill 会被 epoch 闸门丢掉，而前端还在等它，
  // 会卡在 ICACHE_MISS（openpif_l1i_inval 的 I-3）。
  assign l1i_req_valid_o = f2_valid_q && f2_miss_q && !f2_req_sent_q && !flush_i &&
                           !f3_redirect_valid_o && !l1i_inval_busy;
  // 行请求地址用置 miss 那一拍锁存的 PA：等待期间 `f2_pa` 可能跟着 ITLB 服务
  // 别的页而变化，直接用会把请求发到错误的行。
  assign l1i_req_pa_o    = {f2_miss_pa_q, 6'b0};
  assign l1i_req_fire    = l1i_req_valid_o && l1i_req_ready_i;

  // parity 错误上报：tag（任一 lane）或 data 校验错。tag 错不给该 lane 命中；
  // 上报 way 取最低校验错 lane。非匹配 lane 的 tag 错也上报（并行全字读出后
  // 观测顺序早于串行扫描，语义允许）。
  logic [WAY_W-1:0] tag_err_way;
  assign tag_err_way    = way_enc(tag_par_err);
  assign fe_cer_valid_o = f2_valid_q && ((|tag_par_err) || data_parity_err);
  assign fe_cer_type_o  = (|tag_par_err) ? 2'd0 : 2'd1;
  assign fe_cer_way_o   = (|tag_par_err) ? tag_err_way : f2_data_way_q;
  assign fe_cer_index_o = f2_pc_q[12:6] ^ (f2_alias_q ? SET_ALIAS_MASK : '0);
  assign rvc_stitch_o   = w_rvc_stitch_hit;
  assign page_cross_o   = w_page_cross_hit;

  // =========================================================================
  // 时序
  // =========================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      f2_valid_q      <= 1'b0;
      f2_pc_q         <= '0;
      f2_ftq_q        <= '0;
      f2_way_pred_q   <= '0;
      f2_branch_pc_q  <= '0;
      f2_branch_tgt_q <= '0;
      f2_bytes_q      <= '0;
      f2_bt_q         <= 1'b0;
      f2_data_way_q   <= '0;
      f2_alias_q      <= 1'b0;
      f2_alias_done_q <= 1'b0;
      f2_miss_q       <= 1'b0;
      f2_miss_err_q   <= 1'b0;
      f2_miss_pa_q    <= '0;
      f2_req_sent_q   <= 1'b0;
      f2_fill_q       <= 1'b0;
      f2_itlb_req_done_q <= 1'b0;
      f2_hold_prev_q  <= 1'b0;
      f2_pred_win_q   <= 1'b0;
      f2_pred_sel_q   <= 1'b0;
      f2_pred_pc_q    <= '0;
      f2_pred_tgt_q   <= '0;
      f3_snap_vld_q   <= 1'b0;
      f3_snap_pc_q    <= '0;
      f3_snap_tgt_q   <= '0;
      f3_valid_q      <= 1'b0;
      for (int b = 0; b < 2; b++) begin
        for (int i = 0; i < 13; i++) gp_ofs[b][i] <= '0;
        for (int i = 0; i < 12; i++) begin
          gp_l4[b][i]   <= 1'b0;
          gp_inst[b][i] <= '0;
        end
      end
      for (int b = 0; b < 3; b++) begin
        for (int i = 0; i < 13; i++) begin
          f3_ofs_A[b][i]  <= '0;
          f3_ofs4_A[b][i] <= 1'b0;
          f3_ofs_B[b][i]  <= '0;
          f3_ofs4_B[b][i] <= 1'b0;
        end
      end
      f3_pc_q         <= '0;
      f3_ftq_q        <= '0;
      f3_data_q       <= '0;
      f3_branch_pc_q  <= '0;
      f3_branch_tgt_q <= '0;
      f3_brrel_f1_q   <= 2'd0;
      f3_brrel_sel_q  <= 2'd0;
      f3_consume_q    <= 1'b0;
      f3_bytes_q      <= '0;
      f3_bt_q         <= 1'b0;
      f3_fault_q      <= 1'b0;
      f3_cause_q      <= EXC_NONE;
      f3_lat_q        <= 1'b0;
      f3_eff_bpc_q    <= '0;
      f3_eff_btgt_q   <= '0;
      f3_lat_seq_q    <= '0;
      f3_ctrl_map_q   <= '0;
      f3_redir_pend_q <= 1'b0;
      f3_grp_done_q   <= 1'b0;
      f3_pend_seq_q   <= '0;
      f3_done_seq_q   <= '0;
      s2_valid_q      <= 1'b0;
      s2_new_q        <= 1'b0;
      s2b_valid_q     <= 1'b0;
      s2b_pc_q        <= '0;
      s2b_ftq_q       <= '0;
      s2b_seq_q       <= '0;
      s2b_data_q      <= '0;
      s2b_bytes_q     <= '0;
      s2b_bt_q        <= 1'b0;
      s2b_fault_q     <= 1'b0;
      s2b_cause_q     <= EXC_NONE;
      s2b_r_bm_q      <= '0;
      s2b_r_bm_s_q    <= '0;
      s2a_gb_q        <= '0;
      s2a_lp_q        <= '0;
      s2_selc_v_q     <= 1'b0;
      f3_selc_v_q     <= 1'b0;
      s2_pick_ok_q    <= 1'b0;
      f3_selc_ok_q    <= 1'b0;
      f3_selc_ok_seq_q <= '0;
      f1_seq_q        <= '0;
      f2_seq_q        <= '0;
      f3_seq_q        <= '0;
      grp_valid_q     <= 1'b0;
      grp_pc_q        <= '0;
      grp_seq_q       <= '0;
      grp_ftq_q       <= '0;
      grp_data_q      <= '0;
      grp_off_q       <= '0;
      grp_lane_base_q <= '0;
      grp_use_b_q     <= 1'b0;
      grp_fault_q     <= 1'b0;
      grp_cause_q     <= EXC_NONE;
      grp_bt_q        <= 1'b0;
      grp_bpc_q       <= '0;
      grp_btgt_q      <= '0;
      grp_brrel_q     <= 2'd0;
      stitch_valid_q  <= 1'b0;
      stitch_pc_q     <= '0;
      stitch_p2_q     <= '0;
      stitch_hi_q     <= '0;
      stitch_ftq_q    <= '0;
      stitch_page_q   <= 1'b0;
      f4_valid_q      <= 1'b0;
      f4_cnt_q        <= '0;
      f4_page_cross_q <= 1'b0;
      f4_fault_q      <= 1'b0;
      f4_exc_cause_q  <= EXC_NONE;
      f4_exc_tval_q   <= '0;
      f4_exc_pc_q     <= '0;
      f4_exc_p2_q     <= 1'b0;
    end else if (flush_i) begin
      f2_valid_q     <= 1'b0;
      s2_valid_q     <= 1'b0;
      s2_new_q       <= 1'b0;
      s2b_valid_q    <= 1'b0;
      f3_selc_v_q    <= 1'b0;
      f3_valid_q     <= 1'b0;
      grp_valid_q    <= 1'b0;
      stitch_valid_q <= 1'b0;
      f4_valid_q     <= 1'b0;
      f2_miss_q      <= 1'b0;
      f2_miss_err_q  <= 1'b0;
      f2_req_sent_q  <= 1'b0;
      f2_alias_q     <= 1'b0;
      f2_alias_done_q<= 1'b0;
      f2_fill_q      <= 1'b0;
      f2_itlb_req_done_q <= 1'b0;
      f3_lat_q       <= 1'b0;
      f3_snap_vld_q  <= 1'b0;
      f3_redir_pend_q<= 1'b0;
      grp_lane_base_q<= '0;
      f3_grp_done_q  <= 1'b0;
      // I-57：flush 拍 F2/F3 换组，快照窗口与锁存一并作废（窗口拍判据也含
      // `!flush_i`，这里再保一层顺序）。
      f2_hold_prev_q <= 1'b0;
      f2_pred_win_q  <= 1'b0;
      f2_pred_sel_q  <= 1'b0;
      // 组序号：flush 拍 F1 上的组（重定向目标）同样进入 F2，序号照常前进。
      if (f1_valid_i) f1_seq_q <= f1_seq_q + 4'd1;
      // 重定向 / 陷阱拍：F1 上就是要取的目标组（pc_gen 当拍直通 redirect PC），
      // 本拍读口已按该目标发地址，必须同拍进 F2，否则目标组被丢弃、下一个
      // 取指组变成 target+64 B（frontend.md §8）。fence.i 拍 f1_valid=0，不采。
      if (f1_valid_i) begin
        f2_valid_q      <= 1'b1;
        f2_pc_q         <= f1_pc_i;
        f2_ftq_q        <= f1_ftq_id_i;
        f2_seq_q        <= f1_seq_q;
        f2_way_pred_q   <= f1_way_start;
        f2_branch_pc_q  <= f1_branch_pc_i;
        f2_branch_tgt_q <= f1_branch_target_i;
        f2_bytes_q      <= f1_bytes_valid_i;
        f2_bt_q         <= f1_branch_taken_i;
        f2_data_way_q   <= f1_way_start;
        f2_alias_q      <= 1'b0;
        f2_alias_done_q <= 1'b0;
        f2_miss_q       <= 1'b0;
        f2_req_sent_q   <= 1'b0;
        f2_fill_q       <= fill_tag_we_eff;   // 入 F2 当拍的 fill 使首拍 Q 仍是旧值
        f2_itlb_req_done_q <= 1'b0;
      end
    end else begin
      // ---------------- F4 → ibuf ----------------
      if (f4_valid_q && ibuf_wr_ready_i) f4_valid_q <= 1'b0;

      if (!grp_valid_q && f3_valid_q && !al_fault) begin
        for (int i = 0; i < 13; i++) begin
          gp_ofs[0][i] <= w_use_b ? f3_ofs_B[1][i] : f3_ofs_A[1][i];
          gp_ofs[1][i] <= w_use_b ? f3_ofs_B[2][i] : f3_ofs_A[2][i];
        end
        for (int i = 0; i < 12; i++) begin
          gp_l4[0][i]   <= w_use_b ? f3_ofs4_B[1][i] : f3_ofs4_A[1][i];
          gp_l4[1][i]   <= w_use_b ? f3_ofs4_B[2][i] : f3_ofs4_A[2][i];
          gp_inst[0][i] <= w_use_b ? gp_slice_b[0][i] : gp_slice_a[0][i];
          gp_inst[1][i] <= w_use_b ? gp_slice_b[1][i] : gp_slice_a[1][i];
        end
      end
      // ---------------- F3 对齐结果 → F4 / 直写 ibuf ----------------
      // `al_consume` = 本拍的对齐结果被写进 ibuf：经 F4 寄存器（`f4_ld`）或
      // 直写（`f4_bypass`）。两种方式的**记账部分完全相同**（组后半 / 拼接 /
      // 组完成 / F3 清理），只有 F4 寄存器更新属于前者。
      if (al_consume) begin
          f4_valid_q      <= (w_cnt != 4'd0) && !f4_bypass;
          f4_cnt_q        <= w_cnt;
          f4_page_cross_q <= w_page_cross_hit;
          f4_fault_q      <= al_fault;
          f4_base_pc_q    <= al_line_base;
          f4_data_q       <= al_data;
          f4_exc_cause_q  <= al_cause;
          // I-216/I-230：跨页/跨行 32 bit 指令的**高半所在组**被判故障（PMP 拒或翻译
          //   故障）时，异常归属低半那条指令的 PC（`stitch_pc_q`），`tval` 仍是本组 pc
          //   （失败的是 2 B parcel 所在的页）。与 Sail `fetch()` 同口径：第二半的
          //   `exception_context(e, PC+2)` 里 pc 仍是当前指令、excinfo 才是 parcel 地址。
          //   `mtval` 与 `mepc` 因此不同源 ⇒ 用 `f4_exc_p2_q` 那 1 bit 送给译码：
          //   `exc_tval = pc + 2`（I-230）。
          f4_exc_tval_q   <= grp_valid_q ? grp_pc_q : f3_pc_q;
          f4_exc_pc_q     <= al_stitch_hi_fault
                             ? stitch_pc_q
                             : (grp_valid_q ? grp_pc_q : f3_pc_q);
          f4_exc_p2_q     <= al_stitch_hi_fault;
          for (int i = 0; i < FETCH_INST; i++) begin
            // I-230：高半 parcel 被拒时，唯一的占位条目的 PC 改成**低半那条指令**的
            //   PC（= 失败的 parcel - 2）。trap 的 mepc 取自条目的 PC（uop.pc），
            //   mtval 由 `exc_p2` 在译码侧换算成 PC+2，两者因此可以不同源。
            f4_entry_q[i].pc      <= (i == 0 && al_stitch_hi_fault)
                                     ? stitch_pc_q : w_pc[i];
            f4_entry_q[i].inst    <= w_inst[i];
            f4_entry_q[i].len     <= w_len[i];
            f4_entry_q[i].uop_cnt <= w_uop[i];
            f4_entry_q[i].ftq_id  <= w_ftq[i];
            f4_entry_q[i].pred    <= w_pred[i];
            f4_ptaken_q[i]        <= w_ptaken[i];
            f4_ptgt_q[i]          <= w_ptgt[i];
          end
        // 同一组剩余部分留给下一拍
        grp_valid_q <= w_more;
        grp_pc_q    <= al_line_base;
        grp_seq_q   <= al_seq;
        grp_ftq_q   <= al_ftq;
        grp_data_q  <= al_data;
        grp_off_q   <= w_next_off;
        // 组后半沿用**同一行**的位图/秩（只把 lane 基址 +12），无需重扫
        grp_lane_base_q  <= al_lane_base + 6'd12;
        grp_use_b_q      <= w_use_b;
        grp_fault_q <= al_fault;
        grp_cause_q <= al_cause;
        grp_bt_q    <= al_bt;
        grp_bpc_q   <= al_branch_pc;
        grp_brrel_q <= line_rel(al_line_base[VA_W-1:6], al_branch_pc[VA_W-1:6]);
        grp_btgt_q  <= al_btgt;
        // 拼接寄存器：本拍新产生，或消费掉旧的
        stitch_valid_q <= w_stitch_valid;
        stitch_pc_q    <= w_stitch_pc;
        stitch_p2_q    <= w_stitch_p2;
        stitch_hi_q    <= w_stitch_hi;
        stitch_ftq_q   <= al_ftq;
        stitch_page_q  <= w_stitch_page;
        // 拼接写拍同时刷新 F3 里**没被消费**的那一组的消费位：组尾（grp）生产
        // stitch 时，它的后继组早已站在 F3（建组拍 `f3_ready` 放行、grp 尚未置位）。
        // 该组的消费关系只能用**本拍写入的新值**判；否则要等它下次换组才刷新。
        // 若本拍也在做 s2→F3 换组，下方该块的后写赋值会覆盖本行（取新组的值）。
        if (SCAN_SPLIT && f3_valid_q)
          f3_consume_q <= w_stitch_valid && (f3_pc_q == {al_line_next, 6'd0});
        // 只有被消化的是 F3 里的组时才清 F3。消化 grp（12+4/12+12+8 的后半）
        // 时 F3 里可能已经站着更年轻的组：上一拍 F3 组进 F4 后 `f3_ready`
        // 放行了 F2→F3，拍末尾 grp 仍在，组就绪信号同时为 1。此处无条件清零
        // 会把这个年轻组整组丢掉 → 后续 64 B 组被跳过（O-03）。
        if (!grp_valid_q) f3_valid_q <= 1'b0;
        if (!grp_valid_q) f3_lat_q   <= 1'b0;
        if (!grp_valid_q) f3_snap_vld_q <= 1'b0;
      end

      // ---------------- I-57：F3 快照窗口 → F2 影子 ----------------
      // 窗口只有一拍（快照恒描述"两拍前 F1 上的组"），窗口过后本组再也见不到
      // 自己的快照；锁存后随组带进 F3，使 F3 定案不受 F2 停顿拍数影响。
      f2_hold_prev_q <= f2_hold_c;
      if (f2_win_hit) f2_pred_win_q <= 1'b1;
      if (f2_pred_lat) begin
        f2_pred_sel_q <= 1'b1;
        f2_pred_pc_q  <= f2_pred_pc_c;
        f2_pred_tgt_q <= f2_pred_tgt_c;
      end

      // ---------------- F3 精预测决策锁存 ----------------
      // 对齐拍把定案分支锁存下来：F3 组被 F4 反压时会晚几拍才对齐，而 BPU 的
      // `o_f3_*` 只在对齐拍成立（下一拍就换成后继组的读）。锁存器保证"晚到
      // 的对齐仍按 F3 截断"。组被 F4 消费 / 被新组替换时清零。
      // 只有**可采信的 taken 分支**（`f3_sel`）才允许锁存：快照对齐但本组没有
      // 可信 taken 分支时（`f3_sel=0`，例如 TAGE 判 not-taken 或 br_slots=0），
      // F3 对截断点**没有意见**，必须继续沿用随组携带的 F1 预测。旧实现无条件
      // 锁存 `f3_sel_pc/f3_sel_tgt`（=0），随后 `f3_eff_valid_c=1` 把
      // `al_branch_pc` 覆盖成 0：组内截断永远匹配不上，整行（含错误路径）被
      // 交付，而 PC 已跳到预测目标 → 同一段指令交付两次、行尾拼接指令丢失
      // （I-54）。
      if (f3_align)          f3_lat_q <= f3_sel_ok && !(al_consume && !grp_valid_q);
      else if (al_consume && !grp_valid_q) f3_lat_q <= 1'b0;
      // 挂起期间冻结锁存：更年轻组的决策不能覆盖挂起改道的目标（同上，`f3_redir_req`
      // 已禁止重挂，这里保证 `f3_redirect_pc_o` 用的仍是挂起项自己的目标）。
      if (f3_align && f3_sel_ok && !f3_redir_pend_q) begin
        f3_eff_bpc_q  <= f3_sel_pc;
        f3_eff_btgt_q <= f3_sel_tgt;
        f3_lat_seq_q  <= f3_seq_q;
      end

      // ---------------- F3 改道：挂起与触发 ----------------
      // `f3_grp_done_q`/`f3_done_seq_q`：上一拍**某个组**的最后一部分进了 F4，
      // 连同它的组序号一起记下；改道只在序号与挂起项一致时触发
      // （`f3_done_match`）。
      f3_grp_done_q <= al_consume && !w_more && (grp_valid_q || f3_valid_q);
      if (al_consume && !w_more && (grp_valid_q || f3_valid_q)) begin
        f3_done_seq_q <= al_seq;
      end
      // 挂起：对齐拍判定需要改道；触发后清除；flush 清一切。触发优先于新判定
      // （触发拍 `f3_align` 已被门控为 0，这里再保一层顺序，避免误改）。
      if (f3_redirect_valid_o)          f3_redir_pend_q <= 1'b0;
      else if (f3_redir_req) begin
        f3_redir_pend_q <= 1'b1;
        f3_pend_seq_q   <= f3_seq_q;
      end

      // ---------------- 改道触发拍：只丢更年轻的组 ----------------
      // F4 里是本组（正在写 ibuf，保留），F3/F2 里的是错误路径（丢弃），
      // 拼接寄存器属于本组行尾之后的内容，也一并丢弃。
      if (f3_redirect_valid_o) begin
        f3_valid_q     <= 1'b0;
        f3_lat_q       <= 1'b0;
        f3_selc_v_q    <= 1'b0;
        f3_selc_ok_q  <= 1'b0;
        s2_new_q       <= 1'b0;
        s2_valid_q     <= 1'b0;
        s2_selc_v_q    <= 1'b0;
        s2_pick_ok_q   <= 1'b0;
        s2b_valid_q    <= 1'b0; // TS-21: 3-stage s2b stage also killed
        f3_snap_vld_q  <= 1'b0;
        grp_valid_q    <= 1'b0;
        stitch_valid_q <= 1'b0;
      end

      // ---------------- F2 → F3 ----------------
      // F3 重定向拍：F2 里的组是错误路径，禁止它进 F3（同拍 F1 上是重定向目标）。
      // 2c（`SCAN_SPLIT`，TIMING 档）：F2 不再直接落 F3，而是经 s2 一级：
      //   * F2 拍组合算好 `fe_scan`（位图/秩），结果寄存进 s2（rank/select 留给 s2 拍）；
      //   * s2 拍用寄存的 scan 跑 `fe_sel`，偏移直接落 `f3_ofs_*`，并把 s2 的
      //     组数据搬进 F3（下方 s2 → F3 块）。
      // PERF 档 `!SCAN_SPLIT` 走原来的 F2 → F3 直通分支，行为逐位不变。
      if (f2_capture && !f3_redirect_valid_o) begin
        f2_valid_q <= 1'b0;
        // TS-21：3 档的 s2a 捕获无条件成立（s2a 低半恒有效：F2 拍 rank_lo 产物）。
        //   s2b 组镜像只在 SCAN_SPLIT 时写（s2b 的组来自 s2 排空拍，见下方
        //   s2→F3 块的后写覆盖）；PERF 档（!SCAN_SPLIT）s2b 镜像就是本拍 F2 组
        //   （s2 退化为直通搬运，s2b_ready 已放宽）。
        s2a_gb_q <= s2a_gb_c;
        s2a_lp_q <= s2a_lp_c;
        if (FE_ALIGN_STAGES == 3) begin
          s2b_valid_q  <= 1'b1;
          s2b_pc_q     <= f2_pc_q;
          s2b_ftq_q    <= f2_ftq_q;
          s2b_seq_q    <= f2_seq_q;
          s2b_data_q   <= data_rd_data;
          s2b_bytes_q  <= f2_bytes_q;
          s2b_bt_q     <= f2_bt_q;
          s2b_fault_q  <= f2_faulted;
          s2b_cause_q  <= f2_fault_cause;
          s2b_r_bm_q    <= scan_r_bm;
          s2b_r_bm_s_q  <= scan_r_bm_s;
          s2b_branch_pc_q  <= f2_branch_pc_q;
          s2b_branch_tgt_q <= f2_branch_tgt_q;
          // TS-21：I-57 锁存。SCAN_SPLIT：s2 已接管（s2 排空拍才整体换组）；
          //   !SCAN_SPLIT：s2 不存在，直接取本拍的锁存判据（与旧直通路径同式）。
          s2b_snap_vld_q <= SCAN_SPLIT ? s2_snap_vld_q
                                       : (f2_pred_sel_q | f2_pred_lat);
          s2b_snap_pc_q  <= SCAN_SPLIT ? s2_snap_pc_q
                                : (f2_pred_lat ? f2_pred_pc_c : f2_pred_pc_q);
          s2b_snap_tgt_q <= SCAN_SPLIT ? s2_snap_tgt_q
                                : (f2_pred_lat ? f2_pred_tgt_c : f2_pred_tgt_q);
        end
        // TS-21：!SCAN_SPLIT 的旧直通 F2→F3 路径只在 1/2 档走 —— 3 档的偏移在
        //   s2b 排空拍才就绪（scan_ofs_* 由 g_sel_old 驱动，3 档被 g_s2b_sel 替代）。
        if (!SCAN_SPLIT && FE_ALIGN_STAGES != 3) begin
        f3_valid_q <= 1'b1;
        f3_pc_q        <= f2_pc_q;
        f3_ftq_q       <= f2_ftq_q;
        f3_seq_q       <= f2_seq_q;
        f3_data_q      <= data_rd_data;
        // TS-40：随组寄存的是**三批已算好的偏移**（rank/select 已在 F2 拍完成）
        for (int b = 0; b < 3; b++) begin
          for (int i = 0; i < 13; i++) begin
            f3_ofs_A[b][i]  <= scan_ofs_A[b][i];
            f3_ofs4_A[b][i] <= scan_ofs4_A[b][i];
            f3_ofs_B[b][i]  <= scan_ofs_B[b][i];
            f3_ofs4_B[b][i] <= scan_ofs4_B[b][i];
          end
        end
        f3_branch_pc_q <= f2_branch_pc_q;
        f3_branch_tgt_q <= f2_branch_tgt_q;
        f3_bytes_q     <= f2_bytes_q;
        f3_bt_q        <= f2_bt_q;
        f3_fault_q     <= f2_faulted;
        f3_cause_q     <= f2_fault_cause;
        // I-57：随组带上它在 F2 期间锁到的定案分支；窗口拍与本拍同拍时直接并进来。
        f3_snap_vld_q  <= f2_pred_sel_q | f2_pred_lat;
        f3_snap_pc_q   <= f2_pred_lat ? f2_pred_pc_c : f2_pred_pc_q;
        f3_snap_tgt_q  <= f2_pred_lat ? f2_pred_tgt_c : f2_pred_tgt_q;
        end else begin
        // ---- TIMING：F2 → s2（scan 已在本拍算完，rank/select 留给 s2 拍）----
        s2_valid_q     <= 1'b1;
        s2_pc_q        <= f2_pc_q;
        s2_ftq_q       <= f2_ftq_q;
        s2_seq_q       <= f2_seq_q;
        s2_data_q      <= data_rd_data;
        s2_r_bm_q      <= scan_r_bm;
        s2_r_bm_s_q    <= scan_r_bm_s;
        s2_gb_q        <= scan_gb;
        s2_lp_q        <= scan_lp;
        s2_t4_q        <= scan_t4;
        s2_branch_pc_q <= f2_branch_pc_q;
        s2_branch_tgt_q<= f2_branch_tgt_q;
        s2_bytes_q     <= f2_bytes_q;
        s2_bt_q        <= f2_bt_q;
        s2_fault_q     <= f2_faulted;
        s2_cause_q     <= f2_fault_cause;
        s2_snap_vld_q  <= f2_pred_sel_q | f2_pred_lat;
        s2_snap_pc_q   <= f2_pred_lat ? f2_pred_pc_c : f2_pred_pc_q;
        s2_snap_tgt_q  <= f2_pred_lat ? f2_pred_tgt_c : f2_pred_tgt_q;
        end
        f2_alias_q     <= 1'b0;
        f2_alias_done_q<= 1'b0;
        f2_miss_q      <= 1'b0;
        f2_miss_err_q  <= 1'b0;
        f2_req_sent_q  <= 1'b0;
        f2_fill_q      <= 1'b0;
        f2_itlb_req_done_q <= 1'b0;
      end else if (f2_valid_q && !f3_redirect_valid_o) begin
        // ITLB 的 resp_valid 是「请求-应答」型：Bare/立即命中时只在与 req_fire
        // 同拍有效。若在此无条件置 done，way 扫描/别名重扫的后续拍就再也收不到
        // 响应，永久卡在 ITLB_MISS。只有「本拍没有响应」（TLB miss 走 fill 路径）
        // 才需要置 done 等待后续 fill/fault 响应。
        if (itlb_req_fire) f2_itlb_req_done_q <= !itlb_resp_own;
        // ICACHE_MISS 的自恢复：L1I fill 写 tag 后重读本组 tag 字。f2_miss_q
        // 不能被 flush 之外的事件清掉，refill 完成后无人唤醒 → 永久 ICACHE_MISS。
        // 唤醒的判据是「fill 的 {tag,set} 正好是本组锁存的 PA[39:6]」（别的行的
        // fill 不会让本行出现，拿来唤醒只会多一轮无用的 tag 读；更糟的是配合
        // 旧的"任何 fill 都清 miss"，会对仍在途的行重复发请求 → 两份 tag）。
        // fill 当拍的 tag 读仍返回旧值（WR_BYPASS=0），下一拍（f2_fill_q）也不
        // 判定 miss，第三拍起才是 fill 后的新字。
        // 任何 tag fill 都会让 fill 当拍与下一拍的 tag Q 变成「fill 前发出」的
        // 旧值（WR_BYPASS=0）：这两拍都不做 miss 判定，否则会把刚填好的行判成
        // miss 再发一次行请求（同一 PA 两份 tag，违反单副本）。
        if (fill_tag_we_eff)     f2_fill_q <= 1'b1;
        else if (f2_fill_q)      f2_fill_q <= 1'b0;
        // 只有**本行自己的 fill** 才能唤醒 miss。唤醒后下一拍的 tag 重读直接
        // 打 fill 落盘的 set（= PA[12:6]，别名时就是兄弟 set），保证刚填好的
        // 行必被查找覆盖；不再依赖届时可能被别的页污染的组合 `f2_pa`。
        if (fill_line_is_miss) begin
          f2_miss_q          <= 1'b0;
          f2_miss_err_q      <= 1'b0;
          f2_req_sent_q      <= 1'b0;
          f2_itlb_req_done_q <= 1'b0;
          f2_alias_q         <= (f2_miss_pa_q[12] != f2_pc_q[12]);
          f2_alias_done_q    <= (f2_miss_pa_q[12] != f2_pc_q[12]);
        end
        // L1I 行 refill 的总线错误：该行永远不会 fill 成功。把 miss 等待转成
        //   「取指 access fault」，下一拍按 `f2_faulted` 进 F3（cause 1，tval=组 PC）。
        if (f2_miss_q && l1i_fill_err_i &&
            (l1i_fill_err_pa_i == f2_miss_pa_q)) begin
          f2_miss_err_q <= 1'b1;
          f2_miss_q     <= 1'b0;
          f2_req_sent_q <= 1'b0;
        end
        begin
          // 未解决（无命中、无 fault）时：别名重读 / 补发 data 读 / 置 miss。
          // 命中后若 F3 暂时不能接收，必须原地保持（f2_hold_way）。
          if (f2_eval_ok && itlb_resp_own && !f2_resolved && !f2_fill_q &&
              !fill_tag_we_eff) begin
            if (alias_now) begin
              // 本拍读口已发 {预测 way, 兄弟 set}，下一拍比较/使用它。
              f2_alias_q      <= 1'b1;
              f2_alias_done_q <= 1'b1;
              f2_data_way_q   <= f2_way_pred_q;
            end else if (f2_need_data_replay) begin
              // 本拍补发命中 way 的 data 读，下一拍 Q 与命中 way 对齐。
              f2_data_way_q   <= hit_way;
            end else if (f2_data_bad) begin
              // 命中行数据校验错：按 miss 处理，等 refill 重写该行。
              f2_miss_q       <= 1'b1;
              f2_miss_pa_q    <= f2_pa[PA_W-1:6];  // 本拍有本组响应，PA 可信
            end else if (!tag_hit) begin
              // 8 路整字无命中：发一次行请求（MSHR），fill 后重读。
              f2_miss_q       <= 1'b1;
              f2_miss_pa_q    <= f2_pa[PA_W-1:6];  // 同上：锁存本行 PA
            end
          end
          if (l1i_req_fire) f2_req_sent_q <= 1'b1;
        end
      end

      // ---------------- s2 定案窗口（仅 TIMING 档）----------------
      // 本组在 s2 的**第一拍**采一次定案（BPU 影子的有效拍 = 该组的 F2 下一拍）；
      // 之后保持，直到排空进 F3。`s2_snap_vld_q`（I-57：F2 停顿期锁存）的组随时可算，
      // 结果同值。PERF 档无 s2，整块常量折叠。
      if (SCAN_SPLIT) begin
        s2_new_q <= f2_capture && !f3_redirect_valid_o && !flush_i;
        if (s2_pick_now) begin
          s2_selc_v_q   <= s2_selc_v_c;
          s2_selc_pc_q  <= s2_selc_pc_c;
          s2_selc_tgt_q <= s2_selc_tgt_c;
          s2_selc2_pc_q  <= s2_selc2_pc_c;
          s2_selc2_tgt_q <= s2_selc2_tgt_c;
          s2_pick_ok_q <= s2_pick_ok_c;
        end
        // 1-beat：新组进入 s2 或旧组排空后，陈旧随组束必须清零；否则无束组
        //   会带上一组的 f3_selc_v_q=1 盖住 F3 组合定案。
        if (S2_ONE_BEAT && (f2_capture || s2_drain)) begin
          s2_selc_v_q  <= 1'b0;
          s2_pick_ok_q <= 1'b0;
        end
      end

      // ---------------- s2 → F3（仅 TIMING 档）----------------
      // `fe_sel` 已在 s2 拍用寄存的 scan 算完，偏移直接落 `f3_ofs_*`。
      // 本块在 F2→s2 之后，而**后写者胜**（非阻塞赋值按块序覆盖）：同拍
      // "s2 排空 + F2 灌入"时若这里写 `1'b0`，刚才灌进来的组会当场丢掉
      // （tb_trap_split 实测：每 3 拍丢一组，D1 流跳过整行）。因此排空后的
      // s2 有效位必须取"本拍是否真的灌入了新组"（`f2_capture`）。
      if (SCAN_SPLIT && s2_drain) begin
        s2_valid_q <= f2_capture;
        // TS-21：s2→F3 那一拍同时是 s2b 排空拍 —— s2b 有效位/组镜像用 s2 的
        //   （后写者胜：本块在 F2→s2 块之后），f3_ofs 源在下方切到 s2b 镜像。
        s2b_valid_q <= f2_capture;
        s2b_pc_q    <= s2_pc_q;
        s2b_ftq_q   <= s2_ftq_q;
        s2b_seq_q   <= s2_seq_q;
        s2b_data_q  <= s2_data_q;
        s2b_bytes_q <= s2_bytes_q;
        s2b_bt_q    <= s2_bt_q;
        s2b_fault_q <= s2_fault_q;
        s2b_cause_q <= s2_cause_q;
        s2b_branch_pc_q  <= s2_branch_pc_q;
        s2b_branch_tgt_q <= s2_branch_tgt_q;
        // TS-21：镜像必须与 s2b 组数据同拍写完 —— F3 emit / f3_ofs 装载是**组合**
        //   消费 s2b_ofs_* 与 s2b_snap_* 的（本块就是 s2b 排空拍）；缺写的字段会
        //   在 Verilator 构建里被隐式建成 1 bit 网（s2b_pc_q 实测），补齐全字段。
        s2b_snap_vld_q <= s2_snap_vld_q;
        s2b_snap_pc_q  <= s2_snap_pc_q;
        s2b_snap_tgt_q <= s2_snap_tgt_q;
        for (int b = 0; b < 3; b++) begin
          for (int i = 0; i < 13; i++) begin
            s2b_ofs_A[b][i]  <= s2b_ofs_A_c[b][i];
            s2b_ofs4_A[b][i] <= s2b_ofs4_A_c[b][i];
            s2b_ofs_B[b][i]  <= s2b_ofs_B_c[b][i];
            s2b_ofs4_B[b][i] <= s2b_ofs4_B_c[b][i];
          end
        end
        s2b_use_b <= s2b_use_b_c;
        // 定案分支：s2 拍已用本组的快照算好并保持（见 f3_sel 段），随组带进 F3。
        f3_selc_v_q    <= s2_selc_v_e;
        f3_selc_pc_q   <= s2_selc_pc_e;
        f3_selc_tgt_q  <= s2_selc_tgt_e;
        f3_selc2_pc_q   <= s2_selc2_pc_e;
        f3_selc2_tgt_q  <= s2_selc2_tgt_e;
        f3_selc_ok_q   <= s2_pick_ok_e;
        f3_selc_ok_seq_q <= s2_seq_q;
        f3_valid_q <= 1'b1;
        f3_pc_q        <= s2_pc_q;
        f3_ftq_q       <= s2_ftq_q;
        f3_seq_q       <= s2_seq_q;
        f3_data_q      <= s2_data_q;
        f3_ctrl_map_q  <= s2_ctrl_map_c;
        // TS-21：3 档的 ofs 源是 s2b 镜像（s2b 拍组合产物已在上方镜像块就位）；
        //   1/2 档沿用 s2/F2 拍的 scan_ofs_*。
        if (FE_ALIGN_STAGES == 3) begin
          for (int b = 0; b < 3; b++) begin
            for (int i = 0; i < 13; i++) begin
              f3_ofs_A[b][i]  <= s2b_ofs_A[b][i];
              f3_ofs4_A[b][i] <= s2b_ofs4_A[b][i];
              f3_ofs_B[b][i]  <= s2b_ofs_B[b][i];
              f3_ofs4_B[b][i] <= s2b_ofs4_B[b][i];
            end
          end
        end else begin
          for (int b = 0; b < 3; b++) begin
            for (int i = 0; i < 13; i++) begin
              f3_ofs_A[b][i]  <= scan_ofs_A[b][i];
              f3_ofs4_A[b][i] <= scan_ofs4_A[b][i];
              f3_ofs_B[b][i]  <= scan_ofs_B[b][i];
              f3_ofs4_B[b][i] <= scan_ofs4_B[b][i];
            end
          end
        end
        f3_branch_pc_q <= s2_branch_pc_q;
        f3_brrel_f1_q  <= line_rel(s2_pc_q[VA_W-1:6], s2_branch_pc_q[VA_W-1:6]);
        f3_brrel_sel_q <= line_rel(s2_pc_q[VA_W-1:6], s2_selc_pc_e[VA_W-1:6]);
        f3_consume_q   <= f3_consume_c;
        f3_branch_tgt_q <= s2_branch_tgt_q;
        f3_bytes_q     <= s2_bytes_q;
        f3_bt_q        <= s2_bt_q;
        f3_fault_q     <= s2_fault_q;
        f3_cause_q     <= s2_cause_q;
        f3_snap_vld_q  <= s2_snap_vld_q;
        f3_snap_pc_q   <= s2_snap_pc_q;
        f3_snap_tgt_q  <= s2_snap_tgt_q;
      end

      // ---------------- s2b → F3（仅 3 档 + !SCAN_SPLIT）----------------
      // PERF 档 3 级：s2 不存在，组直接停在 s2b（F2 capture 写入），排空拍由本块
      //   交付 F3。与上方 s2→F3 块同源同序（后写者胜：本块在其后，排空+灌入同拍
      //   时 `s2b_valid_q <= f2_capture` 覆盖本块的 0）。I-57 锁存随 s2b_snap_*；
      //   f3_ofs 取 s2b 镜像（g_s2b_sel 的组合产物在同拍就位）。
      if (FE_ALIGN_STAGES == 3 && !SCAN_SPLIT && s2b_valid_q && f3_ready &&
          !flush_i && !f3_redirect_valid_o) begin
        s2b_valid_q <= f2_capture;
        f3_valid_q  <= 1'b1;
        f3_pc_q     <= s2b_pc_q;
        f3_ftq_q    <= s2b_ftq_q;
        f3_seq_q    <= s2b_seq_q;
        f3_data_q   <= s2b_data_q;
        // ofs 直接取 s2b 拍的组合产物（!SCAN_SPLIT 时 s2b_ofs_* 镜像无人写 ——
        //   它只在 SCAN_SPLIT 的 s2→F3 块里写；本块同拍就能拿到 comb 值）。
        for (int b = 0; b < 3; b++) begin
          for (int i = 0; i < 13; i++) begin
            f3_ofs_A[b][i]  <= s2b_ofs_A_c[b][i];
            f3_ofs4_A[b][i] <= s2b_ofs4_A_c[b][i];
            f3_ofs_B[b][i]  <= s2b_ofs_B_c[b][i];
            f3_ofs4_B[b][i] <= s2b_ofs4_B_c[b][i];
          end
        end
        f3_branch_pc_q <= s2b_branch_pc_q;
        f3_branch_tgt_q <= s2b_branch_tgt_q;
        f3_bytes_q     <= s2b_bytes_q;
        f3_bt_q        <= s2b_bt_q;
        f3_fault_q     <= s2b_fault_q;
        f3_cause_q     <= s2b_cause_q;
        f3_snap_vld_q  <= s2b_snap_vld_q;
        f3_snap_pc_q   <= s2b_snap_pc_q;
        f3_snap_tgt_q  <= s2b_snap_tgt_q;
      end

      // ---------------- 清扫结束：重发 ITLB 请求 ----------------
      // ITLB 的 fill 响应（`resp_valid_o = pend_q && fill_valid_i`）只在对齐拍有效。
      // 若它在清扫冻结窗口里到达，F2 既没判定也没采信，响应就"用掉"了；而
      // `f2_itlb_req_done_q` 已置 1 会让 F2 再也不发请求 ⇒ 永久 ITLB_MISS。
      // 冻结结束的第 1 拍清 done，让下一拍重新请求（ITLB 命中则同拍响应，miss 则
      // 走 fill —— 组不丢）。放在 `itlb_req_fire` 赋值之后，优先级更高。
      if (f2_post_inval) f2_itlb_req_done_q <= 1'b0;

      // ---------------- 未被消费的 ITLB 响应：下一拍重发请求 ----------------
      // ITLB 响应是**单拍**的（命中拍与 req_fire 同拍；走查则由 fill 拍给一拍），
      // 一旦这一拍没能让 F2 解析，响应就永久消失。而降级路径（data-way 重放、
      // 别名重扫、fill 静默拍）都不会自己再发请求，`f2_itlb_req_done_q` 停在 1
      // ⇒ 永久 ST_ITLB_MISS（smoke_bus：0xbe 的走查响应 hit way=2、data way=0，
      // 此后一直到 max_cycles（66640 拍）都没有再退休一条指令；别名重扫 + 走查
      // 响应是同一类）。
      // 判据取「本拍确实收到响应、判定可用、但没解析也没置 miss」：翻译只与 VA
      // 有关（f2_pc_q 不变），重发必然拿到同一份翻译；下一拍 tag/data Q 已按
      // 上一拍的重放/重扫地址就位，命中响应与对齐后的 Q 同拍 ⇒ `f2_hit` 成立。
      // 置 miss 的路径除外：refill 写 tag 时本块会清 done 并唤醒。
      // 放在 `itlb_req_fire` 赋值之后（优先级更高：本拍 done 仍为 1，请求不会
      // 真的发出，二者不冲突）。
      if (itlb_resp_own && f2_valid_q && f2_eval_ok && !f2_resolved &&
          !f2_miss_q)
        f2_itlb_req_done_q <= 1'b0;

      // ---------------- F1 → F2 ----------------
      // 与 F2→F3 同拍发生（f2_capture 释放 F2）；本块的赋值在后，覆盖上式。
      // F3 重定向拍优先：本拍 F1 上就是 pc_gen 给出的重定向目标（读口已按它
      // 发地址），F2 的旧组（错误路径）整体丢弃。与 flush 路径的区别只在于
      // F3 自己的组保留（它还没写进 ibuf，前缀是正确路径）。
      if (f3_redirect_valid_o) begin
        f2_valid_q      <= f1_valid_i;
        f2_pc_q         <= f1_pc_i;
        f2_ftq_q        <= f1_ftq_id_i;
        f2_seq_q        <= f1_seq_q;
        f2_way_pred_q   <= f1_way_start;
        f2_branch_pc_q  <= f1_branch_pc_i;
        f2_branch_tgt_q <= f1_branch_target_i;
        f2_bytes_q      <= f1_bytes_valid_i;
        f2_bt_q         <= f1_branch_taken_i;
        f2_data_way_q   <= f1_way_start;
        f2_alias_q      <= 1'b0;
        f2_alias_done_q <= 1'b0;
        f2_miss_q       <= 1'b0;
        f2_miss_err_q   <= 1'b0;
        f2_miss_pa_q    <= '0;
        f2_req_sent_q   <= 1'b0;
        f2_fill_q       <= fill_tag_we_eff;   // 入 F2 当拍的 fill 使首拍 Q 仍是旧值
        f2_itlb_req_done_q <= 1'b0;
        // I-57：换组 ⇒ 上一个组的快照窗口/锁存作废。
        f2_pred_win_q   <= 1'b0;
        f2_pred_sel_q   <= 1'b0;
      end else if ((!f2_valid_q || f2_capture) && !flush_i) begin
        f2_valid_q      <= f1_valid_i;
        f2_pc_q         <= f1_pc_i;
        f2_ftq_q        <= f1_ftq_id_i;
        f2_seq_q        <= f1_seq_q;
        f2_way_pred_q   <= f1_way_start;
        f2_branch_pc_q  <= f1_branch_pc_i;
        f2_branch_tgt_q <= f1_branch_target_i;
        f2_bytes_q      <= f1_bytes_valid_i;
        f2_bt_q         <= f1_branch_taken_i;
        f2_data_way_q   <= f1_way_start;
        f2_alias_q      <= 1'b0;
        f2_alias_done_q <= 1'b0;
        f2_miss_q       <= 1'b0;
        f2_miss_err_q   <= 1'b0;
        f2_miss_pa_q    <= '0;
        f2_req_sent_q   <= 1'b0;
        f2_fill_q       <= fill_tag_we_eff;   // 入 F2 当拍的 fill 使首拍 Q 仍是旧值
        f2_itlb_req_done_q <= 1'b0;
        // I-57：换组 ⇒ 上一个组的快照窗口/锁存作废。
        f2_pred_win_q   <= 1'b0;
        f2_pred_sel_q   <= 1'b0;
      end
      // 组序号：本拍被 F2 取走的 F1 组（与上面的捕获条件同源）。
      if (f1_valid_i && f1_ready_o) f1_seq_q <= f1_seq_q + 4'd1;
    end
  end

  // 未使用输入（接口完整性）：attr/loop_hit 由后续 L1I 属性检查与 loop 旁路使用。
  logic unused_inputs;
  assign unused_inputs = ^{itlb_resp_attr_i, itlb_resp_perm_i[1:0], f1_loop_hit_i,
                          data_chk_rd, tag_rd_chk, f2_pa[5:0],
                          bpu_pc_e[5:0],   // 只复核 64 B 组基址（低 6 位无意义）
                          al_bytes,            // emit 改接 f3_bytes_q；al_bytes 只剩
                                               // ALIGN_TWO_STAGE=0 回退分支引用
                          4'd0};


`ifndef SYNTHESIS
  // ---- I-55 组归属断言 ---------------------------------------------------
  // ① 改道拍 F3 里不能还是刚完成的那一组：否则 `f3_kill_id` 会指向正确路径组，
  //    把还没写进 ibuf 的整组连同 FTQ 条目一起作废（0x1b00 洞）。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f3_redirect_valid_o)
      assert (!(f3_valid_q && (f3_seq_q == f3_done_seq_q)))
        else $error("fetch_pipe: F3 redirect kills its own group (seq=%0d ftq=%0d pc=%h)",
                    f3_done_seq_q, f3_ftq_q, f3_pc_q);
  end
  // ② 改道只在挂起项自己的组完成时才触发。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f3_redirect_valid_o)
      assert (f3_redir_pend_q && f3_done_match)
        else $error("fetch_pipe: F3 redirect fired without a group match");
  end
  // ③ 锁存的分支决策不得套用到别的组上：锁存器不属于当前组时，生效值必须来自
  //    本拍自己的 F3 选择（`f3_sel_*`），不能是残留的 `f3_eff_*_q`。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f3_lat_q && !f3_lat_own && f3_eff_valid_c)
      assert ((f3_eff_bpc_c == f3_cpc) && (f3_eff_btgt_c == f3_cgt))
        else $error("fetch_pipe: stale F3 latch leaked to group seq=%0d pc=%h (lat seq=%0d bpc=%h)",
                    f3_seq_q, f3_pc_q, f3_lat_seq_q, f3_eff_bpc_c);
  end
  // ⑦ 刀 1 的身份匹配：`f3_selc_ok_seq_q` 与 `f3_seq_q` 匹配时，s2 拍寄存的
  //    `f3_selc_ok_q` 必须与 F3 拍现算的组合式逐位相同（同一行数据、同一偏移、
  //    同一个 `f3_insn_is_ctrl`）。不匹配即回退，不判定。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && SCAN_SPLIT && !grp_valid_q && f3_selc_v_q &&
        (f3_seq_q == f3_selc_ok_seq_q))
      assert (f3_selc_ok_q ==
              (f3_sel && f3_insn_is_ctrl(al_data, f3_sel_pc[5:0])))
        else $error("fetch_pipe: s2 selc_ok identity mismatch seq=%0d pc=%h ok=%b comb=%b",
                    f3_seq_q, f3_pc_q, f3_selc_ok_q,
                    f3_sel && f3_insn_is_ctrl(al_data, f3_sel_pc[5:0]));
  end
  // ④ 并行 tag 单副本：一次读出的 8 lane 至多一个 (valid && tag 相等)。fill 后的
  //    旧 Q 拍（f2_fill_q）不判定——那时 Q 与刚写入的内容无关，仍应满足单副本。
  //    只在**本组自己的响应**拍判定：别的页的 PA 与本组 tag 无可比性。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f2_valid_q && itlb_resp_own && !itlb_fault && !f2_fill_q)
      assert ($onehot0(tag_raw_match))
        else $error("fetch_pipe: multiple L1I tag matches set=%0d pc=%h oh=%b",
                    f2_pc_q[12:6], f2_pc_q, tag_raw_match);
  end
  // ⑤ 命中拍 data Q 的 way 必须与 tag 命中 way 一致（否则会在错行数据上交付）。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f2_valid_q && f2_hit)
      assert (hit_way == f2_data_way_q)
        else $error("fetch_pipe: hit way %0d != data way %0d pc=%h",
                    hit_way, f2_data_way_q, f2_pc_q);
  end
  // ⑥ ITLB 的响应不得被"用掉"后无声卡死（smoke_bus 0xbe 死锁的回归断言）。
  //    ITLB 响应单拍有效：若一拍响应没能让 F2 解析（典型：响应落在 tag 命中 way
  //    与在途 data Q 不一致的拍上，本拍只能重放 data 读；或走查响应撞上别名重扫
  //    / fill 静默拍），下一拍必须已经**重新提出 ITLB 请求**，或已解析 / 已置
  //    miss（refill 自恢复）/ 本组已离开 F2。缺了这条，F2 就永久停在
  //    ST_ITLB_MISS（响应没了、请求也不再发）。
  logic f2_itlb_rsp_unresolved_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) f2_itlb_rsp_unresolved_q <= 1'b0;
    else
      f2_itlb_rsp_unresolved_q
        <= f2_valid_q && f2_eval_ok && itlb_resp_own && !f2_resolved &&
           !f2_miss_q;
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && f2_itlb_rsp_unresolved_q)
      assert (!f2_valid_q || f2_resolved || f2_miss_q || itlb_req_valid_o ||
              f2_hold_way)
        else $error("fetch_pipe: ITLB response swallowed, no re-request pc=%h done=%b rspv=%b replay=%b stall=%0d",
                    f2_pc_q, f2_itlb_req_done_q, itlb_resp_valid_i,
                    f2_need_data_replay, stall_code_o);
  end

`endif

`ifndef SYNTHESIS
  // ---- I-200 时钟沿不变量：被清扫作废的 L1I 行必须由一次 refill 重新写满 ------
  // 语义（`openpif_l1i_inval` 的 epoch 闸门 + 单写口时分复用的长期护栏）：
  //   * fence.i 的清扫对每个 {set, way} lane 写 `valid=0` ⇒ 该 lane 标记"待重填"；
  //   * 只有 tag 与 data **同时落盘**的 refill（`fill_tag_we_eff`，闸门内恒 0）
  //     才清除该标记；
  //   * 于是"读出的 lane valid=1 但它仍处于待重填"只能来自一类缺陷：旧行在清扫
  //     期间/闸门外复活、或 tag 写生效而 data 写被丢（半行）。
  // 判据取 tag 读口寄存后的那一拍（`trace_rd_en_q`/`trace_rd_set_q` = 产生该 tag Q
  // 的那次读），与 `tag_rd_data` 的 RDLAT=1 契约逐拍对齐。
  logic                              trace_rd_en_q;
  logic [SET_W-1:0]                  trace_rd_set_q;
  // `lane_stale_q[set][way]` = "该 lane 被失效清扫写过、且此后没有 refill 重新写满"。
  //   取反语义（1=脏、0=干净）是为了让**复位值 0 = 放行**：L1I 阵列本身不复位，
  //   TB/上层可以在复位期间就预填行（tb_fetch_top/tb_f1_pred/tb_redirect 都这么做），
  //   那种行不经过"清扫→refill"，不应被判违例。
  logic [L1I_SETS-1:0][L1I_WAYS-1:0] lane_stale_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      trace_rd_en_q  <= 1'b0;
      trace_rd_set_q <= '0;
      lane_stale_q   <= '0;
    end else begin
      trace_rd_en_q  <= tag_rd_en;
      trace_rd_set_q <= tag_rd_addr;
      // 清扫 lane 写（valid=0 落盘）⇒ 该 lane 必须由后续 refill 重新写满
      if (l1i_inval_busy && inval_wr_en)
        lane_stale_q[inval_wr_addr[SET_W-1:0]][inval_wr_addr[TAG_ADDR_W-1:SET_W]] <= 1'b1;
      // refill 写（tag + data **同拍落盘**才叫"写满"）⇒ 该 lane 已由 fence.i 之后的取数重填
      if (fill_tag_we_eff && fill_data_we_eff)
        lane_stale_q[l1i_fill_tag_addr_i[SET_W-1:0]][l1i_fill_tag_addr_i[TAG_ADDR_W-1:SET_W]] <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && trace_rd_en_q) begin
      for (int w = 0; w < L1I_WAYS; w++) begin
        if (tag_lane[w][L1I_TAG_W] && lane_stale_q[trace_rd_set_q][w])
          $error("fetch_pipe: L1I lane valid without a refill since the last invalidate sweep (set=%0d way=%0d tag=%h)",
                 trace_rd_set_q, w, tag_lane[w][L1I_TAG_W-1:0]);
      end
    end
  end

  bit qydbg_fp;
  int qycyc_fp;   // 初值由 SV 隐式 0 给定（避免 initial + always_ff 双驱动）
  initial qydbg_fp = $test$plusargs("qy_debug");
  always_ff @(posedge clk_i) begin
    qycyc_fp <= qycyc_fp + 1;

    if (qydbg_fp && (itlb_req_fire || itlb_resp_valid_i))
      $display("[QYEV %0d] fire=%b rspv=%b hit=%b res=%b miss=%b aliasnow=%b done=%b pc=%h",
               qycyc_fp, itlb_req_fire, itlb_resp_valid_i, f2_hit, f2_resolved, f2_miss_q, alias_now, f2_itlb_req_done_q, f2_pc_q);
    if (qydbg_fp && ((qycyc_fp % 200) == 0))
      $display("[QYFP %0d] f2v=%b miss=%b sent=%b stall=%b code=%0d done=%b itlbrqv=%b rdy=%b rspv=%b f4v=%b f3v=%b",
               qycyc_fp, f2_valid_q, f2_miss_q, f2_req_sent_q, stall_o, stall_code_o,
               f2_itlb_req_done_q, itlb_req_valid_o, itlb_req_ready_i, itlb_resp_valid_i, f4_valid_q, f3_valid_q);
    if (qydbg_fp && (f3_redir_req || f3_redirect_valid_o))
      $display("[QYF3 t=%0d] align=%b sel=%b selpc=%h tgt=%h need=%b req=%b pend=%b done=%b fire=%b f3pc=%h f3bt=%b f3bpc=%h f3btgt=%h f2v=%b f2pc=%h",
               $time, f3_align, f3_sel, f3_sel_pc, f3_sel_tgt, f3_need_redir,
               f3_redir_req, f3_redir_pend_q, f3_grp_done_q, f3_redirect_valid_o,
               f3_pc_q, f3_bt_q, f3_branch_pc_q, f3_branch_tgt_q, f2_valid_q, f2_pc_q);
  end

  // ------------------------------------------------------------------
  // +scilen：s2 定案窗口 / f3_align 的拍级归因（TmPerfFix 临时探针）。
  //   只数不计功能：s2_pick_now 各来源的拍数、随组束进 F3 时的 taken 分布、
  //   f3_align 的 ok/novalid/pcmis、F3 组退休数。末尾由 TB 侧在 tohost 后打印。
  // ------------------------------------------------------------------
  int sc_newpk, sc_drnpk, sc_hitpk, sc_snappk;   // s2_pick_now 来源拍数
  int sc_dirpk, sc_rdir;                          // drn 拍里 new 同拍 / 仅 drn
  int sc_f3v, sc_f3tk, sc_f3ntk;                  // 随组束进 F3：valid / taken / not-taken
  int sc_align_ok, sc_align_nv, sc_align_pc, sc_align_ld; // f3_align 结果
  int sc_ret;                                    // F3 组退休（进 F4/ibuf）数
  int sc_f3raw, sc_f3dly;                        // F3 拍 raw/延迟影子对位
  int sc_redreq, sc_redfire, sc_corr;            // 改道请求/触发/纠正
  int sc_grp;                                    // grp（组后半）拍
  initial begin
    sc_newpk = 0; sc_drnpk = 0; sc_hitpk = 0; sc_snappk = 0;
    sc_dirpk = 0; sc_rdir = 0;
    sc_f3v = 0; sc_f3tk = 0; sc_f3ntk = 0;
    sc_align_ok = 0; sc_align_nv = 0; sc_align_pc = 0; sc_align_ld = 0;
    sc_ret = 0; sc_f3raw = 0; sc_f3dly = 0;
    sc_redreq = 0; sc_redfire = 0; sc_corr = 0; sc_grp = 0;
  end
  final begin
    if ($test$plusargs("scilen")) begin
      $display("[SCILEN newpk=%0d drnpk=%0d hitpk=%0d snappk=%0d dirpk=%0d rdir=%0d]",
               sc_newpk, sc_drnpk, sc_hitpk, sc_snappk, sc_dirpk, sc_rdir);
      $display("[SCILEN f3v=%0d f3tk=%0d f3ntk=%0d aok=%0d anv=%0d apc=%0d ald=%0d ret=%0d raw=%0d dly=%0d]",
               sc_f3v, sc_f3tk, sc_f3ntk, sc_align_ok, sc_align_nv,
               sc_align_pc, sc_align_ld, sc_ret, sc_f3raw, sc_f3dly);
      $display("[SCILEN redreq=%0d redfire=%0d corr=%0d grp=%0d]",
               sc_redreq, sc_redfire, sc_corr, sc_grp);
    end
  end
  always @(posedge clk_i) begin  // initial 清零 + 阻塞自增 ⇒ 非 always_ff（VCS ICPD）
    if (rst_n_i && $test$plusargs("scilen")) begin
      if (s2_pick_now) begin
        if (s2_new_q) sc_newpk = sc_newpk + 1;
        if (s2_pick_drn) begin
          sc_drnpk = sc_drnpk + 1;
          if (s2_new_q) sc_dirpk = sc_dirpk + 1; else sc_rdir = sc_rdir + 1;
        end
        if (s2_hit_e) sc_hitpk = sc_hitpk + 1;
        if (s2_snap_vld_q) sc_snappk = sc_snappk + 1;
      end
      // 随组束进 F3 的拍（s2→F3 换组拍）上的 taken 分布。
      if (SCAN_SPLIT && s2_valid_q && f3_ready && !flush_i && !f3_redirect_valid_o) begin
        if (s2_selc_v_e) begin
          sc_f3v = sc_f3v + 1;
          if (s2_selc_pc_e != '0) sc_f3tk = sc_f3tk + 1; else sc_f3ntk = sc_f3ntk + 1;
        end
      end
      // f3_align 的结果分布（组退休拍的三态 + 晚到锁存）。
      if (f3_valid_q) begin
        if (f3_align && f3_sel_ok) sc_align_ok = sc_align_ok + 1;
        else if (!f3_align && f3_selc_v_q) sc_align_nv = sc_align_nv + 1;
        else if (f3_align && !f3_sel_ok) sc_align_pc = sc_align_pc + 1;
        else if (!f3_align && !f3_selc_v_q && f3_lat_q) sc_align_ld = sc_align_ld + 1;
      end
      // F3 拍上的影子对位（连续流下影子追平的是 F3 组而非 s2 组）：
      //   raw 影子 vs f3_pc_q / 延迟影子 bpu_pc_e vs f3_pc_q。
      if (f3_valid_q) begin
        if (f3_pred_valid_i && (f3_pred_pc_i[VA_W-1:6] == f3_pc_q[VA_W-1:6]))
          sc_f3raw = sc_f3raw + 1;
        if (bpu_vld_e && (bpu_pc_e[VA_W-1:6] == f3_pc_q[VA_W-1:6]))
          sc_f3dly = sc_f3dly + 1;
      end
      // F3 组退休（最后一拍进 F4/ibuf）。
      if (ibuf_wr_valid_o) sc_ret = sc_ret + 1;
      if (f3_redir_req) sc_redreq = sc_redreq + 1;
      if (f3_redirect_valid_o) sc_redfire = sc_redfire + 1;
      if (f3_corr_valid) sc_corr = sc_corr + 1;
      if (grp_valid_q) sc_grp = sc_grp + 1;
    end
  end

`endif
  // ===================================================================
  // I-201 长期护栏（仅仿真，`+trapdbg` 门控；默认零输出、零功能影响）
  // ===================================================================
  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- A4：改道当拍不得采信 F3 源对齐结果 ------------------------------
  //   `f3_redirect_valid_o=1` ⇒ 本组的源对齐结果作废，F4 装载/旁路必须为 0
  //   （组后半 `grp_valid_q` 路径除外）。任何“改道拍把旧组装进 F4”的回归
  //   都会在这里立刻暴露。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("trapdbg") &&
        f3_redirect_valid_o && !grp_valid_q && (f4_ld || f4_bypass))
      $error("[A4-redir] 重定向当拍仍采信 F3 源对齐结果（f4_ld=%b f4_bypass=%b w_pc0=%h）",
             f4_ld, f4_bypass, w_pc[0]);
  end

  // ---- A5：一个 ibuf 写组的 lane 内 pc 必须连续 ------------------------
  //   `wr_pc[i] == wr_pc[i-1] + wr_len[i-1]`（`i < wr_cnt`）。
  //   越界派发/长度推进错会在这条上直接暴露，不必等到 mcause=2。
  //   注意 `wr_len` 是 2 bit 编码：2'd2 ⇒ 2 B，2'd0 ⇒ 4 B（不是字节数）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("trapdbg") && ibuf_wr_valid_o) begin
      automatic logic [VA_W-1:0] a5_exp = ibuf_wr_pc_o[0];
      for (int i = 1; i < 12; i++) begin
        if (i < int'(ibuf_wr_cnt_o)) begin
          a5_exp = a5_exp + VA_W'((ibuf_wr_len_o[i-1] == 2'd2) ? 2 : 4);
          if (ibuf_wr_pc_o[i] != a5_exp)
            $error("[A5-wrpc] ibuf 写组 lane%0d 不连续：pc=%h 期望=%h（cnt=%0d）",
                   i, ibuf_wr_pc_o[i], a5_exp, ibuf_wr_cnt_o);
        end
      end
    end
  end
  // ---- S2：scan 拆级的占位账本（不重不漏）-------------------------------
  //   拆级把"组"从 F2→F3 直通改成 F2→s2→F3，s2 只有一个占位。三条不变量：
  //   ① 灌入只在 s2 空或同拍排空时发生（否则覆盖未消费的组 = 丢组）；
  //   ② 排空进 F3 的下一拍，F3 里必须就是 s2 携带的那个组（不串组）；
  //   ③ s2 排空与灌入同拍时，有效位取"本拍真的灌入了"（`s2_valid_q <= f2_capture`），
  //      不得出现"灌入被排空的 0 覆盖"（tb_trap_split 历史缺陷）。
  //   全部门控在 `+trapdbg`（默认零输出、零功能影响）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("trapdbg") && SCAN_SPLIT) begin
      // 3 档：s2b 可被覆盖（s2b_ready 放宽）⇒ "s2 占用时灌入"只在 s2b 也未
      //   排空/覆盖时才丢组。
      if (f2_capture && s2_valid_q && !s2_drain &&
          !(FE_ALIGN_STAGES == 3 && s2b_valid_q))
        $error("[S2-occ] s2 被占用时灌入新组（会丢组）：s2_pc=%h f2_pc=%h drain=%b",
               s2_pc_q, f2_pc_q, s2_drain);
    end
  end
  logic                s2_drain_d;
  logic [VA_W-1:0]     s2_pc_d;
  always_ff @(posedge clk_i) begin
    s2_drain_d <= SCAN_SPLIT && s2_drain;
    s2_pc_d    <= s2_pc_q;
  end
  always_ff @(posedge clk_i) begin
    if (rst_n_i && $test$plusargs("trapdbg") && SCAN_SPLIT &&
        s2_drain_d && !flush_i && !f3_redirect_valid_o) begin
      if (!f3_valid_q)
        $error("[S2-lost] s2 排空进 F3 后 F3 无组：pc=%h", s2_pc_d);
      else if (f3_pc_q != s2_pc_d)
        $error("[S2-mix] F3 组身份与 s2 排空组不符：f3_pc=%h s2_pc=%h",
               f3_pc_q, s2_pc_d);
    end
  end
`endif
  // synopsys translate_on

endmodule
