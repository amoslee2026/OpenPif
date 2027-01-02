// tb_openpif_issue_top.sv — 发射顶层 TB：最老优先、唤醒广播、反压、重定向抑制、flush
`timescale 1ns/1ps
module tb_openpif_issue_top;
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
      .issue_valid_o (issue_valid), .issue_ready_i (issue_ready),
      .issue_tag_o (issue_tag), .issue_uop_o (issue_uop),
      .flush_valid_i (flush_valid), .flush_tag_i (flush_tag),
      .redirect_valid_i (redirect_valid),
      .issue_empty_o (issue_empty),
      .o_iq_empty_o  (iq_empty_evt),
      .o_evt_lduse_o (lduse_evt)
  );

  localparam logic [7:0] READY_ALL = 8'hFF;

  function automatic uop_t mku(input logic [7:0] tag, input fu_e fu,
                              input logic [8:0] sp, input logic [2:0] rdy);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.rob_tag    = tag;
    u.fu         = fu;
    u.src_preg[0] = sp;
    u.src_ready  = rdy;
    u.is_load    = (fu == FU_LSU) && (tag[0] == 1'b1);
    return u;
  endfunction

  task automatic idle();
    disp_valid = '0; disp_uop = '0; wb_valid = '0; wb_tag = '0;
    flush_valid = 1'b0; redirect_valid = 1'b0; flush_tag = '0;
    issue_ready = READY_ALL;
    @(negedge clk);
  endtask

  // 排空并清空分区（用例起点：队列全空）
  task automatic flush_all();
    disp_valid = '0; disp_uop = '0; issue_ready = 8'd0; wb_valid = '0;
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
  endtask

  // 清输入（不推进时钟），用于用例之间复位激励
  task automatic clear_all();
    disp_valid = '0; disp_uop = '0; wb_valid = '0; wb_tag = '0;
    flush_valid = 1'b0; redirect_valid = 1'b0; flush_tag = '0;
    issue_ready = 8'd0;
    @(negedge clk);
  endtask

  initial begin
    idle();
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk); #0.1;
    chk(free_all[0] === 7'd48 && free_all[2] === 7'd64, "ALU/BR partitions empty at reset");
    chk(free_all[1] === 7'd16 && free_all[3] === 7'd40, "MULDIV/FP partitions empty at reset");
    chk(mem_free === 7'd96, "MEM partition empty at reset");
    chk(issue_valid === 8'd0, "no grants when empty");

    // ---- 最老优先 + 反压：tag 5/3/7 → 3,5,7，ready=0 时保持 ----------
    @(negedge clk);
    disp_uop[0] = mku(8'd5, FU_ALU, 9'd1, 3'b111);
    disp_uop[1] = mku(8'd3, FU_ALU, 9'd1, 3'b111);
    disp_uop[2] = mku(8'd7, FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b000111;
    issue_ready = 8'd0;
    @(negedge clk);              // dispatch 已寄存
    disp_valid = '0;
    #0.1;
    chk(issue_valid[2:0] === 3'b111, "3 ALU grants");
    chk(issue_tag[0] === 8'd3 && issue_tag[1] === 8'd5 && issue_tag[2] === 8'd7,
        "oldest-first grant order");
    chk(issue_valid[7:3] === 5'd0, "other partitions idle");
    chk(free_all[0] === 7'd45, "entries held under backpressure");
    issue_ready = READY_ALL;
    @(negedge clk); #0.1;
    chk(free_all[0] === 7'd48, "entries freed on accept edge");
    chk(issue_valid[2:0] === 3'b000, "queue drained after accept");

    // ---- 唤醒广播 ----------------------------------------------------
    @(negedge clk);
    disp_uop[0] = mku(8'd9, FU_ALU, 9'd44, 3'b110);   // 只缺 src0
    disp_valid = 6'b000001;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[2:0] === 3'b000, "wakeup-pending uop not issued");
    @(negedge clk);
    wb_valid = 8'h01; wb_tag[0] = 9'd44;
    #0.1;
    @(negedge clk);
    wb_valid = '0;
    #0.1;
    chk(issue_valid[0] === 1'b1, "wakeup makes uop ready next cycle");
    chk(issue_tag[0] === 8'd9, "woken uop tag");
    issue_ready = READY_ALL;
    @(negedge clk); #0.1;
    chk(issue_valid[2:0] === 3'b000, "queue drained after accept");

    // ---- 唤醒与放行不得同拍（PRF 读旧值：同拍读=旧值）------------------
    // I-40 的口径：唤醒是"写回那拍"的广播，PRF 在同拍写后读返回**旧值**。
    // 因此被唤醒的项只能在唤醒的**下一拍**才允许放行/读 PRF。这里同时覆盖
    // src0/src1 两个源、以及同拍两条广播。
    @(negedge clk);
    disp_uop[0] = mku(8'd21, FU_ALU, 9'd77, 3'b110);   // 缺 src0（preg 77）
    disp_uop[1] = mku(8'd22, FU_ALU, 9'd1,  3'b101);   // 缺 src1（preg 78）
    disp_uop[1].src_preg[1] = 9'd78;
    disp_valid = 6'b000011;
    issue_ready = READY_ALL;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[2:0] === 3'b000, "I-40: both uops still waiting for producer");
    wb_valid = 8'h03;                    // 同拍两条唤醒（src0/src1 各一条）
    wb_tag[0] = 9'd77;
    wb_tag[1] = 9'd78;
    #0.1;
    chk(issue_valid[2:0] === 3'b000,
        "I-40: no grant in the wake cycle (read-old PRF would read stale)");
    // 唤醒在下一个 posedge 才写进 ready 影子 ⇒ 放行只在**其后**那一拍可见
    @(posedge clk); #0.1;
    chk(issue_valid[2:0] === 3'b011, "I-40: grant exactly one cycle after the wake");
    chk(issue_tag[0] === 8'd21 && issue_tag[1] === 8'd22, "I-40: woken tags oldest-first");
    wb_valid = '0; wb_tag = '0;
    issue_ready = READY_ALL;
    @(posedge clk);                    // 放行在下一个沿离队
    @(negedge clk); #0.1;
    chk(issue_valid[2:0] === 3'b000, "queue drained after accept");

    // ---- 不匹配的唤醒不得放行 ----------------------------------------
    @(negedge clk);
    disp_uop[0] = mku(8'd23, FU_ALU, 9'd79, 3'b110);   // 缺 src0（preg 79）
    disp_valid = 6'b000001;
    issue_ready = READY_ALL;
    @(negedge clk);
    disp_valid = '0;
    wb_valid = 8'h01; wb_tag[0] = 9'd80;               // 唤醒别的 preg
    #0.1;
    chk(issue_valid[2:0] === 3'b000, "I-40: wake for another preg does not unblock");
    @(negedge clk);
    wb_valid = '0; wb_tag = '0;
    @(negedge clk);
    wb_valid = 8'h01; wb_tag[0] = 9'd79;               // 正确唤醒
    @(negedge clk);
    wb_valid = '0; wb_tag = '0;
    #0.1;
    chk(issue_valid[0] === 1'b1, "I-40: correct wake unblocks");
    issue_ready = READY_ALL;
    @(negedge clk); #0.1;
    chk(issue_valid[2:0] === 3'b000, "queue drained after accept");

    // ---- MEM 两个发射口 ----------------------------------------------
    @(negedge clk);
    disp_uop[0] = mku(8'd12, FU_LSU, 9'd1, 3'b111);
    disp_uop[1] = mku(8'd10, FU_LSU, 9'd1, 3'b111);
    disp_valid = 6'b000011;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[7:6] === 2'b11, "two MEM grants");
    chk(issue_tag[6] === 8'd10 && issue_tag[7] === 8'd12, "MEM oldest-first");
    chk(mem_free === 7'd94, "MEM entries held until accept");

    // ---- redirect 拍抑制 grant 且不离队 -------------------------------
    @(negedge clk);
    redirect_valid = 1'b1;
    issue_ready = READY_ALL;
    @(negedge clk); #0.1;
    chk(issue_valid === 8'd0, "redirect suppresses all grants");
    chk(mem_free === 7'd94, "redirect also blocks dequeue");
    redirect_valid = 1'b0;
    issue_ready = 8'd0;
    @(negedge clk); #0.1;
    chk(issue_valid[7:6] === 2'b11, "grants resume after redirect");
    chk(issue_tag[6] === 8'd10 && issue_tag[7] === 8'd12, "same entries re-granted");
    issue_ready = READY_ALL;
    @(negedge clk); #0.1;
    chk(mem_free === 7'd96, "MEM freed after accept");

    // ---- flush 清窗口外项 --------------------------------------------
    @(negedge clk);
    disp_uop[0] = mku(8'd21, FU_ALU, 9'd1, 3'b111);
    disp_uop[1] = mku(8'd22, FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b000011;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(free_all[0] === 7'd46, "two ALU entries live (2 occupied)");
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd21;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(free_all[0] === 7'd47, "flush drops tags > flush_tag (branch kept)");
    chk(issue_valid[2:0] === 3'b001 && issue_tag[0] === 8'd21, "flush keeps only the branch entry");
    issue_ready = READY_ALL;


    // =================================================================
    // remap/round-2 回归用例
    // =================================================================

    // ---- A. 分区装填：ALU 48 / FP 40 / MEM 96 全满 --------------------
    // 全满后 free_o 必须为 0，且再次 dispatch 被拒绝（不是静默覆盖）
    flush_all();
    for (int g = 0; g < 8; g++) begin
      @(negedge clk);
      for (int l = 0; l < 6; l++) disp_uop[l] = mku(8'(g*6 + l), FU_ALU, 9'd1, 3'b111);
      disp_valid = 6'b111111;
      issue_ready = 8'd0;
    end
    @(negedge clk);
    disp_valid = '0; issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd0, "ALU partition filled to DEPTH=48");
    chk(issue_valid[2:0] === 3'b111, "3 ALU grants still available when full");

    // 满队列仍能按最老优先发射；全部取尽后 free 回到 48（无丢项）
    begin : alu_drain
      int issued = 0;
      while (1) begin
        issue_ready = READY_ALL;
        #0.1;
        issued += $countones(issue_valid[2:0]);
        @(negedge clk);
        issue_ready = 8'd0;
        #0.1;
        if (free_all[0] == 7'd48) break;
      end
      chk(issued == 48, "48 ALU entries all issued (none lost)");
    end
    clear_all();

    // ---- B. 环绕 + 无丢项：360 条 ALU 流过 48 项环 --------------------
    begin : alu_wrap
      int tag_cnt = 0, issued_total = 0;
      for (int g = 0; g < 60; g++) begin
        while (free_all[0] < 7'd6) begin
          issue_ready = 8'd0;
          @(negedge clk);
        end
        @(negedge clk);
        for (int l = 0; l < 6; l++)
          disp_uop[l] = mku(8'(tag_cnt + l), FU_ALU, 9'd1, 3'b111);
        disp_valid = 6'b111111;
        issue_ready = 8'd0;
        tag_cnt += 6;
        @(negedge clk);
        disp_valid = '0;
        // 每轮排空 3/拍 × 2 拍（留出尾部覆盖）
        repeat (2) begin
          issue_ready = READY_ALL;
          #0.1;
          issued_total += $countones(issue_valid[2:0]);
          @(negedge clk);
        end
      end
      while (1) begin
        issue_ready = READY_ALL;
        #0.1;
        issued_total += $countones(issue_valid[2:0]);
        @(negedge clk);
        issue_ready = 8'd0;
        #0.1;
        if (free_all[0] == 7'd48) break;
      end
      chk(issued_total == tag_cnt, "360 dispatches -> 360 issues across tail wrap");
    end
    clear_all();

    // ---- C. 空洞 / 同拍离队 / 同拍 dispatch 的余量口径 ----------------
    // 47 条活项（48 项分区），ready=0 ⇒ free_o=1
    flush_all();
    for (int g = 0; g < 8; g++) begin
      automatic int n = (g == 7) ? 5 : 6;
      @(negedge clk);
      for (int l = 0; l < 6; l++)
        disp_uop[l] = (l < n) ? mku(8'(g*6 + l), FU_ALU, 9'd1, 3'b111) : '0;
      disp_valid = (n == 6) ? 6'b111111 : 6'b011111;
      issue_ready = 8'd0;
    end
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(free_all[0] === 7'd1, "47 live in a 48-deep ring -> free_o=1");

    // free_o=1 而同拍给了 6 个 lane（发射侧前缀必须裁到 1）
    for (int l = 0; l < 6; l++) disp_uop[l] = mku(8'(200 + l), FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b111111;
    issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd1, "free_o=1 while 6 lanes offered (only 1 fits)");
    disp_valid = 6'b000001;          // 发射侧按 free_o 裁剪
    @(negedge clk);
    disp_valid = '0; issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd0, "exactly 1 of the 6 lanes accepted");

    // 同拍离队必须计入余量：3 条离队 ⇒ free_o=3（6 lane 报价，只该收 3 条）
    issue_ready = READY_ALL;
    for (int l = 0; l < 6; l++) disp_uop[l] = mku(8'(210 + l), FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b111111;
    #0.1;
    chk(free_all[0] === 7'd3, "same-cycle issues credited to free_o (3)");
    disp_valid = 6'b000111;          // 裁剪到 3
    @(negedge clk);
    disp_valid = '0; issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd0, "queue full again after 3 in + 3 out");

    // 排空：48 条（含新写入的 3 条）全部发射，无覆盖丢项
    begin : hole_drain
      int issued = 0;
      while (1) begin
        issue_ready = READY_ALL;
        #0.1;
        issued += $countones(issue_valid[2:0]);
        @(negedge clk);
        issue_ready = 8'd0;
        #0.1;
        if (free_all[0] == 7'd48) break;
      end
      chk(issued == 48, "48 entries issued after holes (no overwrite loss)");
    end
    clear_all();

    // ---- D. FP / MEM 装填与环绕 --------------------------------------
    begin : fp_mem_fill
      int fp_cnt = 0, mem_cnt = 0;
      while (free_all[3] != 7'd0) begin
        @(negedge clk);
        for (int l = 0; l < 6; l++)
          disp_uop[l] = mku(8'(fp_cnt + l), FU_FPU, 9'd1, 3'b111);
        disp_valid = 6'b111111;
        issue_ready = 8'd0;
        fp_cnt += 6;
      end
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(free_all[3] === 7'd0, "FP partition filled to DEPTH=40");
      chk(fp_cnt >= 40, "FP accepted >= 40 entries");

      while (free_all[1] != 7'd0) begin
        @(negedge clk);
        for (int l = 0; l < 6; l++)
          disp_uop[l] = mku(8'(mem_cnt + l), FU_MUL, 9'd1, 3'b111);
        disp_valid = 6'b111111;
        issue_ready = 8'd0;
        mem_cnt += 1;
      end
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(free_all[1] === 7'd0, "MULDIV partition filled to DEPTH=16");

      // MEM 96：一次 2 lane，逐个补满
      begin : mem_fill
        int n = 0;
        while (mem_free !== 7'd0) begin
          @(negedge clk);
          disp_uop[0] = mku(8'(n), FU_LSU, 9'd1, 3'b111);
          disp_uop[1] = mku(8'(n + 1), FU_LSU, 9'd1, 3'b111);
          disp_valid = 6'b000011;
          issue_ready = 8'd0;
          n += 2;
        end
        @(negedge clk);
        disp_valid = '0;
        #0.1;
        chk(mem_free === 7'd0, "MEM partition filled to DEPTH=96");
        chk(n >= 96, "MEM accepted >= 96 entries");
      end
      // 全部分区清空
      @(negedge clk);
      flush_valid = 1'b1; flush_tag = 8'd255;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(free_all[0] === 7'd48 && free_all[1] === 7'd16 &&
          free_all[2] === 7'd64 && free_all[3] === 7'd40 && mem_free === 7'd96,
          "wrap-safe flush clears partitions whose tags are younger");
    end
    clear_all();

    // ---- E. 环绕时的 tag 老少比较（head 近 255）----------------------
    // 活项 tags = 250..255 与 6..10；flush_tag = 5 ⇒ 只清 6..10
    @(negedge clk);
    for (int l = 0; l < 6; l++) disp_uop[l] = mku(8'(250 + l), FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b111111;
    issue_ready = 8'd0;
    @(negedge clk);
    for (int l = 0; l < 5; l++) disp_uop[l] = mku(8'(6 + l), FU_ALU, 9'd1, 3'b111);
    disp_valid = 6'b011111;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(free_all[0] === 7'd37, "11 live entries across tag wrap");
    // 最老优先必须按环绕序：250 比 6 老（原始无符号比较会先发 6）
    chk(issue_tag[0] === 8'd250 && issue_tag[1] === 8'd251 && issue_tag[2] === 8'd252,
        "oldest-first before flush across wrap (250,251,252 not 6,7,8)");
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd5;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(free_all[0] === 7'd42, "flush_tag=5 clears only the younger 6..10 (keeps 250..255)");
    chk(issue_valid[2:0] === 3'b111, "wrapped-band entries still issuable");
    chk(issue_tag[0] === 8'd250 && issue_tag[1] === 8'd251 && issue_tag[2] === 8'd252,
        "oldest-first order across wrap (250,251,252)");
    // 清空
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd249;
    @(negedge clk);
    flush_valid = 1'b0;
    issue_ready = READY_ALL;
    repeat (4) @(negedge clk);
    issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd48, "queue drained");

    // ---- F. CSR / FP 语义 side-band 必须随发射口还原 -------------------
    @(negedge clk);
    disp_uop[0] = mku(8'd30, FU_CSR, 9'd1, 3'b111);
    disp_uop[0].inst        = 32'h3002_9073;   // csrw mstatus, t0
    disp_uop[0].csr_addr    = 12'h300;
    disp_uop[0].csr_op      = CSR_RW;
    disp_uop[0].serializing = 1'b1;
    disp_uop[1] = mku(8'd31, FU_FPU, 9'd1, 3'b111);
    disp_uop[1].inst        = 32'h0000_0053;
    disp_uop[1].fp_rm       = 3'b010;
    disp_valid = 6'b000011;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[3] === 1'b1 && issue_valid[5] === 1'b1, "CSR/FP entries grant");
    chk(issue_uop[3].csr_addr === 12'h300, "CSR csr_addr carried through IQ");
    chk(issue_uop[3].csr_op === CSR_RW, "CSR csr_op carried through IQ");
    chk(issue_uop[3].serializing === 1'b1, "CSR serializing carried through IQ");
    chk(issue_uop[3].inst === 32'h3002_9073, "CSR inst carried through IQ");
    chk(issue_uop[5].fp_rm === 3'b010, "FP fp_rm carried through IQ");
    chk(issue_uop[5].inst === 32'h0000_0053, "FP inst carried through IQ");
    issue_ready = READY_ALL;
    repeat (2) @(negedge clk);
    issue_ready = 8'd0;
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;

    // ---- G. 操作选择子：dispatch → IQ → issue 全程保真 -----------------
    // 每个分区一条，四组选择子按分区裁剪存放，互不串扰。
    @(negedge clk);
    disp_uop[0] = mku(8'd40, FU_ALU, 9'd1, 3'b111);
    disp_uop[0].alu_op    = UOP_ALU_SLL;
    disp_uop[0].alu_b_sel = 1'b1;
    disp_uop[1] = mku(8'd41, FU_MUL, 9'd1, 3'b111);
    disp_uop[1].mdu_op = UOP_MDU_MULH;
    disp_uop[2] = mku(8'd42, FU_BR, 9'd1, 3'b111);
    disp_uop[2].br_op = UOP_BR_BLT;
    disp_uop[3] = mku(8'd43, FU_FPU, 9'd1, 3'b111);
    disp_uop[3].fp_op   = UOP_FP_FMA;
    disp_uop[3].fp_fmt  = UOP_FMT_H;
    disp_uop[3].dst_fmt = UOP_FMT_D;
    // LOAD-FP/STORE-FP 走 MEM 分区：只有 fp_fmt（访问宽度）需要跟过去
    disp_uop[4] = mku(8'd44, FU_LSU, 9'd1, 3'b111);
    disp_uop[4].is_load = 1'b1;
    disp_uop[4].fp_fmt  = UOP_FMT_H;
    disp_uop[4].dst_fmt = UOP_FMT_D;
    disp_valid  = 6'b011111;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[0] === 1'b1 && issue_valid[3] === 1'b1 &&
        issue_valid[4] === 1'b1 && issue_valid[5] === 1'b1 &&
        issue_valid[6] === 1'b1,
        "selector case: all five partitions grant");
    chk(issue_uop[0].alu_op === UOP_ALU_SLL && issue_uop[0].alu_b_sel === 1'b1,
        "ALU selector survives dispatch->IQ->issue");
    chk(issue_uop[4].mdu_op === UOP_MDU_MULH,
        "MDU selector survives dispatch->IQ->issue");
    chk(issue_uop[3].br_op === UOP_BR_BLT,
        "BR selector survives dispatch->IQ->issue");
    chk(issue_uop[5].fp_op === UOP_FP_FMA && issue_uop[5].fp_fmt === UOP_FMT_H &&
        issue_uop[5].dst_fmt === UOP_FMT_D,
        "FP op/fmt selectors survive dispatch->IQ->issue");
    chk(issue_uop[6].fp_fmt === UOP_FMT_H && issue_uop[6].dst_fmt === UOP_FMT_H,
        "MEM fp width survives dispatch->IQ->issue");
    // 其它分区的选择子必须保持默认 0（side-band 不串扰）
    chk(issue_uop[0].mdu_op === 5'd0 && issue_uop[0].br_op === 4'd0 &&
        issue_uop[0].fp_op === 5'd0,
        "ALU port keeps other partition selectors at 0");
    chk(issue_uop[4].alu_op === 6'd0 && issue_uop[4].br_op === 4'd0,
        "MDU port keeps other partition selectors at 0");
    issue_ready = READY_ALL;
    repeat (2) @(negedge clk);
    issue_ready = 8'd0;
    clear_all();

    // ---- H. 同拍 3 口：选择子各归其口（背靠背，无串扰）-----------------
    @(negedge clk);
    disp_uop[0] = mku(8'd50, FU_ALU, 9'd1, 3'b111);
    disp_uop[0].alu_op = UOP_ALU_ADD;  disp_uop[0].alu_b_sel = 1'b0;
    disp_uop[1] = mku(8'd51, FU_ALU, 9'd1, 3'b111);
    disp_uop[1].alu_op = UOP_ALU_SUB;  disp_uop[1].alu_b_sel = 1'b1;
    disp_uop[2] = mku(8'd52, FU_ALU, 9'd1, 3'b111);
    disp_uop[2].alu_op = UOP_ALU_OR;   disp_uop[2].alu_b_sel = 1'b0;
    disp_valid = 6'b000111; issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_tag[0] === 8'd50 && issue_uop[0].alu_op === UOP_ALU_ADD &&
        issue_uop[0].alu_b_sel === 1'b0, "back-to-back port0 selector");
    chk(issue_tag[1] === 8'd51 && issue_uop[1].alu_op === UOP_ALU_SUB &&
        issue_uop[1].alu_b_sel === 1'b1, "back-to-back port1 selector");
    chk(issue_tag[2] === 8'd52 && issue_uop[2].alu_op === UOP_ALU_OR &&
        issue_uop[2].alu_b_sel === 1'b0, "back-to-back port2 selector");
    issue_ready = READY_ALL;
    @(negedge clk); issue_ready = 8'd0;
    #0.1;
    chk(free_all[0] === 7'd48, "selector case: ALU drained");

    // ---- I. 槽位环绕后选择子跟随新项 ---------------------------------
    // 48 项全部填满并排空一次（环形槽位复用），再写入 6 条不同操作码的项。
    flush_all();
    for (int g = 0; g < 8; g++) begin
      @(negedge clk);
      for (int l = 0; l < 6; l++) begin
        disp_uop[l] = mku(8'(g*6 + l), FU_ALU, 9'd1, 3'b111);
        disp_uop[l].alu_op = UOP_ALU_AND;
      end
      disp_valid = 6'b111111; issue_ready = 8'd0;
    end
    @(negedge clk);
    disp_valid = '0;
    while (free_all[0] != 7'd48) begin
      issue_ready = READY_ALL;
      @(negedge clk);
    end
    issue_ready = 8'd0;
    @(negedge clk);
    for (int l = 0; l < 6; l++) begin
      disp_uop[l] = mku(8'(230 + l), FU_ALU, 9'd1, 3'b111);
      disp_uop[l].alu_op    = UOP_ALU_XOR + 6'(l);   // 6 个不同操作码
      disp_uop[l].alu_b_sel = l[0];
    end
    disp_valid = 6'b111111;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    for (int p = 0; p < 3; p++) begin
      chk(issue_uop[p].alu_op === (UOP_ALU_XOR + 6'(p)) &&
          issue_uop[p].alu_b_sel === 1'(p[0]),
          $sformatf("wrapped slot %0d selector follows the new entry", p));
    end
    issue_ready = READY_ALL;
    repeat (2) @(negedge clk);
    issue_ready = 8'd0;
    flush_all();

    // ---- J. LQ/SQ 索引随 MEM 表项穿过 IQ（P6/P7 还原）----------------
    @(negedge clk);
    disp_uop[0] = mku(8'd12, FU_LSU, 9'd1, 3'b111);
    disp_uop[0].is_load = 1'b1;
    disp_uop[0].lq_idx  = 7'd10;
    disp_uop[1] = mku(8'd10, FU_LSU, 9'd1, 3'b111);
    disp_uop[1].is_store = 1'b1;
    disp_uop[1].sq_idx   = 7'd5;
    disp_uop[2] = mku(8'd11, FU_ALU, 9'd1, 3'b111);
    disp_uop[2].lq_idx  = 7'd99;      // 非访存分区不携带索引 side-band
    disp_uop[2].sq_idx  = 7'd99;
    disp_valid = 6'b000111;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[7:6] === 2'b11, "J: both MEM ports grant");
    chk(issue_uop[6].rob_tag === 8'd10 && issue_uop[7].rob_tag === 8'd12,
        "J: MEM oldest-first (tags 10 then 12)");
    chk(issue_uop[6].sq_idx === 7'd5 && issue_uop[6].lq_idx === 7'd0,
        "J: store sq_idx survives dispatch->IQ->issue");
    chk(issue_uop[7].lq_idx === 7'd10 && issue_uop[7].sq_idx === 7'd0,
        "J: load lq_idx survives dispatch->IQ->issue");
    chk(issue_uop[0].sq_idx === 7'd0 && issue_uop[0].lq_idx === 7'd0,
        "J: ALU partition carries no LSQ index");
    issue_ready = READY_ALL;
    repeat (2) @(negedge clk);
    issue_ready = 8'd0;
    clear_all();

    // ---- K. MEM 空洞：同拍离队槽位被新项复用，索引跟随槽位 -----------
    flush_all();
    @(negedge clk);
    for (int l = 0; l < 3; l++) begin
      disp_uop[l] = mku(8'(l + 1), FU_LSU, 9'd1, 3'b111);
      disp_uop[l].is_load = 1'b1;
      disp_uop[l].lq_idx  = 7'(21 + l);
    end
    disp_valid = 6'b000111;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(mem_free === 7'd93, "K: three MEM entries live");

    // 同拍：最老项（tag1）离队，且写入新项（tag4）——新项必须落到空出的槽位
    issue_ready = 8'b0100_0000;      // 只接受 P6
    disp_uop[0] = mku(8'd4, FU_LSU, 9'd1, 3'b111);
    disp_uop[0].is_store = 1'b1;
    disp_uop[0].sq_idx   = 7'd66;
    disp_uop[0].lq_idx   = 7'd77;
    disp_valid = 6'b000001;
    #0.1;
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'd1 &&
        issue_uop[6].lq_idx === 7'd21,
        "K: oldest entry grants with its own lq_idx");
    @(negedge clk);                  // 同拍离队 + 新项写槽
    issue_ready = 8'd0;
    disp_valid = '0;
    #0.1;
    chk(mem_free === 7'd93, "K: same-cycle hole reuse keeps 3 live entries");

    issue_ready = READY_ALL;
    #0.1;
    chk(issue_tag[6] === 8'd2 && issue_tag[7] === 8'd3,
        "K: remaining old entries issue oldest-first");
    chk(issue_uop[6].lq_idx === 7'd22 && issue_uop[7].lq_idx === 7'd23,
        "K: index side-bands follow their entries (22/23)");
    @(negedge clk);
    issue_ready = 8'd0;
    #0.1;
    issue_ready = READY_ALL;
    #0.1;
    chk(issue_tag[6] === 8'd4 && issue_uop[6].lq_idx === 7'd77 &&
        issue_uop[6].sq_idx === 7'd66,
        "K: new entry in the reused slot carries its own indices");
    @(negedge clk);
    issue_ready = 8'd0;
    #0.1;
    chk(mem_free === 7'd96, "K: MEM drained after hole case");
    clear_all();

    // ---- L. 索引背靠背 + ROB tag/槽位双环绕（360 项）-----------------
    // 每拍派发 6 条 MEM（tag 连续），按最老优先 2 条/拍排空；每 6 条一组，
    // 组的派发/排空跨越 48 拍 ⇒ 96 槽位与 8 位 rob_tag 都多次环绕。
    begin : mem_idx_wrap
      int exp_tag = 0, issued = 0, bad_order = 0, bad_lq = 0, bad_sq = 0, bad_free = 0;
      int saw_wrap = 0;
      for (int g = 0; g < 60; g++) begin
        @(negedge clk);
        for (int l = 0; l < 6; l++) begin
          disp_uop[l] = mku(8'(exp_tag + l), FU_LSU, 9'd1, 3'b111);
          // 全部用 load：L 只验证索引/tag/槽位环绕与最老优先发射；混合
          // store 时 STORE_ORDER（保守内存序）会按设计压住更年轻的 load，
          // 不再满足"严格按 tag 顺序 2 条/拍排空"的预期（见 tb_iq_store_order）。
          disp_uop[l].is_load = 1'b1;
          disp_uop[l].is_store = 1'b0;
          disp_uop[l].lq_idx = 7'((exp_tag + l) & 127);
          disp_uop[l].sq_idx = 7'((exp_tag + l + 3) % 96);
        end
        disp_valid = 6'b111111;
        issue_ready = 8'd0;
        @(negedge clk);
        disp_valid = '0;
        #0.1;
        for (int c = 0; c < 3; c++) begin
          issue_ready = READY_ALL;
          #0.1;
          for (int p = 0; p < 2; p++) begin
            if (issue_valid[6 + p]) begin
              issued++;
              if (issue_tag[6 + p] !== 8'(exp_tag)) bad_order++;
              if (issue_uop[6 + p].lq_idx !== 7'(exp_tag & 127)) bad_lq++;
              if (issue_uop[6 + p].sq_idx !== 7'((exp_tag + 3) % 96)) bad_sq++;
              if (issued > 200 && issue_tag[6 + p] < 8'd8) saw_wrap = 1;
              exp_tag++;
            end
          end
          @(negedge clk);
        end
        issue_ready = 8'd0;
        #0.1;
        if (mem_free !== 7'd96) bad_free++;
      end
      chk(issued == 360, "L: 360 MEM entries issued (none lost)");
      chk(bad_order == 0, "L: issue order stayed oldest-first");
      chk(bad_free == 0, "L: MEM partition drained each group");
      chk(bad_lq == 0 && bad_sq == 0,
          "L: lq_idx/sq_idx followed their entries across slot and tag wrap");
      chk(saw_wrap == 1, "L: rob_tag wrapped during the run");
    end
    clear_all();

    // ---- M (I-18)：分支预测 side-band 经 BR 分区往返 -------------------
    // pred_taken/pred_target 只挂在 BR 分区（64 x (1+VA_W) 触发器），203 b 表项
    // 不变；其它分区即使 dispatch 时带了预测也不能带出来（不串扰）。
    @(negedge clk);
    disp_uop[0] = mku(8'd60, FU_BR, 9'd1, 3'b111);
    disp_uop[0].pred_taken  = 1'b1;
    disp_uop[0].pred_target = 39'h8000_0020;
    disp_uop[1] = mku(8'd61, FU_ALU, 9'd1, 3'b111);
    disp_uop[1].pred_taken  = 1'b1;            // ALU 分区不携带
    disp_uop[1].pred_target = 39'h8000_1234;
    disp_valid = 6'b000011;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[3] === 1'b1 && issue_valid[0] === 1'b1,
        "I-18: BR and ALU entries grant");
    chk(issue_uop[3].pred_taken === 1'b1 &&
        issue_uop[3].pred_target === 39'h8000_0020,
        "I-18: pred_taken/pred_target survive the BR IQ side-band");
    chk(issue_uop[0].pred_taken === 1'b0 && issue_uop[0].pred_target === 39'd0,
        "I-18: ALU partition carries no prediction");
    issue_ready = READY_ALL;
    repeat (2) @(negedge clk);
    issue_ready = 8'd0;
    clear_all();

    // =================================================================
    // N (I-26)：flush 拍上的写回广播必须唤醒"比 flush 点老"的保留项
    //   旧实现 `wake_ok = wb_valid & !flush & !redirect` 整拍关断唤醒，
    //   而 wb_arb 已按 rob_tag 逐 lane 屏蔽掉被冲刷的完成项 ⇒ 保留项的
    //   ready 永远等不到，MEM 分区出现"非空但 grant 恒 0"的死锁（实测
    //   store @0x80002e76 的 src1 写回与一次 flush 同拍）。
    // =================================================================
    flush_all();
    @(negedge clk);
    // tag 40（比 flush_tag 老，保留）：src1 = 0x1ba 未就绪
    disp_uop[0]        = mku(8'd40, FU_LSU, 9'h101, 3'b101);
    disp_uop[0].is_store = 1'b1;
    disp_uop[0].src_preg[1] = 9'h1ba;
    // tag 42（比 flush_tag 年轻，必须被冲刷）
    disp_uop[1]        = mku(8'd42, FU_LSU, 9'h101, 3'b101);
    disp_uop[1].is_store = 1'b1;
    disp_uop[1].src_preg[1] = 9'h1ba;
    disp_valid = 6'b000011;
    issue_ready = 8'd0;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(issue_valid[7:6] === 2'b00, "I-26: MEM entries pending on src1 -> no grant");
    chk(mem_free === 7'd94, "I-26: both MEM entries resident while not ready");
    chk(issue_empty[2] === 1'b1, "I-26: PMU sees MEM non-empty without grant");

    // flush 拍：flush_tag=41 ⇒ 40 保留、42 冲刷；同拍广播 0x1ba 的写回。
    // redirect 与 flush 在硬件上同拍（flush_ctrl 的 issue_redirect_valid
    // == issue_flush_valid），此时不得出 grant。
    @(negedge clk);
    flush_valid    = 1'b1;
    redirect_valid = 1'b1;
    flush_tag      = 8'd41;
    wb_valid       = 8'h01;
    wb_tag[0]      = 9'h1ba;
    #0.1;
    chk(issue_valid === 8'd0, "I-26: redirect cycle issues no grant");
    @(negedge clk);
    flush_valid = 1'b0; redirect_valid = 1'b0; wb_valid = '0;
    #0.1;
    chk(mem_free === 7'd95, "I-26: flush keeps the older MEM entry (tag 40), drops 42");
    chk(issue_valid[6] === 1'b1 && issue_tag[6] === 8'd40,
        "I-26: wake on a flush cycle makes the kept MEM entry grant");
    chk(issue_uop[6].is_store === 1'b1 && issue_uop[6].rob_tag === 8'd40,
        "I-26: granted entry is the store itself");
    chk(issue_valid[7] === 1'b0, "I-26: flushed younger entry never grants");
    issue_ready = READY_ALL;
    @(negedge clk); issue_ready = 8'd0;
    #0.1;
    chk(mem_free === 7'd96, "I-26: kept entry leaves after accept");
    chk(issue_valid[7:6] === 2'b00, "I-26: MEM partition drained");
    clear_all();

    // ---- PMU: IQ-empty / load-use 事件（o_iq_empty_o / o_evt_lduse_o）------
    // 空队列 + 无 grant ⇒ iq_empty=1；派发一条"源由在飞 load 生产且未就绪"的
    // 项 ⇒ lduse=1；该 load 写回（唤醒）后 ⇒ lduse=0。
    begin : pmu_events
      @(negedge clk); #0.1;
      chk(iq_empty_evt === 1'b1, "PMU: empty IQ + no grant sets iq_empty");
      chk(lduse_evt === 1'b0, "PMU: no lduse when IQ empty");
      // 派发 1 条 ALU uop：src0 未就绪且生产者是 load
      disp_uop[0]          = mku(8'd50, FU_ALU, 9'h123, 3'b110);
      disp_uop[0].src_ld[0] = 1'b1;
      disp_valid           = 6'b000001;
      issue_ready          = READY_ALL;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(iq_empty_evt === 1'b0, "PMU: dispatch clears iq_empty");
      chk(lduse_evt === 1'b1, "PMU: unready load source sets lduse");
      // load 写回广播（preg 0x123）⇒ 唤醒 ⇒ 下一拍不再 load-use 停顿
      wb_valid  = 8'h01;
      wb_tag[0] = 9'h123;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(lduse_evt === 1'b0, "PMU: load wakeup clears lduse");
      clear_all();
    end

    $display("PASS %0d, FAIL %0d", checks, errors);

    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #400000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
