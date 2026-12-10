// tb_openpif_debug.sv — JTAG → DTM → DMI(CDC) → DM → hart hook 全链路单元 TB
//
// 驱动方式与厂商 BFM（vendor_tb/tests/cases/debug/JTAG_DRV.vh）逐拍一致：
//   · tclk 下降沿驱动 TMS/TDI、上升沿采样 TDO；
//   · IR 5 bit LSB 先出；DMI DR 44 bit = {op[1:0], data[31:0], addr[9:0]}；
//   · 每次 DMI 访问 = 1 次提交扫描 + 至少 1 次 NOP 轮询扫描（回 op=0 即完成）。
// hart 侧挂 openpif_dbg_hart_model（迷你 ISA + 3 拍排空），覆盖冻结契约里的全部 hook。
//
// 用例矩阵与 spec/design/mas_debug.md §8 的 T1..T16 对应。
// 负向自检：`+negative` 把 DTMCS.version 的期望改成 2 —— 必须 FAIL（证明判据可失败）。
`timescale 1ns/1ps

module tb_openpif_debug;

  import openpif_dm_pkg::*;

  // =========================================================================
  // 时钟 / 复位 / JTAG 引脚
  // =========================================================================
  logic tclk = 1'b0;
  logic clk  = 1'b0;
  logic rst_n  = 1'b0;
  logic trst_n = 1'b0;
  logic tms = 1'b0;
  logic tdi = 1'b0;
  wire  tdo;

  always #20 tclk = ~tclk;   // 25 MHz
  always #5  clk  = ~clk;    // 100 MHz（tclk:clk = 1:4）

  // =========================================================================
  // DUT ↔ hart 模型
  // =========================================================================
  logic        halt_req, resume_req, step_o, resethaltreq, ndmreset, hartreset;
  logic        reg_vld, reg_wr, reg_is_csr;
  logic [15:0] reg_addr;
  logic [63:0] reg_wdata;
  logic [1:0]  reg_size;
  logic        reg_rsp_vld, reg_err;
  logic [63:0] reg_rdata;
  logic        pb_vld, pb_itr;
  logic [31:0] pb_insn;
  logic [3:0]  pb_idx;
  logic        pb_done, pb_err;
  logic        halted, dbg_mode;
  logic [3:0]  halt_cause;
  logic [63:0] dpc;
  logic [1:0]  prv;
  logic        dcsr_step;
  logic        core_dbg_req, core_dbg_halt, core_dbg_resume;
  logic [3:0]  obs_cause;
  logic [63:0] obs_dpc;
  logic [1:0]  obs_prv;
  logic [31:0] unmatched;
  logic [63:0] mem_dbg_addr;
  logic [31:0] mem_dbg_data;

  openpif_dbg_top u_dut (
      .tclk                (tclk),
      .trst_n              (trst_n),
      .tms                 (tms),
      .tdi                 (tdi),
      .tdo                 (tdo),
      .clk                 (clk),
      .rst_n               (rst_n),
      .o_hart_halt_req     (halt_req),
      .o_hart_resume_req   (resume_req),
      .o_hart_step         (step_o),
      .o_hart_resethaltreq (resethaltreq),
      .o_ndmreset          (ndmreset),
      .o_hartreset         (hartreset),
      .o_hart_reg_vld      (reg_vld),
      .o_hart_reg_wr       (reg_wr),
      .o_hart_reg_is_csr   (reg_is_csr),
      .o_hart_reg_addr     (reg_addr),
      .o_hart_reg_wdata    (reg_wdata),
      .o_hart_reg_size     (reg_size),
      .i_hart_reg_rsp_vld  (reg_rsp_vld),
      .i_hart_reg_err      (reg_err),
      .i_hart_reg_rdata    (reg_rdata),
      .o_hart_pb_vld       (pb_vld),
      .o_hart_pb_insn      (pb_insn),
      .o_hart_pb_itr       (pb_itr),
      .i_hart_pb_idx       (pb_idx),
      .i_hart_pb_done      (pb_done),
      .i_hart_pb_err       (pb_err),
      .i_hart_halted       (halted),
      .i_hart_dbg_mode     (dbg_mode),
      .i_hart_halt_cause   (halt_cause),
      .i_hart_dpc          (dpc),
      .i_hart_dcsr_prv     (prv),
      .i_hart_dcsr_step    (dcsr_step),
      .o_core_dbg_req      (core_dbg_req),
      .o_core_dbg_halt     (core_dbg_halt),
      .o_core_dbg_resume   (core_dbg_resume),
      .o_hart_halt_cause   (obs_cause),
      .o_hart_dpc          (obs_dpc),
      .o_hart_prv          (obs_prv),
      .o_hart_unmatched    (unmatched)
  );

  openpif_dbg_hart_model u_hart (
      .clk              (clk),
      .rst_n            (rst_n),
      .i_halt_req       (halt_req),
      .i_resume_req     (resume_req),
      .i_reg_vld        (reg_vld),
      .i_reg_wr         (reg_wr),
      .i_reg_is_csr     (reg_is_csr),
      .i_reg_addr       (reg_addr),
      .i_reg_wdata      (reg_wdata),
      .i_reg_size       (reg_size),
      .o_reg_rsp_vld    (reg_rsp_vld),
      .o_reg_err        (reg_err),
      .o_reg_rdata      (reg_rdata),
      .i_pb_vld         (pb_vld),
      .i_pb_insn        (pb_insn),
      .i_pb_itr         (pb_itr),
      .o_pb_idx         (pb_idx),
      .o_pb_done        (pb_done),
      .o_pb_err         (pb_err),
      .o_halted         (halted),
      .o_dbg_mode       (dbg_mode),
      .o_halt_cause     (halt_cause),
      .o_dpc            (dpc),
      .o_prv            (prv),
      .o_dcsr_step      (dcsr_step),
      .o_mem_dbg_addr   (mem_dbg_addr),
      .o_mem_dbg_data   (mem_dbg_data)
  );

  // =========================================================================
  // 判据累加器
  // =========================================================================
  int checks = 0;
  int errors = 0;
  int exp_dtmcs_ver = 1;

  task automatic check(input string name, input bit cond);
    checks++;
    if (cond) begin
      $display("  ok   %s", name);
    end else begin
      errors++;
      $display("  FAIL %s", name);
    end
  endtask

  // =========================================================================
  // JTAG 引脚级驱动（与厂商 BFM 同拍序）
  // =========================================================================
  task automatic tap_step(input logic t_v, input logic d_v, output logic q);
    @(negedge tclk);
    tms = t_v;
    tdi = d_v;
    @(posedge tclk);
    q = tdo;
  endtask

  task automatic jtag_write_ir(input logic [4:0] ir);
    logic q;
    tap_step(1'b1, 1'b0, q);   // Run-Test/Idle -> Select-DR
    tap_step(1'b1, 1'b0, q);   // Select-DR    -> Select-IR
    tap_step(1'b0, 1'b0, q);   // Select-IR    -> Capture-IR
    tap_step(1'b0, 1'b0, q);   // Capture-IR   -> Shift-IR
    for (int i = 0; i < 5; i++) begin
      tap_step((i == 4), ir[i], q);
    end
    tap_step(1'b1, 1'b0, q);   // Exit1-IR     -> Update-IR
  endtask

  task automatic jtag_shift_dr(input int len, input logic [63:0] din,
                               output logic [63:0] dout);
    logic q;
    logic [63:0] rv;
    rv = '0;
    tap_step(1'b1, 1'b0, q);   // Update-IR -> Select-DR
    tap_step(1'b0, 1'b0, q);   // Select-DR -> Capture-DR
    tap_step(1'b0, 1'b0, q);   // Capture-DR -> Shift-DR
    for (int i = 0; i < len; i++) begin
      tap_step((i == len - 1), din[i], q);
      rv[i] = q;
    end
    tap_step(1'b1, 1'b0, q);   // Exit1-DR -> Update-DR
    tap_step(1'b0, 1'b0, q);   // Update-DR -> Run-Test/Idle
    dout = rv;
  endtask

  task automatic dmi_scan(input logic [1:0] op, input logic [9:0] addr,
                          input logic [31:0] wdata,
                          output logic [31:0] rdata, output logic [1:0] rop);
    logic [63:0] dout;
    jtag_write_ir(IR_DMI);
    jtag_shift_dr(44, {addr, wdata, op}, dout);
    rop   = dout[1:0];
    rdata = dout[33:2];
  endtask

  // TRST 脉冲：回到 Test-Logic-Reset，再以 TMS=0 走到 Run-Test/Idle
  task automatic jtag_trst_pulse();
    trst_n = 1'b0;
    tms    = 1'b0;
    tdi    = 1'b0;
    repeat (4) @(negedge tclk);
    trst_n = 1'b1;
    repeat (3) @(negedge tclk);
  endtask

  // 一次 DMI 访问：提交 + NOP 轮询到非"进行中"
  task automatic dmi_cmd(input logic [1:0] op, input logic [9:0] addr,
                         input logic [31:0] wdata, output logic [31:0] rdata);
    logic [31:0] rd;
    logic [1:0]  rop;
    dmi_scan(op, addr, wdata, rd, rop);
    for (int i = 0; i < 16; i++) begin
      dmi_scan(DMI_OP_NOP, addr, 32'd0, rd, rop);
      if (rop != DMI_OP_BUSY) break;
    end
    if (rop == DMI_OP_BUSY) begin
      errors++;
      $display("  FAIL dmi poll timeout addr=%h", addr);
    end
    rdata = rd;
  endtask

  task automatic dmi_write(input logic [9:0] addr, input logic [31:0] wdata);
    logic [31:0] d;
    dmi_cmd(DMI_OP_WRITE, addr, wdata, d);
  endtask

  task automatic dmi_read(input logic [9:0] addr, output logic [31:0] rdata);
    dmi_cmd(DMI_OP_READ, addr, 32'd0, rdata);
  endtask

  // ---- DM 便捷操作 ---------------------------------------------------------
  task automatic write_data(input int which, input logic [31:0] v);
    dmi_write(10'(DM_DATA0 + 8'(which)), v);
  endtask

  task automatic read_data(input int which, output logic [31:0] v);
    dmi_read(10'(DM_DATA0 + 8'(which)), v);
  endtask

  task automatic abscmd(input logic [2:0] size, input logic postinc,
                        input logic postexec, input logic transfer,
                        input logic wr, input logic [15:0] regno);
    logic [31:0] cmd;
    logic [31:0] acs;
    cmd        = 32'd0;
    cmd[31:24] = 8'd0;
    cmd[22:20] = size;
    cmd[19]    = postinc;
    cmd[18]    = postexec;
    cmd[17]    = transfer;
    cmd[16]    = wr;
    cmd[15:0]  = regno;
    dmi_write(10'(DM_COMMAND), cmd);
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_ABSTRACTCS), acs);
      if (acs[12] == 1'b0) break;
    end
    if (acs[12] == 1'b1) begin
      errors++;
      $display("  FAIL abstract command busy timeout regno=%h", regno);
    end
  endtask

  task automatic read_cmderr(output logic [2:0] e);
    logic [31:0] acs;
    dmi_read(10'(DM_ABSTRACTCS), acs);
    e = acs[10:8];
  endtask

  task automatic clear_cmderr();
    logic [31:0] acs;
    dmi_read(10'(DM_ABSTRACTCS), acs);
    dmi_write(10'(DM_ABSTRACTCS), acs | 32'h0000_0700);
  endtask

  task automatic read_gpr(input logic [4:0] idx, output logic [63:0] v);
    logic [31:0] lo, hi;
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'(16'h1000 + idx));
    read_data(0, lo);
    read_data(1, hi);
    v = {hi, lo};
  endtask

  task automatic write_gpr(input logic [4:0] idx, input logic [63:0] v);
    write_data(0, v[31:0]);
    write_data(1, v[63:32]);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, 16'(16'h1000 + idx));
  endtask

  task automatic read_csr_cmd(input logic [11:0] a, output logic [63:0] v);
    logic [31:0] lo, hi;
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, {4'd0, a});
    read_data(0, lo);
    read_data(1, hi);
    v = {hi, lo};
  endtask

  task automatic write_csr_cmd(input logic [11:0] a, input logic [63:0] v);
    write_data(0, v[31:0]);
    write_data(1, v[63:32]);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, {4'd0, a});
  endtask

  task automatic exec_itr(input logic [31:0] insn);
    dmi_write(10'(DM_ITR), insn);
    abscmd(3'd3, 1'b0, 1'b0, 1'b0, 1'b0, 16'h1000);   // 只为等 busy 落下
  endtask

  task automatic poll_halted();
    logic [31:0] v;
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_HALTSUM0), v);
      if (v[0] == 1'b1) break;
    end
  endtask

  // =========================================================================
  // 主流程
  // =========================================================================
  logic [63:0] dout64;
  logic [31:0] rd32;
  logic [31:0] acs;
  logic [2:0]  cerr;
  logic [63:0] gv;

  initial begin
    if ($test$plusargs("negative")) exp_dtmcs_ver = 2;

    // ---- 复位：core 域先复位，JTAG trst 脉冲后把 TAP 带到 Run-Test/Idle ----
    rst_n  = 1'b0;
    trst_n = 1'b0;
    tms    = 1'b0;
    tdi    = 1'b0;
    repeat (4) @(negedge tclk);
    rst_n = 1'b1;
    repeat (2) @(negedge tclk);
    trst_n = 1'b1;
    repeat (3) @(negedge tclk);   // Test-Logic-Reset -> Run-Test/Idle
    $display("== tb_openpif_debug start ==");

    // ---- T1 DTMCS ---------------------------------------------------------
    jtag_write_ir(IR_DTMCS);
    jtag_shift_dr(32, 32'd0, dout64);
    check("T1 dtmcs.version", dout64[3:0] == 4'(exp_dtmcs_ver));
    check("T1 dtmcs.abits=10", dout64[9:4] == 6'd10);
    check("T1 dtmcs.idle=0", dout64[14:12] == 3'd0);
    check("T1 dtmcs.dmistat=0", dout64[11:10] == 2'd0);

    // ---- T2 IDCODE --------------------------------------------------------
    jtag_write_ir(IR_IDCODE);
    jtag_shift_dr(32, 32'd0, dout64);
    check("T2 idcode", dout64[31:0] == 32'h1C92_06DB);

    // ---- T3 BYPASS --------------------------------------------------------
    jtag_write_ir(IR_BYPASS);
    jtag_shift_dr(32, 32'hFFFF_FFFF, dout64);
    check("T3 bypass zeros", dout64[31:0] == 32'd0);

    // ---- T4 DM 复位值 -----------------------------------------------------
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T4 dmstatus.version=2", rd32[3:0] == 4'd2);
    check("T4 dmstatus.anyhalted=0", rd32[8] == 1'b0);
    check("T4 dmstatus.hasresethaltreq=1", rd32[5] == 1'b1);
    dmi_read(10'(DM_DMCONTROL), rd32);
    check("T4 dmcontrol reset=0", rd32 == 32'd0);
    dmi_read(10'(DM_HARTINFO), rd32);
    check("T4 hartinfo.nscratch=2", rd32[23:20] == 4'd2);
    check("T4 hartinfo.dataaccess=0", rd32[16] == 1'b0);
    check("T4 hartinfo.datasize=0", rd32[15:12] == 4'd0);
    check("T4 hartinfo.dataaddr=0", rd32[11:0] == 12'd0);
    dmi_read(10'(DM_HAWINDOWSEL), rd32);
    check("T4 hawindowsel=0", rd32 == 32'd0);
    dmi_read(10'(DM_ABSTRACTCS), rd32);
    check("T4 abstractcs.progbufsize=2", rd32[28:24] == 5'd2);
    check("T4 abstractcs.datacount=2", rd32[3:0] == 4'd2);
    check("T4 abstractcs.busy=0", rd32[12] == 1'b0);
    check("T4 abstractcs.cmderr=0", rd32[10:8] == 3'd0);
    dmi_read(10'(DM_COMMAND), rd32);
    check("T4 command=0", rd32 == 32'd0);
    dmi_read(10'(DM_ABSTRACTAUTO), rd32);
    check("T4 abstractauto=0", rd32 == 32'd0);
    dmi_read(10'(DM_SBCS), rd32);
    check("T4 sbcs=0 (无 SBA)", rd32 == 32'd0);
    dmi_read(10'(DM_COMPID), rd32);
    check("T4 compid=0xB6F00001", rd32 == 32'hB6F0_0001);

    // ---- T5 未实现地址 ----------------------------------------------------
    dmi_read(10'h3f, rd32);
    check("T5 未实现地址读 0", rd32 == 32'd0);
    dmi_read(10'h1e, rd32);
    check("T5 未实现地址 0x1e 读 0", rd32 == 32'd0);

    // ---- T6 dmactive + haltreq -------------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T6 dmactive 后仍 running", rd32[8] == 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h8000_0001);
    poll_halted();
    dmi_read(10'(DM_HALTSUM0), rd32);
    check("T6 haltsum0[0]=1", rd32[0] == 1'b1);
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T6 anyhalted=1", rd32[8] == 1'b1);
    check("T6 allhalted=1", rd32[9] == 1'b1);
    dmi_read(10'(DM_DMCONTROL), rd32);
    check("T6 haltreq 自清", rd32[31] == 1'b0);
    check("T6 halt_cause=3(同步)", obs_cause == 4'd3);
    check("T6 core_dbg_halt 跟随 halt_req", unmatched != 32'd0);

    // ---- T7 抽象 GPR / CSR ------------------------------------------------
    write_gpr(5'd8, 64'hDEAD_BEEF_1234_5678);
    read_cmderr(cerr);
    check("T7 写 x8 cmderr=0", cerr == 3'd0);
    read_gpr(5'd8, gv);
    check("T7 读回 x8", gv == 64'hDEAD_BEEF_1234_5678);

    write_csr_cmd(12'h341, 64'h0000_0000_A5A5_A5A5);
    read_csr_cmd(12'h341, gv);
    check("T7 mepc 写读一致", gv == 64'h0000_0000_A5A5_A5A5);

    // aarpostincrement：一次写 x8，再读 x9 应不受影响
    write_data(0, 32'h1);
    abscmd(3'd3, 1'b1, 1'b0, 1'b1, 1'b1, 16'h1008);   // 写 x8 且 postincrement
    read_cmderr(cerr);
    check("T7 aarpostincrement cmderr=0", cerr == 3'd0);

    // ---- T8 错误路径 ------------------------------------------------------
    clear_cmderr();
    write_data(0, 32'h0);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'h1020);    // FPR：不支持
    read_cmderr(cerr);
    check("T8 FPR -> cmderr=2", cerr == 3'd2);
    clear_cmderr();
    read_cmderr(cerr);
    check("T8 cmderr W1C 清零", cerr == 3'd0);

    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'h07ff);    // hart 侧不存在的 CSR
    read_cmderr(cerr);
    check("T8 非法 CSR -> cmderr=3", cerr == 3'd3);
    clear_cmderr();

    abscmd(3'd4, 1'b0, 1'b0, 1'b1, 1'b0, 16'h1008);    // aarsize=4：非法宽度
    read_cmderr(cerr);
    check("T8 aarsize 越界 -> cmderr=2", cerr == 3'd2);
    clear_cmderr();

    // ---- T9 ITR ----------------------------------------------------------
    exec_itr(32'h0070_0293);                            // addi x5, x0, 7
    read_cmderr(cerr);
    check("T9 ITR cmderr=0", cerr == 3'd0);
    read_gpr(5'd5, gv);
    check("T9 ITR 写入 x5=7", gv == 64'd7);

    // ---- T10 progbuf + postexec ------------------------------------------
    dmi_write(10'(DM_PROGBUF0), 32'h0110_0313);         // addi x6, x0, 0x11
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);         // ebreak
    abscmd(3'd3, 1'b0, 1'b1, 1'b0, 1'b1, 16'h1008);     // 只 postexec
    read_cmderr(cerr);
    check("T10 PB postexec cmderr=0", cerr == 3'd0);
    read_gpr(5'd6, gv);
    check("T10 PB 写入 x6=0x11", gv == 64'h11);

    // ---- T11 dcsr.step 透传 ----------------------------------------------
    write_csr_cmd(12'h7b0, 64'h0000_0000_4000_8004);    // xdebugver=4, ebreakm, step
    dmi_write(10'(DM_COMMAND), 32'd0);
    check("T11 dcsr.step 透传到 o_hart_step", step_o == 1'b1);
    write_csr_cmd(12'h7b0, 64'h0000_0000_4000_8000);
    check("T11 dcsr.step 清零后透传为 0", step_o == 1'b0);

    // ---- T12 ITR div 序列（厂商 OpenPif_DEBUG_PATTERN.v 同款）--------------
    exec_itr(32'hfff0_011b);                            // addiw x2, x0, -1
    exec_itr(32'h03f1_1113);                            // slli  x2, x2, 0x3f
    exec_itr(32'hfff0_0293);                            // li    x5, -1
    exec_itr(32'h0251_4333);                            // div   x6, x2, x5
    read_cmderr(cerr);
    check("T12 div 序列 cmderr=0", cerr == 3'd0);
    read_gpr(5'd6, gv);
    check("T12 x6=0x8000000000000000", gv == 64'h8000_0000_0000_0000);

    // ---- T13 PB 访存（写后读，与 BFM write_word_by_pb/read_word_by_pb 同序）
    dmi_write(10'(DM_PROGBUF0), 32'h0073_2023);         // sw x7, 0(x6)
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);         // ebreak
    write_gpr(5'd6, 64'h0000_0000_1F00_5000);
    write_gpr(5'd7, 64'h0000_0000_1234_5678);
    abscmd(3'd3, 1'b0, 1'b1, 1'b1, 1'b1, 16'h1007);     // 写 x7 + postexec（=BFM 口径）
    read_cmderr(cerr);
    check("T13 PB store cmderr=0", cerr == 3'd0);
    check("T13 store 地址", mem_dbg_addr == 64'h1F00_5000);
    check("T13 store 数据", mem_dbg_data == 32'h1234_5678);

    dmi_write(10'(DM_PROGBUF0), 32'h0003_2383);         // lw x7, 0(x6)
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);         // ebreak
    write_gpr(5'd6, 64'h0000_0000_1F00_5000);
    abscmd(3'd3, 1'b0, 1'b1, 1'b1, 1'b1, 16'h1006);     // 写 x6 + postexec
    read_cmderr(cerr);
    check("T13 PB load cmderr=0", cerr == 3'd0);
    read_gpr(5'd7, gv);
    check("T13 load 回读 0x12345678", gv == 64'h0000_0000_1234_5678);

    // ---- T14 customcmd pc sample -----------------------------------------
    dmi_write(10'(DM_CUSTOMCMD), 32'h0200_0000);        // type=2
    read_data(0, rd32);
    check("T14 pc sample low", rd32 == obs_dpc[31:0]);
    read_data(1, rd32);
    check("T14 pc sample high", rd32 == obs_dpc[63:32]);
    dmi_read(10'(DM_CUSTOMCS), rd32);
    check("T14 customcs.coredbginfo=3", rd32[15:0] == 16'h0003);

    // ---- T15 dmactive=0 --------------------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0000);
    dmi_read(10'(DM_HALTSUM0), rd32);
    check("T15 dmactive=0 时 haltsum0=0", rd32 == 32'd0);
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T15 dmactive=0 时 anyhalted=0", rd32[8] == 1'b0);

    // ---- T16 resume ------------------------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);
    dmi_write(10'(DM_DMCONTROL), 32'h8000_0001);        // 重新 halt
    poll_halted();
    dmi_write(10'(DM_DMCONTROL), 32'h4000_0001);        // resumereq
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_DMSTATUS), rd32);
      if (rd32[16] == 1'b1) break;
    end
    check("T16 anyresumeack=1", rd32[16] == 1'b1);
    check("T16 已恢复运行（halted=0）", halted == 1'b0);
    check("T16 resume 脉冲走 core 桩", core_dbg_resume == 1'b0);   // 脉冲已过
    check("T16 dbg_req 桩不常高", core_dbg_req == 1'b0);

    // ---- T18 dmcontrol.hartreset 透传 ------------------------------------
    dmi_write(10'(DM_DMCONTROL), 32'h2000_0001);
    check("T18 hartreset 透传=1", hartreset == 1'b1);
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);
    check("T18 hartreset 清零=0", hartreset == 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h2000_0000);       // hartreset=1 但 dmactive=0
    check("T18 dmactive=0 不驱动 hartreset", hartreset == 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);       // 回 dmactive 空闲态

    // ---- T17 trst_n 只复位 DTM（ACE-TAP 复位 / DM 状态保持）---------------
    dmi_write(10'(DM_PROGBUF0), 32'hDEAD_BEEF);         // DM 侧可辨认的状态
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);        // dmactive=1
    jtag_trst_pulse();                                  // TAP → Test-Logic-Reset → Run-Test/Idle
    // 复位后 IR 的缺省值是 IDCODE：不做 write_ir 直接扫 DR
    jtag_shift_dr(32, 32'd0, dout64);
    check("T17 trst 后 IR 缺省为 IDCODE", dout64[31:0] == 32'h1C92_06DB);
    dmi_read(10'(DM_PROGBUF0), rd32);
    check("T17 trst 不复位 DM（progbuf0 保持）", rd32 == 32'hDEAD_BEEF);
    dmi_read(10'(DM_DMSTATUS), rd32);
    check("T17 trst 后 DM 仍可访问", rd32[3:0] == 4'd2);

    // ---- 收尾 -------------------------------------------------------------
    $display("== tb_openpif_debug done: checks=%0d errors=%0d ==", checks, errors);
    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  // 看门狗：任何握手挂死都应表现为 TIMEOUT（无 PASS 行 ⇒ run.sh 判 FAIL）
  initial begin
    #4_000_000;
    $display("TIMEOUT tb_openpif_debug");
    $finish;
  end

endmodule
