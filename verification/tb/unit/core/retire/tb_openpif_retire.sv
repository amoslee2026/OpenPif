// tb_openpif_retire.sv — 退休提交点单元 TB：6-wide 顺序、异常/中断优先、CSR/计数一次、SQ 释放、fflags、xret
//
// 时序约定：输入在 negedge 驱动，#0.1 后查组合输出；再 `step`（一个 posedge）查寄存器/
// hold 效应。reset 后 `flush_ack` 由 ack_q 在 W1 源发出后一拍返回。
`timescale 1ns/1ps
module tb_openpif_retire;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  task automatic step();
    @(negedge clk); #0.1;
  endtask

  // ---- DUT 端口 ---------------------------------------------------------
  logic [5:0]        ret_valid;
  rob_entry_t [5:0]  ret_entry;
  logic [2:0]        ret_num;
  logic [7:0]        head_tag;
  logic              exc_commit;
  logic [2:0]        exc_lane;
  logic [38:0]       exc_pc;
  logic [4:0]        exc_cause;
  logic [38:0]       exc_tval;
  logic              ret_ready;

  logic              commit_valid;
  logic [2:0]        commit_num;
  logic              instret_valid;
  logic [2:0]        instret_num;
  logic              fflags_we;
  logic [4:0]        fflags;

  logic [63:0]       csr_wdata;
  logic              csr_req;
  logic              csr_commit_valid;
  logic [11:0]       csr_commit_addr;
  csr_op_e           csr_commit_op;
  logic [63:0]       csr_commit_wdata;
  logic              csr_commit_rd_is_x0;

  logic [3:0]        sq_cmt_valid;
  logic [3:0][SQ_W-1:0] sq_cmt_idx;

  logic              ld_cmt_valid;
  logic [ROB_W-1:0]  ld_cmt_tag;

  logic              irq_valid;
  logic [4:0]        irq_code;
  logic              irq_to_s;
  logic [38:0]       trap_target, xret_target, next_pc;
  logic [38:0]       sfence_va;
  logic [15:0]       sfence_asid;
  logic              flush_ack;

  logic              exc_valid, intr_valid, xret_valid, csr_flush_valid, sfence_valid, fence_i_valid;
  logic [38:0]       fence_i_pc;
  logic [7:0]        exc_tag, intr_tag, xret_tag, csr_flush_tag, sfence_tag, fence_i_tag;
  logic [1:0]        exc_br_id, xret_br_id;
  logic [38:0]       exc_redirect_pc, exc_epc, intr_redirect_pc, intr_epc;
  logic [38:0]       xret_redirect_pc, csr_flush_pc, sfence_pc;
  logic [4:0]        exc_cause_o, intr_cause_o;
  logic [38:0]       exc_tval_o;
  logic              intr_to_s_o, xret_sret, csr_flush_satp, sfence_all;
  logic [38:0]       sfence_va_o;
  logic [15:0]       sfence_asid_o;

  openpif_retire dut (
      .clk_i (clk), .rst_n (rst_n),
      .ret_valid_i (ret_valid), .ret_entry_i (ret_entry), .ret_num_i (ret_num),
      .head_tag_i (head_tag),
      .exc_commit_i (exc_commit), .exc_lane_i (exc_lane), .exc_pc_i (exc_pc),
      .exc_cause_i (exc_cause), .exc_tval_i (exc_tval), .ret_ready_o (ret_ready),
      .commit_valid_o (commit_valid), .commit_num_o (commit_num),
      .instret_valid_o (instret_valid), .instret_num_o (instret_num),
      .fflags_we_o (fflags_we), .fflags_o (fflags),
      .csr_req_i (csr_req), .csr_wdata_i (csr_wdata),
      .csr_commit_valid_o (csr_commit_valid), .csr_commit_addr_o (csr_commit_addr),
      .csr_commit_op_o (csr_commit_op), .csr_commit_wdata_o (csr_commit_wdata),
      .csr_commit_rd_is_x0_o (csr_commit_rd_is_x0),
      .sq_cmt_valid_o (sq_cmt_valid), .sq_cmt_idx_o (sq_cmt_idx),
      .ld_cmt_valid_o (ld_cmt_valid), .ld_cmt_tag_o (ld_cmt_tag),
      .irq_valid_i (irq_valid), .irq_code_i (irq_code), .irq_to_s_i (irq_to_s),
      .trap_target_i (trap_target), .xret_target_i (xret_target),
      .next_pc_i (next_pc), .sfence_va_i (sfence_va), .sfence_asid_i (sfence_asid),
      .flush_ack_i (flush_ack),
      .exc_valid_o (exc_valid), .exc_tag_o (exc_tag), .exc_br_id_o (exc_br_id),
      .exc_redirect_pc_o (exc_redirect_pc), .exc_cause_o (exc_cause_o),
      .exc_tval_o (exc_tval_o), .exc_epc_o (exc_epc),
      .intr_valid_o (intr_valid), .intr_tag_o (intr_tag),
      .intr_redirect_pc_o (intr_redirect_pc), .intr_epc_o (intr_epc),
      .intr_cause_o (intr_cause_o), .intr_to_s_o (intr_to_s_o),
      .xret_valid_o (xret_valid), .xret_sret_o (xret_sret), .xret_tag_o (xret_tag),
      .xret_br_id_o (xret_br_id), .xret_redirect_pc_o (xret_redirect_pc),
      .csr_flush_valid_o (csr_flush_valid), .csr_flush_tag_o (csr_flush_tag),
      .csr_flush_satp_o (csr_flush_satp), .csr_flush_pc_o (csr_flush_pc),
      .sfence_valid_o (sfence_valid), .sfence_tag_o (sfence_tag),
      .sfence_va_o (sfence_va_o), .sfence_asid_o (sfence_asid_o),
      .sfence_all_o (sfence_all), .sfence_pc_o (sfence_pc),
      .fence_i_valid_o (fence_i_valid), .fence_i_tag_o (fence_i_tag),
      .fence_i_pc_o (fence_i_pc)
  );

  // flush_ctrl 的确认：W1 源发出后一拍返回
  logic ack_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ack_q <= 1'b0;
    // fence.i 现在也是 W1 flush 源（flush_ctrl 会 ack），retire 等它清 hold
    else ack_q <= exc_valid | intr_valid | xret_valid | csr_flush_valid | sfence_valid |
                  fence_i_valid;
  end
  assign flush_ack = ack_q;

  // 脉冲计数器（posedge 采样）
  int n_instret, n_csr, n_exc, n_intr, n_xret, n_sfence, n_fi;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (instret_valid)    n_instret <= n_instret + 1;
      if (csr_commit_valid) n_csr     <= n_csr + 1;
      if (exc_valid)        n_exc     <= n_exc + 1;
      if (intr_valid)       n_intr    <= n_intr + 1;
      if (xret_valid)       n_xret    <= n_xret + 1;
      if (sfence_valid)     n_sfence  <= n_sfence + 1;
      if (fence_i_valid)    n_fi      <= n_fi + 1;
    end
  end

  // ---- load 提交通知监视（posedge 采样，记录顺序即上报顺序）-------------
  logic [7:0] ld_got[$];
  always @(posedge clk) begin
    if (rst_n && ld_cmt_valid) begin
      ld_got.push_back(ld_cmt_tag);
    end
  end

  function automatic int ld_got_idx(input logic [7:0] tag);
    for (int i = 0; i < ld_got.size(); i++) if (ld_got[i] == tag) return i;
    return -1;
  endfunction

  // ---- 编码 -------------------------------------------------------------
  localparam logic [31:0] INST_NOP      = 32'h0000_0013;
  localparam logic [31:0] INST_FENCE_I  = 32'h0000_100F;
  localparam logic [31:0] INST_SFENCE   = 32'h1200_0073;  // sfence.vma x0, x0
  localparam logic [31:0] INST_SFENCE_R = 32'h1200_8073;  // sfence.vma x0, x1 (rs1=x1)

  function automatic rob_entry_t mk(
      input logic [7:0]  tag,
      input logic [38:0] pc,
      input logic [4:0]  darch,
      input logic [8:0]  opreg,
      input logic        is_store,
      input logic [6:0]  sqi,
      input logic        is_csr,
      input logic [11:0] caddr,
      input logic        is_mret,
      input logic        is_sret,
      input logic        is_fence,
      input logic [31:0] inst,
      input logic [4:0]  ffl,
      input logic [1:0]  ck
  );
    rob_entry_t e;
    e = '0;
    e.valid            = 1'b1;
    e.completed        = 1'b1;
    e.exception        = 1'b0;
    e.pc               = pc;
    e.inst             = inst;
    e.rob_tag          = tag;
    e.dst_arch[0]      = darch;
    e.old_preg[0]      = opreg;
    e.is_store         = is_store;
    e.store_committed  = 1'b0;
    e.sq_idx           = sqi;
    e.is_csr           = is_csr;
    e.csr_addr         = caddr;
    e.is_mret          = is_mret;
    e.is_sret          = is_sret;
    e.is_fence         = is_fence;
    e.fflags           = ffl;
    e.br_checkpoint    = ck;
    e.exc_cause        = EXC_NONE;
    return e;
  endfunction

  task automatic clear();
    ret_valid = '0; ret_entry = '0; ret_num = 3'd0; head_tag = 8'd0;
    exc_commit = 1'b0; exc_lane = 3'd0; exc_pc = '0; exc_cause = 5'd0; exc_tval = '0;
    csr_wdata = '0; csr_req = 1'b0;
    irq_valid = 1'b0; irq_code = 5'd0; irq_to_s = 1'b0;
    trap_target = 39'h8000_0000; xret_target = 39'h8000_0100; next_pc = 39'h8000_0200;
    sfence_va = 39'h1234_5000; sfence_asid = 16'h0042;
  endtask

  int c0;

  initial begin
    clear();
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    step();
    chk(ret_ready === 1'b1, "reset: ret_ready");
    chk(commit_valid === 1'b0, "reset: no commit");
    chk(exc_valid === 1'b0 && intr_valid === 1'b0 && xret_valid === 1'b0,
        "reset: no w1 source");

    // =====================================================================
    // 1) 6-wide 顺序退休：条数、fflags OR、store 释放、计数一次
    // =====================================================================
    c0 = n_instret;
    head_tag = 8'd0;
    ret_num  = 3'd6;
    ret_valid = 6'h3F;
    for (int l = 0; l < 6; l++) begin
      ret_entry[l] = mk(8'(l), 39'h1000 + 39'(l*4), (l == 3) ? 5'd0 : 5'(l+1), 9'(l+5),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    end
    ret_entry[1].fflags = 5'b00100;
    ret_entry[4].fflags = 5'b01000;
    ret_entry[2] = mk(8'd2, 39'h1008, 5'd3, 9'd7, 1'b1, 7'd17,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    #0.1;
    chk(commit_valid === 1'b1, "6w: commit_valid");
    chk(commit_num === 3'd6, "6w: commit_num=6");
    chk(instret_valid === 1'b1 && instret_num === 3'd6, "6w: instret 6");
    chk(fflags === 5'b01100 && fflags_we === 1'b1, "6w: fflags merge");
    chk(sq_cmt_valid === 4'b0001 && sq_cmt_idx[0] === SQ_W'(17), "6w: store release");
    chk(csr_commit_valid === 1'b0, "6w: no csr");
    chk(exc_valid === 1'b0 && intr_valid === 1'b0, "6w: no trap");
    chk(ret_ready === 1'b1, "6w: ready");
    step();
    clear();
    step();
    chk(n_instret - c0 == 1, "6w: instret pulse exactly once");
    chk(ret_ready === 1'b1, "6w: ready after group");

    // =====================================================================
    // 2) CSR 提交恰好一次 + 强制全截断（mstatus / satp）
    // =====================================================================
    c0 = n_csr;
    head_tag = 8'd6;
    ret_num = 3'd1;
    ret_valid = 6'h01;
    ret_entry[0] = mk(8'd6, 39'h2000, 5'd5, 9'd9, 1'b0, 7'd0,
                      1'b1, 12'h300, 1'b0, 1'b0, 1'b0, 32'h3000_2073, 5'd0, 2'd1);
    csr_wdata = 64'h0000_0000_dead_beef;
    csr_req   = 1'b1;
    #0.1;
    chk(csr_commit_valid === 1'b1, "csr: commit valid");
    chk(csr_commit_addr === 12'h300, "csr: addr mstatus");
    chk(csr_commit_wdata === 64'hdead_beef, "csr: wdata pass");
    chk(csr_commit_op === CSR_RW, "csr: op RW");
    chk(csr_commit_rd_is_x0 === 1'b0, "csr: rd != x0");
    chk(csr_flush_valid === 1'b1, "csr: full flush after mstatus");
    chk(csr_flush_satp === 1'b0, "csr: not satp");
    chk(csr_flush_tag === 8'd6, "csr: flush tag = last committed");
    chk(csr_flush_pc === 39'h8000_0200, "csr: refetch pc");
    chk(instret_num === 3'd1, "csr: one instret");
    step();
    clear();
    step();
    chk(n_csr - c0 == 1, "csr: commit pulse once");

    // x0 目的 + satp
    head_tag = 8'd7; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd7, 39'h2004, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b1, 12'h180, 1'b0, 1'b0, 1'b0, 32'h1800_2073, 5'd0, 2'd0);
    csr_req = 1'b1;
    #0.1;
    chk(csr_commit_rd_is_x0 === 1'b1, "csr: rd x0");
    chk(csr_flush_satp === 1'b1, "csr: satp full flush");
    step();
    clear();
    step();

    // 只读 CSR 访问（csr_req=0）：组内 is_csr，但**不得**提交写。
    //   * 写类 CSR 地址（mstatus=0x300，C2）⇒ 访问本身仍强制重取（保守）；
    //   * 非 C2 地址（mscratch=0x340）⇒ 既不提交写、也不重取。
    head_tag = 8'd8; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd8, 39'h2008, 5'd5, 9'd0, 1'b0, 7'd0,
                      1'b1, 12'h300, 1'b0, 1'b0, 1'b0, 32'h3000_22f3, 5'd0, 2'd0);
    csr_req = 1'b0;
    #0.1;
    chk(csr_commit_valid === 1'b0, "csr read-only: no write commit");
    chk(csr_flush_valid === 1'b1, "csr read-only on C2 CSR: conservative refetch");
    chk(csr_flush_satp === 1'b0, "csr read-only mstatus: not satp");
    chk(instret_num === 3'd1, "csr read-only: still retires");
    step();
    clear();
    step();

    // 非 C2 地址的只读访问：无写、无重取
    head_tag = 8'd9; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd9, 39'h200c, 5'd5, 9'd0, 1'b0, 7'd0,
                      1'b1, 12'h340, 1'b0, 1'b0, 1'b0, 32'h3400_22f3, 5'd0, 2'd0);
    csr_req = 1'b0;
    #0.1;
    chk(csr_commit_valid === 1'b0, "csr read-only mscratch: no write commit");
    chk(csr_flush_valid === 1'b0, "csr read-only mscratch: no forced refetch");
    step();
    clear();
    step();

    // =====================================================================
    // 3) store 只提交已提交 lane
    // =====================================================================
    head_tag = 8'd8; ret_num = 3'd1; ret_valid = 6'h03;
    ret_entry[0] = mk(8'd8, 39'h3000, 5'd1, 9'd1, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    ret_entry[1] = mk(8'd9, 39'h3004, 5'd2, 9'd2, 1'b1, 7'd42,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    #0.1;
    chk(sq_cmt_valid === 4'b0000, "store: younger lane not committed");
    ret_num = 3'd2;
    #0.1;
    chk(sq_cmt_valid === 4'b0001 && sq_cmt_idx[0] === SQ_W'(42), "store: release when committed");
    step();
    clear();
    step();

    // =====================================================================
    // 4) 异常优先于中断（最老异常在 lane2）
    // =====================================================================
    head_tag = 8'd10; ret_num = 3'd2; ret_valid = 6'h0F;
    for (int l = 0; l < 6; l++) begin
      ret_entry[l] = mk(8'(10+l), 39'h4000 + 39'(l*4), 5'(l+1), 9'(l+20),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd2);
    end
    ret_entry[0].fflags = 5'b00001;
    ret_entry[2].fflags = 5'b10000;   // 异常 lane 不提交，其 fflags 不得合并
    exc_commit = 1'b1; exc_lane = 3'd2;
    exc_pc = 39'h4008; exc_cause = 5'd13; exc_tval = 39'h1234;
    irq_valid = 1'b1; irq_code = 5'd7;
    c0 = n_exc;
    #0.1;
    chk(exc_valid === 1'b1, "exc: wins over irq");
    chk(intr_valid === 1'b0, "exc: irq suppressed");
    chk(commit_num === 3'd2 && instret_num === 3'd2, "exc: older lanes commit");
    chk(fflags === 5'b00001, "exc: fflags only committed lanes");
    chk(exc_tag === 8'd12, "exc: tag = head+lane");
    chk(exc_redirect_pc === 39'h8000_0000, "exc: redirect vector");
    chk(exc_epc === 39'h4008 && exc_cause_o === 5'd13 && exc_tval_o === 39'h1234,
        "exc: epc/cause/tval");
    chk(sq_cmt_valid === 4'b0000, "exc: no store in group");
    step();
    chk(ret_ready === 1'b0, "exc: hold blocks next group");
    chk(exc_valid === 1'b0, "exc: no duplicate trap");
    chk(commit_valid === 1'b0, "exc: no duplicate commit");
    clear();
    step();
    chk(ret_ready === 1'b1, "exc: hold released after ack");
    chk(n_exc - c0 == 1, "exc: exactly one trap pulse");

    // =====================================================================
    // 5) 中断：本组先提交，epc = 下一条未退休指令
    // =====================================================================
    head_tag = 8'd20; ret_num = 3'd2; ret_valid = 6'h0F;
    for (int l = 0; l < 4; l++) begin
      ret_entry[l] = mk(8'(20+l), 39'h5000 + 39'(l*4), 5'(l+1), 9'(l+30),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    end
    irq_valid = 1'b1; irq_code = 5'd7; irq_to_s = 1'b0;
    next_pc = 39'h5008;
    c0 = n_intr;
    #0.1;
    chk(intr_valid === 1'b1, "irq: taken");
    chk(exc_valid === 1'b0, "irq: no exc");
    chk(commit_num === 3'd2, "irq: commit group before trap");
    chk(intr_epc === 39'h5008, "irq: epc = next unretired pc");
    chk(intr_redirect_pc === 39'h8000_0000, "irq: redirect vector");
    chk(intr_cause_o === 5'd7, "irq: cause code");
    chk(intr_tag === 8'd21, "irq: flush base = last committed tag");
    step();
    chk(intr_valid === 1'b0 && ret_ready === 1'b0, "irq: single pulse + hold");
    clear();
    step();
    chk(ret_ready === 1'b1, "irq: hold released");
    chk(n_intr - c0 == 1, "irq: exactly one pulse");

    // =====================================================================
    // 6) 中断不与 CSR 提交同拍（避免已提交写被 trap 丢弃）
    // =====================================================================
    head_tag = 8'd30; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd30, 39'h6000, 5'd5, 9'd3, 1'b0, 7'd0,
                      1'b1, 12'h300, 1'b0, 1'b0, 1'b0, 32'h3000_2073, 5'd0, 2'd0);
    csr_req   = 1'b1;
    irq_valid = 1'b1;
    #0.1;
    chk(csr_commit_valid === 1'b1 && intr_valid === 1'b0, "csr: irq blocked same cycle");
    chk(csr_flush_valid === 1'b1, "csr: flush fires");
    step();
    clear();
    step();

    // =====================================================================
    // 7) mret / sret 重定向
    // =====================================================================
    head_tag = 8'd40; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd40, 39'h7000, 5'd1, 9'd1, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b1, 1'b0, 1'b0, 32'h3020_0073, 5'd0, 2'd3);
    c0 = n_xret;
    #0.1;
    chk(xret_valid === 1'b1 && xret_sret === 1'b0, "mret: valid");
    chk(xret_redirect_pc === 39'h8000_0100, "mret: redirect mepc");
    chk(xret_tag === 8'd40 && xret_br_id === 2'd3, "mret: tag/br_id");
    chk(intr_valid === 1'b0, "mret: no irq same cycle");
    step();
    clear();
    step();
    chk(n_xret - c0 == 1, "mret: one pulse");

    head_tag = 8'd41; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd41, 39'h7004, 5'd1, 9'd1, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b1, 1'b0, 32'h1020_0073, 5'd0, 2'd0);
    #0.1;
    chk(xret_valid === 1'b1 && xret_sret === 1'b1, "sret: sret flag");
    step();
    clear();
    step();

    // 异常与 xret 同拍：异常胜
    head_tag = 8'd42; ret_num = 3'd0; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd42, 39'h7008, 5'd1, 9'd1, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b1, 1'b0, 1'b0, 32'h3020_0073, 5'd0, 2'd0);
    exc_commit = 1'b1; exc_lane = 3'd0; exc_pc = 39'h7008; exc_cause = 5'd2;
    #0.1;
    chk(exc_valid === 1'b1 && xret_valid === 1'b0, "exc beats mret");
    step();
    clear();
    step();

    // =====================================================================
    // 8) sfence.vma
    // =====================================================================
    head_tag = 8'd50; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd50, 39'h7100, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_SFENCE, 5'd0, 2'd0);
    sfence_va = 39'h0abc_0000; sfence_asid = 16'h00aa;
    next_pc = 39'h7104;
    c0 = n_sfence;
    #0.1;
    chk(sfence_valid === 1'b1, "sfence: pulse");
    chk(sfence_all === 1'b1, "sfence: rs1=rs2=0 all");
    chk(sfence_va_o === 39'h0abc_0000 && sfence_asid_o === 16'h00aa, "sfence: va/asid");
    chk(sfence_pc === 39'h7104, "sfence: refetch pc");
    step();
    clear();
    step();
    chk(n_sfence - c0 == 1, "sfence: one pulse");

    head_tag = 8'd51; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd51, 39'h7108, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_SFENCE_R, 5'd0, 2'd0);
    #0.1;
    chk(sfence_valid === 1'b1 && sfence_all === 1'b0, "sfence: rs1!=0 not all");
    step();
    clear();
    step();

    // =====================================================================
    // 9) fence.i：只刷新前端，不截断 ROB
    // =====================================================================
    head_tag = 8'd60; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd60, 39'h7200, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_FENCE_I, 5'd0, 2'd0);
    irq_valid = 1'b1;
    c0 = n_fi;
    #0.1;
    chk(fence_i_valid === 1'b1, "fence.i: pulse");
    chk(fence_i_pc === 39'h7204, "fence.i: refetch pc = pc+4");
    chk(intr_valid === 1'b0, "fence.i: irq waits one cycle");
    chk(commit_num === 3'd1, "fence.i: retires");
    step();
    chk(ret_ready === 1'b0, "fence.i: holds ROB until flush ack");
    step();
    chk(ret_ready === 1'b1, "fence.i: hold released after ack");
    clear();
    step();
    chk(n_fi - c0 == 1, "fence.i: one pulse");

    // =====================================================================
    // 10) ROB 空时中断：epc = pcgen 当前 PC，计数器不动
    // =====================================================================
    ret_valid = '0; ret_num = 3'd0; head_tag = 8'd70;
    irq_valid = 1'b1; next_pc = 39'h7fff_fff0;
    #0.1;
    chk(intr_valid === 1'b1, "irq: taken on empty ROB");
    chk(intr_epc === 39'h7fff_fff0, "irq: pcgen pc");
    chk(commit_valid === 1'b0 && instret_valid === 1'b0, "irq: no counter increment");
    chk(intr_tag === 8'd69, "irq: base = head-1");
    step();
    clear();
    step();

    // =====================================================================
    // 11) 未提交 lane 不产生 CSR/计数/store
    // =====================================================================
    head_tag = 8'd80; ret_num = 3'd0; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd80, 39'h7300, 5'd5, 9'd5, 1'b1, 7'd9,
                      1'b1, 12'h300, 1'b0, 1'b0, 1'b0, 32'h3000_2073, 5'd0, 2'd0);
    csr_req   = 1'b1;
    #0.1;
    chk(csr_commit_valid === 1'b0, "lane0 invalid: no csr");
    chk(sq_cmt_valid === 4'b0000, "lane0 invalid: no store");
    chk(commit_valid === 1'b0, "lane0 invalid: no commit");

    // =====================================================================
    // 12) N-05：fence 动作由 ROB 的 is_fence 门控，inst 只选子类
    // =====================================================================
    // 12a is_fence=0 + fence.i 编码 → 不产生 fence.i 脉冲（inst 噪声不成动作）
    head_tag = 8'd90; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd90, 39'h7400, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_FENCE_I, 5'd0, 2'd0);
    c0 = n_fi;
    #0.1;
    chk(fence_i_valid === 1'b0, "n05: fence.i inst without is_fence is inert");
    chk(commit_num === 3'd1, "n05: inert fence still retires");
    step();
    clear();
    step();
    chk(n_fi - c0 == 0, "n05: no fence.i pulse");

    // 12b is_fence=0 + sfence.vma 编码 → 不产生 sfence 脉冲
    head_tag = 8'd91; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd91, 39'h7404, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_SFENCE, 5'd0, 2'd0);
    c0 = n_sfence;
    #0.1;
    chk(sfence_valid === 1'b0, "n05: sfence inst without is_fence is inert");
    step();
    clear();
    step();
    chk(n_sfence - c0 == 0, "n05: no sfence pulse");

    // 12c is_fence=1 + fence.i → 脉冲仍正常（门控不放走真动作）
    head_tag = 8'd92; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd92, 39'h7408, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_FENCE_I, 5'd0, 2'd0);
    c0 = n_fi;
    #0.1;
    chk(fence_i_valid === 1'b1 && sfence_valid === 1'b0, "n05: fence.i flag honoured");
    step();
    clear();
    step();
    chk(n_fi - c0 == 1, "n05: exactly one fence.i pulse");

    // 12d 两个连续退休组都是 fence.i → 连续两拍脉冲（不合并、不丢）
    c0 = n_fi;
    head_tag = 8'd97; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd97, 39'h740C, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_FENCE_I, 5'd0, 2'd0);
    #0.1;
    chk(fence_i_valid === 1'b1, "fi b2b: first group pulse");
    chk(fence_i_pc === 39'h7410, "fi b2b: first refetch pc = pc+4");
    step();                        // hold 拉起（ack 同拍到达）
    chk(ret_ready === 1'b0, "fi b2b: fence.i holds ROB until ack");
    head_tag = 8'd98;
    ret_entry[0] = mk(8'd98, 39'h7414, 5'd0, 9'd0, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b1, INST_FENCE_I, 5'd0, 2'd0);
    step();                        // hold 已释放：第二组提交
    #0.1;
    chk(fence_i_valid === 1'b1, "fi b2b: second group pulse (not merged)");
    chk(fence_i_pc === 39'h7418, "fi b2b: second refetch pc = pc+4");
    step();
    clear();
    step();
    chk(n_fi - c0 == 2, "fi b2b: two pulses from two retire groups");

    // =====================================================================
    // 13) M-13：CSR 单口在**连续两拍**各提交一条，一条都不能丢
    //     （mtvec/mscratch 不触发强制重取，故无 w1_hold，可背靠背提交）
    // =====================================================================
    c0 = n_csr;
    head_tag = 8'd93; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd93, 39'h7500, 5'd5, 9'd9, 1'b0, 7'd0,
                      1'b1, 12'h305, 1'b0, 1'b0, 1'b0, 32'h3050_9073, 5'd0, 2'd0);
    csr_req   = 1'b1;
    csr_wdata = 64'h1111_2222;
    #0.1;
    chk(csr_commit_valid === 1'b1 && csr_commit_addr === 12'h305, "csr b2b: first addr");
    chk(csr_commit_wdata === 64'h1111_2222, "csr b2b: first wdata");
    chk(csr_flush_valid === 1'b0 && ret_ready === 1'b1, "csr b2b: mtvec needs no hold");
    step();
    // 下一拍直接提交第二条 CSR（ROB 组已前进）
    head_tag = 8'd94; ret_num = 3'd1; ret_valid = 6'h01;
    ret_entry[0] = mk(8'd94, 39'h7504, 5'd0, 9'd10, 1'b0, 7'd0,
                      1'b1, 12'h340, 1'b0, 1'b0, 1'b0, 32'h3400_3073, 5'd0, 2'd0);
    csr_wdata = 64'h3333_4444;
    #0.1;
    chk(csr_commit_valid === 1'b1 && csr_commit_addr === 12'h340, "csr b2b: second addr");
    chk(csr_commit_wdata === 64'h3333_4444, "csr b2b: second wdata");
    chk(csr_commit_rd_is_x0 === 1'b1, "csr b2b: second rd is x0");
    step();
    clear();
    step();
    chk(n_csr - c0 == 2, "csr b2b: both CSRs committed, none lost");

    // =====================================================================
    // 14) M-13：CSR 在组内 lane1（[ALU, CSR]）——用该 lane 自己的 csr_addr
    //     提交，不被 head lane 覆盖；单口只提交一条
    // =====================================================================
    c0 = n_csr;
    head_tag = 8'd95; ret_num = 3'd2; ret_valid = 6'h03;
    ret_entry[0] = mk(8'd95, 39'h7600, 5'd1, 9'd1, 1'b0, 7'd0,
                      1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    ret_entry[1] = mk(8'd96, 39'h7604, 5'd7, 9'd11, 1'b0, 7'd0,
                      1'b1, 12'h305, 1'b0, 1'b0, 1'b0, 32'h3050_9073, 5'd0, 2'd0);
    csr_req   = 1'b1;
    csr_wdata = 64'h5555_6666;
    #0.1;
    chk(csr_commit_valid === 1'b1, "csr lane1: committed once");
    chk(csr_commit_addr === 12'h305, "csr lane1: own addr (not head lane)");
    chk(csr_commit_wdata === 64'h5555_6666, "csr lane1: wdata passes");
    chk(commit_num === 3'd2 && instret_num === 3'd2, "csr lane1: both lanes retire");
    step();
    clear();
    step();
    chk(n_csr - c0 == 1, "csr lane1: exactly one CSR write");

    // =====================================================================
    // 15) load 提交：一组 3 条 load → 逐拍上报，程序序、恰好各一次
    // =====================================================================
    ld_got.delete();
    head_tag = 8'd100; ret_num = 3'd5; ret_valid = 6'h3F;
    for (int l = 0; l < 6; l++) begin
      ret_entry[l] = mk(8'(100+l), 39'h8000 + 39'(l*4), 5'(l+1), 9'(l+10),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    end
    ret_entry[0].is_load = 1'b1;
    ret_entry[2].is_load = 1'b1;
    ret_entry[4].is_load = 1'b1;
    #0.1;
    chk(ld_cmt_valid === 1'b0, "ldcmt: queue empty before push");
    chk(ret_ready === 1'b1, "ldcmt: room for the group");
    step();                        // posedge：组内 3 条入队
    clear();                       // 同一组不得重复入队（ROB 会前进到下一组）
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd100, "ldcmt: lane0 tag first");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd102, "ldcmt: lane2 tag second");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd104, "ldcmt: lane4 tag third");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b0, "ldcmt: drained after 3 tags");
    step();
    chk(ld_got.size() == 3, "ldcmt: exactly 3 reports");
    chk(ld_got_idx(8'd100) == 0 && ld_got_idx(8'd102) == 1 && ld_got_idx(8'd104) == 2,
        "ldcmt: program order, no duplicate");

    // =====================================================================
    // 16) 背靠背两组 + ROB 环绕（254/255 → 0/1）：不丢、不重、不串序
    // =====================================================================
    ld_got.delete();
    head_tag = 8'd254; ret_num = 3'd3; ret_valid = 6'h07;
    for (int l = 0; l < 3; l++) begin
      ret_entry[l] = mk(8'(254+l), 39'h8100 + 39'(l*4), 5'(l+1), 9'(l+40),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
    end
    ret_entry[0].is_load = 1'b1;
    ret_entry[1].is_load = 1'b1;
    #0.1;
    step();                        // posedge：254,255 入队
    // 下一组（wrap）同拍之后立刻给出：背靠背
    head_tag = 8'd0; ret_num = 3'd2; ret_valid = 6'h03;
    for (int l = 0; l < 2; l++) begin
      ret_entry[l] = mk(8'(l), 39'h8200 + 39'(l*4), 5'(l+1), 9'(l+50),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
      ret_entry[l].is_load = 1'b1;
    end
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd254, "wrap: first tag 254");
    chk(ret_ready === 1'b1, "wrap: room for second group");
    step();                        // posedge：出 254，进 0/1
    clear();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd255, "wrap: second tag 255");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd0, "wrap: third tag 0 (wrapped)");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd1, "wrap: fourth tag 1");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b0, "wrap: drained");
    step();
    chk(ld_got.size() == 4, "wrap: exactly 4 reports");
    chk(ld_got_idx(8'd254) == 0 && ld_got_idx(8'd255) == 1 &&
        ld_got_idx(8'd0) == 2 && ld_got_idx(8'd1) == 3, "wrap: order preserved");

    // =====================================================================
    // 17) 被杀的 load 不上报；flush（异常）不丢已提交 load 的报告
    //     lane0..3 全是 load，异常在 lane2 ⇒ 只有 lane0/1 提交并上报
    // =====================================================================
    ld_got.delete();
    head_tag = 8'd150; ret_num = 3'd2; ret_valid = 6'h0F;
    for (int l = 0; l < 4; l++) begin
      ret_entry[l] = mk(8'(150+l), 39'h8300 + 39'(l*4), 5'(l+1), 9'(l+60),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
      ret_entry[l].is_load = 1'b1;
    end
    exc_commit = 1'b1; exc_lane = 3'd2; exc_pc = 39'h8308; exc_cause = 5'd13;
    #0.1;
    chk(exc_valid === 1'b1, "ldcmt/flush: trap fires");
    chk(ld_cmt_valid === 1'b0, "ldcmt/flush: nothing pending yet");
    step();                        // posedge：150,151 入队；w1_hold 拉起
    clear(); exc_commit = 1'b0;
    #0.1;
    chk(ret_ready === 1'b0, "ldcmt/flush: hold blocks the next group");
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd150,
        "ldcmt/flush: committed load still reported after trap");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b1 && ld_cmt_tag === 8'd151,
        "ldcmt/flush: 2nd committed load still reported");
    step();
    #0.1;
    chk(ld_cmt_valid === 1'b0, "ldcmt/flush: drained");
    step();
    chk(ld_got.size() == 2, "ldcmt/flush: only the 2 committed loads");
    chk(ld_got_idx(8'd152) == -1, "ldcmt/flush: exceptional lane never reported");
    chk(ld_got_idx(8'd153) == -1, "ldcmt/flush: younger lane never reported");
    chk(ret_ready === 1'b1, "ldcmt/flush: hold released");

    // =====================================================================
    // 18) 队列反压：连续两组各 6 条 load → 第三组被挡；12 个 tag 全部不丢
    // =====================================================================
    ld_got.delete();
    head_tag = 8'd160; ret_num = 3'd6; ret_valid = 6'h3F;
    for (int l = 0; l < 6; l++) begin
      ret_entry[l] = mk(8'(160+l), 39'h8400 + 39'(l*4), 5'(l+1), 9'(l+70),
                        1'b0, 7'd0, 1'b0, 12'd0, 1'b0, 1'b0, 1'b0, INST_NOP, 5'd0, 2'd0);
      ret_entry[l].is_load = 1'b1;
    end
    #0.1;
    chk(ret_ready === 1'b1, "ldq: room for 6 loads");
    step();                        // posedge：6 条入队
    head_tag = 8'd166;             // 第二组（背靠背）
    #0.1;
    chk(ret_ready === 1'b1, "ldq: still room (<=10 pending)");
    step();                        // posedge：出 1 进 6 → 11
    head_tag = 8'd172;             // 第三组：应被挡住
    #0.1;
    chk(ret_ready === 1'b0, "ldq: backpressure when the queue is nearly full");
    ret_num = 3'd0;                // ret_ready=0 ⇒ ROB 本拍 commit_n = 0
    step();
    for (int i = 0; i < 20; i++) step();
    chk(ld_got.size() == 12, "ldq: all 12 tags reported, none lost");
    for (int i = 0; i < 12; i++) begin
      chk(ld_got.size() > i && ld_got[i] === 8'(160 + i), "ldq: FIFO order");
    end
    chk(ld_cmt_valid === 1'b0, "ldq: drained");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #200000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
