// tb_core_dbg.sv — 调试 halt/resume FSM 的 core 级定向 TB（phase 2 步骤 1）
//
// 目的
//   在**真核**（`openpif_core_top` + AXI RAM 模型）上闭环验证 spec/design/mas_debug.md
//   §7.5 B–E 的接线，而不是只测单模块：
//     D0 正常退休（对照组）
//     D1 haltreq → 退休边界采信 → `dbg_halted_o`/`halted_o`/`dcsr.cause=3`/`dpc`
//        在指令边界，且 halted 期间无真实指令退休（前端冻结 + 在飞全清）
//     D2 抽象 CSR 读：dcsr（xdebugver=4 / cause=3）、dpc、mepc
//     D3 抽象 GPR 写 64 bit：9 条 PB 微序列（lui/addi/slli/srli/csrrw/csrrs）
//     D4 抽象 GPR 读：PB 注入 `csrw dscratch0, xN` 后从 dscratch0 读回
//     D5 抽象 GPR 写 32 bit：符号扩展到 XLEN，走 2 条短序列（lui+addi）
//     D6 PB 窗口（DM postexec 语义）：`addi x7 + ebreak` → done，x7=0x11
//     D7 PB 访存：`sw`/`lw` 到 0x1F00_5000，数据真的落 RAM，再读回
//     D8 单步：写 dpc=PROG+12、`dcsr.step=1` + resume → 只退休 1 条（minstret+1）、
//        `cause=4`、`dpc=PROG+16`
//     D9 清 step 后 resume：正常流恢复退休
//     D10 二次 halt：FSM 可重入
//
// 判据
//   `TB core_dbg: PASS n, FAIL 0`；任何超时/看门狗都 `$fatal`（非 0 退出）。
//
// 时钟 / 时序约定
//   DUT 输入在 negedge 改变；抽象访问在 reg_vld 的 posedge 被采样，回执在**下一个
//   negedge** 已可见（`dbg_reg_rsp_vld_o` 是寄存 1 拍的脉冲）。
`timescale 1ns/1ps

module tb_core_dbg;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  // ---- 地址图：程序与 PB 数据区都在 RAM 里（64 KiB @ 0x1F00_0000）-----------
  localparam logic [63:0] MEM_BASE = 64'h0000_0000_1F00_0000;
  localparam logic [63:0] PROG_PC  = 64'h0000_0000_1F00_1000;
  localparam logic [63:0] PB_DATA  = 64'h0000_0000_1F00_5000;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic chk(input bit cond, input string nm);
    pass_cnt++;
    if (!cond) begin
      fail_cnt++;
      $display("FAIL %s", nm);
    end
  endtask

  // ---------------------------------------------------------------------
  // 时钟 / 复位
  // ---------------------------------------------------------------------
  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  // ---------------------------------------------------------------------
  // DUT 侧信号
  // ---------------------------------------------------------------------
  logic [63:0]          boot_pc;
  logic [16:0]          irq_src;
  logic [63:0]          mtime_q;

  logic [BUS_ID_W-1:0]  m_arid, m_rid, m_awid, m_bid;
  logic [PA_W-1:0]      m_araddr, m_awaddr;
  logic [7:0]           m_arlen, m_awlen;
  logic [2:0]           m_arsize, m_awsize;
  logic [1:0]           m_arburst, m_awburst;
  logic                 m_arlock, m_awlock, m_arvalid, m_arready;
  logic                 m_awvalid, m_awready;
  logic [3:0]           m_arcache, m_awsnoop;
  logic [2:0]           m_arprot, m_awprot, m_awbar;
  logic [1:0]           m_ardomain, m_awdomain;
  logic [127:0]         m_rdata, m_wdata;
  logic [1:0]           m_rresp, m_bresp;
  logic                 m_rlast, m_rvalid, m_rready;
  logic [15:0]          m_wstrb;
  logic                 m_wlast, m_wvalid, m_wready;
  logic                 m_bvalid, m_bready;

  logic [5:0]           retire_vec_valid;
  logic [5:0][VA_W-1:0] retire_pc;
  logic [5:0][31:0]     retire_inst;
  logic [5:0][4:0]      retire_rd;
  logic [5:0][63:0]     retire_wdata;
  logic [1:0]           retire_priv;
  logic [63:0]          instret_o, mcause_o;
  logic                 halted_o;
  logic [63:0]          pmu_evt_o;

  // ---- 调试 hook ----
  logic                 dbg_halt_req, dbg_resume_req, dbg_resethaltreq, dbg_step;
  logic                 dbg_reg_vld, dbg_reg_wr, dbg_reg_is_csr;
  logic [15:0]          dbg_reg_addr;
  logic [63:0]          dbg_reg_wdata;
  logic [1:0]           dbg_reg_size;
  logic                 dbg_reg_rsp_vld, dbg_reg_err;
  logic [63:0]          dbg_reg_rdata;
  logic                 dbg_pb_vld;
  logic [31:0]          dbg_pb_insn;
  logic                 dbg_pb_itr;
  logic [3:0]           dbg_pb_idx;
  logic                 dbg_pb_done, dbg_pb_err;
  logic                 dbg_halted_o, dbg_mode_o;
  logic [3:0]           dbg_halt_cause;
  logic [63:0]          dbg_dpc;
  logic [1:0]           dbg_dcsr_prv;
  logic                 dbg_dcsr_step;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  openpif_core_top #(.BOOT_PC_DFLT(PROG_PC)) u_dut (
      .clk_i              (clk),
      .sys_clk_i          (clk),
      .rst_n              (rst_n),
      .boot_pc_i          (boot_pc),
      .hartid_i           ('0),
      .lpmd_b_o           (),
      .l2_busy_o          (),
      .l2cache_flush_req_i (1'b0),
      .l2cache_flush_done_o (),
      .l2cache_init_disable_i (1'b0),
      .mdbgen_i           (1'b1),
      .zdbgen_i           (16'hFFFF),
      .zoneid_o           (),
      .par_violation_o    (),
      .irq_src_i          (irq_src),
      .mtime_i            (mtime_q),
      .dbg_req_i          (1'b0),
      .dbg_halt_i         (1'b0),
      .dbg_halt_req_i     (dbg_halt_req),
      .dbg_resume_req_i   (dbg_resume_req),
      .dbg_resethaltreq_i (dbg_resethaltreq),
      .dbg_step_i         (dbg_step),
      .dbg_reg_vld_i      (dbg_reg_vld),
      .dbg_reg_wr_i       (dbg_reg_wr),
      .dbg_reg_is_csr_i   (dbg_reg_is_csr),
      .dbg_reg_addr_i     (dbg_reg_addr),
      .dbg_reg_wdata_i    (dbg_reg_wdata),
      .dbg_reg_size_i     (dbg_reg_size),
      .dbg_reg_rsp_vld_o  (dbg_reg_rsp_vld),
      .dbg_reg_err_o      (dbg_reg_err),
      .dbg_reg_rdata_o    (dbg_reg_rdata),
      .dbg_pb_vld_i       (dbg_pb_vld),
      .dbg_pb_insn_i      (dbg_pb_insn),
      .dbg_pb_itr_i       (dbg_pb_itr),
      .dbg_pb_idx_o       (dbg_pb_idx),
      .dbg_pb_done_o      (dbg_pb_done),
      .dbg_pb_err_o       (dbg_pb_err),
      .dbg_halted_o       (dbg_halted_o),
      .dbg_mode_o         (dbg_mode_o),
      .dbg_halt_cause_o   (dbg_halt_cause),
      .dbg_dpc_o          (dbg_dpc),
      .dbg_dcsr_prv_o     (dbg_dcsr_prv),
      .dbg_dcsr_step_o    (dbg_dcsr_step),

      .m_arid            (m_arid),
      .m_araddr          (m_araddr),
      .m_arlen           (m_arlen),
      .m_arsize          (m_arsize),
      .m_arburst         (m_arburst),
      .m_arlock          (m_arlock),
      .m_arcache         (m_arcache),
      .m_arprot          (m_arprot),
      .m_ardomain        (m_ardomain),
      .m_arsnoop         (m_arsnoop),
      .m_arvalid         (m_arvalid),
      .m_arready         (m_arready),
      .m_rid             (m_rid),
      .m_rdata           (m_rdata),
      .m_rresp           (m_rresp),
      .m_rlast           (m_rlast),
      .m_rvalid          (m_rvalid),
      .m_rready          (m_rready),
      .m_awid            (m_awid),
      .m_awaddr          (m_awaddr),
      .m_awlen           (m_awlen),
      .m_awsize          (m_awsize),
      .m_awburst         (m_awburst),
      .m_awlock          (m_awlock),
      .m_awcache         (m_awcache),
      .m_awprot          (m_awprot),
      .m_awbar           (m_awbar),
      .m_awdomain        (m_awdomain),
      .m_awsnoop         (m_awsnoop),
      .m_awvalid         (m_awvalid),
      .m_awready         (m_awready),
      .m_wdata           (m_wdata),
      .m_wstrb           (m_wstrb),
      .m_wlast           (m_wlast),
      .m_wvalid          (m_wvalid),
      .m_wready          (m_wready),
      .m_bid             (m_bid),
      .m_bresp           (m_bresp),
      .m_bvalid          (m_bvalid),
      .m_bready          (m_bready),

      .retire_valid_o    (retire_vec_valid),
      .retire_pc_o       (retire_pc),
      .retire_inst_o     (retire_inst),
      .retire_rd_o       (retire_rd),
      .retire_wdata_o    (retire_wdata),
      .retire_priv_o     (retire_priv),
      .instret_o         (instret_o),
      .mcause_o          (mcause_o),
      .halted_o          (halted_o),
      .o_pmu_evt_pulse   (pmu_evt_o)
  );

  // ---------------------------------------------------------------------
  // AXI4 RAM（复用 verification/tb/core 的从端模型）：64 KiB @ MEM_BASE
  // ---------------------------------------------------------------------
  logic        pre_we;
  logic [63:0] pre_addr, pre_data;
  // GAP-A（取指看 PMA 的 x）之后，未在 sysmap 声明的区域默认 Device（x=0）⇒ 不可取指。
  // 本 TB 的窗口 0x1F00_0000 不属任何复位段，且必须保持**不可缓存**（TB 的 AXI RAM 只
  // 应答 uncached 访问），所以在复位释放后把段 6 改声明为 ATTR_IO + x=1（可执行 Device）。
  initial begin
    @(posedge rst_n);
    u_dut.u_sysmap.base_q[6] = 28'('h1F00_0000 >> 12);
    u_dut.u_sysmap.size_q[6] = 6'd4;                        // 4 KB << 4 = 64 KB
    u_dut.u_sysmap.attr_q[6] = 9'b010_011_101;              // IO + x=1（ATTR_IOX）
  end

  logic        ram_tohost_we, ram_uart_we, ram_err;
  logic [63:0] ram_tohost_data;
  logic [7:0]  ram_uart_data;
  logic [31:0] peek_idx;
  logic [63:0] peek_data;

  openpif_core_axi_ram #(
      .BASE      (MEM_BASE),
      .MEM_BYTES (64 * 1024),
      .UART_ADDR (64'h0000_0000_0000_0000)
  ) u_ram (
      .clk_i          (clk),
      .rst_n          (rst_n),
      .latency_i      (16'd2),
      .tohost_addr_i  (64'h0),
      .s_arid         (m_arid),
      .s_araddr       (64'(m_araddr)),
      .s_arlen        (m_arlen),
      .s_arsize       (m_arsize),
      .s_arburst      (m_arburst),
      .s_arvalid      (m_arvalid),
      .s_arready      (m_arready),
      .s_rid          (m_rid),
      .s_rdata        (m_rdata),
      .s_rresp        (m_rresp),
      .s_rlast        (m_rlast),
      .s_rvalid       (m_rvalid),
      .s_rready       (m_rready),
      .s_awid         (m_awid),
      .s_awaddr       (64'(m_awaddr)),
      .s_awlen        (m_awlen),
      .s_awsize       (m_awsize),
      .s_awburst      (m_awburst),
      .s_awvalid      (m_awvalid),
      .s_awready      (m_awready),
      .s_wdata        (m_wdata),
      .s_wstrb        (m_wstrb),
      .s_wlast        (m_wlast),
      .s_wvalid       (m_wvalid),
      .s_wready       (m_wready),
      .s_bid          (m_bid),
      .s_bresp        (m_bresp),
      .s_bvalid       (m_bvalid),
      .s_bready       (m_bready),
      .tohost_we      (ram_tohost_we),
      .tohost_data    (ram_tohost_data),
      .uart_we        (ram_uart_we),
      .uart_data      (ram_uart_data),
      .err_o          (ram_err),
      .pre_we         (pre_we),
      .pre_addr       (pre_addr),
      .pre_data       (pre_data),
      .peek_idx       (peek_idx),
      .peek_data      (peek_data)
  );

  task automatic ram_peek(input logic [63:0] addr, output logic [63:0] data);
    peek_idx = 32'((addr - MEM_BASE) >> 3);
    #0.1 data = peek_data;
  endtask

  task automatic ram_poke(input logic [63:0] addr, input logic [63:0] data);
    @(negedge clk);
    pre_we   = 1'b1;
    pre_addr = addr;
    pre_data = data;
    @(posedge clk);
    @(negedge clk);
    pre_we   = 1'b0;
  endtask

  // ---------------------------------------------------------------------
  // 抽象访问（模拟 DM 侧）：回执是寄存 1 拍的脉冲
  // ---------------------------------------------------------------------
  task automatic poll_rsp(output logic [63:0] data, output bit err);
    int t;
    bit got;
    got = 1'b0; t = 0; data = 64'd0; err = 1'b1;
    while (!got && (t < 4000)) begin
      if (dbg_reg_rsp_vld) begin
        data = dbg_reg_rdata;
        err  = dbg_reg_err;
        got  = 1'b1;
      end else begin
        @(negedge clk);
        t = t + 1;
      end
    end
    if (!got) begin
      fail_cnt++;
      $display("FAIL abstract rsp timeout");
    end
  endtask

  task automatic abstr_access(input bit is_csr, input bit wr, input logic [15:0] addr,
                              input logic [63:0] wdata, input logic [1:0] size,
                              output logic [63:0] rdata, output bit err);
    @(negedge clk);
    dbg_reg_vld    = 1'b1;
    dbg_reg_wr     = wr;
    dbg_reg_is_csr = is_csr;
    dbg_reg_addr   = addr;
    dbg_reg_wdata  = wdata;
    dbg_reg_size   = size;
    @(posedge clk);
    @(negedge clk);
    dbg_reg_vld    = 1'b0;
    poll_rsp(rdata, err);
    @(negedge clk);
  endtask

  task automatic csr_rd(input logic [11:0] a, output logic [63:0] d, output bit e);
    abstr_access(1'b1, 1'b0, {4'd0, a}, 64'd0, 2'd3, d, e);
  endtask
  task automatic csr_wr(input logic [11:0] a, input logic [63:0] d, output bit e);
    logic [63:0] dummy;
    abstr_access(1'b1, 1'b1, {4'd0, a}, d, 2'd3, dummy, e);
  endtask
  task automatic gpr_wr(input logic [4:0] rn, input logic [63:0] d, input logic [1:0] sz,
                        output bit e);
    logic [63:0] dummy;
    abstr_access(1'b0, 1'b1, {11'd0, rn}, d, sz, dummy, e);
  endtask
  task automatic gpr_rd(input logic [4:0] rn, output logic [63:0] d, output bit e);
    abstr_access(1'b0, 1'b0, {11'd0, rn}, 64'd0, 2'd3, d, e);
  endtask

  // ---------------------------------------------------------------------
  // PB 窗口（DM postexec 语义）：vld 电平保持，insn 由 core 请求的 idx 选
  // ---------------------------------------------------------------------
  logic [31:0] progbuf [0:15];
  logic        dm_win_busy;

  assign dbg_pb_insn = dm_win_busy ? progbuf[dbg_pb_idx] : 32'h0000_0013;

  task automatic pb_window(input logic [31:0] i0, i1, i2, i3,
                           output int n_done, output bit got_err);
    int t;
    n_done  = 0;
    got_err = 1'b0;
    progbuf[0] = i0;
    progbuf[1] = i1;
    progbuf[2] = i2;
    progbuf[3] = i3;
    @(negedge clk);
    dm_win_busy = 1'b1;
    dbg_pb_vld  = 1'b1;
    dbg_pb_itr  = 1'b0;
    t = 0;
    while ((t < 4000) && (n_done == 0) && !got_err) begin
      @(negedge clk);
      if (dbg_pb_done) n_done  = n_done + 1;
      if (dbg_pb_err)  got_err = 1'b1;
      t = t + 1;
    end
    // 真实 DM 在 CMD_FIN 才清 `pb_vld_q`：done 之后它还高 1~2 拍。这里按同样的
    // 时序保持 vld（回归"vld 下降沿之前不得重开空窗口"的修正）。
    repeat (2) @(negedge clk);
    dbg_pb_vld  = 1'b0;
    dm_win_busy = 1'b0;
    repeat (3) @(negedge clk);
  endtask

  task automatic wait_halted(output int ncyc);
    int t;
    t = 0;
    while ((t < 8000) && !dbg_halted_o) begin
      @(negedge clk);
      t = t + 1;
    end
    ncyc = t;
  endtask

  task automatic wait_running(output int ncyc);
    int t;
    t = 0;
    while ((t < 8000) && dbg_halted_o) begin
      @(negedge clk);
      t = t + 1;
    end
    ncyc = t;
  endtask

  // ---------------------------------------------------------------------
  // 指令编码
  // ---------------------------------------------------------------------
  function automatic logic [31:0] enc_addi(input logic [4:0] rd, input logic [4:0] rs1,
                                           input logic [11:0] imm);
    enc_addi = {imm, rs1, 3'b000, rd, 7'b0010011};
  endfunction
  function automatic logic [31:0] enc_jal_x0_0();
    enc_jal_x0_0 = 32'h0000_006F;   // jal x0, 0（自环）
  endfunction
  function automatic logic [31:0] enc_sw(input logic [4:0] rs2, input logic [4:0] rs1,
                                         input logic [11:0] imm);
    enc_sw = {imm[11:5], rs2, rs1, 3'b010, imm[4:0], 7'b0100011};
  endfunction
  function automatic logic [31:0] enc_lw(input logic [4:0] rd, input logic [4:0] rs1,
                                         input logic [11:0] imm);
    enc_lw = {imm, rs1, 3'b010, rd, 7'b0000011};
  endfunction

  localparam logic [31:0] INS_EBREAK = 32'h0010_0073;

  logic [63:0] rd_val;
  bit          rd_err;
  int          ncyc, n_done, retire_cnt;
  bit          pb_err, seen_retire;
  logic [63:0] dpc0, dpc1, mem_word;
  logic [63:0] instret0, instret1;

  initial begin
    dbg_halt_req = 1'b0; dbg_resume_req = 1'b0; dbg_resethaltreq = 1'b0;
    dbg_step = 1'b0; dbg_reg_vld = 1'b0; dbg_reg_wr = 1'b0;
    dbg_reg_is_csr = 1'b0; dbg_reg_addr = 16'd0; dbg_reg_wdata = 64'd0;
    dbg_reg_size = 2'd0; dbg_pb_vld = 1'b0; dbg_pb_itr = 1'b0;
    dm_win_busy = 1'b0;
    boot_pc = 64'd0;    // tie 0 ⇒ 用参数 BOOT_PC_DFLT
    irq_src = 17'd0;
    pre_we  = 1'b0; pre_addr = 64'd0; pre_data = 64'd0;
    peek_idx = 32'd0;
    for (int i = 0; i < 16; i++) progbuf[i] = 32'h0000_0013;

    // ---- 程序（8 字节字，小端）：addi x1,x0,0 / addi x2,x0,0x123 /
    //      addi x3,x0,0x456 / addi x4,x2,0 / jal x0,0 ---------------------
    ram_poke(PROG_PC + 64'd0,
             {enc_addi(5'd2, 5'd0, 12'h123), enc_addi(5'd1, 5'd0, 12'h000)});
    ram_poke(PROG_PC + 64'd8,
             {enc_addi(5'd4, 5'd2, 12'h000), enc_addi(5'd3, 5'd0, 12'h456)});
    ram_poke(PROG_PC + 64'd16,
             {32'h0000_0013, enc_jal_x0_0()});

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (8) @(negedge clk);

    // =================================================================
    // D0 正常执行
    // =================================================================
    seen_retire = 1'b0; retire_cnt = 0;
    while ((retire_cnt < 4000) && !seen_retire) begin
      @(negedge clk);
      retire_cnt = retire_cnt + 1;
      if (retire_vec_valid != 6'd0) seen_retire = 1'b1;
    end
    chk(seen_retire, "D0 core retires before halt");
    chk(!dbg_halted_o && (halted_o == dbg_halted_o), "D0 not halted; halted_o == dbg halted");

    // =================================================================
    // D1 haltreq → HALTED
    // =================================================================
    @(negedge clk);
    dbg_halt_req = 1'b1;
    wait_halted(ncyc);
    chk(dbg_halted_o, "D1 dbg_halted_o after haltreq");
    chk(dbg_mode_o, "D1 dbg_mode_o");
    chk(halted_o, "D1 halted_o == debug halted");
    chk(dbg_halt_cause == 4'd3, "D1 dcsr.cause == 3 (haltreq)");
    chk(dbg_dcsr_prv == 2'd3, "D1 dcsr.prv == M");
    dpc0 = dbg_dpc;
    chk((dpc0 >= PROG_PC) && (dpc0 < PROG_PC + 64'd64), "D1 dpc inside program");
    chk(dpc0[1:0] == 2'b00, "D1 dpc is an instruction boundary");
    @(negedge clk);
    dbg_halt_req = 1'b0;
    repeat (6) @(negedge clk);
    chk(dbg_halted_o, "D1 stays halted after haltreq deassert");

    retire_cnt = 0;
    repeat (30) begin
      @(negedge clk);
      if (retire_vec_valid != 6'd0) retire_cnt = retire_cnt + 1;
    end
    chk(retire_cnt == 0, "D1 no real instruction retires while halted");

    // =================================================================
    // D2 抽象 CSR 读
    // =================================================================
    csr_rd(12'h7B0, rd_val, rd_err);
    chk(!rd_err, "D2 dcsr read no err");
    chk(rd_val[31:28] == 4'd4, "D2 dcsr.xdebugver == 4");
    chk(rd_val[8:6] == 3'd3, "D2 dcsr.cause == 3");
    csr_rd(12'h341, rd_val, rd_err);
    chk(!rd_err, "D2 mepc read no err (M CSR accessible in debug)");
    csr_rd(12'h7B1, rd_val, rd_err);
    chk(!rd_err && (rd_val == dpc0), "D2 dpc readback == dbg_dpc_o");

    // =================================================================
    // D3/D4 GPR 64 bit 写 → 读（9 条 PB 微序列 → dscratch0 读回）
    // =================================================================
    gpr_wr(5'd5, 64'hDEAD_BEEF_1234_5678, 2'd3, rd_err);
    chk(!rd_err, "D3 GPR64 write no err");
    gpr_rd(5'd5, rd_val, rd_err);
    chk(!rd_err && (rd_val == 64'hDEAD_BEEF_1234_5678),
        "D4 GPR64 readback == written value (via dscratch0)");

    // =================================================================
    // D5 32 bit 符号扩展（2 条短序列）
    // =================================================================
    gpr_wr(5'd6, 64'h0000_0000_FFFF_FFFB, 2'd2, rd_err);
    chk(!rd_err, "D5 GPR32 write no err");
    gpr_rd(5'd6, rd_val, rd_err);
    chk(!rd_err && (rd_val == 64'hFFFF_FFFF_FFFF_FFFB),
        "D5 GPR32 write sign-extended to XLEN");

    // =================================================================
    // D6 PB 窗口：addi x7,x0,0x11 + ebreak
    // =================================================================
    pb_window(enc_addi(5'd7, 5'd0, 12'h011), INS_EBREAK, 32'h13, 32'h13,
              n_done, pb_err);
    chk(!pb_err && (n_done == 1), "D6 PB window done (addi+ebreak)");
    gpr_rd(5'd7, rd_val, rd_err);
    chk(!rd_err && (rd_val == 64'h11), "D6 PB addi wrote x7 = 0x11");

    // =================================================================
    // D7 PB 访存：x8 = PB_DATA，sw x7 → 内存；lw x9 → 读回
    // =================================================================
    gpr_wr(5'd8, PB_DATA, 2'd3, rd_err);
    chk(!rd_err, "D7 x8 = PB_DATA");
    pb_window(enc_sw(5'd7, 5'd8, 12'd0), INS_EBREAK, 32'h13, 32'h13,
              n_done, pb_err);
    chk(!pb_err && (n_done == 1), "D7 PB store window done");
    ram_peek(PB_DATA, mem_word);
    chk(mem_word == 64'h11, "D7 PB store reached memory at 0x1F00_5000");
    pb_window(enc_lw(5'd9, 5'd8, 12'd0), INS_EBREAK, 32'h13, 32'h13,
              n_done, pb_err);
    chk(!pb_err && (n_done == 1), "D7 PB load window done");
    gpr_rd(5'd9, rd_val, rd_err);
    chk(!rd_err && (rd_val == 64'h11), "D7 PB load read back 0x11");

    // =================================================================
    // D8 单步：dpc = PROG+12（addi x4,x2,0）、dcsr.step=1 → 1 条后 cause=4
    // =================================================================
    csr_wr(12'h7B1, PROG_PC + 64'd12, rd_err);                     // dpc
    chk(!rd_err && (dbg_dpc == PROG_PC + 64'd12), "D8 dpc written");
    csr_wr(12'h7B0, 64'h0000_0000_0000_0007, rd_err);              // prv=M, step=1
    chk(!rd_err && (dbg_dcsr_step == 1'b1), "D8 dcsr.step written");
    dpc0     = dbg_dpc;
    instret0 = instret_o;
    @(negedge clk);
    dbg_resume_req = 1'b1;
    @(posedge clk);
    @(negedge clk);
    dbg_resume_req = 1'b0;
    wait_running(ncyc);
    chk(!dbg_halted_o, "D8 resume leaves halted (step running)");
    wait_halted(ncyc);
    chk(dbg_halted_o, "D8 re-halts after one instruction");
    chk(dbg_halt_cause == 4'd4, "D8 dcsr.cause == 4 (step)");
    instret1 = instret_o;
    chk(instret1 == instret0 + 64'd1, "D8 exactly one instruction retired");
    dpc1 = dbg_dpc;
    chk(dpc1 == PROG_PC + 64'd16, "D8 dpc = next instruction after the step");

    // =================================================================
    // D9 清 step 后 resume：正常流恢复
    // =================================================================
    csr_wr(12'h7B0, 64'h0000_0000_0000_0003, rd_err);              // prv=M, step=0
    chk(!rd_err && (dbg_dcsr_step == 1'b0), "D9 dcsr.step cleared");
    @(negedge clk);
    dbg_resume_req = 1'b1;
    @(posedge clk);
    @(negedge clk);
    dbg_resume_req = 1'b0;
    wait_running(ncyc);
    chk(!dbg_halted_o, "D9 resumed");
    seen_retire = 1'b0; retire_cnt = 0;
    while ((retire_cnt < 4000) && !seen_retire) begin
      @(negedge clk);
      retire_cnt = retire_cnt + 1;
      if (retire_vec_valid != 6'd0) seen_retire = 1'b1;
    end
    chk(seen_retire, "D9 normal retirement resumes after debug");

    // =================================================================
    // D10 二次 halt（FSM 可重入）
    // =================================================================
    @(negedge clk);
    dbg_halt_req = 1'b1;
    wait_halted(ncyc);
    chk(dbg_halted_o && (dbg_halt_cause == 4'd3), "D10 re-entrant halt works");
    @(negedge clk);
    dbg_halt_req = 1'b0;

    $display("TB core_dbg: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_core_dbg failed");
    $finish;
  end

  // 全局看门狗
  initial begin
    #8_000_000;
    $display("FAIL watchdog: tb_core_dbg timeout");
    $fatal(1, "tb_core_dbg watchdog");
  end

endmodule
