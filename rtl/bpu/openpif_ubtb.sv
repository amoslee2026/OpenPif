// openpif_ubtb.sv — uBTB 零气泡快预测表（4 bank × 64 组 × 4 槽 × 73 bit，flop 阵列）
//
// 职责
//   F1 当拍由 pc 索引四块各自 bank（bank = pc[5:4]，bank 内组索引 pc[11:6]，
//   tag pc[38:12]），同拍给出该 16 B 块内**本拍应当 taken** 的那条分支的
//   目标/类型/槽号，用于 F1 末零气泡改道。只登记 taken 分支（bpu.md §5.1）：
//   not-taken 分支不占槽，只更新方向计数。
//
// S3（2026-11-30，exp/btb2slot）：**每块 2 槽**
//   旧结构每块只有 1 个槽：同块两条 taken 分支的训练写互相覆盖（后写赢），
//   于是"第二条 taken"永远拿不到 F1 零气泡预测（I-65B / I-69 实测归因）。
//   现在每块 2 槽 —— 两个**互相独立**的 1R1W 阵列（写一槽不连带重写另一槽，
//   所以训练写仍是整项盲写，不需要读改写），每槽一条 taken 分支；
//   容量口径不变：仍是 512 个分支项（4 bank × 64 组 × 2 槽）。
//
// S4（2026-12-09，exp/btbtgt）：**每块 4 槽**（2 槽 → 4 槽扩容）。
//   +fe_probe 取证（btbtgt-fe 基线）：目标类误预测 A 类 30,075 事件 / 261,061 uop，
//   其中 same_off 28,395（表项 off 与实际 taken off 相同、目标却陈旧）且 A2_cold=0
//   ——全部是**已训练项被同块其它 taken 挤掉**（fn_pick 替换），而非未训练；另有
//   taken_without_f1_pred=39,790（14.6% taken 无 F1 预测，I-178 别名/容量）。
//   I-178：443 个 distinct taken PC 只分到 256 个集合（4 bank × 64）⇒ 别名互踩；
//   槽 2→4 后每块可容 4 条 taken，块级挤占大幅缓解（总项 512→1024，条目几何 73 bit 不变，
//   面积 +12.5% flop/阵列，读路径不变 —— 只多 2 个并行 1R1W 阵列与槽选择 mux）。
//   几何仍 64 组/bank（DEPTH 不变），槽选择规则见下（off 较小优先，取前 2 个候选的
//   最小地址者 —— 与 2 槽版逐位同义，见 openpif_ubtb_arr.svh 命中段）。
//
//   F1 的选择规则（`DIR_SEL=1`，默认）：
//     候选 = valid && tag 相等 && conf != 0 && dir >= 2（该项"预测 taken"）
//     两个候选都成立 ⇒ 取 **off 较小**（程序序更早）的那条；
//     较早的那条 dir < 2（预测 not-taken）⇒ 放过去，预测后面那条。
//     这正是旧结构拿不到预测的"同块第二条 taken"场景：旧表要么整项被覆盖，
//     要么只能按"最后训练的那条"预测，把 not-taken 的早分支当成 taken 改道。
//     4 槽下语义不变：对合格槽按 off 升序取最小者（见 arr.svh 的 b_pick 选择）。
//   `DIR_SEL=0`：退回"只按 off 最早"选择（A/B 用；dir 仍在学习但不参与选择）。
//
//   dir（2 位饱和计数 0..3，>= 2 判 taken）由 E1+1 的**每条**已解析条件分支推进：
//   taken +1 / not-taken −1；新分配的槽置 2（弱 taken，它刚被观察到 taken）。
//   这使 uBTB 在 F1 自带方向信息 —— 旧实现 F1 只判"命中即 taken"，方向错只能等
//   F3 的逐项失效（conf）兜底，而那个机制会把还需要的项一起打掉。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）。表体无复位；
//   `i_inval`（mcor.L0BTB_INV）以 64 拍扫掠清 valid（每拍每 bank 两个槽各一项）。
//
// 关键不变量
//   I-1 读延迟 0（flop 阵列）：`o_hit/o_target` 与 `i_f1_pc` 同拍成立。
//   I-2 写是**盲写**：taken 解析后整项写入（不读改写）；另一槽的数据由独立阵列保存。
//   I-3 同拍两条训练写落在**同 bank 同组同槽**时 lane0 优先（lane1 本拍丢弃，
//       下次解析再写）；不同组/不同槽可同拍写（写地址按槽独立）。
//   I-4 `i_l0btb_en=0` 时 `o_hit` 全 0（F1 快预测关闭，bpu.md §10）。
//   I-5 写旁路：本拍训练写与同 bank/组读**同址且 tag 命中**时，输出直接用该写项
//       （bpu.md §5.1「F1 读到同址用写旁路前递」）。实现位置在**输出级**：选择只用
//       请求寄存器位选 + 读侧 tag 比较，载荷直取请求寄存器 —— 写侧决策锥不进读比较。
//       优先级 = off 较小者（与 fn_pick 一致）；极窄例外（同拍覆盖掉另一条 off 更大
//       的**唯一**候选）当拍仍预测旧项，下一拍起与基线一致。
//   I-6 逐项**软失效**（I-65B）：`i_del_valid[b]` + `i_del_off[b]` 精确定位该组的
//       某一槽，只把它的信任度 `conf` 饱和减 1；`conf==0` 时该项仍保留
//       valid/tag/target（下次训练原地复活），但不再参与 F1 taken 预测。
//       硬失效档（JAL/JALR/RET）整槽写 valid=0。
//   I-7 槽归属（`d_off_q/d_vld_q`）：写侧唯一可用的"另一槽是谁"信息来源（读口被 F1
//       占用），与表体同地址同数据更新，用于挑选"同 off 重写 / 空槽 / 替换 off 较大者"。
//   I-8 同组两条 taken 的 off 在表里保证互不相同（写侧按 off 匹配后再分配）。
//   I-9 训练写/硬失效**零延迟**（与打拍前相同：请求当拍决策、当沿落表/镜像）；
//       conf/dir/pend 写口寄存一拍（唯一流水级）。读延迟仍 0（I-1 不变），读路径不含
//       写侧组合锥。实证：0.4 ns 实编译 freeze 树最差链 `u_suq/out1_q → f2_off_q`
//       0.39 ns / 39 级，主体是旧的同拍旁路 cone。
//
// @spec-ref spec/design/microarch/bpu.md §5.1（几何、写策略、别名）、§10（L0BTB_INV）
// @spec-ref spec/design/microarch/bpu.md §2.3（37,376 bit / 73 bit 项）
// @agent-caution 不要把某一槽改成 SRAM 宏：F1 的零气泡路径会多 1 拍，
//   必须同步 bpu.md §4 的时序表与 MISPREDICT_PENALTY 论证。

module openpif_ubtb
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
(
    input  logic                                  clk_i,
    input  logic                                  rst_n,

    // ---- 使能（mhcr.L0BTB，电平）-----------------------------------------
    input  logic                                  i_l0btb_en,

    // ---- F1 四块并行读（组合）--------------------------------------------
    input  logic [BPU_FETCH_BLOCKS-1:0]           i_f1_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_IDX_W-1:0] i_rd_idx,   // pc[6+IDX_W-1:6]
    input  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_TAG_W-1:0] i_rd_tag,   // pc[VA_W-1:6+IDX_W]
    // I-178：F1 组基址的 pc[5:4]。写侧 bank = pc[5:4]，读侧必须用同一个口径；
    //   blk_pc[b] = f1_pc + 16*b ⇒ blk_pc[b][5:4] = (i_rd_base + b) & 3，
    //   故组内"位置 b"与"bank"差一个 i_rd_base 的循环移位（见下方读侧）。
    input  logic [1:0]                            i_rd_base,
    output logic [BPU_FETCH_BLOCKS-1:0]           o_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] o_target,      // VA[38:1]
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]      o_btype,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]      o_ctr,          // 选中槽的 dir（观测用）
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]      o_off,
    // 链接指令是否为 16 位（RVC）：只供 candidate B 的预测侧 RAS push 计算
    // 链接地址（pc+2 / pc+4）。ctr 的 2 位只作为 F1 观测（见 @spec-invariant），
    // 这里复用 ctr[0] 存 RVC、ctr[1] 固定 1，项宽仍是 73 bit。
    output logic [BPU_FETCH_BLOCKS-1:0]           o_rvc,

    // ---- E1+1 训练写（2 槽，仅 taken 分支）--------------------------------
    input  logic [1:0]                            i_wr_valid,
    input  logic [1:0][VA_W-1:0]                  i_wr_pc,
    input  logic [1:0][VA_W-2:0]                  i_wr_target,
    input  logic [1:0][1:0]                       i_wr_btype,
    input  logic [1:0][2:0]                       i_wr_off,
    input  logic [1:0]                           i_wr_rvc,
    // I-P2A（`BPU_V2_UBTB_PREFILL`，2026-12-15）：同块**兄弟槽**预填源（每 lane 一组，
    //   来自训练快照 `bpu_meta_t.btb_slot` 中"未被本条分支占据"的那个槽）。
    //   仅在该 lane 的训练写命中空槽/替换槽时消费：把兄弟槽写进同组另一侧的空闲槽
    //   （`BPU_UBTB_SLOTS==2` 时就是相对槽），使"块内第二条已训练 taken"也在 F1
    //   有零气泡预测（报告 P2 的 (a) 方案：FTB-slot target prefill，同写口、同拍）。
    //   prefill_valid=0 或 prefill_off==本 lane off 时无效。
    input  logic [1:0]                            i_wr_pf_valid,
    input  logic [1:0][VA_W-1:0]                  i_wr_pf_pc,
    input  logic [1:0][VA_W-2:0]                  i_wr_pf_target,
    input  logic [1:0][1:0]                      i_wr_pf_btype,
    input  logic [1:0][2:0]                       i_wr_pf_off,

    // ---- 方向更新（每条已解析的条件分支，含 not-taken）--------------------
    input  logic [1:0]                            i_dir_valid,
    input  logic [1:0]                            i_dir_taken,

    // ---- 逐项删除（F3 override 定案拍，bpu.md §5.1）------------------------
    // i_del_pc[b]/i_del_off[b] 精确指向块 b 里**当初被 F1 预测**的那条分支；
    // 驱动方只在「该块在 F1 确实命中本表且 F3 定案与该命中不一致」时置位。
    input  logic [BPU_FETCH_BLOCKS-1:0]           i_del_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_del_pc,
    input  logic [BPU_FETCH_BLOCKS-1:0][2:0]      i_del_off,
    // 该拍失效请求走"软"（只关预测使能）还是"硬"（整槽清零）：条件分支软、
    // 无条件/间接分支硬（后者的 uBTB 项就是控制流本身，关掉会活锁）。
    input  logic [BPU_FETCH_BLOCKS-1:0]           i_del_soft,

    // ---- L0BTB_INV（mcor.L0BTB_INV，单拍脉冲）-----------------------------
    input  logic                                  i_inval,
    output logic                                  o_busy,

    // ---- 条目格式 v2 观察口（S3′ 消费；当前不参与本模块任何决策）-----------
    //   o_slot_hit[s]   : 该槽在 F1 地址上 valid+tag 命中
    //   o_slot_taken[s] : 该槽的方向计数判 taken（dir >= 2，不受使能/conf 门控）
    //   o_slot_dir[s]   : 该槽方向计数原值（0..3）
    //   o_slot_off[s]   : 该槽块内半字号（未命中时是脏数据，消费方用 hit 门控）
    output logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0]      o_slot_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0]      o_slot_taken,
    output logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0][2:0]  o_slot_off,
    output logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0][1:0]  o_slot_dir,
//   BPU_V2_DELIVER_TAKEN2：本块 valid+tag 命中槽中 **off 最小** 者（与 o_off
//   选中的同一条；无命中槽时恒 0）。消费方（bpu_top_pred）据此拼出
//   `o_f1_taken2/off2/target2`。
//   （与 2 槽版 b_slot2 的 of[1] 语义逐位相同：两槽取 off 较小者。）
    output logic [BPU_FETCH_BLOCKS-1:0]               o_slot2_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]         o_slot2_off,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]    o_slot2_target
);
  // I-65B：逐项失效策略（0=off / 1=hard / 2=soft），由 bpu_top 传
  // `BPU_V2_UBTB_DEL_MODE`。默认 2=soft。
  parameter int  DEL_MODE = 2;
  // S3：F1 选择是否使用每槽方向计数（0 = 只按 off 最早，A/B 用）
  parameter bit  DIR_SEL  = 1'b1;
  localparam bit SOFT_DEL = (DEL_MODE == 2);
  localparam bit HARD_DEL = (DEL_MODE == 1);

  localparam int NB = BPU_FETCH_BLOCKS;   // 4
  localparam int NS = BPU_UBTB_SLOTS;     // 2
  localparam int EW = BPU_UBTB_W;         // 73
  localparam int DW = BPU_UBTB_DEPTH;     // 64

  // 项字段位置（LSB 起）：off | ctr | btype | target | tag | valid(MSB)
  localparam int OFF_LSB   = 0;
  localparam int CTR_LSB   = OFF_LSB + 3;
  localparam int BTYPE_LSB = CTR_LSB + 2;
  localparam int TGT_LSB   = BTYPE_LSB + 2;
  localparam int TAG_LSB   = TGT_LSB + (VA_W - 1);
  localparam int VLD_LSB   = EW - 1;

  // ---------------------------------------------------------------------------
  // ③ 写侧去锥（2026-12-03 2.5 GHz）：**训练写零延迟 + 输出级同拍旁路**
  //
  //   0.4 ns 块级实编译（freeze 树，EFFORT=full/VT=1/DC_MC=8/flop 视图）：
  //   WNS −0.06 ns、arrival 0.39、39 级，top-20 全是
  //   `u_suq/out{0,1}_q → uBTB → f2_off/f2_rvc/ubtb_hit_f2/dbg_ubtb`。链的主体是
  //   I-5 同拍旁路把**写侧整条决策锥**串进读比较：
  //     [请求 → 镜像读(6 级) → fn_pick → 写仲裁] → 旁路 mux(73 bit) → tag 比较 → o_hit
  //
  //   实测（同一台机、同 ELF 集）证明两件事，决定了本次改法：
  //     * 只把训练写**寄存一拍**（I-623 ③ 路线）：coremark **+12.1%**（318912→357449），
  //       与「只关同拍旁路」的变体**同数** ⇒ 代价全在"F1 同拍看不到本拍训练写"；
  //     * 因此**不能动训练延迟、也不能关旁路**，只能把旁路的选择锥搬走。
  //
  //   本实现：
  //     1) 表体/镜像保持**零延迟**（请求当拍决策、当沿落表）；
  //     2) I-5 同拍旁路移到**输出级**（`ubtb_arr.svh`）：触发 = 请求与本拍读同
  //        (bank, 组) 且 tag 命中；选择只来自请求寄存器的位选（`wr_bank/wr_set`）
  //        + 读侧 tag 比较（≈4 级）；载荷直接取 `i_wr_target/off/btype/rvc`（零锥）；
  //        优先级按 off 较小者（与 fn_pick 的"程序序更早者"同一结论）；
  //     3) conf/dir/pend 写口**寄存一拍**（唯一的一级流水）：这三个量只决定"该项是否
  //        还可预测"，活项（conf=3、dir>=2）的值本来就不变 ⇒ 预测侧无可观察差异；
  //        同时把 `请求 → 镜像读 → fn_pick → 软状态写译码`（实测 0.33 族）摘下去。
  //
  //   @spec-ref spec/design/microarch/bpu.md §5.1（写策略/旁路）、§4（时序表）
  //   @agent-caution 读路径（阵列 → tag 比较 → 槽选择 → o_*）是 F1 零气泡的全部预算：
  //     (a) 禁止把写侧镜像读/fn_pick/写仲裁重新组合进读比较（那正是 0.39 的来源）；
  //     (b) 输出级旁路**只允许**用请求寄存器的位选 + 读侧 tag 比较做选择；
  //     (c) 任何把训练写推迟一拍的改动都会吃掉 coremark ~12%（实测），必须同步
  //         报告；若将来要加深，只能改成 bpu.md §5.1 的"同拍旁路 + 一拍延迟训练"
  //         组合并重测 全量例。

  // 逻辑分段（纯结构切片；`include 原位展开，模块/端口/层次不变）。
  `include "rtl/bpu/openpif_ubtb_wr.svh"
  `include "rtl/bpu/openpif_ubtb_arr.svh"

endmodule
