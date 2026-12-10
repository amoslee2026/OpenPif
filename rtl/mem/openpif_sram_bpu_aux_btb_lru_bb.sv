// @@GENERATED_BANNER@@
// openpif_sram_bpu_aux_btb_lru_bb.sv — BTB 伪 LRU 位（4 bank × 512 组 × 1 bit，flop 阵列）
//
// 职责
//   `openpif_btb` 的每 {bank, set} 1 位伪 LRU：F3 读出"下次优先替换的路"，
//   命中/训练时把另一路标为 victim（bpu.md §2.3、§5.2）。bank = pc[5:4]，
//   bank 内索引 = pc[14:6]（512 组）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。原 RTL 靠 `rst_n` 清零 `lru_q`；接入本阵列后
//   复位清空必须走写口（512 拍）或改成 BTB_INV 路径（bpu.md §6），
//   否则上电内容为 X。
//
// 固定参数（与 sram_inventory.json 的 BPU_AUX_BTB_LRU 行一致）
//   DEPTH=512/bank、WIDTH=1、每 bank 1R1W、**RDLAT=0**、逐位写、无校验位。
//
// 关键不变量
//   I-1 四块各自独占一个 bank，同拍四条读/写互不争用。
//   I-2 读是组合读：`rd_data_o[b]` 是当前组的值；同拍写在该拍末生效，
//       `WR_BYPASS=0`，故读到旧值（与 RTL 的 `o_f3_lru_way` 采样点一致）。
//   I-3 `rd_en_i[b]=0` 时该 bank 输出 0；上层需在 `i_f2_valid=0` 时屏蔽使用。
//   I-4 单 bit 写：`wr_strb` 恒 1，无部分写。
//
// @spec-ref spec/design/microarch/bpu.md §2.3（LRU 单列 2,048 bit）、§5.2（F3 替换选择）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution LRU 无复位端口是宏契约；若保留 `rst_n` 清零语义，需在 btb 侧
//   加 512 拍清零状态机或把清空并入 BTB_INV。

module openpif_sram_bpu_aux_btb_lru_bb (
    input  logic                  clk_i,
    // 读口：每 bank 一个（F3 替换选择）
    input  logic [3:0]            rd_en_i,
    input  logic [3:0][8:0]       rd_addr_i,       // pc[14:6]
    output logic [3:0]            rd_data_o,
    input  logic [3:0]            bit_flip_i,
    // 写口：每 bank 一个（命中/训练更新）
    input  logic [3:0]            wr_en_i,
    input  logic [3:0][8:0]       wr_addr_i,
    input  logic [3:0]            wr_data_i
);

  // ---- 4 个 1 bit flop 阵列：每 bank 独占一个，读延迟 0 -------------------------
  for (genvar b = 0; b < 4; b = b + 1) begin : g_bank
    // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
    /* verilator lint_off PINCONNECTEMPTY */
    openpif_sram_bb #(
        .DEPTH    (512),
        .WIDTH    (1),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(1),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_lru (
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
