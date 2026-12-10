// @@GENERATED_BANNER@@
// openpif_sram_rob_bb.sv — ROB 项阵列（8 bank × 32 项 × 234 bit，每 bank 2R / 2W，flop 阵列）
//
// 职责
//   ROB 的 256 项 × 234 bit（`$bits(rob_entry_t)`，rename_dispatch.md §5）。按 `rob_tag[2:0]` 选 bank、
//   `rob_tag[7:3]` 选 bank 内项：dispatch 同拍写最多 6 条 → tag 连续 → 落 6 个不同 bank；
//   退休同拍读最多 6 条 → 也是连续 tag → 6 个不同 bank，故每 bank 1 组端口即可满足 6W/6R 带宽。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。内容清空靠 `valid_q` 掩码与重新 dispatch 覆盖（见下），
//   不写阵列（logic_implementation_guideline.md §6）。
//
// 固定参数（与 sram_inventory.json 的 ROB 行一致）
//   DEPTH=32/bank、WIDTH=234、2R/2W、**RDLAT=0**、整字写、无校验位。
//
// 端口角色（bank 维由消费方按 tag[2:0] 展开）
//   rd port 0 = 退休读（W1 读 6 项）
//   rd port 1 = 更新读（WB/异常/flush 的 read-modify-write 源）
//   wr port 0 = dispatch 写（每 bank 每拍 ≤1 项）
//   wr port 1 = 就地更新写（WB 完成/异常、store 提交、串行完成）
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[b][p]=0` 的口输出 0。
//   I-2 同拍 read→merge→write 是一条组合路径（读旧字、改字段、在时钟沿写回），因此更新 RMW 不需要
//       额外一拍；但每 bank 每拍只允许 **1 个更新地址**，多个更新落同一 bank 时必须由消费方分拍
//       （dispatch 与更新在同一 bank 可同拍：wr port 0/1 各自独立）。
//   I-3 `valid` 位也在字里，但 flush 要在 1 拍内清掉最多 256 项：阵列的 2W/bank 做不到，
//       故 `openpif_rob` 必须保留 `valid_q[255:0]` 作为权威掩码；阵列中的 valid 只是 dispatch 快照，
//       不得用于退休/flush 判定（spec-invariant：故意不在阵列里做整块清空）。
//   I-4 写优先读**关闭**：同拍同址读返回旧值，RMW 依赖这一语义。
//   I-5 多写口同址同拍按写口编号大者胜（模型 I-4）；dispatch 与更新不会写同一 tag（更新只碰已分配项）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §5（234 b 项、8 bank × 32）
// @spec-ref spec/design/microarch/rename_dispatch.md §7.1（截断后 valid←0，1 拍完成）
// @agent-caution 6W/6R 由 banking 提供，不是单阵列 6 物理写口：消费方必须保证同拍 6 个 tag 落在不同 bank
//   （连续 tag 天然满足）。若改为按 `tag[7:5]` 等其它 bank 映射，需重新论证这一条。

module openpif_sram_rob_bb (
    input  logic                        clk_i,
    // 读口：[bank][port]
    input  logic [7:0][1:0]             rd_en_i,
    input  logic [7:0][1:0][4:0]        rd_addr_i,     // 32 项/bank
    output logic [7:0][1:0][233:0]      rd_data_o,
    input  logic [7:0][1:0][233:0]      bit_flip_i,
    // 写口：[bank][port]
    input  logic [7:0][1:0]             wr_en_i,
    input  logic [7:0][1:0][4:0]        wr_addr_i,
    input  logic [7:0][1:0][233:0]      wr_data_i
);

  // ---- 8 个 2R2W 阵列：bank = rob_tag[2:0] --------------------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  for (genvar b = 0; b < 8; b = b + 1) begin : g_bank
    /* verilator lint_off PINCONNECTEMPTY */
    openpif_sram_bb #(
        .DEPTH    (32),
        .WIDTH    (234),
        .RD_PORTS (2),
        .WR_PORTS (2),
        .RDLAT    (0),
        .MASK_GRAN(234),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_bank (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i[b]),
        .rd_addr_i   (rd_addr_i[b]),
        .rd_data_o   (rd_data_o[b]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (),
        .rd_chk_err_o(),
        .rd_chk_err_i('0),
        .rd_flip_i   (bit_flip_i[b]),
        .wr_en_i     (wr_en_i[b]),
        .wr_addr_i   (wr_addr_i[b]),
        .wr_data_i   (wr_data_i[b]),
        .wr_strb_i   ('1),
        .wr_chk_i    ('0)
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end

endmodule
