// =============================================================================
// 文件: verification/testcases/directed/m5_dft_cfg/tb_m5_obs.sv
// 模块: tb_m5_obs — CPU 运行观测信号（openpif_obs）逐条判据 TB
//
// 判据（INT 表 4.12 / 表 11.1）：
//   O1 retire0..2 同拍透传；PC 截断到 PC_W 位；mstatus 同拍镜像
//   O2 无退休阈值：连续 N 拍无任何退休时，第 N 拍 `cpu_debug_port`=1；
//      任一退休口有效即清零并同拍拉低（清零后从 1 重新计数）
//   O3 阈值 = 0 → `cpu_debug_port` 恒 0（功能关闭）
//   O4 `NO_RETIRE_EN=0`（ASIC 配置）→ 计数器不工作、`cpu_debug_port` 恒 0
//   O5 位数饱和：`CNT_W=4` 而阈值 = 20 → 永远到不了阈值（U-OBS-2 的显式行为）
//   O6 异步复位清零
//
// @spec-ref: spec/ip/params.md §5（观测信号与阈值口径 U-OBS-1/2/3）
// =============================================================================

`timescale 1ns/1ps

module tb_m5_obs;

  import openpif_params_pkg::*;

  logic clk;
  always #5 clk = ~clk;

  logic        rst_n;
  logic [2:0]  retire_vld;
  logic [2:0][63:0] retire_pc;
  logic [63:0] mstatus;
  logic [63:0] thr;

  // 三个实例只为交叉核对：PC/mstatus 只逐位核对部分端口位，未用的高位是预期
  // （不是漏接），故在此局部关闭 UNUSEDSIGNAL。
  /* verilator lint_off UNUSEDSIGNAL */
  // ---- DUT0：默认（FPGA 配置，CNT_W=32）----
  logic [2:0]           o_vld, o_vld4, o_vld_off;
  logic [2:0][39:0]     o_pc, o_pc4;
  logic [2:0][47:0]     o_pc_off;
  logic [63:0]          o_mst, o_mst4, o_mst_off;
  logic                 o_dbg, o_dbg4, o_dbg_off;

  /* verilator lint_on UNUSEDSIGNAL */
  openpif_obs #(
    .RETIRE_PORTS(3), .PC_W(40), .NO_RETIRE_EN(1'b1), .CNT_W(32)
  ) u_obs (
    .clk(clk), .rst_n(rst_n),
    .retire_vld_i(retire_vld), .retire_pc_i(retire_pc),
    .mstatus_i(mstatus), .no_retire_threshold_i(thr),
    .pad_retire_o(o_vld), .pad_retire_pc_o(o_pc),
    .pad_mstatus_o(o_mst), .cpu_debug_port_o(o_dbg)
  );

  // ---- DUT4：CNT_W=4（饱和行为）----
  openpif_obs #(
    .RETIRE_PORTS(3), .PC_W(40), .NO_RETIRE_EN(1'b1), .CNT_W(4)
  ) u_obs4 (
    .clk(clk), .rst_n(rst_n),
    .retire_vld_i(retire_vld), .retire_pc_i(retire_pc),
    .mstatus_i(mstatus), .no_retire_threshold_i(thr),
    .pad_retire_o(o_vld4), .pad_retire_pc_o(o_pc4),
    .pad_mstatus_o(o_mst4), .cpu_debug_port_o(o_dbg4)
  );

  // ---- DUTOFF：NO_RETIRE_EN=0（ASIC 配置）----
  openpif_obs #(
    .RETIRE_PORTS(3), .PC_W(48), .NO_RETIRE_EN(1'b0), .CNT_W(32)
  ) u_obs_off (
    .clk(clk), .rst_n(rst_n),
    .retire_vld_i(retire_vld), .retire_pc_i(retire_pc),
    .mstatus_i(mstatus), .no_retire_threshold_i(thr),
    .pad_retire_o(o_vld_off), .pad_retire_pc_o(o_pc_off),
    .pad_mstatus_o(o_mst_off), .cpu_debug_port_o(o_dbg_off)
  );

  int errs;
  task automatic chk(input string name, input bit cond);
    begin
      if (cond) $display("[unit] check %-52s PASS", name);
      else begin
        $display("[unit] check %-52s FAIL", name);
        errs = errs + 1;
      end
    end
  endtask

  // 连续 N 拍空闲：逐拍核对 debug_port
  //   所有激励只在 negedge 改（避免与 DUT 的 posedge 采样同 delta 竞争）；
  //   采样在 negedge+1ns（当前拍内、时钟稳定）。
  //   第 k 个空闲拍 = 清零后第 k 个时钟周期，期望 debug = (k >= 阈值)。
  // 注意：`dbg` MUST 用 ref 传（SV 的 input 参数在 task 入口按值拷贝，会读到
  // 调用时刻的旧值 —— 这正是本轮曾出现的「采样拿到上一拍」问题）。
  task automatic idle_run(input string tag, ref logic dbg, input int thr_l,
                          input int cycles);
    begin
      @(negedge clk); retire_vld = 3'b001;   // 退休拍（下一个 posedge 采到）
      @(negedge clk); retire_vld = 3'b000;   // 从这一拍起空闲 → 空闲第 1 拍
      for (int k = 1; k <= cycles; k++) begin
        #1;
        chk($sformatf("%s 空闲第 %0d 拍 debug(实=%0b 期=%0b)", tag, k, dbg, (k >= thr_l)),
            dbg === (k >= thr_l));
        @(negedge clk);
      end
    end
  endtask

  initial begin
    errs = 0;
    clk = 1'b0; rst_n = 1'b0;
    retire_vld = 3'b000;
    retire_pc  = '0;
    mstatus    = 64'h0000_0000_0000_1800;
    thr        = 64'd0;
    #2 rst_n = 1'b1;
    #5;

    // =====================================================================
    // O1 透传与截断
    // =====================================================================
    $display("[unit] ---- O1 透传/截断 ----");
    retire_vld = 3'b101;
    retire_pc[0] = 64'h1_2345_6789_A;
    retire_pc[1] = 64'hFFFF_FFFF_FFFF_FFFF;
    retire_pc[2] = 64'h0000_0000_8000_0040;
    mstatus      = 64'hA5A5_5A5A_1234_1800;
    #1;
    chk("O1 retire vld 逐位透传",     o_vld == 3'b101);
    chk("O1 retire0_pc 截到 [39:0]",  o_pc[0] == 40'h12_3456_789A);
    chk("O1 retire1_pc 全 1 截断",    o_pc[1] == 40'hFF_FFFF_FFFF);
    chk("O1 retire2_pc = 0x8000_0040",o_pc[2] == 40'h00_8000_0040);
    chk("O1 mstatus 同拍镜像",        o_mst == 64'hA5A5_5A5A_1234_1800);
    chk("O1 PC_W=48 实例保留高位",    o_pc_off[0] == 48'h1234_5678_9A);
    chk("O1 三实例 vld 一致",         (o_vld4 == o_vld) && (o_vld_off == o_vld));
    chk("O1 三实例 pc/mstatus 一致",  (o_pc4[0] == o_pc[0]) && (o_mst4 == o_mst) && (o_mst_off == o_mst));
    retire_vld = 3'b000;
    #1;

    // =====================================================================
    // O2 阈值语义（thr=4）
    // =====================================================================
    $display("[unit] ---- O2 阈值语义 ----");
    thr = 64'd4;
    idle_run("O2 thr=4", o_dbg, 4, 8);

    // 任一退休口清零：port2 有效也算「有退休」
    thr = 64'd4;
    @(negedge clk); retire_vld = 3'b001;   // 退休拍
    @(negedge clk); retire_vld = 3'b000;   // 空闲第 1 拍
    #1 chk("O2 清零后 debug=0",            o_dbg === 1'b0);
    repeat (2) @(negedge clk);
    #1 chk("O2 空闲第 3 拍仍未到阈值",      o_dbg === 1'b0);
    @(negedge clk);
    #1 chk("O2 空闲第 4 拍到达阈值",        o_dbg === 1'b1);
    @(negedge clk) retire_vld = 3'b100;    // 只有 retire2 有效
    @(negedge clk) retire_vld = 3'b000;
    #1 chk("O2 任一退休口（retire2）清零",  o_dbg === 1'b0);
    thr = 64'd0;
    @(negedge clk); #1;
    chk("O3 thr=0 → debug 恒 0", o_dbg === 1'b0);

    // =====================================================================
    // O4 NO_RETIRE_EN=0
    // =====================================================================
    $display("[unit] ---- O4/O5 ----");
    thr = 64'd2;
    idle_run("O4 NO_RETIRE_EN=0", o_dbg_off, 1 << 30, 10);   // 期望恒 0

    // =====================================================================
    // O5 位数饱和（CNT_W=4，thr=20 永远到不了）
    // =====================================================================
    thr = 64'd20;
    idle_run("O5 CNT_W=4 thr=20", o_dbg4, 1 << 30, 24);      // 期望恒 0
    // 同实例：thr=6（在 4 bit 计数范围内）仍正常触发
    thr = 64'd6;
    idle_run("O5 CNT_W=4 thr=6", o_dbg4, 6, 8);

    // =====================================================================
    // O6 异步复位
    // =====================================================================
    thr = 64'd2;
    idle_run("O6 复位前", o_dbg, 2, 4);
    @(negedge clk) rst_n = 1'b0;
    #1 chk("O6 异步复位 → debug=0", o_dbg === 1'b0);
    @(negedge clk) rst_n = 1'b1;          // 复位释放后从第 1 拍重新计数
    #1 chk("O6 复位后第 1 拍 debug=0", o_dbg === 1'b0);
    @(negedge clk);
    #1 chk("O6 复位后第 2 拍触发",     o_dbg === 1'b1);

    if (errs == 0) $display("RESULT m5_obs PASS");
    else           $display("RESULT m5_obs FAIL (%0d errors)", errs);
    $finish;
  end

endmodule : tb_m5_obs
