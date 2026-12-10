// tb_openpif_dmi_apb.sv — DMI APB Master 契约 + dbg_top 集成（REQ-DBG-02）
//
// 两段：
//   A. `openpif_dmi_apb #(.N_PORTS(32))` 直连：地址映射 {dmi_addr,2'b00}、读写数据、
//      SETUP/ACCESS 两相与 one-hot psel、pready 拉长、pslverr → op=10、端口 0/9/31
//      路由、NOP 不走 APB、200 笔随机端口回归。
//   B. `openpif_dbg_top #(.DMI_APB_EN(1), .DMI_APB_PORTS(4))`：真实 JTAG/TAP → DTM →
//      CDC → APB Master → 4 个外部 slave 模型；验证跨 tclk 的读写、端口 2 路由、
//      越界端口（addr[9:7]=4 ≥ 4）回 op=10、pslverr → op=10。
//
// 判据输出 `PASS n, FAIL 0`（run.sh 解析）；任何 phase/协议违例计入 FAIL。
`timescale 1ns/1ps

module tb_openpif_dmi_apb;

  import openpif_dm_pkg::*;

  int checks = 0;
  int errors = 0;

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
  // A. 32 端口直连
  // =========================================================================
  localparam int UN = 32;

  logic u_clk = 1'b0;
  logic u_rst_n = 1'b0;
  always #5 u_clk = ~u_clk;

  logic        u_req_vld = 1'b0;
  logic [1:0]  u_req_op  = 2'b00;
  logic [9:0]  u_req_addr = 10'd0;
  logic [31:0] u_req_data = 32'd0;
  logic [4:0]  u_idx      = 5'd0;
  logic        u_rsp_vld;
  logic [1:0]  u_rsp_op;
  logic [31:0] u_rsp_data;

  logic [UN-1:0]    u_psel;
  logic             u_penable;
  logic             u_pwrite;
  logic [11:0]      u_paddr;
  logic [31:0]      u_pwdata;
  logic [UN-1:0]    u_pready;
  logic [UN-1:0]    u_pslverr;
  logic [UN*32-1:0] u_prdata;

  logic [31:0] u_mem [0:UN-1][0:31];
  logic [1:0]  u_wait [0:UN-1];

  openpif_dmi_apb #(.N_PORTS(UN)) u_bridge (
      .clk            (u_clk),
      .rst_n          (u_rst_n),
      .i_dmi_req_vld  (u_req_vld),
      .i_dmi_req_op   (u_req_op),
      .i_dmi_req_addr (u_req_addr),
      .i_dmi_req_data (u_req_data),
      .i_port_idx     (u_idx),
      .o_dmi_rsp_vld  (u_rsp_vld),
      .o_dmi_rsp_op   (u_rsp_op),
      .o_dmi_rsp_data (u_rsp_data),
      .o_psel         (u_psel),
      .o_penable      (u_penable),
      .o_pwrite       (u_pwrite),
      .o_paddr        (u_paddr),
      .o_pwdata       (u_pwdata),
      .i_pready       (u_pready),
      .i_pslverr      (u_pslverr),
      .i_prdata       (u_prdata)
  );

  genvar gp;
  generate
    for (gp = 0; gp < UN; gp++) begin : g_slv
      always_ff @(posedge u_clk or negedge u_rst_n) begin
        if (!u_rst_n) begin
          u_wait[gp] <= 2'd0;
        end else if (u_psel[gp] && !u_penable) begin
          u_wait[gp] <= (gp == 3) ? 2'd2 : 2'd0;   // 端口 3：拉长 2 拍
        end else if (u_psel[gp] && u_penable && (u_wait[gp] != 2'd0)) begin
          u_wait[gp] <= u_wait[gp] - 2'd1;
        end
      end
      always_ff @(posedge u_clk) begin
        if (u_psel[gp] && u_penable && u_pwrite && u_pready[gp]) begin
          u_mem[gp][u_paddr[6:2]] <= u_pwdata;
        end
      end
      assign u_pready[gp]  = (u_wait[gp] == 2'd0);
      assign u_pslverr[gp] = (gp == 5) && (u_paddr == 12'hBF0);
      assign u_prdata[gp*32 +: 32] = u_mem[gp][u_paddr[6:2]];
    end
  endgenerate

  // APB 协议监视（A 段）。
  logic [UN-1:0] u_psel_q;
  logic          u_pen_q, u_pwr_q;
  logic [11:0]   u_paddr_q;
  logic [31:0]   u_pwdata_q;
  int            u_wait3_cycles = 0;
  int            u_mon_err = 0;

  always_ff @(posedge u_clk or negedge u_rst_n) begin
    if (!u_rst_n) begin
      u_psel_q  <= '0;
      u_pen_q   <= 1'b0;
      u_pwr_q   <= 1'b0;
      u_paddr_q <= 12'd0;
      u_pwdata_q<= 32'd0;
    end else begin
      if ((u_psel & (u_psel - 1'b1)) != '0) begin
        u_mon_err++; $display("  FAIL A: psel 非 one-hot/zero (%b)", u_psel);
      end
      if (u_penable) begin
        if (u_psel_q == '0) begin
          u_mon_err++; $display("  FAIL A: ACCESS 前无 SETUP");
        end else if ((u_psel_q != u_psel) || (u_paddr_q != u_paddr) ||
                     (u_pwr_q != u_pwrite) || (u_pwdata_q != u_pwdata)) begin
          u_mon_err++; $display("  FAIL A: ACCESS 相载荷不稳定");
        end
        if (u_paddr[1:0] != 2'b00) begin
          u_mon_err++; $display("  FAIL A: paddr 未字对齐");
        end
      end
      if (u_psel[3] && u_penable && !u_pready[3]) u_wait3_cycles <= u_wait3_cycles + 1;
      u_psel_q  <= u_psel;
      u_pen_q   <= u_penable;
      u_pwr_q   <= u_pwrite;
      u_paddr_q <= u_paddr;
      u_pwdata_q<= u_pwdata;
    end
  end

  task automatic u_xfer(input logic [1:0] op, input logic [9:0] addr,
                        input logic [31:0] wdata, input logic [4:0] pidx,
                        output logic [31:0] rdata, output logic [1:0] rop);
    @(negedge u_clk);
    u_req_vld  = 1'b1;
    u_req_op   = op;
    u_req_addr = addr;
    u_req_data = wdata;
    u_idx      = pidx;
    @(posedge u_clk);
    @(negedge u_clk);
    u_req_vld  = 1'b0;
    do @(posedge u_clk); while (!u_rsp_vld);
    #1;
    rdata = u_rsp_data;
    rop   = u_rsp_op;
  endtask

  // =========================================================================
  // B. dbg_top 集成（JTAG → DTM → CDC → APB Master）
  // =========================================================================
  localparam int IN = 4;

  logic jtclk = 1'b0;
  logic jclk  = 1'b0;
  logic jrst_n  = 1'b0;
  logic jtrst_n = 1'b0;
  logic jtms = 1'b0;
  logic jtdi = 1'b0;
  wire  jtdo;
  always #20 jtclk = ~jtclk;
  always #5  jclk  = ~jclk;

  logic [IN-1:0]    j_psel;
  logic             j_penable;
  logic             j_pwrite;
  logic [11:0]      j_paddr;
  logic [31:0]      j_pwdata;
  logic [IN-1:0]    j_pready;
  logic [IN-1:0]    j_pslverr;
  logic [IN*32-1:0] j_prdata;

  logic [31:0] j_mem [0:IN-1][0:31];

  openpif_dbg_top #(
      .DMI_APB_EN    (1'b1),
      .DMI_APB_PORTS (IN)
  ) u_dut (
      .tclk                (jtclk),
      .trst_n              (jtrst_n),
      .tms                 (jtms),
      .tdi                 (jtdi),
      .tdo                 (jtdo),
      .clk                 (jclk),
      .rst_n               (jrst_n),
      .sys_apb_clk_i       (jclk),
      .sys_apb_rst_n_i     (jrst_n),
      .dmi_psel            (j_psel),
      .dmi_penable         (j_penable),
      .dmi_pwrite          (j_pwrite),
      .dmi_paddr           (j_paddr),
      .dmi_pwdata          (j_pwdata),
      .dmi_pready          (j_pready),
      .dmi_pslverr         (j_pslverr),
      .dmi_prdata          (j_prdata),
      .o_hart_halt_req     (),
      .o_hart_resume_req   (),
      .o_hart_step         (),
      .o_hart_resethaltreq (),
      .o_ndmreset          (),
      .o_hart_reg_vld      (),
      .o_hart_reg_wr       (),
      .o_hart_reg_is_csr   (),
      .o_hart_reg_addr     (),
      .o_hart_reg_wdata    (),
      .o_hart_reg_size     (),
      .i_hart_reg_rsp_vld  (1'b0),
      .i_hart_reg_err      (1'b0),
      .i_hart_reg_rdata    (64'd0),
      .o_hart_pb_vld       (),
      .o_hart_pb_insn      (),
      .o_hart_pb_itr       (),
      .i_hart_pb_idx       (4'd0),
      .i_hart_pb_done      (1'b0),
      .i_hart_pb_err       (1'b0),
      .i_hart_halted       (1'b0),
      .i_hart_dbg_mode     (1'b0),
      .i_hart_halt_cause   (4'd0),
      .i_hart_dpc          (64'd0),
      .i_hart_dcsr_prv     (2'd0),
      .i_hart_dcsr_step    (1'b0),
      .o_core_dbg_req      (),
      .o_core_dbg_halt     (),
      .o_core_dbg_resume   (),
      .o_hart_halt_cause   (),
      .o_hart_dpc          (),
      .o_hart_prv          (),
      .o_hart_unmatched    ()
  );

  genvar gj;
  generate
    for (gj = 0; gj < IN; gj++) begin : g_js
      assign j_pready[gj]  = 1'b1;
      assign j_pslverr[gj] = (gj == 1) && (j_paddr == 12'h3F0);
      assign j_prdata[gj*32 +: 32] = j_mem[gj][j_paddr[6:2]];
    end
  endgenerate

  always_ff @(posedge jclk) begin
    if (j_psel[0] && j_penable && j_pwrite) j_mem[0][j_paddr[6:2]] <= j_pwdata;
    if (j_psel[1] && j_penable && j_pwrite) j_mem[1][j_paddr[6:2]] <= j_pwdata;
    if (j_psel[2] && j_penable && j_pwrite) j_mem[2][j_paddr[6:2]] <= j_pwdata;
    if (j_psel[3] && j_penable && j_pwrite) j_mem[3][j_paddr[6:2]] <= j_pwdata;
  end

  // APB 协议监视（B 段）：setup→access、载荷稳定、one-hot、字对齐。
  int            j_mon_err = 0;
  logic [IN-1:0] j_psel_q;
  logic          j_pen_q;
  logic [11:0]   j_paddr_q;

  always_ff @(posedge jclk or negedge jrst_n) begin
    if (!jrst_n) begin
      j_psel_q  <= '0;
      j_pen_q   <= 1'b0;
      j_paddr_q <= 12'd0;
    end else begin
      if ((j_psel & (j_psel - 1'b1)) != '0) begin
        j_mon_err++; $display("  FAIL B: psel 非 one-hot/zero (%b)", j_psel);
      end
      if (j_penable && ((j_psel_q == '0) || (j_psel_q != j_psel) ||
                        (j_paddr_q != j_paddr))) begin
        j_mon_err++; $display("  FAIL B: APB 相序/载荷违例");
      end
      if (j_penable && (j_paddr[1:0] != 2'b00)) begin
        j_mon_err++; $display("  FAIL B: paddr 未字对齐");
      end
      j_psel_q  <= j_psel;
      j_pen_q   <= j_penable;
      j_paddr_q <= j_paddr;
    end
  end

  task automatic jtap_step(input logic t_v, input logic d_v, output logic q);
    @(negedge jtclk);
    jtms = t_v;
    jtdi = d_v;
    @(posedge jtclk);
    q = jtdo;
  endtask

  task automatic jtag_write_ir(input logic [4:0] ir);
    logic q;
    jtap_step(1'b1, 1'b0, q);
    jtap_step(1'b1, 1'b0, q);
    jtap_step(1'b0, 1'b0, q);
    jtap_step(1'b0, 1'b0, q);
    for (int i = 0; i < 5; i++) jtap_step((i == 4), ir[i], q);
    jtap_step(1'b1, 1'b0, q);
  endtask

  task automatic jtag_shift_dr(input int len, input logic [63:0] din,
                               output logic [63:0] dout);
    logic q;
    logic [63:0] rv;
    rv = '0;
    jtap_step(1'b1, 1'b0, q);
    jtap_step(1'b0, 1'b0, q);
    jtap_step(1'b0, 1'b0, q);
    for (int i = 0; i < len; i++) begin
      jtap_step((i == len - 1), din[i], q);
      rv[i] = q;
    end
    jtap_step(1'b1, 1'b0, q);
    jtap_step(1'b0, 1'b0, q);
    dout = rv;
  endtask

  task automatic jdmi_scan(input logic [1:0] op, input logic [9:0] addr,
                           input logic [31:0] wdata,
                           output logic [31:0] rdata, output logic [1:0] rop);
    logic [63:0] dout;
    jtag_write_ir(IR_DMI);
    jtag_shift_dr(44, {addr, wdata, op}, dout);
    rop   = dout[1:0];
    rdata = dout[33:2];
  endtask

  task automatic jdmi_cmd(input logic [1:0] op, input logic [9:0] addr,
                          input logic [31:0] wdata,
                          output logic [31:0] rdata, output logic [1:0] rop);
    logic [1:0] r;
    jdmi_scan(op, addr, wdata, rdata, r);
    for (int i = 0; i < 32; i++) begin
      jdmi_scan(DMI_OP_NOP, addr, 32'd0, rdata, r);
      if (r != DMI_OP_BUSY) break;
    end
    rop = r;
  endtask

  // =========================================================================
  // 主流程
  // =========================================================================
  logic [31:0] rd, exp, jrd;
  logic [1:0]  rop, jrop;
  int          rp, ra;

  initial begin
    u_rst_n = 1'b0;
    jrst_n  = 1'b0;
    jtrst_n = 1'b0;
    jtms    = 1'b0;
    jtdi    = 1'b0;
    j_psel_q = '0;
    j_pen_q  = 1'b0;
    j_paddr_q= 12'd0;
    repeat (4) @(posedge u_clk);
    u_rst_n = 1'b1;
    repeat (2) @(posedge u_clk);
    repeat (4) @(negedge jtclk);
    jrst_n = 1'b1;
    repeat (2) @(negedge jtclk);
    jtrst_n = 1'b1;
    repeat (3) @(negedge jtclk);

    $display("== tb_openpif_dmi_apb start ==");

    // ---- A1 复位空闲 ------------------------------------------------------
    check("A1 复位后 psel=0/penable=0", (u_psel == '0) && !u_penable);

    // ---- A2 端口 0 写 → 地址/数据/相位 ------------------------------------
    u_xfer(DMI_OP_WRITE, 10'h010, 32'hDEAD_BEEF, 5'd0, rd, rop);
    check("A2 写端口0 响应 op=0", rop == DMI_OP_NOP);
    check("A2 写端口0 数据落到 slave", u_mem[0][12'h040 >> 2 & 5'h1F] == 32'hDEAD_BEEF);

    u_xfer(DMI_OP_READ, 10'h010, 32'd0, 5'd0, rd, rop);
    check("A3 读端口0 回读一致", (rop == DMI_OP_NOP) && (rd == 32'hDEAD_BEEF));

    // ---- A4 端口 9 / 31 路由 ---------------------------------------------
    u_xfer(DMI_OP_WRITE, 10'h018, 32'h1122_3344, 5'd9, rd, rop);
    u_xfer(DMI_OP_READ,  10'h018, 32'd0,        5'd9, rd, rop);
    check("A4 端口9 路由读写", (rop == DMI_OP_NOP) && (rd == 32'h1122_3344));
    check("A4 端口9 不污染端口0", u_mem[0][12'h060 >> 2 & 5'h1F] != 32'h1122_3344);

    u_xfer(DMI_OP_WRITE, 10'h01C, 32'hA5A5_5A5A, 5'd31, rd, rop);
    u_xfer(DMI_OP_READ,  10'h01C, 32'd0,        5'd31, rd, rop);
    check("A5 端口31 路由读写（N=32）", (rop == DMI_OP_NOP) && (rd == 32'hA5A5_5A5A));

    // ---- A6 pready 拉长 ---------------------------------------------------
    u_xfer(DMI_OP_WRITE, 10'h020, 32'h0BAD_F00D, 5'd3, rd, rop);
    u_xfer(DMI_OP_READ,  10'h020, 32'd0,        5'd3, rd, rop);
    check("A6 端口3 拉长后数据正确", (rop == DMI_OP_NOP) && (rd == 32'h0BAD_F00D));
    check("A6 端口3 观测到 ≥2 拍 wait", u_wait3_cycles >= 2);

    // ---- A7 pslverr → op=10 ----------------------------------------------
    u_xfer(DMI_OP_READ, 10'h2FC, 32'd0, 5'd5, rd, rop);
    check("A7 pslverr 映射 DMI op=10", rop == 2'b10);

    // ---- A8 NOP 不走 APB --------------------------------------------------
    u_xfer(DMI_OP_NOP, 10'h000, 32'd0, 5'd0, rd, rop);
    check("A8 NOP 立即成功且 psel=0", (rop == DMI_OP_NOP) && (u_psel == '0));

    // ---- A9 200 笔随机端口写读回归 ---------------------------------------
    for (int n = 0; n < 200; n++) begin
      rp = $urandom_range(0, UN - 1);
      ra = ($urandom_range(0, 59) << 2);            // < 0x0F0，避开端口5错误地址
      exp = $urandom;
      if (rp == 3) continue;                        // 端口3慢，随机段跳过
      if (rp == 5 && ra >= 12'h2FC) continue;        // 端口5错误地址不参与随机
      u_xfer(DMI_OP_WRITE, 10'(ra), exp, 5'(rp), rd, rop);
      u_xfer(DMI_OP_READ,  10'(ra), 32'd0, 5'(rp), rd, rop);
      if ((rop != DMI_OP_NOP) || (rd != exp)) begin
        errors++;
        $display("  FAIL A9 随机端口 p=%0d a=%h exp=%h got=%h op=%b", rp, ra, exp, rd, rop);
      end
    end
    check("A9 随机端口回归 200 笔", errors == 0 && u_mon_err == 0);

    // ===================== B. JTAG → APB 集成 ==============================
    jrd = 32'd0; jrop = 2'b00;

    jdmi_cmd(DMI_OP_WRITE, 10'h004, 32'hCAFE_0001, jrd, jrop);
    check("B1 JTAG 写端口0 成功", jrop == DMI_OP_NOP);
    jdmi_cmd(DMI_OP_READ, 10'h004, 32'd0, jrd, jrop);
    check("B2 JTAG 读端口0 回读", (jrop == DMI_OP_NOP) && (jrd == 32'hCAFE_0001));

    jdmi_cmd(DMI_OP_WRITE, 10'h110, 32'h1234_5678, jrd, jrop);   // addr[9:7]=2
    jdmi_cmd(DMI_OP_READ,  10'h110, 32'd0, jrd, jrop);
    check("B3 端口2 路由（addr[9:7]=2）", (jrop == DMI_OP_NOP) && (jrd == 32'h1234_5678));

    jdmi_cmd(DMI_OP_READ, 10'h200, 32'd0, jrd, jrop);            // addr[9:7]=4 ≥ 4
    check("B4 越界端口回 op=10", jrop == 2'b10);

    jdmi_cmd(DMI_OP_READ, 10'h0FC, 32'd0, jrd, jrop);            // 端口1 pslverr
    check("B5 pslverr 经 CDC 回 op=10", jrop == 2'b10);

    // ---- 汇总 -------------------------------------------------------------
    errors = errors + u_mon_err + j_mon_err;
    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $display("RESULT tb_openpif_dmi_apb: FAIL");
    $finish;
  end

  initial begin
    #500000;
    $display("RESULT tb_openpif_dmi_apb: FAIL (timeout)");
    $finish;
  end

endmodule
