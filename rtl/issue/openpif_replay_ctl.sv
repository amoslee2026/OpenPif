// openpif_replay_ctl.sv — 三级 replay 的**产生源**（BE-03，backend.md §6.3）
//
// 背景（为什么需要本模块）
//   BE-01 已把第 1 级 cancel（`cxl_ok/cxl_tag`）与第 2 级 replay 脉冲
//   （`pulse_ok/pulse_tag`）的**消费者**做进 IQ（撤就绪 / 同拍压 fire；重醒 +
//   置 `pri_q` 绝对优先），但 core_top 一直把这两对信号恒接 0 ⇒ 整条机制是
//   死字段（`rtl/issue/openpif_iq.sv` 的 cxl/pulse 段永不触发）。
//   本模块是该两对信号的产生源，装在 `openpif_issue_top`（发射域）内，只消费
//   **已有**的发射口与完成广播，不新增任何跨块端口。
//
// 触发条件（唯一定义，规范条款见 backend.md §6.3）
//   只跟踪**可变延迟**生产者（固定延迟类的完成拍由构造决定，不可能违约）：
//     * VAR-LD  ：LSU load / AMO（`u.is_load`，`pred_lat` = PL_LOAD = 4）
//     * VAR-DIV ：DIV / REM（`u.fu == FU_DIV`，`pred_lat` = PL_DIV/PL_DIVW）
//   deadline = 发射拍 + `pred_lat` + `DL_MARGIN`（留写回仲裁余量）。
//     1. deadline 拍**仍未看到**完成广播 ⇒ 生产者超期（L1D miss / 等 store 转发 /
//        nc / 除法慢于预测）⇒ 发 `cxl`：它还没产出真值，任何"已就绪"的消费者
//        都是推测落空的，撤就绪并且不许同拍离队；
//     2. 超期项日后终于写回（完成广播命中该 preg）⇒ 发 `pulse`：把它的消费者
//        重醒并给**绝对优先**（下一拍抢发射口）——这批项已等过整个 miss，是
//        分区里最该先走的。
//   没超期就完成的项**不发 pulse**（"无 replay 条件时 pulse=0"）。
//
// 完成广播口径（int 域，按目的 preg 匹配，与 IQ 唤醒同一编号空间）
//   * VAR-LD ：wb lane5（LSU 整数**写 PRF** 的那一拍；L1D 命中 / refill / AMO /
//               FPU 整数结果都走它）；
//   * VAR-DIV：wb lane4（MDU 写回）。
//   刻意**不含** `e2_wb_*`（load-use 3→2 的 E2 早写回）：那是"当拍 + 前递数据"的
//   同拍唤醒源（IQ 的 `ely`），不是 PRF 写事件。把 E2 当完成会（a）让命中项提前
//   出表、（b）把超期项的"重醒"提前一拍落成**寄存 rdy**，消费者下一拍读 PRF 时
//   数据还没写进去 ⇒ 读到陈旧值（2026-12-11 实测：cache_pressure 的 4 KiB 步长
//   回读段因此 bad_stride）。E2 晚于 deadline 的项由随后的 w5 兜住。
//   fp 写口（lane6/7）是 8 b 号段零扩到 9 b，与 int 号段会碰撞 ⇒ 不参与匹配。
//
// 同拍多请求的优先级（规范条款，§6.3「多请求仲裁」）
//   * cancel 口与 pulse 口**相互独立**，可同拍各出一条（IQ 侧先写 cancel 再写
//     pulse，故同 tag 时 pulse 胜出；本模块按构造保证同一项不会同拍两者都发）；
//   * 同一个口有多条候选时：**rob_tag 最老优先**（程序序，8 b 环绕差
//     `$signed(a-b) < 0`，与 IQ 的 `older()` / exec 的 `rob_younger()` 同口径），
//     同龄（同一 rob_tag 不可能有两条在飞项）退化为**最低槽号**；
//   * flush 拍不发 cancel（被重定向的项马上出表，撤就绪无意义且会遮住真正的
//     重定向清窗）。
//
// 边界与不变量
//   * `tag != 0`：目的为 x0（preg 0）的项不入表、不发广播。tag 0 会命中"源恒
//     就绪"的表项，把它撤成 not-ready 之后再也不会有唤醒 ⇒ 死锁。
//   * flush 清项：`!(rob_older(item, flush_tag))`（本项就是被重定向的那条，或比它
//     年轻）⇒ 该项永不写回，必须同步丢弃；同时也保证不会有陈旧 tag 的晚脉冲。
//   * 表满（PEND_D）时新项不入表（`evt_ovf_o` 计数）、超期后既无写回也无 flush
//     的残留项在 `LIFE_MAX` 拍后兜底淘汰（`evt_drop_o` 计数）。两种丢弃都只丢
//     "优先级提示"，不影响正确性：完成广播本身才是唤醒的权威通道。
//   * 超期项的完成与更老项同拍时，只有最老的拿到 pulse 口；落选项本拍即出表
//     （它的唤醒已由同拍完成广播给出，pulse 不承载活性）。
//   * 入表用的是**真实发射** `fire_i`（`openpif_issue_top` 的
//     `issue_fire = sel_valid ∧ issue_ready ∧ ¬cxl_fire`，与 `openpif_iq` 的
//     `issue_fire` 同口径）：同拍被 cancel 撤回（`cxl_fire`）的口**不建项**。
//     早先版本直接接 `grant ∧ ready`，会把"本拍其实没离队"的项记成在飞生产者，
//     之后它的 dst 会收到一次假 cancel；那条路径并不"不可达"（派发期
//     `src_ready` 快照本身就可以让消费者看起来 ready），只是当时没有断言盯着。
//     现由 SIM 断言 A6 守这条耦合（见下）。
//
// 观测
//   `evt_cancel_o` / `evt_replay_o` / `evt_drop_o` / `evt_ovf_o` 是 1 拍脉冲/电平，
//   供 PMU 或波形使用；`QY_RPL_DBG` 打开时在仿真结束打印累计计数（面积 0）。
//
// @spec-ref spec/design/microarch/backend.md §6.3（三级 replay 与源定义）
// @spec-ref spec/design/microarch/backend.md §6.1（VAR-LD / VAR-DIV 行）
// @spec-ref spec/design/microarch/backend.md §3.2（`replay_pri` / 选择性条款）
// @spec-invariant pulse 只在"该项已 cancel 且本拍看到完成广播"时产生。
// @spec-invariant cancel/pulse 的 tag 恒非 0，且同一项不会同拍既 cancel 又 pulse。
// @spec-invariant 入表口径 = IQ 的真实发射（`sel_valid ∧ issue_ready ∧ ¬cxl_fire`），
//   被 cancel 撤回的口不得留下跟踪项。
// @agent-caution 不要用 `lsu_replay_valid/tag` 当源：LSU **确实**驱动它们
//   （`rtl/lsu/openpif_lsu_l2.svh:107-108`：`replay_valid_o = lq_rpl_v`、
//   `replay_tag_o = lq_rd_entry.rob_tag`；core_top 也从 `u_lsu` 的
//   `replay_valid_o/replay_tag_o` 接进来），但本设计**刻意不消费**：它是 LQ 的
//   重发**请求**，比数据返回早若干拍，直接当 pulse 会在数据未到时提前唤醒消费者
//   （I-BE03，实测致 l2cmo crt0 停摆 984/39376 拍）。故 pulse 的唯一源是本模块。
// @agent-caution `pred_lat` 是本模块唯一的 deadline 口径。派发侧把它改成"乐观值"
//   会让 cancel 提前；只要完成广播仍在 deadline 内到达就不发 cancel（累计观察
//   不是单点采样），但把 deadline 调到 **0** 会退化成"每项都 replay"。

module openpif_replay_ctl
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
#(
    // 0 = 端口恒 0（对照/回退构建；`issue_top` 的 `QY_RPL_NO_SRC` 宏走这里）
    parameter bit EN        = 1'b1,
    // 在飞跟踪窗。相等 MSHR_D=16：L1D 同时最多 16 个 miss 在飞（§6.3-3），
    // 每个 miss 从发射到 refill 都要占一项。
    parameter int PEND_D    = 16,
    // deadline 余量：pred_lat 是"最快完成拍"，写回还要过 wb 仲裁/去重/年龄屏蔽。
    // 命中路径的完成广播（`wb_valid[5]` 写 PRF 拍）实测落在 发射拍+4..+5，
    // 故 deadline 取 `pred_lat + 3`（VAR-LD = 7 拍）留 2 拍余量；固定延迟类不入表。
    parameter int DL_MARGIN = 3,
    // 超期项兜底淘汰（只丢提示，不影响正确性）。必须 < 128：deadline 的
    // "到点"判据用 8 b 环绕有符号差，可用区间是 [-128, 127]。
    // 取 120：`cache_pressure` 里 L1D miss 的 refill 常超过 56 拍（L2/BIU 排队），
    // 56 拍会把大量仍会写回的项提前丢掉（实测 drop 54 / cancel 76）。
    parameter int LIFE_MAX  = 120
) (
    input  logic                          clk_i,
    input  logic                          rst_n,
    // ---- 发射口（issue_top 的 `grant_masked & ready_masked` / `issue_uop_o`）----
    input  logic [7:0]                    fire_i,
    input  openpif_types_pkg::uop_t [7:0] fire_uop_i,
    // ---- 完成广播（int 域；与 IQ 唤醒同一 preg 编号空间）---------------------
    input  logic                          lsu_wb_valid_i,   // wb lane5
    input  logic [8:0]                    lsu_wb_tag_i,
    input  logic                          mdu_wb_valid_i,   // wb lane4
    input  logic [8:0]                    mdu_wb_tag_i,
    // ---- 重定向 ------------------------------------------------------------
    input  logic                          flush_valid_i,
    input  logic [7:0]                    flush_tag_i,
    // ---- 到 IQ 的 replay 广播 ----------------------------------------------
    output logic                          pulse_ok_o,
    output logic [8:0]                    pulse_tag_o,
    output logic                          cxl_ok_o,
    output logic [8:0]                    cxl_tag_o,
    // ---- 观测 --------------------------------------------------------------
    output logic                          evt_cancel_o,
    output logic                          evt_replay_o,
    output logic                          evt_drop_o,
    output logic                          evt_ovf_o
);

`ifdef QY_RPL_NO_CANCEL
  localparam bit DO_CXL = 1'b0;
`else
  localparam bit DO_CXL = 1'b1;
`endif
`ifdef QY_RPL_NO_PULSE
  localparam bit DO_PLS = 1'b0;
`else
  localparam bit DO_PLS = 1'b1;
`endif
  // 负向注入开关（只给 run.sh 的 `MUT=cxl-guard-off` 用）：摘掉 cancel 候选的
  // "本拍没有完成 / 没有被 flush" 守门 ⇒ A5 断言必须亮，证明它有鉴别力。
`ifdef QY_RPL_MUT_NO_CXL_GUARD
  localparam bit CXL_GUARD = 1'b0;
`else
  localparam bit CXL_GUARD = 1'b1;
`endif
  localparam int PEND_W = (PEND_D > 1) ? $clog2(PEND_D) : 1;
  localparam int TIME_W = 8;
  localparam logic [TIME_W-1:0] DL_M   = TIME_W'(DL_MARGIN);
  localparam logic [TIME_W-1:0] LIFE_M = TIME_W'(LIFE_MAX);

  // 程序序比较（与 openpif_iq 的 `older()`、exec 的 `rob_younger()` 同口径）：
  // 先截到 8 b 再解释为有符号，零扩展后相减会退化成无符号比较。
  function automatic logic rob_older(input logic [7:0] a, input logic [7:0] b);
    return $signed(a - b) < 0;
  endfunction

  // 可跟踪项 = 可变延迟生产者 + 有目的 preg + 有 deadline。
  // `pred_lat == 0` 表示派发没给延迟口径（本树只出现在 TB 的手搓 uop 上）。
  // uop_t 其余字段（imm/pc/src_* 等）在本模块不参与 ⇒ 局部豁免（不是遗漏字段）。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic track_uop(input openpif_types_pkg::uop_t u);
    // LOAD-FP（`is_fp`）走 FP PRF 写口（lane7 / fw1）——本模块只接 lane5/4 的
    //   整数完成广播；且 FP preg 号段与 int 同号会误撤 int 消费者就绪。对比：
    //   m2_fp 的 flw 目的 fp preg 43 对 tag27 的 int preg 43 发假 cancel，撤掉
    //   后续 fmv.w.x 的源就绪并永久死锁（实测）。
    return EN && u.valid && (u.dst_preg[0] != 9'd0) && (u.pred_lat != 4'd0) &&
           ((u.is_load && !u.is_fp) || (u.fu == FU_DIV));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 表内状态 ----------------------------------------------------------
  logic [PEND_D-1:0]      vld_q;    // 有效
  logic [PEND_D-1:0]      cxl_q;    // 已发过 cancel（等晚到的完成广播发 pulse）
  logic [PEND_D-1:0]      div_q;    // 1 = VAR-DIV（完成走 wb lane4），0 = VAR-LD
  logic [PEND_D-1:0][8:0] tag_q;    // 目的 preg
  logic [PEND_D-1:0][7:0] rt_q;     // 程序序键（rob_tag）：仲裁 + flush 清项
  logic [PEND_D-1:0][TIME_W-1:0] exp_q;   // deadline 的绝对时刻
  logic [TIME_W-1:0]      now_q;    // 自由计数器（deadline/淘汰都按绝对时刻比对）

  // ---- 组合判据 ----------------------------------------------------------
  logic [PEND_D-1:0] cmpl;       // 本拍完成广播命中
  logic [PEND_D-1:0] dl_hit;     // deadline 已到（含"到了但没抢到 cancel 口"的补发）
  logic [PEND_D-1:0] fkill;      // 本拍被 flush 杀掉
  logic [PEND_D-1:0] dropn;      // 兜底淘汰
  logic [PEND_D-1:0] freen;      // 本拍出表（完成 / flush / 淘汰）
  logic [PEND_D-1:0] cxl_cand;   // cancel 候选（deadline 到点且未见完成）
  logic [PEND_D-1:0] pls_cand;   // pulse 候选（已 cancel 且本拍完成）

  always_comb begin
    for (int i = 0; i < PEND_D; i++) begin
      cmpl[i] = vld_q[i] && (tag_q[i] != 9'd0) &&
                (div_q[i] ? (mdu_wb_valid_i && (mdu_wb_tag_i == tag_q[i]))
                          : (lsu_wb_valid_i && (lsu_wb_tag_i == tag_q[i])));
      // deadline 到达用 8 b 环绕有符号差（`LIFE_MAX < 128` 保证区间无歧义）：
      // 到点即可 cancel，不要求"恰好那一拍"——同拍有两条到点时只有最老的抢到
      // cancel 口，落选项下一拍补发（`cxl_q` 保证每项只 cancel 一次）。
      dl_hit[i] = vld_q[i] && ($signed(now_q - exp_q[i]) >= 8'sd0);
      fkill[i]  = vld_q[i] && flush_valid_i && !rob_older(rt_q[i], flush_tag_i);
      dropn[i]  = vld_q[i] && (now_q == (exp_q[i] + LIFE_M));
      freen[i]  = vld_q[i] && (cmpl[i] || fkill[i] || dropn[i]);
      // cancel：到点、还没 cancel、本拍**没有**完成广播（同拍完成 ⇒ 命中路径，
      //   不违约），且不在 flush 拍。
      cxl_cand[i]   = DO_CXL && dl_hit[i] && !cxl_q[i] &&
                      !(CXL_GUARD && (cmpl[i] || fkill[i]));
      // pulse：只给"已经 cancel 过"的项——超期才是 replay，正常完成不算。
      pls_cand[i]   = DO_PLS && vld_q[i] && cxl_q[i] && cmpl[i];
    end
  end

  // ---- 入表（每拍最多 2 条 load + 1 条 DIV；按端口序找最低空槽）------------
  logic [PEND_D-1:0]      alloc_v;
  logic [PEND_D-1:0][8:0] alloc_tag;
  logic [PEND_D-1:0][7:0] alloc_rt;
  logic [PEND_D-1:0][TIME_W-1:0] alloc_exp;
  logic [PEND_D-1:0]      alloc_div;
  logic [PEND_D-1:0]      slot_free;
  logic                   ovf;

  always_comb begin
    slot_free = '0;
    for (int i = 0; i < PEND_D; i++) slot_free[i] = !vld_q[i] || freen[i];
    alloc_v   = '0;
    alloc_tag = '0;
    alloc_rt  = '0;
    alloc_exp = '0;
    alloc_div = '0;
    ovf       = 1'b0;
    for (int p = 0; p < 8; p++) begin
      if (fire_i[p] && track_uop(fire_uop_i[p])) begin
        automatic logic              found = 1'b0;
        automatic logic [PEND_W-1:0] idx   = '0;
        for (int i = 0; i < PEND_D; i++) begin
          if (slot_free[i] && !found) begin
            found = 1'b1;
            idx   = PEND_W'(i);
          end
        end
        if (found) begin
          alloc_v[idx]   = 1'b1;
          alloc_tag[idx] = fire_uop_i[p].dst_preg[0];
          alloc_rt[idx]  = fire_uop_i[p].rob_tag;
          alloc_exp[idx] = now_q + DL_M + TIME_W'(fire_uop_i[p].pred_lat);
          alloc_div[idx] = (fire_uop_i[p].fu == FU_DIV);
          slot_free[idx] = 1'b0;          // 同一拍后续 lane 不得复用该槽
        end else begin
          ovf = 1'b1;
        end
      end
    end
  end

  // ---- 仲裁：两口独立，各自"最老 rob_tag 优先，同龄取最低槽号" -------------
  logic              cxl_v;
  logic [PEND_W-1:0] cxl_sel;
  logic [8:0]        cxl_tag;
  logic [7:0]        cxl_rt;
  logic              pls_v;
  logic [PEND_W-1:0] pls_sel;
  logic [8:0]        pls_tag;
  logic [7:0]        pls_rt;

  always_comb begin
    automatic logic              cv   = 1'b0;
    automatic logic [7:0]        crt  = 8'hFF;
    automatic logic [PEND_W-1:0] cidx = '0;
    automatic logic [8:0]        ctag = 9'd0;
    automatic logic              pv   = 1'b0;
    automatic logic [7:0]        prt  = 8'hFF;
    automatic logic [PEND_W-1:0] pidx = '0;
    automatic logic [8:0]        ptag = 9'd0;
    for (int i = 0; i < PEND_D; i++) begin
      if (cxl_cand[i] && (!cv || rob_older(rt_q[i], crt))) begin
        cv   = 1'b1;
        crt  = rt_q[i];
        cidx = PEND_W'(i);
        ctag = tag_q[i];
      end
      if (pls_cand[i] && (!pv || rob_older(rt_q[i], prt))) begin
        pv   = 1'b1;
        prt  = rt_q[i];
        pidx = PEND_W'(i);
        ptag = tag_q[i];
      end
    end
    cxl_v   = cv;
    cxl_sel = cidx;
    cxl_rt  = crt;
    cxl_tag = ctag;
    pls_v   = pv;
    pls_sel = pidx;
    pls_rt  = prt;
    pls_tag = ptag;
  end

  // ---- 状态更新 ----------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      now_q <= '0;
      vld_q <= '0;
      cxl_q <= '0;
      div_q <= '0;
      tag_q <= '0;
      rt_q  <= '0;
      exp_q <= '0;
    end else begin
      now_q <= now_q + TIME_W'(1);
      // 1) 出表（完成 / flush / 淘汰）
      for (int i = 0; i < PEND_D; i++) begin
        if (freen[i]) begin
          vld_q[i] <= 1'b0;
          cxl_q[i] <= 1'b0;
        end
      end
      // 2) 入表（写胜：同拍"出表 + 入表"复用同一槽是该结构的设计意图）
      for (int i = 0; i < PEND_D; i++) begin
        if (alloc_v[i]) begin
          vld_q[i] <= 1'b1;
          cxl_q[i] <= 1'b0;
          div_q[i] <= alloc_div[i];
          tag_q[i] <= alloc_tag[i];
          rt_q[i]  <= alloc_rt[i];
          exp_q[i] <= alloc_exp[i];
        end
      end
      // 3) cancel 记账（写胜：与 1)/2) 按构造互斥——候选槽既不 freen 也不空）
      if (cxl_v) cxl_q[cxl_sel] <= 1'b1;
    end
  end

  assign cxl_ok_o     = cxl_v;
  assign cxl_tag_o    = cxl_tag;
  assign pulse_ok_o   = pls_v;
  assign pulse_tag_o  = pls_tag;
  assign evt_cancel_o = cxl_v;
  assign evt_replay_o = pls_v;
  assign evt_drop_o   = |dropn;
  assign evt_ovf_o    = ovf;

`ifndef SYNTHESIS
  // ---- 契约断言（SIM；编号与 backend.md §6.3.4 对齐，A6 是与 IQ 的耦合）------
  // A1 一一对应：有 pulse 当且仅当存在"已 cancel 且本拍完成"的项。
  // A2 方向：无到点项 ⇒ 无 cancel；未 cancel 过的项 ⇒ 无 pulse。
  // A3 优先级：被选中的 tag 不得有更老的候选（cancel / pulse 各一套）。
  // A4 互斥：同一 tag 不同拍既 cancel 又 pulse；两端口 tag 恒非 0。
  // A5 cancel 项本拍不得同时有完成广播 / 已被 flush（只对"超期且仍未完成"的项）。
  // A6 耦合：cancel 拍上的 fire 项不得消费被 cancel 的 preg —— `issue_top` 的
  //    `cxl_fire` 压火使 `fire_i` 已是"真实发射"，本断言盯住这条口径。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      // SIM 断言无状态，复位分支留空（与主状态机同一条复位口径，避免
      // lint 的 SYNCASYNCNET 检项：rst_n 在本模块只作异步复位使用）。
    end else begin
      if (pls_v !== (|pls_cand))
        $error("OPENPIF_RPL: pulse 与候选集不一致 (pulse=%0b cand=%0b)", pls_v, |pls_cand);
      if (cxl_v !== (|cxl_cand))
        $error("OPENPIF_RPL: cancel 与候选集不一致 (cxl=%0b cand=%0b)", cxl_v, |cxl_cand);
      if (cxl_v && (cxl_tag == 9'd0))
        $error("OPENPIF_RPL: cancel tag=0（x0 目的不得入表）");
      if (pls_v && (pls_tag == 9'd0))
        $error("OPENPIF_RPL: pulse tag=0（x0 目的不得入表）");
      if (cxl_v && pls_v && (cxl_tag == pls_tag))
        $error("OPENPIF_RPL: 同一 tag 同拍 cancel+pulse rt=%0d", cxl_rt);
      if (cxl_v) begin
        for (int i = 0; i < PEND_D; i++) begin
          if (cxl_cand[i] && (PEND_W'(i) != cxl_sel) && rob_older(rt_q[i], cxl_rt))
            $error("OPENPIF_RPL: cancel 违反最老优先 sel_rt=%0d cand_rt=%0d",
                   cxl_rt, rt_q[i]);
        end
      end
      if (pls_v) begin
        for (int i = 0; i < PEND_D; i++) begin
          if (pls_cand[i] && (PEND_W'(i) != pls_sel) && rob_older(rt_q[i], pls_rt))
            $error("OPENPIF_RPL: pulse 违反最老优先 sel_rt=%0d cand_rt=%0d",
                   pls_rt, rt_q[i]);
        end
      end
      // A5：本拍被 cancel 的项必须仍活着、且本拍没有完成广播 / 没有被 flush。
      if (cxl_v && (cmpl[cxl_sel] || fkill[cxl_sel]))
        $error("OPENPIF_RPL: 给已完成/已 flush 的项发 cancel slot=%0d", cxl_sel);
      // A2 方向：cancel 只能来自"到点且还没 cancel 过"的项。
      if (cxl_v && (!dl_hit[cxl_sel] || cxl_q[cxl_sel]))
        $error("OPENPIF_RPL: cancel 来自未到点/已 cancel 的项 slot=%0d", cxl_sel);
      // A2 方向：pulse 项必须确实已 cancel 过。
      if (pls_v && !cxl_q[pls_sel])
        $error("OPENPIF_RPL: 未 cancel 的项发 pulse slot=%0d", pls_sel);
      // A6：`fire_i` 是 IQ 的真实发射（含 cxl_fire 压火）⇒ 本拍被 cancel 的 preg
      //   不可能出现在任何 fire 项的整数域源里。域比较与 IQ 的 fp*_q 同源。
      if (cxl_v) begin
        for (int p = 0; p < 8; p++) begin
          for (int s = 0; s < 3; s++) begin
            if (fire_i[p] &&
                !openpif_types_pkg::src_is_fp(fire_uop_i[p].fu, fire_uop_i[p].fp_op,
                                              s, fire_uop_i[p].is_fp,
                                              fire_uop_i[p].is_store) &&
                (fire_uop_i[p].src_preg[s] == cxl_tag))
              $error("OPENPIF_RPL: cancel 拍仍 fire 了消费该 preg 的项 preg=%0h port=%0d",
                     cxl_tag, p);
          end
        end
      end
    end
  end

  // ---- QY_RPL_DBG：事件计数与结束摘要（面积 0；只在带宏的仿真构建里存在）----
`ifdef QY_RPL_DBG
  int dbg_cancel = 0;
  int dbg_replay = 0;
  int dbg_drop   = 0;
  int dbg_ovf    = 0;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      dbg_cancel <= 0;
      dbg_replay <= 0;
      dbg_drop   <= 0;
      dbg_ovf    <= 0;
    end else begin
      if (cxl_v)   dbg_cancel <= dbg_cancel + 1;
      if (pls_v)   dbg_replay <= dbg_replay + 1;
      if (|dropn)  dbg_drop   <= dbg_drop + 1;
      if (ovf)     dbg_ovf    <= dbg_ovf + 1;
    end
  end
  final begin
    $display("[RPL] cancel=%0d replay=%0d drop=%0d ovf=%0d",
             dbg_cancel, dbg_replay, dbg_drop, dbg_ovf);
  end
`endif
`endif

endmodule
