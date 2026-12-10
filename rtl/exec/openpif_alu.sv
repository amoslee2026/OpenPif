// openpif_alu.sv — 整数 ALU（E1，单拍组合）
//
// 职责
//   64 位整数运算：
//     - 基线 RV64I：加减（含 ADDW/SUBW）、逻辑（AND/OR/XOR）、移位
//       （SLL/SRL/SRA 与 SLLW/SRLW/SRAW）、比较（SLT/SLTU）、LUI、AUIPC；
//     - Zba：sh1add/sh2add/sh3add、add.uw、slli.uw、sh*add.uw；
//     - Zbb：andn/orn/xnor、min/max/minu/maxu、zext.h/sext.b/sext.h、
//       cpop/cpopw/ctz/ctzw/clz/clzw、rev8、orc.b、rol/ror/rolw/rorw；
//     - Zbs：bset/bclr/binv/bext（B 口既承载 rs2，也承载立即数形式）；
//     - Zicond：czero.eqz/czero.nez。
//   操作数口径：`a_i` = rs1，`b_i` = rs2 **或** 立即数（由 I2 的 B 口 mux 选择，
//   LUI/AUIPC 例外地要求 B 口承载立即数，见 backend.md §5.2/§5.1）；`pc_i` 只被
//   AUIPC 使用。
//
// 时钟 / 复位
//   纯组合模块，无时钟、无复位、无内部状态；结果在 E1 拍内有效，供
//   `e1_res` 直通（backend.md §4）与 PRF 写口同拍使用。
//
// 整数加/减：**单条共享 Kogge-Stone 前缀加法器**（I-258）
//   全部 12 个需要 64 位加/减的微操作（ADD/SUB/ADDW/SUBW/AUIPC/sh{1,2,3}add/
//   add.uw/sh{1,2,3}add.uw）共用 `u_sum` 一条前缀加法器，操作数在加法器之前
//   由 `op_i` 做一次选择：
//     A 口 =（AUIPC ? pc 零扩展 : rs1）→（*.uw 时先截到 32 位）→ 左移 0..3 位；
//     B 口 = rs2 或其按位取反；cin = 减法使能（`A + ~B + 1` = `A - B`）。
//   *W 变体不需要独立的 32 位加法器：低位加法与高位无关，直接取 `u_sum[31:0]`
//   再符号扩展。改前这里散着 13 条独立加法/减法锥（DC 在低 effort 档映射成
//   纹波，flat 口径 `alu_b_i → wb_o[data]` 达 23 级），是本块 0.5 ns 目标的两条
//   长锥之一；另一条是 Zbb 位计数（见下面的 popcount 说明）。
//   **不要再写 64/32 位 `+`/`-`**：DC 的 datapath 提取会把 `+` 还原成它自己的
//   （纹波）拓扑，前缀深度保证就没了。
//
// 关键不变量
//   - 移位量：64 位操作取 b[5:0]，字操作取 b[4:0]（RV64 移位量不回绕到 32）。
//   - 字操作（*W）只对低 32 位运算，结果一律按 RV64 规则符号扩展（含 SRLW）。
//   - 比较结果为 64 位 0/1；`SLT/BLT/BGE` 走 `$signed`，`SLTU/BLTU/BGEU` 无符号。
//   - `cpop/ctz/clz` 共用一个 64 位 popcount 网络：ctz(v)=popcount(~v & (v-1))
//     （v=0 时恰为 64），clz(v)=ctz(bit_reverse(v))（位反序是纯连线）。
//     *W 变体把高 32 位置 0 后复用同一网络，结果按 32 位口径修正。
//   - 共享加法器的选择信号只依赖 `op_i`，不依赖 `a_i`/`b_i` ⇒ 无组合环。
//   - 无端序/无异常：非法/未定义微操作码在 `unique case` 下不产生输出语义，
//     综合侧退化为普通 case（本模块不承担非法指令判定）；SIM 侧由
//     `ifndef SYNTHESIS` 的 `$error` 显式报错，不静默退化为任何算术结果。
//
// @spec-ref spec/design/microarch/backend.md §5.2（`ex_alu` 64-bit 加减/逻辑/移位/比较/LUI/AUIPC）
// @spec-ref spec/design/microarch/backend.md §5.1（ALU 延迟 1，E1 出结果）
// @spec-ref spec/design/microarch/interface.md §6（E1 组合预算）
// @spec-invariant `ALU_LUI`/`ALU_AUIPC` 的立即数只从 `b_i` 取；`a_i` 对这两条无意义。
// @spec-invariant 延迟语义不变：本模块仍是纯组合、单拍出结果；共享加法器与
//   操作数前置 mux 不增加拍数，`op_lat` 口径不受影响。
// @agent-caution AUIPC 的 pc 必须按 VA_W 的**符号位**扩展成 64 位（不是零扩展）：
//   低 VA_W 位的和等价，但寄存器里的 64 位结果必须是 canonical 值——高半区
//   VA（压缩后 bit38=1）零扩展会落到低半区，`jalr/branch` 的 canonical 判定
//   （openpif_branch，I-206）随即误报 EXC_INST_PAGE_FAULT。若 VA_W 变为 64 改直通。

module openpif_alu import openpif_params_pkg::*, openpif_exec_pkg::*; (
    input  alu_op_e         op_i,
    input  logic [63:0]     a_i,
    input  logic [63:0]     b_i,
    input  logic [VA_W-1:0] pc_i,
    output logic [63:0]     result_o
);

  logic [63:0] pc_ext;
  logic [31:0] w32;
  logic [31:0] rot32;
  logic [63:0] a_zx32;
  logic [63:0] b_mask;
  logic [63:0] orc_b;
  logic [5:0]  sh64;
  logic [5:0]  nsh64;
  logic [4:0]  sh32;
  logic [4:0]  nsh32;
  logic        b_zero;

  // ---- 共享加/减网络 -----------------------------------------------------
  logic        alu_sub;    // 减法：B 口取反、cin=1
  logic        alu_uw;     // A 口先零扩展 32 位（Zba 的 *.uw）
  logic        alu_pc;     // A 口取 pc（AUIPC）
  logic [1:0]  alu_sh;     // A 口左移量（0..3，Zba 的 sh*add）
  logic [63:0] alu_a_pre;  // 移位前、未屏蔽的 A 口
  logic [63:0] alu_a_sh;   // 进加法器的 A 口
  logic [63:0] alu_b_in;   // 进加法器的 B 口
  logic [63:0] alu_sum;    // 加法器原始和（64 位）
  logic [63:0] alu_res;    // 加/减类微操作的最终结果（*W 已符号扩展）

  // ---- 位计数网络（cpop / ctz / clz 共用）--------------------------------
  logic [63:0] a_rev;    // a_i 的 64 位位序反转（纯连线）
  logic [63:0] pc_in;    // popcount 输入（按 op 选 ctz/clz 的编码）
  logic [6:0]  pc_cnt;   // popcount 结果 0..64

  // ---- 位段提取（CustBs ext/extu，I-115）-------------------------------
  logic [63:0] ext_fld;  // 右移 imm2 后的字段（低位对齐）
  logic [6:0]  ext_up;   // 64 - 位段宽度（0..63）：左移出符号位再做算术/逻辑右移
  logic        ext_ok;   // imm1 >= imm2（否则是空位段 → 0）

  // 2→3→4→5→6→7 位加法树：最长路径 6 个短加法器，避免 64 长进位链。
  // DC 实测：这条 21 级 / ≈0.35 ns（0.34 ns 档探针）是 ALU 的真实下界，比加减通路
  // 还长。**不要**为了降级数把它改成 3:2 CSA / Wallace：本库（svttt 0.75 V 25 C）
  // XOR2 ≈24 ps、XNR4 ≈50 ps，而 NAND2 ≈8 ps，CSA 的 XOR 级数反而更多 —— 实测
  // 4 层 CSA 收尾 + 7 位前缀加法器把这条从 0.3424 拖到 0.3666 ns（−7% QoR），已回退。
  // 真要再压，只能把位计数拆到第二拍（改 op_lat，属架构变更，不在本模块范围内）。
  function automatic logic [6:0] popcnt64(input logic [63:0] v);
    logic [31:0][1:0] s1;
    logic [15:0][2:0] s2;
    logic [7:0][3:0]  s3;
    logic [3:0][4:0]  s4;
    logic [1:0][5:0]  s5;
    for (int i = 0; i < 32; i++) s1[i] = {1'b0, v[2 * i]} + {1'b0, v[2 * i + 1]};
    for (int i = 0; i < 16; i++) s2[i] = {1'b0, s1[2 * i]} + {1'b0, s1[2 * i + 1]};
    for (int i = 0; i < 8; i++)  s3[i] = {1'b0, s2[2 * i]} + {1'b0, s2[2 * i + 1]};
    for (int i = 0; i < 4; i++)  s4[i] = {1'b0, s3[2 * i]} + {1'b0, s3[2 * i + 1]};
    for (int i = 0; i < 2; i++)  s5[i] = {1'b0, s4[2 * i]} + {1'b0, s4[2 * i + 1]};
    return {1'b0, s5[0]} + {1'b0, s5[1]};
  endfunction

  // ---- 加法器操作数选择（只依赖 op_i，与数据无关）-------------------------
  always_comb begin
    alu_sub = 1'b0;
    alu_uw  = 1'b0;
    alu_pc  = 1'b0;
    alu_sh  = 2'd0;
    unique case (op_i)
      ALU_SUB, ALU_SUBW: alu_sub = 1'b1;
      ALU_AUIPC:         alu_pc  = 1'b1;
      ALU_SH1ADD:        alu_sh  = 2'd1;
      ALU_SH2ADD:        alu_sh  = 2'd2;
      ALU_SH3ADD:        alu_sh  = 2'd3;
      ALU_ADD_UW:        alu_uw  = 1'b1;
      ALU_SH1ADD_UW: begin
        alu_uw = 1'b1;
        alu_sh = 2'd1;
      end
      ALU_SH2ADD_UW: begin
        alu_uw = 1'b1;
        alu_sh = 2'd2;
      end
      ALU_SH3ADD_UW: begin
        alu_uw = 1'b1;
        alu_sh = 2'd3;
      end
      default: ;
    endcase
  end

  assign alu_a_pre = alu_pc ? pc_ext : a_i;
  assign alu_b_in  = alu_sub ? ~b_i : b_i;

  // A 口：先按 *.uw 截到 32 位（其余位清零），再按 sh 左移 0..3 位。
  always_comb begin
    logic [63:0] msk;
    msk = alu_uw ? {32'd0, alu_a_pre[31:0]} : alu_a_pre;
    unique case (alu_sh)
      2'd0:    alu_a_sh = msk;
      2'd1:    alu_a_sh = msk << 1;
      2'd2:    alu_a_sh = msk << 2;
      default: alu_a_sh = msk << 3;
    endcase
  end

  // 唯一进位网络：a + b + cin（减法 = 加 ~b 再 +1）。
  openpif_pfx_add #(.W(64)) u_sum (
      .a_i   (alu_a_sh),
      .b_i   (alu_b_in),
      .cin_i (alu_sub),
      .sum_o (alu_sum)
  );

  // *W 变体：低位加法与高位无关，直接取低 32 位后符号扩展（I-258）。
  assign alu_res = (op_i == ALU_ADDW || op_i == ALU_SUBW)
                 ? {{32{alu_sum[31]}}, alu_sum[31:0]}
                 : alu_sum;

  // 自研 `th.crcu8`（t/crcu8）：8 步反射 CRC-16 字节移位（poly 0xA001）。
  //   T[x] = 从 {8'd0, x} 起做 8 次 l = (l>>1) ^ (l[0] ? 0xA001 : 0)。
  // 与 CoreMark `crcu8` 的逐位循环等价：crcu8(d,c) = (c>>8) ^ T[(c^d)&0xff]。
  function automatic logic [15:0] crc8_tab(input logic [7:0] x);
    logic [15:0] l;
    l = {8'd0, x};
    for (int i = 0; i < 8; i++)
      l = l[0] ? ((l >> 1) ^ 16'hA001) : (l >> 1);
    return l;
  endfunction

  always_comb begin
    // 默认赋值：所有中间量先给确定值，避免组合块内出现保持路径。
    // AUIPC：pc 按 VA_W 的符号位扩展到 64 位（不是零扩展）。高半区内核 VA
    // （0xFFFF_FF80_xxxx_xxxx）压缩成 39 位后 bit38=1，零扩展会把 auipc 结果
    // 写进低半区（0x0000_0000_7Fxx_xxxx）⇒ 后续解引用全部非 canonical ⇒
    // page fault。口径与 openpif_branch 的 `pcoff_v`（I-206）一致。
    pc_ext   = {{(64 - VA_W) {pc_i[VA_W-1]}}, pc_i};
    w32      = 32'd0;
    rot32    = 32'd0;
    a_zx32   = {32'd0, a_i[31:0]};
    b_mask   = 64'd1 << b_i[5:0];
    orc_b    = 64'd0;
    sh64     = b_i[5:0];
    nsh64    = 6'd0 - b_i[5:0];   // s=0 时仍为 0：rol/ror 自然退化为原值
    sh32     = b_i[4:0];
    nsh32    = 5'd0 - b_i[4:0];
    b_zero   = (b_i == 64'd0);
    ext_fld  = 64'd0;
    ext_up   = 7'd0;
    ext_ok   = 1'b0;
    result_o = 64'd0;

    // 位反序（纯连线）：bit j ← bit 63-j
    for (int i = 0; i < 64; i++) a_rev[i] = a_i[63 - i];

    // popcount 输入：cpop 直接计数；ctz/clz 用 ~v & (v-1)（v=0 → 全 1 → 64）。
    // *W 变体把输入对齐到 32 位口径（高 32 位置 0），结果天然落在 0..32。
    // clzw：clz32(a) = ctz32(rev32(a))，而 rev32(a[31:0]) = a_rev[63:32]。
    case (op_i)
      ALU_CPOPW: pc_in = {32'd0, a_i[31:0]};
      ALU_CTZ:   pc_in = ~a_i & (a_i - 64'd1);
      ALU_CTZW:  pc_in = {32'd0, ~a_i[31:0] & (a_i[31:0] - 32'd1)};
      ALU_CLZ:   pc_in = ~a_rev & (a_rev - 64'd1);
      ALU_CLZW:  pc_in = {32'd0, ~a_rev[63:32] & (a_rev[63:32] - 32'd1)};
      // ff0 = 从 bit63 起连续 1 的个数 = clz(~a) = ctz(bit_reverse(~a))，而
      // bit_reverse(~a) = ~a_rev ⇒ ctz 输入 = ~(~a_rev) & (~a_rev - 1)
      //                                   = a_rev & (~a_rev - 1)（全 1 → 64）。
      ALU_FF0:   pc_in = a_rev & (~a_rev - 64'd1);
      default:   pc_in = a_i;
    endcase
    pc_cnt = popcnt64(pc_in);

    unique case (op_i)
      // ---- 共享加法器的 12 个微操作（*W 已在 alu_res 里符号扩展）----------
      ALU_ADD, ALU_SUB, ALU_ADDW, ALU_SUBW, ALU_AUIPC,
      ALU_SH1ADD, ALU_SH2ADD, ALU_SH3ADD, ALU_ADD_UW,
      ALU_SH1ADD_UW, ALU_SH2ADD_UW, ALU_SH3ADD_UW: result_o = alu_res;

      ALU_SLL:   result_o = a_i << sh64;
      ALU_SRL:   result_o = a_i >> sh64;
      ALU_SRA:   result_o = $signed(a_i) >>> sh64;
      ALU_AND:   result_o = a_i & b_i;
      ALU_OR:    result_o = a_i | b_i;
      ALU_XOR:   result_o = a_i ^ b_i;
      ALU_SLT:   result_o = {{63{1'b0}}, ($signed(a_i) < $signed(b_i))};
      ALU_SLTU:  result_o = {{63{1'b0}}, (a_i < b_i)};
      ALU_LUI:   result_o = b_i;
      ALU_SLLW: begin
        w32 = a_i[31:0] << sh32;
        result_o = {{32{w32[31]}}, w32};
      end
      ALU_SRLW: begin
        w32 = a_i[31:0] >> sh32;
        result_o = {{32{w32[31]}}, w32};
      end
      ALU_SRAW: begin
        w32 = $signed(a_i[31:0]) >>> sh32;
        result_o = {{32{w32[31]}}, w32};
      end

      // ---- Zba（只有 slli.uw 不做加法，其余 8 条在上面的共享加法器里）------
      ALU_SLLI_UW:   result_o = a_zx32 << sh64;

      // ---- Zbb 逻辑 / 最值 / 扩展 ------------------------------------------
      ALU_ANDN:   result_o = a_i & ~b_i;
      ALU_ORN:    result_o = a_i | ~b_i;
      ALU_XNOR:   result_o = ~(a_i ^ b_i);
      ALU_MIN:    result_o = ($signed(a_i) < $signed(b_i)) ? a_i : b_i;
      ALU_MAX:    result_o = ($signed(a_i) > $signed(b_i)) ? a_i : b_i;
      ALU_MINU:   result_o = (a_i < b_i) ? a_i : b_i;
      ALU_MAXU:   result_o = (a_i > b_i) ? a_i : b_i;
      ALU_ZEXT_H: result_o = {48'd0, a_i[15:0]};
      ALU_SEXT_B: result_o = {{56{a_i[7]}}, a_i[7:0]};
      ALU_SEXT_H: result_o = {{48{a_i[15]}}, a_i[15:0]};

      // ---- Zbb 位计数（pc_cnt 的输入已按 op 选定）--------------------------
      // cpop 与 *W 变体的结果上界分别是 64 / 32，零扩展即为 RV64 语义。
      ALU_CPOP, ALU_CPOPW, ALU_CTZ, ALU_CTZW,
      ALU_CLZ, ALU_CLZW, ALU_FF0: result_o = {57'd0, pc_cnt};

      // ---- Zbb 字节序 / 旋转 ------------------------------------------------
      ALU_REV8: begin
        result_o = {a_i[7:0], a_i[15:8], a_i[23:16], a_i[31:24],
                    a_i[39:32], a_i[47:40], a_i[55:48], a_i[63:56]};
      end
      // CustBs `revw`：只逆序低 32 位，结果按 RV64 的字规则符号扩展
      // （isa.md §1.3 口径；高 32 位不是简单的零扩展）。
      ALU_REV8W: begin
        w32 = {a_i[7:0], a_i[15:8], a_i[23:16], a_i[31:24]};
        result_o = {{32{w32[31]}}, w32};
      end
      ALU_ORC_B: begin
        for (int i = 0; i < 8; i++)
          orc_b[i*8 +: 8] = (a_i[i*8 +: 8] != 8'd0) ? 8'hFF : 8'h00;
        result_o = orc_b;
      end
      // CustBs `tstnbz`：逐字节「源字节为 0 → 结果字节 0xff，否则 0x00」
      // （= `orc.b` 的逐位取反；两处编码互不相同，语义互为补集）。
      ALU_TSTNBZ: begin
        for (int i = 0; i < 8; i++)
          result_o[i*8 +: 8] = (a_i[i*8 +: 8] == 8'd0) ? 8'hFF : 8'h00;
      end
      // CustBs `ext`/`extu`：位段提取（imm1 = b[11:6] 高位号、imm2 = b[5:0]
      // 低位号）。空位段（imm1 < imm2）→ 0；否则取 rs1[imm1:imm2]，按 ext
      // 符号扩展 / extu 零扩展。宽度 1..64，故 ext_up = 64 - 宽度 ∈ 0..63。
      ALU_EXT, ALU_EXTU: begin
        ext_ok   = (b_i[11:6] >= b_i[5:0]);
        ext_fld  = a_i >> b_i[5:0];
        ext_up   = 7'd64 - ({1'b0, b_i[11:6]} + 7'd1 - {1'b0, b_i[5:0]});
        if (!ext_ok) begin
          result_o = 64'd0;
        end else if (op_i == ALU_EXT) begin
          result_o = $signed(ext_fld << ext_up) >>> ext_up;
        end else begin
          result_o = (ext_fld << ext_up) >> ext_up;
        end
      end
      ALU_ROL:  result_o = (a_i << sh64) | (a_i >> nsh64);   // sh=0 → 原值
      ALU_ROR:  result_o = (a_i >> sh64) | (a_i << nsh64);
      ALU_ROLW: begin
        rot32    = (a_i[31:0] << sh32) | (a_i[31:0] >> nsh32);
        result_o = {{32{rot32[31]}}, rot32};
      end
      ALU_RORW: begin
        rot32    = (a_i[31:0] >> sh32) | (a_i[31:0] << nsh32);
        result_o = {{32{rot32[31]}}, rot32};
      end

      // ---- Zbs 单比特（B 口既是 rs2 也是立即数）-----------------------------
      ALU_BSET: result_o = a_i | b_mask;
      ALU_BCLR: result_o = a_i & ~b_mask;
      ALU_BINV: result_o = a_i ^ b_mask;
      ALU_BEXT: result_o = (a_i >> sh64) & 64'd1;

      // ---- Zicond -----------------------------------------------------------
      ALU_CZERO_EQZ: result_o = b_zero ? 64'd0 : a_i;
      ALU_CZERO_NEZ: result_o = b_zero ? a_i : 64'd0;

      // ---- 自研 th.crcu8（t/crcu8）----------------------------------------
      // rd = (rs1 >> 8) ^ zext16(T[rs1[7:0] ^ rs2[7:0]])。
      // 注意口径：(rs1>>8) 是 64 位移位，rs1[63:16] 原样透传到 rd[55:8]，
      // 不做 16 位截断（架构定义如此，定向用例钉死）。
      ALU_CRCU8: result_o = (a_i >> 8) ^ {48'd0, crc8_tab(a_i[7:0] ^ b_i[7:0])};
    endcase
  end

`ifndef SYNTHESIS
  // 未定义微操作码不得静默退化为任何算术结果：仿真期显式报错（X 不报）。
  always_comb begin
    if (!$isunknown(op_i)) begin
      case (op_i)
        ALU_ADD, ALU_SUB, ALU_SLL, ALU_SRL, ALU_SRA, ALU_AND, ALU_OR, ALU_XOR,
        ALU_SLT, ALU_SLTU, ALU_LUI, ALU_AUIPC, ALU_ADDW, ALU_SUBW, ALU_SLLW,
        ALU_SRLW, ALU_SRAW, ALU_SH1ADD, ALU_SH2ADD, ALU_SH3ADD, ALU_ADD_UW,
        ALU_SLLI_UW, ALU_SH1ADD_UW, ALU_SH2ADD_UW, ALU_SH3ADD_UW, ALU_ANDN,
        ALU_ORN, ALU_XNOR, ALU_MIN, ALU_MAX, ALU_MINU, ALU_MAXU, ALU_ZEXT_H,
        ALU_SEXT_B, ALU_SEXT_H, ALU_CPOP, ALU_CPOPW, ALU_CTZ, ALU_CTZW,
        ALU_CLZ, ALU_CLZW, ALU_REV8, ALU_ORC_B, ALU_ROL, ALU_ROLW, ALU_ROR,
        ALU_RORW, ALU_BSET, ALU_BCLR, ALU_BINV, ALU_BEXT, ALU_CZERO_EQZ,
        ALU_CZERO_NEZ, ALU_REV8W, ALU_FF0, ALU_EXT, ALU_EXTU, ALU_TSTNBZ,
        ALU_CRCU8: ;
        default: $error("openpif_alu: undefined alu_op %0d", op_i);
      endcase
    end
  end
`endif

endmodule
