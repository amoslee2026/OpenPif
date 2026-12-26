// tb_openpif_lq_fifo.sv —— LQ 空闲索引 FIFO（I-LQ-RSV-400）单元回归
//
// 判据：每拍把 DUT 的队头（slot 0..5）与 cnt 与**参考队列模型**比较；覆盖
//   reset / 重建（升序、稀疏）/ 出队 / 入队 / 同时进出 / 指针回绕 / 过取与溢入钳位 /
//   随机混合。参考模型与 DUT 的四条语义逐条对齐：
//     · 出队钳到 cnt，再按 pop_n 前移；
//     · 入队写入队尾（head + cnt_old，出队前口径），装不下的丢弃；
//     · 重建：升序第 k 个置位 → slot k，head=0，cnt=popcount；
//     · 复位：全空闲、恒等序列。
`timescale 1ns/1ps
module tb_lq_fifo;

  localparam int ENT = 128;
  localparam int AW  = 7;
  localparam int PW  = 6;   // 队头窗口
  localparam int PSH = 8;   // 入队口数

  int checks = 0, errors = 0;
  task automatic chk(input logic cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  logic                 rebuild;
  logic [ENT-1:0]       rebuild_free;
  logic [PSH-1:0]       push_vld;
  logic [PSH-1:0][AW-1:0] push_idx;
  logic [2:0]           pop_n;
  logic [PW-1:0][AW-1:0] head_idx;
  logic [7:0]           cnt_o;

  openpif_lq_fifo #(.ENTRIES(ENT), .AW(AW), .POPW(PW), .PUSHW(PSH)) dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .push_vld_i (push_vld), .push_idx_i (push_idx),
      .pop_n_i (pop_n), .head_idx_o (head_idx),
      .rebuild_i (rebuild), .rebuild_free_i (rebuild_free),
      .cnt_o (cnt_o));

  // ---- 参考队列（环形：head/cnt）----
  int ref_q[ENT];
  int ref_head = 0, ref_cnt = 0;

  function automatic int ref_at(input int k);
    return ref_q[(ref_head + k) % ENT];
  endfunction

  function automatic void ref_rebuild(input logic [ENT-1:0] m);
    ref_cnt = 0; ref_head = 0;
    for (int i = 0; i < ENT; i++)
      if (m[i]) begin ref_q[ref_cnt] = i; ref_cnt++; end
  endfunction

  function automatic void ref_step(input logic [PSH-1:0] pv,
                                   input logic [PSH-1:0][AW-1:0] pi,
                                   input int pn);
    automatic int pe = (pn > ref_cnt) ? ref_cnt : pn;
    automatic int psh = 0;
    ref_head = (ref_head + pe) % ENT;
    ref_cnt -= pe;
    for (int k = 0; k < PSH; k++) if (pv[k]) psh++;
    if (psh > (ENT - ref_cnt)) psh = ENT - ref_cnt;
    begin : do_push
      automatic int pk = 0;
      for (int k = 0; k < PSH; k++) begin
        if (pv[k]) begin
          if (pk < psh) ref_q[(ref_head + ref_cnt + pk) % ENT] = int'(pi[k]);
          pk++;
        end
      end
    end
    ref_cnt += psh;
  endfunction

  task automatic cmp(input string tag);
    automatic int hd = (ref_cnt < PW) ? ref_cnt : PW;
    for (int l = 0; l < hd; l++)
      chk(int'(head_idx[l]) == ref_at(l),
          $sformatf("%s head[%0d]=%0d exp %0d", tag, l, head_idx[l], ref_at(l)));
    chk(int'(cnt_o) == ref_cnt, $sformatf("%s cnt=%0d exp %0d", tag, cnt_o, ref_cnt));
  endtask

  // 驱动一拍：把本拍输入交给 DUT 与参考模型（在 negedge 采样）
  task automatic step(input logic [PSH-1:0] pv, input logic [PSH-1:0][AW-1:0] pi,
                      input int pn, input string tag);
    push_vld = pv; push_idx = pi; pop_n = 3'(pn);
    ref_step(pv, pi, pn);
    @(negedge clk);
    push_vld = '0; push_idx = '0; pop_n = '0;
    cmp(tag);
  endtask

  initial begin
    rebuild = 0; rebuild_free = '0; push_vld = '0; push_idx = '0; pop_n = '0;
    repeat (2) @(posedge clk);
    rst_n = 1;
    @(negedge clk);
    // 1) 复位：全空闲、恒等序列
    ref_rebuild('1);
    chk(int'(cnt_o) == ENT, "reset cnt == ENT");
    cmp("reset-all-free");

    // 2) 重建：升序全空闲
    rebuild_free = '1; rebuild = 1;
    @(negedge clk); rebuild = 0;
    ref_rebuild('1);
    cmp("rebuild-all");

    // 3) 出队 3 条
    step('0, '0, 3, "pop3");

    // 4) 入队 2 条（乱序索引），同时再出队 1 条
    begin
      automatic logic [PSH-1:0][AW-1:0] pi;
      pi = '0; pi[0] = AW'(7); pi[1] = AW'(1);
      step(8'b0000_0011, pi, 1, "push2-pop1");
    end

    // 5) 过取钳位：pop_n=7 而 cnt 很小
    step('0, '0, 7, "pop-clamp");

    // 6) 指针回绕：先填满到接近末尾再进出
    begin
      automatic logic [ENT-1:0] m;
      m = '0;
      for (int i = 0; i < 120; i++) m[i] = 1'b1;   // 稀疏区 + 尾部
      rebuild_free = m; rebuild = 1;
      @(negedge clk); rebuild = 0;
      ref_rebuild(m);
      cmp("rebuild-sparse");
    end
    for (int t = 0; t < 40; t++) begin
      automatic logic [PSH-1:0][AW-1:0] pi;
      automatic logic [PSH-1:0] pv;
      automatic logic [ENT-1:0] inq;
      pv = '0; pi = '0;
      inq = '0;
      for (int i = 0; i < ref_cnt; i++) inq[ref_at(i)] = 1'b1;
      // 从「不在队列里」的索引里挑释放（合法的释放事件）
      for (int k = 0; k < PSH; k++) begin
        if (($urandom % 4) == 0) begin
          automatic logic [AW-1:0] c;
          c = AW'($urandom % ENT);
          for (int t2 = 0; t2 < ENT; t2++)
            if (!inq[c]) break; else c = AW'(c + 1'b1);
          pv[k] = 1'b1; pi[k] = c; inq[c] = 1'b1;
        end
      end
      step(pv, pi, $urandom % 7, $sformatf("wrap t=%0d", t));
    end

    // 7) 随机混合 800 拍（含重建、溢入钳位）
    for (int t = 0; t < 800; t++) begin
      automatic logic [PSH-1:0][AW-1:0] pi;
      automatic logic [PSH-1:0] pv;
      automatic logic [ENT-1:0] inq;
      automatic int pn;
      if (($urandom % 64) == 0) begin
        automatic logic [ENT-1:0] m;
        m = '0;
        for (int i = 0; i < ENT; i++) m[i] = (($urandom % 3) != 0);
        rebuild_free = m; rebuild = 1;
        @(negedge clk); rebuild = 0;
        ref_rebuild(m);
        cmp($sformatf("rand-rebuild t=%0d", t));
        continue;
      end
      pv = '0; pi = '0;
      inq = '0;
      for (int i = 0; i < ref_cnt; i++) inq[ref_at(i)] = 1'b1;
      // 允许少量非法（重复/在队）入队，验证「集合不重复」由调用方保证——
      //   这里刻意只发合法释放，另用 pv 全 1 制造溢入钳位。
      for (int k = 0; k < PSH; k++)
        if (($urandom % 5) == 0) pv[k] = 1'b1;
      for (int k = 0; k < PSH; k++) begin
        automatic logic [AW-1:0] c;
        c = AW'($urandom % ENT);
        if (pv[k]) begin
          for (int t2 = 0; t2 < ENT; t2++)
            if (!inq[c]) break; else c = AW'(c + 1'b1);
          inq[c] = 1'b1;
        end
        pi[k] = c;
      end
      pn = $urandom % 7;
      step(pv, pi, pn, $sformatf("rand t=%0d", t));
    end

    // 8) 满队列 + 入队：全部丢弃（钳位），不破坏内容
    begin
      automatic logic [ENT-1:0] m;
      m = '1; rebuild_free = m; rebuild = 1;
      @(negedge clk); rebuild = 0;
      ref_rebuild(m);
      step(8'hFF, '{7'd1, 7'd2, 7'd3, 7'd4, 7'd5, 7'd6, 7'd7, 7'd8}, 0, "full-push-clamp");
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

endmodule
