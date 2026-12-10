// tb_pmu_gating.sv — PMU 计数门控 feature TB（FC-PMU-TME）
//
// 目的：从 suite 级（tb_csr 的 935 条 check 里散落的 PMU 段）提升到 feature 级——
// 独立例化 openpif_csr，用 i_evt_pulse 驱动 mhpmcounter3，逐项验证：
//   G1 TME=00（正常）：事件命中即计数。
//   G2 TME=01（Trigger/Stop）+ TS=1：计数；TS=0：停。
//   G3 TME=10（Start/End）：i_retire_pc 在 [mhpmsr, mhpmer] 内计数，界外停。
//   G4 TME=11（保留）：恒停。
//   G5 PMDM/PMDS/PMDU 按当前特权停。
//   G6 mhpmevent3 MINH/SINH/UINH（bit62/61/60）按特权停。
//   G7 事件号 [7:6] 越界（bit6=1）不计数。
//   G8 i_pmu_stop 全局停。
//
// 判据：PASS n, FAIL 0。
`timescale 1ns/1ps

module tb_pmu_gating;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT 输入 ----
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
  logic [VA_W-1:0] i_trap_pc = '0;
  logic        i_xret_valid = 1'b0;
  logic        i_xret_sret = 1'b0;
  logic [16:0] i_irq_src = '0;
  logic [63:0] i_mtime = 64'h1234_5678_9ABC_DEF0;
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

  // ---- DUT 输出 ----
  logic [63:0] o_rdata;
  logic        o_csr_hit, o_illegal;
  csr_ill_e    o_ill_kind;
  csr_state_t  o_state;
  logic [63:0] o_mstatus, o_misa, o_mtvec, o_mepc, o_mcause, o_mtval;
  logic [63:0] o_medeleg, o_mideleg, o_mie, o_mip;
  logic [63:0] o_mcounteren, o_scounteren, o_satp, o_mxstatus, o_mhint;
  logic [63:0] o_menvcfg;
  logic [63:0] o_stvec, o_sepc, o_scause, o_stval;
  logic [63:0] o_mcycle, o_minstret, o_mcountinhibit;
  logic [4:0]  o_fflags;
  logic [2:0]  o_frm;
  logic [63:0] o_mcor_pulse;
  logic        o_irq_valid, o_irq_to_s, o_irq_pending, o_lcofi;
  logic [4:0]  o_irq_code;
  logic [63:0] o_dcsr, o_dpc, o_dscratch0, o_dscratch1;
  logic        o_ebreak_en, o_dbg_step, o_dbg_stepie, o_dbg_stopcount;
  logic        o_dbg_mprven;
  logic [1:0]  o_dbg_prv, o_dbg_mem_prv;

  openpif_csr dut (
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
      .i_trap_tval(i_trap_tval), .i_trap_pc(i_trap_pc),
      .i_xret_valid(i_xret_valid), .i_xret_sret(i_xret_sret),
      .i_irq_src(i_irq_src), .i_mtime(i_mtime), .i_evt_pulse(i_evt_pulse),
      .i_retire_valid(i_retire_valid),
      .i_retire_num(i_retire_num), .i_pmu_stop(i_pmu_stop), .i_fp_dirty(i_fp_dirty),
      .i_retire_pc(i_retire_pc),
      .i_hart_id(i_hart_id),
      .i_vec_dirty(1'b0),
      .i_fp_flags_we(i_fp_flags_we), .i_fp_flags(i_fp_flags),
      .o_rdata(o_rdata), .o_csr_hit(o_csr_hit), .o_illegal(o_illegal),
      .o_ill_kind(o_ill_kind), .o_state(o_state),
      .o_dcsr(o_dcsr), .o_dpc(o_dpc),
      .o_dscratch0(o_dscratch0), .o_dscratch1(o_dscratch1),
      .o_ebreak_en(o_ebreak_en), .o_dbg_prv(o_dbg_prv),
      .o_dbg_step(o_dbg_step), .o_dbg_stepie(o_dbg_stepie),
      .o_dbg_stopcount(o_dbg_stopcount), .o_dbg_mprven(o_dbg_mprven),
      .o_dbg_mem_prv(o_dbg_mem_prv),
      .o_mstatus(o_mstatus), .o_misa(o_misa), .o_mtvec(o_mtvec),
      .o_mepc(o_mepc), .o_mcause(o_mcause), .o_mtval(o_mtval),
      .o_medeleg(o_medeleg), .o_mideleg(o_mideleg), .o_mie(o_mie), .o_mip(o_mip),
      .o_mcounteren(o_mcounteren), .o_scounteren(o_scounteren), .o_satp(o_satp),
      .o_menvcfg(o_menvcfg),
      .o_mxstatus(o_mxstatus), .o_mhint(o_mhint), .o_stvec(o_stvec),
      .o_sepc(o_sepc), .o_scause(o_scause), .o_stval(o_stval),
      .o_mcycle(o_mcycle), .o_minstret(o_minstret), .o_mcountinhibit(o_mcountinhibit),
      .o_fflags(o_fflags), .o_frm(o_frm),
      .o_mcor_pulse(o_mcor_pulse),
      .o_irq_valid(o_irq_valid), .o_irq_code(o_irq_code), .o_irq_to_s(o_irq_to_s),
      .o_irq_pending(o_irq_pending), .o_lcofi(o_lcofi)
  );

  logic [63:0] last_rdata;
  task automatic access(input logic [11:0] a, input csr_op_e op,
                        input logic [63:0] d, input logic [1:0] prv);
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = a; i_commit_op = op;
    i_commit_wdata = d; i_prv = prv; i_commit_rd_is_x0 = 1'b0;
    #1; last_rdata = o_rdata;
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP; i_commit_rd_is_x0 = 1'b0;
    @(posedge clk); #1;
  endtask

  task automatic wr(input logic [11:0] a, input logic [63:0] d, input logic [1:0] prv);
    access(a, CSR_RW, d, prv);
  endtask

  task automatic rd(input logic [11:0] a, input logic [1:0] prv);
    access(a, CSR_NOP, 64'd0, prv);
  endtask

  task automatic check_rd(input logic [11:0] a, input logic [1:0] prv,
                          input logic [63:0] exp, input string nm);
    rd(a, prv);
    chk(last_rdata == exp, nm);
  endtask

  // 事件脉冲 N 拍（bit1 = PE 事件 1）
  task automatic pulse_n(input int n);
    for (int i = 0; i < n; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
  endtask

  initial begin
    // 复位
    repeat (2) @(posedge clk);
    @(negedge clk); rst_n = 1'b1; @(posedge clk); #1;

    // 清场：事件号 1、mhpmcr=0、mcountinhibit=0
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);

    // ==================================================================
    // G1 TME=00：事件命中即计数
    // ==================================================================
    wr(CSR_MHPMCR, 64'd0, PRV_M);           // TME=00
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(4);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd4, "G1 TME=00 counts 4 events");

    // ==================================================================
    // G2 TME=01（Trigger/Stop）+ TS
    // ==================================================================
    wr(CSR_MHPMCR, (64'd1 << 63) | 64'd1, PRV_M);  // TS=1, TME=01
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(3);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "G2 TME=01 TS=1 counts");
    wr(CSR_MHPMCR, 64'd1, PRV_M);                   // TS=0, TME=01
    pulse_n(3);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "G2 TME=01 TS=0 stops");

    // ==================================================================
    // G3 TME=10（Start/End）
    // ==================================================================
    wr(CSR_MHPMSR, 64'h40, PRV_M);
    wr(CSR_MHPMER, 64'h80, PRV_M);
    wr(CSR_MHPMCR, 64'd2, PRV_M);                   // TME=10
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    i_retire_pc = 64'h60;                          // 区间内
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G3 S/E in-range counts");
    i_retire_pc = 64'h40;                          // 下界（闭区间）
    pulse_n(1);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "G3 S/E lower bound inclusive");
    i_retire_pc = 64'h81;                          // 区间外
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "G3 S/E out-range stops");
    i_retire_pc = 64'h0;

    // ==================================================================
    // G4 TME=11（保留）恒停
    // ==================================================================
    wr(CSR_MHPMCR, (64'd1 << 63) | 64'd3, PRV_M);  // TS=1, TME=11
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G4 TME=11 never counts");

    // ==================================================================
    // G5 PMD：PMDM/PMDS/PMDU 按特权停
    // ==================================================================
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMSR, 64'd0, PRV_M);
    wr(CSR_MHPMER, 64'd0, PRV_M);
    // PMDM=1, i_prv=M
    wr(CSR_MHPMCR, 64'd8192, PRV_M);               // PMDM=bit13
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G5 PMDM stops M-mode count");
    // PMDS=1, i_prv=M（不应停）
    wr(CSR_MHPMCR, 64'd2048, PRV_M);               // PMDS=bit11
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G5 PMDS: M still counts");
    // PMDU=1, i_prv=M（不应停）
    wr(CSR_MHPMCR, 64'd1024, PRV_M);               // PMDU=bit10
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G5 PMDU: M still counts");
    // 清 PMD
    wr(CSR_MHPMCR, 64'd0, PRV_M);

    // PMDS=1, i_prv=S（应停）
    wr(CSR_MHPMCR, 64'd2048, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    i_prv = PRV_S;
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G5 PMDS stops S-mode count");
    i_prv = PRV_M;
    wr(CSR_MHPMCR, 64'd0, PRV_M);

    // ==================================================================
    // G6 INH：mhpmevent3 MINH/SINH/UINH 按特权停
    // ==================================================================
    // MINH=1 (bit62), i_prv=M
    wr(CSR_MHPMEVENT3, 64'h4000_0000_0000_0001, PRV_M); // MINH|evt1
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G6 MINH stops M count");
    // SINH=1 (bit61), i_prv=M（不应停）
    wr(CSR_MHPMEVENT3, 64'h2000_0000_0000_0001, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G6 SINH: M still counts");
    // SINH=1, i_prv=S（应停）
    i_prv = PRV_S;
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G6 SINH stops S count");
    i_prv = PRV_M;
    // 清
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);

    // ==================================================================
    // G7 事件号 [7:6] 越界（bit6=1）
    // ==================================================================
    wr(CSR_MHPMEVENT3, 64'h41, PRV_M);              // evt=0x41, bit6=1
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G7 evt 0x41 out of bus width");
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);

    // ==================================================================
    // G8 i_pmu_stop 全局停
    // ==================================================================
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    @(negedge clk); i_pmu_stop = 1'b1; i_evt_pulse = 64'h2; @(posedge clk);
    @(negedge clk); i_pmu_stop = 1'b0; i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "G8 i_pmu_stop stops count");
    // 停后恢复
    pulse_n(2);
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "G8 count resumes after stop");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_pmu_gating failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_pmu_gating timeout");
  end
endmodule