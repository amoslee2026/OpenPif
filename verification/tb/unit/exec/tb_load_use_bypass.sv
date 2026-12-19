// tb_load_use_bypass.sv — load-use 同拍前递 / 同拍唤醒定向回归（exec I-7 + issue EARLY_WAKE）
//
// 为什么需要它
//   LSU 的整数结果经 core_top 的 8 深 FIFO 出现在 `lsu_wb_pkt`（w5）那一拍，PRF
//   写与 IQ 唤醒都发生在这一拍。寄存的 ready 位要到该拍时钟沿才置位 ⇒ 消费者最早
//   下一拍发射（旧时序 = 2 拍：写回拍 → 下一拍发射）。本波让消费者的**源写回拍**
//   即可发射（IQ 同拍唤醒），操作数由 exec_top 的 w5 写总线前递（I-7）⇒ 1 拍。
//
//   本 TB 把 `issue_top`（IQ+唤醒）与 `exec_top`（PRF+前递）接成最小后端，并**并行
//   例化两份**（`LD_USE_BYPASS=1` / `0`），同一份激励下直接比较发射拍，证明：
//     * MEM 分区（load/store 消费者，w5 前递可用）：写回拍即发射，操作数 == 写总线数据；
//     * ALU/MD 分区（整数消费者）：**也**在写回拍发射——w5 前递覆盖全部 int 读组，
//       消费者读到的就是本拍要写的值（ALU 组合，同拍出结果）；
//     * BR 分区（含 CSR/SYS）：**不**同拍唤醒 —— 分支在发射拍解析并直接产生 flush，
//       同拍唤醒会与 `flush → wb 屏蔽 → 唤醒 → 选择` 形成组合环（见 openpif_iq.sv
//       u_br 处注释），故 EARLY_WAKE 恒 0；分支消费者回到"写回下一拍发射"；
//     * 前递关闭（harness 参数 0）：回到旧时序（下一拍发射），数据仍正确；
//     * L1 miss / ECC 不可纠正（LSU 按 miss → LQ replay，无写回）时两边都不发射；
//     * LSU 完成项的 `valid=0`（无效包）、`dst_preg=0`（纯 store 完成）不唤醒；
//     * 写回拍有比消费者更年轻的 flush：不当拍发射，消费者被清出 IQ；
//       比 flush 点老的消费者：flush 拍不发，下一拍照常发射且数据正确；
//     * 写回拍执行口反压（issue_ready=0）：不丢唤醒，下一拍照常发射且数据正确；
//     * 地址链 load→load（MEM 分区，AGU base 前递）。
//
//   机检：`openpif_exec_top` 内的 `openpif_prf_shadow` 独立校验"前递值 == w5 写值"
//   与"未前递的读不陈旧"；任何 $error 都会让 Verilator 以非 0 退出。
//
//   另有一组**同拍唤醒契约谓词**用例（`wake_exempt`，与 core_top 的
//   `w5_wake_exempt` 同式，过程式实现、不额外例化模块以免 elaborate 变慢）：
//     * w5 活写 + 非 flush ⇒ 合法（集成路径上装配为恰好 1 次）；
//     * w5 命中但 flush 拍 / w0..w4 命中 / w5 本拍不写 ⇒ 一律违规；
//     * 前递关闭（bp=0）时同一命中必须判违规（旧严格口径）。
//
// 用法: bash verification/tb/unit/exec/run.sh tb_load_use_bypass
`timescale 1ns/1ps

// ===========================================================================
// 被测后端：issue_top + exec_top（端口与 core_top 的同名映射一致）
// ===========================================================================
module lu_harness #(
    parameter bit LD_USE_BYPASS = 1'b1
) (
    input  logic                            clk,
    input  logic                            rst_n,
    input  logic [5:0]                      disp_valid,
    input  openpif_types_pkg::uop_t [5:0]   disp_uop,
    input  logic                            flush_valid,
    input  logic [7:0]                      flush_tag,
    input  logic                            lsu_wb_valid,
    input  openpif_types_pkg::wb_pkt_t      lsu_wb,
    // E2 提前写回（load-use 3→2）：LSU 在 M1 拍的前递源（比 w5 早一拍，不写 PRF）
    input  logic [1:0]                      lsu_e2_valid,
    input  logic [1:0][7:0]                 lsu_e2_tag,
    input  logic [1:0][8:0]                 lsu_e2_preg,
    input  logic [1:0][63:0]                lsu_e2_data,
    input  logic [7:0]                      issue_ready,
    output logic [7:0]                      issue_valid,
    output openpif_types_pkg::uop_t [7:0]   issue_uop,
    output logic [7:0]                      wb_valid,
    output logic [7:0][8:0]                 wb_tag,
    output openpif_types_pkg::wb_pkt_t      wb0,
    output logic [63:0]                     rd_g0s0,
    output logic [63:0]                     rd_g0s1,
    output logic                            agu_valid0,
    output logic [63:0]                     agu_base0,
    output logic [6:0]                      alu_free,
    output logic [6:0]                      mem_free_o
);
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_issue_pkg::*;

  // E2 提前写回的门控（与 core_top 同口径：flush 拍不广播比 flush 点年轻的项）
  logic [1:0]           e2_ok;
  always_comb begin
    for (int k = 0; k < 2; k++)
      e2_ok[k] = lsu_e2_valid[k] &&
                 !(flush_valid && rob_younger(lsu_e2_tag[k], flush_tag));
  end

  logic [3:0][6:0]      iq_free;
  logic [6:0]           mem_free;
  logic [7:0][7:0]      issue_tag;
  logic [2:0]           issue_empty;
  logic                 iq_empty_o, lduse_o;

  openpif_issue_top #(.LD_USE_BYPASS(LD_USE_BYPASS)) u_issue_top (
      .clk_i (clk), .rst_n (rst_n),
      .disp_valid_i (disp_valid), .disp_uop_i (disp_uop),
      .free_o (iq_free), .mem_free_o (mem_free),
      .wb_valid_i (wb_valid), .wb_tag_i (wb_tag),
      .e2_wb_valid_i (e2_ok), .e2_wb_tag_i (lsu_e2_preg),
      .issue_valid_o (issue_valid), .issue_ready_i (issue_ready),
      .issue_tag_o (issue_tag), .issue_uop_o (issue_uop),
      .flush_valid_i (flush_valid), .flush_tag_i (flush_tag),
      .redirect_valid_i (1'b0),
      .issue_empty_o (issue_empty),
      .o_iq_empty_o (iq_empty_o), .o_evt_lduse_o (lduse_o)
  );

  logic [3:0]             alu_valid;
  alu_op_e [3:0]          alu_op;
  logic [3:0][63:0]       alu_a, alu_b;
  logic [3:0][VA_W-1:0]   alu_pc;
  logic [3:0][PREG_W-1:0] alu_dst;
  logic [3:0][ROB_W-1:0]  alu_rob;

  logic [1:0]             br_valid;
  br_op_e [1:0]           br_op;
  logic [1:0][63:0]       br_a, br_b, br_imm;
  logic [1:0][VA_W-1:0]   br_pc, br_pred_target;
  logic [1:0]             br_pred_taken;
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

  logic [PRF_RD_GROUPS-1:0]                  rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0] rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]       rd_data;
  logic [PRF_FP_RD_PORTS-1:0]                fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0] fp_rd_addr;
  logic [PRF_FP_RD_PORTS-1:0][63:0]          fp_rd_data;
  logic [PRF_FP_WR_PORTS-1:0]                fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0] fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]          fp_wr_data;

  wb_pkt_t [3:0]          exec_wb;
  logic [1:0]             br_taken, br_misp, br_exc_valid;
  logic [1:0][VA_W-1:0]   br_target, br_exc_tval;
  logic [1:0][BR_ID_W-1:0] br_id_o;
  logic [1:0][ROB_W-1:0]  br_rob_o;
  exc_cause_e [1:0]       br_exc_cause;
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

  wb_pkt_t mdu_wb;

  openpif_exec_top #(.LD_USE_BYPASS(LD_USE_BYPASS)) u_exec_top (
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
      .csr_rdata_i (64'd0), .csr_hit_i (1'b1), .csr_illegal_i (1'b0),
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
      .lsu_wb_valid_i (lsu_wb_valid), .lsu_wb_i (lsu_wb),
      .lsu_e2_wb_valid_i (e2_ok), .lsu_e2_wb_preg_i (lsu_e2_preg),
      .lsu_e2_wb_data_i (lsu_e2_data),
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

  // ---- I2 → E1（与 core_top 同一份映射；本用例只用到 ALU / AGU / 读组 0）----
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
      agu_valid[m]    = issue_valid[6+m];
      agu_base[m]     = rd_data[5+m][0];
      agu_offset[m]   = issue_uop[6+m].imm;
      agu_size[m]     = issue_uop[6+m].mem_size;
      agu_is_store[m] = issue_uop[6+m].is_store;
    end

    sys_valid    = 1'b0;
    sys_csr_addr = '0;
    sys_csr_op   = CSR_RS;
    sys_src      = '0;
    sys_dst      = '0;
    sys_rob      = '0;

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

    fp_rd_en   = '0;
    fp_rd_addr = '0;
    fp_wr_en   = '0;
    fp_wr_addr = '0;
    fp_wr_data = '0;
    mdu_wb     = '0;
    mdu_wb.exc_cause = EXC_NONE;

    // 唤醒 = 真正写 PRF 的写回（与 core_top 的 wb_arb 同口径）：w0..w3 = ALU/BR，
    // w5 = LSU 完成项（dst_preg != 0 才写 PRF；纯 store 完成项 dst_preg = 0）。
    wb_valid = '0;
    wb_tag   = '0;
    for (int k = 0; k < 4; k++) begin
      wb_valid[k] = exec_wb[k].valid && (exec_wb[k].dst_preg != '0);
      wb_tag[k]   = exec_wb[k].dst_preg;
    end
    wb_valid[5] = lsu_wb_valid && lsu_wb.valid && (lsu_wb.dst_preg != '0) &&
                  !(flush_valid && rob_younger(lsu_wb.rob_tag, flush_tag));
    wb_tag[5]   = lsu_wb.dst_preg;
  end

  assign wb0        = exec_wb[0];
  assign rd_g0s0    = rd_data[0][0];
  assign rd_g0s1    = rd_data[0][1];
  assign agu_valid0 = agu_valid[0];
  assign agu_base0  = agu_base[0];
  assign alu_free   = iq_free[0];
  assign mem_free_o = mem_free;

endmodule

// ===========================================================================
// TB：同一激励同时驱动 on/off 两份后端，逐拍比较
// ===========================================================================
module tb_load_use_bypass;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0, fail_cnt = 0;
  task automatic chk(input bit cond, input string msg);
    pass_cnt++;
    if (!cond) begin fail_cnt++; $display("FAIL %s", msg); end
    else $display("  ok  %s", msg);
  endtask

  logic [5:0]            disp_valid;
  uop_t [5:0]            disp_uop;
  logic                  flush_valid;
  logic [7:0]            flush_tag;
  logic                  lsu_wb_valid;
  wb_pkt_t               lsu_wb;
  logic [7:0]            issue_ready;

  // E2 提前写回（load-use 3→2）：LSU 在 M1 拍给出的前递源（比 w5 早一拍）
  logic [1:0]            lsu_e2_valid;
  logic [1:0][7:0]       lsu_e2_tag;
  logic [1:0][8:0]       lsu_e2_preg;
  logic [1:0][63:0]      lsu_e2_data;

  logic [7:0]            on_iv, off_iv, on_wv, off_wv;
  uop_t [7:0]            on_iu, off_iu;
  logic [7:0][8:0]       on_wt, off_wt;
  wb_pkt_t               on_wb0, off_wb0;
  logic [63:0]           on_rd0, off_rd0, on_rd1, off_rd1;
  logic                  on_aguv, off_aguv;
  logic [63:0]           on_agub, off_agub;
  logic [6:0]            on_free, off_free;
  logic [6:0]            on_mfree, off_mfree;

  lu_harness #(.LD_USE_BYPASS(1'b1)) u_on (
      .clk (clk), .rst_n (rst_n),
      .disp_valid (disp_valid), .disp_uop (disp_uop),
      .flush_valid (flush_valid), .flush_tag (flush_tag),
      .lsu_wb_valid (lsu_wb_valid), .lsu_wb (lsu_wb),
      .lsu_e2_valid (lsu_e2_valid), .lsu_e2_tag (lsu_e2_tag),
      .lsu_e2_preg (lsu_e2_preg), .lsu_e2_data (lsu_e2_data),
      .issue_ready (issue_ready),
      .issue_valid (on_iv), .issue_uop (on_iu), .wb_valid (on_wv),
      .wb_tag (on_wt), .wb0 (on_wb0),
      .rd_g0s0 (on_rd0), .rd_g0s1 (on_rd1),
      .agu_valid0 (on_aguv), .agu_base0 (on_agub), .alu_free (on_free),
      .mem_free_o (on_mfree)
  );

  lu_harness #(.LD_USE_BYPASS(1'b0)) u_off (
      .clk (clk), .rst_n (rst_n),
      .disp_valid (disp_valid), .disp_uop (disp_uop),
      .flush_valid (flush_valid), .flush_tag (flush_tag),
      .lsu_wb_valid (lsu_wb_valid), .lsu_wb (lsu_wb),
      .lsu_e2_valid (lsu_e2_valid), .lsu_e2_tag (lsu_e2_tag),
      .lsu_e2_preg (lsu_e2_preg), .lsu_e2_data (lsu_e2_data),
      .issue_ready (issue_ready),
      .issue_valid (off_iv), .issue_uop (off_iu), .wb_valid (off_wv),
      .wb_tag (off_wt), .wb0 (off_wb0),
      .rd_g0s0 (off_rd0), .rd_g0s1 (off_rd1),
      .agu_valid0 (off_aguv), .agu_base0 (off_agub), .alu_free (off_free),
      .mem_free_o (off_mfree)
  );

  // ---- 同拍唤醒契约谓词（与 core_top 的 w5_wake_exempt 同式）---------------
  //   legal ⇔ 前递打开 ∧ 命中 w5 ∧ w5 本拍真的在写 PRF ∧ 非 flush 拍。
  //   用**过程式**计数（task/function）而不是额外模块实例：本 TB 已经有两份完整
  //   后端，再挂组合逻辑实例会把 Verilator 的 elaborate 时间从十几秒推到几分钟。
  int lg, il, lg_off, il_off;

  function automatic bit wake_exempt(input int w, input bit w5_wr,
                                     input bit fl, input bit bp);
    wake_exempt = bp && (w == 5) && w5_wr && !fl;
  endfunction

  task automatic count_hits(input logic [7:0] iv,
                            input logic [7:0][1:0][8:0] sp,
                            input logic [7:0] wv,
                            input logic [7:0][8:0] wt,
                            input bit fl, input bit bp,
                            output int legal, output int illegal);
    legal   = 0;
    illegal = 0;
    for (int p = 0; p < 8; p++)
      for (int k = 0; k < 2; k++)
        for (int w = 0; w < 8; w++)
          if (iv[p] && wv[w] && (wt[w] == sp[p][k])) begin
            if (wake_exempt(w, wv[5], fl, bp)) legal   = legal + 1;
            else                               illegal = illegal + 1;
          end
  endtask

  // 集成版：src preg 直接取自 issue 口上的 uop
  task automatic count_hits_issue(input logic [7:0] iv, input uop_t [7:0] iu,
                                  input logic [7:0] wv, input logic [7:0][8:0] wt,
                                  input bit fl, input bit bp,
                                  output int legal, output int illegal);
    automatic logic [7:0][1:0][8:0] sp = '0;
    for (int p = 0; p < 8; p++) begin
      sp[p][0] = iu[p].src_preg[0];
      sp[p][1] = iu[p].src_preg[1];
    end
    count_hits(iv, sp, wv, wt, fl, bp, legal, illegal);
  endtask

  // 合成激励（只驱动过程式谓词，不经过 PRF/阵列，专测豁免条件的边界）
  logic [7:0]           syn_iv, syn_wv;
  logic                 syn_flush;
  logic [7:0][1:0][8:0] syn_sp;
  logic [7:0][8:0]      syn_wt;

  localparam logic [8:0]  LD_P  = 9'd40;    // load 目的物理号
  localparam logic [8:0]  RES_P = 9'd41;    // 消费者目的物理号
  localparam logic [63:0] OLD   = 64'h1111_2222_3333_4444;  // PRF 里的旧值（前递失效就会被读到）
  localparam logic [63:0] VAL   = 64'h0000_0000_0000_1000;  // load 数据
  localparam logic [63:0] IMM   = 64'd1;

  function automatic uop_t mk_add(input logic [8:0] src0, input logic [8:0] dst,
                                  input logic [7:0] tag, input logic [2:0] rdy);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_ALU;
    u.alu_op      = 6'(openpif_exec_pkg::ALU_ADD);
    u.alu_b_sel   = 1'b1;          // B 口取 imm
    u.imm         = IMM;
    u.src_preg[0] = src0;
    u.src_preg[1] = '0;
    u.dst_preg[0] = dst;
    u.rob_tag     = tag;
    u.src_ready   = rdy;
    u.pc          = 39'h8000_1000;
    u.inst        = 32'h0010_0093; // addi x1, x0, 1
    return u;
  endfunction

  function automatic uop_t mk_load(input logic [8:0] base, input logic [8:0] dst,
                                   input logic [7:0] tag, input logic [2:0] rdy);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_LSU;
    u.is_load     = 1'b1;
    u.mem_size    = MEM_D;
    u.src_preg[0] = base;
    u.src_preg[1] = '0;
    u.dst_preg[0] = dst;
    u.rob_tag     = tag;
    u.src_ready   = rdy;
    u.pc          = 39'h8000_2000;
    u.inst        = 32'h0005_3083; // ld x1, 0(x10)
    return u;
  endfunction

  function automatic wb_pkt_t mk_lsu_wb(input logic [8:0] dst, input logic [63:0] data,
                                        input logic [7:0] tag);
    wb_pkt_t w;
    w = '0;
    w.valid     = 1'b1;
    w.rob_tag   = tag;
    w.dst_preg  = dst;
    w.data      = data;
    w.is_fp     = 1'b0;
    w.fflags    = 5'd0;
    w.exception = 1'b0;
    w.exc_cause = EXC_NONE;
    w.exc_tval  = '0;
    return w;
  endfunction

  task automatic idle();
    disp_valid = '0; disp_uop = '0;
    flush_valid = 1'b0; flush_tag = '0;
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    lsu_e2_valid = '0; lsu_e2_tag = '0; lsu_e2_preg = '0; lsu_e2_data = '0;
    issue_ready = 8'hFF;
    #0.2;
  endtask

  // ---- 契约谓词的合成激励（只驱动过程式谓词，不经过 PRF/阵列）-------------
  task automatic syn_clear();
    syn_iv = '0; syn_sp = '0; syn_wv = '0; syn_wt = '0; syn_flush = 1'b0;
    #0.2;
  endtask

  // lane0 被放行且 src0 = preg；写回 lane w 同拍写同一 preg（w<0 = 该拍没有写回）。
  //   bp=1（前递打开）期望：w5 + 非 flush ⇒ 合法；其余 ⇒ 违规。
  //   bp=0（前递关闭）期望：任何命中都违规（旧严格口径）。
  task automatic syn_case(input int w, input logic [8:0] preg, input bit fl,
                          input int exp_on_legal, input int exp_on_ill,
                          input int exp_off_ill, input string nm);
    syn_clear();
    syn_iv[0]    = 1'b1;
    syn_sp[0][0] = preg;
    if (w >= 0) begin
      syn_wv[w]  = 1'b1;
      syn_wt[w]  = preg;
    end
    syn_flush    = fl;
    #0.2;
    count_hits(syn_iv, syn_sp, syn_wv, syn_wt, syn_flush, 1'b1, lg, il);
    chk((lg == exp_on_legal) && (il == exp_on_ill),
        {nm, ": predicate with bypass (legal/illegal)"});
    count_hits(syn_iv, syn_sp, syn_wv, syn_wt, syn_flush, 1'b0, lg_off, il_off);
    chk((lg_off == 0) && (il_off == exp_off_ill),
        {nm, ": predicate without bypass still flags it"});
    syn_clear();
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    idle();
    syn_clear();
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk); #0.2;
  endtask

  // 派发一条 lane0 uop（1 拍），随后清激励
  task automatic disp1(input uop_t u);
    @(negedge clk);
    disp_uop[0] = u; disp_valid[0] = 1'b1;
    @(negedge clk); #0.2;
    disp_uop = '0; disp_valid = '0;
  endtask

  // 用一个 ready 的 ALU uop 把 preg 预置成 v（走真实 PRF 写口 w0）
  task automatic prime(input logic [8:0] preg, input logic [63:0] v);
    uop_t u;
    u = '0;
    u.valid       = 1'b1;
    u.fu          = FU_ALU;
    u.alu_op      = 6'(openpif_exec_pkg::ALU_LUI);
    u.alu_b_sel   = 1'b1;
    u.imm         = v;
    u.dst_preg[0] = preg;
    u.rob_tag     = 8'd10;
    u.src_ready   = 3'b111;
    u.pc          = 39'h8000_0000;
    u.inst        = 32'h0000_0037;
    disp1(u);
    repeat (2) @(negedge clk); #0.2;   // E1 写 PRF（沿）+ 排空
  endtask

  // 派发消费者并确认它还挂在 ALU IQ 里且未发射（`free_o` 把本拍离队的槽算可用，
  // 故"在位且未就绪"= 47）。
  task automatic disp_consumer(input uop_t u, input string nm);
    disp1(u);
    chk(on_free == 7'd47 && off_free == 7'd47,
        {nm, ": consumer resident in ALU IQ, not granted"});
  endtask

  // ---- 用例 1：命中前递（ALU 消费者）-------------------------------------
  task automatic case_hit(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_add(LD_P, RES_P, 8'd30, 3'b110);   // 只缺 src0
    disp_consumer(cu, nm);

    // 两拍"无写回"（miss / replay 窗口）：两侧都不得发射
    for (int t = 0; t < 2; t++) begin
      #0.2;
      chk(on_iv[0] == 1'b0 && off_iv[0] == 1'b0,
          {nm, ": no issue before the load writes back"});
      @(negedge clk);
    end

    // 写回拍：**ALU 消费者也在同拍唤醒 scope 内**（u_alu 的 EARLY_WAKE 随
    // LD_USE_BYPASS 打开；操作数由 exec_top 的 w5 前递给出，见 I-7）。ON 侧
    // 本拍就发射（ALU 组合、同拍出写回），OFF 侧保持旧时序（下一拍发射）。
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_iv[0] == 1'b1, {nm, ": ON ALU consumer issues in the writeback cycle"});
    chk(on_rd0 == VAL, {nm, ": ON operand = w5 bypass data"});
    chk(on_wb0.valid && (on_wb0.data == VAL + IMM),
        {nm, ": ON ALU result correct (same cycle)"});
    count_hits_issue(on_iv, on_iu, on_wv, on_wt, flush_valid, 1'b1, lg, il);
    chk(lg == 1 && il == 0,
        {nm, ": same-cycle contract sees exactly one legal w5 hit (ALU lane)"});
    chk(off_iv[0] == 1'b0,
        {nm, ": OFF (bypass=0) keeps the old timing (no same-cycle issue)"});

    @(negedge clk);                    // 沿：LSU 数据落 PRF
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(off_iv[0] == 1'b1, {nm, ": OFF issues one cycle later"});
    chk(off_rd0 == VAL, {nm, ": operand = PRF committed load data"});
    chk(off_wb0.valid && (off_wb0.data == VAL + IMM), {nm, ": OFF ALU result correct"});

    // 探针：ready 的消费者读 LD_P，确认 PRF 真的落盘为 load 数据
    disp1(mk_add(LD_P, 9'd0, 8'd31, 3'b111));
    #0.2;
    chk(on_iv[0] == 1'b1 && on_rd0 == VAL, {nm, ": PRF holds the load data (on)"});
    chk(off_iv[0] == 1'b1 && off_rd0 == VAL, {nm, ": PRF holds the load data (off)"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  // ---- 用例 2：miss / replay / 无效完成包 / store 完成项 ---
  // 消费者放在 MEM 分区（load），这样"同拍唤醒"本身也在覆盖范围内。
  task automatic case_miss(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_load(LD_P, RES_P, 8'd32, 3'b110);
    @(negedge clk);
    disp_uop[0] = cu; disp_valid[0] = 1'b1;
    @(negedge clk); #0.2;
    disp_uop = '0; disp_valid = '0;
    chk(on_mfree == 7'd95 && off_mfree == 7'd95, {nm, ": consumer resident in MEM IQ"});

    // 4 拍 miss（LSU 无完成项）
    for (int t = 0; t < 4; t++) begin
      #0.2;
      chk(on_aguv == 1'b0 && off_aguv == 1'b0, {nm, ": no issue during replay/miss"});
      @(negedge clk);
    end

    // 无数据完成包（valid=0，ECC 不可纠正走 LQ replay 时的空拍）
    lsu_wb_valid = 1'b1; lsu_wb = '0; lsu_wb.valid = 1'b0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(on_aguv == 1'b0 && off_aguv == 1'b0, {nm, ": invalid wb packet wakes nobody"});

    // 纯 store 完成项（dst_preg=0）：不写 PRF、不唤醒
    @(negedge clk);
    lsu_wb = mk_lsu_wb(9'd0, 64'hFFFF_0000, 8'd21);
    #0.2;
    chk(on_aguv == 1'b0 && off_aguv == 1'b0, {nm, ": store completion (dst=0) wakes nobody"});

    // 真正的写回：ON 同拍（MEM 分区已开同拍唤醒）、OFF 下一拍，数据正确
    @(negedge clk);
    lsu_wb = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_aguv == 1'b1 && on_agub == VAL, {nm, ": ON issues on the (late) writeback cycle"});
    chk(off_aguv == 1'b0, {nm, ": OFF waits one more cycle"});
    @(negedge clk);
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(off_aguv == 1'b1 && off_agub == VAL, {nm, ": OFF catches up with correct data"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  // ---- 用例 3：写回拍 flush（消费者比 flush 点年轻 → 清出）----------------
  task automatic case_squash(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_add(LD_P, RES_P, 8'd40, 3'b110);   // 比 flush_tag 年轻
    disp_consumer(cu, nm);
    @(negedge clk); #0.2;
    chk(on_iv[0] == 1'b0 && off_iv[0] == 1'b0, {nm, ": no issue while not ready"});

    // 写回拍同时 flush（flush_tag=38 比消费者 40 老 → 消费者被清）
    flush_valid  = 1'b1;
    flush_tag    = 8'd38;
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_iv[0] == 1'b0, {nm, ": ON does not early-issue in a flush cycle"});
    chk(off_iv[0] == 1'b0, {nm, ": OFF does not issue in a flush cycle"});
    count_hits_issue(on_iv, on_iu, on_wv, on_wt, flush_valid, 1'b1, lg, il);
    chk(il == 0, {nm, ": no same-cycle grant while flushing"});
    @(negedge clk);
    flush_valid = 1'b0; flush_tag = '0;
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(on_iv[0] == 1'b0 && off_iv[0] == 1'b0, {nm, ": squashed consumer never issues"});
    chk(on_free == 7'd48 && off_free == 7'd48, {nm, ": IQ entry removed by flush"});
    repeat (2) @(negedge clk); #0.2;
    chk(on_iv[0] == 1'b0 && off_iv[0] == 1'b0, {nm, ": stays silent after flush"});
  endtask

  // ---- 用例 4：写回拍 flush，但消费者比 flush 点老（保留）----------------
  task automatic case_flush_keep(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_add(LD_P, RES_P, 8'd50, 3'b110);   // 比 flush_tag 老
    disp_consumer(cu, nm);
    @(negedge clk); #0.2;

    flush_valid  = 1'b1;
    flush_tag    = 8'd55;                       // 更年轻 → 消费者保留
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_iv[0] == 1'b0 && off_iv[0] == 1'b0, {nm, ": no issue in the flush cycle (both)"});
    @(negedge clk);
    flush_valid = 1'b0; flush_tag = '0;
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(on_iv[0] == 1'b1 && on_rd0 == VAL, {nm, ": kept consumer issues next cycle with load data"});
    chk(off_iv[0] == 1'b1 && off_rd0 == VAL, {nm, ": OFF also issues with correct data"});
    chk(on_free == 7'd48, {nm, ": no entry leak"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  // ---- 用例 5：写回拍执行口反压（不丢唤醒）------------------------------
  // 用 MEM 口（P6，受 LSU 信用门控，是真实会反压的口；ALU 口在 core_top 恒 ready）。
  task automatic case_backpressure(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_load(LD_P, RES_P, 8'd60, 3'b110);
    @(negedge clk);
    disp_uop[0] = cu; disp_valid[0] = 1'b1;
    @(negedge clk); #0.2;
    disp_uop = '0; disp_valid = '0;
    chk(on_mfree == 7'd95 && off_mfree == 7'd95, {nm, ": consumer resident in MEM IQ"});
    @(negedge clk); #0.2;
    chk(on_aguv == 1'b0 && off_aguv == 1'b0, {nm, ": not ready before writeback"});

    issue_ready  = 8'hBF;        // P6 反压（1011_1111）
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_aguv == 1'b1, {nm, ": ON selects in the writeback cycle despite backpressure"});
    chk(on_agub == VAL, {nm, ": ON AGU base already forwarded"});
    chk(on_mfree == 7'd95, {nm, ": no fire under backpressure (entry retained)"});
    @(negedge clk);
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    issue_ready  = 8'hFF;
    #0.2;
    chk(on_aguv == 1'b1, {nm, ": ON issues right after backpressure (wake not lost)"});
    chk(on_agub == VAL, {nm, ": ON AGU base = load data (PRF committed)"});
    chk(on_mfree == 7'd96, {nm, ": entry leaves after the fire"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  // ---- 用例 6：地址链 load→load（MEM 分区，AGU base 前递）---------------
  task automatic case_load_to_load(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_load(LD_P, RES_P, 8'd70, 3'b110);   // 消费者是 load，base 未就绪
    @(negedge clk);
    disp_uop[0] = cu; disp_valid[0] = 1'b1;
    @(negedge clk); #0.2;
    disp_uop = '0; disp_valid = '0;
    chk(on_free == 7'd48, {nm, ": ALU IQ empty (consumer lives in MEM IQ)"});

    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_aguv == 1'b1, {nm, ": ON issues the dependent load in the writeback cycle"});
    chk(on_agub == VAL, {nm, ": ON AGU base = load data (bypass)"});
    count_hits_issue(on_iv, on_iu, on_wv, on_wt, flush_valid, 1'b1, lg, il);
    chk(lg == 1 && il == 0,
        {nm, ": same-cycle contract sees exactly one legal w5 hit (MEM lane)"});
    chk(off_aguv == 1'b0, {nm, ": OFF keeps the old timing"});
    @(negedge clk);
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(off_aguv == 1'b1 && off_agub == VAL, {nm, ": OFF issues next cycle with PRF data"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  // ---- 用例 7：E2 提前写回（load-use 3→2）--------------------------------
  //   LSU 在 load 的 **M1 拍**（= L1D 的 C 级响应拍，比 w5 的 FIFO 头早一拍）给出
  //   结果。E2 lane 有效时消费者应当**这一拍**就发射，操作数由 exec_top 的 E2
  //   读口前递给出；OFF 侧（bypass=0）保持旧时序（等下一拍的 w5）。
  //   覆盖两个分区：ALU（s1 = load）与 MEM（load→load 地址链，AGU base）。
  task automatic case_e2_alu(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_add(LD_P, RES_P, 8'd30, 3'b110);   // 只缺 src0
    disp_consumer(cu, nm);

    // E2 拍：只有 E2 lane，没有 w5（真实时序就是如此：w5 晚一拍到 FIFO 头）
    lsu_e2_valid[0] = 1'b1;
    lsu_e2_tag[0]   = 8'd20;                   // load 的 rob_tag
    lsu_e2_preg[0]  = LD_P;
    lsu_e2_data[0]  = VAL;
    #0.2;
    chk(on_iv[0] == 1'b1, {nm, ": ON ALU consumer issues on the E2 (M1) cycle"});
    chk(on_rd0 == VAL, {nm, ": ON operand = E2 forward data"});
    chk(on_wb0.valid && (on_wb0.data == VAL + IMM),
        {nm, ": ON result correct in the E2 cycle"});
    chk(off_iv[0] == 1'b0, {nm, ": OFF (no bypass) does not issue on the E2 cycle"});
    // E2 不是写回：PRF 里仍是旧值（探针读同样 preg 的"已就绪"项）
    @(negedge clk);
    lsu_e2_valid = '0;

    // 下一拍 w5 到（真实路径：LSU 完成 FIFO 头）：OFF 侧在此发射
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd20);
    #0.2;
    chk(on_iv[0] == 1'b0, {nm, ": ON already issued (no double-issue)"});
    // OFF（bypass=0）没有同拍唤醒：w5 只在沿上置 ready ⇒ 再下一拍才发射。
    @(negedge clk);
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(off_iv[0] == 1'b1, {nm, ": OFF issues the cycle after w5 (=E2+2)"});
    chk(off_rd0 == VAL, {nm, ": OFF operand = PRF committed w5 data"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  task automatic case_e2_mem(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_load(LD_P, RES_P, 8'd71, 3'b110);   // 消费者是 load，base 来自 load
    @(negedge clk);
    disp_uop[0] = cu; disp_valid[0] = 1'b1;
    @(negedge clk); #0.2;
    disp_uop = '0; disp_valid = 1'b0;
    chk(on_free == 7'd48, {nm, ": consumer lives in MEM IQ"});

    lsu_e2_valid[0] = 1'b1;
    lsu_e2_tag[0]   = 8'd21;
    lsu_e2_preg[0]  = LD_P;
    lsu_e2_data[0]  = VAL;
    #0.2;
    chk(on_aguv == 1'b1, {nm, ": ON issues dependent load on the E2 cycle"});
    chk(on_agub == VAL, {nm, ": ON AGU base = E2 forward data"});
    chk(off_aguv == 1'b0, {nm, ": OFF waits for w5"});
    @(negedge clk);
    lsu_e2_valid = '0;
    lsu_wb_valid = 1'b1;
    lsu_wb       = mk_lsu_wb(LD_P, VAL, 8'd21);
    #0.2;
    chk(off_aguv == 1'b0, {nm, ": OFF does not issue on the w5 cycle (no early wake)"});
    @(negedge clk);
    lsu_wb_valid = 1'b0; lsu_wb = '0; lsu_wb.exc_cause = EXC_NONE;
    #0.2;
    chk(off_aguv == 1'b1 && off_agub == VAL, {nm, ": OFF issues the cycle after w5"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  //   flush 拍：E2 lane 不得唤醒（与 w5 同口径；消费项已被清出 IQ 或设在下一拍）
  task automatic case_e2_flush(input string nm);
    uop_t cu;
    prime(LD_P, OLD);
    cu = mk_add(LD_P, RES_P, 8'd31, 3'b110);
    disp_consumer(cu, nm);
    flush_valid = 1'b1; flush_tag = 8'd40;      // 消费者 tag=30 比 flush 点老 → 保留
    lsu_e2_valid[0] = 1'b1;
    lsu_e2_tag[0]   = 8'd20;
    lsu_e2_preg[0]  = LD_P;
    lsu_e2_data[0]  = VAL;
    #0.2;
    chk(on_iv[0] == 1'b0, {nm, ": E2 wake is off on the flush cycle"});
    @(negedge clk);
    flush_valid = 1'b0; lsu_e2_valid = '0;
    #0.2;
    chk(on_iv[0] == 1'b0, {nm, ": consumer still resident (kept by flush)"});
    @(negedge clk); repeat (2) @(negedge clk); #0.2;
  endtask

  initial begin
    do_reset();
    chk(on_free == 7'd48 && off_free == 7'd48, "both IQs empty at reset");

    case_hit("hit");
    case_miss("miss");
    case_squash("squash");
    case_flush_keep("flush-keep");
    case_backpressure("backpressure");
    case_load_to_load("ld-use");
    case_e2_alu("e2-alu");
    case_e2_mem("e2-mem");
    case_e2_flush("e2-flush");

    // ---- 契约豁免的边界（合成激励；对应 core_top 的 w5_wake_exempt）------
    // 默认配置 = bypass ON：只有"w5 同拍写 + 非 flush"合法。
    syn_case(5, LD_P, 1'b0, 1, 0, 1, "chk w5 live");
    // flush 拍不得豁免（issue_top 在 flush 拍关断 wake_ok_early）
    syn_case(5, LD_P, 1'b1, 0, 1, 1, "chk w5 flush");
    // w0..w4 一律不豁免（w4 = MUL/DIV，同样没有数据前递）
    syn_case(0, LD_P, 1'b0, 0, 1, 1, "chk w0");
    syn_case(4, LD_P, 1'b0, 0, 1, 1, "chk w4");
    // w5 tag 命中但本拍不写 PRF（store 完成项 / 被门控）：豁免不得生效
    syn_case(-1, LD_P, 1'b0, 0, 0, 0, "chk w5 dead");

    $display("TB load_use_bypass: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_load_use_bypass failed");
    $finish;
  end

  initial begin
    #500000;
    $fatal(1, "tb_load_use_bypass timeout");
  end
endmodule
