// tb_crcu8.sv — 自研 `th.crcu8` 的 ALU 语义单元 TB（t/crcu8，isa.md §2.18）
//
// DUT = openpif_alu（ALU_CRCU8），参考模型 = 独立的「表生成 + 查表」：
//   T[x] = 8 步反射 CRC-16（poly 0xA001）
//   rd   = (rs1 >> 8) ^ T[(rs1 ^ rs2) & 0xff]
// 覆盖
//   - 全部 256 个表值（rs1=0、rs2=x）；
//   - 全部 2^16 CRC 值 × 采样字节 {0x00,0x01,0x7f,0x80,0x55,0xaa,0xfe,0xff}；
//   - 边界：crc=0xFFFF/0x0000、byte=0x00/0xFF；
//   - 上位透传陷阱：rs1[63:16] 必须原样进入 rd[55:8]（不是 16 位截断/符号扩展）。
//
// 判据：TB crcu8: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_crcu8;
  import openpif_params_pkg::*;
  import openpif_exec_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chke(input logic [63:0] got, input logic [63:0] exp,
                      input string nm);
    checks++;
    if (got !== exp) begin
      errors++;
      if (errors < 50)
        $display("FAIL %s: got %016h exp %016h", nm, got, exp);
    end
  endtask

  alu_op_e         op_i;
  logic [63:0]     a_i, b_i;
  logic [63:0]     result_o;
  logic [VA_W-1:0] pc_i;

  openpif_alu dut (
      .op_i     (op_i),
      .a_i      (a_i),
      .b_i      (b_i),
      .pc_i     (pc_i),
      .result_o (result_o)
  );

  // ---- 独立参考模型 ------------------------------------------------------
  function automatic logic [15:0] f_tab(input logic [7:0] x);
    logic [15:0] l;
    l = {8'd0, x};
    for (int i = 0; i < 8; i++)
      l = l[0] ? ((l >> 1) ^ 16'hA001) : (l >> 1);
    return l;
  endfunction

  function automatic logic [63:0] f_crcu8(input logic [63:0] crc,
                                          input logic [63:0] data);
    return (crc >> 8) ^ {48'd0, f_tab(crc[7:0] ^ data[7:0])};
  endfunction

  task automatic run_one(input logic [63:0] crc, input logic [63:0] data,
                         input string nm);
    a_i = crc;
    b_i = data;
    #1;
    chke(result_o, f_crcu8(crc, data), nm);
  endtask

  initial begin
    op_i = ALU_CRCU8;
    pc_i = '0;
    a_i  = '0;
    b_i  = '0;

    // 1) 全部 256 个表值：crc=0、data=x ⇒ rd = T[x]。
    for (int x = 0; x < 256; x++)
      run_one(64'd0, 64'(x), $sformatf("T[%0d]", x));

    // 2) 全部 2^16 CRC 值 × 采样字节。
    begin
      logic [7:0] bset [8];
      bset[0] = 8'h00; bset[1] = 8'h01; bset[2] = 8'h7f; bset[3] = 8'h80;
      bset[4] = 8'h55; bset[5] = 8'haa; bset[6] = 8'hfe; bset[7] = 8'hff;
      for (int c = 0; c < 65536; c++) begin
        for (int k = 0; k < 8; k++) begin
          // 只做比较，不逐条打印名字（失败时由 chke 打 got/exp）。
          a_i = 64'(c);
          b_i = {56'd0, bset[k]};
          #1;
          chke(result_o, f_crcu8(64'(c), {56'd0, bset[k]}), "exhaustive");
        end
      end
    end

    // 3) 边界组合。
    run_one(64'h0000, 64'h00, "crc=0,byte=0");
    run_one(64'h0000, 64'hff, "crc=0,byte=ff");
    run_one(64'hffff, 64'h00, "crc=ffff,byte=0");
    run_one(64'hffff, 64'hff, "crc=ffff,byte=ff");

    // 4) 上位透传：rs1[63:16] 原样进入 rd[55:8]（零/符号扩展陷阱）。
    run_one(64'hdead_beef_1234_5678, 64'h0000_0000_0000_00a5, "high-half pass-through");
    run_one(64'hffff_ffff_ffff_ffff, 64'h0000_0000_0000_0000, "all-ones crc");
    run_one(64'h8000_0000_0000_0001, 64'h0000_0000_0000_00ff, "bit63 crc");

    $display("TB crcu8: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("RESULT: PASS");
    $finish;
  end
endmodule
