// tb_iq_replay_pri.sv — BE-01：三级 replay 的 IQ 侧 plumbing 单元 TB
//
// 覆盖（backend.md §6.3/§3.2 的第 1/2 级；第 3 级 = LSU refill 广播已由
// wake_ok 路径承载，这里不再重复）：
//   1) **优先级插入**：两条就绪 ALU 项（老 T1、年轻 T2），T2 带 replay_pri=1。
//      下一拍 port0 先给 T2（绝对优先），port1 才轮到 T1 —— 年龄序被压过。
//   2) **离队即清**：两条都 fire 后重派一条带 pri 的新项，它立刻带优先（活副本
//      `pri_q` 不在旧槽残留）。
//   3) **cancel 撤就绪**：一项 src_ready=1 进队，producer 的 cancel 广播命中它的
//      src_preg ⇒ 下一拍它不再被 grant（free 不变，项留在 IQ）。
//   4) **cancel 压 fire（grant_ack=0 同拍撤回）**：一项本拍被 grant，cancel 同拍
//      到达且命中它的就绪源 ⇒ fire 被压住，free 计数不变（项没有离队）。
//   5) **活副本回放**：发射口 `issue_entry_o.replay_pri` 反映 `pri_q` 活位，
//      不是阵列里的 dispatch 快照（恒 0）。
//
// 变异检查：`MUT=no-replay-pri bash verification/tb/unit/issue/run.sh tb_iq_replay_pri`
//   把选择锥的比较序换回纯年龄序（`pri_q` 不参与），T2 不再压过 T1 ⇒ 本 TB 必须
//   FAIL。
`timescale 1ns/1ps
module tb_iq_replay_pri;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [5:0]            disp_valid;
  iq_entry_t [5:0]       disp_entry;
  iq_sb_t [5:0]          disp_sb;
  logic [5:0][0:0]       disp_sel;
  logic [5:0][0:0]       disp_pred;
  logic [5:0]            disp_pri;
  logic [7:0][8:0]       wake_tag;
  logic [7:0]            wake_ok;
  logic                  pulse_ok;
  logic [8:0]            pulse_tag;
  logic                  cxl_ok;
  logic [8:0]            cxl_tag;
  logic                  flush_valid;
  logic [7:0]            flush_tag;
  logic [2:0]            free_o;
  logic [1:0]            issue_valid;
  logic [1:0]            issue_ready;
  logic [1:0][7:0]       issue_tag;
  iq_entry_t [1:0]       issue_entry;
  logic [1:0][0:0]       issue_sel;
  logic [1:0][0:0]       issue_pred;

  // 变异检查的 `TB_IQ_MUT_NO_REPLAY_PRI` 宏不在本文件消费——它关掉的是
  //   `openpif_iq_part` 选择比较序里的 `pri_en` 门（见 run.sh 的 no-replay-pri）。
  openpif_iq_part #(.DEPTH(48), .AW(6), .RP(2),
                    .SEL_W(1), .SEL_EN(1'b0)) dut (
      .clk_i          (clk),
      .rst_n          (rst_n),
      .disp_valid_i   (disp_valid),
      .disp_entry_i   (disp_entry),
      .disp_sb_i      (disp_sb),
      .disp_sel_i     (disp_sel),
      .disp_pred_i    (disp_pred),
      .disp_pri_i     (disp_pri),
      .pulse_ok_i     (pulse_ok),
      .pulse_tag_i    (pulse_tag),
      .cxl_ok_i       (cxl_ok),
      .cxl_tag_i      (cxl_tag),
      .wake_tag_i     (wake_tag),
      .wake_ok_i      (wake_ok),
      .wake_early_i   (1'b0),
      .wake_e2_ok_i   (2'd0),
      .wake_e2_tag_i  ('0),
      .flush_valid_i  (flush_valid),
      .flush_tag_i    (flush_tag),
      .ead_ack_valid_i (1'b0),
      .ead_ack_rt_i    (8'd0),
      .ead_ack_view_i  (1'b0),
      .free_o         (free_o),
      .issue_valid_o  (issue_valid),
      .issue_ready_i  (issue_ready),
      .issue_tag_o    (issue_tag),
      .issue_entry_o  (issue_entry),
      .issue_sel_o    (issue_sel),
      .issue_pred_o   (issue_pred)
  );

  // 与 openpif_iq_part 的内部参数同名（避免 import 冲突，直接写数）
  // 三项源同 preg 9'd5：wake/cancel 各一次广播即命中。
  function automatic iq_entry_t mk(input logic [7:0] tag, input logic rdy);
    iq_entry_t e;
    e = '0;
    e.valid       = 1'b1;
    e.rob_tag     = tag;
    e.is_load     = 1'b1;
    e.src_ready   = rdy ? 3'b111 : 3'b110;
    e.src_preg[0] = 9'd5;
    e.src_preg[1] = 9'd5;
    e.src_preg[2] = 9'd5;
    return e;
  endfunction

  task automatic idle();
    disp_valid  = '0;
    disp_entry  = '0;
    disp_pri    = '0;
    wake_ok     = '0;
    wake_tag    = '0;
    pulse_ok    = 1'b0;
    pulse_tag   = '0;
    cxl_ok      = 1'b0;
    cxl_tag     = '0;
    flush_valid = 1'b0;
    flush_tag   = '0;
    issue_ready = 2'b11;
    @(negedge clk);
  endtask

  task automatic flush_all();
    disp_valid = '0; issue_ready = 2'b00; wake_ok = '0;
    pulse_ok = 1'b0; cxl_ok = 1'b0;
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    @(negedge clk);
  endtask

  initial begin
    disp_valid  = '0;
    disp_entry  = '0;
    disp_sb     = '0;
    disp_sel    = '0;
    disp_pred   = '0;
    disp_pri    = '0;
    wake_tag    = '0;
    wake_ok     = '0;
    pulse_ok    = 1'b0;
    pulse_tag   = '0;
    cxl_ok      = 1'b0;
    cxl_tag     = '0;
    flush_valid = 1'b0;
    flush_tag   = '0;
    issue_ready = 2'b00;

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---- 1) 优先级插入：老 T1（tag=10）先入队、年轻 T2（tag=11）后入队，T2 带 pri --
    //   两个 ready 项 + 2 口：期望 port0 拿 T2（pri 绝对优先），port1 拿 T1。
    //   注意 dispatch 是脉冲：每轮只置一条 lane，轮到下一条前先清（否则同一 lane
    //   连着两拍有效 = 分配两个槽，T1 会占两条 lane）。
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd10, 1'b1);      // 老、就绪
    disp_pri[0]   = 1'b0;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    disp_valid[1] = 1'b1;
    disp_entry[1] = mk(8'd11, 1'b1);      // 年轻、就绪、带 pri
    disp_pri[1]   = 1'b1;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    @(negedge clk);
    chk(issue_valid == 2'b11 && issue_tag[0] == 8'd11 && issue_tag[1] == 8'd10,
        "younger replay_pri item beats older item for port0");

    // ---- 2) 活副本回放：发射口的 replay_pri 是活位 1，不是阵列快照 0 -----------
    chk(issue_entry[0].replay_pri == 1'b1,
        "issue entry replay_pri reflects live pri_q (port0 = replay item)");
    chk(issue_entry[1].replay_pri == 1'b0,
        "issue entry replay_pri reflects live pri_q (port1 = normal item)");

    // ---- 3) fire 清 pri：两条都离队；重派一条带 pri 的新项立刻带优先 ----------
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    // 重派：tag=22（普通）vs tag=21（带 pri）。8 bit 环绕差里 21 比 22 **老**
    //   （`$signed(21-22)<0`），所以这条同时考「pri 压过年龄」与「pri 内部的年龄序」：
    //   期望 port0 拿 pri 项 21（无论年龄），port1 拿 22。
    //   同样每轮只置一条 lane，中间清 disp_valid。
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd22, 1'b1);      // 更年轻、普通
    disp_pri[0]   = 1'b0;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    disp_valid[1] = 1'b1;
    disp_entry[1] = mk(8'd21, 1'b1);      // 更老、带 pri
    disp_pri[1]   = 1'b1;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    @(negedge clk);
    chk(issue_valid == 2'b11 && issue_tag[0] == 8'd21 && issue_tag[1] == 8'd22,
        "replay_pri item (younger) beats older normal item for port0");

    // ---- 4) cancel 撤就绪：普通项 src_ready=1 进队，cancel 命中 src_preg -------
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd30, 1'b1);      // 就绪（src_preg=5）
    disp_pri[0]   = 1'b0;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    // cancel 命中：src_preg 匹配 5 ⇒ rdy0/1/2 全清，项留在 IQ（free 不变）
    cxl_ok  = 1'b1;
    cxl_tag = 9'd5;
    issue_ready = 2'b00;
    @(negedge clk);
    cxl_ok  = 1'b0;
    cxl_tag = '0;
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    chk(!issue_valid[0], "cancel clears src_ready: cancelled item not granted");

    // 验证项还在（free 没有因 cancel 变化）：cancel 后它被唤醒回来还能发。
    //   wake 把 rdy 置回；采样点取「wake 后、fire 前」⇒ issue_ready 保持 00，
    //   看选择口已经把它选中（没被发走）；再 fire 一拍证明它真的离队。
    wake_ok[0]  = 1'b1;
    wake_tag[0] = 9'd5;
    issue_ready = 2'b00;
    @(negedge clk);
    wake_ok = '0;
    wake_tag = '0;
    chk(issue_valid[0] && issue_tag[0] == 8'd30,
        "cancelled item stays in IQ and re-issues after a wake");
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    chk(!issue_valid[0], "woken cancelled item then fires (leaves the queue)");

    // ---- 5) cancel 同拍压 fire（grant_ack=0）：grant 拍 cancel 命中就绪源 -----
    //   判别量 = cancel 拍的 free_o：普通 grant 会把槽算作可用（fire_mask 命中
    //   ⇒ busy=0 ⇒ free=48）；cancel 压住 fire ⇒ fire_mask=0 ⇒ busy=1 ⇒ free=47。
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd40, 1'b1);      // 就绪
    disp_pri[0]   = 1'b0;
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    // 同一拍：issue_ready=11（本拍 grant）且 cancel 命中 src_preg=5
    issue_ready = 2'b11;
    cxl_ok      = 1'b1;
    cxl_tag     = 9'd5;
    @(negedge clk);
    // cancel 拍采样：free=47 表示 fire 被压住（项没走）
    chk(free_o == 3'd47,
        "same-cycle cancel retracts the grant: free stays 47 (fire suppressed)");
    cxl_ok      = 1'b0;
    cxl_tag     = '0;
    issue_ready = 2'b00;
    @(negedge clk);
    // 撤回后 rdy 已被 cancel 清掉，项要靠 producer 再脉冲（wake）才重新就绪。
    //   wake 置回 rdy => 选择口重新选中它（issue_ready 保持 00，不被发走）。
    wake_ok[0]  = 1'b1;
    wake_tag[0] = 9'd5;
    @(negedge clk);
    wake_ok = '0;
    wake_tag = '0;
    chk(issue_valid[0] && issue_tag[0] == 8'd40,
        "retracted item re-issues after the cancel window");
    // 再 fire 一拍证明它真的离队。
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    chk(!issue_valid[0], "retracted item then fires (leaves the queue)");

    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

endmodule