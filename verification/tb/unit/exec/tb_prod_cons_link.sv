// tb_prod_cons_link.sv — 生产者 → 间接跳转/返回 的"源不陈旧"定向回归（I-55）
//
// 为什么需要它
//   I-55 的现象是 `ret`（jalr x0, 0(ra)）算出的目标等于**上一代** ra 的值。整核
//   回归只能从 ISS 对拍看到一个错目标，定位要翻几千拍波形；本 TB 把
//   `issue_top`（IQ + 唤醒）与 `exec_top`（PRF + 分支单元）接成一个最小后端，
//   直接测"生产者写回 → 消费者发射 → 读到的操作数 → 目标"这条链：
//
//     生产者的写回拍（E1，写 PRF + 发唤醒）
//       消费者必须在**严格晚一拍**才允许发射（IQ ready 是寄存位），
//       且发射拍读到的 PRF 值必须等于生产者写的值。
//
//   覆盖（每种生产者 × 0/1/2 拍 gap）：
//     P-ALU  `addi ra, x0, LINK`      → w0（ALU）
//     P-BR   `jal ra, +4`             → w3（链接值 = pc + 4）
//     P-CSR  `csrr ra, mcycle`        → w3（ex_sys，rd != x0）
//   每个用例后接 `jalr x0, 0(ra)`（ret），检查 br_target == LINK、taken=1、且
//   发射拍**晚于**写回拍。
//   另加 U 用例：写回拍同时有一次"比生产者年轻"的 flush 广播——比 flush 点老的
//   生产者写回必须照常唤醒（I-26 的死锁类），消费者仍要读到正确链接值。
//
// 机检（不依赖本 TB 的检查语句）
//   `openpif_exec_top` 内部实例化的 `openpif_prf_shadow` 会独立报出任何
//   "读到比最近一次真实写更老的值 / 同拍跨 uop 读写同 preg"。本 TB 的 PASS 要求
//   影子检查器不报错 + 目标值正确 + gap >= 1。
//
// 用法: bash verification/tb/unit/exec/run.sh tb_prod_cons_link
`timescale 1ns/1ps
module tb_prod_cons_link;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_issue_pkg::*;
  import openpif_csr_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0, fail_cnt = 0;
  task automatic chk(input bit cond, input string msg);
    pass_cnt++;
    if (!cond) begin fail_cnt++; $display("FAIL %s", msg); end
    else $display("  ok  %s", msg);
  endtask

  // =========================================================================
  // issue_top
  // =========================================================================
  logic [5:0]             disp_valid;
  uop_t [5:0]             disp_uop;
  logic [3:0][6:0]        iq_free;
  logic [6:0]             mem_free;
  logic [7:0]             wb_valid;
  logic [7:0][8:0]        wb_tag;
  logic [7:0]             issue_valid, issue_ready;
  logic [7:0][7:0]        issue_tag;
  uop_t [7:0]             issue_uop;
  logic                   flush_valid;
  logic [7:0]             flush_tag;
  logic                   redirect_valid;
  logic [2:0]             issue_empty;
  logic                   iq_empty_o, lduse_o;

  openpif_issue_top u_issue_top (
      .clk_i (clk), .rst_n (rst_n),
      .disp_valid_i (disp_valid), .disp_uop_i (disp_uop),
      .free_o (iq_free), .mem_free_o (mem_free),
      .wb_valid_i (wb_valid), .wb_tag_i (wb_tag),
      .e2_wb_valid_i (2'd0), .e2_wb_tag_i ('0),
      .issue_valid_o (issue_valid), .issue_ready_i (issue_ready),
      .issue_tag_o (issue_tag), .issue_uop_o (issue_uop),
      .flush_valid_i (flush_valid), .flush_tag_i (flush_tag),
      .redirect_valid_i (redirect_valid),
      .issue_empty_o (issue_empty),
      .o_iq_empty_o (iq_empty_o), .o_evt_lduse_o (lduse_o)
  );

  // =========================================================================
  // exec_top + PRF（+ SIM 影子阵列）
  // =========================================================================
  logic [3:0]             alu_valid;
  alu_op_e [3:0]          alu_op;
  logic [3:0][63:0]       alu_a, alu_b;
  logic [3:0][VA_W-1:0]   alu_pc;
  logic [3:0][PREG_W-1:0] alu_dst;
  logic [3:0][ROB_W-1:0]  alu_rob;

  logic [1:0]             br_valid;
  br_op_e [1:0]           br_op;
  logic [1:0][63:0]       br_a, br_b;
  logic [1:0][VA_W-1:0]   br_pc;
  logic [1:0][63:0]       br_imm;
  logic [1:0]             br_pred_taken;
  logic [1:0][VA_W-1:0]   br_pred_target;
  logic [1:0][BR_ID_W-1:0] br_id;
  logic [1:0][ROB_W-1:0]  br_rob;
  logic [1:0][PREG_W-1:0] br_dst;
  logic [1:0][2:0]        br_len;

  logic [1:0]             agu_valid;
  logic [1:0][63:0]       agu_base, agu_offset;
  mem_size_e [1:0]        agu_size;
  logic [1:0]             agu_is_store;

  logic                   sys_valid;
  logic [11:0]            sys_csr_addr;
  csr_op_e                sys_csr_op;
  logic [63:0]            sys_src;
  logic [PREG_W-1:0]      sys_dst;
  logic [ROB_W-1:0]       sys_rob;
  logic [63:0]            csr_rdata;

  logic [PRF_RD_GROUPS-1:0]                rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0] rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]     rd_data;
  logic [PRF_FP_RD_PORTS-1:0]              fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0] fp_rd_addr;
  logic [PRF_FP_RD_PORTS-1:0][63:0]        fp_rd_data;
  logic [PRF_FP_WR_PORTS-1:0]              fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0] fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]        fp_wr_data;

  wb_pkt_t [3:0]          exec_wb;
  logic [1:0]             br_taken, br_misp;
  logic [1:0][VA_W-1:0]   br_target;
  logic [1:0][BR_ID_W-1:0] br_id_o;
  logic [1:0][ROB_W-1:0]  br_rob_o;
  logic [1:0]             br_exc_valid;
  exc_cause_e [1:0]       br_exc_cause;
  logic [1:0][VA_W-1:0]   br_exc_tval;
  logic                   redirect_o;
  logic [VA_W-1:0]        redirect_pc_o;
  logic [ROB_W-1:0]       redirect_rob_o;
  logic [1:0]             agu_addr_valid;
  logic [1:0][VA_W-1:0]   agu_vaddr;
  logic [1:0]             agu_cross4k, agu_misaligned, agu_is_store_o;
  logic [1:0]             agu_canon_fault;          // I-206 数据侧（本 TB 恒 0）
  logic [1:0][63-VA_W:0]  agu_vaddr_hi;
  logic                   sys_rd_valid, sys_wb_valid, exec_ser_done;
  logic [63:0]            sys_rd;
  logic [ROB_W-1:0]       sys_wb_rob;
  logic [PRF_INT_WR_PORTS-1:0]             bp_valid;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0] bp_preg;
  logic [PRF_INT_WR_PORTS-1:0][63:0]       bp_data;
  logic [PRF_FP_WR_PORTS-1:0]              fbp_valid;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0] fbp_preg;
  logic [PRF_FP_WR_PORTS-1:0][63:0]        fbp_data;

  wb_pkt_t mdu_wb, lsu_wb;

  openpif_exec_top u_exec_top (
      .clk_i (clk), .rst_n_i (rst_n),
      .alu_valid_i (alu_valid), .alu_op_i (alu_op), .alu_a_i (alu_a),
      .alu_b_i (alu_b), .alu_pc_i (alu_pc), .alu_dst_i (alu_dst),
      .alu_rob_i (alu_rob),
      .br_valid_i (br_valid), .br_op_i (br_op), .br_a_i (br_a), .br_b_i (br_b),
      .br_pc_i (br_pc), .br_imm_i (br_imm),
      .br_pred_taken_i (br_pred_taken), .br_pred_target_i (br_pred_target),
      .br_id_i (br_id), .br_rob_i (br_rob), .br_dst_i (br_dst),
      .br_len_i (br_len),
      .agu_valid_i (agu_valid), .agu_base_i (agu_base),
      .agu_offset_i (agu_offset), .canon_en_i (1'b1),
      .agu_size_i (agu_size),
      .agu_is_store_i (agu_is_store),
      .sys_valid_i (sys_valid), .sys_fu_i (issue_uop[3].fu),
      .sys_csr_addr_i (sys_csr_addr), .sys_csr_op_i (sys_csr_op),
      .sys_src_i (sys_src), .sys_dst_i (sys_dst),
      .sys_dst_is_x0_i (sys_dst == '0), .sys_rob_i (sys_rob),
      .sys_pc_i (issue_uop[3].pc), .sys_inst_i (issue_uop[3].inst),
      .sys_is_rob_head_i (1'b1),
      .sys_is_fence_i (1'b0), .sys_is_fencei_i (1'b0), .sys_is_wfi_i (1'b0),
      .sys_is_ebreak_i (1'b0), .sys_is_mret_i (1'b0), .sys_is_sret_i (1'b0),
      .sys_is_dret_i (1'b0),
      .sys_dec_exc_valid_i (1'b0), .sys_dec_exc_cause_i (EXC_NONE),
      .sys_dec_exc_tval_i ('0),
      .sys_prv_i (2'd3), .sys_mstatus_i ('0),
      .sys_is_xt_cache_i (1'b0), .mcper_sper_i (1'b1), .mx_ucme_i (1'b0),
      .csr_rdata_i (csr_rdata), .csr_hit_i (1'b1), .csr_illegal_i (1'b0),
      .sq_empty_i (1'b1), .fence_ack_i (1'b1),
      .fflags_i (5'd0), .frm_i (3'd0),
      .csr_req_o (), .csr_addr_o (), .csr_op_o (), .csr_wdata_o (),
      .csr_write_o (), .csr_rd_is_x0_o (), .csr_wb_en_o (), .csr_wb_addr_o (),
      .csr_wb_wdata_o (), .fcsr_wb_en_o (), .fcsr_wb_wdata_o (),
      .fcsr_we_o (), .fcsr_wdata_o (), .frm_o (),
      .sys_rd_valid_o (sys_rd_valid), .sys_rd_o (sys_rd),
      .sys_wb_valid_o (sys_wb_valid), .sys_wb_rob_o (sys_wb_rob),
      .ser_req_o (), .ser_done_o (exec_ser_done), .fence_req_o (), .fence_ack_o (),
      .xret_valid_o (), .xret_sret_o (), .wfi_o (), .ebreak_o (), .dret_o (),
      .sys_exc_valid_o (), .sys_exc_cause_o (), .sys_exc_tval_o (),
      .flush_i (flush_valid), .flush_tag_i (flush_tag),
      .mdu_wb_valid_i (1'b0), .mdu_wb_i (mdu_wb),
      .lsu_wb_valid_i (1'b0), .lsu_wb_i (lsu_wb),
      .lsu_e2_wb_valid_i (2'd0), .lsu_e2_wb_preg_i ('0), .lsu_e2_wb_data_i ('0),
      .rd_en_i (rd_en), .rd_addr_i (rd_addr), .rd_data_o (rd_data),
      .fp_rd_en_i (fp_rd_en), .fp_rd_addr_i (fp_rd_addr),
      .fp_rd_data_o (fp_rd_data),
      .fp_wr_en_i (fp_wr_en), .fp_wr_addr_i (fp_wr_addr),
      .fp_wr_data_i (fp_wr_data), .fp_wr_tag_i ('0),
      .wb_o (exec_wb),
      .br_taken_o (br_taken), .br_target_o (br_target), .br_misp_o (br_misp),
      .br_id_o (br_id_o), .br_rob_o (br_rob_o),
      .br_exc_valid_o (br_exc_valid), .br_exc_cause_o (br_exc_cause),
      .br_exc_tval_o (br_exc_tval),
      .redirect_valid_o (redirect_o), .redirect_pc_o (redirect_pc_o),
      .redirect_br_id_o (), .redirect_rob_o (redirect_rob_o),
      .agu_addr_valid_o (agu_addr_valid), .agu_vaddr_o (agu_vaddr),
      .agu_canon_fault_o (agu_canon_fault), .agu_vaddr_hi_o (agu_vaddr_hi),
      .agu_cross4k_o (agu_cross4k), .agu_misaligned_o (agu_misaligned),
      .agu_is_store_o (agu_is_store_o),
      .bypass_valid_o (bp_valid), .bypass_preg_o (bp_preg),
      .bypass_data_o (bp_data),
      .fp_bypass_valid_o (fbp_valid), .fp_bypass_preg_o (fbp_preg),
      .fp_bypass_data_o (fbp_data)
  );

  // =========================================================================
  // I2 → E1 接线（与 core_top 同一份映射，去掉与本用例无关的口）
  // =========================================================================
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      alu_valid[p] = issue_valid[p] && (issue_uop[p].fu == FU_ALU);
      alu_op[p]    = alu_op_e'(issue_uop[p].alu_op);
      alu_a[p]     = rd_data[p][0];
      alu_b[p]     = issue_uop[p].alu_b_sel ? issue_uop[p].imm : rd_data[p][1];
      alu_pc[p]    = issue_uop[p].pc;
      alu_dst[p]   = issue_uop[p].dst_preg[0];
      alu_rob[p]   = issue_uop[p].rob_tag;
    end
    br_valid[0]  = issue_valid[3] && (issue_uop[3].fu == FU_BR);
    br_valid[1]  = 1'b0;
    br_op[0]     = br_op_e'(issue_uop[3].br_op);
    br_op[1]     = BR_NONE;
    br_a[0]      = rd_data[3][0];
    br_b[0]      = rd_data[3][1];
    br_a[1]      = '0;
    br_b[1]      = '0;
    br_pc[0]     = issue_uop[3].pc;
    br_pc[1]     = '0;
    br_imm[0]    = issue_uop[3].imm;
    br_imm[1]    = '0;
    br_pred_taken[0]  = issue_uop[3].pred_taken;
    br_pred_target[0] = issue_uop[3].pred_target;
    br_pred_taken[1]  = 1'b0;
    br_pred_target[1] = '0;
    br_id[0]     = issue_uop[3].br_id;
    br_id[1]     = '0;
    br_rob[0]    = issue_uop[3].rob_tag;
    br_rob[1]    = '0;
    br_dst[0]    = issue_uop[3].dst_preg[0];
    br_dst[1]    = '0;
    br_len[0]    = (issue_uop[3].inst[1:0] != 2'b11) ? 3'd2 : 3'd4;
    br_len[1]    = 3'd4;

    for (int m = 0; m < 2; m++) begin
      agu_valid[m]  = issue_valid[6+m];
      agu_base[m]   = rd_data[5+m][0];
      agu_offset[m] = issue_uop[6+m].imm;
      agu_size[m]   = issue_uop[6+m].mem_size;
      agu_is_store[m] = issue_uop[6+m].is_store;
    end

    sys_valid    = issue_valid[3] &&
                   ((issue_uop[3].fu == FU_CSR) || (issue_uop[3].fu == FU_SYS));
    sys_csr_addr = issue_uop[3].csr_addr;
    sys_csr_op   = issue_uop[3].csr_op;
    sys_src      = rd_data[3][0];
    sys_dst      = issue_uop[3].dst_preg[0];
    sys_rob      = issue_uop[3].rob_tag;

    rd_en   = '0;
    rd_addr = '0;
    for (int g = 0; g < 5; g++) begin
      rd_en[g]      = issue_valid[g];
      rd_addr[g][0] = issue_uop[g].src_preg[0];
      rd_addr[g][1] = issue_uop[g].src_preg[1];
    end
    rd_en[5]      = issue_valid[6];
    rd_addr[5][0] = issue_uop[6].src_preg[0];
    rd_addr[5][1] = issue_uop[6].src_preg[1];
    rd_en[6]      = issue_valid[7];
    rd_addr[6][0] = issue_uop[7].src_preg[0];
    rd_addr[6][1] = issue_uop[7].src_preg[1];
    fp_rd_en      = '0;
    fp_rd_addr    = '0;
    fp_wr_en      = '0;
    fp_wr_addr    = '0;
    fp_wr_data    = '0;
    mdu_wb        = '0;
    lsu_wb        = '0;
    issue_ready   = 8'hFF;      // 执行口本拍总能收（单拍 E1）

    // 唤醒 = 真正写 PRF 的写回（与 core_top 的 wb_arb 同口径；本 TB 无同 preg
    // 去重、无外部写口）：w0..w3 = ALU/BR/SYS，取 dst_preg != 0。
    wb_valid = '0;
    wb_tag   = '0;
    for (int k = 0; k < 4; k++) begin
      wb_valid[k] = exec_wb[k].valid && (exec_wb[k].dst_preg != '0);
      wb_tag[k]   = exec_wb[k].dst_preg;
    end
  end

  // =========================================================================
  // uop 构造
  // =========================================================================
  function automatic uop_t mk_alu(input logic [8:0] dst, input logic [63:0] immv,
                                  input logic [7:0] tag, input logic [2:0] rdy);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_ALU;
    u.alu_op     = 6'd0;          // ALU_ADD
    u.alu_b_sel  = 1'b1;          // B 口取 imm
    u.imm        = immv;
    u.dst_preg[0]= dst;
    u.rob_tag    = tag;
    u.src_preg[0]= '0;
    u.src_ready  = rdy;
    u.pc         = 39'h8000_1000;
    u.inst       = 32'h0000_0013;
    return u;
  endfunction

  function automatic uop_t mk_jal(input logic [8:0] dst, input logic [63:0] immv,
                                  input logic [7:0] tag, input logic [2:0] rdy,
                                  input logic [VA_W-1:0] pc);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_BR;
    u.br_op      = 4'd7;          // BR_JAL
    u.imm        = immv;
    u.dst_preg[0]= dst;
    u.rob_tag    = tag;
    u.src_ready  = rdy;
    u.pc         = pc;
    u.inst       = 32'h0000_006f; // jal x0, 0（4 B）
    return u;
  endfunction

  function automatic uop_t mk_csr(input logic [8:0] dst, input logic [7:0] tag,
                                  input logic [2:0] rdy);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_CSR;
    u.csr_addr   = 12'hC00;       // mcycle（只读式 csrrs rd, csr, x0）
    u.csr_op     = CSR_RS;
    u.dst_preg[0]= dst;
    u.rob_tag    = tag;
    u.src_ready  = rdy;
    u.pc         = 39'h8000_1000;
    u.inst       = 32'hc000_20f3;
    return u;
  endfunction

  function automatic uop_t mk_jalr(input logic [8:0] rs1p, input logic [7:0] tag,
                                   input logic [2:0] rdy, input logic [VA_W-1:0] pc);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_BR;
    u.br_op      = 4'd8;          // BR_JALR
    u.imm        = '0;
    u.dst_preg[0]= '0;            // jalr x0, 0(ra)
    u.rob_tag    = tag;
    u.src_preg[0]= rs1p;
    u.src_ready  = rdy;
    u.pc         = pc;
    u.inst       = 32'h0000_8067; // ret
    return u;
  endfunction

  // =========================================================================
  // 观察
  // =========================================================================
  int unsigned cyc;
  always_ff @(posedge clk) cyc <= rst_n ? cyc + 1 : 0;

  localparam logic [8:0] RA_P  = 9'd40;    // 被测"链接寄存器"的物理号
  localparam logic [63:0] LINK = 64'h8000_1234_5678_9abc;

  bit             prod_seen, br_seen;
  int unsigned    prod_cyc, br_cyc;
  logic [63:0]    br_target_seen;
  bit             br_taken_seen;
  logic [63:0]    prod_data_seen;

  task automatic obs_clear();
    prod_seen = 1'b0; br_seen = 1'b0; prod_cyc = 0; br_cyc = 0;
    br_target_seen = '0; br_taken_seen = 1'b0; prod_data_seen = '0;
  endtask

  always_ff @(posedge clk) begin
    if (rst_n) begin
      // 生产者写回（w0..w3 任一写 RA_P）
      for (int k = 0; k < 4; k++) begin
        if (exec_wb[k].valid && (exec_wb[k].dst_preg == RA_P)) begin
          prod_seen      <= 1'b1;
          prod_cyc       <= cyc;
          prod_data_seen <= exec_wb[k].data;
        end
      end
      // 被观测的间接跳转在 E1（issue_valid[3] = 本拍 P3 被接受）
      if (br_valid[0] && issue_valid[3]) begin
        br_seen        <= 1'b1;
        br_cyc         <= cyc;
        br_target_seen <= br_target[0];
        br_taken_seen  <= br_taken[0];
      end
    end
  end

  // =========================================================================
  // 驱动
  // =========================================================================
  task automatic do_reset();
    rst_n = 1'b0;
    disp_valid = '0; disp_uop = '0;
    flush_valid = 1'b0; flush_tag = '0; redirect_valid = 1'b0;
    csr_rdata = 64'hDEAD_0000_0000_1000;
    obs_clear();
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
  endtask

  // 生产者在 lane0 派发；消费者在 lane1 派发。
  //   d = -1：同拍派发，消费者 src_ready=0 → 走 IQ 唤醒路径（生产者在下一拍 E1 写回）
  //   d =  0：消费者在生产者写回那一拍派发，src_ready=1（rename 把同拍写回折进
  //           ready 的情形）
  //   d =  1/2：更晚派发，src_ready=1（写回已在 rename 的 ready 位图里）
  task automatic run_case(input int kind, input int d, input bit with_flush,
                          input string nm);
    logic [7:0]       tag_p, tag_c;
    logic [2:0]       cons_rdy;
    logic [VA_W-1:0]  exp;
    uop_t             prod_u, cons_u;
    tag_p = 8'd20;
    tag_c = 8'd24;
    cons_rdy = (d < 0) ? 3'b110 : 3'b111;
    case (kind)
      0: begin prod_u = mk_alu(RA_P, LINK, tag_p, 3'b111);
               exp = LINK[VA_W-1:0]; end
      1: begin prod_u = mk_jal(RA_P, 64'd8, tag_p, 3'b111, 39'h8000_2000);
               exp = 39'h8000_2004; end
      default: begin prod_u = mk_csr(RA_P, tag_p, 3'b111);
               exp = csr_rdata[VA_W-1:0]; end
    endcase
    cons_u = mk_jalr(RA_P, tag_c, cons_rdy, 39'h8000_3000);
    obs_clear();

    // 生产者派发 1 拍；d<0 时消费者同拍派发
    @(negedge clk);
    disp_uop[0]   = prod_u;
    disp_valid[0] = 1'b1;
    if (d < 0) begin
      disp_uop[1]   = cons_u;
      disp_valid[1] = 1'b1;
    end
    @(negedge clk);
    disp_valid = '0;
    disp_uop   = '0;
    // 本拍 = 生产者的 E1（写 PRF + 唤醒）；flush 用例在这里打一拍
    if (with_flush) begin
      flush_valid = 1'b1;
      flush_tag   = 8'd60;          // 比生产者（tag 20）年轻 → 写回必须保留
    end
    if (d >= 0) begin
      repeat (d) @(negedge clk);
      disp_uop[1]   = cons_u;
      disp_valid[1] = 1'b1;
      @(negedge clk);
      disp_valid = '0;
      disp_uop   = '0;
    end
    if (with_flush) begin
      @(negedge clk);
      flush_valid = 1'b0;
      flush_tag   = '0;
    end
    repeat (10) @(negedge clk);

    $display("  [%s] kind=%0d d=%0d rdy=%b flush=%0b -> prod_cyc=%0d br_cyc=%0d target=%h exp=%h",
             nm, kind, d, cons_rdy, with_flush, prod_cyc, br_cyc, br_target_seen, exp);
    chk(prod_seen, {nm, ": producer writeback observed"});
    chk(prod_data_seen[VA_W-1:0] == exp, {nm, ": producer wrote the expected value"});
    chk(br_seen, {nm, ": consumer (jalr) issued"});
    chk(br_taken_seen, {nm, ": jalr taken"});
    chk(br_target_seen == exp, {nm, ": jalr target == producer value (not stale)"});
    chk(br_cyc > prod_cyc, {nm, ": consumer issued strictly after the producer's write cycle"});
    @(negedge clk);
  endtask

  // =========================================================================
  // 用例
  // =========================================================================
  initial begin
    do_reset();

    // ---- 生产者 × 消费者派发时机 ----
    //  d = -1：同拍派发（IQ 唤醒路径）  d = 0/1/2：写回拍/其后 1/2 拍派发
    run_case(0, -1, 1'b0, "ALU wake");
    run_case(0,  0, 1'b0, "ALU gap0");
    run_case(0,  1, 1'b0, "ALU gap1");
    run_case(0,  2, 1'b0, "ALU gap2");

    run_case(1, -1, 1'b0, "BR  wake");
    run_case(1,  0, 1'b0, "BR  gap0");
    run_case(1,  1, 1'b0, "BR  gap1");

    run_case(2, -1, 1'b0, "CSR wake");
    run_case(2,  0, 1'b0, "CSR gap0");
    run_case(2,  1, 1'b0, "CSR gap1");

    // ---- 写回拍同时有一次"比生产者年轻"的 flush 广播 ----
    // 比 flush 点老的生产者写回必须照常写入 PRF + 广播唤醒（I-26 死锁类）。
    // 注：CSR/SYS 是串行项，`ex_sys` 在 flush 拍**故意不完成**（fire_c 门控），
    // 故流水类生产者（ALU / BR 链接）才适用这一用例。
    run_case(0, -1, 1'b1, "ALU flush");
    run_case(1, -1, 1'b1, "BR  flush");

    $display("TB prod_cons_link: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_prod_cons_link failed");
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "tb_prod_cons_link timeout");
  end
endmodule
