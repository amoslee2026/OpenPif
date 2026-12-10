// openpif_l1d_ecc.sv — L1D SEC-DED（32 bit 数据 + 7 bit 校验）编解码
//
// 职责
//   1) `enc_*`：写阵列前生成校验位（fill 写入、store 合并写入、tag 写入）；
//   2) `dec_*`：读阵列后按 syndrome 纠正 1 bit 错、检出 2 bit 错（memory.md §5、
//      spec/ip/ecc.md §1：L1D TAG 32/7、DATA 每 32 bit 一个码）。
//
// 码制
//   扩展 Hamming（SECDED）：码字位置 1..38，2 的幂（1,2,4,8,16,32）为 6 个 Hamming
//   校验位，其余 3,5..38 依次承载数据 bit 0..31，第 7 位是整体奇偶（overall parity）。
//   syndrome == 0 且整体奇偶错 → 仅整体奇偶位错（可纠正，数据不变）；
//   syndrome != 0 且整体奇偶错 → 单 bit 错，按 syndrome 定位纠正；
//   syndrome != 0 且整体奇偶对 → 双 bit 错（不可纠正）。
//   校验位排列 `[6:0] = {overall, c5..c0}`，与 `rtl/mem` 的 EXT_CHK_W=7 端口一致。
//
// 时钟 / 复位
//   纯组合，无时钟无复位。
//
// 关键不变量
//   I-1 `CHUNKS` 个 32 bit 码字彼此独立（L1D data 一行 16 个码，本模块按 4 个/16 B 组织）；
//   I-2 纠错只改 `dec_data_o`，不改校验位；写回纠正值时调用方必须重新编码；
//   I-3 不可纠正错误时 `dec_data_o` 原样返回（调用方必须置 poison / 丢弃该数据）。
//
// @spec-ref spec/design/microarch/memory.md §5（L1D ECC 粒度 32/7、1 bit 纠正、2 bit 置 poison）
// @spec-ref spec/ip/ecc.md §1（RAMID 2 = L1D TAG、RAMID 3 = L1D DATA）
// @spec-ref rtl/mem/openpif_sram_l1d_data.sv（EXT_CHK_W=28 = 4 码 × 7）
// @agent-caution 3 bit 及以上错误可能被误判成 1 bit 错（SEC-DED 能力边界，ecc.md E-U7）。

module openpif_l1d_ecc
  import openpif_params_pkg::*;
#(
    parameter int CHUNKS = 4
) (
    // 编码（写侧）
    input  logic [CHUNKS-1:0][31:0] enc_data_i,
    output logic [CHUNKS-1:0][6:0]  enc_chk_o,
    // 解码（读侧）
    input  logic [CHUNKS-1:0][31:0] dec_data_i,
    input  logic [CHUNKS-1:0][6:0]  dec_chk_i,
    output logic [CHUNKS-1:0][31:0] dec_data_o,
    output logic [CHUNKS-1:0]       dec_corr_o,
    output logic [CHUNKS-1:0]       dec_uncorr_o
);


  localparam int CHK_W = 7;

  // 位置 3..38 中数据 bit k 的映射（构造期常量）：
  //   k = 0..31 → 位置 3,5,6,7,9..15,17..31,33..38。
  // ENC_Mj 只保留"位置 p 的 bit j 为 1"的那些数据 bit，故 c[j] = ^(d & ENC_Mj)。
  localparam logic [31:0] ENC_M0 = 32'h56aa_ad5b;
  localparam logic [31:0] ENC_M1 = 32'h9b33_366d;
  localparam logic [31:0] ENC_M2 = 32'he3c3_c78e;
  localparam logic [31:0] ENC_M3 = 32'h03fc_07f0;
  localparam logic [31:0] ENC_M4 = 32'h03ff_f800;
  localparam logic [31:0] ENC_M5 = 32'hfc00_0000;

  // syndrome → 数据翻转掩码（常量表）。落在 Hamming 校验位（1,2,4,8,16,32）或
  // 超出码字位置（39..63）时掩码为 0：数据不变，仍报可纠正。
  function automatic logic [31:0] flip_mask(input logic [5:0] s);
    case (s)
      6'd3 : flip_mask = 32'h0000_0001;
      6'd5 : flip_mask = 32'h0000_0002;
      6'd6 : flip_mask = 32'h0000_0004;
      6'd7 : flip_mask = 32'h0000_0008;
      6'd9 : flip_mask = 32'h0000_0010;
      6'd10: flip_mask = 32'h0000_0020;
      6'd11: flip_mask = 32'h0000_0040;
      6'd12: flip_mask = 32'h0000_0080;
      6'd13: flip_mask = 32'h0000_0100;
      6'd14: flip_mask = 32'h0000_0200;
      6'd15: flip_mask = 32'h0000_0400;
      6'd17: flip_mask = 32'h0000_0800;
      6'd18: flip_mask = 32'h0000_1000;
      6'd19: flip_mask = 32'h0000_2000;
      6'd20: flip_mask = 32'h0000_4000;
      6'd21: flip_mask = 32'h0000_8000;
      6'd22: flip_mask = 32'h0001_0000;
      6'd23: flip_mask = 32'h0002_0000;
      6'd24: flip_mask = 32'h0004_0000;
      6'd25: flip_mask = 32'h0008_0000;
      6'd26: flip_mask = 32'h0010_0000;
      6'd27: flip_mask = 32'h0020_0000;
      6'd28: flip_mask = 32'h0040_0000;
      6'd29: flip_mask = 32'h0080_0000;
      6'd30: flip_mask = 32'h0100_0000;
      6'd31: flip_mask = 32'h0200_0000;
      6'd33: flip_mask = 32'h0400_0000;
      6'd34: flip_mask = 32'h0800_0000;
      6'd35: flip_mask = 32'h1000_0000;
      6'd36: flip_mask = 32'h2000_0000;
      6'd37: flip_mask = 32'h4000_0000;
      6'd38: flip_mask = 32'h8000_0000;
      default: flip_mask = 32'h0000_0000;
    endcase
  endfunction

  // 编码：c[j] = 位置 bit j 为 1 的数据位异或；bit6 = 整体奇偶
  function automatic logic [CHK_W-1:0] enc32(input logic [31:0] d);
    logic [5:0] c;
    c[0] = ^(d & ENC_M0);
    c[1] = ^(d & ENC_M1);
    c[2] = ^(d & ENC_M2);
    c[3] = ^(d & ENC_M3);
    c[4] = ^(d & ENC_M4);
    c[5] = ^(d & ENC_M5);
    return {(^d) ^ (^c), c};
  endfunction

  // 解码：输出纠正后的数据；corr/uncorr 见模块头
  function automatic logic [31:0] dec32(input logic [31:0] d,
                                        input logic [CHK_W-1:0] chk,
                                        output logic corr,
                                        output logic uncorr);
    logic [5:0]  s;
    logic        par;
    logic [31:0] dc;
    s[0]  = (^(d & ENC_M0)) ^ chk[0];
    s[1]  = (^(d & ENC_M1)) ^ chk[1];
    s[2]  = (^(d & ENC_M2)) ^ chk[2];
    s[3]  = (^(d & ENC_M3)) ^ chk[3];
    s[4]  = (^(d & ENC_M4)) ^ chk[4];
    s[5]  = (^(d & ENC_M5)) ^ chk[5];
    par   = (^d) ^ (^chk);
    dc    = d;
    corr   = 1'b0;
    uncorr = 1'b0;
    if (s == 6'd0) begin
      // 数据与 Hamming 校验一致：只有整体奇偶位可能错（可纠正，数据不变）
      corr = par;
    end else if (!par) begin
      // 整体奇偶对但 syndrome 非零：偶数个 bit 错（双 bit，不可纠正）
      uncorr = 1'b1;
    end else begin
      // 单 bit 错：按 syndrome 查常量表定位（若落在校验位上，掩码为 0）
      corr = 1'b1;
      dc   = d ^ flip_mask(s);
    end
    return dc;
  endfunction

  for (genvar g = 0; g < CHUNKS; g++) begin : g_chunk
`ifdef QY_ECC_BYPASS
    // SIM-only 性能旁路：不参与综合；签核/CRC 运行必须不定义该宏。
    assign enc_chk_o[g] = {7{^{enc_data_i[g]} & 1'b0}};
    always_comb begin
      dec_data_o[g]   = dec_data_i[g] ^ {32{^{dec_chk_i[g]} & 1'b0}};
      dec_corr_o[g]   = 1'b0;
      dec_uncorr_o[g] = 1'b0;
    end
`else
    assign enc_chk_o[g] = enc32(enc_data_i[g]);

    always_comb begin
      logic corr;
      logic uncorr;
      dec_data_o[g]   = dec32(dec_data_i[g], dec_chk_i[g], corr, uncorr);
      dec_corr_o[g]   = corr;
      dec_uncorr_o[g] = uncorr;
    end
`endif
  end

endmodule
