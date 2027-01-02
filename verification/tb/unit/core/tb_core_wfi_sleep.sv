// tb_core_wfi_sleep.sv — SYS-10（SC-SLEEP）WFI 睡眠闭环：真核 + AXI RAM
//
// 目的
//   在 `openpif_core_top` 上验证 spec/design/microarch/system.md §6/§10 的 WFI 语义，
//   而不是只测单模块（`tb_trap` 已覆盖 trap 内部的 wfi_q/sleep 组合）：
//     W0 复位后不在睡眠：`core_sleep_o=0`、`lpmd_b=11`；
//     W1 `wfi` **退休**后才进睡眠：`core_sleep_o=1`、`lpmd_b=00`，且睡眠前最后一次提交
//        正是该 `wfi`（PC = PROG+24）；随后 200 拍内**没有任何提交**（retire_valid=0）；
//     W2 注入 MSIP（`irq_src[3]`）→ `core_sleep_o` ≤2 拍撤除；中断在退休边界采信
//        （`mcause` = 0x8000_0000_0000_0003），`wfi` 之后的指令真正执行
//        （`sd` 把 0x22 写进 RAM）；
//     W3 程序走到第二条 `wfi` 再次睡眠 → `haltreq` 唤醒：`core_sleep_o` ≤2 拍撤除、
//        进入 HALTED、`dpc` ≥ 第二条 `wfi` 的下一条；resume 后程序继续
//        （第二个 `sd` 把 0x44 写进 RAM）。
//
// 判据
//   `TB core_wfi_sleep: PASS n, FAIL 0`；超时走 `$fatal`（非 0 退出）。
//
// 时钟 / 时序约定
//   DUT 输入在 negedge 改变；程序由 `ram_poke` 预装，不依赖 ELF。
module tb_core_wfi_sleep;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  // ---- 地址图：程序 + 数据都在 RAM 里（64 KiB @ 0x1F00_0000）----------------
  localparam logic [63:0] MEM_BASE = 64'h0000_0000_1F00_0000;
  localparam logic [63:0] PROG_PC  = 64'h0000_0000_1F00_1000;
  localparam logic [63:0] DATA0    = 64'h0000_0000_1F00_1300;   // 第一次 wake 后写
  localparam logic [63:0] DATA1    = 64'h0000_0000_1F00_1308;   // 调试 resume 后写
  localparam logic [63:0] HANDLER  = 64'h0000_0000_1F00_1200;

  // 程序：prologue（mtvec / mie.MSIE / mstatus.MIE）→ wfi → 写 0x22 → wfi →
  //       写 0x44 → 自环。两条 store 都是「唤醒之后才允许提交」的观测点。
  localparam logic [63:0] PC_WFI1   = PROG_PC + 64'd24;
  localparam logic [63:0] PC_WFI2   = PROG_PC + 64'd44;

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

  // ---- 低功耗钩子（SYS-10 / SYS-11 的被测输出）----
  logic                 core_sleep_o;
  logic [3:0]           clk_en;        // SYS-11：四域门控请求（高有效）
  logic [1:0]           lpmd_b;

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
      .lpmd_b_o           (lpmd_b),
      .core_sleep_o       (core_sleep_o),
      .clk_en_o           (clk_en),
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
  // 本 TB 的窗口 0x1F00_0000 不在复位 sysmap 的可执行段内，且必须保持不可缓存
  // （AXI RAM 只应答 uncached 访问）：复位释放后把段 6 改成 IO + x=1。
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
  // 指令编码
  // ---------------------------------------------------------------------
  localparam logic [31:0] INS_WFI    = 32'h1050_0073;
  localparam logic [31:0] INS_MRET   = 32'h3020_0073;
  localparam logic [31:0] INS_NOP    = 32'h0000_0013;

  function automatic logic [31:0] enc_lui(input logic [4:0] rd, input logic [19:0] imm20);
    enc_lui = {imm20, rd, 7'b0110111};
  endfunction
  function automatic logic [31:0] enc_addi(input logic [4:0] rd, input logic [4:0] rs1,
                                           input logic [11:0] imm);
    enc_addi = {imm, rs1, 3'b000, rd, 7'b0010011};
  endfunction
  function automatic logic [31:0] enc_sd(input logic [4:0] rs2, input logic [4:0] rs1,
                                         input logic [11:0] imm);
    enc_sd = {imm[11:5], rs2, rs1, 3'b011, imm[4:0], 7'b0100011};
  endfunction
  // CSRRW rd=x0（只写）
  function automatic logic [31:0] enc_csrw(input logic [11:0] csr, input logic [4:0] rs1);
    enc_csrw = {csr, rs1, 3'b001, 5'd0, 7'b1110011};
  endfunction
  // CSRRSI rd=x0（置位）
  function automatic logic [31:0] enc_csrsi(input logic [11:0] csr, input logic [4:0] uimm);
    enc_csrsi = {csr, uimm, 3'b110, 5'd0, 7'b1110011};
  endfunction
  // CSRRCI rd=x0（清位）
  function automatic logic [31:0] enc_csrci(input logic [11:0] csr, input logic [4:0] uimm);
    enc_csrci = {csr, uimm, 3'b111, 5'd0, 7'b1110011};
  endfunction
  function automatic logic [31:0] enc_jal_x0_0();
    enc_jal_x0_0 = 32'h0000_006F;
  endfunction

  // ---------------------------------------------------------------------
  // 等待 / 观测辅助
  // ---------------------------------------------------------------------
  task automatic wait_sleep(output int ncyc);
    int t;
    t = 0;
    while ((t < 40000) && !core_sleep_o) begin
      @(negedge clk);
      t = t + 1;
    end
    ncyc = t;
  endtask

  task automatic wait_wake(output int ncyc);
    int t;
    t = 0;
    #0;                                  // 让本拍对 core_sleep_o 的组合更新收敛
    while ((t < 400) && core_sleep_o) begin
      @(negedge clk);
      #0;
      t = t + 1;
    end
    ncyc = t;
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

  // 轮询 RAM 字直到等于 expected（最多 ncyc 拍）
  task automatic poll_mem(input logic [63:0] addr, input logic [63:0] expected,
                          input int ncyc, output bit ok);
    logic [63:0] d;
    int t;
    ok = 1'b0; t = 0;
    while (!ok && (t < ncyc)) begin
      ram_peek(addr, d);
      if (d == expected) ok = 1'b1;
      else begin
        @(negedge clk);
        t = t + 1;
      end
    end
  endtask

  int          ncyc, n_wait;
  int          sleep_no_retire_cnt;
  int          sleep_clk_en_bad_cnt;
  bit          got_sleep1, got_wake1, got_sleep2, got_data0, got_data1;
  bit          wake1_fast, wake2_fast;
  logic [63:0] instret_at_sleep;
  logic [63:0] pc_now, last_pc, mem_word;

  // 每次提交时记录组内最年轻的 PC（用于「睡眠前最后提交的就是 wfi」）
  // `wfi_age`：第一次 wfi 退休后经过的 posedge 数（0 = 就在上一 posedge 退休），
  // 用来把「wfi 提交 → core_sleep_o 置位」的相位固定成可失败的断言。
  int  wfi_age;
  bit  wfi_retired;
  always @(posedge clk) begin
    if (!rst_n) begin
      wfi_age <= -1;
    end else begin
      wfi_retired = 1'b0;
      if (retire_vec_valid != 6'd0) begin
        last_pc = retire_pc[0];
        for (int l = 0; l < 6; l++) begin
          if (retire_vec_valid[l]) last_pc = retire_pc[l];
          if (retire_vec_valid[l] && (retire_pc[l] == PC_WFI1)) wfi_retired = 1'b1;
        end
      end
      if (wfi_retired)       wfi_age <= 0;
      else if (wfi_age >= 0) wfi_age <= wfi_age + 1;
    end
  end

  // SYS-11：唤醒后 `wfi` 之后指令的退休观测（去抖窗口不得丢指令）。
  //   PC_WFI1+4 = addi x2, x0, 0x22；PC_WFI1+16 = sd x2, 0(x3)。
  bit retired_addi_x2;
  bit retired_sd_data0;
  always @(posedge clk) begin
    if (rst_n && (retire_vec_valid != 6'd0)) begin
      for (int l = 0; l < 6; l++) begin
        if (retire_vec_valid[l] && (retire_pc[l] == PC_WFI1 + 64'd4))  retired_addi_x2 <= 1'b1;
        if (retire_vec_valid[l] && (retire_pc[l] == PC_WFI1 + 64'd16)) retired_sd_data0 <= 1'b1;
      end
    end
  end

  initial begin
    irq_src        = 17'd0;
    dbg_halt_req   = 1'b0; dbg_resume_req = 1'b0; dbg_resethaltreq = 1'b0;
    dbg_step       = 1'b0; dbg_reg_vld = 1'b0; dbg_reg_wr = 1'b0;
    dbg_reg_is_csr = 1'b0; dbg_reg_addr = 16'd0; dbg_reg_wdata = 64'd0;
    dbg_reg_size   = 2'd0; dbg_pb_vld = 1'b0; dbg_pb_itr = 1'b0;
    dbg_pb_insn    = INS_NOP;
    boot_pc        = 64'd0;               // tie 0 ⇒ 用参数 BOOT_PC_DFLT
    pre_we         = 1'b0; pre_addr = 64'd0; pre_data = 64'd0;
    peek_idx       = 32'd0;
    last_pc        = 64'd0;
    retired_addi_x2  = 1'b0;
    retired_sd_data0 = 1'b0;

    // ---- 程序（8 字节字，小端） -----------------------------------------
    // 0  lui   x5, 0x1F001          ; mtvec = HANDLER
    // 4  addi  x5, x5, 0x200
    // 8  csrw  mtvec, x5
    // 12 csrrsi x0, mie, 8          ; MSIE
    // 16 csrrsi x0, mstatus, 8      ; MIE
    // 20 addi  x1, x0, 1
    // 24 wfi                        ; 第一次睡眠
    // 28 addi  x2, x0, 0x22
    // 32 lui   x3, 0x1F001
    // 36 addi  x3, x3, 0x300        ; x3 = DATA0
    // 40 sd    x2, 0(x3)            ; wake 之后才允许提交
    // 44 wfi                        ; 第二次睡眠（调试唤醒）
    // 48 addi  x4, x0, 0x44
    // 52 sd    x4, 8(x3)            ; 调试 resume 后执行
    // 56 jal   x0, 0
    ram_poke(PROG_PC + 64'd0,  {enc_addi(5'd5, 5'd5, 12'h200), enc_lui(5'd5, 20'h1F001)});
    ram_poke(PROG_PC + 64'd8,  {enc_csrsi(12'h304, 5'd8), enc_csrw(12'h305, 5'd5)});
    ram_poke(PROG_PC + 64'd16, {enc_addi(5'd1, 5'd0, 12'h001), enc_csrsi(12'h300, 5'd8)});
    ram_poke(PROG_PC + 64'd24, {enc_addi(5'd2, 5'd0, 12'h022), INS_WFI});
    ram_poke(PROG_PC + 64'd32, {enc_addi(5'd3, 5'd3, 12'h300), enc_lui(5'd3, 20'h1F001)});
    ram_poke(PROG_PC + 64'd40, {INS_WFI, enc_sd(5'd2, 5'd3, 12'd0)});
    ram_poke(PROG_PC + 64'd48, {enc_sd(5'd4, 5'd3, 12'd8), enc_addi(5'd4, 5'd0, 12'h044)});
    ram_poke(PROG_PC + 64'd56, {INS_NOP, enc_jal_x0_0()});
    // handler（HANDLER = PROG+0x200）：清 mie.MSIE 后 mret（一次性中断）
    ram_poke(HANDLER, {INS_MRET, enc_csrci(12'h304, 5'd8)});

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    // SYS-11：复位值 4'b1111（第 1 拍即全开）
    @(negedge clk);
    chk(clk_en == 4'b1111, "S11 reset: clk_en_o == 1111 on first cycle after reset");
    repeat (7) @(negedge clk);

    // =================================================================
    // W0 复位后不睡眠
    // =================================================================
    chk(!core_sleep_o, "W0 core_sleep_o low after reset");
    chk(lpmd_b == 2'b11, "W0 lpmd_b == 11 (normal) after reset");
    chk(clk_en == 4'b1111, "W0 clk_en_o == 1111 while running normally");

    // =================================================================
    // W1 wfi 退休 → 睡眠；睡眠期无提交
    // =================================================================
    wait_sleep(ncyc);
    chk(core_sleep_o, "W1 core_sleep_o rises after wfi");
    chk(ncyc < 40000, "W1 sleep reached within the timeout");
    chk(lpmd_b == 2'b00, "W1 lpmd_b == 00 (WFI low power)");
    chk(clk_en == 4'b0000, "W1 clk_en_o fully gated on the sleep cycle");
    chk(last_pc == PC_WFI1, "W1 last committed PC before sleep is the wfi");
    // SYS-11：wfi 退休到 core_sleep_o 置位的相位固定为 0~1 拍（契约：同拍或下一拍）
    chk(wfi_age >= 0 && wfi_age <= 1,
        "S11 W1 core_sleep_o asserts within 1 cycle of the wfi commit");
    instret_at_sleep = instret_o;

    // 200 拍无唤醒：必须一直睡、且 0 次提交、clk_en 保持全关
    sleep_no_retire_cnt = 0;
    sleep_clk_en_bad_cnt = 0;
    n_wait = 0;
    for (int t = 0; t < 200; t++) begin
      @(negedge clk);
      if (!core_sleep_o) n_wait++;                   // 无唤醒事件却醒来（应为 0）
      if (retire_vec_valid != 6'd0) sleep_no_retire_cnt++;
      if (clk_en != 4'b0000) sleep_clk_en_bad_cnt++;
    end
    chk(n_wait == 0, "W1 stays asleep without any wake event (200 cycles)");
    chk(sleep_no_retire_cnt == 0, "W1 no instruction retires during 200 sleep cycles");
    chk(sleep_clk_en_bad_cnt == 0, "W1 clk_en_o stays 0000 during 200 sleep cycles");
    chk(core_sleep_o && (lpmd_b == 2'b00), "W1 still asleep without wake event");

    // =================================================================
    // W2 MSIP 唤醒：≤2 拍撤除 sleep，中断采信，wfi 之后指令执行
    // =================================================================
    @(negedge clk);
    irq_src[3] = 1'b1;                       // MSIP pending（mip[3]，硬件只读位）
    wait_wake(n_wait);
    wake1_fast = (n_wait <= 2);
    chk(!core_sleep_o, "W2 core_sleep_o falls on MSIP");
    chk(wake1_fast, "W2 sleep released within 2 cycles");
    chk(lpmd_b == 2'b11, "W2 lpmd_b back to 11 after wake");

    // SYS-11：唤醒当拍 + 下一拍仍全关，第 3 拍恢复 —— 精确相位固定断言
    chk(clk_en == 4'b0000, "S11 W2 wake cycle: clk_en_o still 0000 (debounce 1/2)");
    @(negedge clk);
    chk(clk_en == 4'b0000, "S11 W2 wake cycle+1: clk_en_o still 0000 (debounce 2/2)");
    @(negedge clk);
    chk(clk_en == 4'b1111, "S11 W2 wake cycle+2: clk_en_o restored to 1111");

    // 中断在退休边界采信：mcause = 0x8000_0000_0000_0003（MSI）
    poll_mem(DATA0, 64'h22, 40000, got_data0);
    chk(got_data0, "W2 instruction after wfi executes (0x22 stored)");
    chk(mcause_o == 64'h8000_0000_0000_0003,
        "W2 mcause == machine software interrupt");
    // SYS-11：唤醒后无丢指令 —— wfi 的下一条（addi）与随后的 sd 都真正退休。
    // store 可能在退休前就写进 RAM（LSU 写口先于提交），故两标志都要等到退休观测。
    n_wait = 0;
    while ((n_wait < 400) && !(retired_addi_x2 && retired_sd_data0)) begin
      @(negedge clk);
      n_wait = n_wait + 1;
    end
    chk(retired_addi_x2, "W2 the instruction right after wfi retires (PC check)");
    chk(retired_sd_data0, "W2 the post-wake sd retires (PC check)");
    chk(instret_o > instret_at_sleep, "W2 instret advances after wake (no lost commits)");

    // =================================================================
    // W3 第二次 wfi → 调试唤醒 → resume
    // =================================================================
    wait_sleep(ncyc);
    chk(core_sleep_o, "W3 second wfi enters sleep again");
    chk(lpmd_b == 2'b00, "W3 lpmd_b == 00 on second sleep");

    @(negedge clk);
    dbg_halt_req = 1'b1;
    wait_wake(n_wait);
    wake2_fast = (n_wait <= 2);
    chk(!core_sleep_o, "W3 core_sleep_o falls on haltreq");
    chk(wake2_fast, "W3 sleep released within 2 cycles of haltreq");
    // SYS-11：调试唤醒同样满足 2 拍去抖
    chk(clk_en == 4'b0000, "S11 W3 wake cycle: clk_en_o still 0000 (debounce 1/2)");
    @(negedge clk);
    chk(clk_en == 4'b0000, "S11 W3 wake cycle+1: clk_en_o still 0000 (debounce 2/2)");
    @(negedge clk);
    chk(clk_en == 4'b1111, "S11 W3 wake cycle+2: clk_en_o restored to 1111");
    wait_halted(ncyc);
    chk(dbg_halted_o, "W3 debug halt reaches HALTED");
    chk(dbg_dpc >= PC_WFI2 + 64'd4, "W3 dpc is at/after the instruction following wfi");
    chk(dbg_dpc <= PROG_PC + 64'd64, "W3 dpc stays inside the program window");
    @(negedge clk);
    dbg_halt_req = 1'b0;

    @(negedge clk);
    dbg_resume_req = 1'b1;
    @(posedge clk);
    @(negedge clk);
    dbg_resume_req = 1'b0;
    wait_running(ncyc);
    chk(!dbg_halted_o, "W3 resume leaves HALTED");

    poll_mem(DATA1, 64'h44, 40000, got_data1);
    chk(got_data1, "W3 program continues after debug resume (0x44 stored)");
    chk(!core_sleep_o, "W3 running normally after resume");

    $display("TB core_wfi_sleep: PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $fatal(1, "tb_core_wfi_sleep failed");
    $finish;
  end

  // 全局看门狗
  initial begin
    #8_000_000;
    $display("FAIL watchdog: tb_core_wfi_sleep timeout");
    $fatal(1, "tb_core_wfi_sleep watchdog");
  end

endmodule
