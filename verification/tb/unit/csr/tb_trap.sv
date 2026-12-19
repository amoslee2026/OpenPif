// tb_trap.sv — openpif_trap 单元 TB
//
// 覆盖
//   - ecall 按当前特权导出 cause 8/9/11；
//   - 同步异常优先于中断；异常 epc = 异常指令 PC，中断 epc = 下一条 PC；
//   - medeleg 委托：S/U 异常进 S（sepc/scause/stval 目标），M 态异常不降级，
//     cause 3/11 即使 medeleg 置位也不委托；
//   - mtvec/stvec：MODE=0 直通、MODE=1 中断加 4×code、异常恒 Base；
//   - mtval：中断强制 0、非法指令填指令码、ecall/ebreak 填 0；
//   - mret/sret 目标 PC、特权恢复；mret 仅 M、sret 仅 S、TSR/TW 限制；
//   - WFI：进入/唤醒/o_sleep，TW=1 时 S 态非法、U 态非法；
//   - epc 16 位对齐。
//
// 判据：TB trap: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_trap;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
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
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic        i_exc_valid = 1'b0;
  logic [4:0]  i_exc_cause = 5'd0;
  logic [63:0] i_exc_tval = 64'd0;
  logic [VA_W-1:0] i_exc_pc = '0;
  logic [VA_W-1:0] i_next_pc = '0;
  logic        i_ecall_exec = 1'b0;
  logic        i_ebreak_exec = 1'b0;
  logic        i_mret_exec = 1'b0;
  logic        i_sret_exec = 1'b0;
  logic        i_wfi_exec = 1'b0;
  logic        i_sfence_illegal = 1'b0;
  logic [31:0] i_inst = 32'h0000_0073;
  logic        i_irq_valid = 1'b0;
  logic        i_irq_to_s = 1'b0;
  logic [4:0]  i_irq_code = 5'd0;
  logic        i_irq_pending = 1'b0;
  logic        i_dbg_req = 1'b0;
  logic [63:0] i_mstatus = 64'd0;
  logic [63:0] i_mtvec = 64'd0;
  logic [63:0] i_stvec = 64'd0;
  logic [63:0] i_mepc = 64'd0;
  logic [63:0] i_sepc = 64'd0;
  logic [63:0] i_medeleg = 64'd0;

  logic [1:0]  o_prv;
  logic        o_trap_valid, o_trap_intr, o_trap_to_s;
  logic [4:0]  o_trap_cause;
  logic [63:0] o_trap_tval;
  logic [VA_W-1:0] o_trap_epc;
  logic [63:0] o_trap_vector;
  logic        o_trap_flush;
  logic        o_xret_valid, o_xret_sret;
  logic [63:0] o_xret_pc;
  logic        o_priv_illegal, o_xret_illegal, o_wfi_state, o_sleep;

  openpif_trap dut (
      .clk(clk), .rst_n(rst_n),
      .i_exc_valid(i_exc_valid), .i_exc_cause(i_exc_cause),
      .i_exc_tval(i_exc_tval), .i_exc_pc(i_exc_pc), .i_next_pc(i_next_pc),
      .i_ecall_exec(i_ecall_exec), .i_ebreak_exec(i_ebreak_exec),
      .i_mret_exec(i_mret_exec), .i_sret_exec(i_sret_exec),
      .i_wfi_exec(i_wfi_exec), .i_sfence_illegal(i_sfence_illegal), .i_inst(i_inst),
      .i_irq_valid(i_irq_valid), .i_irq_to_s(i_irq_to_s),
      .i_irq_code(i_irq_code), .i_irq_pending(i_irq_pending),
      .i_dbg_req(i_dbg_req),
      .i_mstatus(i_mstatus), .i_mtvec(i_mtvec), .i_stvec(i_stvec),
      .i_mepc(i_mepc), .i_sepc(i_sepc), .i_medeleg(i_medeleg),
      .o_prv(o_prv), .o_trap_valid(o_trap_valid), .o_trap_intr(o_trap_intr),
      .o_trap_to_s(o_trap_to_s), .o_trap_cause(o_trap_cause),
      .o_trap_tval(o_trap_tval), .o_trap_epc(o_trap_epc),
      .o_trap_vector(o_trap_vector), .o_trap_flush(o_trap_flush),
      .o_xret_valid(o_xret_valid), .o_xret_sret(o_xret_sret),
      .o_xret_pc(o_xret_pc), .o_priv_illegal(o_priv_illegal),
      .o_xret_illegal(o_xret_illegal),
      .o_wfi_state(o_wfi_state), .o_sleep(o_sleep)
  );

  // 单拍事件：组合检查后过一拍提交
  task automatic step();
    @(posedge clk); #1;
    @(negedge clk);
    i_exc_valid = 1'b0; i_ecall_exec = 1'b0; i_ebreak_exec = 1'b0;
    i_mret_exec = 1'b0; i_sret_exec = 1'b0; i_wfi_exec = 1'b0;
    i_sfence_illegal = 1'b0;
    i_irq_valid = 1'b0;
  endtask

  // 从任意状态回到复位（M 态、全 0）——仅在复位后/从 M 才可安全使用 mret
  task automatic do_reset();
    @(negedge clk);
    rst_n = 1'b0;
    i_exc_valid = 1'b0; i_exc_cause = 5'd0; i_exc_tval = 64'd0;
    i_exc_pc = '0; i_next_pc = '0;
    i_ecall_exec = 1'b0; i_ebreak_exec = 1'b0;
    i_mret_exec = 1'b0; i_sret_exec = 1'b0; i_wfi_exec = 1'b0;
    i_sfence_illegal = 1'b0;
    i_irq_valid = 1'b0; i_irq_to_s = 1'b0; i_irq_code = 5'd0;
    i_irq_pending = 1'b0; i_dbg_req = 1'b0;
    i_mstatus = 64'd0; i_mtvec = 64'd0; i_stvec = 64'd0;
    i_mepc = 64'd0; i_sepc = 64'd0; i_medeleg = 64'd0;
    @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);
    #1;
  endtask

  // 用 mret 从 M 切到目标特权（MPP 由 mstatus 给出）
  task automatic goto_prv(input logic [1:0] prv);
    i_mstatus = 64'd0;
    i_mstatus[MS_MPP_L+:2] = prv;
    i_mepc = 64'h8000_0000;
    @(negedge clk); i_mret_exec = 1'b1; #1;
    @(posedge clk); #1;
    @(negedge clk); i_mret_exec = 1'b0;
    @(posedge clk); #1;
  endtask

  initial begin
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    chk(o_prv == PRV_M, "reset privilege M");
    chk(!o_trap_valid && !o_xret_valid, "no trap/xret after reset");

    // ---- ecall cause per mode --------------------------------------
    i_mtvec = 64'h0000_0000_8000_1000;      // MODE=0
    i_exc_pc = 64'h8000_0101;               // 奇数：epc 应被对齐
    i_next_pc = 64'h8000_0102;
    @(negedge clk); i_ecall_exec = 1'b1; #1;
    chk(o_trap_valid && !o_trap_intr, "ecall traps");
    chk(o_trap_cause == 5'(EXC_ECALL_M), "ecall from M -> cause 11");
    chk(o_trap_tval == 64'd0, "ecall mtval 0");
    chk(o_trap_epc[0] == 1'b0 && o_trap_epc[VA_W-1:1] == i_exc_pc[VA_W-1:1],
        "ecall mepc aligned to exception PC");
    chk(o_trap_vector == 64'h0000_0000_8000_1000, "exception uses Base");
    step();

    goto_prv(PRV_S);
    chk(o_prv == PRV_S, "mret to S");
    @(negedge clk); i_ecall_exec = 1'b1; #1;
    chk(o_trap_cause == 5'(EXC_ECALL_S), "ecall from S -> cause 9");
    step();
    chk(o_prv == PRV_M, "S ecall traps to M (no delegation)");

    goto_prv(PRV_U);
    chk(o_prv == PRV_U, "mret to U");
    @(negedge clk); i_ecall_exec = 1'b1; #1;
    chk(o_trap_cause == 5'(EXC_ECALL_U), "ecall from U -> cause 8");
    step();

    // ---- 委托矩阵 ------------------------------------------------
    i_medeleg = 64'h0000_0000_0000_B3F7;    // 正常可委托位
    goto_prv(PRV_S);
    i_stvec = 64'h0000_0000_8100_0000;
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_LOAD_PAGE_FAULT);
    i_exc_tval = 64'h0000_0000_4000_2000;
    i_exc_pc = 64'h8000_0200;
    @(negedge clk); #1;
    chk(o_trap_valid && o_trap_to_s, "S load page fault delegated to S");
    chk(o_trap_cause == 5'(EXC_LOAD_PAGE_FAULT), "delegated cause 13");
    chk(o_trap_vector == 64'h0000_0000_8100_0000, "S exception uses stvec Base");
    step();
    chk(o_prv == PRV_S, "stays in S after delegated trap");

    // M 态异常即使 medeleg 置位也不降级
    do_reset();
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_LOAD_PAGE_FAULT);
    @(negedge clk); #1;
    chk(o_trap_valid && !o_trap_to_s, "M-mode exception never delegated");
    step();

    // cause 3/11 不委托（即使 medeleg 位被置位）
    i_medeleg = 64'hFFFF_FFFF_FFFF_FFFF;
    goto_prv(PRV_S);
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_BREAKPOINT);
    @(negedge clk); #1;
    chk(!o_trap_to_s, "cause 3 not delegable");
    step();
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_ECALL_M);
    @(negedge clk); #1;
    chk(!o_trap_to_s, "cause 11 not delegable");
    step();
    i_medeleg = 64'h0000_0000_0000_B3F7;

    // ---- 中断优先级与 mtvec 矢量 ---------------------------------
    do_reset();
    i_mtvec = 64'h0000_0000_8000_0001;      // MODE=1
    i_irq_valid = 1'b1; i_irq_code = 5'(IRQ_MTI);
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_ILLEGAL);
    i_exc_tval = 64'h0000_0000_0000_0001;
    i_exc_pc = 64'h8000_0300;
    i_next_pc = 64'h8000_0304;
    @(negedge clk); #1;
    chk(o_trap_valid && !o_trap_intr, "sync exception beats interrupt");
    chk(o_trap_cause == 5'(EXC_ILLEGAL), "exception cause wins");
    chk(o_trap_vector == 64'h0000_0000_8000_0000, "exception ignores MODE=1");
    step();

    i_irq_valid = 1'b1; i_irq_code = 5'(IRQ_MTI);
    i_exc_valid = 1'b0;
    @(negedge clk); #1;
    chk(o_trap_valid && o_trap_intr, "interrupt taken");
    chk(o_trap_cause == 5'(IRQ_MTI), "interrupt code");
    chk(o_trap_tval == 64'd0, "interrupt mtval = 0");
    chk(o_trap_epc[VA_W-1:1] == i_next_pc[VA_W-1:1], "interrupt mepc = next PC");
    chk(o_trap_vector == 64'h0000_0000_8000_001C, "mode=1 vector Base+4*7");
    step();

    // 委托中断走 stvec 矢量
    i_stvec = 64'h0000_0000_8100_0001;
    goto_prv(PRV_S);
    i_irq_valid = 1'b1; i_irq_to_s = 1'b1; i_irq_code = 5'(IRQ_SEI);
    @(negedge clk); #1;
    chk(o_trap_valid && o_trap_to_s && o_trap_intr, "delegated interrupt to S");
    chk(o_trap_vector == 64'h0000_0000_8100_0024, "stvec vector Base+4*9");
    step();
    i_irq_to_s = 1'b0;
    chk(o_prv == PRV_S, "S interrupt stays in S");

    // ---- mret / sret --------------------------------------------
    do_reset();
    i_mstatus = 64'h0000_0000_0000_0080;    // MPIE=1, MPP=0
    i_mepc = 64'h8000_0400;
    @(negedge clk); i_mret_exec = 1'b1; #1;
    chk(o_xret_valid && !o_xret_sret && o_xret_pc == 64'h8000_0400, "mret redirect to mepc");
    chk(!o_trap_valid, "mret is not a trap");
    @(posedge clk); #1;
    @(negedge clk); i_mret_exec = 1'b0;
    @(posedge clk); #1;
    chk(o_prv == PRV_U, "mret restores MPP=U");

    // sret 在 M 态非法
    do_reset();
    i_inst = 32'h1020_0073;                 // sret 编码
    @(negedge clk); i_sret_exec = 1'b1; #1;
    chk(o_priv_illegal && o_trap_valid, "sret from M illegal");
    chk(o_trap_cause == 5'(EXC_ILLEGAL), "sret from M cause 2");
    chk(o_trap_tval == {32'd0, i_inst}, "illegal mtval = inst");
    chk(!o_xret_valid, "illegal sret does not redirect");
    chk(o_xret_illegal, "illegal sret flags xret_illegal (core_top 抑制 xret 源)");
    step();

    // TSR=1 时 S 态 sret 非法（该 trap 需委托到 S，故恢复 medeleg）
    goto_prv(PRV_S);
    i_medeleg = 64'h0000_0000_0000_B3F7;
    i_mstatus = (64'd1 << MS_TSR);
    @(negedge clk); i_sret_exec = 1'b1; #1;
    chk(o_priv_illegal && o_trap_cause == 5'(EXC_ILLEGAL), "TSR blocks S sret");
    chk(o_xret_illegal, "TSR-blocked sret flags xret_illegal");
    step();
    // 合法 sret
    i_mstatus = 64'd0; i_mstatus[MS_SPP] = 1'b1;
    i_sepc = 64'h8000_0502;
    @(negedge clk); i_sret_exec = 1'b1; #1;
    chk(o_xret_valid && o_xret_sret && o_xret_pc == 64'h8000_0502, "sret redirect sepc");
    chk(!o_xret_illegal, "legal sret does not flag xret_illegal");
    @(posedge clk); #1;
    @(negedge clk); i_sret_exec = 1'b0; @(posedge clk); #1;
    chk(o_prv == PRV_S, "sret restores SPP=S");

    // ---- WFI ----------------------------------------------------
    do_reset();
    @(negedge clk); i_wfi_exec = 1'b1; #1;
    chk(!o_priv_illegal, "wfi legal in M");
    @(posedge clk); #1;
    @(negedge clk); i_wfi_exec = 1'b0; #1;
    chk(o_wfi_state && o_sleep, "wfi enters sleep");
    i_irq_pending = 1'b1; #1;
    chk(!o_sleep, "irq pending wakes");
    @(posedge clk); #1;
    i_irq_pending = 1'b0;
    chk(!o_wfi_state, "wfi state cleared");

    // TW=1 的 S 态 wfi 非法
    goto_prv(PRV_S);
    i_mstatus = (64'd1 << MS_TW);
    @(negedge clk); i_wfi_exec = 1'b1; #1;
    chk(o_priv_illegal && o_trap_cause == 5'(EXC_ILLEGAL), "TW blocks S wfi");
    chk(!o_wfi_state, "illegal wfi does not sleep");
    step();

    // U 态 wfi 非法
    do_reset();
    goto_prv(PRV_U);
    @(negedge clk); i_wfi_exec = 1'b1; #1;
    chk(o_priv_illegal, "U-mode wfi illegal");
    step();

    // ---- sfence.vma 的特权非法（TVM/U）--------------------------
    // 判据本体在 `openpif_sfence`（prv×TVM 矩阵由 tb_sfence 覆盖）；本模块只验证
    // 它的结论被并入 W1 特权非法仲裁：cause=2、mtval=指令码、epc=异常指令 PC。
    do_reset();
    goto_prv(PRV_S);
    i_medeleg = 64'd0;
    i_inst    = 32'h1200_0073;              // sfence.vma x0, x0
    i_exc_pc  = 40'h8000_2004;
    i_mstatus = (64'd1 << MS_TVM);          // S 态 + TVM=1
    @(negedge clk); i_sfence_illegal = 1'b1; #1;
    chk(o_priv_illegal && o_trap_valid, "sfence.vma illegal raises trap");
    chk(o_trap_cause == 5'(EXC_ILLEGAL), "sfence.vma cause 2");
    chk(o_trap_tval == {32'd0, i_inst}, "sfence.vma mtval = inst");
    chk(o_trap_epc == 40'h8000_2004 && !o_trap_to_s, "sfence.vma epc = inst pc, to M");
    step();
    // 信号为 0（= M 态或 S 态 TVM=0 的合法 sfence）不得产生 trap
    @(negedge clk); i_sfence_illegal = 1'b0; #1;
    chk(!o_priv_illegal && !o_trap_valid, "legal sfence.vma no trap");

    // ---- 非特权指令的 ecall/ebreak tval -------------------------
    do_reset();
    i_medeleg = 64'd0;
    @(negedge clk); i_ebreak_exec = 1'b1; #1;
    chk(o_trap_cause == 5'(EXC_BREAKPOINT) && o_trap_tval == 64'd0, "ebreak cause 3 tval 0");
    step();

    // ---- 非对齐/访问错误的 mtval 规则（表 5.2）--------------------
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_LOAD_MISALIGN);
    i_exc_tval = 64'h0000_0000_4000_1003;
    i_exc_pc = 64'h8000_0600;
    @(negedge clk); #1;
    chk(o_trap_cause == 5'(EXC_LOAD_MISALIGN) && o_trap_tval == 64'h4000_1003,
        "load misalign cause 4 mtval = load VA");
    step();
    i_exc_valid = 1'b1; i_exc_cause = 5'(EXC_STORE_ACCESS);
    i_exc_tval = 64'h0000_0000_4000_2007;
    i_exc_pc = 64'h8000_0604;
    @(negedge clk); #1;
    chk(o_trap_cause == 5'(EXC_STORE_ACCESS) && o_trap_tval == 64'h4000_2007,
        "store access cause 7 mtval = store VA (rev.06)");
    step();

    repeat (2) @(posedge clk);
    $display("TB trap: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_trap failures");
    $finish;
  end

endmodule
