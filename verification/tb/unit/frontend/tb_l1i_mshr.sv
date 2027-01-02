// tb_l1i_mshr.sv — L1I MSHR（openpif_l1i_mshr）定向单测
//
// 判据（对应 FC-03 / SC-L1IM 的验收点）
//   T1  3 笔不同行同时在飞：各自拿到独立 id，响应**乱序**到达时按 id 回填到
//       各自的 {way, set} / tag/PA，互不覆盖。
//   T2  同 line 合并：第二笔不再发 L2 请求，仍然被受理（req_merge）。
//   T3  同 set 的两笔并发缺失拿到**不同 way**（固定 way 会互相覆盖）。
//   T4  整表失效后全清；失效后到达的响应不写阵列（旧行不复活）。
//   T5  失效后重新分配的项号不会被失效前那笔响应填上（`out` 保留的语义）。
//   T6  响应带 err ⇒ `fill_err` 脉冲 + 正确 PA，且不写 tag。
//   T7  轮转替换指针：连续分配依次取 way 0/1/2，且随项携带（分配时刻锁存）。
//   T8  参数被真实消费：N=2 的实例在第 3 笔不同行请求上 backpressure（合并仍受理）。
`timescale 1ns/1ps
module tb_l1i_mshr;
  import openpif_params_pkg::*;

  localparam int N    = MSHR_I;
  localparam int SETW = L1I_IDX_W;
  localparam int WAYW = $clog2(L1I_WAYS);
  localparam int TAW  = SETW + WAYW;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---------------- 主 DUT 连线 ----------------
  logic                req_valid, req_pa_merged;
  logic [PA_W-1:0]     req_pa;
  logic                req_ready, req_merge, full;
  logic                l2_req_valid, l2_req_ready;
  logic [PA_W-1:0]     l2_req_pa;
  logic [2:0]          l2_req_id;
  logic                rsp_valid, rsp_err;
  logic [511:0]        rsp_data;
  logic [2:0]          rsp_id;
  logic                fill_tag_we, fill_data_we, fill_err;
  logic [TAW-1:0]      fill_tag_addr, fill_data_addr;
  logic [L1I_TAG_W:0]  fill_tag_data;
  logic [511:0]        fill_data;
  logic [63:0]         fill_strb;
  logic [PA_W-7:0]     fill_err_pa;
  logic [PA_W-1:0]     fill_pa;
  logic                ext_tag_we, ext_err;
  logic [TAW-1:0]      ext_tag_addr;
  logic [L1I_TAG_W:0]  ext_tag_data;
  logic [PA_W-7:0]     ext_err_pa;
  logic                inval, inval_line;
  logic [PA_W-1:0]     inval_pa;
  logic                busy;
  logic [N-1:0]        valid;

  openpif_l1i_mshr #(.N(N)) dut (
      .clk_i               (clk),
      .rst_n_i             (rst_n),
      .req_valid_i         (req_valid),
      .req_pa_i            (req_pa),
      .req_ready_o         (req_ready),
      .req_merge_o         (req_merge),
      .full_o              (full),
      .l2_req_valid_o      (l2_req_valid),
      .l2_req_pa_o         (l2_req_pa),
      .l2_req_id_o         (l2_req_id),
      .l2_req_ready_i      (l2_req_ready),
      .l2_rsp_valid_i      (rsp_valid),
      .l2_rsp_data_i       (rsp_data),
      .l2_rsp_err_i        (rsp_err),
      .l2_rsp_id_i         (rsp_id),
      .fill_tag_we_o       (fill_tag_we),
      .fill_tag_addr_o     (fill_tag_addr),
      .fill_tag_data_o     (fill_tag_data),
      .fill_data_we_o      (fill_data_we),
      .fill_data_addr_o    (fill_data_addr),
      .fill_data_o         (fill_data),
      .fill_data_strb_o    (fill_strb),
      .fill_err_o          (fill_err),
      .fill_err_pa_o       (fill_err_pa),
      .fill_pa_o           (fill_pa),
      .ext_fill_tag_we_i   (ext_tag_we),
      .ext_fill_tag_addr_i (ext_tag_addr),
      .ext_fill_tag_data_i (ext_tag_data),
      .ext_fill_err_i      (ext_err),
      .ext_fill_err_pa_i   (ext_err_pa),
      .inval_i             (inval),
      .inval_line_i        (inval_line),
      .inval_line_pa_i     (inval_pa),
      .busy_o              (busy),
      .valid_o             (valid)
  );

  // ---------------- 记分 ----------------
  int npass = 0;
  int nfail = 0;

  task automatic check(input logic cond, input string msg);
    if (cond) npass++;
    else begin
      nfail++;
      $display("  [FAIL] %s (t=%0t)", msg, $time);
    end
  endtask

  // ---------------- fill / 请求 观测 ----------------
  logic [PA_W-1:0] fill_pa_log   [0:127];
  logic [TAW-1:0]  fill_addr_log [0:127];
  logic [L1I_TAG_W:0] fill_tag_log[0:127];
  int              nfill = 0;

  logic [PA_W-1:0] req_pa_log [0:127];
  logic [2:0]      req_id_log [0:127];
  int              nreq = 0;

  logic [PA_W-1:0] inval_pa_d;
  int              nsend_prev;
  int              nerr = 0;
  logic [PA_W-7:0] last_err_pa = '0;
  bit              t8_done = 1'b0;

  always @(posedge clk) begin
    if (rst_n && fill_err) begin
      nerr++;
      last_err_pa = fill_err_pa;
    end
  end

  always @(posedge clk) begin
    if (rst_n && fill_tag_we) begin
      fill_pa_log[nfill]   = fill_pa;
      fill_addr_log[nfill] = fill_tag_addr;
      fill_tag_log[nfill]  = fill_tag_data;
      nfill++;
    end
    if (rst_n && l2_req_valid && l2_req_ready) begin
      req_pa_log[nreq] = l2_req_pa;
      req_id_log[nreq] = l2_req_id;
      nreq++;
    end
  end

  // ---------------- 激励任务 ----------------
  // 发一笔行请求；返回本拍是否走了同 line 合并。
  task automatic do_req(input logic [PA_W-1:0] pa, output logic merged);
    @(negedge clk);
    req_valid = 1'b1;
    req_pa    = pa;
    @(posedge clk);
    while (!req_ready) @(posedge clk);
    merged = req_merge;
    @(negedge clk);
    req_valid = 1'b0;
    // 分配的下一拍才向 L2 发；等两拍让这笔发送落进 `req_*_log`，后续按 PA 查 id 才可靠。
    repeat (2) @(posedge clk);
  endtask

  task automatic do_rsp(input int id, input logic [511:0] data, input logic err);
    @(negedge clk);
    rsp_valid = 1'b1;
    rsp_id    = 3'(id);
    rsp_data  = data;
    rsp_err   = err;
    @(posedge clk);
    @(negedge clk);
    rsp_valid = 1'b0;
    rsp_err   = 1'b0;
  endtask

  // 按 PA 找它在 L2 请求流里的 id（T1 的归属判据）
  function automatic int id_of(input logic [PA_W-1:0] pa);
    int r;
    r = -1;
    for (int i = 0; i < nreq; i++)
      if (req_pa_log[i] == {pa[PA_W-1:BLK_W], {BLK_W{1'b0}}}) r = int'(req_id_log[i]);
    return r;
  endfunction

  function automatic int fills_for(input logic [PA_W-1:0] pa);
    int r;
    r = 0;
    for (int i = 0; i < nfill; i++) if (fill_pa_log[i] == pa) r++;
    return r;
  endfunction

  // 行内容：用 PA 低位做签名，验证"回填到正确行的数据"
  function automatic logic [511:0] line_of(input logic [PA_W-1:0] pa);
    logic [511:0] d;
    for (int b = 0; b < 16; b++) d[b*32 +: 32] = 32'h1000_0000 + 32'(pa[17:6]) + 32'(b);
    return d;
  endfunction

  logic [PA_W-1:0] A, B, C;
  logic            mrg;
  int              idA, idB, idC;

  // =========================================================================
  // 主序列
  // =========================================================================
  initial begin
    req_valid = 0; req_pa = '0;
    l2_req_ready = 1'b1;
    rsp_valid = 0; rsp_data = '0; rsp_err = 0; rsp_id = '0;
    ext_tag_we = 0; ext_tag_addr = '0; ext_tag_data = '0; ext_err = 0; ext_err_pa = '0;
    inval = 0; inval_line = 0; inval_pa = '0;

    repeat (4) @(posedge clk);
    @(negedge clk) rst_n = 1'b1;
    repeat (2) @(posedge clk);

    A = 40'h00_8000_0000;   // set 0, tag t0
    B = 40'h00_8000_0100;   // set 4
    C = 40'h00_8000_2040;   // set 16

    // ---- T1：三笔不同行并发，响应乱序 ----
    $display("T1: three concurrent line misses, out-of-order responses");
    do_req(A, mrg);
    check(!mrg, "T1 first request must allocate");
    do_req(B, mrg);
    check(!mrg, "T1 second (distinct line) must allocate");
    do_req(C, mrg);
    check(!mrg, "T1 third (distinct line) must allocate");
    check(nreq == 3, $sformatf("T1 expected 3 L2 requests, got %0d", nreq));
    check($countones(valid) == 3, $sformatf("T1 expected 3 live entries, got %b", valid));

    idA = id_of(A); idB = id_of(B); idC = id_of(C);
    check(idA >= 0 && idB >= 0 && idC >= 0, "T1 every line got an L2 request");
    check((idA != idB) && (idB != idC) && (idA != idC),
          $sformatf("T1 ids must be distinct (%0d/%0d/%0d)", idA, idB, idC));

    // 乱序：C → A → B
    do_rsp(idC, line_of(C), 1'b0);
    @(posedge clk);
    check(nfill == 1 && fill_pa_log[0] == C, "T1 fill #0 must target line C");
    check(fill_tag_log[0] == {C[PA_W-1:13], 1'b1}, "T1 fill #0 tag must be C's PA tag");
    check($countones(valid) == 2, $sformatf("T1 C retired, valid=%b", valid));

    do_rsp(idA, line_of(A), 1'b0);
    @(posedge clk);
    check(nfill == 2 && fill_pa_log[1] == A, "T1 fill #1 must target line A");
    check(fill_addr_log[1][TAW-1:SETW] != fill_addr_log[0][TAW-1:SETW] ||
          fill_addr_log[1][SETW-1:0]  != fill_addr_log[0][SETW-1:0],
          "T1 fills of different lines must not share {way,set}");
    check(fill_data == line_of(A), "T1 fill data must be the response data");
    
    do_rsp(idB, line_of(B), 1'b0);
    @(posedge clk);
    check(nfill == 3 && fill_pa_log[2] == B, "T1 fill #2 must target line B");
    check($countones(valid) == 0, $sformatf("T1 all entries retired, valid=%b", valid));
    check(busy == 1'b0, "T1 idle after all fills");

    // ---- T2：同 line 合并 ----
    $display("T2: same-line merge");
    nsend_prev = nreq;
    do_req(A, mrg);
    check(!mrg, "T2 first request allocates");
    do_req(A, mrg);
    check(mrg, "T2 second request for the same line must merge");
    check(nreq == nsend_prev + 1,
          $sformatf("T2 merge must not issue a second L2 request (got %0d)", nreq));
    check($countones(valid) == 1, "T2 one live entry serves both requests");
    do_rsp(id_of(A), line_of(A), 1'b0);
    @(posedge clk);
    check($countones(valid) == 0, "T2 merged entry retires on one fill");
    repeat (2) @(posedge clk);

    // ---- T3：同 set 的两笔并发缺失拿不同 way ----
    $display("T3: two concurrent misses in one set get distinct ways");
    begin
      logic [PA_W-1:0] s0, s1;
      int f0;
      int i0, i1;
      logic [WAYW-1:0] w0, w1;
      s0 = 40'h00_8000_0000;        // set 0
      s1 = 40'h00_8010_0000;        // set 0, different tag
      f0 = nfill;
      do_req(s0, mrg);
      do_req(s1, mrg);
      check($countones(valid) == 2, "T3 both lines live");
      i0 = id_of(s0);
      i1 = id_of(s1);
      do_rsp(i0, line_of(s0), 1'b0);
      do_rsp(i1, line_of(s1), 1'b0);
      @(posedge clk);
      check(nfill == f0 + 2, "T3 two fills");
      w0 = fill_addr_log[f0][TAW-1:SETW];
      w1 = fill_addr_log[f0+1][TAW-1:SETW];
      check(fill_addr_log[f0][SETW-1:0] == fill_addr_log[f0+1][SETW-1:0],
            "T3 both fills target the same set");
      check(w0 != w1, $sformatf("T3 concurrent same-set fills need distinct ways (%0d/%0d)",
                                w0, w1));
      repeat (2) @(posedge clk);
    end

    // ---- T7：轮转 way（连续分配依次 0/1/2）----
    $display("T7: rotating fill way taken at allocation time");
    begin
      logic [WAYW-1:0] wa, wb, wc;
      int f0;
      f0 = nfill;
      do_req(A, mrg);
      do_req(B, mrg);
      do_req(C, mrg);
      do_rsp(id_of(A), line_of(A), 1'b0);
      do_rsp(id_of(B), line_of(B), 1'b0);
      do_rsp(id_of(C), line_of(C), 1'b0);
      @(posedge clk);
      wa = fill_addr_log[f0][TAW-1:SETW];
      wb = fill_addr_log[f0+1][TAW-1:SETW];
      wc = fill_addr_log[f0+2][TAW-1:SETW];
      check(wb == wa + WAYW'(1) && wc == wa + WAYW'(2),
            $sformatf("T7 ways must rotate (%0d,%0d,%0d)", wa, wb, wc));
      repeat (2) @(posedge clk);
    end

    // ---- T4：整表失效全清 + 失效后的响应不写阵列 ----
    $display("T4: invalidate clears all live entries, late fills are dropped");
    begin
      int f0;
      int iA, iB;
      f0 = nfill;
      do_req(A, mrg);
      do_req(B, mrg);
      check($countones(valid) == 2, "T4 two live entries before invalidate");
      iA = id_of(A);
      iB = id_of(B);
      @(negedge clk) inval = 1'b1;
      @(negedge clk) inval = 1'b0;
      @(posedge clk);
      check(valid == '0, $sformatf("T4 all entries cleared, valid=%b", valid));
      check(busy == 1'b0, "T4 not busy after invalidate");
      do_rsp(iA, line_of(A), 1'b0);
      do_rsp(iB, line_of(B), 1'b0);
      @(posedge clk);
      check(nfill == f0, $sformatf("T4 late fills must be dropped (got %0d)",
                                   nfill - f0));
      repeat (2) @(posedge clk);
    end

    // ---- T5：失效后重分配的项号不被旧响应命中 ----
    $display("T5: stale response cannot fill a re-allocated entry");
    begin
      int f0;
      int iA, iB, iC2;
      f0 = nfill;
      do_req(A, mrg);            // 分配低项号（0），发请求
      iA = id_of(A);
      @(negedge clk) inval = 1'b1;   // A 的事务仍在飞（out=1）就被失效
      @(negedge clk) inval = 1'b0;
      @(posedge clk);
      check(valid == '0, "T5 invalidate cleared the live entry");
      // 项 0 的 out 仍为 1 ⇒ 新请求必须落到另一个项号
      do_req(B, mrg);
      iB = id_of(B);
      check(iB != iA, $sformatf("T5 must not reuse the in-flight index (%0d/%0d)",
                                iA, iB));
      // 旧响应先到：不得写阵列，也不得清掉 B 的项
      do_rsp(iA, line_of(A), 1'b0);
      @(posedge clk);
      check(nfill == f0, "T5 stale response must not fill");
      check($countones(valid) == 1,
            $sformatf("T5 new entry must still be live, valid=%b", valid));
      // 新响应正常回填
      do_rsp(iB, line_of(B), 1'b0);
      @(posedge clk);
      check(nfill == f0 + 1 && fill_pa_log[nfill-1] == B,
            "T5 the fresh response fills line B");
      check(valid == '0, "T5 drained");
      repeat (2) @(posedge clk);
    end

    // ---- T6：err 响应 ----
    $display("T6: error response raises fill_err and writes no tag");
    begin
      int f0;
      int iA;
      int e0;
      f0 = nfill;
      e0 = nerr;
      do_req(A, mrg);
      iA = id_of(A);
      nsend_prev = nfill;
      do_rsp(iA, '0, 1'b1);
      @(posedge clk);
      check(nfill == f0, "T6 error must not write the arrays");
      check(nerr == e0 + 1, "T6 error must raise one fill_err pulse");
      check(last_err_pa == A[PA_W-1:BLK_W], "T6 fill_err must carry the line PA");
      check($countones(valid) == 0, "T6 error retires the entry");
      repeat (2) @(posedge clk);
    end

    // ---- 外部（迁移期）fill 口按 PA 回收项 ----
    $display("T9: external fill port retires the matching entry by PA");
    begin
      int iA;
      int iC;
      do_req(A, mrg);
      iA = id_of(A);
      check($countones(valid) == 1, "T9 one live entry");
      @(negedge clk);
      ext_tag_we   = 1'b1;
      ext_tag_addr = {WAYW'(1), A[BLK_W +: SETW]};
      ext_tag_data = {A[PA_W-1:BLK_W+SETW], 1'b1};
      @(negedge clk);
      ext_tag_we = 1'b0;
      @(posedge clk);
      check($countones(valid) == 0, "T9 external fill retires the entry");
      // 外部 fill 是这条迁移路径上的"响应"本身：项（含 out）必须被一并回收，
      // 否则该项号再也不会被分配。用一笔新请求落在同一项号上验证。
      do_req(C, mrg);
      iC = id_of(C);
      check(iC == iA, $sformatf("T9 the retired index is reusable (%0d vs %0d)",
                                iA, iC));
      do_rsp(iC, line_of(C), 1'b0);
      @(posedge clk);
      check($countones(valid) == 0, "T9 clean after the fresh fill");
      repeat (2) @(posedge clk);
    end

    $display("PASS %0d, FAIL %0d", npass, nfail);
    if (nfail != 0) $fatal(1, "tb_l1i_mshr: %0d checks failed", nfail);
    $finish;
  end

  // =========================================================================
  // T8：N=2 的实例 —— MSHR_I 被真实消费（第 3 笔不同行必须 backpressure）
  // =========================================================================
  logic                n2_req_valid, n2_req_ready, n2_req_merge, n2_full;
  logic [PA_W-1:0]     n2_req_pa;
  logic                n2_l2_valid, n2_l2_ready;
  logic [PA_W-1:0]     n2_l2_pa;
  logic [2:0]          n2_l2_id;
  logic                n2_rsp_valid, n2_rsp_err;
  logic [511:0]        n2_rsp_data;
  logic [2:0]          n2_rsp_id;
  logic                n2_f_we, n2_fd_we, n2_f_err;
  logic [TAW-1:0]      n2_f_addr, n2_fd_addr;
  logic [L1I_TAG_W:0]  n2_f_data;
  logic [511:0]        n2_f_d;
  logic [63:0]         n2_f_strb;
  logic [PA_W-7:0]     n2_f_err_pa;
  logic [PA_W-1:0]     n2_f_pa;
  logic                n2_busy;
  logic [1:0]          n2_valid;

  openpif_l1i_mshr #(.N(2)) dut_n2 (
      .clk_i (clk), .rst_n_i (rst_n),
      .req_valid_i (n2_req_valid), .req_pa_i (n2_req_pa),
      .req_ready_o (n2_req_ready), .req_merge_o (n2_req_merge), .full_o (n2_full),
      .l2_req_valid_o (n2_l2_valid), .l2_req_pa_o (n2_l2_pa),
      .l2_req_id_o (n2_l2_id), .l2_req_ready_i (n2_l2_ready),
      .l2_rsp_valid_i (n2_rsp_valid), .l2_rsp_data_i (n2_rsp_data),
      .l2_rsp_err_i (n2_rsp_err), .l2_rsp_id_i (n2_rsp_id),
      .fill_tag_we_o (n2_f_we), .fill_tag_addr_o (n2_f_addr),
      .fill_tag_data_o (n2_f_data), .fill_data_we_o (n2_fd_we),
      .fill_data_addr_o (n2_fd_addr), .fill_data_o (n2_f_d),
      .fill_data_strb_o (n2_f_strb), .fill_err_o (n2_f_err),
      .fill_err_pa_o (n2_f_err_pa), .fill_pa_o (n2_f_pa),
      .ext_fill_tag_we_i (1'b0), .ext_fill_tag_addr_i ('0),
      .ext_fill_tag_data_i ('0), .ext_fill_err_i (1'b0), .ext_fill_err_pa_i ('0),
      .inval_i (1'b0), .inval_line_i (1'b0), .inval_line_pa_i ('0),
      .busy_o (n2_busy), .valid_o (n2_valid)
  );

  initial begin : t8
    n2_req_valid = 0; n2_req_pa = '0; n2_l2_ready = 1'b1;
    n2_rsp_valid = 0; n2_rsp_data = '0; n2_rsp_err = 0; n2_rsp_id = '0;
    @(posedge rst_n);
    repeat (2) @(posedge clk);
    $display("T8: N=2 instance backpressures the third distinct line");

    @(negedge clk) n2_req_valid = 1'b1; n2_req_pa = 40'h00_8000_0000;
    @(posedge clk);
    check(n2_req_ready, "T8 first request accepted");
    @(negedge clk) n2_req_pa = 40'h00_8000_0040;
    @(posedge clk);
    check(n2_req_ready, "T8 second request accepted");
    @(negedge clk) n2_req_pa = 40'h00_8000_0080;
    @(posedge clk);
    check(!n2_req_ready && n2_full, "T8 third request must be backpressured (N=2)");
    check($countones(n2_valid) == 2, "T8 exactly two live entries");
    // 同 line 合并仍受理（已分配的两行之一）
    @(negedge clk) n2_req_pa = 40'h00_8000_0000;
    @(posedge clk);
    check(n2_req_ready && n2_req_merge, "T8 same-line merge still accepted when full");
    @(negedge clk) n2_req_valid = 1'b0;
    // 回一笔响应后恢复
    @(negedge clk) n2_rsp_valid = 1'b1; n2_rsp_id = 3'd0; n2_rsp_data = '0;
    @(posedge clk);
    @(negedge clk) n2_rsp_valid = 1'b0;
    @(posedge clk);
    @(negedge clk) n2_req_valid = 1'b1; n2_req_pa = 40'h00_8000_0080;
    @(posedge clk);
    check(n2_req_ready, "T8 a completed entry frees a slot");
    @(negedge clk) n2_req_valid = 1'b0;
    t8_done = 1'b1;
  end

  // 全局超时
  initial begin
    #500000;
    $display("PASS %0d, FAIL %0d", npass, nfail);
    $fatal(1, "tb_l1i_mshr: timeout");
  end

endmodule
