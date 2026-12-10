// tb_agu.sv — openpif_lsu_agu 定向单元 TB
//
// 覆盖：地址加法（正/负立即数）、尺寸译码、窗口内偏移、16 B 字节使能（低/高拍）、
//       跨 16 B 窗口拆分、跨 4 KB 判定、AMO/LR/SC 自然对齐、双 lane 独立。
`timescale 1ns/1ps

module tb_agu;
  import openpif_params_pkg::*;

  logic clk = 1'b0;   // AGU 纯组合，TB 仍保留时钟以便统一波形
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  logic [1:0][VA_W-1:0] base = '0;
  logic [1:0][63:0]     imm = '0;
  logic [1:0][1:0]      size = '0;
  logic [1:0]           amo = '0;
  logic [1:0]           fp = '0;
  logic                 mm = 1'b1;   // MX.MM：1 = 允许普通整数非对齐（默认），0 = 必须 trap
  // XTheadMemIdx：索引寻址（idx_en 时 va = base + (idx << imm2)）
  logic [1:0][63:0]     idx = '0;
  logic [1:0][1:0]      idx_sh = '0;
  logic [1:0]           idx_en = '0;
  logic [1:0][VA_W-1:0] va;
  logic [1:0][3:0]      off, nbytes;
  logic [1:0][15:0]     be_lo, be_hi;
  logic [1:0]           xwin, x4k, misalign;

  openpif_lsu_agu dut (
      .base_i      (base),
      .imm_i       (imm),
      .idx_i       (idx),
      .idx_sh_i    (idx_sh),
      .idx_en_i    (idx_en),
      .size_i      (size),
      .amo_i       (amo),
      .fp_i        (fp),
      .mm_i        (mm),
      .va_o        (va),
      .off_o       (off),
      .nbytes_o    (nbytes),
      .be_lo_o     (be_lo),
      .be_hi_o     (be_hi),
      .cross_win_o (xwin),
      .cross4k_o   (x4k),
      .misalign_o  (misalign)
  );

  // 单 lane 设置（lane0 用于所有定向用例，lane1 单独验证独立性）
  task automatic set0(input logic [VA_W-1:0] b, input logic [63:0] i,
                      input logic [1:0] s, input logic a, input logic f = 1'b0);
    base[0] = b;
    imm[0]  = i;
    size[0] = s;
    amo[0]  = a;
    fp[0]   = f;
  endtask

  task automatic set1(input logic [VA_W-1:0] b, input logic [63:0] i,
                      input logic [1:0] s, input logic a, input logic f = 1'b0);
    base[1] = b;
    imm[1]  = i;
    size[1] = s;
    amo[1]  = a;
    fp[1]   = f;
  endtask

  initial begin
    // ---- 基本加法/尺寸/掩码 ------------------------------------------------
    set0(VA_W'(39'h1000), 64'd8, 2'd2, 1'b0);   // W @0x1008
    set1(0, 0, 0, 0);
    #1;
    check(va[0] == VA_W'(39'h1008), "va = base + imm");
    check(off[0] == 4'h8, "off = va[3:0]");
    check(nbytes[0] == 4'd4, "W -> 4 bytes");
    check(be_lo[0] == 16'h0F00, "W byte mask at off 8");
    check(be_hi[0] == 16'h0000, "no high window bytes");
    check(xwin[0] == 1'b0, "no window split");
    check(x4k[0] == 1'b0, "no 4K crossing");

    // ---- 尺寸编码 ---------------------------------------------------------
    set0(VA_W'(39'h2000), 64'd0, 2'd0, 1'b0);
    #1;
    check(nbytes[0] == 4'd1 && be_lo[0] == 16'h0001, "B -> 1 byte at off 0");
    set0(VA_W'(39'h2000), 64'd3, 2'd1, 1'b0);
    #1;
    check(nbytes[0] == 4'd2 && be_lo[0] == 16'h0018, "H -> 2 bytes at off 3");
    set0(VA_W'(39'h2000), 64'd0, 2'd3, 1'b0);
    #1;
    check(nbytes[0] == 4'd8 && be_lo[0] == 16'h00FF, "D -> 8 bytes");

    // ---- 跨 16 B 窗口：低/高字节使能 -------------------------------------
    set0(VA_W'(39'h2FEE), 64'd0, 2'd3, 1'b0);   // 8B @off 0xE（不跨 4 KB）
    #1;
    check(off[0] == 4'hE, "off 0xE");
    check(nbytes[0] == 4'd8, "8B");
    check(be_lo[0] == 16'hC000, "low window: bytes 14,15");
    check(be_hi[0] == 16'h003F, "high window: bytes 0..5");
    check(xwin[0] == 1'b1, "window split flagged");
    check(x4k[0] == 1'b0, "not 4K crossing (0x2FEE+7 < 0x3000)");

    // ---- 单字节在窗口末尾不分窗 -------------------------------------------
    set0(VA_W'(39'h2FFF), 64'd0, 2'd0, 1'b0);
    #1;
    check(be_lo[0] == 16'h8000 && be_hi[0] == 16'h0000 && xwin[0] == 1'b0,
          "byte at off 15 stays in one window");

    // ---- 跨 4 KB 判定 -----------------------------------------------------
    set0(VA_W'(39'h0FFC), 64'd0, 2'd3, 1'b0);   // 8B @0xFFC -> 0x1003
    #1;
    check(x4k[0] == 1'b1, "D @0xFFC crosses 4K");
    check(xwin[0] == 1'b1, "and crosses 16B window");
    set0(VA_W'(39'h0FFF), 64'd1, 2'd1, 1'b0);   // H @0x1000
    #1;
    check(va[0] == VA_W'(39'h1000) && x4k[0] == 1'b0, "H ending at 0x1001 stays");
    set0(VA_W'(39'h0FFF), 64'd0, 2'd0, 1'b0);   // B @0xFFF
    #1;
    check(x4k[0] == 1'b0 && be_lo[0] == 16'h8000, "last byte of page ok");

    // ---- 负立即数 ---------------------------------------------------------
    set0(VA_W'(39'h2000), -64'sd4, 2'd2, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h1FFC), "negative imm base-4");

    // ---- AMO 自然对齐 -----------------------------------------------------
    set0(VA_W'(39'h1002), 64'd0, 2'd2, 1'b1);   // AMO.W @+2
    #1;
    check(misalign[0] == 1'b1, "AMO.W misaligned");
    set0(VA_W'(39'h1004), 64'd0, 2'd2, 1'b1);
    #1;
    check(misalign[0] == 1'b0, "AMO.W aligned");
    set0(VA_W'(39'h1004), 64'd0, 2'd2, 1'b0);   // MM=1：普通 load 允许非对齐
    #1;
    check(misalign[0] == 1'b0, "MM=1: plain load not alignment-checked");
    // MX.MM=0：普通整数非对齐必须 trap（spec/ip/csr.md:157「MM = 非对齐访问使能」）
    mm = 1'b0;
    set0(VA_W'(39'h1002), 64'd0, 2'd2, 1'b0);   // lw @+2
    #1;
    check(misalign[0] == 1'b1, "MM=0: plain word load misaligned traps");
    set0(VA_W'(39'h1001), 64'd0, 2'd0, 1'b0);   // lb @+1（1 B 恒对齐）
    #1;
    check(misalign[0] == 1'b0, "MM=0: byte access is always aligned");
    set0(VA_W'(39'h1004), 64'd0, 2'd2, 1'b0);   // lw @+4（自然对齐）
    #1;
    check(misalign[0] == 1'b0, "MM=0: aligned word access unaffected");
    set0(VA_W'(39'h1006), 64'd0, 2'd3, 1'b0);   // ld @+6
    #1;
    check(misalign[0] == 1'b1, "MM=0: plain dword load misaligned traps");
    mm = 1'b1;
    set0(VA_W'(39'h1006), 64'd0, 2'd3, 1'b0);
    #1;
    check(misalign[0] == 1'b0, "MM=1: same dword load allowed again");
    set0(VA_W'(39'h1004), 64'd0, 2'd3, 1'b1);   // AMO.D @+4
    #1;
    check(misalign[0] == 1'b1, "AMO.D misaligned at 4");

    // ---- FP 8 B 自然对齐（fld/fsd）---------------------------------------
    set0(VA_W'(39'h1004), 64'd0, 2'd3, 1'b0, 1'b1);   // fld @+4
    #1;
    check(misalign[0] == 1'b1, "fld misaligned at +4");
    set0(VA_W'(39'h1008), 64'd0, 2'd3, 1'b0, 1'b1);
    #1;
    check(misalign[0] == 1'b0, "fld aligned at +8");
    set0(VA_W'(39'h1000), 64'd4, 2'd3, 1'b0, 1'b1);
    #1;
    check(misalign[0] == 1'b1, "fsd misaligned at +4");
    set0(VA_W'(39'h1002), 64'd0, 2'd2, 1'b0, 1'b1);   // flw @+2：4 B 走整数口径
    #1;
    check(misalign[0] == 1'b0, "flw not alignment-checked (integer path)");
    set0(VA_W'(39'h2FE8), 64'd0, 2'd3, 1'b0, 1'b1);   // fld @off 0x8（8 B 对齐）
    #1;
    check(xwin[0] == 1'b0, "aligned fld never splits a 16 B window");

    // ---- 双 lane 独立 -----------------------------------------------------
    set0(VA_W'(39'h3000), 64'd16, 2'd0, 1'b0);
    set1(VA_W'(39'h400F), 64'd1, 2'd1, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h3010) && nbytes[0] == 4'd1, "lane0 independent");
    check(va[1] == VA_W'(39'h4010) && nbytes[1] == 4'd2, "lane1 independent");
    check(be_lo[1] == 16'h0003 && be_hi[1] == 16'h0000 && xwin[1] == 1'b0,
          "lane1 masks independent");

    // ---- XTheadMemIdx 索引寻址：va = base + (idx << imm2) ------------------
    // m3_xt 的 7 条 load 的口径（isa.md §2.9）：base=x28/rs1、idx=x29/rs2、
    // imm2 ∈ {0,1,2,3}；索引走 39 bit VA 截断后移位，再与 base 相加。
    // imm 在这里故意填非 0（真实 uop 是 {1'b1,61'd0,imm2}）：idx_en=1 时必须被忽略。
    idx_en[0] = 1'b1; idx[0] = 64'd1; idx_sh[0] = 2'd0;
    set0(VA_W'(39'h8000_8000), 64'hDEAD_BEEF_0000_0005, 2'd0, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_8001), "idx: byte, imm2=0, imm ignored");
    check(nbytes[0] == 4'd1 && be_lo[0] == 16'h0002, "idx: byte mask at off 1");
    idx[0] = 64'd1; idx_sh[0] = 2'd1;
    set0(VA_W'(39'h8000_8000), 64'd0, 2'd1, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_8002), "idx: half, imm2=1");
    idx[0] = 64'd1; idx_sh[0] = 2'd2;
    set0(VA_W'(39'h8000_8000), 64'd0, 2'd2, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_8004), "idx: word, imm2=2");
    idx[0] = 64'd1; idx_sh[0] = 2'd3;
    set0(VA_W'(39'h8000_8000), 64'd0, 2'd3, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_8008), "idx: dword, imm2=3");
    // 索引为 0（m3_xt 的 `rs2=x0` 形态）与 imm2 无关
    idx[0] = 64'd0; idx_sh[0] = 2'd3;
    set0(VA_W'(39'h8000_8000), 64'd0, 2'd0, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_8000), "idx: zero index = base");
    // 索引取完整 64 bit 的低 VA_W 位（LR* 口径；UR 的 zext.w 是后续批次）
    idx[0] = 64'hFFFF_FFFF_FFFF_FFF0; idx_sh[0] = 2'd0;
    set0(VA_W'(39'h8000_8000), 64'd0, 2'd0, 1'b0);
    #1;
    check(va[0] == VA_W'(39'h8000_7FF0), "idx: 64-bit index truncated to VA_W");
    // 索引寻址同样参与跨页/非对齐判定（地址口径必须一致）
    idx[0] = 64'd0; idx_sh[0] = 2'd0;
    set1(VA_W'(39'hFFFF_FFF8), 64'd0, 2'd3, 1'b0);
    idx_en[1] = 1'b1; idx[1] = 64'd4; idx_sh[1] = 2'd0;
    mm = 1'b0;
    #1;
    check(x4k[1] == 1'b1, "idx: cross-4K detected on indexed address");
    check(misalign[1] == 1'b1, "idx: MM=0 misalign detected on indexed address");
    mm = 1'b1; idx_en[1] = 1'b0; idx[1] = 64'd0;

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

endmodule
