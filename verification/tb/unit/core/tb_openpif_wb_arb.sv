// tb_openpif_wb_arb.sv — openpif_wb_arb 定向单元 TB
//
// 覆盖：8 通道并发写回、同拍同 preg（int/fp）仲裁、x0/store 不写 PRF、
//       flush_mask 屏蔽、ROB 完成项逐条路由、LSQ 旁路（load/AMO 与 store 数据）、
//       CSR 单口选择与 flush 门控。
`timescale 1ns/1ps

module tb_openpif_wb_arb;
  import openpif_params_pkg::*;

  localparam int FP_PREG_W = $clog2(PRF_FP_ENTRIES);

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 输入 ----
  logic [7:0]             wb_valid = '0;
  logic [7:0][ROB_W-1:0]  wb_rob_tag = '0;
  logic [5:0][PREG_W-1:0] wb_int_preg = '0;
  logic [1:0][FP_PREG_W-1:0] wb_fp_preg = '0;
  logic [7:0][63:0]       wb_data = '0;
  logic [7:0][4:0]        wb_fflags = '0;
  logic [7:0]             wb_exc_valid = '0;
  logic [7:0][4:0]        wb_exc_cause = '0;
  logic [7:0][VA_W-1:0]   wb_exc_tval = '0;
  logic [7:0]             wb_ser_done = '0;
  logic [7:0]             wb_csr_en = '0;
  logic [7:0][11:0]       wb_csr_addr = '0;
  logic [7:0][63:0]       wb_csr_wdata = '0;
  logic [7:0]             wb_wr_preg = '0;
  logic [7:0]             wb_lsq = '0;
  logic [7:0]             wb_store = '0;
  logic [7:0]             flush_mask = '0;

  // ---- DUT 输出 ----
  logic [5:0]             prf_int_wr_en;
  logic [5:0][PREG_W-1:0] prf_int_wr_addr;
  logic [5:0][63:0]       prf_int_wr_data;
  logic [1:0]             prf_fp_wr_en;
  logic [1:0][FP_PREG_W-1:0] prf_fp_wr_addr;
  logic [1:0][63:0]       prf_fp_wr_data;
  logic [7:0]             rob_wb_valid;
  logic [7:0][ROB_W-1:0]  rob_wb_tag;
  logic [7:0][4:0]        rob_wb_fflags;
  logic [7:0]             rob_exc_valid;
  logic [7:0][4:0]        rob_exc_cause;
  logic [7:0][VA_W-1:0]   rob_exc_tval;
  logic [7:0]             rob_ser_done;
  logic [7:0]             rob_csr_en;
  logic [7:0][11:0]       rob_csr_addr;
  logic [7:0][63:0]       rob_csr_wdata;
  logic [7:0]             lsq_wb_valid;
  logic [7:0][ROB_W-1:0]  lsq_wb_tag;
  logic [7:0][63:0]       lsq_wb_data;
  logic [7:0]             lsq_wb_is_fp;
  logic [7:0]             lsq_wb_is_store;
  logic                   csr_wr_valid;
  logic [11:0]            csr_wr_addr;
  logic [63:0]            csr_wr_wdata;
  logic [ROB_W-1:0]       csr_wr_rob_tag;
  logic [7:0]             same_preg_conflict;
  logic [3:0]             prf_int_wr_cnt;
  logic [1:0]             prf_fp_wr_cnt;

  openpif_wb_arb dut (
      .wb_valid_i         (wb_valid),
      .wb_rob_tag_i       (wb_rob_tag),
      .wb_int_preg_i      (wb_int_preg),
      .wb_fp_preg_i       (wb_fp_preg),
      .wb_data_i          (wb_data),
      .wb_fflags_i        (wb_fflags),
      .wb_exc_valid_i     (wb_exc_valid),
      .wb_exc_cause_i     (wb_exc_cause),
      .wb_exc_tval_i      (wb_exc_tval),
      .wb_ser_done_i      (wb_ser_done),
      .wb_csr_en_i        (wb_csr_en),
      .wb_csr_addr_i      (wb_csr_addr),
      .wb_csr_wdata_i     (wb_csr_wdata),
      .wb_wr_preg_i       (wb_wr_preg),
      .wb_lsq_i           (wb_lsq),
      .wb_store_i         (wb_store),
      .flush_mask_i       (flush_mask),
      .prf_int_wr_en_o    (prf_int_wr_en),
      .prf_int_wr_addr_o  (prf_int_wr_addr),
      .prf_int_wr_data_o  (prf_int_wr_data),
      .prf_fp_wr_en_o     (prf_fp_wr_en),
      .prf_fp_wr_addr_o   (prf_fp_wr_addr),
      .prf_fp_wr_data_o   (prf_fp_wr_data),
      .rob_wb_valid_o     (rob_wb_valid),
      .rob_wb_tag_o       (rob_wb_tag),
      .rob_wb_fflags_o    (rob_wb_fflags),
      .rob_exc_valid_o    (rob_exc_valid),
      .rob_exc_cause_o    (rob_exc_cause),
      .rob_exc_tval_o     (rob_exc_tval),
      .rob_ser_done_o     (rob_ser_done),
      .rob_csr_en_o       (rob_csr_en),
      .rob_csr_addr_o     (rob_csr_addr),
      .rob_csr_wdata_o    (rob_csr_wdata),
      .lsq_wb_valid_o     (lsq_wb_valid),
      .lsq_wb_tag_o       (lsq_wb_tag),
      .lsq_wb_data_o      (lsq_wb_data),
      .lsq_wb_is_fp_o     (lsq_wb_is_fp),
      .lsq_wb_is_store_o  (lsq_wb_is_store),
      .csr_wr_valid_o     (csr_wr_valid),
      .csr_wr_addr_o      (csr_wr_addr),
      .csr_wr_wdata_o     (csr_wr_wdata),
      .csr_wr_rob_tag_o   (csr_wr_rob_tag),
      .same_preg_conflict_o (same_preg_conflict),
      .prf_int_wr_cnt_o   (prf_int_wr_cnt),
      .prf_fp_wr_cnt_o    (prf_fp_wr_cnt)
  );

  task automatic clear_inputs();
    wb_valid     = '0;
    wb_rob_tag   = '0;
    wb_int_preg  = '0;
    wb_fp_preg   = '0;
    wb_data      = '0;
    wb_fflags    = '0;
    wb_exc_valid = '0;
    wb_exc_cause = '0;
    wb_exc_tval  = '0;
    wb_ser_done  = '0;
    wb_csr_en    = '0;
    wb_csr_addr  = '0;
    wb_csr_wdata = '0;
    wb_wr_preg   = '0;
    wb_lsq       = '0;
    wb_store     = '0;
    flush_mask   = '0;
    #0.1;
  endtask

  // 8 条总线：int lane i -> preg 10+i；fp lane 0/1 -> preg 3/4。
  task automatic drive_all_ports();
    wb_valid   = 8'hFF;
    wb_wr_preg = 8'hFF;
    for (int i = 0; i < 6; i++) begin
      wb_int_preg[i] = 9'(10 + i);
      wb_data[i]     = 64'hA000_0000_0000_0000 + 64'(i);
      wb_rob_tag[i]  = 8'(i);
      wb_fflags[i]   = 5'h00;
    end
    wb_fp_preg[0] = 8'd3;
    wb_fp_preg[1] = 8'd4;
    wb_data[6]    = 64'hF000_0000_0000_0006;
    wb_data[7]    = 64'hF000_0000_0000_0007;
    wb_rob_tag[6] = 8'd6;
    wb_rob_tag[7] = 8'd7;
    wb_fflags[6]  = 5'h05;
    wb_fflags[7]  = 5'h0A;
    #0.1;
  endtask

  initial begin
    clear_inputs();

    // ---- T1 idle ---------------------------------------------------------
    check(prf_int_wr_en === 6'b000000, "idle: no int PRF writes");
    check(prf_fp_wr_en === 2'b00, "idle: no fp PRF writes");
    check(rob_wb_valid === 8'h00, "idle: no ROB completions");
    check(lsq_wb_valid === 8'h00, "idle: no LSQ updates");
    check(csr_wr_valid === 1'b0, "idle: no CSR write");
    check(prf_int_wr_cnt === 4'd0 && prf_fp_wr_cnt === 2'd0, "idle: write counts 0");
    check(same_preg_conflict === 8'h00, "idle: no conflicts");

    // ---- T2 8 通道并发、地址/数据/旁路路由 -------------------------------
    drive_all_ports();
    check(prf_int_wr_en === 6'b111111, "concurrent: all 6 int write ports enabled");
    check(prf_fp_wr_en === 2'b11, "concurrent: both fp ports enabled");
    check(prf_int_wr_addr[0] === 9'd10 && prf_int_wr_addr[5] === 9'd15,
          "concurrent: int preg mapping");
    check(prf_int_wr_data[3] === 64'hA000_0000_0000_0003, "concurrent: int data mapping");
    check(prf_fp_wr_addr[0] === 8'd3 && prf_fp_wr_addr[1] === 8'd4,
          "concurrent: fp preg mapping");
    check(prf_fp_wr_data[1] === 64'hF000_0000_0000_0007, "concurrent: fp data mapping");
    check(prf_int_wr_cnt === 4'd6 && prf_fp_wr_cnt === 2'd2, "concurrent: counts 6/2");

    check(rob_wb_valid === 8'hFF, "concurrent: all 8 ROB completions");
    check(rob_wb_tag[0] === 8'd0 && rob_wb_tag[7] === 8'd7, "concurrent: ROB tags");
    check(rob_wb_fflags[6] === 5'h05 && rob_wb_fflags[7] === 5'h0A,
          "concurrent: fp fflags side-band");
    check(lsq_wb_valid === 8'h00, "concurrent: no LSQ lane requested");
    check(same_preg_conflict === 8'h00, "concurrent: no same-preg conflict");

    // ---- T3 int 同 preg：低编号胜 ---------------------------------------
    clear_inputs();
    wb_valid   = 8'h3F;
    wb_wr_preg = 8'h3F;
    wb_int_preg[0] = 9'd20;
    wb_int_preg[1] = 9'd21;
    wb_int_preg[2] = 9'd20;
    wb_int_preg[3] = 9'd22;
    wb_int_preg[4] = 9'd21;
    wb_int_preg[5] = 9'd23;
    for (int i = 0; i < 6; i++) begin
      wb_data[i]    = 64'hB000 + 64'(i);
      wb_rob_tag[i] = 8'(i);
    end
    #0.1;
    check(prf_int_wr_en === 6'b101011, "same preg: lanes 2 and 4 suppressed");
    check(prf_int_wr_addr[0] === 9'd20 && prf_int_wr_data[0] === 64'hB000,
          "same preg: lane 0 wins preg 20");
    check(prf_int_wr_addr[1] === 9'd21 && prf_int_wr_data[1] === 64'hB001,
          "same preg: lane 1 wins preg 21");
    check(prf_int_wr_cnt === 4'd4, "same preg: 4 distinct int writes");
    check(same_preg_conflict === 8'b0001_0100, "same preg: conflict bitmap lanes 2,4");
    check(rob_wb_valid === 8'h3F, "same preg: ROB still receives all completions");

    // ---- T4 int 全 6 通道同 preg ----------------------------------------
    clear_inputs();
    wb_valid   = 8'h3F;
    wb_wr_preg = 8'h3F;
    for (int i = 0; i < 6; i++) wb_int_preg[i] = 9'd30;
    #0.1;
    check(prf_int_wr_en === 6'b000001, "all-same preg: only lane 0 writes");
    check(same_preg_conflict === 8'b0011_1110, "all-same preg: lanes 1..5 conflicted");
    check(prf_int_wr_cnt === 4'd1, "all-same preg: single int write");

    // ---- T5 fp 同 preg：fw0 胜 ------------------------------------------
    clear_inputs();
    wb_valid      = 8'hC0;
    wb_wr_preg    = 8'hC0;
    wb_fp_preg[0] = 8'd7;
    wb_fp_preg[1] = 8'd7;
    wb_data[6]    = 64'hF6;
    wb_data[7]    = 64'hF7;
    #0.1;
    check(prf_fp_wr_en === 2'b01, "fp same preg: only fw0 writes");
    check(prf_fp_wr_addr[0] === 8'd7 && prf_fp_wr_data[0] === 64'hF6,
          "fp same preg: fw0 data wins");
    check(same_preg_conflict[7] === 1'b1 && same_preg_conflict[6] === 1'b0,
          "fp same preg: conflict on fw1");
    check(prf_fp_wr_cnt === 2'd1, "fp same preg: one fp write");

    // ---- T6 x0 / store 不写 PRF；store 进 ROB 与 LSQ ---------------------
    clear_inputs();
    wb_valid     = 8'h0B;      // lane 0,1,3
    wb_wr_preg   = 8'h0B;
    wb_int_preg[0] = '0;       // x0
    wb_int_preg[1] = 9'd5;
    wb_int_preg[3] = 9'd6;
    wb_store[3]  = 1'b1;       // lane 3 是纯 store 数据
    wb_lsq[3]    = 1'b1;
    wb_data[1]   = 64'hD1;
    wb_data[3]   = 64'hD3;
    wb_rob_tag[3] = 8'h33;
    #0.1;
    check(prf_int_wr_en === 6'b000010, "x0/store: only lane 1 writes PRF");
    check(prf_int_wr_addr[1] === 9'd5, "x0/store: lane 1 preg 5");
    check(rob_wb_valid === 8'h0B, "x0/store: both still complete in ROB");
    check(lsq_wb_valid === 8'h08, "x0/store: only store lane reaches LSQ");
    check(lsq_wb_is_store[3] === 1'b1 && lsq_wb_data[3] === 64'hD3,
          "x0/store: LSQ store data");
    check(lsq_wb_is_fp[3] === 1'b0, "x0/store: LSQ int classification");

    // ---- T7 load/AMO 旁路到 LSQ ----------------------------------------
    clear_inputs();
    wb_valid   = 8'h08;        // lane 3
    wb_wr_preg = 8'h08;
    wb_int_preg[3] = 9'd9;
    wb_lsq[3]  = 1'b1;
    wb_data[3] = 64'hCAFE;
    wb_rob_tag[3] = 8'h44;
    #0.1;
    check(prf_int_wr_en === 6'b001000, "load: writes PRF");
    check(lsq_wb_valid === 8'h08 && lsq_wb_data[3] === 64'hCAFE,
          "load: LSQ side-band gets data");
    check(lsq_wb_tag[3] === 8'h44 && lsq_wb_is_store[3] === 1'b0,
          "load: LSQ tag / not store");

    // ---- T8 flush_mask 门控 --------------------------------------------
    clear_inputs();
    drive_all_ports();
    flush_mask = 8'h0F;        // 取消 lane 0..3
    #0.1;
    check(prf_int_wr_en === 6'b110000, "flush: only lanes 4,5 int writes");
    check(prf_fp_wr_en === 2'b11, "flush: fp lanes unaffected");
    check(rob_wb_valid === 8'hF0, "flush: ROB valid masked");
    check(rob_exc_valid === 8'h00, "flush: exception bits masked with lane");
    check(prf_int_wr_cnt === 4'd2, "flush: int write count 2");

    // 全屏蔽
    flush_mask = 8'hFF;
    #0.1;
    check(prf_int_wr_en === 6'b000000 && prf_fp_wr_en === 2'b00, "flush all: no PRF writes");
    check(rob_wb_valid === 8'h00 && lsq_wb_valid === 8'h00, "flush all: no ROB/LSQ");
    check(csr_wr_valid === 1'b0, "flush all: no CSR write");

    // ---- T9 CSR 单口选择 ------------------------------------------------
    clear_inputs();
    wb_valid    = 8'h0A;       // lane 1,3
    wb_csr_en   = 8'h0A;
    wb_csr_addr[1]  = 12'h300;
    wb_csr_addr[3]  = 12'h301;
    wb_csr_wdata[1] = 64'h1111;
    wb_csr_wdata[3] = 64'h3333;
    wb_rob_tag[1]   = 8'h21;
    wb_rob_tag[3]   = 8'h23;
    #0.1;
    check(csr_wr_valid === 1'b1, "csr: write valid");
    check(csr_wr_addr === 12'h300 && csr_wr_wdata === 64'h1111,
          "csr: lowest lane wins");
    check(csr_wr_rob_tag === 8'h21, "csr: rob tag follows selected lane");
    check(rob_csr_en === 8'h0A, "csr: ROB sees both csr side-band lanes");

    flush_mask = 8'h02;        // 取消 lane 1
    #0.1;
    check(csr_wr_addr === 12'h301 && csr_wr_wdata === 64'h3333,
          "csr: mask falls through to lane 3");
    flush_mask = 8'h0A;
    #0.1;
    check(csr_wr_valid === 1'b0, "csr: all csr lanes masked");

    // ---- T10 fp load 旁路分类 -------------------------------------------
    clear_inputs();
    wb_valid      = 8'hC0;
    wb_wr_preg    = 8'hC0;
    wb_lsq        = 8'h80;     // 只有 fw1 是 fp load 数据
    wb_fp_preg[0] = 8'd1;
    wb_fp_preg[1] = 8'd2;
    wb_data[6]    = 64'h1111_2222;
    wb_data[7]    = 64'h3333_4444;
    #0.1;
    check(prf_fp_wr_en === 2'b11, "fp load: both fp writes");
    check(lsq_wb_valid === 8'h80, "fp load: only fw1 routed to LSQ");
    check(lsq_wb_is_fp[7] === 1'b1 && lsq_wb_data[7] === 64'h3333_4444,
          "fp load: fw1 classified as fp and data matches");

    // ---- T11 异常/flags/ser 侧带随 lane 路由 -----------------------------
    clear_inputs();
    wb_valid       = 8'h21;    // lane 0,5
    wb_exc_valid   = 8'h20;
    wb_exc_cause[5] = 5'd7;
    wb_exc_tval[5]  = 39'h1234;
    wb_ser_done[0]  = 1'b1;
    wb_fflags[0]    = 5'h1F;
    wb_rob_tag[0]   = 8'hAA;
    wb_rob_tag[5]   = 8'hBB;
    #0.1;
    check(rob_wb_valid === 8'h21, "side-band: both completions");
    check(rob_exc_valid === 8'h20 && rob_exc_cause[5] === 5'd7 &&
          rob_exc_tval[5] === 39'h1234, "side-band: exception fields on lane 5");
    check(rob_ser_done[0] === 1'b1, "side-band: serializing done on lane 0");
    check(rob_wb_fflags[0] === 5'h1F, "side-band: fflags on lane 0");

    clear_inputs();
    $display("TB openpif_wb_arb: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_openpif_wb_arb failed");
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "tb_openpif_wb_arb timeout");
  end
endmodule
