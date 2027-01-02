// tb_exec_top_sys.sv — exec_top 的 CSR/SYS 集成 TB（P3 共享口 / w3 写回 / 侧带）
//
// 覆盖
//   - sys uop 经 ex_sys 在 w3 送出 `wb_pkt_t`（valid/data/dst_preg/rob_tag）；
//   - CSR 读值进 w3 与 PRF 写口（bypass 总线可见），`csr_wb_*` 侧带同拍有效；
//   - `rd = x0`：完成项仍有效，但 PRF 写使能/bypass 为 0；
//   - `alu_valid_i[3]` 与 `sys_valid_i` 同拍时 w3 归 ex_sys（共享口互斥口径）；
//   - ebreak 经 w3 带出 EXC_BREAKPOINT + mtval=pc；
//   - mret 完成并给出 xret 脉冲；非 ROB head / flush / 复位下无完成项；
//   - ser_done 与 w3 完成项同拍且只一拍。
//
// 判据：TB exec_top_sys: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_exec_top_sys;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_csr_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  always #1 clk = ~clk;

  logic rst_n = 1'b0;
  logic flush;
  logic [ROB_W-1:0] flush_tag;

  logic                  sys_valid;
  fu_e                   sys_fu;
  logic [11:0]           sys_csr_addr;
  csr_op_e               sys_csr_op;
  logic [63:0]           sys_src;
  logic [PREG_W-1:0]     sys_dst;
  logic                  sys_dst_is_x0;
  logic [ROB_W-1:0]      sys_rob;
  logic [VA_W-1:0]       sys_pc;
  logic [31:0]           sys_inst;
  logic                  sys_head;
  logic                  sys_fence, sys_fencei, sys_wfi, sys_ebreak;
  logic                  sys_mret, sys_sret, sys_dret, sys_ecall;
  logic                  sys_dec_exc;
  exc_cause_e            sys_dec_cause;
  logic [VA_W-1:0]       sys_dec_tval;
  logic [1:0]            sys_prv;
  logic [63:0]           sys_mstatus;
  logic [63:0]           csr_rdata;
  logic                  csr_hit, csr_illegal;
  logic                  sq_empty, fence_ack_in;
  logic [4:0]            fflags_in;
  logic [2:0]            frm_in;

  wb_pkt_t [3:0] wb;
  logic          csr_req, csr_write, csr_rd_is_x0;
  logic [11:0]   csr_addr_o;
  csr_op_e       csr_op_o;
  logic [63:0]   csr_wdata;
  logic          csr_wb_en, fcsr_wb_en, fcsr_we;
  logic [11:0]   csr_wb_addr;
  logic [63:0]   csr_wb_wdata, fcsr_wb_wdata, fcsr_wdata;
  logic [2:0]    frm_o;
  logic          sys_rd_valid, sys_wb_valid;
  logic [63:0]   sys_rd;
  logic [ROB_W-1:0] sys_wb_rob;
  logic          ser_req, ser_done, fence_req, fence_ack_o;
  logic          xret_valid, xret_sret, wfi_o, ebreak_o, dret_o;
  logic          sys_exc_valid;
  exc_cause_e    sys_exc_cause;
  logic [VA_W-1:0] sys_exc_tval;
  logic [PRF_INT_WR_PORTS-1:0]        bypass_valid;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0] bypass_preg;
  logic [PRF_INT_WR_PORTS-1:0][63:0]  bypass_data;

  // 只为验证 w3 归属而驱动的 ALU P3 输入
  logic [3:0]            alu_valid;
  alu_op_e [3:0]         alu_op;
  logic [3:0][63:0]      alu_a, alu_b;
  logic [3:0][VA_W-1:0]  alu_pc;
  logic [3:0][PREG_W-1:0] alu_dst;
  logic [3:0][ROB_W-1:0]  alu_rob;

  openpif_exec_top dut (
      .clk_i     (clk),
      .rst_n_i   (rst_n),
      .alu_valid_i (alu_valid),
      .alu_op_i  (alu_op),
      .alu_a_i   (alu_a),
      .alu_b_i   (alu_b),
      .alu_pc_i  (alu_pc),
      .alu_dst_i (alu_dst),
      .alu_rob_i (alu_rob),
      .flush_i   (flush),
      .flush_tag_i (flush_tag),
      // I-221：本 TB 不覆盖 canonical 判定，恒 0（Bare 口径）
      .canon_en_i (1'b0),
      .canon_en_mem_i (1'b0),
      .sys_valid_i       (sys_valid),
      .sys_fu_i          (sys_fu),
      .sys_csr_addr_i    (sys_csr_addr),
      .sys_csr_op_i      (sys_csr_op),
      .sys_src_i         (sys_src),
      .sys_dst_i         (sys_dst),
      .sys_dst_is_x0_i   (sys_dst_is_x0),
      .sys_rob_i         (sys_rob),
      .sys_pc_i          (sys_pc),
      .sys_inst_i        (sys_inst),
      .sys_is_rob_head_i (sys_head),
      .sys_is_fence_i    (sys_fence),
      .sys_is_fencei_i   (sys_fencei),
      .sys_is_wfi_i      (sys_wfi),
      .sys_is_ebreak_i   (sys_ebreak),
      .sys_is_mret_i     (sys_mret),
      .sys_is_sret_i     (sys_sret),
      .sys_is_dret_i     (sys_dret),
      .sys_is_ecall_i    (sys_ecall),
      .sys_dec_exc_valid_i (sys_dec_exc),
      .sys_dec_exc_cause_i (sys_dec_cause),
      .sys_dec_exc_tval_i  (sys_dec_tval),
      .sys_prv_i         (sys_prv),
      .sys_mstatus_i     (sys_mstatus),
      .sys_is_xt_cache_i (1'b0), .mcper_sper_i (1'b1), .mx_ucme_i (1'b0),
      .csr_rdata_i       (csr_rdata),
      .csr_hit_i         (csr_hit),
      .csr_illegal_i     (csr_illegal),
      .sq_empty_i        (sq_empty),
      .fence_ack_i       (fence_ack_in),
      .fflags_i          (fflags_in),
      .frm_i             (frm_in),
      .csr_req_o         (csr_req),
      .csr_addr_o        (csr_addr_o),
      .csr_op_o          (csr_op_o),
      .csr_wdata_o       (csr_wdata),
      .csr_write_o       (csr_write),
      .csr_rd_is_x0_o    (csr_rd_is_x0),
      .csr_wb_en_o       (csr_wb_en),
      .csr_wb_addr_o     (csr_wb_addr),
      .csr_wb_wdata_o    (csr_wb_wdata),
      .fcsr_wb_en_o      (fcsr_wb_en),
      .fcsr_wb_wdata_o   (fcsr_wb_wdata),
      .fcsr_we_o         (fcsr_we),
      .fcsr_wdata_o      (fcsr_wdata),
      .frm_o             (frm_o),
      .sys_rd_valid_o    (sys_rd_valid),
      .sys_rd_o          (sys_rd),
      .sys_wb_valid_o    (sys_wb_valid),
      .sys_wb_rob_o      (sys_wb_rob),
      .ser_req_o         (ser_req),
      .ser_done_o        (ser_done),
      .fence_req_o       (fence_req),
      .fence_ack_o       (fence_ack_o),
      .xret_valid_o      (xret_valid),
      .xret_sret_o       (xret_sret),
      .wfi_o             (wfi_o),
      .ebreak_o          (ebreak_o),
      .dret_o            (dret_o),
      .sys_exc_valid_o   (sys_exc_valid),
      .sys_exc_cause_o   (sys_exc_cause),
      .sys_exc_tval_o    (sys_exc_tval),
      .wb_o              (wb),
      .bypass_valid_o    (bypass_valid),
      .bypass_preg_o     (bypass_preg),
      .bypass_data_o     (bypass_data)
  );

  task automatic defaults();
    flush        = 1'b0;
    flush_tag    = 8'd0;
    sys_valid    = 1'b0;
    sys_fu       = FU_CSR;
    sys_csr_addr = CSR_MSTATUS;
    sys_csr_op   = CSR_RW;
    sys_src      = 64'd0;
    sys_dst      = '0;
    sys_dst_is_x0 = 1'b0;
    sys_rob      = 8'd0;
    sys_pc       = '0;
    sys_inst     = 32'h0000_0073;
    sys_head     = 1'b1;
    sys_fence    = 1'b0;
    sys_fencei   = 1'b0;
    sys_wfi      = 1'b0;
    sys_ebreak   = 1'b0;
    sys_mret     = 1'b0;
    sys_sret     = 1'b0;
    sys_dret     = 1'b0;
    sys_ecall    = 1'b0;
    sys_dec_exc  = 1'b0;
    sys_dec_cause = EXC_NONE;
    sys_dec_tval = '0;
    sys_prv      = 2'd3;
    sys_mstatus  = 64'd0;
    csr_rdata    = 64'h0000_0000_0000_1800;
    csr_hit      = 1'b1;
    csr_illegal  = 1'b0;
    sq_empty     = 1'b1;
    fence_ack_in = 1'b1;
    fflags_in    = 5'h0B;
    frm_in       = 3'd2;
    alu_valid    = '0;
    alu_op       = '{default: ALU_ADD};
    alu_a        = '0;
    alu_b        = '0;
    alu_pc       = '0;
    alu_dst      = '0;
    alu_rob      = '0;
  endtask

  task automatic clear_op();
    @(negedge clk);
    sys_valid = 1'b0;
    flush     = 1'b0;
    sys_fu    = FU_CSR;
    sys_fence = 1'b0; sys_fencei = 1'b0; sys_wfi = 1'b0;
    sys_ebreak = 1'b0; sys_mret = 1'b0; sys_sret = 1'b0; sys_dret = 1'b0;
    sys_ecall  = 1'b0;
    sys_dec_exc = 1'b0;
    alu_valid = '0;
    @(negedge clk);
    #0.1;
  endtask

  initial begin
    defaults();
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ===================================================================
    // 1) CSRRS：w3 完成项 + rd 值 + PRF/bypass + CSR 侧带
    // ===================================================================
    sys_valid = 1'b1; sys_fu = FU_CSR; sys_csr_op = CSR_RS;
    sys_csr_addr = CSR_MSTATUS; sys_src = 64'h8;
    sys_dst = 'd5; sys_rob = 8'd7; sys_head = 1'b1;
    #0.2;
    chk(csr_req && (csr_addr_o == CSR_MSTATUS) && (csr_op_o == CSR_RS),
        "w3: csr read query");
    chk(wb[3].valid && (wb[3].rob_tag == 8'd7) && (wb[3].dst_preg == 'd5),
        "w3: completion packet fields");
    chk(wb[3].data == 64'h1800, "w3: rd = old CSR value");
    chk(!wb[3].exception, "w3: no exception");
    chk(sys_rd_valid && (sys_rd == 64'h1800), "rd lane valid");
    chk(csr_wb_en && (csr_wb_addr == CSR_MSTATUS) && (csr_wb_wdata == 64'h1808),
        "w3: CSR commit sideband carries effective value");
    chk(csr_wdata == 64'h1808, "csr_wdata = rdata | src");
    chk(bypass_valid[3] && (bypass_preg[3] == 'd5) &&
        (bypass_data[3] == 64'h1800), "PRF w3 write visible on bypass");
    chk(ser_done && sys_wb_valid, "serial completion");
    @(posedge clk); #0.2;
    chk(!wb[3].valid && !ser_done, "w3: single-cycle completion");
    clear_op();

    // ===================================================================
    // 2) rd = x0：完成项保留，PRF 写抑制
    // ===================================================================
    sys_valid = 1'b1; sys_dst_is_x0 = 1'b1; sys_dst = '0; sys_rob = 8'd8;
    sys_csr_op = CSR_RW; sys_src = 64'h33; #0.2;
    chk(wb[3].valid, "x0: completion still valid");
    chk(!sys_rd_valid && !bypass_valid[3], "x0: no PRF write");
    chk(csr_wb_en && (csr_wb_wdata == 64'h33), "x0: CSR write sideband present");
    @(posedge clk); #0.2; clear_op();
    sys_dst_is_x0 = 1'b0;

    // ===================================================================
    // 3) P3 共享：同拍 ALU P3 有效时 w3 归 ex_sys
    // ===================================================================
    alu_valid[3] = 1'b1; alu_rob[3] = 8'hEE; alu_dst[3] = 'h1FF;
    alu_op[3] = ALU_ADD; alu_a[3] = 64'd1; alu_b[3] = 64'd2;
    sys_valid = 1'b1; sys_rob = 8'd9; sys_csr_op = CSR_RW; sys_src = 64'h44;
    sys_dst = 'd6; #0.2;
    chk(wb[3].rob_tag == 8'd9, "shared P3: sys wins w3 tag");
    chk(wb[3].data == 64'h1800, "shared P3: sys wins w3 data");
    chk(bypass_preg[3] == 'd6, "shared P3: PRF w3 follows sys");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 4) ebreak：w3 带出断点异常
    // ===================================================================
    sys_valid = 1'b1; sys_fu = FU_SYS; sys_ebreak = 1'b1;
    sys_rob = 8'd10; sys_pc = VA_W'(48'h8000_0200); #0.2;
    chk(wb[3].valid && wb[3].exception && (wb[3].exc_cause == EXC_BREAKPOINT),
        "ebreak: w3 exception");
    chk(wb[3].exc_tval == VA_W'(48'h8000_0200), "ebreak: mtval=pc");
    chk(ebreak_o && ser_done, "ebreak: flag + serial done");
    chk(!sys_rd_valid, "ebreak: no rd");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 5) mret：完成 + xret 脉冲，无 PRF 写
    // ===================================================================
    sys_valid = 1'b1; sys_fu = FU_SYS; sys_mret = 1'b1; sys_rob = 8'd11; #0.2;
    chk(wb[3].valid && wb[3].rob_tag == 8'd11, "mret: w3 completion");
    chk(xret_valid && !xret_sret, "mret: xret pulse");
    chk(!bypass_valid[3], "mret: no PRF write");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 6) 非 ROB head / flush / 复位：无完成项
    // ===================================================================
    sys_valid = 1'b1; sys_head = 1'b0; sys_rob = 8'd12; #0.2;
    chk(!wb[3].valid && !ser_done, "not head: no completion");
    chk(ser_req, "not head: ser_req held");
    sys_head = 1'b1; flush = 1'b1; #0.2;
    chk(!wb[3].valid && !ser_done, "flush: no completion");
    @(posedge clk); #0.1; flush = 1'b0; #0.1;
    chk(wb[3].valid, "flush released: completes");
    @(posedge clk); #0.2; clear_op();

    rst_n = 1'b0;
    sys_valid = 1'b1; sys_rob = 8'd13; #0.2;
    chk(!wb[3].valid && !ser_done, "reset: no completion");
    rst_n = 1'b1;
    @(negedge clk); #0.1;
    clear_op();

    // ===================================================================
    // 7) fcsr 写：I-143 之后进 CSR 提交侧带（旧 FPU 口保留但无对端）
    // ===================================================================
    sys_valid = 1'b1; sys_csr_addr = CSR_FCSR; sys_csr_op = CSR_RW;
    sys_src = 64'h2A; sys_rob = 8'd14; #0.2;
    chk(fcsr_we && fcsr_wb_en, "fcsr: FPU write strobes");
    chk(csr_wb_en, "fcsr: on CSR commit sideband (I-143)");
    chk(fcsr_wb_wdata == {56'd0, 3'd1, 5'h0A}, "fcsr: merged write data");
    @(posedge clk); #0.2; clear_op();

    $display("TB exec_top_sys: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_exec_top_sys");
    else             $display("FAILED tb_exec_top_sys");
    $finish;
  end

endmodule
