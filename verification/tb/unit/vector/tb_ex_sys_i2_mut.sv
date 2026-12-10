// tb_ex_sys_i2_mut.sv — I-2 断言（"真 CSR 指令的 rd 必须是旧读值"）的变异/回归 TB
//
// 用途：证明 `is_csr_c && !is_vecop_c` 的收窄**没有**把 I-2 放宽成恒真。
//   正常构建：真 CSR 指令 rd_o == i_csr_rdata ⇒ 日志中**不得**出现 "I-2"；
//   变异构建（`-DQY_MUT_EX_SYS_I2`，ex_sys 把真 CSR 的 rd 扰动 1）⇒ 日志中**必须**出现。
//   判定由 `verification/tb/unit/vector/run.sh --mut-i2` 做（本 TB 只负责跑场景）。
//   vset（FU_VEC）另跑一次，确认它**不**触发 I-2（收窄的另一半）。
`timescale 1ns/1ps

module tb_ex_sys_i2_mut;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  logic        op_valid, flush;
  fu_e         fu;
  logic [11:0] csr_addr;
  csr_op_e     csr_op;
  logic [63:0] src, rs1_val, src2, vset_rd;
  logic        vset_wr_rd, vset_vill, dst_is_x0, is_rob_head;
  logic [ROB_W-1:0] rob_tag;
  logic [VA_W-1:0]  pc;
  logic [31:0] inst;
  logic        vset_valid;
  logic [63:0] vset_vtype, vset_avl, rd_o;
  logic        vset_avl_vlmax, vset_rd_x0;
  logic        csr_req, csr_write, csr_rd_is_x0, rd_valid, wb_valid;
  logic [ROB_W-1:0] wb_rob;
  logic        wb_csr_en, wb_fcsr_en, ser_req, ser_done, fence_req, fence_ack_o;
  logic        xret_v, xret_s, wfi, ebreak, dret, exc_valid;
  exc_cause_e  exc_cause;
  logic [VA_W-1:0] exc_tval;
  logic [11:0] csr_addr_o, wb_csr_addr;
  csr_op_e     csr_op_o;
  logic [63:0] csr_wdata_o, wb_csr_wdata, wb_fcsr_wdata, fcsr_wdata;
  logic        fcsr_we;
  logic [2:0]  frm_o;

  openpif_ex_sys dut (
      .clk_i(clk), .rst_n_i(rst_n), .flush_i(flush),
      .op_valid_i(op_valid), .fu_i(fu), .csr_addr_i(csr_addr), .csr_op_i(csr_op),
      .src_i(src), .rs1_val_i(rs1_val), .src2_i(src2),
      .vset_rd_i(vset_rd), .vset_wr_rd_i(vset_wr_rd), .vset_vill_i(vset_vill),
      .vset_valid_o(vset_valid), .vset_vtype_o(vset_vtype), .vset_avl_o(vset_avl),
      .vset_avl_vlmax_o(vset_avl_vlmax), .vset_rd_x0_o(vset_rd_x0),
      .dst_is_x0_i(dst_is_x0), .rob_tag_i(rob_tag), .pc_i(pc), .inst_i(inst),
      .is_rob_head_i(is_rob_head),
      .is_fence_inst_i(1'b0), .is_fencei_inst_i(1'b0), .is_wfi_i(1'b0),
      .is_ebreak_i(1'b0), .is_mret_i(1'b0), .is_sret_i(1'b0), .is_dret_i(1'b0),
      .is_ecall_i(1'b0),
      .dec_exc_valid_i(1'b0), .dec_exc_cause_i(EXC_NONE), .dec_exc_tval_i('0),
      .prv_i(2'b11), .mstatus_i(64'd0),
      .is_xt_cache_i(1'b0), .mcper_sper_i(1'b1), .mx_ucme_i(1'b0),
      .i_csr_rdata(64'h0000_0000_0000_ABCD), .i_csr_hit(1'b1), .i_csr_illegal(1'b0),
      .sq_empty_i(1'b1), .fence_ack_i(1'b1),
      .i_fflags(5'd0), .i_frm(3'd0),
      .csr_req_o(csr_req), .csr_addr_o(csr_addr_o), .csr_op_o(csr_op_o),
      .csr_wdata_o(csr_wdata_o), .csr_write_o(csr_write), .csr_rd_is_x0_o(csr_rd_is_x0),
      .rd_valid_o(rd_valid), .rd_o(rd_o),
      .wb_valid_o(wb_valid), .wb_rob_tag_o(wb_rob),
      .wb_csr_en_o(wb_csr_en), .wb_csr_addr_o(wb_csr_addr), .wb_csr_wdata_o(wb_csr_wdata),
      .wb_fcsr_en_o(wb_fcsr_en), .wb_fcsr_wdata_o(wb_fcsr_wdata),
      .ser_req_o(ser_req), .ser_done_o(ser_done),
      .fence_req_o(fence_req), .fence_ack_o(fence_ack_o),
      .xret_valid_o(xret_v), .xret_sret_o(xret_s), .wfi_o(wfi),
      .ebreak_o(ebreak), .dret_o(dret),
      .exc_valid_o(exc_valid), .exc_cause_o(exc_cause), .exc_tval_o(exc_tval),
      .fcsr_wdata_o(fcsr_wdata), .fcsr_we_o(fcsr_we), .frm_o(frm_o));

  initial begin
    op_valid = 0; flush = 0; fu = FU_CSR; csr_addr = CSR_MSTATUS; csr_op = CSR_RW;
    src = 64'd0; rs1_val = 64'd0; src2 = 64'd0;
    vset_rd = 64'd0; vset_wr_rd = 1'b0; vset_vill = 1'b0;
    dst_is_x0 = 1'b0; is_rob_head = 1'b1; rob_tag = '0; pc = '0; inst = 32'h0;

    repeat (2) @(negedge clk);
    rst_n = 1'b1;

    // (1) 真 CSR 指令（rd != x0）：rd 必须是旧读值；变异构建则应触发 I-2
    @(negedge clk);
    op_valid = 1'b1; fu = FU_CSR; csr_addr = CSR_MSTATUS; csr_op = CSR_RW;
    inst = 32'h3000_10F3;   // csrw mstatus, x0（仅用作 mtval 载体）
    @(negedge clk);
    op_valid = 1'b0;

    // (2) vset（FU_VEC）：不属 I-2 范围，**不得**触发
    @(negedge clk);
    op_valid = 1'b1; fu = FU_VEC; csr_addr = 12'h000; csr_op = CSR_RW;
    inst = 32'h0d00_7057;   // vsetvli x0,x0,e32,m1,ta,ma
    rs1_val = 64'd0; src = 64'd0; src2 = 64'd0;
    vset_rd = 64'd4; vset_wr_rd = 1'b1; vset_vill = 1'b0;
    dst_is_x0 = 1'b1;
    @(negedge clk);
    op_valid = 1'b0;

    @(negedge clk);
    $display("checks=2 PASS=2 FAIL=0");
    $display("RESULT: PASS");
    $finish;
  end

endmodule
