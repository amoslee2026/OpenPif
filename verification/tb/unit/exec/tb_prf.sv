// tb_prf.sv — 物理寄存器堆包装 TB（14R/8W、读旧值、x0、fp 2R2W、压力扫描）
//
// 覆盖
//   - 8 个 int 写口写 → 7 组 14 个读口读，逐口地址/数据映射（含双源同组）；
//   - 读旧值：同拍同 preg 写后读返回**旧值**（WR_BYPASS=0；IQ ready 是寄存的，
//     消费者至少晚一拍发射；src_preg==dst_preg 时写优先读会形成自反组合环）；
//     多写口同址仍按编号大者胜（下一个时钟沿落盘）；
//   - preg 0 零寄存器：读恒 0、写被抑制、bypass valid=0；
//   - rd_en=0 → 读数据 0（阵列 RDLAT=0 未选通契约）；
//   - fp 2R2W：写后读、同拍读旧值、f0 不掩蔽；
//   - 30 拍 8W/14R 随机压力（确定性 xorshift）与参考模型逐口比对；
//   - bypass 端口等于本拍有效写总线（含 x0 抑制）。
//
// 判据：TB prf: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_prf;
  import openpif_params_pkg::*;
  import openpif_exec_pkg::*;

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
  always #1 clk = ~clk;

  localparam int INT_DEPTH = PRF_INT_ENTRIES;
  localparam int FP_DEPTH  = PRF_FP_ENTRIES;

  logic [PRF_RD_GROUPS_TOTAL-1:0]                   rd_en;
  logic [PRF_RD_GROUPS_TOTAL-1:0][1:0][PREG_W-1:0]  rd_addr;
  logic [PRF_RD_GROUPS_TOTAL-1:0][1:0][63:0]        rd_data;
  logic [PRF_INT_WR_PORTS-1:0]                wr_en;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]    wr_addr;
  logic [PRF_INT_WR_PORTS-1:0][63:0]          wr_data;
  logic [PRF_INT_WR_PORTS-1:0]                bypass_valid;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]    bypass_preg;
  logic [PRF_INT_WR_PORTS-1:0][63:0]          bypass_data;

  logic [PRF_FP_RD_PORTS-1:0]                 fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0]  fp_rd_addr;
  logic [PRF_FP_RD_PORTS-1:0][63:0]           fp_rd_data;
  logic [PRF_FP_WR_PORTS-1:0]                 fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]  fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]           fp_wr_data;
  logic [PRF_FP_WR_PORTS-1:0]                 fp_bypass_valid;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]  fp_bypass_preg;
  logic [PRF_FP_WR_PORTS-1:0][63:0]           fp_bypass_data;

  openpif_prf dut (
      .clk_i             (clk),
      .rd_en_i           (rd_en),
      .rd_addr_i         (rd_addr),
      .rd_data_o         (rd_data),
      .wr_en_i           (wr_en),
      .wr_addr_i         (wr_addr),
      .wr_data_i         (wr_data),
      .bypass_valid_o    (bypass_valid),
      .bypass_preg_o     (bypass_preg),
      .bypass_data_o     (bypass_data),
      .fp_rd_en_i        (fp_rd_en),
      .fp_rd_addr_i      (fp_rd_addr),
      .fp_rd_data_o      (fp_rd_data),
      .fp_wr_en_i        (fp_wr_en),
      .fp_wr_addr_i      (fp_wr_addr),
      .fp_wr_data_i      (fp_wr_data),
      .fp_bypass_valid_o (fp_bypass_valid),
      .fp_bypass_preg_o  (fp_bypass_preg),
      .fp_bypass_data_o  (fp_bypass_data)
  );

  // ---- 参考模型（读旧值 + 写口编号大者胜 + x0 掩蔽）----------------------
  logic [63:0] int_mem [0:INT_DEPTH-1];
  logic [63:0] fp_mem  [0:FP_DEPTH-1];

  always @(posedge clk) begin
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      if (wr_en[w] && (wr_addr[w] != '0)) int_mem[wr_addr[w]] <= wr_data[w];
    end
    for (int f = 0; f < PRF_FP_WR_PORTS; f++) begin
      if (fp_wr_en[f]) fp_mem[fp_wr_addr[f]] <= fp_wr_data[f];
    end
  end

  // 读旧值：同拍写口不影响读数据（写在本拍时钟沿才落盘）。
  function automatic logic [63:0] exp_int(input logic [PREG_W-1:0] addr);
    return (addr == '0) ? 64'd0 : int_mem[addr];
  endfunction

  function automatic logic [63:0] exp_fp(input logic [FP_PREG_W-1:0] addr);
    return fp_mem[addr];
  endfunction

  // ---- 驱动工具 ----------------------------------------------------------
  task automatic idle_bus();
    rd_en      = '0;
    fp_rd_en   = '0;
    wr_en      = '0;
    fp_wr_en   = '0;
    #0.2;
  endtask

  task automatic set_wr(input int port, input logic [PREG_W-1:0] addr,
                        input logic [63:0] data);
    wr_en[port]   = 1'b1;
    wr_addr[port] = addr;
    wr_data[port] = data;
  endtask

  // ---- 确定性随机源 ------------------------------------------------------
  logic [63:0] rng = 64'hD1B5_4A32_D192_ED03;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  logic [63:0] wr_vals [0:PRF_INT_WR_PORTS-1];
  logic [8:0]  wr_addrs [0:PRF_INT_WR_PORTS-1];
  logic [8:0]  rd_addrs [0:PRF_RD_GROUPS-1][0:1];

  initial begin
    rd_en    = '0;
    rd_addr  = '0;
    fp_rd_en = '0;
    fp_rd_addr = '0;
    wr_en    = '0;
    wr_addr  = '0;
    wr_data  = '0;
    fp_wr_en = '0;
    fp_wr_addr = '0;
    fp_wr_data = '0;
    for (int i = 0; i < INT_DEPTH; i++) int_mem[i] = 64'd0;
    for (int i = 0; i < FP_DEPTH; i++)  fp_mem[i]  = 64'd0;

    repeat (2) @(posedge clk);
    idle_bus();

    // ---- P0 预置全部 preg：让后续"未写入"判定不依赖阵列初值 ------------
    // 阵列（rtl/mem 模型）无复位，4 态仿真下未写项为 X；本段把 int/fp 全部
    // 项写成已知值，P1..P8 才能用 0/哨兵值判断写口是否真的生效。
    for (int base = 0; base < INT_DEPTH; base += PRF_INT_WR_PORTS) begin
      @(negedge clk);
      wr_en = '0;
      for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
        if ((base + w) < INT_DEPTH) begin
          set_wr(w, PREG_W'(base + w), 64'h0BAD_0000_0000_0000 + 64'(base + w));
        end
      end
    end
    for (int base = 0; base < FP_DEPTH; base += PRF_FP_WR_PORTS) begin
      @(negedge clk);
      fp_wr_en = '0;
      for (int f = 0; f < PRF_FP_WR_PORTS; f++) begin
        if ((base + f) < FP_DEPTH) begin
          fp_wr_en[f]   = 1'b1;
          fp_wr_addr[f] = FP_PREG_W'(base + f);
          fp_wr_data[f] = 64'h0F00_0000_0000_0000 + 64'(base + f);
        end
      end
    end
    @(negedge clk);
    idle_bus();

    // ---- P1 8 写口 → 14 读口映射 ----------------------------------------
    @(negedge clk);
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      set_wr(w, PREG_W'(w + 1), 64'h1000_0000_0000_0000 + 64'(w + 1));
    end
    @(negedge clk);   // 写已落盘
    wr_en = '0;
    rd_en = '1;       // 所有组使能
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      // 14 个读口全部落在已写的 preg 1..8 上（含重复地址，验证口独立）
      rd_addr[g][0] = PREG_W'(1 + (2*g) % PRF_INT_WR_PORTS);
      rd_addr[g][1] = PREG_W'(1 + (2*g + 1) % PRF_INT_WR_PORTS);
    end
    #0.2;
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      for (int s = 0; s < 2; s++) begin
        chk(rd_data[g][s] == 64'h1000_0000_0000_0000 + 64'(rd_addr[g][s]),
            $sformatf("P1 group%0d src%0d read preg %0d", g, s, rd_addr[g][s]));
      end
    end

    // ---- P2 读旧值：同拍写 preg 40，读口同时读 40 必须拿到旧值 -----------
    @(negedge clk);
    wr_en   = '0;
    set_wr(3, PREG_W'(40), 64'hAAAA_0000_0000_0003);
    rd_en   = '1;
    rd_addr[0][0] = PREG_W'(40);
    rd_addr[0][1] = PREG_W'(41);
    #0.2;
    chk(rd_data[0][0] == 64'h0BAD_0000_0000_0000 + 64'd40,
        "P2 read-old same cycle (write not visible)");
    chk(int_mem[40] != 64'hAAAA_0000_0000_0003, "P2 array not yet updated before edge");
    @(posedge clk);
    @(negedge clk);
    rd_en = '1;
    rd_addr[0][0] = PREG_W'(40);
    #0.2;
    chk(rd_data[0][0] == 64'hAAAA_0000_0000_0003, "P2 write visible after edge");

    // ---- P3 多写口同址：读旧值；编号大者在时钟沿胜出 ---------------------
    @(negedge clk);
    wr_en = '0;
    set_wr(2, PREG_W'(41), 64'h2222_2222_2222_2222);
    set_wr(7, PREG_W'(41), 64'h7777_7777_7777_7777);
    rd_addr[0][1] = PREG_W'(41);
    #0.2;
    chk(rd_data[0][1] == 64'h0BAD_0000_0000_0000 + 64'd41,
        "P3 same-cycle multiple writes not visible");
    @(posedge clk);
    @(negedge clk);
    rd_addr[0][1] = PREG_W'(41);
    #0.2;
    chk(rd_data[0][1] == 64'h7777_7777_7777_7777, "P3 highest write port wins");

    // ---- P4 x0：写被抑制、读恒 0、bypass valid=0 ------------------------
    @(negedge clk);
    wr_en = '0;
    set_wr(0, '0, 64'hDEAD_BEEF_DEAD_BEEF);
    rd_en = '1;
    rd_addr[1][0] = '0;
    rd_addr[1][1] = PREG_W'(1);
    #0.2;
    chk(rd_data[1][0] == 64'd0, "P4 x0 read is zero");
    chk(bypass_valid[0] == 1'b0, "P4 x0 write suppressed on bypass bus");
    chk(int_mem[0] == 64'd0, "P4 x0 never written");
    chk(rd_data[1][1] == 64'h1000_0000_0000_0001, "P4 unrelated preg untouched");

    // ---- P5 rd_en=0 → 输出 0 -------------------------------------------
    @(negedge clk);
    wr_en = '0;
    rd_en = '0;
    rd_addr[2][0] = PREG_W'(1);
    #0.2;
    chk(rd_data[2][0] == 64'd0, "P5 disabled read returns zero");

    // ---- P6 fp 2R2W ------------------------------------------------------
    @(negedge clk);
    fp_wr_en[0]   = 1'b1;
    fp_wr_addr[0] = 8'd7;
    fp_wr_data[0] = 64'h3FF0_0000_0000_0000;
    fp_wr_en[1]   = 1'b1;
    fp_wr_addr[1] = 8'd0;      // f0 是普通寄存器，不得被掩蔽
    fp_wr_data[1] = 64'hBFF0_0000_0000_0000;
    @(negedge clk);
    fp_wr_en[0] = 1'b0;
    fp_wr_en[1] = 1'b0;
    fp_rd_en    = 2'b11;
    fp_rd_addr[0] = 8'd7;
    fp_rd_addr[1] = 8'd0;
    #0.2;
    chk(fp_rd_data[0] == 64'h3FF0_0000_0000_0000, "P6 fp read preg7");
    chk(fp_rd_data[1] == 64'hBFF0_0000_0000_0000, "P6 fp f0 not masked");

    // fp 同拍读旧值
    @(negedge clk);
    fp_wr_en[1]   = 1'b1;
    fp_wr_addr[1] = 8'd9;
    fp_wr_data[1] = 64'h4009_0000_0000_0000;
    fp_rd_addr[1] = 8'd9;
    #0.2;
    chk(fp_rd_data[1] == 64'h0F00_0000_0000_0000 + 64'd9, "P6 fp read-old same cycle");
    @(posedge clk);
    @(negedge clk);
    fp_rd_addr[1] = 8'd9;
    #0.2;
    chk(fp_rd_data[1] == 64'h4009_0000_0000_0000, "P6 fp write visible after edge");
    chk(fp_bypass_valid[1] == 1'b1, "P6 fp bypass valid");
    chk(fp_bypass_preg[1] == 8'd9, "P6 fp bypass preg");

    // ---- P7 8W/14R 随机压力 ---------------------------------------------
    for (int it = 0; it < 30; it++) begin
      @(negedge clk);
      wr_en = '0;
      for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
        wr_vals[w]  = rnd();
        wr_addrs[w] = PREG_W'(rnd() % (INT_DEPTH - 1) + 1);  // 1..287
        if (rnd()[3:0] == 4'd0) wr_addrs[w] = '0;             // 偶尔写 x0
        if (rnd()[4:0] != 5'd0) begin
          wr_en[w]   = 1'b1;
          wr_addr[w] = wr_addrs[w];
          wr_data[w] = wr_vals[w];
        end
      end

      rd_en = '1;
      for (int g = 0; g < PRF_RD_GROUPS; g++) begin
        for (int s = 0; s < 2; s++) begin
          rd_addrs[g][s] = PREG_W'(rnd() % INT_DEPTH);
          rd_addr[g][s]  = rd_addrs[g][s];
        end
      end

      // fp 也一起压：读写各口
      fp_wr_en = '0;
      for (int f = 0; f < PRF_FP_WR_PORTS; f++) begin
        if (rnd()[0]) begin
          fp_wr_en[f]   = 1'b1;
          fp_wr_addr[f] = FP_PREG_W'(rnd() % FP_DEPTH);
          fp_wr_data[f] = rnd();
        end
        fp_rd_addr[f] = FP_PREG_W'(rnd() % FP_DEPTH);
      end
      fp_rd_en = 2'b11;

      #0.2;
      for (int g = 0; g < PRF_RD_GROUPS; g++) begin
        for (int s = 0; s < 2; s++) begin
          chk(rd_data[g][s] == exp_int(rd_addrs[g][s]),
              $sformatf("P7 it=%0d g=%0d s=%0d addr=%0d got=%016h exp=%016h",
                        it, g, s, rd_addrs[g][s], rd_data[g][s],
                        exp_int(rd_addrs[g][s])));
        end
      end
      for (int f = 0; f < PRF_FP_WR_PORTS; f++) begin
        chk(fp_rd_data[f] == exp_fp(fp_rd_addr[f]),
            $sformatf("P7 fp it=%0d f=%0d addr=%0d", it, f, fp_rd_addr[f]));
      end
      // bypass 端口 == 有效写总线
      for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
        chk(bypass_valid[w] == (wr_en[w] && (wr_addr[w] != '0)),
            $sformatf("P7 bypass valid w=%0d", w));
        if (wr_en[w] && (wr_addr[w] != '0)) begin
          chk(bypass_preg[w] == wr_addr[w],
              $sformatf("P7 bypass preg w=%0d", w));
          chk(bypass_data[w] == wr_data[w],
              $sformatf("P7 bypass data w=%0d", w));
        end
      end
    end

    // ---- P8 写满一行后再读回（写口/读口编号直通）------------------------
    @(negedge clk);
    wr_en = '0;
    fp_wr_en = '0;
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      set_wr(w, PREG_W'(w + 280), 64'h5555_0000_0000_0000 + 64'(w));
    end
    @(negedge clk);
    wr_en = '0;
    rd_en = '1;
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      rd_addr[g][0] = PREG_W'(280 + (2*g) % PRF_INT_WR_PORTS);
      rd_addr[g][1] = PREG_W'(280 + (2*g + 1) % PRF_INT_WR_PORTS);
    end
    #0.2;
    for (int g = 0; g < PRF_RD_GROUPS; g++) begin
      for (int s = 0; s < 2; s++) begin
        automatic int idx = (2*g + s) % PRF_INT_WR_PORTS;
        chk(rd_data[g][s] == 64'h5555_0000_0000_0000 + 64'(idx),
            $sformatf("P8 wrap-around read preg %0d", 280 + idx));
      end
    end

    $display("TB prf: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_prf");
    else             $display("FAILED tb_prf");
    $finish;
  end

endmodule
