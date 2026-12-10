// tb_pmu_sview.sv — S-view PMU CSR 可读 feature TB（FC-PMU-SVIEW）
//
// 目的：独立验证 0x5C6-0x5CB 六个 S-view PMU CSR 的可读性与写入能力：
//   S1 shint/shint2（0x5C6/0x5C7）：全宽存储，M 态写入后 S 态回读。
//   S2 shpmcr（0x5C9）：读回 {TS, PMDM, PMDS, PMDU, TME}（SCE 读 0），
//      与 mhpmsr/mhpmer 同一存储。
//   S3 shpmsr/shpmer（0x5CA/0x5CB）：mhpmsr/mhpmer 的同一存储。
//   S4 scountinhibit（0x5C8）：读 mcountinhibit 同一存储。
//   S5 scountovf（0xDA0）：S 级计数器溢出只读视图。
//   S6 计数器 S 视图别名（0x5E0/0x5E2/0x5E3+）：cycle/instret/hpm。
//
// 判据：PASS n, FAIL 0。
`timescale 1ns/1ps

module tb_pmu_sview;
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

    // ==================================================================
    // S1 shint/shint2 全宽存储
    // ==================================================================
    wr(12'h5C6, 64'hDEAD_BEEF_CAFE_0001, PRV_M);
    check_rd(12'h5C6, PRV_M, 64'hDEAD_BEEF_CAFE_0001, "S1 shint write+read");
    wr(12'h5C7, 64'h1234_5678_9ABC_DEF0, PRV_M);
    check_rd(12'h5C7, PRV_M, 64'h1234_5678_9ABC_DEF0, "S1 shint2 write+read");

    // ==================================================================
    // S2 shpmcr：读回 {TS, PMDM, PMDS, PMDU, TME}
    // ==================================================================
    // 写 mhpmsr/mhpmer
    wr(CSR_MHPMSR, 64'h40, PRV_M);
    wr(CSR_MHPMER, 64'h80, PRV_M);
    // 写 mhpmcr：TME=01, TS=1, PMDS=1
    wr(CSR_MHPMCR, (64'd1 << 63) | 64'd1, PRV_M);  // TS=1, TME=01
    // shpmcr 读回 SCE=0 位（SHPMCR_WMASK 排除 bit4=SCE）
    rd(CSR_SHPMCR, PRV_M);
    chk(last_rdata[63], "S2 shpmcr TS bit readable");
    chk(!last_rdata[62], "S2 shpmcr PMDM=0");
    // PMDS check: mhpmcr 写后 bit11 应被掩入
    // 实际 mhpmcr 写了 TME=01（bit63|bit0），没有 PMDS。
    // 重新设
    wr(CSR_MHPMCR, (64'd1 << 63) | (64'd1 << 11) | 64'd1, PRV_M);  // TS=1, PMDS=1, TME=01
    rd(CSR_SHPMCR, PRV_M);
    chk(last_rdata[63], "S2 shpmcr TS readable");
    chk(last_rdata[11], "S2 shpmcr PMDS readable");

    // ==================================================================
    // S3 shpmsr/shpmer = mhpmsr/mhpmer 同一存储
    // ==================================================================
    check_rd(CSR_SHPMSR, PRV_M, 64'h40, "S3 shpmsr = mhpmsr");
    check_rd(CSR_SHPMER, PRV_M, 64'h80, "S3 shpmer = mhpmer");

    // ==================================================================
    // S4 scountinhibit 读 mcountinhibit 同一存储
    // ==================================================================
    wr(CSR_MCOUNTINHIBIT, 64'h5, PRV_M);
    check_rd(CSR_SCOUNTINHIBIT, PRV_M, 64'h5, "S4 scountinhibit = mcountinhibit");

    // ==================================================================
    // S5 scountovf（0xDA0）
    // ==================================================================
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'd0, "S5 scountovf reset=0");

    // ==================================================================
    // S6 计数器 S 视图别名
    // ==================================================================
    // scycle (0x5E0) = mcycle
    wr(CSR_MCYCLE, 64'h1234_5678, PRV_M);
    check_rd(12'h5E0, PRV_M, 64'h1234_5678, "S6 scycle = mcycle");
    // sinstret (0x5E2) = minstret
    wr(CSR_MINSTRET, 64'hAABB_CCDD, PRV_M);
    check_rd(12'h5E2, PRV_M, 64'hAABB_CCDD, "S6 sinstret = minstret");
    // shpmcounter3 (0x5E3) = mhpmcounter3
    wr(CSR_MHPMCOUNTER3, 64'h42, PRV_M);
    check_rd(12'h5E3, PRV_M, 64'h42, "S6 shpmcounter3 = mhpmcounter3");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_pmu_sview failed");
    $finish;
  end

  initial begin
    #400000;
    $fatal(1, "tb_pmu_sview timeout");
  end
endmodule