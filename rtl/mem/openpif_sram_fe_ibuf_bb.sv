// @@GENERATED_BANNER@@
// openpif_sram_fe_ibuf_bb.sv — 指令缓冲阵列（48 × 84，12W / 6R，flop 阵列）
//
// 职责
//   F4 / loop buffer 旁路按 12 项/拍写入，D1 按表头顺序 6 项/拍读出（frontend.md §5）。
//   项宽 84 bit = pc 39（VA[38:0]）+ inst 32 + len 2 + uop_cnt 2 + ftq_id 3 + pred 6。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。条目有效性由 `openpif_ibuf` 的 `valid_q` 屏蔽，
//   flush / 按 ftq_id 清除只改 valid，不写阵列（logic_implementation_guideline.md §2）。
//
// 固定参数（与 sram_inventory.json 的 FE_IBUF 行一致）
//   DEPTH=48、WIDTH=84、12W/6R、**RDLAT=0**（flop 阵列，D1 同拍出数）、整字写、无校验位。
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[p]=0` 的口输出 0（未选通）。
//   I-2 整字写：`wr_strb` 恒全 1，不存在部分写；取消写只能拉低 `wr_en_i[p]`。
//   I-3 写优先读**关闭**：同拍同址读返回旧值。ibuf 写尾读头，同址只可能出现在
//       "写满一圈"的非法占用，由 count/credit 反压排除。
//   I-4 多写口同址同拍按写口编号大者胜（模型 I-4）；ibuf 每拍 12 个写地址互不相同。
//   I-5 项内字段排布由前端决定，本包装只搬 84 bit，不解码字段。
//
// @spec-ref spec/design/microarch/frontend.md §5（48 entry / 12 写 6 读 / 84 bit 项）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 12 写口的触发器阵列面积随读写口数增长；若后续为省面积改宏，
//   必须同步改 frontend.md §5 的 12 写/6 读带宽论证，不能靠减少口数适配宏。

module openpif_sram_fe_ibuf_bb (
    input  logic                  clk_i,
    // 读口（CORE_WIDTH）：D1 按表头索引取指令
    input  logic [5:0]            rd_en_i,
    input  logic [5:0][5:0]       rd_addr_i,       // IBUF_IDX_W = clog2(48) = 6
    output logic [5:0][84:0]      rd_data_o,
    input  logic [5:0][84:0]      bit_flip_i,
    // 写口（12）：F4 / loop buffer 旁路
    input  logic [11:0]           wr_en_i,
    input  logic [11:0][5:0]      wr_addr_i,
    input  logic [11:0][84:0]     wr_data_i
);

  // ---- 单 flop 阵列：CORE_WIDTH 组合读 + 12 同步写 ----------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (48),
        .WIDTH    (85),
        .RD_PORTS (6),
        .WR_PORTS (12),
        .RDLAT    (0),
        .MASK_GRAN(85),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ibuf (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
