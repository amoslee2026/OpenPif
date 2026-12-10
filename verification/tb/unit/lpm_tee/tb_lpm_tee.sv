// =============================================================================
// tb_lpm_tee — cluster 低功耗 / TEE pad 层单元测试（SI-B5/B6/B7）
//
// 被测：openpif_cluster_lpm_tee（rtl/cluster/openpif_cluster_lpm_tee.sv）
//   两档实例：
//     u_dflt  LPM_EN=0 / TEE_EN=0 —— 默认档：输出必须与加端口前逐位等价
//             （lpmd=11、no_op=0、flush_done=0、mdbgen=1、zdbgen=FFFF、zone/par=0）
//     u_en    LPM_EN=1 / TEE_EN=1 —— 使能档：核侧状态驱动 pad 输出
//
// 用例
//   1) 默认档常量（复位值/手册表 4.9/4.10）
//   2) lpmd 直通：00/11；no_op 仅在「全核 00 且 L2 全空闲」时为 1
//   3) flush 四相握手：req 高 + 各核 done → cpu done；某一核未完成 → 0；
//      req 拉低 → done 当拍为 0；req 扇出到所有核
//   4) init_disable 扇出（两档都生效，默认引脚 0 ⇒ 0）
//   5) TEE：mdbgen/zdbgen 扇出、zoneid/par_violation 逐核直通
//
// 判据：`RESULT tb_lpm_tee PASS`（$finish 前打印），失败打印 RESULT FAIL。
// =============================================================================
`timescale 1ns/1ps

module tb_lpm_tee;
  import openpif_params_pkg::*;

  localparam int unsigned NC = 2;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n = 1'b0;

  // ---- 共享 pad 输入 ------------------------------------------------------
  logic             pad_flush_req;
  logic             pad_init_disable;
  logic [NC-1:0]    pad_iso_en;
  logic             pad_mdbgen;
  logic [15:0]      pad_zdbgen;

  // ---- 核侧输入（两档共用驱动）-----------------------------------------
  logic [NC-1:0][1:0] core_lpmd;
  logic [NC-1:0]      core_busy;
  logic [NC-1:0]      core_flush_done;
  logic [NC-1:0][3:0] core_zoneid;
  logic [NC-1:0][4:0] core_par;

  // ---- 默认档输出 --------------------------------------------------------
  logic [NC-1:0][1:0] d_lpmd;
  logic               d_no_op, d_flush_done;
  logic [NC-1:0]      d_flush_req, d_init_dis;
  logic               d_mdbgen;
  logic [15:0]        d_zdbgen;
  logic [NC-1:0][3:0] d_zoneid;
  logic [NC-1:0][4:0] d_par;

  // ---- 使能档输出 --------------------------------------------------------
  logic [NC-1:0][1:0] e_lpmd;
  logic               e_no_op, e_flush_done;
  logic [NC-1:0]      e_flush_req, e_init_dis;
  logic               e_mdbgen;
  logic [15:0]        e_zdbgen;
  logic [NC-1:0][3:0] e_zoneid;
  logic [NC-1:0][4:0] e_par;
  logic               d_par_any, e_par_any;

  openpif_cluster_lpm_tee #(
      .N_CORES (NC),
      .LPM_EN  (1'b0),
      .TEE_EN  (1'b0)
  ) u_dflt (
      .clk_i                      (clk),
      .rst_n_i                    (rst_n),
      .pad_flush_req_i            (pad_flush_req),
      .pad_l2cache_init_disable_i (pad_init_disable),
      .pad_iso_en_i               (pad_iso_en),
      .core_lpmd_o                (d_lpmd),
      .no_op_o                    (d_no_op),
      .flush_done_o               (d_flush_done),
      .core_lpmd_i                (core_lpmd),
      .core_l2_busy_i             (core_busy),
      .core_flush_done_i          (core_flush_done),
      .core_flush_req_o           (d_flush_req),
      .core_init_disable_o        (d_init_dis),
      .pad_mdbgen_i               (pad_mdbgen),
      .pad_zdbgen_i               (pad_zdbgen),
      .core_zoneid_o              (d_zoneid),
      .core_par_violation_o       (d_par),
      .par_violation_o            (d_par_any),
      .core_zoneid_i              (core_zoneid),
      .core_par_violation_i       (core_par),
      .core_mdbgen_o              (d_mdbgen),
      .core_zdbgen_o              (d_zdbgen)
  );

  openpif_cluster_lpm_tee #(
      .N_CORES (NC),
      .LPM_EN  (1'b1),
      .TEE_EN  (1'b1)
  ) u_en (
      .clk_i                      (clk),
      .rst_n_i                    (rst_n),
      .pad_flush_req_i            (pad_flush_req),
      .pad_l2cache_init_disable_i (pad_init_disable),
      .pad_iso_en_i               (pad_iso_en),
      .core_lpmd_o                (e_lpmd),
      .no_op_o                    (e_no_op),
      .flush_done_o               (e_flush_done),
      .core_lpmd_i                (core_lpmd),
      .core_l2_busy_i             (core_busy),
      .core_flush_done_i          (core_flush_done),
      .core_flush_req_o           (e_flush_req),
      .core_init_disable_o        (e_init_dis),
      .pad_mdbgen_i               (pad_mdbgen),
      .pad_zdbgen_i               (pad_zdbgen),
      .core_zoneid_o              (e_zoneid),
      .core_par_violation_o       (e_par),
      .par_violation_o            (e_par_any),
      .core_zoneid_i              (core_zoneid),
      .core_par_violation_i       (core_par),
      .core_mdbgen_o              (e_mdbgen),
      .core_zdbgen_o              (e_zdbgen)
  );

  int pass = 0;
  int fail = 0;

  task automatic chk(input string what, input logic cond);
    if (cond) begin
      pass++;
      $display("PASS: %s", what);
    end else begin
      fail++;
      $display("FAIL: %s (t=%0t)", what, $time);
    end
  endtask

  task automatic chk2(input string what, input logic [1:0] got, input logic [1:0] exp);
    if (got === exp) begin
      pass++;
      $display("PASS: %s = %b", what, got);
    end else begin
      fail++;
      $display("FAIL: %s = %b, expected %b (t=%0t)", what, got, exp, $time);
    end
  endtask

  initial begin
    // 复位期间给确定值
    pad_flush_req   = 1'b0;
    pad_init_disable= 1'b0;
    pad_iso_en      = '0;
    pad_mdbgen      = 1'b1;
    pad_zdbgen      = 16'hFFFF;
    core_lpmd       = {NC{2'b11}};
    core_busy       = '0;
    core_flush_done = '0;
    core_zoneid     = '0;
    core_par        = '0;

    repeat (4) @(posedge clk);
    rst_n <= 1'b0;
    repeat (2) @(posedge clk);
    rst_n <= 1'b1;
    @(posedge clk);

    // ---- 1) 默认档常量 ---------------------------------------------------
    chk("default: lpmd_b == 2'b11 (normal)", d_lpmd == {NC{2'b11}});
    chk("default: cpu_pad_no_op == 0", d_no_op === 1'b0);
    chk("default: flush_done == 0", d_flush_done === 1'b0);
    chk("default: flush_req fanout == 0", d_flush_req == '0);
    chk("default: mdbgen == 1 (release)", d_mdbgen === 1'b1);
    chk("default: zdbgen == 16'hFFFF (release)", d_zdbgen == 16'hFFFF);
    chk("default: zoneid == 0", d_zoneid == '0);
    chk("default: par_violation == 0", d_par == '0);
    chk("default: init_disable fanout == 0", d_init_dis == '0);

    // ---- 2) 使能档：lpmd 直通 / no_op 条件 -------------------------------
    core_lpmd = {NC{2'b11}};
    core_busy = '0;
    @(posedge clk);
    #1;
    chk("en: lpmd passthrough 11", e_lpmd == {NC{2'b11}});
    chk("en: no_op=0 while running", e_no_op === 1'b0);

    core_lpmd = {NC{2'b00}};   // 全核 WFI
    @(posedge clk);
    #1;
    chk("en: lpmd passthrough 00 (WFI)", e_lpmd == {NC{2'b00}});
    chk("en: no_op=1 (all sleep, L2 idle)", e_no_op === 1'b1);

    core_busy[0] = 1'b1;       // 某核 L2 仍有在飞
    #1;
    chk("en: no_op=0 while one L2 busy", e_no_op === 1'b0);
    core_busy[0] = 1'b0;

    core_lpmd[1] = 2'b11;      // 唤醒一核：中断/调试退出 WFI
    #1;
    chk("en: lpmd[1] back to 11 on wake", e_lpmd[1] == 2'b11);
    chk("en: no_op=0 while one core awake", e_no_op === 1'b0);

    // ---- 3) flush 四相握手 ----------------------------------------------
    core_lpmd = {NC{2'b00}};
    pad_flush_req = 1'b1;
    core_flush_done = '0;
    @(posedge clk);
    #1;
    chk("flush: req fans out to all cores", e_flush_req == {NC{1'b1}});
    chk("flush: done=0 before cores finish", e_flush_done === 1'b0);

    core_flush_done[0] = 1'b1;
    #1;
    chk("flush: done=0 while one core pending", e_flush_done === 1'b0);

    core_flush_done = {NC{1'b1}};
    #1;
    chk("flush: cpu done=1 after all cores done", e_flush_done === 1'b1);

    pad_flush_req = 1'b0;      // SoC 收到 done 后拉低 req
    #1;
    chk("flush: done falls with req (next SYS cycle)", e_flush_done === 1'b0);
    chk("flush: req fanout falls", e_flush_req == '0);
    core_flush_done = '0;

    // ---- 4) init_disable 扇出 --------------------------------------------
    pad_init_disable = 1'b1;
    #1;
    chk("init: en fanout == all 1", e_init_dis == {NC{1'b1}});
    chk("init: default fanout == all 1 (pin is static strap)", d_init_dis == {NC{1'b1}});
    pad_init_disable = 1'b0;
    #1;
    chk("init: back to 0", (e_init_dis == '0) && (d_init_dis == '0));

    // ---- 5) TEE 扇出 / 汇聚 ---------------------------------------------
    pad_mdbgen = 1'b0;
    pad_zdbgen = 16'h0000;
    core_zoneid = {4'h3, 4'h7};
    core_par    = {5'b0_0001, 5'b0_1000};
    #1;
    chk("tee: mdbgen fanout == 0 (M debug disabled)", e_mdbgen === 1'b0);
    chk("tee: zdbgen fanout == 0", e_zdbgen == 16'h0000);
    chk("tee: zoneid core0 == 7", e_zoneid[0] == 4'h7);
    chk("tee: zoneid core1 == 3", e_zoneid[1] == 4'h3);
    chk("tee: par_violation passthrough core0", e_par[0] == 5'b0_1000);
    chk("tee: par_violation passthrough core1", e_par[1] == 5'b0_0001);
    chk("tee: par_violation OR == 1 (reset hook)", e_par_any === 1'b1);
    // 默认档 TEE 全放行，与 pad 无关
    chk("tee: default mdbgen stays 1", d_mdbgen === 1'b1);
    chk("tee: default zdbgen stays FFFF", d_zdbgen == 16'hFFFF);
    chk("tee: default zoneid masked", d_zoneid == '0);
    chk("tee: default par masked", d_par == '0);
    chk("tee: default par OR masked", d_par_any === 1'b0);

    repeat (2) @(posedge clk);

    $display("RESULT tb_lpm_tee %s (pass=%0d fail=%0d)",
             (fail == 0) ? "PASS" : "FAIL", pass, fail);
    $finish;
  end

endmodule
