// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_bpu_aux_ras_log.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_bpu_aux_ras_log.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
module openpif_sram_bpu_aux_ras_log_bb (
    input  logic                  clk_i,
    // 读口（8）：撤销回放
    input  logic [7:0]            rd_en_i,
    input  logic [7:0][2:0]       rd_addr_i,       // clog2(8) = 3
    output logic [7:0][41:0]      rd_data_o,       // {vld, idx, addr}
    input  logic [7:0][41:0]      bit_flip_i,
    // 正常写口（4）：push 记录 {vld=1, idx, 旧地址}
    input  logic [3:0]            wr_en_i,
    input  logic [3:0][2:0]       wr_addr_i,
    input  logic [3:0][41:0]      wr_data_i,
    // 清除写口（8）：restore 清 vld（整字写 0）
    input  logic [7:0]            clr_en_i,
    input  logic [7:0][2:0]       clr_addr_i
);
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
