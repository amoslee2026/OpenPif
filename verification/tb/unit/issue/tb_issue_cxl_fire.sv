// tb_issue_cxl_fire.sv — L2：`issue_top` 的 replay 入表口径（真实发射，含 cxl_fire 压火）
//
// 缺陷（review L2）：`openpif_replay_ctl` 的 `fire_i` 直连 `grant_masked &
//   ready_masked`，而 IQ 的真实发射是 `sel_valid & issue_ready & !cxl_fire`。
//   cancel 与"被 grant 的消费者"同拍时，IQ 撤回该口的 fire（项留在 IQ），
//   但 replay 源仍会给这个**没离队**的项建跟踪项；之后它的 dst 会收到一次假
//   cancel。文件头当时声称"A5 盯着、实际不可达"，两条都不成立。
//
// 本 TB 的判别链（全部只经端口观测，不层次引用内部信号）：
//   1) A = VAR-LD（dst=X）发射 ⇒ 跟踪项建立（deadline = fire+PL_LOAD+3）。
//   2) B = VAR-LD（src0=X，派发期 src_ready=1）驻留 IQ；A 的 cancel 拍让
//      B 尝试发射（issue_ready=1）⇒ IQ 用 `cxl_fire` 压住它的 fire。
//   3) 判据①：压火拍 B 仍在 IQ（mem_free 不变；旧实现会让它离队）。
//   4) 判据②（主判据）：若旧实现给 B 建了跟踪项，B 的 dst=Y 会在自己的
//      deadline 收到假 cancel ⇒ 把 Y 的消费者 C（canary）撤成就绪；C 之后
//      不再 grant。修好后 C 一直 ready、照常 grant。
//   5) 正控：没有 cancel 的同拍 fire（D，dst=Z）仍必须建项 ⇒ Z 的 canary E
//      在 deadline 后被撤就绪、不再 grant（证明本 TB 的观测法有鉴别力）。
//
// 变异检查（负向注入）：
//   `MUT=cxl-fire-no-mask bash verification/tb/unit/issue/run.sh tb_issue_cxl_fire`
//   摘掉 issue_top 的 `cxl_fire` 压火（`QY_RPL_MUT_NO_CXLFIRE`）⇒ 本 TB 必须 FAIL。
//   `MUT=cxl-guard-off bash verification/tb/unit/issue/run.sh tb_replay_ctl`
//   摘掉 cancel 的"本拍无完成/flush"守门 ⇒ A5 断言 + tb_replay_ctl 的 S8/S15 必须 FAIL。
//
// 时序口径：A 的 fire 沿后第 6 个 negedge 是 cancel 拍（与 tb_replay_ctl S4 的
//   `PL_LOAD + DL_MARGIN - 1` 同口径）；压火后的那一拍 rdy 已被 cancel 清掉。
`timescale 1ns/1ps
module tb_issue_cxl_fire;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam int PL_LOAD = 4;   // decode_pkg::PL_LOAD（DUT 的 pred_lat 口径）

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic [5:0]             disp_valid;
  uop_t [5:0]             disp_uop;
  logic [3:0][6:0]        free_all;
  logic [6:0]             mem_free;
  logic [7:0]             wb_valid, issue_valid, issue_ready;
  logic [7:0][8:0]        wb_tag;
  logic [7:0][7:0]        issue_tag;
  uop_t [7:0]             issue_uop;
  logic                   flush_valid, redirect_valid;
  logic [7:0]             flush_tag;
  logic [2:0]             issue_empty;
  logic                   iq_empty_evt, lduse_evt;

  openpif_issue_top dut (
      .clk_i (clk), .rst_n (rst_n),
      .disp_valid_i (disp_valid), .disp_uop_i (disp_uop),
      .free_o (free_all), .mem_free_o (mem_free),
      .wb_valid_i (wb_valid), .wb_tag_i (wb_tag),
      .e2_wb_valid_i (2'd0), .e2_wb_tag_i ('0),
      .mul_w4_wb_valid_i (1'b0), .mul_w4_wb_preg_i (9'd0),
      .pulse_ok_i (1'b0), .pulse_tag_i (9'd0),
      .cxl_ok_i (1'b0), .cxl_tag_i (9'd0),
      .issue_valid_o (issue_valid), .issue_ready_i (issue_ready),
      .issue_tag_o (issue_tag), .issue_uop_o (issue_uop),
      .vec_valid_o (), .vec_ready_i (1'b0), .vec_tag_o (), .vec_uop_o (),
      .vec_free_o (),
      .so_ead_ack_valid_i (1'b0), .so_ead_ack_rt_i (8'd0),
      .so_ead_ack_view_i (1'b0),
      .vmem_inflight_v_i (1'b0), .vmem_inflight_tag_i (8'd0),
      .flush_valid_i (flush_valid), .flush_tag_i (flush_tag),
      .redirect_valid_i (redirect_valid),
      .issue_empty_o (issue_empty),
      .o_iq_empty_o (iq_empty_evt), .o_evt_lduse_o (lduse_evt)
  );

  // VAR-LD 生产者：可跟踪项（is_load + dst_preg!=0 + pred_lat!=0）。
  function automatic uop_t mk_load(input logic [7:0] tag, input logic [8:0] dst,
                                   input logic [8:0] src0);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_LSU;
    u.is_load     = 1'b1;
    u.rob_tag     = tag;
    u.dst_preg[0] = dst;
    u.src_preg[0] = src0;
    u.src_ready   = 3'b111;          // 派发期"就绪"快照（推测置位的来源）
    u.pred_lat    = 4'(PL_LOAD);
    return u;
  endfunction

  // 纯消费者（ALU，不产生跟踪项）：只用来观测某个 preg 的 rdy 是否被撤销。
  function automatic uop_t mk_alu(input logic [7:0] tag, input logic [8:0] src0);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_ALU;
    u.rob_tag     = tag;
    u.src_preg[0] = src0;
    u.src_ready   = 3'b111;
    u.pred_lat    = 4'd1;
    return u;
  endfunction

  task automatic idle();
    disp_valid = '0; disp_uop = '0; wb_valid = '0; wb_tag = '0;
    flush_valid = 1'b0; redirect_valid = 1'b0; flush_tag = '0;
    issue_ready = 8'd0;
  endtask

  task automatic disp_one(input uop_t u);
    @(negedge clk);
    disp_uop[0] = u;
    disp_valid  = 6'b000001;
    issue_ready = 8'd0;
    @(negedge clk);                  // 派发沿
    disp_valid = '0;
    #0.1;
  endtask

  task automatic flush_all();
    idle();
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
  endtask

  initial begin
    idle();
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk); #0.1;
    chk(mem_free === 7'd96 && free_all[0] === 7'd48, "reset: partitions empty");

    // ---- 1) A = VAR-LD(dst=X) 发射 ⇒ 建立跟踪项 -------------------------
    disp_one(mk_load(8'h10, 9'h21, 9'h01));       // X = 0x21
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'h10,
        "A: VAR-LD selected on P6");
    issue_ready = 8'h40;                          // 只放行 P6
    @(negedge clk);                               // A 在沿上离队（入表）
    issue_ready = 8'd0;

    // ---- 2) B = VAR-LD(dst=Y, src0=X) 驻留；cancel 拍尝试发射 -----------
    disp_one(mk_load(8'h20, 9'h22, 9'h21));       // Y = 0x22，消费 X
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'h20,
        "B: consumer of X selected on P6");
    chk(mem_free === 7'd95, "B: one MEM entry resident");

    // cancel 拍 = A 的 fire 沿后第 6 个 negedge（tb_replay_ctl S4 同口径；
    //   disp_one 自带一个前导 negedge，故这里再数 4 拍）。
    repeat (4) @(negedge clk);
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'h20,
        "cancel cycle: B still granted (rdy 尚未被撤)");
    issue_ready = 8'h40;                          // 本拍尝试发射 B
    @(negedge clk);                               // cxl_fire 压火沿
    issue_ready = 8'd0;
    #0.1;
    chk(mem_free === 7'd95, "cxl_fire: B did not leave the IQ (fire suppressed)");
    chk(issue_valid[6] === 1'b0, "cxl_fire: cancelled B no longer ready");

    // ---- 3) 主判据：B 的 dst=Y 不得留下假跟踪项 -------------------------
    //   canary C 消费 Y 且派发即 ready；若 Y 有假跟踪项，它会在 deadline 被撤
    //   就绪 ⇒ C 之后不再 grant。
    disp_one(mk_alu(8'h30, 9'h22));               // C 消费 Y = 0x22
    chk(issue_valid[0] === 1'b1 && issue_tag[0] === 8'h30,
        "canary C: selected on ALU P0");
    repeat (12) @(negedge clk);                   // 越过 Y 的假 deadline（fire+6）
    issue_ready = 8'h07;
    #0.1;
    chk(issue_valid[0] === 1'b1 && issue_tag[0] === 8'h30,
        "no bogus tracking entry for B.dst: canary C still ready");
    @(negedge clk);
    issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd48, "canary C left the ALU queue");

    // ---- 4) 正控：正常 fire（无 cancel）仍必须建项 -----------------------
    //   D = VAR-LD(dst=Z) 正常发射；Z 的 canary E 必须在 Z 的 deadline 后被撤
    //   就绪（证明本 TB 的观测法能看见跟踪项，而不是恒绿）。
    disp_one(mk_load(8'h40, 9'h23, 9'h02));       // Z = 0x23
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'h40,
        "D: VAR-LD selected on P6");
    issue_ready = 8'h40;
    @(negedge clk);                               // D 离队（正常入表）
    issue_ready = 8'd0;
    disp_one(mk_alu(8'h50, 9'h23));               // E 消费 Z
    chk(issue_valid[0] === 1'b1 && issue_tag[0] === 8'h50,
        "positive control E: selected on ALU P0");
    repeat (12) @(negedge clk);                   // 越过 D 的 deadline
    issue_ready = 8'h07;
    #0.1;
    chk(issue_valid[0] === 1'b0,
        "positive control: real tracking entry cancels Z (canary E loses ready)");
    issue_ready = 8'd0;

    flush_all();
    chk(mem_free === 7'd96 && free_all[0] === 7'd48, "cleanup: partitions drained");

    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #200000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
