// tb_openpif_wake_domain.sv — 同拍唤醒/写回顺序检查器的**域判据**单元测试
//
// 背景（m2_fp / m2_fp_d / m2_bf16 / m2_nanbox / m3_fp_cov / m3_fp_zfa 实测）
//   core_top 的"消费者发射同拍命中写回 preg"检查器原先只比 preg 数值，不看寄存器
//   域。整数 PRF（288 项）与浮点 PRF（160 项）是**两个独立编号空间**：整数 preg 40
//   与浮点 preg 40 毫无关系。m2_fp 里 lane3 `csrs mstatus`（整数源 preg 40）与
//   fpu 的 fp 写回（fp preg 40）同拍，被误报成冲突并 abort。
//
// 本 TB 是那个判据的定向单元测试（判据本体在 `openpif_exec_pkg`：
//   `wb_lane_matches_domain()`，core_top 的 `same_cycle_wake_ok()` 用它）：
//   1) 不同域的组合**必须放行**（int 源 vs fp 写回、fp 源 vs int 写回）；
//   2) 同域同 preg 的组合**必须报错**——包括 fp 源 vs fp 写回 lane（本核没有
//      FP 同拍旁路，FP 消费者只能在写回后一拍发射）。这一条保证"把 FP 写回 lane
//      整体豁免"这种错误修法会被本 TB 抓住。
//   3) 只有 w5（LSU 整数写回，LD_USE_BYPASS 数据前递）有同拍豁免。
//
// 用法：bash verification/tb/unit/core/run.sh tb_openpif_wake_domain
module tb_openpif_wake_domain;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

  int pass_n, fail_n;

  task automatic chk(input logic cond, input string msg);
    if (cond) begin
      pass_n = pass_n + 1;
    end else begin
      fail_n = fail_n + 1;
      $display("[FAIL] %s", msg);
    end
  endtask

  // core_top 的 `same_cycle_wake_ok()` 逐字复制（三分支）：
  //   不同域放行；同域 + w5 活写放行；其余同域报错。
  localparam bit SIM_W5_SAME_CYCLE_WAKE = 1'b1;
  function automatic logic w5_wake_exempt(input int w, input logic w5_live_wr);
    w5_wake_exempt = SIM_W5_SAME_CYCLE_WAKE && (w == 5) && w5_live_wr;
  endfunction
  function automatic logic same_cycle_wake_ok(input int w, input logic src_fp,
                                              input logic w5_live_wr);
    same_cycle_wake_ok = !wb_lane_matches_domain(w, src_fp) ||
                         w5_wake_exempt(w, w5_live_wr);
  endfunction

  // ---------------------------------------------------------------------
  // 1) 写回 lane → 域映射：0..5 = int，6/7 = fp
  // ---------------------------------------------------------------------
  task automatic check_lane_domain();
    for (int w = 0; w < 8; w++) begin
      chk(wb_lane_matches_domain(w, 1'b0) == (w < 6),
          $sformatf("lane %0d int-domain mapping", w));
      chk(wb_lane_matches_domain(w, 1'b1) == (w >= 6),
          $sformatf("lane %0d fp-domain mapping", w));
    end
  endtask

  // ---------------------------------------------------------------------
  // 2) 定向冲突矩阵：对每个 (写回 lane, 源域) 组合验证放行/报错
  // ---------------------------------------------------------------------
  task automatic check_conflict_matrix();
    // m2_fp 实测场景：整数源 vs fp 写回 lane（fp preg 40）⇒ 必须放行
    chk(same_cycle_wake_ok(6, 1'b0, 1'b0), "int src vs fp wb lane 6 must be allowed");
    chk(same_cycle_wake_ok(7, 1'b0, 1'b0), "int src vs fp wb lane 7 must be allowed");
    // 反向：fp 源 vs 整数写回 lane ⇒ 必须放行
    for (int w = 0; w < 6; w++)
      chk(same_cycle_wake_ok(w, 1'b1, 1'b0),
          $sformatf("fp src vs int wb lane %0d must be allowed", w));
    // 同域 ⇒ 必须报错（整数源 vs w0..w4；fp 源 vs fw0/fw1）
    for (int w = 0; w < 5; w++)
      chk(!same_cycle_wake_ok(w, 1'b0, 1'b0),
          $sformatf("int src vs int wb lane %0d must be flagged", w));
    for (int w = 6; w < 8; w++)
      chk(!same_cycle_wake_ok(w, 1'b1, 1'b0),
          $sformatf("fp src vs fp wb lane %0d must be flagged", w));
    // w5 只在"活的 PRF 写"时豁免；w5 也只在整数域
    chk(same_cycle_wake_ok(5, 1'b0, 1'b1), "int src vs live w5 write: bypass allowed");
    chk(!same_cycle_wake_ok(5, 1'b0, 1'b0), "int src vs dead w5: must be flagged");
    chk(same_cycle_wake_ok(5, 1'b1, 1'b1), "fp src vs w5: different domain, allowed");
    // FP 写回 lane 不得借用 w5 豁免（这是"整体豁免 FP lane"错误修法的守门）
    chk(!same_cycle_wake_ok(6, 1'b1, 1'b1), "w5 exemption must not cover fp wb lane 6");
    chk(!same_cycle_wake_ok(7, 1'b1, 1'b1), "w5 exemption must not cover fp wb lane 7");
  endtask

  initial begin
    pass_n = 0;
    fail_n = 0;
    check_lane_domain();
    check_conflict_matrix();
    if (fail_n == 0)
      $display("TB tb_openpif_wake_domain: PASS %0d, FAIL 0", pass_n);
    else
      $display("TB tb_openpif_wake_domain: PASS %0d, FAIL %0d", pass_n, fail_n);
    $finish;
  end

endmodule
