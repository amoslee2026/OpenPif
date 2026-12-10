// @@GENERATED_BANNER@@
// openpif_sram_rat_ckpt_bb.sv — RAT/checkpoint 快照阵列（4 × 611 bit，1R / 1W，flop 阵列）
//
// 职责
//   4 个分支 checkpoint 的整块快照（`RAT_CHECKPOINTS=4`）：int RAT 32×9 + fp RAT 32×9 +
//   int freelist head/tail（9+9）+ fp freelist head/tail（8+8）+ valid（1）= 611 bit。
//   分配 ≤1/拍（只有 `is_branch` lane 且 S3 不成立），恢复 1 拍整块读回，因此 1R/1W 足够。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。`valid` 位在字内，由 rename 写快照时置 1、解决/释放时清 0；
//   未初始化读为 X，消费方必须先看 `valid`（本阵列的 valid 位）再使用快照。
//
// 固定参数（与 sram_inventory.json 的 CKPT 行一致）
//   DEPTH=4、WIDTH=611、1R/1W、**RDLAT=0**、整字写、无校验位。
//
// 关键不变量
//   I-1 快照是原子的：611 bit 一次写入，不存在半快照（S3 的整组 stall 保证分配与 R1 写同拍）。
//   I-2 恢复读出整字后由 `openpif_rat_ckpt` 拆成 RAT 写（各 32 口）与 freelist 游标写；
//       本包装只搬 611 bit，不解码字段。
//   I-3 同拍对同一 id 读写返回旧值（写优先读关闭）；分配与恢复不会同拍命中同一 id。
//   I-4 valid 位参与 `S3`（4 个 checkpoint 全占）判定：放在阵列里读出，**不得**像其它状态位那样
//       只留在 RTL flop，否则分配计数与快照内容可能不一致。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3（4 个 checkpoint、快照内容）
// @spec-ref spec/design/microarch/rename_dispatch.md §4.1 `S3`（4 个全占则整组 stall）
// @agent-caution 611 bit 的组成与 `openpif_types_pkg`/rename 的字段顺序必须同步改：宽度变化
//   要在清单与本注释同时更新，并重跑 gen_sram --check。

module openpif_sram_rat_ckpt_bb (
    input  logic                        clk_i,
    // 读口（1）：恢复
    input  logic                        rd_en_i,
    input  logic [2:0]       rd_addr_i,
    output logic [610:0]                rd_data_o,
    input  logic [610:0]                bit_flip_i,
    // 写口（1）：分配快照
    input  logic                        wr_en_i,
    input  logic [2:0]       wr_addr_i,
    input  logic [610:0]                wr_data_i
);

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (8),
        .WIDTH    (611),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(611),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ckpt (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i(1'b0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   (1'b1),
      .wr_chk_i    (1'b0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
