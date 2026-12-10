// tb_openpif_sq_fifo.sv —— SQ 空闲索引 FIFO（F1 / I-631）单元回归
//
// 判据：每拍把 DUT 的 head（slot 0..5）与 cnt 与**参考队列模型**比较；覆盖
//   reset / 重建（升序）/ 出队 / drain 入队 / flush 丢弃入队 / 随机混合。
`timescale 1ns/1ps
module tb_openpif_sq_fifo;

  localparam int ENT = 96;
  localparam int AW  = 7;
  localparam int PW  = 6;
  localparam int CN  = 6;   // 检查的队头条数

  int checks = 0, errors = 0;
  task automatic chk(input logic cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  logic              rel_vld;
  logic [AW-1:0]     rel_idx;
  logic [PW-1:0]     fdrop_vld;
  logic [PW-1:0][AW-1:0] fdrop_idx;
  logic [2:0]        pop_n;
  logic [PW-1:0][AW-1:0] head_idx;
  logic              rebuild;
  logic [ENT-1:0]    rebuild_free;
  logic [7:0]        cnt_o;

  openpif_sq_fifo #(.ENTRIES(ENT), .AW(AW), .POPW(PW), .PUSHW(PW+1)) dut (
      .clk_i(clk), .rst_n_i(rst_n),
      .rel_vld_i(rel_vld), .rel_idx_i(rel_idx),
      .fdrop_vld_i(fdrop_vld), .fdrop_idx_i(fdrop_idx),
      .pop_n_i(pop_n), .head_idx_o(head_idx),
      .rebuild_i(rebuild), .rebuild_free_i(rebuild_free),
      .cnt_o(cnt_o));

  // ---- 参考队列 ----
  int ref_q[ENT];
  int ref_cnt = 0;

  function automatic void ref_rebuild(input logic [ENT-1:0] m);
    ref_cnt = 0;
    for (int i = 0; i < ENT; i++)
      if (m[i]) begin ref_q[ref_cnt] = i; ref_cnt++; end
  endfunction

  function automatic void ref_step(input logic rv, input logic [AW-1:0] ri,
                                   input logic [PW-1:0] fv,
                                   input logic [PW-1:0][AW-1:0] fi,
                                   input int pn);
    // pop
    for (int i = 0; i + pn < ref_cnt; i++) ref_q[i] = ref_q[i + pn];
    ref_cnt -= pn;
    // push（drain 先，再 flush 丢弃，按 lane 序）
    if (rv) begin ref_q[ref_cnt] = int'(ri); ref_cnt++; end
    for (int l = 0; l < PW; l++)
      if (fv[l]) begin ref_q[ref_cnt] = int'(fi[l]); ref_cnt++; end
  endfunction

  task automatic cmp(input string tag);
    automatic int hd = (ref_cnt < CN) ? ref_cnt : CN;
    for (int l = 0; l < hd; l++)
      chk(int'(head_idx[l]) == ref_q[l], $sformatf("%s head[%0d]=%0d exp %0d", tag, l, head_idx[l], ref_q[l]));
    chk(int'(cnt_o) == ref_cnt, $sformatf("%s cnt=%0d exp %0d", tag, cnt_o, ref_cnt));
  endtask

  initial begin
    rel_vld = 0; rel_idx = '0; fdrop_vld = '0; fdrop_idx = '0;
    pop_n = 0; rebuild = 0; rebuild_free = '0;
    repeat (2) @(posedge clk);
    rst_n = 1;
    @(negedge clk);
    // 1) reset 后：槽位为 i、cnt=ENT（全部空闲）——与"队头即可分配"的契约一致；
    //    旧契约 cnt=0 会让 F1 的 dispatch 路径把 slot0 的 0 反复发出去（I-631 的 1136）。
    ref_rebuild('1);
    chk(int'(cnt_o) == ENT, "reset cnt == ENT");
    cmp("reset-all-free");

    // 2) 重建：升序 0..95 全空闲
    rebuild_free = '1;
    rebuild = 1;
    @(negedge clk); rebuild = 0;
    ref_rebuild('1);
    cmp("rebuild-all");

    // 3) 出队 3 条
    pop_n = 3;
    ref_step(0, 0, '0, '0, 3);
    @(negedge clk); pop_n = 0;
    cmp("pop3");

    // 4) drain 入队 1 条 + flush 丢弃 2 条（乱序索引）
    rel_vld = 1; rel_idx = 7'd1;
    fdrop_vld = 6'b000011; fdrop_idx[0] = 7'd0; fdrop_idx[1] = 7'd2;
    ref_step(1, 7'd1, 6'b000011, '{7'd0, 7'd2, 7'd0, 7'd0, 7'd0, 7'd0}, 0);
    @(negedge clk);
    rel_vld = 0; fdrop_vld = 0;
    cmp("push3");

    // 5) 重建：稀疏集合（0x00FF00FF... 模式）
    rebuild_free = '0;
    for (int i = 0; i < ENT; i += 3) rebuild_free[i] = 1'b1;
    rebuild = 1;
    @(negedge clk); rebuild = 0;
    ref_rebuild(rebuild_free);
    cmp("rebuild-sparse");

    // 6) 随机混合 500 拍
    rebuild_free = '0;
    for (int t = 0; t < 500; t++) begin
      automatic logic rv;
      automatic logic [AW-1:0] ri;
      automatic logic [PW-1:0] fv;
      automatic logic [PW-1:0][AW-1:0] fi;
      automatic int pn;
      automatic logic [ENT-1:0] inq;
      inq = '0;
      for (int i = 0; i < ref_cnt; i++) inq[ref_q[i]] = 1'b1;
      rv = ($urandom % 3) == 0;
      // 只从"不在队列里"的索引中取（合法的释放事件）；队列满时禁止入队
      ri = AW'($urandom % ENT);
      for (int t2 = 0; t2 < ENT; t2++) if (!inq[ri]) break; else ri = AW'(ri + 1'b1);
      fv = '0;
      for (int l = 0; l < PW; l++) if (($urandom % 8) == 0) fv[l] = 1'b1;
      begin : pick_drop
        automatic logic [ENT-1:0] used;
        used = inq;
        used[ri] = 1'b1;
        for (int l = 0; l < PW; l++) begin
          fi[l] = AW'($urandom % ENT);
          for (int t2 = 0; t2 < ENT; t2++)
            if (!used[fi[l]]) break; else fi[l] = AW'(fi[l] + 1'b1);
          if (fv[l]) used[fi[l]] = 1'b1;
        end
      end
      if ((ref_cnt - pn) + int'(rv) + $countones(fv) > ENT) begin rv = 0; fv = '0; end
      // pop 不能超过 ref_cnt
      pn = $urandom % 7;
      if (pn > ref_cnt) pn = ref_cnt;
      // 预测：先算 ref 需要 pn，故顺序调整
      rel_vld = rv; rel_idx = ri; fdrop_vld = fv; fdrop_idx = fi; pop_n = 3'(pn);
      ref_step(rv, ri, fv, fi, pn);
      @(negedge clk);
      rel_vld = 0; fdrop_vld = 0; pop_n = 0;
      cmp($sformatf("rand t=%0d", t));
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

endmodule
