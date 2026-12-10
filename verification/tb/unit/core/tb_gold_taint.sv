// =============================================================================
// tb_gold_taint.sv — gold_taint_track 的定向自检（< 1 s）
//   证明：tainted store 的地址对其后 load 命中；干净 store 覆盖后出集；
//   其它地址不命中；hit 计数正确。
// =============================================================================
`timescale 1ns/1ps
module tb_gold_taint;
  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  logic        st_v = 1'b0;
  logic [63:0] st_addr = '0;
  logic        st_taint = 1'b0;
  logic        ld_v = 1'b0;
  logic [63:0] ld_addr = '0;
  logic        ld_taint;
  logic [31:0] hit_cnt;

  int pass = 0, fail = 0;

  gold_taint_track dut (
    .clk_i      (clk),
    .rst_n_i    (rst_n),
    .st_v_i     (st_v),
    .st_addr_i  (st_addr),
    .st_taint_i (st_taint),
    .ld_v_i     (ld_v),
    .ld_addr_i  (ld_addr),
    .ld_taint_o (ld_taint),
    .hit_cnt_o  (hit_cnt)
  );

  always #5 clk = ~clk;

  task automatic tick; @(posedge clk); #1; endtask

  task automatic do_store(input logic [63:0] a, input logic t);
    st_v = 1'b1; st_addr = a; st_taint = t;
    tick();
    st_v = 1'b0;
  endtask

  task automatic check_load(input logic [63:0] a, input bit exp, input string nm);
    ld_v = 1'b1; ld_addr = a; #1;
    if (ld_taint !== exp) begin
      fail++;
      $display("FAIL: %s addr=%016x expect=%0b got=%0b", nm, a, exp, ld_taint);
    end else pass++;
    @(posedge clk); #1;
    ld_v = 1'b0;
  endtask

  initial begin
    repeat (2) tick();
    rst_n = 1'b1;
    repeat (2) tick();

    // 1) tainted store 0x1000 -> load 命中
    do_store(64'h1000, 1'b1);
    check_load(64'h1000, 1'b1, "tainted store A -> load A");
    // 2) 其它地址不命中
    check_load(64'h2000, 1'b0, "tainted store A -> load B");
    // 3) 干净 store 覆盖同地址 -> 出集
    do_store(64'h1000, 1'b0);
    check_load(64'h1000, 1'b0, "clean overwrite A -> load A");
    // 4) 再来一个 tainted 地址
    do_store(64'h3000, 1'b1);
    check_load(64'h3000, 1'b1, "tainted store C -> load C");
    // 5) 计数 = 2
    if (hit_cnt !== 32'd2) begin
      fail++;
      $display("FAIL: hit_cnt expect=2 got=%0d", hit_cnt);
    end else pass++;
    // 6) ld_v=0 不计数
    ld_v = 1'b0; #1;
    tick();
    if (hit_cnt !== 32'd2) begin
      fail++;
      $display("FAIL: hit_cnt changed without ld_v: %0d", hit_cnt);
    end else pass++;

    $display("TB tb_gold_taint: PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end
endmodule
