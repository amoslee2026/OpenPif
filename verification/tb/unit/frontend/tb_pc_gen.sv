// tb_pc_gen.sv — openpif_pc_gen 定向单元 TB
//
// 覆盖：复位 PC、顺序 +64、E1 重定向当拍生效与下一拍顺序化、trap 优先级、
//       BPU taken 目标、loop buffer 命中优先于 BPU（窗口推进 + 回边闭环）、
//       fence.i 保持 PC、组内可用字节数、
//       ftq_id 只来自 FTQ 分配器（重定向后取 kill_from）、FTQ 满时 f1_hold。
//
// 运行：见 verification/tb/unit/frontend/run.sh（Verilator --binary --timing，确定性）
`timescale 1ns/1ps

module tb_pc_gen;
  import openpif_params_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) begin
      pass_cnt++;
    end else begin
      fail_cnt++;
      $display("FAIL: %s", msg);
    end
  endtask

  // DUT 驱动
  logic                fe_redirect_valid = 1'b0;
  logic [VA_W-1:0]     fe_redirect_pc = '0;
  logic [2:0]          fe_redirect_way = '0;
  logic                trap_redirect_valid = 1'b0;
  logic [VA_W-1:0]     trap_redirect_pc = '0;
  logic                fe_fence_i_flush = 1'b0;
  logic                loop_hit = 1'b0;
  logic [VA_W-1:0]     loop_next_pc = '0;
  logic                bpu_pred_valid = 1'b0;
  logic                bpu_pred_taken = 1'b0;
  logic [VA_W-1:0]     bpu_pred_pc = '0;
  logic [VA_W-1:0]     bpu_pred_target = '0;
  logic                bpu_pred_rvc = 1'b0;   // I-201：预测分支自身是 16 bit
  logic [2:0]          bpu_pred_way = '0;
  logic                advance = 1'b1;
  // FTQ 分配器替身：id 只从这里来（pcgen 不再自增）。重定向拍给 kill_from=5，
  // 用来证明"重定向后的 id 来自 FTQ"而不是本地清零。
  logic [2:0]          ftq_alloc_id;
  logic                ftq_alloc_ready = 1'b1;
  logic                ftq_alloc_valid;
  logic                f1_hold;
  logic [2:0]          ftq_tail = 3'd0;

  logic                f1_valid;
  logic [VA_W-1:0]     f1_pc;
  logic [2:0]          f1_ftq_id;
  logic [2:0]          f1_way_pred;
  logic                f1_loop_hit;
  logic [6:0]          f1_bytes_valid;
  logic                f1_branch_taken;
  logic [VA_W-1:0]     f1_branch_pc;
  logic                f1_redirect;

  assign ftq_alloc_id = fe_redirect_valid ? 3'd5 : ftq_tail;

  always_ff @(posedge clk) begin
    if (!rst_n) ftq_tail <= 3'd0;
    else if (fe_redirect_valid && ftq_alloc_valid && ftq_alloc_ready) ftq_tail <= 3'd6;
    else if (fe_redirect_valid) ftq_tail <= 3'd5;
    else if (ftq_alloc_valid && ftq_alloc_ready) ftq_tail <= ftq_tail + 3'd1;
  end

  openpif_pc_gen dut (
      .clk_i                (clk),
      .rst_n_i              (rst_n),
      .boot_pc_i            (RESET_VEC[VA_W-1:0]),
      .fe_redirect_valid_i  (fe_redirect_valid),
      .fe_redirect_pc_i     (fe_redirect_pc),
      .fe_redirect_way_i    (fe_redirect_way),
      .trap_redirect_valid_i(trap_redirect_valid),
      .trap_redirect_pc_i   (trap_redirect_pc),
      .fe_fence_i_flush_i   (fe_fence_i_flush),
      .loop_hit_i           (loop_hit),
      .loop_next_pc_i       (loop_next_pc),
      .bpu_pred_valid_i     (bpu_pred_valid),
      .bpu_pred_taken_i     (bpu_pred_taken),
      .bpu_pred_pc_i        (bpu_pred_pc),
      .bpu_pred_target_i    (bpu_pred_target),
      .bpu_pred_rvc_i       (bpu_pred_rvc),
      .bpu_pred_way_i       (bpu_pred_way),
      .advance_i            (advance),
      .ftq_alloc_id_i       (ftq_alloc_id),
      .ftq_alloc_ready_i    (ftq_alloc_ready),
      .ftq_alloc_valid_o    (ftq_alloc_valid),
      .f1_hold_o            (f1_hold),
      .f1_valid_o           (f1_valid),
      .f1_pc_o              (f1_pc),
      .f1_ftq_id_o          (f1_ftq_id),
      .f1_way_pred_o        (f1_way_pred),
      .f1_loop_hit_o        (f1_loop_hit),
      .f1_bytes_valid_o     (f1_bytes_valid),
      .f1_branch_taken_o    (f1_branch_taken),
      .f1_branch_pc_o       (f1_branch_pc),
      .f1_redirect_o        (f1_redirect)
  );

  localparam logic [VA_W-1:0] RESET_PC = RESET_VEC[VA_W-1:0];

  task automatic do_reset();
    rst_n = 1'b0;
    fe_redirect_valid = 1'b0; trap_redirect_valid = 1'b0;
    fe_fence_i_flush = 1'b0;  advance = 1'b0;
    bpu_pred_valid = 1'b0;    loop_hit = 1'b0; loop_next_pc = '0;
    bpu_pred_rvc   = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  initial begin
    do_reset();

    // T1: 复位 PC 与 ftq_id
    check(f1_pc == RESET_PC, "reset PC == RESET_VEC");
    check(f1_valid === 1'b1, "f1_valid after reset");
    check(f1_ftq_id == 3'd0, "ftq_id starts at 0");
    check(f1_bytes_valid == 7'd64, "aligned PC -> 64 valid bytes");

    // T2: 顺序取指 +64，ftq_id 由 FTQ 分配器给出
    advance = 1'b1;
    #0.1;
    check(ftq_alloc_valid === 1'b1, "pcgen requests a new ftq id when the group leaves");
    @(negedge clk);
    check(f1_pc == RESET_PC + 64, "sequential PC +64");
    check(f1_ftq_id == 3'd1, "ftq_id comes from the FTQ allocator");

    // T3: 背压（advance=0）时 PC 保持
    advance = 1'b0;
    repeat (2) @(negedge clk);
    check(f1_pc == RESET_PC + 64, "PC holds while advance=0");

    // T4: 未对齐起始 → 当拍发目标，下一拍跳到下一 64 B 边界；id 取自 FTQ
    fe_redirect_valid = 1'b1;
    fe_redirect_pc    = 39'h24;
    fe_redirect_way   = 3'd5;
    #0.1;
    check(f1_pc == 39'h24, "F1 PC = redirect target in the redirect cycle");
    check(f1_bytes_valid == 7'd28, "unaligned group -> 64-0x24 valid bytes");
    check(f1_ftq_id == 3'd5, "redirect-cycle id = FTQ kill_from (not a local 0)");
    check(ftq_alloc_valid === 1'b1, "redirect asks the FTQ for a new id");
    @(negedge clk);
    fe_redirect_valid = 1'b0;
    advance = 1'b1;
    #0.1;
    check(f1_pc == 39'h40, "after redirect: next 64 B boundary");
    check(f1_ftq_id == 3'd6, "post-redirect id follows the FTQ tail");
    @(negedge clk);

    // T5: trap 优先于 E1 redirect
    fe_redirect_valid   = 1'b1;
    fe_redirect_pc      = 39'h100;
    trap_redirect_valid = 1'b1;
    trap_redirect_pc    = 39'h800;
    #0.1;
    check(f1_pc == 39'h800, "trap redirect has priority over E1");
    @(negedge clk);
    fe_redirect_valid   = 1'b0;
    trap_redirect_valid = 1'b0;
    #0.1;
    check(f1_pc == 39'h840, "after trap: next 64 B boundary");
    @(negedge clk);

    // T6: BPU taken → 下一拍 PC = 目标；way_pred 跟随预测
    begin
      logic [VA_W-1:0] pc_now;
      pc_now = f1_pc;                 // 与当前组同 64 B 行的分支 PC
      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_pc     = pc_now;
      bpu_pred_target = 39'h400;
      bpu_pred_way    = 3'd3;
      #0.1;
      check(f1_branch_taken === 1'b1, "BPU taken visible in F1");
      check(f1_branch_pc == pc_now, "branch PC forwarded");
    end
    @(negedge clk);
    check(f1_pc == 39'h400, "PC redirected to BPU target");
    check(f1_way_pred == 3'd3, "way prediction latched from BPU");
    bpu_pred_valid = 1'b0;
    bpu_pred_taken = 1'b0;

    // T7: 组外 BPU 预测不算本组 taken
    bpu_pred_valid  = 1'b1;
    bpu_pred_taken  = 1'b1;
    bpu_pred_pc     = f1_pc + 39'h100;    // 不同 64 B 组
    bpu_pred_target = 39'h900;
    #0.1;
    check(f1_branch_taken === 1'b0, "BPU prediction outside group is ignored");
    bpu_pred_valid = 1'b0;
    @(negedge clk);

    // T8a: loop 命中 → 下一拍 PC = 8 uop 窗口末项的后继 PC（体内顺序推进），
    //      且优先于同拍 BPU taken 目标
    begin
      logic [VA_W-1:0] chunk_pc;
      chunk_pc = f1_pc;
      loop_hit     = 1'b1;
      loop_next_pc = chunk_pc + 39'h20;      // 8 条 4 B 指令
      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_pc     = f1_pc;
      bpu_pred_target = 39'h900;
      bpu_pred_way    = 3'd7;
      #0.1;
      check(f1_loop_hit === 1'b1, "loop hit reported in F1");
      check(f1_branch_taken === 1'b0, "BPU taken suppressed on a loop hit");
      @(negedge clk);
      check(f1_pc == chunk_pc + 39'h20, "loop hit advances by the 8-uop window");
      // T6 锁存过 3'd3；命中拍不得把新的 3'd7 锁进 way_pred（loop 不查 L1I）
      check(f1_way_pred == 3'd3, "no BPU way prediction latched on a loop hit");
      bpu_pred_way = 3'd3;
    end
    // T8b: 窗口末项的后继 PC = 回边目标 → 闭环
    loop_next_pc = 39'h200;
    #0.1;
    check(f1_loop_hit === 1'b1, "loop hit still reported");
    @(negedge clk);
    check(f1_pc == 39'h200, "loop backedge closes on the body head");
    bpu_pred_valid = 1'b0;
    bpu_pred_taken = 1'b0;
    loop_hit       = 1'b0;

    // T9: fence.i 拍 f1_valid=0 且 PC 保持
    @(negedge clk);
    begin
      logic [VA_W-1:0] pc_before;
      pc_before = f1_pc;
      fe_fence_i_flush = 1'b1;
      advance = 1'b1;
      #0.1;
      check(f1_valid === 1'b0, "fence.i kills F1 valid");
      check(f1_pc == pc_before, "fence.i keeps PC (idempotent refetch)");
      @(negedge clk);
      fe_fence_i_flush = 1'b0;
      check(f1_pc == pc_before, "PC unchanged across fence.i cycle");
      @(negedge clk);
      check(f1_valid === 1'b1, "F1 valid returns after fence.i");
    end

    // T9b: fence.i 的 flush 与 E1 重定向同拍 —— 重定向目标必须胜出
    //   实测动机（m1_fencei_single）：fence.i 等 store 排空期间前端已跑出很远，
    //   `jr` 的 E1 重定向与 fence.i 的 1 拍 flush 撞拍。旧实现把 F1 置无效并保持
    //   PC ⇒ 目标组永不进 F2，ROB 头要的指令取不到（核挂死）。
    @(negedge clk);
    begin
      logic [VA_W-1:0] tgt;
      tgt = 39'h24;
      fe_redirect_valid = 1'b1;
      fe_redirect_pc    = tgt;
      fe_fence_i_flush  = 1'b1;
      advance = 1'b1;
      #0.1;
      check(f1_valid === 1'b1, "fence.i + redirect: F1 stays valid");
      check(f1_pc == tgt, "fence.i + redirect: F1 presents the redirect target");
      @(negedge clk);
      fe_redirect_valid = 1'b0;
      fe_fence_i_flush  = 1'b0;
      #0.1;
      check(f1_pc == {tgt[VA_W-1:6] + 1'b1, 6'b0},
            "fence.i + redirect: PC advances past the target group");
      @(negedge clk);
    end

    // T10: FTQ 无 id（窗口满）→ 本组留在 F1，PC/id 不动；恢复后继续
    begin
      logic [VA_W-1:0] pc_before;
      pc_before = f1_pc;
      advance = 1'b1;
      ftq_alloc_ready = 1'b0;
      #0.1;
      check(f1_hold === 1'b1, "FTQ full asserts f1_hold");
      check(ftq_alloc_valid === 1'b0, "no allocation requested while held");
      @(negedge clk);
      check(f1_pc == pc_before, "PC frozen while the FTQ has no id");
      check(f1_hold === 1'b1, "hold persists until an id is available");
      ftq_alloc_ready = 1'b1;
      #0.1;
      check(f1_hold === 1'b0, "hold releases when the FTQ can allocate");
      @(negedge clk);
      check(f1_pc != pc_before, "fetch advances after the FTQ allocates");
    end

    // T11: 陈旧预测 vs 前方预测（同一个行中部的 F1 PC）
    //   重定向目标可以落在 64 B 行中部（e.g. 0x21c），此时 uBTB 仍会命中行首块
    //   （一行共享 pc[11:6] 索引），那里的分支 0x20e 已在本组之前 ⇒ 必须当作
    //   "无预测"顺序前进；把同一条预测换成前方分支 0x22e 则必须照常改道。
    begin
      loop_hit     = 1'b1;
      loop_next_pc = 39'h21c;                 // 经 loop 推进把 PC 落到行中部
      @(negedge clk);
      loop_hit = 1'b0;
      #0.1;
      check(f1_pc == 39'h21c, "F1 PC lands mid-line via the loop window");

      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_pc     = 39'h20e;              // 分支在 F1 PC 之前（同一 64 B 行）
      bpu_pred_target = 39'h21c;
      #0.1;
      check(f1_branch_taken === 1'b0, "prediction behind the F1 PC does not redirect");

      bpu_pred_pc     = 39'h22e;              // 同一 F1 PC，换成前方分支
      bpu_pred_target = 39'h300;
      #0.1;
      check(f1_branch_taken === 1'b1, "prediction ahead of the F1 PC still redirects");
      @(negedge clk);
      check(f1_pc == 39'h300, "PC takes the ahead branch target");
      bpu_pred_valid = 1'b0;
      bpu_pred_taken = 1'b0;
      @(negedge clk);
    end

    // T12: FTQ 无 id 期间连续两次重定向 ⇒ 后到者（更老分支）必须覆盖挂起项
    //   flush_ctrl 按程序序广播：年轻分支可能先解析，老分支随后解析并再次重定向。
    //   若让 `redir_pend` 优先，第二次（更老的）重定向被丢弃，取指留在错误路径
    //   （I-30 实测 CoreMark：0x362 的重定向被 0x3ac 的挂起项吞掉，0x366..0x3c0
    //   整段永不退休）。
    begin
      logic [VA_W-1:0] pc_first, pc_second;
      pc_first  = 39'h1400;
      pc_second = 39'h1800;
      advance = 1'b1;
      ftq_alloc_ready = 1'b0;
      @(negedge clk);
      fe_redirect_valid = 1'b1;
      fe_redirect_pc    = pc_first;
      #0.1;
      check(f1_pc == pc_first, "T12 first redirect visible in F1 while held");
      @(negedge clk);
      fe_redirect_pc = pc_second;             // 第二拍：更老分支的重定向
      #0.1;
      check(f1_pc == pc_second, "T12 newer redirect overrides the parked target");
      @(negedge clk);
      fe_redirect_valid = 1'b0;
      #0.1;
      check(f1_pc == pc_second, "T12 parked target replaced (not appended)");
      ftq_alloc_ready = 1'b1;
      @(negedge clk);
      check(f1_pc == {pc_second[VA_W-1:6] + 1'b1, 6'b0},
            "T12 fetch resumes after the newer target");
      @(negedge clk);
    end

    // T13: 分支 PC 落在行尾 61..63 ⇒ 32 bit 分支会跨 64 B 行，本组到行末即止，
    //   必须不采预测（否则分支指令永远不被取到，CoreMark 0x80001ffe 实测）。
    begin
      logic [VA_W-1:0] base, strad;
      base  = {f1_pc[VA_W-1:6], 6'b0};
      strad = base + 39'h3e;
      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_pc     = strad;
      bpu_pred_target = base + 39'h200;
      #0.1;
      check(f1_branch_taken === 1'b0,
            "T13 straddling branch prediction is not taken");
      bpu_pred_pc = base + 39'h3c;             // 60：4 B 分支刚好在行内
      #0.1;
      check(f1_branch_taken === 1'b1,
            "T13 branch ending at the line end still redirects");
      @(negedge clk);
      bpu_pred_valid = 1'b0;
      bpu_pred_taken = 1'b0;
      @(negedge clk);
    end

    // T14 (I-201): 行尾 61..63 的 **2 B** 分支整条落在本 64 B 行内 ⇒ 必须采信。
    //   自环（target == 自身 PC）时下一拍 PC 必须仍是它：若落到 +64 组基址，
    //   那个地址不是指令边界，中断的 arch next-PC（rob.sv 的 `empty_pc_i`）
    //   会记成它 ⇒ mepc 越界、handler 从空洞取指（I-201 交付态确定性红）。
    begin
      logic [VA_W-1:0] base, self_pc;
      base    = {f1_pc[VA_W-1:6], 6'b0};
      self_pc = base + 39'h3e;                 // 行内偏移 62
      bpu_pred_valid  = 1'b1;
      bpu_pred_taken  = 1'b1;
      bpu_pred_rvc    = 1'b1;                  // `.text` 末尾的 `c.j .`（a001）
      bpu_pred_pc     = self_pc;
      bpu_pred_target = self_pc;
      #0.1;
      check(f1_branch_taken === 1'b1,
            "T14 RVC branch at line-end offset 62 is taken");
      check(f1_branch_pc == self_pc, "T14 self-loop branch PC forwarded");
      @(negedge clk);
      check(f1_pc == self_pc, "T14 self-loop keeps PC on the branch itself");
      // 同一 PC、同一目标，去掉 RVC 位 ⇒ 4 B 口径下跨行，必须回到保守（I-30）
      bpu_pred_rvc = 1'b0;
      #0.1;
      check(f1_branch_taken === 1'b0,
            "T14 without the RVC bit the same branch stays conservative");
      bpu_pred_valid = 1'b0;
      bpu_pred_taken = 1'b0;
      bpu_pred_rvc   = 1'b0;
      @(negedge clk);
    end

    $display("TB pc_gen: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_pc_gen failed");
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "tb_pc_gen timeout");
  end
endmodule
