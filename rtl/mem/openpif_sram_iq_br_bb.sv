// @@GENERATED_BANNER@@
// openpif_sram_iq_br_bb.sv — 整数 BR/CSR/SYS 发射队列项阵列（64 × 203 bit，6W / 1R，flop 阵列）
//
// 职责
//   int IQ 的 BR 分区（`P3`，ALU/BR 口，CSR/SYS 共享）。项布局与 `openpif_sram_iq_alu`
//   相同的 203 bit（backend.md §3.2）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。`valid`/`src_ready`/`replay_pri` 的权威副本在 IQ 的 RTL flop
//   （见不变量 I-3），阵列里这 5 bit 只是 dispatch 时的快照。
//
// 固定参数（与 sram_inventory.json 的 IQ_BR 行一致）
//   DEPTH=64、WIDTH=203、6W/1R、**RDLAT=0**、整字写、无校验位。
//
// 端口角色
//   wr 0..5 = dispatch 写（6 lane 可能同拍全落本分区）
//   rd 0    = `P3` 发射口项读取（I1 grant 后 I2 读 payload）
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i=0` 输出 0。
//   I-2 dispatch 的 6 个写地址互异（分区内连续 tail..tail+5，未满才写）。
//   I-3 唤醒置 `src_ready`、发射清 `valid`、replay 置 `replay_pri` 都是按项就地更新且同拍可能命中
//       任意多项，无法用定址 6 个写口表达；这些 live 位留在 `openpif_iq_int` 的 flop，阵列中这
//       5 bit 不得读回参与就绪/选择判定。
//   I-4 分支解析由 `E1` 的 BR 单元做，阵列只存项；`br_mask`/`br_id` 在 dispatch 时写入，之后不变。
//   I-5 多写口同址按写口编号大者胜（模型 I-4），正常使用不依赖。
//
// @spec-ref spec/design/microarch/backend.md §3.1（`P3`）、§3.2（203 b）
// @spec-ref spec/design/microarch/backend.md §5.2（BR 目标/条件在 E1 产生）
// @agent-caution `serializing` 项在 IQ 内的发射互锁属 `openpif_issue_sel`，不在本阵列；
//   不要在本包装里加任何按项门控逻辑。

module openpif_sram_iq_br_bb (
    input  logic                        clk_i,
    // 读口（1）
    input  logic                        rd_en_i,
    input  logic [5:0]                  rd_addr_i,
    output logic [202:0]                rd_data_o,
    input  logic [202:0]                bit_flip_i,
    // 写口（6）：dispatch
    input  logic [5:0]                  wr_en_i,
    input  logic [5:0][5:0]             wr_addr_i,
    input  logic [5:0][202:0]           wr_data_i
);

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (64),
        .WIDTH    (203),
        .RD_PORTS (1),
        .WR_PORTS (6),
        .RDLAT    (0),
        .MASK_GRAN(203),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_iq (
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
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
