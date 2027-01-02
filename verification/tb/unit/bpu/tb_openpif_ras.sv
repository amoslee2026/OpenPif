// tb_openpif_ras.sv — RAS 单元 TB：call/ret、溢出 ovf、检查点恢复、撤销日志、使能
//
// 覆盖（M-05）：C7 深栈（>8）精确恢复 + 日志 5 位栈索引；C8 撤销 >8 项清栈重建；
//              C9 撤销计数不得因 4 位回卷被误判为「0 项」
`timescale 1ns/1ps
module tb_openpif_ras;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic                          i_ras_en, i_restore_valid, i_inval, o_unreliable;
  logic [BPU_FETCH_BLOCKS-1:0]   i_push, i_pop;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] i_push_addr, o_top;
  logic [1:0]                    o_ovf;
  logic [BPU_RAS_PTR_W-1:0]      o_ptr;
  logic [1:0]                    i_chk_valid;
  logic [1:0][BPU_BR_ID_W-1:0]   i_chk_br_id;
  logic [BPU_BR_ID_W-1:0]        i_restore_br_id;

  openpif_ras dut (
      .clk_i (clk), .rst_n (rst_n), .i_ras_en (i_ras_en),
      .i_push (i_push), .i_pop (i_pop), .i_push_addr (i_push_addr),
      .o_top (o_top), .o_ovf (o_ovf), .o_ptr (o_ptr), .o_unreliable (o_unreliable),
      .i_chk_valid (i_chk_valid), .i_chk_br_id (i_chk_br_id),
      .i_restore_valid (i_restore_valid), .i_restore_br_id (i_restore_br_id),
      .i_inval (i_inval)
  );

  task automatic push_one(input logic [VA_W-2:0] a);
    @(negedge clk);
    i_push[0] = 1'b1;
    i_push_addr[0] = a;
    @(negedge clk);
    i_push[0] = 1'b0;
  endtask

  task automatic pop_one(output logic [VA_W-2:0] top);
    @(negedge clk);
    top = o_top[0];            // pop 之前的栈顶
    i_pop[0] = 1'b1;
    @(negedge clk);
    i_pop[0] = 1'b0;
  endtask

  initial begin
    i_ras_en = 1'b1; i_push = '0; i_pop = '0; i_push_addr = '0;
    i_chk_valid = '0; i_chk_br_id = '0; i_restore_valid = 1'b0;
    i_restore_br_id = '0; i_inval = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // --- C1：12 层嵌套 call ------------------------------------------------
    for (int i = 0; i < 12; i++) begin
      push_one(VA_W'(16'h100 + i*4) >> 1);
    end
    chk(o_ptr == 6'd12, "C1 ptr == 12 after 12 pushes");
    chk(o_ovf == 2'd0, "C1 no overflow");
    chk(o_top[0] == (VA_W'(16'h100 + 11*4) >> 1), "C1 top == last push");

    // --- C2：12 层返回，地址逆序且全部命中 --------------------------------
    for (int i = 11; i >= 0; i--) begin
      logic [VA_W-2:0] t;
      pop_one(t);
      chk(t == (VA_W'(16'h100 + i*4) >> 1), "C2 ret target matches call site");
    end
    chk(o_ptr == 6'd0, "C2 ptr back to 0");

    // --- C3：40 层 push ⇒ ptr=32、ovf 饱和为 3 ----------------------------
    for (int i = 0; i < 40; i++) begin
      push_one(VA_W'(16'h400 + i*4) >> 1);
    end
    chk(o_ptr == 6'd32, "C3 ptr == 32");
    chk(o_ovf == 2'd3, "C3 ovf saturated at 3");

    // --- C4：pop 先减 ovf，不塌栈 -----------------------------------------
    for (int i = 0; i < 3; i++) begin
      logic [VA_W-2:0] t;
      pop_one(t);
    end
    chk(o_ovf == 2'd0, "C4 ovf drained first");
    chk(o_ptr == 6'd32, "C4 stack intact while draining ovf");
    begin
      logic [VA_W-2:0] t;
      pop_one(t);
    end
    chk(o_ptr == 6'd31, "C4 stack pops after ovf drained");

    // --- C5：检查点恢复（压 3 个后快照，再压 2 个，恢复）------------------
    @(negedge clk);
    i_inval = 1'b1;
    @(negedge clk);
    i_inval = 1'b0;
    chk(o_ptr == 6'd0, "C5 inval clears ptr");
    push_one(VA_W'(16'h800) >> 1);
    push_one(VA_W'(16'h804) >> 1);
    push_one(VA_W'(16'h808) >> 1);
    @(negedge clk);
    i_chk_valid = 2'b01;
    i_chk_br_id[0] = 2'd0;
    @(negedge clk);
    i_chk_valid = '0;
    push_one(VA_W'(16'h80c) >> 1);
    push_one(VA_W'(16'h810) >> 1);
    chk(o_ptr == 6'd5, "C5 ptr == 5 before restore");
    @(negedge clk);
    i_restore_valid = 1'b1;
    i_restore_br_id = 2'd0;
    @(negedge clk);
    i_restore_valid = 1'b0;
    chk(o_ptr == 6'd3, "C5 ptr restored to checkpoint");
    chk(o_top[0] == (VA_W'(16'h808) >> 1), "C5 top restored");

    // --- C6：RS=0 时停止 push/pop ----------------------------------------
    i_ras_en = 1'b0;
    push_one(VA_W'(16'h900) >> 1);
    chk(o_ptr == 6'd3, "C6 push ignored when RS=0");
    chk(o_top[0] == '0, "C6 top masked when RS=0");
    i_ras_en = 1'b1;

    // --- C7：>8 深度下的精确恢复 + 日志索引不被截断（M-05）----------------
    // 旧实现：日志只存 idx[2:0]、撤销条数 = 4 位计数差 ⇒ 深栈下撤销写错槽位。
    @(negedge clk); i_inval = 1'b1;
    @(negedge clk); i_inval = 1'b0;
    chk(o_ptr == 6'd0, "C7 inval clears before depth test");
    for (int i = 0; i < 12; i++) push_one(VA_W'(16'h2000 + i*4) >> 1);
    chk(o_ptr == 6'd12, "C7 12 deep");
    @(negedge clk); i_chk_valid = 2'b10; i_chk_br_id[1] = 2'd1;
    @(negedge clk); i_chk_valid = '0;
    for (int i = 0; i < 6; i++) push_one(VA_W'(16'h3000 + i*4) >> 1);
    chk(o_ptr == 6'd18, "C7 18 after 6 more pushes");
    chk(dut.log_e_idx[0] == 5'd17, "C7 log keeps full 5-bit stack index");
    @(negedge clk); i_restore_valid = 1'b1; i_restore_br_id = 2'd1;
    @(negedge clk); i_restore_valid = 1'b0;
    chk(o_ptr == 6'd12, "C7 exact restore of 6 pushes at depth 18");
    chk(o_unreliable == 1'b0, "C7 6-entry undo is reliable");

    // --- C8：撤销 >8 项 ⇒ 清栈重建并置 unreliable（M-05 的「>8 上限」）------
    @(negedge clk); i_inval = 1'b1;
    @(negedge clk); i_inval = 1'b0;
    for (int i = 0; i < 12; i++) push_one(VA_W'(16'h2400 + i*4) >> 1);
    @(negedge clk); i_chk_valid = 2'b10; i_chk_br_id[1] = 2'd2;
    @(negedge clk); i_chk_valid = '0;
    for (int i = 0; i < 9; i++) push_one(VA_W'(16'h3400 + i*4) >> 1);
    chk(o_ptr == 6'd21, "C8 21 after 9 more pushes");
    @(negedge clk); i_restore_valid = 1'b1; i_restore_br_id = 2'd2;
    @(negedge clk); i_restore_valid = 1'b0;
    chk(o_ptr == 6'd0, "C8 >8 undo rebuilds instead of partial undo");
    chk(o_unreliable == 1'b1, "C8 rebuild flagged unreliable");
    // 精确恢复必须清掉 unreliable
    push_one(VA_W'(16'h2800) >> 1);
    push_one(VA_W'(16'h2804) >> 1);
    @(negedge clk); i_chk_valid = 2'b01; i_chk_br_id[0] = 2'd3;
    @(negedge clk); i_chk_valid = '0;
    push_one(VA_W'(16'h2808) >> 1);
    @(negedge clk); i_restore_valid = 1'b1; i_restore_br_id = 2'd3;
    @(negedge clk); i_restore_valid = 1'b0;
    chk(o_ptr == 6'd2, "C8b exact restore after rebuild");
    chk(o_unreliable == 1'b0, "C8b exact restore clears unreliable");

    // --- C9：撤销计数 4 位回卷的回归（16 次 push 不得误判为 0 次）----------
    // 旧实现 undo_num = log_cnt - chk_cnt（4 位）在 16 次 push 后回卷成 0，
    // 于是「日志早已被覆盖」被当成「无撤销项」，栈停在被污染的中间状态。
    @(negedge clk); i_inval = 1'b1;
    @(negedge clk); i_inval = 1'b0;
    for (int i = 0; i < 8; i++) push_one(VA_W'(16'h4000 + i*4) >> 1);
    @(negedge clk); i_chk_valid = 2'b01; i_chk_br_id[0] = 2'd0;
    @(negedge clk); i_chk_valid = '0;
    for (int i = 0; i < 16; i++) push_one(VA_W'(16'h5000 + i*4) >> 1);
    chk(o_ptr == 6'd24, "C9 24 deep before restore");
    @(negedge clk); i_restore_valid = 1'b1; i_restore_br_id = 2'd0;
    @(negedge clk); i_restore_valid = 1'b0;
    chk(o_ptr == 6'd0, "C9 16-push wrap is treated as overflow, not as 0 undo");
    chk(o_unreliable == 1'b1, "C9 wrap case flagged unreliable");

    $display("TB ras: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_ras");
    else             $display("FAILED tb_openpif_ras");
    $finish;
  end

endmodule
