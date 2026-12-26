// tb_vec_ctrl.sv — openpif_vec_ctrl（RVV 1.0 P1：vset 族 + 向量 CSR）单元 TB
//
// 判据（逐条独立于 DUT 实现：期望值来自 RVV 1.0 §6.2/§6.3 与本仓 golden
// `models/iss/internal/cpu/exec_rvv_vset_test.go` / `vstate_test.go` 的用例，不调用 DUT 的函数）：
//   A. 复位值：vtype=0（e8,m1、不置 vill）、vl/vstart/vxrm/vxsat=0、vlenb=16；
//   B. SEW×LMUL 全组合（4×7=28）：合法组合的 vl=VLMAX，非法组合 vill（vl=0、vtype=1<<63）；
//   C. vl 三条规则（AVL<VLMAX / =VLMAX / 之间取 ceil / =2VLMAX / ≫VLMAX / AVL=0）；
//   D. rs1=x0 ⇒ AVL=VLMAX；rd=x0 ⇒ 不写 GPR 但仍更新 vl/vtype；
//   E. vsetvl 的 vtype 取 rs2 全 64 bit：保留位/bit63 非 0 ⇒ vill（不陷入）；
//   F. vstart 被配置指令清零、被 CSR 写按 7 bit 截断；
//   G. 7 条向量 CSR 的读视图/命中/只读属性/写语义（vcsr 与 vxsat/vxrm 同源）；
//   H. o_state_dirty 在配置指令拍有效。
//
// 用法：verilator --binary --timing ... tb_vec_ctrl.sv 后直接运行（见 run.sh）。
`timescale 1ns/1ps

module tb_vec_ctrl;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_vec_defs_pkg::*;

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;

  logic        set_valid = 1'b0;
  logic [63:0] set_vtype = 64'd0;
  logic [63:0] set_avl   = 64'd0;
  logic        set_avl_vlmax = 1'b0;
  logic        set_rd_x0 = 1'b0;
  logic        set_ready;
  logic [63:0] set_rd;
  logic        set_wr_rd;
  logic        set_vill;
  logic        state_dirty;

  logic [11:0] csr_addr = 12'd0;
  logic [63:0] csr_rdata;
  logic        csr_hit, csr_ro;

  logic        csr_we = 1'b0;
  logic [11:0] csr_addr_w = 12'd0;
  logic [VEC_VSTART_W-1:0] csr_wdata = '0;
  logic        csr_wr_illegal;

  // 退休侧饱和置位口（core_top 的 pending 折入；I 段逐条验证其合并语义）
  logic        vxsat_set = 1'b0;
  logic        vxsat_set_last = 1'b1;

  logic [63:0] o_vtype;
  logic [VEC_VL_W-1:0]     o_vl;
  logic [VEC_VSTART_W-1:0] o_vstart;
  logic [1:0]  o_vxrm;
  logic        o_vxsat, o_vill;

  int npass = 0, nfail = 0, nchk = 0;

  always #5 clk = ~clk;

  openpif_vec_ctrl #(.RVV_EN(1'b1)) dut (
    .clk(clk), .rst_n(rst_n),
    .i_set_valid(set_valid), .i_set_vtype(set_vtype), .i_set_avl(set_avl),
    .i_set_avl_vlmax(set_avl_vlmax), .i_set_rd_x0(set_rd_x0),
    .o_set_ready(set_ready), .o_set_rd(set_rd), .o_set_wr_rd(set_wr_rd),
    .o_set_vill(set_vill), .o_state_dirty(state_dirty),
    .i_csr_addr(csr_addr), .o_csr_rdata(csr_rdata), .o_csr_hit(csr_hit),
    .o_csr_ro(csr_ro),
    .i_csr_we(csr_we), .i_csr_addr_w(csr_addr_w), .i_csr_wdata(csr_wdata),
    .i_vxsat_set(vxsat_set), .i_vxsat_set_last(vxsat_set_last),
    .o_csr_wr_illegal(csr_wr_illegal),
    .o_vtype(o_vtype), .o_vl(o_vl), .o_vstart(o_vstart), .o_vxrm(o_vxrm),
    .o_vxsat(o_vxsat), .o_vill(o_vill)
  );

  // ---------------------------------------------------------------- helpers
  task automatic chk(input logic cond, input string what);
    nchk++;
    if (cond) npass++;
    else begin
      nfail++;
      if (nfail < 40) $display("FAIL: %s", what);
    end
  endtask

  task automatic chke(input logic [63:0] got, input logic [63:0] exp, input string what);
    nchk++;
    if (got === exp) npass++;
    else begin
      nfail++;
      if (nfail < 40) $display("FAIL: %s (got=0x%0h exp=0x%0h)", what, got, exp);
    end
  endtask

  // vtypei 立即数（11 bit）：{reserved[10:8], vma(bit7), vta(bit6), vsew[5:3], vlmul[2:0]}
  function automatic logic [63:0] vt_imm(input int sew_code, input int lmul_code,
                                         input bit vta, input bit vma);
    vt_imm = {53'd0, vma, vta, 3'(sew_code), 3'(lmul_code)};
  endfunction

  // 期望 VLMAX 表（独立字面量）：[SEW 8/16/32/64][m1,m2,m4,m8,mf2,mf4,mf8]
  // LMUL 编码序：m1=0, m2=1, m4=2, m8=3, mf2=7, mf4=6, mf8=5
  localparam int LMUL_CODE[7] = '{0, 1, 2, 3, 7, 6, 5};
  localparam int VLMAX_TAB[4][7] = '{
    '{16, 32, 64, 128, 8, 4, 2},   // SEW=8
    '{ 8, 16, 32,  64, 4, 2, 1},   // SEW=16
    '{ 4,  8, 16,  32, 2, 1, 0},   // SEW=32（mf8 → 0 ⇒ vill）
    '{ 2,  4,  8,  16, 1, 0, 0}    // SEW=64（mf4/mf8 → 0 ⇒ vill）
  };

  // 执行一条配置指令：组合结果同拍可查，状态在下一个上升沿落库
  task automatic do_vset(input logic [63:0] vty, input logic [63:0] avl,
                         input logic avl_vlmax, input logic rd_x0);
    set_vtype     = vty;
    set_avl       = avl;
    set_avl_vlmax = avl_vlmax;
    set_rd_x0     = rd_x0;
    set_valid     = 1'b1;
    #1;
    @(posedge clk);
    #1;
    set_valid     = 1'b0;
    #1;
  endtask

  logic        last_wr_illegal;
  task automatic do_csr_wr(input logic [11:0] addr, input logic [VEC_VSTART_W-1:0] wdata);
    csr_addr_w = addr;
    csr_wdata  = wdata;
    csr_we     = 1'b1;
    #1;
    last_wr_illegal = csr_wr_illegal;    // 组合判决：在 we 有效拍采样
    @(posedge clk);
    #1;
    csr_we     = 1'b0;
    #1;
  endtask

  task automatic read_csr(input logic [11:0] addr);
    csr_addr = addr;
    #1;
  endtask

  // 退休侧饱和置位脉冲（单拍）。`set_last` = 该事件是否晚于同拍 CSR 写。
  task automatic do_vxsat_set(input logic set_last);
    vxsat_set      = 1'b1;
    vxsat_set_last = set_last;
    #1;
    @(posedge clk);
    #1;
    vxsat_set      = 1'b0;
    vxsat_set_last = 1'b1;
    #1;
  endtask

  // 同拍：CSR 写 + 饱和置位（验证程序序合并）
  task automatic do_csr_wr_and_set(input logic [11:0] addr,
                                   input logic [VEC_VSTART_W-1:0] wdata,
                                   input logic set_last);
    csr_addr_w     = addr;
    csr_wdata      = wdata;
    csr_we         = 1'b1;
    vxsat_set      = 1'b1;
    vxsat_set_last = set_last;
    #1;
    @(posedge clk);
    #1;
    csr_we         = 1'b0;
    vxsat_set      = 1'b0;
    vxsat_set_last = 1'b1;
    #1;
  endtask

  // ---------------------------------------------------------------- 主流程
  int          s, l, vlmax_exp;
  logic [63:0] vt_exp;
  int          avl_cases[5];
  int          vl_exp[5];
  logic [63:0] rd_q;

  initial begin
    // ---- A. 复位值 -----------------------------------------------------
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk); #1;

    chke(o_vtype,  64'd0, "A1 复位 vtype=0（e8,m1）");
    chke(o_vl,     64'd0, "A2 复位 vl=0");
    chke(o_vstart, 64'd0, "A3 复位 vstart=0");
    chke(o_vxrm,   64'd0, "A4 复位 vxrm=0");
    chke(o_vxsat,  64'd0, "A5 复位 vxsat=0");
    chk (o_vill === 1'b0, "A6 复位不置 vill");
    chk (set_ready === 1'b1, "A7 o_set_ready 恒 1");

    // ---- G1. 复位后 CSR 读视图 -----------------------------------------
    read_csr(VEC_CSR_VLENB);
    chke(csr_rdata, 64'd16, "G1 vlenb=16");
    chk (csr_hit === 1'b1, "G2 vlenb 命中");
    chk (csr_ro  === 1'b1, "G3 vlenb 只读");
    read_csr(VEC_CSR_VL);
    chke(csr_rdata, 64'd0, "G4 vl 读到 0");
    chk (csr_hit && csr_ro, "G5 vl 命中且只读");
    read_csr(VEC_CSR_VTYPE);
    chke(csr_rdata, 64'd0, "G6 vtype 读到 0");
    chk (csr_hit && csr_ro, "G7 vtype 命中且只读");
    read_csr(VEC_CSR_VSTART);
    chke(csr_rdata, 64'd0, "G8 vstart 读到 0");
    chk (csr_hit && !csr_ro, "G9 vstart 可写");
    read_csr(VEC_CSR_VXSAT);
    chk (csr_hit && !csr_ro && (csr_rdata == 64'd0), "G10 vxsat 可写、复位 0");
    read_csr(VEC_CSR_VXRM);
    chk (csr_hit && !csr_ro && (csr_rdata == 64'd0), "G11 vxrm 可写、复位 0");
    read_csr(VEC_CSR_VCSR);
    chk (csr_hit && !csr_ro && (csr_rdata == 64'd0), "G12 vcsr 可写、复位 0");
    read_csr(12'h300);
    chk (csr_hit === 1'b0, "G13 非向量 CSR 不命中");

    // ---- B. SEW×LMUL 全组合 --------------------------------------------
    for (s = 0; s < 4; s++) begin
      for (l = 0; l < 7; l++) begin
        vlmax_exp = VLMAX_TAB[s][l];
        vt_exp    = vt_imm(s, LMUL_CODE[l], 1'b1, 1'b1);
        do_vset(vt_exp, 64'd0, 1'b1, 1'b0);       // rs1=x0 ⇒ AVL=VLMAX
        if (vlmax_exp == 0) begin
          chke(set_rd,  64'd0, $sformatf("B e%d lmul%d 非法 → rd=0", 8 << s, LMUL_CODE[l]));
          chke(o_vtype, 64'h8000_0000_0000_0000, $sformatf("B e%d lmul%d → vill", 8 << s, LMUL_CODE[l]));
          chk (set_vill === 1'b1, $sformatf("B e%d lmul%d set_vill=1", 8 << s, LMUL_CODE[l]));
          chk (o_vill === 1'b1,   $sformatf("B e%d lmul%d o_vill=1", 8 << s, LMUL_CODE[l]));
        end else begin
          chke(set_rd,  64'(vlmax_exp), $sformatf("B e%d lmul%d vl=VLMAX", 8 << s, LMUL_CODE[l]));
          chke(o_vl,    64'(vlmax_exp), $sformatf("B e%d lmul%d 状态 vl", 8 << s, LMUL_CODE[l]));
          chke(o_vtype, vt_exp,         $sformatf("B e%d lmul%d vtype 回读", 8 << s, LMUL_CODE[l]));
          chk (set_vill === 1'b0 && o_vill === 1'b0,
               $sformatf("B e%d lmul%d 不置 vill", 8 << s, LMUL_CODE[l]));
        end
        chke(o_vstart, 64'd0, "B 配置指令清零 vstart");
      end
    end

    // ---- C. vl 三条规则（e8,m1 → VLMAX=16）-----------------------------
    avl_cases[0] = 5;    vl_exp[0] = 5;    // AVL < VLMAX
    avl_cases[1] = 16;   vl_exp[1] = 16;   // AVL = VLMAX
    avl_cases[2] = 17;   vl_exp[2] = 9;    // ceil(17/2)
    avl_cases[3] = 31;   vl_exp[3] = 16;   // ceil(31/2)=16
    avl_cases[4] = 1000; vl_exp[4] = 16;   // AVL ≫ VLMAX
    for (l = 0; l < 5; l++) begin
      do_vset(vt_imm(0, 0, 1, 1), 64'(avl_cases[l]), 1'b0, 1'b0);
      chke(set_rd, 64'(vl_exp[l]), $sformatf("C1 e8,m1 avl=%0d → vl", avl_cases[l]));
    end
    // e32,m1 → VLMAX=4（AVL=6 → ceil(6/2)=3；AVL=8 → 4）
    do_vset(vt_imm(2, 0, 1, 1), 64'd6, 1'b0, 1'b0);
    chke(set_rd, 64'd3, "C2 e32,m1 avl=6 → 3");
    do_vset(vt_imm(2, 0, 1, 1), 64'd8, 1'b0, 1'b0);
    chke(set_rd, 64'd4, "C3 e32,m1 avl=8 → 4");
    do_vset(vt_imm(2, 0, 1, 1), 64'd3, 1'b0, 1'b0);
    chke(set_rd, 64'd3, "C4 e32,m1 avl=3 → 3");
    // e64,m1 → VLMAX=2
    do_vset(vt_imm(3, 0, 1, 1), 64'd1, 1'b0, 1'b0);
    chke(set_rd, 64'd1, "C5 e64,m1 avl=1 → 1");
    do_vset(vt_imm(3, 0, 1, 1), 64'd3, 1'b0, 1'b0);
    chke(set_rd, 64'd2, "C6 e64,m1 avl=3 → 2（≥2VLMAX）");
    // e8,mf8 → VLMAX=2
    do_vset(vt_imm(0, 5, 1, 1), 64'd3, 1'b0, 1'b0);
    chke(set_rd, 64'd2, "C7 e8,mf8 avl=3 → 2");
    // e8,m8 → VLMAX=128
    do_vset(vt_imm(0, 3, 1, 1), 64'd100, 1'b0, 1'b0);
    chke(set_rd, 64'd100, "C8 e8,m8 avl=100 → 100");
    do_vset(vt_imm(0, 3, 1, 1), 64'd128, 1'b0, 1'b0);
    chke(set_rd, 64'd128, "C9 e8,m8 avl=128 → 128");
    do_vset(vt_imm(0, 3, 1, 1), 64'd129, 1'b0, 1'b0);
    chke(set_rd, 64'd65, "C10 e8,m8 avl=129 → ceil(129/2)=65");
    do_vset(vt_imm(0, 3, 1, 1), 64'd0, 1'b0, 1'b0);
    chke(set_rd, 64'd0, "C11 avl=0 → vl=0");
    // VLMAX=1 的边界（e16,mf8）
    do_vset(vt_imm(1, 5, 1, 1), 64'd1, 1'b1, 1'b0);
    chke(set_rd, 64'd1, "C12 e16,mf8 rs1=x0 → 1");
    do_vset(vt_imm(1, 5, 1, 1), 64'd2, 1'b0, 1'b0);
    chke(set_rd, 64'd1, "C13 e16,mf8 avl=2 → 1（=2VLMAX）");

    // ---- D. rs1=x0 / rd=x0 ---------------------------------------------
    do_vset(vt_imm(0, 1, 1, 1), 64'd3, 1'b1, 1'b1);   // e8,m2 VLMAX=32，rd=x0
    chke(set_rd, 64'd32, "D1 rs1=x0 ⇒ AVL=VLMAX（忽略 avl 输入）");
    chk (set_wr_rd === 1'b0, "D2 rd=x0 ⇒ 不写 GPR");
    chke(o_vl, 64'd32, "D3 rd=x0 仍更新 vl");
    chke(o_vtype, vt_imm(0, 1, 1, 1), "D4 rd=x0 仍更新 vtype");
    do_vset(vt_imm(0, 1, 1, 1), 64'd3, 1'b0, 1'b0);   // rd!=x0，AVL=3
    chk (set_wr_rd === 1'b1, "D5 rd!=x0 ⇒ 写 GPR");
    chke(set_rd, 64'd3, "D6 rd!=x0 时 vl=AVL=3");

    // ---- E. vsetvl 的 rs2 全 64 bit -------------------------------------
    do_vset(64'h0000_0000_0000_0100, 64'd4, 1'b0, 1'b0);   // bit8 保留位非 0
    chke(o_vtype, 64'h8000_0000_0000_0000, "E1 rs2 保留位 bit8 → vill");
    chke(set_rd, 64'd0, "E2 vill 时 rd=0");
    chke(o_vl, 64'd0, "E3 vill 时 vl=0");
    do_vset(64'h0000_0000_0010_0000, 64'd4, 1'b0, 1'b0);   // bit20 非 0
    chke(o_vtype, 64'h8000_0000_0000_0000, "E4 rs2 高位非 0 → vill");
    do_vset(64'h8000_0000_0000_0000, 64'd4, 1'b0, 1'b0);   // vill 位已置
    chke(o_vtype, 64'h8000_0000_0000_0000, "E5 rs2 vill 位 → vill");
    do_vset(64'h0000_0000_0000_0004, 64'd4, 1'b0, 1'b0);   // vlmul=4 保留
    chke(o_vtype, 64'h8000_0000_0000_0000, "E6 vlmul=4 → vill");
    do_vset(64'h0000_0000_0000_0020, 64'd4, 1'b0, 1'b0);   // vsew=4
    chke(o_vtype, 64'h8000_0000_0000_0000, "E7 vsew=4 → vill");
    do_vset(64'h0000_0000_0000_001e, 64'd4, 1'b0, 1'b0);   // e64,mf4 → VLMAX=0
    chke(o_vtype, 64'h8000_0000_0000_0000, "E8 e64,mf4 → vill");
    do_vset(64'h0000_0000_0000_00c8, 64'd4, 1'b0, 1'b0);   // e8,m8,vta,vma
    chke(o_vtype, 64'h0000_0000_0000_00c8, "E9 合法 vtype 原样回读（sew/lmul/vta/vma）");
    do_vset(64'h0000_0000_0000_0000, 64'd4, 1'b0, 1'b0);   // vtype=0 → e8,m1
    chke(o_vtype, 64'd0, "E10 vtype=0 合法（e8,m1）");
    chke(o_vill, 1'b0, "E11 vill 被清");

    // ---- F. vstart 清零与截断 -------------------------------------------
    do_csr_wr(VEC_CSR_VSTART, 7'd5);
    chke(o_vstart, 64'd5, "F1 vstart 可写");
    do_vset(vt_imm(0, 0, 1, 1), 64'd4, 1'b0, 1'b0);
    chke(o_vstart, 64'd0, "F2 配置指令清零 vstart");
    do_csr_wr(VEC_CSR_VSTART, 7'h7F);
    chke(last_wr_illegal, 1'b0, "F3 写 vstart 不报非法");
    chke(o_vstart, 64'h7f, "F4 vstart 截断到 7 bit（VLEN=128）");
    read_csr(VEC_CSR_VSTART);
    chke(csr_rdata, 64'h7f, "F5 vstart 读回 0x7f");

    // ---- G3. CSR 写语义 ------------------------------------------------
    do_csr_wr(VEC_CSR_VXSAT, 7'h7F);
    chke(o_vxsat, 64'd1, "G14 vxsat 只保留 bit0");
    do_csr_wr(VEC_CSR_VXSAT, 7'd0);
    chke(o_vxsat, 64'd0, "G15 vxsat 可清零");
    do_csr_wr(VEC_CSR_VXRM, 7'h7F);
    chke(o_vxrm, 3, "G16 vxrm 只保留 2 bit");
    do_csr_wr(VEC_CSR_VCSR, 7'd0);
    chke(o_vxrm, 0, "G17 vcsr 清 vxrm");
    do_csr_wr(VEC_CSR_VCSR, 7'h06);          // vxrm=3, vxsat=0
    chke(o_vxrm, 3, "G18 vcsr[2:1] → vxrm");
    chke(o_vxsat, 0, "G19 vcsr[0]=0 → vxsat=0");
    do_csr_wr(VEC_CSR_VCSR, 7'h05);          // vxrm=2, vxsat=1
    chke(o_vxrm, 2, "G20 vcsr[2:1]=2 → vxrm=2");
    chke(o_vxsat, 1, "G21 vcsr[0]=1 → vxsat=1");
    read_csr(VEC_CSR_VCSR);
    chke(csr_rdata, 64'h5, "G22 vcsr 读回 {vxrm,vxsat}");
    read_csr(VEC_CSR_VXSAT);
    chke(csr_rdata, 64'd1, "G23 vxsat 与 vcsr 同源");
    read_csr(VEC_CSR_VXRM);
    chke(csr_rdata, 64'd2, "G24 vxrm 与 vcsr 同源");

    // 只读 CSR 写 ⇒ 非法，且状态不变
    do_vset(vt_imm(2, 1, 1, 1), 64'd5, 1'b0, 1'b0);     // e32,m2 → VLMAX=8，vl=5
    rd_q = o_vl;
    do_csr_wr(VEC_CSR_VL, 7'd99);
    chk (last_wr_illegal === 1'b1, "G25 写 vl → 非法");
    chke(o_vl, rd_q, "G26 写 vl 不改变状态");
    do_csr_wr(VEC_CSR_VTYPE, 7'd0);
    chk (last_wr_illegal === 1'b1, "G27 写 vtype → 非法");
    chke(o_vtype, vt_imm(2, 1, 1, 1), "G28 写 vtype 不改变状态");
    do_csr_wr(VEC_CSR_VLENB, 7'd1);
    chk (last_wr_illegal === 1'b1, "G29 写 vlenb → 非法");
    read_csr(VEC_CSR_VLENB);
    chke(csr_rdata, 64'd16, "G30 vlenb 不受写影响");

    // ---- H. o_state_dirty ----------------------------------------------
    set_vtype = vt_imm(0, 0, 1, 1); set_avl = 64'd2; set_avl_vlmax = 1'b0;
    set_rd_x0 = 1'b0; set_valid = 1'b1; #1;
    chk (state_dirty === 1'b1, "H1 配置指令拍 state_dirty=1");
    set_valid = 1'b0; #1;
    chk (state_dirty === 1'b0, "H2 无配置指令时 state_dirty=0");

    // ---- I. vxsat sticky：退休侧置位 + 软件写的程序序合并 ----------------
    //  （CodeReview H1：置位源从"完成拍"改成"提交拍"，本段钉住合并语义）
    do_csr_wr(VEC_CSR_VXSAT, 7'd0);
    chke(o_vxsat, 64'd0, "I0 前置：vxsat 清零");
    do_vxsat_set(1'b1);                        #1;
    chke(o_vxsat, 64'd1, "I1 提交拍饱和事件 ⇒ vxsat=1");
    repeat (3) @(posedge clk); #1;
    chke(o_vxsat, 64'd1, "I2 sticky：无新事件保持 1");
    // 非 vxsat 的 CSR 写不影响 sticky
    do_csr_wr(VEC_CSR_VSTART, 7'd3);           #1;
    chke(o_vxsat, 64'd1, "I3 vstart 写不影响 vxsat");
    do_vset(vt_imm(0, 0, 1, 1), 64'd2, 1'b0, 1'b0);
    chke(o_vxsat, 64'd1, "I4 vset 不影响 vxsat");
    // 软件清零（sticky 的唯一清零路径）
    do_csr_wr(VEC_CSR_VXSAT, 7'd0);            #1;
    chke(o_vxsat, 64'd0, "I5 软件写 0 ⇒ vxsat=0");
    // 同拍：软件写 0 更年轻（set_last=0）⇒ 写值覆盖置位
    do_csr_wr_and_set(VEC_CSR_VXSAT, 7'd0, 1'b0);  #1;
    chke(o_vxsat, 64'd0, "I6 同拍 写0(更年轻) + 置位 ⇒ 0（写值胜）");
    // 同拍：置位更年轻（set_last=1）⇒ OR 进写值
    do_csr_wr_and_set(VEC_CSR_VXSAT, 7'd0, 1'b1);  #1;
    chke(o_vxsat, 64'd1, "I7 同拍 写0(更老) + 置位(更年轻) ⇒ 1（置位胜）");
    do_csr_wr(VEC_CSR_VXSAT, 7'd0);            #1;
    // 同拍：vcsr 写（vxrm=2, vxsat=0）+ 置位
    do_csr_wr_and_set(VEC_CSR_VCSR, 7'h04, 1'b0);  #1;
    chke(o_vxsat, 64'd0, "I8 同拍 vcsr 写0(更年轻) + 置位 ⇒ 0");
    chke(o_vxrm,  64'd2, "I9 同拍 vcsr 写仍落 vxrm");
    do_csr_wr_and_set(VEC_CSR_VCSR, 7'h04, 1'b1);  #1;
    chke(o_vxsat, 64'd1, "I10 同拍 vcsr 写0(更老) + 置位 ⇒ 1");
    // 无 CSR 写、置位单拍：多余置位不改变已置位的 sticky（幂等）
    do_vxsat_set(1'b1);                        #1;
    chke(o_vxsat, 64'd1, "I11 重复置位幂等");
    do_csr_wr(VEC_CSR_VXSAT, 7'd0);            #1;

    // ---- 汇总 ----------------------------------------------------------
    $display("TB vec_ctrl: checks=%0d PASS=%0d FAIL=%0d", nchk, npass, nfail);
    if (nfail == 0) $display("RESULT: PASS");
    else            $display("RESULT: FAIL");
    $finish;
  end

endmodule
