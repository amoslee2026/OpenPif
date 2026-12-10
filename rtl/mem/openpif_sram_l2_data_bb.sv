// @@GENERATED_BANNER@@
// openpif_sram_l2_data_bb.sv — L2 数据阵列（2 bank × 8192 项 × 512 bit，1R1W，RDLAT=2）
//
// 职责
//   L2 的 1 MB 数据体：1024 set × 16 way × 64 B，按 `PA[6]` 分 2 个 bank，
//   每 bank 512 set × 16 way = 8192 项，每项 512 bit（4×128 bit micro-block）。
//   两 bank 可各接受一笔访问（L2 峰值 2 line/cycle，l2_bus.md §4）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1），复位后由 L2 INIT FSM 逐 way 无效化。
//
// 固定参数（与 sram_inventory.json 的 L2_DATA 行一致）
//   DEPTH=8192/bank、WIDTH=512、1R1W/bank、RDLAT=2（宏 2 拍访问；`L2_DATA_LAT=3` 的
//   剩余 1 拍是 `L2_DATA_SETUP_FLOP` 与输出/ECC 寄存器，属 `openpif_l2_data_bank`）、
//   MASK_GRAN=8（字节写 striping）、SEC-DED 每 64 bit 8 位 → 每行 64 位校验（EXT_CHK_W=64）。
//
// 关键不变量
//   I-1 每个 bank 一个读口/写口；**同拍两个请求必须落在不同 bank**（bank = PA[6]），
//       同 bank 冲突由 `openpif_l2_arb` 在 L0 重放，本 wrapper 不做仲裁。
//   I-2 读延迟 2 拍：请求拍寄存地址，下一拍出数；消费方用 `L2_TAG_LAT`/`L2_DATA_LAT` 对齐。
//   I-3 写回以 4×128 bit beat 进行（l2_bus.md §5），`wr_strb_i` 按字节给出。
//   I-4 ECC 编解码在 `openpif_l2_ecc` 内；本 wrapper 只保证校验位与数据同 item 存取。
//
// @spec-ref spec/design/microarch/l2_bus.md §4（2 bank / 4×128 bit micro-block / 512 b 行宽）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-06（L2 DATA RAM）
// @agent-caution `L2_KB` 可配到 8 MB：改容量必须同时改本 wrapper 的 DEPTH 与 inventory，
//   并重跑 l2_bus.md §5 的 10 拍命中预算核对，否则延迟假设与文档脱节。

module openpif_sram_l2_data_bb (
    input  logic               clk_i,
    // 读口（每 bank 一个）
    input  logic [1:0]         rd_en_i,
    input  logic [1:0][12:0]   rd_addr_i,        // {way[3:0], set[8:0]}
    output logic [1:0][511:0]  rd_data_o,
    output logic [1:0][63:0]   chk_rd_o,
    output logic [1:0]         chk_err_o,
    input  logic [1:0]         chk_err_i,
    input  logic [1:0][511:0]  bit_flip_i,
    // 写口（每 bank 一个）
    input  logic [1:0]         wr_en_i,
    input  logic [1:0][12:0]   wr_addr_i,
    input  logic [1:0][511:0]  wr_data_i,
    input  logic [1:0][63:0]   wr_strb_i,
    input  logic [1:0][63:0]   chk_wr_i
);

  // ---- bank 组：每 bank 独立 1R1W，深层 8192、宽 512，2 拍读 ----------------------
  for (genvar b = 0; b < 2; b = b + 1) begin : g_bank
    openpif_sram_bb #(
        .DEPTH    (8192),
        .WIDTH    (512),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (2),
        .MASK_GRAN(8),
        .CHK_MODE (2),
        .CHK_GRAN (64),
        .EXT_CHK_W(64),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_bank (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i[b]),
        .rd_addr_i   ({rd_addr_i[b]}),
        .rd_data_o   (rd_data_o[b]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (chk_rd_o[b]),
        .rd_chk_err_o(chk_err_o[b]),
        .rd_chk_err_i(chk_err_i[b]),
        .rd_flip_i   (bit_flip_i[b]),
        .wr_en_i     (wr_en_i[b]),
        .wr_addr_i   ({wr_addr_i[b]}),
        .wr_data_i   (wr_data_i[b]),
        .wr_strb_i   (wr_strb_i[b]),
        .wr_chk_i    (chk_wr_i[b])
    );
  end

endmodule
