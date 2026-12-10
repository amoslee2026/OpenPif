// tb_dbg_csr.sv — openpif_dbg_csr（调试模式 CSR 片）单元 TB
//
// 覆盖
//   - 复位值：dcsr=xdebugver(4)+其余 0、dpc/dscratch0/1=0；派生输出（o_prv/
//     o_step/o_stepie/o_stopcount/o_mprven/o_ebreak_en/o_mem_prv）初值；
//   - 地址认领：0x7B0–0x7B3 认领（o_hit=1），0x7B4 不认领；
//   - **Debug-only 访问**：非调试模式（M/S/U 任一）读写四笔都非法（ILL_PRIV）且
//     不改变状态；调试模式（i_dbg_mode=1）下读写合法；
//   - dcsr 字段：xdebugver/nmip 只读（写忽略）、cause[8:6] 可写、prv WARL（2→3）、
//     ebreakm/ebreaks/ebreaku/stepie/stopcount/stoptime/mprven/step 读写；
//   - 进入调试（i_dbg_entry）：写 cause/prv/dpc（pc bit0 清零、bit1 保留）；
//     与同拍提交写冲突时**进入优先**；prv 的保留编码 2 收敛到 3；
//   - dpc 写 WARL（bit0=0、bit1 可写）；dscratch0/1 全宽且互不影响；
//   - csrrs/csrrc 的合并语义与 csrrw rd=x0 的读抑制；
//   - o_mem_prv：mprven&MPRV ⇒ MPP，否则 M（Debug 0.13.2 §4.1）。
//
// 判据：TB dbg_csr: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_dbg_csr;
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

  // DUT 输入
  logic        i_commit_valid = 1'b0;
  logic [11:0] i_commit_addr = 12'd0;
  csr_op_e     i_commit_op = CSR_NOP;
  logic [63:0] i_commit_wdata = 64'd0;
  logic        i_commit_rd_is_x0 = 1'b0;
  logic [1:0]  i_prv = PRV_M;
  logic        i_dbg_mode = 1'b0;
  logic        i_dbg_entry = 1'b0;
  logic [3:0]  i_dbg_entry_cause = 4'd0;
  logic [VA_W-1:0] i_dbg_entry_pc = '0;
  logic [1:0]  i_dbg_entry_prv = PRV_M;
  logic [63:0] i_mstatus = 64'd0;

  // DUT 输出
  logic        o_hit, o_illegal;
  csr_ill_e    o_ill_kind;
  logic [63:0] o_rdata, o_dcsr, o_dpc, o_dscratch0, o_dscratch1;
  logic        o_ebreak_en, o_step, o_stepie, o_stopcount, o_mprven;
  logic [1:0]  o_prv, o_mem_prv;

  openpif_dbg_csr dut (
      .clk(clk), .rst_n(rst_n),
      .i_commit_valid(i_commit_valid), .i_commit_addr(i_commit_addr),
      .i_commit_op(i_commit_op), .i_commit_wdata(i_commit_wdata),
      .i_commit_rd_is_x0(i_commit_rd_is_x0), .i_prv(i_prv),
      .i_dbg_mode(i_dbg_mode), .i_dbg_entry(i_dbg_entry),
      .i_dbg_entry_cause(i_dbg_entry_cause), .i_dbg_entry_pc(i_dbg_entry_pc),
      .i_dbg_entry_prv(i_dbg_entry_prv), .i_mstatus(i_mstatus),
      .o_hit(o_hit), .o_rdata(o_rdata), .o_illegal(o_illegal), .o_ill_kind(o_ill_kind),
      .o_dcsr(o_dcsr), .o_dpc(o_dpc),
      .o_dscratch0(o_dscratch0), .o_dscratch1(o_dscratch1),
      .o_ebreak_en(o_ebreak_en), .o_prv(o_prv), .o_step(o_step),
      .o_stepie(o_stepie), .o_stopcount(o_stopcount), .o_mprven(o_mprven),
      .o_mem_prv(o_mem_prv)
  );

  logic [63:0] last_rdata;
  logic        last_ill, last_hit;
  csr_ill_e    last_kind;

  // 单次 CSR 访问：负沿给激励，正沿提交，组合读值在 negedge 后采样
  task automatic access(input logic [11:0] a, input csr_op_e op,
                        input logic [63:0] d, input logic [1:0] prv,
                        input logic mode);
    @(negedge clk);
    i_commit_valid = 1'b1;
    i_commit_addr  = a;
    i_commit_op    = op;
    i_commit_wdata = d;
    i_prv          = prv;
    i_dbg_mode     = mode;
    i_commit_rd_is_x0 = 1'b0;
    #1;
    last_rdata = o_rdata;
    last_ill   = o_illegal;
    last_kind  = o_ill_kind;
    last_hit   = o_hit;
    @(posedge clk);
    #1;
    @(negedge clk);
    i_commit_valid = 1'b0;
    i_commit_op    = CSR_NOP;
    @(posedge clk);
    #1;
  endtask

  task automatic wr(input logic [11:0] a, input logic [63:0] d,
                    input logic [1:0] prv, input logic mode);
    access(a, CSR_RW, d, prv, mode);
  endtask

  task automatic rd(input logic [11:0] a, input logic [1:0] prv, input logic mode);
    access(a, CSR_NOP, 64'd0, prv, mode);
  endtask

  task automatic check_rd(input logic [11:0] a, input logic [1:0] prv, input logic mode,
                          input logic [63:0] exp, input string nm);
    rd(a, prv, mode);
    chk(last_rdata == exp, nm);
    chk(!last_ill, {nm, ": legal"});
  endtask

  // 进入调试：1 拍脉冲
  task automatic dbg_enter(input logic [3:0] cause, input logic [VA_W-1:0] pc,
                           input logic [1:0] prv);
    @(negedge clk);
    i_dbg_entry       = 1'b1;
    i_dbg_entry_cause = cause;
    i_dbg_entry_pc    = pc;
    i_dbg_entry_prv   = prv;
    @(posedge clk);
    @(negedge clk);
    i_dbg_entry = 1'b0;
    @(posedge clk);
    #1;
  endtask

  initial begin
    repeat (4) @(posedge clk);
    #1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---------------- 复位值 / 地址认领 -------------------------------
    chk(o_dcsr == 64'h0000_0000_4000_0000, "dcsr reset = xdebugver 4, others 0");
    chk(o_dpc == 64'd0, "dpc reset");
    chk(o_dscratch0 == 64'd0 && o_dscratch1 == 64'd0, "dscratch reset");
    chk(o_prv == 2'b00, "dcsr.prv reset = 0");
    chk(!o_step && !o_stepie && !o_stopcount && !o_mprven, "dcsr control bits reset 0");
    chk(!o_ebreak_en, "ebreak_en reset 0 (prv=M)");
    chk(o_mem_prv == PRV_M, "o_mem_prv reset = M");
    rd(CSR_DCSR, PRV_M, 1'b0);
    chk(last_hit && last_ill && (last_kind == ILL_PRIV),
        "dcsr from M outside debug: hit + ILL_PRIV");
    rd(CSR_DSCRATCH1, PRV_M, 1'b0);
    chk(last_hit && last_ill, "dscratch1 outside debug illegal");
    rd(12'h7B4, PRV_M, 1'b1);
    chk(!last_hit, "0x7B4 not claimed by debug CSR slice");

    // ---------------- Debug-only：M/S/U 全部非法，状态不变 -------------
    // 先在调试模式写一组非零值作为基线
    wr(CSR_DCSR, 64'h0000_0000_0000_8000, PRV_M, 1'b1);   // ebreakm=1
    chk(!last_ill, "dcsr write legal in debug mode");
    for (int p = 0; p < 3; p++) begin
      logic [1:0] pv;
      pv = (p == 0) ? PRV_M : (p == 1) ? PRV_S : PRV_U;
      rd(CSR_DCSR, pv, 1'b0);
      chk(last_ill && (last_kind == ILL_PRIV), $sformatf("dcsr read illegal prv=%0d", pv));
      wr(CSR_DCSR, 64'd0, pv, 1'b0);
      chk(last_ill && (last_kind == ILL_PRIV), $sformatf("dcsr write illegal prv=%0d", pv));
      wr(CSR_DPC, 64'hDEAD_BEEF_DEAD_BEEF, pv, 1'b0);
      chk(last_ill, $sformatf("dpc write illegal prv=%0d", pv));
      wr(CSR_DSCRATCH0, 64'hFFFF_FFFF_FFFF_FFFF, pv, 1'b0);
      chk(last_ill, $sformatf("dscratch0 write illegal prv=%0d", pv));
    end
    check_rd(CSR_DCSR, PRV_M, 1'b1, 64'h0000_0000_4000_8000,
             "dcsr unchanged by illegal writes");
    check_rd(CSR_DPC, PRV_M, 1'b1, 64'd0, "dpc unchanged by illegal writes");
    check_rd(CSR_DSCRATCH0, PRV_M, 1'b1, 64'd0, "dscratch0 unchanged by illegal writes");

    // ---------------- dcsr 字段：可写掩码 / 只读字段 -------------------
    wr(CSR_DCSR, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M, 1'b1);
    // 可写 = bits 15,13,12,11,10,9,8:6,4,2,1:0 = 0xBFD7；xdebugver/nmip 只读
    check_rd(CSR_DCSR, PRV_M, 1'b1, 64'h0000_0000_4000_BFD7,
             "dcsr all-ones writes only writable fields");
    chk(o_dcsr[DC_NMIP] == 1'b0, "nmip stuck 0");
    chk(o_dcsr[31:28] == 4'd4, "xdebugver stuck 4");
    chk(o_ebreak_en, "ebreak_en = ebreakm (prv=M)");
    chk(o_step && o_stepie && o_stopcount && o_mprven, "control bits all set");

    // prv WARL：2 -> 3
    wr(CSR_DCSR, 64'h0000_0000_0000_0002, PRV_M, 1'b1);
    chk(o_prv == 2'b11, "dcsr.prv write 2 -> 3 (WARL)");
    wr(CSR_DCSR, 64'h0000_0000_0000_0001, PRV_M, 1'b1);
    chk(o_prv == 2'b01, "dcsr.prv write 1 kept");
    wr(CSR_DCSR, 64'd0, PRV_M, 1'b1);
    chk(o_prv == 2'b00, "dcsr.prv write 0 kept");

    // cause 可写（DM 用抽象 CSR 写置原因）
    wr(CSR_DCSR, 64'h0000_0000_0000_01C0, PRV_M, 1'b1);
    chk(o_dcsr[8:6] == 3'd7, "dcsr.cause writable (7 stored)");
    wr(CSR_DCSR, 64'd0, PRV_M, 1'b1);

    // ebreak 使能按当前特权选择
    wr(CSR_DCSR, (64'd1 << DC_EBREAKM) | (64'd1 << DC_EBREAKS) | (64'd1 << DC_EBREAKU),
       PRV_M, 1'b1);
    i_prv = PRV_M; #1; chk(o_ebreak_en, "ebreak_en M <- ebreakm");
    i_prv = PRV_S; #1; chk(o_ebreak_en, "ebreak_en S <- ebreaks");
    i_prv = PRV_U; #1; chk(o_ebreak_en, "ebreak_en U <- ebreaku");
    wr(CSR_DCSR, (64'd1 << DC_EBREAKM), PRV_M, 1'b1);
    i_prv = PRV_S; #1; chk(!o_ebreak_en, "ebreak_en S 0 when only ebreakm set");
    i_prv = PRV_U; #1; chk(!o_ebreak_en, "ebreak_en U 0 when only ebreakm set");
    i_prv = PRV_M; #1; chk(o_ebreak_en, "ebreak_en M 1 when ebreakm set");

    // ---------------- csrrs / csrrc / rd=x0 ----------------------------
    wr(CSR_DCSR, 64'd0, PRV_M, 1'b1);
    access(CSR_DCSR, CSR_RS, (64'd1 << DC_EBREAKM) | (64'd1 << DC_STEP), PRV_M, 1'b1);
    chk(o_dcsr[DC_EBREAKM] && o_dcsr[DC_STEP], "csrrs sets ebreakm|step");
    access(CSR_DCSR, CSR_RC, (64'd1 << DC_STEP), PRV_M, 1'b1);
    chk(o_dcsr[DC_EBREAKM] && !o_dcsr[DC_STEP], "csrrc clears step only");
    chk(!last_ill, "csrrs/csrrc legal in debug mode");
    // csrrw rd=x0：只写不读
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = CSR_DCSR; i_commit_op = CSR_RW;
    i_commit_wdata = 64'd0; i_commit_rd_is_x0 = 1'b1; i_prv = PRV_M; i_dbg_mode = 1'b1;
    #1;
    chk(o_rdata == 64'd0, "csrrw rd=x0 suppresses read data");
    @(posedge clk); @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP; i_commit_rd_is_x0 = 1'b0;
    @(posedge clk); #1;
    chk(o_dcsr == 64'h0000_0000_4000_0000, "csrrw rd=x0 still writes (dcsr=reset)");

    // ---------------- dpc / dscratch -----------------------------------
    wr(CSR_DPC, 64'h1234_5678_9ABC_DEFB, PRV_M, 1'b1);
    check_rd(CSR_DPC, PRV_M, 1'b1, 64'h1234_5678_9ABC_DEFA,
             "dpc bit0 cleared, bit1 kept (C ext)");
    wr(CSR_DSCRATCH0, 64'hA5A5_5A5A_0123_4567, PRV_M, 1'b1);
    wr(CSR_DSCRATCH1, 64'h0123_4567_89AB_CDEF, PRV_M, 1'b1);
    check_rd(CSR_DSCRATCH0, PRV_M, 1'b1, 64'hA5A5_5A5A_0123_4567, "dscratch0 round-trip");
    check_rd(CSR_DSCRATCH1, PRV_M, 1'b1, 64'h0123_4567_89AB_CDEF, "dscratch1 round-trip");

    // ---------------- 进入调试：cause / prv / dpc ----------------------
    // cause=1（ebreak）：pc 是**下一条指令地址**；bit0 清零、bit1 保留
    dbg_enter(4'd1, VA_W'(64'h0000_0000_8000_1235), PRV_S);
    chk(o_dcsr[8:6] == 3'd1, "entry cause 1 (ebreak)");
    chk(o_prv == PRV_S, "entry prv = S");
    chk(o_dpc == 64'h0000_0000_8000_1234, "entry dpc bit0 cleared");
    // cause=2（trigger）
    dbg_enter(4'd2, VA_W'(64'h0000_0000_8000_2000), PRV_U);
    chk(o_dcsr[8:6] == 3'd2 && o_prv == PRV_U, "entry cause 2 (trigger) + prv U");
    chk(o_dpc == 64'h0000_0000_8000_2000, "entry dpc = even pc");
    // cause=3（haltreq，同步调试请求）
    dbg_enter(4'd3, VA_W'(64'h0000_0000_8000_3004), PRV_M);
    chk(o_dcsr[8:6] == 3'd3 && o_prv == PRV_M, "entry cause 3 (haltreq) + prv M");
    // cause=4（step）
    dbg_enter(4'd4, VA_W'(64'h0000_0000_8000_4008), PRV_M);
    chk(o_dcsr[8:6] == 3'd4, "entry cause 4 (step)");
    // cause=5（resethaltreq）
    dbg_enter(4'd5, VA_W'(64'h0000_0000_8000_0000), PRV_M);
    chk(o_dcsr[8:6] == 3'd5, "entry cause 5 (resethaltreq)");
    // 异步 halt（4 bit 编码 8，A-DBG-3）：dcsr.cause 只有 3 bit ⇒ 记 haltreq(3)
    dbg_enter(4'd8, VA_W'(64'h0000_0000_8000_5800), PRV_M);
    chk(o_dcsr[8:6] == 3'd3, "async halt cause 8 -> dcsr.cause 3");
    // prv 保留编码 2 收敛到 3
    dbg_enter(4'd3, VA_W'(64'h0000_0000_8000_5000), 2'b10);
    chk(o_prv == 2'b11, "entry prv 2 -> 3 (WARL)");
    // 进入不扰动 dcsr 的其它字段与 dscratch
    chk(o_dcsr[31:28] == 4'd4, "entry keeps xdebugver");
    chk(o_dscratch0 == 64'hA5A5_5A5A_0123_4567, "entry keeps dscratch0");
    chk(o_dscratch1 == 64'h0123_4567_89AB_CDEF, "entry keeps dscratch1");

    // 进入与提交写同拍：进入优先
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = CSR_DCSR; i_commit_op = CSR_RW;
    i_commit_wdata = (64'd7 << DC_CAUSE_L); i_prv = PRV_M; i_dbg_mode = 1'b1;
    i_dbg_entry = 1'b1; i_dbg_entry_cause = 4'd3;
    i_dbg_entry_pc = VA_W'(64'h0000_0000_8000_6000); i_dbg_entry_prv = PRV_S;
    @(posedge clk); @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP; i_dbg_entry = 1'b0;
    @(posedge clk); #1;
    chk(o_dcsr[8:6] == 3'd3, "entry wins over same-cycle dcsr write (cause)");
    chk(o_prv == PRV_S, "entry wins over same-cycle dcsr write (prv)");
    chk(o_dpc == 64'h0000_0000_8000_6000, "entry wins over same-cycle dcsr write (dpc)");

    // ---------------- o_mem_prv：mprven & MPRV -> MPP -------------------
    // mprven=1
    wr(CSR_DCSR, (64'd1 << DC_MPRVEN), PRV_M, 1'b1);
    i_mstatus = (64'd1 << MS_MPRV) | (64'd1 << MS_MPP_L);   // MPRV=1, MPP=S
    #1;
    chk(o_mem_prv == PRV_S, "mem_prv = MPP when mprven & MPRV");
    i_mstatus = 64'd0;   // MPRV=0
    #1;
    chk(o_mem_prv == PRV_M, "mem_prv = M when MPRV=0");
    // mprven=0
    wr(CSR_DCSR, 64'd0, PRV_M, 1'b1);
    i_mstatus = (64'd1 << MS_MPRV) | (64'd3 << MS_MPP_L);    // MPRV=1, MPP=M
    #1;
    chk(o_mem_prv == PRV_M, "mem_prv = M when mprven=0");
    i_mstatus = 64'd0;

    // ---------------- 结果 --------------------------------------------
    repeat (2) @(posedge clk);
    $display("TB dbg_csr: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_dbg_csr failures");
    $finish;
  end

endmodule
