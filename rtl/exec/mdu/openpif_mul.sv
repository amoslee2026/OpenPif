// openpif_mul.sv — 64×64 整数乘法器（Booth 基 4 + Wallace 3:2 树，3 级流水）
//
// 职责
//   RV64M 的五条乘法指令（MUL/MULH/MULHSU/MULHU/MULW）、Zbc 的 clmul 族
//   （CLMUL/CLMULH/CLMULR）、CustMac 的 6 条乘累加（MULA/MULS/MULAW/MULSW/
//   MULAH/MULSH）与 CustCondMov 的 2 条条件搬移（CMOVEQZ/CMOVNEZ）的唯一
//   数据通路：
//     - `E1`  Booth 基 4 编码：把操作数统一成 65/66 位有符号后取 33 个数字
//            （有符号/无符号差异只在符号扩展上，见下）；同拍并行算无进位积
//            （`openpif_clmul`）并按其微操作选出 64 位窗口，打拍到 clmul 寄存器；
//     - `E2`  33 个部分积 → 128 位定宽的 3:2（全加器）压缩树 → 2 个冗余行；
//     - `M1`  128 位 CPA + 按微操作选 128 位积的高/低半、MULW 截断、clmul 选择；
//             WB 包寄存一拍，写 `w4`（backend.md §5.3）。
//   1/拍吞吐，延迟恒 3 拍（`MDU_MUL_LAT`），与操作数位宽无关（窄乘不缩短）；
//   clmul 族共用同一条 3 拍流水（`mdu_top` 只在 `mdu_is_div()` 处分流）。
//
// CustMac / CustCondMov（I-129/I-132）如何共享这条流水
//   * MAC：`issue_c_i` = rd 旧值（第三读口）。E1 按宽度口径把操作数 sext.w /
//     sext.h 后再进 Booth 编码器，累加数随 E1/E2 打拍，M1 用 64 位加/减
//     （`~c+1` 取负）与积的低 64 位合并；W/H 口径把 `rd ± M` 的低 32 位 sext.w。
//   * CMOV：不做乘法，在 E1 组合算出 `cond ? rs1 : rd_old`，借 clmul 的 64 b
//     打拍通路送 M1（`e2_cl_q`），零新增流水寄存器。
//   二者都与 MUL 同延迟（3 拍）、同 w4 写回口，不碰 `mdu_top` 的 DIV>MUL 仲裁。
//
// 有符号/无符号的统一口径（本模块的核心技巧）
//   Booth 编码器只认有符号数：把操作数按各自指令语义做符号/零扩展——
//     有符号 → 符号扩展（`{a[63], a}` 65 位 / `{2{b[63]}, b}` 66 位）；
//     无符号 → 零扩展（`{1'b0, a}` / `{2'b00, b}`）。
//   因为零扩展后的值在扩展位宽内仍是非负的真值，二者相乘就是「按指令语义的
//   真积」，于是 128 位积的高半（MULH/MULHSU/MULHU）与低半（MUL）都从同一个
//   有符号乘法阵列取出，无需事后补正项。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步低有效复位 `rst_n_i`（`rtl/gen` 的 DIV 核需要真复位，
//   本模块复用同一复位端口，控制 flop 显式复位、数据 flop 复位为 0）。
//
// 关键不变量
//   - I-1 位宽：每一行都是 128 位定宽二进制补码，行移位/进位丢弃都发生在
//     128 位模运算下；真积 |P| < 2^128，故模运算结果与真值一致。
//   - I-2 flush：`flush_i && rob_younger(rob_tag, flush_tag_i)` 的项在**每一级**清 valid
//     （wrap-safe：模 2^ROB_W 有符号差，跨 255→0 仍正确），
//     输出组合再 gate 一次（同拍 flush 与 WB 同拍发生时也不写 PRF）；
//     乘法器无内部状态，1 拍排空（backend.md §5.3）。
//   - I-3 无异常、replay：乘除不产生 exception，flush 之外的取消不存在。
//   - I-4 `wb_o` 恒为一整个 `wb_pkt_t`，`is_fp=0`、`fflags=0`、`exception=0`。
//
// @spec-ref spec/design/microarch/backend.md §5.3（E1 Booth/E2 Wallace/M1 CPA，距离 4）
// @spec-ref spec/design/microarch/backend.md §5.1（MUL 组结果来自 w4）
// @spec-ref spec/design/guidelines/logic_implementation_guideline.md §3（可综合子集）
// @spec-invariant 本模块不判非法指令：MUL 组与 clmul 族之外的微操作（DIV 组）
//   按键入错误处理——SIM 侧 `$error`，综合侧给安全值低 64 位；`mdu_top` 只把
//   非 DIV 的微操作路由进来，DIV 组不会到达。
// @agent-caution 压缩树是手工定宽展开（8 级 3:2），改 `MW`/`NPP` 必须重算
//   每一级的分组与补零行；不要改成变长 while 循环（综合不支持非常量边界）。

module openpif_mul import openpif_params_pkg::*, openpif_types_pkg::*,
    openpif_exec_pkg::*, openpif_mdu_pkg::*; (
    input  logic              clk_i,
    input  logic              rst_n_i,

    // ---- flush：younger（rob_younger(rob_tag, flush_tag)）逐级清 valid ----
    input  logic              flush_i,
    input  logic [ROB_W-1:0]  flush_tag_i,

    // ---- E1 发射（P4，1/拍）----------------------------------------------
    input  logic              issue_valid_i,
    input  mdu_op_e           issue_op_i,
    input  logic [63:0]       issue_a_i,
    input  logic [63:0]       issue_b_i,
    // 整数第三源（I-129/I-132）：MAC 的累加数 / CMOV 在条件不成立时的兜底值
    // （= rd 的旧值，由 rename 换名、core_top 从第 7 组 s1 读口送来）。
    input  logic [63:0]       issue_c_i,
    // 第三源的**物理号**（I-584 晚旁路的 tag）：MAC 的累加数来自 `src_preg[2]`。
    // 换名后链式 `mula rd,rs1,rs2,rd` 的每条都写新物理号 ⇒ 消费者自己的
    // `issue_dst_i` 与累加数号**不相同**，必须由这里单独带进来。
    input  logic [PREG_W-1:0] issue_c_preg_i,
    input  logic [PREG_W-1:0] issue_dst_i,
    input  logic [ROB_W-1:0]  issue_rob_i,

    // ---- M1 → w4 写回（wb_pkt_t，寄存输出）--------------------------------
    output wb_pkt_t           wb_o
);

  // ---- 阵列几何 ----------------------------------------------------------
  localparam int NPP = 33;   // ceil((64+2)/2)：66 位有符号乘数的 radix-4 数字数
  localparam int PPW = 67;   // 单个部分积：|2*A_ext| ≤ 2^65，67 位补码足够
  // 行/压缩/CPA 统一在模 2^128 的补码空间：真积 |P| < 2^128，故最高行
  // （bit 2*32+66 = 130）越界的进位与符号位都会被模运算吸收，丢弃即正确。
  localparam int MW  = 128;

  // =======================================================================
  // E1：符号/零扩展 + Booth 基 4 编码（组合），打拍到 E1 寄存器
  // =======================================================================
  logic [64:0]         a_ext;      // 65 位有符号被乘数
  logic [65:0]         b_ext;      // 66 位有符号乘数
  logic                b_sx;
  logic [NPP-1:0][2:0] booth_d;
  logic                lo_bit;
  // CustMac 的宽度口径（I-132）：W/H 变体先把操作数 sext.w / sext.h 到 64 位
  // 再进 Booth 编码器（半字口径 MUST 先符号扩展再相乘，直接取低 16 位无符号会
  // 在 `0xFFFF × 2` 这类输入上给出不同的低 32 位）。其余微操作原样透传。
  logic [63:0]         a_eff, b_eff;

  always_comb begin
    a_eff = issue_a_i;
    b_eff = issue_b_i;
    if (mdu_mac_word(issue_op_i)) begin
      a_eff = {{32{issue_a_i[31]}}, issue_a_i[31:0]};
      b_eff = {{32{issue_b_i[31]}}, issue_b_i[31:0]};
    end else if (mdu_mac_half(issue_op_i)) begin
      a_eff = {{48{issue_a_i[15]}}, issue_a_i[15:0]};
      b_eff = {{48{issue_b_i[15]}}, issue_b_i[15:0]};
    end
    // 被乘数：有符号按 a[63] 符号扩展，MULHU 零扩展（值仍是真值，见模块头）。
    a_ext = mdu_a_signed(issue_op_i) ? {a_eff[63], a_eff}
                                     : {1'b0, a_eff};
    // 乘数：66 位 = 两位符号填充；MULHU/MULHSU 的 rs2 无符号 → 填 0。
    b_sx  = mdu_b_signed(issue_op_i) ? b_eff[63] : 1'b0;
    b_ext = {b_sx, b_sx, b_eff};

    // 数字 i 覆盖 b_ext[2i+1 : 2i-1]（i=0 时最低位补 0，标准 Booth 约定）。
    for (int i = 0; i < NPP; i++) begin
      lo_bit      = (i == 0) ? 1'b0 : b_ext[2 * i - 1];
      booth_d[i]  = {b_ext[2 * i + 1], b_ext[2 * i], lo_bit};
    end
  end

  // =======================================================================
  // E1（并行支路）：Zbc 无进位积。与 Booth 编码同拍，结果按微操作取窗口后
  // 直接打拍到 `e1_cl_q`，因此 clmul 族与 MUL 同延迟（3 拍）、同写回口。
  // =======================================================================
  logic [127:0] clmul_p;
  logic [63:0]  clmul_sel;

  openpif_clmul u_clmul (
      .a_i    (issue_a_i),
      .b_i    (issue_b_i),
      .prod_o (clmul_p)
  );

  // CustCondMov（I-129）在 E1 就把结果算完，借这条 64 b 打拍通路送 M1：条件不
  // 成立时取 `issue_c_i`（rd 旧值）——**不是写 0**（isa.md §2.7 的 "rd does not
  // change"）。这样 CMOV 不需要任何新流水寄存器，也不与 DIV/MUL 争写回口。
  logic        cmov_cond;
  logic [63:0] cmov_sel;

  always_comb begin
    cmov_cond = (issue_op_i == MDU_CMOVEQZ) ? (issue_b_i == 64'd0) :
                (issue_op_i == MDU_CMOVNEZ) ? (issue_b_i != 64'd0) : 1'b0;
    cmov_sel  = cmov_cond ? issue_a_i : issue_c_i;   // rs1 : rd_old
  end

  always_comb begin
    unique case (issue_op_i)
      MDU_CLMUL:  clmul_sel = clmul_p[63:0];     // 低半
      MDU_CLMULH: clmul_sel = clmul_p[127:64];   // 高半
      MDU_CLMULR: clmul_sel = clmul_p[126:63];   // 中间三分之一
      MDU_CMOVEQZ,
      MDU_CMOVNEZ: clmul_sel = cmov_sel;         // 条件搬移（复用同一条打拍通路）
      default:    clmul_sel = 64'd0;             // 其余：结果不被选中
    endcase
  end

  // ---- E1 流水寄存器 ------------------------------------------------------
  logic              e1_valid_q;
  mdu_op_e           e1_op_q;
  logic [PREG_W-1:0] e1_dst_q;
  logic [ROB_W-1:0]  e1_rob_q;
  logic [64:0]       e1_a_q;
  logic [NPP-1:0][2:0] e1_d_q;
  logic [63:0]       e1_cl_q;   // clmul/CMOV 的 64 位结果窗口（E1 拍打拍）
  logic [63:0]       e1_c_q;    // MAC 的累加数（随流水打拍到 M1 与积相加）
  logic [PREG_W-1:0] e1_cpreg_q; // 累加数的物理号（晚旁路的 tag，见下）

  logic e1_kill;
  assign e1_kill = flush_i && rob_younger(issue_rob_i, flush_tag_i);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      e1_valid_q <= 1'b0;
      e1_op_q    <= MDU_MUL;
      e1_dst_q   <= '0;
      e1_rob_q   <= '0;
      e1_a_q     <= '0;
      e1_d_q     <= '0;
      e1_cl_q    <= '0;
      e1_c_q     <= '0;
      e1_cpreg_q <= '0;
    end else begin
      e1_valid_q <= issue_valid_i && !e1_kill;
      e1_op_q    <= issue_op_i;
      e1_dst_q   <= issue_dst_i;
      e1_rob_q   <= issue_rob_i;
      e1_a_q     <= a_ext;
      e1_d_q     <= booth_d;
      e1_cl_q    <= clmul_sel;
      e1_c_q     <= issue_c_i;
      e1_cpreg_q <= issue_c_preg_i;
    end
  end

  // ---- 累加数晚旁路（I-584 / gate G-ISA-XA-2 / 本仓 exec 例外 X-17-01）------
  // 手册（`spec/ip/isa.md §2.7` = R3S1 §3.2.1）承诺 MULA/MULS 的延迟按「累加数
  // 相关性」分档：累加数由**前一条**指令产生时 1 周期（其余 4 周期）。含义是
  // 「rd → 结果」只有 1 拍：rd 的旧值（`issue_c_i`）只需在 **M1 之前**到齐，
  // 因此消费者可以在生产者**发射后 1 拍**发射 —— 此时发射口读到的 `issue_c_i`
  // 是陈旧值（生产者的结果还没进 PRF），必须在流水后段把它换掉。
  //
  // 两个旁路窗口（都从本模块的 w4 寄存器 `wb_q` 取，preg 唯一写者 ⇒ tag 命中
  // 必是**更老**的同一条指令，无假命中）：
  //   * `e2_acc_q` 捕获拍（间隔 2 拍）：消费者 E2 时 `wb_q` 正是生产者结果；
  //   * M1 累加输入（间隔 1 拍）：消费者 M1 时 `wb_q` 正是生产者结果。
  // 逐拍（生产者发射 T，`wb_q` 在 T+3 整拍有效）：
  //   | 间隔 | 消费者发射 | E2 | M1 | 命中的窗口 |
  //   | 1    | T+1        | T+2| T+3| M1 输入 mux（`acc_use`） |
  //   | 2    | T+2        | T+3| T+4| E2 捕获 mux（`e2_acc_q`） |
  //   | 3（现状，IQ 在 w4 写回拍唤醒，操作数由 exec 侧 w4 前递） | T+3 | T+4 | T+5 | 不需要 |
  // 代价：M1 累加输入 +1 级 2:1 mux（64 b，与乘积 CPA 并行的那条路），E2 捕获口
  // +1 级 mux；**不加拍、不改 `wb_o.valid` 拍号、不改吞吐**。回退宏
  // `QY_MAC_NO_LATE_ACC` 让两处旁路恒关（= 改动前逐位相同）。
  wb_pkt_t       wb_q;         // w4 写回寄存器（M1 末打拍；晚旁路的源）
  logic          wb_valid_g;   // wb_q.valid 经 flush 门控后的有效写回
  logic          acc_fwd_hit_m1;
  logic          acc_fwd_hit_e2;
  logic [63:0]   acc_use;      // M1 实际使用的累加数（晚旁路后的值）

  // =======================================================================
  // E2：部分积生成 + Wallace 3:2 压缩树（8 级，定宽展开）
  // =======================================================================
  // 3:2 压缩（全加器）：s ^ c ≡ x + y + z（模 2^MW），c 左移一位承担进位权重。
  task automatic csa3(input  logic [MW-1:0] x,
                      input  logic [MW-1:0] y,
                      input  logic [MW-1:0] z,
                      output logic [MW-1:0] s,
                      output logic [MW-1:0] c);
    logic [MW-1:0]   p;
    logic [MW-2:0]   g;   // 最高位的进位左移后越界，按模 2^MW 语义直接丢弃
    p = x ^ y ^ z;
    g = (x[MW-2:0] & y[MW-2:0]) | (x[MW-2:0] & z[MW-2:0]) |
        (y[MW-2:0] & z[MW-2:0]);
    s = p;
    c = {g, 1'b0};
  endtask

  // 数字 d × 被乘数：{0, ±A, ±2A}，67 位补码。A 已符号扩展到 67 位。
  function automatic logic [PPW-1:0] pp_sel(input logic [2:0] d,
                                            input logic [PPW-1:0] a,
                                            input logic [PPW-1:0] a2);
    unique case (d)
      3'b000, 3'b111: return '0;
      3'b001, 3'b010: return a;
      3'b011:         return a2;
      3'b100:         return (~a2) + {{(PPW-1) {1'b0}}, 1'b1};
      3'b101, 3'b110: return (~a) + {{(PPW-1) {1'b0}}, 1'b1};
      default:        return '0;  // 3 位编码已穷举，default 只为确定值
    endcase
  endfunction

  logic [NPP-1:0][MW-1:0] l0;   // 33 行部分积（模 2^128 补码）
  logic [21:0][MW-1:0]    l1;   // 22
  logic [15:0][MW-1:0]    l2;   // 16
  logic [11:0][MW-1:0]    l3;   // 12
  logic [7:0][MW-1:0]     l4;   //  8
  logic [5:0][MW-1:0]     l5;   //  6
  logic [3:0][MW-1:0]     l6;   //  4
  logic [2:0][MW-1:0]     l7;   //  3
  logic [1:0][MW-1:0]     l8;   //  2 冗余行
  logic [PPW-1:0]         a67;
  logic [PPW-1:0]         a2_67;
  logic [PPW-1:0]         pp;
  logic [MW-1:0]          pp_se;

  always_comb begin
    // ---- 部分积行：67 位补码 → 符号扩展到 MW → 左移 2i 定位 --------------
    a67   = {{(PPW-65) {e1_a_q[64]}}, e1_a_q};
    a2_67 = {a67[PPW-2:0], 1'b0};
    for (int i = 0; i < NPP; i++) begin
      pp    = pp_sel(e1_d_q[i], a67, a2_67);
      pp_se = {{(MW-PPW) {pp[PPW-1]}}, pp};
      l0[i] = pp_se << (2 * i);   // 越界位由模运算吸收
    end

    // ---- 8 级 3:2 压缩 ---------------------------------------------------
    for (int i = 0; i < 11; i++)
      csa3(l0[3*i], l0[3*i+1], l0[3*i+2], l1[2*i], l1[2*i+1]);

    for (int i = 0; i < 7; i++)
      csa3(l1[3*i], l1[3*i+1], l1[3*i+2], l2[2*i], l2[2*i+1]);
    l2[14] = l1[21];
    l2[15] = '0;

    for (int i = 0; i < 5; i++)
      csa3(l2[3*i], l2[3*i+1], l2[3*i+2], l3[2*i], l3[2*i+1]);
    l3[10] = l2[15];
    l3[11] = '0;

    for (int i = 0; i < 4; i++)
      csa3(l3[3*i], l3[3*i+1], l3[3*i+2], l4[2*i], l4[2*i+1]);

    for (int i = 0; i < 2; i++)
      csa3(l4[3*i], l4[3*i+1], l4[3*i+2], l5[2*i], l5[2*i+1]);
    l5[4] = l4[6];
    l5[5] = l4[7];

    for (int i = 0; i < 2; i++)
      csa3(l5[3*i], l5[3*i+1], l5[3*i+2], l6[2*i], l6[2*i+1]);

    csa3(l6[0], l6[1], l6[2], l7[0], l7[1]);
    l7[2] = l6[3];

    csa3(l7[0], l7[1], l7[2], l8[0], l8[1]);
  end

  // ---- E2 流水寄存器（2 个冗余行 + 控制 + clmul 结果）--------------------
  logic              e2_valid_q;
  mdu_op_e           e2_op_q;
  logic [PREG_W-1:0] e2_dst_q;
  logic [ROB_W-1:0]  e2_rob_q;
  logic [MW-1:0]     e2_s_q;
  logic [MW-1:0]     e2_c_q;    // 冗余行（Wallace 的进位行），不是累加数
  logic [63:0]       e2_cl_q;
  logic [63:0]       e2_acc_q;  // MAC 累加数（对齐到 M1 与积相加）
  logic [PREG_W-1:0] e2_cpreg_q; // 累加数的物理号（晚旁路 tag）

  logic e2_kill;
  assign e2_kill = flush_i && rob_younger(e1_rob_q, flush_tag_i);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      e2_valid_q <= 1'b0;
      e2_op_q    <= MDU_MUL;
      e2_dst_q   <= '0;
      e2_rob_q   <= '0;
      e2_s_q     <= '0;
      e2_c_q     <= '0;
      e2_cl_q    <= '0;
      e2_acc_q   <= '0;
      e2_cpreg_q <= '0;
    end else begin
      e2_valid_q <= e1_valid_q && !e2_kill;
      e2_op_q    <= e1_op_q;
      e2_dst_q   <= e1_dst_q;
      e2_rob_q   <= e1_rob_q;
      e2_s_q     <= l8[0];
      e2_c_q     <= l8[1];
      e2_cl_q    <= e1_cl_q;
      // 累加数：默认用发射拍读到的 `issue_c_i`；间隔 2 拍的累加相关（见 M1a 前的
      // 「累加数晚旁路」）在捕获拍用 w4 寄存器里的生产者结果覆盖。
      e2_acc_q   <= acc_fwd_hit_e2 ? wb_q.data : e1_c_q;
      e2_cpreg_q <= e1_cpreg_q;
    end
  end

`ifdef QY_MAC_NO_LATE_ACC
  assign acc_fwd_hit_e2 = 1'b0;
  assign acc_fwd_hit_m1 = 1'b0;
`else
  assign acc_fwd_hit_e2 = mdu_is_mac(e1_op_q) && wb_valid_g &&
                          (e1_cpreg_q != '0) && (wb_q.dst_preg == e1_cpreg_q);
  assign acc_fwd_hit_m1 = mdu_is_mac(e2_op_q) && wb_valid_g &&
                          (e2_cpreg_q != '0) && (wb_q.dst_preg == e2_cpreg_q);
`endif
  assign acc_use = acc_fwd_hit_m1 ? wb_q.data : e2_acc_q;

  // =======================================================================
  // M1：128 位 CPA + 按微操作选结果
  // =======================================================================
  logic [MW-1:0] product;
  logic [63:0]   result;
  // MAC 的 `rd ± M` 只需低 64 位（W/H 口径最终只留低 32 位再 sext.w）：
  // 在 64 位模运算下加/减积即可，不必把 CPA 拉宽到 128+64。
  //   加：`rd + M`；减：`rd − M`
  // 实现见下：两条路都走「3:2 压缩 {s_lo, c_lo, acc'} + 单 64-bit CPA」，
  // 减法的取负由 `~acc` + CPA 进位输入完成（不额外增加法器级数）。
  logic [63:0]   acc_sum;

  // ---- M1a：MAC 累加改「3:2 压缩树 + 单 CPA」，与乘积 CPA **并行** ----------
  // 旧写法：`product = s+c`（128-bit CPA）→ `±product[63:0]`（64 位取负）→ `+acc`
  // ⇒ 同一拍**三个加法器串联**（flat 实测该拍即块级最差锥）。
  // 新写法：MAC 的和从**同一对 e2 寄存器行**出发，用压缩器把「积的低两行 + 累加数」
  // 压成两行再单次 64-bit CPA ⇒ 与乘积 CPA 完全并行，串联深度 3 → 1 个加法器。
  //
  // 取负**不单独成级**（Main 要求）：`rd − M = rd + ~s + ~c + 2`（模 2^64，因为
  // `~x = 2^64−1−x`）⇒ 减法时把两行按位取反、并把常数 **2** 作为一条常量行送进
  // 压缩器；没有 64 位增量器，也没有 `~product+1` 这样的独立加法器。
  //   验证：`acc + (~s) + (~c) + 2 = acc − s − c`（mod 2^64）✓
  logic [63:0]   s_m;      // 积的低半 和行（减法时取反）
  logic [63:0]   c_m;      // 积的低半 进位行（减法时取反）
  logic [63:0]   sub2;     // 减法修正常量行：+2
  logic [63:0]   csa_x1;
  logic [63:0]   csa_y1;
  logic [63:0]   csa_x2;
  logic [63:0]   csa_y2;
  logic          mac_sub;

  assign mac_sub = mdu_mac_sub(e2_op_q);
  assign sub2    = mac_sub ? 64'd2 : 64'd0;

  always_comb begin
    s_m = mac_sub ? ~e2_s_q[63:0] : e2_s_q[63:0];
    c_m = mac_sub ? ~e2_c_q[63:0] : e2_c_q[63:0];
    // 第一级 3:2：{s_m, c_m, acc} → (x1, y1)
    csa_x1 = s_m ^ c_m ^ acc_use;
    csa_y1 = (((s_m & c_m) | (s_m & acc_use) | (c_m & acc_use)) << 1);
    // 第二级 3:2：{x1, y1, sub2} → (x2, y2)（sub2 是常量行，无加法器）
    csa_x2 = csa_x1 ^ csa_y1 ^ sub2;
    csa_y2 = (((csa_x1 & csa_y1) | (csa_x1 & sub2) | (csa_y1 & sub2)) << 1);
  end

  // ---- M1b：128-bit CPA 改「进位选择」（低半一次、高半双算后选）----------
  // 128 位单链进位在 0.4 ns 档占该拍深度的一半以上；拆成两个 64-bit CPA **并行**
  // （高半同时算 cin=0 / cin=1 两版，用低半进位选）后深度≈半，**不加拍、不改延迟**。
  // 面积 +1 个 64-bit 加法器（~1.5 k 门），寄存器数不变。
  logic [63:0]   prod_lo;
  logic [63:0]   prod_hi0;
  logic [63:0]   prod_hi1;
  logic [63:0]   prod_hi;
  logic          prod_lo_co;

  always_comb begin
    {prod_lo_co, prod_lo} = {1'b0, e2_s_q[63:0]} + {1'b0, e2_c_q[63:0]};
    prod_hi0 = e2_s_q[127:64] + e2_c_q[127:64];
    prod_hi1 = e2_s_q[127:64] + e2_c_q[127:64] + 64'd1;
    prod_hi  = prod_lo_co ? prod_hi1 : prod_hi0;
  end

  always_comb begin
    product = {prod_hi, prod_lo};   // 模 2^128，真积恰好落在 128 位内
    acc_sum = csa_x2 + csa_y2;      // 单次 64-bit CPA
    unique case (e2_op_q)
      MDU_MUL:    result = product[63:0];
      MDU_MULH,
      MDU_MULHSU,
      MDU_MULHU:  result = product[127:64];
      MDU_MULW:   result = {{32{product[31]}}, product[31:0]};
      MDU_CLMUL,
      MDU_CLMULH,
      MDU_CLMULR: result = e2_cl_q;   // 窗口选择已在 E1 拍完成
      // ---- CustMac（I-132）：rd ± (rs1 × rs2) ---------------------------
      MDU_MULA,
      MDU_MULS:   result = acc_sum;   // 64 位全宽，模 2^64 回绕
      MDU_MULAW,
      MDU_MULSW,
      MDU_MULAH,
      MDU_MULSH:  result = {{32{acc_sum[31]}}, acc_sum[31:0]};  // sext.w(rd ± M)
      // ---- CustCondMov（I-129）：结果已在 E1 拍算好 ---------------------
      MDU_CMOVEQZ,
      MDU_CMOVNEZ: result = e2_cl_q;
      default: begin
        result = product[63:0];       // DIV 组不会路由到本模块（安全值）
`ifndef SYNTHESIS
        // 只在**有效**项上报警：mdu_top 把 issue_op_i 原样送进本模块，
        // DIV 指令的 op 也会流过流水线（valid=0），那是合法的不关心项。
        if (e2_valid_q && !$isunknown(e2_op_q))
          $error("openpif_mul: undefined mdu_op %0d", e2_op_q);
`endif
      end
    endcase
  end

  // ---- WB 寄存器（M1 末写 w4；`wb_q` 在上面的「累加数晚旁路」处声明）------
  logic    m1_kill;

  assign m1_kill = flush_i && rob_younger(e2_rob_q, flush_tag_i);

  assign wb_valid_g = wb_q.valid && !(flush_i && rob_younger(wb_q.rob_tag, flush_tag_i));

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wb_q <= '0;
    end else begin
      wb_q.valid     <= e2_valid_q && !m1_kill;
      wb_q.rob_tag   <= e2_rob_q;
      wb_q.dst_preg  <= e2_dst_q;
      wb_q.data      <= result;
      wb_q.is_fp     <= 1'b0;
      wb_q.fflags    <= 5'd0;
      wb_q.exception <= 1'b0;
      wb_q.exc_cause <= EXC_NONE;
      wb_q.exc_tval  <= '0;
      wb_q.exc_tval_hi <= '0;
    end
  end

  // 输出组合再 gate 一次：flush 与 WB 同拍时 young 结果不得写 PRF
  // （`wb_valid_g` 同时也是累加数晚旁路的 valid 条件，两处同源）。
  always_comb begin
    wb_o         = wb_q;
    wb_o.valid   = wb_valid_g;
  end

endmodule
