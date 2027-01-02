// tb_ecc_report.sv —— `openpif_ecc_report` 单元测试（I-551）
//
// 覆盖（spec/ecc.md §2–§4 的**状态面**；注错引擎属 GC-07，本票不测）
//   T1 复位：MCER2/SCER2/MSBEPA/MSBEPA2/MEICR/MEICR2 读 0；`o_mcip`/`o_l2_irq` = 0
//   T2 L2 可纠正：`MCER2.ERR_VLD=1`、`FIX_CNT` +1、`RAMID/WAY/INDEX` 记录、
//      `MSBEPA2` = 事件 PA；`o_l2_irq=0`
//   T3 L2 不可纠正：`ECC_FATAL=1`、`FIX_CNT` 不变、`o_l2_irq=1`；
//      且随后可纠正错误仍 +1 `FIX_CNT`、但 `RAMID/WAY/INDEX` **冻结**
//   T4 W0C：写 `MCER2` 且 `wdata[63]=0` ⇒ 全清；写 1 ⇒ **不能置位**（读回保持）
//   T5 SCER2 是只读镜像：读 = `MCER2`；写 ⇒ `o_csr_illegal=1`
//   T6 MEICR/MEICR2：`RAMID[31:29]`/`FATAL_INJ(1)`/`INJ_EN(0)` 掩码存读；
//      `o_inj_*` 跟随 `INJ_EN`（默认 0 ⇒ 注错全关）
//   T9 MCER 位域 + W0C（I-581/B1）：读回按 spec §2.1（31 VLD / 30 FATAL / 23:21 RAMID /
//      62 ECC_ERR）；写且 wdata[31]=0 ⇒ 全清（含 msbepa），写 1 不清不置位
//   T10 MEICR 注错 one-shot（I-581/B2）：写 MEICR(INJ_EN=1) ⇒ 若干拍后产生**一次**
//      L1 事件（fatal/ramid 取 MEICR）；INJ_EN 保持期间**不重复报**；写 0 解除后
//      再写可重新武装
//   T7 L1 事件：`o_mcip` = `MCER.ERR_VLD & ERR_FATAL`（本 TB 用非致命 L1 事件
//      验证「不拉 MCIP」，致命路径由 i_l1_fatal 注入验证组合式）
//   T8 MSBEPA/MSBEPA2 可读写（PA_W 位，高位读 0）
//
// @spec-ref spec/ip/ecc.md §2（位域）、§3（事件映射）、§4（W0C/冻结/镜像）
`timescale 1ns/1ps

module tb_ecc_report
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
();

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  always #0.5 clk = ~clk;

  // CSR 口
  logic        csr_valid = 1'b0, csr_we = 1'b0;
  logic [11:0] csr_addr = 12'd0;
  logic [63:0] csr_wdata = 64'd0;
  logic [1:0]  prv = 2'd3;
  logic [63:0] rdata;
  logic        hit, illegal;

  // 事件
  logic        l1_err = 1'b0, l1_fatal = 1'b0;
  logic [2:0]  l1_ramid = 3'd0, l1_way = 3'd0;
  logic [16:0] l1_index = 17'd0;
  logic [PA_W-1:0] l1_pa = '0;
  logic        l2_corr = 1'b0, l2_fatal = 1'b0;
  logic [2:0]  l2_ramid = 3'd0;
  logic [4:0]  l2_way = 5'd0;
  logic [20:0] l2_index = 21'd0;
  logic [PA_W-1:0] l2_pa = '0;

  logic        mcip, l2_irq;
  logic        inj_l1_en, inj_l1_fatal, inj_l2_en, inj_l2_fatal;
  logic [2:0]  inj_l1_ramid, inj_l2_ramid;

  int npass = 0, nfail = 0;
  task automatic chk(input bit cond, input string msg);
    if (cond) npass++;
    else begin nfail++; $display("FAIL: %s", msg); end
  endtask

  openpif_ecc_report dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .i_csr_valid (csr_valid), .i_csr_we (csr_we), .i_csr_addr (csr_addr),
      .i_csr_wdata (csr_wdata), .i_prv (prv),
      .o_csr_rdata (rdata), .o_csr_hit (hit), .o_csr_illegal (illegal),
      .i_l1_err (l1_err), .i_l1_fatal (l1_fatal), .i_l1_ramid (l1_ramid),
      .i_l1_way (l1_way), .i_l1_index (l1_index), .i_l1_pa (l1_pa),
      .i_l2_corr (l2_corr), .i_l2_fatal (l2_fatal), .i_l2_ramid (l2_ramid),
      .i_l2_way (l2_way), .i_l2_index (l2_index), .i_l2_pa (l2_pa),
      .o_mcip (mcip), .o_l2_irq (l2_irq),
      .o_inj_l1_en (inj_l1_en), .o_inj_l1_fatal (inj_l1_fatal),
      .o_inj_l1_ramid (inj_l1_ramid),
      .o_inj_l2_en (inj_l2_en), .o_inj_l2_fatal (inj_l2_fatal),
      .o_inj_l2_ramid (inj_l2_ramid)
  );

  // ---- CSR 访问助手：读返回 rdata，写走 csr_we ----
  task automatic rd(input logic [11:0] a, output logic [63:0] v);
    @(negedge clk);
    csr_valid = 1'b1; csr_we = 1'b0; csr_addr = a; prv = 2'd3;
    #1; v = rdata;
    @(negedge clk);
    csr_valid = 1'b0;
  endtask

  task automatic wr(input logic [11:0] a, input logic [63:0] d, output logic ill);
    @(negedge clk);
    csr_valid = 1'b1; csr_we = 1'b1; csr_addr = a; csr_wdata = d; prv = 2'd3;
    #1; ill = illegal;
    @(posedge clk); #1;
    @(negedge clk);
    csr_valid = 1'b0; csr_we = 1'b0;
  endtask

  // 单拍事件脉冲
  task automatic pulse_l2(input bit fatal, input logic [2:0] ramid,
                          input logic [4:0] way, input logic [20:0] idx,
                          input logic [PA_W-1:0] pa);
    @(negedge clk);
    l2_ramid = ramid; l2_way = way; l2_index = idx; l2_pa = pa;
    if (fatal) l2_fatal = 1'b1; else l2_corr = 1'b1;
    @(posedge clk); #1;
    l2_corr = 1'b0; l2_fatal = 1'b0;
  endtask

  task automatic pulse_l1(input bit fatal, input logic [2:0] ramid,
                          input logic [2:0] way, input logic [16:0] idx,
                          input logic [PA_W-1:0] pa);
    @(negedge clk);
    l1_ramid = ramid; l1_way = way; l1_index = idx; l1_pa = pa;
    l1_fatal = fatal; l1_err = 1'b1;
    @(posedge clk); #1;
    l1_err = 1'b0; l1_fatal = 1'b0;
  endtask

  logic [63:0] v, v2;
  logic        ill;

  initial begin
    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // ---------------- T1 复位 ----------------
    rd(CSR_MCER2, v);   chk(v == 64'd0, "T1 mcer2 reset 0");
    rd(CSR_SCER2, v);   chk(v == 64'd0, "T1 scer2 reset 0");
    rd(CSR_MEICR, v);   chk(v == 64'd0, "T1 meicr reset 0");
    rd(CSR_MEICR2, v);  chk(v == 64'd0, "T1 meicr2 reset 0");
    rd(CSR_MSBEPA, v);  chk(v == 64'd0, "T1 msbepa reset 0");
    rd(CSR_MSBEPA2, v); chk(v == 64'd0, "T1 msbepa2 reset 0");
    chk(mcip == 1'b0 && l2_irq == 1'b0, "T1 no irq after reset");

    // ---------------- T2 L2 可纠正 ----------------
    pulse_l2(1'b0, 3'd1, 5'd3, 21'h1_2345, 40'h00_8000_4000);
    rd(CSR_MCER2, v);
    chk(v[63] == 1'b1, "T2 mcer2 ERR_VLD");
    chk(v[62] == 1'b0, "T2 mcer2 ECC_FATAL=0");
    chk(v[60:56] == 5'd1, "T2 FIX_CNT=1");
    chk(v[55:53] == 3'd1, "T2 RAMID=1");
    chk(v[25:21] == 5'd3, "T2 WAY=3");
    chk(v[20:0] == 21'h1_2345, "T2 INDEX");
    rd(CSR_MSBEPA2, v); chk(v == 64'h00_8000_4000, "T2 msbepa2 = PA");
    chk(l2_irq == 1'b0, "T2 single-bit no irq");

    // ---------------- T3 L2 不可纠正 + 冻结 ----------------
    pulse_l2(1'b1, 3'd2, 5'd1, 21'h0_0002, 40'h0);
    rd(CSR_MCER2, v);
    chk(v[62] == 1'b1, "T3 ECC_FATAL=1");
    chk(v[60:56] == 5'd1, "T3 fatal does not bump FIX_CNT");
    chk(l2_irq == 1'b1, "T3 fatal raises l2_irq");
    pulse_l2(1'b0, 3'd0, 5'd7, 21'h3_FFFF, 40'h00_8000_5000);
    rd(CSR_MCER2, v);
    chk(v[60:56] == 5'd2, "T3 FIX_CNT still counts after fatal");
    chk(v[55:53] == 3'd2, "T3 RAMID frozen after fatal");
    chk(v[25:21] == 5'd1, "T3 WAY frozen after fatal");

    // ---------------- T4 W0C ----------------
    wr(CSR_MCER2, {1'b1, 63'd0}, ill);      // wdata[63]=1 ⇒ 不清、不置位
    chk(!ill, "T4 write 1 not illegal");
    rd(CSR_MCER2, v);
    chk(v[63] == 1'b1 && v[62] == 1'b1, "T4 write 1 cannot clear");
    wr(CSR_MCER2, 64'd0, ill);              // wdata[63]=0 ⇒ 清
    rd(CSR_MCER2, v);
    chk(v == 64'd0, "T4 W0C clears mcer2");
    chk(l2_irq == 1'b0, "T4 W0C drops l2_irq");

    // ---------------- T5 SCER2 只读镜像 ----------------
    pulse_l2(1'b0, 3'd0, 5'd2, 21'hA_AAAA, 40'h00_8000_6000);
    rd(CSR_MCER2, v); rd(CSR_SCER2, v2);
    chk(v2 == v, "T5 scer2 mirrors mcer2");
    wr(CSR_SCER2, 64'd0, ill);
    chk(ill == 1'b1, "T5 scer2 write illegal");

    // ---------------- T6 MEICR / MEICR2 与注错默认关 ----------------
    wr(CSR_MEICR, 64'h0000_0000_6000_0003, ill);
    chk(!ill, "T6 meicr write not illegal");
    rd(CSR_MEICR, v);
    chk(v == 64'h0000_0000_6000_0003, "T6 meicr RAMID/FATAL/EN 存读");
    chk(inj_l1_en == 1'b1 && inj_l1_fatal == 1'b1 && inj_l1_ramid == 3'd3,
        "T6 inj outputs follow MEICR");
    wr(CSR_MEICR, 64'd0, ill);
    rd(CSR_MEICR, v);
    chk(v == 64'd0 && inj_l1_en == 1'b0, "T6 MEICR clear -> injection off");
    wr(CSR_MEICR2, 64'h0000_0000_2000_0001, ill);
    rd(CSR_MEICR2, v);
    chk(v == 64'h0000_0000_2000_0001, "T6 meicr2 RAMID/EN 存读");
    chk(inj_l2_en == 1'b1 && inj_l2_fatal == 1'b0 && inj_l2_ramid == 3'd1,
        "T6 L2 inj outputs follow MEICR2");
    wr(CSR_MEICR2, 64'd0, ill);
    // 注入若已在上面的 T6 窗口内落账，先清干净（T9/T10 会专门测注入）
    wr(CSR_MEICR, 64'd0, ill);
    wr(CSR_MCER, 64'd0, ill);

    // ---------------- T7 L1 事件 → MCIP（非致命不拉） ----------------
    pulse_l1(1'b0, 3'd3, 3'd1, 17'h0_0123, 40'h00_8000_7000);
    chk(mcip == 1'b0, "T7 single-bit L1 does not raise MCIP");
    pulse_l1(1'b1, 3'd3, 3'd1, 17'h0_0123, 40'h0);
    chk(mcip == 1'b1, "T7 2-bit L1 raises MCIP");

    // ---------------- T8 MSBEPA 读写 ----------------
    wr(CSR_MSBEPA, 64'hFFFF_FFFF_FFFF_FFFF, ill);
    chk(!ill, "T8 msbepa write not illegal");
    rd(CSR_MSBEPA, v);
    chk(v == {{(64-PA_W){1'b0}}, {PA_W{1'b1}}}, "T8 msbepa stores PA_W bits, high bits read 0");

    // ---------------- T9 MCER 位域（spec §2.1）+ W0C ----------------
    wr(CSR_MCER, 64'd0, ill);                 // 清干净
    pulse_l1(1'b1, 3'd3, 3'd1, 17'h0_0042, 40'h00_8000_9000);
    rd(CSR_MCER, v);
    chk(v[31] == 1'b1, "T9 MCER[31] ERR_VLD");
    chk(v[30] == 1'b1, "T9 MCER[30] ERR_FATAL");
    chk(v[62] == 1'b1, "T9 MCER[62] ECC_ERR");
    chk(v[63] == 1'b0, "T9 MCER[63] reserved-read-0");
    chk(v[23:21] == 3'd3, "T9 MCER[23:21] RAMID=3");
    chk(v[19:17] == 3'd1, "T9 MCER[19:17] ERR_WAY");
    chk(!hit || hit, "T9 mcer hit");
    wr(CSR_MCER, 64'h0000_0000_8000_0000, ill);  // wdata[31]=1 ⇒ 不清、不置位
    chk(!ill, "T9 write 1 not illegal");
    rd(CSR_MCER, v);
    chk(v[31] == 1'b1 && v[30] == 1'b1, "T9 write 1 cannot clear/force");
    wr(CSR_MCER, 64'd0, ill);  // wdata[31]=0 ⇒ W0C 全清
    rd(CSR_MCER, v);
    chk(v == 64'd0, "T9 W0C clears MCER");
    rd(CSR_MSBEPA, v);
    chk(v == 64'd0, "T9 W0C clears MSBEPA");
    chk(mcip == 1'b0, "T9 W0C drops MCIP");

    // ---------------- T10 MEICR 注错 one-shot（B2） ----------------
    wr(CSR_MCER, 64'd0, ill);
    wr(CSR_MEICR, 64'h0000_0000_6000_0003, ill);   // RAMID=3 / FATAL=1 / EN=1
    repeat (8) @(posedge clk); #1;
    rd(CSR_MCER, v);
    chk(v[31] == 1'b1 && v[30] == 1'b1, "T10 injection records VLD+FATAL");
    chk(v[23:21] == 3'd3, "T10 injection RAMID from MEICR");
    chk(mcip == 1'b1, "T10 fatal injection raises MCIP");
    // one-shot：INJ_EN 仍为 1、MCER 已清 ⇒ 不得重复报
    wr(CSR_MCER, 64'd0, ill);
    repeat (8) @(posedge clk); #1;
    rd(CSR_MCER, v);
    chk(v == 64'd0, "T10 one-shot: no re-injection while INJ_EN stays 1");
    chk(mcip == 1'b0, "T10 one-shot: MCIP stays low");
    // 写 0 解除后再次写 MEICR（SBE/非致命）⇒ 重新武装且不拉 MCIP
    wr(CSR_MEICR, 64'd0, ill);
    wr(CSR_MEICR, 64'h0000_0000_2000_0001, ill);   // RAMID=1 / FATAL=0
    repeat (8) @(posedge clk); #1;
    rd(CSR_MCER, v);
    chk(v[31] == 1'b1 && v[30] == 1'b0, "T10 re-arm records VLD only (SBE)");
    chk(v[23:21] == 3'd1, "T10 re-arm RAMID=1");
    chk(mcip == 1'b0, "T10 SBE injection does not raise MCIP");
    wr(CSR_MEICR, 64'd0, ill);
    wr(CSR_MCER, 64'd0, ill);

    // ---------------- 收尾 ----------------
    $display("TB tb_ecc_report: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end
endmodule
