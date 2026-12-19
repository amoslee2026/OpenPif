// tb_iq_dispatch_credit.sv — IQ 派发信用 / 空槽覆盖 定向回归（I-173）
//
// 为什么需要它
//   `perf/issueperf` 在 CoreMark i10 上抓到一次**确定性死锁**：ROB head 是一条
//   ALU 指令（`subw`），`completed_q=0` 且它的 IQ 项**已从分区里消失**。逐拍
//   证据（cycle 931529..931532）指向两处既有缺陷：
//     D1 分区记账不一致：`openpif_dispatch.sv` 的 `lane_part` 是 IQ `fu_to_part`
//        的本地拷贝，缺 `FU_NOP`（非法指令/取指异常 uop）⇒ dispatch 按 MEM 记账，
//        而 IQ 把 `FU_NOP` 落进 **ALU**（48 槽）⇒ ALU 超发。
//     D2 空槽分配：`openpif_iq_part` 的分配扫描在 `disp_valid` 条数 > 空槽数时，
//        未分配 lane 的 `wr_idx` 停在默认值 **0**，阵列写使能仍生效 ⇒ **覆盖槽 0
//        的最老活项**（槽 0 恒是最老项，通常就是 ROB head）⇒ 该项永久没有 IQ 项。
//
//   本 TB 在 **IQ 边界**上复现这两种"超发"输入，断言修复后的两条不变量：
//     ① `disp_valid` 条数 > 空槽数 ⇒ **不覆盖任何活项**（超发的 lane 直接丢弃，
//        并由 RTL 的 SIM 断言 `over-dispatch` 报出来）；
//     ② 取指异常 uop（`exc_valid=1`，`fu=FU_NOP`）**不占用任何分区槽**（ROB 在
//        派发拍就把它置完成，执行单元不会产生完成项）。
//
//   修复前（`git show HEAD:rtl/issue/openpif_iq.sv`）两条都失败 ⇒ 用例有鉴别力：
//     MUT=legacy-iq bash verification/tb/unit/issue/run.sh tb_iq_dispatch_credit
//   期望输出 `MUT-KILLED`（旧实现按预期 FAIL）。
//
// 用法: bash verification/tb/unit/issue/run.sh  （缺省包含本 TB）
`timescale 1ns/1ps
module tb_iq_dispatch_credit;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;

  localparam int ALU_N = 48;   // = IQ_ALU_N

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

  // ALU 分区内部（判"活项是否被覆盖"）；分区名在 issue_top 里是 u_iq.u_alu。
  wire [ALU_N-1:0]       alu_valid_q = dut.u_iq.u_alu.valid_q;
  wire [ALU_N-1:0][7:0]  alu_rt_q    = dut.u_iq.u_alu.rt_q;

  // 一条"永不就绪"的 ALU uop：src0 指向一个没人写的 preg ⇒ 在 IQ 里常驻。
  function automatic uop_t mk_alu_stuck(input logic [7:0] tag);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_ALU;
    u.rob_tag     = tag;
    u.src_preg[0] = 9'(tag);
    u.src_ready   = 3'b000;      // 源未就绪、且不会有唤醒 ⇒ 常驻
    u.dst_preg[0] = 9'(tag);
    u.pc          = 39'h8000_0000;
    u.inst        = 32'h0000_0013;   // addi x0,x0,0 形态（仅为可读性）
    return u;
  endfunction

  // 一条取指异常/非法指令 uop：fu=FU_NOP + exc_valid（ROB 派发期直接完成）。
  function automatic uop_t mk_exc(input logic [7:0] tag);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_NOP;
    u.rob_tag     = tag;
    u.exc_valid   = 1'b1;
    u.exc_cause   = EXC_ILLEGAL;
    u.src_ready   = 3'b111;
    u.pc          = 39'h5c;
    u.inst        = 32'h0000_0000;
    return u;
  endfunction

  task automatic idle();
    disp_valid = '0; disp_uop = '0; wb_valid = '0; wb_tag = '0;
    flush_valid = 1'b0; redirect_valid = 1'b0; flush_tag = '0;
    issue_ready = 8'hFF;
    @(negedge clk);
  endtask

  // 清空所有分区
  task automatic flush_all();
    disp_valid = '0; disp_uop = '0; issue_ready = 8'd0; wb_valid = '0;
    @(negedge clk);
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk); #0.1;
    flush_valid = 1'b0;
    @(negedge clk); #0.1;
    issue_ready = 8'hFF;
  endtask

  // 某 tag 是否仍在 ALU 分区（活项）
  function automatic bit tag_present(input logic [7:0] tag);
    bit hit = 1'b0;
    for (int i = 0; i < ALU_N; i++) if (alu_valid_q[i] && (alu_rt_q[i] == tag)) hit = 1'b1;
    return hit;
  endfunction

  // 派发 6 条 stuck ALU uop 一拍
  task automatic disp6_alu(input int base_tag);
    disp_valid = 6'h3F;
    for (int l = 0; l < 6; l++) disp_uop[l] = mk_alu_stuck(8'(base_tag + l));
    @(negedge clk); #0.1;
    disp_valid = '0; disp_uop = '0;
  endtask

  // 派发 6 条异常 uop 一拍
  task automatic disp6_exc(input int base_tag);
    disp_valid = 6'h3F;
    for (int l = 0; l < 6; l++) disp_uop[l] = mk_exc(8'(base_tag + l));
    @(negedge clk); #0.1;
    disp_valid = '0; disp_uop = '0;
  endtask

  integer present;
  bit     ok;

  initial begin
    rst_n = 1'b0;
    idle(); repeat (3) @(negedge clk);
    rst_n = 1'b1;
    idle();

    // ================= 场景 ①：disp_valid 条数 > 空槽数（D2）=================
    // 填满 ALU 分区（48 项，8 拍 × 6），然后继续派发 2 拍"多出来的"lane。
    flush_all();
    chk(free_all[0] == 7'(ALU_N), "fill: ALU IQ empty at start");
    for (int c = 0; c < 8; c++) disp6_alu(10 + 6 * c);   // tags 10..57
    #0.1;
    chk(free_all[0] == 7'd0, "fill: ALU IQ full (free_o == 0)");
    present = 0;
    for (int t = 10; t < 58; t++) if (tag_present(8'(t))) present++;
    chk(present == ALU_N, "fill: all 48 dispatched tags resident");

    // 超发：6 lane，全部没有槽
    disp6_alu(120);
    #0.1;
    present = 0;
    for (int t = 10; t < 58; t++) if (tag_present(8'(t))) present++;
    chk(present == ALU_N, "overdispatch: no live entry clobbered (48 intact)");
    ok = 1'b1;
    for (int t = 120; t < 126; t++) if (tag_present(8'(t))) ok = 1'b0;
    chk(ok, "overdispatch: unassigned lanes not written");
    chk(free_all[0] == 7'd0, "overdispatch: free_o unchanged");
    idle();

    // ================= 场景 ②：取指异常 uop 洪流 + ALU 接近满（D1）==========
    flush_all();
    for (int c = 0; c < 7; c++) disp6_alu(30 + 6 * c);   // 42 项
    disp_valid = 6'h1F;                                  // 再 5 项 ⇒ 47
    for (int l = 0; l < 5; l++) disp_uop[l] = mk_alu_stuck(8'(72 + l));
    @(negedge clk); #0.1;
    disp_valid = '0; disp_uop = '0;
    #0.1;
    chk(free_all[0] == 7'd1, "exc-flood: ALU IQ nearly full (free_o == 1)");
    present = 0;
    for (int t = 30; t < 77; t++) if (tag_present(8'(t))) present++;
    chk(present == 47, "exc-flood: 47 live entries before flood");

    // 4 拍异常 uop 洪流（24 条，全部 fu=FU_NOP / exc_valid=1）
    for (int c = 0; c < 4; c++) begin
      disp6_exc(200 + 6 * c);
    end
    #0.1;
    present = 0;
    for (int t = 30; t < 77; t++) if (tag_present(8'(t))) present++;
    chk(present == 47, "exc-flood: no live entry clobbered by exception uops");
    chk(free_all[0] == 7'd1, "exc-flood: exception uops consume no slot");

    // 单条异常 uop 同样不占槽
    disp_valid = 6'h01; disp_uop[0] = mk_exc(8'd250);
    @(negedge clk); #0.1;
    disp_valid = '0; disp_uop = '0;
    #0.1;
    chk(free_all[0] == 7'd1, "exc-single: exception uop consumes no slot");

    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_iq_dispatch_credit failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_iq_dispatch_credit timeout");
  end
endmodule
