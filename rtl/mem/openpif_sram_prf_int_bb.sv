// @@GENERATED_BANNER@@
// openpif_sram_prf_int_bb.sv — 整数物理寄存器堆（288 × 64，18R / 8W，flop 阵列）
//
// 职责
//   整数 PRF：288 项 × 64 bit（`PRF_INT_ENTRIES` = ROB 256 + 32 架构寄存器），
//   18 个读口（9 组双源读）+ 8 个写口（6 int + 2 预留），对应 `I2` 读与 `M1` 写回。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——PRF 项由 rename/freelist 的 valid 语义屏蔽，
//   数据通路 flop 不复位（logic_implementation_guideline.md §2）。
//
// 固定参数（与 sram_inventory.json 的 PRF_INT 行一致）
//   DEPTH=288、WIDTH=64、RD_PORTS=18、WR_PORTS=8、**RDLAT=0**（flop 阵列，I2 同拍出数）、
//   整字写、无校验位、`WR_BYPASS=0`（读旧值）。
//
// 关键不变量
//   I-1 读旧值：同拍同址写后读返回**旧值**（`WR_BYPASS=0`）。IQ 的 ready 位是寄存的，
//       消费者至少在生产者写回后一拍才发射；同一 uop 的 src_preg == dst_preg（同组 WAW
//       旁路）时必须读到它自己的旧值，写优先读会把读口接成自反组合环。
//   I-2 RDLAT=0 且 `rd_en_i=0` 时输出为 0（未选通），消费方在 I2 拍采样时必须置 en。
//   I-3 每写口独立字节？否——PRF 整字写，`wr_strb` 恒全 1；flush 时用 `wr_en_i=0` 取消写，
//       而不是部分写（backend.md 的 flush 契约）。
//   I-4 读口与写口的物理口数由 params_pkg 的分配固定（9 组读/6+2 写），不得在本层重排。
//
// @spec-ref spec/design/microarch/backend.md §3/§4（PRF 288×64、18 读/8 写、读旧值）
// @spec-ref spec/ip/sram_list.md §3.2（大于阈值阵列必须走 rtl/mem wrapper）
// @agent-caution 288 项 × 64 bit = 18,432 bit 超过 flop 阈值口径，但 `phase3_rtl_plan.md` §2.1
//   明确 PRF 可先用 flop 模型；换宏时必须保持 18 读/8 写的逻辑口语义（宏侧需要多 bank 复制），
//   不能靠缩减读口来适配宏。

module openpif_sram_prf_int_bb (
    input  logic                  clk_i,
    // 读口（18）
    input  logic [17:0]  rd_en_i,
    input  logic [17:0][8:0]  rd_addr_i,       // PREG_W = clog2(288) = 9
    output logic [17:0][63:0] rd_data_o,
    input  logic [17:0][63:0] bit_flip_i,
    // 写口（8）
    input  logic [7:0]  wr_en_i,
    input  logic [7:0][8:0]  wr_addr_i,
    input  logic [7:0][63:0] wr_data_i
);

  // ---- 单 flop 阵列：18 组合读 + 8 同步写，读旧值 --------------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (288),
        .WIDTH    (64),
        .RD_PORTS (18),
        .WR_PORTS (8),
        .RDLAT    (0),
        .MASK_GRAN(64),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_prf (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   (8'hff),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
