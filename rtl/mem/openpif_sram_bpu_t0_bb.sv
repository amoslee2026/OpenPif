// @@GENERATED_BANNER@@
// openpif_sram_bpu_t0_bb.sv — TAGE 基表 T0（4 bank × 1024 项 × 2 bit，flop 阵列）
//
// 职责
//   TAGE 的无 tag 基表：4096 项 × 2 bit 方向计数器，按 fetch 位置拆 4 bank（`pc[5:4]`），
//   bank 内 1024 项。任何 TAGE tagged 表未命中时由 T0 提供方向预测（bpu.md §5.3）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口；清理走 `MCOR.BHT_INV`（bpu.md §10）。
//
// 固定参数（与 sram_inventory.json 的 BPU_T0 行一致）
//   DEPTH=1024、WIDTH=2、1R1W、**RDLAT=0**（bpu.md §2.3：T0 用 flop 阵列、读延迟 0 拍）、
//   整项写、无校验位。
//
// 关键不变量
//   I-1 RDLAT=0 表示同拍组合出数：F1 索引、F1 末即可参与方向判定，不占 F2 寄存器。
//   I-2 写旁路**关闭**：T0 更新发生在 E1+1，而 F1 读的是下一取指组；同一地址的同拍
//       读写不存在正确性依赖，读旧值可接受（与 tagged 表的训练复用场景不同）。
//   I-3 计数器 2 bit 的饱和/翻转策略在 `openpif_bpu_tage` 内实现，本 wrapper 只存储。
//
// @spec-ref spec/design/microarch/bpu.md §2.2（T0 4096×2 = 8,192 bit）、§2.3（flop 阵列）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-16（BHT 对照）
// @agent-caution RDLAT=0 的阵列不得跨模块组合使用：消费方必须在同一拍采样，否则会引入
//   未声明的组合路径（logic_implementation_guideline.md §5）。

module openpif_sram_bpu_t0_bb (
    input  logic                 clk_i,
    input  logic [3:0]           rd_en_i,
    input  logic [3:0][9:0]      rd_addr_i,      // bank 内 {pc[11:6], ctr 低位索引}
    output logic [3:0][1:0]      rd_data_o,
    input  logic [3:0][1:0]      bit_flip_i,
    input  logic [3:0]           wr_en_i,
    input  logic [3:0][9:0]      wr_addr_i,
    input  logic [3:0][1:0]      wr_data_i
);

  // ---- 4 个 flop 阵列：每 block 独占一个 bank，读延迟 0 ---------------------------
  for (genvar b = 0; b < 4; b = b + 1) begin : g_bank
    // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
    /* verilator lint_off PINCONNECTEMPTY */
    openpif_sram_bb #(
        .DEPTH    (1024),
        .WIDTH    (2),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(2),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_t0 (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i[b]),
        .rd_addr_i   ({rd_addr_i[b]}),
        .rd_data_o   (rd_data_o[b]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
        .rd_chk_o    (),
        .rd_chk_err_o(),
        .rd_chk_err_i(1'b0),
        .rd_flip_i   (bit_flip_i[b]),
        .wr_en_i     (wr_en_i[b]),
        .wr_addr_i   ({wr_addr_i[b]}),
        .wr_data_i   (wr_data_i[b]),
        .wr_strb_i   (1'b1),
        .wr_chk_i    (1'b0)
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end

endmodule
