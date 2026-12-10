// openpif_sram_bb 的综合黑盒桩（仅用于 utils/dc_synth.sh）
//
// 目的：全核 DC 首轮验证「RTL 可综合性」时，把行为级 SRAM 阵列替换成端口一致的
// 黑盒，避免 DC 推断上百万触发器。SRAM 面积/时序由 sram_inventory.json 的宏数据
// 单独核算，不计入本脚本的 logic-only 数字。
//
// 端口/参数必须与 rtl/mem/openpif_sram_bb.sv 完全一致；不一致会在 elaborate 报错。
// 黑盒用下面的 (* blackbox *) 属性声明；不要写 `// <vendor> black_box` 这类 pragma
// 注释——DC 会把它当 pragma 解析并报 VER-294（实测 V-2023.12）。
(* blackbox *)
module openpif_sram_bb #(
    parameter int DEPTH     = 1024,
    parameter int WIDTH     = 64,
    parameter int RD_PORTS  = 1,
    parameter int WR_PORTS  = 1,
    parameter int RDLAT     = 1,
    parameter int MASK_GRAN = 8,
    parameter int CHK_MODE  = 0,
    parameter int CHK_GRAN  = 32,
    parameter int EXT_CHK_W = 0,
    parameter bit WR_BYPASS = 1'b0,
    parameter bit INIT_ZERO = 1'b1,
    localparam int ADDR_W   = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int STRB_W   = WIDTH / MASK_GRAN,
    localparam int CHK_UNITS = (CHK_MODE == 1) ? ((WIDTH + CHK_GRAN - 1) / CHK_GRAN) : 1,
    localparam int CHK_W    = (CHK_MODE == 1) ? CHK_UNITS
                            : ((CHK_MODE == 2) ? ((EXT_CHK_W > 0) ? EXT_CHK_W : 1) : 0),
    localparam int CHK_PW   = (CHK_W > 0) ? CHK_W : 1,
    localparam int STORE_W  = WIDTH + CHK_W
) (
    input  logic                            clk_i,
    input  logic [RD_PORTS-1:0]             rd_en_i,
    input  logic [RD_PORTS-1:0][ADDR_W-1:0] rd_addr_i,
    output logic [RD_PORTS-1:0][WIDTH-1:0]  rd_data_o,
    // I-310：预寄存组合读出（与 rtl/mem/openpif_sram_bb.sv 同形；缺这条端口时
    // `openpif_sram_*_bb` vendor wrapper 的 .rd_data_pre_o 连接会 elaborate 失败）
    output logic [RD_PORTS-1:0][WIDTH-1:0]  rd_data_pre_o,
    output logic [RD_PORTS-1:0][CHK_PW-1:0] rd_chk_o,
    output logic [RD_PORTS-1:0]             rd_chk_err_o,
    input  logic [RD_PORTS-1:0]             rd_chk_err_i,
    input  logic [RD_PORTS-1:0][WIDTH-1:0]  rd_flip_i,
    input  logic [WR_PORTS-1:0]             wr_en_i,
    input  logic [WR_PORTS-1:0][ADDR_W-1:0] wr_addr_i,
    input  logic [WR_PORTS-1:0][WIDTH-1:0]  wr_data_i,
    input  logic [WR_PORTS-1:0][STRB_W-1:0] wr_strb_i,
    input  logic [WR_PORTS-1:0][CHK_PW-1:0] wr_chk_i
);
  // 黑盒：无逻辑
  logic unused_ok;
  assign unused_ok = ^{clk_i, rd_en_i, rd_addr_i, rd_chk_err_i, rd_flip_i,
                       wr_en_i, wr_addr_i, wr_data_i, wr_strb_i, wr_chk_i};
endmodule
