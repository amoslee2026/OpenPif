// openpif_ftq.sv — 8 项 fetch-group queue：`ftq_id` 分配/回收、重定向按 id 作废
//
// 职责
//   在 F1 为每个取指组分配唯一的 `ftq_id[2:0]`（8 项环形窗口），保存该组的
//   起始 PC、组字节数、BPU 预测元数据句柄；向 ibuf（写侧）与 rename（消费/释放侧）
//   提供同拍并行的两组按 id 查询口；E1 mispredict / W1 trap 时按 `ftq_id` 作废
//   该组及其全部年轻组，并允许同拍为新目标组分配 id。
//   I-25：BPU 的预测快照在 F3 定案（比分配晚两拍），经 `meta_upd_i` 回填到本组；
//   E1 训练样本再按 `uop.ftq_id` 从 `e1_meta_o` 取回。窗口的归还条件是"该组
//   uop 全部离开 ROB"，解析（E1）早于退休，故查询时项必然还在窗口内。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。复位后窗口为空，head=tail=0。
//
// 关键不变量
//   I-1 分配只发生在环形 tail，回收只发生在 head（rename 按程序序 handoff），
//       因此窗口 `[head, tail)` 恒连续，在飞 id 两两不同。
//   I-2 `rel_valid_i` 指向非 head 的 id 时不生效（`rel_hit_o=0`）；这保证
//       「id 不在窗口内 ⇒ 该组比窗口内所有组都老」的窗口性质，重定向可安全地
//       把此类 id 当作「窗口内全部作废」。
//       推论（I-186）：**空窗/窗口外的 release 脉冲是纯空操作**，不断言。rename 对
//       "当前窗口以外的 id"保留陈旧 `seen/cnt` 是正常的（窗口清空当拍 `seen[head]`
//       还是上一代的 1，配合 ROB-idle 判据会产出一个脉冲）；让它静默丢弃即可，
//       否则每个程序尾（ROB/FTQ 全空）都会误报。
//   I-3 重定向按 id 把 `[X, tail)` 整段作废（X 自身也作废，目标组重新取指），
//       同拍 `alloc_valid_i` 拿到的新 id 即 X；下游 ibuf 的重定向走 `flush_all`，
//       故 id 立即复用不会与按 id 的慢速清除竞争。
//   I-4 `alloc_ready_o` 只依赖当前窗口与重定向释放的空间，不依赖 `alloc_valid_i`
//       （valid 不得依赖 ready）；`alloc_fire_o = alloc_valid_i & alloc_ready_o`。
//   I-5 查询口只读，不改变窗口状态；同拍两个查询可指向同一 id（同组多请求）。
//   I-6 重定向与全清同拍（trap vs mispredict co-use）：`flush_all_i` 支配，窗口整体
//       清空；`redir_stale_o` 只在 `!flush_all_i` 时有效（同拍强制 0，见下方策略注释）。
//       `redir_kill_cnt_o` 恒等于本拍实际作废的组数（全清时为整个窗口）。
//   I-7（I-184）**部分截断当拍必然有 id 可用**：kill 后 `keep_cnt = delta ≤ 7 < 8`，
//       故 `redir_valid_i && !flush_all_i ⇒ alloc_ready_o = 1`。执行级（E1 mispredict）
//       重定向也走这个口，目标组才能在重定向**当拍**拿到 id，而不是等 rename 逐组
//       归还（旧行为 R3≈1.69、`ibuf p50=3` 的 id 饥饿来源）。
//   I-8（I-184）**复用 id 的快照隔离**：重定向同拍把 `tail` 拉回 `kill_from`，死组的
//       BPU 快照可能正好这两拍回填（I-25 的两拍延迟）⇒ 落在被复用的同 id 上会污染新组。
//       故"本拍作废区间内的 `meta_upd`"一律丢弃，且写序为「快照先、新分配后」。
//   I-9（I-151）**作废集合是单一真源**：`redir_kill_mask_o` == 本拍真正离开窗口的组
//       集合 == `[kill_from_m, kill_from_m + kill_cnt_m)`（环上），且与窗口更新
//       （`head_eff`/`count_eff`/`tail ← kill_from`）用同一组表达式。同拍归还
//       （`rel_fire`）时 head 前移一格、`redir_id - head` 同时减一，贡献在
//       `count_eff - keep_cnt` 里相消 ⇒ 寄存器帧与 eff 帧逐位相同（`FLOW_REG=1`；
//       SIM 断言逐拍钉住）。**归还的组绝不在掩码里**（`rel_hit_o ⇒ !mask[head]`），
//       故下游 rename 的"归还集合"与"作废集合"恒不相交。
//
// @spec-ref spec/design/microarch/frontend.md §2（8 entry FTQ / ftq_id 生命周期）
// @spec-ref spec/design/microarch/frontend.md §8（重定向清 FTQ 并分配新 id）
// @spec-ref spec/design/microarch/interface.md §4（uop_t.ftq_id[2:0]）
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.2（集成胶合波）
// @spec-invariant `uop.ftq_id` 必须来自本模块的 `alloc_id_o`：pcgen 内的本地
//   自增计数器在 core_top 集成时必须被 `alloc_id_o` 取代，否则 ID 会在重定向后
//   与 FTQ 窗口错位（`@agent-caution`）。
// @spec-why 用环形窗口而不是 8 个独立 valid 位 + 自由槽分配：重定向的「该组及
//   更年轻」判定退化为一次模 8 减法比较，且 head/tail 天然给出程序序，不需要
//   额外的 epoch/age 寄存器（3 bit id 无法携带 epoch）。
// @agent-caution 若将来把 FTQ 扩展到 >8 项，必须同时扩 `uop.ftq_id` 与 ibuf 的
//   按 id 清除窗口；本模块的模运算依赖 8 项环形窗口。
//
// 流控寄存器化（`FTQ_FLOW_REG`，默认 **1** = 交付态；置 0 = 与主树逐拍等价）
//
//   动机（I-195）：ibuf 写→读直通（`IBUF_BYPASS=1`）会把"对齐 → 写 ibuf → 直通 →
//   译码 → rename → FTQ 归还"压进同一拍，于是本模块的 `alloc_ready_o`（→ pc_gen
//   `f1_hold` → BPU/uBTB → F3 对齐 → ibuf 写口）成为组合回环的一段：
//       alloc_ready_o → f1_hold → bpu_f1_valid → uBTB → bpu_f3_br_mask → f3_sel
//       → al_branch_pc → fe_align → ibuf_wr_inst → [直通] → decode → rename
//       → ftq_rel_valid → rel_fire → count_eff/head_eff → keep_cnt → alloc_ready_o
//   本机 lint 实测（`-Wall`）+2 条 UNOPTFLAT（`rename_top.ftq_cnt_next`、
//   `core_top.__Vdfg_Regularize`），DC 会报 loop；block WNS −2.17 → −3.02 ns。
//
//   本开关把**对外流控判据降为纯寄存器状态**：
//     · `alloc_ready_o = !flush_all_i && ((count_q != 8) || redir_valid_i)` ——
//       只看寄存的占用计数（+ 本拍重定向，见下），不再看 `rel_fire`/`keep_cnt`
//       的组合结果。代价：**满窗（8/8）且没有重定向时**，rename 的归还对 alloc
//       可见晚 1 拍（这一拍本来也没有空闲 id 可发，深 FTQ 下罕见）。
//     · `redir_valid_i` 可以留在就绪锥里：它的组合锥（`fe_f3_redirect_ftq_valid`
//       / `ftq_squash_valid`）在 fetch_pipe/rename 的寄存器之后，**不在环上**
//       （实测 `-Wall` 仍 0 条 UNOPTFLAT）。保留这一项是为了守住 I-184-1
//       （截断当拍就有 id 可用，`tb_openpif_ftq` 的 I-184A/B 依赖它）。
//     · `alloc_id_o` 的重定向分支（`kill_from`）只由 `head_q`/`count_q` 与
//       `redir_id_i` 决定（不用 `head_eff`/`count_eff`），使 `alloc_id_o` 也不含
//       `rel_*` 的组合锥。
//     · 归还的**唯一**顺延情形（`rel_defer`）：本拍重定向的作废区间连 head 一起
//       带走（`rel_delta == 0`：目标就是本拍要归还的 head；或 stale：保守整窗作废）。
//       那时 head 反正被 kill、归还本无对象可回收 ⇒ 顺延**不产生可观测差异**，
//       只是让作废区间/锚 id 用 pre-release 帧计算从而不含 `rel_*`。
//       其余情况（`0 < rel_delta < count_q`）归还当拍照常生效，保留组数取
//       `rel_delta - rel_fire`，head/count/tail 恒自洽。
//   语义不变量：I-4（valid 不依赖 ready）、I-7/I-184-1（截断当拍必有 id）、
//   I-184 记账（`sum(cnt)` ↔ 在飞）全部保持；唯一的对外差异是"满窗且无重定向时
//   归还→alloc 晚 1 拍"，以及"重定向把 head 一起作废时锚 id 取 pre-release head"。
//   默认 **1**（交付态，与 `IBUF_BYPASS=1` 配套：断环后直通才能签核）；置 0 时
//   上面几段全部走原逻辑，与主树逐拍等价（i10 1,836,547 实测）。
`ifndef FTQ_FLOW_REG
`define FTQ_FLOW_REG 1
`endif

module openpif_ftq
  import openpif_params_pkg::*;
#(
    // BPU 预测元数据句柄宽度：不透明索引，由 BPU 维护 prediction snapshot 阵列。
    parameter int META_W = 16
) (
    input  logic                  clk_i,
    input  logic                  rst_n_i,

    // ---- 分配（F1：每拍最多一个新取指组）---------------------------------
    input  logic                  alloc_valid_i,
    output logic                  alloc_ready_o,
    input  logic [VA_W-1:0]       alloc_pc_i,       // 组起始 PC（半字地址）
    input  logic [6:0]            alloc_size_i,     // 组字节数 1..64（0 = 空组）
    input  logic [META_W-1:0]     alloc_meta_i,     // BPU 预测元数据句柄
    output logic [FTQ_ID_W-1:0]            alloc_id_o,       // 本拍可分配的 id
    output logic                  alloc_fire_o,

    // ---- 回收（rename 按程序序 handoff：该组最后一条 uop 已离开）---------
    input  logic                  rel_valid_i,
    input  logic [FTQ_ID_W-1:0]            rel_id_i,
    output logic                  rel_hit_o,

    // ---- ibuf 查询口（写侧按组填 `uop.ftq_id` / PC / 大小）----------------
    input  logic [FTQ_ID_W-1:0]            ibuf_id_i,
    output logic                  ibuf_valid_o,
    output logic [VA_W-1:0]       ibuf_pc_o,
    output logic [6:0]            ibuf_size_o,
    output logic [META_W-1:0]     ibuf_meta_o,

    // ---- rename 查询口（校验 uop.ftq_id 与取组释放）----------------------
    input  logic [FTQ_ID_W-1:0]            ren_id_i,
    output logic                  ren_valid_o,
    output logic [VA_W-1:0]       ren_pc_o,
    output logic [6:0]            ren_size_o,
    output logic [META_W-1:0]     ren_meta_o,

    // ---- BPU 预测快照回填（F3 定案比 F1 分配晚两拍）-----------------------
    // TAGE/BTB 的读在 F2、定案在 F3，分配当拍还拿不到快照。用"分配 id 的两级
    // 延迟"定位本组：窗口内 id 在两拍内不会被回收（回收按 head 逐组、且要等
    // 该组 uop 全部离开 ROB），期间的 trap/fence 全清由 core_top 侧丢弃。
    input  logic                  meta_upd_valid_i,
    input  logic [FTQ_ID_W-1:0]            meta_upd_id_i,
    input  logic [META_W-1:0]     meta_upd_i,

    // ---- E1 训练元数据查询口（按分支所属组的 ftq_id）---------------------
    // 分支在 E1 解析时用 `uop.ftq_id` 取回本组的预测快照。该组的 FTQ 项此时
    // 必然还在窗口内：归还条件是"该组 uop 全部离开 ROB"，而解析早于退休。
    input  logic [FTQ_ID_W-1:0]            e1_id_i,
    output logic                  e1_valid_o,
    output logic [META_W-1:0]     e1_meta_o,

    // ---- 重定向 / 全清 ----------------------------------------------------
    input  logic                  redir_valid_i,
    input  logic [FTQ_ID_W-1:0]            redir_id_i,       // 分支所属组的 id
    output logic                  redir_stale_o,    // id 不在窗口 ⇒ 窗口内全部作废
    output logic [3:0]            redir_kill_cnt_o, // 本拍作废的组数
    // 本拍作废集合的 8 位掩码（**单一真源**，I-151）。下游 rename 的
    // `ftq_kill_mask` / `ftq_cnt_q` 清零直接用这一份，不再在 core_top 里按
    // 寄存窗口状态重算一遍 —— 两份实现在"同拍归还"的边上会差一组。
    output logic [FTQ_ENTRIES-1:0] redir_kill_mask_o,
    input  logic                  flush_all_i,      // trap / fence.i / 前端全清

    // ---- 状态 --------------------------------------------------------------
    output logic [3:0]            count_o,
    output logic                  empty_o,
    output logic                  full_o,
    output logic [FTQ_ID_W-1:0]            oldest_id_o,
    output logic                  oldest_valid_o
);


  localparam bit FTQ_FLOW_REG_EN = (`FTQ_FLOW_REG != 0);

  // ---- 环形窗口状态 --------------------------------------------------------
  logic [FTQ_DEPTH_W-1:0] head_q;
  logic [FTQ_DEPTH_W-1:0] tail_q;
  logic [FTQ_CNT_W-1:0] count_q;

  // 每组元数据（只在分配时写；窗口外内容不参与查询）。
  logic [VA_W-1:0]    pc_q   [FTQ_ENTRIES];
  logic [6:0]         size_q [FTQ_ENTRIES];
  logic [META_W-1:0]  meta_q [FTQ_ENTRIES];

  // ---- 回收 ----------------------------------------------------------------
  logic redir_act;      // 本拍生效的重定向（全清支配，见下方策略注释）
  logic rel_req;        // rename 的归还请求（只与寄存的 head/count 比较）
  logic [FTQ_DEPTH_W-1:0] rel_delta;
  logic rel_defer;
  logic rel_fire;
  assign redir_act = redir_valid_i && !flush_all_i;
  assign rel_req   = rel_valid_i && !flush_all_i && (count_q != '0) &&
                     (rel_id_i[FTQ_DEPTH_W-1:0] == head_q);
  assign rel_delta = redir_id_i[FTQ_DEPTH_W-1:0] - head_q;
  // FTQ_FLOW_REG=1 的顺延判据（见文件头）：**只**在"本拍作废区间连 head 一起带走"
  // 时把归还顺延 —— 即 `rel_delta == 0`（重定向目标就是本拍要归还的 head）或
  // `rel_delta >= count_q`（stale，保守整窗作废）。这两种情况下 head 反正要被 kill，
  // 归还本就没有对象可回收，故顺延**不产生任何可观测差异**，只是让 `kill_from`/
  // `alloc_id_o` 与 `alloc_ready_o` 不依赖 `rel_*`（断环）。其余情况（
  // `0 < rel_delta < count_q`）归还当拍照常生效，head/count/tail 用
  // `keep_cnt = rel_delta - rel_fire` 保持一致。
  assign rel_defer = FTQ_FLOW_REG_EN && redir_act && rel_req &&
                     ((rel_delta == 3'd0) || ({1'b0, rel_delta} >= count_q));
  assign rel_fire  = rel_req && !rel_defer;
  assign rel_hit_o = rel_fire;

  // 回收后的窗口（供同拍重定向使用：释放 head 之后再判定「更年轻」）。
  logic [FTQ_DEPTH_W-1:0] head_eff;
  logic [FTQ_CNT_W-1:0] count_eff;
  always_comb begin
    head_eff  = rel_fire ? (head_q + FTQ_DEPTH_W'(1)) : head_q;
    count_eff = rel_fire ? (count_q - 4'd1) : count_q;
  end

  // 重定向作废范围
  //
  // redir_stale 策略（N-08，trap 与 mispredict 同拍共存）：
  //   * `redir_valid_i`（mispredict / 前端重定向）与 `flush_all_i`（W1 trap、fence.i、
  //     前端全清）同拍时，**flush_all 支配**：整个窗口清空，redir_id 不参与判定，
  //     `redir_stale_o` 强制为 0（此时「id 是否在窗口内」没有意义，报 stale 只会让
  //     core_top 误以为发生了丢失 id 的集成 bug）。
  //   * 只有 `!flush_all_i` 时 `redir_stale_o` 才有意义：id 落在窗口外 ⇒ 该 id 比窗口
  //     内所有组都老（id 3 bit 无 epoch），保守地作废窗口内全部组，并由 SIM 断言在
  //     core_top 集成期把「BPU/E1 提供了过期 id」暴露成错误，而不是静默掩盖。
  //   * `redir_kill_cnt_o` 恒报「本拍实际作废的组数」，flush_all 时为整个窗口。
  logic [FTQ_DEPTH_W-1:0]   id_delta;
  logic                  redir_in_win;
  logic [FTQ_DEPTH_W-1:0]   kill_from;    // 首个作废 id，同时是下一个分配 id
  logic [FTQ_CNT_W-1:0]  keep_cnt;     // 作废后保留的组数

  always_comb begin
    if (FTQ_FLOW_REG_EN) begin
      // 寄存器版（FLOW_REG=1）：作废区间只用 `head_q`/`count_q` + `redir_id_i`，
      // 使 `kill_from`（→ `alloc_id_o`）不含 `rel_*` 组合锥。归还只在"连 head 一起
      // 被作废"时才顺延（见 `rel_defer`），故保留组的数目是 `rel_delta - rel_fire`：
      // 归还生效时 head 前移一格、保留区间相应缩短一格，head/count/tail 恒自洽。
      id_delta     = rel_delta;
      redir_in_win = redir_act && (count_q != '0) &&
                     ({1'b0, id_delta} < count_q);
      if (redir_act) begin
        kill_from = redir_in_win ? redir_id_i[FTQ_DEPTH_W-1:0] : head_q;
        keep_cnt  = redir_in_win ? ({1'b0, id_delta} - {3'b0, rel_fire}) : '0;
      end else begin
        // 非重定向拍：`alloc_id_o` 取 `tail_q`，`kill_from` 只喂 `meta_upd_killed`
        // 的地址比较（该处被 `redir_act` 门控为 0），故取 `head_q` 即可。
        kill_from = head_q;
        keep_cnt  = flush_all_i ? '0 : count_eff;
      end
    end else begin
      id_delta    = redir_id_i[FTQ_DEPTH_W-1:0] - head_eff;
      // 窗口内：delta < count；count==8 时全部 id 都在窗口内。
      redir_in_win = redir_valid_i && !flush_all_i && (count_eff != '0) &&
                     ({1'b0, id_delta} < count_eff);
      if (redir_valid_i && !flush_all_i) begin
        kill_from = redir_in_win ? redir_id_i[FTQ_DEPTH_W-1:0] : head_eff;
        keep_cnt  = redir_in_win ? {1'b0, id_delta} : '0;
      end else begin
        kill_from = head_eff;
        keep_cnt  = flush_all_i ? '0 : count_eff;
      end
    end
  end

  assign redir_stale_o   = redir_valid_i && !flush_all_i && !redir_in_win;
  assign redir_kill_cnt_o = count_eff - keep_cnt;

  // 本拍被作废的 id 区间 = `[kill_from, kill_from + redir_kill_cnt_o)`（环上）。
  // 该区间内的 **meta 快照回填必须丢弃**（I-184 时序约束）：
  //   重定向同拍就把 `tail` 拉回 `kill_from` 并允许新组复用这些 id（`alloc_id_o`），
  //   而 BPU 的快照是"分配后两拍"回填的（I-25）。死组的快照若在这一拍落到被复用的
  //   同 id 上，新组会继承错路径分支的预测元数据（训练样本 line/provider/t0_ctr 全错）。
  //   core_top 侧 `ftq_meta_upd_valid` 只做"窗口内"判定，判不出"本拍正在被作废"。
  logic meta_upd_killed;
  always_comb begin
    automatic logic [FTQ_CNT_W-1:0] dm = {1'b0, (meta_upd_id_i[FTQ_DEPTH_W-1:0] - kill_from)};
    meta_upd_killed = redir_valid_i && !flush_all_i &&
                      (dm < redir_kill_cnt_o);
  end

  // ---- 作废集合（单一真源，I-151）------------------------------------------
  //
  // 不变量（I-151）：
  //   `redir_kill_mask_o` == 本拍 FTQ 从窗口里拿掉的**全部**组
  //                      == 环上区间 `[kill_from_m, kill_from_m + kill_cnt_m)`
  //   且它与下游 rename 的清账集合**逐位相同**（core_top 直接把它接到
  //   `rename.ftq_kill_mask_i`）。`kill_from_m == alloc_id_o`（重定向当拍的
  //   分配槽 = 作废区间起点），故"作废"与"复用同一 id 给新组"是同一条后缀作废
  //   的两端（C1）。
  //
  // 帧（为什么用寄存器帧而不是 `head_eff/count_eff`）：
  //   同一拍可能有归还（`rel_fire`）：head 前移一格、count 减一，**同时**
  //   `redir_id - head` 也减一 ⇒
  //       作废组数 = count_eff - keep_cnt
  //                = (count_q - rel_fire) - (delta - rel_fire) = count_q - delta
  //   归还的贡献在两项里相消，作废区间的起点（in-window 时就是 `redir_id`）也不
  //   随 head 移动。所以**寄存器帧的表达式 == 本拍实际作废集合**，逐位相等、
  //   无例外（`FLOW_REG=1`；断言 `ftq_assert_kill_mask` 逐拍钉住）。
  //   用 eff 帧反而错：`head_eff` 把刚归还的 head 划到作废区间**之前**，而 FTQ
  //   实际是把它"归还掉"而不是"作废掉"，故以 eff 帧重算的下游掩码会少一组。
  //
  // 反例（I-151 的症状形状，已由本实现排除）：
  //   窗口 head=2、count=5（组 2,3,4,5,6）；同拍归还 head=2（rename 侧该组计数已
  //   归零）且重定向 id=4（截断 4..6）。正确作废集合 = {4,5,6}（tail 收到 4）。
  //   若把**起点**误取 post-release 的 head（head_eff=3）、长度仍用寄存器帧
  //   （count_q - off_q = 3），得到 {3,4,5}：多杀存活组 3、少杀组 6 ⇒ 组 6 离开
  //   FTQ 窗口而 rename 侧 `cnt[6]>0`，它永远等不到归还，只能靠"ROB 空"兜底清
  //   （`I-151` 的实测症状：sleep 组 3 出窗仍 cnt=9）。负向对照实测：
  //   tb_ftq_kill K1 报 mask 0000_0110 vs 期望 0001_1000，且 SIM 断言④同拍响。
  //   本实现的寄存器帧天然给出 [4, 4+3) = {4,5,6}，与 FTQ 实际作废集合一致。
  //
  // 时序：掩码只依赖 `redir_valid_i/redir_id_i/flush_all_i` 与寄存器
  //   `head_q/count_q`，**不含 `rel_*`** ⇒ 接到 rename 后不会形成
  //   `mask → rel_valid_o → rel_fire → mask` 的组合环（lint 的 UNOPTFLAT 判据），
  //   也不需要额外一拍（同拍作废同拍可见，I-184-1 不变）。
  logic [FTQ_DEPTH_W-1:0] kill_from_m;   // 作废区间起点（重定向当拍 = alloc_id_o）
  logic [FTQ_CNT_W-1:0]   kill_cnt_m;    // 作废组数（寄存器帧；与 rel_* 无关）
  always_comb begin
    automatic logic [FTQ_CNT_W-1:0] off_m =
        FTQ_CNT_W'((redir_id_i[FTQ_DEPTH_W-1:0] - head_q) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
    kill_from_m = head_q;
    kill_cnt_m  = '0;
    if (flush_all_i) begin
      kill_from_m = head_q;
      kill_cnt_m  = FTQ_CNT_W'(FTQ_ENTRIES);          // 整窗
    end else if (redir_valid_i && (count_q != '0)) begin
      if (off_m < count_q) begin                       // 窗口内：[id, tail)
        kill_from_m = redir_id_i[FTQ_DEPTH_W-1:0];
        kill_cnt_m  = count_q - off_m;
      end else begin                                   // stale：保守整窗作废（I-2）
        kill_from_m = head_q;
        kill_cnt_m  = count_q;
      end
    end
  end
  always_comb begin
    for (int i = 0; i < FTQ_ENTRIES; i++) begin
      automatic logic [FTQ_CNT_W-1:0] d =
          FTQ_CNT_W'((FTQ_DEPTH_W'(i) - kill_from_m) & FTQ_DEPTH_W'(FTQ_ENTRIES-1));
      redir_kill_mask_o[i] = (kill_cnt_m != '0) && (d < kill_cnt_m);
    end
  end

  // ---- 分配 ----------------------------------------------------------------
  logic [FTQ_DEPTH_W-1:0] tail_d;    // 本拍分配槽 = 重定向后的 tail（否则现 tail）
  always_comb begin
    tail_d = redir_act ? kill_from : tail_q;
  end

  // 就绪判据（I-4：不得依赖 `alloc_valid_i`）。
  //   FLOW_REG=0：全组合版 —— 把"本拍归还腾出的槽"算进来（同拍复用）。
  //   FLOW_REG=1：寄存占用版 —— `rel_*` 从 `alloc_ready_o` 的组合锥里彻底摘掉
  //               （断环）；`redir_valid_i` 保留（它的锥是寄存的、不在环上），
  //               以守住 I-184-1「截断当拍必有 id」（`keep_cnt ≤ 7 < 8` 由构造保证，
  //               故 redir 当拍必可就绪）。代价：满窗**无重定向**时归还可见晚 1 拍。
  assign alloc_ready_o = FTQ_FLOW_REG_EN
                         ? (!flush_all_i && ((count_q != 4'(FTQ_ENTRIES)) || redir_valid_i))
                         : (!flush_all_i && (keep_cnt < 4'(FTQ_ENTRIES)));
  assign alloc_id_o    = {1'b0, tail_d};   // epoch 位恒 0（step-1）
  assign alloc_fire_o  = alloc_valid_i && alloc_ready_o;

  // ---- 时续：head / tail / count / 元数据 ----------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      head_q  <= '0;
      tail_q  <= '0;
      count_q <= '0;
    end else if (flush_all_i) begin
      head_q  <= '0;
      tail_q  <= '0;
      count_q <= '0;
    end else begin
      head_q  <= head_eff;
      tail_q  <= alloc_fire_o ? (tail_d + FTQ_DEPTH_W'(1)) : tail_d;
      count_q <= keep_cnt + {3'b0, alloc_fire_o};
      // 写序（I-184）：先回填"上一代仍存活组"的快照，再写本拍分配的新组 ——
      // 两者同拍命中同一槽只可能是"重定向复用 id"，此时**新组（占位值）必须赢**，
      // 死组的快照已经在 `meta_upd_killed` 上被丢弃（双保险）。
      if (meta_upd_valid_i && !meta_upd_killed) begin
        meta_q[meta_upd_id_i[FTQ_DEPTH_W-1:0]] <= meta_upd_i;
      end
      if (alloc_fire_o) begin
        pc_q[tail_d]   <= alloc_pc_i;
        size_q[tail_d] <= alloc_size_i;
        meta_q[tail_d] <= alloc_meta_i;
      end
    end
  end

  // ---- 查询（窗口判定 + 元数据 mux）---------------------------------------
  function automatic logic in_window(input logic [FTQ_ID_W-1:0] id);
    logic [FTQ_DEPTH_W-1:0] off;
    off = id[FTQ_DEPTH_W-1:0] - head_q;
    in_window = (count_q != '0) && ({1'b0, off} < count_q);
  endfunction

  always_comb begin
    ibuf_valid_o = in_window(ibuf_id_i);
    ibuf_pc_o    = pc_q[ibuf_id_i[FTQ_DEPTH_W-1:0]];
    ibuf_size_o  = size_q[ibuf_id_i[FTQ_DEPTH_W-1:0]];
    ibuf_meta_o  = meta_q[ibuf_id_i[FTQ_DEPTH_W-1:0]];

    ren_valid_o  = in_window(ren_id_i);
    ren_pc_o     = pc_q[ren_id_i[FTQ_DEPTH_W-1:0]];
    ren_size_o   = size_q[ren_id_i[FTQ_DEPTH_W-1:0]];
    ren_meta_o   = meta_q[ren_id_i[FTQ_DEPTH_W-1:0]];

    e1_valid_o   = in_window(e1_id_i);
    e1_meta_o    = meta_q[e1_id_i[FTQ_DEPTH_W-1:0]];
  end

  // ---- 状态 ----------------------------------------------------------------
  assign count_o        = count_q;
  assign empty_o        = (count_q == '0);
  assign full_o         = !alloc_ready_o;
  assign oldest_id_o    = {1'b0, head_q};
  assign oldest_valid_o = (count_q != '0);

`ifdef SIM
  // 仿真专用断言：
  //   1) 回收必须命中 head（窗口 `[head, tail)` 连续、id 两两不同）；
  //   2) redir_stale 只在 `!flush_all_i` 时有效；全清时 stale 必须为 0、作废数为整个窗口；
  //   3) 作废数恒等于本拍实际作废组数（窗口内部分作废 = count - delta）；
  //   4) （FTQ_FLOW_REG=1）**顺延只允许发生在"head 本拍就被作废"的情形**：
  //         顺延当拍必须 keep_cnt==0 且作废数==整个窗口（head 反正被 kill，
  //         没有对象可回收）⇒ 顺延对可见状态零差异。这条钉住"断环改动不得把
  //         可回收的组留在窗口里"（放走会表现为窗口占用虚高 → f1_hold）。
  // synopsys translate_off
  // I-151：作废掩码的 popcount（与 `redir_kill_cnt_o` 对拍用）
  logic [3:0] ftq_assert_mask_pop;
  always_comb begin
    ftq_assert_mask_pop = 4'd0;
    for (int i = 0; i < FTQ_ENTRIES; i++)
      ftq_assert_mask_pop = ftq_assert_mask_pop + 4'(redir_kill_mask_o[i]);
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && rel_defer &&
        ((keep_cnt != '0) || (redir_kill_cnt_o != count_eff)))
      $error("ftq: FTQ_FLOW_REG deferred a release but the head was not killed this cycle (keep=%0d kill=%0d count=%0d)",
             keep_cnt, redir_kill_cnt_o, count_eff);
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    // I-186：**只在 id 真落在窗口内时**断言"必须命中 head"。窗口外/空窗的 release
    //   脉冲是文件头 I-2 明确允许的空操作：rename 侧对"当前窗口以外的 id"仍可能保留
    //   陈旧 `seen/cnt`（窗口清空当拍 `seen[head]` 还是上一代的 1，配合 ROB-idle 判据
    //   就会产出一个脉冲）。ISA_IMAC 实测（cycle 6,775 / 6,869）：
    //     `count=0, head==tail==rel_id, rel_hit=0`；`$strobe` 与时钟沿采样同拍同值、
    //     `$isunknown` 全 0 ⇒ **非 X、非 delta 中间态**；FTQ 丢弃脉冲、窗口不变。
    //   把断言收紧到"窗口内"才是真正的跨代/乱序归还判据（那才是要抓的账目 bug）。
    //   FTQ_FLOW_REG=1 时重定向当拍**有意**顺延归还（见文件头），故该拍豁免；
    //   顺延本身由断言 4 兜底。
    if (rst_n_i && rel_valid_i && !flush_all_i && in_window(rel_id_i) &&
        !(FTQ_FLOW_REG_EN && redir_act))
      assert (rel_hit_o)
        else $error("ftq: in-window release id %0d is not the oldest (head %0d, count %0d)",
                    rel_id_i, head_q, count_q);

    if (rst_n_i) begin
      if (flush_all_i && redir_stale_o)
        $error("ftq: redir_stale asserted together with flush_all (policy: flush_all wins)");
      if (redir_stale_o && (redir_kill_cnt_o != count_eff))
        $error("ftq: stale redirect must kill all %0d groups, kill_cnt=%0d",
               count_eff, redir_kill_cnt_o);
      if (flush_all_i && (redir_kill_cnt_o != count_eff))
        $error("ftq: flush_all must report %0d killed groups, kill_cnt=%0d",
               count_eff, redir_kill_cnt_o);
      // 作废数期望：默认帧的 `id_delta` 已经是 post-release 距离；断环帧的
      // `id_delta` 是 pre-release 距离，而保留组数要再扣掉本拍生效的那次归还
      // ⇒ 作废数 = count_eff - id_delta + rel_fire。
      if (redir_valid_i && !flush_all_i && !redir_stale_o &&
          (redir_kill_cnt_o != (count_eff - {1'b0, id_delta} +
                                (FTQ_FLOW_REG_EN ? {3'b0, rel_fire} : 4'd0))))
        $error("ftq: in-window redirect kill_cnt=%0d, expected %0d",
               redir_kill_cnt_o,
               count_eff - {1'b0, id_delta} +
               (FTQ_FLOW_REG_EN ? {3'b0, rel_fire} : 4'd0));

      // I-184-1：**部分截断当拍必须立刻有 id 可用**。kill 把 `tail` 拉回 `kill_from`
      //   后 `keep_cnt = delta ≤ 7 < 8`，所以同一拍 `alloc_ready_o` 必为真；重定向目标
      //   组才能在本拍拿到 id（否则 F1 吃 `f1_hold`，ibuf 停摆 —— I-184 的饥饿）。
      //   FTQ_FLOW_REG=1 也守这条：就绪锥里保留 `redir_valid_i`（它的锥是寄存的，
      //   不在环上），故满窗（8/8）的重定向当拍同样可分配。
      if (redir_valid_i && !flush_all_i && !alloc_ready_o)
        $error("ftq: redirect kill did not free an id in the same cycle (keep_cnt=%0d, count=%0d)",
               keep_cnt, count_q);
      // FLOW_REG=1 的断环判据（行为侧）：`alloc_ready_o` 只能是
      //   「寄存占用 `count_q` + 本拍 `redir_valid_i`（+ flush_all）」的函数 ——
      //   未满必就绪、无重定向的满窗必不就绪。若哪天有人把 `rel_*` 或别的组合项
      //   重新塞进就绪锥，这条会先响（结构侧判据是 lint 的 UNOPTFLAT）。
      if (FTQ_FLOW_REG_EN &&
          (alloc_ready_o !== (!flush_all_i &&
                              ((count_q != 4'(FTQ_ENTRIES)) || redir_valid_i))))
        $error("ftq: FTQ_FLOW_REG alloc_ready_o is not a pure function of registered occupancy + redir_valid (count=%0d)",
               count_q);

      // ---- I-151：作废集合（掩码）与窗口/归还的一致性 ----------------------
      // ① 掩码与"本拍实际作废组数"同值（FLOW_REG=1 下 `count_eff - keep_cnt`
      //    与寄存器帧相消，见 `redir_kill_mask_o` 处的推导）。两者分叉就说明
      //    有人改了帧定义而没同步下游掩码。全清（trap/fence.i）例外：它把
      //    **窗口外**的陈旧账目也一起清掉（掩码全 1），`redir_kill_cnt_o` 仍按
      //    I-6 只报窗口内的组数。
      if (flush_all_i) begin
        if (ftq_assert_mask_pop != 4'(FTQ_ENTRIES))
          $error("ftq: flush_all must assert every kill-mask bit (mask popcount=%0d)",
                 ftq_assert_mask_pop);
      end else if (FTQ_FLOW_REG_EN && (ftq_assert_mask_pop != redir_kill_cnt_o))
        $error("ftq: I-151 kill mask popcount=%0d but redir_kill_cnt=%0d (frame divergence)",
               ftq_assert_mask_pop, redir_kill_cnt_o);
      // ② 归还与被作废集合**不得相交**：同一拍既归还又作废同一组，rename 会在
      //    归还当拍把该组的账目清零，而它其实还没离开窗口/或反之 ⇒ 跨代串账。
      if (rel_hit_o && redir_kill_mask_o[rel_id_i[FTQ_DEPTH_W-1:0]])
        $error("ftq: I-151 group %0d returned and killed in the same cycle", rel_id_i);
      // ③ 部分作废只碰窗口内的组（整窗/全清才能碰窗口外）。
      if (!flush_all_i && !redir_stale_o) begin
        for (int i = 0; i < FTQ_ENTRIES; i++)
          if (redir_kill_mask_o[i] && !in_window(FTQ_ID_W'(i)))
            $error("ftq: I-151 partial kill mask contains out-of-window id %0d (head %0d count %0d)",
                   i, head_q, count_q);
      end
      // ④ 掩码起点 = 重定向当拍的新分配槽（同一条后缀作废的两端，C1）。
      if (redir_act && (alloc_id_o[FTQ_DEPTH_W-1:0] != kill_from_m))
        $error("ftq: I-151 alloc_id %0d is not the kill boundary %0d", alloc_id_o, kill_from_m);
    end
  end
  // synopsys translate_on
`endif

endmodule
