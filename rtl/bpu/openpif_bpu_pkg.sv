// openpif_bpu_pkg.sv — BPU 几何、编码与散列函数（唯一 BPU 数值来源）
//
// 职责
//   rtl/bpu 下全部模块共享的几何常量、分支类型编码、TAGE/ITTAGE 索引与标签散列。
//   数值逐项对应 spec/design/microarch/bpu.md §2.1–§2.3；通用位宽（VA_W/BR_ID_W 等）
//   仍从 openpif_params_pkg 取，本 package 只补 BPU 专属几何，不重复定义同名参数。
//
// 时钟 / 复位
//   纯组合函数与常量，无状态。
//
// 关键不变量
//   I-1 `BPU_TAGE_TABLES` 只数 tagged 表 T1..T4；`T0` 是无 tag 基表，单列。
//   I-2 表按取指位置拆 4 个 bank（bank = pc[5:4] = 块号 A..D），容量不变（bpu.md §2.2）。
//   I-3 索引与标签用**不同**的历史折叠：索引直接用 fold，标签再与 pc 高位交叉散列。
//   I-4 ITTAGE 的四条历史长度 {4,10,24,56} 全部落在 ih[55:0] 内。
//
// @spec-ref spec/design/microarch/bpu.md §2.1（参数）、§2.2（表几何）、§5.3/§5.4（散列）
// @spec-ref spec/design/microarch/interface.md §2（TAGE_TABLES 口径）
// @agent-caution 参数值变更必须同步 bpu.md §2 的存储账目与 spec/design/timing_budget.d/bpu.json；
//   `openpif_params_pkg::TAGE_TABLES` 已对齐为 4（与 bpu.md §2.2 口径一致）。

`ifndef OPENPIF_BPU_PKG_SV
`define OPENPIF_BPU_PKG_SV

package openpif_bpu_pkg;
  import openpif_params_pkg::*;

  // ---- 取指组 / 分支类型编码 ------------------------------------------------
  localparam int BPU_FETCH_BLOCKS = 4;    // 64 B/拍 = 4×16 B 块
  localparam int BPU_BLOCK_BYTES  = 16;
  localparam int BPU_SLOT_W       = 3;    // 块内半字号 pc[3:1]
  localparam int BPU_MASK_W       = 16;   // 32 B 半区内的半字掩码
  localparam int BPU_BR_ID_W      = BR_ID_W;
  localparam int BPU_CHKPT        = RAT_CHECKPOINTS;
  localparam int BPU_GHR_BITS     = 256;
  localparam int BPU_IH_BITS      = 56;
  localparam int BPU_VA          = VA_W;

  // ---- v2 candidate-B 预测保真度开关（Pred* 对齐 models/model_v2/cfg/cfg.go）--------
  // 每个开关都是**默认 = candidate B** 的编译期常量；置 0 回到已交付 RTL 的行为，
  // 用于"关掉该特性"的变异对照（run: 改本常量 → 重跑同一 TB/CoreMark）。
  // 模块级参数（openpif_tage/hist/ras/btb 的 PER_PC/T0_ALWAYS/...）缺省为 0（旧行为），
  // 由 `openpif_bpu_top` 把这里的值透传下去，故"系统默认"永远是 candidate B。
  //
  //   HIST_FIX   PredHistFix：重定向恢复后补插本拍已解析分支的真实结果；无快照时
  //              也补插（旧 RTL 在该拍整拍丢弃历史更新，后续上下文整体错一位）。
  //   GHR_SPEC   PredGhrSpec：F3 定案拍即把预测方向插入 GHR（旧 RTL 只在 E1 解析后
  //              插入，历史比取指流落后整个 FTQ→rename→issue 深度）。
  //   TAGE_PC    PredTagePC：TAGE/T0 索引与标签混入分支块内偏移 pc[3:1]（按指令而非
  //              16 B 块索引；预测侧用 uBTB 预测偏移，训练侧用实测 pc）。
  //   T0_ALWAYS  PredT0Always：每条条件分支都训练 T0 基表（旧 RTL 只在 T0 是 provider
  //              时训练，有 tagged 命中时 T0 长期不更新，provider 失效后回落值是错的）。
  //   TAGE_FULL  PredTageFull：provider 计数器在弱态（3/4）时同时训练 alt 表，
  //              provider 判错且 u=0 时向更长表分配（旧 RTL 只训练 provider 一项）。
  //              模型侧的"first-free-entry 分配"需要 tagged 阵列第二个读口
  //              （rtl/mem 归口，见 reports 的接口请求），本实现用盲写分配近似。
  //   BTB_2SLOT  PredBtbTwoSlot：训练写保留 FTB 的另一个槽（旧 RTL 整项重建、清空
  //              slot1，一个块两条 taken 分支时互相冲刷）。需要 core_top 把
  //              `bpu_meta_t.btb_slot` 从 FTQ 快照透传到 E1（见 bpu_top 端口说明）。
  //   RAS_SPEC   PredRasSpec：F3 预测侧 push/pop（旧 RTL 在 E1+1 用实测 call/ret
  //              更新，深取指流看到的是过期返回栈）。
  //   RAS_KEEP   重定向且**没有**检查点快照时保留 RAS（旧 RTL 清栈重建：core_top
  //              的 `i_chk_valid` 目前恒 0，每次重定向都把返回栈清零，ret 长期失准）。
  // 每个开关的默认值 = "本实现自洽 + 不需要别的 owner 加端口"才置 1。接线状态：
  //   HIST_FIX  ✅ 只用现有端口（i_e1_seq/br_id/restore_seq；restore_seq 目前接 0，
  //             代码内用 br_id 兜底）
  //   GHR_SPEC  ⛔ **默认关闭（2026-11-24 实测）**：它把预测方向在 F3 定案拍就推进
  //             GHR，而 core_top 的 `i_chk_valid`/`i_restore_br_id` 恒 0 ⇒ 误预测后
  //             错误路径的插入位**没有任何回滚通路**，GHR 长期被污染：CoreMark i10
  //             实测带 tag 的表反而比 T0 基表更差（T1 232‰ / T3 206‰ vs T0 184‰）。
  //             关掉它（历史只在 E1 解析侧推进，`HIST_FIX` 仍会在恢复拍补插）后：
  //             T0 176‰、T1 151‰、T2 148‰（长表重新优于基表），条件方向误预测
  //             103,068 → 87,103，i10 2,744,549 → 2,667,545 拍（−2.8%）。
  //             恢复该特性（重开）的唯一前提：把 GHR 的检查点/回滚接上
  //             （rename 分配 `br_id` + core_top 搬 `i_chk_valid`），以及修掉
  //             "停顿拍重复索引同一个组"（见 bpu_top 的 F1 前进检测）。
  //             另注：单测 H9/H10 仍以 `GHR_SPEC=1` 的专用实例覆盖投机插入通路。
  //   TAGE_PC   ⛔ 已关闭（I-65）：读侧用 F1 预测 off、写侧用实测 pc[3:1]，uBTB
  //             miss 的组两者不是同一项 ⇒ 训练写回另一项、已学项被反复打回
  //             （详见下方 BPU_V2_TAGE_PC 的注释）。恢复前提=把读时 off 随快照带回。
  //   T0_ALWAYS ✅ 纯 rtl/bpu 内部
  //   TAGE_FULL ✅ 纯 rtl/bpu 内部（alt 表号/计数器由现有快照带回）
  //   RAS_SPEC  ✅ 只用现有端口（uBTB 新增的 RVC 位在本文件内）
  //   RAS_KEEP  ✅ 只用现有端口
  //   BTB_2SLOT ⚠ 接线已就位（core_top 把 `bpu_meta_t.btb_slot` 从 FTQ 快照搬到
  //             E1，1 行），但**实测开启后 i1 架构结果错误**：retired 361,500
  //             （正确 359,298）、UART 打印串被破坏，而 CoreMark 内部 CRC 仍自校验
  //             通过、fe_stream_check 无违规 ⇒ 问题在 FTB 双槽与 fetch_pipe 的
  //             截断契约（br_slots/br_mask/off 的取值口径），不在 BPU 端可修范围。
  //             因此默认 0（保持已交付行为），等 fetch_pipe 侧确认口径后再开。
  //             单元 TB（tb_openpif_bpu_v2 的 V8）用 BTB_2SLOT_EN=1 独立验证特性。
  // ---- I-65B：uBTB 逐项失效策略（三档 A/B）--------------------------------
  //   0 = OFF ：不失效（性能上界参考；长跑存在"幽灵项活锁"风险，只用于测量）
  //   1 = HARD：历史行为——把项写 valid=0（等于立刻丢零气泡预测，且 target/off
  //              一起清零，必须等下一次训练写重新建项）
  //   2 = SOFT（默认）：只把**预测侧使能**计数饱和减 1（2 bit/项），减到 0 时该项
  //              不再参与 F1 taken 预测，但表体的 valid/tag/target/off/btype/RVC
  //              与训练写路径统统不动；下一次训练写把 enable 复位为 2'b11。
  //   语义边界：软失效只改"这条预测还能不能用"，不改任何被预测的内容。
  localparam int BPU_UBTB_DEL_OFF  = 0;
  localparam int BPU_UBTB_DEL_HARD = 1;
  localparam int BPU_UBTB_DEL_SOFT = 2;

  // 总开关 `BPU_V2`（默认 1）：置 0 一次性回到已交付 RTL 行为，用于整核 A/B。
  localparam bit BPU_V2           = 1'b1;
  // I-65B：uBTB 失效档位（必须在 BPU_V2 声明之后，DC 要求符号已定义）。
  localparam int BPU_V2_UBTB_DEL_MODE = BPU_V2 ? BPU_UBTB_DEL_SOFT
                                               : BPU_UBTB_DEL_HARD;
  // 兼容/可读别名：默认档是否软失效
  localparam bit BPU_V2_UBTB_SOFT_DEL = (BPU_V2_UBTB_DEL_MODE == BPU_UBTB_DEL_SOFT);
  // S3（2026-11-30，exp/btb2slot）：uBTB 每块 2 槽的 **F1 选择策略**。
  //   1（默认）= 用每槽 2 位方向计数（dir>=2 才算"预测 taken"，两槽都成立时取
  //              off 较小者）；0 = 只按 off 最早选（dir 仍在学习，仅 A/B 用）。
  //   2 槽本身的几何/写策略由 `BPU_UBTB_SLOTS` 固定，不受本开关影响。
  localparam bit BPU_V2_UBTB2_DIR  = BPU_V2 && 1'b1;

  localparam bit BPU_V2_HIST_FIX   = BPU_V2 && 1'b1;
  localparam bit BPU_V2_GHR_SPEC   = BPU_V2 && 1'b0;
  // TAGE_PC（I-69：**读写同源**后重新可用）
  //   I-65 的根因不是"按指令索引"本身，而是读/写两侧的 off 不同源：
  //     * 读：idx/tag 混入 F1 的预测 off（uBTB 命中项存的 off，miss=快跳对/0）；
  //     * 写：混入分支实测 pc[3:1]。
  //   两者在 uBTB miss 的组上不是同一项 ⇒ 读冷项（永远 not-taken）、把读到的
  //   `prov_ctr/t0_ctr` 增量写进**另一项**，已学项被反复打回；再叠"F3 override ⇒
  //   删 uBTB 项 ⇒ 下次必然 miss"的环，同一分支每轮换项。实测 selftest_loop
  //   mispredict 140→13，但 CoreMark i10 净退 ⇒ 当时只能关掉。
  //   本版修法（I-69）：uBTB 项存实测 off（`i_wr_off`=pc[3:1]，命中时随 `o_off`
  //   送出）→ `bpu_blk_meta_t.off` → `bpu_meta_t.off`（core_top 搬一行）→
  //   `openpif_tage.i_upd_off`。训练写回与预测读用**同一个** off，读/写必为同一项。
  //   不变量由 bpu_top 的 SIM 断言锁住（A1/A2 元数据侧、A3 训练口），单测见
  //   tb_openpif_tage_pc_rw 与 tb_openpif_tage_rwcons。
  //   ★ 2026-11-25 实测（i1 = CoreMark ITERS=1，retired 317,966 不变）：
  //       TAGE_PC=0（交付态）            201,582 拍，cond_mispred 8,816
  //       TAGE_PC=1 + meta off（同源）   208,199 拍（+3.28%），10,409（+18.1%）
  //       TAGE_PC=1 + 实测 pc[3:1]（旧） 205,101 拍（+1.75%）， 9,367（+6.25%）
  //     ⇒ 默认置 0（not-achieved）。根因不是"读写不同源"（那已被本修法消除，断言
  //     A1/A2/A3 锁住），而是**off 本身不是每条指令的常量**：本 RTL 的 TAGE 读口
  //     是"每 16 B 块一次"，读键里的 off 只能是**该块当前预测 taken 的那条分支**的
  //     偏移：uBTB 未命中时是 0、命中项被训练改写后换成另一条分支的偏移（实测同一
  //     行同一块的 off 在 0↔7 之间抖动）。把它混进索引 = 给同一分支的项加了**随时间
  //     跳变**的键，学习被打散；"实测 pc[3:1]"（稳定键但读写不同源）反而比"同源但
  //     抖动"好 1.5%，两者都劣于不混 off。真正的 per-PC 索引需要每块多次读口/多槽
  //     uBTB（见 bpu.md §5.3 与 microbench G4：同块第二条 taken 拿不到 F1 预测）。
  //     保留本开关与整条 off 通路（uBTB 项 → F3 快照 → meta.off → i_upd_off）：
  //     - 默认 0 时逐拍等价（i1 201,582 与交付态逐值相同，retired/CRC 不变）；
  //     - 将来若做"每块多 taken 槽 + 每分支独立读口"，把 TAGE_PC_EN 置 1 即可复用。
  localparam bit BPU_V2_TAGE_PC    = BPU_V2 && 1'b0;
  localparam bit BPU_V2_T0_ALWAYS  = BPU_V2 && 1'b1;
  localparam bit BPU_V2_TAGE_FULL  = BPU_V2 && 1'b1;
  // PredTageAlt2：弱 provider 回落先咨询 alt（次长历史表）再回落 T0（openpif_tage）。
  localparam bit BPU_V2_TAGE_ALT2  = BPU_V2 && 1'b0;
  // ---- 编译期配置档（X-09-03 双轨）------------------------------------------
  //   OPENPIF_CFG_PERF   性能档（默认）——score 签核用；R1/R4/R3 只在这一档生效。
  //   OPENPIF_CFG_TIMING 0.4 ns 档——前端加深流水（F2Prefetch 轨）用；本文件的
  //                      性能类改动全部关闭，保证时序档的块级数值不受性能轨污染。
  //   两档互斥：同时定义 ⇒ 下面的 localparam 引用一个不存在的标识符 ⇒ 编译期报错
  //   （错误信息里的标识符名即"只能选一档"）。
  //   未定义任何一个 ⇒ **默认 PERF**（性能证据路径不需要额外开关）。
`ifdef OPENPIF_CFG_PERF
  `ifdef OPENPIF_CFG_TIMING
  // 两档互斥：引用一个不存在的标识符 ⇒ **编译期报错**（标识符名即错误原因）。
  localparam bit BPU_CFG_ERR_PICK_ONLY_ONE = OPENPIF_CFG_PERF_AND_TIMING_ARE_MUTUALLY_EXCLUSIVE;
  `endif
`endif
`ifdef OPENPIF_CFG_TIMING
  // I-640：TIMING 档不再"一律关性能特性"，改为"只关在该档 400 ps 下未验证/不可行的
  //   性能特性"。`BPU_V2_DELIVER_TAKEN`（R1/I-594 投递层）在 TIMING 下的 bpu 块
  //   400 ps DC 已验证（见 reports/experiment/i640-sq-bitmap-20261204.md §6.3），
  //   故此项在 TIMING 档打开（此前关掉，代价 +32,714 拍）。
  localparam bit BPU_CFG_PERF = 1'b1;
`else
  localparam bit BPU_CFG_PERF = 1'b1;
`endif

  // exp/bpu-taken2 A/B：uBTB 第二 taken 侧带开关（0 = 退化为单候选）。
  //   与 BPU_CFG_PERF 同构，便于块级 DC 双档对照。
  localparam bit BPU_CFG_TAKEN2 = 1'b1;   // A/B: 0=off（对照）; 1=on（默认投递）
  // I-P2A（2026-12-15，report coremark-branch-frontend P2）：uBTB 兄弟槽预填。
  //   训练写命中的是**新项**（空槽/替换槽）且携带有效兄弟槽（FTB 槽、与己 off
  //   不同）时，把兄弟槽的 target/off/btype 预填进同组另一侧的空闲槽，使块内第二条
  //   已训练 taken 在 F1 就有零气泡候选（同一写口、同拍；不碰 conf/dir/pend）。
  //   0 = 退化为交付态（A/B 对照；端口连线保留，只关掉消费侧 1b 块与选择器）。
  localparam bit BPU_V2_UBTB_PREFILL = 1'b1;   // A/B: 0=off（对照）; 1=on（默认投递）
  localparam bit BPU_V2_BTB_2SLOT  = BPU_V2 && 1'b1;   // 见上：待 fetch_pipe 口径
  // BPU_V2_DELIVER_TAKEN2（exp/bpu-taken2）：uBTB 每块第二条合格 taken 的侧带，
  //   送 `openpif_f1_pred_sel` 的 pred2_*，令 fetch_pipe 的 f3_pick 每组多看见一条
  //   taken（E2 纠错）。取指侧只当第二候选（F1 仍只投递最低合格块）；恒 0 时退化。
  localparam bit BPU_V2_DELIVER_TAKEN2 = BPU_V2 && BPU_CFG_TAKEN2;
  // R1 / I-594（2026-12-01，exp/deliver-fix）：**投递层单向**。
  //   现状：双槽都在、两条都是 cond、而 F1 没有可匹配的 off（uBTB/fastjump 均未命中，
  //   `f3_off_q` 退化成快跳对/0）时，`f3_slot_taken` 的 `cmp_off_eq` 判据把两个槽都
  //   判成 not-taken ⇒ F3 沉默 ⇒ **TAGE 的 taken 被丢弃**，只能等 E1 重定向。
  //   `conddir-probe-20261128.md` 实测：cond_dir 77,057 里 49.6%（38,251）属于"TAGE
  //   方向本来对、但分支级 pred_taken 判反"的**投递地板**；可修量 23,628 次。
  //   本开关：TAGE 判 taken 时按程序序落**最早的有效 FTB 槽**（槽只登记实际 taken 过
  //   的分支，其 off/target 可靠）。方向归 TAGE、落点归 FTB，两者不互相覆盖。
  //   0 = 逐位回到交付态（用于 A/B 与回退）；TIMING 档恒 0。
  localparam bit BPU_V2_DELIVER_TAKEN = BPU_V2 && BPU_CFG_PERF;
  localparam bit BPU_V2_RAS_SPEC   = BPU_V2 && 1'b1;
  localparam bit BPU_V2_RAS_KEEP   = BPU_V2 && 1'b1;

  // btype 编码（与 uop_t.btype / bpu.md §7 的分类一一对应）
  localparam logic [2:0] BPU_BTYPE_NONE = 3'd0;
  localparam logic [2:0] BPU_BTYPE_COND = 3'd1;  // BEQ/BNE/BLT(U)/BGE(U)/C.BEQZ/C.BNEZ
  localparam logic [2:0] BPU_BTYPE_JAL  = 3'd2;  // JAL / C.J
  localparam logic [2:0] BPU_BTYPE_JALR = 3'd3;  // JALR / C.JR
  localparam logic [2:0] BPU_BTYPE_RET  = 3'd4;  // 链接寄存器返回（RAS 弹出）

  // ---- uBTB（bpu.md §5.1）--------------------------------------------------
  // I-178（容量归因）：CoreMark i1 的 taken 分支足迹 = **443 个 distinct PC**，
  // 而 256 项表（4 bank × 64、idx=pc[11:6]）只有 256 个集合 ⇒ 别名 141 组、
  // F1 未预测 taken 占 26.1%（8,167/31,264）。故条目数做成参数（256/384/512 扫描）。
  // 几何：bank = pc[5:4]（4 bank 固定）；bank 内 idx = pc[6+IDX_W-1:6]；
  //       tag = pc[VA_W-1:6+IDX_W]。IDX_LSB 固定 6（16 B 块内偏移占 pc[3:0]）。
  //
  // S3（2026-11-30 结构换档，exp/btb2slot）：**每 16 B 块 2 槽**。
  //   依据 I-65B/I-69：1 槽时同块第二条 taken 的训练写会覆盖先写的那条，第二条 taken
  //   永远拿不到 F1 零气泡预测（命中率损失直接变成 F3 改道）。
  //   容量口径不变（仍是 512 个**分支项**）："块数 × 1 槽"→"块数/2 × 2 槽"，
  //   即 set 128→64、槽 1→2；bank 内数组数 1→2（每槽一个独立 1R1W 阵列，写一槽
  //   不连带重写另一槽 ⇒ 训练写仍是整项盲写，不需要读改写）。
  //   总位：4 bank × 64 set × 2 槽 × 73 bit = 37,376（原 4×128×72 = 36,864，+1.4%，
  //   来自 tag 26→27 位；条目数不变）。
  //   别名：set 数减半；实测 256→512 项扩容只值 −0.058%（ba8a9fe5c）⇒ 占用不是 i10
  //   的瓶颈，set 减半的风险由"每块 2 条 taken"补偿。
  localparam int BPU_UBTB_ENTRIES = 512;
  localparam int BPU_UBTB_BANKS   = 4;
  localparam int BPU_UBTB_SLOTS   = 2;                                  // 每块 2 槽（S3；S4=4 槽实验见 exp/btbtgt）
  localparam int BPU_UBTB_DEPTH   = BPU_UBTB_ENTRIES / BPU_UBTB_BANKS /
                                    BPU_UBTB_SLOTS;                     // 64 组/bank
  localparam int BPU_UBTB_IDX_LSB = 6;
  localparam int BPU_UBTB_IDX_W   = $clog2(BPU_UBTB_DEPTH);             // pc[11:6]
  localparam int BPU_UBTB_TAG_LSB = BPU_UBTB_IDX_LSB + BPU_UBTB_IDX_W;  // 12
  // ⚠ I-178（本轮定位，未修）：写侧 bank = pc[5:4]、读侧 bank = **块位置 A..D**，
  // 二者只在 64 B 对齐组相等；tag 又不含 pc[5:4] ⇒ 非对齐组会命中**同一 64 B 行
  // 邻块**的项（tag/idx 全同）⇒ 假命中 + 拿邻块目标改道。实验：把 pc[5:4] 并入 tag
  // 可消除假命中（CRC ok），但非对齐组命中全丢 ⇒ i1 +14%（269,351 vs 236,358）。
  // 正确修法是"读侧按 blk_pc[5:4] 选 bank"，见 I-178。
  localparam int BPU_UBTB_TAG_W   = VA_W - BPU_UBTB_TAG_LSB;            // pc[38:12]
  localparam int BPU_UBTB_CTR_W   = 2;
  localparam int BPU_UBTB_TGT_W   = VA_W - 1;                           // VA[38:1]
  localparam int BPU_UBTB_W       = 1 + BPU_UBTB_TAG_W + BPU_UBTB_TGT_W +
                                    2 + BPU_UBTB_CTR_W + 3;             // 73 bit

  // ---- uBTB 条目格式 v2（S3，2026-11-30；**只追加、不重排**）-----------------
  //   每 16 B 块最多 4 条 taken 分支（槽 0..3 = `BPU_UBTB_SLOTS`），每槽一个独立
  //   1R1W flop 阵列（写一槽不连带重写另一槽）。槽内存储字段（LSB→MSB）：
  //     off 3 | ctr 2 | btype 2 | target 38 | tag 27 | valid 1   （共 73 bit）
  //   其中 `ctr = {1'b1, rvc}`（沿用旧编码，ctr[0] 存链接指令是否 16 位）。
  //   每槽**另有 flop 侧状态**（不在阵列里）：
  //     dir 2 位（方向计数，>=2 判 taken）、conf 2 位（软失效信任度）、pend 1 位。
  //   ⇒ 条目结构同时表达「slot0/slot1 各自的 target + 各自的 taken/方向位」，
  //     即 S3′（`o_f3_dir` 每块 2 位）与任何后续索引改造的消费前提。
  localparam int BPU_UBTB_DIR_W    = 2;
  // S3′（PredArchHist）会把 `o_f3_dir` 从「每块 1 位」扩成「每块每槽 1 位」：
  //   宽度一次定在这里（4 块 × 4 槽 = 16），消费方用它声明端口，避免二次改宽
  //   （`ftq_id` 那类"只改一侧、另一侧漏搬"的事故）。
  localparam int BPU_UBTB_F3DIR_W  = BPU_FETCH_BLOCKS * BPU_UBTB_SLOTS;
  // 槽的对外视图（uBTB 观察口 o_slot_* 按本结构组织；字段顺序即声明顺序）
  typedef struct packed {
    logic              vld;    // 该槽 valid（阵列位）
    logic [2:0]        off;    // 块内半字号 pc[3:1]
    logic [VA_W-2:0]   tgt;    // VA[38:1]
    logic [1:0]        btype;  // uBTB 2 位编码（0=cond 1=jal 2=jalr 3=ret）
    logic              rvc;    // 链接指令是否 16 bit
    logic [1:0]        dir;    // 方向计数（>=2 判 taken）
  } bpu_ubtb_slot_t;

  // ---- FTB / BTB（bpu.md §5.2）--------------------------------------------
  localparam int BPU_FTB_ENTRIES = 4096;
  localparam int BPU_FTB_BANKS   = 4;
  localparam int BPU_FTB_SETS    = BPU_FTB_ENTRIES / BPU_FTB_BANKS / 2; // 512/组/bank
  localparam int BPU_FTB_WAYS    = 2;
  localparam int BPU_FTB_SLOTS   = 2;
  localparam int BPU_FTB_IDX_W   = $clog2(BPU_FTB_SETS);                // pc[14:6]
  localparam int BPU_FTB_TAG_W   = VA_W - 15;                           // pc[38:15]
  localparam int BPU_FTB_TGT_W   = VA_W - 1;                            // VA[38:1]
  localparam int BPU_FTB_SLOT_W  = 1 + 3 + BPU_FTB_TGT_W + 1 + 2;       // 45 bit
  localparam int BPU_FTB_W       = 1 + BPU_FTB_TAG_W +
                                    BPU_FTB_SLOTS * BPU_FTB_SLOT_W;      // 115 bit

  // ---- TAGE（bpu.md §2.2 / §5.3）------------------------------------------
  localparam int BPU_TAGE_TABLES = 4;                        // T1..T4（另有 T0 基表）
  localparam int BPU_TAGE_ENTRIES = 2048;
  localparam int BPU_TAGE_BANK_ENTRIES = BPU_TAGE_ENTRIES / BPU_FETCH_BLOCKS; // 512
  localparam int BPU_TAGE_IDX_W  = $clog2(BPU_TAGE_BANK_ENTRIES);           // 9
  localparam int BPU_TAGE_TAG_W  = 10;
  localparam int BPU_TAGE_CTR_W  = 3;
  localparam int BPU_TAGE_W      = BPU_TAGE_TAG_W + BPU_TAGE_CTR_W + 1;     // 14
  localparam int BPU_T0_ENTRIES  = 4096;
  localparam int BPU_T0_BANK_ENTRIES = BPU_T0_ENTRIES / BPU_FETCH_BLOCKS;   // 1024
  localparam int BPU_T0_IDX_W    = $clog2(BPU_T0_BANK_ENTRIES);             // 10
  localparam int BPU_T0_CTR_W    = 2;
  // T1..T4 的历史长度（唯一来源；`openpif_hist` 与 `verification/tb/unit/bpu/tb_openpif_hist` 都引用它）。
  //   T1 = 0：T1 退化成"带标签的 3 位双模"（索引只由 pc 决定，同一分支每次执行落到同一项，
  //   计数器可稳定收敛），作为 T0（2 位、无标签）之上的第一级稳定兜底；长历史只保留在
  //   T2..T4，由它们承担相关性预测。
  //   依据（CoreMark i10，2,098,051 基线上**单这一项**的 A/B）：cond_dir
  //   87,529 → 85,196（140‰→136‰）、拍数 2,098,051 → 2,085,896。与"弱项回落 T0"
  //   组合后：2,028,165 拍、cond_dir 77,283（124‰）、crcfinal 0xfcaf。
  //   改回 {8,16,32,64} 必须重跑该 A/B。
  localparam int BPU_TAGE_HIST [0:BPU_TAGE_TABLES-1] = '{0, 16, 32, 64};
  // provider/alt 表号：0 = T0，1..4 = T1..T4
  localparam logic [2:0] BPU_TBL_T0 = 3'd0;

  // ---- ITTAGE（bpu.md §5.4）-----------------------------------------------
  localparam int BPU_ITTAGE_TABLES = 4;
  localparam int BPU_ITTAGE_ENTRIES = 256;
  localparam int BPU_ITTAGE_DEPTH  = BPU_ITTAGE_ENTRIES /
                                     (BPU_ITTAGE_TABLES * BPU_FETCH_BLOCKS); // 16
  localparam int BPU_ITTAGE_IDX_W  = $clog2(BPU_ITTAGE_DEPTH);               // 4
  localparam int BPU_ITTAGE_TAG_W  = 8;
  localparam int BPU_ITTAGE_CTR_W  = 2;
  localparam int BPU_ITTAGE_TGT_W  = VA_W - 1;                              // VA[38:1]
  localparam int BPU_ITTAGE_W      = BPU_ITTAGE_TAG_W + BPU_ITTAGE_TGT_W +
                                     BPU_ITTAGE_CTR_W;                      // 48

  // ---- RAS / 快速跳转（bpu.md §5.5、§8）-----------------------------------
  localparam int BPU_RAS_ENTRIES = 32;
  localparam int BPU_RAS_PTR_W   = $clog2(BPU_RAS_ENTRIES + 1); // 6：可表示 0..32
  localparam int BPU_RAS_LOG     = 8;
  localparam int BPU_FJ_ENTRIES  = 64;   // 组内跳转对缓存（16 B 对齐，直接映射）
  localparam int BPU_FJ_IDX_W    = $clog2(BPU_FJ_ENTRIES);
  localparam int BPU_FJ_W        = 1 + VA_W + VA_W + 1; // vld + pc 组 + 目标 + slots

  // ---- FTB 槽（解码形态；位布局与 bpu_ftb_slot() 完全一致）------------------
  // 训练写要重建整项 115 bit（1R1W 无读改写），"保留另一个槽"只能靠预测快照把
  // 该槽带回 E1：`bpu_meta_t.btb_slot` 就是 F3 读出的两个槽。字段顺序（MSB→LSB）
  // 必须保持 vld|off|tgt|cond|btype，这样 `BPU_FTB_SLOT_W'(struct)` 与
  // `bpu_ftb_slot()` 的返回值逐位相同。
  typedef struct packed {
    logic             vld;
    logic [2:0]       off;                        // 块内半字号 pc[3:1]
    logic [VA_W-2:0]  tgt;                        // VA[38:1]
    logic             cond;
    logic [1:0]       btype;                      // uBTB 2 位编码
  } bpu_ftb_slot_t;                               // 45 b = BPU_FTB_SLOT_W

  // 训练元数据（随分支流水/SUQ 携带到 E1+1）：bpu.md §2.3 的 SUQ 字段 + TAGE 观测值。
  // 顶层 `i_e1_meta[i]` 由 issue/SUQ 侧提供；缺该通道时 tagged 表无法盲写更新。
  typedef struct packed {
    logic                              valid;
    // 快照归属：产生本快照的取指组的 64 B 组基址 pc[VA_W-1:6]。FTQ 的 meta 通道
    // 按 3 位 ftq_id 回读，而 ftq_id 会在组离开窗口后复用/或该组从未回填快照
    // （F1→F3 之间被改道）时读到上一任的快照。训练侧用它做归属校验：只有
    // `line == 分支 pc[VA_W-1:6]` 的快照才允许被采信（尤其是 btb_slot 这种
    // 会把**别的行**的槽搬进本项的结构性字段）。TAGE/ITTAGE 的软字段不强制。
    logic [VA_W-7:0]                   line;
    // I-69/IR-6：**预测时**的块内半字号 pc[3:1]。它是 F1 读 TAGE/T0 时真正进入索引
    // 与标签的那个 off（`i_f1_off` = uBTB 命中项存的 off，miss 时为快跳对 off 或 0），
    // 由预测侧随快照带回训练侧。`BPU_V2_TAGE_PC=1` 时训练写回**必须**用它（而不是
    // 实测 `pc[3:1]`）：否则读的是 A 项、写的是 B 项 ⇒ I-65 的"读冷项写别项"。
    // 接线：core_top 从 `bpu_grp_meta_t.blk[b].off` 搬一行（见 bpu_top IR-6）。
    logic [2:0]                        off;
    logic [2:0]                        provider;    // 0=T0，1..4=T1..T4
    logic [2:0]                        alt;
    logic [2:0]                        alloc_tbl;   // 分配目标表（0=不分配）
    logic [2:0]                        itbl;        // ITTAGE 命中表（0=miss）
    logic [2:0]                        prov_ctr;
    logic [2:0]                        alt_ctr;
    logic                              prov_u;
    logic [1:0]                        t0_ctr;
    logic [1:0]                        ittage_ctr;
    logic [BPU_TAGE_TABLES-1:0][9:0]   fold;
    logic [1:0]                        btb_way;
    logic                              btb_way_vld;
    // F3 命中的 FTB 两个槽（BTB_2SLOT 训练写用它保留未被本次训练覆盖的那一槽）。
    // 注意：core_top 目前逐字段搬运 bpu_grp_meta_t → bpu_meta_t，未搬本字段，
    // 故系统级需要 core_top 补两行（见 bpu_top 的接口请求说明）；缺省 0 时训练
    // 退化为"只写 slot0"，与已交付行为一致。
    bpu_ftb_slot_t [BPU_FTB_SLOTS-1:0] btb_slot;
    // 该分支是否为 16 位（RVC）：由 bpu_top 在 SUQ 入队时用 `i_e1_rvc` 填（与
    // core_top 的 `i_e1_rvc` 端口同源），core_top 不需要搬这一位。uBTB 训练写用它
    // 记录链接地址长度（预测侧 RAS push 的 pc+2 / pc+4）。
    logic                              rvc;
    logic                              pred_taken;
    logic [VA_W-2:0]                   pred_target;
  } bpu_meta_t;


  // 每块预测快照（I-25）：F3 定案时"产生这条预测"的表状态，只供训练。
  // 为什么必须由预测侧带回：16 个 1R1W tagged 阵列没有空闲读口（bpu.md §5.3 盲写），
  // 训练要写回**预测时**命中的那一项，就必须带回 provider/alt/ctr/u 与当时的 GHR
  // 折叠；E1 时刻的 fold 已被后续解析的分支改写，用它重算的索引/标签与预测时不同项。
  typedef struct packed {
    // I-69：本块在 F1 预测时用的块内半字号（= `f1_off_c[b]`，uBTB/快跳对命中值）。
    // TAGE/T0 的读键里就含它（`BPU_V2_TAGE_PC`），训练侧拿它重算同一项。
    logic [2:0] off;
    logic [2:0] provider;     // 0=T0，1..4=T1..T4
    logic [2:0] alt;          // 次长匹配表（0=无）
    logic [2:0] prov_ctr;     // provider 表项原计数器（盲写 ±1 的输入）
    logic [2:0] alt_ctr;      // alt 表项原计数器（u 位判定）
    logic       prov_u;       // provider 表项 u 位（决定是否分配）
    logic [1:0] t0_ctr;       // T0 基表 2 位计数器
    logic [2:0] itbl;         // ITTAGE 命中表（0=miss）
    logic [1:0] btb_way;      // BTB 命中路（训练写回同一路）
    logic       btb_way_vld;
    // 本块 FTB 读出的两个槽（BTB_2SLOT：训练写保留未被覆盖的那一槽）
    bpu_ftb_slot_t [BPU_FTB_SLOTS-1:0] btb_slot;
  } bpu_blk_meta_t;           // 23 b + 2×45 b

  // 一个 64 B 取指组的快照（FTQ meta 通道，META_W = $bits(bpu_grp_meta_t)）。
  // 按块存放而不是只存"预测 taken 的那条"：组内可以有多个条件分支，E1 训练样本
  // 按 pc[5:4] 取自己那一块，才能拿到与它自己那次 F3 判定同源的元数据。
  typedef struct packed {
    logic                                 valid;   // 该组在 F1 真的被 BPU 预测过
    logic [VA_W-7:0]                      line;    // 本组 64 B 组基址 pc[VA_W-1:6]（归属校验）
    logic [BPU_TAGE_TABLES-1:0][9:0]      fold;    // 预测时的 GHR 折叠（组共享）
    bpu_blk_meta_t [BPU_FETCH_BLOCKS-1:0] blk;     // 块 A..D
  } bpu_grp_meta_t;

  // FTB 槽/项打包（与 openpif_btb 的字段布局一致：slot1 在低 45 位、slot0 在其上、
  // 然后是 tag，最高位 valid）。字段内：btype[1:0] | cond | target[38:1] | off[2:0] | valid。
  function automatic logic [BPU_FTB_SLOT_W-1:0] bpu_ftb_slot(
      input logic               vld,
      input logic [2:0]         off,
      input logic [VA_W-2:0]    tgt,
      input logic               cond,
      input logic [1:0]         btype);
    logic [BPU_FTB_SLOT_W-1:0] s;
    s = '0;
    s[1:0]                     = btype;
    s[2]                       = cond;
    s[3+:VA_W-1]               = tgt;
    s[3+(VA_W-1)+:3]           = off;
    s[BPU_FTB_SLOT_W-1]        = vld;
    return s;
  endfunction

  function automatic logic [BPU_FTB_W-1:0] bpu_ftb_entry(
      input logic [BPU_FTB_TAG_W-1:0]  tag,
      input logic [BPU_FTB_SLOT_W-1:0] slot0,
      input logic [BPU_FTB_SLOT_W-1:0] slot1);
    logic [BPU_FTB_W-1:0] e;
    e = '0;
    e[0+:BPU_FTB_SLOT_W]                = slot1;
    e[BPU_FTB_SLOT_W+:BPU_FTB_SLOT_W]   = slot0;
    e[2*BPU_FTB_SLOT_W+:BPU_FTB_TAG_W]  = tag;
    e[BPU_FTB_W-1]                      = 1'b1;
    return e;
  endfunction

  // ---- 散列 ----------------------------------------------------------------
  // GHR 折叠：把 ghr[len-1:0] 逐 10 位异或折叠到 10 位。
  function automatic logic [9:0] bpu_fold10(input logic [BPU_GHR_BITS-1:0] ghr,
                                            input int unsigned len);
    logic [9:0] acc;
    acc = 10'd0;
    for (int i = 0; i < BPU_GHR_BITS; i++) begin
      if (i < len) begin
        acc[i % 10] = acc[i % 10] ^ ghr[i];
      end
    end
    return acc;
  endfunction

  // 56 位间接历史的折叠（ITTAGE 用）：逐 8 位异或折叠到 8 位。
  function automatic logic [7:0] bpu_fold8_ih(input logic [BPU_IH_BITS-1:0] ih,
                                              input int unsigned len);
    logic [7:0] acc;
    acc = 8'd0;
    for (int i = 0; i < BPU_IH_BITS; i++) begin
      if (i < len) begin
        acc[i % 8] = acc[i % 8] ^ ih[i];
      end
    end
    return acc;
  endfunction

  // TAGE 索引：bank 内 pc 索引与历史折叠异或（bpu.md §2.2）。
  function automatic logic [BPU_TAGE_IDX_W-1:0] bpu_tage_idx(
      input logic [BPU_TAGE_IDX_W-1:0] bank_idx,
      input logic [9:0]                fold);
    return bank_idx ^ fold[BPU_TAGE_IDX_W-1:0] ^ {BPU_TAGE_IDX_W{fold[9]}};
  endfunction

  // TAGE 标签：pc[38:12] 折成 10 位后再与历史折叠交叉散列，与索引不共用切片。
  function automatic logic [BPU_TAGE_TAG_W-1:0] bpu_tage_tag(
      input logic [VA_W-1:12] pc_hi,
      input logic [9:0]       fold);
    logic [9:0] f;
    f = 10'd0;
    for (int i = 0; i < (VA_W - 12); i++) begin
      f[i % 10] = f[i % 10] ^ pc_hi[i];
    end
    return f ^ {fold[4:0], fold[9:5]};
  endfunction

  // ---- per-PC（PredTagePC）索引/标签 ---------------------------------------
  // 块内偏移 off = 分支半字号 pc[3:1]。预测侧取 uBTB/快跳对给出的预测偏移
  // （miss 时 0，退化为块索引）；训练侧取实测 pc[3:1]。与块索引异或后，同一 16 B
  // 块里不同半字的分支落到不同项，消除 RVC 密集块的块内别名（模型 PredTagePC
  // 的 RTL 映射：容量不变，只换散列键）。
  function automatic logic [BPU_TAGE_IDX_W-1:0] bpu_tage_idx_pc(
      input logic [BPU_TAGE_IDX_W-1:0] bank_idx,
      input logic [9:0]                fold,
      input logic [2:0]                off,
      input logic                      per_pc);
    logic [BPU_TAGE_IDX_W-1:0] i;
    i = bpu_tage_idx(bank_idx, fold);
    if (per_pc) i = i ^ BPU_TAGE_IDX_W'(off);
    return i;
  endfunction

  function automatic logic [BPU_TAGE_TAG_W-1:0] bpu_tage_tag_pc(
      input logic [VA_W-1:12] pc_hi,
      input logic [9:0]       fold,
      input logic [2:0]       off,
      input logic             per_pc);
    logic [BPU_TAGE_TAG_W-1:0] t;
    t = bpu_tage_tag(pc_hi, fold);
    if (per_pc) t = t ^ BPU_TAGE_TAG_W'(off);
    return t;
  endfunction

  // T0：块内索引 pc[13:4]（1024 项/bank，本身已含块号 pc[5:4]）再混入半字号。
  function automatic logic [BPU_T0_IDX_W-1:0] bpu_t0_idx_pc(
      input logic [VA_W-1:0] pc,
      input logic [2:0]      off,
      input logic            per_pc);
    logic [BPU_T0_IDX_W-1:0] i;
    i = pc[13:4];
    if (per_pc) i = i ^ BPU_T0_IDX_W'(off);
    return i;
  endfunction


  // ITTAGE 索引：bank 内 pc 索引与 ih 折叠异或。
  function automatic logic [BPU_ITTAGE_IDX_W-1:0] bpu_ittage_idx(
      input logic [BPU_ITTAGE_IDX_W-1:0] bank_idx,
      input logic [7:0]                  fold);
    return bank_idx ^ fold[BPU_ITTAGE_IDX_W-1:0] ^ fold[7:BPU_ITTAGE_IDX_W];
  endfunction

  // ITTAGE 标签：pc[38:12] 折 8 位后与 ih 折叠交叉散列。
  //   I-174：表项**没有 valid 位**（bpu.md §5.4 的复位/IBP_INV 语义是"整项清 0"），
  //   因此散列值本身必须**永远非 0**，否则清零项会被 tag==0 的地址"命中"，
  //   读出的 target 是 0 ⇒ F3 把取指改道到地址 0（CoreMark 实测每 ~2.5k 拍一次，
  //   镜像首地址 0x8000_0000 + ih=0 时旧散列恰为 0）。这里把 bit0 钉成常数 1，
  //   原 bit0 的熵折进 bit1（多一个 2 输入异或，比 `(h==0)?1:h` 的比较/选择便宜
  //   且不增加树深），400 ps 的 F1 tag 路径影响可忽略；代价是标签熵 256→128。
  function automatic logic [BPU_ITTAGE_TAG_W-1:0] bpu_ittage_tag(
      input logic [VA_W-1:12] pc_hi,
      input logic [7:0]       fold);
    logic [7:0] f;
    logic [7:0] h;
    f = 8'd0;
    for (int i = 0; i < (VA_W - 12); i++) begin
      f[i % 8] = f[i % 8] ^ pc_hi[i];
    end
    h = f ^ {fold[2:0], fold[7:3]};
    // bit0 恒 1（清零项永不可命中）；原 bit0 的熵折进 bit1，不留未用位。
    return {h[7:1] ^ {6'd0, h[0]}, 1'b1};
  endfunction

  // 16 B 块内第一条 taken 槽的方向判定阈值：TAGE 3 位 ctr ≥ 4 判 taken。
  function automatic logic bpu_tage_taken(input logic [BPU_TAGE_CTR_W-1:0] ctr);
    return (ctr >= 3'd4);
  endfunction

  // T0 2 位弱 taken 计数器：≥ 2 判 taken。
  function automatic logic bpu_t0_taken(input logic [BPU_T0_CTR_W-1:0] ctr);
    return (ctr >= 2'd2);
  endfunction

endpackage

`endif  // OPENPIF_BPU_PKG_SV
