// @@GENERATED_BANNER@@
// openpif_sram_prf_fp_bb.sv — 浮点物理寄存器堆（160 × 64，5R / 2W，flop 阵列）
//
// 职责
//   FP PRF：160 项 × 64 bit（`PRF_FP_ENTRIES` = 128 in-flight + 32 架构寄存器），
//   FPU 的 fs1/fs2/fs3 三个源 + FP store 数据（第 4 读口）+ 2 个写回口。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——项有效性由 rename/freelist 的 valid 语义保证。
//
// 固定参数（与 sram_inventory.json 的 PRF_FP 行一致）
//   DEPTH=160、WIDTH=64、RD_PORTS=5、WR_PORTS=2、**RDLAT=0**（flop 阵列）、
//   整字写、无校验位、`WR_BYPASS=0`（读旧值）。
//
// 关键不变量
//   I-1 读旧值：同拍同址写后读返回旧值（`WR_BYPASS=0`，理由同 PRF int：IQ ready 寄存，
//       消费者至少晚一拍发射；src_preg==dst_preg 时写优先读会形成自反组合环）。
//   I-2 `rd_en_i=0` 时输出 0（未选通），消费方在 I2 拍采样时必须置 en。
//   I-3 64 bit 载荷覆盖 S/D（含 Zfh 的 H 值在低 16 bit，高位由 FPU 自行处理）；
//       本阵列不做 NaN-boxing 或 fflags 合并——fflags 走独立 side-band。
//   I-4 V 扩展若复用 FP PRF（M4 决策），需要加宽到 128 bit 并改 `PRF_VEC_ENTRIES` 口径；
//       当前 64 bit 是 M2 基线。
//
// @spec-ref spec/design/microarch/backend.md §3（fp PRF 160×64、4 读口/2 写口）
// @spec-ref spec/ip/sram_list.md §3.2（阵列必须走 rtl/mem wrapper）
// @agent-caution 若改为真宏，5R2W 的口数在大多数 memory compiler 里需要多份复制；
//   面积必须按复制份数重算，不能只按 160×64 计。
//   4 个读口的来源：P5 的 fs1/fs2/fs3（FMA 三源）+ P6/P7 的 FP store 数据；
//   P5(FP) 与 P6/P7(MEM) 可同拍发射（openpif_issue_top.sv 单 IQ 8 grant），
//   故 store 数据不能复用 fp1。

module openpif_sram_prf_fp_bb (
    input  logic                clk_i,
    input  logic [4:0]  rd_en_i,
    input  logic [4:0][7:0] rd_addr_i,       // PREG_W = clog2(160) = 8
    output logic [4:0][63:0] rd_data_o,
    input  logic [4:0][63:0] bit_flip_i,
    input  logic [1:0]  wr_en_i,
    input  logic [1:0][7:0] wr_addr_i,
    input  logic [1:0][63:0] wr_data_i
);

  // ---- 单 flop 阵列：4 组合读 + 2 同步写，读旧值 ---------------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (160),
        .WIDTH    (64),
        .RD_PORTS (5),
        .WR_PORTS (2),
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
      .wr_strb_i   (2'b11),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
