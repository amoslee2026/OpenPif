// @@GENERATED_BANNER@@
// openpif_sram_bpu_ittage_bb.sv — ITTAGE 间接目标阵列（4 bank × 4 表 × 16 项 × 48 bit）
//
// 职责
//   间接分支目标预测表：256 项 = 4 bank × 4 表 × 16 项，bank = `pc[5:4]`，
//   项宽 48 bit = tag 8 + target 38（VA[38:1]）+ ctr 2。四张表历史长度 {4,10,24,56}，
//   表内索引 4 位；最长匹配表优先，未命中回落 FTB 历史目标（bpu.md §5.4）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口；UM 未定义清空手段（sram_list.md U-13），
//   故建模为「复位后 X、按 miss 处理」，靠 E1 校正自愈。
//
// 固定参数（与 sram_inventory.json 的 BPU_ITTAGE 行一致）
//   DEPTH=16、WIDTH=48、1R1W、**RDLAT=0**（flop 阵列）、整项写、无校验位。
//
// 关键不变量
//   I-1 每 bank 每表一个阵列，四块并行读；表间不做仲裁。
//   I-2 未命中语义由 `openpif_bpu_ittage` 实现（命中表号 + 1 分配）；本 wrapper 只存储。
//   I-3 写旁路关闭：分配发生在 E1+1，与下一次 F2 读无同拍正确性依赖。
//
// @spec-ref spec/design/microarch/bpu.md §2.3（ITTAGE 12,288 bit / 48 bit 项）、§5.4
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-18（IBP_PRO 对照）、§3.7 U-13（无清空手段）
// @agent-caution ITTAGE 与 uBTB 同为 flop 阵列（bpu.md §2.3）：若改用宏，F2 读延迟与
//   §4 的 F3 定案时序需要重新推导，且要新增清空路径（当前无 `*_INV` 位）。

module openpif_sram_bpu_ittage_bb (
    input  logic                      clk_i,
    // 读口：[bank][table]
    input  logic [3:0][3:0]           rd_en_i,
    input  logic [3:0][3:0][3:0]      rd_addr_i,      // 表内 4 位索引
    output logic [3:0][3:0][47:0]     rd_data_o,
    input  logic [3:0][3:0][47:0]     bit_flip_i,
    // 写口：[bank][table]
    input  logic [3:0][3:0]           wr_en_i,
    input  logic [3:0][3:0][3:0]      wr_addr_i,
    input  logic [3:0][3:0][47:0]     wr_data_i
);

  // ---- 16 个 flop 阵列：4 bank × 4 表 ------------------------------------------
  for (genvar b = 0; b < 4; b = b + 1) begin : g_bank
    for (genvar t = 0; t < 4; t = t + 1) begin : g_tbl
      // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
      /* verilator lint_off PINCONNECTEMPTY */
      openpif_sram_bb #(
        .DEPTH    (16),
        .WIDTH    (48),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(48),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
      ) u_ittage (
          .clk_i       (clk_i),
          .rd_en_i     (rd_en_i[b][t]),
          .rd_addr_i   ({rd_addr_i[b][t]}),
          .rd_data_o   (rd_data_o[b][t]),
          .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (bit_flip_i[b][t]),
          .wr_en_i     (wr_en_i[b][t]),
          .wr_addr_i   ({wr_addr_i[b][t]}),
          .wr_data_i   (wr_data_i[b][t]),
          .wr_strb_i   (1'b1),
          .wr_chk_i    (1'b0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end
  end

endmodule
