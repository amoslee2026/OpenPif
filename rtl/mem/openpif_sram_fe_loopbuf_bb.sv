// @@GENERATED_BANNER@@
// openpif_sram_fe_loopbuf_bb.sv — 循环缓冲阵列（128 × 113，6W / 8R，flop 阵列）
//
// 职责
//   D1 影子填充按 6 项/拍写入；命中时 F1/D1 按 8 uop/拍读出（frontend.md §6）。
//   项宽 113 bit = pc 39（VA[38:0]）+ inst 32 + len 2 + next_pc 39 + is_branch 1。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。`armed` / `entry_valid_q` 在 `openpif_loopbuf` 内，
//   复位与 invalidate 只清这些状态，不写阵列（logic_implementation_guideline.md §2）。
//
// 固定参数（与 sram_inventory.json 的 FE_LOOPBUF 行一致）
//   DEPTH=128、WIDTH=113、6W/8R、**RDLAT=0**（flop 阵列，同拍出数）、整字写、无校验位。
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[p]=0` 的口输出 0（未选通）。
//   I-2 整字写：`wr_strb` 恒全 1；填充取消靠拉低 `wr_en_i[p]`。
//   I-3 写优先读**关闭**：同拍同址读返回旧值。填充期间 `armed=0`，读出被上层屏蔽；
//       arm 之后的读不会与填充同拍同址。
//   I-4 多写口同址同拍按写口编号大者胜（模型 I-4）；填充地址按程序序递增、互不相同。
//   I-5 项内字段排布由前端决定，本包装只搬 113 bit，不解码字段。
//
// @spec-ref spec/design/microarch/frontend.md §6（128 uop / 6 写 8 读 / 113 bit 项）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 8 个读口 + 128 项的触发器阵列面积显著；若改宏必须先论证
//   frontend.md §6 的 8 uop/拍供数带宽与命中旁路时序。

module openpif_sram_fe_loopbuf_bb (
    input  logic                  clk_i,
    // 读口（8）：命中时 8 uop/拍
    input  logic [7:0]            rd_en_i,
    input  logic [7:0][6:0]       rd_addr_i,       // LOOP_IDX_W = clog2(128) = 7
    output logic [7:0][112:0]     rd_data_o,
    input  logic [7:0][112:0]     bit_flip_i,
    // 写口（CORE_WIDTH，随取指宽度参数化）：D1 影子填充
    input  logic [5:0]            wr_en_i,
    input  logic [5:0][6:0]       wr_addr_i,
    input  logic [5:0][112:0]     wr_data_i
);

  // ---- 单 flop 阵列：8 组合读 + 6 同步写 --------------------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (128),
        .WIDTH    (113),
        .RD_PORTS (8),
        .WR_PORTS (6),
        .RDLAT    (0),
        .MASK_GRAN(113),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_loopbuf (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
