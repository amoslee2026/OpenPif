// tb_lq_win.sv —— LQ 空闲索引候选窗口（I-LQ-RSV-400 降面积版）单元回归
//
// 判据（每拍，沿后比较）：
//   T2  win_o[k] == 参考模型的第 k 个置位（k < WIN）；win_cnt_o == min(|avail|, WIN)。
//   参考模型 = "升序取 avail 的前 WIN 个置位"，与 RTL 的 rank-select 同口径。
// 覆盖：复位（全空闲）、全空、稀疏、随机（含单 bit / 连续段 / 高段）、窗口边界
//   （|avail| < WIN / == WIN / > WIN）。
`timescale 1ns/1ps
module tb_lq_win;

  localparam int ENT = 128;
  localparam int AW  = 7;
  localparam int WIN = 12;

  int checks = 0, errors = 0;
  task automatic chk(input logic cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  logic [ENT-1:0]       avail;
  logic [WIN-1:0][AW-1:0] win;
  logic [3:0]           win_cnt;

  openpif_lq_win #(.ENTRIES(ENT), .AW(AW), .WIN(WIN), .CW(4)) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .avail_i (avail), .win_o (win), .win_cnt_o (win_cnt));

  // ---- 参考模型 ----
  int ref_cnt = 0;
  int ref_w [WIN];
  function automatic void ref_calc(input logic [ENT-1:0] m);
    ref_cnt = 0;
    for (int i = 0; i < ENT && ref_cnt < WIN; i++)
      if (m[i]) begin ref_w[ref_cnt] = i; ref_cnt++; end
  endfunction

  function automatic int ref_total(input logic [ENT-1:0] m);
    int c = 0;
    for (int i = 0; i < ENT; i++) c += int'(m[i]);
    return c;
  endfunction

  task automatic cmp(input string tag);
    automatic int expn = ref_total(avail);
    expn = (expn > WIN) ? WIN : expn;
    chk(int'(win_cnt) == expn, $sformatf("%s cnt=%0d exp %0d", tag, win_cnt, expn));
    for (int k = 0; k < WIN && k < ref_cnt; k++)
      chk(int'(win[k]) == ref_w[k], $sformatf("%s win[%0d]=%0d exp %0d", tag, k, win[k], ref_w[k]));
  endtask

  // 驱动一拍：avail 变化 → 该变化在下一拍体现到 win（沿后比较）
  task automatic step(input logic [ENT-1:0] m, input string tag);
    avail = m;
    ref_calc(m);
    @(negedge clk);          // 取 avail 后过一拍，win 已寄存该 avail
    cmp(tag);
    avail = m;               // 保持
  endtask

  initial begin
    avail = '1; ref_cnt = 0;   // 复位态 = LQ 全空（与设计一致，reset 常量 WIN 才自洽）
    repeat (2) @(posedge clk);
    rst_n = 1;
    // 复位态：window = 0..WIN-1，cnt = WIN
    chk(int'(win_cnt) == WIN, "reset cnt == WIN");
    for (int k = 0; k < WIN; k++) chk(int'(win[k]) == k, "reset win identity");
    @(negedge clk);

    // 1) 全空闲
    step('1, "all-free");

    // 2) 全空
    step('0, "all-empty");

    // 3) 稀疏
    begin
      automatic logic [ENT-1:0] m = '0;
      m[3] = 1; m[17] = 1; m[64] = 1; m[127] = 1;
      step(m, "sparse");
    end

    // 4) 恰好 WIN 个
    begin
      automatic logic [ENT-1:0] m = '0;
      for (int i = 0; i < WIN; i++) m[50 + i] = 1;
      step(m, "exact-WIN");
    end

    // 5) 少于 WIN 个（3 个）
    begin
      automatic logic [ENT-1:0] m = '0;
      m[0] = 1; m[99] = 1; m[127] = 1;
      step(m, "fewer-than-WIN");
    end

    // 6) 随机 2000 拍（含连续段/单 bit/全 1 交替）
    for (int t = 0; t < 2000; t++) begin
      automatic logic [ENT-1:0] m;
      case (t % 5)
        0: begin m = '0; for (int i = 0; i < 16; i++) m[i] = 1'b1; end
        1: begin m = '0; m[$urandom % ENT] = 1'b1; end
        2: begin m = '1; for (int i = 0; i < 8; i++) m[$urandom % ENT] = 1'b0; end
        3: begin m = '0; for (int i = 0; i < 40; i++) m[$urandom % ENT] = 1'b1; end
        default: begin m = '0; for (int i = 0; i < ENT; i++) m[i] = ($urandom % 3) != 0; end
      endcase
      step(m, $sformatf("rand t=%0d", t));
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

endmodule
