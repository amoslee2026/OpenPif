// tb_l1d_ecc.sv — openpif_l1d_ecc 单元 TB（SEC-DED 32/7 编解码等价性）
//
// 覆盖（CHUNKS=2，两路独立向量，验证码字互不影响）：
//   1) 无错往返（编码 + 解码）；
//   2) 全部单 bit 翻转（32 数据位 + 7 校验位，含整体奇偶位 = syndrome 0 + 整体校验错）；
//   3) 全部双 bit 翻转（39 bit 两两组合）；
//   4) ≥100k 随机数据/翻转向量（0..3 bit 翻转，含 SEC 误纠情形）。
// 判据：与 TB 内独立比对模型（按 Hamming 位置逐位展开，非 RTL 的常量掩码形态）
//       逐位一致：纠正后数据、corr（单 bit 已纠正）、uncorr（双 bit）全部相同。
`timescale 1ns/1ps

module tb_l1d_ecc;

  localparam int CHUNKS = 2;

  logic [CHUNKS-1:0][31:0] enc_data_i;
  logic [CHUNKS-1:0][6:0]  enc_chk_o;
  logic [CHUNKS-1:0][31:0] dec_data_i;
  logic [CHUNKS-1:0][6:0]  dec_chk_i;
  logic [CHUNKS-1:0][31:0] dec_data_o;
  logic [CHUNKS-1:0]       dec_corr_o;
  logic [CHUNKS-1:0]       dec_uncorr_o;

  int    pass = 0;
  int    fail = 0;
  int    iter = 0;
  string ctx  = "";

  openpif_l1d_ecc #(.CHUNKS(CHUNKS)) u_dut (
      .enc_data_i   (enc_data_i),
      .enc_chk_o    (enc_chk_o),
      .dec_data_i   (dec_data_i),
      .dec_chk_i    (dec_chk_i),
      .dec_data_o   (dec_data_o),
      .dec_corr_o   (dec_corr_o),
      .dec_uncorr_o (dec_uncorr_o)
  );

  // =========================================================================
  // 独立比对模型：按码字位置逐位展开（与 RTL 的常量掩码形态不同源）。
  // =========================================================================
  function automatic int ref_pos(input int i);
    int cnt;
    cnt = 0;
    for (int p = 3; p < 200; p++) begin
      if ((p & (p - 1)) != 0) begin  // 跳过 2 的幂（Hamming 校验位）
        if (cnt == i) return p;
        cnt++;
      end
    end
    return 0;
  endfunction

  // 返回 {overall_parity, chk[5:0]}
  function automatic logic [6:0] ref_enc(input logic [31:0] d);
    logic [5:0] c;
    logic       par;
    c   = '0;
    par = 1'b0;
    for (int i = 0; i < 32; i++) begin
      int pos;
      pos = ref_pos(i);
      par = par ^ d[i];
      for (int j = 0; j < 6; j++) begin
        if (pos[j]) c[j] = c[j] ^ d[i];
      end
    end
    for (int j = 0; j < 6; j++) par = par ^ c[j];
    return {par, c};
  endfunction

  function automatic logic [31:0] ref_dec(input logic [31:0] d,
                                          input logic [6:0]  chk,
                                          output logic       corr,
                                          output logic       uncorr);
    logic [5:0]  s;
    logic        par;
    logic [31:0] dout;
    s    = '0;
    par  = 1'b0;
    dout = d;
    for (int i = 0; i < 32; i++) begin
      int pos;
      pos = ref_pos(i);
      par = par ^ d[i];
      for (int j = 0; j < 6; j++) begin
        if (pos[j]) s[j] = s[j] ^ d[i];
      end
    end
    for (int j = 0; j < 6; j++) s[j] = s[j] ^ chk[j];
    par = par ^ (^chk);

    corr   = 1'b0;
    uncorr = 1'b0;
    if (s == 6'd0) begin
      corr = par;
    end else if (!par) begin
      uncorr = 1'b1;
    end else begin
      corr = 1'b1;
      for (int i = 0; i < 32; i++) begin
        if (ref_pos(i) == int'(s)) dout[i] = ~d[i];
      end
    end
    return dout;
  endfunction

  // =========================================================================
  // 比较辅助：两路 chunk 用不同数据/翻转组合
  // =========================================================================
  task automatic chk(input bit cond);
    if (cond) begin
      pass++;
    end else begin
      fail++;
      if (fail <= 20) $display("FAIL: %s (iter %0d)", ctx, iter);
    end
  endtask

  // fa/fb/fc：翻转的码字位号（0..31 数据位，32..38 校验位；<0 表示无翻转）
  task automatic tcase(input logic [31:0] d0, input logic [31:0] d1,
                       input int fa0 = -1, input int fb0 = -1, input int fc0 = -1,
                       input int fa1 = -1, input int fb1 = -1, input int fc1 = -1);
    logic [31:0] dd0, dd1;
    logic [6:0]  cc0, cc1, ce0, ce1;
    logic [31:0] g0, g1;
    logic        g0c, g0u, g1c, g1u;
    enc_data_i[0] = d0;
    enc_data_i[1] = d1;
    #1;
    ce0 = ref_enc(d0);
    ce1 = ref_enc(d1);
    chk(enc_chk_o[0] == ce0 && enc_chk_o[1] == ce1);

    dd0 = d0; cc0 = ce0;
    dd1 = d1; cc1 = ce1;
    if (fa0 >= 0) begin
      if (fa0 < 32) dd0[fa0] = ~dd0[fa0]; else cc0[fa0-32] = ~cc0[fa0-32];
    end
    if (fb0 >= 0) begin
      if (fb0 < 32) dd0[fb0] = ~dd0[fb0]; else cc0[fb0-32] = ~cc0[fb0-32];
    end
    if (fc0 >= 0) begin
      if (fc0 < 32) dd0[fc0] = ~dd0[fc0]; else cc0[fc0-32] = ~cc0[fc0-32];
    end
    if (fa1 >= 0) begin
      if (fa1 < 32) dd1[fa1] = ~dd1[fa1]; else cc1[fa1-32] = ~cc1[fa1-32];
    end
    if (fb1 >= 0) begin
      if (fb1 < 32) dd1[fb1] = ~dd1[fb1]; else cc1[fb1-32] = ~cc1[fb1-32];
    end
    if (fc1 >= 0) begin
      if (fc1 < 32) dd1[fc1] = ~dd1[fc1]; else cc1[fc1-32] = ~cc1[fc1-32];
    end
    dec_data_i[0] = dd0;
    dec_chk_i[0]  = cc0;
    dec_data_i[1] = dd1;
    dec_chk_i[1]  = cc1;
    #1;
    g0 = ref_dec(dd0, cc0, g0c, g0u);
    g1 = ref_dec(dd1, cc1, g1c, g1u);
    chk(dec_data_o[0] == g0 && dec_corr_o[0] == g0c && dec_uncorr_o[0] == g0u);
    chk(dec_data_o[1] == g1 && dec_corr_o[1] == g1c && dec_uncorr_o[1] == g1u);
  endtask

  // =========================================================================
  // 测试主体
  // =========================================================================
  logic [31:0] pat [8];
  logic [31:0] d0, d1;
  int          nbit, fa, fb, fc, fb1, fc1;

  initial begin
    pat[0] = 32'h0000_0000; pat[1] = 32'hffff_ffff; pat[2] = 32'h1234_5678; pat[3] = 32'ha5a5_a5a5;
    pat[4] = 32'h5555_5555; pat[5] = 32'h8000_0001; pat[6] = 32'h7fff_fffe; pat[7] = 32'hdead_beef;

    // ---- 1. 无错往返 ----------------------------------------------------
    ctx = "clean";
    for (int i = 0; i < 8; i++) begin
      iter = i;
      tcase(pat[i], ~pat[i]);
    end

    // ---- 2. 全部单 bit 翻转（数据位 + 校验位）--------------------------
    ctx = "single";
    for (int b = 0; b < 32 + 7; b++) begin
      iter = b;
      tcase(32'h1234_5678, 32'hdead_beef, b, -1, -1, (b + 13) % 39, -1, -1);
    end

    // ---- 3. syndrome == 0 且整体校验错（只有整体奇偶位 chk[6] 翻转）----
    ctx = "parity-only";
    for (int i = 0; i < 8; i++) begin
      iter = i;
      tcase(pat[i], ~pat[i], 32 + 6, -1, -1, 32 + 6, -1, -1);
    end

    // ---- 4. 全部双 bit 翻转 --------------------------------------------
    ctx = "double";
    for (int a = 0; a < 32 + 7; a++) begin
      for (int b = a + 1; b < 32 + 7; b++) begin
        iter = a * 64 + b;
        tcase(32'h00ff_00ff, 32'h0000_ffff, a, b);
      end
    end

    // ---- 5. 随机数据 / 翻转（≥100k 组，0..3 bit）-----------------------
    ctx = "random";
    for (int i = 0; i < 120000; i++) begin
      d0   = $urandom;
      d1   = {$urandom()};
      nbit = int'($urandom % 4);
      iter = i;
      fa = (nbit > 0) ? int'($urandom % 39) : -1;
      fb = (nbit > 1) ? int'($urandom % 39) : -1;
      fc = (nbit > 2) ? int'($urandom % 39) : -1;
      fb1 = int'($urandom % 40) - 1;   // -1..38：另一路独立的 0..2 bit 组合
      fc1 = int'($urandom % 40) - 1;
      tcase(d0, d1, fa, fb, fc, fb1, fc1, -1);
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
