// openpif_clmul.sv — 64×64 无进位乘法（Zbc 的 CLMUL 核心，纯组合）
//
// 职责
//   Zbc 三条指令（clmul/clmulh/clmulr）共用的数据通路：给出 **完整** 的
//   64×64 无进位积 P[127:0]（GF(2) 多项式乘法，加法即 XOR）。
//   `openpif_mul` 按微操作取 P 的不同窗口：clmul=P[63:0]、clmulh=P[127:64]、
//   clmulr=P[126:63]，因此三者只需一个 128 位结果网络。
//
// 结构
//   64 行部分积 `row_i = b[i] ? (a << i) : 0`（128 位定宽），再 6 级两两 XOR
//   归约（64→32→16→8→4→2→1）。最长路径 6 个 XOR，无进位链。
//
// 时钟 / 复位
//   纯组合，无时钟、无复位、无状态；上层 `openpif_mul` 负责在 E1 拍把它
//   打拍，从而落在与 MUL 相同的延迟类（`MDU_MUL_LAT` = 3 拍）。
//
// @spec-ref spec/design/microarch/backend.md §5.3（乘法流水，MUL 延迟 3）
// @spec-ref spec/design/guidelines/logic_implementation_guideline.md §3（可综合子集）
// @spec-invariant 无进位积对两个操作数对称：clmul(a,b) = clmul(b,a)。
// @agent-caution clmulr 取 P[126:63]（Zbc 定义：2*XLEN-2:XLEN-1，即「中间三分之一」），
//   不是 P[127:64]。若改用「逐位反序操作数」的实现口径，MUST 再对结果反序一次才
//   等价：clmulr(a,b) = brev64( clmul_low(brev64(a), brev64(b)) )；tb_clmul 的
//   reversed-equivalence 用例守着这条等式。

module openpif_clmul (
    input  logic [63:0]  a_i,   // 被乘数（多项式系数，bit0 = x^0）
    input  logic [63:0]  b_i,   // 乘数
    output logic [127:0] prod_o // 完整 128 位无进位积
);

  logic [63:0][127:0] r0;
  logic [31:0][127:0] r1;
  logic [15:0][127:0] r2;
  logic [7:0][127:0]  r3;
  logic [3:0][127:0]  r4;
  logic [1:0][127:0]  r5;
  logic [127:0]       a128;

  always_comb begin
    a128 = {64'd0, a_i};
    for (int i = 0; i < 64; i++) r0[i] = b_i[i] ? (a128 << i) : 128'd0;
    for (int i = 0; i < 32; i++) r1[i] = r0[2 * i] ^ r0[2 * i + 1];
    for (int i = 0; i < 16; i++) r2[i] = r1[2 * i] ^ r1[2 * i + 1];
    for (int i = 0; i < 8; i++)  r3[i] = r2[2 * i] ^ r2[2 * i + 1];
    for (int i = 0; i < 4; i++)  r4[i] = r3[2 * i] ^ r3[2 * i + 1];
    for (int i = 0; i < 2; i++)  r5[i] = r4[2 * i] ^ r4[2 * i + 1];
    prod_o = r5[0] ^ r5[1];
  end

endmodule
