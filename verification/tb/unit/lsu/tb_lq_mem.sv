// tb_lq_mem.sv — LQ 项阵列（openpif_sram_lq）真实同步宏模型的时序回归
//
// 判据（全部按"沿采样、次拍出数"的宏时序）：
//   T1 写后读：T 拍写、T 拍同址读 ⇒ T+1 读到**写前值**（WR_BYPASS=0）；
//   T2 写后次拍读：T+1 拍同址读 ⇒ T+2 读到新值；
//   T3 连续两拍写后读：T 拍写 A、T+1 拍写 B，T+1 读到 A、T+2 读到 B；
//   T4 读使能无效（rd_en=0）拍输出保持（真实宏 CEN 无效时 Q hold）；
//   T5 两写口同址同拍：写口 1 胜（模型不变量；LQ 不依赖）；
//   T6 存储后门：`mem[]`（(* public_flat_rd *)）与写入值逐项一致。
//
// 覆盖设计约束（memory.md §3 的 I-1/I-2）：读口是 1 拍同步读、无写旁路；
// 消费方（openpif_lq）必须把选择/细节流水与这级寄存对齐。
`timescale 1ns/1ps
module tb_lq_mem;

  localparam int DW = 167;

  logic          clk = 1'b0;
  logic [1:0]    rd_en;
  logic [1:0][6:0] rd_addr;
  logic [1:0][DW-1:0] rd_data;
  logic [1:0]    wr_en;
  logic [1:0][6:0] wr_addr;
  logic [1:0][DW-1:0] wr_data;

  always #1 clk = ~clk;

  openpif_sram_lq dut (
      .clk_i (clk), .rd_en_i (rd_en), .rd_addr_i (rd_addr), .rd_data_o (rd_data),
      .wr_en_i (wr_en), .wr_addr_i (wr_addr), .wr_data_i (wr_data));

  int checks = 0, errors = 0;
  task automatic chk(input logic cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  function automatic logic [DW-1:0] pat(input logic [7:0] tag);
    logic [DW-1:0] v;
    v = '0;
    for (int i = 0; i < DW; i = i + 8) v[i +: 8] = tag + 8'(i / 8);
    return v;
  endfunction

  // 一拍：在 negedge 驱动，`#0.1` 后采样（此时看到的是上一沿寄存的数据）。
  task automatic idle_ports();
    rd_en = '0; rd_addr = '0; wr_en = '0; wr_addr = '0; wr_data = '0;
  endtask

  task automatic wr1(input int p, input logic [6:0] a, input logic [DW-1:0] d);
    wr_en[p] = 1'b1; wr_addr[p] = a; wr_data[p] = d;
  endtask

  task automatic rd1(input int p, input logic [6:0] a);
    rd_en[p] = 1'b1; rd_addr[p] = a;
  endtask

  localparam logic [DW-1:0] A = pat(8'h11);
  localparam logic [DW-1:0] B = pat(8'h22);
  localparam logic [DW-1:0] OLD = pat(8'h33);
  localparam logic [DW-1:0] NEW = pat(8'h44);
  localparam logic [DW-1:0] D = pat(8'h55);
  localparam logic [DW-1:0] E = pat(8'h66);
  localparam logic [DW-1:0] F = pat(8'h77);
  localparam logic [DW-1:0] P0 = pat(8'h88);
  localparam logic [DW-1:0] P1 = pat(8'h99);

  initial begin
    idle_ports();
    repeat (2) @(negedge clk);

    // ---- C0：同拍写 5=A、6=B；并在同拍读 5（写后读 ⇒ 不是 A） ----------
    @(negedge clk);
    idle_ports();
    wr1(0, 7'd5, A);
    wr1(1, 7'd6, B);
    rd1(0, 7'd5);
    #0.1;

    // ---- C1：读 5 的沿采样已包含 C0 的写? 不：C0 同拍读拿到写前值 ----
    @(negedge clk);
    #0.1;
    chk(rd_data[0] !== A, "T1 same-cycle write+read returns the pre-write value");
    idle_ports();
    rd1(0, 7'd5);               // C1 取样 → C2 得 A
    rd1(1, 7'd6);               // C1 取样 → C2 得 B
    wr1(0, 7'd7, OLD);          // 为 C4 的同拍写+读准备旧值
    #0.1;

    // ---- C2：下一拍读到 C0 的写（= 写后次拍读） ------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === A, "T2 read addressed one cycle after the write sees A");
    chk(rd_data[1] === B, "T2 second read port sees B");
    idle_ports();
    rd1(1, 7'd7);               // C2 取样 → C3 得 OLD
    #0.1;

    // ---- C3：读出 C1 写下的 OLD ---------------------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[1] === OLD, "T2 write at C1 is visible at C3");
    idle_ports();
    // C4：同拍写 7=NEW + 读 7 ⇒ C5 仍是旧值
    rd1(1, 7'd7);
    wr1(0, 7'd7, NEW);
    #0.1;

    // ---- C5：WR_BYPASS=0，同拍写后读返回旧值 ---------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[1] === OLD, "T1 same-address write+read (C4) still returns OLD");
    idle_ports();
    rd1(1, 7'd7);               // C5 取样 → C6 得 NEW
    #0.1;

    // ---- C6：写后**次拍**读拿到新值；同时发起两写、两读 -----------------
    @(negedge clk);
    #0.1;
    chk(rd_data[1] === NEW, "T2 read after the write cycle sees NEW");
    idle_ports();
    wr1(0, 7'd8, D);
    wr1(1, 7'd9, E);
    rd1(0, 7'd8);               // C6 同拍读 8 → C7 得写前值
    rd1(1, 7'd9);               // C6 同拍读 9 → C7 得写前值
    #0.1;

    // ---- C7：连续两拍写（C6 写 8=D，C7 写 8=F），同拍读不旁路第 2 拍写 --
    @(negedge clk);
    #0.1;
    chk(rd_data[0] !== D, "T3 read in the write cycle does not bypass D");
    chk(rd_data[1] !== E, "T3 read in the write cycle does not bypass E");
    idle_ports();
    wr1(0, 7'd8, F);            // 连续第二拍写同一地址
    rd1(0, 7'd8);               // C7 取样 → C8 得 D（C6 的写；F 同拍不可见）
    rd1(1, 7'd9);               // C7 取样 → C8 得 E
    #0.1;

    // ---- C8：连续两拍写后读：先看到第 1 拍写（D），再看到第 2 拍写（F） --
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === D, "T3 back-to-back write: first-cycle value D visible at +1");
    chk(rd_data[1] === E, "T3 back-to-back write: E from the prior cycle");
    idle_ports();
    rd1(0, 7'd8);               // C8 取样 → C9 得 F（C7 的写）
    rd1(1, 7'd9);               // C8 取样 → C9 得 E
    #0.1;

    // ---- C9：第 2 拍写（F）在下一拍可见；同时开始两写口同址测试 --------
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === F, "T3 back-to-back write: newest value F visible at +2");
    chk(rd_data[1] === E, "T3 back-to-back write: E stable");
    // 存储后门（I-8 断言用的 (* public_flat_rd *) 视图）
    chk(dut.mem[5] === A && dut.mem[6] === B && dut.mem[7] === NEW,
        "T6 backdoor mem[] matches written payloads");
    chk(dut.mem[8] === F && dut.mem[9] === E, "T6 backdoor mem[] tracks back-to-back writes");
    idle_ports();
    // 两写口同址（写口 1 胜）
    wr1(0, 7'd10, P0);
    wr1(1, 7'd10, P1);
    rd1(0, 7'd10);
    #0.1;

    // ---- C10：同址双写的仲裁结果 --------------------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[0] !== P1, "T5 same-cycle read does not see the same-cycle write");
    idle_ports();
    rd1(0, 7'd10);              // C10 取样 → C11 得 P1
    #0.1;

    // ---- C11：写口 1 胜（P1） -----------------------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === P1, "T5 same-address two-write: port 1 wins");
    idle_ports();               // C12：rd_en=0
    #0.1;

    // ---- C12/C13：rd_en=0 时 Q 保持 -----------------------------------
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === P1, "T4 rd_en=0 holds Q (cycle 1)");
    idle_ports();
    #0.1;
    @(negedge clk);
    #0.1;
    chk(rd_data[0] === P1, "T4 rd_en=0 holds Q (cycle 2)");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #20000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
