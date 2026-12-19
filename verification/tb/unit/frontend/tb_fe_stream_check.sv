// tb_fe_stream_check.sv — 取指流检查器（verification/tb/core/fe_stream_check.sv）的定向用例
//
// 目的
//   钉住"跨 64 B 前半（stitch）"这一项的**两个方向**：
//     T1 合法放弃：F1 的 uBTB 预测 taken 把下一组带到别的行 ⇒ 挂起的前半不会再有
//        消费组来合并，检查器必须**不报** stitch-lost（旧实现在这里误报，见
//        hp10 `st_pend=1 st_pc=0x3be` + F1 taken 跳走的那一拍）。
//     T2 真丢交付：顺序流跳过前半（中间只有一次 fence 解释的不连续，没有 taken
//        跳走）⇒ 仍必须报 stitch-lost。
//     T3 正常合并：后继组以 `st_pc` 为 lane0 交付该前半 ⇒ 不报，且挂起项被消费。
//   以及白名单（fence.i 重取 / loop 旁路）与 I-175 反例守卫的两个方向：
//     T4 fence.i 发放的 credit 隔多拍后被 F1 组消费 ⇒ 不报、guard 不报
//        （ACT 全量 115 例 `fe_chk-guard` 的回归：旧守卫用"2 拍内有 loop 事件"
//         做代理，把 fence 造成的合法断点判成滥用）。
//     T5 过期 credit（上一组之后没有新事件）⇒ 主检查被白名单放行，但 guard 必须报。
//     T6 完全没有 credit 的 F1 断点 ⇒ 主检查必须照旧报 `f1-group`。
//     T7 取指 fault 占位条目（pc 真实、len 是占位值）⇒ 游标置"未知"而不是 pc+2
//        （ACT 全量 18 例 `fe_chk-stream` 的回归）。
//
// 用法（由 run.sh 调用）
//   ./obj_dir/Vtb_fe_stream_check        ← 自检 + 三个场景
//   退出码 0 = 全部 PASS；非 0 = FAIL（打印 FAIL 的行数）。
//
// 说明
//   * DUT 用 #(.FATAL(1'b0)) 实例化：T2 要**期待**一条违规，而 $error 在仿真器里
//     等价于断言失败并停机，同一进程里没法继续驱动下一场景。检查器把"计数/打印"
//     与"是否 fatal"分开，这里读 viol_n / last_viol_tag 判定，检查器本身的判定
//     逻辑一行未改。
//   * 只驱动检查器的输入，不接真实前端：每个场景自己给出 F1 组 / 写块 / 对齐
//     扫描的"拍序列"。
`timescale 1ns/1ps

module tb_fe_stream_check
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
;

  localparam int MAXW = 4096;

  logic clk_i   = 1'b0;
  logic rst_n_i = 1'b0;
  always #5 clk_i = ~clk_i;

  // ---- 驱动信号（每拍由 tb 先清零再赋值）--------------------------------
  logic                        f1_acc, f1_bt, f1_loop_hit;
  logic [VA_W-1:0]             f1_pc, f1_btgt;
  logic [6:0]                  f1_bytes;
  logic                        al_ld, al_bt, al_more, w_stitch_valid;
  logic                        al_fault;
  logic [3:0]                  al_cnt;
  logic [FETCH_INST-1:0][VA_W-1:0] al_lane_pc;
  logic [FETCH_INST-1:0][1:0]      al_lane_len;
  logic [VA_W-1:0]             al_bpc, w_stitch_pc;
  logic                        wr_valid, wr_ready, loop_wr;
  logic [3:0]                  wr_cnt;
  logic [FETCH_INST-1:0][VA_W-1:0] wr_pc;
  logic [FETCH_INST-1:0][1:0]      wr_len;
  logic [FETCH_INST-1:0]           wr_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] wr_ptgt;
  logic [FETCH_INST-1:0][2:0]      wr_ftq;
  logic [FETCH_INST-1:0]           wr_exc;
  logic                        e1_valid, trap_valid, fence_i, f3_redir, flush;
  logic [VA_W-1:0]             e1_pc, trap_pc, f3_redir_pc;
  logic                        f3_align, f3_sel, f3_need_redir, f3_lat;
  logic [VA_W-1:0]             f3_pc, f3_sel_pc, f3_sel_tgt;
  logic [1:0][15:0]            f3_bm;
  logic [3:0]                  f3_dir;
  logic [3:0][1:0]             f3_slots;
  logic                        stitch_valid;
  logic [VA_W-1:0]             stitch_pc;

  openpif_fe_stream_check #(.FATAL(1'b0)) dut (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .f1_acc_i         (f1_acc),
      .f1_pc_i          (f1_pc),
      .f1_bytes_i       (f1_bytes),
      .f1_bt_i          (f1_bt),
      .f1_btgt_i        (f1_btgt),
      .f1_loop_hit_i    (f1_loop_hit),
      .al_ld_i          (al_ld),
      .al_cnt_i         (al_cnt),
      .al_lane_pc_i     (al_lane_pc),
      .al_lane_len_i    (al_lane_len),
      .al_bt_i          (al_bt),
      .al_bpc_i         (al_bpc),
      .al_more_i        (al_more),
      .al_fault_i       (al_fault),
      .w_stitch_valid_i (w_stitch_valid),
      .w_stitch_pc_i    (w_stitch_pc),
      .wr_valid_i       (wr_valid),
      .wr_ready_i       (wr_ready),
      .wr_cnt_i         (wr_cnt),
      .wr_pc_i          (wr_pc),
      .wr_len_i         (wr_len),
      .wr_ptaken_i      (wr_ptaken),
      .wr_ptgt_i        (wr_ptgt),
      .wr_ftq_i         (wr_ftq),
      .wr_exc_i         (wr_exc),
      .loop_wr_i        (loop_wr),
      .e1_valid_i       (e1_valid),
      .e1_pc_i          (e1_pc),
      .trap_valid_i     (trap_valid),
      .trap_pc_i        (trap_pc),
      .fence_i          (fence_i),
      .f3_redir_i       (f3_redir),
      .f3_redir_pc_i    (f3_redir_pc),
      .flush_i          (flush),
      .f3_align_i       (f3_align),
      .f3_sel_i         (f3_sel),
      .f3_need_redir_i  (f3_need_redir),
      .f3_lat_i         (f3_lat),
      .f3_pc_i          (f3_pc),
      .f3_sel_pc_i      (f3_sel_pc),
      .f3_sel_tgt_i     (f3_sel_tgt),
      .f3_bm_i          (f3_bm),
      .f3_dir_i         (f3_dir),
      .f3_slots_i       (f3_slots),
      .stitch_valid_i   (stitch_valid),
      .stitch_pc_i      (stitch_pc)
  );

  int pass_n = 0;
  int fail_n = 0;

  task automatic chk(input string what, input logic cond);
    if (cond) pass_n = pass_n + 1;
    else begin
      fail_n = fail_n + 1;
      $display("  FAIL: %s", what);
    end
  endtask

  // 本拍所有输入清零（随后按场景赋值）
  task automatic clr();
    f1_acc = 1'b0; f1_bt = 1'b0; f1_loop_hit = 1'b0;
    f1_pc = '0; f1_btgt = '0; f1_bytes = 7'd64;
    al_ld = 1'b0; al_bt = 1'b0; al_more = 1'b0; al_cnt = 4'd0; al_fault = 1'b0;
    al_bpc = '0; w_stitch_valid = 1'b0; w_stitch_pc = '0;
    wr_valid = 1'b0; wr_ready = 1'b1; loop_wr = 1'b0; wr_cnt = 4'd0;
    e1_valid = 1'b0; e1_pc = '0; trap_valid = 1'b0; trap_pc = '0;
    fence_i = 1'b0; f3_redir = 1'b0; f3_redir_pc = '0; flush = 1'b0;
    f3_align = 1'b0; f3_sel = 1'b0; f3_need_redir = 1'b0; f3_lat = 1'b0;
    f3_pc = '0; f3_sel_pc = '0; f3_sel_tgt = '0;
    f3_bm = '0; f3_dir = '0; f3_slots = '0;
    stitch_valid = 1'b0; stitch_pc = '0;
    for (int i = 0; i < FETCH_INST; i++) begin
      al_lane_pc[i]  = '0; al_lane_len[i] = 2'd0;
      wr_pc[i]       = '0; wr_len[i]      = 2'd0;
      wr_ptaken[i]   = 1'b0; wr_ptgt[i]   = '0; wr_ftq[i] = 3'd0;
      wr_exc[i]      = 1'b0;
    end
  endtask

  // 一拍：本拍输入已就绪 → 等一个上升沿 → 检查器完成本拍采样
  task automatic tick();
    @(posedge clk_i);
    #1;
  endtask

  // 每个场景独立复位：清掉上一场景的流游标 / 重定向队列 / 违规计数（检查器的
  // reset 分支本来就做这些），场景之间才不会互相解释。
  task automatic reset_chk();
    rst_n_i = 1'b0;
    clr();
    tick();
    tick();
    rst_n_i = 1'b1;
    clr();
    tick();
  endtask

  // 只登记一个挂起的跨 64 B 前半（对应 fetch_pipe 的 F4 装载拍；写口在下一拍）
  task automatic stitch_set(input logic [VA_W-1:0] pc);
    clr();
    w_stitch_valid = 1'b1;
    w_stitch_pc    = pc;
    tick();
  endtask

  // 一个 ibuf 写块：pc/len 从数组按 cnt 给出
  task automatic write_block(input int n, input logic [VA_W-1:0] pc0,
                             input logic [VA_W-1:0] pc1, input logic [VA_W-1:0] pc2,
                             input logic [1:0] len0, input logic [1:0] len1,
                             input logic [1:0] len2);
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'(n);
    wr_pc[0] = pc0; wr_len[0] = len0;
    wr_pc[1] = pc1; wr_len[1] = len1;
    wr_pc[2] = pc2; wr_len[2] = len2;
    tick();
  endtask

  localparam logic [VA_W-1:0] A_3B2 = VA_W'(64'h0000_0000_8000_03b2);
  localparam logic [VA_W-1:0] A_3B4 = VA_W'(64'h0000_0000_8000_03b4);
  localparam logic [VA_W-1:0] A_3B6 = VA_W'(64'h0000_0000_8000_03b6);
  localparam logic [VA_W-1:0] A_3B8 = VA_W'(64'h0000_0000_8000_03b8);
  localparam logic [VA_W-1:0] A_3BA = VA_W'(64'h0000_0000_8000_03ba);
  localparam logic [VA_W-1:0] A_3BE = VA_W'(64'h0000_0000_8000_03be);
  localparam logic [VA_W-1:0] A_3C0 = VA_W'(64'h0000_0000_8000_03c0);
  localparam logic [VA_W-1:0] A_3C4 = VA_W'(64'h0000_0000_8000_03c4);
  localparam logic [VA_W-1:0] A_800 = VA_W'(64'h0000_0000_8000_0800);
  localparam logic [VA_W-1:0] A_840 = VA_W'(64'h0000_0000_8000_0840);
  localparam logic [VA_W-1:0] A_880 = VA_W'(64'h0000_0000_8000_0880);
  localparam logic [VA_W-1:0] A_900  = VA_W'(64'h0000_0000_8000_0900);
  localparam logic [VA_W-1:0] A_1000 = VA_W'(64'h0000_0000_8000_1000);

  // 一个 F1 组（只驱动 F1 边界检查用到的输入）
  task automatic f1_grp(input logic [VA_W-1:0] pc, input logic [6:0] bytes);
    clr();
    f1_acc = 1'b1; f1_pc = pc; f1_bytes = bytes;
    tick();
  endtask

  // ---- 场景 --------------------------------------------------------------
  // T1：stitch 挂起 → F1 taken 预测把下一组带到 0x800 → 后续写块从 0x800 开始。
  //     期望：不报违规，且挂起项被放弃。
  task automatic t1_legal_taken_drop();
    int v0;
    $display("[T1] F1 taken 跨行：挂起 stitch 应被合法放弃（不报 stitch-lost）");
    reset_chk();
    v0 = dut.viol_n;
    // c1: 写块 0x3b2/0x3b4/0x3b6，组内最后一条预测 taken → 0x800（顺序流在 0x3be
    //     处还留着一个跨 64 B 前半）。
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd3;
    wr_pc[0] = A_3B2; wr_len[0] = 2'd2;
    wr_pc[1] = A_3B4; wr_len[1] = 2'd2;
    wr_pc[2] = A_3B6; wr_len[2] = 2'd2;
    wr_ptaken[2] = 1'b1; wr_ptgt[2] = A_800;
    tick();
    // c2: 装载拍：行尾前半 0x3be 进 stitch 寄存器
    stitch_set(A_3BE);
    chk("T1 前置：stitch 已挂起", dut.st_pend == 1'b1);
    // c3: F1 采信该 taken 预测（下一组 = 0x800，不是消费行 0x3c0）
    clr();
    f1_acc = 1'b1; f1_pc = A_3B8; f1_bytes = 7'd8;
    f1_bt = 1'b1; f1_btgt = A_800;
    tick();
    chk("T1 挂起 stitch 被放弃", dut.st_pend == 1'b0);
    // c4: 跳转目标的第一块（流从 0x800 继续）——不得因此报 stitch-lost
    write_block(1, A_800, '0, '0, 2'd2, 2'd2, 2'd2);
    chk("T1 不报 stitch-lost", dut.viol_n == v0);
  endtask

  // T2：stitch 挂起 → 顺序流跳过前半（只有一次 fence 解释的不连续）→ 必须报
  //     stitch-lost。这是"真丢交付"，检查器不能因为 T1 的放宽而放过。
  task automatic t2_genuine_loss();
    int v0;
    $display("[T2] 消费行整块丢掉前半：必须仍报违规（真丢交付不得被放过）");
    reset_chk();
    v0 = dut.viol_n;
    // c1: 顺序推进到行尾前半 0x3be
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd3;
    wr_pc[0] = A_3B2; wr_len[0] = 2'd2;
    wr_pc[1] = A_3B4; wr_len[1] = 2'd2;
    wr_pc[2] = A_3B6; wr_len[2] = 2'd2;
    tick();
    stitch_set(A_3BE);
    chk("T2 前置：stitch 已挂起", dut.st_pend == 1'b1);
    write_block(1, A_3B8, '0, '0, 2'd2, 2'd2, 2'd2);
    // c4: 消费行的块从 0x3c0 起（**没有**合并 0x3be 那条指令）⇒ 真丢交付
    write_block(2, A_3C0, A_3C4, '0, 2'd0, 2'd2, 2'd2);
    // 两条都该报：lane0 的 pc 没接上前半的后继（uop-stream），lane1 直接越过前半
    // （stitch-lost）。这才是"真丢交付"的完整证据。
    chk("T2 真丢交付仍报违规（uop-stream + stitch-lost）", dut.viol_n == v0 + 2);
    chk("T2 末条 tag = stitch-lost", dut.last_viol_tag == "stitch-lost");
  endtask

  // T2b：`stitch-lost` 这条检查本身仍然活着 —— 已交付的 taken 分支把流带走、
  //      跳过了挂起前半（不是在 F1 预测阶段放弃），必须报 stitch-lost。
  task automatic t2b_stitch_lost_alive();
    int v0;
    $display("[T2b] 已交付 taken 跳过前半：stitch-lost 检查仍生效");
    reset_chk();
    v0 = dut.viol_n;
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd3;
    wr_pc[0] = A_3B2; wr_len[0] = 2'd2;
    wr_pc[1] = A_3B4; wr_len[1] = 2'd2;
    wr_pc[2] = A_3B6; wr_len[2] = 2'd2;
    tick();
    stitch_set(A_3BE);
    chk("T2b 前置：stitch 已挂起", dut.st_pend == 1'b1);
    // 本块 lane0 是已交付的 taken 分支：0x3ba → 0x3c4，lane1 = 0x3c4（越过 0x3be）
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd2;
    wr_pc[0] = A_3B8; wr_len[0] = 2'd2;
    wr_ptaken[0] = 1'b1;
    wr_ptgt[0]  = VA_W'(64'h0000_0000_8000_03c4);
    wr_pc[1] = A_3C4; wr_len[1] = 2'd2;
    tick();
    chk("T2b 报且只报一条违规", dut.viol_n == v0 + 1);
    chk("T2b 违规 tag = stitch-lost", dut.last_viol_tag == "stitch-lost");
  endtask

  // T3：正常合并 —— 后继组以 st_pc 为 lane0 交付前半 ⇒ 不报，挂起项被消费。
  task automatic t3_consume();
    int v0;
    $display("[T3] 后继组合并交付前半：不报违规");
    reset_chk();
    v0 = dut.viol_n;
    // c1: 写块 0x3ba (4 B) → 顺序后继 0x3be
    write_block(1, A_3BA, '0, '0, 2'd0, 2'd2, 2'd2);
    // c2: 装载拍：前半 0x3be 挂起
    stitch_set(A_3BE);
    chk("T3 前置：stitch 已挂起", dut.st_pend == 1'b1);
    // c3: 后继组 lane0 就是合并出来的整条指令（pc = 前半 pc）
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd2;
    wr_pc[0] = A_3BE; wr_len[0] = 2'd0;    // 0x3be (4 B) → 下一拍 0x3c2
    wr_pc[1] = VA_W'(64'h0000_0000_8000_03c2); wr_len[1] = 2'd2;
    tick();
    chk("T3 挂起项被消费", dut.st_pend == 1'b0);
    chk("T3 不报违规", dut.viol_n == v0);
  endtask

  // T4：fence.i 白名单 —— ACT 全量里 115 例 `fe_chk-guard` 的回归。
  //     fence.i 把取指拉回 fence 之后的 PC，检查器拿不到那个 PC，只能白名单一次；
  //     发放与消费之间可以隔很多拍（流水/停顿决定），旧守卫的"2 拍内有 loop 事件"
  //     前提不成立。这里 credit 由 fence 发放、隔 4 拍后才被 F1 组消费。
  task automatic t4_fence_credit_ok();
    int v0, g0;
    $display("[T4] fence.i 白名单：F1 组在 fence 之后重新对齐 ⇒ 不报（115 例 ACT 回归）");
    reset_chk();
    v0 = dut.viol_n; g0 = dut.guard_n;
    f1_grp(A_800, 7'd64);              // c1: 首个被采信的组（没有比对基准）
    clr(); fence_i = 1'b1; tick();     // c2: fence.i 发放 credit（来源 fence）
    chk("T4 前置：credit 已发放", dut.allow_any == 1);
    for (int i = 0; i < 4; i++) begin  // c3..c6: 流水空转
      clr(); tick();
    end
    f1_grp(A_1000, 7'd64);             // c7: 与 0x840 不连续，但 credit 晚于上一组
    chk("T4 fence credit 救下断点：不报 viol", dut.viol_n == v0);
    chk("T4 fence credit 不算滥用：guard 不报", dut.guard_n == g0);
    chk("T4 credit 已被消费", dut.allow_any == 0);
  endtask

  // T5（I-567 重做）：credit 的**事件窗口** —— 它只解释"发放之后第一个需要解释的
  //     F1 组边界"。若那一个边界本来就自洽（顺序/目标/jq 都能解释），credit 当场
  //     作废（`expired`），不允许留到后面去吞真断点：c4 的断点由**主检查**报红。
  //     判据只看事件顺序，与拍号无关（旧实现按 `f1_acc_cyc_q` 拍号判"过期"）。
  task automatic t5_credit_expires_then_primary_reports();
    int v0, g0;
    $display("[T5] credit 事件窗口：自洽组到来即作废，之后的断点由主检查报红（不看拍号）");
    reset_chk();
    v0 = dut.viol_n; g0 = dut.guard_n;
    f1_grp(A_800, 7'd64);              // c1
    clr(); fence_i = 1'b1; tick();     // c2: credit 发放
    chk("T5 前置：credit 已发放", dut.allow_any == 1);
    f1_grp(A_840, 7'd64);              // c3: 顺序后继 0x840 自洽 ⇒ credit 到期作废
    chk("T5 自洽组使 credit 作废（不是留到后面）", dut.allow_any == 0);
    chk("T5 作废计数 +1", dut.wl_exp_n == 1);
    f1_grp(A_1000, 7'd64);             // c4: 断点，已无 credit ⇒ 主检查报
    chk("T5 之后的断点由主检查报（不得被白名单遮住）", dut.viol_n == v0 + 1);
    chk("T5 报的是 f1-group", dut.last_viol_tag == "f1-group");
    chk("T5 不产生 guard（credit 已作废，不是滥用）", dut.guard_n == g0);
  endtask

  // T6：没有任何 credit 的 F1 断点 —— 主检查必须照旧报 f1-group。
  //     这条钉住"守卫改造没有削弱主检查"：白名单只在有 credit 时才生效。
  task automatic t6_no_credit_reports();
    int v0;
    $display("[T6] 无 credit 的 F1 断点：主检查必须报 f1-group");
    reset_chk();
    v0 = dut.viol_n;
    f1_grp(A_800, 7'd64);
    f1_grp(A_1000, 7'd64);
    chk("T6 报且只报一条", dut.viol_n == v0 + 1);
    chk("T6 tag = f1-group", dut.last_viol_tag == "f1-group");
  endtask

  // T7：取指 fault 占位条目（`wr_exc_i[0]`）—— Sv39 异常用例里 18 例
  //     `fe_chk-stream` 的回归。fe_align 为 fault 组只产生一条占位条目：
  //     pc = 组起始 PC（真实）、len 固定 2 B（**不是**指令长度）、inst = 0。
  //     游标因此不能推进到 pc+2（旧实现就是这么做的，于是"fault 之后再取指"被
  //     误判成空洞）；正确口径：pc 照旧比对，比对后游标置"未知"。
  task automatic t7_fault_entry_cursor();
    int v0;
    $display("[T7] 取指 fault 占位条目：游标不得按占位 len 推进");
    reset_chk();
    v0 = dut.viol_n;
    write_block(1, A_800, '0, '0, 2'd0, 2'd2, 2'd2);   // exp := 0x804
    clr(); trap_valid = 1'b1; trap_pc = A_1000; tick(); // trap 目标进 jq
    // fault 占位条目：pc = 组起始 PC（= trap 目标），len = 2 B 占位值
    clr();
    wr_valid = 1'b1; wr_ready = 1'b1; wr_cnt = 4'd1;
    wr_pc[0] = A_1000; wr_len[0] = 2'd2; wr_exc[0] = 1'b1;
    tick();
    chk("T7 fault 条目 pc 由 trap 解释（不报 uop-stream）", dut.viol_n == v0);
    chk("T7 fault 条目不推进游标（have_exp 清掉）", dut.have_exp == 1'b0);
    chk("T7 fault 条目计数", dut.fault_n == 1);
    // fault 之后的第一个真实块：pc 与占位值无关（旧实现会拿 0x1002 去比对）
    write_block(1, VA_W'(64'h0000_0000_8000_2000), '0, '0, 2'd0, 2'd2, 2'd2);
    chk("T7 fault 之后重新对齐：不报 uop-stream", dut.viol_n == v0);
    // 之后游标恢复正常：顺序后继 0x2004 必须被接受，跳走必须被报
    write_block(1, VA_W'(64'h0000_0000_8000_2004), '0, '0, 2'd0, 2'd2, 2'd2);
    chk("T7 重新对齐后顺序流不报", dut.viol_n == v0);
    write_block(1, VA_W'(64'h0000_0000_8000_3000), '0, '0, 2'd0, 2'd2, 2'd2);
    chk("T7 重新对齐后仍严格比对（跳走照报）", dut.viol_n == v0 + 1);
  endtask

  // T8：取指 fault 组（`al_fault`）只产出一条占位条目 ⇒ 不得参与 chunk-trunc/
  //     chunk-tail 检查。旧实现没有 `al_fault` 输入，于是 fault 组撞上 taken 预测
  //     时（m3_csr_cov c=3521）把占位 pc 与分支 pc 相比 ⇒ 假 chunk-tail，
  //     而且是否撞上取决于流水时序（任何无关时序改动都会改变结果）。
  task automatic t8_fault_group_not_chunk_checked();
    int v0;
    $display("[T8] 取指 fault 组：占位条目不得参与 chunk-tail/chunk-trunc（m3_csr_cov 回归）");
    reset_chk();
    v0 = dut.viol_n;
    // 非 fault 的同形状块：必须照旧报 chunk-tail（证明检查没被整体关掉）
    clr();
    al_ld = 1'b1; al_bt = 1'b1; al_more = 1'b0; al_cnt = 4'd1;
    al_lane_pc[0] = A_800; al_lane_len[0] = 2'd2; al_bpc = A_800 + 39'd12;
    tick();
    chk("T8 对照：非 fault 的早收尾照旧报 chunk-tail", dut.viol_n == v0 + 1);
    chk("T8 对照 tag = chunk-tail", dut.last_viol_tag == "chunk-tail");
    // fault 组：同样的形状，但 al_fault=1 ⇒ 不报
    clr();
    al_ld = 1'b1; al_fault = 1'b1; al_bt = 1'b1; al_more = 1'b0; al_cnt = 4'd1;
    al_lane_pc[0] = A_800; al_lane_len[0] = 2'd2; al_bpc = A_800 + 39'd12;
    tick();
    chk("T8 fault 组不报 chunk-tail", dut.viol_n == v0 + 1);
  endtask

  initial begin
    clr();
    // 复位（2 拍），随后放开
    rst_n_i = 1'b0;
    tick();
    tick();
    rst_n_i = 1'b1;
    tick();

    t1_legal_taken_drop();
    t2_genuine_loss();
    t2b_stitch_lost_alive();
    t3_consume();
    t4_fence_credit_ok();
    t5_credit_expires_then_primary_reports();
    t6_no_credit_reports();
    t7_fault_entry_cursor();
    t8_fault_group_not_chunk_checked();

    $display("TB tb_fe_stream_check: PASS %0d, FAIL %0d", pass_n, fail_n);
    if (fail_n != 0) $fatal(1, "tb_fe_stream_check failed");
    $finish;
  end

endmodule
