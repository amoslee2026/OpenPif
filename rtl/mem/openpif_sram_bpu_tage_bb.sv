// @@GENERATED_BANNER@@
// openpif_sram_bpu_tage_bb.sv — TAGE tagged 表阵列（4 表 × 4 bank × 512 项 × 14 bit）
//
// 职责
//   TAGE 的 4 张 tagged 表（T1..T4），每张按 fetch 位置拆 4 个 bank（`pc[5:4]`），
//   bank 内 512 项（`pc` 索引 9 位），项宽 14 bit = tag 10 + ctr 3 + u 1。
//   合计 4×4×512×14 = 114,688 bit（bpu.md §2.2）；`T0` 基表见 openpif_sram_bpu_t0。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——TAGE 靠 `MCOR.BHT_INV`/硬件路径清空，
//   未初始化读为 X 按 miss 处理（spec/ip/sram_list.md §1.1、U-13）。
//
// 固定参数（与 sram_inventory.json 的 BPU_TAGE 行一致）
//   DEPTH=512、WIDTH=14、1R1W、RDLAT=1（F2 读、F3 比较）、整项写、
//   `WR_BYPASS=1`：E1+1 训练与 F2 读可能同址，写旁路保证预测看到新计数器（bpu.md §5.3）。
//
// 关键不变量
//   I-1 每拍最多 4 次读（四块各一次）与 4 次写（四块各一次）；表与 block 的组合互不争用。
//   I-2 读写同址时 `WR_BYPASS=1` 返回新值——这是 TAGE 训练后立刻复用所需，不得关闭。
//   I-3 计数字段语义由 `openpif_bpu_tage` 解释（ctr≥4 判 taken、u 位决定分配/老化）；
//       本 wrapper 只存储，不做饱和/分配。
//   I-4 表项无校验位：TAGE 的软错后果是预测精度下降（可自愈），不设 ECC（bpu.md §2.3）。
//
// @spec-ref spec/design/microarch/bpu.md §2.2（表几何）、§5.3（读写同址写旁路）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-16（BHT 对照；本设计以 TAGE 取代 BI-MODE BHT）
// @agent-caution 16 个阵列（4 表 × 4 bank）必须分别例化：若为省面积把 4 block 合成一个
//   bank，F2 的四块并行读会退化成仲裁，直接违背 bpu.md §4 的 F3 定案时序。

module openpif_sram_bpu_tage_bb (
    input  logic                    clk_i,
    // 读口：[表][block]
    input  logic [3:0][3:0]         rd_en_i,
    input  logic [3:0][3:0][8:0]    rd_addr_i,
    output logic [3:0][3:0][13:0]   rd_data_o,
    input  logic [3:0][3:0][13:0]   bit_flip_i,
    // 写口：[表][block]
    input  logic [3:0][3:0]         wr_en_i,
    input  logic [3:0][3:0][8:0]    wr_addr_i,
    input  logic [3:0][3:0][13:0]   wr_data_i
);

  // ---- 16 个 1R1W 阵列：t = tagged 表号（T1..T4），b = block 号（A..D）-------------
  for (genvar t = 0; t < 4; t = t + 1) begin : g_table
    for (genvar b = 0; b < 4; b = b + 1) begin : g_blk
      // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空（见 sram_inventory.json）。
      /* verilator lint_off PINCONNECTEMPTY */
      openpif_sram_bb #(
        .DEPTH    (512),
        .WIDTH    (14),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(14),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b1),
        .INIT_ZERO(1'b1)
      ) u_tage (
          .clk_i       (clk_i),
          .rd_en_i     (rd_en_i[t][b]),
          .rd_addr_i   ({rd_addr_i[t][b]}),
          .rd_data_o   (rd_data_o[t][b]),
          .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (bit_flip_i[t][b]),
          .wr_en_i     (wr_en_i[t][b]),
          .wr_addr_i   ({wr_addr_i[t][b]}),
          .wr_data_i   (wr_data_i[t][b]),
          .wr_strb_i   (1'b1),
          .wr_chk_i    (1'b0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end
  end

endmodule
