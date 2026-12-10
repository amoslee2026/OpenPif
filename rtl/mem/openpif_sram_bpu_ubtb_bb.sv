// @@GENERATED_BANNER@@
// openpif_sram_bpu_ubtb_bb.sv — uBTB 快预测阵列（4 bank × 64 组 × 4 槽 × 73 bit，flop 阵列）
//
// 职责
//   F1 零气泡快预测表：1024 项 = 4 bank × 64 组 × 4 槽，bank = `pc[5:4]`，组索引 `pc[11:6]`，
//   项宽 73 bit = valid 1 + tag 27（pc[38:12]）+ target 38（VA[38:1]）+ btype 2 + ctr 2 + off 3。
//   S4：每 16 B 块登记**最多四条** taken 分支（槽 0..3），每槽一个独立 1R1W 阵列 —— 写一槽
//   不连带重写另一槽，所以训练写仍是整项盲写（不需要读改写）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口；清理走 `MCOR.L0BTB_INV`（bpu.md §10）。
//
// 固定参数（与 sram_inventory.json 的 BPU_UBTB 行一致）
//   DEPTH=64、WIDTH=73、1R1W、**RDLAT=0**（flop 阵列，F1 同拍出数）、整项写、无校验位。
//
// 关键不变量
//   I-1 RDLAT=0：F1 索引当拍即得 target，用于零气泡改道；消费方不得跨拍复用。
//   I-2 写旁路**关闭**：SUQ 写与 F1 读同址时，读旧值只损失一次零气泡资格（F3 兜底），
//       与 bpu.md §5.1 的「冲突只丢零气泡」一致。
//   I-3 每 block 独占一个 bank，四块并行读互不争用。
//
// @spec-ref spec/design/microarch/bpu.md §2.3（uBTB 18,688 bit / 73 bit 项）、§5.1
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-17（BTB 家族对照）
// @agent-caution uBTB 是 flop 阵列：若为面积改 SRAM 宏，F1 的零气泡路径会多 1 拍，
//   必须同步改 bpu.md §4 的时序表与 MISPREDICT_PENALTY 论证。

module openpif_sram_bpu_ubtb_bb
  import openpif_bpu_pkg::*;
(
    input  logic                          clk_i,
    // 读口：[bank][slot]（slot 维宽 = BPU_UBTB_SLOTS）
    input  logic [3:0][BPU_UBTB_SLOTS-1:0]  rd_en_i,
    input  logic [3:0][5:0]    rd_addr_i,     // 组索引（pc[11:6]）
    output logic [3:0][BPU_UBTB_SLOTS-1:0][72:0]  rd_data_o,
    input  logic [3:0][BPU_UBTB_SLOTS-1:0][72:0]  bit_flip_i,
    // 写口：[bank][slot]（各槽可写不同组）
    input  logic [3:0][BPU_UBTB_SLOTS-1:0]  wr_en_i,
    input  logic [3:0][BPU_UBTB_SLOTS-1:0][5:0] wr_addr_i,
    input  logic [3:0][BPU_UBTB_SLOTS-1:0][72:0]  wr_data_i
);

  // ---- 4 bank × BPU_UBTB_SLOTS 个 flop 阵列（每槽一个独立 1R1W），读延迟 0 -------
  for (genvar b = 0; b < 4; b = b + 1) begin : g_bank
    for (genvar s = 0; s < BPU_UBTB_SLOTS; s = s + 1) begin : g_slot
      // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
      /* verilator lint_off PINCONNECTEMPTY */
      openpif_sram_bb #(
        .DEPTH    (64),
        .WIDTH    (73),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(73),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
      ) u_slot (
          .clk_i       (clk_i),
          .rd_en_i     (rd_en_i[b][s]),
          .rd_addr_i   ({rd_addr_i[b]}),
          .rd_data_o   (rd_data_o[b][s]),
          .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (bit_flip_i[b][s]),
          .wr_en_i     (wr_en_i[b][s]),
          .wr_addr_i   (wr_addr_i[b][s]),
          .wr_data_i   (wr_data_i[b][s]),
          .wr_strb_i   (1'b1),
          .wr_chk_i    (1'b0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end
  end

endmodule
