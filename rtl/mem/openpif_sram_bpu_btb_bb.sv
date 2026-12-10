// @@GENERATED_BANNER@@
// openpif_sram_bpu_btb_bb.sv — FTB/BTB 目标阵列（4 bank × 2 way × 512 组 × 115 bit）
//
// 职责
//   FTB/BTB 的目标体：4096 项 = 4 bank × 512 组 × 2 路，bank = `pc[5:4]`，
//   组索引 `pc[14:6]`，tag `pc[38:15]`。每项描述一个 16 B 块内至多 2 条 taken 分支
//   （slot0.off < slot1.off），项宽 115 bit = valid 1 + tag 24 + 2×45。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口；清理走 `MCOR.BTB_INV`（每拍每 bank 1 组，512 拍，
//   bpu.md §6）。
//
// 固定参数（与 sram_inventory.json 的 BPU_BTB 行一致）
//   DEPTH=512、WIDTH=115、1R1W、RDLAT=1（F2 读、F3 槽比较）、整项写、无校验位、
//   `WR_BYPASS=1`（SUQ 训练与 F2 读同址时要看到新目标）。
//
// 关键不变量
//   I-1 每 bank 每拍 1 读 1 写；四块并行访问各自 bank，互不争用（bpu.md §5.2）。
//   I-2 槽位按 `off` 升序排列；第 3 条 taken 分支不预测（由 E1 校正），本 wrapper 不解释槽位。
//   I-3 `bit_flip_i` 只翻转读出值，用于目标预测的故障注入。
//
// @spec-ref spec/design/microarch/bpu.md §2.3（FTB 471,040 bit / 115 bit 项）、§5.2
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-17（BTB 对照）
// @agent-caution FTB 每 bank 2 路是**两个独立阵列**（不是 1 个 2R 阵列）：若合并成双口宏，
//   面积/时序与 bpu.md §2.3 的「8 个单端口阵列」口径不符，综合面积估算会失真。

module openpif_sram_bpu_btb_bb (
    input  logic                      clk_i,
    // 读口：[bank][way]
    input  logic [3:0]                rd_en_i,
    input  logic [3:0][8:0]           rd_addr_i,      // 组索引 pc[14:6]
    output logic [3:0][1:0][114:0]    rd_data_o,
    // I-310：预寄存组合读出（RDLAT=1 输出寄存器之前的原始读数，读出同拍可见）。
    // 仅供 BTB way_hit 的 F2 预比较消费；其余消费者禁止使用。
    output logic [3:0][1:0][114:0]    rd_data_pre_o,
    input  logic [3:0][1:0][114:0]    bit_flip_i,
    // 写口：[bank][way]
    input  logic [3:0][1:0]           wr_en_i,
    input  logic [3:0][8:0]           wr_addr_i,
    input  logic [3:0][1:0][114:0]    wr_data_i
);

  // ---- 8 个 1R1W 阵列：4 bank × 2 way ------------------------------------------
  for (genvar b = 0; b < 4; b = b + 1) begin : g_bank
    for (genvar w = 0; w < 2; w = w + 1) begin : g_way
      // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
      /* verilator lint_off PINCONNECTEMPTY */
      openpif_sram_bb #(
        .DEPTH    (512),
        .WIDTH    (115),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(115),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b1),
        .INIT_ZERO(1'b1)
      ) u_way (
          .clk_i       (clk_i),
          .rd_en_i     (rd_en_i[b]),
          .rd_addr_i   ({rd_addr_i[b]}),
          .rd_data_o   (rd_data_o[b][w]),
          .rd_data_pre_o(rd_data_pre_o[b][w]),
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (bit_flip_i[b][w]),
          .wr_en_i     (wr_en_i[b][w]),
          .wr_addr_i   ({wr_addr_i[b]}),
          .wr_data_i   (wr_data_i[b][w]),
          .wr_strb_i   (1'b1),
          .wr_chk_i    (1'b0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end
  end

endmodule
