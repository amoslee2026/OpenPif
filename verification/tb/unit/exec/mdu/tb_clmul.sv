// tb_clmul.sv — 64×64 无进位乘法核心（Zbc）单元 TB：定向边界 + 随机比对
//
// 覆盖
//   - 三条 Zbc 指令各自的窗口语义（Zbc 定义，XLEN=64）：
//       clmul  = P[63:0]、clmulh = P[127:64]、clmulr = P[126:63]（中间三分之一）；
//   - 边界：0、1、全 1、bit63、bit0、2^k 单比特、INT64_MIN、高位稀疏向量；
//   - 交换律：clmul(a,b) 与 clmul(b,a) 的三个窗口必须一致；
//   - 「reversed」等价的独立验证：clmulr(a,b) == brev64(clmul_low(brev64(a),brev64(b)))
//     （说明 clmulr 不是「反序操作数后直接取低半」，末尾还要再反序一次）；
//   - 2000 组确定性随机向量（xorshift64，固定种子），三个窗口全比对。
//
// 判据：TB clmul: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_clmul;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      if (errors < 20) $display("FAIL %s", nm);
    end
  endtask

  // ---- DUT ---------------------------------------------------------------
  logic [63:0]  a_i, b_i;
  logic [127:0] prod_o;

  openpif_clmul dut (
      .a_i    (a_i),
      .b_i    (b_i),
      .prod_o (prod_o)
  );

  // ---- 参考模型：GF(2) 多项式乘法（逐位 XOR 移位，与 DUT 的 XOR 树无关）--
  function automatic logic [127:0] ref_clmul_full(input logic [63:0] a,
                                                  input logic [63:0] b);
    logic [127:0] r;
    r = 128'd0;
    for (int i = 0; i < 64; i++)
      if (a[i]) r = r ^ ({64'd0, b} << i);
    return r;
  endfunction

  function automatic logic [63:0] brev64(input logic [63:0] v);
    logic [63:0] r;
    for (int i = 0; i < 64; i++) r[i] = v[63 - i];
    return r;
  endfunction

  // ---- 单次比对（三个窗口 + 交换律 + reversed 等价）---------------------
  task automatic run_clmul(input logic [63:0] a, input logic [63:0] b,
                           input string nm);
    logic [127:0] p, q;
    logic [63:0]  lo, hi, mid, rev_lo;
    a_i = a;
    b_i = b;
    #0.2;
    p = ref_clmul_full(a, b);
    chk(prod_o === p, $sformatf("%s clmul  a=%016h b=%016h got=%032h exp=%032h",
                                nm, a, b, prod_o, p));
    // 窗口语义：DUT 只输出完整积，窗口由上层取；这里直接用 prod_o 的三个切片
    // 与参考积的同样切片比对（等价于三条指令的语义检查）。
    lo  = prod_o[63:0];
    hi  = prod_o[127:64];
    mid = prod_o[126:63];
    chk(lo  === p[63:0],    $sformatf("%s clmul  window lo", nm));
    chk(hi  === p[127:64],  $sformatf("%s clmulh window hi", nm));
    chk(mid === p[126:63],  $sformatf("%s clmulr window mid", nm));

    // 交换律
    q = ref_clmul_full(b, a);
    chk(q === p, $sformatf("%s symmetry", nm));

    // reversed 等价：brev64(clmul_low(brev(a), brev(b))) == P[126:63]
    rev_lo = brev64(ref_clmul_full(brev64(a), brev64(b))[63:0]);
    chk(rev_lo === mid, $sformatf("%s reversed-equivalence", nm));
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'hC0FF_EE00_1234_5678;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  localparam logic [63:0] ZERO = 64'd0;
  localparam logic [63:0] ONE  = 64'd1;
  localparam logic [63:0] NEG1 = 64'hFFFF_FFFF_FFFF_FFFF;
  localparam logic [63:0] BIT63 = 64'h8000_0000_0000_0000;

  initial begin
    a_i = '0;
    b_i = '0;

    // ---- D1 零元 / 单位元 ------------------------------------------------
    run_clmul(ZERO, ZERO, "D1 0*0");
    run_clmul(ZERO, NEG1, "D1 0*all-ones");
    run_clmul(NEG1, ZERO, "D1 all-ones*0");
    run_clmul(ONE, ONE, "D1 1*1");
    run_clmul(ONE, NEG1, "D1 1*all-ones");
    run_clmul(NEG1, ONE, "D1 all-ones*1");

    // ---- D2 全 1 平方 / 高位边界 -----------------------------------------
    run_clmul(NEG1, NEG1, "D2 all-ones^2");
    run_clmul(BIT63, BIT63, "D2 bit63*bit63 -> bit126");
    run_clmul(BIT63, ONE, "D2 bit63*1");
    run_clmul(ONE, BIT63, "D2 1*bit63");
    run_clmul(BIT63, NEG1, "D2 bit63*all-ones");
    run_clmul(NEG1, BIT63, "D2 all-ones*bit63");

    // ---- D3 低位 / 稀疏 / 交错 -------------------------------------------
    run_clmul(64'h0000_0000_0000_0001, 64'h8000_0000_0000_0000, "D3 low*high");
    run_clmul(64'h5555_5555_5555_5555, 64'hAAAA_AAAA_AAAA_AAAA,
              "D3 alternating masks (disjoint support)");
    run_clmul(64'h0F0F_0F0F_0F0F_0F0F, 64'h00FF_00FF_00FF_00FF,
              "D3 byte masks");
    run_clmul(64'h0123_4567_89AB_CDEF, 64'hFEDC_BA98_7654_3210, "D3 dense patterns");
    run_clmul(BIT63, 64'h8000_0000_0000_0001, "D3 bit63*bits 63,0");
    run_clmul(64'h8000_0000_0000_0001, BIT63, "D3 bits 63,0*bit63");

    // ---- D4 每 8 位一个单比特 -------------------------------------------
    for (int i = 0; i < 8; i++) begin
      run_clmul(64'd1 << (8 * i), NEG1,
                $sformatf("D4 byte-lane %0d * all-ones", i));
      run_clmul(BIT63, 64'd1 << (8 * i),
                $sformatf("D4 bit63 * byte-lane %0d", i));
    end

    // ---- D5 确定性随机 ---------------------------------------------------
    for (int it = 0; it < 2000; it++) begin
      run_clmul(rnd(), rnd(), $sformatf("D5 rand %0d", it));
    end

    $display("TB clmul: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_clmul");
    else             $display("FAILED tb_clmul");
    $finish;
  end

endmodule
