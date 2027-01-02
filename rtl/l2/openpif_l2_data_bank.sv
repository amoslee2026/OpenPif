// openpif_l2_data_bank.sv — L2 数据阵列访问（2 bank × 512 组 × 16 路 × 512 bit）
//
// 职责
//   1) 例化 `rtl/mem/openpif_sram_l2_data`（2 bank、1R1W/bank、RDLAT=2、64 位字节写掩码）；
//   2) 写侧按 64 bit 微块做 SEC-DED 编码（64→8），读侧解码并单 bit 纠正；
//   3) 读口整行 512 bit 读出，fill / writeback / CMO / 命中数据共用。
//
// 时序（`l2_bus.md` §5）
//   本模块不含额外打拍：`rd_en_i` 注入拍 t，阵列 2 拍后（t+2）出数，ECC 组合解码后
//   供调用方的 CHK/RESP 级寄存。`L2_DATA_SETUP_FLOP=1` 与 `L2_DATA_LAT=3` 的其余拍
//   由 `openpif_l2` 的 DSETUP/RESP 级提供。
//
// 关键不变量
//   I-1 同拍两个读请求必须落在不同 bank（调用方保证，`l2_bus.md` §5）。
//   I-2 写口按字节掩码原地合并，不做 read-modify-write（§7）。
//   I-3 `L2_ECC_EN=0`：写校验位恒 0、读侧不检查（不宣称已实现校验）。
//
// @spec-ref spec/design/microarch/l2_bus.md §4 §5 §7
// @spec-ref rtl/mem/openpif_sram_l2_data.sv（组织与 RDLAT 契约）
module openpif_l2_data_bank
  import openpif_l2_pkg::*;
#(
    parameter bit ECC_EN = 1'b1
) (
    input  logic                             clk_i,
    /* verilator lint_off UNUSEDSIGNAL */
    // 说明：SRAM 宏无复位端（sram_list.md §1.1），数据通路不做复位，
    // rst_n_i 仅为接口对齐由 INV 路径清空；此处有意不使用。
    input  logic                             rst_n_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // ---- 读口（每 bank 一路）---------------------------------------------
    input  logic [1:0]                       rd_en_i,
    input  logic [1:0][L2_LSET_W-1:0]        rd_set_i,
    input  logic [1:0][L2_WAY_W-1:0]         rd_way_i,
    output logic [1:0][511:0]                rd_data_o,
    output logic [1:0]                       rd_err1_o,
    output logic [1:0]                       rd_err2_o,
    // ---- 写口 -------------------------------------------------------------
    input  logic [1:0]                       wr_en_i,
    input  logic [1:0][L2_LSET_W-1:0]        wr_set_i,
    input  logic [1:0][L2_WAY_W-1:0]         wr_way_i,
    input  logic [1:0][511:0]                wr_data_i,
    input  logic [1:0][63:0]                 wr_strb_i,
    // ---- ECC 注入（TB/诊断；综合恒 0）------------------------------------
    input  logic [1:0][511:0]                bit_flip_i
);


  localparam int ADDR_W = L2_LSET_W + L2_WAY_W;   // 9 + 4 = 13

  logic [1:0][ADDR_W-1:0]    rd_addr;
  logic [1:0][ADDR_W-1:0]    wr_addr;
  logic [1:0][511:0]         raw_rd;
  logic [1:0][63:0]          raw_chk;
  logic [1:0][63:0]          wr_chk;

  assign rd_addr[0] = {rd_way_i[0], rd_set_i[0]};
  assign rd_addr[1] = {rd_way_i[1], rd_set_i[1]};
  assign wr_addr[0] = {wr_way_i[0], wr_set_i[0]};
  assign wr_addr[1] = {wr_way_i[1], wr_set_i[1]};

  // ---- 写侧 ECC（L2_ECC_EN=0 时校验位恒 0）------------------------------
  always_comb begin
    wr_chk = '0;
    if (ECC_EN) begin
      for (int b = 0; b < 2; b++) begin
        for (int c = 0; c < 8; c++) begin
          wr_chk[b][c*8 +: 8] = l2_ecc64_enc(wr_data_i[b][c*64 +: 64]);
        end
      end
    end
  end

  /* verilator lint_off PINCONNECTEMPTY */
  // 校验读出错误位由本模块的 ECC 解码器判定，宏的 chk_err_o 不使用
  openpif_sram_l2_data u_data (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr),
      .rd_data_o   (raw_rd),
      .chk_rd_o    (raw_chk),
      .chk_err_o   (),
      .chk_err_i   (2'b00),
      .bit_flip_i  (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   (wr_strb_i),
      .chk_wr_i    (wr_chk)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 读侧 ECC（每 64 bit 微块一份）-------------------------------------
  always_comb begin
    rd_data_o = raw_rd;
    rd_err1_o = 2'b00;
    rd_err2_o = 2'b00;
    if (ECC_EN) begin
      for (int b = 0; b < 2; b++) begin
        for (int c = 0; c < 8; c++) begin
          logic        e1;
          logic        e2;
          logic [63:0] dc;
          dc = l2_ecc64_dec(raw_rd[b][c*64 +: 64], raw_chk[b][c*8 +: 8], e1, e2);
          rd_data_o[b][c*64 +: 64] = dc;
          rd_err1_o[b] = rd_err1_o[b] | e1;
          rd_err2_o[b] = rd_err2_o[b] | e2;
        end
      end
    end
  end

endmodule
