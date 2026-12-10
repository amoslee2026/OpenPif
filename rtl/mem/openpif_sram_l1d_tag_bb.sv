// @@GENERATED_BANNER@@
// openpif_sram_l1d_tag_bb.sv — L1D tag 阵列（1024 项 × 32 bit + SEC-DED 钩子）
//
// 职责
//   L1D 的 tag 体：128 set × 8 way 展开为 1024 项，每项 32 bit 载荷
//   `{tag[27:0], state[1:0], dirty, lock}`；tag = PA[39:12]（**必须**含 PA[12]，
//   否则 VIPT 别名判定会假命中，memory.md §5）。SEC-DED 7 bit 由外部编解码器存取。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1），复位后由硬件 invalidate 清空。
//
// 固定参数（与 sram_inventory.json 的 L1D_TAG 行一致）
//   DEPTH=1024、WIDTH=32、1R1W、RDLAT=1、整项写、EXT_CHK_W=7（每 32 bit 载荷 7 位 SEC-DED）。
//
// 关键不变量
//   I-1 `state` 为 MESI 2 bit；`lock` 供 AMO RMW 期间禁替换（memory.md §8）。
//   I-2 tag 与 data 阵列同址同拍读，tag 比较在 E2、数据在 M1；本阵列只存储不比较。
//   I-3 SEC-DED 纠错在 `openpif_l1d_ecc` 内：2 bit 错必须回写 poison，本 wrapper 不做判决。
//   I-4 Q 保持：`rd_en_i=0` 时 `rd_data_o` 不变。
//
// @spec-ref spec/design/microarch/memory.md §5（tag 28 bit 含 PA[12]、SEC-DED 32/7）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-03（L1 D-Cache TAG RAM）
// @agent-caution params_pkg 的 `L1D_TAG_W=27` 只是「set 选择后的 tag 字段宽度」；
//   本阵列存 28 bit（含 PA[12]），两者的差异是 VIPT 别名的必要条件，不得为了对齐参数而裁掉 PA[12]。

module openpif_sram_l1d_tag_bb (
    input  logic         clk_i,
    input  logic         rd_en_i,
    input  logic [9:0]   rd_addr_i,      // {way[2:0], set[6:0]}
    output logic [31:0]  rd_data_o,      // {tag[27:0], state[1:0], dirty, lock}
    output logic [6:0]   chk_rd_o,
    output logic         chk_err_o,
    input  logic         chk_err_i,
    input  logic [31:0]  bit_flip_i,
    input  logic         wr_en_i,
    input  logic [9:0]   wr_addr_i,
    input  logic [31:0]  wr_data_i,
    input  logic         wr_strb_i,      // 整项写
    input  logic [6:0]   wr_chk_i
);

  // ---- 单阵列 1024 × 32 + 7 bit 外部 SEC-DED ------------------------------------
  openpif_sram_bb #(
        .DEPTH    (1024),
        .WIDTH    (32),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(32),
        .CHK_MODE (2),
        .CHK_GRAN (32),
        .EXT_CHK_W(7),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_tag (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   ({rd_addr_i}),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (chk_rd_o),
      .rd_chk_err_o(chk_err_o),
      .rd_chk_err_i(chk_err_i),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   ({wr_addr_i}),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   (wr_strb_i),
      .wr_chk_i    (wr_chk_i)
  );

endmodule
