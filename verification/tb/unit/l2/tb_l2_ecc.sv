// tb_l2_ecc.sv — openpif_l2_ecc 单元 TB（SEC-DED 编解码等价性）
//
// 覆盖（三种码字 24/7、8/5、64/8 各自全量）：
//   1) 无错往返（编码 + 解码）；
//   2) 全部单 bit 翻转（数据位 + 校验位，含整体奇偶位 = syndrome 0 + 整体校验错）；
//   3) 全部双 bit 翻转（数据+数据、数据+校验、校验+校验）；
//   4) ≥100k 随机数据/翻转向量（0..3 bit 翻转，含 SEC 误纠情形）。
// 判据：与 TB 内独立比对模型（按 Hamming 位置逐位展开，非 RTL 的掩码形态）
//       逐位一致：纠正后数据、e1（单 bit 已纠正）、e2（双 bit）全部相同。
`timescale 1ns/1ps

module tb_l2_ecc;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  logic [23:0] tag_enc, tag_dec;
  logic [6:0]  tag_chk, tag_chk_dec;
  logic [23:0] tag_dout;
  logic        tag_e1, tag_e2;
  logic [7:0]  st_enc, st_dec, st_dout;
  logic [4:0]  st_chk, st_chk_dec;
  logic        st_e1, st_e2;
  logic [63:0] dat_enc, dat_dec, dat_dout;
  logic [7:0]  dat_chk, dat_chk_dec;
  logic        dat_e1, dat_e2;

  int    pass = 0;
  int    fail = 0;
  int    iter = 0;
  string ctx  = "";

  openpif_l2_ecc u_dut (
      .tag_enc_i (tag_enc),
      .tag_chk_o (tag_chk),
      .tag_dec_i (tag_dec),
      .tag_chk_i (tag_chk_dec),
      .tag_data_o(tag_dout),
      .tag_e1_o  (tag_e1),
      .tag_e2_o  (tag_e2),
      .st_enc_i  (st_enc),
      .st_chk_o  (st_chk),
      .st_dec_i  (st_dec),
      .st_chk_i  (st_chk_dec),
      .st_data_o (st_dout),
      .st_e1_o   (st_e1),
      .st_e2_o   (st_e2),
      .dat_enc_i (dat_enc),
      .dat_chk_o (dat_chk),
      .dat_dec_i (dat_dec),
      .dat_chk_i (dat_chk_dec),
      .dat_data_o(dat_dout),
      .dat_e1_o  (dat_e1),
      .dat_e2_o  (dat_e2)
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

  // 返回 {overall_parity, chk[C-2:0]}，与 DUT 端口同布局。
  function automatic logic [7:0] ref_enc(input logic [63:0] d,
                                         input int          dw,
                                         input int          cw);
    logic [7:0] c;
    logic       par;
    c   = '0;
    par = 1'b0;
    for (int i = 0; i < dw; i++) begin
      int pos;
      pos = ref_pos(i);
      par = par ^ d[i];
      for (int j = 0; j < cw - 1; j++) begin
        if (pos[j]) c[j] = c[j] ^ d[i];
      end
    end
    for (int j = 0; j < cw - 1; j++) par = par ^ c[j];
    c[cw-1] = par;
    return c;
  endfunction

  function automatic logic [63:0] ref_dec(input logic [63:0] d,
                                          input logic [7:0]  chk,
                                          input int          dw,
                                          input int          cw,
                                          output logic       e1,
                                          output logic       e2);
    logic [7:0]  syn;
    logic        par;
    logic [63:0] dout;
    syn  = '0;
    par  = 1'b0;
    dout = d;
    for (int i = 0; i < dw; i++) begin
      int pos;
      pos = ref_pos(i);
      par = par ^ d[i];
      for (int j = 0; j < cw - 1; j++) begin
        if (pos[j]) syn[j] = syn[j] ^ d[i];
      end
    end
    for (int j = 0; j < cw - 1; j++) syn[j] = syn[j] ^ chk[j];
    for (int j = 0; j < cw; j++) par = par ^ chk[j];

    e1 = 1'b0;
    e2 = 1'b0;
    if ((syn[6:0] != 7'd0) || (par != 1'b0)) begin
      if ((syn[6:0] != 7'd0) && (par != 1'b0)) begin
        e1 = 1'b1;
        for (int i = 0; i < dw; i++) begin
          if (ref_pos(i) == int'(syn)) dout[i] = ~d[i];
        end
      end else if (par != 1'b0) begin
        e1 = 1'b1;
      end else begin
        e2 = 1'b1;
      end
    end
    return dout;
  endfunction

  // =========================================================================
  // 比较辅助
  // =========================================================================
  task automatic chk(input bit cond);
    if (cond) begin
      pass++;
    end else begin
      fail++;
      if (fail <= 20) $display("FAIL: %s (iter %0d)", ctx, iter);
    end
  endtask

  // fa/fb/fc：翻转的码字位号（0..dw-1 为数据位，dw..dw+cw-1 为校验位；<0 表示无翻转）
  task automatic tag_case(input logic [23:0] d, input int fa = -1,
                          input int fb = -1, input int fc = -1);
    logic [23:0] dd;
    logic [6:0]  cc, ce;
    logic [63:0] g;
    logic        g1, g2;
    tag_enc = d;
    #1;
    ce = ref_enc(64'(d), 24, 7);
    chk(tag_chk == ce[6:0]);
    dd = d;
    cc = ce[6:0];
    if (fa >= 0) begin
      if (fa < 24) dd[fa] = ~dd[fa];
      else         cc[fa-24] = ~cc[fa-24];
    end
    if (fb >= 0) begin
      if (fb < 24) dd[fb] = ~dd[fb];
      else         cc[fb-24] = ~cc[fb-24];
    end
    if (fc >= 0) begin
      if (fc < 24) dd[fc] = ~dd[fc];
      else         cc[fc-24] = ~cc[fc-24];
    end
    tag_dec = dd;
    tag_chk_dec = cc;
    #1;
    g = ref_dec(64'(dd), {1'b0, cc}, 24, 7, g1, g2);
    chk(tag_dout == g[23:0] && tag_e1 == g1 && tag_e2 == g2);
  endtask

  task automatic st_case(input logic [7:0] d, input int fa = -1,
                         input int fb = -1, input int fc = -1);
    logic [7:0]  dd;
    logic [4:0]  cc, ce;
    logic [63:0] g;
    logic        g1, g2;
    st_enc = d;
    #1;
    ce = ref_enc(64'(d), 8, 5);
    chk(st_chk == ce[4:0]);
    dd = d;
    cc = ce[4:0];
    if (fa >= 0) begin
      if (fa < 8) dd[fa] = ~dd[fa];
      else        cc[fa-8] = ~cc[fa-8];
    end
    if (fb >= 0) begin
      if (fb < 8) dd[fb] = ~dd[fb];
      else        cc[fb-8] = ~cc[fb-8];
    end
    if (fc >= 0) begin
      if (fc < 8) dd[fc] = ~dd[fc];
      else        cc[fc-8] = ~cc[fc-8];
    end
    st_dec = dd;
    st_chk_dec = cc;
    #1;
    g = ref_dec(64'(dd), {3'b000, cc}, 8, 5, g1, g2);
    chk(st_dout == g[7:0] && st_e1 == g1 && st_e2 == g2);
  endtask

  task automatic dat_case(input logic [63:0] d, input int fa = -1,
                          input int fb = -1, input int fc = -1);
    logic [63:0] dd;
    logic [7:0]  cc, ce;
    logic [63:0] g;
    logic        g1, g2;
    dat_enc = d;
    #1;
    ce = ref_enc(d, 64, 8);
    chk(dat_chk == ce);
    dd = d;
    cc = ce;
    if (fa >= 0) begin
      if (fa < 64) dd[fa] = ~dd[fa];
      else         cc[fa-64] = ~cc[fa-64];
    end
    if (fb >= 0) begin
      if (fb < 64) dd[fb] = ~dd[fb];
      else         cc[fb-64] = ~cc[fb-64];
    end
    if (fc >= 0) begin
      if (fc < 64) dd[fc] = ~dd[fc];
      else         cc[fc-64] = ~cc[fc-64];
    end
    dat_dec = dd;
    dat_chk_dec = cc;
    #1;
    g = ref_dec(dd, cc, 64, 8, g1, g2);
    chk(dat_dout == g && dat_e1 == g1 && dat_e2 == g2);
  endtask

  // =========================================================================
  // 测试主体
  // =========================================================================
  logic [23:0] tpat [8];
  logic [7:0]  spat [8];
  logic [63:0] dpat [8];
  int          nbit, fa, fb, fc, w;
  logic [63:0] d;

  initial begin
    tpat[0] = 24'h000000; tpat[1] = 24'hffffff; tpat[2] = 24'h123456; tpat[3] = 24'ha5a5a5;
    tpat[4] = 24'h555555; tpat[5] = 24'h800001; tpat[6] = 24'h7fffff; tpat[7] = 24'hdead00;
    spat[0] = 8'h00; spat[1] = 8'hff; spat[2] = 8'h5a; spat[3] = 8'ha5;
    spat[4] = 8'h01; spat[5] = 8'h80; spat[6] = 8'h3c; spat[7] = 8'hc3;
    dpat[0] = 64'h0; dpat[1] = 64'hffff_ffff_ffff_ffff;
    dpat[2] = 64'h0123_4567_89ab_cdef; dpat[3] = 64'hdead_beef_0bad_f00d;
    dpat[4] = 64'h5555_aaaa_5555_aaaa; dpat[5] = 64'haaaa_5555_aaaa_5555;
    dpat[6] = 64'h8000_0000_0000_0001; dpat[7] = 64'h7fff_ffff_ffff_fffe;

    // ---- 1. 无错往返（编码 + 解码）--------------------------------------
    ctx = "clean";
    for (int i = 0; i < 8; i++) begin
      iter = i;
      tag_case(tpat[i]);
      st_case(spat[i]);
      dat_case(dpat[i]);
    end

    // ---- 2. 全部单 bit 翻转（数据位 + 校验位，含整体奇偶位）------------
    ctx = "single tag";
    for (int b = 0; b < 24 + 7; b++) begin
      iter = b;
      tag_case(24'h123456, b);
    end
    ctx = "single state";
    for (int b = 0; b < 8 + 5; b++) begin
      iter = b;
      st_case(8'h5a, b);
    end
    ctx = "single data64";
    for (int b = 0; b < 64 + 8; b++) begin
      iter = b;
      dat_case(64'h0123_4567_89ab_cdef, b);
    end

    // ---- 3. syndrome == 0 且整体校验错（只有整体奇偶位翻转）------------
    //   tag: 码字位号 24+6；state: 8+4；data: 64+7
    ctx = "parity-only";
    for (int i = 0; i < 8; i++) begin
      iter = i;
      tag_case(tpat[i], 24 + 6);
      st_case(spat[i], 8 + 4);
      dat_case(dpat[i], 64 + 7);
    end

    // ---- 4. 全部双 bit 翻转 --------------------------------------------
    ctx = "double tag";
    for (int a = 0; a < 24 + 7; a++) begin
      for (int b = a + 1; b < 24 + 7; b++) begin
        iter = a * 64 + b;
        tag_case(24'h00ff00, a, b);
      end
    end
    ctx = "double state";
    for (int a = 0; a < 8 + 5; a++) begin
      for (int b = a + 1; b < 8 + 5; b++) begin
        iter = a * 32 + b;
        st_case(8'h5a, a, b);
      end
    end
    ctx = "double data64";
    for (int a = 0; a < 64 + 8; a++) begin
      for (int b = a + 1; b < 64 + 8; b++) begin
        iter = a * 128 + b;
        dat_case(64'hdead_beef_0bad_f00d, a, b);
      end
    end

    // ---- 5. 随机数据 / 翻转（≥100k 组，宽度与翻转数随机）---------------
    ctx = "random";
    for (int i = 0; i < 120000; i++) begin
      d    = {$urandom(), $urandom()};
      w    = i % 3;
      nbit = int'($urandom % 4);  // 0..3 bit
      iter = i;
      if (w == 0) begin
        fa = (nbit > 0) ? int'($urandom % 31) : -1;
        fb = (nbit > 1) ? int'($urandom % 31) : -1;
        fc = (nbit > 2) ? int'($urandom % 31) : -1;
        tag_case(d[23:0], fa, fb, fc);
      end else if (w == 1) begin
        fa = (nbit > 0) ? int'($urandom % 13) : -1;
        fb = (nbit > 1) ? int'($urandom % 13) : -1;
        fc = (nbit > 2) ? int'($urandom % 13) : -1;
        st_case(d[7:0], fa, fb, fc);
      end else begin
        fa = (nbit > 0) ? int'($urandom % 72) : -1;
        fb = (nbit > 1) ? int'($urandom % 72) : -1;
        fc = (nbit > 2) ? int'($urandom % 72) : -1;
        dat_case(d, fa, fb, fc);
      end
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
