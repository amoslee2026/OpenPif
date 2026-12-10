// @@GENERATED_BANNER@@
// openpif_sram_l1i_tag_bb.sv — L1I tag 阵列（1024 项 × 28 bit + parity）
//
// 职责
//   L1I 的 tag 体：128 set × 8 way 展开为 1024 项，每项 `{tag[26:0], valid}`。
//   与 4 bank 数据阵列共用地址 {way[2:0], set[6:0]}，F2 读 tag、F3 用数据。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1），失效靠 fence.i/CMO 的硬件 invalidate。
//
// 固定参数（与 sram_inventory.json 的 L1I_TAG 行一致）
//   DEPTH=1024、WIDTH=28、1R1W、RDLAT=1、整字写（MASK_GRAN=WIDTH）、parity 1 位（CHK_GRAN=28）。
//
// 关键不变量
//   I-1 tag 只比物理地址：`tag` = PA[39:13]（27 bit，含别名位 PA[12] 的覆盖由 set 选择完成，
//       frontend.md §3）；本阵列不做比较，比较在 openpif_l1i 内完成。
//   I-2 `valid` 在项内，写无效只需整项写 `{tag, 1'b0}`；不提供按位清零端口。
//   I-3 `way_pred` 是**每组** 3 bit 元数据（128 组），不在本阵列内，见 inventory 的 notes。
//   I-4 Q 保持：`rd_en_i=0` 时 `rd_data_o` 不变。
//
// @spec-ref spec/design/microarch/frontend.md §3（tag 27 bit、parity 粒度 28 bit）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-01（L1 I-Cache TAG RAM）
// @agent-caution 本阵列不含 way 级 LRU/way_pred；若把这些元数据并入 tag 项，必须同步改
//   frontend.md §3 与 inventory，否则综合面积与文档口径不一致。

module openpif_sram_l1i_tag_bb (
    input  logic         clk_i,
    input  logic         rd_en_i,
    input  logic [9:0]   rd_addr_i,      // {way[2:0], set[6:0]}
    output logic [27:0]  rd_data_o,      // {tag[26:0], valid}
    input  logic         wr_en_i,
    input  logic [9:0]   wr_addr_i,
    input  logic [27:0]  wr_data_i,
    input  logic         wr_strb_i,      // 整项写：1 = 覆盖整项
    output logic [0:0]   chk_rd_o,
    output logic         chk_err_o,
    input  logic         chk_err_i,
    input  logic [27:0]  bit_flip_i,
    input  logic [0:0]   chk_wr_i
);

  // ---- 单阵列：1024 × 28，内部生成 1 位 even parity -------------------------------
  openpif_sram_bb #(
        .DEPTH    (1024),
        .WIDTH    (28),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(28),
        .CHK_MODE (1),
        .CHK_GRAN (28),
        .EXT_CHK_W(0),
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
      .wr_chk_i    (chk_wr_i)
  );

endmodule
