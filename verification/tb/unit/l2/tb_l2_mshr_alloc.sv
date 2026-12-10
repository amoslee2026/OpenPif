// tb_l2_mshr_alloc.sv — MSHR 分配索引 / 空项指针 / 同址合并的定向 TB
//
// 为什么需要它（T-06）
//   `openpif_l2_mshr` 的「最低空项」实现从 **32 深度串行扫描** 改成了 **寄存指针
//   `free_ptr_q`**（不变量：等于当前 `valid_q` 的最低空索引；维护它的搜索完全走
//   寄存器→寄存器）。语义必须与原实现**逐位等价** —— 也就是每次非合并分配都必须
//   落在「当前最低空索引」上，且被释放的最低项要在下一拍立刻被复用。`tb_l2_miss`
//   只覆盖「能分配/能填充」，不直接断言索引序，所以这里单独立一个定向用例：
//     1) 空 MSHR：分配序 = 0,1,2,...
//     2) 释放中间项（含低于/高于指针的项）后，下一笔分配取**最低**空索引
//     3) 同址合并优先于空项分配，且合并且 `mvalid` 占满时背压（alloc_ok=0）
//     4) 同拍「释放 + 分配」复用被释放项
//     5) 32 项占满 → full_o=1 且 alloc_ok=0；释放后指针立刻回到最低空项
`timescale 1ns/1ps

module tb_l2_mshr_alloc;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  localparam int NMS = L2_MSHR;
  localparam int IW  = L2_MSHR_W;

  logic                     clk = 1'b0;
  logic                     rst_n;
  logic                     alloc_valid;
  logic [PA_W-1:0]          alloc_addr;
  logic [L2_WAY_W-1:0]      alloc_way;
  logic [4:0]               alloc_age;
  logic [1:0]               alloc_port;
  logic [3:0]               alloc_id;
  logic                     alloc_is_wr;
  logic                     alloc_ok;
  logic                     alloc_merge;
  logic [IW-1:0]            alloc_idx;
  logic                     full;
  logic                     ar_valid;
  logic                     ar_ready;
  logic [PA_W-1:0]          ar_addr;
  logic [IW-1:0]            ar_idx;
  logic [NMS-1:0]           ar_mask;
  logic                     beat_valid;
  logic [IW-1:0]            beat_idx;
  logic                     beat_last;
  logic                     fill_done_valid;
  logic [IW-1:0]            fill_done_idx;
  logic [NMS-1:0]           rel_mask;
  logic [NMS-1:0]           m_valid;
  logic [NMS-1:0][PA_W-1:0] m_addr;
  logic [NMS-1:0][L2_WAY_W-1:0] m_way;
  logic [NMS-1:0][4:0]      m_age;
  logic [NMS-1:0][1:0]      m_state;
  logic [NMS-1:0][1:0]      m_port;
  logic [NMS-1:0][3:0]      m_id;
  logic [NMS-1:0]           m_mvalid;
  logic [NMS-1:0][1:0]      m_mport;
  logic [NMS-1:0][3:0]      m_mid;
  logic [NMS-1:0]           m_is_wr;

  int pass = 0;
  int fail = 0;

  // TB 侧模型：已占用位图
  logic [NMS-1:0] model;

  openpif_l2_mshr u_dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .alloc_valid_i    (alloc_valid),
      .alloc_addr_i     (alloc_addr),
      .alloc_way_i      (alloc_way),
      .alloc_age_i      (alloc_age),
      .alloc_port_i     (alloc_port),
      .alloc_id_i       (alloc_id),
      .alloc_is_wr_i    (alloc_is_wr),
      .alloc_ok_o       (alloc_ok),
      .alloc_merge_o    (alloc_merge),
      .alloc_idx_o      (alloc_idx),
      .full_o           (full),
      .ar_valid_o       (ar_valid),
      .ar_ready_i       (ar_ready),
      .ar_addr_o        (ar_addr),
      .ar_idx_o         (ar_idx),
      .ar_ok_mask_i     (ar_mask),
      .beat_valid_i     (beat_valid),
      .beat_idx_i       (beat_idx),
      .beat_last_i      (beat_last),
      .fill_done_valid_o(fill_done_valid),
      .fill_done_idx_o  (fill_done_idx),
      .rel_mask_i       (rel_mask),
      .valid_o          (m_valid),
      .addr_o           (m_addr),
      .way_o            (m_way),
      .age_o            (m_age),
      .state_o          (m_state),
      .port_o           (m_port),
      .id_o             (m_id),
      .mvalid_o         (m_mvalid),
      .mport_o          (m_mport),
      .mid_o            (m_mid),
      .is_wr_o          (m_is_wr)
  );

  always #0.5 clk = ~clk;

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  // 最低空索引（模型口径）
  function automatic logic [IW-1:0] lowest_free(input logic [NMS-1:0] v);
    lowest_free = '0;
    for (int i = NMS - 1; i >= 0; i--) begin
      if (!v[i]) lowest_free = IW'(i);
    end
  endfunction

  // 一笔分配（非合并）/ 合并，回报 alloc_ok / alloc_merge / alloc_idx
  task automatic do_alloc(input logic [PA_W-1:0] a,
                          input logic [NMS-1:0] rel_same_cycle,
                          output logic ok,
                          output logic mrg,
                          output logic [IW-1:0] idx);
    begin
      @(negedge clk);
      alloc_valid = 1'b1;
      alloc_addr  = a;
      rel_mask    = rel_same_cycle;
      #0.2;
      ok  = alloc_ok;
      mrg = alloc_merge;
      idx = alloc_idx;
      @(posedge clk);
      // 模型更新：释放先清位，非合并分配再置位（与原 always_ff 同序）
      model = model & ~rel_same_cycle;
      if (ok && !mrg) model[idx] = 1'b1;
      @(negedge clk);
      alloc_valid = 1'b0;
      rel_mask    = '0;
    end
  endtask

  task automatic do_release(input logic [NMS-1:0] m);
    begin
      @(negedge clk);
      rel_mask = m;
      @(posedge clk);
      model = model & ~m;
      @(negedge clk);
      rel_mask = '0;
    end
  endtask

  logic             ok;
  logic             mrg;
  logic [IW-1:0]    idx;
  logic [PA_W-1:0]  base;
  logic [IW-1:0]    exp_idx;

  initial begin
    rst_n       = 1'b0;
    alloc_valid = 1'b0;
    alloc_addr  = '0;
    alloc_way   = '0;
    alloc_age   = '0;
    alloc_port  = '0;
    alloc_id    = '0;
    alloc_is_wr = 1'b0;
    ar_ready    = 1'b1;
    ar_mask     = '1;
    beat_valid  = 1'b0;
    beat_idx    = '0;
    beat_last   = 1'b0;
    rel_mask    = '0;
    model       = '0;
    base        = PA_W'(48'h0000_0000_1000);

    repeat (3) @(posedge clk);
    #0.1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---- 0. 复位态 ------------------------------------------------------
    chk(m_valid === '0, "reset: no valid entry");
    chk(full === 1'b0, "reset: not full");
    chk(u_dut.free_ptr_q === '0, "reset: free_ptr_q = 0");

    // ---- 1. 空表分配序 = 0,1,2,3,4（逐笔核对最低空索引）----------------
    for (int i = 0; i < 5; i++) begin
      exp_idx = lowest_free(model);              // 分配前的占用态
      do_alloc(base + PA_W'(i) * PA_W'(64), '0, ok, mrg, idx);
      chk(ok === 1'b1 && mrg === 1'b0,
          $sformatf("alloc #%0d accepted (ok=%0b merge=%0b)", i, ok, mrg));
      chk(idx === exp_idx,
          $sformatf("alloc #%0d idx=%0d expect lowest-free %0d", i, idx, exp_idx));
    end

    // ---- 2. 释放中间项 1/3 后，下一笔取最低空索引 1，再下一笔 3 ---------
    do_release(32'b0000_0000_0000_1010);
    chk(u_dut.free_ptr_q === IW'(1), "release idx1/3: free_ptr_q -> 1");
    do_alloc(base + PA_W'(100) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b1 && idx === IW'(1), $sformatf("after release: idx=%0d expect 1", idx));
    do_alloc(base + PA_W'(101) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b1 && idx === IW'(3), $sformatf("second: idx=%0d expect 3", idx));

    // ---- 3. 同址合并优先于空项分配，且 mvalid 占满时背压 ---------------
    // 地址 = entry0 的地址（最小匹配索引 0）
    do_alloc(base, '0, ok, mrg, idx);
    chk(ok === 1'b1 && mrg === 1'b1 && idx === IW'(0),
        $sformatf("merge into entry0 (ok=%0b merge=%0b idx=%0d)", ok, mrg, idx));
    // 第二次同址：该项 mvalid 已占满 ⇒ 不可分配
    do_alloc(base, '0, ok, mrg, idx);
    chk(ok === 1'b0, "second merge must be blocked (merge slots full)");

    // ---- 4. 同拍「释放 + 分配」：选择基于本拍占用态，被释放项下一拍才可用 --
    // 此时 0..4 全占用（本拍还释放 0/4），故分配取本拍最低空项 5；
    // 下一拍再分配必须回到 0（释放已生效）。
    exp_idx = lowest_free(model);
    chk(exp_idx === IW'(5), $sformatf("pre-cycle lowest free=%0d expect 5", exp_idx));
    do_alloc(base + PA_W'(200) * PA_W'(64), 32'b0001_0001, ok, mrg, idx);
    chk(ok === 1'b1 && mrg === 1'b0 && idx === exp_idx,
        $sformatf("release+alloc same cycle: idx=%0d expect %0d", idx, exp_idx));
    chk(u_dut.free_ptr_q === IW'(0), $sformatf("freed idx0 reusable next cycle (ptr=%0d)", u_dut.free_ptr_q));
    exp_idx = lowest_free(model);
    do_alloc(base + PA_W'(201) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b1 && idx === IW'(0),
        $sformatf("next cycle reuses freed idx0 (idx=%0d)", idx));

    // ---- 5. 占满 32 项 → full / alloc_ok=0 ----------------------------
    for (int i = 0; i < NMS; i++) begin
      if (!model[i]) begin
        exp_idx = lowest_free(model);           // 分配前的模型 = DUT 的 free_ptr_q
        do_alloc(base + PA_W'(300 + i) * PA_W'(64), '0, ok, mrg, idx);
        chk(ok === 1'b1 && mrg === 1'b0 && idx === exp_idx,
            $sformatf("fill %0d: idx=%0d expect lowest-free %0d", i, idx, exp_idx));
      end
    end
    chk(model === {NMS{1'b1}}, "model says all 32 entries occupied");
    chk(m_valid === {NMS{1'b1}}, "DUT: all 32 entries valid");
    // full_o = !free_any && !match_any：先把 alloc_addr 换成不同址，排除「可合并」
    @(negedge clk);
    alloc_addr = base + PA_W'(999) * PA_W'(64);
    #0.2;
    chk(full === 1'b1, "DUT full_o after 32 allocs");
    do_alloc(base + PA_W'(999) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b0, "full: alloc must be rejected");

    // ---- 6. 释放低位项后指针立刻回到最低空项 --------------------------
    do_release(({{(NMS-1){1'b0}}, 1'b1} << 7) | ({{(NMS-1){1'b0}}, 1'b1} << 25));
    chk(u_dut.free_ptr_q === IW'(7), $sformatf("free_ptr_q=%0d expect 7", u_dut.free_ptr_q));
    do_alloc(base + PA_W'(400) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b1 && idx === IW'(7), $sformatf("after release 7/25: idx=%0d expect 7", idx));
    do_alloc(base + PA_W'(401) * PA_W'(64), '0, ok, mrg, idx);
    chk(ok === 1'b1 && idx === IW'(25), $sformatf("next: idx=%0d expect 25", idx));
    @(negedge clk);
    alloc_addr = base + PA_W'(1001) * PA_W'(64);   // 换不同址：full_o 才看 free_any
    #0.2;
    chk(u_dut.free_ptr_q === '0 && full === 1'b1, "full again: pointer parked");

    // ---- 7. DUT 内部位图与 TB 模型逐位一致 ----------------------------
    chk(m_valid === model, "DUT valid bitmap == model");

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
