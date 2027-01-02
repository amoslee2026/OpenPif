// =============================================================================
// tb_core_tee_pwr — core_top 级 SI-B5/B7 定向 TB（随 core_top 补丁一起交付）
//
// 目的（真核、无程序）：只验证 pad 层在 core_top 内的接线语义
//   1) 复位后默认：lpmd_b=11、zoneid=0、par_violation=0；
//   2) TEE 放行（mdbgen=1）：抽象 CSR 访问不被拒（无 err）；
//   3) TEE 拒绝（mdbgen=0、zdbgen=0）：同一抽象 CSR 访问当拍回
//      `dbg_reg_rsp_vld_o=1 && dbg_reg_err_o=1`；PB 注入回 `dbg_pb_err_o=1`；
//   4) 恢复放行后 PB 不报 err。
//
// 判据：`RESULT tb_core_tee_pwr PASS`。
// =============================================================================
`timescale 1ns/1ps

module tb_core_tee_pwr;
  import openpif_params_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  // core_top 输入 tie
  logic [63:0]        boot_pc  = 64'h0000_0000_8000_0000;
  logic [HART_ID_W-1:0] hartid = '0;
  logic [16:0]        irq_src  = '0;
  logic [63:0]        mtime    = '0;
  logic [BUS_ID_W-1:0] m_rid   = '0;
  logic [127:0]       m_rdata  = '0;
  logic [3:0]         m_rresp  = '0;
  logic               m_rlast  = 1'b0;
  logic               m_rvalid = 1'b0;
  logic               m_awready= 1'b0;
  logic               m_wready = 1'b0;
  logic [BUS_ID_W-1:0] m_bid   = '0;
  logic [1:0]         m_bresp  = '0;
  logic               m_bvalid = 1'b0;

  // SI-B5/B7 端口
  logic               l2cache_flush_req = 1'b0;
  logic               l2cache_init_disable = 1'b0;
  logic               mdbgen = 1'b1;
  logic [15:0]        zdbgen = 16'hFFFF;
  logic [1:0]         lpmd_b;
  logic               l2_busy, l2cache_flush_done;
  logic [3:0]         zoneid;
  logic [4:0]         par_violation;

  // 调试口
  logic               dbg_reg_vld  = 1'b0;
  logic               dbg_reg_wr   = 1'b0;
  logic               dbg_reg_is_csr = 1'b1;
  logic [15:0]        dbg_reg_addr = 16'h07B0;   // dcsr
  logic [63:0]        dbg_reg_wdata= '0;
  logic [1:0]         dbg_reg_size = 2'd2;
  logic               dbg_reg_rsp_vld, dbg_reg_err;
  logic [63:0]        dbg_reg_rdata;
  logic               dbg_pb_vld = 1'b0;
  logic [31:0]        dbg_pb_insn = 32'h0000_0013;  // nop
  logic               dbg_pb_err;

  openpif_core_top #(
      .BOOT_PC_DFLT (64'h0000_0000_8000_0000)
  ) u_dut (
      .clk_i (clk), .sys_clk_i (clk), .rst_n (rst_n),
      .boot_pc_i (boot_pc), .hartid_i (hartid),
      .lpmd_b_o (lpmd_b),
      .l2_busy_o (l2_busy),
      .l2cache_flush_req_i (l2cache_flush_req),
      .l2cache_flush_done_o (l2cache_flush_done),
      .l2cache_init_disable_i (l2cache_init_disable),
      .mdbgen_i (mdbgen), .zdbgen_i (zdbgen),
      .zoneid_o (zoneid), .par_violation_o (par_violation),
      .irq_src_i (irq_src), .mtime_i (mtime),
      .dbg_req_i (1'b0), .dbg_halt_i (1'b0),
      .dbg_halt_req_i (1'b0), .dbg_resume_req_i (1'b0),
      .dbg_resethaltreq_i (1'b0), .dbg_step_i (1'b0),
      .dbg_reg_vld_i (dbg_reg_vld), .dbg_reg_wr_i (dbg_reg_wr),
      .dbg_reg_is_csr_i (dbg_reg_is_csr), .dbg_reg_addr_i (dbg_reg_addr),
      .dbg_reg_wdata_i (dbg_reg_wdata), .dbg_reg_size_i (dbg_reg_size),
      .dbg_reg_rsp_vld_o (dbg_reg_rsp_vld), .dbg_reg_err_o (dbg_reg_err),
      .dbg_reg_rdata_o (dbg_reg_rdata),
      .dbg_pb_vld_i (dbg_pb_vld), .dbg_pb_insn_i (dbg_pb_insn),
      .dbg_pb_itr_i (1'b0),
      .dbg_pb_idx_o (), .dbg_pb_done_o (), .dbg_pb_err_o (dbg_pb_err),
      .dbg_halted_o (), .dbg_mode_o (), .dbg_halt_cause_o (),
      .dbg_dpc_o (), .dbg_dcsr_prv_o (), .dbg_dcsr_step_o (),
      .m_arid (), .m_araddr (), .m_arlen (), .m_arsize (), .m_arburst (),
      .m_arlock (), .m_arcache (), .m_arprot (), .m_ardomain (), .m_arsnoop (),
      .m_arvalid (), .m_arready (1'b0),
      .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp),
      .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (),
      .m_awid (), .m_awaddr (), .m_awlen (), .m_awsize (), .m_awburst (),
      .m_awlock (), .m_awcache (), .m_awprot (), .m_awbar (), .m_awdomain (),
      .m_awsnoop (), .m_awvalid (), .m_awready (m_awready),
      .m_wdata (), .m_wstrb (), .m_wlast (), .m_wvalid (), .m_wready (m_wready),
      .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid), .m_bready (),
      .retire_valid_o (), .retire_pc_o (), .retire_inst_o (), .retire_rd_o (),
      .retire_wdata_o (), .retire_priv_o (), .instret_o (), .mcause_o (),
      .halted_o (), .o_pmu_evt_pulse ()
  );

  int pass = 0, fail = 0;
  task automatic chk(input string what, input logic cond);
    if (cond) begin pass++; $display("PASS: %s", what); end
    else begin fail++; $display("FAIL: %s (t=%0t)", what, $time); end
  endtask

  initial begin
    repeat (4) @(posedge clk);
    rst_n <= 1'b1;
    repeat (3) @(posedge clk);
    #1;

    // 1) 复位后默认
    chk("default lpmd_b == 11", lpmd_b === 2'b11);
    chk("default zoneid == 0", zoneid === 4'd0);
    chk("default par_violation == 0", par_violation === 5'd0);
    chk("default init_disable fanout is pad value (0)", l2cache_init_disable === 1'b0);

    // 2) mdbgen=1：抽象 CSR 访问不被拒（核未 halt，不产生 response）
    mdbgen = 1'b1; zdbgen = 16'hFFFF;
    @(negedge clk);
    dbg_reg_vld = 1'b1;
    @(negedge clk);
    chk("allow: no deny err", dbg_reg_err === 1'b0);
    chk("allow: no spurious rsp", dbg_reg_rsp_vld === 1'b0);
    dbg_reg_vld = 1'b0;
    @(negedge clk);

    // 3) mdbgen=0、zdbgen=0：抽象 CSR 访问被拒（当拍 err + rsp）
    mdbgen = 1'b0; zdbgen = 16'h0000;
    @(negedge clk);
    dbg_reg_vld = 1'b1;
    #1;
    chk("deny: dbg_reg_err asserted", dbg_reg_err === 1'b1);
    chk("deny: dbg_reg_rsp_vld asserted", dbg_reg_rsp_vld === 1'b1);
    @(negedge clk);
    dbg_reg_vld = 1'b0;

    // PB 注入同样被拒
    dbg_pb_vld = 1'b1;
    #1;
    chk("deny: dbg_pb_err asserted", dbg_pb_err === 1'b1);
    @(negedge clk);
    dbg_pb_vld = 1'b0;

    // 4) 恢复放行：PB 不报 err
    mdbgen = 1'b1; zdbgen = 16'hFFFF;
    @(negedge clk);
    dbg_pb_vld = 1'b1;
    #1;
    chk("allow: dbg_pb_err deasserted", dbg_pb_err === 1'b0);
    @(negedge clk);
    dbg_pb_vld = 1'b0;

    repeat (2) @(posedge clk);
    $display("TB core_tee_pwr: PASS %0d, FAIL %0d", pass, fail);
    $display("RESULT tb_core_tee_pwr %s (pass=%0d fail=%0d)",
             (fail == 0) ? "PASS" : "FAIL", pass, fail);
    $finish;
  end

endmodule
