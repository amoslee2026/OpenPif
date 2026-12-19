// =============================================================================
// pic_axi_bfm.svh — PIC 单元 TB 的 AXI 单拍 BFM 与寄存器便捷封装
//
// 由 `verification/tb/unit/pic/tb_openpif_pic_top.sv` 在模块体内 `include`；依赖该文件里
// 已声明的 AXI 信号（aw*/w*/b*/ar*/r*）、`clk`、`rst_n`、`M`、检查器
// `chk`/`chk_eq` 与 `PLIC_BASE`/`CLINT_BASE` 参数。
//
// @spec-ref spec/ip/interrupt_bus.md §1.4 §1.5
// =============================================================================

  // ---------------------------------------------------------------------------
  // AXI 单拍访问
  // ---------------------------------------------------------------------------
  task automatic axi_wr(input logic [31:0] addr, input logic [31:0] data,
                        input logic [3:0] strb, input logic [1:0] user,
                        output logic [1:0] resp);
    begin
      @(negedge clk);
      awid = 4'd0; awaddr = addr; awlen = 8'd0; awsize = 3'b010;
      awburst = 2'b01; awprot = 3'b000; awuser = user; awvalid = 1'b1;
      @(negedge clk);                       // AW 在中间 posedge 握手
      awvalid = 1'b0;
      wdata = data; wstrb = strb; wlast = 1'b1; wvalid = 1'b1;
      @(negedge clk);                       // 首拍 W 握手
      wvalid = 1'b0; wlast = 1'b0; wstrb = 4'd0;
      while (!bvalid) @(negedge clk);
      resp = bresp;
      bready = 1'b1;
      @(negedge clk);
      bready = 1'b0;
    end
  endtask

  task automatic axi_rd(input logic [31:0] addr, input logic [1:0] user,
                        output logic [31:0] data, output logic [1:0] resp);
    begin
      @(negedge clk);
      arid = 4'd0; araddr = addr; arlen = 8'd0; arsize = 3'b010;
      arburst = 2'b01; arprot = 3'b000; aruser = user; arvalid = 1'b1;
      @(negedge clk);                       // AR 握手
      arvalid = 1'b0;
      while (!rvalid) @(negedge clk);
      data = rdata; resp = rresp;
      rready = 1'b1;
      @(negedge clk);
      rready = 1'b0;
    end
  endtask

  // 寄存器访问便捷封装（M 态，期望 OKAY）
  task automatic wr32(input logic [31:0] addr, input logic [31:0] data);
    logic [1:0] rs;
    begin
      axi_wr(addr, data, 4'hF, M, rs);
      chk(rs == 2'b00, $sformatf("wr32 0x%08x unexpected resp=%b", addr, rs));
    end
  endtask

  task automatic rd32(input logic [31:0] addr, output logic [31:0] data);
    logic [1:0] rs;
    begin
      axi_rd(addr, M, data, rs);
      chk(rs == 2'b00, $sformatf("rd32 0x%08x unexpected resp=%b", addr, rs));
    end
  endtask

  task automatic rd_exp(input logic [31:0] addr, input logic [31:0] exp,
                        input string msg);
    logic [31:0] d;
    begin
      rd32(addr, d);
      chk_eq(d, exp, msg);
    end
  endtask

  function automatic logic [31:0] o_prio(input int id);
    o_prio = 32'(4 * id);
  endfunction

  function automatic logic [31:0] plic(input logic [31:0] off);
    plic = PLIC_BASE + off;
  endfunction

  function automatic logic [31:0] clint(input logic [31:0] off);
    clint = CLINT_BASE + off;
  endfunction

  task automatic do_reset;
    begin
      rst_n = 1'b0;
      awvalid = 0; arvalid = 0; wvalid = 0; bready = 0; rready = 0;
      awaddr = 0; araddr = 0; wdata = 0; wstrb = 0; wlast = 0;
      awlen = 0; arlen = 0; awsize = 0; arsize = 0; awburst = 0; arburst = 0;
      awuser = M; aruser = M; src = '0; src_pulse = '0;
      clint_ee = '1; stce = '0;
      repeat (3) @(negedge clk);
      rst_n = 1'b1;
      repeat (3) @(negedge clk);
    end
  endtask
