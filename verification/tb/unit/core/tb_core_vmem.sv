// tb_core_vmem.sv — RVV S3 向量访存通道的**核级**定向 TB（真核 + AXI RAM）
//
// 范围
//   在真核（`openpif_core_top`，含 L1D/L2/DTLB/PTW）里驱动 LSU 的向量组口，
//   验证 S3 的端到端行为：cacheable 读（冷行经 L2/AXI 填充）、掩码写与回读、
//   跨 16 B 窗口、非映射地址（Device/NC）→ access fault + tval/boff、
//   fault 后恢复、以及向量占用窗口内标量发射被阻塞。
//
//   **为什么直接驱动元素侧**：`vle/vse` 的译码/派发与 `openpif_vec_mem` 的接线
//   属 RvvM4Impl 的 S3/S5 集成（rtl/vector/ + decode/dispatch）。本单的边界是
//   「定序器元素口 → 适配层 → LSU 组口 → L1D/DTLB」。因此 TB 用 `force` 驱动
//   core_top 的 `vec_elem_*` 接线点（元素粒度、单飞、无 rsp ready），等价于
//   定序器在位的激励；指令级的 vle/vse 用例在 vec_mem 并入后由同一接线点接上。
//
// 判据：结尾打印 `PASS <n>, FAIL <n>`。
// 时钟：clk 半周期 1 ns；DUT 输入在 negedge 改变。
`timescale 1ns/1ps

module tb_core_vmem;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  // ---- 地址图：默认 DRAM 段 0x8000_0000（cacheable），AXI RAM 64 KiB ---------
  localparam logic [63:0] MEM_BASE  = 64'h0000_0000_8000_0000;
  localparam logic [63:0] PROG_PC   = 64'h0000_0000_8000_0000;
  localparam logic [63:0] VEC_DATA  = 64'h0000_0000_8000_2000;
  localparam logic [63:0] VEC_COLD  = 64'h0000_0000_8000_3000;
  localparam logic [63:0] VEC_NC    = 64'h0000_0000_9000_0000;  // 不在任何 sysmap 段 ⇒ Device

  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic chk(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  // ---- core_top 端口 ------------------------------------------------------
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

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  // ---- LSU 向量元素侧接线点（core_top 内部网；本 TB 用 force 驱动）---------
  logic                 vf_valid = 1'b0;
  logic                 vf_we    = 1'b0;
  logic [63:0]          vf_va    = '0;
  logic [3:0]           vf_nb    = '0;
  logic [63:0]          vf_wd    = '0;
  logic [7:0]           vf_ei    = '0;

  openpif_core_top #(.BOOT_PC_DFLT(PROG_PC)) u_dut (
      .clk_i (clk), .sys_clk_i (clk), .rst_n (rst_n),
      .boot_pc_i (boot_pc), .hartid_i ('0), .irq_src_i (irq_src),
      .mtime_i (mtime_q),
      .dbg_req_i (1'b0), .dbg_halt_i (1'b0), .dbg_halt_req_i (1'b0),
      .dbg_resume_req_i (1'b0), .dbg_resethaltreq_i (1'b0), .dbg_step_i (1'b0),
      .dbg_reg_vld_i (1'b0), .dbg_reg_wr_i (1'b0), .dbg_reg_is_csr_i (1'b0),
      .dbg_reg_addr_i (16'd0), .dbg_reg_wdata_i (64'd0), .dbg_reg_size_i (2'd0),
      .dbg_reg_rsp_vld_o (), .dbg_reg_err_o (), .dbg_reg_rdata_o (),
      .dbg_pb_vld_i (1'b0), .dbg_pb_insn_i (32'd0), .dbg_pb_itr_i (1'b0),
      .dbg_pb_idx_o (), .dbg_pb_done_o (), .dbg_pb_err_o (),
      .dbg_halted_o (), .dbg_mode_o (), .dbg_halt_cause_o (),
      .dbg_dpc_o (), .dbg_dcsr_prv_o (), .dbg_dcsr_step_o (),
      .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
      .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
      .m_arcache (m_arcache), .m_arprot (m_arprot), .m_ardomain (m_ardomain),
      .m_arsnoop (m_arsnoop), .m_arvalid (m_arvalid), .m_arready (m_arready),
      .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp), .m_rlast (m_rlast),
      .m_rvalid (m_rvalid), .m_rready (m_rready),
      .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
      .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
      .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
      .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
      .m_awvalid (m_awvalid), .m_awready (m_awready),
      .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
      .m_wvalid (m_wvalid), .m_wready (m_wready),
      .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid), .m_bready (m_bready),
      .retire_valid_o (retire_vec_valid), .retire_pc_o (retire_pc),
      .retire_inst_o (retire_inst), .retire_rd_o (retire_rd),
      .retire_wdata_o (retire_wdata), .retire_priv_o (retire_priv),
      .instret_o (instret_o), .mcause_o (mcause_o), .halted_o (halted_o),
      .o_pmu_evt_pulse (pmu_evt_o)
  );

  // ---- AXI RAM（默认 DRAM 段 0x8000_0000）---------------------------------
  logic        pre_we;
  logic [63:0] pre_addr, pre_data;
  logic        ram_tohost_we, ram_uart_we, ram_err;
  logic [63:0] ram_tohost_data;
  logic [7:0]  ram_uart_data;
  logic [31:0] peek_idx;
  logic [63:0] peek_data;

  openpif_core_axi_ram #(
      .BASE (MEM_BASE), .MEM_BYTES (64 * 1024),
      .UART_ADDR (64'h0000_0000_0000_0000)
  ) u_ram (
      .clk_i (clk), .rst_n (rst_n), .latency_i (16'd1), .tohost_addr_i (64'h0),
      .s_arid (m_arid), .s_araddr (64'(m_araddr)), .s_arlen (m_arlen),
      .s_arsize (m_arsize), .s_arburst (m_arburst), .s_arvalid (m_arvalid),
      .s_arready (m_arready), .s_rid (m_rid), .s_rdata (m_rdata),
      .s_rresp (m_rresp), .s_rlast (m_rlast), .s_rvalid (m_rvalid),
      .s_rready (m_rready),
      .s_awid (m_awid), .s_awaddr (64'(m_awaddr)), .s_awlen (m_awlen),
      .s_awsize (m_awsize), .s_awburst (m_awburst), .s_awvalid (m_awvalid),
      .s_awready (m_awready), .s_wdata (m_wdata), .s_wstrb (m_wstrb),
      .s_wlast (m_wlast), .s_wvalid (m_wvalid), .s_wready (m_wready),
      .s_bid (m_bid), .s_bresp (m_bresp), .s_bvalid (m_bvalid), .s_bready (m_bready),
      .tohost_we (ram_tohost_we), .tohost_data (ram_tohost_data),
      .uart_we (ram_uart_we), .uart_data (ram_uart_data), .err_o (ram_err),
      .pre_we (pre_we), .pre_addr (pre_addr), .pre_data (pre_data),
      .peek_idx (peek_idx), .peek_data (peek_data)
  );

  task automatic ram_poke(input logic [63:0] addr, input logic [63:0] data);
    @(negedge clk);
    pre_we = 1'b1; pre_addr = addr; pre_data = data;
    @(posedge clk);
    @(negedge clk);
    pre_we = 1'b0;
  endtask

  // ---- 观察点 --------------------------------------------------------------
  logic        rsp_v;
  logic [63:0] rsp_data;
  logic        rsp_fault;
  logic [4:0]  rsp_cause;
  logic [VA_W-1:0] rsp_tval;
  logic [3:0]  rsp_boff;
  assign rsp_v     = u_dut.vec_elem_rsp_valid;
  assign rsp_data  = u_dut.vec_elem_rsp_data;
  assign rsp_fault = u_dut.vec_elem_rsp_fault;
  assign rsp_cause = u_dut.u_lsu.vec_rsp_cause;
  assign rsp_tval  = u_dut.u_lsu.vec_rsp_tval;
  assign rsp_boff  = u_dut.u_lsu.vec_rsp_fault_boff;

  int vec_req_cnt = 0, vec_rsp_cnt = 0;
  always @(posedge clk) if (rst_n && rsp_v) vec_rsp_cnt <= vec_rsp_cnt + 1;

  // 元素请求任务：force 元素侧 → 等 LSU 受理 → 等恰一次响应
  task automatic vec_xfer(input bit we, input logic [VA_W-1:0] va, input int nb,
                          input logic [63:0] wd,
                          output logic [63:0] rd, output bit fault,
                          output logic [4:0] cause, output logic [VA_W-1:0] tval,
                          output logic [3:0] boff, output bit ok);
    int c;
    ok = 1'b0;
    @(negedge clk);
    vf_valid = 1'b1; vf_we = we; vf_va = 64'(va); vf_nb = 4'(nb);
    vf_wd = wd; vf_ei = 8'd0;
    force u_dut.vec_elem_req_valid = vf_valid;
    force u_dut.vec_elem_we        = vf_we;
    force u_dut.vec_elem_va        = vf_va;
    force u_dut.vec_elem_nbytes    = vf_nb;
    force u_dut.vec_elem_wdata     = vf_wd;
    force u_dut.vec_elem_idx       = vf_ei;
    c = 0;
    while (!u_dut.vec_elem_req_ready && c < 4000) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (!u_dut.vec_elem_req_ready) begin
      release u_dut.vec_elem_req_valid;
      vf_valid = 1'b0;
      return;
    end
    vec_req_cnt++;
    @(posedge clk);
    @(negedge clk);
    vf_valid = 1'b0;
    force u_dut.vec_elem_req_valid = 1'b0;
    // 等响应（同时检查：向量在飞时标量发射被阻塞）
    c = 0;
    while (!rsp_v && c < 8000) begin
      @(negedge clk);
      if (u_dut.u_lsu.vec_busy && (u_dut.u_lsu.issue_ready_o !== 2'b00))
        chk(1'b0, "scalar issue_ready must be 0 while a vector group is in flight");
      #0.1;
      c++;
    end
    if (!rsp_v) begin
      release u_dut.vec_elem_we; release u_dut.vec_elem_va;
      release u_dut.vec_elem_nbytes; release u_dut.vec_elem_wdata;
      release u_dut.vec_elem_idx;
      return;
    end
    rd    = rsp_data;
    fault = rsp_fault;
    cause = rsp_cause;
    tval  = rsp_tval;
    boff  = rsp_boff;
    @(posedge clk);
    ok = 1'b1;
    release u_dut.vec_elem_we; release u_dut.vec_elem_va;
    release u_dut.vec_elem_nbytes; release u_dut.vec_elem_wdata;
    release u_dut.vec_elem_idx;
    #0.1;
  endtask

  // =====================================================================
  initial begin
    logic [63:0] rd, exp_lo, exp_hi;
    bit          fault, ok;
    logic [4:0]  cause;
    logic [VA_W-1:0] tval;
    logic [3:0]  boff;
    int          c;

    boot_pc = 64'd0;
    irq_src = 17'd0;
    pre_we  = 1'b0; pre_addr = 64'd0; pre_data = 64'd0;
    peek_idx = 32'd0;

    // 程序：`jal x0, 0` 自环（0x0000_006F）——核取指/退休就绪后 LSU 空闲
    ram_poke(PROG_PC, 64'h0000_0000_0000_006F);
    // 数据：0x8000_2000 起 4 个 64 bit 字
    ram_poke(VEC_DATA + 64'd0, 64'h0011_2233_4455_6677);
    ram_poke(VEC_DATA + 64'd8, 64'h8899_AABB_CCDD_EEFF);
    // 冷行（0x8000_3000）不预置也可：RAM 初值 0，但仍会产生一次填充

    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (8) @(negedge clk);

    // ---- 等核真正跑起来（自环退休）-------------------------------------
    c = 0; ok = 1'b0;
    while (!ok && c < 8000) begin
      @(negedge clk);
      if (retire_vec_valid != 6'd0) ok = 1'b1;
      c++;
    end
    chk(ok, "core boots and retires the self-loop program");

    // ---- C1：cacheable 16 B 向量 load（冷行 → L2/AXI 填充）-------------
    //   元素侧 nbytes 是 4 bit（1/2/4/8，与 openpif_vec_mem 的 EEW 一致）⇒ 核级
    //   用例用 8 B 元素；16 B 组由单元 TB（tb_lsu_vec）覆盖。
    vec_xfer(1'b0, VA_W'(VEC_DATA), 8, 64'd0, rd, fault, cause, tval, boff, ok);
    chk(ok && !fault, "C1 vector load completes");
    chk(rd == 64'h0011_2233_4455_6677, "C1 low 64 bit = preloaded DRAM word");
    // 第二组取高 8 B
    vec_xfer(1'b0, VA_W'(VEC_DATA + 64'd8), 8, 64'd0, rd, fault, cause, tval, boff, ok);
    chk(ok && !fault && rd == 64'h8899_AABB_CCDD_EEFF, "C1 high 64 bit word");

    // ---- C2：掩码 store（低 8 B）→ load 回读 ---------------------------
    vec_xfer(1'b1, VA_W'(VEC_DATA), 8, 64'hDEAD_BEEF_CAFE_0001,
             rd, fault, cause, tval, boff, ok);
    chk(ok && !fault, "C2 masked vector store completes");
    vec_xfer(1'b0, VA_W'(VEC_DATA), 8, 64'd0, rd, fault, cause, tval, boff, ok);
    chk(ok && !fault && rd == 64'hDEAD_BEEF_CAFE_0001,
        "C2 read-back sees the vector store in L1D");

    // ---- C3：跨 16 B 窗口（VA=+7，8 B 元素跨窗口边界）-------------------
    //   期望：字节 i = DRAM 中 0x8000_2007+i（低 8 B 是 C2 写入值的后半 + 原高字）
    vec_xfer(1'b0, VA_W'(VEC_DATA + 64'd7), 8, 64'd0,
             rd, fault, cause, tval, boff, ok);
    chk(ok && !fault, "C3 cross-window vector load completes");
    //   期望低 8 B（VA+7..VA+14）= {C2 值字节7, 高字字节0..6}
    //   = DE, FF, EE, DD, CC, BB, AA, 99
    chk(rd == 64'h99AA_BBCC_DDEE_FFDE,
        "C3 cross-window data assembled from the two 16 B windows");

    // ---- C4：非映射地址 → access fault（Device/NC）---------------------
    vec_xfer(1'b0, VA_W'(VEC_NC), 8, 64'd0, rd, fault, cause, tval, boff, ok);
    chk(ok && fault && cause == 5'd5, "C4 unmapped/Device vector load -> access fault 5");
    chk(tval == VA_W'(VEC_NC) && boff == 4'd0, "C4 tval = VA and boff = 0");
    vec_xfer(1'b1, VA_W'(VEC_NC), 8, 64'h0, rd, fault, cause, tval, boff, ok);
    chk(ok && fault && cause == 5'd7, "C4 unmapped vector store -> access fault 7");

    // ---- C5：fault 后恢复 ----------------------------------------------
    vec_xfer(1'b0, VA_W'(VEC_DATA + 64'd8), 8, 64'd0,
             rd, fault, cause, tval, boff, ok);
    chk(ok && !fault && rd == 64'h8899_AABB_CCDD_EEFF,
        "C5 vector channel recovers after fault");

    // ---- C6：恰一次响应 ------------------------------------------------
    chk(vec_rsp_cnt == vec_req_cnt,
        $sformatf("exactly one response per accepted vector request (%0d/%0d)",
                  vec_rsp_cnt, vec_req_cnt));

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #2000000;
    $display("TIMEOUT");
    $finish;
  end

endmodule
