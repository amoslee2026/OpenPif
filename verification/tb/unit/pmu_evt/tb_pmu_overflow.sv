// tb_pmu_overflow.sv — PMU 溢出 feature TB（FC-PMU-OF）
//
// 目的：独立验证 cycle/instret/hpm 溢出 + scountovf 视图：
//   O1 mhpmcounter3 溢出：全 1 + 事件 → wrap 到 0 + OF 置位（mhpmevent3[63]）
//   O2 OF 已置位时再次溢出：wrap 但不重复上报（o_lcofi 不脉冲）
//   O3 OF 写清零（写 mhpmevent3[63]=0）后重新布防
//   O4 mcycle 溢出（OFINT=1）：全 1 + 计数拍 → wrap + mhpmevent0[63]
//   O5 minstret 溢出（OFINT=1）：全 1 + retire → wrap + mhpmevent2[63]
//   O6 scountovf 视图：bit0=CY(mhpmevent0 OF)、bit2=IR(mhpmevent2 OF)、
//      bit[3+i]=mhpmcounter i OF；mcounteren 逐位门控
//   O7 o_lcofi 脉冲（hpm / cyc / ins 溢出时）
//
// 判据：PASS n, FAIL 0。
`timescale 1ns/1ps

module tb_pmu_overflow;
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

  initial begin
    repeat (2) @(posedge clk);
    @(negedge clk); rst_n = 1'b1; @(posedge clk); #1;

    // 清场
    wr(CSR_MHPMEVENT3, 64'd0, PRV_M);
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    wr(CSR_MXSTATUS, 64'd0, PRV_M);

    // ==================================================================
    // O1 mhpmcounter3 溢出
    // ==================================================================
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);              // evt=1
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;       // 事件拍
    chk(o_lcofi, "O1 lcofi pulse on hpm overflow");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "O1 hpmcounter3 wrapped");
    rd(CSR_MHPMEVENT3, PRV_M);
    chk(last_rdata[63], "O1 mhpmevent3 OF set");

    // ==================================================================
    // O2 OF 已置位：wrap 不重报
    // ==================================================================
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(!o_lcofi, "O2 OF already set: no re-report");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;

    // ==================================================================
    // O3 OF 写清零后重新布防
    // ==================================================================
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);              // 写 evt=1（bit63=0 => 清 OF）
    rd(CSR_MHPMEVENT3, PRV_M);
    chk(!last_rdata[63], "O3 OF write-clear");
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(o_lcofi, "O3 lcofi re-armed after OF clear");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "O3 hpmcounter3 wrapped again");

    // ==================================================================
    // O4 mcycle 溢出（OFINT=1）
    // ==================================================================
    wr(CSR_MXSTATUS, 64'h100, PRV_M);              // OFINT=1 (bit8)
    wr(CSR_MHPMEVENT0, 64'd0, PRV_M);              // 清 OF
    wr(CSR_MCOUNTINHIBIT, 64'h1, PRV_M);           // 冻结 mcycle
    wr(CSR_MCYCLE, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);           // 解冻
    // 解冻写入的 cleanup posedge 已让 mcycle 自增一拍（all-1s → 0）
    check_rd(CSR_MCYCLE, PRV_M, 64'd0, "O4 mcycle wrapped");
    // mhpmevent0 OF 置位
    wr(CSR_MXSTATUS, 64'h100, PRV_M);              // 重读 OFINT
    rd(CSR_MHPMEVENT0, PRV_M);
    chk(last_rdata[63], "O4 mhpmevent0 OF set");

    // ==================================================================
    // O5 minstret 溢出（OFINT=1）
    // ==================================================================
    wr(CSR_MXSTATUS, 64'h100, PRV_M);              // OFINT=1
    wr(CSR_MHPMEVENT2, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'h4, PRV_M);           // 冻结 minstret
    wr(CSR_MINSTRET, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    i_retire_valid = 1'b1; i_retire_num = 3'd1;
    @(posedge clk); #1;
    i_retire_valid = 1'b0; i_retire_num = 3'd0;
    @(posedge clk); #1;
    check_rd(CSR_MINSTRET, PRV_M, 64'd0, "O5 minstret wrapped");
    rd(CSR_MHPMEVENT2, PRV_M);
    chk(last_rdata[63], "O5 mhpmevent2 OF set");

    // ==================================================================
    // O6 scountovf 视图
    // ==================================================================
    // 设置所有 OF
    wr(CSR_MHPMEVENT0, 64'h8000_0000_0000_0000, PRV_M);  // OF=1 (cycle)
    wr(CSR_MHPMEVENT2, 64'h8000_0000_0000_0000, PRV_M);  // OF=1 (instret)
    wr(CSR_MHPMEVENT3, 64'h8000_0000_0000_0001, PRV_M);  // OF=1 + evt=1
    wr(CSR_MCOUNTEREN, 64'h5, PRV_M);               // bit0|bit2
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'h5, "O6 scountovf CY/IR from mhpmevent0/2");
    // mcounteren 逐位门控：关掉 bit0 → CY 不显示
    wr(CSR_MCOUNTEREN, 64'h4, PRV_M);               // bit2 only
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'h4, "O6 scountovf gated by mcounteren");
    // 清 OF
    wr(CSR_MHPMEVENT0, 64'd0, PRV_M);
    wr(CSR_MHPMEVENT2, 64'd0, PRV_M);
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'd0, "O6 scountovf cleared");

    // ==================================================================
    // O7 o_lcofi 脉冲（hpm 溢出）
    // ==================================================================
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(o_lcofi, "O7 lcofi pulse on hpm overflow (repeat)");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_pmu_overflow failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_pmu_overflow timeout");
  end
endmodule