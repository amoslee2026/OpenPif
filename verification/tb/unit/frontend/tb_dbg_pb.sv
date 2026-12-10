// tb_dbg_pb.sv — openpif_dbg_pb（PB/ITR 取指注入口）单元 TB
//
// 覆盖
//   - 复位/非调试模式的**透传**：dec_* 与 fe_* 逐字段一致，无 ack/done/abort；
//   - 注入一条：`pb_start` → `pb_ready` → `pb_ack`（idx 自增）→ 交付到 lane0，
//     PC = 给定 `pb_addr`，len/uop_cnt/pred 由 inst 重算，ftq_id 透传；
//   - 注入流：PC 随 idx 推进（PB_BASE + 4*idx）；idx 饱和在 4'hE（不与 ITR 的
//     4'hF 冲突）；
//   - ITR：`pb_start+pb_itr` ⇒ idx=4'hF、只收一条，其后再给 vld 不再 ack；
//   - 反压：`dec_ready=0`/`acc_num=0` 时 pending 保持、**lane0 的 valid 保持**
//     （phase 2 交付握手：valid 不依赖 acc_num，否则跨 decode/rename 成组合环），
//     恢复后原值被接收；
//   - **halt 打断**：pending 未交付时 `dbg_halt_req` ⇒ 1 拍 abort 并丢弃；
//     撤销 `dbg_halted`（退出调试）同样丢弃；
//   - 优先级：调试模式下正常取指流被冻结（dec_valid=0），pending 注入优先交付
//     （正常流的 lane 绝不混入）；`pb_end` 透传 done；
//   - 无侧效应：注入条目可见期间 dec_valid 只有 lane0 有效，其余 lane 全 0。
//
// 时序约定：negde 驱动、posedge 锁存；所有组合采样都在 negedge 后 #0.1 进行，
// 避免落在 posedge 上。
//
// 判据：TB dbg_pb: PASS n, FAIL 0。
`timescale 1ns/1ps

module tb_dbg_pb;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
  import openpif_fe_types_pkg::*;

  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  // ---- 前端 D1 流（fe_*）----
  logic [CORE_WIDTH-1:0]           fe_valid = '0;
  logic [CORE_WIDTH-1:0][VA_W-1:0] fe_pc = '0;
  logic [CORE_WIDTH-1:0][31:0]     fe_inst = '0;
  logic [CORE_WIDTH-1:0][1:0]      fe_len = '0;
  logic [CORE_WIDTH-1:0][1:0]      fe_uop = '0;
  logic [CORE_WIDTH-1:0][2:0]      fe_ftq = '0;
  logic [CORE_WIDTH-1:0][5:0]      fe_pred = '0;
  logic [CORE_WIDTH-1:0]           fe_ptaken = '0;
  logic [CORE_WIDTH-1:0][VA_W-1:0] fe_ptarget = '0;
  logic [CORE_WIDTH-1:0]           fe_exc = '0;
  logic [CORE_WIDTH-1:0][4:0]      fe_excc = '0;
  logic                            fe_loop_hit = 1'b0;
  logic                            i_dec_ready = 1'b1;
  logic [2:0]                      i_dec_acc_num = 3'd6;

  // ---- 输出 ----
  logic [CORE_WIDTH-1:0]           dec_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pc;
  logic [CORE_WIDTH-1:0][31:0]     dec_inst;
  logic [CORE_WIDTH-1:0][1:0]      dec_len;
  logic [CORE_WIDTH-1:0][1:0]      dec_uop;
  logic [CORE_WIDTH-1:0][2:0]      dec_ftq;
  logic [CORE_WIDTH-1:0][5:0]      dec_pred;
  logic [CORE_WIDTH-1:0]           dec_ptaken;
  logic [CORE_WIDTH-1:0][VA_W-1:0] dec_ptarget;
  logic [CORE_WIDTH-1:0]           dec_exc;
  logic [CORE_WIDTH-1:0][4:0]      dec_excc;
  logic                            loop_hit;

  // ---- 调试侧 ----
  logic        dbg_halted = 1'b0;
  logic        dbg_halt_req = 1'b0;
  logic        pb_start = 1'b0;
  logic        pb_itr = 1'b0;
  logic        pb_end = 1'b0;
  logic        pb_vld = 1'b0;
  logic [31:0] pb_insn = 32'd0;
  logic [VA_W-1:0] pb_addr = '0;
  logic [2:0]  pb_ftq_id = 3'd0;
  logic [3:0]  pb_idx;
  logic        pb_ready, pb_ack, pb_done, pb_abort, pb_busy;

  openpif_dbg_pb dut (
      .clk_i(clk), .rst_n_i(rst_n),
      .fe_valid_i(fe_valid), .fe_pc_i(fe_pc), .fe_inst_i(fe_inst),
      .fe_len_i(fe_len), .fe_uop_cnt_i(fe_uop), .fe_ftq_id_i(fe_ftq),
      .fe_pred_i(fe_pred), .fe_pred_taken_i(fe_ptaken),
      .fe_pred_target_i(fe_ptarget), .fe_exc_valid_i(fe_exc),
      .fe_exc_cause_i(fe_excc), .fe_exc_p2_i(1'b0), .fe_loop_hit_i(fe_loop_hit),
      .i_dec_ready(i_dec_ready), .i_dec_acc_num(i_dec_acc_num),
      .dec_valid_o(dec_valid), .dec_pc_o(dec_pc), .dec_inst_o(dec_inst),
      .dec_len_o(dec_len), .dec_uop_cnt_o(dec_uop), .dec_ftq_id_o(dec_ftq),
      .dec_pred_o(dec_pred), .dec_pred_taken_o(dec_ptaken),
      .dec_pred_target_o(dec_ptarget), .dec_exc_valid_o(dec_exc),
      .dec_exc_cause_o(dec_excc), .loop_hit_o(loop_hit),
      .dbg_halted_i(dbg_halted), .dbg_halt_req_i(dbg_halt_req),
      .pb_start_i(pb_start), .pb_itr_i(pb_itr), .pb_end_i(pb_end),
      .pb_vld_i(pb_vld), .pb_insn_i(pb_insn), .pb_addr_i(pb_addr),
      .pb_ftq_id_i(pb_ftq_id),
      .pb_idx_o(pb_idx), .pb_ready_o(pb_ready), .pb_ack_o(pb_ack),
      .pb_done_o(pb_done), .pb_abort_o(pb_abort), .pb_busy_o(pb_busy)
  );

  localparam logic [63:0] BASE = PB_BASE;
  // 常用指令码
  localparam logic [31:0] I_ADDI = 32'h0010_0093;   // addi x1,x0,1（32 bit）
  localparam logic [31:0] I_LW   = 32'h0000_2383;   // lw   x7,0(x0)
  localparam logic [31:0] I_CSRW = 32'h3410_1073;   // csrw mepc,x0
  localparam logic [31:0] I_SD   = 32'h00B1_3023;   // sd   x11,0(x2)（uop=2）
  localparam logic [31:0] I_CNOP = 32'h0000_0001;   // c.nop（2 Byte）
  localparam logic [31:0] I_NOP  = 32'h0000_0013;   // addi x0,x0,0

  // negde 后 100 ps 采样（避开 posedge）
  task automatic sample;
    #0.1;
  endtask

  // 打开窗口（1 拍）
  task automatic start_window(input bit itr);
    @(negedge clk);
    pb_start = 1'b1;
    pb_itr   = itr;
    @(posedge clk);
    @(negedge clk);
    pb_start = 1'b0;
    pb_itr   = 1'b0;
    sample();
  endtask

  // 给出一条注入指令。结束点 = 锁存后的下一个 negedge + 0.1ns：
  //   pend_q=1，若下游可接收则 dec_lane0 上已经能看到注入指令。
  task automatic offer(input logic [31:0] insn, input logic [VA_W-1:0] addr,
                       input logic [2:0] ftq, input bit exp_ack, input string nm);
    @(negedge clk);
    pb_vld   = 1'b1;
    pb_insn  = insn;
    pb_addr  = addr;
    pb_ftq_id= ftq;
    sample();
    check(pb_ready === 1'b1, {nm, ": ready"});
    check(pb_ack === exp_ack, {nm, ": ack"});
    @(posedge clk);      // pend_q 在此锁存；idx 自增
    @(negedge clk);      // 组合交付可见拍
    pb_vld = 1'b0;       // pend_q 已置位，本拍不会再被接收
    sample();
  endtask

  // 消费掉在飞的那条（下一个 posedge 清 pend），回到 negedge
  task automatic consume;
    @(posedge clk);
    @(negedge clk);
    sample();
  endtask

  initial begin
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---------------- T1 复位 + 非调试模式透传 -------------------------
    @(negedge clk);
    check(pb_idx === 4'd0, "T1 idx reset 0");
    check(!pb_ready && !pb_busy && !pb_abort && !pb_done, "T1 idle outputs");
    fe_valid[0]   = 1'b1;
    fe_pc[0]      = VA_W'(BASE + 64'h40);
    fe_inst[0]    = I_ADDI;
    fe_len[0]     = 2'd0;
    fe_uop[0]     = 2'd1;
    fe_ftq[0]     = 3'd2;
    fe_pred[0]    = 6'h20;          // is_branch bit（仅透传，不解释）
    fe_ptaken[0]  = 1'b1;
    fe_ptarget[0] = VA_W'(BASE + 64'h80);
    fe_exc[0]     = 1'b0;
    fe_loop_hit   = 1'b1;
    sample();
    check(dec_valid == fe_valid, "T1 dec_valid passthrough");
    check(dec_pc == fe_pc, "T1 dec_pc passthrough");
    check(dec_inst == fe_inst, "T1 dec_inst passthrough");
    check(dec_len == fe_len && dec_uop == fe_uop, "T1 len/uop passthrough");
    check(dec_ftq == fe_ftq, "T1 ftq passthrough");
    check(dec_pred == fe_pred, "T1 pred passthrough");
    check(dec_ptaken == fe_ptaken && dec_ptarget == fe_ptarget, "T1 pred taken/target");
    check(loop_hit == fe_loop_hit, "T1 loop_hit passthrough");
    @(posedge clk);
    @(negedge clk);
    fe_valid = '0; fe_loop_hit = 1'b0;

    // ---------------- T2 调试模式冻结正常流 -----------------------------
    dbg_halted = 1'b1;
    fe_valid[0] = 1'b1; fe_pc[0] = VA_W'(BASE + 64'h100);
    sample();
    check(dec_valid === '0, "T2 normal stream frozen when halted");
    @(posedge clk);
    @(negedge clk);
    fe_valid = '0;

    // ---------------- T3 注入一条：PC/len/uop/pred/ftq ------------------
    start_window(1'b0);
    check(pb_busy === 1'b1, "T3 window open");
    check(pb_idx === 4'd0, "T3 idx starts 0");
    offer(I_ADDI, VA_W'(BASE), 3'd0, 1'b1, "T3 offer #0");
    check(pb_idx === 4'd1, "T3 idx advanced to 1");
    check(dec_valid == 6'b00_0001, "T3 only lane0 valid");
    check(dec_pc[0] == VA_W'(BASE), "T3 injected PC");
    check(dec_inst[0] == I_ADDI, "T3 injected insn");
    check(dec_len[0] == 2'd0, "T3 32-bit len encoding");
    check(dec_uop[0] == 2'd1, "T3 uop count");
    check(dec_pred[0] == fe_predecode_bits(I_ADDI, 2'd0), "T3 pred recomputed from inst");
    check(dec_ptaken[0] == 1'b0 && dec_ptarget[0] == '0, "T3 no prediction side effect");
    check(dec_exc[0] == 1'b0, "T3 no exception side effect");
    for (int i = 1; i < CORE_WIDTH; i++)
      check(dec_valid[i] == 1'b0 && dec_inst[i] == 32'd0, "T3 other lanes empty");
    consume();
    check(dec_valid == '0, "T3 one-shot delivery");

    // ---------------- T4 注入流 + ftq_id + 压缩指令 ---------------------
    offer(I_CNOP, VA_W'(BASE + 64'd4), 3'd5, 1'b1, "T4 offer c.nop");
    check(dec_pc[0] == VA_W'(BASE + 64'd4), "T4 second PC = BASE+4");
    check(dec_inst[0] == I_CNOP && dec_len[0] == 2'd2, "T4 compressed len=2");
    check(dec_ftq[0] == 3'd5, "T4 ftq id from DM");
    consume();
    // SD：uop 信用 = 2
    offer(I_SD, VA_W'(BASE + 64'd8), 3'd5, 1'b1, "T4 offer sd");
    check(dec_uop[0] == 2'd2, "T4 double-store uop credit = 2");
    consume();
    // CSR 指令：pred[2] = is_csr
    offer(I_CSRW, VA_W'(BASE + 64'd12), 3'd5, 1'b1, "T4 offer csrw");
    check(dec_pred[0] == fe_predecode_bits(I_CSRW, 2'd0), "T4 csr pred bits");
    // 预译码位序：{is_branch[5], is_jalr[4], is_call[3], is_ret[2], is_csr[1], is_fence_i[0]}
    check(dec_pred[0][1] == 1'b1, "T4 is_csr bit set");
    consume();

    // ---------------- T5 反压：dec_ready/acc_num=0 保持 pending ---------
    i_dec_ready = 1'b0; i_dec_acc_num = 3'd0;
    offer(I_LW, VA_W'(BASE + 64'd16), 3'd1, 1'b1, "T5 offer lw");
    check(pb_ready === 1'b0, "T5 single outstanding: ready low while pending");
    check(pb_busy === 1'b1, "T5 window still open");
    // phase 2 交付握手：valid 保持到被接收（不依赖 acc_num）
    check(dec_valid == 6'b00_0001, "T5 pending visible on lane0 under backpressure");
    repeat (3) begin
      @(negedge clk);
      sample();
      check(dec_valid == 6'b00_0001, "T5 lane0 valid held under backpressure (loop)");
    end
    // acc_num=0 但 ready=1 不算接收：valid 仍保持，且未被清 pending
    i_dec_ready = 1'b1; i_dec_acc_num = 3'd0;
    sample();
    check(dec_valid == 6'b00_0001, "T5 acc_num=0 does not consume (valid held)");
    i_dec_acc_num = 3'd6;
    sample();
    check(dec_valid[0] === 1'b1 && dec_inst[0] == I_LW, "T5 delivered after backpressure");
    consume();
    i_dec_ready = 1'b1;

    // ---------------- T6 优先级：注入优先于正常流 ----------------------
    // 正常流模拟"重定向目标上的预测 taken 分支"：注入仍必须优先，且不能把
    // 正常流的 target/taken 带进注入条目。
    fe_valid[0] = 1'b1; fe_pc[0] = VA_W'(BASE + 64'h800); fe_inst[0] = I_NOP;
    fe_pred[0] = 6'h20; fe_ptaken[0] = 1'b1; fe_ptarget[0] = VA_W'(BASE + 64'h900);
    offer(I_ADDI, VA_W'(BASE + 64'd20), 3'd0, 1'b1, "T6 offer while fe active");
    check(dec_valid[0] === 1'b1 && dec_pc[0] == VA_W'(BASE + 64'd20),
          "T6 injected beats normal stream");
    check(dec_inst[0] == I_ADDI, "T6 injected insn, not fe insn");
    check(dec_valid[CORE_WIDTH-1:1] == '0, "T6 normal lanes dropped during debug");
    check(dec_ptaken[0] == 1'b0 && dec_ptarget[0] == '0,
          "T6 normal-stream prediction does not leak into injection");
    check(dec_pred[0] == fe_predecode_bits(I_ADDI, 2'd0), "T6 injection pred from own inst");
    consume();
    fe_valid = '0;

    // ---------------- T7 pb_end 透传 done + 关闭窗口 --------------------
    @(negedge clk);
    pb_end = 1'b1;
    sample();
    check(pb_done === 1'b1, "T7 done passthrough on pb_end");
    @(posedge clk);
    @(negedge clk);
    pb_end = 1'b0;
    sample();
    check(pb_busy === 1'b0 && pb_ready === 1'b0, "T7 window closed by pb_end");
    check(pb_done === 1'b0, "T7 done is a pulse");
    // 窗口已关时再给 pb_end：不得产生假 done
    @(negedge clk);
    pb_end = 1'b1;
    sample();
    check(pb_done === 1'b0, "T7 no done outside a window");
    @(posedge clk);
    @(negedge clk);
    pb_end = 1'b0;
    sample();

    // ---------------- T8 idx 推进与饱和（PC 从 PB_BASE 顺序推进）-------
    start_window(1'b0);
    for (int i = 0; i < 16; i++) begin
      logic [3:0] exp_idx;
      exp_idx = (i < 15) ? 4'(i) : 4'hE;
      check(pb_idx == exp_idx, $sformatf("T8 idx before offer %0d", i));
      offer(I_ADDI, VA_W'(BASE + 64'(4*i)), 3'd0, 1'b1, $sformatf("T8 offer %0d", i));
      check(dec_pc[0] == VA_W'(BASE + 64'(4*i)), $sformatf("T8 pc %0d", i));
      consume();
    end
    // 饱和后 idx 保持 4'hE（不再前进，也不会变成 ITR 的 4'hF）
    offer(I_ADDI, VA_W'(BASE), 3'd0, 1'b1, "T8 offer after saturation");
    check(pb_idx == 4'hE, "T8 idx saturates at 4'hE");
    consume();
    @(negedge clk);
    pb_end = 1'b1;
    @(posedge clk);
    @(negedge clk);
    pb_end = 1'b0;
    sample();
    check(!pb_busy, "T8 window closed");

    // ---------------- T9 ITR：单条、idx=4'hF ---------------------------
    start_window(1'b1);
    check(pb_idx == 4'hF, "T9 ITR idx = 4'hF");
    offer(I_CSRW, VA_W'(BASE + 64'd60), 3'd7, 1'b1, "T9 ITR offer");
    check(dec_inst[0] == I_CSRW && dec_pc[0] == VA_W'(BASE + 64'd60),
          "T9 ITR instruction delivered at PB_BASE+60");
    consume();
    check(pb_ready === 1'b0, "T9 no second ITR instruction");
    @(negedge clk);
    pb_vld = 1'b1; pb_insn = I_ADDI;
    sample();
    check(pb_ack === 1'b0, "T9 extra vld not acked after ITR one-shot");
    @(posedge clk);
    @(negedge clk);
    pb_vld = 1'b0;
    pb_end = 1'b1;
    sample();
    check(pb_done === 1'b1, "T9 ITR done");
    @(posedge clk);
    @(negedge clk);
    pb_end = 1'b0;

    // ---------------- T10 halt 打断：丢弃未交付注入 ---------------------
    i_dec_ready = 1'b0; i_dec_acc_num = 3'd0;
    start_window(1'b0);
    offer(I_ADDI, VA_W'(BASE), 3'd0, 1'b1, "T10 offer");
    check(dec_valid == 6'b00_0001, "T10 pending visible before halt");
    @(negedge clk);
    dbg_halt_req = 1'b1;
    sample();
    check(pb_abort === 1'b1, "T10 abort pulse on halt request");
    @(posedge clk);          // abort 在此时刻清窗口/pending
    @(negedge clk);
    dbg_halt_req = 1'b0;
    sample();
    check(pb_busy === 1'b0 && pb_ready === 1'b0, "T10 window dropped by halt");
    check(pb_abort === 1'b0, "T10 abort is a pulse");
    i_dec_ready = 1'b1; i_dec_acc_num = 3'd6;
    sample();
    check(dec_valid === '0, "T10 aborted injection never delivered");

    // ---------------- T11 退出调试（step/halt 撤销）也会丢弃 -----------
    // 注意：下游此时是**可接收**的（acc_num=6），用来证明"abort 与交付同拍时
    // abort 优先"——不能出现已交付给 rename 又告诉 DM 被丢弃。
    i_dec_ready = 1'b0; i_dec_acc_num = 3'd0;
    start_window(1'b0);
    offer(I_ADDI, VA_W'(BASE), 3'd0, 1'b1, "T11 offer");
    check(dec_valid == 6'b00_0001, "T11 pending visible before resume");
    @(negedge clk);
    i_dec_ready = 1'b1; i_dec_acc_num = 3'd6;
    dbg_halted = 1'b0;        // 退出调试（正常取指恢复）
    fe_valid[0] = 1'b1; fe_pc[0] = VA_W'(BASE + 64'h200); fe_inst[0] = I_ADDI;
    sample();
    check(pb_abort === 1'b1, "T11 abort on leaving debug mode");
    check(dec_valid == fe_valid && dec_pc[0] == VA_W'(BASE + 64'h200),
          "T11 normal stream immediately passes through after resume");
    @(posedge clk);
    @(negedge clk);
    fe_valid = '0;
    sample();
    check(!pb_abort && !pb_busy, "T11 injection gone after resume");

    // ---------------- T12 复位清状态（第二次复位）--------------------
    @(negedge clk);
    rst_n = 1'b0;
    @(posedge clk);
    @(negedge clk);
    sample();
    check(pb_idx === 4'd0 && !pb_ready && !pb_busy && dec_valid === '0,
          "T12 reset clears injection state");

    $display("TB dbg_pb: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_dbg_pb failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_dbg_pb timeout");
  end
endmodule
