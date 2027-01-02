// openpif_l2_ecc.sv — L2 SEC-DED 编解码器（tag 24→7 / state 8→5 / data 64→8）
//
// 职责
//   把 `openpif_l2_pkg` 的编解码函数组合成一组无状态端口，供 `openpif_l2_tag_bank`
//   与 `openpif_l2_data_bank` 例化（`l2_bus.md` §4、§5 的 `openpif_l2_ecc`）。
//
// 时钟 / 复位
//   纯组合；`L2_ECC_EN=0` 时调用方旁路本模块（不写校验位、不检查）。
//
// 关键不变量
//   I-1 单 bit 纠正后输出正确数据并置 `*_e1`；双 bit 置 `*_e2` 且不修改数据。
//   I-2 校验位与数据同 item 存取，编解码本身不保存任何状态。
//
// @spec-ref spec/design/microarch/l2_bus.md §4
// @spec-ref spec/ip/ecc.md（单 bit 纠正 / 双 bit 检出）
module openpif_l2_ecc
  import openpif_l2_pkg::*;
(
    // tag：24 bit 载荷 + 7 bit 校验
    input  logic [23:0] tag_enc_i,
    output logic [6:0]  tag_chk_o,
    input  logic [23:0] tag_dec_i,
    input  logic [6:0]  tag_chk_i,
    output logic [23:0] tag_data_o,
    output logic        tag_e1_o,
    output logic        tag_e2_o,
    // state：8 bit 载荷 + 5 bit 校验
    input  logic [7:0]  st_enc_i,
    output logic [4:0]  st_chk_o,
    input  logic [7:0]  st_dec_i,
    input  logic [4:0]  st_chk_i,
    output logic [7:0]  st_data_o,
    output logic        st_e1_o,
    output logic        st_e2_o,
    // data：64 bit 载荷 + 8 bit 校验（每 64 bit 微块一份）
    input  logic [63:0] dat_enc_i,
    output logic [7:0]  dat_chk_o,
    input  logic [63:0] dat_dec_i,
    input  logic [7:0]  dat_chk_i,
    output logic [63:0] dat_data_o,
    output logic        dat_e1_o,
    output logic        dat_e2_o
);


  assign tag_chk_o  = l2_ecc24_enc(tag_enc_i);
  assign tag_data_o = l2_ecc24_dec(tag_dec_i, tag_chk_i, tag_e1_o, tag_e2_o);

  assign st_chk_o   = l2_ecc8_enc(st_enc_i);
  assign st_data_o  = l2_ecc8_dec(st_dec_i, st_chk_i, st_e1_o, st_e2_o);

  assign dat_chk_o  = l2_ecc64_enc(dat_enc_i);
  assign dat_data_o = l2_ecc64_dec(dat_dec_i, dat_chk_i, dat_e1_o, dat_e2_o);

endmodule
