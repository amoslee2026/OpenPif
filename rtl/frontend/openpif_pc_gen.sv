// openpif_pc_gen.sv — 前端 PC 生成（6 源选择 + 取指组边界）
//
// 职责
//   为 F1 选择本拍取指 PC，并给出该取指组的边界信息：
//     源 0  trap_redirect（W1 trap/mret/sret/调试）           —— 最高优先级
//     源 1  fe_redirect（E1 mispredict，含 `br_id`/目标路预测） —— 次高
//     源 1b F3 精预测改道（`f3_redirect_*`，组内 taken 分支与 F1 不同）—— 第三
//           只有 trap/E1 重定向/挂起重发都不在时才生效；它不 flush ibuf
//           （fetch_pipe 只作废 F2 的年轻组），PC 选择语义与 fe_redirect 相同
//     源 2  loop buffer 命中（`loop_hit_i`）：下一取指 PC 取 8 uop 读窗口末尾的
//           后继 PC（`loop_next_pc_i`）——窗口内是顺序流，回边由窗口末项的后继
//           PC 直接闭环，因此 loop 模式下不再使用 64 B 组对齐的 +64 规则
//     源 3  BPU 预测 taken（F1 uBTB 快预测，目标来自 `bpu_pred_target_i`）
//     源 4  顺序 +64 B（组末 PC 对齐到下一个 64 B 边界）
//     源 5  保持（`advance_i=0` 的背压拍）
//   另外向 FTQ 申请 `ftq_id`（每拍最多一个新取指组）：id 由 `ftq_alloc_id_i`
//   （`openpif_ftq.alloc_id_o`）给出，本模块不再自增；重定向拍由 FTQ 的
//   `kill_from` 重新分配，因此重定向后的 id 与 FTQ 窗口天然对齐。
//   FTQ 无 id（窗口满）时拉高 `f1_hold_o`，本组留在 F1 重试，绝不带错 id 下传。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放（本模块只做同步释放后的使用）。
//   复位后 PC = `boot_pc_i`（core_top 的引脚输入，未接时顶层用 `BOOT_PC_DFLT`
//   回落为 `RESET_VEC`）、`ftq_id = 0`。
//
// 关键不变量
//   - `boot_pc_i[0]` 必须为 0（指令 2 B 对齐；core_top 在 SIM 下断言）。
//   - `f1_valid_o` 只由 flush 决定，不依赖下游 ready（valid 不得依赖 ready）。
//   - 重定向/flush 优先于 valid 更新：重定向拍 F1 立即选新目标（frontend.md §8）。
//   - 重定向当拍**不采旧组的** BPU 预测，但采信**目标组自身**的预测（I-201）：
//     `f1_pc_o` 在重定向拍等于目标 PC，BPU 的 F1 索引也按它（core_top 的
//     `bpu_f1_line_pc` = fe_f1_pc），所以组归属判据一律锚在 `f1_pc_o` 上。
//     旧写法丢弃目标组的预测 ⇒ 每个重定向目标组里的 taken 分支都要多付一次
//     E1 mispredict，3 指令紧循环（未对齐循环头 + 回边自指）永远收敛不了。
//   - 重定向当拍不认 loop 命中（`f1_loop_hit_o` 被 `~any_redirect` 门控）：
//     命中与否取决于旧 PC，重定向必须先赢，否则会把旧体的条目当新目标送出。
//   - `f1_bytes_valid_o` = 本组从起始 PC 到 64 B 行末的字节数（1..64）。
//   - `bpu_pred_pc_i` 是**分支 PC**（由 BPU 块号 + `o_f1_off` 还原），不是组基址；
//     只有它落在本组同一 64 B 行、且不早于本组起始 PC 时才改道。分支已在本组
//     起始 PC 之前（重定向落在行中部、uBTB 仍命中行首块）时一律按"无预测"处理，
//     否则会把 PC 拉回已经走过的地址（I-17）。
//   - 行尾分支的可取性按 `bpu_pred_rvc_i` 精确判断（I-201）：4 B 分支必须整条
//     落在本 64 B 行内（起始偏移 ≤60），2 B 分支只要起点 ≤63 就整条在行内
//     （行尾偏移 61..63 也成立）。此前"一律按 4 B 保守"会让 `.text` 末尾的
//     `c.j .` 自环（偏移 62）不被改道，PC 走到 +64 的空洞（不是指令边界），
//     中断的 arch next-PC（`empty_pc_i`）随之记成那个地址 ⇒ mepc 越界。
//
// @spec-ref spec/design/microarch/frontend.md §8（FSM 与重定向时序）
// @spec-ref spec/design/microarch/frontend.md §9（F1 组合工作/寄存器边界）
// @spec-ref spec/design/microarch/interface.md §1（valid/ready 与 flush 语义）
// @spec-invariant `loop_hit_i` 优先于 BPU：命中 loop buffer 时不再采 BPU 目标
//   （frontend.md §6"pcgen 中 loop 选择优先级高于 BPU 预测"）。
// @spec-invariant fence.i 只清状态不改 PC（幂等重取），**但不得吞掉同拍重定向**：
//   trap/E1 解析的重定向是单拍脉冲，与 fence.i 的 1 拍 flush 同拍时必须胜出
//   （F1 保持有效、目标组当拍进 F2），否则目标永久丢失（m1_fencei_single 实测
//   `jr` 的 E1 重定向被 fence.i flush 吞掉后核挂死）。
// @agent-caution `bpu_pred_*` 的**索引口径**必须与 `f1_pc_o` 同源（core_top 用
//   fe_f1_pc 对齐后送 BPU）。若改成"按 pc_q 索引"，重定向拍采信的就会是旧组的
//   预测（错误路径目标）——I-201 的这一步依赖两者同源。
module openpif_pc_gen
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                clk_i,
    input  logic                rst_n_i,
    // ---- 复位向量（引脚 rvba；core_top 的 boot_pc_i）------------------------
    // 复位释放后 F1 从这里开始取指（system.md §12：复位 PC = {rvba,1'b0}）。
    // 静态 strap：异步复位直接采样，必须在 rst_n 有效期间稳定。
    input  logic [VA_W-1:0]     boot_pc_i,

    // ---- 重定向（trap > E1）-----------------------------------------------
    input  logic                fe_redirect_valid_i,
    input  logic [VA_W-1:0]     fe_redirect_pc_i,
    input  logic [2:0]          fe_redirect_way_i,
    input  logic                trap_redirect_valid_i,
    input  logic [VA_W-1:0]     trap_redirect_pc_i,
    input  logic                fe_fence_i_flush_i,
    // ---- F3 精预测改道（优先级低于 trap 与 E1 重定向）----------------------
    // 组内 taken 分支与 F1 结论不同：目标来自 F3 定案（fetch_pipe 产生）。
    // 与 E1 重定向的区别：它不 flush ibuf，只作废 F2 里的年轻组（fetch_pipe
    // 自己处理），所以 PC 选择语义与 fe_redirect 相同，只是优先级最低。
    input  logic                f3_redirect_valid_i,
    input  logic [VA_W-1:0]     f3_redirect_pc_i,

    // ---- loop buffer -------------------------------------------------------
    // 命中拍由 loop buffer 供数（8 uop/窗口），下一取指 PC = 窗口末项的后继 PC；
    // 窗口末项的后继 PC 在填充时已写成回边目标，故回边与体内推进共用这一条线。
    input  logic                loop_hit_i,
    input  logic [VA_W-1:0]     loop_next_pc_i,

    // ---- BPU 预测（与 `f1_pc_o` 同拍，F1 快预测）---------------------------
    input  logic                bpu_pred_valid_i,
    input  logic                bpu_pred_taken_i,
    input  logic [VA_W-1:0]     bpu_pred_pc_i,
    input  logic [VA_W-1:0]     bpu_pred_target_i,
    // I-201：预测分支自身是 16 bit（RVC）。决定行尾偏移 61..63 的分支能否被采信
    // （2 B 分支整条在本行内；4 B 分支跨行，要等下一行 stitch，不能在此改道）。
    input  logic                bpu_pred_rvc_i,
    input  logic [2:0]          bpu_pred_way_i,

    // ---- 流控 --------------------------------------------------------------
    input  logic                advance_i,        // 下游本拍可接收本组（未含 FTQ 反压）

    // ---- FTQ 分配（ftq_id 的唯一来源；core_top 连 openpif_ftq）-------------
    input  logic [FTQ_ID_W-1:0] ftq_alloc_id_i,   // 本拍可分配的 id（ftq.alloc_id_o）
    input  logic                ftq_alloc_ready_i,
    output logic                ftq_alloc_valid_o,// 本拍请求为新组分配 id

    // ---- F1 取指请求 -------------------------------------------------------
    output logic                f1_valid_o,
    output logic [VA_W-1:0]     f1_pc_o,
    output logic [FTQ_ID_W-1:0]          f1_ftq_id_o,
    output logic [2:0]          f1_way_pred_o,
    output logic                f1_loop_hit_o,
    output logic [6:0]          f1_bytes_valid_o,
    output logic                f1_branch_taken_o,
    output logic [VA_W-1:0]     f1_branch_pc_o,
    // 该预测的目标（与 f1_branch_pc_o 同源；I-18 的 per-branch 预测载体）
    output logic [VA_W-1:0]     f1_branch_target_o,
    output logic                f1_hold_o,      // FTQ 无 id：本组不得被下游采走
    // FE-14：`any_redirect` 的转发（trap/E1/F3/挂起重发任一）。fetch_top 的
    // `loop_wr_fire` 用它与 `!flush_all`/`!f1_hold` 共同门控 loop 直写（见其注释）。
    output logic                f1_redirect_o
);

  // ---- 内部状态：F1 当前 PC 与所属取指组 ---------------------------------
  logic [VA_W-1:0]     pc_q;
  logic                boot_pend_q;   // 复位释放后第一拍：同步装载复位向量（见下）
  logic [2:0]          way_pred_q;
  // 重定向目标在 FTQ 无 id 时的挂起重发（不丢目标，重复呈现直到分配成功）
  logic                redir_pend_q;
  logic [VA_W-1:0]     redir_pend_pc_q;
  logic [2:0]          redir_pend_way_q;

  // ---- 源选择 ------------------------------------------------------------
  logic                trap_sel;
  logic                redirect_sel;
  logic                f3_sel;
  logic                any_redirect;
  logic [VA_W-1:0]     redirect_pc;
  logic [2:0]          redirect_way;
  logic [VA_W-1:0]     seq_pc;
  logic                bpu_taken;
  logic                bpu_fits_line;   // I-201：预测分支能否整条落在本 64 B 行内
  logic                bpu_grp_ok;      // 预测属于本组（同一 64 B 行、未越过起始 PC）
  logic                bpu_legacy;      // 旧口径（一律按 4 B）的采信结论，仅断言用
  logic                loop_sel;

  assign trap_sel      = trap_redirect_valid_i;
  assign redirect_sel  = fe_redirect_valid_i;
  // F3 精预测改道：最低优先级（trap / E1 重定向当拍胜出；它们各自带着更老的
  // 分支信息，且 fetch_pipe 在 flush 拍不产生 F3 重定向）。
  assign f3_sel        = f3_redirect_valid_i && !trap_sel && !redirect_sel &&
                         !redir_pend_q && !fe_fence_i_flush_i;
  assign any_redirect  = trap_sel | redirect_sel | f3_sel | redir_pend_q;

  // 新到的重定向**覆盖**挂起项：挂起项只是"FTQ 暂时没有 id"时的滞留副本，
  // 而新重定向一定来自更老的分支（flush_ctrl 按程序序广播；年轻分支可能先解析，
  // 老分支随后才解析并再次重定向）。若让挂起项优先，新到的老分支重定向会被
  // 静默丢弃 —— 取指留在错误路径，被跳过的一段指令永不退休（I-30 的
  // CoreMark 0x80000362 -> 0x800003c4：fence/FTQ 反压期间 0x366 的重定向被吞）。
  assign redirect_pc   = (trap_sel | redirect_sel)
                         ? (trap_sel ? trap_redirect_pc_i : fe_redirect_pc_i)
                         : (f3_sel ? f3_redirect_pc_i : redir_pend_pc_q);
  assign redirect_way  = (trap_sel | redirect_sel)
                         ? (trap_sel ? 3'd0 : fe_redirect_way_i)
                         : (f3_sel ? 3'd0 : redir_pend_way_q);

  // 顺序取指：下一个 64 B 组起点。用 `pc[VA_W-1:6]+1` 实现，起始 PC 未对齐时
  // （重定向目标落在组中部）也能正确跳过本组剩余字节。
  assign seq_pc = {pc_q[VA_W-1:6] + 1'b1, 6'b0};

  // 组内 taken 预测：BPU 给出的**分支 PC**（不是组基址）必须与本组同一 64 B 行，
  // 且不得早于本组起始 PC：重定向落在行中部时，uBTB 仍会命中行首块（同一行共享
  // pc[11:6] 索引与 pc[38:12] 标签），那条分支本组根本没再取到；照它的目标改道
  // 会把 PC 拉回已走过的地址，形成"同一条指令 / 数拍"的幻影循环（I-17）。
  // 分支指令必须能**整条**落在本 64 B 行内。行尾偏移 61..63 处的 32 bit 指令
  // 要等下一行做 stitch 才能成组（本组到行末就结束）；若这里先按预测改道，这条
  // 分支永远不会被取到：CoreMark 0x80001ffe `blt` 跨 0x2000 行边界，组在 0x1ffa
  // 收尾、PC 直接跳到目标 0x206a，分支自身不退休（I-30）。
  //
  // I-201：判据按**该分支自身的长度**精确取值，不再"一律按 4 B 保守"。
  //   * 4 B（非 RVC）：起点 ≤60 才能整条在行内（60..63）；
  //   * 2 B（RVC）  ：起点 ≤63 恒成立（61..62 两条字节，63 一条字节）。
  // 旧写法对 2 B 分支也套 4 B 门限 ⇒ 行尾 61..63 的 2 B taken 分支一律不采信，
  // 退化成一次 E1 mispredict。对 `.text` 末尾的 `c.j .` 自环（0x800020be，
  // 偏移 62）这条退化路径本身还有害：自环不落地时 F1 PC 会推进到 0x800020c0
  // （镜像里不是指令边界），而中断的 arch next-PC 在 ROB 空时直接取 `empty_pc_i`
  // = F1 PC（rob.sv 第 3 档）⇒ mepc 越界，handler 从空洞取指后 mcause=2。
  assign bpu_fits_line = bpu_pred_rvc_i | (bpu_pred_pc_i[5:0] <= 6'd60);

  // 组归属判据：同一 64 B 行 + 分支 PC 不早于本组起始 PC（I-17）。
  // I-201：锚点必须是**本拍 presented 的组**（`f1_pc_o`），不是 `pc_q`。重定向
  //   当拍 `f1_pc_o = redirect_pc`、BPU 也按它索引（core_top `bpu_f1_line_pc` =
  //   fe_f1_pc），目标组自身的预测在这一拍就是有效信息；用 `pc_q`（重定向前
  //   的旧 PC）比较会把目标组的预测整组丢掉。非重定向拍二者相同，行为不变。
  assign bpu_grp_ok  = bpu_pred_valid_i && bpu_pred_taken_i &&
                       (bpu_pred_pc_i[VA_W-1:6] == f1_pc_o[VA_W-1:6]) &&
                       (bpu_pred_pc_i >= f1_pc_o);
  // 旧口径（一律按 4 B）的采信结论：只给下面的 A6 断言做"只放松长度"的比对
  assign bpu_legacy  = bpu_grp_ok && (bpu_pred_pc_i[5:0] <= 6'd60);

  assign bpu_taken   = bpu_grp_ok && bpu_fits_line;
  // loop 命中优先于 BPU：命中拍不采预测，也不再按 64 B 组边界推进。
  // I-175：`loop_sel` 必须与"本拍 PC 真的前进"（`advance_i`）**同一个条件**。
  // 旧写法只看 `loop_hit_i`：命中序列末拍若 `advance_i` 已掉（或命中拍被 hold），
  // `next_pc` 会退回 `seq_pc`（= 下一个 64 B 组基址），PC 从此丢掉 loop 推进目标。
  assign loop_sel    = loop_hit_i && !any_redirect && advance_i;

  // ---- F1 输出：PC mux（重定向当拍直接生效）-----------------------------
  // fence.i 的 flush 拍通常丢弃本组（`f1_valid=0`，幂等重取同一 PC）。但**同拍
  // 到达的重定向不能被它吞掉**：重定向（trap/E1 解析）是单拍脉冲，目标一旦没送进
  // F2 就永久丢失。实测（m1_fencei_single）：fence.i 等 store 排空的 50+ 拍里前端
  // 已顺序跑出数百字节，`jr` 的 E1 重定向恰好与 fence.i 的 1 拍 flush 同拍，旧写法
  // 让 PC 停在旧组、目标组永不取指 ⇒ ROB 头要的指令取不到，核挂死。
  // 因此重定向拍一律保持 f1_valid（fetch_pipe 的 flush 分支会按 f1_valid 把目标组
  // 采进 F2，见 openpif_fetch_pipe 的 "flush 拍 F1 上的组同样进入 F2"）。
  // 复位释放后首拍（boot_pend_q=1）压住 f1_valid，避免在 pc_q='0 时发出假取指。
  assign f1_valid_o        = ~boot_pend_q & (~fe_fence_i_flush_i | any_redirect);
  assign f1_pc_o           = any_redirect ? redirect_pc : pc_q;
  // ftq_id 只从 FTQ 分配器来（本模块不再自增）：重定向后由 kill_from 重新
  // 分配，天然与 FTQ 窗口对齐（frontend.md §2/§8，openpif_ftq I-3）。
  assign f1_ftq_id_o       = ftq_alloc_id_i;
  assign f1_way_pred_o     = any_redirect ? redirect_way : way_pred_q;
  assign f1_loop_hit_o     = loop_hit_i & ~any_redirect;
  assign f1_redirect_o     = any_redirect;

  // 本组的 id 在它离开 F1（被 F2 采走 / loop 旁路写 ibuf）或重定向当拍分配。
  // 反压只看 FTQ 的 ready：没有可用 id 时本组不得离开 F1（也不得被采入 F2）。
  assign f1_hold_o         = f1_valid_o & ~ftq_alloc_ready_i;
  assign ftq_alloc_valid_o = f1_valid_o & (any_redirect | advance_i) & ~f1_hold_o;

  // 组内可用字节：从起始 PC 到 64 B 行末。`pc[5:0]==0` 时整行 64 B。
  always_comb begin
    if (f1_pc_o[5:0] == 6'd0) f1_bytes_valid_o = 7'd64;
    else                      f1_bytes_valid_o = 7'd64 - {1'b0, f1_pc_o[5:0]};
  end

  // 预测 taken 的分支 PC 随组下传。I-201：重定向当拍同样下传——presented 的
  // 目标组自身的预测在本拍有效（见文件头不变量），fetch_pipe 要用它做组内截断，
  // 否则"下一拍 PC 已按预测跳到分支目标"与本组内的分支之后指令会同时成立。
  assign f1_branch_taken_o = bpu_taken & ~loop_hit_i;
  assign f1_branch_pc_o    = bpu_pred_pc_i;
  assign f1_branch_target_o = bpu_pred_target_i;

  // ---- 下一个 F1 PC -------------------------------------------------------
  // I-201：重定向拍presented的组也要按**它自己的**预测推进。
  //   重定向当拍 F1 送出的是目标组（`f1_pc_o = redirect_pc`），BPU 的 F1 索引
  //   也是按这个 presented PC 对齐的（core_top 的 `bpu_f1_line_pc` = fe_f1_pc），
  //   所以目标组自身的预测**就在这一拍**可用。旧写法在这里丢弃预测、直接取
  //   `redirect_pc` 的顺序后继，代价是"每个重定向目标组里的 taken 分支都要再吃
  //   一次 E1 mispredict"。对 3 指令紧循环（循环头 0x8000208a 未对齐、回边目标
  //   就是循环头）这是致命的：每一轮都要重来，F1 PC 在循环外的空洞里空转
  //   （实测 0x800020c0/0x80002100 各占 1/3 拍），于是 ROB 空时的 arch next-PC
  //   （`empty_pc_i` = fe_f1_pc，rob.sv 第 3 档）被异步中断取成 0x800020c0——
  //   镜像里不是指令边界 ⇒ mepc 越界、handler 从空洞取指后 mcause=2（I-201）。
  logic [VA_W-1:0] next_pc;
  logic [VA_W-1:0] seq_of_presented;   // presented PC 的顺序后继（64 B 行边界）
  assign seq_of_presented = any_redirect
                            ? {redirect_pc[VA_W-1:6] + 1'b1, 6'b0}
                            : seq_pc;
  always_comb begin
    next_pc = seq_of_presented;   // 每个 64 B 组都是一个新取指组（新 ftq_id）
    if (any_redirect) begin
      // 重定向/挂起重发拍：目标组自身的预测优先（I-201）
      if (bpu_taken) next_pc = bpu_pred_target_i;
    end else if (loop_sel) begin
      next_pc = loop_next_pc_i;          // 8 uop 窗口顺序推进 / 回边闭环
    end else if (bpu_taken) begin
      next_pc = bpu_pred_target_i;
    end
  end

  // ---- 时序：PC / 路预测 / 重定向 -------------------------------------------------
  // 复位向量装载：**异步清常量 + 释放后首个时钟沿同步装载**。
  //   旧写法 `if (!rst_n_i) pc_q <= boot_pc_i` 在异步复位分支装载运行时 strap
  //   （boot_pc_i 来自引脚 rvba / 外部寄存器），Vivado 会综合成 FDCPE 并报
  //   "cannot be timed accurately / hardware behavior may be unpredictable"
  //   （openPifLite 板级 2026-12-14 实测根因，见其 plan/fpga_stage_report.md §12）。
  //   strap 在复位期间稳定（cluster SVA 保证 rvba 不变），首个时钟沿采样安全。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      pc_q            <= '0;
      boot_pend_q     <= 1'b1;
      way_pred_q      <= 3'd0;
      redir_pend_q    <= 1'b0;
      redir_pend_pc_q <= '0;
      redir_pend_way_q<= '0;
    end else if (boot_pend_q) begin
      pc_q            <= boot_pc_i;
      boot_pend_q     <= 1'b0;
      way_pred_q      <= 3'd0;
      redir_pend_q    <= 1'b0;
    end else if (fe_fence_i_flush_i && !any_redirect) begin
      // 纯 fence.i：丢弃本组，PC 不动（幂等重取）。
      redir_pend_q <= 1'b0;
      way_pred_q   <= 3'd0;
    end else if (any_redirect) begin
      if (!f1_hold_o) begin
        // 重定向拍已把目标组送到 F1（fetch_pipe 同拍采入 F2）。若目标组自身有
        // taken 预测（I-201），PC 直接取该分支目标并让 fetch_pipe 按同一预测
        // 截断本组；否则从目标的顺序后继继续。
        pc_q            <= next_pc;
        way_pred_q      <= 3'd0;
        redir_pend_q    <= 1'b0;
      end else begin
        // FTQ 暂时没有 id：目标挂起并在下一拍重新呈现（不丢重定向目标）。
        redir_pend_q    <= 1'b1;
        redir_pend_pc_q <= redirect_pc;
        redir_pend_way_q<= redirect_way;
      end
    end else if (advance_i) begin
      if (!f1_hold_o) begin
        pc_q       <= next_pc;
        // 命中拍不查 L1I，路预测无意义；也不允许把 loop 体内的 stale 预测锁存。
        way_pred_q <= (bpu_taken && !loop_hit_i) ? bpu_pred_way_i : way_pred_q;
      end
      // hold：下游已能收但 FTQ 无 id，本组留在 F1，下一拍重试分配
    end
  end

`ifdef SIM
  // 仿真专用断言（不可综合）：重定向拍 F1 必须给出目标；flush 拍 valid 必须为 0。
  // synopsys translate_off
  always_ff @(posedge clk_i) begin
    if (rst_n_i && fe_redirect_valid_i && !trap_redirect_valid_i)
      assert (f1_pc_o == fe_redirect_pc_i)
        else $error("pc_gen: F1 PC != E1 redirect target");
    // F3 改道：同拍 F1 必须给出 F3 目标；挂起重发与 F3 改道不得并存（重发项更老，
    // 且挂起期间 F1 被 hold、流水里不可能有走到 F3 的组）。
    if (rst_n_i && f3_redirect_valid_i)
      assert (!redir_pend_q)
        else $error("pc_gen: F3 redirect while an older redirect is pending");
    if (rst_n_i && f3_sel)
      assert (f1_pc_o == f3_redirect_pc_i)
        else $error("pc_gen: F1 PC != F3 override target");
    if (rst_n_i && !boot_pend_q && fe_fence_i_flush_i)
      // 纯 fence.i 拍 F1 必须无效（幂等重取）；同拍有重定向时反向：目标必须送出去。
      // boot_pend_q 首拍 f1_valid 被显式压 0，不参与该断言。
      assert (f1_valid_o == any_redirect)
        else $error("pc_gen: fence.i flush must discard F1 unless a redirect is in flight");
    // I-174：**预测源**（F1 uBTB/快跳转、F3 精预测）不得把取指改道到地址 0。
    // 地址 0 只可能来自"未训练的表项"（ITTAGE 无 valid 位、清零项 tag=0；
    // RAS 空栈 o_top=0）或无槽时退回的空 F1 目标，不可能是任何已登记分支的目标。
    // 架构源（trap / E1 解析）不在此列：mtvec 未编程时 0 是合法重取点。
    if (rst_n_i && bpu_taken)
      assert (bpu_pred_target_i != '0)
        else $error("pc_gen: F1 predicted redirect target is 0 (untrained table entry)");
    if (rst_n_i && f3_sel)
      assert (f3_redirect_pc_i != '0)
        else $error("pc_gen: F3 predicted redirect target is 0 (untrained table entry)");
  end

  // synopsys translate_on
`endif

  // ---- I-175：loop 命中拍必须按 `loop_next_pc_i` 推进（仿真期常开）-----------
  // ① 命中且本拍真的前进 ⇒ 下一拍 PC 必须等于 `loop_next_pc_i`；
  // ② 命中但本拍不前进（web 反压/hold）⇒ PC 不得被推走。
  // 用"提议 → 下一拍核对"的形式：非阻塞赋值下 `pc_q` 的更新只在下一拍可见。
  logic             loop_adv_q;      // 上一拍发生了 loop 推进（且未被更高优先级覆盖）
  logic             loop_stall_q;    // 上一拍命中但没推进
  logic [VA_W-1:0]  loop_tgt_q;      // 上一拍的 loop 推进目标
  logic [VA_W-1:0]  pc_snap_q;       // 上一拍的 pc_q（用于"命中未推进 ⇒ PC 不动"）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      loop_adv_q   <= 1'b0;
      loop_stall_q <= 1'b0;
      loop_tgt_q   <= '0;
      pc_snap_q    <= '0;          // 同上：异步复位分支不装载运行时 strap
    end else if (boot_pend_q) begin
      loop_adv_q   <= 1'b0;
      loop_stall_q <= 1'b0;
      loop_tgt_q   <= '0;
      pc_snap_q    <= '0;
    end else begin
      loop_adv_q   <= loop_hit_i && advance_i && !f1_hold_o && !any_redirect;
      loop_stall_q <= loop_hit_i && !(advance_i && !f1_hold_o) && !any_redirect;
      loop_tgt_q   <= loop_next_pc_i;
      pc_snap_q    <= pc_q;
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_n_i && loop_adv_q && !any_redirect)
      assert (pc_q == loop_tgt_q)
        else $error("pc_gen: loop advance did not load loop_next_pc (pc=%h exp=%h)",
                    pc_q, loop_tgt_q);
    if (rst_n_i && loop_stall_q && !any_redirect)
      assert (pc_q == pc_snap_q)
        else $error("pc_gen: loop hit stalled but PC moved (pc=%h was=%h)",
                    pc_q, pc_snap_q);
  end

  // ---- I-201：自环 taken 分支的 next-PC 必须等于自身（仿真期常开）-------------
  // 架构事实：`target == pc` 的 taken 分支执行完，arch next-PC 就是它自己。
  // 前置条件（不是实现复述）：这条分支能被本组**整条**取到 —— 16 bit 指令恒
  // 成立；32 bit 指令要求起点 ≤60（行尾 61..63 的 4 B 指令要跨行 stitch）。
  // 为什么必须钉住：一旦行尾 2 B 自环（`.text` 末尾的 `c.j .`，偏移 62）不被 F1
  // 采信，PC 会推进到 +64 的空洞地址；而 ROB 空时的 arch next-PC 直接取 F1 PC
  // （rob.sv 第 3 档 `empty_pc_i`）⇒ 异步中断把 mepc 记成非指令边界，handler
  // 从空洞取指后 mcause=2（I-201 的确定性红）。
  // ① 同拍：可整条取到的自环预测 ⇒ 本拍 `next_pc` 必须就是该分支 PC；
  // ② 下一拍：真的按它推进了 ⇒ `pc_q` 必须仍是这条指令（防 mux/优先级改写）。
  logic             self_loop_q;     // 上一拍采信了自环 taken 预测并真的推进了 PC
  logic [VA_W-1:0]  self_loop_pc_q;  // 该分支自身的 PC
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      self_loop_q    <= 1'b0;
      self_loop_pc_q <= '0;
    end else begin
      // 重定向拍同样算"推进"（I-201：presented 的目标组也按自己的预测走）
      self_loop_q    <= bpu_taken && !loop_hit_i && !f1_hold_o &&
                        (advance_i | any_redirect) &&
                        (bpu_pred_target_i == bpu_pred_pc_i);
      self_loop_pc_q <= bpu_pred_pc_i;
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_n_i && !loop_hit_i && !f1_hold_o && (advance_i | any_redirect) &&
        bpu_pred_valid_i && bpu_pred_taken_i &&
        (bpu_pred_target_i == bpu_pred_pc_i) &&
        (bpu_pred_pc_i[VA_W-1:6] == f1_pc_o[VA_W-1:6]) && (bpu_pred_pc_i >= f1_pc_o) &&
        bpu_fits_line)
      assert (next_pc == bpu_pred_pc_i)
        else $error("pc_gen: self-loop taken branch advance (next_pc=%h self=%h)",
                    next_pc, bpu_pred_pc_i);
    if (rst_n_i && self_loop_q && !any_redirect)
      assert (pc_q == self_loop_pc_q)
        else $error("pc_gen: self-loop taken branch did not repeat its own PC (pc=%h self=%h)",
                    pc_q, self_loop_pc_q);
  end

  // ---- I-201：长度放松只允许放松"长度"这一项（仿真期常开）---------------------
  // A6：凡**因 RVC 长度才被采信**的预测（旧口径不采信、新口径采信），必须仍然满足
  //     完整的组归属判据，且只可能发生在行尾 61..63（2 B 指令整条在行内的唯一
  //     新增区间）；目标必须 2 B 对齐。⇒ 放开 2 B 门限不会引入跨 64 B 行、越过
  //     起始 PC 或行中段的"新改道"（I-17 幻影循环 / I-30 跨行同类错误）。
  //     注：不要求目标落在同一 16 B 块内 —— RVC 分支（如 `c.j`）的立即数范围远大于
  //     16 B，行尾 2 B 分支跳到别的块是合法预测，钉死它会产生假红。
  // A7：RVC 分支落在行尾 61..63 且组归属判据全部成立 ⇒ 必须采信（长度不再是阻塞
  //     项）。这是变异判据：把门限改回 `<=60` 时本断言打停。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && bpu_taken && !bpu_legacy) begin
      assert (bpu_pred_rvc_i)
        else $error("pc_gen: A6 non-RVC prediction accepted past offset 60 (pc=%h)",
                    bpu_pred_pc_i);
      assert (bpu_pred_pc_i[5:0] >= 6'd61)
        else $error("pc_gen: A6 length relaxation affected an in-line branch (off=%0d)",
                    bpu_pred_pc_i[5:0]);
      assert (bpu_pred_pc_i[VA_W-1:6] == f1_pc_o[VA_W-1:6])
        else $error("pc_gen: A6 relaxed prediction crossed the 64 B line");
      assert (bpu_pred_pc_i >= f1_pc_o)
        else $error("pc_gen: A6 relaxed prediction starts behind the fetch PC");
      assert (bpu_pred_target_i[0] == 1'b0)
        else $error("pc_gen: A6 relocated target is not 2-byte aligned");
    end
    // A7 覆盖重定向拍（presented 的目标组）：这正是 I-201 的关键场景
    if (rst_n_i && bpu_pred_rvc_i && bpu_grp_ok &&
        (bpu_pred_pc_i[5:0] >= 6'd61))
      assert (bpu_taken)
        else $error("pc_gen: A7 RVC branch in the line tail was length-blocked (pc=%h off=%0d)",
                    bpu_pred_pc_i, bpu_pred_pc_i[5:0]);
  end

endmodule
