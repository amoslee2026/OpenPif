// tb_fe_sfence_lpe.sv — sfence/satp 失效 + mhint.LPE 门控 feature TB
//
// FC-FE-SFENCE: sfence.vma / satp 写脉冲使 loop buffer 整体失效。
//   驱动方式：openpif_fetch_top 的 `fe_sfence_flush_i` 参与 `loop_invalidate`，
//   等价于 `invalidate_i`。TB 直接驱动 loopbuf 的 `invalidate_i`（与 fetch_top 内
//   的 `loop_invalidate = fe_fence_i_flush_i | trap_redirect_valid_i | fe_sfence_flush_i`
//   等效——sfence flush 只是其中一个 OR 分支）。
//
// FC-FE-LPE: mhint[0] (LPE) 可写且门控 loop buffer。
//   CSR 写 CSR_MHINT -> o_mhint[0] -> fetch_top.fe_mhint_lpe_i -> loopbuf.lpe_en_i。
//   TB 直接驱动 loopbuf 的 `lpe_en_i`（与 fetch_top 的接线等效）。
//
// 覆盖：
//   F1 sfence invalidate：填充体→arm→sfence invalidate→disarm（hit=0）
//   F2 sfence invalidate 后重新填充→再 arm
//   F3 LPE=0：体已 arm，但 hit=0 + 下一拍 disarm
//   F4 LPE=0→1 恢复：re-arm 后重新命中
//   F5 LPE 写 CSR 验证：CSR_MHINT 写入→o_mhint[0] 回读
//
// 判据：PASS n, FAIL 0。
`timescale 1ns/1ps

module tb_fe_sfence_lpe;
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  int pass_cnt = 0, fail_cnt = 0;
  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  // ---- DUT ports (loopbuf + csr) ----
  logic fill_valid;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_pc;
  logic [LOOP_WR_PORTS-1:0][31:0]     fill_inst;
  logic [LOOP_WR_PORTS-1:0][1:0]      fill_len;
  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_next_pc;
  logic [LOOP_WR_PORTS-1:0]           fill_is_branch;
  logic [2:0]                         fill_cnt;
  logic                               fill_last;
  logic [VA_W-1:0]                    fill_base_pc;
  logic                               fill_abort;

  logic lpe_en;
  logic invalidate;
  logic redirect_valid;
  logic [VA_W-1:0] redirect_pc;
  logic jump_valid;
  logic [VA_W-1:0] jump_pc;

  logic [VA_W-1:0] fetch_pc;
  logic rd_advance;

  logic hit;
  logic [LOOP_RD_PORTS-1:0] hit_valid;
  logic [3:0]               hit_cnt;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_pc;
  logic [LOOP_RD_PORTS-1:0][31:0]     hit_inst;
  logic [LOOP_RD_PORTS-1:0][1:0]      hit_len;
  logic [LOOP_RD_PORTS-1:0][5:0]      hit_dec;
  logic [LOOP_RD_PORTS-1:0][1:0]      hit_uopc;
  logic [LOOP_RD_PORTS-1:0]           hit_lastlane;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_next_pc;
  logic hit_last;
  logic [VA_W-1:0] backedge_pc;
  logic armed;
  logic [7:0]       body_len;
  logic [VA_W-1:0] body_base_pc;
  logic overflow;

  // CSR ports
  logic        i_commit_valid = 1'b0;
  logic [11:0] i_commit_addr  = 12'd0;
  csr_op_e    i_commit_op     = CSR_NOP;
  logic [63:0] i_commit_wdata = 64'd0;
  logic        i_commit_rd_is_x0 = 1'b0;
  logic [1:0]  i_prv = PRV_M;
  logic        i_ext_hit = 1'b0;
  logic [63:0] i_ext_rdata = 64'd0;
  logic        i_ext_illegal = 1'b0;
  logic        i_trap_valid = 1'b0;
  logic        i_trap_intr = 1'b0;
  logic        i_trap_to_s = 1'b0;
  logic [4:0]  i_trap_cause = 5'd0;
  logic [63:0] i_trap_tval = 64'd0;
  logic [VA_W-1:0] i_trap_pc_v = '0;
  logic        i_xret_valid = 1'b0;
  logic        i_xret_sret = 1'b0;
  logic [16:0] i_irq_src = '0;
  logic [63:0] i_mtime = 64'h0;
  logic [63:0] i_evt_pulse = 64'd0;
  logic        i_retire_valid = 1'b0;
  logic [2:0]  i_retire_num = 3'd0;
  logic [VA_W-1:0] i_retire_pc = '0;
  logic        i_pmu_stop = 1'b0;
  logic        i_fp_dirty = 1'b0;
  logic        i_fp_flags_we = 1'b0;
  logic [4:0]  i_fp_flags = '0;
  logic        i_dbg_mode = 1'b0;
  logic        i_dbg_entry = 1'b0;
  logic [3:0]  i_dbg_entry_cause = 4'd0;
  logic [VA_W-1:0] i_dbg_entry_pc = '0;
  logic [1:0]  i_dbg_entry_prv = PRV_M;
  logic [63:0] i_dbg_mstatus = 64'd0;
  logic [HART_ID_W-1:0] i_hart_id = '0;

  logic [63:0] csr_rdata;
  logic        csr_hit, csr_illegal;
  csr_ill_e    csr_ill_kind;
  csr_state_t  csr_state;
  logic [63:0] csr_mstatus, csr_misa, csr_mtvec, csr_mepc, csr_mcause, csr_mtval;
  logic [63:0] csr_medeleg, csr_mideleg, csr_mie, csr_mip;
  logic [63:0] csr_mcounteren, csr_scounteren, csr_satp, csr_mxstatus, csr_mhint;
  logic [63:0] csr_menvcfg;
  logic [63:0] csr_stvec, csr_sepc, csr_scause, csr_stval;
  logic [63:0] csr_mcycle, csr_minstret, csr_mcountinhibit;
  logic [4:0]  csr_fflags;
  logic [2:0]  csr_frm;
  logic [63:0] csr_mcor_pulse;
  logic        csr_irq_valid, csr_irq_to_s, csr_irq_pending, csr_lcofi;
  logic [4:0]  csr_irq_code;
  logic [63:0] csr_dcsr, csr_dpc, csr_dscratch0, csr_dscratch1;
  logic        csr_ebreak_en, csr_dbg_step, csr_dbg_stepie, csr_dbg_stopcount;
  logic        csr_dbg_mprven;
  logic [1:0]  csr_dbg_prv, csr_dbg_mem_prv;

  // ---- loopbuf ----
  openpif_loopbuf u_loopbuf (
      .clk_i(clk), .rst_n_i(rst_n),
      .fill_valid_i(fill_valid), .fill_pc_i(fill_pc), .fill_inst_i(fill_inst),
      .fill_len_i(fill_len), .fill_next_pc_i(fill_next_pc),
      .fill_is_branch_i(fill_is_branch), .fill_cnt_i(fill_cnt),
      .fill_last_i(fill_last), .fill_base_pc_i(fill_base_pc),
      .fill_abort_i(fill_abort),
      .lpe_en_i(lpe_en), .invalidate_i(invalidate),
      .redirect_valid_i(redirect_valid), .redirect_pc_i(redirect_pc),
      .jump_valid_i(jump_valid), .jump_pc_i(jump_pc),
      .fetch_pc_i(fetch_pc), .rd_advance_i(rd_advance),
      .hit_o(hit), .hit_valid_o(hit_valid), .hit_cnt_o(hit_cnt),
      .hit_pc_o(hit_pc), .hit_inst_o(hit_inst), .hit_len_o(hit_len),
      .hit_dec_o(hit_dec), .hit_uopc_o(hit_uopc), .hit_lastlane_o(hit_lastlane),
      .hit_next_pc_o(hit_next_pc), .hit_last_o(hit_last),
      .backedge_pc_o(backedge_pc), .armed_o(armed),
      .body_len_o(body_len), .body_base_pc_o(body_base_pc), .overflow_o(overflow)
  );

  // ---- CSR ----
  openpif_csr u_csr (
      .clk(clk), .rst_n(rst_n),
      .i_commit_valid(i_commit_valid), .i_commit_addr(i_commit_addr),
      .i_commit_op(i_commit_op), .i_commit_wdata(i_commit_wdata),
      .i_commit_rd_is_x0(i_commit_rd_is_x0), .i_prv(i_prv),
      .i_dbg_mode(i_dbg_mode), .i_dbg_entry(i_dbg_entry),
      .i_dbg_entry_cause(i_dbg_entry_cause), .i_dbg_entry_pc(i_dbg_entry_pc),
      .i_dbg_entry_prv(i_dbg_entry_prv), .i_mstatus(i_dbg_mstatus),
      .i_ext_hit(i_ext_hit), .i_ext_rdata(i_ext_rdata), .i_ext_illegal(i_ext_illegal),
      .i_trap_valid(i_trap_valid), .i_trap_intr(i_trap_intr),
      .i_trap_to_s(i_trap_to_s), .i_trap_cause(i_trap_cause),
      .i_trap_tval(i_trap_tval), .i_trap_pc(i_trap_pc_v),
      .i_xret_valid(i_xret_valid), .i_xret_sret(i_xret_sret),
      .i_irq_src(i_irq_src), .i_mtime(i_mtime), .i_evt_pulse(i_evt_pulse),
      .i_retire_valid(i_retire_valid),
      .i_retire_num(i_retire_num), .i_pmu_stop(i_pmu_stop), .i_fp_dirty(i_fp_dirty),
      .i_retire_pc(i_retire_pc),
      .i_hart_id(i_hart_id), .i_vec_dirty(1'b0),
      .i_fp_flags_we(i_fp_flags_we), .i_fp_flags(i_fp_flags),
      .o_rdata(csr_rdata), .o_csr_hit(csr_hit), .o_illegal(csr_illegal),
      .o_ill_kind(csr_ill_kind), .o_state(csr_state),
      .o_dcsr(csr_dcsr), .o_dpc(csr_dpc),
      .o_dscratch0(csr_dscratch0), .o_dscratch1(csr_dscratch1),
      .o_ebreak_en(csr_ebreak_en), .o_dbg_prv(csr_dbg_prv),
      .o_dbg_step(csr_dbg_step), .o_dbg_stepie(csr_dbg_stepie),
      .o_dbg_stopcount(csr_dbg_stopcount), .o_dbg_mprven(csr_dbg_mprven),
      .o_dbg_mem_prv(csr_dbg_mem_prv),
      .o_mstatus(csr_mstatus), .o_misa(csr_misa), .o_mtvec(csr_mtvec),
      .o_mepc(csr_mepc), .o_mcause(csr_mcause), .o_mtval(csr_mtval),
      .o_medeleg(csr_medeleg), .o_mideleg(csr_mideleg), .o_mie(csr_mie), .o_mip(csr_mip),
      .o_mcounteren(csr_mcounteren), .o_scounteren(csr_scounteren), .o_satp(csr_satp),
      .o_menvcfg(csr_menvcfg),
      .o_mxstatus(csr_mxstatus), .o_mhint(csr_mhint), .o_stvec(csr_stvec),
      .o_sepc(csr_sepc), .o_scause(csr_scause), .o_stval(csr_stval),
      .o_mcycle(csr_mcycle), .o_minstret(csr_minstret), .o_mcountinhibit(csr_mcountinhibit),
      .o_fflags(csr_fflags), .o_frm(csr_frm),
      .o_mcor_pulse(csr_mcor_pulse),
      .o_irq_valid(csr_irq_valid), .o_irq_code(csr_irq_code), .o_irq_to_s(csr_irq_to_s),
      .o_irq_pending(csr_irq_pending), .o_lcofi(csr_lcofi)
  );

  // ---- helpers ----
  task automatic fill_body(input int n, input [VA_W-1:0] base, input bit last);
    int sent;
    sent = 0;
    while (sent < n) begin
      int batch;
      batch = (n - sent > LOOP_WR_PORTS) ? LOOP_WR_PORTS : (n - sent);
      fill_valid = 1'b1;
      fill_cnt   = batch[2:0];
      fill_last  = last && (sent + batch == n);
      fill_base_pc = base;
      for (int i = 0; i < LOOP_WR_PORTS; i++) begin
        fill_pc[i]      = base + VA_W'((sent + i) * 4);
        fill_inst[i]    = 32'h0000_0013;
        fill_len[i]     = 2'd0;
        fill_next_pc[i] = base + VA_W'((sent + i) * 4 + 4);
        fill_is_branch[i] = (sent + i == n - 1);
      end
      if (last && sent + batch == n) fill_next_pc[batch-1] = base;
      @(negedge clk);
      fill_valid = 1'b0;
      fill_cnt = 3'd0;
      fill_last = 1'b0;
      @(negedge clk);
      sent = sent + batch;
    end
  endtask

  task automatic csr_wr(input logic [11:0] a, input logic [63:0] d, input logic [1:0] prv);
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = a; i_commit_op = CSR_RW;
    i_commit_wdata = d; i_prv = prv; i_commit_rd_is_x0 = 1'b0;
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP;
    @(posedge clk); #1;
  endtask

  task automatic csr_rd(input logic [11:0] a, input logic [1:0] prv);
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = a; i_commit_op = CSR_NOP;
    i_commit_wdata = 64'd0; i_prv = prv; i_commit_rd_is_x0 = 1'b0;
    #1; #1;  // wait for combinational read
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP;
    @(posedge clk); #1;
  endtask

  initial begin
    // Reset
    rst_n = 1'b0;
    fill_valid = 1'b0; fill_cnt = 3'd0; fill_last = 1'b0; fill_abort = 1'b0;
    fill_base_pc = '0;
    for (int i = 0; i < LOOP_WR_PORTS; i++) begin
      fill_pc[i] = '0; fill_inst[i] = '0; fill_len[i] = '0;
      fill_next_pc[i] = '0; fill_is_branch[i] = '0;
    end
    lpe_en = 1'b1; invalidate = 1'b0;
    redirect_valid = 1'b0; redirect_pc = '0;
    jump_valid = 1'b0; jump_pc = '0;
    fetch_pc = '0; rd_advance = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk); rst_n = 1'b1;
    @(negedge clk);

    // ================================================================
    // F1: sfence invalidate 后 disarm
    // ================================================================
    fill_body(8, 39'h2000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "F1 armed after fill");

    // sfence flush 等价于 invalidate=1 一拍
    invalidate = 1'b1;
    @(negedge clk);
    invalidate = 1'b0;
    @(negedge clk);
    check(armed === 1'b0, "F1 sfence invalidate disarms");

    fetch_pc = 39'h2000;
    #0.1;
    check(hit === 1'b0, "F1 no hit after sfence invalidate");

    // ================================================================
    // F2: sfence invalidate 后重新填充→再 arm
    // ================================================================
    fill_body(8, 39'h2000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "F2 re-armed after fill");
    fetch_pc = 39'h2000;
    #0.1;
    check(hit === 1'b1, "F2 hit after re-fill");

    // ================================================================
    // F3: LPE=0 → hit=0 + disarm
    // ================================================================
    lpe_en = 1'b0;
    #0.1;
    check(hit === 1'b0, "F3 LPE=0 suppresses hit");
    @(negedge clk);
    check(armed === 1'b0, "F3 LPE=0 disarms");

    // ================================================================
    // F4: LPE=1 恢复 → re-fill → 命中
    // ================================================================
    lpe_en = 1'b1;
    fill_body(8, 39'h2000, 1'b1);
    @(negedge clk);
    check(armed === 1'b1, "F4 re-armed after LPE=1 + fill");
    fetch_pc = 39'h2000;
    #0.1;
    check(hit === 1'b1, "F4 hit with LPE=1");

    // ================================================================
    // F5: CSR mhint 写入 → o_mhint[0] 回读
    // ================================================================
    // CSR write: mhint bit0=1 (LPE)
    csr_wr(CSR_MHINT, 64'h1, PRV_M);
    csr_rd(CSR_MHINT, PRV_M);
    // check o_mhint[0] from the state
    check(csr_state.mhint[0] === 1'b1, "F5 mhint[0] (LPE) writable via CSR");

    // Clear LPE, verify it reads 0
    csr_wr(CSR_MHINT, 64'h0, PRV_M);
    csr_rd(CSR_MHINT, PRV_M);
    check(csr_state.mhint[0] === 1'b0, "F5 mhint[0] cleared");

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_fe_sfence_lpe failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_fe_sfence_lpe timeout");
  end
endmodule