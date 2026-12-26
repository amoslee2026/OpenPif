// openpif_pfx_add.sv — 并行前缀（Kogge-Stone）加法器，纯组合
//
// 职责
//   单一功能：`sum_o = a_i + b_i + cin_i`（模 2^W；进位输出不使用，故不引端口）。
//   供 `openpif_alu` 的整数加减网络使用：DC 在 `-area_effort low` 档会把
//   RTL 的 `a + b` 映射成 **纹波**（64 位 ≈ 39 级），在 0.5 ns 目标下必然违例；
//   显式的 Kogge-Stone 结构给死 `log2(W)` 级深度（64 位 = 7 级含 P/G 生成）。
//
// 时钟 / 复位
//   纯组合，无时钟、无复位、无内部状态。
//
// 关键不变量
//   - 深度 = 1（P/G 生成 + cin 折叠）+ ceil(log2(W))（前缀树）级；进位 c[i] = g[LVL][i-1]，
//     与纹波加法器的进位在数学上逐位相同 ⇒ 结果对任意位宽/任意 cin 与 `+` 等价。
//   - `cin_i` 只折叠进 bit0 的 `g`：`g0[0] = a0&b0 | p0[0]&cin`。其余位不变，
//     ⇒ 同一模块既做加法（cin=0）也做减法（b 取反 + cin=1）。
//   - 只做加法，不做饱和/截断：截断由调用方（`alu_sum[31:0]` 等）完成。
//
// @spec-ref spec/design/microarch/backend.md §5.1（ALU 延迟 1：E1 单拍出结果）
// @spec-ref spec/design/microarch/interface.md §6（E1 组合预算）
// @spec-invariant 该模块是 ALU 整数加/减的唯一进位网络：任何新增 64 位加减
//   都应复用 `openpif_alu` 里的共享实例，不要再写 `+`（会退回纹波）。
// @agent-caution 本模块刻意用显式门级布尔式而非 `a + b`：DC 的 datapath 提取会
//   把 `+` 还原成它自己的加法器拓扑（很可能是纹波/进位选择），从而抹掉这里的
//   深度保证。改回 `+` 等于撤销 `I-258`。

module openpif_pfx_add #(
    parameter int W = 64
) (
    input  logic [W-1:0] a_i,
    input  logic [W-1:0] b_i,
    input  logic         cin_i,
    output logic [W-1:0] sum_o
);

  // 前缀树层数：W=64 ⇒ 6 轮（距离 1/2/4/8/16/32）。
  localparam int LVL = (W <= 1) ? 0 : $clog2(W);

  // p/g 的逐层传播值；下标 = 位号，层号 = 距离 2^层。
  logic [W-1:0] p_lvl [0:LVL];
  logic [W-1:0] g_lvl [0:LVL];

  generate
    // ---- 第 0 层：p = a^b，g = a&b（bit0 额外折叠 cin）-------------------
    for (genvar i = 0; i < W; i++) begin : g_gen
      assign p_lvl[0][i] = a_i[i] ^ b_i[i];
      if (i == 0) begin : g_cin
        assign g_lvl[0][i] = (a_i[i] & b_i[i]) | (p_lvl[0][i] & cin_i);
      end else begin : g_nocin
        assign g_lvl[0][i] = a_i[i] & b_i[i];
      end
    end

    // ---- 前缀树：第 l 层把本位的 (g,p) 与其左邻（距离 2^l）合并 --------
    //   g' = g[i] | p[i] & g[i-d]，p' = p[i] & p[i-d]；i < d 的位直通。
    for (genvar l = 0; l < LVL; l++) begin : g_stage
      localparam int D = 1 << l;
      for (genvar i = 0; i < W; i++) begin : g_bit
        if (i >= D) begin : g_merge
          assign g_lvl[l+1][i] = g_lvl[l][i] | (p_lvl[l][i] & g_lvl[l][i - D]);
          assign p_lvl[l+1][i] = p_lvl[l][i] & p_lvl[l][i - D];
        end else begin : g_hold
          assign g_lvl[l+1][i] = g_lvl[l][i];
          assign p_lvl[l+1][i] = p_lvl[l][i];
        end
      end
    end
  endgenerate

  // ---- 和 = p0 ^ 进位（bit0 的进位就是 cin，其余取左侧前缀进位）--------
  generate
    for (genvar i = 0; i < W; i++) begin : g_sum
      if (i == 0) begin : g_sum0
        assign sum_o[i] = p_lvl[0][i] ^ cin_i;
      end else begin : g_sumn
        assign sum_o[i] = p_lvl[0][i] ^ g_lvl[LVL][i - 1];
      end
    end
  endgenerate

endmodule
